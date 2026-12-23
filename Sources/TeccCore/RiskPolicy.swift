public enum Verdict: Equatable, Sendable { case allow, ask(reason: String), refuse(reason: String) }

/// Decides, before each action, whether it may run, needs Allow, or must never run.
/// Recognises English labels only.
public struct RiskPolicy: Sendable {
    public init() {}

    /// - Parameters:
    ///   - target: the control acted on. For a coordinate click, the control under the point, or nil.
    ///   - modelSaysRisky: can only make the verdict stricter.
    public func judge(_ action: MacAction, target: Control?, state: ScreenState, modelSaysRisky: Bool) -> Verdict {
        // What the action touches: the caller's target, the same control as last seen on
        // screen and, for keyboard input, whatever has the focus.
        var touched = target.map { [$0] } ?? []
        var keys: Set<String> = []
        var typed = ""
        switch action {
        case .press(let ref):
            touched += state.controls.filter { $0.ref == ref }
        case .setText(let ref, _):
            touched += state.controls.filter { $0.ref == ref || $0.focused }
        case .type(let text):
            touched += state.controls.filter(\.focused)
            typed = text
        case .key(let names):
            touched += state.controls.filter(\.focused)
            keys = Self.normalise(names)
        case .click, .scroll:
            break
        }

        if Self.entersText(action, keys: keys), let field = touched.first(where: \.protected) {
            let what = Self.isBlank(field.name) ? "This" : "“\(field.name)”"
            let place = "\(what) in \(state.appName)"
            return .refuse(reason: "\(place) is a password field. Tecc never types into password fields.")
        }

        if let reason = askReason(action, touched: touched, keys: keys, typed: typed, state: state) {
            return .ask(reason: reason)
        }
        if modelSaysRisky {
            let name = touched.first { !Self.isBlank($0.name) }.map { " on “\($0.name)”" } ?? ""
            return .ask(reason: "The assistant says this step\(name) in \(state.appName) may be risky.")
        }
        return .allow
    }

    private func askReason(
        _ action: MacAction, touched: [Control], keys: Set<String>, typed: String, state: ScreenState
    ) -> String? {
        let app = state.appName
        let bundle = state.bundleID
        let risky = touched.first { Self.hasRiskyName($0) }

        switch action {
        case .press, .click:
            if let risky { return "This presses “\(risky.name)” in \(app)." }
            if bundle == Self.systemSettings { return "This changes something in \(app)." }
            if touched.allSatisfy({ Self.isBlank($0.name) }), Self.unnamedClicksCanSend(state) {
                return "This clicks something without a name in \(app), which could send or buy something."
            }
        case .setText(_, let text):
            if bundle == Self.systemSettings { return "This changes something in \(app)." }
            if text.contains(where: \.isNewline), Self.returnCanAct(state) {
                return "This enters a new line in \(app), which can send, buy or run something."
            }
        case .type, .key:
            // A typed line break or space does the same as pressing that key.
            var pressed = keys
            if typed.contains(where: \.isNewline)
                || (Self.terminals.contains(bundle) && keys.contains("ctrl") && !keys.isDisjoint(with: ["m", "j"])) {
                pressed.insert("return")
            }
            if typed.contains(" ") { pressed.insert("space") }

            if let chord = Self.chords.first(where: {
                pressed.isSuperset(of: $0.keys) && $0.apps?.contains(bundle) != false
            }) {
                return "\(chord.name) in \(app) \(chord.effect)"
            }
            if pressed.isDisjoint(with: ["return", "space"]) { break }
            if let risky {
                return "This presses a key while “\(risky.name)” is selected in \(app), which can press it."
            }
            if bundle == Self.systemSettings { return "This can change something in \(app)." }
            guard pressed.contains("return") else { break }
            if Self.returnCanAct(state) { return "Return in \(app) can send, buy or run something." }
            // Return can press a dialog's default button even when nothing is selected,
            // but in a multi-line text area it only adds a line.
            let focused = state.controls.filter(\.focused)
            if !focused.isEmpty, focused.allSatisfy({ $0.role == "textarea" }) { break }
            if let button = state.controls.first(where: {
                $0.enabled && $0.role == "button" && Self.hasRiskyName($0)
            }) {
                return "Return in \(app) can press the “\(button.name)” button."
            }
        case .scroll:
            break
        }
        return nil
    }

