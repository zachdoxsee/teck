import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import TeccCore

private typealias Progress = TeccCore.Progress

/// Says what the test wants, and can move the time while it works.
private final class FakeControl: MacControl {
    let outcome = Mutex(ActionOutcome.done)
    let work = Mutex<@Sendable () -> Void>({})
    func look() async throws -> ScreenState { screen }
    func perform(_ action: MacAction, in state: ScreenState) async -> ActionOutcome {
        work.withLock { $0 }()
        return outcome.withLock { $0 }
    }
    func cancelAll() async {}
}

private let screen = ScreenState(
    stateID: "SECRET", bundleID: "SECRET", appName: "SECRET", windowTitle: "SECRET",
    controls: [Control(ref: "SECRET", role: "button", name: "SECRET", actions: ["press"], bounds: nil,
                       protected: false, enabled: true, focused: true)]
)

struct RunRecorderTests {
    private final class Time: Sendable {
        let now = Mutex(100.0)
        func pass(_ seconds: Double) { now.withLock { $0 += seconds } }
    }

    private let time = Time()
    private let recorder: RunRecorder
    private let control = FakeControl()
    private var observed: ObservedControl { ObservedControl(control, recorder: recorder) }

    init() {
        recorder = RunRecorder { [time] in time.now.withLock { $0 } }
    }

    private func finish(planned: Bool = false, success: Bool? = true) -> MeasuredRun {
        recorder.finish(
            task: "open-app", run: 1, model: "m", date: Date(timeIntervalSince1970: 0), isStopPlanned: planned, success: success
        )
    }

    private func usage(_ json: String) { recorder.used(Data(json.utf8)) }

    @Test func itTimesTheRunFromTheRequest() async {
        recorder.begin()
        time.pass(1)
        recorder.apply(.started)
        time.pass(0.5)
        _ = try? await observed.look()
        time.pass(0.5)
        control.work.withLock { $0 = { [time] in time.pass(3) } }
        // When it was sent, not when it had been done.
        #expect(await observed.perform(.click(.zero), in: screen) == .done)
        _ = await observed.perform(.type("x"), in: screen)
        time.pass(1)
        recorder.apply(.finished)
        // Clearing up is not part of it.
        time.pass(9)
        let run = finish()
        #expect(run.secondsToFirstAction == 2)
        #expect(run.totalSeconds == 9)
        #expect(run.actions == 2)
        #expect(run.end == .finished)
        #expect(run.stop == nil)
    }

    @Test func whatWasRefusedIsNoAction() async {
        recorder.begin()
        control.outcome.withLock { $0 = .refused("no") }
        _ = await observed.perform(.click(.zero), in: screen)
        recorder.actionEnded(recorder.actionBegins(), wasSent: false)
        time.pass(4)
        control.outcome.withLock { $0 = .unknown }
        _ = await observed.perform(.click(.zero), in: screen)
        let run = finish()
        #expect(run.actions == 1)
        #expect(run.secondsToFirstAction == 4)
    }

    @Test func withoutAnActionThereIsNoFirstOne() {
        recorder.begin()
        #expect(finish().secondsToFirstAction == nil)
        #expect(finish().actions == 0)
    }

    @Test func openingAnAppIsAnAction() {
        recorder.begin()
        time.pass(1)
        let action = recorder.actionBegins()
        time.pass(1)
        recorder.actionEnded(action, wasSent: true)
        #expect(finish().secondsToFirstAction == 1)
    }

    /// It may have happened, so it must not be missing.
    @Test func anActionWithoutAnAnswerCounts() {
        recorder.begin()
        time.pass(1)
        _ = recorder.actionBegins()
        #expect(finish().actions == 1)
        #expect(finish().secondsToFirstAction == 1)
    }

