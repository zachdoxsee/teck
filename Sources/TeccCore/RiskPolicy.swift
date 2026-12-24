import CoreGraphics
import Foundation

public enum Verdict: Equatable, Sendable { case allow, ask(reason: String), refuse(reason: String) }

/// Decides, before each action, whether it may run, needs Allow, or must never run.
///
/// It asks only when it can see that a step may send, post, buy, delete,
/// overwrite, run a command, or change security or privacy settings. What it
/// cannot see is no reason to ask, except where a rule below says so.
/// Recognises English labels only.
///
/// Reasons show the names of controls cleaned, but the app's name as it is given.
public struct RiskPolicy: Sendable {
    public init() {}

    /// - Parameters:
    ///   - target: the control acted on. For a coordinate click, the control under the point, or nil.
    ///   - state: for keyboard input, its risky buttons count as ones that Return may press.
    ///   - modelSaysRisky: can only make the verdict stricter.
    public func judge(_ action: MacAction, target: Control?, state: ScreenState, modelSaysRisky: Bool) -> Verdict {
        // The caller's target and the same control as last seen on screen.
        var touched = target.map { [$0] } ?? []
        let focused = state.controls.filter(\.focused)
        let reason: String?
        switch action {
        case .click(let given, _):
            guard let point = Self.landingPoint(given) else {
                return .refuse(reason: "That point is not on any display.")
            }
            // A click lands on everything stacked under the point, such as an icon and
            // the button around it, so all of them count.
            touched += state.controls.filter { $0.enabled && Self.isHit($0, at: point) }
            reason = Self.pointerReason(touched, in: state)
        case .type(let text):
            touched += focused
            reason = Self.keyboardReason(keys: [], names: [], presses: Self.presses(text), focused: touched, in: state)
        case .key(let names):
            touched += focused
            let keys = Set(Self.normalise(names))
            reason = Self.keyboardReason(keys: keys, names: names, presses: Self.presses(keys), focused: touched, in: state)
        case .drag(let given, let end):
            guard let point = Self.landingPoint(given), let end = Self.landingPoint(end) else {
                return .refuse(reason: "That point is not on any display.")
            }
            touched += state.controls.filter { $0.enabled && Self.isHit($0, at: point) }
            if touched.contains(where: Self.opensMenu) {
                return .refuse(reason: "Letting go in a menu chooses what is there. Click the menu, then click the item.")
            }
            // Letting go on the same control is a click. So is an early stop,
            // which lets go where the drag began.
            reason = Self.pointerReason(touched.filter { Self.isLinkOrButton($0) || Self.isHit($0, at: end) }, in: state)
        // What else a drag does shows where it ends, see `judgeDrop`.
        case .scroll, .move:
            reason = nil
        }

        if Self.entersText(action), let field = touched.first(where: \.protected) {
            let what = Self.isBlank(field.name) ? "This" : Self.shown(field)
            let place = "\(what) in \(state.appName)"
            return .refuse(reason: "\(place) is a password field. Tecc never types into password fields.")
        }
        if let reason { return .ask(reason: reason) }
        guard modelSaysRisky else { return .allow }
        let name = touched.first { !Self.isBlank($0.name) }.map { " on \(Self.shown($0))" } ?? ""
        return .ask(reason: "The assistant says this step\(name) in \(state.appName) may be risky.")
    }

    /// Judges letting go of something that was dragged onto `target`, the
    /// control under that point.
    public func judgeDrop(onto target: Control?, state: ScreenState) -> Verdict {
        let name = target.map { Self.words($0.name) } ?? []
        // The Trash in the Dock, or its window.
        let trash: [[Substring]] = [["trash"], ["bin"]]
        if trash.contains(name) || (state.bundleID == Self.finder && trash.contains(Self.words(state.windowTitle))) {
            return .ask(reason: "This drops something on the Trash, which deletes it.")
        }
        // Such as an app that is dropped on the list of those with full disk access.
        return Self.isSecurityPane(state) ? .ask(reason: Self.changesSecurity(state)) : .allow
    }

