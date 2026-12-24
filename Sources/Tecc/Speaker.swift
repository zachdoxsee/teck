import AppKit
import AVFoundation
import TeccCore

/// Plays Google's voice while it is still coming in.
@MainActor
final class Speaker: SoundPlayer {
    private static let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!

    /// Made for each answer, so that it uses the loudspeaker of that moment.
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var changes: (any NSObjectProtocol)?
    /// The pieces that have not been heard yet.
    private var waiting = 0
    private var length = 0.0

    func start() throws {
        stop()
        let engine = AVAudioEngine(), node = AVAudioPlayerNode()
        engine.attach(node)
        // The mixer fits it to the loudspeaker.
        try engine.connectNode(node, to: engine.mainMixerNode, format: Self.format)
        engine.prepare()
        try engine.start()
        try node.playAudio()
        (self.engine, self.node) = (engine, node)
        // The loudspeaker changed, which stops the engine. Going on somewhere
        // else could be loud in the wrong place, and the text is on the screen.
        changes = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            // Later, because the engine must not go away while it reports this.
            Task { @MainActor in if let self, self.node === node, self.engine?.isRunning == false { self.stop() } }
        }
    }

    func play(_ samples: Data) -> Bool {
        let count = samples.count / 2
        guard let engine, engine.isRunning, let node, count > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: Self.format, frameCapacity: AVAudioFrameCount(count)),
              let output = buffer.floatChannelData?[0] else { return false }
        buffer.frameLength = AVAudioFrameCount(count)
        samples.withUnsafeBytes { bytes in
            for index in 0..<count {
                let sample = Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))
                output[index] = Float(sample) / 32768
            }
        }
        waiting += 1
        length += Double(count) / Self.format.sampleRate
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { @Sendable [weak self] _ in
            Task { @MainActor in if let self, self.node === node { self.waiting -= 1 } }
        }
        return true
    }

    func finish() async {
        let node = node
        // In case macOS never says that a piece was heard.
        let limit = ContinuousClock.now + .seconds(length + 2)
        while let node, self.node === node, waiting > 0, ContinuousClock.now < limit {
            try? await Task.sleep(for: .milliseconds(30))
            if Task.isCancelled { return }
        }
    }

    func stop() {
        if let changes { NotificationCenter.default.removeObserver(changes) }
        changes = nil
        node?.stop()
        engine?.stop()
        (engine, node, waiting, length) = (nil, nil, 0, 0)
    }
}

/// The voice that macOS has for the Mac's language.
@MainActor
final class SystemVoice: NSObject, MacVoice, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var current: AVSpeechUtterance?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String) async {
        stop()
        let utterance = AVSpeechUtterance(string: text)
        current = utterance
        synthesizer.speak(utterance)
        // Slower than anyone speaks, in case macOS never says that it ended.
        let limit = ContinuousClock.now + .seconds(5 + Double(text.count) / 5)
        while current === utterance, ContinuousClock.now < limit, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(30))
        }
    }

    func stop() {
        current = nil
        synthesizer.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let ended = ObjectIdentifier(utterance)
        Task { @MainActor in if let current, ObjectIdentifier(current) == ended { self.current = nil } }
    }
}

/// Notices Esc in any app while Tecc speaks or listens. It only watches, so the
/// front app gets the key as well. Needs the access to Accessibility that Tecc
/// has anyway.
@MainActor
final class EscapeWatch {
    private let action: () -> Void
    private var monitors: [Any] = []

    init(action: @escaping () -> Void) { self.action = action }

    var isOn: Bool {
        get { !monitors.isEmpty }
        set {
            guard newValue != isOn else { return }
            monitors.forEach(NSEvent.removeMonitor)
            monitors = []
            guard newValue else { return }
            let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] in self?.pressed($0) }
            let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] in
                self?.pressed($0)
                return $0
            }
            monitors = [global, local].compactMap { $0 }
        }
    }

    /// Nothing about any other key is kept.
    private func pressed(_ event: NSEvent) { if event.keyCode == 53 { action() } }

    isolated deinit { monitors.forEach(NSEvent.removeMonitor) }
}
