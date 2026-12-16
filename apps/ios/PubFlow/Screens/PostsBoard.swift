import PhotosUI
import SwiftUI


extension Post {
    /// Where a post sorts: going out (or waiting for its time) first, then drafts, then the ones that did not go
    /// out, then the ones that went out.
    var standing: Int {
        if isActive { return 0 }
        if isDraft { return 1 }
        // Nothing went out, nothing to fix: with the drafts (it can be sent again), never with the failures.
        if dryRunDone || takenBack { return 1 }
        if shown?.failed == true { return 2 }
        return 3
    }

    var draftDate: String? {
        guard isDraft else { return nil }
        let f = DateFormatter()
        f.dateFormat = "MM-dd"
        return f.string(from: created)
    }
}

extension Array where Element == Post {
    /// By standing, the newest first within each.
    var sortedForRow: [Post] { sorted { ($0.standing, $1.created) < ($1.standing, $0.created) } }
}

extension Draft {
    func posts(_ pl: Platform? = nil) -> [Post] {
        let order = isArticle ? Platform.article : Platform.allCases
        let rank = { (p: Platform) in order.firstIndex(of: p) ?? order.count + (Platform.allCases.firstIndex(of: p) ?? 0) }
        return targets.filter { pl == nil || $0.platform == pl }
            .sorted { rank($0.platform) < rank($1.platform) }
            .map { post($0) }
    }

    /// Where a 发布稿 sorts (as `Post.standing`, over the platforms shown): one going out puts it first; one still to go,
    /// next; then one that did not go; all out last.
    func standing(_ pl: Platform? = nil) -> Int { posts(pl).map(\.standing).min() ?? 3 }

    /// When the last of its platforms went out (or it was made).
    var lastAt: Date { targets.compactMap { $0.last?.at }.max() ?? created }

    var name: String? {
        for c in [caption] + targets.compactMap(\.caption) {
            for text in [c.title, c.body] {
                let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
                if let line { return line }
            }
        }
        return nil
    }
}

struct PostsBoard: View {
    enum Scope: Hashable {
        /// Every project's 发布稿 (the 发布 tab), a section per project.
        case all
        /// One project's, a section per collection.
        case project(UUID)
        /// One collection's.
        case collection(UUID, UUID)
    }

    let scope: Scope
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var toaster: Toaster
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var router: Router
    @State private var macTrailing: CGFloat?
    @State private var asking: NewPostPlatforms.Kind?
    /// Picked in `asking`: what to make next, once that sheet is gone.
    @State private var making: NewPostPlatforms.Kind?
    /// The platforms the new 发布稿 goes to, picked in `asking`.
    @State private var newPlatforms: [Platform] = []
    @State private var newPhotos = false
    @State private var photoPicks: [PhotosPickerItem] = []
    @State private var newVideo = false
    @State private var videoPick: PhotosPickerItem?
    /// The Mac: the same two from files (`PhotoFiles`), not the Photos app.
    @State private var newPhotoFiles = false
    @State private var newVideoFile = false
    /// Nil: every platform.
    @State private var platform: Platform?
    @State private var editMode: EditMode = .inactive
    /// Picked 发布稿 (drafts' ids).
    @State private var selection: Set<UUID> = []
    @State private var draftsOnly = false
    @State private var confirming = false
    @State private var publishing: Batch?
    @AppStorage("postsSort") private var sort: Sort = .time

    enum Sort: String, CaseIterable, Identifiable {
        case time = "时间"
        case name = "稿名"
        var id: String { rawValue }
        var title: String { "按" + rawValue }
    }

    struct Batch: Identifiable {
        let id = UUID()
        let pid: UUID
        /// Platforms' ids.
        let posts: [UUID]
    }

    struct Entry: Identifiable {
        let pid: UUID
        let draft: Draft
        var id: UUID { draft.id }
    }

    /// One section: a project (in 发布) or a collection (in a project).
    struct Shelf: Identifiable {
        let id: String
        let title: String?
        let rank: Int
        var open: [Entry] = []
        var sent: [Entry] = []
    }

