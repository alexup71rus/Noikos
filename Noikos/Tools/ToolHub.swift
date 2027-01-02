import Foundation

#if !NOIKOS_STUDIO
import Combine
#endif

struct ChatToolCatalog {
    enum Category: String, CaseIterable, Sendable {
        case factEditing = "Редактирование памяти"
        case documents = "Документы"
        case mcp = "MCP"
        case skillAuthoring = "Создание навыка"

        func contains(_ spec: ToolSpec) -> Bool {
            switch self {
            case .factEditing: spec.name == "fact_update" || spec.name == "fact_delete"
            case .documents: ToolGroup.files.includes(spec)
            case .mcp: ToolGroup.mcp.includes(spec)
            case .skillAuthoring: spec.name == "create_skill"
            }
        }
    }

    static let toolName = ToolSpec.loaderName
    static let categoryArgument = ToolSpec.loaderCategoryArgument

    let specs: [ToolSpec]

    init(specs: [ToolSpec], loaded: [Category] = [], directDocuments: Bool = false) {
        var grouped: [Category: [ToolSpec]] = [:]
        var direct: [ToolSpec] = []
        for spec in specs {
            if let category = Category.allCases.first(where: { $0.contains(spec) }),
               !directDocuments || category != .documents {
                grouped[category, default: []].append(spec)
            } else {
                direct.append(spec)
            }
        }

        let categories = Category.allCases.filter { grouped[$0] != nil }
        guard specs.count - direct.count > 2 else {
            self.specs = specs
            return
        }

        // Keep the original declarations and earlier groups in place as new groups are opened.
        var seen: Set<Category> = []
        let opened = loaded.filter { seen.insert($0).inserted }
        self.specs = direct + [Self.loader(categories: categories)] + opened.flatMap { grouped[$0] ?? [] }
    }

    static func loader(categories: [Category]) -> ToolSpec {
        ToolSpec(
            name: toolName,
            summary: "Открыть группу служебных инструментов из списка category для текущего ответа.",
            schema: [
                "type": "object",
                "properties": [categoryArgument: ["type": "string", "enum": categories.map(\.rawValue)]],
                "required": [categoryArgument],
                "additionalProperties": false
            ]
        )
    }
}

enum CoreToolSpecs {
    static let localSearch = ToolSpec.object("web_search", ToolSpec.localSearchSummary, ["query"])
    static func savedWebRead(allowFresh: Bool) -> ToolSpec {
        let options = ["section", "offset"] + (allowFresh ? ["fresh"] : [])
        let summary = "Читать сохранённую страницу. В url передай ссылку текущего запроса или page-ID из поиска. section — нужный раздел, offset — значение next_offset для продолжения."
        let fresh = " Если копии недостаточно, fresh=true запросит разрешение на загрузку оригинала."
        return .object("web_read", summary + (allowFresh ? fresh : ""), ["url"],
                       optional: options, typed: ["offset": "integer", "fresh": "boolean"])
    }

    static let webRead = ToolSpec.object("web_read",
        "Прочитать текст страницы по точной HTTPS-ссылке из текущего сообщения пользователя. Для пересказа, перевода и вопросов по статье.", ["url"])

    static func webSearch(hasSearchProvider: Bool) -> ToolSpec {
        let scope = hasSearchProvider ? "Поиск по интернету" : "Поиск по статьям Википедии"
        return .object("web_search", "\(scope), ссылки и выдержки. Запрос на языке пользователя, названия в оригинале. Если данных мало, уточни запрос.", ["query"])
    }

    static let facts: [ToolSpec] = [
        .object("fact_search", "Найти личные факты. Пустой запрос покажет все.", optional: ["query"]),
        .object("fact_add", "Сохранить личный факт.", ["text"]),
        .object("fact_update", "Изменить факт по ID из поиска.", ["id", "text"]),
        .object("fact_delete", "Удалить факт по ID из поиска.", ["id"])
    ]

    static let kiwix = ToolSpec.object("kiwix_search",
        "Офлайн-энциклопедия Kiwix. query — название одной статьи на языке вопроса, section — тема или раздел.",
        ["query"], optional: ["section"])

