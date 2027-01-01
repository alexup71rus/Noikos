import Foundation

enum PhoneChatTests {
    private static let tools = StudioToolCatalog.groups.flatMap(\.tools)

    /// Input is a synthetic attachment from ToolRecoveryTests.testStudioReplay*.
    /// No connected device or private chat is accessed. Optional GGUF is read-only.
    static func auditSnapshot(_ file: URL, model: URL?) throws {
        struct Fixture: Decodable {
            let family: ModelFamily
            let index: Data
            let rows: [Data]
            let prompts: [String]
            let mcp: Bool?
        }
        let fixture = try PropertyListDecoder().decode(Fixture.self, from: Data(contentsOf: file))
        var rows = try PhoneChat.decode(PhoneSnapshot(index: fixture.index, rows: fixture.rows), catalog: tools)
        for i in rows.indices { rows[i].included = true }
        let issues = rows.enumerated().compactMap { i, row in row.issue.map { "\(i + 1). \($0)" } }
        if !issues.isEmpty { throw NoikosError(issues.joined(separator: "\n")) }
        var altered = fixture.rows
        guard var row = try PropertyListSerialization.propertyList(from: altered[0], format: nil) as? [String: Any],
              var item = row["item"] as? [String: Any] else { throw NoikosError("Invalid simulator row") }
        item["text"] = "Изменённый вопрос"
        row["item"] = item
        altered[0] = try PropertyListSerialization.data(fromPropertyList: row, format: .binary, options: 0)
        var changed = try PhoneChat.decode(PhoneSnapshot(index: fixture.index, rows: altered), catalog: tools)
        changed[0].included = true
        guard changed[0].issue != nil, !changed[0].suitable else {
            throw NoikosError("A changed phone prefix passed the replay check")
        }
        let selection = TrainingSelection(rows)
        guard let dialog = selection.dialogs.first, selection.dialogs.count == 1, dialog.targets.count == fixture.prompts.count,
              dialog.callCount == (fixture.mcp == true ? 1 : 3),
              dialog.targets.count == (fixture.mcp == true ? 3 : 7) else { throw NoikosError("Missing simulator steps") }
        let format = LocalPrompt(family: fixture.family, thinking: false, lfmThinking: false,
                                 lfm3AdditionalTools: fixture.family == .lfm3)
        let menu = try dialog.checkedTools()
        for (n, index) in dialog.targets.enumerated() {
            let tools = dialog.visibleTools(before: index, from: menu)
            let input = try dialog.promptMessages(before: index, visible: tools).map { try $0.turn() }
            let replay = try format.render(system: input.filter { $0.role == "system" },
                                           conversation: input.filter { $0.role != "system" }, tools: tools)
            guard replay.utf8.elementsEqual(fixture.prompts[n].utf8) else {
                throw NoikosError("Simulator prefix mismatch at \(n + 1)")
            }
        }
        print("PASS", fixture.family.rawValue, fixture.prompts.count, "byte-identical simulator prompts")
        if let model {
            let header = try StudioGGUF(url: model)
            guard ModelFamily.studioFamily(architecture: header.architecture) == fixture.family else {
                throw NoikosError("Wrong model for this simulator fixture")
            }
            let frozen = try FrozenTrainingModel(header: header, head: header.trainingHead(), limit: 4096)
            let sequences = try frozen.sequences([dialog], varyTools: true)
            let originals = sequences.filter { !$0.isVariant }
            guard originals.count == dialog.targets.count, sequences.count == originals.count + 1 else {
                throw NoikosError("Incorrect number of training targets")
            }
            for (n, sample) in originals.enumerated() {
                let phoneTokens = try frozen.tokenize(fixture.prompts[n])
                guard phoneTokens == sample.prefix, !sample.target.isEmpty else {
                    throw NoikosError("Simulator token mismatch at \(n + 1)")
                }
            }
            print("PASS", header.architecture, originals.reduce(0) { $0 + $1.prefix.count }, "identical prefix tokens")
        }
    }

    static func connected(bundle: String) async throws {
        let devices = try await PhoneTransfer.wiredDevices()
        guard devices.count == 1, let phone = devices.first else { throw NoikosError("Подключите один iPhone.") }
        let snapshot = try await PhoneTransfer.fetch(from: phone, bundleID: bundle)
        let rows = try PhoneChat.decode(snapshot, catalog: tools)
        // Verify each result against the iPhone's property list, never log the content.
        for (i, row) in rows.enumerated() {
            let raw = try PropertyListSerialization.propertyList(from: snapshot.rows[i * 2 + 1], format: nil)
            guard let item = (raw as? [String: Any])?["item"] as? [String: Any],
                  let steps = item["toolTurns"] as? [[String: Any]],
                  row.messages.count == steps.count + 2, row.messages.last?.text == item["text"] as? String else {
                throw NoikosError("Нарушена структура ответа.")
            }
            for (step, saved) in zip(steps, row.messages.dropFirst()) {
                let calls = step["calls"] as? [[String: Any]] ?? []
                guard saved.role.rawValue == step["role"] as? String,
                      saved.text == step["text"] as? String, saved.resultFor == step["callID"] as? String,
                      saved.introduced == (step["introducedTools"] as? [String] ?? []), saved.calls.count == calls.count else {
                    throw NoikosError("Нарушен порядок вызовов или результат.")
                }
                for (call, imported) in zip(calls, saved.calls) {
                    guard let arguments = call["arguments"] as? Data, imported.id == call["id"] as? String,
                          imported.name == call["name"] as? String,
                          try StudioJSON.encode(JSONSerialization.jsonObject(with: arguments)) ==
                              StudioJSON.encode(imported.toolCall().arguments) else {
                        throw NoikosError("Аргументы вызова не совпадают.")
                    }
                }
            }
        }
        try roundTrip(rows)
        print("PASS iPhone. Pairs", rows.count, "calls", rows.reduce(0) { $0 + $1.callCount },
              "results", rows.flatMap(\.messages).filter { $0.role == .tool }.count,
              "issues", rows.filter { $0.issue != nil }.count)
    }

