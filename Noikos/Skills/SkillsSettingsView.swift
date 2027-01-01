import SwiftUI

struct SkillsSettingsView: View {
    let chat: ChatSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showCards = false
    @State private var editingCards = false
    @ObservedObject var library: SkillLibrary
    @State private var draft: SkillDraft?
    @State private var problem: String?
    var improve: ((String) async throws -> SkillDraft)? = nil
    var remote = false

    private var authoredSkills: [SkillInfo] {
        library.skills.filter(\.isAuthored).sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private var otherSkills: [SkillInfo] { library.skills.filter { !$0.isAuthored } }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Раздел", selection: $showCards) {
                Text("Навыки чата").tag(false)
                Text("Карточки").tag(true)
            }
            .pickerStyle(.segmented).padding(.horizontal).padding(.vertical, 8)
            .onChange(of: showCards) { editingCards = false }
            Group {
                if showCards { cards }
                else { skills }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: showCards)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("Навыки и карточки")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showCards {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) { editingCards.toggle() }
                    } label: {
                        if editingCards { Label("Готово", systemImage: "checkmark") }
                        else { Label("Изменить список", systemImage: "slider.horizontal.3") }
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("editCards")
                }
            }
        }
    }

    private var cards: some View {
        let available = library.standaloneCards
        let shown = available.filter { !library.hiddenCardIDs.contains($0.id) }
        return List {
            Section {
                if editingCards {
                    ForEach(available) { card in
                        Toggle(isOn: Binding(
                            get: { !library.hiddenCardIDs.contains(card.id) },
                            set: { library.setCardVisible($0, for: card.id) }
                        )) { cardTitle(card) }
                        .accessibilityIdentifier("showCard." + card.id)
                    }
                } else if shown.isEmpty {
                    Button("Выбрать карточки") { editingCards = true }
                } else {
                    ForEach(shown) { card in
                        NavigationLink {
                            StandaloneCard(chat: chat, skillID: card.id)
                        } label: {
                            cardTitle(card)
                        }
                        .accessibilityIdentifier("openCard." + card.id)
                    }
                }
            } header: {
                Text(editingCards ? "Показывать в списке" : "Открыть без модели")
            }
        }
    }

    private func badge(_ skill: SkillInfo) -> some View {
        let icon: (String, Color) = switch skill.id {
        case "chart": ("chart.xyaxis.line", .indigo)
        case "converter": ("arrow.left.arrow.right", .blue)
        case "currency": ("rublesign", .mint)
        case "diagram": ("point.3.connected.trianglepath.dotted", .purple)
        case "expenses": ("receipt", .teal)
        case "qr": ("qrcode", .primary)
        case "randomizer": ("shuffle", .pink)
        case "recipes": ("fork.knife", .orange)
        case "reminders": ("checklist", .red)
        case "weather": ("cloud.sun.fill", .cyan)
        default: (skill.artifactTool == nil ? "doc.text" : "rectangle.on.rectangle", .indigo)
        }
        return Image(systemName: icon.0)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(icon.1)
            .frame(width: 33, height: 33)
            .background(icon.1.opacity(0.12), in: .rect(cornerRadius: 10))
            .accessibilityHidden(true)
    }

    private func cardTitle(_ card: SkillInfo) -> some View {
        HStack(spacing: 12) {
            badge(card)
            Text(card.title)
        }
    }

    private var skills: some View {
        List {
            Section("Мои навыки") {
                Button("Создать навык", systemImage: "plus.circle") { draft = SkillDraft() }
                ForEach(authoredSkills) { skill in
                    HStack(spacing: 12) {
                        Button {
                            edit(skill)
                        } label: {
                            HStack {
                                skillDetails(skill)
                                Spacer(minLength: 4)
                                Image(systemName: "pencil")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityHint("Редактировать навык")
                        Toggle("Включить \(skill.title)", isOn: enablement(of: skill))
                            .labelsHidden()
                            .fixedSize()
                    }
                }
            }
            if !otherSkills.isEmpty {
                Section {
                    ForEach(otherSkills) { skill in
                        HStack(spacing: 12) {
                            badge(skill)
                            skillDetails(skill)
                            Spacer(minLength: 2)
                            Toggle("Включить \(skill.title)", isOn: enablement(of: skill))
                                .labelsHidden()
                                .fixedSize()
                        }
                        .accessibilityElement(children: .combine)
                        .padding(.vertical, 2)
                    }
                } header: {
                    Text("Доступны в новых чатах")
                } footer: {
                    Text("Папки для ручного импорта находятся в «Файлы» → «На iPhone» → Noikos → Skills.")
                }
            }
            if !library.errors.isEmpty {
                Section("Ошибки загрузки") {
                    ForEach(Array(library.errors.enumerated()), id: \.offset) { _, error in
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.subheadline)
                            .textSelection(.enabled)
                    }
                }
            }
            Section {
                Button("Обновить список", systemImage: "arrow.clockwise") { library.reload() }
            }
        }
        .refreshable { library.reload() }
        .sheet(item: $draft) { item in
            SkillEditorView(library: library, draft: item, improve: improve, remote: remote)
        }
        .alert("Не удалось открыть навык", isPresented: Binding(
            get: { problem != nil }, set: { if !$0 { problem = nil } }
        )) {
            Button("ОК", role: .cancel) { problem = nil }
        } message: {
            Text(problem ?? "")
        }
    }

    private func enablement(of skill: SkillInfo) -> Binding<Bool> {
        Binding(get: { library.isEnabled(skill.id) }, set: { library.setEnabled($0, for: skill.id) })
    }

    private func edit(_ skill: SkillInfo) {
        do {
            draft = try library.draft(for: skill.id)
        } catch {
            problem = error.localizedDescription
        }
    }

    private func skillDetails(_ skill: SkillInfo) -> some View {
        let names = Set(skill.uses)
        let sources = names.isEmpty ? [] : SkillSourceChoice.choices(in: library, including: names)
            .filter { !names.isDisjoint(with: $0.toolNames) }.map(\.title)
        return VStack(alignment: .leading, spacing: 5) {
            Text(skill.title)
                .font(.headline)
                .foregroundStyle(.primary)
            Text(skill.summary)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if let cardID = skill.cardSkillID {
                let card = library.reusableCards.first { $0.id == cardID }
                let title = card.map { library.isEnabled($0.id) ? $0.title : "\($0.title) · выключена" }
                Label(title ?? "\(cardID) · недоступна", systemImage: "rectangle.on.rectangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !sources.isEmpty {
                Label(sources.joined(separator: ", "), systemImage: "wrench.and.screwdriver")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            if !skill.servers.isEmpty {
                Label(skill.servers.map(\.name).joined(separator: ", "), systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
