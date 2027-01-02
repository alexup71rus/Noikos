import XCTest
@testable import Noikos

@MainActor
private final class SimulatedAudio: VoiceIO {
    var prepared = 0
    var recordings = 0
    var phrases: [String] = []
    var transcripts: [String] = []
    var inputs = [URL?]()
    var recognitionLanguages = [String]()
    var playbackLanguages = [String]()
    var failTiny = false
    var blocked = false
    var playbackFails = false
    var manuallyFinishCapture = false
    var silencePauseRequests = 0
    var stopped = 0
    private var capture: CheckedContinuation<String, Error>?

    func prepare() async throws { prepared += 1 }
    func listen(_ options: VoiceOptions, directory: URL?, meter: VoiceMeter,
                listening: @escaping () -> Void, processing: @escaping () -> Void) async throws -> String {
        inputs.append(directory)
        recognitionLanguages.append(options.recognitionLanguage)
        if failTiny && directory != nil { throw VoiceCapture.TinyFailure(underlying: NoikosError("Unavailable")) }
        listening()
        recordings += 1
        let text: String
        if manuallyFinishCapture {
            text = try await withCheckedThrowingContinuation { capture = $0 }
        } else {
            if transcripts.isEmpty { try await Task.sleep(for: .seconds(60)) }
            try Task.checkCancellation()
            text = transcripts.removeFirst()
        }
        try Task.checkCancellation()
        processing()
        return text
    }
    func finishListening() {
        guard let capture else { return }
        self.capture = nil
        capture.resume(returning: transcripts.isEmpty ? "" : transcripts.removeFirst())
    }
    func pauseListeningOnSilence() { silencePauseRequests += 1 }
    func play(_ phrases: [String], options: VoiceOptions, live: Bool) async throws {
        XCTAssertNil(capture, "Playback cannot start while capture is active")
        playbackLanguages.append(options.language)
        self.phrases += phrases
        if playbackFails { throw NoikosError("Playback unavailable") }
        if blocked { try await Task.sleep(for: .seconds(60)) }
    }
    func stop() {
        let activeCapture = capture
        capture = nil
        activeCapture?.resume(throwing: CancellationError())
        stopped += 1
    }
}

@MainActor
private final class SimulatedConversation: VoiceChat {
    var answer = ChatItem(user: false, text: "Слушаю. Продолжай.")
    var turns = [String]()
    var interrupts = [UUID]()
    var preview = ""
    var blocked = false

    func submitVoice(_ text: String, preview: @escaping (String) -> Void) -> UUID? {
        turns.append(text)
        if !self.preview.isEmpty { preview(self.preview) }
        return answer.id
    }
    func waitForReply(_ id: UUID) async -> ChatItem? {
        if blocked { try? await Task.sleep(for: .seconds(60)) }
        return answer.id == id ? answer : nil
    }
    func interruptVoice(_ id: UUID) { interrupts.append(id) }
}

