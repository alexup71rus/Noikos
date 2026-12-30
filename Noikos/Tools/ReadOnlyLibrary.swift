import CryptoKit
import Darwin
import Foundation

enum ReadOnlyLibrary {
    private static let textExtensions: Set<String> = [
        "", "txt", "md", "markdown", "csv", "tsv", "json", "jsonl", "xml", "html", "htm",
        "yaml", "yml", "org", "ini", "toml", "rst", "log", "text", "swift", "py", "js", "ts", "css", "sql"
    ]
    private static let documentExtensions: Set<String> = ["pdf", "xlsx"]
    private static let itemKeys: Set<URLResourceKey> = [
        .isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isPackageKey
    ]
    private static let fileKeys: Set<URLResourceKey> = itemKeys.union([
        .fileSizeKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey
    ])
    private static let textLimit = 2_000_000
    private static let documentLimit = 32_000_000

    struct Result: Sendable {
        let json: String
        var openedSources: Set<String> = []
        var unavailableSources: Set<String> = []
    }

    final class PDFCache: @unchecked Sendable {
        private struct Revision: Equatable {
            let path: String
            let device: dev_t
            let inode: ino_t
            let size: off_t
            let modified: [Int]
            let changed: [Int]

            init?(_ url: URL) {
                var info = stat()
                guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
                path = url.path
                device = info.st_dev
                inode = info.st_ino
                size = info.st_size
                modified = [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
                changed = [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
            }
        }

        private let lock = NSLock()
        private let extract: @Sendable (URL) throws -> String
        private var entry: (revision: Revision, contents: String)?
        private var generation = 0

        init(extract: @escaping @Sendable (URL) throws -> String = { try Attachment.read($0).text }) {
            self.extract = extract
        }

        // Called with active security-scoped access inside NSFileCoordinator.
        func read(_ url: URL) throws -> String {
            let revision = Revision(url)
            let (cached, ticket) = lock.withLock { () -> (String?, Int) in
                if let entry, entry.revision == revision { return (entry.contents, generation) }
                entry = nil
                return (nil, generation)
            }
            if let cached { return cached }
            let contents = try extract(url)
            try Task.checkCancellation()
            // Hold only the most recent PDF's decoded text. Search results and
            // downloaded or rendered pages never enter the cache.
            if let revision, revision == Revision(url), contents.utf8.count <= 400_000 {
                lock.withLock {
                    if generation == ticket { entry = (revision, contents) }
                }
            }
            return contents
        }

        func invalidate() {
            lock.withLock {
                generation &+= 1
                entry = nil
            }
        }
    }

    struct UnavailableSource: LocalizedError {
        let id: String
        let name: String
        var errorDescription: String? {
            "Источник «\(name)» недоступен. Проверьте его в приложении «Файлы» или выберите заново."
        }
    }

    private struct Root {
        let original: URL
        let canonicalPath: [String]
    }

    private struct Target {
        let source: DocumentSource
        let components: [String]

        var path: String { ([source.id] + components).joined(separator: "/") }

        func child(_ component: String) -> Self {
            Self(source: source, components: components + [component])
        }

        func item(name: String, kind: DocumentSource.Kind) -> [String: String] {
            ["name": name, "kind": kind.rawValue, "path": path, "source": source.name]
        }

        var unavailable: UnavailableSource { UnavailableSource(id: source.id, name: source.name) }
    }

    private struct Entry {
        let url: URL
        let kind: DocumentSource.Kind
        var name: String { url.lastPathComponent }
    }

    static var defaultURL: URL {
        URL.documentsDirectory.appendingPathComponent("Library", isDirectory: true)
    }

