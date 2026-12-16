import SwiftUI

struct NewPostPlatforms: View {
    enum Kind: String, Identifiable {
        case photo, video, article
        var id: String { rawValue }

        var title: String {
            switch self {
            case .photo: return "新建图文"
            case .video: return "新建视频"
            case .article: return "新建文章"
            }
        }
        /// What the button that goes on does: the album for photos and a video, the page at once for an article.
        var next: String {
            switch self {
            case .photo: return "选照片"
            case .video: return "选视频"
            case .article: return "创建"
            }
        }
        var platforms: [Platform] {
            switch self {
            case .photo: return Platform.photo
            case .video: return Platform.video
            case .article: return Platform.article
            }
        }
        /// On the first time: the one platform this kind usually goes to.
        var first: Platform {
            switch self {
            case .photo, .video: return .xhs
            case .article: return .wx
            }
        }
        private var key: String { "newPostPlatforms." + rawValue }
        /// What was picked last time for this kind (kept on this device), else `first`.
        var remembered: Set<Platform> {
            let saved = (UserDefaults.standard.stringArray(forKey: key) ?? []).compactMap(Platform.init(rawValue:)).filter(platforms.contains)
            return saved.isEmpty ? [first] : Set(saved)
        }
        func remember(_ on: [Platform]) { UserDefaults.standard.set(on.map(\.rawValue), forKey: key) }

        func note(_ pl: Platform) -> String? {
            switch self {
            case .photo:
                return "最多 \(pl.limit) 张"
            case .video:
                return pl == .mo ? "仅复制文案，在微信里手动选视频发" : nil
            case .article:
                switch pl {
                case .xhs: return "图文笔记，至少 1 张图"
                case .x: return "长文，需要 X 会员"
                default: return nil
                }
            }
        }
    }

    let kind: Kind
    let onGo: ([Platform]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var on: Set<Platform>

    /// `prefer`: the platform the 发布 list is showing, when one is (made from there, it is the one meant).
    init(kind: Kind, prefer: Platform? = nil, onGo: @escaping ([Platform]) -> Void) {
        self.kind = kind
        self.onGo = onGo
        _on = State(initialValue: prefer.flatMap { kind.platforms.contains($0) ? [$0] : nil } ?? kind.remembered)
    }

    private var chosen: [Platform] { kind.platforms.filter(on.contains) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(kind.platforms) { pl in
                        RowSwitch(title: pl.label, isOn: Binding(get: { on.contains(pl) }, set: { v in if v { on.insert(pl) } else { on.remove(pl) } })) {
                            HStack(spacing: 10) {
                                PlatformMark(key: pl.rawValue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(pl.label)
                                    if let note = kind.note(pl) { Text(note).font(.footnote).foregroundStyle(.secondary).numbers() }
                                }
                            }
                        }
                        .accessibilityIdentifier("new-\(pl.rawValue)")
                    }
                }
            }
            .macSheetFit()
            .navigationTitle(kind.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(kind.next) {
                        onGo(chosen)
                        dismiss()
                    }
                    .disabled(chosen.isEmpty)
                    .accessibilityIdentifier("new-go")
                }
            }
        }
        // Tall enough for every platform of the kind and the line under them, no scrolling (photos: six). The Mac's: `macSheetFit`.
        #if !targetEnvironment(macCatalyst)
        .presentationDetents([.height(CGFloat(110 + 66 * kind.platforms.count)), .large])
        #endif
        .presentationBackground(Color(.systemGroupedBackground))
    }
}
