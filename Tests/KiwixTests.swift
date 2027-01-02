import XCTest
@testable import Noikos

final class KiwixTests: XCTestCase {
    func testPropertyQueryPrefersSubjectWithoutDisplacingWholeTitles() {
        let titles = ["Длина", "Волга", "Масса", "Венера", "Массаи", "Плотность", "Вода"]
        XCTAssertEqual(ZIMReader.rankedTitles(titles, query: "длина Волги"), ["Волга"])
        XCTAssertEqual(ZIMReader.rankedTitles(titles, query: "масса венеры"), ["Венера"])
        XCTAssertEqual(ZIMReader.rankedTitles(titles, query: "плотность воды"), ["Вода"])
        XCTAssertEqual(ZIMReader.rankedTitles(titles + ["Длина Волги"], query: "длина Волги"), ["Длина Волги"])
        XCTAssertFalse(ZIMReader.rankedTitles(titles, query: "Венера масса").contains("Массаи"))
        XCTAssertTrue(ZIMReader.rankedTitles(titles, query: "длина Волги", wholeTitle: true).isEmpty)
    }

    func testTitleRankingKeepsProgrammingLanguageSymbols() {
        for title in ["C", "C++", "C#"] {
            XCTAssertEqual(ZIMReader.rankedTitles(["C++", "C#", "C"], query: title), [title])
        }
        XCTAssertEqual(ZIMReader.rankedTitles(["C", "C#", "C++"], query: "язык C#"), ["C#"])
    }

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
    @MainActor func testUSBActivationExcludesFreshKiwixDirectoryFromBackup() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appending(path: suite)
        let kiwix = folder.appending(path: "Kiwix")
        let store = KiwixStore(directory: kiwix, defaults: defaults)
        defer {
            store.setUSBActive(false)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }

        XCTAssertTrue(store.archives.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: kiwix.path))
        store.setUSBActive(true)

        XCTAssertNil(store.usbError)
        let backup = try kiwix.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(backup.isExcludedFromBackup, true)
    }

    @MainActor func testUSBReceivesPartialAndRenamedRequestsOnlyWhileActive() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appending(path: suite)
        let store = KiwixStore(directory: folder, defaults: defaults)
        defer {
            store.setUSBActive(false)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        store.setUSBActive(true)
        let usb = folder.appending(path: "USB")
        XCTAssertEqual(try usb.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        let first = KiwixUSB.Request(id: UUID())
        let request = usb.appending(path: "request.json")
        try Data("{".utf8).write(to: request, options: .atomic)
        try await Task.sleep(for: .milliseconds(200))
        try JSONEncoder().encode(first).write(to: request)
        let firstReply = try await usbReply(first.id, in: usb)
        XCTAssertNil(firstReply.error)
        XCTAssertGreaterThan(defaults.double(forKey: "kiwix.lastUSB"), 0)
        XCTAssertTrue(firstReply.entries.isEmpty)
        XCTAssertGreaterThanOrEqual(firstReply.availableBytes, 0)

        store.setUSBActive(false)
        let second = KiwixUSB.Request(id: UUID())
        try JSONEncoder().encode(second).write(to: request, options: .atomic)
        try await Task.sleep(for: .milliseconds(250))
        let unchanged = try Data(contentsOf: usb.appending(path: "reply.json"))
        XCTAssertEqual(try JSONDecoder().decode(KiwixUSB.Reply.self, from: unchanged).id, first.id)
        store.setUSBActive(true)
        let secondReply = try await usbReply(second.id, in: usb)
        XCTAssertNil(secondReply.error)
    }

    @MainActor func testUSBRejectsCorruptUploadsAndExpiresOnlyOldUUIDFiles() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appending(path: suite)
        let store = KiwixStore(directory: folder, defaults: defaults)
        defer {
            store.setUSBActive(false)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let manager = FileManager.default
        let usb = folder.appending(path: "USB")
        try manager.createDirectory(at: usb, withIntermediateDirectories: true)
        let expired = usb.appending(path: UUID().uuidString + ".upload")
        let unrelated = usb.appending(path: "example.upload")
        let path = usb.appending(path: "request.json")
        for file in [expired, unrelated] {
            try Data("old".utf8).write(to: file)
            try manager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -90_000)], ofItemAtPath: file.path)
        }
        store.setUSBActive(true)
        XCTAssertFalse(manager.fileExists(atPath: expired.path))
        XCTAssertTrue(manager.fileExists(atPath: unrelated.path))

        let archive = KiwixArchive(id: UUID(), book: nil, title: "Test", size: 3, indexed: false, enabled: false)
        let sha256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        let entry = KiwixUSB.Entry(archive: archive, sha256: sha256)
        let request = KiwixUSB.Request(id: UUID(), upload: entry)
        let upload = usb.appending(path: request.id.uuidString + ".upload")
        try Data("abc".utf8).write(to: upload)
        try JSONEncoder().encode(request).write(to: path, options: .atomic)
        let reply = try await usbReply(request.id, in: usb)
        XCTAssertNotNil(reply.error)
        XCTAssertTrue(reply.entries.isEmpty)
        XCTAssertTrue(store.archives.isEmpty)
        XCTAssertFalse(manager.fileExists(atPath: upload.path))

        let replyURL = usb.appending(path: "reply.json")
        let stamp = try XCTUnwrap(KiwixUSB.FileStamp(replyURL))
        store.setUSBActive(false)
        let reopened = KiwixStore(directory: folder, defaults: defaults)
        defer { reopened.setUSBActive(false) }
        reopened.setUSBActive(true)
        try JSONEncoder().encode(request).write(to: path, options: .atomic)
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(KiwixUSB.FileStamp(replyURL), stamp)
    }

    @MainActor func testUSBRemovesStagedUploadAfterChecksumMismatch() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appending(path: suite)
        let store = KiwixStore(directory: folder, defaults: defaults)
        defer {
            store.setUSBActive(false)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        store.setUSBActive(true)
        let usb = folder.appending(path: "USB")
        let archive = KiwixArchive(id: UUID(), book: nil, title: "Test", size: 3, indexed: false, enabled: false)
        let digestOfABC = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        let request = KiwixUSB.Request(id: UUID(), upload: .init(archive: archive, sha256: digestOfABC))
        let upload = usb.appending(path: request.id.uuidString + ".upload")
        try Data("abd".utf8).write(to: upload)
        try JSONEncoder().encode(request).write(to: usb.appending(path: "request.json"), options: .atomic)

        let reply = try await usbReply(request.id, in: usb)
        XCTAssertNotNil(reply.error)
        XCTAssertTrue(reply.entries.isEmpty)
        XCTAssertTrue(store.archives.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: upload.path))
    }

    @MainActor func testUSBUploadPendingWhenAppDeactivatesIsNotInstalledOnReturn() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appending(path: suite)
        let store = KiwixStore(directory: folder, defaults: defaults)
        defer {
            store.setUSBActive(false)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }

        store.setUSBActive(true)
        let usb = folder.appending(path: "USB")
        let data = try Self.syntheticZIM()
        let id = UUID()
        let upload = usb.appending(path: id.uuidString + ".upload")
        try data.write(to: upload)
        XCTAssertNoThrow(try ZIMReader.inspect(upload))
        let handle = try FileHandle(forReadingFrom: upload)
        defer { try? handle.close() }
        let digest = try handle.sha256FromStart()
        let archive = KiwixArchive(id: UUID(), book: nil, title: "Test", size: Int64(data.count), indexed: false, enabled: false)
        let request = KiwixUSB.Request(id: id, upload: .init(archive: archive, sha256: digest))
        try JSONEncoder().encode(request).write(to: usb.appending(path: "request.json"), options: .atomic)

        // Deactivate on the same actor turn, before the queued watcher can read the request.
        store.setUSBActive(false)
        XCTAssertFalse(store.usbSyncing)
        store.setUSBActive(true)
        let interrupted = try await usbReply(id, in: usb)
        XCTAssertNotNil(interrupted.error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: upload.path))
        XCTAssertTrue(store.archives.isEmpty)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertFalse(files.contains { $0.hasSuffix(".zim") })

        // An explicit retry in the new foreground session installs once, even
        // if the Mac resends the same content under another request ID.
        for _ in 0..<2 {
            let retry = KiwixUSB.Request(id: UUID(), upload: request.upload)
            let source = usb.appending(path: retry.id.uuidString + ".upload")
            try data.write(to: source)
            try JSONEncoder().encode(retry).write(to: usb.appending(path: "request.json"), options: .atomic)
            let reply = try await usbReply(retry.id, in: usb)
            XCTAssertNil(reply.error)
            XCTAssertEqual(reply.entries.map(\.sha256), [digest])
            XCTAssertEqual(store.archives.count, 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        }
        let reopened = KiwixStore(directory: folder, defaults: defaults)
        let saved = try XCTUnwrap(reopened.archives.first)
        XCTAssertEqual(try Data(contentsOf: folder.appending(path: saved.id.uuidString + ".zim")), data)
    }

    static func syntheticZIM() throws -> Data {
        let packed = try XCTUnwrap(Data(base64Encoded: packedUSBTestZIM, options: .ignoreUnknownCharacters))
        return try (packed as NSData).decompressed(using: .zlib) as Data
    }

    // The compressed single-article ZIM fixture also used by the desktop USB tests.
    private static let packedUSBTestZIM = """
    7dy/axRBFAfwN3eXHySXH4ZAsJq18BcSL2ehkh9YpAhBg4EIhoC642bubnRv9tydSy5BSJqIllql
    sRDBysLKOv4BSsqAIEkvaKNd0NnNxkTQCIKo8P3A29l5b97ebXVb7M3M+ESumbK0ce+sc+xt68Ou
    F+H1/Orh+SYiytjofUCJL6nhdD5J3+cvpXlRq/nKE0YFuhB4Rpr+yIRSVE81RE0J/fP6oqr6KjJK
    l8nIhinUfKH0vtMhryLCSJqRuin1nycAAAD4fazbHo7buGlD25ha0KYijfKci2peNRwRehU1J2dU
    6AXamVJlLXxHRY5wSsqLf8btVDZqMlRVqY1TCkInKJV8paUTybj59N5v+EiR5e1H5JeJum10dUwn
    DwXOmC+iKKfvuqPq49L40uorc+1GVFhhjPI5ambxc4h9GGG5nmaWTb51lnI99pCJq7m9zM6RUda2
    ZH9wswAAAAAAAAAAAAAAAAAAAPAnMOJ9vI+O8m3+nr/jb/hz/oQ/4iu8zm/xq3ycD//qCgAAAAAA
    AAAAAAAAAAAAAP8xty23GKkyY1Qk5rY3zeybdbcN1IJIaK8ShGmqNUObtqtIWbejiTYYsRbhhYFe
    qLptdk7EcjNT42NuPkvrbK9m29bTCm+ntTnh12VUFTWjjC8HB4aMCMvSTApTGSy6HW205gtdrouy
    lLrstjfT2m2lZ5PFbqedzQojSnXfjxvc5DYY8U2+SV18m3844G4BAAAAAAAAAAAAAAAAAADgH+G2
    Z4iNFnbfLUhyjPg6X6dDyf//tw7uBwAAAAAAAAAAAAAAAAAAgL/BbW2JtyUgYhm3s2NvUwKbYO7O
    kgzR6O5yZiN9O4DiPQfi4sRu0Z7TaFDXRtr27L5C7Eq8xUBygendC8Xhq8goXS4kOxBcDmdlKGcL
    c8Wk5dvCWLKg0BA1JTTR8v2d7ON0fJmOr9PxczpS684QpOPJwgXx9M7WuTMrz3pPHPkkvwI=
    """

    private func usbReply(_ id: UUID, in directory: URL) async throws -> KiwixUSB.Reply {
        let url = directory.appending(path: "reply.json")
        for _ in 0..<120 {
            if let data = try? Data(contentsOf: url), let reply = try? JSONDecoder().decode(KiwixUSB.Reply.self, from: data),
               reply.id == id { return reply }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw NoikosError("Нет ответа USB на тестовый запрос.")
    }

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
