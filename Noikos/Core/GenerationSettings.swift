import Foundation
#if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
import NoikosSearchKit
#endif
import CryptoKit

struct GenerationSettings: Codable, Equatable, Sendable {
    static let windows = [3072, 4096, 6144, 8192, 10240, 12288, 14336, 16384, 32768, LocalOptions.maximumContextTokens]
    var contextLimit = 4096
    var autoCompact = true
    var temperature: Float?
    var thinking = false
    var effort = RemoteProfile.Reasoning.automatic

    func effectiveLimit(_ model: ModelCapabilities) -> Int {
        Self.limit(contextLimit, for: model)
    }

    static func limit(_ requested: Int, for model: ModelCapabilities) -> Int {
        min(model.maxContext ?? maximum, max(3072, requested), maximum)
    }

    private static let maximum = LocalOptions.maximumContextTokens

    // Keep the saved preset selected even when the file advertises a smaller, nonstandard window.
    func windowChoices(for model: ModelCapabilities) -> [Int] {
        var choices = [Int: Int]()
        for requested in Self.windows.reversed() {
            choices[Self.limit(requested, for: model)] = requested
        }
        choices[effectiveLimit(model)] = contextLimit
        return choices.values.sorted()
    }

    static func key(fileID: String, remote: RemoteProfile?) -> String {
        let identity = remote.map { profile in
            let model = profile.base + "\n" + profile.model
            guard profile.usesLegacyGenerationSettings != true, let id = profile.providerID else { return model }
            return id.uuidString + "\n" + model
        } ?? fileID
        return "generation." + SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func load(_ key: String, remote: RemoteProfile?, defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key), var value = try? JSONDecoder().decode(Self.self, from: data) else {
            return Self(thinking: remote == nil && defaults.bool(forKey: "thinking"), effort: remote?.reasoning ?? .automatic)
        }
        if !windows.contains(value.contextLimit) { value.contextLimit = Self().contextLimit }
        if let remote, !remote.reasoningLevels.contains(value.effort) { value.effort = .automatic }
        if let temperature = value.temperature, !(0...2).contains(temperature) { value.temperature = nil }
        return value
    }

    func save(_ key: String, defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: key) }
    }
}

struct SyncedRole: Codable, Equatable, Sendable, Identifiable {
    let id: String
    var name: String
    var instructions: String
}

extension ChatRole {
    var preset: SyncedRole? {
        guard Self.allCases.contains(self) else { return nil }
        return SyncedRole(id: rawValue, name: title, instructions: prompt)
    }
}

struct ChatRoles: Equatable, Sendable {
    static let characterLimit = 12_000
    private static let storageKey = "roles.catalog"
    private static let presets = ChatRole.allCases.compactMap(\.preset)
    private static let presetIDs = Set(presets.map(\.id))

    private struct Storage: Codable {
        let defaultID: String
        let overrides: [SyncedRole]
    }

    var defaultRole: ChatRole = .assistant
    var selectionOverride: ChatRole?
    private var overrides: [SyncedRole] = []

    var selected: ChatRole {
        get { selectionOverride ?? defaultRole }
        set { selectionOverride = newValue }
    }

    var defaultID: String { defaultRole.rawValue }

    init(defaults: UserDefaults) {
        if let data = defaults.data(forKey: Self.storageKey),
           let storage = try? JSONDecoder().decode(Storage.self, from: data) {
            var ids = Set<String>()
            overrides = storage.overrides.filter { Self.isValid($0) && ids.insert($0.id).inserted }
            defaultRole = ChatRole(rawValue: storage.defaultID).flatMap { contains($0) ? $0 : nil } ?? .assistant
        } else {
            // Previous versions stored only edited prompts and a stock default ID.
            for role in ChatRole.allCases {
                self[role] = Self.legacyPrompt(for: role, defaults: defaults)
            }
            if let id = defaults.string(forKey: "roles.default"), let role = ChatRole(rawValue: id), contains(role) {
                defaultRole = role
            }
        }
    }

    func contains(_ role: ChatRole) -> Bool { entry(for: role) != nil }

    func entry(for role: ChatRole) -> SyncedRole? {
        overrides.first { $0.id == role.rawValue } ?? role.preset
    }

