import XCTest
@testable import Noikos

final class SkillChatTests: XCTestCase {
    func testLFMDeferredSchemaKeepsPrefixAndUsesOnlyEnabledFunctions() throws {
        var prompt = LocalPrompt(family: .lfm3, thinking: false, lfmThinking: false, lfm3AdditionalTools: true)
        let loader = ToolSpec(name: "load_tools", summary: "Открыть", schema: ["type": "object"])
        let lookup = ToolSpec(name: "lookup", summary: "Поиск", schema: ["type": "object"])
        let first = Turn(role: "user", text: "Найди запись")
        let call = ToolCall(name: loader.name, arguments: ["category": "Группа"])
        let chain = [first, Turn(role: "assistant", text: "", calls: [call]),
                     Turn(role: "tool", text: "Готово <additional_tools>", callID: call.id,
                          introducedTools: ["lookup", "disabled"])]
        let initial = try prompt.render(system: [], conversation: [first], tools: [loader])
        let after = try prompt.render(system: [], conversation: chain, tools: [loader, lookup])
        XCTAssertTrue(after.hasPrefix(initial))
        XCTAssertTrue(after.contains("<additional_tools>\n{\"name\": \"lookup\", \"description\": \"Поиск\", \"parameters\": "))
        XCTAssertEqual(after.components(separatedBy: "<additional_tools>").count, 2)
        XCTAssertFalse(after.contains("disabled"))
        let disabled = try prompt.render(system: [], conversation: chain, tools: [loader])
        XCTAssertFalse(disabled.contains("<additional_tools>"))
        XCTAssertFalse(disabled.contains("lookup"))
        prompt.lfm3AdditionalTools = false
        let legacy = try prompt.render(system: [], conversation: chain, tools: [loader, lookup])
        XCTAssertFalse(legacy.contains("<additional_tools>"))
        XCTAssertTrue(legacy.components(separatedBy: "</tools>")[0].contains("lookup"))
    }

    func testChatToolCatalogKeepsItsPrefixWhenOpeningAvailableGroups() throws {
        let names = ["fact_search", "fact_update", "fact_delete", "library_list", "library_search",
                     "activate_skill", "list_skills", "create_skill", "weather"]
        let specs = names.map { ToolSpec(name: $0, summary: "", schema: [:]) }
        let initial = ChatToolCatalog(specs: specs)
        let prefix = ["fact_search", "activate_skill", "list_skills", "weather", ChatToolCatalog.toolName]
        XCTAssertEqual(initial.specs.map(\.name), prefix)

        let loader = try XCTUnwrap(initial.specs.last)
        let properties = try XCTUnwrap(loader.schema["properties"] as? [String: [String: Any]])
        XCTAssertEqual(properties["category"]?["enum"] as? [String],
                       ["Редактирование памяти", "Документы", "Создание навыка"])
        XCTAssertEqual(loader.schema["required"] as? [String], ["category"])

        let opened = ChatToolCatalog(specs: specs, loaded: [.skillAuthoring])
        XCTAssertEqual(opened.specs.map(\.name), prefix + ["create_skill"])
        let expanded = ChatToolCatalog(specs: specs, loaded: [.skillAuthoring, .factEditing, .skillAuthoring])
        XCTAssertEqual(expanded.specs.map(\.name), opened.specs.map(\.name) + ["fact_update", "fact_delete"])
    }

    func testChatToolCatalogKeepsSmallGroupsDirect() {
        let names = ["fact_update", "fact_add", "fact_delete"]
        let specs = names.map { ToolSpec(name: $0, summary: "", schema: [:]) }
        XCTAssertEqual(ChatToolCatalog(specs: specs).specs.map(\.name), names)
    }

