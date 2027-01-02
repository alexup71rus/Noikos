import WebKit
import XCTest
@testable import Noikos

final class ArtifactTests: XCTestCase {
    @MainActor func testRestoredFieldsRefreshDependentTextWithoutReplayingActions() async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        var snapshot: String?
        let state = ArtifactWebState { snapshot = $0 }
        state.install(in: config.userContentController)
        defer { ArtifactWebState.uninstall(from: config.userContentController) }

        func page() async throws -> WKWebView {
            let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 300, height: 240), configuration: config)
            web.loadHTMLString("""
                <input type="number" id="km" value="8" oninput="refresh()">
                <select id="speed" onchange="refresh()"><option>4</option><option>2</option></select>
                <input id="unchanged" oninput="window.actions++">
                <input type="password" id="secret" oninput="window.actions++">
                <button onclick="window.actions++">Draw</button><b id="duration"></b>
                <script>
                window.actions = 0;
                function refresh() {
                    const hours = document.getElementById('km').value / document.getElementById('speed').value;
                    document.getElementById('duration').textContent = hours + ' ч';
                    window.updates.push(hours);
                }
                window.updates = [];
                refresh();
                </script>
                """, baseURL: nil)
            try await waitForCard(web, ready: "window.updates?.length === 1")
            return web
        }

        let first = try await page()
        await state.restore(nil, in: first)
        _ = try await first.evaluateJavaScript("""
            document.getElementById('km').value = '14';
            document.getElementById('speed').value = '2';
            document.getElementById('secret').value = 'unsaved';
            refresh();
            """)
        await ArtifactWebState.capture(in: first)
        let saved = try XCTUnwrap(snapshot)
        XCTAssertFalse(saved.contains("unsaved"))

        let second = try await page()
        await state.restore(saved, in: second)
        let text = try await second.evaluateJavaScript("document.getElementById('duration').textContent") as? String
        let updates = try await second.evaluateJavaScript("window.updates") as? [Int]
        let actions = try await second.evaluateJavaScript("window.actions") as? Int
        XCTAssertEqual(text, "7 ч")
        XCTAssertEqual(updates, [2, 7, 7], "Both handlers must see the final pair of restored values.")
        XCTAssertEqual(actions, 0)
    }

    @MainActor func testArtifactPagesReuseAndRestoreStateWithinLimit() async throws {
        let store = ArtifactPageStore(limit: 2)
        let card = Self.interactiveCard()
        let original = store.page(for: card)
        try await waitForCard(original)
        let changed = try await editCard(original)
        XCTAssertTrue(store.page(for: card) === original)
        let beforeEviction = try await cardState(original)
        XCTAssertEqual(beforeEviction, changed)

        _ = store.page(for: Self.interactiveCard())
        _ = store.page(for: Self.interactiveCard())
        XCTAssertEqual(store.activeCount, 2)
        let restored = store.page(for: card)
        XCTAssertFalse(restored === original)
        XCTAssertEqual(store.activeCount, 2)
        try await waitForCard(restored)
        let afterEviction = try await cardState(restored)
        XCTAssertEqual(afterEviction, changed)

        store.releaseDetachedPages()
        XCTAssertEqual(store.activeCount, 0)
        let reopened = store.page(for: card)
        try await waitForCard(reopened)
        let afterMemoryWarning = try await cardState(reopened)
        XCTAssertEqual(afterMemoryWarning, changed)

        let newCard = store.page(for: Self.interactiveCard())
        try await waitForCard(newCard)
        let independent = try await cardState(newCard)
        XCTAssertEqual(independent, ["start", ""])
    }

    @MainActor func testLongCardInputSurvivesPageEviction() async throws {
        let store = ArtifactPageStore(limit: 1)
        let card = Self.interactiveCard()
        let initial = store.page(for: card)
        try await waitForCard(initial)
        let text = String(repeating: "данные: ", count: 2_000)
        _ = try await initial.callAsyncJavaScript("""
            const entry = document.getElementById('entry');
            entry.value = text;
            document.getElementById('roll').click();
            globalThis.noikosCaptureCardState();
            """, arguments: ["text": text], in: nil, contentWorld: .world(name: "NoikosArtifactState"))
        _ = store.page(for: Self.interactiveCard())
        let restored = store.page(for: card)
        try await waitForCard(restored)
        let state = try await cardState(restored)
        XCTAssertEqual(state.first, text)
        XCTAssertFalse(state.last?.isEmpty ?? true)
    }

    @MainActor func testArtifactPageStateStaysInItsChat() async throws {
        let card = Self.interactiveCard()
        let first = ArtifactPageStore(limit: 1)
        let second = ArtifactPageStore(limit: 1)
        let original = first.page(for: card)
        try await waitForCard(original)
        _ = try await editCard(original)
        let otherChat = second.page(for: card)
        XCTAssertFalse(otherChat === original)
        try await waitForCard(otherChat)
        let isolated = try await cardState(otherChat)
        XCTAssertEqual(isolated, ["start", ""])

        first.reset()
        XCTAssertEqual(first.activeCount, 0)
        let reopened = first.page(for: card)
        try await waitForCard(reopened)
        let reset = try await cardState(reopened)
        XCTAssertEqual(reset, ["start", ""])
    }

    @MainActor func testArtifactRestoresFromDiskWithoutRepeatingClick() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let chat = UUID()
        let card = Self.interactiveCard()
        let revision = ArtifactStateAdapters.revision(of: card.presentationHTML, in: .chat(chat))
        let key = ArtifactStateScope.chat(chat).key(for: card.id)
        let disk = ArtifactStateStore(root: directory)
        let first = ArtifactPageStore(stateStore: disk)
        let edited = first.page(for: card, scope: .chat(chat))
        try await waitForCard(edited)
        let changed = try await editCard(edited)
        XCTAssertNotNil(disk.read(key, revision: revision))
        first.reset()

        let second = ArtifactPageStore(stateStore: ArtifactStateStore(root: directory))
        let reopened = second.page(for: card, scope: .chat(chat))
        try await waitForCard(reopened)
        let state = try await cardState(reopened)
        let rolls = try await reopened.evaluateJavaScript("window.rollCount") as? Int
        XCTAssertEqual(state, changed)
        XCTAssertEqual(rolls, 0)
    }

    private static func interactiveCard() -> Artifact {
        Artifact(title: "Fixture", height: 240, html: """
            <!doctype html><meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline'">
            <body><input id="entry" value="start"><button id="roll">Roll</button><output id="result"></output>
            <script>
            window.rollCount = 0;
            document.getElementById('roll').onclick = () => {
                window.rollCount++;
                document.getElementById('result').textContent = String(Math.random());
            };
            </script></body>
            """)
    }

    @MainActor private func waitForCard(_ web: WKWebView, ready: String = "document.getElementById('entry') !== null") async throws {
        // Cold simulator WebContent launches can exceed six seconds during a clean build.
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
            if web.isUserInteractionEnabled, !web.isLoading,
               (try? await web.evaluateJavaScript(ready)) as? Bool == true { return }
        }
        throw NoikosError("The test card did not become ready: \(ready)")
    }

    @MainActor private func editCard(_ web: WKWebView) async throws -> [String] {
        // XCTest scripts cannot produce trusted touch events. Capture the
        // same snapshot from the isolated world after making the edits.
        _ = try await web.callAsyncJavaScript("""
            const entry = document.getElementById('entry');
            entry.value = 'changed';
            document.getElementById('roll').click();
            globalThis.noikosCaptureCardState();
            """, arguments: [:], in: nil, contentWorld: .world(name: "NoikosArtifactState"))
        let changed = try await cardState(web)
        XCTAssertEqual(changed.first, "changed")
        XCTAssertFalse(changed.last?.isEmpty ?? true)
        return changed
    }

    @MainActor private func cardState(_ web: WKWebView) async throws -> [String] {
        let result = try await web.evaluateJavaScript("[document.getElementById('entry').value, document.getElementById('result').textContent]")
        return try XCTUnwrap(result as? [String])
    }

    @MainActor func testOpenCardsWithoutModelOrArgumentsLeavesChatUntouched() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let library = SkillLibrary(directory: directory, defaults: store)
        let hub = ToolHub(defaults: store)
        hub.kiwixEnabled = false
        let chat = ChatSession(catalog: ModelCatalog(defaults: store), skills: library, hub: hub, defaults: store)
        chat.toolsEnabled = false
        chat.draft = "Сохранить черновик"
        let local = ["chart", "converter", "diagram", "expenses", "qr", "randomizer", "recipes"]
        for id in ["astronomy", "game", "beacons", "loom", "quiz", "trip"] {
            XCTAssertFalse(library.skills.contains { $0.id == id })
        }
        for id in local {
            XCTAssertTrue(library.canOpenCard(id), id)
            let card = try await chat.openCard(id)
            XCTAssertTrue(card.qr != nil || !card.html.isEmpty, id)
        }
        XCTAssertFalse(library.canOpenCard("weather"))
        library.setEnabled(false, for: "recipes")
        XCTAssertTrue(library.canOpenCard("recipes"))
        _ = try await chat.openCard("recipes")
        XCTAssertFalse(library.isEnabled("recipes"))
        library.setCardVisible(false, for: "recipes")
        XCTAssertTrue(library.standaloneCards.contains { $0.id == "recipes" })
        XCTAssertFalse(library.canOpenCard("recipes"))
        library.setEnabled(true, for: "recipes")
        let reopened = SkillLibrary(directory: directory, defaults: store)
        XCTAssertTrue(reopened.isEnabled("recipes"))
        XCTAssertFalse(reopened.canOpenCard("recipes"))
        reopened.setCardVisible(true, for: "recipes")
        XCTAssertTrue(SkillLibrary(directory: directory, defaults: store).canOpenCard("recipes"))
        do {
            _ = try await chat.openCard("recipes")
            XCTFail("Hidden card was opened")
        } catch is NoikosError {}
        XCTAssertEqual(chat.draft, "Сохранить черновик")
        XCTAssertFalse(chat.toolsEnabled)
        XCTAssertTrue(chat.items.isEmpty)
        XCTAssertNil(chat.selectedSkill)
        XCTAssertFalse(chat.busy)
    }

    @MainActor func testDiscoveryAndRendering() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let library = SkillLibrary(directory: directory, defaults: store)
        XCTAssertEqual(library.errors, [])
        XCTAssertEqual(library.specs().map(\.name), ["activate_skill", "list_skills"])
        let first = library.catalog([:])
        XCTAssertFalse(first.contains("page=2"))
        for info in library.enabledSkills {
            XCTAssertTrue(first.contains(info.title), info.title)
        }
        let query = ["query": "командам"]
        let result = library.catalog(query)
        XCTAssertTrue(result.contains("Рандомайзер"))
        XCTAssertFalse(result.contains("Астрономия"))
        for id in ["converter", "diagram", "expenses", "qr", "randomizer", "recipes"] {
            let skill = try library.activate(ToolCall(name: "activate_skill", arguments: ["name": id]))
            XCTAssertFalse(skill.instant)
            XCTAssertEqual(skill.tool?.name, "render_" + id)
            let artifact = try skill.render([:])
            let copy = try JSONDecoder().decode(Artifact.self, from: JSONEncoder().encode(artifact))
            if id == "qr" {
                XCTAssertTrue(copy.html.isEmpty)
                XCTAssertEqual(copy.qr?.kind, .url)
                XCTAssertThrowsError(try skill.render(["kind": "wifi", "password": "no"]))
            } else {
                XCTAssertTrue(copy.html.contains("connect-src 'none'"))
                XCTAssertNil(copy.qr)
            }
            if id == "randomizer" {
                XCTAssertNil(try skill.render(["count": 3]).initialResult)
                XCTAssertNil(try skill.render(["mode": "teams", "count": 3]).initialResult)
                let numbers = try skill.render(["mode": "numbers", "count": 3, "min": -1, "max": 1, "unique": true])
                let html = numbers.html.components(separatedBy: "application/octet-stream\">")
                let base64 = try XCTUnwrap(html.last?.components(separatedBy: "</script>").first)
                let bytes = try XCTUnwrap(Data(base64Encoded: base64))
                let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                let roll = try XCTUnwrap(payload["initialRoll"] as? [Int])
                XCTAssertEqual(payload["mode"] as? String, "numbers")
                XCTAssertEqual(roll.sorted(), [-1, 0, 1])
                XCTAssertTrue(numbers.initialResult?.contains(roll.map(String.init).joined(separator: ", ")) == true)
                XCTAssertThrowsError(try skill.render(["mode": "numbers", "count": 21]))
                XCTAssertThrowsError(try skill.render(["mode": "numbers", "initialRoll": [6]]))
                XCTAssertThrowsError(try skill.render(["mode": "numbers", "unique": true, "min": 0, "max": 0, "count": 2]))
                XCTAssertThrowsError(try skill.render(["mode": "teams", "items": "А\nА", "count": 2]))
                for mode in ["wheel", "dice", "bottle"] {
                    XCTAssertThrowsError(try skill.render(["mode": mode]))
                }
            }
        }
        library.setEnabled(false, for: "randomizer")
        XCTAssertFalse(library.catalog(query).contains("Рандомайзер"))
        XCTAssertFalse(library.specs()[0].summary.contains("Рандомайзер"))
        XCTAssertThrowsError(try library.activate(ToolCall(name: "activate_skill", arguments: ["name": "Рандомайзер"])))
    }

    @MainActor func testLargeCatalogKeepsDescriptionsOutOfInitialTools() throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let library = SkillLibrary(directory: directory, bundledDirectory: nil, defaults: store)
        for index in 1...25 {
            _ = try library.save(SkillDraft(title: "Помощник номер \(index)", summary: "Раздел\(100 + index)",
                                            instructions: "Внутренние инструкции номер \(index)"))
        }
        let specs = library.specs()
        XCTAssertEqual(specs.count, 2)
        XCTAssertLessThan(specs[0].summary.count, 245)
        XCTAssertFalse(specs[0].summary.contains("Раздел"))
        XCTAssertFalse(specs[0].summary.contains("инструкции"))
        XCTAssertTrue(library.catalog([:]).contains("page=2"))
        XCTAssertFalse(library.catalog(["page": 2]).contains("page=3"))
        let match = try XCTUnwrap(library.skills.first { !specs[0].summary.contains($0.title) })
        let listing = library.catalog(["query": match.summary])
        XCTAssertTrue(listing.contains(match.title))
        XCTAssertFalse(listing.contains("Внутренние инструкции"))
        let call = ToolCall(name: "activate_skill", arguments: ["name": match.title])
        XCTAssertEqual(try library.activate(call).id, match.id)
        library.setEnabled(false, for: match.id)
        XCTAssertThrowsError(try library.activate(call))
        XCTAssertFalse(library.catalog(["query": match.summary]).contains(match.summary))
    }

    @MainActor func testOptionalCardFieldsAndExpenseTransfers() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let library = SkillLibrary(directory: directory, defaults: store)
        @MainActor func load(_ id: String, data: [String: Any], ready: String) async throws -> WKWebView {
            let skill = try library.activate(ToolCall(name: "activate_skill", arguments: ["name": id]))
            let card = try skill.render(data)
            let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 300, height: card.height))
            web.loadHTMLString(card.html, baseURL: nil)
            try await waitForCard(web, ready: ready)
            return web
        }

        let bill = try await load("expenses", data: ["amount": 100, "people": 3], ready: """
            document.querySelector('#detail li')?.textContent.includes('33,34') &&
            document.getElementById('tip-row').hidden && document.querySelectorAll('[data-mode]').length === 2
            """)
        let withTips = try await bill.evaluateJavaScript("""
            (() => {
                const el = id => document.getElementById(id);
                el('add-tip').click();
                el('tipPercent').value = '20';
                el('tipPercent').dispatchEvent(new Event('input', {bubbles:true}));
                const result = el('result').textContent.includes('40,00') && !el('tip-row').hidden;
                el('remove-tip').click();
                return result && el('tip-row').hidden && el('detail').textContent.includes('33,34');
            })()
            """) as? Bool
        XCTAssertEqual(withTips, true)
        let shared = try await load("expenses", data: ["payments": "1000\n0", "tipPercent": 10], ready: """
            document.querySelector('#detail li')?.textContent.includes('Участник 2 → Участник 1') &&
            document.querySelector('#detail li').textContent.includes('500,00') &&
            document.querySelector('.payment .name').hidden
            """)
        let switchModes = try await shared.evaluateJavaScript("""
            (() => {
                document.querySelector('#add-names').click();
                const visible = !document.querySelector('.payment .name').hidden;
                document.querySelector('[data-mode=split]').click();
                return visible && !document.getElementById('tip-row').hidden && !document.getElementById('amount').value;
            })()
            """) as? Bool
        XCTAssertEqual(switchModes, true)
        _ = try await load("expenses", data: ["payments": "Аня: 10,01\nИгорь: 0"], ready: """
            document.querySelector('#detail li')?.textContent.includes('Игорь → Аня') &&
            !document.querySelector('.payment .name').hidden
            """)
        _ = try await load("chart", data: ["unit": "км"], ready: """
            document.querySelector('#name')?.parentElement.hidden && !document.querySelector('#unit').parentElement.hidden
            """)
        _ = try await load("randomizer", data: ["mode": "numbers", "count": 1], ready: """
            document.querySelector('#unique')?.hidden && !document.querySelector('#max-label').hidden
            """)
    }

    @MainActor func testConverterUsesRussianSizesAndKeepsMeasurements() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let library = SkillLibrary(directory: directory, defaults: store)
        let converter = try library.activate(ToolCall(name: "activate_skill", arguments: ["name": "converter"]))
        @MainActor func open(_ input: [String: Any]) async throws -> WKWebView {
            let card = try converter.render(input)
            let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 300, height: card.height))
            web.loadHTMLString(card.html, baseURL: nil)
            try await waitForCard(web, ready: "document.querySelector('#category')?.value !== '' && !!document.querySelector('#category')")
            return web
        }
        let shoe = try await open(["category": "shoes", "size": "42"])
        let values = try await shoe.evaluateJavaScript("""
        (() => {
          const el = key => document.getElementById(key);
          const change = (key, value, name = 'change') => {
            el(key).value = value;
            el(key).dispatchEvent(new Event(name, {bubbles:true}));
          };
          const result = () => el('result').textContent;
          const values = [el('system').value, result(), el('equivalents').querySelector('strong').textContent];
          change('system','EU');
          values.push(el('size').value);
          change('system','cm');
          values.push(el('measure').value);
          change('measure','27','input');
          values.push(el('caption').textContent, el('equivalents').children.length.toString());
          change('category','women');
          change('system','cm');
          change('measure','84','input');
          values.push(result());
          change('category','height');
          change('feet','5','input');
          change('inches','11','input');
          values.push(el('cm').value);
          change('category','shoes');
          values.push(el('measure').value);
          return values;
        })()
        """) as? [String]
        XCTAssertEqual(values, ["RU", "26,7 см", "43⅓", "43 1/3", "26,7", "Между размерами", "2", "RU 42", "180,34", "27"])

        let missing = try await open(["mode":"sizes", "category":"men", "size":"96", "from":"RU"])
        let message = try await missing.evaluateJavaScript("document.getElementById('caption').textContent")
        XCTAssertEqual(message as? String, "Вне сетки")
        let tall = try await open(["category":"height", "size":"5′11″"])
        let cm = try await tall.evaluateJavaScript("document.getElementById('cm').value")
        XCTAssertEqual(cm as? String, "180,34")
    }

    @MainActor func testDiagramZoomFitsAndDoesNotInterceptEditorOrNormalWheel() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let library = SkillLibrary(directory: directory, defaults: defaults)
        let skill = try library.activate(ToolCall(name: "activate_skill", arguments: ["name": "diagram"]))
        let card = try skill.render(["kind": "decision", "diagram":"a?: Вопрос\nb: Готово\na -> b: Да"])
        let store = ArtifactPageStore()
        defer { store.reset() }
        let web = store.page(for: card)
        web.frame = CGRect(x: 0, y: 0, width: 320, height: 492)
        try await waitForCard(web, ready: """
        window.noikosNativeZoom === true && !!window.noikosDiagramZoom &&
        !!parseInt(document.querySelector('#legend').textContent)
        """)
        let state = try await web.callAsyncJavaScript("""
        const el = key => document.getElementById(key);
        const scale = () => parseInt(el('legend').textContent);
        const initial = scale();
        const reduced = window.noikosDiagramZoom(.75, .2, .5);
        const smaller = scale() < initial;
        const up = window.noikosDiagramZoom(2, .5, .5);
        const bigger = scale() > initial;
        document.dispatchEvent(new KeyboardEvent('keydown', {key:'0',metaKey:true,cancelable:true}));
        const fit = scale() === initial;
        const wheel = ctrlKey => el('viewport').dispatchEvent(new WheelEvent('wheel', {deltaY:-40,ctrlKey,cancelable:true}));
        const untouched = wheel(false);
        const zoomWheel = !wheel(true);
        const enlarged = scale() > initial;
        el('edit').click();
        return [reduced, smaller, up, bigger, fit, untouched, zoomWheel, enlarged, !window.noikosDiagramZoom(1.25, null, null)];
        """, arguments: [:], in: nil, contentWorld: .page) as? [Bool]
        XCTAssertEqual(state, Array(repeating: true, count: 9))
    }

    @MainActor func testChartControlsStayInViewWhenTheCardWidens() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let library = SkillLibrary(directory: directory, defaults: store)
        let chart = try library.activate(ToolCall(name: "activate_skill", arguments: ["name": "chart"]))
        let card = try chart.render(["title": "Неделя", "points": [["label": "Пн", "value": 20], ["label": "Вт", "value": 18]]])
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 300, height: 304))
        web.loadHTMLString(card.html, baseURL: nil)
        for width in [300, 520, 360] {
            web.frame.size.width = CGFloat(width)
            try await waitForCard(web, ready: """
                innerWidth === \(width) && !!document.querySelector('.controls') &&
                document.querySelector('canvas').getBoundingClientRect().height > 80 &&
                document.querySelector('.controls').getBoundingClientRect().bottom <= innerHeight
                """)
        }
    }

    @MainActor func testRandomNumbersAndTotalSurviveResizeAndReplay() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let library = SkillLibrary(directory: directory, defaults: store)
        let skill = try library.activate(ToolCall(name: "activate_skill", arguments: ["name": "randomizer"]))
        for bound in [6, 8, 20, 1000] {
            let card = try skill.render(["mode": "numbers", "count": 12, "min": -bound, "max": bound, "unique": true])
            let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
            web.loadHTMLString(card.html, baseURL: nil)
            try await waitForCard(web, ready: "document.querySelectorAll('#lines li').length === 12")
            let query = "[...document.querySelectorAll('#lines li')].map(e => Number(e.textContent))"
            let faces = try await web.evaluateJavaScript(query) as? [Int]
            let values = try XCTUnwrap(faces)
            XCTAssertEqual(values.count, 12)
            XCTAssertEqual(Set(values).count, 12)
            XCTAssertTrue(values.allSatisfy { (-bound...bound).contains($0) })
            XCTAssertTrue(card.initialResult?.contains(values.map(String.init).joined(separator: ", ")) == true)
            let total = try await web.evaluateJavaScript("Number(document.querySelector('#result').textContent)") as? Int
            XCTAssertEqual(total, values.reduce(0, +))
            web.frame.size = CGSize(width: 390, height: 700)
            let resized = try await web.evaluateJavaScript(query) as? [Int]
            XCTAssertEqual(values, resized)
            let replayed = try await web.evaluateJavaScript("""
                (() => {
                    const button = document.getElementById('act');
                    button.click();
                    const rolled = \(query);
                    const outcome = button.dataset.cardResult;
                    button.click();
                    button.dataset.cardReplay = outcome;
                    button.click();
                    return [rolled, \(query)];
                })()
                """) as? [[Int]]
            let rolls = try XCTUnwrap(replayed)
            XCTAssertEqual(rolls.first?.count, 12)
            XCTAssertEqual(rolls.first, rolls.last)
        }
    }

    @MainActor func testRecipeCardServingsAndPantry() async throws {
        let suite = UUID().uuidString
        let store = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer { store.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: directory) }
        let library = SkillLibrary(directory: directory, defaults: store)
        let recipes = try library.activate(ToolCall(name: "activate_skill", arguments: ["name": "recipes"]))
        XCTAssertThrowsError(try recipes.render(["servings": 13]))
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 340, height: 640), configuration: config)

        func open(_ arguments: [String: Any]) async throws {
            let card = try recipes.render(arguments)
            web.loadHTMLString(card.html, baseURL: nil)
            try await waitForCard(web, ready: "document.getElementById('results')?.children.length > 0")
        }

        try await open([:])
        let grouped = try await web.evaluateJavaScript("""
        (() => {
          const names = () => [...document.querySelectorAll('#results strong')].map(e => e.textContent);
          const family = [...document.querySelectorAll('#results button')].find(row => row.querySelector('strong').textContent === 'Гречка');
          const collapsed = !names().includes('Гречка с котлетами') && family.textContent.includes('5 вариантов');
          family.click();
          const options = document.querySelectorAll('#variants button').length;
          document.getElementById('back').click();
          const search = document.getElementById('ingredients');
          search.value = 'гречка с котлетой';
          search.dispatchEvent(new Event('input'));
          return [collapsed, options, names()[0]].map(String);
        })()
        """)
        XCTAssertEqual(grouped as? [String], ["true", "5", "Гречка с котлетами"])

        try await open(["dish": "как сварить гречку"])
        let state = try await web.evaluateJavaScript("""
        (() => {
          const text = id => document.getElementById(id).textContent;
          const grams = () => document.querySelector('#shopping .amount').textContent;
          const macros = text('macros');
          const start = [text('name'), text('servings'), grams()];
          document.getElementById('minus').click();
          const minimum = [text('servings'), grams(), document.getElementById('minus').disabled];
          for (let i=0; i<12; i++) document.getElementById('plus').click();
          return [...start, ...minimum, text('servings'), grams(), document.getElementById('plus').disabled,
                  text('macros') === macros, document.getElementById('detail').hidden].map(String);
        })()
        """)
        XCTAssertEqual(state as? [String], ["Гречка", "2", "140 г", "1", "70 г", "true", "12", "840 г", "true", "true", "false"])
        try await open(["ingredients": "курица, рис", "servings": 4])
        let first = try await web.evaluateJavaScript("""
        (() => {
          document.querySelector('#results .result').click();
          return ['name','servings'].map(id => document.getElementById(id).textContent);
        })()
        """)
        XCTAssertEqual(first as? [String], ["Рис с курицей и овощами", "4"])
        let variant = try await web.evaluateJavaScript("""
        (() => {
          const text = id => document.getElementById(id).textContent;
          const beforeSteps = text('steps');
          const beforeMacros = text('macros');
          const option = [...document.querySelectorAll('#variants button')].find(button => button.textContent === 'С яйцом');
          option.click();
          const pantryMatch = [...document.querySelectorAll('#shopping li')].find(entry => entry.textContent.startsWith('Рис, сухой'));
          const pantryMissing = [...document.querySelectorAll('#shopping li')].find(entry => entry.textContent.startsWith('Яйца'));
          return [text('name'), text('servings'), pantryMatch.querySelector('.amount').textContent,
                  Boolean(pantryMatch.querySelector('.availability')), Boolean(pantryMissing.querySelector('.availability')),
                  beforeSteps !== text('steps'), beforeMacros !== text('macros'),
                  option.getAttribute('aria-pressed')].map(String);
        })()
        """)
        XCTAssertEqual(variant as? [String], ["Жареный рис с яйцом и горошком", "4", "260 г", "false", "true", "true", "true", "true"])

        try await open(["dish": "гречка с котлетой", "servings": 3])
        let direct = try await web.evaluateJavaScript("""
        [document.getElementById('name').textContent, document.getElementById('servings').textContent,
         document.querySelector('#variants [aria-pressed=true]').textContent]
        """)
        XCTAssertEqual(direct as? [String], ["Гречка с котлетами", "3", "С котлетами"])
    }

    func testQRRoundTrip() throws {
        let wifi = QRCodec.wifi(name: "Cafe;2", password: "p,a:ss", open: false)
        XCTAssertEqual(wifi, #"WIFI:T:WPA;S:Cafe\;2;P:p\,a\:ss;H:false;;"#)
        XCTAssertFalse(QRCodec.wifi(name: "Guest", password: "discard", open: true).contains("discard"))
        let contact = QRCodec.contact(name: "Анна", phone: "+123456", email: "anna@example.org")
        for value in [wifi, contact, "https://example.org/", "Привет, мир!"] {
            let data = try XCTUnwrap(QRCodec.image(value)?.pngData())
            XCTAssertEqual(try QRCodec.read(data), [value])
        }
        XCTAssertNil(QRCodec.image(String(repeating: "а", count: 1001)))
    }

    func testLocalQRPhotoExcludedFromModelHistory() throws {
        let image = Attachment(name: "qr.jpg", text: "private", jpeg: Data([1]))
        let file = Attachment(name: "other.txt", text: "public")
        let item = ChatItem(user: true, attachments: [image, file], localQR: true)
        let copy = try JSONDecoder().decode(ChatItem.self, from: JSONEncoder().encode(item))
        for vision in [false, true] {
            let turn = copy.turn(vision: vision)
            XCTAssertTrue(turn.images.isEmpty)
            XCTAssertFalse(turn.text.contains("private"))
            XCTAssertTrue(turn.text.contains("public"))
        }
    }

    func testRandomizerResultsAreValidAndMatchCard() throws {
        for _ in 0..<20 {
            var args: [String: Any] = ["mode": "teams", "items": " А \nБ\nВ\nГ\nД\nД", "count": 2]
            let result = try XCTUnwrap(RandomSelection.prepare(&args))
            let teams = try XCTUnwrap(args["initialGroups"] as? [[String]])
            XCTAssertEqual(teams.map(\.count), [3, 2])
            XCTAssertEqual(teams.flatMap { $0 }.sorted(), ["А","Б","В","Г","Д"])
            for team in teams { XCTAssertTrue(result.contains(team.joined(separator: ", "))) }
            var draw: [String: Any] = ["items": "A\nB\nB\nC", "count": 2]
            let text = try XCTUnwrap(RandomSelection.prepare(&draw))
            let choices = try XCTUnwrap(draw["initialDraw"] as? [String])
            XCTAssertEqual(Set(choices).count, 2)
            XCTAssertTrue(text.contains(choices.joined(separator: ", ")))
        }
    }

    @MainActor func testNativePinchIsInstalledOnlyForDiagramPages() async throws {
        func card(with marker: String) -> Artifact {
            Artifact(title: "Test", height: 300, html: """
            <!doctype html><html><head>\(marker)
            <script>window.nativePinchAtLoad = window.noikosNativeZoom === true;</script>
            </head><body><input id="entry"></body></html>
            """)
        }
        let store = ArtifactPageStore()
        defer { store.reset() }
        let diagram = card(with: #"<meta name="noikos-diagram" content="1">"#)
        let web = store.page(for: diagram)
        let other = store.page(for: card(with: ""))
        try await waitForCard(web)
        try await waitForCard(other)

        let diagramFlag = try await web.evaluateJavaScript("window.nativePinchAtLoad")
        let otherFlag = try await other.evaluateJavaScript("window.nativePinchAtLoad")
        XCTAssertEqual(diagramFlag as? Bool, true)
        XCTAssertEqual(otherFlag as? Bool, false)
        XCTAssertFalse(other.gestureRecognizers?.contains { $0.name == "NoikosDiagramPinch" } == true)

        let pinch = try XCTUnwrap(web.gestureRecognizers?.first { $0.name == "NoikosDiagramPinch" } as? UIPinchGestureRecognizer)
        let pagePinch = try XCTUnwrap(web.scrollView.pinchGestureRecognizer)
        XCTAssertFalse(pinch.canBePrevented(by: pagePinch))
        XCTAssertEqual(pinch.delegate?.gestureRecognizer?(pinch, shouldRecognizeSimultaneouslyWith: pagePinch), false)
        XCTAssertFalse(pinch.cancelsTouchesInView)
        XCTAssertFalse(pinch.delaysTouchesBegan)
        XCTAssertFalse(pinch.delaysTouchesEnded)
        web.scrollView.isScrollEnabled = false
        XCTAssertTrue(pinch.isEnabled)
        web.scrollView.isScrollEnabled = true
        XCTAssertTrue(store.page(for: diagram) === web)
        XCTAssertEqual(web.gestureRecognizers?.filter { $0.name == "NoikosDiagramPinch" }.count, 1)
    }
}
