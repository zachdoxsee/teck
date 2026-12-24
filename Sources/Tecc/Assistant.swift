import AppKit
import Synchronization
import TeccCore

/// Puts together the parts that carry out a typed request.
@MainActor
final class Assistant {
    struct Setup {
        var key: @Sendable () throws -> String? = {
            try LoginKeychain(provider: ComputerModelChoice.inUse.provider).read()
        }
        var makeModel: @Sendable (_ key: String) -> any ComputerModel = { ComputerModelChoice.inUse.computer(key: $0) }
        /// Only for the self-test, whose targets are Tecc's own windows.
        var worksOnTecc = false
        /// Only for the measurement. It watches and changes nothing.
        var recorder: RunRecorder?
    }

    let bar = Bar()
    private(set) var voice: Voice!
    /// Says the answers of the latest request. Without it, the Mac does.
    private var speaker: GeminiVoice?
    let latch: StopLatch
    /// The latest news of the latest request.
    private(set) var latest: TeccCore.Progress?
    private(set) var desk: RequestDesk!

    private let setup: Setup
    private let excluded: Set<String>
    /// Works the Mac. The self-test also uses it directly.
    let control: NativeControl
    private let input = NativeInput()
    private let look: NativeLook
    private let takeover: Takeover
    /// Only looks, where macOS itself says nothing.
    private let controller: ControllerProcess
    private let monitor: HumanInputMonitor
    private let card: Card
    private let cursor = AgentCursor()
    private let approval: ApprovalFlow
    /// Nil while the controller is not ready.
    private let client: Shared<NOCAClient?>
    private var runner: TaskRunner?
    private var isStartingController = false
    private var follower: Task<Void, Never>?

    private final class Shared<Value: Sendable>: Sendable {
        let value: Mutex<Value>
        init(_ value: Value) { self.value = Mutex(value) }
    }

    init(_ setup: Setup = Setup()) {
        self.setup = setup
        excluded = setup.worksOnTecc
            ? ActionGate.defaultExclusions.subtracting(["local.tecc.app"]) : ActionGate.defaultExclusions
        let client = Shared<NOCAClient?>(nil)
        let look = NativeLook(excluded: ExcludedApps(excluded))
        let control = NativeControl(poster: input, reader: look) { [excluded] in
            // It looks at the front window, whatever that is.
            guard let client = client.value.withLock({ $0 }), let app = await look.typingApp(),
                  !ExcludedApps(excluded).contains(app) else { return nil }
            return try? await client.look()
        }
        (self.look, self.control) = (look, control)
        // Both of these can run on the event tap's thread, which must never wait
        // for the main one. The card listens to the latch itself.
        let recorder = setup.recorder
        latch = StopLatch { reason in
            control.interrupt()
            let mark = recorder?.stopped(reason)
            Task {
                await control.cancelAll()
                if let mark { recorder?.cancelled(mark) }
                await client.value.withLock { $0 }?.cancelAll()
            }
        }
        self.client = client
        let news = AsyncStream.makeStream(of: Void.self)
        takeover = Takeover(latch: latch) { change in
            if change == .gaveWay || change == .paused {
                control.interrupt()
                Task { await control.cancelAll() }
            }
            news.continuation.yield()
        }
        let group = ControllerGroup()
        controller = ControllerProcess(group: group)
        monitor = HumanInputMonitor(latch: latch, takeover: takeover, controller: group)
        card = Card(nextTo: bar)
        let shown: any ApprovalCard = if let recorder { ObservedCard(card, recorder: recorder) } else { card }
        approval = ApprovalFlow(card: shown, latch: latch, takeover: takeover)

        desk = RequestDesk(latch: latch, parts: .init(
            // Not on the main thread, because macOS can ask the user first.
            key: { [setup] in try await Task.detached { try setup.key() }.value },
            missingAccess: { Permissions.current().missingToStart },
            control: control,
            startWatching: { [monitor] in
                if monitor.start() { return nil }
                return CGPreflightListenEventAccess() ? "Device Control and Data Access" : "Input Monitoring"
            },
            isWatching: { [monitor] in monitor.isRunning },
            stopWatching: { [monitor] in monitor.stop() },
            run: { [unowned self] in await run($0, key: $1) }
        ))
        desk.onPhase = { [unowned self] in changed(to: $0) }
        desk.onRelease = { setup.recorder?.forgetEarlierStop() }
        desk.onProgress = { [unowned self] progress in
            latest = progress
            setup.recorder?.apply(progress)
            show { $0.apply(progress) }
            // The only thing that Tecc ever says: the user asked for it.
            if case .answers(let text) = progress, setup.recorder == nil, !latch.isStopped { voice.say(text, with: speaker) }
        }
        voice = Voice(
            bar: bar, open: { [unowned self] in open() }, stop: { [unowned self] in desk.stop(.button) },
            isBusy: { [unowned self] in desk.phase != .idle },
            send: { [unowned self] text in
                await desk.waitForEnd(atMost: .seconds(5))
                return !Task.isCancelled && desk.send(text)
            }
        )
        voice.prepare()
        controller.onUnexpectedEnd = { client.value.withLock { $0 = nil } }
        Task { [weak self] in for await _ in news.stream { self?.showWhoHasTheMac() } }
        bar.model.onContinue = { [takeover] in takeover.goOn() }
        bar.model.onSend = { [unowned self] in desk.send($0) }
        bar.model.onStop = { [unowned self] in close() }
        bar.model.onClose = { [unowned self] in close() }
        bar.model.onMicrophone = { [unowned self] in keepMicrophoneOn(!voice.staysOn) }
        voice.onGivingUp = { [unowned self] in keepMicrophoneOn(false) }
        bar.setRunning(false)
    }

