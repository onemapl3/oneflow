import CryptoKit
import Foundation

/// Honest, live upload progress reported by `BackgroundUploader` and `Relay` to the publish UI.
struct UploadProgress: Sendable, Equatable {
    enum Stage: Sendable, Equatable {
        case uploading
        case retrying(part: Int?, totalParts: Int?, attempt: Int, maxAttempts: Int, waitSeconds: Int)
        case stalled(part: Int?, totalParts: Int?, quietSeconds: Int)
        case assembling(totalParts: Int)
    }

    var sentBytes: Int64
    var totalBytes: Int64
    var doneParts: Int
    var totalParts: Int
    /// How many parts were already present on the relay and skipped via resume.
    var resumedParts: Int
    /// Smoothed upload throughput in bytes/second (0 until measured).
    var bytesPerSecond: Double
    var stage: Stage

    var percent: Int {
        guard totalBytes > 0 else { return 0 }
        let raw = Int((Double(sentBytes) * 100.0 / Double(totalBytes)).rounded(.down))
        return min(100, max(0, raw))
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let clamped = max(Int64(0), bytes)
        let mb = Double(clamped) / (1024.0 * 1024.0)
        if mb >= 100 { return String(format: "%.0f MB", mb) }
        if mb >= 1 { return String(format: "%.1f MB", mb) }
        let kb = Double(clamped) / 1024.0
        if kb >= 1 { return String(format: "%.0f KB", kb) }
        return "\(clamped) B"
    }

    static func formatSpeed(_ bps: Double) -> String? {
        guard bps >= 512 else { return nil }
        let mbps = bps / (1024.0 * 1024.0)
        if mbps >= 1 { return String(format: "%.1f MB/s", mbps) }
        return String(format: "%.0f KB/s", bps / 1024.0)
    }

    /// "11.4 / 25.5 MB": the sent size drops its unit when it is the same as the total's.
    private var sizePair: String {
        guard totalBytes > 0 else { return "" }
        let sent = Self.formatBytes(min(sentBytes, totalBytes))
        let total = Self.formatBytes(totalBytes)
        let unit = String(total.split(separator: " ").last ?? "")
        if sent.hasSuffix(" " + unit) { return "\(sent.dropLast(unit.count + 1)) / \(total)" }
        return "\(sent) / \(total)"
    }

    /// What the video / big-file upload row says, in plain words:
    /// - `"11.4 / 25.5 MB · 45% · 52 KB/s"`
    /// - `"11.0 / 25.5 MB · 网络断了，2 秒后接着传，已传的不用重来"`
    /// - `"11.4 / 25.5 MB · 15 秒没动静，在等网络"`
    /// - `"传完了，正在收尾…"`
    var detailText: String {
        func join(_ parts: [String]) -> String { parts.filter { !$0.isEmpty }.joined(separator: " · ") }
        switch stage {
        case .assembling:
            return "传完了，正在收尾…"

        case let .retrying(_, totalP, _, _, waitSeconds):
            let wait = waitSeconds > 0 ? "\(waitSeconds) 秒后" : "马上"
            let tail = (totalP ?? totalParts) > 1 && sentBytes > 0
                ? "网络断了，\(wait)接着传，已传的不用重来"
                : "网络断了，\(wait)接着传"
            return join([sizePair, tail])

        case let .stalled(_, _, quietSeconds):
            return join([sizePair, "\(quietSeconds) 秒没动静，在等网络"])

        case .uploading:
            return join([sizePair, totalBytes > 0 ? "\(percent)%" : "", Self.formatSpeed(bytesPerSecond) ?? ""])
        }
    }
}

/// Adaptive in-flight concurrency controller for uploads.
///
/// Why this exists:
/// - On slow uplinks (e.g. ~50 KB/s), running 6 concurrent HTTP PUTs starves each connection to ~8 KB/s,
///   causing even 1 MB chunks to exceed ~60-90 s proxy/NAT disconnect windows and fail simultaneously.
/// - Starting at `window = 1` for chunked transfers and clamping to `1` whenever throughput is `< 150 KB/s`
///   or a disconnect occurs concentrates 100% of uplink bandwidth on one chunk at a time so each chunk finishes
///   rapidly and checkpoints cleanly on the relay.
/// - On fast links (`>= 1.5 MB/s`, e.g. Wi-Fi / LAN / loopback), `window` ramps up to `maxWindow` within
///   the first 2 completions so multi-photo and large video uploads stay at full speed.
struct AdaptiveUploadWindow: Sendable {
    let minWindow: Int = 1
    let maxWindow: Int
    private(set) var window: Int
    private(set) var ewmaBytesPerSec: Double = 0
    private(set) var consecutiveSuccesses: Int = 0

    init(initial: Int, max maxWindow: Int) {
        self.maxWindow = max(1, maxWindow)
        self.window = Swift.max(1, Swift.min(initial, self.maxWindow))
    }

    /// Observe live throughput samples (e.g. from `didSendBodyData`) without changing success count.
    mutating func observeSpeed(_ bytesPerSec: Double) {
        guard bytesPerSec > 0 else { return }
        if ewmaBytesPerSec == 0 {
            ewmaBytesPerSec = bytesPerSec
        } else {
            ewmaBytesPerSec = 0.35 * bytesPerSec + 0.65 * ewmaBytesPerSec
        }
        if ewmaBytesPerSec < 150_000 {
            window = 1
        }
    }

