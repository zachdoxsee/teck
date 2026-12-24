import AppKit
import Synchronization
import TeccCore

/// Puts together the parts that carry out a typed request.
@MainActor
final class Assistant {
    struct Setup {
        var key: @Sendable () throws -> String? = { try LoginKeychain().read() }
        var makeModel: @Sendable (_ key: String) -> any LiveModel = { GeminiLive(apiKey: $0) }
        /// Only for the self-test, whose targets are Tecc's own windows.
        var worksOnTecc = false
        /// Only for the measurement. It watches and changes nothing.
        var recorder: RunRecorder?
    }

    let bar = Bar()
    let latch: StopLatch
    /// The latest news of the latest request.
    private(set) var latest: TeccCore.Progress?
    private(set) var desk: RequestDesk!

    private let setup: Setup
    private let excluded: Set<String>
    private let controller: ControllerProcess
    private let monitor: HumanInputMonitor
    private let card: Card
    private let outline = Outline()
    private let cursor = AgentCursor()
    private let approval: ApprovalFlow
    /// Also read on the thread that stops the latch.
    private let client: Shared<NOCAClient?>
    private var runner: TaskRunner?
    private var closesWhenEnded = false
    private var isStartingController = false

    private final class Shared<Value: Sendable>: Sendable {
        let value: Mutex<Value>
        init(_ value: Value) { self.value = Mutex(value) }
    }

    init(_ setup: Setup = Setup()) {
        self.setup = setup
        excluded = setup.worksOnTecc
            ? ActionGate.defaultExclusions.subtracting(["local.tecc.app"]) : ActionGate.defaultExclusions
        let client = Shared<NOCAClient?>(nil)
        // This can run on the event tap's thread, which must never wait for the
        // main one. The card and the outline listen to the latch themselves.
        let recorder = setup.recorder
        latch = StopLatch { reason in
            let mark = recorder?.stopped(reason)
            let client = client.value.withLock { $0 }
            Task {
                await client?.cancelAll()
                if let mark { recorder?.cancelled(mark) }
            }
        }
        self.client = client
        let mouse = MousePause()
        let group = ControllerGroup()
        controller = ControllerProcess(group: group)
        monitor = HumanInputMonitor(latch: latch, mouse: mouse, controller: group)
        card = Card(nextTo: bar)
        let shown: any ApprovalCard = if let recorder { ObservedCard(card, recorder: recorder) } else { card }
        approval = ApprovalFlow(card: shown, latch: latch, mouse: mouse)

        desk = RequestDesk(latch: latch, parts: .init(
            // Not on the main thread, because macOS can ask the user first.
            key: { [setup] in try await Task.detached { try setup.key() }.value },
            missingAccess: { Permissions.current().missingToStart },
            control: { [unowned self] in try await startController() },
            cancelControl: { [unowned self] in if isStartingController { controller.stop() } },
            isControlRunning: { [controller] in controller.isRunning },
            startWatching: { [monitor] in
                if monitor.start() { return nil }
                return CGPreflightListenEventAccess() ? "Accessibility" : "Input Monitoring"
            },
            isWatching: { [monitor] in monitor.isRunning },
            stopWatching: { [monitor] in monitor.stop() },
            run: { [unowned self] in await run($0, key: $1, control: $2) }
        ))
        desk.onPhase = { [unowned self] in changed(to: $0) }
        desk.onRelease = { setup.recorder?.forgetEarlierStop() }
        desk.onProgress = { [unowned self] progress in
            latest = progress
            setup.recorder?.apply(progress)
            bar.update { $0.apply(progress) }
        }
        controller.onUnexpectedEnd = { [latch] in latch.stop(.controllerEnded) }
        bar.view.onSend = { [unowned self] in desk.send($0) }
        bar.view.onStop = { [unowned self] in desk.stop(.button) }
        bar.view.onClose = { [unowned self] in close() }
        bar.setRunning(false)
    }

    func open() {
        closesWhenEnded = false
        bar.open()
    }

    /// Ends the request and the sharing. The bar goes once nothing is shared
    /// any more, so that its indicator stays true.
    func close() {
        closesWhenEnded = desk.phase == .running
        desk.stop(.button)
        if !closesWhenEnded { bar.hide() }
    }

    /// Returns when it is safe to quit, after a few seconds at most.
    func quit() async {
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
            bar.update { $0.prepare() }
            bar.setRunning(true)
        case .running:
            // Sent while Tecc's own window was in front: the app behind it is
            // meant. Not earlier, because a request that cannot start may need
            // something done in that window.
            if NSApp.isActive, !setup.worksOnTecc { NSApp.hide(nil) }
            cursor.show()
        case .ending:
            cursor.hide()
            // Without any news it was stopped before it began.
            if latest == nil { bar.update { $0.isEnding() } }
            bar.setSharing(false)
            if closesWhenEnded { bar.hide() }
        case .idle:
            cursor.hide()
            runner = nil
            closesWhenEnded = false
            bar.setRunning(false)
        }
    }

    /// The one that is running already, or a new one.
    func startController() async throws -> any MacControl {
        if controller.isRunning, let client = client.value.withLock({ $0 }) { return client }
        // Clears one that has crashed just now.
        controller.stop()
        isStartingController = true
        defer { isStartingController = false }
        let started = try await controller.start()
        client.value.withLock { $0 = started }
        return started
    }

    private func run(_ request: String, key: String, control: any MacControl) async -> AsyncStream<TeccCore.Progress> {
        let recorder = setup.recorder
        // Behind every check, so that it counts what really goes out.
        let observed: any MacControl = if let recorder { ObservedControl(control, recorder: recorder) } else { control }
        let guarded = GuardedControl(observed, latch: latch, obstacle: { [weak self] in
            await self?.obstacle() ?? nil
        }, makeWay: { [bar, cursor, latch] point in
            await bar.makeWay(for: CGRect(origin: point, size: CGSize(width: 1, height: 1)))
            await cursor.move(to: point, unless: latch)
        })
        let gate = ActionGate(control: guarded, policy: RiskPolicy(), latch: latch, prompts: self, excluded: excluded)
        let feed = ScreenCapture(excluded: ExcludedApps(excluded)).makeFeed { [weak self] in await self?.beginsToShare() }
        let apps = AppControl(excluded: ExcludedApps(excluded), latch: latch, recorder: recorder) { [weak self] in
            await self?.mayAct() == true
        }
        let model = setup.makeModel(key)
        let observedModel: any LiveModel = if let recorder { ObservedModel(model, recorder: recorder) } else { model }
        let runner = TaskRunner(
            model: observedModel, gate: gate, latch: latch, screen: feed, openApp: { await apps.open($0) },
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
        return obstacle == nil
    }
}

extension Assistant: UserPrompts {
    func approve(_ summary: String) async -> Bool {
        bar.update { $0.isAsking(true) }
        // The mouse is the user's while the question is open.
        cursor.hide()
        defer {
            bar.update { $0.isAsking(false) }
            if desk.phase == .running, !latch.isStopped { cursor.show() }
        }
        return await approval.approve(summary)
    }

    func willAct(_ summary: String, outline target: CGRect?) async {
        bar.update { $0.willAct(summary) }
        await card.waitUntilGone()
        guard let target else { return }
        await bar.makeWay(for: target)
        // Scrolling comes without a target, so nothing is outlined for it.
        async let outlined: Void = outline.show(around: target, unless: latch)
        if let part = ScreenGeometry.visiblePart(of: target, in: Screens.displays()) {
            await cursor.move(to: CGPoint(x: part.midX, y: part.midY), unless: latch)
        }
        await outlined
    }
}
