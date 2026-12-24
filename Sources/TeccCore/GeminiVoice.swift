import Foundation

// The messages follow https://aistudio.google.com/docs/speech-generation

/// Google's voice, which sends its sound while it is still being made.
public struct GeminiVoice: StreamedVoice, CustomReflectable {
    /// Sends a request, and returns the lines of the answer as they come, and
    /// its status.
    typealias HTTP = @Sendable (URLRequest) async throws -> (AsyncThrowingStream<String, any Error>, Int)

    private static let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions")!
    /// Without anything new from Google. The answer is on the screen as well,
    /// so it is not worth a longer wait.
    private static let patience: TimeInterval = 10

    /// Empty, because the default one would show the key.
    public var customMirror: Mirror { Mirror(self, children: []) }

    private let apiKey: String
    private let http: HTTP

    /// One for all answers, so that a later one finds the connection open.
    /// Ephemeral: nothing is written to disk.
    private static let session = URLSession(configuration: .ephemeral)

    public init(apiKey: String) {
        self.init(apiKey: apiKey) { request in
            let (bytes, response) = try await Self.session.bytes(for: request, delegate: NoRedirect())
            let (lines, line) = AsyncThrowingStream.makeStream(of: String.self)
            let reading = Task {
                do {
                    for try await text in bytes.lines { line.yield(text) }
                    line.finish()
                } catch {
                    line.finish(throwing: error)
                }
            }
            line.onTermination = { _ in reading.cancel() }
            return (lines, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
    }

    init(apiKey: String, http: @escaping HTTP) {
        self.apiKey = apiKey
        self.http = http
    }

    public func samples(for text: String) -> AsyncThrowingStream<Data, any Error> {
        let (samples, piece) = AsyncThrowingStream.makeStream(of: Data.self)
        let work = Task {
            do {
                try await read(text) { piece.yield($0) }
                piece.finish()
            } catch {
                piece.finish(throwing: error)
            }
        }
        piece.onTermination = { _ in work.cancel() }
        return samples
    }

    /// Never tried again: by then the Mac's own voice is speaking.
    private func read(_ text: String, _ give: (Data) -> Void) async throws {
        let (lines, status) = try await http(try request(for: text))
        guard status == 200 else { throw Self.failure(status) }
        // Half a sample, when a piece ends in the middle of one.
        var rest = Data()
        for try await line in lines {
            guard line.hasPrefix("data:"),
                  let event = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8)) as? [String: Any]
            else { continue }
            switch event["event_type"] as? String {
            case "step.delta":
                guard let delta = event["delta"] as? [String: Any], delta["type"] as? String == "audio",
                      let text = delta["data"] as? String else { continue }
                guard let sound = Data(base64Encoded: text) else { throw ComputerModelError.unreadableAnswer }
                rest += sound
                let whole = rest.count / 2 * 2
                if whole > 0 { give(Data(rest.prefix(whole))) }
                rest = Data(rest.dropFirst(whole))
            case "interaction.completed":
                let status = (event["interaction"] as? [String: Any])?["status"] as? String
                guard status == nil || status == "completed" else { throw ComputerModelError.notFinished }
                return
            // Google's own words about it stay out: nobody would see them.
            case "error": throw ComputerModelError.serviceFailed
            default: continue
            }
        }
        try Task.checkCancellation()
        throw ComputerModelError.notFinished
    }

    private func request(for text: String) throws -> URLRequest {
        var request = URLRequest(url: Self.url, timeoutInterval: Self.patience)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // <sigh> would be acted instead of read.
        let plain = text.replacing(/<(\/?[A-Za-z][^<>]*)>/) { $0.output.1 }
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "gemini-3.8-flash-lite-tts",
            "store": false,
            "stream": true,
            "input": [["type": "user_input", "content": [["type": "text", "text": plain]]]],
            // What `SoundPlayer` takes.
            "response_format": ["type": "audio", "mime_type": "audio/l16", "sample_rate": 24000],
            "generation_config": ["speech_config": [["voice": "Kore"]]],
        ] as [String: Any], options: [.sortedKeys, .withoutEscapingSlashes])
        return request
    }

    private static func failure(_ status: Int) -> ComputerModelError {
        switch status {
        case 401: .keyRefused
        case 402, 429: .limitReached
        case 403, 404: .modelNotAvailable
        case 500...: .serviceFailed
        default: .refused("")
        }
    }
}

/// The key travels in a header, which must not follow to another address.
private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? { nil }
}
