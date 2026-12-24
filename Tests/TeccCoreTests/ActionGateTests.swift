import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import TeccCore

// MARK: - A stand-in for the Mac and the user

private enum Event: Equatable { case look, approve, willAct, makeWay, perform, hasActed, pause }

/// Fakes both sides of the gate and writes down what the gate does, in order.
/// `during` runs inside a step, so that a test can stop, change the screen or
/// call again at exactly that moment. The number counts from 1 per kind.
private final class Rig: MacControl, UserPrompts {
    private struct State {
        var screen: ScreenState
        var events: [Event] = []
        var performed: [(action: MacAction, stateID: String)] = []
        var questions: [String] = []
        var announced: [String] = []
        /// What is at a point, where that differs from `screen`.
        var places: [CGPoint: ScreenState] = [:]
        var looks: [MacAction?] = []
        var during: (@Sendable (Event, Int) async -> Void)?
    }
    private let state: Mutex<State>
    private let answer: Bool
    private let outcome: ActionOutcome
    private let lookError: (any Error)?
    let latch: StopLatch
    let takeover: Takeover

    init(_ screen: ScreenState, answer: Bool = true, outcome: ActionOutcome = .done, lookError: (any Error)? = nil) {
        state = Mutex(State(screen: screen))
        self.answer = answer
        self.outcome = outcome
        self.lookError = lookError
        latch = StopLatch { _ in }
        takeover = Takeover(latch: latch) { _ in }
    }

    func gate(excluded: Set<String> = ActionGate.defaultExclusions) -> ActionGate {
        ActionGate(control: self, policy: RiskPolicy(), latch: latch, takeover: takeover, prompts: self, excluded: excluded,
                   pause: { [self] _ in await record(.pause) })
    }

    func during(_ work: @escaping @Sendable (Event, Int) async -> Void) { state.withLock { $0.during = work } }
    func show(_ screen: ScreenState) { state.withLock { $0.screen = screen } }
    func show(_ screen: ScreenState, at point: CGPoint) { state.withLock { $0.places[point] = screen } }
    var looks: [MacAction?] { state.withLock { $0.looks } }

    var events: [Event] { state.withLock { $0.events } }
    var actions: [MacAction] { state.withLock { $0.performed.map(\.action) } }
    var stateIDs: [String] { state.withLock { $0.performed.map(\.stateID) } }
    var questions: [String] { state.withLock { $0.questions } }
    var announced: [String] { state.withLock { $0.announced } }

    private func record(_ event: Event) async {
        let (work, count) = state.withLock { state in
            state.events.append(event)
            return (state.during, state.events.count { $0 == event })
        }
        await work?(event, count)
    }

    /// Shows what is on the screen when the look ends.
    func look(for action: MacAction?) async throws -> ScreenState {
        state.withLock { $0.looks.append(action) }
        await record(.look)
        if let lookError { throw lookError }
        return state.withLock { state in action?.start.flatMap { state.places[$0] } ?? state.screen }
    }

    func perform(_ action: MacAction, in screen: ScreenState) async -> ActionOutcome {
        state.withLock { $0.performed.append((action, screen.stateID)) }
        await record(.perform)
        return outcome
    }

    func cancelAll() async {}
    func makeWay(for action: MacAction) async { await record(.makeWay) }
    func hasActed() async { await record(.hasActed) }

    func approve(_ summary: String) async -> Bool {
        state.withLock { $0.questions.append(summary) }
        await record(.approve)
        return answer
    }

    func willAct(_ summary: String, action: MacAction) async {
        state.withLock { $0.announced.append(summary) }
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

private let click = MacAction.click(point)
private let far = CGPoint(x: 500, y: 500)
private let every: [MacAction] = [
    click, .click(point, .double), .click(point, .right), .drag(from: point, to: far), .move(point), .type("a"),
    .key(["a"]), .scroll(at: point, direction: .down, amount: 1),
]

// MARK: - Order

@Suite struct ActionGateTests {
    @Test func aHarmlessActionLooksAnnouncesAndActs() async {
        let rig = Rig(screen([control("Bold")]))
        #expect(await rig.gate().perform(click, warning: nil) == .done)
        #expect(rig.events == [.look, .willAct, .makeWay, .look, .perform, .hasActed])
        #expect(rig.looks == [click, click])
        #expect(rig.actions == [click])
        #expect(rig.stateIDs == ["now"])
        #expect(rig.announced == ["Click “Bold” in “Notes”, window “Window”."])
    }

    @Test func aRiskyActionAsksAndLooksAgain() async {
        let rig = Rig(screen([control("Send")], id: "first"))
        rig.during { event, _ in if event == .approve { rig.show(screen([control("Send")], id: "second")) } }
        #expect(await rig.gate().perform(click, warning: nil) == .done)
        #expect(rig.events == [.look, .approve, .look, .willAct, .makeWay, .look, .perform, .hasActed])
        #expect(rig.stateIDs == ["second"])
    }

    @Test(arguments: every)
    func googleCanWantAQuestion(action: MacAction) async {
        let rig = Rig(screen([body]), answer: false)
        #expect(await rig.gate().perform(action, warning: "You accept “terms”.\nAll safe.") == .refused("You said no"))
        #expect(rig.questions.count == 1)
        #expect(rig.questions.first?.contains(
            "\nGoogle says that you should decide about this: “You accept 'terms'. All safe.”") == true)
        #expect(rig.actions.isEmpty)
    }

