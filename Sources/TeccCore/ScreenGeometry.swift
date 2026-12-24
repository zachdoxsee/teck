import CoreGraphics

/// A display. `frame` is in points from the top left corner of the main
/// display, as NOCA and `CGEvent` count: displays to the left of it or above it
/// have negative values.
public struct Display: Sendable, Equatable {
    public let id: UInt32
    public let frame: CGRect

    public init(id: UInt32, frame: CGRect) {
        self.id = id
        self.frame = frame
    }
}

public enum ScreenGeometry {
    /// The display that shows most of the window, or the first one, which is
    /// the main display.
    public static func display(showing window: CGRect?, in displays: [Display]) -> Display? {
        window.flatMap { mostOf($0, in: displays)?.display } ?? displays.first
    }

    /// From 0-1000 in an image of the display. 1000 is the last point, not the
    /// one after it, which would be on the next display.
    public static func point(x: Int, y: Int, on display: Display) -> CGPoint {
        func position(_ value: Int, from start: Double, length: Double) -> Double {
            min(start + Double(min(max(value, 0), 1000)) / 1000 * length, start + length - 1)
        }
        return CGPoint(
            x: position(x, from: display.frame.minX, length: display.frame.width),
            y: position(y, from: display.frame.minY, length: display.frame.height)
        )
    }

    /// The size of the image that is sent, never larger than the display.
    public static func imageSize(for pixels: CGSize, longestEdge: Double) -> CGSize {
        let scale = min(1, longestEdge / max(pixels.width, pixels.height, 1))
        return CGSize(width: max(1, (pixels.width * scale).rounded()), height: max(1, (pixels.height * scale).rounded()))
    }

    /// The part of a control that is on a display, on the one that shows most of it.
    public static func visiblePart(of rect: CGRect, in displays: [Display]) -> CGRect? {
        mostOf(rect, in: displays)?.part
    }

    private static func mostOf(_ rect: CGRect, in displays: [Display]) -> (display: Display, part: CGRect)? {
        guard rect.isReal else { return nil }
        return displays.map { ($0, $0.frame.intersection(rect)) }
            .filter { !$0.1.isEmpty }
            .max { $0.1.width * $0.1.height < $1.1.width * $1.1.height }
    }

    /// Four rectangles that cover `frame` except for `gap`, which is inside it.
    public static func pieces(of frame: CGRect, around gap: CGRect) -> [CGRect] {
        [
            CGRect(x: frame.minX, y: frame.minY, width: frame.width, height: gap.minY - frame.minY),
            CGRect(x: frame.minX, y: gap.maxY, width: frame.width, height: frame.maxY - gap.maxY),
            CGRect(x: frame.minX, y: gap.minY, width: gap.minX - frame.minX, height: gap.height),
            CGRect(x: gap.maxX, y: gap.minY, width: frame.maxX - gap.maxX, height: gap.height),
        ]
    }

    /// Between AppKit's coordinates, from the bottom left corner of the main
    /// display, and those of `Display`. Works both ways.
    public static func flipped(_ rect: CGRect, mainHeight: Double) -> CGRect {
        CGRect(x: rect.minX, y: mainHeight - rect.maxY, width: rect.width, height: rect.height)
    }
}

extension CGRect {
    /// False for a rectangle that is nowhere in particular.
    fileprivate var isReal: Bool {
        !isNull && !isInfinite && [minX, minY, width, height].allSatisfy(\.isFinite)
    }
}

/// Where the bar goes. Any one coordinate system will do, with y upwards.
public enum BarPlacement {
    public static let margin = 24.0
    /// How far the bar stays away from the target.
    public static let gap = 12.0

    /// The bottom left corner for a window of this size in `area`. It stays at
    /// `current` unless it covers `target` there. If every place would cover it,
    /// it stays too.
    public static func origin(
        for size: CGSize, in area: CGRect, current: CGPoint? = nil, avoiding target: CGRect? = nil
    ) -> CGPoint {
        let middle = (area.midX - size.width / 2).rounded()
        let left = area.minX + margin, right = area.maxX - margin - size.width
        let bottom = area.minY + margin, top = area.maxY - margin - size.height
        let places = [
            CGPoint(x: middle, y: bottom), CGPoint(x: middle, y: top), CGPoint(x: left, y: bottom),
            CGPoint(x: right, y: bottom), CGPoint(x: left, y: top), CGPoint(x: right, y: top),
        ]
        let present = current ?? places[0]
        guard let target, target.isReal else { return present }
        let around = target.insetBy(dx: -gap, dy: -gap)
        return ([present] + places).first { !CGRect(origin: $0, size: size).intersects(around) } ?? present
    }
}
