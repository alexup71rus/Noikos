import SwiftUI

struct VoicePicker: View {
    let language: String
    @Binding var selection: String
    @ObservedObject var models: VoiceModels
    @StateObject private var player = PhoneVoice()
    @State private var system: SystemVoiceList?
    @State private var speakers = [PiperVoice: [PiperVoice.Speaker]]()
    @State private var removing: VoiceModel?
    @State private var preview: String?
    @State private var query = ""

    var body: some View {
        Group {
            if language == "en-US" {
                list.searchable(text: $query, prompt: "Голос")
            } else {
                list
            }
        }
        .navigationTitle("Выбор голоса")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            let saved = VoiceModel.selected(selection) == nil ? selection : ""
            system = SystemVoiceList(language: language, selection: saved)
            loadSpeakers()
        }
        .onChange(of: models.installed) { _, _ in loadSpeakers() }
        .onDisappear { player.stop() }
        .task { await models.refreshCatalog() }
        .refreshable { await models.refreshCatalog(force: true) }
        .alert("Голос", isPresented: Binding(
            get: { models.error != nil || player.error != nil },
            set: { if !$0 { player.error = nil; models.error = nil } }
        )) {
            Button("Закрыть", role: .cancel) {}
        } message: { Text(models.error ?? player.error ?? "") }
        .confirmationDialog("Удалить модель?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { model in
            Button(model == .silero ? "Удалить все голоса Silero" : "Удалить «" + model.title + "»", role: .destructive) {
                player.stop()
                Task {
                    await VoiceInference.shared.unload()
                    models.remove(model)
                    if !models.installed.contains(model), VoiceModel.selected(selection) == model { selection = "" }
                }
            }
        }
    }

    private var list: some View {
        let local = VoiceModel.selected(selection)
        let systemID = local == nil ? (system?.voices.first { $0.id == selection }?.id ?? system?.selected?.id) : nil
        let systemVoices = (system?.voices ?? []).filter { matches($0.name) }
        let piper = models.piperVoices(language: language).filter { matches($0.title) }
        return List {
            if !systemVoices.isEmpty {
                Section("Системные") {
                    ForEach(systemVoices) { item in
                        voiceRow(item.name, id: item.id, selected: item.id == systemID)
                    }
                }
            }
            if language == "ru-RU" {
                Section("Silero v5") {
                    if models.installed.contains(.silero) {
                        ForEach(SileroSpeaker.allCases) { speaker in
                            voiceRow(speaker.name, id: speaker.id,
                                     selected: selection == speaker.id || (selection == "silero" && speaker == .baya))
                                .modifier(RemoveVoice { removing = .silero })
                        }
                    } else {
                        downloadRow(.silero, title: "Байя, Евгений и ещё 3")
                    }
                }
            }
            if !piper.isEmpty {
                Section("Piper") {
                    ForEach(piper, id: \.key) { voice in
                        let model = VoiceModel.piper(voice)
                        let name = voice.title + (voice.locale == "en_GB" ? " · UK" : "")
                        if !models.installed.contains(model) {
                            downloadRow(model, title: name)
                        } else if let all = speakers[voice], !all.isEmpty {
                            NavigationLink {
                                PiperSpeakers(voice: voice, speakers: all, selection: $selection)
                            } label: {
                                LabeledContent(name) {
                                    if local == model, let chosen = PiperVoice.Selection(selection) {
                                        Text(all.first { $0.id == chosen.speaker }?.name ?? "")
                                    } else {
                                        Text("\(all.count)")
                                    }
                                }
                            }.modifier(RemoveVoice { removing = model })
                        } else {
                            voiceRow(name, id: model.id, selected: local == model)
                                .modifier(RemoveVoice { removing = model })
                        }
                    }
                }
            }
        }
        .overlay {
            if !query.isEmpty && piper.isEmpty && systemVoices.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
    }

    private func matches(_ name: String) -> Bool {
        query.isEmpty || name.localizedCaseInsensitiveContains(query)
    }

    private func loadSpeakers() {
        speakers.removeAll()
        for model in models.installed {
            guard case .piper(let voice) = model, voice.language == language,
                  let directory = models.directory(model) else { continue }
            speakers[voice] = voice.speakers(in: directory)
        }
    }

    private func voiceRow(_ title: String, id: String, selected: Bool) -> some View {
        VoiceChoiceRow(title: title, id: id, language: language, selected: selected, selection: $selection,
                       player: player, preview: $preview)
    }

    private func downloadRow(_ model: VoiceModel, title: String) -> some View {
        let progress = models.progress[model]
        return Button {
            if progress == nil { models.download(model) } else { models.cancel(model) }
        } label: {
            HStack(spacing: 10) {
                Text(title)
                Spacer(minLength: 4)
                if let progress {
                    ProgressView(value: progress).frame(maxWidth: 85)
                    Image(systemName: "stop.circle").foregroundStyle(.tint)
                } else {
                    Text(models.bytes(model).formatted(.byteCount(style: .file, allowedUnits: .mb)))
                        .foregroundStyle(.secondary).font(.subheadline)
                    Image(systemName: "arrow.down.circle").foregroundStyle(.tint)
                }
            }
            .frame(minHeight: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel((progress == nil ? "Скачать " : "Отменить загрузку ") + title)
        .accessibilityValue(progress.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "")
    }
}

private struct RemoveVoice: ViewModifier {
    let remove: () -> Void
    func body(content: Content) -> some View {
        content.swipeActions(allowsFullSwipe: false) {
            Button("Удалить", systemImage: "trash", role: .destructive, action: remove)
        }.contextMenu {
            Button("Удалить", systemImage: "trash", role: .destructive, action: remove)
        }
    }
}

private struct VoiceChoiceRow: View {
    let title: String
    let id: String
    let language: String
    let selected: Bool
    @Binding var selection: String
    @ObservedObject var player: PhoneVoice
    @Binding var preview: String?

    var body: some View {
        let playing = player.phase == .speaking && preview == id
        HStack(spacing: 4) {
            Button {
                if preview != id { player.stop() }
                selection = id
            } label: {
                HStack {
                    Text(title).foregroundStyle(.primary)
                    Spacer()
                    if selected { Image(systemName: "checkmark").font(.body.bold()).foregroundStyle(.tint) }
                }.frame(minHeight: 34).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            Button {
                player.stop()
                guard !playing else { return }
                preview = id
                player.preview([(VoiceSettings.example(language), VoiceOptions(selection: id, previewLanguage: language))])
            } label: {
                Image(systemName: playing ? "stop.circle.fill" : "play.circle")
                    .font(.title3).frame(width: 44, height: 38).contentShape(Rectangle())
            }.buttonStyle(.borderless)
            .accessibilityLabel(playing ? "Остановить" : "Прослушать " + title)
        }
    }
}

private struct PiperSpeakers: View {
    let voice: PiperVoice
    let speakers: [PiperVoice.Speaker]
    @Binding var selection: String
    @StateObject private var player = PhoneVoice()
    @State private var preview: String?
    @State private var query = ""

    var body: some View {
        List(speakers.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }) { speaker in
            let id = voice.storageID + "#" + String(speaker.id)
            VoiceChoiceRow(title: speaker.name, id: id, language: voice.language,
                           selected: selection == id || (selection == voice.storageID && speaker.id == 0),
                           selection: $selection, player: player, preview: $preview)
        }
        .searchable(text: $query, prompt: "Диктор")
        .navigationTitle(voice.title)
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { player.stop() }
        .alert("Голос", isPresented: Binding(
            get: { player.error != nil }, set: { if !$0 { player.error = nil } }
        )) {
            Button("Закрыть", role: .cancel) {}
        } message: { Text(player.error ?? "") }
    }
}
