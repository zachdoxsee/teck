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
    private let makeWay: @Sendable (CGPoint) async -> Void
    private let hasActed: @Sendable () async -> Void

    /// `makeWay` moves Tecc's own windows off a point, because a click there
    /// would land on them. It returns once they are gone from there.
    /// `hasActed` lets them come back, also if the action was not done.
    public init(
        _ control: any MacControl, latch: StopLatch, takeover: Takeover,
        obstacle: @escaping @Sendable () async -> Obstacle?, makeWay: @escaping @Sendable (CGPoint) async -> Void,
        hasActed: @escaping @Sendable () async -> Void
    ) {
        self.control = control
        self.latch = latch
        self.takeover = takeover
        self.obstacle = obstacle
        self.makeWay = makeWay
        self.hasActed = hasActed
    }

    public func look(for action: MacAction?) async throws -> ScreenState { try await control.look(for: action) }
    public func cancelAll() async { await control.cancelAll() }

    public func perform(_ action: MacAction, in state: ScreenState) async -> ActionOutcome {
        let outcome = await tryOut(action, in: state)
        await hasActed()
        return outcome
    }

    private func tryOut(_ action: MacAction, in state: ScreenState) async -> ActionOutcome {
        let takeovers = takeover.count
        // Before the pointer goes anywhere: the bar's panel is larger than the
        // bar, and would catch the click.
        if let start = action.start { await makeWay(start) }
        if case .drag(_, let end) = action { await makeWay(end) }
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
