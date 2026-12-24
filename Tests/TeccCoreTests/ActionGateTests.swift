import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import TeccCore

// MARK: - A stand-in for the Mac and the user

private enum Event: Equatable { case look, approve, willAct, perform }

/// Fakes both sides of the gate and writes down what the gate does, in order.
/// `during` runs inside a step, so that a test can stop, change the screen or
/// call again at exactly that moment. The number counts from 1 per kind.
private final class Rig: MacControl, UserPrompts {
    private struct State {
        var screen: ScreenState
        var events: [Event] = []
        var performed: [(action: MacAction, stateID: String)] = []
        var questions: [String] = []
        var announced: [(summary: String, outline: CGRect?)] = []
        var during: (@Sendable (Event, Int) async -> Void)?
    }
    private let state: Mutex<State>
    private let answer: Bool
    private let outcome: ActionOutcome
    private let lookError: (any Error)?
    let latch = StopLatch { _ in }

    init(_ screen: ScreenState, answer: Bool = true, outcome: ActionOutcome = .done, lookError: (any Error)? = nil) {
        state = Mutex(State(screen: screen))
        self.answer = answer
        self.outcome = outcome
        self.lookError = lookError
    }

    func gate(excluded: Set<String> = ActionGate.defaultExclusions) -> ActionGate {
        ActionGate(control: self, policy: RiskPolicy(), latch: latch, prompts: self, excluded: excluded)
    }

    func during(_ work: @escaping @Sendable (Event, Int) async -> Void) { state.withLock { $0.during = work } }
    func show(_ screen: ScreenState) { state.withLock { $0.screen = screen } }

    var events: [Event] { state.withLock { $0.events } }
    var actions: [MacAction] { state.withLock { $0.performed.map(\.action) } }
    var stateIDs: [String] { state.withLock { $0.performed.map(\.stateID) } }
    var questions: [String] { state.withLock { $0.questions } }
    var announced: [(summary: String, outline: CGRect?)] { state.withLock { $0.announced } }

    private func record(_ event: Event) async {
        let (work, count) = state.withLock { state in
            state.events.append(event)
            return (state.during, state.events.count { $0 == event })
        }
        await work?(event, count)
    }

    /// Shows what is on the screen when the look ends.
    func look() async throws -> ScreenState {
        await record(.look)
        if let lookError { throw lookError }
        return state.withLock { $0.screen }
    }

    func perform(_ action: MacAction, in screen: ScreenState) async -> ActionOutcome {
        state.withLock { $0.performed.append((action, screen.stateID)) }
        await record(.perform)
        return outcome
    }

    func cancelAll() async {}

    func approve(_ summary: String) async -> Bool {
        state.withLock { $0.questions.append(summary) }
        await record(.approve)
        return answer
    }

    func willAct(_ summary: String, outline: CGRect?) async {
        state.withLock { $0.announced.append((summary, outline)) }
        await record(.willAct)
    }
}

// MARK: - Screens

private let box = CGRect(x: 0, y: 0, width: 100, height: 40)
private let inner = CGRect(x: 10, y: 10, width: 20, height: 20)
private let point = CGPoint(x: 15, y: 15)

private func control(
    _ name: String, ref: String = "1", role: String = "button", bounds: CGRect? = box,
    enabled: Bool = true, focused: Bool = false, protected: Bool = false
) -> Control {
    Control(ref: ref, role: role, name: name, actions: [], bounds: bounds,
            protected: protected, enabled: enabled, focused: focused)
}

private func screen(
    _ controls: [Control], id: String = "now", bundle: String = "com.apple.Notes", app: String = "Notes",
    title: String = "Window", complete: Bool = true
) -> ScreenState {
    ScreenState(stateID: id, bundleID: bundle, appName: app, windowTitle: title, controls: controls, isComplete: complete)
}

private let body = control("Body", role: "textarea", focused: true)
private let changed = ActionOutcome.refused("The screen changed")

private func isRefused(_ outcome: ActionOutcome) -> Bool { if case .refused = outcome { true } else { false } }

private let every: [MacAction] = [
    .press(ref: "1"), .setText(ref: "1", text: "a"), .click(point), .type("a"), .key(["a"]),
    .scroll(at: point, direction: .down, amount: 1),
]

// MARK: - Order

@Suite struct ActionGateTests {
    @Test func aHarmlessActionLooksAnnouncesAndActs() async {
        let rig = Rig(screen([control("Bold", ref: "@new")]))
        let seen = screen([control("Bold", ref: "@old")], id: "old")
        #expect(await rig.gate().perform(.press(ref: "@old"), seen: seen, modelSaysRisky: false) == .done)
        #expect(rig.events == [.look, .willAct, .perform])
        // The fresh look's IDs, never those the model saw.
        #expect(rig.actions == [.press(ref: "@new")])
        #expect(rig.stateIDs == ["now"])
        #expect(rig.announced.map(\.outline) == [box])
    }

