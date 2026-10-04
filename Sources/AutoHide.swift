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

struct ScanResult {
    var busy = false
    var wsCPUPercent: Double = 0
    var hiddenCount = 0
    var parkedCount = 0
    var deadPixels: Double = 0
    var apps: [AppArea] = []
}

private actor ApplicationHider {
    private var tracker = HiddenWindowTracker()
    private var tidyTracker = HiddenWindowTracker()
    private var otherSpace = OtherSpaceWindows()
    private var hiddenByUs: Set<Int32> = []
    private var minimizedByUs: [WindowIdentity: CGRect] = [:]
    private var lastLayout: [WindowSnapshot]?
    private var lastAutoReveal: Double = 0
    private var deepTidy = false
    private var cpuMonitor: WindowServerCPUMonitor?

    init() {
        cpuMonitor = WindowServerCPUMonitor()
    }

    func reset() {
        tracker = HiddenWindowTracker()
    }

    // The active Space changed: windows we could see may now live on another
    // Space, and anything hidden or parked may be visible there.
    func spaceChanged() {
        otherSpace.spaceDidChange()
        showEverything()
    }

    func appBecameActive(_ pid: Int32) {
        tracker = HiddenWindowTracker()
        // A parked window must come back when its app is activated, or the app
        // would unhide with nothing to show.
        restoreMinimized(pid: pid)
    }

    func showEverything() {
        unhideAll()
        restoreMinimized()
    }

    func unhideAll() {
        for pid in hiddenByUs {
            NSRunningApplication(processIdentifier: pid)?.unhide()
        }
        hiddenByUs.removeAll()
        tracker = HiddenWindowTracker()
    }

    func setDeepTidy(_ on: Bool) {
        deepTidy = on
        if !on { restoreMinimized() }
    }

    private func restoreMinimized(pid: Int32? = nil) {
        guard !minimizedByUs.isEmpty else { return }
        let keys = minimizedByUs.keys.filter { pid == nil || $0.ownerPID == pid }
        for key in keys {
            if let frame = minimizedByUs[key] {
                _ = WindowMinimizer.setMinimized(pid: key.ownerPID, frame: frame, minimized: false)
            }
            minimizedByUs.removeValue(forKey: key)
        }
    }

    func scan(displays: [CGRect], applicationPIDs: Set<Int32>, frontmostPID: Int32?) -> ScanResult {
        guard !displays.isEmpty, let dump = windowDump() else {
            reset()
            return ScanResult()
        }
        let now = ProcessInfo.processInfo.systemUptime
        cpuMonitor?.sample(now: now)
        let wsCPU = cpuMonitor?.percent ?? 0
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
            return ScanResult(busy: true, wsCPUPercent: wsCPU)
        }
        lastLayout = dump.layout

        let candidates = hiddenApplicationPIDs(dump.all, onScreen: dump.onScreen, displays: displays, frontmostPID: frontmostPID)
            .intersection(applicationPIDs)
            .subtracting(otherSpace.ownerPIDs(of: dump.all))
        let hidden = dump.all.filter { $0.layer == 0 && candidates.contains($0.ownerPID) }
        // When WindowServer is hot, settle faster so dead surfaces leave sooner.
        let ready = tracker.update(hidden, now: now, stableFor: wsCPU >= 25 ? 0.5 : 1)
        var pending = Dictionary(grouping: hidden, by: \.ownerPID)
        var acted = false

        // Hiding can expose another app, so re-read the window stack before each
        // hide, and cap the work per scan.
        for _ in 0..<3 {
            guard !pending.isEmpty, let fresh = windowDump() else { break }
            lastLayout = fresh.layout
            let freshVisible = visibleApplicationPIDs(fresh.onScreen, displays: displays, frontmostPID: frontmostPID)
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

        // Deep Tidy: park covered background windows (minimise them) after they
        // have been invisible for minutes. A minimised window keeps only a static
        // Dock thumbnail, so the compositor stops working on it.
        var tidied = false
        if deepTidy, WindowMinimizer.isTrusted {
            let coveredIDs = coveredWindowIDs(dump.onScreen, displays: displays, frontmostPID: frontmostPID)
            let tidyCandidates = dump.onScreen.filter {
                $0.layer == 0 && applicationPIDs.contains($0.ownerPID)
                    && !hiddenByUs.contains($0.ownerPID)
                    && (coveredIDs.contains($0.id) || $0.alpha == 0)
            }
            let tidyReady = tidyTracker.update(tidyCandidates, now: now, stableFor: 180)
            for window in tidyCandidates {
                let key = WindowIdentity(id: window.id, ownerPID: window.ownerPID)
                guard tidyReady.contains(key), minimizedByUs[key] == nil else { continue }
                if WindowMinimizer.setMinimized(pid: window.ownerPID, frame: window.frame, minimized: true) {
                    minimizedByUs[key] = window.frame
                    tidied = true
                }
            }
        }

        // Our own hides and parked windows changed the on-screen set; absorb that
        // change so it is not mistaken for an exposure of hidden windows.
        if acted || tidied { lastLayout = nil }

        var result = ScanResult(busy: acted || tidied, wsCPUPercent: wsCPU,
                                hiddenCount: hiddenByUs.count, parkedCount: minimizedByUs.count)
        let areas = areaReports(dump.all, onScreen: dump.onScreen, displays: displays, frontmostPID: frontmostPID)
        result.deadPixels = areas.reduce(0) { $0 + $1.coveredPixels }
        result.apps = areas
        return result
    }
}

