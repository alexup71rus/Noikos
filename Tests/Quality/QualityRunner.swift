import Foundation
import Darwin

// The runner is deliberately sequential. Waiting before every request also
// covers the first request of a new run, tool follow-ups and summarization.
struct RequestBudget {
    private(set) var remaining: Int
    let delay: Int

    init(limit: Int, delay: Int = 5) throws {
        guard limit > 0, (5...3600).contains(delay) else {
            throw SuperGemError("Укажите положительный лимит и паузу от 5 до 3600 секунд.")
        }
        remaining = limit
        self.delay = delay
    }

    mutating func reserve(wait: (Duration) async throws -> Void) async throws {
        guard remaining > 0 else { throw SuperGemError("Лимит запросов исчерпан.") }
        try await wait(.seconds(delay))
        try Task.checkCancellation()
        remaining -= 1
    }
}

final class QualityRunner {
    typealias Send = (URLRequest, LocalOptions, @escaping @Sendable (String) -> Void) async throws -> Reply
    enum Backend {
        case openAI(RemoteProfile, String)
        case gguf(URL, LocalAdapter?)

        var label: String {
            switch self {
            case .openAI(let profile, _): return profile.model
            case .gguf(let url, let adapter):
                return url.lastPathComponent + (adapter.map { " + " + $0.url.lastPathComponent } ?? "")
            }
        }
        var remote: Bool { if case .openAI = self { return true }; return false }
    }

    let backend: Backend
    #if QUALITY_GGUF
    private let engine = LocalEngine()
    #endif
    private var budget: RequestBudget
    private var samples = [GenerationSample]()
    private let wait: (Duration) async throws -> Void
    private let send: Send

    init(backend: Backend, budget: RequestBudget,
         wait: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         send: @escaping Send = { try await RemoteEngine.send($0, configuration: .ephemeral, options: $1, onText: $2) }) {
        self.backend = backend
        self.budget = budget
        self.wait = wait
        self.send = send
    }

    private func generate(_ messages: [Turn], _ tools: [ToolSpec], _ limit: Int) async throws -> Reply {
        if backend.remote { try await budget.reserve(wait: wait) }
        let meter = GenerationMeter()
        defer { samples.append(meter.finish()) }
        let options = LocalOptions(contextLimit: EvaluationRunner.context, maxOutputTokens: limit,
                                   onOutputTokens: { meter.outputTokens($0) })
        let text: @Sendable (String) -> Void = { meter.firstText($0) }
        switch backend {
        case .openAI(let profile, let key):
            var request = try RemoteEngine.request(profile: profile, key: key, messages: messages,
                                                   tools: tools, options: options)
            guard request.url == OpenAIResponses.endpoint else { throw URLError(.unsupportedURL) }
            request.timeoutInterval = 60
            return try await send(request, options, text)
        #if QUALITY_GGUF
        case .gguf(let url, let adapter):
            var options = options
            options.adapter = adapter
            options.temperature = 0
            return try await engine.generate(file: url, family: .auto, messages: messages, tools: tools,
                                             thinking: false, options: options, onText: text)
        #else
        case .gguf:
            throw SuperGemError("Для GGUF подготовьте llama.cpp через Scripts/bootstrap.sh.")
        #endif
        }
    }

    func run(_ suite: [Dialogue], output: URL, showProgress: Bool = true) async throws -> QualityReport {
        let start = Date()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        var results = suite.map { dialogue in
            var row = Evaluation(dialogue)
            row.status = .skipped
            return row
        }
        func snapshot() -> QualityReport {
            QualityReport(model: backend.label, started: start, results: results)
        }
        // Verify a fresh destination before spending any requests.
        try encoder.encode(snapshot()).write(to: output, options: .withoutOverwriting)
        for (index, dialogue) in suite.enumerated() {
            if backend.remote && budget.remaining == 0 { break }
            #if QUALITY_GGUF
            if !backend.remote { await engine.resetConversation() }
            #endif
            samples = []
            var row = Evaluation(dialogue)
            do {
                row = try await EvaluationRunner.run(dialogue, remote: backend.remote, generate: generate)
            } catch LocalEngineError.invalidToolCall, LocalEngineError.invalidToolArguments,
                    LocalEngineError.emptyReply, LocalEngineError.outputLimitReached {
                row.detail = "Некорректный вызов, пустой или незавершённый ответ"
            } catch {
                // Transport failures and exhausted budgets are not model judgements.
                row.status = .error
                row.detail = (error as? SuperGemError)?.message ?? "Ошибка запуска или соединения (\((error as NSError).code))"
            }
            row.samples = samples
            results[index] = row
            let report = snapshot()
            try encoder.encode(report).write(to: output, options: .atomic)
            if showProgress {
                print("\(index + 1)/\(suite.count) \(row.id) \(row.status.rawValue) · \(report.summary.requests)")
                fflush(stdout)
            }
            if row.status == .error { break }
        }
        #if QUALITY_GGUF
        if !backend.remote { await engine.unload() }
        #endif
        return snapshot()
    }
}

