import XCTest
import UIKit
@testable import Noikos

private final class PhotoReadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var files: [URL] = []
    var count: Int { lock.withLock { files.count } }

    func read(_ url: URL) throws -> Data {
        lock.withLock { files.append(url) }
        return try Data(contentsOf: url)
    }
}

final class ChatStoreTests: XCTestCase {
    func testRecentExchangesAppearBeforeCompleteHistoryInOriginalOrder() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let items = (0..<200).map { ChatItem(user: $0.isMultiple(of: 2), text: "Сообщение \($0)") }
        let store = ChatStore(directory: directory)
        let snapshot = ChatSnapshot(items: items, contextStart: 140, currentScope: "remote",
                                    memory: ContextMemory(start: 160, summary: "Итог", compressions: 1),
                                    usage: 512, generating: false)
        try await save(snapshot, to: store)
        let preview = expectation(description: "Последние шесть пар")
        let ids = items.map(\.id)
        let result = try XCTUnwrap(ChatStore(directory: directory).load { recent in
            XCTAssertEqual(recent.map(\.id), Array(ids.suffix(12)))
            preview.fulfill()
        })
        await fulfillment(of: [preview], timeout: 1)
        XCTAssertEqual(result.items.map(\.id), ids)
        XCTAssertEqual(result.contextStart, 140)
        XCTAssertEqual(result.memory.start, 160)
        XCTAssertEqual(result.memory.summary, "Итог")
        XCTAssertEqual(result.usage, 512)
    }

    private func photoData() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).jpegData(withCompressionQuality: 0.8) {
            $0.cgContext.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
    }

    func testOpeningAndCompactingLongHistoryDoesNotReadJPEGs() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = photoData()
        var items: [ChatItem] = []
        for i in 0..<100 {
            let image = Attachment(name: "frame-\(i)", text: "OCR-\(i)", jpeg: data, qrOnly: i == 98 ? true : nil, usedOCR: true)
            items += [ChatItem(user: true, text: "Страница \(i)", attachments: [image], context: "Вопрос", analyzesPhotos: true),
                      ChatItem(user: false, text: "Описание \(i)")]
        }
        let snapshot = ChatSnapshot(items: items, contextStart: 0, currentScope: "local", memory: .init(),
                                    usage: 0, generating: false)
        try await save(snapshot, to: ChatStore(directory: directory))
        let log = PhotoReadLog()
        let library = ChatPhotos(directory: directory, read: { try log.read($0) })
        let store = ChatStore(directory: directory, photoLibrary: library)
        let restored = try XCTUnwrap(store.load { recent in
            XCTAssertEqual(recent.count, 12)
            XCTAssertEqual(log.count, 0)
        })
        XCTAssertNil(restored.recoveryNotice)
        let images = restored.items.flatMap(\.attachments)
        XCTAssertEqual(images.count, 100)
        XCTAssertTrue(images.allSatisfy { $0.isPhoto && $0.hasPhoto && !$0.hasInlineJPEG && $0.summary == "Фото · OCR" })
        try await save(restored, to: store)
        let conversation = restored.items + [ChatItem(user: true, text: "Что на фото?"), ChatItem(user: false)]
        let text = restored.memory.historicalTurns(conversation, vision: false)
        XCTAssertTrue(text.contains { $0.1.text.contains("OCR-99") })
        XCTAssertFalse(text.contains { $0.1.text.contains("OCR-98") })
        let history = restored.memory.historicalTurns(conversation, vision: true)
        XCTAssertEqual(history.reduce(0) { $0 + $1.1.imageCount }, 99)
        XCTAssertGreaterThan(ContextMemory.estimatedTokens(history.map(\.1)), 99 * 768)
        let retired = Array(history.dropLast(4))
        let memory = try await restored.memory.compressed(history: retired, limit: 4096, retainingRecent: false)
        let kept = memory.historicalTurns(conversation, vision: true).map(\.1)
        XCTAssertEqual(kept.count, 4)
        XCTAssertEqual(log.count, 0)
        let resolved = try await ChatPromptContext.resolvePhotos(kept)
        XCTAssertEqual(resolved.flatMap(\.images), [data])
        XCTAssertTrue(resolved.allSatisfy { $0.pendingImages.isEmpty })
        XCTAssertEqual(log.count, 1)
    }

    func testJPEGCacheEvictsLeastRecentlyUsedAndBypassesOversizeFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let bytes = photoData()
        let log = PhotoReadLog()
        let library = ChatPhotos(directory: directory, byteLimit: 2 * bytes.count, read: { try log.read($0) })
        let a = UUID(), b = UUID(), c = UUID()
        for id in [a, b, c] { try bytes.write(to: library.url(id)) }
        for id in [a, b, a, c, a] { XCTAssertEqual(library.jpeg(id), bytes) }
        XCTAssertEqual(log.count, 3)
        XCTAssertEqual(library.jpeg(b), bytes)
        XCTAssertEqual(log.count, 4)
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        XCTAssertEqual(library.jpeg(b), bytes)
        XCTAssertEqual(log.count, 5)
        let small = ChatPhotos(directory: directory, byteLimit: bytes.count - 1, read: { try log.read($0) })
        for _ in 0..<2 { XCTAssertEqual(small.jpeg(c), bytes) }
        XCTAssertEqual(log.count, 7)
    }

    func testSuspendingStoreDiscardsInFlightReadBeforeDirectorySwap() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let started = expectation(description: "JPEG read")
        let resume = DispatchSemaphore(value: 0)
        let library = ChatPhotos(directory: directory) { url in
            let data = try Data(contentsOf: url)
            started.fulfill()
            _ = resume.wait(timeout: .now() + 5)
            return data
        }
        let id = UUID()
        try photoData().write(to: library.url(id))
        let read = Task.detached { library.jpeg(id) }
        await fulfillment(of: [started], timeout: 2)
        library.purge(suspending: true)
        resume.signal()
        let staleBytes = await read.value
        XCTAssertNil(staleBytes)
        XCTAssertNil(library.jpeg(id))
    }

    func testDamagedHistoricalPhotoDoesNotBlockFirstNewVisionRequest() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let damaged = Attachment(name: "old.jpg", text: "Сумма 340", jpeg: photoData(), usedOCR: true)
        let good = Attachment(name: "ok.jpg", text: "HIDDEN_OCR", jpeg: photoData())
        let old = [ChatItem(user: true, text: "Чеки", attachments: [damaged, good], analyzesPhotos: true),
                   ChatItem(user: false, text: "Покупки")]
        try await save(ChatSnapshot(items: old, contextStart: 0, currentScope: "local", memory: .init(),
                                    usage: 0, generating: false), to: ChatStore(directory: directory))
        let store = ChatStore(directory: directory)
        try Data([0xff, 0xd8, 0, 0, 0xff, 0xd9]).write(to: store.photoLibrary.url(damaged.id))
        let items = try XCTUnwrap(store.load()).items + [ChatItem(user: true, text: "Итого?"), ChatItem(user: false)]
        for _ in 0..<2 {
            let history = ContextMemory().historicalTurns(items, vision: true).map(\.1)
            let resolved = try await ChatPromptContext.resolvePhotos(history)
            let first = try XCTUnwrap(resolved.first)
            XCTAssertEqual(first.images, [try XCTUnwrap(good.jpeg)])
            XCTAssertTrue(first.text.contains(damaged.text))
            XCTAssertFalse(first.text.contains(good.text))
            XCTAssertTrue(first.pendingImages.isEmpty)
        }
    }

    func testCorruptJPEGDiscoveredOnDemandPreservesOCRAndCannotContinueAsVision() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = Attachment(name: "scan", text: "Сумма 340", jpeg: photoData(), usedOCR: true)
        let items = [ChatItem(user: true, text: "Чек", attachments: [image], analyzesPhotos: true),
                     ChatItem(user: false, text: "Покупки", interruption: .outputLimit)]
        let snapshot = ChatSnapshot(items: items, contextStart: 0, currentScope: "local", memory: .init(),
                                    usage: 0, generating: false)
        try await save(snapshot, to: ChatStore(directory: directory))
        let store = ChatStore(directory: directory)
        try Data([0xff, 0xd8, 0, 0, 0xff, 0xd9]).write(to: store.photoLibrary.url(image.id))
        let restored = try XCTUnwrap(store.load())
        let prompt = try ContextMemory.Continuation(items: restored.items, original: 0, memory: .init(),
            instruction: "Дальше", vision: true,
            caption: false, limit: 4096)
        do {
            _ = try await ChatPromptContext.resolvePhotos(prompt.messages)
            XCTFail("Corrupt image silently omitted")
        } catch is ChatPromptContext.MissingPhoto {}
        let file = try XCTUnwrap(restored.items.first?.attachments.first)
        XCTAssertEqual(file.summary, "Фото недоступно")
        XCTAssertEqual(file.recoveredPhotoText, image.text)
        XCTAssertTrue(restored.items[0].turn(vision: true).text.contains(image.text))
    }

    func testReopenedContinuationRestoresPhotoRecapAndOnlyCompletedEvidenceForBothRemoteAPIs() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = Attachment(name: "plan.jpg", text: "HIDDEN_OCR", jpeg: photoData())
        let note = Attachment(name: "route.txt", text: "ROUTE_DATA")
        let call = ToolCall(id: "read", name: "fact_search", arguments: ["query": "PRIVATE_ARGUMENT"])
        let items = [
            ChatItem(user: true, text: "OTHER_SCOPE", context: "OTHER_SCOPE"),
            ChatItem(user: false, text: "OTHER_PROVIDER"),
            ChatItem(user: true, text: "Опиши маршрут", attachments: [image, note], analyzesPhotos: true),
            ChatItem(user: false, text: "Справа", reasoning: "HIDDEN_REASONING", toolTurns: [
                Turn(role: "assistant", text: "HIDDEN_PROPOSAL", calls: [call]),
                Turn(role: "tool", text: "READ_RESULT", callID: call.id),
                Turn(role: "tool", text: "ORPHAN", callID: "unknown")
            ], interruption: .outputLimit, continuationHistory: .init(replayTools: true, includeRecap: true,
                                                                     includeInterruption: true, limit: 4096))
        ]
        let snapshot = ChatSnapshot(items: items, contextStart: 2, currentScope: "remote",
                                    memory: ContextMemory(start: 2, summary: "SAVED_RECAP", compressions: 1),
                                    usage: 800, generating: false)
        try await save(snapshot, to: ChatStore(directory: directory))
        let restored = try XCTUnwrap(ChatStore(directory: directory).load())
        let context = try ContextMemory.Continuation(items: restored.items, original: 2, memory: restored.memory,
            instruction: "Продолжи", role: .analyst, rolePrompt: "ROLE_ANALYST", vision: true, caption: false, limit: 4096)
        let messages = try await ChatPromptContext.resolvePhotos(context.messages)
        XCTAssertEqual(messages.flatMap(\.images), [try XCTUnwrap(image.jpeg)])
        XCTAssertEqual(restored.items.last?.continuationHistory?.limit, 4096)
        for responses in [false, true] {
            var profile = RemoteProfile()
            profile.model = "gpt-6-luna"
            profile.vision = true
            profile.responsesAPI = responses
            let request = try RemoteEngine.request(profile: profile, key: nil, messages: messages, tools: [])
            let body = String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
            for value in ["data:image", "ROLE_ANALYST", "SAVED_RECAP", "ROUTE_DATA", "READ_RESULT", "Справа", "Продолжи"] {
                XCTAssertTrue(body.contains(value), value)
            }
            for value in ["работает на сервере", "работает локально", "OTHER_SCOPE", "OTHER_PROVIDER", "PRIVATE_ARGUMENT", "ORPHAN", "HIDDEN_",
                          "tool_calls", "function_call", "fact_search"] {
                XCTAssertFalse(body.contains(value), value)
            }
        }
    }

    func testContinuationKeepsOCRTextOnlyAndReportsUnavailableOriginals() throws {
        func resume(_ photo: Attachment, wasImage: Bool, vision: Bool) throws -> [Turn] {
            let question = ChatItem(user: true, text: "Разбери чек", attachments: [photo], analyzesPhotos: wasImage)
            let reply = ChatItem(user: false, text: "Итого", interruption: .outputLimit)
            return try ContextMemory.Continuation(items: [question, reply], original: 0, memory: .init(),
                instruction: "Продолжи", vision: vision,
                caption: false, limit: 4096).messages
        }
        var image = Attachment(name: "scan.jpg", text: "252 рубля", jpeg: photoData(), usedOCR: true)
        let text = try resume(image, wasImage: false, vision: true)
        XCTAssertTrue(text.flatMap(\.images).isEmpty)
        XCTAssertTrue(text.contains { $0.text.contains(image.text) })
        XCTAssertThrowsError(try resume(image, wasImage: true, vision: false))
        image.photoUnavailable = true
        XCTAssertThrowsError(try resume(image, wasImage: true, vision: true))
        let recovered = try resume(image, wasImage: false, vision: false)
        XCTAssertTrue(recovered.contains { $0.text.contains(image.text) })
        let lost = Attachment(name: "scan.jpg", text: "", photoUnavailable: true, labels: ["этикетка"])
        XCTAssertThrowsError(try resume(lost, wasImage: false, vision: false))
    }

    func testCaptionContinuationRemainsASingleImageRequestWithoutHistory() throws {
        let image = Attachment(name: "scan.jpg", text: "", jpeg: photoData())
        let items = [ChatItem(user: true, text: "Ранее", context: "Ранее"), ChatItem(user: false, text: "Старый ответ"),
                     ChatItem(user: true, text: "Опиши", attachments: [image], analyzesPhotos: true),
                     ChatItem(user: false, text: "Вдали", interruption: .outputLimit)]
        let messages = try ContextMemory.Continuation(items: items, original: 2, memory: .init(summary: "Резюме"),
            instruction: "Продолжи", vision: true,
            caption: true, limit: 4096).messages
        XCTAssertEqual(messages.map(\.role), ["user"])
        XCTAssertEqual(messages.first?.text, "Опиши\nВдали\nПродолжи")
        XCTAssertEqual(messages.first?.images, [try XCTUnwrap(image.jpeg)])
    }

    func testRestoresTranscriptAndMetadataWithoutRewritingOlderRows() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ChatStore(directory: directory)
        let image = Attachment(name: "original.jpg", text: "OCR", jpeg: photoData(), usedOCR: true)
        let question = ChatItem(user: true, text: "Источники", attachments: [image])
        let call = ToolCall(id: "web-1", name: "web_search",
                            arguments: ["query": "проверка", "nested": ["flag": true, "words": ["история"]]])
        let source = SearchPage(title: "Справка", url: try XCTUnwrap(URL(string: "https://example.com")),
                                snippet: "Отрывок", published: "2026-12-01")
        let article = KiwixResult(archive: "Wiki", title: "Тема", text: "Статья")
        let activity = ToolActivity(name: "Веб-поиск", detail: "проверка", privateRead: false,
                                    search: SearchEvidence(provider: "LangSearch", pages: [source]), result: "Отрывок")
        let card = Artifact(title: "График", height: 240, html: "<html></html>")
        let answer = ChatItem(user: false, text: "Ответ", activities: [activity], artifacts: [card], sources: [source],
                              references: [article], toolTurns: [
                                Turn(role: "assistant", text: "", calls: [call]),
                                Turn(role: "tool", text: "данные", callID: call.id)
                              ])
        var snapshot = ChatSnapshot(items: [question, answer], contextStart: 0, currentScope: "local",
                                    memory: ContextMemory(start: 2, summary: "Краткая история", compressions: 1),
                                    usage: 361, generating: false)
        try await save(snapshot, to: store)
        let entries = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        snapshot.items += [ChatItem(user: true, text: "Уточнение", attachments: [image]),
                           ChatItem(user: false, text: "Продолжение")]
        try await save(snapshot, to: store, from: 2)
        let updatedEntries = Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
        XCTAssertTrue(entries.isSubset(of: updatedEntries))
        XCTAssertEqual(updatedEntries.count, 7)
        XCTAssertTrue(updatedEntries.contains("Index.backup.plist"))
        XCTAssertEqual(updatedEntries.filter { $0.hasSuffix(".jpeg") }.count, 1)

        let orphan = directory.appending(path: UUID().uuidString + ".plist")
        let orphanPhoto = directory.appending(path: UUID().uuidString + ".jpeg")
        try Data([0]).write(to: orphan)
        try Data([0]).write(to: orphanPhoto)
        let restored = try XCTUnwrap(ChatStore(directory: directory).load())
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanPhoto.path))
        XCTAssertEqual(restored.items.map(\.id), snapshot.items.map(\.id))
        XCTAssertEqual(restored.items[0].createdAt, question.createdAt)
        XCTAssertEqual(restored.items[0].attachments.first?.id, image.id)
        XCTAssertEqual(restored.items[0].attachments.first?.jpeg, image.jpeg)
        XCTAssertEqual(restored.items[2].attachments.first?.jpeg, image.jpeg)
        XCTAssertEqual(restored.items[0].attachments.first?.text, "OCR")
        XCTAssertEqual(restored.items[1].activities.first?.id, activity.id)
        XCTAssertEqual(restored.items[1].activities.first?.search?.pages.first?.snippet, "Отрывок")
        XCTAssertEqual(restored.items[1].artifacts.first?.id, card.id)
        XCTAssertEqual(restored.items[1].artifacts.first?.html, card.html)
        XCTAssertEqual(restored.items[1].sources.first?.url, source.url)
        XCTAssertEqual(restored.items[1].references.first?.text, "Статья")
        XCTAssertEqual(restored.items[1].toolTurns.last?.callID, call.id)
        let arguments = restored.items[1].toolTurns.first?.calls.first?.arguments
        XCTAssertEqual((arguments?["nested"] as? [String: Any])?["flag"] as? Bool, true)
        XCTAssertEqual(restored.memory.start, 2)
        XCTAssertEqual(restored.memory.summary, "Краткая история")
        XCTAssertEqual(restored.usage, 361)
        XCTAssertEqual(restored.currentScope, "local")
    }

    func testInterruptedAnswerAndClearingSurviveRelaunch() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ChatStore(directory: directory)
        var answer = ChatItem(user: false, text: "Начало ответа", status: "Генерирую…")
        answer.isReasoning = true
        answer.activities = [ToolActivity(name: "Погода", detail: "", privateRead: false)]
        let call = ToolCall(name: "library_read", arguments: ["path": "личное.txt"])
        answer.toolTurns = [Turn(role: "assistant", text: "", calls: [call]),
                            Turn(role: "tool", text: "Личный результат", callID: call.id)]
        let photo = Attachment(name: "private.jpg", text: "Личный текст с фото", jpeg: photoData())
        let snapshot = ChatSnapshot(items: [ChatItem(user: true, text: "Запрос", attachments: [photo]), answer],
                                    contextStart: 0, currentScope: "https://example.com/v1|model",
                                    memory: ContextMemory(), usage: 60, generating: true)
        try await save(snapshot, to: store)

        let reopened = ChatStore(directory: directory)
        let restored = try XCTUnwrap(reopened.load())
        XCTAssertFalse(restored.generating)
        XCTAssertEqual(restored.items.last?.text, "Начало ответа")
        XCTAssertEqual(restored.items.last?.problem, "Ответ прерван при закрытии приложения.")
        XCTAssertEqual(restored.items.last?.interruption, .closed)
        XCTAssertNil(restored.items.last?.status)
        XCTAssertEqual(restored.items.last?.isReasoning, false)
        XCTAssertEqual(restored.items.last?.activities.first?.failed, true)

        let current = [ChatItem(user: true, text: "Уточнение", context: "Уточнение"), ChatItem(user: false)]
        for vision in [true, false] {
            let history = restored.memory.historicalTurns(restored.items + current, vision: vision).map(\.1)
            XCTAssertEqual(history.map(\.role), ["user", "assistant"])
            XCTAssertEqual(history.map(\.text), ["Запрос", "Ответ прерван при закрытии приложения."])
            XCTAssertTrue(history.allSatisfy { $0.calls.isEmpty && $0.images.isEmpty })
        }

        var resumed = restored
        resumed.items += current
        try await save(resumed, to: reopened, from: restored.items.count)
        let reopenedAgain = try XCTUnwrap(ChatStore(directory: directory).load())
        XCTAssertEqual(reopenedAgain.items[1].interruption, .closed)
        XCTAssertEqual(reopenedAgain.items[1].activities.first?.failed, true)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            reopened.clear { continuation.resume(with: $0) }
        }
        XCTAssertNil(try ChatStore(directory: directory).load())
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testClosingDuringSecondApprovalKeepsOnlyTheCompletedWrite() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let read = ToolCall(name: "fact_search", arguments: ["query": "Личное"])
        let write = ToolCall(name: "fact_add", arguments: ["text": "Первая запись"])
        let request = ChatItem(user: true, text: "Запомни обе записи и удали вторую",
                               attachments: [Attachment(name: "file", text: "Личное", jpeg: photoData())])
        var answer = ChatItem(user: false, interruption: .approvalNotGranted)
        answer.activities = [
            .init(name: "Добавить", detail: "", privateRead: false, result: "Записано", writeState: .completed, callID: write.id),
            .init(name: "Удалить", detail: "Вторая запись", privateRead: false, writeState: .awaitingApproval, callID: "pending")
        ]
        answer.toolTurns = [Turn(role: "assistant", text: "", calls: [read, write]),
                            Turn(role: "tool", text: "Личное", callID: read.id),
                            Turn(role: "tool", text: "Записано", callID: write.id)]
        let snapshot = ChatSnapshot(items: [request, answer], contextStart: 0, currentScope: "local",
                                    memory: ContextMemory(), usage: 0, generating: true)
        try await save(snapshot, to: ChatStore(directory: directory))
        let restored = try XCTUnwrap(ChatStore(directory: directory).load())
        XCTAssertEqual(restored.items[1].activities.compactMap(\.writeState), [.completed, .declined])
        let items = restored.items + [ChatItem(user: true, text: "Готово?"), ChatItem(user: false)]
        for replay in [true, false] {
            let history = restored.memory.historicalTurns(items, vision: true, replayTools: replay).map(\.1)
            XCTAssertEqual(history.flatMap(\.calls).map(\.id), replay ? [write.id] : [])
            XCTAssertEqual(history.compactMap(\.callID), replay ? [write.id] : [])
            XCTAssertTrue(history.allSatisfy { $0.images.isEmpty && !$0.text.contains("Личное") && !$0.text.contains("удали") })
            XCTAssertTrue(history.last?.text.contains("уже выполнены") == true)
        }
    }

    func testOlderInterruptedChatRequiresPositiveReceipt() {
        let done = ToolCall(name: "fact_add", arguments: ["text": "Факт"])
        let rejected = ToolCall(name: "mcp_call", arguments: [:])
        let missing = ToolCall(name: "reminder_add", arguments: [:])
        var answer = ChatItem(user: false, interruption: .closed)
        answer.toolTurns = [Turn(role: "assistant", text: "", calls: [done, rejected, missing]),
                            Turn(role: "tool", text: "Добавлен", callID: done.id),
                            Turn(role: "tool", text: #"{"isError":true}"#, callID: rejected.id)]
        XCTAssertEqual(answer.completedWriteIDs, [done.id])
    }

    @MainActor
    func testSwitchingCloudScopeExcludesOldTranscriptAndSummaryFromLunaRequest() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let store = ChatStore(directory: root.appending(path: "history"))
        var old = RemoteProfile()
        old.model = "gpt-6-luna"
        old.responsesAPI = true
        old.providerID = UUID()
        let scope = "remote." + GenerationSettings.key(fileID: "", remote: old)
        let items = (0..<80).map { ChatItem(user: $0.isMultiple(of: 2), text: "PRIVATE-\($0)", context: "PRIVATE-\($0)") }
        let saved = ContextMemory(start: 70, summary: "PRIVATE-SUMMARY", compressions: 1,
                                  earlierRequests: ["PRIVATE-EARLIER"])
        try await save(ChatSnapshot(items: items, contextStart: 0, currentScope: scope, memory: saved,
                                    usage: 902, generating: false), to: store)
        let chat = ChatSession(catalog: ModelCatalog(defaults: defaults),
                               skills: SkillLibrary(directory: root.appending(path: "skills"), defaults: defaults),
                               hub: ToolHub(defaults: defaults), defaults: defaults, store: store)
        let current = ChatItem(user: true, text: "Новый вопрос")
        func payload(for profile: RemoteProfile) throws -> String {
            chat.prepareContext(for: profile)
            let history = chat.memory.historicalTurns(chat.items + [current, ChatItem(user: false)], vision: false)
            let turns = chat.memory.prompt(system: "Noikos", history: history, current: [current.turn(vision: false)])
            let request = try RemoteEngine.request(profile: profile, key: nil, messages: turns, tools: [])
            return String(decoding: try XCTUnwrap(request.httpBody), as: UTF8.self)
        }
        let before = try payload(for: old)
        XCTAssertTrue(before.contains("PRIVATE-SUMMARY"))
        XCTAssertTrue(before.contains("PRIVATE-EARLIER"))
        XCTAssertTrue(before.contains("PRIVATE-79"))
        var next = old
        next.providerID = UUID()
        let after = try payload(for: next)
        XCTAssertFalse(after.contains("PRIVATE"))
        XCTAssertTrue(after.contains("Новый вопрос"))
        XCTAssertEqual(chat.items.count, 80)
        XCTAssertEqual(chat.memory.start, 80)
        XCTAssertEqual(chat.memory.compressions, 0)
        XCTAssertEqual(chat.usage, 0)
        XCTAssertFalse(try payload(for: old).contains("PRIVATE"))
    }

    func testClosingWhileApprovalIsOpenDoesNotCarryTheRequestIntoContext() {
        var snapshot = ChatSnapshot(items: [
            ChatItem(user: true, text: "Запомни запись.", context: "Запомни запись."),
            ChatItem(user: false, interruption: .approvalNotGranted)
        ], contextStart: 0, currentScope: "local", memory: ContextMemory(), usage: 0, generating: true)
        snapshot.markInterrupted()

        XCTAssertEqual(snapshot.items.last?.interruption, .approvalNotGranted)
        XCTAssertEqual(snapshot.items.last?.problem, "Ответ прерван при закрытии приложения.")
        let current = [ChatItem(user: true, text: "Уточнение"), ChatItem(user: false)]
        XCTAssertTrue(snapshot.memory.historicalTurns(snapshot.items + current, vision: false).isEmpty)
    }

    @MainActor
    func testRestoredSessionKeepsLocalHistoryOutOfRemoteContext() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appending(path: suite)
        let directory = folder.appending(path: "history")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let store = ChatStore(directory: directory)
        let snapshot = ChatSnapshot(items: [ChatItem(user: true, text: "Личный запрос", context: "Личный запрос"),
                                            ChatItem(user: false, text: "Личный ответ")],
                                    contextStart: 0, currentScope: "local",
                                    memory: ContextMemory(summary: "Личное резюме"), usage: 50, generating: false)
        try await save(snapshot, to: store)
        let chat = ChatSession(catalog: ModelCatalog(defaults: defaults),
                               skills: SkillLibrary(directory: folder.appending(path: "skills"), defaults: defaults),
                               hub: ToolHub(defaults: defaults), defaults: defaults,
                               store: ChatStore(directory: directory))
        XCTAssertEqual(chat.items.count, 2)
        XCTAssertEqual(chat.memory.summary, "Личное резюме")
        let current = [ChatItem(user: true, text: "Запрос к серверу"), ChatItem(user: false)]
        XCTAssertEqual(chat.memory.historicalTurns(chat.items + current, vision: true).first?.1.text, "Личный запрос")
        var remote = RemoteProfile()
        remote.base = "https://example.com/v1"
        remote.model = "same-model"
        chat.prepareContext(for: remote)
        let history = chat.memory.historicalTurns(chat.items + current, vision: true)
        XCTAssertTrue(history.isEmpty)
        XCTAssertTrue(chat.memory.summary.isEmpty)
        XCTAssertEqual(chat.memory.start, 2)
        XCTAssertEqual(chat.items.first?.text, "Личный запрос")
    }

    @MainActor
    func testUnreadableHistoryCanBeClearedWithoutOverwritingIt() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appending(path: suite)
        let directory = folder.appending(path: "history")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let index = directory.appending(path: "Index.plist")
        let invalid = Data([1, 2, 3])
        try invalid.write(to: index)
        let chat = ChatSession(catalog: ModelCatalog(defaults: defaults),
                               skills: SkillLibrary(directory: folder.appending(path: "skills"), defaults: defaults),
                               hub: ToolHub(defaults: defaults), defaults: defaults,
                               store: ChatStore(directory: directory))
        XCTAssertTrue(chat.hasUnavailableHistory)
        XCTAssertTrue(chat.items.isEmpty)
        chat.draft = "Сохранённые данные ещё нужны"
        chat.send()
        XCTAssertEqual(try Data(contentsOf: index), invalid)
        chat.reset()
        await chat.saveForBackground()
        XCTAssertFalse(chat.hasUnavailableHistory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    private func manifest(_ directory: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: directory.appending(path: "Index.plist"))
        return try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    }

    private func sample() -> ChatSnapshot {
        let items = (0..<4).flatMap { number in
            [ChatItem(user: true, text: "Запрос \(number)", context: "Запрос \(number)"),
             ChatItem(user: false, text: "Ответ \(number)")]
        }
        return ChatSnapshot(items: items, contextStart: 2, currentScope: "local",
                            memory: ContextMemory(start: 6, summary: "Прежняя сводка", earlierRequests: ["Прежний текст"]),
                            usage: 348, generating: false)
    }

    func testMissingIndexRestoresLatestCommittedActionAndRepairsPrimary() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ChatStore(directory: folder)
        let index = folder.appending(path: "Index.plist")
        var chat = sample()
        chat.generating = true
        let call = ToolCall(name: "fact_add", arguments: ["text": "Встреча"])
        chat.items[7].activities = [.init(name: "Добавить", detail: "", privateRead: false,
                                          writeState: .executing, callID: call.id)]
        try await save(chat, to: store)
        chat.items[7].activities[0].writeState = .completed
        chat.items[7].activities[0].result = "Записано"
        chat.items[7].toolTurns = [Turn(role: "assistant", text: "", calls: [call]),
                                   Turn(role: "tool", text: "Записано", callID: call.id)]
        try await save(chat, to: store, from: 7)
        try FileManager.default.removeItem(at: index)
        let restored = try XCTUnwrap(ChatStore(directory: folder).load())
        XCTAssertNotNil(restored.recoveryNotice)
        XCTAssertEqual(restored.items[7].interruption, .closed)
        XCTAssertEqual(restored.items[7].completedWriteIDs, [call.id])
        XCTAssertEqual(restored.items[7].toolTurns.last?.text, "Записано")
        XCTAssertEqual(restored.currentScope, chat.currentScope)
        XCTAssertEqual(restored.contextStart, 2)
        XCTAssertEqual(restored.memory.summary, chat.memory.summary)
        XCTAssertEqual(try Data(contentsOf: index), try Data(contentsOf: folder.appending(path: "Index.backup.plist")))
        let reopened = try XCTUnwrap(ChatStore(directory: folder).load())
        XCTAssertNil(reopened.recoveryNotice)
        XCTAssertEqual(reopened.items[7].completedWriteIDs, [call.id])
        XCTAssertFalse(reopened.generating)
    }

    func testMissingAndCorruptRowsKeepIdentitiesAndNeverJoinUnrelatedMessages() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let chat = sample()
        try await save(chat, to: ChatStore(directory: folder))
        let rows = try XCTUnwrap(try manifest(folder)["rows"] as? [String])
        let bad = folder.appending(path: rows[3] + ".plist")
        let missing = folder.appending(path: rows[4] + ".plist")
        let spare = folder.appending(path: UUID().uuidString + ".jpeg")
        try Data([2]).write(to: bad)
        try Data([3]).write(to: spare)
        try FileManager.default.removeItem(at: missing)
        let store = ChatStore(directory: folder)
        var restored = try XCTUnwrap(store.load())
        XCTAssertEqual(restored.items.map(\.id), chat.items.map(\.id))
        XCTAssertEqual(restored.items.map(\.user), chat.items.map(\.user))
        XCTAssertEqual(restored.items.indices.filter { restored.items[$0].unavailable == true }, [3, 4])
        XCTAssertEqual(restored.items[2].text, "Запрос 1")
        XCTAssertEqual(restored.items[5].text, "Ответ 2")
        XCTAssertEqual(restored.usage, 0)
        XCTAssertEqual(restored.memory.start, 2)
        XCTAssertTrue(restored.memory.summary.isEmpty)
        XCTAssertTrue(restored.memory.earlierRequests.isEmpty)
        restored.items += [ChatItem(user: true, text: "Дальше", context: "Дальше"), ChatItem(user: false, text: "Хорошо")]
        XCTAssertEqual(restored.memory.historicalTurns(restored.items, vision: true).map { $0.1.text }, ["Запрос 3", "Ответ 3"])
        try await save(restored, to: store, from: 8)
        let reopened = try XCTUnwrap(ChatStore(directory: folder).load())
        XCTAssertEqual(reopened.items.map(\.id), restored.items.map(\.id))
        XCTAssertEqual(reopened.items.last?.text, "Хорошо")
        XCTAssertNotNil(reopened.recoveryNotice)
        XCTAssertEqual(try Data(contentsOf: bad), Data([2]))
        XCTAssertEqual(try Data(contentsOf: spare), Data([3]))
        let after = try XCTUnwrap(try manifest(folder)["rows"] as? [String])
        for i in rows.indices where ![3, 4].contains(i) { XCTAssertEqual(after[i], rows[i]) }
    }

    func testMissingPhotoPreservesOtherAttachmentsAndCanReappearAfterSaving() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let photo = Attachment(name: "scan.jpg", text: "Описание", jpeg: photoData(), usedOCR: true)
        let second = Attachment(name: "another.jpg", text: "", jpeg: photoData())
        var chat = sample()
        chat.items[6].attachments = [photo, second, Attachment(name: "notes.txt", text: "Текст")]
        try await save(chat, to: ChatStore(directory: folder))
        let file = folder.appending(path: photo.id.uuidString + ".jpeg")
        try FileManager.default.removeItem(at: file)
        let store = ChatStore(directory: folder)
        let restored = try XCTUnwrap(store.load())
        XCTAssertNotNil(restored.recoveryNotice)
        let attachments = restored.items[6].attachments
        XCTAssertEqual(attachments[0].summary, "Фото недоступно")
        XCTAssertEqual(attachments[0].recoveredPhotoText, "Описание")
        XCTAssertNil(attachments[0].jpeg)
        XCTAssertEqual(attachments[1].jpeg, second.jpeg)
        XCTAssertEqual(attachments[2].text, "Текст")
        try await save(restored, to: store, from: 6)
        XCTAssertEqual(try ChatStore(directory: folder).load()?.items[6].attachments[0].photoUnavailable, true)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        XCTAssertEqual(try ChatStore(directory: folder).load()?.items[6].attachments[0].photoUnavailable, true)
        try FileManager.default.removeItem(at: file)
        try XCTUnwrap(photo.jpeg).dropLast(2).write(to: file)
        XCTAssertNil(try ChatStore(directory: folder).load()?.items[6].attachments[0].availableJPEG)
        try XCTUnwrap(photo.jpeg).write(to: file)
        let reopened = try XCTUnwrap(ChatStore(directory: folder).load())
        XCTAssertNil(reopened.recoveryNotice)
        XCTAssertEqual(reopened.items[6].attachments[0].availableJPEG, photo.jpeg)
    }

    func testFailedMirrorWriteKeepsBothSetsOfRowsUntilRetry() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ChatStore(directory: directory)
        var chat = sample()
        try await save(chat, to: store)
        let rows = try XCTUnwrap(try manifest(directory)["rows"] as? [String])
        let previous = directory.appending(path: rows[7] + ".plist")
        let backup = directory.appending(path: "Index.backup.plist")
        let manager = FileManager.default
        try manager.removeItem(at: backup)
        try manager.createDirectory(at: backup, withIntermediateDirectories: false)
        try Data([1]).write(to: backup.appending(path: "keep"))
        chat.items[7].text = "Сохранён новый ответ"
        do {
            try await save(chat, to: store, from: 7)
            XCTFail("The backup write should have failed")
        } catch {}
        XCTAssertTrue(manager.fileExists(atPath: previous.path))
        let restored = try XCTUnwrap(ChatStore(directory: directory).load())
        XCTAssertEqual(restored.items.last?.text, chat.items.last?.text)
        XCTAssertNotNil(restored.recoveryNotice)
        XCTAssertTrue(manager.fileExists(atPath: previous.path))
        // The primary revision is safe to leave even when the mirror is still blocked.
        try await store.finishWrites(recovering: chat)
        XCTAssertTrue(manager.fileExists(atPath: previous.path))
        try manager.removeItem(at: backup)
        try await store.finishWrites(recovering: chat)
        let index = directory.appending(path: "Index.plist")
        XCTAssertEqual(try Data(contentsOf: index), try Data(contentsOf: backup))
        try manager.removeItem(at: index)
        XCTAssertEqual(try ChatStore(directory: directory).load()?.items.last?.text, chat.items.last?.text)
    }

    func testDamagedAnswerNeverRecoversFromAnotherScope() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let manager = FileManager.default
        defer { try? manager.removeItem(at: directory) }
        let store = ChatStore(directory: directory)
        var chat = sample()
        chat.generating = true
        let position = chat.items.count - 1
        try await save(chat, to: store)
        let index = directory.appending(path: "Index.plist")
        var data = try XCTUnwrap(try PropertyListSerialization.propertyList(
            from: Data(contentsOf: index), format: nil) as? [String: Any])
        var rows = try XCTUnwrap(data["rows"] as? [String])
        rows[position] = UUID().uuidString
        data["rows"] = rows
        data["currentScope"] = "remote.other"
        try PropertyListSerialization.data(fromPropertyList: data, format: .binary, options: 0).write(to: index)
        let restored = try XCTUnwrap(ChatStore(directory: directory).load())
        XCTAssertEqual(restored.items[position].unavailable, true)
        XCTAssertTrue(restored.items[position].text.isEmpty)
    }

    func testDamagedInterruptedAnswerRecoversReadableCheckpointFromOlderMirror() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let manager = FileManager.default
        defer { try? manager.removeItem(at: directory) }
        let store = ChatStore(directory: directory)
        var chat = sample()
        let position = chat.items.count - 1
        chat.generating = true
        chat.items[position].reasoning = "Old hidden reasoning"
        chat.items[position].toolTurns = [Turn(role: "tool", text: "Old result")]
        chat.items[position].text = "Начало длинного ответа. "
        try await save(chat, to: store)
        let savedAnswer = chat.items[position]
        let backup = directory.appending(path: "Index.backup.plist")
        let previousIndex = try Data(contentsOf: backup)
        try manager.removeItem(at: backup)
        try manager.createDirectory(at: backup, withIntermediateDirectories: false)
        try Data([1]).write(to: backup.appending(path: "keep"))

        chat.items[position].text += "Продолжение того же ответа."
        do {
            try await save(chat, to: store, from: position)
            XCTFail("The backup write should have failed")
        } catch {}
        let latestRows = try XCTUnwrap(try manifest(directory)["rows"] as? [String])
        try Data([1, 2, 3]).write(to: directory.appending(path: latestRows[position] + ".plist"))
        try manager.removeItem(at: backup)
        try previousIndex.write(to: backup)

        let recovered = try XCTUnwrap(ChatStore(directory: directory).load())
        XCTAssertNotNil(recovered.recoveryNotice)
        XCTAssertEqual(recovered.items.map(\.id), chat.items.map(\.id))
        XCTAssertEqual(recovered.items[position].text, savedAnswer.text)
        XCTAssertTrue(recovered.items[position].toolTurns.isEmpty)
        XCTAssertTrue(recovered.items[position].reasoning.isEmpty)
        XCTAssertEqual(recovered.items[position].interruption, .closed)
        XCTAssertEqual(recovered.items[position].unavailable, true)
        let reopened = try XCTUnwrap(ChatStore(directory: directory).load())
        XCTAssertEqual(reopened.items[position].id, savedAnswer.id)
        XCTAssertEqual(reopened.items[position].text, savedAnswer.text)
        XCTAssertEqual(reopened.items[position].unavailable, true)
        XCTAssertNotNil(reopened.recoveryNotice)
        let next = reopened.items + [ChatItem(user: true, text: "Следующий вопрос"), ChatItem(user: false)]
        let history = reopened.memory.historicalTurns(next, vision: false)
        XCTAssertFalse(history.isEmpty)
        XCTAssertFalse(history.contains { (position - 1...position).contains($0.0) })
    }

    func testCorruptContextWithoutBackupRecoversOrderedTranscriptForDisplayOnly() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let chat = sample()
        try await save(chat, to: ChatStore(directory: directory))
        var index = try manifest(directory)
        index["memory"] = "Нечитаемая сводка"
        index["messageIDs"] = nil
        let corrupt = try PropertyListSerialization.data(fromPropertyList: index, format: .binary, options: 0)
        try corrupt.write(to: directory.appending(path: "Index.plist"))
        try FileManager.default.removeItem(at: directory.appending(path: "Index.backup.plist"))
        let recovered = try XCTUnwrap(ChatStore(directory: directory).load())
        XCTAssertNotNil(recovered.recoveryNotice)
        let reopened = try XCTUnwrap(ChatStore(directory: directory).load())
        for result in [recovered, reopened] {
            XCTAssertEqual(result.items.map(\.id), chat.items.map(\.id))
            XCTAssertEqual(result.contextStart, chat.items.count)
            XCTAssertEqual(result.memory.start, chat.items.count)
            XCTAssertTrue(result.memory.summary.isEmpty)
            let next = [ChatItem(user: true, text: "Новый вопрос"), ChatItem(user: false)]
            XCTAssertTrue(result.memory.historicalTurns(result.items + next, vision: true).isEmpty)
        }
        let documents = try FileManager.default.contentsOfDirectory(at: directory.appending(path: "Recovery"),
                                                                    includingPropertiesForKeys: nil)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(documents.first)), corrupt)
    }

    func testIndexThatLostAllRowsCannotEraseTheBackup() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let chat = sample()
        try await save(chat, to: ChatStore(directory: folder))
        var header = try manifest(folder)
        header["rows"] = [String]()
        header["messageIDs"] = nil
        header["contextStart"] = 0
        header["memory"] = ["start": 0, "summary": "", "compressions": 0, "earlierRequests": []] as [String: Any]
        try PropertyListSerialization.data(fromPropertyList: header, format: .binary, options: 0)
            .write(to: folder.appending(path: "Index.plist"))
        let reopened = try XCTUnwrap(ChatStore(directory: folder).load())
        XCTAssertNotNil(reopened.recoveryNotice)
        XCTAssertEqual(reopened.items.map(\.id), chat.items.map(\.id))
    }

    func testLegacyIndexGetsMirrorAndNewerSchemaIsNeverDowngraded() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let chat = sample()
        try await save(chat, to: ChatStore(directory: folder))
        let index = folder.appending(path: "Index.plist")
        let backup = folder.appending(path: "Index.backup.plist")
        var legacy = try manifest(folder)
        legacy["messageIDs"] = nil
        try FileManager.default.removeItem(at: backup)
        let old = try PropertyListSerialization.data(fromPropertyList: legacy, format: .binary, options: 0)
        try old.write(to: index)
        XCTAssertEqual(try ChatStore(directory: folder).load()?.items.map(\.id), chat.items.map(\.id))
        XCTAssertEqual(try Data(contentsOf: backup), old)
        legacy["version"] = 2
        let newer = try PropertyListSerialization.data(fromPropertyList: legacy, format: .binary, options: 0)
        try newer.write(to: index)
        let store = ChatStore(directory: folder)
        XCTAssertThrowsError(try store.load())
        do {
            try await save(chat, to: store)
            XCTFail("An unsupported index was overwritten")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: index), newer)
        XCTAssertEqual(try Data(contentsOf: backup), old)
    }

    private func save(_ snapshot: ChatSnapshot, to store: ChatStore, from row: Int = 0) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            store.save(snapshot, changedFrom: row) { continuation.resume(with: $0) }
        }
    }
}

