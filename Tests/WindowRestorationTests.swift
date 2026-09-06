import AppKit
import ApplicationServices

// Interactive check (macOS 14+): launch the current Auto Hide build and grant Accessibility permission first.
@main
@MainActor
struct WindowRestorationTests {
    struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    static func windows(_ pid: Int32) -> [AXUIElement] {
        attribute(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement] ?? []
    }

    static func minimized(_ window: AXUIElement) -> Bool? {
        attribute(window, kAXMinimizedAttribute) as? Bool
    }

    static func wait(_ message: String, until condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(8)
        while !condition() {
            guard Date() < deadline else { throw Failure(description: message) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
    }

    static func activate(_ process: Process) throws {
        let app = AXUIElementCreateApplication(process.processIdentifier)
        guard AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue) == .success else {
            throw Failure(description: "Could not activate fixture")
        }
        try wait("Fixture \(process.arguments!.last!) did not become active") {
            attribute(app, kAXFrontmostAttribute) as? Bool == true
        }
    }

    static func switchBack(from source: Process, to target: Process) throws {
        if attribute(AXUIElementCreateApplication(target.processIdentifier), kAXFrontmostAttribute) as? Bool == true { return }
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("AutoHideCheckSwitch.\(source.processIdentifier)"),
            object: String(target.processIdentifier), userInfo: nil, deliverImmediately: true)
        try wait("Cooperative app switching did not activate the target fixture") {
            attribute(AXUIElementCreateApplication(target.processIdentifier), kAXFrontmostAttribute) as? Bool == true
        }
    }

    static func setMinimized(_ window: AXUIElement, _ value: Bool) throws {
        guard AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString,
                                           value ? kCFBooleanTrue : kCFBooleanFalse) == .success else {
            throw Failure(description: "Could not change fixture minimization")
        }
    }

    static func fixture(_ name: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let screen = NSScreen.main!.visibleFrame
        let frame = CGRect(x: screen.midX - 220, y: screen.midY - 150, width: 440, height: 300)
        let windows = (0..<(name == "target" ? 2 : 1)).map { index in
            let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable],
                                  backing: .buffered, defer: false)
            window.title = "Auto Hide restoration check: \(name) \(index)"
            window.backgroundColor = name == "target" ? .systemBlue : .systemOrange
            window.makeKeyAndOrderFront(nil)
            return window
        }
        let observer = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AutoHideCheckSwitch.\(ProcessInfo.processInfo.processIdentifier)"),
            object: nil, queue: .main
        ) { notification in
            guard let text = notification.object as? String, let pid = Int32(text),
                  let target = NSRunningApplication(processIdentifier: pid) else { return }
            MainActor.assumeIsolated {
                NSApplication.shared.yieldActivation(to: target)
                DistributedNotificationCenter.default().postNotificationName(
                    Notification.Name("AutoHideCheckActivate.\(pid)"),
                    object: String(ProcessInfo.processInfo.processIdentifier), userInfo: nil, deliverImmediately: true)
            }
        }
        let activationObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("AutoHideCheckActivate.\(ProcessInfo.processInfo.processIdentifier)"),
            object: nil, queue: .main
        ) { notification in
            guard let text = notification.object as? String, let pid = Int32(text),
                  let source = NSRunningApplication(processIdentifier: pid) else { return }
            NSRunningApplication.current.activate(from: source, options: [])
        }
        withExtendedLifetime((windows, observer, activationObserver)) { app.run() }
    }

    static func check() throws {
        guard AXIsProcessTrusted(), NSWorkspace.shared.runningApplications.contains(where: {
            $0.bundleIdentifier == "local.autohide.AutoHide"
        }) else { throw Failure(description: "Run Auto Hide and grant Accessibility permission before this check") }
        let previous = NSWorkspace.shared.frontmostApplication
        var fixtures: [Process] = []
        defer {
            for process in fixtures where process.isRunning { process.terminate() }
            previous?.activate(options: [])
        }
        for name in ["target", "cover"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            process.arguments = ["--fixture", name]
            try process.run()
            fixtures.append(process)
        }
        let target = fixtures[0], cover = fixtures[1]
        try wait("Fixture windows did not appear") {
            fixtures.allSatisfy { NSRunningApplication(processIdentifier: $0.processIdentifier)?.isFinishedLaunching == true }
                && windows(target.processIdentifier).count == 2 && windows(cover.processIdentifier).count == 1
        }
        let targets = windows(target.processIdentifier)
        let covering = windows(cover.processIdentifier)[0]
        func restoredInFront() -> Bool {
            let stack = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
            let front = stack?.first { $0[kCGWindowLayer as String] as? Int == 0 }
            return targets.filter { minimized($0) == false }.count == 1
                && front?[kCGWindowOwnerPID as String] as? Int32 == target.processIdentifier
        }

        print("Checking activation of an all-minimized app")
        try setMinimized(covering, false)
        try activate(cover)
        for window in targets { try setMinimized(window, true) }
        try wait("Target windows did not minimize") { targets.allSatisfy { minimized($0) == true } }
        try switchBack(from: cover, to: target)
        try wait("Switching to an all-minimized app did not restore and raise exactly one window", until: restoredInFront)

        print("Checking preservation of unrelated minimized windows")
        try setMinimized(covering, false)
        try switchBack(from: target, to: cover)
        try switchBack(from: cover, to: target)
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        guard restoredInFront() else { throw Failure(description: "Switching to a visible app reopened an unrelated minimized window") }

        print("Checking restoration after automatic minimization")
        try setMinimized(covering, false)
        try switchBack(from: target, to: cover)
        AXUIElementPerformAction(covering, kAXRaiseAction as CFString)
        try wait("Auto Hide did not minimize the covered target") { targets.allSatisfy { minimized($0) == true } }
        try switchBack(from: cover, to: target)
        try wait("Switching to an auto-minimized app did not restore its window to the foreground", until: restoredInFront)

        print("Checking manual minimization without switching apps")
        for window in targets where minimized(window) == false { try setMinimized(window, true) }
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        guard targets.allSatisfy({ minimized($0) == true }) else {
            throw Failure(description: "Manual minimization was undone without an app switch")
        }
        print("Window restoration checks passed: app switching, foreground order, visible-window preservation, and manual minimization")
    }

    static func main() {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--fixture" {
            fixture(CommandLine.arguments[2])
            return
        }
        do { try check() } catch {
            print("Window restoration check failed: \(error)")
            exit(1)
        }
    }
}
