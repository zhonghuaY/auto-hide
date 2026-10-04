import AppKit
import ApplicationServices

// Minimising a covered window replaces its live surface with a static Dock
// thumbnail: the compositor stops working on it. Requires the Accessibility
// permission for Auto Hide (opt-in Deep Tidy only).
enum WindowMinimizer {
    static var isTrusted: Bool { AXIsProcessTrusted() }

    static func requestTrust() {
        // kAXTrustedCheckOptionPrompt is imported as shared mutable state; its
        // documented value is stable, so use the literal.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    // Match an AX window to a CGWindow by its global frame (both are top-left
    // origin full window frames).
    static func setMinimized(pid: Int32, frame: CGRect, minimized: Bool) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else { return false }
        for window in windows {
            guard let axFrame = readFrame(of: window) else { continue }
            guard abs(axFrame.origin.x - frame.origin.x) < 2,
                  abs(axFrame.origin.y - frame.origin.y) < 2,
                  abs(axFrame.width - frame.width) < 2,
                  abs(axFrame.height - frame.height) < 2 else { continue }
            return AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString,
                                                minimized ? kCFBooleanTrue : kCFBooleanFalse) == .success
        }
        return false
    }

    private static func readFrame(of window: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &positionRef) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let positionValue = positionRef, CFGetTypeID(positionValue) == AXValueGetTypeID(),
              let sizeValue = sizeRef, CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }
}
