@preconcurrency import ApplicationServices
import CoreGraphics
import TeccCore

enum Permissions {
    static func current() -> PermissionStatus {
        PermissionStatus(
            accessibility: AXIsProcessTrusted(),
            input: CGPreflightPostEventAccess(),
            screen: CGPreflightScreenCaptureAccess(),
            listening: CGPreflightListenEventAccess()
        )
    }

    /// Shows macOS's own prompt for each grant that is still missing.
    static func requestMissing() {
        let status = current()
        if !status.accessibility {
            let prompt = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            _ = AXIsProcessTrustedWithOptions([prompt: true] as CFDictionary)
        }
        if !status.input { _ = CGRequestPostEventAccess() }
        if !status.screen { _ = CGRequestScreenCaptureAccess() }
        if !status.listening { _ = CGRequestListenEventAccess() }
    }
}
