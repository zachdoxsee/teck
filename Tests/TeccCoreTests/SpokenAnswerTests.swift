import Foundation
import Synchronization
import Testing
@testable import TeccCore

private struct Broken: Error {}

/// The test sends its sound, also after nobody listens any more.
private final class FakeVoice: StreamedVoice {
    let asked = Mutex<[String]>([])
    let isAbandoned = Mutex(false)
    private let sound = AsyncThrowingStream.makeStream(of: Data.self)
    init() { sound.continuation.onTermination = { [weak self] _ in self?.isAbandoned.withLock { $0 = true } } }
    func samples(for text: String) -> AsyncThrowingStream<Data, any Error> {
        asked.withLock { $0.append(text) }
        return sound.stream
    }
    func send(_ byte: UInt8) { sound.continuation.yield(Data([byte, 0])) }
    func end(_ error: (any Error)? = nil) { sound.continuation.finish(throwing: error) }
}

@MainActor
private final class FakePlayer: SoundPlayer {
    var isBroken = false
    var isGone = false
    var isOn = false
    var isFinishing = false
    var hasPlayedAll = false
    var played: [UInt8] = []
    func start() throws {
        if isBroken { throw Broken() }
        isOn = true
    }
    func play(_ samples: Data) -> Bool {
        #expect(isOn)
        if isGone { return false }
        played.append(samples[0])
        return true
    }
    func finish() async {
        isFinishing = true
        while isOn, !hasPlayedAll { try? await Task.sleep(for: .milliseconds(1)) }
    }
    func stop() { isOn = false }
}

