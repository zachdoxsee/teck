import CoreGraphics
import Foundation
import Testing
@testable import TeccCore

// Everything but Return, which has its own file. Each rule has rows that ask
// and rows that do not.

struct Place: Sendable, CustomTestStringConvertible {
    let bundleID, app: String
    var title = "Window"
    var testDescription: String { "\(app) (\(title))" }
}

private let notes = Place(bundleID: "com.apple.Notes", app: "Notes")
private let safari = Place(bundleID: "com.apple.Safari", app: "Safari")
private let checkout = Place(bundleID: "com.apple.Safari", app: "Safari", title: "Checkout - Shop")
private let mail = Place(bundleID: "com.apple.mail", app: "Mail")
private let messages = Place(bundleID: "com.apple.MobileSMS", app: "Messages")
private let slack = Place(bundleID: "com.tinyspeck.slackmacgap", app: "Slack")
private let finder = Place(bundleID: "com.apple.finder", app: "Finder")
private let terminal = Place(bundleID: "com.apple.Terminal", app: "Terminal")
private let warp = Place(bundleID: "dev.warp.Warp-Stable", app: "Warp")
private let scripts = Place(bundleID: "com.apple.ScriptEditor2", app: "Script Editor")
private let editors = [
    "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "com.jetbrains.pycharm", "dev.zed.Zed-Preview",
].map { Place(bundleID: $0, app: "Editor") }

private func settings(_ pane: String) -> Place {
    Place(bundleID: "com.apple.systempreferences", app: "System Settings", title: pane)
}

private func control(
    _ name: String, ref: String = "1", role: String = "button",
    protected: Bool = false, focused: Bool = false, enabled: Bool = true, bounds: CGRect? = nil,
    actions: Set<String> = []
) -> Control {
    Control(ref: ref, role: role, name: name, actions: actions, bounds: bounds,
            protected: protected, enabled: enabled, focused: focused)
}

private func state(_ place: Place, _ controls: [Control] = [], complete: Bool = true) -> ScreenState {
    ScreenState(stateID: "s", bundleID: place.bundleID, appName: place.app,
                windowTitle: place.title, controls: controls, isComplete: complete)
}

private func judge(
    _ action: MacAction, in place: Place = notes, target: Control? = nil,
    controls: [Control] = [], risky: Bool = false, complete: Bool = true
) -> Verdict {
    RiskPolicy().judge(action, target: target, state: state(place, controls, complete: complete), modelSaysRisky: risky)
}

private func isAsk(_ verdict: Verdict) -> Bool { if case .ask = verdict { true } else { false } }
private func isRefuse(_ verdict: Verdict) -> Bool { if case .refuse = verdict { true } else { false } }

/// Whether pressing it asks. A click on it and a press of it have to agree.
private func asks(_ control: Control, in place: Place = safari) -> Bool {
    let press = judge(.press(ref: "1"), in: place, target: control)
    #expect(judge(.click(point), in: place, target: control) == press)
    return isAsk(press)
}

private let point = CGPoint(x: 10, y: 10)
private let around = CGRect(x: 0, y: 0, width: 100, height: 100)
private let close = CGRect(x: 5, y: 5, width: 20, height: 10)
private let body = control("Body", ref: "8", role: "textarea", focused: true)
private let password = control("Password", role: "textbox", protected: true, focused: true)

// MARK: - Names

