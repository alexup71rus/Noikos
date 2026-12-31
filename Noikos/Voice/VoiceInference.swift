import Foundation

actor VoiceInference {
    static let shared = VoiceInference()

    private var silero: SileroEngine?
    private var synthesizer: Synthesizer?
    private var phonemeData: URL?

    private init() {}

    func synthesize(_ text: String, directory: URL, speed: Float, speaker: SileroSpeaker? = nil,
                    piperSpeaker: Int32 = 0) throws -> Data {
        try Task.checkCancellation()
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.utf8.contains(0), speed.isFinite, speed > 0 else {
            throw InferenceError.invalidSpeechRequest
        }

        if let speaker {
            synthesizer = nil
            if silero?.directory != directory {
                silero = nil
                silero = try SileroEngine(directory: directory)
            }
            guard let silero else { throw InferenceError.synthesisModelFailed }
            let samples = try silero.render(text, speaker: speaker, speed: speed)
            return try samples.withUnsafeBufferPointer {
                guard let base = $0.baseAddress, let count = Int32(exactly: $0.count), count > 0 else {
                    throw InferenceError.synthesisFailed
                }
                return try wav(base, count: count, sampleRate: 48_000)
            }
        }
        silero = nil
        let engine = try synthesizer(in: directory.standardizedFileURL)
        try Task.checkCancellation()
        var config = SherpaOnnxGenerationConfig()
        guard piperSpeaker >= 0, piperSpeaker < SherpaOnnxOfflineTtsNumSpeakers(engine.handle) else {
            throw InferenceError.invalidSpeechRequest
        }
        config.sid = piperSpeaker
        config.speed = speed
        config.silence_scale = 0.2
        let audio = text.withCString { text in
            SherpaOnnxOfflineTtsGenerateWithConfig(engine.handle, text, &config, { _, _, _, _ in
                Task.isCancelled ? 0 : 1
            }, nil)
        }
        defer { SherpaOnnxDestroyOfflineTtsGeneratedAudio(audio) }
        try Task.checkCancellation()
        guard let waveform = audio?.pointee, let samples = waveform.samples,
              waveform.n > 0, waveform.sample_rate > 0 else {
            throw InferenceError.synthesisFailed
        }

        return try wav(samples, count: waveform.n, sampleRate: waveform.sample_rate)
    }

    private func wav(_ samples: UnsafePointer<Float>, count: Int32, sampleRate: Int32) throws -> Data {
        try Task.checkCancellation()
        var data = Data(count: Int(SherpaOnnxWaveFileSize(count)))
        data.withUnsafeMutableBytes { bytes in
            SherpaOnnxWriteWaveToBuffer(samples, count, sampleRate, bytes.bindMemory(to: CChar.self).baseAddress)
        }
        try Task.checkCancellation()
        return data
    }

    func unload() {
        synthesizer = nil
        silero = nil
    }

    private func synthesizer(in directory: URL) throws -> Synthesizer {
        let files = FileManager.default
        let tokens = directory.appendingPathComponent("tokens.txt").path
        let piperData = directory.appendingPathComponent("espeak-ng-data", isDirectory: true)
        guard let voice = PiperVoice(storageID: directory.lastPathComponent) else {
            throw InferenceError.modelFilesMissing
        }
        let model = directory.appendingPathComponent(voice.key + ".onnx").path
        guard files.isReadableFile(atPath: model), files.isReadableFile(atPath: tokens) else {
            throw InferenceError.modelFilesMissing
        }
        let data = try preparedPhonemeData(from: piperData, required: voice.requiredData)
        if let synthesizer, synthesizer.directory == directory { return synthesizer }
        synthesizer = nil

        var config = SherpaOnnxOfflineTtsConfig()
        config.model.num_threads = 2
        let parameters = voice.inference(in: directory)
        config.model.vits.noise_scale = parameters.noise
        config.model.vits.noise_scale_w = parameters.noiseW
        config.model.vits.length_scale = parameters.length
        config.max_num_sentences = 1
        config.silence_scale = 0.2

        let handle = model.withCString { model in
            tokens.withCString { tokens in
                data.path.withCString { data in
                    config.model.vits.model = model
                    config.model.vits.tokens = tokens
                    config.model.vits.data_dir = data
                    return SherpaOnnxCreateOfflineTts(&config)
                }
            }
        }
        guard let handle else { throw InferenceError.synthesisModelFailed }
        let engine = Synthesizer(directory: directory, handle: handle)
        synthesizer = engine
        return engine
    }

    private func preparedPhonemeData(from source: URL, required: [String]) throws -> URL {
        // Sherpa initializes eSpeak's data path once per process. Keep that path
        // outside the individual voice installations so either voice can be deleted.
        let files = FileManager.default
        let cache = files.temporaryDirectory.appendingPathComponent("Noikos-Piper-v1", isDirectory: true)
        let data = phonemeData ?? cache.appendingPathComponent("espeak-ng-data", isDirectory: true)
        if phonemeData != nil, required.allSatisfy({ files.isReadableFile(atPath: data.appendingPathComponent($0).path) }) {
            return data
        }
        guard required.allSatisfy({ files.isReadableFile(atPath: source.appendingPathComponent($0).path) }) else {
            throw InferenceError.modelFilesMissing
        }

        do {
            try files.createDirectory(at: cache, withIntermediateDirectories: true)
            if files.fileExists(atPath: data.path) { try files.removeItem(at: data) }
            try files.copyItem(at: source, to: data)
            phonemeData = data
            return data
        } catch {
            throw InferenceError.synthesisModelFailed
        }
    }

    private final class Synthesizer {
        let directory: URL
        let handle: OpaquePointer

        init(directory: URL, handle: OpaquePointer) {
            self.directory = directory
            self.handle = handle
        }

        deinit { SherpaOnnxDestroyOfflineTts(handle) }
    }

    private enum InferenceError: LocalizedError {
        case invalidSpeechRequest, modelFilesMissing
        case synthesisModelFailed, synthesisFailed

        var errorDescription: String? {
            switch self {
            case .invalidSpeechRequest: "Проверьте текст и скорость озвучки."
            case .modelFilesMissing: "Файлы модели отсутствуют. Скачайте модель заново."
            case .synthesisModelFailed: "Не удалось открыть модель озвучки."
            case .synthesisFailed: "Не удалось озвучить текст."
            }
        }
    }
}
