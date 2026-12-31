import Foundation

/// A voice is identified by the upstream model key, independently of catalogue availability.
struct PiperVoice: Hashable, Sendable {
    let key: String
    let locale: String
    let name: String
    let quality: String

    init?(_ key: String) {
        guard key.utf8.count <= 100,
              key.range(of: #"\A(ru_RU|en_US|en_GB)-[A-Za-z0-9][A-Za-z0-9_-]*-(x_low|low|medium|high)\z"#,
                        options: .regularExpression) != nil else { return nil }
        self.key = key
        locale = String(key.prefix(5))
        quality = String(key.split(separator: "-").last!)
        name = String(key.dropFirst(6).dropLast(quality.count + 1))
    }

    var language: String { locale == "ru_RU" ? "ru-RU" : "en-US" }
    var family: String { locale + "-" + name.lowercased() }
    var title: String {
        if locale == "ru_RU", let translated = ["denis": "Денис", "irina": "Ирина",
                                                "dmitri": "Дмитрий", "ruslan": "Руслан"][name] {
            return translated
        }
        return name.replacingOccurrences(of: "_", with: " ").capitalized
    }

    // Existing downloads and defaults from builds 65–66 keep their original keys.
    private static let legacy = ["piperDenis": "ru_RU-denis-medium", "piperIrina": "ru_RU-irina-medium"]
    var storageID: String { Self.legacy.first { $0.value == key }?.key ?? "piper." + key }
    init?(storageID: String) {
        if let key = Self.legacy[storageID] { self.init(key) }
        else if storageID.hasPrefix("piper.") { self.init(String(storageID.dropFirst(6))) }
        else { return nil }
    }

    struct Selection {
        let voice: PiperVoice
        let speaker: Int32

        init?(_ id: String) {
            let parts = id.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            guard let voice = PiperVoice(storageID: String(parts[0])),
                  let speaker = Int32(parts.count == 2 ? parts[1] : "0"), (0..<10_000).contains(speaker) else { return nil }
            self.voice = voice
            self.speaker = speaker
        }
    }

    var requiredData: [String] {
        ["phondata", "phonindex", "phontab", "intonations"] +
            (locale == "ru_RU" ? ["ru_dict", "lang/zle/ru"] : ["en_dict", "lang/gmw/en"])
    }

    struct Speaker: Identifiable, Equatable {
        let id: Int
        let name: String
    }

    private struct Config: Decodable {
        let num_speakers: Int?
        let speaker_id_map: [String: Int]?
        let inference: [String: Float]?
    }

    private func config(in directory: URL) -> Config? {
        let url = directory.appendingPathComponent(key + ".onnx.json")
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, size <= 4_194_304, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Config.self, from: data)
    }

    func inference(in directory: URL) -> (noise: Float, noiseW: Float, length: Float) {
        let parameters = config(in: directory)?.inference
        func value(_ key: String, _ range: ClosedRange<Float>, _ fallback: Float) -> Float {
            guard let value = parameters?[key], range.contains(value) else { return fallback }
            return value
        }
        return (value("noise_scale", 0...2, 0.667), value("noise_w", 0...2, 0.8), value("length_scale", 0.25...4, 1))
    }

    func speakers(in directory: URL) -> [Speaker] {
        guard let config = config(in: directory), let count = config.num_speakers,
              (2...10000).contains(count) else { return [] }
        let names = Dictionary(grouping: config.speaker_id_map ?? [:], by: { $0.value })
        return (0..<count).map { id in
            let label = names[id]?.map(\.key).sorted().first
            return Speaker(id: id, name: label.flatMap { $0.isEmpty ? nil : $0 } ?? "Диктор \(id + 1)")
        }
    }
}

struct PiperPackage: Equatable, Sendable {
    let voice: PiperVoice
    let bytes: Int64
    let sha256: String
    var filename: String { "vits-piper-" + voice.key + ".tar.bz2" }
    var url: URL {
        URL(string: "https://github.com/k2-fsa/sherpa-onnx/releases/download/tts-models/")!
            .appendingPathComponent(filename)
    }
}

enum PiperCatalog {
    private static let source = URL(string: "https://api.github.com/repos/k2-fsa/sherpa-onnx/releases/tags/tts-models")!
    private static let maximum = 5 * 1024 * 1024

    private struct Release: Codable {
        struct Asset: Codable {
            let name: String
            let size: Int64
            let digest: String?
        }
        let assets: [Asset]
    }

    // Only canonical full-precision packages with a published SHA-256 are offered.
    // URLs and paths are always constructed locally from validated keys.
    static func decode(_ data: Data) throws -> [PiperPackage] {
        guard data.count <= maximum else { throw URLError(.dataLengthExceedsMaximum) }
        let release = try JSONDecoder().decode(Release.self, from: data)
        let prefix = "vits-piper-", suffix = ".tar.bz2"
        var seen = Set<String>()
        let packages = release.assets.compactMap { item -> PiperPackage? in
            guard item.name.hasPrefix(prefix), item.name.hasSuffix(suffix),
                  (1...201_326_592).contains(item.size),
                  let digest = item.digest, digest.hasPrefix("sha256:"),
                  digest.utf8.count == 71, digest.dropFirst(7).utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  let voice = PiperVoice(String(item.name.dropFirst(prefix.count).dropLast(suffix.count))),
                  seen.insert(voice.key).inserted else { return nil }
            return PiperPackage(voice: voice, bytes: item.size, sha256: String(digest.dropFirst(7)))
        }
        guard !packages.isEmpty else { throw URLError(.cannotParseResponse) }
        return packages
    }

    static func snapshot(_ packages: [PiperPackage]) throws -> Data {
        try JSONEncoder().encode(Release(assets: packages.map {
            .init(name: $0.filename, size: $0.bytes, digest: "sha256:" + $0.sha256)
        }))
    }

    static func read(_ url: URL?) -> [PiperPackage]? {
        guard let url, let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return try? decode(data)
    }

    static let bundled = read(Bundle.main.url(forResource: "PiperCatalog", withExtension: "json")) ?? []

    static func fetch(session: URLSession) async throws -> [PiperPackage] {
        var request = URLRequest(url: source, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 18)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Noikos-iOS", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        try Task.checkCancellation()
        return try decode(data)
    }

    static func visible(_ packages: [PiperPackage], language: String, installed: [PiperVoice]) -> [PiperVoice] {
        let local = installed.filter { $0.language == language }
        let existing = Set(local.map(\.family))
        let priority = ["medium": 0, "high": 1, "low": 2, "x_low": 3]
        let candidates = packages.map(\.voice).filter { $0.language == language && !existing.contains($0.family) }
        let choices = Dictionary(grouping: candidates, by: \.family).values.compactMap {
            $0.min { priority[$0.quality, default: 4] < priority[$1.quality, default: 4] }
        }
        return (local + choices).sorted { ($0.title, $0.key) < ($1.title, $1.key) }
    }
}
