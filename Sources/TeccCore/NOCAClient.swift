import CoreGraphics
import Foundation
import Security
import Synchronization

/// Controls the Mac through a NOCA controller on this machine.
///
/// Every action is sent once and never again. Anything but a clear answer
/// counts as `.unknown`.
public final class NOCAClient: MacControl {
    /// A look that actions may refer to.
    private struct View {
        let generation: Int
        /// The window as the screen side of the controller knows it, for
        /// screenshots. Nil when it could not be told apart from another one.
        let windowID: String?
    }

    private struct State {
        /// Changes at the start and end of each `cancelAll()`. A view from an
        /// earlier generation is unusable.
        var generation = 0
        var cancelling = 0
        var actionsInFlight = 0
        /// `cancelAll()` gave up while an action was unanswered. Until the last
        /// answer arrives, that action may still be happening.
        var isWaitingForAnswer = false
        var views: [String: View] = [:]
        var viewOrder: [String] = []
    }

    private static let maximumViews = 32
    private static let pieceLength = 40
    /// How long the controller may take over one action, and how much longer
    /// this side waits for its answer.
    private static let actionDeadline = 10.0, answerMargin = 5.0
    private static let cancelInterval = Duration.milliseconds(20)

    private let baseURL: URL
    private let token: String
    private let session: URLSession
    private let guardian: Guard
    private let cancelLimit: Duration
    private let state = Mutex(State())

    /// `trustedCertificate` is the DER form of the only certificate accepted.
    public convenience init(
        baseURL: URL, token: String, trustedCertificate: Data, session: URLSession = NOCAClient.makeSession()
    ) {
        self.init(
            baseURL: baseURL, token: token, trustedCertificate: trustedCertificate,
            session: session, cancelLimit: .seconds(5)
        )
    }

    init(baseURL: URL, token: String, trustedCertificate: Data, session: URLSession, cancelLimit: Duration) {
        self.baseURL = baseURL
        self.token = token
        self.session = session
        self.cancelLimit = cancelLimit
        guardian = Guard(pinned: trustedCertificate)
    }

