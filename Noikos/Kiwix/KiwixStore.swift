import Foundation
import Combine
import Darwin
import UIKit

struct KiwixArchive: Codable, Identifiable, Sendable {
    let id: UUID
    let book: KiwixBook?
    let title: String
    let size: Int64
    let indexed: Bool
    var enabled: Bool

    var source: String {
        if let book, !book.issue.isEmpty { return title + " · " + book.issue }
        return title
    }
}

struct KiwixResult: Codable, Identifiable {
    let archive: String
    let title: String
    let text: String
    var id: String { archive + "\n" + title }
}

struct KiwixResults: Codable {
    var results: [KiwixResult]
    var unavailable: [String]
}

@MainActor
final class KiwixStore: NSObject, ObservableObject {
    static let sessionID = "com.khodyrev.supergem.kiwix"
    static let shared = KiwixStore(directory: URL.applicationSupportDirectory.appending(path: "Kiwix", directoryHint: .isDirectory),
                                  defaults: .standard, background: true)

    @Published private(set) var archives: [KiwixArchive]
    @Published private(set) var status = ""
    @Published private(set) var progress: Double?
    @Published private(set) var currentTitle = ""
    @Published var error: String?
    @Published private(set) var usbSyncing = false
    @Published private(set) var usbError: String?
    var backgroundCompletion: (() -> Void)?
    var busy: Bool { !status.isEmpty || usbSyncing }
    var canPause: Bool { task != nil && transfer?.phase == .running }
    var canContinue: Bool { transfer?.phase == .paused }
    var canCancel: Bool { job != nil && transfer?.phase != .pausing && operation?.isCancelled != true }
    var canResume: Bool { canContinue && transfer?.resumeData != nil }
    var transferNote: String? {
        guard canContinue else { return nil }
        return canResume ? nil : "Докачка недоступна. Архив загрузится заново."
    }
    var enabledCount: Int { archives.filter(\.enabled).count }

    private struct Transfer: Codable {
        enum Phase: String, Codable { case running, pausing, paused, verifying }

        let id: UUID
        let download: KiwixDownload
        var mirror = 0
        // Optional fields keep downloads started by earlier versions restorable.
        var attempt: UUID?
        var phase: Phase?
        var resumeData: Data?
        var received: Int64?
        var resuming: Bool?
        var taskDescription: String { (attempt ?? id).uuidString }
    }

    private enum IntegrityError: LocalizedError {
        case length, checksum

        var errorDescription: String? {
            switch self {
            case .length: "Архив скачан не полностью."
            case .checksum: "Контрольная сумма ZIM не совпала. Обновите каталог и повторите загрузку."
            }
        }
    }

    private let directory: URL
    private let defaults: UserDefaults
    private let background: Bool
    private static let diskReserve: Int64 = 128_000_000
    private var usbActive = false
    private var usbDirectoryWatch: DispatchSourceFileSystemObject?
    private var usbRequestWatch: DispatchSourceFileSystemObject?
    private var usbRead: Task<Void, Never>?
    private var usbOperation: Task<Void, Never>?
    private var usbLastReply: UUID?
    private var usbDigests: [UUID: KiwixUSB.StoredDigest] = [:]
    private var usbDirectory: URL { directory.appending(path: "USB", directoryHint: .isDirectory) }
    private var transfer: Transfer? {
        didSet {
            if let transfer { defaults.set(try? JSONEncoder().encode(transfer), forKey: "kiwix.transfer") }
            else { defaults.removeObject(forKey: "kiwix.transfer") }
        }
    }
    private var operation: Task<Void, Never>?
    private var task: URLSessionDownloadTask?
    private(set) var job: UUID?
    private lazy var session: URLSession = {
        let config: URLSessionConfiguration = background ? .background(withIdentifier: Self.sessionID) : .ephemeral
        config.timeoutIntervalForResource = 7 * 86400
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    init(directory: URL, defaults: UserDefaults, background: Bool = false) {
        self.directory = directory
        self.defaults = defaults
        self.background = background
        archives = defaults.data(forKey: "kiwix.archives").flatMap { try? JSONDecoder().decode([KiwixArchive].self, from: $0) } ?? []
        super.init()
        refreshArchives()
        transfer = defaults.data(forKey: "kiwix.transfer")
            .flatMap { try? JSONDecoder().decode(Transfer.self, from: $0) }
            .flatMap { $0.download.size > 0 && $0.download.mirrors.indices.contains($0.mirror) ? $0 : nil }
        if let transfer, archives.contains(where: { $0.id == transfer.id }) { self.transfer = nil }
        if transfer == nil { defaults.removeObject(forKey: "kiwix.transfer") }
        cleanStagedFiles()
        if background || transfer != nil { reconnect() }
    }

    private func cleanStagedFiles() {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
        // A directory listing can resolve a symlink in the parent path, so
        // compare the transfer ID within this directory, not absolute URLs.
        for file in files where file.pathExtension == "part" {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent),
                  id != transfer?.id,
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            removeUnfinishedFile(file)
        }
    }

