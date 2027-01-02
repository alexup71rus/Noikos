import AVFoundation
import CryptoKit
import Foundation

@MainActor
final class ReminderSound {
    private static let prefix = "noikos-reminder-speech-v1-"
    private static let stagingPrefix = ".noikos-reminder-speech-stage-"
    private static let publishedPattern = #"^noikos-reminder-speech-v[0-9]+-[0-9a-f-]{36}-[0-9a-f]{64}\.(wav|caf)$"#
    private static let stagingPattern = #"^\.noikos-reminder-speech-stage-[0-9a-f-]{36}\.(wav|caf)$"#

    private enum Voice {
        case local(URL, speaker: SileroSpeaker?, piperSpeaker: Int32)
        case system(AVSpeechSynthesisVoice)
    }

    private struct Clip {
        let id: UUID
        let text: String
        let voice: Voice
        let speed: Float
        let format: String
        let name: String
    }

    private let directory: URL
    private let defaults: UserDefaults
    private var desired: [UUID: Clip] = [:]
    private var wantedNames: Set<String>?
    private var pending: [Clip] = []
    private var failed: Set<String> = []
    private var rendering: (name: String, task: Task<Void, Never>)?
    private var onReady: (@MainActor () -> Void)?

    init(directory: URL = URL.libraryDirectory.appending(path: "Sounds", directoryHint: .isDirectory),
         defaults: UserDefaults = .standard) {
        self.directory = directory
        self.defaults = defaults
    }

    func existing(id: UUID, text: String) -> String? {
        guard let clip = clip(id: id, text: text), hasFile(for: clip) else { return nil }
        return clip.name
    }

    func prepare(_ lines: [UUID: String], ready: @escaping @MainActor () -> Void) {
        let clips = lines.compactMap { clip(id: $0.key, text: $0.value) }.sorted { $0.name < $1.name }
        desired = Dictionary(uniqueKeysWithValues: clips.map { ($0.id, $0) })
        onReady = clips.isEmpty ? nil : ready
        let names = Set(clips.map(\.name))
        if names != wantedNames {
            removeUnused(keeping: names, includingStaging: wantedNames == nil)
            wantedNames = names
            failed.formIntersection(names)
        }
        if let rendering, !names.contains(rendering.name) { rendering.task.cancel() }
        pending = clips.filter { $0.name != rendering?.name && !failed.contains($0.name) && !hasFile(for: $0) }
        startNext()
    }

    private func clip(id: UUID, text: String) -> Clip? {
        guard !text.utf8.contains(0), text.prefix(241).count <= 240 else { return nil }
        let text = SpeechText.phrases(text).joined(separator: " ")
        guard !text.isEmpty else { return nil }
        let options = VoiceOptions(defaults, text: text)
        let voice: Voice
        let format: String
        var identity = [text, options.language, String(options.speed.bitPattern)]
        if let model = options.output {
            guard let directory = VoiceModels.shared.directory(model) else { return nil }
            let metadata = try? directory.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            identity += ["local", model.rawValue, options.speaker?.id ?? String(options.piperSpeaker),
                         String(metadata?.creationDate?.timeIntervalSinceReferenceDate.bitPattern ?? 0),
                         String(metadata?.contentModificationDate?.timeIntervalSinceReferenceDate.bitPattern ?? 0)]
            voice = .local(directory, speaker: options.speaker, piperSpeaker: options.piperSpeaker)
            format = "wav"
        } else {
            guard let selected = SystemVoiceList.resolve(language: options.language, selection: options.systemVoice) else { return nil }
            identity += ["system", selected.identifier, String(selected.quality.rawValue)]
            voice = .system(selected)
            format = "caf"
        }
        let digest = SHA256.hash(data: Data(identity.joined(separator: "\0").utf8))
            .map { String(format: "%02x", $0) }.joined()
        let name = Self.prefix + id.uuidString.lowercased() + "-" + digest + "." + format
        return Clip(id: id, text: text, voice: voice, speed: options.speed, format: format, name: name)
    }

