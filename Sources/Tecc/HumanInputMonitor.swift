import CoreGraphics
import Foundation
import Synchronization
import TeccCore

/// Watches the real mouse and keyboard while a task runs, and stops the latch
/// when the person takes over. It only listens: no event is changed or kept.
///
/// No task may start unless `start()` returned true.
@MainActor
final class HumanInputMonitor {
    private let latch: StopLatch
    private var tap: TapThread?

    init(latch: StopLatch) {
        self.latch = latch
    }

    isolated deinit {
        stop()
    }

    var isRunning: Bool {
        tap?.isEnabled ?? false
    }

    /// False when macOS does not let Tecc create the event tap.
    func start() -> Bool {
        if isRunning { return true }
        stop()
        tap = TapThread(latch: latch)
        return tap != nil
    }

    func stop() {
        tap?.stop()
        tap = nil
    }
}

/// One event tap, served by its own thread so that a busy app cannot delay it.
private final class TapThread: Sendable {
    /// @unchecked because Core Foundation types are not marked Sendable.
    /// Both are only read or used inside `running`'s lock after they are
    /// stored, and the calls made on them there are safe from any thread.
    private struct Running: @unchecked Sendable {
        let port: CFMachPort
        let runLoop: CFRunLoop
    }

    private let running = Mutex<Running?>(nil)
    private let finished = DispatchSemaphore(value: 0)

    /// Returns when the tap is listening, or nil if it cannot be created.
    init?(latch: StopLatch) {
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            defer { finished.signal() }
            let handler = TapHandler(latch: latch)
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
    private var detector = HumanInputDetector()
    private var port: CFMachPort?

    init(latch: StopLatch) {
        self.latch = latch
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
            reason = detector.mouse(
                dx: event.getDoubleValueField(.mouseEventDeltaX),
                dy: event.getDoubleValueField(.mouseEventDeltaY),
                sourcePID: event.getIntegerValueField(.eventSourceUnixProcessID),
                at: ProcessInfo.processInfo.systemUptime
            )
        case .keyDown:
            // Nothing about any other key is kept.
            guard event.getIntegerValueField(.keyboardEventKeycode) == Self.escapeKeyCode,
                  event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return }
            reason = detector.escape(
                sourcePID: event.getIntegerValueField(.eventSourceUnixProcessID),
                at: ProcessInfo.processInfo.systemUptime
            )
        default:
            return
        }
        if let reason { latch.stop(reason) }
    }
}
