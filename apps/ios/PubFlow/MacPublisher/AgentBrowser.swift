#if targetEnvironment(macCatalyst)
import Darwin
import Foundation
import UIKit

enum AgentBrowser {
    /// The user's real home, also when a test launch gives the app another one (CFFIXED_USER_HOME): the browser profiles
    /// belong to this Mac, not to one copy of the app's data.
    static let realHome: String = {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir { return String(cString: dir) }
        return NSHomeDirectory()
    }()

    /// ~/Library/Application Support/OneFlow: the browser profiles (browser/<profile>) and what the publisher keeps beside them.
    static var oneflowRoot: URL { URL(fileURLWithPath: realHome).appending(path: "Library/Application Support/OneFlow", directoryHint: .isDirectory) }
    static var profilesRoot: URL { oneflowRoot.appending(path: "browser", directoryHint: .isDirectory) }

    /// agent-browser inside the app (Contents/MacOS/agent-browser), or, in a test build, one named by ONEFLOW_AGENT_BROWSER
    /// (first: a test copy of the app carries the real one too).
    static var binary: String? {
        #if PUBFLOW_TESTING
        if let p = ProcessInfo.processInfo.environment["ONEFLOW_AGENT_BROWSER"], FileManager.default.isExecutableFile(atPath: p) { return p }
        #endif
        if let p = Bundle.main.url(forAuxiliaryExecutable: "agent-browser")?.path, FileManager.default.isExecutableFile(atPath: p) { return p }
        return nil
    }

    /// The Mac's own Chrome (the profiles are made by it); a Chrome for Testing kept in OneFlow's folder when there is none.
    static var chrome: String? {
        let candidates = ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                          realHome + "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
                          oneflowRoot.path + "/chrome/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Why web posts cannot run on this Mac, in the person's words; nil when they can.
    static var missing: String? {
        if binary == nil { return "这个版本的 OneFlow 没有带网页发布工具" }
        if chrome == nil { return "这台 Mac 上没有 Google Chrome" }
        return nil
    }

    /// A normal Chrome's: headless Chrome otherwise says "HeadlessChrome", which some sites turn away.
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/158.0.0.0 Safari/537.36"

    static func profileDir(_ profile: String) -> URL { profilesRoot.appending(path: profile, directoryHint: .isDirectory) }

    /// One account's browser. Every call for it carries the same settings, or agent-browser starts another browser
    /// ("Unknown ref", an empty page).
    struct Session: Sendable, Hashable {
        let profile: String
        /// A window the person can use (X's login), not a hidden browser.
        var headed = false

        var name: String { "oneflow-" + profile }

        var environment: [String: String] {
            var e: [String: String] = [
                "HOME": AgentBrowser.realHome,
                "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                "LANG": "zh_CN.UTF-8",
                "AGENT_BROWSER_SESSION": name,
                "AGENT_BROWSER_PROFILE": AgentBrowser.profileDir(profile).path,
                // Chrome's start-up clone of its own program (hard links into the temp folder) was checked against
                // OneFlow, the app that started it, which may not change apps: macOS said 「已阻止 "OneFlow" 修改 Mac 上的
                // App」 at every post. Chrome keeps only the last --disable-features, so agent-browser's
                // own (Translate, nothing a hidden browser shows) gives way to this one; a comma here would split it.
                "AGENT_BROWSER_ARGS": "--disable-blink-features=AutomationControlled,--disable-features=MacAppCodeSignClone",
                "AGENT_BROWSER_USER_AGENT": AgentBrowser.userAgent,
                // A browser nobody used for 20 minutes goes away by itself.
                "AGENT_BROWSER_IDLE_TIMEOUT_MS": "1200000",
                // Big pages: the model reads at most this much at once.
                "AGENT_BROWSER_MAX_OUTPUT": "40000",
            ]
            if let chrome = AgentBrowser.chrome { e["AGENT_BROWSER_EXECUTABLE_PATH"] = chrome }
            if headed { e["AGENT_BROWSER_HEADED"] = "1" }
            return e
        }
    }

    /// One agent-browser command for `session`, as is.
    static func run(_ session: Session, _ args: [String], input: Data? = nil, timeout: TimeInterval = 60) async -> Spawn.Result {
        guard let binary else { return Spawn.Result(code: -1, out: "", err: missing ?? "", timedOut: false) }
        try? FileManager.default.createDirectory(at: profileDir(session.profile), withIntermediateDirectories: true)
        let r = await Spawn.run(binary, args, environment: session.environment, input: input, timeout: timeout)
        if !r.ok, (r.out + r.err).contains("DevToolsActivePort"), await freeProfile(session) {
            return await Spawn.run(binary, args, environment: session.environment, input: input, timeout: timeout)
        }
        return r
    }

    private static func freeProfile(_ session: Session) async -> Bool {
        let ps = await Spawn.run("/bin/ps", ["-axo", "pid=,ppid=,command="], environment: ["PATH": "/usr/bin:/bin"], timeout: 10)
        let flag = "--user-data-dir=" + profileDir(session.profile).path
        var ended = false
        for line in ps.out.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard parts.count == 3, let pid = Int32(parts[0]), parts[1] == "1" else { continue }
            let command = String(parts[2])
            guard command.contains(flag + " ") || command.hasSuffix(flag) else { continue }
            if kill(pid, SIGTERM) == 0 { ended = true }
        }
        if ended { try? await Task.sleep(for: .seconds(2)) }
        return ended
    }