    private var entries: [Entry] {
        switch scope {
        case .all:
            return store.allProjects.flatMap { p in p.drafts.map { Entry(pid: p.id, draft: $0) } }
        case .project(let pid):
            return (store.project(pid)?.drafts ?? []).map { Entry(pid: pid, draft: $0) }
        case .collection(let pid, let cid):
            return (store.project(pid)?.drafts(of: cid) ?? []).map { Entry(pid: pid, draft: $0) }
        }
    }

    private func shelves(_ all: [Entry]) -> [Shelf] {
        let shown = platform.map { pl in all.filter { $0.draft.target(on: pl) != nil } } ?? all
        var out: [String: Shelf] = [:]
        for e in shown {
            let key: String, title: String?, rank: Int
            switch scope {
            case .all:
                // The 发布稿 of 新建 first, under no project's name.
                let p = store.project(e.pid)
                let inbox = p?.inbox == true
                key = e.pid.uuidString
                if inbox {
                    title = nil
                } else if let p, let orig = p.origin {
                    title = "\(p.name) · 在 \(orig.deviceName) 上"
                } else {
                    title = p?.name
                }
                rank = inbox ? -1 : store.allProjects.firstIndex { $0.id == e.pid } ?? 0
            case .project:
                let p = store.project(e.pid)
                key = e.draft.cid?.uuidString ?? "project"
                title = p?.collection(e.draft.cid)?.name ?? "未归入合集"
                rank = e.draft.cid.flatMap { cid in p?.collections.firstIndex { $0.id == cid } } ?? -1
            case .collection:
                key = "one"
                title = nil
                rank = 0
            }
            var s = out[key] ?? Shelf(id: key, title: title, rank: rank)
            if e.draft.standing(platform) == 3 { s.sent.append(e) } else { s.open.append(e) }
            out[key] = s
        }
        return out.values
            .map { s in
                var s = s
                // Going out first, then ones with a platform still to go and ones that did not go; inside each, newest
                // first, or by name (一稿没有名字的排在最后).
                s.open.sort { a, b in
                    let (x, y) = (a.draft.standing(platform), b.draft.standing(platform))
                    if x != y { return x < y }
                    return before(a.draft, b.draft, at: { $0.created })
                }
                s.sent.sort { a, b in before(a.draft, b.draft, at: { $0.lastAt }) }
                return s
            }
            .sorted { $0.rank < $1.rank }
    }

    /// Whether `a` comes before `b` in the order picked: newest first by `date`, or by name, the unnamed last (and by
    /// `date` among equal names).
    private func before(_ a: Draft, _ b: Draft, at date: (Draft) -> Date) -> Bool {
        if sort == .name {
            switch (a.name, b.name) {
            case let (x?, y?):
                let c = x.localizedStandardCompare(y)
                if c != .orderedSame { return c == .orderedAscending }
            case (_?, nil): return true
            case (nil, _?): return false
            default: break
            }
        }
        return date(a) > date(b)
    }