    // Studio and the offline quality runner only build tool schemas.
#if NOIKOS_STUDIO
    private static let libraryPhotoHint = ""
#else
    private static let libraryPhotoHint = ReadOnlyLibrary.photoHint
#endif

    static let files: [ToolSpec] = [
        .object("library_list", "Список источников или содержимое папки. Используй path из результата.",
                optional: ["path", "offset"], typed: ["offset": "integer"]),
        .object("library_read", "Файл по path из списка или поиска. Продолжение с next_offset." + libraryPhotoHint,
                ["path"], optional: ["offset"], typed: ["offset": "integer"]),
        .object("library_search", "Искать по имени и тексту во всех моих документах или по path. Продолжение с next_cursor.",
                ["query"], optional: ["path", "cursor"])
    ]

    static func mcp(serverNames: String = "") -> [ToolSpec] {
        let hint = serverNames.isEmpty ? "" : " Серверы: \(serverNames)."
        return [
            .object("mcp_list", "Получить инструменты MCP.\(hint)", ["server"]),
            .object("mcp_call", "Вызвать инструмент MCP после mcp_list.", ["server", "tool", "arguments"],
                    typed: ["arguments": "object"])
        ]
    }
}

#if !NOIKOS_STUDIO
struct PersonalFact: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var text: String
}

@MainActor
final class ToolHub: ObservableObject {
    struct WebUnavailable: LocalizedError {
        let errorDescription: String?
    }

    typealias WebSearch = @MainActor (_ query: String, _ provider: SearchProvider, _ preferRussianDomains: Bool) async throws -> String
    typealias SkillMCPCall = @MainActor (_ url: URL, _ token: String?, _ tool: String, _ arguments: [String: Any]) async throws -> String
    typealias WebRead = @Sendable (URL) async throws -> WebArticle
    let searchDatabase: URL
    private let webRead: WebRead
    private let webSearch: WebSearch
    private let skillMCPCall: SkillMCPCall
    static let factLimit = 100
    @Published private(set) var facts: [PersonalFact]
    @Published private(set) var manualServers: [ManualMCPServer]
    @Published private(set) var registeredSkillServers: [SkillServer] = []
    @Published private var skillServers: [SkillServer] = []
    private var genericSkillServers: Set<SkillServer> = []
    @Published private(set) var approvedSkillURLs: Set<String>
    let nativeSkills: NativeSkillTools
    var reminders: ReminderStore { nativeSkills.reminders.store }
    let documents: DocumentSources
    let kiwix: KiwixStore
    @Published var kiwixEnabled: Bool { didSet { defaults.set(kiwixEnabled, forKey: "tools.kiwix.enabled") } }
    @Published private(set) var hasLangSearchKey: Bool
    @Published private(set) var hasBraveKey: Bool
    @Published var preferRussianSearchDomains: Bool {
        didSet { defaults.set(preferRussianSearchDomains, forKey: "tools.web.preferRussianDomains") }
    }
    @Published var noikosAllowsFreshRead: Bool {
        didSet { defaults.set(noikosAllowsFreshRead, forKey: "tools.web.noikosAllowsFreshRead") }
    }

    @Published var webEnabled: Bool { didSet { defaults.set(webEnabled, forKey: "tools.web") } }
    @Published var factsEnabled: Bool { didSet { defaults.set(factsEnabled, forKey: "tools.facts.enabled") } }
    @Published var libraryEnabled: Bool { didSet { defaults.set(libraryEnabled, forKey: "tools.library.enabled") } }
    @Published var mcpEnabled: Bool { didSet { defaults.set(mcpEnabled, forKey: "tools.mcp.enabled") } }

    let defaults: UserDefaults

    var searchProviders: [SearchProvider] {
        var available: [SearchProvider] = []
#if canImport(NoikosSearchKit)
        available.append(.noikos)
#else
        // Never silently send a previously local query to an online service.
        if searchPreference == .noikos { available.append(.noikos) }
#endif
        available += [.duckDuckGo, .wikipedia, .langSearch, .brave]
        return available
    }

