import Foundation

@MainActor
struct AccountCheck {
    struct Account {
        enum State: String { case `in`, out, unknown }
        var state: State
        var name: String?
        var number: String?
        var why: String?
        /// The avatar cut from the screen beside the nickname (AccountPhoto): JPEG, base64; nil when it could not be cut.
        var photo: String?
        /// 小红书: the accounts kept in its 切换账号 list (the one in use among them), read off that page (XHSSwitch). Nil when
        /// it was not read.
        var saved: [XHSSwitch.Saved]?
        /// Something in the app stands in the way (`why` says what): the post stops on that, not on an unread account.
        var blocked = false
        let checked = Date()

        /// 「昵称（号）」, as shown to the person; nil when nothing was read.
        var shown: String? {
            switch (name, number) {
            case let (n?, id?): return "\(n)（\(id)）"
            case let (n?, nil): return n
            case let (nil, id?): return id
            default: return nil
            }
        }

        /// As `GET worker` gives it (`accounts`).
        var json: [String: Any] {
            var j: [String: Any] = ["state": state.rawValue, "checked": checked.timeIntervalSince1970]
            if let name { j["name"] = name }
            if let number { j["number"] = number }
            if let photo { j["photo"] = photo }
            if let why { j["why"] = why }
            if let saved { j["saved"] = saved.map(\.json) }
            return j
        }
    }

    static let profileLink = URL(string: "xhsdiscover://user/me")!
    static let weChatMe = ["Me", "我"]
    static let weChatID = ["Weixin ID", "微信号", "WeChat ID"]
    static let weChatLogin = ["Log In", "Log in", "登录", "Sign Up", "注册"]
    static let xhsID = ["rednote ID", "小红书号", "RED ID"]

    let s: ScriptSession

    /// Both platforms, WeChat first, back to OneFlow at the end.
    /// `saved`: 小红书's 切换账号 list is read too; otherwise the one kept from before is said (`XHSSwitch.Kept`).
    func run(saved: Bool = false) async -> [String: Account] {
        var out: [String: Account] = [:]
        out["mo"] = await guarded("微信") { try await weChat() }
        out["xhs"] = await guarded("小红书") { try await xhs(saved: saved) }
        try? await s.backToOneFlow()
        return out
    }

    /// One platform ("mo" or "xhs"), back to OneFlow at the end unless `stay` (the post goes on from that app as it is):
    /// who a post is about to go out as (当场发).
    func read(_ platform: String, stay: Bool = false) async -> Account {
        let account = platform == "mo" ? await guarded("微信") { try await weChat() } : await guarded("小红书") { try await xhs() }
        if !stay { try? await s.backToOneFlow() }
        return account
    }

    /// One platform; any failure is said as why it could not be found out.
    private func guarded(_ name: String, _ read: () async throws -> Account) async -> Account {
        do {
            return try await read()
        } catch let f as PublishFailure {
            s.record.write("account-failed", "\(name): \(f.reason)")
            return Account(state: .unknown, why: f.reason)
        } catch {
            s.record.write("account-failed", "\(name): \(error)")
            return Account(state: .unknown, why: "\(name)没能读到账号")
        }
    }

    // MARK: WeChat

    private func weChat() async throws -> Account {
        try s.say("正在读取微信账号")
        var r = try await s.launch(ScreenLabels.weChatBundle, "打开微信（读账号）")
        r = try await s.answerPrompts("打开微信（读账号）")
        for _ in 0..<3 where !r.appIs(ScreenLabels.weChatApp) {
            try await Task.sleep(for: .seconds(2))
            r = try await s.look("等微信到前台（读账号）")
        }
        guard r.appIs(ScreenLabels.weChatApp) else { return Account(state: .unknown, why: "微信没有打开") }
        // Back to the tabs by Back only: never Discard what someone left open. A whole-screen picture has no Back
        // (MomentsScript.leaveWholePicture: a tap on it, else WeChat started again when nothing may still be sending).
        var recoveredPicture = false
        for _ in 0..<5 {
            if r.has(Self.weChatMe, roles: ["Button"]) { break }
            if r.has(Self.weChatLogin, roles: ["Button"]) { return Account(state: .out) }
            if r.has(ScreenLabels.discard, roles: ["Button"]) {
                return Account(state: .unknown, why: "微信里有未完成的编辑，没有动它，也就没读到账号")
            }
            if !recoveredPicture, MomentsScript.onWholePicture(r) {
                recoveredPicture = true
                guard try await MomentsScript.leaveWholePicture(s) else { return Account(state: .unknown, why: MomentsScript.pictureKept) }
                r = s.screen.complete ? s.screen : try await s.look("关掉整屏大图之后（读账号）")
                continue
            }
            guard r.has(ScreenLabels.back, roles: ["Button"]) else { break }
            r = try await s.tapUntil("微信返回（读账号）", find: { $0.first(ScreenLabels.back, roles: ["Button"]) })
        }
        guard r.has(Self.weChatMe, roles: ["Button"]) else {
            return Account(state: .unknown, why: "微信里回不到主界面，没读到账号")
        }
        r = try await s.tapUntil("微信「我」", find: { $0.first(Self.weChatMe, roles: ["Button"]) },
                                 changed: { $0.has(Self.weChatID, .prefix, roles: nil) })
        guard let idLine = r.first(Self.weChatID, .prefix, roles: nil) else {
            return Account(state: .in, name: nil, why: nil)
        }
        let number = Self.after(idLine.label)
        // The nickname: the text right above the ID line.
        let nameLine = r.elements
            .filter { $0.role == "StaticText" && $0.frame.maxY <= idLine.frame.minY + 2 && abs($0.frame.minX - idLine.frame.minX) < 40 }
            .max { $0.frame.minY < $1.frame.minY }
        var account = Account(state: .in, name: nameLine?.label, number: number)
        if let nameLine, let picture = await s.shot("微信头像（手机上显示账号用）") {
            account.photo = AccountPhoto.weChat(picture, screen: r, name: nameLine.frame, id: idLine.frame)
        }
        return account
    }

