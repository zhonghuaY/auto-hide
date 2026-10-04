import AppKit

// Meeting and presentation apps: hiding one can disturb an ongoing call or a
// shared view. Kept small on purpose; extend when a new app surprises you.
private let neverHideBundleIDs: Set<String> = [
    "us.zoom.xpro", "com.microsoft.teams", "com.microsoft.teams2",
    "com.apple.FaceTime", "com.tinyspeck.slackmacgap",
]
private let neverHideNames = ["zoom", "webex", "teams", "facetime", "google meet"]

private func isMeetingApp(_ app: NSRunningApplication) -> Bool {
    if let id = app.bundleIdentifier, neverHideBundleIDs.contains(id) { return true }
    let name = app.localizedName?.lowercased() ?? ""
    return neverHideNames.contains { name.contains($0) }
}

private struct WindowDump {
    let all: [WindowSnapshot]
    let onScreen: [WindowSnapshot]
    // Layer-0 windows front to back. Hiding needs this layout to stay stable,
    // and a change in it (closing, moving, or reordering windows) can expose
    // windows of apps that are currently hidden.
    var layout: [WindowSnapshot] { onScreen.filter { $0.layer == 0 } }
}

private func windowDump() -> WindowDump? {
    guard let records = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        return nil
    }
    var all: [WindowSnapshot] = []
    var onScreen: [WindowSnapshot] = []
    for record in records {
        guard let id = record[kCGWindowNumber as String] as? CGWindowID,
              let pid = record[kCGWindowOwnerPID as String] as? Int32,
              let bounds = record[kCGWindowBounds as String] as? [String: Any],
              let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              !frame.isEmpty, !frame.isInfinite, !frame.isNull,
              frame.origin.x.isFinite, frame.origin.y.isFinite,
              frame.width.isFinite, frame.height.isFinite,
              let layer = record[kCGWindowLayer as String] as? Int,
              let alpha = record[kCGWindowAlpha as String] as? Double else { continue }
        let snapshot = WindowSnapshot(id: id, ownerPID: pid, frame: frame, layer: layer, alpha: alpha)
        all.append(snapshot)
        // kCGWindowIsOnscreen is an optional key that is only present on windows
        // of the active Space (verified against .optionOnScreenOnly); absence means
        // off screen. If the split ever comes back empty while windows exist, the
        // key semantics changed: refuse to scan rather than hide wrongly.
        if (record[kCGWindowIsOnscreen as String] as? Bool) == true {
            onScreen.append(snapshot)
        }
    }
    if onScreen.isEmpty && !all.isEmpty { return nil }
    return WindowDump(all: all, onScreen: onScreen)
}

private actor ApplicationHider {
    private var tracker = HiddenWindowTracker()
    private var otherSpace = OtherSpaceWindows()
    private var hiddenByUs: Set<Int32> = []
    private var lastLayout: [WindowSnapshot]?
    private var lastAutoReveal: Double = 0

    func reset() {
        tracker = HiddenWindowTracker()
    }

    // The active Space changed: windows we could see may now live on another
    // Space, and anything hidden may be visible there.
    func spaceChanged() {
        otherSpace.spaceDidChange()
        unhideAll()
    }

    func unhideAll() {
        for pid in hiddenByUs {
            NSRunningApplication(processIdentifier: pid)?.unhide()
        }
        hiddenByUs.removeAll()
        tracker = HiddenWindowTracker()
    }

    // Returns true when something changed or was hidden (keep scanning fast).
    func scan(displays: [CGRect], applicationPIDs: Set<Int32>) -> Bool {
        guard !displays.isEmpty, let dump = windowDump() else {
            reset()
            return false
        }
        let now = ProcessInfo.processInfo.systemUptime
        otherSpace.update(onScreen: Set(dump.onScreen.map(\.id)), live: Set(dump.all.map(\.id)))
        hiddenByUs = hiddenByUs.filter { NSRunningApplication(processIdentifier: $0)?.isHidden == true }

        // A changed layout may have exposed windows of an app we hid. Reveal what
        // we hid and let the normal path re-evaluate; rate-limited because window
        // layouts of unrelated apps also change. Keeping lastLayout stale on the
        // deferred path makes the reveal fire as soon as the limit allows.
        if let last = lastLayout, last != dump.layout, !hiddenByUs.isEmpty {
            if now - lastAutoReveal >= 5 {
                lastAutoReveal = now
                unhideAll()
                lastLayout = nil
            }
            return true
        }
        lastLayout = dump.layout

        let candidates = hiddenApplicationPIDs(dump.all, onScreen: dump.onScreen, displays: displays)
            .intersection(applicationPIDs)
            .subtracting(otherSpace.ownerPIDs(of: dump.all))
        let hidden = dump.all.filter { $0.layer == 0 && candidates.contains($0.ownerPID) }
        let ready = tracker.update(hidden, now: now)
        var pending = Dictionary(grouping: hidden, by: \.ownerPID)
        var acted = false

        // Hiding can expose another app, so re-read the window stack before each
        // hide, and cap the work per scan.
        for _ in 0..<3 {
            guard !pending.isEmpty, let fresh = windowDump() else { break }
            lastLayout = fresh.layout
            let freshVisible = visibleApplicationPIDs(fresh.onScreen, displays: displays)
            var hidThisPass = false
            for (pid, records) in pending {
                guard records.allSatisfy({ ready.contains(WindowIdentity(id: $0.id, ownerPID: pid)) }),
                      let app = NSRunningApplication(processIdentifier: pid),
                      !app.isActive, !app.isHidden, !app.isTerminated,
                      !freshVisible.contains(pid) else { continue }
                if app.hide() {
                    hiddenByUs.insert(pid)
                    pending.removeValue(forKey: pid)
                    acted = true
                    hidThisPass = true
                    break
                }
            }
            if !hidThisPass { break }
        }
        // Our own hides changed the on-screen set; absorb that change so it is
        // not mistaken for an exposure of hidden windows.
        if acted { lastLayout = nil }
        return acted
    }
}

