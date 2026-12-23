import CoreGraphics
import Foundation

/// One image of a display, as JPEG.
public struct Shot: Sendable {
    public let jpeg: Data
    public let display: Display
    /// All displays when it was taken, the main one first.
    public let displays: [Display]

    public init(jpeg: Data, display: Display, displays: [Display]) {
        self.jpeg = jpeg
        self.display = display
        self.displays = displays
    }
}

/// Shares one image of the screen a second, for one request.
public actor FrameFeed: ScreenSharing {
    private let capture: @Sendable () async -> Shot?
    private let displays: @Sendable () -> [Display]
    private let willShare: @Sendable () async -> Void
    private let sleep: @Sendable (Duration) async throws -> Void
    private var latest: Shot?
    private var frames: AsyncStream<Data>.Continuation?
    private var loop: Task<Void, Never>?
    private var isStopped = false

    /// `capture` gives nil when there is nothing that may be shared.
    /// `willShare` is called, and waited for, before the first image.
    public init(
        capture: @escaping @Sendable () async -> Shot?, displays: @escaping @Sendable () -> [Display],
        willShare: @escaping @Sendable () async -> Void
    ) {
        self.init(capture: capture, displays: displays, willShare: willShare) { try await Task.sleep(for: $0) }
    }

    init(
        capture: @escaping @Sendable () async -> Shot?, displays: @escaping @Sendable () -> [Display],
        willShare: @escaping @Sendable () async -> Void, sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.capture = capture
        self.displays = displays
        self.willShare = willShare
        self.sleep = sleep
    }

    public func start() async throws -> AsyncStream<Data> {
        try checkMayStart()
        await willShare()
        try checkMayStart()
        let (stream, frames) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(1))
        self.frames = frames
        loop = Task {
            while !Task.isCancelled {
                async let second: Void? = try? sleep(.seconds(1))
                share(await capture())
                await second
            }
        }
        return stream
    }

    /// Nil also when the displays have changed since the latest frame.
    public func desktopPoint(x: Int, y: Int) async -> CGPoint? {
        guard let latest, latest.displays == displays() else { return nil }
        return ScreenGeometry.point(x: x, y: y, on: latest.display)
    }

    /// Does not wait for a capture under way: its image is dropped.
    public func stop() async {
        isStopped = true
        latest = nil
        loop?.cancel()
        frames?.finish()
    }

    private func checkMayStart() throws {
        try Task.checkCancellation()
        if isStopped || loop != nil { throw CancellationError() }
    }

    private func share(_ shot: Shot?) {
        guard let shot, !isStopped else { return }
        latest = shot
        frames?.yield(shot.jpeg)
    }
}
