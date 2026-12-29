import Foundation
import os
import UIKit
import XCTest
@testable import SuperGem

final class DocumentLibraryTests: XCTestCase {
    @MainActor func testMigrationAndRemovalKeepDefaultLibraryAndPersistSettings() async throws {
        let suite = "DocumentLibraryTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let bookmark = Data([1, 2, 3])
        defaults.set(bookmark, forKey: "tools.library.bookmark")
        defaults.set("Папка из Файлов", forKey: "tools.library.name")

        let store = DocumentSources(defaults: defaults)
        let migrated = try XCTUnwrap(store.sources.first(where: { !$0.isLocal }))
        XCTAssertEqual(store.enabledCount, 1)
        XCTAssertTrue(migrated.enabled)
        XCTAssertEqual(migrated.bookmark, bookmark)
        XCTAssertEqual(migrated.name, "Папка из Файлов")
        XCTAssertNil(defaults.data(forKey: "tools.library.bookmark"))

        try store.setEnabled(false, id: DocumentSource.localID)
        try store.remove(migrated.id)
        let reopened = DocumentSources(defaults: defaults)
        XCTAssertEqual(reopened.sources.map(\.id), [DocumentSource.localID])
        XCTAssertEqual(reopened.enabledCount, 0)
    }

    func testSearchContinuesPastHundredsOfFilesAndResumesWithinOneFile() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for index in 0..<350 {
            try "Другая запись".write(to: directory.appendingPathComponent(String(format: "%04d.txt", index)),
                                     atomically: false, encoding: .utf8)
        }
        let file = directory.appendingPathComponent("Последний.txt")
        try (1...14).map { "Маяк \($0)" }.joined(separator: "\n").write(to: file, atomically: false, encoding: .utf8)
        let missing = DocumentSource(id: "source-" + UUID().uuidString.lowercased(), name: "Недоступная папка",
                                     kind: .folder, enabled: true, bookmark: Data([1, 2, 3]))

        var cursor = ""
        var lines: [Int] = []
        var pages = 0
        repeat {
            let page = try execute("library_search", query: "маяк", cursor: cursor, sources: [missing, .local], in: directory)
            if pages == 0 {
                XCTAssertEqual((page["unavailable"] as? [[String: String]])?.first?["path"], missing.id)
            }
            let matches = try XCTUnwrap(page["matches"] as? [[String: Any]])
            XCTAssertTrue(matches.allSatisfy { $0["path"] as? String == "local/Последний.txt" })
            lines.append(contentsOf: matches.compactMap { $0["line"] as? Int })
            cursor = page["next_cursor"] as? String ?? ""
            XCTAssertEqual(page["truncated"] as? Bool, !cursor.isEmpty)
            pages += 1
        } while !cursor.isEmpty && pages < 20

