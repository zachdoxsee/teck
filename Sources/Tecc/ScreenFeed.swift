import Foundation
import ImageIO
@preconcurrency import ScreenCaptureKit
import TeccCore
import UniformTypeIdentifiers

/// Takes the images that `FrameFeed` shares. They exist in memory only.
struct ScreenCapture: Sendable {
    private static let longestEdge = 1280.0
    private static let quality = 0.8

    let excluded: ExcludedApps

    func makeFeed(willShare: @escaping @Sendable () async -> Void) -> FrameFeed {
        FrameFeed(capture: capture, displays: { Screens.displays() }, willShare: willShare)
    }

    /// The display with the front window, without the excluded apps. Nothing
    /// if it is not certain which one that is.
    func capture() async -> Capture {
        let displays = Screens.displays()
        guard let display = ScreenGeometry.display(showing: Screens.frontWindow(), in: displays) else { return .nothing }
        let image = try? await image(of: display)
        guard Screens.displays() == displays else { return .nothing }
        guard let image, let jpeg = Self.jpeg(image) else { return .failed }
        return .shot(Shot(jpeg: jpeg, display: display, displays: displays))
    }

    private func image(of display: Display) async throws -> CGImage? {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let shown = content.displays.first(where: { $0.displayID == display.id }) else { return nil }
        // Only the apps in this list are in the image. One that starts after
        // the list was made is left out, instead of slipping in.
        let apps = content.applications.filter { !excluded.contains($0.bundleIdentifier) }
        let filter = SCContentFilter(display: shown, including: apps, exceptingWindows: [])
        // It could show the menus and status items of an excluded app.
        filter.includeMenuBar = false

        let scale = Double(filter.pointPixelScale)
        let size = ScreenGeometry.imageSize(
            for: CGSize(width: display.frame.width * scale, height: display.frame.height * scale),
            longestEdge: Self.longestEdge
        )
        let configuration = SCStreamConfiguration()
        configuration.width = Int(size.width)
        configuration.height = Int(size.height)
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
    }

    private static func jpeg(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let options = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(destination, image, options)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