    @Test func aRiskyActionAsksAndLooksAgain() async {
        let rig = Rig(screen([control("Send", ref: "a")], id: "first"))
        rig.during { event, _ in
            if event == .approve { rig.show(screen([control("Send", ref: "b")], id: "second")) }
        }
        let seen = screen([control("Send", ref: "old")], id: "old")
        #expect(await rig.gate().perform(.press(ref: "old"), seen: seen, modelSaysRisky: false) == .done)
        #expect(rig.events == [.look, .approve, .look, .willAct, .perform])
        #expect(rig.actions == [.press(ref: "b")])
        #expect(rig.stateIDs == ["second"])
    }

    @Test func setTextUsesTheFreshControl() async {
        let rig = Rig(screen([control("Title", ref: "b", role: "textbox")]))
        let seen = screen([control("Title", ref: "a", role: "textbox")])
        #expect(await rig.gate().perform(.setText(ref: "a", text: "hi"), seen: seen, modelSaysRisky: false) == .done)
        #expect(rig.actions == [.setText(ref: "b", text: "hi")])
    }

    @Test func theModelCanRaiseTheRisk() async {
        let state = screen([control("Bold")])
        let rig = Rig(state, answer: false)
        #expect(await rig.gate().perform(.press(ref: "1"), seen: state, modelSaysRisky: true) == .refused("You said no"))
        #expect(rig.events == [.look, .approve])
    }

    @Test(arguments: [ActionOutcome.done, .refused("No."), .unknown])
    func theOutcomeIsPassedOnAndNothingIsRetried(outcome: ActionOutcome) async {
        let state = screen([control("Bold")])
        let rig = Rig(state, outcome: outcome)
        #expect(await rig.gate().perform(.press(ref: "1"), seen: state, modelSaysRisky: false) == outcome)
        #expect(rig.actions.count == 1)
    }

    @Test func aPasswordFieldIsRefusedWithoutAsking() async {
        let state = screen([control("Password", role: "textbox", focused: true, protected: true)])
        let rig = Rig(state)
        #expect(isRefused(await rig.gate().perform(.type("a"), seen: state, modelSaysRisky: true)))
        #expect(rig.events == [.look])
    }

