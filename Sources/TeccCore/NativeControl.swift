import CoreGraphics
import Foundation
import Synchronization

public enum MouseButton: Sendable { case left, right, middle }

/// One event as macOS gets it.
public enum InputEvent: Sendable, Equatable {
    /// With no button pressed.
    case move(CGPoint)
    case drag(CGPoint)
    case button(MouseButton, isDown: Bool, at: CGPoint, clicks: Int)
    /// Presses and releases one key that stands for this text.
    case text(String)
    /// `held` are the modifiers that are down, by the names `RiskPolicy` uses.
    case key(String, isDown: Bool, held: Set<String>)
    /// In pixels, positive to the left and up as macOS counts.
    case scroll(dx: Int, dy: Int)
}

/// Gives events to macOS.
public protocol InputPoster: Sendable {
    /// Whether Shift has to be held for this key on this keyboard. Nil if it
    /// has no such key. Some keyboards have other keys while Command is held.
    func needsShift(for key: String, isCommand: Bool) -> Bool?
    /// Whether a password field, here or in another app, has macOS keep the
    /// keyboard to itself.
    func isKeyboardProtected() async -> Bool
    /// Returns at once.
    func post(_ event: InputEvent)
}

/// Works the Mac from this process.
///
/// One action runs at a time. Whatever ends it early, the button and keys that
/// it pressed are released before it returns.
public final class NativeControl: MacControl {
    private struct State {
        /// Changes at the start and end of each `cancelAll()`. A look from an
        /// earlier generation is unusable.
        var generation = 0
        var cancelling = 0
        var looks = 0
        var isActing = false
        var waiting: [CheckedContinuation<Void, Never>] = []
    }

    /// macOS takes no more of a text in one event.
    static let pieceLength = 20
    static let dragSteps = 20
    /// How often an app that does not answer in time is asked again.
    static let secondTries = 2

    private let poster: any InputPoster
    private let reader: any ScreenReader
    private let otherLook: @Sendable () async -> ScreenState?
    private let pause: @Sendable (Duration) async -> Void
    private let state = Mutex(State())

    /// `otherLook` describes the front window when macOS says nothing about it.
    /// Nil when it cannot, or not in time.
    public convenience init(
        poster: any InputPoster, reader: any ScreenReader, otherLook: @escaping @Sendable () async -> ScreenState?
    ) {
        self.init(poster: poster, reader: reader, otherLook: otherLook, pause: { try? await Task.sleep(for: $0) })
    }

    init(
        poster: any InputPoster, reader: any ScreenReader, otherLook: @escaping @Sendable () async -> ScreenState?,
        pause: @escaping @Sendable (Duration) async -> Void
    ) {
        self.poster = poster
        self.reader = reader
        self.otherLook = otherLook
        self.pause = pause
    }

    // MARK: - Looking

    public func look(for action: MacAction?) async throws -> ScreenState {
        let id = state.withLock { state in
            state.looks += 1
            return "\(state.generation).\(state.looks)"
        }
        let seen = try await read(at: action?.start)
        var controls = seen.controls
        var isComplete = seen.isComplete
        // Only about the same app: what is under a point need not be in front.
        if controls.isEmpty || Self.isBarePage(controls, for: action),
           let other = await otherLook(), other.bundleID == seen.bundleID {
            // The page itself is an answer too, if there is no better one.
            controls += Self.part(of: other.controls, for: action)
            isComplete = other.isComplete
        }
        return ScreenState(
            stateID: id, bundleID: seen.bundleID, appName: seen.appName, windowTitle: seen.windowTitle,
            controls: controls, isComplete: isComplete
        )
    }

    private func read(at point: CGPoint?) async throws -> ScreenState {
        for _ in 0..<Self.secondTries {
            if let seen = try? await reader.read(at: point) { return seen }
            try Task.checkCancellation()
            await pause(.milliseconds(100))
        }
        return try await reader.read(at: point)
    }