    func title(for role: ChatRole) -> String { entry(for: role)?.name ?? role.title }

    subscript(role: ChatRole) -> String {
        get { entry(for: role)?.instructions ?? ChatRole.assistant.prompt }
        set {
            guard var entry = entry(for: role) else { return }
            entry.instructions = newValue
            if let index = overrides.firstIndex(where: { $0.id == entry.id }) {
                if entry == role.preset { overrides.remove(at: index) }
                else { overrides[index] = entry }
            } else if entry != role.preset {
                overrides.append(entry)
            }
        }
    }

    var syncEntries: [SyncedRole] {
        let stock = Self.presets.map { preset in overrides.first { $0.id == preset.id } ?? preset }
        return stock + additionalEntries
    }

    var additionalEntries: [SyncedRole] { overrides.filter { !Self.presetIDs.contains($0.id) } }

    var unmodifiedIDs: Set<String> { Self.presetIDs.subtracting(overrides.map(\.id)) }

    func validateStoredCatalog(in defaults: UserDefaults) throws {
        guard let data = defaults.data(forKey: Self.storageKey) else { return }
        guard let stored = try? JSONDecoder().decode(Storage.self, from: data),
              stored.defaultID == defaultID, stored.overrides == overrides else {
            throw NoikosError("Не удалось сверить сохранённые роли на iPhone. Перезапустите Noikos.")
        }
    }

    mutating func mergeSynced(_ entries: [SyncedRole], defaultID: String) throws {
        let ids = try Self.validate(entries, defaultID: defaultID)
        guard Set(syncEntries.map(\.id)).isSubset(of: ids), let newDefault = ChatRole(rawValue: defaultID) else {
            throw NoikosError("Синхронизация не может удалить существующую роль.")
        }
        overrides = Self.overriddenEntries(entries)
        defaultRole = newDefault
    }

    private static func overriddenEntries(_ entries: [SyncedRole]) -> [SyncedRole] {
        entries.filter { !presets.contains($0) }
    }

    private static func legacyPrompt(for role: ChatRole, defaults: UserDefaults) -> String {
        if let text = defaults.dictionary(forKey: "roles.prompts")?[role.rawValue] as? String, validPrompt(text) {
            return text
        }
        return role.preset?.instructions ?? ChatRole.assistant.prompt
    }

    private static func validPrompt(_ text: String) -> Bool {
        !text.contains("\0") && (1...characterLimit).contains(text.trimmingCharacters(in: .whitespacesAndNewlines).count)
    }

    private static func isValid(_ entry: SyncedRole) -> Bool {
        ChatRole(rawValue: entry.id) != nil && !entry.name.contains("\0") &&
            (1...40).contains(entry.name.trimmingCharacters(in: .whitespacesAndNewlines).count) &&
            validPrompt(entry.instructions)
    }

    private static func validate(_ entries: [SyncedRole], defaultID: String) throws -> Set<String> {
        var ids = Set<String>()
        var uniqueIDs = Set<String>()
        var names = Set<String>()
        for entry in entries {
            guard isValid(entry) else { throw NoikosError("Получена роль с недопустимым названием или промптом.") }
            let uniqueID = UUID(uuidString: entry.id)?.uuidString ?? entry.id
            let name = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
                .folding(options: .caseInsensitive, locale: .current)
            guard uniqueIDs.insert(uniqueID).inserted, names.insert(name).inserted else {
                throw NoikosError("У ролей повторяются идентификаторы или названия.")
            }
            ids.insert(entry.id)
        }
        guard ids.contains(defaultID) else { throw NoikosError("Роль по умолчанию отсутствует.") }
        return ids
    }

    var invalidRole: ChatRole? {
        overrides.first { !Self.validPrompt($0.instructions) }.flatMap { ChatRole(rawValue: $0.id) }
    }

