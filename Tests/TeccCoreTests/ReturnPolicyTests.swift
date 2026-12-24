import CoreGraphics
import Testing
@testable import TeccCore

// Return, and all that does the same, asks everywhere but in a few known places.

private let notes = Place(bundleID: "com.apple.Notes", app: "Notes")
private let safari = Place(bundleID: "com.apple.Safari", app: "Safari")
private let chrome = Place(bundleID: "com.google.Chrome", app: "Chrome")
private let finder = Place(bundleID: "com.apple.finder", app: "Finder")
private let mail = Place(bundleID: "com.apple.mail", app: "Mail")
private let slack = Place(bundleID: "com.tinyspeck.slackmacgap", app: "Slack")
private let checkout = Place(bundleID: "com.apple.Safari", app: "Safari", title: "Checkout")
private let settings = Place(bundleID: "com.apple.systempreferences", app: "System Settings")

private let documents = [
    notes, Place(bundleID: "com.apple.TextEdit", app: "TextEdit"),
    Place(bundleID: "com.apple.Pages", app: "Pages"), Place(bundleID: "com.apple.iWork.Pages", app: "Pages"),
]
/// Not in any list, or in none that has to do with documents.
private let others = [
    safari, chrome, Place(bundleID: "org.mozilla.firefox", app: "Firefox"), Place(bundleID: "com.apple.iCal", app: "Calendar"),
    Place(bundleID: "org.whispersystems.signal-desktop", app: "Signal"), Place(bundleID: "com.anthropic.claudefordesktop", app: "Claude"),
    Place(bundleID: "com.apple.Notes.helper", app: "Notes"), Place(bundleID: "", app: ""),
]
private let newTerminals = [
    "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.vscodium", "com.exafunction.windsurf", "com.todesktop.230313mzl4w4u92",
    "dev.zed.Zed", "dev.zed.Zed-Preview", "dev.zed.Zed-Nightly",
    "com.jetbrains.pycharm", "com.jetbrains.pycharm.ce", "com.jetbrains.intellij", "com.jetbrains.WebStorm",
    "com.google.android.studio", "dev.warp.Warp-Stable", "dev.warp.Warp-Preview", "net.kovidgoyal.kitty",
    "org.alacritty", "io.alacritty", "com.github.wez.wezterm", "com.mitchellh.ghostty",
].map { Place(bundleID: $0, app: "Editor") }
private let terminals = newTerminals + [
    Place(bundleID: "com.apple.Terminal", app: "Terminal"), Place(bundleID: "com.googlecode.iterm2", app: "iTerm"),
]

private func control(
    _ name: String, ref: String = "1", role: String = "button", protected: Bool = false, focused: Bool = false
) -> Control {
    Control(ref: ref, role: role, name: name, actions: [], bounds: nil, protected: protected, enabled: true, focused: focused)
}
private func field(_ name: String, _ role: String = "textbox") -> Control { control(name, role: role, focused: true) }

private func judge(
    _ action: MacAction, in place: Place, _ controls: [Control], target: Control? = nil, risky: Bool = false, complete: Bool = true
) -> Verdict {
    RiskPolicy().judge(action, target: target, state: ScreenState(
        stateID: "s", bundleID: place.bundleID, appName: place.app, windowTitle: place.title, controls: controls, isComplete: complete
    ), modelSaysRisky: risky)
}
private func isAsk(_ verdict: Verdict) -> Bool { if case .ask = verdict { true } else { false } }

/// Return on its own, and a text that ends with it.
private let plain = [MacAction.key(["return"]), .key(["enter"]), .key(["keypad_enter"]), .type("hi\n"), .type("hi there\r\n")]
/// With another key, or with more after the line break.
private let more = [
    MacAction.key(["shift", "return"]), .key(["option", "return"]), .key(["ctrl", "return"]), .key(["cmd", "return"]),
    .key(["fn", "keypad_enter"]), .key(["ctrl", "m"]), .key(["ctrl", "j"]), .key(["a", "return"]),
    .type("one\ntwo"), .type("\nhi"), .type("hi\n\n"), .type("a\u{2028}b"), .type("a\u{0B}b"), .type("a\u{85}b"),
]

