import Combine
import CryptoKit
import Foundation
import ZIPFoundation

enum SileroSpeaker: String, CaseIterable, Identifiable {
    case baya, eugene, xenia, kseniya, aidar

    var id: String { "silero." + rawValue }

    var name: String {
        switch self {
        case .baya: "Байя"
        case .eugene: "Евгений"
        case .xenia: "Ксения"
        case .kseniya: "Ксения (второй голос)"
        case .aidar: "Айдар"
        }
    }

    // The exported model uses different IDs from the desktop UI.
    var modelID: Int64 {
        switch self {
        case .aidar: 0
        case .baya: 1
        case .kseniya: 2
        case .eugene: 3
        case .xenia: 4
        }
    }

    static func selected(_ id: String) -> Self? { allCases.first { $0.id == id } }
}

private struct VoiceAsset: Sendable {
    let name: String
    let bytes: Int64
    let digest: String
    let url: URL

    var isDictionary: Bool { name.hasSuffix(".json") || name.hasSuffix(".dict") }

    static func dictionary(_ name: String, _ bytes: Int64, _ digest: String) -> Self {
        let root = "https://raw.githubusercontent.com/some1-in-here/silero-tts-onnx/5449bae2b4afe742185ad39f9d817c3565f6232d/silero_onnx/data/"
        return Self(name: name, bytes: bytes, digest: digest, url: URL(string: root + name)!)
    }
}

enum VoiceModel: Identifiable, Hashable, Sendable {
    case silero
    case piper(PiperVoice)

    var id: String { rawValue }
    var rawValue: String {
        switch self {
        case .silero: "silero"
        case .piper(let voice): voice.storageID
        }
    }

    var title: String {
        switch self {
        case .silero: "Silero v5"
        case .piper(let voice): voice.title
        }
    }

    var language: String {
        switch self {
        case .silero: "ru-RU"
        case .piper(let voice): voice.language
        }
    }

    static func selected(_ id: String) -> Self? {
        if id == "silero" || SileroSpeaker.selected(id) != nil { return .silero }
        guard let selection = PiperVoice.Selection(id) else { return nil }
        return .piper(selection.voice)
    }

    fileprivate static let sileroAssets: [VoiceAsset] = {
        let release = "https://github.com/some1-in-here/silero-tts-onnx/releases/download/v0.10.0/"
        return [
            .dictionary("ngrams.json", 2368145, "c61269800cc36d69264e7a5c6fb9dacea1e96a7125284aa266731227ff0907ba"),
            .dictionary("exceptions.json", 637751, "d69c828f741e82d18ee373d2f32adcef20a3d4fe2e1af06eb51b8f2d5fe46b6b"),
            .dictionary("homodict.json", 124296, "9d4a517689c091530782d1927b5e7e43932df67433018f8834ff0cb89ad357b9"),
            .dictionary("tokenizer.json", 1908270, "a6be3b673b38688c215a4edcca33518f6c8b472623fc3d76ec8b822823203f76"),
            .dictionary("phrases.json", 2394832, "6379869d65e6c3ef7c32f40a68cd8bf25d014c3245b0847c5bf11b42e6fbb3be"),
            VoiceAsset(name: "cmudict.dict", bytes: 3618488,
                       digest: "81917843c7f44ce2b094ac63873c2c7a4cf802040792c455ba3ca406891c3d22",
                       url: URL(string: "https://raw.githubusercontent.com/cmusphinx/cmudict/74790861f652b15e4ac49015a90074ad62a27690/cmudict.dict")!),
            VoiceAsset(name: "silero.zip", bytes: 162702833,
                       digest: "dd4fc7ff6798dd7bd2050a5ceb7d0eb51935fd3de797e0d482199ee2f91d5ad0",
                       url: URL(string: release + "silero-v5_ru-onnx-48000.zip")!)
        ]
    }()

    private static let graphSizes: [String: UInt64] = [
        "acoustic_v5_ru.onnx": 31_429_431, "istft_48k.onnx": 92_206_232, "vocoder_v5_ru.onnx": 58_294_380,
        "ngram_core.onnx": 8_248_515, "silero_stress.onnx": 117_110_329
    ]