@MainActor
private final class FakeMac: MacVoice {
    var said: [String] = []
    var isOn = false
    func speak(_ text: String) async {
        said.append(text)
        isOn = true
        while isOn { try? await Task.sleep(for: .milliseconds(1)) }
    }
    func stop() { isOn = false }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SpokenAnswerTests {
    @MainActor
    private final class World {
        let player = FakePlayer(), mac = FakeMac(), voice = FakeVoice()
        var isLate = false
        var waits: [Duration] = []
        var changes: [Bool] = []
        private(set) var answer: SpokenAnswer!

        init() {
            answer = SpokenAnswer(player: player, mac: mac) { [weak self] time in
                await self?.note(time)
                while await self?.isLate == false { try await Task.sleep(for: .milliseconds(1)) }
            }
            answer.onChange = { [unowned self] in changes.append($0) }
        }

        func note(_ time: Duration) { waits.append(time) }
        func until(_ condition: () -> Bool) async {
            while !condition(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
        }
        func settle() async { try? await Task.sleep(for: .milliseconds(20)) }
    }

    @Test func playsGoogleFromTheFirstPieceAndThenEnds() async {
        let world = World()
        world.answer.speak(" It is five. ", with: world.voice)
        world.voice.send(1)
        await world.until { world.player.played == [1] }
        world.isLate = true
        world.voice.send(2)
        world.voice.end()
        await world.until { world.player.isFinishing }
        #expect(world.answer.isSpeaking)
        world.player.hasPlayedAll = true
        await world.until { !world.answer.isSpeaking }
        #expect(world.voice.asked.withLock { $0 } == ["It is five."])
        #expect(world.player.played == [1, 2] && world.mac.said.isEmpty && !world.player.isOn)
        #expect(world.changes == [true, false])
    }

    @Test func theMacSpeaksWhenGoogleIsLateAndGoogleStaysSilentThen() async {
        let world = World()
        world.answer.speak("It is five.", with: world.voice)
        await world.until { !world.waits.isEmpty }
        #expect(world.waits.count == 1 && world.waits[0] <= .milliseconds(1500) && world.waits[0] > .seconds(1))
        #expect(world.mac.said.isEmpty)
        world.isLate = true
        await world.until { world.mac.isOn }
        world.voice.send(1)
        world.voice.end()
        await world.settle()
        #expect(world.player.played.isEmpty && !world.player.isOn)
        #expect(world.voice.isAbandoned.withLock { $0 })
        #expect(world.mac.said == ["It is five."] && world.answer.isSpeaking)
        world.mac.isOn = false
        await world.until { !world.answer.isSpeaking }
        #expect(world.changes == [true, false])
    }

    @Test func theMacSpeaksWhenTheLoudspeakerIsGoneBeforeGoogleBegins() async {
        let world = World()
        world.player.isGone = true
        world.answer.speak("It is five.", with: world.voice)
        world.voice.send(1)
        await world.until { world.mac.isOn }
        world.voice.send(2)
        await world.settle()
        #expect(world.mac.said == ["It is five."] && world.player.played.isEmpty)
    }

    @Test func theMacSpeaksOnceAfterAnErrorOrNoSound() async {
        for error in [Broken(), nil] {
            let world = World()
            world.answer.speak("It is five.", with: world.voice)
            world.voice.end(error)
            await world.until { world.mac.isOn }
            world.isLate = true
            await world.settle()
            #expect(world.mac.said == ["It is five."])
        }
    }

    @Test func theMacSpeaksWithoutAKeyOrALoudspeakerForGoogle() async {
        for isBroken in [false, true] {
            let world = World()
            world.player.isBroken = isBroken
            world.answer.speak("It is five.", with: isBroken ? world.voice : nil)
            await world.until { world.mac.isOn }
            #expect(world.mac.said == ["It is five."])
        }
    }

    @Test func anErrorHalfwayDoesNotBringASecondVoice() async {
        let world = World()
        world.answer.speak("It is five.", with: world.voice)
        world.voice.send(1)
        world.voice.end(Broken())
        world.player.hasPlayedAll = true
        await world.until { !world.answer.isSpeaking }
        world.isLate = true
        await world.settle()
        #expect(world.player.played == [1] && world.mac.said.isEmpty)
    }

    @Test func silenceEndsEveryVoiceAtOnce() async {
        // Before the first sound, during Google, during the Mac, and before the
        // Mac has begun.
        for stage in 0..<4 {
            let world = World()
            world.answer.speak("It is five.", with: stage == 3 ? nil : world.voice)
            if stage == 1 {
                world.voice.send(1)
                await world.until { world.player.played == [1] }
            }
            if stage == 2 {
                world.isLate = true
                await world.until { world.mac.isOn }
            }
            world.answer.silence()
            #expect(!world.player.isOn && !world.mac.isOn && !world.answer.isSpeaking)
            let (played, said) = (world.player.played, world.mac.said)
            world.isLate = true
            world.voice.send(2)
            world.voice.end()
            await world.settle()
            #expect(world.player.played == played && world.mac.said == said && !world.mac.isOn)
            #expect(world.changes == [true, false])
        }
    }

    @Test func aNewAnswerReplacesTheOneBefore() async {
        let world = World()
        world.answer.speak("First.", with: world.voice)
        world.voice.send(1)
        await world.until { world.player.played == [1] }
        let second = FakeVoice()
        world.answer.speak("Second.", with: second)
        world.voice.send(2)
        second.send(3)
        await world.until { world.player.played.count == 2 }
        await world.settle()
        #expect(world.player.played == [1, 3] && world.mac.said.isEmpty)
        world.answer.silence()
    }

    @Test func nothingToSayMakesNoSound() async {
        let world = World()
        world.answer.speak(" … ", with: world.voice)
        await world.settle()
        #expect(world.voice.asked.withLock { $0 }.isEmpty && world.mac.said.isEmpty && world.changes.isEmpty)
    }

    @Test func aVeryLongAnswerEndsWithASentence() async throws {
        let world = World()
        world.answer.speak(String(repeating: "This is it. ", count: 200), with: world.voice)
        let asked = try #require(world.voice.asked.withLock { $0 }.first)
        #expect(asked.count <= SpokenAnswer.longest && asked.count > 900 && asked.hasSuffix("it."))
        world.answer.silence()
    }
}
