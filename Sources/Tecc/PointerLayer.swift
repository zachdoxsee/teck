import AppKit

/// The arrow with its glow. `position` is where its tip is.
@MainActor
final class PointerLayer: CALayer {
    static let color = NSColor(srgbRed: 0.55, green: 0.3, blue: 1, alpha: 1)

    private static let glowSize = 92.0
    private let glow = CAGradientLayer()
    private let arrow = CAShapeLayer()

    init(scale: CGFloat) {
        super.init()
        // The layer has no size, so that its position is the tip.
        glow.type = .radial
        glow.startPoint = CGPoint(x: 0.5, y: 0.5)
        glow.endPoint = CGPoint(x: 1, y: 1)
        // Fades like a real glow: fast at first, then slowly to nothing.
        glow.colors = [0.6, 0.42, 0.2, 0.06, 0].map { Self.color.withAlphaComponent($0).cgColor }
        glow.locations = [0, 0.25, 0.5, 0.78, 1]
        glow.frame = CGRect(x: 8 - Self.glowSize / 2, y: 11 - Self.glowSize / 2, width: Self.glowSize, height: Self.glowSize)

        arrow.path = Self.path
        arrow.fillColor = Self.color.cgColor
        arrow.strokeColor = .white
        arrow.lineWidth = 2
        arrow.lineJoin = .round
        arrow.contentsScale = scale
        arrow.shadowColor = NSColor.black.cgColor
        arrow.shadowOpacity = 0.35
        arrow.shadowRadius = 2.5
        arrow.shadowOffset = CGSize(width: 0, height: 1.5)
        addSublayer(glow)
        addSublayer(arrow)
    }

    override init(layer: Any) { super.init(layer: layer) }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// An arrow with softly rounded corners, 27 points high, y downwards.
    private static let path: CGPath = {
        let corners = [CGPoint(x: 0, y: 0), CGPoint(x: 6.2, y: 25.5), CGPoint(x: 11.2, y: 15.6), CGPoint(x: 21.8, y: 12.6)]
        let radii = [1.6, 2.2, 1.6, 2.2]
        let path = CGMutablePath()
        path.move(to: CGPoint(x: (corners[3].x + corners[0].x) / 2, y: (corners[3].y + corners[0].y) / 2))
        for index in corners.indices {
            path.addArc(tangent1End: corners[index], tangent2End: corners[(index + 1) % 4], radius: radii[index])
        }
        path.closeSubpath()
        return path
    }()

    /// Shows a click: the arrow dips and the glow swells for a moment.
    func pulse() {
        let dip = CAKeyframeAnimation(keyPath: "transform.scale")
        dip.values = [1, 0.82, 1]
        dip.duration = 0.22
        arrow.add(dip, forKey: "pulse")
        let swell = CAKeyframeAnimation(keyPath: "transform.scale")
        swell.values = [1, 1.3, 1]
        swell.duration = 0.34
        glow.add(swell, forKey: "pulse")
    }
}
