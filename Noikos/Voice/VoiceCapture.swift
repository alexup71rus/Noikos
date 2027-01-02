import AVFoundation
import Foundation
import Speech
import UIKit

/// Captures one turn in an audio session already configured by the caller.
@MainActor
final class VoiceCapture {
    struct TinyFailure: LocalizedError {
        let underlying: Error
        var errorDescription: String? { underlying.localizedDescription }
    }

    var onListening: (() -> Void)?
    var onProcessing: (() -> Void)?
    private var turn: Turn?

    func listen(language: String, directory: URL?, partial: @escaping (String) -> Void,
                level: @escaping (Float) -> Void) async throws -> String {
        try Task.checkCancellation()
        stop()
        guard language != "auto" || directory != nil else { throw Failure.languageDetectionUnavailable }
        let id = UUID()
        let text = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let turn = Turn(id: id, directory: directory, language: language, partial: partial,
                                level: level, continuation: continuation)
                self.turn = turn
                if let directory {
                    startTiny(turn, directory: directory)
                } else {
                    do { try startRecording(turn) }
                    catch { complete(turn, with: .failure(error)) }
                }
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                guard let self, self.turn?.id == id else { return }
                self.stop()
            }
        }
        try Task.checkCancellation()
        return text
    }

    func stop() {
        guard let turn else { return }
        complete(turn, with: .failure(CancellationError()))
    }

    func pauseOnSilence() {
        turn?.pauseOnSilence = true
    }

    func finish() {
        guard let turn, turn.recording else { return }
        guard turn.activity.hasSpeech else {
            complete(turn, with: .success(""))
            return
        }

        stopRecording(turn)
        guard self.turn === turn else { return }
        onProcessing?()
        guard self.turn === turn else { return }
        if let tinyAudio = turn.tinyAudio {
            do { try tinyAudio.finish() }
            catch { complete(turn, with: .failure(error)) }
        } else {
            turn.speechAudio?.endAudio()
            turn.deadline = Task { [weak self, weak turn] in
                do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
                guard let self, let turn else { return }
                self.complete(turn, with: .success(turn.latestText))
            }
        }
    }

    private func startTiny(_ turn: Turn, directory: URL) {
        guard let tinyAudio = turn.tinyAudio else { return }
        let id = turn.id
        let language = turn.modelLanguage
        let stream = tinyAudio.stream
        turn.tinyWorker = Task { [weak self, weak turn] in
            do {
                try Task.checkCancellation()
                try await Self.tinyResult {
                    try await TinySpeech.shared.start(directory: directory, language: language, id: id)
                }
                try Task.checkCancellation()
                guard let turn, self?.turn === turn else { throw CancellationError() }
                try self?.startRecording(turn)
                for await samples in stream {
                    try Task.checkCancellation()
                    let text = try await Self.tinyResult { try await TinySpeech.shared.append(samples, id: id) }
                    try Task.checkCancellation()
                    guard self?.turn === turn else { throw CancellationError() }
                    turn.updateTranscript(Self.cleanTranscript(text))
                    self?.reportPartial(for: turn)
                }
                try Task.checkCancellation()
                let text = try await Self.tinyResult { try await TinySpeech.shared.finish(id: id) }
                try Task.checkCancellation()
                self?.complete(turn, with: .success(text))
            } catch {
                if let turn { self?.complete(turn, with: .failure(error)) }
            }
            await TinySpeech.shared.cancel(id: id)
        }
    }

    private static func tinyResult<T>(_ operation: () async throws -> T) async throws -> T {
        do { return try await operation() }
        catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            throw TinyFailure(underlying: error)
        }
    }

    private func startRecording(_ turn: Turn) throws {
        // A system overlay may have appeared while TinyASR was loading.
        guard UIApplication.shared.applicationState == .active else { throw CancellationError() }
        if turn.tinyAudio == nil {
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: turn.language)),
                  recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
                throw Failure.onDeviceUnavailable
            }
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true
            request.shouldReportPartialResults = true
            request.addsPunctuation = true
            turn.recognizer = recognizer
            turn.speechAudio = SpeechAudio(request)
            turn.recognition = Self.recognize(recognizer, request: request, events: turn.events.continuation)
        }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate.isFinite, format.sampleRate > 0, format.channelCount > 0,
              format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else {
            throw Failure.microphoneUnavailable
        }
        let resampler = try turn.tinyAudio.map { _ in try Resampler(input: format) }
        turn.engine = engine
        Self.installTap(input, format: format, speechAudio: turn.speechAudio, resampler: resampler,
                        events: turn.events.continuation)
        engine.prepare()
        try Task.checkCancellation()
        do { try engine.start() }
        catch { throw Failure.microphone(error.localizedDescription) }

        let events = turn.events.stream
        turn.consumer = Task { [weak self, weak turn] in
            do {
                for try await event in events {
                    guard let self, let turn, self.turn === turn else { return }
                    self.receive(event, from: turn)
                }
            } catch {
                if let turn { self?.complete(turn, with: .failure(error)) }
            }
        }
        turn.deadline = Task { [weak self, weak turn] in
            do {
                try await Task.sleep(for: .seconds(8))
                // Bound the wait for speech, not the length of a spoken turn.
                guard let turn, self?.turn === turn, !turn.activity.hasSpeech else { return }
                self?.finish()
            } catch {}
        }
        onListening?()
    }

    private func receive(_ event: Event, from turn: Turn) {
        switch event {
        case .audio(let chunk):
            guard turn.recording else { return }
            do { try turn.tinyAudio?.append(chunk.samples) }
            catch {
                complete(turn, with: .failure(error))
                return
            }
            let paused = turn.activity.append(rms: chunk.rms, duration: chunk.duration)
            updateLevel(for: turn, rms: chunk.rms, duration: chunk.duration)
            guard self.turn === turn, turn.recording else { return }
            reportPartial(for: turn)
            let canYield = turn.pauseOnSilence && turn.activity.canPauseForAnnouncement
            if self.turn === turn, canYield || paused || (!turn.latestText.isEmpty && turn.activity.backgroundPaused) {
                finish()
            }
        case .transcription(let text, let final, let error):
            if let text { turn.updateTranscript(Self.cleanTranscript(text)) }
            reportPartial(for: turn)
            if final {
                complete(turn, with: .success(turn.activity.hasSpeech ? turn.latestText : ""))
            } else if let error {
                let speechError = error as NSError
                if speechError.domain == "kAFAssistantErrorDomain", speechError.code == 1110 {
                    complete(turn, with: .success(turn.activity.hasSpeech ? turn.latestText : ""))
                } else if !turn.recording && !turn.latestText.isEmpty {
                    complete(turn, with: .success(turn.latestText))
                } else {
                    complete(turn, with: .failure(Failure.recognition(error.localizedDescription)))
                }
            }
        }
    }

    private func reportPartial(for turn: Turn) {
        guard turn.activity.hasSpeech, turn.reportedText != turn.latestText else { return }
        turn.reportedText = turn.latestText
        turn.partial(turn.latestText)
    }

    private func updateLevel(for turn: Turn, rms: Float, duration: Double) {
        let target = min(1, max(0, rms - 0.003) * 10)
        let timeConstant = target > turn.filteredLevel ? 0.075 : 0.18
        let blend = Float(1 - exp(-duration / timeConstant))
        turn.filteredLevel += (target - turn.filteredLevel) * blend
        let now = ContinuousClock.now
        guard turn.lastLevelUpdate.map({ $0.duration(to: now) >= .milliseconds(67) }) ?? true else { return }
        turn.lastLevelUpdate = now
        turn.level(turn.filteredLevel)
    }

    private func stopRecording(_ turn: Turn) {
        guard turn.recording else { return }
        turn.recording = false
        turn.deadline?.cancel()
        turn.deadline = nil
        if let engine = turn.engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
            turn.engine = nil
        }
        if turn.filteredLevel > 0 { turn.level(0) }
    }

    private func complete(_ turn: Turn, with result: Result<String, Error>) {
        guard self.turn === turn else { return }
        self.turn = nil
        stopRecording(turn)
        turn.deadline?.cancel()
        turn.consumer?.cancel()
        turn.events.continuation.finish()
        turn.tinyWorker?.cancel()
        turn.tinyAudio?.cancel()
        turn.speechAudio?.endAudio()
        turn.recognition?.cancel()
        turn.continuation.resume(with: result.map(Self.cleanTranscript))
    }

    static func cleanTranscript(_ text: String) -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains) ? text : ""
    }

    // Keep framework callbacks off MainActor and pass only owned value data through the stream.
    private nonisolated static func recognize(_ recognizer: SFSpeechRecognizer,
                                              request: SFSpeechAudioBufferRecognitionRequest,
                                              events: AsyncThrowingStream<Event, Error>.Continuation) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, error in
            publish(.transcription(result?.bestTranscription.formattedString, result?.isFinal == true, error), to: events)
        }
    }

    private nonisolated static func installTap(_ input: AVAudioInputNode, format: AVAudioFormat,
                                               speechAudio: SpeechAudio?, resampler: Resampler?,
                                               events: AsyncThrowingStream<Event, Error>.Continuation) {
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return }
            let frames = Int(buffer.frameLength)
            let channelCount = Int(buffer.format.channelCount)
            var energy = 0.0
            for channel in 0..<channelCount {
                let samples = UnsafeBufferPointer(start: channels[channel], count: frames)
                energy += samples.reduce(0.0) { $0 + Double($1 * $1) }
            }
            let rms = Float(sqrt(energy / (Double(frames) * Double(channelCount))))
            let duration = Double(frames) / buffer.format.sampleRate

            do {
                let samples = try resampler?.convert(buffer) ?? []
                publish(.audio(Chunk(rms: rms.isFinite ? rms : 0, duration: duration, samples: samples)), to: events)
                speechAudio?.append(buffer)
            } catch {
                events.finish(throwing: error)
            }
        }
    }

    private nonisolated static func publish(_ event: Event, to events: AsyncThrowingStream<Event, Error>.Continuation) {
        if case .dropped = events.yield(event) { events.finish(throwing: Failure.audioBacklog) }
    }

    private struct Chunk: Sendable {
        let rms: Float
        let duration: Double
        let samples: [Float]
    }

    private enum Event: Sendable {
        case audio(Chunk)
        case transcription(String?, Bool, Error?)
    }

    @MainActor
    private final class Turn {
        let id: UUID
        let language: String
        let partial: (String) -> Void
        let level: (Float) -> Void
        let continuation: CheckedContinuation<String, Error>
        let events = AsyncThrowingStream<Event, Error>.makeStream(bufferingPolicy: .bufferingOldest(64))
        let tinyAudio: TinyAudioQueue?
        var engine: AVAudioEngine?
        var recognizer: SFSpeechRecognizer?
        var speechAudio: SpeechAudio?
        var recognition: SFSpeechRecognitionTask?
        var consumer: Task<Void, Never>?
        var tinyWorker: Task<Void, Never>?
        var deadline: Task<Void, Never>?
        var recording = true
        var pauseOnSilence = false
        var activity = VoiceActivity()
        var latestText = ""
        var reportedText = ""
        var filteredLevel: Float = 0
        var lastLevelUpdate: ContinuousClock.Instant?

        func updateTranscript(_ text: String) {
            if text != latestText, !text.isEmpty { activity.resetBackgroundPause() }
            latestText = text
        }

        var modelLanguage: String {
            language == "auto" ? language : Locale(identifier: language).language.languageCode?.identifier ?? language
        }

        init(id: UUID, directory: URL?, language: String, partial: @escaping (String) -> Void,
             level: @escaping (Float) -> Void, continuation: CheckedContinuation<String, Error>) {
            self.id = id
            self.language = language
            self.partial = partial
            self.level = level
            self.continuation = continuation
            tinyAudio = directory == nil ? nil : TinyAudioQueue()
        }
    }

    @MainActor
    final class TinyAudioQueue {
        private let events = AsyncStream<[Float]>.makeStream(bufferingPolicy: .bufferingOldest(20))
        private var pending = [Float]()
        var stream: AsyncStream<[Float]> { events.stream }

        func append(_ samples: [Float]) throws {
            pending.append(contentsOf: samples)
            if pending.count >= 1_600 { try flush() }
        }

        func finish() throws {
            try flush()
            events.continuation.finish()
        }

        func cancel() {
            pending.removeAll()
            events.continuation.finish()
        }

        private func flush() throws {
            guard !pending.isEmpty else { return }
            let batch = pending
            pending.removeAll()
            if case .dropped = events.continuation.yield(batch) { throw Failure.audioBacklog }
        }
    }

    /// Serializes the tap's last append with ending the request on MainActor.
    private final class SpeechAudio {
        private let lock = NSLock()
        private var request: SFSpeechAudioBufferRecognitionRequest?

        init(_ request: SFSpeechAudioBufferRecognitionRequest) {
            self.request = request
        }

        func append(_ buffer: AVAudioPCMBuffer) {
            lock.withLock { request?.append(buffer) }
        }

        func endAudio() {
            lock.withLock {
                request?.endAudio()
                request = nil
            }
        }
    }

    /// The converter and its reusable output buffer are confined to the engine's serial input tap.
    private final class Resampler {
        private let converter: AVAudioConverter
        private let format: AVAudioFormat
        private var output: AVAudioPCMBuffer?

        init(input: AVAudioFormat) throws {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: VoiceActivity.sampleRate, channels: 1),
                  let converter = AVAudioConverter(from: input, to: format) else {
                throw Failure.audioConversion
            }
            self.format = format
            self.converter = converter
        }

        func convert(_ input: AVAudioPCMBuffer) throws -> [Float] {
            let ratio = format.sampleRate / input.format.sampleRate
            let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * ratio) + 32)
            if output?.frameCapacity ?? 0 < capacity {
                output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity)
            }
            guard let output else { throw Failure.audioConversion }
            output.frameLength = 0
            var supplied = false
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, inputStatus in
                if supplied {
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                supplied = true
                inputStatus.pointee = .haveData
                return input
            }
            if let error { throw error }
            guard status != .error, let samples = output.floatChannelData?[0] else { throw Failure.audioConversion }
            return Array(UnsafeBufferPointer(start: samples, count: Int(output.frameLength)))
        }
    }

    private enum Failure: LocalizedError {
        case onDeviceUnavailable
        case languageDetectionUnavailable
        case microphoneUnavailable
        case microphone(String)
        case audioConversion
        case audioBacklog
        case recognition(String)

        var errorDescription: String? {
            switch self {
            case .onDeviceUnavailable:
                return "На iPhone недоступно локальное распознавание для этого языка. Проверьте язык и диктовку в настройках iPhone."
            case .languageDetectionUnavailable:
                return "Автоматическое определение языка недоступно. Выберите русский или английский."
            case .microphoneUnavailable:
                return "Микрофон недоступен. Проверьте подключение и разрешение на запись."
            case .microphone(let message):
                return "Не удалось включить микрофон. \(message)"
            case .audioConversion:
                return "Не удалось подготовить запись для распознавания."
            case .audioBacklog:
                return "Не удалось обработать запись вовремя. Повторите фразу."
            case .recognition(let message):
                return "Системное распознавание прервалось. \(message)"
            }
        }
    }

    struct VoiceActivity {
        static let sampleRate = 16_000.0
        private(set) var hasSpeech = false
        private var noiseFloor: Float = 0.003
        private var voicedDuration = 0.0
        private var speechDuration = 0.0
        private var quietDuration = 0.0
        private var lowLevelRun: (rms: Float, duration: Double)?

        var canPauseForAnnouncement: Bool { !hasSpeech && quietDuration >= 0.5 }

        var backgroundPaused: Bool { hasSpeech && (lowLevelRun?.duration ?? 0) >= 1.55 }

        mutating func resetBackgroundPause() { lowLevelRun = nil }

        mutating func append(rms: Float, duration: Double) -> Bool {
            if rms > max(0.007, noiseFloor * 2.5) {
                voicedDuration += duration
                speechDuration += duration
                quietDuration = 0
                if voicedDuration >= 0.16 { hasSpeech = true }
                // A steady low background can sit above the quiet gate. Track
                // it separately so it does not raise the threshold for speech.
                if rms > 0.012 { lowLevelRun = nil }
                else if let run = lowLevelRun, abs(rms - run.rms) <= 0.0008 {
                    lowLevelRun?.duration += duration
                } else {
                    lowLevelRun = (rms, duration)
                }
            } else {
                lowLevelRun = nil
                voicedDuration = max(0, voicedDuration - duration)
                quietDuration += duration
                noiseFloor += (rms - noiseFloor) * Float(min(1, duration / 0.5))
            }
            let pause = speechDuration >= 2.5 ? 1.55 : 0.85
            return hasSpeech && quietDuration >= pause
        }
    }
}
