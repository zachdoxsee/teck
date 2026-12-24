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
        latch.stop(.mouseMoved)
        latch.stop(.button)
        latch.stop(.mouseMoved)
        #expect(latch.isStopped)
        #expect(recorder.seen == [.mouseMoved])
    }

    @Test func onlyResumeByUserClearsIt() {
        let recorder = Recorder()
        let latch = recorder.makeLatch()
        latch.stop(.doubleEscape)
        latch.stop(.connectionLost)
        #expect(latch.isStopped)
        latch.resumeByUser()
        #expect(!latch.isStopped)
        latch.stop(.button)
        #expect(latch.isStopped)
        #expect(recorder.seen == [.doubleEscape, .button])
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
        latch.stop(.mouseMoved)
        latch.resumeByUser()
        latch.stop(.button)
        #expect(await all(one) == [.mouseMoved])
        #expect(await all(other) == [.mouseMoved])
    }

    @Test func aListenerLearnsAStopThatCameBeforeIt() async {
        let latch = Recorder().makeLatch()
        latch.stop(.doubleEscape)
        latch.stop(.button)
        #expect(await all(latch.nextStop()) == [.doubleEscape])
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
        latch.stop(.mouseMoved)
        #expect(recorder.seen == [.mouseMoved])
        #expect(recorder.stoppedInCallback.withLock { $0 } == [true])
        recorder.latch.withLock { $0 = nil }
    }

    // MARK: - Mouse

    @Test func eightPointsWithinTheWindowStops() {
        var detector = HumanInputDetector()
        #expect(detector.mouse(dx: 8, dy: 0, isFromController: false, at: 1) == .mouseMoved)
    }

    @Test func smallStepsAddUp() {
        var detector = HumanInputDetector()
        #expect(detector.mouse(dx: 3, dy: 0, isFromController: false, at: 1.00) == nil)
        #expect(detector.mouse(dx: 0, dy: -3, isFromController: false, at: 1.05) == nil)
        #expect(detector.mouse(dx: -2, dy: 0, isFromController: false, at: 1.10) == .mouseMoved)
    }

    @Test func distanceIsTheLengthOfEachStep() {
        var detector = HumanInputDetector()
        // A 3-4-5 step, then 3 more, is 8. Back and forth still counts.
        #expect(detector.mouse(dx: 3, dy: 4, isFromController: false, at: 1) == nil)
        #expect(detector.mouse(dx: -3, dy: 0, isFromController: false, at: 1.1) == .mouseMoved)
    }

    @Test func threePointsDoNotStop() {
        var detector = HumanInputDetector()
        for step in 0..<3 {
            #expect(detector.mouse(dx: 1, dy: 0, isFromController: false, at: 1 + Double(step) * 0.01) == nil)
        }
    }

    @Test func slowDriftDoesNotAddUp() {
        var detector = HumanInputDetector()
        for step in 0..<100 {
            #expect(detector.mouse(dx: 3, dy: 0, isFromController: false, at: Double(step) * 0.15) == nil)
        }
    }

    @Test func windowSlides() {
        var detector = HumanInputDetector()
        #expect(detector.mouse(dx: 6, dy: 0, isFromController: false, at: 1.00) == nil)
        #expect(detector.mouse(dx: 4, dy: 0, isFromController: false, at: 1.15) == .mouseMoved)
        var later = HumanInputDetector()
        #expect(later.mouse(dx: 4, dy: 0, isFromController: false, at: 1.00) == nil)
        #expect(later.mouse(dx: 4, dy: 0, isFromController: false, at: 1.25) == nil)
    }

    @Test func theControllersMovementNeverStops() {
        var detector = HumanInputDetector()
        #expect(detector.mouse(dx: 500, dy: 500, isFromController: true, at: 1) == nil)
        #expect(detector.mouse(dx: 500, dy: 0, isFromController: true, at: 1) == nil)
    }

    @Test func theControllersMovementNeitherCountsNorResets() {
        var detector = HumanInputDetector()
        #expect(detector.mouse(dx: 4, dy: 0, isFromController: false, at: 1.00) == nil)
        #expect(detector.mouse(dx: 100, dy: 0, isFromController: true, at: 1.05) == nil)
        // Its timestamp far away must not empty the window.
        #expect(detector.mouse(dx: 1, dy: 0, isFromController: true, at: 9) == nil)
        #expect(detector.mouse(dx: 4, dy: 0, isFromController: false, at: 1.10) == .mouseMoved)
    }

    @Test func equalTimestampsAddUp() {
        var detector = HumanInputDetector()
        #expect(detector.mouse(dx: 4, dy: 0, isFromController: false, at: 1) == nil)
        #expect(detector.mouse(dx: 4, dy: 0, isFromController: false, at: 1) == .mouseMoved)
    }

    @Test func timeGoingFarBackwardsDoesNotKeepOldMovement() {
        var detector = HumanInputDetector()
        #expect(detector.mouse(dx: 4, dy: 0, isFromController: false, at: 100) == nil)
        #expect(detector.mouse(dx: 4, dy: 0, isFromController: false, at: 1) == nil)
        #expect(detector.mouse(dx: 4, dy: 0, isFromController: false, at: 1.1) == .mouseMoved)
    }

    @Test(arguments: [Double.nan, .infinity, -.infinity])
    func nonFiniteDeltasAreIgnored(bad: Double) {
        var detector = HumanInputDetector()
        #expect(detector.mouse(dx: 4, dy: 0, isFromController: false, at: 1) == nil)
        #expect(detector.mouse(dx: bad, dy: 0, isFromController: false, at: 1.01) == nil)
        #expect(detector.mouse(dx: 0, dy: bad, isFromController: false, at: 1.02) == nil)
        #expect(detector.mouse(dx: 4, dy: 0, isFromController: false, at: 1.03) == .mouseMoved)
    }

    @Test func zeroDeltasDoNothing() {
        var detector = HumanInputDetector()
        for _ in 0..<100 {
            #expect(detector.mouse(dx: 0, dy: 0, isFromController: false, at: 1) == nil)
        }
    }

    // MARK: - Escape

    @Test(arguments: [0, 0.2, 0.5])
    func twoEscapesWithinHalfASecondStop(gap: Double) {
        var detector = HumanInputDetector()
        #expect(detector.escape(isFromController: false, at: 10) == nil)
        #expect(detector.escape(isFromController: false, at: 10 + gap) == .doubleEscape)
    }

    @Test func escapesNineHundredMillisecondsApartDoNotStop() {
        var detector = HumanInputDetector()
        #expect(detector.escape(isFromController: false, at: 10) == nil)
        #expect(detector.escape(isFromController: false, at: 10.9) == nil)
        // The late press starts a new pair.
        #expect(detector.escape(isFromController: false, at: 11.1) == .doubleEscape)
    }

    @Test func thirdEscapeStartsANewPair() {
        var detector = HumanInputDetector()
        #expect(detector.escape(isFromController: false, at: 10) == nil)
        #expect(detector.escape(isFromController: false, at: 10.1) == .doubleEscape)
        #expect(detector.escape(isFromController: false, at: 10.2) == nil)
        #expect(detector.escape(isFromController: false, at: 10.3) == .doubleEscape)
    }

    @Test func theControllersEscapeNeitherCountsNorBreaksAPair() {
        var detector = HumanInputDetector()
        #expect(detector.escape(isFromController: true, at: 10) == nil)
        #expect(detector.escape(isFromController: true, at: 10.1) == nil)
        #expect(detector.escape(isFromController: false, at: 10.2) == nil)
        #expect(detector.escape(isFromController: true, at: 10.3) == nil)
        #expect(detector.escape(isFromController: false, at: 10.4) == .doubleEscape)
    }

    @Test func escapeFarBackInTimeDoesNotPair() {
        var detector = HumanInputDetector()
        #expect(detector.escape(isFromController: false, at: 100) == nil)
        #expect(detector.escape(isFromController: false, at: 1) == nil)
    }
}
