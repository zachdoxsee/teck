import CoreGraphics
import Foundation
import Synchronization
import TeccCore

/// Watches the real mouse and keyboard while a task runs, and stops the latch
/// when the person takes over. It only listens: no event is changed or kept.
///
/// No task may start unless `start()` returned true.
///
/// The latch's `onStop` runs on the thread that called `stop(_:)`, which for
/// human input is the tap thread. It must be quick and must never wait for the
/// main thread: `stop()` here blocks the main actor until the tap thread ends.
/// `Task { @MainActor in ... }` is the safe way to reach the main actor.
@MainActor
final class HumanInputMonitor {
    private let latch: StopLatch
    private let mouse: MousePause
    private let controller: ControllerGroup
    private var tap: TapThread?

    /// `mouse` says when moving the mouse does not count, which is only while
    /// the user is asked for Allow. What `controller` posted never counts.
    init(latch: StopLatch, mouse: MousePause, controller: ControllerGroup) {
        self.latch = latch
        self.mouse = mouse
        self.controller = controller
    }

    isolated deinit {
        stop()
    }

    /// False once the tap is stopped or disabled, or the access to listen is
    /// gone. Check it during a task, not only at the start.
    var isRunning: Bool {
        CGPreflightListenEventAccess() && tap?.isEnabled == true
    }

    /// True means that, on return, macOS reports that Tecc may listen to input
    /// events and the tap exists and is enabled. It cannot promise later
    /// delivery: access or the tap can be lost, which `isRunning` shows, and
    /// secure input (password fields) hides key presses.
    func start() -> Bool {
        if isRunning { return true }
        stop()
        // Without this access macOS may still create the tap, with the key
        // events silently removed. This only checks; it shows no prompt.
        guard CGPreflightListenEventAccess() else { return false }
        tap = TapThread(latch: latch, mouse: mouse, controller: controller)
        if isRunning { return true }
        stop()
        return false
    }

    func stop() {
        tap?.stop()
        tap = nil
    }
}

/// One event tap, served by its own thread so that a busy app cannot delay it.
private final class TapThread: Sendable {
    /// @unchecked because Core Foundation types are not marked Sendable.
    /// The two references never change once stored. Other threads reach them
    /// only through `running`'s lock. The tap thread also uses the port without
    /// that lock (`tapEnable`, `CFMachPortInvalidate`), so those can overlap
    /// `isEnabled`. That is safe because the port functions may be called from
    /// any thread, the tap thread holds its own reference to the port, and an
    /// overlapping `isEnabled` only gets the answer from before or after.
    private struct Running: @unchecked Sendable {
        let port: CFMachPort
        let runLoop: CFRunLoop
    }

    private let running = Mutex<Running?>(nil)
    private let finished = DispatchSemaphore(value: 0)

    /// Returns when the tap is listening, or nil if it cannot be created.
    init?(latch: StopLatch, mouse: MousePause, controller: ControllerGroup) {
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            defer { finished.signal() }
            let handler = TapHandler(latch: latch, mouse: mouse, controller: controller)
            // The handler must outlive the tap, which holds it unretained.
            withExtendedLifetime(handler) {
                guard let port = handler.makePort() else {
                    ready.signal()
                    return
                }
                let runLoop: CFRunLoop = CFRunLoopGetCurrent()
                let source = CFMachPortCreateRunLoopSource(nil, port, 0)
                CFRunLoopAddSource(runLoop, source, .commonModes)
                running.withLock { $0 = Running(port: port, runLoop: runLoop) }
                // Signal from inside the loop, so that a later stop cannot
                // arrive before the loop is running and be lost.
                CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) { ready.signal() }
                CFRunLoopRun()
                CFMachPortInvalidate(port)
            }
        }
        thread.name = "local.tecc.app.human-input"
        thread.qualityOfService = .userInteractive
        thread.start()
        ready.wait()
        if running.withLock({ $0 == nil }) { return nil }
    }

    var isEnabled: Bool {
        running.withLock { running in
            guard let port = running?.port else { return false }
            return CFMachPortIsValid(port) && CGEvent.tapIsEnabled(tap: port)
        }
    }

    /// Ends the thread and waits for it. Call once.
    func stop() {
        running.withLock { running in
            if let runLoop = running?.runLoop { CFRunLoopStop(runLoop) }
            running = nil
        }
        finished.wait()
    }
}

/// The tap's state. Only the tap's own thread touches it.
private final class TapHandler {
    private static let escapeKeyCode: Int64 = 53

    private let latch: StopLatch
    private let mouse: MousePause
    private let controller: ControllerGroup
    private var detector = HumanInputDetector()
    private var port: CFMachPort?

    init(latch: StopLatch, mouse: MousePause, controller: ControllerGroup) {
        self.latch = latch
        self.mouse = mouse
        self.controller = controller
    }

    func makePort() -> CFMachPort? {
        let types: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .keyDown]
        port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: types.reduce(0) { $0 | 1 << $1.rawValue },
            callback: { _, type, event, context in
                if let context {
                    Unmanaged<TapHandler>.fromOpaque(context).takeUnretainedValue().handle(type, event)
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        )
        return port
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) {
        let reason: StopReason?
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            // Input may have been missed, so stop. There is no reason case for
            // this; .button is the plain "stop now" one.
            reason = .button
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let dx = event.getDoubleValueField(.mouseEventDeltaX), dy = event.getDoubleValueField(.mouseEventDeltaY)
            let isFromController = controller.posted(event.getIntegerValueField(.eventSourceUnixProcessID))
            let time = ProcessInfo.processInfo.systemUptime
            guard mouse.counts(dx: dx, dy: dy, isFromController: isFromController, at: time) else { return }
            reason = detector.mouse(dx: dx, dy: dy, isFromController: isFromController, at: time)
        case .keyDown:
            // Nothing about any other key is kept.
            guard event.getIntegerValueField(.keyboardEventKeycode) == Self.escapeKeyCode,
                  event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return }
            reason = detector.escape(
                isFromController: controller.posted(event.getIntegerValueField(.eventSourceUnixProcessID)),
                at: ProcessInfo.processInfo.systemUptime
            )
        default:
            return
        }
        if let reason { latch.stop(reason) }
    }
}
