import SwiftUI
import TeccCore

/// The black around the camera, grown a little to both sides. It shows what
/// Tecc does while a request runs, and opens when the mouse is on it.
struct IslandView: View {
    /// Room for the shadow and the widest content.
    static let size = CGSize(width: 560, height: 260)
    static let openWidth = 380.0
    private static let wing = 42.0

    let model: BarModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var isShown: Bool { model.place == .island && !model.isTucked }

    private var isOpen: Bool {
        guard isShown else { return false }
        switch model.phase {
        case .answer, .problem, .unheard, .paused, .listening: return true
        case .working, .givingWay, .ready: return model.isUnderMouse
        case .asking, .done: return false
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Orb(phase: model.phase, loudness: model.loudness)
                Spacer(minLength: model.notch.width)
                if model.isSharing {
                    Image(systemName: "eye.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 20)
                        .help("Tecc can see your screen")
                        .accessibilityLabel("Sharing the screen")
                        .transition(.blurReplace)
                } else if model.phase == .ready, !isOpen {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.65))
                        .frame(width: 20)
                        .help("The microphone is on")
                        .accessibilityHidden(true)
                        .transition(.blurReplace)
                } else {
                    Color.clear.frame(width: 20)
                }
            }
            .padding(.horizontal, isOpen ? 18 : (Self.wing - 20) / 2)
            .frame(height: model.notch.height)
            if isOpen {
                details
                    .padding(.horizontal, 20)
                    .padding(.bottom, 14)
                    .padding(.top, 6)
                    .transition(.blurReplace)
            }
        }
        .opacity(isShown ? 1 : 0)
        // Exactly behind the camera when there is nothing to show.
        .frame(width: isOpen ? Self.openWidth : isShown ? model.notch.width + 2 * Self.wing : model.notch.width)
        .fixedSize(horizontal: false, vertical: true)
        .background { ground }
        .clipShape(outline)
        // Closed, it shows only an orb, and Stop cannot be reached.
        .overlay {
            Color.clear.allowsHitTesting(false)
                .accessibilityElement()
                .accessibilityLabel("Tecc")
                .accessibilityValue(model.words)
                .accessibilityAction(named: model.phase == .ready ? "Turn the microphone off" : "Stop") {
                    if model.phase == .ready { model.onMicrophone() } else { model.onStop() }
                }
                .accessibilityHidden(isOpen || !isShown)
        }
        .shadow(color: .black.opacity(isOpen ? 0.35 : 0), radius: 18, y: 8)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { model.islandShape = $0 }
        .frame(width: Self.size.width, height: Self.size.height, alignment: .top)
        .environment(\.colorScheme, .dark)
        .animation(reduceMotion ? Look.quick : Look.spring, value: isOpen)
        .animation(reduceMotion ? Look.quick : Look.spring, value: isShown)
        .animation(reduceMotion ? Look.quick : Look.spring, value: model.phase)
        .animation(Look.quick, value: model.text)
    }

    private var outline: UnevenRoundedRectangle {
        let radius = isOpen ? 24.0 : 11
        return UnevenRoundedRectangle(bottomLeadingRadius: radius, bottomTrailingRadius: radius, style: .continuous)
    }

    /// The light edge begins below the camera, so the top melts into the screen's own.
    private var ground: some View {
        outline.fill(.black).overlay {
            outline.strokeBorder(LinearGradient(
                stops: [.init(color: .clear, location: 0.35), .init(color: .white.opacity(0.28), location: 1)],
                startPoint: .top, endPoint: .bottom
            ), lineWidth: 1)
            .opacity(isOpen ? 1 : 0)
        }
    }

    /// Something to read, which the user can have read already.
    private var canClose: Bool { [.answer, .problem].contains(model.phase) }

    private var details: some View {
        HStack(alignment: canClose ? .top : .center, spacing: 8) {
            // Plain text, whatever is in it.
            Text(verbatim: model.words)
                .font(.system(size: 14, weight: .medium))
                .lineSpacing(2)
                .lineLimit(canClose ? 8 : 2)
                .foregroundStyle(.white.opacity(0.92))
                .contentTransition(.interpolate)
                .padding(.top, canClose ? 6 : 0)
                .frame(maxWidth: .infinity, alignment: .leading)
            if [.working, .givingWay, .paused].contains(model.phase) {
                if model.phase == .paused { RoundButton("play.fill", "Continue", action: model.onContinue) }
                RoundButton("stop.fill", "Stop", action: model.onStop)
            }
            if canClose { RoundButton("xmark", "Close", action: model.onClose) }
            if model.phase == .ready { MicrophoneButton(model: model) }
        }
    }
}