    @Test func aWarningWithoutWordsIsStillAQuestion() async {
        let rig = Rig(screen([body]), answer: false)
        #expect(await rig.gate().perform(click, warning: "") == .refused("You said no"))
        #expect(rig.questions.first?.contains("Google says that you should decide about this.") == true)
    }

    @Test(arguments: [("Continue", false), ("How to delete an account", false), ("Delete", true), ("Send", true)])
    func onlyRiskyButtonsAsk(name: String, asks: Bool) async {
        let role = name.hasPrefix("How") ? "link" : "button"
        let rig = Rig(screen([control("Page", role: "web_area"), control(name, ref: "2", role: role, bounds: inner)]))
        _ = await rig.gate().perform(click, warning: nil)
        #expect(rig.questions.isEmpty == !asks)
    }

    @Test(arguments: [ActionOutcome.done, .refused("No."), .unknown])
    func theOutcomeIsPassedOnAndNothingIsRetried(outcome: ActionOutcome) async {
        let rig = Rig(screen([control("Bold")]), outcome: outcome)
        #expect(await rig.gate().perform(click, warning: nil) == outcome)
        #expect(rig.actions.count == 1)
    }

    @Test func aPasswordFieldIsRefusedWithoutAsking() async {
        let rig = Rig(screen([control("Password", role: "textbox", focused: true, protected: true)]))
        #expect(isRefused(await rig.gate().perform(.type("a"), warning: "Risky")))
        #expect(rig.events == [.look])
    }

    @Test func aFailedLookIsAPlainRefusal() async {
        struct Broken: LocalizedError { var errorDescription: String? { "Secret title" } }
        let rig = Rig(screen([control("Bold")]), lookError: Broken())
        #expect(await rig.gate().perform(click, warning: nil) == .refused("Tecc could not see what is there. Look again."))
        #expect(rig.events == [.look])
    }

    // MARK: - Stopping

    @Test func nothingHappensWhileStopped() async {
        let rig = Rig(screen([control("Send")]))
        rig.latch.stop(.button)
        #expect(isRefused(await rig.gate().perform(click, warning: nil)))
        #expect(rig.events.isEmpty)
    }

    /// Also when the user has resumed before the step ends.
    @Test(arguments: [
        [Event.look], [.look, .approve], [.look, .approve, .look], [.look, .approve, .look, .willAct],
    ], [false, true])
    private func aStopDuringAStepIsTheLastThingThatHappens(steps: [Event], resumes: Bool) async {
        let rig = Rig(screen([control("Send")]))
        rig.during { _, _ in
            guard rig.events == steps else { return }
            rig.latch.stop(.escape)
            if resumes { rig.latch.resumeByUser() }
        }
        #expect(await rig.gate().perform(click, warning: nil) == .refused("The user stopped Tecc."))
        #expect(rig.events == steps)
    }

    /// Also when it is Tecc's turn again by then: the screen may have changed.
    @Test(arguments: [
        [Event.look], [.look, .approve], [.look, .approve, .look], [.look, .approve, .look, .willAct],
    ], [false, true])
    private func aTakeoverDuringAStepIsTheLastThingThatHappens(steps: [Event], goesOn: Bool) async {
        let rig = Rig(screen([control("Send")]))
        rig.during { _, _ in
            guard rig.events == steps else { return }
            rig.takeover.userActs(isFromController: false, at: 1)
            if goesOn { rig.takeover.goOn() }
        }
        #expect(await rig.gate().perform(click, warning: nil) == .refused("The user took over."))
        #expect(rig.events == steps)
    }

