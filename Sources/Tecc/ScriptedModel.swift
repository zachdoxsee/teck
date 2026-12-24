import Foundation
import Synchronization
import TeccCore

/// Stands in for Gemini in the self-test: asks for the given calls, one after
/// the other, but for nothing more once a look shows another window than the
/// target's. Nothing leaves the Mac.
final class ScriptedModel: LiveModel {
    private struct State {
        var calls: [(name: String, arguments: [String: any Sendable])]
        var hasFrame = false, hasRequest = false
        var problem: String?
    }

    let events: AsyncStream<ModelEvent>
    private let say: AsyncStream<ModelEvent>.Continuation
    private let state: Mutex<State>

    private let app, window: String

    /// `app` and `window` are the names that every look has to show.
    init(_ calls: [(name: String, arguments: [String: any Sendable])], app: String, window: String) {
        (self.app, self.window) = (app, window)
        (events, say) = AsyncStream.makeStream(of: ModelEvent.self)
        state = Mutex(State(calls: calls))
    }

    /// The first call that did not work, and why.
    var problem: String? { state.withLock { $0.problem } }

    func connect() async throws {}

    func send(text: String) async throws {
        begin { $0.hasRequest = true }
    }

    /// Points refer to a frame, so nothing is asked for before the first one.
    func send(frame jpeg: Data) async throws {
        begin { $0.hasFrame = true }
    }

    func send(result: String, isError: Bool, for call: ToolCall) async throws {
        let problem: String? = if isError {
            "\(call.name): \(result)"
        } else if call.name == "look", !SelfTestChecks.isLook(result, atWindow: window, of: app) {
            "the look was not at the self-test's window"
        } else {
            nil
        }
        if let problem { state.withLock { $0.problem = $0.problem ?? problem } }
        goOn()
    }

    func close() async { say.finish() }

    private func begin(_ change: (inout State) -> Void) {
        let isReady = state.withLock { state in
            let wasReady = state.hasFrame && state.hasRequest
            change(&state)
            return !wasReady && state.hasFrame && state.hasRequest
        }
        if isReady { goOn() }
    }

    private func goOn() {
        // After a problem, nothing else is tried.
        let next = state.withLock { $0.calls.isEmpty || $0.problem != nil ? nil : $0.calls.removeFirst() }
        if let next, let arguments = try? JSONSerialization.data(withJSONObject: next.arguments) {
            say.yield(.toolCall(ToolCall(id: UUID().uuidString, name: next.name, arguments: arguments)))
        } else {
            say.yield(.text("That was all."))
        }
        say.yield(.idle)
    }
}
