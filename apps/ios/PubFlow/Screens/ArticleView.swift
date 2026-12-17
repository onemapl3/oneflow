import PhotosUI
import SwiftUI

struct ArticleView: View {
    let pid: UUID
    /// The id of one of its platforms (or of the draft).
    let id: UUID
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var toaster: Toaster
    @EnvironmentObject private var router: Router
    @Environment(\.dismiss) private var dismiss

    enum Mode: Hashable { case edit, preview }
    @State private var mode: Mode = .edit
    @State private var platform: Platform = .wx
    @State private var addingPlatform = false
    @State private var picking: Pick?
    /// What 发布 was pressed for, kept while the sheet is up: the platform shown, and the others not gone out yet offered
    /// to go along, as on a 发布稿 of photos. Handed to the sheet as one value (once they go out they are not drafts any
    /// more, and the sheet still shows them).
    @State private var sending: Sending?
    struct Sending: Identifiable { let id = UUID(); let posts: [UUID]; let offer: [UUID] }
    @State private var confirmDelete = false
    @State private var confirmRemove = false
    /// The album (a 文章 of 发布 → 新建): the cover, or photos for the body in the order ticked.
    @State private var albumCover = false
    @State private var coverItem: PhotosPickerItem?
    @State private var albumBody = false
    @State private var bodyItems: [PhotosPickerItem] = []
    /// The Mac: the cover, or the body's photos, from files (`PhotoFiles`), not the Photos app.
    @State private var coverFile = false
    @State private var bodyFiles = false
    /// Where the platform shown stands, in full, from its chip (as on a 发布稿 of photos).
    @State private var detailOpen = false
    /// Why 撤回 could not be done, said in that detail.
    @State private var takeBackError: String?
    @FocusState private var focusedBlock: UUID?
    @State private var hoveredBlock: UUID?

    /// What the photo sheet is picking a photo for.
    enum Pick: String, Identifiable { case cover, body; var id: String { rawValue } }

    /// The draft itself, once found: the platform it opened on can be taken off (不发到).
    @State private var draftID: UUID?
    private var current: UUID { draftID ?? id }

    var body: some View {
        if let p = store.project(pid), let d = p.draft(of: current), let a = d.article {
            content(p, d, a)
                .onAppear {
                    guard draftID == nil else { return }
                    draftID = d.id
                    // Opened on one of its platforms: that one shown first; otherwise the first tab, as on a 发布稿.
                    if let t = d.targets.first(where: { $0.id == id }) { platform = t.platform }
                    else if let first = d.posts().first { platform = first.platform }
                }
        } else {
            Color.clear
        }
    }

