import Photos
import SwiftUI


/// The account's avatar as the 发布机 read it, or a quiet placeholder.
struct AccountAvatar: View {
    let key: String
    let account: RelayAccount?
    let size: CGFloat
    /// The 发布机 it is on (`Machine.Spot.id`); nil for the one leading.
    var publisher: String? = nil
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: account?.state == .in ? "person.crop.circle.fill" : "person.crop.circle")
                    .resizable()
                    .scaledToFit()
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
        .task(id: "\(key)|\(account?.id ?? "")|\(account?.checked?.timeIntervalSince1970 ?? 0)|\(account?.avatar ?? false)") {
            guard account?.state == .in, account?.avatar == true, let relay = Machine.shared.spot(publisher)?.relay,
                  let d = try? await relay.avatar(key, account: account?.id), let i = UIImage(data: d) else {
                if account?.avatar != true { image = nil }
                return
            }
            image = i
        }
    }
}

struct AccountDetailView: View {
    let key: String
    let id: String
    /// The 发布机 it is on (`Machine.Spot.id`).
    var publisher: String? = nil
    @ObservedObject private var machine = Machine.shared
    @Environment(\.dismiss) private var dismiss
    @State private var note: String?
    @State private var relogin = false
    @State private var askRemove = false
    @State private var removing = false
    /// Posts still waiting to go out on it (the 发布机 said so when asked to remove it): removed anyway only when said again.
    @State private var waitingNote: String?

    private var spot: Machine.Spot { machine.spot(publisher) ?? machine.here }
    private var account: RelayAccount? { spot.accounts(key).first { ($0.id ?? RelayAccount.main) == id } }

    var body: some View {
        let a = account
        let s = spot
        Form {
            Section {
                VStack(spacing: 10) {
                    AccountAvatar(key: key, account: a, size: 76, publisher: publisher)
                    Text(a?.state == .in ? (a.map(Machine.title) ?? "已登录") : a?.state == .out ? "未登录" : a == nil ? "已移除" : "查不到")
                        .font(.title3.weight(.semibold))
                    Text(DeviceKind.accountLabel(key)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("account-detail")
            }
            Section {
                LabeledContent(DeviceKind.numberLabel(key), value: a?.shownNumber ?? "未读取到")
                LabeledContent("所在发布机", value: s.name)
                LabeledContent("上次检查", value: (a?.checked ?? s.loginsChecked).map { Machine.when($0) } ?? "未知")
            } footer: {
                Text("账号信息由「\(s.name)」读取，只读，不会修改任何账号设置。")
            }
            Section {
                Button {
                    note = nil
                    Task { note = await machine.checkLogins(of: s.id) }
                } label: {
                    HStack {
                        Text(s.checking ? "正在检查…" : "检查账号")
                        if s.checking { Spacer(); ProgressView() }
                    }
                }
                .disabled(s.checking || !s.online)
                .accessibilityIdentifier("account-recheck")
                // Logging in again in this account's own browser profile on a Mac (an iPad's is done in its app).
                if !s.can.contains(PublisherCan.moments) {
                    Button("重新登录") { relogin = true }
                        .disabled(!s.online || a == nil)
                        .accessibilityIdentifier("account-relogin")
                }
            } footer: {
                if let note { Text(note + "。") }
            }
            if id != RelayAccount.main, a != nil {
                Section {
                    Button(removing ? "正在移除…" : "移除账号", role: .destructive) { askRemove = true }
                        .disabled(removing || !s.online)
                        .accessibilityIdentifier("account-remove")
                } footer: {
                    Text("移除后，「\(s.name)」会删除这个账号的浏览器资料，需要时可重新添加。")
                }
            }
        }
        .navigationTitle(DeviceKind.accountLabel(key) + "账号")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $relogin) { LoginSheet(platform: key, account: id, publisher: publisher) }
        .confirmationDialog("移除「\(a.map(Machine.title) ?? "这个账号")」？", isPresented: $askRemove, titleVisibility: .visible) {
            Button("移除", role: .destructive) { Task { await remove(force: false) } }
            Button("取消", role: .cancel) {}
        }
        .alert("还有稿件要用这个账号发布", isPresented: Binding(get: { waitingNote != nil }, set: { if !$0 { waitingNote = nil } })) {
            Button("仍然移除", role: .destructive) { Task { await remove(force: true) } }
            Button("取消", role: .cancel) {}
        } message: {
            Text(waitingNote ?? "")
        }
    }

    private func remove(force: Bool) async {
        guard let relay = spot.lead ? Relay.shared : spot.relay else { note = RelayError.notConfigured.localizedDescription; return }
        removing = true
        defer { removing = false }
        do {
            try await relay.removeAccount(key, id, force: force)
            await machine.refresh(force: true)
            dismiss()
        } catch RelayError.http(409, _) {
            waitingNote = "有排队或定时的稿件指定了这个账号。移除后，这些稿件不会发出。"
        } catch {
            note = error.localizedDescription
        }
    }
}

struct LoginTarget: Identifiable, Equatable {
    let platform: String
    var account: String? = nil
    /// The 发布机 logged in on (`Machine.Spot.id`); nil for the one leading.
    var publisher: String? = nil
    var id: String { platform + "|" + (account ?? "") + "|" + (publisher ?? "") }
}

struct LoginSheet: View {
    let platform: String
    /// The account logged into (`LoginTarget.account`).
    var account: String? = nil
    /// The 发布机 logged in on (`LoginTarget.publisher`).
    var publisher: String? = nil
    @ObservedObject private var machine = Machine.shared
    /// The 发布机 it is on, as it is now.
    private var on: Machine.Spot { machine.spot(publisher) ?? machine.here }
    @Environment(\.dismiss) private var dismiss
    @State private var loginID: String?
    @State private var login: RelayLogin?
    @State private var problem: String?
    @State private var qr: UIImage?
    @State private var qrStamp: Date?
    @State private var phone = ""
    @State private var code = ""
    @State private var askPhone = false
    @State private var sending = false
    @State private var savedQR = false
    @State private var step: String?
    /// Since when the 中转站 has not answered while following the login; said under it after a while, retried meanwhile.
    @State private var silentSince: Date?
    @State private var silent = false