    /// Whether macOS names only the web page under a press. Then the page may
    /// not have said yet what is on it. Only a press is worth the longer look.
    private static func isBarePage(_ controls: [Control], for action: MacAction?) -> Bool {
        switch action {
        case .click, .drag: controls.last?.role == "web_area"
        case .move, .scroll, .type, .key, nil: false
        }
    }

    /// What the action has to do with. A risky button elsewhere in the window
    /// must not make every Return a question.
    private static func part(of controls: [Control], for action: MacAction?) -> [Control] {
        guard let point = action?.start else { return controls.filter(\.focused) }
        return controls.filter { $0.bounds?.contains(point) == true }
    }

    // MARK: - Acting

    public func perform(_ action: MacAction, in screen: ScreenState) async -> ActionOutcome {
        let steps: [Step]
        switch Self.steps(for: action, needsShift: poster.needsShift) {
        case .success(let all): steps = all
        case .failure(let problem): return .refused(problem.why)
        }
        let isText = RiskPolicy.entersText(action)
        if isText, await poster.isKeyboardProtected() { return Self.keyboardProtected }

        // One step: after a cancelAll() has begun nothing more gets past here,
        // and it waits for whatever got past before.
        let (generation, refusal) = state.withLock { state -> (Int, ActionOutcome?) in
            guard state.cancelling == 0, screen.stateID.hasPrefix("\(state.generation).") else {
                return (0, .refused("Tecc was interrupted after the last look. Look again."))
            }
            if state.isActing { return (0, .refused("Another action has not ended yet.")) }
            state.isActing = true
            return (state.generation, nil)
        }
        if let refusal { return refusal }
        let outcome = await carryOut(steps, isText: isText, in: generation)
        let waiting = state.withLock { state in
            state.isActing = false
            defer { state.waiting = [] }
            return state.waiting
        }
        for waiter in waiting { waiter.resume() }
        return outcome
    }

    private enum Step {
        case post(InputEvent)
        case wait(Int)
    }

    private struct Problem: Error { let why: String }

    private func carryOut(_ steps: [Step], isText: Bool, in generation: Int) async -> ActionOutcome {
        var pressed: [InputEvent] = []
        var place = CGPoint.zero
        var hasPosted = false
        var isDragging = false
        defer {
            // What is dragged must not land where nobody judged it. Escape lets
            // it go back.
            if isDragging, !pressed.isEmpty {
                for isDown in [true, false] { poster.post(.key("escape", isDown: isDown, held: [])) }
            }
            // In the order of a hand: what was pressed last goes up first.
            for event in pressed.reversed() { poster.post(event.released(at: place)) }
        }

        for step in steps {
            if case .wait(let milliseconds) = step {
                await pause(.milliseconds(milliseconds))
                continue
            }
            guard case .post(let event) = step else { continue }
            // As late as possible, because the focus can move to a password
            // field at any time, also between two pieces of a text.
            if isText, hasPosted, event.isPress, await poster.isKeyboardProtected() { return .unknown }
            // Also a key's release waits for `defer` then, in the right order.
            guard !Task.isCancelled, state.withLock({ $0.generation }) == generation else {
                return hasPosted ? .unknown : .refused("Tecc was interrupted before this step.")
            }
            poster.post(event)
            hasPosted = true
            place = event.place ?? place
            if case .drag = event { isDragging = true }
            if event.isHeldDown { pressed.append(event) }
            if event.isRelease { pressed.removeAll { $0.isSameKey(as: event) } }
        }
        return .done
    }

    private static let keyboardProtected = ActionOutcome.refused(
        "Nothing was typed: a password field, or another app, is protecting the keyboard. "
            + "The user may have to leave the password field, or that app."
    )

