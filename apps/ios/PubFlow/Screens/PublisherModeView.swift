import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

struct PublisherModeView: View {
    @ObservedObject private var mode = PublisherMode.shared
    @ObservedObject private var host = PublisherHost.shared
    @ObservedObject private var setup = DeviceSetup.shared
    @ObservedObject private var runner = PublisherMode.shared.runner
    @ObservedObject private var cloud = CloudSync.shared
    @ObservedObject private var relay = PublisherHost.shared.relay
    @ObservedObject private var screen = StandbyScreen.shared
    @State private var pairingPhone = false
    #if PUBFLOW_TESTING
    @State private var confirmLive = false
    #endif
    @State private var removing: HostPhone?
    @State private var checking = false
    @State private var name = PublisherHost.shared.name

    var body: some View {
        Form {
            Section {
                BrandToggle(isOn: Binding(get: { mode.enabled }, set: { on in Task { await mode.setEnabled(on) } })) {
                    Text("当发布机")
                }
                // The whole row turns it on or off, not only the switch (a tap at the row's middle did nothing).
                .contentShape(Rectangle())
                .onTapGesture { Task { await mode.setEnabled(!mode.enabled) } }
                .accessibilityIdentifier("publisher-mode-toggle")
                if mode.enabled {
                    LabeledContent("状态", value: mode.statusText)
                        .accessibilityIdentifier("publisher-mode-status")
                    if let last = mode.lastResult {
                        LabeledContent("上一次", value: last)
                    }
                }
            } footer: {
                Text("开启后，\(Dev.thisModel)接收已配对手机交来的朋友圈和小红书发布稿，在本机自动完成填写。")
            }

            Section {
                if !mode.enabled {
                    Text("开启后从这些途径接收：iCloud · 自建服务器")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("publisher-listening-off")
                } else if host.running {
                    Text(cloud.listeningLine(server: serverListening))
                        .accessibilityIdentifier("publisher-listening")
                } else {
                    Text("尚未开始接收")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("publisher-listening")
                }
            } header: {
                Text("接收途径")
            } footer: {
                Text("经 iCloud 或自建服务器交来的发布稿都会收下，同一条稿只发一次，无需选择。")
            }

            #if PUBFLOW_TESTING
            Group {
                Section {
                    Picker("发布方式", selection: Binding(get: { mode.publish }, set: { new in
                        if new == .live { confirmLive = true } else { mode.publish = .dry }
                    })) {
                        ForEach(PublisherMode.Publish.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("publisher-mode-publish")
                } header: {
                    Text("发布方式")
                } footer: {
                    Text("试运行：填写完成后停在发布按钮前，不发出。正式发布：填写完成后直接发布。")
                }
            }
            #endif

            checklist

            Section {
                ForEach(host.phones) { phone in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(phone.name)
                        Text(phoneDetail(phone)).font(.caption).foregroundStyle(.secondary)
                    }
                    .swipeActions {
                        Button("移除", role: .destructive) { removing = phone }
                    }
                }
                Button {
                    pairingPhone = true
                } label: {
                    Label("添加手机", systemImage: "plus")
                }
                .disabled(!host.running)
                .accessibilityIdentifier("publisher-mode-add-phone")
            } header: {
                Text("已配对的手机")
            } footer: {
                Text(host.running ? "在手机上打开 OneFlow，进入「设置 → 发布机 → 添加发布机」，扫描本机显示的二维码。手机与本机需连接同一 Wi-Fi 网络。"
                                  : "开启「当发布机」后可添加手机。")
            }

            Section {
                TextField("发布机名称", text: $name)
                    .onSubmit { host.name = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? host.name : name }
            } header: {
                Text("名称")
            } footer: {
                Text("显示在已配对手机的发布机列表中。")
            }

            if mode.enabled {
                Section {
                    Button("进入待命") { mode.standby = true }
                        .accessibilityIdentifier("publisher-mode-standby")
                    RowSwitch(title: "待命时自动锁定", isOn: $screen.locksOnStandby) { Text("待命时自动锁定") }
                        .accessibilityIdentifier("publisher-standby-locks")
                } footer: {
                    Text(screen.locksOnStandby ? "待命时照常自动锁定、屏幕熄灭；锁定期间收不到发布稿，解锁并回到 OneFlow 后接着处理。"
                                               : "待命时屏幕全黑、亮度最低且不锁定，收到发布稿时亮起处理，完成后回到暗屏。")
                }
            }
        }
        .navigationTitle("当发布机")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $pairingPhone) { PhonePairingSheet() }
        #if PUBFLOW_TESTING
        .confirmationDialog("切换为正式发布？", isPresented: $confirmLive, titleVisibility: .visible) {
            Button("正式发布", role: .destructive) { mode.publish = .live }
            Button("取消", role: .cancel) {}
        } message: {
            Text("收到的发布稿将在填写完成后直接发出。")
        }
        #endif
        .confirmationDialog("移除「\(removing?.name ?? "")」？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            titleVisibility: .visible) {
            Button("移除", role: .destructive) {
                if let p = removing { host.revoke(p.id) }
                removing = nil
            }
        } message: {
            Text("这台手机将不能再向本机交稿。")
        }
        .task { await refreshChecks() }
    }

