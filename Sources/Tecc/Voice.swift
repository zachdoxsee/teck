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
    /// Whether a request is under way.
    private let isBusy: () -> Bool
    /// False if it could not be sent.
    private let send: (String) async -> Bool
    private var sending: Task<Void, Never>?
    private lazy var talk = TalkSession(.init(
        access: MicrophonePermission.current, askAccess: MicrophonePermission.ask,
        makeListener: { [speech] in Listener(speech: speech) }
    ))
    private lazy var escape = EscapeWatch { [unowned self] in
        silence()
        stop()
        bar.requestStopped()
    }
    private var observers: [(NotificationCenter, any NSObjectProtocol)] = []

    /// The bar belongs to the user's words, or to what came of them, and not to
    /// the request that they ended.
    private(set) var hasBar = false
    private var isPreparing = false
    private var isClosed = false

    /// The microphone stays on between requests, and the user just talks.
    private(set) var staysOn = false
    private var resuming: Task<Void, Never>?
    /// Why nobody can be talking to Tecc right now.
    private var away: Set<Absence> = []
    private enum Absence { case asleep, locked, otherUser }
    /// When listening failed lately.
    private var failures: [ContinuousClock.Instant] = []

    init(bar: Bar, open: @escaping () -> Void, stop: @escaping () -> Void, isBusy: @escaping () -> Bool, send: @escaping (String) async -> Bool) {
        (self.bar, self.open, self.stop, self.isBusy, self.send) = (bar, open, stop, isBusy, send)
        bar.onRest = { [unowned self] in resumeSoon() }
        talk.onNews = { [unowned self] in heard($0) }
        answers.onChange = { [unowned self] in
            self.bar.isSpeaking = $0
            watchEscape()
            if !$0 { resumeSoon() }
        }
        // Neither the microphone nor a voice stays on while nobody is there.
        let mac = NSWorkspace.shared.notificationCenter
        watch(mac, NSWorkspace.willSleepNotification, .asleep, begins: true)
        watch(mac, NSWorkspace.screensDidSleepNotification, .asleep, begins: true)
        watch(mac, NSWorkspace.screensDidWakeNotification, .asleep, begins: false)
        watch(mac, NSWorkspace.sessionDidResignActiveNotification, .otherUser, begins: true)
        watch(mac, NSWorkspace.sessionDidBecomeActiveNotification, .otherUser, begins: false)
        let all = DistributedNotificationCenter.default()
        watch(all, Notification.Name("com.apple.screenIsLocked"), .locked, begins: true)
        watch(all, Notification.Name("com.apple.screenIsUnlocked"), .locked, begins: false)
    }

    private func watch(_ center: NotificationCenter, _ name: Notification.Name, _ why: Absence, begins: Bool) {
        observers.append((center, center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if begins {
                    self.away.insert(why)
                    self.silence()
                } else {
                    self.away.remove(why)
                    self.resumeSoon()
                }
            }
        }))
    }

    isolated deinit { for (center, observer) in observers { center.removeObserver(observer) } }

    /// Neither turns the microphone on nor downloads anything.
    func prepare() { Task { await speech.prepare() } }

    func press(at time: TimeInterval) { if !isClosed { talk.press(at: time) } }
    func release(at time: TimeInterval) { talk.release(at: time) }

    /// Turns listening without the key on or off.
    func keepOn(_ staysOn: Bool) {
        guard staysOn != self.staysOn, !isClosed else { return }
        self.staysOn = staysOn
        failures = []
        if !staysOn, talk.phase == .waiting { talk.cancel() }
        bar.keepsMicrophoneOn(staysOn)
        resumeSoon()
    }

    /// Listens again, if it should and nothing else is going on. Not at once,
    /// so that the end of Tecc's own voice is not heard.
    private func resumeSoon() {
        resuming?.cancel()
        guard staysOn else { return }
        resuming = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self, staysOn, !isClosed, away.isEmpty, talk.phase == .idle, sending == nil,
                  !isBusy(), !answers.isSpeaking, !bar.isForTyping else { return }
            talk.listenWithoutKey()
        }
    }

    /// Headphones that are taken off, for example, are no reason to give up.
    private func lost(_ why: String, mayComeBack: Bool) {
        let now = ContinuousClock.now
        failures = failures.filter { now - $0 < .seconds(60) } + [now]
        guard !mayComeBack || failures.count >= 4 else { return }
        onGivingUp()
        tell(why)
    }

    /// It cannot stay on. For whoever keeps the setting.
    var onGivingUp: () -> Void = {}

    func say(_ answer: String, with voice: (any StreamedVoice)?) {
        // Never into the open microphone.
        if talk.phase == .idle { answers.speak(answer, with: voice) }
    }

    /// The user's words became a request, which has the bar from here on.
    func requestBegan() {
        endSending()
        hasBar = false
        isPreparing = true
        hush()
    }

    /// From here on, or because it is over, the request does not need this
    /// watch for Esc.
    func requestIsPrepared() {
        isPreparing = false
        watchEscape()
        resumeSoon()
    }

    /// For good, before Tecc quits.
    func close() {
        isClosed = true
        silence()
    }

    /// Ends only the answer that is being said.
    func hush() {
        answers.silence()
        watchEscape()
    }

    /// Ends listening and speaking. Nothing that was heard is sent.
    func silence() {
        endSending()
        talk.cancel()
        answers.silence()
        if hasBar {
            hasBar = false
            bar.stopped()
        }
        watchEscape()
        resumeSoon()
    }

    private func endSending() {
        sending?.cancel()
        sending = nil
    }

    private func heard(_ news: TalkSession.News) {
        switch news {
        case .pressed:
            endSending()
            answers.silence()
        case .tapped:
            hasBar = false
            open()
        case .listening:
            hasBar = true
            // The task was still running until now, and may have answered.
            answers.silence()
            stop()
            bar.listen()
        case .asking:
            stop()
            bar.requestStopped()
        case .text(let text): bar.update { $0.hears(text) }
        case .loudness(let level): bar.model.loudness = level
        case .nothing:
            stop()
            // Without the key it was most likely not meant for Tecc.
            if staysOn { bar.hide() } else { bar.heardNothing() }
        case .lost(let why, let mayComeBack): lost(why, mayComeBack: mayComeBack)
        case .problem(let text):
            stop()
            tell(text)
        case .said(let text):
            sending = Task { [weak self] in
                guard let self else { return }
                let isSent = await send(text)
                guard !Task.isCancelled else { return }
                sending = nil
                watchEscape()
                resumeSoon()
                if !isSent { tell("Tecc is still ending the last request. Try again.") }
            }
        }
        watchEscape()
        if talk.phase == .idle { resumeSoon() }
    }

    private func tell(_ problem: String) {
        hasBar = true
        bar.tell(problem)
    }

    /// While a request runs, Esc is watched anyway.
    private func watchEscape() {
        escape.isOn = answers.isSpeaking || ![.idle, .waiting].contains(talk.phase) || sending != nil || isPreparing
    }
}
