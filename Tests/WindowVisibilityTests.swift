import CoreGraphics

@main
struct WindowVisibilityTests {
    static func main() {
        let display = CGRect(x: 0, y: 0, width: 100, height: 100)
        func window(_ id: CGWindowID, _ frame: CGRect, alpha: Double = 1, layer: Int = 0, pid: Int32 = 1) -> WindowSnapshot {
            WindowSnapshot(id: id, ownerPID: pid, frame: frame, layer: layer, alpha: alpha)
        }
        let target = window(3, display)
        let left = window(1, CGRect(x: 0, y: 0, width: 50, height: 100))
        let right = window(2, CGRect(x: 50, y: 0, width: 50, height: 100))

        assert(coveredWindowIDs([left, right, target], displays: [display]) == [3], "Separate windows can jointly cover a window")
        assert(coveredWindowIDs([target, left], displays: [display]) == [1], "Only windows above the target can cover it")
        assert(coveredWindowIDs([left, target], displays: [display]).isEmpty, "Partly visible windows must stay open")
        let almostAll = window(1, CGRect(x: 0, y: 0, width: 99.5, height: 100))
        assert(coveredWindowIDs([almostAll, target], displays: [display]).isEmpty, "Even a thin visible strip counts")
        let topRight = window(2, CGRect(x: 50, y: 0, width: 50, height: 50))
        assert(coveredWindowIDs([left, topRight, target], displays: [display]).isEmpty, "A bounding-box union must not fill an uncovered corner")
        assert(coveredWindowIDs([window(1, display, alpha: 0.5), target], displays: [display]).isEmpty, "Translucent windows do not cover windows behind them")
        assert(coveredWindowIDs([window(1, display, layer: 25), target], displays: [display]).isEmpty, "Menus and system overlays must not trigger minimization")

        let secondDisplay = CGRect(x: -100, y: 0, width: 100, height: 100)
        let spanning = window(3, CGRect(x: -50, y: 0, width: 100, height: 100))
        assert(coveredWindowIDs([target, spanning], displays: [display, secondDisplay]).isEmpty, "Visibility on another monitor counts")
        assert(coveredWindowIDs([target, spanning], displays: [display]) == [3], "Only the part on an attached display needs coverage")
        assert(coveredWindowIDs([window(4, CGRect(x: 200, y: 0, width: 50, height: 50))], displays: [display]) == [4], "Entirely off-display windows are invisible")

        var tracker = HiddenWindowTracker()
        let key = WindowIdentity(id: 3, ownerPID: 1)
        assert(tracker.update([target], now: 0).isEmpty, "Do not minimize during transient overlap")
        assert(tracker.update([target], now: 0.9).isEmpty)
        assert(tracker.update([target], now: 1) == [key], "Stable hidden windows become eligible")
        _ = tracker.update([], now: 2)
        assert(tracker.update([target], now: 3).isEmpty, "Becoming visible clears the grace period")
        let moved = window(3, CGRect(x: 1, y: 0, width: 100, height: 100))
        assert(tracker.update([moved], now: 4).isEmpty, "Moving a window restarts the grace period")
        let reusedID = window(3, moved.frame, pid: 2)
        assert(tracker.update([reusedID], now: 5).isEmpty, "A recycled window ID must not inherit another process's history")
        print("Visibility and debounce regression checks passed")
    }
}
