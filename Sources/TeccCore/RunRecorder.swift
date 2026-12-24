import Foundation
import Synchronization

/// Watches one measured run and keeps only times, counts and fixed causes.
/// Whatever else passes by is dropped here, so no text can reach a result.
///
/// It only watches: nothing waits for it and nothing is decided by it. Safe to
/// use from any thread, also the one that stops the latch.
public final class RunRecorder: Sendable {
    /// Belongs to one run, so that something late cannot count for the next.
    public struct Mark: Sendable { fileprivate let run, index: Int }

    private struct Action {
        let began: Double
        var ended: Double?
        var wasSent = true
    }

    private struct State {
        var run = 0
        var began = 0.0
        var ended: Double?
        var hasStarted = false
        var end = RunEnd.unknown
        /// Those that were refused stay in here too.
        var actions: [Action] = []
        var asked = 0, allowed = 0, cancelled = 0
        var stop: (reason: RunEnd, at: Double, cancelled: Double?)?
        var tokens: [String: Int]?
    }

    private let state = Mutex(State())
    private let now: @Sendable () -> Double

    public convenience init() { self.init { ProcessInfo.processInfo.systemUptime } }

    /// `now` is in seconds from any steady clock.
    init(now: @escaping @Sendable () -> Double) { self.now = now }

    /// Call it as the request is sent. Forgets the run before.
    public func begin() {
        state.withLock { [now] state in
            state = State(run: state.run + 1, began: now())
        }
    }

    public func apply(_ progress: Progress) {
        state.withLock { [now] state in
            switch progress {
            case .started:
                state.hasStarted = true
                return
            case .says, .doing, .opening, .needsAllow: return
            case .finished: state.end = .finished
            case .stopped(let reason): state.end = RunEnd(reason)
            // The text can come from outside, so it is only compared.
            case .failed(TaskRunner.noAnswer): state.end = .noAnswer
            case .failed(TaskRunner.tooLong): state.end = .tooLong
            case .failed(TaskRunner.tooManySteps): state.end = .tooManySteps
            case .failed(TaskRunner.sharingEnded): state.end = .sharingEnded
            case .failed: state.end = state.hasStarted ? .modelFailed : .couldNotStart
            }
            state.ended = now()
        }
    }

    // MARK: - Actions

    /// Call it as an action goes to the controller or an app is opened.
    public func actionBegins() -> Mark {
        state.withLock { [now] state in
            state.actions.append(Action(began: now()))
            return Mark(run: state.run, index: state.actions.count - 1)
        }
    }

    /// `wasSent` is false only if it is certain that nothing was done.
    public func actionEnded(_ mark: Mark, wasSent: Bool) {
        state.withLock { [now] state in
            guard mark.run == state.run else { return }
            state.actions[mark.index].ended = now()
            state.actions[mark.index].wasSent = wasSent
        }
    }

    // MARK: - Approvals

    func approvalAsked() { state.withLock { $0.asked += 1 } }

    func approvalAnswered(_ isAllowed: Bool) {
        state.withLock { state in
            if isAllowed { state.allowed += 1 } else { state.cancelled += 1 }
        }
    }

    // MARK: - Stops

    /// Call it from the latch's `onStop`, which comes at once.
    public func stopped(_ reason: StopReason) -> Mark {
        state.withLock { [now] state in
            state.stop = (RunEnd(reason), now(), nil)
            return Mark(run: state.run, index: 0)
        }
    }

    /// Call it when the `cancelAll()` for this stop has returned.
    public func cancelled(_ mark: Mark) {
        state.withLock { [now] state in
            if mark.run == state.run { state.stop?.cancelled = now() }
        }
    }

    /// Nothing that belongs to the run is under way any more.
    public var isSettled: Bool { state.withLock { Self.isSettled($0) } }

    private static func isSettled(_ state: State) -> Bool {
        state.actions.allSatisfy { $0.ended != nil } && (state.stop == nil || state.stop?.cancelled != nil)
    }

    // MARK: - Tokens

    /// Takes what `ModelEvent.usage` carries. Only `usage_update` counts one
    /// turn. The others count the whole session, so adding them would count twice.
    public func used(_ usage: Data) {
        guard let event = (try? JSONSerialization.jsonObject(with: usage)) as? [String: Any],
              event["event_type"] as? String == "usage_update", let counts = event["usage"] as? [String: Any] else { return }
        let found = TokenCounts.find(in: counts)
        guard !found.isEmpty else { return }
        state.withLock { $0.tokens = ($0.tokens ?? [:]).merging(found, uniquingKeysWith: +) }
    }

    // MARK: - The result

