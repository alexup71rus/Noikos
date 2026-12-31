import AVFoundation
import Foundation

struct VoiceOptions: Equatable {
    static let automaticKey = "voice.automatic"
    static let languageKey = "voice.language"
    static let outputKey = "voice.output"
    static let englishOutputKey = "voice.output.en"
    static let speedKey = "voice.speed"

    let recognitionLanguage: String
    let language: String
    let piperSpeaker: Int32
    let output: VoiceModel?
    let speaker: SileroSpeaker?
    let systemVoice: String
    let speed: Float

    init(_ defaults: UserDefaults = .standard, text: String = "", selection override: String? = nil,
         previewLanguage: String? = nil) {
        let stored = defaults.string(forKey: Self.languageKey) ?? "ru-RU"
        recognitionLanguage = ["auto", "en-US"].contains(stored) ? stored : "ru-RU"
        language = previewLanguage ?? (recognitionLanguage == "auto" ? Self.outputLanguage(text) : recognitionLanguage)
        let key = language == "en-US" ? Self.englishOutputKey : Self.outputKey
        let selection = override ?? defaults.string(forKey: key) ?? ""
        let model = VoiceModel.selected(selection)
        output = model?.language == language ? model : nil
        piperSpeaker = PiperVoice.Selection(selection)?.speaker ?? 0
        speaker = output == .silero ? SileroSpeaker.selected(selection) ?? .baya : nil
        systemVoice = model == nil ? selection : ""
        let rate = defaults.float(forKey: Self.speedKey)
        speed = (0.65...1.5).contains(rate) ? rate : 1
    }

    // Only the two supported writing systems participate in automatic read-aloud.
    private static func outputLanguage(_ text: String) -> String {
        var balance = 0
        for scalar in text.unicodeScalars.prefix(512) {
            switch scalar.value {
            case 65...90, 97...122: balance += 1
            case 0x410...0x44f, 0x401, 0x451: balance -= 1
            default: break
            }
        }
        return balance > 0 ? "en-US" : "ru-RU"
    }
}

enum SpeechText {
    // Preserve initials and abbreviations so the normalizer sees a complete phrase.
    private static func isInitial(_ word: Substring) -> Bool {
        word.count == 2 && word.last == "." && word.first?.isLetter == true
    }

    // When tools are available the first words may only introduce a tool call.
    // The session publishes this preview only for plain text generations.
    static func firstSentence(_ text: String) -> String? {
        let start = String(text.prefix(245))
        guard let end = start.range(of: #"[.!?…]+(?=\s+\S)"#, options: .regularExpression)?.upperBound else { return nil }
        let candidate = String(start[..<end])
        guard let word = candidate.split(whereSeparator: \.isWhitespace).last, !isInitial(word),
              candidate.count <= 240, candidate.contains(where: \.isLetter),
              candidate.allSatisfy({ $0.isLetter || $0.isNumber || " .,!?:…—–-«»’'".contains($0) }) else { return nil }
        return candidate
    }

    static func phrases(_ text: String, after prefix: String = "") -> [String] {
        let remaining = text.hasPrefix(prefix) ? String(text.dropFirst(prefix.count)) : text
        let plain = remaining
            .replacingOccurrences(of: #"(?s)(`{3}|~{3}).*?(?:\1|$)"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"!?\[([^\]]+)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"(?i)https?://\S+"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"[*_#~>|`]"#, with: "", options: .regularExpression)
        var parts = [String]()
        var phrase = ""
        func flush() {
            if phrase.contains(where: { $0.isLetter || $0.isNumber }) { parts.append(phrase) }
            phrase = ""
        }
        for word in plain.split(whereSeparator: \.isWhitespace) {
            if phrase.count + word.count + 1 > 240 { flush() }
            if !phrase.isEmpty { phrase.append(" ") }
            var part = word
            while part.prefix(241).count > 240 {
                phrase += part.prefix(240)
                flush()
                part = part.dropFirst(240)
            }
            phrase += part
            if let last = part.last, ".!?…".contains(last), !isInitial(part) { flush() }
        }
        flush()
        return parts
    }
}

@MainActor
final class VoiceOutput: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    private lazy var synthesizer: AVSpeechSynthesizer = {
        let synth = AVSpeechSynthesizer()
        synth.delegate = self
        synth.usesApplicationAudioSession = true
        return synth
    }()
    private var player: AVAudioPlayer?
    private var active: ObjectIdentifier?
    private var completion: CheckedContinuation<Void, Error>?

    func speak(_ phrases: [String], options: VoiceOptions) async throws {
        if let model = options.output {
            guard let directory = VoiceModels.shared.directory(model) else {
                throw NoikosError("Скачайте голос в настройках или выберите системный голос.")
            }
            // Render at most one phrase ahead to limit memory use on long replies.
            var pending: Task<Data, Error>?
            defer { pending?.cancel() }
            for (index, phrase) in phrases.enumerated() {
                try Task.checkCancellation()
                let data: Data
                if let pending { data = try await pending.value }
                else { data = try await VoiceInference.shared.synthesize(phrase, directory: directory, speed: options.speed, speaker: options.speaker,
                                                               piperSpeaker: options.piperSpeaker) }
                try Task.checkCancellation()
                if index + 1 < phrases.count {
                    pending = Task {
                        try await VoiceInference.shared.synthesize(phrases[index + 1], directory: directory, speed: options.speed, speaker: options.speaker,
                                                               piperSpeaker: options.piperSpeaker)
                    }
                }
                let audio = try AVAudioPlayer(data: data)
                audio.delegate = self
                player = audio
                try await play(audio) { audio.play() }
            }
        } else {
            guard let voice = SystemVoiceList.resolve(language: options.language, selection: options.systemVoice) else {
                throw NoikosError("На iPhone нет подходящего голоса. Выберите другой голос в настройках.")
            }
            for phrase in phrases {
                try Task.checkCancellation()
                let utterance = AVSpeechUtterance(string: phrase)
                utterance.voice = voice
                utterance.rate = AVSpeechUtteranceDefaultSpeechRate * options.speed
                try await play(utterance) {
                    self.synthesizer.speak(utterance)
                    return true
                }
            }
        }
    }

    private func play(_ source: AnyObject, start: () -> Bool) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            active = ObjectIdentifier(source)
            completion = continuation
            if !start() { finished(ObjectIdentifier(source), success: false) }
        }
    }

    func stop() {
        guard active != nil else { return }
        active = nil
        let pending = completion
        completion = nil
        if let player { player.stop(); self.player = nil }
        else { synthesizer.stopSpeaking(at: .immediate) }
        pending?.resume(throwing: CancellationError())
    }

    private func finished(_ id: ObjectIdentifier, success: Bool) {
        guard active == id else { return }
        active = nil
        player = nil
        let pending = completion
        completion = nil
        if success { pending?.resume() }
        else { pending?.resume(throwing: NoikosError("Не удалось воспроизвести голос.")) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in finished(id, success: true) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in finished(id, success: false) }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let id = ObjectIdentifier(player)
        Task { @MainActor in finished(id, success: flag) }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        let id = ObjectIdentifier(player)
        Task { @MainActor in finished(id, success: false) }
    }
}