    /// `--json` output: `data` on success, the error's text otherwise.
    static func json(_ session: Session, _ args: [String], input: Data? = nil, timeout: TimeInterval = 60) async throws -> Any? {
        let r = await run(session, ["--json"] + args, input: input, timeout: timeout)
        if r.timedOut { throw BrowserFailure("浏览器没有及时回应") }
        let line = r.out.split(separator: "\n").last { $0.hasPrefix("{") }
        guard let line, let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else {
            throw BrowserFailure(r.lastLine.isEmpty ? "浏览器没有返回结果" : String(r.lastLine.prefix(160)))
        }
        if obj["success"] as? Bool == true { return obj["data"] }
        throw BrowserFailure(String(((obj["error"] as? String) ?? "浏览器操作失败").prefix(160)))
    }

    /// Runs `script` in the page (the app's own reading of a page: who is logged in, where the login code is). The model is
    /// never given eval.
    static func eval(_ session: Session, _ script: String, timeout: TimeInterval = 30) async throws -> Any? {
        let data = try await json(session, ["eval", "--stdin"], input: Data(script.utf8), timeout: timeout)
        return (data as? [String: Any])?["result"]
    }

    static func open(_ session: Session, _ url: String, timeout: TimeInterval = 45) async throws {
        _ = try await json(session, ["open", url], timeout: timeout)
        if !session.headed { await front(session) }
    }

    /// Makes the hidden browser's page the shown one. Its page can count as not shown (document.visibilityState
    /// "hidden"): it then never finishes a slide-in, and 小红书's 草稿箱 stayed outside the window. Choosing the tab
    /// again shows it. Not for a window the person uses: that would come to the front.
    private static func front(_ session: Session) async {
        guard let list = (try? await json(session, ["tab", "list"], timeout: 15)) as? [String: Any],
              let id = (list["tabs"] as? [[String: Any]])?.first(where: { $0["active"] as? Bool == true })?["tabId"] as? String else { return }
        _ = await run(session, ["tab", id], timeout: 15)
    }

    static func url(_ session: Session) async -> String? {
        (try? await json(session, ["get", "url"], timeout: 15)).flatMap { ($0 as? [String: Any])?["url"] as? String }
    }

    /// The viewport as a PNG file.
    static func screenshot(_ session: Session, to file: URL) async throws {
        try? FileManager.default.removeItem(at: file)
        _ = try await json(session, ["screenshot", file.path], timeout: 30)
        guard FileManager.default.fileExists(atPath: file.path) else { throw BrowserFailure("没截到图") }
    }

    /// The part of the viewport at `rect` (CSS pixels), as a PNG: a login code, never the whole login page.
    static func clip(_ session: Session, rect: CGRect, scale: CGFloat) async throws -> Data {
        let file = FileManager.default.temporaryDirectory.appending(path: "oneflow-clip-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try await screenshot(session, to: file)
        guard let image = UIImage(contentsOfFile: file.path)?.cgImage else { throw BrowserFailure("截图读不出来") }
        let r = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale).integral
        guard let part = image.cropping(to: r), let png = UIImage(cgImage: part).pngData() else { throw BrowserFailure("没截到二维码") }
        return png
    }

    /// Asks `check` every `every` seconds for up to `seconds` (the fixed steps' waits).
    @MainActor static func poll(_ seconds: Double, every: Double = 1, _ check: () async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            if await check() { return true }
            try? await Task.sleep(for: .seconds(every))
        } while Date() < end
        return false
    }

    /// Runs a fixed step's page script with `args` (put in for `__ARGS__`); the scripts answer JSON text.
    @MainActor static func js(_ s: Session, _ script: String, _ args: [String: Any] = [:]) async -> [String: Any]? {
        guard let data = try? JSONSerialization.data(withJSONObject: args), let json = String(data: data, encoding: .utf8),
              let r = try? await eval(s, script.replacingOccurrences(of: "__ARGS__", with: json)) else { return nil }
        if let t = r as? String { return (try? JSONSerialization.jsonObject(with: Data(t.utf8))) as? [String: Any] }
        return r as? [String: Any]
    }

    /// Ends the account's browser (the profile stays, with its login). Also lets go of a window left from a login.
    static func close(_ session: Session) async {
        _ = await run(session, ["close"], timeout: 20)
    }
}

struct BrowserFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
#endif