    // MARK: 检查清单

    private var checklist: some View {
        Section {
            systemRow
            loopbackRow
            pairingRow
            pairingDetail
            servicesRow
            photosRow
            CheckRow(title: "微信", value: mode.installed("weixin") ? "已安装" : "未安装", ok: mode.installed("weixin"))
            CheckRow(title: "小红书", value: mode.installed("xhsdiscover") ? "已安装" : "未安装", ok: mode.installed("xhsdiscover"))
            CheckRow(title: "电源", value: mode.powered ? "已接通" : "未接通", ok: mode.powered)
            CheckRow(title: "屏幕方向", value: mode.upright ? "竖放" : "请竖放", ok: mode.upright)
            serverRow
        } header: {
            Text("检查清单")
        } footer: {
            Text("设备锁定后无法发布，请接通电源并竖放。微信、小红书需在本机登录要发布的账号。手机与本机不在同一 Wi-Fi 网络时，稿件经自建服务器或 iCloud 同步传送；使用 iCloud 同步时，本机也需在「设置」中选择「iCloud 同步」。")
        }
    }

    /// 接收途径's server part, from the same link as `serverRow`.
    private var serverListening: String {
        switch relay.connection {
        case .online: return "自建服务器已连接"
        case .connecting: return "正在连接自建服务器"
        case .unreachable: return "自建服务器未连接"
        case .disabled: return "自建服务器已关闭"
        case .unconfigured: return "未配置自建服务器"
        }
    }

    /// The 自建服务器 this iPad takes jobs from when phones are not on its Wi-Fi network: whether it is reached, and why not.
    private var serverRow: some View {
        let ok: Bool?
        switch relay.connection {
        case .online: ok = true
        case .unreachable: ok = false
        default: ok = nil
        }
        return CheckRow(title: "自建服务器", value: relay.connection.text, ok: ok)
            .accessibilityIdentifier("publisher-mode-server")
    }

    private var systemRow: some View {
        let ok = setup.isSupported
        let os = UIDevice.current.systemName
        let value: String = ok ? "\(os) \(UIDevice.current.systemVersion)" : "需要 \(os) 27 或更高版本"
        return CheckRow(title: "系统", value: value, ok: ok)
    }

    private var loopbackRow: some View {
        let on = mode.loopbackOn
        let fix: String? = on || !setup.isSupported ? nil : "开启"
        return CheckRow(title: "本机回环", value: setup.loopback.label, ok: on, fix: fix) {
            Task { await mode.turnLoopbackOn() }
        }
    }

    private var pairingRow: some View {
        let paired = mode.devicePaired
        let fix: String? = paired || !setup.isSupported ? nil : "配对"
        return CheckRow(title: "设备配对", value: paired ? "已配对" : "未配对", ok: paired, fix: fix) {
            mode.startDevicePairing()
        }
    }

