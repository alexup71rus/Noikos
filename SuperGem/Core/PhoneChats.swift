import Combine
import Darwin
import Foundation

struct PhoneConversation: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var title: String
    var modified: Date
}

// Studio reads the open conversation at ChatHistory/Index.plist. Keep that path
// stable and exchange directories, including their attachments, on the same volume.
private struct PhoneHistoryFiles: Sendable {
    let root: URL
    var current: URL { root.appending(path: "ChatHistory", directoryHint: .isDirectory) }
    var archive: URL { root.appending(path: "Conversations", directoryHint: .isDirectory) }

    func header(in folder: URL) -> PhoneConversation? {
        guard let data = try? Data(contentsOf: folder.appending(path: "Title.plist")) else { return nil }
        return try? PropertyListDecoder().decode(PhoneConversation.self, from: data)
    }

    func write(_ header: PhoneConversation, to folder: URL) throws {
        try PropertyListEncoder().encode(header).write(to: folder.appending(path: "Title.plist"),
            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func archived() throws -> [(PhoneConversation, URL)] {
        guard try isDirectory(archive, allowOtherFileTypes: false) else { return [] }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        let folders: [URL]
        do {
            folders = try FileManager.default.contentsOfDirectory(at: archive, includingPropertiesForKeys: Array(keys))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
        return try folders.compactMap { folder in
            guard let slot = UUID(uuidString: folder.lastPathComponent) else { return nil }
            let values = try folder.resourceValues(forKeys: keys)
            guard values.isDirectory == true, values.isSymbolicLink != true else { return nil }
            let row = header(in: folder) ?? PhoneConversation(id: slot, title: "Сохранённый чат",
                                                             modified: values.contentModificationDate ?? .distantPast)
            return (row, folder)
        }
    }

    func archiveSlots() throws -> [URL] {
        guard try isDirectory(archive, allowOtherFileTypes: false) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: archive, includingPropertiesForKeys: nil)
            .filter { UUID(uuidString: $0.lastPathComponent) != nil }
    }

    // lstat checks the entry itself, including a dangling symbolic link.
    func isDirectory(_ path: URL, allowOtherFileTypes: Bool = true) throws -> Bool {
        var attributes = stat()
        guard lstat(path.path, &attributes) == 0 else {
            if errno == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        if attributes.st_mode & S_IFMT == S_IFDIR { return true }
        if allowOtherFileTypes { return false }
        throw SuperGemError("Папка «\(path.lastPathComponent)» недоступна.")
    }

    func deleteDirectory(_ path: URL, allowOtherFileTypes: Bool) throws {
        guard try isDirectory(path, allowOtherFileTypes: allowOtherFileTypes) else { return }
        do { try FileManager.default.removeItem(at: path) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { return }
    }

    func exchange(outgoing: PhoneConversation?, incoming: URL?) throws -> URL? {
        let files = FileManager.default
        if let incoming {
            let properties = try incoming.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard properties.isDirectory == true, properties.isSymbolicLink != true else {
                throw SuperGemError("Папка чата недоступна.")
            }
        }
        if let outgoing {
            try write(outgoing, to: current)
            if let incoming {
                guard renamex_np(current.path, incoming.path, UInt32(RENAME_SWAP)) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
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
            // An unused chat has no directory. Only remove an empty directory left by a failed save.
            if files.fileExists(atPath: current.path), rmdir(current.path) != 0 {
                throw SuperGemError("В папке текущего чата остались данные. Переключение отменено.")
            }
            try files.moveItem(at: incoming, to: current)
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
        var title: String?
    }

    @Published private(set) var chat: ChatSession
    @Published private(set) var activeID: UUID
    @Published private(set) var changing = true
    private var needsInitialLoad = true
    @Published private var history: [PhoneConversation] = []
    @Published private var title: String?
    @Published var problem: String?
    private var folders: [UUID: URL] = [:]
    private var drafts: [UUID: Draft] = [:]
    private let files: PhoneHistoryFiles
    private let defaults: UserDefaults
    private let adapters: URL

    init(catalog: ModelCatalog, skills: SkillLibrary, hub: ToolHub, engine: any ChatInference = OnDeviceEngine(),
         directory: URL = .applicationSupportDirectory, defaults: UserDefaults = .standard,
         adapters: URL = ModelStudioAdapter.directory) {
        let files = PhoneHistoryFiles(root: directory)
        self.files = files
        self.defaults = defaults
        self.adapters = adapters
        self.activeID = UUID()
        self.chat = ChatSession(catalog: catalog, skills: skills, hub: hub, engine: engine, defaults: defaults,
                                store: ChatStore(directory: files.current), studioAdapterDirectory: adapters, deferHistory: true)
    }

    func loadInitialHistory() async {
        guard needsInitialLoad else { return }
        needsInitialLoad = false
        defer { changing = false }
        let files = self.files
        let current = await Task.detached(priority: .userInitiated) {
            Result { try files.isDirectory(files.current, allowOtherFileTypes: false) ? files.header(in: files.current) : nil }
        }.value
        switch current {
        case .success(let header):
            if let header { activeID = header.id; title = header.title }
            await chat.restoreHistory()
        case .failure(let error):
            await chat.restoreHistory(directoryError: error)
        }
        do {
            let archived = try await Task.detached(priority: .userInitiated) { try files.archived() }.value
            for (row, folder) in archived {
                guard row.id != activeID, folders[row.id] == nil else {
                    throw SuperGemError("Найдены две переписки с одинаковым идентификатором.")
                }
                history.append(row)
                folders[row.id] = folder
            }
        } catch { problem = "Не удалось открыть список чатов. \(error.localizedDescription)" }
    }

    private var hasTranscript: Bool { !chat.items.isEmpty || chat.hasUnavailableHistory || chat.historyRecoveryNotice != nil }
    private var hasDraft: Bool { !chat.draft.isEmpty || !chat.attachments.isEmpty }
    private var activeRow: PhoneConversation? {
        guard hasTranscript || hasDraft else { return nil }
        let text = chat.items.first?.text.split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
        let fallback = hasTranscript ? "Сохранённый чат" : "Черновик"
        return PhoneConversation(id: activeID, title: title ?? (text.isEmpty ? fallback : String(text.prefix(86))),
                                 modified: chat.items.last?.createdAt ?? .now)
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
                if let folder = folders[id] { try files.write(row, to: folder) }
                drafts[id]?.title = name
                history[index] = row
            }
        } catch { problem = "Не удалось сохранить название. \(error.localizedDescription)" }
    }

    func newChat() async {
        guard !changing, !chat.busy else { return }
        if activeRow == nil {
            chat.selectedSkill = nil
            chat.selectedGroup = nil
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
            let slot = try files.exchange(outgoing: hasTranscript ? outgoing : nil,
                                          incoming: selected.flatMap { folders[$0.id] })
            if let outgoing {
                history.append(outgoing)
                folders[outgoing.id] = slot
                if hasDraft {
                    drafts[outgoing.id] = Draft(text: chat.draft, files: chat.attachments,
                                                skill: chat.selectedSkill, group: chat.selectedGroup, title: title)
                }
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
        title = selected?.title
        chat = next
        await next.restoreHistory()
        if let draft = drafts.removeValue(forKey: activeID) {
            if next.items.isEmpty && !next.hasUnavailableHistory && next.historyRecoveryNotice == nil { title = draft.title }
            next.draft = draft.text
            next.attachments = draft.files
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
            guard let folder = folders[row.id] else { return true }
            return result.archiveError == nil && result.failures[folder.path] == nil
        }
        let removedIDs = Set(removed.map(\.id))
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
        var paths = folders.filter { ids.contains($0.key) }
        if clearCurrent { paths[activeID] = files.current }
        let failed = await Self.delete(paths)
        let removed = ids.subtracting(failed)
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
