import CoreGraphics

/// One control in the front window.
public struct Control: Sendable, Equatable {
    public let ref, role, name: String
    public let actions: Set<String>
    public let bounds: CGRect?
    /// True for password fields.
    public let protected: Bool, enabled: Bool, focused: Bool

    public init(
        ref: String, role: String, name: String, actions: Set<String>,
        bounds: CGRect?, protected: Bool, enabled: Bool, focused: Bool
    ) {
        self.ref = ref
        self.role = role
        self.name = name
        self.actions = actions
        self.bounds = bounds
        self.protected = protected
        self.enabled = enabled
        self.focused = focused
    }
}

/// What was in front at one moment.
public struct ScreenState: Sendable {
    public let stateID, bundleID, appName, windowTitle: String
    public let controls: [Control]

    public init(stateID: String, bundleID: String, appName: String, windowTitle: String, controls: [Control]) {
        self.stateID = stateID
        self.bundleID = bundleID
        self.appName = appName
        self.windowTitle = windowTitle
        self.controls = controls
    }
}

public enum MacAction: Sendable, Equatable {
    case press(ref: String), setText(ref: String, text: String)
    case click(CGPoint), type(String), key([String])
    case scroll(at: CGPoint, direction: ScrollDirection, amount: Int)
}

public enum ScrollDirection: String, Sendable { case up, down, left, right }

public enum ActionOutcome: Sendable, Equatable { case done, refused(String), unknown }

/// Looks at the front window and acts on it.
public protocol MacControl: Sendable {
    func look() async throws -> ScreenState

    /// Carries out one action, at most once. `.unknown` means that it may have
    /// happened, so it must not be repeated.
    ///
    /// Returns `.refused` without sending anything when `state` comes from a
    /// `look()` that began before the latest `cancelAll()` returned.
    func perform(_ action: MacAction, in state: ScreenState) async -> ActionOutcome

    /// Stops whatever is running and makes every earlier `ScreenState`
    /// unusable, also for the steps an action has not sent yet. Nothing is sent
    /// until this returns. To act again, call `look()` afterwards.
    func cancelAll() async
}