    // MARK: - Clicks

    private static func pointerReason(_ touched: [Control], in state: ScreenState) -> String? {
        let app = state.appName
        if let reason = pressReason(touched, in: state) { return reason }
        let buttons = touched.filter(isButton)
        if permissionDialogs.contains(state.bundleID) {
            // With nothing listed under the point, it may be the button that allows.
            let isHarmless = buttons.isEmpty
                ? !touched.allSatisfy(isContainer) : buttons.allSatisfy { refusals.contains(words($0.name)) }
            return isHarmless ? nil : allowsAccess(state)
        }
        if isSecurityPane(state), touched.contains(where: changesSetting) { return changesSecurity(state) }
        if state.bundleID == scriptEditor, let run = buttons.first(where: { words($0.name) == ["run"] }) {
            return "\(shown(run)) in \(app) runs the script."
        }
        if let paste = buttons.first(where: { words(visible($0.name)).contains("paste") }),
           takesCommands(state.controls.filter(\.focused), in: state) {
            return "\(shown(paste)) in \(app) pastes text, which can run a command."
        }
        return nil
    }

    /// For a click on these controls, or Space or Return while they are selected.
    private static func pressReason(_ touched: [Control], in state: ScreenState) -> String? {
        let parts = pressedParts(touched, in: state)
        if let risky = parts.first(where: { hasRiskyName($0, among: parts) || postsComment($0, among: parts, in: state) }) {
            return "This presses \(shown(risky)) in \(state.appName)."
        }
        let isUnnamed = parts.contains { button in
            button.role == "button" && isBlank(button.name)
                // An icon's name, such as "Arrow Up", does not say what the button does.
                && !parts.contains { $0.role == "text" && !isBlank($0.name) && isInside($0, button) }
        }
        guard isUnnamed, messaging.contains(state.bundleID) || isPayment(state) else { return nil }
        return "This presses a button without a name in \(state.appName), which could send or buy something."
    }

    /// What says what a press does: the controls it lands on, the button around
    /// them and, for a button, link or area without a name, what is inside it.
    private static func pressedParts(_ touched: [Control], in state: ScreenState) -> [Control] {
        let related = touched.flatMap { control in
            state.controls.filter { other in
                guard other.enabled else { return false }
                if isLinkOrButton(control), isBlank(control.name), isInside(other, control) {
                    return isButton(control) || !isPartOfAnother(other, within: control, in: state)
                }
                return !isButton(control) && !isField(control) && !isContainer(control)
                    && isLinkOrButton(other) && isInside(control, other)
            }
        }
        let all = (touched + related).filter { !isContainer($0) }
        let buttons = all.filter(isLinkOrButton), fields = all.filter(isField)
        // A row says nothing about a press on a button in it, nor does the text in a field.
        return all.filter { control in
            if isLinkOrButton(control) || control.bounds == nil { return true }
            if fields.contains(where: { isInside(control, $0) }) { return false }
            return buttons.isEmpty || buttons.contains { isInside(control, $0) }
        }
    }

    /// Whether it belongs to a button, link or area in this area, which a press on the area does not press.
    private static func isPartOfAnother(_ control: Control, within area: Control, in state: ScreenState) -> Bool {
        state.controls.contains { isLinkOrButton($0) && isInside($0, area) && !isInside(area, $0) && isInside(control, $0) }
    }

    // MARK: - Keys and typing

