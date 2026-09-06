import AppKit
@preconcurrency import ApplicationServices

// There is no public AX-to-WindowServer ID API. This macOS system symbol
// identifies windows exactly, including same-title, same-size windows in one app.
@_silgen_name("_AXUIElementGetWindow")
private func AXUIElementGetWindow(_ element: AXUIElement, _ windowID: UnsafeMutablePointer<CGWindowID>) -> AXError

private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

private func windowFrame(_ element: AXUIElement) -> CGRect? {
    guard let position = attribute(element, kAXPositionAttribute),
          let size = attribute(element, kAXSizeAttribute),
          CFGetTypeID(position) == AXValueGetTypeID(),
          CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
    var point = CGPoint.zero
    var dimensions = CGSize.zero
    guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
          AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else { return nil }
    return CGRect(origin: point, size: dimensions)
}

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

private actor WindowMinimizer {
    private var tracker = HiddenWindowTracker()

    func reset() {
        tracker = HiddenWindowTracker()
    }

    func restoreWindow(for pid: Int32) {
        guard AXIsProcessTrusted(), pid != ProcessInfo.processInfo.processIdentifier,
              let runningApp = NSRunningApplication(processIdentifier: pid), runningApp.isActive else { return }
        reset()
        let app = AXUIElementCreateApplication(pid)
        guard let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] else { return }
        let preferred = attribute(app, kAXFocusedWindowAttribute) ?? attribute(app, kAXMainWindowAttribute)
        let selected = preferred.flatMap { candidate in windows.first { CFEqual($0, candidate) } }
        // App activation must not reopen unrelated minimized windows.
        if selected == nil, windows.contains(where: { attribute($0, kAXMinimizedAttribute) as? Bool == false }) {
            return
        }
        guard let window = selected ?? windows.first(where: { attribute($0, kAXMinimizedAttribute) as? Bool == true }),
              attribute(window, kAXMinimizedAttribute) as? Bool == true,
              runningApp.isActive,
              AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse) == .success else { return }
        // The user may have switched again while the AX request was in flight.
        guard runningApp.isActive else { return }
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    }

    func scan(displays: [CGRect], applicationPIDs: Set<Int32>) {
        guard AXIsProcessTrusted(), !displays.isEmpty,
              let all = windowSnapshots(.optionAll),
              let onScreen = windowSnapshots(.optionOnScreenOnly) else {
            reset()
            return
        }
        let onScreenIDs = Set(onScreen.map(\.id))
        let covered = coveredWindowIDs(onScreen, displays: displays)
        let hidden = all.filter {
            $0.layer == 0 && applicationPIDs.contains($0.ownerPID)
                && (!onScreenIDs.contains($0.id) || covered.contains($0.id))
        }
        let ready = tracker.update(hidden, now: ProcessInfo.processInfo.systemUptime)
        let candidates = Dictionary(grouping: hidden.filter {
            ready.contains(WindowIdentity(id: $0.id, ownerPID: $0.ownerPID))
        }, by: \.ownerPID)

        for (pid, records) in candidates {
            let app = AXUIElementCreateApplication(pid)
            guard let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] else { continue }
            for window in windows {
                guard attribute(window, kAXRoleAttribute) as? String == kAXWindowRole,
                      attribute(window, kAXMinimizedAttribute) as? Bool == false,
                      attribute(window, "AXFullScreen") as? Bool != true,
                      attribute(window, kAXModalAttribute) as? Bool != true else { continue }
                var id: CGWindowID = 0
                guard AXUIElementGetWindow(window, &id) == .success,
                      let record = records.first(where: { $0.id == id }),
                      windowFrame(window) == record.frame else { continue }
                var settable: DarwinBoolean = false
                guard AXUIElementIsAttributeSettable(window, kAXMinimizedAttribute as CFString, &settable) == .success,
                      settable.boolValue else { continue }
                // AX calls can take time. Do not act on a window that became visible.
                guard let latest = windowSnapshots(.optionOnScreenOnly) else { continue }
                if let current = latest.first(where: { $0.id == id }) {
                    guard current.ownerPID == pid, current.frame == record.frame,
                          coveredWindowIDs(latest, displays: displays).contains(id) else { continue }
                }
                if AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success {
                    // Minimizing can expose another window. Re-read the stack next tick.
                    return
                }
            }
        }
    }
}

@main
@MainActor
final class AutoHide: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var timer: Timer?
    private let minimizer = WindowMinimizer()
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

        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.2)
        let trusted = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        statusItem.button?.toolTip = trusted ? "Auto Hide" : "Auto Hide needs Accessibility permission in System Settings"

        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(applicationActivated(_:)),
                           name: NSWorkspace.didActivateApplicationNotification, object: nil)
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification,
                     NSWorkspace.activeSpaceDidChangeNotification] {
            center.addObserver(self, selector: #selector(workspaceChanged(_:)), name: name, object: nil)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(workspaceChanged(_:)),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        timer = Timer.scheduledTimer(timeInterval: 1, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        timer?.tolerance = 0.2
        NSLog("Auto Hide started (Accessibility permission %@)", trusted ? "granted" : "required")
    }

    @objc private func applicationActivated(_ notification: Notification) {
        guard !sleeping, !sessionInactive,
              let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        let pid = app.processIdentifier
        Task { await minimizer.restoreWindow(for: pid) }
    }

    @objc private func workspaceChanged(_ notification: Notification) {
        switch notification.name {
        case NSWorkspace.screensDidSleepNotification: sleeping = true
        case NSWorkspace.screensDidWakeNotification: sleeping = false
        case NSWorkspace.sessionDidResignActiveNotification: sessionInactive = true
        case NSWorkspace.sessionDidBecomeActiveNotification: sessionInactive = false
        default: break
        }
        Task { await minimizer.reset() }
    }

    @objc private func tick() {
        guard !scanning else { return }
        let trusted = AXIsProcessTrusted()
        statusItem.button?.toolTip = trusted ? "Auto Hide" : "Auto Hide needs Accessibility permission in System Settings"
        guard trusted, !sleeping, !sessionInactive, NSEvent.pressedMouseButtons == 0 else {
            Task { await minimizer.reset() }
            return
        }
        let displays = NSScreen.screens.compactMap { screen -> CGRect? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return CGDisplayBounds(number.uint32Value)
        }
        let pids = Set(NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy != .prohibited && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
        }.map(\.processIdentifier))
        scanning = true
        Task {
            await minimizer.scan(displays: displays, applicationPIDs: pids)
            scanning = false
        }
    }
}