    private func content(_ p: Project, _ d: Draft, _ a: Article) -> some View {
        let platforms = d.targets.map(\.platform)
        // The platform shown, as on a 发布稿 of photos: 发布 sends it, the others are offered to go along.
        let post = d.posts().first { $0.platform == platform } ?? d.posts().first
        return Group {
            switch mode {
            case .edit: editor(p, d, a)
            case .preview: preview(p, d, a)
            }
        }
        .background(Color(.systemGroupedBackground))
        // The page and its column with the editor's margin on each side (macEditor).
        .macColumn(Self.macPage + 2 * Self.macMargin)
        .navigationTitle(a.title.isEmpty ? "文章" : a.title)
        .navigationBarTitleDisplayMode(.inline)
        // As on a 发布稿 of photos: the page to itself, the tab bar off it.
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("显示", selection: $mode) {
                    Text("编辑").tag(Mode.edit)
                    Text("预览").tag(Mode.preview)
                }
                .pickerStyle(.segmented)
                .frame(width: 170)
                .accessibilityIdentifier("article-mode")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    // This platform, as on a 发布稿 of photos: 撤回 while it is on its way, the work once it went out.
                    if let post, post.isActive {
                        let s = post.last?.state(post.platform)
                        Button("撤回这次发布", systemImage: "arrow.uturn.backward") {
                            Task {
                                if let why = await PostStatus.takeBack(post.id, pid: pid, store: store) { takeBackError = why; detailOpen = true }
                            }
                        }
                            .disabled(s?.sent == true || s?.cancelling == true)
                    }
                    if let post, let s = post.shown?.state(post.platform), s.published, let a = s.url, let url = URL(string: a),
                       url.scheme == "https", url.host != nil {
                        Link(destination: url) { Label("查看\(post.platform.label)作品", systemImage: "link") }
                    }
                    if let post, d.targets.count > 1 {
                        Button("不发到\(post.platform.label)", systemImage: "minus.circle") { confirmRemove = true }
                            .disabled(post.isActive)
                            .accessibilityIdentifier("post-remove-platform")
                    }
                    Divider()
                    Button("删除这条发布稿", systemImage: "trash", role: .destructive) { confirmDelete = true }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityIdentifier("postMenu")
            }
            // Publishing from the page itself, as a 发布稿 of photos does: the platform shown, the others offered.
            if let post, post.isActive || !post.wentOut {
                ToolbarGap(.fixed, placement: .topBarTrailing)
                ToolbarItem(placement: .topBarTrailing) {
                    // Not greyed out when it cannot go yet (小红书 without a cover): the sheet says why, under its button.
                    Button(post.isActive ? "发布中" : "发布") { send(p, d, post) }
                        .glassProminentButton()
                        .accessibilityIdentifier("openPublish")
                        .disabled(post.isActive)
                }
            }
        }
        .sheet(item: $sending) { s in
            PublishSheet(pid: pid, posts: s.posts, offer: s.offer)
                .appEnv()
        }
        .confirmationDialog("删除这条发布稿？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                // A platform still going out stays, with the 发布稿 (its job on the 发布机 is followed and can be taken back).
                let going = d.posts().filter(\.isActive).map(\.platform.label)
                store.deletePost(pid, d.id)
                if going.isEmpty {
                    dismiss()
                    toaster.show("已删除发布稿，照片仍保留")
                } else {
                    toaster.show("\(going.joined(separator: "、"))正在发布或定时中，先撤回才能删除；其余已删除")
                }
            }
        } message: {
            Text(d.targets.count > 1 ? "将删除\(d.posts().map(\.platform.label).joined(separator: "、"))，照片不受影响。" : "照片不受影响。")
        }
        .confirmationDialog("这条发布稿不发到\(post?.platform.label ?? "")？", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("不发到\(post?.platform.label ?? "")", role: .destructive) {
                guard let post else { return }
                let next = d.posts().first { $0.id != post.id }?.platform
                store.deletePost(pid, post.id)
                if let next { platform = next }
            }
        } message: {
            if let post, !post.isDraft { Text("只删除 App 中这个平台的发布记录，已发布的内容不受影响。") }
        }
        .sheet(item: $picking) { pick in
            ArticlePhotoSheet(pid: pid, pick: pick) { photos in
                switch pick {
                case .cover: edit { $0.cover = photos.first }
                case .body: edit { $0.blocks += photos.map { ArticleBlock.photo($0) } }
                }
            }
            .appEnv()
        }
        .photosPicker(isPresented: $albumCover, selection: $coverItem, matching: .images, preferredItemEncoding: .current,
                      photoLibrary: .shared())
        .photosPicker(isPresented: $albumBody, selection: $bodyItems, maxSelectionCount: 20, selectionBehavior: .default,
                      matching: .images, preferredItemEncoding: .current, photoLibrary: .shared())
        .onChange(of: coverItem) { _, item in
            guard let item else { return }
            coverItem = nil
            if let photo = fromAlbum([item]).first { edit { $0.cover = photo } }
        }
        .onChange(of: bodyItems) { _, items in
            guard !items.isEmpty else { return }
            bodyItems = []
            let photos = fromAlbum(items)
            if !photos.isEmpty { edit { $0.blocks += photos.map { ArticleBlock.photo($0) } } }
        }
        .background {
            Color.clear
                .fileChooser(isPresented: $coverFile, multiple: false) { urls in
                    if let items = FileImport.items(urls, toaster: toaster), let photo = store.addFilePhotos(items, to: pid).first {
                        edit { $0.cover = photo }
                    }
                }
                .background {
                    Color.clear.fileChooser(isPresented: $bodyFiles) { urls in
                        guard let items = FileImport.items(Array(urls.prefix(20)), toaster: toaster) else { return }
                        let photos = store.addFilePhotos(items, to: pid)
                        if !photos.isEmpty { edit { $0.blocks += photos.map { ArticleBlock.photo($0) } } }
                    }
                }
        }
        .onAppear { if !platforms.contains(platform), let first = platforms.first { platform = first } }
        // As on a 发布稿 of photos: the page says where its post stands (the corner mark stays off it), followed while it
        // is on its way.
        .onAppear { router.postsOpen += 1 }
        .onDisappear { router.postsOpen = max(0, router.postsOpen - 1) }
        .task(id: "\(post?.id.uuidString ?? "")|\(post?.isActive == true)") {
            guard let tid = post?.id else { return }
            while !Task.isCancelled, let r = store.project(pid)?.post(tid)?.last, r.active {
                if let next = await StatusSync.refresh(r) { store.setRecord(next, post: tid, pid: pid) }
                await Machine.shared.refresh()
                try? await Task.sleep(for: .seconds(4))
            }
        }
        .onChange(of: platforms) { _, now in if !now.contains(platform), let first = now.first { platform = first } }
    }

    /// 发布 for the platform shown; the others not gone out yet offered to go along.
    private func send(_ p: Project, _ d: Draft, _ post: Post) {
        sending = Sending(posts: [post.id],
                          offer: d.posts().filter { $0.id != post.id && $0.isDraft && store.whyNotSend($0, in: p) == nil }.map(\.id))
    }

    /// The platforms on top, as on a 发布稿 of photos: the one shown filled, the others a tap away, 「+」 for the rest.
    private func platformChips(_ d: Draft) -> some View {
        let missing = Platform.article.filter { d.target(on: $0) == nil }
        return VStack(alignment: .leading, spacing: 8) {
            platformBar(d, canAdd: !missing.isEmpty)
            if addingPlatform {
                ForEach(missing) { option in
                    Button {
                        withAnimation(.smooth(duration: 0.2)) {
                            addingPlatform = false
                            store.addTarget(pid, to: d.id, platform: option)
                            platform = option
                        }
                    } label: {
                        HStack(spacing: 10) {
                            PlatformMark(key: option.rawValue)
                            Text(option.label)
                            if option == .x { Text("需要 X 会员").font(.footnote).foregroundStyle(.secondary) }
                            Spacer()
                            Image(systemName: "plus").foregroundStyle(Color.accentColor)
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("add-\(option.rawValue)")
                }
            }
        }
    }

    private func platformBar(_ d: Draft, canAdd: Bool) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(d.posts()) { post in
                    let picked = post.platform == platform
                    // Once 发布 was pressed the chip says where it stands in a word; the one shown opens the whole of it.
                    let detail = picked && !post.isDraft
                    let button = Button {
                        addingPlatform = false
                        if detail { takeBackError = nil; detailOpen = true } else { withAnimation(.smooth(duration: 0.2)) { platform = post.platform } }
                    } label: {
                        HStack(spacing: 6) {
                            StateDot(post: post, onTint: picked)
                            Text(post.platform.label).font(.subheadline.weight(.semibold))
                            if let word = Self.standing(post) { Text(word).font(.subheadline).monospacedDigit().opacity(0.75) }
                            if detail { Image(systemName: "chevron.down").font(.caption2.weight(.bold)).opacity(0.75) }
                        }
                        .padding(.horizontal, 4)
                    }
                    Group {
                        if picked { button.glassProminentButton() } else { button.glassButton() }
                    }
                    .accessibilityAddTraits(picked ? .isSelected : [])
                    .accessibilityIdentifier("platform-\(post.platform.rawValue)")
                    .popover(isPresented: Binding(get: { detail && detailOpen }, set: { if detail { detailOpen = $0 } }), arrowEdge: .top) {
                        PostStatusDetail(pid: pid, post: post, open: $detailOpen, takeBackError: $takeBackError) {
                            if let p = store.project(pid), let d = p.draft(of: current) { send(p, d, post) }
                        }
                        .presentationCompactAdaptation(.popover)
                    }
                }
                if canAdd {
                    Button {
                        withAnimation(.smooth(duration: 0.2)) { addingPlatform.toggle() }
                    } label: {
                        Image(systemName: addingPlatform ? "xmark" : "plus").font(.subheadline.weight(.semibold)).frame(height: 20)
                    }
                    .glassButton()
                    .accessibilityLabel(addingPlatform ? "收起可选平台" : "添加平台")
                    .accessibilityIdentifier("addPlatform")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
        .scrollClipDisabled()
    }

    /// What a platform's chip says once 发布 was pressed; nothing while it is a draft.
    private static func standing(_ post: Post) -> String? {
        if post.dryRunDone { return "试运行" }
        if post.takenBack { return "已撤回" }
        switch post.standing {
        case 0: return post.last.flatMap { $0.scheduled.map(shortTime) } ?? "发布中"
        case 2: return "失败"
        case 3: return "已发布"
        default: return nil
        }
    }

    /// The cover (one tap) or photos for the body (several, in order): the project's, or the album's for a 文章 of 发布 → 新建.
    private func pick(_ which: Pick, _ p: Project) {
        guard p.inbox == true else {
            picking = which
            return
        }
        if Dev.isMac {
            if which == .cover { coverFile = true } else { bodyFiles = true }
            return
        }
        Task {
            if !library.canRead { await library.requestAccess() }
            guard library.canRead else {
                toaster.show("请在系统设置中允许 OneFlow 访问照片")
                return
            }
            if which == .cover { albumCover = true } else { albumBody = true }
        }
    }

    /// Photos picked in the album, kept with the 发布稿; their ids, in order.
    private func fromAlbum(_ items: [PhotosPickerItem]) -> [String] {
        let ids = items.compactMap(\.itemIdentifier)
        let found = library.assets(ids)
        let assets = ids.compactMap { found[$0] }
        if assets.count < items.count { toaster.show("有 \(items.count - assets.count) 张读不到：请检查照片访问权限") }
        return store.addAlbumPhotos(assets, to: pid)
    }

    private func edit(_ change: (inout Article) -> Void) {
        guard let d = store.project(pid)?.draft(of: current) else { return }
        store.updateDraft(pid, d.id) { draft in
            guard var a = draft.article else { return }
            change(&a)
            if a.blocks.isEmpty { a.blocks = [.text()] }
            draft.article = a
            draft.mirrorArticle()
        }
    }

    // MARK: edit

    @ViewBuilder
    private func editor(_ p: Project, _ d: Draft, _ a: Article) -> some View {
        // The platform shown, gone out (or going): what went out is not changed any more, as on a 发布稿 of photos.
        let locked = d.posts().first { $0.platform == platform }?.frozen == true
        if Dev.isMac {
            GeometryReader { geo in
                if geo.size.width >= 900 { macEditor(p, d, a, locked: locked, height: geo.size.height) } else { phoneEditor(p, d, a, locked: locked) }
            }
        } else {
            phoneEditor(p, d, a, locked: locked)
        }
    }

    private func macEditor(_ p: Project, _ d: Draft, _ a: Article, locked: Bool, height: CGFloat) -> some View {
        // The page and its column side by side, together in the middle of the window, the platforms over them.
        VStack(alignment: .leading, spacing: 12) {
            platformChips(d).padding(.horizontal, -16)
            HStack(alignment: .top, spacing: 24) {
                ScrollView {
                    VStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 22) {
                            HStack(alignment: .firstTextBaseline) {
                                TextField("标题", text: Binding(get: { a.title }, set: { v in edit { $0.title = v } }), axis: .vertical)
                                    .font(.system(size: 30, weight: .bold))
                                    .accessibilityIdentifier("article-title")
                                if platform == .xhs { counters(a) }
                            }
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(Array(a.blocks.enumerated()), id: \.element.id) { i, b in
                                    blockRow(p, a, b, i, page: true)
                                }
                            }
                            // A new paragraph or heading takes the cursor, to type on with no reach for the mouse.
                            HStack(spacing: 8) {
                                macAddButton("段落", "text.alignleft") { add(.text()) }
                                    .accessibilityIdentifier("article-add-text")
                                macAddButton("小标题", "textformat.size") { add(.heading()) }
                                    .accessibilityIdentifier("article-add-heading")
                                macAddButton("照片", "photo") { pick(.body, p) }
                                    .accessibilityIdentifier("article-add-photo")
                            }
                        }
                        .disabled(locked)
                        .padding(.horizontal, 40)
                        .padding(.vertical, 36)
                        .frame(maxWidth: .infinity, minHeight: max(300, height - 110), alignment: .topLeading)
                        .background {
                            RoundedRectangle(cornerRadius: PF.cardRadius, style: .continuous)
                                .fill(Color(.secondarySystemGroupedBackground))
                                .onTapGesture {
                                    if !locked, let last = a.blocks.last(where: { $0.kind != .photo }) { focusedBlock = last.id }
                                }
                        }
                        countLine(a)
                    }
                    .padding(.bottom, 24)
                }
                .frame(maxWidth: PF.macWriting + 80)
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        // The column's cards as round as the page and as a 发布稿's column (PF.cardRadius).
                        Group {
                            coverCard(p, a, radius: PF.cardRadius)
                            if platform != .xhs {
                                VStack(alignment: .leading, spacing: 6) {
                                    summaryField(a, mac: true).font(.body)
                                    Text("留空时取正文开头。").font(.footnote).foregroundStyle(.secondary)
                                }
                                .padding(16)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: PF.cardRadius, style: .continuous))
                            }
                        }
                        .disabled(locked)
                        sideOptions(p, d, a, locked: locked, radius: PF.cardRadius)
                    }
                    .padding(.bottom, 24)
                }
                .frame(width: PF.macSide)
            }
        }
        .frame(maxWidth: Self.macPage)
        .padding(.horizontal, Self.macMargin)
        .padding(.top, 6)
        .frame(maxWidth: .infinity)
    }

    /// The Mac's page and its column side by side: the bar's back button and 发布 sit over their outer edges.
    static let macPage = PF.macWriting + 80 + 24 + PF.macSide
    static let macMargin: CGFloat = 12

    private func macAddButton(_ title: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label { Text(title) } icon: { Image(systemName: icon).environment(\.locale, Locale(identifier: "en")) }
                .font(.subheadline.weight(.medium))
        }
        .glassButton()
    }

    private func counters(_ a: Article) -> some View {
        let n = a.title.count
        return VStack(alignment: .trailing, spacing: 6) {
            Text(verbatim: "\(n)/20").font(.caption).monospacedDigit()
                .foregroundStyle(n > 20 ? Color.red : Color.secondary)
                .accessibilityIdentifier("article-title-count")
            if let count = BodyCount(platform: .xhs, title: a.title, body: a.words, article: true) {
                BodyCounter(value: count)
            }
        }
    }

    /// A 小红书 note has no summary: the field is 公众号's and X's.
    /// `mac`: in a card of its own in the Mac's column, the field says what it is and the line under it what an empty one
    /// does; what is typed reads as text, not a hint. On the phone it is a grey line under the title.
    private func summaryField(_ a: Article, mac: Bool = false) -> some View {
        TextField(mac ? "摘要（选填）" : "摘要（选填，不写就取正文开头）", text: Binding(get: { a.summary }, set: { v in edit { $0.summary = String(v.prefix(Article.summaryLimit * 2)) } }), axis: .vertical)
            .foregroundStyle(mac ? HierarchicalShapeStyle.primary : .secondary)
            .accessibilityIdentifier("article-summary")
    }

    /// A paragraph or heading at the end, with the cursor in it.
    private func add(_ block: ArticleBlock) {
        edit { $0.blocks.append(block) }
        DispatchQueue.main.async { focusedBlock = block.id }
    }

    /// Who can see it (小红书), the project's look on the photos, the count: under the body on the phone, beside it on the Mac.
    @ViewBuilder
    private func sideOptions(_ p: Project, _ d: Draft, _ a: Article, locked: Bool, radius: CGFloat = 16) -> some View {
        if platform == .xhs, let post = d.posts().first(where: { $0.platform == .xhs }) {
            WhoCanSee(pid: pid, post: post)
                .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: radius))
                .disabled(locked)
        }

        // A 文章 of 发布 → 新建 has no project look to put on its photos: they go as they are.
        if p.inbox != true {
            VStack(alignment: .leading, spacing: 6) {
                BrandToggle("照片套用项目的边框和水印", isOn: Binding(get: { a.framed ?? false }, set: { v in edit { $0.framed = v ? true : nil } }))
                    .accessibilityIdentifier("article-framed")
                    .disabled(locked)
                Text("默认按原图发出。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(16)
            .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: radius))
        }
    }

    private func countLine(_ a: Article) -> some View {
        let shots = a.blocks.compactMap(\.photo).count
        let words = platform == .xhs ? a.words.unicodeScalars.count : a.count
        return Text("正文 \(words) 字" + (shots > 0 ? " · \(shots) 张照片" : ""))
            .font(.footnote).foregroundStyle(.secondary).numbers()
            .frame(maxWidth: .infinity)
    }

    private func phoneEditor(_ p: Project, _ d: Draft, _ a: Article, locked: Bool) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                platformChips(d).padding(.horizontal, -16)
                Group {
                coverCard(p, a)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        TextField("标题", text: Binding(get: { a.title }, set: { v in edit { $0.title = v } }), axis: .vertical)
                            .font(.title2.weight(.bold))
                            .accessibilityIdentifier("article-title")
                        if platform == .xhs { counters(a) }
                    }
                    if platform != .xhs {
                        summaryField(a).font(.subheadline)
                    }
                }
                .padding(16)
                .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))

                VStack(spacing: 0) {
                    ForEach(Array(a.blocks.enumerated()), id: \.element.id) { i, b in
                        blockRow(p, a, b, i)
                        if i < a.blocks.count - 1 { Divider().padding(.leading, 16) }
                    }
                }
                .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))

                HStack(spacing: 10) {
                    addButton("段落", "text.alignleft") { edit { $0.blocks.append(.text()) } }
                        .accessibilityIdentifier("article-add-text")
                    addButton("小标题", "textformat.size") { edit { $0.blocks.append(.heading()) } }
                        .accessibilityIdentifier("article-add-heading")
                    addButton("照片", "photo") { pick(.body, p) }
                        .accessibilityIdentifier("article-add-photo")
                }
                }
                .disabled(locked)

                sideOptions(p, d, a, locked: locked)
                countLine(a)
            }
            .padding(16)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func coverCard(_ p: Project, _ a: Article, radius: CGFloat = 16) -> some View {
        Button { pick(.cover, p) } label: {
            ZStack {
                if let cover = a.coverPhoto {
                    ItemThumb(item: item(p, cover), side: 900)
                } else {
                    Rectangle().fill(PF.fill)
                }
                if a.coverPhoto == nil {
                    Label("选封面", systemImage: "photo.badge.plus").font(.headline).foregroundStyle(.secondary)
                } else {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Label("换封面", systemImage: "photo").font(.footnote.weight(.medium))
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .glassBackground(in: .capsule)
                        }
                        .padding(10)
                    }
                }
            }
            .aspectRatio(2.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            // A photo filling the card overflows it unclipped for taps: the platform tabs just above went to the cover.
            .contentShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(a.coverPhoto == nil ? "选封面" : "换封面")
        .accessibilityIdentifier("article-cover")
    }

    private func addButton(_ title: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label { Text(title) } icon: { Image(systemName: icon).environment(\.locale, Locale(identifier: "en")) }
                .font(.subheadline.weight(.medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }

    /// `page`: on the Mac's page of text (`macEditor`), in reading letters, the page's margins its own.
    private func blockRow(_ p: Project, _ a: Article, _ b: ArticleBlock, _ i: Int, page: Bool = false) -> some View {
        let text = Binding(get: { a.blocks.first { $0.id == b.id }?.text ?? "" }, set: { v in
            edit { art in if let k = art.blocks.firstIndex(where: { $0.id == b.id }) { art.blocks[k].text = v } }
        })
        return HStack(alignment: .top, spacing: 10) {
            Group {
                switch b.kind {
                case .heading:
                    TextField("小标题", text: text, axis: .vertical)
                        .font(page ? .system(size: 22, weight: .semibold) : .headline)
                        .focused($focusedBlock, equals: b.id)
                        .padding(.top, page ? 10 : 0)
                case .text:
                    TextField("正文", text: text, axis: .vertical)
                        .font(page ? .system(size: 19) : .body)
                        .lineSpacing(page ? 7 : 0)
                        .focused($focusedBlock, equals: b.id)
                case .photo:
                    VStack(alignment: .leading, spacing: 8) {
                        if let photo = b.photo {
                            ItemThumb(item: item(p, photo), side: 900)
                                .aspectRatio(ratio(p, photo), contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        TextField("图注（选填）", text: text, axis: .vertical).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if a.blocks.count > 1 || b.kind != .text || !b.text.isEmpty {
            Menu {
                Button("上移", systemImage: "arrow.up") { move(b.id, by: -1) }.disabled(i == 0)
                Button("下移", systemImage: "arrow.down") { move(b.id, by: 1) }.disabled(i == a.blocks.count - 1)
                Button("删除", systemImage: "trash", role: .destructive) { edit { art in art.blocks.removeAll { $0.id == b.id } } }
            } label: {
                Image(systemName: "ellipsis").foregroundStyle(.secondary).frame(width: 28, height: 28)
            }
            .accessibilityLabel("这一块的操作")
            .opacity(page && hoveredBlock != b.id ? 0 : 1)
            }
        }
        .padding(.horizontal, page ? 0 : 16).padding(.vertical, page ? 8 : 12)
        .onHover { inside in
            guard page else { return }
            if inside { hoveredBlock = b.id } else if hoveredBlock == b.id { hoveredBlock = nil }
        }
    }

    private func move(_ id: UUID, by step: Int) {
        edit { a in
            guard let i = a.blocks.firstIndex(where: { $0.id == id }), a.blocks.indices.contains(i + step) else { return }
            a.blocks.swapAt(i, i + step)
        }
    }

    // MARK: preview

    private func preview(_ p: Project, _ d: Draft, _ a: Article) -> some View {
        ScrollView {
            VStack(spacing: 16) {
                platformChips(d).padding(.horizontal, -16)
                switch platform {
                case .x: ArticleXPreview(project: p, article: a)
                case .xhs: ArticleXHSPreview(project: p, article: a)
                default: ArticleWXPreview(project: p, article: a)
                }
            }
            .macPhoneWidth()
            .padding(16)
            .frame(maxWidth: .infinity)
        }
    }

    // MARK: photos

    private func item(_ p: Project, _ photo: String) -> PItem {
        if let it = p.item(photo) { return it }
        let asset = library.asset(photo)
        return PItem(id: photo, w: asset?.pixelWidth ?? 1, h: asset?.pixelHeight ?? 1)
    }

    private func ratio(_ p: Project, _ photo: String) -> CGFloat {
        let it = item(p, photo)
        return it.w > 0 && it.h > 0 ? max(0.4, min(2.5, CGFloat(it.ratio))) : 1.5
    }
}

// MARK: - previews

/// The photo of a block, in its own shape.
private struct ArticleImage: View {
    @EnvironmentObject private var library: PhotoLibrary
    let project: Project
    let photo: String
    var side: CGFloat = 1100
    /// A cover: fills the frame it is given and is cropped to it, whatever the photo's shape.
    var crop = false

    var body: some View {
        let it = project.item(photo) ?? PItem(id: photo, w: library.asset(photo)?.pixelWidth ?? 1, h: library.asset(photo)?.pixelHeight ?? 1)
        let r = it.w > 0 && it.h > 0 ? max(0.4, min(2.5, CGFloat(it.ratio))) : 1.5
        if crop {
            Color.clear.overlay { ItemThumb(item: it, side: side).scaledToFill() }.clipped()
        } else {
            ItemThumb(item: it, side: side).aspectRatio(r, contentMode: .fit)
        }
    }
}

/// 公众号: the article page, then the card it is shared as.
struct ArticleWXPreview: View {
    let project: Project
    let article: Article

    var body: some View {
        VStack(spacing: 18) {
            VStack(alignment: .leading, spacing: 16) {
                Text(article.title.isEmpty ? "标题" : article.title)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(article.title.isEmpty ? .tertiary : .primary)
                Text(Date.now.formatted(.dateTime.year().month().day()))
                    .font(.footnote).foregroundStyle(.secondary)
                ForEach(article.blocks) { b in
                    switch b.kind {
                    case .heading:
                        if !b.text.isEmpty { Text(b.text).font(.system(size: 19, weight: .bold)).padding(.top, 4) }
                    case .text:
                        if !b.text.isEmpty { Text(b.text).font(.system(size: 16.5)).lineSpacing(7) }
                    case .photo:
                        if let photo = b.photo {
                            VStack(spacing: 6) {
                                ArticleImage(project: project, photo: photo)
                                if !b.text.isEmpty { Text(b.text).font(.footnote).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))

            VStack(alignment: .leading, spacing: 8) {
                Text("转发时的卡片").font(.footnote).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 0) {
                    Group {
                        if let cover = article.coverPhoto { ArticleImage(project: project, photo: cover, side: 900, crop: true) }
                        else { Rectangle().fill(PF.fill) }
                    }
                    .aspectRatio(2.35, contentMode: .fit)
                    .clipped()
                    VStack(alignment: .leading, spacing: 4) {
                        Text(article.title.isEmpty ? "标题" : article.title).font(.headline).lineLimit(2)
                        Text(article.summaryNow).font(.footnote).foregroundStyle(.secondary).lineLimit(3)
                    }
                    .padding(12)
                }
                .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 12))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("article-preview-wx")
    }
}

/// 小红书: a note of the article's photos (the cover first), its title (20 characters) and its words.
struct ArticleXHSPreview: View {
    let project: Project
    let article: Article

    var body: some View {
        let title = article.title.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 0) {
            if let cover = article.coverPhoto {
                ArticleImage(project: project, photo: cover, side: 1100)
                    .overlay(alignment: .topTrailing) {
                        if article.photos.count > 1 {
                            Text(verbatim: "1/\(min(article.photos.count, Platform.xhs.limit))")
                                .font(.caption.weight(.medium)).monospacedDigit()
                                .padding(.horizontal, 9).padding(.vertical, 4)
                                .glassBackground(in: .capsule)
                                .padding(10)
                        }
                    }
            } else {
                Rectangle().fill(PF.fill)
                    .aspectRatio(0.75, contentMode: .fit)
                    .overlay { Text("小红书至少要一张图：先选封面").font(.subheadline).foregroundStyle(.secondary) }
            }
            VStack(alignment: .leading, spacing: 10) {
                Text(title.isEmpty ? "标题" : String(title.prefix(20)))
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(title.isEmpty ? .tertiary : .primary)
                if title.count > 20 {
                    Text("小红书标题最多 20 字，后面的不会发出").font(.footnote).foregroundStyle(.orange)
                }
                if !article.words.isEmpty {
                    Text(article.words).font(.system(size: 15.5)).lineSpacing(5)
                }
            }
            .padding(16)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityIdentifier("article-preview-xhs")
    }
}

/// X: a long post, the cover over the title.
struct ArticleXPreview: View {
    let project: Project
    let article: Article

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let cover = article.coverPhoto {
                ArticleImage(project: project, photo: cover, side: 1100, crop: true)
                    .aspectRatio(2.0, contentMode: .fit)
                    .clipped()
            }
            VStack(alignment: .leading, spacing: 16) {
                Text(article.title.isEmpty ? "标题" : article.title)
                    .font(.system(size: 28, weight: .heavy))
                    .foregroundStyle(article.title.isEmpty ? .tertiary : .primary)
                ForEach(article.blocks) { b in
                    switch b.kind {
                    case .heading:
                        if !b.text.isEmpty { Text(b.text).font(.system(size: 21, weight: .bold)).padding(.top, 6) }
                    case .text:
                        if !b.text.isEmpty { Text(b.text).font(.system(size: 17)).lineSpacing(5) }
                    case .photo:
                        if let photo = b.photo {
                            VStack(spacing: 6) {
                                ArticleImage(project: project, photo: photo).clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                if !b.text.isEmpty { Text(b.text).font(.footnote).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
            }
            .padding(20)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemGroupedBackground), in: .rect(cornerRadius: 16))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityIdentifier("article-preview-x")
    }
}

// MARK: - photo sheet

/// The project's photos, one tap to pick (the cover) or several (the body), then 完成.
struct ArticlePhotoSheet: View {
    let pid: UUID
    let pick: ArticleView.Pick
    let done: ([String]) -> Void
    @EnvironmentObject private var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: [String] = []

    var body: some View {
        let photos = (store.project(pid)?.items ?? []).filter { !$0.isVideo }
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 3), count: 3), spacing: 3) {
                    ForEach(Array(photos.enumerated()), id: \.element.id) { i, it in
                        Button { tap(it.id) } label: {
                            ItemThumb(item: it, side: 400)
                                .aspectRatio(1, contentMode: .fit)
                                .overlay(alignment: .topTrailing) {
                                    if let n = chosen.firstIndex(of: it.id) {
                                        Text(pick == .cover ? "✓" : "\(n + 1)")
                                            .font(.caption.weight(.bold)).foregroundStyle(.white)
                                            .frame(width: 24, height: 24).background(Color.accentColor, in: .circle)
                                            .padding(6)
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("article-photo-\(it.id)")
                        .swipePickCell(i)
                    }
                }
                // The cover is one photo: picked by a tap.
                .swipePick(pick == .cover ? nil : SwipePick(count: photos.count, id: { photos[$0].id }, picked: chosen, set: { chosen = $0 }))
            }
            .navigationTitle(pick == .cover ? "选封面" : "插入照片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { done(chosen); dismiss() }
                        .disabled(chosen.isEmpty)
                        .accessibilityIdentifier("article-photos-done")
                }
            }
        }
        .presentationDetents([.large])
    }

    private func tap(_ id: String) {
        if pick == .cover { chosen = [id]; return }
        if let i = chosen.firstIndex(of: id) { chosen.remove(at: i) } else { chosen.append(id) }
    }
}
