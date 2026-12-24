import AppKit
import SwiftUI
import TeccCore

/// A panel above other apps that never makes Tecc the front app. It gets the
/// keyboard only while `mayTakeKeyboard` is true.
final class QuietPanel: NSPanel {
    var mayTakeKeyboard = false

    init(content: NSView) {
        super.init(
            contentRect: NSRect(origin: .zero, size: content.fittingSize),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        contentView = content
        isReleasedWhenClosed = false
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // Tecc is almost never the active app, and is hidden when a request
        // is sent from its own window.
        hidesOnDeactivate = false
        canHide = false
        becomesKeyOnlyIfNeeded = true
        animationBehavior = .none
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
    }

    override var canBecomeKey: Bool { mayTakeKeyboard }
    override var canBecomeMain: Bool { false }

    /// Where the window server has it, which can lag behind `frame`. Nil when
    /// it is not on the screen.
    private var shownFrame: CGRect? {
        guard windowNumber > 0 else { return nil }
        let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(windowNumber)) as? [[String: Any]]
        guard let info = list?.first, info[kCGWindowIsOnscreen as String] as? Bool == true,
              let bounds = info[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bounds)
    }

    /// The controller refuses a point under any window, also one that is
    /// about to go. So this waits until the window server has caught up.
    func waitUntilShownAsIs() async {
        let wanted = isVisible ? Screens.flipped(frame) : nil
        for _ in 0..<25 where shownFrame != wanted {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// A panel with one piece of glass in it and room for its shadow. Clicks count
/// only on the glass; everywhere else they reach the app below.
@MainActor
final class GlassPanel {
    let panel: QuietPanel
    /// The glass inside the panel, from its top left corner. Empty when there is none.
    private let shape: () -> CGRect
    private var monitors: [Any] = []
    private var isHovered = false, letsThrough = false
    var onHover: (Bool) -> Void = { _ in }

    init(content: NSView, shape: @escaping () -> CGRect) {
        panel = QuietPanel(content: content)
        panel.hasShadow = false
        panel.appearance = NSAppearance(named: .aqua)
        panel.ignoresMouseEvents = true
        self.shape = shape
        let kinds: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        monitors = [
            NSEvent.addGlobalMonitorForEvents(matching: kinds) { [weak self] _ in self?.followMouse() },
            NSEvent.addLocalMonitorForEvents(matching: kinds) { [weak self] in self?.followMouse(); return $0 },
        ].compactMap(\.self)
    }

    isolated deinit { monitors.forEach(NSEvent.removeMonitor) }

    /// Where the glass is, in AppKit's coordinates.
    var frame: CGRect {
        let shape = shape()
        return CGRect(
            x: panel.frame.minX + shape.minX, y: panel.frame.maxY - shape.maxY, width: shape.width, height: shape.height
        )
    }

    /// Puts the glass there, whatever room is around it.
    func place(_ origin: CGPoint, isGliding: Bool = false) {
        let now = frame.origin
        let target = CGRect(
            x: panel.frame.minX + origin.x - now.x, y: panel.frame.minY + origin.y - now.y,
            width: panel.frame.width, height: panel.frame.height
        )
        guard isGliding, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            return panel.setFrame(target, display: true)
        }
        NSAnimationContext.runAnimationGroup {
            $0.duration = 0.28
            $0.timingFunction = CAMediaTimingFunction(controlPoints: 0.3, 0.1, 0.15, 1)
            panel.animator().setFrame(target, display: true)
        }
    }

    func followMouse() {
        let isOnGlass = panel.isVisible && !letsThrough && isUnderMouse
        panel.ignoresMouseEvents = !isOnGlass
        guard isHovered != isOnGlass else { return }
        isHovered = isOnGlass
        onHover(isOnGlass)
    }

    /// Also at the very top of the screen, which `CGRect.contains` leaves out.
    var isUnderMouse: Bool { NSMouseInRect(NSEvent.mouseLocation, frame, false) }

    /// While Tecc clicks somewhere in the panel, whose empty room could catch
    /// it. Not for any other click, or the user's next one on Stop would miss.
    func letClicksThrough(_ letsThrough: Bool) {
        self.letsThrough = letsThrough
        followMouse()
    }
}

/// SwiftUI in a panel that is not in front: the first click counts.
final class QuietHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

enum Screens {
    /// All displays, the main one first. Works on any thread.
    static func displays() -> [Display] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        let displays = ids.prefix(Int(count)).map { Display(id: $0, frame: CGDisplayBounds($0)) }
        let main = CGMainDisplayID()
        return displays.filter { $0.id == main } + displays.filter { $0.id != main }
    }

    /// Between AppKit's coordinates and those of `Display`, both ways.
    static func flipped(_ rect: CGRect) -> CGRect {
        ScreenGeometry.flipped(rect, mainHeight: CGDisplayBounds(CGMainDisplayID()).height)
    }

    /// The window of the front app that is nearest to the user. Nil if it has none.
    static func frontWindow() -> CGRect? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        // Front to back. Layer 0 is that of ordinary windows.
        let window = (list as? [[String: Any]])?.first {
            $0[kCGWindowOwnerPID as String] as? pid_t == app.processIdentifier && $0[kCGWindowLayer as String] as? Int == 0
        }
        return (window?[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) }
    }

    /// The part of the front window's display where the bar can go.
    @MainActor static var frontArea: CGRect? { frontScreen?.visibleFrame }

    @MainActor static var frontScreen: NSScreen? {
        let display = ScreenGeometry.display(showing: frontWindow(), in: displays())
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        let screen = NSScreen.screens.first { $0.deviceDescription[key] as? UInt32 == display?.id }
        return screen ?? NSScreen.screens.first
    }
}

extension NSScreen {
    /// The black around the camera, in AppKit's coordinates. Nil without one.
    var notch: CGRect? {
        guard safeAreaInsets.top > 0, let left = auxiliaryTopLeftArea, let right = auxiliaryTopRightArea,
              right.minX > left.maxX else { return nil }
        return CGRect(
            x: left.maxX, y: frame.maxY - safeAreaInsets.top, width: right.minX - left.maxX, height: safeAreaInsets.top
        )
    }
}
