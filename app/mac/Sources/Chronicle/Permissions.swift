import AppKit
import ApplicationServices

/// Screen Recording and Accessibility. The engine runs as this app's child process, so macOS attributes its
/// capture to Chronicle.app and it inherits these grants.
enum Permissions {
    static var screen: Bool { CGPreflightScreenCaptureAccess() }
    static var accessibility: Bool { AXIsProcessTrusted() }

    /// Ask for whatever is missing. Each system prompt is shown at most once per launch, because
    /// CGRequestScreenCaptureAccess can prompt again even after the user has switched Chronicle on.
    private static var asked = false

    static func requestMissing() {
        guard !asked else { return }
        asked = true
        if !screen { _ = CGRequestScreenCaptureAccess() }
        if !accessibility {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
    }

    static func openPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}
