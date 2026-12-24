import SwiftUI
import TeccCore

@MainActor @Observable
final class BarModel {
    var phase = BarText.Mode.asking
    /// One line, or a few for an answer or a problem.
    var text = ""
    var typed = ""
    /// From 0 to 1, while listening.
    var loudness = 0.0
    var isSharing = false
    var keepsMicrophoneOn = false
    var place = Place.nowhere
    /// Where the glass and the island are inside their panels, with y downwards.
    var shape = CGRect.zero
    var islandShape = CGRect.zero
    /// The size of the black around the camera.
    var notch = CGSize.zero
    var isUnderMouse = false
    /// Out of the way of a click for a moment.
    var isTucked = false
    @ObservationIgnored var onSend: (String) -> Void = { _ in }
    @ObservationIgnored var onStop: () -> Void = {}
    @ObservationIgnored var onContinue: () -> Void = {}
    @ObservationIgnored var onClose: () -> Void = {}
    @ObservationIgnored var onMicrophone: () -> Void = {}

    enum Place { case nowhere, bar, island }

    /// The text, or what the phase alone says.
    var words: String {
        guard text.isEmpty else { return text }
        return switch phase {
        case .listening: "Listening"
        case .ready: "Just talk"
        case .working, .givingWay: "Working"
        case .paused: "Paused"
        case .done: "Done"
        case .unheard: "Didn’t catch that"
        case .asking, .answer, .problem: ""
        }
    }
}

enum Look {
    static let violet = Color(red: 0.55, green: 0.3, blue: 1)
    /// For small marks on glass, which have to be seen on anything.
    static let mark = Color(red: 0.45, green: 0.2, blue: 0.95)
    /// One spring for everything, so that all of it feels like one thing.
    static let spring = Animation.spring(duration: 0.42, bounce: 0.18)
    static let quick = Animation.smooth(duration: 0.22)
    /// Room for the shadow around the glass.
    static let margin = 44.0
}

/// As wide as its content, and wrapped where it would get wider than this.
struct Wrapped: ViewModifier {
    let width: Double

    func body(content: Content) -> some View { Fit(width: width) { content } }

    private struct Fit: Layout {
        let width: Double

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            subviews.first?.sizeThatFits(ProposedViewSize(width: width, height: nil)) ?? .zero
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
        }
    }
}

/// Clear glass with a thin light edge and a soft shadow.
struct Glass<Outline: InsettableShape>: ViewModifier {
    let outline: Outline

    func body(content: Content) -> some View {
        content
            // Lifts the glass over dark windows, where it would turn grey.
            .background(.white.opacity(0.32), in: outline)
            .glassEffect(.regular.tint(.white.opacity(0.35)), in: outline)
            .overlay {
                outline.strokeBorder(LinearGradient(
                    colors: [.white.opacity(0.85), .white.opacity(0.3), .white.opacity(0.55)],
                    startPoint: .topLeading, endPoint: .bottomTrailing
                ), lineWidth: 1)
                .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.2), radius: 22, y: 10)
            .shadow(color: .black.opacity(0.1), radius: 3, y: 1)
            // Always light: dark glass turns to grey mud over a white page.
            .environment(\.colorScheme, .light)
    }
}

struct BarView: View {
    @Bindable var model: BarModel
    @FocusState private var isTyping: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isTall: Bool { [.answer, .problem].contains(model.phase) }

    var body: some View {
        VStack {
            Spacer(minLength: 0)
            if model.place == .bar {
                capsule
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { model.shape = $0 }
                    .transition(reduceMotion ? .opacity : AnyTransition(.blurReplace).combined(with: .scale(scale: 0.92)).combined(with: .offset(y: 14)))
            }
        }
        .padding(Look.margin)
        .frame(width: 560 + 2 * Look.margin, height: 190 + 2 * Look.margin)
        .animation(reduceMotion ? Look.quick : Look.spring, value: model.phase)
        .animation(reduceMotion ? Look.quick : Look.spring, value: model.place)
        .animation(Look.quick, value: model.text)
        .onChange(of: model.phase == .asking && model.place == .bar, initial: true) { _, isAsking in
            isTyping = isAsking
            // The field has to be there before it can take the keyboard.
            if isAsking { Task { isTyping = true } }
        }
    }

    private var capsule: some View {
        HStack(alignment: isTall ? .top : .center, spacing: 12) {
            Orb(phase: model.phase, loudness: model.loudness)
                .padding(.top, isTall ? 1 : 0)
            words
            trailing
        }
        .padding(.leading, 17)
        .padding(.trailing, trailingRoom)
        .padding(.vertical, isTall ? 16 : 0)
        .frame(minHeight: 50)
        .frame(maxWidth: 560)
        .fixedSize(horizontal: true, vertical: true)
        .modifier(Glass(outline: RoundedRectangle(cornerRadius: 25, style: .continuous)))
    }

    private var trailingRoom: Double {
        switch model.phase {
        case .listening, .done, .unheard: 20
        default: 9
        }
    }

