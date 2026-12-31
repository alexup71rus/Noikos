import Combine
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct ChatView: View {
    @ObservedObject var chat: ChatSession
    @ObservedObject var catalog: ModelCatalog
    @Binding var showingChats: Bool
    @Binding var reading: Bool
    @StateObject private var voice = PhoneVoice()
    @State private var models = false
    @State private var tuning = false
    @State private var approval: ToolApproval?
    @State private var nextRequestNote = false
    @State private var skillPicker = false
    @State private var editingRole = false
    @State private var games = false
    @State private var following = true
    @State private var dragging = false
    @State private var newReply: NewReply?
    @State private var replyStart: UUID?
    @State private var expandedArtifact: UUID?
    @State private var artifactViewportHeight: CGFloat = 0
    @State private var artifactPages = ArtifactPageStore()
    @State private var settings = false
    @State private var importing = false
    @State private var adapterNotice: String?
    @State private var choosingPhoto = false
    @State private var photo: PhotosPickerItem?
    @State private var preview: Attachment?
    @State private var arriving: Set<UUID> = []
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) var phase

    private var ready: Bool { catalog.current != nil || catalog.isRemote }
    private var supportsTools: Bool { !chat.isCaptioning && (!catalog.isRemote || catalog.remoteProfile.tools) }
    private var panel: Color { Color(uiColor: .secondarySystemGroupedBackground) }
    private var modelName: String {
        if catalog.isRemote { return catalog.remoteProfile.displayName }
        if let file = catalog.current { return file.displayName }
        if catalog.downloading != nil { return "Загрузка " + catalog.formattedProgress }
        return "Выбрать модель"
    }

    var body: some View {
        VStack(spacing: 0) {
            header.disabled(voice.live)
            if chat.hasUnavailableHistory {
                ContentUnavailableView {
                    Label("Не удалось открыть чат", systemImage: "exclamationmark.bubble")
                } description: {
                    Text("Файлы переписки сохранены. Выберите другой чат или начните новый.")
                } actions: {
                    Button("Открыть список чатов") { showingChats = true }.buttonStyle(.borderedProminent)
                }
            } else {
                if let notice = chat.historyRecoveryNotice, expandedArtifact == nil {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        Text(notice).font(.footnote).frame(maxWidth: .infinity, alignment: .leading)
                        Button(action: chat.dismissHistoryNotice) {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }.accessibilityLabel("Скрыть уведомление")
                    }
                    .padding(12)
                    .background(panel, in: .rect(cornerRadius: 16))
                    .padding(.horizontal, 14)
                }
                if chat.loadingHistory {
                    if chat.items.isEmpty { Spacer() }
                    ProgressView("Открываю переписку…").font(.footnote).padding(.vertical, 8)
                }
                if !chat.items.isEmpty { conversation }
                else if chat.loadingHistory { Spacer() }
                else { welcome.disabled(voice.live) }
                if expandedArtifact == nil && !chat.loadingHistory {
                    if voice.live { VoiceBar(voice: voice) }
                    else { composer }
                }
            }
        }
        .onChange(of: showingChats) { _, open in
            if open { focused = false; voice.stop() }
        }
        .onDisappear { voice.stop() }
        .onChange(of: expandedArtifact) { _, value in if value != nil { voice.stop() } }
        .onChange(of: settings) { _, visible in if visible { voice.stop() } }
        .onChange(of: models) { _, visible in if visible { voice.stop() } }
        .onChange(of: voice.error) { _, error in
            if !settings, let error { chat.error = error; voice.error = nil }
        }
        .environment(\.artifactPageStore, artifactPages)
        .onChange(of: chat.items.isEmpty) { _, empty in
            if empty { expandedArtifact = nil; artifactPages.reset() }
        }
        .sheet(isPresented: $models, onDismiss: { chat.syncModel() }) { ModelsView(catalog: catalog) }
        .sheet(isPresented: $tuning, onDismiss: { approval = chat.approval }) { ModelTuning(chat: chat, catalog: catalog) }
        .sheet(isPresented: $skillPicker, onDismiss: { chat.refreshServers(); approval = chat.approval }) {
            SkillPicker(chat: chat, library: chat.skills)
        }
        .sheet(isPresented: $editingRole) {
            NavigationStack {
                ChatRoleEditor(chat: chat)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Отмена") { editingRole = false }
                        }
                    }
            }
        }
        .confirmationDialog("Выберите игру", isPresented: $games, titleVisibility: .visible) {
            ForEach(chat.availableSkills.filter(\.instant)) { skill in
                Button(skill.title) { insertExample(ChatExample.game(skill.title)) }
            }
        }
        .sheet(isPresented: $settings, onDismiss: { chat.refreshServers() }) {
            LibrarySettings(chat: chat, showModel: { settings = false; models = true },
                            tune: { settings = false; tuning = true })
        }
        .sheet(item: $chat.skillDraft) { draft in
            SkillEditorView(library: chat.skills, draft: draft, improve: chat.skillImprover,
                            remote: catalog.isRemote, onSave: chat.didCreateSkill)
        }
        .fullScreenCover(item: $preview, onDismiss: { approval = chat.approval }) { item in
            AttachmentPreview(item: item)
        }
        .onChange(of: chat.approval?.id) { _, _ in
            if tuning || skillPicker || preview != nil {
                tuning = false
                skillPicker = false
                preview = nil
            } else {
                approval = chat.approval
            }
        }
        .sheet(item: $approval) { request in
            VStack(alignment: .leading, spacing: 16) {
                Text(request.title).font(.title2.bold())
                ScrollView {
                    Text(request.detail).font(.body.monospaced()).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Button("Отмена", role: .cancel) { chat.answer(false) }.buttonStyle(.bordered)
                    Spacer()
                    Button("Разрешить один раз") { chat.answer(true) }.buttonStyle(.borderedProminent)
                }
            }.padding(24).presentationDetents([.medium, .large]).interactiveDismissDisabled()
        }
        .alert("Noikos", isPresented: .constant(chat.error != nil)) {
            Button("Понятно") { chat.error = nil }
        } message: { Text(chat.error ?? "") }
        .onOpenURL { url in
            if url.isFileURL, isAdapterFile(url) { importAdapter([url]) }
        }
        .alert("LoRA добавлена", isPresented: .constant(adapterNotice != nil)) {
            Button("Готово") { adapterNotice = nil }
        } message: { Text(adapterNotice ?? "") }
        .fileImporter(isPresented: $importing, allowedContentTypes: chat.isCaptioning ? [.image] : [.data],
                      allowsMultipleSelection: !chat.isCaptioning) { response in
            switch response {
            case .success(let urls):
                if urls.contains(where: isAdapterFile) { importAdapter(urls) }
                else if urls.count + chat.attachments.count > 5 { chat.error = "До пяти файлов в одном сообщении." }
                else { read { try urls.map(Attachment.read) } }
            case .failure(let error): chat.error = error.localizedDescription
            }
        }
        .photosPicker(isPresented: $choosingPhoto, selection: $photo, matching: .images)
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            read {
                guard let data = try await item.loadTransferable(type: Data.self) else { throw NoikosError("Не удалось открыть фото.") }
                return [try Attachment.photo(data, name: "Фото")]
            }
        }
        .onChange(of: catalog.error) { _, problem in
            if !models, let problem { chat.error = problem; catalog.error = nil }
        }
        .onChange(of: catalog.selectionID) { _, _ in
            voice.stop()
            chat.syncModel()
            Task { await chat.engine.unload() }
        }
        .onChange(of: chat.settings) { _, _ in nextRequestNote = chat.busy }
        .onChange(of: chat.busy) { _, _ in nextRequestNote = false }
        .onReceive(chat.$busy.removeDuplicates()) { busy in
            guard busy, let item = chat.items.last, !item.user, item.text.isEmpty else { return }
            replyStart = nil
            newReply = NewReply(id: item.id)
        }
        .onReceive(chat.$items) { items in
            guard let reply = newReply else { return }
            guard let item = items.last, item.id == reply.id else { newReply = nil; return }
            let bytes = item.text.utf8.count
            guard bytes > reply.textBytes, Self.hasReadableText(item.text) else { return }
            if reply.didLayOutText {
                newReply = nil
            } else {
                newReply?.textBytes = bytes
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            AttachmentButton.clearThumbnails()
            artifactPages.releaseDetachedPages()
            chat.hub.documents.clearPDFCache()
            Task { await chat.engine.unload() }
        }
        .onChange(of: phase) { _, value in
            if value == .active {
                chat.skills.reload()
                chat.hub.kiwix.refreshArchives()
                chat.refreshServers()
                chat.refreshStudioAdapters()
            }
            if value == .background || (value == .inactive && voice.phase != .connecting) {
                voice.stop()
            }
            if value == .background {
                let task = UIApplication.shared.beginBackgroundTask(withName: "Сохранение чата")
                Task {
                    await chat.saveForBackground()
                    if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
                }
            }
        }
    }

    private func isAdapterFile(_ url: URL) -> Bool {
        ["gguf", "safetensors"].contains(url.pathExtension.lowercased())
    }

    private func importAdapter(_ urls: [URL]) {
        guard !reading else { chat.error = "Дождитесь окончания импорта файла."; return }
        reading = true
        Task {
            defer { reading = false }
            do { adapterNotice = try await chat.importAdapter(urls) }
            catch { chat.error = error.localizedDescription }
        }
    }

    private func read(_ operation: @escaping @Sendable () async throws -> [Attachment]) {
        reading = true
        Task {
            defer { reading = false }
            do {
                let added = try await Task.detached(priority: .userInitiated, operation: operation).value
                guard chat.attachments.count + added.count <= 5 else { throw NoikosError("До пяти файлов в одном сообщении.") }
                chat.addAttachments(added)
            } catch { chat.error = error.localizedDescription }
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            Button { settings = true } label: { Image(systemName: "gearshape").frame(width: 44, height: 44) }
                .accessibilityLabel("Настройки")
                .disabled(chat.busy)
            Spacer(minLength: 4)
            HStack(spacing: 0) {
                Button { models = true } label: {
                    HStack(spacing: 5) {
                        if catalog.isRemote || chat.studioAdapters.isEmpty {
                            Image(systemName: catalog.isRemote ? "cloud" : "iphone")
                        }
                        Text(modelName).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                        Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                    }
                    .padding(.leading, 12).padding(.trailing, ready ? 9 : 12)
                    .frame(height: 44).contentShape(Rectangle())
                }
                .accessibilityIdentifier("modelPicker")
                .disabled(chat.busy)
                if ready {
                    Divider().frame(height: 18)
                    contextButton
                }
            }
            .background { Capsule().fill(panel).frame(height: 39) }
            .layoutPriority(1)
            if !chat.studioAdapters.isEmpty {
                studioAdapterPicker.padding(.leading, 5)
            }
            Spacer(minLength: 4)
            Button { showingChats = true } label: {
                Image(systemName: "sidebar.right").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Чаты").accessibilityIdentifier("chatHistory")
            .disabled(reading || chat.busy)
        }
        .dynamicTypeSize(...DynamicTypeSize.xxLarge)
        .font(.system(size: 19, weight: .medium)).buttonStyle(.plain)
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    private var contextButton: some View {
        let usage = chat.contextUsage
        let value = usage.map {
            "Контекст заполнен на \($0.percentage), \($0.tokens) из \($0.limit) токенов"
        } ?? "\(chat.contextLimit) токенов"
        return Button { tuning = true } label: {
            HStack(spacing: 5) {
                if let usage { ContextGauge(usage: usage) }
                Text("\(chat.contextLimit / 1024)K").font(.caption.weight(.semibold))
                    .foregroundStyle(chat.isCaptioning || chat.memory.summary.isEmpty ? Color.secondary : Color.indigo)
            }
            .padding(.leading, 9).padding(.trailing, 12)
            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel("Параметры модели")
        .accessibilityValue(value)
        .accessibilityIdentifier("modelTuning")
    }

    private var studioAdapterPicker: some View {
        let selection = Binding(get: { chat.selectedStudioAdapter?.id }, set: { chat.selectStudioAdapter($0) })
        let title = chat.selectedStudioAdapter?.title ?? "Без LoRA"
        return Menu {
            Picker("LoRA", selection: selection) {
                Text("Без LoRA").tag(nil as String?)
                ForEach(chat.studioAdapters) { adapter in
                    Text(adapter.title).tag(Optional(adapter.id))
                }
            }.pickerStyle(.inline)
        } label: {
            HStack(spacing: 5) {
                Text(title).font(.caption.weight(.semibold)).lineLimit(1)
                    .minimumScaleFactor(0.85).frame(minWidth: 42, maxWidth: 75)
                Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).frame(height: 39).background(panel, in: Capsule())
        }
        .disabled(chat.studioAdapterControlsDisabled)
        .accessibilityLabel("LoRA")
        .accessibilityValue(title)
        .accessibilityIdentifier("studioAdapterPicker")
    }

    private var welcome: some View {
        GeometryReader { proxy in
            let compact = proxy.size.height < 545
            ScrollView {
                VStack(spacing: 0) {
                    Spacer(minLength: 12)
                    Image("NoikosMark").resizable().scaledToFit().frame(height: compact ? 72 : 90)
                        .shadow(color: .indigo.opacity(0.19), radius: 17, y: 9)
                        .accessibilityHidden(true)
                    Text("Noikos").font(.system(size: 35, weight: .bold, design: .rounded)).tracking(-1).padding(.top, 8)
                    if !ready {
                        Button { models = true } label: {
                            Label(catalog.downloading == nil ? "Скачать модель" : "Загрузка " + catalog.formattedProgress,
                                  systemImage: "arrow.down.circle")
                                .font(.subheadline.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).padding(.top, compact ? 10 : 18)
                    }
                    Spacer(minLength: compact ? 16 : 28)
                    if supportsTools && chat.toolsEnabled && (proxy.size.height >= 380 || !focused) {
                        examples
                    }
                    Spacer(minLength: 12)
                }.padding(.horizontal, 21).frame(maxWidth: .infinity, minHeight: proxy.size.height)
                    .background { keyboardDismissBackground }
            }.scrollDismissesKeyboard(.interactively)
        }
    }

    private func insertExample(_ text: String) {
        chat.draft = text
        focused = true
    }

    private var examples: some View {
        let featured = chat.availableSkills.filter {
            !$0.isAuthored && $0.example != nil && chat.isSkillAvailable($0.id)
        }.sorted {
            ($0.example?.order ?? 0, $0.id) < ($1.example?.order ?? 0, $1.id)
        }
        return VStack(spacing: 10) {
            ForEach(featured.prefix(2)) { skill in
                if let example = skill.example {
                    quickRow(example.title, example.detail, example.symbol, example.tint == .teal ? .teal : .blue) {
                        insertExample(example.prompt)
                    }
                    .accessibilityHint("Вставляет запрос в поле ввода")
                }
            }
            let instant = chat.availableSkills.filter(\.instant)
            if let first = instant.first {
                quickRow(instant.count == 1 ? first.title : "Головоломки", instant.count == 1 ? first.summary : "Выбрать игру в чате", "gamecontroller.fill", .purple) {
                    if instant.count == 1 { insertExample(ChatExample.game(first.title)) } else { games = true }
                }
            }
        }
        .disabled(!chat.draft.isEmpty || !chat.attachments.isEmpty || reading)
    }

    private func quickRow(_ title: String, _ detail: String, _ symbol: String, _ color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: symbol).font(.title3.weight(.semibold)).foregroundStyle(color)
                    .frame(width: 43, height: 43).background(color.opacity(0.11), in: .rect(cornerRadius: 14))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.body.weight(.medium))
                    Text(detail).font(.footnote).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16).padding(.vertical, 13).background(panel, in: .rect(cornerRadius: 20))
        }.buttonStyle(.plain)
    }

    private func qrPhoto(for reply: ChatItem) -> Attachment? {
        guard reply.artifacts.contains(where: { $0.qr != nil }),
              let index = chat.items.firstIndex(where: { $0.id == reply.id }),
              index > 0, chat.items[index - 1].user else { return nil }
        return chat.items[index - 1].attachments.first(where: \.hasPhoto)
    }

    private var dismissKeyboardTap: some Gesture {
        TapGesture().onEnded { focused = false }
    }

    private var keyboardDismissBackground: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(dismissKeyboardTap)
            .accessibilityHidden(true)
    }

    private func send(_ action: () -> Void) {
        let count = chat.items.count
        action()
        if chat.items.count > count, let reply = chat.items.last { voice.sent(reply.id, in: chat) }
        // Only a successful send adds rows. History loads and streamed text bypass this path.
        if !reduceMotion, chat.items.count > count {
            arriving = Set(chat.items.dropFirst(count).map(\.id))
        }
    }

    private enum TranscriptAnchor { case end }

    private struct NewReply {
        let id: UUID
        var textBytes = 0
        var emptyHeight: CGFloat = 0
        var didLayOutText = false
    }

    private struct ReplyLayout: Equatable, Sendable {
        let height: CGFloat
        let viewportHeight: CGFloat
        let hasText: Bool
    }

    nonisolated private static func hasReadableText(_ text: String) -> Bool {
        text.unicodeScalars.contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    private func measureInitialReply(_ layout: ReplyLayout, id: UUID) {
        guard let reply = newReply, reply.id == id else { return }
        if !layout.hasText {
            newReply?.emptyHeight = layout.height
            return
        }
        guard reply.textBytes > 0, layout.viewportHeight > 0 else { return }
        if !reply.didLayOutText { newReply?.didLayOutText = true }
        guard layout.height - reply.emptyHeight > layout.viewportHeight,
              following, !dragging, expandedArtifact == nil else { return }
        // Keep the beginning visible when most of a screen of unread text
        // would otherwise pass in a single layout. Later reflow must not
        // move the reader back to the bottom.
        newReply = nil
        replyStart = id
        following = false
    }

    private var conversation: some View {
        let messages = ForEach(chat.items) { item in
            let outsideExpandedCard = expandedArtifact.map { id in !item.artifacts.contains(where: { $0.id == id }) } ?? false
            let entering = !reduceMotion && arriving.contains(item.id)
            let pop = Animation.spring(duration: 0.46, bounce: 0.32).delay(item.user ? 0 : 0.09)
            VStack(alignment: .leading, spacing: 0) {
                if item.unavailable == true && (item.user || item.text.isEmpty) {
                    Label(item.user ? "Сообщение недоступно" : "Ответ недоступен", systemImage: "exclamationmark.bubble")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: item.user ? .trailing : .leading)
                        .gesture(dismissKeyboardTap)
                } else if item.user {
                    MessageView(item: item, generating: false, preview: openAttachment)
                        .simultaneousGesture(dismissKeyboardTap)
                        .contextMenu {
                            Button("Скопировать", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.text }
                            speechAction(item)
                            Button("В черновик", systemImage: "pencil") {
                                chat.restoreDraft(from: item)
                                focused = true
                            }.disabled(voice.live || !chat.draft.isEmpty || !chat.attachments.isEmpty || reading)
                        }
                } else {
                    VStack(alignment: .leading, spacing: 22) {
                        MessageView(item: item, generating: chat.busy && item.id == chat.items.last?.id,
                                    preview: openAttachment, qrPhoto: qrPhoto(for: item),
                                    artifactViewportHeight: artifactViewportHeight, expandedArtifact: expandedArtifact,
                                    toggleArtifact: toggleArtifact)
                            .contextMenu {
                                if !item.text.isEmpty {
                                    Button("Скопировать", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.text }
                                    if !chat.busy || item.id != chat.items.last?.id { speechAction(item) }
                                }
                            }
                            .simultaneousGesture(dismissKeyboardTap)
                        if item.unavailable != true, item.id == chat.items.last?.id, chat.canContinueReply, !voice.live {
                            Button("Продолжить", systemImage: "play.fill") {
                                send(chat.continueReply)
                            }.font(.subheadline).accessibilityIdentifier("continueReply")
                        } else if item.unavailable != true, item.problem != nil, !chat.busy, !voice.live, item.id == chat.items.last?.id,
                           !item.hasUnconfirmedWrite, item.completedWriteIDs.isEmpty,
                           let prompt = chat.items.dropLast().last, !prompt.context.isEmpty,
                           chat.draft.isEmpty, chat.attachments.isEmpty {
                            Button("Вернуть запрос в черновик", systemImage: "arrow.uturn.backward") {
                                chat.restoreDraft(from: prompt)
                                focused = true
                            }.font(.subheadline)
                        }
                    }
                }
            }
            .background {
                if newReply?.id == item.id {
                    Color.clear.onGeometryChange(for: ReplyLayout.self) { geometry in
                        ReplyLayout(height: geometry.size.height,
                                    viewportHeight: geometry.bounds(of: .scrollView)?.height ?? 0,
                                    hasText: Self.hasReadableText(item.text))
                    } action: { layout in
                        measureInitialReply(layout, id: item.id)
                    }
                }
            }
            .allowsHitTesting(!outsideExpandedCard)
            .accessibilityHidden(outsideExpandedCard)
            .opacity(outsideExpandedCard ? 0 : 1)
            .opacity(entering ? 0 : 1)
            .scaleEffect(entering ? 0.78 : 1, anchor: item.user ? .bottomTrailing : .topLeading)
            .offset(y: entering ? 38 : 0)
            .animation(reduceMotion ? nil : pop, value: entering)
            .onAppear {
                if entering { arriving.remove(item.id) }
            }
        }
        return ScrollViewReader { reader in
            ScrollView {
                VStack(spacing: 0) {
                    LazyVStack(alignment: .leading, spacing: 22) { messages }
                        .padding(.horizontal, 16).padding(.vertical, 18)
                        .frame(minHeight: artifactViewportHeight, alignment: .topLeading)
                        .background { keyboardDismissBackground }
                    Color.clear.frame(height: 0).id(TranscriptAnchor.end)
                }
            }
            // Lazy rows refine their height as the history is restored. Scrolling
            // inside a content-size callback feeds that estimate back into layout.
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(following && !dragging && expandedArtifact == nil ? .bottom : nil, for: .sizeChanges)
            .defaultScrollAnchor(.top, for: .alignment)
            .task(id: replyStart) {
                guard let target = replyStart else { return }
                // Allow the transcript to lay out with bottom anchoring disabled.
                await Task.yield()
                guard !Task.isCancelled, replyStart == target,
                      !dragging, expandedArtifact == nil, chat.items.last?.id == target else { return }
                reader.scrollTo(target, anchor: .top)
            }
            .task(id: arriving) { [arriving] in
                // Expire offscreen rows before a later scroll can replay the entrance.
                guard !arriving.isEmpty else { return }
                try? await Task.sleep(for: .milliseconds(550))
                if !Task.isCancelled { self.arriving.subtract(arriving) }
            }
            .scrollDisabled(expandedArtifact != nil)
            .scrollDismissesKeyboard(expandedArtifact == nil ? .interactively : .never)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                artifactViewportHeight = height
                if let expandedArtifact { reader.scrollTo(expandedArtifact, anchor: .top) }
            }
            .onChange(of: expandedArtifact) { _, artifact in
                if let artifact { reader.scrollTo(artifact, anchor: .top) }
            }
            // A restored preview and the complete transcript share their last ID.
            .onChange(of: chat.items.last?.id) { _, id in
                if let expandedArtifact,
                   chat.items.contains(where: { $0.artifacts.contains(where: { $0.id == expandedArtifact }) }) { return }
                expandedArtifact = nil
                if let id, replyStart == id { return }
                replyStart = nil
                following = true
                reader.scrollTo(TranscriptAnchor.end, anchor: .bottom)
            }
            .onScrollPhaseChange { _, phase, context in
                if phase == .interacting {
                    dragging = true
                    newReply = nil
                    replyStart = nil
                } else if phase == .idle || phase == .animating {
                    if dragging && phase == .idle { following = nearBottom(context.geometry) }
                    dragging = false
                }
            }
            .overlay(alignment: .bottom) {
                if !following && expandedArtifact == nil {
                    Button {
                        dragging = false
                        newReply = nil
                        replyStart = nil
                        following = true
                        withAnimation(.easeOut(duration: 0.22)) { reader.scrollTo(TranscriptAnchor.end, anchor: .bottom) }
                    } label: {
                        Image(systemName: "arrow.down").font(.body.bold()).frame(width: 44, height: 44)
                            .background(.regularMaterial, in: Circle()).shadow(color: .black.opacity(0.12), radius: 5)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .padding(8)
                    .accessibilityLabel("К последнему сообщению")
                    .accessibilityIdentifier("scrollToLatest")
                }
            }
        }
    }

    private func toggleArtifact(_ id: UUID) {
        if expandedArtifact == id {
            expandedArtifact = nil
        } else {
            focused = false
            dragging = false
            following = false
            expandedArtifact = id
        }
    }

    private func nearBottom(_ geometry: ScrollGeometry) -> Bool {
        geometry.contentSize.height - geometry.visibleRect.maxY <= 44
    }

    @ViewBuilder private func speechAction(_ item: ChatItem) -> some View {
        if !voice.live && !item.text.isEmpty {
            let playing = voice.messageID == item.id
            Button(playing ? "Остановить озвучивание" : "Озвучить",
                   systemImage: playing ? "stop.circle" : "speaker.wave.2") {
                voice.read(item.text, id: item.id)
            }
        }
    }

    private var showVoiceButton: Bool {
        ready && !chat.busy && !chat.isCaptioning && chat.draft.isEmpty && chat.attachments.isEmpty
            && !reading && !catalog.checkingModel
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 7) {
            if voice.phase == .speaking {
                Button { voice.stop() } label: {
                    HStack {
                        Image(systemName: "speaker.wave.2.fill")
                        Text("Остановить озвучивание")
                        Spacer()
                        Image(systemName: "stop.circle.fill").font(.title3)
                    }
                    .font(.subheadline.weight(.medium)).padding(.horizontal, 7)
                    .frame(minHeight: 40).contentShape(Rectangle())
                }
                Divider()
            }
            if chat.isCaptioning && chat.attachments.isEmpty && !reading {
                Text("Прикрепите одно изображение")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 7)
            }
            if nextRequestNote && chat.busy {
                Text("Новые параметры применятся со следующего запроса")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 7)
            }
            if !chat.attachments.isEmpty || reading {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        if reading { ProgressView("Читаю файл…").font(.caption) }
                        ForEach(chat.attachments) { item in
                            HStack(spacing: 0) {
                                AttachmentButton(item: item, vision: chat.capabilities.vision,
                                                 localQR: chat.usesQRScanner || item.qrOnly == true,
                                                 needsProjector: chat.isCaptioning && !chat.capabilities.vision,
                                                 preview: openAttachment)
                                    .frame(maxWidth: 212)
                                Button { chat.attachments.removeAll(where: { $0.id == item.id }) } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                                        .frame(width: 44, height: 44).contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Убрать вложение «\(item.name)»")
                            }
                            .padding(.leading, 7).padding(.vertical, 6)
                            .background(.quaternary, in: .rect(cornerRadius: 14))
                        }
                    }
                }
            }
            TextField(chat.isCaptioning ? "Как описать изображение" : "Сообщение", text: $chat.draft, axis: .vertical)
                .lineLimit(1...6).focused($focused).font(.body).padding(.horizontal, 7).padding(.top, 6)
                .accessibilityIdentifier("composer")
            HStack(spacing: 5) {
                options
                if supportsTools { skillMenu }
                if ready { thinkingControl }
                Spacer(minLength: 1)
                if showVoiceButton {
                    Button {
                        focused = false
                        voice.start(chat)
                    } label: {
                        Image(systemName: "waveform").font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(.white).frame(width: 40, height: 40)
                            .background(Color.indigo.gradient, in: Circle())
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Голосовой разговор").accessibilityIdentifier("voiceConversation")
                } else {
                    Button {
                        if chat.busy { chat.stop() }
                        else if !ready { models = true }
                        else { send(chat.send) }
                    } label: {
                        Image(systemName: chat.busy ? "stop.fill" : "arrow.up").font(.system(size: 18, weight: .bold))
                            .foregroundStyle(.white).frame(width: 40, height: 40)
                            .background(canSend ? Color.indigo : Color.secondary.opacity(0.35), in: Circle())
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }.disabled(!canSend).accessibilityLabel(chat.busy ? "Остановить" : "Отправить").accessibilityIdentifier("send")
                }
            }.buttonStyle(.plain)
        }
        .padding(12)
        .background(panel, in: .rect(cornerRadius: 27))
        .overlay(RoundedRectangle(cornerRadius: 27).stroke(.primary.opacity(0.055)))
        .shadow(color: .black.opacity(0.05), radius: 16, y: 5)
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private var options: some View {
        Menu {
            Button("Фото", systemImage: "photo") { choosingPhoto = true }.disabled(reading)
            Button("Файлы", systemImage: "folder") { importing = true }.disabled(reading)
            if !chat.isCaptioning {
                Divider()
                Menu("Роль · " + chat.roles.selected.title, systemImage: "text.bubble") {
                    ForEach(ChatRole.allCases, id: \.self) { role in
                        Button(role.title, systemImage: role == chat.roles.selected ? "checkmark" : role.symbol) {
                            var roles = chat.roles
                            roles.selected = role
                            do { try chat.applyRoles(roles) }
                            catch { chat.error = error.localizedDescription }
                        }
                    }
                    Divider()
                    Button("Промпт…", systemImage: "square.and.pencil") { editingRole = true }
                        .disabled(chat.busy)
                }
                if supportsTools { toolsMenu }
            }
        } label: {
            Image(systemName: "plus").font(.title3.weight(.medium)).frame(width: 36, height: 36)
                .background(.quaternary, in: Circle())
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .accessibilityLabel(chat.isCaptioning ? "Прикрепить" : "Вложения и настройки чата")
        .accessibilityIdentifier("composerOptions")
    }

    private var toolsMenu: some View {
        Menu("Инструменты", systemImage: chat.toolsEnabled ? "wrench.and.screwdriver" : "slash.circle") {
            if chat.toolsEnabled {
                let tools = chat.availableTools
                let groups = ToolGroup.allCases.filter { tools.contains(where: $0.includes) }
                if chat.canResetToolChoice || !groups.isEmpty {
                    Section("На один ответ") {
                        if chat.canResetToolChoice {
                            Button("Автовыбор", systemImage: "wand.and.stars") { chat.chooseSkill(nil) }
                        }
                        ForEach(groups, id: \.self) { group in
                            Button(group.rawValue, systemImage: group == chat.selectedGroup ? "checkmark" : group.symbol) {
                                chat.chooseSkill(nil, group: group)
                            }
                        }
                    }
                }
            }
            Button(chat.toolsEnabled ? "Выключить" : "Включить", systemImage: "power") {
                chat.toolsEnabled.toggle()
            }
            Button("Настроить…", systemImage: "slider.horizontal.3") { settings = true }
                .disabled(chat.busy)
        }
        .accessibilityValue(chat.toolsEnabled ? "Включены" : "Выключены")
    }

    private func openAttachment(_ item: Attachment) {
        focused = false
        preview = item
    }

    private var canSend: Bool { chat.busy || (!catalog.checkingModel && !reading && (!chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !chat.attachments.isEmpty)) }

    private var skillMenu: some View {
        let name = chat.selectedGroup?.rawValue ?? chat.availableSkills.first { $0.id == chat.selectedSkill }?.title
        return Button { skillPicker = true } label: {
            HStack(spacing: 6) {
                Image(systemName: chat.toolsEnabled ? (chat.selectedGroup?.symbol ?? "square.stack.3d.up") : "slash.circle")
                Text(name ?? "Навыки")
                    .lineLimit(1).minimumScaleFactor(0.8)
            }.font(.subheadline.weight(.medium)).padding(.horizontal, 10).frame(height: 36)
                .foregroundStyle(name == nil ? Color.secondary : Color.indigo)
                .background(Color.indigo.opacity(name == nil ? 0.065 : 0.13), in: Capsule())
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityIdentifier("skillPicker")
    }

    @ViewBuilder private var thinkingControl: some View {
        switch chat.capabilities.thinking {
        case .toggle:
            Button { chat.settings.thinking.toggle() } label: {
                thoughtIcon(on: chat.settings.thinking)
            }.accessibilityLabel("Рассуждения").accessibilityValue(chat.settings.thinking ? "Включены" : "Выключены")
                .sensoryFeedback(.selection, trigger: chat.settings.thinking)
        case .effort:
            Menu {
                Picker("Усилие", selection: $chat.settings.effort) {
                    ForEach(catalog.remoteProfile.reasoningLevels, id: \.self) { Text($0.title).tag($0) }
                }
            } label: { thoughtIcon(on: chat.settings.effort != .none && chat.settings.effort != .automatic) }
            .accessibilityLabel("Усилие рассуждений").accessibilityValue(chat.settings.effort.title)
        case .always, .none: EmptyView()
        }
    }

    private func thoughtIcon(on: Bool) -> some View {
        Image(systemName: "brain.head.profile").font(.body.weight(.medium)).frame(width: 36, height: 36)
            .foregroundStyle(on ? Color.white : .secondary)
            .background(on ? Color.indigo : Color.secondary.opacity(0.07), in: Circle())
            .frame(width: 44, height: 44).contentShape(Rectangle())
    }
}

private extension ToolGroup {
    var symbol: String {
        switch self {
        case .kiwix: "books.vertical"
        case .files: "folder"
        case .facts: "brain.head.profile"
        case .web: "globe"
        case .mcp: "server.rack"
        }
    }
}
