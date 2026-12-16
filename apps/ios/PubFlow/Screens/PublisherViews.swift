import AVFoundation
import SwiftUI
#if !targetEnvironment(macCatalyst)
import VisionKit
#endif


extension Machine {
    struct Line {
        let text: String
        let color: Color
    }

    /// `trouble`: platforms used there and logged out now ("抖音未登录", `Spot.trouble`), said after 在线.
    static func line(_ r: Reading, publisher: String? = nil, trouble: String? = nil) -> Line {
        let way = r.way.map { " · " + ($0 == .lan ? $0.short : ($0 == .server ? "经自建服务器" : "经 " + $0.short)) } ?? ""
        switch r.status {
        case .unpaired: return Line(text: "未配对", color: .secondary)
        case .connecting: return Line(text: "连接中", color: .secondary)
        case .online:
            if let reason = attentionText(for: r.reported) { return Line(text: "在线 · " + reason + way, color: .orange) }
            if let trouble { return Line(text: "在线 · " + trouble + way, color: .orange) }
            return Line(text: "在线" + (ownWork(r.reported, publisher: publisher ?? r.publisher).map { " · " + $0 } ?? "") + way, color: PF.ok)
        case .offline:
            return Line(text: "离线" + (r.reported?.lastSeen.map { "（最后在线 " + Machine.when($0) + "）" } ?? "") + way, color: .orange)
        case .unreachable:
            return Line(text: r.problem?.short ?? "连不上", color: r.problem?.needsAction == true ? .orange : .red)
        case .invalid:
            return r.untrusted ? Line(text: "证书不符", color: .red) : Line(text: "配对已失效 · 需重新配对", color: .orange)
        }
    }

    static func ownWork(_ w: RelayWorker?, publisher: String?) -> String? {
        let mine = MyJobs.ids(for: publisher)
        guard !mine.isEmpty, let d = w?.doing, d.step == "fetch" || d.step == "run" else { return nil }
        guard let job = d.job, mine.contains(job) else { return "排队中" }
        switch d.step {
        case "fetch": return "正在接收稿件" + (d.percent.map { " \($0)%" } ?? "")
        default: return d.dry == true ? "试运行，只填写、不发布" : "正在发布"
        }
    }

    /// What was heard of the one leading, as `read` hands it.
    var reading: Reading {
        Reading(status: status, reported: reported, untrusted: untrusted, way: way, problem: problem,
                publisher: PublisherBook.shared.current?.id)
    }

    /// The icon of the 发布机 picked.
    var symbol: String { DeviceKind.symbol(kind, can: can, name: name) }

    var statusText: String { Machine.line(reading).text }
    var statusColor: Color { Machine.line(reading).color }

    /// Who is logged in on one platform, as the 发布机 read it; from a 发布机 that says only yes or no, that; nil when not
    /// known yet.
    func account(_ k: String) -> RelayAccount? { Self.account(reported, k) }

    static func account(_ w: RelayWorker?, _ k: String) -> RelayAccount? {
        if let a = w?.accounts?[k] { return a }
        if let b = w?.logins?[k] { return RelayAccount(state: b ? .in : .out, checked: w?.loginsChecked) }
        return nil
    }

    func accounts(_ k: String) -> [RelayAccount] { Self.accounts(reported, k) }

    static func accounts(_ w: RelayWorker?, _ k: String) -> [RelayAccount] {
        if w?.capabilities?.contains("account") == true, let list = w?.platformAccounts?[k], !list.isEmpty { return list }
        guard var a = account(w, k) else { return [] }
        a.id = RelayAccount.main
        return [a]
    }

    /// The 发布机 (and the server between) takes a post naming its account and can add accounts.
    var supportsAccounts: Bool { reported?.capabilities?.contains("account") == true }

    func hasChoice(_ k: String) -> Bool {
        let all = choices(k)
        return all.count > 1 || (all.first?.spots.count ?? 0) > 1
    }

    /// The account a post goes out on: the one picked for it while it is still there, else the default for photos or
    /// videos (设置 → 平台), else the 发布机's own.
    func chosen(_ post: Post, defaults: [String: String]?) -> RelayAccount? {
        let list = accounts(post.platform.rawValue)
        if let a = post.account, let hit = list.first(where: { $0.id == a }) { return hit }
        let key = post.platform.rawValue + (post.isClip || post.isVideo ? ".video" : ".photo")
        if let d = inUse(key, defaults: defaults), let hit = list.first(where: { $0.id == d }) { return hit }
        return list.first
    }

