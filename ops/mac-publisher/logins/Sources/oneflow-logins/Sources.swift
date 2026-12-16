import Foundation
import SQLite3
import SweetCookieKit

/// Where a login can come from, and how its cookie values get decrypted.
struct LoginSource: Sendable {
    enum Reader: String, Sendable {
        /// OneFlow's own profile (agent-browser's Chrome, mock keychain): agent-browser opens a copy and saves its state.
        case oneflow
        case keychain
    }

    let browser: String
    let profile: String
    /// The profile folder (Chromium/Firefox) or cookie file (Safari); what `export --source` takes.
    let path: String
    let reader: Reader
    /// The Chromium cookie database, when there is one to scan by name.
    let cookiesDB: URL?
    let store: BrowserCookieStore?
}

enum SourceCatalog {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static var oneflowRoot: URL {
        self.home.appendingPathComponent("Library/Application Support/OneFlow/browser", isDirectory: true)
    }

    static func all() -> [LoginSource] {
        var out: [LoginSource] = []
        // OneFlow's own profiles: <root>/<account>/Default/(Network/)Cookies.
        let accounts = (try? FileManager.default.contentsOfDirectory(at: self.oneflowRoot, includingPropertiesForKeys: nil)) ?? []
        for dir in accounts.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let db = self.newestCookieDB(in: dir.appendingPathComponent("Default", isDirectory: true)) else { continue }
            out.append(LoginSource(browser: "OneFlow", profile: dir.lastPathComponent, path: dir.path,
                                   reader: .oneflow, cookiesDB: db, store: nil))
        }
        let client = BrowserCookieClient()
        let browsers = Browser.defaultImportOrder.filter { $0 != .claudeDesktop }
        // Chromium may have both "Network/Cookies" and "Cookies" for the same profile (e.g. Chrome 158 keeps active
        // cookies at Default/Cookies while a stale or empty Network/Cookies can also exist). Group by profile id and
        // pick the existing, non-empty, most recently modified database instead of blindly taking the first.
        var order: [String] = []
        var grouped: [String: [BrowserCookieStore]] = [:]
        for store in client.stores(in: browsers) {
            if grouped[store.profile.id] == nil { order.append(store.profile.id) }
            grouped[store.profile.id, default: []].append(store)
        }
        for profileID in order {
            guard let stores = grouped[profileID], let store = self.pickStore(from: stores) else { continue }
            let chromium = store.databaseURL?.lastPathComponent == "Cookies"
            out.append(LoginSource(
                browser: store.browser.displayName,
                profile: self.profileName(store) ?? store.profile.name,
                path: store.profile.id,
                reader: .keychain,
                cookiesDB: chromium ? store.databaseURL : nil,
                store: store))
        }
        return out
    }

    static func newestCookieDB(in profileDir: URL) -> URL? {
        let candidates = [
            profileDir.appendingPathComponent("Network/Cookies"),
            profileDir.appendingPathComponent("Cookies"),
        ]
        return candidates
            .filter { FileManager.default.fileExists(atPath: $0.path) }
            .max { self.dbRank($0) < self.dbRank($1) }
    }

    private static func pickStore(from stores: [BrowserCookieStore]) -> BrowserCookieStore? {
        if stores.count == 1 { return stores.first }
        let existing = stores.filter { store in
            guard let url = store.databaseURL else { return true }
            return FileManager.default.fileExists(atPath: url.path)
        }
        let pool = existing.isEmpty ? stores : existing
        return pool.max { a, b in
            let ra = a.databaseURL.map(self.dbRank) ?? (0, 0)
            let rb = b.databaseURL.map(self.dbRank) ?? (0, 0)
            return ra < rb
        }
    }

    /// Prefers a non-empty cookie DB, then the most recently modified (including its WAL sidecar if newer).
    private static func dbRank(_ url: URL) -> (Int, TimeInterval) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return (-1, 0) }
        let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = vals?.fileSize ?? 0
        var mtime = vals?.contentModificationDate?.timeIntervalSince1970 ?? 0
        let wal = URL(fileURLWithPath: url.path + "-wal")
        if let walTime = (try? wal.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970 {
            mtime = max(mtime, walTime)
        }
        return (size > 0 ? 1 : 0, mtime)
    }

    static func find(_ path: String) throws -> LoginSource {
        let want = URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.path
        if let hit = self.all().first(where: { URL(fileURLWithPath: $0.path).standardizedFileURL.path == want }) { return hit }
        throw Failure("no browser profile with cookies at \(path); run scan to list them", code: "no_source")
    }

    private static func profileName(_ store: BrowserCookieStore) -> String? {
        let dir = URL(fileURLWithPath: store.profile.id)
        let state = dir.deletingLastPathComponent().appendingPathComponent("Local State")
        guard let data = try? Data(contentsOf: state),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cache = (json["profile"] as? [String: Any])?["info_cache"] as? [String: Any],
              let entry = cache[dir.lastPathComponent] as? [String: Any],
              let name = entry["name"] as? String, !name.isEmpty
        else { return nil }
        return "\(dir.lastPathComponent) (\(name))"
    }
}

/// Cookie names, hosts and expiry are stored in the clear in a Chromium cookie database; only the values are
/// encrypted. Scanning by name tells which platforms have a login without decrypting anything or asking the Keychain.
enum NameScan {
    struct Hit { let host: String; let name: String; let expires: Date? }

    static func hits(db: URL, platform: Platform) throws -> [Hit] {
        try Temp.withDirectory { dir in
            let copy = dir.appendingPathComponent("Cookies")
            try FileManager.default.copyItem(at: db, to: copy)
            for suffix in ["-wal", "-shm", "-journal"] {
                let side = URL(fileURLWithPath: db.path + suffix)
                if FileManager.default.fileExists(atPath: side.path) {
                    try? FileManager.default.copyItem(at: side, to: URL(fileURLWithPath: copy.path + suffix))
                }
            }
            var handle: OpaquePointer?
            guard sqlite3_open_v2(copy.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
                defer { sqlite3_close(handle) }
                throw Failure("cannot open the cookie database copy", code: "unreadable")
            }
            defer { sqlite3_close(handle) }
            let like = platform.domains.map { "host_key LIKE '%\($0)'" }.joined(separator: " OR ")
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, "SELECT host_key, name, expires_utc FROM cookies WHERE \(like)", -1, &stmt, nil) == SQLITE_OK else {
                throw Failure("unexpected cookie database layout", code: "unreadable")
            }
            defer { sqlite3_finalize(stmt) }
            var out: [Hit] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let host = String(cString: sqlite3_column_text(stmt, 0))
                guard platform.owns(host: host) else { continue }
                let utc = sqlite3_column_int64(stmt, 2)
                let expires = utc > 0 ? Date(timeIntervalSince1970: Double(utc) / 1_000_000 - 11_644_473_600) : nil
                out.append(Hit(host: host, name: String(cString: sqlite3_column_text(stmt, 1)), expires: expires))
            }
            return out
        }
    }
}

/// Private scratch space: 0700 folders under the user's temporary directory, removed when done.
enum Temp {
    static func withDirectory<T>(_ body: (URL) throws -> T) throws -> T {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("oneflow-logins-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        return try body(dir)
    }

    static func writePrivate(_ data: Data, to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw Failure("cannot create \(url.path)")
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
    }
}
