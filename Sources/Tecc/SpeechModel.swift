import AppKit
import AVFoundation
import Speech

/// Apple's model that turns speech into text on this Mac. One is always kept
/// ready, because getting ready takes longer than a short request.
actor SpeechModel {
    /// Good for one recording.
    struct Ready: Sendable {
        let transcriber: SpeechTranscriber
        let analyzer: SpeechAnalyzer
        let format: AVAudioFormat
    }

    enum Status: Sendable { case installed, needsDownload, unavailable }

    enum Problem: LocalizedError {
        case notInstalled, unavailable, endedEarly
        var errorDescription: String? {
            switch self {
            case .notInstalled: "Tecc needs Apple's speech model to hear you. Download it in the Tecc window."
            case .unavailable: "This Mac cannot turn speech into text. You can still type."
            case .endedEarly: "Your Mac stopped turning speech into text. Try again, or type it."
            }
        }
    }

    private var next: Task<Ready, any Error>?

    /// Loads the model, without the microphone and without downloading. Call it
    /// at launch.
    func prepare() { if next == nil { next = Task { try await Self.make() } } }

    func take() async throws -> Ready {
        let kept = next
        next = nil
        let ready: Ready
        // The one from the launch can have failed for a reason that is gone.
        if let kept, let good = try? await kept.value { ready = good } else { ready = try await Self.make() }
        prepare()
        return ready
    }

    func status() async -> Status {
        guard SpeechTranscriber.isAvailable else { return .unavailable }
        return switch await AssetInventory.status(forModules: [await Self.transcriber()]) {
        case .installed: .installed
        case .supported, .downloading: .needsDownload
        default: .unavailable
        }
    }

    /// Only when the user asks for it.
    func download() async throws {
        let request = try await AssetInventory.assetInstallationRequest(supporting: [await Self.transcriber()])
        try await request?.downloadAndInstall()
        next = nil
        prepare()
    }

    private static func make() async throws -> Ready {
        guard SpeechTranscriber.isAvailable else { throw Problem.unavailable }
        let transcriber = await transcriber()
        // Without a reservation macOS may take the model away again. It fails
        // when there is one already.
        for locale in transcriber.selectedLocales { _ = try? await AssetInventory.reserve(locale: locale) }
        guard await AssetInventory.status(forModules: [transcriber]) == .installed else { throw Problem.notInstalled }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            throw Problem.unavailable
        }
        let analyzer = SpeechAnalyzer(
            modules: [transcriber], options: .init(priority: .userInitiated, modelRetention: .processLifetime))
        try await analyzer.prepareToAnalyze(in: format)
        return Ready(transcriber: transcriber, analyzer: analyzer, format: format)
    }

    /// For the Mac's language, or else for English.
    private static func transcriber() async -> SpeechTranscriber {
        let language = Locale(identifier: Locale.preferredLanguages.first ?? "en-US")
        let locale = await SpeechTranscriber.supportedLocale(equivalentTo: language) ?? Locale(identifier: "en-US")
        return SpeechTranscriber(
            locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [])
    }
}

/// For Tecc's window: says that the speech model is missing, with a button to
/// download it. Hidden when nothing is missing.
final class SpeechModelView: NSStackView {
    private let speech: SpeechModel
    private let label = NSTextField(wrappingLabelWithString: "")
    private lazy var button = NSButton(title: "Download", target: self, action: #selector(download))
    private var isDownloading = false

    init(speech: SpeechModel) {
        self.speech = speech
        super.init(frame: .zero)
        for view in [label, button] { addArrangedSubview(view) }
        orientation = .vertical
        alignment = .leading
        spacing = 10
        label.preferredMaxLayoutWidth = 380
        isHidden = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func refresh() {
        Task {
            let status = await speech.status()
            guard !isDownloading else { return }
            isHidden = status == .installed
            button.isHidden = status != .needsDownload
            label.stringValue = status == .needsDownload
                ? "To talk to Tecc, this Mac needs Apple's speech model. It is downloaded from Apple."
                : SpeechModel.Problem.unavailable.localizedDescription
        }
    }

    @objc private func download() {
        isDownloading = true
        button.isEnabled = false
        label.stringValue = "Downloading Apple's speech model…"
        Task {
            var problem: String?
            do { try await speech.download() } catch { problem = "The download did not work: \(error.localizedDescription)" }
            isDownloading = false
            button.isEnabled = true
            if let problem { label.stringValue = problem } else { refresh() }
        }
    }
}
