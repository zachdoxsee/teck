/// Whether the user asked something, so that Tecc says the answer aloud even
/// when the model only wrote it.
enum Question {
    private static let starts: Set<String> = [
        "what", "what's", "whats", "who", "who's", "whose", "when", "when's", "where", "where's", "why", "how",
        "how's", "which", "is", "are", "does", "did", "was", "were",
    ]
    /// Polite ways to ask for something to be done.
    private static let requests: Set<String> = ["can you", "could you", "would you", "will you", "can we", "could we"]

    static func isAsked(in request: String) -> Bool {
        let text = request.lowercased().replacing("’", with: "'")
        let words = text.split { !($0.isLetter || $0 == "'") }.map(String.init)
        guard let first = words.first else { return false }
        if starts.contains(first) { return true }
        return text.contains("?") && !requests.contains(words.prefix(2).joined(separator: " "))
    }
}
