#if targetEnvironment(macCatalyst)
import Combine
import Foundation
import UIKit

@MainActor
final class MacWorker: ObservableObject {
    static let shared = MacWorker()

    struct Config {
        let relay: URL
        let tokenFile: URL
        /// A test relay on this Mac: every job is only filled (试运行), whatever it says.
        let test: Bool
    }

    @Published private(set) var running = false
    /// What it is doing now, in a few words (shown on the 发布机 page).
    @Published private(set) var line = ""
    @Published private(set) var problem: String?
    @Published private(set) var lastSeen: Date?

    static let onKey = "oneflow.macPublisher.on"
    let config: Config?
    private let instance = UUID().uuidString.lowercased()
    private let platforms = WebSite.allCases.map(\.rawValue)
    private var token = ""
    private var loop: Task<Void, Never>?
    private var beats: Task<Void, Never>?
    private var watcher: Task<Void, Never>?
    private var busy = false
    private var remoteActive = false
    private var doing: [String: Any]?
    private var acknowledged: String?
    private var checkRequested = true
    private var lastSweep = Date.distantPast
    private var loginsChecked: TimeInterval?
    private var completedSweep: String?
    private var removals: [[String: Any]] = []
    private var watchEnabled = false
    private var wake = false
    private var kind = "mac"
    private lazy var name: String = Self.machineName(test: config?.test == true)

    private init() {
        let env = ProcessInfo.processInfo.environment
        guard let address = env["ONEFLOW_RELAY"], let relay = RelayAddress.parse(address),
              relay.scheme == "https", let file = env["ONEFLOW_WORKER_TOKEN_FILE"], !file.isEmpty else {
            config = nil
            return
        }
        let local = ["localhost", "127.0.0.1"].contains(relay.host ?? "")
        config = Config(relay: relay, tokenFile: URL(fileURLWithPath: file), test: local)
    }

    /// On at launch when it was left on (a test relay: always).
    func resume() {
        WebAccounts.shared.dropPending()
        LocalLogins.discardProbes()
        if config?.test == true || UserDefaults.standard.bool(forKey: Self.onKey) { start() }
    }

    var hasToken: Bool { config.map { FileManager.default.fileExists(atPath: $0.tokenFile.path) } ?? false }

