import XCTest
@testable import Noikos

final class SileroTextTests: XCTestCase {
    func testAcousticSymbolIDsAndAccentNotation() throws {
        XCTAssertEqual(try SileroText.sequences("Приве\u{301}т, ёж!"), [
            [2, 26, 27, 19, 13, 4, 16, 29, 5, 46, 43, 17, 3, 1]
        ])
        XCTAssertEqual(try SileroText.sequences("л+ёд — лёд..."), [
            [2, 22, 4, 43, 15, 46, 44, 46, 22, 43, 15, 45, 1]
        ])
        XCTAssertThrowsError(try SileroText.sequences("✨ ― _ | ~"))
    }

    func testCardinalsDecimalsUnitsAbbreviationsAndEnglish() {
        let text = "США, Noikos 1.2.3, API и hello: 2 021 ₽; −2,04 кг и 11%."
        let normalized = SileroText.normalize(text) { $0 == "hello" ? "HH AH0 L OW1" : nil }
        XCTAssertEqual(normalized,
                       "сэ шэ а, н+ойкос один точка два точка три, эй пи ай и хал+оу: "
                       + "две тысячи двадцать один рубль; минус две целых четыре сотых килограмма и одиннадцать процентов.")
        XCTAssertEqual(SileroText.normalize("007, 25–27, 3 + 2 и 4 - 1."),
                       "ноль ноль семь, двадцать пять – двадцать семь, три плюс два и четыре минус один.")
        XCTAssertEqual(SileroText.normalize("[Swift](https://example.com), ФСБ и т. д."),
                       "свифт, эф эс бэ и так далее")
    }

    func testEnglishDictionaryUsesPrimaryPronunciation() throws {
        let dir = try makeData()
        let url = dir.appendingPathComponent("cmudict.dict")
        let data = """
        ;;; Fixture
        hello HH AH0 L OW1 # primary
        hello(2) HH EH0 L OW1
        WORLD  W ER1 L D
        """
        try Data(data.utf8).write(to: url)
        let dictionary = try SileroText.Pronunciations(contentsOf: url)
        XCTAssertEqual(dictionary.phones(for: "hello"), "HH AH0 L OW1")
        XCTAssertEqual(dictionary.phones(for: "world"), "W ER1 L D")
        XCTAssertNil(dictionary.phones(for: "unknown"))
        XCTAssertEqual(SileroText.normalize("Hello, world.", pronunciation: dictionary.phones(for:)), "хал+оу, у+эрлд.")
    }

    func testLongTextKeepsSentenceBoundariesAndBoundsInput() throws {
        let first = String(repeating: "мама ", count: 36) + "спит!"
        let second = String(repeating: "папа ", count: 36) + "поёт."
        XCTAssertEqual(try SileroText.sequences(first + " " + second), try SileroText.sequences(first) + SileroText.sequences(second))
        let long = try SileroText.sequences(String(repeating: "я", count: 841))
        XCTAssertEqual(long.count, 4)
        XCTAssertTrue(long.allSatisfy { $0.first == 2 && $0.last == 1 && $0.count <= 283 })
        XCTAssertEqual(long.joined().filter { $0 == 42 }.count, 841)
        let startsWithWhitespace = try SileroText.sequences(String(repeating: "я", count: 280) + " !а")
        XCTAssertEqual(startsWithWhitespace.count, 2)
    }

    func testNgramInputOrderAndRestoredYo() throws {
        let dir = try makeData(ngrams: ["UNK": 126521, "<": 0, "б": 1, "е": 2, "бе": 3, ">": 4, "<б": 5])
        var calls = 0
        let accentor = try SileroText.Accentor(directory: dir, ngram: { ids, offsets in
            calls += 1
            XCTAssertEqual(ids, [0, 1, 2, 4, 5, 3])
            XCTAssertEqual(offsets, [0])
            return ([3, 0], [0, 3])
        })
        XCTAssertEqual(try accentor.apply(to: "бе"), "б+ё")
        XCTAssertEqual(calls, 1)
    }

