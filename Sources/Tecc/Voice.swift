import AppKit
import TeccCore

/// Talking to Tecc, and its spoken answers. The bar shows what it hears.
@MainActor
final class Voice {
    let speech = SpeechModel()
    private let answers = SpokenAnswer(player: Speaker(), mac: SystemVoice())
    private let bar: Bar
    private let open: () -> Void
    private let stop: () -> Void
    /// False if it could not be sent.
    private let send: (String) async -> Bool
    private var sending: Task<Void, Never>?
    private lazy var talk = TalkSession(.init(
        access: MicrophonePermission.current, askAccess: MicrophonePermission.ask,
        makeListener: { [speech] in Listener(speech: speech) }
    ))
    private lazy var escape = EscapeWatch { [unowned self] in silence() }
    private var observers: [any NSObjectProtocol] = []

    /// The bar belongs to the user's words, not to the request that they ended.
    private(set) var isListening = false

    init(bar: Bar, open: @escaping () -> Void, stop: @escaping () -> Void, send: @escaping (String) async -> Bool) {
        (self.bar, self.open, self.stop, self.send) = (bar, open, stop, send)
        talk.onNews = { [unowned self] in heard($0) }
        answers.onChange = { [unowned self] in
            self.bar.isSpeaking = $0
            watchEscape()
        }
        // Neither the microphone nor a voice stays on while nobody is there.
        for name in [
            NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.silence() } })
        }
    }

    isolated deinit { observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver) }

    /// Neither turns the microphone on nor downloads anything.
    func prepare() { Task { await speech.prepare() } }

    func press(at time: TimeInterval) { talk.press(at: time) }
    func release(at time: TimeInterval) { talk.release(at: time) }

    func say(_ answer: String, with voice: any StreamedVoice) {
        // Never into the open microphone.
        if talk.phase == .idle { answers.speak(answer, with: voice) }
    }

    /// The user's words became a request, which has the bar from here on.
    func requestBegan() {
        isListening = false
        hush()
    }

    /// Ends only the answer that is being said.
    func hush() {
        answers.silence()
        watchEscape()
    }

    /// Ends listening and speaking. Nothing that was heard is sent.
    func silence() {
        sending?.cancel()
        talk.cancel()
        answers.silence()
        if isListening {
            isListening = false
            bar.hide()
        }
        watchEscape()
    }

    private func heard(_ news: TalkSession.News) {
        switch news {
        case .pressed:
            sending?.cancel()
            answers.silence()
        case .tapped:
            isListening = false
            open()
        case .listening:
            isListening = true
            // The task was still running until now, and may have answered.
            answers.silence()
            stop()
            bar.listen()
        case .text(let text): bar.update { $0.hears(text) }
        case .loudness(let level): bar.model.loudness = level
        case .problem(let text): tell(text)
        case .said(let text):
            sending = Task { [weak self] in
                guard let self else { return }
                let isSent = await send(text)
                guard !Task.isCancelled else { return }
                if !isSent { tell("Tecc is still ending the last request. Try again.") }
            }
        }
        watchEscape()
    }

    private func tell(_ problem: String) {
        isListening = false
        bar.tell(problem)
    }

    /// While a request runs, Esc is watched anyway.
    private func watchEscape() { escape.isOn = answers.isSpeaking || talk.phase != .idle }
}
