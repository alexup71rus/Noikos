import Foundation

extension String {
    var clean: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var shortPath: String { (self as NSString).abbreviatingWithTildeInPath }
}

enum StudioJSON {
    typealias Object = [String: Any]

    static func encode(_ value: Any, pretty: Bool = false) throws -> String {
        var options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
        if pretty { options.insert(.prettyPrinted) }
        return try String(decoding: JSONSerialization.data(withJSONObject: value, options: options), as: UTF8.self)
    }

    static func object(_ text: String, field: String) throws -> Object {
        guard let value = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? Object else {
            throw NoikosError("\(field) должны быть объектом JSON в фигурных скобках.")
        }
        return value
    }

    static func validName(_ s: String) -> Bool {
        (1...128).contains(s.utf8.count) && s.utf8.allSatisfy {
            ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || [45, 46, 95].contains($0)
        }
    }
}

struct StudioTool: Codable, Hashable, Identifiable {
    var id = UUID()
    var name: String
    var summary: String
    var parameters: String
    var needsTime = false

    func spec() throws -> ToolSpec {
        guard StudioJSON.validName(name) else { throw NoikosError("Проверьте имя функции. Допустимы латинские буквы, цифры, точка, дефис и знак подчёркивания.") }
        let schema = try StudioJSON.object(parameters, field: "Параметры \(name)")
        guard schema["type"] as? String == "object", JSONSerialization.isValidJSONObject(schema) else {
            throw NoikosError("Для \(name) нужна схема параметров с типом object.")
        }
        try SkillSchema.check(schema)
        if let fields = schema["properties"] as? StudioJSON.Object, !fields.keys.allSatisfy(StudioJSON.validName) {
            throw NoikosError("Проверьте имена аргументов у \(name). Используйте латиницу, цифры, точку, дефис или подчёркивание.")
        }
        return ToolSpec(name: name, summary: summary, schema: schema, needsMessageTimes: needsTime)
    }
}

struct StudioCall: Codable, Equatable, Identifiable {
    var id = UUID().uuidString
    var name: String
    var arguments = "{}"

    func toolCall() throws -> ToolCall {
        guard StudioJSON.validName(name) else { throw NoikosError("Проверьте имя вызываемой функции.") }
        let values = try StudioJSON.object(arguments, field: "Аргументы \(name)")
        guard values.keys.allSatisfy(StudioJSON.validName) else {
            throw NoikosError("Проверьте имена аргументов функции \(name).")
        }
        return ToolCall(id: id, name: name, arguments: values)
    }
}

enum MessageRole: String, Codable, CaseIterable {
    case system, user, assistant, tool
    var caption: String {
        switch self {
        case .system: "Инструкция"
        case .user: "Запрос"
        case .assistant: "Ответ"
        case .tool: "Результат функции"
        }
    }
    var icon: String {
        switch self {
        case .system: "text.alignleft"
        case .user: "person"
        case .assistant: "sparkle"
        case .tool: "arrow.turn.down.right"
        }
    }
}

struct StudioMessage: Codable, Equatable, Identifiable {
    var id = UUID()
    var role: MessageRole
    var text = ""
    var calls: [StudioCall] = []
    var resultFor: String?
    var introduced: [String] = []
    var sentAt: Date?
    var utcOffset: Int?
    var guidance: ChatGuidance?
    // nil means the original catalog was not recorded. An empty list means
    // that the phone explicitly asked for a reply without any functions.
    var availableTools: [String]?
    var generation: ChatGeneration?
    // Only a reference to existing, editable data, never a copy of the
    // serialized UI or of another private field from the phone.
    enum CardFallback: String, Codable {
        case arguments, result, detail

        func text(call: StudioCall, result: String) -> String? {
            switch self {
            case .arguments: return try? StudioJSON.encode(call.toolCall().arguments)
            case .result: return result
            case .detail:
                guard let end = result.range(of: "» показана в чате. ") else { return nil }
                return String(result[end.upperBound...])
            }
        }
    }
    var cardFallback: CardFallback?

    func turn() throws -> Turn {
        try Turn(role: role.rawValue, text: text, calls: calls.map { try $0.toolCall() },
                 callID: resultFor, sentAt: sentAt, utcOffset: utcOffset, introducedTools: introduced.isEmpty ? nil : introduced)
    }
}

