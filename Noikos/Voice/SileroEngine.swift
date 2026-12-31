import Foundation

// Owned only by VoiceInference. Copy all borrowed ONNX output before the next call.
final class SileroEngine {
    let directory: URL
    private let runtime: Runtime
    private let accentor: SileroText.Accentor
    private var pronunciations: SileroText.Pronunciations?

    init(directory: URL) throws {
        self.directory = directory
        let runtime = try Runtime(directory: directory)
        self.runtime = runtime
        accentor = try SileroText.Accentor(directory: directory, ngram: runtime.stress, homographs: runtime.homographs)
    }

    func render(_ text: String, speaker: SileroSpeaker, speed: Float) throws -> [Float] {
        if pronunciations == nil, text.utf8.contains(where: { (65...90).contains($0) || (97...122).contains($0) }) {
            pronunciations = try SileroText.Pronunciations(contentsOf: directory.appendingPathComponent("cmudict.dict"))
        }
        let sequences = try SileroText.sequences(text, accentor: accentor, pronunciation: pronunciations?.phones(for:))
        var samples = [Float]()
        for tokens in sequences {
            try Task.checkCancellation()
            var output = SileroFloats()
            let success = NoikosSileroSpeak(runtime.handle, tokens, tokens.count, speaker.modelID, speed,
                                            { Task.isCancelled }, &output)
            try Task.checkCancellation()
            guard success, let data = output.data, output.count > 0 else { throw Failure.speech }
            samples.append(contentsOf: UnsafeBufferPointer(start: data, count: output.count))
        }
        return samples
    }

    private enum Failure: LocalizedError {
        case open, stress, speech

        var errorDescription: String? {
            switch self {
            case .open: "Не удалось открыть Silero v5."
            case .stress: "Не удалось расставить ударения в Silero v5."
            case .speech: "Silero v5 не удалось озвучить текст."
            }
        }
    }

    private final class Runtime {
        let handle: OpaquePointer

        init(directory: URL) throws {
            guard let handle = NoikosSileroCreate(directory.path) else { throw Failure.open }
            self.handle = handle
        }

        deinit { NoikosSileroDestroy(handle) }

        func stress(_ ids: [Int64], _ offsets: [Int64]) throws -> (stress: [Float], yo: [Float]) {
            try Task.checkCancellation()
            var stress = SileroFloats()
            var yo = SileroFloats()
            guard NoikosSileroStress(handle, ids, ids.count, offsets, offsets.count, &stress, &yo)
            else { throw Failure.stress }
            return (Array(UnsafeBufferPointer(start: stress.data, count: stress.count)),
                    Array(UnsafeBufferPointer(start: yo.data, count: yo.count)))
        }

        func homographs(_ ids: [Int64], _ width: Int, _ starts: [Int64], _ ends: [Int64]) throws -> [Float] {
            try Task.checkCancellation()
            var scores = SileroFloats()
            guard starts.count == ends.count, width > 0, ids.count == width * starts.count,
                  NoikosSileroHomographs(handle, ids, width, starts, ends, starts.count, &scores)
            else { throw Failure.stress }
            return Array(UnsafeBufferPointer(start: scores.data, count: scores.count))
        }
    }
}
