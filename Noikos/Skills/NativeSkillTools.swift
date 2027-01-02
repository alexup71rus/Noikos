import Foundation

struct NativeSkillDefinition {
    let owner: String
    let spec: ToolSpec
    let title: String
    let network: Bool
    let privateRead: Bool
    let mutates: Bool

    static let weather = Self(
        owner: "weather",
        spec: .object("weather",
            "Погода и прогноз на 3 дня. Если город неизвестен, спроси его у пользователя. Как только город известен, вызови weather с city в именительном падеже. country_code необязателен. Передай две буквы страны только если пользователь её указал.",
            ["city"], optional: ["country_code"]),
        title: "Погода", network: true, privateRead: false, mutates: false
    )

    static let currencies = ["USD", "EUR", "CNY"]

    static let exchangeRates = Self(
        owner: "currency",
        spec: ToolSpec(name: "exchange_rates",
            summary: "Курс валюты к рублю по данным Банка России с графиком. days — 1–90, по умолчанию 30.",
            schema: [
                "type": "object", "additionalProperties": false, "required": ["currency"],
                "properties": [
                    "currency": ["type": "string", "enum": currencies],
                    "days": ["type": "integer", "minimum": 1, "maximum": 90]
                ] as [String: [String: Any]]
            ]),
        title: "Курс валюты · Банк России", network: true, privateRead: false, mutates: false
    )

    private static let target: [String: Any] = ["type": "string", "enum": ["noikos", "apple"]]

    private static func reminder(_ new: Bool) -> ToolSpec {
        let string = ["type": "string"]
        var fields: [String: Any] = [
            "title": ["type": "string", "description": "Полный текст уведомления"],
            "notes": string,
            "due_at": ["type": "string", "description": "HH:mm для повтора или ближайшего времени. YYYY-MM-DDTHH:mm для даты, включая завтра."],
            "after_minutes": ["type": "integer", "minimum": 1, "maximum": 525600,
                              "description": "Только через N минут, вместо due_at"] as [String: Any],
            "repeat": ["type": "string", "enum": ["none", "daily", "weekdays", "weekly", "monthly", "yearly"]] as [String: Any],
            "comment": ["type": "string", "description": "Твоя короткая реплика к сигналу. Подсказка или шутка, без повтора title"]
        ]
        if new { fields["target"] = target }
        else { fields["id"] = string; fields["completed"] = ["type": "boolean"]; fields["paused"] = ["type": "boolean"] }
        return ToolSpec(name: new ? "reminder_add" : "reminder_edit",
            summary: new
                ? "Создать напоминание. Для повтора передай due_at и repeat. Для системных или на телефоне target=apple. Без явного места пропусти target."
                : "Изменить напоминание по id. Пустой due_at снимает срок.",
            schema: ["type": "object", "additionalProperties": false, "required": [new ? "title" : "id"], "properties": fields],
            needsMessageTimes: true)
    }

    static let reminderList = Self(
        owner: "reminders",
        spec: ToolSpec(name: "reminder_list", summary: "Напоминания. target=apple — созданные через Noikos в Apple.",
                       schema: ["type": "object", "additionalProperties": false, "properties": [
                        "target": target, "query": ["type": "string"],
                        "offset": ["type": "integer", "minimum": 0, "maximum": 100000] as [String: Any]
                       ]]),
        title: "Список напоминаний", network: false, privateRead: true, mutates: false
    )
    static let reminderAdd = Self(owner: "reminders", spec: reminder(true), title: "Создать напоминание",
                                  network: false, privateRead: false, mutates: true)
    static let reminderEdit = Self(owner: "reminders", spec: reminder(false), title: "Изменить напоминание",
                                   network: false, privateRead: true, mutates: true)
}

#if !NOIKOS_STUDIO
@MainActor
final class NativeSkillTools {
    typealias Operation = @MainActor ([String: Any]) async throws -> SkillToolOutput

    private struct Provider {
        let definition: NativeSkillDefinition
        let run: @MainActor (NativeSkillTools, [String: Any], UUID?) async throws -> SkillToolOutput
    }

    private nonisolated static let providers: [String: Provider] = {
        let entries = [
            Provider(definition: WeatherSkillTool.definition) { tools, args, _ in try await tools.weather(args) },
            Provider(definition: CurrencySkillTool.definition) { tools, args, _ in try await tools.currency(args) },
            Provider(definition: ReminderSkillTools.listDefinition) { tools, args, _ in try await tools.reminders.list(args: args) },
            Provider(definition: ReminderSkillTools.addDefinition) { try await $0.reminders.save(isNew: true, args: $1, chatID: $2) },
            Provider(definition: ReminderSkillTools.editDefinition) { try await $0.reminders.save(isNew: false, args: $1, chatID: $2) }
        ]
        return Dictionary(uniqueKeysWithValues: entries.map { ($0.definition.spec.name, $0) })
    }()

    nonisolated static let definitions = providers.mapValues(\.definition)

    private let weather: Operation
    private let currency: Operation
    let reminders: ReminderSkillTools

    init(defaults: UserDefaults, weather: @escaping Operation = WeatherSkillTool.run,
         currency: @escaping Operation = CurrencySkillTool.run) {
        self.weather = weather
        self.currency = currency
        self.reminders = ReminderSkillTools(defaults: defaults)
    }

    func run(_ call: ToolCall, chatID: UUID? = nil) async throws -> SkillToolOutput {
        guard let provider = Self.providers[call.name] else {
            throw NoikosError("Инструмент навыка недоступен.")
        }
        try SkillSchema.validate(call.arguments, against: provider.definition.spec.schema, path: call.name)
        try Task.checkCancellation()
        return try await provider.run(self, call.arguments, chatID)
    }

    nonisolated static func requiredText(_ value: Any?, field: String) throws -> String {
        let text = (value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw NoikosError("Заполните поле «\(field)».") }
        return text
    }
}
#endif
