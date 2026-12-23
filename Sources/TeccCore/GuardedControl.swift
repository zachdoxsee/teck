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
    private let obstacle: @Sendable () async -> Obstacle?
    private let makeWay: @Sendable (CGPoint) async -> Void

    /// `makeWay` moves Tecc's own windows off a point, because the controller
    /// refuses a covered one. It returns once they are gone from there.
    public init(
        _ control: any MacControl, latch: StopLatch,
        obstacle: @escaping @Sendable () async -> Obstacle?, makeWay: @escaping @Sendable (CGPoint) async -> Void
    ) {
        self.control = control
        self.latch = latch
        self.obstacle = obstacle
        self.makeWay = makeWay
    }

    public func look() async throws -> ScreenState { try await control.look() }
    public func cancelAll() async { await control.cancelAll() }

    public func perform(_ action: MacAction, in state: ScreenState) async -> ActionOutcome {
        switch action {
        case .click(let point), .scroll(let point, _, _): await makeWay(point)
        case .press, .setText, .type, .key: break
        }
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
        if Task.isCancelled { return .refused("The task has ended.") }
        return await control.perform(action, in: state)
    }
}
