import CoreGraphics

struct WindowSnapshot: Equatable, Sendable {
    let id: CGWindowID
    let ownerPID: Int32
    let frame: CGRect
    let layer: Int
    let alpha: Double
}

// WindowServer lists even completely covered windows as "on screen".
// Subtract the windows above each window from its area on every display.
func coveredWindowIDs(_ windows: [WindowSnapshot], displays: [CGRect]) -> Set<CGWindowID> {
    var covered = Set<CGWindowID>()
    var occluders: [CGRect] = []

    for window in windows {
        if window.alpha == 0 || !hasVisibleArea(window.frame, displays: displays, occluders: occluders) {
            covered.insert(window.id)
        }
        // ponytail: bounds assume opaque rectangular content; per-pixel transparency
        // would require screen capture permission. Ignore faded windows and system overlays.
        if window.layer == 0 && window.alpha == 1 {
            occluders.append(window.frame)
        }
    }
    return covered
}

// PIDs with at least one window the user can actually see.
func visibleApplicationPIDs(_ onScreen: [WindowSnapshot], displays: [CGRect]) -> Set<Int32> {
    let covered = coveredWindowIDs(onScreen, displays: displays)
    // A menu-bar icon is not a visible document or floating window.
    let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
    return Set(onScreen.lazy.filter { $0.layer != statusLayer && !covered.contains($0.id) }.map(\.ownerPID))
}

// Apps whose document windows exist but none of their windows is visible.
func hiddenApplicationPIDs(_ all: [WindowSnapshot], visiblePIDs: Set<Int32>) -> Set<Int32> {
    Set(all.lazy.filter { $0.layer == 0 }.map(\.ownerPID)).subtracting(visiblePIDs)
}

func hiddenApplicationPIDs(_ all: [WindowSnapshot], onScreen: [WindowSnapshot], displays: [CGRect]) -> Set<Int32> {
    hiddenApplicationPIDs(all, visiblePIDs: visibleApplicationPIDs(onScreen, displays: displays))
}

private func hasVisibleArea(_ frame: CGRect, displays: [CGRect], occluders: [CGRect]) -> Bool {
    var remaining = displays.map { frame.intersection($0) }.filter { !$0.isEmpty && !$0.isNull }
    var next: [CGRect] = []

    for occluder in occluders {
        next.removeAll(keepingCapacity: true)
        for piece in remaining {
            let overlap = piece.intersection(occluder)
            guard !overlap.isNull && !overlap.isEmpty else {
                next.append(piece)
                continue
            }
            if overlap.minY > piece.minY {
                next.append(CGRect(x: piece.minX, y: piece.minY, width: piece.width, height: overlap.minY - piece.minY))
            }
            if overlap.maxY < piece.maxY {
                next.append(CGRect(x: piece.minX, y: overlap.maxY, width: piece.width, height: piece.maxY - overlap.maxY))
            }
            if overlap.minX > piece.minX {
                next.append(CGRect(x: piece.minX, y: overlap.minY, width: overlap.minX - piece.minX, height: overlap.height))
            }
            if overlap.maxX < piece.maxX {
                next.append(CGRect(x: overlap.maxX, y: overlap.minY, width: piece.maxX - overlap.maxX, height: overlap.height))
            }
        }
        swap(&remaining, &next)
        if remaining.isEmpty { return false }
        // Every occluder can split each remaining piece in four. If a pathological
        // layout blows up the piece count, stay conservative and call the window
        // visible rather than hide its app.
        if remaining.count > 32 { return true }
    }
    return !remaining.isEmpty
}

// Windows on another Mission Control Space are not composited at all, so hiding
// their apps gains no compositor work and surprises the user when they switch
// back. Track which windows live on another Space and leave their apps alone.
struct OtherSpaceWindows {
    private var otherSpace: Set<CGWindowID> = []
    private var lastOnScreen: Set<CGWindowID> = []

    // The active Space changed: everything visible was on the Space we left.
    mutating func spaceDidChange() {
        otherSpace.formUnion(lastOnScreen)
    }

    // Called after every scan: forget closed windows and windows that are
    // visible again. A window that merely minimises disappears without a Space
    // change and is deliberately not treated as an other-Space window.
    mutating func update(onScreen: Set<CGWindowID>, live: Set<CGWindowID>) {
        otherSpace.formIntersection(live)
        otherSpace.subtract(onScreen)
        lastOnScreen = onScreen
    }

    func ownerPIDs(of windows: [WindowSnapshot]) -> Set<Int32> {
        Set(windows.lazy.filter { otherSpace.contains($0.id) }.map(\.ownerPID))
    }
}

struct WindowIdentity: Hashable, Sendable {
    let id: CGWindowID
    let ownerPID: Int32
}

struct HiddenWindowTracker {
    private var hidden: [WindowIdentity: (frame: CGRect, since: Double)] = [:]

    mutating func update(_ windows: [WindowSnapshot], now: Double) -> Set<WindowIdentity> {
        var next: [WindowIdentity: (frame: CGRect, since: Double)] = [:]
        var ready = Set<WindowIdentity>()
        for window in windows {
            let key = WindowIdentity(id: window.id, ownerPID: window.ownerPID)
            let previous = hidden[key]
            let since = previous?.frame == window.frame ? previous!.since : now
            next[key] = (window.frame, since)
            if now - since >= 1 { ready.insert(key) }
        }
        hidden = next
        return ready
    }
}
