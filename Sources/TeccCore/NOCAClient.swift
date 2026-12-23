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
        var views: [String: View] = [:]
        var viewOrder: [String] = []
    }

    private static let maximumViews = 32
    private static let pieceLength = 40
    private static let staleView = ActionOutcome.refused("The screen has to be looked at again first.")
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

    public func look() async throws -> ScreenState {
        let generation = state.withLock { $0.generation }
        let snapshot: SnapshotData = try await post("/accessibility/snapshot", [
            "scope": ["type": "active_window"], "view": "actionable", "retain": true,
        ], timeout: 15)
        // The snapshot does not say which app or window it shows; the list does.
        let list: RootList = try await get(
            "/accessibility/roots", ["include_transient": "true", "limit": "500"], timeout: 15
        )
        let header = snapshot.state.header
        guard let window = list.roots.first(where: { $0.rootID == header.rootID }) else {
            throw Failure(code: nil, message: "The front window closed or changed.")
        }

        let view = View(generation: generation, windowID: Self.screenWindow(for: window, in: list.roots))
        state.withLock { state in
            if state.views.updateValue(view, forKey: header.stateID) == nil { state.viewOrder.append(header.stateID) }
            if state.viewOrder.count > Self.maximumViews { state.views[state.viewOrder.removeFirst()] = nil }
        }
        return ScreenState(
            stateID: header.stateID, bundleID: window.bundleID ?? "", appName: window.appName ?? "",
            windowTitle: window.title ?? "", controls: snapshot.state.outline.map(\.control)
        )
    }

    /// The controller lists each window twice, once for accessibility and once
    /// for the screen, under unrelated IDs. Finds the second for the first.
    private static func screenWindow(for window: Root, in roots: [Root]) -> String? {
        guard let pid = window.pid, let bounds = window.bounds?.rect else { return nil }
        let matches = roots.filter { root in
            guard root.pid == pid, root.kind == "window", root.capabilities.contains("visual_action"),
                  let other = root.bounds?.rect else { return false }
            // The screen side rounds to whole points.
            return abs(other.minX - bounds.minX) <= 1 && abs(other.minY - bounds.minY) <= 1
                && abs(other.width - bounds.width) <= 1 && abs(other.height - bounds.height) <= 1
        }
        if matches.count == 1 { return matches[0].rootID }
        let sameTitle = matches.filter { $0.title == window.title }
        return sameTitle.count == 1 ? sameTitle[0].rootID : nil
    }

    // MARK: - Acting

    public func perform(_ action: MacAction, in screen: ScreenState) async -> ActionOutcome {
        guard let view = state.withLock({ state in
            state.views[screen.stateID].flatMap { Self.isUsable($0.generation, in: state) ? $0 : nil }
        }) else { return Self.staleView }

        switch action {
        case .press(let ref):
            return await submit(["action": "press", "target": ["ref": ref]], stateID: screen.stateID, view)
        case .setText(let ref, let text):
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
        guard !text.isEmpty else { return .refused("There is no text to type.") }
        var rest = Substring(text)
        while !rest.isEmpty {
            let piece = rest.prefix(Self.pieceLength)
            rest = rest.dropFirst(Self.pieceLength)
            let outcome = await submitWithScreenshot(
                ["action": "type_text", "target": ["focused": true], "text": String(piece)], view
            )
            guard outcome == .done else { return outcome }
        }
        return .done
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
        guard state.withLock({ Self.isUsable(view.generation, in: $0) }) else { return Self.staleView }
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
        let mayStart = state.withLock { state in
            guard Self.isUsable(view.generation, in: state) else { return false }
            state.actionsInFlight += 1
            return true
        }
        guard mayStart else { return Self.staleView }
        // Its own task: if the caller's is cancelled, the controller still
        // carries on, so this has to keep waiting and counting.
        return await Task {
            defer { state.withLock { $0.actionsInFlight -= 1 } }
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

    private static func isUsable(_ generation: Int, in state: borrowing State) -> Bool {
        state.cancelling == 0 && state.generation == generation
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
    let rootID: String?
    enum CodingKeys: String, CodingKey { case stateID = "state_id", rootID = "root_id" }
}

private struct SnapshotData: Decodable {
    struct State: Decodable { let header: Header; let outline: [Node] }
    let state: State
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
    let ref, role: String
    let name: Name
    let actions: Set<String>
    let bounds: Bounds?
    let protected: Bool
    let enabled, focused: Bool?

    var control: Control {
        Control(
            ref: ref, role: role, name: name.status == "present" ? name.value ?? "" : "", actions: actions,
            bounds: bounds?.rect, protected: protected, enabled: enabled ?? true, focused: focused ?? false
        )
    }
}

private struct RootList: Decodable { let roots: [Root] }

private struct Root: Decodable {
    let rootID, kind: String
    let pid: Int?
    let title, appName, bundleID: String?
    let bounds: Bounds?
    let capabilities: [String]
    enum CodingKeys: String, CodingKey {
        case rootID = "root_id", kind, pid, title, appName = "app_name", bundleID = "bundle_id", bounds, capabilities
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
