import Foundation

/// Why a call could not be read as a step. The text is for the model.
public struct UnreadableStep: Error, Equatable {
    public let message: String
}

/// One step on this Mac. Places are thousandths of the width and height of the
/// picture the model saw, from its top left corner: 0 to 999.
public enum ComputerStep: Sendable, Equatable {
    case openApp(String)
    /// In seconds.
    case wait(Double)
    /// Only wants a new picture.
    case screenshot
    case click(x: Int, y: Int, ClickKind)
    case move(x: Int, y: Int)
    case drag(fromX: Int, fromY: Int, toX: Int, toY: Int)
    case scroll(x: Int, y: Int, ScrollDirection, pixels: Int)
    case type(String, pressEnter: Bool)
    /// Keys to press together, by the names that `MacAction.key` takes.
    case key([String])
    /// The answer to a question of the user, which ends the request.
    case answer(String)
}

// The names and arguments follow https://aistudio.google.com/docs/computer-use
extension ComputerStep {
    static let openAppName = "open_app"
    static let answerName = "answer"
    private static let longestWait = 5.0

    /// Reads what the model asked for. Nothing is guessed: a step with anything
    /// missing or out of range goes back to the model.
    public init(_ call: ModelCall) throws(UnreadableStep) {
        if let problem = call.problem { throw UnreadableStep(message: problem) }
        guard let arguments = StepArguments(call.arguments) else {
            throw UnreadableStep(message: "The arguments have to be a JSON object.")
        }
        guard arguments.safetyDecision?.isBlocked != true else {
            throw UnreadableStep(message: "This step was blocked by the safety check. Do not try it again.")
        }
        switch call.name {
        case "click": self = try arguments.click(.single)
        case "double_click": self = try arguments.click(.double)
        case "triple_click": self = try arguments.click(.triple)
        case "right_click": self = try arguments.click(.right)
        case "middle_click": self = try arguments.click(.middle)
        case "move": self = try .move(x: arguments.place("x"), y: arguments.place("y"))
        case "drag_and_drop":
            self = try .drag(
                fromX: arguments.place("start_x"), fromY: arguments.place("start_y"),
                toX: arguments.place("end_x"), toY: arguments.place("end_y"))
        case "scroll":
            guard let direction = arguments.values.text("direction").flatMap(ScrollDirection.init) else {
                throw UnreadableStep(message: "direction has to be up, down, left or right.")
            }
            let isGiven = arguments.isGiven("magnitude_in_pixels")
            self = try .scroll(
                x: arguments.place("x"), y: arguments.place("y"), direction,
                pixels: isGiven ? arguments.place("magnitude_in_pixels") : 300)
        case "type":
            guard let text = arguments.values.text("text") else {
                throw UnreadableStep(message: "text has to be the text to type.")
            }
            // Google's desktop tool has no place here, but its sample code
            // allows one. Ignoring it would put the text somewhere else.
            guard !arguments.isGiven("x"), !arguments.isGiven("y") else {
                throw UnreadableStep(message: "type takes no x and y. First click where the text should go, then type.")
            }
            self = try .type(text, pressEnter: arguments.flag("press_enter"))
        case "press_key":
            guard let key = arguments.values.text("key") else {
                throw UnreadableStep(message: "key has to be the name of a key.")
            }
            self = try .key(KeyNames.read(key))
        case "hotkey":
            guard let keys = arguments.values.texts("keys") ?? arguments.values.text("keys").map({ [$0] }),
                  !keys.isEmpty else {
                throw UnreadableStep(message: "keys has to be a list of key names.")
            }
            var names: [String] = []
            for key in keys { names += try KeyNames.read(key) }
            self = .key(names)
        case "wait":
            guard arguments.isGiven("seconds") else {
                self = .wait(1)
                return
            }
            guard let seconds = arguments.values.number("seconds"), seconds >= 0 else {
                throw UnreadableStep(message: "seconds has to be a number from 0 to 5.")
            }
            self = .wait(min(seconds, Self.longestWait))
        case "take_screenshot": self = .screenshot
        case Self.openAppName:
            let name = arguments.values.text("name")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !name.isEmpty else { throw UnreadableStep(message: "name has to be the name of an app.") }
            self = .openApp(name)
        case Self.answerName:
            guard let text = arguments.values.text("text"), ApprovalText.cleaned(text, limit: 1) != nil else {
                throw UnreadableStep(message: "text has to be the answer.")
            }
            self = .answer(text)
        default:
            throw UnreadableStep(message: "There is no action \(ApprovalText.quoted(call.name) ?? "without a name").")
        }
    }
}

/// The arguments of one call, with an error text for the model where one is wrong.
private struct StepArguments {
    let values: ToolArguments
    /// Tells an optional argument that is missing from one that is wrong.
    private let object: [String: Any]

