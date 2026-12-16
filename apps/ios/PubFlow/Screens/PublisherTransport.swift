import SwiftUI
import UIKit


struct TransportPage: View {
    var body: some View {
        Form { TransportSections() }
            .navigationTitle("传送方式")
            .navigationBarTitleDisplayMode(.inline)
    }
}

struct TransportSections: View {
    @ObservedObject private var cloud = CloudSync.shared
    @ObservedObject private var checker = RouteChecker.shared
    @ObservedObject private var book = PublisherBook.shared
    @EnvironmentObject private var router: Router
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Section {
            ForEach(OffNetworkRoute.allCases) { r in
                RouteOptionRow(route: r, selected: cloud.effective == r) {
                    cloud.choose(r)
                    Task { await Machine.shared.refresh(force: true) }
                }
            }
        } header: {
            Text("不在同一 Wi-Fi 网络时")
        } footer: {
            Text("在同一 Wi‑Fi 时直接传送，不经过这两种方式。")
        }
        .task { await checker.check(cloud.effective) }
        // Back from the system's 设置 (where iCloud is signed in to): looked at again, without a button for it.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await checker.check(cloud.effective) } }
        }
        if cloud.effective == .icloud { icloudSection }
        if cloud.effective == .server { serverSection }
    }

    // MARK: iCloud 同步

    /// iCloud cannot be signed in to from an app (it is the system's), so what is said is whether this device can use it, and
    /// where to go when it cannot. A 发布机 seen in the iCloud is on the same Apple account, by what iCloud is: one account's
    /// private space.
    private var icloudSection: some View {
        Section {
            Text("本机 iCloud · " + accountText.0)
                .foregroundStyle(accountText.1)
                .accessibilityIdentifier("icloud-account")
            if cloud.account == .noAccount {
                Button("去系统设置登录") { openSettings() }
                    .accessibilityIdentifier("icloud-open-settings")
            }
            ForEach(cloud.found.values.sorted { $0.name < $1.name }, id: \.id) { f in
                LabeledContent("「\(f.name)」") {
                    Text(f.serverOnly ? "只走自建服务器" : seenText(f))
                        .foregroundStyle(!f.serverOnly && isThere(f) ? PF.ok : Color.orange)
                }
                .accessibilityIdentifier("icloud-found")
            }
        } header: {
            Text("iCloud 同步")
        } footer: {
            Text(icloudNote).accessibilityIdentifier("icloud-note")
        }
    }

    /// The one line under it, by what is wrong, if anything.
    private var icloudNote: String {
        switch cloud.account {
        case .noAccount?: return "发布机上也要登录同一个 Apple 账户。"
        case .restricted?: return "此设备限制使用 iCloud，无法经 iCloud 同步传送。"
        case .unavailable?: return "请检查网络后，从上方重新进入此页。"
        default:
            if cloud.found.isEmpty { return "尚未看到发布机。请在发布机上打开 OneFlow，并登录同一个 Apple 账户。" }
            return "能看到发布机，说明\(Dev.bare)与它登录的是同一个 Apple 账户。"
        }
    }

    private var accountText: (String, Color) {
        switch cloud.account {
        case .available?: return ("已登录", PF.ok)
        case .noAccount?: return ("未登录", .orange)
        case .restricted?: return ("受限制", .orange)
        case .unavailable?: return ("暂时连不上", .red)
        case nil: return ("正在检查…", .secondary)
        }
    }

    private func isThere(_ f: CloudRelay.Found) -> Bool {
        f.seen.map { Date().timeIntervalSince($0) < CloudWire.onlineWithin } ?? false
    }

    private func seenText(_ f: CloudRelay.Found) -> String {
        guard let s = f.seen else { return "未知" }
        return isThere(f) ? "在线 · " + Machine.ago(s) : "最后出现 " + Machine.ago(s)
    }

    private func openSettings() {
        if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
    }

    // MARK: 自建服务器

    /// The servers this phone is paired with, one address each.
    private var servers: [PairedPublisher] {
        var seen = Set<String>()
        return book.saved.publishers.filter { $0.isServer || $0.twin != nil }.filter { seen.insert(RelayAddress.label($0.relay)).inserted }
    }

    private var serverSection: some View {
        Section {
            if servers.isEmpty {
                LabeledContent("服务器地址", value: Relay.builtIn != nil && book.saved.publishers.isEmpty ? "已内置" : "未配置")
                    .accessibilityIdentifier("server-address")
            } else {
                ForEach(servers) { p in
                    LabeledContent("「\(p.name)」", value: RelayAddress.label(p.relay))
                        .accessibilityIdentifier("server-address")
                }
            }
            Button("扫码配对或填写服务器地址") { router.pairing = PairStart(server: true) }
                .accessibilityIdentifier("server-setup")
            RouteStatusView(status: checker.status)
            Button("测试连接") { Task { await checker.check(.server) } }
                .accessibilityIdentifier("server-test")
        } header: {
            Text("自建服务器")
        }
    }
}
