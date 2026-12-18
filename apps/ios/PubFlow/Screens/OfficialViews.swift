import AuthenticationServices
import SwiftUI

// OneFlow 官方服务器 in 设置: signing in with Apple, the month's use, and deleting one's data there; on the
// Mac, the small panel the first time 「这台 Mac 当发布机」 is turned on with no 发布机 of its own yet.

/// 通过 Apple 登录: Apple's own button (`ASAuthorizationAppleIDButton`, so its logo, words and proportions are Apple's and it
/// passes review as it is), black in the light and white in the dark, a capsule as iOS 26's large buttons are. On its
/// own under the options (not in a card). Apple's sheet on iPhone and iPad, a browser window on the Mac. While signing in,
/// a capsule of the same colour with a spinner and 正在登录… in its place, not to be pressed again.
struct AppleSignInButton: View {
    @ObservedObject private var account = OfficialAccount.shared
    @Environment(\.colorScheme) private var scheme
    var height: CGFloat = 50
    var done: () -> Void = {}

    var body: some View {
        let busy = account.phase == .signingIn
        ZStack {
            AppleIDButton(style: scheme == .dark ? .white : .black, radius: height / 2) {
                Task { if await account.signIn() { done() } }
            }
            // The button's colour is fixed when it is made: a new one when the appearance changes.
            .id(scheme)
            .opacity(busy ? 0 : 1)
            .accessibilityIdentifier("official-sign-in")
            if busy {
                HStack(spacing: 8) {
                    ProgressView().tint(scheme == .dark ? .black : .white)
                    Text("正在登录…")
                }
                .font(.body.weight(.medium))
                .foregroundStyle(scheme == .dark ? Color.black : .white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(scheme == .dark ? Color.white : .black, in: Capsule())
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .allowsHitTesting(!busy)
    }
}

/// `ASAuthorizationAppleIDButton` in SwiftUI. It only draws and reports the press; what the press does is ours.
private struct AppleIDButton: UIViewRepresentable {
    let style: ASAuthorizationAppleIDButton.Style
    let radius: CGFloat
    let action: () -> Void

    func makeUIView(context: Context) -> ASAuthorizationAppleIDButton {
        let b = ASAuthorizationAppleIDButton(authorizationButtonType: .signIn, authorizationButtonStyle: style)
        b.cornerRadius = radius
        b.addTarget(context.coordinator, action: #selector(Coordinator.pressed), for: .touchUpInside)
        b.accessibilityIdentifier = "official-sign-in"
        return b
    }

    func updateUIView(_ b: ASAuthorizationAppleIDButton, context: Context) {
        b.cornerRadius = radius
        context.coordinator.action = action
    }

    func makeCoordinator() -> Coordinator { Coordinator(action: action) }

    final class Coordinator: NSObject {
        var action: () -> Void
        init(action: @escaping () -> Void) { self.action = action }
        @objc func pressed() { action() }
    }
}

/// The first time OneFlow opens, in a build with the official relay: one page, the same on
/// iPhone, iPad and Mac. In: the official relay is the way. 暂不登录: iCloud 同步. It does not come again; 设置 → 传送方式 is where
/// one signs in or changes the way later.
enum Welcome {
    private static let seenKey = "Welcome.seen"
    private static let mendedKey = "Welcome.mended"

    /// A device new to OneFlow that has not seen it: no way (nothing chosen, no server of its own or token built in), in no
    /// cross-device space, not a 发布机, no 发布机 in its list, no project. One already in use when it is updated never gets
    /// it, and the way it had stays (a device whose 发布机 were all found through iCloud may never have
    /// chosen a way). Demo runs only with `-pfWelcome`; their projects and space are the demo's own.
    @MainActor static func due(_ store: Store) -> Bool {
        #if DEBUG
        if DemoSeed.enabled {
            return DemoSeed.args.contains("-pfWelcome") && CloudSync.shared.effective == nil && !publishes
        }
        #endif
        guard OfficialRelay.offered, !UserDefaults.standard.bool(forKey: seenKey),
              CloudSync.shared.effective == nil, SpaceSync.shared.identity == nil else { return false }
        #if targetEnvironment(macCatalyst)
        if MacWorker.shared.hasToken { return false }
        #endif
        if inUse(store) {
            seen()
            return false
        }
        return true
    }

    /// Already in use here: a way chosen (or a server of its own, a token built in), in a cross-device space, a 发布机 or
    /// one in its list, a project, or what is saved cannot be read. Also what keeps an update from changing what a device
    /// had by default (`Store.settleSignature`).
    @MainActor static func inUse(_ store: Store) -> Bool {
        if CloudSync.shared.effective != nil || SpaceSync.shared.identity != nil { return true }
        #if targetEnvironment(macCatalyst)
        if MacWorker.shared.hasToken { return true }
        #endif
        return publishes || !PublisherBook.shared.saved.publishers.isEmpty || !store.projects.isEmpty || store.blocked != nil
    }

    /// 当发布机 is on here (it was left on: a relaunch goes back to being the 发布机).
    @MainActor private static var publishes: Bool {
        #if targetEnvironment(macCatalyst)
        UserDefaults.standard.bool(forKey: MacWorker.onKey)
        #else
        UserDefaults.standard.bool(forKey: PublisherMode.enabledKey)
        #endif
    }

    static func seen() { UserDefaults.standard.set(true, forKey: seenKey) }

    /// 92 and 93 showed the page to an iPad or iPhone that was already a 发布机, and 暂不登录 there chose iCloud 同步 for it.
    /// Once: a 发布机 whose way only 暂不登录 gave goes back to nothing chosen, as it was. Its taking jobs never depended on it.
    @MainActor static func mendSkipOnPublisher() {
        #if !targetEnvironment(macCatalyst)
        #if DEBUG
        let remembers = !DemoSeed.enabled
        #else
        let remembers = true
        #endif
        if remembers {
            guard !UserDefaults.standard.bool(forKey: mendedKey) else { return }
            UserDefaults.standard.set(true, forKey: mendedKey)
        }
        let cloud = CloudSync.shared
        if publishes, cloud.byDefault, cloud.route == .icloud { cloud.choose(nil) }
        #endif
    }
}

/// The first page, a sign-in screen as iOS apps have it, not a form, and nothing on it but four things: the icon, the title,
/// 通过 Apple 登录 and 暂不登录 (theme-coloured text, no card). No small print; only a red line when signing in failed.
/// The whole screen on iPhone, iPad and Mac alike. On a phone the icon and the title sit a little above the middle and the
/// two buttons at the bottom, in reach of a thumb; on an iPad and in a Mac window the four are one group in the middle, the
/// buttons a column's width under the title (at the bottom of a large screen they would be far from what they belong to).
/// Behind them a light that deepens a little downwards, and the leaf's colour glowing faintly behind the icon.
struct WelcomeView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var phone: Bool { sizeClass == .compact }

    var body: some View {
        Group {
            if phone {
                VStack(spacing: 0) {
                    head
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.bottom, 56)
                    actions
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 12)
                .frame(maxWidth: 480)
            } else {
                // A large Mac window: the group a little larger (up to 1.3 times), not a small island in the middle. An
                // iPad and the Mac's smallest window keep the sizes as they are.
                GeometryReader { geo in
                    let k = min(max(min(geo.size.width / 1300, geo.size.height / 880), 1), 1.3)
                    VStack(spacing: 0) {
                        head(k)
                        actions(k)
                            .frame(width: 320 * k)
                            .padding(.top, 48 * k)
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 48 * k)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { WelcomeBackdrop() }
        // Closed half way: the sheet's or the browser's part stops too.
        .onDisappear { AppleSignIn.cancel() }
    }

    private var head: some View { head(1) }
    private var actions: some View { actions(1) }

    /// `k`: how much larger than an iPad's (a large Mac window); 1 on a phone and an iPad.
    private func head(_ k: CGFloat) -> some View {
        VStack(spacing: (phone ? 26 : 28) * k) {
            WelcomeMark(size: (phone ? 104 : 116) * k)
            Text("登录 OneFlow")
                .font(k > 1 ? .system(size: 34 * k, weight: .semibold) : .largeTitle.weight(.semibold))
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private func actions(_ k: CGFloat) -> some View {
        VStack(spacing: 10 * k) {
            AppleSignInButton(height: (phone ? 54 : 50) * k) {
                Welcome.seen()
                dismiss()
            }
            OfficialFailure()
                .padding(.horizontal, 8)
            Button(action: skip) {
                Text("暂不登录")
                    .font(k > 1 ? .system(size: 17 * k, weight: .medium) : .body.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: 44 * k)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(PF.track)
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

/// The app icon on the first page: its own squircle, lifted off the page by a soft shadow in the light; in the dark (the
/// dark icon is nearly the page's colour) by a hairline and the leaf's colour glowing faintly behind it. No glow in the
/// light: on white it read as a pink smudge.
private struct WelcomeMark: View {
    let size: CGFloat
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.225, style: .continuous)
        let dark = scheme == .dark
        Image("AppMark")
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .clipShape(shape)
            .overlay(shape.strokeBorder(dark ? Color.white.opacity(0.14) : Color.black.opacity(0.05), lineWidth: 0.5))
            .shadow(color: .black.opacity(dark ? 0.4 : 0.06), radius: 2, y: 1)
            .shadow(color: .black.opacity(dark ? 0.5 : 0.11), radius: size * 0.22, y: size * 0.11)
            .background {
                if dark {
                    Circle()
                        .fill(PF.track.opacity(0.2))
                        .frame(width: size * 1.9, height: size * 1.9)
                        .blur(radius: size * 0.5)
                        .allowsHitTesting(false)
                }
            }
            .accessibilityHidden(true)
    }
}

/// The first page's ground: near the system's background at the top, a shade deeper at the bottom (the light of
/// the website's first screen), the whole screen under the bars.
private struct WelcomeBackdrop: View {
    var body: some View {
        LinearGradient(
            colors: [
                Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.090, green: 0.098, blue: 0.114, alpha: 1)
                                                               : UIColor(red: 0.992, green: 0.992, blue: 0.996, alpha: 1) }),
                Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(red: 0.031, green: 0.035, blue: 0.043, alpha: 1)
                                                               : UIColor(red: 0.929, green: 0.937, blue: 0.945, alpha: 1) }),
            ],
            startPoint: .top, endPoint: .bottom
        )
        .ignoresSafeArea()
    }
}

extension View {
    /// The first page over everything, the whole screen (the whole window on the Mac). Only its two buttons close it.
    func welcomePage(isPresented: Binding<Bool>) -> some View {
        fullScreenCover(isPresented: isPresented) { WelcomeView() }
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
    @Environment(\.horizontalSizeClass) private var size

    var body: some View {
        if space.officialIdentity == nil {
            Section {
                // The phone: as wide as the group above. iPad, Mac: the width it has on the first page, under the group's
                // left edge (a bar across a Mac's 680-point column is a heavy black, or in dark a glaring white).
                AppleSignInButton { Task { await checker.check(.official) } }
                    .frame(maxWidth: size == .regular ? 320 : .infinity)
                    .frame(maxWidth: .infinity, alignment: .leading)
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
            // The first page, small: the icon, 登录 OneFlow, the button (a Form with the button alone in it left a band
            // of nothing under the title and the button against both edges). In a ScrollView so `macSheetFit` can size it.
            ScrollView {
                VStack(spacing: 0) {
                    WelcomeMark(size: 64)
                    Text("登录 OneFlow")
                        .font(.title2.weight(.semibold))
                        .padding(.top, 16)
                        .accessibilityAddTraits(.isHeader)
                    Group {
                        if step == .start || isFailed {
                            AppleSignInButton(height: 44) { Task { await open() } }
                        } else {
                            // Where the button was, the state as it goes.
                            HStack(spacing: 6) {
                                if step == .connected {
                                    Image(systemName: "checkmark.circle.fill")
                                    Text("已连接 OneFlow 官方服务器")
                                } else {
                                    ProgressView().controlSize(.small)
                                    Text("正在连接…")
                                }
                            }
                            .foregroundStyle(step == .connected ? PF.ok : Color.secondary)
                            .frame(height: 44)
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("mac-first-state")
                        }
                    }
                    .frame(width: 280)
                    .padding(.top, 24)
                    // Only what went wrong, in red.
                    Group {
                        if case .failed(let why) = step {
                            Text(why).font(.footnote).foregroundStyle(.red).accessibilityIdentifier("mac-first-failed")
                        } else if step == .start {
                            OfficialFailure()
                        }
                    }
                    .multilineTextAlignment(.center)
                    .padding(.top, 10)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 32)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .scrollBounceBehavior(.basedOnSize)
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
