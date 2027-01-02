import SwiftUI

extension ChatRole {
    var title: String {
        switch self {
        case .assistant: "Помощник"
        case .femaleAssistant: "Помощница"
        case .translator: "Переводчик"
        case .analyst: "Аналитик"
        case .companion: "Собеседник"
        }
    }

    var symbol: String {
        switch self {
        case .assistant: "sparkles"
        case .femaleAssistant: "sparkles.square.filled.on.square"
        case .translator: "translate"
        case .analyst: "chart.bar.xaxis"
        case .companion: "bubble.left.and.bubble.right.fill"
        }
    }

    fileprivate var tint: Color {
        switch self {
        case .assistant: .indigo
        case .femaleAssistant: .purple
        case .translator: .teal
        case .analyst: .orange
        case .companion: .pink
        }
    }
}

struct ChatRoleEditor: View {
    enum Scope { case defaults, draft }
    let chat: ChatSession
    let scope: Scope
    private let initialDraft: ChatRoles
    @State private var draft: ChatRoles
    @State private var resetting = false
    @State private var error: String?
    @FocusState private var editing: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize

    init(chat: ChatSession, scope: Scope) {
        self.chat = chat
        self.scope = scope
        initialDraft = chat.roles
        _draft = State(initialValue: chat.roles)
    }

    private var panel: Color { Color(uiColor: .secondarySystemGroupedBackground) }
    private var role: ChatRole { scope == .defaults ? draft.defaultRole : draft.selected }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(spacing: 10) {
                    let presets = ChatRole.allCases
                    let columns = typeSize > .xLarge ? 1 : 2
                    let paired = presets.count - presets.count % columns
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columns), spacing: 10) {
                        ForEach(presets.prefix(paired), id: \.self) { presetButton($0) }
                    }
                    ForEach(presets.dropFirst(paired), id: \.self) { presetButton($0) }
                }
                .sensoryFeedback(.selection, trigger: role)
                promptEditor(for: role)
                DisclosureGroup("Общие инструкции") {
                    Text(ChatGuidance.commonInstructions)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled).padding(.top, 8)
                }
                .font(.subheadline)
                .padding(16)
                .background(panel, in: .rect(cornerRadius: 18))
            }
            .padding(18)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle(scope == .defaults ? "Роль по умолчанию" : "Роль")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Сохранить", systemImage: "checkmark") {
                    do {
                        try chat.applyRoles(draft)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }
                .disabled(draft.invalidRole != nil)
                .accessibilityIdentifier("saveChatRole")
            }
        }
        .alert("Не удалось сохранить роль", isPresented: .constant(error != nil)) {
            Button("Понятно") { error = nil }
        } message: { Text(error ?? "") }
        .interactiveDismissDisabled(draft != initialDraft)
    }

    private func presetButton(_ preset: ChatRole) -> some View {
        let active = preset == role
        return Button {
            editing = false
            if scope == .defaults { draft.defaultRole = preset }
            else { draft.selected = preset }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: active ? "checkmark" : preset.symbol)
                    .font(.body.weight(.medium))
                    .foregroundStyle(active ? Color.white : preset.tint)
                    .frame(width: 31, height: 31)
                    .background(active ? preset.tint : preset.tint.opacity(0.13), in: .circle)
                Text(preset.title).font(.subheadline.weight(.semibold))
                    .lineLimit(1).minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).frame(minHeight: 58)
            .background(active ? preset.tint.opacity(0.13) : panel, in: .rect(cornerRadius: 18))
            .contentShape(.rect(cornerRadius: 18))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityIdentifier("role." + preset.rawValue)
    }

    private func promptEditor(for preset: ChatRole) -> some View {
        let text = Binding(get: { draft[preset] }, set: { draft[preset] = $0 })
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Промпт роли").font(.headline)
                Spacer()
                if editing {
                    Button("Скрыть клавиатуру", systemImage: "keyboard.chevron.compact.down") { editing = false }
                        .labelStyle(.iconOnly)
                }
                Button("Сбросить", systemImage: "arrow.counterclockwise") {
                    resetting = true
                }
                .font(.subheadline)
                .disabled(text.wrappedValue == preset.prompt)
                .confirmationDialog("Вернуть исходный промпт роли?", isPresented: $resetting, titleVisibility: .visible) {
                    Button("Сбросить", role: .destructive) { draft[preset] = preset.prompt }
                    Button("Отмена", role: .cancel) {}
                }
            }
            TextEditor(text: text)
                .focused($editing)
                .scrollContentBackground(.hidden)
                .font(.body).lineSpacing(3)
                .frame(minHeight: 182)
                .padding(10)
                .background(panel, in: .rect(cornerRadius: 18))
                .accessibilityLabel("Промпт роли «\(preset.title)»")
                .accessibilityIdentifier("rolePrompt")
                .id(preset)
            if let invalid = draft.invalidRole {
                Text("«\(invalid.title)» — введите от 1 до 12 000 знаков.")
                    .font(.footnote).foregroundStyle(.red)
            }
        }
    }
}

struct ChatRoleDetails: View {
    let role: ChatRole
    let prompt: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            Text(verbatim: prompt)
                .textSelection(.enabled)
                .lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .accessibilityIdentifier("savedRolePrompt")
        }
        .navigationTitle(role.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
        }
    }
}
