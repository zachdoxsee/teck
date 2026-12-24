import Foundation
import ImageIO
@preconcurrency import ScreenCaptureKit
import TeccCore
import UniformTypeIdentifiers

/// Takes the images that `FrameFeed` shares. They exist in memory only.
struct ScreenCapture: Sendable {
    private static let longestEdge = 1280.0
    private static let quality = 0.6

    let excluded: ExcludedApps

    func makeFeed(willShare: @escaping @Sendable () async -> Void) -> FrameFeed {
        FrameFeed(capture: capture, displays: { Screens.displays() }, willShare: willShare)
    }

    /// Of the small grey copy.
    private static let small = (width: 64, height: 40)

    /// The display with the front window, without the excluded apps. Nothing
    /// if it is not certain which one that is.
    func capture() async -> Capture {
        let displays = Screens.displays()
        guard let display = ScreenGeometry.display(showing: Screens.frontWindow(), in: displays) else { return .nothing }
        let image = try? await image(of: display)
        guard Screens.displays() == displays else { return .nothing }
        guard let image, let thumbnail = Self.thumbnail(image) else { return .failed }
        return .shot(Shot(thumbnail: thumbnail, display: display, displays: displays) { Self.jpeg(image) })
    }

    private func image(of display: Display) async throws -> CGImage? {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let shown = content.displays.first(where: { $0.displayID == display.id }) else { return nil }
        // Only the apps in this list are in the image. One that starts after
        // the list was made is left out, instead of slipping in.
        let apps = content.applications.filter { !excluded.contains($0.bundleIdentifier) }
        let filter = SCContentFilter(display: shown, including: apps, exceptingWindows: [])
        // The model has to see the menus to use them.
        filter.includeMenuBar = true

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

    private static func thumbnail(_ image: CGImage) -> [UInt8]? {
        var points = [UInt8](repeating: 0, count: small.width * small.height)
        let isDrawn = points.withUnsafeMutableBytes { memory in
            guard let context = CGContext(
                data: memory.baseAddress, width: small.width, height: small.height, bitsPerComponent: 8,
                bytesPerRow: small.width, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: small.width, height: small.height))
            return true
        }
        return isDrawn ? points : nil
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
