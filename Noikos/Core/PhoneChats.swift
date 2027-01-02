import Combine
import Darwin
import Foundation

struct PhoneConversation: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var title: String
    var modified: Date
}

private struct ArchivedChatLocation: Sendable {
    let folder: URL
    var needsIdentityWrite = false
}

// Studio reads the open conversation at ChatHistory/Index.plist. Keep that path
// stable and exchange directories, including their attachments, on the same volume.
private struct PhoneHistoryFiles: Sendable {
    let root: URL
    var current: URL { root.appending(path: "ChatHistory", directoryHint: .isDirectory) }
    var archive: URL { root.appending(path: "Conversations", directoryHint: .isDirectory) }

    func header(in folder: URL) throws -> PhoneConversation? {
        let url = folder.appending(path: "Title.plist")
        guard let mode = try entryMode(url) else { return nil }
        guard mode == S_IFREG else { throw NoikosError("Файл названия чата недоступен.") }
        do {
            let data = try Data(contentsOf: url)
            return try PropertyListDecoder().decode(PhoneConversation.self, from: data)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    func write(_ header: PhoneConversation, to folder: URL) throws {
        let url = folder.appending(path: "Title.plist")
        let data = try PropertyListEncoder().encode(header)
        var displaced: URL?
        if let mode = try entryMode(url), mode != S_IFREG || (try? self.header(in: folder)) == nil {
            // Keep unreadable metadata with its conversation. Never write through a link.
            let backup = folder.appending(path: "Title.backup-\(UUID().uuidString)")
            if mode == S_IFREG {
                try FileManager.default.copyItem(at: url, to: backup)
            } else {
                try FileManager.default.moveItem(at: url, to: backup)
                displaced = backup
            }
        }
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            if let displaced { try? FileManager.default.moveItem(at: displaced, to: url) }
            throw error
        }
    }

    func archived(excluding activeID: UUID) throws
        -> (entries: [(row: PhoneConversation, location: ArchivedChatLocation)], skipped: Int, untitled: Int, recovered: Int) {
        var candidates: [(row: PhoneConversation, folder: URL, slot: UUID, header: Result<PhoneConversation?, Error>)] = []
        var skipped = 0
        for folder in try archiveSlots().sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let slot = UUID(uuidString: folder.lastPathComponent) else { continue }
            do {
                guard try isDirectory(folder, allowOtherFileTypes: false) else { continue }
            } catch {
                skipped += 1
                continue
            }
            let header = Result { try self.header(in: folder) }
            if case .success(let row?) = header {
                candidates.append((row, folder, slot, header))
            } else {
                // A switch can preserve unreadable title metadata without a transcript.
                if (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) == ["Title.plist"] { continue }
                let values = try? folder.resourceValues(forKeys: [.contentModificationDateKey])
                let fallback = PhoneConversation(id: slot, title: "Сохранённый чат",
                                                 modified: values?.contentModificationDate ?? .distantPast)
                candidates.append((fallback, folder, slot, header))
            }
        }

        var entries: [(row: PhoneConversation, location: ArchivedChatLocation)] = []
        var claimedIDs: Set<UUID> = [activeID]
        let byID = Dictionary(grouping: candidates, by: { $0.row.id })
        var reservedIDs = Set(byID.keys).union(claimedIDs)
        var untitled = 0
        var recovered = 0
        for candidate in candidates {
            let row = candidate.row
            if row.id == activeID || (byID[row.id]?.count ?? 0) > 1 {
                guard hasHistory(in: candidate.folder) else {
                    skipped += 1
                    continue
                }
            }
            // Persist the fallback identity before this slot can become ChatHistory.
            var location = ArchivedChatLocation(folder: candidate.folder,
                                                needsIdentityWrite: (try? candidate.header.get()) == nil)
            if claimedIDs.insert(row.id).inserted {
                entries.append((row, location))
            } else {
                var id = candidate.slot
                while !reservedIDs.insert(id).inserted { id = UUID() }
                location.needsIdentityWrite = true
                entries.append((PhoneConversation(id: id, title: row.title, modified: row.modified), location))
                recovered += 1
            }
            if case .failure = candidate.header { untitled += 1 }
        }
        return (entries, skipped, untitled, recovered)
    }

