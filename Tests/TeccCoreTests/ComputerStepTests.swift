import Foundation
import Testing
@testable import TeccCore

struct ComputerStepTests {
    private func read(_ name: String, _ arguments: String = "{}") throws -> ComputerStep {
        try ComputerStep(ModelCall(id: "1", name: name, arguments: Data(arguments.utf8)))
    }

    private func problem(_ name: String, _ arguments: String = "{}") -> String? {
        do {
            _ = try read(name, arguments)
            return nil
        } catch {
            return (error as? UnreadableStep)?.message
        }
    }

    @Test(arguments: [
        ("click", ClickKind.single), ("double_click", .double), ("triple_click", .triple),
        ("right_click", .right), ("middle_click", .middle),
    ])
    func clicks(name: String, kind: ClickKind) throws {
        #expect(try read(name, #"{"x": 0, "y": 1000}"#) == .click(x: 0, y: 999, kind))
        #expect(try read(name, #"{"x": 0, "y": 999, "intent": "Press it"}"#) == .click(x: 0, y: 999, kind))
    }

    @Test func otherPointerSteps() throws {
        #expect(try read("move", #"{"x": 5, "y": 6}"#) == .move(x: 5, y: 6))
        #expect(
            try read("drag_and_drop", #"{"start_x": 1, "start_y": 2, "end_x": 3, "end_y": 4}"#)
                == .drag(fromX: 1, fromY: 2, toX: 3, toY: 4))
        #expect(
            try read("scroll", #"{"x": 1, "y": 2, "direction": "left", "magnitude_in_pixels": 50}"#)
                == .scroll(x: 1, y: 2, .left, pixels: 50))
        #expect(
            try read("scroll", #"{"x": 1, "y": 2, "direction": "down"}"#) == .scroll(x: 1, y: 2, .down, pixels: 300))
    }

    @Test func typing() throws {
        #expect(try read("type", #"{"text": "Hi\n"}"#) == .type("Hi\n", pressEnter: false))
        #expect(try read("type", #"{"text": "Hi", "press_enter": true}"#) == .type("Hi", pressEnter: true))
        #expect(try read("type", #"{"text": "Hi", "press_enter": null}"#) == .type("Hi", pressEnter: false))
    }

    /// Google's sample clicks first when there is a place. Without the click,
    /// the text would go somewhere else.
    @Test func typingAtAPlaceIsNotReadAsPlainTyping() {
        #expect(problem("type", #"{"text": "Hi", "x": 1, "y": 2}"#)?.contains("click") == true)
    }

    @Test func otherSteps() throws {
        #expect(try read("open_app", #"{"name": " Notes "}"#) == .openApp("Notes"))
        #expect(try read("answer", #"{"text": "It is 3 pm."}"#) == .answer("It is 3 pm."))
        #expect(try read("take_screenshot") == .screenshot)
        #expect(try read("wait") == .wait(1))
        #expect(try read("wait", #"{"seconds": 0.5}"#) == .wait(0.5))
        #expect(try read("wait", #"{"seconds": 60}"#) == .wait(5))
    }

    @Test(arguments: [
        (#"["cmd", "s"]"#, ["cmd", "s"]), (#""cmd+s""#, ["cmd", "s"]), (#""Meta + Shift + P""#, ["cmd", "shift", "p"]),
        (#"["Control", "Alt", "ArrowLeft"]"#, ["ctrl", "option", "left"]), (#"["ctrl+a"]"#, ["ctrl", "a"]),
        (#""cmd++""#, ["cmd", "+"]), (#"["cmd", "+"]"#, ["cmd", "+"]), (#"["cmd", "minus"]"#, ["cmd", "-"]),
        (#"["Super_L", "space"]"#, ["cmd", "space"]),
    ])
    func hotkeys(keys: String, expected: [String]) throws {
        #expect(try read("hotkey", #"{"keys": \#(keys)}"#) == .key(expected))
    }

    @Test(arguments: [
        ("Enter", "return"), ("Return", "return"), ("KP_Enter", "return"), ("Escape", "escape"), ("Esc", "escape"),
        ("Tab", "tab"), (" ", "space"), ("Backspace", "delete"), ("Delete", "delete"),
        ("forward_delete", "forward_delete"), ("ArrowUp", "up"), ("Down", "down"), ("Page_Down", "pagedown"),
        ("PageUp", "pageup"), ("page up", "pageup"), ("Home", "home"), ("F5", "f5"), ("a", "a"), ("é", "é"), ("+", "+"),
    ])
    func keyNames(google: String, tecc: String) throws {
        #expect(try read("press_key", #"{"key": "\#(google)"}"#) == .key([tecc]))
    }

    /// The policy and the step must agree on what is pressed.
    @Test func thePolicyLeavesTheNamesAsTheyAre() throws {
        for key in ["Enter", "Meta", "Alt", "Backspace", "forward_delete", "PageUp", "Escape", "fn", "Control"] {
            guard case .key(let names) = try read("press_key", #"{"key": "\#(key)"}"#) else {
                Issue.record("\(key) was not read as a key")
                continue
            }
            #expect(RiskPolicy.normalise(names) == names)
        }
    }

    @Test(arguments: [
        "click", "double_click", "triple_click", "right_click", "middle_click", "move", "drag_and_drop", "scroll",
        "type", "press_key", "hotkey", "open_app", "answer",
    ])
    func missingArgumentsAreExplained(name: String) {
        #expect(problem(name)?.isEmpty == false)
    }

    @Test(arguments: [
        ("click", #"{"x": 1001, "y": 5}"#), ("click", #"{"x": -1, "y": 5}"#), ("click", #"{"x": "5", "y": 5}"#),
        ("click", #"{"x": 1.5, "y": 5}"#), ("click", #"{"x": 1e999, "y": 5}"#), ("click", "[]"), ("click", "nonsense"),
        ("drag_and_drop", #"{"start_x": 1, "start_y": 2, "end_x": 3, "end_y": 1001}"#),
        ("scroll", #"{"x": 1, "y": 2, "direction": "sideways"}"#),
        ("scroll", #"{"x": 1, "y": 2, "direction": "up", "magnitude_in_pixels": -5}"#),
        ("scroll", #"{"x": 1, "y": 2, "direction": "up", "magnitude_in_pixels": 1001}"#),
        ("scroll", #"{"x": 1, "y": 2, "direction": "up", "magnitude_in_pixels": "far"}"#),
        ("type", #"{"text": 5}"#), ("type", #"{"text": "Hi", "press_enter": "yes"}"#),
        ("wait", #"{"seconds": -1}"#), ("wait", #"{"seconds": "long"}"#),
        ("press_key", #"{"key": ""}"#), ("press_key", #"{"key": "warp"}"#), ("press_key", #"{"key": "\u0003"}"#),
        ("hotkey", #"{"keys": []}"#), ("hotkey", #"{"keys": ["cmd", ""]}"#), ("hotkey", #"{"keys": "cmd+"}"#),
        ("hotkey", #"{"keys": [1]}"#), ("open_app", #"{"name": "  "}"#), ("answer", #"{"text": " \n"}"#), ("answer", #"{"text": 3}"#),
        ("mouse_down", #"{"x": 1, "y": 1}"#), ("navigate", #"{"url": "https://example.com"}"#), ("", "{}"),
    ])
    func badCallsAreExplainedToTheModel(name: String, arguments: String) {
        #expect(problem(name, arguments)?.isEmpty == false)
    }

    @Test func aBlockedStepIsNotRead() {
        let blocked = #"{"x": 1, "y": 1, "safety_decision": {"decision": "blocked", "explanation": "No"}}"#
        #expect(problem("click", blocked)?.contains("blocked") == true)
        #expect(problem("click", #"{"x": 1, "y": 1, "safety_decision": {"decision": "require_confirmation"}}"#) == nil)
    }
}
