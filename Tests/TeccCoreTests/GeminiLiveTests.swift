import Foundation
import Synchronization
import Testing
@testable import TeccCore

private struct TestError: LocalizedError {
    let errorDescription: String?
}

/// A clock that moves only when told to.
private final class ManualClock: Clock {
    struct Instant: InstantProtocol {
        var offset: Swift.Duration
        func advanced(by duration: Swift.Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Swift.Duration { other.offset - offset }
        static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }

    private struct State {
        var now = Instant(offset: .zero)
        var sleepers: [UUID: (deadline: Instant, wake: CheckedContinuation<Void, any Error>)] = [:]
    }

    private let state = Mutex(State())
    let minimumResolution = Swift.Duration.zero
    var now: Instant { state.withLock { $0.now } }
    var sleeperCount: Int { state.withLock { $0.sleepers.count } }

    func sleep(until deadline: Instant, tolerance: Swift.Duration?) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (wake: CheckedContinuation<Void, any Error>) in
                let cancelled = state.withLock { state in
                    if Task.isCancelled { return true }
                    state.sleepers[id] = (deadline, wake)
                    return false
                }
                if cancelled { wake.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            state.withLock { $0.sleepers.removeValue(forKey: id) }?.wake.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Swift.Duration) {
        let due = state.withLock { state in
            state.now = state.now.advanced(by: duration)
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
            for id in due.keys { state.sleepers[id] = nil }
            return due.values.map(\.wake)
        }
        for wake in due { wake.resume() }
    }
}

private final class FakeSocket: LiveSocket {
    private struct State {
        var offered: [String] = []
        var sent: [String] = []
        var sendError: TestError?
        var holdsSends = false
        var held: [CheckedContinuation<Void, Never>] = []
        var isClosed = false
    }

    private let state: Mutex<State>
    private let incoming = AsyncStream.makeStream(of: SocketEvent.self)

    init(sendError: TestError? = nil, holdsSends: Bool = false) {
        state = Mutex(State(sendError: sendError, holdsSends: holdsSends))
    }

    /// Everything handed over, in order, whether or not it went out.
    var offeredTypes: [String] {
        state.withLock { $0.offered }.map {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?["event_type"] as? String ?? "?"
        }
    }
    var sentText: [String] { state.withLock { $0.sent } }
    var sent: [[String: Any]] {
        sentText.map { (try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) ?? [:] }
    }
    var types: [String] { sent.map { $0["event_type"] as? String ?? "?" } }
    var frames: [String] {
        sent.filter { $0["event_type"] as? String == "input.video.append" }.map { $0["data"] as? String ?? "?" }
    }
    var isClosed: Bool { state.withLock { $0.isClosed } }
    var heldCount: Int { state.withLock { $0.held.count } }

    func holdSends() { state.withLock { $0.holdsSends = true } }

    func failSends(_ message: String = "broken") {
        state.withLock { $0.sendError = TestError(errorDescription: message) }
    }

    func releaseFirstSend() { state.withLock { $0.held.removeFirst() }.resume() }

    func releaseSends() {
        let held = state.withLock { state in
            state.holdsSends = false
            defer { state.held = [] }
            return state.held
        }
        for sender in held { sender.resume() }
    }

    func serve(_ json: String) { incoming.continuation.yield(.message(Data(json.utf8))) }
    func hangUp(_ code: Int) { incoming.continuation.yield(.closed(code: code)) }

    nonisolated(nonsending) func send(_ text: String) async throws {
        state.withLock { $0.offered.append(text) }
        await withCheckedContinuation { sender in
            let goesNow = state.withLock { state in
                if state.holdsSends { state.held.append(sender) }
                return !state.holdsSends
            }
            if goesNow { sender.resume() }
        }
        try state.withLock {
            if let error = $0.sendError { throw error }
            if $0.isClosed { throw TestError(errorDescription: "closed") }
            $0.sent.append(text)
        }
    }

    func receive() async -> SocketEvent {
        for await event in incoming.stream { return event }
        return .closed(code: 1006)
    }

    func close() {
        state.withLock { $0.isClosed = true }
        incoming.continuation.finish()
    }
}

/// Hands out fake sockets and keeps the requests that asked for them.
private final class FakeService: Sendable {
    private struct State {
        var planned: [FakeSocket] = []
        var sockets: [FakeSocket] = []
        var requests: [URLRequest] = []
    }

    private let state = Mutex(State())
    var sockets: [FakeSocket] { state.withLock { $0.sockets } }
    var requests: [URLRequest] { state.withLock { $0.requests } }

    func socket(_ index: Int) throws -> FakeSocket {
        try #require(sockets.count > index ? sockets[index] : nil)
    }

    func plan(_ socket: FakeSocket) { state.withLock { $0.planned.append(socket) } }

    func open(_ request: URLRequest) -> any LiveSocket {
        state.withLock { state in
            let socket = state.planned.isEmpty ? FakeSocket() : state.planned.removeFirst()
            state.sockets.append(socket)
            state.requests.append(request)
            return socket
        }
    }
}

/// Lets other tasks run until `condition` holds.
private func until(
    _ condition: @Sendable () -> Bool, sourceLocation: SourceLocation = #_sourceLocation
) async {
    let deadline = ContinuousClock.now + .seconds(5)
    while !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("Timed out", sourceLocation: sourceLocation)
            return
        }
        await Task.yield()
    }
}

