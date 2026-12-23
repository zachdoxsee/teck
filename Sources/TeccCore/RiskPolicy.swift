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
            let terminal = Self.terminals.contains(bundle)
            let pressesReturn = keys.contains("return") || typed.contains(where: \.isNewline)
                || (terminal && keys.contains("ctrl") && !keys.isDisjoint(with: ["m", "j"]))
            let pressesSpace = keys.contains("space") || typed.contains(" ")
            let command = keys.contains("cmd")

            if command, pressesReturn { return "Command-Return in \(app) can send or submit something." }
            if command, keys.isSuperset(of: ["shift", "d"]), bundle == Self.mail {
                return "Command-Shift-D in \(app) sends the message."
            }
            if command, keys.contains("delete"), bundle == Self.finder {
                return "Command-Delete in \(app) removes the selected files."
            }
            if pressesReturn || pressesSpace {
                if let risky {
                    return "This presses a key while “\(risky.name)” is selected in \(app), which can press it."
                }
                if bundle == Self.systemSettings { return "This can change something in \(app)." }
            }
            if pressesReturn, Self.returnCanAct(state) {
                return "Return in \(app) can send, buy or run something."
            }
        case .scroll:
            break
        }
        return nil
    }

    // MARK: - Apps and windows

    private static let mail = "com.apple.mail"
    private static let finder = "com.apple.finder"
    private static let systemSettings = "com.apple.systempreferences"
    private static let terminals: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
    ]
    private static let messaging: Set<String> = [
        mail,
        "com.apple.MobileSMS",  // Messages
        "com.tinyspeck.slackmacgap",
        "com.hnc.Discord",
        "net.whatsapp.WhatsApp", "desktop.WhatsApp",
        "ru.keepcoder.Telegram", "org.telegram.desktop", "com.tdesktop.Telegram",
        "com.microsoft.teams2", "com.microsoft.teams",
    ]

    private static func isShopping(_ state: ScreenState) -> Bool {
        let title = words(state.windowTitle)
        return ["checkout", "cart", "payment"].contains { title.contains($0) }
    }

    private static func unnamedClicksCanSend(_ state: ScreenState) -> Bool {
        messaging.contains(state.bundleID) || isShopping(state)
    }

    private static func returnCanAct(_ state: ScreenState) -> Bool {
        unnamedClicksCanSend(state) || terminals.contains(state.bundleID)
    }

    // MARK: - Names

    private static let riskyNames = [
        "send", "post", "publish", "buy now", "place order", "pay", "delete", "empty trash", "replace",
    ].map { words($0) }

    private static func words(_ text: String) -> [Substring] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }
    }

    private static func hasRiskyName(_ control: Control) -> Bool {
        let name = words(control.name)
        return riskyNames.contains { risky in
            name.indices.contains { name[$0...].starts(with: risky) }
        }
    }

    private static func isBlank(_ name: String) -> Bool {
        name.allSatisfy(\.isWhitespace)
    }

    // MARK: - Keys

    private static let keyAliases = [
        "enter": "return", "\n": "return", "\r": "return", "\r\n": "return", " ": "space",
        "command": "cmd", "meta": "cmd", "super": "cmd", "win": "cmd",
        "control": "ctrl", "del": "delete", "backspace": "delete",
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