    @Published private var searchPreference: SearchProvider?
    var webSearchProvider: SearchProvider {
        get {
            if let searchPreference { return searchPreference }
            if hasLangSearchKey { return .langSearch }
            if hasBraveKey { return .brave }
            return .duckDuckGo
        }
        set {
            guard searchProviders.contains(newValue) else { return }
            searchPreference = newValue
            defaults.set(newValue.rawValue, forKey: "tools.web.provider")
        }
    }

    init(defaults: UserDefaults = .standard, kiwix: KiwixStore? = nil,
         searchDatabase: URL = PublicTools.indexURL,
         documentDirectory: URL = ReadOnlyLibrary.defaultURL,
         hasSecret: (String) -> Bool = { ToolSecrets.get($0) != nil },
         webSearch: @escaping WebSearch = { query, provider, preferRussianDomains in
             try await PublicTools.search(query, provider: provider, preferRussianDomains: preferRussianDomains)
         },
         webRead: @escaping WebRead = { try await WebArticle.fetch($0) },
         nativeSkills: NativeSkillTools? = nil,
         skillMCPCall: @escaping SkillMCPCall = { url, token, tool, arguments in
             try await MCPHTTP.call(url: url, token: token, name: tool, args: arguments)
         }) {
        self.searchDatabase = searchDatabase
        self.webSearch = webSearch
        self.webRead = webRead
        self.skillMCPCall = skillMCPCall
        self.nativeSkills = nativeSkills ?? NativeSkillTools(defaults: defaults)
        self.defaults = defaults
        self.documents = DocumentSources(defaults: defaults, localURL: documentDirectory)
        self.kiwix = kiwix ?? .shared
        kiwixEnabled = defaults.object(forKey: "tools.kiwix.enabled") as? Bool ?? true
        facts = defaults.data(forKey: "tools.facts")
            .flatMap { try? JSONDecoder().decode([PersonalFact].self, from: $0) } ?? []
        manualServers = defaults.data(forKey: "tools.mcp.servers")
            .flatMap { try? JSONDecoder().decode([ManualMCPServer].self, from: $0) } ?? []
        approvedSkillURLs = Set(defaults.stringArray(forKey: "tools.mcp.approved") ?? [])
        hasLangSearchKey = hasSecret("langsearch")
        hasBraveKey = hasSecret("brave")
        searchPreference = defaults.string(forKey: "tools.web.provider").flatMap(SearchProvider.init(rawValue:))
        preferRussianSearchDomains = defaults.object(forKey: "tools.web.preferRussianDomains") as? Bool ?? true
        noikosAllowsFreshRead = defaults.bool(forKey: "tools.web.noikosAllowsFreshRead")
        webEnabled = defaults.object(forKey: "tools.web") as? Bool ?? true
        factsEnabled = defaults.object(forKey: "tools.facts.enabled") as? Bool ?? true
        libraryEnabled = defaults.object(forKey: "tools.library.enabled") as? Bool ?? true
        mcpEnabled = defaults.object(forKey: "tools.mcp.enabled") as? Bool ?? true
    }

    var chatSearchSettings: ChatSearchSettings {
        .init(provider: webSearchProvider, preferRussianDomains: preferRussianSearchDomains,
              allowsFreshRead: noikosAllowsFreshRead)
    }

    func specs(search: ChatSearchSettings? = nil, manualServerIDs: Set<UUID>? = nil,
               kiwixArchiveIDs: Set<UUID>? = nil, documentScope: [String: Data]? = nil,
               allowedNames: Set<String>? = nil, mcpEnabled: Bool? = nil) -> [ToolSpec] {
        let config = search ?? chatSearchSettings
        var tools: [ToolSpec] = []
        if allowedNames?.contains("web_search") ?? webEnabled {
            if config.provider == .noikos {
                tools.append(CoreToolSpecs.localSearch)
                tools.append(CoreToolSpecs.savedWebRead(allowFresh: config.allowsFreshRead && noikosAllowsFreshRead))
            } else {
                tools.append(CoreToolSpecs.webSearch(hasSearchProvider: config.provider != .wikipedia))
                tools.append(CoreToolSpecs.webRead)
            }
        }
        if allowedNames?.contains("fact_search") ?? factsEnabled {
            tools += CoreToolSpecs.facts
        }
        if (allowedNames?.contains("kiwix_search") ?? kiwixEnabled) && kiwix.hasEnabledArchives(in: kiwixArchiveIDs) {
            tools.append(CoreToolSpecs.kiwix)
        }
        if (allowedNames?.contains("library_search") ?? libraryEnabled) && documents.hasEnabledSources(in: documentScope) {
            tools += CoreToolSpecs.files
        }
        if self.mcpEnabled && mcpEnabled != false {
            let names = Set(manualServers.map(\.name) + skillServers.map(\.name))
                .filter { genericMCPRoute($0, manualServerIDs: manualServerIDs) != nil }.sorted().joined(separator: ", ")
            if !names.isEmpty { tools += CoreToolSpecs.mcp(serverNames: names) }
        }
        return tools.filter { allowedNames?.contains($0.name) ?? true }
    }

