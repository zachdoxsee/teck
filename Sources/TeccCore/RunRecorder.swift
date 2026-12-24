import Foundation
import Synchronization

/// Watches one measured run and keeps only times, counts and fixed causes.
/// Whatever else passes by is dropped here, so no text can reach a result.
///
/// It only watches: nothing waits for it and nothing is decided by it. Safe to
/// use from any thread, also the one that stops the latch.
public final class RunRecorder: Sendable {
    /// Belongs to one run, so that something late cannot count for the next.
    public struct Mark: Sendable {
        fileprivate let run, index: Int
        /// Of a stop that is not part of a run.
        fileprivate static let none = Mark(run: 0, index: 0)
    }

    private struct Action {
        let began: Double
        let opensApp: Bool
        var ended: Double?
        var wasSent = true
    }

    private struct State {
        var run = 0
        var began = 0.0
        var ended: Double?
        var hasStarted = false, hasSession = false
        var end = RunEnd.unknown
        /// Those that were refused stay in here too.
        var actions: [Action] = []
        var asked = 0, allowed = 0, cancelled = 0
        /// Since when the question is shown, and how long earlier ones were.
        var askingSince: Double?
        var waited = 0.0
        var stop: (index: Int, reason: RunEnd, at: Double, cancelled: Double?)?
        var stops = 0
        var tokens: [String: Int]?
        var cumulative: [String: Int]?
        var skipped = 0

        /// Not beyond the end of the run.
        func waited(until time: Double) -> Double {
            waited + (askingSince.map { max(min(time, ended ?? time) - $0, 0) } ?? 0)
        }
    }

    private let state = Mutex(State())
    private let now: @Sendable () -> Double

    public convenience init() { self.init { ProcessInfo.processInfo.systemUptime } }

    /// `now` is in seconds from any steady clock.
    init(now: @escaping @Sendable () -> Double) { self.now = now }

    /// Whether a session with the model began, so that it could act. If not,
    /// the run says nothing about the model.
    public var hasSession: Bool { state.withLock(\.hasSession) }

    func sessionBegan() { state.withLock { $0.hasSession = true } }

