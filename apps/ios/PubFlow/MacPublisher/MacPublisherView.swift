#if targetEnvironment(macCatalyst)
import SwiftUI

/// Settings → 这台 Mac 当发布机: on or off, what it is doing, and its accounts by platform, each added with a login already
/// on this Mac first and a code only when there is none (X: a window on this Mac).
struct MacPublisherRow: View {
    @ObservedObject private var worker = MacWorker.shared

    var body: some View {
        LabeledContent {
            Text(worker.running ? (worker.line.isEmpty ? "已开启" : worker.line) : "未开启").lineLimit(1)
        } label: {
            Label("这台 Mac 当发布机", systemImage: "desktopcomputer")
        }
    }
}

struct MacPublisherView: View {
    @ObservedObject private var worker = MacWorker.shared
    @ObservedObject private var accounts = WebAccounts.shared
    @ObservedObject private var cloud = CloudSync.shared
    @State private var adding: WebSite?
    @State private var removing: WebAccount?
    @State private var checking = false

    var body: some View {
        Form {
            Section {
                BrandToggle("当发布机", isOn: Binding(get: { worker.running }, set: { worker.setOn($0) }))
                    .disabled(!worker.hasToken && !worker.running)
                    .accessibilityIdentifier("mac-publisher-on")
                LabeledContent("模型", value: MacBrain.source ?? "未登录")
            } footer: {
                if let p = worker.problem { Text(p).foregroundStyle(.red) }
                else if let missing = AgentBrowser.missing { Text(missing) }
                else if worker.running { Text(worker.line) }
                else { Text("开启后，手机交来的稿由这台 Mac 用下面的账号在网页上发出。") }
            }
            receiving
            ForEach(WebSite.allCases, id: \.self) { site in
                Section {
                    ForEach(accounts.accounts(site)) { a in
                        MacAccountLine(account: a, identity: accounts.identity(a))
                            .contextMenu {
                                Button("移除账号", systemImage: "minus.circle", role: .destructive) { removing = a }
                            }
                    }
                    Button { adding = site } label: { Label("添加账号", systemImage: "plus") }
                        .accessibilityIdentifier("mac-add-\(site.rawValue)")
                } header: {
                    HStack(spacing: 8) {
                        PlatformMark(key: site.rawValue, size: PlatformMark.chip)
                        Text(site.name)
                    }
                }
            }
            Section {
                Button(checking ? "正在检查…" : "检查账号") {
                    checking = true
                    Task { await worker.checkLogins(); checking = false }
                }
                .disabled(checking || accounts.confirmed.isEmpty)
            }
        }
        .navigationTitle("这台 Mac 当发布机")
        .sheet(item: $adding) { site in MacAddAccountSheet(site: site) }
        .confirmationDialog("移除这个账号？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible, presenting: removing) { a in
            Button("移除「\(a.label)」", role: .destructive) { accounts.forget(a, removeProfile: true) }
        } message: { _ in
            Text("只从 OneFlow 移除，不会退出平台上的登录。")
        }
    }

    @ViewBuilder private var receiving: some View {
        Section {
            if !worker.running {
                Text("开启后从自建服务器接收").foregroundStyle(.secondary)
                    .accessibilityIdentifier("mac-publisher-listening-off")
            } else {
                Text(cloud.listening ? cloud.listeningLine(server: serverLine) : serverLine)
                    .accessibilityIdentifier("mac-publisher-listening")
            }
        } header: {
            Text("接收途径")
        } footer: {
            if worker.running {
                Text(cloud.listening ? "手机经自建服务器交来的发布稿由本机直接领取；经 iCloud 交来的先转到自建服务器，同一条稿只发一次。"
                                     : "手机经自建服务器交来的发布稿由本机直接领取。")
            }
        }
    }

    private var serverLine: String {
        if worker.problem != nil { return "自建服务器未连接" }
        return worker.lastSeen == nil ? "正在连接自建服务器" : "自建服务器已连接"
    }
}

extension WebSite: Identifiable { var id: String { rawValue } }

private struct MacAccountLine: View {
    let account: WebAccount
    let identity: WebIdentity?

