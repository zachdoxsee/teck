import Foundation
import Synchronization
import Testing
@testable import TeccCore

final class GivingWayTests {
    private var turns = GivingWay()

    private func move(_ distance: Double = 9, at time: TimeInterval) -> GivingWay.Change? {
        turns.mouse(dx: distance, dy: 0, isFromController: false, at: time)
    }
    private func act(at time: TimeInterval) -> GivingWay.Change? {
        turns.acts(isFromController: false, at: time)
    }
    private func mouse(dx: Double, dy: Double, isFromController: Bool, at time: TimeInterval) -> GivingWay.Change? {
        turns.mouse(dx: dx, dy: dy, isFromController: isFromController, at: time)
    }
    private func acts(isFromController: Bool, at time: TimeInterval) -> GivingWay.Change? {
        turns.acts(isFromController: isFromController, at: time)
    }
    private func escape(isFromController: Bool) -> GivingWay.Change? { turns.escape(isFromController: isFromController) }
    private func passTime(to time: TimeInterval) -> GivingWay.Change? { turns.passTime(to: time) }
    private func goOn() -> GivingWay.Change? { turns.goOn() }
    private func asks() -> Bool { turns.asks() }
    private func stopsAskingIfStill(at time: TimeInterval) -> TimeInterval? { turns.stopsAskingIfStill(at: time) }

    @Test func afterAMovementTeccGoesOnByItself() {
        #expect(move(at: 10) == .gaveWay)
        #expect(turns.phase == .givingWay(until: 11))
        #expect(passTime(to: 10.9) == nil)
        #expect(passTime(to: 11) == .goesOn)
        #expect(turns.phase == .working && turns.takeovers == 1)
    }

    @Test func aSecondMovementOnlyMakesItWaitLonger() {
        #expect(move(at: 10) == .gaveWay)
        #expect(move(1, at: 10.8) == nil)
        #expect(passTime(to: 11) == nil)
        #expect(passTime(to: 11.8) == .goesOn)
        #expect(turns.takeovers == 1)
    }

    @Test func aTouchOfTheMouseIsNoMovement() {
        #expect(move(3, at: 1) == nil)
        #expect(move(4, at: 1.1) == nil)
        #expect(move(3, at: 1.25) == nil)
        // Back and forth adds up.
        #expect(move(-4, at: 1.26) == .gaveWay)
    }

    @Test func whatTeccDoesAndImpossibleMovesDoNotCount() {
        #expect(mouse(dx: 90, dy: 0, isFromController: true, at: 1) == nil)
        #expect(mouse(dx: .infinity, dy: 0, isFromController: false, at: 1) == nil)
        #expect(acts(isFromController: true, at: 1) == nil)
        #expect(escape(isFromController: true) == nil)
        #expect(turns.phase == .working && turns.takeovers == 0)
    }

    @Test func afterAClickOnlyTheUserMakesItGoOn() {
        #expect(act(at: 10) == .paused)
        #expect(move(at: 11) == nil)
        #expect(act(at: 12) == nil)
        #expect(passTime(to: 500) == nil)
        #expect(turns.phase == .paused(until: 610))
        #expect(goOn() == .goesOn)
        #expect(turns.phase == .working && turns.takeovers == 1)
        #expect(goOn() == nil)
    }

    @Test func aClickWhileGivingWayIsAPause() {
        #expect(move(at: 10) == .gaveWay)
        #expect(act(at: 10.5) == .paused)
        #expect(passTime(to: 12) == nil)
    }

    @Test func aLongPauseEndsTheRequest() {
        #expect(act(at: 10) == .paused)
        #expect(passTime(to: 610) == .ended(.pausedTooLong))
        #expect(turns.phase == .ended)
        #expect(goOn() == nil)
    }

    @Test(arguments: 0..<5) func escapeAlwaysEndsIt(state: Int) {
        switch state {
        case 1: _ = move(at: 1)
        case 2: _ = act(at: 1)
        case 3: _ = asks()
        case 4: _ = (asks(), turns.isAnswered())
        default: break
        }
        #expect(escape(isFromController: false) == .ended(.escape))
        #expect(escape(isFromController: false) == nil)
        #expect(move(at: 3) == nil)
        #expect(act(at: 3) == nil)
        #expect(passTime(to: 1000) == nil)
    }

    @Test func whileTheUserIsAskedTheMouseIsTheirs() {
        #expect(asks())
        #expect(move(at: 1) == nil)
        #expect(act(at: 1) == nil)
        #expect(turns.phase == .working && turns.takeovers == 0)
        turns.stopsAsking()
        #expect(move(at: 1.1) == .gaveWay)
    }

    @Test func aClickAfterTheAnswerIsATakeover() {
        #expect(asks())
        turns.isAnswered()
        // The movement of the click on Allow itself is not.
        #expect(move(at: 1) == nil)
        #expect(act(at: 1.1) == .paused)
        #expect(turns.takeovers == 1)
    }

