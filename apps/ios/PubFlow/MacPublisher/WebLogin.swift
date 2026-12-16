#if targetEnvironment(macCatalyst)
import Foundation

/// Logging an account in on this Mac: first with a login already here (`LocalLogins`), copied as it is; only when there is
/// none, the platform's own login page in the account's browser: its code shown in OneFlow (or sent to the phone that asked),
/// and for X, which has no code on the web, a browser window on this Mac to log in in.
enum WebLogin {
    enum Step: Equatable, Sendable {
        case starting(String)
        case qr(Data)
        case confirm(String)
        /// Log in in the window on this Mac (X).
        case device(String)
        case done(WebAccount)
        case failed(String)
    }

    /// Uses a login found on this Mac for a new account (or for `replacing`, the account it logs in again). The found login
    /// is checked on the platform's page again before it is kept.
    @MainActor
    static func use(_ found: FoundLogin, replacing: WebAccount? = nil) async -> Step {
        let accounts = WebAccounts.shared
        var row: WebAccount
        switch found.origin {
        case let .profile(profile):
            row = accounts.begin(found.platform, profile: profile)
        case let .imported(source, locked, probe):
            row = replacing.map { var r = $0; r.pending = "adding"; return r } ?? accounts.begin(found.platform)
            do {
                if let probe, replacing == nil {
                    // Copied while looking: that copy becomes the account's profile.
                    try await LocalLogins.adopt(probe: probe, as: row.profile)
                } else {
                    await AgentBrowser.close(row.session)
                    let who = try await LoginImport.copy(source, platform: found.platform, into: row.profile, interactive: locked)
                    if !who.loggedIn { throw BrowserFailure("这份登录已经失效") }
                }
            } catch {
                if replacing == nil { accounts.forget(row, removeProfile: true) }
                return .failed((error as? BrowserFailure)?.message ?? "没能拷贝这份登录")
            }
        }
        let who = await WebAccounts.read(row)
        await AgentBrowser.close(row.session)
        guard who.state == "in" else {
            if replacing == nil { accounts.forget(row, removeProfile: row.adopted != true) }
            return .failed(who.state == "out" ? "这份登录已经失效" : (who.why ?? "没认出是哪个号"))
        }
        if let replacing {
            row.pending = nil
            if let n = replacing.number, let m = who.number, n != m { return .failed("找到的是另一个号（\(who.name ?? m)）") }
        }
        guard let kept = accounts.confirm(row, as: who) else {
            return .failed("这个号已经添加过了（「\(who.name ?? who.number ?? "")」）")
        }
        return .done(kept)
    }

    /// A code login for `row` (a new account from `WebAccounts.begin`, or one that logged out). `step` is told every change;
    /// cancelling the task ends it and closes the login page. A new account that never logs in is dropped.
    @MainActor
    static func run(_ row: WebAccount, step: @escaping @MainActor (Step) -> Void) async {
        let accounts = WebAccounts.shared
        let site = row.platform
        let adding = row.pending != nil
        let session = AgentBrowser.Session(profile: row.profile, headed: site == .x)
        func fail(_ message: String) {
            if adding { accounts.forget(row, removeProfile: row.adopted != true) }
            step(.failed(message))
        }
        defer { Task.detached { await AgentBrowser.close(session) } }
        // A window for X: the hidden browser of the same profile goes first (one Chrome per profile).
        if site == .x { await AgentBrowser.close(row.session) }
        step(.starting("正在打开\(site.name)登录页"))
        // Already logged in (another device asked again): checked, not logged in twice.
        if !adding, accounts.identity(row)?.state == "in" {
            let who = await WebAccounts.read(row)
            if who.state == "in" { accounts.set(row, who); step(.done(row)); return }
        }
        var navigate = true
        var lastImage: Data?
        var lastReady = Date(), fresh = Date()
        var saidDevice = false
        while !Task.isCancelled {
            if !navigate, [.sph, .wx].contains(site), Date().timeIntervalSince(fresh) > 240 { navigate = true }
            if navigate {
                fresh = Date()
                do { try await AgentBrowser.open(session, site.loginURL) }
                catch { fail("登录页没能打开，请再试一次"); return }
                navigate = false
            }
            let now = (try? await AgentBrowser.eval(session, site.loginScript, timeout: 20)) as? [String: Any] ?? [:]
            if Task.isCancelled { break }
            switch now["state"] as? String {
            case "check":
                step(.starting("正在检查登录的账号"))
                let who = await readIn(session, site)
                if who.state == "in" {
                    if adding {
                        guard let kept = accounts.confirm(row, as: who) else {
                            step(.failed("这个号已经添加过了（「\(who.name ?? who.number ?? "")」）。请先在\(site.scanApp ?? site.name)里切换到要添加的账号，再重新扫码"))
                            return
                        }
                        step(.done(kept))
                    } else {
                        if let n = row.number, let m = who.number, n != m { fail("登录的是另一个号（\(who.name ?? m)），请换回原来的号"); return }
                        accounts.set(row, who)
                        step(.done(row))
                    }
                    return
                }
                if Date().timeIntervalSince(lastReady) > 45 { fail("登录页没有显示二维码，请稍后再试"); return }
                navigate = true
                lastImage = nil
            case "failed":
                fail(now["message"] as? String ?? "登录失败，请再试一次"); return
            case "device":
                if !saidDevice { step(.device("X 的登录窗口已在这台 Mac 上打开，请在窗口里登录（可以用 Google 登录），登好后这里会自动确认。")) }
                saidDevice = true
                lastReady = Date()
            case "qr":
                var image: Data?
                if let b64 = now["image"] as? String { image = Data(base64Encoded: b64) }
                else if let c = now["clip"] as? [String: Any], let x = c["x"] as? Double, let y = c["y"] as? Double,
                        let w = c["width"] as? Double, let h = c["height"] as? Double {
                    image = try? await AgentBrowser.clip(session, rect: CGRect(x: x, y: y, width: w, height: h), scale: 1)
                }
                if let image, image != lastImage { step(.qr(image)); lastImage = image }
                lastReady = Date()
            case "confirm":
                step(.confirm("已扫码，请在\([.sph, .wx].contains(site) ? "微信" : site.name)里确认登录"))
                lastReady = Date()
            case "refresh":
                navigate = true
                lastImage = nil
            default:
                if Date().timeIntervalSince(lastReady) > 45 { fail("登录页没有显示二维码，请稍后再试"); return }
            }
            try? await Task.sleep(for: .seconds(1))
        }
        if adding { accounts.forget(row, removeProfile: row.adopted != true) }
    }

    /// Who is logged in, read in the login's own browser (the window for X).
    private static func readIn(_ session: AgentBrowser.Session, _ site: WebSite) async -> WebIdentity {
        // `WebAccounts.read` opens the checked page in the account's browser; the same profile and window here.
        await WebAccounts.read(WebAccount(platform: site, id: "default", profile: session.profile), headed: session.headed)
    }
}
#endif