    // MARK: - Apps and windows

    private static let mailApps: Set<String> = ["com.apple.mail", "com.microsoft.Outlook"]
    private static let systemSettings = "com.apple.systempreferences"
    private static let terminals: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
    ]
    private static let messaging = mailApps.union([
        "com.apple.MobileSMS",  // Messages
        "com.tinyspeck.slackmacgap",
        "com.hnc.Discord",
        "net.whatsapp.WhatsApp", "desktop.WhatsApp",
        "ru.keepcoder.Telegram", "org.telegram.desktop", "com.tdesktop.Telegram",
        "com.microsoft.teams2", "com.microsoft.teams",
    ])

    private static let shoppingTitles = ["checkout", "check out", "cart", "payment", "payments"].map { words($0) }

    private static func isShopping(_ state: ScreenState) -> Bool {
        contains(state.windowTitle, anyOf: shoppingTitles)
    }

    private static func unnamedClicksCanSend(_ state: ScreenState) -> Bool {
        messaging.contains(state.bundleID) || isShopping(state)
    }

    private static func returnCanAct(_ state: ScreenState) -> Bool {
        unnamedClicksCanSend(state) || terminals.contains(state.bundleID)
    }

    // MARK: - Names

    private static let riskyNames = [
        "send", "post", "publish", "buy", "buy now", "purchase", "place order", "order now", "complete order",
        "checkout", "check out", "pay", "transfer", "submit", "confirm", "delete", "remove", "erase",
        "empty trash", "move to trash", "replace", "overwrite",
    ].map { words($0) }

    private static func words(_ text: String) -> [Substring] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }
    }

    /// Whole-word match: true if any phrase appears as consecutive words of the text.
    private static func contains(_ text: String, anyOf phrases: [[Substring]]) -> Bool {
        let words = words(text)
        return phrases.contains { phrase in
            words.indices.contains { words[$0...].starts(with: phrase) }
        }
    }

    private static func hasRiskyName(_ control: Control) -> Bool {
        contains(control.name, anyOf: riskyNames)
    }

    private static func isBlank(_ name: String) -> Bool {
        name.allSatisfy(\.isWhitespace)
    }

    // MARK: - Keys

    /// Key combinations that need Allow: everywhere, or only in the listed apps.
    private static let chords: [(keys: Set<String>, apps: Set<String>?, name: String, effect: String)] = [
        (["cmd", "return"], nil, "Command-Return", "can send or submit something."),
        (["cmd", "shift", "d"], mailApps, "Command-Shift-D", "sends the message."),
        (["cmd", "delete"], ["com.apple.finder"], "Command-Delete", "removes the selected files."),
        (["cmd", "v"], terminals, "Command-V", "pastes text, which can run a command."),
    ]

    private static let keyAliases = [
        "enter": "return", "\n": "return", "\r": "return", "\r\n": "return", " ": "space",
        "command": "cmd", "meta": "cmd", "super": "cmd", "win": "cmd",
        "control": "ctrl", "del": "delete", "backspace": "delete",
        "kp_enter": "return", "numpad_enter": "return",
        "cmd_l": "cmd", "cmd_r": "cmd", "command_l": "cmd", "command_r": "cmd",
    ]

    /// The only keys allowed on their own in a password field. Any other may type a character.
    private static let textlessKeys: Set<String> = [
        "return", "tab", "escape", "esc", "delete", "forward_delete",
        "left", "right", "up", "down", "home", "end", "shift", "option", "alt",
    ]

    /// Lower-cases key names, resolves aliases and splits combinations such as "cmd+return".
    private static func normalise(_ names: [String]) -> Set<String> {
        let parts = names.flatMap { name in
            name.count > 1 ? name.split(separator: "+").map(String.init) : [name]
        }
        return Set(parts.map { keyAliases[$0.lowercased()] ?? $0.lowercased() })
    }

    /// Whether the action would put text into a field.
    private static func entersText(_ action: MacAction, keys: Set<String>) -> Bool {
        switch action {
        case .type, .setText: true
        case .key:
            if keys.isDisjoint(with: ["cmd", "ctrl"]) {
                !keys.isSubset(of: textlessKeys)
            } else {
                keys.contains("v")  // paste
            }
        case .press, .click, .scroll: false
        }
    }
}