extension ChatStoreTests {
    @MainActor func testOpenAIAndDeepSeekKeepSeparateModelsAndKeysWhenAddedInEitherOrder() async throws {
        let openAI = (name: "OpenAI", base: "https://api.openai.com/v1", model: "gpt-4o", key: "fixture-openai")
        let deepSeek = (name: "DeepSeek", base: "https://api.deepseek.com/v1", model: "deepseek-chat", key: "fixture-deepseek")
        for (first, second) in [(openAI, deepSeek), (deepSeek, openAI)] {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
            defer {
                defaults.removePersistentDomain(forName: suite)
                try? FileManager.default.removeItem(at: directory)
            }
            var keys: [String: String] = [:]
            let credential = ProviderCredential(read: { keys[$0] }, write: { keys[$1] = $0 })
            func makeCatalog() -> ModelCatalog {
                ModelCatalog(defaults: defaults, directory: directory, temporaryDirectory: directory,
                             cachesDirectory: directory, credential: credential)
            }
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [SavedProviderFixtureProtocol.self]
            let catalog = makeCatalog()
            let firstConnection = CloudDiscovery.inferred(base: first.base, model: "")
            let firstID = try catalog.saveProvider(firstConnection, newKey: first.key, name: first.name, editing: nil)
            try await catalog.refreshCloudModels(for: firstID, configuration: configuration)
            let firstModel = try XCTUnwrap(catalog.cloudModels.first)
            try catalog.selectRemote(firstModel, providerID: firstID)

            let secondConnection = CloudDiscovery.inferred(base: second.base, model: "")
            let secondID = try catalog.saveProvider(secondConnection, newKey: second.key, name: second.name, editing: nil)
            XCTAssertNotEqual(firstID, secondID)
            try await catalog.refreshCloudModels(for: secondID, configuration: configuration)
            XCTAssertEqual(catalog.activeProviderID, firstID)
            XCTAssertEqual(catalog.remoteProfile.model, first.model)

            let reopened = makeCatalog()
            XCTAssertEqual(reopened.providers.map(\.name), [first.name, second.name])
            XCTAssertEqual(reopened.activeProviderID, firstID)
            for (id, model, key) in [(secondID, second.model, second.key), (firstID, first.model, first.key)] {
                let provider = try XCTUnwrap(reopened.providers.first { $0.id == id })
                XCTAssertEqual(provider.models.map(\.model), [model])
                try reopened.selectRemote(XCTUnwrap(provider.models.first), providerID: id)
                XCTAssertTrue(reopened.isRemote)
                XCTAssertEqual(reopened.remoteProfile.model, model)
                XCTAssertEqual(try SavedProviderState.key(for: reopened.remoteProfile, defaults: defaults,
                                                          credential: credential), key)
            }
            XCTAssertEqual(Set(keys.values), [first.key, second.key])
        }
    }

