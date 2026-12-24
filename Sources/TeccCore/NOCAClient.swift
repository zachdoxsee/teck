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
    /// For all of `look()`. The controller forgets a look after 30 seconds.
    private let lookLimit: Duration
    /// Whether a password field, here or in another app, has macOS keep the
    /// keyboard to itself.
    private let isKeyboardProtected: @Sendable () async -> Bool
    private let state = Mutex(State())

    /// `trustedCertificate` is the DER form of the only certificate accepted.
    public convenience init(
        baseURL: URL, token: String, trustedCertificate: Data, session: URLSession = NOCAClient.makeSession(),
        isKeyboardProtected: @escaping @Sendable () async -> Bool
    ) {
        self.init(
            baseURL: baseURL, token: token, trustedCertificate: trustedCertificate,
            session: session, cancelLimit: .seconds(5), lookLimit: .seconds(15), isKeyboardProtected: isKeyboardProtected
        )
    }

    init(
        baseURL: URL, token: String, trustedCertificate: Data, session: URLSession,
        cancelLimit: Duration, lookLimit: Duration, isKeyboardProtected: @escaping @Sendable () async -> Bool
    ) {
        self.baseURL = baseURL
        self.token = token
        self.session = session
        self.cancelLimit = cancelLimit
        self.lookLimit = lookLimit
        self.isKeyboardProtected = isKeyboardProtected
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
        let end = ContinuousClock.now + lookLimit
        return try await withThrowingTaskGroup(of: ScreenState.self) { group in
            group.addTask { try await self.look(generation: generation, until: end) }
            group.addTask {
                try await Task.sleep(until: end)
                throw Failure(code: nil, message: "Looking at the screen took too long.")
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private func look(generation: Int, until end: ContinuousClock.Instant) async throws -> ScreenState {
        let list: RootList = try await get(
            "/accessibility/roots", ["include_transient": "true", "limit": "500"], timeout: Self.seconds(until: end)
        )
        let (seen, dialog) = try await front(in: list, until: end)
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
    private func front(in list: RootList, until end: ContinuousClock.Instant) async throws -> (Seen, dialog: Node?) {
        let kinds: Set = ["window", "dialog", "sheet", "popover"]
        let readable = list.roots.filter { $0.capabilities.contains("semantic_observe") }
        let windows = readable.filter { kinds.contains($0.kind) }

        if let window = windows.first(where: { $0.focused || $0.active }) {
            let seen = try await see(window, until: end)
            // The window itself still works while a popover is open on it.
            guard seen.nodes.contains(where: { $0.role == "sheet" }) else { return (seen, nil) }
            let dialogs = Self.dialogs(in: seen.nodes)
            guard dialogs.count == 1 else { throw Self.unclearFront }
            return (seen, dialogs[0])
        }

        guard !list.truncated, let app = readable.first(where: { $0.kind == "application" && $0.active })
        else { throw Self.unclearFront }
        let (window, isCertain) = try await windowWithDialog(
            among: windows.filter { $0.pid == app.pid }, until: .now + (end - .now) / 2
        )
        // Last, because the controller keeps only its 8 latest looks.
        var seen = try await see(window, until: end)
        let dialogs = Self.dialogs(in: seen.nodes)
        guard dialogs.count <= 1 else { throw Self.unclearFront }
        guard let dialog = dialogs.first else {
            throw Failure(code: nil, message: "The window changed during the look.")
        }
        seen.isComplete = seen.isComplete && isCertain
        return (seen, dialog)
    }

    /// Also when two windows each have a sheet, and neither has the focus.
    static let unclearFront = Failure(code: nil, message: "It is not clear which window is in front.")

    /// The only window with a sheet or popover. It is not certain when another
    /// one could be in a part that was not read.
    private func windowWithDialog(
        among windows: [Root], until end: ContinuousClock.Instant
    ) async throws -> (Root, isCertain: Bool) {
        // The list does not say which windows are minimised, but one control,
        // the window itself, does.
        var open: [Root] = []
        for window in windows {
            let share = min(Self.seconds(until: end) / Double(windows.count), 0.5)
            let top = try await search(window, maxNodes: 1, for: share)
            if top?.isMinimized != true { open.append(window) }
        }
        guard open.count > 1 else {
            guard let window = open.first else { throw Self.unclearFront }
            return (window, true)
        }

        var found: [Root] = []
        var isCertain = true
        for (index, window) in open.enumerated() {
            // Equal shares, so that one slow window does not use up all the time.
            let share = Self.seconds(until: end) / Double(open.count - index)
            guard let answer = try await search(window, maxNodes: Self.maximumNodes, for: share) else {
                isCertain = false
                continue
            }
            found += Self.dialogs(in: answer.outline).map { _ in window }
            isCertain = isCertain && answer.isComplete
        }
        // With two, there is no telling which one has the keyboard.
        guard found.count == 1 else { throw Self.unclearFront }
        return (found[0], isCertain)
    }

    /// Looks for sheets and popovers without having the controller keep the
    /// look. Nil when it could not read the window, or `seconds` is too short.
    private func search(_ window: Root, maxNodes: Int, for seconds: Double) async throws -> SearchData.Export? {
        guard seconds >= Self.shortestRead else { return nil }
        do {
            let answer: SearchData = try await post("/accessibility/snapshot", [
                "scope": ["type": "root", "root_id": window.rootID], "view": "actionable", "retain": false,
                "roles": SearchData.roles, "max_nodes": maxNodes, "max_depth": Self.maximumDepth,
                "deadline_ms": Self.milliseconds(seconds),
            ], timeout: seconds + 1)
            return answer.export
        } catch is Failure {
            return nil
        } catch let error as URLError where error.code == .timedOut {
            return nil
        }
    }

    private static let dialogRoles = ["sheet", "popover"]
    /// The controller's own limits.
    private static let maximumNodes = 5000, maximumDepth = 100, shortestRead = 0.1, longestRead = 10.0

    private static func seconds(until end: ContinuousClock.Instant) -> Double {
        max((end - .now) / .seconds(1), 0.001)
    }

    private static func milliseconds(_ seconds: Double) -> Int {
        Int(min(max(seconds, shortestRead), longestRead) * 1000)
    }

    /// Reads all controls of a window, up to the controller's own limits.
    private func see(_ window: Root, until end: ContinuousClock.Instant) async throws -> Seen {
        let left = Self.seconds(until: end)
        let snapshot: SnapshotData = try await post("/accessibility/snapshot", [
            "scope": ["type": "root", "root_id": window.rootID], "view": "actionable", "retain": true,
            "max_nodes": Self.maximumNodes, "max_depth": Self.maximumDepth, "name_limit": 4096,
            // Some time stays for the pages below.
            "deadline_ms": Self.milliseconds(left * 0.8),
        ], timeout: left)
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
                        "state_id": state.header.stateID, "ref": top.ref, "depth": Self.maximumDepth, "max_nodes": 200,
                    ]
                    body["cursor"] = cursor
                    let answer: ExpandData = try await post(
                        "/accessibility/expand", body, timeout: Self.seconds(until: end)
                    )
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

    /// The sheets and popovers that hold no other one.
    private static func dialogs<Item: TreeItem>(in nodes: [Item]) -> [Item] {
        let found = nodes.filter { dialogRoles.contains($0.role) }
        return found.filter { node in
            !subtree(of: node, in: nodes).dropFirst().contains { dialogRoles.contains($0.role) }
        }
    }

    /// A control and everything in it. Parents come before their children.
    private static func subtree<Item: TreeItem>(of top: Item, in nodes: [Item]) -> [Item] {
        var ids: Set = [top.id]
        return nodes.filter { node in
            if let parent = node.parentID, ids.contains(parent) { ids.insert(node.id) }
            return ids.contains(node.id)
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

        let isText = RiskPolicy.entersText(action)
        switch action {
        case .press(let ref):
            return await submit(["action": "press", "target": ["ref": ref]], stateID: screen.stateID, view, isText: isText)
        case .setText(let ref, let text):
            guard let text = Self.typeable(text) else { return Self.controlCharacter }
            return await submit(
                ["action": "set_text", "target": ["ref": ref], "text": text], stateID: screen.stateID, view, isText: isText
            )
        case .click(let point):
            guard let target = Self.target(point) else { return .refused("That is not a point on the screen.") }
            return await submitWithScreenshot(["action": "click", "target": target], view, isText: isText)
        case .scroll(let point, let direction, let amount):
            guard let target = Self.target(point) else { return .refused("That is not a point on the screen.") }
            return await submitWithScreenshot(
                ["action": "scroll", "target": target, "direction": direction.rawValue, "amount": amount], view,
                isText: isText
            )
        case .key(let names):
            let keys = Self.controllerKeys(names)
            guard let first = keys.first else { return .refused("There is no key to press.") }
            let focused = ["focused": true]
            return await submitWithScreenshot(
                keys.count == 1
                    ? ["action": "key_press", "target": focused, "key": first]
                    : ["action": "hotkey", "target": focused, "keys": keys],
                view, isText: isText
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
                ["action": "type_text", "target": ["focused": true], "text": String(piece)], view, isText: true
            )
            if case .refused = outcome, !isFirst { return .unknown }
            guard outcome == .done else { return outcome }
        }
        return .done
    }

    private static let keyboardProtected = ActionOutcome.refused(
        "Nothing was typed: a password field, or another app, is protecting the keyboard. "
            + "The user may have to leave the password field, or that app."
    )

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

    /// The keys as `RiskPolicy` judged them and the approval showed them.
    ///
    /// The controller calls the Mac's delete key "backspace". Its "delete" is
    /// the one that deletes forwards.
    private static func controllerKeys(_ names: [String]) -> [String] {
        RiskPolicy.pressed(names).map { key in
            switch key {
            case "delete": "backspace"
            case "forward_delete": "delete"
            default: key
            }
        }
    }

    /// Clicks, keys and scrolling must refer to a screenshot, which is how the
    /// controller checks that the window has not moved or been covered.
    private func submitWithScreenshot(_ action: [String: Any], _ view: View, isText: Bool) async -> ActionOutcome {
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
        return await submit(action, stateID: shot.state.header.stateID, view, isText: isText)
    }

    /// Sends one action, once. `isText` if it puts text into a field.
    private func submit(_ action: [String: Any], stateID: String, _ view: View, isText: Bool) async -> ActionOutcome {
        let body: [String: Any] = [
            "state_id": stateID, "idempotency_key": UUID().uuidString,
            "deadline_ms": Int(Self.actionDeadline * 1000), "actions": [action],
        ]
        guard let request = try? makeRequest(
            "POST", "/actions", body: body, timeout: Self.actionDeadline + Self.answerMargin
        ) else { return .refused("The action could not be written down.") }

        // As late as possible, because the focus can move to a password field at
        // any time, also between two pieces of a text.
        if isText, await isKeyboardProtected() { return Self.keyboardProtected }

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

/// The answer to a read that the controller does not keep: the controls with
/// the roles asked for, and what they are in.
private struct SearchData: Decodable {
    struct Item: Decodable, TreeItem {
        let id: Int
        let parentID: Int?
        let role: String
        let states: [String]
        enum CodingKeys: String, CodingKey { case id = "node_index", parentID = "parent_index", role, states }
    }
    struct Counts: Decodable {
        let retainedNodes, filteredNodes, truncatedNodes: Int
        enum CodingKeys: String, CodingKey {
            case retainedNodes = "retained_nodes", filteredNodes = "filtered_nodes", truncatedNodes = "truncated_nodes"
        }
    }
    struct Truncation: Decodable { let truncated: Bool; let reason: String? }
    struct Export: Decodable {
        let outline: [Item]
        let counts: Counts
        let truncation: Truncation

        var isMinimized: Bool { outline.first { $0.parentID == nil }?.states.contains("minimized") ?? false }

        /// Whether no control was left out. A text that was cut does not matter.
        var isComplete: Bool {
            counts.truncatedNodes == 0 && (!truncation.truncated || truncation.reason == "field_limit")
                // The outline has a length limit of its own.
                && outline.count { SearchData.roles.contains($0.role) } == counts.retainedNodes - counts.filteredNodes
        }
    }
    static let roles = ["window", "sheet", "popover"]
    let export: Export
}

private protocol TreeItem {
    associatedtype ID: Hashable
    var id: ID { get }
    var parentID: ID? { get }
    var role: String { get }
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

private struct Node: Decodable, TreeItem {
    struct Field: Decodable {
        let status: String
        let value: String?
        var text: String { status == "present" ? value ?? "" : "" }
    }
    let ref: String
    let parentRef: String?
    let role: String
    /// The system's title.
    let name: Field
    let description: Field?
    let actions: Set<String>
    let bounds: Bounds?
    let protected: Bool
    let enabled, focused: Bool?
    enum CodingKeys: String, CodingKey {
        case ref, parentRef = "parent_ref", role, name, description, actions, bounds, protected, enabled, focused
    }

    var id: String { ref }
    var parentID: String? { parentRef }

    /// Address fields, and buttons with only an icon, often say what they are
    /// in the description alone.
    private var label: String {
        if RiskPolicy.isBlank(name.text), let text = description?.text, !RiskPolicy.isBlank(text) { return text }
        return name.text
    }

    var control: Control {
        Control(
            ref: ref, role: role, name: label, actions: actions,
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
