import AppKit
import SwiftUI
import TeccCore

/// The bar on the screen. While a request runs, the island around the camera
/// takes its place on a display that has one.
@MainActor
final class Bar {
    let model = BarModel()
    /// False keeps the bar where it is, also for a request.
    var mayUseIsland = true
    private let glass: GlassPanel
    private let island: GlassPanel
    private(set) var text = BarText()
    private var leaving: Task<Void, Never>?
    private var untucking: Task<Void, Never>?

    init() {
        let model = model
        glass = GlassPanel(content: QuietHostingView(rootView: BarView(model: model))) { model.place == .bar ? model.shape : .zero }
        let islandView = QuietHostingView(rootView: IslandView(model: model))
        // It lies above the menu bar, so nothing may push its content down.
        islandView.safeAreaRegions = []
        island = GlassPanel(content: islandView) { model.place == .island ? model.islandShape : .zero }
        island.onHover = { model.isUnderMouse = $0 }
    }

    private var panel: QuietPanel { glass.panel }
    var isVisible: Bool { model.place != .nowhere }
    /// Where the glass or the island is.
    var frame: CGRect { model.place == .island ? island.frame : glass.frame }

    /// Shows it on the display of the front window, or where it is already.
    /// It takes the keyboard only between requests.
    func open() {
        guard panel.mayTakeKeyboard else { return appear() }
        update { $0 = BarText() }
        appear()
        panel.makeKey()
    }

    func hide() {
        leaving?.cancel()
        guard isVisible else { return }
        model.place = .nowhere
        giveKeyboardBack()
        clearAwayUnused()
    }

    /// While a request runs, the bar never has the keyboard.
    func setRunning(_ isRunning: Bool) {
        panel.mayTakeKeyboard = !isRunning
        if isRunning {
            giveKeyboardBack()
            appear()
            model.typed = ""
        } else {
            leaveWhenRead()
        }
    }

    func setSharing(_ isSharing: Bool) {
        model.isSharing = isSharing
        // Drawn now, not after the first image has left.
        panel.displayIfNeeded()
        island.panel.displayIfNeeded()
    }

    func update(_ change: (inout BarText) -> Void) {
        change(&text)
        (model.phase, model.text) = (text.mode, text.line)
        if text.mode != .working { model.isTucked = false }
    }

    /// Moves off a place, given in the coordinates of `Display`.
    func makeWay(for target: CGRect) async {
        glass.letClicksThrough()
        island.letClicksThrough()
        let target = Screens.flipped(target)
        switch model.place {
        case .nowhere: return
        case .island:
            untucking?.cancel()
            let near = target.insetBy(dx: -BarPlacement.gap, dy: -BarPlacement.gap)
            guard model.isTucked || near.intersects(frame) else { return }
            let wasTucked = model.isTucked
            model.isTucked = true
            // The step is long done by then.
            untucking = Task { [model] in
                try? await Task.sleep(for: .seconds(2))
                if !Task.isCancelled { model.isTucked = false }
            }
            if !wasTucked { try? await Task.sleep(for: .milliseconds(300)) }
        case .bar:
            guard let area = panel.screen?.visibleFrame else { return }
            let now = glass.frame
            let origin = BarPlacement.origin(for: now.size, in: area, current: now.origin, avoiding: target)
            guard origin != now.origin else { return }
            glass.place(origin, isGliding: true)
            try? await Task.sleep(for: .milliseconds(300))
            await panel.waitUntilShownAsIs()
        }
    }

    // MARK: - Coming and going

    private func appear() {
        leaving?.cancel()
        let screen = Screens.frontScreen
        // A running request stays where it is shown already.
        if !panel.mayTakeKeyboard, mayUseIsland, model.place != .island, let screen, let notch = screen.notch {
            showIsland(on: screen, around: notch)
        } else if model.place == .nowhere || (model.place == .island && panel.mayTakeKeyboard) {
            if let area = screen?.visibleFrame {
                // Its room is wider than the glass, so that is centred instead.
                panel.setFrameOrigin(CGPoint(
                    x: (area.midX - panel.frame.width / 2).rounded(), y: area.minY + BarPlacement.margin - Look.margin
                ))
            }
            panel.orderFrontRegardless()
            model.place = .bar
        }
        clearAwayUnused()
        glass.followMouse()
    }

    private func showIsland(on screen: NSScreen, around notch: CGRect) {
        model.notch = notch.size
        model.isTucked = false
        let size = IslandView.size
        island.panel.setFrame(
            CGRect(x: notch.midX - size.width / 2, y: screen.frame.maxY - size.height, width: size.width, height: size.height),
            display: true
        )
        island.panel.orderFrontRegardless()
        model.place = .island
    }

    /// Takes away what is not in use, once it has faded.
    private func clearAwayUnused() {
        leaving = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            if model.place != .bar { panel.orderOut(nil) }
            if model.place != .island { island.panel.orderOut(nil) }
        }
    }

    /// Leaving the screen is what makes macOS give the keyboard back to the
    /// front app.
    private func giveKeyboardBack() {
        guard panel.isKeyWindow else { return }
        let mayTakeKeyboard = panel.mayTakeKeyboard
        panel.mayTakeKeyboard = false
        panel.orderOut(nil)
        panel.orderFrontRegardless()
        panel.mayTakeKeyboard = mayTakeKeyboard
    }

    /// After a request nobody should have to close anything.
    private func leaveWhenRead() {
        let time: Double
        switch text.mode {
        case .done: time = 1.4
        // About how long it takes to read.
        case .answer, .problem: time = min(max(4, Double(text.line.count) / 14), 16)
        case .asking where !panel.isKeyWindow: time = 0
        default: return
        }
        leaving?.cancel()
        leaving = Task { [weak self] in
            try? await Task.sleep(for: .seconds(time))
            // Not while the mouse is on it.
            while !Task.isCancelled, let self, self.isVisible, self.frame.contains(NSEvent.mouseLocation) {
                try? await Task.sleep(for: .milliseconds(300))
            }
            if !Task.isCancelled { self?.hide() }
        }
    }
}
