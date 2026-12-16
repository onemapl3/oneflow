import SwiftUI


struct PlatformMark: View {
    static let row: CGFloat = 24
    static let chip: CGFloat = 16
    let key: String
    var size: CGFloat = PlatformMark.row

    var body: some View {
        Image("platform-\(key)")
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
            .accessibilityHidden(true)
    }
}

/// One platform's accounts on one 发布机: who, 在用 or 切换, 去登录 when logged out, 添加账号. An iPad's 小红书 is its own
/// 切换账号 list (`DeviceAccountsSection`).
struct PlatformAccountsSection: View {
    /// The 发布机 (`Machine.Spot.id`).
    let publisher: String
    let key: String
    /// Headed by the 发布机 (on a platform's page) rather than by the platform (on a 发布机's page).
    var byMachine = false
    /// A login or 添加账号 asked (the page shows it).
    let ask: (AccountAsk) -> Void
    @ObservedObject private var machine = Machine.shared
    @EnvironmentObject private var store: Store
    /// 切换 tapped: asked once before the 发布机 changes who posts.
    @State private var askSwitch: RelayAccount?
    /// The account being switched to, until the 发布机 says it is 在用.
    @State private var switching: String?
    @State private var note: String?

    private var label: String { DeviceKind.accountLabel(key) }

    var body: some View {
        if let s = machine.spot(publisher) {
            if s.isDevice, key == Platform.xhs.rawValue, s.account(key)?.state == .in {
                DeviceAccountsSection(key: key, publisher: DeviceTarget(id: s.id, name: s.name), worker: s.reported, online: s.online,
                                      relay: { machine.spot(publisher)?.relay }, title: byMachine ? nil : label)
            } else {
                section(s)
            }
        }
    }

