import Foundation

/// The words of one recording. The end of it can still change while it goes on.
public struct Transcript: Sendable, Equatable {
    private var settled = ""
    private var open = ""

    public init() {}

    /// The transcriber sends a part again and again until it is final.
    public mutating func add(_ text: String, isFinal: Bool) {
        if isFinal { settled += text }
        open = isFinal ? "" : text
    }

    public var text: String { (settled + open).trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Noise can come out as nothing but signs, such as "...".
    static func hasWords(_ text: String) -> Bool {
        text.contains { $0.isLetter || $0.isNumber }
    }
}

public enum Loudness {
    /// From 0, a quiet room, to 1, loud speech close by. The ear hears steps of
    /// decibels, so the picture follows those.
    public static func level(squares: Double, count: Int) -> Double {
        guard count > 0, squares > 0, squares.isFinite else { return 0 }
        let decibels = 10 * log10(squares / Double(count))
        return min(max((decibels + 50) / 40, 0), 1)
    }
}
