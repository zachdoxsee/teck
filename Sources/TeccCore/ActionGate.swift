import CoreGraphics

/// What the user is asked and shown. The texts hold untrusted names and text
/// that are already made safe to show. They must be shown whole, as plain text.
public protocol UserPrompts: Sendable {
    /// Asks for Allow. False for anything else.
    func approve(_ summary: String) async -> Bool
    /// Tells the user what happens next, and where. The action waits for this.
    func willAct(_ summary: String, outline: CGRect?) async
}

/// The only route from the model to the Mac.
public actor ActionGate {
    /// Password managers, and Tecc itself.
    public static let defaultExclusions: Set<String> = [
        "com.apple.Passwords", "com.apple.keychainaccess", "com.1password.1password", "com.bitwarden.desktop",
        "local.tecc.app",
    ]

    private struct Refusal: Error { let message: String }

    /// An action that was matched to one look and judged.
    private struct Step {
        let action: MacAction
        let state: ScreenState
        let target: Control?
        /// How many controls in the look have the target's role and name.
        let lookalikes: Int
        /// What happens, and the same with the reason for asking, if there is one.
        let summary: String, question: String?
    }

    private let control: MacControl
    private let policy: RiskPolicy
    private let latch: StopLatch
    private let prompts: UserPrompts
    private let excluded: Set<String>
    private var isBusy = false

    /// `excluded` holds the bundle IDs of apps that are never read or touched.
    public init(control: MacControl, policy: RiskPolicy, latch: StopLatch, prompts: UserPrompts, excluded: Set<String>) {
        self.control = control
        self.policy = policy
        self.latch = latch
        self.prompts = prompts
        self.excluded = Set(excluded.map { $0.lowercased() })
    }

    /// Nil when an excluded app is in front.
    public func look() async throws -> ScreenState? {
        let state = try await control.look()
        return isExcluded(state) ? nil : state
    }

    /// Carries out one action, at most once, if the screen still is as the
    /// model saw it, the policy allows it and the user does not object.
    ///
    /// `.refused` means that nothing was sent, `.unknown` that something may
    /// have been. One action at a time: another one is refused meanwhile.
    /// Cancelling the caller's task refuses it, unless it has already been sent.
    public func perform(_ action: MacAction, seen: ScreenState, modelSaysRisky: Bool) async -> ActionOutcome {
        await perform(action, seen: seen, modelSaysRisky: modelSaysRisky) { _ in }
    }

    /// `asking` gets true before the user is asked and false once they answered.
    func perform(
        _ action: MacAction, seen: ScreenState, modelSaysRisky: Bool, asking: @Sendable (Bool) async -> Void
    ) async -> ActionOutcome {
        guard !isBusy else { return .refused("Another action has not ended yet.") }
        isBusy = true
        defer { isBusy = false }

        // Counted, so that a stop still ends this action after the user resumed.
        let stops = latch.stopCount
        func checkStop() throws(Refusal) {
            if latch.isStopped || latch.stopCount != stops { throw Refusal(message: "The user stopped Tecc.") }
            if Task.isCancelled { throw Refusal(message: "The task has ended.") }
        }

        var step: Step
        do throws(Refusal) {
            try checkStop()
            try Self.checkTabs(in: action)
            let action = try Self.rounded(action)
            step = try await prepare(action, seen: seen, modelSaysRisky: modelSaysRisky)

            if let question = step.question {
                await asking(true)
                try checkStop()
                let allowed = await prompts.approve(question)
                await asking(false)
                try checkStop()
                guard allowed else { throw Refusal(message: "You said no") }

                // The screen may have changed meanwhile. What was approved is what
                // the user read, so nothing else may happen instead.
                let approved = step
                step = try await prepare(approved.action, seen: approved.state, modelSaysRisky: modelSaysRisky)
                guard step.question == question, step.lookalikes == approved.lookalikes,
                      step.state.windowTitle == approved.state.windowTitle else { throw Self.screenChanged }
            }

            try checkStop()
            await prompts.willAct(step.summary, outline: step.target?.bounds)
            try checkStop()
        } catch {
            return .refused(error.message)
        }
        // From here on, a stop has to reach `control.cancelAll()`.
        return await control.perform(step.action, in: step.state)
    }

    /// Looks, finds the target again and judges the action.
    private func prepare(
        _ action: MacAction, seen: ScreenState, modelSaysRisky: Bool
    ) async throws(Refusal) -> Step {
        let state: ScreenState
        do {
            state = try await control.look()
        } catch {
            throw Refusal(message: "The front window could not be read. Look again.")
        }
        guard !isExcluded(state) else { throw Refusal(message: "Tecc does not work in the app that is in front.") }

        let (action, target) = try Self.match(action, seen: seen, fresh: state)
        let app = ApprovalText.quoted(state.appName) ?? ApprovalText.quoted(state.bundleID) ?? "an app without a name"
        // The policy puts the app's name in its reasons as it is given.
        let judged = ScreenState(
            stateID: state.stateID, bundleID: state.bundleID, appName: app, windowTitle: state.windowTitle,
            controls: state.controls, isComplete: state.isComplete
        )
        let window = ApprovalText.quoted(state.windowTitle)
        let reason: String?
        switch policy.judge(action, target: target, state: judged, modelSaysRisky: modelSaysRisky) {
        case .allow: reason = nil
        case .ask(let why): reason = why
        case .refuse(let why): throw Refusal(message: why)
        }
        return Step(
            action: action, state: state, target: target,
            lookalikes: target.map { target in state.controls.count { Self.isAlike($0, target) } } ?? 0,
            summary: ApprovalText.summary(of: action, target: target, app: app, window: window),
            question: reason.map { ApprovalText.summary(of: action, target: target, app: app, window: window, reason: $0) }
        )
    }

    /// An app that cannot be told counts as excluded.
    private func isExcluded(_ state: ScreenState) -> Bool {
        state.bundleID.allSatisfy(\.isWhitespace) || excluded.contains(state.bundleID.lowercased())
    }

    /// Tab can land in a password field, where nothing more may be typed before
    /// another look.
    private static func checkTabs(in action: MacAction) throws(Refusal) {
        switch action {
        case .type(let text):
            if text.unicodeScalars.drop(while: { $0 != "\t" }).count > 1 {
                throw Refusal(message: "Type up to and including the Tab, then look again before typing the rest.")
            }
        case .key(let names):
            let keys = Set(RiskPolicy.normalise(names)).subtracting(RiskPolicy.heldKeys)
            if keys.contains("tab"), keys.count > 1 {
                throw Refusal(message: "Press Tab without other keys, then look again.")
            }
        case .press, .setText, .click, .scroll:
            break
        }
    }

    /// The controller rounds points. It is done here first, so that the point
    /// that is matched, judged and shown is the one that is clicked.
    private static func rounded(_ action: MacAction) throws(Refusal) -> MacAction {
        func landing(_ point: CGPoint) throws(Refusal) -> CGPoint {
            guard let point = RiskPolicy.landingPoint(point) else {
                throw Refusal(message: "That point is not on any display.")
            }
            return point
        }
        switch action {
        case .click(let point): return .click(try landing(point))
        case .scroll(let point, let direction, let amount):
            return .scroll(at: try landing(point), direction: direction, amount: amount)
        case .press, .setText, .type, .key: return action
        }
    }

    // MARK: - Finding the target again

    private static let screenChanged = Refusal(message: "The screen changed")

    /// The action for the fresh look, and the control it acts on.
    private static func match(
        _ action: MacAction, seen: ScreenState, fresh: ScreenState
    ) throws(Refusal) -> (MacAction, Control?) {
        guard seen.bundleID == fresh.bundleID else { throw screenChanged }
        switch action {
        case .press(let ref):
            let target = try find(ref, seen: seen, fresh: fresh)
            return (.press(ref: target.ref), target)
        case .setText(let ref, let text):
            let target = try find(ref, seen: seen, fresh: fresh)
            return (.setText(ref: target.ref, text: text), target)
        case .click(let point):
            return (action, try unchanged(seen: seen, fresh: fresh) { smallest(under: point, in: $0) })
        case .type, .key:
            return (action, try unchanged(seen: seen, fresh: fresh) { $0.controls.filter(\.focused) })
        case .scroll:
            guard seen.windowTitle == fresh.windowTitle else { throw screenChanged }
            return (action, nil)
        }
    }

    private static func isAlike(_ one: Control, _ other: Control) -> Bool {
        one.role == other.role && one.name == other.name
    }

    private static func find(_ ref: String, seen: ScreenState, fresh: ScreenState) throws(Refusal) -> Control {
        let known = seen.controls.filter { $0.ref == ref }
        guard known.count == 1 else { throw Refusal(message: "That control was not in the latest look.") }
        let candidates = fresh.controls.filter { isAlike($0, known[0]) }
        guard var target = candidates.first else { throw screenChanged }
        // With one of two rows gone, the one left may be the other, moved up.
        let before = seen.controls.count { isAlike($0, known[0]) }
        guard before == 1 || before == candidates.count else { throw screenChanged }
        if candidates.count > 1 {
            // Without a position there is no telling which one is nearest.
            let distances = candidates.compactMap { distance($0.bounds, known[0].bounds) }
            let order = distances.indices.sorted { distances[$0] < distances[$1] }
            guard distances.count == candidates.count, distances[order[1]] - distances[order[0]] >= 1 else {
                throw Refusal(message: "More than one control matches, so it is not clear which one is meant.")
            }
            target = candidates[order[0]]
        }
        try checkEnabled(target)
        return target
    }

    /// How far the edges are apart, in points.
    private static func distance(_ one: CGRect?, _ other: CGRect?) -> Double? {
        guard let one, let other else { return nil }
        let sum = abs(one.minX - other.minX) + abs(one.minY - other.minY)
            + abs(one.maxX - other.maxX) + abs(one.maxY - other.maxY)
        return sum.isFinite ? sum : nil
    }

    /// The innermost of the chosen controls, if they are the same in both looks.
    /// With none in either, the window has to be the same.
    private static func unchanged(
        seen: ScreenState, fresh: ScreenState, _ choose: (ScreenState) -> [Control]
    ) throws(Refusal) -> Control? {
        let before = choose(seen), now = choose(fresh)
        guard before.count == now.count, zip(before, now).allSatisfy({ isAlike($0, $1) }) else { throw screenChanged }
        // Parents come before their children.
        guard let target = now.last else {
            guard seen.windowTitle == fresh.windowTitle else { throw screenChanged }
            return nil
        }
        try checkEnabled(target)
        return target
    }

    /// Of two that are equally small, the inner one, which comes later.
    private static func smallest(under point: CGPoint, in state: ScreenState) -> [Control] {
        func area(_ control: Control) -> Double { control.bounds.map { $0.width * $0.height } ?? .infinity }
        let under = state.controls.filter { $0.bounds?.contains(point) == true }
        return under.reduce(nil as Control?) { best, next in
            if let best, area(best) < area(next) { best } else { next }
        }.map { [$0] } ?? []
    }

    private static func checkEnabled(_ target: Control) throws(Refusal) {
        guard target.enabled else { throw Refusal(message: "That control is disabled.") }
    }
}

