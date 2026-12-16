import Foundation
import UIKit

@MainActor
struct XHSSwitch {
    /// One account in the 切换账号 list.
    struct Saved: Equatable, Sendable {
        var name: String
        var number: String?
        var json: [String: Any] {
            var j: [String: Any] = ["name": name]
            if let number { j["number"] = number }
            return j
        }
    }

    static let menu = ["Menu", "More", "更多", "菜单", "侧边栏", "Side menu", "Sidebar", "Open menu", "Open sidebar"]
    static let settings = ["Settings", "设置"]
    static let switchAccount = ["Switch account", "Switch Account", "Switch accounts", "切换账号", "切换帐号"]
    static let addAccount = ["Add account", "Add Account", "Add new account", "Add another account", "添加账号", "添加帐号", "登录其他账号"]
    static let backLabels = ["Return", "返回", "Back", "Close", "关闭"]
    /// Never tapped here, whatever screen: leaving the account, closing it, taking an account off the list.
    static let forbidden = ["log out", "logout", "log off", "sign out", "退出登录", "退出账号", "退出当前账号", "注销", "delete account",
                            "remove", "移除", "删除", "manage", "管理", "edit", "编辑", "clear", "清除", "清空"]
    /// A confirmation after the account is tapped (「切换到 X？」): answered only when nothing forbidden is on the screen.
    static let confirm = ["Switch", "切换", "Confirm", "确定", "确认", "OK"]
    /// How long one switch may take.
    static let limit: TimeInterval = 600
    static var ttl: TimeInterval {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-pfSwitchTTL"), i + 1 < args.count, let s = Double(args[i + 1]) { return s }
        #endif
        return 600
    }
    /// What the phone is told of an ask that was not begun in time.
    static var voided: String {
        "已作废：\(ttl < 60 ? "\(Int(ttl)) 秒" : "\(Int(ttl / 60)) 分钟")内没轮到，没有切换"
    }

    enum Kept {
        private static let key = "xhsSwitch.saved"
        static var list: [Saved]? {
            guard let rows = UserDefaults.standard.array(forKey: key) as? [[String: String]], !rows.isEmpty else { return nil }
            return rows.compactMap { r in r["name"].map { Saved(name: $0, number: r["number"]) } }
        }
        static func keep(_ list: [Saved]) {
            UserDefaults.standard.set(list.map { s in ["name": s.name].merging(s.number.map { ["number": $0] } ?? [:]) { a, _ in a } }, forKey: key)
        }
        /// The list kept, when the account in use is in it (else it is another 小红书 now, and the list is not said).
        static func list(for a: AccountCheck.Account) -> [Saved]? {
            guard a.state == .in, let list, list.contains(where: { XHSSwitch.same(a, name: $0.name, number: $0.number) }) else { return nil }
            return list
        }
    }

    let s: ScriptSession

    static func refuses(_ e: ScreenElement) -> Bool {
        let name = ScreenRead.normal(e.label)
        return ScreenLabels.isNeverTap(e) || e.role == "SecureTextField" || forbidden.contains { name.hasPrefix($0) }
    }

    // MARK: Reading the list

    /// From its own page (AccountCheck has it open): the accounts in 切换账号, the one in use among them. Leaves 小红书 on that
    /// list; the caller restarts it.
    func readSaved(current: AccountCheck.Account) async throws -> [Saved] {
        try s.say("正在读取小红书里存着的账号")
        let r = try await openList()
        var list = Self.list(r)
        // The one in use is in the list under its nickname; when the list could not be told apart, it alone.
        if let name = current.name, !list.contains(where: { $0.name == name }) {
            list.insert(Saved(name: name, number: current.number), at: 0)
        }
        for i in list.indices where list[i].name == current.name && list[i].number == nil { list[i].number = current.number }
        s.record.write("saved", list.map { $0.name + ($0.number.map { "（\($0)）" } ?? "") }.joined(separator: "、"))
        return list
    }

    /// 菜单 → 设置 → 切换账号, from its own page.
    func openList() async throws -> ScreenRead {
        var r = s.screen.complete ? s.screen : try await s.look("小红书主页（切换账号）")
        if !onList(r) {
            r = try await step("打开小红书菜单", find: { $0.first(Self.menu, roles: ["Button"]) },
                               reached: { $0.has(Self.settings, roles: ["Button", "StaticText", "Cell"]) },
                               help: "打开小红书左上角或右上角的菜单（三条横线或「更多」），让「设置」出现。")
            try s.say("在打开小红书设置")
            r = try await step("打开小红书设置", find: { $0.first(Self.settings, roles: ["Button", "Cell", "StaticText"]) },
                               reached: { $0.has(Self.switchAccount, roles: nil) || Self.onSettings($0) },
                               help: "点「设置」，进入小红书的设置页。")
            // 切换账号 sits at the bottom of 设置.
            for _ in 0..<5 where !r.has(Self.switchAccount, roles: nil) {
                r = try await s.act("往下找「切换账号」", [.swipe("up"), .settle(ms: 1500)])
            }
            try s.say("在打开切换账号")
            r = try await step("打开切换账号", find: { $0.first(Self.switchAccount, roles: ["Button", "Cell", "StaticText"]) },
                               reached: onList,
                               help: "在设置页里点「切换账号」（通常在最下面，「退出登录」上面；绝不点退出登录）。")
        }
        guard onList(r) else { throw PublishFailure(reason: "没打开小红书的切换账号页") }
        return r
    }

