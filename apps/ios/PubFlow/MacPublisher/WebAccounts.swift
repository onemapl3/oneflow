#if targetEnvironment(macCatalyst)
import Combine
import Foundation

/// One account on a web platform, as this Mac keeps it: its own browser profile (~/Library/Application Support/OneFlow/browser/
/// <profile>). Ids are the relay's: "default" for the platform's first account, "a_" + 8 hex for more (the same ids the Node
/// publisher gave, so a phone's 在用 and a queued post that names an account still mean the same one after the switch).
struct WebAccount: Codable, Hashable, Identifiable, Sendable {
    var platform: WebSite
    var id: String
    var profile: String
    var name: String?
    var number: String?
    /// "adding" while a login for a new account is under way; removed if it never finishes.
    var pending: String?
    /// The profile was there before this account (a login found on this Mac, in a profile OneFlow made earlier): it is
    /// never removed with the account.
    var adopted: Bool?
    var key: String { platform.rawValue + "/" + id }
    var session: AgentBrowser.Session { AgentBrowser.Session(profile: profile) }
    var label: String { name ?? number ?? (id == "default" ? platform.name : id) }
}

/// Who an account is, as last read on the platform's own page.
struct WebIdentity: Codable, Equatable, Sendable {
    var state: String           // in, out, unknown
    var name: String?
    var number: String?
    var photo: String?          // small JPEG, base64
    var why: String?
    var checked: TimeInterval

    static func unknown(_ why: String) -> Self { Self(state: "unknown", why: why, checked: Date().timeIntervalSince1970) }
    static var out: Self { Self(state: "out", checked: Date().timeIntervalSince1970) }

    var json: [String: Any] {
        var o: [String: Any] = ["state": state, "checked": checked]
        if let name { o["name"] = name }
        if let number { o["number"] = number }
        if let photo { o["photo"] = photo }
        if let why { o["why"] = why }
        return o
    }
}

@MainActor
final class WebAccounts: ObservableObject {
    static let shared = WebAccounts()
    static let idPattern = try! NSRegularExpression(pattern: "^(default|a_[0-9a-f]{8})$")

    @Published private(set) var rows: [WebAccount] = []
    @Published private(set) var identities: [String: WebIdentity] = [:]
    /// Changes whenever who is logged in changes, for the relay (its `accountsRevision`).
    @Published private(set) var revision = UUID().uuidString

    private let file: URL
    private let seenFile: URL

