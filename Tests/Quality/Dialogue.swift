import Foundation

struct ExpectedCall {
    let name: String
    let arguments: [String: Any]
    let result: String
    let optional: [String: Any]

    init(_ name: String, _ arguments: [String: Any], result: String, optional: [String: Any] = [:]) {
        self.name = name
        self.arguments = arguments
        self.result = result
        self.optional = optional
    }

    func matches(_ call: ToolCall, spec: ToolSpec) -> Bool {
        guard name == call.name, name == spec.name,
              (try? SkillSchema.validate(call.arguments, against: spec.schema)) != nil,
              arguments.keys.allSatisfy({ call.arguments[$0] != nil }) else { return false }
        return call.arguments.allSatisfy { field, value in
            guard let expected = arguments[field] ?? optional[field] else { return false }
            if let lhs = value as? String, let rhs = expected as? String {
                if field == "due_at", let date = ISO8601DateFormatter().date(from: rhs) {
                    return ISO8601DateFormatter().date(from: lhs) == date
                }
                if ["city", "title", "query", "text"].contains(field) {
                    return lhs.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == rhs.lowercased()
                }
                return lhs == rhs
            }
            // Compare JSON types too. In Foundation NSNumber(1) may equal true.
            guard let a = try? toolJSON([value]), let b = try? toolJSON([expected]) else { return false }
            return a == b
        }
    }
}

struct Dialogue {
    enum HistoryMode { case ordinary, compress, switchModel }
    let id: String
    let question: String
    let history: [Turn]
    let tools: [String]
    let steps: [ExpectedCall]
    let require: [String]
    let reject: [String]
    let example: String
    let mode: HistoryMode

    init(_ id: String, question: String, history: [Turn] = [], tools: [String] = [],
         steps: [ExpectedCall] = [], require: [String], reject: [String] = [],
         example: String, mode: HistoryMode = .ordinary) {
        self.id = id
        self.question = question
        self.history = history
        self.tools = tools
        self.steps = steps
        self.require = require
        self.reject = reject
        self.example = example
        self.mode = mode
    }

    static let catalog = Dictionary(uniqueKeysWithValues:
        ([NativeSkillDefinition.weather, .exchangeRates, .reminderList, .reminderAdd, .reminderEdit].map(\.spec)
         + CoreToolSpecs.files + CoreToolSpecs.facts + CoreToolSpecs.mcp(serverNames: "demo")
         + [CoreToolSpecs.kiwix, CoreToolSpecs.webRead, CoreToolSpecs.webSearch(hasSearchProvider: true)])
            .map { ($0.name, $0) })

    func declarations() throws -> [ToolSpec] {
        try tools.map {
            guard let spec = Self.catalog[$0] else { throw SuperGemError("\(id) — неизвестный инструмент \($0)") }
            return spec
        }
    }

    // Only the input and the real tool declarations go into a request. The
    // evaluator's examples, checks and future results stay outside the prompt.
    var current: Turn {
        Turn(role: "user", text: question, sentAt: ISO8601DateFormatter().date(from: "2026-12-30T23:55:00+05:00"),
             utcOffset: 5 * 3600)
    }

    func check(_ text: String) throws -> (missing: [String], unsupported: [String]) {
        let cleaned = text.lowercased().replacingOccurrences(of: "ё", with: "е")
            .replacingOccurrences(of: "−", with: "-")
            .replacingOccurrences(of: #"(?<=\d)[\p{Zs}]+(?=\d{3}(?!\d))"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "**", with: "")
        func matches(_ pattern: String) throws -> Bool {
            let rule = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
            return rule.firstMatch(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)) != nil
        }
        return try (require.filter { try !matches($0) }, reject.filter(matches))
    }
}
