import CoreGraphics

@main
struct WindowVisibilityTests {
    static func main() {
        let display = CGRect(x: 0, y: 0, width: 100, height: 100)
        func window(_ id: CGWindowID, _ frame: CGRect, alpha: Double = 1, layer: Int = 0, pid: Int32 = 1) -> WindowSnapshot {
            WindowSnapshot(id: id, ownerPID: pid, frame: frame, layer: layer, alpha: alpha)
        }
        // target is a background app's window; left/right belong to the
        // frontmost app (pid 1) and may cover it.
        let target = window(3, display, pid: 3)
        let left = window(1, CGRect(x: 0, y: 0, width: 50, height: 100))
        let right = window(2, CGRect(x: 50, y: 0, width: 50, height: 100))

        assert(coveredWindowIDs([left, right, target], displays: [display], frontmostPID: 1) == [3], "Separate windows can jointly cover a window")
        assert(coveredWindowIDs([left, target], displays: [display], frontmostPID: 1).isEmpty, "Partly visible windows must stay open")
        let almostAll = window(1, CGRect(x: 0, y: 0, width: 99.5, height: 100))
        assert(coveredWindowIDs([almostAll, target], displays: [display], frontmostPID: 1).isEmpty, "Even a thin visible strip counts")
        let topRight = window(2, CGRect(x: 50, y: 0, width: 50, height: 50))
        assert(coveredWindowIDs([left, topRight, target], displays: [display], frontmostPID: 1).isEmpty, "A bounding-box union must not fill an uncovered corner")
        assert(coveredWindowIDs([window(1, display, alpha: 0.5), target], displays: [display], frontmostPID: 1).isEmpty, "Translucent windows do not cover windows behind them")
        assert(coveredWindowIDs([window(1, display, layer: 25), target], displays: [display], frontmostPID: 1).isEmpty, "Menus and system overlays must not trigger hiding")

        // Regression (2026-10-04, Ghostty behind a Finder pair + Discord on the
        // laptop): the window list's array order is not a z-order on macOS 27 —
        // windows below a target are listed above it. Only the frontmost app's
        // windows may cover; background windows must never count as covers.
        let backgroundCover = window(9, display, pid: 9)
        assert(coveredWindowIDs([backgroundCover, target], displays: [display], frontmostPID: 1).isEmpty,
               "Background windows must not cover each other: list order is not z-order")
        assert(coveredWindowIDs([backgroundCover, target], displays: [display], frontmostPID: 9) == [3],
               "The frontmost app's windows do cover the background window")
        let tinyTool = window(30, CGRect(x: 10, y: 2, width: 50, height: 20), pid: 3)
        assert(coveredWindowIDs([window(8, CGRect(x: 0, y: 0, width: 100, height: 30), pid: 1), tinyTool],
                                displays: [display], frontmostPID: 1).isEmpty,
               "The frontmost app's menu-bar strip must not cover a small window")
        assert(coveredWindowIDs([backgroundCover, target], displays: [display], frontmostPID: nil).isEmpty,
               "Without a frontmost app nothing counts as covered")

        let secondDisplay = CGRect(x: -100, y: 0, width: 100, height: 100)
        let spanningTarget = window(33, CGRect(x: -50, y: 0, width: 100, height: 100), pid: 3)
        let fullCover = window(1, display)
        assert(coveredWindowIDs([spanningTarget, fullCover], displays: [display, secondDisplay], frontmostPID: 1).isEmpty, "Visibility on another monitor counts")
        assert(coveredWindowIDs([spanningTarget, fullCover], displays: [display], frontmostPID: 1) == [33], "Only the part on an attached display needs coverage")
        assert(coveredWindowIDs([window(4, CGRect(x: 200, y: 0, width: 50, height: 50))], displays: [display], frontmostPID: 1) == [4], "Entirely off-display windows are invisible")

        let cover = window(10, display, pid: 10)
        let coveredSibling = window(11, display, pid: 20)
        let visibleSibling = window(12, secondDisplay, pid: 20)
        let stack = [cover, coveredSibling, visibleSibling]
        assert(hiddenApplicationPIDs(stack, onScreen: stack, displays: [display, secondDisplay], frontmostPID: 10).isEmpty,
               "A visible sibling on another display must keep the whole app open")
        assert(hiddenApplicationPIDs(stack, onScreen: [cover, coveredSibling], displays: [display], frontmostPID: 10) == [20],
               "An app becomes eligible only when none of its windows is visible")
        let statusIcon = window(14, CGRect(x: -20, y: 0, width: 20, height: 20),
                                layer: Int(CGWindowLevelForKey(.statusWindow)), pid: 20)
        let statusStack = [statusIcon, cover, coveredSibling]
        assert(hiddenApplicationPIDs(statusStack, onScreen: statusStack, displays: [display, secondDisplay], frontmostPID: 10) == [20],
               "An app's menu-bar icon must not prevent its covered document windows from being hidden")
        let palette = window(13, secondDisplay, layer: 3, pid: 20)
        assert(hiddenApplicationPIDs([cover, coveredSibling, palette], onScreen: [palette, cover, coveredSibling],
                                     displays: [display, secondDisplay], frontmostPID: 10).isEmpty,
               "A visible floating window must keep its app open")

        // Regression (2026-10-14, BoltAI's shortcut research panel): an overlay
        // above the normal layer draws over the frontmost app's ordinary
        // windows even where the rectangles overlap, so those rectangles must
        // not count as covering it — and its app must not be hidden while the
        // overlay is up.
        let overlay = window(15, CGRect(x: 20, y: 20, width: 60, height: 40), layer: 3, pid: 20)
        assert(coveredWindowIDs([cover, overlay], displays: [display], frontmostPID: 10).isEmpty,
               "An overlay above the normal layer cannot be covered by the frontmost app's windows")
        assert(hiddenApplicationPIDs([cover, coveredSibling, overlay],
                                     onScreen: [cover, coveredSibling, overlay],
                                     displays: [display], frontmostPID: 10).isEmpty,
               "A background app showing an overlay must not be hidden")
        let statusLevelOverlay = window(16, CGRect(x: 20, y: 30, width: 60, height: 40),
                                        layer: Int(CGWindowLevelForKey(.statusWindow)), pid: 20)
        assert(hiddenApplicationPIDs([cover, coveredSibling, statusLevelOverlay],
                                     onScreen: [cover, coveredSibling, statusLevelOverlay],
                                     displays: [display], frontmostPID: 10).isEmpty,
               "A window-sized overlay at the status level is content, not a menu-bar icon")
        let fadedOverlay = window(17, CGRect(x: 20, y: 20, width: 60, height: 40), alpha: 0, layer: 3, pid: 20)
        assert(hiddenApplicationPIDs([cover, coveredSibling, fadedOverlay],
                                     onScreen: [cover, coveredSibling, fadedOverlay],
                                     displays: [display], frontmostPID: 10) == [20],
               "An invisible overlay must not keep its app open")
        let offDisplayOverlay = window(18, CGRect(x: 200, y: 20, width: 60, height: 40), layer: 3, pid: 20)
        assert(hiddenApplicationPIDs([cover, coveredSibling, offDisplayOverlay],
                                     onScreen: [cover, coveredSibling, offDisplayOverlay],
                                     displays: [display], frontmostPID: 10) == [20],
               "An off-display overlay must not keep its app open")
        // The raw function treats off-Space windows as invisible; the app layer
        // exempts other-Space windows via OtherSpaceWindows below.
        assert(hiddenApplicationPIDs([coveredSibling], onScreen: [], displays: [display], frontmostPID: 10) == [20],
               "Apps with no on-screen windows are eligible at the function level")
        let visible10 = visibleApplicationPIDs([cover, coveredSibling], displays: [display], frontmostPID: 10)
        assert(visible10 == [10], "Only the covering app is visible in a two-app stack")
        assert(hiddenApplicationPIDs([cover, coveredSibling], visiblePIDs: visible10) == [20],
               "The split helpers must agree with the combined helper")

        let spaceA = window(21, display, pid: 21)
        let spaceB = window(22, display, pid: 22)
        var spaces = OtherSpaceWindows()
        spaces.update(onScreen: [21, 22], live: [21, 22])
        spaces.spaceDidChange()
        spaces.update(onScreen: [22], live: [21, 22])
        assert(spaces.ownerPIDs(of: [spaceA, spaceB]) == [21],
               "Only the window that moved to another Space exempts its app")
        spaces.update(onScreen: [21, 22], live: [21, 22])
        assert(spaces.ownerPIDs(of: [spaceA, spaceB]).isEmpty,
               "Windows visible on the active Space must not exempt their apps")
        var minimizeCase = OtherSpaceWindows()
        minimizeCase.update(onScreen: [21], live: [21])
        minimizeCase.update(onScreen: [], live: [21])
        assert(minimizeCase.ownerPIDs(of: [spaceA]).isEmpty,
               "A minimized window without a Space change must not exempt its app")
        var closedCase = OtherSpaceWindows()
        closedCase.update(onScreen: [21], live: [21])
        closedCase.spaceDidChange()
        closedCase.update(onScreen: [], live: [])
        let recycled = window(21, display, pid: 23)
        assert(closedCase.ownerPIDs(of: [recycled]).isEmpty,
               "A recycled window ID must not inherit other-Space history")

        // Staggered strips grow the visibility pieces past the conservative cap;
        // the answer must stay correct (gaps are visible) and finish quickly.
        var strips: [WindowSnapshot] = []
        for index in 0..<40 {
            strips.append(window(100 + CGWindowID(index), CGRect(x: Double(index) * 1.5, y: 0, width: 1, height: 100), pid: 50))
        }
        strips.append(target)
        assert(coveredWindowIDs(strips, displays: [display], frontmostPID: 50).isEmpty,
               "Narrow occluder strips must not cover the window behind them")

        let areas = areaReports([left, right, target], onScreen: [left, right, target], displays: [display], frontmostPID: 1)
        assert(areas == [AppArea(pid: 3, visiblePixels: 0, coveredPixels: 10000),
                        AppArea(pid: 1, visiblePixels: 10000, coveredPixels: 0)],
               "Area report: the two covering halves stay visible, the covered window counts as dead")
        let siblingAreas = areaReports([cover, coveredSibling, visibleSibling],
                                       onScreen: [cover, coveredSibling, visibleSibling],
                                       displays: [display, secondDisplay], frontmostPID: 10)
        assert(siblingAreas.contains(AppArea(pid: 20, visiblePixels: 10000, coveredPixels: 10000)),
               "Area report: a covered window and a visible sibling split one app's areas")
        let notCovered = areaReports([left], onScreen: [left], displays: [display], frontmostPID: 1)
        assert(notCovered == [AppArea(pid: 1, visiblePixels: 5000, coveredPixels: 0)],
               "Area report: a lone window is fully visible")

        let key = WindowIdentity(id: 3, ownerPID: 3)
        var slowTracker = HiddenWindowTracker()
        assert(slowTracker.update([target], now: 0, stableFor: 180).isEmpty, "Long-stability tracking starts unsettled")
        assert(slowTracker.update([target], now: 179, stableFor: 180).isEmpty)
        assert(slowTracker.update([target], now: 180, stableFor: 180) == [key],
               "Long-stability tracking settles after the configured time")

        let minuteSeconds: Double = 1181 * 60
        assert(WindowServerCPUMonitor.parseCPUTime("1181:25.02") == minuteSeconds + 25.02, "ps MM:SS.ss parsing")
        let twoHourSeconds: Double = 2 * 3600 + 3 * 60 + 4
        assert(WindowServerCPUMonitor.parseCPUTime("2:03:04") == twoHourSeconds, "ps HH:MM:SS parsing")
        let daySeconds: Double = 86400 + 2 * 3600 + 3 * 60 + 4
        assert(WindowServerCPUMonitor.parseCPUTime("1-02:03:04") == daySeconds, "ps DD-HH:MM:SS parsing")
        assert(WindowServerCPUMonitor.parseCPUTime("garbage") == nil, "Unparseable CPU time must not crash")

        var tracker = HiddenWindowTracker()
        assert(tracker.update([target], now: 0).isEmpty, "Do not hide during transient overlap")
        assert(tracker.update([target], now: 0.9).isEmpty)
        assert(tracker.update([target], now: 1) == [key], "Stable hidden windows become eligible")
        _ = tracker.update([], now: 2)
        assert(tracker.update([target], now: 3).isEmpty, "Becoming visible clears the grace period")
        let moved = window(3, CGRect(x: 1, y: 0, width: 100, height: 100), pid: 3)
        assert(tracker.update([moved], now: 4).isEmpty, "Moving a window restarts the grace period")
        let reusedID = window(3, moved.frame, pid: 2)
        assert(tracker.update([reusedID], now: 5).isEmpty, "A recycled window ID must not inherit another process's history")
        print("Visibility, debounce, occlusion-trust, and Space-exemption regression checks passed")
    }
}