    fileprivate func unpack(_ file: URL, to directory: URL) throws {
        if case .piper(let voice) = self {
            try VoiceModelArchive.extract(file, to: directory, rootName: "vits-piper-" + voice.key)
            return
        }
        let zip = try Archive(url: file, accessMode: .read)
        // The entire archive was verified first. Write only known, flat filenames.
        for name in Array(Self.graphSizes.keys) + ["SOURCE.json", "MODEL-LICENSE.txt", "ATTRIBUTION.md", "bundle-v5_ru.json"] {
            try Task.checkCancellation()
            guard let entry = zip[name], entry.type == .file,
                  Self.graphSizes[name].map({ $0 == entry.uncompressedSize }) ?? (entry.uncompressedSize <= 32_768)
            else { throw VoiceModelError.archive }
            let target = directory.appendingPathComponent(name)
            guard FileManager.default.createFile(atPath: target.path, contents: nil) else { throw VoiceModelError.archive }
            let output = try FileHandle(forWritingTo: target)
            defer { try? output.close() }
            let crc = try zip.extract(entry, bufferSize: 256 * 1024) { bytes in
                try Task.checkCancellation()
                try output.write(contentsOf: bytes)
            }
            guard crc == entry.checksum else { throw VoiceModelError.checksum }
        }
    }

    fileprivate func isInstalled(at directory: URL) -> Bool {
        func folder(_ url: URL) -> Bool {
            let info = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            return info?.isDirectory == true && info?.isSymbolicLink == false
        }
        func valid(_ name: String, size: UInt64? = nil) -> Bool {
            let url = directory.appendingPathComponent(name)
            guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  info.isRegularFile == true, info.isSymbolicLink == false, let actual = info.fileSize else { return false }
            return size.map { $0 == UInt64(actual) } ?? (actual > 0)
        }
        guard folder(directory) else { return false }
        if case .piper(let voice) = self {
            let required = [voice.key + ".onnx", "tokens.txt"] + voice.requiredData.map { "espeak-ng-data/" + $0 }
            return folder(directory.appendingPathComponent("espeak-ng-data")) && required.allSatisfy { valid($0) }
        }
        return Self.graphSizes.allSatisfy { valid($0.key, size: $0.value) }
            && Self.sileroAssets.filter { $0.isDictionary }.allSatisfy { valid($0.name, size: UInt64($0.bytes)) }
    }
}

@MainActor
final class VoiceModels: ObservableObject {
    static let shared = VoiceModels(root: URL.applicationSupportDirectory.appendingPathComponent("VoiceModels", isDirectory: true))

    @Published private(set) var progress: [VoiceModel: Double] = [:]
    @Published private(set) var catalog: [PiperPackage]
    @Published private(set) var installed = Set<VoiceModel>()
    @Published var error: String?
    private var refreshing = false
    private var lastRefresh: Date?
    private let cache: URL

    private struct Download {
        let id: UUID
        let task: Task<Void, Never>
    }

    private let root: URL
    private var downloads: [VoiceModel: Download] = [:]

    init(root: URL) {
        self.root = root
        cache = root.appendingPathComponent("catalog.json")
        let cached = PiperCatalog.read(cache)
        catalog = cached ?? PiperCatalog.bundled
        if cached != nil { lastRefresh = try? cache.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
        // A killed process may leave an unpublished staging directory.
        let entries = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for entry in entries {
            if let model = VoiceModel.selected(entry.lastPathComponent), model.id == entry.lastPathComponent,
               model.isInstalled(at: entry) { installed.insert(model) }
            guard entry.lastPathComponent.hasPrefix(".stage-") else { continue }
            guard UUID(uuidString: String(entry.lastPathComponent.dropFirst(".stage-".count))) != nil else { continue }
            try? FileManager.default.removeItem(at: entry)
        }
    }

    func refreshCatalog(force: Bool = false, session: URLSession = .shared) async {
        guard !refreshing, force || lastRefresh.map({ Date().timeIntervalSince($0) > 86400 }) ?? true else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            let packages = try await PiperCatalog.fetch(session: session)
            catalog = packages
            lastRefresh = Date()
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try PiperCatalog.snapshot(packages).write(to: cache, options: .atomic)
        } catch {
            if force && !Task.isCancelled { self.error = "Не удалось обновить список Piper." }
        }
    }