    func resolveWebRead(_ call: ToolCall, question: String, allowedURLs: Set<URL>,
                        search: ChatSearchSettings? = nil) throws -> URL {
        let local = (search ?? chatSearchSettings).provider == .noikos
        let links = ArticleLinks(question, offline: local)
        guard !links.forbidsReading else { throw NoikosError("Чтение ссылок запрещено в этом сообщении.") }
        let raw = try Self.requiredText(call.arguments["url"], field: "url")
        let permitted = Set(links.urls).union(local ? allowedURLs : [])
        guard let url = WebArticle.resolve(raw, among: permitted) else {
            throw NoikosError("Можно прочитать только ссылку из текущего сообщения или разрешённых результатов поиска.")
        }
        _ = try WebArticle.publicHost(url)
        return url
    }

    func freshWebReadURL(_ call: ToolCall, question: String, allowedURLs: Set<URL>,
                         search: ChatSearchSettings? = nil, webAllowed: Bool? = nil) throws -> URL? {
        guard call.name == "web_read", call.arguments["fresh"] as? Bool == true else { return nil }
        let config = search ?? chatSearchSettings
        guard webAllowed ?? webEnabled, config.provider == .noikos, config.allowsFreshRead, noikosAllowsFreshRead else {
            throw NoikosError("Дополнение из интернета выключено.")
        }
        guard !ArticleLinks(question).forbidsInternet else {
            throw NoikosError("Дополнение из интернета запрещено в этом сообщении.")
        }
        guard call.arguments["offset"] == nil else {
            throw NoikosError("Смещение относится к сохранённой копии. Для оригинала укажи только ссылку или раздел.")
        }
        return try resolveWebRead(call, question: question, allowedURLs: allowedURLs, search: config)
    }

