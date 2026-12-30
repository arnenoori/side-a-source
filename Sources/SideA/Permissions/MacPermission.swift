import AppKit
import ApplicationServices
import CoreGraphics

/// A macOS permission kept as a list of apps in System Settings, which an app can be dropped into.
enum MacPermission: Equatable {
    case accessibility
    case screenRecording

    var granted: Bool {
        switch self {
        case .accessibility: AXIsProcessTrusted()
        case .screenRecording: CGPreflightScreenCaptureAccess()
        }
    }

    var settings: URL? {
        let pane = self == .accessibility ? "Privacy_Accessibility" : "Privacy_ScreenCapture"
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")
    }

    /// macOS's own question. It puts Side A in the list with its switch off.
    func askTheMac() {
        switch self {
        case .accessibility: AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        case .screenRecording: CGRequestScreenCaptureAccess()
        }
    }
}
