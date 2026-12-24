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
    func look(for action: MacAction?) async throws -> ScreenState { screen }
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

    private func finish(planned: Bool = false, success: Bool? = true, model: String = "m") -> MeasuredRun {
        recorder.finish(
            task: "open-app", run: 1, model: model, date: Date(timeIntervalSince1970: 0), isStopPlanned: planned, success: success
        )
    }

    @Test func itTimesTheRunFromTheRequest() async {
        recorder.begin()
        time.pass(1)
        recorder.apply(.started)
        time.pass(0.5)
        _ = try? await observed.look(for: nil)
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
            let stop = recorder.stopped(.escape)
            #expect(!recorder.isSettled)
            time.pass(0.1)
            if actionIsLast { recorder.cancelled(stop) } else { recorder.actionEnded(action, wasSent: true) }
            #expect(!recorder.isSettled)
            time.pass(0.1)
            if actionIsLast { recorder.actionEnded(action, wasSent: true) } else { recorder.cancelled(stop) }
            #expect(recorder.isSettled)
            recorder.apply(.stopped(.escape))
            let run = finish()
            #expect(run.end == .escape)
            #expect(run.stop?.reason == .escape)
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
        let first = recorder.stopped(.escape)
        time.pass(0.1)
        recorder.cancelled(first)
        recorder.apply(.stopped(.escape))
        time.pass(5)
        recorder.cancelled(recorder.stopped(.button))
        let stop = finish().stop
        #expect(stop?.reason == .escape)
        #expect((stop?.millisecondsUntilLastActionReturnedAndAllCancelled ?? 0) < 101)
    }

    /// Such as one from the controller's end while it was started again.
    @Test func aStopThatWasTakenBackIsForgotten() {
        recorder.begin()
        let early = recorder.stopped(.pausedTooLong)
        recorder.forgetEarlierStop()
        #expect(recorder.isSettled)
        let real = recorder.stopped(.escape)
        recorder.cancelled(early)
        #expect(!recorder.isSettled)
        recorder.cancelled(real)
        recorder.apply(.stopped(.escape))
        #expect(finish().stop?.reason == .escape)

        recorder.begin()
        recorder.cancelled(recorder.stopped(.pausedTooLong))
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
        recorder.cancelled(recorder.stopped(.escape))
        recorder.apply(.stopped(.escape))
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
        recorder.cancelled(recorder.stopped(.escape))
        #expect(finish().stop?.lastActionWasOpeningAnApp == true)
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

    private struct FakeModel: ComputerModel {
        let fails: Bool
        func begin(_ request: String, picture: ModelPicture) async throws -> ModelTurn {
            if fails { throw ComputerModelError.noConnection }
            return ModelTurn(text: request)
        }
        func reply(_ results: [CallResult], picture: ModelPicture) async throws -> ModelTurn {
            ModelTurn(text: results.map(\.text).joined())
        }
        func close() async {}
    }

    @Test func aSessionBeginsWhenTheModelHasAnswered() async throws {
        let picture = ModelPicture(jpeg: Data())
        recorder.begin()
        recorder.apply(.failed("There is no Gemini key yet."))
        #expect(!recorder.hasSession)
        _ = try? await ObservedModel(FakeModel(fails: true), recorder: recorder).begin("a", picture: picture)
        #expect(!recorder.hasSession)
        let model = ObservedModel(FakeModel(fails: false), recorder: recorder)
        #expect(try await model.begin("a", picture: picture).text == "a")
        #expect(recorder.hasSession)
        #expect(try await model.reply([CallResult(id: "1", name: "x", text: "b")], picture: picture).text == "b")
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

    @Test func onlyEscapeCanBePlanned() {
        for (reason, isPlanned) in [(StopReason.escape, true), (.button, false), (.pausedTooLong, false)] {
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
            (.finished, .finished), (.stopped(.escape), .escape), (.stopped(.button), .stopButton),
            (.stopped(.pausedTooLong), .pausedTooLong), (.failed(TaskRunner.screenNotCaptured), .screenNotCaptured),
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
        recorder.used(ModelUsage(input: 1000, cached: 0, output: 50))
        recorder.used(ModelUsage(input: 3000, cached: 1000, output: 150))
        let run = finish(model: "gemini-4-carbon")
        #expect(run.inputTokens == 4000 && run.cachedTokens == 1000 && run.outputTokens == 200)
        #expect(run.dollars == ComputerModelChoice.carbon.cost(of: ModelUsage(input: 4000, cached: 1000, output: 200)))
        // The next run starts at nothing.
        recorder.begin()
        #expect(finish().inputTokens == 0)
        // Tecc knows no price for this one.
        #expect(finish().dollars == nil)
    }

    // MARK: - What is written

    @Test func nothingFromOutsideGetsIntoAResult() async throws {
        recorder.begin()
        recorder.apply(.started)
        for progress in [Progress.says("SECRET"), .answers("SECRET"), .doing("SECRET"), .opening("SECRET"), .needsAllow("SECRET")] {
            recorder.apply(progress)
        }
        for action in [MacAction.type("SECRET"), .key(["SECRET"])] {
            _ = await observed.perform(action, in: screen)
        }
        control.outcome.withLock { $0 = .refused("SECRET") }
        _ = await observed.perform(.type("SECRET"), in: screen)
        recorder.used(ModelUsage(input: 7))
        recorder.apply(.failed("SECRET"))
        let text = String(decoding: try MeasurementFile.encode(MeasuredRuns(runs: [finish()])), as: UTF8.self)
        #expect(!text.uppercased().contains("SECRET"))
        #expect(text.contains(#""actions" : 2"#))
        #expect(text.contains(#""inputTokens" : 7"#))
    }
}