struct ReturnPolicyTests {
    // MARK: - The review's cases

    @Test func theCasesOfTheReviewAsk() {
        let text = field("Message", "textarea"), send = control("Send", ref: "2")
        #expect(isAsk(judge(.type("hi\n"), in: safari, [text, send])))
        #expect(isAsk(judge(.key(["return"]), in: safari, [text, send])))
        #expect(isAsk(judge(.key(["return"]), in: safari, [field("Message")])))
        let code = Place(bundleID: "com.microsoft.VSCode", app: "Code")
        #expect(isAsk(judge(.type("rm -rf x\n"), in: code, [field("Terminal 1", "textarea")])))
        let warp = Place(bundleID: "dev.warp.Warp-Stable", app: "Warp")
        #expect(isAsk(judge(.type("rm -rf x\n"), in: warp, [field("", "textarea")])))
    }

    @Test(arguments: [MacAction.type("hi"), .key(["a"]), .key(["cmd", "v"]), .key(["return"]), .type("a b")], [true, false])
    func withoutAFocusedControlTypingAsks(action: MacAction, complete: Bool) {
        for place in [chrome, notes, mail] {
            #expect(isAsk(judge(action, in: place, [control("Reload")], complete: complete)))
            #expect(isAsk(judge(action, in: place, [], complete: complete)))
        }
    }

    // MARK: - The default

