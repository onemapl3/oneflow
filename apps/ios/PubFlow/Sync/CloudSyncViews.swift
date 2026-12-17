import SwiftUI
import UIKit

struct CloudSyncSection: View {
    @ObservedObject private var cloud = CloudSync.shared
    @ObservedObject private var checker = RouteChecker.shared

    var body: some View {
        Section {
            ForEach(OffNetworkRoute.choices) { r in
                RouteOptionRow(route: r, selected: cloud.effective == r) { cloud.choose(r) }
            }
            RouteStatusView(status: checker.status)
            Button("设置引导") { AppObjects.router?.routeGuide = true }
                .accessibilityIdentifier("route-guide")
        } header: {
            Text("不在同一 Wi-Fi 网络时")
        } footer: {
            Text("\(Dev.bare)与发布机连接同一 Wi-Fi 网络时，始终直接传送，不经过 iCloud 或服务器，无需设置。")
        }
        .task { await checker.check(cloud.effective) }
    }

}

/// An option of the three: the title, what it is and what has to be ready in small print, and whether it is the one chosen.
struct RouteOptionRow: View {
    let route: OffNetworkRoute
    let selected: Bool
    var recommended = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected ? PF.track : Color.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(route.title).foregroundStyle(.primary)
                        if recommended {
                            Text("推荐").font(.caption).foregroundStyle(PF.track)
                        }
                    }
                    Text(route.detail())
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("route-" + route.rawValue)
    }
}

/// Whether the way chosen works: 可用, or what is wrong, with the button that goes to the step that fixes it.
struct RouteStatusView: View {
    let status: RouteStatus
    /// Closes the page it is on first (the guide), so the next one can open.
    var before: () -> Void = {}

    var body: some View {
        switch status {
        case .none:
            EmptyView()
        case .checking:
            Text("正在检查…")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("route-state")
        case .ok(let text):
            Self.said(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("route-state")
        case let .problem(text, fix):
            VStack(alignment: .leading, spacing: 6) {
                Text(text)
                    .font(.footnote)
                    .foregroundStyle(Color.red)
                    .accessibilityIdentifier("route-state")
                if let fix { RouteFixButton(fix: fix, before: before) }
            }
        }
    }
}

extension RouteStatusView {
    /// 「已连接」 at its start in 青瓷 (UI-SPEC 状态色), the rest as it is.
    static func said(_ text: String) -> Text {
        let lead = "已连接"
        guard text.hasPrefix(lead) else { return Text(text) }
        return Text(lead).foregroundStyle(PF.ok) + Text(text.dropFirst(lead.count))
    }
}

/// The step that fixes a problem: the system's settings, or 添加发布机 to pair a server.
struct RouteFixButton: View {
    let fix: RouteFix
    var before: () -> Void = {}

    var body: some View {
        switch fix {
        case .systemSettings:
            Button("打开系统设置") {
                if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
            }
            .font(.footnote.weight(.semibold))
            .accessibilityIdentifier("route-fix-settings")
        case .pairServer:
            Button("配对自建服务器") {
                before()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { AppObjects.router?.pairing = PairStart() }
            }
            .font(.footnote.weight(.semibold))
            .accessibilityIdentifier("route-fix-pair")
        }
    }
}

/// 设置引导, in a build without the official relay (one with it asks on the first page, `WelcomeView`, and shows 设置 →
/// 传送方式 for this, `TransportSheet`): brought to the person when the first 发布机 is paired, and from 设置 and the 发布 page.
/// It says in a sentence or two where a 发布稿 goes when the 发布机 is not on the same Wi-Fi network, has them choose one of
/// two, and looks at the one chosen at once. A person with no server of their own is pointed to iCloud 同步.
struct RouteGuideView: View {
    @ObservedObject private var cloud = CloudSync.shared
    @ObservedObject private var checker = RouteChecker.shared
    @ObservedObject private var book = PublisherBook.shared
    @Environment(\.dismiss) private var dismiss
    @State private var draft: OffNetworkRoute?
    /// Why it was opened, when it was opened from a post a 发布机 did not come for.
    @State private var note = AppObjects.router?.guideNote

    /// A server of the person's own is paired already (or one is built in).
    private var hasServer: Bool {
        book.saved.publishers.contains { $0.isServer || $0.twin != nil } || (book.saved.publishers.isEmpty && Relay.builtIn != nil)
    }

    var body: some View {
        NavigationStack {
            List {
                if let note {
                    Section {
                        ForEach(note.reasons, id: \.self) { Text($0) }
                    } header: {
                        Text(note.title)
                    }
                    .font(.subheadline)
                    .accessibilityIdentifier("route-guide-reasons")
                }
                Section {
                    Text("\(Dev.bare)与发布机连接同一 Wi-Fi 网络时，发布稿直接传送，不经过 iCloud 或服务器，无需设置。")
                    Text("不在同一 Wi-Fi 网络时，发布稿需要经由 iCloud 或你自己的服务器才能到达发布机。请选择其中一种。")
                }
                .font(.subheadline)
                Section {
                    ForEach(OffNetworkRoute.choices) { r in
                        RouteOptionRow(route: r, selected: draft == r, recommended: r == OffNetworkRoute.recommended && !hasServer) {
                            draft = r
                            Task { await checker.check(r) }
                        }
                    }
                } header: {
                    Text("传送方式")
                } footer: {
                    if !hasServer { Text("没有自己的服务器时，推荐选择 iCloud 同步。") }
                }
                if draft != nil, checker.status != .none {
                    Section {
                        RouteStatusView(status: checker.status, before: { dismiss() })
                        if checker.status.isProblem {
                            Button("重新检查") { Task { await checker.check(draft) } }
                                .font(.footnote.weight(.semibold))
                                .accessibilityIdentifier("route-recheck")
                        }
                    } header: {
                        Text("检查结果")
                    }
                }
            }
            .navigationTitle("设置引导")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("稍后再选") { dismiss() }.accessibilityIdentifier("route-later") }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        if let draft { cloud.choose(draft) }
                        dismiss()
                    }
                    .disabled(draft == nil)
                    .accessibilityIdentifier("route-done")
                }
            }
            .task {
                if draft == nil { draft = cloud.effective ?? (hasServer ? .server : .icloud) }
                await checker.check(draft)
            }
            .onDisappear { AppObjects.router?.guideNote = nil }
        }
    }
}
