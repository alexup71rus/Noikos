import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Noikos

final class FolderChangesTests: XCTestCase {
    func testLibraryDisplayNameFollowsTheRootID() {
        let local = DocumentSource.local
        let external = DocumentSource(id: "source-picked", name: "Library", kind: .folder, enabled: true, bookmark: nil)
        XCTAssertEqual(ChatFolder(local, fromLibrary: true).name, "Документы Noikos")
        XCTAssertEqual(DocumentSource.displayName(for: "local/plan.txt", source: local.name), local.displayName)
        XCTAssertEqual(ChatFolder(external, fromLibrary: true).name, "Library")
        XCTAssertEqual(DocumentSource.displayName(for: "source-picked/plan.txt", source: external.name), "Library")
    }

    #if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
    func testMainLibraryHasAStableCacheNameAndCustomRootsAreIsolated() {
        let local = ReadOnlyLibrary.indexDatabase(for: ReadOnlyLibrary.defaultURL)
        let first = ReadOnlyLibrary.indexDatabase(for: FileManager.default.temporaryDirectory.appending(path: "First"))
        let second = ReadOnlyLibrary.indexDatabase(for: FileManager.default.temporaryDirectory.appending(path: "Second"))
        XCTAssertEqual(local.lastPathComponent, "Library.sqlite3")
        XCTAssertNotEqual(first, second)
        XCTAssertNotEqual(local, first)
    }

    static let samplePNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"