struct StudioRecord: Codable, Equatable, Identifiable {
    var id = UUID()
    var messages: [StudioMessage]
    var tools: [StudioTool] = []
    var included = true
    var created = Date()
    var origin: String?
    // Keep an incomplete model response available for repair without using it as a target.
    var rawDraft: String?
    var issue: String?
    var attempt: ChatAttempt? = nil
    var phone: PhoneOrigin?

    static func blank(tools: [StudioTool] = []) -> Self {
        Self(messages: [.init(role: .user), .init(role: .assistant)], tools: tools)
    }

    var title: String {
        let q = messages.first { $0.role == .user }?.text.clean
        if let q, !q.isEmpty { return q }
        if rawDraft != nil { return "Ответ для разбора" }
        if let name = messages.lazy.compactMap({ $0.calls.first?.name }).first { return name + "()" }
        return "Новый пример"
    }

    var detail: String {
        if let issue { return issue }
        if let last = messages.last, !last.calls.isEmpty {
            return last.calls.map { $0.name + "()" }.joined(separator: ", ")
        }
        return messages.last?.text.clean ?? ""
    }

    var callCount: Int { messages.reduce(0) { $0 + $1.calls.count } }
    var suitable: Bool {
        included && rawDraft == nil && issue == nil &&
        attempt?.failure == nil && (attempt?.review.acceptsResponse ?? true)
    }

    func checkedTools() throws -> [ToolSpec] {
        let specs = try tools.map { try $0.spec() }
        guard Set(specs.map(\.name)).count == specs.count else { throw NoikosError("Имена функций должны быть уникальными.") }
        return specs
    }

    /// Only decisions made by the model without application intervention
    /// are supervised. Keep dispatches and repairs as context for later steps.
    func isTarget(_ index: Int) -> Bool {
        let answer = messages[index]
        guard answer.role == .assistant else { return false }
        if let source = answer.generation?.source { return source == .model }
        // Older versions directly opened a single explicit article before
        // asking the model. Recognise only the exact automatic call.
        if (phone != nil || answer.guidance != nil), answer.guidance?.automaticSearch != false,
           index > 0, messages[index - 1].role == .user, answer.text.isEmpty, answer.calls.count == 1,
           let call = answer.calls.first, call.name == "web_read",
           let direct = ArticleLinks(messages[index - 1].text).direct,
           (try? call.toolCall().arguments["url"] as? String) == direct.absoluteString { return false }
        return true
    }

    var targets: [Int] { messages.indices.filter(isTarget) }

    // The target call must never decide its own availability. Even an edited
    // call needs a valid menu at this step, or a preceding loader.
    func toolNames(before index: Int) -> [String] {
        let answer = messages[index]
        let phoneRules = phone != nil || answer.guidance != nil || answer.generation != nil
        let latest = messages[..<index].lastIndex { $0.role == .user }
        let savedReader = answer.generation?.savedWebReadAllowsFresh != nil
        if phoneRules {
            if reachedLimit(before: index) { return [] }
            if !savedReader, let latest,
               messages[latest..<index].contains(where: { $0.calls.contains { $0.name == "web_read" } }) { return [] }
        }
        var names: [String]
        if let available = answer.availableTools {
            var seen = Set<String>()
            names = available.filter { seen.insert($0).inserted }
        } else {
            let end = phoneRules ? messages[index...].firstIndex { $0.role == .user } ?? messages.endIndex : messages.endIndex
            let later = Set(messages[index..<end].flatMap(\.introduced))
            names = tools.map(\.name).filter { !later.contains($0) }
        }
        if let latest, names.contains("web_read"),
           phoneRules || tools.contains(where: { $0.name == "web_read" && $0.summary == CoreToolSpecs.webRead.summary }) {
            let links = ArticleLinks(messages[latest].text, offline: savedReader)
            if links.forbidsReading || (!savedReader && links.urls.isEmpty) {
                names.removeAll { $0 == "web_read" }
            }
        }
        return names
    }

    private func permitsSavedPageReference(_ argument: String, after user: Int, before answer: Int) -> Bool {
        guard argument.hasPrefix("page-") else { return false }
        let steps = messages[(user + 1)..<answer]
        let searches = Set(steps.filter { $0.generation?.savedWebSearch == true }.flatMap(\.calls)
            .filter { $0.name == "web_search" }.map(\.id))
        return steps.contains { step in
            guard step.role == .tool, let id = step.resultFor, searches.contains(id),
                  let result = ContextMemory.SearchExcerpt(text: step.text) else { return false }
            return result.sources.contains { $0.id == "web:" + argument }
        }
    }

