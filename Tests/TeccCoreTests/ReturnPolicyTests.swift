import CoreGraphics
import Testing
@testable import TeccCore

// Return, and all that does the same, asks only where it can send, buy or press something risky.

private let notes = Place(bundleID: "com.apple.Notes", app: "Notes")
private let safari = Place(bundleID: "com.apple.Safari", app: "Safari")
private let finder = Place(bundleID: "com.apple.finder", app: "Finder")
private let mail = Place(bundleID: "com.apple.mail", app: "Mail")
private let checkout = Place(bundleID: "com.apple.Safari", app: "Safari", title: "Checkout")
private let chats = [
    "com.apple.MobileSMS", "com.tinyspeck.slackmacgap", "com.hnc.Discord", "net.whatsapp.WhatsApp", "desktop.WhatsApp",
    "ru.keepcoder.Telegram", "org.telegram.desktop", "com.tdesktop.Telegram", "com.microsoft.teams2", "com.microsoft.teams",
    "org.whispersystems.signal-desktop",
].map { Place(bundleID: $0, app: "Chat") }

private func control(
    _ name: String, ref: String = "1", role: String = "button", protected: Bool = false, enabled: Bool = true, focused: Bool = false
) -> Control {
    Control(ref: ref, role: role, name: name, actions: [], bounds: nil, protected: protected, enabled: enabled, focused: focused)
}
private func field(_ name: String, _ role: String = "textbox") -> Control { control(name, role: role, focused: true) }

private func judge(_ action: MacAction, in place: Place, _ controls: [Control], target: Control? = nil) -> Verdict {
    RiskPolicy().judge(action, target: target, state: ScreenState(
        stateID: "s", bundleID: place.bundleID, appName: place.app, windowTitle: place.title, controls: controls
    ), modelSaysRisky: false)
}
private func isAsk(_ verdict: Verdict) -> Bool { if case .ask = verdict { true } else { false } }

/// Every way to press Return, also by typing.
private let returns = [
    MacAction.key(["return"]), .key(["Enter "]), .key(["keypad_enter"]), .key(["\n"]), .key(["shift", "return"]), .key(["ctrl", "m"]),
    .key(["ctrl", "j"]), .type("hi\n"), .type("hi there\r\n"), .type("one\ntwo"), .type("a\u{2028}b"),
]

@Suite struct ReturnPolicyTests {
    // MARK: - Messages

    @Test(arguments: returns)
    func returnInAMessagingAppAsks(action: MacAction) {
        for place in chats {
            for controls in [[field("Message", "textarea")], [field("", "textarea")], [field("To")], []] {
                #expect(isAsk(judge(action, in: place, controls)))
            }
            for name in ["Search", "Search Slack", "Search…", "Search or start a new chat"] {
                #expect(judge(action, in: place, [field(name)]) == .allow)
            }
            #expect(isAsk(judge(action, in: place, [field("Search or send a message")])))
        }
    }

    @Test(arguments: returns)
    func returnInMailAsksOutsideTheText(action: MacAction) {
        for place in [mail, Place(bundleID: "com.microsoft.Outlook", app: "Outlook")] {
            #expect(judge(action, in: place, [field("", "textarea")]) == .allow)
            #expect(judge(action, in: place, [field("Message body", "web_area")]) == .allow)
            #expect(judge(action, in: place, [field("Search")]) == .allow)
            #expect(isAsk(judge(action, in: place, [field("", "web_area"), field("Subject")])))
            #expect(isAsk(judge(action, in: place, [field("Subject")])))
            #expect(isAsk(judge(action, in: place, [])))
        }
    }

