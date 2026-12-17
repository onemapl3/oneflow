import Foundation

struct HostPlatformStatus: Codable {
    var state: String
    var message: String?
}

struct HostStatus: Codable {
    let id: String
    let created: String
    var by: String
    var state = "uploading"
    var platforms = [String: HostPlatformStatus]()
    var submitted: String?
    var digest: String?
    var schedule: String?
    var claimed: String?
    var progressed: String?
    var finished: String?
    var needs: [String]?
    var started: [String]?

    func json() throws -> HostJSON {
        let data = try JSONEncoder().encode(self)
        var fields = try JSONSerialization.jsonObject(with: data) as! HostJSON
        if submitted != nil && schedule == nil { fields["schedule"] = NSNull() }
        return fields
    }

    mutating func settle() {
        let states = platforms.values.map(\.state)
        if !states.isEmpty && states.allSatisfy(HostJobs.finished.contains) {
            state = states.allSatisfy { $0 == "done" } ? "done" : "failed"
            finished = HostJobs.timestamp()
        }
    }

    mutating func expire(lastSeen: Date) -> Bool {
        let now = Date()
        let message: String
        switch state {
        case "queued", "scheduled":
            guard let due = HostJobs.date(schedule ?? submitted),
                  now.timeIntervalSince(lastSeen) > 180, now.timeIntervalSince(max(due, lastSeen)) > 1800 else { return false }
            message = "发布机连不上，等了 30 分钟没发出去，可以重发"
        case "claimed":
            let elapsed = now.timeIntervalSince(HostJobs.date(progressed ?? claimed) ?? now)
            let running = platforms.keys.filter { platforms[$0]?.state == "running" }
            if !running.isEmpty {
                guard elapsed > 1500 else { return false }
                started = Array(Set((started ?? []) + running)).sorted()
                message = "Mac 发到一半没了回音，先去平台上看看发出去没有，再决定要不要重发"
            } else {
                guard elapsed > 600 else { return false }
                let part = platforms.values.contains { HostJobs.finished.contains($0.state) }
                message = part ? "Mac 发完一部分就停了，这个平台没发出去，可以重发" : "Mac 领了任务却没开始，这条没发出去，可以重发"
            }
        default: return false
        }
        for k in platforms.keys where !HostJobs.finished.contains(platforms[k]!.state) {
            platforms[k] = HostPlatformStatus(state: "failed", message: message)
        }
        settle()
        return true
    }
}

