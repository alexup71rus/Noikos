import Foundation

/// A past exchange after filtering and compaction. The current request always
/// uses its own evidence. Keep source indices for Studio's editable messages.
struct HistoryReplay {
    struct Step {
        let index: Int
        var turn: Turn
    }

    let text: String
    let steps: [Step]

    init?(question: String, answer: String, cardText: String, hasCard: Bool, completed: [Step],
          briefTools: Bool, briefSearch: Bool, limit: Int) {
        let content = [completed.isEmpty ? cardText : "", answer].filter { !$0.isEmpty }.joined(separator: "\n")
        guard !content.isEmpty || !completed.isEmpty else { return nil }
        text = content.isEmpty ? (hasCard ? "Карточка показана." : "Вызов инструмента завершён.") : content
        guard !completed.isEmpty else {
            steps = []
            return
        }

        let turns = completed.map(\.turn)
        let budget = ChatReplay.resultBudget(count: turns.count(where: { $0.role == "tool" }), brief: briefTools)
        let search = ContextMemory.searchCallIDs(turns)
        let calls = Dictionary(turns.flatMap(\.calls).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        steps = completed.map { step in
            guard let id = step.turn.callID else { return step }
            var previous = step
            if search.contains(id) {
                if briefSearch {
                    previous.turn.text = ContextMemory.searchResultForHistory(step.turn.text, limit: limit)
                }
            } else {
                previous.turn.text = ContextMemory.toolResultForHistory(step.turn.text, call: calls[id],
                                                                        bytes: budget, question: question)
            }
            return previous
        }
    }

    static func completed(_ turns: [Turn], liveActivation: String? = nil, keepListing: Bool = false,
                          retaining ids: Set<String>? = nil) -> [Step] {
        var index = 0
        var result: [Step] = []
        while index < turns.count {
            let callIndex = index
            let turn = turns[index]
            index += 1
            guard turn.role == "assistant", !turn.calls.isEmpty else { continue }
            let counts = Dictionary(grouping: turn.calls, by: \.id).mapValues(\.count)
            var responses: [String: Step] = [:]
            while index < turns.count, turns[index].role == "tool" {
                let response = turns[index]
                index += 1
                guard let id = response.callID, !id.isEmpty, counts[id] == 1, responses[id] == nil else { continue }
                let tool = Turn(role: "tool", text: response.text, callID: id, introducedTools: response.introducedTools)
                responses[id] = Step(index: index - 1, turn: tool)
            }
            // Removing the discovery result before an active Responses card
            // would change the prefix before its additional_tools declaration.
            // Discard both when the renderer expires, keeping actual results.
            let calls = turn.calls.filter {
                !ToolSpec.workspaceActions.contains($0.name) && responses[$0.id] != nil && (ids?.contains($0.id) ?? true) &&
                    ChatReplay.retains($0.name, live: $0.id == liveActivation, keepListing: keepListing)
            }
            guard !calls.isEmpty else { continue }
            // The chat row already contains any visible preamble.
            result.append(Step(index: callIndex, turn: Turn(role: "assistant", text: "", calls: calls)))
            // Some local templates pair parallel results by order. Stored
            // results still use the call ID as the source of truth.
            result += calls.compactMap { responses[$0.id] }
        }
        return result
    }
}

extension ContextMemory {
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
            if let call, let document = try? LibraryResult.compactResult(object, call: call, resultBytes: bytes, question: question) {
                return document.utf8.count < text.utf8.count ? document : text
            }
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
