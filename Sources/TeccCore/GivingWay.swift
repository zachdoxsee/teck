import Foundation

/// Who has the Mac while a request runs, Tecc or the user.
///
/// Moving the mouse only makes Tecc wait for a moment. A click, scrolling or
/// typing says that the user is doing something, so then Tecc waits until they
/// say that it may go on. Only what Tecc posted itself is ignored, see
/// `ControllerGroup`. Times are in seconds from any steady clock.
public struct GivingWay: Sendable {
    public enum Phase: Sendable, Equatable {
        case working
        /// Tecc goes on by itself at this time, unless the mouse moves again.
        case givingWay(until: TimeInterval)
        /// Only the user makes it go on. At this time the request ends.
        case paused(until: TimeInterval)
        case ended
    }

    public enum Change: Sendable, Equatable { case gaveWay, paused, goesOn, ended(StopReason) }

    /// While the user is asked, the mouse is theirs, and nothing is done.
    private enum Question { case none, open, answered }

    static let calm: TimeInterval = 1
    static let longestPause: TimeInterval = 600
    /// How long the mouse must be still after an answer, so that the movement
    /// of the click on Allow does not take the Mac back at once.
    static let rest: TimeInterval = 0.3
    private static let window: TimeInterval = 0.2
    private static let distance = 8.0

    public private(set) var phase = Phase.working
    /// How often the user took the Mac. Shows a takeover that is over again.
    public private(set) var takeovers = 0
    private var question = Question.none
    private var moves: [(time: TimeInterval, distance: Double)] = []
    private var lastMove: TimeInterval?

    public init() {}

    /// When `passTime(to:)` will have something to do. Nil if only the user can change anything.
    public var due: TimeInterval? {
        switch phase {
        case .givingWay(let time), .paused(let time): time
        case .working, .ended: nil
        }
    }

    // MARK: What the user does

    public mutating func mouse(dx: Double, dy: Double, isFromController: Bool, at time: TimeInterval) -> Change? {
        let distance = hypot(dx, dy)
        guard !isFromController, distance.isFinite, distance > 0 else { return nil }
        guard question == .none else {
            lastMove = time
            return nil
        }
        switch phase {
        case .paused, .ended: return nil
        case .givingWay:
            phase = .givingWay(until: time + Self.calm)
            return nil
        case .working:
            // abs: if the clock jumps back, movement from "the future" is dropped too.
            moves.removeAll { abs(time - $0.time) > Self.window }
            moves.append((time, distance))
            guard moves.reduce(0, { $0 + $1.distance }) >= Self.distance else { return nil }
            return take(.givingWay(until: time + Self.calm), .gaveWay)
        }
    }

    /// A click, scrolling or a key, but not on Tecc's own bar.
    public mutating func acts(isFromController: Bool, at time: TimeInterval) -> Change? {
        guard !isFromController, question != .open else { return nil }
        switch phase {
        case .paused, .ended: return nil
        case .working, .givingWay: return take(.paused(until: time + Self.longestPause), .paused)
        }
    }

    public mutating func escape(isFromController: Bool) -> Change? { isFromController ? nil : end(.escape) }

    /// The user says that Tecc may go on.
    public mutating func goOn() -> Change? {
        guard case .paused = phase else { return nil }
        phase = .working
        return .goesOn
    }

    public mutating func passTime(to time: TimeInterval) -> Change? {
        guard let due, time >= due else { return nil }
        if case .paused = phase { return end(.pausedTooLong) }
        phase = .working
        return .goesOn
    }

    private mutating func take(_ next: Phase, _ change: Change) -> Change {
        (phase, moves) = (next, [])
        takeovers += 1
        return change
    }

    private mutating func end(_ reason: StopReason) -> Change? {
        guard phase != .ended else { return nil }
        phase = .ended
        return .ended(reason)
    }

    // MARK: Asking the user

    /// False when the user has the Mac: then there is nothing to ask about.
    mutating func asks() -> Bool {
        guard phase == .working, question == .none else { return false }
        (question, lastMove, moves) = (.open, nil, [])
        return true
    }

    /// From now on a click or a key is a takeover again.
    mutating func isAnswered() { if question == .open { question = .answered } }

    mutating func stopsAsking() { (question, lastMove) = (.none, nil) }

    /// Movement counts again from the moment this returns nil. Otherwise the
    /// mouse has not been still for long enough, and may be after that time.
    mutating func stopsAskingIfStill(at time: TimeInterval) -> TimeInterval? {
        if let last = lastMove, time - last < Self.rest { return last + Self.rest - time }
        stopsAsking()
        return nil
    }
}
