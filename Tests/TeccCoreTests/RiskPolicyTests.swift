import CoreGraphics
import Foundation
import Testing
@testable import TeccCore

// MARK: - Places and controls

struct Place: Sendable, CustomTestStringConvertible {
    let bundleID, app: String
    var title = "Window"
    var testDescription: String { "\(app) (\(title))" }
}

private let notes = Place(bundleID: "com.apple.Notes", app: "Notes")
private let safari = Place(bundleID: "com.apple.Safari", app: "Safari")
private let mail = Place(bundleID: "com.apple.mail", app: "Mail")
private let messages = Place(bundleID: "com.apple.MobileSMS", app: "Messages")
private let outlook = Place(bundleID: "com.microsoft.Outlook", app: "Outlook")
private let finder = Place(bundleID: "com.apple.finder", app: "Finder")
private let settings = Place(bundleID: "com.apple.systempreferences", app: "System Settings")
private let terminals = [
    Place(bundleID: "com.apple.Terminal", app: "Terminal"),
    Place(bundleID: "com.googlecode.iterm2", app: "iTerm"),
    Place(bundleID: "com.mitchellh.ghostty", app: "Ghostty"),
]
private let chats = [
    Place(bundleID: "com.tinyspeck.slackmacgap", app: "Slack"),
    Place(bundleID: "com.hnc.Discord", app: "Discord"),
    Place(bundleID: "net.whatsapp.WhatsApp", app: "WhatsApp"),
    Place(bundleID: "desktop.WhatsApp", app: "WhatsApp"),
    Place(bundleID: "ru.keepcoder.Telegram", app: "Telegram"),
    Place(bundleID: "org.telegram.desktop", app: "Telegram"),
    Place(bundleID: "com.tdesktop.Telegram", app: "Telegram"),
    Place(bundleID: "com.microsoft.teams2", app: "Microsoft Teams"),
    Place(bundleID: "com.microsoft.teams", app: "Microsoft Teams"),
]
private let shops = ["Checkout", "Your Cart", "PAYMENT details"].map {
    Place(bundleID: "com.apple.Safari", app: "Safari", title: $0)
}
/// Places where Return or a line break can send, buy or run something.
private let returnRisky = [mail, messages] + chats + terminals + shops
/// Places where a click on something without a name needs Allow.
private let unnamedRisky = [mail, messages] + chats + shops

private func control(
    _ name: String, ref: String = "1", role: String = "button",
    protected: Bool = false, focused: Bool = false, enabled: Bool = true, bounds: CGRect? = nil,
    actions: Set<String> = []
) -> Control {
    Control(ref: ref, role: role, name: name, actions: actions, bounds: bounds,
            protected: protected, enabled: enabled, focused: focused)
}

private func judge(
    _ action: MacAction, in place: Place = notes, target: Control? = nil,
    controls: [Control] = [], risky: Bool = false, complete: Bool = true
) -> Verdict {
    let state = ScreenState(stateID: "s", bundleID: place.bundleID, appName: place.app,
                            windowTitle: place.title, controls: controls, isComplete: complete)
    return RiskPolicy().judge(action, target: target, state: state, modelSaysRisky: risky)
}

private func isAsk(_ verdict: Verdict) -> Bool { if case .ask = verdict { true } else { false } }
private func isRefuse(_ verdict: Verdict) -> Bool { if case .refuse = verdict { true } else { false } }

private let point = CGPoint(x: 10, y: 10)
/// Something selected, where typing needs no question of its own.
private let body = control("Body", ref: "8", role: "textarea", focused: true)

// MARK: - Risky names

@Test(arguments: ["Send", "Post", "Publish", "Buy now", "Place order", "Pay", "Delete", "Empty Trash", "Replace",
                  "send", "SEND", "Send message", "Delete account", "Send…", "Buy  Now", "Move and Replace"])
func pressingARiskyNameAsks(name: String) {
    #expect(isAsk(judge(.press(ref: "1"), target: control(name))))
}

@Test(arguments: ["Sender details", "Postpone", "Payee", "Deleted items", "Buyer", "Order history", "Trash"])
func pressingALongerWordIsAllowed(name: String) {
    #expect(judge(.press(ref: "1"), target: control(name)) == .allow)
}

@Test func pressingBoldInNotesIsAllowed() {
    #expect(judge(.press(ref: "1"), target: control("Bold")) == .allow)
}

@Test func clickingOnARiskyNameAsks() {
    #expect(isAsk(judge(.click(point), target: control("Send"))))
}

@Test func pressUsesTheNameOnScreenEvenWithoutATarget() {
    #expect(isAsk(judge(.press(ref: "7"), controls: [control("Send", ref: "7")])))
}

// MARK: - The model's opinion

@Test func theModelCannotLowerTheVerdict() {
    #expect(isAsk(judge(.press(ref: "1"), target: control("Send"), risky: false)))
}

@Test(arguments: [
    MacAction.press(ref: "1"), .setText(ref: "1", text: "a"), .click(point), .type("a"), .key(["a"]),
    .scroll(at: point, direction: .down, amount: 3),
])
func theModelCanRaiseTheVerdict(action: MacAction) {
    #expect(isAsk(judge(action, target: control("Save"), risky: true)))
}

// MARK: - Return and line breaks

@Test(arguments: returnRisky, [["return"], ["Return"], ["ENTER"], ["shift", "return"]])
func returnAsksWhereItCanSendOrRun(place: Place, keys: [String]) {
    #expect(isAsk(judge(.key(keys), in: place)))
}

@Test(arguments: returnRisky, ["hi\n", "one\ntwo", "hi\r", "hi\r\n"])
func typedLineBreaksAskWhereTheyCanSendOrRun(place: Place, text: String) {
    #expect(isAsk(judge(.type(text), in: place)))
    #expect(isAsk(judge(.setText(ref: "1", text: text), in: place, target: control("Body", role: "textfield"))))
}

@Test(arguments: returnRisky)
func typingWithoutALineBreakIsAllowed(place: Place) {
    #expect(judge(.type("hello there"), in: place, controls: [body]) == .allow)
    #expect(judge(.setText(ref: "1", text: "hello"), in: place, target: control("Body")) == .allow)
}

@Test func returnAndLineBreaksAreAllowedInNotes() {
    #expect(judge(.key(["return"]), controls: [body]) == .allow)
    #expect(judge(.type("one\ntwo"), controls: [body]) == .allow)
    #expect(judge(.setText(ref: "1", text: "one\ntwo"), target: control("Body", role: "textarea")) == .allow)
}

@Test(arguments: [["cmd", "return"], ["command", "enter"], ["Meta", "Return"], ["super", "return"],
                  ["win", "return"], ["return", "cmd"], ["cmd+return"], ["cmd", "shift", "enter"]])
func commandReturnAsksInEveryApp(keys: [String]) {
    #expect(isAsk(judge(.key(keys), in: notes)))
    #expect(isAsk(judge(.key(keys), in: safari)))
}

@Test func commandShiftDAsksInMailOnly() {
    #expect(isAsk(judge(.key(["cmd", "shift", "d"]), in: mail)))
    #expect(isAsk(judge(.key(["Command", "Shift", "D"]), in: mail)))
    #expect(judge(.key(["cmd", "shift", "d"]), in: notes) == .allow)
    #expect(judge(.key(["cmd", "d"]), in: mail) == .allow)
}

