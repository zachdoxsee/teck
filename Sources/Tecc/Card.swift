import AppKit
import TeccCore

/// Reports real clicks only: when the button went down, and the programs that
/// sent the events. Pressing it in any other way reports no events, so that
/// nothing but the mouse can choose Allow. It has no key and takes no focus.
final class CardButton: NSButton {
    private let onPress: (_ pressed: TimeInterval, _ sourcePIDs: [Int64]) -> Void

    init(_ title: String, onPress: @escaping (_ pressed: TimeInterval, _ sourcePIDs: [Int64]) -> Void) {
        self.onPress = onPress
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .push
        refusesFirstResponder = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        isHighlighted = true
        defer { isHighlighted = false }
        while let next = window?.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            let isInside = bounds.contains(convert(next.locationInWindow, from: nil))
            isHighlighted = isInside
            guard next.type == .leftMouseUp else { continue }
            if isInside { onPress(event.timestamp, [Self.source(of: event), Self.source(of: next)]) }
            return
        }
    }

    override func performClick(_ sender: Any?) { onPress(ProcessInfo.processInfo.systemUptime, []) }
    override func accessibilityPerformPress() -> Bool {
        performClick(nil)
        return true
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool { false }
    override func keyDown(with event: NSEvent) { nextResponder?.keyDown(with: event) }

    /// 0 for the mouse itself. An event that cannot tell is no real one.
    private static func source(of event: NSEvent) -> Int64 {
        event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) ?? -1
    }
}

final class CardView: NSView {
    /// Says why a click did not count.
    let hint = NSTextField(wrappingLabelWithString: "")

    init(summary: String, onAllow: @escaping (TimeInterval, [Int64]) -> Void, onCancel: @escaping (TimeInterval) -> Void) {
        super.init(frame: .zero)
        let title = NSTextField(labelWithString: "Allow this?")
        title.font = .systemFont(ofSize: 15, weight: .semibold)

        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.autohidesScrollers = false
        scroll.scrollerStyle = .legacy
        let text = scroll.documentView as! NSTextView
        text.isRichText = false
        text.isEditable = false
        text.isSelectable = false
        text.drawsBackground = false
        text.font = .systemFont(ofSize: 13)
        text.textColor = .labelColor
        text.textContainerInset = NSSize(width: 0, height: 4)
        // All of it, as plain text.
        text.string = summary

        hint.font = .systemFont(ofSize: 11)
        hint.maximumNumberOfLines = 2
        hint.isSelectable = false
        hint.preferredMaxLayoutWidth = 290

        let cancel = CardButton("Cancel") { pressed, _ in onCancel(pressed) }
        let allow = CardButton("Allow", onPress: onAllow)
        let buttons = NSStackView(views: [hint, NSView(), cancel, allow])

        let stack = NSStackView(views: [title, scroll, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
        let background = PanelBackground(content: stack)
        background.translatesAutoresizingMaskIntoConstraints = false
        addSubview(background)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 520), heightAnchor.constraint(equalToConstant: 260),
            background.widthAnchor.constraint(equalTo: widthAnchor), background.heightAnchor.constraint(equalTo: heightAnchor),
            background.centerXAnchor.constraint(equalTo: centerXAnchor), background.centerYAnchor.constraint(equalTo: centerYAnchor),
            scroll.widthAnchor.constraint(equalToConstant: 484), buttons.widthAnchor.constraint(equalToConstant: 484),
            cancel.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
            allow.widthAnchor.constraint(greaterThanOrEqualToConstant: 80),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}

/// The card on the screen, next to the bar. It never has the keyboard.
@MainActor
final class Card: ApprovalCard {
    private let bar: Bar
    private var panel: QuietPanel?
    /// The latest one that was closed.
    private var closed: QuietPanel?

    init(nextTo bar: Bar) { self.bar = bar }

    func show(_ summary: String, answer: @escaping @MainActor (Bool) -> Void) -> Bool {
        close()
        // Set once the card is there, since building it takes a moment.
        var shown = TimeInterval.infinity
        weak var card: CardView?
        /// Whether the click counts. If not, the card says why.
        func counts(_ pressed: TimeInterval, _ sources: [Int64]?) -> Bool {
            let problem = ApprovalClick.hint(pressed: pressed, shown: shown, sourcePIDs: sources)
            card?.hint.stringValue = problem ?? ""
            return problem == nil
        }
        let view = CardView(summary: summary, onAllow: { pressed, sources in
            if counts(pressed, sources) { answer(true) }
        }, onCancel: { pressed in
            if counts(pressed, nil) { answer(false) }
        })
        card = view
        let panel = QuietPanel(content: view)
        guard let area = Screens.frontArea else { return false }
        // Above the bar if there is room, and never over its Stop button.
        let above = CGPoint(x: bar.frame.minX, y: bar.frame.maxY + BarPlacement.margin)
        let fits = area.contains(CGRect(origin: above, size: panel.frame.size))
        panel.setFrameOrigin(BarPlacement.origin(
            for: panel.frame.size, in: area, current: bar.isVisible && fits ? above : nil,
            avoiding: bar.isVisible ? bar.frame : nil
        ))
        panel.orderFrontRegardless()
        shown = ProcessInfo.processInfo.systemUptime
        guard panel.isVisible else { return false }
        self.panel = panel
        return true
    }

    func close() {
        guard let panel else { return }
        panel.orderOut(nil)
        closed = panel
        self.panel = nil
    }

    /// It may cover the target, so it has to be gone before anything is done.
    func waitUntilGone() async {
        await closed?.waitUntilShownAsIs()
        closed = nil
    }
}
