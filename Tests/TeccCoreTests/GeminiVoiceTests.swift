import Foundation
import Synchronization
import Testing
@testable import TeccCore

private let key = "AIza-secret-key"

@Suite(.timeLimit(.minutes(1)))
struct GeminiVoiceTests {
    private final class Asked: Sendable { let requests = Mutex<[URLRequest]>([]) }

    private static func sound(_ bytes: [UInt8]) -> String {
        #"data: {"index":1,"delta":{"type":"audio","data":"\#(Data(bytes).base64EncodedString())"},"event_type":"step.delta"}"#
    }
    private static let completed =
        #"data: {"interaction":{"status":"completed"},"event_type":"interaction.completed"}"#

    /// The lines, and then the end of the connection.
    private func voice(_ lines: [String], status: Int = 200, asked: Asked = Asked()) -> GeminiVoice {
        GeminiVoice(apiKey: key) { request in
            asked.requests.withLock { $0.append(request) }
            return (AsyncThrowingStream { line in
                for text in lines { line.yield(text) }
                line.finish()
            }, status)
        }
    }

    private func read(_ voice: GeminiVoice, _ text: String = "Hello.") async -> (pieces: [[UInt8]], error: ComputerModelError?) {
        var pieces: [[UInt8]] = []
        do {
            for try await piece in voice.samples(for: text) { pieces.append([UInt8](piece)) }
            return (pieces, nil)
        } catch { return (pieces, error as? ComputerModelError) }
    }

    @Test func asksForStreamedSamplesWithTheKeyOnlyInTheHeader() async throws {
        let asked = Asked()
        _ = await read(voice([Self.completed], asked: asked), "It is <b>5 < 6, 7 > 3</b>.")
        let requests = asked.requests.withLock { $0 }
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions")
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == key)
        let body = try #require(request.httpBody)
        #expect(!String(decoding: body, as: UTF8.self).contains(key))
        let expected = """
            {"model": "gemini-3.8-flash-lite-tts", "store": false, "stream": true,
             "input": [{"type": "user_input", "content": [{"type": "text", "text": "It is b5 < 6, 7 > 3/b."}]}],
             "response_format": {"type": "audio", "mime_type": "audio/l16", "sample_rate": 24000},
             "generation_config": {"speech_config": [{"voice": "Kore"}]}}
            """
        #expect(try JSONSerialization.jsonObject(with: body) as? NSObject
            == JSONSerialization.jsonObject(with: Data(expected.utf8)) as? NSObject)
    }

    @Test func givesTheSoundInWholeSamples() async {
        let result = await read(voice([
            "event: interaction.created", #"data: {"event_type":"interaction.created"}"#,
            #"data: {"delta":{"type":"thought_signature","signature":"x"},"event_type":"step.delta"}"#,
            Self.sound([1, 2, 3]), Self.sound([4]), Self.sound([5]), Self.sound([6, 7, 8]),
            Self.completed, "event: done", "data: [DONE]",
        ]))
        #expect(result.pieces == [[1, 2], [3, 4], [5, 6, 7, 8]])
        #expect(result.error == nil)
    }

    @Test(arguments: [
        (401, ComputerModelError.keyRefused), (429, .limitReached), (404, .modelNotAvailable), (503, .serviceFailed),
        (302, .refused("")), (400, .refused("")),
    ])
    func aRefusalIsAnError(_ status: Int, _ error: ComputerModelError) async {
        let result = await read(voice([Self.sound([1, 2]), Self.completed], status: status))
        #expect(result.pieces.isEmpty && result.error == error)
    }

    @Test func aBrokenAnswerKeepsWhatCameBefore() async {
        let failed = #"data: {"error":{"message":"\#(key)","code":"x"},"event_type":"error"}"#
        let incomplete = #"data: {"interaction":{"status":"failed"},"event_type":"interaction.completed"}"#
        let bad = #"data: {"delta":{"type":"audio","data":"%%"},"event_type":"step.delta"}"#
        for (line, error) in [
            (failed, ComputerModelError.serviceFailed), (incomplete, .notFinished), (bad, .unreadableAnswer),
            ("", .notFinished),
        ] {
            let result = await read(voice([Self.sound([1, 2]), line]))
            #expect(result.pieces == [[1, 2]] && result.error == error)
        }
    }

    @Test func theKeyIsNotShownWhenPrinted() {
        let voice = voice([])
        var text = "\(voice)"
        dump(voice, to: &text)
        #expect(!text.contains(key))
    }
}