    func execute(_ call: ToolCall, question: String? = nil, savedReadURLs: Set<URL> = [],
                 contextLimit: Int = 4096, toolResultBytes: Int? = nil, freshReadApproved: Bool = false,
                 search: ChatSearchSettings? = nil, manualServerIDs: Set<UUID>? = nil,
                 kiwixArchiveIDs: Set<UUID>? = nil, documentScope: [String: Data]? = nil,
                 allowedNames: Set<String>? = nil, mcpEnabled: Bool? = nil,
                 onPhoto: ((FileEvidence) -> Void)? = nil) async throws -> String {
        let config = search ?? chatSearchSettings
        let menu = specs(search: config, manualServerIDs: manualServerIDs,
                         kiwixArchiveIDs: kiwixArchiveIDs, documentScope: documentScope,
                         allowedNames: allowedNames, mcpEnabled: mcpEnabled)
        guard menu.contains(where: { $0.name == call.name }) else {
            throw NoikosError("Инструмент недоступен.")
        }
        let args = call.arguments
        func required(_ name: String) throws -> String {
            try Self.requiredText(args[name], field: name)
        }
        switch call.name {
        case "web_read":
            let provider = config.provider
            let question = question ?? ""
            let freshURL = try freshWebReadURL(call, question: question, allowedURLs: savedReadURLs, search: config,
                                               webAllowed: allowedNames?.contains("web_read"))
            guard freshURL == nil || freshReadApproved else {
                throw NoikosError("Для загрузки оригинала нужно подтверждение.")
            }
            let url = try freshURL ?? resolveWebRead(call, question: question, allowedURLs: savedReadURLs, search: config)
            let local = provider == .noikos && freshURL == nil
            let page = try await local ? PublicTools.savedPage(url, database: searchDatabase) : webRead(url)
            try Task.checkCancellation()
            guard allowedNames?.contains("web_read") ?? webEnabled, search != nil || webSearchProvider == provider,
                  freshURL == nil || noikosAllowsFreshRead else {
                throw NoikosError("Настройки поиска изменились.")
            }
            if provider == .noikos {
                return try page.focusedEvidence(bytes: WebArticle.savedBudget(contextLimit),
                                                question: ArticleLinks(question).request, section: args["section"] as? String,
                                                offset: args["offset"] as? Int, fresh: freshURL != nil)
            }
            return try page.evidence(bytes: WebArticle.budget(contextLimit) - 480)
        case "web_search":
            let query = try required("query")
            guard ArticleLinks(query).urls.isEmpty else {
                throw NoikosError("Для страницы по ссылке используй web_read. В поиск передавай только ключевые слова.")
            }
            let provider = config.provider
            guard provider == .noikos || !ArticleLinks(question ?? "").forbidsInternet else {
                throw NoikosError("Поиск в интернете запрещён в этом сообщении.")
            }
            if (provider == .langSearch && !hasLangSearchKey) || (provider == .brave && !hasBraveKey) {
                throw NoikosError("Сохраните ключ \(provider.rawValue) в настройках веб-поиска.")
            }
            do {
                let result = try await provider == .noikos
                    ? PublicTools.search(query, provider: provider, preferRussianDomains: false, database: searchDatabase)
                    : webSearch(query, provider, config.preferRussianDomains)
                try Task.checkCancellation()
                guard allowedNames?.contains("web_search") ?? webEnabled, search != nil || webSearchProvider == provider else { throw NoikosError("Настройки поиска изменились.") }
                return result
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                throw WebUnavailable(errorDescription: error.localizedDescription)
            }
        case "fact_search":
            let query = (args["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return try toolJSON(matchingFacts(query)
                .map { ["id": $0.id.uuidString, "text": $0.text] })
        case "fact_add":
            let fact = try saveFact(id: nil, text: required("text"))
            return try toolJSON(["id": fact.id.uuidString, "text": fact.text])
        case "fact_update":
            let fact = try saveFact(id: factID(required("id")), text: required("text"))
            return try toolJSON(["id": fact.id.uuidString, "text": fact.text])
        case "fact_delete":
            try deleteFact(factID(required("id")))
            return try toolJSON(["deleted": true])
        case "kiwix_search":
            let result = try await kiwix.search(required("query"), question: question, section: args["section"] as? String,
                                                scope: kiwixArchiveIDs)
            guard allowedNames?.contains("kiwix_search") ?? kiwixEnabled else { throw NoikosError("Поиск по Kiwix выключен.") }
            return String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
        case "library_list", "library_read", "library_search":
            let result = try await documents.execute(name: call.name, path: args["path"] as? String ?? "",
                                                     query: call.name == "library_search" ? required("query") : question ?? "",
                                                     offset: args["offset"] as? Int ?? 0, cursor: args["cursor"] as? String ?? "",
                                                     resultBytes: toolResultBytes ?? max(450, contextLimit / 2), scope: documentScope, onPhoto: onPhoto)
            guard allowedNames?.contains("library_search") ?? libraryEnabled else { throw NoikosError("Поиск по документам выключен.") }
            return result
        case "mcp_list", "mcp_call":
            let name = try required("server")
            let endpoint = try mcpEndpoint(name, manualServerIDs: manualServerIDs)
            if call.name == "mcp_list" {
                return try await MCPHTTP.list(url: endpoint.url, token: endpoint.token)
            }
            guard let arguments = args["arguments"] as? [String: Any] else {
                throw NoikosError("Передайте arguments как JSON-объект.")
            }
            let response = try await skillMCPCall(endpoint.url, endpoint.token, required("tool"), arguments)
            // Return the complete payload for generic tools, after the same application-level
            // error check as a command declared by a skill.
            _ = try SkillToolOutput.mcp(response)
            return response
        default:
            throw NoikosError("Неизвестный инструмент.")
        }
    }

    private func matchingFacts(_ query: String) -> [PersonalFact] {
        guard !query.isEmpty else { return facts }
        let phraseMatches = facts.filter { $0.text.localizedStandardContains(query) }
        guard phraseMatches.isEmpty else { return phraseMatches }

        let words = Self.factWords(query)
        guard words.count > 1 else { return [] }
        return facts.filter { words.isSubset(of: Self.factWords($0.text)) }
    }

    private static func factWords(_ text: String) -> Set<String> {
        let normalized = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                      locale: .current)
        return Set(normalized.split { !$0.isLetter && !$0.isNumber }.map(String.init))
    }

