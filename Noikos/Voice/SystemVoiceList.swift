import AVFoundation

struct SystemVoiceList {
    struct Item: Identifiable, Equatable {
        let id: String
        let name: String
    }

    struct Candidate {
        let id: String
        let name: String
        let language: String
        let quality: AVSpeechSynthesisVoiceQuality
        let isNovelty: Bool

        fileprivate var item: Item {
            let suffix: String
            switch quality {
            case .enhanced: suffix = " · HD"
            case .premium: suffix = " · Premium"
            default: suffix = ""
            }
            return Item(id: id, name: name + suffix)
        }
    }

    private struct Appearance: Hashable {
        let name: String
        let quality: AVSpeechSynthesisVoiceQuality
    }

    let voices: [Item]
    let selected: Item?

    init(language: String, selection: String) {
        self = Self.snapshot(language: language, selection: selection).list
    }

    init(language: String, selection: String, candidates: [Candidate], defaultID: String?) {
        func priority(_ candidate: Candidate) -> Int {
            if candidate.id == selection { return 0 }
            if candidate.id == defaultID { return 1 }
            return 2
        }

        let local = candidates.filter { $0.language == language && !$0.isNovelty && !$0.id.isEmpty }
        let ranked = local.sorted { (priority($0), $0.id) < (priority($1), $1.id) }
        var ids = Set<String>()
        var appearances = Set<Appearance>()
        voices = ranked.filter { candidate in
            ids.insert(candidate.id).inserted && appearances.insert(
                Appearance(name: candidate.name.lowercased(), quality: candidate.quality)
            ).inserted
        }
        .map(\.item)
        .sorted { first, second in
            let order = first.name.localizedStandardCompare(second.name)
            return order == .orderedSame ? first.id < second.id : order == .orderedAscending
        }
        selected = voices.first { $0.id == selection } ?? voices.first { $0.id == defaultID } ?? voices.first
    }

    static func resolve(language: String, selection: String) -> AVSpeechSynthesisVoice? {
        snapshot(language: language, selection: selection).voice
    }

    private static func snapshot(language: String, selection: String) -> (list: Self, voice: AVSpeechSynthesisVoice?) {
        var voices = AVSpeechSynthesisVoice.speechVoices()
        if !selection.isEmpty,
           !voices.contains(where: { $0.identifier == selection }),
           let savedVoice = AVSpeechSynthesisVoice(identifier: selection),
           savedVoice.identifier == selection {
            voices.append(savedVoice)
        }
        let defaultVoice = AVSpeechSynthesisVoice(language: language)
        if let defaultVoice, !voices.contains(where: { $0.identifier == defaultVoice.identifier }) {
            voices.append(defaultVoice)
        }

        let candidates = voices.map { voice in
            Candidate(id: voice.identifier, name: voice.name, language: voice.language,
                      quality: voice.quality, isNovelty: voice.voiceTraits.contains(.isNoveltyVoice))
        }
        let list = Self(language: language, selection: selection, candidates: candidates, defaultID: defaultVoice?.identifier)
        return (list, voices.first { $0.identifier == list.selected?.id })
    }
}
