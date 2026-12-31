import XCTest
@testable import Noikos

final class PiperCatalogTests: XCTestCase {
    func testOfflineCatalogAndLegacyDownloads() throws {
        let offline = PiperCatalog.bundled
        let russian = PiperCatalog.visible(offline, language: "ru-RU", installed: [])
        XCTAssertTrue(Set(["Денис", "Ирина", "Дмитрий", "Руслан"]).isSubset(of: Set(russian.map(\.title))))
        let english = PiperCatalog.visible(offline, language: "en-US", installed: [])
        XCTAssertGreaterThan(english.count, 20)
        XCTAssertEqual(Set(english.map(\.family)).count, english.count)
        XCTAssertTrue(english.allSatisfy { $0.language == "en-US" })
        XCTAssertEqual(try PiperCatalog.decode(PiperCatalog.snapshot(offline)), offline)
        for id in ["piperDenis", "piperIrina"] {
            let model = try XCTUnwrap(VoiceModel.selected(id))
            XCTAssertEqual(model.id, id)
            XCTAssertTrue(russian.contains { .piper($0) == model })
        }
        let installed = try XCTUnwrap(PiperVoice("en_GB-alan-low"))
        let available = PiperCatalog.visible(offline, language: "en-US", installed: [installed])
        XCTAssertEqual(available.filter { $0.family == installed.family }, [installed])
        XCTAssertEqual(PiperCatalog.visible([], language: "en-US", installed: [installed]), [installed])
    }

    func testRejectsUnusablePackagesAndInvalidSpeaker() throws {
        for name in ["../ru_RU-test-medium", "ru_RU-../../abc-medium", "ru_RU-name-medium.int8",
                     "ru_RU-hi-low\n", "fr_FR-voice-high", "en_US-?-medium"] {
            XCTAssertNil(PiperVoice(name))
        }
        XCTAssertThrowsError(try PiperCatalog.decode(Data(#"{"assets":[{"name":"vits-piper-en_US-valid-high.tar.bz2","size":12,"digest":"bad"}]}"#.utf8)))
        XCTAssertNil(VoiceModel.selected("piperDenis#-1"))
        XCTAssertNil(VoiceModel.selected("piperIrina#5#4"))
        XCTAssertNil(VoiceModel.selected(""))
    }

    func testAutoAndPreviewKeepIndividualVoices() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("auto", forKey: VoiceOptions.languageKey)
        defaults.set("silero.baya", forKey: VoiceOptions.outputKey)
        defaults.set("piper.en_GB-vctk-medium#105", forKey: VoiceOptions.englishOutputKey)
        let ru = VoiceOptions(defaults, text: "Доброе утро!")
        XCTAssertEqual(ru.recognitionLanguage, "auto")
        XCTAssertEqual(ru.speaker, .baya)
        let en = VoiceOptions(defaults, text: "Good morning!")
        XCTAssertEqual(en.output?.id, "piper.en_GB-vctk-medium")
        XCTAssertEqual(en.piperSpeaker, 105)
        let preview = VoiceOptions(defaults, selection: "silero.eugene", previewLanguage: "ru-RU")
        XCTAssertEqual(preview.speaker, .eugene)
        XCTAssertEqual(VoiceOptions(defaults, text: "Привет").speaker, .baya)
        defaults.set("unsupported", forKey: VoiceOptions.languageKey)
        XCTAssertEqual(VoiceOptions(defaults).recognitionLanguage, "ru-RU")
    }

    @MainActor func testRealPiperArchivesWhenProvided() async throws {
        guard let source = ProcessInfo.processInfo.environment["NOIKOS_TEST_PIPER_DIR"] else {
            throw XCTSkip("Укажите NOIKOS_TEST_PIPER_DIR для теста с реальными моделями.")
        }
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for (key, file, count) in [("ru_RU-ruslan-medium", "ruslan", 1), ("en_GB-vctk-medium", "vctk", 109),
                                   ("en_US-libritts-high", "libritts", 904)] {
            let package = try XCTUnwrap(PiperCatalog.bundled.first { $0.voice.key == key })
            let voice = package.voice
            let archive = URL(fileURLWithPath: source).appendingPathComponent(file + ".tar.bz2")
            let folder = root.appendingPathComponent(voice.storageID)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try VoiceModelArchive.verify(archive, bytes: package.bytes, digest: package.sha256)
            try VoiceModelArchive.extract(archive, to: folder, rootName: "vits-piper-" + key)
            let store = VoiceModels(root: root)
            XCTAssertTrue(store.installed.contains(.piper(voice)))
            XCTAssertEqual(max(1, voice.speakers(in: folder).count), count)
            let text = voice.language == "ru-RU" ? "Привет, как дела?" : "Good morning! How are you today?"
            let data = try await VoiceInference.shared.synthesize(text, directory: folder, speed: 1, piperSpeaker: Int32(count - 1))
            XCTAssertEqual(data.prefix(4), Data("RIFF".utf8))
            XCTAssertGreaterThan(data.count, 12000)
            await VoiceInference.shared.unload()
        }
    }

    @MainActor func testDownloadWhenRequested() async throws {
        guard ProcessInfo.processInfo.environment["NOIKOS_TEST_PIPER_DOWNLOAD"] == "1" else {
            throw XCTSkip("Загрузка модели включается отдельно.")
        }
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = VoiceModels(root: root)
        await store.refreshCatalog(force: true)
        XCTAssertNil(store.error)
        XCTAssertEqual(PiperCatalog.read(root.appendingPathComponent("catalog.json")), store.catalog)
        let voice = try XCTUnwrap(store.piperVoices(language: "ru-RU").first { $0.name == "dmitri" })
        let model = VoiceModel.piper(voice)
        store.download(model)
        defer { store.cancel(model) }
        let timeout = ContinuousClock.now.advanced(by: .seconds(180))
        while store.progress[model] != nil && ContinuousClock.now < timeout {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertNil(store.error)
        let folder = try XCTUnwrap(store.directory(model))
        let wave = try await VoiceInference.shared.synthesize("Привет, как дела?", directory: folder, speed: 1)
        XCTAssertGreaterThan(wave.count, 12000)
        await VoiceInference.shared.unload()
        store.remove(model)
        XCTAssertFalse(store.installed.contains(model))
        XCTAssertNil(store.directory(model))
    }
}