    @Test(arguments: ["Message", "Message #general", "iMessage", "Write a reply…", "Add a comment", "Chat with Bob", "Message search"])
    func returnInAFieldForMessagesAsks(name: String) {
        for role in ["textbox", "textarea", "combobox"] {
            for action in returns { #expect(isAsk(judge(action, in: safari, [field(name, role)]))) }
        }
        #expect(judge(.type("hi there"), in: safari, [field(name)]) == .allow)
    }

    @Test(arguments: [
        "Search", "Smart Search Field", "Address and search bar", "Search with Google or enter address", "Search messages",
        "Search or start a new chat", "Name", "Email address", "Write a post", "Message Body", "Commentary", "",
    ])
    func returnInAnotherFieldIsAllowed(name: String) {
        for role in ["textbox", "textarea", "combobox"] {
            for action in returns { #expect(judge(action, in: safari, [field(name, role)]) == .allow) }
        }
    }

    @Test(arguments: ["WhatsApp", "(2) Messenger", "Discord | #general", "Messages / X", "Messaging | LinkedIn", "general - Acme - Slack"])
    func returnOnAMessagingSiteAsksWhenTheFieldIsUnknown(title: String) {
        let site = Place(bundleID: "com.google.Chrome", app: "Chrome", title: title)
        for action in returns {
            for controls in [[], [field("", "web_area")], [field("", "textbox")]] { #expect(isAsk(judge(action, in: site, controls))) }
            #expect(judge(action, in: site, [field("Search")]) == .allow)
            #expect(judge(action, in: site, [field("Address and search bar")]) == .allow)
            #expect(judge(action, in: safari, []) == .allow)
        }
    }

    // MARK: - Payment pages

    @Test(arguments: ["Checkout", "Check out - Shop", "PAYMENT details", "Payments"])
    func returnOnAPaymentPageAsks(title: String) {
        let place = Place(bundleID: "com.apple.Safari", app: "Safari", title: title)
        for action in returns {
            for controls in [[field("Card number")], [control("Continue", focused: true)], []] {
                #expect(isAsk(judge(action, in: place, controls)))
            }
            // To leave the page.
            #expect(judge(action, in: place, [field("Address and search bar")]) == .allow)
        }
        #expect(judge(.key(["space"]), in: place, [control("Continue", focused: true)]) == .allow)
        #expect(judge(.type("a b"), in: place, [field("Name")]) == .allow)
    }

    // MARK: - Buttons that Return presses

    @Test(arguments: returns)
    func returnOnARiskyButtonAsks(action: MacAction) {
        let delete = control("Delete", ref: "2"), selected = control("Delete", ref: "2", focused: true)
        #expect(isAsk(judge(action, in: safari, [selected])))
        #expect(isAsk(judge(action, in: safari, [], target: delete)))
        // The default button.
        for other in [field("Name"), field("Search"), control("Cancel", focused: true)] {
            #expect(isAsk(judge(action, in: safari, [other, delete])))
        }
        #expect(isAsk(judge(action, in: safari, [delete])))
        #expect(isAsk(judge(action, in: notes, [field("Body", "textarea"), selected])))
        for role in ["sheet", "dialog"] {
            #expect(isAsk(judge(action, in: notes, [field("Body", "textarea"), control("", ref: "3", role: role), delete])))
        }
    }

    @Test(arguments: returns)
    func returnWithoutARiskyButtonIsAllowed(action: MacAction) {
        #expect(judge(action, in: safari, [control("Continue", focused: true)]) == .allow)
        #expect(judge(action, in: safari, [control("Cancel"), field("Name")]) == .allow)
        #expect(judge(action, in: safari, [field("Name"), control("Delete", ref: "2", enabled: false)]) == .allow)
        #expect(judge(action, in: safari, [field("Name"), control("Delete", ref: "2", role: "text")]) == .allow)
        // In a text area it adds a line.
        #expect(judge(action, in: notes, [field("Body", "textarea"), control("Delete", ref: "2")]) == .allow)
        // The end of renaming a file, and opening one.
        #expect(judge(action, in: finder, [field("old name.txt")]) == .allow)
        #expect(judge(action, in: finder, [field("report", "row")]) == .allow)
    }

    /// Return saves there.
    @Test(arguments: returns)
    func dontSaveIsNotTheDefaultButton(action: MacAction) {
        let sheet = control("", ref: "3", role: "sheet"), save = control("Save", ref: "4")
        for name in ["Don't Save", "Don’t Save"] {
            for other in [field("Save As"), field("Body", "textarea"), control("Cancel", focused: true)] {
                #expect(judge(action, in: notes, [sheet, other, control(name, ref: "2"), save]) == .allow)
                #expect(isAsk(judge(action, in: notes, [sheet, other, control(name, ref: "2"), control("Replace", ref: "5")])))
            }
            #expect(isAsk(judge(action, in: notes, [sheet, control(name, focused: true), save])))
        }
    }

    // MARK: - Setting a field's text

    @Test func aLineBreakThatIsSetFollowsTheFieldItIsSetIn() {
        let message = control("Message", role: "textbox"), name = control("Name", ref: "2", role: "textbox", focused: true)
        #expect(isAsk(judge(.setText(ref: "1", text: "a\n"), in: safari, [message, name], target: message)))
        #expect(judge(.setText(ref: "1", text: "a b"), in: safari, [message, name], target: message) == .allow)
        #expect(judge(.setText(ref: "2", text: "a\n"), in: safari, [message, name], target: name) == .allow)
    }

    // MARK: - Reasons

    @Test func reasonsSayWhatReturnDoes() {
        #expect(judge(.key(["return"]), in: chats[0], []) == .ask(reason: "Return in Chat can send a message."))
        #expect(judge(.key(["ctrl", "m"]), in: chats[0], [])
            == .ask(reason: "Control-M, which acts as Return, in Chat can send a message."))
        #expect(judge(.key(["return"]), in: checkout, []) == .ask(reason: "Return on a payment page in Safari can buy something."))
    }
}

@Test func dontSaveAsksOnceItIsKnownToBeTheDefault() {
    let place = Place(bundleID: "com.apple.TextEdit", app: "TextEdit")
    for isDefault in [false, true] {
        let button = Control(
            ref: "1", role: "button", name: "Don't Save", actions: [], bounds: nil, protected: false, enabled: true,
            focused: false, isDefault: isDefault)
        let verdict = judge(.key(["return"]), in: place, [Control(
            ref: "2", role: "sheet", name: "", actions: [], bounds: nil, protected: false, enabled: true, focused: false), button])
        #expect((verdict != .allow) == isDefault)
    }
}
