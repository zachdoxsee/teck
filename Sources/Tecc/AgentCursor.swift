import AppKit
import TeccCore

/// A big glowing arrow that shows where Tecc is while a request runs. Clicks go
/// through it.
///
/// The controller refuses a point under any window, so the arrow is made of
/// four windows with a small gap at its tip, where Tecc clicks.
@MainActor
final class AgentCursor {
    static let color = NSColor(srgbRed: 0.55, green: 0.3, blue: 1, alpha: 1)

    /// All of these are measured from the tip, with y downwards.
    private static let frame = CGRect(x: -66, y: -58, width: 160, height: 160)
    private static let gap = CGRect(x: -3, y: -3, width: 6, height: 6)
    private static let glideTime = 0.18

    private let panels: [(panel: QuietPanel, piece: CGRect)]
    /// Where the tip is, in the coordinates of `Display`.
    private var tip = CGPoint.zero
    private var isShown = false

    init() {
        panels = ScreenGeometry.pieces(of: Self.frame, around: Self.gap).map { piece in
            let panel = QuietPanel(content: Piece(piece))
            panel.ignoresMouseEvents = true
            panel.hasShadow = false
            panel.setContentSize(piece.size)
            return (panel, piece)
        }
    }

    /// Appears at the mouse pointer.
    func show() {
        place(CGEvent(source: nil)?.location ?? tip)
        isShown = true
        for (panel, _) in panels { panel.orderFrontRegardless() }
    }

    func hide() {
        isShown = false
        for (panel, _) in panels { panel.orderOut(nil) }
    }

    /// Glides there, or jumps after a stop. Returns when `target` is free to
    /// be clicked.
    func move(to target: CGPoint, unless latch: StopLatch) async {
        guard isShown else { return }
        let start = tip, began = ProcessInfo.processInfo.systemUptime
        if hypot(target.x - start.x, target.y - start.y) > 2, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            while isShown, !latch.isStopped {
                let part = (ProcessInfo.processInfo.systemUptime - began) / Self.glideTime
                guard part < 1 else { break }
                let eased = 1 - pow(1 - part, 3)
                place(CGPoint(x: start.x + (target.x - start.x) * eased, y: start.y + (target.y - start.y) * eased))
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
        place(target)
        for (panel, _) in panels { await panel.waitUntilShownAsIs() }
    }

    private func place(_ point: CGPoint) {
        tip = CGPoint(x: point.x.rounded(), y: point.y.rounded())
        for (panel, piece) in panels {
            panel.setFrameOrigin(Screens.flipped(piece.offsetBy(dx: tip.x, dy: tip.y)).origin)
        }
    }

    /// Draws its part of the whole picture.
    private final class Piece: NSView {
        private let piece: CGRect

        init(_ piece: CGRect) {
            self.piece = piece
            super.init(frame: CGRect(origin: .zero, size: piece.size))
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

        override var isFlipped: Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            guard let context = NSGraphicsContext.current?.cgContext else { return }
            context.translateBy(x: -piece.minX, y: -piece.minY)
            AgentCursor.draw(in: context)
        }
    }

    private static func draw(in context: CGContext) {
        let shades = [0.95, 0.6, 0.2, 0].map { color.withAlphaComponent($0).cgColor }
        if let glow = CGGradient(colorsSpace: nil, colors: shades as CFArray, locations: [0, 0.3, 0.7, 1]) {
            let middle = CGPoint(x: frame.midX, y: frame.midY)
            context.drawRadialGradient(
                glow, startCenter: middle, startRadius: 0, endCenter: middle, endRadius: frame.width / 2, options: []
            )
        }
        let arrow = CGMutablePath()
        arrow.addLines(between: [
            CGPoint(x: 0, y: 0), CGPoint(x: 0, y: 46), CGPoint(x: 10.5, y: 36), CGPoint(x: 17.5, y: 52),
            CGPoint(x: 25, y: 48.5), CGPoint(x: 18, y: 33), CGPoint(x: 32.5, y: 32.5),
        ])
        arrow.closeSubpath()
        context.setLineJoin(.round)
        context.setLineWidth(5)
        context.addPath(arrow)
        context.setStrokeColor(.white)
        context.strokePath()
        context.addPath(arrow)
        context.setFillColor(color.cgColor)
        context.fillPath()
    }
}
