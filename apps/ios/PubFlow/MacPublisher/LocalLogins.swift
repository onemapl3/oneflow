#if targetEnvironment(macCatalyst)
import Foundation
import SQLite3
import UIKit

struct FoundLogin: Identifiable, Hashable, Sendable {
    enum Origin: Hashable, Sendable {
        /// A profile in OneFlow's own browser folder: used as it is (no copy).
        case profile(String)
        /// Somewhere else (a browser, ego), through the login import tool. `probe`: already copied into a temporary profile
        /// of OneFlow's while looking (who it is was read there); nil when reading it needs the Keychain first (`locked`).
        case imported(source: String, locked: Bool, probe: String?)
    }
    let id: String
    let platform: WebSite
    /// Where it was found, in words: 「Chrome · 个人」, 「OneFlow 浏览器」, 「旧发布机」.
    let source: String
    var name: String?
    var number: String?
    var photo: String?
    let origin: Origin
    /// Who it is, for telling the same person found twice: the number, or the name where the platform shows none.
    var who: String? { number ?? name.map { "name:" + $0 } }
}

/// Looks for logins on this Mac. OneFlow's own profiles are read here; browsers and ego go through the login import tool
/// (`LoginImport`, from the 登录导入 branch) when this build carries it.
enum LocalLogins {
    /// Every login found for `platform` that is not an account here yet, each checked on the platform's own page (who it is;
    /// ones that turn out logged out are left out).
    static func scan(_ platform: WebSite, known: [WebAccount]) async -> [FoundLogin] {
        var found: [FoundLogin] = []
        let usedProfiles = Set(known.map(\.profile))
        // The same person in several profiles is listed once: a test copy last, else the one used most recently first.
        let ordered = ownProfiles().sorted { a, b in
            let ta = a.range(of: "test|copy", options: [.regularExpression, .caseInsensitive]) != nil
            let tb = b.range(of: "test|copy", options: [.regularExpression, .caseInsensitive]) != nil
            if ta != tb { return !ta }
            return cookiesDate(a) > cookiesDate(b)
        }
        for profile in ordered where !usedProfiles.contains(profile) && hasCookies(profile: profile, for: platform) {
            let probe = WebAccount(platform: platform, id: "default", profile: profile)
            let who = await WebAccounts.read(probe)
            await AgentBrowser.close(probe.session)
            guard who.state == "in" else { continue }
            found.append(FoundLogin(id: "profile:" + profile, platform: platform, source: "OneFlow 浏览器", name: who.name,
                                    number: who.number, photo: who.photo, origin: .profile(profile)))
        }
        // Browsers and ego: each source that can be read without asking is copied into a temporary profile and checked
        // (who it is, still logged in); one that needs the Keychain is listed by where it is and copied when picked.
        // Who someone is: their number, or their name where the platform shows none (公众号).
        let have = Set(known.filter { $0.platform == platform }.compactMap { $0.number ?? $0.name.map { "name:" + $0 } })
        var numbers = have
        found.forEach { if let n = $0.who { numbers.insert(n) } }
        var locked: [FoundLogin] = []
        for src in await LoginImport.scan(platform) {
            let place = src.profile.isEmpty ? src.browser : "\(src.browser) · \(src.profile)"
            if src.locked {
                locked.append(FoundLogin(id: "import:" + src.path, platform: platform, source: place, name: nil, number: nil,
                                         photo: nil, origin: .imported(source: src.path, locked: true, probe: nil)))
                continue
            }
            let probe = newProbe(platform)
            guard let who = try? await LoginImport.copy(src.path, platform: platform, into: probe, interactive: false),
                  who.loggedIn, !numbers.contains(who.number ?? who.name.map { "name:" + $0 } ?? UUID().uuidString) else {
                discard(probe)
                continue
            }
            if let n = who.number ?? who.name.map({ "name:" + $0 }) { numbers.insert(n) }
            found.append(FoundLogin(id: "import:" + src.path, platform: platform, source: place, name: who.name, number: who.number,
                                    photo: await photo(who.photoURL), origin: .imported(source: src.path, locked: false, probe: probe)))
        }
        // One person found in two places is listed once; never someone who is an account here already.
        var seen = Set<String>()
        return found.filter { f in
            guard let n = f.who else { return true }
            return !have.contains(n) && seen.insert(n).inserted
        } + locked
    }