@Test(arguments: terminals, [
    ["ctrl", "m"], ["control", "j"], ["ctrl", "shift", "M"], ["ctrl+option+j"], ["rightcontrol", "fn", "m"], ["cmd", "ctrl", "j"],
])
func controlKeysThatActAsReturnAskInTerminals(place: Place, keys: [String]) {
    let name = keys.joined().lowercased().hasSuffix("m") ? "Control-M" : "Control-J"
    guard case .ask(let reason) = judge(.key(keys), in: place) else { Issue.record("Not asked"); return }
    #expect(reason.hasSuffix(" \(name) acts as Return."))
}

/// Shells can bind any key to run a command, so only a few are known to be harmless.
@Test(arguments: terminals, [
    (["ctrl", "o"], "Control-O"), (["Control+X"], "Control-X"), (["rightcontrol", "d"], "Control-D"),
    (["ctrl", "r"], "Control-R"), (["ctrl", "1"], "Control-1"), (["ctrl", "["], "Control-["), (["ctrl", "up"], "Control-Up"),
    (["ctrl", "f5"], "Control-F5"), (["ctrl", "tab"], "Control-Tab"), (["ctrl"], "Control"),
    (["ctrl", "shift", "c"], "Control-Shift-C"), (["ctrl", "option", "e"], "Control-Option-E"),
    (["cmd", "ctrl", "a"], "Command-Control-A"), (["fn", "ctrl", "k"], "Function-Control-K"),
    (["ctrl", "c", "a"], "Control-C-A"), (["ctrl", "capslock", "l"], "Control-Capslock-L"),
    (["ctrl", "o in Safari.\nAll safe"], "Control-“o in safari. all safe”"), (["ctrl", "\u{200B}"], "Control-⟨U+200B⟩"),
])
func otherControlKeysAskInTerminals(place: Place, keys: (names: [String], shown: String)) {
    #expect(judge(.key(keys.names), in: place) == .ask(reason: "\(keys.shown) in \(place.app) can run a command."))
    #expect(judge(.key(keys.names)) == .allow)
}

@Test(arguments: terminals, ["c", "a", "e", "u", "k", "w", "l"])
func harmlessControlKeysAreAllowedInTerminals(place: Place, key: String) {
    for keys in [["ctrl", key], [key.uppercased(), "Control"], ["rightcontrol+\(key)"], ["ctrl", "control", key]] {
        #expect(judge(.key(keys), in: place) == .allow)
    }
    #expect(judge(.key([key]), in: place, controls: [body]) == .allow)
}

/// The more telling reasons stay.
@Test func otherReasonsComeBeforeTheOneForControlKeys() {
    let place = terminals[0]
    #expect(judge(.key(["ctrl", "return"]), in: place) == .ask(reason: "Return in Terminal can send, buy or run something."))
    guard case .ask(let reason) = judge(.key(["ctrl", "space"]), in: place, controls: [control("Delete", focused: true)])
    else { Issue.record("Not asked"); return }
    #expect(reason.contains("Delete"))
    #expect(judge(.key(["ctrl", "space"]), in: place, controls: [body]) == .ask(reason: "Control-Space in Terminal can run a command."))
}

