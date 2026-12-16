import Foundation

/// The whole copy as the Mac app runs it: read the source's cookies for one platform, put them into the account's
/// OneFlow profile, open the platform's publish page there, and say whether it is logged in and as whom.
enum Import {
    struct Options {
        var source: LoginSource
        var platform: Platform
        var account: String
        var profileDir: String?
        var interactive = false
        var screenshot: String?
        var keepOpen = false
        var agentBrowser: String
    }

    static func run(_ o: Options) throws -> [String: Any] {
        let cookies = try Export.cookies(from: o.source, platform: o.platform, interactive: o.interactive, agentBrowser: o.agentBrowser)
        guard cookies.contains(where: { o.platform.loginCookies.contains($0.name) }) else {
            throw Failure("\(o.source.browser) \(o.source.profile) has no \(o.platform.name) login", code: "no_login")
        }
        let profile = o.profileDir ?? SourceCatalog.oneflowRoot.appendingPathComponent(o.account, isDirectory: true).path
        try FileManager.default.createDirectory(atPath: profile, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let ab = AgentBrowser(binary: o.agentBrowser, session: "oneflow-\(o.account)", profile: profile)
        // The state file lives only for the load: 0600 inside a 0700 folder, removed right after.
        try Temp.withDirectory { dir in
            let file = dir.appendingPathComponent("state.json")
            try Temp.writePrivate(try Export.stateData(cookies), to: file)
            try ab.run(["state", "load", file.path], timeout: 90)
        }
        defer { if !o.keepOpen { ab.close() } }

        var seen: [String: Any] = [:]
        if o.platform.key == "bili" {
            // B站's account comes from its nav API; the publish page then shows the login holds there too.
            try ab.run(["open", o.platform.homeURL], timeout: 60)
            seen = try self.poll(ab, o.platform, seconds: 15)
            if seen["state"] as? String == "in" {
                try ab.run(["open", o.platform.publishURL], timeout: 60)
                let page = try self.poll(ab, o.platform, seconds: 25)
                if page["state"] as? String == "out" { seen = page }
                seen["where"] = page["where"]
            }
        } else {
            try ab.run(["open", o.platform.publishURL], timeout: 60)
            seen = try self.poll(ab, o.platform, seconds: 30)
            if seen["state"] as? String == "in", seen["name"] == nil || seen["number"] == nil {
                // The page's own account data often arrives a moment after the publish box.
                let later = try self.poll(ab, o.platform, seconds: 6, needIdentity: true)
                for key in ["name", "number", "photoURL"] where seen[key] == nil { seen[key] = later[key] }
            }
            if seen["state"] as? String == "in", seen["name"] == nil || seen["number"] == nil {
                try ab.run(["open", o.platform.homeURL], timeout: 60)
                let home = try self.poll(ab, o.platform, seconds: 12, needIdentity: true)
                for key in ["name", "number", "photoURL"] where seen[key] == nil { seen[key] = home[key] }
                try ab.run(["open", o.platform.publishURL], timeout: 60)
                _ = try self.poll(ab, o.platform, seconds: 20)
            }
        }
        if let shot = o.screenshot { _ = try? ab.run(["screenshot", shot], timeout: 30) }

        let state = seen["state"] as? String ?? "wait"
        var out: [String: Any] = [
            "platform": o.platform.key, "account": o.account, "profile": profile,
            "source": ["browser": o.source.browser, "profile": o.source.profile, "path": o.source.path],
            "cookies": cookies.count, "loggedIn": state == "in",
        ]
        if state == "wait" { out["unknown"] = "the publish page did not finish loading" }
        for key in ["name", "number", "photoURL", "where"] { if let v = seen[key] { out[key] = v } }
        return out
    }

    /// Re-reads the page until it shows logged in (with identity, when asked) or logged out.
    private static func poll(_ ab: AgentBrowser, _ platform: Platform, seconds: TimeInterval, needIdentity: Bool = false) throws -> [String: Any] {
        let js = IdentifyScript.source(platform: platform.key)
        let deadline = Date().addingTimeInterval(seconds)
        var last: [String: Any] = ["state": "wait"]
        repeat {
            if let data = try? ab.json(["eval", "--stdin"], stdin: js, timeout: 30) {
                let value = (data as? [String: Any])?["result"] ?? data
                if let dict = value as? [String: Any] { last = dict }
                else if let text = value as? String, let dict = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] { last = dict }
            }
            let state = last["state"] as? String
            if state == "out" { return last }
            if state == "in", !needIdentity || last["name"] != nil { return last }
            usleep(1_000_000)
        } while Date() < deadline
        return last
    }
}