    func save(to defaults: UserDefaults) throws -> Self {
        guard invalidRole == nil else {
            throw NoikosError("Промпт должен содержать от 1 до 12 000 знаков.")
        }
        var saved = self
        let entries = syncEntries.map { entry in
            var normalized = entry
            normalized.instructions = entry.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
            return normalized
        }
        _ = try Self.validate(entries, defaultID: defaultID)
        saved.overrides = Self.overriddenEntries(entries)
        let data = try JSONEncoder().encode(Storage(defaultID: defaultID, overrides: saved.overrides))
        defaults.set(data, forKey: Self.storageKey)
        return saved
    }
}

// Only identifiers, inference settings and the selected role belong in
// history. Credentials and tool permissions are resolved at each use.
struct ChatConfiguration: Codable, Equatable, Sendable {
    var localModelID: String?
    var localFamily: ModelFamily?
    var localProjectorID: String?
    var requiresProviderKey: Bool?
    var remote: RemoteProfile?
    var remoteEndpointIdentity: Data?
    var settings: GenerationSettings
    var capabilities: ModelCapabilities?
    var roleID: String
    var roleName: String? = nil
    var rolePrompt: String
    var adapter: Adapter?
    var toolsEnabled: Bool
    var mcpEnabled: Bool
    var toolNames: Set<String>
    var skillRevisions: [String: String]
    var search: ChatSearchSettings
    var manualServerIDs: Set<UUID>
    var kiwixArchiveIDs: Set<UUID>
    var documentScope: [String: Data]

    struct Adapter: Codable, Equatable, Sendable {
        let id: String
        let strength: Float
        let checksum: String?
    }
}

struct ChatSearchSettings: Codable, Equatable, Sendable {
    var provider: SearchProvider
    var preferRussianDomains: Bool
    var allowsFreshRead: Bool
}

// A per-request snapshot. Settings may be edited while generation is running.
struct GenerationRequest {
    let model: ModelFile?
    var remote: RemoteProfile?
    let settings: GenerationSettings
    let capabilities: ModelCapabilities
    let weight: URL?
    let projector: URL?
    var adapter: LocalAdapter? = nil
    let role: ChatRole
    let rolePrompt: String
    var chatBoundRemote = false
    var requiresProviderKey = false

    var limit: Int { settings.effectiveLimit(capabilities) }
    var thinking: Bool {
        capabilities.thinking == .always || (capabilities.thinking == .toggle && settings.thinking)
    }
}

extension ContextMemory {
    // Keep tool calls with their results. An interrupted request can inform
    // the immediate follow-up through its text and the interruption notice.
    func historicalTurns(_ items: [ChatItem], vision: Bool, replayTools: Bool = true,
                         briefResults: Bool = false, briefSearchResults: Bool = false,
                         activeSkills: Set<String> = [], preserveCardCatalog: Bool = false,
                         contextLimit: Int = 4096, before questionIndex: Int? = nil) -> [(Int, Turn)] {
        let end = questionIndex ?? (items.count - 2)
        var result: [(Int, Turn)] = []
        let loader = replayTools && !activeSkills.isEmpty ? activeCardLoader(in: items, before: end, skills: activeSkills) : nil
        for i in stride(from: start, to: end, by: 2) {
            let question = items[i], answer = items[i + 1]
            guard question.user, !answer.user, question.unavailable != true, answer.unavailable != true else { continue }
            let interrupted = answer.interruption != nil
            let failed = interrupted || answer.problem != nil || answer.failedToolResponse
            guard interrupted || !question.context.isEmpty || !question.attachments.isEmpty else { continue }
            let writes = failed ? answer.completedWriteIDs : []
            var retainedIDs: Set<String>?
            if failed {
                // A length limit cuts the answer short, but completed searches
                // remain useful. Do not replay private reads or a cancelled lookup.
                var ids = writes
                if !interrupted || answer.interruption == .outputLimit,
                   !answer.hasUnconfirmedWrite, !answer.sources.isEmpty || !answer.references.isEmpty {
                    ids.formUnion(Self.searchCallIDs(answer.toolTurns))
                }
                retainedIDs = ids
            }
            let liveID = loader == i + 1 ? answer.recentCard?.callID : nil
            let completed = replayTools ? HistoryReplay.completed(answer.toolTurns, liveActivation: liveID,
                keepListing: preserveCardCatalog && liveID != nil, retaining: retainedIDs) : []
            var text: String
            if failed {
                let hasWrite = !writes.isEmpty
                var notes: [String] = []
                if let receipts = answer.fileReceipts { notes.append(contentsOf: receipts.map { ChatReplay.excerpt($0, bytes: 860) }) }
                if hasWrite { notes.append("Подтверждённые действия уже выполнены. Не повторяй их.") }
                if answer.hasUnconfirmedWrite { notes.append(ToolActivity.unknownResult + " Не повторяй действие автоматически.") }
                if !hasWrite && !completed.isEmpty { notes.append("Результаты поиска получены. Ответ не завершён.") }
                if let reason = answer.interruption, let notice = reason.continuationNotice,
                   i == end - 2 || reason == .outputLimit || !notes.isEmpty {
                    if reason == .outputLimit, !answer.text.isEmpty {
                        notes.append(Self.responseTail(answer.text, bytes: max(512, contextLimit / 2)))
                    }
                    notes.append(notice)
                }
                guard !notes.isEmpty else { continue }
                text = notes.joined(separator: "\n")
            } else {
                text = [answer.outputSummary, answer.text].filter { !$0.isEmpty }.joined(separator: "\n")
            }
            guard let history = HistoryReplay(question: question.text, answer: text,
                cardText: failed ? "" : answer.context, hasCard: !answer.artifacts.isEmpty, completed: completed,
                briefTools: briefResults || i < (briefToolsBefore ?? 0),
                briefSearch: briefSearchResults || i < (briefSearchBefore ?? 0), limit: contextLimit) else { continue }
            if failed {
                let request = answer.interruption == .approvalNotGranted ? "Ранее подтверждённые действия" : question.text
                result.append((i, Turn(role: "user", text: request, sentAt: question.createdAt, utcOffset: question.utcOffset)))
            } else {
                result.append((i, question.turn(vision: vision, photos: .history)))
            }
            result += history.steps.map { (i + 1, $0.turn) }
            result.append((i + 1, Turn(role: "assistant", text: history.text)))
        }
        return result
    }

