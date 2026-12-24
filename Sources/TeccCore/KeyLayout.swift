/// Which key of a keyboard layout gives which character.
public struct KeyLayout: Sendable, Equatable {
    public struct Key: Sendable, Equatable {
        public let code: UInt16
        /// Whether Shift has to be held for it.
        public let needsShift: Bool
    }

    private let plain, shifted, withCommand: [String: UInt16]

    /// Each the characters by the key they are on: without a modifier, with
    /// Shift, and with Command, where some layouts are another one.
    public init(plain: [String: UInt16] = [:], shifted: [String: UInt16] = [:], withCommand: [String: UInt16] = [:]) {
        self.plain = plain
        // Shortcuts are judged by their letters. Adding Shift to one of those
        // would make it another shortcut.
        self.shifted = shifted.filter { !$0.key.contains(where: \.isLetter) }
        self.withCommand = withCommand
    }

    /// Nil when no key gives it, at least not with one of these modifiers.
    public func key(for character: String, isCommand: Bool) -> Key? {
        if isCommand, let code = withCommand[character] { return Key(code: code, needsShift: false) }
        if let code = plain[character] { return Key(code: code, needsShift: false) }
        return shifted[character].map { Key(code: $0, needsShift: true) }
    }
}
