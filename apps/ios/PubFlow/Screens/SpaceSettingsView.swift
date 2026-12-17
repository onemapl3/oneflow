import SwiftUI


/// The row in 设置 that opens it, with how many other devices there are at the end.
struct SpaceSettingsRow: View {
    @ObservedObject private var space = SpaceSync.shared

    var body: some View {
        HStack(spacing: 12) {
            Label("跨设备项目", systemImage: "rectangle.on.rectangle")
                .foregroundStyle(.primary)
            Spacer(minLength: 8)
            Text(value).foregroundStyle(.secondary).numbers()
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }

    private var value: String {
        guard space.isEnrolled else { return "未连接" }
        let others = space.devices.filter { $0.id != space.identity?.memberID }
        guard !others.isEmpty else { return "仅这台" }
        let on = others.filter(\.online).count
        return on > 0 ? "\(on) 台在线" : "\(others.count) 台设备"
    }
}

struct SpaceSettingsView: View {
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var toaster: Toaster
    @ObservedObject private var space = SpaceSync.shared
    @ObservedObject private var cloud = CloudSync.shared
    #if targetEnvironment(macCatalyst)
    @ObservedObject private var login = MacLoginItem.shared
    #endif
    @State private var cacheBytes: Int64?
    @State private var clearing = false
    @State private var inviting = false
    @State private var joining: SpaceJoinStart?

