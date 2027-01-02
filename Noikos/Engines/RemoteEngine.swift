import Foundation

struct RemoteProfile: Codable, Equatable, Sendable {
    enum Reasoning: String, Codable, CaseIterable, Sendable {
        case automatic, none, low, medium, high, xhigh, max
        var title: String {
            switch self {
            case .automatic: "Как в модели"
            case .none: "Выключено"
            case .low: "Низкое"
            case .medium: "Среднее"
            case .high: "Высокое"
            case .xhigh: "Очень высокое"
            case .max: "Максимальное"
            }
        }
    }

    var providerID: UUID?
    var providerSession: UUID?
    var usesLegacyGenerationSettings: Bool?
    var serverDisplayName: String?
    var base = "https://api.openai.com/v1"
    var model = ""
    var reasoning: Reasoning = .automatic
    var vision = false
    var tools = true
    var supportedEfforts: [Reasoning]?
    var temperatureSupported: Bool?
    var responsesAPI: Bool?
    private var declaredThinking: ThinkingSupport?
    var thinkingSupport: ThinkingSupport {
        get { declaredThinking ?? (reasoning == .automatic ? .none : .effort) }
        set { declaredThinking = newValue }
    }

    var displayName: String {
        CloudDiscovery.isOpenAI(base) ? CloudDiscovery.displayName(model) : (serverDisplayName ?? model)
    }

    var usesResponses: Bool { responsesAPI == true && CloudDiscovery.isOpenAI(base) }
    var supportsTemperature: Bool {
        guard temperatureSupported != false else { return false }
        if usesResponses && thinkingSupport == .effort { return reasoning == .none }
        return true
    }

    var reasoningLevels: [Reasoning] {
        let available = supportedEfforts ?? [.none, .low, .medium, .high]
        return Reasoning.allCases.filter { $0 == .automatic || available.contains($0) }
    }

    var briefReasoning: Reasoning {
        if thinkingSupport == .toggle { return .none }
        guard thinkingSupport == .effort else { return .automatic }
        return reasoningLevels.first { $0 != .automatic } ?? .automatic
    }

    static func load(defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: "remoteProfile"),
              let profile = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        if !profile.model.isEmpty, profile.responsesAPI == nil, CloudDiscovery.isOpenAI(profile.base) {
            var updated = CloudDiscovery.inferred(base: profile.base, model: profile.model)
            updated.vision = profile.vision
            updated.tools = profile.tools
            if updated.reasoningLevels.contains(profile.reasoning) { updated.reasoning = profile.reasoning }
            return updated
        }
        return profile
    }

    var endpoint: URL? {
        guard let url = URL(string: base), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return nil }
        if url.scheme != "https" {
            let parts = host.split(separator: ".", omittingEmptySubsequences: false)
            let bytes = parts.compactMap { UInt8($0) }
            let local = host.hasSuffix(".local") || host == "localhost" || (parts.count == 4 && bytes.count == 4 && (
                bytes[0] == 10 || bytes[0] == 127 || (bytes[0] == 192 && bytes[1] == 168) ||
                (bytes[0] == 172 && (16...31).contains(bytes[1]))))
            guard url.scheme == "http", local else { return nil }
        }
        if url.path.hasSuffix("/chat/completions") { return url }
        return url.appending(path: "chat/completions")
    }

}