// MARK: - Text shown for approval

/// Makes text that may come from the screen or the model safe to show, so that
/// it can neither hide nor imitate the words around it.
enum ApprovalText {
    /// The text to type and the keys come last, on a line of their own. Line
    /// breaks in them are shown as marks, so nothing below that line is Tecc's.
    static func summary(
        of action: MacAction, target: Control?, app: String, window: String?, reason: String? = nil
    ) -> String {
        let place = window.map { "\(app), window \($0)" } ?? app
        let name = target.flatMap { quoted($0.name) }
        let selected = name.map { ", with \($0) selected" } ?? ""
        var lines: [String]
        var last: [String] = []
        switch action {
        case .press:
            lines = ["Press \(name ?? "a control without a name") in \(place)."]
        case .click:
            lines = [name.map { "Click \($0) in \(place)." } ?? "Click in \(place)."]
        case .setText(_, let text):
            lines = ["Replace the text of \(name ?? "a field without a name") in \(place)."]
            last = ["The new text, up to the end of this message:", exact(text)]
        case .type(let text):
            lines = ["Type in \(place)\(selected)."]
            last = ["The text, up to the end of this message:", exact(text)]
        case .key(let names):
            lines = ["Press keys in \(place)\(selected)."]
            let keys = RiskPolicy.pressed(names).map(exact).joined(separator: " + ")
            last = ["The keys, up to the end of this message:", keys]
        case .scroll(_, let direction, _):
            lines = ["Scroll \(direction.rawValue) in \(place)."]
        }
        if let reason { lines.append(reason) }
        return (lines + last).joined(separator: "\n")
    }