    /// Tecc remembers it, also after it was quit.
    private func keepMicrophoneOn(_ staysOn: Bool) {
        UserDefaults.standard.set(staysOn, forKey: Self.microphoneSetting)
        voice.keepOn(staysOn)
    }

    /// For the app itself: the tests and measurements never listen.
    func restoreMicrophone() { voice.keepOn(UserDefaults.standard.bool(forKey: Self.microphoneSetting)) }

    private static let microphoneSetting = "microphoneStaysOn"

    func open() {
        voice.hush()
        bar.open()
    }

    /// Ends the request, the sharing and the voice. The bar goes once nothing
    /// is shared any more, so that its indicator stays true.
    func close() {
        voice.silence()
        desk.stop(.button)
        bar.stopped()
    }

    /// While the user talks, the bar shows only that.
    private func show(_ change: (inout BarText) -> Void) {
        if !voice.hasBar { bar.update(change) }
    }

    /// Returns when it is safe to quit, after a few seconds at most.
    func quit() async {
        voice.close()
        desk.stop(.button)
        latch.stop(.button)
        await desk.waitForEnd(atMost: .seconds(2))
        controller.stopBeforeQuitting()
    }

    // MARK: - A request

    private func changed(to phase: RequestDesk.Phase) {
        switch phase {
        case .preparing:
            latest = nil
            voice.requestBegan()
            takeover.reset()
            input.readLayout()
            startController()
            bar.update { $0.prepare() }
            bar.setRunning(true)
        case .running:
            voice.requestIsPrepared()
            // Sent while Tecc's own window was in front: the app behind it is
            // meant. Not earlier, because a request that cannot start may need
            // something done in that window.
            if NSApp.isActive, !setup.worksOnTecc { NSApp.hide(nil) }
            cursor.show()
            followBar()
        case .ending:
            voice.requestIsPrepared()
            cursor.hide()
            bar.setSharing(false)
        case .idle:
            voice.requestIsPrepared()
            cursor.hide()
            runner = nil
            follower?.cancel()
            takeover.reset()
            bar.setRunning(false)
        }
    }

    /// In the background: Tecc works without it, only less well in a few apps.
    private func startController() {
        guard !controller.isRunning, !isStartingController else { return }
        // Clears one that has crashed just now.
        controller.stop()
        isStartingController = true
        Task {
            let started = try? await controller.start()
            client.value.withLock { $0 = started }
            isStartingController = false
        }
    }

