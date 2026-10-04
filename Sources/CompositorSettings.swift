import Foundation

// One-click management of the compositor settings that measurably reduce
// WindowServer work (blur passes, animation frames, the always-on Dock layer).
// Values are read back from the preference domains so the menu always shows
// the real system state.
enum CompositorSettings: String, CaseIterable {
    case reduceTransparency
    case reduceMotion
    case dockAutoHide
    case stageManager

    var title: String {
        switch self {
        case .reduceTransparency: return "Reduce Transparency"
        case .reduceMotion: return "Reduce Motion"
        case .dockAutoHide: return "Dock Auto-Hide"
        case .stageManager: return "Disable Stage Manager"
        }
    }

    private var domain: String {
        switch self {
        case .reduceTransparency, .reduceMotion: return "com.apple.universalaccess"
        case .dockAutoHide: return "com.apple.dock"
        case .stageManager: return "com.apple.WindowManager"
        }
    }

    private var key: String {
        switch self {
        case .reduceTransparency: return "reduceTransparency"
        case .reduceMotion: return "reduceMotion"
        case .dockAutoHide: return "autohide"
        case .stageManager: return "GloballyEnabled"
        }
    }

    // Every toggle's "checked" state is the compositor-friendly state; for
    // Stage Manager that means disabled (GloballyEnabled == false).
    var isEnabled: Bool {
        let stored = CFPreferencesCopyAppValue(key as CFString, domain as CFString) as? Bool ?? false
        return self == .stageManager ? !stored : stored
    }

    func set(_ enabled: Bool) {
        let value = self == .stageManager ? !enabled : enabled
        CFPreferencesSetAppValue(key as CFString, value as CFPropertyList, domain as CFString)
        CFPreferencesAppSynchronize(domain as CFString)
        apply()
    }

    private func apply() {
        // Dock re-reads its preferences on launch; the menu bar and Stage
        // Manager pick their settings up the same way.
        var names = ["Dock"]
        if self == .reduceTransparency || self == .reduceMotion { names.append("SystemUIServer") }
        if self == .stageManager { names.append("WindowManager") }
        for name in names {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
            process.arguments = [name]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                // Nothing to restart for; the value is still written.
            }
        }
    }
}
