import Foundation
import Synchronization

/// Whether moving the mouse stops a task. It does, except while the user is
/// asked for Allow, because they have to move it to answer and nothing is done
/// meanwhile. Safe to use from any thread. Times are system uptimes.
public final class MousePause: Sendable {
    static let rest: TimeInterval = 0.3

    private struct State {
        var isPaused = false
        var lastMove: TimeInterval?
    }
    private let state = Mutex(State())

    public init() {}

    /// Call for each movement. False while movement does not count.
    public func counts(dx: Double, dy: Double, isFromController: Bool, at time: TimeInterval) -> Bool {
        state.withLock { state in
            guard state.isPaused else { return true }
            if !isFromController, dx != 0 || dy != 0 { state.lastMove = time }
            return false
        }
    }

    func begin() { state.withLock { $0 = State(isPaused: true) } }
    func end() { state.withLock { $0 = State() } }

    /// Movement counts again from the moment this returns nil. Otherwise the
    /// mouse has not been still for long enough, and may be after that time.
    func endIfStill(at time: TimeInterval) -> TimeInterval? {
        state.withLock { state in
            if let last = state.lastMove, time - last < Self.rest { return last + Self.rest - time }
            state = State()
            return nil
        }
    }
}