@Suite(.timeLimit(.minutes(1)))
struct GeminiLiveTests {
    private static let key = "TEST-KEY-not-real-123"
    private static let created = #"{"event_type":"interaction.created","interaction_id":"int_1"}"#
    private static let reconnect = #"{"event_type":"interaction.requires_reconnection"}"#
    private static let idle = #"{"event_type":"interaction.status_update","status":"idle"}"#

    /// The usage event for 12 tokens reported by a message of this type.
    private static func usage(from type: String) -> ModelEvent {
        .usage(Data(#"{"event_type":"\#(type)","usage":{"total_tokens":12}}"#.utf8))
    }

    private let service = FakeService()
    private let clock = ManualClock()
    private let model: GeminiLive

    init() {
        let service = service
        model = GeminiLive(apiKey: Self.key, clock: clock) { service.open($0) }
    }

    private func connected() async throws -> FakeSocket {
        try await model.connect()
        return try #require(service.sockets.last)
    }

    /// Events up to and not including the next `.idle`, which the server is
    /// made to send now. Shows that something produced no event.
    private func eventsNow(from socket: FakeSocket) async -> [ModelEvent] {
        socket.serve(Self.idle)
        var seen: [ModelEvent] = []
        for await event in model.events {
            if event == .idle { break }
            seen.append(event)
        }
        return seen
    }

    private func nextEvent() async -> ModelEvent? {
        for await event in model.events { return event }
        return nil
    }

    /// Runs the frame timer out. A frame that was still waiting has then gone out.
    private func letTheSecondEnd(on socket: FakeSocket) async {
        clock.advance(by: .seconds(1))
        while await model.isPacing, socket.frames.isEmpty { await Task.yield() }
    }

    private static func call(_ id: String, _ name: String = "look", arguments: String = "{}") -> String {
        #"{"event_type":"function_call","call_id":"\#(id)","name":"\#(name)","arguments":\#(arguments)}"#
    }

    private func receiveCall(_ id: String, from socket: FakeSocket) async throws -> ToolCall {
        socket.serve(Self.call(id))
        guard case .toolCall(let call) = await nextEvent() else {
            throw TestError(errorDescription: "no tool call")
        }
        return call
    }

    // MARK: - Connecting

    @Test func connectsWithTheKeyInAHeaderOnly() async throws {
        _ = try await connected()
        let request = try #require(service.requests.first)
        #expect(request.url?.absoluteString == "wss://generativelanguage.googleapis.com/v1beta/interactions/live")
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == Self.key)
        #expect(service.requests.count == 1)
    }

    @Test func firstMessageCreatesTheInteraction() async throws {
        let socket = try await connected()
        let first = try #require(socket.sent.first)
        #expect(socket.sent.count == 1)
        #expect(first["event_type"] as? String == "interaction.create")
        #expect(first["model"] as? String == "gemini-live-1")
        #expect(first["store"] as? Bool == false)
        #expect((first["generation_config"] as? [String: Any])?["thinking_level"] as? String == "low")
        #expect((first["system_instruction"] as? String)?.isEmpty == false)
        #expect(!socket.sentText.joined().contains(Self.key))
    }

    @Test func offersTheNineTools() async throws {
        let socket = try await connected()
        let tools = try #require(socket.sent.first?["tools"] as? [[String: Any]])
        let expected: [String: Set<String>] = [
            "look": [],
            "press": ["control", "risky", "why"],
            "set_text": ["control", "text", "risky", "why"],
            "click": ["x", "y", "risky", "why"],
            "type": ["text", "risky", "why"],
            "keys": ["keys", "risky", "why"],
            "scroll": ["x", "y", "direction", "amount", "risky", "why"],
            "open_app": ["name", "risky", "why"],
            "wait": ["seconds"],
        ]
        #expect(tools.count == 9)
        #expect(Set(tools.compactMap { $0["name"] as? String }) == Set(expected.keys))
        for tool in tools {
            let name = try #require(tool["name"] as? String)
            #expect(tool["type"] as? String == "function")
            let description = try #require(tool["description"] as? String)
            #expect(!description.isEmpty && !description.contains("\n"))
            let schema = try #require(tool["parameters"] as? [String: Any])
            #expect(schema["type"] as? String == "object")
            let properties = try #require(schema["properties"] as? [String: [String: Any]])
            #expect(Set(properties.keys) == expected[name], "\(name)")
            #expect(Set(schema["required"] as? [String] ?? []) == expected[name], "\(name)")
            for axis in ["x", "y"] where properties[axis] != nil {
                #expect(properties[axis]?["type"] as? String == "integer")
                #expect(properties[axis]?["minimum"] as? Int == 0)
                #expect(properties[axis]?["maximum"] as? Int == 1000)
            }
            if name == "wait" { #expect(properties["seconds"]?["maximum"] as? Int == 5) }
            if properties["risky"] != nil {
                #expect(properties["risky"]?["type"] as? String == "boolean")
                #expect(properties["why"]?["type"] as? String == "string")
            }
        }
    }

    @Test func connectingTwiceThrows() async throws {
        _ = try await connected()
        await #expect(throws: GeminiLiveError.alreadyConnected) { try await model.connect() }
        #expect(service.sockets.count == 1)
    }

    @Test func aFailedConnectThrowsWithoutTheKeyAndCanBeTriedAgain() async throws {
        service.plan(FakeSocket(sendError: TestError(errorDescription: "refused\nkey \(Self.key)")))
        do {
            try await model.connect()
            Issue.record("Should throw")
        } catch {
            for text in ["\(error)", String(reflecting: error), error.localizedDescription] {
                #expect(!text.contains(Self.key))
            }
            #expect(error as? GeminiLiveError == .connectionFailed("refused key [key]"))
        }
        #expect(try service.socket(0).isClosed)
        let socket = try await connected()
        #expect(await eventsNow(from: socket).isEmpty)
    }

    @Test func sendsThrowBeforeConnecting() async {
        await #expect(throws: GeminiLiveError.notConnected) { try await model.send(text: "hi") }
        await #expect(throws: GeminiLiveError.notConnected) { try await model.send(frame: Data([1])) }
    }

    // MARK: - Text and results

    @Test func textGoesOutAsAnInputTurn() async throws {
        let socket = try await connected()
        try await model.send(text: "Open \"Notes\"")
        let sent = try #require(socket.sent.last)
        #expect(sent["event_type"] as? String == "input")
        #expect(sent["content"] as? [[String: String]] == [["type": "text", "text": "Open \"Notes\""]])
    }

    @Test(arguments: [false, true])
    func resultsKeepTheCallIDAndName(isError: Bool) async throws {
        let socket = try await connected()
        socket.serve(Self.call("c1", "press", arguments: #"{"control":3}"#))
        let event = await nextEvent()
        let call = ToolCall(id: "c1", name: "press", arguments: Data(#"{"control":3}"#.utf8))
        #expect(event == .toolCall(call))
        guard case .toolCall(let received) = event else { return }
        try await model.send(result: "Done", isError: isError, for: received)
        let sent = try #require(socket.sent.last)
        #expect(sent["event_type"] as? String == "function_result")
        #expect(sent["call_id"] as? String == "c1")
        #expect(sent["name"] as? String == "press")
        #expect(sent["is_error"] as? Bool == isError)
        #expect(sent["result"] as? String == "Done")
    }

    @Test func aCallIsAnsweredOnce() async throws {
        let socket = try await connected()
        let call = try await receiveCall("c1", from: socket)
        try await model.send(result: "Done", isError: false, for: call)
        await #expect(throws: GeminiLiveError.callNotOpen) {
            try await model.send(result: "Again", isError: false, for: call)
        }
        #expect(socket.types == ["interaction.create", "function_result"])
    }

    // MARK: - Tool calls

    @Test func argumentsInAStringAreUnpacked() async throws {
        let socket = try await connected()
        socket.serve(Self.call("c1", "wait", arguments: #""{\"seconds\": 2}""#))
        let expected = ToolCall(id: "c1", name: "wait", arguments: Data(#"{"seconds":2}"#.utf8))
        #expect(await nextEvent() == .toolCall(expected))
    }

    @Test(arguments: [
        #"{"event_type":"function_call","call_id":"c1","name":"look"}"#,
        #"{"event_type":"function_call","call_id":"c1","name":"look","arguments":null}"#,
    ])
    func missingArgumentsAreAnEmptyObject(json: String) async throws {
        let socket = try await connected()
        socket.serve(json)
        #expect(await nextEvent() == .toolCall(ToolCall(id: "c1", name: "look", arguments: Data("{}".utf8))))
    }

    /// -1e999 is read as minus infinity, which cannot be written as JSON.
    @Test(arguments: [
        "[1]", "7", #""{\"control\":""#, #""[1]""#, #"{"control":-1e999}"#, #"{"a":[{"b":-1e999}]}"#,
        #""{\"control\":-1e999}""#,
    ])
    func unreadableArgumentsFailAndAreAnswered(arguments: String) async throws {
        let socket = try await connected()
        socket.serve(Self.call("c1", "press", arguments: arguments))
        socket.serve(Self.call("c1", "press", arguments: arguments))
        let events = await eventsNow(from: socket)
        #expect(events.count == 1)
        guard case .failed(let reason) = events.first else {
            Issue.record("Expected a failure, got \(events)")
            return
        }
        #expect(!reason.isEmpty && !reason.contains("\n") && reason.count <= 200)
        await until { socket.sent.count == 2 }
        let answer = try #require(socket.sent.last)
        #expect(answer["event_type"] as? String == "function_result")
        #expect(answer["call_id"] as? String == "c1")
        #expect(answer["name"] as? String == "press")
        #expect(answer["is_error"] as? Bool == true)
        #expect((answer["result"] as? String)?.isEmpty == false)
    }

    @Test(arguments: [
        #"{"event_type":"function_call","name":"press","arguments":{}}"#,
        #"{"event_type":"function_call","call_id":"","name":"press","arguments":{}}"#,
        #"{"event_type":"function_call","call_id":"c1","arguments":{}}"#,
        #"{"event_type":"function_call","call_id":5,"name":"press","arguments":{}}"#,
    ])
    func badToolCallsBecomeFailures(json: String) async throws {
        let socket = try await connected()
        socket.serve(json)
        let events = await eventsNow(from: socket)
        #expect(events.count == 1)
        guard case .failed(let reason) = events.first else {
            Issue.record("Expected a failure, got \(events)")
            return
        }
        #expect(!reason.isEmpty && !reason.contains("\n") && reason.count <= 200)
    }

    @Test func aRepeatedCallIsIgnored() async throws {
        let socket = try await connected()
        let call = try await receiveCall("c1", from: socket)
        socket.serve(Self.call("c1"))
        #expect(await eventsNow(from: socket).isEmpty)
        try await model.send(result: "Done", isError: false, for: call)
        socket.serve(Self.call("c1"))
        #expect(await eventsNow(from: socket).isEmpty)
    }

    // MARK: - Other server events

    @Test func modelTranscriptBecomesText() async throws {
        let socket = try await connected()
        // Source on the piece itself, as the brief has it.
        socket.serve(#"{"event_type":"output.transcript.delta","source":"model","text":"Rea"}"#)
        socket.serve(#"{"event_type":"output.transcript.delta","source":"user","text":"no"}"#)
        // Source on the start, as Google's guide has it.
        socket.serve(#"{"event_type":"output.transcript.start","transcript_id":"t1","source":"model"}"#)
        socket.serve(#"{"event_type":"output.transcript.start","transcript_id":"t2","source":"user"}"#)
        socket.serve(#"{"event_type":"output.transcript.delta","transcript_id":"t1","text":"dy"}"#)
        socket.serve(#"{"event_type":"output.transcript.delta","transcript_id":"t2","text":"no"}"#)
        socket.serve(#"{"event_type":"output.transcript.delta","transcript_id":"t1","transcription_type":"interim","text":"no"}"#)
        socket.serve(#"{"event_type":"output.transcript.delta","transcript_id":"t1","transcription_type":"final","text":"."}"#)
        socket.serve(#"{"event_type":"output.transcript.stop","transcript_id":"t1"}"#)
        // Nobody said whose words these are.
        socket.serve(#"{"event_type":"output.transcript.delta","transcript_id":"t1","text":"no"}"#)
        #expect(await eventsNow(from: socket) == [.text("Rea"), .text("dy"), .text(".")])
    }

    @Test(arguments: [
        #"{"event_type":"output.audio.append","data":"AAAA"}"#,
        #"{"event_type":"something.new","text":"x"}"#,
        #"{"event_type":"interaction.status_update","status":"in_progress"}"#,
        #"{"event_type":"output.transcript.delta","source":"model"}"#,
        #"{"text":"no type"}"#, "[]", "7", "not json", "",
    ])
    func audioUnknownAndBrokenMessagesAreIgnored(json: String) async throws {
        let socket = try await connected()
        socket.serve(json)
        #expect(await eventsNow(from: socket).isEmpty)
    }

    @Test func severalEventsInOneMessageAreAllRead() async throws {
        let socket = try await connected()
        socket.serve(#"{"events":[\#(Self.created),\#(Self.call("c1")),\#(Self.call("c2"))]}"#)
        #expect(await eventsNow(from: socket).count == 2)
    }

    /// The type stays in, because some messages count one turn and others the whole session.
    @Test(arguments: [
        ("usage_update", #"{"event_type":"usage_update","usage":{"total_tokens":12}}"#),
        ("usage_update", #"{"event_type":"usage_update","total_tokens":12}"#),
        (
            "interaction.status_update",
            #"{"event_type":"interaction.status_update","status":"in_progress","usage":{"total_tokens":12}}"#
        ),
    ])
    func usageIsPassedOnInOneFormat(type: String, json: String) async throws {
        let socket = try await connected()
        socket.serve(json)
        #expect(await eventsNow(from: socket) == [Self.usage(from: type)])
    }

    @Test(arguments: [
        #"{"event_type":"usage_update","usage":{"total_tokens":-1e999}}"#,
        #"{"event_type":"usage_update","total_tokens":-1e999}"#,
    ])
    func usageThatIsNotJSONIsSkipped(json: String) async throws {
        let socket = try await connected()
        socket.serve(json)
        #expect(await eventsNow(from: socket).isEmpty)
    }

    @Test func usageComesBeforeIdle() async throws {
        let socket = try await connected()
        socket.serve(#"{"event_type":"interaction.status_update","status":"idle","usage":{"total_tokens":12}}"#)
        #expect(await nextEvent() == Self.usage(from: "interaction.status_update"))
        #expect(await nextEvent() == .idle)
    }

    @Test(arguments: ["failed", "incomplete", "budget_exceeded"])
    func aStatusThatEndsTheWorkIsAFailure(status: String) async throws {
        let socket = try await connected()
        socket.serve(#"{"event_type":"interaction.status_update","status":"\#(status)","usage":{"total_tokens":12}}"#)
        let events = await eventsNow(from: socket)
        #expect(events.count == 2)
        #expect(events.first == Self.usage(from: "interaction.status_update"))
        guard case .failed(let reason) = events.last else {
            Issue.record("Expected a failure, got \(events)")
            return
        }
        #expect(reason.hasSuffix(".") && !reason.contains("_"))
    }

    @Test(arguments: ["requires_action", "completed", "cancelled", "queued", "requires_continuation"])
    func otherStatusesAreIgnored(status: String) async throws {
        let socket = try await connected()
        socket.serve(#"{"event_type":"interaction.status_update","status":"\#(status)"}"#)
        #expect(await eventsNow(from: socket).isEmpty)
    }

    @Test(arguments: ["interaction.completed", "interaction.cancelled", "interaction.canceled"])
    func theEndOfTheInteractionDisconnectsOnce(type: String) async throws {
        let first = try await connected()
        first.serve(Self.created)
        let open = try await receiveCall("c1", from: first)
        first.serve(Self.reconnect)
        first.serve(#"{"event_type":"\#(type)","usage":{"total_tokens":12}}"#)
        first.serve(Self.idle)
        first.hangUp(1000)
        #expect(await nextEvent() == Self.usage(from: type))
        #expect(await nextEvent() == .disconnected)
        #expect(first.isClosed)
        await #expect(throws: GeminiLiveError.notConnected) {
            try await model.send(result: "Done", isError: false, for: open)
        }
        #expect(service.sockets.count == 1)
        let second = try await connected()
        #expect(await eventsNow(from: second).isEmpty)
        #expect(second.types == ["interaction.create"])
    }

    @Test(arguments: [
        (#"{"code":8,"message":"Quota\n\#(key) used"}"#, "Quota [key] used"),
        (#"{"message":"Quota used"}"#, "Quota used"),
        (#"{"code":8}"#, "The service ended the session with error code 8."),
    ])
    func anErrorAtTheEndIsPassedOnFirst(status: String, reason: String) async throws {
        let socket = try await connected()
        socket.serve(#"{"event_type":"interaction.completed","status":\#(status),"usage":{"total_tokens":12}}"#)
        #expect(await nextEvent() == Self.usage(from: "interaction.completed"))
        #expect(await nextEvent() == .failed(reason))
        #expect(await nextEvent() == .disconnected)
    }

    @Test(arguments: [#"{}"#, #"{"code":0,"message":"OK"}"#])
    func anEndWithoutAnErrorIsNotAFailure(status: String) async throws {
        let socket = try await connected()
        socket.serve(#"{"event_type":"interaction.completed","status":\#(status)}"#)
        #expect(await nextEvent() == .disconnected)
    }

    @Test func serverErrorsBecomeOneShortLineWithoutTheKey() async throws {
        let socket = try await connected()
        let long = String(repeating: "x", count: 500)
        socket.serve(#"{"event_type":"error","error":{"code":"denied","message":"Bad key\n\#(Self.key) \#(long)"}}"#)
        guard case .failed(let reason) = await nextEvent() else {
            Issue.record("Expected a failure")
            return
        }
        #expect(reason.hasPrefix("denied: Bad key [key] xxx"))
        #expect(!reason.contains(Self.key))
        #expect(!reason.contains { $0.isNewline })
        #expect(reason.count <= 200)
        socket.serve(#"{"event_type":"error"}"#)
        guard case .failed(let unnamed) = await nextEvent() else {
            Issue.record("Expected a failure")
            return
        }
        #expect(!unnamed.isEmpty)
    }

    @Test func aKeyCutByTheLengthLimitDoesNotShow() async throws {
        let socket = try await connected()
        let padding = String(repeating: "x", count: 190)
        socket.serve(#"{"event_type":"error","error":{"message":"\#(padding)\#(Self.key)"}}"#)
        guard case .failed(let reason) = await nextEvent() else {
            Issue.record("Expected a failure")
            return
        }
        #expect(!reason.contains(Self.key.prefix(5)))
    }

    @Test func describingTheModelDoesNotShowTheKey() async throws {
        _ = try await connected()
        var dumped = ""
        dump(model, to: &dumped)
        for text in [dumped, "\(model)", String(reflecting: model)] {
            #expect(!text.contains(Self.key))
        }
    }

    // MARK: - Frames

    @Test func framesGoOutOncePerSecondAndTheNewestWaits() async throws {
        let socket = try await connected()
        try await model.send(frame: Data([1]))
        let first = try #require(socket.sent.last)
        #expect(first["event_type"] as? String == "input.video.append")
        #expect(first["mime_type"] as? String == "image/jpeg")
        #expect(first["data"] as? String == Data([1]).base64EncodedString())

        try await model.send(frame: Data([2]))
        try await model.send(frame: Data([3]))
        await until { clock.sleeperCount == 1 }
        clock.advance(by: .milliseconds(999))
        try await model.send(frame: Data([4]))
        #expect(socket.frames.count == 1)

        clock.advance(by: .milliseconds(1))
        await until { socket.frames.count == 2 && clock.sleeperCount == 1 }
        #expect(socket.frames.last == Data([4]).base64EncodedString())

        // The one that waited starts a new second too.
        try await model.send(frame: Data([5]))
        #expect(socket.frames.count == 2)
        clock.advance(by: .seconds(1))
        await until { socket.frames.count == 3 }
    }

    @Test func aFrameAfterAQuietSecondGoesOutAtOnce() async throws {
        let socket = try await connected()
        try await model.send(frame: Data([1]))
        await until { clock.sleeperCount == 1 }
        clock.advance(by: .seconds(1))
        while await model.isPacing { await Task.yield() }
        try await model.send(frame: Data([2]))
        #expect(socket.frames.count == 2)
    }

    @Test func aWaitingFrameIsDroppedWhenTheConnectionDrops() async throws {
        let first = try await connected()
        try await model.send(frame: Data([1]))
        try await model.send(frame: Data([2]))
        await until { clock.sleeperCount == 1 }
        first.hangUp(1006)
        #expect(await nextEvent() == .disconnected)

        let second = try await connected()
        await letTheSecondEnd(on: second)
        #expect(second.frames.isEmpty)
        try await model.send(frame: Data([3]))
        #expect(second.frames == [Data([3]).base64EncodedString()])
    }

    @Test func aWaitingFrameIsDroppedOnReconnection() async throws {
        let first = try await connected()
        first.serve(Self.created)
        try await model.send(frame: Data([1]))
        try await model.send(frame: Data([2]))
        await until { clock.sleeperCount == 1 }
        first.serve(Self.reconnect)
        first.hangUp(1000)
        await until { service.sockets.last?.types == ["interaction.connect"] }
        let second = try #require(service.sockets.last)
        await letTheSecondEnd(on: second)
        #expect(second.frames.isEmpty)
        try await model.send(text: "after")
        #expect(second.types == ["interaction.connect", "input"])
        #expect(first.frames.count == 1)
    }

    // MARK: - Dropping and reconnecting

    @Test func reconnectsWithTheSameIDAfterACleanClose() async throws {
        let first = try await connected()
        first.serve(Self.created)
        let open = try await receiveCall("c1", from: first)
        first.serve(Self.reconnect)
        #expect(await eventsNow(from: first).isEmpty)
        #expect(service.sockets.count == 1)
        first.hangUp(1000)
        await until { service.sockets.last?.types == ["interaction.connect"] }

        let second = try #require(service.sockets.last)
        #expect(second.sent.first?["id"] as? String == "int_1")
        #expect(service.requests.last?.value(forHTTPHeaderField: "x-goog-api-key") == Self.key)
        #expect(await eventsNow(from: second).isEmpty)
        await #expect(throws: GeminiLiveError.callNotOpen) {
            try await model.send(result: "Done", isError: false, for: open)
        }
        // If the server repeats the call, it must not run a second time.
        second.serve(Self.call("c1"))
        #expect(await eventsNow(from: second).isEmpty)
        #expect(second.types == ["interaction.connect"])
        _ = try await receiveCall("c2", from: second)
        try await model.send(text: "still here")
        #expect(second.types == ["interaction.connect", "input"])
    }

    @Test func reconnectsMoreThanOnce() async throws {
        let first = try await connected()
        first.serve(Self.created)
        first.serve(Self.reconnect)
        first.hangUp(1000)
        await until { service.sockets.last?.types == ["interaction.connect"] }
        let second = try service.socket(1)
        second.serve(#"{"event_type":"interaction.connected"}"#)
        second.serve(Self.reconnect)
        second.hangUp(1000)
        await until { service.sockets.count == 3 && service.sockets.last?.types == ["interaction.connect"] }
        #expect(service.sockets.last?.sent.first?["id"] as? String == "int_1")
    }

    @Test(arguments: [(false, 1000), (false, 1006), (true, 1001), (true, 1006), (true, 0)])
    func anyOtherCloseDisconnects(asked: Bool, code: Int) async throws {
        let socket = try await connected()
        socket.serve(Self.created)
        if asked { socket.serve(Self.reconnect) }
        socket.hangUp(code)
        #expect(await nextEvent() == .disconnected)
        #expect(service.sockets.count == 1)
        await #expect(throws: GeminiLiveError.notConnected) { try await model.send(text: "hi") }
    }

    @Test func reconnectionBeforeAnIDDisconnects() async throws {
        let socket = try await connected()
        socket.serve(Self.reconnect)
        #expect(await nextEvent() == .disconnected)
        #expect(socket.isClosed)
        #expect(service.sockets.count == 1)
    }

    /// Their results could not be sent on the new connection.
    @Test func undeliveredCallsAreDroppedOnReconnection() async throws {
        let first = try await connected()
        first.serve(Self.created)
        first.serve(Self.call("c1"))
        first.serve(#"{"event_type":"output.transcript.delta","source":"model","text":"Hi"}"#)
        first.serve(Self.call("c2"))
        first.serve(Self.reconnect)
        first.hangUp(1000)
        await until { service.sockets.last?.types == ["interaction.connect"] }
        let second = try service.socket(1)
        #expect(await eventsNow(from: second) == [.text("Hi")])
        // Nobody acted on it, so it counts as new if the service repeats it.
        let call = try await receiveCall("c1", from: second)
        try await model.send(result: "Done", isError: false, for: call)
        #expect(second.types.last == "function_result")
    }

    @Test(arguments: [nil, "interaction.completed", "interaction.cancelled"])
    func undeliveredCallsAreDroppedWhenTheConnectionEnds(type: String?) async throws {
        let socket = try await connected()
        socket.serve(Self.call("c1"))
        socket.serve(#"{"event_type":"output.transcript.delta","source":"model","text":"Hi"}"#)
        socket.serve(Self.call("c2"))
        if let type { socket.serve(#"{"event_type":"\#(type)"}"#) } else { socket.hangUp(1006) }
        await until { socket.isClosed }
        #expect(await nextEvent() == .text("Hi"))
        #expect(await nextEvent() == .disconnected)
        let next = try await connected()
        #expect(await eventsNow(from: next).isEmpty)
    }

    @Test func aFailedReconnectionDisconnects() async throws {
        let first = try await connected()
        first.serve(Self.created)
        first.serve(Self.reconnect)
        service.plan(FakeSocket(sendError: TestError(errorDescription: "no\nnetwork \(Self.key)")))
        first.hangUp(1000)
        #expect(await nextEvent() == .failed("Could not connect to the model: no network [key]"))
        #expect(await nextEvent() == .disconnected)
        await #expect(throws: GeminiLiveError.notConnected) { try await model.send(text: "hi") }
        let last = try await connected()
        #expect(last.types == ["interaction.create"])
    }

    @Test func aFailedSendDisconnectsOnce() async throws {
        let first = try await connected()
        first.failSends("lost \(Self.key)")
        await #expect(throws: GeminiLiveError.connectionLost) { try await model.send(text: "hi") }
        #expect(await nextEvent() == .disconnected)
        #expect(first.isClosed)
        let second = try await connected()
        #expect(await eventsNow(from: second).isEmpty)
        #expect(second.types == ["interaction.create"])
    }

    /// The server may stop reading just before it closes for a reconnection.
    @Test func aFailedSendDoesNotSpoilAPlannedReconnection() async throws {
        let first = try await connected()
        first.serve(Self.created)
        first.serve(Self.reconnect)
        #expect(await eventsNow(from: first).isEmpty)
        first.failSends()
        await #expect(throws: GeminiLiveError.connectionLost) { try await model.send(text: "hi") }
        first.hangUp(1000)
        await until { service.sockets.last?.types == ["interaction.connect"] }
        #expect(try await eventsNow(from: service.socket(1)).isEmpty)
    }

    @Test func aCallFromBeforeADropIsNotAnsweredEvenIfItsIDReturns() async throws {
        let first = try await connected()
        let old = try await receiveCall("c1", from: first)
        first.hangUp(1006)
        #expect(await nextEvent() == .disconnected)
        await #expect(throws: GeminiLiveError.notConnected) {
            try await model.send(result: "Done", isError: false, for: old)
        }

        let second = try await connected()
        let new = try await receiveCall("c1", from: second)
        await #expect(throws: GeminiLiveError.callNotOpen) {
            try await model.send(result: "Old", isError: false, for: old)
        }
        try await model.send(result: "New", isError: false, for: new)
        #expect(second.sent.last?["result"] as? String == "New")
        #expect(second.types == ["interaction.create", "function_result"])
    }

    @Test func aNewInteractionForgetsTheOldID() async throws {
        let first = try await connected()
        first.serve(Self.created)
        first.hangUp(1006)
        #expect(await nextEvent() == .disconnected)
        let second = try await connected()
        second.serve(Self.reconnect)
        #expect(await nextEvent() == .disconnected)
    }

    // MARK: - Closing

    @Test func closeCancelsTheInteractionOnce() async throws {
        let socket = try await connected()
        try await model.send(frame: Data([1]))
        try await model.send(frame: Data([2]))
        await until { clock.sleeperCount == 1 }
        await model.close()
        await model.close()
        #expect(socket.types == ["interaction.create", "input.video.append", "interaction.cancel"])
        #expect(socket.sent.last?.count == 1)
        #expect(socket.isClosed)
        #expect(await nextEvent() == nil)
        await until { clock.sleeperCount == 0 }
        #expect(socket.offeredTypes.count == 3)
        await #expect(throws: GeminiLiveError.closed) { try await model.connect() }
        #expect(service.sockets.count == 1)
    }

    /// The cancel hangs here, which must not hold up anything else.
    @Test func closeTakesEffectBeforeTheCancelIsOut() async throws {
        let socket = try await connected()
        let call = try await receiveCall("c1", from: socket)
        socket.holdSends()
        let model = model
        let closing = Task { await model.close() }
        await until { socket.heldCount == 1 }
        #expect(!socket.isClosed)
        #expect(await nextEvent() == nil)
        await #expect(throws: GeminiLiveError.closed) { try await model.connect() }
        await #expect(throws: GeminiLiveError.closed) { try await model.send(text: "hi") }
        await #expect(throws: GeminiLiveError.closed) { try await model.send(frame: Data([1])) }
        await #expect(throws: GeminiLiveError.closed) {
            try await model.send(result: "Done", isError: false, for: call)
        }
        #expect(socket.offeredTypes == ["interaction.create", "interaction.cancel"])
        socket.releaseSends()
        await closing.value
        #expect(socket.isClosed)
    }

    @Test func undeliveredEventsAreDroppedOnClose() async throws {
        let socket = try await connected()
        socket.serve(Self.call("c1"))
        socket.serve(Self.call("c2"))
        // Its answer shows that the calls before it have been read.
        socket.serve(Self.call("c3", arguments: "7"))
        await until { socket.types.last == "function_result" }
        await model.close()
        #expect(await nextEvent() == nil)
        #expect(await nextEvent() == nil)
    }

    @Test func closeEndsAWaitForTheNextEvent() async throws {
        _ = try await connected()
        let model = model
        let waiting = Task {
            for await event in model.events { return event as ModelEvent? }
            return nil
        }
        for _ in 0..<100 { await Task.yield() }
        await model.close()
        #expect(await waiting.value == nil)
    }

    @Test func aSecondCloseWaitsForTheFirst() async throws {
        let socket = try await connected()
        socket.holdSends()
        let model = model
        let first = Task { await model.close() }
        await until { socket.heldCount == 1 }
        let second = Task {
            await model.close()
            return socket.isClosed
        }
        // Time for it to return too early.
        for _ in 0..<100 { await Task.yield() }
        socket.releaseSends()
        #expect(await second.value)
        await first.value
        #expect(socket.types == ["interaction.create", "interaction.cancel"])
    }

    @Test func aCancelThatHangsIsGivenUpAfterASecond() async throws {
        let socket = try await connected()
        socket.holdSends()
        let model = model
        let closing = Task { await model.close() }
        await until { socket.heldCount == 1 && clock.sleeperCount == 1 }
        clock.advance(by: .milliseconds(999))
        #expect(clock.sleeperCount == 1)
        #expect(!socket.isClosed)
        clock.advance(by: .milliseconds(1))
        await closing.value
        #expect(socket.isClosed)
        #expect(await nextEvent() == nil)
        socket.releaseSends()
    }

    @Test func aCancelThatFailsStillClosesAndSaysNothing() async throws {
        let socket = try await connected()
        socket.failSends()
        await model.close()
        #expect(socket.offeredTypes.last == "interaction.cancel")
        #expect(socket.isClosed)
        #expect(await nextEvent() == nil)
    }

    /// The stop button may cancel the task that calls `close()`.
    @Test func aCancelledTaskStillEndsTheInteraction() async throws {
        let socket = try await connected()
        let model = model
        let closing = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await model.close()
        }
        await closing.value
        #expect(socket.types.last == "interaction.cancel")
        #expect(socket.isClosed)
    }

    @Test func aFrameAlreadyOnItsWayComesBeforeTheCancel() async throws {
        let socket = try await connected()
        socket.holdSends()
        let model = model
        let sending = Task { try? await model.send(frame: Data([1])) }
        await until { socket.heldCount == 1 }
        let closing = Task { await model.close() }
        await until { socket.heldCount == 2 }
        socket.releaseSends()
        await sending.value
        await closing.value
        #expect(socket.offeredTypes == ["interaction.create", "input.video.append", "interaction.cancel"])
    }

    @Test func closeWithoutAConnectionSendsNothing() async throws {
        let socket = try await connected()
        socket.hangUp(1006)
        #expect(await nextEvent() == .disconnected)
        await model.close()
        #expect(await nextEvent() == nil)
        #expect(socket.offeredTypes == ["interaction.create"])
        #expect(service.sockets.count == 1)
    }

    @Test func closeWhileConnectingCancelsAfterTheCreate() async throws {
        let socket = FakeSocket(holdsSends: true)
        service.plan(socket)
        let model = model
        let connecting = Task { try await model.connect() }
        await until { socket.heldCount == 1 }
        let closing = Task { await model.close() }
        await until { socket.heldCount == 2 }
        socket.releaseFirstSend()
        await #expect(throws: GeminiLiveError.closed) { try await connecting.value }
        // The cancel still needs it.
        #expect(!socket.isClosed)
        socket.releaseSends()
        await closing.value
        #expect(socket.types == ["interaction.create", "interaction.cancel"])
        #expect(socket.isClosed)
        #expect(await nextEvent() == nil)
    }

    @Test func closeWhileConnectingIsBoundedToo() async throws {
        let socket = FakeSocket(holdsSends: true)
        service.plan(socket)
        let model = model
        let connecting = Task { try await model.connect() }
        await until { socket.heldCount == 1 }
        let closing = Task { await model.close() }
        await until { clock.sleeperCount == 1 }
        clock.advance(by: .seconds(1))
        await closing.value
        #expect(socket.isClosed)
        socket.releaseSends()
        await #expect(throws: GeminiLiveError.closed) { try await connecting.value }
    }

    /// The old connection is still open until the server closes it.
    @Test func closeBeforeAPlannedReconnectionCancelsOnTheOldConnection() async throws {
        let socket = try await connected()
        socket.serve(Self.created)
        socket.serve(Self.reconnect)
        #expect(await eventsNow(from: socket).isEmpty)
        await model.close()
        #expect(socket.types == ["interaction.create", "interaction.cancel"])
        #expect(service.sockets.count == 1)
    }

    @Test func closeDuringAPlannedReconnectionCancelsOnTheNewConnection() async throws {
        let first = try await connected()
        let second = FakeSocket(holdsSends: true)
        service.plan(second)
        first.serve(Self.created)
        first.serve(Self.reconnect)
        first.hangUp(1000)
        await until { second.heldCount == 1 }
        let model = model
        let closing = Task { await model.close() }
        await until { second.heldCount == 2 }
        second.releaseSends()
        await closing.value
        #expect(second.offeredTypes == ["interaction.connect", "interaction.cancel"])
        #expect(first.types == ["interaction.create"])
        #expect(second.isClosed)
        #expect(await nextEvent() == nil)
        #expect(service.sockets.count == 2)
    }
}