enum RemoteEngine {
    typealias Object = [String: Any]
    static func request(profile: RemoteProfile, key: String?, messages: [Turn], tools: [ToolSpec],
                        options: LocalOptions = .init()) throws -> URLRequest {
        guard let endpoint = profile.endpoint, !profile.model.isEmpty else {
            throw NoikosError("Проверьте адрес сервера и название модели.")
        }
        let messages = Turn.withTimeContext(messages, preciseForLatest: tools.contains(where: \.needsMessageTimes))
        if profile.usesResponses {
            return try OpenAIResponses.request(profile: profile, key: key, messages: messages,
                                               tools: tools, options: options)
        }
        var body: Object = ["model": profile.model, "stream": true]
        body["messages"] = try messages.map { turn -> Object in
            var value: Object = ["role": turn.role, "content": turn.text]
            if profile.vision && !turn.images.isEmpty {
                var parts: [Object] = [["type": "text", "text": turn.text]]
                parts += turn.images.map { data in
                    ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + data.base64EncodedString()]]
                }
                value["content"] = parts
            }
            if let id = turn.callID { value["tool_call_id"] = id }
            if !turn.calls.isEmpty {
                if !turn.reasoning.isEmpty { value["reasoning_content"] = turn.reasoning }
                value["tool_calls"] = try turn.calls.map { call -> Object in
                    let encoded = try JSONSerialization.data(withJSONObject: call.arguments)
                    return ["id": call.id, "type": "function",
                            "function": ["name": call.name, "arguments": String(decoding: encoded, as: UTF8.self)]]
                }
            }
            return value
        }
        if profile.tools && !tools.isEmpty {
            body["tools"] = tools.map { spec -> Object in
                ["type": "function", "function": ["name": spec.name, "description": spec.summary, "parameters": spec.schema]]
            }
        }
        switch profile.thinkingSupport {
        case .effort where profile.reasoning != .automatic:
            body["reasoning_effort"] = profile.reasoning.rawValue
        case .toggle where profile.reasoning != .automatic:
            body["chat_template_kwargs"] = ["enable_thinking": profile.reasoning != .none]
        default: break
        }
        if profile.supportsTemperature, let temperature = options.temperature { body["temperature"] = temperature }
        if let limit = options.maxOutputTokens { body["max_completion_tokens"] = limit }
        var request = URLRequest(url: endpoint, timeoutInterval: 180)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let key, !key.isEmpty {
            guard key.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw NoikosError("Проверьте формат ключа API.")
            }
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    #if !NOIKOS_STUDIO
    static func generate(profile: RemoteProfile, messages: [Turn], tools: [ToolSpec],
                         options: LocalOptions = .init(), chatBound: Bool = false, requiresKey: Bool = false,
                         onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        try Task.checkCancellation()
        let key = try SavedProviderState.key(for: profile, chatBound: chatBound, requiresKey: requiresKey)
        let request = try request(profile: profile, key: key, messages: messages, tools: tools, options: options)
        return try await send(request, configuration: .ephemeral, options: options, onText: onText)
    }
    #endif

    static func send(_ request: URLRequest, configuration: URLSessionConfiguration, options: LocalOptions = .init(),
                     onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        try Task.checkCancellation()
        if request.url == OpenAIResponses.endpoint {
            return try await OpenAIResponses.send(request, configuration: configuration, options: options, onText: onText)
        }
        let session = URLSession(configuration: configuration, delegate: ToolNoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard 200..<300 ~= http.statusCode else {
            throw try await RemoteFailure.http(http.statusCode, bytes: bytes)
        }
        var stream = RemoteStream()
        var receivedEnd = false
        if response.mimeType == "application/json" {
            var data = Data()
            for try await byte in bytes {
                guard data.count < RemoteStream.maxResponseBytes else { throw NoikosError("Слишком большой ответ.") }
                data.append(byte)
            }
            try Task.checkCancellation()
            try stream.accept(data, options: options, onText: onText)
            receivedEnd = true
        } else {
            receivedEnd = try await stream.readEvents(bytes, options: options, onText: onText)
        }
        try Task.checkCancellation()
        guard receivedEnd || stream.finished else { throw NoikosError("Сервер прервал передачу ответа.") }
        stream.flush(options: options, onText: onText)
        try Task.checkCancellation()
        return try stream.reply()
    }
}

// Bound both the physical line and the aggregate data before appending either.
struct RemoteEventReader {
    static func isDone(_ event: Data) -> Bool {
        let value = event.drop(while: { $0 == 32 || $0 == 9 })
        return value.starts(with: "[DONE]".utf8) && value.dropFirst(6).allSatisfy { $0 == 32 || $0 == 9 }
    }