    @MainActor func testEquivalentProviderAddressKeepsActiveModelAndBoundChatOnReopen() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        var keys: [String: String] = [:]
        let credential = ProviderCredential(read: { keys[$0] }, write: { keys[$1] = $0 })
        func makeCatalog() -> ModelCatalog {
            ModelCatalog(defaults: defaults, directory: directory, temporaryDirectory: directory,
                         cachesDirectory: directory, credential: credential)
        }
        let catalog = makeCatalog()
        let base = "https://api.openai.com/v1"
        let profile = CloudDiscovery.inferred(base: base, model: "")
        let id = try catalog.saveProvider(profile, newKey: "fixture-openai", name: "OpenAI", editing: nil)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SavedProviderFixtureProtocol.self]
        try await catalog.refreshCloudModels(for: id, configuration: configuration)
        try catalog.selectRemote(XCTUnwrap(catalog.cloudModels.first), providerID: id)
        let selected = catalog.remoteProfile
        let identity = try XCTUnwrap(ModelCatalog.endpointIdentity(selected))
        var stored = selected
        stored.base = ""
        stored.providerSession = nil

        for address in [base + "/", base + "/chat/completions"] {
            var edited = selected
            edited.base = address
            XCTAssertEqual(try catalog.saveProvider(edited, newKey: nil, name: "OpenAI API", editing: id), id)
        }

        let reopened = makeCatalog()
        XCTAssertTrue(reopened.isRemote)
        XCTAssertEqual(reopened.remoteProfile, selected)
        XCTAssertEqual(reopened.cloudModels.map(\.model), ["gpt-4o"])
        let resolved = try XCTUnwrap(reopened.chatProfile(stored, endpointIdentity: identity))
        XCTAssertEqual(resolved.base, base)
        XCTAssertEqual(try SavedProviderState.key(for: resolved, defaults: defaults, credential: credential,
                                                  chatBound: true), "fixture-openai")
    }

    @MainActor func testCloudContextUsageKeepsEstimateAndProviderScopeOnReopen() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let catalog = ModelCatalog(defaults: defaults, directory: directory, temporaryDirectory: directory,
                                   credential: .init(read: { _ in nil }, write: { _, _ in }))
        let profile = CloudDiscovery.inferred(base: "https://example.org/v1", model: "test")
        try catalog.saveProvider(profile, newKey: nil)
        try catalog.selectRemote(catalog.remoteProfile)
        let history = directory.appending(path: "history")
        let skills = SkillLibrary(directory: directory.appending(path: "skills"), bundledDirectory: nil, defaults: defaults)
        let hub = ToolHub(defaults: defaults, hasSecret: { _ in false })
        let active = "remote." + catalog.selectionID
        for (scope, estimate) in [(active, true), (active, false), ("local", false)] {
            let snapshot = ChatSnapshot(items: [ChatItem(user: true, text: "Вопрос"), ChatItem(user: false, text: "Ответ")],
                                        contextStart: 0, currentScope: scope, memory: .init(), usage: 2048,
                                        generating: false, usageIsEstimate: estimate)
            try await save(snapshot, to: ChatStore(directory: history))
            let restored = ChatSession(catalog: catalog, skills: skills, hub: hub, defaults: defaults,
                                       store: ChatStore(directory: history))
            XCTAssertEqual(restored.contextUsage?.tokens, scope == active ? 2048 : nil)
            if scope == active {
                XCTAssertEqual(restored.configuration?.remote?.base, "")
                XCTAssertEqual(restored.configuration?.remoteEndpointIdentity, ModelCatalog.endpointIdentity(profile))
                XCTAssertEqual(restored.selectedRemote?.model, profile.model)
            }
            XCTAssertEqual(restored.usageIsEstimate, estimate)
            await restored.saveForBackground()
            XCTAssertEqual(try ChatStore(directory: history).load()?.usageIsEstimate, estimate)
        }
    }

    @MainActor func testBoundCloudProfileUsesItsProviderAndHonorsRemoval() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        var keys: [String: String] = [:]
        let credential = ProviderCredential(read: { keys[$0] }, write: { key, account in keys[account] = key })
        let catalog = ModelCatalog(defaults: defaults, directory: directory, temporaryDirectory: directory, credential: credential)
        let first = CloudDiscovery.inferred(base: "https://first.example/v1", model: "fixture-a")
        let firstID = try catalog.saveProvider(first, newKey: "fixture-key-a", name: "First", editing: nil)
        let issued = catalog.remoteProfile
        let endpointIdentity = try XCTUnwrap(ModelCatalog.endpointIdentity(issued))
        var stored = issued
        stored.base = ""
        stored.providerSession = nil

        let next = CloudDiscovery.inferred(base: "https://second.example/v1", model: "fixture-b")
        let nextID = try catalog.saveProvider(next, newKey: "fixture-key-b", name: "Second", editing: nil)
        try catalog.activateProvider(nextID)
        try catalog.selectRemote(catalog.remoteProfile)
        XCTAssertEqual(catalog.activeProviderID, nextID)
        let resolved = try XCTUnwrap(catalog.chatProfile(stored, endpointIdentity: endpointIdentity))
        XCTAssertEqual(resolved.base, first.base)
        XCTAssertEqual(resolved.model, first.model)
        XCTAssertEqual(try SavedProviderState.key(for: resolved, defaults: defaults, credential: credential, chatBound: true),
                       "fixture-key-a")
        XCTAssertThrowsError(try SavedProviderState.key(for: resolved, defaults: defaults, credential: credential))

        keys = keys.filter { $0.value != "fixture-key-a" }
        XCTAssertFalse(catalog.chatProviderAvailable(resolved, requiresKey: true))
        XCTAssertThrowsError(try SavedProviderState.key(for: resolved, defaults: defaults, credential: credential,
                                                        chatBound: true, requiresKey: true))
        try catalog.removeProvider(firstID)
        XCTAssertNil(catalog.chatProfile(stored, endpointIdentity: endpointIdentity))
        XCTAssertThrowsError(try SavedProviderState.key(for: resolved, defaults: defaults, credential: credential, chatBound: true))
    }

    @MainActor func testSwitchCloudModelsWithoutReenteringKeyAndRestoreSelection() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let legacy = #"{"base":"https://api.openai.com/v1","model":"gpt-6-luna","vision":true,"tools":true,"declaredThinking":"effort","reasoning":"none"}"#
        defaults.set(Data(legacy.utf8), forKey: "remoteProfile")
        var keys = [ProviderCredential.legacyAccount: "fixture"]
        var writes = 0
        let credential = ProviderCredential(read: { keys[$0] }, write: { value, account in
            writes += 1
            keys[account] = value
        })
        func makeCatalog() -> ModelCatalog {
            ModelCatalog(defaults: defaults, directory: directory, temporaryDirectory: directory, credential: credential)
        }
        let catalog = makeCatalog()
        let migrationWrites = writes
        let luna = catalog.remoteProfile
        XCTAssertTrue(luna.usesResponses)
        XCTAssertTrue(luna.vision && luna.tools)
        XCTAssertEqual(luna.reasoningLevels, [.automatic, .none, .low, .medium, .high, .xhigh, .max])
        XCTAssertFalse(catalog.isRemote)
        let chat = ChatSession(catalog: catalog, skills: SkillLibrary(directory: directory, defaults: defaults),
                               hub: ToolHub(defaults: defaults), defaults: defaults)
        try catalog.selectRemote(luna)
        chat.syncModel()
        let active = catalog.selectionID
        XCTAssertTrue(catalog.isRemote)
        XCTAssertEqual(chat.capabilities.thinking, .effort)
        XCTAssertEqual(chat.settings.effort, .none)
        chat.settings.effort = .high
        XCTAssertFalse(chat.supportsTemperature)
        let other = CloudDiscovery.inferred(base: luna.base, model: "gpt-5.6-luna")
        try catalog.selectRemote(other)
        chat.syncModel()
        XCTAssertNotEqual(active, catalog.selectionID)
        XCTAssertEqual(chat.settings.effort, .none)
        let restored = makeCatalog()
        XCTAssertTrue(restored.isRemote)
        XCTAssertEqual(restored.remoteProfile.model, other.model)
        try catalog.selectRemote(luna)
        chat.syncModel()
        XCTAssertEqual(chat.settings.effort, .high)
        catalog.selection = "local"
        chat.syncModel()
        XCTAssertFalse(catalog.isRemote)
        XCTAssertEqual(catalog.remoteProfile.model, luna.model)
        let local = makeCatalog()
        XCTAssertFalse(local.isRemote)
        try local.selectRemote(local.remoteProfile)
        XCTAssertEqual(local.selectionID, active)
        XCTAssertEqual(writes, migrationWrites)
    }

    @MainActor func testProviderChangeInvalidatesPreviousCatalogAndKey() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        var keys = [ProviderCredential.legacyAccount: "fixture"]
        let credential = ProviderCredential(read: { keys[$0] }, write: { keys[$1] = $0 })
        let first = CloudDiscovery.inferred(base: "https://api.openai.com/v1", model: "gpt-6-luna")
        func makeCatalog() -> ModelCatalog {
            ModelCatalog(defaults: defaults, directory: directory, temporaryDirectory: directory, credential: credential)
        }
        defaults.set(try JSONEncoder().encode(first), forKey: "remoteProfile")
        defaults.set(try JSONEncoder().encode([first]), forKey: "cloudModels")
        let catalog = makeCatalog()
        try catalog.saveProvider(first, newKey: nil)
        XCTAssertTrue(catalog.hasProviderKey)
        XCTAssertEqual(catalog.cloudModels.map(\.model), [first.model])
        try catalog.selectRemote(first)
        var wrong = first
        wrong.model = "text-embedding-3-small"
        XCTAssertThrowsError(try catalog.selectRemote(wrong))
        let second = CloudDiscovery.inferred(base: "https://example.net/v1", model: "custom")
        try catalog.saveProvider(second, newKey: nil)
        XCTAssertTrue(keys.isEmpty)
        XCTAssertFalse(catalog.hasProviderKey)
        XCTAssertFalse(catalog.isRemote)
        XCTAssertTrue(catalog.cloudModels.isEmpty)
        XCTAssertThrowsError(try catalog.selectRemote(first))
        XCTAssertEqual(makeCatalog().remoteProfile.model, second.model)
    }
}