    private func reconnect() {
        if let transfer {
            job = transfer.id
            currentTitle = transfer.download.book.label
            if let file = completedFile(transfer.id) {
                verify(transfer, at: file)
            } else if transfer.phase == .paused {
                showPaused(transfer)
            } else {
                status = "Восстанавливаю загрузку…"
            }
        }
        guard background else { reconcile([]); return }
        session.getAllTasks { [weak self] tasks in
            Task { @MainActor in
                self?.reconcile(tasks)
            }
        }
    }

    private func reconcile(_ tasks: [URLSessionTask]) {
        // A callback or a user action can replace the active attempt while the list is in flight.
        let pending: URLSessionDownloadTask? = transfer.flatMap { item in
            guard item.phase != .paused && item.phase != .verifying else { return nil }
            return tasks.compactMap { $0 as? URLSessionDownloadTask }.first {
                $0.taskDescription == item.taskDescription && $0.state != .completed && $0.state != .canceling
            }
        }
        for orphan in tasks where orphan.taskIdentifier != pending?.taskIdentifier &&
            orphan.taskIdentifier != task?.taskIdentifier && orphan.state != .canceling {
            orphan.cancel()
        }
        guard task == nil, operation == nil, var item = transfer, item.phase != .paused else { return }
        if let file = completedFile(item.id) {
            pending?.cancel()
            verify(item, at: file)
        } else if let pending {
            task = pending
            if item.phase == .pausing {
                savePause(from: pending, for: item)
            } else {
                item.phase = .running
                transfer = item
                status = "Загружаю"
                progress = fraction(pending.countOfBytesReceived, of: item)
                if pending.state == .suspended { pending.resume() }
            }
        } else {
            savePaused(item, data: item.resumeData, received: item.received ?? 0)
        }
    }

    private func completedFile(_ id: UUID) -> URL? {
        for url in [staging(id), location(id)] {
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        return nil
    }

    private func removeUnfinishedFile(_ url: URL) {
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        } catch {
            if self.error == nil {
                self.error = error.localizedDescription
            }
        }
    }

    private func releaseResumeData(_ data: Data?) {
        if let data, !data.isEmpty {
            // URLSession owns the temporary file referenced by its opaque token.
            session.downloadTask(withResumeData: data).cancel()
        }
    }

    private func fraction(_ received: Int64, of item: Transfer) -> Double {
        min(1, Double(max(0, received)) / Double(item.download.size))
    }

    private func showPaused(_ item: Transfer) {
        status = "Загрузка приостановлена"
        progress = item.received.flatMap { $0 > 0 && item.resumeData != nil ? fraction($0, of: item) : nil }
    }

    private func savePaused(_ item: Transfer, data: Data?, received: Int64) {
        var paused = item
        paused.phase = .paused
        paused.resumeData = data.flatMap { $0.isEmpty ? nil : $0 }
        paused.received = received
        task = nil
        transfer = paused
        showPaused(paused)
    }

    func pause() {
        guard canPause, let task, var item = transfer else { return }
        item.phase = .pausing
        item.received = task.countOfBytesReceived
        transfer = item
        status = "Сохраняю загрузку…"
        savePause(from: task, for: item)
    }

    private func savePause(from task: URLSessionDownloadTask, for item: Transfer) {
        let received = max(task.countOfBytesReceived, item.received ?? 0)
        let attempt = item.taskDescription
        task.cancel { [weak self] data in
            Task { @MainActor in
                guard let self, let current = self.transfer, current.taskDescription == attempt,
                      current.phase == .pausing, self.operation == nil else { return }
                self.savePaused(current, data: data, received: received)
            }
        }
    }

