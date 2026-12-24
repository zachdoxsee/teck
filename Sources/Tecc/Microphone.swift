import AVFoundation
import TeccCore

typealias SoundStream = AsyncThrowingStream<AVReadOnlyAudioPCMBuffer, any Error>

/// Sound as it comes in, piece by piece.
protocol SoundSource: Sendable {
    /// Turns it on. The stream keeps every piece until it is read. It ends when
    /// the source is turned off, and throws when the source fails by itself.
    func start() async throws -> SoundStream
    /// Turns it off. With a time, in seconds since the Mac started, the sound up
    /// to then is still waited for, which takes about a tenth of a second.
    func stop(after end: TimeInterval?) async
}

/// The microphone that is chosen in System Settings, for one recording. An actor,
/// because turning it on takes a while and must not hold up the app.
actor Microphone: SoundSource {
    struct Missing: LocalizedError { let errorDescription: String? = "Tecc cannot find a microphone." }

    /// The shortest pieces that macOS gives.
    private static let piece = 0.1
    private static let mostRestarts = 5

    private var engine: AVAudioEngine?
    private var changes: (any NSObjectProtocol)?
    private var restarts = 0
    private var isOver = false
    /// How far the sound has come, by the clock of the Mac.
    private var heardUntil: TimeInterval = 0
    private let sound = SoundStream.makeStream(of: AVReadOnlyAudioPCMBuffer.self)

    func start() throws -> SoundStream {
        // It can have been turned off before its turn came.
        guard !isOver else { return sound.stream }
        do { try open() } catch {
            close(error)
            throw error
        }
        return sound.stream
    }

    func stop(after end: TimeInterval?) async {
        if let end {
            // The latest sound is still in a piece that is being filled.
            let limit = ContinuousClock.now + .milliseconds(200)
            while !isOver, engine != nil, heardUntil < end, ContinuousClock.now < limit {
                try? await Task.sleep(for: .milliseconds(5))
                if Task.isCancelled { break }
            }
        }
        close()
    }

    isolated deinit { close() }

    private func open() throws {
        let engine = AVAudioEngine()
        self.engine = engine
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw Missing() }
        let piece = sound.continuation
        try input.installAudioTap(
            onBus: 0, bufferSize: AVAudioFrameCount(format.sampleRate * Self.piece), format: format
        ) { [weak self] buffer, time in
            piece.yield(buffer)
            let start = time.isHostTimeValid ? AVAudioTime.seconds(forHostTime: time.hostTime) : 0
            let end = start + Double(buffer.frameLength) / buffer.format.sampleRate
            Task { await self?.heard(until: end) }
        }
        // For example, headphones are connected or taken off while the user
        // talks. macOS then stops the engine, and the format can be different.
        changes = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in Task { await self?.reopen() } }
        engine.prepare()
        try engine.start()
    }

    private func heard(until end: TimeInterval) { heardUntil = max(heardUntil, end) }

    private func reopen() {
        // Some microphones report a change just by being turned on.
        guard !isOver, engine?.isRunning == false else { return }
        restarts += 1
        shut()
        do {
            guard restarts <= Self.mostRestarts else { throw Missing() }
            try open()
        } catch { close(error) }
    }

    private func shut() {
        if let changes { NotificationCenter.default.removeObserver(changes) }
        changes = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
    }

    /// An error tells that words are missing, so that half a request is not sent.
    private func close(_ error: (any Error)? = nil) {
        isOver = true
        shut()
        sound.continuation.finish(throwing: error)
    }
}

enum MicrophonePermission {
    static func current() -> MicrophoneAccess {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .granted
        case .notDetermined: .undecided
        default: .refused
        }
    }

    /// Shows macOS's own question, the first time.
    static func ask() async -> Bool { await AVCaptureDevice.requestAccess(for: .audio) }
}
