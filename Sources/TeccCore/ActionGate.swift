import CoreGraphics

/// What the user is asked and shown. The texts hold untrusted names and text
/// that are already made safe to show. They must be shown whole, as plain text.
public protocol UserPrompts: Sendable {
    /// Asks for Allow. False for anything else.
    func approve(_ summary: String) async -> Bool
    /// Tells the user what happens next. The action waits for this.
    func willAct(_ summary: String, action: MacAction) async
}

/// The only route from the model to the Mac.
public actor ActionGate {
    /// Password managers, and Tecc itself.
    public static let defaultExclusions: Set<String> = [
        "com.apple.Passwords", "com.apple.keychainaccess", "com.1password.1password", "com.bitwarden.desktop",
        "local.tecc.app",
    ]

    private struct Refusal: Error { let message: String }

    /// An action that was judged by one look.
    private struct Step {
        let state: ScreenState
        let target: Control?
        /// For a drag, what is under its end.
        let end: Control?
        /// What happens, and the same with the reason for asking, if there is one.
        let summary: String, question: String?

        /// Whether the user would read the same and it would land on the same.
        func isSame(as other: Step, isPointer: Bool) -> Bool {
            question == other.question && state.bundleID == other.state.bundleID
                && state.windowTitle == other.state.windowTitle
                && Self.isSame(target, other.target, isPointer: isPointer)
                && Self.isSame(end, other.end, isPointer: isPointer)
        }

        private static func isSame(_ one: Control?, _ other: Control?, isPointer: Bool) -> Bool {
            guard let one, let other else { return one == nil && other == nil }
            guard one.role == other.role, one.name == other.name else { return false }
            // In a list that moved, the next row can have a button of the same
            // name there. A field may move while it has the keyboard.
            guard isPointer, let here = one.bounds, let there = other.bounds else { return true }
            return abs(here.minX - there.minX) <= 2 && abs(here.minY - there.minY) <= 2
                && abs(here.maxX - there.maxX) <= 2 && abs(here.maxY - there.maxY) <= 2
        }
    }

    private let control: MacControl
    private let policy: RiskPolicy
    private let latch: StopLatch
    private let takeover: Takeover
    private let prompts: UserPrompts
    private let excluded: ExcludedApps
    private var isBusy = false
    /// The app that gets what is typed. Nil when it may be another one than in
    /// the picture, because a step since then can have changed that.
    private var typingApp: String?

    /// `excluded` holds the bundle IDs of apps that are never read or touched,
    /// and neither are their helpers.
    public init(
        control: MacControl, policy: RiskPolicy, latch: StopLatch, takeover: Takeover, prompts: UserPrompts,
        excluded: Set<String>
    ) {
        self.control = control
        self.policy = policy
        self.latch = latch
        self.takeover = takeover
        self.prompts = prompts
        self.excluded = ExcludedApps(excluded)
    }

    /// The model is about to see a picture with this app in front. Nil if it is not known.
    func pictured(app: String?) { typingApp = app }
    /// Another app may be in front from now on.
    func openedApp() { typingApp = nil }

    /// Asks about something that is no input. False for anything but Allow.
    func allows(_ summary: String, because reason: String, asking: @Sendable (Bool) async -> Void) async -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        defer { isBusy = false }
        let (stops, takeovers) = (latch.stopCount, takeover.count)
        await asking(true)
        let allowed = await prompts.approve("\(summary)\n\(Self.warning(reason))")
        await asking(false)
        return allowed && latch.stopCount == stops && takeover.count == takeovers && takeover.isTeccsTurn
            && !Task.isCancelled
    }

    /// Carries out one action, at most once, if the policy allows it and the
    /// user does not object. `warning` is why the model's maker wants the user
    /// asked, and always leads to a question.
    ///
    /// `.refused` means that nothing was sent, `.unknown` that something may
    /// have been. One action at a time: another one is refused meanwhile.
    /// Cancelling the caller's task refuses it, unless it has already been sent.
    public func perform(_ action: MacAction, warning: String?) async -> ActionOutcome {
        await perform(action, warning: warning) { _ in }
    }

    /// `asking` gets true before the user is asked and false once they answered.
    func perform(
        _ given: MacAction, warning: String?, asking: @Sendable (Bool) async -> Void
    ) async -> ActionOutcome {
        guard !isBusy else { return .refused("Another action has not ended yet.") }
        isBusy = true
        defer { isBusy = false }

        // Counted, so that a stop or a takeover still ends this action when it
        // is over again. An Allow from before does not count after it.
        let (stops, takeovers) = (latch.stopCount, takeover.count)
        func checkStop() throws(Refusal) {
            if latch.isStopped || latch.stopCount != stops { throw Refusal(message: "The user stopped Tecc.") }
            if takeover.count != takeovers || !takeover.isTeccsTurn {
                throw Refusal(message: "The user took over.")
            }
            if Task.isCancelled { throw Refusal(message: "The task has ended.") }
        }

        let action: MacAction
        var step: Step
        do throws(Refusal) {
            try checkStop()
            try Self.checkTabs(in: given)
            action = try Self.rounded(given)
            step = try await prepare(action, warning: warning)

            if let question = step.question {
                await asking(true)
                do throws(Refusal) { try checkStop() } catch {
                    await asking(false)
                    throw error
                }
                let allowed = await prompts.approve(question)
                await asking(false)
                try checkStop()
                guard allowed else { throw Refusal(message: "You said no") }

                // The screen may have changed meanwhile. What was approved is what
                // the user read, so nothing else may happen instead.
                let approved = step
                step = try await prepare(action, warning: warning)
                guard step.isSame(as: approved, isPointer: action.start != nil) else {
                    throw Refusal(message: "The screen changed")
                }
            }

            try checkStop()
            await prompts.willAct(step.summary, action: action)
            try checkStop()
        } catch {
            return .refused(error.message)
        }
        // From here on, a stop has to reach `control.cancelAll()`.
        let outcome = await control.perform(action, in: step.state)
        if outcome == .done { note(action, in: step.state) }
        return outcome
    }

    /// What this step means for who gets the next text.
    private func note(_ action: MacAction, in state: ScreenState) {
        switch action {
        case .click, .drag, .key: typingApp = nil
        case .type: typingApp = state.bundleID
        case .move, .scroll: break
        }
    }

    /// Looks and judges the action.
    private func prepare(_ action: MacAction, warning: String?) async throws(Refusal) -> Step {
        let state = try await look(for: action)
        if action.start == nil, let typingApp, typingApp != state.bundleID {
            throw Refusal(message: "Another app has the keyboard now. Look again.")
        }
        // Parents come before their children.
        let target = action.start == nil ? state.controls.last(where: \.focused) : state.controls.last
        if case .click = action, target?.enabled == false { throw Refusal(message: "That control is disabled.") }

        let (judged, app) = Self.named(state)
        var reasons = [try Self.reason(policy.judge(action, target: target, state: judged, modelSaysRisky: false))]
        let window = ApprovalText.quoted(state.windowTitle)
        var end: Control?
        var place = window.map { "\(app), window \($0)" } ?? app
        if case .drag(_, let to) = action {
            let drop = try await look(for: .move(to))
            end = drop.controls.last
            let (judged, app) = Self.named(drop)
            reasons.append(try Self.reason(policy.judgeDrop(onto: end, state: judged)))
            let onto = end.flatMap { ApprovalText.quoted($0.name) }.map { "\($0) in " } ?? ""
            place += " to \(onto)\(ApprovalText.quoted(drop.windowTitle).map { "\(app), window \($0)" } ?? app)"
        }
        if let warning { reasons.append(Self.warning(warning)) }
        let why = reasons.compactMap(\.self)
        return Step(
            state: state, target: target, end: end,
            summary: ApprovalText.summary(of: action, target: target, place: place),
            question: why.isEmpty
                ? nil : ApprovalText.summary(of: action, target: target, place: place, reason: why.joined(separator: "\n"))
        )
    }

    private func look(for action: MacAction) async throws(Refusal) -> ScreenState {
        let state: ScreenState
        do {
            state = try await control.look(for: action)
        } catch {
            throw Refusal(message: "Tecc could not see what is there. Look again.")
        }
        guard !excluded.contains(state.bundleID) else { throw Refusal(message: "Tecc does not work in that app.") }
        return state
    }

    /// The policy puts the app's name in its reasons as it is given.
    private static func named(_ state: ScreenState) -> (ScreenState, app: String) {
        let app = ApprovalText.quoted(state.appName) ?? ApprovalText.quoted(state.bundleID) ?? "an app without a name"
        return (ScreenState(
            stateID: state.stateID, bundleID: state.bundleID, appName: app, windowTitle: state.windowTitle,
            controls: state.controls, isComplete: state.isComplete
        ), app)
    }

    private static func reason(_ verdict: Verdict) throws(Refusal) -> String? {
        switch verdict {
        case .allow: nil
        case .ask(let why): why
        case .refuse(let why): throw Refusal(message: why)
        }
    }

    private static func warning(_ why: String) -> String {
        guard let why = ApprovalText.quoted(why, limit: 200) else { return "Google says that you should decide about this." }
        return "Google says that you should decide about this: \(why)"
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
        case .click, .drag, .move, .scroll:
            break
        }
    }

    /// Done here first, so that the point that is judged and shown is the one
    /// where it happens.
    private static func rounded(_ action: MacAction) throws(Refusal) -> MacAction {
        func landing(_ point: CGPoint) throws(Refusal) -> CGPoint {
            guard let point = RiskPolicy.landingPoint(point) else {
                throw Refusal(message: "That point is not on any display.")
            }
            return point
        }
        switch action {
        case .click(let point, let kind): return .click(try landing(point), kind)
        case .drag(let from, let to): return .drag(from: try landing(from), to: try landing(to))
        case .move(let point): return .move(try landing(point))
        case .scroll(let point, let direction, let amount):
            return .scroll(at: try landing(point), direction: direction, amount: amount)
        case .type, .key: return action
        }
    }
}

// MARK: - Text shown for approval

/// Makes text that may come from the screen or the model safe to show, so that
/// it can neither hide nor imitate the words around it.
enum ApprovalText {
    /// The text to type and the keys come last, on a line of their own. Line
    /// breaks in them are shown as marks, so nothing below that line is Tecc's.
    static func summary(of action: MacAction, target: Control?, place: String, reason: String? = nil) -> String {
        let name = target.flatMap { quoted($0.name) }
        let selected = name.map { ", with \($0) selected" } ?? ""
        var lines: [String]
        var last: [String] = []
        switch action {
        case .click(_, let kind):
            let verb = switch kind {
            case .single: "Click"
            case .double: "Double-click"
            case .triple: "Triple-click"
            case .right: "Right-click"
            case .middle: "Middle-click"
            }
            lines = [name.map { "\(verb) \($0) in \(place)." } ?? "\(verb) in \(place)."]
        case .drag:
            lines = ["Drag \(name.map { "\($0) from" } ?? "from") \(place)."]
        case .move:
            lines = ["Point at \(name.map { "\($0) in " } ?? "")\(place)."]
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