    static func createDefault(at url: URL = defaultURL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    static func bookmark(_ url: URL, kind: DocumentSource.Kind) throws -> (source: DocumentSource, location: String) {
        guard url.isFileURL, url.startAccessingSecurityScopedResource() else {
            throw NoikosError("Не удалось получить доступ к источнику.")
        }
        defer { url.stopAccessingSecurityScopedResource() }
        let info = try url.resourceValues(forKeys: itemKeys)
        guard info.isSymbolicLink != true, matches(kind, info: info) else {
            throw NoikosError("Выберите папку или обычный файл в приложении «Файлы».")
        }
        guard kind != .file || canRead(url) else {
            throw NoikosError("Выберите текстовый файл, PDF или XLSX.")
        }
        let data = try url.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
        let name = url.lastPathComponent.isEmpty ? "Выбранная папка" : url.lastPathComponent
        return (DocumentSource(id: "source-" + UUID().uuidString.lowercased(), name: name,
                               kind: kind, enabled: true, bookmark: data), canonical(url).path)
    }

    static func sourceLocations(_ sources: [DocumentSource], localURL: URL) -> [String: String] {
        var locations = [canonical(localURL).path: DocumentSource.localID]
        for source in sources where !source.isLocal && !Task.isCancelled {
            if let bookmark = source.bookmark, let location = try? resolvedBookmark(bookmark, allowStale: true) {
                locations[canonical(location).path] = source.id
            }
        }
        return locations
    }

    static func unavailableSources(_ sources: [DocumentSource], localURL: URL) -> Set<String> {
        var failed: Set<String> = []
        for source in sources where !Task.isCancelled {
            if (try? withSource(source, localURL: localURL) { _ in true }) == nil { failed.insert(source.id) }
        }
        return failed
    }

    static func execute(name: String, path: String, query: String, offset: Int, cursor: String,
                        sources: [DocumentSource], localURL: URL, resultBytes: Int = 16_384,
                        pdfCache: PDFCache? = nil) throws -> Result {
        try Task.checkCancellation()
        guard offset >= 0 else { throw NoikosError("offset должен быть неотрицательным.") }
        guard name == "library_list" || name == "library_read" || name == "library_search" else {
            throw NoikosError("Неизвестный инструмент библиотеки.")
        }
        let target = try resolveTarget(path, sources: sources)
        if name == "library_search" {
            return try search(targets: target.map { [$0] } ?? sources.map { Target(source: $0, components: []) },
                              query: query, cursor: cursor, localURL: localURL, resultBytes: resultBytes)
        }
        if name == "library_list", target == nil {
            return try Result(json: listPage(sources.map {
                Target(source: $0, components: []).item(name: $0.name, kind: $0.kind)
            }, offset: offset, resultBytes: resultBytes))
        }
        guard let target else { throw NoikosError("Укажите путь к файлу из списка источников.") }
        var completed = false
        defer { if name == "library_read" && !completed { pdfCache?.invalidate() } }
        do {
            let json = try withSource(target.source, localURL: localURL) { root in
                let url = try selection(root, target: target)
                if name == "library_read" {
                    let contents = try text(url, root: root, target: target, isSearch: false, pdfCache: pdfCache).contents
                    let start = min(contents.count, offset)
                    return try LibraryResult.readPage(contents.dropFirst(start), path: target.path, source: target.source.name,
                                                      offset: start, resultBytes: resultBytes, question: query)
                }
                if try url.resourceValues(forKeys: itemKeys).isRegularFile == true {
                    let displayName = target.components.last ?? target.source.name
                    return try listPage([target.item(name: displayName, kind: .file)], offset: offset, resultBytes: resultBytes)
                }
                let directory = try children(url, root: root, target: target)
                let entries = directory.entries.map { target.child($0.name).item(name: $0.name, kind: $0.kind) }
                return try listPage(entries, offset: offset, unreadable: directory.unreadable, resultBytes: resultBytes)
            }
            completed = true
            return Result(json: json, openedSources: [target.source.id])
        } catch let error as UnavailableSource { throw error }
        catch is CancellationError { throw CancellationError() }
        catch let error as NoikosError { throw error }
        catch {
            if target.components.isEmpty { throw target.unavailable }
            throw NoikosError("Не удалось открыть выбранный путь. Проверьте, что он доступен в приложении «Файлы».")
        }
    }

    private static func resolveTarget(_ path: String, sources: [DocumentSource]) throws -> Target? {
        if path.isEmpty || path == "." { return nil }
        guard path.utf8.count <= 8_192 else { throw NoikosError("Путь к файлу слишком длинный.") }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.allSatisfy(validComponent), let first = parts.first else {
            throw NoikosError("Укажите относительный путь из списка источников.")
        }
        if let source = sources.first(where: { $0.id == first }) {
            return Target(source: source, components: Array(parts.dropFirst()))
        }
        // Earlier messages may still contain relative paths from the original single-folder library.
        let isSourceID = first.hasPrefix("source-") && UUID(uuidString: String(first.dropFirst("source-".count))) != nil
        guard first != DocumentSource.localID, !isSourceID, let source = sources.first else {
            throw NoikosError("Источник отключён или удалён. Запросите список доступных источников.")
        }
        return Target(source: source, components: parts)
    }

    private static func validComponent(_ component: String) -> Bool {
        !component.isEmpty && !component.hasPrefix(".") && !component.contains("\u{0000}") && !component.contains("/")
    }

    private static func canonical(_ url: URL) -> URL {
        url.resolvingSymlinksInPath().standardizedFileURL
    }

    private static func resolvedBookmark(_ bookmark: Data, allowStale: Bool = false) throws -> URL {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI], relativeTo: nil, bookmarkDataIsStale: &stale)
        guard url.isFileURL, !stale || allowStale else { throw NoikosError("Доступ к источнику истёк.") }
        return url
    }