    func inUse(_ key: String, defaults: [String: String]?) -> String? {
        if let u = reported?.uses { return u[key] ?? RelayAccount.main }
        return defaults?[key]
    }

    /// The 发布机 keeps 在用 for every phone.
    var keepsInUse: Bool { reported?.uses != nil }

    /// A login going on on the 发布机 (whichever phone started it) on this platform.
    func loginNow(_ k: String) -> RelayLoginNow? {
        guard status == .online, let l = reported?.login, l.platform == k else { return nil }
        return l
    }


    /// One account on one 发布机.
    struct AccountSpot: Equatable {
        var account: RelayAccount
        /// The other 发布机 it is on; nil for the one leading.
        var on: PairedPublisher?
        var place: String
        var online: Bool
        /// That 发布机 fills 小红书实况 in.
        var live: Bool
        var pick: String {
            let id = account.id ?? RelayAccount.main
            return on.map { id + "@" + $0.id } ?? id
        }
    }

    /// One account to pick, with every 发布机 it is logged in on (the same 小红书号 on a Mac and an iPad is one account).
    struct AccountChoice: Identifiable, Equatable {
        var spots: [AccountSpot]
        var account: RelayAccount { spots[0].account }
        var id: String { spots[0].pick }
        /// 「Mac mini」, 「Mac mini、iPad」.
        var places: String { spots.map { "「\($0.place)」" }.joined(separator: "、") }
    }

    /// Where a post goes for the account picked for it.
    enum AccountRoute: Equatable {
        /// The 发布机 picked, as without accounts.
        case picked
        /// Another paired 发布机.
        case to(PairedPublisher)
        /// This phone itself, on the spot (当场发, `claude/iphone-onspot`: set through `Machine.thisDevice`).
        case here
        case blocked(String)
    }

    /// Who this phone is set to post as on a platform ("xhs", "mo") when it posts on the spot; nil when it does not. Set by
    /// 当场发 (its 本机账号, `LocalAccounts.pinned`), which then takes a post routed `.here`.
    static var thisDevice: ((String) -> (name: String?, number: String?)?)?

    /// The same account: the same number where both have one (a nickname can change), else the same nickname.
    static func same(_ a: (name: String?, number: String?), _ b: (name: String?, number: String?)) -> Bool {
        if let x = a.number, let y = b.number, !x.isEmpty, !y.isEmpty { return x == y }
        guard let x = a.name, !x.isEmpty else { return false }
        return x == b.name
    }

    /// Every account on one platform across the paired 发布机: the one leading first (its accounts, as before), then the
    /// others' logged-in ones; the same account on two is one choice.
    func choices(_ k: String) -> [AccountChoice] {
        let mine = here.uses(k) ? accounts(k) : accounts(k).filter { $0.state == .in }
        var spots = mine.map {
            AccountSpot(account: $0, on: nil, place: name, online: status == .online, live: Platform(rawValue: k)?.takesLive == true && takesLive)
        }
        for o in others {
            guard let w = o.reading.reported else { continue }
            let list: [RelayAccount]
            if w.capabilities?.contains("account") == true, let all = w.platformAccounts?[k], !all.isEmpty { list = all }
            else if var a = w.accounts?[k] { a.id = RelayAccount.main; list = [a] }
            else { continue }
            for a in list where a.state == .in {
                spots.append(AccountSpot(account: a, on: o.publisher, place: o.publisher.name, online: o.reading.status == .online,
                                         live: Platform(rawValue: k)?.takesLive == true && Self.postsLive(w, kind: o.publisher.kind)))
            }
        }
        var out: [AccountChoice] = []
        for s in spots {
            if s.account.state == .in, let i = out.firstIndex(where: {
                $0.account.state == .in && Self.same(($0.account.name, $0.account.number), (s.account.name, s.account.number))
            }) {
                out[i].spots.append(s)
            } else {
                out.append(AccountChoice(spots: [s]))
            }
        }
        return out
    }

