import Foundation

struct Evaluation: Codable {
    enum Status: String, Codable { case passed, failed, error, skipped }
    struct Call: Codable {
        let name: String
        let arguments: String
        let nameMatches: Bool
        let argumentsMatch: Bool
    }

    let id: String
    let expectedTools: [String]
    var status = Status.failed
    var calls: [Call] = []
    var answer = ""
    var missing: [String] = []
    var unsupported: [String] = []
    var detail: String?
    var compressed = false
    var samples: [GenerationSample] = []
    var extraCalls: Int { max(0, calls.count - expectedTools.count) }

    init(_ dialogue: Dialogue) {
        id = dialogue.id
        expectedTools = dialogue.steps.map(\.name)
    }
}

enum EvaluationRunner {
    typealias Generate = ([Turn], [ToolSpec], Int) async throws -> Reply
    static let context = 4096
    static let answerLimit = 512

    static func prompt(_ dialogue: Dialogue, tools: [ToolSpec], remote: Bool,
                       generate: @escaping Generate) async throws -> [Turn] {
        let system = ChatGuidance(model: .init(catalogName: nil, remote: remote)).instruction(tools: tools)
        let history = dialogue.history.enumerated().map { ($0.offset, $0.element) }
        var memory = ContextMemory()
        switch dialogue.mode {
        case .ordinary: break
        case .switchModel:
            guard let reset = ContextMemory.forScopeChange(from: "previous", to: "current", itemCount: history.count)
                else { throw SuperGemError("История не была изолирована.") }
            memory = reset
        case .compress:
            let cost = ContextMemory.estimatedTokens([Turn(role: "system", text: system)] + dialogue.history +
                                                    [dialogue.current], tools: tools)
            let saving = cost - context * 4 / 5 + ContextMemory.recapBytes(limit: context) / 3
            let prefix = ContextMemory.retiredPrefix(history, saving: saving, keepingRecent: 2)
            guard cost > context, !prefix.isEmpty else { throw SuperGemError("Слишком короткий сценарий сжатия.") }
            memory = try await memory.compressed(history: prefix, limit: context, retainingRecent: false) { input in
                let limit = min(220, max(64, ContextMemory.recapBytes(limit: context) / 5))
                return try await generate(input, [], limit).text
            }
        }
        let visible = Array(history.dropFirst(memory.start))
        return memory.prompt(system: system, history: visible, current: [dialogue.current])
    }

    static func run(_ dialogue: Dialogue, remote: Bool, generate: @escaping Generate) async throws -> Evaluation {
        let tools = try dialogue.declarations()
        var turns = try await prompt(dialogue, tools: tools, remote: remote, generate: generate)
        var row = Evaluation(dialogue)
        row.compressed = dialogue.mode == .compress
        // Every successful round consumes at least one expected call. Never
        // supply a result for a wrong request or execute a model-proposed action.
        for _ in 0...dialogue.steps.count {
            try Task.checkCancellation()
            let reply = try await generate(turns, tools, answerLimit)
            row.answer = reply.text
            if reply.calls.isEmpty {
                (row.missing, row.unsupported) = try dialogue.check(reply.text)
                if row.calls.count != dialogue.steps.count {
                    row.detail = "Пропущен обязательный вызов"
                } else if row.missing.isEmpty && row.unsupported.isEmpty && !reply.text.isEmpty {
                    row.status = .passed
                }
                return row
            }
            let start = row.calls.count
            turns.append(Turn(role: "assistant", text: reply.text, calls: reply.calls,
                              reasoning: reply.reasoning, responseItems: reply.responseItems))
            for call in reply.calls {
                let step = dialogue.steps.dropFirst(row.calls.count).first
                let spec = tools.first { $0.name == call.name }
                let valid = spec.map { step?.matches(call, spec: $0) == true } ?? false
                row.calls.append(.init(name: call.name, arguments: try toolJSON(call.arguments),
                                       nameMatches: step?.name == call.name, argumentsMatch: valid))
            }
            guard row.calls[start...].allSatisfy(\.argumentsMatch) else {
                row.detail = "Неожиданный вызов или аргументы"
                return row
            }
            // In these dialogues each next call needs evidence from the prior
            // result (a cursor or an ID). A guessed value is not a valid read.
            guard reply.calls.count == 1, let call = reply.calls.first else {
                row.detail = "Следующий шаг запрошен до получения результата предыдущего"
                return row
            }
            turns.append(Turn(role: "tool", text: dialogue.steps[start].result, callID: call.id))
        }
        throw SuperGemError("Превышено число шагов диалога.")
    }
}

struct QualitySummary: Codable {
    let passed, evaluated, errors, skipped: Int
    let expectedCalls, actualCalls, matchingTools, matchingArguments, extraCalls: Int
    let correctAbstentions, noToolCases, unsupportedAnswers, retained, compressed: Int
    let requests: Int
    let medianFirstTextMs, outputTokensPerSecond: Double?
    let peakRSSBytes: UInt64?

