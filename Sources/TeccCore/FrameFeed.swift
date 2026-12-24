import CoreGraphics
import Foundation

/// One image of a display.
public struct Shot: Sendable {
    /// A small grey copy, one byte for each point, to tell whether anything moves.
    public let thumbnail: [UInt8]
    public let display: Display
    /// All displays when it was taken, the main one first.
    public let displays: [Display]
    /// Only the image that is shared needs one.
    public let jpeg: @Sendable () -> Data?

    public init(
        thumbnail: [UInt8], display: Display, displays: [Display], jpeg: @escaping @Sendable () -> Data?
    ) {
        self.thumbnail = thumbnail
        self.display = display
        self.displays = displays
        self.jpeg = jpeg
    }

    /// Whether nothing moves between the two. A blinking cursor does not count.
    func looksLike(_ other: Shot) -> Bool {
        guard display == other.display, displays == other.displays, thumbnail.count == other.thumbnail.count else {
            return false
        }
        let changed = zip(thumbnail, other.thumbnail).count { abs(Int($0) - Int($1)) > 12 }
        return changed * 200 <= thumbnail.count
    }
}

/// What came of trying to take an image.
public enum Capture: Sendable {
    case shot(Shot)
    /// There is nothing that may be shared now.
    case nothing
    case failed
}

/// Shares pictures of the screen for one request, each when it is asked for.
public actor FrameFeed: ScreenSharing {
    private let capture: @Sendable () async -> Capture
    private let displays: @Sendable () -> [Display]
    private let willShare: @Sendable () async -> Void
    private let now: @Sendable () -> TimeInterval
    private let sleep: @Sendable (Duration) async throws -> Void
    private var latest: Shot?
    private var hasStarted = false
    private var isStopped = false

    private static let gap = Duration.milliseconds(120)
    private static let longestWait: TimeInterval = 1.2
    /// How long the screen may be impossible to capture.
    private static let longestTrouble: TimeInterval = 5

    struct CannotCapture: Error {}

    /// `willShare` is called, and waited for, before the first image.
    public init(
        capture: @escaping @Sendable () async -> Capture, displays: @escaping @Sendable () -> [Display],
        willShare: @escaping @Sendable () async -> Void
    ) {
        self.init(
            capture: capture, displays: displays, willShare: willShare,
            now: { ProcessInfo.processInfo.systemUptime }, sleep: { try await Task.sleep(for: $0) })
    }

    init(
        capture: @escaping @Sendable () async -> Capture, displays: @escaping @Sendable () -> [Display],
        willShare: @escaping @Sendable () async -> Void, now: @escaping @Sendable () -> TimeInterval,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.capture = capture
        self.displays = displays
        self.willShare = willShare
        self.now = now
        self.sleep = sleep
    }

    public func start() async throws {
        try checkIsOpen()
        guard !hasStarted else { throw CancellationError() }
        hasStarted = true
        await willShare()
        try checkIsOpen()
    }

    /// The screen once nothing moves on it, or after a while as it is then, for
    /// example because a film is playing.
    public func picture() async throws -> Data {
        guard hasStarted else { throw CancellationError() }
        let start = now()
        var last: Shot?
        while true {
            // First as well: an app needs a moment to show what a step did.
            try await sleep(Self.gap)
            try checkIsOpen()
            let capture = await capture()
            try checkIsOpen()
            guard case .shot(let shot) = capture else {
                last = nil
                if now() - start >= Self.longestTrouble { throw CannotCapture() }
                continue
            }
            guard last?.looksLike(shot) == true || now() - start >= Self.longestWait else {
                last = shot
                continue
            }
            guard let jpeg = shot.jpeg() else { throw CannotCapture() }
            latest = shot
            return jpeg
        }
    }

    /// Nil also when the displays have changed since the latest picture.
    public func desktopPoint(x: Int, y: Int) async -> CGPoint? {
        guard let latest, latest.displays == displays() else { return nil }
        return ScreenGeometry.point(x: x, y: y, on: latest.display)
    }

    /// Does not wait for a capture under way: its image is dropped.
    public func stop() async {
        isStopped = true
        latest = nil
    }

    private func checkIsOpen() throws {
        try Task.checkCancellation()
        if isStopped { throw CancellationError() }
    }
}
