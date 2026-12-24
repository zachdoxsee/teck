import CoreGraphics

/// Stands between the gate and the controller, for what has to be true at the
/// last moment before each action.
public struct GuardedControl: MacControl {
    public enum Obstacle: Sendable {
        /// Tecc cannot tell any more when the user takes over.
        case notWatching
        /// Typing would go to Tecc itself.
        case hasKeyboard
    }

    private let control: any MacControl
    private let latch: StopLatch
    private let takeover: Takeover
    private let obstacle: @Sendable () async -> Obstacle?
    /// The points where the action presses and lets go.
    private let clear: @Sendable ([CGPoint]) async -> Void
    private let comeBack: @Sendable () async -> Void

    /// `clearing` moves Tecc's own windows off an area, because a click there
    /// would land on them. It returns once they are gone from there.
    /// `hasActed` lets them come back, also if the action was not done.
    public init(
        _ control: any MacControl, latch: StopLatch, takeover: Takeover,
        obstacle: @escaping @Sendable () async -> Obstacle?, clearing: @escaping @Sendable (CGRect) async -> Void,
        hasActed: @escaping @Sendable () async -> Void
    ) {
        self.control = control
        self.latch = latch
        self.takeover = takeover
        self.obstacle = obstacle
        clear = { points in
            let areas = points.map { CGRect(origin: $0, size: CGSize(width: 1, height: 1)) }
            if let first = areas.first { await clearing(areas.dropFirst().reduce(first) { $0.union($1) }) }
        }
        comeBack = hasActed
    }

    /// The same for one point at a time.
    public init(
        _ control: any MacControl, latch: StopLatch, takeover: Takeover,
        obstacle: @escaping @Sendable () async -> Obstacle?, makeWay: @escaping @Sendable (CGPoint) async -> Void,
        hasActed: @escaping @Sendable () async -> Void
    ) {
        self.control = control
        self.latch = latch
        self.takeover = takeover
        self.obstacle = obstacle
        clear = { for point in $0 { await makeWay(point) } }
        comeBack = hasActed
    }

    public func look(for action: MacAction?) async throws -> ScreenState { try await control.look(for: action) }
    public func cancelAll() async { await control.cancelAll() }

    /// The bar's panel is larger than the bar, and would catch the click. For a
    /// drag both ends at once, or the bar could move from one to the other.
    public func makeWay(for action: MacAction) async {
        guard let start = action.start else { return }
        if case .drag(_, let end) = action { await clear([start, end]) } else { await clear([start]) }
    }

    public func hasActed() async { await comeBack() }

    public func perform(_ action: MacAction, in state: ScreenState) async -> ActionOutcome {
        let takeovers = takeover.count
        switch await obstacle() {
        case .notWatching:
            // There is no reason case for this; .button is the plain "stop now" one.
            latch.stop(.button)
            return .refused("Tecc cannot tell any more when the user takes over, so it stopped.")
        case .hasKeyboard:
            return .refused("Tecc's own window has the keyboard.")
        case nil: break
        }
        if latch.isStopped { return .refused("The user stopped Tecc.") }
        if takeover.count != takeovers || !takeover.isTeccsTurn { return .refused("The user took over.") }
        if Task.isCancelled { return .refused("The task has ended.") }
        return await control.perform(action, in: state)
    }
}
