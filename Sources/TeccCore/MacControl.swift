import CoreGraphics

/// One control on the screen.
public struct Control: Sendable, Equatable {
    public let ref, role, name: String
    public let actions: Set<String>
    public let bounds: CGRect?
    /// True for password fields.
    public let protected: Bool, enabled: Bool, focused: Bool
    /// Known to be the button that Return presses. False also when unknown.
    public let isDefault: Bool

    public init(
        ref: String, role: String, name: String, actions: Set<String>,
        bounds: CGRect?, protected: Bool, enabled: Bool, focused: Bool, isDefault: Bool = false
    ) {
        self.ref = ref
        self.role = role
        self.name = name
        self.actions = actions
        self.bounds = bounds
        self.protected = protected
        self.enabled = enabled
        self.focused = focused
        self.isDefault = isDefault
    }
}

/// What an action would have landed on at one moment.
public struct ScreenState: Sendable {
    public let stateID, bundleID, appName, windowTitle: String
    public let controls: [Control]
    /// False when `controls` may lack some of the window's controls, or part
    /// of their text. Then a control's absence proves nothing.
    public let isComplete: Bool

    public init(
        stateID: String, bundleID: String, appName: String, windowTitle: String, controls: [Control],
        isComplete: Bool = true
    ) {
        self.stateID = stateID
        self.bundleID = bundleID
        self.appName = appName
        self.windowTitle = windowTitle
        self.controls = controls
        self.isComplete = isComplete
    }
}

public enum MacAction: Sendable, Equatable {
    case click(CGPoint, ClickKind = .single), drag(from: CGPoint, to: CGPoint), move(CGPoint)
    case type(String), key([String])
    /// The amount is in pixels.
    case scroll(at: CGPoint, direction: ScrollDirection, amount: Int)

    /// Where the pointer goes first. Nil for the keyboard.
    public var start: CGPoint? {
        switch self {
        case .click(let point, _), .drag(let point, _), .move(let point), .scroll(let point, _, _): point
        case .type, .key: nil
        }
    }
}

public enum ScrollDirection: String, Sendable { case up, down, left, right }

/// Which button is clicked, and how often.
public enum ClickKind: Sendable, Equatable { case single, double, triple, right, middle }

public enum ActionOutcome: Sendable, Equatable { case done, refused(String), unknown }

/// Looks at what an action would land on, and carries it out.
public protocol MacControl: Sendable {
    /// Describes what the action would land on now: what is under the point it
    /// starts at, or what has the keyboard. Without an action, the latter.
    ///
    /// `controls` holds only what the action has to do with, parents before
    /// their children: for a point the control there and what is around it up
    /// to the first that can be pressed, for the keyboard the selected control
    /// and the button that Return presses.
    func look(for action: MacAction?) async throws -> ScreenState

    /// Moves Tecc's own windows out of the way of the action, and returns once
    /// they are gone. Always followed by `hasActed()`, also without the action.
    func makeWay(for action: MacAction) async
    func hasActed() async

    /// Carries out one action, at most once.
    ///
    /// `.refused` always means that nothing at all was sent to the Mac.
    /// `.unknown` means that it may have happened, or happened in part, so it
    /// must not be repeated. Text goes in pieces: once one has been sent,
    /// anything that ends the typing early gives `.unknown`, also a
    /// `cancelAll()`.
    ///
    /// Otherwise returns `.refused` when `state` comes from a `look()` that
    /// began before the latest `cancelAll()` returned, and while an action
    /// that this `cancelAll()` could not end is still unanswered.
    func perform(_ action: MacAction, in state: ScreenState) async -> ActionOutcome

    /// Stops whatever is running and makes every earlier `ScreenState`
    /// unusable, also for the steps an action has not sent yet. Nothing is sent
    /// until this returns, nor while an action it could not end is unanswered.
    /// To act again, call `look()` afterwards.
    func cancelAll() async
}

extension MacControl {
    public func makeWay(for action: MacAction) async {}
    public func hasActed() async {}
}
