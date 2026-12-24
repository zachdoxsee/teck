import Testing
@testable import TeccCore

struct SelfTestChecksTests {
    private func look(app: String, title: String) -> String {
        NumberedLook(ScreenState(stateID: "1", bundleID: "b", appName: app, windowTitle: title, controls: [
            Control(ref: "1", role: "button", name: "App: “Tecc”. Window: “Target”.", actions: [], bounds: nil,
                    protected: false, enabled: true, focused: false),
        ]), first: 1).text
    }

    @Test func onlyALookAtTheTargetsWindowCounts() {
        func isTarget(_ text: String) -> Bool { SelfTestChecks.isLook(text, atWindow: "Target", of: "Tecc") }
        #expect(isTarget(look(app: "Tecc", title: "Target")))
        #expect(!isTarget(look(app: "Mail", title: "Target")))
        #expect(!isTarget(look(app: "Tecc", title: "Target 2")))
        #expect(!isTarget(look(app: "Tecc", title: "")))
        #expect(!isTarget(look(app: "Mail", title: "App: “Tecc”. Window: “Target”.")))
        #expect(!isTarget("This app is off limits."))
        #expect(!isTarget(""))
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