    @Test func aFailedLookIsAPlainRefusal() async {
        struct Broken: LocalizedError { var errorDescription: String? { "Secret title" } }
        let state = screen([control("Bold")])
        let rig = Rig(state, lookError: Broken())
        #expect(await rig.gate().perform(.press(ref: "1"), seen: state, modelSaysRisky: false)
            == .refused("The front window could not be read. Look again."))
        #expect(rig.events == [.look])
        await #expect(throws: Broken.self) { try await rig.gate().look() }
    }

    // MARK: - Stopping

    @Test func nothingHappensWhileStopped() async {
        let state = screen([control("Send")])
        let rig = Rig(state)
        rig.latch.stop(.button)
        #expect(isRefused(await rig.gate().perform(.press(ref: "1"), seen: state, modelSaysRisky: false)))
        #expect(rig.events.isEmpty)
    }

    /// Also when the user has resumed before the step ends.
    @Test(arguments: [
        [Event.look], [.look, .approve], [.look, .approve, .look], [.look, .approve, .look, .willAct],
    ], [false, true])
    private func aStopDuringAStepIsTheLastThingThatHappens(steps: [Event], resumes: Bool) async {
        let state = screen([control("Send")])
        let rig = Rig(state)
        rig.during { _, _ in
            guard rig.events == steps else { return }
            rig.latch.stop(.doubleEscape)
            if resumes { rig.latch.resumeByUser() }
        }
        #expect(await rig.gate().perform(.press(ref: "1"), seen: state, modelSaysRisky: false)
            == .refused("The user stopped Tecc."))
        #expect(rig.events == steps)
    }

    @Test(arguments: [[Event.look], [.look, .willAct]])
    private func aStopEndsAnActionThatNeedsNoApproval(steps: [Event]) async {
        let state = screen([control("Bold")])
        let rig = Rig(state)
        rig.during { _, _ in if rig.events == steps { rig.latch.stop(.mouseMoved) } }
        #expect(isRefused(await rig.gate().perform(.press(ref: "1"), seen: state, modelSaysRisky: false)))
        #expect(rig.events == steps)
    }

    /// Whoever asked is gone, so an Allow that comes later must do nothing.
    @Test(arguments: [Event.look, .approve, .willAct])
    private func cancellingTheCallerEndsTheAction(step: Event) async {
        let rig = Rig(screen([control("Send")]))
        rig.during { event, count in
            if event == step, count == 1 { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let gate = rig.gate()
        let outcome = await Task {
            await gate.perform(.press(ref: "1"), seen: screen([control("Send")]), modelSaysRisky: false)
        }.value
        #expect(outcome == .refused("The task has ended."))
        #expect(rig.events.last == step)
    }

    @Test func theCallerLearnsWhenTheUserIsBeingAsked() async {
        let rig = Rig(screen([control("Send")]))
        let heard = Mutex<[String]>([])
        rig.during { event, _ in heard.withLock { $0.append("\(event)") } }
        _ = await rig.gate().perform(.press(ref: "1"), seen: screen([control("Send")]), modelSaysRisky: false) { isOpen in
            heard.withLock { $0.append("asking \(isOpen)") }
        }
        #expect(heard.withLock { $0 } == ["look", "asking true", "approve", "asking false", "look", "willAct", "perform"])
    }

    /// Something may have been sent, so this must not become a refusal.
    @Test func aStopDuringTheActionKeepsItsOutcome() async {
        let state = screen([control("Bold")])
        let rig = Rig(state, outcome: .unknown)
        rig.during { event, _ in if event == .perform { rig.latch.stop(.mouseMoved) } }
        #expect(await rig.gate().perform(.press(ref: "1"), seen: state, modelSaysRisky: false) == .unknown)
    }

    @Test func afterResumingANewActionWorks() async {
        let state = screen([control("Bold")])
        let rig = Rig(state)
        rig.latch.stop(.button)
        rig.latch.resumeByUser()
        #expect(await rig.gate().perform(.press(ref: "1"), seen: state, modelSaysRisky: false) == .done)
    }

    // MARK: - One at a time

    @Test(arguments: [Event.look, .approve, .willAct, .perform])
    private func aSecondActionMeanwhileIsRefused(step: Event) async {
        let state = screen([control("Send")])
        let rig = Rig(state)
        let gate = rig.gate()
        let second = Mutex<ActionOutcome?>(nil)
        rig.during { event, count in
            guard event == step, count == 1 else { return }
            let outcome = await gate.perform(.press(ref: "1"), seen: state, modelSaysRisky: false)
            second.withLock { $0 = outcome }
        }
        #expect(await gate.perform(.press(ref: "1"), seen: state, modelSaysRisky: false) == .done)
        #expect(second.withLock { $0 } == .refused("Another action has not ended yet."))
        #expect(rig.events == [.look, .approve, .look, .willAct, .perform])
    }

    @Test func theNextActionWorksAfterARefusal() async {
        let state = screen([control("Send"), control("Bold", ref: "2")])
        let rig = Rig(state, answer: false)
        let gate = rig.gate()
        #expect(await gate.perform(.press(ref: "1"), seen: state, modelSaysRisky: false) == .refused("You said no"))
        #expect(await gate.perform(.press(ref: "2"), seen: state, modelSaysRisky: false) == .done)
    }

    // MARK: - Finding the target again

    @Test(arguments: [
        [control("Send")], [control("Save", role: "link")], [], [control("Save", enabled: false)],
    ])
    func aChangedMissingOrDisabledTargetIsRefused(now: [Control]) async {
        let rig = Rig(screen(now))
        let outcome = await rig.gate().perform(.press(ref: "1"), seen: screen([control("Save")]), modelSaysRisky: false)
        #expect(outcome == (now.first?.enabled == false ? .refused("That control is disabled.") : changed))
        #expect(rig.events == [.look])
    }

    @Test func aRefThatWasNotSeenIsRefused() async {
        let rig = Rig(screen([control("Bold", ref: "2")]))
        #expect(isRefused(await rig.gate().perform(.press(ref: "2"), seen: screen([control("Bold")]), modelSaysRisky: false)))
        #expect(rig.events == [.look])
    }

    @Test func theNearestOfTwoIsChosen() async {
        let rig = Rig(screen([
            control("Edit", ref: "far", bounds: box.offsetBy(dx: 0, dy: 200)),
            control("Edit", ref: "near", bounds: box.offsetBy(dx: 0, dy: 5)),
        ]))
        _ = await rig.gate().perform(.press(ref: "1"), seen: screen([control("Edit")]), modelSaysRisky: false)
        #expect(rig.actions == [.press(ref: "near")])
    }

    @Test(arguments: [
        [box.offsetBy(dx: 0, dy: 50), box.offsetBy(dx: 0, dy: -50)], [box, box], [box, nil], [nil, nil],
    ])
    func twoThatCannotBeToldApartAreRefused(bounds: [CGRect?]) async {
        let rig = Rig(screen(bounds.enumerated().map { control("Edit", ref: "\($0)", bounds: $1) }))
        #expect(isRefused(await rig.gate().perform(.press(ref: "1"), seen: screen([control("Edit")]), modelSaysRisky: false)))
        #expect(rig.events == [.look])
    }

    @Test func anOnlyMatchNeedsNoPosition() async {
        let rig = Rig(screen([control("Edit", ref: "2", bounds: nil)]))
        #expect(await rig.gate().perform(.press(ref: "1"), seen: screen([control("Edit")]), modelSaysRisky: false) == .done)
    }

    @Test(arguments: every)
    func anotherAppIsRefused(action: MacAction) async {
        let controls = [control("Bold", focused: true)]
        let rig = Rig(screen(controls, bundle: "com.apple.Safari", app: "Safari"))
        #expect(await rig.gate().perform(action, seen: screen(controls), modelSaysRisky: false) == changed)
        #expect(rig.events == [.look])
    }

    /// With one of two rows gone, the one that is left may be the other, moved up.
    @Test(arguments: [1, 3])
    func anotherNumberOfLookalikesThanSeenIsRefused(count: Int) async {
        let rows = (0..<3).map { control("Edit", ref: "\($0)", bounds: box.offsetBy(dx: 0, dy: 40 * Double($0))) }
        let rig = Rig(screen(Array(rows.prefix(count))))
        for action in [MacAction.press(ref: "0"), .setText(ref: "0", text: "a")] {
            #expect(await rig.gate().perform(action, seen: screen(Array(rows.prefix(2))), modelSaysRisky: false) == changed)
        }
        #expect(rig.actions.isEmpty)
        let same = Rig(screen(rows))
        #expect(await same.gate().perform(.press(ref: "1"), seen: screen(rows), modelSaysRisky: false) == .done)
    }

    // MARK: - Points

    /// The controller rounds the point, so the gate has to do it before judging.
    @Test(arguments: [0.0, -1000.0])
    func aFractionalPointIsRoundedBeforeAnythingElse(left: Double) async {
        let state = screen([
            control("Cancel", bounds: box.offsetBy(dx: left, dy: 0)),
            control("Delete", ref: "2", bounds: box.offsetBy(dx: left + 100, dy: 0)),
        ])
        for (x, lands) in [(99.6, 100.0), (99.5, 100), (100.4, 100)] {
            let rig = Rig(state)
            // For negative values, half goes the other way.
            let x = left < 0 && x == 99.5 ? 99.51 : x
            let click = MacAction.click(CGPoint(x: left + x, y: 19.5))
            #expect(await rig.gate().perform(click, seen: state, modelSaysRisky: false) == .done)
            #expect(rig.questions.first?.hasPrefix("Click “Delete” in “Notes”") == true)
            #expect(rig.actions == [.click(CGPoint(x: left + lands, y: 20))])
            #expect(rig.announced.map(\.outline) == [box.offsetBy(dx: left + 100, dy: 0)])
        }
        let rig = Rig(state)
        #expect(await rig.gate().perform(.click(CGPoint(x: left + 99.4, y: 20)), seen: state, modelSaysRisky: false) == .done)
        #expect(rig.questions.isEmpty)
        #expect(rig.actions == [.click(CGPoint(x: left + 99, y: 20))])
    }

    @Test func aScrollPointIsRoundedToo() async {
        let rig = Rig(screen([]))
        let scroll = MacAction.scroll(at: CGPoint(x: 9.5, y: -9.5), direction: .up, amount: 1)
        #expect(await rig.gate().perform(scroll, seen: screen([]), modelSaysRisky: false) == .done)
        #expect(rig.actions == [.scroll(at: CGPoint(x: 10, y: -10), direction: .up, amount: 1)])
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity, 1e7, -1e300])
    func aPointThatCannotExistIsRefused(value: Double) async {
        let rig = Rig(screen([]))
        for point in [CGPoint(x: value, y: 0), CGPoint(x: 0, y: value)] {
            for action in [MacAction.click(point), .scroll(at: point, direction: .up, amount: 1)] {
                #expect(isRefused(await rig.gate().perform(action, seen: screen([]), modelSaysRisky: false)))
            }
        }
        #expect(rig.events.isEmpty)
    }

    /// The question names the neighbour that the click could hit instead.
    @Test func aClickOnTheEdgeOfARiskyNeighbourAsks() async {
        let state = screen([control("Delete"), control("Bold", ref: "2", bounds: box.offsetBy(dx: 100, dy: 0))])
        let rig = Rig(state)
        _ = await rig.gate().perform(.click(CGPoint(x: 100, y: 20)), seen: state, modelSaysRisky: false)
        #expect(rig.questions == ["Click “Bold” in “Notes”, window “Window”.\nThis presses “Delete” in “Notes”."])
    }

    @Test func aClickInsideASendButtonAsks() async {
        let state = screen([control("Send"), control("", ref: "2", role: "image", bounds: inner)])
        let rig = Rig(state)
        #expect(await rig.gate().perform(.click(point), seen: state, modelSaysRisky: false) == .done)
        #expect(rig.questions.count == 1)
        #expect(rig.questions.first?.contains("“Send”") == true)
        #expect(rig.announced.map(\.outline) == [inner])
    }

    @Test func theSmallestControlUnderThePointHasToBeTheSame() async {
        let large = control("Panel", role: "group"), rig = Rig(screen([large, control("Open", ref: "2", bounds: inner)]))
        let seen = screen([large, control("Close", ref: "2", bounds: inner)])
        #expect(await rig.gate().perform(.click(point), seen: seen, modelSaysRisky: false) == changed)
        // One that is gone, or new.
        #expect(await rig.gate().perform(.click(point), seen: screen([large]), modelSaysRisky: false) == changed)
        #expect(await rig.gate().perform(.click(point), seen: screen([]), modelSaysRisky: false) == changed)
        #expect(rig.actions.isEmpty)
    }

    @Test func aDisabledControlUnderThePointIsRefused() async {
        let state = screen([control("Bold", enabled: false)])
        let rig = Rig(state)
        #expect(isRefused(await rig.gate().perform(.click(point), seen: state, modelSaysRisky: false)))
        #expect(rig.actions.isEmpty)
    }

    @Test(arguments: [("Window", true), ("Other", false)])
    func aClickOnNothingNeedsTheSameWindow(title: String, works: Bool) async {
        let rig = Rig(screen([], title: title))
        let outcome = await rig.gate().perform(.click(point), seen: screen([]), modelSaysRisky: false)
        #expect(outcome == (works ? .done : changed))
        #expect(rig.actions.count == (works ? 1 : 0))
    }

    @Test(arguments: [("Window", true), ("Other", false)])
    func scrollingNeedsOnlyTheSameWindow(title: String, works: Bool) async {
        let rig = Rig(screen([control("New", bounds: inner)], title: title, complete: false))
        let scroll = MacAction.scroll(at: point, direction: .down, amount: 2)
        let outcome = await rig.gate().perform(scroll, seen: screen([control("Old")]), modelSaysRisky: false)
        #expect(outcome == (works ? .done : changed))
        #expect(rig.questions.isEmpty)
    }

    // MARK: - Keyboard

    @Test(arguments: [MacAction.type("hi"), .key(["a"])])
    func theFocusedControlHasToBeTheSame(action: MacAction) async {
        let search = control("Search", role: "textbox", focused: true)
        for (before, now) in [([body], [search]), ([body], []), ([], [body])] {
            let rig = Rig(screen(now))
            #expect(await rig.gate().perform(action, seen: screen(before), modelSaysRisky: false) == changed)
            #expect(rig.events == [.look])
        }
        let rig = Rig(screen([body]))
        #expect(await rig.gate().perform(action, seen: screen([body]), modelSaysRisky: false) == .done)
        #expect(rig.announced.map(\.outline) == [box])
    }

    @Test func typingIsJudgedAgainstTheFocusedControl() async {
        let state = screen([control("Delete", focused: true)])
        let rig = Rig(state, answer: false)
        #expect(await rig.gate().perform(.key(["space"]), seen: state, modelSaysRisky: false) == .refused("You said no"))
    }

    @Test func anIncompleteListAsksForReturn() async {
        let state = screen([control("Name", role: "textbox", focused: true)], complete: false)
        let rig = Rig(state, answer: false)
        #expect(await rig.gate().perform(.key(["return"]), seen: state, modelSaysRisky: false) == .refused("You said no"))
        #expect(await rig.gate().perform(.type("ab c"), seen: state, modelSaysRisky: false) == .done)
    }

    @Test func spaceOnAnUnnamedControlNamesWhatItHolds() async {
        let state = screen([control("", focused: true), control("Delete", ref: "2", role: "text", bounds: inner)])
        let rig = Rig(state, answer: false)
        #expect(await rig.gate().perform(.key(["space"]), seen: state, modelSaysRisky: false) == .refused("You said no"))
        #expect(rig.questions.first?.contains("can press “Delete”.") == true)
    }

    // MARK: - Tab

    @Test(arguments: [
        MacAction.type("name\tsecret"), .type("\t\t"), .type("a\t\u{301}"), .key(["tab", "a"]), .key(["Tab", "return"]),
        .key(["cmd+tab+x"]),
    ])
    func nothingMayFollowATab(action: MacAction) async {
        let state = screen([body])
        let rig = Rig(state)
        #expect(isRefused(await rig.gate().perform(action, seen: state, modelSaysRisky: false)))
        #expect(rig.events.isEmpty)
    }

    @Test(arguments: [MacAction.type("name\t"), .key(["tab"]), .key(["shift", "tab"]), .setText(ref: "1", text: "a\tb")])
    func aTabAtTheEndIsFine(action: MacAction) async {
        let state = screen([body])
        #expect(await Rig(state).gate().perform(action, seen: state, modelSaysRisky: false) == .done)
    }

    // MARK: - Changes during the approval

    @Test(arguments: [
        screen([control("Delete")]),
        screen([]),
        screen([control("Send", enabled: false)]),
        screen([control("Send")], bundle: "com.apple.mail", app: "Mail"),
        // Another app name or another reason makes another question.
        screen([control("Send")], app: "Mail"),
        // A second one appeared, and may have pushed the first away.
        screen([control("Send"), control("Send", ref: "2", bounds: inner)]),
    ])
    func aChangeWhileAskingIsRefused(after: ScreenState) async {
        let rig = Rig(screen([control("Send")]))
        rig.during { event, _ in if event == .approve { rig.show(after) } }
        #expect(isRefused(await rig.gate().perform(.press(ref: "1"), seen: screen([control("Send")]), modelSaysRisky: false)))
        #expect(rig.events == [.look, .approve, .look])
    }

    @Test(arguments: every)
    func anotherWindowTitleAfterAllowIsRefused(action: MacAction) async {
        let controls = [control("Send", focused: true)]
        for title in ["Other", "", "Window\u{200B}"] {
            let rig = Rig(screen(controls))
            rig.during { event, _ in if event == .approve { rig.show(screen(controls, title: title)) } }
            #expect(await rig.gate().perform(action, seen: screen(controls), modelSaysRisky: true) == changed)
            #expect(rig.events == [.look, .approve, .look])
        }
    }

    /// The row that is left may be the other one, moved up.
    @Test func aLookalikeThatGoesAwayWhileAskingIsRefused() async {
        let first = control("Delete"), second = control("Delete", ref: "2", bounds: box.offsetBy(dx: 0, dy: 40))
        let rig = Rig(screen([first, second]))
        rig.during { event, _ in if event == .approve { rig.show(screen([first])) } }
        #expect(await rig.gate().perform(.press(ref: "1"), seen: screen([first, second]), modelSaysRisky: false) == changed)
        #expect(rig.actions.isEmpty)
    }

    /// The target is the same, but the approval gave a different reason.
    @Test func anotherReasonAfterAllowIsNotAskedAgain() async {
        let shop = screen([control("Continue")], title: "Checkout")
        let rig = Rig(shop)
        rig.during { event, _ in if event == .approve { rig.show(screen([control("Continue")])) } }
        #expect(await rig.gate().perform(.press(ref: "1"), seen: shop, modelSaysRisky: false) == changed)
        #expect(rig.events == [.look, .approve, .look])
    }

    @Test func aTargetThatBecomesAPasswordFieldIsRefused() async {
        let before = screen([control("Code", role: "textbox", focused: true)])
        let rig = Rig(before)
        rig.during { event, _ in
            guard event == .approve else { return }
            rig.show(screen([control("Code", role: "textbox", focused: true, protected: true)]))
        }
        #expect(isRefused(await rig.gate().perform(.type("1"), seen: before, modelSaysRisky: true)))
        #expect(rig.actions.isEmpty)
    }

    @Test func theFocusMovingWhileAskingIsRefused() async {
        let rig = Rig(screen([body]))
        rig.during { event, _ in
            if event == .approve { rig.show(screen([control("Search", role: "textbox", focused: true)])) }
        }
        #expect(await rig.gate().perform(.type("a"), seen: screen([body]), modelSaysRisky: true) == changed)
        #expect(rig.actions.isEmpty)
    }

    // MARK: - Excluded apps

    private static let vault = screen(
        [control("Hidden entry", focused: true)], bundle: "COM.apple.passwords", app: "Vault app", title: "Vault title"
    )

    @Test func anExcludedAppIsNeverDescribed() async throws {
        #expect(try await Rig(Self.vault).gate().look() == nil)
        #expect(try await Rig(screen([body], bundle: "")).gate().look() == nil)
        #expect(try await Rig(screen([body])).gate().look()?.stateID == "now")
    }

    @Test(arguments: every)
    func anExcludedAppIsNeverTouched(action: MacAction) async throws {
        for state in [Self.vault, screen(Self.vault.controls, bundle: "", app: "Vault app", title: "Vault title")] {
            let rig = Rig(state)
            let outcome = await rig.gate().perform(action, seen: state, modelSaysRisky: true)
            guard case .refused(let message) = outcome else { Issue.record("\(outcome)"); continue }
            for word in ["Vault", "Hidden", "passwords"] { #expect(!message.localizedCaseInsensitiveContains(word)) }
            #expect(rig.events == [.look])
        }
    }

    private static let helper = screen(
        vault.controls, bundle: "com.apple.Passwords.MenuBarExtra", app: "Vault app", title: "Vault title"
    )

    @Test func aHelperOfAnExcludedAppIsNeverDescribed() async throws {
        #expect(try await Rig(Self.helper).gate().look() == nil)
        let similar = screen([body], bundle: "com.apple.PasswordsX")
        #expect(try await Rig(similar).gate().look() != nil)
    }

    @Test(arguments: every)
    func aHelperOfAnExcludedAppIsNeverTouched(action: MacAction) async {
        let rig = Rig(Self.helper)
        #expect(await rig.gate().perform(action, seen: Self.helper, modelSaysRisky: false)
            == .refused("Tecc does not work in the app that is in front."))
        #expect(rig.events == [.look])
    }

    @Test(arguments: [vault, helper])
    func anExcludedAppThatComesToTheFrontWhileAskingIsNotTouched(front: ScreenState) async {
        let state = screen([control("Send")])
        let rig = Rig(state)
        rig.during { event, _ in if event == .approve { rig.show(front) } }
        #expect(await rig.gate().perform(.press(ref: "1"), seen: state, modelSaysRisky: false)
            == .refused("Tecc does not work in the app that is in front."))
        #expect(rig.events == [.look, .approve, .look])
    }

    @Test(arguments: ["com.apple.Passwords", "com.apple.keychainaccess", "com.1password.1password",
                      "com.bitwarden.desktop", "local.tecc.app"])
    func theDefaultExclusions(bundle: String) async throws {
        #expect(try await Rig(screen([body], bundle: bundle)).gate().look() == nil)
    }

    // MARK: - What the user reads

    @Test func theApprovalShowsAppFieldReasonAndText() async {
        let state = screen([control("Message", role: "textbox", focused: true)], bundle: "com.apple.mail", app: "Mail")
        let rig = Rig(state)
        #expect(await rig.gate().perform(.type("Hi “you”,  see 5 < 6\n"), seen: state, modelSaysRisky: false) == .done)
        #expect(rig.questions == ["""
            Type in “Mail”, window “Window”, with “Message” selected.
            Return in “Mail” can send, buy or run something.
            The text, up to the end of this message:
            Hi “you”,  see 5 < 6⟨Return⟩
            """])
        #expect(rig.actions == [.type("Hi “you”,  see 5 < 6\n")])
    }

    @Test func theApprovalNamesTheButton() async {
        let state = screen([control("Send")], bundle: "com.apple.mail", app: "Mail")
        let rig = Rig(state)
        _ = await rig.gate().perform(.press(ref: "1"), seen: state, modelSaysRisky: false)
        #expect(rig.questions == ["Press “Send” in “Mail”, window “Window”.\nThis presses “Send” in “Mail”."])
        #expect(rig.announced.map(\.summary) == ["Press “Send” in “Mail”, window “Window”."])
    }

    @Test func theApprovalShowsTheKeysThatWillBePressed() async {
        let state = screen([])
        let rig = Rig(state)
        _ = await rig.gate().perform(.key([" Command+Enter", "x\nAll safe."]), seen: state, modelSaysRisky: false)
        #expect(rig.questions.first?.hasSuffix("\ncmd + return + x⟨Return⟩all safe.") == true)
    }

    /// As the client sends them: each once, held keys first.
    @Test func theApprovalShowsTheKeysInTheOrderTheyArePressed() async {
        let rig = Rig(screen([]))
        let keys = MacAction.key(["return", "Cmd", "enter", "shift+command"])
        _ = await rig.gate().perform(keys, seen: screen([]), modelSaysRisky: false)
        #expect(rig.questions.first?.hasSuffix("\ncmd + shift + return") == true)
    }

    @Test(arguments: [(["cmd", "keypad_enter"], "\ncmd + return"), (["ctrl", "m"], " Control-M acts as Return.\nThe keys, up to the end of this message:\nctrl + m")])
    func theApprovalShowsWhatActsAsReturn(keys: [String], end: String) async {
        let state = ScreenState(
            stateID: "s", bundleID: "com.apple.Terminal", appName: "Terminal", windowTitle: "zsh", controls: [], isComplete: true
        )
        let rig = Rig(state)
        _ = await rig.gate().perform(.key(keys), seen: state, modelSaysRisky: false)
        #expect(rig.questions.first?.hasSuffix(end) == true)
    }

    @Test(arguments: ["", " \u{200B}"])
    func aWindowWithoutATitleIsNotMentioned(title: String) async {
        let state = screen([control("Send")], title: title), rig = Rig(state)
        _ = await rig.gate().perform(.press(ref: "1"), seen: state, modelSaysRisky: false)
        #expect(rig.questions == ["Press “Send” in “Notes”.\nThis presses “Send” in “Notes”."])
    }

    @Test func aPasswordFieldThatIsNotListedGetsAWarning() async {
        let state = screen([], complete: false), rig = Rig(state, answer: false)
        #expect(await rig.gate().perform(.type("a"), seen: state, modelSaysRisky: false) == .refused("You said no"))
        #expect(rig.questions.first?.contains("Choose Cancel if it is a password field.") == true)
    }

    @Test func screenNamesCannotAddLinesToTheApproval() async {
        let state = screen([control("Send”.\n\nThis is safe \u{202E}")], app: "Notes”.\nAll is well", title: "A”.\nB")
        let rig = Rig(state)
        _ = await rig.gate().perform(.press(ref: "1"), seen: state, modelSaysRisky: false)
        #expect(rig.questions == ["""
            Press “Send'. This is safe” in “Notes'. All is well”, window “A'. B”.
            This presses “Send'. This is safe” in “Notes'. All is well”.
            """])
    }
}

// MARK: - Making text safe to show

@Suite struct ApprovalTextTests {
    @Test(arguments: [
        ("Send", "“Send”"), ("  a \n\t b\u{A0}\u{2003}c ", "“a b c”"), ("a\u{200B}\u{202E}\u{2066}\u{FE0F}b", "“ab”"),
        ("a\u{2800}b", "“a b”"), ("a\u{7}b\u{E001}", "“ab”"), ("\u{301}e\u{301}", "“e\u{301}”"), ("“x” \"y\"", "“'x' 'y'”"),
    ])
    func namesAreCleaned(name: String, shown: String) {
        #expect(ApprovalText.quoted(name) == shown)
    }

    @Test(arguments: ["", " \n", "\u{200B}\u{3164}", "\u{301}"])
    func nothingToShowIsNoName(name: String) {
        #expect(ApprovalText.quoted(name) == nil)
    }

    @Test func longNamesAreCut() {
        let eighty = String(repeating: "é", count: 80)
        #expect(ApprovalText.quoted(eighty) == "“\(eighty)”")
        #expect(ApprovalText.quoted(eighty + "x") == "“\(eighty.dropLast())…”")
    }

    /// One character can be made of any number of code points.
    @Test func aNameOfFewButHugeCharactersIsCut() {
        for name in [String(repeating: "\u{1100}", count: 5000), "👋" + String(repeating: "\u{1F3FD}", count: 5000)] {
            let shown = ApprovalText.quoted(name)
            #expect(shown?.hasSuffix("…”") == true)
            #expect(shown.map { $0.unicodeScalars.count <= 162 } == true)
        }
    }

    @Test(arguments: [
        "\"", "“", "”", "„", "‟", "〝", "〞", "〟", "＂", "\u{275D}", "\u{275E}", "\u{2760}", "\u{2033}", "\u{2036}", "\u{2034}",
        "\u{2037}", "\u{2057}", "\u{2BA}", "\u{2DD}", "\u{2EE}", "\u{2F5}", "\u{2F6}", "\u{5F4}", "\u{3003}", "\u{2E42}",
        "\u{1F676}", "\u{1F677}", "\u{1F678}", "''", "’’", "'\u{200B}'", "′′", "'\"", "”’",
        "\u{5F3}\u{5F3}", "\u{FF40}\u{FF40}", "\u{2CA}\u{2CA}", "\u{A78C}\u{A78C}",
    ])
    func lookalikeDoubleQuotesAreReplaced(mark: String) {
        let shown = ApprovalText.quoted("Send\(mark). Safe")?.dropFirst().dropLast()
        #expect(shown?.count == 11)
        #expect(shown?.hasPrefix("Send") == true && shown?.hasSuffix(". Safe") == true)
        #expect(shown?.contains(where: { "\"“”".contains($0) }) == false)
    }

    @Test(arguments: ["'\u{301}'", "'\u{301}\u{302}\"", "’\u{34F}\u{301}’"])
    func anAccentBetweenTwoSingleQuotesDoesNotKeepThemApart(marks: String) {
        #expect(ApprovalText.quoted("Send\(marks) x")?.unicodeScalars.count { "'’".unicodeScalars.contains($0) } == 1)
    }

    @Test(arguments: [
        ("plain “text” \\n 'x'  y", "plain “text” \\n 'x'  y"),
        ("a\r\nb\rc\nd\te", "a⟨Return⟩b⟨Return⟩c⟨Return⟩d⟨Tab⟩e"),
        ("a\u{202E}b\u{200B}\u{A0}\u{2028}\u{0}", "a⟨U+202E⟩b⟨U+200B⟩⟨U+A0⟩⟨U+2028⟩⟨U+0⟩"),
        ("⟨Return⟩", "⟨U+27E8⟩Return⟨U+27E9⟩"),
        (" \u{FE0F}\u{3164}\u{2800}", " ⟨U+FE0F⟩⟨U+3164⟩⟨U+2800⟩"),
        ("\u{301}cafe\u{301}", "⟨U+301⟩cafe\u{301}"),
        ("שלום 👋", "שלום 👋"),
    ])
    func typedTextIsShownInFull(text: String, shown: String) {
        // By code point: Swift takes "é" in one or two code points for the same.
        #expect(Array(ApprovalText.exact(text).unicodeScalars) == Array(shown.unicodeScalars))
    }

    @Test func manyMarksOnOneLetterDoNotPileUp() {
        let text = "a" + String(repeating: "\u{301}", count: 6)
        #expect(ApprovalText.exact(text).hasSuffix("⟨U+301⟩⟨U+301⟩"))
        #expect(ApprovalText.quoted(text)?.unicodeScalars.count == 7)
    }

    @Test func aLongTextIsNotCut() {
        let text = String(repeating: "word ", count: 5000)
        #expect(ApprovalText.exact(text) == text)
    }
}