    private static func matches(_ kind: DocumentSource.Kind, info: URLResourceValues) -> Bool {
        kind == .folder ? info.isDirectory == true : info.isRegularFile == true
    }

    private static func withSource<T>(_ source: DocumentSource, localURL: URL, body: (Root) throws -> T) throws -> T {
        try Task.checkCancellation()
        let failure = UnavailableSource(id: source.id, name: source.name)
        let url: URL
        if source.isLocal {
            do { try createDefault(at: localURL) } catch { throw failure }
            url = localURL
        } else {
            guard let bookmark = source.bookmark, let resolved = try? resolvedBookmark(bookmark),
                  resolved.startAccessingSecurityScopedResource() else { throw failure }
            url = resolved
        }
        defer { if !source.isLocal { url.stopAccessingSecurityScopedResource() } }
        guard let info = try? url.resourceValues(forKeys: itemKeys),
              info.isSymbolicLink != true, matches(source.kind, info: info) else { throw failure }
        return try body(Root(original: url, canonicalPath: canonical(url).pathComponents))
    }

    private static func selection(_ root: Root, target: Target) throws -> URL {
        guard target.source.kind != .file || target.components.isEmpty else {
            throw NoikosError("Этот источник содержит один файл.")
        }
        let url = try target.components.reduce(root.original) { parent, component in
            let child = parent.appendingPathComponent(component)
            let info = try child.resourceValues(forKeys: itemKeys)
            guard info.isSymbolicLink != true, info.isPackage != true else {
                throw NoikosError("Этот путь недоступен для чтения.")
            }
            return child
        }
        try checkPhysicalPath(url, root: root, target: target)
        return url
    }

    private static func checkPhysicalPath(_ url: URL, root: Root, target: Target) throws {
        guard canonical(url).pathComponents == root.canonicalPath + target.components else {
            throw NoikosError("Этот путь недоступен для чтения.")
        }
    }

    private static func coordinated<T>(_ url: URL, options: NSFileCoordinator.ReadingOptions,
                                       body: (URL) throws -> T) throws -> T {
        try Task.checkCancellation()
        var result: Swift.Result<T, Error>?
        var error: NSError?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: url, options: options, error: &error) { url in
            result = Swift.Result {
                try Task.checkCancellation()
                return try body(url)
            }
        }
        if let error { throw error }
        guard let result else { throw NoikosError("Не удалось открыть источник.") }
        return try result.get()
    }

    private static func children(_ url: URL, root: Root, target: Target) throws -> (entries: [Entry], unreadable: Int) {
        try coordinated(url, options: [.immediatelyAvailableMetadataOnly, .withoutChanges]) { coordinatedURL in
            try checkPhysicalPath(coordinatedURL, root: root, target: target)
            let urls = try FileManager.default.contentsOfDirectory(
                at: coordinatedURL, includingPropertiesForKeys: Array(itemKeys), options: [.skipsHiddenFiles]
            )
            var unreadable = 0
            let entries: [Entry] = try urls.compactMap { child in
                try Task.checkCancellation()
                guard validComponent(child.lastPathComponent) else { return nil }
                guard let info = try? child.resourceValues(forKeys: itemKeys) else {
                    unreadable += 1
                    return nil
                }
                guard info.isSymbolicLink != true, info.isPackage != true else { return nil }
                if info.isDirectory == true { return Entry(url: child, kind: .folder) }
                if info.isRegularFile == true { return Entry(url: child, kind: .file) }
                return nil
            }.sorted { ordered($0.name, before: $1.name) }
            return (entries, unreadable)
        }
    }

    private static func ordered(_ lhs: String, before rhs: String) -> Bool {
        lhs.utf8.lexicographicallyPrecedes(rhs.utf8)
    }

    private static func listPage(_ entries: [[String: String]], offset: Int, unreadable: Int = 0, resultBytes: Int) throws -> String {
        let start = min(entries.count, offset)
        return try LibraryResult.boundedList(entries.dropFirst(start), offset: start, unreadable: unreadable, resultBytes: resultBytes)
    }

    private static func canRead(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return textExtensions.contains(ext) || documentExtensions.contains(ext)
    }

