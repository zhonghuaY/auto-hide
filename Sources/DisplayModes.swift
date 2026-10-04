import AppKit
import CoreGraphics

// Fewer composited frames per second directly reduce WindowServer CPU. This
// lists same-resolution refresh-rate variants for each display and applies one
// through the public display-configuration API.
enum DisplayModes {
    struct Option: Equatable {
        let displayID: CGDirectDisplayID
        let displayName: String
        let refreshRate: Double
        let isCurrent: Bool
    }

    static func displays() -> [(id: CGDirectDisplayID, name: String, current: CGDisplayMode?)] {
        NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let id = number.uint32Value
            return (id, screen.localizedName, CGDisplayCopyDisplayMode(id))
        }
    }

    // Only options that keep the current pixel dimensions count.
    static func options() -> [Option] {
        var result: [Option] = []
        for display in displays() {
            guard let current = display.current,
                  let modes = CGDisplayCopyAllDisplayModes(display.id, nil) as? [CGDisplayMode] else { continue }
            var seen: Set<Double> = []
            var displayOptions: [Option] = []
            for mode in modes where mode.width == current.width && mode.height == current.height {
                let rate = mode.refreshRate == 0 ? 60 : mode.refreshRate
                guard !seen.contains(rate) else { continue }
                seen.insert(rate)
                displayOptions.append(Option(displayID: display.id, displayName: display.name,
                                             refreshRate: rate,
                                             isCurrent: rate == (current.refreshRate == 0 ? 60 : current.refreshRate)))
            }
            displayOptions.sort { $0.refreshRate < $1.refreshRate }
            result.append(contentsOf: displayOptions)
        }
        return result
    }

    static func apply(displayID: CGDirectDisplayID, refreshRate: Double) -> Bool {
        guard let current = CGDisplayCopyDisplayMode(displayID),
              let modes = CGDisplayCopyAllDisplayModes(displayID, nil) as? [CGDisplayMode],
              let target = modes.first(where: {
                  $0.width == current.width && $0.height == current.height
                      && ($0.refreshRate == 0 ? 60 : $0.refreshRate) == refreshRate
              }) else { return false }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return false }
        let result = CGConfigureDisplayWithDisplayMode(config, displayID, target, nil)
        guard result == .success else {
            CGCancelDisplayConfiguration(config)
            return false
        }
        return CGCompleteDisplayConfiguration(config, .permanently) == .success
    }
}
