import Foundation
import CryptoKit

struct GenerationSettings: Codable, Equatable, Sendable {
    static let windows = [3072, 4096, 6144, 8192, 10240, 12288, 14336, 16384]
    var contextLimit = 4096
    var autoCompact = true
    var temperature: Float?
    var thinking = false
    var effort = RemoteProfile.Reasoning.automatic

    func effectiveLimit(_ model: ModelCapabilities) -> Int {
        min(model.maxContext ?? 16384, max(3072, min(16384, contextLimit)))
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

// A per-request snapshot. Settings may be edited while generation is running.
struct GenerationRequest {
    let model: ModelFile?
    var remote: RemoteProfile?
    let settings: GenerationSettings
    let capabilities: ModelCapabilities
    let weight: URL?
    let projector: URL?
    var adapter: LocalAdapter? = nil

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
                         contextLimit: Int = 4096) -> [(Int, Turn)] {
        var result: [(Int, Turn)] = []
        let loader = replayTools ? activeCardLoader(in: items, skills: activeSkills) : nil
        for i in stride(from: start, to: items.count - 2, by: 2) {
            let question = items[i], answer = items[i + 1]
            guard question.user, !answer.user, question.unavailable != true, answer.unavailable != true else { continue }
            let interrupted = answer.interruption != nil
            let failed = interrupted || answer.problem != nil || answer.failedToolResponse
            guard interrupted || !question.context.isEmpty || !question.attachments.isEmpty else { continue }
            let writes = failed ? answer.completedWriteIDs : []
            var retainedIDs: Set<String>?
            if failed {
                // Never re-send private lookups, attachments or an unapproved proposal
                // from an interrupted request. Keep receipts for confirmed writes.
                var ids = writes
                if !interrupted && (!answer.sources.isEmpty || !answer.references.isEmpty) {
                    ids.formUnion(Self.searchCallIDs(answer.toolTurns))
                }
                retainedIDs = ids
            }
            let liveID = loader == i + 1 ? answer.recentCard?.callID : nil
            let toolTurns = replayTools ? Self.completedToolTurns(answer.toolTurns, liveActivation: liveID,
                                                                   keepListing: preserveCardCatalog && liveID != nil,
                                                                   retaining: retainedIDs) : []
            // Render arguments and service results are already present in the
            // native tool turns. Preserve the text fallback for text-only turns.
            let cards = toolTurns.isEmpty ? answer.context : ""
            var text: String
            if failed {
                let hasWrite = !writes.isEmpty
                var notes: [String] = []
                if hasWrite { notes.append("Подтверждённые действия уже выполнены. Не повторяй их.") }
                if answer.hasUnconfirmedWrite { notes.append(ToolActivity.unknownResult + " Не повторяй действие автоматически.") }
                if !hasWrite && !toolTurns.isEmpty { notes.append("Результаты поиска получены. Ответ не завершён.") }
                if let reason = answer.interruption, let notice = reason.continuationNotice,
                   i == items.count - 4 || reason == .outputLimit || !notes.isEmpty {
                    if reason == .outputLimit, !answer.text.isEmpty {
                        notes.append(Self.responseTail(answer.text, bytes: max(512, contextLimit / 2)))
                    }
                    notes.append(notice)
                }
                guard !notes.isEmpty else { continue }
                text = notes.joined(separator: "\n")
            } else {
                text = [cards, answer.text].filter { !$0.isEmpty }.joined(separator: "\n")
            }
            guard !text.isEmpty || !toolTurns.isEmpty else { continue }
            if text.isEmpty {
                text = answer.artifacts.isEmpty ? "Вызов инструмента завершён." : "Карточка показана."
            }
            if failed {
                let request = answer.interruption == .approvalNotGranted ? "Ранее подтверждённые действия" : question.text
                result.append((i, Turn(role: "user", text: request, sentAt: question.createdAt, utcOffset: question.utcOffset)))
            } else {
                result.append((i, question.turn(vision: vision)))
            }
            let count = toolTurns.count(where: { $0.role == "tool" })
            let briefTools = briefResults || i < (briefToolsBefore ?? 0)
            let briefSearch = briefSearchResults || i < (briefSearchBefore ?? 0)
            let bytesPerResult = ChatReplay.resultBudget(count: count, brief: briefTools)
            let searchIDs = Self.searchCallIDs(toolTurns)
            let calls = Dictionary(toolTurns.flatMap(\.calls).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            result += toolTurns.map { turn in
                var previous = turn
                if turn.role == "tool" {
                    if let id = turn.callID, searchIDs.contains(id) {
                        if briefSearch {
                            previous.text = Self.searchResultForHistory(turn.text, limit: contextLimit)
                        }
                    } else {
                        previous.text = Self.toolResultForHistory(turn.text, call: turn.callID.flatMap { calls[$0] },
                                                                  bytes: bytesPerResult, question: question.text)
                    }
                }
                return (i + 1, previous)
            }
            result.append((i + 1, Turn(role: "assistant", text: text)))
        }
        return result
    }

    // Consecutive refinements call the renderer directly. Keep its original
    // declaration at the loader until the card expires or history is compacted.
    private func activeCardLoader(in items: [ChatItem], skills: Set<String>) -> Int? {
        let last = items.count - 3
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

    static func toolFreeContinuation(question: String, partial: String, instruction: String, limit: Int) -> [Turn] {
        let request = excerpt(question, bytes: max(256, limit / 4))
        let tail = responseTail(partial, bytes: max(512, limit))
        return [Turn(role: "user", text: request), Turn(role: "assistant", text: tail),
                Turn(role: "user", text: instruction)]
    }

    private static func responseTail(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        let suffix = text.utf8.suffix(bytes).drop(while: { $0 & 0xC0 == 0x80 })
        return "…" + String(decoding: suffix, as: UTF8.self)
    }

    private static func completedToolTurns(_ turns: [Turn], liveActivation: String?, keepListing: Bool,
                                           retaining ids: Set<String>?) -> [Turn] {
        var index = 0
        var result: [Turn] = []
        while index < turns.count {
            let turn = turns[index]
            index += 1
            guard turn.role == "assistant", !turn.calls.isEmpty else { continue }
            let counts = Dictionary(grouping: turn.calls, by: \.id).mapValues(\.count)
            var responses: [String: Turn] = [:]
            while index < turns.count, turns[index].role == "tool" {
                let response = turns[index]
                index += 1
                guard let id = response.callID, !id.isEmpty, counts[id] == 1, responses[id] == nil else { continue }
                responses[id] = Turn(role: "tool", text: response.text, callID: id, introducedTools: response.introducedTools)
            }
            // Removing the discovery result before an active Responses card
            // would change the prefix before its additional_tools declaration.
            // Discard both when the renderer expires, keeping actual results.
            let calls = turn.calls.filter {
                responses[$0.id] != nil && (ids?.contains($0.id) ?? true) &&
                    ChatReplay.retains($0.name, live: $0.id == liveActivation, keepListing: keepListing)
            }
            guard !calls.isEmpty else { continue }
            // The chat row already contains any visible preamble.
            result.append(Turn(role: "assistant", text: "", calls: calls))
            // Some local templates pair parallel results by order. Stored
            // results still use the call ID as the source of truth.
            result += calls.compactMap { responses[$0.id] }
        }
        return result
    }

    static func searchResult(_ evidence: SearchEvidence, limit: Int, preceding: [Turn] = [],
                             readingPage: Bool = false) -> String {
        var result = SearchExcerpt(evidence)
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
        result.sources = Array(sources.prefix(evidence.pages.isEmpty ? 3 : 5))
        if hasSources && result.sources.isEmpty { result.notes.append("Эти источники уже приведены выше.") }
        return result.render(bytes: readingPage ? WebArticle.budget(limit) : max(1200, limit * 3 / 4))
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

    static func compactActiveToolResults(_ turns: inout [Turn], limit: Int, includingLatest: Bool) {
        guard let latest = turns.lastIndex(where: { !$0.calls.isEmpty }) else { return }
        let search = searchCallIDs(turns)
        let calls = Dictionary(turns.flatMap(\.calls).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let searchBytes = max(360, limit / 8)
        let otherBytes = max(450, limit / (includingLatest ? 6 : 4))
        let question = turns.last(where: { $0.role == "user" })?.text ?? ""
        for index in turns.indices where turns[index].role == "tool" && (includingLatest || index < latest) {
            let text = turns[index].text
            let result: String
            if search.contains(turns[index].callID ?? "") {
                result = compactSearchResult(text, bytes: searchBytes)
            } else {
                guard text.utf8.count > otherBytes else { continue }
                result = compactToolResult(text, call: turns[index].callID.flatMap { calls[$0] }, bytes: otherBytes,
                                           keepJSON: true, question: question)
            }
            if result.utf8.count < text.utf8.count { turns[index].text = result }
        }
    }

    static func toolResultForHistory(_ text: String, call: ToolCall?, bytes: Int, question: String = "") -> String {
        guard text.utf8.count > bytes else { return text }
        return compactToolResult(text, call: call, bytes: bytes, keepJSON: false, question: question)
    }

    private static func compactToolResult(_ text: String, call: ToolCall?, bytes: Int, keepJSON: Bool, question: String) -> String {
        let payload = try? JSONSerialization.jsonObject(with: Data(text.utf8))
        if let object = payload as? [String: Any] {
            #if !SUPERGEM_STUDIO
            if let call, let document = try? ReadOnlyLibrary.compactResult(object, call: call, resultBytes: bytes, question: question) {
                return document.utf8.count < text.utf8.count ? document : text
            }
            #endif
            if call?.name == "mcp_call" || call?.name == "mcp_list" {
                if let result = compactMCPResult(object, bytes: bytes) { return result }
                if object["isError"] as? Bool == true { return text }
            }
            if keepJSON && (object["error"] != nil || object["excerpt"] != nil) { return text }
        }
        guard keepJSON, payload != nil else { return excerpt(text, bytes: max(0, bytes - (keepJSON ? 3 : 0))) }
        return encodeToolResult(["excerpt": excerpt(text, bytes: bytes / 2), "truncated": true]) ?? text
    }

    private static func compactMCPResult(_ object: [String: Any], bytes: Int) -> String? {
        // A server can duplicate its structured result in a text block for
        // older clients. Keep the structured values before considering text.
        var result: [String: Any] = ["truncated": true]
        if let isError = object["isError"] { result["isError"] = isError }
        if let structured = object["structuredContent"] {
            var candidate = result
            candidate["structuredContent"] = structured
            if let encoded = encodeToolResult(candidate), encoded.utf8.count <= bytes { return encoded }
            if let fields = structured as? [String: Any] {
                var retained: [String: Any] = [:]
                for key in fields.keys.sorted().prefix(128) {
                    var fieldsToKeep = retained
                    fieldsToKeep[key] = fields[key]
                    candidate["structuredContent"] = fieldsToKeep
                    if let encoded = encodeToolResult(candidate), encoded.utf8.count <= bytes { retained = fieldsToKeep }
                }
                if !retained.isEmpty {
                    result["structuredContent"] = retained
                    return encodeToolResult(result)
                }
            }
        }
        for key in ["content", "tools"] {
            guard let entries = object[key] as? [[String: Any]] else { continue }
            var kept: [[String: Any]] = []
            for entry in entries.prefix(128) {
                var candidate = result
                candidate[key] = kept + [entry]
                if let encoded = encodeToolResult(candidate), encoded.utf8.count <= bytes {
                    kept.append(entry)
                } else if key == "tools", let name = entry["name"] as? String {
                    let compact = ["name": name]
                    candidate[key] = kept + [compact]
                    guard let encoded = encodeToolResult(candidate), encoded.utf8.count <= bytes else { break }
                    kept.append(compact)
                } else if kept.isEmpty, let text = entry["text"] as? String {
                    var excerpted = entry
                    excerpted["text"] = excerpt(text, bytes: max(0, bytes / 3))
                    candidate[key] = [excerpted]
                    if let encoded = encodeToolResult(candidate), encoded.utf8.count <= bytes { return encoded }
                }
            }
            if !kept.isEmpty {
                result[key] = kept
                return encodeToolResult(result)
            }
        }
        return nil
    }

    private static func encodeToolResult(_ result: [String: Any]) -> String? {
        (try? JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes]))
            .map { String(decoding: $0, as: UTF8.self) }
    }
}

private extension ContextMemory.SearchExcerpt {
    init(_ evidence: SearchEvidence) {
        provider = Self.label(evidence.provider, bytes: 100)
        // Keep the UI's page numbers even when a previous call already
        // supplied a particular page. Adjacent rows share one passage.
        for (index, page) in evidence.pages.enumerated() {
            let title = Self.label(page.title, bytes: 144)
            let address = Self.address(page.url)
            let date = page.published.map { " · " + Self.label($0, bytes: 40) } ?? ""
            // Providers sometimes prepend the same title to the extract.
            let facts = Self.facts(page.snippet ?? "").filter { Self.normalized($0) != Self.normalized(title) }
            sources.append(Source(id: Self.webID(address),
                                  heading: "[\(index + 1)] \(title)\n\(address)\(date)",
                                  facts: facts, host: page.url.host?.lowercased()))
        }
        for article in evidence.articles {
            let name = Self.label(article.title, bytes: 144)
            let archive = Self.label(article.archive, bytes: 100)
            sources.append(Source(id: "kiwix:\(archive)\n\(name)", heading: "Статья: \(name)\nАрхив: \(archive)",
                                  facts: Self.facts(article.text)))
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
        if address.utf8.count <= 240 { return address }
        let hash = SHA256.hash(data: Data(address.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        return label(url.host ?? "", bytes: 120) + "#" + hash
    }
}

extension ChatItem {
    func turn(vision: Bool) -> Turn {
        // A photo pinned to the QR scanner stays out of inference, including
        // historical replay after switching to a remote or vision model.
        let files = localQR == true ? attachments.filter { !$0.isPhoto } : attachments
        let data = files.compactMap { $0.inferenceText(vision: vision) }.joined()
        return Turn(role: user ? "user" : "assistant", text: text + data, images: vision ? files.compactMap(\.availableJPEG) : [],
                    sentAt: user ? createdAt : nil, utcOffset: user ? utcOffset : nil)
    }
}