    var body: some View {
        Form {
            Section {
                if localProjects.isEmpty {
                    Text("这台设备上还没有项目").foregroundStyle(.secondary)
                        .accessibilityIdentifier("space-share-none")
                }
                ForEach(localProjects) { p in
                    SpaceShareRow(project: p, isOn: Binding(get: { store.isShared(p.id) },
                                                             set: { store.setShared(p.id, $0) }))
                }
            } header: {
                Text("共享到其它设备")
            } footer: {
                #if targetEnvironment(macCatalyst)
                Text("打开的项目会出现在你的其它设备上；关掉只是那边不再显示，这台上的项目和原片都不动。")
                #else
                Text("打开的项目会出现在你的其它设备上（需在前台打开 OneFlow）；关掉只是那边不再显示，这台上的项目和原片都不动。")
                #endif
            }

            #if targetEnvironment(macCatalyst)
            Section {
                BrandToggle(isOn: Binding(get: { login.isOn }, set: { login.set($0) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("登录时打开")
                        if login.needsApproval {
                            Text("已在系统设置的登录项中关闭").font(.caption).foregroundStyle(.secondary)
                        } else if let e = login.lastError {
                            Text(e).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
                .accessibilityIdentifier("space-open-at-login")
                if login.needsApproval {
                    Button("打开登录项设置") { login.openSystemSettings() }
                        .accessibilityIdentifier("space-open-login-items")
                }
                BrandToggle("关闭窗口时留在菜单栏", isOn: Binding(get: { store.settings.keepsInMenuBarOnClose },
                                                         set: { store.settings.keepInMenuBarOnClose = $0 }))
                    .accessibilityIdentifier("space-keep-menubar")
            } footer: {
                Text("开机后 OneFlow 在菜单栏运行，关掉窗口也继续响应其它设备的看图、取原片和发布请求。")
            }
            #endif

            Section {
                if !space.isEnrolled, OfficialRelay.offered, cloud.effective != .server {
                    // Not in a space, and no server of the person's own: signing in with Apple is the way in.
                    AppleSignInButton()
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .accessibilityIdentifier("space-not-enrolled")
                } else if !space.isEnrolled {
                    Text("还没连上自建服务器").foregroundStyle(.secondary)
                        .accessibilityIdentifier("space-not-enrolled")
                }
                ForEach(space.devices) { d in
                    SpaceDeviceRow(device: d, isSelf: d.id == space.identity?.memberID)
                        .accessibilityIdentifier("space-device-row")
                }
                Button {
                    inviting = true
                } label: {
                    Label("添加新设备", systemImage: "plus")
                }
                .accessibilityIdentifier("space-add-device")
                Button {
                    joining = SpaceJoinStart(code: "", server: defaultServer)
                } label: {
                    Label("输入邀请码加入", systemImage: "number")
                }
                .accessibilityIdentifier("space-join")
            } header: {
                Text("设备")
            } footer: {
                if space.officialIdentity != nil || (!space.isEnrolled && OfficialRelay.offered && cloud.effective != .server) {
                    VStack(alignment: .leading, spacing: 8) {
                        if !space.isEnrolled { OfficialFailure() }
                        Text("同一 Apple 账户登录 OneFlow 官方服务器的设备会自动出现在这里。")
                    }
                } else if cloud.effective == .icloud {
                    Text("跨设备项目需要自建服务器，不走 iCloud。")
                }
            }

            Section {
                LabeledContent("远程缓存") {
                    Text(cacheBytes.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "…").numbers()
                }
                .accessibilityIdentifier("space-cache-size")
                Button("清理缓存", role: .destructive) { clearCache() }
                    .disabled(clearing || (cacheBytes ?? 0) == 0)
                    .accessibilityIdentifier("space-cache-clear")
            } footer: {
                Text("只清理别的设备项目的缩略图和预览，不动任何原片。")
            }
        }
        .navigationTitle("跨设备项目")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await space.refreshNow() }
        .task {
            await measureCache()
            await space.refreshNow()
        }
        .onAppear {
            takeInvite(router.spaceInviteURL)
            #if targetEnvironment(macCatalyst)
            login.refresh()  // it may have been switched in 系统设置 meanwhile
            #endif
        }
        .onChange(of: router.spaceInviteURL) { _, url in takeInvite(url) }
        .sheet(isPresented: $inviting) {
            SpaceInviteSheet().appEnv()
        }
        .sheet(item: $joining) { start in
            SpaceJoinSheet(start: start).appEnv()
        }
    }

    /// This device's own projects, in the order of the project list (other devices' are not this device's to share).
    private var localProjects: [Project] {
        store.projects.filter { $0.inbox != true }
    }

    /// Where a code typed in is claimed: this device's server, else the one a 发布机 is paired through.
    private var defaultServer: String {
        if let u = space.identity?.relayURL { return u.absoluteString }
        let book = PublisherBook.shared
        return book.saved.publishers.first { !$0.onLAN && !$0.cloudOnly }?.relay.absoluteString ?? ""
    }

    /// `oneflow://space?c=…&r=…` scanned with the camera: the join sheet, its code and server filled in.
    private func takeInvite(_ url: URL?) {
        guard let url else { return }
        router.spaceInviteURL = nil
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let code = items.first { $0.name == "c" }?.value ?? ""
        let server = items.first { $0.name == "r" }?.value ?? defaultServer
        joining = SpaceJoinStart(code: code, server: server)
    }

    private func measureCache() async {
        cacheBytes = await Task.detached(priority: .utility) { RemoteMediaCache.shared.totalDiskBytes() }.value
    }

    private func clearCache() {
        let before = cacheBytes ?? 0
        clearing = true
        Task {
            await Task.detached(priority: .utility) { RemoteMediaCache.shared.clearAll() }.value
            await measureCache()
            clearing = false
            toaster.show("已清理 \(ByteCountFormatter.string(fromByteCount: before, countStyle: .file)) 缓存，原片不受影响")
        }
    }
}

/// One project of this device in 共享到其它设备: its cover, name and size, and whether the other devices see it.
struct SpaceShareRow: View {
    let project: Project
    @Binding var isOn: Bool

    var body: some View {
        // The whole row switches it, cover and name included (`RowSwitch`), as on the other settings pages.
        RowSwitch(title: project.name, isOn: $isOn) {
            HStack(spacing: 12) {
                Group {
                    if let first = project.items.first {
                        ItemThumb(item: first, side: 120)
                    } else {
                        Rectangle().fill(PF.fill)
                    }
                }
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: PF.thumbRadius, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(project.name).lineLimit(1)
                    Text(project.countText).font(.subheadline).foregroundStyle(.secondary).numbers()
                }
            }
        }
        .accessibilityIdentifier("space-share-project")
    }
}

/// One device of the space: its kind, name, and whether it is on (青瓷) or when it was last seen (grey).
struct SpaceDeviceRow: View {
    let device: SpaceDevice
    let isSelf: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: Self.symbol(device.kind)).font(.title3).foregroundStyle(.secondary).frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(isSelf ? "\(device.name)（这台）" : device.name).foregroundStyle(.primary).lineLimit(1)
                HStack(spacing: 0) {
                    Text(stateText).foregroundStyle(device.online || isSelf ? PF.ok : Color.secondary)
                    Text(" · " + (device.sharesProjects ? "共享项目" : "不共享项目")).foregroundStyle(.secondary)
                }
                .font(.subheadline)
                .lineLimit(1)
                .numbers()
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var stateText: String {
        if device.online || isSelf { return "在线" }
        guard let seen = device.lastSeen else { return "离线" }
        return "离线 · " + Self.ago(seen)
    }

    static func symbol(_ kind: String) -> String {
        switch kind {
        case "macbook": return "laptopcomputer"
        case "macmini": return "macmini"
        case "ipad": return "ipad"
        case "iphone": return "iphone"
        default: return "desktopcomputer"
        }
    }

    static func ago(_ d: Date) -> String {
        let s = max(0, Int(Date().timeIntervalSince(d)))
        if s < 60 { return "刚刚" }
        if s < 3600 { return "\(s / 60) 分钟前" }
        if s < 86400 { return "\(s / 3600) 小时前" }
        return "\(s / 86400) 天前"
    }
}

// MARK: - 添加新设备

/// A code and a QR for the new device, then its request to approve: its name and the 4 digits it shows.
struct SpaceInviteSheet: View {
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var space = SpaceSync.shared
    @State private var invite: SpaceSync.ActiveInvite?
    @State private var problem: String?
    @State private var state = "waiting"
    @State private var check: String?
    @State private var asking: String?
    @State private var askingKind: String?
    @State private var deciding = false

