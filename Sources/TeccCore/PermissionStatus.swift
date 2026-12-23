/// Which of the macOS access grants Tecc needs are currently in place.
public struct PermissionStatus: Sendable {
    public let accessibility: Bool
    /// Permission to send clicks and key presses.
    public let input: Bool
    public let screen: Bool

    public init(accessibility: Bool, input: Bool, screen: Bool) {
        self.accessibility = accessibility
        self.input = input
        self.screen = screen
    }

    /// Names of the grants still missing, in plain words.
    public var missing: [String] {
        var names: [String] = []
        if !accessibility { names.append("Accessibility") }
        if !input { names.append("Keyboard and Mouse Control") }
        if !screen { names.append("Screen Recording") }
        return names
    }
}