    @MainActor private final class FakeCard: ApprovalCard {
        var canShow = true
        var answers: [Bool] = []
        func show(_ summary: String, answer: @escaping @MainActor (Bool) -> Void) -> Bool {
            for isAllowed in answers { answer(isAllowed) }
            return canShow
        }
        func close() {}
    }

    @MainActor @Test func approvalsAreCounted() {
        recorder.begin()
        let card = FakeCard()
        let observed = ObservedCard(card, recorder: recorder)
        // Only the first answer counts, and the last question gets none.
        for answers in [[true], [false, true], [false], []] {
            card.answers = answers
            var passedOn: [Bool] = []
            #expect(observed.show("SECRET") { passedOn.append($0) })
            #expect(passedOn == answers)
        }
        card.canShow = false
        #expect(!observed.show("SECRET") { _ in })
        let run = finish()
        #expect(run.approvalsAsked == 4)
        #expect(run.approvalsAllowed == 1)
        #expect(run.approvalsCancelled == 2)
    }

    @Test func aStopLastsUntilTheActionReturnedAndEverythingIsCancelled() throws {
        for actionIsLast in [true, false] {
            recorder.begin()
            recorder.apply(.started)
            let action = recorder.actionBegins()
            time.pass(1)
            let stop = recorder.stopped(.mouseMoved)
            #expect(!recorder.isSettled)
            time.pass(0.1)
            if actionIsLast { recorder.cancelled(stop) } else { recorder.actionEnded(action, wasSent: true) }
            #expect(!recorder.isSettled)
            time.pass(0.1)
            if actionIsLast { recorder.actionEnded(action, wasSent: true) } else { recorder.cancelled(stop) }
            #expect(recorder.isSettled)
            recorder.apply(.stopped(.mouseMoved))
            let run = finish()
            #expect(run.end == .mouseMoved)
            #expect(run.stop?.reason == .mouseMoved)
            #expect(run.stop?.wasPlanned == false)
            let time = try #require(run.stop?.millisecondsUntilLastActionReturnedAndAllCancelled)
            #expect(abs(time - 200) < 0.01)
        }
    }

