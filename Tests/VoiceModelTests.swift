import XCTest
@testable import Noikos

final class VoiceModelTests: XCTestCase {
    func testArchiveUnpacksFilesIntoModelDirectory() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("output")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        // A ustar archive containing model/keep.txt and model/drop.txt.
        let archive = try writeArchive(
            "QlpoOTFBWSZTWRi83+UAAJF7gMmAABBAAfcAEABmDt5ACCggAHISoj1BppoAZDTagVRRpPU0NGmQHqA/em4ueZBNIiEOKyVSWKrBCEiY2PDgoRRJDVchmvaY6S5L9WCqM1n3rZ2eCJULKZIRzWzHFBRSgpoajGB+LuSKcKEgMXm/yg==",
            in: directory
        )
        try VoiceModelArchive.extract(archive, to: output, rootName: "model")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.path).sorted(), ["drop.txt", "keep.txt"])
        XCTAssertEqual(try String(contentsOf: output.appendingPathComponent("keep.txt"), encoding: .utf8), "keep")
        XCTAssertEqual(try String(contentsOf: output.appendingPathComponent("drop.txt"), encoding: .utf8), "drop")
    }

    func testArchiveRejectsTraversalAndSymlinks() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let output = directory.appendingPathComponent("output")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let fixtures = [
            // A regular file with path model/../escaped.txt.
            "QlpoOTFBWSZTWfBVZdcAAHPdgMmAYAHlAAAEbgbeQAgIIABUMpNA0DanqZNNpMJJIeoaMgA0H1IkEIPawQiTUhaTjc6BDAxOe/MMnE7BC4EI/jcOcuRmrUqyd40Zg+1dp2/6QkgXF3JFOFCQ8FVl1w==",
            // A symlink model/link with target ../escaped.txt.
            "QlpoOTFBWSZTWV5n8oYAAHT7gMiAABBAAf2AEQAuL95AAAggAFQ0poA0GJoPSN6poJJQyA00AAB95rIJBVMhCIdxoKR70CGBiMNG3cJzCM2IGOhhHON9lQ63KzL1ebq5TJFv1NFo6CIgH4u5IpwoSC8z+UMA"
        ]
        for fixture in fixtures {
            let archive = try writeArchive(fixture, in: directory)
            XCTAssertThrowsError(try VoiceModelArchive.extract(archive, to: output, rootName: "model"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("escaped.txt").path))
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: output.path).isEmpty)
        }
    }

    func testArchiveVerificationChecksLengthAndDigest() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let archive = directory.appendingPathComponent("download")
        try Data("test".utf8).write(to: archive)
        let digest = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08"
        XCTAssertNoThrow(try VoiceModelArchive.verify(archive, bytes: 4, digest: digest))
        XCTAssertThrowsError(try VoiceModelArchive.verify(archive, bytes: 5, digest: digest))
        XCTAssertThrowsError(try VoiceModelArchive.verify(archive, bytes: 4, digest: String(repeating: "0", count: 64)))
    }

    @MainActor
    func testPiperRequiresPhonemeDataAndRemovalClearsIt() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let staged = directory.appendingPathComponent(".stage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: false)
        let store = VoiceModels(root: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
        let denis = try XCTUnwrap(VoiceModel.selected("piperDenis"))
        let irina = try XCTUnwrap(VoiceModel.selected("piperIrina"))
        XCTAssertNil(store.directory(denis))
        let installed = directory.appendingPathComponent(denis.rawValue)
        try FileManager.default.createDirectory(at: installed, withIntermediateDirectories: false)
        let data = Data([1])
        try data.write(to: installed.appendingPathComponent("ru_RU-denis-medium.onnx"))
        try data.write(to: installed.appendingPathComponent("tokens.txt"))
        XCTAssertNil(store.directory(denis))
        let phonemes = installed.appendingPathComponent("espeak-ng-data")
        try FileManager.default.createDirectory(at: phonemes.appendingPathComponent("lang/zle"),
                                                withIntermediateDirectories: true)
        for file in ["phondata", "phonindex", "phontab", "intonations", "ru_dict", "lang/zle/ru"] {
            try data.write(to: phonemes.appendingPathComponent(file))
        }
        XCTAssertEqual(store.directory(denis)?.path, installed.path)
        XCTAssertNil(store.directory(irina))

        store.remove(denis)
        XCTAssertNil(store.directory(denis))
        XCTAssertNil(store.error)
        store.remove(denis)
        XCTAssertNil(store.error)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func writeArchive(_ fixture: String, in directory: URL) throws -> URL {
        let archive = directory.appendingPathComponent("model.tar.bz2")
        try XCTUnwrap(Data(base64Encoded: fixture)).write(to: archive)
        return archive
    }
}