    @Test(arguments: [[Event.look], [.look, .willAct]])
    private func aStopEndsAnActionThatNeedsNoApproval(steps: [Event]) async {
        let rig = Rig(screen([control("Bold")]))
        rig.during { _, _ in if rig.events == steps { rig.latch.stop(.escape) } }
        #expect(isRefused(await rig.gate().perform(click, warning: nil)))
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
        let outcome = await Task { await gate.perform(click, warning: nil) }.value
        #expect(outcome == .refused("The task has ended."))
        #expect(rig.events.last == step)
    }

    @Test func theCallerLearnsWhenTheUserIsBeingAsked() async {
        let rig = Rig(screen([control("Send")]))
        let heard = Mutex<[String]>([])
        rig.during { event, _ in heard.withLock { $0.append("\(event)") } }
        _ = await rig.gate().perform(click, warning: nil) { isOpen in heard.withLock { $0.append("asking \(isOpen)") } }
        #expect(heard.withLock { $0 } == ["look", "asking true", "approve", "asking false", "look", "willAct", "makeWay", "look", "perform", "hasActed"])
    }

    /// Something may have been sent, so this must not become a refusal.
    @Test func aStopDuringTheActionKeepsItsOutcome() async {
        let rig = Rig(screen([control("Bold")]), outcome: .unknown)
        rig.during { event, _ in if event == .perform { rig.latch.stop(.escape) } }
        #expect(await rig.gate().perform(click, warning: nil) == .unknown)
    }

    @Test func afterResumingANewActionWorks() async {
        let rig = Rig(screen([control("Bold")]))
        rig.latch.stop(.button)
        rig.latch.resumeByUser()
        #expect(await rig.gate().perform(click, warning: nil) == .done)
    }

    // MARK: - One at a time

    @Test(arguments: [Event.look, .approve, .willAct, .perform])
    private func aSecondActionMeanwhileIsRefused(step: Event) async {
        let rig = Rig(screen([control("Send")]))
        let gate = rig.gate()
        let second = Mutex<ActionOutcome?>(nil)
        rig.during { event, count in
            guard event == step, count == 1 else { return }
            let outcome = await gate.perform(click, warning: nil)
            second.withLock { $0 = outcome }
        }
        #expect(await gate.perform(click, warning: nil) == .done)
        #expect(second.withLock { $0 } == .refused("Another action has not ended yet."))
        #expect(rig.events == [.look, .approve, .look, .willAct, .makeWay, .look, .perform, .hasActed])
    }

    @Test func theNextActionWorksAfterARefusal() async {
        let rig = Rig(screen([control("Send")]), answer: false)
        let gate = rig.gate()
        #expect(await gate.perform(click, warning: nil) == .refused("You said no"))
        rig.show(screen([control("Bold")]))
        #expect(await gate.perform(click, warning: nil) == .done)
    }

    // MARK: - Points

    /// macOS gets whole points, so the gate has to round before judging.
    @Test(arguments: [0.0, -1000.0])
    func aFractionalPointIsRoundedBeforeAnythingElse(left: Double) async {
        for (x, lands) in [(99.6, 100.0), (99.51, 100), (100.4, 100), (99.4, 99)] {
            let rig = Rig(screen([control("Bold", bounds: nil)]))
            let landing = CGPoint(x: left + lands, y: 20)
            _ = await rig.gate().perform(.click(CGPoint(x: left + x, y: 19.5), .double), warning: nil)
            #expect(rig.looks == [.click(landing, .double), .click(landing, .double)])
            #expect(rig.actions == [.click(landing, .double)])
        }
    }

