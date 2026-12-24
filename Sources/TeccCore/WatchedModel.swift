/// Tells the user when an answer takes unusually long, so that Tecc does not
/// look as if it hangs.
public struct WatchedModel: ComputerModel {
    static let patience = Duration.seconds(6)

    private let model: any ComputerModel
    private let clock: any Clock<Duration>
    private let onSlow: @Sendable () async -> Void

    public init(_ model: any ComputerModel, onSlow: @escaping @Sendable () async -> Void) {
        self.init(model, clock: ContinuousClock(), onSlow: onSlow)
    }

    init(_ model: any ComputerModel, clock: any Clock<Duration>, onSlow: @escaping @Sendable () async -> Void) {
        (self.model, self.clock, self.onSlow) = (model, clock, onSlow)
    }

    public func begin(_ request: String, picture: ModelPicture) async throws -> ModelTurn {
        try await watch { try await model.begin(request, picture: picture) }
    }

    public func reply(_ results: [CallResult], picture: ModelPicture) async throws -> ModelTurn {
        try await watch { try await model.reply(results, picture: picture) }
    }

    public func close() async { await model.close() }

    private func watch(_ ask: () async throws -> ModelTurn) async throws -> ModelTurn {
        let timer = Task { [clock, onSlow] in
            guard (try? await clock.sleep(for: Self.patience)) != nil, !Task.isCancelled else { return }
            await onSlow()
        }
        do {
            let turn = try await ask()
            timer.cancel()
            // The news must not come after what Tecc does next.
            await timer.value
            return turn
        } catch {
            timer.cancel()
            throw error
        }
    }
}
