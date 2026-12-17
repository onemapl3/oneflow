import SwiftUI


extension OriginStatus {
    /// The dot beside the line: 青瓷 when it can be changed, orange when a card is to be put in, red when the server cannot
    /// be reached, grey when the device is off.
    var tint: Color {
        switch self {
        case .local, .online: return PF.ok
        case .volumeUnmounted: return .orange
        case .serverUnreachable: return .red
        case .offline: return .secondary
        }
    }
}

/// Where a remote project is and how it is reached, as the first row of its page (scrolls with it, never pinned).
struct RemoteOriginLine: View {
    let status: OriginStatus
    var pendingCount: Int = 0
    var syncingPending: Bool = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Circle().fill(dotColor).frame(width: 7, height: 7)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            Text(lineText)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .numbers()
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("remote-origin-status")
    }

    private var dotColor: Color {
        if pendingCount > 0 { return syncingPending ? PF.ok : .orange }
        return status.tint
    }

    private var lineText: String {
        guard pendingCount > 0 else { return status.detailLine }
        if syncingPending {
            let who = status.originLabel.isEmpty ? "源设备" : status.originLabel
            return "\(who) · 正在同步 \(pendingCount) 项修改…"
        }
        switch status {
        case let .offline(name, _, _):
            return "\(name) 离线 · 有 \(pendingCount) 项修改待同步，上线后自动补传"
        case .serverUnreachable:
            return "\(Way.after("连不上")) · 有 \(pendingCount) 项修改待同步"
        default:
            return "\(status.detailLine) · 有 \(pendingCount) 项修改待同步"
        }
    }
}

struct RemoteTransferBar: View {
    /// Its own side margins (a page); off where the bar sits in a row that has them already (the viewer's buttons).
    var padded = true
    @ObservedObject private var space = SpaceSync.shared

    var body: some View {
        Group {
            if let t = space.activeTransfer, t.kind == .original {
                VStack(alignment: .leading, spacing: 6) {
                    Text(t.summaryLine)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .numbers()
                    if let f = Self.fraction(t) {
                        ProgressView(value: f).tint(Color.accentColor)
                    } else {
                        ProgressView().progressViewStyle(.linear).tint(Color.accentColor)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .frame(maxWidth: 520)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, padded ? 16 : 0)
                .padding(.bottom, padded ? 6 : 0)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("remote-transfer-bar")
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.snappy, value: space.activeTransfer?.id)
    }

    private static func fraction(_ t: ActiveTransferInfo) -> Double? {
        if t.bytesTotal > 0 { return min(1, Double(t.bytesDone) / Double(t.bytesTotal)) }
        if t.totalCount > 1 { return min(1, Double(t.doneCount) / Double(t.totalCount)) }
        return nil
    }
}

enum RemoteDownload {
    /// What a 下载原片 did, said as it is: 「已保存原片 IMG_001.JPG（12.4 MB）到系统「照片」」, 「已保存 3 张原片到「导出」（共 42.6 MB）」.
    static func message(_ o: SpaceSync.DownloadOutcome, folder: URL?) -> String {
        let place = folder.map { "「\($0.lastPathComponent)」" } ?? "系统「照片」"
        guard o.saved > 0 else {
            return "没能下载原片" + (o.errorMessage.map { "：\($0)" } ?? "")
        }
        let size = ByteCountFormatter.string(fromByteCount: o.totalBytes, countStyle: .file)
        var s: String
        if o.saved == 1, let name = o.savedFilenames.first {
            s = "已保存原片 \(name)（\(size)）到\(place)"
        } else {
            s = "已保存 \(o.saved) 张原片到\(place)（共 \(size)）"
        }
        if o.failed > 0 {
            s += "，\(o.failed) 张没能下载" + (o.errorMessage.map { "：\($0)" } ?? "")
        }
        return s
    }
}
