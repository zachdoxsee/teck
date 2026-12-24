import CoreGraphics
import Foundation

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
        // What it may touch as well. These only ever make the verdict stricter.
        var nearby: [Control] = []
        var keys: Set<String> = []
        var typed = ""
        switch action {
        case .press(let ref):
            touched += state.controls.filter { $0.ref == ref }
            nearby = Self.inAndAround(touched, in: state)
        case .setText(let ref, _):
            touched += state.controls.filter { $0.ref == ref || $0.focused }
        case .type(let text):
            touched += state.controls.filter(\.focused)
            nearby = Self.inAndAround(Self.pressable(touched), in: state)
            typed = text
        case .key(let names):
            touched += state.controls.filter(\.focused)
            nearby = Self.inAndAround(Self.pressable(touched), in: state)
            keys = Set(Self.normalise(names))
        case .click(let given):
            guard let point = Self.landingPoint(given) else {
                return .refuse(reason: "That point is not on any display.")
            }
            // A click lands on everything stacked under the point, such as an icon and the
            // button around it, so all of them count.
            touched += state.controls.filter { $0.enabled && $0.bounds?.contains(point) == true }
            touched.removeAll(where: Self.isContainer)
            nearby = state.controls.filter {
                $0.enabled && !Self.isContainer($0) && $0.bounds.map { Self.isAtEdge(point, of: $0) } == true
            }
        case .scroll:
            break
        }

        if Self.entersText(action, keys: keys), let field = touched.first(where: \.protected) {
            let what = Self.isBlank(field.name) ? "This" : Self.shown(field)
            let place = "\(what) in \(state.appName)"
            return .refuse(reason: "\(place) is a password field. Tecc never types into password fields.")
        }

        var reasons: [String] = []
        if let reason = askReason(action, touched: touched, nearby: nearby, keys: keys, typed: typed, state: state) {
            reasons.append(reason)
            if let name = Self.controlReturn(in: keys) { reasons.append("\(name) acts as Return.") }
        } else if modelSaysRisky {
            let name = touched.first { !Self.isBlank($0.name) }.map { " on \(Self.shown($0))" } ?? ""
            reasons.append("The assistant says this step\(name) in \(state.appName) may be risky.")
        }
        // The missing one may be a password field.
        if case .setText = action {} else if Self.entersText(action, keys: keys.subtracting(Self.navigationKeys)),
           Self.isFocusMissing(state) {
            reasons.append("""
                Tecc cannot see which field is selected in \(state.appName). Choose Cancel if it is a password field.
                """)
        }
        return reasons.isEmpty ? .allow : .ask(reason: reasons.joined(separator: " "))
    }

    private func askReason(
        _ action: MacAction, touched: [Control], nearby: [Control], keys: Set<String>, typed: String, state: ScreenState
    ) -> String? {
        let app = state.appName
        let bundle = state.bundleID
        let risky = (touched + nearby).first { Self.hasRiskyName($0) }

        switch action {
        case .press, .click:
            if let risky { return "This presses \(Self.shown(risky)) in \(app)." }
            if bundle == Self.systemSettings { return "This changes something in \(app)." }
            if Self.isTerminal(bundle), let paste = (touched + nearby).first(where: Self.isPaste) {
                return "\(Self.shown(paste)) in \(app) pastes text, which can run a command."
            }
            // The name of an area says nothing about what is clicked inside it.
            let parts = touched.filter { !Self.isDerivedContainer($0) }
            var isUnnamed = parts.allSatisfy { Self.isBlank($0.name) }
            if case .click = action, nearby.contains(where: { $0.role == "button" && Self.isBlank($0.name) }) {
                isUnnamed = true
            }
            if isUnnamed, Self.unnamedClicksCanSend(state) {
                return "This clicks something without a name in \(app), which could send or buy something."
            }
            // Any button on a payment page may buy, whatever it is called.
            if Self.isShopping(state), parts.isEmpty || (parts + nearby).contains(where: { $0.role == "button" }) {
                let name = parts.first { !Self.isBlank($0.name) }.map(Self.shown) ?? "something"
                return "This presses \(name) on a payment page in \(app), which could buy something."
            }
            if isUnnamed, !state.isComplete {
                return "This clicks something without a name in \(app), where not every control could be read."
            }
        case .setText(let ref, let text):
            if bundle == Self.systemSettings { return "This changes something in \(app)." }
            if text.unicodeScalars.contains(where: Self.isLineBreak) {
                let effect = Self.effectOfReturn(in: touched.filter { $0.ref == ref }, text: text, state: state)
                if let button = Self.defaultButton(in: state, effect: effect) {
                    return "A new line in \(app) can press the \(Self.shown(button)) button."
                }
                if effect == .unknown || (effect == .entersField && !state.isComplete) {
                    return "This enters a new line in \(app), which can send, buy or run something."
                }
            }
        case .type, .key:
            // A typed line break or space does the same as pressing that key.
            var pressed = keys
            // By code point: Swift takes a space and a mark after it for one character.
            let text = typed, typed = typed.unicodeScalars
            if typed.contains(where: Self.isLineBreak) || Self.controlReturn(in: keys) != nil { pressed.insert("return") }
            if typed.contains(" ") { pressed.insert("space") }

            if let chord = Self.chords.first(where: {
                pressed.isSuperset(of: $0.keys) && $0.isUsed(bundle)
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
            let isFocusMissing = Self.isFocusMissing(state)
            // In a text field, Space only types a space. Not in a "combobox", which
            // can be a pop-up menu that Space opens.
            if !isFocusMissing, !touched.isEmpty, touched.allSatisfy({ ["textbox", "textarea"].contains($0.role) }) {
                pressed.remove("space")
            }
            if pressed.isDisjoint(with: ["return", "space"]) { break }
            if let risky = touched.first(where: Self.hasRiskyName) {
                return "This presses a key while \(Self.shown(risky)) is selected in \(app), which can press it."
            }
            if let risky {
                return """
                    This presses a key while something without a name is selected in \(app), \
                    which can press \(Self.shown(risky)).
                    """
            }
            if bundle == Self.systemSettings { return "This can change something in \(app)." }
            // Any button on a payment page may buy, whatever it is called.
            if Self.isShopping(state), (touched + nearby).contains(where: { $0.role == "button" }) {
                return "This presses the selected button on a payment page in \(app), which could buy something."
            }
            // With any other key, Return can mean something else.
            let effect: ReturnEffect? = if !pressed.contains("return") { nil }
                else if !keys.isSubset(of: ["return"]) { .unknown }
                else { Self.effectOfReturn(in: focused.filter { !Self.isContainer($0) }, text: text, state: state) }
            let general = "Return in \(app) can send, buy or run something."
            if let effect {
                if Self.returnCanAct(state) { return general }
                if let button = Self.defaultButton(in: state, effect: effect) {
                    return "Return in \(app) can press the \(Self.shown(button)) button."
                }
            }
            // As when something without a name is pressed directly.
            // An area counts only when nothing inside it is selected too.
            let targets = Self.pressable(touched).filter { $0.role != "textbox" }
            let parts = targets.filter { !Self.isContainer($0) && !Self.isDerivedContainer($0) }
            let isUnnamed = parts.isEmpty
                ? targets.contains { Self.isDerivedContainer($0) || Self.isBlank($0.name) }
                : parts.contains { Self.isBlank($0.name) }
            if isUnnamed {
                let what = "This presses a key while something without a name is selected in \(app)"
                if Self.unnamedClicksCanSend(state) { return "\(what), which could send or buy something." }
                if !state.isComplete { return "\(what), where not every control could be read." }
            }
            if isFocusMissing {
                return "This presses Return or Space in \(app), where Tecc cannot see what is selected."
            }
            if !state.isComplete, let effect, effect != .addsLine {
                return "This presses Return in \(app), where not every control could be read."
            }
            if effect == .unknown { return general }
        case .scroll:
            break
        }
        if case .key(let names) = action, Self.isTerminal(bundle), keys.contains("ctrl"),
           !Self.harmlessWithControl.contains(where: { keys == ["ctrl", $0] }) {
            return "\(Self.shown(names)) in \(app) can run a command."
        }
        return nil
    }

    // MARK: - Points

    /// The whole point that the controller clicks or scrolls at: it rounds to
    /// the nearest, half away from zero. Nil for a point no display can have.
    static func landingPoint(_ point: CGPoint) -> CGPoint? {
        let limit = 1_000_000.0
        guard abs(point.x) <= limit, abs(point.y) <= limit else { return nil }  // Not for NaN either.
        return CGPoint(x: point.x.rounded(.toNearestOrAwayFromZero), y: point.y.rounded(.toNearestOrAwayFromZero))
    }

    /// Whether a click at a whole point just outside the bounds may still hit
    /// the control: on the far edges, or where the app rounds the bounds itself.
    private static func isAtEdge(_ point: CGPoint, of bounds: CGRect) -> Bool {
        let outer = bounds.integral
        return !bounds.contains(point) && outer.minX <= point.x && point.x <= outer.maxX
            && outer.minY <= point.y && point.y <= outer.maxY
    }

    // MARK: - Controls

    /// For those without a name of their own: the enabled controls that are
    /// drawn in them, or that they are drawn in.
    private static func inAndAround(_ controls: [Control], in state: ScreenState) -> [Control] {
        controls.filter { isBlank($0.name) }.compactMap(\.bounds?.integral).flatMap { bounds in
            state.controls.filter { other in
                guard other.enabled, !isContainer(other), let around = other.bounds?.integral else { return false }
                return around.contains(bounds) || bounds.contains(around)
            }
        }
    }

    /// The focused controls that a space or new line can press. In a multi-line
    /// text area these are only text, also when the area around it is listed as
    /// focused too.
    private static func pressable(_ focused: [Control]) -> [Control] {
        let hasTextField = focused.contains { ["textbox", "textarea"].contains($0.role) }
        return focused.filter { $0.role != "textarea" && !(hasTextField && isContainer($0)) }
    }

    /// No control is listed as having the focus. One may have it all the same:
    /// some apps do not say so, also when every control could be read.
    private static func isFocusMissing(_ state: ScreenState) -> Bool {
        !state.controls.contains(where: \.focused)
    }

    private static let containerRoles: Set<String> = [
        "application", "window", "dialog", "sheet", "popover", "group", "split_group", "scroll_area",
        "web_area", "list", "table", "tree", "column", "toolbar", "menu", "menu_bar", "tab_list",
    ]

    /// Holds other controls and does nothing itself when clicked, so its name says nothing about a click.
    static func isContainer(_ control: Control) -> Bool {
        containerRoles.contains(control.role) && !control.actions.contains("press")
    }

    /// Areas for which the controller has no role of its own, so that it derives
    /// one from the system's. Their names do not make a click a named one, but
    /// unlike those above a risky name still counts.
    private static let derivedContainerRoles: Set<String> = [
        "layout_area", "layout_item", "radio_group", "drawer", "browser", "grid", "matte", "ruler", "unknown",
    ]

    static func isDerivedContainer(_ control: Control) -> Bool {
        derivedContainerRoles.contains(control.role) && !control.actions.contains("press")
    }

    // MARK: - Apps and windows

    private static let mailApps: Set<String> = ["com.apple.mail", "com.microsoft.Outlook"]
    private static let systemSettings = "com.apple.systempreferences"
    /// Also editors that have a terminal in their window, because nothing tells
    /// it apart from the text for certain.
    private static let terminals: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
        "org.alacritty", "io.alacritty", "com.github.wez.wezterm", "net.kovidgoyal.kitty",
        "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.visualstudio.code.oss",
        "com.vscodium", "com.exafunction.windsurf",
        "com.todesktop.230313mzl4w4u92",  // Cursor
        "com.google.android.studio",
    ]
    /// Makers of nothing else: the JetBrains editors, and all versions of Zed and Warp.
    private static let terminalPrefixes = ["com.jetbrains.", "dev.zed.Zed", "dev.warp.Warp", "net.kovidgoyal.kitty-"]

    private static func isTerminal(_ bundle: String) -> Bool {
        terminals.contains(bundle) || terminalPrefixes.contains(where: bundle.hasPrefix)
    }

    /// Apps in whose text areas Return only adds a line.
    private static let documentApps: Set<String> = [
        "com.apple.Notes", "com.apple.TextEdit", "com.apple.Pages", "com.apple.iWork.Pages",
    ]
    private static let finder = "com.apple.finder"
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
        !matches(in: state.windowTitle, of: shoppingTitles).isEmpty
    }

    private static func unnamedClicksCanSend(_ state: ScreenState) -> Bool {
        messaging.contains(state.bundleID) || isShopping(state)
    }

    private static func returnCanAct(_ state: ScreenState) -> Bool {
        unnamedClicksCanSend(state) || isTerminal(state.bundleID)
    }

    // MARK: - Return

    private enum ReturnEffect {
        /// It only adds a line to a document.
        case addsLine
        /// It starts a search, opens an address or ends the renaming of a file.
        case entersField
        /// It may send, buy or run something.
        case unknown
    }

    /// What Return does in these fields, on its own or at the line breaks of a text.
    private static func effectOfReturn(in fields: [Control], text: String, state: ScreenState) -> ReturnEffect {
        guard !fields.isEmpty, !fields.contains(where: \.protected), !returnCanAct(state) else { return .unknown }
        if documentApps.contains(state.bundleID), fields.allSatisfy({ $0.role == "textarea" }) { return .addsLine }
        // What follows a line break goes wherever the focus is by then.
        guard !text.replacing("\r\n", with: "\n").unicodeScalars.dropLast().contains(where: isLineBreak) else { return .unknown }
        let isField = fields.allSatisfy { field in
            (field.role == "textbox" && state.bundleID == finder)
                || (["textbox", "combobox"].contains(field.role) && isSearch(field.name))
        }
        return isField ? .entersField : .unknown
    }

    /// The risky button that Return may press as the default one, even when it
    /// is not selected. In a document it only does so in a question over it.
    private static func defaultButton(in state: ScreenState, effect: ReturnEffect) -> Control? {
        if effect == .addsLine, !state.controls.contains(where: { ["sheet", "dialog"].contains($0.role) }) { return nil }
        return state.controls.first { $0.enabled && $0.role == "button" && hasRiskyName($0) }
    }

    /// The names that browsers give their address fields.
    private static let addressFields: Set = [
        "smart search field", "address and search bar", "search with google or enter address", "search or enter address",
        "search or enter website name", "search google or type a url",
    ]
    /// The only words that may stand beside "search". With any other, such as
    /// "commands" or "chat", the field may run or send what is typed.
    private static let searchWords: Set<Substring> = [
        "search", "the", "this", "for", "in", "on", "web", "internet", "site", "website", "page",
        "box", "bar", "field", "google", "bing", "duckduckgo", "wikipedia",
    ]

    /// Whether this is clearly the name of a search or address field.
    private static func isSearch(_ name: String) -> Bool {
        let name = name.trimmingCharacters(in: CharacterSet(charactersIn: " .…:")).lowercased()
        if addressFields.contains(name) { return true }
        guard name.unicodeScalars.allSatisfy({ $0 == " " || $0.properties.isAlphabetic || $0.properties.numericType != nil }),
              matches(in: name, of: riskyNames).isEmpty else { return false }
        let words = words(name)
        return words.contains("search") && searchWords.isSuperset(of: words)
    }

    private static func isPaste(_ control: Control) -> Bool { words(visible(control.name)).contains("paste") }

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

    /// Characters that are not drawn, such as soft hyphens and fillers.
    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .format || scalar.properties.isVariationSelector
            || scalar.properties.isDefaultIgnorableCodePoint
    }

    private static func visible(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !isHidden($0) }))
    }

    /// A control's name as reasons show it. A risky word that was cut off, or
    /// that ran into another one, is added.
    private static func shown(_ control: Control) -> String {
        guard let name = ApprovalText.quoted(control.name) else { return "something without a name" }
        let visible = matches(in: name, of: riskyNames)
        let hidden = matches(in: control.name, of: riskyNames).filter { !visible.contains($0) }
        guard !hidden.isEmpty else { return name }
        return "\(name) (its full name contains \(hidden.map { "“\($0.joined(separator: " "))”" }.joined(separator: ", ")))"
    }

    private static func isLineBreak(_ scalar: Unicode.Scalar) -> Bool { Character(scalar).isNewline }

    /// The phrases that appear as consecutive whole words of the text. Each
    /// hidden character may be nothing or a break between words. The text is
    /// also tried as it is, because some hidden characters join the next one.
    private static func matches(in text: String, of phrases: [[Substring]]) -> [[Substring]] {
        // The pieces of words between breaks and hidden characters.
        var pieces: [(text: Substring, followsHidden: Bool)] = []
        var endsInWord = false
        for run in text.unicodeScalars.split(whereSeparator: isHidden) {
            let run = String(run), found = words(run)
            let startsInWord = run.first.map { $0.isLetter || $0.isNumber } == true
            for (index, piece) in found.enumerated() {
                pieces.append((piece, index == 0 && startsInWord && endsInWord))
            }
            endsInWord = run.last.map { $0.isLetter || $0.isNumber } == true
        }
        let plain = words(text)
        return phrases.filter { phrase in
            plain.indices.contains { plain[$0...].starts(with: phrase) } || pieces.indices.contains { start in
                var next = start
                for word in phrase {
                    var rest = word
                    repeat {
                        guard next < pieces.count, rest.starts(with: pieces[next].text),
                              rest.startIndex == word.startIndex || pieces[next].followsHidden else { return false }
                        rest = rest.dropFirst(pieces[next].text.count)
                        next += 1
                    } while !rest.isEmpty
                }
                return true
            }
        }
    }

    private static func hasRiskyName(_ control: Control) -> Bool {
        !matches(in: control.name, of: riskyNames).isEmpty
    }

    /// True when there is nothing to read: empty, spaces, invisible characters or an icon glyph.
    static func isBlank(_ name: String) -> Bool {
        words(visible(name)).isEmpty
    }

    // MARK: - Keys

    /// Key combinations that need Allow: everywhere, or only in the listed apps.
    private static let chords: [(
        keys: Set<String>, isUsed: @Sendable (_ bundleID: String) -> Bool, name: String, effect: String
    )] = [
        (["cmd", "return"], { _ in true }, "Command-Return", "can send or submit something."),
        // macOS logs out after a minute if nobody answers, and at once with Option.
        (["cmd", "shift", "q"], { _ in true }, "Command-Shift-Q", "logs you out."),
        (["cmd", "shift", "d"], { mailApps.contains($0) }, "Command-Shift-D", "sends the message."),
        (["cmd", "delete"], { $0 == finder }, "Command-Delete", "removes the selected files."),
        (["cmd", "v"], isTerminal, "Command-V", "pastes text, which can run a command."),
        (["shift", "insert"], isTerminal, "Shift-Insert", "pastes text, which can run a command."),
    ]

    private static let keyAliases = [
        "enter": "return",
        "command": "cmd", "meta": "cmd", "super": "cmd", "win": "cmd",
        "control": "ctrl", "del": "delete", "backspace": "delete",
        "kp_enter": "return", "numpad_enter": "return", "keypad_enter": "return",
        "cmd_l": "cmd", "cmd_r": "cmd", "command_l": "cmd", "command_r": "cmd",
        "rightcontrol": "ctrl", "rightshift": "shift", "alt": "option", "rightoption": "option", "fn": "function",
    ]

    /// Keys of the controller that enter no text either. They need no question
    /// when the selected field is unknown, but stay refused in a password field.
    private static let navigationKeys = Set(["pageup", "pagedown", "insert", "help"] + (1...20).map { "f\($0)" })

    /// The only keys allowed on their own in a password field. Any other may type a character.
    private static let textlessKeys: Set<String> = [
        "return", "tab", "escape", "esc", "delete", "forward_delete",
        "left", "right", "up", "down", "home", "end", "shift", "option", "function",
    ]

    /// The name of a Control combination for which macOS gives apps the same
    /// character as for Return, or a new line. Terminals run the command then,
    /// and other apps may do what Return does.
    private static func controlReturn(in keys: Set<String>) -> String? {
        guard keys.contains("ctrl") else { return nil }
        return keys.contains("m") ? "Control-M" : keys.contains("j") ? "Control-J" : nil
    }

    /// The only keys that need no question with Control in a terminal: they stop
    /// a command, move within the line, cut text or clear the screen. A shell
    /// can bind any other to run a command.
    private static let harmlessWithControl = ["c", "a", "e", "u", "k", "w", "l"]

    /// A key combination as reasons show it, such as "Control-O". The names come
    /// from the model, so one that is not a plain word or character is quoted.
    private static func shown(_ names: [String]) -> String {
        pressed(names).map { key in
            switch key {
            case "cmd": "Command"
            case "ctrl": "Control"
            case _ where key.count <= 16 && key.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7F }: key.capitalized
            default: ApprovalText.quoted(key) ?? ApprovalText.exact(key)
            }
        }.joined(separator: "-")
    }

    /// Splits combinations such as "cmd+return", then trims, lower-cases and resolves aliases.
    /// The controller trims and lower-cases too, so "Return " presses Return.
    static func normalise(_ names: [String]) -> [String] {
        let parts = names.flatMap { name in
            name.count > 1 ? name.split(separator: "+").map(String.init) : [name]
        }
        return parts.map(keyName)
    }

    /// Keys that are held while the others are pressed.
    static let heldKeys: Set = ["cmd", "ctrl", "option", "shift", "function"]

    /// The normalised keys as they are pressed: each once, held keys first.
    /// `NOCAClient` sends these and the approval shows them.
    static func pressed(_ names: [String]) -> [String] {
        var keys: [String] = []
        for key in normalise(names) where !keys.contains(key) { keys.append(key) }
        return keys.filter(heldKeys.contains) + keys.filter { !heldKeys.contains($0) }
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

    static func entersText(_ action: MacAction) -> Bool {
        if case .key(let names) = action { entersText(action, keys: Set(normalise(names))) } else { entersText(action, keys: []) }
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
