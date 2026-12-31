import Foundation

struct ChatSnapshot {
    var items: [ChatItem]
    var contextStart: Int
    var currentScope: String
    var memory: ContextMemory
    var usage: Int
    var generating: Bool
    var usageIsEstimate: Bool?
    var roleID: String?
    var configuration: ChatConfiguration?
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
        var usageIsEstimate: Bool?
        var roleID: String?
        var configuration: ChatConfiguration?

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
    private(set) var photoLibrary: ChatPhotos
    private let queue = DispatchQueue(label: "Noikos.chat-history", qos: .utility)
    // Access only on queue.
    private var manifest: Manifest?
    private var firstUncommittedRow: Int?
    private var pendingMirror: Data?

    struct MirrorFailure: LocalizedError {
        var errorDescription: String? { "Чат сохранён, но не удалось обновить резервную копию." }
    }

    private func updateMirror(_ data: Data) -> Bool {
        let saved = (try? data.write(to: backupURL, options: Self.protection)) != nil
        pendingMirror = saved ? nil : data
        return saved
    }
    private var loadFailed = false
    private var repair: Repair?

    init(directory: URL = URL.applicationSupportDirectory.appending(path: "ChatHistory", directoryHint: .isDirectory),
         photoLibrary: ChatPhotos? = nil) {
        self.directory = directory
        self.photoLibrary = photoLibrary ?? ChatPhotos(directory: directory)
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
            throw NoikosError("История чата сохранена в неподдерживаемом формате.")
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
            throw NoikosError("Не удалось прочитать индекс переписки.")
        }
        let decoder = PropertyListDecoder()
        var seen = Set<UUID>()
        var damaged = Set<Int>()
        var photos = Set<UUID>()
        var lostPhotos = Set<UUID>()
        // Only a different checkpoint of this exact in-flight turn can supply
        // text. Never replay older tool calls, approvals, or hidden reasoning.
        func checkpoint(_ position: Int, expected: UUID?) -> ChatItem? {
            guard let latest, latest.generating, position == latest.rows.count - 1,
                  let expected, let prior = try? decodeIndex(backup), prior.generating,
                  prior.messageIDs == latest.messageIDs, prior.currentScope == latest.currentScope,
                  prior.contextStart == latest.contextStart, prior.roleID == latest.roleID, prior.configuration == latest.configuration,
                  prior.rows.dropLast() == latest.rows.dropLast(), prior.rows[position] != latest.rows[position],
                  let data = try? read(rowURL(prior.rows[position])),
                  let row = try? decoder.decode(Row.self, from: data),
                  row.item.id == expected, !row.item.user, row.item.unavailable != true,
                  !row.item.text.isEmpty, seen.insert(expected).inserted else { return nil }
            return ChatItem(id: expected, user: false, text: row.item.text, unavailable: true,
                            createdAt: row.item.createdAt)
        }
        func readRow(_ position: Int) throws -> ChatItem {
            let id = index.rows[position]
            let user = position.isMultiple(of: 2)
            let expected = index.messageIDs?[position]
            guard let data = try read(rowURL(id)), var row = try? decoder.decode(Row.self, from: data),
                  row.item.user == user, expected == nil || row.item.id == expected,
                  seen.insert(row.item.id).inserted else {
                damaged.insert(position)
                if let answer = checkpoint(position, expected: expected) { return answer }
                // Preserve both the position and the identity of the lost message.
                // Pairing its neighbour with another turn would change the conversation.
                return ChatItem(id: expected ?? UUID(), user: user, unavailable: true)
            }
            let ids = Set(row.photos)
            photos.formUnion(ids)
            for i in row.item.attachments.indices {
                let photo = row.item.attachments[i].id
                guard ids.contains(photo) || row.item.attachments[i].photoUnavailable == true else { continue }
                photos.insert(photo)
                let missing = !photoLibrary.exists(photo)
                row.item.attachments[i].useStoredPhoto(in: photoLibrary, missing: missing)
                if missing { lostPhotos.insert(photo) }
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
        let missing = items.count(where: { $0.unavailable == true && $0.text.isEmpty })
        guard missing < items.count else {
            throw NoikosError("Не удалось прочитать сообщения чата.")
        }
        var result = ChatSnapshot(items: items, contextStart: index.contextStart, currentScope: index.currentScope,
                                  memory: index.memory, usage: index.usage, generating: index.generating,
                                  usageIsEstimate: index.usageIsEstimate, roleID: index.roleID, configuration: index.configuration)
        var notices: [String] = []
        let recoveredAnswer = items.contains { !$0.user && $0.unavailable == true && !$0.text.isEmpty }
        if recoveredAnswer {
            notices.append("Начало прерванного ответа восстановлено из копии. Проверьте последние действия перед повтором.")
        }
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
        if !recoveredAnswer && (latest == nil || missing > 0) { notices.append("Проверьте последние действия перед повтором.") }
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
            catch let failure as MirrorFailure { notices.append(failure.localizedDescription) }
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
        guard !loadFailed else { throw NoikosError("Историю чата не удалось открыть.") }
        guard (0...snapshot.items.count).contains(row), snapshot.items.count.isMultiple(of: 2) else {
            throw NoikosError("Нарушена последовательность сообщений.")
        }
        let first = min(row, firstUncommittedRow ?? row, manifest?.rows.count ?? 0)
        firstUncommittedRow = first
        let mirrored = try write(snapshot, from: first)
        firstUncommittedRow = nil
        if !mirrored { throw MirrorFailure() }
    }

    // Drain queued writes before a move or deletion. A recovered interrupted answer
    // and a failed checkpoint both leave a dirty row even when generation has stopped.
    func finishWrites(recovering snapshot: ChatSnapshot?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                continuation.resume(with: Result {
                    guard let snapshot else { return }
                    // A failed primary still blocks navigation. Once committed, retry
                    // only the mirror, without rewriting rows or trapping the user.
                    if let row = self.firstUncommittedRow {
                        do { try self.commit(snapshot, changedFrom: row) }
                        catch is MirrorFailure { return }
                    } else if let data = self.pendingMirror {
                        _ = self.updateMirror(data)
                    }
                })
            }
        }
    }

    func clear(completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        queue.async {
            self.photoLibrary.purge(suspending: true)
            let result = Result {
                do {
                    try FileManager.default.removeItem(at: self.directory)
                } catch let error as CocoaError where error.code == .fileNoSuchFile {
                    // Clearing a new chat needs no disk write.
                }
                self.manifest = nil
                self.pendingMirror = nil
                self.firstUncommittedRow = nil
                self.loadFailed = false
                self.repair = nil
                self.photoLibrary = ChatPhotos(directory: self.directory)
            }
            if case .failure = result { self.photoLibrary.resume() }
            completion(result)
        }
    }

    private var indexURL: URL { directory.appending(path: "Index.plist") }
    private var backupURL: URL { directory.appending(path: "Index.backup.plist") }
    private var recoveryDirectory: URL { directory.appending(path: "Recovery", directoryHint: .isDirectory) }

    private func rowURL(_ id: UUID) -> URL {
        directory.appending(path: id.uuidString + ".plist")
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

    private func write(_ snapshot: ChatSnapshot, from changedRow: Int) throws -> Bool {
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
                    let url = photoLibrary.url(attachment.id)
                    if attachment.photos !== photoLibrary, !FileManager.default.fileExists(atPath: url.path),
                       let jpeg = attachment.availableJPEG {
                        try jpeg.write(to: url, options: Self.protection)
                    }
                    photos.append(attachment.id)
                    item.attachments[attachmentIndex].stripPhoto()
                }
                let id = UUID()
                staged.append(id)
                try encoder.encode(Row(item: item, photos: photos)).write(to: rowURL(id), options: Self.protection)
                if position < changedRow { rows[position] = id }
                else { rows.append(id) }
            }
            let index = Manifest(rows: rows, messageIDs: snapshot.items.map(\.id),
                                 contextStart: snapshot.contextStart, currentScope: snapshot.currentScope,
                                 memory: snapshot.memory, usage: snapshot.usage, generating: snapshot.generating,
                                 usageIsEstimate: snapshot.usageIsEstimate, roleID: snapshot.roleID, configuration: snapshot.configuration)
            guard index.valid else { throw NoikosError("Нарушена структура истории чата.") }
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
        guard updateMirror(data) else { return false }
        if !repairing {
            for id in oldRows.dropFirst(changedRow) { try? FileManager.default.removeItem(at: rowURL(id)) }
        }
        return true
    }
}
