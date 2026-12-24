import Foundation

/// What `--self-test` concludes from what it saw. Here so that it has tests.
public enum SelfTestChecks {
    /// Whether a look was at this window of this app.
    public static func isLook(_ state: ScreenState, atWindow window: String, of bundleID: String) -> Bool {
        !bundleID.isEmpty && !window.isEmpty && state.bundleID == bundleID && state.windowTitle == window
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