    var body: some View {
        let all = entries
        let list = shelves(all)
        List(selection: editMode.isEditing ? $selection : nil) {
            if all.count > 1 {
                filterRow(all)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .selectionDisabled()
            }
            if all.isEmpty, scope != .all {
                Section {
                    Text("还没有发布稿").foregroundStyle(.secondary)
                }
            } else if list.isEmpty, let platform {
                Section {
                    Text("没有\(platform.label)发布稿").foregroundStyle(.secondary)
                }
            }
            ForEach(list) { s in
                ForEach(s.open) { e in
                    Section {
                        row(e)
                    } header: {
                        if e.id == s.open.first?.id, let t = s.title { Text(t) }
                    }
                }
                ForEach(s.sent) { e in
                    Section {
                        row(e)
                    } header: {
                        if e.id == s.sent.first?.id { Text(s.title.map { "\($0) · 已发布" } ?? "已发布") }
                    }
                    // No id on the Section: it would replace each row's own `draft-…` id.
                }
            }
        }
        .overlay {
            if all.isEmpty, scope == .all {
                ContentUnavailableView {
                    Label("还没有发布稿", systemImage: "paperplane")
                } actions: {
                    HStack(spacing: 10) {
                        Button("图文", systemImage: "photo.on.rectangle") { startNew(.photo) }.glassButton().accessibilityIdentifier("board-empty-photo")
                        Button("视频", systemImage: "video") { startNew(.video) }.glassButton().accessibilityIdentifier("board-empty-video")
                        Button("文章", systemImage: "doc.richtext") { startNew(.article) }.glassButton().accessibilityIdentifier("board-empty-article")
                    }
                    // Each at its own width: given less, 视频 was cut to 「…」.
                    .fixedSize()
                    .padding(.top, 12)
                }
            }
        }
        .photosPicker(isPresented: $newPhotos, selection: $photoPicks, maxSelectionCount: newPlatforms.map(\.limit).max() ?? Platform.dy.limit, selectionBehavior: .default,
                      matching: .images, preferredItemEncoding: .current, photoLibrary: .shared())
        .photosPicker(isPresented: $newVideo, selection: $videoPick, matching: .videos, preferredItemEncoding: .current,
                      photoLibrary: .shared())
        .onChange(of: photoPicks) { _, items in
            guard !items.isEmpty else { return }
            photoPicks = []
            let ids = items.compactMap(\.itemIdentifier)
            let found = library.assets(ids)
            let assets = ids.compactMap { found[$0] }
            guard let made = store.newPhotoPost(assets, platforms: newPlatforms) else {
                toaster.show("这些照片读不到：请检查照片访问权限")
                return
            }
            if assets.count < ids.count { toaster.show("有 \(ids.count - assets.count) 张读不到，已跳过") }
            NewPostPlatforms.Kind.photo.remember(newPlatforms)
            router.postsPath.append(.post(made.pid, made.id))
        }
        .onChange(of: videoPick) { _, item in
            guard let item else { return }
            videoPick = nil
            guard let id = item.itemIdentifier, let asset = library.asset(id),
                  let made = store.newVideoPost(asset, platforms: newPlatforms) else {
                toaster.show("这个视频读不到：请检查照片访问权限")
                return
            }
            NewPostPlatforms.Kind.video.remember(newPlatforms)
            router.postsPath.append(.post(made.pid, made.id))
        }
        .background {
            Color.clear
                .fileChooser(isPresented: $newPhotoFiles) { urls in madeFromFiles(urls, videos: false) }
                .background { Color.clear.fileChooser(isPresented: $newVideoFile, videos: true) { urls in madeFromFiles(urls, videos: true) } }
        }
        .environment(\.editMode, $editMode)
        .onChange(of: selection) { _, now in if now.isEmpty { draftsOnly = false } }
        // The cards close together, apart enough to read as one 发布稿 each.
        .listSectionSpacing(12)
        .contentMargins(.top, 4, for: .scrollContent)
        // On the Mac the cards' right edge under that of +: the bar has its buttons 14 in from the column's edge, its title
        // 20 (the list's own margin, so the cards' left edge is under 发布 already). A list's margin is from its own edge,
        // the window's, not from the column's: the column's side (the safe area) and the 14.
        .contentMargins(.trailing, macTrailing, for: .scrollContent)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.trailing } action: { if Dev.isMac { macTrailing = $0 + 14 } }
        .macColumn(PF.macList)
        .navigationTitle(scope == .all ? "发布" : "发布稿")
        .navigationSubtitle(editMode.isEditing ? pickedNote(all) : subtitle)
        .toolbarTitleDisplayMode(scope == .all ? .inlineLarge : .inline)
        .toolbar(scope == .all && !editMode.isEditing ? .automatic : .hidden, for: .tabBar)
        .toolbar { toolbar(all) }
        .confirmationDialog(deleteTitle, isPresented: $confirming, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                delete(selection, unsentOnly: draftsOnly)
                selection = []
                draftsOnly = false
                editMode = .inactive
            }
        } message: {
            Text(draftsOnly ? "只删除未发布的平台，已发布的留着；照片和视频不受影响。"
                 : "仅删除 App 中的发布稿，已发布的内容、照片和视频不受影响。")
        }
        .sheet(item: $asking, onDismiss: goOn) { k in
            NewPostPlatforms(kind: k, prefer: platform) { platforms in
                newPlatforms = platforms
                making = k
            }
        }
        .sheet(item: $publishing) { b in PublishSheet(pid: b.pid, posts: b.posts)
            .appEnv()
        }
        .refreshable {
            await Machine.shared.refresh(force: true)
            await StatusSync.refreshAll(store)
        }
        .task {
            if scope == .all { await Machine.shared.refresh(force: true) }
            await StatusSync.refreshAll(store)
        }
        .onAppear { if scope == .all { store.dropEmptyArticles() } }
    }

    /// 新建: where it goes first (`NewPostPlatforms`), then `goOn`.
    private func startNew(_ kind: NewPostPlatforms.Kind) { asking = kind }

    /// The platforms picked and that sheet gone: 图文 and 视频 open the album (photos in the order ticked; one video), 文章
    /// its page at once. Asked for the library first when the app may not read it yet.
    private func goOn() {
        guard let kind = making else { return }
        making = nil
        if kind == .article {
            guard let made = store.newArticle(platforms: newPlatforms) else { return }
            kind.remember(newPlatforms)
            router.postsPath.append(.post(made.pid, made.id))
            return
        }
        if Dev.isMac {
            if kind == .photo { newPhotoFiles = true } else { newVideoFile = true }
            return
        }
        Task {
            if !library.canRead { await library.requestAccess() }
            guard library.canRead else {
                toaster.show("请在系统设置中允许 OneFlow 访问照片")
                return
            }
            if kind == .photo { newPhotos = true } else { newVideo = true }
        }
    }

    /// The Mac's 新建 → 图文 / 视频: the files chosen (pictures in that order, up to the most a platform takes; one video).
    private func madeFromFiles(_ urls: [URL], videos: Bool) {
        let limit = newPlatforms.map(\.limit).max() ?? Platform.dy.limit
        guard let items = FileImport.items(Array(urls.prefix(videos ? 1 : limit)), videos: videos, toaster: toaster) else { return }
        if !videos, urls.count > limit { toaster.show("最多 \(limit) 张，已取前 \(limit) 张") }
        let made = videos ? store.newVideoPost(item: items[0], platforms: newPlatforms) : store.newPhotoPost(items: items, platforms: newPlatforms)
        guard let made else { return }
        (videos ? NewPostPlatforms.Kind.video : .photo).remember(newPlatforms)
        router.postsPath.append(.post(made.pid, made.id))
    }

    private func pickedNote(_ all: [Entry]) -> String {
        let picked = all.filter { selection.contains($0.id) }
        guard !picked.isEmpty, publishable(all) == nil else { return subtitle }
        if Set(picked.map(\.pid)).count > 1 {
            return picked.contains { store.project($0.pid)?.inbox == true } ? "新建的和项目里的发布稿要分开发" : "不同项目的发布稿要分开发"
        }
        return "选中的还不能发：点开看原因"
    }

    private var subtitle: String {
        switch scope {
        case .all: return ""
        case .project(let pid): return store.project(pid)?.name ?? ""
        case .collection(let pid, let cid): return store.project(pid)?.collection(cid)?.name ?? ""
        }
    }

    private func filterRow(_ all: [Entry]) -> some View {
        HStack(spacing: 0) {
            platformSwitch(all)
            Menu {
                Picker("排序", selection: $sort) {
                    ForEach(Sort.allCases) { Text($0.title).tag($0) }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.subheadline.weight(.medium))
                    .frame(width: 34, height: 34)
                    .background(.fill.tertiary, in: .circle)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("排序：" + sort.title)
            .accessibilityIdentifier("board-sort")
            .padding(.trailing, 16)
            .padding(.leading, 8)
        }
        // The list's row starts at the cards' edge: the chips start there too and scroll out to the screen's edge.
        .padding(.horizontal, -16)
    }

    private func platformSwitch(_ all: [Entry]) -> some View {
        let used = Platform.allCases.compactMap { pl -> (Platform, Int)? in
            let n = all.filter { $0.draft.target(on: pl) != nil }.count
            return n > 0 ? (pl, n) : nil
        }
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    platformChip("全部", all.count, on: platform == nil, id: "board-platform-all") { platform = nil }
                    ForEach(used, id: \.0) { pl, n in
                        platformChip(pl.label, n, on: platform == pl, id: "board-platform-\(pl.rawValue)") { platform = pl }
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, Self.fade)
            }
            .mask {
                HStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: Self.fade)
                }
            }
            .onChange(of: platform) { _, now in
                withAnimation { proxy.scrollTo(now.map { "board-platform-\($0.rawValue)" } ?? "board-platform-all", anchor: .center) }
            }
        }
        .padding(.vertical, 6)
        // A platform picked here whose last 发布稿 went: back to 全部 rather than an empty list behind no chip.
        .onChange(of: used.map(\.0)) { _, now in
            if let platform, !now.contains(platform) { self.platform = nil }
        }
    }

    /// How wide the platform chips fade out before the 排序 button.
    private static let fade: CGFloat = 28

    private func platformChip(_ label: String, _ n: Int, on: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(label)
                Text("\(n)").monospacedDigit().opacity(on ? 0.6 : 1).foregroundStyle(on ? AnyShapeStyle(.background) : AnyShapeStyle(.secondary))
            }
            .font(.subheadline.weight(on ? .semibold : .regular))
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 14).padding(.vertical, 7)
            .foregroundStyle(on ? AnyShapeStyle(.background) : AnyShapeStyle(.primary))
            // Picked: filled with the text color (white in dark mode, black in light); the rest on the system fill.
            .background(on ? AnyShapeStyle(.primary) : AnyShapeStyle(.fill.tertiary), in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(label) \(n)")
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier(id)
        .id(id)
    }

    @ToolbarContentBuilder
    private func toolbar(_ all: [Entry]) -> some ToolbarContent {
        if !all.isEmpty || editMode.isEditing {
        ToolbarItem(placement: .primaryAction) {
            Button(editMode.isEditing ? "完成" : "选择") {
                withAnimation {
                    editMode = editMode.isEditing ? .inactive : .active
                    selection = []
                    draftsOnly = false
                }
            }
            .accessibilityIdentifier("board-select")
        }
        }
        if scope == .all, !editMode.isEditing {
            ToolbarGap(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("图文", systemImage: "photo.on.rectangle") { startNew(.photo) }
                        .accessibilityIdentifier("board-new-photo")
                    Button("视频", systemImage: "video") { startNew(.video) }
                        .accessibilityIdentifier("board-new-video")
                    Button("文章", systemImage: "doc.richtext") { startNew(.article) }
                        .accessibilityIdentifier("board-new-article")
                } label: {
                    Label("新建", systemImage: "plus")
                }
                .accessibilityIdentifier("board-new")
            }
        }
        if editMode.isEditing {
            ToolbarItem(placement: .bottomBar) {
                Button("全选草稿") {
                    let shown = platform.map { pl in all.filter { $0.draft.target(on: pl) != nil } } ?? all
                    selection = Set(shown.filter { e in e.draft.posts(platform).contains(where: \.isDraft) }.map(\.id))
                    draftsOnly = true
                }
                .disabled(!all.contains { e in e.draft.posts(platform).contains(where: \.isDraft) })
            }
            ToolbarGap(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Button("删除 \(selection.count) 条", role: .destructive) { confirming = true }
                    .disabled(selection.isEmpty)
                    .accessibilityIdentifier("board-delete")
            }
            ToolbarItem(placement: .bottomBar) {
                let batch = publishable(all)
                Button("发布 \(selection.count) 条") {
                    publishing = batch
                    selection = []
                    editMode = .inactive
                }
                .glassProminentButton()
                .disabled(batch == nil)
                .accessibilityIdentifier("board-publish")
            }
        }
    }

    /// The picked 发布稿' platforms still to go out that can go now (the shown platform's only, when one is shown), when
    /// they can go out together: all from one project.
    private func publishable(_ all: [Entry]) -> Batch? {
        let picked = all.filter { selection.contains($0.id) }
        guard let first = picked.first, picked.allSatisfy({ $0.pid == first.pid }), let p = store.project(first.pid) else { return nil }
        let posts = picked.flatMap { $0.draft.posts(platform).filter { $0.isDraft && store.whyNotSend($0, in: p) == nil }.map(\.id) }
        return posts.isEmpty ? nil : Batch(pid: first.pid, posts: posts)
    }

    private var deleteTitle: String {
        let n = selection.count
        if draftsOnly { return platform.map { "删除 \(n) 条\($0.label)草稿？" } ?? "删除 \(n) 条草稿？" }
        return platform.map { "删除 \(n) 条发布稿的\($0.label)？" } ?? "删除 \(n) 条发布稿？"
    }

    private func row(_ e: Entry) -> some View {
        let p = store.project(e.pid)
        // Opens on the platform shown, else on the first one still to go out.
        let open = e.draft.posts(platform).first { $0.isDraft } ?? e.draft.posts(platform).first ?? e.draft.posts().first
        return NavigationLink(value: Route.post(e.pid, open?.id ?? e.draft.id)) {
            DraftRow(project: p, draft: e.draft)
        }
        .tag(e.id)
        .task(id: open.map { "\($0.id)|\($0.aspect.rawValue)|\($0.ids.first ?? "")" }) { await warmCover(open, in: p) }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { delete([e.id]) } label: { Label("删除", systemImage: "trash") }
            Button { duplicate(e) } label: { Label("创建副本", systemImage: "plus.square.on.square") }
                .tint(.indigo)
        }
        .contextMenu {
            Button("创建副本", systemImage: "plus.square.on.square") { duplicate(e) }
            Button("删除", systemImage: "trash", role: .destructive) { delete([e.id]) }
        }
        .accessibilityIdentifier("draft-\(e.draft.posts().map(\.platform.rawValue).joined(separator: "-"))")
    }

    private func delete(_ ids: Set<UUID>, unsentOnly: Bool = false) {
        var removal = Store.Removal()
        for p in store.allProjects {
            let mine = p.drafts.filter { ids.contains($0.id) }
            guard !mine.isEmpty else { continue }
            let what = platform.map { pl in Set(mine.compactMap { $0.target(on: pl)?.id }) } ?? Set(mine.map(\.id))
            removal.add(store.deletePosts(p.id, what, unsentOnly: unsentOnly))
        }
        let n = removal.parts.count
        guard n > 0 || removal.kept > 0 else { return }
        let words = unsentOnly ? (platform.map { "已删除 \(n) 条\($0.label)草稿" } ?? "已删除 \(n) 条草稿")
            : platform.map { "已删除 \(n) 条发布稿的\($0.label)" } ?? (n == 1 ? "已删除 1 条发布稿" : "已删除 \(n) 条发布稿")
        let text = removal.kept > 0 ? words + "；\(removal.kept) 个平台正在发布或定时中，留着" : words
        if n == 0 {
            toaster.show(text)
        } else {
            toaster.show(text) { store.putBack(removal) }
        }
    }

    private func warmCover(_ post: Post?, in p: Project?) async {
        guard let post, post.platform != .mo, let p, let first = post.ids.lazy.compactMap({ p.item($0) }).first else { return }
        _ = await PreviewCache.shared.roughImage(item: first, style: post.shownStyle(for: first.id, library: library), aspect: post.aspect,
                                                 frame: 1, signature: store.settings.signature, library: library)
    }

    private func duplicate(_ e: Entry) {
        if store.duplicatePost(e.pid, e.draft.id) != nil { toaster.show("已创建副本") }
    }
}