    func testExplicitStressAndYoAndUncertainPredictions() throws {
        let dir = try makeData(exceptions: ["черный": [1, 1]])
        let accentor = try SileroText.Accentor(directory: dir, ngram: { ids, offsets in
            XCTAssertEqual(ids, [126521, 126521])
            XCTAssertEqual(offsets, [0, 1])
            return ([0, 4, 0, 0, 0, 0], [0, 0, 4, 0, 0, 0])
        })
        XCTAssertEqual(try accentor.apply(to: "п+еред черный ёлка кто-то абракадабра"),
                       "п+еред ч+ёрный +ёлка кт+о-то абракадабра")
    }

    func testContextUsesWordPiecesAndBatchedHomographs() throws {
        let dir = try makeData(exceptions: ["дворе": [4, -1], "двери": [2, -1]])
        try write(["замок": ["зам+ок", "з+амок"]], named: "homodict", to: dir)
        try write(["vocab": ["[PAD]": 0, "[UNK]": 1, "[CLS]": 2, "[SEP]": 3, "[HOMO]": 4, "[/HOMO]": 5,
                              "Во": 6, "двор": 7, "##е": 8, "замок": 9, ",": 10, "а": 11, "на": 12,
                              "двери": 13, ".": 14]], named: "tokenizer", to: dir)
        let accentor = try SileroText.Accentor(directory: dir, ngram: { _, _ in
            XCTFail("Words resolved by context and the exception dictionary should not need the ngram model")
            return ([], [])
        }, homographs: { ids, width, starts, ends in
            XCTAssertEqual(width, 14)
            XCTAssertEqual(starts, [4, 9])
            XCTAssertEqual(ends, [6, 11])
            XCTAssertEqual(Array(ids.prefix(width)), [2, 6, 7, 8, 4, 9, 5, 10, 11, 12, 13, 9, 14] + [3])
            XCTAssertEqual(Array(ids.suffix(width)), [2, 6, 7, 8, 9, 10, 11, 12, 13, 4, 9, 5, 14] + [3])
            return [-3, 3]
        })
        XCTAssertEqual(try accentor.apply(to: "во дворе замок, а на двери замок."), "в+о двор+е з+амок, +а н+а дв+ери зам+ок.")
    }

    func testKnownPhraseUsesContextWithoutNeuralHomographs() throws {
        let dir = try makeData()
        try write([String: [String]](), named: "homodict", to: dir)
        try write(["vocab": ["[PAD]": 0, "[UNK]": 1, "[CLS]": 2, "[SEP]": 3, "[HOMO]": 4, "[/HOMO]": 5]],
                  named: "tokenizer", to: dir)
        try write(["все": ["pattern": #"(?P<всЁ>\[HOMO\] все \[/HOMO\] готово)"#]], named: "phrases", to: dir)
        let accentor = try SileroText.Accentor(directory: dir, ngram: { _, offsets in
            XCTAssertEqual(offsets, [0])
            return ([0, 3, 0], [3, 0])
        }, homographs: { _, _, _, _ in
            XCTFail("A matching phrase should avoid neural homograph inference")
            return []
        })
        XCTAssertEqual(try accentor.apply(to: "все готово"), "вс+ё гот+ово")
    }

    func testRejectsMalformedModelOutput() throws {
        let dir = try makeData()
        let accentor = try SileroText.Accentor(directory: dir, ngram: { _, _ in ([], []) })
        XCTAssertThrowsError(try SileroText.sequences("мама", accentor: accentor)) {
            guard case SileroText.Failure.invalidAccentOutput = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
    }

    private func makeData(ngrams: [String: Int] = ["UNK": 126521], exceptions: [String: [Int]] = [:]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        try write(ngrams, named: "ngrams", to: dir)
        try write(exceptions, named: "exceptions", to: dir)
        return dir
    }

    private func write<Value: Encodable>(_ value: Value, named name: String, to dir: URL) throws {
        try JSONEncoder().encode(value).write(to: dir.appendingPathComponent(name).appendingPathExtension("json"))
    }
}