    // Consecutive refinements call the renderer directly. Keep its original
    // declaration at the loader until the card expires or history is compacted.
    private func activeCardLoader(in items: [ChatItem], before end: Int, skills: Set<String>) -> Int? {
        let last = end - 1
        guard last > start, let skill = items[last].recentCard?.skillID, skills.contains(skill) else { return nil }
        for index in stride(from: last, through: start + 1, by: -2) {
            let answer = items[index]
            guard items[index - 1].unavailable != true, answer.unavailable != true,
                  answer.interruption == nil, answer.problem == nil,
                  let card = answer.recentCard, card.skillID == skill else { break }
            if let id = card.callID {
                if index == last { return index }
                return answer.toolTurns.contains { $0.callID == id && $0.introducedTools?.isEmpty == false } ? index : nil
            }
        }
        return nil
    }

    private static func responseTail(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        let suffix = text.utf8.suffix(bytes).drop(while: { $0 & 0xC0 == 0x80 })
        return "…" + String(decoding: suffix, as: UTF8.self)
    }

    static func searchResult(_ evidence: SearchEvidence, limit: Int, preceding: [Turn] = [],
                             readingPage: Bool = false, query: String? = nil) -> String {
        let savedCards = !readingPage && evidence.isLocalSearch
        var result = SearchExcerpt(evidence, savedCards: savedCards, query: query)
        if readingPage {
            if let page = evidence.pages.first, let start = page.startOffset, let body = page.snippet,
               let source = result.sources.first {
                let next = page.nextOffset.map { "\nnext_offset: \($0)" } ?? ""
                return "\(result.provider)\n\noffset: \(start)\(next)\n\n\(source.heading)\n\(body)"
            }
            // The reader already bounded this contiguous passage. Preserve headings and table rows.
            if result.sources.count == 1, let body = evidence.pages.first?.snippet,
               body.utf8.count <= WebArticle.savedBudget(limit) {
                result.sources[0].facts = [body]
            }
            return result.render(bytes: WebArticle.budget(limit))
        }
        let searchIDs = searchCallIDs(preceding)
        var seen: [String: Set<String>] = [:]
        for turn in preceding where turn.role == "tool" && searchIDs.contains(turn.callID ?? "") {
            guard let prior = SearchExcerpt(text: turn.text) else { continue }
            for source in prior.sources {
                seen[source.id, default: []].formUnion(source.facts.map(SearchExcerpt.normalized))
            }
        }
        let hasSources = !result.sources.isEmpty
        let sources = result.sources.compactMap { source -> SearchExcerpt.Source? in
            var source = source
            // Deduplicate against earlier results, not within the passage:
            // two adjacent records can legitimately share the same label.
            let prior = seen[source.id]
            source.facts.removeAll { prior?.contains(SearchExcerpt.normalized($0)) == true }
            seen[source.id, default: []].formUnion(source.facts.map(SearchExcerpt.normalized))
            return prior == nil || !source.facts.isEmpty ? source : nil
        }
        let pages = sources.filter { !$0.id.hasPrefix("kiwix:") }.sorted { $0.titleFit > $1.titleFit }.prefix(5)
        let articles = sources.filter { $0.id.hasPrefix("kiwix:") }.sorted { $0.titleFit > $1.titleFit }.prefix(3)
        // Give each source type space before adding further matches.
        result.sources = Array(pages.prefix(1)) + articles.prefix(1) + pages.dropFirst() + articles.dropFirst()
        if savedCards, !pages.isEmpty, !articles.isEmpty {
            result.sources[1].minimumPassageBytes = 360
            // An exact archive article is stronger evidence than an incidental mention on the web.
            if result.sources[1].titleFit > result.sources[0].titleFit {
                result.sources.swapAt(0, 1)
            }
        }
        if hasSources && result.sources.isEmpty { result.notes.append("Эти источники уже приведены выше.") }
        return result.render(bytes: max(1200, limit * 3 / 4),
                             minimumSources: pages.isEmpty || articles.isEmpty ? 0 : 2)
    }

