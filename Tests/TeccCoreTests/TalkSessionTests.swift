import Foundation
import Testing
@testable import TeccCore

private struct Broken: LocalizedError { var errorDescription: String? = "There is no microphone." }

@MainActor
private final class FakeListener: Listening {
    var tell: (Heard) -> Void = { _ in }
    var isOn = false
    var cancels = 0
    var end: TimeInterval?
    var answer: Result<String, any Error>?

    func start(_ tell: @escaping @MainActor (Heard) -> Void) { (self.tell, isOn) = (tell, true) }
    func cancel() { (isOn, cancels) = (false, cancels + 1) }
    func finish(at end: TimeInterval) async throws -> String {
        (self.end, isOn) = (end, false)
        while answer == nil { try await Task.sleep(for: .milliseconds(1)) }
        return try answer!.get()
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct TalkSessionTests {
    @MainActor
    private final class World {
        var access = MicrophoneAccess.granted
        var allows: Bool?
        var asks = 0
        var passed: Set<Duration> = []
        var listeners: [FakeListener] = []
        var news: [TalkSession.News] = []
        private(set) var talk: TalkSession!

        init() {
            talk = TalkSession(.init(
                access: { [unowned self] in access },
                askAccess: { [unowned self] in
                    asks += 1
                    while allows == nil { try? await Task.sleep(for: .milliseconds(1)) }
                    return allows!
                },
                makeListener: { [unowned self] in
                    listeners.append(FakeListener())
                    return listeners.last!
                }
            )) { [weak self] time in
                while await self?.passed.contains(time) == false { try await Task.sleep(for: .milliseconds(1)) }
            }
            talk.onNews = { [unowned self] in news.append($0) }
        }

        func hold() async {
            talk.press(at: 10)
            passed.insert(TalkSession.holdTime)
            await until { talk.phase != .pressed }
            passed = []
        }

        func until(_ condition: () -> Bool) async {
            while !condition(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
        }

        /// Time for what should not happen.
        func settle() async { try? await Task.sleep(for: .milliseconds(20)) }
    }

    @Test func aTapThrowsTheSoundAwayAndOpensTheBar() async {
        let world = World()
        world.talk.press(at: 10)
        #expect(world.listeners.count == 1 && world.listeners[0].isOn)
        world.listeners[0].tell(.text("Uh"))
        world.talk.release(at: 10.24)
        #expect(!world.listeners[0].isOn && world.listeners[0].end == nil)
        #expect(world.news == [.pressed, .tapped])
        #expect(world.talk.phase == .idle)
    }

    @Test func holdingShowsTheWordsAndLettingGoSendsThemOnce() async {
        let world = World()
        world.talk.press(at: 10)
        // Spoken before the quarter of a second is over.
        world.listeners[0].tell(.text("Open"))
        world.passed = [TalkSession.holdTime]
        await world.until { world.talk.phase == .listening }
        world.listeners[0].tell(.loudness(0.5))
        world.listeners[0].tell(.text("Open Notes"))
        world.talk.release(at: 12)
        world.talk.release(at: 12.1)
        world.listeners[0].tell(.loudness(0.4))
        world.listeners[0].answer = .success("Open Notes.")
        await world.until { world.talk.phase == .idle }
        world.talk.release(at: 13)
        await world.settle()
        #expect(world.listeners[0].end == 12)
        #expect(world.news == [
            .pressed, .listening, .text("Open"), .loudness(0.5), .text("Open Notes"), .loudness(0), .said("Open Notes."),
        ])
    }

    @Test func aBusyAppStillTellsAHoldFromATap() async {
        let world = World()
        world.talk.press(at: 10)
        world.talk.release(at: 10.25)
        #expect(world.talk.phase == .writing)
        #expect(world.news.contains(.listening) && !world.news.contains(.tapped))
        world.talk.cancel()
    }

    @Test(arguments: ["", " ", "...", "?!"])
    func noiseSendsNothing(_ text: String) async {
        let world = World()
        await world.hold()
        world.talk.release(at: 12)
        world.listeners[0].answer = .success(text)
        await world.until { world.talk.phase == .idle }
        #expect(world.news.last == .nothing)
    }

    @Test func aStopWhileListeningOrWritingSendsNothing() async {
        for isWriting in [false, true] {
            let world = World()
            await world.hold()
            if isWriting { world.talk.release(at: 12) }
            world.talk.cancel()
            let count = world.news.count
            world.listeners[0].answer = .success("Delete it")
            world.listeners[0].tell(.text("Delete it"))
            world.talk.release(at: 12)
            await world.settle()
            #expect(world.news.count == count)
            #expect(!world.listeners[0].isOn && world.talk.phase == .idle)
        }
    }

    @Test func aNewPressDropsTheOneBefore() async {
        let world = World()
        await world.hold()
        world.talk.release(at: 12)
        world.talk.press(at: 12.1)
        world.listeners[0].answer = .success("First")
        world.listeners[0].tell(.text("First"))
        await world.settle()
        #expect(world.listeners[0].cancels == 1 && world.listeners[1].isOn)
        #expect(world.talk.phase == .pressed)
        world.talk.release(at: 13)
        world.listeners[1].answer = .success("Second")
        await world.until { world.talk.phase == .idle }
        #expect(!world.news.contains(.said("First")) && world.news.last == .said("Second"))
    }

    @Test func textThatNeverComesIsNotWaitedFor() async {
        let world = World()
        await world.hold()
        world.listeners[0].tell(.text("Delete the notes"))
        world.talk.release(at: 12)
        world.passed = [TalkSession.writingLimit]
        await world.until { world.talk.phase == .idle }
        #expect(world.listeners[0].cancels == 1)
        #expect(world.news.last == .problem(TalkSession.tookTooLong))
    }

    @Test func aLostReleaseTurnsTheMicrophoneOff() async {
        let world = World()
        await world.hold()
        world.passed = [TalkSession.longestTalk]
        await world.until { world.talk.phase == .idle }
        #expect(!world.listeners[0].isOn)
        #expect(world.news.last == .problem(TalkSession.talkedTooLong))
    }

    @Test func aFailureIsToldOnlyWhenTheKeyIsHeld() async {
        let world = World()
        world.talk.press(at: 10)
        world.listeners[0].tell(.failed(Broken()))
        world.talk.release(at: 10.1)
        #expect(world.news == [.pressed, .tapped])

        world.talk.press(at: 20)
        world.listeners[1].tell(.failed(Broken()))
        world.talk.release(at: 21)
        #expect(world.news.last == .problem("There is no microphone."))
        #expect(!world.listeners[1].isOn && world.talk.phase == .idle)
    }

    @Test func aFailureAtTheEndIsTold() async {
        let world = World()
        await world.hold()
        world.talk.release(at: 12)
        world.listeners[0].answer = .failure(Broken())
        await world.until { world.talk.phase == .idle }
        #expect(world.news.last == .problem("There is no microphone."))
    }

    @Test func accessIsAskedForAtTheFirstHoldOnly() async {
        let world = World()
        world.access = .undecided
        world.talk.press(at: 10)
        world.talk.release(at: 10.1)
        #expect(world.asks == 0 && world.news.last == .tapped)

        await world.hold()
        await world.until { world.asks == 1 }
        // Whatever runs has to end now, not once the question is answered.
        #expect(world.news.last == .asking)
        world.talk.release(at: 12)
        #expect(world.listeners.isEmpty)
        world.allows = true
        await world.until { world.talk.phase == .idle }
        #expect(world.news.last == .problem(TalkSession.allowed))
    }

    @Test func refusedAccessIsExplainedAndTypingStillWorks() async {
        let world = World()
        world.access = .refused
        await world.hold()
        #expect(world.news.last == .problem(TalkSession.refused))
        #expect(world.asks == 0 && world.listeners.isEmpty)
        world.talk.press(at: 20)
        world.talk.release(at: 20.1)
        #expect(world.news.last == .tapped)
    }

    @Test func withoutTheKeyAPauseSendsTheWords() async {
        let world = World()
        world.talk.listenWithoutKey()
        world.listeners[0].tell(.loudness(0.5))
        world.listeners[0].tell(.text(" ..."))
        #expect(world.talk.phase == .waiting && world.news.isEmpty)
        world.listeners[0].tell(.text("Open"))
        world.listeners[0].tell(.text("Open Notes"))
        await world.settle()
        #expect(world.talk.phase == .listening)
        world.passed = [TalkSession.pause]
        await world.until { world.talk.phase == .writing }
        world.listeners[0].answer = .success("Open Notes.")
        await world.until { world.talk.phase == .idle }
        #expect(world.news == [.listening, .text("Open"), .text("Open Notes"), .loudness(0), .said("Open Notes.")])
        #expect(!world.listeners[0].isOn)
    }

    @Test func theSameWordsAgainAreNoNewWords() async {
        let world = World()
        world.talk.listenWithoutKey()
        world.listeners[0].tell(.text("Open"))
        world.listeners[0].tell(.text("Open"))
        #expect(world.news == [.listening, .text("Open")])
        world.talk.cancel()
    }

    @Test func aLongSilenceBeginsANewRecording() async {
        let world = World()
        world.talk.listenWithoutKey()
        world.passed = [TalkSession.longestWait]
        await world.until { world.listeners.count > 1 }
        world.passed = []
        #expect(!world.listeners[0].isOn && world.news.isEmpty)
        world.talk.cancel()
        #expect(world.listeners.allSatisfy { !$0.isOn })
    }

    @Test func endlessTalkIsNotSent() {
        let world = World()
        world.talk.listenWithoutKey()
        world.listeners[0].tell(.text(String(repeating: "word ", count: 500)))
        #expect(world.news.last == .problem(TalkSession.wasEndless))
        #expect(!world.listeners[0].isOn && world.talk.phase == .idle)
    }

    @Test func theKeyComesBeforeListeningWithoutIt() async {
        let world = World()
        world.talk.listenWithoutKey()
        world.talk.press(at: 10)
        world.talk.listenWithoutKey()
        #expect(!world.listeners[0].isOn && world.listeners.count == 2)
        world.listeners[0].tell(.text("Late"))
        world.talk.release(at: 10.1)
        #expect(world.news == [.pressed, .tapped])
    }

    @Test func aFailureWithoutTheKeyMayPass() {
        let world = World()
        world.talk.listenWithoutKey()
        world.listeners[0].tell(.failed(Broken()))
        #expect(world.news == [.lost("There is no microphone.", mayComeBack: true)])
        #expect(world.talk.phase == .idle)
    }

    @Test func withoutTheKeyAccessIsAskedForOnce() async {
        for isAllowed in [true, false] {
            let world = World()
            world.access = .undecided
            world.talk.listenWithoutKey()
            await world.until { world.asks == 1 }
            #expect(world.listeners.isEmpty && world.news == [.asking])
            world.access = isAllowed ? .granted : .refused
            world.allows = isAllowed
            await world.until { world.talk.phase != .asking }
            #expect(world.talk.phase == (isAllowed ? .waiting : .idle))
            #expect(world.news == (isAllowed ? [.asking] : [.asking, .lost(TalkSession.refused, mayComeBack: false)]))
            world.talk.cancel()
        }
    }

    @Test func theEndOfATranscriptCanChange() {
        var transcript = Transcript()
        transcript.add(" Open note", isFinal: false)
        transcript.add("Open Notes.", isFinal: true)
        transcript.add(" Then right", isFinal: false)
        transcript.add(" Then write", isFinal: false)
        #expect(transcript.text == "Open Notes. Then write")
        transcript.add(" Then write.", isFinal: true)
        #expect(transcript.text == "Open Notes. Then write.")
    }

    @Test func loudnessStaysBetweenNothingAndOne() {
        #expect(Loudness.level(squares: 0, count: 10) == 0)
        #expect(Loudness.level(squares: 0, count: 0) == 0)
        #expect(Loudness.level(squares: 10, count: 10) == 1)
        #expect(Loudness.level(squares: .nan, count: 10) == 0)
        #expect(abs(Loudness.level(squares: 0.001, count: 1) - 0.5) < 0.001)
    }
}
