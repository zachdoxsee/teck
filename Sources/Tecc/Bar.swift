import AppKit
import SwiftUI
import TeccCore

/// The bar on the screen.
@MainActor
final class Bar {
    let model = BarModel()
    private let glass: GlassPanel
    private(set) var text = BarText()
    private var leaving: Task<Void, Never>?

    init() {
        let model = model
        glass = GlassPanel(content: QuietHostingView(rootView: BarView(model: model))) { model.isShown ? model.shape : .zero }
    }

    private var panel: QuietPanel { glass.panel }
    var isVisible: Bool { model.isShown }
    /// Where the glass is.
    var frame: CGRect { glass.frame }

    /// Shows it on the display of the front window, or where it is already.
    /// It takes the keyboard only between requests.
    func open() {
        if panel.mayTakeKeyboard { update { $0 = BarText() } }
        appear()
        guard panel.mayTakeKeyboard else { return }
        panel.makeKey()
    }

    func hide() {
        leaving?.cancel()
        guard model.isShown else { return }
        model.isShown = false
        giveKeyboardBack()
        glass.followMouse()
        leaving = Task { [weak self] in
            // For as long as it takes to fade.
            try? await Task.sleep(for: .milliseconds(450))
            if !Task.isCancelled { self?.panel.orderOut(nil) }
        }
    }

    /// While a request runs, the bar never has the keyboard.
    func setRunning(_ isRunning: Bool) {
        panel.mayTakeKeyboard = !isRunning
        if isRunning {
            model.typed = ""
            giveKeyboardBack()
            appear()
        } else {
            leaveWhenRead()
        }
    }

    func setSharing(_ isSharing: Bool) {
        model.isSharing = isSharing
        // Drawn now, not after the first image has left.
        panel.displayIfNeeded()
    }

    func update(_ change: (inout BarText) -> Void) {
        change(&text)
        (model.phase, model.text) = (text.mode, text.line)
    }

    /// Moves off a place, given in the coordinates of `Display`.
    func makeWay(for target: CGRect) async {
        guard isVisible, let area = panel.screen?.visibleFrame else { return }
        let now = glass.frame
        let origin = BarPlacement.origin(for: now.size, in: area, current: now.origin, avoiding: Screens.flipped(target))
        guard origin != now.origin else { return }
        glass.place(origin, isGliding: true)
        try? await Task.sleep(for: .milliseconds(300))
        await panel.waitUntilShownAsIs()
    }

    private func appear() {
        leaving?.cancel()
        if !model.isShown {
            if let area = Screens.frontArea {
                // Its room is wider than the glass, so that is centred instead.
                let size = panel.frame.size
                panel.setFrameOrigin(CGPoint(
                    x: (area.midX - size.width / 2).rounded(), y: area.minY + BarPlacement.margin - Look.margin
                ))
            }
            model.isShown = true
        }
        panel.orderFrontRegardless()
        glass.followMouse()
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
        leaving?.cancel()
        let time: Double
        switch text.mode {
        case .done: time = 1.4
        // About how long it takes to read.
        case .answer, .problem: time = min(max(4, Double(text.line.count) / 14), 16)
        case .asking where !panel.isKeyWindow: time = 0
        default: return
        }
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