    private var label: String { DeviceKind.accountLabel(platform) }
    private var onDevice: Bool { on.isDevice }
    /// 微信 on a Mac is logged in on the Mac itself (WeChat for Mac, scanned with the phone's WeChat): said, not started from here.
    private var onMacWeChat: Bool { platform == Platform.mo.rawValue && !onDevice }
    private var byWeChat: Bool { [Platform.sph.rawValue, "wx"].contains(platform) }

    var body: some View {
        NavigationStack {
            Form {
                content
            }
            .navigationTitle(account == "new" ? "添加\(label)账号" : "登录\(label)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    // Closed while it goes on, the login is not called off: the platform page says what it waits for.
                    Button(login?.state == "done" ? "完成" : "关闭") { dismiss() }
                        .accessibilityIdentifier("login-close")
                }
            }
        }
        .task { await begin() }
    }

    @ViewBuilder private var content: some View {
        if onMacWeChat {
            Section {
                VStack(spacing: 12) {
                    Image(systemName: on.symbol).font(.system(size: 44)).foregroundStyle(.secondary)
                    Text("请在「\(on.name)」上登录微信").font(.headline)
                    Text(Machine.howToLogIn(platform, on: on.name) + "登好后回到「\(on.name)」的页面点「检查账号」，朋友圈就由它自动发布。")
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("login-wechat-on-mac")
            } footer: {
                Text("电脑版微信同一个号只能登录一台电脑，登录后别的电脑上的微信会下线。")
            }
        } else if let problem {
            Section {
                Label(problem, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
                    .accessibilityIdentifier("login-problem")
                Button("重试") { Task { await begin() } }
            } footer: {
                if let step { Text("停在：\(step)") }
            }
        } else if askPhone {
            Section {
                TextField("手机号", text: $phone)
                    .keyboardType(.phonePad)
                    .textContentType(.telephoneNumber)
                    .accessibilityIdentifier("login-phone")
                Button(sending ? "正在发送…" : "获取验证码") { Task { await begin(phone: phone) } }
                    .disabled(phone.filter(\.isNumber).count < 11 || sending)
            } footer: {
                Text("「\(on.name)」将在\(label)登录页中填入手机号并获取验证码，验证码发送到你的手机。")
            }
        } else {
            switch login?.state {
            case "qr":
                Section {
                    VStack(spacing: 12) {
                        if let qr {
                            Image(uiImage: qr).interpolation(.none).resizable().scaledToFit().frame(width: 240, height: 240)
                                .accessibilityLabel("登录二维码")
                        } else {
                            ProgressView().frame(width: 240, height: 240)
                        }
                        Text(login?.message ?? Machine.howToLogIn(platform, on: on.name))
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    if byWeChat {
                        if let qr {
                            ShareLink(item: Image(uiImage: qr), preview: SharePreview("\(label)登录二维码", image: Image(uiImage: qr))) {
                                Label("隔空投送到另一台设备", systemImage: "airplayaudio")
                            }
                            .accessibilityIdentifier("login-share-qr")
                        }
                    } else {
                        Button(savedQR ? "已存入相册" : "存入相册") { Task { await saveQR() } }
                            .disabled(qr == nil || savedQR)
                            .accessibilityIdentifier("login-save-qr")
                    }
                } footer: {
                    Text(byWeChat
                         ? "二维码与「\(on.name)」上的登录页同步刷新。"
                         : "二维码与「\(on.name)」上的登录页同步刷新。在本机扫码时，可先存入相册，再在\(label) App 的「扫一扫」中从相册选择。")
                }
            case "code":
                Section {
                    TextField("验证码", text: $code)
                        .keyboardType(.numberPad)
                        .textContentType(.oneTimeCode)
                        .accessibilityIdentifier("login-code")
                    Button(sending ? "正在提交…" : "提交") { Task { await sendCode() } }
                        .disabled(code.count < 4 || sending)
                } footer: {
                    Text(login?.message ?? "请输入收到的短信验证码。")
                }
            case "device":
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: on.symbol).font(.system(size: 44)).foregroundStyle(.secondary)
                        Text("请到「\(on.name)」上完成登录").font(.headline)
                        Text(!onDevice && platform == "x" ? Machine.howToLogIn(platform, on: on.name) : login?.message ?? "\(label) 已在「\(on.name)」上打开。登录完成后将自动重新检查。")
                            .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        ProgressView()
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("login-on-device")
                }
            case "done":
                Section {
                    Label("已登录\(label)", systemImage: "checkmark.circle.fill").foregroundStyle(PF.ok)
                        .accessibilityIdentifier("login-done")
                }
            case "failed", "expired":
                Section {
                    Label(login?.message ?? (login?.state == "expired" ? "二维码已过期" : "登录没有完成"), systemImage: "exclamationmark.circle.fill")
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("login-failed")
                    Button("重新开始") { Task { await begin() } }
                } footer: {
                    if let step { Text("停在：\(step)") }
                }
            default:
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("正在打开「\(on.name)」上的登录页…").foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("login-starting")
                } footer: {
                    if let m = login?.message, login?.state == "starting" { Text(m) }
                }
            }
            if silent, problem == nil {
                Section {
                    Text("连不上中转站，正在重试…").font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("login-silent")
                }
            }
            if loginID != nil, problem == nil, ["starting", "qr", "device", "code"].contains(login?.state ?? "starting") {
                Section {
                    Button("取消登录", role: .destructive) { cancel() }
                        .accessibilityIdentifier("login-cancel")
                } footer: {
                    Text("关闭这一页不会取消登录，平台页会显示进度。")
                }
            }
        }
    }