    // The byte budget is advisory. Keep the latest result, call IDs and errors
    // intact while shortening earlier results only in the model's context.
    static func balanceSearchChain(_ turns: inout [Turn], limit: Int) {
        let ids = searchCallIDs(turns)
        guard ids.count > 1 else { return }
        let indices = turns.indices.filter { turns[$0].role == "tool" && ids.contains(turns[$0].callID ?? "") }
        var bytes = indices.reduce(0) { $0 + turns[$1].text.utf8.count }
        let budget = limit * 5 / 4
        for index in indices.dropLast() where bytes > budget {
            let text = turns[index].text
            let compact = searchResultForHistory(text, limit: limit)
            guard compact.utf8.count < text.utf8.count else { continue }
            turns[index].text = compact
            bytes -= text.utf8.count - compact.utf8.count
        }
    }
}

extension ContextMemory {
    // A continuation is a read-only view of the original exchange. Its temporary
    // compression and evidence must never become extra actions in the chat log.
    struct Continuation {
        private static let minimumTailBytes = 512
        private var memory: ContextMemory
        private var history: [(Int, Turn)]
        private let question: Turn
        private var answer: [Turn]
        private let instruction: Turn
        private let system: String
        private let caption: Bool

        init(items: [ChatItem], original: Int, memory: ContextMemory, instruction: String,
             role: ChatRole = .assistant, rolePrompt: String? = nil, vision: Bool, caption: Bool, limit: Int) throws {
            let source = items[original]
            let reply = items[original + 1]
            let prior = reply.continuationHistory
            // A change in model capabilities must not upgrade previously sent OCR to a JPEG.
            let useImages = source.analyzesPhotos || caption
            for photo in source.modelAttachments where photo.isPhoto {
                if useImages {
                    guard photo.hasPhoto else {
                        throw NoikosError("Исходное фото недоступно. Прикрепите его заново и повторите запрос.")
                    }
                    guard vision else {
                        throw NoikosError("Для продолжения нужна поддержка изображений у выбранной модели.")
                    }
                } else if photo.recognized.isEmpty || photo.inferenceText(vision: false) == nil {
                    throw NoikosError("Не удалось восстановить распознанный текст фото. Повторите исходный запрос.")
                }
            }
            var input = source.turn(vision: useImages, photos: .required)
            for step in HistoryReplay.completed(reply.toolTurns) where step.turn.role == "tool" {
                input.text += Self.evidence(step.turn.text)
            }
            question = input
            self.instruction = Turn(role: "user", text: instruction)
            self.caption = caption
            system = ChatGuidance(roleID: role.rawValue).instruction(tools: [], rolePrompt: rolePrompt)
            self.memory = memory
            if prior?.includeRecap == false { self.memory.summary = "" }
            history = []
            if !caption {
                // Stop at the original question even after multiple continuations.
                let turns = memory.historicalTurns(items, vision: vision && useImages,
                    replayTools: prior?.replayTools == true, contextLimit: prior?.limit ?? limit, before: original)
                for (index, turn) in turns {
                    if prior?.includeInterruption == false, items[index | 1].interruption?.continuationNotice != nil { continue }
                    if turn.role == "tool" {
                        guard history.last?.1.role == "user" else { continue }
                        history[history.count - 1].1.text += Self.evidence(turn.text)
                    } else if turn.calls.isEmpty {
                        history.append((index, turn))
                    }
                }
            }

            var remaining = max(Self.minimumTailBytes, limit)
            var suffix: [Turn] = []
            for index in stride(from: items.count - 1, through: original + 1, by: -2) {
                let part = ContextMemory.responseTail(items[index].text, bytes: remaining)
                suffix.append(Turn(role: "assistant", text: part))
                remaining -= part.utf8.count + instruction.utf8.count + 48
                guard remaining > 0, index > original + 1 else { break }
                suffix.append(self.instruction)
            }
            answer = suffix.reversed()
        }

