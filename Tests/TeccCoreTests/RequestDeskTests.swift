import Foundation
import Synchronization
import Testing
@testable import TeccCore

private typealias Progress = TeccCore.Progress

private final class CountingControl: MacControl {
    let cancels = Mutex(0)
    let isHeld = Mutex(false)
    func look() async throws -> ScreenState { throw CancellationError() }
    func perform(_ action: MacAction, in state: ScreenState) async -> ActionOutcome { .unknown }
    func cancelAll() async {
        cancels.withLock { $0 += 1 }
        while isHeld.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(1)) }
    }
}

private struct Broken: LocalizedError { var errorDescription: String? = "It broke." }

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct RequestDeskTests {
    @MainActor
    private final class World {
        var key: String? = "k"
        var missing: [String] = []
        var controlError: (any Error)?
        var holdsControl = false
        var holdsKey = false
        var isControlRunning = true
        var watchProblem: String?
        var isWatching = false
        var steps: [String] = []
        var wasStoppedAtRun: Bool?
        var progress: [Progress] = []
        var phases: [RequestDesk.Phase] = []
        var run: AsyncStream<Progress>.Continuation?
        let control = CountingControl()
        let ticks = AsyncStream.makeStream(of: Void.self)
        let latch = StopLatch { _ in }
        private(set) var desk: RequestDesk!

        init() {
            let ticks = ticks.stream
            desk = RequestDesk(latch: latch, parts: .init(
                key: { [unowned self] in
                    steps.append("key")
                    while holdsKey { try? await Task.sleep(for: .milliseconds(1)) }
                    return key
                },
                missingAccess: { [unowned self] in steps.append("access"); return missing },
                control: { [unowned self] in
                    steps.append("control")
                    while holdsControl { try? await Task.sleep(for: .milliseconds(1)) }
                    if let controlError { throw controlError }
                    return control
                },
                cancelControl: { [unowned self] in
                    steps.append("cancel")
                    controlError = Broken()
                    holdsControl = false
                },
                isControlRunning: { [unowned self] in isControlRunning },
                startWatching: { [unowned self] in
                    steps.append("watch")
                    isWatching = watchProblem == nil
                    return watchProblem
                },
                isWatching: { [unowned self] in isWatching },
                stopWatching: { [unowned self] in steps.append("unwatch"); isWatching = false },
                run: { [unowned self] request, key, _ in
                    steps.append("run \(request) \(key)")
                    wasStoppedAtRun = latch.isStopped
                    let (stream, run) = AsyncStream.makeStream(of: Progress.self)
                    self.run = run
                    return stream
                }
            ), sleep: { _ in
                for await _ in ticks { return }
                throw CancellationError()
            })
            desk.onPhase = { [unowned self] in phases.append($0) }
            desk.onProgress = { [unowned self] in progress.append($0) }
        }
    }

    private let world = World()
    private var desk: RequestDesk { world.desk }

    private func until(_ condition: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(1)) }
    }
    private func untilIdle() async { await until { desk.phase == .idle } }
    private var failure: String? {
        if case .failed(let text) = world.progress.last { text } else { nil }
    }

    @Test func aRequestGoesThroughEveryStepInOrder() async {
        world.latch.stop(.button)
        #expect(desk.send(" open it \n"))
        await until { world.run != nil }
        #expect(world.steps == ["key", "access", "control", "watch", "run open it k"])
        #expect(world.wasStoppedAtRun == false)
        #expect(desk.phase == .running)
        world.run?.yield(.started)
        world.run?.yield(.finished)
        world.run?.finish()
        await untilIdle()
        #expect(world.progress == [.started, .finished])
        // At its end, and once more when everything has closed.
        #expect(world.control.cancels.withLock { $0 } == 2)
        #expect(world.steps.last == "unwatch")
        #expect(world.phases == [.preparing, .running, .ending, .idle])
    }

    /// Closing the model and the sharing can take seconds, in which an action
    /// would go on.
    @Test(arguments: [TeccCore.Progress.finished, .failed("It broke."), .stopped(.controllerEnded)])
    func whateverEndsItTheLastActionIsCancelledAtOnce(end: TeccCore.Progress) async {
        desk.send("x")
        await until { world.run != nil }
        for step in [Progress.started, .says("a"), .doing("b"), .opening("c")] { world.run?.yield(step) }
        await until { world.progress.count == 4 }
        #expect(world.control.cancels.withLock { $0 } == 0)
        // An answer to it is not waited for, so that the end shows at once.
        world.control.isHeld.withLock { $0 = true }
        world.run?.yield(end)
        await until { world.control.cancels.withLock { $0 } == 1 }
        #expect(world.control.cancels.withLock { $0 } == 1)
        #expect(world.progress.last == end)
        #expect(desk.phase == .running)
        world.control.isHeld.withLock { $0 = false }
        world.run?.finish()
        await untilIdle()
        #expect(world.control.cancels.withLock { $0 } == 2)
    }

    /// A stop after this one is real, so nothing may be forgotten later.
    @Test func itSaysSoBeforeItReleasesTheLatch() async {
        world.latch.stop(.connectionLost)
        var wasStopped: [Bool] = []
        desk.onRelease = { [world] in wasStopped.append(world.latch.isStopped) }
        desk.send("x")
        await until { world.run != nil }
        #expect(wasStopped == [true])
        world.run?.finish()
        await untilIdle()
        #expect(wasStopped == [true])
    }

    @Test func theNextOneWaitsUntilEverythingHasEnded() async {
        world.control.isHeld.withLock { $0 = true }
        #expect(desk.send("one"))
        #expect(!desk.send("two"))
        await until { world.run != nil }
        #expect(!desk.send("two"))
        world.run?.finish()
        await until { world.control.cancels.withLock { $0 } == 1 }
        #expect(!desk.send("two"))
        world.control.isHeld.withLock { $0 = false }
        await untilIdle()
        world.run = nil
        #expect(desk.send("two"))
        await until { world.run != nil }
        #expect(world.steps.last == "run two k")
        world.run?.finish()
        await untilIdle()
    }

    @Test func nothingToDoIsNotSent() {
        #expect(!desk.send("  \n"))
        #expect(desk.phase == .idle)
    }

    @Test func withoutAKeyItSaysSo() async {
        for key in [nil, ""] {
            world.key = key
            desk.send("x")
            await untilIdle()
            #expect(failure == "There is no Gemini key yet. Paste one in the Tecc window.")
        }
        #expect(!world.steps.contains("access"))
    }

    @Test func missingAccessIsNamed() async {
        world.missing = ["Accessibility", "Screen Recording"]
        desk.send("x")
        await untilIdle()
        #expect(failure == "Tecc is missing access: Accessibility, Screen Recording. Choose Request Access in the Tecc window.")
        #expect(!world.steps.contains("control"))
    }

    @Test func aControllerThatDoesNotStartIsReported() async {
        world.controlError = Broken()
        desk.send("x")
        await untilIdle()
        #expect(failure == "It broke.")
        #expect(!world.steps.contains("watch"))
        // And the next one can work.
        world.controlError = nil
        desk.send("x")
        await until { world.run != nil }
        world.run?.finish()
        await untilIdle()
    }

    @Test func itDoesNotRunWhenTheUserCannotTakeOver() async {
        world.watchProblem = "Input Monitoring"
        desk.send("x")
        await untilIdle()
        #expect(failure == "Tecc cannot tell when you take over, so it did not start. "
            + "Allow Tecc in System Settings, Privacy & Security, Input Monitoring.")
        #expect(world.run == nil)
    }

    @Test func aStopWhileItIsPreparedCountsAtOnce() async {
        world.latch.stop(.button)
        world.holdsControl = true
        desk.send("x")
        await until { world.steps.contains("control") }
        desk.stop(.button)
        #expect(!desk.send("y"))
        await untilIdle()
        #expect(world.steps.last == "cancel")
        #expect(world.run == nil)
        #expect(world.latch.isStopped)
        #expect(world.progress == [.stopped(.button)])
        #expect(!world.isWatching)
        // It does not hold back the next one.
        world.controlError = nil
        desk.send("y")
        await until { world.run != nil }
        world.run?.finish()
        await untilIdle()
    }

    /// An open question of macOS about the keychain cannot be taken back.
    @Test func aStopIsNotCalledDoneWhileTheKeyIsStillBeingRead() async {
        world.holdsKey = true
        desk.send("x")
        await until { world.steps.contains("key") }
        desk.stop(.button)
        desk.stop(.doubleEscape)
        #expect(desk.phase == .ending)
        #expect(world.progress.isEmpty)
        #expect(!desk.send("y"))
        world.holdsKey = false
        await untilIdle()
        #expect(world.progress == [.stopped(.button)])
        #expect(world.phases == [.preparing, .ending, .idle])
        #expect(!world.steps.contains("access"))
        #expect(world.latch.isStopped)
    }

    @Test func aControllerThatHasJustEndedIsNotUsed() async {
        world.isControlRunning = false
        // As its end does.
        world.latch.stop(.connectionLost)
        desk.send("x")
        await until { desk.phase == .idle || world.run != nil }
        world.run?.finish()
        await untilIdle()
        #expect(failure == "The controller ended while it was starting. Try again.")
        #expect(world.run == nil)
        #expect(world.latch.isStopped)
        #expect(!world.isWatching)
    }

    @Test func aStopWhileItRunsStopsTheLatch() async {
        desk.send("x")
        await until { world.run != nil }
        desk.stop(.button)
        #expect(world.latch.isStopped)
        world.run?.yield(.stopped(.button))
        world.run?.finish()
        await untilIdle()
        #expect(world.progress == [.stopped(.button)])
    }

    @Test func aStopWithoutARequestDoesNothing() {
        desk.stop(.button)
        #expect(!world.latch.isStopped)
        #expect(world.progress.isEmpty)
    }

    @Test func itStopsWhenTheUserCannotTakeOverAnyMore() async {
        desk.send("x")
        await until { world.run != nil }
        world.ticks.continuation.yield()
        try? await Task.sleep(for: .milliseconds(20))
        #expect(!world.latch.isStopped)
        world.isWatching = false
        world.ticks.continuation.yield()
        await until { world.latch.isStopped }
        #expect(world.latch.isStopped)
        world.run?.finish()
        await untilIdle()
    }

    @Test func quittingWaitsForTheEndButNotForever() async {
        await desk.waitForEnd(atMost: .seconds(30))
        desk.send("x")
        await until { world.run != nil }
        await desk.waitForEnd(atMost: .milliseconds(20))
        #expect(desk.phase == .running)
        world.run?.finish()
        await desk.waitForEnd(atMost: .seconds(30))
        #expect(desk.phase == .idle)
    }
}
