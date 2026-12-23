import AppKit
import TeccCore

/// Shows for a moment where Tecc is about to act. Clicks go through it.
@MainActor
final class Outline {
    private final class Frame: NSView {
        override func draw(_ dirtyRect: NSRect) {
            NSColor.systemOrange.setStroke()
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 2), xRadius: 5, yRadius: 5)
            path.lineWidth = 4
            path.stroke()
        }
    }

    private static let time = Duration.milliseconds(300)
    private static let width = 5.0

    /// Returns when it is gone from the screen, at once after a stop. `target`
    /// is in the coordinates of `Display`.
    func show(around target: CGRect, unless latch: StopLatch) async {
        guard !latch.isStopped, let part = ScreenGeometry.visiblePart(of: target, in: Screens.displays()) else { return }
        let panel = QuietPanel(content: Frame())
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        panel.setFrame(Screens.flipped(part.insetBy(dx: -Self.width, dy: -Self.width)), display: true)
        panel.orderFrontRegardless()
        _ = await latch.waitForStop(upTo: Self.time)
        panel.orderOut(nil)
        await panel.waitUntilShownAsIs()
    }
}
