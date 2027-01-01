import SwiftUI

extension ContextUsage {
    var fraction: Double {
        guard limit > 0 else { return 0 }
        return min(1, max(0, Double(tokens) / Double(limit)))
    }

    var percentage: String {
        let value: String
        if fraction == 0 { value = "0" }
        else if fraction < 0.01 { value = "<1" }
        else if fraction < 1 { value = String(min(99, Int((fraction * 100).rounded()))) }
        else { value = "100" }
        return value + "%"
    }
}

struct ContextGauge: View {
    let usage: ContextUsage

    var body: some View {
        let nearLimit = usage.tokens >= usage.softInputLimit
        Circle()
            .stroke(Color.secondary.opacity(0.22), lineWidth: 2.25)
            .overlay {
                Circle()
                    .trim(from: 0, to: usage.fraction)
                    .stroke(nearLimit ? Color.orange : Color.indigo,
                            style: StrokeStyle(lineWidth: 2.25, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: 13, height: 13)
            .accessibilityHidden(true)
    }
}

struct ConversationDetails: View {
    @ObservedObject var chat: ChatSession
    let modelName: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label(modelName, systemImage: chat.usesRemote ? "cloud" : "iphone")
                        .font(.headline)
                    if !chat.isCaptioning {
                        NavigationLink {
                            ChatRoleDetails(role: chat.roles.selected, prompt: chat.rolePrompt)
                        } label: {
                            LabeledContent("Роль", value: chat.roles.selected.title)
                        }
                    }
                    LabeledContent("Окно контекста", value: "\(chat.contextLimit) токенов")
                    if let options = chat.configuration?.settings, !chat.isCaptioning {
                        LabeledContent("Автосжатие", value: options.autoCompact ? "Вкл." : "Выкл.")
                        switch chat.capabilities.thinking {
                        case .toggle: LabeledContent("Рассуждения", value: options.thinking ? "Вкл." : "Выкл.")
                        case .always: LabeledContent("Рассуждения", value: "Всегда")
                        case .effort: LabeledContent("Усилие", value: options.effort.title)
                        default: EmptyView()
                        }
                    }
                }
                if chat.contextUsage != nil || !chat.memory.summary.isEmpty {
                    Section("Контекст") {
                        if let usage = chat.contextUsage {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(chat.usageIsEstimate ? "Оценка запроса" : "Запрос и ответ")
                                    Spacer()
                                    Text("\(usage.tokens) / \(usage.limit) · \(usage.percentage)")
                                        .monospacedDigit()
                                }.font(.footnote).foregroundStyle(.secondary)
                                ProgressView(value: usage.fraction)
                            }.padding(.vertical, 4)
                        }
                        if !chat.memory.summary.isEmpty {
                            DisclosureGroup("Резюме диалога") {
                                Text(chat.memory.summary).font(.subheadline).textSelection(.enabled)
                                if !chat.memory.earlierRequests.isEmpty {
                                    Text("Из прежних сообщений").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                    ForEach(chat.memory.earlierRequests.indices, id: \.self) { i in
                                        Text(chat.memory.earlierRequests[i]).font(.footnote).textSelection(.enabled)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Этот чат").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }
    }
}

struct ModelTuning: View {
    @ObservedObject var chat: ChatSession
    @ObservedObject var catalog: ModelCatalog
    @Environment(\.dismiss) private var dismiss
    @State private var removingAdapter: ModelStudioAdapter?

    private var defaultIsCaptioning: Bool { catalog.current?.family == .joycaption }

    private var imageSupport: String {
        if catalog.checkingModel { return "Проверяю…" }
        if defaultIsCaptioning { return chat.defaultCapabilities.vision ? "Описание одного изображения" : "Нужен совместимый модуль зрения" }
        if chat.defaultCapabilities.vision { return "Анализ моделью" }
        if catalog.current?.projector != nil { return "Нужен модуль зрения" }
        return "OCR на iPhone"
    }

    private var temperature: Binding<Float> {
        Binding(get: { chat.settings.temperature ?? chat.defaultCapabilities.defaultTemperature ?? 0.7 },
                set: { chat.settings.temperature = ($0 * 20).rounded() / 20 })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label(catalog.current?.displayName ?? catalog.remoteProfile.displayName, systemImage: catalog.isRemote ? "cloud" : "iphone")
                        .font(.headline)
                    if chat.defaultCapabilities.thinking == .toggle {
                        Toggle(isOn: $chat.settings.thinking) { Label("Рассуждения", systemImage: "brain.head.profile") }
                    } else if chat.defaultCapabilities.thinking == .effort {
                        Picker("Усилие", selection: $chat.settings.effort) {
                            ForEach(catalog.remoteProfile.reasoningLevels, id: \.self) { Text($0.title).tag($0) }
                        }
                    } else if chat.defaultCapabilities.thinking == .always {
                        LabeledContent("Рассуждения", value: "Всегда")
                    }
                    LabeledContent("Изображения", value: imageSupport)
                } header: {
                    if chat.hasStarted { Text("По умолчанию") }
                }
                if !chat.studioAdapters.isEmpty {
                    adapterSection
                }
                Section {
                    Picker("Окно контекста", selection: $chat.settings.contextLimit) {
                        ForEach(GenerationSettings.windows, id: \.self) { amount in
                            Text("\(amount / 1024)K").tag(amount)
                                .disabled(amount > (chat.defaultCapabilities.maxContext ?? 16384))
                        }
                    }
                    if !catalog.isRemote {
                        LabeledContent("В памяти после ответа", value: "до \(LocalOptions.idleMinutes(for: chat.settings.effectiveLimit(chat.defaultCapabilities))) мин")
                    }
                    if !defaultIsCaptioning { Toggle("Автосжатие", isOn: $chat.settings.autoCompact) }
                } header: { Text("Контекст") }
                footer: {
                    if defaultIsCaptioning {
                        Text("В окно входят текущее изображение, инструкция и описание.")
                    } else {
                        Text(chat.settings.autoCompact
                             ? "При заполнении окна на 80% сначала сокращаются результаты поиска и других инструментов. Если места всё ещё мало, модель сожмёт старые реплики. Чат и источники останутся на экране."
                             : "При заполнении окна можно продолжить работу в новом чате.")
                    }
                    if catalog.isRemote {
                        Text("Для внешнего сервера объём запроса оценивается приблизительно.")
                    } else {
                        Text("При смене модели или нехватке памяти загрузка может потребоваться раньше.")
                    }
                }
                if chat.supportsTemperature {
                    Section {
                        Toggle(isOn: Binding(get: { chat.settings.temperature != nil }, set: {
                            chat.settings.temperature = $0 ? temperature.wrappedValue : nil
                        })) {
                            HStack {
                                Text("Температура")
                                Spacer()
                                if chat.settings.temperature != nil {
                                    Text(temperature.wrappedValue.formatted(.number.precision(.fractionLength(2))))
                                        .foregroundStyle(.indigo).monospacedDigit()
                                } else {
                                    Text(chat.defaultCapabilities.defaultTemperature.map { "Авто · " + $0.formatted() } ?? "Авто")
                                        .foregroundStyle(.secondary).font(.subheadline)
                                }
                            }
                        }
                        if chat.settings.temperature != nil {
                            Slider(value: temperature, in: 0...2, step: 0.05) {
                                Text("Температура")
                            } minimumValueLabel: { Text("0") } maximumValueLabel: { Text("2") }
                        }
                    } footer: {
                        if let suggested = chat.defaultCapabilities.defaultTemperature, !catalog.isRemote {
                            Text("По умолчанию для этой модели используется температура \(suggested.formatted()). Включите ручную настройку, чтобы изменить её.")
                        } else {
                            Text("Низкая температура делает ответы предсказуемее, высокая даёт больше разнообразия.")
                        }
                    }
                }
                Button("Сбросить параметры модели") {
                    chat.settings = .init(effort: catalog.isRemote ? catalog.remoteProfile.reasoning : .automatic)
                }
            }
            .navigationTitle("Параметры модели").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
            .modifier(AdapterRemoval(chat: chat, target: $removingAdapter))
        }
    }

    private var adapterSection: some View {
        Section {
            ForEach(chat.studioAdapters) { adapter in
                DisclosureGroup(adapter.title) {
                    let strength = Binding(get: { chat.studioAdapterStrength(adapter.id) },
                                           set: { chat.updateStudioAdapter(adapter.id, strength: $0) })
                    LabeledContent("Сила", value: strength.wrappedValue.formatted(.number.precision(.fractionLength(2))))
                    Slider(value: strength, in: 0...2, step: 0.05) {
                        Text("Сила адаптера")
                    } minimumValueLabel: { Text("0") } maximumValueLabel: { Text("2") }
                    Button("Удалить LoRA с iPhone…", role: .destructive) { removingAdapter = adapter }
                }
            }
        } header: {
            Text("LoRA")
        }
        .disabled(chat.studioAdapterControlsDisabled)
    }
}

private struct AdapterRemoval: ViewModifier {
    @ObservedObject var chat: ChatSession
    @Binding var target: ModelStudioAdapter?
    @State private var error: String?

