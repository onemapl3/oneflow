#if targetEnvironment(macCatalyst)
import Foundation

/// OneFlow on a Mac with no server of its own (no publisher token here: the website download): its 发布机 takes jobs out
/// of iCloud itself, into `MacCloudQueue`, and `MacWorker` runs them as it runs
/// the server's. A Mac with the token goes on taking from the server (`RelaySink`).
final class MacCloudSink: CloudSink, @unchecked Sendable {
    static let shared = MacCloudSink()
    /// What `CloudSync.applyBridge` notes it is serving.
    static let bridge = "mac-icloud"

    func publisherID() async -> String? { await MainActor.run { MacWorker.shared.cloudOnly ? MacCloudQueue.publisherID : nil } }
    func beat() async -> CloudBeat? { await MainActor.run { MacWorker.shared.cloudBeat() } }
    func accept(_ job: CloudJobIn) async -> CloudAccept {
        let outcome = MacCloudQueue.accept(job)
        if case .taken = outcome { await MainActor.run { MacWorker.shared.nudge() } }
        return outcome
    }
    func status(_ id: String) async -> RelayJob? { MacCloudQueue.status(id) }
    func checkLogins() async { await MainActor.run { MacWorker.shared.askCheck() } }
}

/// The jobs this Mac took from iCloud: each a folder in MacPublisher/jobs (where a server's job is fetched into too) holding
/// the phone's manifest, its files, and the status the phone reads back through iCloud, so a restart loses none.
enum MacCloudQueue {
    private static let manifestName = "icloud-manifest.json"
    private static let statusName = "icloud-status.json"
    private static let idKey = "oneflow.macPublisher.cloudID"
    private static let ended: Set<String> = ["done", "failed", "needs_user", "awaiting_schedule", "cancelled"]

    static var root: URL { URL.applicationSupportDirectory.appending(path: "MacPublisher/jobs", directoryHint: .isDirectory) }