    /// The choice a post's pick names; nil when it names none still there.
    func choice(_ post: Post) -> AccountChoice? {
        guard let a = post.account else { return nil }
        return choices(post.platform.rawValue).first { $0.spots.contains { $0.pick == a } }
    }

    func route(_ post: Post, live: Bool, album: Bool = false, shown: AccountChoice? = nil) -> AccountRoute? {
        guard hasChoice(post.platform.rawValue), let c = choice(post) ?? shown else { return nil }
        let who = "「\(Self.title(c.account))」"
        let usable = { (s: AccountSpot) in s.on == nil || s.online }
        if live {
            if let me = Self.thisDevice?(post.platform.rawValue), Self.same(me, (c.account.name, c.account.number)) { return .here }
            if let s = c.spots.first(where: { $0.live && usable($0) }) { return s.on.map { .to($0) } ?? .picked }
            if let s = c.spots.first(where: \.live) {
                return .blocked("\(who)在「\(s.place)」上，「\(s.place)」现在不在线。等它上线后再发，或换一个号。")
            }
            if album {
                return .blocked("\(who)登在\(c.places)上，那里发不了音乐图集。音乐图集要在登着这个号的手机或 iPad 上发：换一个号，或在配乐里关闭「发表为音乐图集」。")
            }
            return .blocked("\(who)登在\(c.places)上，那里发不了实况照片。实况要在登着这个号的手机或 iPad 上发：换一个号，或关闭这条稿的「保留实况照片」。")
        }
        if let a = post.account, let s = c.spots.first(where: { $0.pick == a }), let p = s.on, c.spots.count > 1 {
            if s.online { return .to(p) }
            let rest = c.spots.filter { $0.pick != a && usable($0) }.map { "「\($0.place)」" }.joined(separator: "、")
            return .blocked("「\(s.place)」现在不在线。等它上线后再发" + (rest.isEmpty ? "。" : "，或改由\(rest)发。"))
        }
        if let s = c.spots.first(where: usable) { return s.on.map { .to($0) } ?? .picked }
        let s = c.spots[0]
        return .blocked("\(who)在「\(s.place)」上，「\(s.place)」现在不在线。等它上线后再发，或换一个号。")
    }

    static func title(_ a: RelayAccount) -> String {
        if let n = a.shownName, a.state == .in { return n }
        if let n = a.shownNumber { return n }
        return a.state == .out ? "未登录的账号" : "没读到昵称"
    }

    /// 18:20 today, 昨天 18:20, 11月30日 18:20, 2026年11月30日 18:20 in another year.
    static func when(_ d: Date) -> String {
        let cal = Calendar.current
        let f = DateFormatter()
        f.dateFormat = cal.isDateInToday(d) ? "HH:mm" : cal.isDateInYesterday(d) ? "昨天 HH:mm"
            : cal.isDate(d, equalTo: Date(), toGranularity: .year) ? "M月d日 HH:mm" : "yyyy年M月d日 HH:mm"
        return f.string(from: d)
    }

    /// 刚刚, 12 分钟前, 3 小时前, 11月30日.
    static func ago(_ d: Date, now: Date = Date()) -> String {
        let s = now.timeIntervalSince(d)
        if s < 60 { return "刚刚" }
        if s < 3600 { return "\(Int(s / 60)) 分钟前" }
        if s < 86400 { return "\(Int(s / 3600)) 小时前" }
        let f = DateFormatter()
        f.dateFormat = "M月d日"
        return f.string(from: d)
    }

    /// Where to log in on the Mac, per platform.
    static func howToLogIn(_ k: String, on mac: String) -> String {
        switch k {
        case "xhs": return "在\(mac)的 ego lite 浏览器里打开小红书创作服务平台，扫码登录"
        case "dy": return "在\(mac)的 ego lite 浏览器里打开抖音创作者中心，扫码登录"
        case "sph": return "在\(mac)的 ego lite 浏览器里打开视频号助手，用微信扫码登录"
        case "bili": return "在\(mac)的 ego lite 浏览器里打开哔哩哔哩创作中心，扫码登录"
        case "x": return "在\(mac)的 ego lite 浏览器里打开 x.com 登录"
        case "wx": return "在\(mac)的 ego lite 浏览器里打开公众平台（mp.weixin.qq.com），用微信扫码登录"
        case "mo": return "在\(mac)上打开电脑版微信，用手机微信扫码登录"
        default: return "在\(mac)上登录"
        }
    }

