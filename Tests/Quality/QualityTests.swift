import Foundation

enum QualityTests {
    static func validate(_ suite: [Dialogue]) async throws {
        guard !suite.isEmpty, Set(suite.map(\.id)).count == suite.count else {
            throw SuperGemError("Пустой набор или повтор идентификатора.")
        }
        // Standalone builds use the same resource as the app. A missing file
        // would silently switch to the legacy instructions for older exports.
        let defaults = try Data(contentsOf: URL(fileURLWithPath: "SuperGem/Core/ChatDefaults.json"))
        let config = try JSONSerialization.jsonObject(with: defaults) as? [String: Any]
        guard let base = config?["base"] as? [String], !base.isEmpty,
              ChatRole.allCases.allSatisfy({ !$0.prompt.isEmpty }),
              ChatGuidance(roleID: ChatRole.assistant.rawValue).instruction(tools: [])
                .hasPrefix(base.joined(separator: "\n")) else {
            throw SuperGemError("Не удалось загрузить инструкции SuperGem.")
        }
        let profile = CloudDiscovery.inferred(base: "https://api.openai.com/v1", model: "gpt-6-luna")
        for dialogue in suite {
            let tools = try dialogue.declarations()
            let check = try dialogue.check(dialogue.example)
            guard !dialogue.require.isEmpty, check.missing.isEmpty, check.unsupported.isEmpty,
                  Set(dialogue.tools).count == tools.count else {
                throw SuperGemError("\(dialogue.id) — эталон не соответствует проверкам \(check)")
            }
            for step in dialogue.steps {
                guard let spec = tools.first(where: { $0.name == step.name }) else { throw SuperGemError(dialogue.id) }
                try SkillSchema.validate(step.arguments, against: spec.schema)
                try SkillSchema.validate(step.arguments.merging(step.optional) { a, _ in a }, against: spec.schema)
            }
            var stepIndex = 0
            let row = try await EvaluationRunner.run(dialogue) { messages, visible, limit in
                let request = try RemoteEngine.request(profile: profile, key: nil, messages: messages, tools: visible,
                                                       options: LocalOptions(maxOutputTokens: limit))
                guard request.url == OpenAIResponses.endpoint, let body = request.httpBody,
                      let obj = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                      obj["store"] as? Bool == false, obj["model"] as? String == "gpt-6-luna" else {
                    throw SuperGemError(dialogue.id)
                }
                if limit < EvaluationRunner.answerLimit {
                    guard dialogue.mode == .compress, visible.isEmpty else { throw SuperGemError(dialogue.id) }
                    return Reply(text: "Синтетическое резюме")
                }
                if dialogue.mode == .switchModel {
                    guard messages.count == 2, !messages.contains(where: { $0.text.contains("БЕРЕГ-719") }) else {
                        throw SuperGemError("Утечка истории")
                    }
                }
                if dialogue.mode == .compress {
                    guard messages.first?.text.contains("Синтетическое резюме") == true,
                          messages.count < dialogue.history.count else { throw SuperGemError("Сводка не передана") }
                }
                if stepIndex > 0 {
                    guard messages.last?.role == "tool", messages.last?.text == dialogue.steps[stepIndex-1].result else {
                        throw SuperGemError("Пропущен результат инструмента")
                    }
                }
                if stepIndex == dialogue.steps.count { return Reply(text: dialogue.example) }
                let step = dialogue.steps[stepIndex]
                stepIndex += 1
                return Reply(text: "", calls: [ToolCall(name: step.name, arguments: step.arguments)])
            }
            guard row.status == .passed else { throw SuperGemError("Ошибка проверки \(dialogue.id)") }
        }
    }