    // MARK: 小红书

    /// `saved`: the 切换账号 list is read too (a check for the phones; not before a post goes out).
    private func xhs(saved: Bool = false) async throws -> Account {
        try s.say("正在读取小红书账号")
        var r = try await openOwnPage()
        if ScreenLabels.xhsLeftoverNote(r), XHSLiveScript.OwnNote.title != nil, (try? await XHSLiveScript(s: s).dropOwnLeftover()) == true {
            r = try await openOwnPage()
        }
        // A note left unsent covers the page: said as it is, and nothing in 小红书 is touched (no Return either).
        if ScreenLabels.xhsLeftoverNote(r) { return Account(state: .unknown, why: PublishFailure.xhsLeftoverNote.reason, blocked: true) }
        var account = read(r)
        if account.state == .in { account.photo = await xhsPhoto(r) }
        if saved, account.state == .in {
            do {
                let list = try await XHSSwitch(s: s).readSaved(current: account)
                account.saved = list
                XHSSwitch.Kept.keep(list)
            } catch {
                s.record.write("saved-failed", "\(error)")
            }
            try? await s.act("重开小红书，回到首页（读完账号列表）", [.relaunch(ScreenLabels.xhsBundle), .wait(ms: 1500), .settle(ms: 3000)])
        } else {
            account.saved = XHSSwitch.Kept.list(for: account)
            try? await leaveProfile()
        }
        return account
    }

    /// 小红书 freshly started, on its own page (`xhsdiscover://user/me`), scrolled to the top: what is on it.
    func openOwnPage() async throws -> ScreenRead {
        guard try await s.openLink(Self.profileLink, in: ScreenLabels.xhsBundle, fresh: true, "打开小红书主页（读账号）", ms: 6000) else {
            throw PublishFailure(reason: "打不开小红书：\(Dev.model) 上可能没装小红书")
        }
        var r = try await s.answerPrompts("打开小红书（读账号）")
        for _ in 0..<3 where !ScreenLabels.xhsLeftoverNote(r) && !(r.appIs(ScreenLabels.xhsApp) && (r.has(Self.xhsID, .prefix, roles: nil) || r.has(ScreenLabels.xhsLogin, roles: ["Button", "StaticText"]))) {
            try await Task.sleep(for: .seconds(2))
            r = try await s.look("等小红书主页（读账号）")
            r = try await s.answerPrompts("打开小红书（读账号）")
        }
        // The page can still be one scrolled down, its ID line off the top: back to the top, then read again.
        for _ in 0..<3 where r.appIs(ScreenLabels.xhsApp) && !ScreenLabels.xhsLeftoverNote(r) && !r.has(Self.xhsID, .prefix, roles: nil) && !r.has(ScreenLabels.xhsLogin, roles: ["Button", "StaticText"]) {
            r = try await s.act("回到页面顶部（读账号）", [.swipe("down"), .settle(ms: 1500)])
        }
        return r
    }

    /// Who is logged in to 小红书, read off its own page as it is now (`openOwnPage`).
    func readOwnPage(_ r: ScreenRead) -> Account { read(r) }

    private func read(_ r: ScreenRead) -> Account {
        if r.has(ScreenLabels.xhsLogin, roles: ["Button", "StaticText"]), !r.has(Self.xhsID, .prefix, roles: nil) {
            return Account(state: .out)
        }
        guard let idLine = r.first(Self.xhsID, .prefix, roles: nil) else {
            return Account(state: .unknown, why: r.appIs(ScreenLabels.xhsApp) ? "小红书没有打开个人主页，可能改版了" : "小红书没有打开")
        }
        return Account(state: .in, name: Self.xhsNameLine(r, idLine)?.label, number: Self.after(idLine.label))
    }

    /// 小红书's nickname: the text right above the ID line.
    private static func xhsNameLine(_ r: ScreenRead, _ idLine: ScreenElement) -> ScreenElement? {
        r.elements
            .filter { ($0.role == "Button" || $0.role == "StaticText") && $0.frame.maxY <= idLine.frame.minY + 2
                && abs($0.frame.minX - idLine.frame.minX) < 40 && !$0.label.isEmpty }
            .max { $0.frame.minY < $1.frame.minY }
    }

    /// The avatar beside the nickname on 小红书's own page, while that page is on the screen.
    private func xhsPhoto(_ r: ScreenRead) async -> String? {
        guard let idLine = r.first(Self.xhsID, .prefix, roles: nil), let nameLine = Self.xhsNameLine(r, idLine),
              let picture = await s.shot("小红书头像（手机上显示账号用）") else { return nil }
        return AccountPhoto.xhs(picture, screen: r, name: nameLine.frame)
    }

    /// Back from the own page to 小红书's home (Return), so nothing is left open.
    private func leaveProfile() async throws {
        if s.unsettled { try await s.look("退出主页：屏幕刚变过，再读一次") }
        let r = s.screen.complete ? s.screen : try await s.look("退出主页（读账号）")
        guard r.appIs(ScreenLabels.xhsApp), let back = r.first(["Return", "返回", "Back"], roles: ["Button"]) else { return }
        try await s.tap(back, "小红书返回（读账号）", settleMs: 2500)
    }

    static func after(_ label: String) -> String? {
        guard let i = label.firstIndex(where: { $0 == ":" || $0 == "：" }) else { return nil }
        let v = label[label.index(after: i)...].trimmingCharacters(in: .whitespaces)
        return v.isEmpty ? nil : v
    }
}