    static let untrustedNote = "发布机的安全证书与配对时不一致，已停止发送。如发布机曾重新安装，请扫描其屏幕上的二维码重新配对；否则当前网络可能存在安全风险，请勿继续发布或重新配对。"

    /// New posts go to this paired 发布机 from now on (picked in 设置 → 发布机 or the publish sheet): what was heard of
    /// the one before is forgotten, and this one is asked. False when the choice could not be kept.
    @discardableResult
    func use(_ p: PairedPublisher) async -> Bool {
        let book = PublisherBook.shared
        if book.current?.id == p.id { return true }
        guard book.setDefault(p.id) else { return false }
        reset()
        await refresh(force: true)
        return true
    }
}

enum DeviceKind {
    static func symbol(_ kind: String?, can: [String] = [], name: String? = nil) -> String {
        let kind = kind ?? name.flatMap(guess)
        switch kind {
        case "macmini": return "macmini"
        case "macbook": return "laptopcomputer"
        case "imac", "mac": return "desktopcomputer"
        case "ipad": return "ipad"
        case "iphone": return "iphone"
        // A 发布机 from before that says no kind: an iPad says what it can do, a Mac does not.
        default: return PublisherCan.isDevice(can) ? "ipad" : "desktopcomputer"
        }
    }

    private static func guess(_ name: String) -> String? {
        let n = name.lowercased()
        if n.contains("mini") && !n.contains("ipad") { return "macmini" }
        if n.contains("macbook") { return "macbook" }
        if n.contains("imac") { return "imac" }
        if n.contains("ipad") { return "ipad" }
        if n.contains("iphone") { return "iphone" }
        return nil
    }

    /// The platforms a 发布机 logs into, when it did not say: an iPad's WeChat and 小红书, a Mac's three.
    static func platforms(can: [String]) -> [String] {
        PublisherCan.isDevice(can) ? ["mo", "xhs"] : ["xhs", "dy", "sph", "x", "wx"]
    }

    /// Whose account a platform's login is: 朋友圈 is posted with the WeChat account.
    static func accountLabel(_ k: String) -> String {
        k == Platform.mo.rawValue ? "微信" : Platform(rawValue: k)?.label ?? k
    }

    /// What the platform calls its account number.
    static func numberLabel(_ k: String) -> String {
        switch k {
        case "xhs": return "小红书号"
        case "dy": return "抖音号"
        case "sph": return "视频号 ID"
        case "x": return "用户名"
        case "wx": return "原始 ID"
        case "mo": return "微信号"
        case "bili": return "UID"
        default: return "账号"
        }
    }
}

extension RelayAccount {
    /// The nickname as read; not a platform's or app's own name standing in for one (「微信」).
    var shownName: String? {
        guard let n = name?.trimmingCharacters(in: .whitespaces), !n.isEmpty else { return nil }
        let apps: Set<String> = ["微信", "WeChat", "小红书", "抖音", "视频号", "哔哩哔哩", "公众号", "X"]
        return apps.contains(n) ? nil : n
    }

    var shownNumber: String? {
        guard let n = number?.trimmingCharacters(in: .whitespaces), !n.isEmpty, !n.lowercased().hasPrefix("wxid_") else { return nil }
        return n
    }
}

/// One account name logged in on a 发布机, with the platforms it is on there; `inUse` where that platform has several there
/// and this is the one posts go out on.
struct DeviceAccount: Identifiable, Equatable {
    var name: String
    var keys: [String]
    var inUse: Bool
    var id: String { name + (inUse ? "#" : "") + keys.joined() }

    /// What a 发布机 reported, in platform order; the same nickname on several platforms is one line.
    @MainActor static func list(_ w: RelayWorker?, defaults: [String: String]?) -> [DeviceAccount] {
        guard let w else { return [] }
        var out: [DeviceAccount] = []
        for k in Platform.allCases.map(\.rawValue) {
            let all: [RelayAccount]
            if let many = w.platformAccounts?[k], !many.isEmpty { all = many }
            else if let one = w.accounts?[k] { all = [one] }
            else { continue }
            let on = all.filter { $0.state == .in }
            for a in on {
                let name = Machine.title(a)
                let use = on.count > 1 && (a.id ?? RelayAccount.main) == (defaults?[k + ".photo"] ?? on[0].id ?? RelayAccount.main)
                if let i = out.firstIndex(where: { $0.name == name && $0.inUse == use }) { out[i].keys.append(k) }
                else { out.append(DeviceAccount(name: name, keys: [k], inUse: use)) }
            }
        }
        return out
    }
}

