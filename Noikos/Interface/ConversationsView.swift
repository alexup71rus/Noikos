import SwiftUI

struct ClearLibraryButton: View {
    let title: String
    let available: Bool
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let tint = available && isEnabled ? Color.red : Color.secondary
        Button(role: .destructive, action: action) {
            HStack(spacing: 8) {
                Image(systemName: "trash").accessibilityHidden(true)
                Text(title)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity, minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .tint(tint)
        .disabled(!available)
        .listRowInsets(EdgeInsets())
        .listRowBackground(tint.opacity(available && isEnabled ? 0.095 : 0.055))
    }
}

struct ConversationBackdrop: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        ZStack {
            dark ? Color(red: 0.075, green: 0.075, blue: 0.115) : Color(red: 0.96, green: 0.96, blue: 0.99)
            RadialGradient(colors: [.indigo.opacity(dark ? 0.34 : 0.19), .clear],
                           center: .topTrailing, startRadius: 0, endRadius: 370)
            RadialGradient(colors: [.cyan.opacity(dark ? 0.12 : 0.11), .clear],
                           center: .topLeading, startRadius: 0, endRadius: 280)
        }
    }
}

struct ConversationsView: View {
    @ObservedObject var chats: PhoneChats
    let dismiss: () -> Void
    @Environment(\.colorScheme) private var scheme
    @State private var query = ""
    @State private var opening: UUID?
    @State private var removing: PhoneConversation?
    @State private var clearAll = false
    @State private var editing: PhoneConversation?
    @State private var name = ""
    @FocusState private var searching: Bool

    private var surface: Color { .white.opacity(scheme == .dark ? 0.085 : 0.78) }

    var body: some View {
        VStack(spacing: 0) {
            header
            searchField
            history
            if !searching && query.isEmpty {
                Button {
                    open { await chats.newChat() }
                } label: {
                    Label("Новый чат", systemImage: "square.and.pencil")
                        .font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 52)
                        .foregroundStyle(.white)
                        .background(LinearGradient(colors: [.indigo, Color(red: 0.46, green: 0.29, blue: 0.92)],
                                                  startPoint: .leading, endPoint: .trailing), in: Capsule())
                        .shadow(color: .indigo.opacity(0.23), radius: 12, y: 6)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("newChat")
                .padding(.horizontal, 20).padding(.vertical, 12)
            }
        }
        // The session changes only after the archive swap succeeds. Reveal its
        // read-only preview while the remaining rows are still being restored.
        .onChange(of: chats.activeID) { _, id in
            guard opening == id else { return }
            opening = nil
            dismiss()
        }
        .disabled(chats.changing)
        .overlay { if chats.changing { ProgressView() } }
        .accessibilityAction(.escape) { if !chats.changing { dismiss() } }
        .alert("Название чата", isPresented: showing($editing), presenting: editing) { row in
            TextField("Название", text: $name)
            Button("Сохранить") { chats.rename(row.id, to: name) }
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("Отмена", role: .cancel) {}
        }
        .alert("Удалить чат?", isPresented: showing($removing), presenting: removing) { row in
            Button("Удалить", role: .destructive) {
                Task {
                    await chats.remove(row.id)
                    AttachmentButton.clearThumbnails()
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: { row in Text("Переписка «\(row.title)» и копии вложений удалятся с iPhone.") }
        .alert("Удалить все чаты?", isPresented: $clearAll) {
            Button("Удалить все", role: .destructive) {
                open {
                    await chats.removeAll()
                    AttachmentButton.clearThumbnails()
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Все переписки, черновики и копии вложений на этом iPhone удалятся безвозвратно. Исходные файлы, модели и факты в памяти сохранятся.")
        }
        .alert("Чаты", isPresented: showing($chats.problem), presenting: chats.problem) { _ in
            Button("Понятно") {}
        } message: { Text($0) }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image("NoikosMark").resizable().scaledToFit().frame(width: 32, height: 32)
                .shadow(color: .indigo.opacity(0.22), radius: 7, y: 4)
                .accessibilityHidden(true)
            Text("Чаты").font(.system(.title, design: .rounded, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Menu {
                Button("Удалить все чаты", systemImage: "trash", role: .destructive) { clearAll = true }
                    .disabled(!chats.canRemoveAll)
                    .accessibilityIdentifier("deleteAllChats")
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Действия с чатами")
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 34, height: 34).background(surface, in: Circle())
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Закрыть список чатов")
        }
        .buttonStyle(.plain).foregroundStyle(.primary)
        .padding(.leading, 17).padding(.trailing, 14)
        .padding(.top, 8).padding(.bottom, 16)
    }

    private var searchField: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Поиск по названию", text: $query)
                .focused($searching).autocorrectionDisabled().submitLabel(.search)
                .onSubmit { searching = false }
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        .frame(width: 38, height: 44).contentShape(Rectangle())
                }.accessibilityLabel("Очистить поиск")
            }
        }
        .font(.callout)
        .padding(.leading, 15).padding(.trailing, 6)
        .frame(minHeight: 45)
        .background(surface, in: Capsule())
        .overlay { Capsule().strokeBorder(.indigo.opacity(searching ? 0.45 : 0.06)) }
        .padding(.horizontal, 18)
        .padding(.bottom, 10)
    }

    private var history: some View {
        let visible = chats.conversations.filter { query.isEmpty || $0.title.localizedStandardContains(query) }
        let calendar = Calendar.current
        let days = Dictionary(grouping: visible) { calendar.startOfDay(for: $0.modified) }
        return List {
            if visible.isEmpty {
                if query.isEmpty {
                    Text("После первого сообщения\nчат появится здесь.")
                        .font(.callout).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        .listRowInsets(EdgeInsets(top: 10, leading: 18, bottom: 10, trailing: 18))
                        .listRowSeparator(.hidden).listRowBackground(Color.clear)
                } else {
                    ContentUnavailableView.search(text: query)
                        .listRowSeparator(.hidden).listRowBackground(Color.clear)
                }
            }
            ForEach(days.keys.sorted(by: >), id: \.self) { day in
                Text(dayTitle(day))
                    .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.top, 10)
                    .accessibilityAddTraits(.isHeader)
                    .listRowInsets(EdgeInsets(top: 0, leading: 22, bottom: 0, trailing: 12))
                    .listRowSeparator(.hidden).listRowBackground(Color.clear)
                ForEach(days[day] ?? []) { row in
                    conversation(row)
                        .listRowInsets(EdgeInsets(top: 2, leading: 10, bottom: 2, trailing: 10))
                        .listRowSeparator(.hidden).listRowBackground(Color.clear)
                }
            }
        }
        .id(query.isEmpty) // Close revealed row actions when entering or leaving search.
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.immediately)
        .contentMargins(.vertical, 0, for: .scrollContent)
    }

