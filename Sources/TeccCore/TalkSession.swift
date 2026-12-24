import Foundation

/// What comes from the microphone while the key is down.
public enum Heard: Sendable {
    /// Everything said so far, not only the latest words.
    case text(String)
    /// From 0 to 1.
    case loudness(Double)
    /// It cannot listen, or not any more.
    case failed(any Error)
}

/// One recording, from turning the microphone on to the final text. It is used
/// once, so that a late answer never mixes with the next recording.
@MainActor
public protocol Listening: AnyObject {
    /// Turns the microphone on. Returns at once.
    func start(_ tell: @escaping @MainActor (Heard) -> Void)
    /// Turns the microphone off, and returns everything that was said up to
    /// this moment, in seconds since the Mac started.
    func finish(at end: TimeInterval) async throws -> String
    /// Turns the microphone off and throws the sound away. Safe at any time.
    func cancel()
}

public enum MicrophoneAccess: Sendable { case granted, undecided, refused }

/// Turns pressing, holding and letting go of the key into a request in words.
///
/// The microphone goes on with the press, so that the first word is not lost,
/// although only holding the key means talking.
@MainActor
public final class TalkSession {
    public struct Parts {
        var access: () -> MicrophoneAccess
        /// Lets macOS ask the user. True if they allow it.
        var askAccess: () async -> Bool
        var makeListener: () -> any Listening

        public init(
            access: @escaping () -> MicrophoneAccess, askAccess: @escaping () async -> Bool,
            makeListener: @escaping () -> any Listening
        ) {
            self.access = access
            self.askAccess = askAccess
            self.makeListener = makeListener
        }
    }

    public enum Phase: Sendable { case idle, pressed, asking, listening, writing }

    public enum News: Sendable, Equatable {
        /// The key went down. Tecc has to be silent from here on.
        case pressed
        /// It was only a tap: the bar opens for typing.
        case tapped
        /// The key is held, so the user is talking.
        case listening
        /// The key is held, but macOS asks the user first whether Tecc may listen.
        case asking
        case text(String)
        case loudness(Double)
        /// The key was let go, and this is what the user said. It comes once.
        case said(String)
        /// The key was let go, and there were no words.
        case nothing
        /// Nothing is sent. The text is for the user.
        case problem(String)
    }

    static let holdTime = Duration.milliseconds(250)
    /// Far longer than it ever takes.
    static let writingLimit = Duration.seconds(4)
    /// In case macOS never says that the key was let go, for example because
    /// the screen was locked: the microphone must not stay on.
    static let longestTalk = Duration.seconds(120)

    static let refused = "Tecc may not use the microphone. Turn it on in System Settings, Privacy & Security, "
        + "Microphone. You can still type."
    static let allowed = "Tecc can hear you now. Hold Option-Space again and talk."
    static let tookTooLong = "That did not become text in time. Try again, or type it."
    static let talkedTooLong = "Tecc stopped listening after two minutes. Try a shorter request."

    public private(set) var phase = Phase.idle
    public var onNews: (News) -> Void = { _ in }

    private let parts: Parts
    private let sleep: @Sendable (Duration) async throws -> Void
    private var listener: (any Listening)?
    private var pressedAt = 0.0
    /// What came before it was clear that the key is held.
    private var early: Heard?
    private var timer: Task<Void, Never>?
    /// Changes with every press and every end, so that late answers are noticed.
    private var turn = 0

    public convenience init(_ parts: Parts) {
        self.init(parts) { try await Task.sleep(for: $0) }
    }

    init(_ parts: Parts, sleep: @escaping @Sendable (Duration) async throws -> Void) {
        self.parts = parts
        self.sleep = sleep
    }

    /// `time` is when it happened, in seconds since the Mac started. That is not
    /// always now: a busy app gets the press and the release late.
    public func press(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        end()
        phase = .pressed
        pressedAt = time
        let turn = turn
        if parts.access() == .granted {
            let listener = parts.makeListener()
            self.listener = listener
            listener.start { [weak self] in self?.heard($0, in: turn) }
        }
        after(Self.holdTime) { $0.hold() }
        onNews(.pressed)
    }

    public func release(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if phase == .pressed {
            guard .seconds(time - pressedAt) >= Self.holdTime else {
                end()
                return onNews(.tapped)
            }
            hold()
        }
        if phase == .listening { write(upTo: time) }
    }

    /// For Esc, the stop button, and the Mac going to sleep. Tells nothing.
    public func cancel() { end() }

    private func end() {
        turn += 1
        phase = .idle
        timer?.cancel()
        timer = nil
        early = nil
        listener?.cancel()
        listener = nil
    }

    private func fail(_ why: String) {
        end()
        onNews(.problem(why))
    }

    /// Does it later, unless this press is over by then.
    private func after(_ time: Duration, _ action: @escaping @MainActor (TalkSession) -> Void) {
        timer?.cancel()
        let turn = turn
        timer = Task { [weak self, sleep] in
            guard (try? await sleep(time)) != nil, !Task.isCancelled, let self, self.turn == turn else { return }
            action(self)
        }
    }

    private func hold() {
        guard phase == .pressed else { return }
        guard listener != nil else { return askForAccess() }
        phase = .listening
        after(Self.longestTalk) { $0.fail(Self.talkedTooLong) }
        let turn = turn
        onNews(.listening)
        if let early, self.turn == turn { heard(early, in: turn) }
    }

    /// Only now, because a tap is for typing and needs no microphone.
    private func askForAccess() {
        guard parts.access() == .undecided else { return fail(Self.refused) }
        phase = .asking
        timer?.cancel()
        let turn = turn
        onNews(.asking)
        guard self.turn == turn else { return }
        Task {
            let isAllowed = await parts.askAccess()
            // The key was let go to answer, so there is nothing to send yet.
            if self.turn == turn { fail(isAllowed ? Self.allowed : Self.refused) }
        }
    }

    private func heard(_ heard: Heard, in turn: Int) {
        guard turn == self.turn else { return }
        switch (phase, heard) {
        case (.pressed, .loudness): break
        case (.pressed, _): early = heard
        // The end of a recording also ends its sound, which is no failure.
        case (.listening, .failed(let error)): fail(error.localizedDescription)
        case (.listening, .loudness(let level)): onNews(.loudness(level))
        case (.listening, .text(let text)), (.writing, .text(let text)): onNews(.text(text))
        default: break
        }
    }

    private func write(upTo time: TimeInterval) {
        guard let listener else { return }
        phase = .writing
        // Half a request could mean something else, so it is not sent.
        after(Self.writingLimit) { $0.fail(Self.tookTooLong) }
        let turn = turn
        Task {
            let result: Result<String, any Error>
            do { result = .success(try await listener.finish(at: time)) } catch { result = .failure(error) }
            guard self.turn == turn else { return }
            switch result {
            case .success(let text) where Transcript.hasWords(text):
                end()
                onNews(.said(text))
            case .success:
                end()
                onNews(.nothing)
            case .failure(let error): fail(error.localizedDescription)
            }
        }
        onNews(.loudness(0))
    }
}
