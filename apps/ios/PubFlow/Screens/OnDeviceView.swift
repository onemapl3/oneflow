import Photos
import SwiftUI
import UIKit

struct OnDeviceSetupView: View {
    @ObservedObject private var setup = DeviceSetup.shared
    @ObservedObject private var publisher = OnDevicePublisher.shared
    @ObservedObject private var accounts = LocalAccounts.shared
    @State private var readNote: String?
    @State private var checking = false
    @State private var readBusy = false
    @State private var wifi: Bool?
    @State private var tick = 0

    private var fake: Bool { PublisherRunner.fake }

    var body: some View {
        Form {
            Section {
                systemRow
                wifiRow
                loopbackRow
                pairingRow
                pairingDetail
                servicesRow
                servicesDetail
                photosRow
                CheckRow(title: "微信", value: publisher.installed("weixin") ? "已安装" : "未安装", ok: publisher.installed("weixin"))
                CheckRow(title: "小红书", value: publisher.installed("xhsdiscover") ? "已安装" : "未安装", ok: publisher.installed("xhsdiscover"))
                CheckRow(title: "屏幕方向", value: PublisherRunner.upright ? "竖放" : "请竖放", ok: PublisherRunner.upright)
            } header: {
                Text("准备")
            } footer: {
                if setup.isSupported, !setup.loopback.isOn {
                    Text("使用 Shadowrocket 时，请在「设置 › 其他」开启 10.7.0.1/32 回环路由。")
                }
            }
            Section {
                accountRow("xhs", "小红书")
                accountRow("mo", "微信")
                Button {
                    Task {
                        readBusy = true
                        readNote = nil
                        readNote = await publisher.readAccounts()
                        readBusy = false
                    }
                } label: {
                    HStack {
                        Text(accounts.seen.isEmpty ? "读取账号" : "重新读取")
                        Spacer()
                        if let line = publisher.reading {
                            Text(line).foregroundStyle(.secondary)
                        } else if readBusy {
                            Text(setup.checkStep.isEmpty ? "正在准备…" : setup.checkStep).foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(publisher.running || readBusy)
                .accessibilityIdentifier("on-device-read-accounts")
                if let readNote { Text(readNote).font(.footnote).foregroundStyle(.secondary) }
            } header: {
                Text("本机账号")
            } footer: {
                Text(Dev.keepStill).accessibilityIdentifier("on-device-keep-still")
            }
        }
        .navigationTitle("在本机发布")
        .navigationBarTitleDisplayMode(.inline)
        .task { RunNotice.requestFullAccess(); await refresh() }
    }

    // MARK: Rows

    private func accountRow(_ platform: String, _ title: String) -> some View {
        let pinned = accounts.pinned[platform]
        let seen = accounts.seen[platform]
        return HStack(spacing: 12) {
            PlatformMark(key: platform)
            Text(title)
            Spacer(minLength: 8)
            Text(pinned.map { "\($0.shown)（只发这个号）" } ?? seen?.shown ?? "还没读到")
                .foregroundStyle(.secondary).lineLimit(1)
            if pinned != nil {
                Button("取消") { accounts.pinned[platform] = nil }
                    .buttonStyle(.borderless)
            }
        }
        .accessibilityIdentifier("on-device-account-\(platform)")
    }

    private var systemRow: some View {
        let ok = setup.isSupported || fake
        return CheckRow(title: "系统", value: ok ? "\(Dev.model) \(UIDevice.current.systemVersion)" : "需要 iOS 27 或更高版本", ok: ok)
    }

    private var wifiRow: some View {
        CheckRow(title: "Wi‑Fi", value: wifi == nil ? "正在检查…" : wifi == true ? "已连接" : "未连接", ok: wifi)
    }

    private var loopbackRow: some View {
        let on = setup.loopback.isOn
        return CheckRow(title: "本机回环", value: setup.loopback.label, ok: on, fix: on || !setup.isSupported ? nil : "开启") {
            Task { await setup.loopback.ensureOn() }
        }
    }

    private var pairingRow: some View {
        CheckRow(title: "设备配对", value: setup.paired ? "已配对" : "未配对", ok: setup.paired,
                 fix: setup.paired || !setup.isSupported ? nil : "配对") {
            setup.startPairing()
        }
    }

    @ViewBuilder private var pairingDetail: some View {
        if !setup.pin.isEmpty {
            VStack(spacing: 6) {
                Text(setup.pin).font(.system(size: 44, weight: .semibold, design: .monospaced))
                Text("在「设置 → 隐私与安全性 → 开发者模式」中选择 OneFlow，输入此配对码。")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        } else if !setup.pairNote.isEmpty {
            Text(setup.pairNote).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var servicesRow: some View {
        let reach = setup.reachable
        let busy = checking || setup.checking
        let value = busy ? (setup.checkStep.isEmpty ? "正在检查…" : setup.checkStep) : reach.map { $0 ? "可用" : "不可用" } ?? "未检查"
        return CheckRow(title: "开发者服务", value: value, ok: busy ? nil : reach, fix: !setup.isSupported || busy ? nil : "检查") {
            Task { await check() }
        }
        .accessibilityIdentifier("on-device-check-services")
    }

    /// Under a failed check: what is wrong and what to do, in a sentence; the original words, as the system said them, under 详情.
    @ViewBuilder private var servicesDetail: some View {
        if !(checking || setup.checking), setup.reachable == false, !setup.checkNote.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(setup.checkNote).font(.footnote).foregroundStyle(.secondary)
                if setup.vpnBlocked {
                    Button("打开设置") { Loopback.openVPNSettings() }
                        .buttonStyle(.bordered).controlSize(.small)
                        .accessibilityIdentifier("on-device-open-vpn-settings")
                }
                if !setup.checkDetail.isEmpty {
                    DisclosureGroup("详情") {
                        Text(setup.checkDetail).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    .font(.footnote)
                }
            }
        }
    }

    private var photosRow: some View {
        _ = tick
        let ok = PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
        return CheckRow(title: "相册", value: ok ? "已允许" : "未允许（要选完全访问）", ok: ok, fix: ok ? nil : "允许") {
            Task {
                _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                tick += 1
            }
        }
    }

    private func refresh() async {
        wifi = await OnDevicePublisher.onWiFi()
        setup.refreshPaired()
        if setup.isSupported, setup.reachable == nil, setup.paired { await check() }
    }

    private func check() async {
        checking = true
        await setup.check()
        checking = false
    }
}