    static func snapshot(pairs: Int = 2, busy: Bool = false, withMenus: Bool = false, startPair: Int = 0,
                         firstTools: [Turn]? = nil, followUp: ChatGeneration? = nil) throws -> PhoneSnapshot {
        var rows = [Data]()
        var ids = [String]()
        let encoder = PropertyListEncoder()
        let call = ToolCall(id: "c1", name: "fact_search", arguments: ["query": "42"])
        let call2 = ToolCall(id: "c2", name: "fact_search", arguments: ["query": "43"])
        let steps = firstTools ?? [
            Turn(role: "assistant", text: "", calls: [call, call2]),
            Turn(role: "tool", text: "7", callID: call.id),
            Turn(role: "tool", text: "8", callID: call2.id),
            Turn(role: "assistant", text: "", calls: [ToolCall(id: "c3", name: "fact_search", arguments: [:])]),
            Turn(role: "tool", text: "9", callID: "c3")
        ]
        for n in (startPair * 2)..<((startPair + pairs) * 2) {
            var item: [String: Any] = [
                "id": String(format: "00000000-0000-4000-8000-%012d", n + 1),
                "createdAt": Date(timeIntervalSinceReferenceDate: 700_000_000 + Double(n)),
                "user": n.isMultiple(of: 2), "text": String(n),
                "toolTurns": try PropertyListSerialization.propertyList(from: encoder.encode(n == 1 ? steps : []), format: nil),
                "attachments": [], "reasoning": "not-for-training"
            ]
            if n == 3, let followUp {
                item["toolNamesByStep"] = [["weather"]]
                item["generationByStep"] = try PropertyListSerialization.propertyList(from: encoder.encode([followUp]), format: nil)
            } else if withMenus, !n.isMultiple(of: 2) {
                item["toolNamesByStep"] = n == 1 ? [["weather", "fact_search"], ["fact_search"], []] : [["exchange_rates"]]
                item["modelSHA256"] = String(repeating: "a", count: 64)
                let rules = n == 1 ? [ChatGuidance(), ChatGuidance(group: .facts), ChatGuidance(atLimit: true)] : [ChatGuidance()]
                item["guidanceByStep"] = try PropertyListSerialization.propertyList(from: encoder.encode(rules), format: nil)
            } else if withMenus {
                item["utcOffset"] = 10800
            }
            rows.append(try PropertyListSerialization.data(fromPropertyList: ["item": item, "photos": []], format: .binary, options: 0))
            ids.append(UUID().uuidString)
        }
        let index: [String: Any] = ["version": 1, "generating": busy, "rows": ids, "contextStart": 0]
        return PhoneSnapshot(index: try PropertyListSerialization.data(fromPropertyList: index, format: .binary, options: 0), rows: rows)
    }

    private static func checkLongToolChain() throws {
        let source = try snapshot(withMenus: true)
        var rows = source.rows
        guard var row = try PropertyListSerialization.propertyList(from: rows[1], format: nil) as? [String: Any],
              var item = row["item"] as? [String: Any] else { throw NoikosError("Missing phone fixture") }
        let count = 14
        let turns = (1...count).flatMap { number -> [Turn] in
            let call = ToolCall(name: "fact_search", arguments: ["query": "Раздел \(number)"])
            return [Turn(role: "assistant", text: "", calls: [call]), Turn(role: "tool", text: "Раздел найден", callID: call.id)]
        }
        let encoder = PropertyListEncoder()
        item["toolTurns"] = try PropertyListSerialization.propertyList(from: encoder.encode(turns), format: nil)
        item["toolNamesByStep"] = Array(repeating: ["fact_search"], count: count + 1)
        item["guidanceByStep"] = try PropertyListSerialization.propertyList(
            from: encoder.encode(Array(repeating: ChatGuidance(group: .facts), count: count + 1)), format: nil)
        row["item"] = item
        rows[1] = try PropertyListSerialization.data(fromPropertyList: row, format: .binary, options: 0)
        let imported = try PhoneChat.decode(PhoneSnapshot(index: source.index, rows: rows), catalog: tools)
        guard let record = imported.first, record.callCount == count, record.issue == nil,
              record.toolNames(before: record.messages.count - 1) == ["fact_search"] else {
            throw NoikosError("A long phone tool chain lost its recorded menu")
        }
    }

