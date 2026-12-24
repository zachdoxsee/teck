import Foundation
import Synchronization
import Testing
@testable import TeccCore

private struct TestModel: ComputerModel {
    let wait: Duration
    func begin(_ request: String, picture: ModelPicture) async throws -> ModelTurn {
        try await Task.sleep(for: wait)
        return ModelTurn(text: request, calls: [], usage: ModelUsage())
    }
    func reply(_ results: [CallResult], picture: ModelPicture) async throws -> ModelTurn {
        throw ComputerModelError.timedOut
    }
    func close() async {}
}

/// Its patience ends at once, or never.
private struct TestClock: Clock {
    let isOver: Bool
    var now: ContinuousClock.Instant { .now }
    var minimumResolution: Duration { .zero }
    func sleep(until deadline: ContinuousClock.Instant, tolerance: Duration?) async throws {
        if !isOver { try await Task.sleep(for: .seconds(3600)) }
    }
}

struct WatchedModelTests {
    private let picture = ModelPicture(jpeg: Data())

    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func onlyASlowAnswerIsNews(isSlow: Bool) async throws {
        let news = Mutex(0)
        let model = WatchedModel(TestModel(wait: .milliseconds(isSlow ? 300 : 0)), clock: TestClock(isOver: isSlow)) {
            news.withLock { $0 += 1 }
        }
        #expect(try await model.begin("Hi", picture: picture).text == "Hi")
        #expect(news.withLock { $0 } == (isSlow ? 1 : 0))
    }

    @Test(.timeLimit(.minutes(1))) func aFailurePassesThrough() async {
        let model = WatchedModel(TestModel(wait: .zero), clock: TestClock(isOver: false)) {}
        await #expect(throws: ComputerModelError.timedOut) { try await model.reply([], picture: picture) }
    }
}