    func piperVoices(language: String) -> [PiperVoice] {
        let local = installed.union(progress.keys).compactMap { model -> PiperVoice? in
            if case .piper(let voice) = model { return voice }
            return nil
        }
        return PiperCatalog.visible(catalog, language: language, installed: local)
    }

    private func assets(for model: VoiceModel) -> [VoiceAsset] {
        switch model {
        case .silero: return VoiceModel.sileroAssets
        case .piper(let voice):
            guard let item = catalog.first(where: { $0.voice == voice }) else { return [] }
            return [VoiceAsset(name: item.filename, bytes: item.bytes, digest: item.sha256, url: item.url)]
        }
    }

    func bytes(_ model: VoiceModel) -> Int64 {
        assets(for: model).reduce(0) { $0 + $1.bytes }
    }

    func directory(_ model: VoiceModel) -> URL? {
        let directory = destination(for: model)
        return model.isInstalled(at: directory) ? directory : nil
    }

    func download(_ model: VoiceModel) {
        guard downloads[model] == nil, directory(model) == nil else { return }
        let assets = assets(for: model)
        guard !assets.isEmpty else { error = "Модели нет в каталоге Piper."; return }
        let total = Double(bytes(model))
        let id = UUID()
        let root = self.root
        let stage = root.appendingPathComponent(".stage-\(id.uuidString)", isDirectory: true)
        error = nil
        progress[model] = 0
        let task = Task.detached(priority: .utility) { [weak self] in
            defer { try? FileManager.default.removeItem(at: stage) }
            do {
                try Task.checkCancellation()
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                var support = root
                var options = URLResourceValues()
                options.isExcludedFromBackup = true
                try support.setResourceValues(options)
                try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)

                let unpacked = stage.appendingPathComponent("model", isDirectory: true)
                try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: false)
                var completed: Int64 = 0
                for asset in assets {
                    let isDictionary = asset.isDictionary
                    let file = (isDictionary ? unpacked : stage).appendingPathComponent(asset.name)
                    let base = Double(completed)
                    try await VoiceModelDownload.fetch(asset, to: file) { [weak self] fraction in
                        let progress = (base + fraction * Double(asset.bytes)) / total
                        Task { @MainActor in
                            guard let self, self.downloads[model]?.id == id,
                                  progress > (self.progress[model] ?? 0) else { return }
                            self.progress[model] = progress
                        }
                    }
                    try VoiceModelArchive.verify(file, bytes: asset.bytes, digest: asset.digest)
                    if !isDictionary { try model.unpack(file, to: unpacked) }
                    completed += asset.bytes
                }
                guard model.isInstalled(at: unpacked) else { throw VoiceModelError.missingFiles }
                try Task.checkCancellation()
                try await self?.publish(unpacked, model: model, id: id)
            } catch {
                guard !Task.isCancelled else { return }
                await self?.failed(error.localizedDescription, model: model, id: id)
            }
        }
        downloads[model] = Download(id: id, task: task)
    }

    func cancel(_ model: VoiceModel) {
        downloads.removeValue(forKey: model)?.task.cancel()
        progress.removeValue(forKey: model)
    }

    func remove(_ model: VoiceModel) {
        cancel(model)
        do {
            try removeIfPresent(destination(for: model))
            installed.remove(model)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func destination(for model: VoiceModel) -> URL {
        root.appendingPathComponent(model.rawValue, isDirectory: true)
    }

    private func publish(_ stage: URL, model: VoiceModel, id: UUID) throws {
        guard downloads[model]?.id == id else { return }
        let destination = destination(for: model)
        // Move within Application Support so only complete model directories become visible.
        try removeIfPresent(destination)
        try FileManager.default.moveItem(at: stage, to: destination)
        installed.insert(model)
        downloads.removeValue(forKey: model)
        progress.removeValue(forKey: model)
    }

    private func failed(_ description: String, model: VoiceModel, id: UUID) {
        guard downloads[model]?.id == id else { return }
        downloads.removeValue(forKey: model)
        progress.removeValue(forKey: model)
        error = "\(model.title) — \(description)"
    }

    private func removeIfPresent(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            // Removing an absent model has already reached the requested state.
        }
    }
}

