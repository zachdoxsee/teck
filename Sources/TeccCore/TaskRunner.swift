import CoreGraphics
import Foundation

public enum Progress: Sendable, Equatable {
    /// The request was sent to the model.
    case started
    /// A piece of what the model says. Untrusted: show it as plain text.
    case says(String)
    /// The answer to a question of the user. Untrusted, too. `finished` follows.
    case answers(String)
    /// What Tecc does next. Can hold the model's own words, so show it as plain text.
    case doing(String)
    /// An app is being opened. Its name is made safe to show and in quotation marks.
    case opening(String)
    /// Not sent by `TaskRunner`: the gate asks through `UserPrompts`.
    case needsAllow(String)
    // One of these comes last.
    case stopped(StopReason), finished, failed(String)

    var isEnd: Bool {
        switch self {
        case .stopped, .finished, .failed: true
        case .started, .says, .answers, .doing, .opening, .needsAllow: false
        }
    }
}

public protocol ScreenSharing: Sendable {
    /// Begins sharing. Has to give up soon after its task is cancelled:
    /// `stop()` waits up to 5 seconds for that.
    func start() async throws
    /// The screen as it is now, as JPEG, once nothing moves on it. Fails if the
    /// screen cannot be captured.
    func picture() async throws -> Data
    /// From thousandths of the latest picture's width and height. Nil for a
    /// point that is not shared.
    func desktopPoint(x: Int, y: Int) async -> CGPoint?
    /// Also called when sharing did not begin. Called while `start()` still
    /// runs if that takes too long to give up, and again if it then succeeds.
    func stop() async
}

