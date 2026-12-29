import Foundation
import ImageIO

struct ChatSnapshot {
    var items: [ChatItem]
    var contextStart: Int
    var currentScope: String
    var memory: ContextMemory
    var usage: Int
    var generating: Bool
    var recoveryNotice: String?

    mutating func markInterrupted() {
        guard generating, let index = items.indices.last, !items[index].user else { return }
        items[index].status = nil
        items[index].isReasoning = false
        items[index].markInterrupted(.closed)
        for i in items[index].activities.indices where items[index].activities[i].result.isEmpty {
            switch items[index].activities[i].writeState {
            case .executing:
                items[index].activities[i].markUnknown()
            case .awaitingApproval:
                items[index].activities[i].writeState = .declined
                items[index].activities[i].failed = true
                items[index].activities[i].result = "Действие не было подтверждено."
            case .completed: break
            default:
                items[index].activities[i].failed = true
                items[index].activities[i].result = "Выполнение прервано."
            }
        }
        generating = false
    }
}

final class ChatStore: @unchecked Sendable {
    private struct Row: Codable {
        var item: ChatItem
        let photos: [UUID]
    }

    private struct Manifest: Codable {
        var version = 1
        var rows: [UUID]
        var messageIDs: [UUID]?
        var contextStart: Int
        var currentScope: String
        var memory: ContextMemory
        var usage: Int
        var generating: Bool

        var valid: Bool {
            !rows.isEmpty && rows.count.isMultiple(of: 2) && Set(rows).count == rows.count &&
                (messageIDs.map { $0.count == rows.count && Set($0).count == rows.count } ?? true) &&
                (0...rows.count).contains(contextStart) && contextStart.isMultiple(of: 2) &&
                (contextStart...rows.count).contains(memory.start) && memory.start.isMultiple(of: 2)
        }
    }

    // Keep the original index and damaged files separate from the new live references.
    // A replacement row must never be treated as evidence that the old files are garbage.
    private struct Repair {
        let original: Data
        let positions: Set<Int>
        let archiveID = UUID()
    }

