import Foundation

enum ChatReview: String, Codable {
    case pending, approved, rejected, edited

    var acceptsResponse: Bool { self == .approved || self == .edited }
}

struct ChatAttempt: Codable, Equatable {
    var model: String
    var modelPath: String?
    var previousID: UUID?
    var review: ChatReview = .pending
    var failure: String? = nil
    var originalMessages: [StudioMessage]?
}

struct TrainingSelection {
    private(set) var dialogs = [StudioRecord]()
    private(set) var disconnected = Set<UUID>()
    private(set) var includedCount = 0

    init(_ rows: [StudioRecord]) {
        self.init(rows, comparisonTarget: nil)
    }

    static func dialogForComparison(_ row: StudioRecord, in rows: [StudioRecord]) -> StudioRecord? {
        guard row.issue == nil, (try? row.check()) != nil else { return nil }
        let selection = Self(rows.filter { $0.id != row.id } + [row], comparisonTarget: row.id)
        return selection.dialogs.first
    }

    private init(_ rows: [StudioRecord], comparisonTarget: UUID?) {
        let byID = Dictionary(grouping: rows, by: \.id)
        let selected = byID.compactMapValues { matches -> StudioRecord? in
            guard matches.count == 1, let row = matches.first,
                  row.suitable || row.id == comparisonTarget else { return nil }
            return row
        }
        for (id, matches) in byID where matches.count > 1 && matches.contains(where: \.suitable) {
            disconnected.insert(id)
        }

        let candidates = comparisonTarget.flatMap { selected[$0] }.map { [$0] } ?? rows
        var assembled = [UUID: StudioRecord]()
        var joinedParents = Set<UUID>()
        var resolved = Set<UUID>()
        for candidate in candidates where selected[candidate.id] != nil && !resolved.contains(candidate.id) {
            // SQLite insertion order can differ from chat order after a reimport.
            // Follow explicit links, then assemble each path from parent to child.
            var path = [(row: StudioRecord, previousID: UUID?, parentID: UUID?)]()
            var positions = [UUID: Int]()
            var cycleStart: Int?
            var next: StudioRecord? = candidate
            while let row = next, !resolved.contains(row.id) {
                if let position = positions[row.id] {
                    cycleStart = position
                    break
                }
                positions[row.id] = path.count
                let previousID = row.phone != nil ? row.phone?.previousID : row.attempt?.previousID
                let parent = previousID.flatMap { selected[$0] }.flatMap { Self.sameHistory($0, row) ? $0 : nil }
                path.append((row, previousID, parent?.id))
                next = parent
            }
            // Ignore every link within a cycle. The first loaded member must
            // not decide which history a later reply receives.
            for i in path.indices.reversed() {
                let (row, previousID, parentID) = path[i]
                resolved.insert(row.id)
                let parent = i < (cycleStart ?? path.endIndex) ? parentID.flatMap { assembled[$0] } : nil
                if let parent, let joined = Self.join(parent, with: row) {
                    assembled[row.id] = joined
                    joinedParents.insert(parent.id)
                } else if row.phone == nil && previousID != nil && row.id != comparisonTarget {
                    disconnected.insert(row.id)
                    continue
                } else {
                    assembled[row.id] = row
                }
                includedCount += 1
            }
        }
        dialogs = candidates.compactMap { row -> StudioRecord? in
            guard !joinedParents.contains(row.id), let dialog = assembled[row.id],
                  !dialog.targets.isEmpty || row.id == comparisonTarget else { return nil }
            return dialog
        }
    }

    private static func sameHistory(_ parent: StudioRecord, _ row: StudioRecord) -> Bool {
        if let phone = row.phone {
            return parent.phone?.chatID == phone.chatID
        }
        guard parent.phone == nil, let older = parent.attempt, let attempt = row.attempt else { return false }
        return older.modelPath == attempt.modelPath
    }

    static func join(_ parent: StudioRecord, with row: StudioRecord) -> StudioRecord? {
        guard Self.sameHistory(parent, row), parent.messages.count + row.messages.count <= 256 else { return nil }
        var combined = row
        combined.tools = parent.tools
        let parentTools = Dictionary(parent.tools.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        if row.phone == nil && !Set(parentTools.keys).isSubset(of: Set(row.tools.map(\.name))) { return nil }
        for tool in row.tools {
            if let earlier = parentTools[tool.name] {
                guard earlier.needsTime == tool.needsTime, earlier.summary == tool.summary,
                      let old = try? StudioJSON.object(earlier.parameters, field: earlier.name),
                      let new = try? StudioJSON.object(tool.parameters, field: tool.name),
                      let oldSchema = try? StudioJSON.encode(old),
                      let newSchema = try? StudioJSON.encode(new),
                      oldSchema == newSchema else { return nil }
            } else {
                combined.tools.append(tool)
            }
        }

        let parentIDs = Set(parent.messages.flatMap(\.calls).map(\.id))
        var usedIDs = parentIDs.union(row.messages.flatMap(\.calls).map(\.id))
        var replacements = [String: String]()
        // Call IDs are local to the original row. Rewrite only copies in the
        // combined dialog, keeping result references and message IDs intact.
        for call in row.messages.flatMap(\.calls) where parentIDs.contains(call.id) {
            var candidate = "\(row.id.uuidString)-\(replacements.count)"
            while !usedIDs.insert(candidate).inserted { candidate += "-" }
            replacements[call.id] = candidate
        }
        combined.messages = parent.messagesForTraining + row.messagesForTraining.map { original in
            var message = original
            if row.phone == nil { message.introduced.removeAll { parentTools[$0] != nil } }
            if let id = message.resultFor, let replacement = replacements[id] { message.resultFor = replacement }
            for index in message.calls.indices {
                if let replacement = replacements[message.calls[index].id] { message.calls[index].id = replacement }
            }
            return message
        }
        return (try? combined.check()) != nil ? combined : nil
    }
}

extension StudioRecord {
    // Older iPhone conversations only recorded calls and tools opened by them.
    // Resolve each question's menu before it shares a schema with other questions.
    fileprivate var messagesForTraining: [StudioMessage] {
        guard phone != nil else { return messages }
        var result = messages
        for i in messages.indices where messages[i].role == .assistant && messages[i].availableTools == nil {
            result[i].availableTools = toolNames(before: i)
        }
        return result
    }

    mutating func review(_ decision: ChatReview) throws {
        guard var attempt else { return }
        refreshIssue()
        if decision.acceptsResponse {
            if let issue { throw SuperGemError(issue) }
            if attempt.failure != nil {
                guard decision == .edited, let original = attempt.originalMessages,
                      !sameAnswers(as: original) else {
                    throw SuperGemError("Исправьте ответ или вызов функции перед включением в обучение.")
                }
            }
            attempt.failure = nil
        }
        attempt.review = decision
        self.attempt = attempt
    }

    // Editing the question or reopening JSON (new message IDs) cannot repair a failed generation.
    private func sameAnswers(as original: [StudioMessage]) -> Bool {
        messages.filter { $0.role == .assistant }.elementsEqual(original.filter { $0.role == .assistant }) { a, b in
            a.text.clean == b.text.clean && a.calls.elementsEqual(b.calls) { left, right in
                guard left.name == right.name else { return false }
                if let x = try? left.toolCall(), let y = try? right.toolCall() {
                    return NSDictionary(dictionary: x.arguments).isEqual(to: y.arguments)
                }
                return left.arguments.clean == right.arguments.clean
            }
        }
    }
}
