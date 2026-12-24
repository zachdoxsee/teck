/// What the bar says. Parts of it come from the model and the screen, so it is
/// cut to a few lines and has to be shown as plain text.
public struct BarText: Sendable, Equatable {
    static let longest = 240

    public enum Mode: Sendable, Equatable {
        case asking, listening, working
        /// The user has the mouse for a moment, and Tecc goes on by itself.
        case givingWay
        /// The user took over, and has to say when Tecc goes on.
        case paused
        /// `line` is what the model said last.
        case answer
        case done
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

    public mutating func isAsking(_ isAsking: Bool) {
        (mode, line) = (.working, isAsking ? "Waiting for you" : "")
    }

    /// The user moved the mouse, or took over.
    public mutating func gaveWay(isPaused: Bool) { (mode, line) = (isPaused ? .paused : .givingWay, "") }

    public mutating func goesOn() { (mode, line) = (.working, "") }

    public mutating func apply(_ progress: Progress) {
        switch progress {
        case .started: (mode, line) = (.working, "")
        // Shown at the end. In between, what Tecc does says more.
        case .says(let text):
            // Kept longer than shown, because cleaning can make it shorter.
            said = String((said + text).suffix(4 * Self.longest))
        // The gate tells it better, just before each action.
        case .doing, .needsAllow: break
        // This does not go through the gate.
        case .opening(let app): willAct("Opening \(app)")
        case .finished:
            line = ApprovalText.cleaned(said, limit: 4 * Self.longest).map(Self.end) ?? ""
            mode = line.isEmpty ? .done : .answer
        case .failed(let why): (mode, line) = (.problem, Self.start(of: why))
        case .stopped(let reason):
            line = Self.words(for: reason) ?? ""
            mode = line.isEmpty ? .asking : .problem
        }
    }

    private static func end(of text: String) -> String {
        text.count > longest ? "…" + text.suffix(longest - 1) : text
    }

    /// Quotation marks stay, unlike in names, since Tecc wrote them.
    private static func start(of text: String) -> String {
        let shown = text.unicodeScalars.filter { $0.properties.generalCategory != .format }
        let line = String(String.UnicodeScalarView(shown)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > longest ? line.prefix(longest - 1) + "…" : line
    }

    /// Nil when the user stopped it: they know that already.
    private static func words(for reason: StopReason) -> String? {
        switch reason {
        case .mouseMoved, .escape, .button, .pausedTooLong: nil
        case .connectionLost: "The connection was lost."
        case .controllerEnded: "The part of Tecc that works the Mac ended unexpectedly."
        }
    }
}
