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
    /// Its text stays for as long as Tecc says it.
    var isSpeaking = false
    /// It waits for the user's words now, so the microphone may go on.
    var onRest: () -> Void = {}
    private var leaving: Task<Void, Never>?
    private var clearing: Task<Void, Never>?
    private var catching: Task<Void, Never>?
    private var untucking: Task<Void, Never>?
    /// Asked for while the last request was still ending.
    private var opensWhenIdle = false
    /// The request is over, but not everything it used is closed yet.
    private var isEnding = false

    init() {
        let model = model
        glass = GlassPanel(content: QuietHostingView(rootView: BarView(model: model))) { model.place == .bar ? model.shape : .zero }
        let islandView = QuietHostingView(rootView: IslandView(model: model))
        // It lies above the menu bar, so nothing may push its content down.
        islandView.safeAreaRegions = []
        island = GlassPanel(content: islandView) { model.place == .island ? model.islandShape : .zero }
        island.onHover = { model.isUnderMouse = $0 }
        displayChanges = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.placeAnew() } }
    }

    private var displayChanges: (any NSObjectProtocol)?
    isolated deinit { displayChanges.map(NotificationCenter.default.removeObserver) }

    private var panel: QuietPanel { glass.panel }
    var isVisible: Bool { model.place != .nowhere }
    var isForTyping: Bool { model.place == .bar && text.mode == .asking }
    /// Where the glass or the island is.
    var frame: CGRect { model.place == .island ? island.frame : glass.frame }
    /// The same, with the room the island takes when it opens.
    var roomyFrame: CGRect {
        guard model.place == .island else { return glass.frame }
        let now = island.frame, height = max(now.height, model.notch.height + 72), width = max(now.width, IslandView.openWidth)
        return CGRect(x: now.midX - width / 2, y: now.maxY - height, width: width, height: height)
    }

    /// Shows it on the display of the front window, or where it is already.
    /// It takes the keyboard only between requests.
    func open() {
        guard panel.mayTakeKeyboard else {
            if isEnding {
                opensWhenIdle = true
                leaving?.cancel()
            } else { appear() }
            return
        }
        update { $0 = BarText() }
        appear()
        panel.makeKey()
    }

    /// Shows that Tecc hears the user, who may be typing in another app: it
    /// never takes the keyboard.
    func listen() {
        opensWhenIdle = false
        // Talking ends the request that is running.
        if !panel.mayTakeKeyboard { isEnding = true }
        model.loudness = 0
        update { $0.hears("") }
        appear()
    }

    /// Something went wrong before there was a request.
    func tell(_ problem: String) {
        update { $0.apply(.failed(problem)) }
        appear()
        leaveWhenRead()
    }

    /// The user talked, but there were no words.
    func heardNothing() {
        update { $0.heardNothing() }
        appear()
        leaveWhenRead()
    }

    func hide() {
        opensWhenIdle = false
        if model.keepsMicrophoneOn, panel.mayTakeKeyboard { return rest() }
        guard isVisible else { return }
        leaving?.cancel()
        model.place = .nowhere
        giveKeyboardBack()
        clearAwayUnused()
        // What was under it can be clicked at once.
        for panel in [glass, island] { panel.followMouse() }
    }

    /// The microphone stays on: a small light has to say so all the time.
    private func rest() {
        leaving?.cancel()
        giveKeyboardBack()
        update { $0.waitsForWords() }
        appear()
        onRest()
    }

    func keepsMicrophoneOn(_ staysOn: Bool) {
        model.keepsMicrophoneOn = staysOn
        // Whatever else is shown goes by itself. Its button closes the bar.
        if panel.mayTakeKeyboard, !isVisible || [.asking, .ready].contains(text.mode) { hide() }
    }

    /// The user stopped everything. The bar goes as soon as nothing is shared
    /// any more, which may take a request a moment.
    func stopped() {
        opensWhenIdle = false
        if panel.mayTakeKeyboard { hide() } else { update { $0 = BarText() } }
    }

    /// The same, unless nothing runs: then what there is to read stays.
    func requestStopped() { if !panel.mayTakeKeyboard { stopped() } }

    /// While a request runs, the bar never has the keyboard.
    func setRunning(_ isRunning: Bool) {
        panel.mayTakeKeyboard = !isRunning
        isEnding = false
        if isRunning {
            opensWhenIdle = false
            giveKeyboardBack()
            appear()
            model.typed = ""
        } else if opensWhenIdle {
            opensWhenIdle = false
            open()
        } else {
            if model.keepsMicrophoneOn, !isVisible { rest() } else { leaveWhenRead() }
        }
    }

    func setSharing(_ isSharing: Bool) {
        model.isSharing = isSharing
        // Drawn now, not after the first image has left.
        panel.displayIfNeeded()
        island.panel.displayIfNeeded()
        if !isSharing { leaveIfStopped() }
    }

    func update(_ change: (inout BarText) -> Void) {
        var next = text
        change(&next)
        let isOver = [.asking, .answer, .done, .unheard, .problem].contains(next.mode)
        // What still comes from a request that is over says nothing new.
        guard !isEnding || isOver || next.mode == .listening else { return }
        text = next
        if isOver, !panel.mayTakeKeyboard { isEnding = true }
        if text.mode != .working { model.isTucked = false }
        if isEnding, text.mode == .asking { return leaveIfStopped() }
        (model.phase, model.text) = (text.mode, text.line)
    }

    /// Stopped by the user: gone at once, or as soon as nothing is shared any
    /// more, so that the sign for it stays true.
    private func leaveIfStopped() {
        guard isEnding, text.mode == .asking else { return }
        if model.isSharing { model.phase = .givingWay } else if !opensWhenIdle { hide() }
    }

    /// Moves off a place, given in the coordinates of `Display`. Call `acted()`
    /// once the click has been sent.
    func makeWay(for target: CGRect) async {
        let target = Screens.flipped(target)
        for panel in [glass, island] { panel.letClicksThrough(panel.panel.frame.intersects(target)) }
        catching?.cancel()
        catching = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { self?.acted() }
        }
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
                try? await Task.sleep(for: .seconds(6))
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

    /// The user can click the bar again.
    func acted() {
        catching?.cancel()
        for panel in [glass, island] { panel.letClicksThrough(false) }
    }

    /// A display was added, taken away or changed.
    private func placeAnew() {
        guard isVisible else { return }
        let hadKeyboard = panel.isKeyWindow
        model.place = .nowhere
        appear()
        if hadKeyboard { panel.makeKey() }
        if panel.mayTakeKeyboard, text.mode != .asking { leaveWhenRead() }
    }

    // MARK: - Coming and going

    private func appear() {
        leaving?.cancel()
        let screen = Screens.frontScreen
        // Only typing needs the bar when the microphone stays on.
        let belongsOnIsland = !panel.mayTakeKeyboard || (model.keepsMicrophoneOn && text.mode != .asking)
        // A running request stays where it is shown already.
        if belongsOnIsland, mayUseIsland, model.place != .island, let screen, let notch = screen.notch {
            showIsland(on: screen, around: notch)
        } else if model.place == .nowhere || (model.place == .island && !belongsOnIsland) {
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
        clearing?.cancel()
        clearing = Task { [weak self] in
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
        guard isVisible else { return }
        let time: Double
        switch text.mode {
        case .done: time = 1.4
        case .unheard: time = 1.1
        // About how long it takes to read.
        case .answer, .problem: time = min(max(3, Double(text.line.count) / 18), 15)
        case .asking where !panel.isKeyWindow: time = 0
        default: return
        }
        leaving?.cancel()
        leaving = Task { [weak self] in
            try? await Task.sleep(for: .seconds(time))
            // Not while the mouse is on it, or while it says that Tecc sees the screen.
            while !Task.isCancelled, let self, self.isVisible, self.isSpeaking || self.model.isSharing || (self.text.mode != .unheard && (self.model.place == .island ? self.island : self.glass).isUnderMouse) {
                try? await Task.sleep(for: .milliseconds(300))
            }
            if !Task.isCancelled { self?.hide() }
        }
    }
}
