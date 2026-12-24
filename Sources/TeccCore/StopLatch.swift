import Foundation
import Synchronization

public enum StopReason: Sendable, Equatable {
    case mouseMoved, escape, button, connectionLost, controllerEnded
    /// The user took over and never said that Tecc may go on.
    case pausedTooLong
}

/// The single stopped/running state. Safe to use from any thread.
public final class StopLatch: Sendable {
    private struct State {
        /// Nil while running.
        var reason: StopReason?
        var stops = 0
        var listeners: [UUID: AsyncStream<StopReason>.Continuation] = [:]
    }

    private let state = Mutex(State())
    private let onStop: @Sendable (StopReason) -> Void

    /// `onStop` runs on the thread that called `stop(_:)`, which for human
    /// input is the event tap's thread. It must be quick and must never wait
    /// for the main thread, because stopping the monitor blocks the main actor
    /// until that thread ends. `Task { @MainActor in ... }` is the safe way.
    public init(onStop: @escaping @Sendable (StopReason) -> Void) {
        self.onStop = onStop
    }

    public var isStopped: Bool { state.withLock { $0.reason != nil } }

    /// How often running changed to stopped. Shows a stop that was already
    /// followed by `resumeByUser()`.
    var stopCount: Int { state.withLock { $0.stops } }

    /// Only the call that changes running to stopped runs `onStop`.
    public func stop(_ reason: StopReason) {
        let listeners = state.withLock { state -> [AsyncStream<StopReason>.Continuation]? in
            if state.reason != nil { return nil }
            state.reason = reason
            state.stops += 1
            defer { state.listeners = [:] }
            return Array(state.listeners.values)
        }
        guard let listeners else { return }
        // Outside the lock, so that onStop may use the latch.
        onStop(reason)
        for listener in listeners {
            listener.yield(reason)
            listener.finish()
        }
    }

    /// The reason of the next stop, or of the present one if already stopped.
    /// Listening begins with this call, and `resumeByUser()` does not take back
    /// a stop that came after it.
    func nextStop() -> AsyncStream<StopReason> {
        let (stream, listener) = AsyncStream.makeStream(of: StopReason.self)
        let id = UUID()
        listener.onTermination = { [weak self] _ in self?.state.withLock { $0.listeners[id] = nil } }
        let reason = state.withLock { state in
            if state.reason == nil { state.listeners[id] = listener }
            return state.reason
        }
        if let reason {
            listener.yield(reason)
            listener.finish()
        }
        return stream
    }

    /// Waits, but not beyond a stop. True if there was one, now or before.
    /// Also ends early when the caller's task is cancelled.
    public func waitForStop(upTo time: Duration) async -> Bool {
        await waitForStop { try await Task.sleep(for: time) }
    }

    func waitForStop(orEndOf sleep: @escaping @Sendable () async throws -> Void) async -> Bool {
        let stops = nextStop()
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask { await stops.contains { _ in true } }
            group.addTask {
                try? await sleep()
                return false
            }
            defer { group.cancelAll() }
            return await group.next() == true || isStopped
        }
    }

    var listenerCount: Int { state.withLock { $0.listeners.count } }

    public func resumeByUser() {
        state.withLock { $0.reason = nil }
    }
}

/// Decides when the person at the Mac has asked Tecc to stop.
///
/// Only what the controller posted itself is ignored, see `ControllerGroup`.
/// Times are in seconds from any steady clock.
public struct HumanInputDetector {
    private static let mouseWindow: TimeInterval = 0.2
    private static let mouseDistance = 8.0
    private static let escapeGap: TimeInterval = 0.5

    private var moves: [(time: TimeInterval, distance: Double)] = []
    private var lastEscape: TimeInterval?

    public init() {}

    public mutating func mouse(dx: Double, dy: Double, isFromController: Bool, at time: TimeInterval) -> StopReason? {
        guard !isFromController else { return nil }
        let distance = hypot(dx, dy)
        guard distance.isFinite else { return nil }
        // abs: if the clock jumps back, movement from "the future" is dropped too.
        moves.removeAll { abs(time - $0.time) > Self.mouseWindow }
        moves.append((time, distance))
        return moves.reduce(0) { $0 + $1.distance } >= Self.mouseDistance ? .mouseMoved : nil
    }

    /// Call once for each press of Escape, not for key repeats.
    public mutating func escape(isFromController: Bool, at time: TimeInterval) -> StopReason? {
        guard !isFromController else { return nil }
        if let last = lastEscape, abs(time - last) <= Self.escapeGap {
            lastEscape = nil
            return .escape
        }
        lastEscape = time
        return nil
    }
}