    init?(_ data: Data) {
        guard let values = ToolArguments(data),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        self.values = values
        self.object = object
    }

    var safetyDecision: SafetyDecision? { SafetyDecision(in: object) }

    func isGiven(_ name: String) -> Bool { object[name].map { !($0 is NSNull) } ?? false }

    /// Pixels to scroll have the same range as a place. 1000 is the far edge.
    func place(_ name: String) throws(UnreadableStep) -> Int {
        guard let value = values.whole(name), (0...1000).contains(value) else {
            throw UnreadableStep(message: "\(name) has to be a whole number from 0 to 999.")
        }
        return min(value, 999)
    }

    func click(_ kind: ClickKind) throws(UnreadableStep) -> ComputerStep {
        try .click(x: place("x"), y: place("y"), kind)
    }

    /// False when it is missing.
    func flag(_ name: String) throws(UnreadableStep) -> Bool {
        guard isGiven(name) else { return false }
        guard let value = object[name] as? Bool else {
            throw UnreadableStep(message: "\(name) has to be true or false.")
        }
        return value
    }
}

/// What Google's own safety check says about a step.
struct SafetyDecision {
    /// Google's pages name only this value, and say in words that a step can
    /// also be regular, allowed or blocked.
    private static let allowed: Set = ["regular", "allowed", "allow"]

    private let decision, explanation: String

    /// Nil when the call has no decision.
    init?(in arguments: [String: Any]) {
        guard let value = arguments["safety_decision"], !(value is NSNull) else { return nil }
        let object = value as? [String: Any]
        decision = (object?["decision"] as? String ?? "").lowercased()
        explanation = object?["explanation"] as? String ?? ""
    }

    var isBlocked: Bool { decision.hasPrefix("block") }

    /// Anything that is not clearly allowed needs the user's yes. Nobody is
    /// asked about a blocked step, which is refused anyway.
    var confirm: String? {
        guard !isBlocked, !Self.allowed.contains(decision) else { return nil }
        return ApprovalText.cleaned(explanation, limit: 200) ?? "Google asks you to confirm this step."
    }
}

/// Google does not list its key names, so the usual spellings are all taken.
private enum KeyNames {
    /// Spelled without spaces, underscores and hyphens, in lower case.
    private static let names: [String: String] = {
        var names = [
            "enter": "return", "kpenter": "return", "numpadenter": "return", "esc": "escape",
            // On a Mac, the key with this name deletes backwards.
            "backspace": "delete", "del": "delete", "deleteforward": "forward_delete", "forwarddelete": "forward_delete",
            "spacebar": "space", "pgup": "pageup", "pgdn": "pagedown", "pgdown": "pagedown",
            "command": "cmd", "meta": "cmd", "super": "cmd", "win": "cmd", "windows": "cmd", "controlormeta": "cmd",
            "control": "ctrl", "alt": "option", "opt": "option", "fn": "function",
            "plus": "+", "minus": "-", "equal": "=", "equals": "=", "comma": ",", "period": ".", "dot": ".",
            "slash": "/", "backslash": "\\", "semicolon": ";", "apostrophe": "'", "quote": "'", "grave": "`",
            "backquote": "`", "bracketleft": "[", "bracketright": "]",
        ]
        for arrow in ["left", "right", "up", "down"] {
            names[arrow] = arrow
            names["arrow" + arrow] = arrow
        }
        for held in ["cmd", "command", "meta", "super", "ctrl", "control", "alt", "option", "shift"] {
            let name = names[held] ?? held
            for side in [held + "l", held + "r", held + "left", held + "right", "left" + held, "right" + held] {
                names[side] = name
            }
        }
        let same = ["return", "tab", "space", "escape", "delete", "home", "end", "pageup", "pagedown", "insert", "help",
                    "cmd", "ctrl", "option", "shift", "function"] + (1...20).map { "f\($0)" }
        for name in same { names[name] = name }
        return names
    }()

    /// Reads one key, or several joined with "+".
    static func read(_ text: String) throws(UnreadableStep) -> [String] {
        var parts = text.count == 1 ? [text] : text.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        // "cmd++" means the plus key.
        if parts.count > 2, parts.suffix(2) == ["", ""] { parts.replaceSubrange((parts.count - 2)..., with: ["+"]) }
        var keys: [String] = []
        for part in parts { keys.append(try name(of: part)) }
        return keys
    }

    private static func name(of part: String) throws(UnreadableStep) -> String {
        switch part {
        case " ": return "space"
        case "\n", "\r", "\r\n": return "return"
        case "\t": return "tab"
        default: break
        }
        let key = part.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if key.count == 1, !key.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) { return key }
        guard let name = names[key.filter { !" _-".contains($0) }] else {
            throw UnreadableStep(message: "There is no key \(ApprovalText.quoted(part) ?? "without a name").")
        }
        return name
    }
}
