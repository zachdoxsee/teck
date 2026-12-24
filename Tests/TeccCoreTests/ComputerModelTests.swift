import Foundation
import Testing
@testable import TeccCore

struct ComputerModelTests {
    @Test func theModelIDsAreTheServicesOwn() {
        #expect(ComputerModelChoice.allCases.map(\.rawValue) == [
            "claude-opus-5-6", "claude-sonnet-5-6", "claude-haiku-5-5", "gemini-4-carbon", "gemini-helium"])
    }

    @Test(arguments: [
        (ComputerModelChoice.carbon, 24.0),  // 4 + 20
        (.helium, 9.0),  // 1.5 + 7.5
        (.opus, 24.0), (.sonnet, 12.0), (.haiku, 0.6),
    ])
    func costOfInputAndOutput(model: ComputerModelChoice, dollars: Double) {
        let cost = model.cost(of: ModelUsage(input: 1_000_000, cached: 0, output: 1_000_000))
        #expect(abs(cost - dollars) < 1e-9)
    }

    @Test(arguments: [(ComputerModelChoice.carbon, 0.0432), (.helium, 0.0162)])
    func cachedInputIsPartOfTheInputAndCheaper(model: ComputerModelChoice, dollars: Double) {
        // Carbon: 10,000 at $4, 1,000 at 20 cents and 150 at $20 per million.
        let cost = model.cost(of: ModelUsage(input: 11_000, cached: 1_000, output: 150))
        #expect(abs(cost - dollars) < 1e-9)
    }

    @Test func whatIsKeptForLaterCostsMoreWithClaude() {
        // 100 at $4, 1,000 at 20 cents and 10,000 at $5 per million.
        let usage = ModelUsage(input: 11_100, cached: 1_000, written: 10_000)
        #expect(abs(ComputerModelChoice.opus.cost(of: usage) - 0.0506) < 1e-9)
    }

    @Test func impossibleCountsNeverCostLessThanNothing() {
        #expect(ComputerModelChoice.carbon.cost(of: ModelUsage(input: 1, cached: 1_000, output: 0)) >= 0)
        #expect(ComputerModelChoice.carbon.cost(of: ModelUsage()) == 0)
    }

    @Test func everyErrorHasAPlainText() {
        let errors: [ComputerModelError] = [
            .closed, .outOfTurn, .keyRefused, .limitReached, .modelNotAvailable, .noConnection, .timedOut,
            .serviceFailed, .unreadableAnswer, .refused(""), .refused("why"), .notFinished,
        ]
        for error in errors {
            #expect(error.localizedDescription.hasSuffix("."))
            #expect(!error.localizedDescription.contains("ComputerModelError"))
        }
    }
}