    private static let protection: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]

    private let directory: URL
    private let queue = DispatchQueue(label: "SuperGem.chat-history", qos: .utility)
    // Access only on queue.
    private var manifest: Manifest?
    private var firstUncommittedRow: Int?
    private var loadFailed = false
    private var repair: Repair?

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "ChatHistory", directoryHint: .isDirectory)) {
        self.directory = directory
    }

    func load(recent: (@Sendable ([ChatItem]) -> Void)? = nil) throws -> ChatSnapshot? {
        try queue.sync {
            do {
                loadFailed = false
                return try restore(recent: recent)
            } catch {
                loadFailed = true
                throw error
            }
        }
    }

    // A locked file or an I/O failure is not a missing file. Never persist a
    // replacement for data that is merely inaccessible at the time of launch.
    private func read(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url, options: .mappedIfSafe) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private func decodeIndex(_ data: Data?) throws -> Manifest? {
        guard let data else { return nil }
        struct Header: Decodable { let version: Int }
        let decoder = PropertyListDecoder()
        if let header = try? decoder.decode(Header.self, from: data), header.version != 1 {
            throw SuperGemError("История чата сохранена в неподдерживаемом формате.")
        }
        guard let index = try? decoder.decode(Manifest.self, from: data), index.valid else { return nil }
        return index
    }

    // Older chats can have an intact message order but unreadable context
    // metadata and no backup. Show the transcript without replaying it.
    private func isolatedIndex(_ data: Data?) -> Manifest? {
        struct Order: Decodable {
            let version: Int
            let rows: [UUID]
            let messageIDs: [UUID]?
            let generating: Bool?
        }
        guard let data, let order = try? PropertyListDecoder().decode(Order.self, from: data),
              order.version == 1 else { return nil }
        let end = order.rows.count
        let index = Manifest(rows: order.rows, messageIDs: order.messageIDs, contextStart: end, currentScope: "",
                             memory: ContextMemory(start: end), usage: 0, generating: order.generating ?? true)
        return index.valid ? index : nil
    }

    private func restore(recent: (@Sendable ([ChatItem]) -> Void)?) throws -> ChatSnapshot? {
        let primary = try read(indexURL)
        let latest = try decodeIndex(primary)
        let backup = latest == nil ? try read(backupURL) : try? read(backupURL)
        let validated = try latest ?? decodeIndex(backup)
        guard let index = validated ?? isolatedIndex(primary) ?? isolatedIndex(backup), let original = primary ?? backup else {
            if primary == nil, backup == nil {
                do {
                    let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
                    if files.allSatisfy({ $0 == "Title.plist" }) { return nil }
                } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
            }
            // Loose files may be uncommitted checkpoints. They carry neither
            // the authoritative order nor the boundary between providers.
            throw SuperGemError("Не удалось прочитать индекс переписки.")
        }
        let decoder = PropertyListDecoder()
        var seen = Set<UUID>()
        var damaged = Set<Int>()
        var photos = Set<UUID>()
        var lostPhotos = Set<UUID>()
        func readRow(_ position: Int) throws -> ChatItem {
            let id = index.rows[position]
            let user = position.isMultiple(of: 2)
            let expected = index.messageIDs?[position]
            guard let data = try read(rowURL(id)), var row = try? decoder.decode(Row.self, from: data),
                  row.item.user == user, expected == nil || row.item.id == expected,
                  seen.insert(row.item.id).inserted else {
                damaged.insert(position)
                // Preserve both the position and the identity of the lost message.
                // Pairing its neighbour with another turn would change the conversation.
                return ChatItem(id: expected ?? UUID(), user: user, unavailable: true)
            }
            let ids = Set(row.photos)
            photos.formUnion(ids)
            for i in row.item.attachments.indices {
                let photo = row.item.attachments[i].id
                guard ids.contains(photo) || row.item.attachments[i].photoUnavailable == true else { continue }
                // Keep the photo reference even when access is temporary. A later
                // launch can restore the bytes without rewriting the message.
                if let jpeg = try? read(photoURL(photo)), jpeg.suffix(2).elementsEqual([0xff, 0xd9]),
                   let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
                   CGImageSourceGetCount(source) > 0, CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete {
                    row.item.attachments[i].jpeg = jpeg
                    row.item.attachments[i].photoUnavailable = nil
                } else {
                    row.item.attachments[i].jpeg = nil
                    row.item.attachments[i].photoUnavailable = true
                    lostPhotos.insert(photo)
                }
            }
            return row.item
        }

        // Decode the last six exchanges first, reusing those same rows for the
        // final transcript. Only a complete snapshot can be committed or replayed.
        let split = recent == nil ? 0 : max(0, index.rows.count - 12)
        var items: [ChatItem]
        if split > 0 {
            let tail = try (split..<index.rows.count).map(readRow)
            recent?(tail)
            items = []
            items.reserveCapacity(index.rows.count)
            for position in 0..<split { items.append(try readRow(position)) }
            items.append(contentsOf: tail)
        } else {
            items = try index.rows.indices.map(readRow)
        }
        let missing = items.count(where: { $0.unavailable == true })
        guard missing < items.count else {
            throw SuperGemError("Не удалось прочитать сообщения чата.")
        }
        var result = ChatSnapshot(items: items, contextStart: index.contextStart, currentScope: index.currentScope,
                                  memory: index.memory, usage: index.usage, generating: index.generating)
        var notices: [String] = []
        if validated == nil {
            notices.append("Сообщения восстановлены. Модель начнёт с нового контекста.")
        } else if latest == nil {
            notices.append("Чат восстановлен из резервной копии.")
        }
        if missing > 0 {
            notices.append(lostPhotos.isEmpty ? "Часть сообщений недоступна." : "Часть сообщений и фото недоступна.")
        } else if !lostPhotos.isEmpty {
            notices.append("Некоторые фотографии недоступны.")
        }
        if latest == nil || missing > 0 { notices.append("Проверьте последние действия перед повтором.") }
        if !damaged.isEmpty {
            result.memory = ContextMemory(start: index.contextStart)
            result.usage = 0
        }
        result.markInterrupted()
        manifest = index
        if index.generating, let last = items.indices.last {
            firstUncommittedRow = min(last, firstUncommittedRow ?? last)
        }
        if latest == nil || !damaged.isEmpty {
            repair = Repair(original: original, positions: damaged)
            // Publish a readable index for the next launch and for Studio. Keep
            // the in-memory transcript usable if the disk is temporarily full.
            do { try commit(result, changedFrom: items.count) }
            catch { notices.append("Не удалось сохранить восстановленную историю.") }
        } else if let primary {
            // Seed a mirror for existing v1 histories and finish an interrupted mirror update.
            if backup != primary {
                do { try primary.write(to: backupURL, options: Self.protection) }
                catch { notices.append("Не удалось сохранить резервный индекс.") }
            }
            if notices.isEmpty, !FileManager.default.fileExists(atPath: recoveryDirectory.path) {
                pruneOrphans(rows: Set(index.rows), photos: photos)
            }
        }
        if !notices.isEmpty { result.recoveryNotice = notices.joined(separator: " ") }
        return result
    }

    func save(_ snapshot: ChatSnapshot, changedFrom row: Int,
              completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        queue.async { completion(Result { try self.commit(snapshot, changedFrom: row) }) }
    }

    private func commit(_ snapshot: ChatSnapshot, changedFrom row: Int) throws {
        guard !loadFailed else { throw SuperGemError("Историю чата не удалось открыть.") }
        guard (0...snapshot.items.count).contains(row), snapshot.items.count.isMultiple(of: 2) else {
            throw SuperGemError("Нарушена последовательность сообщений.")
        }
        let first = min(row, firstUncommittedRow ?? row, manifest?.rows.count ?? 0)
        firstUncommittedRow = first
        try write(snapshot, from: first)
        firstUncommittedRow = nil
    }

    // Drain queued writes before a move or deletion. A recovered interrupted answer
    // and a failed checkpoint both leave a dirty row even when generation has stopped.
    func finishWrites(recovering snapshot: ChatSnapshot?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                continuation.resume(with: Result {
                    guard let row = self.firstUncommittedRow, let snapshot else { return }
                    try self.commit(snapshot, changedFrom: row)
                })
            }
        }
    }

    func clear(completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        queue.async {
            let result = Result {
                do {
                    try FileManager.default.removeItem(at: self.directory)
                } catch let error as CocoaError where error.code == .fileNoSuchFile {
                    // Clearing a new chat needs no disk write.
                }
                self.manifest = nil
                self.firstUncommittedRow = nil
                self.loadFailed = false
                self.repair = nil
            }
            completion(result)
        }
    }

    private var indexURL: URL { directory.appending(path: "Index.plist") }
    private var backupURL: URL { directory.appending(path: "Index.backup.plist") }
    private var recoveryDirectory: URL { directory.appending(path: "Recovery", directoryHint: .isDirectory) }

    private func rowURL(_ id: UUID) -> URL {
        directory.appending(path: id.uuidString + ".plist")
    }

    private func photoURL(_ id: UUID) -> URL {
        directory.appending(path: id.uuidString + ".jpeg")
    }

    private func pruneOrphans(rows: Set<UUID>, photos: Set<UUID>) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        for file in files {
            guard let id = UUID(uuidString: file.deletingPathExtension().lastPathComponent) else { continue }
            if (file.pathExtension == "plist" && !rows.contains(id)) || (file.pathExtension == "jpeg" && !photos.contains(id)) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    private func write(_ snapshot: ChatSnapshot, from changedRow: Int) throws {
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        var privateDirectory = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try privateDirectory.setResourceValues(values)

        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let oldRows = manifest?.rows ?? []
        var rows = Array(oldRows.prefix(changedRow))
        var staged: [UUID] = []
        let recovered = repair?.positions.filter { $0 < changedRow }.sorted() ?? []
        if let repair {
            try FileManager.default.createDirectory(at: recoveryDirectory, withIntermediateDirectories: true)
            let original = recoveryDirectory.appending(path: repair.archiveID.uuidString + ".plist")
            try repair.original.write(to: original, options: Self.protection)
        }
        let data: Data
        do {
            for position in recovered + Array(changedRow..<snapshot.items.count) {
                var item = snapshot.items[position]
                var photos: [UUID] = []
                for attachmentIndex in item.attachments.indices {
                    let attachment = item.attachments[attachmentIndex]
                    guard attachment.isPhoto else { continue }
                    let url = photoURL(attachment.id)
                    if let jpeg = attachment.availableJPEG, !FileManager.default.fileExists(atPath: url.path) {
                        try jpeg.write(to: url, options: Self.protection)
                    }
                    photos.append(attachment.id)
                    item.attachments[attachmentIndex].jpeg = nil
                    item.attachments[attachmentIndex].photoUnavailable = nil
                }
                let id = UUID()
                staged.append(id)
                try encoder.encode(Row(item: item, photos: photos)).write(to: rowURL(id), options: Self.protection)
                if position < changedRow { rows[position] = id }
                else { rows.append(id) }
            }
            let index = Manifest(rows: rows, messageIDs: snapshot.items.map(\.id),
                                 contextStart: snapshot.contextStart, currentScope: snapshot.currentScope,
                                 memory: snapshot.memory, usage: snapshot.usage, generating: snapshot.generating)
            guard index.valid else { throw SuperGemError("Нарушена структура истории чата.") }
            data = try encoder.encode(index)
            try data.write(to: indexURL, options: Self.protection)
            manifest = index
        } catch {
            for id in staged { try? FileManager.default.removeItem(at: rowURL(id)) }
            throw error
        }
        // The primary index is already committed. A mirror failure must not
        // roll back its rows or delete anything referenced by the older mirror.
        let repairing = repair != nil
        repair = nil
        try data.write(to: backupURL, options: Self.protection)
        guard !repairing else { return }
        for id in oldRows.dropFirst(changedRow) { try? FileManager.default.removeItem(at: rowURL(id)) }
    }
}