    @ViewBuilder private var words: some View {
        switch model.phase {
        case .asking:
            TextField("", text: $model.typed, prompt: Text("What should I do?").foregroundStyle(.secondary))
                .textFieldStyle(.plain)
                .font(.system(size: 16))
                .focused($isTyping)
                .onSubmit { model.onSend(model.typed) }
                .onExitCommand { model.onClose() }
                .frame(width: 360)
                .transition(.blurReplace)
        case .answer, .problem:
            // Plain text, whatever is in it.
            Text(verbatim: model.text)
                .font(.system(size: 15))
                .lineSpacing(2)
                .lineLimit(7)
                .modifier(Wrapped(width: 430))
                .padding(.vertical, 4)
                .transition(.blurReplace)
        default:
            Text(verbatim: model.words)
                .font(.system(size: 14, weight: .medium))
                .lineLimit(1)
                // The newest words count while listening.
                .truncationMode(model.phase == .listening ? .head : .tail)
                .foregroundStyle(.primary.opacity([.paused, .givingWay, .unheard].contains(model.phase) ? 0.7 : 1))
                .contentTransition(.interpolate)
                .frame(maxWidth: 380, alignment: .leading)
                .transition(.blurReplace)
        }
    }

    @ViewBuilder private var trailing: some View {
        let hasButtons = [.working, .givingWay, .paused].contains(model.phase)
        let canClose = [.answer, .problem].contains(model.phase), hasMicrophone = [.asking, .ready].contains(model.phase)
        if hasButtons || canClose || hasMicrophone || model.isSharing {
            HStack(spacing: 6) {
                if model.isSharing {
                    Image(systemName: "eye.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .help("Tecc can see your screen")
                        .accessibilityLabel("Sharing the screen")
                        .padding(.trailing, 2)
                }
                if model.phase == .paused { RoundButton("play.fill", "Continue", action: model.onContinue) }
                if hasButtons { RoundButton("stop.fill", "Stop", action: model.onStop) }
                if canClose { RoundButton("xmark", "Close", action: model.onClose) }
                if hasMicrophone { MicrophoneButton(model: model) }
            }
            // Level with the first line.
            .padding(.top, canClose ? -5 : 0)
            .transition(.blurReplace)
        }
    }
}

/// Keeps the microphone on, so that nobody has to hold a key to talk.
struct MicrophoneButton: View {
    let model: BarModel

    var body: some View {
        RoundButton(
            model.keepsMicrophoneOn ? "mic.fill" : "mic",
            model.keepsMicrophoneOn ? "Turn the microphone off" : "Keep the microphone on",
            isOn: model.keepsMicrophoneOn, action: model.onMicrophone
        )
    }
}

struct RoundButton: View {
    let symbol, name: String
    let isOn: Bool
    let action: () -> Void
    @State private var isOver = false

    init(_ symbol: String, _ name: String, isOn: Bool = false, action: @escaping () -> Void) {
        (self.symbol, self.name, self.isOn, self.action) = (symbol, name, isOn, action)
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .bold))
                .frame(width: 32, height: 32)
                .foregroundStyle(isOn ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
                .background(isOn ? Look.violet.opacity(isOver ? 0.8 : 1) : .primary.opacity(isOver ? 0.16 : 0.08), in: .circle)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .onHover { isOver = $0 }
        .animation(Look.quick, value: isOver)
        .help(name)
        .accessibilityLabel(name)
    }
}

/// The small light that shows what Tecc is doing, in the pointer's colour.
struct Orb: View {
    let phase: BarText.Mode
    let loudness: Double
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var mark: Color { scheme == .dark ? Color(red: 0.76, green: 0.63, blue: 1) : Look.mark }

    var body: some View {
        ZStack {
            switch phase {
            case .listening: Wave(loudness: loudness).transition(.blurReplace)
            case .done:
                Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(mark)
                    .transition(.blurReplace)
            case .problem:
                Image(systemName: "exclamationmark").font(.system(size: 13, weight: .bold)).foregroundStyle(.orange)
                    .transition(.blurReplace)
            default:
                TimelineView(.animation(minimumInterval: 1 / 30, paused: phase != .working || reduceMotion)) { time in
                    let beat = phase == .working ? (sin(time.date.timeIntervalSinceReferenceDate * 3.4) + 1) / 2 : 0.5
                    let isResting = [.paused, .givingWay, .unheard].contains(phase)
                    Circle()
                        .fill(RadialGradient(
                            colors: [Color(red: 0.8, green: 0.68, blue: 1), Look.violet],
                            center: .init(x: 0.35, y: 0.3), startRadius: 0, endRadius: 9
                        ))
                        .frame(width: 11, height: 11)
                        .shadow(color: Look.violet.opacity(0.45 + 0.45 * beat), radius: 4 + 5 * beat)
                        .opacity(isResting ? 0.4 : 1)
                }
                .transition(.blurReplace)
            }
        }
        .frame(width: 20, height: 20)
        .accessibilityHidden(true)
    }
}

private struct Wave: View {
    let loudness: Double

    var body: some View {
        HStack(spacing: 2.5) {
            ForEach(0..<4, id: \.self) { index in
                Capsule().fill(Look.mark)
                    .frame(width: 2.5, height: 4 + 14 * loudness * [0.6, 1, 0.8, 0.5][index])
            }
        }
        .animation(.smooth(duration: 0.12), value: loudness)
    }
}