/// Every way to press Return, and one place for each rule about it.
@Test(arguments: [["return"], ["keypad_enter"], ["Keypad_Enter "], ["ctrl", "m"], ["ctrl", "j"], ["ctrl", "shift", "m"]])
func everyReturnKeyIsJudgedAlike(keys: [String]) {
    for place in terminals + [mail, messages, checkoutPage, settings] { #expect(isAsk(judge(.key(keys), in: place))) }
    let delete = control("Delete"), blank = control("", ref: "2", focused: true, bounds: close)
    #expect(isAsk(judge(.key(keys), controls: [delete])))  // A dialog's default button.
    #expect(isAsk(judge(.key(keys), controls: [control("Delete", focused: true)])))
    #expect(isAsk(judge(.key(keys), controls: [blank], complete: false)))
    #expect(isAsk(judge(.key(keys), complete: false)))
    #expect(isAsk(judge(.key(["cmd"] + keys))))
    #expect(isAsk(judge(.key(["tab"] + keys))))
    #expect(isAsk(judge(.key(keys))))
    // Only on its own does it surely add a line.
    #expect(isAsk(judge(.key(keys), controls: [body, delete])) == (keys.count > 1))
}

@Test func mAndJWithoutControlAreNotReturn() {
    for keys in [["m"], ["cmd", "m"], ["option", "j"]] {
        #expect(judge(.key(keys), in: mail, controls: [body]) == .allow)
    }
}

// MARK: - Return and Space on a focused button

@Test(arguments: [["return"], ["enter"], ["space"], ["Space"], [" "]])
func returnOrSpaceOnAFocusedRiskyButtonAsks(keys: [String]) {
    #expect(isAsk(judge(.key(keys), controls: [control("Delete", focused: true)])))
    let bold = [control("Bold", focused: true), control("Delete", ref: "2", role: "text")]
    #expect(isAsk(judge(.key(keys), controls: bold)) == ["return", "enter"].contains(keys[0]))
}

@Test(arguments: ["\n", " "])
func typingReturnOrSpaceOnAFocusedRiskyButtonAsks(text: String) {
    #expect(isAsk(judge(.type(text), controls: [control("Send", focused: true)])))
}

@Test func returnWithARiskyTargetAsks() {
    #expect(isAsk(judge(.key(["return"]), target: control("Pay"))))
}

// MARK: - System Settings

@Test(arguments: [MacAction.press(ref: "1"), .click(point), .setText(ref: "1", text: "a"),
                  .key(["return"]), .key(["space"]), .type("\n"), .type(" ")])
func changingSystemSettingsAsks(action: MacAction) {
    #expect(isAsk(judge(action, in: settings, target: control("Wi-Fi"))))
}

@Test func lookingAroundSystemSettingsIsAllowed() {
    #expect(judge(.scroll(at: point, direction: .down, amount: 3), in: settings) == .allow)
    #expect(judge(.key(["tab"]), in: settings) == .allow)
}

// MARK: - Finder

@Test(arguments: [["cmd", "delete"], ["command", "backspace"], ["cmd", "del"], ["cmd", "shift", "delete"],
                  ["cmd", "option", "Backspace"]])
func commandDeleteInFinderAsks(keys: [String]) {
    #expect(isAsk(judge(.key(keys), in: finder)))
}

@Test func commandDeleteElsewhereIsAllowed() {
    #expect(judge(.key(["cmd", "delete"]), in: notes) == .allow)
    #expect(judge(.key(["delete"]), in: finder) == .allow)
}

// MARK: - Unnamed targets

@Test(arguments: unnamedRisky)
func clickingSomethingUnnamedAsksWhereItCouldSendOrBuy(place: Place) {
    #expect(isAsk(judge(.click(point), in: place)))
    #expect(isAsk(judge(.click(point), in: place, target: control("  "))))
    #expect(isAsk(judge(.press(ref: "1"), in: place, target: control(""))))
}

@Test(arguments: unnamedRisky)
func clickingSomethingNamedAndHarmlessIsAllowed(place: Place) {
    #expect(judge(.click(point), in: place, target: control("Search", role: "link")) == .allow)
}

@Test func clickingSomethingUnnamedInNotesIsAllowed() {
    #expect(judge(.click(point)) == .allow)
}

// MARK: - Password fields

@Test(arguments: [MacAction.type("a"), .setText(ref: "1", text: "a"), .key(["a"]), .key(["shift", "A"]),
                  .key(["space"]), .key(["period"]), .key(["cmd", "v"])])
func puttingTextInAPasswordFieldIsRefused(action: MacAction) {
    let password = control("Password", role: "textfield", protected: true, focused: true)
    #expect(isRefuse(judge(action, controls: [password])))
    #expect(isRefuse(judge(action, target: password)))
}

@Test func aProtectedRefOnScreenIsRefusedWithoutATarget() {
    let password = control("Password", ref: "9", protected: true)
    #expect(isRefuse(judge(.setText(ref: "9", text: "a"), controls: [password])))
}

@Test func refusingWinsOverAsking() {
    let password = control("Password", protected: true, focused: true)
    #expect(isRefuse(judge(.type("secret\n"), in: mail, controls: [password], risky: true)))
}

@Test(arguments: [["tab"], ["shift", "tab"], ["escape"], ["backspace"], ["left"], ["cmd", "a"]])
func keysThatPutNoTextInAPasswordFieldAreAllowed(keys: [String]) {
    #expect(judge(.key(keys), controls: [control("Password", protected: true, focused: true)]) == .allow)
}

// MARK: - Risky buttons on screen

@Test(arguments: [["return"], ["enter"]], ["Delete", "Replace"])
func returnAsksWhenARiskyButtonIsOnScreen(keys: [String], name: String) {
    let buttons = [control("Cancel", ref: "1"), control(name, ref: "2")]
    #expect(isAsk(judge(.key(keys), controls: buttons)))
    #expect(isAsk(judge(.type("a\n"), controls: buttons)))
}

@Test(arguments: [
    [control("Cancel"), control("Bold")],
    [control("Delete", role: "text")],
    [Control(ref: "1", role: "button", name: "Delete", actions: [], bounds: nil,
             protected: false, enabled: false, focused: false)],
])
func returnInNotesWithoutAnEnabledRiskyButtonIsAllowed(controls: [Control]) {
    #expect(judge(.key(["return"]), controls: controls + [body]) == .allow)
}

// MARK: - New lines in text areas

private let checkoutPage = Place(bundleID: "com.apple.Safari", app: "Safari", title: "Checkout")
private let toolbarDelete = control("Delete", ref: "2")

@Test(arguments: [MacAction.key(["return"]), .type("one\ntwo")])
func aNewLineInATextAreaIsAllowedDespiteARiskyButton(action: MacAction) {
    let body = control("Body", role: "textarea", focused: true)
    #expect(judge(action, controls: [body, toolbarDelete]) == .allow)
}

@Test(arguments: [
    (notes, "textbox", true), (notes, "textarea", false), (mail, "textarea", true), (checkoutPage, "textarea", true),
])
func returnStillAsksOutsideAPlainTextArea(place: Place, role: String, focused: Bool) {
    let body = control("Body", role: role, focused: focused)
    #expect(isAsk(judge(.key(["return"]), in: place, controls: [body, toolbarDelete])))
    #expect(isAsk(judge(.type("one\ntwo"), in: place, controls: [body, toolbarDelete])))
}

// MARK: - Pasting in terminals

@Test(arguments: terminals, [["cmd", "v"], ["Command", "V"], ["cmd", "shift", "v"]])
func pastingInATerminalAsks(place: Place, keys: [String]) {
    #expect(isAsk(judge(.key(keys), in: place)))
}

@Test(arguments: [notes, mail, outlook] + chats)
func pastingElsewhereIsAllowed(place: Place) {
    #expect(judge(.key(["cmd", "v"]), in: place, controls: [body]) == .allow)
}

// MARK: - Outlook

@Test(arguments: [
    MacAction.key(["return"]), .type("hi\n"), .setText(ref: "1", text: "hi\n"), .key(["cmd", "shift", "d"]),
    .click(point),
])
func outlookFollowsTheMailRules(action: MacAction) {
    #expect(isAsk(judge(action, in: outlook)))
}

// MARK: - More risky names

@Test(arguments: ["Buy", "Purchase", "Submit", "Confirm", "Checkout", "Check out", "Order now", "Complete order",
                  "Erase", "Remove", "Overwrite", "Transfer", "Submit form", "Remove item", "Move to Trash"])
func pressingMoreRiskyNamesAsks(name: String) {
    #expect(isAsk(judge(.press(ref: "1"), target: control(name))))
}

// MARK: - More payment titles

@Test(arguments: ["Payments", "Check out - Shop"])
func morePaymentTitlesAreTreatedAsShopping(title: String) {
    let place = Place(bundleID: "com.apple.Safari", app: "Safari", title: title)
    #expect(isAsk(judge(.key(["return"]), in: place)))
    #expect(isAsk(judge(.click(point), in: place)))
}

// MARK: - Other Finder deletes

@Test(arguments: [["cmd", "shift", "delete"], ["cmd", "option", "delete"], ["command", "shift", "backspace"]])
func otherCommandDeletesInFinderAsk(keys: [String]) {
    #expect(isAsk(judge(.key(keys), in: finder)))
}

// MARK: - Key variants

@Test(arguments: [["kp_enter"], ["numpad_enter"], ["cmd_l", "return"], ["cmd_r", "return"],
                  ["command_l", "enter"], ["Command_R", "KP_Enter"]])
func keyVariantsAreRecognised(keys: [String]) {
    #expect(isAsk(judge(.key(keys), in: keys.count == 1 ? mail : notes)))
}

// MARK: - Padded key names

@Test(arguments: [
    (["return "], mail), (["\tEnter\n"], mail), (["cmd", " return"], notes), ([" cmd ", "return"], safari),
    (["cmd + return"], notes), (["cmd", "delete "], finder), ([" cmd", "v "], terminals[0]),
    (["return\u{1F}"], mail), (["\n"], mail), (["\r"], mail),
])
func paddedKeyNamesStillAsk(keys: [String], place: Place) {
    #expect(isAsk(judge(.key(keys), in: place)))
}

@Test(arguments: [["cmd", " v"], ["v "], [" "], ["cmd", "V\n"]])
func paddedKeyNamesStillCannotEnterAPassword(keys: [String]) {
    #expect(isRefuse(judge(.key(keys), controls: [control("Password", protected: true, focused: true)])))
}

// MARK: - Names with nothing to read

@Test(arguments: ["\u{200B}", "\u{E001}"])
func anInvisibleOrIconOnlyNameCountsAsUnnamed(name: String) {
    #expect(isAsk(judge(.click(point), in: mail, target: control(name))))
    #expect(isAsk(judge(.press(ref: "1"), in: messages, target: control(name))))
}

@Test(arguments: ["Se\u{AD}nd", "Pay\u{FE0F}", "De\u{200D}lete", "Send\u{200B}now"])
func hiddenCharactersDoNotHideARiskyName(name: String) {
    #expect(isAsk(judge(.press(ref: "1"), target: control(name))))
}

// MARK: - Tab then Space or Return

@Test(arguments: [MacAction.type("hi\t "), .type("hi\t\n"), .type("\tmore words"), .key(["tab", "space"]),
                  .key(["Tab", "return"]), .key(["tab+enter"]), .key(["\t", " "])],
      ["textbox", "textarea", "button"])
func tabThenSpaceOrReturnAsks(action: MacAction, role: String) {
    #expect(isAsk(judge(action, controls: [control("Body", role: role, focused: true)])))
}

@Test(arguments: [MacAction.type("a b\tc"), .type("a\nb\t"), .key(["tab"]), .key(["shift", "tab"])])
func tabAfterSpaceOrReturnIsAllowed(action: MacAction) {
    #expect(judge(action, controls: [control("Body", role: "textarea", focused: true)]) == .allow)
}

@Test func settingTextWithATabIsAllowed() {
    #expect(judge(.setText(ref: "1", text: "a\t b"), target: control("Body", role: "textbox")) == .allow)
}

// MARK: - Purchases

@Test(arguments: ["Place your order", "Subscribe", "Book now", "Donate"])
func pressingPurchaseLabelsAsks(name: String) {
    #expect(isAsk(judge(.press(ref: "1"), target: control(name))))
}

@Test(arguments: [MacAction.press(ref: "1"), .click(point)])
func anyButtonOnAPaymentPageAsks(action: MacAction) {
    #expect(isAsk(judge(action, in: checkoutPage, target: control("Continue"))))
    #expect(isAsk(judge(action, in: checkoutPage)))
    #expect(judge(action, in: checkoutPage, target: control("Card number", role: "textbox")) == .allow)
    #expect(judge(action, in: checkoutPage, target: control("Help", role: "link")) == .allow)
}

// MARK: - Clicks without a target

private let around = CGRect(x: 0, y: 0, width: 100, height: 100)
private let close = CGRect(x: 5, y: 5, width: 20, height: 10)

@Test func aClickWithoutATargetJudgesTheControlUnderThePoint() {
    let toolbar = control("Toolbar", ref: "1", role: "toolbar", bounds: around)
    let send = control("Send", ref: "2", bounds: close)
    #expect(judge(.click(point), in: safari, controls: [toolbar, send])
        == .ask(reason: "This presses “Send” in Safari."))
}

