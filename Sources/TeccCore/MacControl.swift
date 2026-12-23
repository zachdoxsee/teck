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

public protocol MacControl: Sendable {
    func look() async throws -> ScreenState
    func perform(_ action: MacAction, in state: ScreenState) async -> ActionOutcome
    func cancelAll() async
}
