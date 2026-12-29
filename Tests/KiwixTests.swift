import XCTest
@testable import SuperGem

final class KiwixTests: XCTestCase {
    func testTitleMatchKeepsInflectedPhrasesTogether() {
        func matches(_ title: String, _ query: String) -> Bool {
            KiwixStore.matchesTitle(title, terms: query.lowercased().split { !$0.isLetter && !$0.isNumber })
        }
        XCTAssertTrue(matches("Эйфелева башня", "Эйфелеву башня"))
        XCTAssertTrue(matches("Эйфелева башня", "высота Эйфелевой башни"))
        XCTAssertTrue(matches("Байкал", "Байкал озеро глубина"))
        XCTAssertFalse(matches("Эйфелева башня", "Эйфелева выставка"))
        XCTAssertFalse(matches("Байкал (автодорога)", "Байкал"))
        XCTAssertFalse(matches("Всемирная выставка (1889)", "Эйфелеву башня"))
    }
}

extension KiwixTests {
    private func sampleEntry() throws -> KiwixBook {
        let xml = """
        <feed xmlns="http://www.w3.org/2005/Atom"><totalResults>4</totalResults><startIndex>1</startIndex>
        <entry><title>Пример</title><name>wikipedia_ru_top</name><author><name>Автор</name></author>
        <summary>Тест &amp; данные</summary><language>rus</language><flavour>mini</flavour>
        <updated>2026-10-07T00:00:00Z</updated><tags>_category:wikipedia;_ftindex:yes</tags>
        <link type="application/x-zim" length="1024" href="https://lb.download.kiwix.org/zim/example.zim.meta4"/></entry>
        <entry><title>Другой</title><name>bad</name><link type="application/x-zim" length="1024" href="https://invalid.example/test.zim.meta4"/></entry>
        </feed>
        """
        let page = try KiwixCatalog.parse(Data(xml.utf8))
        XCTAssertEqual(page.next, 3)
        XCTAssertEqual(page.total, 4)
        XCTAssertEqual(page.books.count, 1)
        let book = try XCTUnwrap(page.books.first)
        XCTAssertEqual(book.series, "wikipedia_ru_top|mini")
        XCTAssertEqual(book.summary, "Тест & данные")
        XCTAssertTrue(book.indexed)
        XCTAssertEqual(book.issue, "10.2026")
        return book
    }

    func testDirectCatalogLinkUsesExistingMetalinkIdentity() throws {
        let xml = """
        <feed><totalResults>1</totalResults>
        <entry><title>Пример</title><name>wikipedia_ru_top</name><language>rus</language><flavour>mini</flavour>
        <link type="application/x-zim" length="1024" href="https://lb.download.kiwix.org/zim/example.zim"/>
        </entry></feed>
        """
        let current = try XCTUnwrap(KiwixCatalog.parse(Data(xml.utf8)).books.first)
        let legacy = try sampleEntry()
        XCTAssertEqual(current.id, legacy.id)
        XCTAssertEqual(current.series, legacy.series)
        XCTAssertEqual(current.metalink, legacy.metalink)
        XCTAssertThrowsError(try KiwixCatalog.parse(Data(xml.replacingOccurrences(of: "example.zim", with: "bad.txt").utf8)))
        XCTAssertTrue(try KiwixCatalog.parse(Data("<feed><totalResults>0</totalResults></feed>".utf8)).books.isEmpty)
    }

    func testCatalogUsesMetalinkDigestAndExactLength() throws {
        let entry = try sampleEntry()
        let xml = """
        <metalink><file name="example.zim"><size>3</size>
        <hash type="sha-256">ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad</hash>
        <pieces><hash>wrong</hash></pieces><url>http://example.org/example.zim</url>
        <url>https://example.org/example.zim</url><url>https://example.org/unrelated.zim</url></file></metalink>
        """
        let download = try KiwixCatalog.parseMetalink(Data(xml.utf8), book: entry)
        XCTAssertEqual(download.mirrors.map(\.absoluteString), ["https://example.org/example.zim", "https://lb.download.kiwix.org/zim/example.zim"])
        XCTAssertEqual(download.size, 3)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("abc".utf8).write(to: url)
        try KiwixStore.checkFile(url, against: download)
        try Data("def".utf8).write(to: url)
        XCTAssertThrowsError(try KiwixStore.checkFile(url, against: download))
        XCTAssertThrowsError(try KiwixCatalog.parseMetalink(Data(xml.replacingOccurrences(of: "example.zim", with: "x.zim").utf8), book: entry))
    }

