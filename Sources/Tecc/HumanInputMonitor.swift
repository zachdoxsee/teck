import CoreGraphics
import Foundation
import Synchronization
import TeccCore

/// Watches the real mouse and keyboard while a task runs, and tells `Takeover`
/// when the person uses them. It only listens: no event is changed or kept.
///
/// No task may start unless `start()` returned true.
///
/// `onChange` of `Takeover`, and `onStop` of the latch after Esc, run on the tap
/// thread. They must be quick and must never wait for the main thread: `stop()`
/// here blocks the main actor until the tap thread ends.
/// `Task { @MainActor in ... }` is the safe way to reach the main actor.
@MainActor
final class HumanInputMonitor {
    private let latch: StopLatch
    private let takeover: Takeover
    private let controller: ControllerGroup
    /// Where Tecc's bar is, in the coordinates of `Display`.
    private let bar = BarPlace()
    private var tap: TapThread?

    /// What `controller` posted never counts, and neither do clicks on Tecc's
    /// own windows.
    init(latch: StopLatch, takeover: Takeover, controller: ControllerGroup) {
        self.latch = latch
        self.takeover = takeover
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
        tap = TapThread(latch: latch, takeover: takeover, controller: controller, bar: bar)
        if isRunning { return true }
        stop()
        return false
    }

    func stop() {
        tap?.stop()
        tap = nil
    }

    /// Call it often while a task runs, as the bar moves. Nil when it is hidden.
    func barIs(at frame: CGRect?) { bar.frame.withLock { $0 = frame ?? .null } }
}

/// The tap's thread cannot ask the bar itself.
private final class BarPlace: Sendable { let frame = Mutex(CGRect.null) }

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
    init?(latch: StopLatch, takeover: Takeover, controller: ControllerGroup, bar: BarPlace) {
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in
            defer { finished.signal() }
            let handler = TapHandler(latch: latch, takeover: takeover, controller: controller, bar: bar)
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
    private static let spaceKeyCode: Int64 = 49
    private static let moves: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
    private static let clicks: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown]

    private let latch: StopLatch
    private let takeover: Takeover
    private let controller: ControllerGroup
    private let bar: BarPlace
    private var port: CFMachPort?

    init(latch: StopLatch, takeover: Takeover, controller: ControllerGroup, bar: BarPlace) {
        self.latch = latch
        self.takeover = takeover
        self.controller = controller
        self.bar = bar
    }

    func makePort() -> CFMachPort? {
        let types = Self.moves + Self.clicks + [.scrollWheel, .keyDown]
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
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            // Input may have been missed, so stop. There is no reason case for
            // this; .button is the plain "stop now" one.
            latch.stop(.button)
            return
        }
        // Tecc's own input is the most frequent here while it works.
        guard !controller.posted(event.getIntegerValueField(.eventSourceUnixProcessID)) else { return }
        let time = ProcessInfo.processInfo.systemUptime
        switch type {
        case _ where Self.moves.contains(type):
            let dx = event.getDoubleValueField(.mouseEventDeltaX), dy = event.getDoubleValueField(.mouseEventDeltaY)
            takeover.mouse(dx: dx, dy: dy, isFromController: false, at: time)
        case _ where Self.clicks.contains(type):
            if !isOnTecc(event.location) { takeover.userActs(isFromController: false, at: time) }
        case .scrollWheel:
            // A trackpad goes on by itself after a swipe, and says so. It also
            // reports fingers that only rest on it.
            let isMoving = [.scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2]
                .contains { event.getIntegerValueField($0) != 0 }
            guard isMoving, event.getIntegerValueField(.scrollWheelEventMomentumPhase) == 0,
                  !isOnTecc(event.location) else { return }
            takeover.userActs(isFromController: false, at: time)
        case .keyDown:
            // A key that is held down from before the request is not a new one.
            guard event.getIntegerValueField(.keyboardEventAutorepeat) == 0 else { return }
            // Option-Space is for Tecc, which opens the bar or listens.
            let held = event.flags.intersection([.maskAlternate, .maskCommand, .maskControl, .maskShift])
            if event.getIntegerValueField(.keyboardEventKeycode) == Self.spaceKeyCode, held == .maskAlternate { return }
            // Nothing about any other key is kept.
            if event.getIntegerValueField(.keyboardEventKeycode) == Self.escapeKeyCode {
                takeover.escape(isFromController: false)
            } else {
                takeover.userActs(isFromController: false, at: time)
            }
        default:
            return
        }
    }

    /// Whether a click there lands in one of Tecc's own windows.
    private func isOnTecc(_ point: CGPoint) -> Bool {
        if bar.frame.withLock({ $0.contains(point) }) { return true }
        let own = getpid()
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        // Tecc's arrow lies over everything, but lets clicks through.
        let top = (list as? [[String: Any]])?.first { window in
            let isOwn = window[kCGWindowOwnerPID as String] as? pid_t == own
            guard !isOwn || window[kCGWindowLayer as String] as? Int == 0,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary else { return false }
            return CGRect(dictionaryRepresentation: bounds)?.contains(point) == true
        }
        return top?[kCGWindowOwnerPID as String] as? pid_t == own
    }
}
