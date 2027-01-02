import XCTest
@testable import Noikos

final class VoiceCaptureTests: XCTestCase {
    func testSilenceAndShortTransientDoNotCountAsSpeech() {
        var activity = VoiceCapture.VoiceActivity()
        for _ in 0..<20 {
            XCTAssertFalse(activity.append(rms: 0.003, duration: 0.1))
        }
        XCTAssertFalse(activity.append(rms: 0.4, duration: 0.05))
        for _ in 0..<10 {
            XCTAssertFalse(activity.append(rms: 0.002, duration: 0.1))
        }
        XCTAssertFalse(activity.hasSpeech)
    }

    func testAnnouncementCanUseSilenceButCannotShortenASpokenTurn() {
        var activity = VoiceCapture.VoiceActivity()
        _ = activity.append(rms: 0.002, duration: 0.45)
        XCTAssertFalse(activity.canPauseForAnnouncement)
        _ = activity.append(rms: 0.002, duration: 0.1)
        XCTAssertTrue(activity.canPauseForAnnouncement)

        _ = activity.append(rms: 0.03, duration: 0.1)
        XCTAssertFalse(activity.hasSpeech)
        XCTAssertFalse(activity.canPauseForAnnouncement)
        _ = activity.append(rms: 0.03, duration: 0.1)
        XCTAssertTrue(activity.hasSpeech)
        XCTAssertFalse(activity.append(rms: 0.002, duration: 0.6))
        XCTAssertFalse(activity.canPauseForAnnouncement)
    }

    func testShortPauseKeepsTurnOpenAndSpeechRestartsPauseTimer() {
        var activity = VoiceCapture.VoiceActivity()
        XCTAssertFalse(activity.append(rms: 0.02, duration: 0.1))
        XCTAssertFalse(activity.append(rms: 0.025, duration: 0.1))
        XCTAssertTrue(activity.hasSpeech)
        XCTAssertFalse(activity.append(rms: 0.002, duration: 0.7))
        XCTAssertFalse(activity.append(rms: 0.04, duration: 0.06))
        XCTAssertFalse(activity.append(rms: 0.002, duration: 0.8))
        XCTAssertTrue(activity.append(rms: 0.002, duration: 0.06))
    }

    func testLongTurnSurvivesBreathingPausesAndEndsAfterSpeechStops() {
        var activity = VoiceCapture.VoiceActivity()
        for chunk in 0..<900 {
            let rms: Float = chunk.isMultiple(of: 10) ? 0.002 : 0.02
            XCTAssertFalse(activity.append(rms: rms, duration: 0.05))
        }
        XCTAssertFalse(activity.append(rms: 0.002, duration: 1.1))
        XCTAssertFalse(activity.append(rms: 0.02, duration: 0.05))
        XCTAssertFalse(activity.append(rms: 0.002, duration: 1.5))
        XCTAssertTrue(activity.append(rms: 0.002, duration: 0.1))
    }

    func testSteadyLowBackgroundEndsTurnWithoutCuttingQuietSpeech() {
        var activity = VoiceCapture.VoiceActivity()
        for chunk in 0..<900 {
            let rms: Float = chunk.isMultiple(of: 3) ? 0.0105 : 0.0085
            XCTAssertFalse(activity.append(rms: rms, duration: 0.05))
            XCTAssertFalse(activity.backgroundPaused)
        }
        XCTAssertTrue(activity.hasSpeech)

        for chunk in 0..<30 {
            let rms: Float = chunk.isMultiple(of: 2) ? 0.009 : 0.0094
            XCTAssertFalse(activity.append(rms: rms, duration: 0.05))
            XCTAssertFalse(activity.backgroundPaused)
        }
        activity.resetBackgroundPause()
        XCTAssertFalse(activity.append(rms: 0.009, duration: 0.1))
        XCTAssertFalse(activity.backgroundPaused)
        XCTAssertFalse(activity.append(rms: 0.009, duration: 1.5))
        XCTAssertTrue(activity.backgroundPaused)
    }

    @MainActor
    func testTranscriptRequiresRecognizableCharacters() {
        XCTAssertEqual(VoiceCapture.cleanTranscript("  … !"), "")
        XCTAssertEqual(VoiceCapture.cleanTranscript("  Как дела? \n"), "Как дела?")
        XCTAssertEqual(VoiceCapture.cleanTranscript("  123 "), "123")
    }

    @MainActor
    func testTinyAudioQueueDeliversFullBatchAndFlushesTrailingSamples() async throws {
        let queue = VoiceCapture.TinyAudioQueue()
        try queue.append(Array(repeating: 1, count: 800))
        try queue.append(Array(repeating: 2, count: 800))
        try queue.append([3, 4])
        try queue.finish()

        var iterator = queue.stream.makeAsyncIterator()
        let batch = await iterator.next()
        let trailing = await iterator.next()
        let end = await iterator.next()
        XCTAssertEqual(batch, Array(repeating: 1, count: 800) + Array(repeating: 2, count: 800))
        XCTAssertEqual(trailing, [3, 4])
        XCTAssertNil(end)
    }

    @MainActor
    func testTinyAudioQueueFailsInsteadOfDroppingAudioWhenConsumerFallsBehind() throws {
        let queue = VoiceCapture.TinyAudioQueue()
        let batch = Array(repeating: Float(0), count: 1_600)
        for _ in 0..<20 {
            try queue.append(batch)
        }
        XCTAssertThrowsError(try queue.append(batch))
        queue.cancel()
    }

    @MainActor
    func testAutoWithoutLocalModelsFailsBeforeOpeningMicrophone() async {
        let capture = VoiceCapture()
        capture.onListening = { XCTFail("Automatic detection opened the microphone without its models") }
        do {
            _ = try await capture.listen(language: "auto", directory: nil, partial: { _ in
                XCTFail("Unavailable automatic detection published a partial result")
            }, level: { _ in
                XCTFail("Unavailable automatic detection published a level")
            })
            XCTFail("Automatic detection succeeded without its models")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Автоматическое определение языка недоступно"))
        }
    }

    @MainActor
    func testCancelledListenDoesNotOpenMicrophone() async {
        let task = Task {
            let capture = VoiceCapture()
            withUnsafeCurrentTask { $0?.cancel() }
            return try await capture.listen(language: "ru-RU", directory: nil, partial: { _ in
                XCTFail("Cancelled capture published a partial result")
            }, level: { _ in
                XCTFail("Cancelled capture published a level")
            })
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled capture returned a result")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }
}
