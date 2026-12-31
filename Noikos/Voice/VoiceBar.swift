import SwiftUI

struct VoiceBar: View {
    @ObservedObject var voice: PhoneVoice
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var caption: String {
        switch voice.phase {
        case .idle, .connecting: "Готовлю микрофон"
        case .listening: "Слушаю"
        case .recognizing: "Распознаю"
        case .waiting: "Думаю"
        case .speaking: "Говорю"
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            VoiceLevel(meter: voice.meter, phase: voice.phase, caption: caption)
            if voice.phase != .connecting {
                Button(action: voice.advance) {
                    Image(systemName: voice.phase == .listening ? "arrow.up" : "mic.fill")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44).background(.indigo.opacity(0.13), in: Circle())
                }
                .accessibilityLabel(voice.phase == .listening ? "Завершить фразу" : "Перебить и говорить")
            }
            Button(action: voice.stop) {
                Image(systemName: "phone.down.fill").font(.title3)
                    .frame(width: 48, height: 48).foregroundStyle(.white).background(.red.gradient, in: Circle())
            }
            .accessibilityLabel("Завершить разговор")
            .accessibilityIdentifier("endVoiceConversation")
        }
        .padding(.leading, 19).padding(.trailing, 10).padding(.vertical, 11)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 30))
        .overlay(RoundedRectangle(cornerRadius: 30).stroke(.primary.opacity(0.055)))
        .padding(.horizontal, 14).padding(.vertical, 10)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: voice.phase)
    }
}

private struct VoiceLevel: View {
    @ObservedObject var meter: VoiceMeter
    let phase: PhoneVoice.Phase
    let caption: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if phase == .listening {
                    HStack(spacing: 3) {
                        ForEach(0..<5, id: \.self) { i in
                            let amplitude = CGFloat([0.38, 0.78, 1, 0.65, 0.42][i])
                            Capsule().frame(width: 3.5, height: 5 + amplitude * (7 + 22 * CGFloat(meter.level)))
                        }
                    }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.10), value: meter.level)
                } else if phase == .speaking {
                    Image(systemName: "speaker.wave.3.fill").font(.title2)
                        .symbolEffect(.variableColor.iterative, options: .repeating, isActive: !reduceMotion)
                } else {
                    ProgressView().tint(.indigo)
                }
            }
            .frame(width: 32, height: 38)
            .foregroundStyle(.indigo).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(caption).font(.headline)
                if !meter.transcript.isEmpty {
                    Text(meter.transcript).font(.subheadline).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.head)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