    private func hasHistory(in folder: URL) -> Bool {
        ["Index.plist", "Index.backup.plist"].contains {
            (try? entryMode(folder.appending(path: $0))) == S_IFREG
        }
    }

    func archiveSlots() throws -> [URL] {
        guard try isDirectory(archive, allowOtherFileTypes: false) else { return [] }
        do {
            return try FileManager.default.contentsOfDirectory(at: archive, includingPropertiesForKeys: nil)
                .filter { UUID(uuidString: $0.lastPathComponent) != nil }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }

    // lstat checks the entry itself, including a dangling symbolic link.
    private func entryMode(_ path: URL) throws -> mode_t? {
        var attributes = stat()
        guard lstat(path.path, &attributes) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return attributes.st_mode & S_IFMT
    }

    func isDirectory(_ path: URL, allowOtherFileTypes: Bool = true) throws -> Bool {
        guard let mode = try entryMode(path) else { return false }
        if mode == S_IFDIR { return true }
        if allowOtherFileTypes { return false }
        throw NoikosError("Папка «\(path.lastPathComponent)» недоступна.")
    }

    func deleteDirectory(_ path: URL, allowOtherFileTypes: Bool) throws {
        guard try isDirectory(path, allowOtherFileTypes: allowOtherFileTypes) else { return }
        do { try FileManager.default.removeItem(at: path) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { return }
    }

    private func swapWithCurrent(_ incoming: URL) throws {
        guard renamex_np(current.path, incoming.path, UInt32(RENAME_SWAP)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func exchange(outgoing: PhoneConversation?, incoming: URL?, restoredIdentity: PhoneConversation?) async throws -> URL? {
        let files = FileManager.default
        if let incoming {
            guard try isDirectory(incoming) else {
                throw NoikosError("Папка чата недоступна.")
            }
            // After a restart the incoming history must identify itself even if
            // the app stopped before updating the active selection.
            if let restoredIdentity { try write(restoredIdentity, to: incoming) }
        }
        if let outgoing {
            try write(outgoing, to: current)
            if let incoming {
                try swapWithCurrent(incoming)
                return incoming
            }
            var directory = archive
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            let slot = directory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try files.moveItem(at: current, to: slot)
            return slot
        }
        if let incoming {
            guard try isDirectory(current, allowOtherFileTypes: false) else {
                try files.moveItem(at: incoming, to: current)
                return nil
            }
            // ChatStore also treats a lone title as empty. Exchange first so
            // a failed switch cannot lose that title or the incoming history.
            let entries = try files.contentsOfDirectory(atPath: current.path)
            guard entries.isEmpty || entries == ["Title.plist"] else {
                throw NoikosError("В папке текущего чата остались данные. Переключение отменено.")
            }
            let title = try? header(in: current)
            try swapWithCurrent(incoming)
            // Clean only the recognized metadata. Preserve any unreadable
            // contents for recovery, even if they appeared during the swap.
            if let title, (try? header(in: incoming)) == title {
                _ = unlink(incoming.appending(path: "Title.plist").path)
            }
            _ = rmdir(incoming.path)
        }
        return nil
    }
}

@MainActor
final class PhoneChats: ObservableObject {
    private struct Draft {
        let text: String
        let files: [Attachment]
        let skill: String?
        let group: ToolGroup?
        let role: ChatRole?
        var title: String?
    }

    @Published private(set) var chat: ChatSession
    @Published private(set) var activeID: UUID
    let reminderConversation = ReminderConversation()
    @Published private(set) var changing = true {
        didSet { reminderConversation.bind(changing ? nil : chat) }
    }
    private var needsInitialLoad = true
    @Published private var history: [PhoneConversation] = []
    @Published private var title: String?
    @Published var problem: String?
    private var folders: [UUID: ArchivedChatLocation] = [:]
    private var drafts: [UUID: Draft] = [:]
    private let files: PhoneHistoryFiles
    let artifactStateStore: ArtifactStateStore
    private let defaults: UserDefaults
    private let activeIdentityKey: String
    private let adapters: URL

    init(catalog: ModelCatalog, skills: SkillLibrary, hub: ToolHub, engine: any ChatInference = OnDeviceEngine(),
         directory: URL = .applicationSupportDirectory, defaults: UserDefaults = .standard,
         adapters: URL = ModelStudioAdapter.directory) {
        let files = PhoneHistoryFiles(root: directory)
        self.files = files
        let isDefaultDirectory = directory.standardizedFileURL.path == URL.applicationSupportDirectory.standardizedFileURL.path
        self.artifactStateStore = isDefaultDirectory
            ? .shared : ArtifactStateStore(root: directory.appending(path: "ArtifactState", directoryHint: .isDirectory))
        self.defaults = defaults
        self.adapters = adapters
        let identityKey = isDefaultDirectory ? "conversation.activeIdentity"
            : "conversation.activeIdentity." + ArtifactStateStore.revision(of: directory.standardizedFileURL.path)
        self.activeIdentityKey = identityKey
        self.activeID = defaults.string(forKey: identityKey).flatMap(UUID.init(uuidString:)) ?? UUID()
        self.chat = ChatSession(catalog: catalog, skills: skills, hub: hub, engine: engine, defaults: defaults,
                                store: ChatStore(directory: files.current), studioAdapterDirectory: adapters, deferHistory: true)
    }

    func loadInitialHistory() async {
        guard needsInitialLoad else { return }
        needsInitialLoad = false
        defer {
            defaults.set(activeID.uuidString, forKey: activeIdentityKey)
            changing = false
        }
        let files = self.files
        let current = await Task.detached(priority: .userInitiated) {
            Result<(header: PhoneConversation?, exists: Bool), Error> {
                guard try files.isDirectory(files.current, allowOtherFileTypes: false) else { return (nil, false) }
                return (try? files.header(in: files.current), true)
            }
        }.value
        switch current {
        case .success(let current):
            if let header = current.header {
                activeID = header.id
                title = header.title
            } else if !current.exists, defaults.string(forKey: activeIdentityKey) != nil {
                // A switch can move the outgoing folder before the active selection is updated.
                activeID = UUID()
            }
            chat.bindFolder(to: activeID, defaults: defaults)
            await chat.restoreHistory()
        case .failure(let error):
            chat.bindFolder(to: activeID, defaults: defaults)
            await chat.restoreHistory(directoryError: error)
        }
        do {
            let activeID = self.activeID
            let archived = try await Task.detached(priority: .userInitiated) { try files.archived(excluding: activeID) }.value
            history = archived.entries.map(\.row)
            folders = Dictionary(uniqueKeysWithValues: archived.entries.map { ($0.row.id, $0.location) })
            var warnings: [String] = []
            if archived.skipped > 0 {
                warnings.append("Некоторые чаты не показаны из-за недоступных папок или совпадающих идентификаторов (\(archived.skipped)). Их файлы сохранены.")
            }
            if archived.recovered > 0 {
                warnings.append("Чаты с совпадающими идентификаторами показаны отдельными записями (\(archived.recovered)).")
            }
            if archived.untitled > 0 {
                warnings.append("Не удалось прочитать названия чатов (\(archived.untitled)). Они показаны как «Сохранённый чат».")
            }
            if !warnings.isEmpty { problem = warnings.joined(separator: "\n") }
        } catch { problem = "Не удалось открыть список чатов. \(error.localizedDescription)" }
    }

    private var hasTranscript: Bool { !chat.items.isEmpty || chat.hasUnavailableHistory || chat.historyRecoveryNotice != nil }
    private var hasDraft: Bool {
        !chat.draft.isEmpty || !chat.attachments.isEmpty || (!hasTranscript && chat.chatFolder != nil)
    }
    private var activeRow: PhoneConversation? {
        guard hasTranscript || hasDraft else { return nil }
        return PhoneConversation(id: activeID, title: title ?? suggestedTitle,
                                 modified: chat.items.last?.createdAt ?? .now)
    }
    private var suggestedTitle: String {
        var result = ""
        var space = false
        for character in chat.items.first?.text ?? "" {
            if character.isWhitespace { space = !result.isEmpty; continue }
            if space { result.append(" "); space = false }
            result.append(character)
            if result.count >= 86 { return String(result.prefix(86)) }
        }
        if !result.isEmpty { return result }
        if hasTranscript { return "Сохранённый чат" }
        if let folder = chat.chatFolder { return "Черновик · " + folder.name }
        return "Черновик"
    }
    var conversations: [PhoneConversation] {
        var list = history
        if let activeRow { list.append(activeRow) }
        return list.sorted { $0.modified > $1.modified }
    }
    var canRemoveAll: Bool {
        if !conversations.isEmpty { return true }
        do {
            if try files.isDirectory(files.current, allowOtherFileTypes: false) { return true }
            return try files.archiveSlots().contains { try files.isDirectory($0) }
        } catch { return true }
    }

    func rename(_ id: UUID, to value: String) {
        let name = String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        guard !changing, !name.isEmpty, var row = conversations.first(where: { $0.id == id }) else { return }
        row.title = name
        do {
            if id == activeID {
                if hasTranscript { try files.write(row, to: files.current) }
                title = name
            } else if let index = history.firstIndex(where: { $0.id == id }) {
                if let location = folders[id] {
                    try files.write(row, to: location.folder)
                    folders[id]?.needsIdentityWrite = false
                }
                drafts[id]?.title = name
                history[index] = row
            }
        } catch { problem = "Не удалось сохранить название. \(error.localizedDescription)" }
    }

    private func forgetChat(_ id: UUID) {
        chat.hub.reminders.detach(chatID: id)
        ChatFolder.remove(id, in: defaults, documents: chat.hub.documents)
        artifactStateStore.removeChat(id)
    }

    func newChat() async {
        guard !changing, !chat.busy else { return }
        if activeRow == nil {
            chat.updateFolder(nil)
            chat.selectedSkill = nil
            chat.selectedGroup = nil
            chat.selectDraftRole(nil)
            return
        }
        await open(nil)
    }

    func select(_ id: UUID) async {
        guard id != activeID, let selected = history.first(where: { $0.id == id }) else { return }
        await open(selected)
    }

    private func open(_ selected: PhoneConversation?) async {
        guard !changing, !chat.busy else { return }
        changing = true
        defer { changing = false }
        do {
            try await chat.pauseHistory(discarding: false)
            let outgoing = activeRow
            let incoming = selected.flatMap { folders[$0.id] }
            let restoredIdentity = incoming?.needsIdentityWrite == true ? selected : nil
            let slot = try await files.exchange(outgoing: hasTranscript ? outgoing : nil,
                                                incoming: incoming?.folder, restoredIdentity: restoredIdentity)
            if let outgoing {
                history.append(outgoing)
                folders[outgoing.id] = slot.map { ArchivedChatLocation(folder: $0) }
                if hasDraft {
                    drafts[outgoing.id] = Draft(text: chat.draft, files: chat.attachments,
                                                skill: chat.selectedSkill, group: chat.selectedGroup,
                                                role: chat.draftRoleOverride, title: title)
                }
            } else {
                chat.updateFolder(nil)
            }
            if let selected {
                history.removeAll { $0.id == selected.id }
                folders[selected.id] = nil
            }
            await activate(selected)
        } catch {
            chat.resumeHistory()
            problem = "Не удалось переключить чат. \(error.localizedDescription)"
        }
    }

    private func activate(_ selected: PhoneConversation?) async {
        await chat.engine.resetConversation()
        chat.hub.setSkillServers([])
        let store = ChatStore(directory: files.current)
        let next = ChatSession(catalog: chat.catalog, skills: chat.skills, hub: chat.hub, engine: chat.engine,
                               defaults: defaults, store: store, studioAdapterDirectory: adapters, deferHistory: true)
        activeID = selected?.id ?? UUID()
        defaults.set(activeID.uuidString, forKey: activeIdentityKey)
        title = selected?.title
        next.bindFolder(to: activeID, defaults: defaults)
        chat = next
        await next.restoreHistory()
        if let draft = drafts.removeValue(forKey: activeID) {
            if next.items.isEmpty && !next.hasUnavailableHistory && next.historyRecoveryNotice == nil { title = draft.title }
            next.draft = draft.text
            next.selectDraftRole(draft.role)
            next.attachments = draft.files.map { file in
                guard file.photos != nil else { return file }
                var restored = file
                restored.useStoredPhoto(in: store.photoLibrary, missing: !store.photoLibrary.exists(file.id))
                return restored
            }
            if let skill = draft.skill, next.isSkillAvailable(skill) { next.selectedSkill = skill }
            if let group = draft.group, next.availableTools.contains(where: group.includes) { next.selectedGroup = group }
        }
    }

    func remove(_ id: UUID) async { await remove(ids: [id]) }
    func removeAll() async {
        guard !changing, !chat.busy else { return }
        changing = true
        defer { changing = false }
        do { try await chat.pauseHistory(discarding: true) }
        catch { problem = error.localizedDescription; return }

        let result = await Self.deleteAll(files)
        let removed = history.filter { row in
            guard let location = folders[row.id] else { return true }
            return result.archiveError == nil && result.failures[location.folder.path] == nil
        }
        let removedIDs = Set(removed.map(\.id))
        for id in removedIDs { forgetChat(id) }
        if result.failures[files.current.path] == nil { forgetChat(activeID) }
        if result.archiveError == nil && result.failures.isEmpty { artifactStateStore.removeChats(keeping: []) }
        history.removeAll { removedIDs.contains($0.id) }
        for id in removedIDs {
            folders[id] = nil
            drafts[id] = nil
        }
        if result.failures[files.current.path] == nil {
            await activate(nil)
        } else {
            chat.resumeHistory()
        }
        let errors = [result.archiveError].compactMap { $0 } + result.failures.values
        problem = errors.isEmpty ? nil : "Не удалось удалить все чаты. " + Set(errors).sorted().joined(separator: "\n")
    }

    private nonisolated static func deleteAll(_ files: PhoneHistoryFiles) async
        -> (archiveError: String?, failures: [String: String]) {
        var failures: [String: String] = [:]
        var archiveError: String?
        do {
            for slot in try files.archiveSlots() {
                do { try files.deleteDirectory(slot, allowOtherFileTypes: true) }
                catch { failures[slot.path] = error.localizedDescription }
            }
        } catch { archiveError = error.localizedDescription }
        do { try files.deleteDirectory(files.current, allowOtherFileTypes: false) }
        catch { failures[files.current.path] = error.localizedDescription }
        return (archiveError, failures)
    }

    private func remove(ids: Set<UUID>) async {
        guard !changing, !chat.busy, !ids.isEmpty else { return }
        changing = true
        defer { changing = false }
        let clearCurrent = ids.contains(activeID)
        if clearCurrent {
            do { try await chat.pauseHistory(discarding: true) }
            catch { problem = error.localizedDescription; return }
        }
        var paths = folders.filter { ids.contains($0.key) }.mapValues(\.folder)
        if clearCurrent { paths[activeID] = files.current }
        let failed = await Self.delete(paths)
        let removed = ids.subtracting(failed)
        for id in removed { forgetChat(id) }
        history.removeAll { removed.contains($0.id) }
        for id in removed {
            folders[id] = nil
            drafts[id] = nil
        }
        if removed.contains(activeID) {
            await activate(nil)
        } else if clearCurrent {
            chat.resumeHistory()
        }
        if !failed.isEmpty { problem = "Не удалось удалить чаты (\(failed.count)). Повторите попытку." }
    }

    private nonisolated static func delete(_ paths: [UUID: URL]) async -> Set<UUID> {
        var failed = Set<UUID>()
        for (id, path) in paths {
            do { try FileManager.default.removeItem(at: path) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { continue }
            catch { failed.insert(id) }
        }
        return failed
    }
}