    func continueDownload() {
        guard canContinue, let item = transfer else { return }
        error = nil
        if let file = completedFile(item.id) {
            verify(item, at: file)
        } else {
            do {
                if item.resumeData == nil { try prepare(bytes: item.download.size) }
                begin(item, using: item.resumeData, restarting: item.resumeData == nil)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func location(_ id: UUID) -> URL { directory.appending(path: id.uuidString + ".zim") }
    private func staging(_ id: UUID) -> URL { directory.appending(path: id.uuidString + ".part") }

    private func prepareDirectory() throws {
        var url = directory
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try url.setResourceValues(attributes)
    }

    private func prepare(bytes: Int64) throws {
        try prepareDirectory()
        if let free = try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           bytes > free - Self.diskReserve {
            throw NoikosError("На iPhone недостаточно места для этого архива.")
        }
    }

    private func save() {
        defaults.set(try? JSONEncoder().encode(archives), forKey: "kiwix.archives")
    }

    func refreshArchives() {
        guard !usbSyncing, !archives.isEmpty, UIApplication.shared.isProtectedDataAvailable else { return }
        let installed = archives.filter { archive in
            do {
                _ = try FileManager.default.attributesOfItem(atPath: location(archive.id).path)
                return true
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                return false
            } catch {
                // A failed lookup can mean the file is temporarily inaccessible.
                return true
            }
        }
        guard installed.count != archives.count else { return }
        archives = installed
        save()
    }

    func setEnabled(_ enabled: Bool, for id: UUID) {
        guard !usbSyncing, let index = archives.firstIndex(where: { $0.id == id }) else { return }
        archives[index].enabled = enabled
        save()
    }

    func remove(_ archive: KiwixArchive) {
        guard !usbSyncing else { return }
        do {
            let url = location(archive.id)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            archives.removeAll { $0.id == archive.id }
            usbDigests[archive.id] = nil
            save()
        } catch { self.error = error.localizedDescription }
    }

    func download(_ book: KiwixBook) {
        guard !busy else { return }
        refreshArchives()
        guard !archives.contains(where: { $0.book?.id == book.id }) else { return }
        let id = UUID()
        error = nil
        job = id
        currentTitle = book.label
        status = "Проверяю выпуск…"
        operation = Task {
            do {
                try Task.checkCancellation()
                try prepare(bytes: book.size)
                let download = try await KiwixCatalog.download(book)
                try Task.checkCancellation()
                guard job == id else { return }
                operation = nil
                begin(Transfer(id: id, download: download))
            } catch { finishOperation(id, error: error) }
        }
    }

    private func begin(_ item: Transfer, using resumeData: Data? = nil, restarting: Bool = false) {
        var next = item
        next.attempt = UUID()
        next.phase = .running
        next.resumeData = nil
        next.received = resumeData == nil ? nil : item.received
        next.resuming = resumeData != nil
        transfer = next
        if resumeData != nil { status = "Продолжаю загрузку" }
        else if restarting { status = "Загружаю заново" }
        else { status = next.mirror == 0 ? "Загружаю" : "Другое зеркало" }
        progress = fraction(next.received ?? 0, of: next)
        let downloadTask = resumeData.map(session.downloadTask(withResumeData:)) ??
            session.downloadTask(with: next.download.mirrors[next.mirror])
        downloadTask.taskDescription = next.taskDescription
        task = downloadTask
        downloadTask.resume()
    }

    private func retryMirror(_ item: Transfer, after failure: Error, removing corruptFile: URL? = nil) {
        var next = item
        next.mirror += 1
        guard next.mirror < next.download.mirrors.count else { fail(failure); return }
        if let corruptFile {
            do { try FileManager.default.removeItem(at: corruptFile) }
            catch { fail(error); return }
        }
        begin(next)
    }

    func cancel(ifCurrent expectedJob: UUID? = nil) {
        guard canCancel, expectedJob == nil || expectedJob == job else { return }
        error = nil
        if let operation {
            status = "Отменяю…"
            progress = nil
            operation.cancel()
            return
        }
        task?.cancel()
        releaseResumeData(transfer?.resumeData)
        finish()
    }

    private func finishOperation(_ id: UUID, error: Error) {
        guard job == id else { return }
        if !Task.isCancelled { self.error = error.localizedDescription }
        finish()
    }

    private func fail(_ failure: Error) {
        error = failure.localizedDescription
        finish()
    }

    private func finish() {
        if let job {
            removeUnfinishedFile(staging(job))
            if transfer?.id == job && !archives.contains(where: { $0.id == job }) {
                removeUnfinishedFile(location(job))
            }
        }
        job = nil
        task = nil
        operation = nil
        transfer = nil
        progress = nil
        status = ""
        currentTitle = ""
    }

    func importArchive(_ source: URL) {
        guard !busy else { return }
        guard source.pathExtension.lowercased() == "zim" else { error = "Выберите файл .zim."; return }
        let id = UUID()
        error = nil
        job = id
        currentTitle = source.lastPathComponent
        status = "Копирую архив…"
        let target = staging(id)
        operation = Task {
            let access = source.startAccessingSecurityScopedResource()
            defer { if access { source.stopAccessingSecurityScopedResource() } }
            do {
                try Task.checkCancellation()
                let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                try prepare(bytes: Int64(size))
                let copy = Task.detached(priority: .userInitiated) {
                    try Self.copy(source, to: target)
                    try Task.checkCancellation()
                    return try ZIMReader.inspect(target)
                }
                let info = try await withTaskCancellationHandler(operation: { try await copy.value }, onCancel: { copy.cancel() })
                try Task.checkCancellation()
                let actual = try target.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                try install(id: id, from: target, info: info, size: Int64(actual), book: nil)
            } catch { finishOperation(id, error: error) }
        }
    }

    private nonisolated static func copy(_ source: URL, to target: URL) throws {
        var issue: NSError?
        var copied: Result<Void, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &issue) { url in
            copied = Result {
                let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else {
                    throw NoikosError("Выберите обычный файл ZIM.")
                }
                try Task.checkCancellation()
                try FileManager.default.copyItem(at: url, to: target)
            }
        }
        if let issue { throw issue }
        guard let copied else { throw NoikosError("Файл недоступен.") }
        try copied.get()
    }

    private func verify(_ item: Transfer, at url: URL) {
        var verifying = item
        verifying.phase = .verifying
        verifying.resumeData = nil
        transfer = verifying
        status = "Проверяю SHA-256…"
        task = nil
        progress = nil
        operation = Task {
            do {
                let check = Task.detached(priority: .userInitiated) {
                    try Self.checkFile(url, against: item.download)
                    try Task.checkCancellation()
                    return try ZIMReader.inspect(url)
                }
                let info = try await withTaskCancellationHandler(operation: { try await check.value }, onCancel: { check.cancel() })
                try Task.checkCancellation()
                try install(id: item.id, from: url, info: info, size: item.download.size, book: item.download.book)
            } catch let failure as IntegrityError where !Task.isCancelled {
                guard job == item.id else { return }
                operation = nil
                retryMirror(item, after: failure, removing: url)
            } catch { finishOperation(item.id, error: error) }
        }
    }

    nonisolated static func checkFile(_ url: URL, against download: KiwixDownload) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard try file.seekToEnd() == download.size else { throw IntegrityError.length }
        guard try file.sha256FromStart() == download.digest else {
            throw IntegrityError.checksum
        }
    }

    private func install(id: UUID, from source: URL, info: ZIMInfo, size: Int64, book: KiwixBook?) throws {
        guard job == id else { return }
        let title = book?.label ?? (info.title.isEmpty || info.title == id.uuidString ? currentTitle : info.title)
        let old = book.flatMap { new in archives.first { $0.book?.series == new.series } }
        if source != location(id) { try FileManager.default.moveItem(at: source, to: location(id)) }
        let archive = KiwixArchive(id: id, book: book, title: title, size: size, indexed: info.hasFullText, enabled: old?.enabled ?? true)
        archives.insert(archive, at: 0)
        save()
        if let old { remove(old) }
        finish()
    }

    nonisolated static func matchesTitle(_ title: String, terms: [Substring]) -> Bool {
        ZIMReader.matchesTitle(title, terms: terms)
    }

    func quiz(topic: String) async throws -> QuizDeck {
        let active = archives.filter(\.enabled).map { ($0, location($0.id)) }
        guard !active.isEmpty else { return QuizDeck(notice: "Нет включённых архивов Kiwix.") }
        let topics = topic.split(whereSeparator: { ",;\n".contains($0) })
            .map { String($0.prefix(128)).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.prefix(8)
        let work = Task.detached(priority: .userInitiated) {
            var articles: [QuizDeck.Article] = []
            var alternatives: [String] = []
            for (archive, url) in active {
                try Task.checkCancellation()
                let source = archive.source
                if topics.isEmpty {
                    let hits = (try? NoikosZIMBridge.sample(url, limit: 12)) ?? []
                    articles += hits.map { .init(title: $0.title, text: $0.text, archive: source) }
                } else {
                    for topic in topics {
                        try Task.checkCancellation()
                        let hits = (try? ZIMReader.search(url, query: topic, limit: 2)) ?? []
                        articles += hits.map { .init(title: $0.title, text: $0.text, archive: source) }
                    }
                    if topics.count == 1, let query = topics.first, archive.indexed {
                        let related = (try? NoikosZIMBridge.search(url, query: query, focus: [], limit: 10)) ?? []
                        articles += related.map { .init(title: $0.title, text: $0.text, archive: source) }
                    }
                    if !articles.isEmpty && articles.count < 6 {
                        alternatives = (try? NoikosZIMBridge.sample(url, limit: 6).map(\.title)) ?? []
                    }
                }
                if articles.count >= 10 { break }
            }
            return QuizDeck.make(articles: articles, alternatives: alternatives)
        }
        let deck = try await withTaskCancellationHandler(operation: { try await work.value }, onCancel: { work.cancel() })
        try Task.checkCancellation()
        guard active.allSatisfy({ entry in archives.contains { $0.id == entry.0.id && $0.enabled } }) else {
            throw NoikosError("Список справочников изменился. Откройте викторину заново.")
        }
        return deck
    }

    func search(_ query: String, question: String? = nil, section: String? = nil) async throws -> KiwixResults {
        let active = archives.filter(\.enabled).map { ($0, location($0.id)) }
        guard !active.isEmpty else { throw NoikosError("Включите справочник в разделе Kiwix.") }
        guard !query.isEmpty, query.count <= 256 else { throw NoikosError("Для поиска Kiwix нужны ключевые слова до 256 символов.") }
        let section = section.map { String($0.prefix(128)) }
        let search = Task.detached(priority: .userInitiated) {
            var results = KiwixResults(results: [], unavailable: [])
            var ranked: [(priority: Int, result: KiwixResult)] = []
            for (archive, url) in active {
                try Task.checkCancellation()
                do {
                    let hits = try ZIMReader.search(url, query: query, question: question, section: section, limit: 3)
                    for (rank, hit) in hits.enumerated() {
                        let priority = hit.match.rawValue + (hit.match == .fullText ? rank : 0)
                        let result = KiwixResult(archive: archive.source, title: String(hit.title.prefix(160)), text: hit.text)
                        ranked.append((priority, result))
                    }
                } catch {
                    try Task.checkCancellation()
                    results.unavailable.append(archive.title)
                }
            }
            if results.unavailable.count == active.count { throw NoikosError("Не удалось открыть выбранные архивы Kiwix.") }
            var seen = Set<String>()
            var remaining = 1_850
            let best = ranked.map(\.priority).min()
            for (priority, hit) in ranked.sorted(by: { $0.priority < $1.priority }) {
                if let best, best < ZIMHit.Match.fullText.rawValue && priority != best { break }
                guard seen.insert(hit.id).inserted else { continue }
                let length = hit.title.count + hit.archive.count + hit.text.count
                if length > remaining && !results.results.isEmpty { continue }
                results.results.append(hit)
                remaining -= length
                if results.results.count == 3 { break }
            }
            return results
        }
        let results = try await withTaskCancellationHandler(operation: { try await search.value }, onCancel: { search.cancel() })
        try Task.checkCancellation()
        guard active.allSatisfy({ entry in archives.contains { $0.id == entry.0.id && $0.enabled } }) else {
            throw NoikosError("Список справочников изменился. Повторите поиск.")
        }
        return results
    }
}

enum KiwixUSB {
    struct Entry: Codable, Sendable {
        let archive: KiwixArchive
        let sha256: String
    }

    struct Request: Codable, Sendable {
        let id: UUID
        var upload: Entry? = nil
    }

    struct Reply: Codable {
        let id: UUID
        let entries: [Entry]
        let availableBytes: Int64
        var error: String? = nil
    }

    struct FileStamp: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let size: Int64
        let seconds: Int
        let nanoseconds: Int

        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            self.init(info)
        }

        init?(_ handle: FileHandle) {
            var info = stat()
            guard fstat(handle.fileDescriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            self.init(info)
        }

        private init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
        }
    }