    private func section(_ s: Machine.Spot) -> some View {
        let list = s.accounts(key)
        return Section {
            ForEach(list, id: \.id) { a in
                let id = a.id ?? RelayAccount.main
                AccountLine(key: key, publisher: s.id, account: a, online: s.online, marks: marks(s, a), use: use(s, a),
                            switching: switching == id, waiting: waiting(s, a),
                            login: { ask(.login(LoginTarget(platform: key, account: a.id, publisher: s.id))) },
                            switchTo: { askSwitch = a })
            }
            if let now = s.loginNow(key), now.account == "new" {
                // A new account being logged in (from this phone or another): what it waits for; tapped, followed.
                Button { ask(.login(LoginTarget(platform: key, account: "new", publisher: s.id))) } label: { NewLoginLine(now: now) }
                    .accessibilityIdentifier("account-logging-in")
            } else if s.addsAccounts(key) {
                Button { ask(s.add(key)) } label: { Label("添加账号", systemImage: "plus") }
                    .disabled(!s.online)
                    .accessibilityIdentifier("account-add-\(key)")
            }
        } header: {
            HStack(spacing: 6) {
                if byMachine {
                    Text("「\(s.name)」")
                } else {
                    PlatformMark(key: key, size: PlatformMark.chip)
                    Text(label)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("platform-\(key)")
        } footer: {
            if let f = footer(s, list) { Text(f) }
        }
        .confirmationDialog(askSwitch.map { "让「\(s.name)」切到「\(Machine.title($0))」？" } ?? "", isPresented: Binding(
            get: { askSwitch != nil }, set: { if !$0 { askSwitch = nil } }), titleVisibility: .visible, presenting: askSwitch) { a in
            Button(splitNow(s) ? "图文和视频都用它发" : "切换") { Task { await switchTo(s, a, kinds: kinds) } }
                .accessibilityIdentifier("account-switch-confirm")
            if kinds.count > 1, !splitNow(s) {
                Button("只用它发图文") { Task { await switchTo(s, a, kinds: [".photo"]) } }
                    .accessibilityIdentifier("account-switch-photo")
                Button("只用它发视频") { Task { await switchTo(s, a, kinds: [".video"]) } }
                    .accessibilityIdentifier("account-switch-video")
            }
            Button("取消", role: .cancel) {}
        } message: { a in
            Text(switchNote(s, a))
        }
        // While a login goes on there, what it waits for is kept up to date.
        .task(id: s.loginNow(key)?.id) {
            while machine.spot(publisher)?.loginNow(key) != nil, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                await machine.refresh(force: true)
            }
        }
    }

    /// One line at most: what 切换 could not do, else what 切换 changes when there is more than one.
    private func footer(_ s: Machine.Spot, _ list: [RelayAccount]) -> String? {
        if let note { return note + "。" }
        guard s.keepsInUse, list.filter({ $0.state == .in }).count > 1 else { return nil }
        return "切换只改由哪个账号发，其他账号仍保持登录。"
    }

    /// The kinds of post a platform has: 视频号 only videos.
    private var kinds: [String] { key == Platform.sph.rawValue ? [".video"] : [".photo", ".video"] }

    /// 在用 for every kind, for some, or none (then 切换 when it is logged in and the 发布机 keeps 在用).
    private func use(_ s: Machine.Spot, _ a: RelayAccount) -> AccountLine.Use {
        let id = a.id ?? RelayAccount.main
        let used = kinds.filter { current(s, $0) == id }
        if used.count == kinds.count { return .all }
        return a.state == .in && s.online && (s.keepsInUse || s.lead) ? .switchable : .none
    }

    /// A login going on there for this account: what it waits for.
    private func waiting(_ s: Machine.Spot, _ a: RelayAccount) -> String? {
        guard let now = s.loginNow(key), now.account == (a.id ?? RelayAccount.main) else { return nil }
        return "正在登录 · " + now.short
    }

    /// Photos and videos go out on different accounts now.
    private func splitNow(_ s: Machine.Spot) -> Bool { kinds.count > 1 && current(s, ".photo") != current(s, ".video") }

    /// What 切换 changes, said once before it does.
    private func switchNote(_ s: Machine.Spot, _ a: RelayAccount) -> String {
        let to = Machine.title(a)
        let id = a.id ?? RelayAccount.main
        let from = s.accounts(key).filter { o in o.id != id && kinds.contains { current(s, $0) == (o.id ?? RelayAccount.main) } }
            .map(Machine.title)
        let stays = from.isEmpty ? "" : from.map { "「\($0)」" }.joined(separator: "、") + "仍登录在它的浏览器里，随时可以切回。"
        if splitNow(s) { return "交给它的\(label)图文和视频以后都用「\(to)」发。" + stays }
        if kinds.count > 1 { return "交给它的\(label)稿以后用「\(to)」发；也可以只让它发图文或视频。" + stays }
        return "交给它的\(label)稿以后用「\(to)」发。" + stays
    }

    /// The 发布机 posts `kinds` as `a` from now, for every phone; on a server of before, this phone only (the one leading).
    private func switchTo(_ s: Machine.Spot, _ a: RelayAccount, kinds: [String]) async {
        let id = a.id ?? RelayAccount.main
        note = nil
        guard s.keepsInUse else {
            var d = store.settings.defaultAccounts ?? [:]
            for k in kinds { d[key + k] = id == RelayAccount.main ? nil : id }
            store.settings.defaultAccounts = d.isEmpty ? nil : d
            return
        }
        guard let relay = s.relay else { note = RelayError.notConfigured.localizedDescription; return }
        switching = id
        defer { switching = nil }
        do {
            try await relay.use(key, account: id, kinds: kinds.map { String($0.dropFirst()) })
            await machine.refresh(force: true)
            if let now = machine.spot(publisher), kinds.contains(where: { current(now, $0) != id }) {
                note = "「\(s.name)」还没确认切换，请稍后刷新"
            }
        } catch {
            note = error.localizedDescription
        }
    }

    private func current(_ s: Machine.Spot, _ kind: String) -> String {
        let want = s.inUse(key + kind, defaults: store.settings.defaultAccounts)
        let list = s.accounts(key)
        return list.first(where: { $0.id == want })?.id ?? RelayAccount.main
    }

    /// What this account posts when photos and videos go out on different ones (图文在用, 视频在用), or 在用 beside 去登录 when
    /// the one in use is logged out.
    private func marks(_ s: Machine.Spot, _ a: RelayAccount) -> [String] {
        guard s.accounts(key).count > 1 else { return [] }
        if use(s, a) == .all { return a.state == .in ? [] : ["在用"] }
        var m: [String] = []
        if key != Platform.sph.rawValue, current(s, ".photo") == (a.id ?? RelayAccount.main) { m.append("图文在用") }
        if current(s, ".video") == (a.id ?? RelayAccount.main) { m.append("视频在用") }
        return m
    }
}

/// 去换号 on the 发布 sheet: one platform's accounts on every 发布机 that uses it, each 发布机 a group of its own.
struct PlatformPage: View {
    let key: String
    @ObservedObject private var machine = Machine.shared
    @State private var ask: AccountAsk?

