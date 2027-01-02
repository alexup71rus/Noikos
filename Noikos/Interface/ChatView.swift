import Combine
import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

struct ChatView: View {
    @ObservedObject var chat: ChatSession
    @ObservedObject var catalog: ModelCatalog
    @Binding var showingChats: Bool
    @Binding var reading: Bool
    var chats: PhoneChats? = nil
    @StateObject private var voice = PhoneVoice()
    @State private var models: ModelsView.Source?
    private enum ModelSheet: Int, Identifiable {
        case defaults, conversation
        var id: Int { rawValue }
    }
    @State private var tuning: ModelSheet?
    @State private var showingContext = false
    @State private var approval: ToolApproval?
    @State private var editingRole = false
    @State private var choosingAdditionalRole = false
    @State private var following = true
    @State private var dragging = false
    private static let historyPage = 20
    @State private var visibleHistory = Self.historyPage
    @State private var transcriptPosition = ScrollPosition()
    @State private var pendingPage: PageAnchor?
    @State private var newReply: NewReply?
    @State private var replyStart: UUID?
    @State private var expandedArtifact: UUID?
    @State private var artifactViewportHeight: CGFloat = 0
    @State private var artifactPages = ArtifactPageStore()
    @State private var settings = false
    @State private var showingCards = false
    @State private var importing = false
    @State private var choosingFolder = false
    @State private var adapterNotice: String?
    @State private var choosingPhoto = false
    @State private var choosingQRPhoto = false
    @State private var qrPhoto: PhotosPickerItem?
    @State private var photo: PhotosPickerItem?
    @State private var preview: Attachment?
    @State private var arriving: Set<UUID> = []
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) var phase

    private var ready: Bool { chat.modelReady }
    private var supportsTools: Bool { !chat.isCaptioning && chat.selectedRemote?.tools != false }
    private var panel: Color { Color(uiColor: .secondarySystemGroupedBackground) }
    private var modelName: String {
        if let profile = chat.selectedRemote { return profile.displayName }
        if let file = chat.conversationModel { return file.displayName }
        if chat.hasStarted { return "Модель недоступна" }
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
                    else { composer.layoutPriority(1) }
                }
            }
        }
        .onChange(of: showingChats) { _, open in
            if open { focused = false; voice.stop() }
        }
        .onAppear {
            chats?.reminderConversation.speak = { [weak voice = self.voice] text in
                guard let voice, !voice.live, voice.phase == .idle else { return }
                voice.read(text)
            }
        }
        .onDisappear { voice.stop() }
        .onChange(of: expandedArtifact) { _, value in if value != nil { voice.stop() } }
        .onChange(of: settings) { _, visible in if visible { voice.stop() } }
        .onChange(of: models) { _, source in if source != nil { voice.stop() } }
        .onChange(of: voice.error) { _, error in
            if !settings, let error { chat.error = error; voice.error = nil }
        }
        .environment(\.artifactPageStore, artifactPages)
        .onChange(of: chat.items.isEmpty) { _, empty in
            if empty { expandedArtifact = nil; artifactPages.reset() }
        }
        .sheet(item: $models, onDismiss: { chat.syncModel() }) { ModelsView(catalog: catalog, source: $0) }
        .sheet(item: $tuning, onDismiss: { approval = chat.approval }) { sheet in
            switch sheet {
            case .conversation: ConversationDetails(chat: chat, modelName: modelName, chats: chats)
            case .defaults: ModelTuning(chat: chat, catalog: catalog)
            }
        }
        .sheet(isPresented: $choosingAdditionalRole) {
            AdditionalChatRolePicker(entries: chat.roles.additionalEntries, selected: chat.roles.selected) {
                chat.selectDraftRole($0)
            }
        }
        .sheet(isPresented: $editingRole) {
            NavigationStack {
                if chat.hasStarted {
                    ChatRoleDetails(title: chat.roleTitle, prompt: chat.rolePrompt)
                } else {
                    ChatRoleEditor(chat: chat, scope: .draft)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Отмена") { editingRole = false }
                            }
                        }
                }
            }
        }
        .sheet(isPresented: $settings, onDismiss: {
            chat.refreshServers()
            chat.hub.reminders.notifications?.refresh()
        }) {
            LibrarySettings(chat: chat, showModel: { settings = false; models = ModelsView.startingSection(catalog) },
                            tune: { settings = false; tuning = .defaults })
        }
        .sheet(isPresented: $showingCards, onDismiss: { approval = chat.approval }) {
            CardGallery(chat: chat, library: chat.skills, saved: chat.skills.savedCards)
        }
        .sheet(item: $chat.skillDraft) { draft in
            SkillEditorView(library: chat.skills, draft: draft, improve: chat.skillImprover,
                            remote: catalog.isRemote, onSave: chat.didCreateSkill)
        }
        .fullScreenCover(item: $preview, onDismiss: { approval = chat.approval }) { item in
            AttachmentPreview(item: item)
        }
        .onChange(of: chat.approval?.id) { _, _ in
            if tuning != nil || preview != nil {
                tuning = nil
                preview = nil
            } else {
                approval = chat.approval
            }
        }
        .sheet(item: $approval) { request in
            ActionReview(approval: request, answer: chat.answer)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .interactiveDismissDisabled()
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
        .fileImporter(isPresented: $importing, allowedContentTypes: choosingFolder ? [.folder] : (chat.isCaptioning ? [.image] : [.data]),
                      allowsMultipleSelection: !choosingFolder && !chat.isCaptioning) { response in
            switch response {
            case .success(let urls):
                if choosingFolder, let folder = urls.first {
                    reading = true
                    Task {
                        defer { reading = false }
                        do { try await chat.attachFolder(folder) }
                        catch is CancellationError {}
                        catch { chat.error = error.localizedDescription }
                    }
                } else if urls.contains(where: isAdapterFile) { importAdapter(urls) }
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
        .photosPicker(isPresented: $choosingQRPhoto, selection: $qrPhoto, matching: .images)
        .onChange(of: qrPhoto) { _, item in
            guard let item else { return }
            qrPhoto = nil
            read(forQR: true) {
                guard let data = try await item.loadTransferable(type: Data.self) else { throw NoikosError("Не удалось открыть фото.") }
                return [try Attachment.photo(data, name: "QR-фото")]
            }
        }
        .onChange(of: catalog.error) { _, problem in
            if models == nil, let problem { chat.error = problem; catalog.error = nil }
        }
        .onChange(of: catalog.selectionID) { _, _ in
            chat.syncModel()
            if !chat.hasStarted {
                voice.stop()
                Task { await chat.engine.unload() }
            }
        }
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

    private func read(forQR: Bool = false, _ operation: @escaping @Sendable () async throws -> [Attachment]) {
        reading = true
        Task {
            defer { reading = false }
            do {
                let added = try await Task.detached(priority: .userInitiated, operation: operation).value
                guard chat.attachments.count + added.count <= 5 else { throw NoikosError("До пяти файлов в одном сообщении.") }
                if forQR, let photo = added.first { chat.addQRPhoto(photo) }
                else { chat.addAttachments(added) }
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
                Button {
                    if chat.hasStarted { tuning = .conversation }
                    else { models = ModelsView.startingSection(catalog) }
                } label: {
                    HStack(spacing: 5) {
                        if chat.usesRemote || chat.hasStarted || chat.studioAdapters.isEmpty {
                            Image(systemName: chat.usesRemote ? "cloud" : "iphone")
                        }
                        Text(modelName).font(.subheadline.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                        if !chat.hasStarted {
                            Image(systemName: "chevron.down").font(.caption2.weight(.bold)).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.leading, 12).padding(.trailing, ready ? 9 : 12)
                    .frame(height: 44).contentShape(Rectangle())
                }
                .accessibilityIdentifier("modelPicker")
                .accessibilityHint(chat.hasStarted ? "Сведения о чате" : "Выбрать модель")
                .disabled(chat.busy && !chat.hasStarted)
                if ready {
                    Divider().frame(height: 18)
                    contextButton
                }
            }
            .background { Capsule().fill(panel).frame(height: 39) }
            .layoutPriority(1)
            if !chat.hasStarted && !chat.studioAdapters.isEmpty {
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
        return Button {
            guard !showingContext else { return }
            tuning = chat.hasStarted ? .conversation : .defaults
        } label: {
            HStack(spacing: 5) {
                if let usage { ContextGauge(usage: usage) }
                Text("\(chat.contextLimit / 1024)K").font(.caption.weight(.semibold))
                    .foregroundStyle(chat.isCaptioning || chat.memory.summary.isEmpty ? Color.secondary : Color.indigo)
            }
            .padding(.leading, 9).padding(.trailing, 12)
            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .fixedSize(horizontal: true, vertical: false)
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.38).onEnded { _ in
            guard usage != nil else { return }
            showingContext = true
        })
        .sensoryFeedback(.selection, trigger: showingContext) { _, visible in visible }
        .popover(isPresented: $showingContext, arrowEdge: .top) {
            if let usage = chat.contextUsage {
                ContextDetails(usage: usage, compactions: chat.memory.compressions,
                               autoCompact: chat.isCaptioning ? nil : chat.conversationSettings.autoCompact,
                               estimated: chat.usageIsEstimate)
                    .padding(17).frame(width: 258)
                    .presentationCompactAdaptation(.popover)
            }
        }
        .accessibilityLabel(chat.hasStarted ? "Параметры чата" : "Параметры модели")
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
                        Button { models = .download } label: {
                            Label(catalog.downloading == nil ? "Скачать модель" : "Открыть загрузку",
                                  systemImage: "arrow.down.circle")
                                .font(.subheadline.weight(.semibold)).padding(.horizontal, 8).padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).padding(.top, compact ? 10 : 18)
                        Button("Подключить Mac или API") { models = .cloud }
                            .font(.subheadline.weight(.medium)).frame(minHeight: 44)
                    }
                    Spacer(minLength: compact ? 16 : 28)
                    if ready && supportsTools && chat.toolsEnabled && (proxy.size.height >= 380 || !focused) {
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
        return chat.items[index - 1].qrAttachment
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

    private struct PageAnchor: Equatable {
        let height: CGFloat
        let top: CGFloat
    }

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

    private func messages(_ items: ArraySlice<ChatItem>) -> some View {
        ForEach(items) { item in
            let outsideExpandedCard = expandedArtifact.map { id in !item.artifactIDs.contains(id) } ?? false
            let entering = !reduceMotion && arriving.contains(item.id)
            let pop = Animation.spring(duration: 0.46, bounce: 0.32).delay(item.user ? 0 : 0.09)
            VStack(alignment: .leading, spacing: 0) {
                if item.user, item.reminderSignal != nil {
                    MessageView(item: item, generating: false, preview: openAttachment)
                        .simultaneousGesture(dismissKeyboardTap)
                } else if item.unavailable == true && (item.user || item.text.isEmpty) {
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
                                    toggleArtifact: toggleArtifact, dismissKeyboard: { focused = false },
                                    savedCards: chat.skills.savedCards, chat: chat)
                            .contextMenu {
                                if !item.text.isEmpty {
                                    Button("Скопировать", systemImage: "doc.on.doc") { UIPasteboard.general.string = item.text }
                                    if !chat.busy || item.id != chat.items.last?.id { speechAction(item) }
                                }
                            }
                        if item.id == chat.items.last?.id, chat.canRetryWithoutThinking, !voice.live, !reading {
                            Button("Повторить без рассуждений", systemImage: "arrow.clockwise") {
                                let previous = item.id
                                chat.retryWithoutThinking()
                                if let reply = chat.items.last, reply.id != previous { voice.sent(reply.id, in: chat) }
                            }.font(.subheadline).accessibilityIdentifier("retryWithoutThinking")
                        } else if item.unavailable != true, item.id == chat.items.last?.id, chat.canContinueReply, !voice.live {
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
    }

    private var conversation: some View {
        // Lazy height estimates can oscillate indefinitely as the keyboard moves
        // over very uneven rows. Measure a page at a time, keeping the visible
        // message anchored when another page is prepended.
        let recent = chat.items.suffix(visibleHistory)
        return ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    messages(recent)
                }
                .padding(.horizontal, 16).padding(.vertical, 18)
                .background { keyboardDismissBackground }
                Color.clear.frame(height: 0).id(TranscriptAnchor.end)
            }
            .background { keyboardDismissBackground }
            .scrollPosition($transcriptPosition)
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, height in
                guard let before = pendingPage, height > before.height else { return }
                pendingPage = nil
                transcriptPosition.scrollTo(y: max(0, before.top + height - before.height))
            }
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
            .task(id: chat.loadingHistory) {
                // The composer replaces the progress line once restoration ends.
                // Its height changes the viewport even when the last ID is unchanged.
                guard !chat.loadingHistory else { return }
                await Task.yield()
                guard !Task.isCancelled, following, !dragging, replyStart == nil,
                      expandedArtifact == nil else { return }
                reader.scrollTo(TranscriptAnchor.end, anchor: .bottom)
            }
            // A restored preview and the complete transcript share their last ID.
            .onChange(of: chat.items.last?.id) { _, id in
                if let expandedArtifact,
                   chat.items.contains(where: { $0.artifactIDs.contains(expandedArtifact) }) { return }
                expandedArtifact = nil
                if let id, replyStart == id { return }
                replyStart = nil
                following = true
                pendingPage = nil
                visibleHistory = Self.historyPage
                reader.scrollTo(TranscriptAnchor.end, anchor: .bottom)
            }
            .onScrollPhaseChange { _, phase, context in
                if phase == .interacting {
                    dragging = true
                    newReply = nil
                    replyStart = nil
                } else if phase == .idle || phase == .animating {
                    if dragging && phase == .idle {
                        let geometry = context.geometry
                        following = nearBottom(geometry)
                        // Prepend between gestures. During deceleration UIKit
                        // would immediately undo the offset correction.
                        if !following, recent.startIndex > 0, pendingPage == nil, !chat.loadingHistory,
                           geometry.visibleRect.minY < geometry.containerSize.height * 2.5 {
                            pendingPage = PageAnchor(height: geometry.contentSize.height, top: geometry.visibleRect.minY)
                            visibleHistory += Self.historyPage
                        }
                    }
                    dragging = false
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if voice.live && !following && expandedArtifact == nil {
                    latestButton.padding(8)
                }
            }
        }
    }

    private var latestButton: some View {
        Button {
            dragging = false
            newReply = nil
            replyStart = nil
            following = true
            pendingPage = nil
            visibleHistory = Self.historyPage
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                transcriptPosition.scrollTo(edge: .bottom)
            }
        } label: {
            Image(systemName: "arrow.down")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.indigo)
                .frame(width: 34, height: 34)
                .background(.regularMaterial, in: Circle())
                .background(.indigo.opacity(0.13), in: Circle())
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("К последнему сообщению")
        .accessibilityIdentifier("scrollToLatest")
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
            && !reading && !chat.checkingConversationModel
    }

    private var composerButton: some View {
        let speak = showVoiceButton
        let enabled = speak || canSend
        let needsModel = !ready && !chat.hasStarted
        return Button {
            if chat.busy { chat.stop() }
            else if speak {
                focused = false
                voice.start(chat)
            } else if needsModel { models = ModelsView.startingSection(catalog) }
            else { send(chat.send) }
        } label: {
            ZStack {
                Circle().fill(Color.indigo.gradient).opacity(enabled ? 1 : 0.35)
                if chat.busy {
                    Image(systemName: "stop.fill").font(.system(size: 17, weight: .semibold))
                } else {
                    WaveformArrow(progress: speak ? 0 : 1)
                        .frame(width: 21, height: 21)
                        .animation(reduceMotion ? nil : .timingCurve(0.26, 0.02, 0.18, 1, duration: 0.24), value: speak)
                }
            }
            .foregroundStyle(.white).frame(width: 40, height: 40)
            .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .disabled(!enabled)
        .accessibilityLabel(speak ? "Голосовой разговор" : chat.busy ? "Остановить" : needsModel ? "Выбрать модель" : "Отправить")
        .accessibilityIdentifier(speak ? "voiceConversation" : "send")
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
            ChatFolderBadge(chat: chat, documents: chat.hub.documents, choose: chooseFolder, remote: chat.usesRemote)
            if chat.isCaptioning && chat.attachments.isEmpty && !reading {
                Text("Прикрепите одно изображение")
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
                if ready && !chat.hasStarted { thinkingControl }
                #if canImport(NoikosSearchKit) && NOIKOS_DOCUMENT_INDEX
                LocalSearchButton(hub: chat.hub)
                #endif
                Button {
                    focused = false
                    showingCards = true
                } label: {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 16, weight: .medium))
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Карточки")
                .accessibilityIdentifier("openCards")
                // Even with the keyboard up on an SE, keep the first lines of a
                // long reply readable and the stop/send target in the same place.
                if !chat.items.isEmpty && !following {
                    latestButton.transition(.scale(scale: 0.86).combined(with: .opacity))
                }
                Spacer(minLength: 1)
                composerButton
            }
            .buttonStyle(.plain)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: following)
        }
        .padding(12)
        .background(panel, in: .rect(cornerRadius: 27))
        .overlay(RoundedRectangle(cornerRadius: 27).stroke(.primary.opacity(0.055)))
        .shadow(color: .black.opacity(0.05), radius: 16, y: 5)
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private func chooseFolder() {
        focused = false
        choosingFolder = true
        importing = true
    }

    private var options: some View {
        Menu {
            Button("Фото", systemImage: "photo") { choosingPhoto = true }.disabled(reading)
            Button("Файлы", systemImage: "paperclip") { choosingFolder = false; importing = true }.disabled(reading)
            if !chat.isCaptioning {
                ChatFolderMenu(chat: chat, documents: chat.hub.documents, choose: chooseFolder)
                    .disabled(reading || chat.busy)
            }
            if chat.canScanQR {
                Button("QR с фото", systemImage: "qrcode.viewfinder") { choosingQRPhoto = true }.disabled(reading)
            }
            if !chat.isCaptioning && !chat.loadingHistory && !chat.hasUnavailableHistory {
                Divider()
                let title = "Роль · " + chat.roleTitle
                if chat.hasStarted {
                    Button(title, systemImage: "text.bubble") { editingRole = true }.disabled(chat.busy)
                } else {
                    Menu(title, systemImage: "text.bubble") {
                        ForEach(ChatRole.allCases, id: \.self) { role in
                            Button(chat.roles.title(for: role), systemImage: role == chat.roles.selected ? "checkmark" : role.symbol) {
                                chat.selectDraftRole(role)
                            }
                        }
                        if !chat.roles.additionalEntries.isEmpty {
                            Button("Другие роли…", systemImage: "text.bubble") { choosingAdditionalRole = true }
                        }
                        if chat.draftRoleOverride != nil {
                            Button("Роль по умолчанию", systemImage: "arrow.counterclockwise") { chat.selectDraftRole(nil) }
                        }
                        Divider()
                        Button("Промпт…", systemImage: "square.and.pencil") { editingRole = true }
                    }
                    .disabled(chat.busy)
                }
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

    private func openAttachment(_ item: Attachment) {
        focused = false
        preview = item
    }

    private var canSend: Bool { chat.busy || (!chat.checkingConversationModel && !reading && (!chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !chat.attachments.isEmpty)) }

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

private struct WaveformArrow: Shape {
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let t = progress
        let fold = sin(.pi * t)
        let scale = min(rect.width, rect.height) / 18 * (1 - 0.14 * fold)
        var path = Path()
        // Each pair of bars joins into one stroke of the arrow.
        func bar(_ x: CGFloat, _ halfHeight: CGFloat, from start: CGPoint, to end: CGPoint) {
            func point(_ y: CGFloat, _ target: CGPoint) -> CGPoint {
                CGPoint(x: rect.midX + scale * (x + (target.x - x) * t),
                        y: rect.midY + scale * (y + (target.y - y) * t - fold))
            }
            path.move(to: point(-halfHeight, start))
            path.addLine(to: point(halfHeight, end))
        }
        let tip = CGPoint(x: 0, y: -7.2)
        let left = CGPoint(x: -3, y: -4.25)
        let right = CGPoint(x: 3, y: -4.25)
        bar(-6.9, 1.5, from: left, to: CGPoint(x: -5.9, y: -1.4))
        bar(-4.15, 4.6, from: tip, to: left)
        bar(-1.38, 7.65, from: tip, to: CGPoint(x: 0, y: 7.2))
        bar(1.38, 3.55, from: tip, to: CGPoint(x: 0, y: -2))
        bar(4.15, 5.9, from: tip, to: right)
        bar(6.9, 2.1, from: right, to: CGPoint(x: 5.9, y: -1.4))
        return path.strokedPath(.init(lineWidth: scale * (1.55 + 0.7 * t), lineCap: .round))
    }
}
