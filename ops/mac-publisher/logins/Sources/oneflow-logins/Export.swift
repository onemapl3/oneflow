import Foundation
import SweetCookieKit

/// A cookie as agent-browser's `state save` writes it and `state load` reads it.
struct StateCookie {
    var name: String
    var value: String
    /// Leading dot for a domain cookie, bare host for a host-only one.
    var domain: String
    var path: String
    /// Seconds since 1970, or -1 for a session cookie.
    var expires: Double
    var httpOnly: Bool
    var secure: Bool
    var sameSite: String?

    var json: [String: Any] {
        var o: [String: Any] = ["name": name, "value": value, "domain": domain, "path": path, "expires": expires,
                                "httpOnly": httpOnly, "secure": secure, "session": expires < 0]
        if let sameSite { o["sameSite"] = sameSite }
        return o
    }
}

enum Export {
    /// Reads the platform's cookies from `source`, decrypted by whatever already holds the key (see LoginSource.Reader).
    static func cookies(from source: LoginSource, platform: Platform, interactive: Bool, agentBrowser: String) throws -> [StateCookie] {
        let all: [StateCookie]
        switch source.reader {
        case .oneflow:
            all = try self.viaAgentBrowser(profileRoot: URL(fileURLWithPath: source.path), agentBrowser: agentBrowser)
        case .keychain:
            all = try self.viaKeychain(source: source, platform: platform, interactive: interactive)
        }
        let now = Date().timeIntervalSince1970
        return all.filter {
            platform.owns(host: $0.domain)
                && !platform.excludedCookies.contains($0.name)
                && ($0.expires < 0 || $0.expires > now)
        }
    }

    static func stateData(_ cookies: [StateCookie]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["cookies": cookies.map(\.json), "origins": [Any]()], options: [.sortedKeys])
    }

    /// Only the two files cookie decryption needs are copied: the cookie database and Local State. Never the
    /// whole profile (no Login Data, Web Data, sync or Google account state that a browser could refresh).
    private static func copyCookieFiles(profileDir: URL, localState: URL, into userData: URL) throws {
        let fm = FileManager.default
        let target = userData.appendingPathComponent("Default", isDirectory: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if fm.fileExists(atPath: localState.path) {
            try fm.copyItem(at: localState, to: userData.appendingPathComponent("Local State"))
        }
        // Pick the existing, non-empty, most recently modified cookie DB (Network/Cookies vs Cookies).
        guard let db = SourceCatalog.newestCookieDB(in: profileDir) else {
            throw Failure("no cookie database in \(profileDir.path)", code: "no_source")
        }
        let dest = db.deletingLastPathComponent().lastPathComponent == "Network"
            ? target.appendingPathComponent("Network", isDirectory: true) : target
        try fm.createDirectory(at: dest, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.copyItem(at: db, to: dest.appendingPathComponent("Cookies"))
        for suffix in ["-wal", "-shm", "-journal"] {
            let side = URL(fileURLWithPath: db.path + suffix)
            if fm.fileExists(atPath: side.path) {
                try? fm.copyItem(at: side, to: URL(fileURLWithPath: dest.appendingPathComponent("Cookies").path + suffix))
            }
        }
    }

    // MARK: OneFlow's own profiles

    /// agent-browser opens a copy of the two cookie files (its Chrome holds the same mock-keychain key) and saves
    /// the state. Nothing is navigated, so the session is not touched.
    private static func viaAgentBrowser(profileRoot: URL, agentBrowser: String) throws -> [StateCookie] {
        try Temp.withDirectory { dir in
            let userData = dir.appendingPathComponent("profile", isDirectory: true)
            try self.copyCookieFiles(profileDir: profileRoot.appendingPathComponent("Default"),
                                     localState: profileRoot.appendingPathComponent("Local State"), into: userData)
            let ab = AgentBrowser(binary: agentBrowser, session: "oneflow-logins-\(getpid())", profile: userData.path)
            defer { ab.close() }
            let file = dir.appendingPathComponent("state.json")
            try ab.run(["state", "save", file.path], timeout: 60)
            return try self.readState(file)
        }
    }

    // MARK: Keychain (ego lite and other Chromium browsers), Firefox, Safari

    private static func viaKeychain(source: LoginSource, platform: Platform, interactive: Bool) throws -> [StateCookie] {
        guard let store = source.store else { throw Failure("no cookie store for \(source.path)", code: "no_source") }
        let query = BrowserCookieQuery(domains: platform.domains, domainMatch: .suffix)
        let client = BrowserCookieClient()
        let load = { try client.records(matching: query, in: store) }

        // 1. Try silent direct read first (even when interactive == true, so we never prompt if already authorized).
        do {
            let records = try ChromiumKeychain.withUserInteraction(allowed: false) {
                try BrowserCookieKeychainAccessGate.withUserInteractionDisallowed(load)
            }
            return self.convert(records)
        } catch let error as BrowserCookieError {
            guard case .accessDenied = error else {
                throw Failure(error.localizedDescription, code: "unreadable")
            }
        }

        // 2. If /usr/bin/security is already in this browser's Safe Storage decrypt ACL, decrypt a copy with zero prompts.
        if let db = source.cookiesDB, ChromiumKeychain.canReadViaSecurityCLI(browser: store.browser) {
            return try ChromiumKeychain.readCookiesViaSecurityCLI(db: db, browser: store.browser, platform: platform)
        }

        // 3. Otherwise, only prompt the Keychain when explicitly running interactively.
        guard interactive else {
            throw Failure("\(source.browser) cookies need one Keychain permission; rerun with --interactive", code: "locked")
        }
        do {
            let records = try ChromiumKeychain.withUserInteraction(allowed: true, load)
            return self.convert(records)
        } catch let error as BrowserCookieError {
            if case .accessDenied = error {
                throw Failure("the Keychain did not allow reading \(source.browser)'s cookies", code: "locked")
            }
            throw Failure(error.localizedDescription, code: "unreadable")
        }
    }

    private static func convert(_ records: [BrowserCookieRecord]) -> [StateCookie] {
        records.map { r in
            let sameSite: String? = switch r.sameSitePolicy {
            case .some(.sameSiteStrict): "Strict"
            case .some(.sameSiteLax): "Lax"
            case .some(let other) where other.rawValue.lowercased() == "none": "None"
            default: nil
            }
            return StateCookie(name: r.name, value: r.value, domain: r.scope == .domain ? "." + r.domain : r.domain,
                               path: r.path, expires: r.expires?.timeIntervalSince1970 ?? -1,
                               httpOnly: r.isHTTPOnly, secure: r.isSecure, sameSite: sameSite)
        }
    }

    private static func readState(_ file: URL) throws -> [StateCookie] {
        guard let obj = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any],
              let cookies = obj["cookies"] as? [[String: Any]]
        else { throw Failure("agent-browser saved no cookies", code: "browser") }
        return cookies.compactMap { c in
            guard let name = c["name"] as? String, let value = c["value"] as? String, let domain = c["domain"] as? String else { return nil }
            let session = c["session"] as? Bool ?? false
            return StateCookie(name: name, value: value, domain: domain, path: c["path"] as? String ?? "/",
                               expires: session ? -1 : (c["expires"] as? Double ?? -1),
                               httpOnly: c["httpOnly"] as? Bool ?? false, secure: c["secure"] as? Bool ?? false,
                               sameSite: c["sameSite"] as? String)
        }
    }
}
