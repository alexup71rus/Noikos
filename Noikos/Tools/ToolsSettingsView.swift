import SwiftUI
#if canImport(NoikosSearchKit)
import NoikosSearchKit
#endif

struct ToolsSettingsView: View {
    @ObservedObject var hub: ToolHub
    @State private var serverName = ""
    @State private var serverURL = ""
    @State private var serverToken = ""
    @State private var pendingApproval: SkillServer?
    @State private var tokenServer: SkillServer?
    @State private var skillToken = ""
    @State private var error = ""

    var body: some View {
        Form {
            Section {
                Toggle("Разрешить MCP", isOn: $hub.mcpEnabled)
                ForEach(hub.manualServers) { server in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(server.name)
                        Text(server.url.absoluteString).font(.caption).foregroundStyle(.secondary)
                    }
                    .swipeActions {
                        Button("Удалить", role: .destructive) { perform { try hub.removeServer(server) } }
                    }
                }
                DisclosureGroup("Добавить сервер") {
                    TextField("Имя", text: $serverName)
                    TextField("HTTPS-адрес", text: $serverURL).keyboardType(.URL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Токен Bearer (если нужен)", text: $serverToken)
                    Button("Сохранить сервер") {
                        perform {
                            try hub.addServer(name: serverName, address: serverURL, token: serverToken)
                            serverName = ""
                            serverURL = ""
                            serverToken = ""
                        }
                    }
                    .disabled(serverName.isEmpty || serverURL.isEmpty)
                }
            } header: {
                Text("Серверы MCP")
            } footer: {
                Text("Подключение открывается по запросу. Адрес должен поддерживать MCP Streamable HTTP.")
            }

            if !hub.registeredSkillServers.isEmpty {
                Section("Серверы навыков") {
                    ForEach(Array(hub.registeredSkillServers.enumerated()), id: \.offset) { _, server in
                        VStack(alignment: .leading, spacing: 4) {
                            Toggle(server.name, isOn: Binding(get: { hub.isApproved(server) }, set: { allowed in
                                if allowed { pendingApproval = server }
                                else { hub.setApproval(false, for: server) }
                            }))
                            Text(server.url.absoluteString).font(.caption).foregroundStyle(.secondary)
                            Button("Настроить токен Bearer") { tokenServer = server; skillToken = "" }
                                .font(.subheadline)
                        }
                    }
                }
            }
        }
        .navigationTitle("Серверы MCP")
        .navigationBarTitleDisplayMode(.inline)
        .tint(.indigo)
        .confirmationDialog("Разрешить подключение?", isPresented: Binding(
            get: { pendingApproval != nil }, set: { if !$0 { pendingApproval = nil } }
        ), titleVisibility: .visible, presenting: pendingApproval) { server in
            Button("Разрешить") { hub.setApproval(true, for: server); pendingApproval = nil }
        } message: { server in
            Text("Навык сможет отправлять запросы на \(server.url.absoluteString).")
        }
        .alert("Токен Bearer", isPresented: Binding(get: { tokenServer != nil }, set: { if !$0 { tokenServer = nil } }),
               presenting: tokenServer) { server in
            SecureField("Токен", text: $skillToken)
            Button("Сохранить") {
                perform { try hub.setSkillBearer(skillToken, for: server); skillToken = "" }
            }
            Button("Отмена", role: .cancel) { skillToken = "" }
        } message: { _ in
            Text("Чтобы удалить токен, сохраните пустое поле.")
        }
        .alert("Не удалось сохранить", isPresented: Binding(get: { !error.isEmpty }, set: { if !$0 { error = "" } })) {
            Button("Закрыть") { error = "" }
        } message: { Text(error) }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() }
        catch { self.error = error.localizedDescription }
    }
}

struct WebSearchSettings: View {
    @ObservedObject var hub: ToolHub
    @State private var langSearchKey = ""
    @State private var braveKey = ""
    @State private var error = ""

    var body: some View {
        Form {
            Section {
                Picker("Поиск", selection: $hub.webSearchProvider) {
                    ForEach(hub.searchProviders, id: \.self) { provider in
                        Text(provider.rawValue).tag(provider)
                    }
                }
#if canImport(NoikosSearchKit)
                if hub.webSearchProvider == .noikos {
                    Toggle("Дополнять из интернета", isOn: $hub.noikosAllowsFreshRead)
                }
#endif
                if hub.webSearchProvider == .duckDuckGo {
                    Toggle("Предпочитать русскоязычные сайты", isOn: $hub.preferRussianSearchDomains)
                }
            } footer: {
#if canImport(NoikosSearchKit)
                if hub.webSearchProvider == .noikos {
                    Text(hub.noikosAllowsFreshRead
                         ? "Поиск работает по сохранённым страницам. Для загрузки оригинала Noikos спросит разрешение."
                         : "Noikos ищет и читает сохранённые страницы.")
                }
#endif
            }
            Section("Локальный индекс и новости") {
#if canImport(NoikosSearchKit)
                NoikosSearchButton(database: hub.searchDatabase)
#else
                Text(hub.webSearchProvider == .noikos
                     ? "Для работы поиска выберите другой провайдер. Индекс и подписки требуют сборки с Noikos Search."
                     : "Для индекса и подписок RSS и Atom нужна сборка с Noikos Search.")
                    .foregroundStyle(.secondary)
#endif
            }
            if hub.webSearchProvider == .langSearch {
                Section {
                    Toggle("Сначала поиск по сайтам .ru", isOn: $hub.preferRussianSearchDomains)
                } footer: {
                    Text("Для кириллицы без фильтра «site:». Если в .ru нет результатов, поиск продолжится по всему интернету.")
                }
                providerSection(.langSearch, key: $langSearchKey, hasKey: hub.hasLangSearchKey,
                                url: URL(string: "https://langsearch.com/dashboard")!, save: hub.setLangSearchKey)
            }
            if hub.webSearchProvider == .brave {
                providerSection(.brave, key: $braveKey, hasKey: hub.hasBraveKey,
                                url: URL(string: "https://api-dashboard.search.brave.com/register")!, save: hub.setBraveKey)
            }
        }
        .navigationTitle("Веб-поиск и RSS")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Не удалось сохранить", isPresented: Binding(get: { !error.isEmpty }, set: { if !$0 { error = "" } })) {
            Button("Закрыть") { error = "" }
        } message: { Text(error) }
    }

    private func providerSection(_ provider: SearchProvider, key: Binding<String>, hasKey: Bool, url: URL,
                                 save: @escaping (String) throws -> Void) -> some View {
        let name = provider.rawValue
        return Section {
            SecureField(hasKey ? "Новый ключ \(name)" : "Ключ \(name)", text: key)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            if !key.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button("Сохранить ключ") {
                    perform {
                        try save(key.wrappedValue)
                        key.wrappedValue = ""
                    }
                }
            }
            if hasKey {
                Button("Удалить ключ \(name)", role: .destructive) {
                    perform {
                        try save("")
                        key.wrappedValue = ""
                    }
                }
            }
            Link("Получить ключ \(name)", destination: url)
        } header: {
            Text(name)
        }
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() }
        catch { self.error = error.localizedDescription }
    }
}

