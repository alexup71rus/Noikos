import Foundation

enum AttemptTests {
    @MainActor static func run() throws {
        try review()
        try repair()
        try history()
        try importedHistory()
        try brokenLinks()
        try reimportedHistory()
    }

    private static func review() throws {
        let legacy = StudioRecord(messages: [.init(role: .user, text: "100"), .init(role: .assistant, text: "200")])
        var row = try JSONDecoder().decode(StudioRecord.self, from: JSONEncoder().encode(legacy))
        try row.review(.rejected)
        try expect(row == legacy && row.suitable, "старая запись сохраняет доступность для обучения")

        row.attempt = ChatAttempt(model: "x_01")
        try expect(!row.suitable, "ответ ожидает решения")
        try row.review(.rejected)
        try expect(row.attempt?.review == .rejected && !row.suitable && row.messages == legacy.messages,
                   "отклонённый ответ сохраняется в истории")
        try row.review(.approved)
        try expect(row.attempt?.review == .approved && row.suitable, "одобренный ответ подходит для обучения")
        row.included = false
        try expect(!row.suitable, "отдельная настройка включения учитывается после одобрения")
    }

    private static func repair() throws {
        let tool = StudioTool(name: "x_01", summary: "1", parameters: """
        {"type":"object","properties":{"x":{"type":"integer"}},"required":["x"],"additionalProperties":false}
        """)
        var row = StudioRecord(
            messages: [.init(role: .user, text: "100"),
                       .init(role: .assistant, calls: [.init(name: tool.name, arguments: #"{"x":true}"#)])],
            tools: [tool], attempt: ChatAttempt(model: "x_01")
        )
        try expect((try? row.review(.approved)) == nil && row.issue != nil && row.attempt?.review == .pending,
                   "булево значение не может заменить число в аргументе")
        try row.review(.rejected)
        try expect(row.attempt?.review == .rejected && !row.suitable, "невалидный ответ можно отклонить")

        row.attempt?.failure = "1"
        row.attempt?.originalMessages = row.messages
        try expect((try? row.review(.edited)) == nil && row.attempt?.failure == "1",
                   "неудачная правка сохраняет ошибку")
        row.messages[1].calls[0].arguments = #"{"x":2}"#
        try expect((try? row.review(.approved)) == nil && row.issue == nil && row.attempt?.review == .rejected,
                   "прошедшая проверку структура не отменяет ошибку генерации")
        try row.review(.edited)
        let reopened = try JSONDecoder().decode(StudioRecord.self, from: JSONEncoder().encode(row))
        try expect(reopened == row && reopened.suitable && reopened.attempt?.review == .edited &&
                   reopened.attempt?.failure == nil && reopened.attempt?.originalMessages?.last?.calls.first?.arguments == #"{"x":true}"#,
                   "сохраняются правка, исходный ответ и результат проверки")

        let exported = try WireFormat.jsonl([reopened])
        row.attempt = nil
        let baseline = try WireFormat.jsonl([row])
        try expect(exported == baseline, "в JSONL попадают только исправленные сообщения и схемы")
    }

    private static func history() throws {
        var chain = [StudioRecord]()
        for i in 1...3 {
            var row = StudioRecord(messages: [.init(role: .user, text: "\(i)"), .init(role: .assistant, text: "\(i)")],
                                   attempt: ChatAttempt(model: "x", previousID: chain.last?.id))
            try row.review(.approved)
            chain.append(row)
        }
        let all = TrainingSelection(chain)
        try expect(all.includedCount == 3 && all.dialogs.count == 1 && all.dialogs[0].messages == chain.flatMap(\.messages),
                   "история сохраняется одним диалогом")
        var sibling = chain[2]
        sibling.id = UUID()
        sibling.attempt?.previousID = chain[0].id
        let branches = TrainingSelection([chain[2], sibling, chain[1], chain[0]])
        try expect(branches.includedCount == 4 && branches.dialogs.map(\.id) == [chain[2].id, sibling.id] &&
                   branches.dialogs.first?.messages == chain.flatMap(\.messages) &&
                   branches.dialogs.last?.messages == chain[0].messages + sibling.messages,
                   "обе одобренные ветки старого чата собираются по связям")
        try chain[1].review(.rejected)
        let split = TrainingSelection(Array(chain.reversed()))
        try expect(split.dialogs == [chain[0]] && split.disconnected == [chain[2].id] && split.includedCount == 1,
                   "исключённый ответ не попадает в историю следующего")
        var failed = chain[0]
        failed.attempt?.failure = "x"
        failed.attempt?.originalMessages = failed.messages
        failed.messages[0].text = "0"
        failed.messages[1].id = UUID()
        try expect((try? failed.review(.edited)) == nil, "правка только запроса не снимает ошибку")
    }

    private static func importedHistory() throws {
        let chat = UUID()
        let firstTool = StudioTool(name: "first", summary: "first", parameters: #"{"type":"object"}"#)
        let secondTool = StudioTool(name: "second", summary: "second", parameters: #"{"type":"object"}"#)
        let laterTool = StudioTool(name: "later", summary: "later", parameters: #"{"type":"object"}"#)
        func turn(_ question: String, tool: StudioTool, introduced: [StudioTool] = [],
                  previous: UUID? = nil, chatID: UUID? = nil) -> StudioRecord {
            let call = StudioCall(id: "reused", name: tool.name)
            return StudioRecord(
                messages: [.init(role: .user, text: question), .init(role: .assistant, calls: [call]),
                           .init(role: .tool, text: "result \(question)", resultFor: call.id, introduced: introduced.map(\.name)),
                           .init(role: .assistant, text: "answer \(question)")],
                tools: [tool] + introduced, phone: .init(chatID: chatID ?? chat, previousID: previous)
            )
        }
        let first = turn("first", tool: firstTool, introduced: [laterTool])
        let unrelated = turn("unrelated", tool: firstTool, chatID: UUID())
        var next = turn("next", tool: secondTool, introduced: [laterTool], previous: first.id)
        let selected = TrainingSelection([unrelated, next, first])
        let joined = selected.dialogs.last
        try expect(selected.includedCount == 3 && selected.dialogs.map(\.id) == [unrelated.id, next.id] &&
                   joined?.messages.map(\.id) == (first.messages + next.messages).map(\.id) &&
                   joined?.tools.map(\.name) == ["first", "later", "second"],
                   "импорт объединяет выбранную историю и сохраняет идентификаторы сообщений")
        try expect(joined?.messages[2].introduced == [laterTool.name] &&
                   joined?.messages[6].introduced == [laterTool.name] && joined?.messages[6].resultFor == joined?.messages[5].calls.first?.id &&
                   joined?.messages[6].resultFor != first.messages[2].resultFor && next.messages[2].resultFor == "reused",
                   "повторное открытие функций сохраняется в каждом запросе")

        var differentSchema = next
        differentSchema.tools[1].parameters = #"{"type":"object","additionalProperties":false}"#
        let incompatible = TrainingSelection([first, differentSchema])
        try expect(incompatible.dialogs == [first, differentSchema], "несовместимые схемы оставляют обе записи отдельно")

        var excluded = first
        excluded.included = false
        try expect(TrainingSelection([excluded, next]).dialogs == [next],
                   "невыбранный родитель не исключает выбранную реплику")
        next.included = false
        let comparison = TrainingSelection.dialogForComparison(next, in: [next, unrelated, first])
        let withoutHistory = TrainingSelection.dialogForComparison(next, in: [excluded, next])
        try expect(comparison?.messages.map(\.id) == (first.messages + next.messages).map(\.id) && withoutHistory == next,
                   "сравнение доступно для невыбранной цели с выбранной историей")

        next.included = true
        let partition = QualitySplit.partition([first, unrelated, next], percent: 35)
        let testIDs = Set(partition.test.map(\.id))
        try expect(!partition.train.isEmpty && !partition.test.isEmpty && testIDs.contains(first.id) == testIDs.contains(next.id),
                   "части одного чата не разделяются между обучением и проверкой")
    }

    private static func brokenLinks() throws {
        let chat = UUID()
        func turn(_ text: String, previous: UUID? = nil, chatID: UUID? = nil) -> StudioRecord {
            StudioRecord(messages: [.init(role: .user, text: text), .init(role: .assistant, text: "answer \(text)")],
                         phone: .init(chatID: chatID ?? chat, previousID: previous))
        }

        let first = turn("first")
        let foreign = turn("foreign", previous: first.id, chatID: UUID())
        let missingParent = turn("missing parent", previous: UUID())
        let suffix = turn("suffix", previous: missingParent.id)
        let split = TrainingSelection([suffix, foreign, missingParent, first])
        try expect(split.includedCount == 4 && split.dialogs.map(\.id) == [suffix.id, foreign.id, first.id] &&
                   split.dialogs.first?.messages.map(\.id) == (missingParent.messages + suffix.messages).map(\.id) &&
                   split.dialogs[1] == foreign,
                   "пропущенный родитель начинает отдельный фрагмент, связь с другим чатом игнорируется")

        var duplicate = turn("duplicate")
        duplicate.id = first.id
        let child = turn("child", previous: first.id)
        for rows in [[child, first, duplicate], [duplicate, first, child]] {
            let ambiguous = TrainingSelection(rows)
            try expect(ambiguous.dialogs == [child] && ambiguous.disconnected == [first.id] &&
                       ambiguous.includedCount == 1 && TrainingSelection.dialogForComparison(child, in: rows) == child,
                       "неоднозначный идентификатор не выбирает произвольного родителя")
        }

        var left = turn("left")
        let right = turn("right", previous: left.id)
        left.phone?.previousID = right.id
        var selfLink = turn("self")
        selfLink.phone?.previousID = selfLink.id
        let tail = turn("tail", previous: left.id)
        for rows in [[tail, right, selfLink, left], [left, selfLink, right, tail]] {
            let cycle = TrainingSelection(rows)
            try expect(cycle.includedCount == 4 && Set(cycle.dialogs.map(\.id)) == [tail.id, right.id, selfLink.id] &&
                       cycle.dialogs.first { $0.id == right.id } == right &&
                       cycle.dialogs.first { $0.id == selfLink.id } == selfLink &&
                       cycle.dialogs.first { $0.id == tail.id }?.messages.map(\.id) == (left.messages + tail.messages).map(\.id) &&
                       TrainingSelection.dialogForComparison(right, in: rows) == right,
                       "циклические связи не создают общий контекст, независимое продолжение сохраняется")
        }

        var older = StudioRecord(messages: left.messages, attempt: .init(model: "x", review: .approved))
        let newer = StudioRecord(messages: right.messages, attempt: .init(model: "x", previousID: older.id, review: .approved))
        older.attempt?.previousID = newer.id
        let legacy = TrainingSelection([newer, older])
        try expect(legacy.dialogs.isEmpty && legacy.disconnected == [older.id, newer.id] && legacy.includedCount == 0 &&
                   TrainingSelection.dialogForComparison(newer, in: [older, newer]) == newer,
                   "старые попытки с циклом исключаются из обучения, ответ остаётся доступен для сравнения")
    }

    @MainActor private static func reimportedHistory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("studio-reimport-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let initial = StudioState(root: root)
        let library = try initial.database()
        let chat = try PhoneChat.decode(PhoneChatTests.snapshot(pairs: 3, startPair: 10), catalog: initial.catalog)
        let other = try PhoneChat.decode(PhoneChatTests.snapshot(pairs: 1, startPair: 20), catalog: initial.catalog)
        try initial.importPhone(PhoneImport(chat, library: library), name: "Reimport", target: nil, include: true)
        let dataset = initial.index.active
        try initial.importPhone(PhoneImport(other, library: library), name: "", target: dataset, include: true)
        var edited = initial.rows[1]
        edited.messages[1].text = "edited answer"
        try initial.save(edited)
        let expected = initial.ready
        let messageIDs = chat.flatMap(\.messages).map(\.id)
        try expect(expected.map(\.id) == [chat[2].id, other[0].id] && expected.first?.messages.map(\.id) == messageIDs &&
                   expected.first?.messages[3].text == edited.messages[1].text && expected.last?.messages == other[0].messages,
                   "первичный импорт собирает три реплики и отдельный чат")

        try library.remove(rows: [chat[0].id], in: dataset)
        let reimporting = StudioState(root: root)
        try expect(reimporting.ready.first?.messages.map(\.id) == chat.dropFirst().flatMap(\.messages).map(\.id),
                   "после удаления начала доступны оставшиеся реплики")
        let snapshot = try PhoneChatTests.snapshot(pairs: 3, startPair: 10)
        let preview = try PhoneImport(PhoneChat.decode(snapshot, catalog: reimporting.catalog), library: reimporting.database())
        try expect(preview.existingDataset == dataset && preview.additions.map(\.id) == [chat[0].id],
                   "повторный импорт обнаруживает только удалённую реплику")
        try reimporting.importPhone(preview, name: "", target: nil, include: true)
        try expect(reimporting.ready == expected, "диалог восстанавливается сразу после повторного импорта")

        let reopened = StudioState(root: root)
        try expect(reopened.rows.map(\.id) == [chat[1].id, chat[2].id, other[0].id, chat[0].id] &&
                   reopened.ready == expected && reopened.selection.includedCount == 4 &&
                   reopened.trainingMix.sources.first?.dialogs == expected &&
                   reopened.dialogForComparison(chat[2])?.messages == expected.first?.messages,
                   "порядок реплик, правка и границы чатов сохраняются в обучении и сравнении после переоткрытия")
    }

    private static func expect(_ condition: Bool, _ detail: String) throws {
        guard condition else { throw SuperGemError("Проверка записи чата не пройдена. " + detail) }
    }
}