@main
@MainActor
final class AutoHide: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var pauseItem: NSMenuItem!
    private var timer: Timer?
    private let hider = ApplicationHider()
    private var scanning = false
    private var sleeping = false
    private var sessionInactive = false
    private var paused = false
    private var interval: TimeInterval = 1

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
        let unhide = menu.addItem(withTitle: "Unhide All", action: #selector(unhideAll(_:)), keyEquivalent: "u")
        unhide.target = self
        pauseItem = menu.addItem(withTitle: "Pause Hiding", action: #selector(togglePause(_:)), keyEquivalent: "p")
        pauseItem.target = self
        menu.addItem(.separator())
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
        scheduleTick()
        NSLog("Auto Hide started (native app hiding)")
    }

    // One-shot timer so the cadence can slow down when nothing changes.
    private func scheduleTick() {
        timer?.invalidate()
        let timer = Timer.scheduledTimer(timeInterval: interval, target: self, selector: #selector(tick),
                                         userInfo: nil, repeats: false)
        timer.tolerance = interval * 0.2
        self.timer = timer
    }

    @objc private func unhideAll(_ sender: Any?) {
        interval = 1
        Task { await hider.unhideAll() }
    }

    @objc private func togglePause(_ sender: Any?) {
        paused.toggle()
        pauseItem.title = paused ? "Resume Hiding" : "Pause Hiding"
        interval = 1
        if paused { Task { await hider.unhideAll() } }
    }

    @objc private func workspaceChanged(_ notification: Notification) {
        switch notification.name {
        case NSWorkspace.screensDidSleepNotification: sleeping = true
        case NSWorkspace.screensDidWakeNotification: sleeping = false
        case NSWorkspace.sessionDidResignActiveNotification: sessionInactive = true
        case NSWorkspace.sessionDidBecomeActiveNotification: sessionInactive = false
        case NSWorkspace.activeSpaceDidChangeNotification:
            interval = 1
            Task { await hider.spaceChanged() }
            return
        default: break
        }
        interval = 1
        Task { await hider.reset() }
    }

    @objc private func tick() {
        defer { scheduleTick() }
        guard !scanning else { return }
        guard !paused, !sleeping, !sessionInactive, NSEvent.pressedMouseButtons == 0 else {
            Task { await hider.reset() }
            return
        }
        let displays = NSScreen.screens.compactMap { screen -> CGRect? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            return CGDisplayBounds(number.uint32Value)
        }
        let pids = Set(NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isActive && !$0.isHidden && !isMeetingApp($0)
        }.map(\.processIdentifier))
        scanning = true
        Task {
            let busy = await hider.scan(displays: displays, applicationPIDs: pids)
            scanning = false
            interval = busy ? 1 : min(interval + 1, 3)
        }
    }
}
