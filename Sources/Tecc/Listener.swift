import AVFoundation
import Speech
import TeccCore

/// One recording that becomes text on this Mac while the user talks.
@MainActor
final class Listener: Listening {
    private let source: any SoundSource
    private let speech: SpeechModel
    private var work: Task<String, any Error>?

    init(source: any SoundSource = Microphone(), speech: SpeechModel) {
        self.source = source
        self.speech = speech
    }

    func start(_ tell: @escaping @MainActor (Heard) -> Void) {
        let (source, speech) = (source, speech)
        // Not on the main thread, which has the bar to draw.
        work = Task.detached(priority: .userInitiated) {
            do {
                // The sound waits in its stream until the model is ready.
                let sound = try await source.start()
                return try await Self.transcribe(sound, with: try await speech.take(), tell)
            } catch {
                await source.stop(after: nil)
                if !(error is CancellationError) { await tell(.failed(error)) }
                throw error
            }
        }
    }

    func finish(at end: TimeInterval) async throws -> String {
        guard let work else { return "" }
        await source.stop(after: end)
        return try await work.value
    }

    func cancel() {
        work?.cancel()
        Task.detached(priority: .userInitiated) { [source] in await source.stop(after: nil) }
    }

    private nonisolated static func transcribe(
        _ sound: SoundStream, with ready: SpeechModel.Ready,
        _ tell: @escaping @MainActor (Heard) -> Void
    ) async throws -> String {
        let (inputs, input) = AsyncStream.makeStream(of: AnalyzerInput.self)
        let reading = Task {
            // Nobody should talk on while no text comes any more.
            defer { input.finish() }
            var transcript = Transcript()
            for try await result in ready.transcriber.results {
                transcript.add(String(result.text.characters), isFinal: result.isFinal)
                await tell(.text(transcript.text))
            }
            return transcript.text
        }
        do {
            try await ready.analyzer.start(inputSequence: inputs)
            // It also takes a change of format, when another microphone takes over
            // halfway. A second converter would begin at time zero again, which
            // the analyzer refuses.
            let converter = AnalyzerInputConverter(analyzerFormat: ready.format)
            for try await piece in sound {
                await tell(.loudness(level(of: piece)))
                for part in try converter.convert(AVAudioPCMBuffer(copying: piece), at: nil) { if case .terminated = input.yield(part) {
                    // The text ended before the sound. Half a request is worse than none.
                    _ = try await reading.value
                    throw SpeechModel.Problem.endedEarly
                } }
            }
            try Task.checkCancellation()
            for part in try converter.flush() { input.yield(part) }
            input.finish()
            try await ready.analyzer.finalizeAndFinishThroughEndOfInput()
            return try await reading.value
        } catch {
            input.finish()
            reading.cancel()
            await ready.analyzer.cancelAndFinishNow()
            throw error
        }
    }

    private nonisolated static func level(of piece: AVReadOnlyAudioPCMBuffer) -> Double {
        guard case .float(let samples) = piece.channelData(0) else { return 0 }
        var squares = 0.0
        for index in samples.indices { squares += Double(samples[index] * samples[index]) }
        return Loudness.level(squares: squares, count: samples.count)
    }
}
