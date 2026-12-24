import Foundation
import Synchronization
import Testing
@testable import TeccCore

/// Short sleeps end at once and are noted. The time limit passes only when asked to.
private final class RetryClock: Clock {
    struct Instant: InstantProtocol {
        var offset: Swift.Duration
        func advanced(by duration: Swift.Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Swift.Duration { other.offset - offset }
        static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }

    private let noted = Mutex<[Swift.Duration]>([])
    private let limitPasses: Bool
    let now = Instant(offset: .zero)
    let minimumResolution = Swift.Duration.zero
    var pauses: [Swift.Duration] { noted.withLock { $0 } }

    init(limitPasses: Bool = false) { self.limitPasses = limitPasses }

    func sleep(until deadline: Instant, tolerance: Swift.Duration?) async throws {
        if deadline.offset < .seconds(60) {
            noted.withLock { $0.append(deadline.offset) }
        } else if !limitPasses {
            try await Task.sleep(for: .seconds(3600))
        }
    }
}

/// Gives the prepared answers in order, and keeps what was asked.
private final class FakeService: Sendable {
    enum Answer: Sendable {
        case body(String, status: Int = 200)
        case failure(URLError.Code)
        case nothing
    }

    private let state: Mutex<(answers: [Answer], requests: [URLRequest])>
    init(_ answers: [Answer]) { state = Mutex((answers, [])) }

    var requests: [URLRequest] { state.withLock { $0.requests } }
    var bodies: [[String: Any]] {
        requests.map { (try? JSONSerialization.jsonObject(with: $0.httpBody ?? Data())) as? [String: Any] ?? [:] }
    }
    func input(_ index: Int) -> [[String: Any]] { bodies[index]["input"] as? [[String: Any]] ?? [] }

