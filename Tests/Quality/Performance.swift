import Darwin
import Foundation

struct GenerationSample: Codable {
    let firstTextMs: Double?
    let elapsedMs: Double
    let outputTokens: Int?
    let peakRSSBytes: UInt64?
}

final class GenerationMeter: @unchecked Sendable {
    private let lock = NSLock()
    private let started = DispatchTime.now()
    private var firstTextMs: Double?
    private var tokenCount: Int?
    private var sample: GenerationSample?

    func firstText(_ text: String) {
        guard !text.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        if sample == nil, firstTextMs == nil { firstTextMs = elapsed() }
    }

    func outputTokens(_ count: Int) {
        guard count >= 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        if sample == nil { tokenCount = count }
    }

    func finish() -> GenerationSample {
        lock.lock()
        defer { lock.unlock() }
        if let sample { return sample }
        let duration = elapsed()
        var usage = rusage()
        // Darwin reports ru_maxrss in bytes. This is the process-lifetime
        // high-water mark, including model loading and earlier generations.
        let peakRSS = getrusage(RUSAGE_SELF, &usage) == 0 ? UInt64(exactly: usage.ru_maxrss) : nil
        let result = GenerationSample(firstTextMs: firstTextMs, elapsedMs: duration, outputTokens: tokenCount,
                                      peakRSSBytes: peakRSS)
        sample = result
        return result
    }

    private func elapsed() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
    }
}
