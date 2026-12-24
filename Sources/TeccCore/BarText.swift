/// What the bar says. Parts of it come from the model and the screen, so it is
/// cut to a few lines and has to be shown as plain text.
public struct BarText: Sendable, Equatable {
    static let longest = 240

    public enum Mode: Sendable, Equatable {
        case asking, listening, working
        /// The microphone stays on, and nobody is talking.
        case ready
        /// The user has the mouse for a moment, and Tecc goes on by itself.
        case givingWay
        /// The user took over, and has to say when Tecc goes on.
        case paused
        /// `line` is what the model said last.
        case answer
        case done
        /// The user talked, but there were no words. Nothing went wrong.
        case unheard
        /// `line` says what went wrong.
        case problem
    }

    public private(set) var mode = Mode.asking
    /// What to show. Empty when the mode alone says it.
    public private(set) var line = ""

    /// The latest part of what the model says, as it came.
    private var said = ""

    public init() {}

    public mutating func prepare() {
        self = BarText()
        (mode, line) = (.working, "Getting ready")
    }

    public mutating func willAct(_ summary: String) {
        (mode, line) = (.working, Self.start(of: summary))
        // What the model says after this is about the next thing.
        said = ""
    }

    /// Nobody has answered for a while. Only where nothing else is shown.
    public mutating func isSlow(_ assistant: String) {
        if mode == .working { line = "\(assistant) is slow right now" }
    }

    public mutating func isAsking(_ isAsking: Bool) {
        (mode, line) = (.working, isAsking ? "Waiting for you" : "")
    }

    /// The user moved the mouse, or took over.
    public mutating func gaveWay(isPaused: Bool) {
        // Moving the mouse is nothing to tell the user about.
        if isPaused { (mode, line) = (.paused, "") } else { mode = .givingWay }
    }

    /// The words that Tecc has heard so far.
    public mutating func hears(_ words: String) { (mode, line) = (.listening, words) }

    public mutating func waitsForWords() { (mode, line) = (.ready, "") }

    /// Gone again in a moment, so it is no more than a hint.
    public mutating func heardNothing() { (mode, line) = (.unheard, "") }

    public mutating func goesOn() { (mode, line) = (.working, "") }

    public mutating func apply(_ progress: Progress) {
        switch progress {
        case .started: (mode, line) = (.working, "")
        // Shown at the end. In between, what Tecc does says more.
        case .says(let text):
            // Kept longer than shown, because cleaning can make it shorter.
            said = String((said + text).prefix(8 * Self.longest))
        // The gate tells it better, just before each action.
        case .doing, .needsAllow: break
        // This does not go through the gate.
        case .opening(let app): willAct("Opening \(app)")
        case .answers(let text): showAnswer(text)
        // The answer to a question is there already.
        case .finished where mode == .answer: break
        case .finished: showAnswer(said)
        case .failed(let why): (mode, line) = (.problem, Self.start(of: why))
        // The user did that, and knows it.
        case .stopped: (mode, line) = (.asking, "")
        }
    }

    private mutating func showAnswer(_ text: String) {
        line = ApprovalText.cleaned(text, limit: 4 * Self.longest).map { Self.start(of: $0, limit: Self.longestAnswer) } ?? ""
        mode = line.isEmpty ? .done : .answer
    }

    private static let longestAnswer = 380

    /// Quotation marks stay, unlike in names, since Tecc wrote them.
    private static func start(of text: String, limit: Int = longest) -> String {
        let shown = text.unicodeScalars.filter { $0.properties.generalCategory != .format }
        let line = String(String.UnicodeScalarView(shown)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > limit ? line.prefix(limit - 1) + "…" : line
    }
}