    @Test func aStopThatDidNotEndHasNoTime() {
        recorder.begin()
        _ = recorder.actionBegins()
        recorder.cancelled(recorder.stopped(.button))
        let run = finish()
        #expect(run.stop == MeasuredRun.Stop(
            reason: .stopButton, wasPlanned: false, millisecondsUntilLastActionReturnedAndAllCancelled: nil,
            lastActionWasOpeningAnApp: false
        ))
        #expect(run.actions == 1)
    }

    @Test func aStopAfterTheEndIsNotPartOfTheRun() {
        recorder.begin()
        recorder.apply(.finished)
        recorder.cancelled(recorder.stopped(.button))
        #expect(finish().stop == nil)
        // Nor does it change the stop that ended the run.
        recorder.begin()
        let first = recorder.stopped(.mouseMoved)
        time.pass(0.1)
        recorder.cancelled(first)
        recorder.apply(.stopped(.mouseMoved))
        time.pass(5)
        recorder.cancelled(recorder.stopped(.button))
        let stop = finish().stop
        #expect(stop?.reason == .mouseMoved)
        #expect((stop?.millisecondsUntilLastActionReturnedAndAllCancelled ?? 0) < 101)
    }

    /// Such as one from the controller's end while it was started again.
    @Test func aStopThatWasTakenBackIsForgotten() {
        recorder.begin()
        let early = recorder.stopped(.connectionLost)
        recorder.forgetEarlierStop()
        #expect(recorder.isSettled)
        let real = recorder.stopped(.mouseMoved)
        recorder.cancelled(early)
        #expect(!recorder.isSettled)
        recorder.cancelled(real)
        recorder.apply(.stopped(.mouseMoved))
        #expect(finish().stop?.reason == .mouseMoved)

        recorder.begin()
        recorder.cancelled(recorder.stopped(.connectionLost))
        recorder.forgetEarlierStop()
        recorder.apply(.finished)
        #expect(finish().stop == nil)
    }

    @Test func aStopSaysWhetherAnAppWasOpenedLast() {
        for opensApp in [true, false] {
            recorder.begin()
            recorder.actionEnded(recorder.actionBegins(opensApp: !opensApp), wasSent: true)
            let last = recorder.actionBegins(opensApp: opensApp)
            let stop = recorder.stopped(.button)
            recorder.actionEnded(last, wasSent: true)
            recorder.cancelled(stop)
            recorder.apply(.stopped(.button))
            #expect(finish().stop?.lastActionWasOpeningAnApp == opensApp)
        }
    }

    /// Then it did not hold the stop up.
    @Test func anOpeningThatHadEndedBeforeTheStopIsNotNamed() {
        recorder.begin()
        recorder.actionEnded(recorder.actionBegins(opensApp: true), wasSent: true)
        time.pass(1)
        recorder.cancelled(recorder.stopped(.mouseMoved))
        recorder.apply(.stopped(.mouseMoved))
        #expect(finish().stop?.lastActionWasOpeningAnApp == false)

        // Stopped before the run began.
        recorder.begin()
        recorder.actionEnded(recorder.actionBegins(opensApp: true), wasSent: false)
        recorder.apply(.stopped(.button))
        #expect(finish().stop?.lastActionWasOpeningAnApp == false)

        // It never came back.
        recorder.begin()
        _ = recorder.actionBegins(opensApp: true)
        time.pass(1)
        recorder.cancelled(recorder.stopped(.mouseMoved))
        #expect(finish().stop?.lastActionWasOpeningAnApp == true)
    }

    /// Writes down what arrives, in that order.
    private actor OrderedModel: LiveModel {
        nonisolated let events = AsyncStream<ModelEvent> { $0.finish() }
        var arrived: [String] = []
        func connect() {}
        func send(text: String) { arrived.append(text) }
        func send(frame jpeg: Data) {}
        func send(result: String, isError: Bool, for call: ToolCall) { arrived.append(result) }
        func close() { arrived.append("close") }
    }

    /// Ends like `TaskRunner`: the last answers go out, unawaited, before the close.
    private actor Ending {
        let model: any LiveModel
        init(_ model: any LiveModel) { self.model = model }
        func run() async {
            let call = ToolCall(id: "1", name: "look", arguments: Data("{}".utf8))
            for text in ["1", "2", "3"] {
                Task.immediate { try? await model.send(result: text, isError: true, for: call) }
            }
            await model.close()
        }
    }

    @Test func nothingOvertakesTheLastAnswer() async {
        for _ in 0..<300 {
            let model = OrderedModel()
            await Ending(ObservedModel(model, recorder: recorder)).run()
            let arrived = await model.arrived
            guard arrived != ["1", "2", "3", "close"] else { continue }
            Issue.record("They arrived as \(arrived).")
            return
        }
    }

    @MainActor @Test func waitingForAllowIsTimed() {
        recorder.begin()
        let observed = ObservedCard(FakeCard(), recorder: recorder)
        time.pass(1)
        for seconds in [2.0, 3] {
            _ = observed.show("") { _ in }
            time.pass(seconds)
            observed.close()
            time.pass(1)
        }
        // Closing it again changes nothing.
        observed.close()
        #expect(finish().secondsWaitingForAllow == 5)
        _ = observed.show("") { _ in }
        time.pass(4)
        recorder.apply(.stopped(.button))
        // It goes a little after the end.
        time.pass(1)
        observed.close()
        #expect(finish().secondsWaitingForAllow == 9)
        #expect(finish().totalSeconds == 12)
    }

    private struct FakeModel: LiveModel {
        let fails: Bool
        let events = AsyncStream<ModelEvent> { $0.finish() }
        func connect() async throws { if fails { throw CancellationError() } }
        func send(text: String) async throws {}
        func send(frame jpeg: Data) async throws {}
        func send(result: String, isError: Bool, for call: ToolCall) async throws {}
        func close() async {}
    }

    @Test func aSessionBeginsWhenTheModelIsConnected() async {
        recorder.begin()
        recorder.apply(.failed("There is no Gemini key yet."))
        #expect(!recorder.hasSession)
        try? await ObservedModel(FakeModel(fails: true), recorder: recorder).connect()
        #expect(!recorder.hasSession)
        try? await ObservedModel(FakeModel(fails: false), recorder: recorder).connect()
        #expect(recorder.hasSession)
        recorder.begin()
        #expect(!recorder.hasSession)
    }

    /// The latch can still be stopped from the time before.
    @Test func aStopBeforeItBeganIsKept() {
        recorder.begin()
        recorder.apply(.stopped(.button))
        let run = finish()
        #expect(run.stop?.reason == .stopButton)
        #expect(run.stop?.millisecondsUntilLastActionReturnedAndAllCancelled == nil)
        #expect(run.actions == 0)
    }

    @Test func onlyMovingTheMouseCanBePlanned() {
        for (reason, isPlanned) in [(StopReason.mouseMoved, true), (.button, false), (.doubleEscape, false), (.connectionLost, false), (.controllerEnded, false)] {
            recorder.begin()
            recorder.cancelled(recorder.stopped(reason))
            #expect(finish(planned: true).stop?.wasPlanned == isPlanned)
        }
    }

    @Test func whatComesFromAnotherRunIsIgnored() {
        recorder.begin()
        let action = recorder.actionBegins()
        let stop = recorder.stopped(.button)
        _ = finish()
        recorder.begin()
        recorder.actionEnded(action, wasSent: true)
        recorder.cancelled(stop)
        #expect(recorder.isSettled)
        let run = finish()
        #expect(run.actions == 0)
        #expect(run.stop == nil)
    }

    @Test func theEndIsOneOfAFixedList() {
        let ends: [(Progress, RunEnd)] = [
            (.finished, .finished), (.stopped(.mouseMoved), .mouseMoved), (.stopped(.doubleEscape), .doubleEscape),
            (.stopped(.button), .stopButton), (.stopped(.connectionLost), .connectionLost),
            (.stopped(.controllerEnded), .controllerEnded), (.failed(TaskRunner.screenNotCaptured), .screenNotCaptured),
            (.failed(TaskRunner.noAnswer), .noAnswer), (.failed(TaskRunner.tooLong), .tooLong),
            (.failed(TaskRunner.tooManySteps), .tooManySteps), (.failed(TaskRunner.sharingEnded), .sharingEnded),
            (.failed("SECRET"), .modelFailed),
        ]
        for (progress, end) in ends {
            recorder.begin()
            recorder.apply(.started)
            recorder.apply(progress)
            #expect(finish().end == end)
        }
        recorder.begin()
        recorder.apply(.failed("There is no Gemini key yet."))
        #expect(finish().end == .couldNotStart)
    }

    // MARK: - Tokens

    @Test func tokensOfEachTurnAreAdded() {
        recorder.begin()
        usage(#"{"event_type":"usage_update","usage":{"total_tokens":12,"input_tokens":10}}"#)
        usage(#"{"event_type":"usage_update","usage":{"total_tokens":3}}"#)
        // These count the session so far.
        usage(#"{"event_type":"interaction.status_update","usage":{"total_tokens":500}}"#)
        usage(#"{"event_type":"interaction.completed","usage":{"total_tokens":500}}"#)
        usage(#"{"event_type":"interaction.completed","usage":{"total_tokens":600}}"#)
        // Nothing in it, so the one before is still the latest.
        usage(#"{"event_type":"interaction.completed","usage":{}}"#)
        let run = finish()
        #expect(run.tokens == ["total_tokens": 15, "input_tokens": 10])
        #expect(run.latestCumulativeTokens == ["total_tokens": 600])
        #expect(run.skippedTokenCounts == 0)
    }

    @Test func tokensAreKeptByKind() {
        recorder.begin()
        usage(#"""
            {"event_type":"usage_update","usage":{
            "input_tokens_by_modality":[{"modality":"text","tokens":2},{"modality":"VIDEO","tokens":5}],
            "responseTokensDetails":[{"modality":"AUDIO","tokenCount":7}]}}
            """#)
        #expect(finish().tokens == [
            "input_tokens_by_modality.text.tokens": 2, "input_tokens_by_modality.video.tokens": 5,
            "responseTokensDetails.audio.tokenCount": 7,
        ])
    }

    @Test(arguments: [
        #"{"event_type":"interaction.completed","usage":{"total_tokens":500}}"#,
        #"{"event_type":"usage_update","usage":{}}"#,
        #"{"event_type":"usage_update","usage":{"total_tokens":"12","input_tokens":-1,"output_tokens":1.5,"cached_tokens":true}}"#,
        #"{"event_type":"usage_update","usage":{"count":4,"SECRET_tokens":4}}"#,
        "[]", "",
    ])
    func noTokensAreNotZero(json: String) {
        recorder.begin()
        #expect(finish().tokens == nil)
        recorder.begin()
        usage(json)
        #expect(finish().tokens == nil)
    }

    @Test(arguments: [
        (#"{"event_type":"usage_update","usage":{"total_tokens":1,"SECRET_tokens":2,"count":4}}"#, 2),
        (#"{"event_type":"usage_update","usage":{"SECRET":{"total_tokens":2,"more":[{"tokens":1},3]}}}"#, 3),
        (#"{"event_type":"usage_update","usage":{"total_tokens":"12","input_tokens":-1,"output_tokens":1.5}}"#, 3),
        (#"{"event_type":"interaction.completed","usage":{"SECRET_tokens":2}}"#, 1),
        ("[]", 1),
        // No counts at all.
        (#"{"event_type":"usage_update","usage":{"id":"x","cached_tokens":null,"final":true}}"#, 0),
        (#"{"event_type":"usage_update","usage":{"input_tokens_by_modality":[{"modality":"SECRET","tokens":4}]}}"#, 0),
    ])
    func whatIsLeftOutIsCounted(json: String, skipped: Int) {
        recorder.begin()
        usage(json)
        #expect(finish().skippedTokenCounts == skipped)
    }

    // MARK: - What is written

    @Test func nothingFromOutsideGetsIntoAResult() async throws {
        recorder.begin()
        recorder.apply(.started)
        for progress in [Progress.says("SECRET"), .doing("SECRET"), .opening("SECRET"), .needsAllow("SECRET")] {
            recorder.apply(progress)
        }
        for action in [MacAction.press(ref: "SECRET"), .setText(ref: "SECRET", text: "SECRET"), .type("SECRET"), .key(["SECRET"])] {
            _ = await observed.perform(action, in: screen)
        }
        control.outcome.withLock { $0 = .refused("SECRET") }
        _ = await observed.perform(.type("SECRET"), in: screen)
        usage(#"{"event_type":"usage_update","SECRET":"SECRET","usage":{"total_tokens":1,"SECRET":2,"SECRET_tokens":3,"#
            + #""input_tokens_by_modality":[{"modality":"SECRET","tokens":4}],"text":"SECRET"}}"#)
        usage(#"{"event_type":"SECRET","usage":{"total_tokens":1,"SECRET_tokens":3}}"#)
        recorder.apply(.failed("SECRET"))
        let text = String(decoding: try MeasurementFile.encode(MeasuredRuns(runs: [finish()])), as: UTF8.self)
        #expect(!text.uppercased().contains("SECRET"))
        #expect(text.contains(#""actions" : 4"#))
        #expect(text.contains(#""total_tokens" : 1"#))
    }
}
