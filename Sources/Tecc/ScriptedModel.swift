import Foundation
import Synchronization
import TeccCore

/// Stands in for Gemini in the self-test: asks for the given calls, one in each
/// answer, but for nothing more once one did not work or the target is not
/// there. Nothing leaves the Mac.
final class ScriptedModel: ComputerModel {
    typealias Call = (name: String, arguments: [String: any Sendable])
    private struct State {
        var calls: [Call]
        var problem: String?
    }

    private let state: Mutex<State>
    private let isTargetThere: @Sendable () async -> Bool

    /// `isTargetThere` is asked just before each call.
    init(_ calls: [Call] = [], isTargetThere: @escaping @Sendable () async -> Bool = { true }) {
        state = Mutex(State(calls: calls))
        self.isTargetThere = isTargetThere
    }

    /// The first call that did not work, and why.
    var problem: String? { state.withLock { $0.problem } }

    func begin(_ request: String, picture: ModelPicture) async throws -> ModelTurn { await next() }

    func reply(_ results: [CallResult], picture: ModelPicture) async throws -> ModelTurn {
        if let failed = results.first(where: \.isError) { note("\(failed.name): \(failed.text)") }
        return await next()
    }

    func close() async {}

    private func note(_ problem: String) {
        state.withLock { $0.problem = $0.problem ?? problem }
    }

    private func next() async -> ModelTurn {
        let hasMore = state.withLock { !$0.calls.isEmpty && $0.problem == nil }
        if hasMore, !(await isTargetThere()) { note("the target was not where it should be") }
        let next = state.withLock { $0.calls.isEmpty || $0.problem != nil ? nil : $0.calls.removeFirst() }
        guard let next, let arguments = try? JSONSerialization.data(withJSONObject: next.arguments) else {
            return ModelTurn(text: "That was all.", calls: [], usage: ModelUsage(input: 0, cached: 0, output: 0))
        }
        let call = ModelCall(id: UUID().uuidString, name: next.name, arguments: arguments, confirm: nil)
        return ModelTurn(text: "", calls: [call], usage: ModelUsage(input: 0, cached: 0, output: 0))
    }
}