    @ViewBuilder private var pairingDetail: some View {
        if let pin = mode.devicePIN {
            VStack(spacing: 6) {
                Text(pin).font(.system(size: 44, weight: .semibold, design: .monospaced))
                Text("在「设置 → 隐私与安全性 → 开发者模式」中选择 OneFlow，输入此配对码。")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        } else if let note = mode.devicePairNote {
            Text(note).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var servicesRow: some View {
        let reach = mode.deviceReachable
        let value: String
        if let reach { value = reach ? "可用" : "不可用" } else { value = checking ? "正在检查…" : "未检查" }
        let fix: String? = !setup.isSupported || checking ? nil : "检查"
        return CheckRow(title: "开发者服务", value: value, ok: reach, fix: fix) {
            Task { await check() }
        }
    }

    private var photosRow: some View {
        let ok = mode.photosAllowed
        return CheckRow(title: "相册", value: ok ? "已允许" : "未允许", ok: ok, fix: ok ? nil : "允许") {
            Task {
                _ = await mode.askPhotos()
                refresh()
            }
        }
    }

    @State private var tick = 0
    private func refresh() { tick += 1 }

    private func refreshChecks() async {
        UIDevice.current.isBatteryMonitoringEnabled = true
        if setup.isSupported, mode.deviceReachable == nil, mode.devicePaired { await check() }
    }

    private func check() async {
        checking = true
        await mode.checkDevice()
        checking = false
    }

    private func phoneDetail(_ p: HostPhone) -> String {
        guard let used = p.lastUsed else { return p.model }
        return p.model + " · 最近使用 " + used.formatted(.relative(presentation: .named))
    }
}

/// The row in 设置 → 发布机 that opens this page.
struct PublisherModeRow: View {
    @ObservedObject private var mode = PublisherMode.shared

    var body: some View {
        LabeledContent {
            Text(mode.enabled ? mode.statusText : "未开启")
        } label: {
            Label("当发布机", systemImage: "ipad.landscape.and.iphone")
        }
    }
}

/// The standby page over everything while this iPad is the 发布机, and back to being it after a relaunch.
struct PublisherStandbyCover: ViewModifier {
    @ObservedObject private var mode = PublisherMode.shared

    func body(content: Content) -> some View {
        content
            .fullScreenCover(isPresented: $mode.standby) { PublisherStandbyView() }
            .onAppear {
                guard PublisherMode.offered else { return }
                mode.resumeIfEnabled()
            }
            #if PUBFLOW_TESTING
            .overlay(alignment: .topLeading) { ScreenProbe() }
            #endif
    }
}

#if PUBFLOW_TESTING
/// Test packages only: how the screen stands off the standby page (kept from locking or not), for a check to read. Not seen,
/// not tappable.
private struct ScreenProbe: View {
    @ObservedObject private var screen = StandbyScreen.shared

    var body: some View {
        Color.clear.frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .accessibilityElement()
            .accessibilityLabel("屏幕")
            .accessibilityValue(screen.line)
            .accessibilityIdentifier("pf-screen")
    }
}
#endif

/// One checklist line: what, how it stands, and the fix when there is one.
struct CheckRow: View {
    let title: String
    let value: String
    let ok: Bool?
    var fix: String? = nil
    /// The value on one line, cut short with … when it is long (an account name).
    var singleLine = false
    var perform: () -> Void = {}

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: ok == true ? "checkmark.circle.fill" : ok == false ? "exclamationmark.circle.fill" : "circle.dashed")
                .foregroundStyle(ok == true ? PF.ok : ok == false ? Color.orange : Color.secondary)
            Text(title).lineLimit(1).fixedSize()
            Spacer(minLength: 8)
            Text(value).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                .lineLimit(singleLine ? 1 : nil).truncationMode(.tail)
            if let fix {
                Button(fix, action: perform).buttonStyle(.bordered).controlSize(.small).lineLimit(1).fixedSize()
            }
        }
        // The whole line does what its button does, not only the button at its end.
        .contentShape(Rectangle())
        .onTapGesture { if fix != nil { perform() } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(fix != nil ? .isButton : [])
    }
}

/// 添加手机: the code and its QR code; once a phone claims it, who it is and the check digits to compare, 允许 / 拒绝.
struct PhonePairingSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var host = PublisherHost.shared
    @ObservedObject private var mode = PublisherMode.shared
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                if let p = host.pairing {
                    content(p)
                } else if let problem {
                    Text(problem).foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("添加手机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
        }
        .task { issue() }
    }

