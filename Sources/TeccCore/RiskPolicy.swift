import CoreGraphics

public enum Verdict: Equatable, Sendable { case allow, ask(reason: String), refuse(reason: String) }

/// Decides, before each action, whether it may run, needs Allow, or must never run.
/// Recognises English labels only.
///
/// Reasons show the names of controls cleaned, but the app's name as it is given.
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
            keys = Set(Self.normalise(names))
        case .click(let point):
            // A click lands on everything stacked under the point, such as an icon and the
            // button around it, so all of them count.
            touched += state.controls.filter { $0.enabled && $0.bounds?.contains(point) == true }
            touched.removeAll(where: Self.isContainer)
        case .scroll:
            break
        }

        if Self.entersText(action, keys: keys), let field = touched.first(where: \.protected) {
            let what = Self.isBlank(field.name) ? "This" : Self.shown(field)
            let place = "\(what) in \(state.appName)"
            return .refuse(reason: "\(place) is a password field. Tecc never types into password fields.")
        }

        if let reason = askReason(action, touched: touched, keys: keys, typed: typed, state: state) {
            return .ask(reason: reason)
        }
        if modelSaysRisky {
            let name = touched.first { !Self.isBlank($0.name) }.map { " on \(Self.shown($0))" } ?? ""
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
            if let risky { return "This presses \(Self.shown(risky)) in \(app)." }
            if bundle == Self.systemSettings { return "This changes something in \(app)." }
            // The name of an area says nothing about what is clicked inside it.
            let parts = touched.filter { !Self.isDerivedContainer($0) }
            let isUnnamed = parts.allSatisfy { Self.isBlank($0.name) }
            if isUnnamed, Self.unnamedClicksCanSend(state) {
                return "This clicks something without a name in \(app), which could send or buy something."
            }
            // Any button on a payment page may buy, whatever it is called.
            if Self.isShopping(state), parts.isEmpty || parts.contains(where: { $0.role == "button" }) {
                let name = parts.first { !Self.isBlank($0.name) }.map(Self.shown) ?? "something"
                return "This presses \(name) on a payment page in \(app), which could buy something."
            }
            if case .click = action, isUnnamed, !state.isComplete {
                return "This clicks something without a name in \(app), where not every control could be read."
            }
        case .setText(_, let text):
            if bundle == Self.systemSettings { return "This changes something in \(app)." }
            if text.unicodeScalars.contains(where: Self.isLineBreak), Self.returnCanAct(state) {
                return "This enters a new line in \(app), which can send, buy or run something."
            }
        case .type, .key:
            // A typed line break or space does the same as pressing that key.
            var pressed = keys
            // By code point: Swift takes a space and a mark after it for one character.
            let typed = typed.unicodeScalars
            if typed.contains(where: Self.isLineBreak)
                || (Self.terminals.contains(bundle) && keys.contains("ctrl") && !keys.isDisjoint(with: ["m", "j"])) {
                pressed.insert("return")
            }
            if typed.contains(" ") { pressed.insert("space") }

            if let chord = Self.chords.first(where: {
                pressed.isSuperset(of: $0.keys) && $0.apps?.contains(bundle) != false
            }) {
                return "\(chord.name) in \(app) \(chord.effect)"
            }
            // Tab can move to another button before Space or Return presses it, so the
            // control selected now says nothing about what gets pressed.
            if typed.drop(while: { $0 != "\t" }).contains(where: { $0 == " " || Self.isLineBreak($0) })
                || (pressed.contains("tab") && !pressed.isDisjoint(with: ["return", "space"])) {
                return "This presses Tab and then Space or Return in \(app), which can press a different button."
            }
            let focused = state.controls.filter(\.focused)
            let isFocusMissing = !state.isComplete && focused.isEmpty
            // In a text field, Space only types a space. Not in a "combobox", which
            // can be a pop-up menu that Space opens.
            if !isFocusMissing, !touched.isEmpty, touched.allSatisfy({ ["textbox", "textarea"].contains($0.role) }) {
                pressed.remove("space")
            }
            if pressed.isDisjoint(with: ["return", "space"]) { break }
            if let risky {
                return "This presses a key while \(Self.shown(risky)) is selected in \(app), which can press it."
            }
            if bundle == Self.systemSettings { return "This can change something in \(app)." }
            // Any button on a payment page may buy, whatever it is called.
            if Self.isShopping(state), touched.contains(where: { $0.role == "button" }) {
                return "This presses the selected button on a payment page in \(app), which could buy something."
            }
            // In a multi-line text area, Return only adds a line.
            let isInTextArea = !focused.isEmpty && focused.allSatisfy { $0.role == "textarea" }
            if pressed.contains("return") {
                if Self.returnCanAct(state) { return "Return in \(app) can send, buy or run something." }
                // Return can press a dialog's default button even when nothing is selected.
                if !isInTextArea, let button = state.controls.first(where: {
                    $0.enabled && $0.role == "button" && Self.hasRiskyName($0)
                }) {
                    return "Return in \(app) can press the \(Self.shown(button)) button."
                }
            }
            if isFocusMissing || (!state.isComplete && pressed.contains("return") && !isInTextArea) {
                return "This presses Return or Space in \(app), where not every control could be read."
            }
        case .scroll:
            break
        }
        return nil
    }

    // MARK: - Controls

    private static let containerRoles: Set<String> = [
        "application", "window", "dialog", "sheet", "popover", "group", "split_group", "scroll_area",
        "web_area", "list", "table", "tree", "column", "toolbar", "menu", "menu_bar", "tab_list",
    ]

    /// Holds other controls and does nothing itself when clicked, so its name says nothing about a click.
    private static func isContainer(_ control: Control) -> Bool {
        containerRoles.contains(control.role) && !control.actions.contains("press")
    }

    /// Areas for which the controller has no role of its own, so that it derives
    /// one from the system's. Their names do not make a click a named one, but
    /// unlike those above a risky name still counts.
    private static let derivedContainerRoles: Set<String> = [
        "layout_area", "layout_item", "radio_group", "drawer", "browser", "grid", "matte", "ruler", "unknown",
    ]

    private static func isDerivedContainer(_ control: Control) -> Bool {
        derivedContainerRoles.contains(control.role) && !control.actions.contains("press")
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
        "place your order", "subscribe", "book now", "donate",
    ].map { words($0) }

    private static func words(_ text: String) -> [Substring] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }
    }

    /// Drops characters that are not drawn, such as soft hyphens and fillers.
    private static func visible(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter {
            $0.properties.generalCategory != .format && !$0.properties.isVariationSelector
                && !$0.properties.isDefaultIgnorableCodePoint
        }))
    }

    /// A control's name as reasons show it.
    private static func shown(_ control: Control) -> String {
        ApprovalText.quoted(control.name) ?? "something without a name"
    }

    private static func isLineBreak(_ scalar: Unicode.Scalar) -> Bool { Character(scalar).isNewline }

    /// Whole-word match: true if any phrase appears as consecutive words of the text.
    /// Hidden characters are tried both as nothing and as a break between words.
    private static func contains(_ text: String, anyOf phrases: [[Substring]]) -> Bool {
        [words(text), words(visible(text))].contains { words in
            phrases.contains { phrase in
                words.indices.contains { words[$0...].starts(with: phrase) }
            }
        }
    }

    private static func hasRiskyName(_ control: Control) -> Bool {
        contains(control.name, anyOf: riskyNames)
    }

    /// True when there is nothing to read: empty, spaces, invisible characters or an icon glyph.
    private static func isBlank(_ name: String) -> Bool {
        words(visible(name)).isEmpty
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
        "enter": "return",
        "command": "cmd", "meta": "cmd", "super": "cmd", "win": "cmd",
        "control": "ctrl", "del": "delete", "backspace": "delete",
        "kp_enter": "return", "numpad_enter": "return",
        "cmd_l": "cmd", "cmd_r": "cmd", "command_l": "cmd", "command_r": "cmd",
        "rightcontrol": "ctrl", "rightshift": "shift", "alt": "option", "rightoption": "option", "fn": "function",
    ]

    /// The only keys allowed on their own in a password field. Any other may type a character.
    private static let textlessKeys: Set<String> = [
        "return", "tab", "escape", "esc", "delete", "forward_delete",
        "left", "right", "up", "down", "home", "end", "shift", "option", "function",
    ]

    /// Splits combinations such as "cmd+return", then trims, lower-cases and resolves aliases.
    /// The controller trims and lower-cases too, so "Return " presses Return.
    /// `NOCAClient` sends these names, so that what was judged is what is pressed.
    static func normalise(_ names: [String]) -> [String] {
        let parts = names.flatMap { name in
            name.count > 1 ? name.split(separator: "+").map(String.init) : [name]
        }
        return parts.map(keyName)
    }

    private static func keyName(_ part: String) -> String {
        // What the controller's trimming removes: white space and the four separator controls.
        let isPadding: (Character) -> Bool = { $0.isWhitespace || ("\u{1C}"..."\u{1F}").contains($0) }
        // A name that is only white space is that key itself.
        if part.allSatisfy(isPadding) {
            if part.contains(where: \.isNewline) { return "return" }
            return part.contains("\t") ? "tab" : "space"
        }
        let trimmed = part.drop(while: isPadding).reversed().drop(while: isPadding).reversed()
        let name = String(trimmed).lowercased()
        return keyAliases[name] ?? name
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
