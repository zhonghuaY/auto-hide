import AppKit

private func windowSnapshots(_ option: CGWindowListOption) -> [WindowSnapshot]? {
    guard let records = CGWindowListCopyWindowInfo([option, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        return nil
    }
    return records.compactMap { record in
        guard let id = record[kCGWindowNumber as String] as? CGWindowID,
              let pid = record[kCGWindowOwnerPID as String] as? Int32,
              let bounds = record[kCGWindowBounds as String] as? [String: Any],
              let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              !frame.isEmpty, !frame.isInfinite, !frame.isNull,
              frame.origin.x.isFinite, frame.origin.y.isFinite,
              frame.width.isFinite, frame.height.isFinite,
              let layer = record[kCGWindowLayer as String] as? Int,
              let alpha = record[kCGWindowAlpha as String] as? Double else { return nil }
        return WindowSnapshot(id: id, ownerPID: pid, frame: frame, layer: layer, alpha: alpha)
    }
}

private actor ApplicationHider {
    private var tracker = HiddenWindowTracker()

    func reset() {
        tracker = HiddenWindowTracker()
    }

    func scan(displays: [CGRect], applicationPIDs: Set<Int32>) {
        guard !displays.isEmpty,
              let all = windowSnapshots(.optionAll),
              let onScreen = windowSnapshots(.optionOnScreenOnly) else {
            reset()
            return
        }
        let hiddenPIDs = hiddenApplicationPIDs(all, onScreen: onScreen, displays: displays).intersection(applicationPIDs)
        let hidden = all.filter {
            $0.layer == 0 && hiddenPIDs.contains($0.ownerPID)
        }
        let ready = tracker.update(hidden, now: ProcessInfo.processInfo.systemUptime)
        let candidates = Dictionary(grouping: hidden, by: \.ownerPID)

        for (pid, records) in candidates {
            guard records.allSatisfy({ ready.contains(WindowIdentity(id: $0.id, ownerPID: pid)) }),
                  let app = NSRunningApplication(processIdentifier: pid),
                  !app.isActive, !app.isHidden, !app.isTerminated,
                  let latest = windowSnapshots(.optionOnScreenOnly),
                  hiddenApplicationPIDs(records, onScreen: latest, displays: displays).contains(pid),
                  !app.isActive else { continue }
            if app.hide() {
                // Hiding can expose another app. Re-read the stack next tick.
                return
            }
        }
    }
}

@main
@MainActor
final class AutoHide: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private let hider = ApplicationHider()
    private var scanning = false
    private var sleeping = false
    private var sessionInactive = false

    static func main() {
        let app = NSApplication.shared
        let delegate = AutoHide()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "rectangle.on.rectangle", accessibilityDescription: "Auto Hide")
        statusItem.button?.image?.isTemplate = true
        statusItem.button?.setAccessibilityLabel("Auto Hide")
        let menu = NSMenu()
        let quit = menu.addItem(withTitle: "Quit Auto Hide", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApplication.shared
        statusItem.menu = menu

        statusItem.button?.toolTip = "Auto Hide"

        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification,
                     NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            center.addObserver(self, selector: #selector(workspaceChanged(_:)), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(workspaceChanged(_:)),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        timer = Timer.scheduledTimer(timeInterval: 1, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        timer?.tolerance = 0.2
        NSLog("Auto Hide started (native app hiding)")
    }

    @objc private func workspaceChanged(_ notification: Notification) {
        switch notification.name {
        case NSWorkspace.screensDidSleepNotification: sleeping = true
        case NSWorkspace.screensDidWakeNotification: sleeping = false
        case NSWorkspace.sessionDidResignActiveNotification: sessionInactive = true
        case NSWorkspace.sessionDidBecomeActiveNotification: sessionInactive = false
        default: break
        }
        Task { await hider.reset() }
    }

    @objc private func tick() {
        guard !scanning else { return }
        guard !sleeping, !sessionInactive, NSEvent.pressedMouseButtons == 0 else {
            Task { await hider.reset() }
            return
        }
        let displays = NSScreen.screens.compactMap { screen -> CGRect? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return CGDisplayBounds(number.uint32Value)
        }
        let pids = Set(NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isActive && !$0.isHidden
        }.map(\.processIdentifier))
        scanning = true
        Task {
            await hider.scan(displays: displays, applicationPIDs: pids)
            scanning = false
        }
    }
}