    private let limit: Int
    private var line: [UInt8] = []
    private var data = Data()
    private var dataLines = 0
    private var exhausted = false
    private var firstLine = true
    private var afterCR = false

    init(limit: Int) {
        self.limit = limit
    }

    mutating func next<Source: AsyncIteratorProtocol>(_ source: inout Source) async throws -> Data? where Source.Element == UInt8 {
        try Task.checkCancellation()
        if exhausted { return takeData() }
        var byteCount = 0
        while let byte = try await source.next() {
            byteCount += 1
            if byteCount.isMultiple(of: 4096) { try Task.checkCancellation() }
            let skip = afterCR && byte == 10
            afterCR = byte == 13
            if skip { continue }
            if byte == 10 || byte == 13 {
                if let event = try finishLine() {
                    try Task.checkCancellation()
                    return event
                }
            } else {
                guard line.count < limit else { throw NoikosError("Слишком большой ответ.") }
                line.append(byte)
            }
        }
        try Task.checkCancellation()
        // Some providers close immediately after their final data line.
        exhausted = true
        if !line.isEmpty, let previous = try finishLine() { return previous }
        return takeData()
    }

    private mutating func finishLine() throws -> Data? {
        let content = firstLine && line.starts(with: [0xEF, 0xBB, 0xBF]) ? line.dropFirst(3) : line[...]
        firstLine = false
        defer { line.removeAll(keepingCapacity: true) }
        if content.isEmpty { return takeData() }
        guard content.starts(with: "data:".utf8) || content.elementsEqual("data".utf8) else { return nil }
        let field = content.dropFirst(5)
        let value = field.first == 32 ? field.dropFirst() : field
        // Some compatible servers omit the blank separator. Split only a
        // complete single-line object. Never reparse a growing multiline event.
        var previous: Data?
        if dataLines == 1, let start = value.first(where: { $0 != 32 && $0 != 9 }),
           start == 123 || start == 91, (try? JSONSerialization.jsonObject(with: data)) is RemoteEngine.Object {
            previous = takeData()
        }
        guard data.count + (dataLines > 0 ? 1 : 0) + value.count <= limit else {
            throw NoikosError("Слишком большой ответ.")
        }
        if dataLines > 0 { data.append(10) }
        data.append(contentsOf: value)
        dataLines += 1
        return previous
    }

    private mutating func takeData() -> Data? {
        let event = data
        data = Data()
        dataLines = 0
        return event.isEmpty ? nil : event
    }
}

enum RemoteFailure {
    static func http(_ status: Int, bytes: URLSession.AsyncBytes) async throws -> Error {
        var data = Data()
        if [400, 422, 429].contains(status) {
            for try await byte in bytes.prefix(8192) { data.append(byte) }
        }
        try Task.checkCancellation()
        let body = (try? JSONSerialization.jsonObject(with: data)) as? RemoteEngine.Object
        let error = body?["error"] as? RemoteEngine.Object ?? body ?? [:]
        let message = (error["message"] as? String) ?? String(decoding: data, as: UTF8.self)
        return response(error, status: status, message: message)
    }

