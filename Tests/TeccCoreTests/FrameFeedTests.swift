import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import TeccCore

private let one = Display(id: 1, frame: CGRect(x: 0, y: 0, width: 1000, height: 500))
private let two = Display(id: 2, frame: CGRect(x: -1000, y: 0, width: 1000, height: 500))

/// Gives the captures it is told to, and the last one again and again. Time
/// passes only while the feed sleeps.
private final class Camera: Sendable {
    struct State {
        var captures: [Capture] = []
        var displays = [one, two]
        var asked = 0
        var encoded = 0
        var shares = 0
        var now = 100.0
        var duringCapture: (@Sendable () async -> Void)?
    }
    let state = Mutex(State())

    /// `grey` is how bright the whole picture is.
    func shot(_ text: String, grey: UInt8 = 0, on display: Display = one) -> Capture {
        shot(text, Array(repeating: grey, count: 1000), on: display)
    }
    func shot(_ text: String, _ thumbnail: [UInt8], on display: Display = one) -> Capture {
        .shot(Shot(thumbnail: thumbnail, display: display, displays: state.withLock { $0.displays }) {
            self.state.withLock { $0.encoded += 1 }
            return Data(text.utf8)
        })
    }
    func add(_ captures: Capture...) { state.withLock { $0.captures = captures } }
    var asked: Int { state.withLock { $0.asked } }
    var now: Double { state.withLock { $0.now } }

    func makeFeed(willShare: @escaping @Sendable () async -> Void = {}) -> FrameFeed {
        FrameFeed(capture: {
            await self.state.withLock { $0.duringCapture }?()
            return self.state.withLock { state in
                state.asked += 1
                return state.captures.count > 1 ? state.captures.removeFirst() : state.captures.first ?? .nothing
            }
        }, displays: { self.state.withLock { $0.displays } }, willShare: {
            self.state.withLock { $0.shares += 1 }
            await willShare()
        }, now: { self.now }, sleep: { time in
            try Task.checkCancellation()
            self.state.withLock { $0.now += time / .seconds(1) }
        })
    }
    func started() async throws -> FrameFeed {
        let feed = makeFeed()
        try await feed.start()
        return feed
    }
}

@Suite(.timeLimit(.minutes(1)))
struct FrameFeedTests {
    private let camera = Camera()

    @Test func aStillScreenIsSharedAfterTwoLooks() async throws {
        camera.add(camera.shot("a"))
        let feed = try await camera.started()
        #expect(camera.state.withLock { $0.shares } == 1)
        #expect(camera.asked == 0)
        #expect(try await feed.picture() == Data("a".utf8))
        #expect(camera.asked == 2)
        // Only the one that is shared.
        #expect(camera.state.withLock { $0.encoded } == 1)
        #expect(abs(camera.now - 100.24) < 0.001)
    }

    @Test func itWaitsUntilNothingMoves() async throws {
        camera.add(camera.shot("a"), camera.shot("b", grey: 60), camera.shot("c", grey: 120), camera.shot("d", grey: 120))
        let feed = try await camera.started()
        #expect(try await feed.picture() == Data("d".utf8))
        #expect(camera.asked == 4)
    }

    @Test func aScreenThatNeverRestsIsSharedAfterAWhile() async throws {
        camera.state.withLock { [camera] state in
            state.duringCapture = { camera.add(camera.shot("x", grey: UInt8(camera.asked % 2 * 200))) }
        }
        let feed = try await camera.started()
        _ = try await feed.picture()
        #expect(camera.now >= 101.2 && camera.now < 101.4)
    }

    /// A blinking cursor covers a few points, a menu more.
    @Test(arguments: [(5, true), (6, false)])
    func smallChangesDoNotCount(points: Int, isStill: Bool) async throws {
        var changed = [UInt8](repeating: 0, count: 1000)
        changed.replaceSubrange(0..<points, with: Array(repeating: 255, count: points))
        camera.add(camera.shot("a"), camera.shot("b", changed), camera.shot("c", changed))
        let feed = try await camera.started()
        #expect(try await feed.picture() == Data((isStill ? "b" : "c").utf8))
    }

    @Test func anotherDisplayIsAChange() async throws {
        camera.add(camera.shot("a"), camera.shot("b", on: two), camera.shot("c", on: two))
        let feed = try await camera.started()
        #expect(try await feed.picture() == Data("c".utf8))
    }

    @Test(arguments: [true, false])
    func aCaptureThatFailsIsTriedAgain(isFailure: Bool) async throws {
        let bad = isFailure ? Capture.failed : .nothing
        camera.add(bad, camera.shot("a"), bad, camera.shot("a"), camera.shot("b"))
        let feed = try await camera.started()
        #expect(try await feed.picture() == Data("b".utf8))
        #expect(camera.asked == 5)
    }

    @Test(arguments: [true, false])
    func withoutAPictureItGivesUp(isFailure: Bool) async throws {
        camera.add(isFailure ? .failed : .nothing)
        let feed = try await camera.started()
        await #expect(throws: FrameFeed.CannotCapture.self) { try await feed.picture() }
        #expect(camera.now >= 105 && camera.now < 105.3)
    }

    @Test func aCaptureThatEndsAfterTheStopIsNotShared() async throws {
        camera.add(camera.shot("late"))
        let feed = try await camera.started()
        camera.state.withLock { $0.duringCapture = { await feed.stop() } }
        await #expect(throws: CancellationError.self) { try await feed.picture() }
        #expect(camera.state.withLock { $0.encoded } == 0)
        #expect(await feed.desktopPoint(x: 1, y: 1) == nil)
    }

    @Test func pointsBelongToTheLatestPicture() async throws {
        camera.add(camera.shot("a"))
        let feed = try await camera.started()
        #expect(await feed.desktopPoint(x: 500, y: 500) == nil)
        _ = try await feed.picture()
        #expect(await feed.desktopPoint(x: 500, y: 500) == CGPoint(x: 500, y: 250))
        camera.add(camera.shot("b", on: two))
        _ = try await feed.picture()
        #expect(await feed.desktopPoint(x: 500, y: 500) == CGPoint(x: -500, y: 250))
        camera.state.withLock { $0.displays = [one] }
        #expect(await feed.desktopPoint(x: 500, y: 500) == nil)
    }

    @Test func stoppedBeforeOrWhileItStartsItSharesNothing() async {
        let stopped = camera.makeFeed()
        await stopped.stop()
        await #expect(throws: (any Error).self) { try await stopped.start() }
        #expect(camera.state.withLock { $0.shares } == 0)

        let box = Mutex<FrameFeed?>(nil)
        let feed = camera.makeFeed(willShare: { await box.withLock { $0 }?.stop() })
        box.withLock { $0 = feed }
        await #expect(throws: (any Error).self) { try await feed.start() }
        await #expect(throws: (any Error).self) { try await feed.picture() }
        #expect(camera.asked == 0)
    }

    @Test func beforeTheStartThereIsNoPicture() async {
        let feed = camera.makeFeed()
        await #expect(throws: (any Error).self) { try await feed.picture() }
        #expect(camera.asked == 0)
    }

    @Test func aCancelledStartGivesUp() async {
        let feed = camera.makeFeed()
        let start = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await feed.start()
        }
        await #expect(throws: (any Error).self) { try await start.value }
    }
}
