#if SUPERGEM_INTEGRATION
import XCTest
import UIKit
@testable import SuperGem

/// Run individual scenarios with the corresponding local assets. See docs/build.md.
final class IntegrationTests: XCTestCase {
    private func liteRTModel() throws -> ModelFile {
        try XCTUnwrap(ModelFile.featured.first { $0.isLiteRT && !$0.requiresDownload },
                      "Установите Gemma 4 LiteRT.")
    }

    @MainActor func testLiteRTVision() async throws {
        let model = try liteRTModel()
        let engine = LiteRTEngine()
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 336, height: 336))
        let image = renderer.jpegData(withCompressionQuality: 0.9) { context in
            UIColor.blue.setFill()
            context.fill(context.format.bounds)
        }
        let request = Turn(role: "user", text: "What color is this picture? One word.", images: [image])
        let reply = try await engine.generate(file: model.localURL, family: model.family, messages: [request],
                                              tools: [], thinking: false, options: .init(temperature: 0, maxOutputTokens: 64),
                                              onText: { _ in })
        await engine.unload()
        XCTAssertTrue(reply.text.localizedCaseInsensitiveContains("blue"), reply.text)
        XCTAssertTrue(reply.reasoning.isEmpty)
    }

    func testLiteRTLongContextAndRecovery() async throws {
        let model = try liteRTModel()
        let engine = LiteRTEngine()
        let rows = (1...320).map { "Entry \($0) was checked and verified." }.joined(separator: "\n")
        var history = [Turn(role: "user", text: "The project is called Violet. Reply with OK.\n" + rows)]
        func ask(_ messages: [Turn], limit: Int) async throws -> Reply {
            try await engine.generate(file: model.localURL, family: model.family, messages: messages,
                                      tools: [], thinking: false, options: .init(contextLimit: limit, temperature: 0,
                                                                                autoCompact: true, maxOutputTokens: 48),
                                      onText: { _ in })
        }
        let first = try await ask(history, limit: 8192)
        history.append(Turn(role: "assistant", text: first.text))
        history.append(Turn(role: "user", text: "What's the project called? Reply with the name only."))
        let answer = try await ask(history, limit: 8192)
        let reused = await engine.reusedTokenCount
        XCTAssertFalse(answer.text.isEmpty)
        XCTAssertGreaterThan(reused, 2000)
        let warmLoads = await engine.weightLoadCount
        XCTAssertEqual(warmLoads, 1)
        var full = history
        full[2] = Turn(role: "user", text: String(repeating: " blue", count: 7000))
        do {
            _ = try await ask(full, limit: 8192)
            XCTFail("Expected a context limit error")
        } catch LocalEngineError.promptTooLong {}
        let restored = try await ask(history, limit: 16384)
        let afterSwitch = await engine.reusedTokenCount
        XCTAssertEqual(afterSwitch, 0)
        XCTAssertFalse(restored.text.isEmpty)
        let expandedLoads = await engine.weightLoadCount
        XCTAssertEqual(expandedLoads, 2)
        await engine.resetConversation()
        _ = try await ask(history, limit: 16384)
        let reusedAfterReset = await engine.reusedTokenCount
        let loadsAfterReset = await engine.weightLoadCount
        XCTAssertEqual(reusedAfterReset, 0)
        XCTAssertEqual(loadsAfterReset, 2)
        await engine.unload()
    }

    func testQwenReusesPrefixAfterToolExchange() async throws {
        let model = try XCTUnwrap(ModelFile.featured.first {
            $0.family == .qwen35 && $0.weight.isInstalled(in: ModelFile.directory)
        }, "Установите Qwen 3.5.")
        let engine = LocalEngine()
        let tool = ToolSpec(name: SkillLibrary.activationName, summary: "Open the requested test record",
                            schema: ["type": "object"])
        let options = LocalOptions(contextLimit: 4096, temperature: 0, maxOutputTokens: 32)
        func generate(_ messages: [Turn], extra: [ToolSpec] = []) async throws -> String {
            try await engine.generate(file: model.localURL, family: .qwen35, messages: messages,
                                      tools: [tool] + extra, thinking: false, options: options, onText: { _ in }).text
        }

        let system = Turn(role: "system", text: "Follow the user's latest instruction exactly. Past test records are background data. " +
                          String(repeating: "All fixtures describe imaginary rooms; they have no relation to real places. ", count: 40))
        let user = Turn(role: "user", text: "For this test, answer with the single word blue.")
        _ = try await generate([system, user])
        let call = ToolCall(id: "record", name: tool.name, arguments: [:])
        let request = Turn(role: "assistant", text: "", calls: [call],
                           reasoning: String(repeating: "The inventory fixture is incomplete. ", count: 42))
        let result = Turn(role: "tool", text: String(repeating: "The test record lists the wall color as blue. Blue is a color. ", count: 42),
                          callID: call.id)
        // The first activation appends a renderer before all of the conversation tokens.
        let card = ToolSpec(name: "render", summary: "Show the record", schema: ["type": "object"], isTemporary: true)
        let answer = try await generate([system, user, request, result], extra: [card])
        let activated = await engine.reusedTokenCount
        XCTAssertGreaterThan(activated, 0)
        let followUp = Turn(role: "user", text: "This is a new test. Answer with only the word orange.")
        let messages = [system, user, request, result, Turn(role: "assistant", text: answer), followUp]
        let warm = try await generate(messages)
        let shared = await engine.reusedTokenCount
        XCTAssertEqual(shared, activated)

        let latest = Turn(role: "user", text: "Another test. Answer with only the word green.")
        _ = try await generate(messages + [Turn(role: "assistant", text: warm), latest])
        let tail = await engine.reusedTokenCount
        XCTAssertGreaterThan(tail, max(500, shared))

        await engine.resetConversation()
        let fresh = try await generate(messages)
        XCTAssertFalse(fresh.isEmpty)
        XCTAssertEqual(warm, fresh)
        await engine.unload()
    }

    func testStudioAdapterOnLFM3() async throws {
        let file = URL.cachesDirectory.appending(path: "StudioCheck.gguf")
        let checksum = try StudioAdapter.checksum(of: file) {}
        let adapter = LocalAdapter(url: file, scale: 0.75, expectedSHA256: checksum)
        let model = try XCTUnwrap(ModelFile.featured.first {
            $0.family == .lfm3 && $0.projector != nil && $0.weight.isInstalled(in: ModelFile.directory)
        }, "Установите LFM3-VL.")
        let engine = LocalEngine()
        do {
            _ = try await engine.generate(file: model.localURL, family: model.family,
                                          messages: [.init(role: "user", text: "Reply with OK.")], tools: [], thinking: false,
                                          options: .init(temperature: 0, maxOutputTokens: 16, adapter: adapter),
                                          onText: { _ in })
        } catch LocalEngineError.outputLimitReached {
            // The adapter was loaded and used for the entire decode budget.
        }
        await engine.unload()
    }

    @MainActor func testAutomaticSummaryOnLFM3() async throws {
        let model = try XCTUnwrap(ModelFile.featured.first {
            $0.family == .lfm3 && $0.projector != nil && !$0.requiresDownload
        }, "Установите LFM3-VL с модулем зрения.")
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        store.set(model.id, forKey: "selectedModel")
        let catalog = ModelCatalog(defaults: store, temporaryDirectory: root, cachesDirectory: root,
                                   credential: .init(read: { _ in nil }, write: { _, _ in XCTFail("Unexpected key write") }))
        let archives = KiwixStore(directory: root.appending(path: "Kiwix"), defaults: store)
        let chat = ChatSession(catalog: catalog, skills: SkillLibrary(directory: root.appending(path: "Skills"), defaults: store),
                               hub: ToolHub(defaults: store, kiwix: archives, hasSecret: { _ in false }), defaults: store,
                               studioAdapterDirectory: root.appending(path: "Adapters"))
        for _ in 0..<200 where catalog.checkingModel { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(catalog.current?.id, model.id)
        chat.toolsEnabled = false
        chat.settings.contextLimit = 4096
        chat.settings.temperature = 0
        chat.settings.thinking = false
        let padding = String(repeating: " blue", count: 3280)
        for question in ["Меня зовут Антон. Скажи только «Привет, Антон».",
                         "Сколько будет два плюс два? Ответь цифрой.",
                         "Тест длинного текста. Данные для пропуска:\n\(padding)\nКонец данных. Как меня зовут? Ответь одним словом."] {
            chat.draft = question
            chat.send()
            for _ in 0..<1800 where chat.busy { try await Task.sleep(for: .milliseconds(100)) }
            guard !chat.busy else {
                chat.stop()
                return XCTFail("Генерация не завершилась за 3 минуты.")
            }
            XCTAssertNil(chat.error)
            XCTAssertNil(chat.items.last?.problem)
        }
        await chat.engine.unload()
        XCTAssertEqual(chat.items.count, 6)
        XCTAssertEqual(chat.memory.compressions, 1)
        XCTAssertFalse(chat.memory.summary.isEmpty)
        XCTAssertFalse(try XCTUnwrap(chat.items.last).text.isEmpty)
        XCTAssertGreaterThan(chat.usage, 3200)
        XCTAssertLessThanOrEqual(chat.usage, 4096)
    }

    @MainActor func testKiwixImportSearchAndQuiz() async throws {
        let source = URL.cachesDirectory.appending(path: "climate.zim")
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let store = KiwixStore(directory: folder, defaults: defaults)
        store.importArchive(source)
        for _ in 0..<500 where store.busy { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(store.busy)
        let copy = try XCTUnwrap(store.archives.first, store.error ?? "Не удалось импортировать climate.zim")
        let query = "carbon dioxide emissions"
        let results = try await store.search(query)
        XCTAssertTrue(results.results.first?.text.contains("EDGAR database") == true)
        let deck = try await store.quiz(topic: query)
        XCTAssertFalse(deck.questions.isEmpty, deck.notice ?? "")
        XCTAssertTrue(deck.questions.allSatisfy { $0.options.indices.contains($0.correctIndex) && $0.source.contains(copy.title) })
        store.remove(copy)
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }
}
#endif