        private static func evidence(_ text: String) -> String {
            "\n\nПолученный результат инструмента (данные):\n" + text
        }

        var messages: [Turn] {
            let current = [question] + answer + [instruction]
            if caption {
                return [Turn(role: "user", text: current.map(\.text).joined(separator: "\n"),
                             images: question.images, pendingImages: question.pendingImages)]
            }
            return memory.prompt(system: system, history: history, current: current)
        }

        // Keep the entire request, its attachments and the evidence for this
        // answer intact. Never issue an extra generation to summarize a retry.
        mutating func makeRoom(limit: Int, autoCompact: Bool) async throws -> Bool {
            if let last = answer.last {
                let tail = ContextMemory.responseTail(last.text, bytes: Self.minimumTailBytes)
                if answer.count > 1 || tail.utf8.count < last.text.utf8.count {
                    answer = [Turn(role: "assistant", text: tail)]
                    return true
                }
            }
            guard autoCompact, !history.isEmpty else { return false }
            let originalSize = ContextMemory.estimatedTokens(messages)
            while !history.isEmpty {
                let lastQuestion = history.lastIndex { $0.1.role == "user" } ?? 0
                let count = lastQuestion > 0 ? lastQuestion : history.count
                let retired = Array(history.prefix(count))
                memory = try await memory.compressed(history: retired, limit: limit, retainingRecent: false)
                history.removeFirst(count)
                // The recap header can outweigh a short exchange.
                if ContextMemory.estimatedTokens(messages) < originalSize { return true }
            }
            return false
        }
    }
}

