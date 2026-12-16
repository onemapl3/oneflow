import SwiftUI


/// A switch asked from this phone, followed until the 发布机 says how it ended.
@MainActor
final class DeviceSwitchFollower: ObservableObject {
    static let shared = DeviceSwitchFollower()

    struct Asked: Equatable {
        let publisher: String
        let id: String
        let name: String
        var state = "running"
        var message = "正在发送"
    }

    @Published private(set) var asked: Asked?
    private var task: Task<Void, Never>?

    /// The ask on this 发布机 and its account, if it is the one going on or the last one.
    func on(_ publisher: String, _ name: String) -> Asked? {
        guard let a = asked, a.publisher == publisher, a.name == name else { return nil }
        return a
    }

    var running: Bool { asked?.state == "running" }

    /// `publisher`: the 发布机's id and name (`DeviceTarget`).
    func start(_ publisher: DeviceTarget, relay: Relay, platform: String, account: RelaySaved) {
        guard !running else { return }
        let id = "sw-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
        asked = Asked(publisher: publisher.id, id: id, name: account.name)
        task?.cancel()
        task = Task { [weak self] in
            do {
                try await relay.switchAccount(platform, name: account.name, number: account.number, id: id)
            } catch {
                self?.end("failed", error.localizedDescription)
                return
            }
            self?.update("running", "已交给「\(publisher.name)」")
            await self?.follow(publisher, id: id)
        }
    }

    /// The 发布机's own words for it, until it is over (10 minutes there, a little more here).
    private func follow(_ publisher: DeviceTarget, id: String) async {
        let machine = Machine.shared
        let deadline = Date().addingTimeInterval(11 * 60)
        while Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            await machine.refresh(force: true)
            let w = machine.reading(of: publisher.id)
            if let s = w?.switching, s.id == id {
                if s.state == "running" { update("running", s.message ?? "正在切换") } else {
                    end(s.state, s.message ?? "")
                    return
                }
            }
        }
        if !Task.isCancelled { end("failed", "「\(publisher.name)」还没回报结果，过会儿刷新看看") }
    }

    private func update(_ state: String, _ message: String) {
        guard var a = asked else { return }
        a.state = state
        a.message = message
        asked = a
    }

    private func end(_ state: String, _ message: String) {
        update(state, message)
        // The new account in use shows on its own row; only a failure stays said on the row asked.
        if state == "done" { asked = nil }
    }
}

/// A device 发布机 as the switch needs it: which one (the paired 发布机's id; `current` for the one picked when it has no entry
/// of its own, the token built into the app) and its name.
struct DeviceTarget: Equatable {
    static let current = "current"
    let id: String
    let name: String
}

extension Machine {
    /// What a paired 发布机 (the one leading, or another) said last.
    func reading(of publisher: String) -> RelayWorker? {
        if publisher == DeviceTarget.current || PublisherBook.shared.current?.id == publisher { return reported }
        return others.first { $0.publisher.id == publisher }?.reading.reported
    }
}

/// The 小红书 accounts on a device 发布机, the one in use first, the others kept in its 切换账号 list with 切换.
struct DeviceAccountsSection: View {
    let key: String
    let publisher: DeviceTarget
    let worker: RelayWorker?
    let online: Bool
    let relay: () -> Relay?
    /// Its group's title on the 发布机's own page: the platform, with its mark. Nil (a platform's page): 「iPad」.
    var title: String? = nil
    @ObservedObject private var follower = DeviceSwitchFollower.shared
    @ObservedObject private var machine = Machine.shared
    @State private var confirming: RelaySaved?
    @State private var reading = false
    @State private var note: String?

    private var current: RelayAccount? {
        guard let a = worker?.accounts?[key], a.state == .in else { return nil }
        return a
    }

    /// The accounts kept besides the one in use.
    private var others: [RelaySaved] {
        guard let current else { return [] }
        return (current.saved ?? []).filter { !same($0, current) }
    }

    private func same(_ s: RelaySaved, _ a: RelayAccount) -> Bool {
        if let n = s.number, let m = a.number { return n == m }
        return s.name == a.name
    }

