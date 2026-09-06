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

func hiddenApplicationPIDs(_ all: [WindowSnapshot], onScreen: [WindowSnapshot], displays: [CGRect]) -> Set<Int32> {
    let covered = coveredWindowIDs(onScreen, displays: displays)
    // A menu-bar icon is not a visible document or floating window.
    let statusLayer = Int(CGWindowLevelForKey(.statusWindow))
    let visiblePIDs = Set(onScreen.lazy.filter { $0.layer != statusLayer && !covered.contains($0.id) }.map(\.ownerPID))
    return Set(all.lazy.filter { $0.layer == 0 }.map(\.ownerPID)).subtracting(visiblePIDs)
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
    }
    return !remaining.isEmpty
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
