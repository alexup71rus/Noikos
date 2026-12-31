import SwiftUI

struct VoiceSettings: View {
    @StateObject private var voice = PhoneVoice()
    @ObservedObject var models = VoiceModels.shared
    @AppStorage(VoiceOptions.automaticKey) private var automatic = false
    @AppStorage(VoiceOptions.outputKey) private var russianOutput = ""
    @AppStorage(VoiceOptions.englishOutputKey) private var englishOutput = ""
    @AppStorage(VoiceOptions.languageKey) private var language = "ru-RU"
    @AppStorage(VoiceOptions.speedKey) private var speed = 1.0

    var body: some View {
        List {
            Section {
                Toggle("Автоозвучивание сообщений", isOn: $automatic)
                    .accessibilityIdentifier("voiceAutomatic")
                Picker("Язык", selection: $language) {
                    Text("Русский").tag("ru-RU")
                    Text("Английский").tag("en-US")
                    if PhoneVoice.bundledRecognizer != nil { Text("Авто").tag("auto") }
                }
            }

            Section {
                if language != "en-US" {
                    voiceRow("ru-RU", title: language == "auto" ? "Русский голос" : "Голос", selection: $russianOutput)
                }
                if language == "en-US" || language == "auto" {
                    voiceRow("en-US", title: language == "auto" ? "Английский голос" : "Голос", selection: $englishOutput)
                }
                HStack(spacing: 12) {
                    Image(systemName: "tortoise").foregroundStyle(.secondary).accessibilityHidden(true)
                    Slider(value: $speed, in: 0.65...1.5, step: 0.05)
                        .accessibilityLabel("Скорость речи")
                        .accessibilityValue(speed.formatted(.number.precision(.fractionLength(2))))
                    Image(systemName: "hare").foregroundStyle(.secondary).accessibilityHidden(true)
                    Button { speed = 1 } label: {
                        Text(speed.formatted(.number.precision(.fractionLength(1...2))) + "×")
                            .font(.subheadline.monospacedDigit()).frame(minWidth: 48)
                    }.buttonStyle(.borderless).accessibilityLabel("Сбросить скорость")
                }
                Button(voice.phase == .speaking ? "Остановить" : "Прослушать",
                       systemImage: voice.phase == .speaking ? "stop.fill" : "play.fill") {
                    let languages = language == "auto" ? ["ru-RU", "en-US"] : [language]
                    voice.preview(languages.map { (Self.example($0), VoiceOptions(previewLanguage: $0)) })
                }
            }
        }
        .navigationTitle("Голос")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if language == "auto" && PhoneVoice.bundledRecognizer == nil { language = "ru-RU" }
        }
        .onDisappear { voice.stop() }
        .onChange(of: language) { _, _ in voice.stop() }
        .onChange(of: speed) { _, _ in if voice.phase == .speaking { voice.stop() } }
        .alert("Голос", isPresented: Binding(
            get: { voice.error != nil }, set: { if !$0 { voice.error = nil } }
        )) {
            Button("Закрыть", role: .cancel) {}
        } message: { Text(voice.error ?? "") }
    }

    static func example(_ language: String) -> String {
        language == "en-US" ? "Hi! I’m Noikos. How do I sound?" : "Привет! Я Нойкос. Как меня слышно?"
    }

    private func voiceRow(_ locale: String, title: String, selection: Binding<String>) -> some View {
        NavigationLink {
            VoicePicker(language: locale, selection: selection, models: models)
        } label: {
            LabeledContent(title) {
                VoiceName(language: locale, selection: selection.wrappedValue, models: models)
                    .id(locale + ":" + selection.wrappedValue)
            }
        }
        .accessibilityIdentifier("voicePicker")
    }
}

private struct VoiceName: View {
    let language: String
    let selection: String
    @ObservedObject var models: VoiceModels
    @State private var name = ""

    var body: some View {
        Text(name).lineLimit(1).onAppear { reload() }
            .onChange(of: models.installed) { _, _ in reload() }
    }

    private func reload() {
        guard let model = VoiceModel.selected(selection), model.language == language, models.installed.contains(model) else {
            name = SystemVoiceList(language: language, selection: VoiceModel.selected(selection) == nil ? selection : "")
                .selected?.name ?? "Выбрать"
            return
        }
        switch model {
        case .silero:
            name = (SileroSpeaker.selected(selection) ?? .baya).name
        case .piper(let voice):
            name = voice.title
            if let directory = models.directory(model), let selected = PiperVoice.Selection(selection),
               let speaker = voice.speakers(in: directory).first(where: { $0.id == selected.speaker }) {
                name += " · " + speaker.name
            }
        }
    }
}