/// A pairing to start: from 添加发布机, from 重新配对, or from a link the system camera read (the code filled in, nothing
/// sent until 配对 is pressed).
struct PairStart: Identifiable {
    let id = UUID()
    var link: PairLink? = nil
    /// 重新配对 (the pairing gone): said so in the title.
    var again = false
    /// Opened from 自建服务器 in 设置: the address of a server of one's own is open to fill in.
    var server = false
}

/// 添加发布机: scan the Mac's QR code or type its 配对码, wait for 允许 on the Mac (the same 4 digits on both), done.
struct PairingSheet: View {
    @StateObject private var flow: PairingFlow
    /// 发布机 on this Wi-Fi network, looked for while the page is open.
    @StateObject private var nearby = NearbyPublishers()
    @ObservedObject private var machine = Machine.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var scanning = false
    @State private var cameraNote: String?
    @State private var cameraDenied = false
    /// Said on top: the code came in a link, or names a relay that is not the usual one.
    @State private var notice: String?
    private let fromLink: Bool
    private let again: Bool

    init(start: PairStart) {
        let flow = PairingFlow(link: start.link)
        if start.server { flow.otherRelay = true }
        _flow = StateObject(wrappedValue: flow)
        fromLink = start.link != nil
        again = start.again
        if let r = start.link?.relay, start.link?.pin != nil {
            _notice = State(initialValue: Self.onLAN(r))
        } else if let r = start.link?.relay, r != RelayAddress.home {
            _notice = State(initialValue: Self.otherRelay(r))
        } else if start.link != nil, RelayAddress.home == nil {
            _notice = State(initialValue: Self.noAddress)
        } else if start.link != nil {
            _notice = State(initialValue: "已读取二维码中的配对码，确认无误后点击「配对」。")
        }
    }

    private static let noAddress = "此二维码缺少发布机地址，可能来自旧版发布机程序。请更新发布机后重新出码。"

    /// A code for another relay is never paired on its own: the person is told and presses 配对.
    private static func otherRelay(_ r: URL) -> String {
        "此二维码使用自建服务器 \(RelayAddress.label(r))，照片与视频将经由该服务器传输。请确认信任后再点击「配对」。"
    }

    /// A link the system camera opened, for a 发布机 on this Wi-Fi network: it could have come from any screen, so the
    /// person says it is theirs by pressing 配对 (one scanned in this page pairs at once).
    private static func onLAN(_ r: URL) -> String {
        "此二维码来自同一 Wi-Fi 网络中的发布机。请确认二维码来自你的发布机后，点击「配对」。"
    }

