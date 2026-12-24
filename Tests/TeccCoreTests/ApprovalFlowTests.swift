import Foundation
import Synchronization
import Testing
@testable import TeccCore

struct MousePauseTests {
    @Test func movementCountsUnlessTheUserIsAsked() {
        let mouse = MousePause()
        #expect(mouse.counts(dx: 9, dy: 0, isFromController: false, at: 1))
        mouse.begin()
        #expect(!mouse.counts(dx: 9, dy: 0, isFromController: false, at: 2))
        mouse.end()
        #expect(mouse.counts(dx: 9, dy: 0, isFromController: false, at: 2.1))
    }

    @Test func itEndsOnlyWhenTheMouseIsStill() {
        let mouse = MousePause()
        mouse.begin()
        _ = mouse.counts(dx: 1, dy: 0, isFromController: false, at: 10)
        let wait = mouse.endIfStill(at: 10.1)
        #expect(wait.map { abs($0 - 0.2) < 0.001 } == true)
        #expect(!mouse.counts(dx: 1, dy: 0, isFromController: false, at: 10.2))
        #expect(mouse.endIfStill(at: 10.45) != nil)
        #expect(mouse.endIfStill(at: 10.51) == nil)
        #expect(mouse.counts(dx: 1, dy: 0, isFromController: false, at: 10.52))
    }

    @Test func movesOfTheControllerAndOfNoDistanceAreNotTheUsers() {
        let mouse = MousePause()
        mouse.begin()
        _ = mouse.counts(dx: 50, dy: 0, isFromController: true, at: 10)
        _ = mouse.counts(dx: 0, dy: 0, isFromController: false, at: 10)
        #expect(mouse.endIfStill(at: 10.01) == nil)
    }

    @Test func aMoveBeforeTheQuestionDoesNotMatter() {
        let mouse = MousePause()
        mouse.begin()
        _ = mouse.counts(dx: 1, dy: 0, isFromController: false, at: 10)
        mouse.end()
        mouse.begin()
        #expect(mouse.endIfStill(at: 10.01) == nil)
    }
}

struct ApprovalClickTests {
    @Test func earlyClicksDoNotCount() {
        #expect(!ApprovalClick.isInTime(pressed: 9.9, shown: 10))
        #expect(!ApprovalClick.isInTime(pressed: 10.49, shown: 10))
        #expect(ApprovalClick.isInTime(pressed: 10.5, shown: 10))
    }

    @Test func onlyHardwareCanAllow() {
        #expect(ApprovalClick.allows(pressed: 11, shown: 10, sourcePIDs: [0, 0]))
        #expect(!ApprovalClick.allows(pressed: 11, shown: 10, sourcePIDs: [0, 512]))
        #expect(!ApprovalClick.allows(pressed: 11, shown: 10, sourcePIDs: [512, 0]))
        #expect(!ApprovalClick.allows(pressed: 11, shown: 10, sourcePIDs: []))
        #expect(!ApprovalClick.allows(pressed: 10.2, shown: 10, sourcePIDs: [0, 0]))
    }

    @Test func aClickThatDoesNotCountIsExplained() {
        let early = "That click came too early, so it did not count. Click again."
        let notByHand = "That click did not come from a mouse or trackpad, so it did not count."
        #expect(ApprovalClick.hint(pressed: 10.2, shown: 10, sourcePIDs: [0, 0]) == early)
        #expect(ApprovalClick.hint(pressed: 11, shown: 10, sourcePIDs: [0, 512]) == notByHand)
        #expect(ApprovalClick.hint(pressed: 11, shown: 10, sourcePIDs: []) == notByHand)
        // Clicking again would not help here.
        #expect(ApprovalClick.hint(pressed: 10.2, shown: 10, sourcePIDs: [512, 512]) == notByHand)
        #expect(ApprovalClick.hint(pressed: 11, shown: 10, sourcePIDs: [0, 0]) == nil)
        // For Cancel it does not matter who clicked.
        #expect(ApprovalClick.hint(pressed: 10.2, shown: 10, sourcePIDs: nil) == early)
        #expect(ApprovalClick.hint(pressed: 11, shown: 10, sourcePIDs: nil) == nil)
    }
}

@MainActor
private final class FakeCard: ApprovalCard {
    var canShow = true
    var shown: [String] = []
    var isOpen = false
    var answer: (Bool) -> Void = { _ in }

    func show(_ summary: String, answer: @escaping @MainActor (Bool) -> Void) -> Bool {
        guard canShow else { return false }
        shown.append(summary)
        isOpen = true
        self.answer = answer
        return true
    }
    func close() { isOpen = false }
}