    func setOn(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.onKey)
        on ? start() : stop()
    }

    func start() {
        guard loop == nil, let config else { return }
        guard let t = try? String(contentsOf: config.tokenFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else {
            problem = "这台 Mac 上没有发布机令牌"
            return
        }
        token = t
        problem = nil
        running = true
        line = "正在连接"
        beats = Task { [weak self] in
            let kind = await Self.macKind()
            self?.kind = kind
            while !Task.isCancelled {
                await self?.heartbeat()
                try? await Task.sleep(for: .seconds(40))
            }
        }
        loop = Task { [weak self] in await self?.work() }
        CloudSync.shared.publisherChanged()
    }

    func stop() {
        loop?.cancel(); beats?.cancel(); watcher?.cancel()
        loop = nil; beats = nil; watcher = nil
        running = false
        line = ""
        CloudSync.shared.publisherChanged()
    }

    // MARK: Relay

    struct RelayError: Error { let status: Int; let text: String }

    private func api(_ path: String, method: String = "GET", json: Any? = nil, timeout: TimeInterval = 45) async throws -> Any? {
        guard let config else { throw RelayError(status: 0, text: "no relay") }
        let retry = method == "GET" || path.hasPrefix("jobs/")
        let backoff: [Double] = retry ? [2, 5, 10, 20] : []
        var attempt = 0
        while true {
            var request = URLRequest(url: URL(string: path, relativeTo: config.relay)!)
            request.httpMethod = method
            request.timeoutInterval = timeout
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            if let json {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: json)
            }
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 401 { problem = "发布机令牌失效"; throw RelayError(status: 401, text: "") }
                if status == 204 { return nil }
                if (200..<300).contains(status) { lastSeen = Date(); problem = nil; return try? JSONSerialization.jsonObject(with: data) }
                let text = String(decoding: data.prefix(120), as: UTF8.self)
                if ![429, 502, 503, 504, 520, 521, 522, 523, 524].contains(status) || attempt >= backoff.count {
                    throw RelayError(status: status, text: text)
                }
            } catch let e as RelayError {
                throw e
            } catch {
                if attempt >= backoff.count { throw error }
            }
            try await Task.sleep(for: .seconds(backoff[attempt]))
            attempt += 1
        }
    }

    private func download(_ job: String, _ name: String, to file: URL) async throws {
        guard let config else { return }
        var request = URLRequest(url: URL(string: "jobs/\(job)/files/\(name)", relativeTo: config.relay)!)
        request.timeoutInterval = 300
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        var lastError: Error?
        for wait in [0.0, 2, 5, 10, 20] {
            if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
            do {
                let (tmp, response) = try await URLSession.shared.download(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard status == 200 else { throw RelayError(status: status, text: "GET files/\(name)") }
                try? FileManager.default.removeItem(at: file)
                try FileManager.default.moveItem(at: tmp, to: file)
                return
            } catch { lastError = error }
        }
        throw lastError ?? RelayError(status: 0, text: name)
    }

    /// "ok", "cancelled" (409: the phone took it back) or "error". `scan`: the code the platform waits on, for the phone
    /// to show and send to another screen (PNG); a report without one ends the last one.
    @discardableResult
    private func report(_ job: String, _ platform: String, _ state: String, _ message: String? = nil,
                        submitted: [String: Any]? = nil, phase: String? = nil, url: String? = nil, scan: Data? = nil) async -> String {
        var status: [String: Any] = ["platform": platform, "state": state]
        if let scan { status["scan"] = scan.base64EncodedString() }
        if let message { status["message"] = String(message.prefix(200)) }
        if let submitted { status["submitted"] = submitted }
        if let phase { status["phase"] = phase }
        if let url { status["url"] = url }
        do { _ = try await api("jobs/\(job)/status", method: "POST", json: status); return "ok" }
        catch let e as RelayError where e.status == 409 { return "cancelled" }
        catch { return "error" }
    }

    func heartbeat() async {
        guard running else { return }
        let accounts = WebAccounts.shared
        var body: [String: Any] = [
            "name": name, "logins": accounts.logins, "busy": busy || remoteActive, "instance": instance, "version": "3",
            "kind": kind, "platforms": platforms, "remoteLogin": "qr",
            "capabilities": ["account", "nativeSchedule", "wxNativeSchedule", "cancel"],
            "accountsRevision": accounts.revision,
        ]
        if let loginsChecked { body["loginsChecked"] = loginsChecked }
        if let completedSweep { body["completedSweep"] = completedSweep }
        if let d = doing ?? (remoteActive ? ["step": "login"] : nil) { body["doing"] = d }
        if acknowledged != accounts.revision {
            let s = accounts.snapshot()
            body["accounts"] = s.accounts
            body["platformAccounts"] = s.platformAccounts
        }
        do {
            let reply = try await api("worker/heartbeat", method: "POST", json: body) as? [String: Any] ?? [:]
            acknowledged = reply["accountsRevision"] as? String
            if let r = reply["removeAccounts"] as? [[String: Any]], !r.isEmpty { removals = r; wake = true }
            if reply["checkLogins"] as? Bool == true { checkRequested = true; wake = true }
            watchEnabled = reply["loginWait"] as? Bool == true
            if watchEnabled, watcher == nil { watcher = Task { [weak self] in await self?.watchLogins() } }
            if line == "正在连接" { line = "等待新稿" }
        } catch {
            if problem == nil { problem = "连不上中转服务" }
        }
    }

    // MARK: The loop

    private func work() async {
        while !Task.isCancelled {
            var worked = false
            if !remoteActive {
                await cleanRemoved()
                if checkRequested && Date().timeIntervalSince(lastSweep) > 60 || Date().timeIntervalSince(lastSweep) > 3600 {
                    await checkLogins()
                }
                do {
                    if let job = try await api("worker/claim", method: "POST",
                                               json: ["can": ["cover", "account", "bili", "nativeSchedule", "wxNativeSchedule"]]) as? [String: Any] {
                        worked = true
                        busy = true
                        await heartbeat()
                        await handle(job)
                        busy = false
                        doing = nil
                        line = "等待新稿"
                        await heartbeat()
                    }
                } catch {}
            }
            if !worked {
                wake = false
                for _ in 0..<6 where !wake && !Task.isCancelled { try? await Task.sleep(for: .seconds(1)) }
            }
        }
    }

    private func cleanRemoved() async {
        let waiting = removals
        removals = []
        guard !waiting.isEmpty else { return }
        for item in waiting {
            guard let p = (item["platform"] as? String).flatMap(WebSite.init(rawValue:)), let id = item["account"] as? String,
                  id.hasPrefix("a_"), let row = WebAccounts.shared.account(p, id) else { continue }
            WebAccounts.shared.forget(row, removeProfile: true)
        }
        acknowledged = nil
        await heartbeat()
    }

    /// Who is logged in on every account, read on each platform's page.
    func checkLogins() async {
        lastSweep = Date()
        checkRequested = false
        line = "正在检查登录"
        var confirmed = false
        for row in WebAccounts.shared.confirmed {
            if remoteActive || busy { return }
            let who = await WebAccounts.read(row)
            await AgentBrowser.close(row.session)
            confirmed = confirmed || who.state != "unknown"
            WebAccounts.shared.set(row, who)
        }
        if confirmed { loginsChecked = Date().timeIntervalSince1970 }
        completedSweep = WebAccounts.shared.revision
        line = "等待新稿"
        await heartbeat()
    }

    // MARK: A job

    private static let order: [String] = ["xhs", "dy", "sph", "bili", "x", "wx", "mo"]

    private func handle(_ m: [String: Any]) async {
        guard let id = m["id"] as? String, id.range(of: #"^[A-Za-z0-9_-]{1,80}$"#, options: .regularExpression) != nil else { return }
        let specs = m["platforms"] as? [String: [String: Any]] ?? [:]
        if let original = m["verifySubmission"] as? [String: Any] {
            await verifyScheduled(id, m, specs, original)
            return
        }
        let dry = config?.test == true || m["dry"] as? Bool == true
        doing = ["job": id, "step": "fetch", "dry": dry]
        line = "正在取稿"
        await heartbeat()
        let dir = URL.applicationSupportDirectory.appending(path: "MacPublisher/jobs/\(id)", directoryHint: .isDirectory)
        do {
            if let free = try? URL.applicationSupportDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
               free < 1 << 30 {
                throw RelayError(status: 0, text: "Mac 硬盘只剩 \(free >> 20) MB，发不了。清理一下 Mac 再重发")
            }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var names = Set(m["images"] as? [String] ?? [])
            for spec in specs.values where spec["mode"] as? String == "video" {
                names.insert(spec["video"] as? String ?? "video.mp4")
                if let c = spec["cover"] as? String { names.insert(c) }
            }
            for name in names where name.range(of: #"^[A-Za-z0-9._-]{1,120}$"#, options: .regularExpression) != nil && !name.hasPrefix(".") {
                try await download(id, name, to: dir.appending(path: name))
            }
        } catch {
            let text = (error as? RelayError)?.text ?? error.localizedDescription
            for p in specs.keys { await report(id, p, "failed", "准备文件失败：" + text) }
            return
        }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated], reason: "OneFlow 发布")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        for key in Self.order {
            guard let spec = specs[key] else { continue }
            let start = await report(id, key, "running", key == "bili" ? (spec["mode"] as? String == "video" ? "正在准备 B 站视频投稿" : "正在准备 B 站图文动态") : nil)
            if start == "cancelled" { continue }
            if start != "ok" { break }
            doing = ["job": id, "step": "run", "dry": dry, "platform": key]
            await heartbeat()
            guard let site = WebSite(rawValue: key) else {
                await report(id, key, "failed", "这台 Mac 不发朋友圈")
                continue
            }
            if spec["mode"] as? String == "live" {
                // Phones send 实况 to an iPhone or iPad 发布机 (this one does not say it takes them); one sent here anyway
                // (an older OneFlow) is said plainly, never posted as stills. The 发布稿 stays on the phone to send again.
                await report(id, key, "failed", "小红书网页版只能发静图，发不了实况照片，这台 Mac 没发。请改由登着这个号的 iPhone 或 iPad 发，或关掉「保留实况照片」再发")
                continue
            }
            guard let account = WebAccounts.shared.account(site, spec["account"] as? String ?? "default") else {
                await report(id, key, "failed", "发布机上没有这个账号，没发")
                continue
            }
            let post = WebPublish.Post(manifest: m, platform: site, dir: dir)
            var told = Date.distantPast, said = ""
            let result = await WebPublish.run(post, account: account, dir: dir, live: !dry, stop: { [weak self] in
                guard let self else { return true }
                return await self.cancelRequested(id)
            }, progress: { [weak self] text in
                guard let self else { return }
                self.line = "\(site.name)：\(text)"
                guard text != said, Date().timeIntervalSince(told) > 3 else { return }
                said = text; told = Date()
                Task { await self.report(id, key, "running", text) }
            }, pressing: { [weak self] in
                // From here the post may be out: the phone can no longer take it back.
                await self?.report(id, key, "running", "已点发布，等平台回应", phase: "submitted")
            }, scan: { [weak self] code in
                // The code to scan goes with the job's status (the phone shows it, and sends it on by 隔空投送); nil ends it.
                guard let self else { return }
                said = code == nil ? "二维码已关闭，等平台回应" : "等管理员用微信扫码确认"
                told = Date()
                self.line = "\(site.name)：\(said)"
                await self.report(id, key, "running", said, scan: code)
            })
            if result.state == "submitted", let sub = result.submitted {
                // Clicked: whether it went out, and its link (the phone's 查看作品), is read from the works list.
                await report(id, key, "running", "正在作品后台核实", phase: "verifying")
                self.line = "\(site.name)：正在作品后台核实"
                let sent = WebPublish.Sent(at: sub["at"] as? Double ?? Date().timeIntervalSince1970 * 1000,
                                           title: post.title, body: post.body)
                var checked = await WebPublish.verify(site, mode: post.mode, sent: sent, account: account, dir: dir) { [weak self] text in
                    self?.line = "\(site.name)：\(text)"
                }
                if checked.state == "done" {
                    let aside = result.message.range(of: #"（投稿页另有.*）"#, options: .regularExpression).map { String(result.message[$0]) } ?? ""
                    checked.message = "已发布，" + checked.message + aside
                }
                await report(id, key, checked.state, checked.message, url: checked.url)
                continue
            }
            let state = ["done", "needs_user", "awaiting_schedule"].contains(result.state) ? result.state : "failed"
            // Fixed steps that read the work's link themselves (WxArticle) come back done with it.
            await report(id, key, state, result.message, submitted: result.submitted, url: result.url)
        }
    }

    /// A post filled into a platform's own schedule earlier: its time has come, and only the works list is opened (never
    /// the composer again) to see whether it went out and read its link. Each platform is checked on the account that
    /// scheduled it, and only while that account is still the one logged in.
    private func verifyScheduled(_ id: String, _ m: [String: Any], _ specs: [String: [String: Any]], _ original: [String: Any]) async {
        let dir = URL.applicationSupportDirectory.appending(path: "MacPublisher/jobs/\(id)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A little before the scheduled minute counts: the platform stamps the minute it was set for.
        var at = original["at"] as? Double ?? 0
        if let when = Self.date(m["schedule"]) {
            at = max(at, (when.timeIntervalSince1970 / 60).rounded(.down) * 60_000 - 1)
        }
        for key in Self.order {
            guard let spec = specs[key] else { continue }
            guard await report(id, key, "running", "定时已到，正在作品后台核实") == "ok" else { continue }
            doing = ["job": id, "step": "verify", "platform": key]
            await heartbeat()
            let result: WebPublish.Result
            if let site = WebSite(rawValue: key), let account = WebAccounts.shared.account(site, spec["account"] as? String ?? "default") {
                let who = await WebAccounts.read(account)
                WebAccounts.shared.set(account, who)
                let number = original["accountNumber"] as? String, name = original["accountName"] as? String
                if who.state != "in" || (number != nil ? who.number != number : name != nil && who.name != name) {
                    result = .init(state: "needs_user", message: "没核实到：当前登录的账号和提交定时时的账号不一致。请先到平台确认，再决定是否重发")
                } else {
                    let sent = WebPublish.Sent(at: at, title: original["title"] as? String ?? "", body: original["body"] as? String ?? "")
                    line = "\(site.name)：正在作品后台核实"
                    result = await WebPublish.verify(site, mode: spec["mode"] as? String ?? "images", sent: sent, account: account, dir: dir) { [weak self] text in
                        self?.line = "\(site.name)：\(text)"
                    }
                }
            } else {
                result = .init(state: "needs_user", message: "没核实到：发布机上已没有这个账号。请先到平台确认，再决定是否重发")
            }
            await report(id, key, result.state, result.message, url: result.url)
        }
    }

    private static func date(_ v: Any?) -> Date? {
        if let n = v as? Double { return Date(timeIntervalSince1970: n > 1e11 ? n / 1000 : n) }
        guard let s = v as? String else { return nil }
        let f = ISO8601DateFormatter()
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: s)
    }

    private func cancelRequested(_ id: String) async -> Bool {
        (try? await api("jobs/\(id)") as? [String: Any])?["cancelRequested"] as? Bool == true
    }

    // MARK: Logins asked for on a phone

    private func watchLogins() async {
        defer { watcher = nil }
        while watchEnabled && running && !Task.isCancelled {
            do {
                if let s = try await api("worker/login-wait", method: "POST", json: ["instance": instance], timeout: 85) as? [String: Any] {
                    await remoteLogin(s)
                }
            } catch let e as RelayError where e.status == 404 || e.status == 401 {
                return
            } catch {
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func loginReport(_ id: String, _ state: String, _ fields: [String: Any] = [:]) async throws {
        var body = fields
        body["instance"] = instance
        body["state"] = state
        _ = try await api("worker/login/\(id)/report", method: "POST", json: body, timeout: 8)
    }

    private func remoteLogin(_ s: [String: Any]) async {
        guard let id = s["id"] as? String, id.range(of: #"^[a-f0-9]{32}$"#, options: .regularExpression) != nil,
              let site = (s["platform"] as? String).flatMap(WebSite.init(rawValue:)) else { return }
        let which = s["account"] as? String ?? "default"
        remoteActive = true
        await heartbeat()
        defer { remoteActive = false; wake = true; Task { await self.heartbeat() } }
        var lastContact = Date()
        var ended = false
        func say(_ state: String, _ fields: [String: Any] = [:]) async -> Bool {
            do { try await loginReport(id, state, fields); lastContact = Date(); return true }
            catch let e as RelayError where [404, 409].contains(e.status) { ended = true; return false }
            catch { return true }
        }
        func fail(_ message: String) async { _ = await say("failed", ["message": message]) }
        guard await say("starting", ["message": "正在打开\(site.name)登录页"]) else { return }
        if busy { await fail("发布机正在处理任务，请稍后再试"); return }
        let accounts = WebAccounts.shared

        // A new account: a login already on this Mac first, never a new code for someone logged in here.
        if which == "new" {
            _ = await say("starting", ["message": "正在查找这台 Mac 上已有的\(site.name)登录"])
            // Asked from a phone, nobody may be at this Mac: a login whose browser needs the Keychain is not tried (its
            // window would wait on this screen); it is added on the Mac itself.
            let found = await LocalLogins.scan(site, known: accounts.rows)
            defer { LocalLogins.discardProbes() }
            if let first = found.first(where: { if case .imported(_, true, _) = $0.origin { return false } else { return true } }) {
                _ = await say("starting", ["message": "找到「\(first.name ?? first.number ?? first.source)」，正在使用"])
                if case let .done(row) = await WebLogin.use(first) {
                    await finishLogin(id, row, say: say)
                    return
                }
            }
        }
        let row: WebAccount
        if which == "new" { row = accounts.begin(site) }
        else if let r = accounts.account(site, which) { row = r }
        else { await fail("发布机上没有这个账号"); return }

        let login = Task { @MainActor in
            await WebLogin.run(row) { step in
                Task { @MainActor in
                    switch step {
                    case .starting(let m): _ = await say("starting", ["message": m])
                    case .qr(let png): _ = await say("qr", ["image": png.base64EncodedString()])
                    case .confirm(let m): _ = await say("starting", ["message": m])
                    case .device(let m): _ = await say("device", ["message": m])
                    case .done(let r): await self.finishLogin(id, r, say: say)
                    case .failed(let m): await fail(m)
                    }
                }
            }
        }
        // While the page loads or the account is checked, keep in touch: the phone may give up and start again.
        while !login.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            if ended { login.cancel(); break }
            if Date().timeIntervalSince(lastContact) > 1.8 { _ = await say("contact") }
            if await Self.finished(login) { break }
        }
        _ = await login.value
    }

    private static func finished(_ t: Task<Void, Never>) async -> Bool {
        await withTaskGroup(of: Bool.self) { g in
            g.addTask { await t.value; return true }
            g.addTask { try? await Task.sleep(for: .milliseconds(10)); return false }
            let first = await g.next() ?? false
            g.cancelAll()
            return first
        }
    }

    private func finishLogin(_ id: String, _ row: WebAccount, say: (String, [String: Any]) async -> Bool) async {
        loginsChecked = Date().timeIntervalSince1970
        await heartbeat()
        var fields: [String: Any] = ["revision": WebAccounts.shared.revision]
        if row.id != "default" { fields["account"] = row.id }
        _ = await say("done", fields)
    }

    // MARK: This Mac

    private static func macKind() async -> String {
        func classify(_ s: String) -> String? {
            if s.range(of: #"^Mac\s*mini"#, options: [.regularExpression, .caseInsensitive]) != nil { return "macmini" }
            if s.range(of: #"^MacBook"#, options: [.regularExpression, .caseInsensitive]) != nil { return "macbook" }
            if s.range(of: #"^iMac"#, options: [.regularExpression, .caseInsensitive]) != nil { return "imac" }
            return nil
        }
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        if let k = classify(String(cString: buf)) { return k }
        // Apple silicon says only "Mac16,10": the hardware overview names the machine.
        let r = await Spawn.run("/usr/sbin/system_profiler", ["-json", "SPHardwareDataType"], environment: ["PATH": "/usr/bin:/bin:/usr/sbin"], timeout: 6)
        if let o = (try? JSONSerialization.jsonObject(with: Data(r.out.utf8))) as? [String: Any],
           let hw = (o["SPHardwareDataType"] as? [[String: Any]])?.first, let n = hw["machine_name"] as? String {
            return classify(n) ?? "mac"
        }
        return "mac"
    }

    /// The name phones show: the Node publisher's (its LaunchAgent's PUBFLOW_WORKER_NAME) when there was one, so the 发布机
    /// keeps its name; else this Mac's.
    private static func machineName(test: Bool) -> String {
        if test { return "OneFlow Mac（测试）" }
        let agents = URL(fileURLWithPath: AgentBrowser.realHome).appending(path: "Library/LaunchAgents")
        for f in (try? FileManager.default.contentsOfDirectory(at: agents, includingPropertiesForKeys: nil)) ?? []
        where f.lastPathComponent.localizedCaseInsensitiveContains("pubflow") {
            if let d = NSDictionary(contentsOf: f), let env = d["EnvironmentVariables"] as? [String: Any],
               let n = env["PUBFLOW_WORKER_NAME"] as? String, !n.isEmpty { return n }
        }
        return UIDevice.current.name
    }
}
#endif
