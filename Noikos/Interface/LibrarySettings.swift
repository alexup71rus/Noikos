import SwiftUI
#if canImport(NoikosSearchKit)
import NoikosSearchKit
#endif

struct DesktopDownloadLink: View {
    private static let latestRelease = URL(string: "https://github.com/alexup71rus/Noikos-Desktop/releases/latest")!

    var body: some View {
        Link(destination: Self.latestRelease) {
            HStack(spacing: 12) {
                Image("NoikosMark").resizable().scaledToFit().frame(width: 38, height: 38)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Скачать для компьютера").font(.subheadline.weight(.semibold))
                    Text("Последняя версия на GitHub")
                        .font(.caption).foregroundStyle(Color(uiColor: .secondaryLabel))
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right").font(.subheadline.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .accessibilityHint("Открывает последний релиз Noikos Desktop на GitHub")
        .accessibilityIdentifier("downloadNoikosDesktop")
    }
}

private struct PhoneSyncSettings: View {
    @ObservedObject var hub: ToolHub
    @ObservedObject private var inbox = ProfileInbox.shared
    @ObservedObject var kiwix: KiwixStore
#if canImport(NoikosSearchKit) && NOIKOS_SEARCH_USB_SYNC
    @AppStorage(NoikosSearchPreferences.lastUSBSyncKey) private var searchDate: Double = 0
#endif
    @AppStorage("kiwix.lastUSB") private var kiwixDate: Double = 0
    @AppStorage("profileSync.last.roles") private var rolesDate: Double = 0
    @AppStorage("profileSync.last.memory") private var memoryDate: Double = 0
    @AppStorage("profileSync.last.reminders") private var remindersDate: Double = 0

    var body: some View {
        List {
            Section("С Mac по USB") {
                Label("Подключите кабель и оставьте Noikos открытым. На Mac выберите «Синхронизация» в настройках Noikos.", systemImage: "macbook.and.iphone")
                    .font(.subheadline)
                if let progress = inbox.progress {
                    HStack { ProgressView(); Text(progress) }
                } else if kiwix.usbSyncing {
                    HStack { ProgressView(); Text("Сверяю архивы Kiwix…") }
                }
                if let problem = inbox.problem { Text(problem).foregroundStyle(.red) }
            }
            Section("Последняя сверка по USB") {
#if canImport(NoikosSearchKit) && NOIKOS_SEARCH_USB_SYNC
                stamp("Поиск и новости", "globe", .teal, at: searchDate)
#endif
                stamp("Архивы Kiwix", "books.vertical.fill", .orange, at: kiwixDate)
                stamp("Роли", "person.2.fill", .blue, at: rolesDate)
                stamp("Память", "brain.head.profile", .purple, at: memoryDate)
                stamp("Напоминания", "checklist", .blue, at: remindersDate)
            }
#if canImport(NoikosSearchKit) && NOIKOS_SEARCH_USB_SYNC
            Section("По Wi-Fi") {
                NavigationLink { SearchSyncView(database: hub.searchDatabase) } label: {
                    Label("Поиск и новости", systemImage: "qrcode.viewfinder")
                }.accessibilityIdentifier("syncWiFi")
            }
#endif
        }
        .navigationTitle("Синхронизация")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func stamp(_ title: String, _ symbol: String, _ tint: Color, at time: Double) -> some View {
        LabeledContent {
            if time > 0 {
                Text(Date(timeIntervalSince1970: time), format: .dateTime.day().month().hour().minute())
                    .font(.subheadline.monospacedDigit())
            } else {
                Text("—").accessibilityLabel("Ещё не было")
            }
        } label: {
            Label { Text(title) } icon: { Image(systemName: symbol).foregroundStyle(tint) }
        }
    }
}

struct LibrarySettings: View {
    @ObservedObject var chat: ChatSession
    @ObservedObject var catalog: ModelCatalog
    @ObservedObject var hub: ToolHub
    @ObservedObject var documents: DocumentSources
    @Environment(\.dynamicTypeSize) private var typeSize
    @ObservedObject var kiwix: KiwixStore
    @Environment(\.dismiss) private var dismiss
    var showModel: () -> Void
    var tune: () -> Void

    init(chat: ChatSession, showModel: @escaping () -> Void, tune: @escaping () -> Void) {
        self.chat = chat
        catalog = chat.catalog
        hub = chat.hub
        documents = chat.hub.documents
        kiwix = chat.hub.kiwix
        self.showModel = showModel
        self.tune = tune
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Новые чаты") {
                    NavigationLink { ChatRoleEditor(chat: chat, scope: .defaults) } label: {
                        LabeledContent {
                            Text(chat.roles.title(for: chat.roles.defaultRole))
                        } label: {
                            Label("Роль", systemImage: "text.bubble")
                        }
                    }
                    .accessibilityIdentifier("chatRole")
                    .disabled(chat.loadingHistory || chat.hasUnavailableHistory)
                    Button(action: showModel) {
                        HStack {
                            Label("Модель", systemImage: "cpu")
                            Spacer()
                            Text(catalog.isRemote ? catalog.remoteProfile.displayName : catalog.current?.displayName ?? "Выбрать")
                                .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                    if catalog.isRemote || catalog.current != nil {
                        Button(action: tune) { Label("Параметры модели", systemImage: "slider.horizontal.3") }
                    }
                    Toggle("Инструменты", isOn: $chat.toolsEnabled)
                    if chat.toolsEnabled && catalog.isRemote && !catalog.remoteProfile.tools {
                        Label("В этой модели вызовы инструментов выключены.", systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section {
                    NavigationLink { VoiceSettings() } label: {
                        Label("Голос", systemImage: "waveform")
                    }
                    .accessibilityIdentifier("voiceSettings")
                }
                Section("Знания") {
                    source("Kiwix", "books.vertical.fill", .orange, detail: kiwixDetail, enabled: $hub.kiwixEnabled) {
                        KiwixView(store: kiwix)
                    }
                    source("Мои документы", "folder.fill", .blue,
                           detail: "Источники · \(documents.enabledCount) из \(documents.totalCount)", enabled: $hub.libraryEnabled) {
                        DocumentSourcesView(sources: documents)
                    }
                    source("Память", "brain.head.profile", .purple,
                           detail: "Факты и напоминания") {
                        PersonalFactsView(hub: hub)
                    }
                    source("Веб-поиск и RSS", "globe", .teal, detail: hub.webSearchProvider.rawValue, enabled: $hub.webEnabled) {
                        WebSearchSettings(hub: hub)
                    }
                    NavigationLink { PhoneSyncSettings(hub: hub, kiwix: kiwix) } label: {
                        Label("Синхронизация", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .accessibilityIdentifier("syncSettings")
                }
                Section {
                    NavigationLink {
                        SkillsSettingsView(chat: chat, library: chat.skills, improve: chat.skillImprover, remote: catalog.isRemote)
                    } label: { Label("Навыки чата", systemImage: "square.stack.3d.up") }
                    .accessibilityIdentifier("skillsAndCards")
                    NavigationLink { ToolsSettingsView(hub: hub).onAppear { chat.refreshServers() } } label: {
                        Label("Серверы MCP", systemImage: "server.rack")
                    }
                }
                Section {
                    NavigationLink { AboutNoikos() } label: {
                        Label("О приложении", systemImage: "info.circle")
                    }
                    .accessibilityIdentifier("aboutNoikos")
                    DesktopDownloadLink()
                }
            }
            .navigationTitle("Настройки")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } } }
        }
    }

    private var kiwixDetail: String {
        if kiwix.busy { return kiwix.status }
        if kiwix.archives.isEmpty { return "Каталог офлайн-справочников" }
        return "Архивы · \(kiwix.enabledCount) из \(kiwix.archives.count)"
    }

    @ViewBuilder private func source<Destination: View>(_ title: String, _ symbol: String, _ color: Color, detail: String,
                                           enabled: Binding<Bool>? = nil, @ViewBuilder destination: () -> Destination) -> some View {
        let link = Group {
            NavigationLink(destination: destination()) {
                HStack(spacing: 11) {
                    Image(systemName: symbol).font(.system(size: 17, weight: .medium))
                        .frame(width: 34, height: 34).foregroundStyle(.white)
                        .background(color.gradient, in: .rect(cornerRadius: 9))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title)
                        Text(detail).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
        }
        if let enabled {
            sourceControls(link, title: title, enabled: enabled)
        } else {
            link.padding(.vertical, 3)
        }
    }

    @ViewBuilder private func sourceControls(_ link: some View, title: String, enabled: Binding<Bool>) -> some View {
        if typeSize >= .xxLarge {
            VStack(alignment: .leading, spacing: 12) {
                link
                Toggle("Использовать в чате", isOn: enabled)
                    .font(.subheadline)
                    .accessibilityLabel("Разрешить источник " + title)
            }.padding(.vertical, 4)
        } else {
            HStack(spacing: 10) {
                link
                Toggle(title, isOn: enabled).labelsHidden().fixedSize().accessibilityLabel("Разрешить источник " + title)
            }.padding(.vertical, 3)
        }
    }
}

private struct AboutNoikos: View {
    private let repository = URL(string: "https://github.com/alexup71rus/Noikos")!
    private var version: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        return version + " (" + build + ")"
    }

    @State private var copied = false

    var body: some View {
        List {
            Section {
                VStack(spacing: 8) {
                    Image("NoikosMark").resizable().scaledToFit().frame(width: 84, height: 84)
                        .accessibilityHidden(true)
                    Text("Noikos").font(.title.bold())
                    Button {
                        UIPasteboard.general.string = "Noikos " + version
                        copied = true
                    } label: {
                        HStack(spacing: 6) {
                            Text(version).monospacedDigit()
                            Image(systemName: copied ? "checkmark" : "doc.on.doc").font(.caption)
                        }
                        .font(.subheadline)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Версия " + version)
                    .accessibilityValue(copied ? "Скопировано" : "")
                    .accessibilityHint("Скопировать версию и номер сборки")
                    .task(id: copied) {
                        guard copied else { return }
                        try? await Task.sleep(for: .seconds(2))
                        if !Task.isCancelled { copied = false }
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }.listRowBackground(Color.clear)
            Section {
                Link(destination: repository.appending(path: "blob/main/docs/README.md")) {
                    Label("Руководство", systemImage: "book")
                }
                Link(destination: repository) {
                    Label("Noikos на GitHub", systemImage: "chevron.left.forwardslash.chevron.right")
                }
                Link(destination: repository.appending(path: "issues")) {
                    Label("Сообщить о проблеме", systemImage: "exclamationmark.bubble")
                }
                NavigationLink { LicenseList() } label: {
                    Label("Лицензии", systemImage: "doc.plaintext")
                }
            }
        }
        .navigationTitle("О приложении")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct LicenseList: View {
    private let licenses: [URL] = {
        var items = (Bundle.main.urls(forResourcesWithExtension: "txt", subdirectory: "Licenses") ?? [])
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        if let app = Bundle.main.url(forResource: "LICENSE", withExtension: nil) { items.insert(app, at: 0) }
        return items
    }()

    var body: some View {
        List(licenses, id: \.self) { url in
            let name = url.lastPathComponent == "LICENSE" ? "Noikos" : url.deletingPathExtension().lastPathComponent
            NavigationLink(name) {
                LicenseText(url: url).navigationTitle(name).navigationBarTitleDisplayMode(.inline)
            }
        }.navigationTitle("Лицензии")
    }
}

private struct LicenseText: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.adjustsFontForContentSizeCategory = true
        view.font = .preferredFont(forTextStyle: .callout)
        view.textContainerInset = .init(top: 12, left: 14, bottom: 20, right: 14)
        view.text = (try? String(contentsOf: url, encoding: .utf8)) ?? "Не удалось открыть текст лицензии."
        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {}
}
