import AppKit
import TeccCore

/// A glowing arrow that shows where Tecc is while a request runs. Clicks go
/// through it.
///
/// Every display has one window that never moves; only the arrow in it does,
/// so that the window server can animate it smoothly.
@MainActor
final class AgentCursor {
    fileprivate struct Sheet {
        let panel: QuietPanel, pointer: PointerLayer, display: Display
    }

    private var sheets: [Sheet] = []
    /// Where the tip is, in the coordinates of `Display`.
    private var tip = CGPoint.zero
    private var isShown: Bool { !sheets.isEmpty }

    /// Appears at the mouse pointer.
    func show() {
        hide()
        tip = CGEvent(source: nil)?.location ?? tip
        sheets = Screens.displays().map(sheet)
        for sheet in sheets { sheet.panel.orderFrontRegardless() }
        HiddenPointer.hide()
    }

    func hide() {
        for sheet in sheets { sheet.panel.orderOut(nil) }
        sheets = []
        HiddenPointer.show()
    }

    /// Glides there and returns on arrival, or at once after a stop.
    func move(to target: CGPoint, unless latch: StopLatch) async {
        guard isShown, !latch.isStopped else { return }
        let distance = hypot(target.x - tip.x, target.y - tip.y)
        let mayGlide = distance > 2 && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // Long ways take a little longer, but nobody should wait for the arrow.
        let time = mayGlide ? min(0.12 + distance / 5000, 0.35) : 0
        tip = target
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for sheet in sheets { sheet.glide(to: target, time: time) }
        CATransaction.commit()
        if time > 0 { _ = await latch.waitForStop(upTo: .milliseconds(Int(time * 1000))) }
    }

    /// Shows that Tecc clicks where the arrow is.
    func pulse() {
        for sheet in sheets { sheet.pointer.pulse() }
    }

    private func sheet(on display: Display) -> Sheet {
        let view = NSView(frame: CGRect(origin: .zero, size: display.frame.size))
        view.layer = CALayer()
        view.wantsLayer = true
        // Like the coordinates of `Display`, with y downwards. Not the view's own
        // layer, whose direction AppKit sets back.
        let root = CALayer()
        root.frame = view.bounds
        root.isGeometryFlipped = true
        view.layer?.addSublayer(root)
        let panel = QuietPanel(content: view)
        panel.ignoresMouseEvents = true
        panel.hasShadow = false
        // Above menus too, as Tecc uses those.
        panel.level = .screenSaver
        panel.collectionBehavior.formUnion([.stationary, .ignoresCycle])
        panel.setFrame(Screens.flipped(display.frame), display: false)
        let pointer = PointerLayer(scale: max(panel.backingScaleFactor, 2))
        root.addSublayer(pointer)
        let sheet = Sheet(panel: panel, pointer: pointer, display: display)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sheet.glide(to: tip, time: 0)
        CATransaction.commit()
        return sheet
    }
}

extension AgentCursor.Sheet {
    @MainActor fileprivate func glide(to target: CGPoint, time: Double) {
        let end = CGPoint(x: target.x - display.frame.minX, y: target.y - display.frame.minY)
        // From where it is seen now, also in the middle of another glide.
        let start = pointer.presentation()?.position ?? pointer.position
        pointer.removeAnimation(forKey: "glide")
        pointer.position = end
        guard time > 0 else { return }
        let glide = CABasicAnimation(keyPath: "position")
        glide.fromValue = NSValue(point: start)
        glide.toValue = NSValue(point: end)
        glide.duration = time
        glide.timingFunction = CAMediaTimingFunction(controlPoints: 0.35, 0.1, 0.15, 1)
        pointer.add(glide, forKey: "glide")
    }
}

/// Hides the Mac's own pointer while Tecc's arrow is on the screen.
///
/// macOS lets only the front app do that, unless the window server is told
/// otherwise with a private call. Where that call is missing the pointer just
/// stays visible. macOS brings it back by itself when Tecc quits or crashes.
@MainActor
private enum HiddenPointer {
    private typealias Connection = @convention(c) () -> Int32
    private typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32

    private static var isHidden = false
    private static let isAllowed: Bool = {
        let everywhere = UnsafeMutableRawPointer(bitPattern: -2)
        guard let connection = dlsym(everywhere, "_CGSDefaultConnection"),
              let setProperty = dlsym(everywhere, "CGSSetConnectionProperty") else { return false }
        let own = unsafeBitCast(connection, to: Connection.self)()
        let set = unsafeBitCast(setProperty, to: SetProperty.self)
        return set(own, own, "SetsCursorInBackground" as CFString, kCFBooleanTrue) == 0
    }()

    static func hide() {
        guard !isHidden, isAllowed else { return }
        isHidden = CGDisplayHideCursor(CGMainDisplayID()) == .success
    }

    static func show() {
        guard isHidden else { return }
        CGDisplayShowCursor(CGMainDisplayID())
        isHidden = false
    }
}
