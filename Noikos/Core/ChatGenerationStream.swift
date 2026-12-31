import Foundation

protocol ChatInference: Actor {
    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply
    func unload() async
    func resetConversation() async
}

extension ChatInference {
    func resetConversation() async { await unload() }
}

extension LocalEngine: ChatInference {}
extension LiteRTEngine: ChatInference {}

/// One active runtime per chat, including summary generation and skill editing.
actor OnDeviceEngine: ChatInference {
    private let gguf: any ChatInference
    private let liteRT: any ChatInference
    private var active: (any ChatInference)?

    init(gguf: any ChatInference = LocalEngine(), liteRT: any ChatInference = LiteRTEngine()) {
        self.gguf = gguf
        self.liteRT = liteRT
    }

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        let next = file.pathExtension.lowercased() == "litertlm" ? liteRT : gguf
        if let active, active !== next { await active.unload() }
        try Task.checkCancellation()
        active = next
        return try await next.generate(file: file, family: family, messages: messages, tools: tools,
                                       thinking: thinking, forceTool: forceTool, options: options, onText: onText)
    }

    func resetConversation() async {
        await active?.resetConversation()
    }

    func unload() async {
        let current = active
        active = nil
        await current?.unload()
    }
}

@MainActor
enum ChatGenerationStream {
    static func generate(_ request: GenerationRequest, engine: any ChatInference, messages: [Turn],
                         tools: [ToolSpec], canCompact: Bool, measurement: inout ContextUsage?,
                         hasPreviousReasoning: Bool, updateItem: @escaping ((inout ChatItem) -> Void) -> Void,
                         onUsage: @escaping (Int) -> Void) async throws -> Reply {
        let (stream, sink) = AsyncStream<Event>.makeStream()
        let reader = Task { @MainActor in
            await read(stream, sink: sink, hasPreviousReasoning: hasPreviousReasoning,
                       updateItem: updateItem, onUsage: onUsage)
        }
        let update: @Sendable (String) -> Void = { sink.yield(.text($0)) }
        let options = LocalOptions(contextLimit: request.limit, temperature: request.settings.temperature,
                                   projector: request.projector, onReasoning: { sink.yield(.reasoning($0)) },
                                   onUsage: { sink.yield(.usage($0)) }, autoCompact: canCompact,
                                   onPrefill: { sink.yield(.progress($0, $1)) },
                                   onLoad: { sink.yield(.loading) }, onContext: { sink.yield(.context($0)) },
                                   adapter: request.adapter)
        do {
            let reply: Reply
            if let profile = request.remote {
                reply = try await RemoteEngine.generate(profile: profile, messages: messages, tools: tools, options: options,
                                                       chatBound: request.chatBoundRemote, requiresKey: request.requiresProviderKey, onText: update)
            } else if let model = request.model, let weight = request.weight {
                reply = try await engine.generate(file: weight, family: model.family, messages: messages, tools: tools,
                                                  thinking: request.thinking, forceTool: false, options: options, onText: update)
            } else { throw NoikosError("Выберите модель.") }
            sink.finish()
            _ = await reader.value
            return reply
        } catch {
            sink.finish()
            measurement = await reader.value
            throw error
        }
    }

    enum Event: Sendable {
        case loading, text(String), reasoning(String), usage(Int), progress(Int, Int), context(ContextUsage), publish
    }

    static func read(_ stream: AsyncStream<Event>,
                     sink: AsyncStream<Event>.Continuation, hasPreviousReasoning: Bool,
                     updateItem: ((inout ChatItem) -> Void) -> Void, onUsage: (Int) -> Void) async -> ContextUsage? {
        var measuredContext: ContextUsage?
        var pendingText = ""
        var pendingReasoning = ""
        var pendingDuration: TimeInterval = 0
        var reasoningStart: ContinuousClock.Instant?
        var reasoningState: Bool?
        var receivedThought = false
        var receivedText = false
        var loading = false
        var timer: Task<Void, Never>?

        func finishThought() {
            guard let since = reasoningStart else { return }
            let elapsed = since.duration(to: .now).components
            pendingDuration += Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            reasoningState = false
            reasoningStart = nil
        }

        func publish() {
            guard !pendingText.isEmpty || !pendingReasoning.isEmpty || reasoningState != nil else { return }
            updateItem { item in
                if !pendingText.isEmpty || !pendingReasoning.isEmpty { item.status = nil }
                item.text += pendingText
                item.reasoning += pendingReasoning
                if let reasoningState { item.isReasoning = reasoningState }
                if pendingDuration > 0 { item.reasoningDuration = (item.reasoningDuration ?? 0) + pendingDuration }
            }
            pendingText = ""
            pendingReasoning = ""
            pendingDuration = 0
            reasoningState = nil
        }

        func schedulePublish() {
            guard timer == nil else { return }
            timer = Task {
                do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
                sink.yield(.publish)
            }
        }

        // The producer finishes the stream on every exit. Drain everything
        // before returning, even if the request itself was cancelled.
        defer {
            timer?.cancel()
            finishThought()
            publish()
        }
        for await event in stream {
            switch event {
            case .loading:
                loading = true
                publish()
                updateItem { $0.status = "Загружаю модель…" }
            case let .text(value):
                guard !value.isEmpty else { continue }
                finishThought()
                pendingText += value
                if receivedText {
                    schedulePublish()
                } else {
                    receivedText = true
                    publish()
                }
            case let .reasoning(value):
                guard !value.isEmpty else { continue }
                if !receivedThought && hasPreviousReasoning { pendingReasoning += "\n\n" }
                receivedThought = true
                if reasoningStart == nil { reasoningStart = .now }
                reasoningState = true
                pendingReasoning += value
                schedulePublish()
            case let .usage(tokens):
                onUsage(tokens)
                if loading {
                    loading = false
                    publish()
                    updateItem { $0.status = "Готовлю ответ…" }
                }
            case let .progress(done, total):
                publish()
                updateItem { $0.status = prefillStatus(done: done, total: total, prompt: measuredContext?.tokens) }
            case let .context(value):
                measuredContext = value
            case .publish:
                timer = nil
                publish()
            }
        }
        return measuredContext
    }

    // Both runtimes report just the incoming suffix, after checking the cache.
    nonisolated static func prefillStatus(done: Int, total: Int, prompt: Int?) -> String {
        if done >= total { return "Готовлю ответ…" }
        let label = (prompt ?? total) > total ? "Дополняю контекст" : "Читаю контекст"
        return "\(label) · \(done) из \(total)"
    }
}