    struct StoredDigest: Sendable {
        let file: FileStamp
        let sha256: String
    }

    struct Prepared: Sendable {
        var entries: [Entry] = []
        var digests: [UUID: StoredDigest] = [:]
        var upload: (file: FileStamp, info: ZIMInfo)?
    }

    static func prepare(_ request: Request, in usb: URL, installed: [KiwixArchive],
                        cached: [UUID: StoredDigest]) throws -> Prepared {
        var result = Prepared()
        if let upload = request.upload {
            let url = usb.appending(path: request.id.uuidString + ".upload")
            guard let file = FileStamp(url), file.size > 0, file.size == upload.archive.size else {
                throw NoikosError("Размер файла ZIM не совпадает с запросом USB.")
            }
            guard try digest(url, file: file) == upload.sha256 else {
                throw NoikosError("Контрольная сумма файла ZIM не совпадает. Повторите синхронизацию.")
            }
            try Task.checkCancellation()
            let info = try ZIMReader.inspect(url)
            guard FileStamp(url) == file else { throw NoikosError("Файл ZIM изменился во время проверки.") }
            result.upload = (file, info)
        }

        let directory = usb.deletingLastPathComponent()
        for archive in installed {
            try Task.checkCancellation()
            let url = directory.appending(path: archive.id.uuidString + ".zim")
            guard let file = FileStamp(url), file.size > 0, file.size == archive.size else { continue }
            do {
                let sha256: String
                if let cached = cached[archive.id], cached.file == file {
                    sha256 = cached.sha256
                } else {
                    _ = try ZIMReader.inspect(url)
                    sha256 = try digest(url, file: file)
                }
                result.entries.append(Entry(archive: archive, sha256: sha256))
                result.digests[archive.id] = StoredDigest(file: file, sha256: sha256)
            } catch {
                try Task.checkCancellation()
            }
        }
        return result
    }

