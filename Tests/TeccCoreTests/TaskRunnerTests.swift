import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import TeccCore

/// Foundation has one too.
private typealias Progress = TeccCore.Progress

// MARK: - Stand-ins

private struct Broken: LocalizedError { var errorDescription: String? = "It broke." }

/// A clock that moves only when told to.
private final class TestClock: Clock {
    typealias Duration = Swift.Duration
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }

    private struct State {
        var now = Duration.zero
        var sleepers: [UUID: (deadline: Duration, wake: CheckedContinuation<Void, any Error>)] = [:]
    }

    private let state = Mutex(State())
    let minimumResolution = Duration.zero
    var now: Instant { Instant(offset: state.withLock { $0.now }) }
    /// What is being waited for, in seconds from the start.
    var deadlines: [Double] { state.withLock { $0.sleepers.values.map { $0.deadline / .seconds(1) } }.sorted() }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (wake: CheckedContinuation<Void, any Error>) in
                let result: Result<Void, any Error>? = state.withLock { state in
                    if Task.isCancelled { return .failure(CancellationError()) }
                    if deadline.offset <= state.now { return .success(()) }
                    state.sleepers[id] = (deadline.offset, wake)
                    return nil
                }
                if let result { wake.resume(with: result) }
            }
        } onCancel: {
            state.withLock { $0.sleepers.removeValue(forKey: id) }?.wake.resume(throwing: CancellationError())
        }
    }

    func advance(to seconds: Double) {
        let due = state.withLock { state in
            state.now = .seconds(seconds)
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
            for id in due.keys { state.sleepers[id] = nil }
            return due.values.map(\.wake)
        }
        for wake in due { wake.resume() }
    }
}

/// What the runner makes the others do.
private enum Step: String, CaseIterable, Sendable {
    case begin, reply, close
    case startSharing, picture, desktopPoint, stopSharing
    case look, approve, willAct, perform, openApp
}

/// Everything around the runner. A step can be held up, and then ignores
/// cancellation, as the worst real one would.
private final class Rig: MacControl, UserPrompts, ScreenSharing {
    private struct State {
        var steps: [Step] = []
        var held: Set<Step> = []
        var waiting: [Step: [CheckedContinuation<Void, Never>]] = [:]
        var failing: [Step: any Error] = [:]
        var during: [Step: @Sendable () -> Void] = [:]
        var screen = notes
        var typingApp: String?
        var outcomes: [ActionOutcome] = []
        var performed: [MacAction] = []
        var isAllowed = true
        var questions: [String] = []
        var requests: [String] = []
        var turns: [ModelTurn] = []
        var results: [[CallResult]] = []
        /// The number of the picture that each request to the model had.
        var shown: [String] = []
        var pictures = 0
        var usage: [ModelUsage] = []
        var point: CGPoint? = CGPoint(x: 15, y: 15)
        var opened: [String] = []
        var canOpen = true
        var progress: [Progress] = []
        var hasEnded = false
    }

    private let state = Mutex(State())
    let clock = TestClock()
    /// Only for the user's calm, so that `clock` shows what the runner waits for.
    let calm = TestClock()
    let latch: StopLatch
    let takeover: Takeover

    init() {
        latch = StopLatch { _ in }
        takeover = Takeover(
            latch: latch, now: { [clock] in clock.now.offset / .seconds(1) },
            sleep: { [calm] in try await calm.sleep(for: .seconds($0)) }, onChange: { _ in })
    }

    // What tests set
    func hold(_ step: Step) { state.withLock { _ = $0.held.insert(step) } }
    func fail(_ step: Step, _ error: any Error = Broken()) { state.withLock { $0.failing[step] = error } }
    /// Runs each time the step begins.
    func during(_ step: Step, _ work: @escaping @Sendable () -> Void) { state.withLock { $0.during[step] = work } }
    func show(_ screen: ScreenState) { state.withLock { $0.screen = screen } }
    func typing(in app: String?) { state.withLock { $0.typingApp = app } }
    /// One for each action. After the last one, all are done.
    func results(_ outcomes: ActionOutcome...) { state.withLock { $0.outcomes = outcomes } }
    func point(_ point: CGPoint?) { state.withLock { $0.point = point } }
    func refuseToOpen() { state.withLock { $0.canOpen = false } }
    func deny() { state.withLock { $0.isAllowed = false } }
    /// What the model says. After the last one, it has finished.
    func answers(_ turns: ModelTurn...) { state.withLock { $0.turns = turns } }
    func release(_ step: Step) {
        let waiting = state.withLock { state in
            state.held.remove(step)
            return state.waiting.removeValue(forKey: step) ?? []
        }
        for one in waiting { one.resume() }
    }