    private static func canSearchLocally(_ url: URL, info: URLResourceValues) throws -> Bool {
        if info.isUbiquitousItem == true && info.ubiquitousItemDownloadingStatus != .current { return false }
        // File Provider items may use APFS dataless files without iCloud URL metadata.
        var metadata = stat()
        guard lstat(url.path, &metadata) == 0 else { throw NoikosError("Файл недоступен.") }
        return metadata.st_flags & UInt32(SF_DATALESS) == 0
    }

    private static func text(_ url: URL, root: Root, target: Target, isSearch: Bool,
                             pdfCache: PDFCache? = nil) throws -> (contents: String, omittedPDFPages: Int) {
        guard canRead(url) else { throw NoikosError("Поддерживаются текстовые файлы, PDF и XLSX.") }
        let extensionType = url.pathExtension.lowercased()
        let isDocument = documentExtensions.contains(extensionType)
        let limit = isDocument ? documentLimit : textLimit
        return try coordinated(url, options: [.withoutChanges]) { file in
            try checkPhysicalPath(file, root: root, target: target)
            let info = try file.resourceValues(forKeys: fileKeys)
            guard info.isRegularFile == true, info.isSymbolicLink != true else {
                throw NoikosError("Укажите обычный файл.")
            }
            guard (info.fileSize ?? 0) <= limit else {
                throw NoikosError(isDocument ? "Файл больше 32 МБ." : "Текстовый файл больше 2 МБ.")
            }
            if isDocument {
                if extensionType == "pdf", !isSearch, let pdfCache { return (try pdfCache.read(file), 0) }
                let attachment = try Attachment.read(file, recognizeScannedPDF: !isSearch)
                return (attachment.text, attachment.omittedPDFPages)
            }
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: limit + 1) ?? Data()
            guard data.count <= limit else { throw NoikosError("Текстовый файл больше 2 МБ.") }
            let encoding: String.Encoding = data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) ? .utf16 : .utf8
            guard let text = String(data: data, encoding: encoding), !text.contains("\0") else {
                throw NoikosError("Поддерживается текст в UTF-8 или UTF-16 с BOM.")
            }
            return (text, 0)
        }
    }

    private struct Position: Codable {
        let source: String
        let components: [String]
        let line: Int

        init(_ target: Target, line: Int = 0) {
            source = target.source.id
            components = target.components
            self.line = line
        }
    }

    private struct Cursor: Codable {
        let signature: String
        let position: Position
    }

    private static func search(targets: [Target], query: String, cursor: String, localURL: URL, resultBytes: Int) throws -> Result {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, query.utf8.count <= 1024 else {
            throw NoikosError("Укажите искомый текст длиной до 1024 байт.")
        }
        let scope = try JSONEncoder().encode([query] + targets.map(\.path))
        let signature = Data(SHA256.hash(data: scope)).base64EncodedString()
        var startingIndex = 0
        var resume: Position?
        if !cursor.isEmpty {
            guard cursor.utf8.count <= 16_384, let data = Data(base64Encoded: cursor),
                  let decoded = try? JSONDecoder().decode(Cursor.self, from: data), decoded.signature == signature,
                  let index = targets.firstIndex(where: { $0.source.id == decoded.position.source }),
                  decoded.position.components.starts(with: targets[index].components),
                  decoded.position.components.allSatisfy(validComponent), decoded.position.line >= 0 else {
                throw NoikosError("Указатель поиска недействителен. Запустите поиск без cursor.")
            }
            startingIndex = index
            resume = decoded.position
        }

        var search = SearchPage(query: query, resume: resume)
        var opened: Set<String> = []
        var unavailable: Set<String> = []
        var problems: [[String: String]] = []
        for target in targets.dropFirst(startingIndex) {
            try Task.checkCancellation()
            do {
                try withSource(target.source, localURL: localURL) { root in
                    let url = try selection(root, target: target)
                    let kind: DocumentSource.Kind = try url.resourceValues(forKeys: itemKeys).isDirectory == true ? .folder : .file
                    try search.visit(url, kind: kind, root: root, target: target, isTop: true)
                }
                opened.insert(target.source.id)
            } catch is CancellationError { throw CancellationError() }
            catch {
                if error is UnavailableSource || target.components.isEmpty { unavailable.insert(target.source.id) }
                problems.append(["source": target.source.name, "path": target.path,
                                 "message": "Не удалось открыть. Проверьте доступ в приложении «Файлы»."])
            }
            if search.next != nil { break }
            search.resume = nil
        }

        var response: [String: Any] = [
            "skipped_cloud_files": search.skippedCloud, "skipped_unreadable_items": search.skippedUnreadable,
            "skipped_pdf_scan_pages": search.skippedPDFPages
        ]
        if !problems.isEmpty { response["unavailable"] = problems }
        let partial = search.skippedCloud > 0 || search.skippedUnreadable > 0 || search.skippedPDFPages > 0 || !problems.isEmpty
        let json = try LibraryResult.boundedPage(count: search.matches.count, resultBytes: resultBytes) { count in
            let continuation = count < search.matches.count ? search.matches[count].position : search.next
            let next = try continuation.map {
                try JSONEncoder().encode(Cursor(signature: signature, position: $0)).base64EncodedString()
            }
            response["matches"] = search.matches.prefix(count).map { $0.item }
            response["next_cursor"] = next.map { $0 as Any } ?? NSNull()
            response["truncated"] = next != nil
            response["partial"] = partial || next != nil
            return try toolJSON(response)
        }
        return Result(json: json, openedSources: opened, unavailableSources: unavailable)
    }

    private struct SearchPage {
        var query: String
        var resume: Position?
        let deadline = ContinuousClock.now.advanced(by: .seconds(4))
        var next: Position?
        var matches: [(item: [String: Any], position: Position)] = []
        var skippedCloud = 0
        var skippedUnreadable = 0
        var skippedPDFPages = 0
        private var visited = 0
        private var bytes = 0
        private let entryLimit = 1_000
        private let byteLimit = 16_000_000
        private let matchLimit = 12

        init(query: String, resume: Position?) {
            self.query = query
            self.resume = resume
        }

        mutating func visit(_ url: URL, kind: DocumentSource.Kind, root: Root, target: Target, isTop: Bool = false) throws {
            try Task.checkCancellation()
            let components = target.components
            let position = resume
            let resumeParts = position?.components ?? []
            let before = position != nil && components.lexicographicallyPrecedes(resumeParts, by: ordered)
            if before && !resumeParts.starts(with: components) { return }
            if !before {
                if visited > 0 && (visited >= entryLimit || bytes >= byteLimit || ContinuousClock.now >= deadline || matches.count >= matchLimit) {
                    next = Position(target)
                    return
                }
                visited += 1
            }
            if kind == .file {
                guard !before else { return }
                let firstLine = position.flatMap { $0.components == components ? $0.line : nil } ?? 0
                try visitFile(url, root: root, target: target, firstLine: firstLine)
                return
            }
            do {
                let directory = try children(url, root: root, target: target)
                skippedUnreadable += directory.unreadable
                for entry in directory.entries {
                    try visit(entry.url, kind: entry.kind, root: root, target: target.child(entry.name))
                    if next != nil { break }
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                if isTop { throw error }
                skippedUnreadable += 1
            }
        }

        private mutating func visitFile(_ url: URL, root: Root, target: Target, firstLine: Int) throws {
            let name = target.components.last ?? target.source.name
            if firstLine == 0, name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                matches.append((["path": target.path, "source": target.source.name, "kind": "name", "text": name], Position(target)))
                if matches.count == matchLimit {
                    if canRead(url) { next = Position(target, line: 1) }
                    return
                }
            }
            guard canRead(url) else { return }
            do {
                let metadata = try url.resourceValues(forKeys: fileKeys)
                guard try canSearchLocally(url, info: metadata) else {
                    skippedCloud += 1
                    return
                }
                let size = max(0, metadata.fileSize ?? 0)
                guard size <= (documentExtensions.contains(url.pathExtension.lowercased()) ? documentLimit : textLimit) else {
                    skippedUnreadable += 1
                    return
                }
                bytes += size
                let extraction = try autoreleasepool { try text(url, root: root, target: target, isSearch: true) }
                skippedPDFPages += extraction.omittedPDFPages
                let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
                let query = query
                let budget = matchLimit - matches.count
                var fileMatches: [(item: [String: Any], position: Position)] = []
                var nextLine: Int?
                var line = 0
                extraction.contents.enumerateLines { value, stop in
                    line += 1
                    if Task.isCancelled { stop = true; return }
                    guard line >= firstLine, let range = value.range(of: query, options: options) else { return }
                    let snippet = String(value[..<range.lowerBound].suffix(75)) + String(value[range.lowerBound...].prefix(175))
                    fileMatches.append((["path": target.path, "source": target.source.name, "kind": "content",
                                         "line": line, "text": snippet], Position(target, line: line)))
                    if fileMatches.count == budget {
                        nextLine = line + 1
                        stop = true
                    }
                }
                try Task.checkCancellation()
                matches.append(contentsOf: fileMatches)
                if let nextLine { next = Position(target, line: nextLine) }
            } catch is CancellationError { throw CancellationError() }
            catch { skippedUnreadable += 1 }
        }
    }
}