    static func run() throws {
        try checkLongToolChain()
        try checkArticleImport()
        try checkSavedArticleImport()
        try checkDecisions()
        try checkHistoryCompaction()
        try checkReopenedGroup()
        let source = try snapshot()
        let rows = try PhoneChat.decode(source, catalog: tools)
        guard rows.count == 2, rows[1].phone?.previousID == rows.first?.id, rows[0].callCount == 3,
              rows[0].messages.compactMap(\.resultFor) == ["c1", "c2", "c3"],
              rows.allSatisfy({ !$0.suitable && $0.issue == nil }),
              try !String(decoding: JSONEncoder().encode(rows), as: UTF8.self).contains("not-for-training"),
              (try? PhoneChat.decode(snapshot(busy: true), catalog: tools)) == nil,
              (try? PhoneChat.decode(PhoneSnapshot(index: source.index, rows: source.rows.dropLast()), catalog: tools)) == nil else {
            throw NoikosError("Phone import validation failed")
        }
        let unknown = try PhoneChat.decode(source, catalog: [])
        guard unknown[0].issue != nil && unknown[0].callCount == 3 else { throw NoikosError("Unknown calls must survive") }
        try checkFailedToolResponses()
        try checkContinuation(source)
        try checkIncompletePairs()
        var detailed = try PhoneChat.decode(snapshot(withMenus: true), catalog: tools)
        for i in detailed.indices { detailed[i].included = true }
        guard let combined = TrainingSelection(detailed).dialogs.first,
              combined.phone?.modelSHA256 == String(repeating: "a", count: 64),
              combined.messages.count == 9 else { throw NoikosError("Missing new chat metadata") }
        let expected = [["weather", "fact_search"], ["fact_search"], [], ["exchange_rates"]]
        for dialog in [combined, try WireFormat.decode(WireFormat.wire(combined), defaults: [], origin: nil)] {
            let specs = try dialog.checkedTools()
            let actual = dialog.messages.indices.filter { dialog.messages[$0].role == .assistant }.map {
                dialog.visibleTools(before: $0, from: specs).map(\.name)
            }
            guard actual == expected else { throw NoikosError("Tool visibility changed on replay or export") }
            let second = try dialog.trial(before: 4, adapter: URL(fileURLWithPath: "/tmp/test"), scale: 1)
            let final = dialog.promptMessages(before: 6, visible: [])
            guard second.messages.first?.text.contains("Память") == true,
                  second.messages.first?.text.hasPrefix(ChatGuidance.base) == true,
                  second.messages[1].utcOffset == 10800,
                  final.first?.text.contains("Лимит вызовов") == true,
                  final.filter({ $0.role == .tool }).count == 3 else {
                throw NoikosError("Per-step phone guidance or clock lost")
            }
        }
        var legacy = rows[0]
        legacy.included = true
        let mixed = TrainingSelection([legacy, detailed[1]]).dialogs
        guard mixed.count == 1, mixed[0].messages.compactMap(\.availableTools)
                == [["fact_search"], ["fact_search"], ["fact_search"], ["exchange_rates"]],
              legacy.messages.allSatisfy({ $0.availableTools == nil }) else {
            throw NoikosError("Later tools leaked into a previous phone request")
        }
        var edited = detailed[0]
        let resultID = edited.messages[2].id
        edited.setIntroduction(of: "weather", by: resultID, enabled: true)
        guard edited.toolNames(before: 1) == ["fact_search"],
              edited.toolNames(before: 4) == ["fact_search", "weather"],
              edited.toolNames(before: 6) == ["weather"] else {
            throw NoikosError("An edited result did not update the recorded menus")
        }
        edited.setIntroduction(of: "weather", by: resultID, enabled: false)
        guard edited.toolNames(before: 1).contains("weather") else {
            throw NoikosError("An unrestricted tool is missing before the first result")
        }
        let older = legacy.promptMessages(before: 1, visible: try legacy.checkedTools())
        guard older.first?.text.hasPrefix(ChatGuidance.base) == true, legacy.messages.first?.role == .user else {
            throw NoikosError("Legacy context is missing or stored as chat content")
        }
        var bare = StudioRecord(messages: [.init(role: .user, text: "42"),
                                             .init(role: .assistant, text: #"{"name":"fact_search","arguments":{}}"#)],
                                tools: legacy.tools)
        guard (try? bare.check()) == nil else { throw NoikosError("Tool-shaped JSON accepted as training text") }
        var promise = bare
        promise.messages[1].text = "Начну поиск по базе."
        guard (try? promise.check()) == nil else { throw NoikosError("Empty promise accepted as training text") }
        promise.messages[1].text = "Уточню, что входит в комплект.\n- Насос\n- Ключ"
        try promise.check()
        promise.messages[1].text = "Что уточнить?"
        try promise.check()
        bare.messages[0].text = "JSON"
        try bare.check()
        bare.messages.insert(.init(role: .system, text: "custom"), at: 0)
        guard bare.promptMessages(before: 2, visible: []).map(\.text) == ["custom", "JSON"] else {
            throw NoikosError("Explicit system instruction changed")
        }
        try roundTrip(rows)
    }

    private static func checkDecisions() throws {
        let catalog = tools.filter { ["web_read", "web_search", "weather"].contains($0.name) }
        let call = StudioCall(name: "weather", arguments: #"{"city":"Тула"}"#)
        var row = StudioRecord(messages: [
            .init(role: .user, text: "В Туле"),
            .init(role: .assistant, calls: [call], guidance: .init(), availableTools: ["weather"], generation: .init(.repair)),
            .init(role: .tool, text: "Снег", resultFor: call.id),
            .init(role: .assistant, text: "Снег.", guidance: .init(), availableTools: ["web_search", "web_read"])
        ], tools: catalog)
        var step = ChatGeneration(.model)
        step.recordMenu([CoreToolSpecs.webSearch(hasSearchProvider: false)])
        row.messages[3].generation = step
        var wireRow = row
        wireRow.messages[2].cardFallback = .result
        let encoded = try WireFormat.jsonl([wireRow])
        let historic = String(decoding: encoded, as: UTF8.self)
        guard ["generation", "guidance", "card_fallback"].allSatisfy({ historic.contains("\"supergem_\($0)\"") }) else {
            throw NoikosError("An older Studio release cannot read the exported metadata")
        }
        let restored = try WireFormat.decode(WireFormat.wire(wireRow), defaults: [], origin: nil)
        let alternate = historic.replacingOccurrences(of: "\"supergem_", with: "\"noikos_")
        let reimported = WireFormat.parse(alternate).first
        guard restored.messages[2].cardFallback == .result,
              reimported?.messages[2].cardFallback == .result,
              reimported?.messages[1].guidance == restored.messages[1].guidance,
              reimported?.messages[3].generation == restored.messages[3].generation else {
            throw NoikosError("Exchange import lost metadata across namespace variants")
        }
        let menu = restored.visibleTools(before: 3, from: try restored.checkedTools())
        let prefix = restored.promptMessages(before: 3, visible: menu)
        guard restored.targets == [3], prefix.last?.text == "Снег", prefix[2].calls.first?.id == call.id,
              menu.count == 1, menu[0].summary == CoreToolSpecs.webSearch(hasSearchProvider: false).summary,
              try ToolVariation.menu(for: restored, tools: restored.checkedTools()) == nil else {
            throw NoikosError("A repair leaked into supervision or the menu was restored incorrectly")
        }
        row.messages[1].availableTools = []
        guard row.toolNames(before: 1).isEmpty, (try? row.check()) == nil else {
            throw NoikosError("A reference call must not enable an unavailable tool")
        }
        let item = StudioRecord(messages: [.init(role: .user, text: "Прогноз"),
                                            .init(role: .assistant, text: "Для какого города?", generation: .init(.automatic))])
        guard TrainingSelection([item]).dialogs.isEmpty else { throw NoikosError("App-only response was supervised") }

        row.messages[1].availableTools = ["weather"]
        row.messages[2].text = String(repeating: "снег ", count: 1600)
        var later = ChatGeneration(.model)
        later.historyCount = 1
        later.briefBeforeDepth = 0
        row.messages += [.init(role: .user, text: "А завтра?"),
                         .init(role: .assistant, text: "Проверим.", generation: later)]
        let history = row.promptMessages(before: 5, visible: menu)
        guard history.first(where: { $0.role == .tool })?.text == ChatReplay.excerpt(row.messages[2].text, bytes: 1024),
              row.promptMessages(before: 5, visible: []).allSatisfy({ $0.role != .tool }) else {
            throw NoikosError("Past tool evidence was not clipped like on the device")
        }
        var card = row
        card.messages[3] = .init(role: .assistant, generation: .init(.automatic))
        try card.check()
        guard card.targets == [5],
              card.promptMessages(before: 5, visible: menu).dropLast().last?.text == "Карточка показана.",
              card.promptMessages(before: 5, visible: []).map(\.role) == [.system, .user] else {
            throw NoikosError("A card-only answer must be replayed like the phone and never supervised")
        }
        var skipped = card
        skipped.messages.insert(contentsOf: [.init(role: .user, text: "Раньше"), .init(role: .assistant, text: "Тула")], at: 0)
        guard skipped.promptMessages(before: 7, visible: []).dropFirst().map(\.text) == ["Раньше", "Тула", "А завтра?"] else {
            throw NoikosError("A skipped card displaced the last visible exchange")
        }
        card.messages[3].generation = .init(.model)
        guard (try? card.check()) == nil else { throw NoikosError("An empty model answer was accepted") }
        row.messages[5].generation?.historyCount = 0
        guard row.promptMessages(before: 5, visible: menu).map(\.role) == [.system, .user] else {
            throw NoikosError("Retired history was replayed")
        }
    }

    private static func checkHistoryCompaction() throws {
        let call = ToolCall(name: "mcp_call", arguments: ["server": "test", "tool": "report", "arguments": [:]])
        func report(_ padding: Int, number: Int = 1701) throws -> String {
            try toolJSON(["content": [["type": "text", "text": String(repeating: "a", count: padding)]],
                          "structuredContent": ["number": number]])
        }
        let padding = 5795 - (try report(0)).utf8.count
        let menu = try tools.filter { $0.name == "weather" }.map { try $0.spec() }
        let instruction = ChatGuidance().instruction(tools: menu, prefix: [ChatGuidance.base])
        let expected = [
            Turn(role: "system", text: instruction),
            Turn(role: "user", text: "0", sentAt: Date(timeIntervalSinceReferenceDate: 700_000_000)),
            Turn(role: "assistant", text: "", calls: [call]),
            Turn(role: "tool", text: #"{"structuredContent":{"number":1701},"truncated":true}"#, callID: call.id),
            Turn(role: "assistant", text: "1"),
            Turn(role: "user", text: "2", sentAt: Date(timeIntervalSinceReferenceDate: 700_000_002))
        ]
        var followUp = ChatGeneration(.model)
        followUp.historyCount = 1
        followUp.fingerprint = ChatReplay.fingerprint(expected, tools: menu)
        func imported(_ number: Int) throws -> [StudioRecord] {
            let turns = [Turn(role: "assistant", text: "", calls: [call]),
                         Turn(role: "tool", text: try report(padding, number: number), callID: call.id)]
            return try PhoneChat.decode(snapshot(firstTools: turns, followUp: followUp), catalog: tools)
        }
        var rows = try imported(1701)
        for i in rows.indices { rows[i].included = true }
        let selection = TrainingSelection(rows)
        guard rows.allSatisfy(\.suitable), selection.dialogs.count == 1, selection.includedCount == 2,
              rows[0].promptMessages(before: 3, visible: []).last?.text == (try report(padding)),
              try imported(1702)[1].issue != nil else {
            throw NoikosError("MCP replay lost structured fields, rewrote active evidence or accepted a changed result")
        }

        let read = StudioCall(name: "library_read", arguments: #"{"path":"report","offset":19}"#)
        let body = String(repeating: "Описание. ", count: 260) + "\nТемпература 27 градусов"
        let document = try toolJSON(["path": "report", "source": "test", "text": body, "next_offset": NSNull()])
        followUp.briefBeforeDepth = 0
        let row = StudioRecord(messages: [
            .init(role: .user, text: "Температура"), .init(role: .assistant, calls: [read]),
            .init(role: .tool, text: document, resultFor: read.id), .init(role: .assistant, text: "27"),
            .init(role: .user, text: "Где?"), .init(role: .assistant, text: "В отчёте.", generation: followUp)
        ])
        let prompt = row.promptMessages(before: 5, visible: menu)
        guard let page = prompt.first(where: { $0.role == .tool }), page.text.utf8.count <= 1024,
              let fields = try JSONSerialization.jsonObject(with: Data(page.text.utf8)) as? [String: Any],
              let prefix = fields["text"] as? String, body.hasPrefix(prefix),
              fields["next_offset"] as? Int == 19 + prefix.count,
              (fields["relevant_excerpt"] as? [String: Any])?["text"] as? String == "Температура 27 градусов" else {
            throw NoikosError("Document replay lost its quote or continuation offset")
        }

        let catalog = StudioCall(name: SkillCatalogSpecs.listingName)
        let live = StudioCall(name: ToolSpec.activationName)
        let other = StudioCall(name: ToolSpec.activationName)
        followUp.liveCardDepth = 1
        followUp.liveActivationIndex = 0
        followUp.keepCardCatalog = true
        var card = StudioRecord(messages: [
            .init(role: .user, text: "Покажи карточку"),
            .init(role: .assistant, calls: [catalog]), .init(role: .tool, text: "Список", resultFor: catalog.id),
            .init(role: .assistant, calls: [live, other]),
            .init(role: .tool, text: "Другая", resultFor: other.id),
            .init(role: .tool, text: "Нужная", resultFor: live.id, introduced: ["render_card"]),
            .init(role: .assistant, text: "Готово"), .init(role: .user, text: "Измени"),
            .init(role: .assistant, text: "Готово", generation: followUp)
        ])
        let retained = card.promptMessages(before: 8, visible: menu)
        card.messages[8].generation?.liveCardDepth = nil
        guard retained.flatMap(\.calls).map(\.id) == [catalog.id, live.id],
              retained.compactMap(\.resultFor) == [catalog.id, live.id],
              retained.flatMap(\.introduced) == ["render_card"],
              card.promptMessages(before: 8, visible: menu).flatMap(\.calls).isEmpty else {
            throw NoikosError("Card history kept the wrong activation or a stale catalog")
        }
    }

    private static func checkReopenedGroup() throws {
        let menu = tools.filter { [ToolSpec.loaderName, "fact_delete"].contains($0.name) }
        let loader = ChatToolCatalog.loader(categories: [.factEditing])
        var step = ChatGeneration(.model)
        step.recordMenu([loader])
        let call = StudioCall(id: "same", name: ToolSpec.loaderName, arguments: #"{"category":"Редактирование памяти"}"#)
        let first = StudioRecord(messages: [
            .init(role: .user, text: "Как редактировать факт?"),
            .init(role: .assistant, calls: [call], guidance: .init(), availableTools: [loader.name], generation: step),
            .init(role: .tool, text: "Группа доступна.", resultFor: call.id, introduced: ["fact_delete"]),
            .init(role: .assistant, text: "Выберите факт.", guidance: .init(),
                  availableTools: [loader.name, "fact_delete"], generation: step)
        ], tools: menu, phone: PhoneOrigin(chatID: UUID()))
        var next = first
        next.id = UUID()
        next.phone?.previousID = first.id
        next.messages[0].text = "А другой?"
        guard let dialog = TrainingSelection([first, next]).dialogs.last, dialog.messages.count == 8 else {
            throw NoikosError("Repeated group loading split a mobile dialog")
        }
        let specs = try dialog.checkedTools()
        let visible = dialog.visibleTools(before: 7, from: specs)
        let prompt = dialog.promptMessages(before: 7, visible: visible)
        let format = LocalPrompt(family: .lfm3, thinking: false, lfmThinking: false, lfm3AdditionalTools: true)
        let text = try format.render(system: [prompt[0].turn()], conversation: prompt.dropFirst().map { try $0.turn() }, tools: visible)
        guard dialog.toolNames(before: 5) == [loader.name],
              prompt.filter({ !$0.introduced.isEmpty }).count == 1,
              text.components(separatedBy: "<additional_tools>").count == 2,
              !text.contains("Документы"), text.components(separatedBy: "<additional_tools>").first?.contains("fact_delete") == false else {
            throw NoikosError("LFM3 tool declaration leaked into the wrong round")
        }
        next.messages[1].calls[0].arguments = #"{"category":"Документы"}"#
        guard (try? next.check()) == nil else { throw NoikosError("Disabled category accepted") }
    }

    private static func checkArticleImport() throws {
        let url = "https://example.org/article"
        let call = ToolCall(name: "web_read", arguments: ["url": url])
        let steps = [Turn(role: "assistant", text: "", calls: [call]),
                     Turn(role: "tool", text: "An article.", callID: call.id)]
        let source = try snapshot(pairs: 1)
        func row(_ n: Int, _ text: String) throws -> Data {
            let original = try PropertyListSerialization.propertyList(from: source.rows[n], format: nil)
            guard var item = (original as? [String: Any])?["item"] as? [String: Any] else {
                throw NoikosError("Missing chat item")
            }
            item["text"] = text
            if n == 1 {
                item["toolNamesByStep"] = [["web_search", "web_read"], []]
                item["toolTurns"] = try PropertyListSerialization.propertyList(
                    from: PropertyListEncoder().encode(steps), format: nil)
            }
            return try PropertyListSerialization.data(fromPropertyList: ["item": item], format: .binary, options: 0)
        }
        let packet = try PhoneSnapshot(index: source.index, rows: [row(0, "Прочитай " + url), row(1, "Статья.")])
        guard let imported = try PhoneChat.decode(packet, catalog: tools).first,
              imported.issue == nil, imported.messages.count == 4, imported.targets == [3],
              imported.toolNames(before: 1) == ["web_search", "web_read"],
              imported.toolNames(before: 3).isEmpty,
              imported.messages[1].calls.first?.id == call.id, imported.messages[2].resultFor == call.id,
              imported.messages[2].text == "An article." else { throw NoikosError("Article tool import failed") }
        try imported.check()
    }

    private static func checkSavedArticleImport() throws {
        let question = "Без интернета. Как создать резервную копию?"
        let sentAt = Date(timeIntervalSinceReferenceDate: 700_000_000)
        let reference = ArticleLinks.reference(URL(string: "https://example.org/help")!)
        let search = ToolCall(name: "web_search", arguments: ["query": "резервная копия"])
        let read = ToolCall(name: "web_read", arguments: ["url": reference])
        let more = ToolCall(name: "web_read", arguments: ["url": reference, "offset": 120])
        let turns = [
            Turn(role: "assistant", text: "", calls: [search]),
            Turn(role: "tool", text: "Noikos Search\n\n[1] Справка\n\(reference) · example.org\nРезервная копия.",
                 callID: search.id, introducedTools: ["web_read"]),
            Turn(role: "assistant", text: "", calls: [read]),
            Turn(role: "tool", text: "Создайте копию.\n\nnext_offset: 120", callID: read.id),
            Turn(role: "assistant", text: "", calls: [more]),
            Turn(role: "tool", text: "Затем проверьте копию.", callID: more.id)
        ]
        let reader = CoreToolSpecs.savedWebRead(allowFresh: false)
        let menus = [[CoreToolSpecs.localSearch], [CoreToolSpecs.localSearch, reader], [reader], [reader]]
        let guidance = [ChatGuidance(group: .web, reader: .needsSavedLink),
                        ChatGuidance(group: .web, savedSearchReadAttempted: false),
                        ChatGuidance(group: .web, savedSearchReadAttempted: true),
                        ChatGuidance(group: .web, savedSearchReadAttempted: true)]
        var generations = [ChatGeneration]()
        for (index, menu) in menus.enumerated() {
            var step = ChatGeneration(.model)
            step.recordMenu(menu)
            let system = guidance[index].instruction(tools: menu, prefix: [ChatGuidance.base])
            let prompt = [Turn(role: "system", text: system), Turn(role: "user", text: question, sentAt: sentAt)] +
                turns.prefix(index * 2)
            step.fingerprint = ChatReplay.fingerprint(prompt, tools: menu)
            generations.append(step)
        }
        let source = try snapshot(pairs: 1, firstTools: turns)
        var rows = source.rows
        for index in rows.indices {
            let decoded = try PropertyListSerialization.propertyList(from: rows[index], format: nil)
            guard var item = (decoded as? [String: Any])?["item"] as? [String: Any] else {
                throw NoikosError("Missing chat item")
            }
            item["text"] = index == 0 ? question : "Создайте резервную копию и проверьте её."
            if index == 0 { item["createdAt"] = sentAt }
            if index == 1 {
                item["toolNamesByStep"] = menus.map { $0.map(\.name) }
                item["guidanceByStep"] = try PropertyListSerialization.propertyList(from: PropertyListEncoder().encode(guidance), format: nil)
                item["generationByStep"] = try PropertyListSerialization.propertyList(from: PropertyListEncoder().encode(generations), format: nil)
            }
            rows[index] = try PropertyListSerialization.data(fromPropertyList: ["item": item], format: .binary, options: 0)
        }
        let packet = PhoneSnapshot(index: source.index, rows: rows)
        guard let imported = try PhoneChat.decode(packet, catalog: tools).first else {
            throw NoikosError("Missing saved article import")
        }
        if let issue = imported.issue { throw NoikosError("Saved article import: " + issue) }
        guard
              imported.targets == [1, 3, 5, 7], imported.messages[2].introduced == ["web_read"],
              imported.targets.map({ imported.toolNames(before: $0) }) == menus.map({ $0.map(\.name) }) else {
            throw NoikosError("Saved article menus changed on import")
        }
        try imported.check()
        var invented = imported
        invented.messages[5].calls[0].arguments = #"{"url":"page-1234567890abcdef","offset":120}"#
        guard (try? invented.check()) == nil else { throw NoikosError("Reader accepted an ID absent from search results") }
    }

    private static func checkContinuation(_ source: PhoneSnapshot) throws {
        var blobs = source.rows
        for (index, fields) in [(1, ["interruption": "outputLimit"] as [String: Any]), (2, ["continuesPrevious": true])] {
            let plist = try PropertyListSerialization.propertyList(from: blobs[index], format: nil)
            guard var envelope = plist as? [String: Any], var item = envelope["item"] as? [String: Any] else {
                throw NoikosError("Invalid phone test fixture")
            }
            item.merge(fields) { _, value in value }
            envelope["item"] = item
            blobs[index] = try PropertyListSerialization.data(fromPropertyList: envelope, format: .binary, options: 0)
        }
        var rows = try PhoneChat.decode(PhoneSnapshot(index: source.index, rows: blobs), catalog: tools)
        for i in rows.indices { rows[i].included = true }
        guard rows.count == 2, rows.allSatisfy({ $0.issue != nil && !$0.suitable }),
              TrainingSelection(rows).includedCount == 0 else {
            throw NoikosError("A truncated answer or its continuation was accepted without review")
        }
    }

    private static func checkIncompletePairs() throws {
        let source = try snapshot(pairs: 4)
        let original = try PhoneChat.decode(source, catalog: tools)
        for unavailableIndex in [0, 3] {
            let gap = unavailableIndex / 2
            let following = gap + 1
            var blobs = source.rows
            func update(_ index: Int, with fields: [String: Any]) throws {
                let plist = try PropertyListSerialization.propertyList(from: blobs[index], format: nil)
                guard var envelope = plist as? [String: Any], var item = envelope["item"] as? [String: Any] else {
                    throw NoikosError("Invalid phone test fixture")
                }
                item.merge(fields) { _, value in value }
                envelope["item"] = item
                blobs[index] = try PropertyListSerialization.data(fromPropertyList: envelope, format: .binary, options: 0)
            }

            try update(unavailableIndex, with: ["unavailable": true, "text": "Сообщение недоступно."])
            var generation = ChatGeneration(.model)
            var prompt = try original[following].promptMessages(before: 1, visible: []).map { try $0.turn() }
            if unavailableIndex.isMultiple(of: 2) {
                prompt[0].text = prompt[0].text.replacingOccurrences(of: "Ты Noikos", with: "Ты SuperGem")
            }
            generation.fingerprint = ChatReplay.fingerprint(prompt, tools: [])
            let steps = try PropertyListSerialization.propertyList(
                from: PropertyListEncoder().encode([generation]), format: nil
            )
            try update(following * 2 + 1, with: ["generationByStep": steps])

            var rows = try PhoneChat.decode(PhoneSnapshot(index: source.index, rows: blobs), catalog: tools)
            let survivor = unavailableIndex.isMultiple(of: 2) ? rows[gap].messages.last : rows[gap].messages.first
            let originalSurvivor = unavailableIndex.isMultiple(of: 2) ? original[gap].messages.last : original[gap].messages.first
            guard rows.map(\.id) == original.map(\.id), rows.map({ $0.phone?.chatID }) == original.map({ $0.phone?.chatID }),
                  survivor?.id == originalSurvivor?.id, survivor?.text == originalSurvivor?.text,
                  rows[gap].callCount == original[gap].callCount,
                  rows[gap].messages.compactMap(\.resultFor) == original[gap].messages.compactMap(\.resultFor),
                  rows[gap].issue != nil, rows[gap].phone?.previousID == nil,
                  rows[following].issue == nil, rows[following].phone?.previousID == nil,
                  rows[following + 1].phone?.previousID == rows[following].id else {
                throw NoikosError("Incomplete import lost surviving data, stable IDs or a context boundary")
            }
            for i in rows.indices { rows[i].included = true }
            let selection = TrainingSelection(rows)
            guard !rows[gap].suitable, selection.includedCount == rows.count - 1,
                  selection.dialogs.allSatisfy({ dialog in
                      dialog.messages.allSatisfy { $0.text != "Сообщение недоступно." }
                  }) else {
                throw NoikosError("An incomplete phone exchange entered training")
            }
        }
    }

    private static func checkFailedToolResponses() throws {
        let reason = "Модель не завершила ответ."
        let notice = "Не удалось завершить ответ. " + reason
        let activity: [String: Any] = ["name": "Проверка вызова", "failed": true, "result": reason,
                                       "detail": "activity-not-for-training"]
        let legacy: [String: Any] = ["activities": [activity], "text": notice]
        let quoted = legacy.merging(["toolNamesByStep": [["fact_search"]]]) { _, new in new }
        let cases: [(name: String, fields: [String: Any], needsReview: Bool)] = [
            ("legacy failure after tool calls", legacy, true),
            ("explicit failure marker", ["toolResponseFailed": true, "text": "Ответ недоступен."], true),
            ("successful retry", ["activities": [activity], "text": "Готово."], false),
            ("quoted notice after a retry", quoted, false),
            ("notice without a failed validation", ["text": notice], false)
        ]
        let source = try snapshot(pairs: cases.count)
        var blobs = source.rows
        for (index, fixture) in cases.enumerated() {
            let reply = index * 2 + 1
            let plist = try PropertyListSerialization.propertyList(from: blobs[reply], format: nil)
            guard var envelope = plist as? [String: Any], var item = envelope["item"] as? [String: Any] else {
                throw NoikosError("Invalid phone test fixture")
            }
            item.merge(fixture.fields) { _, value in value }
            envelope["item"] = item
            blobs[reply] = try PropertyListSerialization.data(fromPropertyList: envelope, format: .binary, options: 0)
        }
        var imported = try PhoneChat.decode(PhoneSnapshot(index: source.index, rows: blobs), catalog: tools)
        guard imported.count == cases.count, imported.first?.callCount == 3 else {
            throw NoikosError("The failure import lost replies or executed tool calls")
        }
        for (index, fixture) in cases.enumerated() {
            imported[index].included = true
            guard (imported[index].issue != nil) == fixture.needsReview,
                  imported[index].suitable == !fixture.needsReview,
                  imported[index].messages.last?.text == fixture.fields["text"] as? String else {
                throw NoikosError("Phone import mishandled \(fixture.name)")
            }
        }
        let selection = TrainingSelection(imported)
        guard selection.includedCount == cases.filter({ !$0.needsReview }).count,
              try !String(decoding: JSONEncoder().encode(imported), as: UTF8.self).contains("activity-not-for-training") else {
            throw NoikosError("A phone failure or its activity details leaked into training data")
        }
    }

    private static func roundTrip(_ rows: [StudioRecord]) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = try StudioLibrary(root: root)
        let index = try db.index()
        try db.insertPhoneRows(Array(rows.prefix(1)), updating: index)
        let more = try PhoneImport(rows, library: db)
        guard more.existingDataset == index.active, more.additions == Array(rows.dropFirst()) else {
            throw NoikosError("Import did not recognize a continuation")
        }
        if !more.additions.isEmpty { try db.insertPhoneRows(more.additions, updating: index) }
        let reopened = try StudioLibrary(root: root)
        let preview = try PhoneImport(rows, library: reopened)
        guard try reopened.rows(index.active) == rows, preview.additions.isEmpty, preview.existingDataset == index.active,
              (try? reopened.insertPhoneRows(rows, updating: index)) == nil,
              try reopened.rows(index.active) == rows else { throw NoikosError("Import or deduplication changed the chat") }
        print("PASS phone import, tools, results, restart, duplicate protection.")
    }
}
