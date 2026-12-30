import CryptoKit
import Foundation

enum DownloadTests {
    // Opt in explicitly. This only requests Hub metadata, never model weights.
    static func liveCatalog() async throws {
        guard let featured = ModelFile.featured.first(where: { $0.family == .lfm3 && $0.isPriority }) else {
            throw NoikosError("В списке нет рекомендуемой LFM.")
        }
        let repositories = try await StudioCatalog.search("LiquidAI LFM3")
        let files = try await HuggingFace.files(featured.repo)
        guard repositories.contains(featured.repo), files.contains(where: { $0.id == featured.id && $0.size == featured.size }) else {
            throw NoikosError("Проверьте ссылку и отпечаток рекомендуемой LFM.")
        }
        print("PASS Hugging Face", repositories.count, "repositories,", files.count, "files in", featured.repo)
    }

    @MainActor static func run() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DownloadFixture.self]
        try await catalog(configuration)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try await resume(in: root.appendingPathComponent("resume"), configuration: configuration)
        try await resumeRenamed(in: root.appendingPathComponent("renamed"), configuration: configuration)
        try await discard(in: root.appendingPathComponent("discard"), configuration: configuration)
        try await verify(in: root.appendingPathComponent("verify"), configuration: configuration)
    }

    private static func catalog(_ configuration: URLSessionConfiguration) async throws {
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let repositories = try await StudioCatalog.search("LiquidAI LFM3", session: session)
        let files = try await HuggingFace.files(DownloadFixture.featured.repo, session: session)
        guard repositories.contains(DownloadFixture.featured.repo), files == [DownloadFixture.featured],
              StudioCatalog.isAdapter("a/LFM3-finetune-LoRA-GGUF"),
              !StudioCatalog.isAdapter("lora/LFM3-GGUF"),
              !StudioCatalog.isAdapter("a/LFM3-LoRA-merged-GGUF"),
              ModelFile.featured.contains(where: { $0.isLiteRT && $0.isPriority }) else {
            throw NoikosError("Studio не переиспользует рекомендуемые модели и поиск Hugging Face.")
        }
    }

    @MainActor private static func resume(in root: URL, configuration: URLSessionConfiguration) async throws {
        let model = fixture("resume.gguf", data: DownloadFixture.gguf,
                            projector: ModelProjector(file: "mmproj.gguf", size: 12, sha256: String(repeating: "1", count: 64)))
        let downloads = StudioDownloads(root: root, configuration: configuration)
        var saved: URL?
        downloads.download(model) { saved = $0 }
        try await wait { downloads.progress > 0 }
        downloads.pause()
        try await wait { downloads.current == nil }
        guard saved == nil, downloads.paused.first?.bytes == Int64(DownloadFixture.prefixLength),
              downloads.paused.first?.model.projector == nil else {
            throw NoikosError("Пауза не сохранила частично загруженные веса.")
        }

        let reopened = StudioDownloads(root: root, configuration: configuration)
        guard let paused = reopened.paused.first else { throw NoikosError("Пауза не восстановилась при открытии.") }
        reopened.download(paused.model) { saved = $0 }
        try await wait { reopened.current == nil }
        guard let saved, reopened.paused.isEmpty, reopened.localFile(model) == saved,
              saved.lastPathComponent == model.sha256 + ".gguf",
              try Data(contentsOf: saved) == DownloadFixture.gguf else {
            throw NoikosError("Не удалось продолжить загрузку и установить GGUF без проектора.")
        }
    }

    @MainActor private static func resumeRenamed(in root: URL, configuration: URLSessionConfiguration) async throws {
        let model = fixture(DownloadFixture.oldWeights, data: DownloadFixture.gguf)
        let staging = ModelDownloadStaging(root: root.appendingPathComponent("Downloads"),
                                           modelDirectory: root.appendingPathComponent("Models"), removesOrphans: false)
        try staging.prepare(model)
        let part = staging.partialURL(for: model, sha256: model.sha256)
        try DownloadFixture.gguf.prefix(DownloadFixture.prefixLength).write(to: part)

        let reopened = StudioDownloads(root: root, configuration: configuration)
        guard let paused = reopened.paused.first, paused.model == model,
              paused.bytes == Int64(DownloadFixture.prefixLength) else {
            throw NoikosError("Studio не восстановила часть весов перед сменой имени файла.")
        }
        var saved: URL?
        reopened.download(paused.model) { saved = $0 }
        try await wait { reopened.current == nil }
        guard let saved, reopened.paused.isEmpty, reopened.localFile(model) == saved,
              try Data(contentsOf: saved) == DownloadFixture.gguf else {
            throw NoikosError(reopened.error ?? "Studio не докачала веса по новому пути.")
        }
    }

    @MainActor private static func discard(in root: URL, configuration: URLSessionConfiguration) async throws {
        let model = fixture("resume.gguf", data: DownloadFixture.gguf)
        let downloads = StudioDownloads(root: root, configuration: configuration)
        var completed = false
        downloads.download(model) { _ in completed = true }
        try await wait { downloads.progress > 0 }
        downloads.cancel()
        try await wait { downloads.current == nil }
        guard !completed, downloads.paused.isEmpty, downloads.localFile(model) == nil else {
            throw NoikosError("Отмена оставила файл модели или загрузку на паузе.")
        }

        downloads.download(model) { _ in completed = true }
        try await wait { downloads.progress > 0 }
        downloads.pause()
        try await wait { downloads.current == nil }
        guard let paused = downloads.paused.first else { throw NoikosError("Загрузка не появилась в очереди на паузе.") }
        let folder = root.appendingPathComponent("Downloads").appendingPathComponent(model.id)
        let unrelated = folder.appendingPathComponent("100")
        try Data([1]).write(to: unrelated)
        downloads.discard(paused)
        guard !completed, downloads.paused.isEmpty, try Data(contentsOf: unrelated) == Data([1]) else {
            throw NoikosError("Удаление отложенной загрузки затронуло посторонний файл.")
        }
    }

    @MainActor private static func verify(in root: URL, configuration: URLSessionConfiguration) async throws {
        let liteRT = fixture("test.litertlm", data: DownloadFixture.liteRT)
        let corrupt = fixture("corrupt.gguf", data: DownloadFixture.gguf,
                              hash: String(repeating: "a", count: 64))
        let downloads = StudioDownloads(root: root, configuration: configuration)
        var saved: URL?
        downloads.download(corrupt) { saved = $0 }
        try await wait { downloads.current == nil }
        guard saved == nil, downloads.error != nil, downloads.localFile(corrupt) == nil, downloads.paused.isEmpty else {
            throw NoikosError("Неверная контрольная сумма не остановила публикацию весов.")
        }

        downloads.download(liteRT) { saved = $0 }
        try await wait { downloads.current == nil }
        guard let existing = saved, existing.pathExtension == "litertlm",
              try Data(contentsOf: existing) == DownloadFixture.liteRT else {
            throw NoikosError("Не удалось проверить и установить файл LiteRT.")
        }

        var unrelated = DownloadFixture.liteRT
        unrelated[unrelated.count - 1] = 1
        try unrelated.write(to: existing)
        saved = nil
        downloads.download(liteRT) { saved = $0 }
        try await wait { downloads.current == nil }
        guard saved == nil, downloads.error != nil, try Data(contentsOf: existing) == unrelated else {
            throw NoikosError("Загрузка перезаписала файл по занятому адресу.")
        }
    }

    private static func fixture(_ filename: String, data: Data, hash: String? = nil,
                                projector: ModelProjector? = nil) -> ModelFile {
        let digest = hash ?? SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return ModelFile(title: filename, repo: DownloadFixture.repository, file: filename, size: Int64(data.count),
                         sha256: digest, family: .lfm3, projector: projector)
    }

    @MainActor private static func wait(_ complete: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !complete() {
            guard ContinuousClock.now < deadline else {
                throw NoikosError("Истекло время проверки загрузки Studio.")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

private final class DownloadFixture: URLProtocol, @unchecked Sendable {
    static let featured = ModelFile.featured.first { $0.family == .lfm3 && $0.projector == nil }!
    static let gguf = Data("GGUF".utf8) + Data(repeating: 0, count: 65_536)
    static let liteRT = Data("LITERTLM".utf8) + Data(repeating: 0, count: 32)
    static let prefixLength = 64_000
    static let repository = "x_01/x_02"
    static let oldWeights = "old-weights.gguf"
    static let newWeights = "weights.gguf"

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        if url.path == "/api/models" {
            let repositories = [["id": Self.featured.repo]]
            if let data = try? JSONSerialization.data(withJSONObject: repositories) { send(data, url: url) }
            return
        }
        if url.path == "/api/models/" + Self.featured.repo + "/revision/main", url.query == "blobs=true" {
            let model = Self.featured
            let entries: [[String: Any]] = [model.file, "x-adapter.gguf", "x-00001-of-00002.gguf"].map {
                ["rfilename": $0, "lfs": ["size": model.size, "sha256": model.sha256]]
            }
            if let data = try? JSONSerialization.data(withJSONObject: ["siblings": entries]) { send(data, url: url) }
            return
        }
        if url.path == "/api/models/" + Self.repository + "/revision/main", url.query == "blobs=true" {
            let digest = SHA256.hash(data: Self.gguf).map { String(format: "%02x", $0) }.joined()
            let entries: [[String: Any]] = [["rfilename": "versions/" + Self.newWeights,
                                              "lfs": ["size": Self.gguf.count, "sha256": digest]]]
            if let data = try? JSONSerialization.data(withJSONObject: ["siblings": entries]) { send(data, url: url) }
            return
        }
        switch url.lastPathComponent {
        case "test.litertlm": send(Self.liteRT, url: url)
        case "corrupt.gguf": send(Self.gguf, url: url)
        case "resume.gguf":
            let range = request.value(forHTTPHeaderField: "Range")
            if range == nil {
                send(Self.gguf, url: url, hold: true)
            } else if range == "bytes=\(Self.prefixLength)-" {
                send(Self.gguf, url: url, offset: Self.prefixLength)
            } else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            }
        case Self.oldWeights, Self.newWeights:
            guard request.value(forHTTPHeaderField: "Range") == "bytes=\(Self.prefixLength)-" else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            let base = "/\(Self.repository)/resolve/main/"
            if url.path == base + Self.oldWeights { send(Data(), url: url, status: 404) }
            else if url.path == base + "versions/" + Self.newWeights { send(Self.gguf, url: url, offset: Self.prefixLength) }
            else { client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL)) }
        default: client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
        }
    }

    private func send(_ data: Data, url: URL, offset: Int = 0, hold: Bool = false, status: Int? = nil) {
        var headers = ["Content-Length": String(data.count - offset), "Content-Encoding": "identity"]
        if offset > 0 { headers["Content-Range"] = "bytes \(offset)-\(data.count - 1)/\(data.count)" }
        guard let response = HTTPURLResponse(url: url, statusCode: status ?? (offset > 0 ? 206 : 200),
                                             httpVersion: nil, headerFields: headers) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: hold ? data.prefix(Self.prefixLength) : data.dropFirst(offset))
        if !hold { client?.urlProtocolDidFinishLoading(self) }
    }
}