    private init() {
        let dir = URL.applicationSupportDirectory.appending(path: "MacPublisher", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appending(path: "accounts.json")
        seenFile = dir.appending(path: "accounts-seen.json")
        rows = (try? JSONDecoder().decode([WebAccount].self, from: Data(contentsOf: file))) ?? []
        identities = (try? JSONDecoder().decode([String: WebIdentity].self, from: Data(contentsOf: seenFile))) ?? [:]
    }

    static func valid(_ id: String) -> Bool {
        idPattern.firstMatch(in: id, range: NSRange(id.startIndex..., in: id)) != nil
    }

    /// The accounts that can post: the registered ones, confirmed.
    var confirmed: [WebAccount] { rows.filter { $0.pending == nil } }

    func accounts(_ platform: WebSite) -> [WebAccount] {
        confirmed.filter { $0.platform == platform }.sorted { ($0.id == "default" ? 0 : 1, $0.id) < ($1.id == "default" ? 0 : 1, $1.id) }
    }

    func account(_ platform: WebSite, _ id: String) -> WebAccount? {
        confirmed.first { $0.platform == platform && $0.id == id }
    }

    func identity(_ a: WebAccount) -> WebIdentity? { identities[a.key] }

    /// A new account's row before its login is done: "default" when the platform has none yet, else a fresh "a_…" id. Its
    /// profile is new unless one is given (a login found on this Mac, already in a profile of OneFlow's).
    func begin(_ platform: WebSite, profile: String? = nil) -> WebAccount {
        let hasDefault = rows.contains { $0.platform == platform && $0.id == "default" }
        var id = "default"
        if hasDefault {
            repeat { id = "a_" + String(format: "%08x", UInt32.random(in: 0...UInt32.max)) } while rows.contains { $0.id == id }
        }
        // A fresh profile never takes over a folder that is already there (another login's, or the login import's copy).
        var fresh = "\(platform.rawValue)-\(id)"
        while FileManager.default.fileExists(atPath: AgentBrowser.profileDir(fresh).path) || rows.contains(where: { $0.profile == fresh }) {
            fresh = "\(platform.rawValue)-\(id)-" + String(UUID().uuidString.prefix(6)).lowercased()
        }
        let row = WebAccount(platform: platform, id: id, profile: profile ?? fresh, pending: "adding",
                             adopted: profile == nil ? nil : true)
        rows.removeAll { $0.key == row.key }
        rows.append(row)
        save()
        return row
    }

    /// The login worked and the page said who it is: the account is kept. Nil when this person is already an account here
    /// (adding them twice would post from the same account twice); the new row is dropped then.
    func confirm(_ row: WebAccount, as who: WebIdentity) -> WebAccount? {
        // The same person: the same number, or the same name where the platform shows no number (公众号).
        let key = who.number ?? who.name.map { "name:" + $0 }
        if let key, let same = confirmed.first(where: { $0.platform == row.platform && $0.key != row.key && ($0.number ?? $0.name.map { "name:" + $0 }) == key }) {
            _ = same
            forget(row, removeProfile: row.profile != same.profile)
            return nil
        }
        var r = row
        r.pending = nil
        r.name = who.name ?? r.name
        r.number = who.number ?? r.number
        rows.removeAll { $0.key == r.key }
        rows.append(r)
        save()
        set(r, who)
        return r
    }

    /// The row and, when asked, its browser profile (a profile shared with another app is never removed here).
    func forget(_ row: WebAccount, removeProfile: Bool) {
        rows.removeAll { $0.key == row.key }
        identities[row.key] = nil
        save()
        revision = UUID().uuidString
        if removeProfile, row.adopted != true {
            Task.detached {
                await AgentBrowser.close(row.session)
                try? FileManager.default.removeItem(at: AgentBrowser.profileDir(row.profile))
            }
        }
    }

    /// Unfinished additions (the app quit halfway through a login).
    func dropPending() {
        for r in rows where r.pending != nil { forget(r, removeProfile: true) }
    }

    func set(_ row: WebAccount, _ who: WebIdentity) {
        var who = who
        if who.state == "unknown", let prior = identities[row.key], prior.state != "unknown" {
            // A check that could not be done says nothing against what was read before (worker.mjs `unreadAccount`).
            who = prior
            who.why = who.why ?? prior.why
        }
        identities[row.key] = who
        revision = UUID().uuidString
        if let d = try? JSONEncoder().encode(identities) { try? d.write(to: seenFile, options: .atomic) }
    }

    private func save() {
        if let d = try? JSONEncoder().encode(rows) { try? d.write(to: file, options: .atomic) }
    }

    // MARK: For the relay

    /// `accounts` (each platform's default) and `platformAccounts` (every account), as the relay keeps them.
    func snapshot() -> (accounts: [String: Any], platformAccounts: [String: Any]) {
        let waiting = WebIdentity.unknown("正在等待检查")
        var defaults: [String: Any] = [:], all: [String: Any] = [:]
        for p in WebSite.allCases {
            var list: [[String: Any]] = []
            let mine = accounts(p)
            let def = mine.first { $0.id == "default" }
            let d = def.flatMap { identities[$0.key] } ?? (def == nil ? WebIdentity.out : waiting)
            defaults[p.rawValue] = d.json
            for a in mine {
                var row = (identities[a.key] ?? waiting).json
                row["id"] = a.id
                list.append(row)
            }
            if def == nil { var row = d.json; row["id"] = "default"; list.insert(row, at: 0) }
            all[p.rawValue] = list
        }
        return (defaults, all)
    }

    /// Booleans by platform for the default accounts (the relay's `logins`).
    var logins: [String: Bool] {
        var o: [String: Bool] = [:]
        for p in WebSite.allCases {
            if let a = account(p, "default"), let s = identities[a.key]?.state, s != "unknown" { o[p.rawValue] = s == "in" }
            else if account(p, "default") == nil { o[p.rawValue] = false }
        }
        return o
    }

    // MARK: Reading who is logged in

    /// Opens the platform's logged-in page in the account's browser and reads who it is.
    nonisolated static func read(_ row: WebAccount, headed: Bool = false) async -> WebIdentity {
        let s = AgentBrowser.Session(profile: row.profile, headed: headed)
        let site = row.platform
        do {
            try await AgentBrowser.open(s, site.checkURL)
            if site == .bili {
                return finish(try await identify(s, site), site: site)
            }
            var state = "wait"
            for _ in 0..<12 {
                state = (try? await AgentBrowser.eval(s, site.pageStateScript, timeout: 15) as? String) ?? "wait"
                if state == "out" || state == "box" { break }
                try await Task.sleep(for: .seconds(1))
            }
            if state == "out" { return .out }
            if state != "box" { return .unknown(site.name + "页面上没找到登录信息") }
            var info = try await identify(s, site)
            if info["name"] == nil || info["number"] == nil || info["photo"] == nil {
                try? await AgentBrowser.open(s, site.homeURL)
                try? await Task.sleep(for: .seconds(2))
                if (try? await AgentBrowser.eval(s, site.pageStateScript, timeout: 15) as? String) == "out" { return .out }
                let home = (try? await identify(s, site)) ?? [:]
                let changed = ["name", "number"].contains { f in info[f] != nil && home[f] != nil && info[f] != home[f] }
                info = changed ? home : info.merging(home) { _, new in new }
            }
            return finish(info, site: site)
        } catch {
            return .unknown((error as? BrowserFailure)?.message ?? site.name + "页面打不开")
        }
    }

    private nonisolated static func identify(_ s: AgentBrowser.Session, _ site: WebSite) async throws -> [String: String] {
        let raw = try await AgentBrowser.eval(s, site.identityScript, timeout: 20) as? [String: Any] ?? [:]
        return raw.compactMapValues { $0 as? String ?? ($0 as? NSNumber)?.stringValue }
    }

    private nonisolated static func finish(_ info: [String: String], site: WebSite) -> WebIdentity {
        if info["state"] == "out" { return .out }
        guard info["name"] != nil || info["number"] != nil else {
            return site == .bili ? .unknown("哔哩哔哩没有返回当前账号资料") : .unknown(site.name + "已登录，但没读到账号资料")
        }
        return WebIdentity(state: "in", name: info["name"] ?? info["number"], number: info["number"], photo: info["photo"],
                           checked: Date().timeIntervalSince1970)
    }
}
#endif
