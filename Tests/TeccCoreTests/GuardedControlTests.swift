import CoreGraphics
import Synchronization
import Testing
@testable import TeccCore

private final class FakeControl: MacControl {
    let performed = Mutex<[MacAction]>([])
    let cancels = Mutex(0)
    func look(for action: MacAction?) async throws -> ScreenState { state }
    func perform(_ action: MacAction, in state: ScreenState) async -> ActionOutcome {
        performed.withLock { $0.append(action) }
        return .done
    }
    func cancelAll() async { cancels.withLock { $0 += 1 } }
}

private let state = ScreenState(stateID: "s", bundleID: "b", appName: "A", windowTitle: "W", controls: [])

struct GuardedControlTests {
    private let inner = FakeControl()
    private let latch: StopLatch
    private let takeover: Takeover
    private let seen = Seen()

    init() {
        latch = StopLatch { _ in }
        takeover = Takeover(latch: latch) { _ in }
    }

    private var ways: [CGPoint] { seen.points.withLock { $0 } }

    private func isRefused(_ outcome: ActionOutcome) -> Bool {
        if case .refused = outcome { true } else { false }
    }

    private func perform(
        _ action: MacAction, obstacle: GuardedControl.Obstacle? = nil, onWay: @escaping @Sendable () -> Void = {}
    ) async -> ActionOutcome {
        let control = GuardedControl(inner, latch: latch, takeover: takeover, obstacle: { obstacle }, makeWay: { [seen] point in
            seen.points.withLock { $0.append(point) }
            onWay()
        }, hasActed: { [seen] in seen.sent.withLock { $0 += 1 } })
        await control.makeWay(for: action)
        let outcome = await control.perform(action, in: state)
        await control.hasActed()
        return outcome
    }
    private final class Seen: Sendable { let points = Mutex<[CGPoint]>([]), sent = Mutex(0) }

    @Test func actionsArePassedOn() async {
        #expect(await perform(.type("a")) == .done)
        #expect(ways.isEmpty)
        #expect(await perform(.click(CGPoint(x: 1, y: 2))) == .done)
        #expect(ways == [CGPoint(x: 1, y: 2)])
        #expect(await perform(.scroll(at: CGPoint(x: 3, y: 4), direction: .down, amount: 1)) == .done)
        #expect(ways == [CGPoint(x: 1, y: 2), CGPoint(x: 3, y: 4)])
        #expect(inner.performed.withLock { $0.count } == 3)
        #expect(seen.sent.withLock { $0 } == 3)
    }

    @Test func aDragNeedsBothEndsFree() async {
        let (from, to) = (CGPoint(x: 1, y: 2), CGPoint(x: 3, y: 4))
        #expect(await perform(.drag(from: from, to: to)) == .done)
        #expect(ways == [from, to])
    }

    /// Whichever way the drag goes.
    @Test func aDragClearsOneAreaWithBothEnds() async {
        let areas = Mutex<[CGRect]>([])
        let control = GuardedControl(inner, latch: latch, takeover: takeover, obstacle: { nil }, clearing: { area in
            areas.withLock { $0.append(area) }
        }, hasActed: {})
        await control.makeWay(for: .drag(from: CGPoint(x: 30, y: 4), to: CGPoint(x: 10, y: 9)))
        await control.makeWay(for: .click(CGPoint(x: 1, y: 2)))
        await control.makeWay(for: .type("a"))
        #expect(areas.withLock { $0 } == [CGRect(x: 10, y: 4, width: 21, height: 6), CGRect(x: 1, y: 2, width: 1, height: 1)])
    }

    /// The gate notices when it is Tecc's turn again by then.
    @Test func aTakeoverWhileTheBarMovesCounts() async {
        let outcome = await perform(.click(.zero), onWay: { [takeover] in
            takeover.userActs(isFromController: false, at: 1)
        })
        #expect(isRefused(outcome))
        #expect(inner.performed.withLock { $0.isEmpty })
        // The bar made way, so it has to come back.
        #expect(seen.sent.withLock { $0 } == 1)
    }

    @Test func nothingHappensWhenTheUserCannotTakeOver() async {
        #expect(isRefused(await perform(.type("a"), obstacle: .notWatching)))
        #expect(latch.isStopped)
        #expect(inner.performed.withLock { $0.isEmpty })
    }

    @Test func nothingIsTypedIntoTecc() async {
        #expect(isRefused(await perform(.type("a"), obstacle: .hasKeyboard)))
        #expect(!latch.isStopped)
        #expect(inner.performed.withLock { $0.isEmpty })
    }

    @Test func aStopWhileTheBarMovesCounts() async {
        let outcome = await perform(.click(.zero), onWay: { [latch] in latch.stop(StopReason.escape) })
        #expect(isRefused(outcome))
        #expect(inner.performed.withLock { $0.isEmpty })
    }

    @Test func theEndOfTheTaskCounts() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await perform(.type("a"))
        }
        #expect(isRefused(await task.value))
        #expect(inner.performed.withLock { $0.isEmpty })
    }

    @Test func theRestIsPassedOn() async throws {
        let control = GuardedControl(inner, latch: latch, takeover: takeover, obstacle: { nil }, makeWay: { _ in }, hasActed: {})
        #expect(try await control.look(for: nil).stateID == "s")
        await control.cancelAll()
        #expect(inner.cancels.withLock { $0 } == 1)
    }
}