    /// A click on the bar is not the user taking over.
    private func followBar() {
        follower?.cancel()
        follower = Task { [weak self] in
            while !Task.isCancelled, let self {
                monitor.barIs(at: bar.isVisible ? Screens.flipped(bar.frame) : nil)
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// Asks what is true now, since this can come a little late.
    private func showWhoHasTheMac() {
        guard desk.phase == .running, !latch.isStopped else { return }
        if let isPaused = takeover.isPaused {
            cursor.hide()
            show { $0.gaveWay(isPaused: isPaused) }
        } else {
            cursor.show()
            show { $0.goesOn() }
        }
    }

    private func run(_ request: String, key: String) async -> AsyncStream<TeccCore.Progress> {
        let recorder = setup.recorder
        // A measurement is silent.
        let provider = ComputerModelChoice.inUse.provider
        speaker = provider == .google ? GeminiVoice(apiKey: key) : nil
        // Behind every check, so that it counts what really goes out.
        let observed: any MacControl = if let recorder { ObservedControl(control, recorder: recorder) } else { control }
        let guarded = GuardedControl(observed, latch: latch, takeover: takeover, obstacle: { [weak self] in
            await self?.obstacle() ?? nil
        }, clearing: { [bar] in await bar.makeWay(for: $0) }, hasActed: { [bar] in await bar.acted() })
        let gate = ActionGate(
            control: guarded, policy: RiskPolicy(), latch: latch, takeover: takeover, prompts: self, excluded: excluded
        )
        let feed = ScreenCapture(excluded: ExcludedApps(excluded)).makeFeed { [weak self] in await self?.beginsToShare() }
        let apps = AppControl(excluded: ExcludedApps(excluded), latch: latch, recorder: recorder) { [weak self] in
            await self?.mayAct() == true
        }
        let model = WatchedModel(setup.makeModel(key)) { [weak self] in
            await self?.show { $0.isSlow(provider.assistant) }
        }
        let observedModel: any ComputerModel = if let recorder { ObservedModel(model, recorder: recorder) } else { model }
        let runner = TaskRunner(
            model: observedModel, gate: gate, latch: latch, takeover: takeover, screen: feed,
            openApp: { await apps.open($0) }, typingApp: { [look] in await look.typingApp() },
            onUsage: { recorder?.used($0) }
        )
        self.runner = runner
        return await runner.run(request)
    }

    private func beginsToShare() {
        if desk.phase == .running { bar.setSharing(true) }
    }

    private func obstacle() -> GuardedControl.Obstacle? {
        if !monitor.isRunning { return .notWatching }
        if NSApp.keyWindow != nil, !setup.worksOnTecc { return .hasKeyboard }
        return nil
    }

    /// For opening an app, which does not go through `GuardedControl`.
    private func mayAct() -> Bool {
        let obstacle = obstacle()
        if obstacle == .notWatching { latch.stop(.button) }
        return obstacle == nil && takeover.isTeccsTurn
    }
}

extension Assistant: UserPrompts {
    func approve(_ summary: String) async -> Bool { await ask(summary) == .allowed }

    func ask(_ summary: String) async -> ApprovalAnswer {
        show { $0.isAsking(true) }
        // The mouse is the user's while the question is open.
        cursor.hide()
        defer {
            show { $0.isAsking(false) }
            if desk.phase == .running, takeover.isTeccsTurn { cursor.show() }
        }
        return await approval.ask(summary)
    }

    func willAct(_ summary: String, action: MacAction) async {
        show { $0.willAct(summary) }
        await card.waitUntilGone()
        guard let start = action.start else { return }
        await cursor.move(to: start, unless: latch)
        switch action {
        case .click: cursor.pulse()
        // Along with the thing that is dragged.
        case .drag(_, let end): Task { [cursor, latch] in await cursor.move(to: end, unless: latch) }
        case .move, .scroll, .type, .key: break
        }
    }
}

extension ComputerModelChoice {
    /// The one named at the start of Tecc, else the one that is saved.
    static var inUse: Self {
        chosen(arguments: CommandLine.arguments, saved: UserDefaults.standard.string(forKey: "model"))
    }
}