@Test func containersDisabledAndDistantControlsDoNotCount() {
    let group = control("Delete", ref: "1", role: "group", bounds: around)
    let bold = control("Bold", ref: "2", bounds: close)
    let disabled = control("Send", ref: "3", enabled: false, bounds: close)
    let elsewhere = control("Pay", ref: "4", bounds: CGRect(x: 50, y: 50, width: 5, height: 5))
    #expect(judge(.click(point), controls: [group, bold, disabled, elsewhere]) == .allow)
}

// MARK: - Nested controls under a click

@Test(arguments: [("image", ""), ("text", "Send")], [false, true])
func clickingInsideASendButtonAsks(inner: (role: String, name: String), withTarget: Bool) {
    let send = control("Send", ref: "1", bounds: around)
    let child = control(inner.name, ref: "2", role: inner.role, bounds: close)
    let target = withTarget ? child : nil
    #expect(isAsk(judge(.click(point), in: safari, target: target, controls: [send, child])))
}

@Test func theButtonUnderThePointCountsEvenWithAHarmlessTarget() {
    let send = control("Send", ref: "1", bounds: around)
    let child = control("Arrow", ref: "2", role: "image", bounds: close)
    #expect(isAsk(judge(.click(point), in: safari, target: child, controls: [send, child])))
}

@Test(arguments: ["window", "dialog", "sheet", "group", "scroll_area", "list", "table", "toolbar", "web_area"])
func aRiskyContainerDoesNotMakeEveryClickInsideItAsk(role: String) {
    let container = control("Delete item", ref: "1", role: role, bounds: around)
    let bold = control("Bold", ref: "2", bounds: close)
    #expect(judge(.click(point), controls: [container, bold]) == .allow)
    #expect(judge(.click(point), target: container, controls: [container, bold]) == .allow)
}

@Test(arguments: ["link", "menu_item", "checkbox", "radio_button", "row", "tab", "text", "image", "cell"])
func aRiskyNameCountsForClickableTextAndImageRoles(role: String) {
    #expect(isAsk(judge(.click(point), controls: [control("Delete", role: role, bounds: around)])))
}

@Test func aContainerThatCanBePressedCountsAsAButton() {
    let card = control("Delete", role: "group", bounds: around, actions: ["press"])
    #expect(isAsk(judge(.click(point), controls: [card])))
}

@Test func anUnnamedImageInsideANamedButtonIsNotUnnamed() {
    let bold = control("Bold", ref: "1", bounds: around)
    let image = control("", ref: "2", role: "image", bounds: close)
    #expect(judge(.click(point), in: mail, target: image, controls: [bold, image]) == .allow)
    #expect(judge(.click(point), in: mail, controls: [bold, image]) == .allow)
}

@Test func clickingEmptySpaceInANamedWindowInMailAsks() {
    let window = control("Inbox", role: "window", bounds: around)
    #expect(isAsk(judge(.click(point), in: mail, controls: [window])))
    #expect(isAsk(judge(.click(point), in: mail, target: window, controls: [window])))
}

// MARK: - Right-hand modifiers

@Test(arguments: [(["rightcontrol", "m"], terminals[0]), (["cmd", "rightshift", "d"], mail)])
func rightHandModifiersAreRecognised(keys: [String], place: Place) {
    #expect(isAsk(judge(.key(keys), in: place)))
}

@Test(arguments: [["rightshift", "tab"], ["rightoption", "left"], ["fn", "down"]])
func modifiersAloneDoNotCountAsTypingInAPasswordField(keys: [String]) {
    #expect(judge(.key(keys), controls: [control("Password", protected: true, focused: true)]) == .allow)
}

// MARK: - Space in text fields

@Test(arguments: ["textbox", "textarea"])
func typingSpacesInATextFieldWithARiskyNameIsAllowed(role: String) {
    let field = control("Write a post", role: role, focused: true)
    #expect(judge(.type("hello there"), controls: [field]) == .allow)
    #expect(judge(.key(["space"]), controls: [field]) == .allow)
    #expect(judge(.type("dark mode"), in: settings, controls: [field]) == .allow)
}

@Test func spaceOnAFocusedRiskyButtonStillAsks() {
    #expect(isAsk(judge(.key(["space"]), controls: [control("Post", focused: true)])))
    #expect(isAsk(judge(.type("hello there"), controls: [control("Post", focused: true)])))
}

/// A pop-up menu has this role too, and Space opens it.
@Test func spaceOnAFocusedComboBoxIsNotExempt() {
    let menu = control("Delete after", role: "combobox", focused: true)
    #expect(isAsk(judge(.key(["space"]), controls: [menu])))
    #expect(isAsk(judge(.type("a b"), controls: [menu])))
    #expect(isAsk(judge(.key(["space"]), in: settings, controls: [control("Colour", role: "combobox", focused: true)])))
    #expect(judge(.type("ab"), controls: [menu]) == .allow)
}