final class VoiceTests: XCTestCase {
    @MainActor private func store() throws -> UserDefaults {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    @MainActor private func wait(until done: () -> Bool) async throws {
        for _ in 0..<200 {
            if done() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Голосовой режим не перешёл в ожидаемое состояние")
    }

    func testSpokenTextKeepsLabelsAndOmitsMarkupAndCode() {
        let text = """
        **Привет!** [Текст](https://example.org) тут. https://example.com
        ```swift
        fatalError()
        ```
        Снова слышно.
        """
        XCTAssertEqual(SpeechText.phrases(text), ["Привет!", "Текст тут.", "Снова слышно."])
        XCTAssertTrue(SpeechText.phrases("```never closed").isEmpty)
        let long = String(repeating: "я", count: 1001)
        let phrases = SpeechText.phrases(long)
        XCTAssertEqual(phrases.joined(), long)
        XCTAssertTrue(phrases.allSatisfy { $0.count <= 240 })
        XCTAssertNil(SpeechText.firstSentence("**Сразу**. Потом."))
        XCTAssertNil(SpeechText.firstSentence("Ровно 2.5"))
        XCTAssertEqual(SpeechText.phrases("Вместо этого.", after: "Слушаю."), ["Вместо этого."])
    }

    @MainActor func testDefaultsUseSystemVoiceAndPersistRate() throws {
        let storage = try store()
        XCTAssertFalse(storage.bool(forKey: VoiceOptions.automaticKey))
        XCTAssertEqual(VoiceOptions(storage).language, "ru-RU")
        XCTAssertNil(VoiceOptions(storage).output)
        let irina = try XCTUnwrap(PiperVoice("ru_RU-irina-medium"))
        storage.set("piperIrina", forKey: VoiceOptions.outputKey)
        storage.set(1.25, forKey: VoiceOptions.speedKey)
        let settings = VoiceOptions(storage)
        XCTAssertEqual(settings.output, .piper(irina))
        XCTAssertEqual(settings.speed, 1.25)
        storage.set(30, forKey: VoiceOptions.speedKey)
        XCTAssertEqual(VoiceOptions(storage).speed, 1)
    }

    func testBundledTinyASRLoadsAndIgnoresSilence() async throws {
        guard let directory = PhoneVoice.bundledRecognizer else {
            throw XCTSkip("Сборка без TinyASR")
        }
        let engine = TinySpeech.shared
        let id = UUID()
        try await engine.start(directory: directory, language: "ru", id: id)
        let partial = try await engine.append([Float](repeating: 0, count: 16_000), id: id)
        let final = try await engine.finish(id: id)
        await engine.unload()
        XCTAssertTrue(partial.isEmpty)
        XCTAssertTrue(final.isEmpty)
    }

    @MainActor func testRussianPrefersTinyAndFallsBackOnlyOnce() async throws {
        let local = URL(fileURLWithPath: "/test/asr")
        let audio = SimulatedAudio()
        audio.failTiny = true
        audio.transcripts = ["Тест"]
        let chat = SimulatedConversation()
        let voice = PhoneVoice(audio: audio, defaults: try store(), tinyDirectory: local)
        voice.start(chat)
        try await wait { audio.recordings == 2 }
        XCTAssertEqual(audio.inputs, [local, nil, nil])
        XCTAssertEqual(chat.turns, ["Тест"])
        voice.stop()
        audio.failTiny = false
        voice.start(chat)
        try await wait { audio.recordings == 3 }
        XCTAssertEqual(audio.inputs, [local, nil, nil, local])
        voice.stop()
    }

    @MainActor func testMissingTinyOrNonRussianLanguageGoesDirectlyToSystem() async throws {
        for language in ["ru-RU", "en-US"] {
            let defaults = try store()
            defaults.set(language, forKey: VoiceOptions.languageKey)
            let audio = SimulatedAudio()
            let chat = SimulatedConversation()
            let voice = PhoneVoice(audio: audio, defaults: defaults,
                                   tinyDirectory: language == "ru-RU" ? nil : URL(fileURLWithPath: "/test/asr"))
            voice.start(chat)
            try await wait { audio.recordings == 1 }
            XCTAssertEqual(audio.inputs, [nil])
            voice.stop()
        }
    }

    @MainActor func testAutoSwitchesPerReplyAndDoesNotPassAutoToSpeechSynthesis() async throws {
        let defaults = try store()
        defaults.set("auto", forKey: VoiceOptions.languageKey)
        let local = URL(fileURLWithPath: "/test/asr")
        let audio = SimulatedAudio()
        audio.transcripts = ["Hello"]
        let chat = SimulatedConversation()
        chat.answer.text = "Good morning!"
        let voice = PhoneVoice(audio: audio, defaults: defaults, tinyDirectory: local)
        voice.start(chat)
        try await wait { audio.recordings == 2 }
        XCTAssertEqual(audio.inputs, [local, local])
        XCTAssertEqual(audio.recognitionLanguages, ["auto", "auto"])
        XCTAssertEqual(audio.playbackLanguages, ["en-US"])
        voice.stop()
        voice.read("Доброе утро!")
        try await wait { audio.playbackLanguages.count == 2 }
        XCTAssertEqual(audio.playbackLanguages.last, "ru-RU")
        voice.stop()
        voice.preview([("Привет!", VoiceOptions(defaults, previewLanguage: "ru-RU")),
                       ("Hello!", VoiceOptions(defaults, previewLanguage: "en-US"))])
        try await wait { audio.playbackLanguages.count == 4 }
        XCTAssertEqual(audio.playbackLanguages.suffix(2), ["ru-RU", "en-US"])
        XCTAssertEqual(defaults.string(forKey: VoiceOptions.languageKey), "auto")
    }

    @MainActor func testAutomaticSpeechIsOptInAndDoesNotSpeakAnotherTurnOrReasoning() async throws {
        let defaults = try store()
        let audio = SimulatedAudio()
        let chat = SimulatedConversation()
        chat.answer.reasoning = "Скрытый текст"
        let voice = PhoneVoice(audio: audio, defaults: defaults)
        voice.sent(chat.answer.id, in: chat)
        await Task.yield()
        XCTAssertTrue(audio.phrases.isEmpty)
        defaults.set(true, forKey: VoiceOptions.automaticKey)
        voice.sent(UUID(), in: chat)
        try await wait { audio.stopped == 1 }
        XCTAssertTrue(audio.phrases.isEmpty)
        voice.sent(chat.answer.id, in: chat)
        try await wait { audio.stopped == 2 }
        XCTAssertEqual(audio.phrases, ["Слушаю.", "Продолжай."])
        XCTAssertEqual(audio.prepared, 0)
        XCTAssertTrue(chat.interrupts.isEmpty)
    }

    @MainActor func testNeverReadsErrorOrCancelledResponse() {
        var item = ChatItem(user: false, text: "Обрыв")
        item.problem = "Не удалось"
        XCTAssertFalse(PhoneVoice.canRead(item))
        item.problem = nil
        item.interruption = .stopped
        XCTAssertFalse(PhoneVoice.canRead(item))
        item.interruption = nil
        item.unavailable = true
        XCTAssertFalse(PhoneVoice.canRead(item))
        XCTAssertFalse(PhoneVoice.canRead(ChatItem(user: true, text: "Мой текст")))
    }

    @MainActor func testReadingTogglesAndDoesNotOpenMicrophone() async throws {
        let audio = SimulatedAudio()
        audio.blocked = true
        let voice = PhoneVoice(audio: audio, defaults: try store())
        let id = UUID()
        voice.read("Проверка.", id: id)
        try await wait { !audio.phrases.isEmpty }
        XCTAssertEqual(voice.messageID, id)
        voice.read("Проверка.", id: id)
        XCTAssertNil(voice.messageID)
        XCTAssertEqual(audio.stopped, 1)
        XCTAssertEqual(audio.prepared, 0)
        XCTAssertEqual(voice.phase, .idle)
    }

    @MainActor func testConversationRearmsAfterPlaybackAndDoesNotRepeatStreamedPrefix() async throws {
        let audio = SimulatedAudio()
        audio.transcripts = ["", "  Привет. ", "Ты тут?"]
        let chat = SimulatedConversation()
        chat.preview = "Слушаю. Прод"
        let voice = PhoneVoice(audio: audio, defaults: try store())
        voice.start(chat)
        try await wait { audio.recordings == 4 }
        XCTAssertEqual(voice.phase, .listening)
        XCTAssertEqual(audio.phrases, ["Слушаю.", "Продолжай.", "Слушаю.", "Продолжай."])
        XCTAssertEqual(chat.turns, ["Привет.", "Ты тут?"])
        voice.stop()
        XCTAssertFalse(voice.live)
        XCTAssertTrue(chat.interrupts.isEmpty)
    }

    @MainActor func testReminderWaitsForVoiceTurnThenPlaysOnceBeforeListeningAgain() async throws {
        let audio = SimulatedAudio()
        audio.manuallyFinishCapture = true
        audio.transcripts = ["Моя фраза."]
        let chat = SimulatedConversation()
        chat.preview = "Слушаю. Прод"
        let voice = PhoneVoice(audio: audio, defaults: try store())
        defer { voice.stop() }
        voice.start(chat)
        try await wait { audio.recordings == 1 }
        voice.announceReminder("Устаревшая реплика.")
        voice.announceReminder("Свежее напоминание.")
        XCTAssertEqual(audio.silencePauseRequests, 2)
        XCTAssertEqual(voice.phase, .listening)
        XCTAssertTrue(audio.phrases.isEmpty)
        audio.finishListening()

        try await wait { audio.recordings == 2 }
        XCTAssertEqual(audio.phrases, ["Слушаю.", "Продолжай.", "Свежее напоминание."])
        XCTAssertEqual(chat.turns, ["Моя фраза."])
        XCTAssertEqual(audio.prepared, 1)
        XCTAssertEqual(voice.phase, .listening)
    }

    @MainActor func testReminderInSilenceDoesNotSubmitATurnAndResumesEvenIfPlaybackFails() async throws {
        let audio = SimulatedAudio()
        audio.manuallyFinishCapture = true
        audio.playbackFails = true
        let chat = SimulatedConversation()
        let voice = PhoneVoice(audio: audio, defaults: try store())
        defer { voice.stop() }
        voice.start(chat)
        try await wait { audio.recordings == 1 }
        voice.announceReminder("Сработало напоминание.")
        XCTAssertEqual(audio.silencePauseRequests, 1)
        audio.finishListening()

        try await wait { audio.recordings == 2 }
        XCTAssertEqual(audio.phrases, ["Сработало напоминание."])
        XCTAssertEqual(voice.error, "Playback unavailable")
        XCTAssertTrue(chat.turns.isEmpty)
        XCTAssertTrue(voice.live)
        XCTAssertEqual(voice.phase, .listening)
    }

    @MainActor func testHangingUpClearsReminderPendingDuringCapture() async throws {
        let audio = SimulatedAudio()
        audio.manuallyFinishCapture = true
        let chat = SimulatedConversation()
        let voice = PhoneVoice(audio: audio, defaults: try store())
        defer { voice.stop() }
        voice.start(chat)
        try await wait { audio.recordings == 1 }
        voice.announceReminder("Реплика предыдущего разговора.")
        voice.stop()
        voice.start(chat)

        try await wait { audio.recordings == 2 }
        XCTAssertTrue(audio.phrases.isEmpty)
        XCTAssertEqual(audio.silencePauseRequests, 1)
    }

    @MainActor func testHangingUpDuringGenerationCancelsOnlyTheOwnedTurn() async throws {
        let audio = SimulatedAudio()
        audio.transcripts = ["Подскажи"]
        let chat = SimulatedConversation()
        chat.blocked = true
        let voice = PhoneVoice(audio: audio, defaults: try store())
        voice.start(chat)
        try await wait { voice.phase == .waiting }
        voice.stop()
        voice.stop()
        await Task.yield()
        XCTAssertEqual(chat.interrupts, [chat.answer.id])
        XCTAssertTrue(audio.phrases.isEmpty)
        XCTAssertEqual(audio.recordings, 1)
    }

    @MainActor func testInterruptingSpeechReturnsToListeningWithoutDuplicateSend() async throws {
        let audio = SimulatedAudio()
        audio.transcripts = ["Проверка"]
        audio.blocked = true
        let chat = SimulatedConversation()
        let voice = PhoneVoice(audio: audio, defaults: try store())
        voice.start(chat)
        try await wait { voice.phase == .speaking && !audio.phrases.isEmpty }
        voice.advance()
        try await wait { audio.recordings == 2 }
        XCTAssertEqual(voice.phase, .listening)
        XCTAssertEqual(chat.turns, ["Проверка"])
        XCTAssertTrue(chat.interrupts.isEmpty)
        voice.stop()
    }

    @MainActor func testIdleRoomStopsListeningAndNeverSubmitsSilence() async throws {
        let audio = SimulatedAudio()
        audio.transcripts = ["", "", "", ""]
        let chat = SimulatedConversation()
        let voice = PhoneVoice(audio: audio, defaults: try store())
        voice.start(chat)
        try await wait { !voice.live }
        XCTAssertTrue(chat.turns.isEmpty)
        XCTAssertTrue(audio.phrases.isEmpty)
        XCTAssertEqual(audio.stopped, 1)
    }
}