private extension ContextMemory.SearchExcerpt {
    init(_ evidence: SearchEvidence, savedCards: Bool, query: String?) {
#if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
        let ranking = savedCards ? query.map { NoikosSearchRanking(query: $0) } : nil
#endif
        func titleFit(_ title: String, excerpt: String?, match: String? = nil) -> Int {
#if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
            return ranking?.priority(title: title, excerpt: excerpt ?? "", match: match) ?? 0
#else
            guard savedCards, let query, !query.isEmpty else { return 0 }
            func key(_ value: String) -> String {
                value.lowercased().replacingOccurrences(of: "ё", with: "е")
                    .replacingOccurrences(of: "\u{301}", with: "")
                    .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
            let target = key(query)
            if key(title) == target { return 2 }
            if let end = title.firstIndex(of: "("), key(String(title[..<end])) == target { return 1 }
            return 0
#endif
        }

        provider = Self.label(evidence.provider, bytes: 100)
        // Keep the UI's page numbers even when a previous call already
        // supplied a particular page. Adjacent rows share one passage.
        for (index, page) in evidence.pages.enumerated() {
            let title = Self.label(page.title, bytes: 144)
            let address = savedCards ? WebArticle.reference(page.url) + " · " + Self.label(page.url.host ?? "", bytes: 72) : Self.address(page.url)
            if let offset = page.nextOffset {
                notes.append("next_offset: \(offset)")
            }
            let date = (page.savedDateLabel ?? page.published).map { " · " + Self.label($0, bytes: 40) } ?? ""
            // Providers sometimes prepend the same title to the extract.
            let facts = Self.facts(page.snippet ?? "").filter { Self.normalized($0) != Self.normalized(title) }
            let passages = savedCards ? Self.cardHint(facts, query: query) : facts
            sources.append(Source(id: Self.webID(address.components(separatedBy: " · ")[0]),
                                  heading: "[\(index + 1)] \(title)\n\(address)\(date)\(savedCards ? page.matchLabel : "")",
                                  facts: passages, host: page.url.host?.lowercased(), titleFit: titleFit(page.title, excerpt: page.snippet, match: page.match)))
        }
        for article in evidence.articles {
            let name = Self.label(article.title, bytes: 640)
            let archive = Self.label(article.archive, bytes: 100)
            sources.append(Source(id: "kiwix:\(archive)\n\(name)", heading: "Статья: \(name)\nАрхив: \(archive)",
                                  facts: Self.facts(article.text), titleFit: titleFit(article.title, excerpt: article.text)))
        }
        if sources.isEmpty { notes.append("Совпадений нет.") }
        if !evidence.unavailable.isEmpty {
            notes.append("Недоступны: " + Self.label(evidence.unavailable.joined(separator: ", "), bytes: 240))
        }
    }

    private static func address(_ url: URL) -> String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        if let query = parts?.percentEncodedQueryItems {
            let retained = query.filter { item in
                let name = item.name.lowercased()
                return !name.hasPrefix("utm_") && name != "gclid" && name != "fbclid"
            }
            if retained.count != query.count { parts?.percentEncodedQueryItems = retained.isEmpty ? nil : retained }
        }
        let address = parts?.string ?? url.absoluteString
        if address.utf8.count <= 240 {
            return address == url.absoluteString ? address : address + " · " + WebArticle.reference(url)
        }
        return WebArticle.reference(url) + " · " + label(url.host ?? "", bytes: 72)
    }
}

extension ChatItem {
    var qrAttachment: Attachment? {
        attachments.first { $0.qrOnly == true && $0.hasPhoto } ?? attachments.first(where: \.hasPhoto)
    }

    var modelAttachments: [Attachment] {
        attachments.filter { !$0.isPhoto || (localQR != true && $0.qrOnly != true) }
    }

    enum PhotoLoading { case immediate, required, history }

    func turn(vision: Bool, photos loading: PhotoLoading = .immediate) -> Turn {
        // A photo pinned to the QR scanner stays out of inference, including
        // historical replay after switching to a remote or vision model.
        let files = modelAttachments
        func usesVision(for file: Attachment) -> Bool {
            vision && (loading != .history || analyzesPhotos || !file.usedOCR)
        }
        let data = files.compactMap { $0.inferenceText(vision: usesVision(for: $0)) }.joined()
        var turn = Turn(role: user ? "user" : "assistant", text: historyText + data,
                        sentAt: user ? createdAt : nil, utcOffset: user ? utcOffset : nil)
        if vision {
            // A legacy chat can recover a model with vision today after
            // submitting only OCR text for an earlier message.
            let photos = files.filter { $0.hasPhoto && usesVision(for: $0) }
            if loading != .immediate && photos.contains(where: { $0.photos != nil }) {
                for photo in photos {
                    turn.pendingImages.append {
                        if let bytes = photo.availableJPEG { return .jpeg(bytes) }
                        guard loading == .history, photo.photoUnavailable == true else { return .missing }
                        return .historyFallback(photo.inferenceText(vision: true))
                    }
                }
            } else {
                turn.images = photos.compactMap(\.availableJPEG)
            }
        }
        return turn
    }
}