@main
enum QualityCommand {
    static func main() async {
        do { try await run() }
        catch {
            let message = (error as? SuperGemError)?.message ?? error.localizedDescription
            FileHandle.standardError.write(Data((message + "\n").utf8))
            exit(1)
        }
    }

    static func run() async throws {
        let suite = ToolDialogues.all + HistoryDialogues.all
        var args = Array(CommandLine.arguments.dropFirst())
        if args.isEmpty || args == ["--check"] {
            try await QualityTests.run(suite)
            return
        }
        if args == ["--list"] {
            for item in suite { print(item.id, item.question) }
            return
        }
        if args.count == 2, args[0] == "--show" {
            let report = try QualityReport.read(args[1])
            print(report.overview)
            for row in report.results where row.status == .failed || row.status == .error {
                print(row.id, row.detail ?? "Не все условия выполнены")
                if let dialogue = suite.first(where: { $0.id == row.id }) {
                    print("  ", dialogue.question)
                    if dialogue.steps.isEmpty { print("   Ожидался ответ без вызовов") }
                    for step in dialogue.steps { print("   Ожидался", step.name, try toolJSON(step.arguments)) }
                }
                for call in row.calls { print("  ", call.name, call.arguments) }
                if !row.answer.isEmpty { print("  ", row.answer) }
            }
            return
        }
        if args.count == 3, args[0] == "--compare" {
            let baseline = try QualityReport.read(args[1])
            let current = try QualityReport.read(args[2])
            print(try current.comparison(to: baseline))
            return
        }
        if args.count >= 4, args[0] == "--join" {
            let parts = try args.dropFirst(2).map { try QualityReport.read($0) }
            let report = try QualityReport.joined(parts, suite: suite)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(report).write(to: URL(fileURLWithPath: args[1]), options: .withoutOverwriting)
            print(report.overview)
            return
        }
        let usage = SuperGemError("""
        Scripts/quality.sh [--check | --list]
        Scripts/quality.sh --show PATH | --compare BASELINE CURRENT
        Scripts/quality.sh --join OUTPUT PART1 PART2 ...
        Scripts/quality.sh --openai MODEL --max-requests N [--delay SECONDS] [--key-stdin] --report PATH [--case ID]
        Scripts/quality.sh --gguf PATH [--adapter PATH] --report PATH [--case ID]
        """)
        var flags: [String: String] = [:]
        while !args.isEmpty {
            let name = args.removeFirst()
            if name == "--key-stdin", flags[name] == nil { flags[name] = "yes"; continue }
            guard ["--openai", "--gguf", "--adapter", "--case", "--max-requests", "--delay", "--report"].contains(name),
                  flags[name] == nil, !args.isEmpty else { throw usage }
            flags[name] = args.removeFirst()
        }
        let selected = suite.filter { flags["--case"] == nil || flags["--case"] == $0.id }
        guard !selected.isEmpty, let path = flags["--report"] else { throw usage }
        let backend: QualityRunner.Backend
        let budget: RequestBudget
        if let model = flags["--openai"] {
            guard flags["--gguf"] == nil, flags["--adapter"] == nil, let limit = Int(flags["--max-requests"] ?? ""),
                  let delay = Int(flags["--delay"] ?? "5") else { throw usage }
            budget = try RequestBudget(limit: limit, delay: delay)
            let profile = CloudDiscovery.inferred(base: "https://api.openai.com/v1", model: model)
            guard profile.usesResponses, profile.tools else { throw SuperGemError("Нужна модель OpenAI Responses с инструментами.") }
            let token: String?
            if flags["--key-stdin"] != nil {
                guard isatty(STDIN_FILENO) == 0 else { throw usage }
                token = readLine()
            } else { token = ProcessInfo.processInfo.environment["OPENAI_API_KEY"] }
            guard let key = token, !key.isEmpty else {
                throw SuperGemError("Для сетевого прогона нужен OPENAI_API_KEY.")
            }
            backend = .openAI(profile, key)
        } else if let file = flags["--gguf"], flags["--max-requests"] == nil, flags["--delay"] == nil, flags["--key-stdin"] == nil {
            budget = try RequestBudget(limit: 1)
            backend = .gguf(URL(fileURLWithPath: file), flags["--adapter"].map { LocalAdapter(url: URL(fileURLWithPath: $0), scale: 1) })
        } else { throw usage }
        try await QualityTests.validate(selected)
        // A second invocation in this checkout must not bypass the delay
        // while the first one is still waiting for a response.
        var lock: Int32 = -1
        if backend.remote {
            lock = open(".build/quality/openai.lock", O_CREAT | O_WRONLY | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW, 0o600)
            guard lock >= 0 else { throw SuperGemError("Не удалось получить блокировку прогона OpenAI. Проверьте, не идёт ли другой запуск.") }
        }
        defer { if lock >= 0 { close(lock) } }
        let runner = QualityRunner(backend: backend, budget: budget)
        let report = try await runner.run(selected, output: URL(fileURLWithPath: path))
        let summary = report.summary
        print(report.overview)
        if summary.errors > 0 || summary.skipped > 0 { exit(2) }
        if summary.passed < summary.evaluated { exit(3) }
    }
}