struct DraftRow: View {
    let project: Project?
    let draft: Draft

    var body: some View {
        let posts = draft.posts()
        let said = Self.summary(posts)
        VStack(alignment: .leading, spacing: 10) {
            if let name = draft.name {
                Text(name).font(.subheadline.weight(.semibold)).lineLimit(1)
            }
            // Wide (iPad, Mac): the photos on the left, the platforms and the words on the right, one line, when they fit.
            // A phone puts the platforms under the photos on every card alike, the words at the end of their line (under
            // them when it is too short).
            if wide {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) {
                        media
                        Spacer(minLength: 0)
                        marks(posts)
                        status(said)
                    }
                    stacked(posts, said)
                }
            } else {
                stacked(posts, said)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }

    @Environment(\.horizontalSizeClass) private var sizeClass
    private var wide: Bool { sizeClass == .regular }

    private func stacked(_ posts: [Post], _ said: (text: String, color: Color)) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            media
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    marks(posts)
                    Spacer(minLength: 0)
                    status(said)
                }
                VStack(alignment: .leading, spacing: 8) {
                    marks(posts)
                    status(said)
                }
            }
        }
    }

    /// Its photos (six, then +N), or its video with its length.
    private var media: some View {
        HStack(spacing: 4) {
            if let video = draft.clip.flatMap({ project?.item($0) }) {
                thumb(video).overlay { Image(systemName: "play.fill").font(.caption2).foregroundStyle(.white).shadow(radius: 2) }
                Text(Clip.time(video.duration ?? 0)).font(.footnote).foregroundStyle(.secondary).numbers().padding(.leading, 4)
            }
            ForEach(draft.ids.prefix(6), id: \.self) { id in
                if let it = project?.item(id) { thumb(it) }
            }
            if draft.ids.count > 6 {
                Text(verbatim: "+\(draft.ids.count - 6)").font(.footnote).foregroundStyle(.secondary).numbers().padding(.leading, 4)
            }
        }
        .fixedSize()
    }

    private func thumb(_ it: PItem) -> some View {
        ItemThumb(item: it, side: 120)
            .frame(width: 40, height: 40)
            .clipShape(RoundedRectangle(cornerRadius: PF.thumbRadius, style: .continuous))
    }

    private func marks(_ posts: [Post]) -> some View {
        HStack(spacing: 10) {
            ForEach(posts) { PlatformState(post: $0) }
        }
        .fixedSize()
    }

    private func status(_ said: (text: String, color: Color)) -> some View {
        Text(said.text).font(.footnote).foregroundStyle(said.color).numbers().lineLimit(1).fixedSize()
    }

    /// The whole 发布稿 in a few words: a platform going out as its page says it (排队 · 前面还有 2 条, 21:00 发, Mac mini离线),
    /// else one that failed, else how much is out; 草稿 when nothing went yet. A platform is named only when there are
    /// several.
    static func summary(_ posts: [Post]) -> (text: String, color: Color) {
        let many = posts.count > 1
        let going = posts.filter { $0.standing == 0 }
        let failed = posts.filter { $0.standing == 2 }
        let out = posts.filter { $0.standing == 3 }
        if going.count > 1 { return ("\(going.count) 个平台发布中", .orange) }
        if let p = going.first { return ((many ? p.platform.label + " " : "") + PostStatus.line(p), .orange) }
        if failed.count > 1 { return ("\(failed.count) 个平台发布失败", .red) }
        if let p = failed.first {
            let word = p.state.map { stateText($0) } ?? "发布失败"
            return (many ? p.platform.label + word : word, .red)
        }
        if !out.isEmpty, out.count < posts.count { return ("已发布 \(out.count)/\(posts.count)", .secondary) }
        if let last = out.compactMap(\.shown?.at).max() {
            let f = DateFormatter()
            f.dateFormat = "M月d日"
            return ("已发布 " + f.string(from: last), PF.ok)
        }
        if !posts.isEmpty, posts.allSatisfy(\.dryRunDone) { return ("试运行完成", PF.ok) }
        if !posts.isEmpty, posts.allSatisfy(\.takenBack) { return ("已撤回", .secondary) }
        return ("草稿", .secondary)
    }
}

