import XCTest
import UIKit
@testable import SuperGem

@MainActor
private final class ChatLibraryFixture {
    let suite = "PhoneChats." + UUID().uuidString
    let defaults: UserDefaults
    let root: URL
    let jpeg: Data
    var active: URL { root.appending(path: "ChatHistory", directoryHint: .isDirectory) }
    var index: URL { active.appending(path: "Index.plist") }
    var backup: URL { active.appending(path: "Index.backup.plist") }

    init() throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        root = FileManager.default.temporaryDirectory.appending(path: suite, directoryHint: .isDirectory)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        jpeg = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4), format: format)
            .jpegData(withCompressionQuality: 0.8) { context in
                context.cgContext.setFillColor(UIColor.blue.cgColor)
                context.cgContext.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
            }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    func close() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    func prepare() -> PhoneChats {
        let catalog = ModelCatalog(defaults: defaults, directory: root.appending(path: "Models"),
                                   temporaryDirectory: root, cachesDirectory: root,
                                   credential: .init(read: { _ in nil }, write: { _, _ in XCTFail("Unexpected key write") }))
        let skills = SkillLibrary(directory: root.appending(path: "Skills"), bundledDirectory: nil, defaults: defaults)
        let archives = KiwixStore(directory: root.appending(path: "Kiwix"), defaults: defaults)
        let hub = ToolHub(defaults: defaults, kiwix: archives, hasSecret: { _ in false })
        return PhoneChats(catalog: catalog, skills: skills, hub: hub, directory: root,
                          defaults: defaults, adapters: root.appending(path: "Adapters"))
    }

    func load() async -> PhoneChats {
        let chats = prepare()
        await chats.loadInitialHistory()
        return chats
    }

    func seed(_ question: String, generating: Bool = false, secondQuestion: String? = nil) async throws {
        let image = Attachment(name: "original.jpg", text: "Visible", jpeg: jpeg)
        let call = ToolCall(id: "test", name: "fact_search", arguments: ["query": question])
        let first = ChatItem(user: true, text: question, attachments: [image])
        let last = ChatItem(user: false, text: "Ответ", toolTurns: [
            Turn(role: "assistant", text: "", calls: [call]), Turn(role: "tool", text: "Факт", callID: "test")
        ])
        var items = [first, last]
        if let secondQuestion {
            items += [ChatItem(user: true, text: secondQuestion), ChatItem(user: false, text: "Второй ответ")]
        }
        let snapshot = ChatSnapshot(items: items, contextStart: 0, currentScope: "local",
                                    memory: ContextMemory(start: 2, summary: question, compressions: 1),
                                    usage: 277, generating: generating)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            ChatStore(directory: active).save(snapshot, changedFrom: 0) { continuation.resume(with: $0) }
        }
    }

    func activeText() throws -> String? {
        try ChatStore(directory: active).load()?.items.first?.text
    }

    func archiveSlots() throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: root.appending(path: "Conversations"), includingPropertiesForKeys: nil)
    }

    func historyPayload(in folder: URL) throws -> [String: Data] {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let payload = files.filter { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
        return try Dictionary(uniqueKeysWithValues: payload.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
    }
}

final class PhoneChatsTests: XCTestCase {
    @MainActor func testColdStartDefersHistoryAndProtectsItUntilRestored() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        try await files.seed("Начало", secondQuestion: "Конец")
        let chats = files.prepare()
        XCTAssertTrue(chats.changing)
        XCTAssertTrue(chats.chat.loadingHistory)
        XCTAssertTrue(chats.chat.items.isEmpty)
        chats.chat.reset()
        await chats.chat.saveForBackground()
        await chats.newChat()
        await chats.loadInitialHistory()
        XCTAssertFalse(chats.changing)
        XCTAssertFalse(chats.chat.loadingHistory)
        XCTAssertEqual(chats.chat.items.map(\.text), ["Начало", "Ответ", "Конец", "Второй ответ"])
        XCTAssertEqual(chats.chat.items.first?.attachments.first?.jpeg, files.jpeg)
        chats.chat.draft = "Черновик"
        await chats.loadInitialHistory()
        XCTAssertEqual(chats.chat.draft, "Черновик")
        XCTAssertEqual(try files.activeText(), "Начало")
    }

    @MainActor func testSwitchImmediatelyAfterInterruptedResponse() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        try await files.seed("До закрытия", generating: true)
        let chats = await files.load()
        let first = chats.activeID
        XCTAssertEqual(chats.chat.items.last?.interruption, .closed)
        await chats.newChat()
        XCTAssertNil(chats.problem)
        XCTAssertNotEqual(chats.activeID, first)
        await chats.select(first)
        XCTAssertEqual(chats.chat.items.last?.interruption, .closed)
        XCTAssertEqual(try files.activeText(), "До закрытия")
        let store = ChatStore(directory: files.active)
        _ = try store.load()
        let manifest = try Data(contentsOf: files.active.appending(path: "Index.plist"))
        let state = try PropertyListSerialization.propertyList(from: manifest, format: nil) as? [String: Any]
        XCTAssertEqual(state?["generating"] as? Bool, false)
    }

    @MainActor func testSingleHistorySurvivesNewChatSwapsAndRestarts() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        try await files.seed("Первая тема")
        let initial = await files.load()
        let oldSession = initial.chat
        let first = initial.activeID
        XCTAssertEqual(initial.conversations.map(\.title), ["Первая тема"])
        initial.rename(first, to: "Важное")
        await initial.newChat()
        XCTAssertNil(initial.problem)
        XCTAssertTrue(initial.chat.items.isEmpty)
        XCTAssertTrue(initial.chat.memory.summary.isEmpty)
        XCTAssertEqual(initial.chat.usage, 0)
        XCTAssertNil(try files.activeText())

        // Simulate a relaunch with a different conversation in Studio's active directory.
        try await files.seed("Вторая тема")
        let chats = await files.load()
        XCTAssertEqual(chats.conversations.count, 2)
        let second = chats.activeID
        chats.chat.draft = "Черновик"
        chats.chat.selectedGroup = .facts
        await chats.select(first)
        XCTAssertNil(chats.problem)
        XCTAssertEqual(chats.activeID, first)
        XCTAssertEqual(chats.chat.items.first?.attachments.first?.jpeg, files.jpeg)
        XCTAssertEqual(chats.chat.items.last?.toolTurns.last?.text, "Факт")
        XCTAssertEqual(chats.chat.usage, 277)
        XCTAssertEqual(chats.chat.memory.summary, "Первая тема")
        XCTAssertTrue(chats.chat.draft.isEmpty)
        await oldSession.saveForBackground()
        XCTAssertEqual(try files.activeText(), "Первая тема")
        chats.rename(second, to: "Другая")
        await chats.select(second)
        XCTAssertEqual(chats.chat.draft, "Черновик")
        XCTAssertEqual(chats.chat.selectedGroup, .facts)
        XCTAssertEqual(try files.activeText(), "Вторая тема")
        let restored = await files.load()
        XCTAssertEqual(restored.activeID, second)
        XCTAssertEqual(Set(restored.conversations.map(\.title)), ["Важное", "Другая"])
        await restored.remove(first)
        XCTAssertEqual(try files.activeText(), "Вторая тема")
        XCTAssertEqual(restored.conversations.map(\.id), [second])
        await restored.remove(second)
        XCTAssertTrue(restored.chat.items.isEmpty)
        let afterClear = await files.load()
        XCTAssertTrue(afterClear.conversations.isEmpty)
    }

    @MainActor func testClearAllAlsoClearsDraftsAndNeverReplaysDelayedSave() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        try await files.seed("Первая тема")
        await files.load().newChat()
        try await files.seed("Текущая тема")
        let chats = await files.load()
        let source = files.root.appending(path: "original.jpg")
        try Data([8, 9]).write(to: source)
        let stale = chats.chat
        try stale.hub.saveFact(id: nil, text: "Факт вне чата")
        await chats.newChat()
        chats.chat.draft = "Ещё не отправлено"
        chats.chat.attachments = [Attachment(name: "draft", text: "Черновик")]
        let draftID = chats.activeID
        await chats.newChat()
        await chats.select(draftID)
        XCTAssertEqual(chats.chat.attachments.count, 1)
        XCTAssertEqual(chats.conversations.count, 3)
        await chats.removeAll()
        await stale.saveForBackground()
        XCTAssertNil(chats.problem)
        XCTAssertTrue(chats.conversations.isEmpty)
        XCTAssertTrue(chats.chat.items.isEmpty)
        XCTAssertTrue(chats.chat.draft.isEmpty && chats.chat.attachments.isEmpty)
        let afterClear = await files.load()
        XCTAssertTrue(afterClear.conversations.isEmpty)
        XCTAssertEqual(try Data(contentsOf: source), Data([8, 9]))
        XCTAssertEqual(chats.chat.hub.facts.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.active.path))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: files.root.appending(path: "Conversations").path).isEmpty)
    }

    @MainActor func testFailedSwitchKeepsCurrentConversationWritable() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        try await files.seed("Несохранённая копия")
        let chats = await files.load()
        let active = chats.activeID
        let conflict = files.root.appending(path: "Conversations")
        try Data([7]).write(to: conflict)
        await chats.newChat()
        XCTAssertNotNil(chats.problem)
        XCTAssertEqual(chats.activeID, active)
        XCTAssertEqual(try files.activeText(), "Несохранённая копия")
        try FileManager.default.removeItem(at: conflict)
        chats.problem = nil
        await chats.newChat()
        XCTAssertNil(chats.problem)
        await chats.select(active)
        XCTAssertEqual(chats.chat.items.first?.text, "Несохранённая копия")
    }

    @MainActor func testHistoryWithoutIndexesSurvivesArchivingSwappingAndRestartUntilExplicitRemoval() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        try await files.seed("Переписка без индекса")
        try FileManager.default.removeItem(at: files.index)
        if FileManager.default.fileExists(atPath: files.backup.path) {
            try FileManager.default.removeItem(at: files.backup)
        }
        let original = try files.historyPayload(in: files.active)
        XCTAssertEqual(original.count, 3)

        let initial = await files.load()
        let damaged = initial.activeID
        XCTAssertTrue(initial.chat.hasUnavailableHistory)
        XCTAssertEqual(initial.conversations.map(\.id), [damaged])
        initial.rename(damaged, to: "Нужна проверка")
        await initial.newChat()
        XCTAssertNil(initial.problem)
        XCTAssertNotEqual(initial.activeID, damaged)
        let firstSlot = try XCTUnwrap(files.archiveSlots().first)
        XCTAssertEqual(try files.historyPayload(in: firstSlot), original)

        try await files.seed("Исправный чат")
        let chats = await files.load()
        let healthy = chats.activeID
        await chats.select(damaged)
        XCTAssertNil(chats.problem)
        XCTAssertEqual(chats.activeID, damaged)
        XCTAssertTrue(chats.chat.hasUnavailableHistory)
        XCTAssertEqual(try files.historyPayload(in: files.active), original)

        let restarted = await files.load()
        XCTAssertEqual(restarted.activeID, damaged)
        XCTAssertTrue(restarted.chat.hasUnavailableHistory)
        XCTAssertEqual(restarted.conversations.first { $0.id == damaged }?.title, "Нужна проверка")
        await restarted.select(healthy)
        XCTAssertNil(restarted.problem)
        XCTAssertEqual(try files.activeText(), "Исправный чат")
        let finalSlot = try XCTUnwrap(files.archiveSlots().first)
        XCTAssertEqual(try files.historyPayload(in: finalSlot), original)
        await restarted.remove(damaged)
        XCTAssertNil(restarted.problem)
        XCTAssertTrue(try files.archiveSlots().isEmpty)
        XCTAssertEqual(try files.activeText(), "Исправный чат")
        let afterRemoval = await files.load()
        XCTAssertEqual(afterRemoval.conversations.map(\.id), [healthy])
    }

    @MainActor func testCorruptedIndexRecoversFromBackupAcrossSwap() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        try await files.seed("Восстановленная тема")
        try Data(contentsOf: files.index).write(to: files.backup, options: .atomic)
        try Data("битый индекс".utf8).write(to: files.index, options: .atomic)

        let chats = await files.load()
        XCTAssertFalse(chats.chat.hasUnavailableHistory)
        XCTAssertNotNil(chats.chat.historyRecoveryNotice)
        XCTAssertEqual(chats.chat.items.map(\.text), ["Восстановленная тема", "Ответ"])
        XCTAssertEqual(chats.chat.items.first?.attachments.first?.jpeg, files.jpeg)
        let recovered = chats.activeID
        await chats.newChat()
        XCTAssertNil(chats.problem)
        XCTAssertNotEqual(chats.activeID, recovered)

        let restarted = await files.load()
        await restarted.select(recovered)
        XCTAssertNil(restarted.problem)
        XCTAssertFalse(restarted.chat.hasUnavailableHistory)
        XCTAssertEqual(try files.activeText(), "Восстановленная тема")
        XCTAssertEqual(restarted.chat.items.first?.attachments.first?.jpeg, files.jpeg)
        XCTAssertEqual(restarted.chat.items.last?.toolTurns.last?.text, "Факт")
    }

    @MainActor func testChatWithDamagedRowAndPhotoKeepsOtherMessagesAcrossSwaps() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        try await files.seed("Вопрос с фотографией", secondQuestion: "Сохранившийся вопрос")
        let index = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: Data(contentsOf: files.index), format: nil
        ) as? [String: Any])
        let rows = try XCTUnwrap(index["rows"] as? [String])
        let last = try XCTUnwrap(rows.last)
        try Data("битая строка".utf8).write(to: files.active.appending(path: last + ".plist"), options: .atomic)
        let payload = try files.historyPayload(in: files.active)
        let photo = try XCTUnwrap(payload.keys.first(where: { $0.hasSuffix(".jpeg") }))
        try Data("битая фотография".utf8).write(to: files.active.appending(path: photo), options: .atomic)
        if FileManager.default.fileExists(atPath: files.backup.path) {
            try FileManager.default.removeItem(at: files.backup)
        }

        let chats = await files.load()
        let recovered = chats.activeID
        XCTAssertFalse(chats.chat.hasUnavailableHistory)
        XCTAssertNotNil(chats.chat.historyRecoveryNotice)
        XCTAssertEqual(chats.chat.items.map { $0.unavailable == true }, [false, false, false, true])
        XCTAssertEqual(chats.chat.items.dropLast().map(\.text), ["Вопрос с фотографией", "Ответ", "Сохранившийся вопрос"])
        XCTAssertNil(chats.chat.items.first?.attachments.first?.jpeg)
        await chats.newChat()
        XCTAssertNil(chats.problem)

        let restarted = await files.load()
        await restarted.select(recovered)
        XCTAssertNil(restarted.problem)
        XCTAssertNotNil(restarted.chat.historyRecoveryNotice)
        XCTAssertEqual(restarted.chat.items.map { $0.unavailable == true }, [false, false, false, true])
        XCTAssertEqual(restarted.chat.items.dropLast().map(\.text), ["Вопрос с фотографией", "Ответ", "Сохранившийся вопрос"])
        XCTAssertNil(restarted.chat.items.first?.attachments.first?.jpeg)
    }

    @MainActor func testClearAllFindsUnlistedArchiveSlotsAndPreservesUnrelatedEntries() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let manager = FileManager.default
        let archive = files.root.appending(path: "Conversations", directoryHint: .isDirectory)
        let identity = UUID()
        let header = try PropertyListEncoder().encode(PhoneConversation(id: identity, title: "Duplicate", modified: .now))
        let slots = [archive.appending(path: UUID().uuidString), archive.appending(path: UUID().uuidString)]
        for folder in slots + [files.active] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try header.write(to: folder.appending(path: "Title.plist"))
        }
        let unrelated = archive.appending(path: "unrelated", directoryHint: .isDirectory)
        try manager.createDirectory(at: unrelated, withIntermediateDirectories: false)
        let marker = unrelated.appending(path: "example.txt")
        try Data([1]).write(to: marker)
        let unrelatedFile = archive.appending(path: UUID().uuidString)
        try Data([2]).write(to: unrelatedFile)
        let link = archive.appending(path: UUID().uuidString)
        try manager.createSymbolicLink(at: link, withDestinationURL: unrelated)

        let chats = await files.load()
        XCTAssertTrue(chats.conversations.isEmpty)
        XCTAssertNotNil(chats.problem)
        XCTAssertTrue(chats.canRemoveAll)
        await chats.removeAll()

        XCTAssertNil(chats.problem)
        XCTAssertFalse(chats.canRemoveAll)
        for folder in slots + [files.active] {
            XCTAssertFalse(manager.fileExists(atPath: folder.path))
        }
        XCTAssertEqual(try Data(contentsOf: marker), Data([1]))
        XCTAssertEqual(try Data(contentsOf: unrelatedFile), Data([2]))
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: link.path), unrelated.path)
    }

    @MainActor func testClearAllReportsAndDoesNotFollowSymlinkArchive() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let manager = FileManager.default
        let externalArchive = files.root.appending(path: "unrelated", directoryHint: .isDirectory)
        let folder = externalArchive.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let link = files.root.appending(path: "Conversations")
        try manager.createSymbolicLink(at: link, withDestinationURL: externalArchive)

        let chats = await files.load()
        XCTAssertTrue(chats.conversations.isEmpty)
        XCTAssertTrue(chats.canRemoveAll)
        await chats.removeAll()
        XCTAssertTrue(chats.problem?.contains("Не удалось удалить все чаты") == true)
        XCTAssertTrue(manager.fileExists(atPath: folder.path))
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: link.path), externalArchive.path)
    }
}