    var body: some View {
        let spots = machine.spots.filter { $0.cannotRead == nil && $0.uses(key) }
        Form {
            if spots.isEmpty {
                Section {
                    Text("还没有发布机登录\(DeviceKind.accountLabel(key))。可在「设置 → 发布机」中点开一台发布机，添加这个平台。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }
            ForEach(spots) { s in
                PlatformAccountsSection(publisher: s.id, key: key, byMachine: true) { ask = $0 }
            }
        }
        .navigationTitle(DeviceKind.accountLabel(key))
        .navigationBarTitleDisplayMode(.inline)
        .accountAsk($ask)
        .task { await machine.refresh() }
    }
}

/// One account in a platform's group: avatar, nickname, number, what it posts by default; 去登录 when logged out.
struct AccountLine: View {
    enum Use { case all, switchable, none }
    let key: String
    /// The 发布机 it is on (`Machine.Spot.id`).
    let publisher: String
    let account: RelayAccount
    let online: Bool
    let marks: [String]
    let use: Use
    let switching: Bool
    /// A login going on there for this account.
    let waiting: String?
    let login: () -> Void
    let switchTo: () -> Void

    private var id: String { account.id ?? RelayAccount.main }

    var body: some View {
        NavigationLink { AccountDetailView(key: key, id: id, publisher: publisher) } label: {
            HStack(spacing: 12) {
                AccountAvatar(key: key, account: account, size: 36, publisher: publisher)
                VStack(alignment: .leading, spacing: 2) {
                    Text(account.state == .in ? Machine.title(account) : account.state == .out ? "未登录" : "查不到").lineLimit(1)
                    Text(switching ? "正在切换" : waiting ?? second).font(.footnote)
                        .foregroundStyle(waiting != nil || account.state == .out ? Color.orange : Color.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                if switching {
                    ProgressView()
                } else if account.state == .out || waiting != nil {
                    Button(waiting != nil ? "查看" : "去登录", action: login)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!online)
                        .accessibilityIdentifier("login-\(key)-\(id)")
                } else if use == .all {
                    Text("在用").foregroundStyle(.secondary).accessibilityIdentifier("in-use-\(key)-\(id)")
                } else if use == .switchable {
                    Button("切换", action: switchTo)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityIdentifier("switch-\(key)-\(id)")
                }
            }
        }
        .accessibilityIdentifier("account-\(key)-\(id)")
    }

    /// 小红书号 123 · 图文在用; why it could not be read.
    private var second: String {
        if account.state == .unknown { return account.why ?? "发布机没能读到这个账号" }
        // What it posts first, so a long number never cuts it off.
        var parts: [String] = marks
        if let n = account.shownNumber { parts.append(DeviceKind.numberLabel(key) + " " + n) }
        else if account.state == .out, let n = account.name, !n.isEmpty, n != "已登录（没读到昵称）" { parts.append(n) }
        if parts.isEmpty, let c = account.checked { parts.append(Machine.ago(c) + "确认") }
        return parts.isEmpty ? DeviceKind.accountLabel(key) : parts.joined(separator: " · ")
    }
}

/// A new account being logged in on the 发布机: what it waits for (等你扫码), in orange, as a row of the list.
struct NewLoginLine: View {
    let now: RelayLoginNow

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "plus").font(.body.weight(.medium)).foregroundStyle(.secondary)
                .frame(width: 36, height: 36).background(Color(.tertiarySystemFill), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text("正在登录新账号").foregroundStyle(Color.primary)
                Text(now.short).font(.footnote).foregroundStyle(.orange)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Color(.tertiaryLabel))
        }
        .accessibilityElement(children: .combine)
    }
}
