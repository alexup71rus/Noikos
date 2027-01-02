import Foundation
#if !NOIKOS_STUDIO
import Combine
import CoreFoundation
import CryptoKit
#endif

extension ToolSpec {
    static func object(_ name: String, _ summary: String, _ required: [String] = [],
                       optional: [String] = [], typed: [String: String] = [:],
                       needsMessageTimes: Bool = false) -> ToolSpec {
        let properties = Dictionary(uniqueKeysWithValues: (required + optional).map { ($0, ["type": typed[$0] ?? "string"]) })
        return ToolSpec(name: name, summary: summary, schema: [
            "type": "object", "properties": properties, "required": required, "additionalProperties": false
        ], needsMessageTimes: needsMessageTimes)
    }
}

enum SkillCatalogSpecs {
    static let listingName = "list_skills"

    static func activation(names: [String]) -> ToolSpec {
        // Keep descriptions and arbitrary user collections out of this short index.
        var index = ""
        for name in names {
            guard index.count + name.count + 2 <= 156 else { continue }
            index += (index.isEmpty ? "" : ", ") + name
        }
        let hint = index.isEmpty ? "" : " " + index + "."
        return .object(ToolSpec.activationName,
            "Подключить навык или карточку по имени.\(hint) Все навыки через list_skills.", ["name"])
    }

    static let listing = ToolSpec(
        name: listingName,
        summary: "Список навыков с описаниями. Без query — весь каталог по страницам. Для запуска используй activate_skill.",
        schema: ["type": "object", "additionalProperties": false, "properties": [
            "query": ["type": "string", "maxLength": 120] as [String: Any],
            "page": ["type": "integer", "minimum": 1, "maximum": 100000] as [String: Any]
        ]]
    )

    static let creation = ToolSpec.object("create_skill",
        "Создать черновик нового многоразового навыка только по прямой просьбе создать навык.",
        ["title", "instructions"])

    static func card(name: String, description: String, schema: [String: Any], instant: Bool) -> ToolSpec {
        let acceptsEmpty = !instant && (try? SkillSchema.validate([String: Any](), against: schema)) != nil
        let suffix = acceptsEmpty ? ". Можно открыть без аргументов." : ""
        return ToolSpec(name: name, summary: description + suffix, schema: schema)
    }
}

#if !NOIKOS_STUDIO
struct Artifact: Identifiable, Codable {
    private(set) var id = UUID()
    let title: String
    let height: Double
    let html: String
    var qr: QRSeed?
    var initialResult: String?

    // The transcript keeps its original HTML. When displaying a known built-in
    // diagram, reuse the original data and swap only the canvas implementation.
    var presentationHTML: String {
        guard html.contains("id=\"diagram\""), !html.contains("name=\"noikos-diagram\""),
              let start = html.range(of: "</script>\n<style>")?.lowerBound,
              let end = html.range(of: "\n</body></html>", options: .backwards)?.lowerBound else { return html }
        let begin = html.index(start, offsetBy: "</script>\n".count)
        guard begin < end else { return html }
        let hash = SHA256.hash(data: Data(html[begin..<end].utf8)).map { String(format: "%02x", $0) }.joined()
        guard ["a98b0ff257752a82d3ef0715961c436dec3542cfa9a85140470676756542512c",
               "bcdc40bff00b6d1395d40a23ab03844a4cf9fb7f46ed6ce87b2a9bea1f998f1b"].contains(hash),
              let url = Bundle.main.url(forResource: "card", withExtension: "html", subdirectory: "Bundled/diagram"),
              let current = try? String(contentsOf: url, encoding: .utf8) else { return html }
        return String(html[..<begin]) + current + String(html[end...])
    }
}

struct QRSeed: Codable {
    enum Kind: String, Codable, CaseIterable { case url, text, wifi, contact, scan }
    let kind: Kind
    let value: String
}

struct SkillInfo: Identifiable {
    let id: String
    let title: String
    let summary: String
    let servers: [SkillServer]
    let artifactTool: String?
    let instant: Bool
    let isAuthored: Bool
    let cardSkillID: String?
    var tools: [SkillTool] = []
    var uses: [String] = []
    var example: SkillExample? = nil
}

struct ActiveSkill {
    let id: String
    let instructions: String
    let isAuthored: Bool
    let source: ToolGroup?
    let servers: [SkillServer]
    let tool: ToolSpec?
    let instant: Bool
    let cardSkillID: String?
    var tools: [SkillTool] = []
    var uses: [String] = []
    fileprivate let activation: SkillActivation
    fileprivate let checkRenderAvailability: @MainActor () throws -> Void
    fileprivate let title: String
    fileprivate let cardTitle: String?
    fileprivate let template: String?
    fileprivate let height: Double

    var renderer: ToolSpec? {
        tools.contains(where: { $0.render == "self" }) ? nil : tool
    }

    // Keep multi-tool procedures and authored workflows in the system turn.
    // For a standalone card the instructions describe just one function.
    var scopesInstructionsToRenderer: Bool {
        !isAuthored && !instant && servers.isEmpty && tools.isEmpty && uses.isEmpty && renderer != nil &&
            instructions.utf8.count <= 2048
    }

    @MainActor
    func render(_ arguments: [String: Any]) throws -> Artifact {
        guard activation.valid else { throw NoikosError("Навык изменился или отключён.") }
        try checkRenderAvailability()
        guard let tool else {
            throw NoikosError("У навыка «\(title)» нет карточки.")
        }
        try SkillSchema.validate(arguments, against: tool.schema)
        let rendererID = cardSkillID ?? id
        if rendererID == "qr", tool.name == "render_qr", template == nil {
            let seed = QRSeed(kind: QRSeed.Kind(rawValue: arguments["kind"] as? String ?? "") ?? .url,
                              value: arguments["value"] as? String ?? "")
            return Artifact(title: title, height: height, html: "", qr: seed)
        }
        guard let template else { throw NoikosError("Шаблон карточки недоступен.") }
        guard JSONSerialization.isValidJSONObject(arguments) else {
            throw NoikosError("Данные карточки должны быть в формате JSON.")
        }
        var payload = arguments
        var initialResult: String?
        if rendererID == "randomizer", tool.name == "render_randomizer" {
            initialResult = try RandomSelection.prepare(&payload)
        }
        let data = try JSONSerialization.data(withJSONObject: payload)
        guard data.count <= 256 * 1024 else {
            throw NoikosError("Слишком много данных для карточки.")
        }

        // Base64 keeps untrusted JSON out of HTML parsing and JavaScript syntax.
        let html = """
        <!doctype html>
        <html lang="ru"><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data:; connect-src 'none'; form-action 'none'; base-uri 'none'; frame-src 'none'; object-src 'none'">
        <meta http-equiv="x-dns-prefetch-control" content="off">
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <meta name="color-scheme" content="light dark">
        </head><body>
        <script id="artifact-data" type="application/octet-stream">\(data.base64EncodedString())</script>
        <script>
        Object.defineProperty(window, 'artifactData', { value: JSON.parse(
          new TextDecoder().decode(Uint8Array.from(atob(document.getElementById('artifact-data').textContent), c => c.charCodeAt(0)))
        ) });
        </script>
        \(template)
        </body></html>
        """
        return Artifact(title: cardTitle ?? title, height: height, html: html, initialResult: initialResult)
    }
}

