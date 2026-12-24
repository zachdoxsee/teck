import Foundation
import Synchronization
import Testing
@testable import TeccCore

/// Records what `onStop` saw.
private final class Recorder: Sendable {
    let reasons = Mutex<[StopReason]>([])
    let latch = Mutex<StopLatch?>(nil)
    let stoppedInCallback = Mutex<[Bool]>([])

    func makeLatch() -> StopLatch {
        StopLatch { reason in self.reasons.withLock { $0.append(reason) } }
    }

    var seen: [StopReason] { reasons.withLock { $0 } }
}

struct StopLatchTests {
    // MARK: - Waiting

    @Test func waitingEndsWithTheTimeOrAStop() async {
        let latch = StopLatch { _ in }
        #expect(await latch.waitForStop {} == false)
        #expect(await latch.waitForStop(upTo: .milliseconds(5)) == false)
        #expect(latch.listenerCount == 0)
        let wait = Task { await latch.waitForStop(upTo: .seconds(60)) }
        for _ in 0..<1000 where latch.listenerCount == 0 { try? await Task.sleep(for: .milliseconds(1)) }
        latch.stop(.button)
        #expect(await wait.value)
        #expect(await latch.waitForStop(upTo: .seconds(60)))
    }

    @Test(.timeLimit(.minutes(1))) func waitingEndsWithTheTask() async {
        let latch = StopLatch { _ in }
        let wait = Task { await latch.waitForStop(upTo: .seconds(600)) }
        wait.cancel()
        #expect(await wait.value == false)
    }

    // MARK: - Latch

    private func all(_ stops: AsyncStream<StopReason>) async -> [StopReason] {
        await stops.reduce(into: []) { $0.append($1) }
    }

    @Test func newLatchIsNotStopped() {
        let recorder = Recorder()
        #expect(!recorder.makeLatch().isStopped)
        #expect(recorder.seen.isEmpty)
    }

    @Test func repeatedStopsRunOnStopOnce() {
        let recorder = Recorder()
        let latch = recorder.makeLatch()
        latch.stop(.escape)
        latch.stop(.button)
        latch.stop(.escape)
        #expect(latch.isStopped)
        #expect(recorder.seen == [.escape])
    }

    @Test func onlyResumeByUserClearsIt() {
        let recorder = Recorder()
        let latch = recorder.makeLatch()
        latch.stop(.escape)
        latch.stop(.pausedTooLong)
        #expect(latch.isStopped)
        latch.resumeByUser()
        #expect(!latch.isStopped)
        latch.stop(.button)
        #expect(latch.isStopped)
        #expect(recorder.seen == [.escape, .button])
    }

    @Test func countsStopsAlsoAfterResuming() {
        let latch = Recorder().makeLatch()
        #expect(latch.stopCount == 0)
        latch.stop(.button)
        latch.stop(.button)
        latch.resumeByUser()
        #expect(latch.stopCount == 1)
        latch.stop(.button)
        #expect(latch.stopCount == 2)
    }

    @Test func aListenerLearnsTheNextStopAndNoLaterOne() async {
        let latch = Recorder().makeLatch()
        let (one, other) = (latch.nextStop(), latch.nextStop())
        latch.stop(.escape)
        latch.resumeByUser()
        latch.stop(.button)
        #expect(await all(one) == [.escape])
        #expect(await all(other) == [.escape])
    }

    @Test func aListenerLearnsAStopThatCameBeforeIt() async {
        let latch = Recorder().makeLatch()
        latch.stop(.escape)
        latch.stop(.button)
        #expect(await all(latch.nextStop()) == [.escape])
        latch.resumeByUser()
        let next = latch.nextStop()
        latch.stop(.button)
        #expect(await all(next) == [.button])
    }

    @Test func aListenerThatIsDroppedIsForgotten() {
        let latch = Recorder().makeLatch()
        do { _ = latch.nextStop() }
        #expect(latch.listenerCount == 0)
    }

    @Test func stopsFromManyThreadsRunOnStopOnce() {
        for _ in 0..<50 {
            let recorder = Recorder()
            let latch = recorder.makeLatch()
            DispatchQueue.concurrentPerform(iterations: 200) { _ in latch.stop(.button) }
            #expect(recorder.seen == [.button])
        }
    }

    @Test func callbackSeesStoppedAndMayCallStopAgain() {
        let recorder = Recorder()
        let latch = StopLatch { reason in
            recorder.reasons.withLock { $0.append(reason) }
            guard let latch = recorder.latch.withLock({ $0 }) else { return }
            recorder.stoppedInCallback.withLock { $0.append(latch.isStopped) }
            latch.stop(.button)
        }
        recorder.latch.withLock { $0 = latch }
        latch.stop(.escape)
        #expect(recorder.seen == [.escape])
        #expect(recorder.stoppedInCallback.withLock { $0 } == [true])
        recorder.latch.withLock { $0 = nil }
    }
}
