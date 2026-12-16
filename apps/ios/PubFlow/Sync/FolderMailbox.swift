import Foundation

#if DEBUG
final class FolderMailbox: CloudMailbox, @unchecked Sendable {
    private let root: URL
    private let lockPath: String
    private let local = NSLock()

    init(root: URL) {
        self.root = root
        lockPath = root.appendingPathComponent(".lock").path
        for z in CloudZone.allCases {
            try? FileManager.default.createDirectory(at: zoneDir(z), withIntermediateDirectories: true)
        }
        try? FileManager.default.createDirectory(at: root.appendingPathComponent("files"), withIntermediateDirectories: true)
    }

    /// `-pfCloudFolder <folder>` or `PF_CLOUD_FOLDER`, else nil.
    static var asked: FolderMailbox? {
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-pfCloudFolder"), i + 1 < args.count { return FolderMailbox(root: URL(fileURLWithPath: args[i + 1])) }
        if let p = ProcessInfo.processInfo.environment["PF_CLOUD_FOLDER"] { return FolderMailbox(root: URL(fileURLWithPath: p)) }
        return nil
    }

    private func zoneDir(_ z: CloudZone) -> URL { root.appendingPathComponent(z.rawValue, isDirectory: true) }
    private func file(_ id: String) -> URL { zoneDir(CloudWire.zone(of: id)).appendingPathComponent(id + ".json") }
    private func filesDir(_ id: String) -> URL { root.appendingPathComponent("files/" + id, isDirectory: true) }

    /// One at a time across processes.
    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        local.lock()
        defer { local.unlock() }
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o644)
        defer { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
        if fd >= 0 { flock(fd, LOCK_EX) }
        return try body()
    }

    // MARK: stored form

    private struct Stored: Codable {
        var type: String
        var seq: Int
        var modified: Double
        var fields: [String: Value]
    }

    private struct Value: Codable {
        var s: String?, i: Int?, d: Double?, f: String?
    }

    private func nextSeq() -> Int {
        let url = root.appendingPathComponent("seq")
        let n = ((try? String(contentsOf: url, encoding: .utf8)).flatMap { Int($0) } ?? 0) + 1
        try? String(n).write(to: url, atomically: true, encoding: .utf8)
        return n
    }

    private func read(_ id: String, files: Bool) -> MailRecord? {
        guard let data = try? Data(contentsOf: file(id)), let s = try? JSONDecoder().decode(Stored.self, from: data) else { return nil }
        var m = MailRecord(type: s.type, id: id, modified: Date(timeIntervalSince1970: s.modified))
        for (k, v) in s.fields {
            if let x = v.s { m.fields[k] = .string(x) }
            else if let x = v.i { m.fields[k] = .int(x) }
            else if let x = v.d { m.fields[k] = .date(Date(timeIntervalSince1970: x)) }
            else if let name = v.f, files { m.fields[k] = .file(filesDir(id).appendingPathComponent(name)) }
        }
        return m
    }

    private func write(_ m: MailRecord) throws {
        var fields: [String: Value] = [:]
        try? FileManager.default.removeItem(at: filesDir(m.id))
        for (k, v) in m.fields {
            switch v {
            case .string(let x): fields[k] = Value(s: x)
            case .int(let x): fields[k] = Value(i: x)
            case .date(let x): fields[k] = Value(d: x.timeIntervalSince1970)
            case .file(let u):
                try FileManager.default.createDirectory(at: filesDir(m.id), withIntermediateDirectories: true)
                let name = k + "-" + u.lastPathComponent
                try FileManager.default.copyItem(at: u, to: filesDir(m.id).appendingPathComponent(name))
                fields[k] = Value(f: name)
            }
        }
        let s = Stored(type: m.type, seq: nextSeq(), modified: Date().timeIntervalSince1970, fields: fields)
        try JSONEncoder().encode(s).write(to: file(m.id), options: .atomic)
    }

    // MARK: CloudMailbox

    /// `-pfCloudAccount noAccount|restricted|unavailable`: an iCloud that is not there, to see what the person is told.
    /// `-pfCloudFull`: one with no storage left.
    private static var accountState: CloudAccount {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-pfCloudAccount"), i + 1 < args.count else { return .available }
        switch args[i + 1] {
        case "noAccount": return .noAccount
        case "restricted": return .restricted
        case "unavailable": return .unavailable
        default: return .available
        }
    }
    private static var full: Bool { ProcessInfo.processInfo.arguments.contains("-pfCloudFull") }

    func account() async -> CloudAccount { Self.accountState }

    func create(_ record: MailRecord) async throws {
        if Self.full { throw MailboxError.full }
        try locked {
            guard !FileManager.default.fileExists(atPath: file(record.id).path) else { throw MailboxError.exists }
            try write(record)
        }
    }

    func put(_ record: MailRecord) async throws {
        if Self.full { throw MailboxError.full }
        try locked { try write(record) }
    }

    func fetch(_ id: String) async throws -> MailRecord? { locked { read(id, files: true) } }
    func peek(_ id: String) async throws -> MailRecord? { locked { read(id, files: false) } }

    @discardableResult
    func update(_ id: String, _ change: @Sendable (inout MailRecord) -> Bool) async throws -> MailRecord? {
        try locked {
            // Without files: only records with plain fields are ever updated (a record's files are not rewritten here).
            guard var m = read(id, files: false) else { return nil }
            guard change(&m) else { return m }
            try write(m)
            return read(id, files: false)
        }
    }

    func delete(_ ids: [String]) async throws {
        locked {
            for id in ids {
                try? FileManager.default.removeItem(at: file(id))
                try? FileManager.default.removeItem(at: filesDir(id))
            }
        }
    }

    func changes(in zone: CloudZone, since token: Data?) async throws -> (records: [MailRecord], token: Data) {
        let from = token.flatMap { String(data: $0, encoding: .utf8) }.flatMap { Int($0) } ?? 0
        return locked {
            var out: [MailRecord] = []
            var top = from
            let names = (try? FileManager.default.contentsOfDirectory(atPath: zoneDir(zone).path)) ?? []
            for name in names where name.hasSuffix(".json") {
                let id = String(name.dropLast(5))
                guard let data = try? Data(contentsOf: file(id)), let s = try? JSONDecoder().decode(Stored.self, from: data),
                      s.seq > from, let m = read(id, files: false) else { continue }
                top = max(top, s.seq)
                out.append(m)
            }
            return (out, Data(String(top).utf8))
        }
    }

    func subscribe(_ zones: [CloudZone]) async throws {}
}
#endif
