import Foundation

enum SileroText {
    enum Failure: LocalizedError {
        case emptyInput
        case invalidAccentData
        case invalidAccentOutput

        var errorDescription: String? {
            switch self {
            case .emptyInput: "В тексте нет слов для озвучивания Silero."
            case .invalidAccentData: "Данные словаря Silero повреждены."
            case .invalidAccentOutput: "Модель ударений Silero вернула неверный результат."
            }
        }
    }

    typealias Pronunciation = (String) -> String?

    static let vowels = Set("аеёиоуыэюя")
    private static let letters = Set("абвгдеёжзийклмнопрстуфхцчшщъыьэюя")
    private static let symbols = Dictionary(uniqueKeysWithValues: "_~|!+,-.:;?абвгдежзийклмнопрстуфхцчшщъыьэюяё–… "
        .enumerated().map { ($0.element, Int64($0.offset)) })
    private static let clauseEnd = Set(".!?;…")

    static func sequences(_ text: String, accentor: Accentor? = nil,
                          pronunciation: Pronunciation? = nil) throws -> [[Int64]] {
        let chunks = chunks(normalize(text, pronunciation: pronunciation))
        guard !chunks.isEmpty else { throw Failure.emptyInput }
        return try chunks.map { chunk in
            try Task.checkCancellation()
            var spoken = try accentor?.apply(to: chunk) ?? chunk
            if let last = spoken.last, !clauseEnd.contains(last) { spoken.append(".") }
            return [2] + spoken.compactMap { symbols[$0] } + [1]
        }
    }

