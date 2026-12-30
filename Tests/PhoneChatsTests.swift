import XCTest
import UIKit
import SwiftUI
@testable import Noikos

@MainActor
private final class ChatLibraryFixture {
    let suite = "PhoneChats." + UUID().uuidString
    let defaults: UserDefaults
    let root: URL
    let jpeg: Data
    var active: URL { root.appending(path: "ChatHistory", directoryHint: .isDirectory) }
    var archive: URL { root.appending(path: "Conversations", directoryHint: .isDirectory) }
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
        try FileManager.default.contentsOfDirectory(at: archive, includingPropertiesForKeys: nil)
    }

    func archiveActive(slot: UUID, header: PhoneConversation? = nil) throws -> URL {
        let manager = FileManager.default
        try manager.createDirectory(at: archive, withIntermediateDirectories: true)
        let folder = archive.appending(path: slot.uuidString, directoryHint: .isDirectory)
        if let header {
            try PropertyListEncoder().encode(header).write(to: active.appending(path: "Title.plist"))
        }
        try manager.moveItem(at: active, to: folder)
        return folder
    }

    func historyPayload(in folder: URL) throws -> [String: Data] {
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let payload = files.filter { UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
        return try Dictionary(uniqueKeysWithValues: payload.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
    }
}

private struct MountedChat: View {
    @ObservedObject var chats: PhoneChats
    var body: some View {
        ChatView(chat: chats.chat, catalog: chats.chat.catalog, showingChats: .constant(false), reading: .constant(false))
            .id(ObjectIdentifier(chats.chat))
            .disabled(chats.changing)
    }
}

final class PhoneChatsTests: XCTestCase {
    @MainActor func testReturnToLongChatShowsLatestMessage() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        var items: [ChatItem] = []
        for turn in 1...150 {
            let paragraph = "В абзаце есть **разметка**, несколько предложений и немного текста для переноса на новую строку. "
            let answer = String(repeating: paragraph + "\n\n", count: turn % 8 + 1)
            items.append(ChatItem(user: true, text: "Вопрос \(turn)"))
            items.append(ChatItem(user: false, text: "## Ответ \(turn)\n\n" + answer + "- Один\n- Два\n- Три"))
        }
        let library = SkillLibrary(directory: files.root.appending(path: "Cards"), defaults: files.defaults)
        let weather = try library.activate(ToolCall(name: SkillLibrary.activationName, arguments: ["name": "weather"]))
        let card = try weather.render(["city": "Тула", "temperature_c": -3, "weather_code": 71, "is_day": true, "days": []])
        let source = SearchPage(title: "Климат", url: try XCTUnwrap(URL(string: "https://example.org/climate")),
                                snippet: "Сохранённый текст", savedDate: "2026-12-01")
        let page = KiwixResult(archive: "Wiki", title: "Тула", text: "Текст статьи")
        let evidence = [SearchEvidence(provider: "Noikos Search", pages: [source]),
                        SearchEvidence(provider: "Kiwix", articles: [page])]
        let last = items.count - 1
        items[last].activities = evidence.map {
            ToolActivity(name: $0.provider, detail: "", privateRead: true, search: $0, result: "Готово")
        }
        items[last].sources = [source]
        items[last].references = [page]
        items[last].artifacts = [card]
        let snapshot = ChatSnapshot(items: items, contextStart: 0, currentScope: "local",
                                    memory: .init(), usage: 1200, generating: false)
        try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
            ChatStore(directory: files.active).save(snapshot, changedFrom: 0) { completion.resume(with: $0) }
        }
        let chats = await files.load()
        let original = chats.activeID
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: MountedChat(chats: chats))
        window.rootViewController = host
        defer { window.isHidden = true; window.rootViewController = nil }
        window.isHidden = false
        try await waitForLatestMessage(in: host.view)
        for _ in 0..<2 {
            await chats.newChat()
            XCTAssertTrue(chats.chat.items.isEmpty)
            window.layoutIfNeeded()
            await chats.select(original)
            XCTAssertNil(chats.problem)
            XCTAssertFalse(chats.changing)
            XCTAssertEqual(chats.activeID, original)
            XCTAssertEqual(chats.chat.items.map(\.id), items.map(\.id))
            XCTAssertEqual(chats.chat.items.last?.artifacts.first?.id, card.id)
            XCTAssertEqual(chats.chat.items.last?.sources.first?.savedDate, source.savedDate)
            XCTAssertEqual(chats.chat.items.last?.references.first?.text, page.text)
            try await waitForLatestMessage(in: host.view)
        }
    }

    // Exercise the hosted SwiftUI scroll view, including the preview → complete
    // transcript transition. Checking the restored array alone misses layout loops.
    @MainActor private func waitForLatestMessage(in view: UIView) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        var atBottom = 0
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            guard let scroll = transcript(in: view) else { atBottom = 0; continue }
            let bottom = scroll.contentOffset.y + scroll.bounds.height - scroll.adjustedContentInset.bottom
            atBottom = abs(bottom - scroll.contentSize.height) <= 3 ? atBottom + 1 : 0
            if atBottom == 3 { return }
        }
        XCTFail("The reopened transcript did not settle on the most recent reply.")
    }

    @MainActor private func transcript(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView, scroll.contentSize.height > scroll.bounds.height * 2 { return scroll }
        for child in view.subviews {
            if let scroll = transcript(in: child) { return scroll }
        }
        return nil
    }

    func testContextGaugeDoesNotReportFullBeforeTheLastToken() {
        func label(_ tokens: Int, estimated: Bool = false) -> String {
            ContextUsage(tokens: tokens, limit: 8192).percentage(estimated: estimated)
        }
        XCTAssertEqual(label(0), "0%")
        XCTAssertEqual(label(1), "<1%")
        XCTAssertEqual(label(4670), "57%")
        XCTAssertEqual(label(2700, estimated: true), "≈33%")
        XCTAssertEqual(label(8191), "99%")
        XCTAssertEqual(label(8192), "100%")
        XCTAssertEqual(label(8193), "100%")
        XCTAssertEqual(ContextUsage(tokens: 1, limit: 0).fraction, 0)
    }

    @MainActor func testContextUsageFollowsWindowAndConversation() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let model = ModelFile(title: "Test", repo: "fixture/test", file: "test.litertlm",
                              size: 8, sha256: String(repeating: "a", count: 64), family: .gemma4)
        let folder = files.root.appending(path: "Models")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try model.weight.format.header.write(to: model.weight.localURL(in: folder))
        files.defaults.set(try JSONEncoder().encode([model]), forKey: "modelIndex")
        files.defaults.set(model.id, forKey: "selectedModel")
        try await files.seed("Обсуждение")
        let chats = await files.load()
        let id = chats.activeID
        XCTAssertEqual(chats.chat.catalog.current?.id, model.id)
        XCTAssertFalse(chats.chat.usageIsEstimate)
        chats.chat.settings.contextLimit = 4096
        XCTAssertEqual(chats.chat.contextUsage?.percentage(estimated: false), "7%")
        chats.chat.settings.contextLimit = 8192
        XCTAssertEqual(chats.chat.contextUsage?.percentage(estimated: false), "3%")
        await chats.newChat()
        XCTAssertNil(chats.chat.contextUsage)
        await chats.select(id)
        XCTAssertEqual(chats.chat.contextUsage?.tokens, 277)
        XCTAssertEqual(chats.chat.contextUsage?.limit, 8192)
        chats.chat.prepareContext(for: RemoteProfile())
        XCTAssertNil(chats.chat.contextUsage)
    }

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

    @MainActor func testRoleValidationKeepsAllSavedPresetsOnInvalidEdit() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let chats = await files.load()
        var draft = chats.chat.roles
        draft[.analyst] = "  Сравни цены.\n"
        try chats.chat.applyRoles(draft)
        let saved = chats.chat.roles
        XCTAssertEqual(saved[.analyst], "Сравни цены.")
        draft.defaultRole = .translator
        draft.selected = .companion
        draft[.companion] = "Общайся кратко."
        for invalid in [" \n\t ", String(repeating: "а", count: ChatRoles.characterLimit + 1)] {
            draft[.analyst] = invalid
            XCTAssertEqual(draft.invalidRole, .analyst)
            XCTAssertThrowsError(try chats.chat.applyRoles(draft))
            XCTAssertEqual(chats.chat.roles, saved)
            XCTAssertEqual(ChatRoles(defaults: files.defaults), saved)
        }
    }

    @MainActor func testChatRolesSurviveSwitchesAndRestartAndNewChatsUseDefault() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        try await files.seed("Разговор с историей")
        let chats = await files.load()
        let savedID = chats.activeID
        XCTAssertEqual(chats.chat.roles.selected, .assistant)

        let translationPrompt = "Сохраняй строки при переводе."
        var roles = chats.chat.roles
        roles.selected = .translator
        roles.defaultRole = .analyst
        roles[.translator] = translationPrompt
        try chats.chat.applyRoles(roles)
        await chats.newChat()
        XCTAssertNil(chats.problem)
        XCTAssertEqual(chats.chat.roles.selected, .analyst)
        let draftID = chats.activeID

        roles = chats.chat.roles
        roles.selected = .companion
        try chats.chat.applyRoles(roles)
        await chats.newChat()
        XCTAssertEqual(chats.chat.roles.selected, .analyst)

        try chats.chat.applyRoles(roles)
        chats.chat.draft = "Неотправленная реплика"
        await chats.select(savedID)
        XCTAssertEqual(chats.chat.roles.selected, .translator)
        await chats.select(draftID)
        XCTAssertEqual(chats.chat.draft, "Неотправленная реплика")
        XCTAssertEqual(chats.chat.roles.selected, .companion)

        await chats.select(savedID)
        let restored = await files.load()
        XCTAssertEqual(restored.activeID, savedID)
        XCTAssertEqual(restored.chat.roles.selected, .translator)
        XCTAssertEqual(restored.chat.roles.defaultRole, .analyst)
        XCTAssertEqual(restored.chat.roles[.translator], translationPrompt)

        var reset = restored.chat.roles
        reset[.translator] = ChatRole.translator.prompt
        try restored.chat.applyRoles(reset)
        await restored.removeAll()
        XCTAssertNil(restored.problem)
        XCTAssertTrue(restored.conversations.isEmpty)
        XCTAssertEqual(restored.chat.roles.selected, .analyst)
        XCTAssertEqual(restored.chat.roles[.translator], ChatRole.translator.prompt)
    }

    @MainActor func testStoredPhotoInDraftRebindsOnlyWhenItsOwnChatReturns() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        try await files.seed("Снимок")
        let chats = await files.load()
        let first = chats.activeID
        let question = try XCTUnwrap(chats.chat.items.first)
        let old = try XCTUnwrap(question.attachments.first)
        XCTAssertFalse(old.hasInlineJPEG)
        XCTAssertEqual(old.availableJPEG, files.jpeg)
        chats.chat.restoreDraft(from: question)
        chats.chat.chooseSkill("qr")
        await chats.newChat()
        XCTAssertNil(old.availableJPEG)
        XCTAssertTrue(chats.chat.attachments.isEmpty)
        await chats.select(first)
        let restored = try XCTUnwrap(chats.chat.attachments.first)
        XCTAssertEqual(restored.id, old.id)
        XCTAssertEqual(restored.qrOnly, true)
        XCTAssertFalse(restored.hasInlineJPEG)
        XCTAssertEqual(restored.availableJPEG, files.jpeg)
        XCTAssertNil(old.availableJPEG)
        XCTAssertTrue(restored.photos === chats.chat.items.first?.attachments.first?.photos)
        XCTAssertTrue(ChatItem(user: true, text: "", attachments: [restored]).turn(vision: true).images.isEmpty)
    }

    @MainActor func testScanDraftSurvivesChatSwitchWhenQRIsUnavailable() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let chats = await files.load()
        let first = chats.activeID
        let photo = Attachment(name: "scan.jpg", text: "", jpeg: files.jpeg)
        let note = Attachment(name: "note.txt", text: "Текст заметки")
        chats.chat.chooseSkill("qr")
        chats.chat.addAttachments([photo, note])
        await chats.newChat()
        chats.chat.addAttachments([photo])
        XCTAssertNil(chats.chat.attachments.first?.qrOnly)

        // The fixture has no bundled skills, so restoration cannot re-pin QR.
        await chats.select(first)
        XCTAssertNil(chats.chat.selectedSkill)
        XCTAssertEqual(chats.chat.attachments.map(\.id), [photo.id, note.id])
        XCTAssertEqual(chats.chat.attachments.first?.qrOnly, true)
        XCTAssertNil(chats.chat.attachments.last?.qrOnly)
        XCTAssertTrue(chats.chat.canResetToolChoice)
        chats.chat.chooseSkill(nil)
        XCTAssertNil(chats.chat.attachments.first?.qrOnly)
        XCTAssertFalse(chats.chat.canResetToolChoice)
    }

    @MainActor func testComposerToolChoiceReplacesSkillAndResetsWhenDisabled() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let chats = await files.load()
        let chat = chats.chat
        chat.chooseSkill("qr")
        XCTAssertTrue(chat.canResetToolChoice)
        chat.chooseSkill(nil, group: .web)
        XCTAssertNil(chat.selectedSkill)
        XCTAssertEqual(chat.selectedGroup, .web)
        XCTAssertTrue(chat.canResetToolChoice)
        chat.toolsEnabled = false
        XCTAssertNil(chat.selectedGroup)
        XCTAssertFalse(chat.canResetToolChoice)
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

    @MainActor func testArchiveConflictRestoresBothChatsAcrossSwitchesRestartAndRemoval() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let active = PhoneConversation(id: UUID(), title: "Текущий чат", modified: .now)
        let duplicate = PhoneConversation(id: active.id, title: "Другой чат с тем же ID", modified: .now)
        let healthy = PhoneConversation(id: UUID(), title: "Исправный архив", modified: .now)
        let first = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let second = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        try await files.seed("Содержимое дубликата")
        let duplicateFolder = try files.archiveActive(slot: first, header: duplicate)
        let duplicatePayload = try files.historyPayload(in: duplicateFolder)
        try await files.seed("Содержимое архива")
        _ = try files.archiveActive(slot: second, header: healthy)
        try await files.seed("Содержимое текущего чата")
        try PropertyListEncoder().encode(active).write(to: files.active.appending(path: "Title.plist"))

        let chats = await files.load()
        XCTAssertEqual(Set(chats.conversations.map(\.id)), [active.id, first, healthy.id])
        XCTAssertTrue(chats.problem?.contains("показаны отдельными записями") == true)
        let duplicateTitle = duplicateFolder.appending(path: "Title.plist")
        XCTAssertEqual(try PropertyListDecoder().decode(PhoneConversation.self, from: Data(contentsOf: duplicateTitle)), duplicate)
        XCTAssertEqual(try files.historyPayload(in: duplicateFolder), duplicatePayload)
        await chats.select(first)
        XCTAssertEqual(chats.activeID, first)
        XCTAssertEqual(chats.chat.items.first?.text, "Содержимое дубликата")
        XCTAssertEqual(chats.chat.items.first?.attachments.first?.jpeg, files.jpeg)
        XCTAssertEqual(try files.historyPayload(in: files.active), duplicatePayload)

        let restarted = await files.load()
        XCTAssertEqual(restarted.activeID, first)
        XCTAssertEqual(Set(restarted.conversations.map(\.id)), [active.id, first, healthy.id])
        XCTAssertNil(restarted.problem)
        await restarted.select(healthy.id)
        XCTAssertEqual(restarted.chat.items.first?.text, "Содержимое архива")
        let afterRemoval = await files.load()
        XCTAssertEqual(afterRemoval.activeID, healthy.id)
        await afterRemoval.remove(first)
        XCTAssertEqual(Set(afterRemoval.conversations.map(\.id)), [active.id, healthy.id])
        await afterRemoval.select(active.id)
        XCTAssertEqual(afterRemoval.chat.items.first?.text, "Содержимое текущего чата")
        XCTAssertEqual(try files.archiveSlots().count, 1)
    }

    @MainActor func testArchiveConflictDoesNotUseSlotIDBelongingToAnotherChat() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let first = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let second = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        let active = PhoneConversation(id: UUID(), title: "Текущий чат", modified: .now)
        let duplicate = PhoneConversation(id: active.id, title: "Дубликат", modified: .now)
        let healthy = PhoneConversation(id: first, title: "Исправный архив", modified: .now)
        try await files.seed("Содержимое дубликата")
        _ = try files.archiveActive(slot: first, header: duplicate)
        try await files.seed("Содержимое архива")
        _ = try files.archiveActive(slot: second, header: healthy)
        try await files.seed("Содержимое текущего чата")
        try PropertyListEncoder().encode(active).write(to: files.active.appending(path: "Title.plist"))

        let chats = await files.load()
        let recoveredID = try XCTUnwrap(chats.conversations.first { $0.title == duplicate.title }?.id)
        XCTAssertEqual(Set(chats.conversations.map(\.id)).count, 3)
        XCTAssertNotEqual(recoveredID, healthy.id)
        await chats.select(healthy.id)
        XCTAssertEqual(chats.chat.items.first?.text, "Содержимое архива")
        await chats.select(recoveredID)
        XCTAssertEqual(chats.chat.items.first?.text, "Содержимое дубликата")
        let restarted = await files.load()
        XCTAssertEqual(restarted.activeID, recoveredID)
        XCTAssertEqual(Set(restarted.conversations.map(\.id)), [recoveredID, active.id, healthy.id])
    }

    @MainActor func testDamagedArchiveEntriesDoNotHideReadableHistory() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let damaged = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let untitled = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        let healthy = PhoneConversation(id: UUID(), title: "Исправный архив", modified: .now)
        let last = try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-000000000003"))
        try await files.seed("Чат с повреждённым названием")
        let untitledFolder = try files.archiveActive(slot: untitled)
        let titleFile = untitledFolder.appending(path: "Title.plist")
        let damagedTitle = Data([1, 2, 3])
        try damagedTitle.write(to: titleFile)
        let damagedSlot = files.archive.appending(path: damaged.uuidString)
        try Data([4, 5, 6]).write(to: damagedSlot)
        try await files.seed("Исправная переписка")
        _ = try files.archiveActive(slot: last, header: healthy)

        let chats = await files.load()
        XCTAssertEqual(Set(chats.conversations.map(\.id)), [untitled, healthy.id])
        XCTAssertEqual(chats.conversations.first { $0.id == untitled }?.title, "Сохранённый чат")
        XCTAssertTrue(chats.problem?.contains("недоступных папок") == true)
        XCTAssertTrue(chats.problem?.contains("Не удалось прочитать названия") == true)
        XCTAssertEqual(try Data(contentsOf: titleFile), damagedTitle)
        await chats.select(healthy.id)
        XCTAssertEqual(chats.chat.items.first?.text, "Исправная переписка")
        await chats.select(untitled)
        XCTAssertEqual(chats.chat.items.first?.text, "Чат с повреждённым названием")
        XCTAssertEqual(chats.chat.items.first?.attachments.first?.jpeg, files.jpeg)
        XCTAssertEqual(try Data(contentsOf: files.active.appending(path: "Title.plist")), damagedTitle)
        XCTAssertEqual(try Data(contentsOf: damagedSlot), Data([4, 5, 6]))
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