    // What they read
    var steps: [Step] { state.withLock { $0.steps } }
    func count(_ step: Step) -> Int { steps.count { $0 == step } }
    func isWaiting(_ step: Step) -> Bool { state.withLock { $0.waiting[step]?.isEmpty == false } }
    var performed: [MacAction] { state.withLock { $0.performed } }
    var questions: [String] { state.withLock { $0.questions } }
    var requests: [String] { state.withLock { $0.requests } }
    var results: [[CallResult]] { state.withLock { $0.results } }
    var shown: [String] { state.withLock { $0.shown } }
    var usage: [ModelUsage] { state.withLock { $0.usage } }
    var opened: [String] { state.withLock { $0.opened } }
    var progress: [Progress] { state.withLock { $0.progress } }
    var hasEnded: Bool { state.withLock { $0.hasEnded } }

    private func enter(_ step: Step) async {
        state.withLock { $0.during[step] }?()
        await withCheckedContinuation { (go: CheckedContinuation<Void, Never>) in
            let isHeld = state.withLock { state in
                state.steps.append(step)
                if state.held.contains(step) { state.waiting[step, default: []].append(go) }
                return state.held.contains(step)
            }
            if !isHeld { go.resume() }
        }
    }
    private func enterOrFail(_ step: Step) async throws {
        await enter(step)
        if let error = state.withLock({ $0.failing[step] }) { throw error }
    }

    private struct Model: ComputerModel {
        let rig: Rig

        func begin(_ request: String, picture: ModelPicture) async throws -> ModelTurn {
            rig.state.withLock { $0.requests.append(request) }
            return try await rig.answer(to: picture, .begin)
        }
        func reply(_ results: [CallResult], picture: ModelPicture) async throws -> ModelTurn {
            rig.state.withLock { $0.results.append(results) }
            return try await rig.answer(to: picture, .reply)
        }
        func close() async { await rig.enter(.close) }
    }

    private func answer(to picture: ModelPicture, _ step: Step) async throws -> ModelTurn {
        state.withLock { $0.shown.append(String(decoding: picture.jpeg, as: UTF8.self)) }
        try await enterOrFail(step)
        return state.withLock { $0.turns.isEmpty ? ModelTurn(text: "") : $0.turns.removeFirst() }
    }

    // ScreenSharing
    func start() async throws { try await enterOrFail(.startSharing) }
    func picture() async throws -> Data {
        try await enterOrFail(.picture)
        return state.withLock { state in
            state.pictures += 1
            return Data("\(state.pictures)".utf8)
        }
    }
    func desktopPoint(x: Int, y: Int) async -> CGPoint? {
        await enter(.desktopPoint)
        return state.withLock { $0.point }
    }
    func stop() async { await enter(.stopSharing) }

    // MacControl and UserPrompts
    func look(for action: MacAction?) async throws -> ScreenState {
        try await enterOrFail(.look)
        return state.withLock { $0.screen }
    }
    func perform(_ action: MacAction, in screen: ScreenState) async -> ActionOutcome {
        state.withLock { $0.performed.append(action) }
        await enter(.perform)
        return state.withLock { $0.outcomes.isEmpty ? .done : $0.outcomes.removeFirst() }
    }
    func cancelAll() async {}
    func approve(_ summary: String) async -> Bool {
        state.withLock { $0.questions.append(summary) }
        await enter(.approve)
        return state.withLock { $0.isAllowed }
    }
    func willAct(_ summary: String, action: MacAction) async { await enter(.willAct) }

    // Running
    func makeRunner() -> TaskRunner {
        let gate = ActionGate(
            control: self, policy: RiskPolicy(), latch: latch, takeover: takeover, prompts: self,
            excluded: ActionGate.defaultExclusions, pause: { _ in })
        return TaskRunner(
            model: Model(rig: self), gate: gate, latch: latch, takeover: takeover, screen: self,
            openApp: { name in
                self.state.withLock { $0.opened.append(name) }
                await self.enter(.openApp)
                return self.state.withLock { $0.canOpen }
            }, typingApp: { self.state.withLock { $0.typingApp } },
            onUsage: { usage in self.state.withLock { $0.usage.append(usage) } }, clock: clock)
    }

