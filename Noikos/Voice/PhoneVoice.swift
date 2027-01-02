import AVFoundation
import Combine
import Speech
import UIKit

@MainActor
protocol VoiceChat: AnyObject {
    func submitVoice(_ text: String, preview: @escaping (String) -> Void) -> UUID?
    func waitForReply(_ id: UUID) async -> ChatItem?
    func interruptVoice(_ id: UUID)
}

@MainActor
protocol VoiceIO: AnyObject {
    func prepare() async throws
    func listen(_ options: VoiceOptions, directory: URL?, meter: VoiceMeter,
                listening: @escaping () -> Void, processing: @escaping () -> Void) async throws -> String
    func finishListening()
    func pauseListeningOnSilence()
    func play(_ phrases: [String], options: VoiceOptions, live: Bool) async throws
    func stop()
}

@MainActor
final class PhoneAudio: VoiceIO {
    private let session = AVAudioSession.sharedInstance()
    private let capture = VoiceCapture()
    private let output = VoiceOutput()
    private var active = false

    // The permission dialog can still be closing when its completion arrives.
    private func waitForForeground() async throws {
        for _ in 0..<20 {
            try Task.checkCancellation()
            switch UIApplication.shared.applicationState {
            case .active: return
            case .inactive: try await Task.sleep(for: .milliseconds(50))
            default: throw CancellationError()
            }
        }
        throw CancellationError()
    }

    func prepare() async throws {
        guard await AVAudioApplication.requestRecordPermission() else {
            throw NoikosError("Разрешите Noikos доступ к микрофону в настройках iPhone.")
        }
        try await waitForForeground()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)
        active = true
    }

    func listen(_ options: VoiceOptions, directory: URL?, meter: VoiceMeter,
                listening: @escaping () -> Void, processing: @escaping () -> Void) async throws -> String {
        if directory == nil && options.recognitionLanguage != "auto" {
            var status = SFSpeechRecognizer.authorizationStatus()
            if status == .notDetermined {
                status = await withCheckedContinuation { continuation in
                    SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
                }
            }
            try Task.checkCancellation()
            guard status == .authorized else {
                throw NoikosError("Разрешите распознавание речи для Noikos в настройках iPhone.")
            }
        }
        try await waitForForeground()
        capture.onListening = listening
        capture.onProcessing = processing
        defer { capture.onListening = nil; capture.onProcessing = nil }
        return try await capture.listen(language: options.recognitionLanguage, directory: directory,
                                        partial: { meter.transcript = $0 }, level: { meter.level = $0 })
    }

    func finishListening() { capture.finish() }
    func pauseListeningOnSilence() { capture.pauseOnSilence() }

    func play(_ phrases: [String], options: VoiceOptions, live: Bool) async throws {
        if !live {
            try session.setCategory(.playback, mode: .spokenAudio)
            try session.setActive(true)
            active = true
        }
        try await output.speak(phrases, options: options)
    }

    func stop() {
        capture.stop()
        output.stop()
        if active {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            active = false
        }
        Task {
            await VoiceInference.shared.unload()
            await TinySpeech.shared.unload()
        }
    }
}

// Keep input levels out of the transcript's update cycle.
@MainActor
final class VoiceMeter: ObservableObject {
    @Published var level: Float = 0
    @Published var transcript = ""
    func reset() { level = 0; transcript = "" }
}

@MainActor
final class PhoneVoice: ObservableObject {
    enum Phase: Equatable { case idle, connecting, listening, recognizing, waiting, speaking }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var live = false
    @Published private(set) var messageID: UUID?
    @Published var error: String?
    let meter = VoiceMeter()
    private let audio: VoiceIO
    private let defaults: UserDefaults
    private let tinyDirectory: URL?
    private var fallback = false
    private var current: Task<Void, Never>?
    private var generation = 0
    private var leading: Task<Void, Error>?
    private var prefix = ""
    private weak var conversation: VoiceChat?
    private var liveReply: UUID?
    private var pendingReminder: (phrases: [String], expires: ContinuousClock.Instant)?
    private var notifications = Set<AnyCancellable>()