    /// - Parameters:
    ///   - keys: the normalised keys, empty for a text. `names` are the same as given.
    ///   - presses: whether that presses Return or Space.
    private static func keyboardReason(
        keys: Set<String>, names: [String], presses: Set<String>, focused: [Control], in state: ScreenState
    ) -> String? {
        let app = state.appName, bundle = state.bundleID
        if let chord = chords.first(where: { keys.isSuperset(of: $0.keys) && $0.isUsed(bundle) }) {
            return "\(chord.name) in \(app) \(chord.effect)"
        }
        if deletingApps.contains(bundle), !keys.isDisjoint(with: ["delete", "forward_delete"]),
           !focused.contains(where: { isField($0) || isEditableArea($0) }) {
            return "Delete in \(app) can delete what is selected."
        }
        // Without areas such as the page, which can be listed as focused with a field in it.
        let selected = focused.filter { !isContainer($0) }
        if takesCommands(selected, in: state) {
            if keys.isSuperset(of: ["cmd", "v"]) || keys.isSuperset(of: ["shift", "insert"]) {
                return "\(shown(names)) in \(app) pastes text, which can run a command."
            }
            if keys.contains("ctrl"), !harmlessWithControl.contains(where: { keys == $0.union(["ctrl"]) }) {
                return "\(shown(names)) in \(app) can run a command."
            }
            if presses.contains("return") { return "Return in \(app) can run a command." }
        }

        if presses.isEmpty { return nil }
        if let reason = pressReason(selected, in: state) { return reason }
        // In a text field, Space only types a space. Not in a "combobox", which
        // can be a pop-up menu that Space opens.
        let onlyTypes = !presses.contains("return") && !selected.isEmpty
            && selected.allSatisfy { ["textbox", "textarea"].contains($0.role) }
        if onlyTypes { return nil }
        if permissionDialogs.contains(bundle) { return allowsAccess(state) }
        let isSearching = !selected.isEmpty && selected.allSatisfy(isSearch)
        if isSecurityPane(state), !isSearching { return changesSecurity(state) }
        guard presses.contains("return") else { return nil }

        let key = controlReturn(in: keys).map { "\($0), which acts as Return," } ?? "Return"
        if let button = defaultButton(in: state, selected: selected) {
            return "\(key) in \(app) can press the \(shown(button)) button."
        }
        if isSearching { return nil }
        if isPayment(state) { return "\(key) on a payment page in \(app) can buy something." }
        let isMailText = mailApps.contains(bundle) && focused.contains { mailText.contains($0.role) }
            && focused.allSatisfy { mailText.contains($0.role) || isContainer($0) }
        let canSend = (messaging.contains(bundle) && !isMailText)
            || selected.contains(where: isMessageField)
            || (selected.allSatisfy { isBlank($0.name) } && !matches(in: state.windowTitle, of: messagingSites).isEmpty)
        return canSend ? "\(key) in \(app) can send a message." : nil
    }

    /// Return and Space, when these keys press them.
    private static func presses(_ keys: Set<String>) -> Set<String> {
        if keys.contains("return") || controlReturn(in: keys) != nil { return ["return"] }
        // With Command or Control it is a shortcut, such as the one for Spotlight.
        return keys.contains("space") && keys.isDisjoint(with: ["cmd", "ctrl"]) ? ["space"] : []
    }

    /// A typed line break or space does the same as pressing that key.
    private static func presses(_ text: String) -> Set<String> {
        // By code point: Swift takes a space and a mark after it for one character.
        var keys: Set<String> = []
        if text.unicodeScalars.contains(where: { Character($0).isNewline }) { keys.insert("return") }
        if text.unicodeScalars.contains(" ") { keys.insert("space") }
        return keys
    }

    /// The risky button that Return may press although it is not selected. In a
    /// text area it only does so in a question over it. "Don't Save" is hardly
    /// ever the default, as Return saves there.
    private static func defaultButton(in state: ScreenState, selected: [Control]) -> Control? {
        if !selected.isEmpty, selected.allSatisfy({ $0.role == "textarea" }),
           !state.controls.contains(where: { ["sheet", "dialog"].contains($0.role) }) { return nil }
        return state.controls.first {
            $0.enabled && $0.role == "button" && hasRiskyName($0, among: [])
                && ($0.isDefault || matches(in: $0.name, of: riskyNames) != [words("don't save")])
        }
    }

    // MARK: - Points