    static func normalize(_ original: String, pronunciation: Pronunciation? = nil) -> String {
        var text = original.precomposedStringWithCanonicalMapping
        text = text.replacing(#"(?s)(`{3}|~{3}).*?(?:\1|$)"#, with: " ")
        text = text.replacing(#"!?\[([^\[\]\n]+)\]\([^\n)]*\)"#, with: "$1")
        text = text.replacing(#"(?m)^\h*(?:[-*+]\h+|\d+[.)]\h+)"#, with: "")
        text = text.replacing("([АЕЁИОУЫЭЮЯаеёиоуыэюя])\u{301}", with: "+$1")
        text = text.replacingOccurrences(of: "\u{301}", with: "")
        text = text.replacingOccurrences(of: "’", with: "'")
        text = text.replacingOccurrences(of: "`", with: "")
        text = text.replacing(#"\.{3,}"#, with: "…")
        text = text.replacing(#"[—–]"#, with: " – ")
        text = text.replacing(#"(?i)\bт\.\h*д\."#, with: "так далее")
        text = text.replacing(#"(?i)\bт\.\h*п\."#, with: "тому подобное")
        text = text.replacing(#"(?i)\bт\.\h*е\."#, with: "то есть")
        text = text.replacing(#"(?i)\bт\.\h*к\."#, with: "так как")
        // Separators inside version strings, ranges and clock times precede decimals.
        text = versions.transform(text) { match in
            match.field(0).replacingOccurrences(of: ".", with: " точка ")
        }
        text = text.replacing(#"(?<=\d):(?=\d)"#, with: " двоеточие ")
        text = text.replacing(#"(?<=\d)-(?=\d)"#, with: " – ")
        text = text.replacing(#"(?<=\d)\h*−\h*(?=\d)"#, with: " минус ")
        text = text.replacing(#"(?<=[\p{L}])-(?=\d)"#, with: " ")
        text = text.replacing(#"(?<=[\d\s])\+(?=\d)"#, with: " плюс ")
        text = text.replacing(#"^\+(?=\d)"#, with: "плюс ")
        text = text.replacing(#"(?<=\d)\h+[-−]\h+(?=\d)"#, with: " минус ")
        text = numbers.transform(text, spellNumber)
        text = english.transform(text) { " \(sayEnglish($0.field(0), pronunciation: pronunciation)) " }
        text = russianAbbreviation.transform(text) { match in
            let word = match.field(0)
            if let name = russianAbbreviations[word] { return name }
            if word.count <= 5, word.allSatisfy({ !vowels.contains(Character($0.lowercased())) }) {
                return word.compactMap { russianLetterNames[$0] }.joined(separator: " ")
            }
            return word
        }
        text = text.replacing(#"\+(?![АЕЁИОУЫЭЮЯаеёиоуыэюя])"#, with: " плюс ")
        text = text.replacing(#"[&]"#, with: " и ")
        text = text.replacing(#"[^а-яёА-ЯЁ\s.,!?:;…–+\-]"#, with: " ")
        text = text.replacing(#"\s+([.,!?:;…])"#, with: "$1")
        return text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func chunks(_ text: String) -> [String] {
        var rest = text[...]
        var result = [String]()
        while !rest.isEmpty {
            let prefix = rest.prefix(280)
            let end: String.Index
            if prefix.endIndex == rest.endIndex {
                end = rest.endIndex
            } else if let sentence = prefix.dropFirst(93).indices.last(where: { index in
                clauseEnd.contains(rest[index]) && rest[rest.index(after: index)].isWhitespace
            }) {
                end = rest.index(after: sentence)
            } else {
                end = prefix.lastIndex(of: " ") ?? rest.index(rest.startIndex, offsetBy: 280)
            }
            let chunk = rest[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            if chunk.contains(where: letters.contains) { result.append(chunk) }
            rest = rest[end...].drop(while: \.isWhitespace)
        }
        return result
    }

    private static let versions = Regex(#"\b\d+(?:\.\d+){2,}(?!\d)"#)
    private static let english = Regex(#"\p{Latin}+(?:'\p{Latin}+)*"#)
    private static let russianAbbreviation = Regex(#"\b[А-ЯЁ]{2,}\b"#)
    private static let numbers = Regex(
        #"(?<!\d)([−-]?)(?:([₽$€])\h*)?(\d+(?:[ \u00a0\u202f]\d{3}(?!\d))*)(?:([.,])(\d+))?"#
        + #"(?:\h*([%₽$€]|км\b|см\b|мм\b|кг\b|мг\b|мл\b))?"#)

    private static let digits = "ноль один два три четыре пять шесть семь восемь девять".split(separator: " ")
    private static let teens = "десять одиннадцать двенадцать тринадцать четырнадцать пятнадцать шестнадцать семнадцать восемнадцать девятнадцать".split(separator: " ")
    private static let tens = "двадцать тридцать сорок пятьдесят шестьдесят семьдесят восемьдесят девяносто".split(separator: " ")
    private static let hundreds = "сто двести триста четыреста пятьсот шестьсот семьсот восемьсот девятьсот".split(separator: " ")
    private static let scales = [
        ["тысяча", "тысячи", "тысяч"], ["миллион", "миллиона", "миллионов"],
        ["миллиард", "миллиарда", "миллиардов"], ["триллион", "триллиона", "триллионов"],
        ["квадриллион", "квадриллиона", "квадриллионов"], ["квинтиллион", "квинтиллиона", "квинтиллионов"]
    ]
    private static let denominators = ["десят", "сот", "тысячн", "десятитысячн", "стотысячн", "миллионн"]
    private static let units = [
        "%": ["процент", "процента", "процентов"], "₽": ["рубль", "рубля", "рублей"],
        "$": ["доллар", "доллара", "долларов"], "€": ["евро", "евро", "евро"],
        "км": ["километр", "километра", "километров"], "см": ["сантиметр", "сантиметра", "сантиметров"],
        "мм": ["миллиметр", "миллиметра", "миллиметров"], "кг": ["килограмм", "килограмма", "килограммов"],
        "мг": ["миллиграмм", "миллиграмма", "миллиграммов"], "мл": ["миллилитр", "миллилитра", "миллилитров"]
    ]

    private static func pluralForm(_ lastTwo: Int) -> Int {
        if (11...14).contains(lastTwo) { return 2 }
        switch lastTwo % 10 {
        case 1: return 0
        case 2...4: return 1
        default: return 2
        }
    }

    private static func cardinal(_ number: UInt64, feminine: Bool = false) -> String {
        guard number > 0 else { return String(digits[0]) }
        var remaining = number
        var scale = 0
        var groups = [String]()
        while remaining > 0 {
            let group = Int(remaining % 1000)
            remaining /= 1000
            defer { scale += 1 }
            guard group > 0 else { continue }
            let lastTwo = group % 100
            let ones = lastTwo % 10
            var words = [String]()
            if group >= 100 { words.append(String(hundreds[group / 100 - 1])) }
            if (10...19).contains(lastTwo) {
                words.append(String(teens[ones]))
            } else {
                if lastTwo >= 20 { words.append(String(tens[lastTwo / 10 - 2])) }
                if ones > 0 {
                    let female = scale == 1 || (scale == 0 && feminine)
                    words.append(female && ones <= 2 ? (ones == 1 ? "одна" : "две") : String(digits[ones]))
                }
            }
            if scale > 0 { words.append(scales[scale - 1][pluralForm(lastTwo)]) }
            groups.append(words.joined(separator: " "))
        }
        return groups.reversed().joined(separator: " ")
    }

    private static func spellNumber(_ match: Regex.Match) -> String {
        let integral = match.field(3).compactMap(\.wholeNumberValue)
        let fraction = match.field(5).compactMap(\.wholeNumberValue)
        let unit = match.field(6).isEmpty ? match.field(2) : match.field(6)
        let decimal = (1...denominators.count).contains(fraction.count)
        let finalGroup = integral.suffix(2).reduce(0) { $0 * 10 + $1 }
        var parts = [String]()
        if !match.field(1).isEmpty { parts.append("минус") }
        if let integer = UInt64(integral.map(String.init).joined()), integral.count == 1 || integral.first != 0 {
            parts.append(cardinal(integer, feminine: decimal))
        } else {
            parts += integral.map { String(digits[$0]) }
        }
        if decimal {
            parts.append(pluralForm(finalGroup) == 0 ? "целая" : "целых")
            let fractional = fraction.reduce(0) { $0 * 10 + $1 }
            parts.append(cardinal(UInt64(fractional), feminine: true))
            let ending = pluralForm(fractional % 100) == 0 ? "ая" : "ых"
            parts.append(denominators[fraction.count - 1] + ending)
        } else if !fraction.isEmpty {
            parts.append(match.field(4) == "," ? "запятая" : "точка")
            parts += fraction.map { String(digits[$0]) }
        }
        if let forms = units[unit] { parts.append(forms[fraction.isEmpty ? pluralForm(finalGroup) : 1]) }
        return " " + parts.joined(separator: " ") + " "
    }

    private static let russianAbbreviations = [
        "ИИ": "и и", "РФ": "эр эф", "США": "сэ шэ а", "СССР": "эс эс эс эр", "СНГ": "эс эн гэ",
        "МГУ": "эм гэ у", "РАН": "ран", "МВД": "эм вэ дэ", "ФСБ": "эф эс бэ", "ЖКХ": "жэ ка ха",
        "СМИ": "см+и", "ЕГЭ": "е гэ э", "ВУЗ": "вуз", "ДНК": "дэ эн ка", "РНК": "эр эн ка",
        "ООН": "о о эн", "ОС": "о эс", "ОЗУ": "о зэ у", "ПДД": "пэ дэ дэ", "ГОСТ": "гост"
    ]
    private static let russianLetterNames = Dictionary(uniqueKeysWithValues: zip(
        "АБВГДЕЁЖЗИЙКЛМНОПРСТУФХЦЧШЩЪЫЬЭЮЯ",
        "а бэ вэ гэ дэ е ё жэ зэ и ий ка эль эм эн о пэ эр эс тэ у эф ха цэ че ша ща знак ы знак э ю я".split(separator: " ")
    ).map { ($0, String($1)) })
    private static let englishLetterNames = Dictionary(uniqueKeysWithValues: zip(
        "abcdefghijklmnopqrstuvwxyz", ["эй", "би", "си", "ди", "и", "эф", "джи", "эйч", "ай", "джей", "кей", "эл",
                                  "эм", "эн", "оу", "пи", "кью", "ар", "эс", "ти", "ю", "ви", "дабл ю", "экс", "уай", "зи"]
    ))
    private static let technicalWords = [
        "ai": "эй ай", "api": "эй пи ай", "asr": "эй эс ар", "chatgpt": "чат джи пи ти", "claude": "клод",
        "cpu": "си пи ю", "css": "си эс эс", "docker": "д+окер", "github": "гитх+аб", "gpt": "джи пи ти",
        "gpu": "джи пи ю", "html": "эйч ти эм эл", "http": "эйч ти ти пи", "https": "эйч ти ти пи эс",
        "ios": "ай о эс", "ipad": "айп+эд", "iphone": "айф+он", "json": "дж+ейсон", "llm": "эл эл эм",
        "mac": "мак", "macos": "мак о эс", "mcp": "эм си пи", "mlx": "эм эл экс", "noikos": "н+ойкос",
        "onnx": "он+икс", "openai": "оупен эй ай", "piper": "п+айпер", "python": "п+айтон", "qwen": "квен",
        "ram": "рэм", "runtime": "р+антайм", "silero": "сил+еро", "swift": "свифт", "tts": "ти ти эс",
        "ui": "ю ай", "url": "ю ар эл", "usb": "ю эс би", "vpn": "ви пи эн"
    ]
    private static let phones = [
        "AA": "а", "AE": "э", "AH": "а", "AO": "о", "AW": "ау", "AY": "ай", "EH": "э", "ER": "эр",
        "EY": "эй", "IH": "и", "IY": "и", "OW": "оу", "OY": "ой", "UH": "у", "UW": "у", "B": "б",
        "CH": "ч", "D": "д", "DH": "з", "F": "ф", "G": "г", "HH": "х", "JH": "дж", "K": "к",
        "L": "л", "M": "м", "N": "н", "NG": "нг", "P": "п", "R": "р", "S": "с", "SH": "ш",
        "T": "т", "TH": "с", "V": "в", "W": "у", "Y": "й", "Z": "з", "ZH": "ж"
    ]
    private static let camelParts = Regex(#"[A-Z]+(?=[A-Z][a-z]|$)|[A-Z]?[a-z]+|[A-Z]"#)
    private static let englishSpelling = [
        "tion": "шн", "ture": "чер", "ough": "оу", "igh": "ай", "tch": "ч", "sch": "ск", "sh": "ш",
        "ch": "ч", "ph": "ф", "th": "с", "ck": "к", "ng": "нг", "qu": "кв", "ee": "и", "oo": "у",
        "ai": "эй", "ay": "эй", "ea": "и", "ow": "оу", "ou": "ау", "ie": "ай", "oi": "ой", "oy": "ой"
    ]
    private static let latinSounds = Dictionary(uniqueKeysWithValues: zip(
        "abcdefghijklmnopqrstuvwxyz", "а б к д е ф г х и дж к л м н о п к р с т у в в экс й з".split(separator: " ")
    ).map { ($0, String($1)) })

    private static func sayEnglish(_ word: String, pronunciation: Pronunciation?) -> String {
        let ascii = word.folding(options: [.diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US"))
            .replacingOccurrences(of: "ß", with: "ss").replacingOccurrences(of: "æ", with: "ae")
            .replacingOccurrences(of: "œ", with: "oe").replacingOccurrences(of: "ø", with: "o")
            .replacing(#"[^A-Za-z']"#, with: "")
        let key = ascii.lowercased()
        if let known = technicalWords[key] { return known }
        if ascii == ascii.uppercased(), (1...5).contains(ascii.count) {
            return key.compactMap { englishLetterNames[$0] }.joined(separator: " ")
        }
        if let arpabet = pronunciation?(key) {
            let tokens = arpabet.split(whereSeparator: \.isWhitespace)
            let decoded = tokens.compactMap { token -> String? in
                let phone = token.prefix(while: { !$0.isNumber }).uppercased()
                return phones[phone].map { (token.last == "1" ? "+" : "") + $0 }
            }
            if !decoded.isEmpty, decoded.count == tokens.count { return decoded.joined() }
        }
        let parts = camelParts.fields(ascii).map { $0.field(0) }
        if parts.count > 1, parts.joined() == ascii {
            return parts.map { sayEnglish($0, pronunciation: pronunciation) }.joined(separator: " ")
        }
        var remaining = key.filter { latinSounds[$0] != nil }[...]
        guard remaining.contains(where: { "aeiouy".contains($0) }) else {
            return remaining.compactMap { englishLetterNames[$0] }.joined(separator: " ")
        }
        if remaining.count > 3, remaining.last == "e", remaining.dropLast().contains(where: { "aeiouy".contains($0) }) {
            remaining = remaining.dropLast()
        }
        var result = ""
        while let first = remaining.first {
            if let match = (2...4).reversed().first(where: { $0 <= remaining.count && englishSpelling[String(remaining.prefix($0))] != nil }),
               let sound = englishSpelling[String(remaining.prefix(match))] {
                result += sound
                remaining = remaining.dropFirst(match)
            } else {
                result += latinSounds[first] ?? ""
                remaining = remaining.dropFirst()
            }
        }
        return result
    }

    struct Pronunciations {
        private let dictionary: Data
        private let offsets: [String: UInt32]

        init(contentsOf url: URL) throws {
            dictionary = try Data(contentsOf: url, options: .mappedIfSafe)
            guard dictionary.count <= Int(UInt32.max) else { throw Failure.invalidAccentData }
            offsets = dictionary.withUnsafeBytes { bytes in
                var index = [String: UInt32]()
                index.reserveCapacity(bytes.count / 28)
                for line in bytes.split(separator: 10) {
                    guard let end = line.firstIndex(where: { $0 == 32 || $0 == 9 }), end > line.startIndex,
                          line[end - 1] != 41, line.first != 59 else { continue }
                    let word = String(decoding: line[..<end], as: UTF8.self).lowercased()
                    index[word] = UInt32(end + 1)
                }
                return index
            }
        }

        func phones(for word: String) -> String? {
            guard let start = offsets[word] else { return nil }
            let phones = dictionary[Int(start)...].prefix { $0 != 10 && $0 != 13 && $0 != 35 }
            let transcription = String(decoding: phones, as: UTF8.self).trimmingCharacters(in: .whitespaces)
            return transcription.isEmpty ? nil : transcription
        }
    }
}

private struct Regex {
    struct Match {
        let result: NSTextCheckingResult
        let text: String

        func field(_ index: Int) -> String {
            Range(result.range(at: index), in: text).map { String(text[$0]) } ?? ""
        }
    }

    let expression: NSRegularExpression

    init(_ pattern: String) {
        // The patterns are static literals defined in this file.
        expression = try! NSRegularExpression(pattern: pattern)
    }

    func fields(_ text: String) -> [Match] {
        expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { Match(result: $0, text: text) }
    }

    func transform(_ text: String, _ replacement: (Match) -> String) -> String {
        var result = ""
        var start = text.startIndex
        for match in fields(text) {
            guard let range = Range(match.result.range, in: text) else { continue }
            result += text[start..<range.lowerBound] + replacement(match)
            start = range.upperBound
        }
        result += text[start...]
        return result
    }
}

private extension String {
    func replacing(_ pattern: String, with replacement: String) -> String {
        replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
    }
}

extension SileroText {
    struct Accentor {
        typealias Ngram = (_ ids: [Int64], _ offsets: [Int64]) throws -> (stress: [Float], yo: [Float])
        typealias Homographs = (_ ids: [Int64], _ width: Int, _ starts: [Int64], _ ends: [Int64]) throws -> [Float]

        private let ngrams: [String: Int64]
        private let exceptions: [String: [Int]]
        private let ngram: Ngram
        private let contextual: Context?

        init(directory: URL, ngram: @escaping Ngram, homographs: Homographs? = nil) throws {
            ngrams = try Self.load("ngrams", from: directory)
            exceptions = try Self.load("exceptions", from: directory)
            guard ngrams["UNK"] != nil else { throw Failure.invalidAccentData }
            self.ngram = ngram
            contextual = try homographs.map { try Context(directory: directory, predict: $0) }
        }

        private static func load<Value: Decodable>(_ name: String, from directory: URL) throws -> Value {
            let url = directory.appendingPathComponent(name).appendingPathExtension("json")
            return try JSONDecoder().decode(Value.self, from: Data(contentsOf: url, options: .mappedIfSafe))
        }

        private struct Word {
            let range: Range<String.Index>
            var text: String
            var spelling: String { text.replacingOccurrences(of: "+", with: "") }
            var stressed: Bool { text.contains("+") }
        }

        private static let words = Regex(#"[а-яё+]+"#)
        private static let clitics = Set(["то", "либо", "нибудь", "таки", "ка"])

        func apply(to text: String) throws -> String {
            var words = Self.words.fields(text).compactMap { match -> Word? in
                guard let range = Range(match.result.range, in: text) else { return nil }
                return Word(range: range, text: String(text[range]))
            }
            let contextualReadings = try contextual?.readings(in: text, words: words) ?? [:]
            let unknown = ngrams["UNK", default: 126521]
            var pending = [Int]()
            var ids = [Int64]()
            var offsets = [Int64]()
            for i in words.indices {
                let word = words[i]
                let spelling = word.spelling
                let letters = Array(spelling)
                let vowelPositions = letters.indices.filter { SileroText.vowels.contains(letters[$0]) }
                guard !vowelPositions.isEmpty else { continue }
                if word.range.lowerBound > text.startIndex, text[text.index(before: word.range.lowerBound)] == "-",
                   Self.clitics.contains(spelling), !word.stressed { continue }
                if let resolved = contextualReadings[i] {
                    words[i].text = resolved
                    continue
                }
                if spelling.contains("ё") {
                    if !word.stressed {
                        words[i].text = spelling.replacingOccurrences(of: "ё", with: "+ё")
                    }
                    continue
                }
                if let exception = exceptions[spelling], exception.count == 2,
                   letters.indices.contains(exception[0]), SileroText.vowels.contains(letters[exception[0]]) {
                    let tagged = word.stressed ? Self.explicitStress(word.text) : [exception[0]]
                    words[i].text = Self.mark(letters, stress: tagged, yo: exception[1])
                    continue
                }
                if vowelPositions.count == 1, !spelling.contains("е") {
                    if !word.stressed { words[i].text = Self.mark(letters, stress: vowelPositions) }
                    continue
                }
                if word.stressed, !spelling.contains("е") { continue }
                pending.append(i)
                offsets.append(Int64(ids.count))
                let bounded = ["<"] + letters + [">"]
                for length in 1...min(4, bounded.count) {
                    for start in 0...(bounded.count - length) {
                        if let id = ngrams[String(bounded[start..<(start + length)])] { ids.append(id) }
                    }
                }
                if offsets.last == Int64(ids.count) { ids.append(unknown) }
            }
            if !pending.isEmpty {
                try Task.checkCancellation()
                let logits = try ngram(ids, offsets)
                guard logits.stress.count >= pending.count, logits.stress.count % pending.count == 0,
                      logits.yo.count >= pending.count, logits.yo.count % pending.count == 0 else {
                    throw Failure.invalidAccentOutput
                }
                for (row, index) in pending.enumerated() {
                    let word = words[index]
                    let letters = Array(word.spelling)
                    let vowels = letters.indices.filter { SileroText.vowels.contains(letters[$0]) }
                    let es = letters.indices.filter { letters[$0] == "е" }
                    let stressClass = Self.confidentClass(in: logits.stress, row: row, rows: pending.count)
                    let predictedStress = stressClass.flatMap { vowels.indices.contains($0) ? vowels[$0] : nil }
                    let yoClass = Self.confidentClass(in: logits.yo, row: row, rows: pending.count)
                    let yo = yoClass.flatMap { $0 > 0 && es.indices.contains($0 - 1) ? es[$0 - 1] : nil }
                    let stress: [Int]
                    if word.stressed { stress = Self.explicitStress(word.text) }
                    else if vowels.count == 1 { stress = vowels }
                    else { stress = predictedStress.map { [$0] } ?? [] }
                    words[index].text = Self.mark(letters, stress: stress, yo: yo)
                }
            }
            var result = ""
            var start = text.startIndex
            for word in words {
                result += text[start..<word.range.lowerBound] + word.text
                start = word.range.upperBound
            }
            return result + text[start...]
        }

        private static func explicitStress(_ word: String) -> [Int] {
            var position = 0
            var marked = [Int]()
            for letter in word {
                if letter == "+" { marked.append(position) } else { position += 1 }
            }
            return marked
        }

        private static func mark(_ letters: [Character], stress: [Int], yo: Int? = nil) -> String {
            var result = ""
            for i in letters.indices {
                let stressed = stress.contains(i)
                if stressed { result.append("+") }
                result.append(stressed && yo == i && letters[i] == "е" ? "ё" : letters[i])
            }
            return result
        }

        // A class has probability > 0.5 exactly when the other exponentials,
        // normalized against its logit, add up to less than one.
        private static func confidentClass(in logits: [Float], row: Int, rows: Int) -> Int? {
            let width = logits.count / rows
            let start = row * width
            let scores = logits[start..<(start + width)]
            guard let best = scores.indices.max(by: { scores[$0] < scores[$1] }), scores[best].isFinite else { return nil }
            let remainder = scores.indices.reduce(0.0) { partial, index in
                index == best ? partial : partial + exp(Double(scores[index]) - Double(scores[best]))
            }
            return remainder < 1 ? best - start : nil
        }

        private struct Context {
            private struct Vocabulary: Decodable {
                let vocab: [String: Int64]
            }

            private struct Phrase: Decodable {
                let pattern: String
            }

            private static let phraseGroup = Regex(#"\(\?P<([^>]+)>"#)
            private static let basicToken = Regex(#"[а-яА-ЯёЁ]+|[^\s]"#)
            private let mapping: [String: [String]]
            private let phrases: [String: Phrase]
            private let vocab: [String: Int64]
            private let cls: Int64
            private let sep: Int64
            private let pad: Int64
            private let unknown: Int64
            private let homoStart: Int64
            private let homoEnd: Int64
            private let predict: Homographs

            init(directory: URL, predict: @escaping Homographs) throws {
                let entries: [String: [String]] = try Accentor.load("homodict", from: directory)
                guard entries.values.allSatisfy({ $0.count == 2 }) else { throw Failure.invalidAccentData }
                mapping = entries.mapValues { $0.sorted() }
                let phraseFile = directory.appendingPathComponent("phrases.json")
                phrases = FileManager.default.fileExists(atPath: phraseFile.path)
                    ? try Accentor.load("phrases", from: directory) : [:]
                let tokenizer: Vocabulary = try Accentor.load("tokenizer", from: directory)
                let vocab = tokenizer.vocab
                guard let cls = vocab["[CLS]"], let sep = vocab["[SEP]"], let pad = vocab["[PAD]"],
                      let unknown = vocab["[UNK]"], let homoStart = vocab["[HOMO]"], let homoEnd = vocab["[/HOMO]"] else {
                    throw Failure.invalidAccentData
                }
                self.vocab = vocab
                self.cls = cls
                self.sep = sep
                self.pad = pad
                self.unknown = unknown
                self.homoStart = homoStart
                self.homoEnd = homoEnd
                self.predict = predict
            }

            func readings(in text: String, words: [Word]) throws -> [Int: String] {
                var result = [Int: String]()
                var rows = [[Int64]]()
                var indices = [Int]()
                var starts = [Int64]()
                var ends = [Int64]()
                for (index, word) in words.enumerated() where !word.stressed && !word.text.contains("ё") {
                    let key = word.text
                    guard phrases[key] != nil || mapping[key] != nil else { continue }
                    let prefix = String(Self.clean(String(text[..<word.range.lowerBound]), start: true).suffix(150))
                    let suffix = String(Self.clean(String(text[word.range.upperBound...]), start: false).prefix(150))
                    if let phrase = phrases[key], let expected = Self.phraseReading(phrase, prefix: prefix, word: key, suffix: suffix) {
                        result[index] = expected
                        continue
                    }
                    guard mapping[key] != nil else { continue }
                    var row = [cls] + tokens(prefix)
                    starts.append(Int64(row.count))
                    row += [homoStart] + tokens(key)
                    ends.append(Int64(row.count))
                    row += [homoEnd] + tokens(suffix) + [sep]
                    rows.append(row)
                    indices.append(index)
                }
                guard !rows.isEmpty else { return result }
                // Limit the number of copies of the context given to BERT at once.
                for first in stride(from: 0, to: rows.count, by: 16) {
                    try Task.checkCancellation()
                    let end = min(first + 16, rows.count)
                    let batch = rows[first..<end]
                    let width = batch.map(\.count).max() ?? 0
                    let ids = batch.flatMap { $0 + Array(repeating: pad, count: width - $0.count) }
                    let logits = try predict(ids, width, Array(starts[first..<end]), Array(ends[first..<end]))
                    guard logits.count == batch.count, logits.allSatisfy(\.isFinite) else { throw Failure.invalidAccentOutput }
                    for (offset, logit) in logits.enumerated() {
                        let index = indices[first + offset]
                        result[index] = mapping[words[index].text]?[logit > 0 ? 1 : 0]
                    }
                }
                return result
            }

            private func tokens(_ text: String) -> [Int64] {
                Self.basicToken.fields(text).flatMap { wordPiece($0.field(0)) }
            }

            private func wordPiece(_ token: String) -> [Int64] {
                if let id = vocab[token] { return [id] }
                let letters = Array(token)
                guard letters.count <= 100 else { return [unknown] }
                var result = [Int64]()
                var start = 0
                while start < letters.count {
                    var end = letters.count
                    var tokenID: Int64?
                    let prefix = start == 0 ? "" : "##"
                    while end > start {
                        if let id = vocab[prefix + String(letters[start..<end])] {
                            tokenID = id
                            break
                        }
                        end -= 1
                    }
                    guard let tokenID else { return [unknown] }
                    result.append(tokenID)
                    start = end
                }
                return result
            }

            private static func clean(_ segment: String, start: Bool) -> String {
                var text = segment.replacing(#"[^а-яА-ЯёЁ\s.!?,\-]"#, with: "")
                text = text.replacing(#"-{2,}"#, with: " - ")
                text = text.replacing(#"([.!?,])\1+"#, with: "$1")
                text = text.replacing(#"\s+([.,!?])"#, with: "$1")
                text = text.replacing(#"([.,!?])(?=\S)"#, with: "$1 ")
                text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                if start {
                    text = String(text.drop(while: { " .,!?-".contains($0) }))
                    if let first = text.first { text = first.uppercased() + text.dropFirst() }
                } else if let last = text.last, !".!?".contains(last) {
                    text.append(".")
                }
                return text
            }

            private static func phraseReading(_ phrase: Phrase, prefix: String, word: String, suffix: String) -> String? {
                let names = phraseGroup.fields(phrase.pattern).map { $0.field(1) }
                let pattern = phraseGroup.transform(phrase.pattern) { _ in "(" }
                let marked = (prefix + " [HOMO] " + word + " [/HOMO] " + suffix).trimmingCharacters(in: .whitespaces)
                guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
                      regex.numberOfCaptureGroups == names.count,
                      let match = regex.firstMatch(in: marked, range: NSRange(marked.startIndex..., in: marked)),
                      let index = names.indices.first(where: { match.range(at: $0 + 1).location != NSNotFound }) else { return nil }
                let name = names[index]
                guard let stress = name.firstIndex(where: \.isUppercase) else { return nil }
                return name[..<stress] + "+" + name[stress...].lowercased()
            }
        }
    }
}