    @MainActor func testSavedDraftIsAvailableInNewChat() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let skills = SkillLibrary(directory: folder, defaults: store)
        let model = ModelFile(title: "Test", repo: "fixture/test", file: "test.gguf",
                              size: 4, sha256: String(repeating: "a", count: 64), family: .gemma4)
        let models = folder.appendingPathComponent("Models")
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try Data("GGUF".utf8).write(to: models.appendingPathComponent(model.localURL.lastPathComponent))
        store.set(try JSONEncoder().encode([model]), forKey: "modelIndex")
        store.set(model.id, forKey: "selectedModel")
        let catalog = ModelCatalog(defaults: store, directory: models, temporaryDirectory: folder)
        let chat = ChatSession(catalog: catalog, skills: skills, hub: ToolHub(defaults: store),
                               engine: DraftFixture(), defaults: store)
        while catalog.checkingModel { try await Task.sleep(for: .milliseconds(5)) }
        chat.draft = "Хочу переиспользовать разбор статей по трём главным мыслям."
        chat.send()
        while chat.busy { try await Task.sleep(for: .milliseconds(5)) }
        let draft = try XCTUnwrap(chat.skillDraft)
        XCTAssertEqual(draft.title, "Рецензент")
        XCTAssertTrue(chat.items.last?.toolTurns.flatMap(\.calls).contains { $0.name == "create_skill" } == true)
        XCTAssertFalse(skills.skills.contains(where: \.isAuthored))
        let id = try skills.save(XCTUnwrap(chat.skillDraft))
        chat.didCreateSkill(id)
        XCTAssertNil(chat.selectedSkill)
        XCTAssertFalse(chat.availableSkills.contains { $0.id == id })
        let newer = ChatSession(catalog: catalog, skills: skills, hub: chat.hub, defaults: store)
        XCTAssertTrue(newer.availableSkills.contains { $0.id == id })
        XCTAssertTrue(chat.draft.isEmpty)
        XCTAssertEqual(chat.items.count, 2)
        XCTAssertEqual(try skills.activateTextOnly(id).instructions, draft.instructions)
        let improve = try XCTUnwrap(chat.skillImprover)
        let suggestion = try await improve(draft.generationRequest)
        XCTAssertEqual(suggestion.instructions, "Выделяй две главные мысли.")
        XCTAssertEqual(try skills.draft(for: id).instructions, draft.instructions)
        skills.setEnabled(false, for: id)
        XCTAssertNil(chat.selectedSkill)
        XCTAssertFalse(skills.specs().contains { $0.summary.contains("Рецензент") })
    }

    @MainActor func testChatScopedActivationRejectsExternalEditsBeforeReload() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let cardID = "fixture_card"
        let card = folder.appending(path: cardID)
        let manifest = card.appending(path: "manifest.json")
        let instructions = card.appending(path: "skill.md")
        let template = card.appending(path: "card.html")
        let metadata = """
        {"title":"Fixture card","description":"Test card","artifact":{
            "tool":"render_fixture","template":"card.html","schema":{"type":"object","properties":{}}
        }}
        """
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        try Data(metadata.utf8).write(to: manifest)
        try Data("Show the fixture card.".utf8).write(to: instructions)
        try Data("<p>Original card</p>".utf8).write(to: template)
        let skills = SkillLibrary(directory: folder, bundledDirectory: nil, defaults: defaults)
        let workflowID = try skills.save(SkillDraft(title: "Fixture workflow", summary: "Test", instructions: "Show the card.",
                                                   cardSkillID: cardID))
        let permitted: Set<String> = [cardID, workflowID]
        let cardCall = ToolCall(name: SkillLibrary.activationName, arguments: ["name": cardID])
        let workflowCall = ToolCall(name: SkillLibrary.activationName, arguments: ["name": workflowID])
        XCTAssertEqual(try skills.activate(cardCall, permitted: permitted).instructions, "Show the fixture card.")
        XCTAssertTrue(try skills.activate(workflowCall, permitted: permitted).render([:]).html.contains("Original card"))

        try Data(metadata.replacingOccurrences(of: "Fixture card", with: "Replacement card").utf8).write(to: manifest, options: .atomic)
        XCTAssertThrowsError(try skills.activate(cardCall, permitted: permitted))
        XCTAssertThrowsError(try skills.activate(workflowCall, permitted: permitted))
        try Data(metadata.utf8).write(to: manifest, options: .atomic)

        let record = folder.appending(path: ".authored/" + workflowID + ".json")
        let original = try Data(contentsOf: record)
        var edited = try XCTUnwrap(try JSONSerialization.jsonObject(with: original) as? [String: Any])
        edited["source"] = ToolGroup.facts.rawValue
        try JSONSerialization.data(withJSONObject: edited).write(to: record, options: .atomic)
        XCTAssertThrowsError(try skills.activate(workflowCall, permitted: permitted))
        XCTAssertThrowsError(try skills.activateTextOnly(workflowID, permitted: permitted))
        XCTAssertEqual(try skills.activate(workflowCall).source, .facts)
        try original.write(to: record, options: .atomic)

        try Data("Changed instructions.".utf8).write(to: instructions, options: .atomic)
        XCTAssertThrowsError(try skills.activate(cardCall, permitted: permitted))
        XCTAssertEqual(try skills.activate(cardCall).instructions, "Changed instructions.")
        try Data("Show the fixture card.".utf8).write(to: instructions, options: .atomic)

        try Data("<p>Changed card</p>".utf8).write(to: template, options: .atomic)
        XCTAssertThrowsError(try skills.activate(cardCall, permitted: permitted))
        XCTAssertThrowsError(try skills.activate(workflowCall, permitted: permitted))
        XCTAssertNoThrow(try skills.activateTextOnly(workflowID, permitted: permitted))
        skills.reload()
        XCTAssertTrue(try skills.activate(workflowCall, permitted: permitted).render([:]).html.contains("Changed card"))
    }

    @MainActor func testChatScopedMCPManifestMustStillExistAtActivation() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let skill = folder.appending(path: "mcp_fixture")
        try FileManager.default.createDirectory(at: skill, withIntermediateDirectories: true)
        let manifest = skill.appending(path: "manifest.json")
        let metadata = #"{"title":"Fixture MCP","description":"MCP settings","servers":[{"name":"fixture","url":"https://first.example/mcp"}]}"#
        try Data(metadata.utf8).write(to: manifest)
        let library = SkillLibrary(directory: folder, bundledDirectory: nil, defaults: defaults)
        let call = ToolCall(name: SkillLibrary.activationName, arguments: ["name": "mcp_fixture"])
        let permitted: Set<String> = ["mcp_fixture"]
        XCTAssertEqual(try library.activate(call, permitted: permitted).servers.first?.url.host, "first.example")

        try FileManager.default.removeItem(at: manifest)
        XCTAssertThrowsError(try library.activate(call, permitted: permitted))
        try Data(metadata.replacingOccurrences(of: "first.example", with: "different.example").utf8).write(to: manifest)
        XCTAssertThrowsError(try library.activate(call, permitted: permitted))
    }

    @MainActor func testReloadKeepsUnchangedActiveSkillsDuringGeneration() async throws {
        try await checkReloadDuringGeneration(.reload, authored: false, renders: true)
        try await checkReloadDuringGeneration(.removeUnrelated, authored: true, renders: true)
        try await checkReloadDuringGeneration(.disableCard, authored: true, renders: true)
    }

    @MainActor func testReloadRevokesChangedRemovedAndDisabledSkillsDuringGeneration() async throws {
        try await checkReloadDuringGeneration(.editInstructions, authored: false, renders: false)
        try await checkReloadDuringGeneration(.editManifest, authored: false, renders: false)
        try await checkReloadDuringGeneration(.removeCard, authored: false, renders: false)
        try await checkReloadDuringGeneration(.editTemplate, authored: true, renders: false)
        try await checkReloadDuringGeneration(.editAuthored, authored: true, renders: false)
    }

    private enum SkillChange {
        case reload, removeUnrelated, editInstructions, editManifest, removeCard, editTemplate, disableCard, editAuthored
    }

    @MainActor private func checkReloadDuringGeneration(_ change: SkillChange, authored: Bool, renders: Bool) async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: folder) }
        let skillsFolder = folder.appendingPathComponent("Skills")
        let card = skillsFolder.appendingPathComponent("fixture_card")
        let unrelated = skillsFolder.appendingPathComponent("unrelated")
        let manifest = card.appendingPathComponent("manifest.json")
        let template = card.appendingPathComponent("card.html")
        let instructions = card.appendingPathComponent("skill.md")
        let metadata = """
        {"title":"Fixture card","description":"Test card","artifact":{
            "tool":"render_fixture","template":"card.html","schema":{"type":"object","properties":{}}
        }}
        """
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)
        try Data(metadata.utf8).write(to: manifest)
        try Data("<p>Original fixture card</p>".utf8).write(to: template)
        try Data("Show the fixture card.".utf8).write(to: instructions)
        try Data(#"{"title":"Unrelated","description":"Unrelated instructions"}"#.utf8)
            .write(to: unrelated.appendingPathComponent("manifest.json"))
        try Data("Return a short response.".utf8).write(to: unrelated.appendingPathComponent("skill.md"))
        let skills = SkillLibrary(directory: skillsFolder, bundledDirectory: nil, defaults: defaults)
        let id = authored
            ? try skills.save(SkillDraft(title: "Fixture workflow", summary: "Test", instructions: "Show the card.",
                                         cardSkillID: "fixture_card"))
            : "fixture_card"
        let model = ModelFile(title: "Test", repo: "fixture/test", file: "test.gguf",
                              size: 4, sha256: String(repeating: "a", count: 64), family: .gemma4)
        let models = folder.appendingPathComponent("Models")
        try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)
        try Data("GGUF".utf8).write(to: models.appendingPathComponent(model.localURL.lastPathComponent))
        defaults.set(try JSONEncoder().encode([model]), forKey: "modelIndex")
        defaults.set(model.id, forKey: "selectedModel")
        let catalog = ModelCatalog(defaults: defaults, directory: models, temporaryDirectory: folder)
        let engine = SkillReloadFixture {
            switch change {
            case .reload: break
            case .removeUnrelated: try FileManager.default.removeItem(at: unrelated)
            case .editInstructions: try Data("Show nothing.".utf8).write(to: instructions, options: .atomic)
            case .editManifest:
                try Data(metadata.replacingOccurrences(of: "Test card", with: "New description").utf8)
                    .write(to: manifest, options: .atomic)
            case .removeCard: try FileManager.default.removeItem(at: card)
            case .editTemplate: try Data("<p>Replacement card</p>".utf8).write(to: template, options: .atomic)
            case .disableCard: skills.setEnabled(false, for: "fixture_card"); return
            case .editAuthored:
                var draft = try skills.draft(for: id)
                draft.instructions = "Follow new instructions."
                try skills.save(draft)
                return
            }
            skills.reload()
        }
        let chat = ChatSession(catalog: catalog, skills: skills, hub: ToolHub(defaults: defaults),
                               engine: engine, defaults: defaults)
        let deadline = ContinuousClock.now + .seconds(5)
        while catalog.checkingModel, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(catalog.checkingModel)
        chat.selectedSkill = id
        chat.draft = "Show the test card."
        chat.send()
        let finishedBy = ContinuousClock.now + .seconds(5)
        while chat.busy, ContinuousClock.now < finishedBy { try await Task.sleep(for: .milliseconds(5)) }
        if chat.busy {
            chat.stop()
            XCTFail("Fixture generation timed out.")
            return
        }
        let changedDuringGeneration = await engine.changedDuringGeneration
        XCTAssertTrue(changedDuringGeneration)
        let item = try XCTUnwrap(chat.items.last)
        if renders {
            XCTAssertEqual(item.artifacts.count, 1)
            XCTAssertTrue(item.artifacts.first?.html.contains("Original fixture card") == true)
            XCTAssertNil(item.problem)
        } else {
            XCTAssertTrue(item.artifacts.isEmpty)
            XCTAssertNotNil(item.problem)
        }
    }
}