    /// The whole point that the controller clicks or scrolls at: it rounds to
    /// the nearest, half away from zero. Nil for a point no display can have.
    static func landingPoint(_ point: CGPoint) -> CGPoint? {
        let limit = 1_000_000.0
        guard abs(point.x) <= limit, abs(point.y) <= limit else { return nil }  // Not for NaN either.
        return CGPoint(x: point.x.rounded(.toNearestOrAwayFromZero), y: point.y.rounded(.toNearestOrAwayFromZero))
    }

    /// Whether a click at a whole point may hit the control: also on the far
    /// edges, and where the app rounds the bounds itself.
    private static func isHit(_ control: Control, at point: CGPoint) -> Bool {
        guard let outer = control.bounds?.integral else { return false }
        return outer.minX <= point.x && point.x <= outer.maxX && outer.minY <= point.y && point.y <= outer.maxY
    }

    private static func isInside(_ inner: Control, _ outer: Control) -> Bool {
        guard let inner = inner.bounds?.integral, let outer = outer.bounds?.integral else { return false }
        return outer.contains(inner)
    }

    // MARK: - Controls

    private static func isButton(_ control: Control) -> Bool {
        ["button", "menu_item", "menu_button", "checkbox", "switch"].contains(control.role)
    }

    /// Pressing it opens a menu, or it is part of one. Not a field with a list,
    /// where dragging selects text.
    private static func opensMenu(_ control: Control) -> Bool {
        ["menu", "menu_bar", "menu_item", "menu_button"].contains(control.role)
            || (control.role == "combobox" && control.actions.isDisjoint(with: ["set_text", "set_value"]))
    }

    /// Also an area that can be pressed, as web pages make them.
    private static func isLinkOrButton(_ control: Control) -> Bool {
        isButton(control) || control.role == "link" || (containerRoles.contains(control.role) && !isContainer(control))
    }

    private static func isField(_ control: Control) -> Bool {
        ["textbox", "textarea", "combobox"].contains(control.role)
    }

    /// A web area whose text can be changed, such as a draft in Mail. A mail
    /// that is only shown is a web area too, and Delete removes that one.
    private static func isEditableArea(_ control: Control) -> Bool {
        control.role == "web_area" && !control.actions.isDisjoint(with: ["set_text", "set_value"])
    }

    private static let containerRoles: Set<String> = [
        "application", "window", "dialog", "sheet", "popover", "group", "split_group", "scroll_area",
        "web_area", "list", "table", "tree", "column", "toolbar", "menu", "menu_bar", "tab_list",
    ]

    /// Holds other controls and does nothing itself when clicked, so its name says nothing about a click.
    static func isContainer(_ control: Control) -> Bool {
        containerRoles.contains(control.role) && !control.actions.contains("press")
    }

    // MARK: - Apps and windows

    private static let finder = "com.apple.finder"
    private static let scriptEditor = "com.apple.ScriptEditor2"
    private static let mailApps: Set<String> = ["com.apple.mail", "com.microsoft.Outlook"]
    /// The roles of the text of a mail. Return only adds a line there.
    private static let mailText: Set<String> = ["textarea", "web_area"]
    private static let messaging = mailApps.union([
        "com.apple.MobileSMS",  // Messages
        "com.tinyspeck.slackmacgap",
        "com.hnc.Discord", "com.hnc.DiscordPTB", "com.hnc.DiscordCanary",
        "net.whatsapp.WhatsApp", "desktop.WhatsApp",
        "ru.keepcoder.Telegram", "org.telegram.desktop", "com.tdesktop.Telegram",
        "com.microsoft.teams2", "com.microsoft.teams",
        "org.whispersystems.signal-desktop",
        "com.facebook.archon",  // Messenger
        "com.tencent.xinWeChat", "jp.naver.line.mac", "com.viber.osx",
    ])
    /// Where Delete removes a message, note, photo, event or person that is selected.
    private static let deletingApps = mailApps.union([
        "com.apple.Notes", "com.apple.Photos", "com.apple.iCal", "com.apple.reminders", "com.apple.MobileSMS",
        "com.apple.AddressBook",
    ])