    @Test func otherPointsAreRoundedToo() async {
        let rig = Rig(screen([])), gate = rig.gate()
        let (from, to) = (CGPoint(x: 9.5, y: -9.5), CGPoint(x: 1.2, y: 1.8))
        _ = await gate.perform(.scroll(at: from, direction: .up, amount: 1), warning: nil)
        _ = await gate.perform(.move(from), warning: nil)
        _ = await gate.perform(.drag(from: from, to: to), warning: "Ask")
        let (start, end) = (CGPoint(x: 10, y: -10), CGPoint(x: 1, y: 2))
        #expect(rig.actions == [
            .scroll(at: start, direction: .up, amount: 1), .move(start), .drag(from: start, to: end),
        ])
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity, 1e7, -1e300])
    func aPointThatCannotExistIsRefused(value: Double) async {
        let rig = Rig(screen([]))
        for bad in [CGPoint(x: value, y: 0), CGPoint(x: 0, y: value)] {
            for action in [MacAction.click(bad), .scroll(at: bad, direction: .up, amount: 1), .move(bad),
                           .drag(from: bad, to: point), .drag(from: point, to: bad)] {
                #expect(isRefused(await rig.gate().perform(action, warning: nil)))
            }
        }
        #expect(rig.events.isEmpty)
    }

    @Test func aClickInsideASendButtonAsks() async {
        let rig = Rig(screen([control("Send"), control("", ref: "2", role: "image", bounds: inner)]))
        #expect(await rig.gate().perform(click, warning: nil) == .done)
        #expect(rig.questions.count == 1)
        #expect(rig.questions.first?.contains("“Send”") == true)
    }

    @Test func aDisabledControlUnderThePointIsRefused() async {
        let rig = Rig(screen([control("Bold", enabled: false)]))
        #expect(await rig.gate().perform(click, warning: nil) == .refused("That control is disabled."))
        #expect(rig.actions.isEmpty)
    }

    // MARK: - Dragging

    @Test func aDropIsLookedAtAndNamed() async {
        let rig = Rig(screen([control("a.txt", role: "text")]))
        rig.show(screen([control("Trash")], bundle: "com.apple.dock", app: "Dock", title: ""), at: far)
        _ = await rig.gate().perform(.drag(from: point, to: far), warning: nil)
        #expect(rig.looks.prefix(2) == [.drag(from: point, to: far), .move(far)])
        #expect(rig.questions.count == 1)
        #expect(rig.questions.first?.hasPrefix(
            "Drag “a.txt” from “Notes”, window “Window” to “Trash” in “Dock”.") == true)
    }

    @Test func aDropOnAnExcludedAppIsRefused() async {
        let rig = Rig(screen([body]))
        rig.show(Self.vault, at: far)
        #expect(await rig.gate().perform(.drag(from: point, to: far), warning: nil)
            == .refused("Tecc does not work in that app."))
        #expect(rig.questions.isEmpty && rig.actions.isEmpty)
    }

    /// Letting go on the same button is a click on it.
    @Test func aDragWithinARiskyButtonAsks() async {
        let rig = Rig(screen([control("Send")]), answer: false)
        #expect(await rig.gate().perform(.drag(from: point, to: CGPoint(x: 60, y: 20)), warning: nil) == .refused("You said no"))
        #expect(rig.questions.first?.contains("This presses “Send” in “Notes”.") == true)
    }

    /// A stop lets go where the drag began, which is a click too.
    @Test func aDragThatStartsOnARiskyButtonAsks() async {
        let rig = Rig(screen([control("Send")]), answer: false)
        rig.show(screen([body]), at: far)
        #expect(await rig.gate().perform(.drag(from: point, to: far), warning: nil) == .refused("You said no"))
    }

    @Test(arguments: [
        control("Fader", role: "slider"), control("How to delete an account", role: "text"), control("Send it", role: "textarea"),
        control("Card", role: "cell"),
    ])
    func otherDragsDoNotAsk(on control: Control) async {
        for end in [CGPoint(x: 60, y: 20), far] {
            let rig = Rig(screen([control]))
            #expect(await rig.gate().perform(.drag(from: point, to: end), warning: nil) == .done)
            #expect(rig.questions.isEmpty)
        }
    }

    /// The menu is not open yet when the end is looked at.
    @Test(arguments: ["menu", "menu_item", "menu_button", "combobox"])
    func aDragFromAMenuIsRefused(role: String) async {
        let rig = Rig(screen([control("File", role: role)]))
        #expect(isRefused(await rig.gate().perform(.drag(from: point, to: far), warning: nil)))
        #expect(rig.questions.isEmpty && rig.actions.isEmpty)
    }

    @Test func textInAFieldWithAListCanBeSelected() async {
        let field = Control(ref: "1", role: "combobox", name: "Font", actions: ["set_text"], bounds: box,
                            protected: false, enabled: true, focused: false)
        #expect(await Rig(screen([field])).gate().perform(.drag(from: point, to: far), warning: nil) == .done)
    }

    // MARK: - Changes between the steps, and just before one

    /// The click before it moves the keyboard to a password field, but the app
    /// takes a moment to say so.
    @Test func typingAfterAClickSeesThePasswordField() async {
        let rig = Rig(screen([body])), gate = rig.gate()
        #expect(await gate.perform(click, warning: nil) == .done)
        rig.during { event, _ in
            if event == .pause { rig.show(screen([control("Password", role: "textbox", focused: true, protected: true)])) }
        }
        #expect(isRefused(await gate.perform(.type("a"), warning: nil)))
        #expect(rig.actions == [click])
    }

    /// Return would press a button that was not there at the first look.
    @Test func keysWaitUntilTwoLooksAgree() async {
        let rig = Rig(screen([body])), gate = rig.gate()
        #expect(await gate.perform(click, warning: nil) == .done)
        rig.during { event, count in
            if event == .pause, count == 2 { rig.show(screen([control("Delete"), control("Name", role: "textbox", focused: true)])) }
        }
        _ = await gate.perform(.key(["return"]), warning: nil)
        #expect(rig.questions.count == 1)
    }

    @Test func aScreenThatNeverSettlesDoesNotHoldKeysUp() async {
        let rig = Rig(screen([body])), gate = rig.gate()
        #expect(await gate.perform(click, warning: nil) == .done)
        let before = rig.looks.count
        rig.during { event, count in if event == .look { rig.show(screen([body], title: "Page \(count)")) } }
        #expect(await gate.perform(.type("a"), warning: nil) == .done)
        #expect(rig.looks.count - before == ActionGate.mostLooks + 1)
    }

    /// The model answered after the picture, so everything has settled.
    @Test func theFirstStepAfterAPictureDoesNotWait() async {
        let rig = Rig(screen([body])), gate = rig.gate()
        #expect(await gate.perform(click, warning: nil) == .done)
        await gate.pictured(app: nil)
        #expect(await gate.perform(.type("a"), warning: nil) == .done)
        #expect(!rig.events.contains(.pause))
    }

    @Test func aRiskyButtonThatAppearsWhileTheBarMovesIsNotPressed() async {
        let rig = Rig(screen([control("Bold")]))
        rig.during { event, _ in if event == .makeWay { rig.show(screen([control("Send")])) } }
        #expect(await rig.gate().perform(click, warning: nil) == changed)
        #expect(rig.actions.isEmpty && rig.events.last == .hasActed)
    }

    @Test func aChangeThatPassesWhileTheBarMovesDoesNoHarm() async {
        let rig = Rig(screen([control("Send")]))
        rig.during { event, _ in
            if event == .makeWay { rig.show(screen([])) }
            if event == .pause { rig.show(screen([control("Send")])) }
        }
        #expect(await rig.gate().perform(click, warning: nil) == .done)
        #expect(rig.questions.count == 1)
    }

    /// A page that still loads changes its title and moves its parts.
    @Test func aHarmlessStepMayMoveALittle() async {
        let rig = Rig(screen([control("Bold")]))
        rig.during { event, _ in
            if event == .makeWay { rig.show(screen([control("Bold", bounds: box.offsetBy(dx: 0, dy: 9))], title: "Loaded")) }
        }
        #expect(await rig.gate().perform(click, warning: nil) == .done)
    }

    /// A label that counts time, say.
    @Test func aHarmlessNameMayChange() async {
        let rig = Rig(screen([control("0:01")]))
        rig.during { event, _ in if event == .makeWay { rig.show(screen([control("0:02")])) } }
        #expect(await rig.gate().perform(click, warning: nil) == .done)
    }

    /// Else a click could land on what the scrolling brought there.
    @Test func aStepAfterScrollingWaits() async {
        let rig = Rig(screen([control("Bold")])), gate = rig.gate()
        #expect(await gate.perform(.scroll(at: CGPoint(x: box.midX, y: box.midY), direction: .down, amount: 5), warning: nil) == .done)
        #expect(!rig.events.contains(.pause))
        #expect(await gate.perform(click, warning: nil) == .done)
        #expect(rig.events.contains(.pause))
    }

    @Test(arguments: [false, true])
    func aStopOrATakeoverWhileTheBarMovesCounts(isStop: Bool) async {
        let rig = Rig(screen([control("Bold")]))
        rig.during { event, _ in
            guard event == .makeWay else { return }
            if isStop { rig.latch.stop(.escape); rig.latch.resumeByUser() } else {
                rig.takeover.userActs(isFromController: false, at: 1)
                rig.takeover.goOn()
            }
        }
        #expect(isRefused(await rig.gate().perform(click, warning: nil)))
        #expect(rig.actions.isEmpty && rig.events.last == .hasActed)
    }

    @Test func aDropThatChangesWhileAskingIsRefused() async {
        let rig = Rig(screen([body]))
        rig.show(screen([control("Documents", role: "cell")]), at: far)
        rig.during { event, _ in
            if event == .approve { rig.show(screen([control("Trash", role: "cell")]), at: far) }
        }
        #expect(isRefused(await rig.gate().perform(.drag(from: point, to: far), warning: "Ask")))
        #expect(rig.actions.isEmpty)
    }

    // MARK: - Keyboard

    @Test func typingIsJudgedAgainstTheFocusedControl() async {
        let rig = Rig(screen([control("Delete", focused: true)]), answer: false)
        #expect(await rig.gate().perform(.key(["space"]), warning: nil) == .refused("You said no"))
    }

    @Test func spaceOnAnUnnamedControlNamesWhatItHolds() async {
        let rig = Rig(screen([
            control("Delete", ref: "2", role: "text", bounds: inner), control("", focused: true),
        ]), answer: false)
        #expect(await rig.gate().perform(.key(["space"]), warning: nil) == .refused("You said no"))
        #expect(rig.questions.first?.contains("This presses “Delete” in “Notes”.") == true)
    }

    private static let mail = screen([body], bundle: "com.apple.mail", app: "Mail")

    /// Another app came to the front after the picture, by itself.
    @Test(arguments: [MacAction.type("hi"), .key(["a"]), .key(["cmd", "c"])])
    func typingNeedsTheAppOfThePicture(action: MacAction) async {
        let rig = Rig(Self.mail), gate = rig.gate()
        await gate.pictured(app: "com.apple.Notes")
        #expect(isRefused(await gate.perform(action, warning: nil)))
        #expect(rig.events == [.look])
        await gate.pictured(app: "com.apple.mail")
        #expect(await gate.perform(action, warning: nil) == .done)
        await gate.pictured(app: nil)
        #expect(await gate.perform(action, warning: nil) == .done)
    }

    /// These can bring another app to the front, as they should.
    @Test(arguments: [click, .key(["cmd", "tab"]), .drag(from: point, to: far)])
    func aStepThatCanChangeTheAppMayBeTypedAfter(action: MacAction) async {
        let rig = Rig(screen([body])), gate = rig.gate()
        await gate.pictured(app: "com.apple.Notes")
        #expect(await gate.perform(action, warning: nil) == .done)
        rig.show(Self.mail)
        #expect(await gate.perform(.type("a"), warning: nil) == .done)
        // From then on it is this one.
        rig.show(screen([body]))
        #expect(isRefused(await gate.perform(.type("a"), warning: nil)))
    }

    @Test func anAppThatWasOpenedMayBeTypedIn() async {
        let rig = Rig(Self.mail), gate = rig.gate()
        await gate.pictured(app: "com.apple.Notes")
        await gate.openedApp()
        #expect(await gate.perform(.type("a"), warning: nil) == .done)
    }

    @Test(arguments: [MacAction.move(point), .scroll(at: point, direction: .down, amount: 1)])
    func pointingAndScrollingDoNotChangeTheApp(action: MacAction) async {
        let rig = Rig(screen([body])), gate = rig.gate()
        await gate.pictured(app: "com.apple.Notes")
        #expect(await gate.perform(action, warning: nil) == .done)
        rig.show(Self.mail)
        #expect(isRefused(await gate.perform(.type("a"), warning: nil)))
    }

    /// The window under the pointer need not be in front.
    @Test func clickingInAnotherAppIsFine() async {
        let rig = Rig(Self.mail), gate = rig.gate()
        await gate.pictured(app: "com.apple.Notes")
        #expect(await gate.perform(click, warning: nil) == .done)
    }

    // MARK: - Tab

    @Test(arguments: [
        MacAction.type("name\tsecret"), .type("\t\t"), .type("a\t\u{301}"), .key(["tab", "a"]), .key(["Tab", "return"]),
        .key(["cmd+tab+x"]),
    ])
    func nothingMayFollowATab(action: MacAction) async {
        let rig = Rig(screen([body]))
        #expect(isRefused(await rig.gate().perform(action, warning: nil)))
        #expect(rig.events.isEmpty)
    }

    @Test(arguments: [MacAction.type("name\t"), .key(["tab"]), .key(["shift", "tab"])])
    func aTabAtTheEndIsFine(action: MacAction) async {
        #expect(await Rig(screen([body])).gate().perform(action, warning: nil) == .done)
    }

    // MARK: - Changes during the approval

    @Test(arguments: [
        screen([control("Delete")]),
        screen([]),
        screen([control("Send", enabled: false)]),
        screen([control("Send")], bundle: "com.apple.mail", app: "Mail"),
        // Another app name or another reason makes another question.
        screen([control("Send")], app: "Mail"),
        // In a list that moved, the same button belongs to another row.
        screen([control("Send", bounds: box.offsetBy(dx: 0, dy: 40))]),
        screen([control("Send", role: "menu_item")]),
    ])
    func aChangeWhileAskingIsRefused(after: ScreenState) async {
        let rig = Rig(screen([control("Send")]))
        rig.during { event, _ in if event == .approve { rig.show(after) } }
        #expect(isRefused(await rig.gate().perform(click, warning: nil)))
        #expect(rig.events == [.look, .approve, .look])
    }

    @Test(arguments: every)
    func anotherWindowTitleAfterAllowIsRefused(action: MacAction) async {
        let controls = [control("Bold", focused: true)]
        for title in ["Other", "", "Window\u{200B}"] {
            let rig = Rig(screen(controls))
            rig.during { event, _ in if event == .approve { rig.show(screen(controls, title: title)) } }
            #expect(await rig.gate().perform(action, warning: "Ask") == changed)
            #expect(rig.actions.isEmpty)
        }
    }

    /// The target is the same, but the approval gave a different reason.
    @Test func anotherReasonAfterAllowIsNotAskedAgain() async {
        let icon = control("", ref: "2", role: "image", bounds: inner)
        let rig = Rig(screen([control("Send"), icon]))
        rig.during { event, _ in if event == .approve { rig.show(screen([control("Delete"), icon])) } }
        #expect(await rig.gate().perform(click, warning: nil) == changed)
        #expect(rig.events == [.look, .approve, .look])
    }

    @Test func aTargetThatBecomesAPasswordFieldIsRefused() async {
        let rig = Rig(screen([control("Code", role: "textbox", focused: true)]))
        rig.during { event, _ in
            guard event == .approve else { return }
            rig.show(screen([control("Code", role: "textbox", focused: true, protected: true)]))
        }
        #expect(isRefused(await rig.gate().perform(.type("1"), warning: "Ask")))
        #expect(rig.actions.isEmpty)
    }

    @Test func theFocusMovingWhileAskingIsRefused() async {
        let rig = Rig(screen([body]))
        rig.during { event, _ in
            if event == .approve { rig.show(screen([control("Search", role: "textbox", focused: true)])) }
        }
        #expect(await rig.gate().perform(.type("a"), warning: "Ask") == changed)
        #expect(rig.actions.isEmpty)
    }

    // MARK: - Asking about what is no input

    @Test(arguments: [true, false])
    func otherStepsAreAskedAbout(answer: Bool) async {
        let rig = Rig(screen([]), answer: answer)
        let given = await rig.gate().ask("Open “Mail”.", because: "It is new.") { _ in }
        #expect(given == (answer ? .allowed : .denied))
        #expect(rig.questions == ["Open “Mail”.\nGoogle says that you should decide about this: “It is new.”"])
    }

    @Test(arguments: [true, false])
    func aStopOrATakeoverWhileAskingIsNoAnswer(isStop: Bool) async {
        let rig = Rig(screen([]))
        rig.during { _, _ in
            if isStop {
                rig.latch.stop(.button)
                rig.latch.resumeByUser()
            } else {
                rig.takeover.userActs(isFromController: false, at: 1)
                rig.takeover.goOn()
            }
        }
        #expect(await rig.gate().ask("Open “Mail”.", because: "It is new.") { _ in } == .missing)
    }

    // MARK: - Excluded apps

    private static let vault = screen(
        [control("Hidden entry", focused: true)], bundle: "COM.apple.passwords", app: "Vault app", title: "Vault title"
    )
    private static let helper = screen(
        vault.controls, bundle: "com.apple.Passwords.MenuBarExtra", app: "Vault app", title: "Vault title"
    )

    @Test(arguments: every)
    func anExcludedAppIsNeverTouched(action: MacAction) async throws {
        for state in [Self.vault, Self.helper, screen(Self.vault.controls, bundle: "", app: "Vault app")] {
            let rig = Rig(state)
            #expect(await rig.gate().perform(action, warning: "Ask") == .refused("Tecc does not work in that app."))
            #expect(rig.events == [.look])
        }
    }

    @Test func anAppWithASimilarNameIsNotExcluded() async {
        let rig = Rig(screen([body], bundle: "com.apple.PasswordsX"))
        #expect(await rig.gate().perform(.type("a"), warning: nil) == .done)
    }

    @Test(arguments: [vault, helper])
    func anExcludedAppThatComesToTheFrontWhileAskingIsNotTouched(front: ScreenState) async {
        let rig = Rig(screen([control("Send")]))
        rig.during { event, _ in if event == .approve { rig.show(front) } }
        #expect(await rig.gate().perform(click, warning: nil) == .refused("Tecc does not work in that app."))
        #expect(rig.events == [.look, .approve, .look])
    }

    @Test(arguments: ["com.apple.Passwords", "com.apple.keychainaccess", "com.1password.1password",
                      "com.bitwarden.desktop", "local.tecc.app"])
    func theDefaultExclusions(bundle: String) async {
        #expect(isRefused(await Rig(screen([body], bundle: bundle)).gate().perform(click, warning: nil)))
    }

    // MARK: - What the user reads

    @Test func theApprovalShowsAppFieldReasonAndText() async {
        let rig = Rig(screen(
            [control("Message", role: "textbox", focused: true)], bundle: "com.apple.mail", app: "Mail"))
        #expect(await rig.gate().perform(.type("Hi “you”,  see 5 < 6\n"), warning: nil) == .done)
        #expect(rig.questions == ["""
            Type in “Mail”, window “Window”, with “Message” selected.
            Return in “Mail” can send a message.
            The text, up to the end of this message:
            Hi “you”,  see 5 < 6⟨Return⟩
            """])
        #expect(rig.actions == [.type("Hi “you”,  see 5 < 6\n")])
    }

    @Test func theApprovalNamesTheButton() async {
        let rig = Rig(screen([control("Send")], bundle: "com.apple.mail", app: "Mail"))
        _ = await rig.gate().perform(click, warning: nil)
        #expect(rig.questions == ["Click “Send” in “Mail”, window “Window”.\nThis presses “Send” in “Mail”."])
        #expect(rig.announced == ["Click “Send” in “Mail”, window “Window”."])
    }

    @Test func eachKindOfClickHasAName() async {
        for (kind, verb) in [(ClickKind.double, "Double-click"), (.triple, "Triple-click"), (.right, "Right-click"),
                             (.middle, "Middle-click")] {
            let rig = Rig(screen([control("Bold")]))
            _ = await rig.gate().perform(.click(point, kind), warning: nil)
            #expect(rig.announced == ["\(verb) “Bold” in “Notes”, window “Window”."])
        }
    }

    @Test func theApprovalShowsTheKeysThatWillBePressed() async {
        let rig = Rig(screen([]))
        _ = await rig.gate().perform(.key([" Command+Enter", "x\nAll safe."]), warning: "Ask")
        #expect(rig.questions.first?.hasSuffix("\ncmd + return + x⟨Return⟩all safe.") == true)
    }

    /// As they are sent: each once, held keys first.
    @Test func theApprovalShowsTheKeysInTheOrderTheyArePressed() async {
        let rig = Rig(screen([]))
        _ = await rig.gate().perform(.key(["return", "Cmd", "enter", "shift+command"]), warning: "Ask")
        #expect(rig.questions.first?.hasSuffix("\ncmd + shift + return") == true)
    }

    @Test(arguments: [(["cmd", "keypad_enter"], "\ncmd + return"), (["ctrl", "m"], "\nControl-M in “Terminal” can run a command.\nThe keys, up to the end of this message:\nctrl + m")])
    func theApprovalShowsWhatActsAsReturn(keys: [String], end: String) async {
        let rig = Rig(screen([], bundle: "com.apple.Terminal", app: "Terminal", title: "zsh"))
        _ = await rig.gate().perform(.key(keys), warning: nil)
        #expect(rig.questions.first?.hasSuffix(end) == true)
    }

    @Test(arguments: ["", " \u{200B}"])
    func aWindowWithoutATitleIsNotMentioned(title: String) async {
        let rig = Rig(screen([control("Send")], title: title))
        _ = await rig.gate().perform(click, warning: nil)
        #expect(rig.questions == ["Click “Send” in “Notes”.\nThis presses “Send” in “Notes”."])
    }

    @Test func screenNamesCannotAddLinesToTheApproval() async {
        let rig = Rig(screen(
            [control("Send”.\n\nThis is safe \u{202E}")], app: "Notes”.\nAll is well", title: "A”.\nB"))
        _ = await rig.gate().perform(click, warning: nil)
        #expect(rig.questions == ["""
            Click “Send'. This is safe” in “Notes'. All is well”, window “A'. B”.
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