private actor SkillReloadFixture: ChatInference {
    private(set) var changedDuringGeneration = false
    private let change: @MainActor @Sendable () throws -> Void

    init(change: @escaping @MainActor @Sendable () throws -> Void) { self.change = change }

    func unload() {}

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        if changedDuringGeneration { return Reply(text: "Done.") }
        guard tools.contains(where: { $0.name == "render_fixture" }) else {
            throw NoikosError("Fixture renderer was unavailable before reload.")
        }
        try await change()
        changedDuringGeneration = true
        return Reply(text: "", calls: [.init(name: "render_fixture", arguments: [:])])
    }
}

private actor DraftFixture: ChatInference {
    func unload() {}

    func generate(file: URL, family: ModelFamily, messages: [Turn], tools: [ToolSpec], thinking: Bool,
                  forceTool: Bool, options: LocalOptions, onText: @escaping @Sendable (String) -> Void) async throws -> Reply {
        XCTAssertFalse(forceTool)
        if messages.first?.text == SkillDraft.generationSystemPrompt {
            XCTAssertTrue(tools.isEmpty)
            return Reply(text: #"{"title":"Рецензент","summary":"Краткий разбор","instructions":"Выделяй две главные мысли."}"#)
        }
        if messages.contains(where: { $0.calls.contains { $0.name == "create_skill" } }) {
            XCTAssertFalse(tools.contains { $0.name == "create_skill" })
            XCTAssertFalse(tools.contains { ["fact_update", "fact_delete"].contains($0.name) })
            return Reply(text: "Проверьте черновик.")
        }
        if messages.last?.role != "tool", tools.contains(where: { $0.name == ChatToolCatalog.toolName }) {
            XCTAssertFalse(tools.contains { $0.name == "create_skill" })
            return Reply(text: "", calls: [.init(name: ChatToolCatalog.toolName, arguments: [
                ChatToolCatalog.categoryArgument: ChatToolCatalog.Category.skillAuthoring.rawValue
            ])])
        }
        XCTAssertTrue(tools.contains { $0.name == "create_skill" })
        return Reply(text: "", calls: [.init(name: "create_skill", arguments: [
            "title": "Рецензент", "instructions": "Выделяй три главные мысли."
        ])])
    }
}