final class HostJobs {
    static let finished = Set(["done", "failed", "needs_user"])
    private let fm = FileManager.default
    let directory: URL
    private let heartbeat: URL
    private var seen: Date
    private static let iso = ISO8601DateFormatter()
    private static let fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions.insert(.withFractionalSeconds)
        return f
    }()

    init(root: URL) throws {
        directory = root.appendingPathComponent("jobs", isDirectory: true)
        heartbeat = root.appendingPathComponent("seen.json")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if fm.fileExists(atPath: heartbeat.path) {
            seen = try JSONDecoder().decode(Date.self, from: Data(contentsOf: heartbeat))
        } else {
            seen = .distantPast
        }
        try contact()
    }

    static func date(_ s: String?) -> Date? {
        guard let s else { return nil }
        return iso.date(from: s) ?? fractional.date(from: s)
    }
    static func timestamp() -> String { iso.string(from: Date()) }
    static func validID(_ s: String) -> Bool {
        (8...64).contains(s.utf8.count) && s.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }
    static func numbered(_ name: String, _ ext: String) -> Bool {
        name.utf8.count == 3 + ext.utf8.count && name.hasSuffix("." + ext) && name.utf8.prefix(2).allSatisfy { (48...57).contains($0) }
    }
    private func dir(_ id: String) -> URL { directory.appendingPathComponent(id, isDirectory: true) }
    private func statusFile(_ id: String) -> URL { dir(id).appendingPathComponent("status.json") }
    private func ids() throws -> [String] { try fm.contentsOfDirectory(atPath: directory.path).filter(Self.validID) }
    private func save(_ s: HostStatus) throws {
        try JSONSerialization.data(withJSONObject: s.json()).write(to: statusFile(s.id), options: .atomic)
    }
    private func read(_ id: String) throws -> HostStatus? {
        let url = statusFile(id)
        guard fm.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(HostStatus.self, from: Data(contentsOf: url))
    }

    func contact() throws {
        if Date().timeIntervalSince(seen) > 180 {
            for id in try ids() {
                if var s = try read(id), s.expire(lastSeen: seen) { try save(s) }
            }
        }
        let now = Date()
        try JSONEncoder().encode(now).write(to: heartbeat, options: .atomic)
        seen = now
    }

    func status(_ id: String) throws -> HostStatus {
        guard Self.validID(id), var s = try read(id) else { throw HostFailure(404, "no such job") }
        if s.expire(lastSeen: seen) { try save(s) }
        return s
    }

    func cleanup() throws {
        let cutoff = Date().addingTimeInterval(-7 * 86400)
        for id in try ids() {
            guard let s = try read(id) else { continue }
            var current = s
            if current.expire(lastSeen: seen) { try save(current) }
            guard ["done", "failed", "cancelled", "uploading"].contains(current.state) else { continue }
            let folder = dir(id)
            if let modified = try folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               modified < cutoff { try fm.removeItem(at: folder) }
        }
    }

    func canUpload(_ id: String) throws {
        if let s = try read(id), s.state != "uploading" { throw HostFailure(409, "job already submitted") }
    }

    func install(_ temp: URL, id: String, name: String, device: String) throws {
        try canUpload(id)
        let files = dir(id).appendingPathComponent("files", isDirectory: true)
        try fm.createDirectory(at: files, withIntermediateDirectories: true)
        if try read(id) == nil { try save(HostStatus(id: id, created: Self.timestamp(), by: device)) }
        guard rename(temp.path, files.appendingPathComponent(name).path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    // Python json.dumps(sort_keys=True, ensure_ascii=False) for the phone's manifest types.
    private func canonical(_ v: Any) throws -> String {
        if let d = v as? HostJSON {
            return "{" + (try d.keys.sorted().map { try canonical($0) + ": " + canonical(d[$0]!) }).joined(separator: ", ") + "}"
        }
        if let a = v as? [Any] { return "[" + (try a.map(canonical)).joined(separator: ", ") + "]" }
        return String(decoding: try JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed, .withoutEscapingSlashes]), as: UTF8.self)
    }

    private func flag(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
        return number.boolValue
    }

    private func supportedPlatforms(_ m: HostJSON) throws -> [String: HostJSON] {
        guard let platforms = m["platforms"] as? HostJSON, !platforms.isEmpty else { throw HostFailure(400, "bad platforms") }
        var specs = [String: HostJSON]()
        for (k, raw) in platforms {
            guard raw is HostJSON || raw is NSNull else { throw HostFailure(400, "bad platforms") }
            let spec = raw as? HostJSON ?? [:]
            let mode = (spec["mode"] ?? "images") as? String
            guard (k == "mo" || k == "xhs") && (mode == "live" || mode == "images") else {
                throw HostFailure(400, "这台发布机只发朋友圈和小红书图文")
            }
            specs[k] = spec
        }
        return specs
    }

    private func normalize(_ m: HostJSON, id: String, platforms: [String: HostJSON]) throws -> HostJSON {
        let images = m["images"] as? [String] ?? []
        let files = dir(id).appendingPathComponent("files")
        var specs = [String: HostJSON]()
        for (k, spec) in platforms {
            let mode = spec["mode"] as? String == "live" ? "live" : "images"
            guard !images.isEmpty, images.count <= 35, images.allSatisfy({ Self.numbered($0, "jpg") }) else {
                throw HostFailure(400, "bad image list")
            }
            guard images.allSatisfy({ fm.fileExists(atPath: files.appendingPathComponent($0).path) }) else { throw HostFailure(400, "missing images") }
            guard let visibility = (spec["visibility"] ?? "public") as? String,
                  ["public", "private", "friends"].contains(visibility) else { throw HostFailure(400, "bad visibility") }
            guard spec["cover"] == nil || spec["cover"] is NSNull else { throw HostFailure(400, "bad cover") }
            guard spec["music"] == nil || spec["music"] is NSNull else { throw HostFailure(400, "bad music") }
            var count = images.count
            if let rawCount = spec["count"], !(rawCount is NSNull) {
                guard let n = rawCount as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                      !["f","d"].contains(String(cString: n.objCType)), n.intValue > 0 else {
                    throw HostFailure(400, mode == "live" ? "bad live platform" : "bad count")
                }
                count = min(count, n.intValue)
            }
            var entry: HostJSON = ["mode": mode, "count": k == "mo" ? min(count, 9) : count]
            if visibility != "public" { entry["visibility"] = visibility }
            if let raw = spec["suggest"], !(raw is NSNull) {
                guard let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw HostFailure(400, "bad suggest") }
                if k == "xhs" && !n.boolValue { entry["suggest"] = false }
            }
            if k == "xhs" && mode == "images" && count > 18 { throw HostFailure(400, "小红书一篇最多 18 张") }
            if let raw = spec["album"], !(raw is NSNull) {
                guard k == "xhs", let a = raw as? HostJSON, a["music"] as? String == AlbumMusic.fileName else { throw HostFailure(400, "bad album") }
                guard fm.fileExists(atPath: files.appendingPathComponent(AlbumMusic.fileName).path) else { throw HostFailure(400, "missing music") }
                var album: HostJSON = ["music": AlbumMusic.fileName]
                if let t = (a["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty { album["title"] = String(t.prefix(80)) }
                if let n = a["seconds"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue > 0, n.doubleValue < 36000 {
                    album["seconds"] = n.doubleValue
                }
                entry["album"] = album
            }
            if mode == "live" {
                guard count <= (k == "mo" ? 9 : 18) else { throw HostFailure(400, "bad live platform") }
                let selected = images.prefix(count)
                guard let live = spec["live"] as? [String], !live.isEmpty, Set(live).count == live.count,
                      live.allSatisfy({ Self.numbered($0, "mov") && selected.contains(String($0.prefix(2)) + ".jpg") }) else {
                    throw HostFailure(400, "bad live list")
                }
                guard live.allSatisfy({ fm.fileExists(atPath: files.appendingPathComponent($0).path) }) else { throw HostFailure(400, "missing live videos") }
                entry["live"] = live.sorted { selected.firstIndex(of: String($0.prefix(2)) + ".jpg")! < selected.firstIndex(of: String($1.prefix(2)) + ".jpg")! }
            }
            specs[k] = entry
        }
        guard flag(m["confirm"]) else { throw HostFailure(400, "not confirmed") }
        func field(_ key: String, _ length: Int) -> String { String(((m[key] as? String) ?? "").prefix(length)) }
        let schedule = m["schedule"] as? String
        var manifest: HostJSON = ["id": id, "project": field("project", 80), "collection": field("collection", 80), "title": field("title", 100),
                "body": field("body", 2000), "tags": (m["tags"] as? [String] ?? []).prefix(10).map { String($0.prefix(30)) },
                "place": String((m["place"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(60)),
                "images": images, "platforms": specs, "schedule": Self.date(schedule) == nil ? NSNull() as Any : schedule! as Any]
        #if PUBFLOW_TESTING
        manifest["dry"] = flag(m["dry"])
        #endif
        return manifest
    }

    func submit(id: String, body: HostJSON, device: String) throws -> HostJSON {
        if let refusal = PublisherManifest.refusal(for: body["dry"]) { throw refusal }
        let platforms = try supportedPlatforms(body)
        let digest = hostDigest(Data(try canonical(body).utf8))
        guard var s = try read(id) else { throw HostFailure(409, "upload the images first") }
        if s.submitted != nil && s.by == device && s.state != "cancelled" {
            guard s.digest == digest else { throw HostFailure(409, "job already submitted") }
            return ["ok": true, "again": true, "state": s.state]
        }
        guard s.state == "uploading" else { throw HostFailure(409, "upload the images first") }
        let m = try normalize(body, id: id, platforms: platforms)
        try JSONSerialization.data(withJSONObject: m).write(to: dir(id).appendingPathComponent("manifest.json"), options: .atomic)
        s.by = device
        s.submitted = Self.timestamp()
        s.digest = digest
        s.schedule = m["schedule"] as? String
        s.state = Self.date(s.schedule).map { $0 > Date() } == true ? "scheduled" : "queued"
        s.platforms = (m["platforms"] as! HostJSON).mapValues { _ in HostPlatformStatus(state: s.state) }
        s.needs = []
        try save(s)
        return ["ok": true, "state": s.state]
    }

    func cancel(_ id: String) throws -> HostJSON {
        var s = try status(id)
        if s.state == "cancelled" { return ["ok": true] }
        if ["failed", "done"].contains(s.state) { throw HostFailure(409, "finished") }
        let untouched = s.state == "claimed" && s.platforms.values.allSatisfy { $0.state == "queued" }
        guard untouched || ["uploading", "queued", "scheduled"].contains(s.state) else { throw HostFailure(409, "already started") }
        s.state = "cancelled"
        s.platforms = s.platforms.mapValues { _ in HostPlatformStatus(state: "failed", message: "已撤回") }
        try save(s)
        return ["ok": true]
    }

    func nextSchedule() throws -> Date? {
        var earliest: Date?
        for id in try ids() {
            guard let s = try read(id), s.state == "scheduled", let due = Self.date(s.schedule), due > Date() else { continue }
            earliest = min(earliest ?? due, due)
        }
        return earliest
    }

    func claim() throws -> PublisherJob? {
        var pending: [(Date, HostStatus)] = []
        for id in try ids().sorted() {
            let s = try status(id)
            guard ["queued", "scheduled"].contains(s.state), let due = Self.date(s.schedule ?? s.submitted), due <= Date() else { continue }
            pending.append((due, s))
        }
        for (_, var status) in pending.sorted(by: { $0.0 < $1.0 }) {
            let folder = dir(status.id)
            let data = try Data(contentsOf: folder.appendingPathComponent("manifest.json"))
            let manifest = try JSONDecoder().decode(PublisherManifest.self, from: data)
            if let refusal = manifest.refusal {
                status.platforms = status.platforms.mapValues { _ in HostPlatformStatus(state: "failed", message: refusal.message) }
                status.settle()
                try save(status)
                continue
            }
            status.state = "claimed"
            status.claimed = Self.timestamp()
            status.platforms = status.platforms.mapValues { _ in HostPlatformStatus(state: "queued") }
            try save(status)
            return PublisherJob(id: status.id, manifest: manifest, files: folder.appendingPathComponent("files", isDirectory: true))
        }
        return nil
    }

    func report(id: String, platform: String, state: String, message: String?) throws -> Bool {
        var s = try status(id)
        guard s.state == "claimed", let prev = s.platforms[platform],
              ["queued", "running", "done", "failed", "needs_user"].contains(state) else { return false }
        if ["running", "queued"].contains(state) && !["running", "queued"].contains(prev.state) { return false }
        var started = s.started ?? []
        if state == "running", !started.contains(platform) { started.append(platform) }
        s.started = started
        s.platforms[platform] = HostPlatformStatus(state: state, message: message.map { String($0.prefix(1024)) })
        s.progressed = Self.timestamp()
        s.settle()
        try save(s)
        return true
    }
}