    // MARK: Temporary copies made while looking

    private static let probePrefix = "probe-"

    private static func newProbe(_ platform: WebSite) -> String {
        probePrefix + platform.rawValue + "-" + String(UUID().uuidString.prefix(8)).lowercased()
    }

    /// A temporary copy taken over by a new account: its folder renamed to the account's profile.
    static func adopt(probe: String, as profile: String) async throws {
        await AgentBrowser.close(AgentBrowser.Session(profile: probe))
        try FileManager.default.moveItem(at: AgentBrowser.profileDir(probe), to: AgentBrowser.profileDir(profile))
    }

    static func discard(_ probe: String) {
        guard probe.hasPrefix(probePrefix) else { return }
        Task.detached {
            await AgentBrowser.close(AgentBrowser.Session(profile: probe))
            try? FileManager.default.removeItem(at: AgentBrowser.profileDir(probe))
        }
    }

    /// The temporary copies of a look that ended without using them (the sheet closed, the app quit halfway).
    static func discardProbes() {
        for p in allProfiles() where p.hasPrefix(probePrefix) { discard(p) }
    }

    /// The account's picture, small, for the list (nil when it cannot be had quickly).
    private static func photo(_ url: String?) async -> String? {
        guard let url, let u = URL(string: url.hasPrefix("//") ? "https:" + url : url) else { return nil }
        var req = URLRequest(url: u, timeoutInterval: 6)
        req.setValue(AgentBrowser.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await URLSession.shared.data(for: req), (resp as? HTTPURLResponse)?.statusCode == 200,
              let image = UIImage(data: data) else { return nil }
        let side: CGFloat = 96
        let small = UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
            image.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        return small.jpegData(compressionQuality: 0.8)?.base64EncodedString()
    }

    /// The profiles in ~/Library/Application Support/OneFlow/browser, but the temporary copies made while looking.
    static func ownProfiles() -> [String] { allProfiles().filter { !$0.hasPrefix(probePrefix) } }

    private static func allProfiles() -> [String] {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: AgentBrowser.profilesRoot, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return dirs.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }.map(\.lastPathComponent).sorted()
    }

    private static func cookiesDB(for profile: String) -> URL? {
        let def = AgentBrowser.profileDir(profile).appending(path: "Default", directoryHint: .isDirectory)
        let candidates = [def.appending(path: "Network/Cookies"), def.appending(path: "Cookies")]
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        return candidates.max { a, b in
            let va = try? a.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let vb = try? b.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let ra = ((va?.fileSize ?? 0) > 0 ? 1 : 0, va?.contentModificationDate?.timeIntervalSince1970 ?? 0)
            let rb = ((vb?.fileSize ?? 0) > 0 ? 1 : 0, vb?.contentModificationDate?.timeIntervalSince1970 ?? 0)
            return ra < rb
        }
    }

    private static func cookiesDate(_ profile: String) -> Date {
        guard let db = cookiesDB(for: profile) else { return .distantPast }
        return (try? db.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }

    /// Whether the profile holds cookies of the platform's sites. Only the cookie names' hosts are read (no values; they stay
    /// encrypted), from a read-only snapshot so a running Chrome is not disturbed.
    static func hasCookies(profile: String, for platform: WebSite) -> Bool {
        guard let db = cookiesDB(for: profile) else { return false }
        var handle: OpaquePointer?
        let uri = "file:" + db.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)! + "?immutable=1"
        guard sqlite3_open_v2(uri, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            sqlite3_close(handle)
            return false
        }
        defer { sqlite3_close(handle) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT DISTINCT host_key FROM cookies", -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let c = sqlite3_column_text(stmt, 0) else { continue }
            let host = String(cString: c).trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if platform.domains.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return true }
        }
        return false
    }
}

