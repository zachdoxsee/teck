import Foundation

/// A voice whose sound comes in pieces, while the rest is still being made.
public protocol StreamedVoice: Sendable {
    /// Samples of 16 bits, little-endian, 24,000 a second, one channel. Each
    /// piece holds whole samples.
    func samples(for text: String) -> AsyncThrowingStream<Data, any Error>
}

/// Plays such samples.
@MainActor
public protocol SoundPlayer: AnyObject {
    /// Gets ready, without a sound.
    func start() throws
    /// False if it cannot be heard, for example because the loudspeaker is gone.
    func play(_ samples: Data) -> Bool
    /// Returns when everything has been heard, or after `stop()`.
    func finish() async
    /// Silent on return. Safe at any time.
    func stop()
}

/// The Mac's own voice.
@MainActor
public protocol MacVoice: AnyObject {
    /// Returns when everything has been said, or after `stop()`.
    func speak(_ text: String) async
    /// Silent on return. Safe at any time.
    func stop()
}

/// Says the answer to a question the user asked. Nothing else in Tecc makes a
/// sound, so only such an answer may be given to it.
///
/// Google's voice speaks if it begins in time, otherwise the Mac's own does.
/// Once one of them has begun, the other stays silent until the next answer.
@MainActor
public final class SpokenAnswer {
    static let patience = Duration.milliseconds(1500)
    /// Far more than three sentences. More would be neither short nor cheap.
    static let longest = 1000

    private enum Speaking { case nobody, waiting, google, mac }

    public var isSpeaking: Bool { speaking != .nobody }
    /// Called when that changes, so that the bar stays while Tecc speaks.
    public var onChange: (_ isSpeaking: Bool) -> Void = { _ in }

    private let player: any SoundPlayer
    private let mac: any MacVoice
    private let sleep: @Sendable (Duration) async throws -> Void
    private var speaking = Speaking.nobody {
        didSet { if (oldValue == .nobody) != (speaking == .nobody) { onChange(isSpeaking) } }
    }
    private var work: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    /// Changes with every answer and every stop, so that late sound is noticed.
    private var turn = 0

    public convenience init(player: any SoundPlayer, mac: any MacVoice) {
        self.init(player: player, mac: mac) { try await Task.sleep(for: $0) }
    }

    init(player: any SoundPlayer, mac: any MacVoice, sleep: @escaping @Sendable (Duration) async throws -> Void) {
        self.player = player
        self.mac = mac
        self.sleep = sleep
    }

    /// Without `voice`, for example because there is no key, the Mac speaks.
    public func speak(_ answer: String, with voice: (any StreamedVoice)?) {
        silence()
        let text = Self.short(answer)
        guard Transcript.hasWords(text) else { return }
        turn += 1
        let turn = turn
        speaking = .waiting
        guard self.turn == turn else { return }
        guard let voice else { return useMac(text) }

        // Asked first, because getting the loudspeaker ready takes a moment.
        let samples = voice.samples(for: text)
        let began = ContinuousClock.now
        do { try player.start() } catch { return useMac(text) }
        // A slow loudspeaker counts as waiting too.
        let left = max(.zero, Self.patience - (ContinuousClock.now - began))
        deadline = Task { [weak self, sleep] in
            guard (try? await sleep(left)) != nil, !Task.isCancelled, let self, self.turn == turn,
                  speaking == .waiting else { return }
            useMac(text)
        }
        work = Task { [weak self] in
            do {
                for try await piece in samples where !piece.isEmpty {
                    guard let self, self.turn == turn, speaking == .waiting || speaking == .google else { return }
                    let isHeard = player.play(piece)
                    guard speaking == .waiting else { continue }
                    guard isHeard else { return useMac(text) }
                    speaking = .google
                    deadline?.cancel()
                }
            } catch {}
            guard let self, self.turn == turn else { return }
            switch speaking {
            case .waiting: useMac(text)
            // Also when the end is missing: a second voice would say the first
            // part again, and the text is on the screen.
            case .google:
                await player.finish()
                if self.turn == turn { silence() }
            case .mac, .nobody: break
            }
        }
    }

    /// Ends all sound at once, and sound that is still on its way.
    public func silence() {
        turn += 1
        deadline?.cancel()
        work?.cancel()
        (deadline, work) = (nil, nil)
        player.stop()
        mac.stop()
        speaking = .nobody
    }

    /// From here on, whatever still comes from Google is left out.
    private func useMac(_ text: String) {
        deadline?.cancel()
        work?.cancel()
        player.stop()
        speaking = .mac
        let turn = turn
        work = Task { [weak self, mac] in
            // A stop can come before this begins.
            guard !Task.isCancelled else { return }
            await mac.speak(text)
            if let self, self.turn == turn { silence() }
        }
    }

    private static func short(_ text: String) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count > longest else { return text }
        let start = text.prefix(longest)
        // Not in the middle of a sentence, or at least not of a word.
        let end = start.lastIndex { ".!?".contains($0) }.map(start.index(after:)) ?? start.lastIndex(of: " ")
        return String(start[..<(end ?? start.endIndex)])
    }
}
