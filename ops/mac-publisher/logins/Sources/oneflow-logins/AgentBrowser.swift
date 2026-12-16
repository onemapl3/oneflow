import Foundation

/// The bundled agent-browser (the same binary the OneFlow publisher drives). Settings match ops/mac-publisher/model/ab
/// so the account's browser is the one the publisher later reuses (a different UA or args starts a second browser).
struct AgentBrowser {
    let binary: String
    let session: String
    let profile: String?
    var cdpPort: Int?

    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/158.0.0.0 Safari/537.36"

    /// `--agent-browser`, then $OF_AGENT_BROWSER, then next to this program (the app bundle), then the repo's vendor copy.
    static func locate(_ explicit: String?) throws -> String {
        let me = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        let arch = Self.arch
        var candidates: [String] = []
        if let explicit { candidates.append(explicit) }
        if let env = ProcessInfo.processInfo.environment["OF_AGENT_BROWSER"] { candidates.append(env) }
        candidates += [
            me.appendingPathComponent("agent-browser").path,
            me.appendingPathComponent("agent-browser-darwin-\(arch)").path,
        ]
        // From ops/mac-publisher/logins/.build/<config>/ up to ops/mac-publisher/model/vendor.
        var dir = me
        for _ in 0..<5 {
            candidates.append(dir.appendingPathComponent("model/vendor/agent-browser/agent-browser-darwin-\(arch)").path)
            dir = dir.deletingLastPathComponent()
        }
        if let hit = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) { return hit }
        throw Failure("agent-browser not found (pass --agent-browser or run ops/mac-publisher/model/fetch-tools.sh)", code: "no_agent_browser")
    }

    static var arch: String {
        var info = utsname()
        uname(&info)
        let machine = withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return machine == "arm64" ? "arm64" : "x64"
    }

    @discardableResult
    func run(_ args: [String], stdin: String? = nil, timeout: TimeInterval = 90) throws -> String {
        var env = ProcessInfo.processInfo.environment
        // The browser follows the Mac's own network settings, not a proxy the calling shell happens to carry.
        for key in ["HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"] { env[key] = nil }
        env["AGENT_BROWSER_SESSION"] = self.session
        if let profile { env["AGENT_BROWSER_PROFILE"] = profile } else { env["AGENT_BROWSER_PROFILE"] = nil }
        env["AGENT_BROWSER_ARGS"] = "--disable-blink-features=AutomationControlled"
        env["AGENT_BROWSER_USER_AGENT"] = Self.userAgent
        var full = args
        if let cdpPort { full = ["--cdp", String(cdpPort)] + full }
        return try Proc.run(self.binary, full, env: env, stdin: stdin, timeout: timeout)
    }

    /// `--json` output is `{"success":…,"data":…,"error":…}`.
    func json(_ args: [String], stdin: String? = nil, timeout: TimeInterval = 90) throws -> Any? {
        let out = try self.run(args + ["--json"], stdin: stdin, timeout: timeout)
        guard let line = out.split(separator: "\n").last(where: { $0.hasPrefix("{") }),
              let obj = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
        else { throw Failure("agent-browser gave no JSON for \(args.first ?? "")") }
        if obj["success"] as? Bool == false {
            throw Failure("agent-browser \(args.first ?? ""): \(obj["error"] as? String ?? "failed")", code: "browser")
        }
        return obj["data"]
    }

    func close() { _ = try? self.run(["close"], timeout: 30) }
}

enum Proc {
    static func run(_ path: String, _ args: [String], env: [String: String]? = nil, stdin: String? = nil, timeout: TimeInterval) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        if let env { p.environment = env }
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let input = Pipe()
        p.standardInput = stdin == nil ? FileHandle.nullDevice : input
        final class Sink: @unchecked Sendable { var data = Data() }
        let outSink = Sink(), errSink = Sink()
        let group = DispatchGroup()
        group.enter(); DispatchQueue.global().async { outSink.data = out.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        group.enter(); DispatchQueue.global().async { errSink.data = err.fileHandleForReading.readDataToEndOfFile(); group.leave() }
        try p.run()
        if let stdin {
            input.fileHandleForWriting.write(Data(stdin.utf8))
            try? input.fileHandleForWriting.close()
        }
        let deadline = Date().addingTimeInterval(timeout)
        while p.isRunning && Date() < deadline { usleep(50_000) }
        if p.isRunning { p.terminate(); throw Failure("\(URL(fileURLWithPath: path).lastPathComponent) \(args.first ?? "") timed out", code: "timeout") }
        group.wait()
        let outData = outSink.data, errData = errSink.data
        let text = String(decoding: outData, as: UTF8.self)
        if p.terminationStatus != 0 {
            let e = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            // agent-browser --json reports its own errors on stdout.
            if text.contains("\"success\"") { return text }
            throw Failure("\(URL(fileURLWithPath: path).lastPathComponent) \(args.first ?? "") failed: \(String(e.prefix(300)))")
        }
        return text
    }
}