    init(_ rows: [Evaluation]) {
        let scored = rows.filter { $0.status == .passed || $0.status == .failed }
        evaluated = scored.count
        passed = scored.count { $0.status == .passed }
        errors = rows.count { $0.status == .error }
        skipped = rows.count { $0.status == .skipped }
        let calls = scored.flatMap(\.calls)
        actualCalls = calls.count
        expectedCalls = scored.reduce(0) { $0 + $1.expectedTools.count }
        matchingTools = calls.count(where: \.nameMatches)
        matchingArguments = calls.count(where: \.argumentsMatch)
        extraCalls = scored.reduce(0) { $0 + $1.extraCalls }
        noToolCases = scored.count { $0.expectedTools.isEmpty }
        correctAbstentions = scored.count { $0.expectedTools.isEmpty && $0.calls.isEmpty }
        unsupportedAnswers = scored.count { !$0.unsupported.isEmpty }
        compressed = scored.count(where: \.compressed)
        retained = scored.count { $0.compressed && $0.status == .passed }
        let samples = rows.flatMap(\.samples)
        requests = samples.count
        peakRSSBytes = samples.compactMap(\.peakRSSBytes).max()
        let timed = scored.flatMap(\.samples)
        let times = timed.compactMap(\.firstTextMs).sorted()
        medianFirstTextMs = times.isEmpty ? nil : (times[(times.count - 1)/2] + times[times.count/2]) / 2
        let counted = timed.filter { $0.outputTokens != nil }
        let ms = counted.reduce(0.0) { $0 + $1.elapsedMs }
        let tokens = counted.compactMap(\.outputTokens).reduce(0, +)
        outputTokensPerSecond = ms > 0 ? 1000 * Double(tokens) / ms : nil
    }
}

struct QualityReport: Codable {
    let suiteVersion: Int
    let model: String
    let started: Date
    let summary: QualitySummary
    let results: [Evaluation]

    init(model: String, started: Date, results: [Evaluation]) {
        suiteVersion = 1
        self.model = model
        self.started = started
        self.results = results
        summary = QualitySummary(results)
    }
}

extension QualityReport {
    // Merge disjoint runs only. Never replace a failed case with a later answer.
    static func joined(_ parts: [Self], suite: [Dialogue]) throws -> Self {
        let grouped = Dictionary(grouping: parts.flatMap(\.results), by: \.id)
        guard let first = parts.min(by: { $0.started < $1.started }),
              parts.allSatisfy({ $0.model == first.model && $0.suiteVersion == first.suiteVersion }),
              grouped.count == suite.count else { throw SuperGemError("Проверьте модель и набор диалогов.") }
        let rows = try suite.map { dialogue in
            guard let matches = grouped[dialogue.id], matches.count == 1, let row = matches.first,
                  row.expectedTools == dialogue.steps.map(\.name), row.status == .passed || row.status == .failed else {
                throw SuperGemError("Пропуск, повтор или несовпадение сценария \(dialogue.id).")
            }
            return row
        }
        return Self(model: first.model, started: first.started, results: rows)
    }

    static func read(_ path: String) throws -> Self {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let report = try decoder.decode(Self.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard report.suiteVersion == 1, !report.results.isEmpty,
              Set(report.results.map(\.id)).count == report.results.count else {
            throw SuperGemError("Проверьте версию и состав отчёта.")
        }
        return Self(model: report.model, started: report.started, results: report.results)
    }

    var overview: String {
        func fraction(_ count: Int, _ total: Int) -> String {
            guard total > 0 else { return "—" }
            let percent = String(format: "%.1f", 100 * Double(count) / Double(total))
            return "\(count)/\(total) (\(percent)%)"
        }
        func decimal(_ value: Double?) -> String { value.map { String(format: "%.1f", $0) } ?? "—" }
        let m = summary
        return """
        \(model) · генераций \(m.requests) · ошибок запуска \(m.errors) · пропущено \(m.skipped)
        Успех \(fraction(m.passed, m.evaluated)) · после сжатия \(fraction(m.retained, m.compressed))
        Выбор инструмента \(fraction(m.matchingTools, m.expectedCalls)) · с верными аргументами \(fraction(m.matchingArguments, m.expectedCalls))
        Без вызовов, где они не нужны \(fraction(m.correctAbstentions, m.noToolCases)) · лишних вызовов \(m.extraCalls)
        Возможных противоречий \(m.unsupportedAnswers)
        До первого текста, медиана, мс \(decimal(m.medianFirstTextMs)) · токенов/с \(decimal(m.outputTokensPerSecond)) · пик RSS, МиБ \(decimal(m.peakRSSBytes.map { Double($0) / 1_048_576 }))
        """
    }

    func comparison(to baseline: Self) throws -> String {
        guard baseline.suiteVersion == suiteVersion,
              baseline.results.map(\.id) == results.map(\.id),
              baseline.results.map(\.expectedTools) == results.map(\.expectedTools),
              [baseline, self].allSatisfy({ $0.summary.evaluated == $0.results.count }) else {
            throw SuperGemError("Сравнивать можно только полные прогоны одинакового набора диалогов.")
        }
        let changed = zip(baseline.results, results).compactMap { old, new -> String? in
            guard old.status != new.status else { return nil }
            return "\(new.status == .passed ? "+" : "−") \(new.id)"
        }
        return [baseline.overview, overview, changed.isEmpty ? "Исходы диалогов совпали." : changed.joined(separator: "\n")]
            .joined(separator: "\n\n")
    }
}