    func body(content: Content) -> some View {
        content
            .alert("Удалить LoRA с iPhone?", isPresented: Binding(
                get: { target != nil }, set: { if !$0 { target = nil } }
            ), presenting: target) { adapter in
                Button("Удалить с iPhone", role: .destructive) {
                    do { try chat.removeStudioAdapter(adapter) }
                    catch { self.error = error.localizedDescription }
                }.disabled(chat.studioAdapterControlsDisabled)
                Button("Отмена", role: .cancel) {}
            } message: { adapter in
                Text("«\(adapter.title)» будет удалена только с этого iPhone. Копия на Mac и базовая модель сохранятся.")
            }
            .alert("Не удалось удалить LoRA", isPresented: Binding(
                get: { error != nil }, set: { if !$0 { error = nil } }
            )) { Button("OK", role: .cancel) {} } message: { Text(error ?? "") }
    }
}

struct LocalCardsView: View {
    @ObservedObject var chat: ChatSession
    @ObservedObject var library: SkillLibrary

    var body: some View {
        List(library.enabledSkills.filter { library.canOpenCard($0.id) }) { skill in
            NavigationLink {
                StandaloneCard(chat: chat, skillID: skill.id)
            } label: {
                Label(skill.title, systemImage: "rectangle.on.rectangle")
            }
        }
        .navigationTitle("Локальные карточки")
    }
}

private struct StandaloneCard: View {
    let chat: ChatSession
    let skillID: String
    @State private var artifact: Artifact?
    @State private var failure: String?

    var body: some View {
        Group {
            if let artifact {
                if let seed = artifact.qr {
                    ScrollView { QRCard(seed: seed, photo: nil) }
                } else {
                    GeometryReader { area in
                        ArtifactView(artifact: artifact, viewportHeight: area.size.height,
                                     expanded: true, toggleExpansion: nil)
                    }
                }
            } else if let failure {
                ContentUnavailableView("Не удалось открыть карточку", systemImage: "doc.text",
                                       description: Text(failure))
            } else {
                ProgressView()
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 8)
        .navigationTitle(artifact?.title ?? "").navigationBarTitleDisplayMode(.inline)
        .task(id: skillID) {
            guard artifact == nil else { return }
            do { artifact = try await chat.openCard(skillID) }
            catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }
    }
}
