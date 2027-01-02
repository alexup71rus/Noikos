import AVFoundation
import SwiftUI
import VisionKit

struct CloudModelsView: View {
    private enum Status {
        case idle, loading, loaded, failed(String)

        var label: String {
            switch self {
            case .idle: "Список моделей не проверен"
            case .loading: "Проверка списка моделей…"
            case .loaded: "Список моделей получен"
            case .failed: "Список моделей недоступен"
            }
        }

        var icon: String {
            switch self {
            case .idle: "circle.dotted"
            case .loading: "arrow.clockwise"
            case .loaded: "list.bullet"
            case .failed: "exclamationmark.circle"
            }
        }
    }

    private struct Discovery {
        let base: String
        let token: UUID
        var status: Status
    }

    private struct RefreshRequest: Equatable {
        let id: UUID
        let base: String
        let hasKey: Bool
        let attempt: Int

        var canDiscover: Bool { hasKey || !CloudDiscovery.isOpenAI(base) }
    }

    private enum Editor: Identifiable {
        case add
        case desktop
        case edit(SavedProvider)

        var provider: SavedProvider? {
            if case .edit(let provider) = self { return provider }
            return nil
        }

        var id: String {
            switch self {
            case .add: "new"
            case .desktop: "desktop"
            case .edit(let provider): provider.id.uuidString
            }
        }

        var connectsDesktop: Bool {
            switch self {
            case .add: false
            case .desktop: true
            case .edit(let provider): DesktopProviderConnection.isLocalBase(provider.profile.base)
            }
        }
    }

    @ObservedObject var catalog: ModelCatalog
    let onPick: () -> Void
    @State private var browsingID: UUID?
    @State private var query = ""
    @State private var discoveries: [UUID: Discovery] = [:]
    @State private var attempts = 0
    @State private var editor: Editor?
    @State private var removing: SavedProvider?
    @FocusState private var searching: Bool

    private var provider: SavedProvider? {
        catalog.providers.first { $0.id == browsingID }
            ?? catalog.providers.first { $0.id == catalog.activeProviderID }
            ?? catalog.providers.first
    }