    static func opening(_ url: URL) throws -> FileHandle {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw NoikosError("Файл USB недоступен.") }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw NoikosError("Выберите обычный файл ZIM.")
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private static func digest(_ url: URL, file: FileStamp) throws -> String {
        let handle = try opening(url)
        defer { try? handle.close() }
        guard FileStamp(handle) == file else { throw NoikosError("Файл ZIM изменился во время проверки.") }
        let sha256 = try handle.sha256FromStart()
        guard FileStamp(url) == file else { throw NoikosError("Файл ZIM изменился во время проверки.") }
        return sha256
    }

    static func cleanExpiredUploads(in usb: URL, now: Date = .now) {
        let cutoff = now.timeIntervalSince1970 - 86_400
        let files = (try? FileManager.default.contentsOfDirectory(at: usb, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "upload" {
            guard UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil,
                  let stamp = FileStamp(file), Double(stamp.seconds) < cutoff else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }
}

extension KiwixStore {
    func setUSBActive(_ active: Bool) {
        let wasActive = usbActive
        usbActive = active
        guard active else {
            usbDirectoryWatch?.cancel()
            usbDirectoryWatch = nil
            usbRequestWatch?.cancel()
            usbRequestWatch = nil
            usbRead?.cancel()
            usbRead = nil
            usbOperation?.cancel()
            return
        }
        guard usbDirectoryWatch == nil else { return }
        do {
            try prepareDirectory()
            var usb = usbDirectory
            try FileManager.default.createDirectory(at: usb, withIntermediateDirectories: true)
            let attributes = try usb.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard attributes.isDirectory == true, attributes.isSymbolicLink != true else {
                throw NoikosError("Папка синхронизации USB недоступна.")
            }
            var backup = URLResourceValues()
            backup.isExcludedFromBackup = true
            try usb.setResourceValues(backup)
            // Manifest requests can wait for foreground. An upload belongs
            // to the session that approved it and must never install on reopen.
            if !wasActive, let request = readUSBRequest(), request.upload != nil {
                processUSBRequest(request, interrupted: true)
            }
            KiwixUSB.cleanExpiredUploads(in: usb)
            usbDirectoryWatch = watchUSB(usb) { [weak self] events in
                if events.contains(.rename) || events.contains(.delete) {
                    self?.usbDirectoryWatch?.cancel()
                    self?.usbDirectoryWatch = nil
                    self?.setUSBActive(true)
                } else {
                    self?.watchUSBRequest()
                }
            }
            watchUSBRequest()
        } catch { usbError = error.localizedDescription }
    }

    private func watchUSB(_ url: URL, changed: @escaping @MainActor (DispatchSource.FileSystemEvent) -> Void)
        -> DispatchSourceFileSystemObject? {
        let descriptor = open(url.path, O_EVTONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                                                             eventMask: [.write, .extend, .rename, .delete],
                                                             queue: .main)
        source.setEventHandler { [weak self, weak source] in
            guard let events = source?.data else { return }
            Task { @MainActor [weak source] in
                guard self?.usbActive == true, source?.isCancelled == false else { return }
                changed(events)
            }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }

    private func watchUSBRequest() {
        usbRequestWatch?.cancel()
        usbRequestWatch = watchUSB(usbDirectory.appending(path: "request.json")) { [weak self] _ in
            self?.scheduleUSBRequest()
        }
        scheduleUSBRequest()
    }

    private func scheduleUSBRequest() {
        guard usbActive, usbRead == nil, usbOperation == nil else { return }
        usbRead = Task { [weak self] in
            // A direct copy can leave a partial JSON file until the writer closes it.
            for delay in [120, 250, 500] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let self, self.usbActive else { return }
                if let request = self.readUSBRequest() {
                    self.usbRead = nil
                    self.processUSBRequest(request)
                    return
                }
            }
            self?.usbRead = nil
        }
    }

    private func readUSBRequest() -> KiwixUSB.Request? {
        let url = usbDirectory.appending(path: "request.json")
        guard let file = try? KiwixUSB.opening(url) else { return nil }
        defer { try? file.close() }
        guard let bytes = try? file.read(upToCount: 131_073), bytes.count <= 131_072 else { return nil }
        return try? JSONDecoder().decode(KiwixUSB.Request.self, from: bytes)
    }

    private var usbAvailableBytes: Int64 {
        let capacity = try? usbDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                                   .volumeAvailableCapacityKey])
        let free = capacity?.volumeAvailableCapacityForImportantUsage ?? Int64(capacity?.volumeAvailableCapacity ?? 0)
        return max(0, free - Self.diskReserve)
    }

    private func writeUSBReply(_ id: UUID, entries: [KiwixUSB.Entry] = [], error: String? = nil) {
        usbLastReply = id
        let reply = KiwixUSB.Reply(id: id, entries: entries, availableBytes: usbAvailableBytes, error: error)
        do {
            try JSONEncoder().encode(reply).write(to: usbDirectory.appending(path: "reply.json"), options: .atomic)
            usbError = error
        } catch { usbError = error.localizedDescription }
    }

    private func discardUSBUpload(_ request: KiwixUSB.Request) {
        guard request.upload != nil else { return }
        let url = usbDirectory.appending(path: request.id.uuidString + ".upload")
        guard KiwixUSB.FileStamp(url) != nil else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private func processUSBRequest(_ request: KiwixUSB.Request, interrupted: Bool = false) {
        guard usbLastReply != request.id else { return }
        struct ReplyID: Decodable { let id: UUID }
        let reply = usbDirectory.appending(path: "reply.json")
        if let handle = try? KiwixUSB.opening(reply) {
            defer { try? handle.close() }
            if let data = try? handle.read(upToCount: 16_777_216),
               (try? JSONDecoder().decode(ReplyID.self, from: data).id) == request.id {
                usbLastReply = request.id
                return
            }
        }
        guard !interrupted else {
            discardUSBUpload(request)
            writeUSBReply(request.id, error: "Синхронизация прервана. Оставьте Noikos открытым и повторите сверку.")
            return
        }
        guard !busy else {
            discardUSBUpload(request)
            writeUSBReply(request.id, error: "Завершите или отмените текущую загрузку Kiwix и повторите синхронизацию.")
            return
        }
        usbSyncing = true
        usbError = nil
        let usb = usbDirectory
        let installed = archives
        let cached = usbDigests
        usbOperation = Task {
            defer {
                usbSyncing = false
                usbOperation = nil
                scheduleUSBRequest()
            }
            do {
                let work = Task.detached(priority: .userInitiated) {
                    try KiwixUSB.prepare(request, in: usb, installed: installed, cached: cached)
                }
                var result = try await withTaskCancellationHandler(operation: { try await work.value },
                                                                    onCancel: { work.cancel() })
                try Task.checkCancellation()
                guard usbActive, readUSBRequest()?.id == request.id else {
                    discardUSBUpload(request)
                    return
                }
                if let upload = request.upload, let verified = result.upload {
                    try installUSBArchive(upload, requestID: request.id, file: verified.file, info: verified.info, result: &result)
                }
                usbDigests = result.digests
                writeUSBReply(request.id, entries: result.entries)
            } catch {
                discardUSBUpload(request)
                if !Task.isCancelled, readUSBRequest()?.id == request.id {
                    writeUSBReply(request.id, error: error.localizedDescription)
                }
            }
        }
    }

    private func installUSBArchive(_ upload: KiwixUSB.Entry, requestID: UUID, file: KiwixUSB.FileStamp,
                                   info: ZIMInfo, result: inout KiwixUSB.Prepared) throws {
        let source = usbDirectory.appending(path: requestID.uuidString + ".upload")
        guard KiwixUSB.FileStamp(source) == file else { throw NoikosError("Файл ZIM изменился во время проверки.") }
        if result.entries.contains(where: { $0.sha256 == upload.sha256 }) {
            try FileManager.default.removeItem(at: source)
            return
        }
        var id = UUID()
        while archives.contains(where: { $0.id == id }) || transfer?.id == id ||
                FileManager.default.fileExists(atPath: location(id).path) {
            id = UUID()
        }
        let target = location(id)
        try FileManager.default.moveItem(at: source, to: target)
        guard KiwixUSB.FileStamp(target) == file else {
            try? FileManager.default.moveItem(at: target, to: source)
            throw NoikosError("Файл ZIM изменился во время проверки.")
        }
        let details = upload.archive
        let archive = KiwixArchive(id: id, book: details.book, title: details.title.isEmpty ? info.title : details.title,
                                   size: file.size, indexed: info.hasFullText, enabled: details.enabled)
        archives.insert(archive, at: 0)
        save()
        result.entries.insert(KiwixUSB.Entry(archive: archive, sha256: upload.sha256), at: 0)
        result.digests[id] = KiwixUSB.StoredDigest(file: file, sha256: upload.sha256)
    }
}

// The delegate runs on OperationQueue.main. Move the temporary file before
// returning. Background verification can then be resumed from the staged file.
extension KiwixStore: @preconcurrency URLSessionDownloadDelegate {
    private func accepts(_ incoming: URLSessionTask) -> Bool {
        guard let transfer, incoming.taskDescription == transfer.taskDescription, operation == nil,
              transfer.phase != .paused, transfer.phase != .verifying else { return false }
        return task == nil || task?.taskIdentifier == incoming.taskIdentifier
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard accepts(downloadTask), let transfer else { return }
        guard let http = downloadTask.response as? HTTPURLResponse, [200, 206].contains(http.statusCode),
              http.url?.scheme == "https",
              (try? location.resourceValues(forKeys: [.fileSizeKey]).fileSize) == Int(transfer.download.size) else {
            if (transfer.phase ?? .running) == .running && transfer.resuming != true {
                retryMirror(transfer, after: NoikosError("Зеркала Kiwix не вернули полный архив. Повторите загрузку позже."))
            } else {
                savePaused(transfer, data: nil, received: 0)
            }
            return
        }
        do {
            let file = staging(transfer.id)
            try FileManager.default.moveItem(at: location, to: file)
            verify(transfer, at: file)
        } catch { fail(error) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard accepts(downloadTask), let transfer, transfer.phase == .running else { return }
        let fraction = fraction(totalBytesWritten, of: transfer)
        if abs(fraction - (progress ?? 0)) >= 0.0001 || fraction == 1 { progress = fraction }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didResumeAtOffset fileOffset: Int64, expectedTotalBytes: Int64) {
        guard accepts(downloadTask), let transfer, transfer.phase == .running else { return }
        if transfer.resuming == true && fileOffset == 0 { status = "Загружаю заново" }
        progress = fraction(fileOffset, of: transfer)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, accepts(task), let transfer else { return }
        let failure = error as NSError
        let data = failure.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let received = max(task.countOfBytesReceived, transfer.received ?? 0)
        if let data, !data.isEmpty {
            if transfer.resumeData == nil { savePaused(transfer, data: data, received: received) }
            return
        }
        // The separate pause callback can still provide data after cancellation.
        guard transfer.phase != .pausing && transfer.phase != .paused else { return }
        let code = failure.domain == NSURLErrorDomain ? URLError.Code(rawValue: failure.code) : nil
        switch code {
        case .cancelled, .networkConnectionLost, .notConnectedToInternet, .timedOut, .dataNotAllowed:
            savePaused(transfer, data: nil, received: 0)
        default:
            if transfer.resuming == true { savePaused(transfer, data: nil, received: 0) }
            else { retryMirror(transfer, after: error) }
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        backgroundCompletion?()
        backgroundCompletion = nil
    }
}

final class NoikosAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == KiwixStore.sessionID else { completionHandler(); return }
        KiwixStore.shared.backgroundCompletion = completionHandler
    }
}
