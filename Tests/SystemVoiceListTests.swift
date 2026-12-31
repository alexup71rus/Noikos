import AVFoundation
import XCTest
@testable import Noikos

final class SystemVoiceListTests: XCTestCase {
    private func candidate(
        _ id: String, _ name: String, language: String = "ru-RU",
        quality: AVSpeechSynthesisVoiceQuality = .default, isNovelty: Bool = false
    ) -> SystemVoiceList.Candidate {
        .init(id: id, name: name, language: language, quality: quality, isNovelty: isNovelty)
    }

    func testRealDefaultRepresentsTheDuplicateCompactVoices() {
        let voices = [candidate("a", "Милена"), candidate("default", "Милена"), candidate("other", "Юрий")]
        let list = SystemVoiceList(language: "ru-RU", selection: "", candidates: voices, defaultID: "default")

        XCTAssertEqual(Set(list.voices.map(\.id)), ["default", "other"])
        XCTAssertEqual(list.selected, .init(id: "default", name: "Милена"))
    }

    func testSavedDuplicateIdentifierIsKept() {
        let voices = [candidate("saved", "Милена"), candidate("default", "Милена")]
        let list = SystemVoiceList(language: "ru-RU", selection: "saved", candidates: voices, defaultID: "default")

        XCTAssertEqual(list.voices, [.init(id: "saved", name: "Милена")])
        XCTAssertEqual(list.selected, list.voices.first)
    }

    func testKeepsQualityVariantsWithinTheRequestedLanguage() {
        let voices = [candidate("compact", "Samantha", language: "en-US"),
                      candidate("hd", "Samantha", language: "en-US", quality: .enhanced),
                      candidate("premium", "Samantha", language: "en-US", quality: .premium),
                      candidate("british", "Samantha", language: "en-GB"),
                      candidate("novelty", "Samantha", language: "en-US", isNovelty: true)]
        let list = SystemVoiceList(language: "en-US", selection: "hd", candidates: voices, defaultID: "compact")

        XCTAssertEqual(Set(list.voices.map(\.name)), ["Samantha", "Samantha · HD", "Samantha · Premium"])
        XCTAssertEqual(list.selected, .init(id: "hd", name: "Samantha · HD"))
        let british = SystemVoiceList(language: "en-GB", selection: "hd", candidates: voices, defaultID: "british")
        XCTAssertEqual(british.voices, [.init(id: "british", name: "Samantha")])
    }

    func testFallsBackWhenSystemVoiceOrSavedIdentifierIsUnavailable() {
        let voices = [candidate("foreign", "Samantha", language: "en-US"),
                      candidate("z", "Милена"), candidate("a", "Милена")]
        let list = SystemVoiceList(language: "ru-RU", selection: "missing", candidates: voices, defaultID: "foreign")

        XCTAssertEqual(list.voices, [.init(id: "a", name: "Милена")])
        XCTAssertEqual(list.selected, list.voices.first)
    }

    func testEmptySnapshotHasNoSelection() {
        let list = SystemVoiceList(language: "ru-RU", selection: "saved", candidates: [], defaultID: nil)

        XCTAssertTrue(list.voices.isEmpty)
        XCTAssertNil(list.selected)
    }
}
