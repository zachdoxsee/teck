import CoreGraphics
import Foundation
import ImageIO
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
    func messages(_ index: Int) -> [[String: Any]] { bodies[index]["messages"] as? [[String: Any]] ?? [] }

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

private let key = "sk-ant-secret-key"

private func model(
    _ service: FakeService, clock: RetryClock = RetryClock(), choice: ComputerModelChoice = .opus
) -> ClaudeComputer {
    ClaudeComputer(apiKey: key, model: choice, clock: clock) { try await service.answer($0) }
}

/// 200 by 100 pixels, each number in another grey.
private func picture(_ number: UInt8) -> ModelPicture {
    let context = CGContext(
        data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGImageAlphaInfo.none.rawValue)!
    context.setFillColor(gray: Double(number) / 10, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
    let data = NSMutableData()
    let file = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(file, context.makeImage()!, nil)
    CGImageDestinationFinalize(file)
    return ModelPicture(jpeg: data as Data)
}

private func image(_ number: UInt8) -> String {
    #"{"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": "\#(picture(number).jpeg.base64EncodedString())"}}"#
}

private func call(_ id: String, _ name: String = "screenshot", _ input: String = "{}") -> String {
    #"{"type": "tool_use", "id": "\#(id)", "name": "\#(name)", "input": \#(input), "toolset_name": "computer"}"#
}

private func answer(_ blocks: String..., reason: String = "tool_use") -> FakeService.Answer {
    .body(#"{"type": "message", "stop_reason": "\#(reason)", "content": [\#(blocks.joined(separator: ", "))]}"#)
}

private func done(_ id: String, _ text: String = "Done.") -> CallResult {
    CallResult(id: id, name: "take_screenshot", text: text)
}

private func same(_ a: Any?, _ json: String) throws -> Bool {
    let b = try JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed)
    return (a as? NSObject) == (b as? NSObject)
}

/// Without the marks for the cache, which move on with each request.
private func unmarked(_ messages: [[String: Any]]) -> NSArray {
    messages.map { message in
        let content = message["content"] as? [[String: Any]] ?? []
        return ["role": message["role"] ?? "", "content": content.map { $0.filter { $0.key != "cache_control" } }]
    } as NSArray
}

private let finished = answer(#"{"type": "text", "text": "The note is open."}"#, reason: "end_turn")

struct ClaudeComputerTests {
    // MARK: - Requests

    @Test func theFirstRequest() async throws {
        let service = FakeService([finished])
        let turn = try await model(service).begin("Open my note", picture: picture(1))
        #expect(turn.text == "The note is open.")
        #expect(turn.calls.isEmpty)

        let request = try #require(service.requests.first)
        #expect(request.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == key)
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2026-10-21")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")

        var body = service.bodies[0]
        let tools = body.removeValue(forKey: "tools") as? [[String: Any]] ?? []
        #expect(tools.map { $0["name"] as? String } == [nil, "open_app", "answer"])
        #expect(try same(tools[0], """
            {"type": "computer_toolset_20260801", "configs": {
              "zoom": {"enabled": false}, "left_mouse_down": {"enabled": false}, "left_mouse_up": {"enabled": false},
              "hold_key": {"enabled": false}, "cursor_position": {"enabled": false}}}
            """))
        let system = body.removeValue(forKey: "system") as? [[String: Any]]
        #expect(system?.first?["text"] as? String == ClaudeComputer.systemInstruction)
        #expect(system?.first?["cache_control"] != nil)
        #expect(unmarked(service.messages(0)) == [["role": "user", "content": [
            ["type": "text", "text": "Open my note"],
            ["type": "image", "source": [
                "type": "base64", "media_type": "image/jpeg", "data": picture(1).jpeg.base64EncodedString(),
            ]],
        ]]] as NSArray)
        body.removeValue(forKey: "messages")
        #expect(try same(body, """
            {"model": "claude-opus-5-6", "max_tokens": 16000, "thinking": {"type": "adaptive"},
             "output_config": {"effort": "low"}}
            """))
    }

    @Test func theSecondRequestHoldsTheBlocksAsTheyCame() async throws {
        let blocks = [
            #"{"type": "thinking", "thinking": "", "signature": "a/b+c=="}"#,
            #"{"type": "something_new", "nested": {"a": [1, 2.5, null, true, 12345678901234567]}}"#,
            call("c1", "left_click", #"{"coordinate": [100, 25]}"#),
            #"{"type": "tool_use", "id": "c2", "name": "open_app", "input": {"name": "Notes"}}"#,
        ]
        let service = FakeService([answer(blocks[0], blocks[1], blocks[2], blocks[3]), finished])
        let computer = model(service)
        let turn = try await computer.begin("Hi", picture: picture(1))
        #expect(try turn.calls.map { try ComputerStep($0) } == [.click(x: 500, y: 250, .single), .openApp("Notes")])
        _ = try await computer.reply([done("c1"), done("c2", "Opened.")], picture: picture(2))

        let messages = service.messages(1)
        #expect(messages.map { $0["role"] as? String } == ["user", "assistant", "user"])
        #expect(try same(messages[1]["content"], "[" + blocks.joined(separator: ", ") + "]"))
        // Only the calls of the toolset get its name back.
        #expect(try same(messages[2]["content"], """
            [{"type": "tool_result", "tool_use_id": "c1", "toolset_name": "computer",
              "content": [{"type": "text", "text": "Done."}]},
             {"type": "tool_result", "tool_use_id": "c2", "cache_control": {"type": "ephemeral"},
              "content": [{"type": "text", "text": "Opened."}, \(image(2))]}]
            """))
        for name in ["tools", "system", "thinking", "output_config", "model"] {
            #expect(service.bodies[1][name] as? NSObject == service.bodies[0][name] as? NSObject)
        }
    }

    /// Claude's thinking counts only after the very same messages.
    @Test func nothingSaidEarlierEverChanges() async throws {
        let service = FakeService([answer(call("a")), answer(call("b")), answer(call("c")), answer(call("d")), finished])
        let computer = model(service)
        _ = try await computer.begin("Hi", picture: picture(1))
        for (index, id) in ["a", "b", "c", "d"].enumerated() {
            _ = try await computer.reply([done(id)], picture: picture(UInt8(index + 2)))
        }
        for index in 1...4 {
            let (before, now) = (service.messages(index - 1), service.messages(index))
            #expect(now.count == before.count + 2)
            #expect(unmarked(Array(now.prefix(before.count))) == unmarked(before))
            // The service allows four marks, and one is after the system text.
            let marks = now.flatMap { $0["content"] as? [[String: Any]] ?? [] }.filter { $0["cache_control"] != nil }
            #expect(marks.count == 2)
        }
    }

    @Test func afterAFailedStepThePictureIsWithTheLastOneThatWorked() async throws {
        let service = FakeService([answer(call("a"), call("b"), call("c")), finished])
        let computer = model(service)
        _ = try await computer.begin("Hi", picture: picture(1))
        _ = try await computer.reply(
            [
                done("a"), CallResult(id: "b", name: "x", text: "No such app.", isError: true),
                CallResult(id: "c", name: "x", text: TaskRunner.notDone, isError: true),
            ],
            picture: picture(2))
        #expect(try same(unmarked(service.messages(1))[2], """
            {"role": "user", "content": [
              {"type": "tool_result", "tool_use_id": "a", "toolset_name": "computer",
               "content": [{"type": "text", "text": "Done."}, \(image(2))]},
              {"type": "tool_result", "tool_use_id": "b", "toolset_name": "computer", "is_error": true,
               "content": [{"type": "text", "text": "No such app."}]},
              {"type": "tool_result", "tool_use_id": "c", "toolset_name": "computer", "is_error": true, "content": [
               {"type": "text", "text": "Not executed: an earlier computer action in this turn failed."}]}]}
            """))
    }

    @Test func whenEveryStepFailedThePictureComesAfterTheResults() async throws {
        let service = FakeService([answer(call("a")), finished])
        let computer = model(service)
        _ = try await computer.begin("Hi", picture: picture(1))
        _ = try await computer.reply([CallResult(id: "a", name: "x", text: "No.", isError: true)], picture: picture(2))
        let content = service.messages(1)[2]["content"] as? [[String: Any]]
        #expect(content?.map { $0["type"] as? String } == ["tool_result", "text", "image"])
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

    @Test func aDamagedPictureIsNotSent() async {
        let service = FakeService([finished])
        await #expect(throws: ComputerModelError.self) {
            try await model(service).begin("Hi", picture: ModelPicture(jpeg: Data([1])))
        }
        #expect(service.requests.isEmpty)
    }

    // MARK: - Steps

    @Test(arguments: [
        ("screenshot", "{}", ComputerStep.screenshot),
        ("double_click", #"{"coordinate": [0, 100]}"#, .click(x: 0, y: 999, .double)),
        ("right_click", #"{"coordinate": [200, 0], "text": ""}"#, .click(x: 999, y: 0, .right)),
        ("type", #"{"text": "Hello"}"#, .type("Hello", pressEnter: false)),
        ("type", #"{"text": "Hello\n"}"#, .type("Hello", pressEnter: true)),
        ("type", #"{"text": "\n"}"#, .key(["return"])),
        ("key", #"{"text": "super+shift+n"}"#, .key(["cmd", "shift", "n"])),
        ("key", #"{"text": "Return", "repeat": 1}"#, .key(["return"])),
        ("wait", #"{"duration": 2}"#, .wait(2)),
    ])
    func whatClaudeWantsBecomesAStep(name: String, input: String, step: ComputerStep) async throws {
        let turn = try await model(FakeService([answer(call("a", name, input))])).begin("Hi", picture: picture(1))
        #expect(try ComputerStep(turn.calls[0]) == step)
    }

    @Test func dragAndScroll() async throws {
        let turn = try await model(FakeService([answer(
            call("a", "left_click_drag", #"{"start_coordinate": [20, 10], "coordinate": [40, 20]}"#),
            call("b", "scroll", #"{"coordinate": [100, 50], "scroll_direction": "down", "scroll_amount": 3}"#)
        )])).begin("Hi", picture: picture(1))
        #expect(turn.calls.map(\.name) == ["drag_and_drop", "scroll"])
        #expect(try same(JSONSerialization.jsonObject(with: turn.calls[0].arguments),
                         #"{"start_x": 100, "start_y": 100, "end_x": 200, "end_y": 200}"#))
        #expect(try same(JSONSerialization.jsonObject(with: turn.calls[1].arguments),
                         #"{"x": 500, "y": 500, "direction": "down", "magnitude_in_pixels": 300}"#))
        for call in turn.calls { _ = try ComputerStep(call) }
    }

    /// Claude hears why, instead of Tecc doing something else.
    @Test(arguments: [
        ("left_click", "{}"), ("left_click", #"{"coordinate": [201, 5]}"#), ("left_click", #"{"coordinate": [1]}"#),
        ("left_click", #"{"coordinate": [1, 1], "text": "shift"}"#), ("key", #"{"text": "Down", "repeat": 5}"#),
        ("key", "{}"), ("type", "{}"), ("zoom", #"{"region": [0, 0, 1, 1]}"#), ("hold_key", #"{"text": "a", "duration": 1}"#),
        ("scroll", #"{"coordinate": [1, 1], "scroll_direction": "down"}"#), ("something_new", "{}"),
    ])
    func whatCannotBeDoneIsExplained(name: String, input: String) async throws {
        let turn = try await model(FakeService([answer(call("a", name, input))])).begin("Hi", picture: picture(1))
        #expect(throws: UnreadableStep.self) { try ComputerStep(turn.calls[0]) }
    }

    // MARK: - Answers

    @Test func usageCountsEverythingThatWasRead() async throws {
        let service = FakeService([.body("""
            {"stop_reason": "end_turn", "content": [], "usage": {"input_tokens": 10, "cache_read_input_tokens": 200,
             "cache_creation_input_tokens": 30, "output_tokens": 5}}
            """)])
        let turn = try await model(service).begin("Hi", picture: picture(1))
        #expect(turn.usage == ModelUsage(input: 240, cached: 200, output: 5, written: 30))
    }

    @Test(arguments: [
        "", "<html>", "[]", "{}", #"{"stop_reason": "end_turn"}"#, #"{"stop_reason": "end_turn", "content": [1]}"#,
        #"{"stop_reason": "end_turn", "content": [{"type": "thinking", "n": 1e999}]}"#,
        #"{"stop_reason": "tool_use", "content": []}"#,
        #"{"stop_reason": "end_turn", "content": [{"type": "tool_use", "id": "a", "name": "wait", "input": {}}]}"#,
        #"{"stop_reason": "tool_use", "content": [{"type": "tool_use", "name": "wait", "input": {}}]}"#,
        #"{"stop_reason": "tool_use", "content": [{"type": "tool_use", "id": "a", "name": "wait", "input": [1]}]}"#,
        #"{"stop_reason": "tool_use", "content": [{"type": "tool_use", "id": "a", "name": "w", "input": {}}, {"type": "tool_use", "id": "a", "name": "w", "input": {}}]}"#,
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
        ("max_tokens", ComputerModelError.notFinished), ("pause_turn", .notFinished),
        ("refusal", .refused("Claude declined it for safety reasons.")),
    ])
    func anAnswerThatDidNotFinish(reason: String, error: ComputerModelError) async {
        let service = FakeService([answer(call("a"), reason: reason)])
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
        (400, #"{"error": {"type": "invalid_request_error", "message": "Bad\n field."}}"#, ComputerModelError.refused("Bad field.")),
        (400, "", .refused("")),
        (400, #"{"error": {"message": "Your credit balance is too low to access the Anthropic API."}}"#, .limitReached),
        (401, "", .keyRefused), (402, "", .limitReached), (403, "", .modelNotAvailable), (404, "", .modelNotAvailable),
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
                #expect(!text.contains("sk-ant"))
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
