import CoreGraphics
import Foundation
import Security
import Synchronization
import Testing
@testable import TeccCore

// MARK: - A stand-in for the controller

private struct Request: Sendable {
    let method, path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data

    var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:] }
    var action: [String: Any] { (json["actions"] as? [[String: Any]])?.first ?? [:] }
    var target: [String: Any] { action["target"] as? [String: Any] ?? [:] }
}

private enum Reply: Sendable {
    case json(Int, String), fail(URLError.Code)

    static func ok(_ data: String) -> Reply {
        .json(200, #"{"ok":true,"request_id":"req_1","warnings":[],"data":\#(data)}"#)
    }
    static func error(_ status: Int, _ code: String, _ message: String = "No.") -> Reply {
        .json(status, #"{"ok":false,"request_id":"req_1","error":{"code":"\#(code)","message":"\#(message)","retryable":false,"details":{}}}"#)
    }
    static func result(_ status: String, category: String? = nil) -> Reply {
        let extra = category.map { #","native_error_category":"\#($0)""# } ?? ""
        return .ok(#"{"results":[{"index":0,"execution":{"status":"\#(status)"\#(extra)}}]}"#)
    }
}

/// Answers the client's requests in memory and remembers them in order.
private final class StubController: Sendable {
    typealias Handler = @Sendable (Request) async -> Reply?

    /// By port, which is how a request finds its stub while tests run side by side.
    fileprivate static let all = Mutex<[Int: StubController]>([:])
    private static let nextPort = Mutex(20_000)
    private let requests = Mutex<[Request]>([])
    private let handler: Handler
    let url: URL

    /// Requests for which `handler` returns nil get the ordinary answer.
    init(_ handler: @escaping Handler = { _ in nil }) {
        self.handler = handler
        let port = Self.nextPort.withLock { port in
            port += 1
            return port
        }
        url = URL(string: "https://127.0.0.1:\(port)")!
        Self.all.withLock { $0[port] = self }
    }

    var paths: [String] { requests.withLock { $0.map(\.path) } }
    func sent(_ path: String) -> [Request] { requests.withLock { $0.filter { $0.path == path } } }
    var actions: [Request] { sent("/actions") }

    func client(cancelLimit: Duration = .seconds(5)) -> NOCAClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return NOCAClient(
            baseURL: url, token: "test-token", trustedCertificate: Data(),
            session: URLSession(configuration: configuration), cancelLimit: cancelLimit
        )
    }

    fileprivate func answer(_ request: Request) async -> Reply {
        let looks = requests.withLock { requests in
            requests.append(request)
            return requests.count { $0.path == request.path }
        }
        if let reply = await handler(request) { return reply }
        switch request.path {
        case "/accessibility/snapshot": return .ok(snapshot(id: "state_look\(looks)"))
        case "/accessibility/roots": return .ok(roots)
        case "/screenshot/": return .ok(#"{"state":{"header":{"state_id":"state_shot\#(looks)"}}}"#)
        case "/actions": return .result("dispatched")
        case "/actions/cancel": return .ok(#"{"cancelled":0}"#)
        default: return .error(404, "invalid_request")
        }
    }
}

private final class StubProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let recorded = Request(
            method: request.httpMethod ?? "", path: url.path(percentEncoded: false),
            query: Dictionary(items.map { ($0.name, $0.value ?? "") }) { $1 },
            headers: request.allHTTPHeaderFields ?? [:], body: Self.body(of: request)
        )
        let stub = StubController.all.withLock { $0[url.port!]! }
        nonisolated(unsafe) let loader = self
        Task {
            switch await stub.answer(recorded) {
            case .json(let status, let text):
                let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
                loader.client?.urlProtocol(loader, didReceive: response, cacheStoragePolicy: .notAllowed)
                loader.client?.urlProtocol(loader, didLoad: Data(text.utf8))
                loader.client?.urlProtocolDidFinishLoading(loader)
            case .fail(let code):
                loader.client?.urlProtocol(loader, didFailWithError: URLError(code))
            }
        }
    }

    private static func body(of request: URLRequest) -> Data {
        guard let stream = request.httpBodyStream else { return request.httpBody ?? Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
            data.append(contentsOf: buffer[..<count])
        }
        return data
    }
}

/// Lets a test hold a request open and know when it has arrived.
private final class Gate: Sendable {
    private struct State {
        var isOpen = false, hasArrived = false
        var waiting: [CheckedContinuation<Void, Never>] = []
        var watching: [CheckedContinuation<Void, Never>] = []
    }
    private let state = Mutex(State())

    /// Called by the stub: reports the arrival and waits to be opened.
    func pass() async {
        await withCheckedContinuation { continuation in
            let (watching, isOpen) = state.withLock { state in
                state.hasArrived = true
                if !state.isOpen { state.waiting.append(continuation) }
                defer { state.watching = [] }
                return (state.watching, state.isOpen)
            }
            for watcher in watching { watcher.resume() }
            if isOpen { continuation.resume() }
        }
    }

    func arrival() async {
        await withCheckedContinuation { continuation in
            let arrived = state.withLock { state in
                if !state.hasArrived { state.watching.append(continuation) }
                return state.hasArrived
            }
            if arrived { continuation.resume() }
        }
    }

    func open() {
        let waiting = state.withLock { state in
            state.isOpen = true
            defer { state.waiting = [] }
            return state.waiting
        }
        for waiter in waiting { waiter.resume() }
    }
}

private func snapshot(id: String, root: String = "root_ax_window") -> String {
    """
    {"retained":true,"state":{
      "header":{"state_id":"\(id)","lane":"semantic","root_id":"\(root)","root_generation":1},
      "outline":[
        {"ref":"@e1","depth":1,"role":"button","name":{"status":"present","value":"Save"},
         "actions":["press"],"bounds":{"x":10,"y":20.5,"width":80,"height":24},"enabled":false,"focused":true,"protected":false},
        {"ref":"@e2","depth":1,"role":"text_field","name":{"status":"redacted","value":"hidden"},
         "actions":["set_text","press"],"protected":true}
      ]}}
    """
}

/// The front window as accessibility and the screen see it, a second window of
/// the same app, and another app's window in the same place.
private let roots = """
    {"truncated":false,"roots":[
      {"root_id":"root_other_app","kind":"window","pid":7,"title":"Letter","app_name":"Other",
       "bounds":{"x":0,"y":30,"width":800,"height":600},"capabilities":["visual_observe","visual_action"]},
      {"root_id":"root_second_window","kind":"window","pid":42,"title":"Notes",
       "bounds":{"x":50,"y":60,"width":800,"height":600},"capabilities":["visual_observe","visual_action"]},
      {"root_id":"root_screen_window","kind":"window","pid":42,"title":"Letter",
       "bounds":{"x":0,"y":30,"width":800,"height":600},"capabilities":["visual_observe","visual_action"]},
      {"root_id":"root_ax_app","kind":"application","pid":42,"app_name":"Pages","capabilities":["semantic_observe"]},
      {"root_id":"root_ax_window","kind":"window","pid":42,"title":"Letter","app_name":"Pages","bundle_id":"com.apple.Pages",
       "bounds":{"x":0.4,"y":30,"width":800,"height":600},"capabilities":["semantic_observe","semantic_action"]}
    ]}
    """

private let everyAction: [MacAction] = [
    .press(ref: "@e1"), .setText(ref: "@e2", text: "hi"), .click(CGPoint(x: 5, y: 40)),
    .type("hi"), .key(["tab"]), .scroll(at: CGPoint(x: 5, y: 40), direction: .down, amount: 3),
]

/// Names from the model, and what the controller should be sent.
private let judgedKeys: [([String], [String])] = [
    ([" CMD+Return "], ["cmd", "return"]),
    (["s", "Command", "shift"], ["cmd", "shift", "s"]),
    (["cmd", "command", "a"], ["cmd", "a"]),
    (["RightControl", "c"], ["ctrl", "c"]),
    (["cmd", "Delete"], ["cmd", "backspace"]),
    (["cmd", "backspace"], ["cmd", "backspace"]),
    (["cmd", "forward_delete"], ["cmd", "delete"]),
]

private func isRefused(_ outcome: ActionOutcome) -> Bool {
    if case .refused = outcome { true } else { false }
}

// MARK: - Looking

@Suite struct NOCALookTests {
    @Test func asksForTheFrontWindowAndMapsItsControls() async throws {
        let stub = StubController()
        let state = try await stub.client().look()

        let request = try #require(stub.sent("/accessibility/snapshot").first)
        #expect(request.method == "POST")
        #expect((request.json["scope"] as? [String: String]) == ["type": "active_window"])
        #expect(request.json["retain"] as? Bool == true)
        #expect(request.json["view"] as? String == "actionable")
        #expect(request.headers["Authorization"] == "Bearer test-token")
        #expect(request.headers["Content-Type"] == "application/json")

        #expect(state.stateID == "state_look1")
        #expect(state.appName == "Pages")
        #expect(state.bundleID == "com.apple.Pages")
        #expect(state.windowTitle == "Letter")
        #expect(state.controls == [
            Control(
                ref: "@e1", role: "button", name: "Save", actions: ["press"],
                bounds: CGRect(x: 10, y: 20.5, width: 80, height: 24), protected: false, enabled: false, focused: true
            ),
            // The name is not "present", and enabled and focused are missing.
            Control(
                ref: "@e2", role: "text_field", name: "", actions: ["press", "set_text"],
                bounds: nil, protected: true, enabled: true, focused: false
            ),
        ])
        #expect(stub.actions.isEmpty)
    }

    @Test func failsWhenTheControllerRefuses() async {
        let stub = StubController { _ in .error(404, "root_not_found", "The requested root was not found.") }
        let error = await #expect(throws: (any Error).self) { try await stub.client().look() }
        #expect(error?.localizedDescription == "The requested root was not found.")
    }

    @Test func failsWhenTheWindowHasGone() async {
        let stub = StubController { request in
            request.path == "/accessibility/roots" ? .ok(#"{"roots":[],"truncated":false}"#) : nil
        }
        await #expect(throws: (any Error).self) { try await stub.client().look() }
    }
}

// MARK: - Acting

@Suite struct NOCAActionTests {
    @Test func pressSendsTheControlAndAFreshKey() async throws {
        let stub = StubController()
        let client = stub.client()
        let state = try await client.look()
        #expect(await client.perform(.press(ref: "@e1"), in: state) == .done)
        #expect(await client.perform(.press(ref: "@e1"), in: state) == .done)

        #expect(stub.actions.count == 2)
        #expect(stub.sent("/screenshot/").isEmpty)
        for request in stub.actions {
            #expect(request.json["state_id"] as? String == "state_look1")
            #expect(request.action as NSDictionary == ["action": "press", "target": ["ref": "@e1"]] as NSDictionary)
            #expect(UUID(uuidString: request.json["idempotency_key"] as? String ?? "") != nil)
        }
        #expect(Set(stub.actions.map { $0.json["idempotency_key"] as? String }).count == 2)
    }

    @Test func setTextSendsTheControlAndText() async throws {
        let stub = StubController()
        let client = stub.client()
        _ = await client.perform(.setText(ref: "@e2", text: "Hi, Zoë"), in: try await client.look())
        let expected: NSDictionary = ["action": "set_text", "target": ["ref": "@e2"], "text": "Hi, Zoë"]
        #expect(stub.actions.map { $0.action as NSDictionary } == [expected])
    }

    @Test func clickUsesAScreenshotOfTheSameWindow() async throws {
        let stub = StubController()
        let client = stub.client()
        let state = try await client.look()
        #expect(await client.perform(.click(CGPoint(x: 5, y: 40.5)), in: state) == .done)

        #expect(stub.paths.suffix(2) == ["/screenshot/", "/actions"])
        #expect(stub.sent("/screenshot/").first?.query["root_id"] == "root_screen_window")
        let request = try #require(stub.actions.first)
        #expect(request.json["state_id"] as? String == "state_shot1")
        #expect(request.action as NSDictionary == [
            "action": "click", "target": ["point": ["space": "desktop_px", "x": 5, "y": 40.5]],
        ] as NSDictionary)
    }