    @ViewBuilder private func content(_ p: HostPairing) -> some View {
        switch p.state {
        case "pending":
            Text("「\(p.phoneName ?? "手机")」请求配对").font(.title3.weight(.semibold))
            Text(p.check ?? "").font(.system(size: 56, weight: .semibold, design: .monospaced))
                .accessibilityIdentifier("phone-pair-check")
            Text("请确认手机上显示的核对码与此一致。").foregroundStyle(.secondary)
            HStack(spacing: 16) {
                Button("拒绝", role: .destructive) { host.deny() }.buttonStyle(.bordered)
                Button("允许") { host.approve() }.buttonStyle(.borderedProminent).tint(PF.ok)
                    .accessibilityIdentifier("phone-pair-approve")
            }
        case "approved", "done":
            Image(systemName: "checkmark.circle.fill").font(.system(size: 48)).foregroundStyle(PF.ok)
            Text("已配对「\(p.phoneName ?? "手机")」").font(.title3.weight(.semibold))
            Button("完成") { dismiss() }.buttonStyle(.borderedProminent).tint(PF.ok)
        case "denied":
            Text("已拒绝本次配对").font(.title3.weight(.semibold))
            Button("重新生成配对码") { issue() }
        case "expired":
            Text("配对码已过期").font(.title3.weight(.semibold))
            Button("重新生成配对码") { issue() }
        default:
            if let link = mode.pairLink(p), let qr = QRImage.make(link.absoluteString) {
                Image(uiImage: qr).interpolation(.none).resizable().scaledToFit().frame(width: 240, height: 240)
                    .accessibilityLabel("配对二维码")
            }
            Text(PairCode.display(p.code)).font(.system(size: 34, weight: .semibold, design: .monospaced))
                .accessibilityIdentifier("phone-pair-code")
            Text("在手机上打开 OneFlow，进入「设置 → 发布机 → 添加发布机」，扫描二维码或输入配对码。")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
            Text("有效期至 \(p.expires.formatted(date: .omitted, time: .shortened))").font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func issue() {
        do {
            problem = nil
            try host.newPairing()
        } catch {
            problem = "没能生成配对码：\(error.localizedDescription)"
        }
    }
}

enum QRImage {
    static func make(_ text: String) -> UIImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8)
        f.correctionLevel = "M"
        guard let out = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)),
              let cg = CIContext().createCGImage(out, from: out.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

struct PublisherStandbyView: View {
    @ObservedObject private var mode = PublisherMode.shared
    @ObservedObject private var runner = PublisherMode.shared.runner
    @ObservedObject private var screen = StandbyScreen.shared

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { screen.wake() }
                .accessibilityElement()
                .accessibilityLabel("OneFlow 发布机待命")
                .accessibilityValue(mode.statusText + "；" + screen.line)
                .accessibilityAddTraits(.isButton)
                .accessibilityIdentifier("standby-screen")
            if screen.look == .dark {
                DimLine(text: dimText)
            } else {
                VStack(spacing: 10) {
                    Group {
                        Text("OneFlow 发布机").font(.headline)
                        Text(mode.statusText).accessibilityIdentifier("standby-status")
                        if let last = mode.lastResult { Text("上一次：\(last)").font(.footnote) }
                        if screen.lowBattery, !isWorking, !screen.locksOnStandby {
                            Text("电量低且未接电源：屏幕照常自动锁定，接上电源后回到 OneFlow 接着领").font(.footnote)
                        } else if screen.locksOnStandby, !isWorking {
                            Text("待命时自动锁定：锁定期间收不到发布稿，解锁后回到 OneFlow 接着领").font(.footnote)
                        }
                    }
                    .allowsHitTesting(false)
                    Button("退出待命") { mode.standby = false }
                        .buttonStyle(.bordered)
                        .padding(.top, 12)
                        .accessibilityIdentifier("standby-exit")
                }
                .foregroundStyle(Color(white: isWorking ? 0.8 : 0.55))
                .multilineTextAlignment(.center)
                .padding(32)
            }
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .animation(.easeInOut(duration: 0.6), value: screen.look)
    }

    private var isWorking: Bool {
        if case .working = runner.state { return true }
        return false
    }

    /// The dark page's one line: waiting, or that something needs the person (tap for what).
    private var dimText: String {
        if screen.lowBattery { return "OneFlow 发布机 · 电量低" }
        if case .problem = runner.state { return "OneFlow 发布机 · 需要处理，轻点查看" }
        if mode.problem != nil { return "OneFlow 发布机 · 需要处理，轻点查看" }
        return "OneFlow 发布机 · 待命中"
    }
}

/// The dark standby page's line: small and dim, in a new place every minute (no part of the screen lit for long).
private struct DimLine: View {
    let text: String

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            GeometryReader { geo in
                let spot = Self.spot(context.date, in: geo.size)
                HStack(spacing: 6) {
                    Circle().fill(PF.ok.opacity(0.7)).frame(width: 5, height: 5)
                    Text(text).font(.caption2)
                }
                .foregroundStyle(Color(white: 0.4))
                .fixedSize()
                .position(spot)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Somewhere in the middle three fifths of the screen, a new place each minute.
    static func spot(_ date: Date, in size: CGSize) -> CGPoint {
        let minute = Int(date.timeIntervalSince1970 / 60)
        var g = UInt64(truncatingIfNeeded: minute) &* 6364136223846793005 &+ 1442695040888963407
        func next() -> CGFloat {
            g = g &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat((g >> 33) % 1000) / 1000
        }
        return CGPoint(x: size.width * (0.3 + 0.4 * next()), y: size.height * (0.2 + 0.6 * next()))
    }
}
