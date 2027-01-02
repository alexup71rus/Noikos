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

    func prepare(engine: any ChatInference = OnDeviceEngine()) -> PhoneChats {
        let catalog = ModelCatalog(defaults: defaults, directory: root.appending(path: "Models"),
                                   temporaryDirectory: root, cachesDirectory: root,
                                   credential: .init(read: { _ in nil }, write: { _, _ in XCTFail("Unexpected key write") }))
        let skills = SkillLibrary(directory: root.appending(path: "Skills"), bundledDirectory: nil, defaults: defaults)
        let archives = KiwixStore(directory: root.appending(path: "Kiwix"), defaults: defaults)
        let hub = ToolHub(defaults: defaults, kiwix: archives, hasSecret: { _ in false })
        return PhoneChats(catalog: catalog, skills: skills, hub: hub, engine: engine, directory: root,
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

private actor ScrollReply: ChatInference {
    let first: String
    let second: String?
    let finishDelay: Duration?

    init(first: String, second: String?, finishDelay: Duration?) {
        self.first = first
        self.second = second
        self.finishDelay = finishDelay
    }

    func unload() {}

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        onText(first)
        if let second {
            try await Task.sleep(for: .milliseconds(300))
            onText(second)
        }
        if let finishDelay { try await Task.sleep(for: finishDelay) }
        return Reply(text: first + (second ?? ""))
    }
}

private actor PausedChatSwitch: ChatInference {
    let resetting = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    let resumeReset = AsyncStream<Void>.makeStream()

    func resetConversation() async {
        resetting.continuation.yield()
        for await _ in resumeReset.stream { break }
    }

    func unload() {}

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        XCTFail("Opening and restoring a chat must not generate a reply")
        return Reply(text: "")
    }
}

@MainActor
private final class StreamedTable: ObservableObject {
    @Published var text: String
    @Published var streaming = true

    init(_ text: String) { self.text = text }
}

private struct MountedTable: View {
    @ObservedObject var table: StreamedTable

    var body: some View {
        ScrollView {
            RichMessage(source: table.text, streaming: table.streaming)
        }
        .frame(height: 360)
    }
}

final class PhoneChatsTests: XCTestCase {
    @MainActor func testStreamedMarkdownTableMatchesCompletedLayout() async throws {
        let headings = (1...6).map { "Column \($0)" }
        let tableRows = (1...180).map { row in
            headings.indices.map { column in "**\(row).\(column + 1)** `x|y`" }
        }
        func line(_ cells: [String]) -> String { "| " + cells.joined(separator: " | ") + " |\n" }

        let heading = line(headings) + line(headings.map { _ in "---" })
        let initialCount = 36
        let table = StreamedTable(heading + tableRows.prefix(initialCount).map(line).joined())
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: MountedTable(table: table))
        window.rootViewController = host
        defer { window.isHidden = true; window.rootViewController = nil }
        window.isHidden = false
        let ready = ContinuousClock.now + .seconds(4)
        while transcript(in: host.view) == nil && ContinuousClock.now < ready {
            try await Task.sleep(for: .milliseconds(50))
        }
        let scroll = try XCTUnwrap(transcript(in: host.view))
        let initialHeight = scroll.contentSize.height

