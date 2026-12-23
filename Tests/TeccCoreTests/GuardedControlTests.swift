import CoreGraphics
import Synchronization
import Testing
@testable import TeccCore

private final class FakeControl: MacControl {
    let performed = Mutex<[MacAction]>([])
    let cancels = Mutex(0)
    func look() async throws -> ScreenState { state }
    func perform(_ action: MacAction, in state: ScreenState) async -> ActionOutcome {
        performed.withLock { $0.append(action) }
        return .done
    }
    func cancelAll() async { cancels.withLock { $0 += 1 } }
}

private let state = ScreenState(stateID: "s", bundleID: "b", appName: "A", windowTitle: "W", controls: [])

struct GuardedControlTests {
    private let inner = FakeControl()
    private let latch = StopLatch { _ in }
    private let seen = Seen()

    private var ways: [CGPoint] { seen.points.withLock { $0 } }

    private func isRefused(_ outcome: ActionOutcome) -> Bool {
        if case .refused = outcome { true } else { false }
    }

    private func perform(
        _ action: MacAction, obstacle: GuardedControl.Obstacle? = nil, onWay: @escaping @Sendable () -> Void = {}
    ) async -> ActionOutcome {
        let control = GuardedControl(inner, latch: latch, obstacle: { obstacle }, makeWay: { [seen] point in
            seen.points.withLock { $0.append(point) }
            onWay()
        })
        return await control.perform(action, in: state)
    }
    private final class Seen: Sendable { let points = Mutex<[CGPoint]>([]) }

    @Test func actionsArePassedOn() async {
        #expect(await perform(.type("a")) == .done)
        #expect(ways.isEmpty)
        #expect(await perform(.click(CGPoint(x: 1, y: 2))) == .done)
        #expect(ways == [CGPoint(x: 1, y: 2)])
        #expect(await perform(.scroll(at: CGPoint(x: 3, y: 4), direction: .down, amount: 1)) == .done)
        #expect(ways == [CGPoint(x: 1, y: 2), CGPoint(x: 3, y: 4)])
        #expect(inner.performed.withLock { $0.count } == 3)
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
        let outcome = await perform(.click(.zero), onWay: { [latch] in latch.stop(StopReason.mouseMoved) })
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
        let control = GuardedControl(inner, latch: latch, obstacle: { nil }, makeWay: { _ in })
        #expect(try await control.look().stateID == "s")
        await control.cancelAll()
        #expect(inner.cancels.withLock { $0 } == 1)
    }
}