    @Test func itStopsAskingOnlyWhenTheMouseIsStill() {
        #expect(asks())
        #expect(move(1, at: 10) == nil)
        #expect(stopsAskingIfStill(at: 10.1).map { abs($0 - 0.2) < 0.001 } == true)
        #expect(move(1, at: 10.2) == nil)
        #expect(stopsAskingIfStill(at: 10.45) != nil)
        #expect(stopsAskingIfStill(at: 10.51) == nil)
        #expect(move(at: 10.52) == .gaveWay)
    }

    @Test func nothingIsAskedWhileTheUserHasTheMac() {
        _ = move(at: 1)
        #expect(!asks())
        _ = passTime(to: 2)
        #expect(asks())
        #expect(!asks())
    }
}

struct TakeoverTests {
    private final class Changes: Sendable {
        let all = Mutex<[GivingWay.Change]>([])
        var seen: [GivingWay.Change] { all.withLock { $0 } }
    }
    private let clock = ManualTime()
    private let changes = Changes()
    private let latch = StopLatch { _ in }
    private let takeover: Takeover

    init() {
        takeover = Takeover(
            latch: latch, now: { [clock] in clock.now }, sleep: { [clock] in try await clock.sleep($0) },
            onChange: { [changes] change in changes.all.withLock { $0.append(change) } })
    }

    private func move() { takeover.mouse(dx: 9, dy: 0, isFromController: false, at: clock.now) }

    @Test func withoutATakeoverNothingWaits() async {
        #expect(takeover.isTeccsTurn)
        #expect(await takeover.waitForTurn())
    }

    @Test func whoWaitsGoesOnAfterACalmSecond() async {
        move()
        #expect(!takeover.isTeccsTurn)
        let turn = Task { await takeover.waitForTurn() }
        await clock.sleepers(1)
        clock.pass(0.6)
        move()
        clock.pass(0.6)
        await clock.sleepers(1)
        #expect(!takeover.isTeccsTurn)
        clock.pass(0.5)
        #expect(await turn.value)
        #expect(changes.seen == [.gaveWay, .goesOn])
        #expect(takeover.count == 1)
    }

    @Test func aPauseWaitsForContinue() async {
        takeover.userActs(isFromController: false, at: clock.now)
        let turn = Task { await takeover.waitForTurn() }
        for _ in 0..<3 {
            await clock.sleepers(1)
            clock.pass(1)
        }
        #expect(!takeover.isTeccsTurn)
        takeover.goOn()
        #expect(await turn.value)
        #expect(changes.seen == [.paused, .goesOn])
    }

    @Test(arguments: [true, false]) func anEndMeansThatThereIsNoTurn(byEscape: Bool) async {
        takeover.userActs(isFromController: false, at: clock.now)
        let turn = Task { await takeover.waitForTurn() }
        await clock.sleepers(1)
        if byEscape { takeover.escape(isFromController: false) } else { latch.stop(.button) }
        #expect(await turn.value == false)
        #expect(latch.isStopped)
        // What the user does after the end is their own business.
        move()
        takeover.goOn()
        #expect(changes.seen == (byEscape ? [.paused, .ended(.escape)] : [.paused]))
    }

    @Test func theEndOfTheTaskEndsTheWait() async {
        move()
        let turn = Task { await takeover.waitForTurn() }
        turn.cancel()
        #expect(await turn.value == false)
    }

    @Test func aNewRequestStartsAfresh() async {
        takeover.userActs(isFromController: false, at: clock.now)
        await clock.sleepers(1)
        takeover.reset()
        #expect(takeover.isTeccsTurn && takeover.count == 0)
        // The timer of the request before does nothing to this one.
        move()
        await clock.sleepers(2)
        clock.pass(1)
        #expect(await takeover.waitForTurn())
        #expect(changes.seen == [.paused, .gaveWay, .goesOn])
    }
}

/// Time that passes only when a test says so.
final class ManualTime: Sendable {
    private struct State {
        var now = 100.0
        var sleepers: [UUID: (until: Double, wake: CheckedContinuation<Void, any Error>)] = [:]
        var cancelled: Set<UUID> = []
    }
    private let state = Mutex(State())
    var now: Double { state.withLock { $0.now } }

    func sleep(_ seconds: Double) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { wake in
                let isOver = state.withLock { state in
                    if state.cancelled.remove(id) != nil { return true }
                    state.sleepers[id] = (state.now + seconds, wake)
                    return false
                }
                if isOver { wake.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let sleeper = state.withLock { state in
                let sleeper = state.sleepers.removeValue(forKey: id)
                if sleeper == nil { state.cancelled.insert(id) }
                return sleeper
            }
            sleeper?.wake.resume(throwing: CancellationError())
        }
    }

    func pass(_ seconds: Double) {
        let awake = state.withLock { state in
            state.now += seconds
            let awake = state.sleepers.filter { $0.value.until <= state.now + 0.0001 }
            for id in awake.keys { state.sleepers[id] = nil }
            return awake.values.map(\.wake)
        }
        for wake in awake { wake.resume() }
    }

    /// Returns once this many wait, or after a while in vain.
    func sleepers(_ count: Int) async {
        for _ in 0..<2000 where state.withLock({ $0.sleepers.count }) < count {
            try? await Task.sleep(for: .milliseconds(1))
        }
    }
}
