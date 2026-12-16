import Foundation
import SweetCookieKit

// oneflow-logins — every command prints one JSON object on stdout. Errors: {"error":<code>,"message":…}, exit 1.
// Cookie values are never printed; files carrying them are 0600 and the import removes its own.
//
//   scan   [--platforms xhs,dy,sph,bili,x,wx] [--no-keychain]
//   export --source <path> --platform <key> --out <file> [--interactive]
//   import --source <path> --platform <key> --account <id> [--profile-dir <dir>] [--interactive]
//          [--screenshot <png>] [--keep-open]
//   (all take --agent-browser <path>; default: next to this program, then $OF_AGENT_BROWSER)

func emit(_ object: Any) {
    let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    FileHandle.standardOutput.write(data + Data("\n".utf8))
}

struct Args {
    var command: String
    var values: [String: String] = [:]
    var flags: Set<String> = []

    init(_ argv: [String]) throws {
        guard let first = argv.first else { throw Failure("usage: oneflow-logins scan|export|import …", code: "usage") }
        self.command = first
        var i = 1
        let flagNames: Set<String> = ["--interactive", "--keep-open", "--no-keychain"]
        while i < argv.count {
            let a = argv[i]
            if flagNames.contains(a) { self.flags.insert(a); i += 1; continue }
            guard a.hasPrefix("--"), i + 1 < argv.count else { throw Failure("unexpected argument \(a)", code: "usage") }
            self.values[a] = argv[i + 1]
            i += 2
        }
    }

    func require(_ key: String) throws -> String {
        guard let v = self.values[key], !v.isEmpty else { throw Failure("\(self.command) needs \(key)", code: "usage") }
        return v
    }
}

/// Lists, without any system prompt, which sources hold a login for which platform.
func scan(platforms: [Platform], keychain: Bool) -> [String: Any] {
    var found: [[String: Any]] = []
    var problems: [[String: Any]] = []
    let now = Date()
    for source in SourceCatalog.all() {
        var lockedProbe: Bool?
        for platform in platforms {
            var count = 0
            var loggedIn = false
            var locked = false
            if let db = source.cookiesDB {
                // Chromium: names and expiry are readable without the key.
                guard let hits = try? NameScan.hits(db: db, platform: platform) else { continue }
                count = hits.count
                loggedIn = hits.contains { platform.loginCookies.contains($0.name) && ($0.expires.map { $0 > now } ?? true) }
                if loggedIn, source.reader == .keychain {
                    if lockedProbe == nil {
                        // The library's background mode: asks the Keychain without UI; "interaction needed" = locked.
                        lockedProbe = keychain ? probeLocked(source, platform) : nil
                    }
                    locked = lockedProbe ?? true
                }
            } else if let store = source.store {
                // Firefox and Safari keep values in the clear (Safari needs Full Disk Access).
                do {
                    let records = try BrowserCookieClient().records(
                        matching: BrowserCookieQuery(domains: platform.domains, domainMatch: .suffix), in: store)
                        .filter { platform.owns(host: $0.domain) }
                    count = records.count
                    loggedIn = records.contains { platform.loginCookies.contains($0.name) }
                } catch {
                    problems.append(["source": ["browser": source.browser, "profile": source.profile, "path": source.path],
                                     "message": error.localizedDescription])
                    break
                }
            }
            guard loggedIn else { continue }
            found.append([
                "source": ["browser": source.browser, "profile": source.profile, "path": source.path],
                "platform": platform.key, "cookies": count, "locked": locked, "reader": source.reader.rawValue,
            ])
        }
    }
    var out: [String: Any] = ["found": found]
    if !problems.isEmpty { out["unreadable"] = problems }
    return out
}

func probeLocked(_ source: LoginSource, _ platform: Platform) -> Bool {
    guard let store = source.store else { return true }
    do {
        _ = try ChromiumKeychain.withUserInteraction(allowed: false) {
            try BrowserCookieKeychainAccessGate.withUserInteractionDisallowed {
                try BrowserCookieClient().records(matching: BrowserCookieQuery(domains: platform.domains, domainMatch: .suffix), in: store)
            }
        }
        return false
    } catch {
        if source.cookiesDB != nil, ChromiumKeychain.canReadViaSecurityCLI(browser: store.browser) {
            return false
        }
        return true
    }
}

do {
    let args = try Args(Array(CommandLine.arguments.dropFirst()))
    switch args.command {
    case "scan":
        emit(scan(platforms: try Platforms.list(args.values["--platforms"]), keychain: !args.flags.contains("--no-keychain")))
    case "export":
        let source = try SourceCatalog.find(try args.require("--source"))
        guard let platform = Platforms.named(try args.require("--platform")) else { throw Failure("unknown platform", code: "usage") }
        let out = URL(fileURLWithPath: try args.require("--out"))
        let cookies = try Export.cookies(from: source, platform: platform, interactive: args.flags.contains("--interactive"),
                                         agentBrowser: try AgentBrowser.locate(args.values["--agent-browser"]))
        try Temp.writePrivate(try Export.stateData(cookies), to: out)
        emit(["out": out.path, "platform": platform.key, "cookies": cookies.count,
              "loggedIn": cookies.contains { platform.loginCookies.contains($0.name) }])
    case "import":
        let source = try SourceCatalog.find(try args.require("--source"))
        guard let platform = Platforms.named(try args.require("--platform")) else { throw Failure("unknown platform", code: "usage") }
        let account = try args.require("--account")
        guard account.range(of: #"^[A-Za-z0-9._-]{1,64}$"#, options: .regularExpression) != nil else {
            throw Failure("account ids are letters, digits, . _ -", code: "usage")
        }
        emit(try Import.run(.init(
            source: source, platform: platform, account: account, profileDir: args.values["--profile-dir"],
            interactive: args.flags.contains("--interactive"), screenshot: args.values["--screenshot"],
            keepOpen: args.flags.contains("--keep-open"), agentBrowser: try AgentBrowser.locate(args.values["--agent-browser"]))))
    default:
        throw Failure("unknown command \(args.command)", code: "usage")
    }
} catch let f as Failure {
    emit(["error": f.code, "message": f.description])
    exit(1)
} catch {
    emit(["error": "failed", "message": String(describing: error)])
    exit(1)
}