    /// The step a login is at, in a few words: what a failure stopped.
    private static func stepName(_ l: RelayLogin?, _ label: String) -> String {
        switch l?.state {
        case "qr": return "等待扫码"
        case "device": return "在发布机上登录"
        case "starting":
            let m = l?.message ?? ""
            if m.contains("检查") { return "检查登录的账号" }
            if m.contains("确认") { return "在\(label) App 里确认登录" }
            return "打开\(label)登录页"
        default: return "打开\(label)登录页"
        }
    }

    /// Starts (or joins) the login on the 发布机, then follows it until it is over.
    private func begin(phone: String? = nil) async {
        if onMacWeChat { return }
        problem = nil
        login = nil
        qr = nil
        savedQR = false
        step = nil
        silentSince = nil
        silent = false
        guard let relay = on.relay else { problem = RelayError.notConfigured.localizedDescription; return }
        let method = onDevice ? "device" : phone != nil ? "sms" : "qr"
        sending = phone != nil
        defer { sending = false }
        do {
            loginID = try await relay.startLogin(platform, method: method, phone: phone, account: account)
            askPhone = false
        } catch RelayError.http(404, _) {
            problem = onDevice ? "「\(on.name)」暂不支持从\(Dev.bare)发起登录。请直接在「\(on.name)」上打开\(label)登录，完成后点「检查账号」。"
                : "「\(on.name)」暂不支持从\(Dev.bare)发起登录。请在它的浏览器中登录\(label)，完成后点「检查账号」。"
            return
        } catch RelayError.http(400, let why) where why.contains("短信") && phone == nil {
            // This 发布机 logs in by SMS code only.
            askPhone = true
            return
        } catch RelayError.http(409, let why) where RelayError.reason(why) == nil || why.contains("不在线") {
            step = "发布机打开登录页"
            problem = "「\(on.name)」不在线，恢复连接后再登录。"
            return
        } catch RelayError.unreachable {
            step = "联系中转站"
            problem = "连不上中转站，请检查网络后重试。"
            return
        } catch {
            // The 中转站's own reason: this platform, another login going on, the 发布机 to be updated…
            step = "发布机打开登录页"
            problem = error.localizedDescription
            return
        }
        await follow(relay)
    }