    func visibleTools(before index: Int, from specs: [ToolSpec]) -> [ToolSpec] {
        let byName = Dictionary(specs.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let generation = messages[index].generation
        return toolNames(before: index).compactMap { byName[$0] }.map {
            if $0.name == "mcp_list", generation?.mcpListingFromCalls == true,
               let start = messages[..<index].lastIndex(where: { $0.role == .user }) {
                let end = messages[index...].firstIndex { $0.role == .user } ?? messages.endIndex
                let calls = messages[start..<end].flatMap(\.calls).compactMap { try? $0.toolCall() }
                if let listing = ChatReplay.mcpListing(for: calls) { return listing }
            }
            return StudioToolCatalog.declaration($0, for: generation)
        }
    }

    mutating func setIntroduction(of name: String, by resultID: UUID, enabled: Bool) {
        guard let index = messages.firstIndex(where: { $0.id == resultID && $0.role == .tool }),
              messages[index].introduced.contains(name) != enabled else { return }
        if enabled { messages[index].introduced.append(name) }
        else { messages[index].introduced.removeAll { $0 == name } }
        // A menu recorded on the phone normally takes precedence over inferred
        // availability. An explicit edit must change that menu as well.
        let start = messages[..<index].lastIndex { $0.role == .user } ?? 0
        let end = messages[index...].firstIndex { $0.role == .user } ?? messages.endIndex
        for i in start..<end where messages[i].role == .assistant {
            guard var menu = messages[i].availableTools else { continue }
            if enabled && i < index { menu.removeAll { $0 == name } }
            else if !menu.contains(name) { menu.append(name) }
            messages[i].availableTools = menu
        }
    }

    // Only structural checks. The user decides whether the actual answer is good.
    func check() throws {
        guard rawDraft == nil else { throw NoikosError("Исправьте черновик до обучения.") }
        let specs = try checkedTools()
        let names = Set(specs.map(\.name))
        guard (2...256).contains(messages.count), messages.last?.role == .assistant else {
            throw NoikosError("Диалог должен завершаться ответом модели или вызовом функции.")
        }
        var pending: Set<String> = []
        var all = Set<String>()
        var used = Set<String>()
        var opened = Set<String>()
        var signatures = Set<String>()
        var rounds = 0
        var requestsJSON = false
        var previous: MessageRole?
        for (index, message) in messages.enumerated() {
            let at = "Сообщение \(index + 1)"
            guard message.role == .assistant || message.calls.isEmpty else { throw NoikosError("\(at). Вызов функции возможен только в ответе.") }
            // The phone accepts a completed card without a second, textual answer.
            let cardOnly = previous == .tool && message.role == .assistant && message.generation?.source == .automatic
            guard cardOnly || !message.text.clean.isEmpty || !message.calls.isEmpty else {
                throw NoikosError("\(at). Добавьте текст или вызов функции.")
            }
            guard message.text.utf8.count <= 1_048_576 else { throw NoikosError("\(at) слишком длинное.") }
            if !pending.isEmpty && message.role != .tool {
                throw NoikosError("\(at). Перед продолжением нужен результат каждого вызова.")
            }
            switch message.role {
            case .system:
                guard index == 0 else { throw NoikosError("Системная инструкция может быть только в начале диалога.") }
            case .user:
                guard previous == nil || previous == .system || previous == .assistant else {
                    throw NoikosError("\(at). Проверьте порядок реплик.")
                }
                requestsJSON = LocalOutput.mentionsJSON(message.text)
                if phone != nil || messages.dropFirst(index + 1).first?.availableTools != nil {
                    used.removeAll()
                    opened.removeAll()
                }
                signatures.removeAll()
                rounds = 0
            case .assistant:
                guard previous == .user || previous == .tool else {
                    throw NoikosError("\(at). Перед ответом нужен запрос или результат функции.")
                }
                let available = visibleTools(before: index, from: specs)
                if let missing = message.availableTools?.first(where: { !names.contains($0) }) {
                    throw NoikosError("\(at). Нет описания доступной функции \(missing). Проверьте меню.")
                }
                if message.calls.isEmpty, !available.isEmpty, ChatGuidance.promisesToolAction(message.text) {
                    throw NoikosError("\(at). Модель пообещала действие без вызова функции. Проверьте ответ или добавьте вызов.")
                }
                if !requestsJSON, LocalOutput.isToolJSON(message.text, tools: available) {
                    throw NoikosError("\(at). Вызов функции записан как текст. Перенесите имя и аргументы в «Вызов функции» или исправьте ответ.")
                }
                guard message.calls.count <= LocalOutput.maximumCalls else {
                    throw NoikosError("\(at). Noikos поддерживает до \(LocalOutput.maximumCalls) вызовов в одном ответе.")
                }
                if !message.calls.isEmpty { rounds += 1 }
                guard rounds <= ToolSpec.maximumRounds,
                      signatures.count + message.calls.count <= ToolSpec.maximumCallsPerRequest else {
                    throw NoikosError("\(at). На один запрос доступно до \(ToolSpec.maximumCallsPerRequest) вызовов за \(ToolSpec.maximumRounds) раундов.")
                }
                guard message.calls.filter({ $0.name == SkillCatalogSpecs.creation.name }).count <= 1 else {
                    throw NoikosError("\(at). В одном сообщении можно создать один черновик навыка.")
                }
                for call in message.calls {
                    let parsed = try call.toolCall()
                    guard !call.id.isEmpty, all.insert(call.id).inserted else { throw NoikosError("У вызовов должны быть разные идентификаторы.") }
                    guard let declared = available.first(where: { $0.name == call.name }) else {
                        if names.contains(call.name) {
                            throw NoikosError("\(at). Функция \(call.name) недоступна на этом шаге. Проверьте меню и порядок вызовов.")
                        }
                        throw NoikosError("Добавьте описание функции \(call.name) в этот пример.")
                    }
                    try SkillSchema.validate(parsed.arguments, against: declared.schema, path: call.name)
                    let savedReader = message.generation?.savedWebReadAllowsFresh != nil
                    if call.name == "web_read", (phone != nil || message.guidance != nil || savedReader || declared.summary == CoreToolSpecs.webRead.summary),
                       let user = messages[..<index].lastIndex(where: { $0.role == .user }) {
                        let address = parsed.arguments["url"] as? String ?? ""
                        let links = ArticleLinks(messages[user].text, offline: savedReader)
                        if savedReader {
                            guard !links.forbidsReading,
                                  links.urls.contains(where: { $0.absoluteString == address || ArticleLinks.reference($0) == address }) ||
                                    permitsSavedPageReference(address, after: user, before: index) else {
                                throw NoikosError("\(at). Укажите ссылку текущего запроса или ID страницы из предыдущего результата поиска.")
                            }
                            if parsed.arguments["fresh"] as? Bool == true, links.forbidsInternet {
                                throw NoikosError("\(at). Загрузка оригинала запрещена в этом запросе.")
                            }
                        } else {
                            _ = try links.resolve(address)
                        }
                    }
                    for key in declared.schema["required"] as? [String] ?? [] {
                        if let value = parsed.arguments[key] as? String, value.clean.isEmpty {
                            throw NoikosError("\(at). Заполните поле \(key) у \(call.name).")
                        }
                    }
                    let signature = try call.name + StudioJSON.encode(parsed.arguments)
                    guard signatures.insert(signature).inserted else {
                        throw NoikosError("\(at). Повторный вызов \(call.name) с теми же аргументами в ответ на один запрос.")
                    }
                    used.insert(call.name)
                    pending.insert(call.id)
                }
            case .tool:
                guard let id = message.resultFor, pending.remove(id) != nil else {
                    throw NoikosError("\(at). Выберите вызов, к которому относится результат.")
                }
                guard Set(message.introduced).isSubset(of: names) else {
                    throw NoikosError("В списке открытых функций есть имя без описания.")
                }
                for name in message.introduced {
                    guard !used.contains(name), opened.insert(name).inserted else {
                        throw NoikosError("\(at). Функция \(name) уже использована или открыта ранее.")
                    }
                }
            }
            previous = message.role
        }
    }

    mutating func refreshIssue() {
        do { try check(); issue = nil }
        catch { issue = error.localizedDescription }
    }

    /// LFM does not include call IDs in the rendered prompt. Match parallel
    /// results to their calls before rendering, preserving the original data on disk.
    var inferenceOrder: [StudioMessage] {
        var result = messages
        for (i, turn) in messages.enumerated() where turn.calls.count > 1 {
            let start = i + 1
            let end = start + turn.calls.count
            guard end <= messages.count else { continue }
            let replies = messages[start..<end]
            let ordered = turn.calls.compactMap { call in replies.first { $0.role == .tool && $0.resultFor == call.id } }
            if ordered.count == replies.count { result.replaceSubrange(start..<end, with: ordered) }
        }
        return result
    }
}