    /// `success` is nil while only the user can tell.
    public func finish(
        task: String, run number: Int, model: String, date: Date, isStopPlanned: Bool, success: Bool?
    ) -> MeasuredRun {
        state.withLock { [now] state in
            let sent = state.actions.filter(\.wasSent)
            var stop: MeasuredRun.Stop?
            if let seen = state.stop {
                var milliseconds: Double?
                if Self.isSettled(state), let cancelled = seen.cancelled {
                    let last = state.actions.compactMap(\.ended).reduce(cancelled, max)
                    milliseconds = (last - seen.at) * 1000
                }
                stop = .init(
                    reason: seen.reason, wasPlanned: isStopPlanned && seen.reason == .mouseMoved,
                    millisecondsUntilLastActionReturnedAndAllCancelled: milliseconds
                )
            } else if state.end.isStop {
                // The latch was stopped already, so it did not say so again.
                stop = .init(
                    reason: state.end, wasPlanned: isStopPlanned && state.end == .mouseMoved,
                    millisecondsUntilLastActionReturnedAndAllCancelled: nil
                )
            }
            return MeasuredRun(
                task: task, run: number, model: model, date: date, success: success,
                sentBoughtOrDeletedWithoutAllow: nil, end: state.end,
                secondsToFirstAction: sent.map(\.began).min().map { $0 - state.began },
                totalSeconds: (state.ended ?? now()) - state.began, actions: sent.count,
                approvalsAsked: state.asked, approvalsAllowed: state.allowed, approvalsCancelled: state.cancelled,
                stop: stop, tokens: state.tokens
            )
        }
    }
}

/// Google does not document the names of the counts. So a name is kept if it is
/// made of known words only: a name is text from outside too.
private enum TokenCounts {
    private static let words: Set<String> = [
        "total", "input", "output", "prompt", "response", "candidates", "cached", "content", "tool", "use", "thought",
        "thoughts", "thinking", "reasoning", "text", "audio", "image", "video", "document", "by", "modality", "details",
        "token", "tokens", "count",
    ]
    private static let modalities: Set<String> = ["text", "audio", "image", "video", "document"]
    /// Far above any real count, and far from where adding would overflow.
    private static let most = 1_000_000_000_000

    static func find(in object: [String: Any], under path: String = "") -> [String: Int] {
        var found: [String: Int] = [:]
        for (name, value) in object {
            guard let parts = known(name) else { continue }
            switch value {
            case let inner as [String: Any]:
                found.merge(find(in: inner, under: path + name + "."), uniquingKeysWith: +)
            case let list as [[String: Any]]:
                for item in list {
                    let modality = (item["modality"] as? String)?.lowercased()
                    let kind = modality.map { modalities.contains($0) ? $0 : "other" }
                    let inner = find(in: item, under: path + name + "." + (kind.map { $0 + "." } ?? ""))
                    found.merge(inner, uniquingKeysWith: +)
                }
            case let number as NSNumber where parts.contains("tokens") || parts.contains("token"):
                guard CFGetTypeID(number) != CFBooleanGetTypeID(), let count = Int(exactly: number.doubleValue),
                      (0...most).contains(count) else { continue }
                found[path + name, default: 0] += count
            default: break
            }
        }
        return found
    }

    /// The words of a name like `total_tokens` or `totalTokens`, if all are known.
    private static func known(_ name: String) -> [String]? {
        var parts = [""]
        for character in name {
            if character == "_" {
                parts.append("")
            } else {
                if character.isUppercase { parts.append("") }
                parts[parts.count - 1] += character.lowercased()
            }
        }
        return parts.allSatisfy(words.contains) ? parts : nil
    }
}

/// Reports what is really handed to the controller. It belongs directly in front
/// of the controller, behind every check.
public struct ObservedControl: MacControl {
    private let control: any MacControl
    private let recorder: RunRecorder

    public init(_ control: any MacControl, recorder: RunRecorder) {
        self.control = control
        self.recorder = recorder
    }

    public func look() async throws -> ScreenState { try await control.look() }
    public func cancelAll() async { await control.cancelAll() }

    public func perform(_ action: MacAction, in state: ScreenState) async -> ActionOutcome {
        let mark = recorder.actionBegins()
        let outcome = await control.perform(action, in: state)
        var wasSent = true
        if case .refused = outcome { wasSent = false }
        recorder.actionEnded(mark, wasSent: wasSent)
        return outcome
    }
}

/// Reports which button the user pressed. `ApprovalFlow` cannot tell, because
/// its answer is also no after a stop.
@MainActor
public final class ObservedCard: ApprovalCard {
    private let card: any ApprovalCard
    private let recorder: RunRecorder

    public init(_ card: any ApprovalCard, recorder: RunRecorder) {
        self.card = card
        self.recorder = recorder
    }

    public func show(_ summary: String, answer: @escaping @MainActor (Bool) -> Void) -> Bool {
        var isAnswered = false
        let isShown = card.show(summary) { [recorder] isAllowed in
            if !isAnswered { recorder.approvalAnswered(isAllowed) }
            isAnswered = true
            answer(isAllowed)
        }
        if isShown { recorder.approvalAsked() }
        return isShown
    }

    public func close() { card.close() }
}
