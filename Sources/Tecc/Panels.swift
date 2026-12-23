import AppKit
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

/// A button that works by click without taking the keyboard, also while
/// another app is in front.
final class QuietButton: NSButton {
    convenience init(_ title: String, target: AnyObject, action: Selector) {
        self.init(title: title, target: target, action: action)
        refusesFirstResponder = true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The background of the bar and the card.
final class PanelBackground: NSVisualEffectView {
    init(content: NSView) {
        super.init(frame: .zero)
        material = .popover
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.masksToBounds = true
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor), content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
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
    @MainActor static var frontArea: CGRect? {
        let display = ScreenGeometry.display(showing: frontWindow(), in: displays())
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        let screen = NSScreen.screens.first { $0.deviceDescription[key] as? UInt32 == display?.id }
        return (screen ?? NSScreen.screens.first)?.visibleFrame
    }
}
