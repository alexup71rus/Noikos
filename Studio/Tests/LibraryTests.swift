import Foundation

enum LibraryTests {
    static func run() throws {
        let catalog = StudioToolCatalog.groups.flatMap(\.tools)
        let names = Set(catalog.map(\.name))
        guard names.count == catalog.count, names.contains("reminder_edit"), names.contains("activate_skill"),
              names.contains("weather"), !names.contains("render_weather") else {
            throw NoikosError("Invalid built-in catalog")
        }
        for item in catalog {
            do { _ = try item.spec() } catch { throw NoikosError("Contract \(item.name) rejected. \(error.localizedDescription)") }
        }
        let template = ExportTemplate(count: 2, perTool: true, tools: catalog)
        let document = try template.document()
        let definitions = try WireFormat.readTools(String(document.split(separator: "\n").last ?? ""))
        guard Set(definitions.map(\.name)) == names,
              document.contains("«Напоминания» → reminder_list, reminder_add, reminder_edit"),
              document.contains("«Документы» → library_list, library_read, library_search"),
              document.contains("«График» → render_chart"),
              !document.contains("→ render_game") else { throw NoikosError("Incomplete template") }
        let one = try ExportTemplate(tools: catalog.filter { $0.name == "weather" }).document()
        guard !one.contains("reminder_add"), !one.contains("activate_skill") else {
            throw NoikosError("Unselected tools leaked into the template")
        }
        let key = UUID().uuidString
        let stub = StudioTool(name: key, summary: "", parameters: #"{"type":"object","properties":{"a":{"type":"integer"}},"required":["a"]}"#)
        let fixture = "Запрос: \(key)\nФункция: \(key)\nАргументы: {\"a\":1}\nРезультат: 1\nОтвет: \(key)"
        let rows = StudioExchange.imported(fixture, catalog: catalog + [stub])
        guard let row = rows.first, row.suitable, row.tools.map(\.name) == [key] else { throw NoikosError("Lost tool binding") }
        let pasted = TextImport.template(focus: stub).replacingOccurrences(of: "Запрос:", with: "Запрос: \(key)")
            .replacingOccurrences(of: "Аргументы:", with: "Аргументы: {\"a\": 0}")
        guard StudioExchange.imported(pasted, catalog: [stub]).first?.suitable == true else {
            throw NoikosError("Exported template lost its function without an active selection")
        }
        let invalid = StudioExchange.imported(fixture.replacingOccurrences(of: "{\"a\":1}", with: "{}"), catalog: [stub])
        guard !invalid.isEmpty, !invalid[0].suitable else { throw NoikosError("Accepted invalid arguments") }
        var object = try WireFormat.wire(row)
        object.removeValue(forKey: "tools")
        let imported = StudioExchange.imported(try StudioJSON.encode(object), catalog: [stub])
        guard imported.count == 1, imported[0].suitable, imported[0].tools.first?.name == key else {
            throw NoikosError("Failed to resolve JSONL function")
        }
        let extra = StudioTool(name: UUID().uuidString, summary: "", parameters: #"{"type":"object"}"#)
        let complex: StudioJSON.Object = ["available_tools": [stub.name], "messages": [
            ["role": "user", "content": key],
            ["role": "assistant", "tool_calls": [["name": stub.name, "arguments": ["a": 1]]]],
            ["role": "tool", "content": "1", "introduced_tools": [extra.name]],
            ["role": "assistant", "tool_calls": [["name": extra.name, "arguments": StudioJSON.Object()]]]
        ] as [StudioJSON.Object]]
        let sequence = StudioExchange.imported(try StudioJSON.encode(complex), catalog: [stub, extra])
        let address = URL(fileURLWithPath: "/dev/null")
        guard sequence.count == 1, sequence[0].suitable,
              try sequence[0].trial(before: 1, adapter: address, scale: 1).tools == [stub],
              try sequence[0].trial(before: 3, adapter: address, scale: 1).tools == [stub, extra] else {
            throw NoikosError("A deferred function leaked into the wrong turn")
        }
        let noCall: StudioJSON.Object = ["available_tools": [stub.name, extra.name], "prompt": key, "completion": key]
        let choice = StudioExchange.imported(try StudioJSON.encode(noCall), catalog: [stub, extra])
        guard choice.first?.tools == [stub, extra], choice.first?.callCount == 0, choice.first?.suitable == true else {
            throw NoikosError("Failed to keep available but unused functions")
        }
        try validateParallelCalls(tool: extra)
        try checkBrandingPaths(row)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        var index: LibraryIndex
        let next = Dataset(name: UUID().uuidString)
        var clone = row.copy()
        do {
            let store = try StudioLibrary(root: temp)
            index = try store.index()
            index.datasets.append(next)
            index.customTools = [stub]
            try store.save(index)
            try store.save([row, clone], in: index.active)
            clone.messages[0].text = UUID().uuidString
            try store.save([clone], in: index.active)
            do {
                try store.save([row.copy(), clone], in: next.id)
                throw NoikosError("Allowed cross-set mutation")
            } catch let error as NoikosError where error.message.contains("другого набора") {}
        }
        let reopened = try StudioLibrary(root: temp)
        guard try reopened.index() == index, try reopened.rows(index.active) == [row, clone],
              try reopened.rows(next.id).isEmpty else { throw NoikosError("Incorrect persistence or rollback") }
        try reopened.remove(rows: [row.id], in: index.active)
        guard try reopened.rows(index.active) == [clone] else { throw NoikosError("Incorrect removal") }
        let old = index.active
        index.active = next.id
        index.datasets = [next]
        try reopened.remove(dataset: old, updating: index)
        guard try reopened.rows(old).isEmpty, try reopened.index() == index else { throw NoikosError("Dataset not deleted") }
        print("PASS library, transactions, round trip and \(names.count) contracts.")
    }

    private static func checkBrandingPaths(_ row: StudioRecord) throws {
        let manager = FileManager.default
        let home = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: home) }
        let support = home.appendingPathComponent("Library/Application Support", isDirectory: true)
        let current = support.appendingPathComponent("Noikos Studio", isDirectory: true)
        let previous = support.appendingPathComponent("SuperGem Studio", isDirectory: true)
        guard StudioStorage.location(in: support) == current else { throw NoikosError("Wrong new library path") }
        for folder in [current, previous] { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
        guard StudioStorage.location(in: support) == previous else { throw NoikosError("Existing library bypassed") }

        let projects = home.appendingPathComponent("Documents/HomeProjects", isDirectory: true)
        let oldNames = ["SuperGem", "SuperGemDesktop"]
        let newNames = ["Noikos", "NoikosDesktop"]
        let oldRoots = oldNames.map { projects.appendingPathComponent($0, isDirectory: true) }
        let newRoots = newNames.map { projects.appendingPathComponent($0, isDirectory: true) }
        let oldModels = oldRoots.map { $0.appendingPathComponent(".build/fixture.gguf") }
        let newModels = newRoots.map { $0.appendingPathComponent(".build/fixture.gguf") }
        for model in oldModels {
            try manager.createDirectory(at: model.deletingLastPathComponent(), withIntermediateDirectories: true)
            try GGUFTests.modelFixture().write(to: model)
        }
        let preserved = home.appendingPathComponent("External.gguf")
        try GGUFTests.modelFixture().write(to: preserved)
        let seed = oldModels.map(\.path).joined(separator: "\n")
        try seed.write(to: previous.appendingPathComponent("Models.txt"), atomically: true, encoding: .utf8)

        let location = StudioStorage.location(in: support)
        let paths = StudioModelPaths(home: home)
        let store = try StudioLibrary(root: location, modelPaths: paths)
        var index = try store.index()
        guard index.models.map(\.id) == oldModels.map(\.path) else { throw NoikosError("Legacy Models.txt was ignored") }
        let selected = index.models[1]
        index.currentModel = selected.id
        index.datasets[0].modelPath = selected.id
        index.models.append(try ModelReference(preserved))
        let version = AdapterVersion(id: UUID(), name: "LoRA", created: Date(), dataset: index.active,
                                     datasetName: index.current.name, model: selected, settings: .init(), count: 1,
                                     result: .init(sha256: "", tokens: 1, steps: 1, before: 1, after: 1, perEpoch: [1]))
        index.versions = [version]
        let adapterData = Data([1, 2, 3])
        try adapterData.write(to: store.adapter(version.id))
        try store.save(index)
        try store.save([row], in: index.active)

        for (old, new) in zip(oldRoots, newRoots) { try manager.moveItem(at: old, to: new) }
        let reopened = try StudioLibrary(root: StudioStorage.location(in: support), modelPaths: paths)
        let restored = try reopened.index()
        guard restored.models.map(\.id) == (newModels + [preserved]).map({ $0.resolvingSymlinksInPath().path }),
              restored.currentModel == newModels[1].resolvingSymlinksInPath().path,
              restored.current.modelPath == restored.currentModel,
              restored.versions.first?.model.id == restored.currentModel,
              restored.versions.first?.id == version.id,
              try reopened.rows(index.active) == [row],
              try Data(contentsOf: reopened.adapter(version.id)) == adapterData else {
            throw NoikosError("Rebranding lost the original library or model selection")
        }
        try seed.write(to: current.appendingPathComponent("Models.txt"), atomically: true, encoding: .utf8)
        let seeded = try StudioLibrary(root: current, modelPaths: paths).index()
        guard seeded.models.map(\.id) == newModels.map({ $0.resolvingSymlinksInPath().path }) else {
            throw NoikosError("First launch did not recover relocated model paths from Models.txt")
        }
    }

    private static func validateParallelCalls(tool: StudioTool) throws {
        var row = StudioRecord(messages: [
            .init(role: .user, text: UUID().uuidString),
            .init(role: .assistant, calls: [.init(id: "1", name: tool.name, arguments: #"{"n":1}"#),
                                           .init(id: "2", name: tool.name, arguments: #"{"n":2}"#)]),
            .init(role: .tool, text: "20", resultFor: "2"),
            .init(role: .tool, text: "10", resultFor: "1"),
            .init(role: .assistant, text: UUID().uuidString)
        ], tools: [tool])
        let data = try WireFormat.jsonl([row])
        let parsed = StudioExchange.imported(String(decoding: data, as: UTF8.self), catalog: [])
        guard let checked = parsed.first, checked.suitable,
              checked.messages[2].text == "20", checked.inferenceOrder[2].text == "10",
              checked.inferenceOrder[3].text == "20" else { throw NoikosError("Parallel result order") }
        row.messages[2].resultFor = nil
        let missingID = try StudioJSON.encode(WireFormat.wire(row, forRepair: true))
        let draft = StudioExchange.imported(missingID, catalog: []).first
        guard draft?.issue != nil, draft?.included == false, draft?.messages[2].resultFor == nil else {
            throw NoikosError("Inferred an ambiguous call ID")
        }
        row.messages.removeLast(3)
        row.messages[1].calls[0].arguments = "{"
        let editable = try StudioJSON.encode(WireFormat.wire(row, forRepair: true))
        guard let damaged = StudioExchange.imported(editable, catalog: []).first,
              damaged.issue != nil, damaged.messages[1].calls[0].arguments == "{",
              (try? WireFormat.jsonl([damaged])) == nil else { throw NoikosError("Damaged draft escaped repair") }
        row.messages[1].calls[0].arguments = #"{"ф":1}"#
        guard (try? row.check()) == nil else { throw NoikosError("Unsupported LFM argument accepted") }
        row.messages[1].calls[0].arguments = row.messages[1].calls[1].arguments
        guard (try? row.check()) == nil else { throw NoikosError("Repeated invocation accepted") }
        row.messages[1].calls = (0...LocalOutput.maximumCalls).map {
            StudioCall(id: String($0), name: tool.name, arguments: "{\"n\":\($0)}")
        }
        guard (try? row.check()) == nil else { throw NoikosError("Too many calls accepted") }
        row.messages[1].calls.removeLast()
        try row.check()
    }
}