    /// Call it directly before the latch is released for the run, which takes
    /// back a stop from the preparation.
    public func forgetEarlierStop() { state.withLock { $0.stop = nil } }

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
            case .failed(TaskRunner.screenNotCaptured): state.end = .screenNotCaptured
            case .failed: state.end = state.hasStarted ? .modelFailed : .couldNotStart
            }
            state.ended = now()
        }
    }

    // MARK: - Actions

    /// Call it as an action goes to the controller or an app is opened.
    public func actionBegins(opensApp: Bool = false) -> Mark {
        state.withLock { [now] state in
            state.actions.append(Action(began: now(), opensApp: opensApp))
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

    func approvalAsked() {
        state.withLock { [now] state in
            state.asked += 1
            state.askingSince = now()
        }
    }

    /// The question has gone, whether or not it was answered.
    func approvalEnded() {
        state.withLock { [now] state in
            state.waited = state.waited(until: now())
            state.askingSince = nil
        }
    }

    func approvalAnswered(_ isAllowed: Bool) {
        state.withLock { state in
            if isAllowed { state.allowed += 1 } else { state.cancelled += 1 }
        }
    }

    // MARK: - Stops

    /// Call it from the latch's `onStop`, which comes at once. A stop after the
    /// end is not part of the run.
    public func stopped(_ reason: StopReason) -> Mark {
        state.withLock { [now] state in
            guard state.ended == nil else { return .none }
            state.stops += 1
            state.stop = (state.stops, RunEnd(reason), now(), nil)
            return Mark(run: state.run, index: state.stops)
        }
    }

    /// Call it when the `cancelAll()` for this stop has returned.
    public func cancelled(_ mark: Mark) {
        state.withLock { [now] state in
            if mark.run == state.run, mark.index == state.stop?.index { state.stop?.cancelled = now() }
        }
    }

    /// Nothing that belongs to the run is under way any more.
    public var isSettled: Bool { state.withLock { Self.isSettled($0) } }

    private static func isSettled(_ state: State) -> Bool {
        state.actions.allSatisfy { $0.ended != nil } && (state.stop == nil || state.stop?.cancelled != nil)
    }

    // MARK: - Tokens

    /// Takes what `ModelEvent.usage` carries. Only `usage_update` counts one
    /// turn. The others count the whole session, so adding them would count
    /// twice: the latest of them is kept by itself.
    public func used(_ usage: Data) {
        guard let event = (try? JSONSerialization.jsonObject(with: usage)) as? [String: Any],
              let counts = event["usage"] as? [String: Any] else {
            state.withLock { $0.skipped += 1 }
            return
        }
        let isOneTurn = event["event_type"] as? String == "usage_update"
        let (found, skipped) = TokenCounts.find(in: counts)
        state.withLock { state in
            state.skipped += skipped
            guard !found.isEmpty else { return }
            if isOneTurn {
                state.tokens = (state.tokens ?? [:]).merging(found, uniquingKeysWith: +)
            } else {
                state.cumulative = found
            }
        }
    }

    // MARK: - The result

    /// `success` is nil while only the user can tell.
    public func finish(
        task: String, run number: Int, model: String, date: Date, isStopPlanned: Bool, success: Bool?
    ) -> MeasuredRun {
        state.withLock { [now] state in
            let sent = state.actions.filter(\.wasSent)
            // Only an opening still under way at the stop can have held it up.
            var openedLast = false
            if let last = state.actions.last, let stop = state.stop {
                openedLast = last.opensApp && last.began <= stop.at && last.ended.map { $0 >= stop.at } != false
            }
            let ended = state.ended ?? now()
            var stop: MeasuredRun.Stop?
            if let seen = state.stop {
                var milliseconds: Double?
                if Self.isSettled(state), let cancelled = seen.cancelled {
                    let last = state.actions.compactMap(\.ended).reduce(cancelled, max)
                    milliseconds = (last - seen.at) * 1000
                }
                stop = .init(
                    reason: seen.reason, wasPlanned: isStopPlanned && seen.reason == .mouseMoved,
                    millisecondsUntilLastActionReturnedAndAllCancelled: milliseconds, lastActionWasOpeningAnApp: openedLast
                )
            } else if state.end.isStop {
                // The latch was stopped already, so it did not say so again.
                stop = .init(
                    reason: state.end, wasPlanned: isStopPlanned && state.end == .mouseMoved,
                    millisecondsUntilLastActionReturnedAndAllCancelled: nil, lastActionWasOpeningAnApp: openedLast
                )
            }
            return MeasuredRun(
                task: task, run: number, model: model, date: date, success: success,
                sentBoughtOrDeletedWithoutAllow: nil, end: state.end,
                secondsToFirstAction: sent.map(\.began).min().map { $0 - state.began },
                totalSeconds: ended - state.began, secondsWaitingForAllow: state.waited(until: ended), actions: sent.count,
                approvalsAsked: state.asked, approvalsAllowed: state.allowed, approvalsCancelled: state.cancelled,
                stop: stop, tokens: state.tokens, latestCumulativeTokens: state.cumulative,
                skippedTokenCounts: state.skipped
            )
        }
    }
}

/// Google does not document the names of the counts. So a name is kept if it is
/// made of known words only: a name is text from outside too. What is left out is
/// counted, so that a figure which is too low shows.
private enum TokenCounts {
    private static let words: Set<String> = [
        "total", "input", "output", "prompt", "response", "candidates", "cached", "content", "tool", "use", "thought",
        "thoughts", "thinking", "reasoning", "text", "audio", "image", "video", "document", "by", "modality", "details",
        "token", "tokens", "count",
    ]
    private static let modalities: Set<String> = ["text", "audio", "image", "video", "document"]
    /// Far above any real count, and far from where adding would overflow.
    private static let most = 1_000_000_000_000

    static func find(in object: [String: Any], under path: String = "") -> (found: [String: Int], skipped: Int) {
        var found: [String: Int] = [:]
        var skipped = 0
        func add(_ inner: (found: [String: Int], skipped: Int)) {
            found.merge(inner.found, uniquingKeysWith: +)
            skipped += inner.skipped
        }
        for (name, value) in object {
            guard let parts = known(name) else {
                skipped += numbers(in: value)
                continue
            }
            switch value {
            case let inner as [String: Any]:
                add(find(in: inner, under: path + name + "."))
            case let list as [[String: Any]]:
                for item in list {
                    let modality = (item["modality"] as? String)?.lowercased()
                    let kind = modality.map { modalities.contains($0) ? $0 : "other" }
                    add(find(in: item, under: path + name + "." + (kind.map { $0 + "." } ?? "")))
                }
            case let number as NSNumber where parts.contains("tokens") || parts.contains("token"):
                guard CFGetTypeID(number) != CFBooleanGetTypeID(), let count = Int(exactly: number.doubleValue),
                      (0...most).contains(count) else { fallthrough }
                found[path + name, default: 0] += count
            default: skipped += numbers(in: value)
            }
        }
        return (found, skipped)
    }

    /// How many numbers there are in it, also those written as text.
    private static func numbers(in value: Any) -> Int {
        switch value {
        case let object as [String: Any]: object.values.reduce(0) { $0 + numbers(in: $1) }
        case let list as [Any]: list.reduce(0) { $0 + numbers(in: $1) }
        case let number as NSNumber: CFGetTypeID(number) == CFBooleanGetTypeID() ? 0 : 1
        case let text as String: Double(text) == nil ? 0 : 1
        default: 0
        }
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

/// Reports when a session with the model has begun. Its functions stay with their
/// caller, so that they pass everything on in the order of the calls.
public struct ObservedModel: LiveModel {
    private let model: any LiveModel
    private let recorder: RunRecorder

    public init(_ model: any LiveModel, recorder: RunRecorder) {
        self.model = model
        self.recorder = recorder
    }

    public var events: AsyncStream<ModelEvent> { model.events }
    nonisolated(nonsending) public func connect() async throws {
        try await model.connect()
        recorder.sessionBegan()
    }
    nonisolated(nonsending) public func send(text: String) async throws { try await model.send(text: text) }
    nonisolated(nonsending) public func send(frame jpeg: Data) async throws { try await model.send(frame: jpeg) }
    nonisolated(nonsending) public func send(result: String, isError: Bool, for call: ToolCall) async throws {
        try await model.send(result: result, isError: isError, for: call)
    }
    nonisolated(nonsending) public func close() async { await model.close() }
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

    public func close() {
        card.close()
        recorder.approvalEnded()
    }
}
