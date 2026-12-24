import Testing
@testable import TeccCore

struct SelfTestChecksTests {
    @Test func onlyALookAtTheTargetsWindowCounts() {
        func isTarget(_ bundleID: String, _ title: String) -> Bool {
            let state = ScreenState(stateID: "1", bundleID: bundleID, appName: "Tecc", windowTitle: title, controls: [])
            return SelfTestChecks.isLook(state, atWindow: "Target", of: "local.tecc.app")
        }
        #expect(isTarget("local.tecc.app", "Target"))
        #expect(!isTarget("com.apple.mail", "Target"))
        #expect(!isTarget("local.tecc.app", "Target 2"))
        #expect(!isTarget("local.tecc.app", ""))
        #expect(!isTarget("", "Target"))
    }

    private func result(returned: Double, changes: [Double], outcome: ActionOutcome = .unknown) -> Double? {
        guard case .took(let time) = SelfTestChecks.stopResult(
            stopped: 10, returned: returned, changes: changes, outcome: outcome
        ) else { return nil }
        return time.rounded()
    }

    @Test func aStopLastsUntilTheLastCharacterOrTheReturn() {
        #expect(result(returned: 10.05, changes: [9.9, 10.12]) == 120)
        #expect(result(returned: 10.2, changes: [9.9, 10.12]) == 200)
        #expect(result(returned: 10.2, changes: [9.9]) == 200)
    }

    @Test func aStopThatStoppedNothingIsNoMeasurement() {
        #expect(result(returned: 9.99, changes: [9.9]) == nil)
        #expect(result(returned: 10.1, changes: [9.9], outcome: .done) == nil)
        #expect(result(returned: 10.1, changes: [9.9], outcome: .refused("No")) == nil)
        #expect(result(returned: 10.1, changes: []) == nil)
        #expect(result(returned: 10.1, changes: [10.05]) == nil)
    }
}
