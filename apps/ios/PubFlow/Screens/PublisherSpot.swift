import SwiftUI


extension Machine {
    /// One paired 发布机 as its row, its page and the 发布 sheet see it: the one leading (what `Machine` itself keeps,
    /// `PublisherBook.current`) or one of the others (`others`, read in the same round).
    @MainActor struct Spot: Identifiable {
        /// Nil for the token built into the app.
        let publisher: PairedPublisher?
        let reading: Reading
        /// The way to it now: the one leading as `Relay.reaching`, another the way it answered.
        let relay: Relay?
        let lead: Bool
        /// 刷新 asked and not answered yet.
        let checking: Bool

        nonisolated var id: String { publisher?.id ?? DeviceTarget.current }
        var name: String { publisher?.name ?? reading.reported?.name ?? "发布机" }
        var reported: RelayWorker? { reading.reported }
        var status: Status { reading.status }
        var online: Bool { status == .online }
        var kind: String? { reported?.kind ?? publisher?.kind }
        var can: [String] { Machine.can(reported, kind: kind) }
        /// An iPad or iPhone, posting in the platforms' own apps.
        var isDevice: Bool { PublisherCan.isDevice(can) }
        var symbol: String { DeviceKind.symbol(kind, can: can, name: name) }
        var loginsChecked: Date? { reported?.loginsChecked }
        var busy: Bool { online && reported?.busy == true }
        /// Whether it is there and how it is reached, with a platform used there and logged out now.
        var line: Line { Machine.line(reading, publisher: publisher?.id, trouble: trouble) }
        var listLine: Line { Machine.line(reading, publisher: publisher?.id) }

        /// Every platform it can log into, in order.
        var platforms: [String] { Machine.platforms(reported, can: can) }
        func account(_ k: String) -> RelayAccount? { Machine.account(reported, k) }
        func accounts(_ k: String) -> [RelayAccount] { Machine.accounts(reported, k) }
        var supportsAccounts: Bool { reported?.capabilities?.contains("account") == true }
        var keepsInUse: Bool { reported?.uses != nil }
        /// 在用: the account a platform's photos or videos ("xhs.photo") go out on. From a server of before, the one this phone
        /// kept, for the one leading only.
        func inUse(_ key: String, defaults: [String: String]?) -> String? {
            if let u = reported?.uses { return u[key] ?? RelayAccount.main }
            return lead ? defaults?[key] : nil
        }
        /// A login going on there on this platform (whichever phone started it).
        func loginNow(_ k: String) -> RelayLoginNow? {
            guard online, let l = reported?.login, l.platform == k else { return nil }
            return l
        }

        func uses(_ k: String) -> Bool {
            if accounts(k).contains(where: { $0.state == .in || !$0.isMain || $0.shownName != nil }) { return true }
            if loginNow(k) != nil { return true }
            return UsedPlatforms.of(id).contains(k)
        }
        /// The platforms it is used for, in order.
        var used: [String] { platforms.filter(uses) }
        /// The platforms it could also log into.
        var unused: [String] { platforms.filter { !uses($0) } }

        /// The accounts this platform's posts go out on there now: 在用 for photos and for videos (one account: that one).
        func inUseAccounts(_ k: String) -> [RelayAccount] {
            let list = accounts(k)
            guard list.count > 1 else { return list }
            let kinds = k == Platform.sph.rawValue ? [".video"] : [".photo", ".video"]
            return kinds.compactMap { kind in
                guard let want = inUse(k + kind, defaults: Machine.defaultAccounts) else { return list.first }
                return list.first { ($0.id ?? RelayAccount.main) == want } ?? list.first
            }
        }

        var trouble: String? {
            guard online else { return nil }
            let out = used.filter { k in inUseAccounts(k).contains { $0.state == .out } }.map(DeviceKind.accountLabel)
            return out.isEmpty ? nil : out.joined(separator: "、") + "未登录"
        }

        /// Where its accounts are, for the kind of 发布机 it is.
        var whereLoggedIn: String {
            // This Mac's own 发布机 (`SpaceSync.takeSpacePublishers`): its accounts are here, nothing to say goes elsewhere.
            if name == Dev.this { return "账号登录在\(Dev.this)的浏览器和电脑版微信中。" }
            return isDevice ? "账号登录在「\(name)」上的各平台 App 中，不会传到\(Dev.this)。"
                : "账号登录在「\(name)」的浏览器和电脑版微信中，不会传到\(Dev.this)。"
        }

        /// 添加账号 is offered for this platform there: a Mac's browser keeps a profile per account. An iPad's apps and a Mac's
        /// WeChat are logged in one account at a time.
        func addsAccounts(_ k: String) -> Bool { !isDevice && k != Platform.mo.rawValue && supportsAccounts }

        /// 添加账号 on one platform there: the login, a word on the risk first from the fourth account on (nothing refused),
        /// or why it cannot be done from here.
        func add(_ k: String) -> AccountAsk {
            let label = DeviceKind.accountLabel(k)
            let list = accounts(k)
            if isDevice {
                return .cannot("「\(name)」在\(label) App 里发布，同一时间只登录一个账号。要换账号，请在「\(name)」的\(label) App 中切换。")
            }
            if k == Platform.mo.rawValue {
                if !list.contains(where: { $0.state == .in }) { return .login(LoginTarget(platform: k, publisher: id)) }
                return .cannot("「\(name)」用电脑版微信发朋友圈，同一时间只登录一个微信。要换账号，请在「\(name)」的微信中切换。")
            }
            guard supportsAccounts else { return .cannot("「\(name)」上的发布程序还不支持多个账号，更新发布机后即可添加。") }
            let new = LoginTarget(platform: k, account: "new", publisher: id)
            return list.count >= 3 ? .many(new, "「\(name)」上已有 \(list.count) 个\(label)账号。同一台电脑登录的账号越多，越容易被平台判定为异常。") : .login(new)
        }