    @MainActor func testLaunchForgetsMissingArchivesAndKeepsInstalledNeighbor() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let book = try sampleEntry()
        let missing = KiwixArchive(id: UUID(), book: book, title: book.label, size: book.size, indexed: true, enabled: true)
        let imported = KiwixArchive(id: UUID(), book: nil, title: "Импортирован", size: 1, indexed: false, enabled: true)
        let neighbor = KiwixArchive(id: UUID(), book: nil, title: "Сосед", size: 1, indexed: false, enabled: false)
        let file = folder.appendingPathComponent(neighbor.id.uuidString + ".zim")
        try Data([0]).write(to: file)
        try defaults.set(JSONEncoder().encode([missing, neighbor, imported]), forKey: "kiwix.archives")

        let store = KiwixStore(directory: folder, defaults: defaults)

        XCTAssertEqual(store.archives.map(\.id), [neighbor.id])
        XCTAssertEqual(store.enabledCount, 0)
        let persisted = try XCTUnwrap(defaults.data(forKey: "kiwix.archives"))
        XCTAssertEqual(try JSONDecoder().decode([KiwixArchive].self, from: persisted).map(\.id), [neighbor.id])
        XCTAssertEqual(try Data(contentsOf: file), Data([0]))

        let hub = ToolHub(defaults: defaults, kiwix: store, hasSecret: { _ in false })
        store.setEnabled(true, for: neighbor.id)
        XCTAssertTrue(hub.specs().contains(where: ToolGroup.kiwix.includes))
        store.setEnabled(false, for: neighbor.id)
        XCTAssertFalse(hub.specs().contains(where: ToolGroup.kiwix.includes))
        let reopened = KiwixStore(directory: folder, defaults: defaults)
        XCTAssertEqual(reopened.archives.first?.enabled, false)
        reopened.remove(neighbor)
        XCTAssertTrue(reopened.archives.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    @MainActor func testArchiveLookupFailureKeepsMetadataUntilStorageReturns() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let directory = folder.appendingPathComponent("Kiwix")
        let displaced = folder.appendingPathComponent("Displaced")
        let archive = KiwixArchive(id: UUID(), book: nil, title: "Архив", size: 1, indexed: false, enabled: true)
        let file = directory.appendingPathComponent(archive.id.uuidString + ".zim")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data([0]).write(to: file)
        let saved = try JSONEncoder().encode([archive])
        defaults.set(saved, forKey: "kiwix.archives")
        try FileManager.default.moveItem(at: directory, to: displaced)
        // A non-directory ancestor makes the lookup fail without losing the archive.
        try Data().write(to: directory)

        let store = KiwixStore(directory: directory, defaults: defaults)

        XCTAssertEqual(store.archives.map(\.id), [archive.id])
        XCTAssertEqual(defaults.data(forKey: "kiwix.archives"), saved)
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.moveItem(at: displaced, to: directory)
        store.refreshArchives()
        XCTAssertEqual(store.archives.map(\.id), [archive.id])
        XCTAssertEqual(try Data(contentsOf: file), Data([0]))
    }

    @MainActor func testDownloadCanRestartAfterInstalledFileDisappears() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let book = try sampleEntry()
        let archive = KiwixArchive(id: UUID(), book: book, title: book.label, size: book.size, indexed: true, enabled: true)
        let file = folder.appendingPathComponent(archive.id.uuidString + ".zim")
        try Data([0]).write(to: file)
        try defaults.set(JSONEncoder().encode([archive]), forKey: "kiwix.archives")
        let store = KiwixStore(directory: folder, defaults: defaults)
        store.download(book)
        XCTAssertFalse(store.busy)

