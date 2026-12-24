import Foundation

/// What `--self-test` concludes from what it saw. Here so that it has tests.
public enum SelfTestChecks {
    /// Whether the text of a look, as the model gets it, is about this window.
    /// Only its first line counts, because the others hold names from the window.
    public static func isLook(_ text: String, atWindow window: String, of app: String) -> Bool {
        guard let app = ApprovalText.quoted(app), let window = ApprovalText.quoted(window) else { return false }
        return text.split(separator: "\n", omittingEmptySubsequences: false).first == "App: \(app). Window: \(window)."
    }

    public enum StopResult: Equatable, Sendable { case took(milliseconds: Double), invalid(String) }

    /// How long typing went on after a stop: until the last change in the
    /// field, or until the call returned if that was later. Times in seconds.
    public static func stopResult(
        stopped: TimeInterval, returned: TimeInterval, changes: [TimeInterval], outcome: ActionOutcome
    ) -> StopResult {
        guard changes.contains(where: { $0 <= stopped }) else { return .invalid("nothing was typed before the stop") }
        guard returned > stopped else { return .invalid("the typing had ended before the stop") }
        // An action that was cut short can only be unknown.
        guard outcome == .unknown else { return .invalid("the typing was not cut short: \(outcome)") }
        return .took(milliseconds: (max(returned, changes.max() ?? returned) - stopped) * 1000)
    }
}
