import Foundation

extension StudioRecord {
    // Older iPhone exports did not record the last round's empty tool menu.
    func reachedLegacyLimit(before index: Int) -> Bool {
        let answer = messages[index]
        guard phone != nil, answer.availableTools == nil,
              answer.generation == nil, answer.guidance == nil else { return false }
        var rounds = 0, calls = 0
        for message in messages[..<index].reversed() {
            if message.role == .user { break }
            if !message.calls.isEmpty {
                rounds += 1
                calls += message.calls.count
            }
        }
        return rounds >= 8 || calls >= 12
    }

    /// The phone renders a separate system instruction for each generation.
    /// Keep it out of the editable chat and the next-token targets.
    func promptMessages(before index: Int, visible: [ToolSpec]) -> [StudioMessage] {
        let ordered = inferenceOrder
        let step = ordered[index].generation
        let prefix = Array(ordered[..<index])
        guard phone != nil || ordered[index].guidance != nil || step != nil else { return prefix }
        let rule = ordered[index].guidance ?? ChatGuidance(atLimit: reachedLegacyLimit(before: index))
        let instruction = rule.instruction(tools: visible, prefix: StudioToolCatalog.systemPrefix(step?.systemSkills))
        var result = [prefix.first?.role == .system ? prefix[0] : StudioMessage(role: .system, text: instruction)]
        let users = prefix.indices.filter { prefix[$0].role == .user }
        guard let latest = users.last else { return result }

        // The last request retains *all* evidence, even when the final menu
        // is empty. Previous exchanges have per-request discovery and budgets.
        let prior = users.dropLast()
        let count = min(prior.count, max(0, step?.historyCount ?? prior.count))
        var history = [[StudioMessage]]()
        for i in prior.indices.reversed() {
            guard history.count < count else { break }
            let exchange = prefix[users[i]..<users[i + 1]]
            if let replay = Self.replay(exchange, step: step, depth: prior.count - i, tools: !visible.isEmpty) {
                history.append(replay)
            }
        }
        result += history.reversed().joined()
        result += prefix[latest...]
        return result
    }

    private static func replay(_ exchange: ArraySlice<StudioMessage>, step: ChatGeneration?,
                               depth: Int, tools: Bool) -> [StudioMessage]? {
        guard let question = exchange.first, var answer = exchange.last,
              answer.role == .assistant, answer.calls.isEmpty else { return Array(exchange) }
        let source = Array(exchange.dropFirst().dropLast())
        // Leave malformed edits visible to validation instead of dropping bad calls.
        guard let turns = try? source.map({ try $0.turn() }) else { return Array(exchange) }
        let calls = source.flatMap(\.calls)
        var liveID: String?
        if depth == step?.liveCardDepth {
            let activations = calls.filter { $0.name == ToolSpec.activationName }
            if let index = step?.liveActivationIndex {
                if activations.indices.contains(index) { liveID = activations[index].id }
            } else {
                liveID = activations.last?.id
            }
        }
        let completed = tools ? HistoryReplay.completed(turns, liveActivation: liveID,
            keepListing: liveID != nil && step?.keepCardCatalog == true) : []
        let cards = source.compactMap { result -> String? in
            guard let fallback = result.cardFallback,
                  let call = calls.first(where: { $0.id == result.resultFor }) else { return nil }
            return fallback.text(call: call, result: result.text)
        }
        guard let history = HistoryReplay(question: question.text, answer: answer.text,
            cardText: cards.joined(separator: "\n"), hasCard: answer.generation?.source == .automatic,
            completed: completed, briefTools: depth > (step?.briefBeforeDepth ?? Int.max),
            briefSearch: depth > (step?.briefSearchBeforeDepth ?? Int.max),
            limit: step?.contextLimit ?? 4096) else { return nil }

        var messages = [question]
        for item in history.steps {
            var message = source[item.index]
            message.text = item.turn.text
            if !message.calls.isEmpty {
                let retained = Set(item.turn.calls.map(\.id))
                message.calls.removeAll { !retained.contains($0.id) }
            }
            messages.append(message)
        }
        answer.text = history.text
        messages.append(answer)
        return messages
    }
}
