import Foundation

/// The card that shows what will happen, with Allow and Cancel.
@MainActor
public protocol ApprovalCard: AnyObject {
    /// False if it could not be shown. Only the first answer counts.
    func show(_ summary: String, answer: @escaping @MainActor (Bool) -> Void) -> Bool
    func close()
}

/// Which clicks on the card count. Times are system uptimes.
public enum ApprovalClick {
    /// So that a click meant for something else cannot answer.
    static let delay: TimeInterval = 0.5

    /// `pressed` is when the mouse button went down.
    public static func isInTime(pressed: TimeInterval, shown: TimeInterval) -> Bool { pressed - shown >= delay }

    /// Why a click does not count, for the user. Nil if it does. Without
    /// `sourcePIDs`, as for Cancel, it does not matter who clicked.
    public static func hint(pressed: TimeInterval, shown: TimeInterval, sourcePIDs: [Int64]?) -> String? {
        if let sourcePIDs, sourcePIDs.isEmpty || !sourcePIDs.allSatisfy({ $0 == 0 }) {
            return "That click did not come from a mouse or trackpad, so it did not count."
        }
        return isInTime(pressed: pressed, shown: shown)
            ? nil : "That click came too early, so it did not count. Click again."
    }

    /// `sourcePIDs` are those of the press and the release. 0 means hardware.
    public static func allows(pressed: TimeInterval, shown: TimeInterval, sourcePIDs: [Int64]) -> Bool {
        hint(pressed: pressed, shown: shown, sourcePIDs: sourcePIDs) == nil
    }
}

/// Asks the user, one question at a time.
@MainActor
public final class ApprovalFlow {
    static let longestRest: TimeInterval = 5

    private let card: any ApprovalCard
    private let latch: StopLatch
    private let takeover: Takeover
    private let now: () -> TimeInterval
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private var isAsking = false

    public convenience init(card: any ApprovalCard, latch: StopLatch, takeover: Takeover) {
        self.init(card: card, latch: latch, takeover: takeover, now: { ProcessInfo.processInfo.systemUptime }) {
            try await Task.sleep(for: .seconds($0))
        }
    }

    init(
        card: any ApprovalCard, latch: StopLatch, takeover: Takeover,
        now: @escaping () -> TimeInterval, sleep: @escaping @Sendable (TimeInterval) async throws -> Void
    ) {
        self.card = card
        self.latch = latch
        self.takeover = takeover
        self.now = now
        self.sleep = sleep
    }

    /// True only for Allow. False on Cancel, a stop, the end of the task, while
    /// the user has the Mac, and when the card cannot be shown or the mouse
    /// does not come to rest.
    ///
    /// Until this returns, moving the mouse is not taking over. It returns
    /// an answer only once the mouse has been still for a moment, and from then
    /// on movement counts again.
    public func approve(_ summary: String) async -> Bool {
        let stops = latch.stopCount
        func mayGoOn() -> Bool { !latch.isStopped && latch.stopCount == stops && !Task.isCancelled }
        guard !isAsking, mayGoOn(), takeover.asks() else { return false }
        isAsking = true
        // However this ends, movement counts again.
        defer {
            takeover.stopsAsking()
            isAsking = false
        }
        guard let allowed = await answer(to: summary) else { return false }
        takeover.isAnswered()
        guard await mouseRests(), mayGoOn() else { return false }
        return allowed
    }

    /// Nil when there will be no answer.
    private func answer(to summary: String) async -> Bool? {
        let (answers, reply) = AsyncStream.makeStream(of: Bool?.self)
        let stops = latch.nextStop()
        let watch = Task {
            for await _ in stops { reply.yield(nil) }
        }
        defer {
            watch.cancel()
            card.close()
        }
        guard card.show(summary, answer: { reply.yield($0) }) else { return nil }
        for await answer in answers { return answer }
        return nil
    }

    /// Waits until the mouse is still, from when on it counts again.
    private func mouseRests() async -> Bool {
        let end = now() + Self.longestRest
        while let wait = takeover.stopsAskingIfStill(at: now()) {
            let left = end - now()
            guard left > 0, !Task.isCancelled else { return false }
            if await latch.waitForStop(orEndOf: { [sleep] in try await sleep(max(0.01, min(wait, left))) }) { return false }
        }
        return true
    }
}
