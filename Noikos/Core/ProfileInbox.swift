import Foundation
import Combine

// The paired Mac talks to the development app container via devicectl.
// Only an active app can accept a new round. A payload on its own does nothing.
@MainActor
final class ProfileInbox: ObservableObject {
    static let shared = ProfileInbox()
    private let folder: URL
    private weak var chats: PhoneChats?
    private var watch: DispatchSourceFileSystemObject?
    private var pending: (id: UUID, initial: USBProfile)?
    private var expiry: Task<Void, Never>?
    private var received = Set<URL>()
    @Published private(set) var progress: String?
    @Published private(set) var problem: String?

    init(folder: URL = URL.cachesDirectory.appending(path: "NoikosProfileUSB", directoryHint: .isDirectory)) {
        self.folder = folder
    }

    func setActive(_ active: Bool, chats: PhoneChats) {
        guard active else {
            watch?.cancel()
            if watch != nil { clearFiles() }
            watch = nil
            self.chats = nil
            return
        }
        guard watch == nil else { return }
        self.chats = chats
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let fd = open(folder.path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW)
            guard fd >= 0 else { throw NoikosError("Папка синхронизации недоступна.") }
            clearFiles()
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                eventMask: [.write, .rename, .delete], queue: .main)
            source.setEventHandler { [weak self, weak source] in
                guard let self, let source, !source.isCancelled, let chats = self.chats else { return }
                if !source.data.isDisjoint(with: [.rename, .delete]) {
                    source.cancel()
                    self.watch = nil
                    self.setActive(true, chats: chats)
                } else {
                    self.processCommands()
                }
            }
            source.setCancelHandler { close(fd) }
            watch = source
            source.resume()
            processCommands()
        } catch { problem = "Не удалось подготовить обмен по USB. Перезапустите Noikos." }
    }

    private func file(_ id: UUID, _ suffix: String) -> URL {
        folder.appendingPathComponent(id.uuidString + "." + suffix)
    }

    private func clearFiles(_ id: UUID? = nil) {
        if id == nil { received.removeAll() }
        if id == nil || pending?.id == id {
            pending = nil
            expiry?.cancel()
            expiry = nil
            progress = nil
        }
        let fm = FileManager.default
        for url in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            guard let owner = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
                  (id == nil || id == owner), !received.contains(url) else { continue }
            try? fm.removeItem(at: url)
        }
    }

    private func scheduleCleanup(_ id: UUID) {
        expiry?.cancel()
        expiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(90)) } catch { return }
            self?.clearFiles(id)
        }
    }

    private func snapshot(_ section: ProfileSection) throws -> USBProfile {
        guard let chats, !chats.changing else { throw NoikosError("Дождитесь открытия чата на iPhone.") }
        let chat = chats.chat
        switch section {
        case .roles:
            try chat.roles.validateStoredCatalog(in: chat.defaults)
            return .roles(chat.roles.syncEntries, defaultID: chat.roles.defaultID, stock: chat.roles.unmodifiedIDs)
        case .memory:
            return .memory(try chat.hub.synchronizedFacts())
        case .reminders:
            return .reminders(try chat.hub.reminders.synchronizedRecords())
        }
    }

    private func apply(_ value: USBProfile, expected: USBProfile) throws {
        guard let chat = chats?.chat, value.section == expected.section,
              try snapshot(expected.section) == expected else {
            throw NoikosError("Данные на iPhone изменились. Повторите синхронизацию.")
        }
        if !expected.matches(value) {
            switch value {
            case let .roles(entries, defaultID, _):
                var updated = chat.roles
                try updated.mergeSynced(entries, defaultID: defaultID)
                try chat.applyRoles(updated)
            case let .memory(facts):
                try chat.hub.applySynchronizedFacts(facts)
            case let .reminders(records):
                try chat.hub.reminders.applySynchronized(records)
            }
        }
        guard try snapshot(value.section).matches(value) else {
            throw NoikosError("Не удалось сверить результат на iPhone.")
        }
        chat.defaults.set(Date().timeIntervalSince1970, forKey: "profileSync.last." + value.section.rawValue)
    }

    private func reply(_ value: USBProfile.Reply, file url: URL) throws {
        try JSONEncoder().encode(value).write(to: url, options: [.atomic, .completeFileProtection])
    }

    // devicectl checks the destination again after copying it. Keep the one-byte
    // signal briefly, but remove the payload and reply as soon as the peer is done.
    private func acceptSignal(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path), received.insert(url).inserted else { return false }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard self?.received.remove(url) != nil else { return }
            try? FileManager.default.removeItem(at: url)
        }
        return true
    }

    private func processCommands() {
        let fm = FileManager.default
        for url in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { continue }
            let command = url.pathExtension
            let section = ProfileSection(rawValue: command)
            guard section != nil || command == "apply" || command == "finish", acceptSignal(url) else { continue }
            if command == "finish" { clearFiles(id); continue }
            let target = file(id, section == nil ? "ack" : "reply")
            do {
                problem = nil
                if let section {
                    guard pending == nil else { throw NoikosError("На iPhone уже идёт обмен.") }
                    let data = try snapshot(section)
                    pending = (id, data)
                    scheduleCleanup(id)
                    progress = switch section {
                    case .roles: "Сверяю роли…"
                    case .memory: "Сверяю память…"
                    case .reminders: "Сверяю напоминания…"
                    }
                    try reply(.snapshot(data), file: target)
                } else {
                    guard let current = pending, current.id == id else {
                        throw NoikosError("Сеанс на iPhone завершён. Повторите обмен.")
                    }
                    let input = try USBProfile.read(USBProfile.self, at: file(id, "input"))
                    try apply(input, expected: current.initial)
                    clearFiles(id)
                    try reply(.saved, file: target)
                    scheduleCleanup(id)
                }
            } catch {
                clearFiles(id)
                let message = (error as? NoikosError)?.localizedDescription ?? "Не удалось завершить обмен на iPhone."
                problem = message
                try? reply(.failed(message), file: target)
                if pending == nil { scheduleCleanup(id) }
            }
        }
    }
}
