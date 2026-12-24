/// Which of the macOS access grants Tecc needs are currently in place.
public struct PermissionStatus: Sendable {
    public let accessibility: Bool
    /// Permission to send clicks and key presses.
    public let input: Bool
    public let screen: Bool
    /// Permission to notice that the user takes over.
    public let listening: Bool

    public init(accessibility: Bool, input: Bool, screen: Bool, listening: Bool) {
        self.accessibility = accessibility
        self.input = input
        self.screen = screen
        self.listening = listening
    }

    /// Names of the grants still missing, in plain words.
    public var missing: [String] { missingToStart + (listening ? [] : ["Input Monitoring"]) }

    /// What to do if macOS does not ask, for example after Deny. Nil if nothing is missing.
    public var help: String? {
        var panes: [String] = []
        // macOS 27 keeps both under this name. It was Accessibility before.
        if !accessibility || !input { panes.append("Device Control and Data Access") }
        if !screen { panes.append("Screen & System Audio Recording") }
        if !listening { panes.append("Input Monitoring") }
        guard !panes.isEmpty else { return nil }
        return "If macOS does not ask, or you chose Deny before, turn on Tecc in System Settings, Privacy & Security: "
            + panes.joined(separator: ", ") + ". If it is still listed here after that, quit and reopen Tecc."
    }

    /// Without Input Monitoring, which `HumanInputMonitor.start()` decides.
    public var missingToStart: [String] {
        var names: [String] = []
        if !accessibility { names.append("Device Control and Data Access") }
        if !input { names.append("Keyboard and Mouse Control") }
        if !screen { names.append("Screen Recording") }
        return names
    }
}