/// The login import tool `oneflow-logins` (ops/mac-publisher/logins, SweetCookieKit), carried next to agent-browser in
/// Contents/MacOS. `scan` lists the platforms' logins in the person's browsers and the old 发布机's ego profiles and never
/// shows a system window; `import` copies one, the same session, into a OneFlow profile and says who it is. A source marked
/// `locked` asks the Keychain once (「始终允许」 holds for this program from then on).
enum LoginImport {
    struct Source: Sendable {
        let path: String
        let browser: String
        let profile: String
        let locked: Bool
    }

    struct Imported: Sendable {
        let loggedIn: Bool
        let name: String?
        let number: String?
        let photoURL: String?
    }

    static var binary: String? {
        #if PUBFLOW_TESTING
        // The copy the Keychain already lets read ego and Chrome on this Mac (~/Library/Application Support/OneFlow/bin):
        // a test build's own copy would ask again.
        if let p = ProcessInfo.processInfo.environment["ONEFLOW_LOGINS"], FileManager.default.isExecutableFile(atPath: p) { return p }
        #endif
        if let p = Bundle.main.url(forAuxiliaryExecutable: "oneflow-logins")?.path, FileManager.default.isExecutableFile(atPath: p) { return p }
        return nil
    }

    private static var environment: [String: String] {
        var e = ["HOME": AgentBrowser.realHome, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "zh_CN.UTF-8",
                 "AGENT_BROWSER_IDLE_TIMEOUT_MS": "1200000"]
        if let ab = AgentBrowser.binary { e["OF_AGENT_BROWSER"] = ab }
        if let chrome = AgentBrowser.chrome { e["AGENT_BROWSER_EXECUTABLE_PATH"] = chrome }
        return e
    }

    /// `scan --platforms <p>`: where this platform is logged in outside OneFlow's own profiles (those are read by `LocalLogins`).
    static func scan(_ platform: WebSite) async -> [Source] {
        guard let binary else { return [] }
        let r = await Spawn.run(binary, ["scan", "--platforms", platform.rawValue], environment: environment, timeout: 90)
        guard r.ok, let o = (try? JSONSerialization.jsonObject(with: Data(r.out.utf8))) as? [String: Any],
              let rows = o["found"] as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard row["platform"] as? String == platform.rawValue, row["reader"] as? String != "oneflow",
                  let src = row["source"] as? [String: Any], let path = src["path"] as? String else { return nil }
            return Source(path: path, browser: src["browser"] as? String ?? "浏览器", profile: src["profile"] as? String ?? "",
                          locked: row["locked"] as? Bool ?? true)
        }
    }

    /// `import`: the login at `source` copied into OneFlow's profile `profile` (made if missing), then who it is read on the
    /// platform's page. `interactive` lets the Keychain ask (it waits for the person).
    static func copy(_ source: String, platform: WebSite, into profile: String, interactive: Bool) async throws -> Imported {
        guard let binary else { throw BrowserFailure("这个版本没有带登录导入工具") }
        var args = ["import", "--source", source, "--platform", platform.rawValue, "--account", profile]
        if interactive { args.append("--interactive") }
        let r = await Spawn.run(binary, args, environment: environment, timeout: interactive ? 600 : 180)
        let line = r.out.split(separator: "\n").last { $0.hasPrefix("{") }.map(String.init) ?? ""
        let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] ?? [:]
        if let code = o["error"] as? String {
            switch code {
            case "locked": throw BrowserFailure("需要授权读取这个浏览器的登录")
            case "no_login": throw BrowserFailure("这里已经没有\(platform.name)的登录")
            case "timeout": throw BrowserFailure("\(platform.name)页面打开超时")
            default: throw BrowserFailure("没能拷贝这份登录")
            }
        }
        guard r.ok, let loggedIn = o["loggedIn"] as? Bool else {
            throw BrowserFailure(r.timedOut ? "拷贝登录超时" : "没能拷贝这份登录")
        }
        return Imported(loggedIn: loggedIn && o["unknown"] == nil, name: o["name"] as? String,
                        number: (o["number"] as? String) ?? (o["number"] as? NSNumber)?.stringValue, photoURL: o["photoURL"] as? String)
    }
}
#endif
