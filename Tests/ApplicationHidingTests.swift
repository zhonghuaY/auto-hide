import AppKit
import ApplicationServices

// Interactive check (macOS 14+): launch Auto Hide first. Only this check needs Accessibility permission.
@main
@MainActor
struct ApplicationHidingTests {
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
        try wait("Cooperative switching from \(source.arguments!.last!) to \(target.arguments!.last!) did not activate the target fixture") {
            attribute(AXUIElementCreateApplication(target.processIdentifier), kAXFrontmostAttribute) as? Bool == true
        }
    }

    static func setMinimized(_ window: AXUIElement, _ value: Bool) throws {
        guard AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString,
                                           value ? kCFBooleanTrue : kCFBooleanFalse) == .success else {
            throw Failure(description: "Could not change fixture minimization")
        }
    }

    static func position(_ window: AXUIElement) throws -> CGPoint {
        guard let value = attribute(window, kAXPositionAttribute), CFGetTypeID(value) == AXValueGetTypeID() else {
            throw Failure(description: "Could not read fixture position")
        }
        var point = CGPoint.zero
        guard AXValueGetValue(value as! AXValue, .cgPoint, &point) else {
            throw Failure(description: "Could not decode fixture position")
        }
        return point
    }

    static func setPosition(_ window: AXUIElement, _ position: CGPoint) throws {
        var point = position
        guard AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString,
                                           AXValueCreate(.cgPoint, &point)!) == .success else {
            throw Failure(description: "Could not move fixture")
        }
    }

    static func fixture(_ name: String) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let statusItem = name == "target" ? NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength) : nil
        statusItem?.button?.title = "AH"
        let screen = NSScreen.main!.visibleFrame
        let frame = CGRect(x: screen.midX - 220, y: screen.midY - 150, width: 440, height: 300)
        let windows = (0..<(name == "target" ? 2 : 1)).map { index in
            let window = NSWindow(contentRect: frame, styleMask: [.titled, .closable, .miniaturizable],
                                  backing: .buffered, defer: false)
            window.title = "Auto Hide hiding check: \(name) \(index)"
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
                NSLog("Fixture \(name): yielding to \(pid), active \(NSRunningApplication.current.isActive)")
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
            let activated = NSRunningApplication.current.activate(from: source, options: [])
            NSLog("Fixture \(name): activation from \(pid) accepted \(activated), active \(NSRunningApplication.current.isActive)")
        }
        withExtendedLifetime((windows, statusItem, observer, activationObserver)) { app.run() }
    }

    static func check() throws {
        guard AXIsProcessTrusted(), NSWorkspace.shared.runningApplications.contains(where: {
            $0.bundleIdentifier == "local.autohide.AutoHide"
        }) else { throw Failure(description: "Run Auto Hide and grant the check's terminal Accessibility permission") }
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
        let targetApp = NSRunningApplication(processIdentifier: target.processIdentifier)!
        let origin = try position(covering)
        func restoredInFront() -> Bool {
            let stack = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
            let front = stack?.first { $0[kCGWindowLayer as String] as? Int == 0 }
            return !targetApp.isHidden && targetApp.isActive
                && front?[kCGWindowOwnerPID as String] as? Int32 == target.processIdentifier
        }

        print("Checking preservation of an app with a partly visible sibling window")
        try activate(target)
        for window in targets { try setMinimized(window, false) }
        try setPosition(targets[0], CGPoint(x: origin.x + 160, y: origin.y))
        try setPosition(targets[1], origin)
        try switchBack(from: target, to: cover)
        RunLoop.current.run(until: Date().addingTimeInterval(3))
        guard !targetApp.isHidden, targets.allSatisfy({ minimized($0) == false }) else {
            throw Failure(description: "An app with a visible sibling window was hidden or minimized")
        }

        print("Checking automatic hiding with a menu-bar icon, without minimizing windows")
        try setPosition(targets[0], origin)
        try wait("Auto Hide did not hide the fully covered app") { targetApp.isHidden }
        guard targets.allSatisfy({ minimized($0) == false }) else {
            throw Failure(description: "Hiding minimized a fixture window")
        }

        print("Checking native activation restores the hidden app to the foreground")
        try switchBack(from: cover, to: target)
        try wait("Native activation did not unhide and raise the app", until: restoredInFront)

        print("Checking preservation of manually minimized windows through hiding and activation")
        try setMinimized(targets[0], true)
        try switchBack(from: target, to: cover)
        try wait("Auto Hide did not hide the app with one manually minimized window") { targetApp.isHidden }
        try switchBack(from: cover, to: target)
        try wait("Native activation did not restore the app with a manually minimized window", until: restoredInFront)
        guard minimized(targets[0]) == true, minimized(targets[1]) == false else {
            throw Failure(description: "Hiding or activation changed manual minimization")
        }

        print("Checking the active app is not hidden when its windows are minimized")
        try setMinimized(targets[1], true)
        RunLoop.current.run(until: Date().addingTimeInterval(3))
        guard targetApp.isActive, !targetApp.isHidden, targets.allSatisfy({ minimized($0) == true }) else {
            throw Failure(description: "The active app was hidden or its minimized windows were restored")
        }
        print("Application hiding checks passed: visible siblings, hiding, native restoration, and manual minimization")
    }

    static func main() {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--fixture" {
            fixture(CommandLine.arguments[2])
            return
        }
        do { try check() } catch {
            print("Application hiding check failed: \(error)")
            exit(1)
        }
    }
}