    /// This Mac's name in iCloud (its beat `pub-<id>`), made once.
    static var publisherID: String {
        if let id = UserDefaults.standard.string(forKey: idKey) { return id }
        let id = "mac-" + UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: idKey)
        return id
    }

    private static func folder(_ id: String) -> URL { root.appending(path: id, directoryHint: .isDirectory) }

    static func accept(_ job: CloudJobIn) -> CloudAccept {
        guard job.id.range(of: #"^[a-z0-9-]{8,64}$"#, options: .regularExpression) != nil,
              let m = (try? JSONSerialization.jsonObject(with: job.manifest)) as? [String: Any],
              let platforms = m["platforms"] as? [String: Any], !platforms.isEmpty,
              job.files.allSatisfy({ $0.name.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,119}$"#, options: .regularExpression) != nil })
        else { return .refused("发布稿的内容不完整") }
        if let refusal = PublisherManifest.refusal(for: m["dry"]) { return .refused(refusal.message) }
        let fm = FileManager.default
        let dir = folder(job.id)
        if fm.fileExists(atPath: dir.appending(path: statusName).path) { return .duplicate }
        let stage = root.appending(path: ".incoming-" + UUID().uuidString, directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: stage) }
        do {
            try fm.createDirectory(at: stage, withIntermediateDirectories: true)
            for f in job.files { try fm.copyItem(at: f.url, to: stage.appending(path: f.name)) }
            try job.manifest.write(to: stage.appending(path: manifestName))
            let queued = RelayJob(id: job.id, state: "queued",
                                  platforms: platforms.mapValues { _ in RelayPlatform(state: "queued", message: nil, url: nil) })
            try JSONEncoder().encode(queued).write(to: stage.appending(path: statusName))
            if fm.fileExists(atPath: dir.path) { try fm.removeItem(at: dir) }
            try fm.moveItem(at: stage, to: dir)
            return .taken
        } catch {
            return .later
        }
    }

    static func status(_ id: String) -> RelayJob? {
        guard id.range(of: #"^[a-z0-9-]{8,64}$"#, options: .regularExpression) != nil,
              let d = try? Data(contentsOf: folder(id).appending(path: statusName)) else { return nil }
        return try? JSONDecoder().decode(RelayJob.self, from: d)
    }

    private static func write(_ job: RelayJob) {
        try? JSONEncoder().encode(job).write(to: folder(job.id).appending(path: statusName), options: .atomic)
    }

    /// The oldest job waiting whose time has come (one set for later waits here until then), now taken: its manifest.
    static func next() -> [String: Any]? {
        var best: (Date, String, [String: Any])?
        for dir in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])) ?? [] {
            let id = dir.lastPathComponent
            guard let s = status(id), s.state == "queued", let d = try? Data(contentsOf: dir.appending(path: manifestName)),
                  var m = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { continue }
            if let when = MacWorker.date(m["schedule"]), when > Date() { continue }
            m["id"] = id
            let made = (try? dir.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            if best == nil || made < best!.0 { best = (made, id, m) }
        }
        guard let (_, id, m) = best, let s = status(id) else { return nil }
        write(RelayJob(id: id, state: "running", platforms: s.platforms))
        return m
    }

    /// A platform's progress, as `MacWorker` reports it to the server; the job ends once every platform has.
    static func report(_ id: String, _ platform: String, _ state: String, _ message: String?, phase: String?, url: String?) {
        guard let s = status(id) else { return }
        var platforms = s.platforms
        platforms[platform] = RelayPlatform(state: state, message: message, url: url, phase: phase)
        write(RelayJob(id: id, state: settled(platforms) ?? s.state, platforms: platforms))
    }

    /// Run through: any platform left unsaid failed (the run broke off), and the job's files go (its status stays for the
    /// phone).
    static func finish(_ id: String) {
        guard let s = status(id) else { return }
        var platforms = s.platforms
        for (k, p) in platforms where !ended.contains(p.state) {
            platforms[k] = RelayPlatform(state: "failed", message: p.message ?? "发布机没有发这个平台，可以重发", url: nil)
        }
        write(RelayJob(id: id, state: settled(platforms) ?? "failed", platforms: platforms))
        // The phone's photos, videos and song; what the run left beside them (its screenshots) stays.
        let media: Set<String> = ["jpg", "jpeg", "heic", "mov", "mp4", "m4a"]
        for f in (try? FileManager.default.contentsOfDirectory(at: folder(id), includingPropertiesForKeys: nil)) ?? []
        where media.contains(f.pathExtension.lowercased()) {
            try? FileManager.default.removeItem(at: f)
        }
    }

    /// At start: a job cut off mid-run (OneFlow quit) is not run again. A platform past 发布 may have gone out and is left
    /// for the person to look at; the others failed. Old finished ones go.
    static func recover() {
        let fm = FileManager.default
        for dir in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let id = dir.lastPathComponent
            guard let s = status(id) else { continue }
            if s.state == "running" {
                var platforms = s.platforms
                for (k, p) in platforms where !ended.contains(p.state) {
                    platforms[k] = ["submitted", "verifying"].contains(p.phase ?? "")
                        ? RelayPlatform(state: "needs_user", message: "发布机中途停了，可能已经发出，请到平台上看一下再决定是否重发", url: nil)
                        : RelayPlatform(state: "failed", message: "发布机中途停了，没发出去，可以重发", url: nil)
                }
                write(RelayJob(id: id, state: settled(platforms) ?? "failed", platforms: platforms))
                finish(id)
            } else if ended.contains(s.state),
                      let at = try? dir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                      Date().timeIntervalSince(at) > 7 * 86400 {
                try? fm.removeItem(at: dir)
            }
        }
    }

    /// As the server settles a job: done when every platform is, failed when any is not; nil while one is still going.
    private static func settled(_ platforms: [String: RelayPlatform]) -> String? {
        guard platforms.values.allSatisfy({ ended.contains($0.state) }) else { return nil }
        return platforms.values.allSatisfy { $0.state == "done" } ? "done" : "failed"
    }
}
#endif
