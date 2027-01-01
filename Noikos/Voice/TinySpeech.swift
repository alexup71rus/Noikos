import Foundation

#if NOIKOS_TINYASR
import zlib

actor TinySpeech {
    static let shared = TinySpeech()

    private var model: Model?
    private var turn: Turn?

    private init() {}

    func start(directory: URL, language: String, id: UUID) throws {
        try Task.checkCancellation()
        guard ["ru", "en", "auto"].contains(language) else { throw Failure.language }
        turn = nil
        let directory = directory.standardizedFileURL
        if model?.directory != directory {
            model = nil
            model = try Model(directory: directory)
        }
        try Task.checkCancellation()
        guard let model else { throw Failure.model }
        turn = try Turn(model: model, language: language, id: id)
    }

    func append(_ samples: [Float], id: UUID) throws -> String {
        try Task.checkCancellation()
        guard let turn, turn.id == id else { throw CancellationError() }
        let text = try turn.append(samples)
        try Task.checkCancellation()
        return text
    }

    func finish(id: UUID) throws -> String {
        try Task.checkCancellation()
        guard let turn, turn.id == id else { throw CancellationError() }
        defer { self.turn = nil }
        let text = try turn.finish()
        try Task.checkCancellation()
        return text
    }

    func cancel(id: UUID) {
        // The audio session can be stopped before the worker gets to cancel.
        // Never unload the next turn if this cancellation arrives late.
        guard turn?.id == id else { return }
        turn = nil
        model = nil
    }

    func unload() {
        guard turn == nil else { return }
        model = nil
    }

    private final class Model {
        let directory: URL
        let handle: OpaquePointer
        private var identifier: LanguageIdentifier?

        init(directory: URL) throws {
            guard tinyasr_version() == 10 else { throw Failure.version }
            let files = FileManager.default
            let staging = files.temporaryDirectory.appendingPathComponent("TinyASR-\(UUID().uuidString)")
            try files.createDirectory(at: staging, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: staging) }
            let weights = staging.appendingPathComponent("en-ru-uk.tzf")
            let vad = staging.appendingPathComponent("silero_vad.onnx")
            try Self.inflate(directory.appendingPathComponent("en-ru-uk.tzf.gz"), to: weights)
            try Self.inflate(directory.appendingPathComponent("silero_vad.onnx.gz"), to: vad)
            try Task.checkCancellation()
            // The file API reads weights tensor by tensor and avoids retaining a raw model buffer in RAM.
            guard let handle = tinyasr_load_file(weights.path, vad.path, nil, 0) else { throw Failure.model }
            tinyasr_set_threads(handle, 2)
            self.directory = directory
            self.handle = handle
        }

        deinit { tinyasr_free(handle) }

        func languageIdentifier() throws -> LanguageIdentifier {
            if let identifier { return identifier }
            let files = FileManager.default
            let staging = files.temporaryDirectory.appendingPathComponent("TinyLID-\(UUID().uuidString)")
            try files.createDirectory(at: staging, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: staging) }
            let weights = staging.appendingPathComponent("tinylid.bin")
            let vad = staging.appendingPathComponent("silero_vad.onnx")
            do {
                try Self.inflate(directory.appendingPathComponent("tinylid.bin.gz"), to: weights)
                try Self.inflate(directory.appendingPathComponent("silero_vad.onnx.gz"), to: vad)
                let identifier = try LanguageIdentifier(weights: Data(contentsOf: weights), vad: Data(contentsOf: vad))
                self.identifier = identifier
                return identifier
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw Failure.languageModel
            }
        }

        private static func inflate(_ source: URL, to destination: URL) throws {
            guard let gzip = gzopen(source.path, "rb") else { throw Failure.model }
            defer { gzclose(gzip) }
            guard FileManager.default.createFile(atPath: destination.path, contents: nil) else { throw Failure.model }
            let output = try FileHandle(forWritingTo: destination)
            defer { try? output.close() }
            var buffer = Data(count: 256 * 1024)
            var total = 0
            while true {
                try Task.checkCancellation()
                let count = buffer.withUnsafeMutableBytes { bytes in
                    gzread(gzip, bytes.baseAddress, UInt32(bytes.count))
                }
                if count == 0, gzeof(gzip) != 0, total > 0 { return }
                guard count > 0 else { throw Failure.model }
                total += Int(count)
                try output.write(contentsOf: buffer.prefix(Int(count)))
            }
        }
    }

    private final class Turn {
        private static let minimumSpeech = 32_000
        private static let probeInterval = 8_000
        private static let maximumLanguageBuffer = 112_000
        private static let silenceOverlap = 16_000

        let id: UUID
        private let model: Model
        private let identifier: LanguageIdentifier?
        private var session: Session?
        private var buffered = [Float]()
        private var nextProbe = minimumSpeech

        init(model: Model, language: String, id: UUID) throws {
            self.model = model
            self.id = id
            if language == "auto" {
                identifier = try model.languageIdentifier()
            } else {
                identifier = nil
                session = try Session(model: model, language: language)
            }
        }

        func append(_ samples: [Float]) throws -> String {
            if let session {
                try session.append(samples)
                return session.text
            }
            buffered.append(contentsOf: samples)
            guard buffered.count >= nextProbe, let identifier else { return "" }
            nextProbe = buffered.count + Self.probeInterval
            let speech = try identifier.speechCount(in: buffered)
            if speech >= Self.minimumSpeech || (speech > 0 && buffered.count >= Self.maximumLanguageBuffer) {
                try startDetectedSession()
            }
            if session == nil, buffered.count >= Self.maximumLanguageBuffer {
                // Keep the latest boundary if the language probe found no usable speech.
                buffered.removeFirst(buffered.count - Self.silenceOverlap)
                nextProbe = buffered.count + Self.probeInterval
            }
            return session?.text ?? ""
        }

        func finish() throws -> String {
            if session == nil { try startDetectedSession() }
            guard let session else { return "" }
            try session.finish()
            return session.text
        }

        private func startDetectedSession() throws {
            try Task.checkCancellation()
            guard let language = try identifier?.detect(in: buffered) else { return }
            try Task.checkCancellation()
            let session = try Session(model: model, language: language)
            // Replay the original audio, including word boundaries removed by the classifier's VAD.
            try session.append(buffered)
            self.session = session
            buffered.removeAll()
        }
    }

    private final class LanguageIdentifier {
        private let handle: OpaquePointer

        init(weights: Data, vad: Data) throws {
            guard let handle = weights.withUnsafeBytes({ bytes in
                tinylid_load(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
            }) else { throw Failure.languageModel }
            guard vad.withUnsafeBytes({ bytes in
                tinylid_set_vad(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
            }) == 0 else {
                tinylid_free(handle)
                throw Failure.languageModel
            }
            tinylid_set_threads(handle, 2)
            self.handle = handle
        }

        deinit { tinylid_free(handle) }

        func speechCount(in samples: [Float]) throws -> Int {
            var speech = [Float](repeating: 0, count: samples.count)
            let count = samples.withUnsafeBufferPointer { audio in
                speech.withUnsafeMutableBufferPointer { output in
                    tinylid_speech(handle, audio.baseAddress, audio.count, output.baseAddress)
                }
            }
            guard count >= 0 else { throw Failure.languageDetection }
            return Int(count)
        }

        func detect(in samples: [Float]) throws -> String? {
            guard !samples.isEmpty else { return nil }
            var code = [CChar](repeating: 0, count: 32)
            let result = samples.withUnsafeBufferPointer { audio in
                code.withUnsafeMutableBufferPointer { output in
                    tinylid_detect(handle, audio.baseAddress, audio.count, "ru,en", output.baseAddress, output.count, nil)
                }
            }
            if result == 0 { return nil }
            let language = code.withUnsafeBufferPointer { output in
                output.baseAddress.flatMap(String.init(validatingCString:))
            }
            guard result == 1, let language,
                  language == "ru" || language == "en" else { throw Failure.languageDetection }
            return language
        }
    }

    private final class Session {
        private let handle: OpaquePointer
        private let model: Model
        private var committed: [Event.Word] = []
        private var draft: [Event.Word] = []

        init(model: Model, language: String) throws {
            guard let handle = tinyasr_session_new(model.handle, language, nil, 1, 0, nil, 0) else {
                throw Failure.session
            }
            self.handle = handle
            self.model = model
        }

        deinit { tinyasr_session_free(handle) }

        func append(_ samples: [Float]) throws {
            guard !samples.isEmpty else { return }
            try samples.withUnsafeBufferPointer { pcm in
                try apply(tinyasr_session_push(handle, pcm.baseAddress, pcm.count))
            }
        }

        func finish() throws { try apply(tinyasr_session_finish(handle)) }

        var text: String {
            var text = ""
            for word in committed + draft where !word.text.isEmpty {
                if !text.isEmpty, word.join != true,
                   text.last?.isWhitespace != true, word.text.first?.isWhitespace != true {
                    text += " "
                }
                text += word.text
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private func apply(_ json: UnsafePointer<CChar>?) throws {
            guard let json else { throw Failure.session }
            let events = try JSONDecoder().decode([Event].self, from: Data(bytes: json, count: strlen(json)))
            for event in events {
                switch event.type {
                case "commit":
                    committed.append(contentsOf: event.words ?? [])
                    draft.removeAll()
                case "replace":
                    committed = event.words ?? []
                    draft.removeAll()
                case "partial":
                    draft = (event.open ?? []) + (event.tail ?? [])
                default:
                    break
                }
            }
        }
    }

    private struct Event: Decodable {
        struct Word: Decodable {
            let text: String
            let join: Bool?
        }

        let type: String
        let words: [Word]?
        let open: [Word]?
        let tail: [Word]?
    }

    private enum Failure: LocalizedError {
        case language, languageModel, languageDetection, model, session, version

        var errorDescription: String? {
            switch self {
            case .language: "Выберите русский, английский или автоматическое определение языка."
            case .languageModel: "Не удалось загрузить модель автоматического определения языка."
            case .languageDetection: "Не удалось определить язык речи."
            case .model: "Не удалось загрузить модель TinyASR."
            case .session: "Не удалось распознать речь в TinyASR."
            case .version: "Версия TinyASR несовместима с приложением."
            }
        }
    }
}
#else
actor TinySpeech {
    static let shared = TinySpeech()

    func start(directory: URL, language: String, id: UUID) throws { throw Unavailable() }
    func append(_ samples: [Float], id: UUID) throws -> String { throw Unavailable() }
    func finish(id: UUID) throws -> String { throw Unavailable() }
    func cancel(id: UUID) {}
    func unload() {}

    private struct Unavailable: LocalizedError {
        var errorDescription: String? { "TinyASR недоступен в этой сборке." }
    }
}
#endif