    private func dayTitle(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return "Сегодня" }
        if Calendar.current.isDateInYesterday(date) { return "Вчера" }
        let format = Date.FormatStyle.dateTime.day().month(.wide).locale(Locale(identifier: "ru_RU"))
        let thisYear = Calendar.current.isDate(date, equalTo: .now, toGranularity: .year)
        return date.formatted(thisYear ? format : format.year())
    }

    private func conversation(_ row: PhoneConversation) -> some View {
        let active = row.id == chats.activeID
        return Button {
            guard opening == nil else { return }
            if active { dismiss(); return }
            opening = row.id
            Task {
                await chats.select(row.id)
                if chats.activeID != row.id { opening = nil }
            }
        } label: {
            HStack(spacing: 11) {
                Image(systemName: active ? "bubble.left.fill" : "bubble.left")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(active ? Color.indigo : .secondary)
                    .accessibilityHidden(true)
                Text(row.title)
                    .font(.callout.weight(active ? .semibold : .regular))
                    .lineLimit(2).multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(row.modified, format: .dateTime.hour().minute())
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .fixedSize()
            }
            .padding(.horizontal, 13).padding(.vertical, 11)
            .frame(minHeight: 50)
            .background {
                if active {
                    RoundedRectangle(cornerRadius: 17)
                        .fill(scheme == .dark ? Color.indigo.opacity(0.24) : Color.white)
                        .shadow(color: .indigo.opacity(0.09), radius: 6, y: 2)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
        .swipeActions(edge: .trailing, allowsFullSwipe: false) { actions(row) }
        .contextMenu { actions(row) }
    }

    @ViewBuilder private func actions(_ row: PhoneConversation) -> some View {
        Button("Удалить", systemImage: "trash", role: .destructive) { removing = row }.tint(.red)
        Button("Переименовать", systemImage: "pencil") {
            name = row.title
            editing = row
        }
    }

    private func open(_ action: @escaping @MainActor () async -> Void) {
        Task { @MainActor in
            await action()
            if chats.problem == nil { dismiss() }
        }
    }

    private func showing<T>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }
}
