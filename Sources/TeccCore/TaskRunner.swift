import CoreGraphics
import Foundation

public enum Progress: Sendable, Equatable {
    /// The request was sent to the model.
    case started
    /// A piece of what the model says. Untrusted: show it as plain text.
    case says(String)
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
        case .started, .says, .doing, .opening, .needsAllow: false
        }
    }
}

public protocol ScreenSharing: Sendable {
    /// Begins sharing and returns the frames, as JPEG. They end with an error if
    /// the screen cannot be captured. Has to give up soon after its task is
    /// cancelled: `stop()` waits up to 5 seconds for that.
    func start() async throws -> AsyncThrowingStream<Data, any Error>
    /// From 0-1000 in the latest frame. Nil for a point that is not shared.
    func desktopPoint(x: Int, y: Int) async -> CGPoint?
    /// Also called when sharing did not begin. Called while `start()` still
    /// runs if that takes too long to give up, and again if it then succeeds.
    func stop() async
}

/// Carries out one request: passes the model's tool calls to the gate, one at a
/// time, until the model has finished, the user stops it or something fails.
///
/// For one run only, with a `LiveModel` of its own.
public actor TaskRunner {
    private struct Answer {
        let text: String
        var isError = true
    }
    private struct Refusal: Error { let message: String }

    private static let mostCalls = 60
    private static let longestRun = Duration.seconds(600)
    private static let longestSilence = Duration.seconds(60)
    /// How long the model may take to go on when it is not certain that it has finished.
    private static let settling = Duration.seconds(5)
    /// How long sharing that is still starting may take to give up.
    private static let givingUp = Duration.seconds(5)
    private static let mostScrollSteps = 50
    // Compared by `RunRecorder`, which keeps no text.
    static let noAnswer = "There was no answer for 60 seconds."
    static let tooLong = "The task was not finished after 10 minutes."
    static let tooManySteps = "The task was not finished after \(mostCalls) steps."
    static let sharingEnded = "Screen sharing ended."
    static let screenNotCaptured = "The screen could not be captured. Check that Tecc is turned on in System Settings, "
        + "Privacy & Security, Screen & System Audio Recording. If it is, quit and reopen Tecc."
    private static let stoppedMessage = "The user stopped Tecc."

    private let model: LiveModel
    private let gate: ActionGate
    private let latch: StopLatch
    private let screen: ScreenSharing
    private let openApp: @Sendable (String) async -> Bool
    private let onUsage: @Sendable (Data) -> Void
    /// Time since this runner was made.
    private let now: @Sendable () -> Duration
    private let sleep: @Sendable (_ until: Duration) async throws -> Void

    // The run
    private var progress: AsyncStream<Progress>.Continuation?
    private var isOver = false
    /// The latch's count when the run began. A higher one means that this run
    /// was stopped, even if the user has resumed since.
    private var stopsBefore = 0
    private var tasks: [Task<Void, Never>] = []
    private var sharing: Task<AsyncThrowingStream<Data, any Error>, any Error>?
    private var isSharingStopped = false

    // Tool calls
    /// Each with what the model had seen when it asked.
    private var queue: [(call: ToolCall, seen: NumberedLook?)] = []
    /// The call that is being carried out.
    private var action: Task<Void, Never>?
    /// The latest answer is on its way to the model.
    private var isAnswering = false
    private var callCount = 0
    /// The latest look sent to the model. Nil if that one failed.
    private var seen: NumberedLook?
    /// Never used twice, so that a number from an earlier look cannot mean
    /// another control in a later one.
    private var nextNumber = 1

    // Whether the model has finished, see `turnEnded()`
    /// How many turns may still end: one for the request and one for each answer.
    private var openTurns = 1
    private var hasReplied = false
    /// The model said or asked for something after the latest answer.
    private var hasGoneOn = false
    /// The model's turn ended after the latest call and the latest answer.
    private var hasGoneIdle = false
    /// The latest answer did not reach the model.
    private(set) var isAnswerLost = false

    // Limits
    private var silence, settled, limit: Task<Void, Never>?
    private var timeLeft = longestRun
    private var countingSince = Duration.zero

    /// `openApp` opens an app by name, or brings it to the front. False if it
    /// did not, also because the app is excluded: only the closure can tell.
    /// `onUsage` gets what `ModelEvent.usage` carries, until the run ends.
    public init(
        model: LiveModel, gate: ActionGate, latch: StopLatch, screen: ScreenSharing,
        openApp: @escaping @Sendable (String) async -> Bool, onUsage: @escaping @Sendable (Data) -> Void = { _ in }
    ) {
        self.init(
            model: model, gate: gate, latch: latch, screen: screen, openApp: openApp, onUsage: onUsage, clock: ContinuousClock()
        )
    }

    init<C: Clock>(
        model: LiveModel, gate: ActionGate, latch: StopLatch, screen: ScreenSharing,
        openApp: @escaping @Sendable (String) async -> Bool, onUsage: @escaping @Sendable (Data) -> Void, clock: C
    ) where C.Duration == Duration {
        self.model = model
        self.gate = gate
        self.latch = latch
        self.screen = screen
        self.openApp = openApp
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

        startCounting()
        waitForModel()
        tasks.append(Task { await carryOut(request) })
        return stream
    }

    private var isStopped: Bool { latch.isStopped || latch.stopCount != stopsBefore }
    private var mayGoOn: Bool { !isOver && !isStopped }

    private func carryOut(_ request: String) async {
        do {
            try await model.connect()
            guard mayGoOn else { return }
            waitForModel()
            let sharing = Task { [screen] in try await screen.start() }
            self.sharing = sharing
            let frames = try await sharing.value
            guard mayGoOn else { return }
            waitForModel()
            tasks.append(Task { await forward(frames) })
            try await model.send(text: request)
            guard mayGoOn else { return }
        } catch {
            let reason = (error as? any LocalizedError)?.errorDescription
            conclude(.failed(reason.flatMap { ApprovalText.cleaned($0, limit: 200) } ?? "The task could not be started."))
            return
        }
        report(.started)
        waitForModel()
        for await event in model.events {
            guard !isOver else { return }
            handle(event)
        }
        conclude(.failed("The connection to the model ended."))
    }

    /// Runs beside everything else, so a slow frame holds nothing up.
    private func forward(_ frames: AsyncThrowingStream<Data, any Error>) async {
        do {
            for try await frame in frames {
                guard mayGoOn else { return }
                // It fails while the connection is renewed. If it broke,
                // `.disconnected` ends the run.
                try? await model.send(frame: frame)
            }
        } catch {
            conclude(.failed(Self.screenNotCaptured))
            return
        }
        conclude(.failed(Self.sharingEnded))
    }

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
        for task in tasks + [action, silence, settled, limit].compactMap({ $0 }) { task.cancel() }
        sharing?.cancel()

        // Handed to the model before it is closed, but not waited for.
        let message = isStopped ? Self.stoppedMessage : "The task has ended."
        for (call, _) in queue {
            Task.immediate { try? await model.send(result: message, isError: true, for: call) }
        }
        queue = []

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

    // MARK: - What the model sends

    private func handle(_ event: ModelEvent) {
        switch event {
        case .text(let text):
            modelGoesOn()
            // It can come late, after the end of its turn.
            if openTurns == 0, hasGoneIdle, !isAnswerLost, !isBusy { settle() }
            report(.says(text))
        case .toolCall(let call):
            modelGoesOn()
            hasGoneIdle = false
            queue.append((call, seen))
            startNext()
        case .idle:
            turnEnded()
        case .usage(let usage):
            onUsage(usage)
        case .disconnected:
            guard !isStopped else { return }
            latch.stop(.connectionLost)
            end(.stopped(.connectionLost))
        case .failed(let reason):
            conclude(.failed(reason))
        }
        waitForModel()
    }

    private func modelGoesOn() {
        hasReplied = true
        hasGoneOn = true
        stopSettling()
    }

    private var isBusy: Bool { action != nil || !queue.isEmpty }

    /// The model has finished a turn, but which one? The end of the turn that
    /// made a call can come before or after the answer, or not at all if the
    /// service counts the call and what follows as one turn.
    ///
    /// So each turn that may still end is counted. When none is left and the
    /// model has gone on since the last answer, it has finished. With only one
    /// of these two signs, it gets a moment to go on first. With neither, it has
    /// not taken up the answer yet. `waitForModel()` decides what is left.
    private func turnEnded() {
        hasGoneIdle = true
        // The end of nothing, such as from before the request.
        guard hasReplied else { return }
        openTurns = max(openTurns - 1, 0)
        guard !isBusy else { return }
        if openTurns == 0, hasGoneOn {
            conclude(.finished)
        } else if hasGoneOn || (openTurns == 0 && !isAnswerLost) {
            settle()
        }
    }

    /// While an answer is still on its way out, the model may be waiting for it.
    /// Then `startNext()`'s task starts this again once the answer is sent, and
    /// `waitForModel()` ends the run if that never happens.
    private func settle() {
        stopSettling()
        guard !isOver else { return }
        let deadline = now() + Self.settling
        settled = Task {
            try? await sleep(deadline)
            if !Task.isCancelled, !isAnswering { conclude(.finished) }
        }
    }

    private func stopSettling() {
        settled?.cancel()
        settled = nil
    }

    // MARK: - Limits

    private func end(_ last: @escaping @Sendable (isolated TaskRunner) -> Progress, after time: Duration) -> Task<Void, Never> {
        let deadline = now() + time
        return Task {
            try? await sleep(deadline)
            if !Task.isCancelled { conclude(last(self)) }
        }
    }

    /// Starts the wait for a sign from the model again, unless it waits for us.
    /// A model that has ended its turn and says no more has finished, if it had
    /// the answer to its last call.
    private func waitForModel() {
        silence?.cancel()
        guard !isOver, action == nil else { return }
        silence = end({
            let hasFinished = $0.hasReplied && $0.hasGoneIdle && !$0.isBusy && !$0.isAnswering && !$0.isAnswerLost
            return hasFinished ? .finished : .failed(Self.noAnswer)
        }, after: Self.longestSilence)
    }

    private func startCounting() {
        guard !isOver else { return }
        countingSince = now()
        limit = end({ _ in .failed(Self.tooLong) }, after: timeLeft)
    }

    /// The time the user takes to answer does not count.
    private func userIsAsked(_ isAsked: Bool) {
        if isAsked {
            limit?.cancel()
            timeLeft -= now() - countingSince
        } else {
            startCounting()
        }
    }

    // MARK: - Tool calls

    private func startNext() {
        guard mayGoOn, action == nil, !isAnswering, !queue.isEmpty else { return }
        guard callCount < Self.mostCalls else {
            conclude(.failed(Self.tooManySteps))
            return
        }
        callCount += 1
        let (call, seen) = queue.removeFirst()
        silence?.cancel()
        action = Task {
            let answer = await carryOut(call, seen: seen)
            guard !isOver else { return }
            action = nil
            // Counted before it is sent, because the model may be quick.
            openTurns += 1
            hasGoneOn = false
            hasGoneIdle = false
            isAnswerLost = false
            isAnswering = true
            waitForModel()
            await send(answer, for: call)
            isAnswering = false
            // The model has the answer only now, so its moment begins again.
            if settled != nil { settle() }
            startNext()
        }
    }

    /// The next call waits for this: without the answer the model may ask for the
    /// same again, so nothing it has asked for may be done before a new look.
    private func send(_ answer: Answer, for call: ToolCall) async {
        do {
            try await model.send(result: answer.text, isError: answer.isError, for: call)
        } catch {
            // The connection was renewed or broke.
            isAnswerLost = true
            stopSettling()
            seen = nil
            for index in queue.indices { queue[index].seen = nil }
        }
    }

    private func carryOut(_ call: ToolCall, seen: NumberedLook?) async -> Answer {
        guard let arguments = ToolArguments(call.arguments) else {
            return Answer(text: "The arguments were not a readable JSON object.")
        }
        do {
            switch call.name {
            case "look": return await look()
            case "wait": return try await wait(arguments)
            case "open_app": return try await open(arguments)
            default: return try await act(call.name, arguments, seen: seen)
            }
        } catch {
            return Answer(text: (error as? Refusal)?.message ?? "That did not work.")
        }
    }

    private func look() async -> Answer {
        do {
            guard let state = try await gate.look() else {
                seen = nil
                return Answer(text: "This app is off limits. Ask the user to switch to another app.")
            }
            let look = NumberedLook(state, first: nextNumber)
            nextNumber += look.controls.count
            seen = look
            return Answer(text: look.text, isError: false)
        } catch {
            seen = nil
            return Answer(text: NumberedLook.failure(error))
        }
    }

    private func wait(_ arguments: ToolArguments) async throws -> Answer {
        guard let seconds = arguments.number("seconds"), (0...5).contains(seconds) else {
            throw Refusal(message: "seconds has to be a number from 0 to 5.")
        }
        // A stop cancels this task, which ends the wait.
        try? await sleep(now() + .seconds(seconds))
        return Answer(text: "Waited. Look again to see what changed.", isError: false)
    }

    private func open(_ arguments: ToolArguments) async throws -> Answer {
        guard let name = arguments.text("name"), let shown = ApprovalText.quoted(name) else {
            throw Refusal(message: "name has to be the name of an app.")
        }
        guard mayGoOn else { throw Refusal(message: Self.stoppedMessage) }
        report(.opening(shown))
        let isOpen = await openApp(name)
        guard mayGoOn else { throw Refusal(message: Self.stoppedMessage) }
        guard isOpen else { throw Refusal(message: "Tecc could not open that app, or it is not allowed to.") }
        return Answer(text: "Opened. Look before the next step.", isError: false)
    }

    private func act(_ name: String, _ arguments: ToolArguments, seen: NumberedLook?) async throws -> Answer {
        let (action, summary) = try await action(name, arguments, seen: seen)
        guard let seen else { throw Refusal(message: "Look first.") }
        guard mayGoOn else { throw Refusal(message: Self.stoppedMessage) }
        report(.doing(arguments.why ?? summary))
        let outcome = await gate.perform(action, seen: seen.state, modelSaysRisky: arguments.isRisky) {
            await self.userIsAsked($0)
        }
        switch outcome {
        case .done: return Answer(text: "Done. Look again to see what changed.", isError: false)
        case .refused(let message): return Answer(text: message)
        case .unknown: return Answer(text: "The result is unknown. Look before doing anything else.")
        }
    }

    /// The action, and what it does in a few words.
    private func action(
        _ name: String, _ arguments: ToolArguments, seen: NumberedLook?
    ) async throws -> (MacAction, String) {
        func control() throws -> Control {
            guard let number = arguments.whole("control") else {
                throw Refusal(message: "control has to be a whole number from the latest look.")
            }
            guard let seen else { throw Refusal(message: "Look first.") }
            guard let control = seen.controls[number] else { throw Refusal(message: "Look again.") }
            return control
        }
        func text() throws -> String {
            guard let text = arguments.text("text") else { throw Refusal(message: "text has to be text.") }
            return text
        }
        func point() async throws -> CGPoint {
            guard let x = arguments.whole("x"), let y = arguments.whole("y"),
                  (0...1000).contains(x), (0...1000).contains(y) else {
                throw Refusal(message: "x and y have to be whole numbers from 0 to 1000.")
            }
            guard seen != nil else { throw Refusal(message: "Look first.") }
            guard let point = await screen.desktopPoint(x: x, y: y) else {
                throw Refusal(message: "That point is not on the shared screen.")
            }
            return point
        }

        switch name {
        case "press":
            let control = try control()
            return (.press(ref: control.ref), "Pressing \(ApprovalText.quoted(control.name) ?? "a control")")
        case "set_text":
            let control = try control()
            return (.setText(ref: control.ref, text: try text()), "Filling in \(ApprovalText.quoted(control.name) ?? "a field")")
        case "click":
            return (.click(try await point()), "Clicking")
        case "type":
            return (.type(try text()), "Typing")
        case "keys":
            guard let keys = arguments.texts("keys"), !keys.isEmpty, !keys.contains("") else {
                throw Refusal(message: "keys has to be a list of key names.")
            }
            return (.key(keys), "Pressing keys")
        case "scroll":
            guard let direction = arguments.text("direction").flatMap(ScrollDirection.init) else {
                throw Refusal(message: "direction has to be up, down, left or right.")
            }
            guard let amount = arguments.whole("amount"), amount >= 1 else {
                throw Refusal(message: "amount has to be a whole number of at least 1.")
            }
            let place = try await point()
            return (.scroll(at: place, direction: direction, amount: min(amount, Self.mostScrollSteps)), "Scrolling")
        default:
            throw Refusal(message: "There is no tool with that name.")
        }
    }
}