    @discardableResult
    func saveFact(id: UUID?, text: String) throws -> PersonalFact {
        let text = try Self.requiredText(text, field: "текст")
        guard text.count <= 400 else { throw NoikosError("Факт должен быть не длиннее 400 символов.") }
        if let id {
            guard let index = facts.firstIndex(where: { $0.id == id }) else {
                throw NoikosError("Факт не найден.")
            }
            let fact = PersonalFact(id: id, text: text)
            var changed = facts
            changed.remove(at: index)
            changed.insert(fact, at: 0)
            try persistFacts(changed)
            return fact
        }
        if let duplicate = facts.first(where: { $0.text.localizedCaseInsensitiveCompare(text) == .orderedSame }) {
            return duplicate
        }
        let fact = PersonalFact(text: text)
        try persistFacts(Array(([fact] + facts).prefix(Self.factLimit)))
        return fact
    }

    func deleteFact(_ id: UUID) throws {
        guard facts.contains(where: { $0.id == id }) else { throw NoikosError("Факт не найден.") }
        try persistFacts(facts.filter { $0.id != id })
    }

    // A settings editor can stay open while a USB transfer updates this fact.
    func checkFact(_ original: PersonalFact?) throws {
        if let original, !facts.contains(original) {
            throw NoikosError("Факт изменился. Откройте его заново, чтобы увидеть новую версию.")
        }
    }

    func synchronizedFacts() throws -> [PersonalFact] {
        if let stored = defaults.data(forKey: "tools.facts"),
           (try? JSONDecoder().decode([PersonalFact].self, from: stored)) != facts {
            throw NoikosError("Память изменилась или не открылась. Перезапустите Noikos и повторите обмен.")
        }
        return facts
    }

    // One write for the whole merge. Never evict older entries to make room.
    func applySynchronizedFacts(_ incoming: [PersonalFact]) throws {
        guard incoming.count <= Self.factLimit else {
            throw NoikosError("Вместе больше \(Self.factLimit) фактов. Освободите место в памяти и повторите обмен.")
        }
        guard Set(incoming.map(\.id)).count == incoming.count,
              incoming.allSatisfy({ (1...400).contains($0.text.count) && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              facts.allSatisfy({ old in incoming.contains { $0.id == old.id || $0.text.localizedCaseInsensitiveCompare(old.text) == .orderedSame } }) else {
            throw NoikosError("Не удалось объединить факты без потерь.")
        }
        if incoming != facts { try persistFacts(incoming) }
    }

    private func persistFacts(_ changes: [PersonalFact]) throws {
        defaults.set(try JSONEncoder().encode(changes), forKey: "tools.facts")
        facts = changes
    }

    private func factID(_ text: String) throws -> UUID {
        guard let id = UUID(uuidString: text) else { throw NoikosError("Факт не найден.") }
        return id
    }

    func setLangSearchKey(_ key: String) throws {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        try ToolSecrets.set(value.isEmpty ? nil : value, account: "langsearch")
        hasLangSearchKey = !value.isEmpty
    }

    func setBraveKey(_ key: String) throws {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        try ToolSecrets.set(value.isEmpty ? nil : value, account: "brave")
        hasBraveKey = !value.isEmpty
    }

    func registerSkillServers(_ servers: [SkillServer]) {
        registeredSkillServers = servers.filter { validMCPEndpoint($0.url) }
    }

    func setSkillServers(_ servers: [SkillServer], generic: [SkillServer]? = nil) {
        let active = servers.filter { validMCPEndpoint($0.url) }
        genericSkillServers = Set(generic ?? active).intersection(active)
        skillServers = active
    }

    func isApproved(_ server: SkillServer) -> Bool {
        approvedSkillURLs.contains(server.url.absoluteString)
    }

    func setApproval(_ approved: Bool, for server: SkillServer) {
        if approved {
            approvedSkillURLs.insert(server.url.absoluteString)
        } else {
            approvedSkillURLs.remove(server.url.absoluteString)
        }
        defaults.set(approvedSkillURLs.sorted(), forKey: "tools.mcp.approved")
    }

    func addServer(name: String, address: String, token: String) throws {
        let name = try Self.requiredText(name, field: "имя")
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)), validMCPEndpoint(url) else {
            throw NoikosError("Укажите полный HTTPS-адрес MCP.")
        }
        guard !manualServers.contains(where: { $0.name == name }),
              !registeredSkillServers.contains(where: { $0.name == name }) else {
            throw NoikosError("Сервер с таким именем уже есть.")
        }
        let server = ManualMCPServer(name: name, url: url)
        let updated = manualServers + [server]
        let encoded = try JSONEncoder().encode(updated)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        try ToolSecrets.set(token.isEmpty ? nil : token, account: server.secretAccount)
        defaults.set(encoded, forKey: "tools.mcp.servers")
        manualServers = updated
    }

