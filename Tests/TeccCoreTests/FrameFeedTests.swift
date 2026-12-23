import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import TeccCore

private let one = Display(id: 1, frame: CGRect(x: 0, y: 0, width: 1000, height: 500))
private let two = Display(id: 2, frame: CGRect(x: -1000, y: 0, width: 1000, height: 500))

/// Gives the shots it is told to, each when it is asked for.
private final class Camera: Sendable {
    struct State {
        var shots: [Shot?] = []
        var displays = [one, two]
        var asked = 0
        var isHeld = false
        var waiting: CheckedContinuation<Void, Never>?
        var sleeps: [CheckedContinuation<Void, Never>] = []
        var shares = 0
    }
    let state = Mutex(State())

    func shot(_ text: String, on display: Display = one) -> Shot {
        Shot(jpeg: Data(text.utf8), display: display, displays: state.withLock { $0.displays })
    }
    func add(_ shots: Shot?...) { state.withLock { $0.shots += shots } }
    var asked: Int { state.withLock { $0.asked } }

    func capture() async -> Shot? {
        let isHeld = state.withLock { $0.asked += 1; return $0.isHeld }
        if isHeld { await withCheckedContinuation { wait in state.withLock { $0.waiting = wait } } }
        return state.withLock { $0.shots.isEmpty ? nil : $0.shots.removeFirst() }
    }
    func letGo() { state.withLock { $0.isHeld = false; defer { $0.waiting = nil }; return $0.waiting }?.resume() }
    /// Lets a second pass.
    func tick() { state.withLock { defer { $0.sleeps = [] }; return $0.sleeps }.forEach { $0.resume() } }

    func makeFeed(willShare: @escaping @Sendable () async -> Void = {}) -> FrameFeed {
        FrameFeed(capture: { await self.capture() }, displays: { self.state.withLock { $0.displays } }, willShare: {
            self.state.withLock { $0.shares += 1 }
            await willShare()
        }, sleep: { time in
            #expect(time == .seconds(1))
            await withCheckedContinuation { wait in self.state.withLock { $0.sleeps.append(wait) } }
        })
    }
}

@Suite(.timeLimit(.minutes(1)))
struct FrameFeedTests {
    private let camera = Camera()

    private func until(_ condition: () -> Bool) async {
        let end = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(1)) }
    }
    private var isResting: Bool { camera.state.withLock { !$0.sleeps.isEmpty } }

    @Test func itSharesOneFrameASecond() async throws {
        camera.add(camera.shot("a"), camera.shot("b"))
        let feed = camera.makeFeed()
        var frames = try await feed.start().makeAsyncIterator()
        #expect(await frames.next() == Data("a".utf8))
        #expect(camera.state.withLock { $0.shares } == 1)
        await until { isResting }
        try await Task.sleep(for: .milliseconds(20))
        #expect(camera.asked == 1)
        camera.tick()
        #expect(await frames.next() == Data("b".utf8))
        await feed.stop()
        #expect(await frames.next() == nil)
        camera.tick()
    }

    @Test func aFailedCaptureSendsNothingAndTheNextOneIsTried() async throws {
        camera.add(nil, camera.shot("b"))
        let feed = camera.makeFeed()
        var frames = try await feed.start().makeAsyncIterator()
        await until { isResting && camera.asked == 1 }
        #expect(await feed.desktopPoint(x: 1, y: 1) == nil)
        camera.tick()
        #expect(await frames.next() == Data("b".utf8))
        await feed.stop()
        camera.tick()
    }

    @Test func onlyTheNewestFrameWaits() async throws {
        camera.add(camera.shot("a"), camera.shot("b"))
        let feed = camera.makeFeed()
        let stream = try await feed.start()
        await until { isResting }
        camera.tick()
        await until { isResting && camera.asked == 2 }
        var frames = stream.makeAsyncIterator()
        #expect(await frames.next() == Data("b".utf8))
        await feed.stop()
        camera.tick()
    }

    @Test func aCaptureThatEndsAfterTheStopIsNotShared() async throws {
        camera.state.withLock { $0.isHeld = true }
        camera.add(camera.shot("late"))
        let feed = camera.makeFeed()
        var frames = try await feed.start().makeAsyncIterator()
        await until { camera.state.withLock { $0.waiting != nil } }
        // Does not wait for the capture.
        await feed.stop()
        await feed.stop()
        camera.letGo()
        #expect(await frames.next() == nil)
        #expect(await feed.desktopPoint(x: 1, y: 1) == nil)
        camera.tick()
    }

    @Test func pointsBelongToTheLatestFrame() async throws {
        camera.add(camera.shot("a"), camera.shot("b", on: two))
        let feed = camera.makeFeed()
        #expect(await feed.desktopPoint(x: 500, y: 500) == nil)
        var frames = try await feed.start().makeAsyncIterator()
        _ = await frames.next()
        #expect(await feed.desktopPoint(x: 500, y: 500) == CGPoint(x: 500, y: 250))
        await until { isResting }
        camera.tick()
        _ = await frames.next()
        #expect(await feed.desktopPoint(x: 500, y: 500) == CGPoint(x: -500, y: 250))
        camera.state.withLock { $0.displays = [one] }
        #expect(await feed.desktopPoint(x: 500, y: 500) == nil)
        await feed.stop()
        camera.tick()
    }

    @Test func stoppedBeforeOrWhileItStartsItSharesNothing() async {
        let stopped = camera.makeFeed()
        await stopped.stop()
        await #expect(throws: (any Error).self) { _ = try await stopped.start() }
        #expect(camera.state.withLock { $0.shares } == 0)

        let box = Mutex<FrameFeed?>(nil)
        let feed = camera.makeFeed(willShare: { await box.withLock { $0 }?.stop() })
        box.withLock { $0 = feed }
        await #expect(throws: (any Error).self) { _ = try await feed.start() }
        #expect(camera.asked == 0)
    }

    @Test func aCancelledStartGivesUp() async {
        let feed = camera.makeFeed()
        let start = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await feed.start()
        }
        await #expect(throws: (any Error).self) { try await start.value }
        #expect(camera.asked == 0)
    }
}
