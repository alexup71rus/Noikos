import SwiftUI

extension SkillInfo {
    var cardIcon: (String, Color) {
        let icon: (String, Color) = switch id {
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
        default: (artifactTool == nil ? "doc.text" : "rectangle.on.rectangle", .indigo)
        }
        return icon
    }
}

struct CardGallery: View {
    let chat: ChatSession
    @ObservedObject var library: SkillLibrary
    @ObservedObject var saved: ChatCreationLibrary
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.artifactStateStore) private var stateStore
    @State private var editing = false
    @State private var removing: ChatCreation?
    @State private var failure: String?

    private var columns: [GridItem] {
        [typeSize.isAccessibilitySize ? GridItem(.flexible()) : GridItem(.adaptive(minimum: 136, maximum: 260), spacing: 12)]
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !saved.cards.isEmpty {
                        section("Мои карточки") {
                            ForEach(saved.cards) { item in
                                savedTile(item)
                            }
                        }
                    }
                    let cards = library.standaloneCards.filter { editing || library.canOpenCard($0.id) }
                    if !cards.isEmpty {
                        section(editing ? "Показывать в списке" : saved.cards.isEmpty ? nil : "Встроенные") {
                            ForEach(cards) { card in
                                if editing {
                                    let visible = library.canOpenCard(card.id)
                                    Button {
                                        library.setCardVisible(!visible, for: card.id)
                                    } label: {
                                        CardTile(title: card.title, icon: card.cardIcon,
                                                 symbol: visible ? "checkmark.circle.fill" : "circle")
                                    }
                                    .accessibilityValue(visible ? "Показана" : "Скрыта")
                                    .accessibilityIdentifier("showCard." + card.id)
                                } else {
                                    NavigationLink {
                                        StandaloneCard(chat: chat, skillID: card.id)
                                    } label: {
                                        CardTile(title: card.title, icon: card.cardIcon)
                                    }
                                    .accessibilityIdentifier("openCard." + card.id)
                                }
                            }
                        }
                    } else if saved.cards.isEmpty {
                        ContentUnavailableView {
                            Label("Нет карточек", systemImage: "square.grid.2x2")
                        } actions: {
                            Button("Выбрать карточки") { editing = true }
                        }
                    }
                }
                .buttonStyle(.plain)
                .padding()
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("Карточки")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) { editing.toggle() }
                    } label: {
                        Label(editing ? "Готово" : "Изменить список", systemImage: editing ? "checkmark" : "slider.horizontal.3")
                    }
                    .labelStyle(.iconOnly)
                    .accessibilityIdentifier("editCards")
                }
            }
            .alert("Убрать из карточек?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                   presenting: removing) { item in
                Button("Убрать", role: .destructive) {
                    do {
                        try saved.delete(item.id)
                        stateStore.removeStandalone(item.standaloneID)
                    } catch { failure = error.localizedDescription }
                }
                Button("Отмена", role: .cancel) {}
            } message: { item in
                Text("«\(item.title)» останется в исходном чате.")
            }
            .alert("Не удалось убрать карточку", isPresented: Binding(
                get: { failure != nil }, set: { if !$0 { failure = nil } }
            )) { Button("OK") {} } message: { Text(failure ?? "") }
        }
    }

    private func section<Content: View>(_ title: String?, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            }
            LazyVGrid(columns: columns, spacing: 12, content: content)
        }
    }

    @ViewBuilder private func savedTile(_ item: ChatCreation) -> some View {
        let icon = ("rectangle.and.pencil.and.ellipsis", Color.indigo)
        if editing {
            Button { removing = item } label: {
                CardTile(title: item.title, icon: icon, symbol: "minus.circle.fill")
            }.accessibilityLabel("Убрать «\(item.title)»")
        } else {
            NavigationLink {
                if let artifact = item.artifact {
                    GeometryReader { area in
                        ArtifactView(artifact: artifact, viewportHeight: area.size.height, expanded: true, toggleExpansion: nil)
                    }
                    .environment(\.artifactStateScope, .standalone(item.standaloneID))
                    .navigationTitle(item.title)
                    .navigationBarTitleDisplayMode(.inline)
                }
            } label: {
                CardTile(title: item.title, icon: icon)
            }
            .contextMenu { Button("Убрать из карточек", systemImage: "trash", role: .destructive) { removing = item } }
        }
    }
}

private struct CardTile: View {
    let title: String
    let icon: (String, Color)
    var symbol: String?
    @ScaledMetric private var height = 104

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                Image(systemName: icon.0)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(icon.1.gradient)
                    .frame(width: 38, height: 38)
                    .background(icon.1.opacity(0.12), in: .rect(cornerRadius: 12))
                    .accessibilityHidden(true)
                Spacer(minLength: 4)
                if let symbol {
                    Image(systemName: symbol).font(.title3)
                        .foregroundStyle(symbol.hasPrefix("minus") ? Color.red : Color.accentColor)
                        .accessibilityHidden(true)
                }
            }
            Text(title).font(.subheadline.weight(.semibold))
                .multilineTextAlignment(.leading).lineLimit(2, reservesSpace: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: height, alignment: .topLeading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 20))
        .contentShape(.rect(cornerRadius: 20))
    }
}