    @discardableResult
    func run(_ request: String = "Do it") async -> TaskRunner {
        let runner = makeRunner()
        let stream = await runner.run(request)
        Task {
            for await step in stream { state.withLock { $0.progress.append(step) } }
            state.withLock { $0.hasEnded = true }
        }
        return runner
    }

    func ended() async -> Progress? {
        await until { self.hasEnded }
        return progress.last
    }

    /// Runs these calls as the model's first answer, and gives their results.
    func outcome(of calls: ModelCall...) async -> [CallResult] {
        answers(ModelTurn(text: "", calls: calls))
        await run()
        _ = await ended()
        return results.first ?? []
    }
}

/// The suite's time limit ends a wait for something that never comes.
private func until(_ condition: () async -> Bool) async {
    while !(await condition()), !Task.isCancelled { await Task.yield() }
}

private func call(_ name: String, _ arguments: String = "{}", id: String = "1", confirm: String? = nil) -> ModelCall {
    ModelCall(id: id, name: name, arguments: Data(arguments.utf8), confirm: confirm)
}
private func click(_ id: String = "1", confirm: String? = nil) -> ModelCall {
    call("click", #"{"x":1,"y":2}"#, id: id, confirm: confirm)
}
private func answer(_ text: String, id: String = "a") -> ModelCall { call("answer", #"{"text":"\#(text)"}"#, id: id) }

private func screen(_ name: String, bundle: String = "com.apple.Notes", app: String = "Notes") -> ScreenState {
    ScreenState(stateID: "s", bundleID: bundle, appName: app, windowTitle: "Window", controls: [
        Control(ref: "r", role: "button", name: name, actions: ["press"], bounds: CGRect(x: 0, y: 0, width: 40, height: 40),
                protected: false, enabled: true, focused: false),
    ])
}

private let notes = screen("Bold")
private let point = CGPoint(x: 15, y: 15)

@Suite(.timeLimit(.minutes(1))) struct TaskRunnerTests {
    @Test func aWrittenAnswerToAQuestionCountsAsAnAnswer() async {
        for (request, isAnswer) in [("What time is it?", true), ("Open Notes", false)] {
            let rig = Rig()
            rig.answers(ModelTurn(text: "It is 3 pm.", calls: []))
            var seen: [Progress] = []
            for await step in await rig.makeRunner().run(request) { seen.append(step) }
            #expect(seen.contains(.answers("It is 3 pm.")) == isAnswer)
            #expect(seen.last == .finished)
        }
    }

    private let rig = Rig()

    /// Exactly one last word, one clean-up, and nothing after it.
    private func expectCleanEnd(_ last: Progress, _ location: SourceLocation = #_sourceLocation) async {
        #expect(await rig.ended() == last, sourceLocation: location)
        #expect(rig.progress.count(where: \.isEnd) == 1, sourceLocation: location)
        #expect(rig.count(.close) == 1 && rig.count(.stopSharing) == 1, sourceLocation: location)
        #expect(rig.clock.deadlines.isEmpty, sourceLocation: location)
        #expect(rig.latch.listenerCount == 0, sourceLocation: location)
    }

    // MARK: - A whole run

    @Test func aRequestIsCarriedOut() async {
        rig.answers(ModelTurn(text: "One moment.", calls: [click()]), ModelTurn(text: "It is bold."))
        await rig.run("Make it bold")
        await expectCleanEnd(.finished)
        #expect(rig.requests == ["Make it bold"])
        #expect(rig.steps.prefix(9) == [
            .startSharing, .picture, .begin, .desktopPoint, .look, .willAct, .look, .perform, .picture,
        ])
        #expect(rig.progress == [
            .started, .says("One moment.\n"), .doing("Clicking"), .says("It is bold.\n"), .finished,
        ])
        #expect(rig.performed == [.click(point)])
        #expect(rig.results == [[CallResult(id: "1", name: "click", text: "Done.")]])
        // Each time a new one.
        #expect(rig.shown == ["1", "2"])
    }

    @Test func theUseOfEachTurnIsPassedOnOnce() async {
        let used = [ModelUsage(input: 1), ModelUsage(input: 2, output: 3)]
        rig.answers(ModelTurn(text: "", calls: [click()], usage: used[0]), ModelTurn(text: "", usage: used[1]))
        await rig.run()
        _ = await rig.ended()
        #expect(rig.usage == used)
    }

    @Test func severalStepsAreDoneInOrder() async {
        let results = await rig.outcome(of:
            click("a"), call("press_key", #"{"key":"a"}"#, id: "b"), call("open_app", #"{"name":"Mail"}"#, id: "c"))
        #expect(rig.performed == [.click(point), .key(["a"])])
        #expect(rig.opened == ["Mail"])
        #expect(results.map(\.id) == ["a", "b", "c"])
        #expect(results.allSatisfy { !$0.isError })
        // One picture for all of them.
        #expect(rig.count(.picture) == 2)
    }

    @Test(arguments: [ActionOutcome.refused("No."), .unknown])
    func afterAStepThatFailedTheOthersAreNotDone(outcome: ActionOutcome) async {
        rig.results(.done, outcome)
        let results = await rig.outcome(of: click("a"), click("b"), click("c"), call("wait", id: "d"))
        #expect(rig.performed.count == 2)
        #expect(results.map(\.id) == ["a", "b", "c", "d"])
        #expect(results.map(\.isError) == [false, true, true, true])
        #expect(results.suffix(2).allSatisfy { $0.text == TaskRunner.notDone })
        #expect(rig.count(.picture) == 2)
    }

    @Test func aSecondRunFailsAndTouchesNothing() async {
        rig.hold(.begin)
        let runner = await rig.run()
        await until { rig.isWaiting(.begin) }
        let steps = rig.steps
        var second: [Progress] = []
        for await step in await runner.run("Again") { second.append(step) }
        #expect(second == [.failed("This task has already been run.")])
        #expect(rig.steps == steps)
        #expect(!rig.hasEnded)
        rig.release(.begin)
        await expectCleanEnd(.finished)
    }

    // MARK: - Answering a question

    @Test func anAnswerEndsTheRunWithoutAnotherRequest() async {
        rig.answers(ModelTurn(text: "", calls: [click(), answer("It is 3 pm."), click("late")]))
        await rig.run("What time is it?")
        await expectCleanEnd(.finished)
        #expect(rig.progress == [.started, .doing("Clicking"), .answers("It is 3 pm."), .finished])
        #expect(rig.performed.count == 1)
        #expect(rig.count(.reply) == 0 && rig.count(.picture) == 1)
        #expect(rig.questions.isEmpty)
    }

    @Test func anAnswerAfterAFailedStepIsNotGiven() async {
        rig.results(.refused("No."))
        let results = await rig.outcome(of: click(), answer("It is done."))
        #expect(results.last == CallResult(id: "a", name: "answer", text: TaskRunner.notDone, isError: true))
        #expect(!rig.progress.contains(.answers("It is done.")))
    }

    @Test func anEmptyAnswerGoesBackToTheModel() async {
        let results = await rig.outcome(of: answer(" "))
        #expect(results.map(\.isError) == [true])
        #expect(rig.progress == [.started, .finished])
    }

    /// It touches nothing on the Mac.
    @Test func anAnswerIsGivenEvenIfTheUserHasTheMac() async {
        rig.during(.begin) { [rig] in rig.takeover.userActs(isFromController: false, at: 1) }
        rig.answers(ModelTurn(text: "", calls: [answer("Yes.")]))
        await rig.run()
        await expectCleanEnd(.finished)
        #expect(rig.progress.contains(.answers("Yes.")))
    }

    // MARK: - What fails

    @Test(arguments: [Step.startSharing, .picture, .begin])
    private func aFailedStartEndsTheRun(step: Step) async {
        rig.fail(step)
        await rig.run()
        await expectCleanEnd(.failed("It broke."))
        #expect(rig.steps.filter { ![.close, .stopSharing].contains($0) }.last == step)
    }

    /// Nothing is done again, as nobody knows what the answer would have been.
    @Test(arguments: [
        (ComputerModelError.timedOut, TaskRunner.noAnswer),
        (.limitReached, "The account of your AI key has no credit left or has reached its limit."),
        (.serviceFailed, "The AI service is not working right now. Try again later."),
        (.unreadableAnswer, "The model's answer could not be read."),
    ])
    func aFailureOfTheServiceEndsTheRun(error: ComputerModelError, text: String) async {
        rig.fail(.reply, error)
        rig.answers(ModelTurn(text: "", calls: [click()]))
        await rig.run()
        await expectCleanEnd(.failed(text))
        #expect(rig.performed.count == 1 && rig.count(.reply) == 1)
    }

    @Test func aScreenThatCannotBeCapturedIsExplained() async {
        rig.fail(.picture, FrameFeed.CannotCapture())
        await rig.run()
        await expectCleanEnd(.failed(TaskRunner.screenNotCaptured))
    }

    @Test func sharingThatEndsByItselfIsNamed() async {
        rig.fail(.picture, CancellationError())
        await rig.run()
        await expectCleanEnd(.failed(TaskRunner.sharingEnded))
    }

    @Test func aModelThatNeverFinishesIsEndedAfterEightySteps() async {
        let forty = (0..<40).map { call("take_screenshot", id: "\($0)") }
        rig.answers(ModelTurn(text: "", calls: forty), ModelTurn(text: "", calls: forty), ModelTurn(text: "", calls: [click()]))
        await rig.run()
        await expectCleanEnd(.failed(TaskRunner.tooManySteps))
        #expect(rig.results.count == 2)
        #expect(rig.performed.isEmpty)
    }

    @Test func anAnswerIsNoStep() async {
        let eighty = (0..<80).map { call("take_screenshot", id: "\($0)") }
        rig.answers(ModelTurn(text: "", calls: eighty), ModelTurn(text: "", calls: [answer("Yes.")]))
        await rig.run()
        await expectCleanEnd(.finished)
    }

    // MARK: - Stopping

    @Test func nothingBeginsWhileStopped() async {
        rig.latch.stop(.escape)
        await rig.run()
        await expectCleanEnd(.stopped(.escape))
        #expect(Set(rig.steps) == [.close, .stopSharing])
        #expect(rig.latch.isStopped)
    }

    /// Wherever it is, and also if the user has resumed since.
    @Test(arguments: [Step.picture, .begin, .desktopPoint, .look, .approve, .willAct, .perform, .openApp, .reply], [false, true])
    private func aStopEndsTheRunAtOnce(step: Step, resumes: Bool) async {
        rig.show(screen("Send"))
        rig.hold(step)
        rig.answers(ModelTurn(text: "", calls: [
            step == .openApp ? call("open_app", #"{"name":"Mail"}"#) : click(), click("2"),
        ]), ModelTurn(text: "More", calls: [click("3")]))
        // Both steps are done before the model is asked again.
        await rig.run()
        await until { rig.isWaiting(step) }
        rig.latch.stop(.button)
        if resumes { rig.latch.resumeByUser() }
        await expectCleanEnd(.stopped(.button))
        let performed = rig.performed.count, progress = rig.progress
        rig.release(step)
        for _ in 0..<200 { await Task.yield() }
        #expect(rig.performed.count == performed)
        #expect(rig.progress == progress)
    }

    /// Sharing that begins after all, later, is stopped again.
    @Test func sharingThatNeverBeginsDoesNotKeepTheRunOpen() async {
        rig.hold(.startSharing)
        await rig.run()
        await until { rig.isWaiting(.startSharing) }
        rig.latch.stop(.button)
        await until { rig.clock.deadlines.contains(5) }
        rig.clock.advance(to: 5)
        await expectCleanEnd(.stopped(.button))
        rig.release(.startSharing)
        await until { rig.count(.stopSharing) == 2 }
        #expect(rig.count(.picture) == 0)
    }

    @Test func aStopEndsAWait() async {
        rig.answers(ModelTurn(text: "", calls: [call("wait", #"{"seconds":5}"#)]))
        await rig.run()
        await until { rig.clock.deadlines == [5, 600] }
        rig.latch.stop(.escape)
        await expectCleanEnd(.stopped(.escape))
    }

    @Test func droppingTheStreamEndsTheRun() async {
        rig.hold(.begin)
        let runner = rig.makeRunner()
        var stream: AsyncStream<Progress>? = await runner.run("Do it")
        let reading = Task { [stream] in if let stream { for await _ in stream {} } }
        stream = nil
        await until { rig.isWaiting(.begin) }
        reading.cancel()
        await until { rig.count(.stopSharing) == 1 }
        #expect(rig.count(.close) == 1)
        rig.release(.begin)
    }

    // MARK: - Giving way

    /// Whatever came of it, the user may have changed it since.
    @Test(arguments: [Step.look, .willAct, .perform])
    private func aStepTheUserInterruptedIsReportedAndTheRestIsNotDone(step: Step) async {
        rig.during(step) { [rig] in
            rig.takeover.userActs(isFromController: false, at: 1)
            rig.takeover.goOn()
        }
        let results = await rig.outcome(of: click("a"), click("b"))
        #expect(results.map(\.text) == [
            "The user moved the mouse, so this may be done only in part. Look at the new picture.", TaskRunner.outOfDate,
        ])
        #expect(results.allSatisfy { $0.isError })
        #expect(rig.performed.count == (step == .perform ? 1 : 0))
        #expect(rig.shown.count == 2)
    }

    /// It was chosen by a picture that no longer counts.
    @Test func aStepFromBeforeTheUserUsedTheMacIsNotDone() async {
        rig.during(.begin) { [rig] in
            rig.takeover.userActs(isFromController: false, at: 1)
            rig.takeover.goOn()
        }
        let results = await rig.outcome(of: click())
        #expect(results.map(\.text) == [TaskRunner.outOfDate])
        #expect(rig.performed.isEmpty)
    }

    @Test func noPictureIsTakenWhileTheUserHasTheMac() async {
        rig.during(.perform) { [rig] in rig.takeover.userActs(isFromController: false, at: 1) }
        rig.answers(ModelTurn(text: "", calls: [click()]))
        await rig.run()
        await until { rig.latch.listenerCount == 2 }
        for _ in 0..<200 { await Task.yield() }
        #expect(rig.count(.picture) == 1 && rig.count(.reply) == 0)
        #expect(!rig.hasEnded)
        rig.takeover.goOn()
        #expect(await rig.ended() == .finished)
        #expect(rig.shown == ["1", "2"])
    }

    @Test func afterMovingTheMouseItGoesOnByItself() async {
        rig.during(.perform) { [rig] in rig.takeover.mouse(dx: 50, dy: 0, isFromController: false, at: 0) }
        rig.answers(ModelTurn(text: "", calls: [click()]))
        await rig.run()
        await until { !rig.calm.deadlines.isEmpty }
        #expect(rig.count(.picture) == 1)
        rig.clock.advance(to: 1.1)
        rig.calm.advance(to: 1.1)
        #expect(await rig.ended() == .finished)
        #expect(rig.shown == ["1", "2"])
    }

    @Test func aPictureTakenWhileTheUserMovedIsNotShared() async {
        let isFirst = Mutex(true)
        rig.during(.picture) { [rig] in
            guard isFirst.withLock({ defer { $0 = false }; return $0 }) else { return }
            rig.takeover.userActs(isFromController: false, at: 1)
            rig.takeover.goOn()
        }
        await rig.run()
        await expectCleanEnd(.finished)
        #expect(rig.shown == ["2"])
    }

    @Test func aStopWhileTheUserHasTheMacEndsTheRun() async {
        rig.during(.perform) { [rig] in rig.takeover.userActs(isFromController: false, at: 1) }
        rig.answers(ModelTurn(text: "", calls: [click()]))
        await rig.run()
        await until { rig.latch.listenerCount == 2 }
        rig.takeover.escape(isFromController: false)
        #expect(await rig.ended() == .stopped(.escape))
        #expect(rig.count(.picture) == 1)
    }

    // MARK: - Time

    @Test func aRunEndsAfterTenMinutes() async {
        rig.hold(.begin)
        await rig.run()
        await until { rig.isWaiting(.begin) && rig.clock.deadlines == [600] }
        rig.clock.advance(to: 599)
        #expect(!rig.hasEnded)
        rig.clock.advance(to: 600)
        await expectCleanEnd(.failed(TaskRunner.tooLong))
        rig.release(.begin)
    }

    @Test func theUsersTimeToAnswerDoesNotCount() async {
        rig.show(screen("Send"))
        rig.hold(.approve)
        rig.answers(ModelTurn(text: "", calls: [click()]))
        await rig.run()
        await until { rig.isWaiting(.approve) && rig.clock.deadlines == [600] }
        rig.clock.advance(to: 1000)
        await until { !rig.clock.deadlines.isEmpty }
        #expect(!rig.hasEnded)
        rig.hold(.reply)
        rig.release(.approve)
        await until { rig.isWaiting(.reply) }
        rig.clock.advance(to: 1599)
        await until { !rig.clock.deadlines.isEmpty }
        #expect(!rig.hasEnded)
        rig.clock.advance(to: 1601)
        await expectCleanEnd(.failed(TaskRunner.tooLong))
        rig.release(.reply)
    }

    @Test func theTimeTheUserHasTheMacDoesNotCount() async {
        rig.during(.perform) { [rig] in rig.takeover.userActs(isFromController: false, at: 0) }
        rig.answers(ModelTurn(text: "", calls: [click()]))
        await rig.run()
        await until { rig.latch.listenerCount == 2 && rig.clock.deadlines == [600] }
        rig.clock.advance(to: 590)
        rig.takeover.goOn()
        await until { rig.hasEnded || rig.count(.reply) == 1 }
        #expect(await rig.ended() == .finished)
    }

    // MARK: - What the model learns

    @Test(arguments: [
        (ActionOutcome.done, "Done.", false), (.refused("No."), "No.", true),
        (.unknown, "It is not known whether this happened. Look at the new picture before doing anything else.", true),
    ])
    func theModelLearnsTheOutcome(outcome: ActionOutcome, text: String, isError: Bool) async {
        rig.results(outcome)
        #expect(await rig.outcome(of: click()) == [CallResult(id: "1", name: "click", text: text, isError: isError)])
        #expect(rig.performed.count == 1)
    }

    @Test(arguments: [
        ("click", #"{"x":1,"y":2}"#, .click(point)), ("double_click", #"{"x":1,"y":2}"#, .click(point, .double)),
        ("right_click", #"{"x":1,"y":2}"#, .click(point, .right)), ("move", #"{"x":1,"y":2}"#, .move(point)),
        ("drag_and_drop", #"{"start_x":1,"start_y":2,"end_x":3,"end_y":4}"#, .drag(from: point, to: point)),
        ("scroll", #"{"x":1,"y":2,"direction":"down","magnitude_in_pixels":70}"#, .scroll(at: point, direction: .down, amount: 70)),
        ("type", #"{"text":"hi"}"#, .type("hi")), ("press_key", #"{"key":"Enter"}"#, .key(["return"])),
        ("hotkey", #"{"keys":["cmd","c"]}"#, .key(["cmd", "c"])),
    ] as [(String, String, MacAction)])
    func eachStepBecomesOneAction(name: String, arguments: String, action: MacAction) async {
        let results = await rig.outcome(of: call(name, arguments))
        #expect(rig.performed == [action])
        #expect(results.map(\.isError) == [false])
    }

    @Test(arguments: [("click", #"{"x":1}"#), ("click", #"{"x":1001,"y":2}"#), ("explode", "{}"), ("open_app", "{}")])
    func whatCannotBeReadIsNotDone(name: String, arguments: String) async {
        let results = await rig.outcome(of: call(name, arguments))
        #expect(results.map(\.isError) == [true])
        #expect(rig.performed.isEmpty && rig.opened.isEmpty && rig.count(.look) == 0)
    }

    @Test func aPlaceThatIsNotSharedAnyMoreIsRefused() async {
        rig.point(nil)
        #expect(await rig.outcome(of: click()).first?.text == "The displays changed. Look at the new picture.")
        #expect(rig.count(.look) == 0)
    }

    @Test func aWaitTakesAsLongAsAsked() async {
        rig.answers(ModelTurn(text: "", calls: [call("wait", #"{"seconds":2.5}"#)]))
        await rig.run()
        await until { rig.clock.deadlines == [2.5, 600] }
        rig.clock.advance(to: 2.5)
        await expectCleanEnd(.finished)
        #expect(rig.results.first?.first?.text == "Waited.")
    }

    // MARK: - Typing

    /// Return can send what was typed, so it is a step of its own.
    @Test func returnIsJudgedOnItsOwn() async {
        rig.show(screen("Bold", bundle: "com.apple.MobileSMS", app: "Messages"))
        let results = await rig.outcome(of: call("type", #"{"text":"hi","press_enter":true}"#))
        #expect(rig.performed == [.type("hi"), .key(["return"])])
        #expect(rig.questions.count == 1)
        #expect(results == [CallResult(id: "1", name: "type", text: "Done.")])
    }

    /// Not once for the text and once more for Return.
    @Test func aWarningAboutTextWithReturnIsAskedOnce() async {
        let results = await rig.outcome(of: call("type", #"{"text":"hi","press_enter":true}"#, confirm: "Risky."))
        #expect(rig.performed == [.type("hi"), .key(["return"])])
        #expect(rig.questions.count == 1 && rig.questions.first?.contains("return") == true)
        #expect(results.map(\.acknowledged) == [true])
    }

    @Test func aWarningAboutTextAloneIsAskedBeforeIt() async {
        rig.deny()
        _ = await rig.outcome(of: call("type", #"{"text":"hi"}"#, confirm: "Risky."))
        #expect(rig.questions.count == 1 && rig.performed.isEmpty)
    }

    /// The user may have scrolled before answering.
    @Test func nothingFollowsAQuestionInTheSameTurn() async {
        let results = await rig.outcome(of: click("a", confirm: "Risky."), click("b"), call("wait", id: "c"))
        #expect(rig.performed.count == 1)
        #expect(results.map(\.text) == ["Done.", TaskRunner.afterQuestion, TaskRunner.afterQuestion])
    }

    @Test func anAnswerMayFollowAQuestion() async {
        rig.answers(ModelTurn(text: "", calls: [click(confirm: "Risky."), answer("Yes")]))
        await rig.run()
        #expect(await rig.ended() == .finished)
        #expect(rig.progress.contains(.answers("Yes")))
    }

    @Test func withoutTheTextThereIsNoReturn() async {
        rig.results(.unknown)
        let results = await rig.outcome(of: call("type", #"{"text":"hi","press_enter":true}"#))
        #expect(rig.performed == [.type("hi")])
        #expect(results.map(\.isError) == [true])
    }

    @Test func theModelLearnsThatOnlyReturnIsMissing() async {
        rig.results(.done, .refused("No."))
        let results = await rig.outcome(of: call("type", #"{"text":"hi","press_enter":true}"#))
        #expect(results.first?.text == "The text was typed, but Return was not pressed as it should: No.")
        #expect(results.first?.isError == true)
    }

    @Test func typingGoesOnlyToTheAppOfThePicture() async {
        rig.typing(in: "com.apple.mail")
        let results = await rig.outcome(of: call("type", #"{"text":"hi"}"#))
        #expect(results.map(\.isError) == [true])
        #expect(rig.performed.isEmpty)
    }

    // MARK: - Opening apps

    @Test(arguments: [true, false]) func openAppReportsWhetherItWorked(works: Bool) async {
        if !works { rig.refuseToOpen() }
        let results = await rig.outcome(of: call("open_app", #"{"name":"Mail"}"#))
        #expect(rig.opened == ["Mail"])
        #expect(results.map(\.isError) == [!works])
        #expect(rig.progress.contains(.opening("“Mail”")))
        #expect(rig.questions.isEmpty)
    }

    // MARK: - Google's own check

    @Test func whatGoogleWantsConfirmedIsAskedAndAcknowledged() async {
        let results = await rig.outcome(of: click(confirm: "You accept terms."))
        #expect(rig.questions.count == 1)
        #expect(rig.questions.first?.contains("You accept terms.") == true)
        #expect(results == [CallResult(id: "1", name: "click", text: "Done.", acknowledged: true)])
    }

    @Test(arguments: ["click", "open_app", "wait", "take_screenshot"])
    func aNoIsNeverAcknowledged(name: String) async {
        rig.deny()
        let results = await rig.outcome(of: call(name, #"{"x":1,"y":2,"name":"Mail"}"#, confirm: "Risky."))
        #expect(rig.questions.count == 1)
        #expect(results == [CallResult(id: "1", name: name, text: "You said no", isError: true)])
        #expect(rig.performed.isEmpty && rig.opened.isEmpty)
    }

    @Test func openingAnAppAfterAYesIsAcknowledged() async {
        let results = await rig.outcome(of: call("open_app", #"{"name":"Mail"}"#, confirm: "Risky."))
        #expect(rig.opened == ["Mail"])
        #expect(results.map(\.acknowledged) == [true])
    }
}
