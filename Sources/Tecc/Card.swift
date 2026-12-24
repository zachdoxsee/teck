import AppKit
import SwiftUI
import TeccCore

/// Reports real clicks only: when the button went down, and the programs that
/// sent the events. Pressing it in any other way reports no events, so that
/// nothing but the mouse can choose Allow. It has no key and takes no focus.
final class CardButton: NSButton {
    private let onPress: (_ pressed: TimeInterval, _ sourcePIDs: [Int64]) -> Void

    private let isMain: Bool

    init(_ title: String, isMain: Bool, onPress: @escaping (_ pressed: TimeInterval, _ sourcePIDs: [Int64]) -> Void) {
        self.onPress = onPress
        self.isMain = isMain
        super.init(frame: .zero)
        isBordered = false
        refusesFirstResponder = true
        wantsLayer = true
        layer?.cornerCurve = .continuous
        self.title = title
        style()
    }

    override var title: String { didSet { style() } }

    private func style() {
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: isMain ? NSColor.white : NSColor.labelColor,
        ])
        invalidateIntrinsicContentSize()
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: max(super.intrinsicContentSize.width + 32, 84), height: 34)
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.cornerRadius = bounds.height / 2
        layer?.backgroundColor = isMain
            ? PointerLayer.color.withAlphaComponent(isHighlighted ? 0.75 : 1).cgColor
            : NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.18 : 0.08).cgColor
    }

    override var isHighlighted: Bool { didSet { needsDisplay = true } }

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

@MainActor @Observable
final class CardModel {
    /// Says why a click did not count.
    var hint = ""
    var isShown = false
    /// Whether there is more text than fits, and whether its end was seen.
    var isLong = false
    var wasReadToTheEnd = false
}

struct CardView: View {
    static let width = 400.0
    private nonisolated static let longest = 300.0

    let summary: String
    let model: CardModel
    let onAllow: (TimeInterval, [Int64]) -> Void
    let onCancel: (TimeInterval) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var hasMore: Bool { model.isLong && !model.wasReadToTheEnd }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Allow this?").font(.system(size: 15, weight: .semibold))
            // All of it, as plain text.
            ScrollView {
                Text(verbatim: summary)
                    .font(.system(size: 13.5))
                    .lineSpacing(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: Bool.self) { $0.size.height > Self.longest + 1 } action: { model.isLong = $0 }
            }
            .onScrollGeometryChange(for: Bool.self) {
                // Empty before the text is laid out, which is not the end of it.
                $0.contentSize.height > 0 && $0.containerSize.height > 0 && $0.visibleRect.maxY >= $0.contentSize.height - 8
            } action: { _, isAtEnd in
                if isAtEnd { model.wasReadToTheEnd = true }
            }
            // Fades where it goes on.
            .mask {
                LinearGradient(
                    stops: [.init(color: .black, location: 0.8), .init(color: .black.opacity(hasMore ? 0.1 : 1), location: 1)],
                    startPoint: .top, endPoint: .bottom
                )
            }
            .overlay(alignment: .bottom) {
                if hasMore {
                    Label("More below", systemImage: "chevron.down")
                        .font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                        .allowsHitTesting(false).transition(.opacity)
                }
            }
            .animation(Look.quick, value: hasMore)
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicatorsFlash(onAppear: true)
            .frame(maxHeight: Self.longest)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Text(model.hint).font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(3).frame(maxWidth: .infinity, alignment: .leading)
                Press(title: "Cancel", isMain: false) { pressed, _ in onCancel(pressed) }.fixedSize()
                Press(title: "Allow", isMain: true, onPress: onAllow).fixedSize()
            }
        }
        .padding(20)
        .frame(width: Self.width)
        .modifier(Glass(outline: RoundedRectangle(cornerRadius: 28, style: .continuous)))
        .opacity(model.isShown ? 1 : 0)
        .scaleEffect(model.isShown || reduceMotion ? 1 : 0.94, anchor: .bottom)
        .offset(y: model.isShown || reduceMotion ? 0 : 12)
        .padding(Look.margin)
        .animation(reduceMotion ? Look.quick : Look.spring, value: model.isShown)
    }

    private struct Press: NSViewRepresentable {
        let title: String, isMain: Bool
        let onPress: (TimeInterval, [Int64]) -> Void

        func makeNSView(context: Context) -> CardButton { CardButton(title, isMain: isMain, onPress: onPress) }
        func updateNSView(_ view: CardButton, context: Context) {}
    }
}

/// The card on the screen, next to the bar. It never has the keyboard.
@MainActor
final class Card: ApprovalCard {
    private let bar: Bar
    private var glass: GlassPanel?
    /// The latest one that was closed.
    private var closed: GlassPanel?

    init(nextTo bar: Bar) { self.bar = bar }

    func show(_ summary: String, answer: @escaping @MainActor (Bool) -> Void) -> Bool {
        close()
        // Set once the card is there, since building it takes a moment.
        var shown = TimeInterval.infinity
        let model = CardModel()
        /// Whether the click counts. If not, the card says why.
        func counts(_ pressed: TimeInterval, _ sources: [Int64]?) -> Bool {
            let problem = ApprovalClick.hint(pressed: pressed, shown: shown, sourcePIDs: sources)
            model.hint = problem ?? ""
            return problem == nil
        }
        let view = QuietHostingView(rootView: CardView(summary: summary, model: model, onAllow: { pressed, sources in
            guard counts(pressed, sources) else { return }
            // Nobody can allow what they have not seen.
            if model.isLong, !model.wasReadToTheEnd { return model.hint = "Scroll down to read all of it first." }
            answer(true)
        }, onCancel: { pressed in
            if counts(pressed, nil) { answer(false) }
        }))
        let room = view.fittingSize
        let glass = GlassPanel(content: view) {
            CGRect(origin: .zero, size: room).insetBy(dx: Look.margin, dy: Look.margin)
        }
        guard let area = Screens.frontArea else { return false }
        let around = bar.roomyFrame
        // Next to the bar if there is room, and never over its Stop button.
        let size = glass.frame.size, x = around.midX - size.width / 2
        let near = [around.maxY + 14, around.minY - 14 - size.height].map { CGPoint(x: x, y: $0) }
            .first { area.contains(CGRect(origin: $0, size: size)) }
        glass.place(BarPlacement.origin(
            for: size, in: area, current: bar.isVisible ? near : nil,
            avoiding: bar.isVisible ? around : nil
        ))
        glass.panel.orderFrontRegardless()
        glass.followMouse()
        shown = ProcessInfo.processInfo.systemUptime
        guard glass.panel.isVisible else { return false }
        model.isShown = true
        self.glass = glass
        return true
    }

    func close() {
        guard let glass else { return }
        glass.panel.orderOut(nil)
        closed = glass
        self.glass = nil
    }

    /// It may cover the target, so it has to be gone before anything is done.
    func waitUntilGone() async {
        await closed?.panel.waitUntilShownAsIs()
        closed = nil
    }
}