    /// The 切换账号 page: its title or 添加账号, and no 设置 rows of other kinds.
    func onList(_ r: ScreenRead) -> Bool {
        r.appIs(ScreenLabels.xhsApp) && r.has(Self.addAccount, roles: nil)
    }

    static func onSettings(_ r: ScreenRead) -> Bool {
        r.has(["Account and security", "账号与安全", "Privacy", "隐私设置", "通用设置", "General"], .prefix, roles: nil)
    }

    /// The accounts listed between the page's title and 添加账号, one per row: its nickname, and its number when shown.
    static func list(_ r: ScreenRead) -> [Saved] {
        guard let add = r.first(addAccount, roles: nil) else { return [] }
        let title = r.first(switchAccount, roles: ["StaticText", "Other", "Header"])
        let top = title.map { $0.frame.maxY } ?? 0
        let skip = Set((switchAccount + addAccount + backLabels + ["当前", "Current", "在用", "Logged in", "当前账号", "Current account"]).map(ScreenRead.normal))
        let rows = r.elements
            .filter { ($0.role == "StaticText" || $0.role == "Button" || $0.role == "Cell")
                && $0.frame.minY >= top - 1 && $0.frame.maxY <= add.frame.minY + 1 && !$0.label.isEmpty
                && !skip.contains(ScreenRead.normal($0.label)) && !refuses($0) }
            .sorted(by: ScreenElement.onScreenOrder)
        // A row: the elements whose middles are within 30 points of the first one's.
        var out: [Saved] = []
        var band: [ScreenElement] = []
        func flush() {
            guard !band.isEmpty else { return }
            func isID(_ e: ScreenElement) -> Bool {
                AccountCheck.xhsID.contains { ScreenRead.normal(e.label).hasPrefix(ScreenRead.normal($0)) }
            }
            let number = band.first(where: isID).flatMap { AccountCheck.after($0.label) }
            let name = band.first { !isID($0) }?.label
            if let name, !out.contains(where: { $0.name == name }) { out.append(Saved(name: name, number: number)) }
            band = []
        }
        for e in rows {
            if let first = band.first, abs(e.frame.midY - first.frame.midY) > 30 { flush() }
            band.append(e)
        }
        flush()
        return out
    }

    // MARK: Switching

    /// Switches to the account named in 切换账号, then reads its own page again: the account read is returned, with the list.
    /// Throws when it could not get there, or when the account read afterwards is not the one asked for.
    func run(to name: String, number: String?) async throws -> AccountCheck.Account {
        s.modelPlatform = ScreenLabels.xhsApp
        defer { s.modelPlatform = nil }
        let check = AccountCheck(s: s)
        try s.say("正在打开小红书")
        var page = try await check.openOwnPage()
        let before = check.readOwnPage(page)
        guard before.state == .in else {
            throw PublishFailure(reason: before.state == .out ? "小红书没有登录，不能切换" : (before.why ?? "没读到小红书现在的账号"))
        }
        if Self.same(before, name: name, number: number) {
            try s.say("已经是「\(name)」")
            var done = before
            done.saved = try? await readSaved(current: before)
            return done
        }
        var r = try await openList()
        let listed = Self.list(r)
        guard let row = r.elements.first(where: { ($0.role == "StaticText" || $0.role == "Button" || $0.role == "Cell")
            && $0.label == name && !Self.refuses($0) }) else {
            throw PublishFailure(reason: "小红书的切换账号里没有「\(name)」" + (listed.isEmpty ? "" : "，只有" + listed.map { "「\($0.name)」" }.joined(separator: "、")))
        }
        try s.say("正在切到「\(name)」")
        r = try await s.tap(row, "切到「\(name)」", settleMs: 6000)
        // 「切换到 X？」, when it asks: answered only with nothing forbidden beside it.
        if r.appIs(ScreenLabels.xhsApp), !onList(r), !r.elements.contains(where: Self.refuses),
           let yes = r.first(Self.confirm, roles: ["Button"]) {
            r = try await s.tap(yes, "确认切换", settleMs: 6000)
        }
        try await Task.sleep(for: .seconds(3))
        try s.say("在核对账号")
        page = try await check.openOwnPage()
        var after = check.readOwnPage(page)
        guard after.state == .in, Self.same(after, name: name, number: number) else {
            let now = after.shown ?? (after.state == .out ? "没有登录" : "没读到")
            throw PublishFailure(reason: "切换后读到的小红书账号是「\(now)」，不是「\(name)」")
        }
        after.saved = listed.isEmpty ? nil : listed
        return after
    }