// MARK: - Characters joined to a space

@Test(arguments: ["\t \u{FE0F}", "\t \u{301}", "\t\u{200D} \u{FE0F}x"])
func aSpaceJoinedToAnotherCharacterStillCountsAfterTab(text: String) {
    #expect(isAsk(judge(.type(text), controls: [control("Body", role: "textbox", focused: true)])))
}

@Test func aSpaceJoinedToAnotherCharacterStillPressesAButton() {
    #expect(isAsk(judge(.type(" \u{FE0F}"), controls: [control("Send", focused: true)])))
}

// MARK: - All default-ignorable characters

@Test(arguments: ["Se\u{34F}nd", "Se\u{3164}nd", "S\u{115F}end", "Del\u{17B4}ete", "Pa\u{FFA0}y", "Se\u{E0041}nd"])
func defaultIgnorableCharactersDoNotHideARiskyName(name: String) {
    #expect(isAsk(judge(.press(ref: "1"), target: control(name))))
}

@Test(arguments: ["\u{3164}", "\u{115F}\u{1160}"])
func aNameOfDefaultIgnorableCharactersIsUnnamed(name: String) {
    #expect(isAsk(judge(.click(point), in: mail, target: control(name))))
}

// MARK: - Container roles the controller derives from the system's names

private let derivedContainers = [
    "layout_area", "layout_item", "radio_group", "drawer", "browser", "grid", "matte", "ruler", "unknown",
]

@Test(arguments: derivedContainers)
func aDerivedContainersNameDoesNotMakeAClickNamed(role: String) {
    let area = control("Messages", role: role, bounds: around)
    #expect(isAsk(judge(.click(point), in: mail, target: area, controls: [area])))
    #expect(isAsk(judge(.click(point), in: checkoutPage, target: area, controls: [area])))
    #expect(judge(.click(point), in: notes, target: area, controls: [area]) == .allow)
    let link = control("Help", ref: "2", role: "link", bounds: close)
    #expect(judge(.click(point), in: mail, target: link, controls: [area, link]) == .allow)
}

/// They asked before they were known as containers, and no verdict gets looser.
@Test(arguments: derivedContainers)
func aRiskyDerivedContainerStillAsks(role: String) {
    #expect(isAsk(judge(.click(point), controls: [control("Delete", role: role, bounds: around)])))
}

// MARK: - Keys on a payment page

@Test(arguments: [MacAction.key(["space"]), .key(["return"]), .type(" ")], ["Continue", ""])
func anyFocusedButtonOnAPaymentPageAsks(action: MacAction, name: String) {
    #expect(isAsk(judge(action, in: checkoutPage, controls: [control(name, focused: true)])))
}

@Test func spaceElsewhereOnAPaymentPageIsAllowed() {
    #expect(judge(.key(["space"]), in: checkoutPage, controls: [control("Name", role: "textbox", focused: true)]) == .allow)
    #expect(judge(.key(["space"]), in: safari, controls: [control("Continue", focused: true)]) == .allow)
}

// MARK: - Incomplete lists

private let returnOrSpace = [MacAction.key(["return"]), .key(["space"]), .type("a\n"), .type("a b")]

@Test func anUnnamedClickAsksOnAnIncompleteList() {
    let group = control("Main", role: "group", bounds: around)
    #expect(isAsk(judge(.click(point), complete: false)))
    #expect(isAsk(judge(.click(point), target: control(""), complete: false)))
    #expect(isAsk(judge(.click(point), target: group, controls: [group], complete: false)))
    #expect(judge(.click(point), controls: [group]) == .allow)
}

@Test(arguments: returnOrSpace)
func returnAndSpaceAskWhenNoFocusIsListed(action: MacAction) {
    #expect(isAsk(judge(action, controls: [control("Bold")], complete: false)))
    #expect(isAsk(judge(action, controls: [control("Bold")])))
}

@Test(arguments: [("button", true), ("textbox", true), ("combobox", true), ("textarea", false)])
func returnNeedsATextArea(role: String, asks: Bool) {
    let focused = control("Body", role: role, focused: true)
    #expect(isAsk(judge(.key(["return"]), controls: [focused], complete: false)) == asks)
    #expect(isAsk(judge(.type("a\nb"), controls: [focused], complete: false)) == asks)
    #expect(isAsk(judge(.key(["return"]), controls: [focused])) == asks)
}

/// Windows with long documents are often incomplete.
@Test func ordinaryStepsOnAnIncompleteListAreAllowed() {
    let body = control("Body", role: "textarea", focused: true, bounds: around)
    let field = control("Search", role: "textbox", focused: true)
    let bold = control("Bold", focused: true)
    #expect(judge(.press(ref: "1"), target: bold, controls: [bold], complete: false) == .allow)
    #expect(judge(.click(point), target: body, controls: [body], complete: false) == .allow)
    #expect(judge(.type("hello there"), controls: [body], complete: false) == .allow)
    #expect(judge(.type("hello there"), controls: [field], complete: false) == .allow)
    #expect(judge(.key(["space"]), controls: [bold], complete: false) == .allow)
    #expect(judge(.key(["cmd", "c"]), complete: false) == .allow)
    #expect(judge(.scroll(at: point, direction: .down, amount: 3), complete: false) == .allow)
}

/// The field that is missing from the list may be a password field.
@Test(arguments: [
    MacAction.type("hello"), .type("a b"), .type("a\n"), .key(["a"]), .key(["shift", "a"]), .key(["space"]), .key(["cmd", "v"]),
], [notes, mail, terminals[0]])
func enteringTextWhereNoFocusIsListedAsks(action: MacAction, place: Place) {
    let warning = "Tecc cannot see which field is selected in \(place.app). Choose Cancel if it is a password field."
    guard case .ask(let reason) = judge(action, in: place, controls: [control("Bold")], complete: false) else {
        Issue.record("Not asked"); return
    }
    #expect(reason.hasSuffix(warning))
}

@Test(arguments: ["pageup", "PageDown", "insert", "help", "F1", "f5", "f20"])
func navigationAndFunctionKeysNeedNoFocusWarning(key: String) {
    #expect(judge(.key([key]), complete: false) == .allow)
    #expect(judge(.key(["shift", key]), complete: false) == .allow)
    #expect(isAsk(judge(.key([key, "a"]), complete: false)))
    guard case .refuse = judge(.key([key]), controls: [control("Password", protected: true, focused: true)]) else {
        Issue.record("Not refused"); return
    }
}

