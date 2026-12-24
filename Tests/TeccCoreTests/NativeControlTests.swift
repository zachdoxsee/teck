import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import TeccCore

/// Only writes down what would go to macOS.
private final class Poster: InputPoster {
    struct State {
        var events: [InputEvent] = []
        var isProtected = false
        var onPost: (@Sendable (Int) -> Void)?
    }
    let state = Mutex(State())
    var events: [InputEvent] { state.withLock { $0.events } }

    func needsShift(for key: String, isCommand: Bool) -> Bool? { key == "nokey" ? nil : key == "?" }
    func isKeyboardProtected() async -> Bool { state.withLock { $0.isProtected } }
    func post(_ event: InputEvent) {
        let (count, onPost) = state.withLock { state in
            state.events.append(event)
            return (state.events.count, state.onPost)
        }
        onPost?(count)
    }
    /// Runs directly after so many events.
    func after(_ number: Int, _ work: @escaping @Sendable () -> Void) {
        state.withLock { $0.onPost = { if $0 == number { work() } } }
    }
    func protect() { state.withLock { $0.isProtected = true } }
}

private final class Reader: ScreenReader {
    struct Silent: Error {}
    /// How many more reads fail, as those of an app that does not answer.
    let silence = Mutex(0)
    let screen = Mutex(front())
    let points = Mutex<[CGPoint?]>([])
    func read(at point: CGPoint?) async throws -> ScreenState {
        points.withLock { $0.append(point) }
        if silence.withLock({ $0 -= 1; return $0 >= 0 }) { throw Silent() }
        return screen.withLock { $0 }
    }
    func typingApp() async -> String? { nil }
}

private func front(_ controls: [Control] = [], bundle: String = "com.apple.Notes", complete: Bool = true) -> ScreenState {
    ScreenState(stateID: "", bundleID: bundle, appName: "Notes", windowTitle: "W", controls: controls, isComplete: complete)
}
private func control(_ name: String, at x: Double = 0, focused: Bool = false) -> Control {
    Control(ref: name, role: "button", name: name, actions: ["press"], bounds: CGRect(x: x, y: 0, width: 50, height: 50),
            protected: false, enabled: true, focused: focused)
}

private let here = CGPoint(x: 10, y: 20)
private let there = CGPoint(x: 110, y: 40)
private let every: [MacAction] = [
    .click(here), .click(here, .triple), .drag(from: here, to: there), .move(here), .type("hello"), .key(["cmd", "a"]),
    .scroll(at: here, direction: .down, amount: 250),
]