    nonisolated static func same(_ a: AccountCheck.Account, name: String, number: String?) -> Bool {
        if let number, let n = a.number { return n == number }
        return a.name == name
    }

    // MARK: A fixed step, the model when it is not there

    /// Taps what `find` picks and waits for `reached`. When `find` picks nothing, or the tap does not get there, and this
    /// device is set to 由模型操作 with a model signed in, the model is asked (`help`) until `reached` holds; otherwise it
    /// stops, saying where.
    private func step(_ why: String, find: (ScreenRead) -> ScreenElement?, reached: (ScreenRead) -> Bool,
                      help: String) async throws -> ScreenRead {
        var r = s.screen.complete ? s.screen : try await s.look(why)
        r = try await s.answerPrompts(why)
        if reached(r) { return r }
        if let e = find(r), !Self.refuses(e) {
            r = try await s.tap(e, why, settleMs: 2500)
            if reached(r) { return r }
            r = try await s.look("再看一眼（\(why)）")
            if reached(r) { return r }
        }
        if try await assist(help, until: reached) { return s.screen }
        throw PublishFailure(reason: "小红书里没找到下一步：\(why)")
    }

    static var modelAllowed: Bool {
        !PhoneAgent.fixedStepsChosen && SubscriptionModels.shared.available
    }

    /// At most a few rounds of the model choosing one element to tap (or waiting), each checked against `refuses` here, until
    /// `until` holds. False when the model may not be used or did not get there.
    private func assist(_ goal: String, until: (ScreenRead) -> Bool) async throws -> Bool {
        guard Self.modelAllowed else { return false }
        let service = ModelConsent.current
        let instructions = """
        你在替主人操作 \(Dev.model) 上的小红书，只做一件事：\(goal)
        每轮看截图和编号的元素，只回一个动作：tap（点一个元素编号）、wait（等页面加载）、stop（走不下去）。
        遇到意外弹窗（更新提示、青少年模式、活动广告），点关闭、取消或「以后再说」把它关掉。
        绝不点：退出登录、注销、删除、移除、管理、编辑、发布、密码框；不登录新账号，不输入任何文字。
        """
        var history: [String] = []
        for n in 1...8 {
            guard service.allowed, Self.modelAllowed else { return false }
            let frame = try await s.look("模型读屏（切换账号）", full: true)
            if until(frame) { return true }
            guard let png = await s.driver.screenshot(), let image = UIImage(data: png),
                  let small = await image.byPreparingThumbnail(ofSize: CGSize(width: 1000, height: 1400)),
                  let jpeg = small.jpegData(compressionQuality: 0.65) else { continue }
            let list = frame.elements.map { "\($0.number) \($0.role) \($0.text)" }.joined(separator: "\n")
            let observation = "前台应用 \(frame.app ?? "")\n最近操作 \(history.suffix(6).joined(separator: "；"))\n当前屏幕的元素\n\(list)"
            let round = ModelRound(instructions: instructions, observation: observation, jpeg: jpeg, actions: ["tap", "wait", "stop"])
            guard service.allowed, Self.modelAllowed else { return false }
            let move: ModelMove
            do { move = try ModelMove(try await round.ask(), allowed: round.actions) } catch {
                s.record.write("switch-model", "第 \(n) 轮：\(error.localizedDescription)")
                return false
            }
            s.record.write("switch-model", "第 \(n) 轮：\(move.action) \(move.element.map(String.init) ?? "") \(move.reason)")
            switch move.action {
            case "stop": return false
            case "wait": try await Task.sleep(for: .seconds(2)); history.append("等了一下")
            default:
                let current = try await s.look("执行前核对屏幕（切换账号）", full: true)
                guard let ref = move.element, let e = current.element(ref), frame.element(ref)?.text == e.text else {
                    history.append("屏幕已变化，上一轮未执行"); continue
                }
                guard !Self.refuses(e) else { history.append("已拦下「\(e.label)」"); continue }
                guard service.allowed, Self.modelAllowed else { return false }
                try await s.tap(e, "模型：\(move.reason)", settleMs: 2500)
                history.append("点了「\(e.label)」")
            }
        }
        return until(try await s.look("模型之后再看一眼（切换账号）"))
    }
}