        let sampler = Task { @MainActor in
            var intervals: [Duration] = []
            var previous = ContinuousClock.now
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { break }
                let now = ContinuousClock.now
                intervals.append(previous.duration(to: now))
                previous = now
            }
            return intervals
        }
        defer { sampler.cancel() }
        let start = ContinuousClock.now
        for index in stride(from: initialCount, to: tableRows.count, by: 3) {
            table.text += tableRows[index..<min(index + 3, tableRows.count)].map(line).joined()
            try await Task.sleep(for: .milliseconds(80))
        }
        sampler.cancel()
        let intervals = await sampler.value.sorted()
        let longest = intervals.last ?? .zero
        let p95 = intervals.isEmpty ? .zero : intervals[(intervals.count - 1) * 95 / 100]
        print("Streamed Markdown table (180 rows × 6 columns): \(start.duration(to: .now)), " +
              "main actor sample interval p95 \(p95), max \(longest), \(intervals.count) samples")

        XCTAssertEqual(MarkdownBlock.parse(table.text), [.table(headings, headings.map { _ in .leading }, tableRows)])
        // Measure the completed table in the same viewport and Dynamic Type as
        // the streaming one. A detached view has different fonts and row sizing.
        let completed = StreamedTable(table.text)
        completed.streaming = false
        let reference = UIHostingController(rootView: MountedTable(table: completed))
        let referenceWindow = UIWindow(windowScene: scene)
        referenceWindow.rootViewController = reference
        referenceWindow.isHidden = false
        defer { referenceWindow.isHidden = true; referenceWindow.rootViewController = nil }
        let readyAt = ContinuousClock.now + .seconds(4)
        while transcript(in: reference.view) == nil && ContinuousClock.now < readyAt {
            try await Task.sleep(for: .milliseconds(50))
        }
        let referenceScroll = try XCTUnwrap(transcript(in: reference.view))
        XCTAssertEqual(scroll.bounds.width, referenceScroll.bounds.width, accuracy: 1)
        let expectedHeight = referenceScroll.contentSize.height
        XCTAssertGreaterThan(expectedHeight, initialHeight)
        func waitForFullTable() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while abs(scroll.contentSize.height - expectedHeight) > 2 && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertEqual(scroll.contentSize.height, expectedHeight, accuracy: 2)
        }
        try await waitForFullTable()
        table.streaming = false
        try await Task.sleep(for: .milliseconds(100))
        try await waitForFullTable()
    }

    @MainActor func testInstantLargeFirstChunkShowsStartOfReply() async throws {
        try await checkReplyPosition(firstChunkIsLong: true)
    }

    @MainActor func testInstantLargeFirstChunkShowsStartAfterLongHistory() async throws {
        try await checkReplyPosition(firstChunkIsLong: true, withHistory: true)
    }

    @MainActor func testLargeFirstChunkStaysAtStartAfterMarkdownFinishes() async throws {
        try await checkReplyPosition(firstChunkIsLong: true, growsAfterFirst: true, finishDelay: .seconds(2))
    }

    @MainActor func testShortFirstChunkKeepsFollowingNewText() async throws {
        try await checkReplyPosition(firstChunkIsLong: false)
    }

    @MainActor private func checkReplyPosition(firstChunkIsLong: Bool, growsAfterFirst: Bool = false,
                                               finishDelay: Duration? = nil, withHistory: Bool = false) async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let model = ModelFile(title: "Test", repo: "fixture/scroll", file: "test.litertlm", size: 8,
                              sha256: String(repeating: "a", count: 64), family: .gemma4)
        let models = files.root.appending(path: "Models")
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try model.weight.format.header.write(to: model.weight.localURL(in: models))
        files.defaults.set(try JSONEncoder().encode([model]), forKey: "modelIndex")
        files.defaults.set(model.id, forKey: "selectedModel")
        files.defaults.set(false, forKey: "chat.tools")

        let long = (1...35).map { part in
            "### Раздел \(part)\n\n" + String(repeating: "Абзац с разметкой **текста** и переносами. ", count: 5)
        }.joined(separator: "\n\n")
        let first = firstChunkIsLong ? long : "Короткое вступление.\n\n"
        let second = firstChunkIsLong ? (growsAfterFirst ? "\n\n" + long : nil) : long
        let inference = ScrollReply(first: first, second: second, finishDelay: finishDelay)
        let fixture = files.prepare().chat
        let store = ChatStore(directory: files.active)
        if withHistory {
            let history = (1...35).flatMap { i in
                [ChatItem(user: true, text: "Вопрос \(i)"), ChatItem(user: false, text: "Короткий ответ \(i)")]
            }
            let snapshot = ChatSnapshot(items: history, contextStart: 0, currentScope: "local",
                                        memory: .init(), usage: 1200, generating: false)
            try await withCheckedThrowingContinuation { (completion: CheckedContinuation<Void, Error>) in
                store.save(snapshot, changedFrom: 0) { completion.resume(with: $0) }
            }
        }
        let chat = ChatSession(catalog: fixture.catalog, skills: fixture.skills, hub: fixture.hub,
                               engine: inference, defaults: files.defaults, store: withHistory ? store : nil,
                               studioAdapterDirectory: files.root.appending(path: "Adapters"))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: ChatView(chat: chat, catalog: chat.catalog,
                                                         showingChats: .constant(false), reading: .constant(false)))
        window.rootViewController = host
        defer { window.isHidden = true; window.rootViewController = nil }
        window.isHidden = false
        try await Task.sleep(for: .milliseconds(100))

        if withHistory { try await waitForLatestMessage(in: host.view) }
        chat.draft = "Покажи начало ответа"
        chat.send()
        let deadline = ContinuousClock.now + .seconds(5)
        if finishDelay != nil {
            try await waitForReplyStart(in: host.view, text: withHistory ? first : nil)
            XCTAssertTrue(chat.busy)
        }
        while chat.busy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(chat.busy)
        XCTAssertNil(chat.error)
        XCTAssertEqual(chat.items.last?.text, first + (second ?? ""))
        if firstChunkIsLong {
            try await waitForReplyStart(in: host.view, text: withHistory ? first : nil)
        } else {
            try await waitForLatestMessage(in: host.view)
        }
    }

    @MainActor private func waitForReplyStart(in view: UIView, text: String?) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        // Compare from the bottom so this check is independent of the number
        // of older pages currently materialized by the transcript.
        let measured = text.map { source in
            UIHostingController(rootView: RichMessage(source: source).padding(.horizontal, 16))
                .sizeThatFits(in: CGSize(width: view.bounds.width, height: .greatestFiniteMagnitude)).height
        }
        var settled = 0
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
            guard let scroll = transcript(in: view) else { settled = 0; continue }
            let top = scroll.contentOffset.y + scroll.adjustedContentInset.top
            let visible: Bool
            if let measured {
                let firstLine = scroll.contentSize.height - measured - 18 - top
                visible = firstLine >= -3 && firstLine < scroll.bounds.height / 3
            } else {
                // In a fresh chat the only preceding row is one short prompt.
                visible = top >= -3 && top < scroll.bounds.height / 3
            }
            settled = visible ? settled + 1 : 0
            if settled == 3 { return }
        }
        XCTFail("The start of the large reply was not visible.")
    }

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
        // Simulate the smaller reading viewport above the keyboard. There
        // used to be a layout loop on mixed-height messages on the SE.
        let originalHeight = try XCTUnwrap(transcript(in: host.view)).bounds.height
        for inset: CGFloat in [240, 0, 265, 0] {
            host.additionalSafeAreaInsets.bottom = inset
            window.layoutIfNeeded()
            try await waitForLatestMessage(in: host.view)
            let current = try XCTUnwrap(transcript(in: host.view))
            XCTAssertEqual(originalHeight - current.bounds.height, inset, accuracy: 3)
        }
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
        let metrics = transcript(in: view).map { "offset=\($0.contentOffset.y), viewport=\($0.bounds.height), height=\($0.contentSize.height)" }
        XCTFail("The reopened transcript did not settle on the most recent reply. \(metrics ?? "No tall transcript found")")
    }

    @MainActor private func transcript(in view: UIView) -> UIScrollView? {
        if let scroll = view as? UIScrollView, scroll.contentSize.height > scroll.bounds.height * 2 { return scroll }
        for child in view.subviews {
            if let scroll = transcript(in: child) { return scroll }
        }
        return nil
    }

    func testContextGaugeDoesNotReportFullBeforeTheLastToken() {
        func label(_ tokens: Int) -> String {
            ContextUsage(tokens: tokens, limit: 8192).percentage
        }
        XCTAssertEqual(label(0), "0%")
        XCTAssertEqual(label(1), "<1%")
        XCTAssertEqual(label(4670), "57%")
        XCTAssertEqual(label(2700), "33%")
        XCTAssertEqual(label(8191), "99%")
        XCTAssertEqual(label(8192), "100%")
        XCTAssertEqual(label(8193), "100%")
        XCTAssertEqual(ContextUsage(tokens: 1, limit: 0).fraction, 0)
    }

    func testContextDetailsUseTheActiveWindowAndDoNotShowNegativeFreeSpace() {
        let usage = ContextUsage(tokens: 1332, limit: 8192)
        XCTAssertEqual(usage.percentage, "16%")
        XCTAssertEqual(usage.remaining, 6860)
        XCTAssertEqual(usage.compressionThreshold, "80%")
        XCTAssertEqual(ContextUsage(tokens: 6710, limit: 4096).remaining, 0)
        XCTAssertEqual(ContextUsage(tokens: 0, limit: 65536).remaining, 65536)
    }

    @MainActor func testFolderAloneSurvivesNavigationAsADraft() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let chats = await files.load()
        let id = chats.activeID
        chats.chat.selectFolder(.local)
        await chats.newChat()
        XCTAssertNil(chats.chat.chatFolder)
        XCTAssertTrue(chats.conversations.contains { $0.id == id && $0.title.contains(DocumentSource.local.displayName) })
        await chats.select(id)
        XCTAssertEqual(chats.chat.chatFolder?.id, DocumentSource.localID)
        chats.chat.updateFolder(nil)
        await chats.newChat()
        XCTAssertFalse(chats.conversations.contains { $0.id == id })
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
        XCTAssertEqual(chats.chat.contextUsage?.percentage, "7%")
        chats.chat.settings.contextLimit = 8192
        XCTAssertEqual(chats.chat.contextUsage?.percentage, "3%")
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

    @MainActor func testDefaultRoleFollowsAnUntouchedDraftAndRespectsItsOwnChoice() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let chats = await files.load()
        let chat = chats.chat
        var roles = chat.roles
        roles.defaultRole = .analyst
        try chat.applyRoles(roles)
        XCTAssertEqual(chat.roles.selected, .analyst)
        chat.selectDraftRole(.translator)
        roles = chat.roles
        roles.defaultRole = .companion
        try chat.applyRoles(roles)
        XCTAssertEqual(chat.roles.selected, .translator)
        XCTAssertEqual(chat.rolePrompt, ChatRole.translator.prompt)
        XCTAssertEqual(ChatRoles(defaults: files.defaults).selected, .companion)
        await chats.newChat()
        XCTAssertEqual(chats.chat.roles.selected, .companion)
    }

    @MainActor func testSyncedRolesMigratePromptsAndPersistNamesAndSelection() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        files.defaults.set("translator", forKey: "roles.default")
        files.defaults.set(["analyst": "Сравни цены."], forKey: "roles.prompts")
        let chats = await files.load()
        let chat = chats.chat
        let baseline = chat.roles
        XCTAssertEqual(baseline.selected, .translator)
        XCTAssertEqual(baseline[.analyst], "Сравни цены.")
        XCTAssertEqual(baseline.unmodifiedIDs, ["default", "assistant", "translator", "companion"])

        let custom = SyncedRole(id: UUID().uuidString.lowercased(), name: "Каталог", instructions: "Перечисли результаты.")
        let desktop = SyncedRole(id: "editor", name: "Редактор", instructions: "Исправь ошибки.")
        let role = try XCTUnwrap(ChatRole(rawValue: custom.id))
        var incoming = baseline.syncEntries + [custom, desktop]
        let index = try XCTUnwrap(incoming.firstIndex { $0.id == "translator" })
        incoming[index].name = "Переводчик с Mac"
        var synced = baseline
        try synced.mergeSynced(incoming, defaultID: custom.id)
        XCTAssertEqual(chat.roles, baseline)
        XCTAssertEqual(ChatRoles(defaults: files.defaults), baseline)
        try chat.applyRoles(synced)
        XCTAssertEqual(chat.roles.selected, role)
        XCTAssertEqual(chat.roleTitle, custom.name)
        XCTAssertEqual(chat.rolePrompt, custom.instructions)

        chat.selectDraftRole(role)
        synced = chat.roles
        try synced.mergeSynced(incoming, defaultID: desktop.id)
        try chat.applyRoles(synced)
        XCTAssertEqual(chat.draftRoleOverride, role)
        XCTAssertEqual(chat.roleTitle, custom.name)
        var edited = chat.roles
        edited[role] = "   Сгруппируй результаты.   "
        try chat.applyRoles(edited)
        XCTAssertEqual(chat.rolePrompt, "Сгруппируй результаты.")
        await chats.newChat()
        XCTAssertEqual(chat.roleTitle, desktop.name)
        XCTAssertNil(chat.draftRoleOverride)

        let reopened = await files.load()
        XCTAssertEqual(reopened.chat.roles.defaultID, desktop.id)
        XCTAssertEqual(reopened.chat.roleTitle, desktop.name)
        XCTAssertEqual(reopened.chat.roles[role], "Сгруппируй результаты.")
        XCTAssertEqual(reopened.chat.roles.title(for: .translator), "Переводчик с Mac")
        XCTAssertEqual(reopened.chat.roles[.analyst], "Сравни цены.")
        XCTAssertEqual(reopened.chat.roles.unmodifiedIDs, ["default", "assistant", "companion"])
    }

    @MainActor func testSyncedRoleCatalogRejectsImplicitDeletionAndInvalidRecords() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let chats = await files.load()
        var baseline = chats.chat.roles
        let extra = SyncedRole(id: "0A000000-0000-4000-8000-000000000001", name: "Каталог", instructions: "Перечисли результаты.")
        try baseline.mergeSynced(baseline.syncEntries + [extra], defaultID: extra.id)
        try chats.chat.applyRoles(baseline)
        let entries = baseline.syncEntries
        let repeatedName = SyncedRole(id: UUID().uuidString, name: extra.name.lowercased(), instructions: extra.instructions)
        let repeatedUUID = SyncedRole(id: extra.id.lowercased(), name: "Поиск", instructions: extra.instructions)
        let invalidID = SyncedRole(id: "EDITOR", name: "Редактор", instructions: extra.instructions)
        let invalidPrompt = SyncedRole(id: "tutor", name: "Учитель", instructions: " ")

        for (incoming, defaultID) in [
            (entries.filter { $0.id != extra.id }, "default"),
            (entries + [extra], "default"),
            (entries + [repeatedName], "default"),
            (entries + [repeatedUUID], "default"),
            (entries + [invalidID], "default"),
            (entries + [invalidPrompt], "default"),
            (entries, "developer"),
        ] {
            var draft = baseline
            XCTAssertThrowsError(try draft.mergeSynced(incoming, defaultID: defaultID))
            XCTAssertEqual(draft, baseline)
        }
        XCTAssertEqual(ChatRoles(defaults: files.defaults), baseline)
    }

    @MainActor func testOpenRoleEditorCannotReplaceMoreRecentSync() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let chats = await files.load()
        let chat = chats.chat
        let before = chat.roles
        var opened = before
        opened[.assistant] = "Из редактора."
        let incoming = SyncedRole(id: "developer", name: "Разработчик", instructions: "Проверь код.")
        var synced = before
        try synced.mergeSynced(before.syncEntries + [incoming], defaultID: incoming.id)
        try chat.applyRoles(synced)

        XCTAssertFalse(try chat.applyRoleEdits(opened, replacing: before))
        XCTAssertEqual(chat.roles, synced)
        XCTAssertEqual(ChatRoles(defaults: files.defaults), synced)
        var fresh = chat.roles
        let role = try XCTUnwrap(ChatRole(rawValue: incoming.id))
        fresh[role] = "Исправь ошибку."
        XCTAssertTrue(try chat.applyRoleEdits(fresh, replacing: synced))
        XCTAssertEqual(chat.rolePrompt, "Исправь ошибку.")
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

    @MainActor func testFemaleAssistantIsEditableAndOnlyAppliesToNewChats() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        try await files.seed("Начатый разговор")
        let chats = await files.load()
        let previous = chats.activeID
        let prompt = "Отвечай кратко и тепло."
        var roles = chats.chat.roles
        XCTAssertEqual(roles.defaultRole, .assistant)
        roles.defaultRole = .femaleAssistant
        roles[.femaleAssistant] = prompt
        try chats.chat.applyRoles(roles)
        XCTAssertEqual(chats.chat.roles.selected, .assistant)
        let reopened = await files.load()
        XCTAssertEqual(reopened.chat.roles.defaultRole, .femaleAssistant)
        XCTAssertEqual(reopened.chat.roles.selected, .assistant)
        await reopened.newChat()
        XCTAssertEqual(reopened.chat.roles.selected.title, "Помощница")
        XCTAssertEqual(reopened.chat.rolePrompt, prompt)
        await reopened.select(previous)
        XCTAssertEqual(reopened.chat.rolePrompt, ChatRole.assistant.prompt)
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
        XCTAssertEqual(chats.chat.roles.selected, .assistant)
        await chats.select(draftID)
        XCTAssertEqual(chats.chat.draft, "Неотправленная реплика")
        XCTAssertEqual(chats.chat.roles.selected, .companion)

        await chats.select(savedID)
        let restored = await files.load()
        XCTAssertEqual(restored.activeID, savedID)
        XCTAssertEqual(restored.chat.roles.selected, .assistant)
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
        chats.chat.chooseSkill(nil)
        XCTAssertNil(chats.chat.attachments.first?.qrOnly)
    }

    @MainActor func testComposerToolChoiceReplacesSkillAndResetsWhenDisabled() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let chats = await files.load()
        let chat = chats.chat
        chat.chooseSkill("qr")
        chat.chooseSkill(nil, group: .web)
        XCTAssertNil(chat.selectedSkill)
        XCTAssertEqual(chat.selectedGroup, .web)
        chat.toolsEnabled = false
        XCTAssertNil(chat.selectedGroup)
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

    @MainActor func testUntitledArchiveKeepsItsIdentityIfSwitchStopsBeforeActivation() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let archivedID = UUID()
        try await files.seed("Архивная переписка без заголовка")
        let slot = try files.archiveActive(slot: archivedID)
        let archivePayload = try files.historyPayload(in: slot)
        try await files.seed("Исходная переписка")
        let activePayload = try files.historyPayload(in: files.active)
        let engine = PausedChatSwitch()
        let chats = files.prepare(engine: engine)
        await chats.loadInitialHistory()
        let outgoingID = chats.activeID

        let switching = Task {
            await chats.select(archivedID)
            engine.resetting.continuation.finish()
        }
        var resets = engine.resetting.stream.makeAsyncIterator()
        let reachedReset: Void? = await resets.next()
        XCTAssertNotNil(reachedReset)
        if reachedReset != nil {
            // The folders have moved, but the outgoing ID is still the active selection.
            XCTAssertEqual(chats.activeID, outgoingID)
            let reopened = await files.load()
            XCTAssertEqual(reopened.activeID, archivedID)
            XCTAssertEqual(Set(reopened.conversations.map(\.id)), [archivedID, outgoingID])
            XCTAssertEqual(reopened.chat.items.first?.text, "Архивная переписка без заголовка")
            XCTAssertEqual(try files.historyPayload(in: files.active), archivePayload)
            XCTAssertEqual(try files.historyPayload(in: slot), activePayload)
        }
        engine.resumeReset.continuation.finish()
        await switching.value
    }

    @MainActor func testTitleOnlyCurrentDirectoryDoesNotBlockOpeningArchive() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let archive = PhoneConversation(id: UUID(), title: "Сохранённый чат", modified: .now)
        try await files.seed("Сохранённая переписка")
        let slot = try files.archiveActive(slot: UUID(), header: archive)
        let payload = try files.historyPayload(in: slot)
        let empty = PhoneConversation(id: UUID(), title: "Пустой чат", modified: .now)
        try FileManager.default.createDirectory(at: files.active, withIntermediateDirectories: false)
        try PropertyListEncoder().encode(empty).write(to: files.active.appending(path: "Title.plist"))

        let chats = await files.load()
        XCTAssertTrue(chats.chat.items.isEmpty)
        XCTAssertFalse(chats.chat.hasUnavailableHistory)
        XCTAssertEqual(chats.conversations.map(\.id), [archive.id])
        await chats.select(archive.id)

        XCTAssertNil(chats.problem)
        XCTAssertEqual(chats.activeID, archive.id)
        XCTAssertEqual(chats.chat.items.first?.text, "Сохранённая переписка")
        XCTAssertEqual(try files.historyPayload(in: files.active), payload)
        XCTAssertTrue(try files.archiveSlots().isEmpty)
    }

    @MainActor func testRetainedDamagedTitleDoesNotBecomeAnEmptyArchivedChat() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let archive = PhoneConversation(id: UUID(), title: "Сохранённый чат", modified: .now)
        try await files.seed("Сохранённая переписка")
        let slot = try files.archiveActive(slot: UUID(), header: archive)
        let title = Data([1, 2, 3])
        let manager = FileManager.default
        try manager.createDirectory(at: files.active, withIntermediateDirectories: false)
        try title.write(to: files.active.appending(path: "Title.plist"))

        let chats = await files.load()
        await chats.select(archive.id)
        XCTAssertNil(chats.problem)
        XCTAssertEqual(chats.activeID, archive.id)
        XCTAssertEqual(chats.chat.items.first?.text, "Сохранённая переписка")
        XCTAssertEqual(try Data(contentsOf: slot.appending(path: "Title.plist")), title)

        let reopened = await files.load()
        XCTAssertEqual(reopened.conversations.map(\.id), [archive.id])
        XCTAssertNil(reopened.problem)
    }

    @MainActor func testDirectoryAtTitlePathDoesNotTrapReadableChatOrLoseItsFiles() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let manager = FileManager.default
        let archive = PhoneConversation(id: UUID(), title: "Другой чат", modified: .now)
        try await files.seed("Текст другого чата")
        let slot = try files.archiveActive(slot: UUID(), header: archive)
        let archivePayload = try files.historyPayload(in: slot)
        try await files.seed("Текст текущего чата")
        let activePayload = try files.historyPayload(in: files.active)
        let brokenTitle = files.active.appending(path: "Title.plist", directoryHint: .isDirectory)
        try manager.createDirectory(at: brokenTitle, withIntermediateDirectories: false)
        let marker = "unrelated.txt"
        let markerContents = Data("Отдельный файл".utf8)
        try markerContents.write(to: brokenTitle.appending(path: marker))

        func checkMarker(in directory: URL) throws {
            let children = try XCTUnwrap(manager.enumerator(at: directory, includingPropertiesForKeys: nil))
            let matching = children.compactMap { $0 as? URL }.filter { $0.lastPathComponent == marker }
            XCTAssertEqual(matching.count, 1)
            XCTAssertEqual(try Data(contentsOf: XCTUnwrap(matching.first)), markerContents)
        }

        let chats = await files.load()
        let currentID = chats.activeID
        XCTAssertEqual(chats.chat.items.first?.text, "Текст текущего чата")
        await chats.select(archive.id)

        XCTAssertNil(chats.problem)
        XCTAssertEqual(chats.activeID, archive.id)
        XCTAssertEqual(chats.chat.items.first?.text, "Текст другого чата")
        XCTAssertEqual(try files.historyPayload(in: files.active), archivePayload)
        let archivedCurrent = try XCTUnwrap(try files.archiveSlots().first)
        XCTAssertEqual(try files.historyPayload(in: archivedCurrent), activePayload)
        try checkMarker(in: archivedCurrent)

        await chats.select(currentID)
        XCTAssertNil(chats.problem)
        XCTAssertEqual(chats.activeID, currentID)
        XCTAssertEqual(chats.chat.items.first?.text, "Текст текущего чата")
        XCTAssertEqual(try files.historyPayload(in: files.active), activePayload)
        try checkMarker(in: files.active)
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
        let repaired = try PropertyListDecoder().decode(PhoneConversation.self, from: Data(contentsOf: files.active.appending(path: "Title.plist")))
        XCTAssertEqual(repaired.id, untitled)
        let backups = try FileManager.default.contentsOfDirectory(at: files.active, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("Title.backup-") }
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(backups.first)), damagedTitle)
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

