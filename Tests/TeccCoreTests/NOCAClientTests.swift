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
    var root: String? { (json["scope"] as? [String: String])?["root_id"] }
    /// Whether the controller keeps what it read, which takes one of 8 places.
    var isKept: Bool { json["retain"] as? Bool ?? true }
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

    func client(
        cancelLimit: Duration = .seconds(5), lookLimit: Duration = .seconds(15),
        isKeyboardProtected: @escaping @Sendable () async -> Bool = { false }
    ) -> NOCAClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        return NOCAClient(
            baseURL: url, token: "test-token", trustedCertificate: Data(),
            session: URLSession(configuration: configuration), cancelLimit: cancelLimit, lookLimit: lookLimit,
            isKeyboardProtected: isKeyboardProtected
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

/// A look at one window, as the controller words it.
private func snapshot(
    id: String, outline: [String] = [saveButton, passwordField], retained: Int? = nil, cutOff: Int = 0,
    truncation: String = #"{"truncated":false,"frontier_refs":[]}"#
) -> String {
    """
    {"retained":true,"state":{
      "header":{"state_id":"\(id)","lane":"semantic","root_id":"root_ax_window","root_generation":1},
      "outline":[\(outline.joined(separator: ","))],
      "counts":{"retained_nodes":\(retained ?? outline.count),"returned_nodes":\(outline.count),
                "filtered_nodes":0,"truncated_nodes":\(cutOff)},
      "truncation":\(truncation)}}
    """
}

/// A read that the controller does not keep: only the controls with the roles
/// asked for and what they are in, with numbers in place of refs.
private func export(
    _ request: Request, of outline: [String], states: [String] = [], cutOff: Int = 0, reason: String? = nil
) -> String {
    let limit = request.json["max_nodes"] as? Int ?? 1000
    let all = outline.map { try! JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
    let nodes = all.prefix(limit)
    let roles = request.json["roles"] as? [String] ?? []
    let numbers = Dictionary(uniqueKeysWithValues: nodes.enumerated().map { ($1["ref"] as! String, $0) })
    let parents = nodes.map { ($0["parent_ref"] as? String).flatMap { numbers[$0] } }
    let matches = nodes.indices.filter { roles.isEmpty || roles.contains(nodes[$0]["role"] as! String) }
    var shown = Set(matches)
    for match in matches {
        var next = parents[match]
        while let index = next { shown.insert(index); next = parents[index] }
    }
    let exported = shown.sorted().map { index -> [String: Any] in
        var node: [String: Any] = [
            "node_index": index, "role": nodes[index]["role"]!, "states": index == 0 ? states : [], "protected": false,
        ]
        node["parent_index"] = parents[index]
        return node
    }
    var truncation: [String: Any] = ["truncated": reason != nil || limit < all.count, "frontier_refs": [String]()]
    truncation["reason"] = reason ?? (limit < all.count ? "node_limit" : nil)
    let answer: [String: Any] = ["retained": false, "export": [
        "observation_id": "state_not_kept", "lane": "semantic", "outline": exported, "truncation": truncation,
        "counts": [
            "retained_nodes": nodes.count, "returned_nodes": exported.count,
            "filtered_nodes": nodes.count - matches.count, "truncated_nodes": limit < all.count ? 1 : cutOff,
        ],
    ] as [String: Any]]
    return String(decoding: try! JSONSerialization.data(withJSONObject: answer), as: UTF8.self)
}

private let saveButton = """
    {"ref":"@e1","depth":1,"role":"button","name":{"status":"present","value":"Save"},"actions":["press"],
     "bounds":{"x":10,"y":20.5,"width":80,"height":24},"enabled":false,"focused":true,"protected":false}
    """
private let passwordField = """
    {"ref":"@e2","depth":1,"role":"text_field","name":{"status":"redacted","value":"hidden"},
     "actions":["set_text","press"],"protected":true}
    """

private func node(_ ref: String, in parent: String? = nil, role: String = "button", bounds: String? = nil) -> String {
    let parent = parent.map { #""parent_ref":"\#($0)","# } ?? ""
    let bounds = bounds.map { #""bounds":\#($0),"# } ?? ""
    return #"{"ref":"\#(ref)",\#(parent)\#(bounds)"depth":0,"role":"\#(role)","name":{"status":"present","value":"\#(ref)"},"actions":["press"],"protected":false}"#
}

/// The front window as accessibility and the screen see it, a second window of
/// the same app, and another app's window in the same place.
private let roots = rootList(windows: #"""
    {"root_id":"root_ax_window","kind":"window","pid":42,"title":"Letter","app_name":"Pages","bundle_id":"com.apple.Pages",
     "active":true,"focused":true,
     "bounds":{"x":0.4,"y":30,"width":800,"height":600},"capabilities":["semantic_observe","semantic_action"]}
    """#)

private func rootList(windows: String, truncated: Bool = false) -> String {
    """
    {"truncated":\(truncated),"roots":[
      {"root_id":"root_other_app","kind":"window","pid":7,"title":"Letter","app_name":"Other","active":false,"focused":false,
       "bounds":{"x":0,"y":30,"width":800,"height":600},"capabilities":["visual_observe","visual_action"]},
      {"root_id":"root_second_window","kind":"window","pid":42,"title":"Notes","active":false,"focused":false,
       "bounds":{"x":50,"y":60,"width":800,"height":600},"capabilities":["visual_observe","visual_action"]},
      {"root_id":"root_screen_window","kind":"window","pid":42,"title":"Letter","active":false,"focused":false,
       "bounds":{"x":0,"y":30,"width":800,"height":600},"capabilities":["visual_observe","visual_action"]},
      {"root_id":"root_screen_dialog","kind":"window","pid":42,"active":false,"focused":false,
       "bounds":\(dialogBounds),"capabilities":["visual_observe","visual_action"]},
      {"root_id":"root_ax_desktop","kind":"desktop","active":true,"focused":false,"capabilities":["semantic_observe"]},
      {"root_id":"root_ax_other","kind":"application","pid":7,"app_name":"Other","active":false,"focused":false,
       "capabilities":["semantic_observe"]},
      {"root_id":"root_ax_app","kind":"application","pid":42,"app_name":"Pages","active":true,"focused":true,
       "capabilities":["semantic_observe"]},
      \(windows)
    ]}
    """
}

private let dialogBounds = #"{"x":200,"y":80,"width":400,"height":200}"#

/// Two windows of the front app, neither focused. The controller answers like
/// this while a sheet has the keyboard, since macOS lists it under its window.
private let unfocusedWindows = rootList(windows: #"""
    {"root_id":"root_ax_window","kind":"window","pid":42,"title":"Letter","app_name":"Pages","bundle_id":"com.apple.Pages",
     "active":false,"focused":false,
     "bounds":{"x":0,"y":30,"width":800,"height":600},"capabilities":["semantic_observe","semantic_action"]},
    {"root_id":"root_ax_notes","kind":"window","pid":42,"title":"Notes","app_name":"Pages","bundle_id":"com.apple.Pages",
     "active":false,"focused":false,
     "bounds":{"x":50,"y":60,"width":800,"height":600},"capabilities":["semantic_observe","semantic_action"]}
    """#)

private func windowList(_ count: Int) -> String {
    rootList(windows: (0..<count).map { """
        {"root_id":"root_\($0)","kind":"window","pid":42,"title":"Letter \($0)","app_name":"Pages","bundle_id":"com.apple.Pages",
         "active":false,"focused":false,
         "bounds":{"x":\($0),"y":30,"width":800,"height":600},"capabilities":["semantic_observe","semantic_action"]}
        """ }.joined(separator: ","))
}

private let plainWindow = [node("@e1", role: "window"), node("@e2", in: "@e1")]

private func windowWithDialog(_ role: String) -> [String] {
    [node("@e1", role: "window"), node("@e2", in: "@e1"), node("@e3", in: "@e1", role: role, bounds: dialogBounds),
     node("@e4", in: "@e3", role: "group"), node("@e5", in: "@e1"), node("@e6", in: "@e4")]
}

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
    (["cmd", "keypad_enter"], ["cmd", "return"]),
    (["ctrl", "m"], ["ctrl", "m"]),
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
        #expect((request.json["scope"] as? [String: String]) == ["type": "root", "root_id": "root_ax_window"])
        #expect(stub.sent("/accessibility/roots").first?.query["include_transient"] == "true")
        // The most the controller allows.
        #expect(request.json["max_nodes"] as? Int == 5000)
        #expect(request.json["max_depth"] as? Int == 100)
        #expect(request.json["name_limit"] as? Int == 4096)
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
        #expect(state.isComplete)
        #expect(stub.actions.isEmpty)
    }

    /// The system's title comes first. Address fields and buttons with only an
    /// icon often have none, and say what they are in their description.
    @Test(arguments: [
        ("Save", "Saves the file", "Save"), ("", "Send", "Send"), (" \u{E001}", "Send", "Send"), ("Save", "", "Save"),
        (nil, "smart search field", "smart search field"), (nil, nil, ""), ("\u{E001}", nil, "\u{E001}"),
    ] as [(String?, String?, String)])
    func aControlWithoutATitleIsNamedByItsDescription(title: String?, description: String?, name: String) async throws {
        func text(_ value: String?) -> [String: Any] { value.map { ["status": "present", "value": $0] } ?? ["status": "not_supported"] }
        let button: [String: Any] = [
            "ref": "@e1", "depth": 0, "role": "button", "name": text(title), "description": text(description),
            "actions": ["press"], "protected": false,
        ]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: button), as: UTF8.self)
        let stub = StubController { request in
            request.path == "/accessibility/snapshot" ? .ok(snapshot(id: "state_1", outline: [json])) : nil
        }
        #expect(try await stub.client().look().controls.map(\.name) == [name])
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

    @Test(arguments: [
        (#"{"truncated":true,"reason":"node_limit","frontier_refs":["@e1"]}"#, 0),
        (#"{"truncated":true,"reason":"deadline","frontier_refs":[]}"#, 0),
        (#"{"truncated":false,"frontier_refs":[]}"#, 3),
    ])
    func saysWhenSomethingWasLeftOut(truncation: String, cutOff: Int) async throws {
        let stub = StubController { request in
            request.path == "/accessibility/snapshot"
                ? .ok(snapshot(id: "state_1", cutOff: cutOff, truncation: truncation)) : nil
        }
        #expect(try await stub.client().look().isComplete == false)
    }

    /// The controller first shows at most 200 controls and does not call that
    /// truncated. The others are read page by page.
    @Test func readsTheControlsBeyondTheFirstPage() async throws {
        let stub = pagedController(retained: 4)
        let state = try await stub.client().look()
        #expect(state.controls.map(\.ref) == ["@e1", "@e2", "@e3", "@e4"])
        #expect(state.isComplete)

        let pages = stub.sent("/accessibility/expand")
        #expect(pages.map { $0.json["cursor"] as? String } == [nil, "more"])
        for page in pages {
            #expect(page.json["state_id"] as? String == "state_1")
            #expect(page.json["ref"] as? String == "@e1")
            #expect(page.json["depth"] as? Int == 100)
            #expect(page.json["max_nodes"] as? Int == 200)
        }
    }

    @Test func isIncompleteWhenThePagesFallShort() async throws {
        let state = try await pagedController(retained: 9).client().look()
        #expect(state.controls.count == 4)
        #expect(!state.isComplete)
    }

    private func pagedController(retained: Int) -> StubController {
        StubController { request in
            switch request.path {
            case "/accessibility/snapshot":
                .ok(snapshot(id: "state_1", outline: [node("@e1"), node("@e4", in: "@e1")], retained: retained))
            case "/accessibility/expand":
                request.json["cursor"] == nil
                    ? .ok(#"{"nodes":[\#(node("@e2", in: "@e1")),\#(node("@e3", in: "@e2"))],"page":{"next_cursor":"more","complete":false}}"#)
                    : .ok(#"{"nodes":[\#(node("@e4", in: "@e1"))],"page":{"complete":true}}"#)
            default: nil
            }
        }
    }

    // MARK: Dialogs

    /// A dialog in the app's window list is focused itself, but the
    /// controller's own "active window" leaves dialogs out.
    @Test(arguments: ["dialog", "sheet", "popover"])
    func describesADialogThatIsAWindowOfItsOwn(kind: String) async throws {
        let list = rootList(windows: """
            {"root_id":"root_ax_dialog","kind":"\(kind)","pid":42,"title":"Save","app_name":"Pages","bundle_id":"com.apple.Pages",
             "active":true,"focused":true,"transient":true,
             "bounds":\(dialogBounds),"capabilities":["semantic_observe","semantic_action"]}
            """)
        let stub = StubController { $0.path == "/accessibility/roots" ? .ok(list) : nil }
        let client = stub.client()
        let state = try await client.look()
        #expect((stub.sent("/accessibility/snapshot").first?.json["scope"] as? [String: String])?["root_id"] == "root_ax_dialog")
        #expect(state.windowTitle == "Save")
        #expect(await client.perform(.key(["return"]), in: state) == .done)
        #expect(stub.sent("/screenshot/").first?.query["root_id"] == "root_screen_dialog")
    }

    @Test(arguments: ["sheet", "popover"])
    func describesASheetOnAWindow(role: String) async throws {
        let stub = sheetController { $0 == "root_ax_window" ? windowWithDialog(role) : plainWindow }
        let client = stub.client()
        let state = try await client.look()
        #expect(state.stateID == "state_root_ax_window")
        #expect(state.controls.map(\.ref) == ["@e3", "@e4", "@e6"])
        #expect(state.appName == "Pages")
        #expect(state.windowTitle == "Letter")
        #expect(state.isComplete)

        #expect(await client.perform(.press(ref: "@e6"), in: state) == .done)
        #expect(stub.actions.last?.json["state_id"] as? String == "state_root_ax_window")
        // A sheet is a window of its own on the screen.
        #expect(await client.perform(.click(CGPoint(x: 300, y: 100)), in: state) == .done)
        #expect(await client.perform(.key(["return"]), in: state) == .done)
        #expect(stub.sent("/screenshot/").map { $0.query["root_id"] } == ["root_screen_dialog", "root_screen_dialog"])
    }

    /// It opened between the list of windows and the look.
    @Test func describesASheetOnTheFocusedWindow() async throws {
        let stub = sheetController(list: roots) { _ in windowWithDialog("sheet") }
        let client = stub.client()
        let state = try await client.look()
        #expect(state.controls.map(\.ref) == ["@e3", "@e4", "@e6"])
        _ = await client.perform(.click(CGPoint(x: 300, y: 100)), in: state)
        #expect(stub.sent("/screenshot/").first?.query["root_id"] == "root_screen_dialog")
    }

    /// The window still works while a popover is open on it.
    @Test func keepsTheFocusedWindowAroundAPopover() async throws {
        let stub = sheetController(list: roots) { _ in windowWithDialog("popover") }
        #expect(try await stub.client().look().controls.count == 6)
    }

    @Test func describesTheSheetOnASheet() async throws {
        let stub = sheetController {
            $0 == "root_ax_window" ? windowWithDialog("sheet") + [
                node("@e7", in: "@e6", role: "sheet", bounds: dialogBounds), node("@e8", in: "@e7"),
            ] : plainWindow
        }
        #expect(try await stub.client().look().controls.map(\.ref) == ["@e7", "@e8"])
    }

    /// Which of the two has the keyboard is not known, so neither is described.
    @Test func failsWithSheetsOnTwoWindows() async {
        let stub = sheetController { _ in windowWithDialog("sheet") }
        await #expect(throws: (any Error).self) { try await stub.client().look() }
    }

    /// The controller keeps only 8 looks. A look at every window would push out
    /// the one that is used.
    @Test func looksOnceAtTheWindowWithTheSheet() async throws {
        let stub = windowsController(10) { $0 == 0 ? windowWithDialog("sheet") : plainWindow }
        let client = stub.client()
        let state = try await client.look()
        #expect(state.controls.map(\.ref) == ["@e3", "@e4", "@e6"])
        #expect(state.isComplete)

        let reads = stub.sent("/accessibility/snapshot")
        #expect(reads.filter(\.isKept).map(\.root) == ["root_0"])
        #expect(reads.last?.isKept == true)
        #expect(reads.last?.json["max_nodes"] as? Int == 5000)
        let searches = reads.filter { !$0.isKept && $0.json["max_nodes"] as? Int != 1 }
        #expect(searches.map(\.root) == (0..<10).map { "root_\($0)" })
        for search in searches {
            #expect(Set(search.json["roles"] as? [String] ?? []) == ["window", "sheet", "popover"])
            // As far as the look itself goes.
            #expect(search.json["max_nodes"] as? Int == 5000)
            #expect(search.json["max_depth"] as? Int == 100)
        }
        #expect(await client.perform(.press(ref: "@e6"), in: state) == .done)
        #expect(stub.actions.last?.json["state_id"] as? String == "state_root_0")
    }

    @Test func leavesMinimisedWindowsOut() async throws {
        let stub = windowsController(4, minimised: [0, 2]) { $0 == 3 || $0 == 0 ? windowWithDialog("sheet") : plainWindow }
        let state = try await stub.client().look()
        #expect(state.stateID == "state_root_3")
        let whole = stub.sent("/accessibility/snapshot").filter { $0.json["max_nodes"] as? Int != 1 }
        #expect(whole.map(\.root) == ["root_1", "root_3", "root_3"])
    }

    /// With one window there is nothing to search.
    @Test func readsAnOnlyWindowOnce() async throws {
        let stub = windowsController(1) { _ in windowWithDialog("sheet") }
        _ = try await stub.client().look()
        #expect(stub.sent("/accessibility/snapshot").count { $0.json["max_nodes"] as? Int != 1 } == 1)
    }

    @Test func failsWhenTheSheetClosesDuringTheLook() async {
        let stub = StubController { request in
            switch request.path {
            case "/accessibility/roots": .ok(windowList(3))
            case "/accessibility/snapshot":
                request.isKept ? .ok(snapshot(id: "state_1", outline: plainWindow))
                    : .ok(export(request, of: request.root == "root_1" ? windowWithDialog("sheet") : plainWindow))
            default: nil
            }
        }
        let error = await #expect(throws: (any Error).self) { try await stub.client().look() }
        #expect(error?.localizedDescription == "The window changed during the look.")
        #expect(stub.sent("/accessibility/snapshot").count(where: \.isKept) == 1)
    }

    /// A second sheet could be hidden in the part that was not read.
    @Test(arguments: [(1, "node_limit"), (0, "deadline"), (1, "field_limit")])
    func isIncompleteWhenTheSearchWasCutShort(cutOff: Int, reason: String) async throws {
        let stub = windowsController(3, others: { .ok(export($0, of: plainWindow, cutOff: cutOff, reason: reason)) }) { _ in
            windowWithDialog("sheet")
        }
        let state = try await stub.client().look()
        #expect(state.stateID == "state_root_0")
        #expect(!state.isComplete)
    }

    /// Here only a text was too long.
    @Test func aCutTextInTheSearchHidesNothing() async throws {
        let stub = windowsController(3, others: { .ok(export($0, of: plainWindow, reason: "field_limit")) }) { _ in
            windowWithDialog("sheet")
        }
        #expect(try await stub.client().look().isComplete)
    }

    /// The controller shows a limited number of controls. Here a third match is
    /// missing, though a group around the sheet makes three controls.
    @Test func isIncompleteWhenTheSearchDidNotShowEveryMatch() async throws {
        let outline = [node("@e1", role: "window"), node("@e2", in: "@e1", role: "group"), node("@e3", in: "@e2", role: "sheet")]
        let stub = StubController { request in
            switch request.path {
            case "/accessibility/roots": return .ok(windowList(2))
            case "/accessibility/snapshot":
                let outline = request.root == "root_0" ? outline : plainWindow
                if request.isKept { return .ok(snapshot(id: "state_1", outline: outline)) }
                let answer = export(request, of: outline)
                return .ok(request.root == "root_0" ? answer.replacing(#""filtered_nodes":1"#, with: #""filtered_nodes":0"#) : answer)
            default: return nil
            }
        }
        #expect(try await stub.client().look().isComplete == false)
    }

    @Test func isIncompleteWhenAWindowCouldNotBeSearched() async throws {
        let stub = windowsController(3, others: { _ in .error(504, "deadline_exceeded") }) { _ in windowWithDialog("sheet") }
        #expect(try await stub.client().look().isComplete == false)
    }

    @Test func isIncompleteWhenASearchTimesOutOnThisSide() async throws {
        let stub = windowsController(3, others: { _ in .fail(.timedOut) }) { _ in windowWithDialog("sheet") }
        let state = try await stub.client().look()
        #expect(state.controls.map(\.ref) == ["@e3", "@e4", "@e6"])
        #expect(!state.isComplete)
    }

    @Test(arguments: [URLError.Code.cancelled, .networkConnectionLost])
    func otherConnectionErrorsStillEndTheLook(code: URLError.Code) async {
        let stub = windowsController(3, others: { _ in .fail(code) }) { _ in windowWithDialog("sheet") }
        await #expect(throws: URLError.self) { try await stub.client().look() }
    }

    // MARK: Time

    /// `slow` is the first kind of read that gets no answer.
    @Test(arguments: ["list", "search", "look"])
    func aLookEndsInTime(slow: String) async {
        let stub = StubController { request in
            let kind = request.path == "/accessibility/roots" ? "list" : request.isKept ? "look" : "search"
            if kind == slow { try? await Task.sleep(for: .seconds(20)) }
            return kind == "list" ? .ok(windowList(3)) : .ok(
                request.isKept ? snapshot(id: "state_1", outline: windowWithDialog("sheet"))
                    : export(request, of: request.root == "root_1" ? windowWithDialog("sheet") : plainWindow)
            )
        }
        let clock = ContinuousClock()
        let took = await clock.measure {
            await #expect(throws: (any Error).self) { try await stub.client(lookLimit: .milliseconds(400)).look() }
        }
        #expect(took < .seconds(3))
    }

    /// The controller is told how long it may take, so that many slow windows
    /// still leave time for the look itself.
    @Test func aSlowSearchLeavesTimeForTheLook() async throws {
        let stub = windowsController(10, others: { request in
            try? await Task.sleep(for: .milliseconds(request.json["deadline_ms"] as? Int ?? 10_000))
            return .ok(export(request, of: plainWindow, reason: "deadline"))
        }) { _ in windowWithDialog("sheet") }
        let state = try await stub.client(lookLimit: .seconds(4)).look()
        #expect(state.controls.map(\.ref) == ["@e3", "@e4", "@e6"])
        #expect(!state.isComplete)
        let kept = try #require(stub.sent("/accessibility/snapshot").last)
        #expect(kept.json["deadline_ms"] as? Int ?? 0 >= 1000)
        #expect(kept.json["deadline_ms"] as? Int ?? .max <= 4000)
    }

    /// Even the smallest read of the second window gets no answer in time.
    @Test func aStuckWindowDoesNotStopTheSearchOfOthers() async throws {
        let stub = StubController { request in
            switch request.path {
            case "/accessibility/roots": return .ok(windowList(3))
            case "/accessibility/snapshot":
                if request.root == "root_1" {
                    try? await Task.sleep(for: .milliseconds(request.json["deadline_ms"] as? Int ?? 10_000))
                    return .error(504, "deadline_exceeded")
                }
                let outline = request.root == "root_2" ? windowWithDialog("sheet") : plainWindow
                return .ok(request.isKept ? snapshot(id: "state_1", outline: outline) : export(request, of: outline))
            default: return nil
            }
        }
        let state = try await stub.client(lookLimit: .seconds(4)).look()
        #expect(state.controls.map(\.ref) == ["@e3", "@e4", "@e6"])
        #expect(!state.isComplete)
    }

    // MARK: A sheet and a popover

    private static let popoverInSheet = windowWithDialog("sheet") + [
        node("@e7", in: "@e6", role: "popover", bounds: dialogBounds), node("@e8", in: "@e7"),
    ]
    private static let popoverBesideSheet = windowWithDialog("sheet") + [
        node("@e7", in: "@e2", role: "popover", bounds: dialogBounds), node("@e8", in: "@e7"),
    ]

    @Test(arguments: [unfocusedWindows, roots])
    func describesThePopoverOnASheet(list: String) async throws {
        let stub = sheetController(list: list) { $0 == "root_ax_window" ? Self.popoverInSheet : plainWindow }
        #expect(try await stub.client().look().controls.map(\.ref) == ["@e7", "@e8"])
    }

    @Test(arguments: [unfocusedWindows, roots])
    func failsWithAPopoverBesideASheet(list: String) async {
        let stub = sheetController(list: list) { $0 == "root_ax_window" ? Self.popoverBesideSheet : plainWindow }
        await #expect(throws: (any Error).self) { try await stub.client().look() }
    }

    @Test func failsWithASheetAndAPopoverOnTwoWindows() async {
        let stub = sheetController { windowWithDialog($0 == "root_ax_window" ? "sheet" : "popover") }
        await #expect(throws: (any Error).self) { try await stub.client().look() }
    }

    // MARK: Neither

    @Test func failsWhenNothingHasTheKeyboard() async {
        let stub = sheetController { _ in plainWindow }
        await #expect(throws: (any Error).self) { try await stub.client().look() }
    }

    @Test func aSheetWithoutItsOwnScreenWindowIsNotClicked() async throws {
        let list = unfocusedWindows.replacing("root_screen_dialog\",\"kind\":\"window\",\"pid\":42", with: "root_screen_dialog\",\"kind\":\"window\",\"pid\":43")
        let stub = sheetController(list: list) { $0 == "root_ax_window" ? windowWithDialog("sheet") : plainWindow }
        let client = stub.client()
        #expect(isRefused(await client.perform(.click(CGPoint(x: 300, y: 100)), in: try await client.look())))
        #expect(stub.actions.isEmpty)
    }

    private func sheetController(
        list: String = unfocusedWindows, _ outline: @escaping @Sendable (String) -> [String]
    ) -> StubController {
        StubController { request in
            switch request.path {
            case "/accessibility/roots": return .ok(list)
            case "/accessibility/snapshot":
                // The controller leaves dialogs out of "active_window".
                guard let root = request.root else { return .error(404, "root_not_found") }
                return .ok(
                    request.isKept ? snapshot(id: "state_\(root)", outline: outline(root)) : export(request, of: outline(root))
                )
            default: return nil
            }
        }
    }

    /// Windows root_0, root_1 and so on, none focused. `others` answers the
    /// search of every window but the first.
    private func windowsController(
        _ count: Int, minimised: Set<Int> = [], others: (@Sendable (Request) async -> Reply)? = nil,
        _ outline: @escaping @Sendable (Int) -> [String]
    ) -> StubController {
        StubController { request in
            switch request.path {
            case "/accessibility/roots": return .ok(windowList(count))
            case "/accessibility/snapshot":
                let root = request.root ?? "", number = Int(root.dropFirst(5)) ?? 0
                if request.isKept { return .ok(snapshot(id: "state_\(root)", outline: outline(number))) }
                if let others, number > 0, request.json["max_nodes"] as? Int != 1 { return await others(request) }
                return .ok(export(request, of: outline(number), states: minimised.contains(number) ? ["minimized"] : []))
            default: return nil
            }
        }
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

    /// `.refused` promises that nothing was typed.
    @Test(arguments: ["/actions", "/screenshot/"])
    func aRefusalAfterTheFirstPieceIsUnknown(path: String) async throws {
        let count = Mutex(0)
        let stub = StubController { request in
            guard request.path == path, count.withLock({ $0 += 1; return $0 }) == 2 else { return nil }
            return .error(409, "resource_busy", "Busy.")
        }
        let client = stub.client()
        let text = String(repeating: "a", count: 100)
        #expect(await client.perform(.type(text), in: try await client.look()) == .unknown)
        #expect(stub.actions.count == (path == "/actions" ? 2 : 1))
    }

    /// macOS then hides the keys from other programs, but not where they go.
    @Test(arguments: [
        MacAction.type("hello"), .type(String(repeating: "a", count: 100)), .setText(ref: "@e2", text: "hello"),
        .key(["a"]), .key(["shift", "a"]), .key(["option", "a"]), .key(["space"]), .key(["cmd", "v"]),
        .key(["Command", "V"]), .key(["cmd", "shift", "v"]), .key(["ctrl", "v"]), .key(["shift", "insert"]),
    ])
    func noTextIsEnteredWhileTheKeyboardIsProtected(action: MacAction) async throws {
        let stub = StubController()
        let client = stub.client { true }
        let outcome = await client.perform(action, in: try await client.look())
        #expect(outcome == .refused(
            "Nothing was typed: a password field, or another app, is protecting the keyboard. "
                + "The user may have to leave the password field, or that app."
        ))
        #expect(stub.actions.isEmpty)
    }

    @Test(arguments: [
        MacAction.press(ref: "@e1"), .click(CGPoint(x: 5, y: 40)), .key(["tab"]), .key(["escape"]), .key(["return"]),
        .key(["cmd", "s"]), .scroll(at: CGPoint(x: 1, y: 2), direction: .down, amount: 3),
    ])
    func otherActionsGoOnWhileTheKeyboardIsProtected(action: MacAction) async throws {
        let stub = StubController()
        let client = stub.client { true }
        #expect(await client.perform(action, in: try await client.look()) == .done)
    }

    /// Asked last, because the focus can move during the screenshot.
    @Test func theKeyboardIsCheckedAfterTheScreenshot() async throws {
        let stub = StubController()
        let client = stub.client { stub.sent("/screenshot/").count == 1 }
        #expect(isRefused(await client.perform(.type("hello"), in: try await client.look())))
        #expect(stub.actions.isEmpty)
    }

    @Test func theKeyboardIsCheckedBeforeEachPiece() async throws {
        let stub = StubController()
        let client = stub.client { stub.actions.count == 2 }
        let text = String(repeating: "a", count: 200)
        #expect(await client.perform(.type(text), in: try await client.look()) == .unknown)
        #expect(stub.actions.count == 2)
    }

    /// The check itself takes a moment.
    @Test func aStopDuringTheCheckOfTheKeyboardCounts() async throws {
        let stub = StubController()
        let box = Mutex<NOCAClient?>(nil)
        let client = stub.client {
            await box.withLock { $0 }?.cancelAll()
            return false
        }
        box.withLock { $0 = client }
        #expect(isRefused(await client.perform(.type("hello"), in: try await client.look())))
        #expect(stub.actions.isEmpty)
        box.withLock { $0 = nil }
    }

    @Test func aRefusalOfTheFirstPieceIsARefusal() async throws {
        let stub = StubController { $0.path == "/actions" ? .error(409, "resource_busy", "Busy.") : nil }
        let client = stub.client()
        let text = String(repeating: "a", count: 100)
        #expect(await client.perform(.type(text), in: try await client.look()) == .refused("Busy."))
        #expect(stub.actions.count == 1)
    }

    /// The controller presses Return for each "\r" and each "\n".
    @Test func everyLineEndIsOneNewline() async throws {
        let stub = StubController()
        let client = stub.client()
        let state = try await client.look()
        #expect(await client.perform(.type("a\r\nb\rc\n\td\r\r\n"), in: state) == .done)
        #expect(await client.perform(.setText(ref: "@e2", text: "a\r\nb\rc"), in: state) == .done)
        #expect(stub.actions.map { $0.action["text"] as? String } == ["a\nb\nc\n\td\n\n", "a\nb\nc"])
    }

    /// The controller would press keys for some of these, unjudged.
    @Test(arguments: Array(0...0x1F) + Array(0x7F...0x9F) as [UInt32])
    func controlCharactersAreNeverSent(code: UInt32) async throws {
        guard ![0x09, 0x0A, 0x0D].contains(code) else { return }
        let stub = StubController()
        let client = stub.client()
        let state = try await client.look()
        // Late in the text, so that a piece would be sent before it.
        let text = String(repeating: "a", count: 60) + String(Unicode.Scalar(code)!)
        #expect(isRefused(await client.perform(.type(text), in: state)))
        #expect(isRefused(await client.perform(.setText(ref: "@e2", text: text), in: state)))
        #expect(stub.sent("/screenshot/").isEmpty)
        #expect(stub.actions.isEmpty)
    }

    /// Another window in the same place could be among those left out.
    @Test func aShortenedWindowListAllowsNoPointsOrKeys() async throws {
        let stub = StubController { request in
            request.path == "/accessibility/roots"
                ? .ok(roots.replacing(#""truncated":false"#, with: #""truncated":true"#)) : nil
        }
        let client = stub.client()
        let state = try await client.look()
        for action in everyAction.dropFirst(2) { #expect(isRefused(await client.perform(action, in: state))) }
        #expect(stub.actions.isEmpty)
        #expect(await client.perform(.press(ref: "@e1"), in: state) == .done)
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

        // It may still be happening, so nothing new may start next to it.
        let during = try await client.look()
        for action in everyAction { #expect(isRefused(await client.perform(action, in: during))) }
        #expect(stub.actions.count == 1)

        running.open()
        #expect(await outcome == .done)
        // That look may show the Mac before the action ended.
        #expect(isRefused(await client.perform(.press(ref: "@e1"), in: during)))
        #expect(await client.perform(.press(ref: "@e1"), in: try await client.look()) == .done)
        #expect(stub.actions.count == 2)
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
        // The first piece was typed, so this is not a refusal.
        #expect(await outcome == .unknown)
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

    /// Quitting ends openssl too, which nothing would watch any more.
    @Test(arguments: [true, false]) func openSSLCanBeStopped(whileItRuns: Bool) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "tecc-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let slow = directory.appending(path: "slow"), pidFile = directory.appending(path: "pid")
        try Data("#!/bin/sh\necho $$ > '\(pidFile.path)'\nexec /bin/sleep 6\n".utf8).write(to: slow)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: slow.path)

        let stopper = LocalCertificate.Stopper()
        if !whileItRuns { stopper.stop() }
        let clock = ContinuousClock(), start = clock.now
        let making = Task.detached {
            try LocalCertificate.create(in: directory, openssl: slow, limit: 8, stopper: stopper)
        }
        var pid: Int32?
        while whileItRuns, pid == nil, clock.now - start < .seconds(5) {
            try await Task.sleep(for: .milliseconds(10))
            pid = (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        stopper.stop()
        await #expect(throws: LocalCertificate.CreationFailed.self) { try await making.value }
        #expect(clock.now - start < .seconds(5))
        if whileItRuns { #expect(kill(try #require(pid), 0) == -1) }
        else { #expect(!FileManager.default.fileExists(atPath: pidFile.path)) }
    }

    /// On a busy Mac the program may be ended before it has started. That proves
    /// nothing, so it is tried again with more time.
    @Test func aHangingOpensslIsEnded() throws {
        var pid: Int32?
        for limit in [1.0, 2, 4, 8, 16, 32] where pid == nil {
            let directory = FileManager.default.temporaryDirectory.appending(path: "tecc-test-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: directory) }
            let slow = directory.appending(path: "slow"), pidFile = directory.appending(path: "pid")
            try Data("#!/bin/sh\necho $$ > '\(pidFile.path)'\nexec /bin/sleep 120\n".utf8).write(to: slow)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: slow.path)

            // Returning before the sleep is over means that it was ended.
            let took = ContinuousClock().measure {
                #expect(throws: LocalCertificate.CreationFailed.self) {
                    try LocalCertificate.create(in: directory, openssl: slow, limit: limit)
                }
            }
            #expect(took < .seconds(110))
            pid = (try? String(contentsOf: pidFile, encoding: .utf8))
                .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        #expect(kill(try #require(pid), 0) == -1)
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