    private func follow(_ relay: Relay) async {
        guard let id = loginID else { return }
        while !Task.isCancelled {
            let l: RelayLogin
            do {
                l = try await relay.login(id)
                silentSince = nil
                silent = false
            } catch RelayError.http(404, let why) {
                step = Self.stepName(login, label)
                problem = RelayError.reason(why) ?? "这次登录已结束，请重新开始"
                return
            } catch {
                if silentSince == nil { silentSince = Date() }
                silent = Date().timeIntervalSince(silentSince ?? Date()) > 10
                try? await Task.sleep(for: .seconds(2))
                continue
            }
            if ["failed", "expired"].contains(l.state) { step = Self.stepName(login, label) }
            login = l
            if l.state == "qr", l.qr == true, qrStamp != l.updated || qr == nil {
                if let d = try? await relay.loginQR(id), let i = UIImage(data: d) {
                    qr = i
                    qrStamp = l.updated
                    savedQR = false
                }
            }
            if ["done", "failed", "expired"].contains(l.state) {
                if l.state == "done" { await machine.refresh(force: true) }
                return
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func sendCode() async {
        guard let relay = on.relay, let id = loginID else { return }
        sending = true
        defer { sending = false }
        do {
            try await relay.loginCode(id, code.filter(\.isNumber))
        } catch {
            problem = error.localizedDescription
        }
    }

    private func saveQR() async {
        guard let qr else { return }
        let ok = (try? await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.creationRequestForAsset(from: qr)
        }) != nil
        savedQR = ok
    }

    /// 取消登录: called off on the 发布机 (nothing is left open on its screen).
    private func cancel() {
        if let id = loginID, let relay = on.relay, !["done", "failed", "expired"].contains(login?.state ?? "") {
            Task {
                try? await relay.cancelLogin(id)
                await machine.refresh(force: true)
            }
        }
        dismiss()
    }
}
