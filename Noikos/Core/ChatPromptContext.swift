import Foundation

/// State for one model step. Compute the history and its budget before opening
/// stored images. A tool call can change both the menu and the space available.
struct ChatPromptContext {
    let vision: Bool
    let replayTools: Bool
    let skills: Set<String>
    let preserveCatalog: Bool
    let autoCompact: Bool
    var window: Int
    var allowSoftLimit = true
    var includeRecap = true
    var includeInterruption = true

    func history(_ items: [ChatItem], for memory: ContextMemory) -> [(Int, Turn)] {
        let turns = memory.historicalTurns(items, vision: vision,
                                           replayTools: replayTools, activeSkills: skills,
                                           preserveCardCatalog: preserveCatalog, contextLimit: window)
        return includeInterruption ? turns : turns.filter {
            items[$0.0 | 1].interruption?.continuationNotice == nil
        }
    }

    func prompt(system: String, history: [(Int, Turn)], current: [Turn], tools: [ToolSpec],
                memory: ContextMemory) -> [Turn] {
        memory.prompt(system: system, history: history, current: current, includeRecap: includeRecap,
                      remindTools: !tools.isEmpty)
    }

    // An empty result means the next attempt can use the reduced prompt directly.
    // Otherwise the session must summarize these complete exchanges before retrying.
    mutating func makeRoom(items: [ChatItem], system: String, previous: [(Int, Turn)], prompt: [Turn],
                           current: inout [Turn], tools: [ToolSpec], candidate: inout ContextMemory,
                           measurement: ContextUsage?, earlyLimit: Bool) throws -> [(Int, Turn)] {
        let currentRow = items.count - 2
        let exchanges = previous.count(where: { $0.1.role == "user" })
        let tooLong = NoikosError("Запрос не помещается в контекст. Сократите вложение или повторите запрос в новом чате с большим окном.")
        guard autoCompact else {
            if previous.isEmpty && candidate.summary.isEmpty { throw tooLong }
            throw NoikosError("Контекст заполнен. Повторите запрос в новом чате с автосжатием или большим окном.")
        }

        let estimated = ContextMemory.estimatedTokens(prompt, tools: tools)
        let measured = measurement ?? ContextUsage(tokens: max(estimated, window - min(384, window / 4) + 1),
                                                   limit: window)
        window = measured.limit
        let softOnly = earlyLimit && measured.tokens > measured.softInputLimit &&
            measured.tokens <= measured.hardInputLimit
        let occupancy = softOnly ? measured.tokens : max(measured.tokens, measured.hardInputLimit + 1)
        // Convert the measured deficit to the units used by the
        // cheap per-exchange estimate. Only the engine decides if it fits.
        let target = tools.isEmpty ? window * 3 / 4 : window * 2 / 3
        let saving = (occupancy - target) * estimated / occupancy + 1

        let searchIDs = ContextMemory.searchCallIDs(previous.map(\.1))
        if !searchIDs.isEmpty { candidate.briefSearchBefore = currentRow }
        if previous.contains(where: { $0.1.role == "tool" && !searchIDs.contains($0.1.callID ?? "") }) {
            candidate.briefToolsBefore = currentRow
        }
        ContextMemory.compactActiveToolResults(&current, limit: window, includingLatest: false)
        let shorter = history(items, for: candidate)
        let compactPrompt = self.prompt(system: system, history: shorter, current: current, tools: tools, memory: candidate)
        let saved = estimated - ContextMemory.estimatedTokens(compactPrompt, tools: tools)
        if saved >= saving || (saved > 0 && measurement == nil) { return [] }

        // Prefer keeping two recent exchanges. Always try making
        // room from older history before dropping the latest pair.
        let protected = min(2, max(0, exchanges - 1))
        let recapCost = includeRecap && candidate.summary.isEmpty ? ContextMemory.recapBytes(limit: window) / 3 : 0
        let retired = ContextMemory.retiredPrefix(shorter, saving: saving - saved + recapCost,
                                                  keepingRecent: protected)
        if !retired.isEmpty, protected > 0 {
            return retired
        }

        if saved > 0 { return [] }
        if softOnly {
            allowSoftLimit = false
            return []
        }
        let beforeTools = ContextMemory.estimatedTokens(current)
        ContextMemory.compactActiveToolResults(&current, limit: window, includingLatest: true)
        if ContextMemory.estimatedTokens(current) < beforeTools { return [] }
        // Temporarily leave the recap out before dropping the last
        // completed exchange. It remains available for the next turn.
        if includeRecap, exchanges <= 1, !candidate.summary.isEmpty {
            includeRecap = false
            return []
        }
        let completed = retired.filter { items[$0.0 | 1].interruption?.continuationNotice == nil }
        if !completed.isEmpty {
            includeRecap = true
            return completed
        }
        if !retired.isEmpty {
            includeInterruption = false
            return []
        }
        throw tooLong
    }

    struct MissingPhoto: LocalizedError {
        var errorDescription: String? { "Фото недоступно. Прикрепите его заново и повторите запрос." }
    }

    static func resolvePhotos(_ turns: [Turn]) async throws -> [Turn] {
        var result = turns
        for index in turns.indices where !turns[index].pendingImages.isEmpty {
            try Task.checkCancellation()
            var images: [Data] = []
            for load in turns[index].pendingImages {
                let payload = load()
                try Task.checkCancellation()
                switch payload {
                case .jpeg(let bytes): images.append(bytes)
                case .historyFallback(let text): result[index].text += text ?? ""
                case .missing: throw MissingPhoto()
                }
            }
            result[index].images = images
            result[index].pendingImages = []
        }
        return result
    }
}