    var body: some View {
        HStack(spacing: 10) {
            MacAvatar(photo: identity?.photo, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(identity?.name ?? account.label)
                if let n = identity?.number ?? account.number { Text(n).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            Text(state).font(.subheadline).foregroundStyle(identity?.state == "out" ? Color.red : .secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var state: String {
        switch identity?.state {
        case "in": return "已登录"
        case "out": return "未登录"
        default: return identity?.why ?? "等待检查"
        }
    }
}

private struct MacAvatar: View {
    let photo: String?
    let size: CGFloat

    var body: some View {
        Group {
            if let p = photo, let d = Data(base64Encoded: p), let i = UIImage(data: d) {
                Image(uiImage: i).resizable().scaledToFill()
            } else {
                Image(systemName: "person.crop.circle").resizable().foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

struct MacAddAccountSheet: View {
    let site: WebSite
    @Environment(\.dismiss) private var dismiss
    @State private var phase: Phase = .looking
    @State private var found: [FoundLogin] = []
    @State private var using: String?
    @State private var login: Task<Void, Never>?
    /// A login whose browser asks the Keychain first: said before the system window comes up.
    @State private var asking: FoundLogin?

    enum Phase: Equatable { case looking, found, login, done(String), failed(String) }
    @State private var step: WebLogin.Step?

    var body: some View {
        NavigationStack {
            Form { content }
                .navigationTitle("添加\(site.name)账号")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(isDone ? "完成" : "取消") { login?.cancel(); dismiss() }
                            .accessibilityIdentifier("mac-login-close")
                    }
                }
        }
        .task { await look() }
        .onDisappear { login?.cancel(); LocalLogins.discardProbes() }
        .alert("需要授权读取登录", isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), presenting: asking) { f in
            Button("继续") { use(f) }
            Button("取消", role: .cancel) {}
        } message: { f in
            Text("这份登录保存在「\(f.source)」中，macOS 将弹出钥匙串窗口。请输入这台 Mac 的登录密码并选择「始终允许」，之后不再询问。")
        }
    }

    private func isLocked(_ f: FoundLogin) -> Bool {
        if case .imported(_, true, _) = f.origin { return true } else { return false }
    }

    private var isDone: Bool { if case .done = phase { return true } else { return false } }

    @ViewBuilder private var content: some View {
        switch phase {
        case .looking:
            Section {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("正在查找这台 Mac 上已登录的\(site.name)账号…").foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("mac-login-looking")
            }
        case .found:
            Section {
                ForEach(found) { f in
                    HStack(spacing: 10) {
                        MacAvatar(photo: f.photo, size: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(f.name ?? f.number ?? (isLocked(f) ? "授权后读取账号" : site.name))
                            Text(f.source).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(using == f.id ? "正在使用…" : "使用") {
                            if isLocked(f) { asking = f } else { use(f) }
                        }
                            .disabled(using != nil)
                            .accessibilityIdentifier("mac-login-use")
                    }
                }
            } header: {
                Text("这台 Mac 上已登录")
            } footer: {
                Text("直接使用这份登录，不用重新扫码。")
            }
            Section {
                Button(site == .x ? "在窗口中登录其他账号" : "扫码登录其他账号") { startLogin() }
                    .disabled(using != nil)
                    .accessibilityIdentifier("mac-login-other")
            }
        case .login:
            loginContent
        case .done(let name):
            Section {
                Label("已添加「\(name)」", systemImage: "checkmark.circle.fill").foregroundStyle(PF.ok)
                    .accessibilityIdentifier("mac-login-done")
            }
        case .failed(let message):
            Section {
                Label(message, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
                    .accessibilityIdentifier("mac-login-failed")
                Button("重新开始") { Task { await look() } }
            }
        }
    }

    @ViewBuilder private var loginContent: some View {
        switch step {
        case .qr(let png):
            Section {
                VStack(spacing: 12) {
                    if let i = UIImage(data: png) {
                        Image(uiImage: i).interpolation(.none).resizable().scaledToFit().frame(width: 240, height: 240)
                            .accessibilityLabel("登录二维码")
                    }
                    Text("请用\(site.scanApp ?? site.name) App 扫描二维码登录。")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .accessibilityIdentifier("mac-login-qr")
            } footer: {
                Text("二维码与登录页同步刷新。")
            }
        case .confirm(let m):
            Section { Label(m, systemImage: "iphone").accessibilityIdentifier("mac-login-confirm") }
        case .device(let m):
            Section {
                VStack(spacing: 12) {
                    Image(systemName: "macwindow").font(.system(size: 44)).foregroundStyle(.secondary)
                    Text(m).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    ProgressView()
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .accessibilityIdentifier("mac-login-window")
            }
        default:
            Section {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(stepText).foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("mac-login-starting")
            }
        }
    }

    private var stepText: String {
        if case .starting(let m) = step { return m }
        return "正在打开\(site.name)登录页…"
    }

    private func look() async {
        phase = .looking
        using = nil
        LocalLogins.discardProbes()
        found = await LocalLogins.scan(site, known: WebAccounts.shared.rows)
        if found.isEmpty { startLogin() } else { phase = .found }
    }

    private func use(_ f: FoundLogin) {
        using = f.id
        Task {
            let r = await WebLogin.use(f)
            using = nil
            switch r {
            case .done(let a): phase = .done(a.label); Task { await MacWorker.shared.heartbeat() }
            case .failed(let m): phase = .failed(m)
            default: break
            }
        }
    }

    private func startLogin() {
        LocalLogins.discardProbes()
        phase = .login
        step = nil
        let row = WebAccounts.shared.begin(site)
        login = Task {
            await WebLogin.run(row) { s in
                step = s
                switch s {
                case .done(let a): phase = .done(a.label); Task { await MacWorker.shared.heartbeat() }
                case .failed(let m): phase = .failed(m)
                default: break
                }
            }
        }
    }
}
#endif