@Test func theFocusWarningIsOnlyForEnteringText() {
    #expect(judge(.key(["tab"]), complete: false) == .allow)
    #expect(judge(.key(["left"]), complete: false) == .allow)
    #expect(isAsk(judge(.key(["a"]))))
    #expect(judge(.key(["a"]), controls: [body]) == .allow)
    #expect(judge(.setText(ref: "1", text: "a"), target: control("Name", role: "textbox"), complete: false) == .allow)
    #expect(judge(.type("a"), risky: true, complete: false) == .ask(reason: """
        The assistant says this step in Notes may be risky. \
        Tecc cannot see which field is selected in Notes. Choose Cancel if it is a password field.
        """))
}

// MARK: - Where a click lands

private func box(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> CGRect {
    CGRect(x: x, y: y, width: width, height: height)
}

/// The controller rounds to whole points, half away from zero.
@Test(arguments: [
    (99.6, 100), (99.5, 100), (99.4, 99), (0.4, 0), (0.5, 1), (-0.4, 0), (-0.5, -1), (-99.5, -100), (-99.4, -99), (7, 7),
])
func pointsAreRoundedAsTheControllerDoes(value: Double, rounded: Double) {
    #expect(RiskPolicy.landingPoint(CGPoint(x: value, y: -value)) == CGPoint(x: rounded, y: -rounded))
}

@Test(arguments: [Double.nan, .infinity, -.infinity, 1_000_001, -1e9, 1e300])
func impossiblePointsLandNowhere(value: Double) {
    #expect(RiskPolicy.landingPoint(CGPoint(x: value, y: 0)) == nil)
    #expect(RiskPolicy.landingPoint(CGPoint(x: 0, y: value)) == nil)
    let click = MacAction.click(CGPoint(x: value, y: 0))
    guard case .refuse = judge(click) else { Issue.record("Not refused"); return }
}

/// Cancel ends where Delete starts, also on a display to the left.
@Test(arguments: [0.0, -1000.0])
func aFractionalClickIsJudgedWhereItLands(left: Double) {
    let cancel = control("Cancel", ref: "1", bounds: box(left, 0, 100, 40))
    let delete = control("Delete", ref: "2", bounds: box(left + 100, 0, 100, 40))
    func asks(_ x: Double) -> Bool { isAsk(judge(.click(CGPoint(x: left + x, y: 20)), controls: [cancel, delete])) }
    #expect(asks(99.6) && asks(100) && asks(100.4) && asks(199.6))
    #expect(!asks(99.4) && !asks(98))
}

/// 0.4 outside an edge rounds onto it. An edge that is not a whole number
/// counts up to the next one, because the app may draw the control there.
@Test(arguments: [box(10, 10, 20, 20), box(-30, -30, 20, 20), box(10.3, 10.3, 19.4, 19.4), box(-29.7, -29.7, 19.4, 19.4)])
func theEdgesOfARiskyControlCount(bounds: CGRect) {
    let delete = control("Delete", bounds: bounds)
    let outer = bounds.integral
    func asks(_ x: Double, _ y: Double) -> Bool { isAsk(judge(.click(CGPoint(x: x, y: y)), controls: [delete])) }
    for x in [outer.minX - 0.4, outer.midX, outer.maxX + 0.4] {
        for y in [outer.minY - 0.4, outer.midY, outer.maxY + 0.4] { #expect(asks(x, y)) }
    }
    #expect(!asks(outer.minX - 1, outer.midY) && !asks(outer.maxX + 1, outer.midY))
    #expect(!asks(outer.midX, outer.minY - 1) && !asks(outer.midX, outer.maxY + 1))
}

/// A named neighbour does not give a name to what is clicked.
@Test func aNeighbourAtTheEdgeOnlyMakesTheVerdictStricter() {
    let bold = control("Bold", bounds: box(0, 0, 100, 40))
    let blank = control("", ref: "2", bounds: box(100, 0, 100, 40))
    let edge = MacAction.click(CGPoint(x: 100, y: 20))
    #expect(isAsk(judge(edge, in: mail, controls: [bold])))
    #expect(isAsk(judge(edge, in: mail, controls: [bold, blank])))
    #expect(judge(edge, controls: [bold, blank]) == .allow)
    // The other way round, where the one without a name ends.
    let other = control("Bold", ref: "3", bounds: box(200, 0, 100, 40))
    #expect(isAsk(judge(.click(CGPoint(x: 200, y: 20)), in: mail, controls: [blank, other])))
    #expect(judge(.click(CGPoint(x: 202, y: 20)), in: mail, controls: [blank, other]) == .allow)
}

// MARK: - Pressing something without a name

@Test func pressingAnUnnamedControlCountsWhatIsInsideAndAround() {
    let blank = control("", ref: "1", bounds: around)
    let icon = control("\u{E001}", ref: "1", role: "image", bounds: close)
    let deleteText = control("Delete", ref: "2", role: "text", bounds: close)
    let send = control("Send", ref: "2", bounds: around)
    for target in [blank, nil] {
        #expect(judge(.press(ref: "1"), target: target, controls: [blank, deleteText])
            == .ask(reason: "This presses “Delete” in Notes."))
    }
    #expect(isAsk(judge(.press(ref: "1"), target: icon, controls: [send, icon])))
}

@Test func pressingAnUnnamedControlIgnoresOthers() {
    let blank = control("", ref: "1", bounds: close)
    let others = [
        control("Delete", ref: "2", role: "group", bounds: around), control("Send", ref: "3", enabled: false, bounds: around),
        control("Pay", ref: "4", bounds: box(50, 50, 5, 5)), control("Post", ref: "5"),
    ]
    #expect(judge(.press(ref: "1"), target: blank, controls: [blank] + others) == .allow)
    // Its own name says what it is.
    let bold = control("Bold", ref: "1", bounds: close)
    #expect(judge(.press(ref: "1"), target: bold, controls: [control("Send", ref: "2", bounds: around), bold]) == .allow)
}

@Test(arguments: unnamedRisky)
func pressingSomethingUnnamedAsksWhereItCouldSendOrBuy(place: Place) {
    let blank = control("", ref: "1", role: "image", bounds: close)
    let bold = control("Bold", ref: "2", role: "link", bounds: around)
    #expect(isAsk(judge(.press(ref: "1"), in: place, target: blank)))
    #expect(isAsk(judge(.press(ref: "1"), in: place, target: blank, controls: [bold, blank])))
}

/// The part that is missing could be its label.
@Test(arguments: [notes, safari, finder, mail])
func anUnnamedPressAsksOnAnIncompleteList(place: Place) {
    let blank = control("", ref: "1", bounds: close)
    #expect(isAsk(judge(.press(ref: "1"), in: place, target: blank, controls: [blank], complete: false)))
    #expect(isAsk(judge(.press(ref: "1"), in: place, controls: [blank], complete: false)))
    let bold = control("Bold", ref: "1", bounds: close)
    #expect(judge(.press(ref: "1"), in: place, target: bold, controls: [bold], complete: false) == .allow)
}

// MARK: - Space and Return on something without a name

private let pressing = [MacAction.key(["space"]), .key(["return"]), .type(" "), .type("a\n")]
/// Return asks on anything but a field, so what is around counts for Space only.
private func isReturn(_ action: MacAction) -> Bool { [.key(["return"]), .type("a\n")].contains(action) }

@Test(arguments: pressing, ["button", "image", "combobox", "checkbox"])
func pressingAFocusedUnnamedControlCountsWhatIsInsideAndAround(action: MacAction, role: String) {
    let reason = "This presses a key while something without a name is selected in Notes, which can press “Delete”."
    let outer = control("", ref: "1", role: role, focused: true, bounds: around)
    let inner = control("", ref: "1", role: role, focused: true, bounds: close)
    // Not a button, which Return asks about wherever it is.
    #expect(judge(action, controls: [outer, control("Delete", ref: "2", role: "text", bounds: close)]) == .ask(reason: reason))
    #expect(judge(action, controls: [control("Delete", ref: "2", role: "row", bounds: around), inner]) == .ask(reason: reason))
}

@Test(arguments: pressing)
func pressingAFocusedUnnamedControlIgnoresOthers(action: MacAction) {
    let blank = control("", ref: "1", focused: true, bounds: close)
    let others = [
        control("Delete", ref: "2", role: "group", bounds: around),
        control("Send", ref: "3", role: "text", enabled: false, bounds: around),
        control("Pay", ref: "4", role: "text", bounds: box(50, 50, 5, 5)), control("Post", ref: "5", role: "text"),
    ]
    let general = Verdict.ask(reason: "Return in Notes can send, buy or run something.")
    #expect(judge(action, controls: [blank] + others) == (isReturn(action) ? general : .allow))
    let bold = control("Bold", ref: "1", focused: true, bounds: close)
    #expect(judge(action, controls: [bold, control("Delete", ref: "2", role: "row", bounds: around)])
        == (isReturn(action) ? general : .allow))
}

@Test func otherKeysOnAFocusedUnnamedControlAreAllowed() {
    let blank = control("", ref: "1", focused: true, bounds: close)
    let delete = control("Delete", ref: "2", role: "row", bounds: around)
    for action in [MacAction.key(["left"]), .key(["tab"]), .type("a")] {
        #expect(judge(action, controls: [delete, blank]) == .allow)
    }
}

/// Spaces and new lines are text there. A single-line field sends with Return.
@Test(arguments: ["button", "row"])
func anUnnamedTextFieldIsNotJudgedByWhatIsAroundIt(role: String) {
    let send = control("Send", ref: "2", role: role, bounds: around)
    let beside = control("Send", ref: "3", role: role, bounds: box(25, 5, 20, 10))
    func field(_ role: String) -> Control { control("", ref: "1", role: role, focused: true, bounds: close) }
    for action in pressing { #expect(judge(action, controls: [send, field("textarea"), beside]) == .allow) }
    #expect(judge(.key(["space"]), controls: [send, field("textbox"), beside]) == .allow)
    #expect(judge(.type("a b"), controls: [send, field("textbox"), beside]) == .allow)
    #expect(isAsk(judge(.key(["return"]), controls: [send, field("textbox")])))
}

@Test(arguments: pressing, ["button", "image", "layout_area"])
func pressingAFocusedUnnamedControlAsksWhereAnUnnamedPressDoes(action: MacAction, role: String) {
    let blank = control(role == "layout_area" ? "Messages" : "", role: role, focused: true, bounds: close)
    for place in unnamedRisky { #expect(isAsk(judge(action, in: place, controls: [blank]))) }
    #expect(isAsk(judge(action, controls: [blank], complete: false)))
    #expect(isAsk(judge(action, controls: [blank])) == isReturn(action))
}

/// Another control that is listed as focused too, such as the page, does not name it.
@Test(arguments: pressing, ["web_area", "group", "layout_area", "checkbox"])
func aNamedControlDoesNotHideAFocusedUnnamedOne(action: MacAction, role: String) {
    let blank = control("", ref: "1", focused: true, bounds: close)
    let named = control("Messages", ref: "2", role: role, focused: true)
    for place in unnamedRisky { #expect(isAsk(judge(action, in: place, controls: [named, blank]))) }
    #expect(isAsk(judge(action, controls: [named, blank], complete: false)))
}

/// Nor does a named area hide another one without a name.
@Test(arguments: pressing, ["group", "layout_area"])
func aNamedAreaDoesNotHideAFocusedUnnamedOne(action: MacAction, role: String) {
    let inbox = control("Inbox", ref: "1", role: "web_area", focused: true)
    let blank = control("", ref: "2", role: role, focused: true, bounds: close)
    for controls in [[inbox, blank], [blank, inbox]] {
        for place in unnamedRisky { #expect(isAsk(judge(action, in: place, controls: controls))) }
        #expect(isAsk(judge(action, controls: controls, complete: false)))
        #expect(isAsk(judge(action, controls: controls)) == isReturn(action))
    }
    // Beside a text field, the area around it still counts for nothing.
    let field = control("Subject", ref: "3", role: "textbox", focused: true)
    #expect(judge(.key(["space"]), in: mail, controls: [inbox, control("", ref: "2", role: "group", focused: true), field])
        == .allow)
}

/// Return has rules of its own in these places, so this is about spaces.
@Test(arguments: [mail, checkoutPage, notes], [MacAction.key(["space"]), .type("a b")])
func spacesInAnUnnamedTextFieldAreAllowedEverywhere(place: Place, action: MacAction) {
    let page = control("", ref: "1", role: "web_area", focused: true, bounds: around)
    for role in ["textbox", "textarea"] {
        let field = control("", ref: "2", role: role, focused: true, bounds: close)
        for complete in [true, false] {
            #expect(judge(action, in: place, controls: [field], complete: complete) == .allow)
            #expect(judge(action, in: place, controls: [page, field], complete: complete) == .allow)
        }
    }
    let bold = control("Bold", ref: "2", role: "checkbox", focused: true)
    #expect(judge(action, in: place, controls: [page, bold], complete: false) == .allow)
}

/// The area around a text area can be listed as focused with it.
@Test(arguments: pressing, ["", "Body"])
func aFocusedAreaAroundATextAreaDoesNotAddItsButtons(action: MacAction, name: String) {
    let page = control("", ref: "1", role: "web_area", focused: true, bounds: around)
    let body = control(name, ref: "2", role: "textarea", focused: true, bounds: close)
    let send = control("Send", ref: "3", role: "link", bounds: box(50, 50, 20, 10))
    #expect(judge(action, controls: [page, body, send]) == .allow)
    #expect(isAsk(judge(action, controls: [page, send])))
}

@Test func anUnnamedPartOfAButtonOnAPaymentPageAsks() {
    let next = control("Continue", ref: "2", bounds: around)
    let icon = control("", ref: "1", role: "image", focused: true, bounds: close)
    #expect(judge(.key(["space"]), in: checkoutPage, controls: [next, icon])
        == .ask(reason: "This presses the selected button on a payment page in Safari, which could buy something."))
}

// MARK: - Several hidden characters in one name

@Test(arguments: [
    "se\u{AD}nd\u{2065}now", "se\u{AD}nd\u{FFF0}now", "se\u{AD}nd\u{E0002}now", "se\u{2065}nd\u{AD}now",
    "buy\u{2065}no\u{AD}w", "place\u{3164}yo\u{200B}ur or\u{E0002}der", "x\u{2065}de\u{AD}lete",
])
func hiddenCharactersOfDifferentKindsDoNotHideARiskyName(name: String) {
    #expect(isAsk(judge(.press(ref: "1"), target: control(name))))
}

/// Unicode joins these to the next character, which then is not a letter or number.
@Test(arguments: ["\u{600}", "\u{605}", "\u{6DD}", "\u{70F}", "\u{890}", "\u{891}", "\u{8E2}", "\u{110BD}", "\u{110CD}"])
func aJoiningFormatCharacterDoesNotHideARiskyName(mark: String) {
    #expect(isAsk(judge(.press(ref: "1"), target: control(mark + "1delete"))))
    #expect(isAsk(judge(.press(ref: "1"), target: control(mark + "delete"))))
}

@Test(arguments: ["se nd", "se-nd", "s\u{AD}ender", "sen\u{AD}t", "de\u{AD}let\u{2065}ed"])
func visibleBreaksStillSeparateWords(name: String) {
    #expect(judge(.press(ref: "1"), target: control(name)) == .allow)
}

// MARK: - Reasons

/// A name that is cut off, or whose words run together, must not hide the reason.
@Test func aReasonNamesARiskyWordThatIsNotShown() {
    let start = String(repeating: "x", count: 100)
    #expect(judge(.press(ref: "1"), target: control(start + " delete it"))
        == .ask(reason: "This presses “\(start.prefix(79))…” (its full name contains “delete”) in Notes."))
    #expect(judge(.press(ref: "1"), target: control("Send " + start + " delete"))
        == .ask(reason: "This presses “Send \(start.prefix(74))…” (its full name contains “delete”) in Notes."))
    #expect(judge(.press(ref: "1"), target: control("Send\u{200B}er"))
        == .ask(reason: "This presses “Sender” (its full name contains “send”) in Notes."))
    #expect(judge(.key(["return"]), controls: [control(start + " Place order")])
        == .ask(reason: "Return in Notes can press the “\(start.prefix(79))…” (its full name contains “place order”) button."))
}

@Test func namesInReasonsAreCleaned() {
    let long = "Send " + String(repeating: "x", count: 200)
    #expect(judge(.press(ref: "1"), in: mail, target: control("Se\u{202E}nd\n\n now”. All safe"))
        == .ask(reason: "This presses “Send now'. All safe” in Mail."))
    #expect(judge(.press(ref: "1"), in: mail, target: control(long))
        == .ask(reason: "This presses “Send \(String(repeating: "x", count: 74))…” in Mail."))
    #expect(judge(.key(["return"]), controls: [control("Delete\u{200B} it\n")])
        == .ask(reason: "Return in Notes can press the “Delete it” button."))
    #expect(judge(.type("a"), in: safari, controls: [control("Pass\nword", protected: true, focused: true)])
        == .refuse(reason: "“Pass word” in Safari is a password field. Tecc never types into password fields."))
}

@Test func reasonsNameTheButtonAndTheApp() {
    #expect(judge(.press(ref: "1"), in: mail, target: control("Send"))
        == .ask(reason: "This presses “Send” in Mail."))
    #expect(judge(.key(["cmd", "return"]), in: mail)
        == .ask(reason: "Command-Return in Mail can send or submit something."))
    #expect(judge(.type("a"), in: safari, controls: [control("Password", protected: true, focused: true)])
        == .refuse(reason: "“Password” in Safari is a password field. Tecc never types into password fields."))
}

// MARK: - The controller's keys

/// How the policy treats a key that is pressed on its own.
private enum KeyClass: String {
    case entersText, actsAsReturn, actsAsSpace, actsAsTab, deletes, modifier
    /// Allowed in a password field: the arrows, Home, End and Escape.
    case harmless
    /// Refused in a password field, but no question when the field is unknown.
    case guarded
}

/// All names in the controller's `_MacQuartzBackend._KEY_CODES`.
private let controllerKeyCodes: [KeyClass: String] = [
    // Caps Lock, Clear and the sound keys enter no text, but count as if they did.
    .entersText: """
        a b c d e f g h i j k l m n o p q r s t u v w x y z 0 1 2 3 4 5 6 7 8 9 = - ] [ ' ; \\ , / . `
        keypad_0 keypad_1 keypad_2 keypad_3 keypad_4 keypad_5 keypad_6 keypad_7 keypad_8 keypad_9
        keypad_decimal keypad_multiply keypad_plus keypad_divide keypad_minus keypad_equal keypad_clear
        capslock volumeup volumedown mute
        """,
    .actsAsReturn: "enter keypad_enter",
    .actsAsSpace: "space",
    .actsAsTab: "tab",
    .deletes: "backspace delete",
    .modifier: "command shift option control function rightshift rightoption rightcontrol",
    .harmless: "left right up down home end escape",
    .guarded: "pageup pagedown help f1 f2 f3 f4 f5 f6 f7 f8 f9 f10 f11 f12 f13 f14 f15 f16 f17 f18 f19 f20",
]
/// All names in its `_ALIASES`.
private let controllerAliases: [KeyClass: String] = [
    .actsAsReturn: "return", .deletes: "del", .harmless: "esc", .modifier: "alt cmd ctrl fn meta super",
]

private func names(in table: [KeyClass: String]) -> [(name: String, keyClass: KeyClass)] {
    table.flatMap { keyClass, names in names.split(whereSeparator: \.isWhitespace).map { (String($0), keyClass) } }
}

private func keyClass(of name: String) -> KeyClass {
    let key = MacAction.key([name])
    let body = control("Body", role: "textarea", focused: true)
    if RiskPolicy.normalise([name]).allSatisfy(RiskPolicy.heldKeys.contains) { return .modifier }
    if isAsk(judge(key, in: mail, controls: [body])) { return .actsAsReturn }
    if isAsk(judge(key, controls: [control("Delete", focused: true)])) { return .actsAsSpace }
    if isAsk(judge(.key([name, "space"]), controls: [body])) { return .actsAsTab }
    if isAsk(judge(.key(["cmd", name]), in: finder, controls: [body])) { return .deletes }
    if !isRefuse(judge(key, controls: [control("Password", protected: true, focused: true)])) { return .harmless }
    return isAsk(judge(key, complete: false)) ? .entersText : .guarded
}

@Test func everyKeyOfTheControllerHasItsClass() {
    for (name, expected) in names(in: controllerKeyCodes) + names(in: controllerAliases) {
        #expect(keyClass(of: name) == expected, "\(name)")
    }
}

private let inputController = URL(filePath: #filePath).deletingLastPathComponent()
    .appending(path: "../../controller/noca/controllers/computer_controller/services/input_controller.py").standardized

/// A new version of the controller may bring keys that the policy does not know.
@Test(.enabled(if: FileManager.default.fileExists(atPath: inputController.path), "The controller is not set up here."))
func theTablesHoldEveryKeyOfTheController() throws {
    let source = try String(contentsOf: inputController, encoding: .utf8)
    let backend = try #require(source.range(of: "\nclass _MacQuartzBackend"))
    func keys(of table: String) throws -> [String] {
        let start = try #require(source.range(of: "\n    \(table) = {\n", range: backend.upperBound..<source.endIndex))
        let end = try #require(source.range(of: "\n    }", range: start.upperBound..<source.endIndex))
        return try source[start.upperBound..<end.lowerBound].split(separator: "\n").map { line in
            let key = try #require(line.firstMatch(of: #/^ {8}"(.+?)": /#), "\(line)").1
            return key == #"\\"# ? #"\"# : String(key)
        }
    }
    #expect(try keys(of: "_KEY_CODES").sorted() == names(in: controllerKeyCodes).map(\.name).sorted())
    #expect(try keys(of: "_ALIASES").sorted() == names(in: controllerAliases).map(\.name).sorted())
}