/// Carries out one request: shows the model the screen, passes the steps it
/// asks for to the gate, one at a time, and shows it what came of them. That
/// goes on until the model asks for nothing more or answers a question, the
/// user stops it or something fails.
///
/// For one run only, with a `ComputerModel` of its own.
public actor TaskRunner {
    private struct Answer {
        let text: String
        var isError = true
        var acknowledged = false
    }
    private struct Refusal: Error { let message: String }

    private static let mostSteps = 80
    private static let longestRun = Duration.seconds(600)
    /// How long sharing that is still starting may take to give up.
    private static let givingUp = Duration.seconds(5)
    // Compared by `RunRecorder`, which keeps no text.
    static let noAnswer = "There was no answer for 60 seconds."
    static let tooLong = "The task was not finished after 10 minutes."
    static let tooManySteps = "The task was not finished after \(mostSteps) steps."
    static let sharingEnded = "Screen sharing ended."
    static let screenNotCaptured = "The screen could not be captured. Check that Tecc is turned on in System Settings, "
        + "Privacy & Security, Screen & System Audio Recording. If it is, quit and reopen Tecc."
    // For the model.
    static let interrupted = "The user moved the mouse, so this may be done only in part. Look at the new picture."
    static let outOfDate = "Not done: the user used the Mac since the last picture. Look at the new picture."
    static let notDone = "Not done, because the step before it did not work."
    static let afterQuestion = "Not done: the user was asked something, so the screen may have changed. Look at the new picture."
    private static let unknown = "It is not known whether this happened. Look at the new picture before doing anything else."

    private let model: any ComputerModel
    private let gate: ActionGate
    private let latch: StopLatch
    private let takeover: Takeover
    private let screen: any ScreenSharing
    private let openApp: @Sendable (String) async -> Bool
    private let typingApp: @Sendable () async -> String?
    private let onUsage: @Sendable (ModelUsage) -> Void
    /// Time since this runner was made.
    private let now: @Sendable () -> Duration
    private let sleep: @Sendable (_ until: Duration) async throws -> Void

    private var progress: AsyncStream<Progress>.Continuation?
    private var isOver = false
    /// The latch's count when the run began. A higher one means that this run
    /// was stopped, even if the user has resumed since.
    private var stopsBefore = 0
    private var tasks: [Task<Void, Never>] = []
    private var sharing: Task<Void, any Error>?
    private var isSharingStopped = false
    private var stepCount = 0
    /// How often the user had taken the Mac when the model's picture was taken.
    private var takeoversBefore = 0

    // The time the user takes to answer does not count for the limit.
    private var asked = Duration.zero
    private var askedSince: Duration?
    private var questionCount = 0

    /// `openApp` opens an app by name, or brings it to the front. False if it
    /// did not, also because the app is excluded: only the closure can tell.
    /// `typingApp` is the bundle ID of the app that has the keyboard, nil if
    /// that is not known. `onUsage` is called for each answer of the model.
    public init(
        model: any ComputerModel, gate: ActionGate, latch: StopLatch, takeover: Takeover, screen: any ScreenSharing,
        openApp: @escaping @Sendable (String) async -> Bool, typingApp: @escaping @Sendable () async -> String?,
        onUsage: @escaping @Sendable (ModelUsage) -> Void = { _ in }
    ) {
        self.init(
            model: model, gate: gate, latch: latch, takeover: takeover, screen: screen, openApp: openApp,
            typingApp: typingApp, onUsage: onUsage, clock: ContinuousClock()
        )
    }

    init<C: Clock>(
        model: any ComputerModel, gate: ActionGate, latch: StopLatch, takeover: Takeover, screen: any ScreenSharing,
        openApp: @escaping @Sendable (String) async -> Bool, typingApp: @escaping @Sendable () async -> String?,
        onUsage: @escaping @Sendable (ModelUsage) -> Void, clock: C
    ) where C.Duration == Duration {
        self.model = model
        self.gate = gate
        self.latch = latch
        self.takeover = takeover
        self.screen = screen
        self.openApp = openApp
        self.typingApp = typingApp
        self.onUsage = onUsage
        let start = clock.now
        now = { start.duration(to: clock.now) }
        sleep = { try await clock.sleep(until: start.advanced(by: $0), tolerance: nil) }
    }

    // MARK: - The run

    /// The last element is `.finished`, `.stopped` or `.failed`. The stream ends
    /// after it, once sharing has stopped and the model is closed. Dropping the
    /// stream ends the run too.
    ///
    /// An action that was already sent to the Mac can still be under way when
    /// the stream ends. Only a stop cancels it, through the latch's `onStop`. So
    /// call `MacControl.cancelAll()` after every run, however it ended.
    public func run(_ request: String) -> AsyncStream<Progress> {
        let (stream, progress) = AsyncStream.makeStream(of: Progress.self)
        guard self.progress == nil else {
            progress.yield(.failed("This task has already been run."))
            progress.finish()
            return stream
        }
        self.progress = progress
        progress.onTermination = { [weak self] reason in
            if case .cancelled = reason { Task { await self?.end(nil) } }
        }

        // Listening comes first, so that no stop falls in between.
        let stop = latch.nextStop()
        stopsBefore = latch.stopCount
        tasks.append(Task { for await reason in stop { end(.stopped(reason)) } })
        // If it is stopped already, the task above ends the run.
        guard !isStopped else { return stream }

        tasks.append(Task { await limitTime() })
        tasks.append(Task { await carryOut(request) })
        return stream
    }

    private var isStopped: Bool { latch.isStopped || latch.stopCount != stopsBefore }
    private var mayGoOn: Bool { !isOver && !isStopped }

    private func carryOut(_ request: String) async {
        do {
            let sharing = Task { [screen] in try await screen.start() }
            self.sharing = sharing
            try await sharing.value
            var picture = try await freshPicture()
            report(.started)
            var turn = try await model.begin(request, picture: picture)
            while mayGoOn {
                onUsage(turn.usage)
                if !turn.text.isEmpty { report(.says(turn.text + "\n")) }
                if turn.calls.isEmpty {
                    // Models do not always call the answer an answer.
                    if !turn.text.isEmpty, Question.isAsked(in: request) { report(.answers(turn.text)) }
                    return conclude(.finished)
                }
                let steps = turn.calls.count { $0.name != ComputerStep.answerName }
                guard stepCount + steps <= Self.mostSteps else {
                    return conclude(.failed(Self.tooManySteps))
                }
                let results = await carryOut(turn.calls)
                // It ended with an answer, or was stopped.
                guard mayGoOn else { return }
                picture = try await freshPicture()
                turn = try await model.reply(results, picture: picture)
            }
        } catch {
            conclude(.failed(Self.words(for: error)))
        }
    }

    private static func words(for error: any Error) -> String {
        switch error {
        case is FrameFeed.CannotCapture: screenNotCaptured
        case ComputerModelError.timedOut: noAnswer
        // Only when something ended it that was not the end of this run.
        case is CancellationError: sharingEnded
        default:
            (error as? any LocalizedError)?.errorDescription.flatMap { ApprovalText.cleaned($0, limit: 200) }
                ?? "The task could not go on."
        }
    }

    /// The screen as it is, once it is Tecc's turn. What the screen shows while
    /// the user has the Mac is not shared.
    private func freshPicture() async throws -> ModelPicture {
        while true {
            guard await takeover.waitForTurn(), mayGoOn else { throw CancellationError() }
            takeoversBefore = takeover.count
            let jpeg = try await screen.picture()
            await gate.pictured(app: await typingApp())
            guard mayGoOn else { throw CancellationError() }
            if hasTurnSincePicture { return ModelPicture(jpeg: jpeg) }
        }
    }

    /// Whether the user has left the Mac alone since the picture was taken.
    private var hasTurnSincePicture: Bool { takeover.isTeccsTurn && takeover.count == takeoversBefore }

    private func report(_ step: Progress) {
        if !isOver { progress?.yield(step) }
    }

    /// Ends the run, unless it was stopped: then the stop is on its way here.
    private func conclude(_ last: Progress) {
        if !isStopped { end(last) }
    }

    /// The only way out. Nothing is started after this.
    private func end(_ last: Progress?) {
        guard !isOver else { return }
        if let last { progress?.yield(last) }
        isOver = true
        for task in tasks { task.cancel() }
        sharing?.cancel()

        Task.immediate { [progress] in
            async let sharingEnded: Void = stopSharing()
            await model.close()
            await sharingEnded
            progress?.finish()
        }
    }

    private func stopSharing() async {
        if let sharing {
            // If it is still starting, stopping it now could come too early.
            let (hasStarted, signal) = AsyncStream.makeStream(of: Never.self)
            let deadline = now() + Self.givingUp
            let timeout = Task {
                try? await sleep(deadline)
                signal.finish()
            }
            Task { [screen] in
                let result = await sharing.result
                timeout.cancel()
                // Too late: nobody else would stop it any more.
                if isSharingStopped, case .success = result { await screen.stop() }
                signal.finish()
            }
            for await _ in hasStarted {}
        }
        isSharingStopped = true
        await screen.stop()
    }

    // MARK: - The limit

    private func limitTime() async {
        while !Task.isCancelled {
            let left = Self.longestRun - timeUsed
            if left <= .zero { return conclude(.failed(Self.tooLong)) }
            // While the user has the Mac or is asked, `left` stays the same.
            try? await sleep(now() + max(left, .milliseconds(100)))
        }
    }

    private var timeUsed: Duration {
        now() - asked - (askedSince.map { now() - $0 } ?? .zero) - takeover.timeTaken
    }

    private func userIsAsked(_ isAsked: Bool) {
        if isAsked {
            questionCount += 1
            askedSince = askedSince ?? now()
        } else if let since = askedSince {
            asked += now() - since
            askedSince = nil
        }
    }

    // MARK: - Steps

    /// One result for each call. After the first that did not work, or that the
    /// user was asked about, the model has to look again, so the others are not
    /// done.
    private func carryOut(_ calls: [ModelCall]) async -> [CallResult] {
        var results: [CallResult] = []
        var reasonToSkip: String?
        let questions = questionCount
        for call in calls {
            guard mayGoOn else { break }
            // It touches nothing, so it does not matter who has the Mac.
            let isAnswer = call.name == ComputerStep.answerName
            if !isAnswer { stepCount += 1 }
            if reasonToSkip == nil, !isAnswer, !hasTurnSincePicture { reasonToSkip = Self.outOfDate }
            let answer: Answer
            if let reasonToSkip {
                answer = Answer(text: reasonToSkip)
            } else if !isAnswer, questionCount > questions {
                // The user may have scrolled or clicked before answering.
                answer = Answer(text: Self.afterQuestion)
                reasonToSkip = Self.afterQuestion
            } else {
                let done = await carryOut(call)
                // Whatever came of it, the user may have changed it since.
                answer = hasTurnSincePicture
                    ? done : Answer(text: Self.interrupted, acknowledged: done.acknowledged)
                if answer.isError { reasonToSkip = hasTurnSincePicture ? Self.notDone : Self.outOfDate }
            }
            results.append(CallResult(
                id: call.id, name: call.name, text: answer.text, isError: answer.isError,
                acknowledged: answer.acknowledged
            ))
        }
        return results
    }

    private func carryOut(_ call: ModelCall) async -> Answer {
        do {
            let step: ComputerStep
            do throws(UnreadableStep) { step = try ComputerStep(call) } catch { throw Refusal(message: error.message) }
            guard mayGoOn else { throw Refusal(message: "The user stopped Tecc.") }
            switch step {
            case .wait(let seconds):
                try await allow("Wait for \(seconds.formatted()) seconds.", call.confirm)
                // A stop cancels this task, which ends the wait.
                try? await sleep(now() + .seconds(seconds))
                return Answer(text: "Waited.", isError: false, acknowledged: call.confirm != nil)
            case .screenshot:
                try await allow("Take another picture of the screen.", call.confirm)
                return Answer(text: "This is the new picture.", isError: false, acknowledged: call.confirm != nil)
            case .openApp(let name): return try await open(name, call.confirm)
            case .type(let text, let pressEnter): return try await type(text, pressEnter: pressEnter, call.confirm)
            case .click(let x, let y, let kind):
                return await act(.click(try await point(x, y), kind), "Clicking", call.confirm)
            case .move(let x, let y):
                return await act(.move(try await point(x, y)), "Pointing", call.confirm)
            case .drag(let fromX, let fromY, let toX, let toY):
                let from = try await point(fromX, fromY), to = try await point(toX, toY)
                return await act(.drag(from: from, to: to), "Dragging", call.confirm)
            case .scroll(let x, let y, let direction, let pixels):
                let place = try await point(x, y)
                return await act(.scroll(at: place, direction: direction, amount: pixels), "Scrolling", call.confirm)
            case .key(let names): return await act(.key(names), "Pressing keys", call.confirm)
            case .answer(let text):
                report(.answers(text))
                conclude(.finished)
                return Answer(text: "The user has the answer.", isError: false)
            }
        } catch {
            return Answer(text: (error as? Refusal)?.message ?? "That did not work.")
        }
    }

    private func point(_ x: Int, _ y: Int) async throws -> CGPoint {
        guard let point = await screen.desktopPoint(x: x, y: y) else {
            throw Refusal(message: "The displays changed. Look at the new picture.")
        }
        return point
    }

    /// For what is no input, so that only Google can want a question.
    private func allow(_ summary: String, _ warning: String?) async throws {
        guard let warning else { return }
        let answer = await gate.ask(summary, because: warning) { await self.userIsAsked($0) }
        if let why = answer.refusal { throw Refusal(message: why) }
    }

    private func open(_ name: String, _ warning: String?) async throws -> Answer {
        guard let shown = ApprovalText.quoted(name) else { throw Refusal(message: "That is not the name of an app.") }
        try await allow("Open \(shown).", warning)
        guard mayGoOn, hasTurnSincePicture else { throw Refusal(message: Self.interrupted) }
        report(.opening(shown))
        await gate.openedApp()
        guard await openApp(name) else {
            throw Refusal(message: "Tecc could not open that app, or it is not allowed to.")
        }
        return Answer(text: "Opened.", isError: false, acknowledged: warning != nil)
    }

    /// Return is judged on its own: it can send what was typed. So the warning
    /// is about Return, and the user is asked about it only there.
    private func type(_ text: String, pressEnter: Bool, _ warning: String?) async throws -> Answer {
        var typed: Answer?
        if !text.isEmpty {
            let answer = await act(.type(text), "Typing", pressEnter ? nil : warning)
            guard pressEnter, !answer.isError else { return answer }
            typed = answer
        }
        guard pressEnter else { throw Refusal(message: "There is no text to type.") }
        let entered = await act(.key(["return"]), "Pressing Return", warning)
        guard typed != nil, entered.isError else { return entered }
        return Answer(text: "The text was typed, but Return was not pressed as it should: \(entered.text)")
    }

    private func act(_ action: MacAction, _ summary: String, _ warning: String?) async -> Answer {
        report(.doing(summary))
        switch await gate.perform(action, warning: warning, asking: { await self.userIsAsked($0) }) {
        case .done: return Answer(text: "Done.", isError: false, acknowledged: warning != nil)
        case .refused(let message): return Answer(text: message)
        case .unknown: return Answer(text: Self.unknown, acknowledged: warning != nil)
        }
    }
}
