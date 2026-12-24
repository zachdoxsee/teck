/// What the bar says. Parts of it come from the model and the screen, so it is
/// cut to a few lines and has to be shown as plain text.
public struct BarText: Sendable, Equatable {
    static let longest = 240

    /// How the request is going, or what the model says.
    public private(set) var status = ""
    /// What Tecc is about to do, in Tecc's own words.
    public private(set) var step = ""

    /// The latest part of what the model says, as it came.
    private var said = ""

    public init() {}

    public mutating func prepare() {
        self = BarText()
        status = "Getting ready…"
    }

    /// Stopped while it was getting ready, but not at an end yet.
    public mutating func isEnding() {
        status = "Still ending. If macOS is asking you something, answer that first."
    }

    public mutating func willAct(_ summary: String) {
        step = Self.start(of: summary)
        // What the model says after this is about the next thing.
        said = ""
    }

    public mutating func isAsking(_ isAsking: Bool) {
        step = isAsking ? "Waiting for your answer." : ""
    }

    public mutating func apply(_ progress: Progress) {
        switch progress {
        case .started: status = "Working…"
        case .says(let text):
            // Kept longer than shown, because cleaning can make it shorter.
            said = String((said + text).suffix(4 * Self.longest))
            if let all = ApprovalText.cleaned(said, limit: 4 * Self.longest) {
                status = all.count > Self.longest ? "…" + all.suffix(Self.longest - 1) : all
            }
        // The gate tells it better, just before each action.
        case .doing, .needsAllow: break
        // This does not go through the gate.
        case .opening(let app): willAct("Opening \(app)…")
        case .finished: step = "Done."
        case .failed(let why): (status, step) = (Self.start(of: why), "")
        case .stopped(let reason): (status, step) = (Self.words(for: reason), "")
        }
    }

    /// Quotation marks stay, unlike in names, since Tecc wrote them.
    private static func start(of text: String) -> String {
        let shown = text.unicodeScalars.filter { $0.properties.generalCategory != .format }
        let line = String(String.UnicodeScalarView(shown)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > longest ? line.prefix(longest - 1) + "…" : line
    }

    private static func words(for reason: StopReason) -> String {
        switch reason {
        case .mouseMoved: "Stopped, because you moved the mouse."
        case .doubleEscape: "Stopped, because you pressed Escape twice."
        case .button: "Stopped."
        case .connectionLost: "Stopped, because the connection was lost."
        case .controllerEnded: "Stopped, because the part of Tecc that works the Mac ended unexpectedly."
        }
    }
}