@MainActor
struct ApprovalFlowTests {
    /// Time passes only when the flow sleeps.
    private final class Time: Sendable {
        let now = Mutex(100.0)
        let onSleep = Mutex<(@Sendable (Double) -> Void)?>(nil)
        func sleep(_ seconds: Double) async throws {
            try Task.checkCancellation()
            let now = now.withLock { $0 += seconds; return $0 }
            onSleep.withLock { $0 }?(now)
            await Task.yield()
        }
    }

    private let card = FakeCard()
    private let latch = StopLatch { _ in }
    private let mouse = MousePause()
    private let time = Time()
    private let flow: ApprovalFlow

    init() {
        flow = ApprovalFlow(
            card: card, latch: latch, mouse: mouse, now: { [time] in time.now.withLock { $0 } },
            sleep: { [time] in try await time.sleep($0) }
        )
    }

    private var mouseCounts: Bool { mouse.counts(dx: 9, dy: 0, isFromController: false, at: 1) }

    private func ask() async -> Task<Bool, Never> {
        let asked = Task { await flow.approve("Press “Send”") }
        for _ in 0..<1000 where !card.isOpen { await Task.yield() }
        return asked
    }

    @Test func allowIsTheOnlyYes() async {
        for answer in [true, false] {
            let asked = await ask()
            #expect(card.isOpen)
            #expect(!mouseCounts)
            card.answer(answer)
            card.answer(!answer)
            #expect(await asked.value == answer)
            #expect(!card.isOpen)
            #expect(mouseCounts)
        }
        #expect(card.shown == ["Press “Send”", "Press “Send”"])
    }

    @Test func itWaitsUntilTheMouseIsStill() async {
        let asked = await ask()
        #expect(!mouse.counts(dx: 3, dy: 0, isFromController: false, at: 99.9))
        // Moves once more while the flow waits.
        time.onSleep.withLock { $0 = { [mouse] now in
            if now < 100.25 { _ = mouse.counts(dx: 3, dy: 0, isFromController: false, at: now) }
        } }
        card.answer(true)
        #expect(await asked.value)
        #expect(time.now.withLock { $0 } >= 100.5)
        #expect(mouseCounts)
    }

    @Test func aMouseThatNeverRestsIsANo() async {
        let asked = await ask()
        _ = mouse.counts(dx: 3, dy: 0, isFromController: false, at: 100)
        time.onSleep.withLock { $0 = { [mouse] in _ = mouse.counts(dx: 3, dy: 0, isFromController: false, at: $0) } }
        card.answer(true)
        #expect(await asked.value == false)
        let end = time.now.withLock { $0 }
        #expect(end >= 105 && end < 105.4)
        #expect(mouseCounts)
    }

    @Test func aStopIsANo() async {
        let asked = await ask()
        latch.stop(.doubleEscape)
        #expect(await asked.value == false)
        #expect(!card.isOpen)
        #expect(mouseCounts)
    }

    @Test func aStopThatWasResumedIsStillANo() async {
        let asked = await ask()
        card.answer(true)
        latch.stop(.button)
        latch.resumeByUser()
        #expect(await asked.value == false)
    }

    @Test func aStopWhileTheMouseComesToRestIsANo() async {
        let asked = await ask()
        _ = mouse.counts(dx: 3, dy: 0, isFromController: false, at: 100)
        time.onSleep.withLock { $0 = { [latch] _ in latch.stop(.button) } }
        card.answer(true)
        #expect(await asked.value == false)
        #expect(mouseCounts)
    }

    @Test func theEndOfTheTaskIsANo() async {
        let asked = await ask()
        asked.cancel()
        #expect(await asked.value == false)
        #expect(!card.isOpen)
        #expect(mouseCounts)
    }

    @Test func aCardThatCannotBeShownIsANo() async {
        card.canShow = false
        #expect(await flow.approve("x") == false)
        #expect(mouseCounts)
    }

    @Test func nothingIsAskedAfterAStop() async {
        latch.stop(.button)
        #expect(await flow.approve("x") == false)
        #expect(card.shown.isEmpty)
        #expect(mouseCounts)
    }

    @Test func aSecondQuestionMeanwhileIsANoAndLeavesTheFirst() async {
        let asked = await ask()
        #expect(await flow.approve("other") == false)
        #expect(card.isOpen)
        #expect(!mouseCounts)
        card.answer(true)
        #expect(await asked.value)
    }
}
