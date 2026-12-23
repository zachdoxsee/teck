import AppKit
import TeccCore

/// What the bar looks like. Its size never changes, so that a new text cannot
/// make it cover something.
final class BarView: NSView, NSTextFieldDelegate {
    var onSend: (String) -> Void = { _ in }
    var onStop: () -> Void = {}
    var onClose: () -> Void = {}

    let field = NSTextField(string: "")
    private let status = NSTextField(wrappingLabelWithString: "")
    private let step = NSTextField(wrappingLabelWithString: "")
    private let sharing = NSTextField(labelWithAttributedString: NSAttributedString(
        string: "● Sharing screen",
        attributes: [.foregroundColor: NSColor.systemRed, .font: NSFont.systemFont(ofSize: 12, weight: .semibold)]
    ))
    private lazy var stop = QuietButton("Stop", target: self, action: #selector(stopClicked))
    private lazy var close = QuietButton("Close", target: self, action: #selector(closeClicked))

    init() {
        super.init(frame: .zero)
        field.placeholderString = "What should Tecc do?"
        field.font = .systemFont(ofSize: 16)
        field.delegate = self
        field.lineBreakMode = .byTruncatingTail
        field.usesSingleLineMode = true
        for (label, lines, size) in [(status, 3, 13.0), (step, 2, 12.0)] {
            label.maximumNumberOfLines = lines
            label.lineBreakMode = .byWordWrapping
            label.cell?.truncatesLastVisibleLine = true
            label.font = .systemFont(ofSize: size)
            label.isSelectable = false
            label.preferredMaxLayoutWidth = 488
        }

        let bottom = NSStackView(views: [sharing, NSView(), stop, close])
        let stack = NSStackView(views: [field, status, step, NSView(), bottom])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let background = PanelBackground(content: stack)
        background.translatesAutoresizingMaskIntoConstraints = false
        addSubview(background)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 520), heightAnchor.constraint(equalToConstant: 186),
            background.widthAnchor.constraint(equalTo: widthAnchor), background.heightAnchor.constraint(equalTo: heightAnchor),
            background.centerXAnchor.constraint(equalTo: centerXAnchor), background.centerYAnchor.constraint(equalTo: centerYAnchor),
            field.widthAnchor.constraint(equalToConstant: 488), bottom.widthAnchor.constraint(equalToConstant: 488),
        ])
        show(BarText(), isRunning: false, isSharing: false)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func show(_ text: BarText, isRunning: Bool, isSharing: Bool) {
        // Plain text, whatever is in it.
        status.stringValue = text.status
        step.stringValue = text.step
        sharing.isHidden = !isSharing
        stop.isHidden = !isRunning
        field.isEnabled = !isRunning
    }

    /// Only Return, not the loss of the keyboard, sends the request.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard command == #selector(NSResponder.insertNewline(_:)) else { return false }
        onSend(textView.string)
        return true
    }

    @objc private func stopClicked() { onStop() }
    @objc private func closeClicked() { onClose() }
}

/// The bar on the screen.
@MainActor
final class Bar {
    let view = BarView()
    private let panel: QuietPanel
    private(set) var text = BarText()
    private var isRunning = false
    private var isSharing = false

    init() { panel = QuietPanel(content: view) }

    var isVisible: Bool { panel.isVisible }
    var frame: CGRect { panel.frame }

    /// Shows it on the display of the front window, or where it is already.
    /// It takes the keyboard only between requests.
    func open() {
        if !panel.isVisible, let area = Screens.frontArea {
            panel.setFrameOrigin(BarPlacement.origin(for: panel.frame.size, in: area))
        }
        panel.orderFrontRegardless()
        guard panel.mayTakeKeyboard else { return }
        panel.makeKey()
        panel.makeFirstResponder(view.field)
    }

    func hide() { panel.orderOut(nil) }

    /// While a request runs, the bar never has the keyboard.
    func setRunning(_ isRunning: Bool) {
        self.isRunning = isRunning
        panel.mayTakeKeyboard = !isRunning
        if isRunning {
            view.field.stringValue = ""
            panel.makeFirstResponder(nil)
            // Leaving the screen is what makes macOS give the keyboard back to
            // the front app. It cannot return, since the panel refuses it now.
            if panel.isKeyWindow {
                panel.orderOut(nil)
                panel.orderFrontRegardless()
            }
        }
        refresh()
    }

    func setSharing(_ isSharing: Bool) {
        self.isSharing = isSharing
        refresh()
        // Drawn now, not after the first image has left.
        panel.displayIfNeeded()
    }

    func update(_ change: (inout BarText) -> Void) {
        change(&text)
        refresh()
    }

    /// Moves off a place, given in the coordinates of `Display`.
    func makeWay(for target: CGRect) async {
        guard panel.isVisible, let area = panel.screen?.visibleFrame else { return }
        let origin = BarPlacement.origin(
            for: panel.frame.size, in: area, current: panel.frame.origin, avoiding: Screens.flipped(target)
        )
        if origin != panel.frame.origin { panel.setFrameOrigin(origin) }
        await panel.waitUntilShownAsIs()
    }

    private func refresh() { view.show(text, isRunning: isRunning, isSharing: isSharing) }
}