    var body: some View {
        NavigationStack {
            Form {
                if let problem {
                    Section {
                        Text(problem).foregroundStyle(.secondary).accessibilityIdentifier("space-invite-problem")
                        Button("重新生成") { Task { await issue() } }
                    }
                } else if let invite {
                    switch state {
                    case "pending":
                        pendingSection
                    case "approved":
                        Section {
                            Label("已加入「\(asking ?? "新设备")」", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(PF.ok)
                                .accessibilityIdentifier("space-invite-approved")
                        }
                    case "denied", "expired":
                        Section {
                            Text(state == "denied" ? "已拒绝「\(asking ?? "新设备")」" : "邀请码已过期")
                                .foregroundStyle(.secondary)
                            Button("重新生成") { Task { await issue() } }
                        }
                    default:
                        codeSection(invite)
                    }
                } else {
                    Section {
                        HStack {
                            Spacer()
                            ProgressView()
                            Spacer()
                        }
                    }
                }
            }
            .navigationTitle("添加新设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
        .task { await issue() }
        .task(id: invite?.id) { await watch() }
    }

    private func codeSection(_ invite: SpaceSync.ActiveInvite) -> some View {
        Section {
            VStack(spacing: 14) {
                if let img = QRImage.make(invite.qrPayload) {
                    Image(uiImage: img)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 200, height: 200)
                        .padding(10)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: PF.thumbRadius, style: .continuous))
                        .accessibilityIdentifier("space-invite-qr")
                }
                Text(Self.spaced(invite.code))
                    .font(.system(.title, design: .monospaced).weight(.semibold))
                    .textSelection(.enabled)
                    .accessibilityIdentifier("space-invite-code")
                Text("在新设备上用相机扫码，或在「设置 → 跨设备项目」输入邀请码 · \(minutesLeft(invite)) 分钟内有效")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .numbers()
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        }
    }

    private var pendingSection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: SpaceDeviceRow.symbol(askingKind ?? "iphone")).font(.title3).foregroundStyle(.secondary).frame(width: 30)
                Text("「\(asking ?? "新设备")」请求加入")
            }
            LabeledContent("校验码") {
                Text(check ?? "—").font(.system(.title2, design: .monospaced).weight(.semibold))
                    .accessibilityIdentifier("space-invite-check")
            }
            HStack(spacing: 12) {
                Button("拒绝", role: .destructive) { decide(false) }
                    .glassButton()
                    .accessibilityIdentifier("space-invite-deny")
                Spacer()
                Button("允许") { decide(true) }
                    .glassProminentButton()
                    .accessibilityIdentifier("space-invite-approve")
            }
            .disabled(deciding)
            .buttonStyle(.borderless)
        } footer: {
            Text("和新设备上显示的 4 位数字一致才允许。")
        }
    }

    private func issue() async {
        problem = nil
        invite = nil
        state = "waiting"
        check = nil
        asking = nil
        do {
            invite = try await space.issueInvite()
        } catch {
            problem = "没能生成邀请码：\(error.localizedDescription)"
        }
    }

    /// Asked every 2 seconds until the new device claims the code, then until it is approved, denied or the code runs out.
    private func watch() async {
        guard let id = invite?.id else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, state == "waiting" || state == "pending", !deciding,
                  let client = space.serverClient, let st = try? await client.inviteStatus(id) else { continue }
            if let name = st.device?.name { asking = name }
            if let kind = st.device?.kind { askingKind = kind }
            if let c = st.check { check = c }
            if state != st.state { state = st.state }
            if st.state != "waiting" && st.state != "pending" { return }
        }
    }

    private func decide(_ approve: Bool) {
        guard let id = invite?.id, let client = space.serverClient else { return }
        deciding = true
        Task {
            do {
                try await client.decideInvite(id, approve: approve)
                state = approve ? "approved" : "denied"
                if approve {
                    toaster.show("已允许「\(asking ?? "新设备")」加入")
                    await space.refreshNow()
                }
            } catch {
                problem = (approve ? "没能允许：" : "没能拒绝：") + error.localizedDescription
            }
            deciding = false
        }
    }

    private func minutesLeft(_ invite: SpaceSync.ActiveInvite) -> Int {
        max(1, Int((invite.expires.timeIntervalSinceNow / 60).rounded(.up)))
    }

    /// 「ABCD EFGH」: two groups of four, easier to read out and type.
    static func spaced(_ code: String) -> String {
        guard code.count == 8 else { return code }
        return String(code.prefix(4)) + " " + String(code.suffix(4))
    }
}

