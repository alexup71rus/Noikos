import Foundation
import Combine
import CryptoKit
import Darwin

struct ModelStudioAdapter: Identifiable, Equatable, Sendable {
    let url: URL
    let title: String
    let checksum: String?
    fileprivate let stamp: StudioAdapterFileStamp
    var id: String { url.lastPathComponent }

    static var directory: URL {
        URL.applicationSupportDirectory.appendingPathComponent("StudioAdapters", isDirectory: true)
    }
}

private struct LegacyStudioAdapter: Decodable {
    let id: UUID
    let title: String
    let enabled: Bool
    let strength: Float

    var filename: String { id.uuidString + ".gguf" }
}

private struct StudioAdapterPreferences: Codable {
    var selection: String?
    var strengths: [String: Float] = [:]
}

fileprivate struct StudioAdapterFileStamp: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modified: timespec
    let changed: timespec

    init?(_ url: URL) {
        var info = stat()
        guard url.withUnsafeFileSystemRepresentation({ lstat($0, &info) }) == 0,
              info.st_mode & S_IFMT == S_IFREG else { return nil }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modified = info.st_mtimespec
        changed = info.st_ctimespec
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.device == rhs.device && lhs.inode == rhs.inode && lhs.size == rhs.size
            && lhs.modified.tv_sec == rhs.modified.tv_sec && lhs.modified.tv_nsec == rhs.modified.tv_nsec
            && lhs.changed.tv_sec == rhs.changed.tv_sec && lhs.changed.tv_nsec == rhs.changed.tv_nsec
    }
}

private final class StudioAdapterMonitor {
    private let source: DispatchSourceFileSystemObject

    init?(url: URL, onChange: @escaping @MainActor () -> Void) {
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_EVTONLY | O_NOFOLLOW)
        }
        guard fd >= 0 else { return nil }
        source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .attrib, .delete, .rename, .revoke], queue: .main
        )
        source.setEventHandler { MainActor.assumeIsolated { onChange() } }
        source.setCancelHandler { close(fd) }
        source.activate()
    }

    deinit { source.cancel() }
}

private actor StudioAdapterIndex {
    struct Candidate: Sendable {
        let url: URL
        let checksum: String?
        var legacyTitle: String? = nil
    }

    #if canImport(llama)
    private struct Check {
        let stamp: StudioAdapterFileStamp
        let title: String?
    }

    private var baseURL: URL?
    private var baseStamp: StudioAdapterFileStamp?
    private var base: StudioAdapter.Base?
    private var checks: [URL: Check] = [:]
    #endif

    func scan(_ candidates: [Candidate], baseURL url: URL, checksum: String) -> [ModelStudioAdapter] {
        #if canImport(llama)
        // Inspect only the active base, and only if a candidate exists.
        guard !candidates.isEmpty, let stamp = StudioAdapterFileStamp(url) else {
            checks.removeAll()
            return []
        }
        if url != baseURL || stamp != baseStamp {
            baseURL = url
            baseStamp = stamp
            base = try? StudioAdapter.inspectBase(at: url, checksum: checksum)
            checks.removeAll()
        }
        guard let base, StudioAdapterFileStamp(url) == stamp else { return [] }
        var current: [URL: Check] = [:]
        var adapters: [ModelStudioAdapter] = []
        for candidate in candidates {
            guard !Task.isCancelled, let stamp = StudioAdapterFileStamp(candidate.url) else { continue }
            let check: Check
            if let cached = checks[candidate.url], cached.stamp == stamp {
                check = cached
            } else {
                let title = validatedTitle(of: candidate, against: base)
                guard StudioAdapterFileStamp(candidate.url) == stamp else { continue }
                check = Check(stamp: stamp, title: title)
            }
            current[candidate.url] = check
            if let title = check.title {
                adapters.append(ModelStudioAdapter(url: candidate.url, title: candidate.legacyTitle ?? title,
                                                   checksum: candidate.checksum, stamp: stamp))
            }
        }
        checks = current
        return adapters.sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
        #else
        []
        #endif
    }

    #if canImport(llama)
    private func validatedTitle(of candidate: Candidate, against base: StudioAdapter.Base) -> String? {
        guard let data = try? StudioAdapter.read(from: candidate.url) else { return nil }
        if let checksum = candidate.checksum {
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard actual == checksum else { return nil }
        }
        return try? StudioAdapter.validate(data, against: base)
    }
    #endif
}

@MainActor
final class ChatStudioAdapters: ObservableObject {
    @Published private var snapshot: (modelID: String, adapters: [ModelStudioAdapter])?

    // Keep the index stable while a chat turn or skill draft is using it.
    var paused = false {
        didSet {
            if needsRefresh { startRefresh() }
        }
    }