extension PhoneChatsTests {
    @MainActor
    func testCableProfileRequiresFreshRequestAndAppliesOnlySelectedSection() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let chats = await files.load()
        let folder = files.root.appending(path: "Exchange", directoryHint: .isDirectory)
        let inbox = ProfileInbox(folder: folder)
        var id = UUID()
        func file(_ suffix: String) -> URL { folder.appendingPathComponent(id.uuidString + "." + suffix) }
        func signal(_ command: String) throws { try Data([1]).write(to: file(command), options: .atomic) }
        func receive(_ suffix: String) async throws -> USBProfile.Reply {
            let url = file(suffix)
            for _ in 0..<150 where !FileManager.default.fileExists(atPath: url.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
            return try USBProfile.read(USBProfile.Reply.self, at: url)
        }
        let fact = try chats.chat.hub.saveFact(id: nil, text: "Демо")
        let added = PersonalFact(text: "С Mac")
        let data = try JSONEncoder().encode(USBProfile.memory([added, fact]))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try data.write(to: file("input"))
        try signal("apply")
        inbox.setActive(true, chats: chats)
        defer { inbox.setActive(false, chats: chats) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("input").path))
        XCTAssertEqual(chats.chat.hub.facts, [fact])
        let oldRoles = chats.chat.roles
        try signal("memory")
        guard case .snapshot(.memory(let facts)) = try await receive("reply") else { return XCTFail() }
        XCTAssertEqual(facts, [fact])
        try data.write(to: file("input"))
        try signal("apply")
        guard case .saved = try await receive("ack") else { return XCTFail() }
        XCTAssertEqual(chats.chat.hub.facts, [added, fact])
        XCTAssertEqual(chats.chat.roles, oldRoles)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("input").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("reply").path))
        try signal("finish")
        for _ in 0..<100 where FileManager.default.fileExists(atPath: file("ack").path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        id = UUID()
        try signal("roles")
        guard case .snapshot(.roles(var roles, _, _)) = try await receive("reply") else { return XCTFail() }
        let extra = SyncedRole(id: "editor", name: "Редактор", instructions: "Проверь текст.")
        roles.append(extra)
        try JSONEncoder().encode(USBProfile.roles(roles, defaultID: extra.id, stock: [])).write(to: file("input"))
        try signal("apply")
        guard case .saved = try await receive("ack") else { return XCTFail() }
        XCTAssertEqual(chats.chat.rolePrompt, extra.instructions)
        XCTAssertEqual(chats.chat.roles.defaultID, extra.id)

        let draft = NoikosReminder(title: "На iPhone")
        let localChatID = UUID()
        try chats.chat.hub.reminders.save(draft, chatID: localChatID, prepared: "Локальный текст.")
        let local = try chats.chat.hub.reminders.find(draft.id)
        var completed = local
        completed.modifiedAt = local.modifiedAt.addingTimeInterval(1)
        completed.completed = true
        var addedReminder = NoikosReminder(title: "На Mac")
        addedReminder.comment = "Пора размять ноги."
        id = UUID()
        try signal("reminders")
        guard case .snapshot(let snapshot) = try await receive("reply") else { return XCTFail() }
        XCTAssertEqual(snapshot, .reminders([local]))
        XCTAssertEqual(inbox.progress, "Сверяю напоминания…")
        let incoming = USBProfile.reminders([addedReminder, completed])
        try JSONEncoder().encode(incoming).write(to: file("input"))
        try signal("apply")
        guard case .saved = try await receive("ack") else { return XCTFail() }
        XCTAssertEqual(.reminders(try chats.chat.hub.reminders.synchronizedRecords()), incoming)
        XCTAssertEqual(chats.chat.hub.reminders.chatID(for: local.id), localChatID)
        XCTAssertNil(chats.chat.hub.reminders.chatID(for: addedReminder.id))
        XCTAssertGreaterThan(files.defaults.double(forKey: "profileSync.last.reminders"), 0)
        XCTAssertNil(inbox.progress)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("input").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("reply").path))
        let reopened = await files.load()
        XCTAssertEqual(reopened.chat.roles.defaultID, extra.id)
        XCTAssertEqual(reopened.chat.hub.facts, [added, fact])
        XCTAssertEqual(.reminders(try reopened.chat.hub.reminders.synchronizedRecords()), incoming)
        XCTAssertEqual(reopened.chat.hub.reminders.preparedLine(for: local.id), "Локальный текст.")
        XCTAssertEqual(reopened.chat.hub.reminders.preparedLine(for: addedReminder.id), "Пора размять ноги.")
    }

    @MainActor
    func testCableProfileProtectsEditsAndIgnoresUnconfirmedOrExpiredData() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let chats = await files.load()
        let folder = files.root.appending(path: "Exchange", directoryHint: .isDirectory)
        let inbox = ProfileInbox(folder: folder)
        inbox.setActive(true, chats: chats)
        defer { inbox.setActive(false, chats: chats) }
        let id = UUID()
        func file(_ suffix: String) -> URL { folder.appendingPathComponent(id.uuidString + "." + suffix) }
        try Data([1]).write(to: file("memory"))
        for _ in 0..<150 where !FileManager.default.fileExists(atPath: file("reply").path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: file("reply").path))
        let edit = try chats.chat.hub.saveFact(id: nil, text: "Изменено на телефоне")
        let stale = USBProfile.memory([PersonalFact(text: "Изменено на Mac")])
        try JSONEncoder().encode(stale).write(to: file("input"))
        try Data([1]).write(to: file("apply"))
        for _ in 0..<150 where !FileManager.default.fileExists(atPath: file("ack").path) {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .failed = try USBProfile.read(USBProfile.Reply.self, at: file("ack")) else { return XCTFail() }
        XCTAssertEqual(chats.chat.hub.facts, [edit])
        XCTAssertNoThrow(try chats.chat.hub.checkFact(edit))
        _ = try chats.chat.hub.saveFact(id: edit.id, text: "Новая версия")
        XCTAssertThrowsError(try chats.chat.hub.checkFact(edit))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("reply").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("input").path))
        inbox.setActive(false, chats: chats)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @MainActor
    func testCableReminderProfileRejectsInvalidPacketsAndProtectsLaterEdits() async throws {
        let files = try ChatLibraryFixture()
        defer { files.close() }
        let chats = await files.load()
        let reminders = chats.chat.hub.reminders
        let folder = files.root.appending(path: "Exchange", directoryHint: .isDirectory)
        let inbox = ProfileInbox(folder: folder)
        inbox.setActive(true, chats: chats)
        defer { inbox.setActive(false, chats: chats) }

        func file(_ id: UUID, _ suffix: String) -> URL {
            folder.appendingPathComponent(id.uuidString + "." + suffix)
        }
        func receive(_ id: UUID, _ suffix: String) async throws -> USBProfile.Reply {
            let url = file(id, suffix)
            for _ in 0..<150 where !FileManager.default.fileExists(atPath: url.path) {
                try await Task.sleep(for: .milliseconds(10))
            }
            return try USBProfile.read(USBProfile.Reply.self, at: url)
        }
        func transfer(_ profile: USBProfile, edit: (() throws -> Void)? = nil) async throws -> USBProfile.Reply {
            let id = UUID()
            try Data([1]).write(to: file(id, "reminders"), options: .atomic)
            guard case .snapshot(.reminders) = try await receive(id, "reply") else {
                throw NoikosError("Ожидался снимок напоминаний.")
            }
            try edit?()
            try JSONEncoder().encode(profile).write(to: file(id, "input"))
            try Data([1]).write(to: file(id, "apply"), options: .atomic)
            let result = try await receive(id, "ack")
            XCTAssertFalse(FileManager.default.fileExists(atPath: file(id, "input").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: file(id, "reply").path))
            return result
        }

        let original = NoikosReminder(title: "На iPhone", modifiedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try reminders.applySynchronized([original])
        let invalid: [USBProfile] = [.reminders([]), .reminders([original, original]), .memory([])]
        for packet in invalid {
            guard case .failed = try await transfer(packet) else { return XCTFail() }
            XCTAssertEqual(try reminders.synchronizedRecords(), [original])
        }
        let later = NoikosReminder(id: original.id, title: "Поздняя правка на iPhone",
                                   modifiedAt: original.modifiedAt.addingTimeInterval(60))
        let stale = USBProfile.reminders([original, NoikosReminder(title: "На Mac")])
        guard case .failed = try await transfer(stale, edit: {
            try reminders.applySynchronized([later])
        }) else { return XCTFail() }
        XCTAssertEqual(try reminders.synchronizedRecords(), [later])
        XCTAssertEqual(files.defaults.double(forKey: "profileSync.last.reminders"), 0)
    }
}