extension ChatStoreTests {
    @MainActor func testRefreshedCatalogRetiresOldSelectionAndKeepsManualIDs() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        var keys: [String: String] = [:]
        let credential = ProviderCredential(read: { keys[$0] }, write: { keys[$1] = $0 })
        let catalog = ModelCatalog(defaults: defaults, directory: directory, temporaryDirectory: directory, cachesDirectory: directory, credential: credential)
        let base = "https://fixture.example/v1"
        let connection = CloudDiscovery.inferred(base: base, model: "")
        let id = try catalog.saveProvider(connection, newKey: "fixture-first", name: "Desktop", editing: nil)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SavedProviderFixtureProtocol.self]
        try await catalog.refreshCloudModels(for: id, configuration: configuration)
        let original = try XCTUnwrap(catalog.cloudModels.first)
        try catalog.selectRemote(original, providerID: id)
        let snapshot = catalog.remoteProfile
        XCTAssertTrue(catalog.isRemote)
        configuration.protocolClasses = [SwitchedModelFixture.self]
        try await catalog.refreshCloudModels(for: id, configuration: configuration)
        XCTAssertFalse(catalog.isRemote)
        XCTAssertEqual(catalog.cloudModels.map(\.model), ["new-local-id"])
        XCTAssertEqual(catalog.cloudModels.first?.displayName, "Локальная модель")
        XCTAssertThrowsError(try catalog.selectRemote(original, providerID: id))
        XCTAssertThrowsError(try SavedProviderState.key(for: snapshot, defaults: defaults, credential: credential))

        let manual = CloudDiscovery.inferred(base: base, model: "custom-unlisted")
        try catalog.saveProvider(manual, newKey: nil, name: "Desktop", editing: id)
        try catalog.selectRemote(manual, providerID: id)
        try await catalog.refreshCloudModels(for: id, configuration: configuration)
        XCTAssertTrue(catalog.isRemote)
        XCTAssertEqual(catalog.remoteProfile.model, manual.model)
    }

    @MainActor func testSameEndpointSeparatesKeysModelsAndStaleSnapshots() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        var keys: [String: String] = [:]
        let credential = ProviderCredential(read: { keys[$0] }, write: { keys[$1] = $0 })
        let catalog = ModelCatalog(defaults: defaults, directory: directory, temporaryDirectory: directory, cachesDirectory: directory, credential: credential)
        var profile = RemoteProfile()
        profile.base = "https://fixture.example/v1"

        let first = try catalog.saveProvider(profile, newKey: "fixture-first", name: "First", editing: nil)
        let second = try catalog.saveProvider(profile, newKey: "fixture-second", name: "Second", editing: nil)
        XCTAssertEqual(catalog.activeProviderID, first)
        XCTAssertFalse(catalog.isRemote)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SavedProviderFixtureProtocol.self]
        try await catalog.refreshCloudModels(for: first, configuration: configuration)
        try await catalog.refreshCloudModels(for: second, configuration: configuration)
        let firstModel = try XCTUnwrap(catalog.providers.first { $0.id == first }?.models.first)
        let secondModel = try XCTUnwrap(catalog.providers.first { $0.id == second }?.models.first)
        XCTAssertEqual(firstModel.model, "model-for-first")
        XCTAssertEqual(secondModel.model, "model-for-second")
        XCTAssertEqual(catalog.activeProviderID, first)
        XCTAssertFalse(catalog.isRemote)

        try catalog.selectRemote(firstModel, providerID: first)
        let firstSnapshot = catalog.remoteProfile
        XCTAssertEqual(try SavedProviderState.key(for: firstSnapshot, defaults: defaults, credential: credential), "fixture-first")
        XCTAssertThrowsError(try catalog.selectRemote(firstModel, providerID: second))
        try catalog.selectRemote(secondModel, providerID: second)
        let secondSnapshot = catalog.remoteProfile
        XCTAssertEqual(try SavedProviderState.key(for: secondSnapshot, defaults: defaults, credential: credential), "fixture-second")
        XCTAssertThrowsError(try SavedProviderState.key(for: firstSnapshot, defaults: defaults, credential: credential))

        var movedProfile = profile
        movedProfile.base = "https://other.example/v1"
        try catalog.saveProvider(movedProfile, newKey: nil, name: "First moved", editing: first)
        XCTAssertFalse(catalog.hasKey(for: first))
        XCTAssertEqual(catalog.activeProviderID, second)
        XCTAssertTrue(catalog.isRemote)
        XCTAssertEqual(try SavedProviderState.key(for: secondSnapshot, defaults: defaults, credential: credential), "fixture-second")
        try catalog.removeProvider(second)
        XCTAssertFalse(catalog.isRemote)
        XCTAssertEqual(catalog.activeProviderID, first)
        XCTAssertTrue(keys.isEmpty)
        XCTAssertThrowsError(try SavedProviderState.key(for: secondSnapshot, defaults: defaults, credential: credential))
    }

    @MainActor func testMigratesLegacyProfileKeyAndModelSettings() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let profile = CloudDiscovery.inferred(base: "https://api.openai.com/v1", model: "gpt-4o")
        defaults.set(try JSONEncoder().encode(profile), forKey: "remoteProfile")
        defaults.set(try JSONEncoder().encode([profile]), forKey: "cloudModels")
        defaults.set(ModelCatalog.remote, forKey: "selectedModel")
        var keys = [ProviderCredential.legacyAccount: "fixture-legacy"]
        let credential = ProviderCredential(read: { keys[$0] }, write: { keys[$1] = $0 })
        let catalog = ModelCatalog(defaults: defaults, directory: directory, temporaryDirectory: directory, cachesDirectory: directory, credential: credential)
        let id = try XCTUnwrap(catalog.activeProviderID)

        XCTAssertEqual(catalog.providers.map(\.name), ["OpenAI"])
        XCTAssertTrue(catalog.hasKey(for: id))
        XCTAssertTrue(catalog.isRemote)
        XCTAssertEqual(catalog.selectionID, GenerationSettings.key(fileID: ModelCatalog.remote, remote: profile))
        XCTAssertEqual(catalog.cloudModels.map(\.model), [profile.model])
        XCTAssertNil(keys[ProviderCredential.legacyAccount])
        XCTAssertEqual(try SavedProviderState.key(for: catalog.remoteProfile, defaults: defaults, credential: credential), "fixture-legacy")
        let reopened = ModelCatalog(defaults: defaults, directory: directory, temporaryDirectory: directory, cachesDirectory: directory, credential: credential)
        XCTAssertEqual(reopened.activeProviderID, id)
        XCTAssertEqual(reopened.cloudModels, catalog.cloudModels)
        XCTAssertTrue(reopened.isRemote)
    }
}

private final class SwitchedModelFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = #"{"data":[{"id":"new-local-id","owned_by":"noikos","name":"Локальная модель"}]}"#
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class SavedProviderFixtureProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        let model: String?
        switch (url.absoluteString, request.value(forHTTPHeaderField: "Authorization")) {
        case ("https://api.openai.com/v1/models", "Bearer fixture-openai"): model = "gpt-4o"
        case ("https://api.deepseek.com/v1/models", "Bearer fixture-deepseek"): model = "deepseek-chat"
        case ("https://fixture.example/v1/models", "Bearer fixture-first"): model = "model-for-first"
        case ("https://fixture.example/v1/models", "Bearer fixture-second"): model = "model-for-second"
        default: model = nil
        }
        let response = HTTPURLResponse(url: url, statusCode: model == nil ? 403 : 200,
                                       httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let model { client?.urlProtocol(self, didLoad: Data("{\"data\":[{\"id\":\"\(model)\"}]}".utf8)) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