    var body: some View {
        if let current {
            Section {
                row(name: Machine.title(current), second: current.shownNumber.map { DeviceKind.numberLabel(key) + " " + $0 } ?? "") {
                    Text("在用").foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("device-account-current")
                ForEach(others, id: \.self) { s in savedRow(s) }
                if current.saved == nil {
                    Button { Task { await readSaved() } } label: {
                        HStack {
                            Text(reading ? "正在读取…" : "读取存着的账号")
                            if reading { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(reading || follower.running || !online || relay() == nil)
                    .accessibilityIdentifier("device-accounts-read-saved")
                }
            } header: {
                HStack(spacing: 6) {
                    if let title {
                        PlatformMark(key: key, size: PlatformMark.chip)
                        Text(title)
                    } else {
                        // A platform's page (去换号): one group per 发布机, named as the Mac's beside it.
                        Text("「\(publisher.name)」")
                    }
                }
            } footer: {
                Text(footer)
            }
            .confirmationDialog(confirming.map { "让「\(publisher.name)」切到「\($0.name)」？" } ?? "",
                                isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                                titleVisibility: .visible, presenting: confirming) { s in
                Button("切换") {
                    if let r = relay() { follower.start(publisher, relay: r, platform: key, account: s) }
                }
                Button("取消", role: .cancel) {}
            } message: { s in
                Text("交给它的小红书稿以后用「\(s.name)」发。「\(Machine.title(current))」留在它的小红书里，随时切回。")
            }
        }
    }

    private var footer: String {
        if let note { return note }
        if !online { return "「\(publisher.name)」现在不在线，这是它上次读到的账号。" }
        if follower.running, follower.asked?.publisher == publisher.id { return "切完它会重新读一遍账号，对上了「在用」才挪过去。" }
        if current?.saved == nil {
            return "读取时，「\(publisher.name)」会打开小红书的「切换账号」页查看，不会切换；有稿件在发布时，发完再读取。"
        }
        if others.isEmpty { return "「\(publisher.name)」的小红书里只存了这一个账号。" }
        return "由「\(publisher.name)」自己在小红书里切换；不发布，不删东西。"
    }

    private func lastFailed(_ s: RelaySaved) -> DeviceSwitchFollower.Asked? {
        guard let w = worker?.switching, w.state == "failed", w.name == s.name,
              let at = w.updated, Date().timeIntervalSince(at) < 1800 else { return nil }
        return DeviceSwitchFollower.Asked(publisher: publisher.id, id: w.id, name: w.name, state: "failed", message: w.message ?? "")
    }

    @ViewBuilder private func savedRow(_ s: RelaySaved) -> some View {
        let asked = follower.on(publisher.id, s.name) ?? lastFailed(s)
        let busy = asked?.state == "running"
        row(name: s.name, second: asked.map { a in
                a.state == "running" ? "正在切换 · " + a.message : a.message.hasPrefix("已作废") ? a.message : "没切成：" + a.message
            } ?? "存在它的小红书里",
            warn: asked?.state == "failed") {
            if busy {
                ProgressView().accessibilityIdentifier("device-switch-progress")
            } else {
                Button("切换") { confirming = s }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(follower.running || !online || relay() == nil)
                    .accessibilityIdentifier("device-switch-\(s.name)")
            }
        }
        .accessibilityIdentifier("device-account-saved")
    }

    private func row<Trailing: View>(name: String, second: String, warn: Bool = false,
                                     @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 12) {
            InitialAvatar(name: name, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).lineLimit(1)
                if !second.isEmpty {
                    Text(second).font(.footnote).foregroundStyle(warn ? Color.orange : Color.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            trailing()
        }
        .accessibilityElement(children: .contain)
    }

    /// 读取存着的账号: the 发布机 reads its accounts again with the 切换账号 list, followed until it has.
    private func readSaved() async {
        guard let r = relay() else { return }
        reading = true
        note = nil
        defer { reading = false }
        let before = worker?.loginsChecked
        do { try await r.checkLogins(saved: true) } catch {
            note = error.localizedDescription
            return
        }
        for _ in 0..<40 {
            try? await Task.sleep(for: .seconds(3))
            await machine.refresh(force: true)
            if let now = machine.reading(of: publisher.id)?.loginsChecked, now != before { return }
        }
        note = "「\(publisher.name)」还没回报结果，请稍后再读取。"
    }
}

/// A round mark with the account's first character, for accounts whose avatar is not read (the 切换账号 list).
struct InitialAvatar: View {
    let name: String
    let size: CGFloat

    var body: some View {
        Text(String(name.prefix(1)))
            .font(.system(size: size * 0.42, weight: .medium))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(Circle().fill(Color.secondary.opacity(0.55)))
            .accessibilityHidden(true)
    }
}
