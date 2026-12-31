import XCTest
@testable import Noikos

final class SileroTests: XCTestCase {
    func testStreamingAndBatchSpeechPreserveInitialsAndAbbreviations() {
        let line = "Фото, файлы и т. д. можно приложить к сообщению."
        XCTAssertNil(SpeechText.firstSentence(line))
        XCTAssertEqual(SpeechText.phrases(line), [line])
        XCTAssertEqual(SpeechText.phrases("А. С. Пушкин. Стихи."), ["А. С. Пушкин.", "Стихи."])
    }

    func testSharedPackageAndSpeakerMapping() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let expected: [SileroSpeaker: Int64] = [.baya: 1, .eugene: 3, .xenia: 4, .kseniya: 2, .aidar: 0]
        XCTAssertEqual(SileroSpeaker.allCases.count, expected.count)
        for (speaker, modelID) in expected {
            defaults.set(speaker.id, forKey: VoiceOptions.outputKey)
            let options = VoiceOptions(defaults)
            XCTAssertEqual(options.output, .silero)
            XCTAssertEqual(options.speaker, speaker)
            XCTAssertEqual(options.speaker?.modelID, modelID)
            XCTAssertTrue(options.systemVoice.isEmpty)
        }
        defaults.set(SileroSpeaker.baya.id, forKey: VoiceOptions.outputKey)
        defaults.set("en-US", forKey: VoiceOptions.languageKey)
        defaults.set("english", forKey: VoiceOptions.englishOutputKey)
        XCTAssertNil(VoiceOptions(defaults).output)
        XCTAssertNil(VoiceOptions(defaults).speaker)
        XCTAssertEqual(VoiceOptions(defaults).systemVoice, "english")
        defaults.set("ru-RU", forKey: VoiceOptions.languageKey)
        XCTAssertEqual(VoiceOptions(defaults).speaker, .baya)
    }

    @MainActor func testPartialSileroInstallIsNotSelectable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent(VoiceModel.silero.rawValue)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data([0]).write(to: folder.appendingPathComponent("acoustic_v5_ru.onnx"))
        let models = VoiceModels(root: root)
        XCTAssertNil(models.directory(.silero))
        models.remove(.silero)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    // Reuse a locally downloaded package. Ordinary test runs never fetch voice models.
    func testRealRussianVoicesWhenProvided() async throws {
        guard let path = ProcessInfo.processInfo.environment["NOIKOS_TEST_SILERO_DIR"] else {
            throw XCTSkip("Set NOIKOS_TEST_SILERO_DIR to a local Silero v5 installation.")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        let text = "Привет! Сегодня за окном идёт снег, а дома тепло."
        var sizes = [SileroSpeaker: Int]()
        for voice in SileroSpeaker.allCases {
            let audio = try await VoiceInference.shared.synthesize(text, directory: directory, speed: 1, speaker: voice)
            XCTAssertTrue(audio.starts(with: "RIFF".utf8))
            XCTAssertGreaterThan(audio.count, 100_000)
            sizes[voice] = audio.count
        }
        XCTAssertEqual(Set(sizes.values).count, SileroSpeaker.allCases.count)
        let fast = try await VoiceInference.shared.synthesize(text, directory: directory, speed: 1.4, speaker: .baya)
        XCTAssertLessThan(fast.count, try XCTUnwrap(sizes[.baya]))
        let mixed = try await VoiceInference.shared.synthesize("Старинный замок закрыт на замок. Hello, Noikos!",
                                                               directory: directory, speed: 1, speaker: .eugene)
        XCTAssertGreaterThan(mixed.count, 100_000)
        await VoiceInference.shared.unload()
    }
}