    private static let browsers: Set<String> = [
        "com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.google.Chrome", "com.google.Chrome.beta",
        "com.google.Chrome.canary", "org.chromium.Chromium", "org.mozilla.firefox", "com.microsoft.edgemac",
        "com.brave.Browser", "company.thebrowser.Browser",  // Arc
        "company.thebrowser.dia", "com.operasoftware.Opera", "com.vivaldi.Vivaldi", "com.duckduckgo.macos.browser",
    ]
    /// The start of the bundle IDs of web pages kept as apps.
    private static let webAppPrefixes = ["com.apple.Safari.WebApp.", "com.google.Chrome.app."]

    private static let messagingSites = [
        "whatsapp", "messenger", "telegram", "discord", "slack", "microsoft teams", "google chat", "messages", "messaging",
    ].map { words($0) }

    private static let paymentTitles = ["checkout", "check out", "payment", "payments"].map { words($0) }

    private static func isPayment(_ state: ScreenState) -> Bool {
        !matches(in: state.windowTitle, of: paymentTitles).isEmpty
    }

    // MARK: - Commands

    private static let terminals: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
        "org.alacritty", "io.alacritty", "com.github.wez.wezterm", "net.kovidgoyal.kitty",
    ]
    private static let terminalPrefixes = ["dev.warp.Warp", "net.kovidgoyal.kitty-"]
    /// Editors that have a terminal in their window.
    private static let editors: Set<String> = [
        "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.visualstudio.code.oss",
        "com.vscodium", "com.exafunction.windsurf",
        "com.todesktop.230313mzl4w4u92",  // Cursor
        "com.google.android.studio",
    ]
    private static let editorPrefixes = ["com.jetbrains.", "dev.zed.Zed"]
    private static let terminalWords = ["terminal", "console", "shell", "zsh", "bash"].map { words($0) }

    /// Whether what is typed goes to a command line. In an editor, a selected
    /// control without a name may be its terminal too.
    private static func takesCommands(_ selected: [Control], in state: ScreenState) -> Bool {
        let bundle = state.bundleID
        if terminals.contains(bundle) || terminalPrefixes.contains(where: bundle.hasPrefix) { return true }
        guard editors.contains(bundle) || editorPrefixes.contains(where: bundle.hasPrefix) else { return false }
        return selected.allSatisfy { isBlank($0.name) }
            || selected.contains { !matches(in: $0.name, of: terminalWords).isEmpty }
    }

    // MARK: - Security and privacy

    /// What asks for access, or for a password to allow a change.
    private static let permissionDialogs: Set<String> = [
        "com.apple.UserNotificationCenter", "com.apple.coreservices.uiagent", "com.apple.SecurityAgent",
    ]
    private static let refusals = ["Cancel", "Deny", "Don't Allow"].map { words($0) }

    private static let securityPanes = [
        "Privacy & Security", "Security & Privacy", "Camera", "Microphone", "Screen & System Audio Recording",
        "Screen Recording", "Full Disk Access", "Accessibility", "Device Control and Data Access",
        "Automation", "Input Monitoring", "Files & Folders",
        "Location Services", "Contacts", "Calendars", "Reminders", "Photos", "Speech Recognition", "Local Network",
        "App Management", "Developer Tools", "Lockdown Mode", "Sharing", "Remote Login", "Remote Management",
        "Users & Groups", "Touch ID & Password", "Touch ID & Passcode", "Login Password", "Passwords", "Lock Screen",
        "Login Items & Extensions", "Login Items", "Extensions", "Firewall", "FileVault", "VPN", "Device Management",
        "Profiles", "Wallet", "Media & Apple Music", "Motion & Fitness", "HomeKit", "Home",
        "Passkeys Access for Web Browsers", "Analytics & Improvements",
        "Apple Advertising", "Sensitive Content Warning",
    ].map { words($0) }
    /// Buttons that change nothing. One with the name of a pane opens it. The
    /// last two are also names of ordinary panes, so as titles they do not count.
    private static let panelButtons = ["Back", "Forward", "Cancel", "Help", "Bluetooth", "Focus"].map { words($0) }
    /// The menu bar of System Settings. The choices of a pop-up have the same role.
    private static let menuTitles = ["Apple", "System Settings", "Edit", "View", "Window", "Help"].map { words($0) }

    private static func isSecurityPane(_ state: ScreenState) -> Bool {
        state.bundleID == "com.apple.systempreferences" && !matches(in: state.windowTitle, of: securityPanes).isEmpty
    }

    private static func changesSetting(_ control: Control) -> Bool {
        if control.role == "button" { return !(panelButtons + securityPanes).contains(words(control.name)) }
        if control.role == "menu_item" { return !menuTitles.contains(words(control.name)) }
        return isButton(control) || ["combobox", "radio_button"].contains(control.role)
    }

    private static func changesSecurity(_ state: ScreenState) -> String {
        "This can change a security or privacy setting in \(state.appName)."
    }

    private static func allowsAccess(_ state: ScreenState) -> String {
        "This answers a question of macOS in \(state.appName), which can allow access or a change."
    }

    // MARK: - Fields

    private static let messageWords = ["message", "imessage", "reply", "comment", "chat", "dm"].map { words($0) }

    /// A search or address field, but not one that also sends what is typed.
    private static func isSearch(_ field: Control) -> Bool {
        guard isField(field), !field.protected, matches(in: field.name, of: riskyNames).isEmpty else { return false }
        let name = words(visible(field.name))
        return name.first == "search"
            || (name.contains("search") && matches(in: field.name, of: messageWords).isEmpty)
    }

    /// A field whose text Return may send. The body of a mail on a web page is
    /// called "Message Body", and Return only adds a line there.
    private static func isMessageField(_ field: Control) -> Bool {
        isField(field) && !matches(in: field.name, of: messageWords).isEmpty && !words(field.name).contains("body")
    }

    // MARK: - Names

    private static let riskyNames = [
        "send", "post", "publish", "buy", "buy now", "purchase", "place order", "place your order", "order now",
        "complete order", "pay", "transfer", "submit", "confirm", "delete", "remove", "erase", "empty trash",
        "move to trash", "replace", "overwrite", "subscribe", "book now", "donate",
        "clear history", "don't save", "move to bin",
    ].map { words($0) }

    private static let thingsToMake = ["post", "transfer"]
    private static let kindsOfThings = ["blog", "forum", "social", "job", "bank", "wire"]

    /// Names such as "New post" and "Don't Delete" only open something, or say
    /// what is not done. Not when more follows, as in "New order: buy now".
    private static func isHarmlessTitle(_ name: String) -> Bool {
        let shortcut = #"\s*(\([⌃⌥⇧⌘]*\S\)|[⌃⌥⇧⌘]+\S)?\s*$"#, dots = #"\s*(…|\.\.\.)$"#
        var name = visible(name).lowercased().replacing("’", with: "'").trimmingCharacters(in: .whitespacesAndNewlines)
        for extra in [shortcut, dots] { name = name.replacingOccurrences(of: extra, with: "", options: .regularExpression) }
        let all = words(name)
        // It opens a panel, also when it says where.
        if [["find", "and", "replace"], ["find", "replace"]].contains(where: { title in
            all.starts(with: title) && (all.count == title.count || all[title.count] == "in")
                && !isRisky(all.dropFirst(title.count))
        }) { return true }
        // A sign or a new line can begin something else, but not a sign within a word.
        let sign = #"[\n\r\u2028\u2029]|(?<![\p{L}\p{N}])['-]|['-](?![\p{L}\p{N}])|[^\p{L}\p{M}\p{N}\s'-]"#
        guard name.range(of: sign, options: .regularExpression) == nil, !["all", "now"].contains(all.last),
              all.count > 1 else { return false }
        var rest = all.dropFirst()
        switch all[0] {
        case "new":
            if kindsOfThings.contains(String(rest.first ?? "")) { rest = rest.dropFirst() }
            if thingsToMake.contains(String(rest.first ?? "")) { rest = rest.dropFirst() }
        case "find":
            if let next = rest.firstIndex(where: { ["and", "or", "then"].contains($0) }), isRisky(rest[next...]) { return false }
            // "Find a post", but not "Find a recipient Transfer".
            rest = rest.indices.filter { index in
                let before = String(all[index - 1])
                return !thingsToMake.contains(String(all[index]))
                    || !(["find", "a", "the", "my", "this", "s"] + kindsOfThings).contains(before)
            }.map { all[$0] }[...]
        // Only the word right after it is what is not done.
        case "don" where rest.first == "t" && !all.dropFirst(2).starts(with: ["save"]): rest = rest.dropFirst(2)
        default: return false
        }
        return !isRisky(rest)
    }

    private static func isRisky(_ words: ArraySlice<Substring>) -> Bool {
        !matches(in: words.joined(separator: " "), of: riskyNames).isEmpty
    }

    /// Whether the name says that a press does something risky. The longer the
    /// name of anything but a button, the more likely it is only a title.
    private static func hasRiskyName(_ control: Control, among parts: [Control]) -> Bool {
        guard !isField(control), !isHarmlessTitle(control.name),
              !matches(in: control.name, of: riskyNames).isEmpty else { return false }
        let around = [control] + parts.filter { isLinkOrButton($0) && isInside(control, $0) }
        if around.contains(where: isButton) { return true }
        let mostWords = around.contains(where: isLinkOrButton) ? 3 : 2
        return wordCount(control.name) <= mostWords
    }

    /// Split like the risky names, so that "how-to-delete.pdf" is not one word.
    /// Without prices and other numbers that stand alone, and the "s" of "Bob's".
    private static func wordCount(_ name: String) -> Int {
        let number = #"(?<![\p{L}\p{N}_./-])\d+([.,']\d+)*"#, possessive = #"(?<=\p{L})['’]s\b"#
        return words(visible(name).replacingOccurrences(
            of: "\(number)|\(possessive)", with: " ", options: [.regularExpression, .caseInsensitive]
        )).count
    }

    /// Whether it is a button on a website that is only called "Comment". In
    /// other apps that opens a note, and a longer name only shows the comments.
    private static func postsComment(_ control: Control, among parts: [Control], in state: ScreenState) -> Bool {
        control.role != "image" && words(visible(control.name)) == ["comment"]
            && ([control] + parts).contains { $0.role == "button" && ($0 == control || isInside(control, $0)) }
            && (browsers.contains(state.bundleID) || webAppPrefixes.contains(where: state.bundleID.hasPrefix))
    }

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
        (["cmd", "r"], { $0 == scriptEditor }, "Command-R", "runs the script."),
    ]

    private static let keyAliases = [
        "enter": "return",
        "command": "cmd", "meta": "cmd", "super": "cmd", "win": "cmd",
        "control": "ctrl", "del": "delete", "backspace": "delete",
        "kp_enter": "return", "numpad_enter": "return", "keypad_enter": "return",
        "cmd_l": "cmd", "cmd_r": "cmd", "command_l": "cmd", "command_r": "cmd",
        "rightcontrol": "ctrl", "rightshift": "shift", "alt": "option", "rightoption": "option", "fn": "function",
    ]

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
    /// a command, move within the line, cut text, clear the screen, or go to
    /// another tab or space. A shell can bind any other to run a command.
    private static let harmlessWithControl: [Set<String>] = [
        ["c"], ["a"], ["e"], ["u"], ["k"], ["w"], ["l"], ["tab"], ["shift", "tab"], ["left"], ["right"], ["up"], ["down"],
    ]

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

    /// Whether the action would put text into a field.
    static func entersText(_ action: MacAction) -> Bool {
        switch action {
        case .type: return true
        case .key(let names):
            let keys = Set(normalise(names))
            // With Command or Control, only pasting does.
            return keys.isDisjoint(with: ["cmd", "ctrl"]) ? !keys.isSubset(of: textlessKeys) : keys.contains("v")
        case .click, .drag, .move, .scroll: return false
        }
    }
}
