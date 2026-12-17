import SwiftUI

// OneFlow 官方服务器 in 设置: signing in with Apple, the month's use, and deleting one's data there; on the
// Mac, the small panel the first time 「这台 Mac 当发布机」 is turned on with no 发布机 of its own yet.

/// 通过 Apple 登录: Apple's black button, on its own under the options (not in a card). Apple's sheet on iPhone and iPad, a
/// browser window on the Mac.
struct AppleSignInButton: View {
    @ObservedObject private var account = OfficialAccount.shared
    var done: () -> Void = {}

    var body: some View {
        Button {
            Task { if await account.signIn() { done() } }
        } label: {
            HStack(spacing: 6) {
                if account.phase == .signingIn { ProgressView().tint(Color(uiColor: .systemBackground)) }
                else { Image(systemName: "apple.logo") }
                Text(account.phase == .signingIn ? "正在登录…" : "通过 Apple 登录")
            }
            .font(.body.weight(.semibold))
            .foregroundStyle(Color(uiColor: .systemBackground))
            .frame(maxWidth: .infinity, minHeight: 46)
            .background(Color.primary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(account.phase == .signingIn)
        .accessibilityIdentifier("official-sign-in")
    }
}

/// The first time OneFlow opens, in a build with the official relay: one page, the same on
/// iPhone, iPad and Mac. In: the official relay is the way. 暂不登录: iCloud 同步. It does not come again; 设置 → 传送方式 is where
/// one signs in or changes the way later.
enum Welcome {
    private static let seenKey = "Welcome.seen"

    /// A device with no way yet (nothing chosen, no server of its own or token built in, not signed in) that has not seen
    /// it. Demo runs only with `-pfWelcome`.
    @MainActor static var due: Bool {
        #if DEBUG
        if DemoSeed.enabled { return DemoSeed.args.contains("-pfWelcome") }
        #endif
        guard OfficialRelay.offered, !UserDefaults.standard.bool(forKey: seenKey),
              CloudSync.shared.effective == nil, SpaceSync.shared.officialIdentity == nil else { return false }
        #if targetEnvironment(macCatalyst)
        if MacWorker.shared.hasToken { return false }
        #endif
        return true
    }

    static func seen() { UserDefaults.standard.set(true, forKey: seenKey) }
}

/// The first page, a sign-in screen as iOS apps have it, not a form, and nothing on it but four things: the icon and the title in the
/// upper middle; 通过 Apple 登录 and 暂不登录 (theme-coloured text, no card) at the bottom, in reach of a thumb. No small print;
/// only a red line when signing in failed. Full screen on iPhone and iPad; on the Mac a sheet in the middle of the window, as
/// tall as what is in it.
struct WelcomeView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        #if targetEnvironment(macCatalyst)
        ScrollView {
            VStack(spacing: 36) {
                head
                actions
            }
            .padding(.horizontal, 40)
            .padding(.top, 44)
            .padding(.bottom, 28)
        }
        .scrollBounceBehavior(.basedOnSize)
        .macSheetFit()
        // Closed half way on the Mac: the browser's part stops too.
        .onDisappear { AppleSignIn.cancel() }
        #else
        VStack(spacing: 0) {
            Spacer(minLength: 32)
            head
            Spacer(minLength: 32)
            Spacer(minLength: 0)
            actions
        }
        .padding(.horizontal, 28)
        .padding(.bottom, 8)
        .frame(maxWidth: 440)
        .frame(maxWidth: .infinity)
        .background(Color(uiColor: .systemBackground))
        .onDisappear { AppleSignIn.cancel() }
        #endif
    }

    private var head: some View {
        VStack(spacing: 14) {
            Image("AppMark")
                .resizable()
                .frame(width: 88, height: 88)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
                .padding(.bottom, 6)
                .accessibilityHidden(true)
            Text("登录 OneFlow")
                .font(.largeTitle.bold())
        }
    }