        /// It cannot be asked now: one reason, for the whole of what it would say.
        var cannotRead: String? {
            let who = "「\(name)」"
            switch status {
            case .unreachable: return "\(who)：\(reading.problem?.short ?? "连不上")，读不到账号。恢复连接后会自动检查。"
            case .invalid: return "与\(who)的配对已失效，读不到账号。重新配对后会自动检查。"
            case .offline: return reported == nil ? "\(who)离线，读不到账号。上线后会自动检查。" : nil
            case .unpaired: return "还没有配对发布机。"
            case .connecting: return reported == nil ? "正在连接\(who)…" : nil
            case .online: return nil
            }
        }
    }

    /// The one leading, as `Machine` keeps it.
    var here: Spot {
        Spot(publisher: PublisherBook.shared.current, reading: reading, relay: Relay.reaching, lead: true, checking: checking)
    }

    /// One paired 发布机 by its id (`PairedPublisher.id`; nil or `DeviceTarget.current` for the one leading); nil when it is not
    /// paired here (any more).
    func spot(_ id: String?) -> Spot? {
        let book = PublisherBook.shared
        guard let id, id != DeviceTarget.current, id != book.current?.id else { return here }
        guard let p = book.publisher(id), p.twin == nil else { return nil }
        if let o = others.first(where: { $0.publisher.id == id }) {
            return Spot(publisher: p, reading: o.reading, relay: relay(toOther: p), lead: false, checking: checkingOthers.contains(id))
        }
        // Not read yet in this round.
        return Spot(publisher: p, reading: Reading(status: .connecting, publisher: id), relay: Relay.paired(p), lead: false,
                    checking: checkingOthers.contains(id))
    }

    /// Every 发布机 paired, as listed; the one the built-in token stands for when none is.
    var spots: [Spot] {
        let book = PublisherBook.shared
        if book.listed.isEmpty { return status == .unpaired ? [] : [here] }
        return book.listed.compactMap { spot($0.id) }
    }
}

/// A login asked for on a 发布机's page or a platform's: started, asked about first, or why not.
enum AccountAsk {
    case login(LoginTarget)
    /// Many accounts there already: said, then `login` when gone on with.
    case many(LoginTarget, String)
    case cannot(String)

    var login: LoginTarget? { if case .login(let t) = self { return t } else { return nil } }
    var many: (LoginTarget, String)? { if case .many(let t, let m) = self { return (t, m) } else { return nil } }
    var cannot: String? { if case .cannot(let m) = self { return m } else { return nil } }
}

extension View {
    /// The login sheet, the word on many accounts and why one cannot be added, for `AccountAsk`.
    func accountAsk(_ ask: Binding<AccountAsk?>) -> some View {
        modifier(AccountAskModifier(ask: ask))
    }
}

private struct AccountAskModifier: ViewModifier {
    @Binding var ask: AccountAsk?

    func body(content: Content) -> some View {
        content
            .sheet(item: Binding(get: { ask?.login }, set: { if $0 == nil, ask?.login != nil { ask = nil } }),
                   onDismiss: { Task { await Machine.shared.refresh(force: true) } }) {
                LoginSheet(platform: $0.platform, account: $0.account, publisher: $0.publisher)
            }
            .alert("再添加一个\(ask?.many.map { DeviceKind.accountLabel($0.0.platform) } ?? "")账号？",
                   isPresented: Binding(get: { ask?.many != nil }, set: { if !$0, ask?.many != nil { ask = nil } })) {
                Button("继续添加") { if let t = ask?.many?.0 { ask = .login(t) } }
                Button("取消", role: .cancel) {}
            } message: {
                Text(ask?.many?.1 ?? "")
            }
            .alert("现在不能添加", isPresented: Binding(get: { ask?.cannot != nil }, set: { if !$0, ask?.cannot != nil { ask = nil } })) {
                Button("好", role: .cancel) {}
            } message: {
                Text(ask?.cannot ?? "")
            }
    }
}

@MainActor
enum UsedPlatforms {
    private static let key = "pf.usedPlatforms"
    private static var memory: [String: [String]] = [:]

    private static var all: [String: [String]] {
        get {
            #if DEBUG
            if DemoSeed.enabled { return memory }
            #endif
            return (UserDefaults.standard.dictionary(forKey: key) as? [String: [String]]) ?? [:]
        }
        set {
            #if DEBUG
            if DemoSeed.enabled { memory = newValue; return }
            #endif
            UserDefaults.standard.set(newValue, forKey: key)
        }
    }

    static func of(_ id: String) -> Set<String> { Set(all[id] ?? []) }

    /// What a 发布机 said: every platform with an account logged in there is kept as used.
    static func note(_ id: String, _ w: RelayWorker?) {
        guard let w else { return }
        let before = of(id)
        var seen = before
        for k in Platform.allCases.map(\.rawValue) where Machine.accounts(w, k).contains(where: { $0.state == .in }) { seen.insert(k) }
        guard seen != before else { return }
        all[id] = seen.sorted()
    }

    /// Removed from this phone: forgotten with it.
    static func forget(_ id: String) {
        guard all[id] != nil else { return }
        all[id] = nil
    }
}