    private let catalog: ModelCatalog
    private let defaults: UserDefaults
    private let directory: URL
    private let index = StudioAdapterIndex()
    private var catalogObserver: AnyCancellable?
    private var directoryMonitor: StudioAdapterMonitor?
    private var fileMonitors: [StudioAdapterMonitor] = []
    private var refreshTask: Task<Void, Never>?
    private var needsRefresh = false

    init(catalog: ModelCatalog, defaults: UserDefaults, directory: URL) {
        self.catalog = catalog
        self.defaults = defaults
        self.directory = directory
        catalogObserver = catalog.$selection.combineLatest(catalog.$installed.map { $0.map(\.id) })
            .removeDuplicates { $0 == $1 }
            .sink { [weak self] _ in self?.refresh() }
        monitorDirectory()
    }

    private var currentModel: ModelFile? {
        #if canImport(llama)
        guard let model = catalog.current, !model.isLiteRT, model.family != .joycaption,
              model.weight.hasValidSHA256 else { return nil }
        return model
        #else
        return nil
        #endif
    }

    var adapters: [ModelStudioAdapter] {
        guard let snapshot, snapshot.modelID == currentModel?.id else { return [] }
        return snapshot.adapters
    }

    var selected: ModelStudioAdapter? {
        guard let model = currentModel else { return nil }
        let selection = adapterPreferences(for: model).selection
        return adapters.first { $0.id == selection }
    }

    private func legacyAdapter(for model: ModelFile) -> LegacyStudioAdapter? {
        guard let data = defaults.data(forKey: "studio.adapter." + model.sha256) else { return nil }
        return try? JSONDecoder().decode(LegacyStudioAdapter.self, from: data)
    }

    private func adapterPreferences(for model: ModelFile) -> StudioAdapterPreferences {
        if let data = defaults.data(forKey: "studio.adapters." + model.sha256),
           let preferences = try? JSONDecoder().decode(StudioAdapterPreferences.self, from: data) {
            return preferences
        }
        guard let legacy = legacyAdapter(for: model), (0...2).contains(legacy.strength) else { return .init() }
        return .init(selection: legacy.enabled ? legacy.filename : nil, strengths: [legacy.filename: legacy.strength])
    }

    private func saveAdapterPreferences(_ preferences: StudioAdapterPreferences, for model: ModelFile) {
        guard let data = try? JSONEncoder().encode(preferences) else { return }
        objectWillChange.send()
        defaults.set(data, forKey: "studio.adapters." + model.sha256)
    }

    func select(_ id: String?) {
        guard !paused, let model = currentModel,
              id == nil || adapters.contains(where: { $0.id == id }) else { return }
        var preferences = adapterPreferences(for: model)
        preferences.selection = id
        saveAdapterPreferences(preferences, for: model)
    }

    func strength(_ id: String) -> Float {
        guard let model = currentModel, let strength = adapterPreferences(for: model).strengths[id],
              (0...2).contains(strength) else { return 1 }
        return strength
    }

    func updateStrength(_ id: String, strength: Float) {
        guard !paused, let model = currentModel, (0...2).contains(strength),
              adapters.contains(where: { $0.id == id }) else { return }
        var preferences = adapterPreferences(for: model)
        preferences.strengths[id] = strength
        saveAdapterPreferences(preferences, for: model)
    }