struct PlatformState: View {
    let post: Post

    var body: some View {
        PlatformMark(key: post.platform.rawValue, size: PlatformMark.row)
            .overlay(alignment: .bottomTrailing) {
                if let b = badge {
                    Image(systemName: b.symbol)
                        .font(.system(size: 12, weight: .semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(b.glyph, b.disc)
                        // Ringed in the card's color, so it stands apart from the icon under it.
                        .background(Circle().fill(Self.card).padding(-1.5))
                        .offset(x: 5, y: 5)
                }
            }
            .accessibilityElement()
            .accessibilityLabel(post.platform.label + word)
    }

    /// The card's own color (a grouped list's row), for the ring around the badge.
    private static let card = Color(.secondarySystemGroupedBackground)

    private var badge: (symbol: String, glyph: Color, disc: Color)? {
        // A 试运行 (test builds only): a 青瓷 tick on no disc, done but not out (as `StateDot`'s ring).
        if post.dryRunDone { return ("checkmark.circle.fill", PF.ok, Self.card) }
        switch post.standing {
        case 0: return (post.state?.state == .scheduled ? "clock.circle.fill" : "arrow.up.circle.fill", .white, .orange)
        case 2: return ("exclamationmark.circle.fill", .white, .red)
        case 3: return ("checkmark.circle.fill", .white, PF.ok)
        default: return nil
        }
    }

    private var word: String {
        if post.dryRunDone { return "试运行完成" }
        if post.takenBack { return "已撤回" }
        switch post.standing {
        case 0: return post.state?.state == .scheduled ? "定时发布" : "发布中"
        case 2: return post.state.map { stateText($0) } ?? "发布失败"
        case 3: return "已发布"
        default: return "草稿"
        }
    }
}
