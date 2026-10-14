import CoreGraphics

struct WindowSnapshot: Equatable, Sendable {
    let id: CGWindowID
    let ownerPID: Int32
    let frame: CGRect
    let layer: Int
    let alpha: Double
}

// The window list's array order is not a reliable z-order on macOS 27: the
// frontmost app's window is not listed first, and windows sitting below a
// target are listed above it. Treating every earlier entry as a cover hides
// apps whose sliver is genuinely visible (seen with Ghostty behind a Finder
// pair + Discord). The one stacking fact that does hold without screen capture
// is that the frontmost application's windows are above every other app's
// windows — so only those count as occluders. Background-vs-background
// overlaps stay "visible": hiding a little less is the safe direction.
func trustedOccluders(_ windows: [WindowSnapshot], frontmostPID: Int32?) -> [(id: CGWindowID, frame: CGRect)] {
    guard let frontmostPID else { return [] }
    return windows.lazy
        .filter {
            // ponytail: bounds assume opaque rectangular content; per-pixel
            // transparency would require screen capture permission. Ignore
            // faded windows and system overlays.
            $0.ownerPID == frontmostPID && $0.layer == 0 && $0.alpha == 1
                // The active app's menu-bar strip is a real layer-0 window
                // spanning the top edge; it never covers a document.
                && !($0.frame.minY <= 0 && $0.frame.height <= 32)
        }
        .map { (id: $0.id, frame: $0.frame) }
}

// WindowServer lists even completely covered windows as "on screen".
// Subtract the trusted occluders (never a window covering itself) from each
// window's area on every display.
func coveredWindowIDs(_ windows: [WindowSnapshot], displays: [CGRect], frontmostPID: Int32?) -> Set<CGWindowID> {
    let occluders = trustedOccluders(windows, frontmostPID: frontmostPID)
    var covered = Set<CGWindowID>()

    for window in windows {
        if window.alpha == 0 {
            covered.insert(window.id)
            continue
        }
        // Windows above the normal layer — overlays, HUDs, floating panels like
        // BoltAI's shortcut research panel — draw above the frontmost app's
        // ordinary windows even where the rectangles overlap, so those
        // rectangles must not count as covering them. Only windows at or below
        // the normal layer can be covered by the frontmost app's layer-0
        // windows.
        let occluderFrames: [CGRect] = window.layer > 0 ? []
            : occluders.lazy.filter { $0.id != window.id }.map(\.frame)
        if !hasVisibleArea(window.frame, displays: displays, occluders: occluderFrames) {
            covered.insert(window.id)
        }
    }
    return covered
}

// A menu-bar strip or status-item window: thin chrome hugging the top edge of
// a display. Not content — an app's menu-bar icon must not keep its covered
// document windows alive. A real overlay (a HUD or quick-input panel, even one
// at the status level) is window-sized and does keep its app open.
func isMenuBarChrome(_ window: WindowSnapshot, displays: [CGRect]) -> Bool {
    guard window.layer == Int(CGWindowLevelForKey(.statusWindow)),
          window.frame.height <= 32 else { return false }
    return displays.contains { abs(window.frame.minY - $0.minY) <= 4 }
}

// PIDs with at least one window the user can actually see.
func visibleApplicationPIDs(_ onScreen: [WindowSnapshot], displays: [CGRect], frontmostPID: Int32?) -> Set<Int32> {
    let covered = coveredWindowIDs(onScreen, displays: displays, frontmostPID: frontmostPID)
    return Set(onScreen.lazy
        .filter { !isMenuBarChrome($0, displays: displays) && !covered.contains($0.id) }
        .map(\.ownerPID))
}

// Apps whose document windows exist but none of their windows is visible.
func hiddenApplicationPIDs(_ all: [WindowSnapshot], visiblePIDs: Set<Int32>) -> Set<Int32> {
    Set(all.lazy.filter { $0.layer == 0 }.map(\.ownerPID)).subtracting(visiblePIDs)
}

func hiddenApplicationPIDs(
    _ all: [WindowSnapshot],
    onScreen: [WindowSnapshot],
    displays: [CGRect],
    frontmostPID: Int32?
) -> Set<Int32> {
    hiddenApplicationPIDs(all, visiblePIDs: visibleApplicationPIDs(onScreen, displays: displays, frontmostPID: frontmostPID))
}

func hasVisibleArea(_ frame: CGRect, displays: [CGRect], occluders: [CGRect]) -> Bool {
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

    // stableFor: how long a window must keep its frame before it counts as
    // settled (1s before hiding an app; minutes before parking a window).
    mutating func update(_ windows: [WindowSnapshot], now: Double, stableFor: Double = 1) -> Set<WindowIdentity> {
        var next: [WindowIdentity: (frame: CGRect, since: Double)] = [:]
        var ready = Set<WindowIdentity>()
        for window in windows {
            let key = WindowIdentity(id: window.id, ownerPID: window.ownerPID)
            let previous = hidden[key]
            let since = previous?.frame == window.frame ? previous!.since : now
            next[key] = (window.frame, since)
            if now - since >= stableFor { ready.insert(key) }
        }
        hidden = next
        return ready
    }
}

// Per-app compositing picture: visible pixels keep the compositor busy with live
// content; covered pixels are dead weight Auto Hide can remove.
struct AppArea: Equatable, Sendable {
    let pid: Int32
    let visiblePixels: Double
    let coveredPixels: Double
}

func areaReports(_ all: [WindowSnapshot], onScreen: [WindowSnapshot], displays: [CGRect], frontmostPID: Int32?) -> [AppArea] {
    let covered = coveredWindowIDs(onScreen, displays: displays, frontmostPID: frontmostPID)
    var visible: [Int32: Double] = [:]
    var dead: [Int32: Double] = [:]
    for window in onScreen where window.layer == 0 {
        let area = displays.reduce(0.0) { $0 + window.frame.intersection($1).width * window.frame.intersection($1).height }
        guard area > 0 else { continue }
        if covered.contains(window.id) || window.alpha == 0 {
            dead[window.ownerPID, default: 0] += area
        } else {
            visible[window.ownerPID, default: 0] += area
        }
    }
    let pids = Set(visible.keys).union(dead.keys)
    return pids.map { AppArea(pid: $0, visiblePixels: visible[$0] ?? 0, coveredPixels: dead[$0] ?? 0) }
        .sorted { $0.coveredPixels > $1.coveredPixels }
}