    /// Everything the action does, or why it cannot be done.
    private static func steps(for action: MacAction, needsShift: (String, Bool) -> Bool?) -> Result<[Step], Problem> {
        let nowhere = Result<[Step], Problem>.failure(Problem(why: "That is not a point on the screen."))
        switch action {
        case .move(let point):
            guard let point = RiskPolicy.landingPoint(point) else { return nowhere }
            return .success([.post(.move(point))])
        case .click(let point, let kind):
            guard let point = RiskPolicy.landingPoint(point) else { return nowhere }
            return .success(click(at: point, kind))
        case .drag(let from, let to):
            guard let from = RiskPolicy.landingPoint(from), let to = RiskPolicy.landingPoint(to) else { return nowhere }
            return .success(drag(from: from, to: to))
        case .scroll(let point, let direction, let amount):
            guard let point = RiskPolicy.landingPoint(point) else { return nowhere }
            guard amount > 0 else { return .failure(Problem(why: "There is nothing to scroll.")) }
            return .success(scroll(at: point, direction, amount))
        case .key(let names):
            let keys = RiskPolicy.pressed(names)
            guard !keys.isEmpty else { return .failure(Problem(why: "There is no key to press.")) }
            let isCommand = keys.contains("cmd")
            var isShifted = false
            for key in keys {
                guard let shift = needsShift(key, isCommand) else {
                    return .failure(Problem(why: "This keyboard has no key \(ApprovalText.quoted(key) ?? "like that")."))
                }
                isShifted = isShifted || shift
            }
            // It has to stay the shortcut that was judged. So never for a letter,
            // see `KeyLayout`, nor with another key, which would get Shift too.
            if isShifted, !keys.contains("shift"), Set(keys).subtracting(RiskPolicy.heldKeys).count > 1 {
                return .failure(Problem(why: "Press one key at a time."))
            }
            return .success(press(isShifted ? RiskPolicy.pressed(names + ["shift"]) : keys))
        case .type(let text):
            guard let text = typeable(text) else { return .failure(Problem(why: "The text holds a control character.")) }
            guard !text.isEmpty else { return .failure(Problem(why: "There is no text to type.")) }
            return .success(type(text))
        }
    }

    // MARK: - The mouse

    private static func click(at point: CGPoint, _ kind: ClickKind) -> [Step] {
        let (button, times): (MouseButton, Int) = switch kind {
        case .single: (.left, 1)
        case .double: (.left, 2)
        case .triple: (.left, 3)
        case .right: (.right, 1)
        case .middle: (.middle, 1)
        }
        // Apps want to see the pointer arrive before it presses.
        var steps: [Step] = [.post(.move(point)), .wait(30)]
        for count in 1...times {
            if count > 1 { steps.append(.wait(40)) }
            steps += [
                .post(.button(button, isDown: true, at: point, clicks: count)), .wait(20),
                .post(.button(button, isDown: false, at: point, clicks: count)),
            ]
        }
        return steps
    }

    private static func drag(from: CGPoint, to: CGPoint) -> [Step] {
        var steps: [Step] = [
            .post(.move(from)), .wait(30), .post(.button(.left, isDown: true, at: from, clicks: 1)), .wait(100),
        ]
        for step in 1...dragSteps {
            let part = Double(step) / Double(dragSteps)
            let point = CGPoint(
                x: (from.x + (to.x - from.x) * part).rounded(), y: (from.y + (to.y - from.y) * part).rounded())
            steps += [.post(.drag(point)), .wait(12)]
        }
        // What is under the pointer needs a moment to say that it takes the drop.
        return steps + [.wait(150), .post(.button(.left, isDown: false, at: to, clicks: 1))]
    }

    private static func scroll(at point: CGPoint, _ direction: ScrollDirection, _ amount: Int) -> [Step] {
        var steps: [Step] = [.post(.move(point)), .wait(30)]
        // Some apps cut one big step short.
        var left = min(amount, 10_000)
        while left > 0 {
            let part = min(left, 100)
            left -= part
            let event: InputEvent = switch direction {
            case .up: .scroll(dx: 0, dy: part)
            case .down: .scroll(dx: 0, dy: -part)
            case .left: .scroll(dx: part, dy: 0)
            case .right: .scroll(dx: -part, dy: 0)
            }
            steps += [.post(event), .wait(10)]
        }
        return steps
    }

    // MARK: - The keyboard

