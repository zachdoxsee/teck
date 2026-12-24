import Foundation
import Synchronization

/// Keeps `GivingWay` for the threads that need it, and lets time pass for it.
/// Safe to use from any thread.
public final class Takeover: Sendable {
    private struct State {
        var turns = GivingWay()
        /// Tells an old timer that it is out of date.
        var request = 0
        var hasTimer = false
        /// How long the user had the Mac, and since when they have it now.
        var taken: TimeInterval = 0
        var takenSince: TimeInterval?
        var listeners: [UUID: AsyncStream<Void>.Continuation] = [:]
    }

    private let state = Mutex(State())
    private let latch: StopLatch
    private let now: @Sendable () -> TimeInterval
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private let onChange: @Sendable (GivingWay.Change) -> Void

    /// `onChange` runs on the thread where it happened, for human input the
    /// event tap's. It must be quick, like `onStop` of the latch. The latch
    /// itself is stopped when the user ends the request.
    public convenience init(latch: StopLatch, onChange: @escaping @Sendable (GivingWay.Change) -> Void) {
        self.init(
            latch: latch, now: { ProcessInfo.processInfo.systemUptime },
            sleep: { try await Task.sleep(for: .seconds($0)) }, onChange: onChange)
    }

    init(
        latch: StopLatch, now: @escaping @Sendable () -> TimeInterval,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void,
        onChange: @escaping @Sendable (GivingWay.Change) -> Void
    ) {
        self.latch = latch
        self.now = now
        self.sleep = sleep
        self.onChange = onChange
    }

    /// How often the user took the Mac in this request.
    public var count: Int { state.withLock { $0.turns.takeovers } }
    /// Whether Tecc may act now.
    public var isTeccsTurn: Bool { !latch.isStopped && state.withLock { $0.turns.phase == .working } }

    /// Whether Tecc is waiting for the user to press Continue. Nil when it is
    /// not waiting for the user at all.
    public var isPaused: Bool? {
        state.withLock { state in
            switch state.turns.phase {
            case .working, .ended: nil
            case .givingWay: false
            case .paused: true
            }
        }
    }

    /// How long the user had the Mac in this request, up to now.
    var timeTaken: Duration {
        let now = now()
        return state.withLock { .seconds($0.taken + ($0.takenSince.map { max(now - $0, 0) } ?? 0)) }
    }

    /// Call when a request starts and when it has ended.
    public func reset() {
        let listeners = state.withLock { state in
            defer { state = State(request: state.request + 1) }
            return Array(state.listeners.values)
        }
        for listener in listeners { listener.finish() }
    }

    public func mouse(dx: Double, dy: Double, isFromController: Bool, at time: TimeInterval) {
        change { $0.mouse(dx: dx, dy: dy, isFromController: isFromController, at: time) }
    }

    /// A click, scrolling or a key, but not on Tecc's own bar.
    public func userActs(isFromController: Bool, at time: TimeInterval) {
        change { $0.acts(isFromController: isFromController, at: time) }
    }

    public func escape(isFromController: Bool) { change { $0.escape(isFromController: isFromController) } }

    /// The user pressed Continue.
    public func goOn() { change { $0.goOn() } }

    /// Waits while the user has the Mac. False when the request has ended.
    public func waitForTurn() async -> Bool {
        while !latch.isStopped, !Task.isCancelled {
            guard let changes = nextChange() else { return true }
            if await latch.waitForStop(orEndOf: { for await _ in changes { return } }) { return false }
        }
        return false
    }

    /// Nil when it is Tecc's turn.
    private func nextChange() -> AsyncStream<Void>? {
        let (stream, listener) = AsyncStream.makeStream(of: Void.self)
        let id = UUID()
        listener.onTermination = { [weak self] _ in self?.state.withLock { $0.listeners[id] = nil } }
        let isWaiting = state.withLock { state in
            guard state.turns.phase != .working else { return false }
            state.listeners[id] = listener
            return true
        }
        return isWaiting ? stream : nil
    }

    // MARK: Asking the user

    func asks() -> Bool { !latch.isStopped && state.withLock { $0.turns.asks() } }
    func isAnswered() { state.withLock { $0.turns.isAnswered() } }
    func stopsAsking() { state.withLock { $0.turns.stopsAsking() } }
    func stopsAskingIfStill(at time: TimeInterval) -> TimeInterval? {
        state.withLock { $0.turns.stopsAskingIfStill(at: time) }
    }

    // MARK: Changes

    private func change(_ body: (inout GivingWay) -> GivingWay.Change?) {
        // After a stop the user has the Mac anyway, and the bar says so.
        guard !latch.isStopped else { return }
        let time = now()
        let (change, listeners, timer) = state.withLock { state in
            let change = body(&state.turns)
            if state.turns.phase == .working {
                if let since = state.takenSince { state.taken += max(time - since, 0) }
                state.takenSince = nil
            } else if state.takenSince == nil {
                state.takenSince = time
            }
            let listeners = change == nil ? [] : Array(state.listeners.values)
            if change != nil { state.listeners = [:] }
            var timer: Int?
            if state.turns.due != nil, !state.hasTimer {
                state.hasTimer = true
                timer = state.request
            }
            return (change, listeners, timer)
        }
        if let timer { letTimePass(in: timer) }
        guard let change else { return }
        if case .ended(let reason) = change { latch.stop(reason) }
        // Outside the lock, so that it may ask for the state.
        onChange(change)
        for listener in listeners {
            listener.yield()
            listener.finish()
        }
    }

    private func letTimePass(in request: Int) {
        Task { [weak self, sleep, now] in
            while let due = self?.due(in: request) {
                let wait = due - now()
                // Cut into parts, since a pause can turn into something shorter.
                if wait > 0 { try? await sleep(min(wait, GivingWay.calm)) }
                self?.change { $0.passTime(to: now()) }
            }
        }
    }

    /// Nil when the timer is no longer needed.
    private func due(in request: Int) -> TimeInterval? {
        let isStopped = latch.isStopped
        return state.withLock { state in
            guard state.request == request else { return nil }
            if !isStopped, let due = state.turns.due { return due }
            state.hasTimer = false
            return nil
        }
    }
}
