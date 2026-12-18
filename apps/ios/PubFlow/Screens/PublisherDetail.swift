import SwiftUI


/// One paired 发布机 in 设置: its device icon, its name, whether it is there and how it is reached (and a platform used there
/// that is logged out now).
struct PublisherSpotRow: View {
    let spot: Machine.Spot

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: spot.symbol).font(.title3).foregroundStyle(.secondary).frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(spot.name).foregroundStyle(.primary)
                Text(spot.listLine.text).font(.subheadline).foregroundStyle(spot.listLine.color).lineLimit(2)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// One 发布机 in full.
struct PublisherPage: View {
    /// `Machine.Spot.id`.
    let id: String
    @ObservedObject private var machine = Machine.shared
    @ObservedObject private var book = PublisherBook.shared
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var router: Router
    @Environment(\.dismiss) private var dismiss
    @State private var ask: AccountAsk?
    @State private var addingPlatform = false
    /// What 检查账号 could not do (or that it waits for the post in hand).
    @State private var note: String?
    @State private var confirmRemove = false
    /// What is going out through it, read when 移除 is pressed (not on every redraw of the page).
    @State private var waiting: [(pid: UUID, post: UUID, record: PubRecord)] = []
    @State private var removing = false
    @State private var outcome: Outcome?

    struct Outcome {
        let title: String
        let message: String
    }

    private var spot: Machine.Spot? { machine.spot(id) }