@Suite(.timeLimit(.minutes(1))) struct NativeControlTests {
    private let poster = Poster()
    private let reader = Reader()

    private func makeControl(
        other: ScreenState? = nil, pause: @escaping @Sendable (Duration) async -> Void = { _ in }
    ) -> NativeControl {
        NativeControl(poster: poster, reader: reader, otherLook: { other }, pause: pause)
    }
    private func perform(_ action: MacAction) async throws -> ActionOutcome {
        let native = makeControl()
        return await native.perform(action, in: try await native.look(for: action))
    }
    private func isRefused(_ outcome: ActionOutcome) -> Bool { if case .refused = outcome { true } else { false } }

    /// What is still down after all of the events.
    private var stillDown: [String] {
        var down: [String] = []
        for event in poster.events {
            let (name, isDown): (String, Bool)
            switch event {
            case .button(let button, let isPressed, _, _): (name, isDown) = ("\(button)", isPressed)
            case .key(let key, let isPressed, _): (name, isDown) = (key, isPressed)
            default: continue
            }
            if isDown { down.append(name) } else { down.removeAll { $0 == name } }
        }
        return down
    }

    // MARK: - The mouse

    @Test(arguments: [
        (ClickKind.single, MouseButton.left, 1), (.double, .left, 2), (.triple, .left, 3), (.right, .right, 1),
        (.middle, .middle, 1),
    ])
    func aClickMovesThereAndPresses(kind: ClickKind, button: MouseButton, times: Int) async throws {
        #expect(try await perform(.click(here, kind)) == .done)
        #expect(poster.events == [.move(here)] + (1...times).flatMap { count in
            [true, false].map { InputEvent.button(button, isDown: $0, at: here, clicks: count) }
        })
    }

    @Test func aDragGoesThereInSmallSteps() async throws {
        #expect(try await perform(.drag(from: here, to: there)) == .done)
        let events = poster.events
        #expect(events.prefix(2) == [.move(here), .button(.left, isDown: true, at: here, clicks: 1)])
        #expect(events.suffix(2) == [.drag(there), .button(.left, isDown: false, at: there, clicks: 1)])
        #expect(events.count == NativeControl.dragSteps + 3)
    }

    @Test(arguments: [
        (ScrollDirection.up, [100, 100, 50], true), (.down, [-100, -100, -50], true), (.left, [100, 100, 50], false),
        (.right, [-100, -100, -50], false),
    ])
    func scrollingIsDoneInParts(direction: ScrollDirection, parts: [Int], isVertical: Bool) async throws {
        #expect(try await perform(.scroll(at: here, direction: direction, amount: 250)) == .done)
        #expect(poster.events == [.move(here)] + parts.map { isVertical ? .scroll(dx: 0, dy: $0) : .scroll(dx: $0, dy: 0) })
    }

    // MARK: - The keyboard

    @Test func keysAreHeldInTheOrderTheyWereJudged() async throws {
        #expect(try await perform(.key(["s", "Command", "shift"])) == .done)
        #expect(poster.events == [
            .key("cmd", isDown: true, held: ["cmd"]), .key("shift", isDown: true, held: ["cmd", "shift"]),
            .key("s", isDown: true, held: ["cmd", "shift"]), .key("s", isDown: false, held: ["cmd", "shift"]),
            .key("shift", isDown: false, held: ["cmd"]), .key("cmd", isDown: false, held: []),
        ])
    }

    @Test func shiftIsAddedWhereTheKeyboardNeedsIt() async throws {
        #expect(try await perform(.key(["cmd", "?"])) == .done)
        #expect(poster.events == [
            .key("cmd", isDown: true, held: ["cmd"]), .key("shift", isDown: true, held: ["cmd", "shift"]),
            .key("?", isDown: true, held: ["cmd", "shift"]), .key("?", isDown: false, held: ["cmd", "shift"]),
            .key("shift", isDown: false, held: ["cmd"]), .key("cmd", isDown: false, held: []),
        ])
    }

    /// It would log the user out, and nobody was asked about that.
    @Test func anAddedShiftNeverReachesAnotherKey() async throws {
        #expect(isRefused(try await perform(.key(["cmd", "q", "?"]))))
        #expect(poster.events.isEmpty)
    }

    @Test func textGoesInPiecesOfTwentyCharacters() async throws {
        let text = String(repeating: "abcdefghij", count: 4) + "xyz"
        #expect(try await perform(.type(text)) == .done)
        #expect(poster.events == [.text(String(text.prefix(20))), .text(String(text.prefix(20))), .text("xyz")])
    }

    @Test func aCharacterIsNotCutInTwo() async throws {
        let family = "👨‍👩‍👧‍👦", text = String(repeating: "a", count: 15) + family
        #expect(try await perform(.type(text)) == .done)
        #expect(poster.events == [.text(String(repeating: "a", count: 15)), .text(family)])
        let pile = "e" + String(repeating: "\u{301}", count: 50)
        #expect(try await perform(.type(pile)) == .done)
        let pieces = poster.events.dropFirst(2).map { if case .text(let piece) = $0 { piece } else { "?" } }
        #expect(pieces.allSatisfy { $0.utf16.count <= 20 })
        #expect(pieces.joined().unicodeScalars.elementsEqual(pile.unicodeScalars))
    }

    @Test func lineEndsAndTabsAreKeys() async throws {
        #expect(try await perform(.type("a\r\nb\rc\t")) == .done)
        func key(_ name: String) -> [InputEvent] { [true, false].map { .key(name, isDown: $0, held: []) } }
        let expected: [[InputEvent]] = [
            [.text("a")], key("return"), [.text("b")], key("return"), [.text("c")], key("tab"),
        ]
        #expect(poster.events == expected.flatMap { $0 })
    }

    @Test(arguments: (Array(0...0x1F) + Array(0x7F...0x9F) as [UInt32]).filter { ![9, 10, 13].contains($0) })
    func controlCharactersAreNeverSent(code: UInt32) async throws {
        #expect(isRefused(try await perform(.type("a" + String(Unicode.Scalar(code)!)))))
        #expect(poster.events.isEmpty)
    }

    @Test(arguments: [
        MacAction.key([]), .key(["cmd", "nokey"]), .type(""), .scroll(at: here, direction: .up, amount: 0),
        .click(CGPoint(x: Double.nan, y: 0)), .drag(from: here, to: CGPoint(x: 0, y: Double.infinity)),
    ])
    func impossibleActionsAreRefused(action: MacAction) async throws {
        #expect(isRefused(try await perform(action)))
        #expect(poster.events.isEmpty)
    }

    // MARK: - Protected keyboards

    @Test(arguments: [MacAction.type("a"), .key(["a"]), .key(["cmd", "v"])])
    func nothingIsTypedWhileTheKeyboardIsProtected(action: MacAction) async throws {
        poster.protect()
        #expect(isRefused(try await perform(action)))
        #expect(poster.events.isEmpty)
    }

    @Test(arguments: [MacAction.click(here), .key(["tab"]), .key(["escape"])])
    func otherActionsGoOnWhileTheKeyboardIsProtected(action: MacAction) async throws {
        poster.protect()
        #expect(try await perform(action) == .done)
    }

    /// The focus can move to a password field at any time.
    @Test func theKeyboardIsCheckedBeforeEachPiece() async throws {
        poster.after(1) { [poster] in poster.protect() }
        #expect(try await perform(.type(String(repeating: "a", count: 60))) == .unknown)
        #expect(poster.events.count == 1)
    }

    // MARK: - Stopping

    /// After any of its events, and whatever was pressed is released.
    @Test(arguments: every)
    func nothingIsPressedAfterAStopAndNothingStaysDown(action: MacAction) async throws {
        _ = try await perform(action)
        let whole = poster.events
        for number in 1..<max(whole.count, 2) {
            poster.state.withLock { $0 = .init() }
            let native = makeControl()
            let screen = try await native.look(for: action)
            poster.after(number) { native.interrupt() }
            let outcome = await native.perform(action, in: screen)
            let isWhole = whole.count == 1
            #expect(outcome == (isWhole ? .done : .unknown))
            #expect(stillDown.isEmpty)
            // Only releases come after it, and the Escape that ends a drag.
            #expect(poster.events.dropFirst(number).allSatisfy {
                switch $0 {
                case .key("escape", _, _): if case .drag = action { true } else { false }
                case .button(_, let isDown, _, _), .key(_, let isDown, _): !isDown
                default: false
                }
            })
        }
    }

    @Test func aStoppedDragLetsGoWhereItIs() async throws {
        let native = makeControl()
        let screen = try await native.look(for: nil)
        poster.after(5) { native.interrupt() }
        #expect(await native.perform(.drag(from: here, to: there), in: screen) == .unknown)
        guard case .drag(let last) = poster.events[4] else { return #expect(Bool(false)) }
        // Escape first, so that nothing is dropped there.
        #expect(poster.events.dropFirst(5) == [
            .key("escape", isDown: true, held: []), .key("escape", isDown: false, held: []),
            .button(.left, isDown: false, at: last, clicks: 1),
        ])
    }

    @Test func aDragStoppedBeforeItMovesNeedsNoEscape() async throws {
        let native = makeControl()
        let screen = try await native.look(for: nil)
        poster.after(2) { native.interrupt() }
        #expect(await native.perform(.drag(from: here, to: there), in: screen) == .unknown)
        #expect(poster.events.dropFirst(2) == [.button(.left, isDown: false, at: here, clicks: 1)])
    }

    @Test func aStopBetweenThePiecesOfATextIsTheEndOfIt() async throws {
        let native = makeControl()
        let screen = try await native.look(for: nil)
        poster.after(2) { native.interrupt() }
        #expect(await native.perform(.type(String(repeating: "a", count: 100)), in: screen) == .unknown)
        #expect(poster.events.count == 2)
    }

    /// It is known only then that nothing more is posted.
    @Test func cancelAllWaitsForTheRunningAction() async throws {
        let (pauses, paused) = AsyncStream.makeStream(of: Void.self)
        let (ends, end) = AsyncStream.makeStream(of: Void.self)
        let native = makeControl { _ in
            paused.yield()
            for await _ in ends { return }
        }
        let screen = try await native.look(for: nil)
        async let outcome = native.perform(.click(here), in: screen)
        for await _ in pauses { break }
        let isOver = Mutex(false)
        let cancelling = Task {
            await native.cancelAll()
            isOver.withLock { $0 = true }
        }
        for _ in 0..<200 { await Task.yield() }
        #expect(!isOver.withLock { $0 })
        end.finish()
        await cancelling.value
        let events = poster.events
        #expect(await outcome == .unknown)
        #expect(events == [.move(here)])
        #expect(poster.events == events)
    }

    @Test(arguments: every)
    func aLookFromBeforeAStopCannotBeUsed(action: MacAction) async throws {
        let native = makeControl()
        let screen = try await native.look(for: action)
        await native.cancelAll()
        #expect(isRefused(await native.perform(action, in: screen)))
        #expect(isRefused(await native.perform(action, in: front())))
        #expect(poster.events.isEmpty)
        #expect(await native.perform(action, in: try await native.look(for: action)) == .done)
    }

    @Test func aCancelledTaskPostsNothing() async throws {
        let native = makeControl()
        let screen = try await native.look(for: nil)
        let outcome = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await native.perform(.click(here), in: screen)
        }.value
        #expect(isRefused(outcome))
        #expect(poster.events.isEmpty)
    }

    @Test func aSecondActionMeanwhileIsRefused() async throws {
        let second = Mutex<ActionOutcome?>(nil)
        let box = Mutex<(NativeControl, ScreenState)?>(nil)
        let native = makeControl { _ in
            guard second.withLock({ $0 == nil }), let (native, screen) = box.withLock({ $0 }) else { return }
            let outcome = await native.perform(.move(there), in: screen)
            second.withLock { $0 = outcome }
        }
        let screen = try await native.look(for: nil)
        box.withLock { $0 = (native, screen) }
        #expect(await native.perform(.click(here), in: screen) == .done)
        box.withLock { $0 = nil }
        #expect(second.withLock { $0 } == .refused("Another action has not ended yet."))
        #expect(!poster.events.contains(.move(there)))
    }

    // MARK: - Looking

    @Test func itLooksWhereTheActionGoes() async throws {
        let native = makeControl()
        for action in [MacAction.click(here), .drag(from: here, to: there), .type("a"), nil] {
            _ = try await native.look(for: action)
        }
        #expect(reader.points.withLock { $0 } == [here, here, nil, nil])
    }

    @Test func theOtherLookIsForWhenMacOSSaysNothing() async throws {
        let other = front([control("Near"), control("Far", at: 200), control("Focused", at: 300, focused: true)], complete: false)
        let native = makeControl(other: other)
        #expect(try await native.look(for: .click(here)).controls.map(\.name) == ["Near"])
        #expect(try await native.look(for: .type("a")).controls.map(\.name) == ["Focused"])
        #expect(try await native.look(for: nil).isComplete == false)
        reader.screen.withLock { $0 = front([control("Own")]) }
        #expect(try await native.look(for: .click(here)).controls.map(\.name) == ["Own"])
    }

    @Test func anAppThatIsSlowIsAskedAgain() async throws {
        reader.screen.withLock { $0 = front([control("Send")]) }
        reader.silence.withLock { $0 = NativeControl.secondTries }
        #expect(try await makeControl().look(for: .click(here)).controls.map(\.name) == ["Send"])
    }

    /// Not as if nothing were there: a missing "Send" would not show.
    @Test(arguments: [MacAction.click(here), .key(["return"])])
    func anAppThatStaysSilentIsNotAnEmptyScreen(action: MacAction) async {
        reader.silence.withLock { $0 = 100 }
        let native = makeControl(other: front())
        await #expect(throws: Reader.Silent.self) { try await native.look(for: action) }
        #expect(reader.points.withLock { $0.count } == NativeControl.secondTries + 1)
    }

    @Test func aBarePageIsLookedAtAgainForAPressOnly() async throws {
        let page = Control(ref: "p", role: "web_area", name: "Page", actions: [], bounds: nil, protected: false,
                           enabled: true, focused: false)
        reader.screen.withLock { $0 = front([page]) }
        let native = makeControl(other: front([control("Send")]))
        #expect(try await native.look(for: .click(here)).controls.map(\.name) == ["Page", "Send"])
        #expect(try await native.look(for: .scroll(at: here, direction: .down, amount: 1)).controls == [page])
        // With no better answer, the page is one.
        #expect(try await makeControl().look(for: .click(here)).controls == [page])
        #expect(try await makeControl(other: front()).look(for: .click(here)).controls == [page])
    }

    /// What is under a point need not be in front.
    @Test func theOtherLookAtAnotherAppIsNotUsed() async throws {
        let native = makeControl(other: front([control("Near")], bundle: "com.apple.mail"))
        let seen = try await native.look(for: .click(here))
        #expect(seen.controls.isEmpty && seen.bundleID == "com.apple.Notes")
    }
}