    private var actions: some View {
        VStack(spacing: 10) {
            AppleSignInButton {
                Welcome.seen()
                dismiss()
            }
            OfficialFailure()
            Button(action: skip) {
                Text("暂不登录")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(PF.track)
            .padding(.top, 6)
            .accessibilityIdentifier("welcome-skip")
        }
        .multilineTextAlignment(.center)
    }

    private func skip() {
        CloudSync.shared.skipSignIn()
        OfficialAccount.shared.clearFailure()
        Welcome.seen()
        dismiss()
    }
}

extension View {
    /// The first page over everything: the whole screen on iPhone and iPad, a sheet on the Mac. Only its two buttons close it.
    @ViewBuilder func welcomePage(isPresented: Binding<Bool>) -> some View {
        #if targetEnvironment(macCatalyst)
        sheet(isPresented: isPresented) { WelcomeView().interactiveDismissDisabled() }
        #else
        fullScreenCover(isPresented: isPresented) { WelcomeView() }
        #endif
    }
}

/// What went wrong signing in or deleting, in red where the state is said; nothing when nothing did.
struct OfficialFailure: View {
    @ObservedObject private var account = OfficialAccount.shared

    var body: some View {
        if case .failed(let why) = account.phase {
            Text(why).font(.footnote).foregroundStyle(.red)
                .accessibilityIdentifier("official-failed")
        }
    }
}

/// 设置 → 传送方式, the official relay chosen: signing in when not yet; when in, the state, the month's use and the long-term
/// storage (orange from 80 %, a line of why when full), and at the bottom 退出登录 and 删除官方服务器上的数据.
struct OfficialSections: View {
    @ObservedObject private var account = OfficialAccount.shared
    @ObservedObject private var space = SpaceSync.shared
    @ObservedObject private var checker = RouteChecker.shared
    @State private var deleting = false
    @State private var leaving = false

    var body: some View {
        if space.officialIdentity == nil {
            Section {
                AppleSignInButton { Task { await checker.check(.official) } }
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
            } header: {
                Text("OneFlow 官方服务器")
            } footer: {
                // No small print: what signing in gets is the option's line above; what the server keeps and how long, the
                // privacy page. Only what went wrong, in red.
                OfficialFailure().padding(.top, 4)
            }
        } else {
            Section {
                LabeledContent("状态") {
                    Text(space.serverReachable ? "已连接" : "连不上").foregroundStyle(space.serverReachable ? PF.ok : Color.red)
                }
                .accessibilityIdentifier("official-state")
                LabeledContent("本月传送") {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(account.usage.map(monthText) ?? "…").numbers()
                            .foregroundStyle(near(account.usage?.used, account.usage?.limit) ? Color.orange : .secondary)
                        if let u = account.usage { Text(resetText(u) + "清零").font(.caption).foregroundStyle(.secondary) }
                    }
                }
                .accessibilityIdentifier("official-month")
                // What it holds under its name, the number beside it on one line (a LabeledContent with a subtitle puts the
                // number under both on a phone).
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("长期存储")
                        Text("跨设备项目的缩略图、水印").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Text(account.usage.map(storeText) ?? "…").numbers()
                        .foregroundStyle(near(account.usage?.stored, account.usage?.storeLimit) ? Color.orange : .secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("official-store")
                // Full: what it means and what still works, not only an orange number.
                ForEach(fullLines, id: \.self) { line in
                    Text(line).font(.footnote).foregroundStyle(.orange)
                        .accessibilityIdentifier("official-full")
                }
                // Only what is wrong: that it works is said on the first line.
                if checker.status.isProblem { RouteStatusView(status: checker.status) }
            } header: {
                Text("OneFlow 官方服务器")
            }
            .task { await account.refreshUsage() }
            Section {
                Button(account.phase == .leaving ? "正在退出…" : "退出登录") { leaving = true }
                    .frame(maxWidth: .infinity)
                    .disabled(account.phase == .leaving || account.phase == .deleting)
                    .accessibilityIdentifier("official-sign-out")
                    .confirmationDialog("退出登录", isPresented: $leaving, titleVisibility: .hidden) {
                        Button("退出登录") {
                            Task {
                                await account.signOut()
                                await checker.check(.official)
                            }
                        }
                        .accessibilityIdentifier("official-sign-out-confirm")
                        Button("取消", role: .cancel) {}
                    } message: {
                        Text("退出后这台设备不再经官方服务器收发稿；别的设备不受影响。")
                    }
                Button(account.phase == .deleting ? "正在删除…" : "删除官方服务器上的数据", role: .destructive) { deleting = true }
                    .frame(maxWidth: .infinity)
                    .disabled(account.phase == .deleting || account.phase == .leaving)
                    .accessibilityIdentifier("official-delete")
                    .confirmationDialog("删除你在官方服务器上的所有数据？", isPresented: $deleting, titleVisibility: .visible) {
                        Button("删除", role: .destructive) {
                            Task {
                                await account.deleteAll()
                                await checker.check(.official)
                            }
                        }
                        .accessibilityIdentifier("official-delete-confirm")
                    } message: {
                        Text("服务器上这个 Apple 账户的设备、缩略图和还没发完的稿都会删掉，所有设备随之断开。各设备上的项目和照片不受影响。")
                    }
            } footer: {
                OfficialFailure()
            }
        }
    }