fileprivate struct SkillRevision: Equatable {
    let settings: SHA256.Digest
    var instructions: SHA256.Digest? = nil
    var template: SHA256.Digest? = nil
    var instant = false
}

@MainActor
fileprivate final class SkillActivation {
    let revisions: [String: SkillRevision]
    var valid = true

    init(_ revisions: [String: SkillRevision]) { self.revisions = revisions }
}

@MainActor
final class SkillLibrary: ObservableObject {
    nonisolated static let activationName = ToolSpec.activationName
    nonisolated static let listingName = SkillCatalogSpecs.listingName
    private static let hiddenCardsKey = "noikos.cards.hidden"
    private(set) lazy var savedCards: ChatCreationLibrary = {
        let inApp = directory.standardizedFileURL == URL.documentsDirectory.appending(path: "Skills", directoryHint: .isDirectory).standardizedFileURL
        let root = inApp ? URL.applicationSupportDirectory : directory
        return ChatCreationLibrary(root: root.appending(path: inApp ? "SavedCards" : ".SavedCards", directoryHint: .isDirectory))
    }()
    private static let disabledKey = "noikos.skills.disabled"
    private static let migratedTogglesKey = "noikos.skills.migratedToolToggles"
    private static let reservedToolNames = Set(
        [activationName, listingName, SkillDraft.creationTool.name, ToolSpec.loaderName] + ToolGroup.allCases.flatMap(\.toolNames)
    ).union(ToolSpec.workspaceActions)
    private static let authoredPrefix = "custom_"
    private static let authoredFileLimit = 1024 * 1024

    @Published private(set) var hiddenCardIDs: Set<String>
    @Published private(set) var disabledSkillIDs: Set<String>
    @Published private(set) var skills: [SkillInfo] = []
    @Published private(set) var errors: [String] = []
    let directory: URL

    private let bundledDirectory: URL?
    private let defaults: UserDefaults
    private var entries: [String: Entry] = [:]
    private var nativeOwners: [String: Set<String>] = [:]
    private(set) var hasBundledReminders = false
    private var titleIDs: [String: String] = [:]
    private let files = FileManager.default

    init(
        directory: URL = URL.documentsDirectory.appending(path: "Skills", directoryHint: .isDirectory),
        bundledDirectory: URL? = Bundle.main.url(forResource: "Bundled", withExtension: nil),
        defaults: UserDefaults = .standard
    ) {
        self.directory = directory
        self.bundledDirectory = bundledDirectory
        self.defaults = defaults
        let disabled = Self.loadDisabledIDs(from: defaults)
        self.disabledSkillIDs = disabled
        // Preserve the old list on upgrade. Future chat toggles only affect the model.
        if let hidden = defaults.stringArray(forKey: Self.hiddenCardsKey) {
            hiddenCardIDs = Set(hidden)
        } else {
            hiddenCardIDs = disabled
            defaults.set(disabled.sorted(), forKey: Self.hiddenCardsKey)
        }
        reload()
    }

    var enabledSkills: [SkillInfo] { skills.filter { !disabledSkillIDs.contains($0.id) } }

    var reusableCards: [SkillInfo] {
        skills.compactMap { reusableCard($0.id)?.info }
    }

    private func reusableCard(_ id: String) -> Entry? {
        guard let entry = entries[id], case .folder = entry.source,
              entry.tool != nil, entry.templateFile != nil, !entry.info.instant,
              entry.info.servers.isEmpty, entry.info.tools.isEmpty, entry.info.uses.isEmpty else { return nil }
        return entry
    }

    func isEnabled(_ id: String) -> Bool {
        entries[id] != nil && !disabledSkillIDs.contains(id)
    }

    func setEnabled(_ enabled: Bool, for id: String) {
        guard entries[id] != nil, isEnabled(id) != enabled else { return }
        var updated = disabledSkillIDs
        if enabled {
            updated.remove(id)
        } else {
            updated.insert(id)
        }
        storeDisabledIDs(updated)
    }

    private func storeDisabledIDs(_ ids: Set<String>) {
        defaults.set(ids.sorted(), forKey: Self.disabledKey)
        disabledSkillIDs = ids
    }

    private static func loadDisabledIDs(from defaults: UserDefaults) -> Set<String> {
        for (old, key) in [("supergem.skills.disabled", disabledKey),
                           ("supergem.skills.migratedToolToggles", migratedTogglesKey)] {
            if defaults.object(forKey: key) == nil, let value = defaults.object(forKey: old) {
                defaults.set(value, forKey: key)
            }
        }
        var ids = Set(defaults.stringArray(forKey: disabledKey) ?? [])
        guard !defaults.bool(forKey: migratedTogglesKey) else { return ids }
        for (key, id) in [("tools.weather", "weather"), ("tools.currency", "currency"),
                          ("tools.reminders.enabled", "reminders")] {
            if defaults.object(forKey: key) as? Bool == false { ids.insert(id) }
        }
        defaults.set(ids.sorted(), forKey: disabledKey)
        defaults.set(true, forKey: migratedTogglesKey)
        return ids
    }

    func draft(for id: String) throws -> SkillDraft {
        let file = try authoredFile(for: id)
        let record = try readAuthoredSkill(at: file)
        return record.draft(id: id)
    }

