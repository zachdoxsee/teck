import Foundation
import Synchronization
import Testing
@testable import TeccCore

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
    private let latch: StopLatch
    private let takeover: Takeover
    private let time = Time()
    private let flow: ApprovalFlow

    init() {
        latch = StopLatch { _ in }
        takeover = Takeover(latch: latch) { _ in }
        flow = ApprovalFlow(
            card: card, latch: latch, takeover: takeover, now: { [time] in time.now.withLock { $0 } },
            sleep: { [time] in try await time.sleep($0) }
        )
    }

    /// Whether moving the mouse takes the Mac from Tecc. Undone afterwards.
    private var mouseCounts: Bool {
        // Nothing counts while stopped, so that would hide the answer.
        latch.resumeByUser()
        let before = takeover.count
        takeover.mouse(dx: 50, dy: 0, isFromController: false, at: 1)
        guard takeover.count > before else { return false }
        takeover.userActs(isFromController: false, at: 1)
        takeover.goOn()
        return true
    }

    private func ask() async -> Task<Bool, Never> {
        let asked = Task { await flow.approve("Press “Send”") }
        for _ in 0..<5000 where !card.isOpen { try? await Task.sleep(for: .milliseconds(1)) }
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
        takeover.mouse(dx: 3, dy: 0, isFromController: false, at: 99.9)
        #expect(takeover.count == 0)
        // Moves once more while the flow waits.
        time.onSleep.withLock { $0 = { [takeover] now in
            if now < 100.25 { takeover.mouse(dx: 3, dy: 0, isFromController: false, at: now) }
        } }
        card.answer(true)
        #expect(await asked.value)
        #expect(time.now.withLock { $0 } >= 100.5)
        #expect(mouseCounts)
    }

    /// The user said yes, so it is not a no because the mouse moves on.
    @Test func anAllowWaitsForTheMouseHoweverLongItMoves() async {
        let asked = await ask()
        takeover.mouse(dx: 3, dy: 0, isFromController: false, at: 100)
        time.onSleep.withLock { $0 = { [takeover] now in
            if now < 130 { takeover.mouse(dx: 3, dy: 0, isFromController: false, at: now) }
        } }
        card.answer(true)
        #expect(await asked.value)
        #expect(time.now.withLock { $0 } >= 130)
        #expect(mouseCounts)
    }

    @Test func noAnswerIsNotANo() async {
        card.canShow = false
        #expect(await flow.ask("x") == .missing)
        card.canShow = true
        let asked = Task { await flow.ask("x") }
        for _ in 0..<5000 where !card.isOpen { try? await Task.sleep(for: .milliseconds(1)) }
        card.answer(false)
        #expect(await asked.value == .denied)
        latch.stop(.button)
        #expect(await flow.ask("x") == .missing)
    }

    @Test func aStopIsANo() async {
        let asked = await ask()
        latch.stop(.escape)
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
        takeover.mouse(dx: 3, dy: 0, isFromController: false, at: 100)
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