    private var request: RefreshRequest? {
        provider.map { .init(id: $0.id, base: $0.profile.base, hasKey: catalog.hasKey(for: $0.id), attempt: attempts) }
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func matches(_ profile: RemoteProfile) -> Bool {
        term.split(whereSeparator: { $0.isWhitespace }).allSatisfy {
            profile.displayName.localizedStandardContains(String($0)) || profile.model.localizedStandardContains(String($0))
        }
    }

    var body: some View {
        let request = request
        List {
            providerControls
            if let provider {
                if request?.canDiscover == true {
                    catalogControls
                } else {
                    Section {
                        Text("Для списка моделей нужен API-ключ OpenAI.")
                            .foregroundStyle(.secondary)
                    }
                }
                modelList(provider)
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(.compact)
        .scrollDismissesKeyboard(.interactively)
        .task(id: request) { await refresh(request) }
        .sheet(item: $editor) { editor in
            CloudProviderSettings(catalog: catalog, provider: editor.provider, connectsDesktop: editor.connectsDesktop) { id in
                discoveries.removeValue(forKey: id)
                browse(id)
                attempts += 1
            }
        }
        .alert("Удалить провайдера?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { provider in
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) { remove(provider.id) }
                .accessibilityIdentifier("confirmRemoveCloudProvider")
        } message: { provider in
            Text("«\(provider.name)» и его сохранённый ключ будут удалены.")
        }
    }

    private var providerControls: some View {
        Section("Провайдеры") {
            ForEach(catalog.providers) { entry in
                providerRow(entry, selected: provider?.id == entry.id)
            }
            addProviderButton
            Button {
                searching = false
                editor = .desktop
            } label: {
                Label("Использовать модель Mac", systemImage: "desktopcomputer")
            }
            .accessibilityIdentifier("connectDesktopProvider")
        }
    }

    private func providerRow(_ provider: SavedProvider, selected: Bool) -> some View {
        let discovery = status(for: provider)
        let needsKey = selected && request?.canDiscover == false
        let usedInChat = catalog.isRemote && catalog.activeProviderID == provider.id
        return HStack(spacing: 12) {
            Button { browse(provider.id) } label: {
                HStack(spacing: 12) {
                    Image(systemName: CloudDiscovery.isOpenAI(provider.profile.base) ? "cloud" : "server.rack")
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(provider.name)
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                        Label(needsKey ? "Нужен ключ OpenAI" : discovery.label,
                              systemImage: needsKey ? "key" : discovery.icon)
                            .font(.caption).foregroundStyle(.secondary)
                        if usedInChat {
                            Text("Модель выбрана для чата")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    ModelSelectionMark(selected: selected)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityIdentifier("cloudProvider." + provider.id.uuidString)

            Menu {
                Button {
                    searching = false
                    editor = .edit(provider)
                } label: {
                    Label("Настройки провайдера", systemImage: "slider.horizontal.3")
                }
                .accessibilityIdentifier("cloudProviderSettings")
                Button(role: .destructive) {
                    searching = false
                    removing = provider
                } label: {
                    Label("Удалить провайдера", systemImage: "trash")
                }
                .accessibilityIdentifier("removeCloudProvider")
            } label: {
                Image(systemName: "ellipsis.circle")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Действия с провайдером \(provider.name)")
            .accessibilityIdentifier("cloudProviderActions." + provider.id.uuidString)
        }
        .buttonStyle(.borderless)
    }

    private var addProviderButton: some View {
        Button {
            searching = false
            editor = .add
        } label: {
            Label("Добавить провайдера", systemImage: "plus")
        }
        .accessibilityIdentifier("addCloudProvider")
    }

    private func browse(_ id: UUID) {
        if provider?.id != id { query = "" }
        searching = false
        browsingID = id
    }

    private func remove(_ id: UUID) {
        do {
            let removingBrowsedProvider = provider?.id == id
            try catalog.removeProvider(id)
            discoveries.removeValue(forKey: id)
            if browsingID == id { browsingID = nil }
            if removingBrowsedProvider { query = "" }
        } catch {
            catalog.error = error.localizedDescription
        }
    }

    private var catalogControls: some View {
        Section {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Поиск моделей", text: $query)
                    .autocorrectionDisabled().textInputAutocapitalization(.never).submitLabel(.done)
                    .focused($searching).onSubmit { searching = false }
                    .accessibilityIdentifier("cloudModelSearch")
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Очистить поиск")
                }
                Button {
                    searching = false
                    attempts += 1
                } label: {
                    Group {
                        if isLoading { ProgressView() }
                        else { Image(systemName: "arrow.clockwise") }
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(isLoading)
                .accessibilityLabel("Обновить список моделей")
                .accessibilityIdentifier("refreshCloudModels")
            }
        }
    }

    private func status(for provider: SavedProvider) -> Status {
        guard let discovery = discoveries[provider.id], discovery.base == provider.profile.base else { return .idle }
        return discovery.status
    }

    private var isLoading: Bool {
        guard let provider else { return false }
        if case .loading = status(for: provider) { return true }
        return false
    }

    @ViewBuilder private func modelList(_ provider: SavedProvider) -> some View {
        let profile = provider.profile
        let saved = !profile.model.isEmpty && CloudDiscovery.isChatModel(base: profile.base, model: profile.model) ? profile : nil
        let models = provider.models.filter { $0.model != saved?.model }
        let visibleSaved = saved.flatMap { matches($0) ? $0 : nil }
        let visible = models.filter(matches)
        if visibleSaved != nil || !visible.isEmpty || request?.canDiscover == true {
            Section("Модели") {
                if let visibleSaved { modelRow(visibleSaved, providerID: provider.id) }
                ForEach(visible, id: \.model) { profile in modelRow(profile, providerID: provider.id) }
                switch status(for: provider) {
                case .idle, .loading:
                    if visibleSaved == nil && visible.isEmpty && isLoading {
                        Text("Загружаем модели…").foregroundStyle(.secondary)
                    }
                case .failed(let message):
                    VStack(alignment: .leading, spacing: 5) {
                        Label("Список моделей недоступен", systemImage: "exclamationmark.circle")
                            .font(.subheadline.weight(.semibold))
                        Text(message).font(.footnote).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                case .loaded:
                    if saved == nil && models.isEmpty {
                        Text("Сервер не вернул модели. Модель можно указать в настройках провайдера.")
                            .foregroundStyle(.secondary)
                    } else if visibleSaved == nil && visible.isEmpty && !term.isEmpty {
                        Text("Совпадений нет").foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func modelRow(_ profile: RemoteProfile, providerID: UUID) -> some View {
        let selected = catalog.isRemote && catalog.activeProviderID == providerID && profile.model == catalog.remoteProfile.model
        let features = ModelFeatures(vision: profile.vision, thinking: profile.thinkingSupport != .none, tools: profile.tools)
        return Button {
            do {
                try catalog.selectRemote(profile, providerID: providerID)
                onPick()
            } catch {
                catalog.error = error.localizedDescription
            }
        } label: {
            HStack(spacing: 12) {
                Text(profile.displayName)
                    .font(.body.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                features
                ModelSelectionMark(selected: selected)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("cloudModel." + profile.model)
        .modelDetails(title: profile.displayName, id: profile.model, features: features)
    }

    private func refresh(_ request: RefreshRequest?) async {
        guard let request, request.canDiscover else { return }
        let token = UUID()
        discoveries[request.id] = Discovery(base: request.base, token: token, status: .loading)
        defer {
            if let discovery = discoveries[request.id], discovery.token == token, case .loading = discovery.status {
                discoveries.removeValue(forKey: request.id)
            }
        }
        do {
            try await catalog.refreshCloudModels(for: request.id)
            guard !Task.isCancelled, self.request == request, discoveries[request.id]?.token == token else { return }
            discoveries[request.id]?.status = .loaded
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, self.request == request, discoveries[request.id]?.token == token else { return }
            discoveries[request.id]?.status = .failed(error.localizedDescription)
        }
    }
}

private struct CloudProviderSettings: View {
    private enum ScannerResult {
        case connection(DesktopProviderConnection)
        case unavailable
    }

    @ObservedObject var catalog: ModelCatalog
    let provider: SavedProvider?
    let connectsDesktop: Bool
    let onSave: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var draft: RemoteProfile
    @State private var name: String
    @State private var newKey = ""
    @State private var removeKey = false
    @State private var confirmingServerChange = false
    @State private var error: String?
    @State private var errorTitle = "Не удалось сохранить"
    @State private var scanning = false
    @State private var scannerResult: ScannerResult?
    @State private var unrecognizedCode = false
    @State private var manualConnection = false
    @State private var cameraRequest: Task<Void, Never>?

    init(catalog: ModelCatalog, provider: SavedProvider?, connectsDesktop: Bool, onSave: @escaping (UUID) -> Void) {
        self.catalog = catalog
        self.provider = provider
        self.connectsDesktop = connectsDesktop
        self.onSave = onSave
        _name = State(initialValue: provider?.name ?? "")
        _draft = State(initialValue: provider?.profile ?? CloudDiscovery.inferred(base: "", model: ""))
    }

    private var base: String {
        let address = draft.base.trimmingCharacters(in: .whitespacesAndNewlines)
        var connection = RemoteProfile()
        connection.base = address
        if let provider, let endpoint = connection.endpoint, endpoint == provider.profile.endpoint {
            return provider.profile.base
        }
        return address
    }
    private var model: String { draft.model.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var providerName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var retainsKey: Bool {
        guard let provider, base == provider.profile.base else { return false }
        return catalog.hasKey(for: provider.id)
    }

    private var isOpenAI: Bool { CloudDiscovery.isOpenAI(base) }

    private var baseInput: Binding<String> {
        Binding(get: { draft.base }, set: { value in
            let previous = base
            draft.base = value
            if previous != base {
                newKey = ""
                removeKey = false
                draft.model = provider.flatMap { $0.profile.base == base ? $0.profile.model : nil } ?? ""
                resetModelCapabilities()
            }
        })
    }

    private var modelInput: Binding<String> {
        Binding(get: { draft.model }, set: { value in
            let previous = model
            draft.model = value
            if previous != model { resetModelCapabilities() }
        })
    }

    private var configuredModel: RemoteProfile {
        if let saved = provider?.profile, saved.base == base && saved.model == model { return saved }
        return provider?.models.first { $0.base == base && $0.model == model }
            ?? CloudDiscovery.inferred(base: base, model: model)
    }

    var body: some View {
        NavigationStack {
            Form {
                if connectsDesktop {
                    desktopSetup
                }
                if connectsDesktop && provider == nil && !manualConnection && base.isEmpty {
                    Section {
                        Button("Ввести вручную", systemImage: "keyboard") {
                            manualConnection = true
                            if name.isEmpty { name = "Noikos Desktop" }
                        }
                    }
                } else {
                    connectionFields
                    Section("Модель вручную") {
                        TextField("Идентификатор модели", text: modelInput)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityIdentifier("cloudProviderManualModel")
                    }
                    if !isOpenAI && !model.isEmpty {
                        Section("Возможности ручной модели") {
                            Toggle("Принимает изображения", isOn: $draft.vision)
                            Toggle("Вызовы инструментов", isOn: $draft.tools)
                            Picker("Рассуждения", selection: $draft.thinkingSupport) {
                                Text("Настраивает сервер").tag(ThinkingSupport.none)
                                Text("Переключатель").tag(ThinkingSupport.toggle)
                                Text("Всегда включены").tag(ThinkingSupport.always)
                                Text("Уровни усилия").tag(ThinkingSupport.effort)
                            }
                        }
                    }
                }
            }
            .navigationTitle(provider == nil ? (connectsDesktop ? "Использовать модель Mac" : "Новый провайдер") : "Настройки провайдера")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена", systemImage: "xmark") { dismiss() }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("cancelCloudProvider")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить", systemImage: "checkmark", action: save)
                        .labelStyle(.iconOnly)
                        .disabled(base.isEmpty || providerName.isEmpty)
                        .accessibilityIdentifier("saveCloudProvider")
                }
            }
            .sheet(isPresented: $scanning, onDismiss: handleScan) {
                NavigationStack {
                    CloudProviderScanner(onOtherCode: { unrecognizedCode = true }) { connection in
                        scannerResult = connection.map(ScannerResult.connection) ?? .unavailable
                        scanning = false
                    }
                    .ignoresSafeArea(edges: .bottom)
                    .safeAreaInset(edge: .top, spacing: 0) {
                        Text(unrecognizedCode
                             ? "Этот QR-код не подключает модель. На Mac откройте «Локальный сервер» и покажите «QR для модели Mac»."
                             : "Наведите камеру на «QR для модели Mac» в настройках локального сервера Noikos Desktop.")
                            .font(.subheadline)
                            .frame(maxWidth: .infinity).padding()
                            .background(.regularMaterial)
                    }
                    .navigationTitle("Код модели Mac")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Отмена") { scanning = false }
                                .accessibilityIdentifier("cancelCloudProviderScan")
                        }
                    }
                }
            }
            .confirmationDialog("Изменить сервер провайдера?", isPresented: $confirmingServerChange,
                                titleVisibility: .visible, presenting: provider) { provider in
                Button("Добавить как нового провайдера") {
                    let name = providerName == provider.name
                        ? SavedProviderState.defaultName(for: configuredModel) : providerName
                    saveProvider(name: name, editing: nil)
                }
                Button("Заменить сервер", role: .destructive) {
                    saveProvider(name: providerName, editing: provider.id)
                }
                Button("Отмена", role: .cancel) {}
            } message: { provider in
                Text("Создайте отдельное подключение, чтобы сохранить «\(provider.name)» и его ключ. Замена сервера удалит сохранённый ключ и отвяжет чаты от этого подключения.")
            }
            .alert(errorTitle, isPresented: Binding(
                get: { error != nil }, set: { if !$0 { error = nil } }
            )) {
                if errorTitle == "Камера недоступна", AVCaptureDevice.authorizationStatus(for: .video) == .denied,
                   let settings = URL(string: UIApplication.openSettingsURLString) {
                    Button("Открыть настройки iPhone") { openURL(settings) }
                }
                Button("Закрыть") { error = nil }
            } message: { Text(error ?? "") }
        }
        .onDisappear { cameraRequest?.cancel() }
    }

    private var desktopSetup: some View {
        Section {
            if DataScannerViewController.isSupported {
                Button(action: scan) {
                    Label("Сканировать код модели Mac", systemImage: "qrcode.viewfinder")
                }
                .disabled(cameraRequest != nil)
                .accessibilityIdentifier("scanCloudProvider")
            }
            PasteButton(payloadType: String.self) { payloads in
                if let payload = payloads.first { importConnection(payload) }
            }
            .accessibilityLabel("Вставить подключение")
            .accessibilityIdentifier("pasteCloudProvider")
        } header: {
            Text("Noikos Desktop")
        } footer: {
            Text("На Mac откройте «Настройки» → «Локальный сервер», включите доступ по локальной сети и запустите сервер. Затем нажмите «QR для модели Mac» или «Скопировать подключение».")
        }
    }

    private var connectionFields: some View {
        Section {
            if provider == nil && !connectsDesktop && !isOpenAI {
                Button("Использовать OpenAI") {
                    baseInput.wrappedValue = RemoteProfile().base
                    name = "OpenAI"
                }
                .accessibilityIdentifier("presetOpenAIProvider")
            }
            TextField("Название", text: $name)
                .accessibilityIdentifier("cloudProviderName")
            VStack(alignment: .leading, spacing: 5) {
                Text("Базовый адрес API").font(.subheadline).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Базовый адрес API", text: baseInput, prompt: Text(verbatim: connectsDesktop ? "Адрес из настроек Mac" : "https://server.example/v1"))
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("cloudProviderBase")
            }
            SecureField("API-ключ", text: $newKey,
                        prompt: Text(retainsKey && !removeKey ? "•••••••• (сохранён)" :
                            isOpenAI ? "API-ключ" : "Если требует сервер"))
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .disabled(removeKey)
                .accessibilityIdentifier("cloudProviderKey")
            if retainsKey && newKey.isEmpty {
                Toggle("Удалить сохранённый ключ", isOn: $removeKey)
            }
        } header: {
            Text("Подключение")
        } footer: {
            if base.hasPrefix("http://") {
                Text("По HTTP ключ и сообщения передаются без шифрования.")
            }
        }
    }

    private func scan() {
        cameraRequest = Task { @MainActor in
            defer { cameraRequest = nil }
            let granted: Bool
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized: granted = true
            case .notDetermined: granted = await AVCaptureDevice.requestAccess(for: .video)
            default: granted = false
            }
            guard !Task.isCancelled else { return }
            if granted && DataScannerViewController.isAvailable {
                unrecognizedCode = false
                scanning = true
            } else {
                cameraUnavailable()
            }
        }
    }

    private func handleScan() {
        let result = scannerResult
        scannerResult = nil
        switch result {
        case .connection(let connection): applyConnection(connection)
        case .unavailable: cameraUnavailable()
        case nil: break
        }
    }

    private func cameraUnavailable() {
        errorTitle = "Камера недоступна"
        error = "Скопируйте подключение в Noikos Desktop и вставьте его здесь."
    }

    private func importConnection(_ text: String) {
        guard let connection = DesktopProviderConnection.parse(text) else {
            errorTitle = "Не удалось заполнить подключение"
            error = "Отсканируйте QR-код или вставьте данные из раздела подключения Noikos Desktop."
            return
        }
        applyConnection(connection)
    }

    private func applyConnection(_ connection: DesktopProviderConnection) {
        manualConnection = true
        baseInput.wrappedValue = connection.base
        if provider == nil || providerName.isEmpty { name = connection.name }
        newKey = connection.key
        removeKey = false
    }

    private func resetModelCapabilities() {
        let profile = configuredModel
        draft.vision = profile.vision
        draft.tools = profile.tools
        draft.thinkingSupport = profile.thinkingSupport
    }

    private func save() {
        if let provider, let endpoint = configuredModel.endpoint, endpoint != provider.profile.endpoint {
            confirmingServerChange = true
        } else {
            saveProvider(name: providerName, editing: provider?.id)
        }
    }

    private func saveProvider(name: String, editing id: UUID?) {
        var profile = configuredModel
        if !isOpenAI && !model.isEmpty {
            profile.vision = draft.vision
            profile.tools = draft.tools
            if profile.thinkingSupport != draft.thinkingSupport {
                profile.thinkingSupport = draft.thinkingSupport
                profile.reasoning = .automatic
                profile.supportedEfforts = nil
            }
        }
        // A catalog refresh can update the saved model while the editor is open.
        if let provider, id == provider.id, profile == provider.profile,
           let current = catalog.providers.first(where: { $0.id == id }),
           current.profile.endpoint == profile.endpoint {
            profile = current.profile
        }
        let key = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let id = try catalog.saveProvider(profile, newKey: removeKey ? "" : (key.isEmpty ? nil : key),
                                              name: name, editing: id)
            onSave(id)
            dismiss()
        } catch {
            errorTitle = "Не удалось сохранить"
            self.error = error.localizedDescription
        }
    }
}

struct DesktopProviderConnection {
    let name: String
    let base: String
    let key: String

    private struct Payload: Decodable {
        let format: String
        let name: String
        let base: String
        let key: String
        let model: String?
    }

    static func parse(_ text: String) -> Self? {
        guard text.utf8.count <= 4_096,
              let value = try? JSONDecoder().decode(Payload.self, from: Data(text.utf8)),
              value.format == "noikos.provider.v1" || value.format == "supergem.provider.v1",
              value.key.utf8.count == 64,
              value.key.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
              isLocalBase(value.base) else { return nil }

        let name = value.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return Self(name: name, base: value.base, key: value.key)
    }

    static func isLocalBase(_ base: String) -> Bool {
        guard let parts = URLComponents(string: base),
              parts.scheme == "http", let host = parts.host, parts.path == "/v1",
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else { return false }
        let port = parts.port
        if let port, !(1...65_535).contains(port) { return false }
        guard base == "http://" + host + (port.map { ":\($0)" } ?? "") + "/v1" else { return false }

        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        let bytes = octets.compactMap { octet -> UInt8? in
            guard let byte = UInt8(octet), String(byte) == octet else { return nil }
            return byte
        }
        guard octets.count == 4, bytes.count == 4 else { return false }
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1]))
            || (bytes[0] == 192 && bytes[1] == 168)
    }
}

private struct CloudProviderScanner: UIViewControllerRepresentable {
    let onOtherCode: () -> Void
    let onResult: (DesktopProviderConnection?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onOtherCode: onOtherCode, onResult: onResult) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let controller = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true
        )
        let coordinator = context.coordinator
        controller.delegate = coordinator
        Task { @MainActor [weak controller] in
            guard let controller, !coordinator.completed else { return }
            do { try controller.startScanning() }
            catch { coordinator.finish(controller, connection: nil) }
        }
        return controller
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        coordinator.completed = true
        controller.stopScanning()
        controller.delegate = nil
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onOtherCode: () -> Void
        let onResult: (DesktopProviderConnection?) -> Void
        var completed = false

        init(onOtherCode: @escaping () -> Void, onResult: @escaping (DesktopProviderConnection?) -> Void) {
            self.onOtherCode = onOtherCode
            self.onResult = onResult
        }

        func dataScanner(_ controller: DataScannerViewController, didAdd items: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !completed else { return }
            for item in items {
                if case .barcode(let barcode) = item, let payload = barcode.payloadStringValue,
                   let connection = DesktopProviderConnection.parse(payload) {
                    finish(controller, connection: connection)
                    return
                }
            }
            if !items.isEmpty { onOtherCode() }
        }

        func dataScanner(
            _ controller: DataScannerViewController,
            becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable
        ) {
            finish(controller, connection: nil)
        }

        func finish(_ controller: DataScannerViewController, connection: DesktopProviderConnection?) {
            guard !completed else { return }
            completed = true
            controller.stopScanning()
            onResult(connection)
        }
    }
}