    @discardableResult
    func save(_ draft: SkillDraft) throws -> String {
        if let message = draft.validationMessage { throw NoikosError(message) }
        _ = try SkillTool.parseUses(draft.uses)
        let id: String
        let file: URL
        if let existingID = draft.skillID {
            id = existingID
            file = try authoredFile(for: id)
            let existing = try readAuthoredSkill(at: file)
            guard existing.revision == draft.revision else { throw Self.staleDraft }
        } else {
            let folder = try authoredDirectory(create: true)
            var candidate: String
            repeat {
                candidate = Self.authoredPrefix + UUID().uuidString.lowercased()
            } while entries[candidate] != nil
            id = candidate
            file = folder.appending(path: id + ".json", directoryHint: .notDirectory)
        }

        let data = try JSONEncoder().encode(AuthoredSkill(
            revision: UUID(),
            title: SkillDraft.clean(draft.title), summary: SkillDraft.clean(draft.summary),
            instructions: SkillDraft.clean(draft.instructions), cardSkillID: draft.cardSkillID,
            source: draft.source?.rawValue, uses: draft.uses.isEmpty ? nil : draft.uses
        ))
        guard data.count <= Self.authoredFileLimit else { throw NoikosError("Черновик слишком большой.") }
        if draft.skillID == nil {
            let staging = file.deletingLastPathComponent().appending(path: "." + UUID().uuidString)
            defer { try? files.removeItem(at: staging) }
            try data.write(to: staging, options: .withoutOverwriting)
            try files.moveItem(at: staging, to: file)
        } else {
            try data.write(to: file, options: .atomic)
        }
        reload()
        return id
    }

    func delete(_ draft: SkillDraft) throws {
        guard let id = draft.skillID else { throw NoikosError("Навык ещё не сохранён.") }
        let file = try authoredFile(for: id)
        let existing = try readAuthoredSkill(at: file)
        guard existing.revision == draft.revision else { throw Self.staleDraft }
        try files.removeItem(at: file)
        reload()
        if disabledSkillIDs.contains(id) { storeDisabledIDs(disabledSkillIDs.subtracting([id])) }
    }