    static func response(_ error: RemoteEngine.Object, status: Int? = nil, message: String? = nil) -> Error {
        let codes = [error["code"], error["type"]].compactMap { ($0 as? String)?.lowercased() }
        let detail = (message ?? error["message"] as? String ?? "").lowercased()

        if let status, (500...599).contains(status) {
            return NoikosError("Сервер временно недоступен (HTTP \(status)). Повторите запрос позже.")
        }
        switch status {
        case 401: return NoikosError("Сервер отклонил ключ API. Проверьте ключ в настройках подключения.")
        case 403: return NoikosError("Сервер запретил доступ. Проверьте права ключа API и доступ к модели.")
        case 404: return NoikosError("Сервер не нашёл модель или метод API. Проверьте адрес сервера и название модели.")
        default: break
        }
        if status == 413 || ((status == nil || status == 400 || status == 422) &&
            (codes.contains("context_length_exceeded") || ["context_length_exceeded", "context length", "context window",
                                                           "too many tokens", "prompt is too long"].contains(where: detail.contains))) {
            return LocalEngineError.promptTooLong
        }
        let quotaCodes = ["insufficient_quota", "quota_exceeded", "billing_hard_limit_reached", "billing_not_active",
                          "insufficient_balance", "credit_balance_too_low", "payment_required"]
        let rateLimited = codes.contains("rate_limit_exceeded") || codes.contains("rate_limit_error")
        if status == 402 || codes.contains(where: quotaCodes.contains) || (status == 429 && !rateLimited &&
            ["exceeded your current quota", "insufficient quota", "billing hard limit", "insufficient balance"].contains(where: detail.contains)) {
            return NoikosError("Квота API исчерпана или требуется оплата. Проверьте баланс и лимиты в кабинете провайдера.")
        }
        if (status == 429 || status == nil), codes.contains("busy") {
            return NoikosError("Модель занята. Повторите запрос после завершения текущего ответа.")
        }
        if status == 429 || rateLimited {
            return NoikosError("Сервер ограничил частоту запросов. Подождите и повторите запрос.")
        }
        if let status {
            if status == 400 || status == 422 {
                return NoikosError("Сервер отклонил запрос (HTTP \(status)). Проверьте, поддерживает ли модель выбранные функции и параметры.")
            }
            return NoikosError("Сервер вернул HTTP \(status). Проверьте адрес подключения и повторите запрос.")
        }
        switch codes.first(where: { ["invalid_api_key", "authentication_error", "permission_denied", "model_not_found",
                                     "server_error", "service_unavailable", "overloaded_error"].contains($0) }) {
        case "invalid_api_key", "authentication_error": return response([:], status: 401)
        case "permission_denied": return response([:], status: 403)
        case "model_not_found": return response([:], status: 404)
        case "server_error", "service_unavailable", "overloaded_error":
            return NoikosError("Сервер временно недоступен. Повторите запрос позже.")
        default: return NoikosError("Провайдер прервал ответ с ошибкой. Повторите запрос.")
        }
    }
}

struct RemoteStream {
    static let maxResponseBytes = 4_000_000
    private struct PartialCall { var id = ""; var name = ""; var arguments = "" }
    private var calls: [Int: PartialCall] = [:]
    private var text = ""
    private var finishReason: String?
    var finished: Bool { finishReason != nil }
    private var reasoning = ""
    private var buffer = ""
    private var readingThought = false
    private var atStart = true
    private var pendingOpeningTag = false

    mutating func readEvents(_ bytes: URLSession.AsyncBytes, options: LocalOptions, onText: (String) -> Void) async throws -> Bool {
        var source = bytes.makeAsyncIterator()
        var events = RemoteEventReader(limit: Self.maxResponseBytes)
        while let record = try await events.next(&source) {
            if RemoteEventReader.isDone(record) { return true }
            try accept(record, options: options, onText: onText)
        }
        return false
    }

    // Only interpret a leading <think> block. Code examples in the answer are literal.
    private mutating func content(_ part: String, options: LocalOptions, onText: (String) -> Void) {
        buffer += part
        if atStart {
            // Until a tag prefix arrives, only inspect the new whitespace.
            if !pendingOpeningTag, part.allSatisfy(\.isWhitespace) { return }
            let beginning = buffer.drop(while: { $0.isWhitespace })
            if beginning.count < 7, "<think>".hasPrefix(beginning) {
                pendingOpeningTag = true
                return
            }
            atStart = false
            if beginning.hasPrefix("<think>") {
                buffer = String(beginning.dropFirst(7))
                readingThought = true
            }
        }
        if readingThought {
            if let close = buffer.range(of: "</think>") {
                think(String(buffer[..<close.lowerBound]), options)
                buffer = String(buffer[close.upperBound...])
                readingThought = false
            } else {
                let pending = (1...min(8, max(1, buffer.count))).reversed().first {
                    !buffer.isEmpty && "</think>".hasPrefix(buffer.suffix($0))
                } ?? 0
                think(String(buffer.dropLast(pending)), options)
                buffer = String(buffer.suffix(pending))
                return
            }
        }
        flush(options: options, onText: onText)
    }