    static let longestName = 80
    /// More than this many on one letter could cover the lines around it.
    private static let mostMarks = 4

    /// A name from the screen on one line, in quotes, without anything that is
    /// not drawn. Nil when nothing is left.
    static func quoted(_ name: String, limit: Int = longestName) -> String? {
        cleaned(name, limit: limit).map { "“\($0)”" }
    }

    /// The same without the quotes around it.
    static func cleaned(_ name: String, limit: Int) -> String? {
        var result = String.UnicodeScalarView()
        var needsSpace = false
        var marks = 0
        for scalar in name.unicodeScalars {
            if scalar.properties.isWhitespace || scalar == blankPattern {
                needsSpace = true
            } else if isUndrawn(scalar) {
                continue
            } else if isMark(scalar) {
                marks += 1
                if !result.isEmpty, !needsSpace, marks <= mostMarks { result.append(scalar) }
            } else {
                if needsSpace, !result.isEmpty { result.append(" ") }
                needsSpace = false
                marks = 0
                // A quotation mark could seem to end the name, and so could two
                // single ones in a row.
                let shown = quotationMarks.contains(scalar) ? "'" : scalar
                if singleMarks.contains(shown), let last = result.last(where: { !isMark($0) }),
                   singleMarks.contains(last) { continue }
                result.append(shown)
            }
        }
        guard !result.isEmpty else { return nil }
        let text = String(result)
        // One character can be made of any number of code points.
        let mostCodePoints = 2 * limit
        guard text.count > limit || result.count > mostCodePoints else { return text }
        return "\(String(result.prefix(mostCodePoints - 1)).prefix(limit - 1))…"
    }