    /// Record a completed file/part transfer and adjust concurrency upward if the link has headroom.
    mutating func recordSuccess(bytes: Int64, duration: TimeInterval) {
        if bytes > 0, duration > 0.001 {
            observeSpeed(Double(bytes) / duration)
        }
        consecutiveSuccesses += 1

        if ewmaBytesPerSec > 0 && ewmaBytesPerSec < 150_000 {
            // Slow link (< 150 KB/s): strictly 1 in-flight transfer to prevent bandwidth starvation.
            window = 1
            return
        }
        if ewmaBytesPerSec >= 1_500_000 {
            // Fast link (>= 1.5 MB/s): ramp quickly (1 -> 2 -> 4 -> max).
            window = Swift.min(maxWindow, Swift.max(window + 1, window * 2))
            return
        }
        if ewmaBytesPerSec >= 500_000 {
            // Moderate link (500 KB/s .. 1.5 MB/s): gently ramp up to min(3, maxWindow).
            if consecutiveSuccesses >= 2 {
                window = Swift.min(Swift.min(3, maxWindow), window + 1)
                consecutiveSuccesses = 0
            }
            return
        }
        if ewmaBytesPerSec >= 150_000 {
            // Modest link (150 .. 500 KB/s): cap at 2.
            if consecutiveSuccesses >= 2 {
                window = Swift.min(Swift.min(2, maxWindow), window + 1)
                consecutiveSuccesses = 0
            }
        }
    }

    /// Record any connection reset / timeout / retryable failure: immediately collapse concurrency to 1.
    mutating func recordFailure() {
        consecutiveSuccesses = 0
        window = 1
    }
}

/// Lightweight persistent checkpoint mapping an interrupted upload's exact file & target to its relay `jobId`,
/// so tapping 发布 again after a total failure resumes from the parts already stored on the relay (7-day retention).
final class UploadResumeStore: @unchecked Sendable {
    static let shared = UploadResumeStore()

    struct Key: Hashable, Codable, Sendable {
        let postId: UUID
        let platform: String
        let relayURL: String
        let publisherId: String?
        let fileName: String
        let fileSize: Int
        let fingerprint: String
        let partBytes: Int
    }

    private struct Entry: Codable {
        let key: Key
        let jobId: String
        let updatedAt: Date
    }

    /// Keep resume checkpoints for 24 hours (relay itself keeps unfinished parts for 7 days).
    static let ttl: TimeInterval = 24 * 3600

    private let lock = NSLock()
    private let fileURL: URL
    private var entries: [Key: Entry] = [:]

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.fileURL = base.appendingPathComponent("OneFlowUploadResume.json")
        }
        load()
    }

    /// Computes a fast, collision-resistant content fingerprint of a file on disk (`< 1 ms` even for multi-GB videos)
    /// by hashing its exact byte size plus up to 64 KB from the start, middle, and end.
    static func fingerprint(of url: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let sizeNum = attrs[.size] as? NSNumber else { return nil }
        let size = sizeNum.uint64Value
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }

        var hasher = SHA256()
        var leSize = size.littleEndian
        withUnsafeBytes(of: &leSize) { hasher.update(bufferPointer: $0) }

        let sampleLen = 64 * 1024
        let offsets: [UInt64]
        if size <= UInt64(sampleLen * 3) {
            offsets = [0]
        } else {
            let mid = (size / 2) - UInt64(sampleLen / 2)
            let end = size - UInt64(sampleLen)
            offsets = [0, mid, end]
        }

        for off in offsets {
            do {
                try fh.seek(toOffset: off)
                let readLen = size <= UInt64(sampleLen * 3) ? Int(size) : sampleLen
                if let chunk = try fh.read(upToCount: readLen), !chunk.isEmpty {
                    hasher.update(data: chunk)
                }
            } catch {
                return nil
            }
        }
        let digest = hasher.finalize()
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    func lookup(key: Key) -> String? {
        lock.withLock {
            pruneLocked()
            return entries[key]?.jobId
        }
    }

    func save(jobId: String, key: Key) {
        lock.withLock {
            pruneLocked()
            entries[key] = Entry(key: key, jobId: jobId, updatedAt: Date())
            persistLocked()
        }
    }

    func clear(jobId: String) {
        lock.withLock {
            let before = entries.count
            entries = entries.filter { $0.value.jobId != jobId }
            if entries.count != before { persistLocked() }
        }
    }

    func clear(key: Key) {
        lock.withLock {
            if entries.removeValue(forKey: key) != nil { persistLocked() }
        }
    }

    private func pruneLocked() {
        let cutoff = Date().addingTimeInterval(-Self.ttl)
        entries = entries.filter { $0.value.updatedAt >= cutoff }
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([Entry].self, from: data) else { return }
        let cutoff = Date().addingTimeInterval(-Self.ttl)
        var map: [Key: Entry] = [:]
        for e in decoded where e.updatedAt >= cutoff {
            map[e.key] = e
        }
        entries = map
    }

    private func persistLocked() {
        let list = Array(entries.values)
        guard let data = try? JSONEncoder().encode(list) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