    nonisolated static var bundledRecognizer: URL? {
#if NOIKOS_TINYASR
        guard let directory = Bundle.main.url(forResource: "TinyASR", withExtension: nil),
              ["en-ru-uk.tzf.gz", "silero_vad.onnx.gz"].allSatisfy({
                  FileManager.default.isReadableFile(atPath: directory.appendingPathComponent($0).path)
              }) else { return nil }
        return directory
#else
        return nil
#endif
    }

    init(audio: VoiceIO? = nil, defaults: UserDefaults = .standard,
         tinyDirectory: URL? = PhoneVoice.bundledRecognizer) {
        self.tinyDirectory = tinyDirectory
        self.audio = audio ?? PhoneAudio()
        self.defaults = defaults
        let center = NotificationCenter.default
        let interruption = center.publisher(for: AVAudioSession.interruptionNotification)
            .filter { ($0.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) == AVAudioSession.InterruptionType.began.rawValue }
        let disconnected = center.publisher(for: AVAudioSession.routeChangeNotification)
            .filter { ($0.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt) == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue }
        interruption.merge(with: disconnected, center.publisher(for: AVAudioSession.mediaServicesWereResetNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.stop() }
            .store(in: &notifications)
    }

    func stop() {
        guard current != nil else { return }
        generation += 1
        current?.cancel()
        current = nil
        leading?.cancel()
        leading = nil
        prefix = ""
        pendingReminder = nil
        if let liveReply { conversation?.interruptVoice(liveReply) }
        liveReply = nil
        conversation = nil
        audio.stop()
        meter.reset()
        phase = .idle
        live = false
        messageID = nil
    }

    private func run(_ body: @escaping @MainActor (Int) async throws -> Void) {
        stop()
        error = nil
        generation += 1
        let token = generation
        current = Task {
            guard generation == token else { return }
            defer { if generation == token { stop() } }
            do { try await body(token) }
            catch is CancellationError {}
            catch { if generation == token { self.error = error.localizedDescription } }
        }
    }

    func preview(_ examples: [(String, VoiceOptions)]) {
        guard !live else { return }
        if phase == .speaking { stop(); return }
        run { [self] _ in
            for (text, options) in examples {
                try Task.checkCancellation()
                try await audio.play([text], options: options, live: false)
            }
        }
        phase = .speaking
    }

    func read(_ text: String, id: UUID? = nil) {
        guard !live else { return }
        if phase == .speaking && messageID == id { stop(); return }
        run { [self] _ in
            let phrases = SpeechText.phrases(text)
            guard !phrases.isEmpty else { throw NoikosError("В сообщении нет текста для озвучивания.") }
            try await audio.play(phrases, options: VoiceOptions(defaults, text: phrases.prefix(5).joined(separator: " ")), live: false)
        }
        messageID = id
        phase = .speaking
    }

    func announceReminder(_ text: String) {
        guard live else {
            if phase == .idle { read(text) }
            return
        }
        let phrases = SpeechText.phrases(text)
        guard !phrases.isEmpty else { return }
        // Keep only the latest announcement if the conversation takes a while to yield.
        pendingReminder = (phrases, ContinuousClock.now.advanced(by: .seconds(90)))
        if phase == .listening { audio.pauseListeningOnSilence() }
    }

    private func playReminderIfPending() async throws -> Bool {
        guard let reminder = pendingReminder else { return false }
        pendingReminder = nil
        guard reminder.expires > ContinuousClock.now else { return false }
        phase = .speaking
        let playback = VoiceOptions(defaults, text: reminder.phrases.prefix(5).joined(separator: " "))
        do { try await audio.play(reminder.phrases, options: playback, live: true) }
        catch {
            try Task.checkCancellation()
            self.error = error.localizedDescription
        }
        try await Task.sleep(for: .milliseconds(260))
        return true
    }

    // Only track a newly submitted turn. Loading history or changing chats must stay silent.
    func sent(_ id: UUID, in chat: VoiceChat) {
        stop()
        guard defaults.bool(forKey: VoiceOptions.automaticKey) else { return }
        run { [self] token in
            guard let reply = await chat.waitForReply(id), generation == token,
                  defaults.bool(forKey: VoiceOptions.automaticKey), Self.canRead(reply) else { return }
            let phrases = SpeechText.phrases(reply.text)
            guard !phrases.isEmpty else { return }
            messageID = id
            phase = .speaking
            try await audio.play(phrases, options: VoiceOptions(defaults, text: phrases.prefix(5).joined(separator: " ")), live: false)
        }
    }

    static func canRead(_ reply: ChatItem) -> Bool {
        guard !reply.user, reply.unavailable != true, !reply.failedToolResponse else { return false }
        if reply.interruption == .outputLimit { return !reply.text.isEmpty }
        return reply.problem == nil && reply.interruption == nil
    }

    func start(_ chat: VoiceChat) {
        fallback = false
        begin(chat, after: nil)
    }

    func advance() {
        guard live, let chat = conversation else { return }
        switch phase {
        case .listening: audio.finishListening()
        case .waiting, .speaking, .recognizing:
            let reminder = pendingReminder
            begin(chat, after: liveReply)
            pendingReminder = reminder
        case .idle, .connecting: break
        }
    }

    private func begin(_ chat: VoiceChat, after previous: UUID?) {
        run { [self] token in
            if let previous { _ = await chat.waitForReply(previous) }
            try Task.checkCancellation()
            let options = VoiceOptions(defaults)
            try await audio.prepare()
            var silentTurns = 0
            while !Task.isCancelled {
                // Both capture and the preceding reply have finished at this point.
                if try await playReminderIfPending() { silentTurns = 0 }
                guard silentTurns < 4 else { return }
                meter.reset()
                let directory = !fallback && options.recognitionLanguage != "en-US" ? tinyDirectory : nil
                phase = .connecting
                let text: String
                do {
                    text = try await audio.listen(options, directory: directory, meter: meter, listening: { [weak self] in
                        guard let self, generation == token else { return }
                        phase = .listening
                        if pendingReminder != nil { audio.pauseListeningOnSilence() }
                    }, processing: { [weak self] in
                        guard let self, generation == token else { return }
                        phase = .recognizing
                    }).trimmingCharacters(in: .whitespacesAndNewlines)
                } catch is VoiceCapture.TinyFailure where directory != nil && options.recognitionLanguage == "ru-RU" {
                    try Task.checkCancellation()
                    // Never submit an incomplete transcript. Use iOS for the rest of this conversation.
                    fallback = true
                    continue
                }
                try Task.checkCancellation()
                if text.isEmpty {
                    silentTurns += 1
                    continue
                }
                silentTurns = 0
                meter.reset()
                phase = .waiting
                guard let id = chat.submitVoice(text, preview: { [weak self] draft in
                    guard let self, generation == token, leading == nil,
                          let phrase = SpeechText.firstSentence(draft) else { return }
                    prefix = phrase
                    phase = .speaking
                    let playback = VoiceOptions(defaults, text: phrase)
                    leading = Task { [audio] in
                        try Task.checkCancellation()
                        try await audio.play([phrase], options: playback, live: true)
                    }
                }) else { return }
                liveReply = id
                guard let reply = await chat.waitForReply(id) else { return }
                try Task.checkCancellation()
                liveReply = nil
                guard Self.canRead(reply) else { return }
                try await leading?.value
                try Task.checkCancellation()
                leading = nil
                let phrases = SpeechText.phrases(reply.text, after: prefix)
                let playback = VoiceOptions(defaults, text: prefix.isEmpty ? phrases.prefix(5).joined(separator: " ") : prefix)
                prefix = ""
                if !phrases.isEmpty {
                    phase = .speaking
                    try await audio.play(phrases, options: playback, live: true)
                }
                // Do not feed the end of the loudspeaker's own reply back into ASR.
                try await Task.sleep(for: .milliseconds(260))
            }
        }
        conversation = chat
        live = true
        phase = .connecting
    }
}