    /// The month or the storage used up (`RelayLimit`): what it means, one line each.
    private var fullLines: [String] {
        guard let u = account.usage else { return [] }
        var lines: [String] = []
        if let limit = u.limit, limit > 0, u.used >= limit {
            lines.append("本月额度已用完，\(resetText(u))恢复；在同一 Wi-Fi 时照常直接传。")
        }
        if let limit = u.storeLimit, limit > 0, u.stored >= limit {
            lines.append("官方服务器上的存储已满 \(Self.size(limit))，关掉几个项目的共享能腾出地方。")
        }
        return lines
    }

    private func near(_ used: Double?, _ limit: Double?) -> Bool {
        guard let used, let limit, limit > 0 else { return false }
        return used / limit >= 0.8
    }

    private func monthText(_ u: SpaceClient.Usage) -> String {
        Self.size(u.used) + (u.limit.map { " / " + Self.size($0) } ?? "")
    }

    private func storeText(_ u: SpaceClient.Usage) -> String {
        Self.size(u.stored) + (u.storeLimit.map { " / " + Self.size($0) } ?? "")
    }

    private func resetText(_ u: SpaceClient.Usage) -> String {
        let f = DateFormatter()
        f.dateFormat = "M 月 d 日"
        return f.string(from: Date(timeIntervalSince1970: u.resets))
    }

    static func size(_ bytes: Double) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .decimal)
    }
}

#if targetEnvironment(macCatalyst)
/// The first time 「这台 Mac 当发布机」 is turned on with no 发布机 of its own: one button, 通过 Apple 登录 (a browser window),
/// no small print under it; then, where the button was, the state as it goes: 正在连接… → 已连接.
struct MacFirstDeviceSheet: View {
    @ObservedObject private var account = OfficialAccount.shared
    @ObservedObject private var worker = MacWorker.shared
    @Environment(\.dismiss) private var dismiss
    @State private var step: Step = .start

    enum Step: Equatable {
        case start
        case connecting
        case connected
        case failed(String)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if step == .start || isFailed {
                        AppleSignInButton { Task { await open() } }
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                    } else {
                        // Where the button was, the state as it goes, said as 设置 → 传送方式 says it on the phone.
                        LabeledContent("OneFlow 官方服务器") {
                            if step == .connected {
                                Text("已连接").foregroundStyle(PF.ok)
                            } else {
                                HStack(spacing: 6) {
                                    ProgressView().controlSize(.small)
                                    Text("正在连接…")
                                }
                                .foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityIdentifier("mac-first-state")
                    }
                } footer: {
                    // Only what went wrong, in red.
                    if case .failed(let why) = step {
                        Text(why).foregroundStyle(.red).accessibilityIdentifier("mac-first-failed")
                    } else if step == .start {
                        OfficialFailure()
                    }
                }
            }
            .macSheetFit()
            .navigationTitle("这台 Mac 当发布机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: step == .connected ? .confirmationAction : .cancellationAction) {
                    Button(step == .connected ? "完成" : "取消") { dismiss() }
                        .accessibilityIdentifier("mac-first-close")
                }
            }
        }
        // Closed before it went through: the browser's window (or its asking first) goes with it.
        .onDisappear { if step != .connected { AppleSignIn.cancel() } }
        .onChange(of: worker.lastSeen) { _, seen in if seen != nil, step == .connecting { step = .connected } }
        .onChange(of: worker.problem) { _, p in if let p, step == .connecting { step = .failed(p) } }
    }

    private var isFailed: Bool { if case .failed = step { return true } else { return false } }

    /// Signed in: this Mac opened as a 发布机 of the space, and on.
    private func open() async {
        step = .connecting
        do {
            try await worker.becomeSpacePublisher()
            if worker.lastSeen != nil { step = .connected }
        } catch {
            step = .failed(OfficialAccount.say(error))
        }
    }
}
#endif