    @MainActor
    func testPhotoSurvivesRelocationAndMetadataChangesButNotReplacement() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appending(path: "OldContainer")
        let updated = root.appending(path: "NewContainer")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: false)
        let png = try XCTUnwrap(Data(base64Encoded: Self.samplePNG))
        try png.write(to: library.appending(path: "old.png"))
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let documents = DocumentSources(defaults: defaults, localURL: library, indexURL: root.appending(path: "index.sqlite"))
        var evidence: FileEvidence?
        _ = try await documents.execute(name: "library_read", path: "local/old.png", query: "", offset: 0) { evidence = $0 }
        let reference = try XCTUnwrap(evidence)
        try FileManager.default.moveItem(at: library, to: updated)
        let file = updated.appending(path: "old.png")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertEqual(try ReadOnlyLibrary.photoData(for: reference, source: .local, localURL: updated), png)
        try png.write(to: file, options: .atomic)
        XCTAssertThrowsError(try ReadOnlyLibrary.photoData(for: reference, source: .local, localURL: updated))
    }

    @MainActor
    func testFolderPhotoSearchUsesTheNameAndNoPixelContent() async throws {
        let local = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: local) }
        let library = local.appending(path: "Photos")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: false)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let documents = DocumentSources(defaults: defaults, localURL: library, indexURL: local.appending(path: "photos.sqlite"))
        let file = library.appending(path: "Сиреневый двор.png")
        try XCTUnwrap(Data(base64Encoded: Self.samplePNG)).write(to: file)
        let hits = try await documents.searchDocuments("сиреневый двор", sources: [.local], limit: 6)
        XCTAssertFalse(hits.incomplete)
        XCTAssertEqual(hits.files.map(\.path), ["local/Сиреневый двор.png"])
        XCTAssertNil(hits.files.first?.line)
        let response = try await documents.executeInFolder(.local, name: "library_search", path: "",
            query: "сиреневый", offset: 0, cursor: "", resultBytes: 2_500)
        XCTAssertTrue(response.contains("Сиреневый двор.png"))
        XCTAssertFalse(response.contains("iVBOR"))
        try FileManager.default.removeItem(at: file)
        let removed = try await documents.searchDocuments("двор", sources: [.local], limit: 6)
        XCTAssertTrue(removed.files.isEmpty)
    }

    @MainActor
    func testLibraryImagesKeepOnlyScopedReferencesInTheChat() async throws {
        let root = try temporaryFolder()
        let suite = "LibraryImages." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let library = root.appending(path: "Library", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: false)
        let png = try XCTUnwrap(Data(base64Encoded: Self.samplePNG))
        let image = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil).flatMap {
            CGImageSourceCreateImageAtIndex($0, 0, nil)
        })
        let jpeg = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let first = library.appending(path: "a.png")
        let second = library.appending(path: "b.jpg")
        try png.write(to: first)
        try (jpeg as Data).write(to: second)
        try XCTUnwrap(Data(base64Encoded: "UklGRhwAAABXRUJQVlA4TA8AAAAvAAAAAAcQ/Y/+ByKi/wEA")).write(to: library.appending(path: "c.webp"))
        let outside = root.appending(path: "outside.png")
        try png.write(to: outside)
        try FileManager.default.createSymbolicLink(at: library.appending(path: "link.png"), withDestinationURL: outside)

        let documents = DocumentSources(defaults: defaults, localURL: library, indexURL: root.appending(path: "index.sqlite"))
        var gallery: [FileEvidence] = []
        let modelResult = try await documents.execute(name: "library_read", path: "local/a.png", query: "", offset: 0) {
            gallery.append($0)
        }
        let response = try decode(modelResult)
        XCTAssertEqual(Set(response.keys), ["kind", "text"])
        XCTAssertEqual(response["kind"] as? String, "image")
        XCTAssertTrue(FileEvidence.fromResult(modelResult, tool: "library_read").isEmpty)
        _ = try await documents.executeInFolder(.local, name: "library_read", path: "b.jpg", query: "",
                                                offset: 0, cursor: "", resultBytes: 500) { gallery.append($0) }
        _ = try await documents.executeInFolder(.local, name: "library_read", path: "c.webp", query: "",
                                                offset: 0, cursor: "", resultBytes: 500) { gallery.append($0) }
        XCTAssertEqual(gallery.map(\.path), ["local/a.png", "local/b.jpg", "local/c.webp"])
        XCTAssertEqual(gallery.map { $0.photo?.fromChatFolder }, [false, true, true])
        for photo in gallery {
            let bytes = try ReadOnlyLibrary.photoData(for: photo, source: .local, localURL: library)
            XCTAssertNotNil(CGImageSourceCreateWithData(bytes as CFData, nil))
        }

        var reply = ChatItem(user: false)
        let textFiles = (0..<16).map { FileEvidence(source: "Library", path: "local/\($0).md", line: nil, text: "excerpt", read: false) }
        reply.recordFiles(textFiles)
        reply.recordFiles(gallery)
        reply.recordFiles(gallery)
        XCTAssertEqual(reply.fileEvidence, textFiles + gallery)
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: library.path)), ["a.png", "b.jpg", "c.webp", "link.png"])

        await rejects { _ = try await documents.execute(name: "library_read", path: "local/link.png", query: "", offset: 0) }
        await rejects { _ = try await documents.execute(name: "library_read", path: "local/../outside.png", query: "", offset: 0) }
        try png.write(to: first, options: .atomic)
        let previous = try XCTUnwrap(gallery.first)
        await rejects { _ = try ReadOnlyLibrary.photoData(for: previous, source: .local, localURL: library) }
        try documents.setEnabled(false, id: DocumentSource.localID)
        await rejects { _ = try await documents.execute(name: "library_read", path: "local/a.png", query: "", offset: 0) }
    }
    #endif

    @MainActor
    func testUnavailableChatFolderKeepsTheChatUsableAndScoped() async throws {
        let root = try temporaryFolder()
        let suite = "FolderChanges." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let model = ModelFile(title: "Test", repo: "fixture/test", file: "test.litertlm",
                              size: 8, sha256: String(repeating: "a", count: 64), family: .gemma4)
        let models = root.appending(path: "Models")
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: false)
        try model.weight.format.header.write(to: model.weight.localURL(in: models))
        defaults.set(try JSONEncoder().encode([model]), forKey: "modelIndex")
        defaults.set(model.id, forKey: "selectedModel")
        let catalog = ModelCatalog(defaults: defaults, directory: models, temporaryDirectory: root, cachesDirectory: root,
                                   credential: .init(read: { _ in nil }, write: { _, _ in XCTFail("Unexpected key write") }))
        let skills = SkillLibrary(directory: root.appending(path: "Skills"), bundledDirectory: nil, defaults: defaults)
        let kiwix = KiwixStore(directory: root.appending(path: "Kiwix"), defaults: defaults)
        let hub = ToolHub(defaults: defaults, kiwix: kiwix, searchDatabase: root.appending(path: "search.sqlite"),
                          documentDirectory: root.appending(path: "Library"), hasSecret: { _ in false })
        let engine = FolderReplyEngine()
        let chat = ChatSession(catalog: catalog, skills: skills, hub: hub, engine: engine, defaults: defaults,
                               studioAdapterDirectory: root.appending(path: "Adapters"))
        defer { chat.stop() }
        let deadline = ContinuousClock.now.advanced(by: .seconds(6))
        while catalog.checkingModel && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(catalog.checkingModel)

        let id = UUID()
        chat.bindFolder(to: id, defaults: defaults)
        chat.selectFolder(.local)

        let library = hub.documents.localURL
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        chat.setFolderEditing(true)
        try hub.documents.setEnabled(false, id: DocumentSource.localID)
        chat.draft = "Что в плане?"
        chat.send()
        let responseDeadline = ContinuousClock.now.advanced(by: .seconds(6))
        while chat.busy && ContinuousClock.now < responseDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(chat.items.last?.text, "Ответ без файлов.")
        XCTAssertTrue(chat.items.last?.fileSearchNote?.contains("Папка чата недоступна") == true)
        XCTAssertTrue(chat.items.last?.fileEvidence?.isEmpty == true)
        XCTAssertEqual(ChatFolder.saved(for: id, in: defaults), chat.chatFolder)
        XCTAssertEqual(chat.chatFolder?.allowsEdits, true)
        XCTAssertFalse(chat.folderTools([.object("library_read", "Читать файл", ["path"])]).contains {
            ToolGroup.files.includes($0) || FolderChanges.handles($0.name)
        })

        try hub.documents.setEnabled(true, id: DocumentSource.localID)
        XCTAssertEqual(chat.selectedFolder, .local)
        XCTAssertTrue(chat.availableTools.contains { FolderChanges.handles($0.name) })
    }

    @MainActor
    func testPreviewCreatesNothingAndApprovedBatchCreatesSubfolders() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }

        let plan = try await prepareWrite(root, [("план/первый.txt", "Привет"), ("план/day/second.md", "")])
        XCTAssertEqual(plan.files.map(\.path), ["план/первый.txt", "план/day/second.md"])
        XCTAssertTrue(plan.files.allSatisfy { $0.before == nil })
        XCTAssertEqual(plan.files.map(\.after), ["Привет", ""])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)

        let output = try await plan.apply()
        let result = try decode(output)
        XCTAssertEqual(result["status"] as? String, "applied")
        XCTAssertEqual(try String(contentsOf: root.appending(path: "план/первый.txt"), encoding: .utf8), "Привет")
        XCTAssertEqual(try Data(contentsOf: root.appending(path: "план/day/second.md")), Data())
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "план").path)
            .contains(where: { $0.hasPrefix(".noikos-change-") }))
    }

    @MainActor
    func testExactEditPreservesBOMLineEndingsAndMode() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "notes.txt")
        let bom = Data([0xef, 0xbb, 0xbf])
        let original = bom + Data("first\r\nThe exact note\r\nlast\r\n".utf8)
        try original.write(to: url)
        XCTAssertEqual(chmod(url.path, 0o640), 0)

        let plan = try await prepareEdit(root, path: "notes.txt", old: "exact note", new: "approved")
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(plan.files.first?.before, "\u{feff}first\r\nThe exact note\r\nlast\r\n")
        XCTAssertEqual(plan.files.first?.after, "\u{feff}first\r\nThe approved\r\nlast\r\n")

        let result = try decode(try await plan.apply())
        XCTAssertEqual(result["status"] as? String, "applied")
        XCTAssertEqual(try Data(contentsOf: url), bom + Data("first\r\nThe approved\r\nlast\r\n".utf8))
        var info = stat()
        XCTAssertEqual(lstat(url.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o640)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["notes.txt"])

        try Data("aaa".utf8).write(to: url)
        await rejects { _ = try await prepareEdit(root, path: "notes.txt", old: "aa", new: "x") }
        try Data("e\u{301}".utf8).write(to: url)
        await rejects { _ = try await prepareEdit(root, path: "notes.txt", old: "é", new: "x") }
        await rejects { _ = try await prepareEdit(root, path: "notes.txt", old: "", new: "x") }
        try Data([0xff, 0xfe, 0x00]).write(to: url)
        await rejects { _ = try await prepareEdit(root, path: "notes.txt", old: "x", new: "y") }
    }

    @MainActor
    func testConflictsAndCancellationPreserveOtherChanges() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appending(path: "notes.txt")
        try Data("old".utf8).write(to: url)
        let edit = try await prepareEdit(root, path: "notes.txt", old: "old", new: "approved")
        try Data("someone saved this".utf8).write(to: url)
        await rejects { _ = try await edit.apply() }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "someone saved this")

        let batch = try await prepareWrite(root, [("first.txt", "first"), ("second.txt", "second")])
        try Data("other new file".utf8).write(to: root.appending(path: "second.txt"))
        await rejects { _ = try await batch.apply() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "first.txt").path))
        XCTAssertEqual(try String(contentsOf: root.appending(path: "second.txt"), encoding: .utf8), "other new file")

        let cancelled = try await prepareWrite(root, [("cancelled/new.txt", "no changes")])
        let task = Task { try await cancelled.apply() }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled write unexpectedly returned success")
        } catch is CancellationError { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "cancelled").path))
    }

    @MainActor
    func testRejectsHiddenAliasesAndReplacedParentDirectories() async throws {
        let base = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appending(path: "selected", directoryHint: .isDirectory)
        let outside = base.appending(path: "outside", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let outsideFile = outside.appending(path: "private.txt")
        try Data("outside".utf8).write(to: outsideFile)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "directory-link"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: root.appending(path: "file-link.txt"), withDestinationURL: outsideFile)
        try FileManager.default.linkItem(at: outsideFile, to: root.appending(path: "hard-link.txt"))
        let hidden = root.appending(path: "FinderHidden")
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: false)
        XCTAssertEqual(chflags(hidden.path, UInt32(UF_HIDDEN)), 0)

        for path in ["../outside/new.txt", "/absolute.txt", "a//b.txt", ".hidden.txt", "a/.hidden/b.txt",
                     "directory-link/new.txt", "FinderHidden/new.txt"] {
            await rejects { _ = try await prepareWrite(root, [(path, "rejected")]) }
        }
        for path in ["file-link.txt", "hard-link.txt", "directory-link/private.txt"] {
            await rejects { _ = try await prepareEdit(root, path: path, old: "outside", new: "rejected") }
        }
        await rejects { _ = try await prepareWrite(root, [("a.txt", "x"), ("A.TXT", "y")]) }
        await rejects { _ = try await prepareWrite(root, [("a", "x"), ("a/b", "y")]) }

        let missing = root.appending(path: "missing-library")
        await rejects { _ = try await prepareWrite(missing, [("safe.txt", "preview only")]) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))

        let subfolder = root.appending(path: "work", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: false)
        let prepared = try await prepareWrite(root, [("work/new.txt", "rejected")])
        try FileManager.default.moveItem(at: subfolder, to: root.appending(path: "former-work"))
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: false)
        await rejects { _ = try await prepared.apply() }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: subfolder.path).isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), ["private.txt"])
        XCTAssertEqual(try String(contentsOf: outsideFile, encoding: .utf8), "outside")
    }

    @MainActor
    func testLateFilesystemFailureReportsAppliedAndUntouchedFiles() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let blocked = root.appending(path: "blocked", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
        let plan = try await prepareWrite(root, [("first.txt", "applied"), ("blocked/second.txt", "blocked"),
                                                  ("third.txt", "not attempted")])

        XCTAssertEqual(chflags(blocked.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(blocked.path, 0) }
        let raw = try await plan.apply()
        let outcome = try decode(raw)
        XCTAssertEqual(outcome["status"] as? String, "partial")
        let files = try XCTUnwrap(outcome["files"] as? [[String: String]])
        XCTAssertEqual(files.compactMap { $0["status"] }, ["created", "failed", "not_applied"])
        XCTAssertEqual(try String(contentsOf: root.appending(path: "first.txt"), encoding: .utf8), "applied")
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "blocked/second.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appending(path: "third.txt").path))
    }

    @MainActor
    private func prepareWrite(_ root: URL, _ entries: [(String, String)]) async throws -> FolderChanges {
        let arguments = entries.map { ["path": $0.0, "text": $0.1] }
        return try await FolderChanges.prepare(ToolCall(name: "write_files", arguments: ["files": arguments]),
                                               folder: .local, localURL: root)
    }

    @MainActor
    private func prepareEdit(_ root: URL, path: String, old: String, new: String) async throws -> FolderChanges {
        try await FolderChanges.prepare(ToolCall(name: "edit_file", arguments: ["path": path, "old_text": old, "new_text": new]),
                                        folder: .local, localURL: root)
    }

    @MainActor
    private func rejects(_ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("Expected write to be rejected", file: (file), line: line)
        } catch { }
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    private func decode(_ source: String) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(source.utf8)) as? [String: Any])
    }
}

private actor FolderReplyEngine: ChatInference {
    func unload() {}

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        let prompt = messages.last?.text ?? ""
        XCTAssertTrue(prompt.contains("Папка чата недоступна"))
        XCTAssertTrue(prompt.contains("Что в плане?"))
        XCTAssertFalse(tools.contains { ToolGroup.files.includes($0) || FolderChanges.handles($0.name) })
        let answer = "Ответ без файлов."
        onText(answer)
        return Reply(text: answer)
    }
}