    /// A session that stores nothing and never uses a proxy.
    public static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.connectionProxyDictionary = [:]
        return URLSession(configuration: configuration)
    }

    // MARK: - Looking

    /// One window as the controller described it.
    private struct Seen {
        let window: Root
        let stateID: String
        let nodes: [Node]
        var isComplete: Bool
    }

    public func look() async throws -> ScreenState {
        let generation = state.withLock { $0.generation }
        let list: RootList = try await get(
            "/accessibility/roots", ["include_transient": "true", "limit": "500"], timeout: 15
        )
        let (seen, dialog) = try await front(in: list)
        let window = seen.window

        // A shortened list could lack another window in the same place.
        let windowID = list.truncated ? nil : Self.screenWindow(
            pid: window.pid, bounds: (dialog.map(\.bounds) ?? window.bounds)?.rect,
            title: dialog.map(\.control.name) ?? window.title, in: list.roots
        )
        let view = View(generation: generation, windowID: windowID)
        state.withLock { state in
            if state.views.updateValue(view, forKey: seen.stateID) == nil { state.viewOrder.append(seen.stateID) }
            if state.viewOrder.count > Self.maximumViews { state.views[state.viewOrder.removeFirst()] = nil }
        }
        let nodes = dialog.map { Self.subtree(of: $0, in: seen.nodes) } ?? seen.nodes
        return ScreenState(
            stateID: seen.stateID, bundleID: window.bundleID ?? "", appName: window.appName ?? "",
            windowTitle: window.title ?? "", controls: nodes.map(\.control), isComplete: seen.isComplete
        )
    }

    /// The window the user is working in, and the dialog on it that takes the
    /// input, if there is one.
    ///
    /// The controller's own "active window" leaves dialogs out. macOS lists a
    /// sheet, and most popovers, not as a window but among the controls of the
    /// window it belongs to. While one has the keyboard, no window is focused.
    private func front(in list: RootList) async throws -> (Seen, dialog: Node?) {
        let kinds: Set = ["window", "dialog", "sheet", "popover"]
        let readable = list.roots.filter { $0.capabilities.contains("semantic_observe") }
        let windows = readable.filter { kinds.contains($0.kind) }

        if let window = windows.first(where: { $0.focused || $0.active }) {
            let seen = try await see(window)
            let sheets = Self.innermost("sheet", in: seen.nodes)
            guard sheets.count <= 1 else { throw Self.unclearFront }
            return (seen, sheets.first)
        }

        guard !list.truncated, let app = readable.first(where: { $0.kind == "application" && $0.active })
        else { throw Self.unclearFront }
        var all: [Seen] = []
        for window in windows where window.pid == app.pid { all.append(try await see(window)) }
        for role in ["sheet", "popover"] {
            let found = all.flatMap { seen in Self.innermost(role, in: seen.nodes).map { (seen, $0) } }
            // With two, there is no telling which one has the keyboard.
            guard found.count <= 1 else { break }
            if case (var seen, let dialog)? = found.first {
                // Another one could be in a part that was not read.
                seen.isComplete = all.allSatisfy(\.isComplete)
                return (seen, dialog)
            }
        }
        throw Self.unclearFront
    }

    private static let unclearFront = Failure(code: nil, message: "It is not clear which window is in front.")

    /// Reads all controls of a window, up to the controller's own limits.
    private func see(_ window: Root) async throws -> Seen {
        let snapshot: SnapshotData = try await post("/accessibility/snapshot", [
            "scope": ["type": "root", "root_id": window.rootID], "view": "actionable", "retain": true,
            "max_nodes": 5000, "max_depth": 100, "name_limit": 4096,
        ], timeout: 15)
        let state = snapshot.state
        var nodes = state.outline
        // The answer shows at most 200 controls, which does not count as
        // truncated. The controller hands out the others in pages.
        if nodes.count < state.counts.retainedNodes {
            let tops = nodes.filter { $0.parentRef == nil }
            nodes = []
            for top in tops {
                nodes.append(top)
                var cursor: String?
                repeat {
                    var body: [String: Any] = [
                        "state_id": state.header.stateID, "ref": top.ref, "depth": 100, "max_nodes": 200,
                    ]
                    body["cursor"] = cursor
                    let answer: ExpandData = try await post("/accessibility/expand", body, timeout: 5)
                    nodes += answer.nodes
                    cursor = answer.nodes.isEmpty ? nil : answer.page.nextCursor
                } while cursor != nil
            }
        }
        return Seen(
            window: window, stateID: state.header.stateID, nodes: nodes,
            isComplete: !state.truncation.truncated && state.counts.truncatedNodes == 0
                && nodes.count == state.counts.retainedNodes
        )
    }

    /// The controls with this role that hold no other one with it.
    private static func innermost(_ role: String, in nodes: [Node]) -> [Node] {
        let found = nodes.filter { $0.role == role }
        return found.filter { node in !subtree(of: node, in: nodes).dropFirst().contains { $0.role == role } }
    }

    /// A control and everything in it. Parents come before their children.
    private static func subtree(of top: Node, in nodes: [Node]) -> [Node] {
        var refs: Set = [top.ref]
        return nodes.filter { node in
            if let parent = node.parentRef, refs.contains(parent) { refs.insert(node.ref) }
            return refs.contains(node.ref)
        }
    }

    /// The controller lists each window twice, once for accessibility and once
    /// for the screen, under unrelated IDs. Finds the second for the first. On
    /// the screen, a sheet is a window too.
    private static func screenWindow(pid: Int?, bounds: CGRect?, title: String?, in roots: [Root]) -> String? {
        guard let pid, let bounds else { return nil }
        let matches = roots.filter { root in
            guard root.pid == pid, root.kind == "window", root.capabilities.contains("visual_action"),
                  let other = root.bounds?.rect else { return false }
            // The screen side rounds to whole points.
            return abs(other.minX - bounds.minX) <= 1 && abs(other.minY - bounds.minY) <= 1
                && abs(other.width - bounds.width) <= 1 && abs(other.height - bounds.height) <= 1
        }
        if matches.count == 1 { return matches[0].rootID }
        let sameTitle = matches.filter { $0.title == title }
        return sameTitle.count == 1 ? sameTitle[0].rootID : nil
    }

    // MARK: - Acting

    public func perform(_ action: MacAction, in screen: ScreenState) async -> ActionOutcome {
        // A state this client did not hand out counts as one from long ago.
        let view = state.withLock { $0.views[screen.stateID] } ?? View(generation: -1, windowID: nil)
        if let refusal = state.withLock({ Self.refusal(for: view, in: $0) }) { return refusal }

        switch action {
        case .press(let ref):
            return await submit(["action": "press", "target": ["ref": ref]], stateID: screen.stateID, view)
        case .setText(let ref, let text):
            guard let text = Self.typeable(text) else { return Self.controlCharacter }
            return await submit(["action": "set_text", "target": ["ref": ref], "text": text], stateID: screen.stateID, view)
        case .click(let point):
            guard let target = Self.target(point) else { return .refused("That is not a point on the screen.") }
            return await submitWithScreenshot(["action": "click", "target": target], view)
        case .scroll(let point, let direction, let amount):
            guard let target = Self.target(point) else { return .refused("That is not a point on the screen.") }
            return await submitWithScreenshot(
                ["action": "scroll", "target": target, "direction": direction.rawValue, "amount": amount], view
            )
        case .key(let names):
            let keys = Self.controllerKeys(names)
            guard let first = keys.first else { return .refused("There is no key to press.") }
            let focused = ["focused": true]
            return await submitWithScreenshot(
                keys.count == 1
                    ? ["action": "key_press", "target": focused, "key": first]
                    : ["action": "hotkey", "target": focused, "keys": keys],
                view
            )
        case .type(let text):
            return await type(text, view)
        }
    }

    /// Types in short pieces, so that little is left to type after a stop.
    private func type(_ text: String, _ view: View) async -> ActionOutcome {
        guard let text = Self.typeable(text) else { return Self.controlCharacter }
        guard !text.isEmpty else { return .refused("There is no text to type.") }
        var rest = Substring(text)
        while !rest.isEmpty {
            let isFirst = rest.startIndex == text.startIndex
            let piece = rest.prefix(Self.pieceLength)
            rest = rest.dropFirst(Self.pieceLength)
            let outcome = await submitWithScreenshot(
                ["action": "type_text", "target": ["focused": true], "text": String(piece)], view
            )
            if case .refused = outcome, !isFirst { return .unknown }
            guard outcome == .done else { return outcome }
        }
        return .done
    }

    private static let controlCharacter = ActionOutcome.refused("The text holds a control character.")

    /// The text with one newline per line end, or nil if it holds any other
    /// control character than newline and tab.
    ///
    /// The controller types control characters by pressing keys: Return for
    /// each half of a Windows line end, but also Backspace and Escape, which
    /// `RiskPolicy` would never see.
    private static func typeable(_ text: String) -> String? {
        // By code point: Swift takes "\r\n" for one character.
        var result = String.UnicodeScalarView()
        var previous: Unicode.Scalar?
        for scalar in text.unicodeScalars {
            if scalar == "\r" {
                result.append("\n")
            } else if scalar == "\n" || scalar == "\t" || scalar.properties.generalCategory != .control {
                if !(scalar == "\n" && previous == "\r") { result.append(scalar) }
            } else {
                return nil
            }
            previous = scalar
        }
        return String(result)
    }

    private static func target(_ point: CGPoint) -> [String: Any]? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        return ["point": ["space": "desktop_px", "x": point.x, "y": point.y]]
    }

    /// The keys as `RiskPolicy` judged them, each once, held keys first.
    ///
    /// The controller calls the Mac's delete key "backspace". Its "delete" is
    /// the one that deletes forwards.
    private static func controllerKeys(_ names: [String]) -> [String] {
        var keys: [String] = []
        for key in RiskPolicy.normalise(names) where !keys.contains(key) { keys.append(key) }
        let held: Set = ["cmd", "ctrl", "option", "shift", "function"]
        return (keys.filter(held.contains) + keys.filter { !held.contains($0) }).map { key in
            switch key {
            case "delete": "backspace"
            case "forward_delete": "delete"
            default: key
            }
        }
    }

    /// Clicks, keys and scrolling must refer to a screenshot, which is how the
    /// controller checks that the window has not moved or been covered.
    private func submitWithScreenshot(_ action: [String: Any], _ view: View) async -> ActionOutcome {
        guard let windowID = view.windowID else {
            return .refused("The front window cannot be told apart from another one.")
        }
        if let refusal = state.withLock({ Self.refusal(for: view, in: $0) }) { return refusal }
        let shot: ScreenshotData
        do {
            shot = try await get("/screenshot/", ["root_id": windowID, "media_type": "image/jpeg"], timeout: 15)
        } catch {
            return .refused((error as? Failure)?.message ?? "The front window could not be captured.")
        }
        return await submit(action, stateID: shot.state.header.stateID, view)
    }

    /// Sends one action, once.
    private func submit(_ action: [String: Any], stateID: String, _ view: View) async -> ActionOutcome {
        let body: [String: Any] = [
            "state_id": stateID, "idempotency_key": UUID().uuidString,
            "deadline_ms": Int(Self.actionDeadline * 1000), "actions": [action],
        ]
        guard let request = try? makeRequest(
            "POST", "/actions", body: body, timeout: Self.actionDeadline + Self.answerMargin
        ) else { return .refused("The action could not be written down.") }

        // One step: after a cancelAll() has begun, nothing more gets past here,
        // and whatever got past before is counted.
        let refusal = state.withLock { state in
            let refusal = Self.refusal(for: view, in: state)
            if refusal == nil { state.actionsInFlight += 1 }
            return refusal
        }
        if let refusal { return refusal }
        // Its own task: if the caller's is cancelled, the controller still
        // carries on, so this has to keep waiting and counting.
        return await Task {
            defer { state.withLock { Self.countAnswer(in: &$0) } }
            do {
                let result: ActionData = try await send(request)
                return Self.outcome(of: result)
            } catch let failure as Failure where Self.notSentCodes.contains(failure.code ?? "") {
                return .refused(failure.message)
            } catch {
                return .unknown
            }
        }.value
    }

    /// Why nothing may be sent for this view now, or nil if it may.
    private static func refusal(for view: View, in state: State) -> ActionOutcome? {
        if state.isWaitingForAnswer { return .refused("An earlier action has not ended yet.") }
        guard state.cancelling == 0, state.generation == view.generation else {
            return .refused("The screen has to be looked at again first.")
        }
        return nil
    }

    private static func countAnswer(in state: inout State) {
        state.actionsInFlight -= 1
        guard state.isWaitingForAnswer, state.actionsInFlight == 0 else { return }
        state.isWaitingForAnswer = false
        // Looks taken in the meantime may show the Mac before the action ended.
        state.generation += 1
    }

    private static func outcome(of data: ActionData) -> ActionOutcome {
        guard data.results.count == 1 else { return .unknown }
        let execution = data.results[0].execution
        switch execution.status {
        // With an error category, it was cut off part-way.
        case "dispatched": return execution.nativeErrorCategory == nil ? .done : .unknown
        case "refused", "not_dispatched", "not_run":
            return .refused(data.results[0].error?.message ?? "The controller did not carry out the action.")
        default: return .unknown
        }
    }

    /// Errors the controller gives only before it touches the Mac. Others,
    /// such as internal_error, can also mean that it lost track part-way.
    private static let notSentCodes: Set<String> = [
        "invalid_request", "invalid_target", "authentication_required", "invalid_bearer", "scope_required",
        "policy_refused", "protected_target", "root_not_found", "state_not_found", "state_stale", "target_ambiguous",
        "idempotency_conflict", "resource_conflict", "visual_target_stale", "visual_target_occluded",
        "visual_geometry_changed", "visual_focus_precondition_failed", "target_gone", "state_expired",
        "native_look_stale", "wrong_service_instance", "root_gone", "validation_error", "unsupported_capability",
        "rate_limited", "resource_queue_full", "worker_busy", "resource_busy", "desktop_unavailable",
        "worker_unavailable", "capture_unavailable", "request_too_large", "unsupported_media_type",
    ]

    // MARK: - Stopping

    public func cancelAll() async {
        state.withLock { state in
            state.cancelling += 1
            state.generation += 1
        }
        // Its own task, so that cancelling the caller cannot cut it short.
        await Task {
            let clock = ContinuousClock()
            let end = clock.now + cancelLimit
            while true {
                // A cancel that overtakes its action finds nothing to cancel,
                // so one is not enough while an action is unanswered.
                let _: CancelData? = try? await post("/actions/cancel", [:], timeout: 1)
                if state.withLock({ $0.actionsInFlight }) == 0 || clock.now >= end { return }
                try? await Task.sleep(for: Self.cancelInterval)
            }
        }.value
        state.withLock { state in
            state.cancelling -= 1
            state.generation += 1
            state.isWaitingForAnswer = state.actionsInFlight > 0
        }
    }

    // MARK: - Readiness

    /// Nil when the controller is ready, otherwise the parts that are not.
    /// Throws when it does not answer.
    public func partsNotReady() async throws -> [String]? {
        let data: ReadyData = try await get("/health/ready", [:], timeout: 5)
        return data.ready ? nil : data.components.filter { $0.status != "ready" }.map(\.name)
    }

    // MARK: - Requests

    struct Failure: LocalizedError, Decodable {
        let code: String?
        let message: String
        var errorDescription: String? { message }
    }

    private func post<Answer: Decodable>(
        _ path: String, _ body: [String: Any], timeout: TimeInterval
    ) async throws -> Answer {
        try await send(makeRequest("POST", path, body: body, timeout: timeout))
    }

    private func get<Answer: Decodable>(
        _ path: String, _ query: [String: String], timeout: TimeInterval
    ) async throws -> Answer {
        try await send(makeRequest("GET", path, query: query, timeout: timeout))
    }

    private func makeRequest(
        _ method: String, _ path: String, query: [String: String] = [:], body: [String: Any]? = nil,
        timeout: TimeInterval
    ) throws -> URLRequest {
        let items = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        let url = baseURL.appending(path: path)
        var request = URLRequest(
            url: items.isEmpty ? url : url.appending(queryItems: items),
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout
        )
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return request
    }

    private func send<Answer: Decodable>(_ request: URLRequest) async throws -> Answer {
        let (data, _) = try await session.data(for: request, delegate: guardian)
        let decoder = JSONDecoder()
        let envelope = try decoder.decode(Envelope.self, from: data)
        if envelope.ok { return try decoder.decode(Payload<Answer>.self, from: data).data }
        throw envelope.error ?? Failure(code: nil, message: "The controller gave no reason.")
    }

    // MARK: - Trust

    /// Accepts one certificate and follows no redirects.
    final class Guard: NSObject, URLSessionTaskDelegate {
        private let pinned: Data

        init(pinned: Data) { self.pinned = pinned }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge
        ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
                  let trust = challenge.protectionSpace.serverTrust, NOCAClient.accepts(trust, pinned: pinned)
            else { return (.cancelAuthenticationChallenge, nil) }
            return (.useCredential, URLCredential(trust: trust))
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            nil
        }
    }

    /// Whether the server showed exactly the given certificate, and it is
    /// valid now for the address used.
    static func accepts(_ trust: SecTrust, pinned: Data) -> Bool {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
              SecCertificateCopyData(leaf) as Data == pinned else { return false }
        return SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess
            && SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess
            && SecTrustEvaluateWithError(trust, nil)
    }
}