    @Test(arguments: [
        (MacAction.type("hello"), #"{"action":"type_text","target":{"focused":true},"text":"hello"}"#),
        (.key(["tab"]), #"{"action":"key_press","target":{"focused":true},"key":"tab"}"#),
        (.key(["cmd", "s"]), #"{"action":"hotkey","target":{"focused":true},"keys":["cmd","s"]}"#),
        (.scroll(at: CGPoint(x: 1, y: 2), direction: .left, amount: 3),
         #"{"action":"scroll","target":{"point":{"space":"desktop_px","x":1,"y":2}},"direction":"left","amount":3}"#),
    ])
    func otherInputAlsoUsesAScreenshot(action: MacAction, expected: String) async throws {
        let stub = StubController()
        let client = stub.client()
        #expect(await client.perform(action, in: try await client.look()) == .done)
        let sent = try #require(stub.actions.first)
        #expect(sent.json["state_id"] as? String == "state_shot1")
        #expect(sent.action as NSDictionary == (try JSONSerialization.jsonObject(with: Data(expected.utf8)) as? NSDictionary))
    }

    /// The names are the ones RiskPolicy judged. On a Mac, "delete" is the key
    /// that the controller calls backspace; its "delete" deletes forwards.
    @Test(arguments: judgedKeys)
    func keysAreSentAsTheyWereJudged(names: [String], expected: [String]) async throws {
        let stub = StubController()
        let client = stub.client()
        _ = await client.perform(.key(names), in: try await client.look())
        #expect(stub.actions.first?.action["keys"] as? [String] == expected)
    }

    @Test(arguments: [
        ("dispatched", ActionOutcome.done), ("unknown", .unknown), ("failed", .unknown), ("surprise", .unknown),
    ])
    func mapsTheReportedStatus(status: String, expected: ActionOutcome) async throws {
        let stub = StubController { $0.path == "/actions" ? .result(status) : nil }
        let client = stub.client()
        #expect(await client.perform(.press(ref: "@e1"), in: try await client.look()) == expected)
        #expect(stub.actions.count == 1)
    }

    @Test(arguments: ["refused", "not_dispatched", "not_run"])
    func mapsRefusals(status: String) async throws {
        let stub = StubController { $0.path == "/actions" ? .result(status) : nil }
        let client = stub.client()
        #expect(isRefused(await client.perform(.press(ref: "@e1"), in: try await client.look())))
        #expect(stub.actions.count == 1)
    }

    /// An action cut off part-way can be "dispatched" with an error category.
    @Test(arguments: ["dispatched", "unknown"])
    func anInterruptedActionIsUnknown(status: String) async throws {
        let stub = StubController {
            $0.path == "/actions" ? .result(status, category: "PhysicalInputCancelled") : nil
        }
        let client = stub.client()
        #expect(await client.perform(.type("hello"), in: try await client.look()) == .unknown)
        #expect(stub.actions.count == 1)
    }

    @Test(arguments: [
        ("visual_target_occluded", true), ("state_stale", true), ("resource_busy", true),
        ("internal_error", false), ("deadline_exceeded", false), ("worker_timeout", false), ("brand_new_code", false),
    ])
    func onlyCertainErrorsAreRefusals(code: String, refused: Bool) async throws {
        let stub = StubController { $0.path == "/actions" ? .error(409, code, "Reason.") : nil }
        let client = stub.client()
        let outcome = await client.perform(.press(ref: "@e1"), in: try await client.look())
        #expect(outcome == (refused ? .refused("Reason.") : .unknown))
        #expect(stub.actions.count == 1)
    }

    @Test(arguments: everyAction)
    func aTimeoutIsUnknownAndNeverRetried(action: MacAction) async throws {
        let stub = StubController { $0.path == "/actions" ? .fail(.timedOut) : nil }
        let client = stub.client()
        #expect(await client.perform(action, in: try await client.look()) == .unknown)
        #expect(stub.actions.count == 1)
    }

    @Test func anUnreadableAnswerIsUnknown() async throws {
        let stub = StubController { $0.path == "/actions" ? .json(200, "<html>") : nil }
        let client = stub.client()
        #expect(await client.perform(.press(ref: "@e1"), in: try await client.look()) == .unknown)
    }

    @Test func longTextGoesInPiecesOfFortyCharacters() async throws {
        let stub = StubController()
        let client = stub.client()
        let text = String(repeating: "abcdefghi🙂", count: 9)
        #expect(await client.perform(.type(text), in: try await client.look()) == .done)
        let pieces = stub.actions.compactMap { $0.action["text"] as? String }
        #expect(pieces.map(\.count) == [40, 40, 10])
        #expect(pieces.joined() == text)
        // Typing changes the window, so each piece needs its own screenshot.
        #expect(stub.actions.map { $0.json["state_id"] as? String } == ["state_shot1", "state_shot2", "state_shot3"])
    }

    @Test func typingStopsAtTheFirstPieceThatIsNotDone() async throws {
        let stub = StubController { request in
            guard request.path == "/actions" else { return nil }
            return (request.action["text"] as? String)?.first == "b" ? .result("unknown") : .result("dispatched")
        }
        let client = stub.client()
        let text = ["a", "b", "c"].map { String(repeating: $0, count: 40) }.joined()
        #expect(await client.perform(.type(text), in: try await client.look()) == .unknown)
        #expect(stub.actions.count == 2)
    }

    @Test func nothingIsSentWhenTheScreenshotFails() async throws {
        let stub = StubController { $0.path == "/screenshot/" ? .error(503, "capture_unavailable", "No picture.") : nil }
        let client = stub.client()
        #expect(await client.perform(.click(.zero), in: try await client.look()) == .refused("No picture."))
        #expect(stub.actions.isEmpty)
    }

    @Test(arguments: [
        MacAction.click(CGPoint(x: Double.nan, y: 0)), .type(""), .key([]),
        .scroll(at: CGPoint(x: 0, y: Double.infinity), direction: .up, amount: 1),
    ])
    func impossibleActionsAreRefused(action: MacAction) async throws {
        let stub = StubController()
        let client = stub.client()
        #expect(isRefused(await client.perform(action, in: try await client.look())))
        #expect(stub.actions.isEmpty)
    }

    @Test func aStateFromElsewhereIsRefused() async {
        let stub = StubController()
        let state = ScreenState(stateID: "state_x", bundleID: "", appName: "", windowTitle: "", controls: [])
        #expect(isRefused(await stub.client().perform(.press(ref: "@e1"), in: state)))
        #expect(stub.paths.isEmpty)
    }

    /// Two identical windows in one place: there is no telling which was seen.
    @Test func anAmbiguousWindowIsNotClicked() async throws {
        let stub = StubController { request in
            guard request.path == "/accessibility/roots" else { return nil }
            return .ok(roots.replacing("Notes", with: "Letter").replacing(#""x":50,"y":60"#, with: #""x":0,"y":30"#))
        }
        let client = stub.client()
        #expect(isRefused(await client.perform(.click(CGPoint(x: 5, y: 40)), in: try await client.look())))
        #expect(stub.sent("/screenshot/").isEmpty)
        #expect(stub.actions.isEmpty)
    }
}

// MARK: - Stopping

@Suite struct NOCACancelTests {
    @Test(arguments: everyAction)
    func anEarlierStateCannotBeUsedAfterwards(action: MacAction) async throws {
        let stub = StubController()
        let client = stub.client()
        let state = try await client.look()
        await client.cancelAll()
        let before = stub.paths.count
        #expect(isRefused(await client.perform(action, in: state)))
        #expect(stub.paths.count == before)

        #expect(await client.perform(action, in: try await client.look()) == .done)
        #expect(stub.actions.count == 1)
    }

    @Test func sendsOneCancelWhenNothingIsRunning() async {
        let stub = StubController()
        await stub.client().cancelAll()
        #expect(stub.paths == ["/actions/cancel"])
        let request = stub.sent("/actions/cancel").first
        #expect(request?.method == "POST")
        #expect(request?.headers["Content-Type"] == "application/json")
    }

    /// The first cancel arrives before the controller knows the action.
    @Test func repeatsUntilTheRunningActionEnds() async throws {
        let running = Gate(), cancels = Mutex(0)
        let stub = StubController { request in
            switch request.path {
            case "/actions":
                await running.pass()
                return .result("unknown", category: "PhysicalInputCancelled")
            case "/actions/cancel":
                let count = cancels.withLock { $0 += 1; return $0 }
                if count == 3 { running.open() }
                return .ok(#"{"cancelled":\#(count == 3 ? 1 : 0)}"#)
            default: return nil
            }
        }
        let client = stub.client()
        let state = try await client.look()
        async let outcome = client.perform(.press(ref: "@e1"), in: state)
        await running.arrival()
        await client.cancelAll()
        #expect(stub.sent("/actions/cancel").count >= 3)
        #expect(await outcome == .unknown)
        #expect(stub.actions.count == 1)
    }

    @Test func givesUpAfterItsLimit() async throws {
        let running = Gate()
        let stub = StubController { request in
            guard request.path == "/actions" else { return nil }
            await running.pass()
            return .result("dispatched")
        }
        let client = stub.client(cancelLimit: .milliseconds(100))
        let state = try await client.look()
        async let outcome = client.perform(.press(ref: "@e1"), in: state)
        await running.arrival()
        await client.cancelAll()
        #expect(stub.sent("/actions/cancel").count >= 2)
        running.open()
        #expect(await outcome == .done)
    }

    @Test func stopsAClickBetweenScreenshotAndAction() async throws {
        let shot = Gate()
        let stub = StubController { request in
            if request.path == "/screenshot/" { await shot.pass() }
            return nil
        }
        let client = stub.client()
        let state = try await client.look()
        async let outcome = client.perform(.click(CGPoint(x: 5, y: 40)), in: state)
        await shot.arrival()
        await client.cancelAll()
        shot.open()
        #expect(isRefused(await outcome))
        #expect(stub.actions.isEmpty)
    }

    @Test func stopsTypingBetweenPieces() async throws {
        let shot = Gate(), shots = Mutex(0)
        let stub = StubController { request in
            if request.path == "/screenshot/", shots.withLock({ $0 += 1; return $0 }) == 2 { await shot.pass() }
            return nil
        }
        let client = stub.client()
        let state = try await client.look()
        async let outcome = client.perform(.type(String(repeating: "a", count: 100)), in: state)
        await shot.arrival()
        await client.cancelAll()
        shot.open()
        #expect(isRefused(await outcome))
        #expect(stub.actions.count == 1)
    }

    @Test func aLookAlreadyUnderWayCountsAsBefore() async throws {
        let looking = Gate()
        let stub = StubController { request in
            if request.path == "/accessibility/snapshot" { await looking.pass() }
            return nil
        }
        let client = stub.client()
        async let late = client.look()
        await looking.arrival()
        await client.cancelAll()
        looking.open()
        #expect(isRefused(await client.perform(.press(ref: "@e1"), in: try await late)))
        #expect(stub.actions.isEmpty)
    }

    @Test func nothingIsSentWhileCancelling() async throws {
        let cancelling = Gate()
        let stub = StubController { request in
            if request.path == "/actions/cancel" { await cancelling.pass() }
            return nil
        }
        let client = stub.client()
        async let cancel: Void = client.cancelAll()
        await cancelling.arrival()
        let during = try await client.look()
        #expect(isRefused(await client.perform(.press(ref: "@e1"), in: during)))
        cancelling.open()
        await cancel
        // This look started before cancelAll() returned, so it stays unusable.
        #expect(isRefused(await client.perform(.press(ref: "@e1"), in: during)))
        #expect(stub.actions.isEmpty)
    }

    /// Cancelling the Swift task does not stop the controller, so the action
    /// still counts as running and cancelAll() still has to end it.
    @Test func aCancelledTaskStillCountsAsRunning() async throws {
        let running = Gate(), cancels = Mutex(0)
        let stub = StubController { request in
            switch request.path {
            case "/actions":
                await running.pass()
                return .result("unknown", category: "PhysicalInputCancelled")
            case "/actions/cancel":
                if cancels.withLock({ $0 += 1; return $0 }) == 3 { running.open() }
                return nil
            default: return nil
            }
        }
        let client = stub.client()
        let state = try await client.look()
        let task = Task { await client.perform(.press(ref: "@e1"), in: state) }
        await running.arrival()
        task.cancel()
        await client.cancelAll()
        #expect(cancels.withLock { $0 } >= 3)
        #expect(await task.value == .unknown)
        #expect(stub.actions.count == 1)
    }
}

// MARK: - Trust

@Suite struct NOCATrustTests {
    private func trust(_ der: Data) throws -> SecTrust {
        let certificate = try #require(SecCertificateCreateWithData(nil, der as CFData))
        var trust: SecTrust?
        SecTrustCreateWithCertificates(certificate, SecPolicyCreateSSL(true, "127.0.0.1" as CFString), &trust)
        return try #require(trust)
    }

    private func makeCertificate() throws -> Data {
        let directory = FileManager.default.temporaryDirectory.appending(path: "tecc-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        return try LocalCertificate.create(in: directory).der
    }

    @Test func acceptsOnlyTheGivenCertificate() throws {
        let ours = try makeCertificate(), other = try makeCertificate()
        #expect(NOCAClient.accepts(try trust(ours), pinned: ours))
        #expect(!NOCAClient.accepts(try trust(other), pinned: ours))
        #expect(!NOCAClient.accepts(try trust(ours), pinned: Data()))
    }

    @Test func theKeyAndCertificateAreForThisUserOnly() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "tecc-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let made = try LocalCertificate.create(in: directory)
        for file in [made.certificateFile, made.keyFile] {
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
            #expect(mode == 0o600)
        }
    }

    @Test func theSessionKeepsNothingAndUsesNoProxy() {
        let configuration = NOCAClient.makeSession().configuration
        #expect(configuration.urlCache == nil)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(configuration.connectionProxyDictionary?.isEmpty == true)
    }

    @Test func redirectsAreNotFollowed() async throws {
        let url = URL(string: "https://127.0.0.1")!
        let response = try #require(HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil, headerFields: nil))
        let next = await NOCAClient.Guard(pinned: Data()).urlSession(
            .shared, task: URLSession.shared.dataTask(with: url), willPerformHTTPRedirection: response, newRequest: URLRequest(url: url)
        )
        #expect(next == nil)
    }
}