private final class DisplayModeTarget {
    let displayID: CGDirectDisplayID
    let refreshRate: Double
    init(_ displayID: CGDirectDisplayID, _ refreshRate: Double) {
        self.displayID = displayID
        self.refreshRate = refreshRate
    }
}

@main
@MainActor
final class AutoHide: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var pauseItem: NSMenuItem!
    private var deepTidyItem: NSMenuItem!
    private var reportMenu = NSMenu()
    private var compositorMenu = NSMenu()
    private var displaysMenu = NSMenu()
    private var timer: Timer?
    private let hider = ApplicationHider()
    private var scanning = false
    private var sleeping = false
    private var sessionInactive = false
    private var paused = false
    private var deepTidy = false
    private var interval: TimeInterval = 1
    private var latestResult: ScanResult?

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
        deepTidyItem = menu.addItem(withTitle: deepTidyTitle, action: #selector(toggleDeepTidy(_:)), keyEquivalent: "d")
        deepTidyItem.target = self
        deepTidyItem.state = .off
        menu.addItem(.separator())

        for (title, submenu) in [("Report", reportMenu), ("Compositor", compositorMenu), ("Displays", displaysMenu)] {
            let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
            submenu.delegate = self
            item.submenu = submenu
        }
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

    private var deepTidyTitle: String {
        if deepTidy && !WindowMinimizer.isTrusted { return "Deep Tidy (needs Accessibility)" }
        return "Deep Tidy (park covered windows)"
    }

    // MARK: - Menu actions

    @objc private func unhideAll(_ sender: Any?) {
        interval = 1
        Task { await hider.showEverything() }
    }

    @objc private func togglePause(_ sender: Any?) {
        paused.toggle()
        pauseItem.title = paused ? "Resume Hiding" : "Pause Hiding"
        interval = 1
        if paused { Task { await hider.showEverything() } }
    }

    @objc private func toggleDeepTidy(_ sender: Any?) {
        deepTidy.toggle()
        if deepTidy && !WindowMinimizer.isTrusted { WindowMinimizer.requestTrust() }
        Task { await hider.setDeepTidy(deepTidy) }
        deepTidyItem.title = deepTidyTitle
        deepTidyItem.state = deepTidy ? .on : .off
        interval = 1
    }

    @objc private func toggleCompositor(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let setting = CompositorSettings(rawValue: raw) else { return }
        setting.set(!setting.isEnabled)
        rebuildCompositor(compositorMenu)
    }

    @objc private func toggleQuietMode(_ sender: Any?) {
        let quiet = CompositorSettings.allCases.allSatisfy(\.isEnabled)
        if quiet {
            // Relax the reversible ones; leaving Stage Manager disabled is the
            // safe default, so this never turns it on.
            for setting in [CompositorSettings.reduceTransparency, .reduceMotion, .dockAutoHide] {
                setting.set(false)
            }
        } else {
            for setting in CompositorSettings.allCases { setting.set(true) }
        }
        rebuildCompositor(compositorMenu)
    }

    @objc private func applyDisplayMode(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? DisplayModeTarget else { return }
        interval = 1
        _ = DisplayModes.apply(displayID: target.displayID, refreshRate: target.refreshRate)
    }

    // MARK: - Dynamic submenus

    private func rebuildReport(_ menu: NSMenu) {
        menu.removeAllItems()
        let result = latestResult
        menu.addItem(withTitle: String(format: "WindowServer CPU: %.0f%%", result?.wsCPUPercent ?? 0),
                     action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(withTitle: "Hidden apps: \(result?.hiddenCount ?? 0) · Parked windows: \(result?.parkedCount ?? 0)",
                     action: nil, keyEquivalent: "").isEnabled = false
        menu.addItem(withTitle: String(format: "Covered area on screen: %.1f Mpx", (result?.deadPixels ?? 0) / 1_000_000),
                     action: nil, keyEquivalent: "").isEnabled = false
        if let apps = result?.apps, !apps.isEmpty {
            menu.addItem(.separator())
            for area in apps.prefix(6) {
                let name = NSRunningApplication(processIdentifier: area.pid)?.localizedName ?? "pid \(area.pid)"
                let title = String(format: "%@ — %.1f Mpx covered, %.1f Mpx visible",
                                   name, area.coveredPixels / 1_000_000, area.visiblePixels / 1_000_000)
                menu.addItem(withTitle: title, action: nil, keyEquivalent: "").isEnabled = false
            }
        }
    }

    private func rebuildCompositor(_ menu: NSMenu) {
        menu.removeAllItems()
        for setting in CompositorSettings.allCases {
            let item = menu.addItem(withTitle: setting.title, action: #selector(toggleCompositor(_:)), keyEquivalent: "")
            item.target = self
            item.state = setting.isEnabled ? .on : .off
            item.representedObject = setting.rawValue
        }
        menu.addItem(.separator())
        let quiet = CompositorSettings.allCases.allSatisfy(\.isEnabled)
        let item = menu.addItem(withTitle: quiet ? "Relax Quiet Mode" : "Enable Quiet Mode",
                                action: #selector(toggleQuietMode(_:)), keyEquivalent: "")
        item.target = self
    }

    private func rebuildDisplays(_ menu: NSMenu) {
        menu.removeAllItems()
        var lastDisplay: CGDirectDisplayID?
        for option in DisplayModes.options() {
            if option.displayID != lastDisplay {
                if lastDisplay != nil { menu.addItem(.separator()) }
                lastDisplay = option.displayID
            }
            let title = String(format: "%@ — %.0f Hz%@", option.displayName, option.refreshRate,
                               option.isCurrent ? " (current)" : "")
            let item = menu.addItem(withTitle: title,
                                    action: option.isCurrent ? nil : #selector(applyDisplayMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = DisplayModeTarget(option.displayID, option.refreshRate)
        }
    }

    // MARK: - Workspace and scanning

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
        case NSWorkspace.didActivateApplicationNotification:
            interval = 1
            let pid = (notification.object as? NSRunningApplication)?.processIdentifier ?? 0
            Task { await hider.appBecameActive(pid) }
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
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        scanning = true
        Task {
            let result = await hider.scan(displays: displays, applicationPIDs: pids, frontmostPID: frontmostPID)
            scanning = false
            latestResult = result
            // Fast cadence while something is changing or WindowServer is hot;
            // stretch up to 5s when the desktop is quiet.
            interval = (result.busy || result.wsCPUPercent >= 25) ? 1 : min(interval + 1, 5)
        }
    }
}

extension AutoHide: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === reportMenu { rebuildReport(menu) }
        else if menu === compositorMenu { rebuildCompositor(menu) }
        else if menu === displaysMenu { rebuildDisplays(menu) }
    }
}