    func remove(_ adapter: ModelStudioAdapter) throws {
        guard !paused else {
            throw NoikosError("Дождитесь окончания генерации и повторите удаление.")
        }
        let id = adapter.id
        guard let model = currentModel, adapters.contains(adapter),
              StudioAdapterFileStamp(adapter.url) == adapter.stamp else {
            refresh()
            throw NoikosError("Список LoRA изменился. Выберите адаптер заново.")
        }
        do {
            try FileManager.default.removeItem(at: adapter.url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile { }
        var preferences = adapterPreferences(for: model)
        if preferences.selection == id { preferences.selection = nil }
        preferences.strengths.removeValue(forKey: id)
        saveAdapterPreferences(preferences, for: model)
        if legacyAdapter(for: model)?.filename == id {
            defaults.removeObject(forKey: "studio.adapter." + model.sha256)
        }
        snapshot = (model.id, adapters.filter { $0.id != id })
        refresh()
    }

    func activeAdapter(for model: ModelFile?) throws -> LocalAdapter? {
        guard let model, model.id == currentModel?.id,
              adapterPreferences(for: model).selection != nil else { return nil }
        guard snapshot?.modelID == model.id else {
            throw NoikosError("Проверяю LoRA выбранной модели. Повторите отправку через несколько секунд.")
        }
        guard let adapter = selected else { return nil }
        guard StudioAdapterFileStamp(adapter.url) == adapter.stamp else {
            refresh()
            throw NoikosError("Файл LoRA изменился. Дождитесь окончания проверки и повторите отправку.")
        }
        return LocalAdapter(url: adapter.url, scale: strength(adapter.id), expectedSHA256: adapter.checksum)
    }

    func resolve(_ adapter: ChatConfiguration.Adapter) throws -> LocalAdapter {
        let url = directory.appendingPathComponent(adapter.id)
        guard url.lastPathComponent == adapter.id, StudioAdapterFileStamp(url) != nil else {
            throw NoikosError("LoRA этого чата недоступна. Верните её на iPhone или начните новый чат.")
        }
        return LocalAdapter(url: url, scale: adapter.strength, expectedSHA256: adapter.checksum)
    }

    private func monitorDirectory() {
        guard directoryMonitor == nil else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directoryMonitor = StudioAdapterMonitor(url: directory) { [weak self] in
            self?.refresh()
        }
    }

    func refresh() {
        needsRefresh = true
        startRefresh()
    }

    func importAdapter(_ urls: [URL]) async throws -> String {
        #if canImport(llama)
        guard let model = currentModel else {
            if !catalog.isRemote && catalog.current?.family == .joycaption {
                throw NoikosError("Для импорта LoRA выберите совместимую базовую модель GGUF.")
            }
            if catalog.current?.isLiteRT == true {
                throw NoikosError("Для этой LoRA выберите Gemma в формате GGUF. Версия LiteRT-LM использует другой движок.")
            }
            throw NoikosError("Сначала выберите скачанную модель GGUF, для которой создана LoRA.")
        }
        let url = catalog.installedWeightURL(model)
        let folder = directory
        let title = try await Task.detached(priority: .userInitiated) {
            try AdapterImport.install(urls, baseURL: url, checksum: model.sha256, directory: folder)
        }.value
        refresh()
        return "«\(title)» доступна для \(model.displayName). Выберите её в меню LoRA вверху чата."
        #else
        throw NoikosError("В этой сборке нет движка GGUF.")
        #endif
    }

    private func startRefresh() {
        guard !paused, refreshTask == nil else { return }
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self else { return }
            defer {
                refreshTask = nil
                if needsRefresh { startRefresh() }
            }
            guard !paused else { return }
            needsRefresh = false
            monitorDirectory()
            guard let model = currentModel else {
                fileMonitors = []
                snapshot = nil
                return
            }
            guard let candidates = adapterCandidates(for: model) else { return }
            // A direct USB copy may keep writing after the directory entry first appears.
            fileMonitors = candidates.compactMap { candidate in
                StudioAdapterMonitor(url: candidate.url) { [weak self] in self?.refresh() }
            }
            let adapters = await index.scan(candidates, baseURL: catalog.installedWeightURL(model), checksum: model.sha256)
            guard !paused, currentModel?.id == model.id, !needsRefresh else {
                needsRefresh = true
                return
            }
            // A USB transfer can remove an adapter or leave a partial file during a copy.
            // Only confirmed absence should forget the selection and strength.
            let files = Set(candidates.map { $0.url.lastPathComponent })
            var preferences = adapterPreferences(for: model)
            let missing = preferences.selection.map { !files.contains($0) } ?? false
            if missing || !files.isSuperset(of: preferences.strengths.keys) {
                if missing { preferences.selection = nil }
                preferences.strengths = preferences.strengths.filter { files.contains($0.key) }
                saveAdapterPreferences(preferences, for: model)
            }
            if let legacy = legacyAdapter(for: model), !files.contains(legacy.filename) {
                defaults.removeObject(forKey: "studio.adapter." + model.sha256)
            }
            if snapshot?.modelID != model.id || snapshot?.adapters != adapters {
                snapshot = (model.id, adapters)
            }
        }
    }

    private func adapterCandidates(for model: ModelFile) -> [StudioAdapterIndex.Candidate]? {
        let legacy = legacyAdapter(for: model)
        let prefix = model.sha256 + "."
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return nil }
        return files.compactMap { url in
            let filename = url.lastPathComponent
            if let legacy, filename == legacy.filename {
                return .init(url: url, checksum: nil, legacyTitle: legacy.title)
            }
            guard filename.hasPrefix(prefix), filename.hasSuffix(".gguf") else { return nil }
            let checksum = String(filename.dropFirst(prefix.count).dropLast(".gguf".count))
            guard ModelAsset.validSHA256(checksum) else { return nil }
            return .init(url: url, checksum: checksum)
        }
    }
}