        try FileManager.default.removeItem(at: file)
        store.download(book)
        XCTAssertTrue(store.busy)
        XCTAssertNotNil(store.job)
        XCTAssertTrue(store.archives.isEmpty)
        // Cancel before yielding the main actor so the catalog request never starts.
        store.cancel()
        for _ in 0..<100 where store.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(store.busy)
        XCTAssertNil(store.error)
    }

    @MainActor func testPausedDownloadRestoresOpaqueTokenAndProgress() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let book = try sampleEntry()
        let token = Data([0, 1, 2, 255])
        let pending = PendingKiwixTransfer(id: UUID(), download: sampleDownload(book),
                                           phase: "paused", resumeData: token, received: 384)
        try defaults.set(JSONEncoder().encode(pending), forKey: "kiwix.transfer")

        let store = KiwixStore(directory: folder, defaults: defaults)
        XCTAssertTrue(store.canContinue)
        XCTAssertTrue(store.canResume)
        XCTAssertTrue(store.canCancel)
        XCTAssertFalse(store.canPause)
        XCTAssertEqual(store.currentTitle, book.label)
        XCTAssertEqual(store.progress, 0.375)
        XCTAssertNil(store.transferNote)
        let encoded = try XCTUnwrap(defaults.data(forKey: "kiwix.transfer"))
        XCTAssertEqual(try JSONDecoder().decode(PendingKiwixTransfer.self, from: encoded).resumeData, token)
    }

    @MainActor func testInterruptedDownloadCanBeDiscardedAfterLaunch() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let archive = KiwixArchive(id: UUID(), book: nil, title: "Установлен", size: 3, indexed: false, enabled: true)
        let installed = folder.appendingPathComponent(archive.id.uuidString + ".zim")
        let abandoned = folder.appendingPathComponent(UUID().uuidString + ".part")
        let otherFile = folder.appendingPathComponent("source.part")
        for file in [installed, abandoned, otherFile] { try Data([1, 2, 3]).write(to: file) }
        try defaults.set(JSONEncoder().encode([archive]), forKey: "kiwix.archives")
        let pending = PendingKiwixTransfer(id: UUID(), download: sampleDownload(try sampleEntry()))
        try defaults.set(JSONEncoder().encode(pending), forKey: "kiwix.transfer")

        let store = KiwixStore(directory: folder, defaults: defaults)
        XCTAssertTrue(store.canContinue)
        XCTAssertFalse(store.canResume)
        XCTAssertEqual(store.transferNote, "Докачка недоступна. Архив загрузится заново.")
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        store.cancel(ifCurrent: UUID())
        XCTAssertTrue(store.canContinue)
        store.cancel(ifCurrent: pending.id)
        XCTAssertFalse(store.busy)
        XCTAssertNil(defaults.data(forKey: "kiwix.transfer"))
        XCTAssertEqual(KiwixStore(directory: folder, defaults: defaults).archives.map(\.id), [archive.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: installed.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherFile.path))
    }

    @MainActor func testRecoveredStagedDownloadIsVerifiedBeforeUse() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pending = PendingKiwixTransfer(id: UUID(), download: sampleDownload(try sampleEntry()), phase: "paused")
        try defaults.set(JSONEncoder().encode(pending), forKey: "kiwix.transfer")
        let stage = folder.appendingPathComponent(pending.id.uuidString + ".part")
        try Data(repeating: 0, count: 1024).write(to: stage)

        let store = KiwixStore(directory: folder, defaults: defaults)
        XCTAssertTrue(store.busy)
        XCTAssertFalse(store.canContinue)
        XCTAssertEqual(store.status, "Проверяю SHA-256…")
        for _ in 0..<100 where store.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(store.busy)
        XCTAssertEqual(store.error, "Контрольная сумма ZIM не совпала. Обновите каталог и повторите загрузку.")
        XCTAssertTrue(store.archives.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
    }

    @MainActor func testCancelImportLeavesSourceAndNoPartialCopy() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("source.zim")
        let payload = Data(repeating: 10, count: 2 * 1024 * 1024)
        try payload.write(to: source)

        let store = KiwixStore(directory: folder, defaults: defaults)
        store.importArchive(source)
        store.cancel()
        for _ in 0..<100 where store.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(store.busy)
        XCTAssertNil(store.error)
        XCTAssertTrue(store.archives.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["source.zim"])
        XCTAssertEqual(try Data(contentsOf: source), payload)
    }

    private struct PendingKiwixTransfer: Codable {
        let id: UUID
        let download: KiwixDownload
        var mirror = 0
        var phase: String?
        var resumeData: Data?
        var received: Int64?
    }

    private func sampleDownload(_ book: KiwixBook) -> KiwixDownload {
        KiwixDownload(book: book, size: 1024, digest: String(repeating: "a", count: 64),
                      mirrors: [book.metalink.deletingPathExtension()])
    }

    @MainActor func testImportRejectsCorruptArchive() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let store = KiwixStore(directory: folder, defaults: defaults)
        let invalid = folder.appendingPathComponent("broken.zim")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: invalid)
        store.importArchive(invalid)
        for _ in 0..<500 where store.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(store.busy)
        XCTAssertNotNil(store.error)
        XCTAssertTrue(store.archives.isEmpty)
        XCTAssertEqual(try Data(contentsOf: invalid), Data("broken".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["broken.zim"])
    }
}