    /// All of the text, with a mark for each character that is not drawn.
    static func exact(_ text: String) -> String {
        var result = ""
        var previous: Unicode.Scalar?
        // Nil where a combining character has no letter to sit on.
        var marks: Int?
        for scalar in text.unicodeScalars {
            defer { previous = scalar }
            var shown: String?
            if scalar == "\n" || scalar == "\r" {
                // A Windows line end is typed as one Return.
                shown = scalar == "\n" && previous == "\r" ? "" : "⟨Return⟩"
            } else if scalar == "\t" {
                shown = "⟨Tab⟩"
            } else if scalar == " " {
                shown = " "
            } else if isMark(scalar), let count = marks, count < mostMarks, !isUndrawn(scalar) {
                marks = count + 1
                result.unicodeScalars.append(scalar)
                continue
            } else if isMark(scalar) || isUndrawn(scalar) || scalar.properties.isWhitespace
                        || scalar == blankPattern || brackets.contains(scalar) {
                shown = "⟨U+\(String(scalar.value, radix: 16, uppercase: true))⟩"
            }
            marks = shown == nil ? 0 : nil
            if let shown { result += shown } else { result.unicodeScalars.append(scalar) }
        }
        return result
    }

    /// Everything that looks like a double quotation mark, such as double
    /// primes, the ditto mark and ornaments.
    private static let quotationMarks: Set<Unicode.Scalar> = [
        "\"", "“", "”", "„", "‟", "〝", "〞", "〟", "＂", "\u{275D}", "\u{275E}", "\u{2760}", "\u{2E42}",
        "\u{2033}", "\u{2034}", "\u{2036}", "\u{2037}", "\u{2057}", "\u{2BA}", "\u{2DD}", "\u{2EE}", "\u{2F5}", "\u{2F6}",
        "\u{5F4}", "\u{3003}", "\u{1F676}", "\u{1F677}", "\u{1F678}",
    ]
    private static let singleMarks: Set<Unicode.Scalar> = [
        "'", "‘", "’", "‚", "‛", "`", "´", "′", "‵", "＇", "\u{2B9}", "\u{2BC}", "\u{2BB}", "\u{2BD}", "\u{275B}", "\u{275C}",
        "\u{5F3}", "\u{FF40}", "\u{2CA}", "\u{A78C}",
    ]
    /// Those the marks are written with, and others that look the same.
    private static let brackets: Set<Unicode.Scalar> = ["⟨", "⟩", "\u{2329}", "\u{232A}", "〈", "〉", "❬", "❭"]
    /// Braille without dots looks like a space.
    private static let blankPattern: Unicode.Scalar = "\u{2800}"

    private static func isMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .enclosingMark, .spacingMark: true
        default: false
        }
    }

    /// Control, direction-changing and other characters that show nothing, or
    /// nothing that means the same everywhere.
    private static func isUndrawn(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .unassigned, .surrogate: true
        default: scalar.properties.isDefaultIgnorableCodePoint || scalar.properties.isVariationSelector
        }
    }
}