    private func startNext() {
        guard rendering == nil, !pending.isEmpty else { return }
        let clip = pending.removeFirst()
        let task = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            let succeeded: Bool
            do {
                try await render(clip)
                succeeded = true
            } catch {
                succeeded = false
            }
            rendering = nil
            if desired[clip.id]?.name == clip.name {
                if Task.isCancelled {
                    // A setting can change back while cancellation is still unwinding.
                    pending.insert(clip, at: 0)
                } else if succeeded {
                    onReady?()
                } else {
                    failed.insert(clip.name)
                }
            }
            startNext()
        }
        rendering = (clip.name, task)
    }

    private func render(_ clip: Clip) async throws {
        try Task.checkCancellation()
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let stageName = Self.stagingPrefix + UUID().uuidString.lowercased() + "." + clip.format
        var stage = directory.appendingPathComponent(stageName)
        defer { try? files.removeItem(at: stage) }
        switch clip.voice {
        case .local(let directory, let speaker, let piperSpeaker):
            let data = try await VoiceInference.shared.synthesize(
                clip.text, directory: directory, speed: clip.speed, speaker: speaker, piperSpeaker: piperSpeaker
            )
            try Task.checkCancellation()
            try data.write(to: stage)
        case .system(let voice):
            try await Self.writeSpeech(clip.text, voice: voice, speed: clip.speed, to: stage)
        }

        try Task.checkCancellation()
        // The effective voice can change while AVFoundation or the model is rendering.
        guard desired[clip.id]?.name == clip.name,
              self.clip(id: clip.id, text: clip.text)?.name == clip.name else { throw CancellationError() }
        guard Self.validAudio(at: stage) else { throw RenderError.invalidAudio }
        #if os(iOS)
        try files.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                ofItemAtPath: stage.path)
        #endif
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try stage.setResourceValues(attributes)

        let target = directory.appendingPathComponent(clip.name)
        if Self.isRegularFile(target) { try files.removeItem(at: target) }
        try files.moveItem(at: stage, to: target)
    }

    private func hasFile(for clip: Clip) -> Bool {
        let url = directory.appendingPathComponent(clip.name)
        return Self.isRegularFile(url) && Self.validAudio(at: url)
    }

    private func removeUnused(keeping names: Set<String>, includingStaging: Bool) {
        let files = FileManager.default
        guard let entries = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        else { return }
        for entry in entries {
            let name = entry.lastPathComponent
            guard !names.contains(name), Self.isRegularFile(entry) else { continue }
            let published = name.range(of: Self.publishedPattern, options: .regularExpression) != nil
            let staging = includingStaging && name.range(of: Self.stagingPattern, options: .regularExpression) != nil
            if published || staging { try? files.removeItem(at: entry) }
        }
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        guard let attributes = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else { return false }
        return attributes.isRegularFile == true && attributes.isSymbolicLink == false
    }

    private static func validAudio(at url: URL) -> Bool {
        guard let audio = try? AVAudioFile(forReading: url), audio.length > 0 else { return false }
        let format = audio.fileFormat
        return format.streamDescription.pointee.mFormatID == kAudioFormatLinearPCM
            && (1...2).contains(format.channelCount) && format.sampleRate.isFinite && format.sampleRate > 0
            && Double(audio.length) / format.sampleRate < 30
    }

    private static func writeSpeech(_ text: String, voice: AVSpeechSynthesisVoice, speed: Float, to url: URL) async throws {
        let writer = SystemWriter(url: url)
        let synth = AVSpeechSynthesizer()
        #if os(iOS)
        synth.usesApplicationAudioSession = false
        #endif
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * speed

        let timeout = Task {
            try await Task.sleep(for: .seconds(30))
            writer.fail(RenderError.timedOut)
        }
        defer {
            timeout.cancel()
            synth.stopSpeaking(at: .immediate)
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard writer.start(continuation) else { return }
                synth.write(utterance, toBufferCallback: writer.receive)
            }
        } onCancel: {
            writer.fail(CancellationError())
        }
    }

    private enum RenderError: Error {
        case invalidAudio
        case timedOut
    }

    // Consume each borrowed buffer on the framework's callback thread. The lock
    // also serializes cancellation and timeout with writes and file finalization.
    private final class SystemWriter: @unchecked Sendable {
        private let lock = NSLock()
        private let url: URL
        private var file: AVAudioFile?
        private var continuation: CheckedContinuation<Void, Error>?
        private var result: Result<Void, Error>?

        init(url: URL) { self.url = url }

        func start(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
            lock.withLock {
                if let result {
                    continuation.resume(with: result)
                    return false
                }
                self.continuation = continuation
                return true
            }
        }

        func receive(_ buffer: AVAudioBuffer) {
            lock.withLock {
                guard result == nil else { return }
                guard let pcm = buffer as? AVAudioPCMBuffer else {
                    finish(.failure(RenderError.invalidAudio))
                    return
                }
                // The system can terminate the stream with a single silent frame.
                if pcm.frameLength <= 1 {
                    finish(.success(()))
                    return
                }
                do {
                    if file == nil {
                        let format = pcm.format
                        let settings: [String: Any] = [
                            AVFormatIDKey: kAudioFormatLinearPCM,
                            AVSampleRateKey: format.sampleRate,
                            AVNumberOfChannelsKey: format.channelCount,
                            AVLinearPCMBitDepthKey: 16,
                            AVLinearPCMIsFloatKey: false,
                            AVLinearPCMIsBigEndianKey: false,
                            AVLinearPCMIsNonInterleaved: false
                        ]
                        file = try AVAudioFile(forWriting: url, settings: settings,
                                              commonFormat: format.commonFormat, interleaved: format.isInterleaved)
                    }
                    guard let file,
                          Double(file.framePosition + AVAudioFramePosition(pcm.frameLength)) / file.processingFormat.sampleRate < 30
                    else { throw RenderError.invalidAudio }
                    try file.write(from: pcm)
                } catch {
                    finish(.failure(error))
                }
            }
        }

        func fail(_ error: Error) {
            lock.withLock { finish(.failure(error)) }
        }

        private func finish(_ result: Result<Void, Error>) {
            guard self.result == nil else { return }
            self.result = result
            file = nil
            continuation?.resume(with: result)
            continuation = nil
        }
    }
}