        XCTAssertEqual(lines, Array(1...14))
        XCTAssertTrue(cursor.isEmpty)
        XCTAssertGreaterThan(pages, 1)
    }

    func testListAndReadUseContainedPathsAndExplicitOffsets() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("Встречи", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appendingPathComponent("Заметки #1.txt")
        try (String(repeating: "а", count: 6_000) + "хвост текста").write(to: file, atomically: false, encoding: .utf16)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("link.txt"), withDestinationURL: file)

        let rootList = try execute("library_list", in: directory)
        XCTAssertEqual((rootList["entries"] as? [[String: String]])?.first?["path"], "local")
        let folderList = try execute("library_list", path: "local", in: directory)
        XCTAssertEqual((folderList["entries"] as? [[String: String]])?.map { $0["path"] }, ["local/Встречи"])
        let files = try execute("library_list", path: "local/Встречи", in: directory)
        let path = try XCTUnwrap((files["entries"] as? [[String: String]])?.first?["path"])
        XCTAssertEqual(path, "local/Встречи/Заметки #1.txt")

        let first = try execute("library_read", path: path, in: directory)
        let offset = try XCTUnwrap(first["next_offset"] as? Int)
        XCTAssertEqual(offset, 6_000)
        let second = try execute("library_read", path: path, offset: offset, in: directory)
        XCTAssertEqual(second["text"] as? String, "хвост текста")
        XCTAssertTrue(second["next_offset"] is NSNull)
        XCTAssertThrowsError(try execute("library_read", path: "local/../Встречи/Заметки #1.txt", in: directory))
        XCTAssertThrowsError(try execute("library_read", path: "local/link.txt", in: directory))
        let search = try execute("library_search", query: "хвост", in: directory)
        XCTAssertEqual((search["matches"] as? [[String: Any]])?.compactMap { $0["path"] as? String }, [path])
    }

    func testTextPDFAndWorkbookAreSearchable() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pdf = directory.appendingPathComponent("Сводка.pdf")
        let page = CGRect(x: 0, y: 0, width: 400, height: 150)
        try UIGraphicsPDFRenderer(bounds: page).writePDF(to: pdf) { context in
            context.beginPage()
            ("Contract 705" as NSString).draw(at: CGPoint(x: 20, y: 24), withAttributes: [.font: UIFont.systemFont(ofSize: 41)])
            context.beginPage()
        }
        let workbook = try XCTUnwrap(Bundle(for: type(of: self)).url(forResource: "sample", withExtension: "xlsx"))
        try FileManager.default.copyItem(at: workbook, to: directory.appendingPathComponent("Показатели.xlsx"))

        let search = try execute("library_search", query: "705", in: directory)
        XCTAssertEqual((search["matches"] as? [[String: Any]])?.first?["path"] as? String, "local/Сводка.pdf")
        XCTAssertEqual(search["skipped_pdf_scan_pages"] as? Int, 1)
        XCTAssertEqual(search["partial"] as? Bool, true)
        let table = try execute("library_search", query: "Тула", in: directory)
        let match = (table["matches"] as? [[String: Any]])?.first
        XCTAssertEqual(match?["path"] as? String, "local/Показатели.xlsx")
        XCTAssertTrue((match?["text"] as? String)?.contains("42") == true)
    }

    @MainActor func testPDFReadReusesExtractionAndInvalidatesAfterChangeDeletionOrSourceToggle() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "DocumentLibraryTests.PDF." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let extractions = OSAllocatedUnfairLock(initialState: 0)
        let cache = ReadOnlyLibrary.PDFCache { url in
            extractions.withLock { $0 += 1 }
            return try Attachment.read(url).text
        }
        let documents = DocumentSources(defaults: defaults, localURL: directory, pdfCache: cache)
        let url = directory.appendingPathComponent("Report.pdf")
        let path = "local/Report.pdf"
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 320)

        func writePDF(_ heading: String) throws {
            let data = UIGraphicsPDFRenderer(bounds: bounds).pdfData { context in
                context.beginPage()
                let font = UIFont.systemFont(ofSize: 14)
                for line in 0..<12 {
                    ("\(heading) line \(line): item 123 and total 456" as NSString)
                        .draw(at: CGPoint(x: 10, y: 18 * line), withAttributes: [.font: font])
                }
            }
            try data.write(to: url, options: .atomic)
        }

        func read(_ offset: Int = 0) async throws -> [String: Any] {
            try await decoded(documents.execute(name: "library_read", path: path, query: "", offset: offset,
                                                resultBytes: 240))
        }

        try writePDF("First")
        let first = try await read()
        let offset = try XCTUnwrap(first["next_offset"] as? Int)
        let second = try await read(offset)
        XCTAssertFalse((second["text"] as? String ?? "").isEmpty)
        XCTAssertEqual(extractions.withLock { $0 }, 1)

        try writePDF("Updated")
        let changed = try await read()
        XCTAssertTrue((changed["text"] as? String ?? "").contains("Updated"))
        XCTAssertEqual(extractions.withLock { $0 }, 2)

        try documents.setEnabled(false, id: DocumentSource.localID)
        do {
            _ = try await read()
            XCTFail("Disabled source must not return cached text")
        } catch is SuperGemError {}
        try documents.setEnabled(true, id: DocumentSource.localID)
        _ = try await read()
        XCTAssertEqual(extractions.withLock { $0 }, 3)

        try FileManager.default.removeItem(at: url)
        do {
            _ = try await read()
            XCTFail("Deleted PDF must not return cached text")
        } catch is SuperGemError {}
        try writePDF("Restored")
        let restored = try await read()
        XCTAssertTrue((restored["text"] as? String ?? "").contains("Restored"))
        XCTAssertEqual(extractions.withLock { $0 }, 4)
        documents.clearPDFCache()
        _ = try await read()
        XCTAssertEqual(extractions.withLock { $0 }, 5)
    }

    func testReadFitsSerializedBudgetAndReassemblesWithoutSkippingText() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let filename = "Расходы.txt"
        let path = "local/" + filename
        let original = String(repeating: "Строка \"тест\" 👩🏽‍💻\n", count: 100) +
            "Итого: 123 456 ₽\n" + String(repeating: "Другой текст \\ и табуляция\t", count: 100)
        try original.write(to: directory.appendingPathComponent(filename), atomically: true, encoding: .utf8)

        var offset = 0
        var reassembled = ""
        for _ in 0..<20 {
            let result = try ReadOnlyLibrary.execute(name: "library_read", path: path, query: "", offset: offset,
                                                     cursor: "", sources: [.local], localURL: directory, resultBytes: 640)
            XCTAssertLessThanOrEqual(result.json.utf8.count, 640)
            let page = try decoded(result.json)
            XCTAssertEqual(page["path"] as? String, path)
            let fragment = try XCTUnwrap(page["text"] as? String)
            XCTAssertFalse(fragment.isEmpty)
            reassembled += fragment
            guard let next = page["next_offset"] as? Int else {
                XCTAssertEqual(page["truncated"] as? Bool, false)
                break
            }
            XCTAssertEqual(next, offset + fragment.count)
            XCTAssertEqual(page["truncated"] as? Bool, true)
            offset = next
        }
        XCTAssertEqual(reassembled, original)
    }

    func testCompactingFinalReadPageKeepsItResumableInActiveContextAndHistory() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = "local/Сводка.txt"
        let initialOffset = 25
        let original = String(repeating: "Строка из отчёта\n", count: 75) + "Итого: 123 456 ₽"
        try original.write(to: directory.appendingPathComponent("Сводка.txt"), atomically: true, encoding: .utf8)
        let call = ToolCall(name: "library_read", arguments: ["path": path, "offset": initialOffset])
        let page = try ReadOnlyLibrary.execute(name: call.name, path: path, query: "", offset: initialOffset, cursor: "",
                                               sources: [.local], localURL: directory)
        XCTAssertTrue(try decoded(page.json)["next_offset"] is NSNull)
        var turns = [
            Turn(role: "assistant", text: "", calls: [call]),
            Turn(role: "tool", text: page.json, callID: call.id)
        ]
        ContextMemory.compactActiveToolResults(&turns, limit: 4_096, includingLatest: false)
        XCTAssertEqual(turns[1].text, page.json)
        ContextMemory.compactActiveToolResults(&turns, limit: 4_096, includingLatest: true)
        XCTAssertEqual(turns[1].callID, call.id)

        for json in [turns[1].text, ContextMemory.toolResultForHistory(page.json, call: call, bytes: 480)] {
            let compacted = try decoded(json)
            XCTAssertEqual(compacted["path"] as? String, path)
            XCTAssertEqual(compacted["source"] as? String, try decoded(page.json)["source"] as? String)
            XCTAssertEqual(compacted["truncated"] as? Bool, true)
            let fragment = try XCTUnwrap(compacted["text"] as? String)
            let next = try XCTUnwrap(compacted["next_offset"] as? Int)
            XCTAssertEqual(next, initialOffset + fragment.count)
            XCTAssertGreaterThan(next, initialOffset)
            let continuation = try execute(call.name, path: path, offset: next, in: directory)
            XCTAssertEqual(fragment + (continuation["text"] as? String ?? ""), String(original.dropFirst(initialOffset)))
        }
    }

    func testQuestionKeepsQuoteFromMiddleWithoutSkippingDocumentText() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = "local/Отчёт.txt"
        let question = "Назови сумму расходов из отчёта."
        let padding = String(repeating: "Строка без цифр\n", count: 180)
        let original = padding + "Сумма расходов 3750 ₽.\n" + padding
        try original.write(to: directory.appendingPathComponent("Отчёт.txt"), atomically: true, encoding: .utf8)
        let call = ToolCall(name: "library_read", arguments: ["path": path])
        func read(_ bytes: Int) throws -> String {
            try ReadOnlyLibrary.execute(name: call.name, path: path, query: question, offset: 0, cursor: "",
                                        sources: [.local], localURL: directory, resultBytes: bytes).json
        }
        var turns = [Turn(role: "user", text: question), Turn(role: "assistant", text: "", calls: [call]),
                     Turn(role: "tool", text: try read(16_384), callID: call.id)]
        XCTAssertNil(try decoded(turns[2].text)["relevant_excerpt"])
        ContextMemory.compactActiveToolResults(&turns, limit: 4096, includingLatest: true)
        let fromHistory = ContextMemory.toolResultForHistory(turns[2].text, call: call, bytes: 450)
        for (json, budget) in [(try read(640), 640), (turns[2].text, 682), (fromHistory, 450)] {
            XCTAssertLessThanOrEqual(json.utf8.count, budget)
            let page = try decoded(json)
            let quote = try XCTUnwrap(page["relevant_excerpt"] as? [String: Any])
            XCTAssertEqual(quote["offset"] as? Int, padding.count)
            XCTAssertEqual(quote["text"] as? String, "Сумма расходов 3750 ₽.")
            let next = try XCTUnwrap(page["next_offset"] as? Int)
            XCTAssertEqual(page["text"] as? String, String(original.prefix(next)))
            XCTAssertLessThan(next, padding.count)
            let rest = try execute(call.name, path: path, offset: next, in: directory)
            XCTAssertEqual(rest["text"] as? String, String(original.dropFirst(next)))
        }
    }

    func testListAndSearchPaginationKeepEveryEntryAfterContextCompaction() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let filenames = (0..<18).map { String(format: "%02d", $0) + "-маяк.txt" }
        for name in filenames {
            try ("Длинное описание " + String(repeating: "до ", count: 25) + "Маяк " + String(repeating: "после ", count: 50))
                .write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }

        let list = ToolCall(name: "library_list", arguments: ["path": "local", "offset": 4])
        let listPage = try ReadOnlyLibrary.execute(name: list.name, path: "local", query: "", offset: 4, cursor: "",
                                                   sources: [.local], localURL: directory, resultBytes: 900)
        XCTAssertLessThanOrEqual(listPage.json.utf8.count, 900)
        let reduced = try decoded(ContextMemory.toolResultForHistory(listPage.json, call: list, bytes: 400))
        let listed = try XCTUnwrap(reduced["entries"] as? [[String: String]])
        let offset = try XCTUnwrap(reduced["next_offset"] as? Int)
        XCTAssertEqual(offset, 4 + listed.count)
        let more = try execute(list.name, path: "local", offset: offset, in: directory)
        let remaining = try XCTUnwrap(more["entries"] as? [[String: String]])
        XCTAssertEqual((listed + remaining).compactMap { $0["name"] }, Array(filenames.dropFirst(4)))

        var cursor = ""
        var matches: [String] = []
        for _ in 0..<30 {
            let search = ToolCall(name: "library_search", arguments: ["query": "маяк", "cursor": cursor])
            let result = try ReadOnlyLibrary.execute(name: search.name, path: "", query: "маяк", offset: 0, cursor: cursor,
                                                     sources: [.local], localURL: directory, resultBytes: 1_000)
            XCTAssertLessThanOrEqual(result.json.utf8.count, 1_000)
            let raw = try decoded(result.json)
            let compact = try decoded(ContextMemory.toolResultForHistory(result.json, call: search, bytes: 500))
            let entries = try XCTUnwrap(compact["matches"] as? [[String: Any]])
            XCTAssertEqual(entries.count, (raw["matches"] as? [[String: Any]])?.count)
            XCTAssertEqual(compact["next_cursor"] as? String, raw["next_cursor"] as? String)
            matches += entries.compactMap { entry in
                guard let path = entry["path"] as? String, let kind = entry["kind"] as? String else { return nil }
                return path + ":" + kind
            }
            guard let next = raw["next_cursor"] as? String else { cursor = ""; break }
            XCTAssertNotEqual(next, cursor)
            cursor = next
        }
        XCTAssertEqual(matches, filenames.flatMap { ["local/\($0):name", "local/\($0):content"] })
        XCTAssertTrue(cursor.isEmpty)
    }

    func testMCPCompactionKeepsStructuredValues() throws {
        let call = ToolCall(name: "mcp_call", arguments: ["server": "test", "tool": "report"])
        let report = try toolJSON([
            "structuredContent": ["amount": 123_456, "currency": "RUB"],
            "content": [["type": "text", "text": String(repeating: "Служебное описание. ", count: 300)]]
        ])
        var turns = [Turn(role: "assistant", text: "", calls: [call]), Turn(role: "tool", text: report, callID: call.id)]
        ContextMemory.compactActiveToolResults(&turns, limit: 4_096, includingLatest: true)
        let result = try decoded(turns[1].text)
        XCTAssertEqual(result["truncated"] as? Bool, true)
        let values = try XCTUnwrap(result["structuredContent"] as? [String: Any])
        XCTAssertEqual(values["amount"] as? Int, 123_456)
        XCTAssertEqual(values["currency"] as? String, "RUB")
    }

    private func decoded(_ json: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func execute(_ name: String, path: String = "", query: String = "", offset: Int = 0,
                         cursor: String = "", sources: [DocumentSource] = [.local], in directory: URL) throws -> [String: Any] {
        let result = try ReadOnlyLibrary.execute(name: name, path: path, query: query, offset: offset,
                                                cursor: cursor, sources: sources, localURL: directory)
        return try decoded(result.json)
    }
}