    private mutating func think(_ part: String, _ options: LocalOptions) {
        if !part.isEmpty { reasoning += part; options.onReasoning(part) }
    }

    mutating func flush(options: LocalOptions, onText: (String) -> Void) {
        guard !buffer.isEmpty else { return }
        if readingThought { think(buffer, options) }
        else if !atStart || pendingOpeningTag { text += buffer; onText(buffer) }
        buffer = ""
    }

    mutating func accept(_ data: Data, options: LocalOptions = .init(), onText: (String) -> Void) throws {
        typealias Object = RemoteEngine.Object
        guard let event = (try? JSONSerialization.jsonObject(with: data)) as? Object else {
            throw NoikosError("Сервер вернул некорректное событие.")
        }
        if let error = event["error"], !(error is NSNull) {
            throw RemoteFailure.response(error as? Object ?? event)
        }
        if let usage = event["usage"] as? Object, let count = usage["total_tokens"] as? Int, count > 0 {
            options.onUsage(count)
        }
        guard let choice = (event["choices"] as? [Object])?.first else { return }
        if let reason = choice["finish_reason"] as? String {
            finishReason = reason
        }
        guard let delta = (choice["delta"] ?? choice["message"]) as? Object else { return }
        let thought = (delta["reasoning_content"] ?? delta["reasoning"]) as? String ?? ""
        let fragment = delta["content"] as? String ?? ""
        // The leading tag parser can hold whitespace across many events.
        // Count that buffer before accepting or publishing any part of this event.
        guard text.utf8.count + reasoning.utf8.count + buffer.utf8.count
                + thought.utf8.count + fragment.utf8.count < Self.maxResponseBytes else {
            throw NoikosError("Слишком большой ответ.")
        }
        think(thought, options)
        if !fragment.isEmpty {
            content(fragment, options: options, onText: onText)
        }
        guard let rawCalls = delta["tool_calls"], !(rawCalls is NSNull) else { return }
        guard let toolCalls = rawCalls as? [Object] else { throw LocalEngineError.invalidToolCall }
        for (offset, record) in toolCalls.enumerated() {
            let index = record["index"] as? Int ?? offset
            let sizeError = NoikosError("Слишком большой запрос инструмента.")
            guard (0..<12).contains(index) else { throw sizeError }
            var call = calls[index] ?? PartialCall()
            if let id = record["id"] as? String, !id.isEmpty {
                guard call.id.isEmpty || call.id == id else { throw LocalEngineError.invalidToolCall }
                guard id.utf8.count < 300_000 else { throw sizeError }
                call.id = id
            }
            if let function = record["function"] as? Object {
                let name = function["name"] as? String ?? ""
                guard call.name.utf8.count + name.utf8.count < 300_000 else { throw sizeError }
                call.name += name
                if let arguments = function["arguments"], !(arguments is NSNull) {
                    guard let fragment = arguments as? String else { throw LocalEngineError.invalidToolCall }
                    guard call.arguments.utf8.count + fragment.utf8.count < 300_000 else { throw sizeError }
                    call.arguments += fragment
                }
            }
            calls[index] = call
        }
    }

    func reply() throws -> Reply {
        if finishReason == "length" { throw LocalEngineError.outputLimitReached }
        if finishReason == "content_filter" { throw NoikosError("Провайдер ограничил ответ.") }
        let complete = try calls.keys.sorted().map { key -> ToolCall in
            let call = calls[key]!
            guard !call.name.isEmpty, !call.id.isEmpty,
                  let args = (try? JSONSerialization.jsonObject(with: Data((call.arguments.isEmpty ? "{}" : call.arguments).utf8))) as? [String: Any] else {
                throw LocalEngineError.invalidToolCall
            }
            return ToolCall(id: call.id, name: call.name, arguments: args)
        }
        guard !complete.isEmpty || text.contains(where: { !$0.isWhitespace }) else { throw LocalEngineError.emptyReply }
        return Reply(text: text, calls: complete, reasoning: reasoning)
    }
}