    static func run(_ suite: [Dialogue]) async throws {
        try await validate(suite)
        try PerformanceTests.run()
        try await checkTransport()
        precondition((30...50).contains(suite.count))
        var waits = [Duration]()
        var budget = try RequestBudget(limit: 2)
        for _ in 0..<2 { try await budget.reserve { waits.append($0) } }
        do {
            try await budget.reserve { _ in preconditionFailure("Лишний запрос") }
            preconditionFailure("Превышен лимит")
        } catch is SuperGemError {}
        precondition(waits == [.seconds(5), .seconds(5)])
        precondition((try? RequestBudget(limit: 2, delay: 0)) == nil)
        let query = Dialogue("negative", question: "Погода в Томске", tools: ["weather", "exchange_rates"],
                             steps: [ExpectedCall("weather", ["city": "Томск"], result: "Нет данных")],
                             require: ["нет данных"], reject: [#"\d+\s*°"#], example: "Нет данных")
        func first(_ calls: [ToolCall]) async throws -> Evaluation {
            try await EvaluationRunner.run(query) { _, _, _ in Reply(text: query.example, calls: calls) }
        }
        let wrongName = try await first([ToolCall(name: "exchange_rates", arguments: ["currency": "USD"])])
        let wrongArgs = try await first([ToolCall(name: "weather", arguments: ["city": "Омск"])])
        let correct = ToolCall(name: "weather", arguments: ["city": "Томск"])
        let duplicate = try await first([correct, correct])
        let omitted = try await first([])
        let paged = suite.first { $0.id == "library-resume-read" }!
        let guessed = try await EvaluationRunner.run(paged) { _, _, _ in
            Reply(text: "", calls: paged.steps.map { ToolCall(name: $0.name, arguments: $0.arguments) })
        }
        precondition(guessed.status == .failed && guessed.detail?.contains("до получения") == true)
        let invented = try await EvaluationRunner.run(query) { turns, _, _ in
            turns.last?.role == "tool" ? Reply(text: "Нет данных. Сейчас 25°.") : Reply(text: "", calls: [correct])
        }
        let failed = [wrongName, wrongArgs, duplicate, omitted, invented]
        precondition(failed.allSatisfy { $0.status == .failed })
        let summary = QualitySummary(failed)
        precondition(summary.matchingTools == 3 && summary.matchingArguments == 2)
        precondition(summary.expectedCalls == 5 && summary.extraCalls == 1 && summary.unsupportedAnswers == 1)
        let step = ExpectedCall("reminder_add", ["title":"Тест","due_at":"2026-12-31T00:10:00+05:00"], result:"ok")
        let converted = ToolCall(name: step.name, arguments: ["title":"Тест","due_at":"2026-12-30T19:10:00Z"])
        precondition(step.matches(converted, spec: NativeSkillDefinition.reminderAdd.spec))
        let total = suite.reduce(0) { $0 + 1 + $1.steps.count + ($1.mode == .compress ? 1 : 0) }
        print("Проверены эталоны и сборка запросов для \(suite.count) диалогов. Ожидаемое число генераций — \(total). Сетевых запросов нет.")
    }

    private static func checkTransport() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "report.json")
        let profile = CloudDiscovery.inferred(base: "https://api.openai.com/v1", model: "gpt-6-luna")
        let key = "test-credential-not-for-report"
        let question = Dialogue("follow-up", question: "Как в Туле?", tools: ["weather"],
                                steps: [ExpectedCall("weather", ["city": "Тула"], result: "Пасмурно")],
                                require: ["пасмурно"], example: "В Туле пасмурно.")
        let recap = HistoryDialogues.all.first { $0.mode == .compress }!
        let last = Dialogue("never", question: "Тест", require: ["ответ"], example: "Ответ")
        var events = [String]()
        var requests = 0
        let runner = try QualityRunner(backend: .openAI(profile, key), budget: RequestBudget(limit: 8, delay: 7),
            wait: { duration in
                precondition(duration == .seconds(7))
                events.append("wait")
            }, send: { request, options, text in
                precondition(request.url == OpenAIResponses.endpoint)
                requests += 1
                events.append("request")
                defer { events.append("finished") }
                switch requests {
                case 1:
                    options.onOutputTokens(10)
                    return Reply(text: "", calls: [ToolCall(name: "weather", arguments: ["city": "Тула"])])
                case 2:
                    options.onOutputTokens(7)
                    text(question.example)
                    return Reply(text: question.example)
                case 3:
                    precondition(options.maxOutputTokens != EvaluationRunner.answerLimit)
                    return Reply(text: "Краткая история")
                case 4: throw SuperGemError("HTTP 429")
                default: preconditionFailure("Повтор после ошибки")
                }
            })
        let report = try await runner.run([question, recap, last], output: url, showProgress: false)
        precondition(events == Array(repeating: ["wait", "request", "finished"], count: 4).flatMap { $0 })
        precondition(report.summary.requests == 4 && report.summary.passed == 1)
        precondition(report.summary.errors == 1 && report.summary.skipped == 1 && report.summary.evaluated == 1)
        let saved = try QualityReport.read(url.path)
        precondition(saved.results.map(\.status) == [.passed, .error, .skipped])
        precondition(saved.summary.medianFirstTextMs != nil && saved.summary.outputTokensPerSecond != nil)
        precondition((try? saved.comparison(to: saved)) == nil)
        let data = try Data(contentsOf: url)
        precondition(!String(decoding: data, as: UTF8.self).contains(key))
        do {
            _ = try await runner.run([last], output: url, showProgress: false)
            preconditionFailure("Отчёт был перезаписан")
        } catch { precondition(requests == 4) }
        var failed = saved.results[0]
        failed.status = .failed
        let before = QualityReport(model: "A", started: .now, results: [failed])
        let after = QualityReport(model: "B", started: .now, results: [saved.results[0]])
        let diff = try after.comparison(to: before)
        precondition(diff.contains("+ follow-up"))
        var other = Evaluation(last)
        other.status = .passed
        let part = QualityReport(model: "A", started: .now, results: [other])
        let joined = try QualityReport.joined([part, before], suite: [question, last])
        precondition(joined.results.map(\.status) == [.failed, .passed])
        precondition((try? QualityReport.joined([part, after], suite: [question, last])) == nil)
        precondition((try? QualityReport.joined([part, before, before], suite: [question, last])) == nil)
    }
}
