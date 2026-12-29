import Foundation
import ImageIO
import UIKit

/// A cache belongs to one open chat. Archived chats take turns using the same
/// directory, so neither the path nor an attachment UUID alone identifies it.
final class ChatPhotos: @unchecked Sendable {
    let identity = UUID()
    private let directory: URL
    private let byteLimit: Int
    private let read: @Sendable (URL) throws -> Data
    private let reads = NSLock()
    private let state = NSLock()
    private var cache: [UUID: Data] = [:]
    private var order: [UUID] = []
    private var cost = 0
    private var unavailable: Set<UUID> = []
    private var active = true
    private var generation = 0
    private var memoryWarning: NSObjectProtocol?

    init(directory: URL, byteLimit: Int = 8 * 1024 * 1024,
         read: @escaping @Sendable (URL) throws -> Data = { try Data(contentsOf: $0, options: .mappedIfSafe) }) {
        self.directory = directory
        self.byteLimit = byteLimit
        self.read = read
        memoryWarning = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                                                object: nil, queue: nil) { [weak self] _ in
            self?.purge()
        }
    }

    deinit {
        if let memoryWarning { NotificationCenter.default.removeObserver(memoryWarning) }
    }

    func url(_ id: UUID) -> URL { directory.appending(path: id.uuidString + ".jpeg") }

    // Only inspect file metadata during restore. Validate the image on its first use.
    func exists(_ id: UUID) -> Bool {
        guard let values = try? url(id).resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize else { return false }
        return (4...32_000_000).contains(size)
    }

    func isUnavailable(_ id: UUID) -> Bool { state.withLock { !active || unavailable.contains(id) } }

    func purge(suspending: Bool = false) {
        state.withLock {
            if suspending { active = false }
            generation += 1
            cache.removeAll()
            order.removeAll()
            cost = 0
        }
    }

    func resume() { state.withLock { active = true } }

    func jpeg(_ id: UUID) -> Data? {
        // Serialize actual file reads, never hold the metadata lock across I/O.
        reads.withLock {
            guard !Task.isCancelled else { return nil }
            let (ticket, cached) = state.withLock {
                if let data = cache[id] {
                    order.removeAll { $0 == id }
                    order.append(id)
                    return (generation, data as Data?)
                }
                return (generation, nil)
            }
            if let cached { return cached }
            guard !isUnavailable(id) else { return nil }
            let data = autoreleasepool { () -> Data? in
                guard exists(id), let bytes = try? read(url(id)), bytes.suffix(2).elementsEqual([0xff, 0xd9]),
                      let image = CGImageSourceCreateWithData(bytes as CFData, nil),
                      CGImageSourceGetCount(image) > 0, CGImageSourceGetStatusAtIndex(image, 0) == .statusComplete
                else { return nil }
                return bytes
            }
            return state.withLock {
                guard active, !Task.isCancelled else { return nil }
                // A memory warning clears cached bytes but must not interrupt
                // an active preview or model request. A suspended chat is closed.
                guard ticket == generation else { return data }
                guard let data else { unavailable.insert(id); return nil }
                guard data.count <= byteLimit else { return data }
                while cost + data.count > byteLimit || order.count >= 16 {
                    cost -= cache.removeValue(forKey: order.removeFirst())?.count ?? 0
                }
                cache[id] = data
                cost += data.count
                order.append(id)
                return data
            }
        }
    }
}