    func reload() {
        var next: [String: Entry] = [:]
        var problems: [String] = []
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            try seedBundledSkills(errors: &problems)
            let folders = try files.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
            ).sorted { $0.lastPathComponent < $1.lastPathComponent }
            var tools: Set<String> = []
            for folder in folders {
                do {
                    let attributes = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                    guard attributes.isDirectory == true || attributes.isSymbolicLink == true else { continue }
                    guard attributes.isDirectory == true, attributes.isSymbolicLink != true else {
                        throw NoikosError("Папка навыка должна находиться внутри Skills.")
                    }
                    let entry = try readEntry(folder)
                    // Registry ownership is checked at runtime. A folder that merely
                    // names a native tool cannot reserve it against other folders.
                    let names = entry.info.tools.filter { !$0.native }.map(\.name) + [entry.tool?.name].compactMap { $0 }
                    for name in names where tools.contains(name) {
                        throw NoikosError("Название инструмента «\(name)» уже занято.")
                    }
                    tools.formUnion(names)
                    next[entry.info.id] = entry
                } catch {
                    problems.append("\(folder.lastPathComponent) — \(error.localizedDescription)")
                }
            }
            loadAuthoredSkills(into: &next, errors: &problems)
        } catch {
            problems.append(error.localizedDescription)
        }
        entries = next
        hasBundledReminders = matchesBundledReminders()
        nativeOwners = [:]
        for info in next.values.map(\.info) {
            for tool in info.tools where tool.native {
                nativeOwners[tool.name, default: []].insert(info.id)
            }
        }
        let titles = Dictionary(grouping: next.values, by: { $0.info.title })
        titleIDs = titles.compactMapValues { $0.count == 1 ? $0.first?.info.id : nil }
        skills = next.values.map(\.info).sorted { $0.id < $1.id }
        errors = problems
    }

    private func isAvailable(_ id: String, in permitted: Set<String>?) -> Bool {
        entries[id] != nil && (permitted?.contains(id) ?? !disabledSkillIDs.contains(id))
    }

    private func exclusions(in permitted: Set<String>?) -> Set<String> {
        permitted.map { Set(entries.keys).subtracting($0) } ?? disabledSkillIDs
    }

    func revalidate(_ skill: ActiveSkill, disabled: Set<String>, permitted: Set<String>? = nil) -> Bool {
        guard skill.activation.valid else { return false }
        let unchanged = skill.activation.revisions == revisions(for: skill.id, disabled: permitted == nil ? disabled : exclusions(in: permitted))
        // A renderer can still be awaiting data after the session removes this skill.
        skill.activation.valid = unchanged
        return unchanged
    }

    // The files in Documents/Skills are editable. A folder with the same
    // name must not gain the built-in voice or migration privileges.
    private func matchesBundledReminders() -> Bool {
        guard let folder = bundledDirectory?.appending(path: "reminders"),
              let entry = entries["reminders"],
              let data = try? Data(contentsOf: folder.appending(path: "manifest.json")),
              let manifest = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let settings = try? Self.manifestDigest(manifest),
              let instructions = try? Data(contentsOf: folder.appending(path: "skill.md")) else { return false }
        return entry.revision == SkillRevision(settings: settings, instructions: SHA256.hash(data: instructions))
            && entry.info.tools.contains { $0.native && $0.direct && $0.name == "reminder_add" }
    }

    // Migrate only the two shipped Apple-only versions. Missing entries
    // represent a disabled skill, and unrelated chat revisions stay frozen.
    func upgradedReminderRevision(_ saved: String?) -> String? {
        guard hasBundledReminders, let saved,
              saved == "F63W5ystFF5oC2eQy4//TisoYxz3FeBXvrAIDGrMD4E=" ||
              saved == "uTRIxF+WioAlRmz3Q26kT1pt6ZlW5OnGnI7pMX6T/v8=" else { return nil }
        return chatRevisions(in: ["reminders"])["reminders"]
    }

    // A chat can resume an unchanged skill without storing its instructions,
    // template or server settings in the transcript.
    func chatRevisions(in permitted: Set<String>) -> [String: String] {
        let disabled = exclusions(in: permitted)
        var result: [String: String] = [:]
        for info in skills where permitted.contains(info.id) {
            let dependencies = revisions(for: info.id, disabled: disabled)
            var digest = SHA256()
            for id in dependencies.keys.sorted() {
                guard let revision = dependencies[id] else { continue }
                digest.update(data: Data(id.utf8))
                digest.update(data: Data([0, revision.instant ? 1 : 0]))
                digest.update(data: Data(revision.settings))
                digest.update(data: revision.instructions.map { Data($0) } ?? Data(repeating: 0, count: 32))
                digest.update(data: revision.template.map { Data($0) } ?? Data(repeating: 0, count: 32))
            }
            result[info.id] = Data(digest.finalize()).base64EncodedString()
        }
        return result
    }

    private func revisions(for id: String, disabled: Set<String>) -> [String: SkillRevision] {
        var result: [String: SkillRevision] = [:]
        var pending = [id]
        while let current = pending.popLast() {
            guard !disabled.contains(current), result[current] == nil, let entry = entries[current] else { continue }
            result[current] = entry.revision
            if let card = entry.info.cardSkillID { pending.append(card) }
            pending.append(contentsOf: entry.info.tools.compactMap(\.render).filter { $0 != "self" })
            for name in entry.info.uses { pending.append(contentsOf: nativeOwners[name] ?? []) }
        }
        return result
    }

    // Expose the same names that users see. Keep IDs for collisions so a
    // custom title cannot shadow another skill or be mistaken for its ID.
    private func invocationName(_ info: SkillInfo) -> String {
        if entries[info.title] != nil || titleIDs[info.title] != info.id || info.title.count > 72 {
            return info.id
        }
        return info.title
    }

    // Only IDs shipped in the app may be used to rebuild Studio's built-in catalog.
    // User-authored titles and instructions stay on the device.
    private lazy var bundledIDs: Set<String> = {
        guard let bundledDirectory else { return [] }
        return Set((try? files.contentsOfDirectory(atPath: bundledDirectory.path)) ?? [])
    }()

    func bundledIDs(in ids: [String]) -> [String] { ids.filter(bundledIDs.contains) }

    func specs(excluding ignored: Set<String> = [], permitted: Set<String>? = nil) -> [ToolSpec] {
        let skills = skills.filter { isAvailable($0.id, in: permitted) && !ignored.contains($0.id) }
        guard !skills.isEmpty else { return [] }
        return [SkillCatalogSpecs.activation(names: skills.map(invocationName)), SkillCatalogSpecs.listing]
    }

    func catalog(_ arguments: [String: Any], excluding ignored: Set<String> = [], permitted: Set<String>? = nil) -> String {
        let query = (arguments["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let page = max(1, min(100000, arguments["page"] as? Int ?? 1))
        let available = skills.filter { isAvailable($0.id, in: permitted) && !ignored.contains($0.id) }
        let words = query.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        var matches = available.filter { info in
            let text = info.title + " " + info.summary + " " + info.id
            return words.isEmpty || words.contains(where: text.localizedStandardContains)
        }
        // An inflected search word can miss a good skill. The model can still
        // select from the short page of available titles.
        if matches.isEmpty { matches = available }
        let pageSize = 16
        let entries = matches.dropFirst((page - 1) * pageSize).prefix(pageSize)
        guard !entries.isEmpty else { return "На этой странице нет навыков." }
        var lines = entries.map { info -> String in
            let name = invocationName(info)
            let label = name == info.title ? name : name + " («" + String(info.title.prefix(72)) + "»)"
            return label + " — " + String(info.summary.prefix(72))
        }
        if page * pageSize < matches.count {
            lines.append("Показана только часть каталога. Далее list_skills, page=\(page + 1).")
        }
        lines.append("Подключи нужный навык через activate_skill с его точным именем.")
        return lines.joined(separator: "\n")
    }

    var standaloneCards: [SkillInfo] { skills.filter { supportsStandaloneCard($0.id) } }

    func setCardVisible(_ visible: Bool, for id: String) {
        guard supportsStandaloneCard(id) else { return }
        if visible { hiddenCardIDs.remove(id) } else { hiddenCardIDs.insert(id) }
        defaults.set(hiddenCardIDs.sorted(), forKey: Self.hiddenCardsKey)
    }

    func canOpenCard(_ id: String) -> Bool {
        !hiddenCardIDs.contains(id) && supportsStandaloneCard(id)
    }

    private func supportsStandaloneCard(_ id: String) -> Bool {
        guard let entry = entries[id], !entry.info.isAuthored,
              entry.info.servers.isEmpty, !entry.info.tools.contains(where: { $0.render == "self" }),
              let tool = entry.tool else { return false }
        return (try? SkillSchema.validate([String: Any](), against: tool.schema)) != nil
    }

    private static let changedChatSkill = NoikosError("Навык изменился после начала чата. Откройте новый чат, чтобы использовать обновлённый навык.")

    private func checkChatManifest(_ entry: Entry) throws {
        guard case .folder(let folder) = entry.source else { return }
        guard let current = try? Self.manifestDigest(readManifest(in: folder)),
              current == entry.revision.settings else { throw Self.changedChatSkill }
    }

    func activate(_ call: ToolCall, permitted: Set<String>? = nil) throws -> ActiveSkill {
        guard call.name == Self.activationName, let name = call.arguments["name"] as? String,
              let entry = entries[name] ?? titleIDs[name].flatMap({ entries[$0] }) else {
            throw NoikosError("Неизвестный навык. Уточни имя через list_skills.")
        }
        let id = entry.info.id
        guard isAvailable(id, in: permitted) else { throw NoikosError("Навык «\(entry.info.title)» выключен.") }
        if permitted != nil { try checkChatManifest(entry) }
        switch entry.source {
        case .folder(let folder):
            // Files can change before the library receives its next reload.
            let file = folder.appending(path: "skill.md")
            var instructions: String?
            if files.fileExists(atPath: file.path) {
                let text = try readText(file, limit: 128 * 1024)
                guard !SkillDraft.clean(text).isEmpty else { throw NoikosError("Инструкции навыка пусты.") }
                instructions = text
            } else if entry.info.servers.isEmpty, entry.info.tools.isEmpty, entry.info.uses.isEmpty, entry.tool == nil {
                throw NoikosError("Инструкции навыка недоступны.")
            }
            let template = try entry.templateFile.map { try readText($0, limit: 512 * 1024) }
            var snapshot = revisions(for: id, disabled: exclusions(in: permitted))
            snapshot[id]?.instructions = instructions.map(Self.digest)
            snapshot[id]?.template = template.map(Self.digest)
            guard permitted == nil || snapshot[id] == entry.revision else { throw Self.changedChatSkill }
            return ActiveSkill(
                id: id, instructions: instructions ?? "", isAuthored: false, source: nil, servers: entry.info.servers, tool: entry.tool,
                instant: entry.info.instant, cardSkillID: nil, tools: entry.info.tools, uses: entry.info.uses,
                activation: SkillActivation(snapshot),
                checkRenderAvailability: renderAvailability(for: entry.info, permitted: permitted),
                title: entry.info.title, cardTitle: nil, template: template, height: entry.height
            )
        case .authored:
            return try activateAuthored(entry.info, permitted: permitted)
        }
    }

    func activateTextOnly(_ id: String, permitted: Set<String>? = nil) throws -> ActiveSkill {
        guard isAvailable(id, in: permitted), let info = entries[id]?.info, info.isAuthored else {
            throw NoikosError("Навык недоступен.")
        }
        return try activateAuthored(info, cards: false, permitted: permitted)
    }

    private func activateAuthored(_ info: SkillInfo, cards: Bool = true, permitted: Set<String>?) throws -> ActiveSkill {
        let record = try readAuthoredSkill(at: authoredFile(for: info.id))
        let draft = record.draft(id: info.id)
        var snapshot = revisions(for: info.id, disabled: exclusions(in: permitted))
        let revision = try authoredRevision(record)
        guard permitted == nil || snapshot[info.id] == revision else { throw Self.changedChatSkill }
        snapshot[info.id] = revision
        var card: Entry?
        var template: String?
        var instructions = draft.instructions
        if let cardID = draft.cardSkillID {
            if cards, isAvailable(cardID, in: permitted), let entry = reusableCard(cardID),
               let file = entry.templateFile {
                if permitted != nil { try checkChatManifest(entry) }
                let html = try? readText(file, limit: 512 * 1024)
                let digest = html.map(Self.digest)
                guard permitted == nil || snapshot[cardID]?.template == digest else { throw Self.changedChatSkill }
                snapshot[cardID]?.template = digest
                if let html {
                    card = entry
                    template = html
                }
            }
            if let card, let tool = card.tool {
                instructions += """


                Карточка «\(card.info.title)» доступна через \(tool.name). Если она нужна для выполнения инструкций, вызови инструмент и передай только известные значения. После вызова дай запрошенный текстовый результат.
                """
            } else {
                let title = entries[cardID]?.info.title ?? cardID
                instructions += "\n\nКарточка «\(title)» сейчас недоступна. Покажи результат текстом, числовые данные можно оформить таблицей."
            }
        }
        return ActiveSkill(
            id: info.id, instructions: instructions, isAuthored: true, source: draft.source, servers: [], tool: card?.tool,
            instant: false, cardSkillID: card?.info.id, uses: cards ? draft.uses : [],
            activation: SkillActivation(snapshot),
            checkRenderAvailability: renderAvailability(for: info, card: card?.info, permitted: permitted),
            title: draft.title, cardTitle: card?.info.title, template: template, height: card?.height ?? 340
        )
    }

    private func renderAvailability(for info: SkillInfo, card: SkillInfo? = nil, permitted: Set<String>?) -> @MainActor () throws -> Void {
        { [weak self] in
            guard self?.isAvailable(info.id, in: permitted) == true else { throw NoikosError("Навык «\(info.title)» выключен.") }
            if let card {
                guard let self, self.isAvailable(card.id, in: permitted), self.reusableCard(card.id)?.tool?.name == card.artifactTool else {
                    throw NoikosError("Карточка «\(card.title)» сейчас недоступна.")
                }
            }
        }
    }

    // Only archive complete, unchanged copies that the app itself installed.
    // The fingerprint covers card.html, manifest.json and skill.md, in that order.
    private static let retiredBundles: [String: Set<String>] = [
        "astronomy": ["3387703be2384bb754fca914ce3eefdb4418d3c5cf6e1025cf6b4a75df66a1ae"],
        "beacons": ["835d89d051e97b71f37f37a06a2db639b556fdd69e76fb34ef5aab059aac8a89"],
        // The first game manifest predated the "instant" field.
        "game": [
            "20d1c535d0a7318c5ce7d8b63b50ef132f9a69a2a98740a5919646ed8b9728bb",
            "8aed551a9649531cadfbfd583cbe029bbeb8fcb6ffde68fdf149a61f48ff99d6"
        ],
        "loom": ["09977087f45df26c3770380f245f0b1cf2cc1f0dbac41f99d405b456b1fe9bd3"],
        "quiz": ["35e6d5f6bde73118ad7f3d99c15867ab39b9873d91deaa1f2db7be84b83bcbcf"],
        "trip": ["6e9f532b7c6620a37309ee8b77876f07f1766dfb1808ca2c602113b4bf9525c6"],
    ]

    private func retireOriginals() throws {
        for (id, fingerprints) in Self.retiredBundles {
            let folder = directory.appending(path: id)
            let marker = directory.appending(path: ".seeded-" + id)
            let archive = directory.appending(path: ".retired-" + id)
            let names = ["card.html", "manifest.json", "skill.md"]
            guard files.fileExists(atPath: marker.path), !files.fileExists(atPath: archive.path),
                  let attributes = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  attributes.isDirectory == true, attributes.isSymbolicLink != true,
                  (try? files.contentsOfDirectory(atPath: folder.path).sorted()) == names else { continue }
            var hash = SHA256()
            for name in names {
                let file = folder.appending(path: name)
                guard (try? checkFile(file, limit: 512 * 1024)) != nil else { break }
                hash.update(data: Data(SHA256.hash(data: try Data(contentsOf: file))))
            }
            if fingerprints.contains(hash.finalize().map({ String(format: "%02x", $0) }).joined()) {
                try files.moveItem(at: folder, to: archive)
            }
        }
    }

    private static let previousCardTemplates = [
        "chart": "3cb36227c6b152e49c2e6a72dec48f3df021304a9fdcc00804a1ec181114ef7a",
        "converter": "242d53456e3389fec42bd4236ad8a1d3e3c4d4921b793610c5bdba716203f75f",
        "diagram": "a98b0ff257752a82d3ef0715961c436dec3542cfa9a85140470676756542512c",
        "expenses": "285c3e3f4464fb0b6050e0a61462dea338fb02bc5d7a2d705ea0aa18292aa9de",
        "randomizer": "d7f9319ce1882c86bb9c897cc1d12d9e41d8e005198bef0f911af8a7bc4ef144",
        "recipes": "d3c530345a3f2b9bc4ef274ce09e8fc9de3726daef41377bbf32ab10c9da8eb5",
    ]

    private func seedBundledSkills(errors: inout [String]) throws {
        guard let bundledDirectory else { return }
        do { try retireOriginals() }
        catch { errors.append(error.localizedDescription) }
        let samples = try files.contentsOfDirectory(
            at: bundledDirectory, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
        )
        for sample in samples {
            guard (try sample.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true else { continue }
            let id = sample.lastPathComponent
            let target = directory.appending(path: id)
            let marker = directory.appending(path: ".seeded-\(id)")
            do {
                let seeded = files.fileExists(atPath: marker.path)
                if let attributes = try? target.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                   attributes.isDirectory != true || attributes.isSymbolicLink == true { continue }
                if seeded, id == "randomizer", let fingerprint = Self.previousCardTemplates[id] {
                    try updateOriginalFiles([
                        "card.html": fingerprint,
                        "manifest.json": "21f2113c362e755cbb3b228c72655e143883c544159e522f896368e20dde02d9",
                        "skill.md": "7fba4e1f3902b2c10a871fb30dd1a521da11b6409323c1716f7ca639034fc9c1",
                    ], from: sample, at: target)
                } else if seeded, id == "converter", let fingerprint = Self.previousCardTemplates[id] {
                    try updateOriginalFiles([
                        "card.html": fingerprint,
                        "manifest.json": "62be7bb52c15b78f1072704d6fec88904ec44c9f23ab470df8f2be81dc23fa45",
                        "skill.md": "f8a49baeea15de5e5a4b21e1f212d6d3eb2a43b62346ae4d4d8515867751d852"
                    ], from: sample, at: target)
                } else if seeded, id == "expenses", let fingerprint = Self.previousCardTemplates[id] {
                    try updateOriginalFiles([
                        "card.html": fingerprint,
                        "manifest.json": "a62ced293ad670be95bf9271f4ef4f2d4fba612a26fb96ac4c0ea1c1025d2ebf",
                        "skill.md": "135818f3fcb7536306cff068b9c40195649eefac4b08c8228b27b6f05744c7fe",
                    ], from: sample, at: target)
                } else if seeded, let fingerprint = Self.previousCardTemplates[id] {
                    try updateOriginalFiles(["card.html": fingerprint], from: sample, at: target)
                }
                if id == "reminders", files.fileExists(atPath: target.path) {
                    try updateOriginalFiles([
                        "manifest.json": "d1db60431678a2a7dedb693e733d304ceff14c903bb81b15fdbb270fb7205862",
                        "skill.md": "ab397e1d6552d7168a6589f9c02dc071891f79d3dc68611d51aa330111e6cc86"
                    ], from: sample, at: target)
                }
                if let originals = Self.previousBundleFiles[id], files.fileExists(atPath: target.path) {
                    try updateOriginalFiles(originals, from: sample, at: target)
                }
                if id == "recipes", files.fileExists(atPath: target.path) {
                    // Some installations have the earlier standalone layout revision.
                    try updateOriginalFiles([
                        "card.html": "b11edfdec216c5303c3273e5f20d16956e3f6460291ccdc9a3d9e463ab6e1946"
                    ], from: sample, at: target)
                    // The variants use the same tool schema. Update each
                    // unedited file even if another file was customized.
                    for (filename, priorHash) in Self.previousRecipeFiles {
                        try updateOriginalFiles([filename: priorHash], from: sample, at: target)
                    }
                }
                if !seeded, !files.fileExists(atPath: target.path) {
                    try files.copyItem(at: sample, to: target)
                }
                if id == "weather", files.fileExists(atPath: target.path) {
                    try migrateWeather(from: sample, at: target, seeded: seeded)
                }
                if !seeded { try Data().write(to: marker, options: .atomic) }
            } catch {
                errors.append("\(id) — \(error.localizedDescription)")
            }
        }
    }

    private func migrateWeather(from sample: URL, at target: URL, seeded: Bool) throws {
        let marker = directory.appending(path: ".weather-tools-v1")
        guard !files.fileExists(atPath: marker.path) else { return }
        let bundled = try Data(contentsOf: sample.appending(path: "manifest.json"))
        guard let configured = try JSONSerialization.jsonObject(with: bundled) as? [String: Any],
              let bindings = configured["tools"] as? [[String: Any]],
              bindings.contains(where: { $0["native"] as? String == "weather" }) else { return }

        let manifest = target.appending(path: "manifest.json")
        let current = try readText(manifest, limit: 128 * 1024)
        let currentData = Data(current.utf8)
        let previousHash = "bb4798a9560babe48fb83001a07f563cdf2a41f1953b2a5388fdefbb536bef95"
        let fingerprint = SHA256.hash(data: currentData).map { String(format: "%02x", $0) }.joined()
        if fingerprint == previousHash {
            try bundled.write(to: manifest, options: .atomic)
        } else if seeded,
                  let legacy = try? JSONSerialization.jsonObject(with: currentData) as? [String: Any],
                  legacy["tools"] == nil, let artifact = legacy["artifact"] as? [String: Any],
                  artifact["tool"] as? String == "render_weather",
                  let close = current.lastIndex(of: "}"),
                  let last = current[..<close].lastIndex(where: { !$0.isWhitespace }) {
            // Keep the locally edited manifest bytes and add only the binding.
            let metadata = try JSONSerialization.data(withJSONObject: bindings, options: .sortedKeys)
            let updated = String(current[...last]) + ",\n  \"tools\": " + String(decoding: metadata, as: UTF8.self)
                + current[current.index(after: last)...]
            try updated.write(to: manifest, atomically: true, encoding: .utf8)
        }
        try Data().write(to: marker, options: .atomic)
    }

    // SHA-256 of shipped files eligible for an upgrade in Documents/Skills.
    // Files in each group were shipped as a coordinated revision.
    private static let previousBundleFiles = [
        "reminders": [
            "manifest.json": "730ab5f9d559ab24101e338c69f21b7bde927f5353f08a532f74ce5341b03251",
            "skill.md": "81bf1362edc220c09c9f7df02b416e1307c5785230b05cb0f17945cefc132c52"
        ],
        SkillDraft.chartID: [
            "card.html": "84b09ff7ea18898a0746c0c595ca2d2c333d6ee61c4ed4ee67f9a3f9738b47c6",
            "manifest.json": "dc3f4fa729b21919dd49db8ab804b584cf75543e6266ff55cee7cf8ccbe3a1d5",
            "skill.md": "82744a71f07c93a1bf3042fd3955747259daa1b4b945da907243228cecaa98bc"
        ],
        "recipes": [
            "card.html": "aee33bcd4077615ceff295049a67aa9259bee3d7b6ed60ff3a6bd32e0aa2381c",
            "manifest.json": "025b0453d23c243b3976f8dd6755a10e45a49608db943bc1478916e0b411023d",
            "skill.md": "33a800c73de9ab02febe76ecf285aa3c9de42f71e8945efbe531c09c26ba2804"
        ]
    ]

    private static let previousRecipeFiles = [
        "card.html": "18f13cb2d6be61db0ccaaa39fc873054320ef9d6a127544b28726236a3039e26",
        "manifest.json": "3483c68199c1e7d4801e7c49d1e636eecfd0c0b73d7f93bdc577d3ac1179e744",
        "skill.md": "3a311dbbc2e1b723ccffc1f7853d462c871d3197f9918ebae5ab36a3e160850f"
    ]

    private func updateOriginalFiles(_ originals: [String: String], from sample: URL, at target: URL) throws {
        var pending: [(URL, Data)] = []
        for (filename, priorHash) in originals {
            let copy = target.appending(path: filename)
            guard (try? checkFile(copy, limit: 512 * 1024)) != nil else { return }
            let current = try Data(contentsOf: copy)
            let bundled = try Data(contentsOf: sample.appending(path: filename))
            // A previous launch may have installed only part of the revision.
            if current == bundled { continue }
            let fingerprint = SHA256.hash(data: current).map { String(format: "%02x", $0) }.joined()
            let originalChartCard = sample.lastPathComponent == SkillDraft.chartID && filename == "card.html"
                && fingerprint == "551fae953cae718856bd8b9cbe14097c802c502aa4f5660017939000b47bba13"
            let originalRandomizerCard = sample.lastPathComponent == "randomizer" && filename == "card.html"
                && ["1cef093385915e500884a658a8277494c3e45b4e01a08dedc418ecececaacac8",
                    "a3467c020f9ca39a188564f734e8641b652cfcf41088ecad1c7168c382adec32"].contains(fingerprint)
            let previousRelease = filename == "card.html" && (
                (sample.lastPathComponent == "converter" && fingerprint == "35cf8db8bb79e8f326ef36c1e08878a9994a780d6bfebeb66535541ffea7f1c3") ||
                (sample.lastPathComponent == "diagram" && fingerprint == "bcdc40bff00b6d1395d40a23ab03844a4cf9fb7f46ed6ce87b2a9bea1f998f1b")
            )
            guard fingerprint == priorHash || previousRelease || originalChartCard || originalRandomizerCard else { return }
            pending.append((copy, bundled))
        }
        // Check the whole set before writing anything. Preserve user edits,
        // missing files and unrelated files in the same folder.
        for (url, data) in pending {
            try data.write(to: url, options: .atomic)
        }
    }

    private struct Entry {
        let info: SkillInfo
        let source: Source
        let tool: ToolSpec?
        let templateFile: URL?
        let height: Double
        let revision: SkillRevision
    }

    private enum Source {
        case folder(URL)
        case authored(URL)
    }

    private struct AuthoredSkill: Codable {
        let revision: UUID
        let title: String
        let summary: String
        let instructions: String
        let cardSkillID: String?
        let source: String?
        let uses: [String]?

        // Builds before 18 stored these providers as system groups.
        static let legacySources = [
            "Напоминания": ["reminder_list", "reminder_add", "reminder_edit"],
            "Курсы валют": ["exchange_rates"]
        ]

        func draft(id: String) -> SkillDraft {
            var draft = SkillDraft(title: title, summary: summary, instructions: instructions,
                                   cardSkillID: cardSkillID, source: source.flatMap(ToolGroup.init(rawValue:)),
                                   skillID: id, revision: revision)
            draft.uses = uses ?? []
            if let source, let names = Self.legacySources[source] {
                draft.uses += names.filter { !draft.uses.contains($0) }
            }
            return draft
        }
    }

    private static var staleDraft: NoikosError {
        NoikosError("Навык изменился. Откройте его заново.")
    }

    private var authoredFolder: URL {
        directory.appending(path: ".authored", directoryHint: .isDirectory)
    }

    private func authoredDirectory(create: Bool = false) throws -> URL {
        let folder = authoredFolder
        if create { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        let attributes = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard attributes.isDirectory == true, attributes.isSymbolicLink != true else {
            throw NoikosError("Папка созданных навыков недоступна.")
        }
        return folder
    }

    private func authoredFile(for id: String) throws -> URL {
        guard let entry = entries[id], case .authored(let file) = entry.source else {
            throw NoikosError("Этот навык доступен для редактирования только в «Файлах».")
        }
        _ = try authoredDirectory()
        return file
    }

    private func readAuthoredSkill(at file: URL) throws -> AuthoredSkill {
        let text = try readText(file, limit: Self.authoredFileLimit)
        let record = try JSONDecoder().decode(AuthoredSkill.self, from: Data(text.utf8))
        if let source = record.source, ToolGroup(rawValue: source) == nil, AuthoredSkill.legacySources[source] == nil {
            throw NoikosError("Неизвестный источник навыка.")
        }
        if let message = record.draft(id: "").validationMessage { throw NoikosError(message) }
        _ = try SkillTool.parseUses(record.uses)
        return record
    }

    private func authoredRevision(_ record: AuthoredSkill) throws -> SkillRevision {
        // The editor's revision UUID is for concurrent saves, not skill behavior.
        let fields: [[String?]] = [[record.title, record.summary, record.instructions, record.cardSkillID, record.source],
                                    record.uses ?? []]
        return SkillRevision(settings: SHA256.hash(data: try JSONEncoder().encode(fields)))
    }

    private func loadAuthoredSkills(into entries: inout [String: Entry], errors: inout [String]) {
        guard files.fileExists(atPath: authoredFolder.path) else { return }
        do {
            let folder = try authoredDirectory()
            let urls = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            for file in urls where file.pathExtension == "json" {
                let id = file.deletingPathExtension().lastPathComponent
                do {
                    guard id.hasPrefix(Self.authoredPrefix),
                          UUID(uuidString: String(id.dropFirst(Self.authoredPrefix.count))) != nil,
                          entries[id] == nil else { throw NoikosError("Идентификатор навыка недоступен.") }
                    let record = try readAuthoredSkill(at: file)
                    let draft = record.draft(id: id)
                    let info = SkillInfo(
                        id: id, title: record.title, summary: record.summary, servers: [],
                        artifactTool: nil, instant: false, isAuthored: true, cardSkillID: record.cardSkillID,
                        uses: draft.uses + (draft.source?.toolNames ?? [])
                    )
                    entries[id] = Entry(info: info, source: .authored(file), tool: nil, templateFile: nil, height: 0,
                                        revision: try authoredRevision(record))
                } catch {
                    errors.append("\(id) — \(error.localizedDescription)")
                }
            }
        } catch {
            errors.append(error.localizedDescription)
        }
    }

    private func readManifest(in folder: URL) throws -> [String: Any] {
        let raw = try readText(folder.appending(path: "manifest.json"), limit: 128 * 1024)
        guard let manifest = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else {
            throw NoikosError("В manifest.json нужен объект с настройками навыка.")
        }
        return manifest
    }

    private static func manifestDigest(_ manifest: [String: Any]) throws -> SHA256.Digest {
        SHA256.hash(data: try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys]))
    }

    private func readEntry(_ folder: URL) throws -> Entry {
        let id = folder.lastPathComponent
        guard Self.validIdentifier(id) else {
            throw NoikosError("Идентификатор папки может содержать латинские буквы, цифры, дефис и подчёркивание.")
        }
        let manifest = try readManifest(in: folder)
        guard let title = manifest["title"] as? String, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let summary = manifest["description"] as? String, !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.count <= 100, summary.count <= 240 else {
            throw NoikosError("В manifest.json нужны название title и краткое описание description.")
        }
        let instructions = folder.appending(path: "skill.md")
        let hasInstructions = files.fileExists(atPath: instructions.path)
        let instructionHash = hasInstructions ? Self.digest(try readText(instructions, limit: 128 * 1024)) : nil
        let servers = try Self.parseServers(manifest["servers"])
        let tools = try SkillTool.parse(manifest["tools"], servers: servers)
        let uses = try SkillTool.parseUses(manifest["uses"])
        let example = try SkillExample.parse(manifest["example"])
        var tool: ToolSpec?
        var file: URL?
        var height: Double = 340
        var instant = false
        if let artifact = manifest["artifact"] {
            guard let config = artifact as? [String: Any], let name = config["tool"] as? String,
                  Self.validIdentifier(name),
                  let schema = config["schema"] as? [String: Any], schema["type"] as? String == "object" else {
                throw NoikosError("У карточки должны быть tool, template и объектная schema.")
            }
            try SkillSchema.check(schema)
            if let value = config["instant"] {
                guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else {
                    throw NoikosError("Параметр instant должен быть true или false.")
                }
                instant = flag.boolValue
                if instant { try SkillSchema.validate([String: Any](), against: schema) }
            } else if (try? SkillSchema.validate([String: Any](), against: schema)) != nil {
                instant = bundledInstantDefault(id: id, tool: name)
            }
            if config["native"] as? String == "qr", id == "qr", name == "render_qr" {
                file = nil
            } else {
                guard let filename = config["template"] as? String, filename.hasSuffix(".html"),
                      Self.validIdentifier(String(filename.dropLast(5))) else {
                    throw NoikosError("В карточке нужен HTML-шаблон.")
                }
                let templateFile = folder.appending(path: filename)
                file = templateFile
            }
            tool = SkillCatalogSpecs.card(name: name, description: config["description"] as? String ?? summary,
                                          schema: schema, instant: instant)
            if let configuredHeight = config["height"] {
                guard let value = configuredHeight as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
                      (180...720).contains(value.doubleValue) else {
                    throw NoikosError("Высота карточки должна быть от 180 до 720.")
                }
                height = value.doubleValue
            }
        }
        guard hasInstructions || !servers.isEmpty || !tools.isEmpty || !uses.isEmpty || tool != nil else {
            throw NoikosError("Добавь инструкции, инструменты, MCP-сервер или карточку навыка.")
        }
        var names = Self.reservedToolNames
        if let tool, !names.insert(tool.name).inserted {
            throw NoikosError("Название инструмента «\(tool.name)» уже занято.")
        }
        for binding in tools {
            guard names.insert(binding.name).inserted else {
                throw NoikosError("Название инструмента «\(binding.name)» уже занято.")
            }
            if binding.render == "self", tool == nil {
                throw NoikosError("Для render: self нужна карточка навыка.")
            }
            if binding.render == id, binding.render != "self" {
                throw NoikosError("Для карточки этого навыка используй render: self.")
            }
            if instant, binding.render != nil {
                throw NoikosError("Карточка instant не поддерживает показ по результату инструмента.")
            }
        }
        let revision = SkillRevision(settings: try Self.manifestDigest(manifest), instructions: instructionHash,
                                     template: try file.map { Self.digest(try readText($0, limit: 512 * 1024)) },
                                     instant: instant)
        return Entry(
            info: SkillInfo(id: id, title: title, summary: summary, servers: servers, artifactTool: tool?.name,
                            instant: instant, isAuthored: false, cardSkillID: nil, tools: tools, uses: uses, example: example),
            source: .folder(folder), tool: tool, templateFile: file, height: height, revision: revision
        )
    }

    // Existing Documents copies keep local edits when a bundled manifest gains this flag.
    private func bundledInstantDefault(id: String, tool: String) -> Bool {
        guard let bundledDirectory,
              let data = try? Data(contentsOf: bundledDirectory.appending(path: id).appending(path: "manifest.json")),
              let manifest = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let artifact = manifest["artifact"] as? [String: Any],
              artifact["tool"] as? String == tool else { return false }
        return artifact["instant"] as? Bool == true
    }

    private static func parseServers(_ source: Any?) throws -> [SkillServer] {
        guard let source else { return [] }
        guard let list = source as? [[String: Any]] else {
            throw NoikosError("Поле servers должно быть списком MCP-серверов.")
        }
        var names: Set<String> = []
        return try list.map { item in
            guard let name = item["name"] as? String, validIdentifier(name), names.insert(name).inserted,
                  let address = item["url"] as? String,
                  let components = URLComponents(string: address), let url = components.url,
                  let host = components.host, !host.isEmpty,
                  components.user == nil, components.password == nil, components.fragment == nil,
                  components.scheme?.lowercased() == "https" else {
                throw NoikosError("У каждого MCP-сервера нужны уникальное имя и адрес HTTPS.")
            }
            return SkillServer(name: name, url: url)
        }
    }

    private static func validIdentifier(_ text: String) -> Bool {
        SkillTool.validIdentifier(text)
    }

    private func checkFile(_ url: URL, limit: Int) throws {
        let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
              let size = attributes.fileSize, size > 0, size <= limit,
              url.resolvingSymlinksInPath().deletingLastPathComponent().path
                  == directory.resolvingSymlinksInPath().appending(path: url.deletingLastPathComponent().lastPathComponent).path else {
            throw NoikosError("Файл \(url.lastPathComponent) должен быть обычным непустым файлом навыка.")
        }
    }

    private func readText(_ url: URL, limit: Int) throws -> String {
        try checkFile(url, limit: limit)
        return try String(contentsOf: url, encoding: .utf8)
    }

    private static func digest(_ text: String) -> SHA256.Digest {
        SHA256.hash(data: Data(text.utf8))
    }
}
#endif
