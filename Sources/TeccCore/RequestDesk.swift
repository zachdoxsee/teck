import Foundation

/// The life of a request, from the moment it is sent until the app is ready for
/// the next one. One at a time.
@MainActor
public final class RequestDesk {
    /// What a request needs, in the order in which it is asked for.
    public struct Parts {
        var key: () async throws -> String?
        /// The names of macOS access that is missing.
        var missingAccess: () -> [String]
        /// Starts the controller if it is not running.
        var control: () async throws -> any MacControl
        /// Ends a start of the controller that is under way.
        var cancelControl: () -> Void
        /// Whether the controller has not ended since.
        var isControlRunning: () -> Bool
        /// Begins to watch for the user taking over. Nil if that works, otherwise
        /// the name of the access that is missing for it.
        var startWatching: () -> String?
        var isWatching: () -> Bool
        var stopWatching: () -> Void
        var run: (_ request: String, _ key: String, _ control: any MacControl) async -> AsyncStream<Progress>

        public init(
            key: @escaping () async throws -> String?, missingAccess: @escaping () -> [String],
            control: @escaping () async throws -> any MacControl, cancelControl: @escaping () -> Void,
            isControlRunning: @escaping () -> Bool, startWatching: @escaping () -> String?,
            isWatching: @escaping () -> Bool, stopWatching: @escaping () -> Void,
            run: @escaping (_ request: String, _ key: String, _ control: any MacControl) async -> AsyncStream<Progress>
        ) {
            self.key = key
            self.missingAccess = missingAccess
            self.control = control
            self.cancelControl = cancelControl
            self.isControlRunning = isControlRunning
            self.startWatching = startWatching
            self.isWatching = isWatching
            self.stopWatching = stopWatching
            self.run = run
        }
    }

    public enum Phase: Sendable { case idle, preparing, running, ending }

    public private(set) var phase = Phase.idle
    public var onPhase: (Phase) -> Void = { _ in }
    public var onProgress: (Progress) -> Void = { _ in }
    /// Called directly before the latch is released, which takes back an earlier stop.
    public var onRelease: () -> Void = {}

    private let latch: StopLatch
    private let parts: Parts
    private let sleep: @Sendable (Duration) async throws -> Void
    private var work: Task<Void, Never>?
    /// Why it was stopped before the task began, when the latch does not count yet.
    private var stoppedEarly: StopReason?
    private var wasStopped: Bool { stoppedEarly != nil }

    public convenience init(latch: StopLatch, parts: Parts) {
        self.init(latch: latch, parts: parts) { try await Task.sleep(for: $0) }
    }

    init(latch: StopLatch, parts: Parts, sleep: @escaping @Sendable (Duration) async throws -> Void) {
        self.latch = latch
        self.parts = parts
        self.sleep = sleep
    }

    /// False if a request is still under way, or there is nothing to send.
    @discardableResult
    public func send(_ request: String) -> Bool {
        let request = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard phase == .idle, !request.isEmpty else { return false }
        stoppedEarly = nil
        enter(.preparing)
        work = Task {
            await carryOut(request)
            if let stoppedEarly { onProgress(.stopped(stoppedEarly)) }
            enter(.idle)
        }
        return true
    }

    /// Ends the present request, also while it is only being prepared. That can
    /// take a while, for example until the user has answered a question of
    /// macOS, so `.stopped` comes only once it is over.
    public func stop(_ reason: StopReason) {
        switch phase {
        case .idle: return
        case .preparing:
            stoppedEarly = reason
            enter(.ending)
            parts.cancelControl()
        case .running, .ending: break
        }
        latch.stop(reason)
    }

    /// Returns when no request is under way, or after this time.
    public func waitForEnd(atMost limit: Duration) async {
        guard let work, phase != .idle else { return }
        let (ends, end) = AsyncStream.makeStream(of: Void.self)
        Task {
            await work.value
            end.yield()
        }
        let timer = Task {
            try? await Task.sleep(for: limit)
            end.yield()
        }
        for await _ in ends { break }
        timer.cancel()
    }

    private func enter(_ next: Phase) {
        phase = next
        onPhase(next)
    }

    private struct Missing: LocalizedError { let errorDescription: String? }

    private func carryOut(_ request: String) async {
        let control: any MacControl, stream: AsyncStream<Progress>
        do {
            guard let key = try await parts.key(), !key.isEmpty else {
                throw Missing(errorDescription: "There is no Gemini key yet. Paste one in the Tecc window.")
            }
            if wasStopped { return }
            let missing = parts.missingAccess()
            guard missing.isEmpty else {
                throw Missing(errorDescription: "Tecc is missing access: \(missing.joined(separator: ", ")). "
                    + "Choose Request Access in the Tecc window.")
            }
            control = try await parts.control()
            if wasStopped { return }
            if let access = parts.startWatching() {
                throw Missing(errorDescription: "Tecc cannot tell when you take over, so it did not start. "
                    + "Allow Tecc in System Settings, Privacy & Security, \(access).")
            }
            // Nothing may wait between these checks and `resumeByUser()`: it
            // takes back the stop that an end of the controller has caused. From
            // there on, the latch keeps the stops.
            guard parts.isControlRunning() else {
                parts.stopWatching()
                throw Missing(errorDescription: "The controller ended while it was starting. Try again.")
            }
            onRelease()
            latch.resumeByUser()
            enter(.running)
            stream = await parts.run(request, key, control)
        } catch {
            if !wasStopped { onProgress(.failed(error.localizedDescription)) }
            return
        }

        let watch = Task {
            while (try? await sleep(.seconds(1))) != nil {
                if !parts.isWatching() { latch.stop(.button) }
            }
        }
        // An action can still be under way at the end. It is not left to go on
        // while the model and the sharing close, which can take seconds.
        var cancelling: Task<Void, Never>?
        for await progress in stream {
            onProgress(progress)
            if progress.isEnd, cancelling == nil { cancelling = Task { await control.cancelAll() } }
        }
        watch.cancel()
        enter(.ending)
        await cancelling?.value
        await control.cancelAll()
        parts.stopWatching()
    }
}