    var body: some View {
        Form {
            if let s = spot {
                content(s)
            } else {
                Section { Text("这台发布机已从\(Dev.this)移除。").foregroundStyle(.secondary) }
            }
        }
        .navigationTitle(spot?.name ?? "发布机")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let s = spot, s.cannotRead == nil {
                ToolbarItem(placement: .primaryAction) {
                    if s.checking {
                        ProgressView()
                    } else {
                        Button("检查账号") {
                            note = s.busy ? "「\(s.name)」正在发布，发完这一单后检查" : nil
                            Task { note = await machine.checkLogins(of: id) }
                        }
                        .disabled(!s.online)
                        .accessibilityIdentifier("logins-recheck")
                    }
                }
            }
        }
        .accountAsk($ask)
        .navigationDestination(isPresented: $addingPlatform) { AddPlatformPage(id: id) }
        .refreshable { await machine.refresh(force: true) }
        .task {
            await machine.refresh(force: true)
            guard let s = spot, s.online, !s.busy, !s.checking,
                  s.reported?.accounts == nil || (s.loginsChecked.map { Date().timeIntervalSince($0) > 600 } ?? true) else { return }
            note = await machine.checkLogins(of: id)
        }
        .confirmationDialog("移除「\(spot?.name ?? "发布机")」？", isPresented: $confirmRemove, titleVisibility: .visible) {
            if waiting.isEmpty {
                Button("移除", role: .destructive) { Task { await remove(takeBack: false) } }
            } else {
                Button("先撤回再移除", role: .destructive) { Task { await remove(takeBack: true) } }
                Button("只移除") { Task { await remove(takeBack: false) } }
            }
        } message: {
            Text(waiting.isEmpty ? "\(Dev.this)不能再交稿给它，发布记录留着。"
                 : "还有 \(waiting.count) 个发布任务在排队或定时。只移除的话，它们照样会发，\(Dev.this)看不到进度。")
        }
        .alert(outcome?.title ?? "", isPresented: Binding(get: { outcome != nil }, set: { if !$0 { outcome = nil } })) {
            Button("好", role: .cancel) { if spot == nil { dismiss() } }
        } message: {
            Text(outcome?.message ?? "")
        }
    }

    @ViewBuilder private func content(_ s: Machine.Spot) -> some View {
        Section {
            VStack(spacing: 8) {
                Image(systemName: s.symbol).font(.system(size: 40)).foregroundStyle(.secondary)
                Text(s.name).font(.title3.weight(.semibold))
                Text(s.line.text).foregroundStyle(s.line.color).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("publisher-detail-head")
        }
        if let why = stuckText(s) {
            Section {
                Text(why).foregroundStyle(s.line.color).accessibilityIdentifier("publisher-detail-stuck")
                if s.status == .invalid {
                    Button("重新配对") { router.pairing = PairStart(again: true) }
                        .accessibilityIdentifier("pair-again")
                }
            } header: {
                Text("卡在哪")
            }
        }
        if (s.reported?.instances ?? 0) > 1 {
            Section {
                Label("有多台 Mac 在用同一个发布机身份，只留一台在跑", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
            }
        }
        platforms(s)
        connection(s)
        if let p = s.publisher {
            Section {
                LabeledContent("这台设备的名字", value: p.deviceName)
                LabeledContent("配对时间", value: Machine.when(p.paired))
            }
        }
        Section {
            Button(removing ? "正在移除…" : "移除发布机", role: .destructive) {
                waiting = waitingFor(s)
                confirmRemove = true
            }
            .disabled(removing)
            .accessibilityIdentifier("publisher-remove")
        } footer: {
            // This Mac's own (official space): not 「这台 Mac不能再向「这台 Mac」提交稿件」.
            Text(s.name == Dev.this ? "移除后，不能再向\(Dev.this)提交稿件，发布记录保留。"
                                    : "移除后，\(Dev.this)不能再向「\(s.name)」提交稿件，发布记录保留。")
        }
    }

    @ViewBuilder private func platforms(_ s: Machine.Spot) -> some View {
        if let why = s.cannotRead {
            Section {
                Text(why).font(.subheadline).foregroundStyle(.secondary).accessibilityIdentifier("accounts-cannot-read")
            } header: {
                Text("平台账号")
            }
        } else {
            let used = s.used
            ForEach(used, id: \.self) { k in
                PlatformAccountsSection(publisher: s.id, key: k) { ask = $0 }
            }
            // Nothing more to add there (an iPad's two apps): no group left with only its footnote.
            if used.isEmpty || !s.unused.isEmpty || note != nil || s.checking {
                Section {
                    if used.isEmpty {
                        Text(s.checking ? "正在检查它登录的平台…" : "还没有登录任何平台。").foregroundStyle(.secondary)
                    }
                    if !s.unused.isEmpty {
                        // A page of its own, each platform with its icon (as 设置 → 邮件 → 添加账户), not a menu of names.
                        Button { addingPlatform = true } label: { Label("添加平台", systemImage: "plus") }
                            .disabled(!s.online)
                            .accessibilityIdentifier("platform-add")
                    }
                } header: {
                    if used.isEmpty { Text("平台账号") }
                } footer: {
                    Text(note.map { $0 + "。" } ?? (s.checking ? "正在等「\(s.name)」检查账号并回报结果…" : s.whereLoggedIn))
                        .accessibilityIdentifier("logins-note")
                }
            }
        }
    }

    @ViewBuilder private func connection(_ s: Machine.Spot) -> some View {
        Section {
            LabeledContent("最后在线", value: s.reported?.lastSeen.map { Machine.when($0) } ?? "未知")
            LabeledContent("最后一次领稿", value: lastClaimText(s))
                .accessibilityIdentifier("publisher-detail-claim")
            LabeledContent("连接方式", value: wayText(s))
                .accessibilityIdentifier("publisher-detail-way")
            if showsServer(s), let p = s.publisher {
                LabeledContent(OfficialRelay.isOfficial(p.relay) ? "OneFlow 官方服务器" : "自建服务器", value: serverText(p, s))
                    .accessibilityIdentifier("publisher-detail-server")
            }
        } header: {
            Text("连接")
        } footer: {
            Text("「最后一次领稿」是发布机最近一次取走稿件的时间。")
        }
    }

    /// Where it stops and what to do, in full (the row says it in a few words).
    private func stuckText(_ s: Machine.Spot) -> String? {
        switch s.status {
        case .unreachable: return s.reading.problem.map { $0.message(name: s.name, offWiFi: s.publisher?.onLAN ?? false) }
        case .invalid:
            return s.reading.untrusted ? Machine.untrustedNote
                : "这台手机与「\(s.name)」的配对已在发布机上撤销，或设备已更换。已提交的稿件照常发布；新稿件需重新配对后才能提交。"
        default: return nil
        }
    }

    private func lastClaimText(_ s: Machine.Spot) -> String {
        if let d = s.reported?.lastClaim { return Machine.when(d) }
        return s.reported == nil ? "未知" : "尚无记录"
    }

    /// Which way this phone reaches it now: on the same Wi-Fi directly, else the way chosen in 设置 → 传送方式.
    private func wayText(_ s: Machine.Spot) -> String {
        if let w = s.reading.way { return w.short }
        if let p = s.reading.problem { return "未连接（" + p.short + "）" }
        return s.status == .connecting ? "正在连接…" : "未连接"
    }

    /// An iPad (or iPhone) 发布机 can also be reached through a 自建服务器 when this phone is elsewhere.
    private func showsServer(_ s: Machine.Spot) -> Bool {
        guard let p = s.publisher else { return false }
        return p.onLAN && (book.twin(of: p) != nil || s.reported?.relay == true || ["ipad", "iphone"].contains(p.kind ?? ""))
    }

    private func serverText(_ p: PairedPublisher, _ s: Machine.Spot) -> String {
        if let t = book.twin(of: p) { return "已配对（\(RelayAddress.label(t.relay))）" }
        if s.reported?.relay == true { return "可用，连接同一 Wi-Fi 网络后自动配对" }
        return "未设置"
    }

    /// The posts going out through it.
    private func waitingFor(_ s: Machine.Spot) -> [(pid: UUID, post: UUID, record: PubRecord)] {
        let id = s.publisher?.id
        return store.activeRecords.filter { Relay.for($0.record)?.cfg.publisher == id && Relay.for($0.record) != nil }
    }

    private func remove(takeBack: Bool) async {
        guard let s = spot else { return }
        removing = true
        defer { removing = false }
        var taken = 0, started = 0, unreached = 0
        if takeBack {
            for (pid, post, rec) in waiting {
                guard let r = Relay.for(rec) else { continue }
                do {
                    try await r.cancel(job: rec.id)
                    store.setRecord(StatusSync.giveUp(rec, "已撤回"), post: post, pid: pid)
                    taken += 1
                } catch RelayError.http(409, let why) where why.contains("finished") {
                    // Over already (gone out, or given up as not sent): nothing to take back; its record catches up.
                    if let next = await StatusSync.refresh(rec) { store.setRecord(next, post: post, pid: pid) }
                } catch RelayError.http(409, _) {
                    started += 1
                } catch RelayError.http(404, _) {
                    store.setRecord(StatusSync.giveUp(rec, "发布机未找到该任务，已取消等待"), post: post, pid: pid)
                } catch {
                    unreached += 1
                }
            }
            if unreached > 0 {
                outcome = Outcome(title: "没能撤回", message: (taken > 0 ? "撤回了 \(taken) 个；" : "")
                    + "另有 \(unreached) 个因无法连接发布机而未撤回，发布机也未移除。请在恢复连接后重试；如仍要移除，请选择「只移除」，未撤回的将照常发布。")
                return
            }
        }
        // The relay to take this phone off, read before its token is forgotten here.
        let target = s.publisher
        let relay = target.map(Relay.paired) ?? Relay.shared
        var leftOnMac = false
        if let p = target {
            guard book.remove(p.id) else {
                outcome = Outcome(title: "没能移除", message: "\(Dev.this)没能存下改动，请重试。")
                return
            }
            if let relay {
                do {
                    try await relay.leave()
                } catch RelayError.revoked {
                    // Revoked on the Mac already.
                } catch {
                    leftOnMac = true
                }
            } else {
                // Its token is not on this phone (a new phone): the Mac still lists the old one.
                leftOnMac = true
            }
        } else {
            guard book.dropBuiltIn() else {
                outcome = Outcome(title: "没能移除", message: "\(Dev.this)没能存下改动，请重试。")
                return
            }
        }
        UsedPlatforms.forget(s.id)
        // The one leading gone, the next in the list leads (or none): what was heard of it is forgotten.
        if s.lead { machine.reset() }
        await machine.refresh(force: true)
        var said: [String] = []
        if takeBack { said.append("撤回了 \(taken) 个发布任务") }
        if started > 0 { said.append("\(started) 个已经开始发，会照常发出") }
        if leftOnMac { said.append("无法连接发布机，发布机上仍保留\(Dev.this)的配对，请在发布机上撤销") }
        if started > 0 || leftOnMac {
            outcome = Outcome(title: "已从\(Dev.this)移除", message: said.joined(separator: "；") + "。")
        } else {
            dismiss()
        }
    }
}

/// 添加平台 on a 发布机's page: the platforms it could also log into, each with its own icon. One tapped starts its login
/// there; once it is in (or logging in, the sheet closed), back to the 发布机's page, where it has its group now.
private struct AddPlatformPage: View {
    let id: String
    @ObservedObject private var machine = Machine.shared
    @Environment(\.dismiss) private var dismiss
    @State private var ask: AccountAsk?
    @State private var chosen: String?

    var body: some View {
        let s = machine.spot(id)
        Form {
            Section {
                ForEach(s?.unused ?? [], id: \.self) { k in
                    Button {
                        chosen = k
                        ask = .login(LoginTarget(platform: k, publisher: id))
                    } label: {
                        HStack(spacing: 12) {
                            PlatformMark(key: k)
                            Text(DeviceKind.accountLabel(k)).foregroundStyle(Color.primary)
                        }
                    }
                    .disabled(s?.online != true)
                    .accessibilityIdentifier("platform-add-\(k)")
                }
            } footer: {
                if let s { Text(s.whereLoggedIn) }
            }
        }
        .navigationTitle("添加平台")
        .navigationBarTitleDisplayMode(.inline)
        .accountAsk($ask)
        .onChange(of: ask == nil) { _, closed in
            guard closed, let k = chosen else { return }
            Task {
                await machine.refresh(force: true)
                if machine.spot(id)?.uses(k) == true { dismiss() }
            }
        }
    }
}

extension Machine {
    /// How the 发布机 leading is reached now, in words (`Machine.way`, the way chosen in 设置 when it is not on this Wi-Fi):
    /// "同一 Wi-Fi 网络", "自建服务器", "iCloud 同步"; when the chosen way does not work, why.
    var reachedVia: String? {
        switch way {
        case .lan?: return "同一 Wi-Fi 网络"
        case .server?: return Way.serverName
        case .icloud?: return "iCloud 同步"
        case nil: return problem.map { _ in "连不上（见下方说明）" }
        }
    }
}