// MARK: - The controller's answers

private struct Envelope: Decodable {
    let ok: Bool
    let error: NOCAClient.Failure?
}

private struct Payload<Answer: Decodable>: Decodable { let data: Answer }

private struct Header: Decodable {
    let stateID: String
    enum CodingKeys: String, CodingKey { case stateID = "state_id" }
}

private struct SnapshotData: Decodable {
    struct Counts: Decodable {
        let retainedNodes, truncatedNodes: Int
        enum CodingKeys: String, CodingKey { case retainedNodes = "retained_nodes", truncatedNodes = "truncated_nodes" }
    }
    struct Truncation: Decodable { let truncated: Bool }
    struct State: Decodable { let header: Header; let outline: [Node]; let counts: Counts; let truncation: Truncation }
    let state: State
}

private struct ExpandData: Decodable {
    struct Page: Decodable {
        let nextCursor: String?
        enum CodingKeys: String, CodingKey { case nextCursor = "next_cursor" }
    }
    let nodes: [Node]
    let page: Page
}

private struct ScreenshotData: Decodable {
    struct State: Decodable { let header: Header }
    let state: State
}

private struct Bounds: Decodable {
    let x, y, width, height: Double
    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

private struct Node: Decodable {
    struct Name: Decodable { let status: String; let value: String? }
    let ref: String
    let parentRef: String?
    let role: String
    let name: Name
    let actions: Set<String>
    let bounds: Bounds?
    let protected: Bool
    let enabled, focused: Bool?
    enum CodingKeys: String, CodingKey {
        case ref, parentRef = "parent_ref", role, name, actions, bounds, protected, enabled, focused
    }

    var control: Control {
        Control(
            ref: ref, role: role, name: name.status == "present" ? name.value ?? "" : "", actions: actions,
            bounds: bounds?.rect, protected: protected, enabled: enabled ?? true, focused: focused ?? false
        )
    }
}

private struct RootList: Decodable { let roots: [Root]; let truncated: Bool }

private struct Root: Decodable {
    let rootID, kind: String
    let pid: Int?
    let title, appName, bundleID: String?
    let bounds: Bounds?
    let active, focused: Bool
    let capabilities: [String]
    enum CodingKeys: String, CodingKey {
        case rootID = "root_id", kind, pid, title, appName = "app_name", bundleID = "bundle_id", bounds, active, focused, capabilities
    }
}

private struct ActionData: Decodable {
    struct Execution: Decodable {
        let status: String
        let nativeErrorCategory: String?
        enum CodingKeys: String, CodingKey { case status, nativeErrorCategory = "native_error_category" }
    }
    struct Result: Decodable { let execution: Execution; let error: NOCAClient.Failure? }
    let results: [Result]
}

private struct CancelData: Decodable { let cancelled: Int }

private struct ReadyData: Decodable {
    struct Component: Decodable { let name, status: String }
    let ready: Bool
    let components: [Component]
}