    var body: some View {
        NavigationStack {
            Group {
                switch flow.step {
                case .form, .claiming: form
                case let .waiting(check, mac): waiting(check, mac)
                case let .paired(p): paired(p)
                }
            }
            .navigationTitle(flow.isPaired ? "已配对" : again ? "重新配对" : "添加发布机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !flow.isPaired {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消", systemImage: "xmark") {
                            flow.cancel()
                            dismiss()
                        }
                        .accessibilityIdentifier("pair-cancel")
                    }
                }
                #if targetEnvironment(macCatalyst)
                if flow.step == .form || flow.step == .claiming {
                    ToolbarItem(placement: .confirmationAction) { pairButton.buttonStyle(.borderedProminent) }
                }
                #endif
            }
        }
        #if targetEnvironment(macCatalyst)
        .frame(minWidth: 520, idealWidth: 580, minHeight: 680, idealHeight: 760)
        #endif
        .interactiveDismissDisabled(flow.step != .form && !flow.isPaired)
        .onAppear { if !fromLink { nearby.start() } }
        .onDisappear {
            flow.cancel()
            nearby.stop()
        }
        .onChange(of: nearby.found) { _, found in flow.autoPick(found) }
        // Back from Settings (本地网络 turned on there): looked for again.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, !fromLink, nearby.state != .searching || nearby.found.isEmpty { nearby.restart() }
        }
        #if !targetEnvironment(macCatalyst)
        .fullScreenCover(isPresented: $scanning) {
            ScanView { link in
                flow.use(link)
                if link.pin != nil {
                    // A 发布机 on this network: claimed at once; paired only once the digits are said to match.
                    notice = nil
                    flow.start()
                } else if let r = link.relay, r != RelayAddress.home {
                    notice = Self.otherRelay(r)
                } else if RelayAddress.home == nil {
                    notice = Self.noAddress
                } else {
                    notice = nil
                    flow.start()
                }
            }
        }
        #endif
    }

    // MARK: form

    private var form: some View {
        Form {
            if let p = flow.problem {
                Section {
                    Label(p, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
                }
                .accessibilityIdentifier("pair-problem")
            }
            if let notice {
                Section {
                    Label(notice, systemImage: "info.circle").foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("pair-notice")
            }
            // From a link: the code it brought first.
            if fromLink {
                codeSection
                scanSection
            } else {
                scanSection
                nearbySection
                codeSection
            }
            Section {
                TextField(PhoneInfo.standard.name, text: $flow.phoneName)
                    .accessibilityIdentifier("pair-phone-name")
            } header: {
                Text("\(Dev.this)的名字")
            } footer: {
                Text("发布机上会显示这个名字，便于识别。")
            }
            Section {
                DisclosureGroup("自建服务器", isExpanded: $flow.otherRelay) {
                    TextField("https://relay.example.com/api/", text: $flow.relayText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .accessibilityIdentifier("pair-relay")
                }
                .accessibilityIdentifier("pair-other-relay")
            } footer: {
                Text(relayFooter)
            }
        }
        #if !targetEnvironment(macCatalyst)
        .safeAreaInset(edge: .bottom) {
            pairButton
                .font(.headline)
                .glassProminentButton()
                .controlSize(.large)
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
        }
        #endif
    }

    private var pairButton: some View {
        Button {
            notice = nil
            flow.start()
        } label: {
            Group {
                if flow.step == .claiming { ProgressView() } else { Text("配对") }
            }
            #if !targetEnvironment(macCatalyst)
            .frame(maxWidth: .infinity)
            #endif
        }
        .disabled(!flow.canStart)
        .accessibilityIdentifier("pair-start")
    }

    private var scanSection: some View {
        Section {
            if !fromLink {
                #if targetEnvironment(macCatalyst)
                Text("在发布机上开启配对，屏幕将显示 8 位配对码，在下方输入即可。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                #else
                Text("在发布机上开启配对（iPad 或 iPhone 在「当发布机」中点击「添加手机」），屏幕将显示二维码与 8 位配对码。扫描二维码即可完成配对，无需输入。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                #endif
            }
            #if !targetEnvironment(macCatalyst)
            Button {
                openScanner()
            } label: {
                Label(fromLink ? "重新扫码" : "扫描二维码", systemImage: "qrcode.viewfinder")
            }
            .accessibilityIdentifier("pair-scan")
            #endif
            if let cameraNote {
                Text(cameraNote).font(.footnote).foregroundStyle(.secondary)
                if cameraDenied {
                    Button("前往设置") {
                        if let u = URL(string: UIApplication.openSettingsURLString) { openURL(u) }
                    }
                }
            }
        } footer: {
            Text("配对后，\(Dev.this)可以用发布机上登录的账号发布。每次配对都需在发布机上点击「允许」。")
        }
    }

    private var codeSection: some View {
        Section {
            TextField("K7M9-P4X2", text: Binding(get: { flow.code }, set: { typed in
                flow.code = typed
                let shown = PairCode.display(typed)
                if shown != typed { DispatchQueue.main.async { if flow.code == typed { flow.code = shown } } }
            }))
                .font(.title3.monospaced())
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .keyboardType(.asciiCapable)
                .accessibilityIdentifier("pair-code")
        } header: {
            Text("配对码")
        } footer: {
            if let hint = flow.codeHint { Text(hint).foregroundStyle(.orange).accessibilityIdentifier("pair-code-hint") }
        }
    }

    /// 发布机 found on this Wi-Fi network (Bonjour): one is picked, and the code typed goes to it.
    private var nearbySection: some View {
        Section {
            ForEach(nearby.found) { n in
                Button {
                    flow.select(n)
                } label: {
                    HStack {
                        Label(n.name, systemImage: DeviceKind.symbol(n.kind ?? "mac")).foregroundStyle(.primary)
                        Spacer()
                        if flow.picked(n) { Image(systemName: "checkmark").foregroundStyle(.tint) }
                    }
                }
                .accessibilityIdentifier("pair-nearby")
                .accessibilityAddTraits(flow.picked(n) ? .isSelected : [])
            }
            switch nearby.state {
            case .searching where nearby.found.isEmpty:
                HStack(spacing: 8) {
                    ProgressView()
                    Text("正在查找…").foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("pair-nearby-searching")
            case .denied:
                Text("未获得「本地网络」权限").foregroundStyle(.secondary)
                Button("前往设置") {
                    if let u = URL(string: UIApplication.openSettingsURLString) { openURL(u) }
                }
                .accessibilityIdentifier("pair-nearby-settings")
            case .failed:
                Text("查找失败").foregroundStyle(.secondary)
                Button("重试") { nearby.restart() }
                    .accessibilityIdentifier("pair-nearby-retry")
            default:
                EmptyView()
            }
        } header: {
            Text("附近的发布机")
        } footer: {
            Text(nearbyFooter).accessibilityIdentifier("pair-nearby-note")
        }
    }

    private var nearbyFooter: String {
        switch nearby.state {
        case .denied:
            return "未获得「本地网络」权限时，无法查找或连接附近的发布机。请在系统「设置 → OneFlow」中开启「本地网络」。"
        case .failed:
            return "暂时无法自动查找发布机。请重试，或扫描发布机屏幕上的二维码配对。"
        case .searching:
            if flow.otherRelay { return "当前使用自建服务器配对。" }
            if let n = flow.lan, !n.name.isEmpty { return "配对码将发送至「\(n.name)」。" }
            if nearby.found.isEmpty { return "请确认\(Dev.bare)与发布机连接同一 Wi-Fi 网络，且发布机已开启。" }
            return "请选择要配对的发布机，再输入其屏幕上显示的配对码。"
        }
    }

    private var relayFooter: String {
        guard flow.otherRelay else { return "有自己的服务器时使用。扫描发布机的配对码时，服务器地址会自动填好，一般无需手动填写。" }
        guard let r = flow.relay else { return "请输入有效的 https:// 地址，例如 relay.example.com。" }
        if RelayAddress.onLAN(r) { return "附近的发布机无需在此填写，请在上方选择，或扫描其屏幕上的二维码。" }
        return "照片与视频将经由 \(RelayAddress.label(r)) 传输，请仅在信任该服务器时配对。"
    }

    #if !targetEnvironment(macCatalyst)
    private func openScanner() {
        guard DataScannerViewController.isSupported else {
            cameraNote = "这台设备不能扫码，请输入配对码。"
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            scanning = true
        case .notDetermined:
            Task {
                if await AVCaptureDevice.requestAccess(for: .video) {
                    scanning = true
                } else {
                    cameraNote = "没有相机权限，请输入配对码。"
                    cameraDenied = true
                }
            }
        default:
            cameraNote = "要扫码，请在「设置 → OneFlow」里打开相机；也可以输入配对码。"
            cameraDenied = true
        }
    }
    #endif

    // MARK: waiting for 允许

    private func waiting(_ check: String, _ mac: String) -> some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "desktopcomputer").font(.system(size: 44)).foregroundStyle(.secondary)
            Text(flow.awaitingConfirm ? "核对两边的核对码" : "请在发布机上确认配对").font(.title2.weight(.semibold))
            // On the network these 4 digits are what tells someone standing in for the Mac apart: compared on both sides.
            Text(flow.awaitingConfirm ? "请确认发布机上显示的核对码与下方一致。一致时，点击下方「核对码一致」，并在发布机上点击「允许」。"
                 : "确认发布机上显示的核对码与下方一致后，再点击「允许」。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Text(check)
                .font(.system(size: 60, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .tracking(10)
                .accessibilityLabel("核对码 " + check.map(String.init).joined(separator: " "))
                .accessibilityIdentifier("pair-check")
            if flow.awaitingConfirm {
                Button {
                    flow.confirmCheck()
                } label: {
                    Text("核对码一致").font(.headline).frame(maxWidth: 240)
                }
                .glassProminentButton()
                .controlSize(.large)
                .accessibilityIdentifier("pair-confirm-check")
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(flow.retrying ? "连不上发布机，正在重试…" : "正在等待「\(mac)」确认…")
                }
                .foregroundStyle(flow.retrying ? .orange : .secondary)
            }
            Spacer()
            Text("如两边核对码不一致，连接可能存在安全风险，请勿点击「允许」，并在此取消配对。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("取消配对") {
                flow.cancel()
                dismiss()
            }
            .glassButton()
            .accessibilityIdentifier("pair-wait-cancel")
        }
        .padding(24)
        .frame(maxWidth: .infinity)
    }

    // MARK: paired

    private func paired(_ p: PairedPublisher) -> some View {
        Form {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 48)).foregroundStyle(PF.ok)
                    Text("已配对\(p.name)").font(.title3.weight(.semibold))
                    Text(machine.spot(p.id)?.listLine.text ?? "连接中").font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("pair-done")
            }
            PairedAccounts(id: p.id)
        }
        .safeAreaInset(edge: .bottom) {
            Button {
                dismiss()
            } label: {
                Text("完成").font(.headline).frame(maxWidth: .infinity)
            }
            .glassProminentButton()
            .controlSize(.large)
            .padding(.horizontal, 20)
            .padding(.bottom, 8)
            .accessibilityIdentifier("pair-finish")
        }
    }
}

#if !targetEnvironment(macCatalyst)
/// The camera on the Mac's QR code.
private struct ScanView: View {
    let found: (PairLink) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var wrong = false

    var body: some View {
        ZStack {
            QRScanner { text in
                if let link = PairLink(text) {
                    found(link)
                    dismiss()
                } else if !wrong {
                    wrong = true
                    Task {
                        try? await Task.sleep(for: .seconds(2.5))
                        wrong = false
                    }
                }
            }
            .ignoresSafeArea()
            VStack {
                HStack {
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark").font(.headline).frame(width: 30, height: 30)
                    }
                    .glassButton()
                    .accessibilityLabel("关闭")
                }
                .padding()
                Spacer()
                Text(wrong ? "这不是 OneFlow 的配对二维码" : "对准发布机屏幕上的二维码")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect()
                    .padding(.bottom, 40)
            }
        }
    }
}