    func removeServer(_ server: ManualMCPServer) throws {
        let updated = manualServers.filter { $0.id != server.id }
        let encoded = try JSONEncoder().encode(updated)
        try ToolSecrets.set(nil, account: server.secretAccount)
        defaults.set(encoded, forKey: "tools.mcp.servers")
        manualServers = updated
    }

    private func genericMCPRoute(_ name: String, manualServerIDs: Set<UUID>? = nil) -> (url: URL, secretAccount: String)? {
        let manual = manualServers.filter {
            $0.name == name && validMCPEndpoint($0.url) && (manualServerIDs?.contains($0.id) ?? true)
        }
        let skills = Set(skillServers.filter { $0.name == name })
        guard manual.count + skills.count == 1 else { return nil }
        if let server = manual.first { return (server.url, server.secretAccount) }
        guard let server = skills.first, genericSkillServers.contains(server), isApproved(server) else { return nil }
        return (server.url, skillSecretAccount(server.url))
    }

    private func mcpEndpoint(_ name: String, manualServerIDs: Set<UUID>? = nil) throws -> (url: URL, token: String?) {
        guard let route = genericMCPRoute(name, manualServerIDs: manualServerIDs) else {
            throw NoikosError("Сервер недоступен. Проверьте разрешение и уникальность имени сервера в настройках.")
        }
        return (route.url, ToolSecrets.get(route.secretAccount))
    }

    func callSkillMCP(_ server: SkillServer, tool: String, arguments: [String: Any], enabled: Bool? = nil) async throws -> String {
        guard mcpEnabled, enabled != false, skillServers.contains(server), isApproved(server) else {
            throw NoikosError("Сервер навыка недоступен. Проверьте разрешение на подключение.")
        }
        try Task.checkCancellation()
        return try await skillMCPCall(server.url, ToolSecrets.get(skillSecretAccount(server.url)), tool, arguments)
    }

    func setSkillBearer(_ bearer: String, for server: SkillServer) throws {
        let value = bearer.trimmingCharacters(in: .whitespacesAndNewlines)
        try ToolSecrets.set(value.isEmpty ? nil : value, account: skillSecretAccount(server.url))
    }

    private func skillSecretAccount(_ url: URL) -> String { "mcp.skill." + url.absoluteString }

    private static func requiredText(_ value: Any?, field: String) throws -> String {
        let text = (value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw NoikosError("Заполните поле «\(field)».") }
        return text
    }
}
#endif

func toolJSON(_ value: Any) throws -> String {
    let data = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
    return String(decoding: data, as: UTF8.self)
}