private final class VoiceModelDownload: NSObject, URLSessionDownloadDelegate {
    private let total: Int64
    private let destination: URL
    private let update: @Sendable (Double) -> Void
    private let completion: AsyncThrowingStream<Void, Error>.Continuation

    private init(total: Int64, destination: URL, update: @escaping @Sendable (Double) -> Void,
                 completion: AsyncThrowingStream<Void, Error>.Continuation) {
        self.total = total
        self.destination = destination
        self.update = update
        self.completion = completion
    }

    static func fetch(_ asset: VoiceAsset, to destination: URL,
                      update: @escaping @Sendable (Double) -> Void) async throws {
        try Task.checkCancellation()
        let (stream, completion) = AsyncThrowingStream<Void, Error>.makeStream()
        let delegate = VoiceModelDownload(total: asset.bytes, destination: destination,
                                          update: update, completion: completion)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: asset.url)
        try await withTaskCancellationHandler {
            task.resume()
            var iterator = stream.makeAsyncIterator()
            guard try await iterator.next() != nil else { throw CancellationError() }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesWritten <= total else {
            completion.finish(throwing: VoiceModelError.length)
            downloadTask.cancel()
            return
        }
        let percent = max(1, total / 100)
        guard totalBytesWritten / percent > (totalBytesWritten - bytesWritten) / percent else { return }
        // Leave the final percent for verification and extraction.
        update(Double(totalBytesWritten) / Double(total) * 0.99)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        do {
            guard let response = downloadTask.response as? HTTPURLResponse, response.statusCode == 200 else {
                throw VoiceModelError.response
            }
            // URLSession releases this file when the delegate callback returns.
            try FileManager.default.moveItem(at: location, to: destination)
            completion.yield(())
            completion.finish()
        } catch {
            completion.finish(throwing: error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        completion.finish(throwing: error)
    }
}

private enum VoiceModelError: LocalizedError {
    case response, length, checksum, archive, missingFiles

    var errorDescription: String? {
        switch self {
        case .response: "Сервер не вернул архив модели."
        case .length: "Размер скачанного архива не совпал."
        case .checksum: "Контрольная сумма архива не совпала."
        case .archive: "Не удалось распаковать архив модели."
        case .missingFiles: "В архиве отсутствуют файлы модели."
        }
    }
}

enum VoiceModelArchive {
    private static let blockSize = 512
    private static let chunkSize = 1_048_576
    private static let unpackedLimit = 224 * chunkSize

    static func verify(_ archive: URL, bytes: Int64, digest: String) throws {
        let file = try FileHandle(forReadingFrom: archive)
        defer { try? file.close() }
        var hash = SHA256()
        var size: Int64 = 0
        while let chunk = try file.read(upToCount: chunkSize), !chunk.isEmpty {
            try Task.checkCancellation()
            size += Int64(chunk.count)
            guard size <= bytes else { throw VoiceModelError.length }
            hash.update(data: chunk)
        }
        guard size == bytes else { throw VoiceModelError.length }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == digest else {
            throw VoiceModelError.checksum
        }
    }

    // The destination is a new, private staging directory owned by this extraction.
    static func extract(_ archive: URL, to directory: URL, rootName: String) throws {
        guard let stream = archive.withUnsafeFileSystemRepresentation({ path in
            path.flatMap { NoikosVoiceArchiveOpen($0) }
        }) else { throw VoiceModelError.archive }
        defer { NoikosVoiceArchiveClose(stream) }
        let files = FileManager.default
        var entries: Set<String> = []
        var totalSize = 0

        while true {
            let header = try read(stream, count: blockSize)
            if header.allSatisfy({ $0 == 0 }) {
                try verifyEnd(stream)
                return
            }
            let entry = try Entry(header: header)
            guard entry.path.first == rootName, entry.isDirectory || entry.path.count > 1 else {
                throw VoiceModelError.archive
            }
            let path = entry.path.dropFirst().joined(separator: "/")
            guard entries.insert(path).inserted, entries.count <= 4_096,
                  entry.size <= unpackedLimit - totalSize else { throw VoiceModelError.archive }
            totalSize += entry.size

            if path.isEmpty { continue }
            let destination = directory.appendingPathComponent(path, isDirectory: entry.isDirectory)
            if entry.isDirectory {
                try files.createDirectory(at: destination, withIntermediateDirectories: true)
            } else {
                try extractFile(stream, size: entry.size, to: destination)
            }
        }
    }

    private static func extractFile(_ stream: OpaquePointer, size: Int, to destination: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard !files.fileExists(atPath: destination.path),
              files.createFile(atPath: destination.path, contents: nil) else {
            throw VoiceModelError.archive
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var remaining = size
        while remaining > 0 {
            let chunk = try read(stream, count: min(remaining, chunkSize))
            try output.write(contentsOf: chunk)
            remaining -= chunk.count
        }
        let padding = (blockSize - size % blockSize) % blockSize
        if padding > 0 { _ = try read(stream, count: padding) }
    }

    private static func verifyEnd(_ stream: OpaquePointer) throws {
        let trailer = try read(stream, count: blockSize)
        guard trailer.allSatisfy({ $0 == 0 }) else { throw VoiceModelError.archive }
        // Standard tar writers can pad the end to a full record. Read to the
        // bzip2 stream end, including its CRC, and reject excess or nonzero data.
        let padding = try read(stream, count: 32_768, allowShort: true)
        guard padding.count < 32_768, padding.allSatisfy({ $0 == 0 }) else {
            throw VoiceModelError.archive
        }
    }

    private static func read(_ stream: OpaquePointer, count: Int, allowShort: Bool = false) throws -> Data {
        try Task.checkCancellation()
        var data = Data(count: count)
        let actual = data.withUnsafeMutableBytes { buffer in
            NoikosVoiceArchiveRead(stream, buffer.baseAddress, Int32(count))
        }
        guard actual >= 0, allowShort || actual == count else { throw VoiceModelError.archive }
        data.count = Int(actual)
        return data
    }

    private struct Entry {
        let path: [String]
        let size: Int
        let isDirectory: Bool

        init(header: Data) throws {
            let recorded = try Self.octal(header[148..<156])
            let calculated = header.enumerated().reduce(0) { sum, byte in
                sum + (148..<156 ~= byte.offset ? 32 : Int(byte.element))
            }
            let magic = header[257..<263]
            guard calculated == recorded,
                  magic.elementsEqual([117, 115, 116, 97, 114, 0]) ||
                  magic.elementsEqual([117, 115, 116, 97, 114, 32]) else { throw VoiceModelError.archive }

            switch header[156] {
            case 0, 48: isDirectory = false
            case 53: isDirectory = true
            default: throw VoiceModelError.archive
            }
            size = try Self.octal(header[124..<136])
            guard !isDirectory || size == 0 else { throw VoiceModelError.archive }

            let name = try Self.string(header[0..<100])
            let prefix = header[262] == 0 ? try Self.string(header[345..<500]) : ""
            var fullPath = prefix.isEmpty ? name : prefix + "/" + name
            if isDirectory, fullPath.hasSuffix("/") { fullPath.removeLast() }
            path = fullPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard !path.isEmpty, path.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\\") }) else {
                throw VoiceModelError.archive
            }
        }

        private static func string(_ field: Data) throws -> String {
            guard let value = String(bytes: field.prefix { $0 != 0 }, encoding: .utf8) else {
                throw VoiceModelError.archive
            }
            return value
        }

        private static func octal(_ field: Data) throws -> Int {
            let digits = field.drop { $0 == 32 }.prefix { $0 != 0 && $0 != 32 }
            guard let value = Int(String(decoding: digits, as: UTF8.self), radix: 8), value >= 0 else {
                throw VoiceModelError.archive
            }
            return value
        }
    }
}