    @Test(arguments: plain + more, ["textbox", "textarea", "combobox", "button", "web_area", "checkbox", "row"])
    func returnAsksByDefault(action: MacAction, role: String) {
        for place in others { #expect(isAsk(judge(action, in: place, [field("Message", role)]))) }
    }

    @Test func returnInAPasswordFieldAsks() {
        for place in [safari, finder, notes] {
            for name in ["Password", "Search"] {
                #expect(isAsk(judge(.key(["return"]), in: place, [control(name, role: "textbox", protected: true, focused: true)])))
            }
        }
    }

    // MARK: - A text area in a document

    @Test(arguments: documents, plain + [.type("one\ntwo"), .type("\nhi"), .type("hi\n\n")])
    func aNewLineInADocumentIsAllowed(place: Place, action: MacAction) {
        let page = control("", ref: "2", role: "scroll_area", focused: true)
        for complete in [true, false] {
            #expect(judge(action, in: place, [field("Body", "textarea")], complete: complete) == .allow)
            #expect(judge(action, in: place, [page, field("", "textarea")], complete: complete) == .allow)
        }
        #expect(judge(action, in: place, [field("Body", "textarea"), control("Delete", ref: "3")]) == .allow)
    }

    @Test(arguments: documents)
    func aDocumentIsNoExceptionForOtherReasons(place: Place) {
        let body = field("Body", "textarea")
        for keys in [["shift", "return"], ["option", "return"], ["ctrl", "return"], ["cmd", "return"], ["ctrl", "m"], ["ctrl", "j"]] {
            #expect(isAsk(judge(.key(keys), in: place, [body])), "\(keys)")
        }
        for action in plain {
            #expect(isAsk(judge(action, in: place, [body], risky: true)))
            #expect(isAsk(judge(action, in: place, [field("Title")])))
            #expect(isAsk(judge(action, in: place, [body, control("Delete", ref: "2", focused: true)])))
            #expect(isAsk(judge(action, in: place, [body, control("OK", ref: "2", focused: true)])))
            // A question over the document has a default button.
            for role in ["sheet", "dialog"] {
                #expect(isAsk(judge(action, in: place, [body, control("", ref: "2", role: role), control("Delete", ref: "3")])))
            }
            let titled = Place(bundleID: place.bundleID, app: place.app, title: "Payment")
            #expect(isAsk(judge(action, in: titled, [body])))
        }
    }

    @Test func aLineBreakSetInAFieldFollowsTheSameRule() {
        let area = control("Body", role: "textarea"), box = control("Body", role: "textbox"), search = control("Search", role: "textbox")
        for text in ["one\ntwo", "one\n"] {
            let action = MacAction.setText(ref: "1", text: text)
            for place in documents {
                #expect(judge(action, in: place, [area], target: area) == .allow)
                #expect(isAsk(judge(action, in: place, [box], target: box)))
            }
            for place in others { #expect(isAsk(judge(action, in: place, [area], target: area))) }
            // The field that is set counts, not the one that is selected.
            #expect(isAsk(judge(action, in: notes, [box, control("Body", ref: "2", role: "textarea", focused: true)], target: box)))
        }
        #expect(judge(.setText(ref: "1", text: "a\n"), in: safari, [search], target: search) == .allow)
        #expect(isAsk(judge(.setText(ref: "1", text: "a\nb"), in: safari, [search], target: search)))
        #expect(judge(.setText(ref: "1", text: "a b"), in: safari, [box], target: box) == .allow)
    }

    // MARK: - Search and address fields

    private static let searches = [
        "Search", "search", "Search…", "Smart Search Field", "smart search field", "Address and search bar",
        "Search with Google or enter address", "Search or enter address", "Search Wikipedia", "Google Search", "Search the web",
        "Search this site", "Web search", "Search Bing", "Search for", "Search box", "Search field",
    ]

    @Test(arguments: searches, ["textbox", "combobox"])
    func returnInASearchFieldIsAllowed(name: String, role: String) {
        for action in plain where action != .type("hi there\r\n") || role == "textbox" {
            #expect(judge(action, in: safari, [field(name, role)]) == .allow)
        }
        #expect(judge(.key(["return"]), in: safari, [control("Page", ref: "2", role: "web_area", focused: true), field(name, role)]) == .allow)
    }

    @Test(arguments: [
        "", "Message", "Address", "Email address", "Shipping address", "Search or send a message", "Search or ask anything",
        "Search and reply", "Research notes", "Search, then post", "Ask or search", "Write to search team members about it",
        "Search\u{200B}", "Name", "Search to buy", "Search query to delete", "Address and search bar for messages", "To",
        // Boxes that run or send what is typed.
        "Search commands", "Search actions", "Command search", "Search run", "Search message", "Reply search", "Search chat",
        "Search with AI", "Search people", "Search menus", "Search Slack", "Search assistant", "Search the assistant",
    ])
    func whatIsNotClearlyASearchFieldAsks(name: String) {
        #expect(isAsk(judge(.key(["return"]), in: safari, [field(name)])))
        #expect(isAsk(judge(.type("hi\n"), in: safari, [field(name)])))
    }

    @Test func aSearchFieldIsNoExceptionForOtherReasons() {
        let search = field("Search")
        for action in more { #expect(isAsk(judge(action, in: safari, [search])), "\(action)") }
        for action in plain {
            for place in terminals + [mail, slack, checkout, settings] { #expect(isAsk(judge(action, in: place, [search]))) }
            #expect(isAsk(judge(action, in: safari, [search], risky: true)))
            #expect(isAsk(judge(action, in: safari, [search], complete: false)))
            #expect(isAsk(judge(action, in: safari, [search, control("Send", ref: "2")])))
            #expect(isAsk(judge(action, in: safari, [search, control("Message", ref: "2", role: "textbox", focused: true)])))
            #expect(isAsk(judge(action, in: safari, [field("Search", "textarea")])))
            #expect(isAsk(judge(action, in: safari, [field("Search", "button")])))
            #expect(isAsk(judge(action, in: safari, [control("Search", role: "textbox")])))
        }
    }

    // MARK: - Renaming in Finder

    @Test func returnEndsRenamingInFinder() {
        for name in ["", "old name.txt"] {
            for action in plain { #expect(judge(action, in: finder, [field(name)]) == .allow) }
            for action in more { #expect(isAsk(judge(action, in: finder, [field(name)])), "\(action)") }
        }
        for role in ["textarea", "row", "button", "list"] {
            #expect(isAsk(judge(.key(["return"]), in: finder, [field("old name.txt", role)])))
        }
        #expect(isAsk(judge(.key(["return"]), in: finder, [field("a"), control("Replace", ref: "2")])))
        #expect(isAsk(judge(.key(["return"]), in: finder, [field("a")], complete: false)))
        #expect(isAsk(judge(.key(["return"]), in: finder, [field("a")], risky: true)))
    }

    // MARK: - Terminals

    @Test(arguments: terminals, ["textarea", "textbox"])
    func theRulesForTerminalsHoldInAll(place: Place, role: String) {
        let shell = field("Terminal 1", role)
        for action in plain + more { #expect(isAsk(judge(action, in: place, [shell]))) }
        for keys in [["ctrl", "o"], ["ctrl", "r"], ["ctrl", "shift", "c"], ["ctrl", "p"]] {
            #expect(isAsk(judge(.key(keys), in: place, [shell])))
        }
        for keys in [["ctrl", "c"], ["ctrl", "u"], ["cmd", "c"], ["a"], ["left"]] {
            #expect(judge(.key(keys), in: place, [shell]) == .allow)
        }
        #expect(judge(.type("ls -l"), in: place, [shell]) == .allow)
        #expect(isAsk(judge(.setText(ref: "1", text: "ls\n"), in: place, [shell], target: shell)))
    }

    @Test(arguments: terminals, [
        ["cmd", "v"], ["cmd", "shift", "v"], ["cmd", "option", "v"], ["ctrl", "cmd", "v"], ["ctrl", "v"], ["ctrl", "shift", "v"],
        ["shift", "insert"], ["Command+V"],
    ])
    func everyWayToPasteAsksInATerminal(place: Place, keys: [String]) {
        #expect(isAsk(judge(.key(keys), in: place, [field("Shell", "textarea")])))
    }

    @Test(arguments: ["Paste", "Paste Selection", "Paste and Match Style", "paste…"])
    func pastingWithTheMouseAsksInATerminal(name: String) {
        let item = control(name, role: "menu_item")
        for place in terminals { #expect(isAsk(judge(.press(ref: "1"), in: place, [item], target: item))) }
        #expect(judge(.press(ref: "1"), in: notes, [item], target: item) == .allow)
    }

    @Test func similarBundleIDsAreNoTerminals() {
        for id in ["com.microsoft.Word", "dev.zedfoo.App", "com.jetbrainsfoo.App", "dev.warped.App"] {
            #expect(judge(.key(["cmd", "v"]), in: Place(bundleID: id, app: "App"), [field("Body", "textarea")]) == .allow)
        }
    }

    // MARK: - At once, without a question of macOS

    @Test func loggingOutAsksInEveryApp() {
        for place in [notes, safari, finder] + terminals {
            for keys in [["option", "shift", "cmd", "q"], ["Alt", "Shift", "Command", "Q"], ["shift", "cmd", "q"]] {
                #expect(isAsk(judge(.key(keys), in: place, [field("Body", "textarea")])))
            }
        }
        #expect(judge(.key(["cmd", "q"]), in: notes, [field("Body", "textarea")]) == .allow)
    }

    @Test func emptyingTheTrashAtOnceAsks() {
        for keys in [["option", "shift", "cmd", "delete"], ["alt", "shift", "command", "backspace"]] {
            #expect(isAsk(judge(.key(keys), in: finder, [control("Desktop", role: "list", focused: true)])))
        }
    }
}