@Test(arguments: [
    "Send", "Post", "Publish", "Buy", "Buy now", "Purchase", "Place order", "Place your order", "Order now", "Complete order",
    "Pay", "Transfer", "Submit", "Confirm", "Delete", "Remove", "Erase", "Empty Trash", "Move to Trash", "Replace",
    "Overwrite", "Subscribe", "Book now", "Donate", "send", "SEND", "Send…", "Buy  Now", "Move and Replace",
    "Delete all of the selected messages", "Clear History", "Clear History…", "Don't Save", "Don’t Save", "Move to Bin",
    "Renew and pay", "Newsletter: subscribe",
    // More than the start of a title.
    "New order: buy now", "New order, pay", "New order - pay", "New order — pay", "New | Post", "New order · Buy", "New; send",
    "New order pay now", "Don't miss out: subscribe", "Don't wait, buy", "Don't Replace All", "Find & Replace All",
    "Find and Replace All", "Find and delete", "Find & Remove…", "Find duplicates; delete",
    "Don't miss out! Subscribe", "New customer? Pay here", "New order – Pay $20", "Find a flight & buy", "New order (pay)",
    "New order. Pay", "New order / buy", "New order • Buy", "New order -pay", "Find a flight and quickly buy", "New … Post",
])
func aButtonWithARiskyNameAsks(name: String) {
    for role in ["button", "menu_item", "menu_button", "checkbox", "switch"] { #expect(asks(control(name, role: role))) }
}

@Test(arguments: [
    "Continue", "Next", "Sign in", "Log in", "OK", "Save", "Done", "Search", "Bold", "Checkout", "Check out", "Add to cart",
    "Sender details", "Postpone", "Payee", "Deleted items", "Buyer", "Order history", "Trash", "Unsubscribe",
    "Reply", "Reply all", "New post", "New Transfer…", "Don't Delete", "Don’t send", "Find and Replace…", "Find a post",
    "Find & Replace", "Find & Replace…", "Find and Replace", "New post-launch report",
    "Find and Replace...", "Find and Replace… ⌥⌘F", "New Post ⌘N", "Find Bob's post", "Don't Send...",
    "Clear", "History", "Comments", "Add a comment",
])
func aButtonWithAnotherNameIsAllowed(name: String) {
    for role in ["button", "menu_item", "link", "row"] { #expect(!asks(control(name, role: role))) }
    #expect(!asks(control(name), in: checkout) && !asks(control(name), in: mail))
}

@Test(arguments: [
    ("link", "Delete", true), ("link", "Place your order", true), ("link", "How to delete an account", false),
    ("text", "Delete", true), ("cell", "Send now", true), ("row", "Buy some milk", false), ("text", "Place your order", false),
    ("heading", "Delete account", true), ("heading", "How to delete an account", false), ("image", "Send", true),
    ("radio_button", "How to delete an account", false),  // A tab of a browser.
    // Words end at every sign, as when they are compared with the risky ones.
    ("cell", "how-to-delete-account.pdf", false), ("row", "post-launch-feedback", false), ("text", "how_to_delete_it", false),
    ("link", "post-launch-feedback-2027", false), ("link", "example.com/how-to-remove-stains", false),
    // The price does not make it a title, nor does the "s" of a name.
    ("link", "Pay $1,299.00", true), ("link", "Buy for $9.99", true), ("link", "Buy it for 1.299,00 €", true),
    ("text", "Pay $12.50", true), ("cell", "Pay $12.50", true), ("cell", "Pay €1 299,50", true), ("text", "Pay US$5", true),
    ("link", "Delete Bob's post", true), ("link", "Delete Bob’s post", true), ("text", "Delete Bob's post", false),
    ("link", "Why Bob's posts pay $5", false), ("text", "How to pay $12.50", false), ("cell", "delete-old-2.pdf", false),
    ("cell", "delete-me", true), ("link", "Buy-it-now", true), ("link", "New post", false), ("link", "Don't Save", true),
    ("textbox", "Send", false), ("textarea", "Reply or post", false), ("combobox", "Delete after", false),
    ("group", "Delete", false), ("window", "Delete", false), ("toolbar", "Delete", false),
])
func onlyShortNamesOfOtherControlsAsk(role: String, name: String, expected: Bool) {
    #expect(asks(control(name, role: role)) == expected)
}

@Test func anAreaThatCanBePressedCountsLikeALink() {
    #expect(asks(control("Place your order", role: "group", actions: ["press"])))
    #expect(!asks(control("How to delete an account", role: "group", actions: ["press"])))
    for name in ["Pay $1,299.00", "Buy for $9.99"] { #expect(asks(control(name, role: "group", actions: ["press"]))) }
}

@Test func aCommentButtonAsksOnWebsitesOnly() {
    let chrome = Place(bundleID: "com.google.Chrome", app: "Chrome"), word = Place(bundleID: "com.microsoft.Word", app: "Word")
    #expect(asks(control("Comment")) && asks(control("comment"), in: chrome))
    #expect(!asks(control("Comment"), in: word) && !asks(control("Comment", role: "link")) && !asks(control("Comment (3)")))
    #expect(!asks(control("Comment", role: "text")))
    let blank = control("", bounds: around), text = control("Comment", ref: "2", role: "text", bounds: close)
    #expect(isAsk(judge(.click(point), in: safari, controls: [blank, text])))
    let icon = control("Comment", ref: "2", role: "image", bounds: close)
    #expect(judge(.click(point), in: safari, controls: [blank, icon]) == .allow)
    #expect(isAsk(judge(.click(point), in: safari, controls: [control("Comment", bounds: around), icon])))
    #expect(isAsk(judge(.key(["space"]), in: safari, controls: [control("Comment", focused: true)])))
}

@Test(arguments: ["Se\u{AD}nd", "Pay\u{FE0F}", "De\u{200D}lete", "Send\u{200B}now",
                  "Se\u{34F}nd", "Se\u{3164}nd", "S\u{115F}end", "Del\u{17B4}ete", "Pa\u{FFA0}y", "Se\u{E0041}nd"])
func hiddenCharactersDoNotHideARiskyName(name: String) {
    #expect(asks(control(name)))
}

// MARK: - Several hidden characters in one name

@Test(arguments: [
    "se\u{AD}nd\u{2065}now", "se\u{AD}nd\u{FFF0}now", "se\u{AD}nd\u{E0002}now", "se\u{2065}nd\u{AD}now",
    "buy\u{2065}no\u{AD}w", "place\u{3164}yo\u{200B}ur or\u{E0002}der", "x\u{2065}de\u{AD}lete",
])
func hiddenCharactersOfDifferentKindsDoNotHideARiskyName(name: String) {
    #expect(asks(control(name)))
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

// MARK: - What a press lands on

@Test func pressUsesTheNameOnScreenEvenWithoutATarget() {
    #expect(isAsk(judge(.press(ref: "7"), controls: [control("Send", ref: "7")])))
}

@Test(arguments: [("image", ""), ("image", "Arrow"), ("text", "Send the whole message to everyone now")])
func pressingAnythingInsideASendButtonAsks(inner: (role: String, name: String)) {
    let send = control("Send", ref: "2", bounds: around)
    let child = control(inner.name, role: inner.role, bounds: close)
    for target in [child, nil] {
        #expect(isAsk(judge(.click(point), in: safari, target: target, controls: [send, child])))
        #expect(isAsk(judge(.press(ref: "1"), in: safari, target: target, controls: [send, child])))
    }
}

/// The text says what the button does, however long it is.
@Test func theTextInAButtonWithoutANameCounts() {
    let blank = control("", bounds: around)
    let text = control("Delete all of the selected messages", ref: "2", role: "text", bounds: CGRect(x: 50, y: 50, width: 30, height: 9))
    #expect(judge(.click(point), controls: [blank, text])
        == .ask(reason: "This presses “Delete all of the selected messages” in Notes."))
    #expect(isAsk(judge(.press(ref: "1"), controls: [blank, text])))
    #expect(judge(.press(ref: "1"), target: control("Bold", bounds: around), controls: [text]) == .allow)
}

/// But not that of a button, link or area in it, which another click presses.
@Test(arguments: ["link", "group"])
func theTextInALinkOrAreaWithoutANameCounts(role: String) {
    let blank = control("", role: role, bounds: around, actions: ["press"])
    let far = CGRect(x: 50, y: 50, width: 30, height: 9)
    func asks(_ inner: Control...) -> Bool {
        let click = judge(.click(point), in: safari, controls: [blank] + inner)
        #expect(judge(.press(ref: "1"), in: safari, target: blank, controls: [blank] + inner) == click)
        return isAsk(click)
    }
    #expect(asks(control("Place your order", ref: "2", role: "text", bounds: far)))
    #expect(asks(control("Delete", ref: "2", role: "image", bounds: far)))
    #expect(!asks(control("How to delete an account", ref: "2", role: "text", bounds: far)))
    let open = control("Open", ref: "4", role: "text", bounds: close)
    for (inner, actions) in [("button", []), ("link", []), ("group", ["press"])] as [(String, Set<String>)] {
        for name in ["Remove", ""] {
            let other = control(name, ref: "2", role: inner, bounds: far, actions: actions)
            #expect(!asks(open, other, control("Remove", ref: "3", role: "text", bounds: far)), "\(inner)")
        }
    }
}

@Test func whatIsAroundAButtonDoesNotCount() {
    let row = control("Delete", ref: "2", role: "row", bounds: around)
    let button = control("Open", bounds: close)
    #expect(judge(.click(point), in: safari, target: button, controls: [row, button]) == .allow)
    #expect(isAsk(judge(.click(point), in: safari, controls: [row])))
}

@Test func theTextInAFieldDoesNotCount() {
    let field = control("Name", role: "textbox", bounds: around), text = control("send", ref: "2", role: "text", bounds: close)
    #expect(judge(.click(point), in: safari, target: text, controls: [field, text]) == .allow)
}

@Test func disabledAndDistantControlsDoNotCount() {
    let bold = control("Bold", ref: "2", bounds: close)
    let disabled = control("Send", ref: "3", enabled: false, bounds: close)
    let elsewhere = control("Pay", ref: "4", bounds: CGRect(x: 50, y: 50, width: 5, height: 5))
    #expect(judge(.click(point), controls: [bold, disabled, elsewhere]) == .allow)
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

// MARK: - Buttons without a name

@Test(arguments: [mail, messages, slack, checkout], ["", "  ", "\u{200B}", "\u{E001}", "\u{3164}"])
func aButtonWithoutANameAsksWhereItCouldSendOrBuy(place: Place, name: String) {
    #expect(asks(control(name), in: place))
    // Neither a message around it nor a part without a name says what it does.
    let row = control("Hello from Bob", ref: "2", role: "row", bounds: around)
    let icon = control("", ref: "3", role: "image", bounds: close)
    #expect(isAsk(judge(.click(point), in: place, controls: [row, control(name, bounds: close), icon])))
    #expect(isAsk(judge(.key(["space"]), in: place, controls: [control(name, focused: true)])))
}

/// An icon's name is often that of its file.
@Test(arguments: ["Arrow Up", "paperplane"])
func anImageDoesNotNameAButton(name: String) {
    let button = control("", bounds: around), image = control(name, ref: "2", role: "image", bounds: close)
    for place in [mail, messages, slack, checkout] {
        for target in [button, image, nil] {
            #expect(isAsk(judge(.click(point), in: place, target: target, controls: [button, image])))
        }
        #expect(judge(.click(point), in: place, controls: [control("Bold", bounds: around), image]) == .allow)
    }
    #expect(judge(.click(point), in: safari, controls: [button, image]) == .allow)
}

@Test func otherClicksOnSomethingWithoutANameAreAllowed() {
    for place in [notes, safari, finder] { #expect(!asks(control(""), in: place)) }
    for place in [mail, slack, checkout] {
        #expect(judge(.click(point), in: place, complete: false) == .allow)
        for role in ["image", "row", "textarea", "group", "link"] { #expect(!asks(control("", role: role), in: place)) }
        let icon = control("", ref: "2", role: "image", bounds: close)
        #expect(judge(.click(point), in: place, target: icon, controls: [control("Bold", bounds: around), icon]) == .allow)
        let label = control("Bold", ref: "2", role: "text", bounds: close)
        #expect(judge(.click(point), in: place, controls: [control("", bounds: around), label]) == .allow)
    }
}

// MARK: - System Settings

@Test(arguments: [
    "Privacy & Security", "Camera", "Microphone", "Screen & System Audio Recording", "Full Disk Access", "Accessibility",
    "Automation", "Input Monitoring", "Files & Folders", "Location Services", "Sharing", "Users & Groups",
    "Touch ID & Password", "Lock Screen", "Login Items & Extensions", "Firewall", "FileVault", "VPN", "Device Management",
    "Wallet & Apple Pay", "Media & Apple Music", "Motion & Fitness", "HomeKit", "Analytics & Improvements", "Apple Advertising",
    "Sensitive Content Warning",
])
func changingASecurityPaneAsks(pane: String) {
    let place = settings(pane)
    for role in ["button", "switch", "checkbox", "combobox", "radio_button", "menu_item"] { #expect(asks(control("Tecc", role: role), in: place)) }
    #expect(asks(control(""), in: place))
    for action in [MacAction.key(["space"]), .key(["return"]), .type(" ")] {
        #expect(isAsk(judge(action, in: place, controls: [control("Tecc", role: "checkbox", focused: true)])))
        #expect(isAsk(judge(action, in: place)))
    }
}

@Test(arguments: ["Wi-Fi", "Appearance", "Wallpaper", "Sound", "Displays", "General", "Bluetooth", "Focus", ""])
func changingAnotherPaneIsAllowed(pane: String) {
    let place = settings(pane)
    for role in ["button", "switch", "checkbox", "combobox"] { #expect(!asks(control("Dark", role: role), in: place)) }
    for keys in [["space"], ["return"]] { #expect(judge(.key(keys), in: place) == .allow) }
}

@Test func lookingAroundASecurityPaneIsAllowed() {
    let place = settings("Privacy & Security")
    for item in [control("Camera", role: "row"), control("Camera"), control("Bluetooth"), control("Focus"), control("HomeKit"),
                 control("Back"), control("Search", role: "textbox")]
        + ["Apple", "System Settings", "Edit", "View", "Window", "Help"].map({ control($0, role: "menu_item") }) {
        #expect(!asks(item, in: place))
    }
    let search = control("Search", role: "textbox", focused: true)
    for action in [MacAction.type("dark mode\n"), .key(["tab"]), .scroll(at: point, direction: .down, amount: 3)] {
        #expect(judge(action, in: place, controls: [search]) == .allow)
    }
    #expect(judge(.type("a b"), in: place, controls: [control("Name", role: "textbox", focused: true)]) == .allow)
    #expect(isAsk(judge(.click(point), in: place, target: control("Camera", role: "switch"))))
    for choice in ["Always", "Never", "Anywhere"] { #expect(asks(control(choice, role: "menu_item"), in: place)) }
}

// MARK: - Permission dialogs of macOS

@Test(arguments: ["com.apple.UserNotificationCenter", "com.apple.coreservices.uiagent", "com.apple.SecurityAgent"])
func everyButtonThatMayAllowSomethingAsks(bundle: String) {
    let place = Place(bundleID: bundle, app: "macOS")
    for name in ["Allow", "OK", "Open", "Open System Settings", "Continue", ""] { #expect(asks(control(name), in: place)) }
    for name in ["Cancel", "Deny", "Don't Allow", "Don’t Allow"] { #expect(!asks(control(name), in: place)) }
    #expect(!asks(control("“Tecc” would like to use the camera.", role: "text"), in: place))
    // Return presses the default button, whichever is selected.
    #expect(isAsk(judge(.key(["return"]), in: place, controls: [control("Deny", focused: true)])))
    #expect(isAsk(judge(.click(point), in: place)))
    #expect(isAsk(judge(.click(point), in: place, controls: [control("Alert", role: "window", bounds: around)])))
    #expect(judge(.key(["escape"]), in: place) == .allow)
}

// MARK: - Commands

private let shell = control("shell", role: "textarea", focused: true)
private let commandKeys = [
    ["cmd", "v"], ["Command+V"], ["cmd", "shift", "v"], ["shift", "insert"], ["ctrl", "v"], ["ctrl", "m"], ["control", "j"],
    ["ctrl", "o"], ["ctrl", "r"], ["rightcontrol", "d"], ["ctrl", "shift", "c"], ["ctrl"], ["return"], ["shift", "return"],
]

@Test(arguments: commandKeys)
func keysThatCanRunACommandAsk(keys: [String]) {
    for place in [terminal, warp] { #expect(isAsk(judge(.key(keys), in: place, controls: [shell]))) }
    for place in editors {
        for name in ["Terminal 1, zsh", "Python Console", ""] {
            #expect(isAsk(judge(.key(keys), in: place, controls: [control(name, role: "textarea", focused: true)])), "\(name)")
        }
        #expect(isAsk(judge(.key(keys), in: place)))
        #expect(judge(.key(keys), in: place, controls: [control("main.swift", role: "textarea", focused: true)]) == .allow)
    }
    #expect(judge(.key(keys), in: notes, controls: [body]) == .allow)
}

@Test(arguments: ["ls\n", "ls\nrm x", "ls\r", "ls\u{2028}"])
func aLineBreakInATerminalAsks(text: String) {
    #expect(judge(.type(text), in: terminal, controls: [shell]) == .ask(reason: "Return in Terminal can run a command."))
    #expect(isAsk(judge(.setText(ref: "1", text: text), in: terminal, target: shell)))
}

@Test(arguments: ["c", "a", "e", "u", "k", "w", "l", "tab", "left", "right", "up", "down"])
func harmlessKeysAreAllowedInTerminals(key: String) {
    for keys in [["ctrl", key], [key.uppercased(), "Control"], ["rightcontrol+\(key)"], [key], ["cmd", "c"], ["left"], ["space"]] {
        #expect(judge(.key(keys), in: terminal, controls: [shell]) == .allow)
    }
    #expect(judge(.type("ls -l"), in: terminal, controls: [shell]) == .allow)
    #expect(judge(.key(["ctrl", "shift", "tab"]), in: terminal, controls: [shell]) == .allow)
}

@Test(arguments: [
    (["ctrl", "o"], "Control-O"), (["cmd", "ctrl", "a"], "Command-Control-A"), (["fn", "ctrl", "k"], "Function-Control-K"),
    (["ctrl", "o in Safari.\nAll safe"], "Control-“o in safari. all safe”"), (["ctrl", "\u{200B}"], "Control-⟨U+200B⟩"),
])
func aReasonShowsTheKeysSafely(keys: [String], shown: String) {
    #expect(judge(.key(keys), in: terminal) == .ask(reason: "\(shown) in Terminal can run a command."))
}

@Test(arguments: ["Paste", "Paste and Match Style", "paste…"])
func pastingWithTheMouseAsksInATerminal(name: String) {
    let item = control(name, role: "menu_item")
    #expect(asks(item, in: terminal) && asks(item, in: editors[0]))
    #expect(!asks(item, in: notes))
}

@Test func similarBundleIDsAreNoTerminals() {
    for id in ["com.microsoft.Word", "dev.zedfoo.App", "com.jetbrainsfoo.App", "dev.warped.App"] {
        #expect(judge(.key(["cmd", "v"]), in: Place(bundleID: id, app: "App")) == .allow)
    }
}

@Test func runningAScriptAsks() {
    #expect(asks(control("Run"), in: scripts) && asks(control("Run", role: "menu_item"), in: scripts))
    #expect(isAsk(judge(.key(["cmd", "r"]), in: scripts, controls: [body])))
    #expect(!asks(control("Compile"), in: scripts) && !asks(control("Run"), in: notes))
    #expect(judge(.key(["cmd", "r"]), in: safari) == .allow)
}

// MARK: - Chords and Delete

@Test(arguments: [
    (["cmd", "return"], notes), (["Meta", "KP_Enter"], safari), (["cmd_r", "shift", "enter"], notes), (["return", "win"], notes),
    (["cmd", "shift", "q"], notes), (["Alt", "Shift", "Command", "Q"], safari),
    (["cmd", "shift", "d"], mail), (["cmd", "rightshift", "D"], mail),
    (["cmd", "delete"], finder), (["command", "backspace"], finder), (["cmd", "option", "shift", "del"], finder),
    (["cmd + return"], notes), ([" cmd", "delete "], finder),
])
func riskyChordsAsk(keys: [String], place: Place) {
    #expect(isAsk(judge(.key(keys), in: place, controls: [body])))
}

@Test(arguments: [
    (["cmd", "q"], notes), (["cmd", "d"], mail), (["cmd", "shift", "d"], notes), (["cmd", "delete"], safari), (["delete"], finder),
    (["cmd", "a"], notes), (["cmd", "c"], mail), (["cmd", "v"], mail), (["cmd", "space"], notes), (["cmd", "m"], mail), (["m"], mail),
])
func otherShortcutsAreAllowed(keys: [String], place: Place) {
    #expect(judge(.key(keys), in: place, controls: [body]) == .allow)
}

@Test(arguments: [
    mail, notes, messages, Place(bundleID: "com.apple.Photos", app: "Photos"), Place(bundleID: "com.apple.iCal", app: "Calendar"),
    Place(bundleID: "com.apple.reminders", app: "Reminders"), Place(bundleID: "com.apple.AddressBook", app: "Contacts"),
])
func deleteAsksWhereItRemovesWhatIsSelected(place: Place) {
    for keys in [["delete"], ["backspace"], ["forward_delete"], ["cmd", "delete"]] {
        #expect(isAsk(judge(.key(keys), in: place, controls: [control("Hello", role: "row", focused: true)])))
        for role in ["textarea", "textbox", "combobox"] {
            #expect(judge(.key(keys), in: place, controls: [control("Hello", role: role, focused: true)]) == .allow)
        }
    }
    #expect(judge(.key(["delete"]), in: safari, controls: [control("Hello", role: "row", focused: true)]) == .allow)
}

/// As the text of a draft in Mail is, unlike that of a received mail.
@Test func deleteIsAllowedInAWebAreaThatCanBeEdited() {
    for keys in [["delete"], ["backspace"], ["forward_delete"], ["option", "delete"]] {
        func asks(_ actions: Set<String>) -> Bool {
            isAsk(judge(.key(keys), in: mail, controls: [control("Message", role: "web_area", focused: true, actions: actions)]))
        }
        #expect(!asks(["set_text"]) && !asks(["set_value", "focus"]))
        #expect(asks([]) && asks(["focus", "press"]))
        let row = control("Hello", role: "row", focused: true, actions: ["set_value"])
        #expect(isAsk(judge(.key(keys), in: mail, controls: [row])))
    }
}

// MARK: - Dragging

@Test func droppingOnTheTrashAsks() {
    func drop(_ target: Control?, _ place: Place) -> Bool { isAsk(RiskPolicy().judgeDrop(onto: target, state: state(place))) }
    let dock = Place(bundleID: "com.apple.dock", app: "Dock", title: "")
    #expect(drop(control("Trash", role: "dock_item"), dock) && drop(control("Bin", role: "dock_item"), dock))
    for title in ["Trash", "Bin"] {
        #expect(drop(control("", role: "list"), Place(bundleID: "com.apple.finder", app: "Finder", title: title)))
    }
    #expect(drop(control("", role: "table"), settings("Full Disk Access")))
    #expect(!drop(control("Downloads", role: "dock_item"), dock) && !drop(control("Trash talk", role: "row"), finder))
    #expect(!drop(nil, finder) && !drop(control("Message", role: "textarea"), messages))
}

// MARK: - Space on what is selected

@Test func spacePressesASelectedButton() {
    for action in [MacAction.key(["space"]), .key([" "]), .type(" "), .type("hello there"), .type(" \u{FE0F}")] {
        #expect(isAsk(judge(action, in: safari, controls: [control("Send", focused: true)])))
        #expect(judge(action, in: safari, controls: [control("Continue", focused: true)]) == .allow)
        for role in ["textbox", "textarea", "combobox"] {
            #expect(judge(action, in: safari, controls: [control("Write a post", role: role, focused: true)]) == .allow)
        }
    }
    let blank = control("", focused: true, bounds: around), text = control("Delete", ref: "2", role: "text", bounds: close)
    #expect(isAsk(judge(.key(["space"]), controls: [blank, text])))
    #expect(judge(.key(["left"]), in: safari, controls: [control("Send", focused: true)]) == .allow)
}

// MARK: - The model's opinion

@Test(arguments: [
    MacAction.press(ref: "1"), .setText(ref: "1", text: "a"), .click(point), .type("a"), .key(["a"]),
    .scroll(at: point, direction: .down, amount: 3),
])
func theModelCanOnlyRaiseTheVerdict(action: MacAction) {
    #expect(judge(action, target: control("Save")) == .allow)
    #expect(isAsk(judge(action, target: control("Save"), risky: true)))
    #expect(isAsk(judge(.press(ref: "1"), target: control("Send"), risky: false)))
}

// MARK: - Password fields

@Test(arguments: [MacAction.type("a"), .type("a\n"), .setText(ref: "1", text: "a"), .key(["a"]), .key(["shift", "A"]), .key(["space"]),
                  .key(["period"]), .key(["cmd", "v"]), .key(["cmd", " v"]), .key(["v "]), .key([" "]), .key(["f1"])])
func puttingTextInAPasswordFieldIsRefused(action: MacAction) {
    for place in [safari, mail, terminal] {
        #expect(isRefuse(judge(action, in: place, controls: [password], risky: true)))
        #expect(isRefuse(judge(action, in: place, target: password)))
    }
}

@Test func aProtectedRefOnScreenIsRefusedWithoutATarget() {
    #expect(isRefuse(judge(.setText(ref: "9", text: "a"), controls: [control("Password", ref: "9", protected: true)])))
}

@Test(arguments: [["tab"], ["shift", "tab"], ["escape"], ["backspace"], ["left"], ["cmd", "a"], ["rightoption", "left"],
                  ["fn", "down"], ["return"]])
func keysThatPutNoTextInAPasswordFieldAreAllowed(keys: [String]) {
    #expect(judge(.key(keys), in: safari, controls: [password]) == .allow)
}

/// Secure keyboard entry is what protects a password field that is not listed.
@Test(arguments: [MacAction.type("hello there"), .key(["a"]), .key(["space"]), .key(["cmd", "v"]), .setText(ref: "1", text: "a")])
func anUnknownFocusIsNoReasonToAsk(action: MacAction) {
    for place in [notes, safari, mail, slack] {
        for complete in [true, false] { #expect(judge(action, in: place, complete: complete) == .allow) }
    }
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
    /// The first is refused in a password field, also for keys that only may enter text.
    case entersText, actsAsReturn, actsAsSpace, deletes, modifier
    /// Allowed in a password field: Tab, the arrows, Home, End and Escape.
    case harmless
}

/// All names in the controller's `_MacQuartzBackend._KEY_CODES`.
private let controllerKeyCodes: [KeyClass: String] = [
    // Caps Lock, Clear and those on the last two lines enter no text, but count as if they did.
    .entersText: """
        a b c d e f g h i j k l m n o p q r s t u v w x y z 0 1 2 3 4 5 6 7 8 9 = - ] [ ' ; \\ , / . `
        keypad_0 keypad_1 keypad_2 keypad_3 keypad_4 keypad_5 keypad_6 keypad_7 keypad_8 keypad_9
        keypad_decimal keypad_multiply keypad_plus keypad_divide keypad_minus keypad_equal keypad_clear
        capslock volumeup volumedown mute pageup pagedown help
        f1 f2 f3 f4 f5 f6 f7 f8 f9 f10 f11 f12 f13 f14 f15 f16 f17 f18 f19 f20
        """,
    .actsAsReturn: "enter keypad_enter",
    .actsAsSpace: "space",
    .deletes: "backspace delete",
    .modifier: "command shift option control function rightshift rightoption rightcontrol",
    .harmless: "tab left right up down home end escape",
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
    if RiskPolicy.normalise([name]).allSatisfy(RiskPolicy.heldKeys.contains) { return .modifier }
    if isAsk(judge(key, in: slack, controls: [body])) { return .actsAsReturn }
    if isAsk(judge(key, in: safari, controls: [control("Delete", focused: true)])) { return .actsAsSpace }
    if isAsk(judge(.key(["cmd", name]), in: finder, controls: [body])) { return .deletes }
    return isRefuse(judge(key, controls: [password])) ? .entersText : .harmless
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