struct PersonalFactsView: View {
    @ObservedObject var hub: ToolHub
    @ObservedObject private var reminders: ReminderStore

    init(hub: ToolHub) {
        self.hub = hub
        self.reminders = hub.reminders
    }

    @State private var reminderDraft: ReminderDraft?
    @State private var query = ""
    @State private var editing: PersonalFact?
    @State private var deleting: PersonalFact?
    @State private var editorOpen = false
    @State private var text = ""
    @State private var error = ""

    var body: some View {
        VStack(spacing: 0) {
            Picker("Память", selection: $reminders.showsReminders) {
                Text("Факты").tag(false)
                Text("Напоминания").tag(true)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 8)
            .accessibilityIdentifier("memory.section")

            if reminders.showsReminders {
                ReminderPreferences(store: hub.reminders) { reminderDraft = ReminderDraft(editing: $0) }
            } else {
                facts
            }
        }
        .navigationTitle("Память")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    if reminders.showsReminders { reminderDraft = ReminderDraft() }
                    else { edit(nil) }
                } label: {
                    Label(reminders.showsReminders ? "Добавить напоминание" : "Добавить факт", systemImage: "plus")
                }
                .accessibilityIdentifier(reminders.showsReminders ? "reminders.add" : "facts.add")
            }
        }
        .sheet(item: $reminderDraft) { draft in
            ReminderEditor(store: hub.reminders, draft: draft)
        }
    }

    private var facts: some View {
        List {
            Section {
                Toggle("Искать и сохранять факты", isOn: $hub.factsEnabled)
            }
            Section {
                let visible = hub.facts.filter { query.isEmpty || $0.text.localizedStandardContains(query) }
                if visible.isEmpty {
                    Text(query.isEmpty ? "Пока нет сохранённых фактов." : "Ничего не найдено.")
                        .foregroundStyle(.secondary)
                }
                ForEach(visible) { fact in
                    HStack(spacing: 8) {
                        Button { edit(fact) } label: {
                            Text(fact.text)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Menu {
                            Button("Напомнить об этом…", systemImage: "bell") {
                                reminderDraft = ReminderDraft(title: fact.text)
                            }
                            Button("Удалить…", systemImage: "trash", role: .destructive) { deleting = fact }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .font(.title3)
                                .foregroundStyle(.secondary)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Действия с фактом")
                    }
                    .swipeActions {
                        Button("Удалить", role: .destructive) { deleting = fact }
                    }
                }
            } header: {
                Text("\(hub.facts.count) из \(ToolHub.factLimit)")
            } footer: {
                Text("Когда память заполнится, новый факт заменит запись, которую обновляли раньше остальных.")
            }
        }
        .searchable(text: $query, prompt: "Поиск по фактам")
        .sheet(isPresented: $editorOpen) {
            NavigationStack {
                Form {
                    TextEditor(text: $text).frame(minHeight: 140)
                    Text("\(text.count) из 400").foregroundStyle(.secondary)
                }
                .navigationTitle(editing == nil ? "Новый факт" : "Правка факта")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Отмена") { editorOpen = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Сохранить") {
                            do {
                                try hub.checkFact(editing)
                                try hub.saveFact(id: editing?.id, text: text)
                                editorOpen = false
                            } catch {
                                self.error = error.localizedDescription
                            }
                        }
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.count > 400)
                    }
                }
                .alert("Ошибка", isPresented: Binding(get: { !error.isEmpty }, set: { if !$0 { error = "" } })) {
                    Button("Закрыть") { error = "" }
                } message: { Text(error) }
            }
            .tint(.indigo)
            .presentationDetents([.medium, .large])
        }
        .confirmationDialog("Удалить факт?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { fact in
            Button("Удалить", role: .destructive) {
                do {
                    try hub.checkFact(fact)
                    try hub.deleteFact(fact.id)
                } catch { self.error = error.localizedDescription }
                deleting = nil
            }
        }
        .alert("Не удалось удалить факт", isPresented: Binding(get: { !editorOpen && !error.isEmpty }, set: { if !$0 { error = "" } })) {
            Button("Закрыть") { error = "" }
        } message: { Text(error) }
    }

    private func edit(_ fact: PersonalFact?) {
        editing = fact
        text = fact?.text ?? ""
        editorOpen = true
    }
}