// MARK: - 输入邀请码加入

struct SpaceJoinStart: Identifiable {
    let id = UUID()
    var code: String
    var server: String
}

/// The code from the other device (and its server, filled in from a scanned QR), then the 4 digits to check there.
struct SpaceJoinSheet: View {
    let start: SpaceJoinStart
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var space = SpaceSync.shared
    @State private var code = ""
    @State private var server = ""
    @State private var ready = false
    @State private var working = false
    @State private var claimed: SpaceClient.InviteClaimed?
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                if let claimed {
                    Section {
                        LabeledContent("校验码") {
                            Text(claimed.check).font(.system(.title, design: .monospaced).weight(.semibold))
                                .accessibilityIdentifier("space-join-check")
                        }
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("等「\(claimed.space.name)」里的设备允许").foregroundStyle(.secondary)
                        }
                    } footer: {
                        Text("在发出邀请的设备上核对这 4 位数字，再点「允许」。")
                    }
                } else {
                    Section {
                        TextField("8 位邀请码", text: $code)
                            .font(.system(.title3, design: .monospaced))
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("space-join-code")
                        TextField("服务器地址", text: $server)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .accessibilityIdentifier("space-join-server")
                    } footer: {
                        Text("邀请码在已加入的设备上「设置 → 跨设备项目 → 添加新设备」里生成。")
                    }
                }
                if let problem {
                    Section {
                        Text(problem).foregroundStyle(.red).accessibilityIdentifier("space-join-problem")
                    }
                }
            }
            .navigationTitle("输入邀请码加入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", systemImage: "xmark") { dismiss() } }
                if claimed == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("加入") { join() }
                            .disabled(working || normalizedCode.count != 8 || relayURL == nil)
                            .accessibilityIdentifier("space-join-go")
                    }
                }
            }
        }
        .onAppear {
            guard !ready else { return }
            ready = true
            code = start.code
            server = start.server
        }
        .task(id: claimed?.id) { await waitForApproval() }
    }

    private var normalizedCode: String {
        code.uppercased().filter { $0.isLetter || $0.isNumber }
    }

    private var relayURL: URL? {
        RelayAddress.parse(server)
    }

    private func join() {
        guard let url = relayURL else { return }
        working = true
        problem = nil
        Task {
            do {
                claimed = try await space.joinViaInvite(relayURL: url, code: normalizedCode)
            } catch {
                problem = "没能加入：" + error.localizedDescription
            }
            working = false
        }
    }

    /// Asked every 2 seconds whether the other device let it in.
    private func waitForApproval() async {
        guard let c = claimed, let url = relayURL else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let state = try? await space.pollInviteResult(relayURL: url, id: c.id, poll: c.poll) else { continue }
            switch state {
            case "approved":
                toaster.show("已加入「\(c.space.name)」")
                dismiss()
                return
            case "denied":
                claimed = nil
                problem = "对方拒绝了这台设备加入"
                return
            case "expired":
                claimed = nil
                problem = "邀请码已过期，请在对方设备上重新生成"
                return
            default:
                continue
            }
        }
    }
}