private struct QRScanner: UIViewControllerRepresentable {
    let found: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])], qualityLevel: .balanced,
                                           recognizesMultipleItems: false, isHighFrameRateTrackingEnabled: false,
                                           isHighlightingEnabled: true)
        vc.delegate = context.coordinator
        DispatchQueue.main.async { try? vc.startScanning() }
        return vc
    }

    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ vc: DataScannerViewController, coordinator: Coordinator) {
        vc.stopScanning()
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let found: (String) -> Void

        init(found: @escaping (String) -> Void) { self.found = found }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for item in addedItems {
                if case let .barcode(code) = item, let text = code.payloadStringValue {
                    found(text)
                    return
                }
            }
        }
    }
}
#endif

/// Just paired: the accounts the new 发布机 is logged into, as it reads them (`Machine.pairedNow`). Added and changed on its
/// own page in 设置 → 发布机.
private struct PairedAccounts: View {
    let id: String
    @ObservedObject private var machine = Machine.shared

    var body: some View {
        if let s = machine.spot(id) {
            let list = DeviceAccount.list(s.reported, defaults: nil)
            Section {
                if list.isEmpty {
                    HStack(spacing: 10) {
                        if s.checking || s.status == .connecting { ProgressView() }
                        Text(s.cannotRead ?? (s.checking || s.status == .connecting ? "正在请它检查一次账号…" : "还没有登录任何平台。"))
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(list) { a in
                    HStack(spacing: 12) {
                        HStack(spacing: 3) { ForEach(a.keys, id: \.self) { PlatformMark(key: $0, size: PlatformMark.chip) } }
                        Text(a.name).lineLimit(1)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(a.keys.map(DeviceKind.accountLabel).joined(separator: "、") + " " + a.name)
                }
            } header: {
                Text("「\(s.name)」上的账号")
            } footer: {
                Text("在「设置 → 发布机 → \(s.name)」中添加账号和平台。")
            }
            .accessibilityIdentifier("pair-accounts")
        }
    }
}