    private static func press(_ keys: [String]) -> [Step] {
        var held: Set<String> = []
        var steps: [Step] = []
        for key in keys {
            if RiskPolicy.heldKeys.contains(key) { held.insert(key) }
            steps += [.post(.key(key, isDown: true, held: held)), .wait(10)]
        }
        for key in keys.reversed() {
            held.remove(key)
            steps += [.post(.key(key, isDown: false, held: held)), .wait(5)]
        }
        return steps
    }

    /// In short pieces, so that little is left to type after a stop.
    private static func type(_ text: String) -> [Step] {
        var steps: [Step] = []
        var piece = ""
        func endPiece() {
            if !piece.isEmpty { steps += [.post(.text(piece)), .wait(10)] }
            piece = ""
        }
        for character in text {
            switch character {
            case "\n", "\t":
                endPiece()
                steps += press([character == "\n" ? "return" : "tab"])
            default:
                if piece.utf16.count + character.utf16.count > pieceLength { endPiece() }
                if character.utf16.count <= pieceLength {
                    piece.append(character)
                    continue
                }
                // A pile of accents on one letter. macOS would cut it off.
                for scalar in character.unicodeScalars {
                    if piece.utf16.count + scalar.utf16.count > pieceLength { endPiece() }
                    piece.unicodeScalars.append(scalar)
                }
            }
        }
        endPiece()
        return steps
    }

    /// The text with one newline per line end, or nil if it holds any other
    /// control character than newline and tab: apps take Backspace or Escape
    /// for a key, which `RiskPolicy` would never see.
    private static func typeable(_ text: String) -> String? {
        // By code point: Swift takes "\r\n" for one character.
        var result = String.UnicodeScalarView()
        var previous: Unicode.Scalar?
        for scalar in text.unicodeScalars {
            if scalar == "\r" {
                result.append("\n")
            } else if scalar == "\n" || scalar == "\t" || scalar.properties.generalCategory != .control {
                if !(scalar == "\n" && previous == "\r") { result.append(scalar) }
            } else {
                return nil
            }
            previous = scalar
        }
        return String(result)
    }

    // MARK: - Stopping

    /// Ends the running action before its next event, without waiting for it.
    /// May be called from any thread, also the event tap's.
    public func interrupt() { state.withLock { $0.generation += 1 } }

    public func cancelAll() async {
        state.withLock { state in
            state.generation += 1
            state.cancelling += 1
        }
        await withCheckedContinuation { done in
            let isOver = state.withLock { state in
                if state.isActing { state.waiting.append(done) }
                return !state.isActing
            }
            if isOver { done.resume() }
        }
        state.withLock { state in
            state.generation += 1
            state.cancelling -= 1
        }
    }
}

extension InputEvent {
    fileprivate var place: CGPoint? {
        switch self {
        case .move(let point), .drag(let point), .button(_, _, let point, _): point
        case .text, .key, .scroll: nil
        }
    }

    /// Down until something releases it.
    fileprivate var isHeldDown: Bool {
        switch self {
        case .button(_, let isDown, _, _), .key(_, let isDown, _): isDown
        case .move, .drag, .text, .scroll: false
        }
    }

    fileprivate var isRelease: Bool {
        switch self {
        case .button(_, let isDown, _, _), .key(_, let isDown, _): !isDown
        case .move, .drag, .text, .scroll: false
        }
    }

    fileprivate var isPress: Bool { if case .text = self { true } else { isHeldDown } }

    fileprivate func isSameKey(as other: InputEvent) -> Bool {
        switch (self, other) {
        case (.button(let one, _, _, _), .button(let two, _, _, _)): one == two
        case (.key(let one, _, _), .key(let two, _, _)): one == two
        default: false
        }
    }

    /// The button goes up where the pointer is.
    fileprivate func released(at place: CGPoint) -> InputEvent {
        switch self {
        case .button(let button, _, _, let clicks): .button(button, isDown: false, at: place, clicks: clicks)
        case .key(let key, _, let held): .key(key, isDown: false, held: held.subtracting([key]))
        case .move, .drag, .text, .scroll: self
        }
    }
}