    func answer(_ request: URLRequest) async throws -> (Data, Int) {
        let answer = state.withLock { state in
            state.requests.append(request)
            return state.answers.isEmpty ? .nothing : state.answers.removeFirst()
        }
        switch answer {
        case .body(let text, let status): return (Data(text.utf8), status)
        case .failure(let code): throw URLError(code)
        case .nothing:
            try await Task.sleep(for: .seconds(3600))
            throw URLError(.timedOut)
        }
    }
}

private let key = "AIza-secret-key"

private func model(
    _ service: FakeService, clock: RetryClock = RetryClock(), choice: ComputerModelChoice = .carbon
) -> GeminiComputer {
    GeminiComputer(apiKey: key, model: choice, clock: clock) { try await service.answer($0) }
}

private func picture(_ number: UInt8) -> ModelPicture { ModelPicture(jpeg: Data([number])) }

private func call(_ id: String, _ name: String = "take_screenshot", _ arguments: String = "{}") -> String {
    #"{"type": "function_call", "id": "\#(id)", "name": "\#(name)", "arguments": \#(arguments)}"#
}

private func answer(_ steps: String..., status: String = "requires_action") -> FakeService.Answer {
    .body(#"{"id": "", "status": "\#(status)", "steps": [\#(steps.joined(separator: ", "))]}"#)
}

private func done(_ id: String, _ text: String = "Done.") -> CallResult {
    CallResult(id: id, name: "take_screenshot", text: text)
}

private func same(_ a: Any?, _ json: String) throws -> Bool {
    let b = try JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed)
    return (a as? NSObject) == (b as? NSObject)
}

private let finished = answer(
    #"{"type": "model_output", "content": [{"type": "text", "text": "The note is open."}]}"#, status: "completed")

struct GeminiComputerTests {
    // MARK: - Requests

    @Test func theFirstRequest() async throws {
        let service = FakeService([finished])
        let turn = try await model(service).begin("Open my note", picture: picture(1))
        #expect(turn.text == "The note is open.")
        #expect(turn.calls.isEmpty)

        let request = try #require(service.requests.first)
        #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == key)
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")

        var body = service.bodies[0]
        #expect(body.removeValue(forKey: "system_instruction") as? String == GeminiComputer.systemInstruction)
        #expect(try same(body, """
            {
              "model": "gemini-4-carbon",
              "store": false,
              "generation_config": {"thinking_level": "low"},
              "input": [{"type": "user_input", "content": [
                {"type": "text", "text": "Open my note"},
                {"type": "image", "mime_type": "image/jpeg", "data": "AQ=="}
              ]}],
              "tools": [
                {
                  "type": "computer_use",
                  "environment": "desktop",
                  "enable_prompt_injection_detection": true,
                  "excluded_predefined_functions": ["mouse_down", "mouse_up", "key_down", "key_up"],
                  "disabled_safety_policies": ["data_modification", "user_consent_management"]
                },
                {
                  "type": "function",
                  "name": "open_app",
                  "description": "Open an app on this Mac, or bring it to the front.",
                  "parameters": {
                    "type": "object",
                    "properties": {"name": {"type": "string", "description": "The app's name."}},
                    "required": ["name"]
                  }
                },
                {
                  "type": "function",
                  "name": "answer",
                  "description": "Answer a question the user asked. One to three short sentences, as one would say them. \
            Only when the user asked a question; do what else they asked for first.",
                  "parameters": {
                    "type": "object",
                    "properties": {"text": {"type": "string", "description": "The answer."}},
                    "required": ["text"]
                  }
                }
              ]
            }
            """))
    }

    @Test func modelAndThinkingLevelCanBeChosen() async throws {
        let service = FakeService([finished])
        let chosen = GeminiComputer(apiKey: key, model: .helium, thinking: .high, clock: RetryClock()) {
            try await service.answer($0)
        }
        _ = try await chosen.begin("Hi", picture: picture(1))
        #expect(service.bodies[0]["model"] as? String == "gemini-helium")
        #expect(try same(service.bodies[0]["generation_config"], #"{"thinking_level": "high"}"#))
    }

    @Test func theSecondRequestHoldsTheStepsAsTheyCame() async throws {
        let steps = [
            #"{"type": "thought", "signature": "a/b+c==", "summary": [{"type": "text", "text": "Hm \u00e9"}]}"#,
            #"{"type": "something_new", "nested": {"a": [1, 2.5, null, true, 12345678901234567]}}"#,
            #"{"type": "function_call", "id": "c1", "name": "click", "signature": "s", "arguments": {"x": 1, "y": 2}}"#,
        ]
        let service = FakeService([answer(steps[0], steps[1], steps[2]), finished])
        let computer = model(service)
        let turn = try await computer.begin("Hi", picture: picture(1))
        #expect(turn.calls.map(\.id) == ["c1"])
        #expect(try ComputerStep(turn.calls[0]) == .click(x: 1, y: 2, .single))
        _ = try await computer.reply([CallResult(id: "c1", name: "click", text: "Done.")], picture: picture(2))

        let input = service.input(1)
        #expect(input.count == 5)
        #expect(input[0]["type"] as? String == "user_input")
        for (sent, received) in zip(input[1...3], steps) { #expect(try same(sent, received)) }
        #expect(try same(input[4], """
            {"type": "function_result", "call_id": "c1", "name": "click", "result": [
              {"type": "text", "text": "{\\"outcome\\":\\"Done.\\"}"},
              {"type": "image", "mime_type": "image/jpeg", "data": "Ag=="}
            ]}
            """))
        for name in ["tools", "system_instruction", "generation_config", "model", "store"] {
            #expect(service.bodies[1][name] as? NSObject == service.bodies[0][name] as? NSObject)
        }
        #expect(service.bodies[1]["previous_interaction_id"] == nil)
    }

    @Test func onlyTheLatestThreePicturesStay() async throws {
        let service = FakeService([answer(call("a")), answer(call("b")), answer(call("c")), answer(call("d")), finished])
        let computer = model(service)
        _ = try await computer.begin("Hi", picture: picture(1))
        for (index, id) in ["a", "b", "c", "d"].enumerated() {
            _ = try await computer.reply([done(id)], picture: picture(UInt8(index + 2)))
        }
        func pictures(_ index: Int) -> [String] {
            service.input(index).flatMap { ($0["content"] ?? $0["result"]) as? [[String: Any]] ?? [] }.compactMap {
                $0["data"] as? String ?? ($0["text"] as? String == "(older picture removed)" ? "-" : nil)
            }
        }
        #expect(pictures(2) == ["AQ==", "Ag==", "Aw=="])
        #expect(pictures(3) == ["-", "Ag==", "Aw==", "BA=="])
        #expect(pictures(4) == ["-", "-", "Aw==", "BA==", "BQ=="])
    }

    @Test func eachCallGetsItsResultAndTheLastOneThePicture() async throws {
        let service = FakeService([answer(call("a"), call("b"), call("c")), finished])
        let computer = model(service)
        let turn = try await computer.begin("Hi", picture: picture(1))
        #expect(turn.calls.map(\.id) == ["a", "b", "c"])
        _ = try await computer.reply(
            [
                done("a"), CallResult(id: "b", name: "take_screenshot", text: "No \"such\" app.", isError: true),
                CallResult(id: "c", name: "take_screenshot", text: "Not done.", isError: true),
            ],
            picture: picture(2))
        let results = service.input(1).suffix(3).map { $0["result"] as? [[String: Any]] ?? [] }
        #expect(results.map(\.count) == [1, 1, 2])
        #expect(results[1][0]["text"] as? String == #"{"error":"No \"such\" app."}"#)
        #expect(results[2][1]["type"] as? String == "image")
    }

    @Test func resultsHaveToFitTheCalls() async throws {
        let service = FakeService([answer(call("a"), call("b")), finished])
        let computer = model(service)
        await #expect(throws: ComputerModelError.outOfTurn) { try await computer.reply([], picture: picture(1)) }
        _ = try await computer.begin("Hi", picture: picture(1))
        for wrong in [[], [done("a")], [done("a"), done("a")], [done("a"), done("x")]] {
            await #expect(throws: ComputerModelError.outOfTurn) { try await computer.reply(wrong, picture: picture(2)) }
        }
        #expect(service.requests.count == 1)
        _ = try await computer.reply([done("a"), done("b")], picture: picture(2))
    }

    @Test func beginStartsAfresh() async throws {
        let service = FakeService([answer(call("a")), finished])
        let computer = model(service)
        _ = try await computer.begin("One", picture: picture(1))
        _ = try await computer.begin("Two", picture: picture(2))
        #expect(service.input(1).count == 1)
    }

    // MARK: - Safety

    @Test func aConfirmationIsReadAndAcknowledged() async throws {
        let asks = #"{"x": 1, "y": 2, "safety_decision": {"decision": "require_confirmation", "explanation": "It\n pays."}}"#
        let service = FakeService([answer(call("a", "click", asks)), finished])
        let computer = model(service)
        let turn = try await computer.begin("Hi", picture: picture(1))
        #expect(turn.calls[0].confirm == "It pays.")
        _ = try await computer.reply(
            [CallResult(id: "a", name: "click", text: "Done.", acknowledged: true)], picture: picture(2))
        let result = service.input(1).last?["result"] as? [[String: Any]]
        #expect(result?[0]["text"] as? String == #"{"outcome":"Done.","safety_acknowledgement":true}"#)
    }

    @Test(arguments: [
        ("{}", false), (#"{"safety_decision": null}"#, false), (#"{"safety_decision": {"decision": "regular"}}"#, false),
        (#"{"safety_decision": {"decision": "allowed"}}"#, false),
        (#"{"safety_decision": {"decision": "require_confirmation"}}"#, true),
        (#"{"safety_decision": {"decision": "something_new"}}"#, true), (#"{"safety_decision": {}}"#, true),
        (#"{"safety_decision": "require_confirmation"}"#, true),
    ])
    func whatIsNotClearlyAllowedNeedsAConfirmation(arguments: String, asks: Bool) async throws {
        let service = FakeService([answer(call("a", "take_screenshot", arguments))])
        let turn = try await model(service).begin("Hi", picture: picture(1))
        #expect((turn.calls[0].confirm != nil) == asks)
        #expect(turn.calls[0].confirm != "")
    }

    // MARK: - Answers

    @Test func usageCountsThinkingAsOutput() async throws {
        let service = FakeService([.body("""
            {"status": "completed", "steps": [], "usage": {"total_tokens": 600, "total_input_tokens": 300,
             "total_cached_tokens": 100, "total_output_tokens": 20, "total_tool_use_tokens": 30, "total_thought_tokens": 250}}
            """)])
        let turn = try await model(service).begin("Hi", picture: picture(1))
        #expect(turn.usage == ModelUsage(input: 330, cached: 100, output: 270))
    }

    @Test func impossibleUsageDoesNotCrash() async throws {
        let service = FakeService([.body("""
            {"status": "completed", "steps": [], "usage": {"total_input_tokens": -5, "total_cached_tokens": "x",
             "total_output_tokens": 9223372036854775807, "total_thought_tokens": 9223372036854775807}}
            """)])
        let turn = try await model(service).begin("Hi", picture: picture(1))
        #expect(turn.usage.input == 0)
        #expect(turn.usage.output > 0)
    }

    @Test func argumentsMayBeTextOrMissing() async throws {
        let service = FakeService([answer(
            call("a", "press_key", #""{\"key\": \"Enter\"}""#), #"{"type": "function_call", "id": "b", "name": "wait"}"#)])
        let turn = try await model(service).begin("Hi", picture: picture(1))
        #expect(try turn.calls.map { try ComputerStep($0) } == [.key(["return"]), .wait(1)])
    }

    @Test(arguments: [
        "", "<html>", "[]", "{}", #"{"status": "completed"}"#, #"{"status": "completed", "steps": [1]}"#,
        #"{"status": "completed", "steps": [{"type": "thought", "n": 1e999}]}"#,
        #"{"steps": [{"type": "function_call", "name": "wait", "arguments": {}}]}"#,
        #"{"steps": [{"type": "function_call", "id": "a", "arguments": {}}]}"#,
        #"{"steps": [{"type": "function_call", "id": "a", "name": "wait", "arguments": [1]}]}"#,
        #"{"steps": [{"type": "function_call", "id": "a", "name": "wait"}, {"type": "function_call", "id": "a", "name": "wait"}]}"#,
    ])
    func anUnreadableAnswer(body: String) async {
        let service = FakeService([.body(body)])
        await #expect(throws: ComputerModelError.unreadableAnswer) {
            try await model(service).begin("Hi", picture: picture(1))
        }
        #expect(service.requests.count == 1)
    }

    /// The steps of an answer that was cut off must not be done.
    @Test(arguments: [
        ("incomplete", ComputerModelError.notFinished), ("failed", .notFinished), ("cancelled", .notFinished),
        ("in_progress", .notFinished), ("budget_exceeded", .limitReached),
    ])
    func anAnswerThatDidNotFinish(status: String, error: ComputerModelError) async {
        let service = FakeService([answer(call("a"), status: status)])
        await #expect(throws: error) { try await model(service).begin("Hi", picture: picture(1)) }
    }

    // MARK: - Failures

    @Test(arguments: [
        FakeService.Answer.body("{}", status: 429), .body("", status: 503), .body("", status: 500),
        .failure(.networkConnectionLost), .failure(.notConnectedToInternet),
    ])
    fileprivate func passingTroubleIsTriedAgain(trouble: FakeService.Answer) async throws {
        let clock = RetryClock()
        let service = FakeService([trouble, trouble, finished])
        let turn = try await model(service, clock: clock).begin("Hi", picture: picture(1))
        #expect(turn.text == "The note is open.")
        #expect(clock.pauses == [.milliseconds(500), .milliseconds(1500)])
        #expect(Set(service.requests.map(\.httpBody)).count == 1)
    }

    @Test(arguments: [
        (FakeService.Answer.body("{}", status: 429), ComputerModelError.limitReached),
        (.body("", status: 503), .serviceFailed), (.failure(.cannotFindHost), .noConnection),
    ])
    fileprivate func itGivesUpAfterTheThirdTime(trouble: FakeService.Answer, error: ComputerModelError) async {
        let service = FakeService([trouble, trouble, trouble, finished])
        await #expect(throws: error) { try await model(service).begin("Hi", picture: picture(1)) }
        #expect(service.requests.count == 3)
    }

    @Test(arguments: [
        (400, #"{"error": {"code": "invalid_request", "message": "Bad\n field."}}"#, ComputerModelError.refused("Bad field.")),
        (400, "", .refused("")),
        (400, #"{"error": {"message": "API key not valid. Please pass a valid API key."}}"#, .keyRefused),
        (401, "", .keyRefused), (403, "", .modelNotAvailable), (403, "API key not valid", .keyRefused), (402, "", .limitReached), (404, "", .modelNotAvailable),
    ])
    func otherErrorsAreNotTriedAgain(status: Int, body: String, error: ComputerModelError) async {
        let service = FakeService([.body(body, status: status), finished])
        await #expect(throws: error) { try await model(service).begin("Hi", picture: picture(1)) }
        #expect(service.requests.count == 1)
    }

    @Test func nothingForAMinute() async {
        let service = FakeService([.nothing, finished])
        await #expect(throws: ComputerModelError.timedOut) {
            try await model(service, clock: RetryClock(limitPasses: true)).begin("Hi", picture: picture(1))
        }
        #expect(service.requests.count == 1)
    }

    @Test func afterAFailureTheSameResultsCanBeSentAgain() async throws {
        let service = FakeService([answer(call("a")), .body("", status: 400), finished])
        let computer = model(service)
        _ = try await computer.begin("Hi", picture: picture(1))
        await #expect(throws: ComputerModelError.self) { try await computer.reply([done("a")], picture: picture(2)) }
        _ = try await computer.reply([done("a")], picture: picture(2))
        #expect(service.requests[1].httpBody == service.requests[2].httpBody)
    }

    @Test(arguments: [400, 401, 403, 404, 429, 500])
    func noErrorTextHoldsTheKey(status: Int) async {
        // The key sits where the text is cut off, so that half of it could stay.
        let message = String(repeating: "x", count: 190) + " " + key
        let trouble = FakeService.Answer.body(#"{"error": {"message": "\#(message) \#(key)"}}"#, status: status)
        let computer = model(FakeService([trouble, trouble, trouble]))
        do {
            _ = try await computer.begin("Hi", picture: picture(1))
            Issue.record("It should have failed.")
        } catch {
            for text in [error.localizedDescription, "\(error)", String(reflecting: error)] {
                #expect(!text.contains("AIza"))
            }
        }
        var dumped = ""
        dump(computer, to: &dumped)
        #expect(!dumped.contains(key))
    }

    // MARK: - Stopping

    private func untilAsked(_ service: FakeService) async throws {
        while service.requests.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
    }

    @Test(.timeLimit(.minutes(1))) func cancellingEndsTheRequest() async throws {
        let service = FakeService([.nothing])
        let computer = model(service)
        let asking = Task { try await computer.begin("Hi", picture: picture(1)) }
        try await untilAsked(service)
        asking.cancel()
        await #expect(throws: CancellationError.self) { try await asking.value }
        #expect(service.requests.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func closingEndsTheRequestAndTheModel() async throws {
        let service = FakeService([.nothing])
        let computer = model(service)
        let asking = Task { try await computer.begin("Hi", picture: picture(1)) }
        try await untilAsked(service)
        await computer.close()
        await #expect(throws: ComputerModelError.closed) { try await asking.value }
        await #expect(throws: ComputerModelError.closed) { try await computer.begin("Hi", picture: picture(1)) }
        #expect(service.requests.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func oneRequestAtATime() async throws {
        let service = FakeService([.nothing])
        let computer = model(service)
        let asking = Task { try await computer.begin("Hi", picture: picture(1)) }
        try await untilAsked(service)
        await #expect(throws: ComputerModelError.outOfTurn) { try await computer.begin("Two", picture: picture(1)) }
        asking.cancel()
        _ = await asking.result
    }
}
