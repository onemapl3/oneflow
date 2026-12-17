import PhotosUI
import Photos
import SwiftUI
import Vision

struct PostView: View {
    let pid: UUID
    /// The platform it opened on.
    let id: UUID
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var toaster: Toaster
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var router: Router
    @Environment(\.dismiss) private var dismiss
    /// The platform shown, once another was picked.
    @State private var on: UUID?
    @State private var page = 0
    @State private var picking = false
    /// A photo of the strip or the 朋友圈 grid being dragged: the bar to let it go on, to take it out, shows.
    @State private var photoDrag = false
    @State private var captioning = false
    @State private var publishing = false
    @State private var confirmDelete = false
    @State private var confirmRemove = false
    @State private var ready = false
    /// The style editor on this post's style.
    @State private var tuning = false
    /// The full-screen preview, opened on this photo.
    @State private var viewing: ViewerStart?
    @State private var saving = false
    /// 地点 being set (`PlaceEditor`).
    @State private var placing = false
    @State private var bgmEditing = false
    /// The photo last shown, kept when another platform is picked.
    @State private var lastPhoto: String?
    /// The cover's shape as drawn, by what it was drawn for: at 原比例 a card's is only certain once drawn.
    @State private var drawnCover: [String: CGFloat] = [:]
    /// The page's size, for the preview's room on the phone's page (kept while typing: the keyboard is not less room).
    @State private var pageSize: CGSize = .zero
    /// 封面 of a 发布稿 of a video: the photo being picked from the library.
    @State private var pickingCover = false
    @State private var coverPick: PhotosPickerItem?
    @State private var albumPicking = false
    @State private var albumPicks: [PhotosPickerItem] = []
    /// The Mac: 选图 and 封面 from files (`PhotoFiles`), or the cover from the project's photos; never the Photos app.
    @State private var choosingFiles = false
    @State private var coverFile = false
    @State private var coverAsk = false
    @State private var coverFromProject = false
    /// The Mac: 导出到文件夹… (the 发布稿's pictures as it sends them).
    @State private var exporting = false
    /// The caption field being typed in: the page brings the whole caption up over the keyboard.
    private enum CaptionField: Hashable { case title, body }
    @FocusState private var writing: CaptionField?
    /// The shown platform's status in full, opened from its chip.
    @State private var detailOpen = false
    /// Why 撤回 could not be done, shown in that detail (not a toast over the page).
    @State private var takeBackError: String?
    @ObservedObject private var machine = Machine.shared
    /// Another device's project (跨设备项目): nothing on its posts is changed or sent while that device cannot be reached.
    @ObservedObject private var space = SpaceSync.shared
    /// Whether a model is set (带平台推荐话题 needs one).
    @ObservedObject private var models = SubscriptionModels.shared

    var body: some View {
        if let p = store.project(pid), let d = p.draft(of: on ?? id) ?? p.draft(of: id),
           let t = d.target(on ?? id) ?? d.target(id) ?? d.targets.first {
            #if DEBUG && targetEnvironment(simulator)
            if let size = DemoSeed.previewViewport {
                GeometryReader { host in
                    let scale = min(1, host.size.width / size.width, host.size.height / size.height)
                    content(p, d, d.post(t), p.collection(d.cid), desktop: true)
                        .frame(width: size.width, height: size.height)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("preview-viewport")
                        .scaleEffect(scale)
                        .position(x: host.size.width / 2, y: host.size.height / 2)
                }
            } else {
                content(p, d, d.post(t), p.collection(d.cid))
            }
            #else
            content(p, d, d.post(t), p.collection(d.cid))
            #endif
        } else {
            Color.clear
        }
    }

    private func content(_ p: Project, _ d: Draft, _ post: Post, _ c: PCollection?, desktop: Bool = Dev.isMac) -> some View {
        let items = post.ids.compactMap { p.item($0) }
        let busy = post.isActive
        let remoteBlock = p.isRemote ? space.originStatus(for: p).blockReason : nil
        let locked = post.frozen == true || remoteBlock != nil
        let narrow = ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: 16) {
                    platforms(d, current: post.id, adding: remoteBlock == nil)
                    if let clip = post.clip {
                        clipPreview(p.item(clip))
                            .frame(maxHeight: max(1, pageSize.height - 72))
                        captionCard(d, post).disabled(locked)
                        clipOptions(p, d, post).disabled(locked)
                    } else if post.isVideo {
                        MusicVideoCard(pid: pid, post: post, project: p)
                            .id("\(post.id)|\(post.frozen == true)")
                            .frame(maxHeight: max(1, pageSize.height - 72))
                        captionCard(d, post).disabled(locked)
                        clipOptions(p, d, post).disabled(locked)
                    } else {
                        // The photos and the strip under them on the screen at once: on an iPad on its side the page is
                        // wider than it is tall, and a note's 3:4 as wide as the page went off the bottom.
                        let room = CGSize(width: max(pageSize.width - 32, 200),
                                          height: pageSize == .zero ? .infinity : max(pageSize.height - Self.narrowChrome, 240))
                        preview(p, post, c, items, place: d.selectedPlace ?? "", room: room)
                        PostStrip(project: p, post: post, page: $page, locked: locked) { pickPhotos(p, d) }
                        captionCard(d, post).disabled(locked)
                        options(p, d, post, c).disabled(locked)
                    }
                }
                .padding(.top, 6)
                // While writing, room under the options for the caption to stay up: a keystroke had the page measured
                // without the keyboard and a short one (a video's) fell back to its top.
                .padding(.bottom, writing == nil ? 24 : 420)
            }
            .scrollDismissesKeyboard(.interactively)
            // A way to put the keyboard away that is seen, not only the drag into it.
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    if writing != nil {
                        Spacer()
                        Button("完成") { writing = nil }
                            .fontWeight(.semibold)
                            .accessibilityIdentifier("post-caption-done")
                    }
                }
            }
            .onChange(of: writing) { was, field in
                // When the keyboard comes up; from the title to the body the caption is up already.
                guard was == nil, field != nil else { return }
                // The whole caption over the keyboard, not only the line typed in: its top near the top of the page,
                // once the keyboard is up.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    withAnimation { proxy.scrollTo("post-caption", anchor: UnitPoint(x: 0.5, y: 0.08)) }
                }
            }
        }
        return GeometryReader { geo in
            if desktop, geo.size.width >= 900 {
                VStack(spacing: 12) {
                    platforms(d, current: post.id, adding: remoteBlock == nil)
                    HStack(alignment: .top, spacing: 20) {
                        VStack(spacing: 12) {
                            if let clip = post.clip {
                                clipPreview(p.item(clip))
                                    .padding(.bottom, 12)
                            } else if post.isVideo {
                                MusicVideoCard(pid: pid, post: post, project: p)
                                    .id("\(post.id)|\(post.frozen == true)")
                                    .padding(.bottom, 12)
                            } else {
                                // All the column has over the strip, the window's whole height but the platforms and the
                                // strip: a guessed margin left a note's 3:4 short, and 朋友圈's grid ran past the window's
                                // bottom, under the strip.
                                GeometryReader { g in
                                    let room = CGSize(width: max(g.size.width - 32, 200), height: max(g.size.height, 200))
                                    let center = (post.platform == .mo && room.width > Self.compactMomentsWidth)
                                        || (Dev.isMac && (post.platform == .bili || post.platform == .wx))
                                    preview(p, post, c, items, place: d.selectedPlace ?? "", room: room)
                                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: center ? .center : .top)
                                }
                                PostStrip(project: p, post: post, page: $page, locked: locked) { pickPhotos(p, d) }
                                    .padding(.bottom, 12)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        ScrollView {
                            VStack(spacing: 16) {
                                captionCard(d, post).disabled(locked)
                                if post.clip != nil || post.isVideo {
                                    clipOptions(p, d, post).disabled(locked)
                                } else {
                                    options(p, d, post, c).disabled(locked)
                                }
                            }
                            .padding(.bottom, 24)
                        }
                        .frame(width: PF.macSide)
                    }
                    .padding(.horizontal, 12)
                }
                .padding(.top, 6)
            } else {
                narrow
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { s in if writing == nil { pageSize = s } }
        .safeAreaInset(edge: .bottom) {
            if p.isRemote { RemoteTransferBar() }
        }
        .modifier(PhotoDragWatch(active: $photoDrag, enabled: !locked && !busy && post.clip == nil && !post.isVideo))
        .overlay(alignment: .bottom) {
            if photoDrag {
                RemoveZone { id in PostStrip.leaveOut(id, post: post, project: p, store: store, toaster: toaster) }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }

        .navigationTitle(d.name ?? (d.isClip ? "视频发布稿" : d.isMusic ? "音乐视频" : "发布稿"))
        .navigationSubtitle(remoteBlock.map { post.isDraft ? $0 : PostStatus.line(post) + " · " + $0 }
                            ?? (post.isDraft ? "" : PostStatus.line(post)))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    // This platform.
                    if busy {
                        let s = post.last?.state(post.platform)
                        Button("撤回这次发布", systemImage: "arrow.uturn.backward") {
                            Task {
                                if let why = await PostStatus.takeBack(post.id, pid: pid, store: store) { takeBackError = why; detailOpen = true }
                            }
                        }
                            .disabled(s?.sent == true || s?.cancelling == true)
                    }
                    if let s = post.shown?.state(post.platform), s.published, let a = s.url, let url = URL(string: a), url.scheme == "https", url.host != nil {
                        Link(destination: url) { Label("查看\(post.platform.label)作品", systemImage: "link") }
                    }
                    if !post.isVideo && !post.isClip {
                        let n = min(post.ids.count, post.platform.limit)
                        Button(Dev.isMac ? "导出 \(n) 张到文件夹…" : "存入相簿（\(n) 张）", systemImage: "square.and.arrow.down") {
                            if Dev.isMac { exporting = true } else { saveToAlbum(p, post) }
                        }
                        .disabled(saving || post.ids.isEmpty)
                        .accessibilityIdentifier("post-save")
                    }
                    if d.targets.count > 1 {
                        Button("不发到\(post.platform.label)", systemImage: "minus.circle") { confirmRemove = true }
                            .disabled(busy || remoteBlock != nil)
                            .accessibilityIdentifier("post-remove-platform")
                    }
                    // Written apart for this platform (朋友圈's own words): back to the draft's, as the caption sheet had it.
                    if d.target(post.id)?.caption != nil, !locked {
                        Button("改回与其他平台相同的文案", systemImage: "arrow.uturn.backward") { store.shareCaption(pid, post.id) }
                            .accessibilityIdentifier("shareCaption")
                    }
                    Divider()
                    // The whole 发布稿.
                    if !d.isVideo {
                        Button("以这组照片新建音乐视频", systemImage: "music.note.tv") { makeMusicVideo(p, d) }
                            .disabled(d.ids.isEmpty || remoteBlock != nil)
                            .accessibilityIdentifier("post-make-video")
                    }
                    Button("创建副本", systemImage: "plus.square.on.square") {
                        // Another version, beside this one on the 发布 page (newest first).
                        if store.duplicatePost(pid, post.id) != nil { toaster.show("已创建副本") }
                    }
                    .disabled(remoteBlock != nil)
                    .accessibilityIdentifier("post-duplicate")
                    Button("删除这条发布稿", systemImage: "trash", role: .destructive) { confirmDelete = true }
                        .disabled(remoteBlock != nil)
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityIdentifier("postMenu")
            }
            if busy || !post.wentOut {
                ToolbarGap(.fixed, placement: .topBarTrailing)
                ToolbarItem(placement: .topBarTrailing) {
                    Button(busy ? "发布中" : "发布") { publishing = true }
                        .glassProminentButton()
                        .accessibilityIdentifier("openPublish")
                        // For overlong text, show the reason on the sheet, as the article editor does.
                        .disabled(busy || remoteBlock != nil || (post.bodyCount?.warning == nil && store.whyNotSend(post, in: p) != nil))
                }
            }
        }
        .sheet(isPresented: $picking) { PostPhotoPicker(pid: pid, id: post.id)
            .appEnv()
        }
        .photosPicker(isPresented: $albumPicking, selection: $albumPicks,
                      maxSelectionCount: d.targets.map(\.platform.limit).max() ?? Platform.xhs.limit,
                      selectionBehavior: .default, matching: .images, preferredItemEncoding: .current, photoLibrary: .shared())
        // Taken when the album closes: what is ticked then, in that order, is what the 发布稿 sends (取消 leaves it as it was).
        .onChange(of: albumPicking) { _, open in
            guard !open else { return }
            let ids = albumPicks.compactMap(\.itemIdentifier)
            guard ids != d.ids else { return }
            let found = library.assets(ids)
            let assets = ids.compactMap { found[$0] }
            if assets.count < ids.count { toaster.show("有 \(ids.count - assets.count) 张读不到：请检查照片访问权限") }
            store.setAlbumPhotos(assets, on: d.id, in: pid)
            page = 0
        }
        .photosPicker(isPresented: $pickingCover, selection: $coverPick, matching: .images, preferredItemEncoding: .current,
                      photoLibrary: .shared())
        .onChange(of: coverPick) { _, pick in
            guard let pick else { return }
            coverPick = nil
            guard let id = pick.itemIdentifier, library.asset(id) != nil else {
                toaster.show("这张图读不到：请检查照片访问权限")
                return
            }
            store.updateDraft(pid, d.id) { $0.cover = id }
        }
        .modifier(MacPostChoosers(pid: pid, draft: d.id, limit: d.targets.map(\.platform.limit).max() ?? Platform.xhs.limit,
                                  files: $choosingFiles, coverFile: $coverFile, coverAsk: $coverAsk,
                                  coverFromProject: $coverFromProject, exporting: $exporting,
                                  picked: { page = 0 }, export: { folder in exportPictures(p, post, to: folder) }))
        .fullScreenCover(isPresented: $tuning) { StyleEditor(pid: pid, postID: post.id)
            .appEnv()
        }
        .fullScreenCover(item: $viewing) { v in PostViewer(pid: pid, postID: post.id, start: v.index)
            .appEnv()
        }
        .sheet(isPresented: $captioning) {
            TopicsEditor(pid: pid, id: post.id).presentationDetents([.medium, .large])
            .appEnv()
        }
        .sheet(isPresented: $publishing) {
            PublishSheet(pid: pid, posts: [post.id],
                         offer: d.posts().filter { $0.id != post.id && $0.isDraft && store.whyNotSend($0, in: p) == nil }.map(\.id))
            .appEnv()
        }
        .confirmationDialog("删除这条发布稿？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                // A platform still going out stays, with the 发布稿 (its job on the 发布机 is followed and can be taken back).
                let going = d.posts().filter(\.isActive).map(\.platform.label)
                store.deletePost(pid, d.id)
                if going.isEmpty {
                    dismiss()
                    toaster.show(d.isClip ? "已删除发布稿，视频仍保留" : "已删除发布稿，照片仍保留")
                } else {
                    toaster.show("\(going.joined(separator: "、"))正在发布或定时中，先撤回才能删除；其余已删除")
                }
            }
        } message: {
            let kept = d.isClip ? "视频不受影响。" : "照片不受影响。"
            Text(d.targets.count > 1 ? "将删除\(d.posts().map(\.platform.label).joined(separator: "、"))，\(kept)" : kept)
        }
        .confirmationDialog("这条发布稿不发到\(post.platform.label)？", isPresented: $confirmRemove, titleVisibility: .visible) {
            Button("不发到\(post.platform.label)", role: .destructive) {
                let next = d.posts().first { $0.id != post.id }?.id
                store.deletePost(pid, post.id)
                on = next
            }
        } message: {
            if !post.isDraft { Text("只删除 App 中这个平台的发布记录，已发布的内容不受影响。") }
        }
        .draftBGM(isPresented: $bgmEditing, pid: pid, post: post)
        .sheet(isPresented: $placing) {
            PlaceEditor(pid: pid, id: post.id)
                .appEnv()
        }
        .task(id: post.id) {
            page = lastPhoto.flatMap { post.ids.firstIndex(of: $0) } ?? 0
        }
        .onChange(of: page) { _, i in if post.ids.indices.contains(i) { lastPhoto = post.ids[i] } }
        .task {
            if !ready {
                ready = true
                #if PUBFLOW_TESTING
                if router.rehearsal == id {
                    try? await Task.sleep(for: .seconds(1))
                    publishing = true
                }
                #endif
                #if DEBUG
                if DemoSeed.is("post-publish") || DemoSeed.is("post-mo-publish") { publishing = true }
                if DemoSeed.is("post-caption") { captioning = true }
                if DemoSeed.is("post-pick") { picking = true }
                #endif
            }
        }
        .onAppear { router.postsOpen += 1 }
        .onDisappear { router.postsOpen = max(0, router.postsOpen - 1) }
        .task(id: "\(post.id)|\(busy)") {
            while !Task.isCancelled, let r = store.project(pid)?.post(post.id)?.last, r.active {
                if let next = await StatusSync.refresh(r) { store.setRecord(next, post: post.id, pid: pid) }
                // Whether the Mac is there, for what the line under the platforms says (every 20 s at most).
                await Machine.shared.refresh()
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    // MARK: platforms

    /// 小红书 14 · 抖音 24 · 朋友圈 9, a dot each for where it stands, the one shown filled; + adds a platform the draft
    /// does not go to yet.
    private func platforms(_ d: Draft, current: UUID, adding: Bool = true) -> some View {
        let missing = adding ? Platform.cases(for: d).filter { d.target(on: $0) == nil } : []
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(d.posts()) { post in
                    let picked = post.id == current
                    // Once 发布 was pressed the chip says where it stands in a word; the one shown opens the whole of it.
                    let detail = picked && !post.isDraft
                    let button = Button {
                        if detail { takeBackError = nil; detailOpen = true } else { withAnimation(.smooth(duration: 0.2)) { on = post.id } }
                    } label: {
                        HStack(spacing: 6) {
                            StateDot(post: post, onTint: picked)
                            Text(post.platform.label).font(.subheadline.weight(.semibold))
                            Text(chip(post)).font(.subheadline).monospacedDigit().opacity(0.75)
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
                        PostStatusDetail(pid: pid, post: post, open: $detailOpen, takeBackError: $takeBackError) { publishing = true }
                            .presentationCompactAdaptation(.popover)
                    }
                }
                if !missing.isEmpty {
                    Menu {
                        ForEach(missing) { pl in
                            Button(pl.label) {
                                if let t = store.addTarget(pid, to: d.id, platform: pl) { withAnimation { on = t } }
                            }
                            .accessibilityIdentifier("add-\(pl.rawValue)")
                        }
                    } label: {
                        Image(systemName: "plus").font(.subheadline.weight(.semibold)).frame(height: 20)
                    }
                    .glassButton()
                    .accessibilityLabel("添加平台")
                    .accessibilityIdentifier("addPlatform")
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
        .scrollClipDisabled()
    }

    /// What a platform's chip says: how many photos it sends, or where it stands once 发布 was pressed (a set time
    /// short, so three chips still fit).
    private func chip(_ post: Post) -> String {
        if post.dryRunDone { return "试运行" }
        if post.takenBack { return "已撤回" }
        switch post.standing {
        case 0: return post.last.flatMap { $0.scheduled.map(shortTime) } ?? "发布中"
        case 2: return "失败"
        case 3: return "已发布"
        default: return post.isVideo || post.isClip ? (post.platform == .mo ? "手动" : "") : "\(post.ids.count)"
        }
    }

    /// 存到相簿: the post's photos as it sends them (its style, 比例 and single-photo colors), in posting order.
    private func saveToAlbum(_ p: Project, _ post: Post) {
        let items = post.ids.prefix(post.platform.limit).compactMap { p.item($0) }
        guard !items.isEmpty, !saving else { return }
        saving = true
        toaster.show("正在存入 \(items.count) 张…")
        Task {
            let out = await AlbumSaver.save(items, styles: post.albumStyles, store: store, library: library, project: p)
            saving = false
            toaster.show(AlbumSaver.message(out))
        }
    }

    /// The Mac's 导出到文件夹…: what 存入相簿 saves, as JPEG files in the folder chosen, shown in the Finder.
    private func exportPictures(_ p: Project, _ post: Post, to folder: URL) {
        let items = post.ids.prefix(post.platform.limit).compactMap { p.item($0) }
        guard !items.isEmpty, !saving else { return }
        saving = true
        toaster.show("正在导出 \(items.count) 张…")
        Task {
            let out = await AlbumSaver.save(items, styles: post.albumStyles, store: store, library: library, folder: folder, project: p)
            saving = false
            toaster.show(AlbumSaver.message(out, folder: folder))
        }
    }

    // MARK: preview

    /// The phone's page over and under the photos: the platforms, the strip, the gaps between them and a margin.
    static let narrowChrome: CGFloat = 156
    private static let compactMomentsWidth: CGFloat = 600

    /// The largest box of shape `r` (width / height) inside `room`.
    static func fit(_ r: CGFloat, in room: CGSize) -> CGSize {
        let w = min(room.width, room.height * r)
        return CGSize(width: w.rounded(.down), height: (w / r).rounded(.down))
    }

    /// The photos as the platform shows them once posted, as large as `room` (the space for them, inside the page's
    /// 16-point edges) allows and no larger: nothing off the window, nothing under the strip.
    @ViewBuilder
    private func preview(_ p: Project, _ post: Post, _ c: PCollection?, _ items: [PItem], place: String, room: CGSize) -> some View {
        if items.isEmpty {
            ContentUnavailableView {
                Label("未选择照片", systemImage: "photo.on.rectangle")
            } actions: {
                Button("选图") { if let d = p.draft(of: post.id) { pickPhotos(p, d) } }
                    .glassProminentButton()
                    .accessibilityIdentifier("post-empty-pick")
            }
            .frame(height: 320)
        } else if post.platform == .mo {
            let limit = room.width > Self.compactMomentsWidth ? max(PF.macPhone, room.height) : PF.macPhone
            MomentsCard(project: p, post: post, coll: c, place: place, locked: post.frozen == true, maxHeight: room.height,
                        open: { i in viewing = ViewerStart(ids: post.ids, index: i) }, write: { writing = .body })
                .frame(width: min(room.width, limit))
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16)
        } else {
            let first = items[0], firstStyle = post.shownStyle(for: first.id, library: library)
            let coverKey = "\(first.id)|\(first.editKey)|\(firstStyle.hashValue)|\(post.aspect.rawValue)"
            let cover = drawnCover[coverKey] ?? RenderedPreview.shape(of: first, style: firstStyle, aspect: post.aspect, frame: 1)
            let pages = TabView(selection: $page) {
                ForEach(items.indices, id: \.self) { i in
                    LivePhotoPlayer(item: items[i], style: post.shownStyle(for: items[i].id, library: library), aspect: post.aspect, frame: i + 1,
                                    sends: post.keepsLive) {
                        RenderedPreview(item: items[i], style: post.shownStyle(for: items[i].id, library: library), frame: i + 1, width: 1080, aspect: post.aspect,
                                        drawn: i == 0 ? { r in if drawnCover[coverKey] != r { drawnCover[coverKey] = r } } : nil,
                                        quick: i == 0)
                            // On the photo, not around the player: an identifier around it would name its 实况 mark too.
                            .accessibilityAddTraits(.isButton)
                            .accessibilityIdentifier("post-preview-\(i)")
                    }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        // Tap for the full-screen preview (swipe, zoom, 调整此张).
                        .contentShape(Rectangle())
                        .onTapGesture { viewing = ViewerStart(ids: post.ids, index: i) }
                        .tag(i)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            switch post.platform {
            case .dy, .bili, .wx:
                PhotoFeedPreview(post: post, items: items, room: room, cover: cover, page: page,
                                 open: { index in viewing = ViewerStart(ids: post.ids, index: index) }) { pages }
                    .id(post.id)
            default:
                let box = Self.fit(min(max(cover, 0.75), 4.0 / 3), in: room)
                pages
                    .frame(width: box.width, height: box.height)
                    .clipped()
                    .overlay { Rectangle().strokeBorder(Color.primary.opacity(0.14), lineWidth: 1).allowsHitTesting(false) }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("post-frame")
                    .overlay(alignment: .topTrailing) {
                        if items.count > 1 {
                            Text(verbatim: "\(min(page, items.count - 1) + 1)/\(items.count)")
                                .font(.caption.weight(.medium))
                                .monospacedDigit()
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .glassBackground(in: .capsule)
                                .padding(10)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
            }
        }
    }

    /// The video, playing as it goes out (its own shape, between 9:16 and 16:9), or why it cannot.
    @ViewBuilder
    private func clipPreview(_ video: PItem?) -> some View {
        if let video {
            // The large picture of a 发布稿, like the photos' (UI-SPEC §10: 大图圆角 0); on the Mac's wide window as tall as
            // the window allows.
            ClipPlayer(item: video)
                .frame(maxWidth: .infinity)
                .clipped()
                .padding(.horizontal, 16)
        } else {
            // A 发布稿 of 发布 → 新建 has no project the person knows of: its video came from the album.
            if store.project(pid)?.inbox == true {
                ContentUnavailableView("视频已不在相册里", systemImage: "video.slash", description: Text("在「发布」里新建一条视频发布稿，重新选这个视频。"))
                    .frame(height: 280)
            } else {
                ContentUnavailableView("视频已不在项目里", systemImage: "video.slash", description: Text("在项目里重新添加这个视频，再新建发布稿。"))
                    .frame(height: 280)
            }
        }
    }

    @ViewBuilder
    private func clipOptions(_ p: Project, _ d: Draft, _ post: Post) -> some View {
        let cover = Clip.supportsCover(post.platform)
        if cover || post.platform == .xhs {
            VStack(spacing: 0) {
                // A music video's first frame is its first photo.
                if cover { coverRow(d, post, video: d.clip.flatMap { p.item($0) } ?? (d.isMusic ? post.ids.first.flatMap { p.item($0) } : nil)) }
                if post.platform == .xhs {
                    if cover { Divider().padding(.leading, 14) }
                    placeRow(d)
                }
            }
            .background(PF.card, in: RoundedRectangle(cornerRadius: PF.cardRadius, style: .continuous))
            .padding(.horizontal, 16)
        }
    }

    /// 封面: the photo picked for it (选择封面), else the video's first frame, each platform's default. Every platform
    /// goes out with the same one.
    private func coverRow(_ d: Draft, _ post: Post, video: PItem?) -> some View {
        let cover = post.frozen == true ? post.cover : d.cover
        return HStack(spacing: 12) {
            Button { chooseCover() } label: {
                HStack(spacing: 12) {
                    Group {
                        if let cover {
                            ItemThumb(item: PItem(id: cover, w: 1, h: 1), side: 180)
                        } else if let video {
                            ItemThumb(item: video, side: 180)
                        } else {
                            Rectangle().fill(PF.fill)
                        }
                    }
                    .frame(width: 42, height: 56)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("封面").foregroundStyle(.primary)
                        Text(cover == nil ? (post.platform == .bili ? "使用 B 站推荐封面" : "默认使用视频第一帧") : post.frozen == true ? "已发布的封面" : "已选封面")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if post.frozen != true {
                        Text(cover == nil ? "选择封面" : "更换").foregroundStyle(Color.accentColor)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("clip-cover")
            if cover != nil && post.frozen != true {
                Button("恢复默认") { store.updateDraft(pid, d.id) { $0.cover = nil } }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("clip-cover-default")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    /// 选择封面: the album on the phone; on the Mac the project's photos or a file (straight to a file when the project
    /// has no photos).
    private func chooseCover() {
        guard Dev.isMac else {
            pickingCover = true
            return
        }
        if store.project(pid)?.items.contains(where: { !$0.isVideo }) == true { coverAsk = true } else { coverFile = true }
    }

    /// 选图: a project's 发布稿 picks among the project's photos; one of 发布 → 新建 in the album, its photos ticked.
    private func pickPhotos(_ p: Project, _ d: Draft) {
        guard p.inbox == true else {
            picking = true
            return
        }
        if Dev.isMac {
            choosingFiles = true
            return
        }
        albumPicks = d.ids.map { PhotosPickerItem(itemIdentifier: $0) }
        albumPicking = true
    }

    private func makeMusicVideo(_ p: Project, _ d: Draft) {
        let photos = d.ids.filter { p.item($0)?.isVideo != true }
        Task {
            let pick = await MusicLibrary.shared.pick()
            guard let first = store.addMusicVideo(pid, cid: d.cid, photos: photos, song: pick.song) else { return }
            store.updateDraft(pid, first) { m in
                m.caption = d.caption
                m.place = d.place
            }
            withAnimation(.smooth(duration: 0.2)) { on = first }
            toaster.show(pick.failed ? "曲库音乐读取失败，已创建无声视频，请在「编辑视频」中选择音乐" : "已新建音乐视频发布稿，原图文发布稿保留")
        }
    }

    /// The photos' collection dressed in this post's style, for the music video maker.
    private func styled(_ c: PCollection?, _ post: Post) -> PCollection {
        var x = c ?? PCollection(name: "")
        x.style = post.styleNow
        x.photoMarkLooks = post.photoMarkLooks
        return x
    }

    // MARK: caption

    private func captionCard(_ d: Draft, _ post: Post) -> some View {
        let mo = post.platform == .mo
        return VStack(alignment: .leading, spacing: 0) {
            if !mo {
                HStack(spacing: 8) {
                    TextField("添加标题", text: captionText(post, \.title))
                        .font(.headline)
                        .focused($writing, equals: .title)
                        .accessibilityIdentifier("post-title")
                    // 小红书 takes 20 characters of title.
                    if post.platform == .xhs, !post.caption.title.isEmpty {
                        let n = post.caption.title.count
                        Text(verbatim: "\(n)/20").font(.caption).monospacedDigit()
                            .foregroundStyle(n > 20 ? Color.red : Color.secondary)
                    }
                }
                .padding(.horizontal, 14)
                .frame(minHeight: 46)
                Divider().padding(.leading, 14)
            }
            if let count = post.bodyCount, count.count > 0 {
                BodyCounter(value: count)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
            }
            TextField(mo ? "添加文案" : "添加正文", text: captionText(post, \.body), axis: .vertical)
                .lineLimit(mo ? 3...10 : 4...14)
                .focused($writing, equals: .body)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .accessibilityIdentifier("post-body")
            if mo ? post.caption.body.isEmpty : post.caption.title.isEmpty && post.caption.body.isEmpty {
                Divider().padding(.leading, 14)
                WriteForMe(pid: pid, id: post.id)
            }
            if mo {
                Divider().padding(.leading, 14)
                placeRow(d)
            } else {
                Divider().padding(.leading, 14)
                Button { captioning = true } label: {
                    HStack(spacing: 8) {
                        Text("话题").foregroundStyle(.primary)
                        Spacer()
                        if post.caption.tags.isEmpty {
                            Text("添加话题").foregroundStyle(.secondary)
                        } else {
                            Text(post.caption.tags.map { "#" + $0 }.joined(separator: " "))
                                .foregroundStyle(Color.accentColor).lineLimit(1)
                        }
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 46)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("editCaption")
            }
            if post.platform == .xhs || post.platform == .dy {
                let model = models.available || CaptionAgent.byCodex
                let on = post.suggestTopics != false && model
                let reason = models.configured ? "未同意共享" : "未设置模型"
                Divider().padding(.leading, 14)
                Button {
                    store.updatePost(pid, post.id) { $0.suggestTopics = !on }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: on ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(on ? Color.accentColor : Color.secondary)
                        Text("带平台推荐话题").foregroundStyle(model ? .primary : .secondary)
                        Spacer()
                        if !model { Text(reason).foregroundStyle(.secondary) }
                    }
                    .padding(.horizontal, 14)
                    .frame(minHeight: 46)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!model)
                .accessibilityIdentifier("suggestTopics")
                .accessibilityValue(!model ? reason : on ? "已勾选" : "未勾选")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .background(PF.card, in: RoundedRectangle(cornerRadius: PF.cardRadius, style: .continuous))
        .padding(.horizontal, 16)
        .id("post-caption")
    }

    /// A field of the caption of the platform shown, written as it is typed (as in the caption editor).
    private func captionText(_ post: Post, _ kp: WritableKeyPath<Caption, String>) -> Binding<String> {
        Binding(
            get: { store.project(pid)?.post(post.id)?.caption[keyPath: kp] ?? "" },
            set: { v in
                store.updatePost(pid, post.id) {
                    $0.caption[keyPath: kp] = v
                    if $0.caption.title.isEmpty, $0.caption.body.isEmpty { $0.caption.generatedBy = nil }
                }
            }
        )
    }

    // MARK: options

    private func options(_ p: Project, _ d: Draft, _ post: Post, _ c: PCollection?) -> some View {
        VStack(spacing: 0) {
            styleRow(post)
            if post.platform == .xhs {
                Divider().padding(.leading, 14)
                placeRow(d)
            }
            if post.platform == .dy || post.platform == .xhs {
                Divider().padding(.leading, 14)
                bgmRow(p, d, post)
            }
            let live = liveCount(post)
            if (post.platform == .mo && !post.isClip) || post.platform == .xhs {
                Divider().padding(.leading, 14)
                visibilityRow(post)
            }
            if live > 0 {
                Divider().padding(.leading, 14)
                RowSwitch(title: "保留实况照片", isOn: Binding(get: { post.keepsLive }, set: { value in
                    store.updatePost(pid, post.id) { $0.live = value }
                })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("保留实况照片")
                        Text(post.keepsLive
                             ? "\(live) 张实况照片发出后仍是实况，不加水印，边框照常"
                             : "包含 \(live) 张实况照片")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 9)
                .accessibilityIdentifier("post-live")
            }
        }
        .background(PF.card, in: RoundedRectangle(cornerRadius: PF.cardRadius, style: .continuous))
        .padding(.horizontal, 16)
    }

    private func visibilityRow(_ post: Post) -> some View {
        WhoCanSee(pid: pid, post: post)
    }
}

struct WhoCanSee: View {
    let pid: UUID
    let post: Post
    @EnvironmentObject private var store: Store

    var body: some View {
        let isPrivate = post.visibility == "private"
        Menu {
            Picker("谁可以看", selection: Binding(get: { post.visibility == "private" ? "private" : "public" },
                                               set: { v in store.updatePost(pid, post.id) { $0.visibility = v == "private" ? "private" : nil } })) {
                Label("公开", systemImage: "globe").tag("public")
                Label("仅自己可见", systemImage: "lock").tag("private")
            }
        } label: {
            HStack(spacing: 8) {
                Text("谁可以看").foregroundStyle(.primary)
                Spacer()
                Label(isPrivate ? "仅自己可见" : "公开", systemImage: isPrivate ? "lock.fill" : "globe")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(.secondary)
                Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("post-visibility")
    }
}

extension PostView {

    private func placeRow(_ d: Draft) -> some View {
        Button {
            placing = true
        } label: {
            HStack(spacing: 8) {
                Text("地点").foregroundStyle(.primary)
                Spacer()
                Text(d.selectedPlace ?? "不添加").foregroundStyle(.secondary).lineLimit(1)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("postPlace")
    }
}

struct PlaceEditor: View {
    let pid: UUID
    /// The platform it was opened on.
    let id: UUID
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var on = false
    @State private var name = ""
    /// The names of where the photos were taken, the closest first.
    @State private var spots: [String] = []
    @State private var looking = true
    @FocusState private var typing: Bool

    var body: some View {
        let d = store.project(pid)?.draft(of: id)
        let platforms = Set(d?.targets.map(\.platform) ?? [])
        let here = d?.target(id)?.platform ?? .xhs
        NavigationStack {
            Form {
                Section {
                    // The app's switch, the whole row tapped (UI-SPEC 主题色和状态色).
                    RowSwitch(title: "带上地点", isOn: $on.animation(.smooth(duration: 0.2))) { Text("带上地点") }
                        .accessibilityIdentifier("place-on")
                } footer: {
                    // One line a group (UI-SPEC 说明文字): off, that nothing of it goes; on, that the other platform goes
                    // with the same one.
                    if !on {
                        Text("发出的内容不含地点。")
                    } else if platforms.isSuperset(of: [.xhs, .mo]) {
                        Text("小红书和朋友圈使用同一地点。")
                    }
                }
                if on {
                    Section {
                        TextField("地点名称", text: $name)
                            .focused($typing)
                            .submitLabel(.done)
                            .onSubmit(finish)
                            .accessibilityIdentifier("place-field")
                    } footer: {
                        Text(here == .mo ? "发布时选微信中同名或相近的地点，没有时写在文案末尾。" : "发布时选小红书中同名或相近的地点，没有时不添加。")
                    }
                    if looking || !spots.isEmpty {
                        Section("照片拍摄地点") {
                            if spots.isEmpty { ProgressView().frame(maxWidth: .infinity) }
                            ForEach(spots, id: \.self) { s in
                                Button {
                                    name = s
                                    typing = false
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "mappin.and.ellipse").foregroundStyle(.secondary)
                                        Text(s).foregroundStyle(.primary)
                                        Spacer()
                                        if name.trimmingCharacters(in: .whitespacesAndNewlines) == s {
                                            Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(Color.accentColor)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("place-spot-\(s)")
                            }
                        }
                    }
                }
            }
            .macSheetFit()
            .navigationTitle("地点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成", action: finish).accessibilityIdentifier("place-done")
                }
            }
        }
        .onAppear {
            name = d?.selectedPlace ?? ""
            on = !name.isEmpty
        }
        .task(id: on) {
            if on, looking { await loadSuggestions() }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(Color(.systemGroupedBackground))
    }

    private func loadSuggestions() async {
        guard let p = store.project(pid), let post = p.post(id) else { return }
        var out: [String] = []
        func add(_ s: String) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty, !out.contains(t), out.count < 8 { out.append(t) }
        }
        add(post.isClip ? "" : post.styleNow.manual.location)
        spots = out
        for item in (post.clip.map { [$0] } ?? Array(post.ids.prefix(12))).compactMap({ p.item($0) }) {
            guard !Task.isCancelled, out.count < 8 else { break }
            let info = await PhotoInfoCache.shared.info(for: item, library: library)
            if let area = PublishRun.area(info.place) { add(area) }
            if let latitude = info.lat, let longitude = info.lon {
                for spot in await PhotoInfoCache.shared.spots(latitude, longitude) { add(spot) }
            }
            guard !Task.isCancelled else { return }
            spots = out
        }
        if !Task.isCancelled { looking = false }
    }

    private func finish() {
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = on ? typed : ""
        if let did = store.project(pid)?.draft(of: id)?.id {
            store.updateDraft(pid, did) { $0.place = value }
        }
        dismiss()
    }
}

extension PostView {

    private func bgmRow(_ p: Project, _ d: Draft, _ post: Post) -> some View {
        let b = d.bgm
        let text: String
        // The part stays whole; a long title gives way.
        let part = b?.part(for: post, in: p)
        if let b, let title = b.songTitle {
            text = title
        } else if post.platform == .dy, let b, b.douyin != nil {
            text = b.recommend == true ? "抖音推荐" : "抖音曲库 · \(b.search ?? "")"
        } else {
            text = "不配乐"
        }
        return Button {
            bgmEditing = true
        } label: {
            HStack(spacing: 8) {
                Text("配乐").foregroundStyle(.primary)
                Spacer()
                Text(text).foregroundStyle(.secondary).lineLimit(1)
                if let part {
                    Text("· " + part).foregroundStyle(.secondary).monospacedDigit().lineLimit(1).layoutPriority(1)
                }
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(post.frozen == true)
        .accessibilityIdentifier("postBGM")
    }

    /// Live Photos among the photos a 小红书 post sends (0 on other platforms).
    private func liveCount(_ post: Post) -> Int {
        guard post.platform.takesLive, !post.isVideo, !post.isClip else { return 0 }
        return post.ids.prefix(post.platform.limit).filter { LivePhoto.isLive(library.asset($0)) }.count
    }

    /// 样式: this draft's frame and watermark, and this platform's 比例, opened in the style editor. Another version is
    /// another draft (创建副本).
    private func styleRow(_ post: Post) -> some View {
        Button { tuning = true } label: {
            HStack(spacing: 8) {
                Text("样式").foregroundStyle(.primary)
                Spacer()
                Text(verbatim: post.styleNow.summary(store.settings.signature.source))
                    .foregroundStyle(.secondary).lineLimit(1)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("postLook")
    }
}

struct StateDot: View {
    let post: Post
    /// On a filled chip (the platform shown): ringed in white, so it shows on the app's color.
    var onTint = false

    var body: some View {
        if post.dryRunDone {
            // A 试运行 that stopped before the Post button: a 青瓷 ring, done but not out (a filled dot is out).
            Circle().strokeBorder(onTint ? Color.white : PF.ok, lineWidth: 1.5).frame(width: 7, height: 7)
        } else {
            standingDot
        }
    }

    @ViewBuilder private var standingDot: some View {
        switch post.standing {
        case 1: Circle().strokeBorder(onTint ? Color.white : Color.secondary, lineWidth: 1).frame(width: 7, height: 7)
        case 0: dot(.orange)
        case 2: dot(.red)
        default: dot(PF.ok)
        }
    }

    private func dot(_ c: Color) -> some View {
        Circle().fill(c)
            .overlay { if onTint { Circle().strokeBorder(Color.white, lineWidth: 1) } }
            .frame(width: 7, height: 7)
    }
}

/// "21:00" today, "明天 8:00", else "11/28 21:00": a set time short enough for a chip.
func shortTime(_ d: Date) -> String {
    let cal = Calendar.current
    let f = DateFormatter()
    if cal.isDateInToday(d) {
        f.dateFormat = "HH:mm"
        return f.string(from: d)
    }
    if cal.isDateInTomorrow(d) {
        f.dateFormat = "H:mm"
        return "明天 " + f.string(from: d)
    }
    f.dateFormat = "M/d HH:mm"
    return f.string(from: d)
}

// MARK: - photo strip

/// The photos this platform sends, in the draft's order: tap to look, drag to reorder (every platform takes the order),
/// 选图 to change which ones it sends.
struct PostStrip: View {
    let project: Project
    let post: Post
    @Binding var page: Int
    /// A platform that went out: its photos are looked at, not moved or changed.
    var locked = false
    let onPick: () -> Void
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var toaster: Toaster

    var body: some View {
        HStack(spacing: 10) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(post.ids.enumerated()), id: \.element) { i, id in
                            if let it = project.item(id) {
                                let live = LiveMark.of(it, sends: post.keepsLive, library: library)
                                ItemThumb(item: it, side: 180)
                                    .frame(width: 56, height: 56)
                                    .overlay(alignment: .bottomLeading) { if let live { LiveGlyph(mark: live) } }
                                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(i == page && !post.isVideo && post.platform != .mo ? Color.accentColor : Color.clear, lineWidth: 2)
                                    }
                                    .id(id)
                                    .onTapGesture { withAnimation { page = i } }
                                    .draggable(id) { DragThumb(item: it, library: library, size: 60, side: 150) }
                                    .dropDestination(for: String.self) { dropped, _ in
                                        guard !locked, let s = dropped.first, s != id, post.ids.contains(s) else { return false }
                                        withAnimation(.smooth) {
                                            store.updatePost(project.id, post.id) { p in
                                                guard let from = p.ids.firstIndex(of: s), let to = p.ids.firstIndex(of: id) else { return }
                                                p.ids.remove(at: from)
                                                p.ids.insert(s, at: to)
                                            }
                                        }
                                        return true
                                    }
                                    .contextMenu {
                                        // First in the draft: every platform sending it opens on it.
                                        if i > 0 && !locked {
                                            Button("设为全稿首图", systemImage: "arrow.left.to.line") {
                                                store.makeCover(id, on: post.id, in: project.id)
                                            }
                                        }
                                        if !locked {
                                        Button("不发到\(post.platform.label)", systemImage: "minus.circle", role: .destructive) {
                                            Self.leaveOut(id, post: post, project: project, store: store, toaster: toaster)
                                        }
                                        }
                                    } preview: {
                                        PostPhotoPreview(item: it, post: post, frame: i + 1, store: store, library: library, autoplay: true)
                                    }
                                    .accessibilityValue(live != nil ? "实况" : "")
                                    .accessibilityIdentifier("strip-\(i)")
                            }
                        }
                    }
                }
                .accessibilityIdentifier("post-strip")
                .onChange(of: page) { _, p in
                    guard post.ids.indices.contains(p) else { return }
                    withAnimation { proxy.scrollTo(post.ids[p], anchor: .center) }
                }
            }
            Button(action: onPick) {
                VStack(spacing: 1) {
                    Text(verbatim: "\(post.ids.count)/\(post.platform.limit)").font(.caption.weight(.medium)).monospacedDigit()
                    Text("选图").font(.caption.weight(.semibold))
                }
                .padding(.horizontal, 2)
            }
            .glassButton()
            .disabled(locked)
            .accessibilityIdentifier("pickPhotos")
        }
        .frame(height: 62)
        .padding(.horizontal, 16)
    }
}

// MARK: - 朋友圈 preview

struct MomentsCard: View {
    let project: Project
    let post: Post
    let coll: PCollection?
    /// Shown under the photos, as WeChat shows where a post was made; "" for none.
    var place = ""
    /// Gone out: looked at, not reordered.
    var locked = false
    /// The most the card may be tall (the room on the page): in a short window the photos are smaller, the text is not.
    var maxHeight: CGFloat = .infinity
    /// A cell tapped: the full-screen preview on that photo.
    var open: (Int) -> Void = { _ in }
    var write: () -> Void = {}
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    /// The text column's width: the photos take it, three a row.
    @State private var columnWidth: CGFloat = 0
    /// The card's height but the photos' (name, text, place, 刚刚, padding), measured.
    @State private var besides: CGFloat = 0

    private static let link = Color(hex: 0x576B95)

    var body: some View {
        let items = post.ids.prefix(9).compactMap { project.item($0) }
        let name = store.settings.signature.text.isEmpty ? "我" : store.settings.signature.text
        HStack(alignment: .top, spacing: 11) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(LinearGradient(colors: [Color(hex: 0x8C6A4A), Color(hex: 0x4A3426)], startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: 42, height: 42)
                .overlay(Text(String(name.prefix(1))).font(.custom("SnellRoundhand-Bold", size: 22)).foregroundStyle(.white))
            VStack(alignment: .leading, spacing: 7) {
                Text(name).font(.subheadline.weight(.semibold)).foregroundStyle(Self.link)
                if !post.caption.body.isEmpty {
                    Text(post.caption.body).font(.subheadline).lineSpacing(3).lineLimit(6)
                        .fixedSize(horizontal: false, vertical: Dev.isMac)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: write)
                }
                grid(items)
                if !place.isEmpty {
                    Text(place).font(.caption).foregroundStyle(Self.link).lineLimit(1)
                        .accessibilityIdentifier("moments-place")
                }
                Text("刚刚").font(.caption).foregroundStyle(.secondary)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { columnWidth = $0 }
        }
        .padding(14)
        .background(PF.card, in: RoundedRectangle(cornerRadius: PF.cardRadius, style: .continuous))
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
            let b = (h - gridHeight(items, cell: cellSide(items))).rounded()
            if abs(b - besides) > 0.5 { besides = b }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("moments-\(items.count)")
    }

    /// A cell's side: three a row across the text column, with WeChat's narrow gaps; smaller when the card would be
    /// taller than `maxHeight`.
    private func cellSide(_ items: [PItem]) -> CGFloat {
        let wide = columnWidth > 0 ? max(56, ((columnWidth - 8) / 3).rounded(.down)) : 84
        guard maxHeight.isFinite, besides > 0 else { return wide }
        let room = maxHeight - besides
        let rows = CGFloat(items.count == 1 ? 2 : items.count == 4 ? 2 : (items.count + 2) / 3)
        // One photo: a square of two cells, as tall as it is wide when upright, as tall as wide ÷ its shape when sideways.
        let tall = items.count == 1 ? (room * max(single(items), 1) - 4) / 2 : (room - (rows - 1) * 4) / rows
        return max(40, min(wide, tall.rounded(.down)))
    }

    /// One photo's shape, drawn larger than a cell.
    private func single(_ items: [PItem]) -> CGFloat {
        guard let it = items.first else { return 1 }
        return max(0.4, min(2.5, RenderedPreview.shape(of: it, style: post.frameStyle(for: it.id), aspect: post.aspect, frame: 1)))
    }

    /// How tall the photos are with cells `cell` on a side.
    private func gridHeight(_ items: [PItem], cell: CGFloat) -> CGFloat {
        if items.isEmpty { return 0 }
        if items.count == 1 { let side = cell * 2 + 4; return single(items) >= 1 ? side / single(items) : side }
        let rows = CGFloat(items.count == 4 ? 2 : (items.count + 2) / 3)
        return rows * cell + (rows - 1) * 4
    }

    /// As WeChat lays them out: one photo larger in its own shape, four two by two, else three a row.
    @ViewBuilder
    private func grid(_ items: [PItem]) -> some View {
        let cell = cellSide(items)
        if items.count == 1, let it = items.first {
            let r = single(items)
            let side = cell * 2 + 4
            photo(it, 0, w: r >= 1 ? side : side * r, h: r >= 1 ? side / r : side, pixels: 480)
        } else {
            let cols = items.count == 4 ? 2 : 3
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(cell), spacing: 4), count: cols), alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.element.id) { i, it in
                    photo(it, i, w: cell, h: cell, pixels: cell > 150 ? 720 : 300)
                }
            }
        }
    }

    @ViewBuilder
    private func photo(_ it: PItem, _ i: Int, w: CGFloat, h: CGFloat, pixels: CGFloat) -> some View {
        let live = LiveMark.of(it, sends: post.keepsLive, library: library)
        let view = RenderedPreview(item: it, style: post.shownStyle(for: it.id, library: library), frame: i + 1, width: pixels, aspect: post.aspect, fill: true)
            .frame(width: w, height: h)
            .overlay(alignment: .topLeading) { if let live { LiveGlyph(mark: live) } }
            .contentShape(Rectangle())
            .onTapGesture { open(i) }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("第 \(i + 1) 张照片")
            .accessibilityAddTraits(.isButton)
            .accessibilityValue(live != nil ? "实况" : "")
            .accessibilityIdentifier("mo-cell-\(i)")
        if locked {
            view
        } else {
            view
                .draggable(it.id) { DragThumb(item: it, library: library, size: 72, side: 150) }
                .dropDestination(for: String.self) { dropped, _ in move(dropped.first, to: it.id) }
        }
    }

    /// Photo `s` dropped on photo `id`: it takes that place, the others move along.
    private func move(_ s: String?, to id: String) -> Bool {
        guard !locked, let s, s != id, post.ids.contains(s) else { return false }
        withAnimation(.smooth) {
            store.updatePost(project.id, post.id) { p in
                guard let from = p.ids.firstIndex(of: s), let to = p.ids.firstIndex(of: id) else { return }
                p.ids.remove(at: from)
                p.ids.insert(s, at: to)
            }
        }
        return true
    }
}

extension PostStrip {
    @MainActor
    static func leaveOut(_ id: String, post: Post, project: Project, store: Store, toaster: Toaster) {
        guard post.ids.contains(id), post.frozen != true else { return }
        let before = project.draft(of: post.id)?.target(post.id)?.picks
        withAnimation(.smooth) { store.leaveOut(id, on: post.id, in: project.id) }
        toaster.show("这张不发到\(post.platform.label)") {
            guard let before else { return }
            store.updateDraft(project.id, post.id) { d in
                if let k = d.targets.firstIndex(where: { $0.id == post.id }) { d.targets[k].picks = before }
            }
        }
    }
}

private struct RemoveZone: View {
    let onDrop: (String) -> Void
    @State private var over = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: over ? "trash.fill" : "trash")
            Text(over ? "松开即可移除" : "移除")
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(over ? Color.white : Color.red)
        .padding(.horizontal, 18)
        .frame(height: 44)
        .background { if over { Capsule().fill(Color.red) } }
        .glassBackground(in: .capsule)
        .scaleEffect(over ? 1.08 : 1)
        // A little more than it shows takes the photo, so it is not hard to hit.
        .padding(16)
        .contentShape(Rectangle())
        .dropDestination(for: String.self) { ids, _ in
            guard let id = ids.first else { return false }
            onDrop(id)
            return true
        } isTargeted: { over = $0 }
        .animation(.smooth(duration: 0.15), value: over)
        .sensoryFeedback(.selection, trigger: over)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("post-remove-zone")
    }
}

/// Whether a drag started on this page is under way (iOS 27: the drag's own phases, so a press that only opens the
/// menu shows nothing and a drag let go anywhere puts it away). Before that nothing shows: the strip's menu has 不发到….
private struct PhotoDragWatch: ViewModifier {
    @Binding var active: Bool
    let enabled: Bool

    func body(content: Content) -> some View {
        if #available(iOS 27, *) {
            content.onDragSessionUpdated { s in
                let on = enabled && s.phase == .active
                if on != active { withAnimation(.smooth(duration: 0.2)) { active = on } }
            }
        } else {
            content
        }
    }
}

// MARK: - choosing photos

struct PostPhotoPicker: View {
    let pid: UUID
    let id: UUID
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var chosen: [String] = []
    @State private var loaded = false
    @State private var scoring = false
    @State private var culling = Culling()
    /// A picked photo tapped in the tray, shown large.
    @State private var previewing: PItem?

    enum Source: Hashable { case project, album }
    @State private var source: Source = .project
    /// The album shown under 相册 (nil: 全部照片), its photos, and the albums to switch to.
    @State private var album: PHAssetCollection?
    @State private var run: PhotoLibrary.PhotoRun?
    @State private var albums: [(id: String, title: String, collection: PHAssetCollection)] = []
    /// Photos picked under 相册 that the project does not have yet: shown in the tray until 完成 adds them.
    @State private var fromAlbum: [String: PItem] = [:]

    var body: some View {
        let p = store.project(pid)
        let post = p?.post(id)
        let pool = (post?.cid.flatMap { p?.collection($0)?.ids } ?? p?.items.map(\.id) ?? []).filter { p?.item($0)?.isVideo != true }
        let all = p?.photos(pool) ?? []
        let shown = culling.apply(all)
        let marked = all.anyMarked
        let limit = post?.platform.limit ?? 9
        // 相册 is this device's Photos: not on the Mac (files there, never the Photos app), not in another device's project.
        let albumOn = !Dev.isMac && p?.isRemote != true
        NavigationStack {
            Group {
                if source == .album, let p, let post {
                    albumGrid(p, post, limit: limit)
                } else {
                    projectGrid(p, post, shown: shown, all: all, limit: limit)
                }
            }
            // The tray keeps one height, picked or not, so the grid above it does not move.
            .safeAreaInset(edge: .bottom) {
                if let p, let post { tray(p, post) }
            }
            // The app's toasts sit under this sheet.
            .overlay(alignment: .bottom) { ToastView().padding(.bottom, 40) }
            .overlay {
                if let it = previewing, let post {
                    ZStack {
                        Color.black.opacity(0.85).ignoresSafeArea()
                        PostPhotoPreview(item: it, post: post, frame: (chosen.firstIndex(of: it.id) ?? 0) + 1, store: store, library: library)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { withAnimation(.smooth(duration: 0.2)) { previewing = nil } }
                    .transition(.opacity)
                    .accessibilityIdentifier("tray-preview")
                }
            }
            .navigationTitle("选图")
            .navigationSubtitle(albumOn || Dev.isMac ? "" : "\(chosen.count)/\(limit)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", systemImage: "xmark") { dismiss() } }
                if albumOn {
                    // As 新建项目's 相簿 | 图库 and 文章's 编辑 | 预览: the system segmented control in the title's place.
                    ToolbarItem(placement: .principal) {
                        Picker("从哪里选", selection: $source) {
                            Text("项目").tag(Source.project)
                            Text("相册").tag(Source.album)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 170)
                        .accessibilityIdentifier("pick-source")
                    }
                } else if Dev.isMac {
                    ToolbarItem(placement: .principal) {
                        VStack(spacing: 0) {
                            Text("选图").font(.headline)
                            Text(verbatim: "\(chosen.count)/\(limit)")
                                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    // The count in the title's place moved here when the switch took it (as 微信's 完成(3/9)).
                    Button(albumOn && !chosen.isEmpty ? "完成 \(chosen.count)/\(limit)" : "完成") {
                        if let p, let post { finish(p, post, pool: pool) }
                        dismiss()
                    }
                    .monospacedDigit()
                    .accessibilityIdentifier("pick-done")
                }
                if source == .project {
                    ToolbarItem(placement: .bottomBar) {
                        // With stars or flags given: the marked ones, most stars first. Otherwise the ones that look best.
                        if marked, let p {
                            Button {
                                chosen = p.picksByStars(pool, limit: limit) ?? []
                            } label: {
                                Label("按星级挑", systemImage: "star")
                                    .labelStyle(.titleAndIcon)
                                    .padding(.horizontal, 6)
                            }
                            .accessibilityIdentifier("pick-by-stars")
                        } else {
                            // No more photos than the post takes: all of them; else the ones that look best.
                            Button {
                                if pool.count <= limit {
                                    chosen = pool
                                    return
                                }
                                Task {
                                    scoring = true
                                    chosen = await Picks.best(pool, count: limit, library: library)
                                    scoring = false
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    if scoring { ProgressView().controlSize(.small) }
                                    Text(pool.count <= limit ? "全选" : "优选 \(limit) 张")
                                }
                                .padding(.horizontal, 6)
                            }
                            .disabled(scoring)
                            .accessibilityIdentifier("pick-best")
                        }
                    }
                }
                ToolbarGap(.flexible, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    Button("全不选") { chosen = [] }.disabled(chosen.isEmpty)
                }
            }
            .task {
                if !loaded {
                    loaded = true
                    chosen = post?.ids ?? []
                    // Stars given: the high ones first.
                    if marked { culling.byStars = true }
                }
            }
            .task(id: source) {
                guard source == .album, run == nil else { return }
                if !library.canRead { await library.requestAccess() }
                guard library.canRead else { return }
                run = library.pictures(in: album)
                albums = library.pictureAlbums()
            }
        }
        .macSheetLarge()
    }

    // MARK: 项目

    @ViewBuilder
    private func projectGrid(_ p: Project?, _ post: Post?, shown: [PItem], all: [PItem], limit: Int) -> some View {
        ScrollView {
            LazyVGrid(columns: Self.columns, spacing: 3) {
                ForEach(Array(shown.enumerated()), id: \.element.id) { i, it in
                    if let p, let post {
                        cell(p, post, it, index: i, limit: limit, tag: "pick")
                    }
                }
            }
            .swipePick(swipePick(count: shown.count, id: { shown[$0].id }, limit: limit, set: { chosen = $0 }))
            .padding(.bottom, 8)
        }
        .edgeBar(.top) { CullingBar(culling: $culling, shown: shown.count, total: all.count) }
        .overlay {
            if shown.isEmpty && !all.isEmpty {
                ContentUnavailableView {
                    Label(culling.flagged ? "没有标旗的照片" : "没有符合星级的照片", systemImage: culling.flagged ? "flag" : "star")
                } actions: {
                    Button("清除筛选") { culling.flagged = false; culling.minStars = 0 }
                }
            }
        }
    }

    /// Three across on the phone; on the Mac's large sheet as many as its width takes (`macSheetLarge`).
    private static let columns = Dev.isMac ? [GridItem(.adaptive(minimum: 170), spacing: 3)]
                                           : Array(repeating: GridItem(.flexible(), spacing: 3), count: 3)

    /// 划选 over either grid: as far as the platform takes, said as a tap past it says it.
    private func swipePick(count: Int, id: @escaping (Int) -> String, limit: Int, set: @escaping ([String]) -> Void) -> SwipePick {
        SwipePick(count: count, id: id, picked: chosen, set: set, limit: limit, full: { toaster.show("此平台每条最多 \(limit) 张") })
    }

    // MARK: 相册

    /// This device's photos, newest first, the album switched with the chip on top; picked as the project's are.
    @ViewBuilder
    private func albumGrid(_ p: Project, _ post: Post, limit: Int) -> some View {
        let denied = library.status == .denied || library.status == .restricted
        ScrollView {
            if library.status == .limited {
                // As 新建项目: say so where the photos are, once.
                HStack(spacing: 8) {
                    Text("OneFlow 仅能访问部分照片").font(.footnote).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button("允许访问全部照片") { openSettings() }.font(.footnote.weight(.semibold))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .accessibilityIdentifier("photo-access-limited")
            }
            if let run {
                LazyVGrid(columns: Self.columns, spacing: 3) {
                    ForEach(0..<run.count, id: \.self) { i in
                        let a = run.asset(i)
                        cell(p, post, item(of: a, in: p), index: i, limit: limit, tag: "album")
                    }
                }
                // As `take`: a photo picked here is kept for the tray until 完成 adds it.
                .swipePick(swipePick(count: run.count, id: { run.asset($0).localIdentifier }, limit: limit, set: { ids in
                    let new = ids.filter { fromAlbum[$0] == nil }
                    let found = library.assets(new)
                    for id in new { if let a = found[id] { fromAlbum[id] = item(of: a, in: p) } }
                    chosen = ids
                }))
                .padding(.bottom, 8)
                // Another album: a new grid from its top.
                .id(album?.localIdentifier ?? "all")
            }
        }
        .edgeBar(.top) { if !denied { albumChip } }
        .overlay {
            if denied {
                ContentUnavailableView {
                    Label("无法访问照片", systemImage: "photo.badge.exclamationmark")
                } description: {
                    Text("请在设置中允许 OneFlow 访问照片。")
                } actions: {
                    Button("前往设置") { openSettings() }
                }
            } else if let run, run.count == 0 {
                ContentUnavailableView(album == nil ? "没有照片" : "这个相簿里没有照片", systemImage: "photo.on.rectangle")
            }
        }
    }

    /// The album shown, as a chip like 筛选's over the project's grid; tapped, the albums to switch to.
    private var albumChip: some View {
        HStack {
            Menu {
                Picker("相簿", selection: Binding(get: { album?.localIdentifier ?? "" }, set: { pick in
                    album = albums.first { $0.id == pick }?.collection
                    run = library.pictures(in: album)
                })) {
                    Text("全部照片").tag("")
                    ForEach(albums, id: \.id) { a in Text(a.title).tag(a.id) }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(albums.first { $0.collection == album }?.title ?? "全部照片")
                    Image(systemName: "chevron.down").imageScale(.small).font(.caption.weight(.semibold))
                }
                .font(.subheadline)
                .foregroundStyle(Color.primary)
                .padding(.horizontal, 11)
                .frame(height: 32)
                .glassBackground(in: .capsule)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("pick-album")
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    /// The project's own photo when it has this one (its edits, its marks), else one made from the album's asset.
    private func item(of a: PHAsset, in p: Project) -> PItem {
        library.remember(a)
        if let it = p.item(a.localIdentifier) { return it }
        return PItem(id: a.localIdentifier, w: a.pixelWidth, h: a.pixelHeight, date: a.creationDate,
                     lat: a.location?.coordinate.latitude, lon: a.location?.coordinate.longitude)
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }

    // MARK: cells

    private func cell(_ p: Project, _ post: Post, _ it: PItem, index i: Int, limit: Int, tag: String) -> some View {
        let k = chosen.firstIndex(of: it.id)
        // As on the 发布稿's strip: 实况 on a Live Photo this post sends Live (小红书, 朋友圈 with 保留实况照片 on).
        let live = LiveMark.of(it, sends: post.keepsLive, library: library)
        return ItemThumb(item: it, side: 360)
            .aspectRatio(1, contentMode: .fit)
            // As in the project's grid: 旗标 and 星级 top left, 实况 bottom left.
            .overlay(alignment: .topLeading) { MarkBadge(item: it).padding(5) }
            .overlay(alignment: .bottomLeading) { if let live { LiveGlyph(mark: live) } }
            .overlay { if k == nil && chosen.count >= limit { Color.white.opacity(0.45) } }
            .overlay(alignment: .topTrailing) {
                Group {
                    if let k {
                        Text(verbatim: "\(k + 1)")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 24, height: 24)
                            .background(Color.accentColor, in: Circle())
                    } else {
                        Circle().strokeBorder(.white, lineWidth: 1.5).frame(width: 24, height: 24)
                            .shadow(color: .black.opacity(0.3), radius: 1)
                    }
                }
                .padding(6)
            }
            .contentShape(Rectangle())
            .onTapGesture { take(it, limit: limit) }
            .contextMenu {
                Button(k == nil ? "选择" : "移除", systemImage: k == nil ? "checkmark.circle" : "minus.circle") {
                    take(it, limit: limit)
                }
                if let k, k > 0 {
                    Button("设为首图", systemImage: "arrow.left.to.line") { move(it.id, to: 0) }
                }
            } preview: {
                PostPhotoPreview(item: it, post: post, frame: (k ?? chosen.count) + 1, store: store, library: library, autoplay: true)
            }
            .accessibilityValue(live != nil ? "实况" : "")
            .accessibilityAddTraits(k != nil ? .isSelected : [])
            .accessibilityIdentifier("\(tag)-\(i)")
            .swipePickCell(i)
    }

    /// The picked photos in posting order.
    private func tray(_ p: Project, _ post: Post) -> some View {
        VStack(spacing: 6) {
            if chosen.isEmpty {
                Text("未选择照片").font(.footnote).foregroundStyle(.secondary)
                    .frame(height: 50)
            } else {
                GeometryReader { space in
                    let gap: CGFloat = 4
                    let margin: CGFloat = 14
                    let slots = CGFloat(max(1, min(post.platform.limit, Platform.xhs.limit)))
                    let width = (space.size.width - 2 * margin - (slots - 1) * gap) / slots
                    let side = Dev.isMac ? min(52, max(36, floor(width) - 6)) : 52
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: Dev.isMac) {
                            HStack(spacing: gap) {
                                ForEach(Array(chosen.enumerated()), id: \.element) { index, pick in
                                    if let item = p.item(pick) ?? fromAlbum[pick] {
                                        trayCell(item, at: index, side: side)
                                            .id(pick)
                                    }
                                }
                            }
                            .padding(.horizontal, margin)
                            .padding(.top, 8)
                        }
                        .onChange(of: chosen.count) { old, new in
                            if new > old, let last = chosen.last { withAnimation { proxy.scrollTo(last, anchor: .trailing) } }
                        }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 76)
        .padding(.vertical, 2)
        .background(.bar)
        .accessibilityIdentifier("pick-tray")
    }

    private func trayCell(_ it: PItem, at k: Int, side: CGFloat) -> some View {
        // The × sits beside the draggable photo, not inside it: right after a long-press menu, a tap on a button inside
        // a draggable view could be lost.
        ZStack(alignment: .topTrailing) {
            ItemThumb(item: it, side: 200)
                .frame(width: side, height: side)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
                .onTapGesture { previewing = it }
                // On the photo alone, so the number and the × keep their own names.
                .accessibilityIdentifier("tray-\(k)")
                .overlay(alignment: .bottomLeading) {
                    Text(verbatim: "\(k + 1)")
                        .font(.caption2.weight(.bold)).monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.black.opacity(0.55), in: Capsule())
                        .padding(3)
                }
                .draggable(it.id) { DragThumb(item: it, library: library, side: 200) }
                .dropDestination(for: String.self) { dropped, _ in
                    guard let s = dropped.first, s != it.id, let to = chosen.firstIndex(of: it.id), chosen.contains(s) else { return false }
                    withAnimation(.smooth) { move(s, to: to) }
                    return true
                }
                .padding(.top, 6).padding(.trailing, 6)
            Button { withAnimation(.smooth) { chosen.removeAll { $0 == it.id } } } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 18))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.6))
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .offset(x: 6, y: -6)
            .accessibilityLabel("移除第 \(k + 1) 张")
            .accessibilityIdentifier("tray-remove-\(k)")
        }
    }

    private func move(_ pick: String, to index: Int) {
        guard let from = chosen.firstIndex(of: pick) else { return }
        chosen.remove(at: from)
        chosen.insert(pick, at: min(index, chosen.count))
    }

    private func take(_ it: PItem, limit: Int) {
        if let k = chosen.firstIndex(of: it.id) {
            chosen.remove(at: k)
        } else if chosen.count >= limit {
            toaster.show("此平台每条最多 \(limit) 张")
        } else {
            if source == .album { fromAlbum[it.id] = it }
            chosen.append(it.id)
        }
    }

    private func finish(_ p: Project, _ post: Post, pool: [String]) {
        let inPool = Set(pool)
        let outside = chosen.filter { fromAlbum[$0] != nil && !inPool.contains($0) }
        let missing = outside.filter { p.item($0) == nil }
        if !missing.isEmpty {
            let found = library.assets(missing)
            _ = store.addPhotos(missing.compactMap { found[$0] }, to: pid)
        }
        if let cid = post.cid, !outside.isEmpty { store.add(outside, to: cid, in: pid) }
        let have = store.project(pid)
        let picks = chosen.filter { have?.item($0) != nil }
        store.updatePost(pid, id) { $0.ids = picks }
    }
}

struct PostPhotoPreview: View {
    let item: PItem
    let post: Post
    let frame: Int
    let store: Store
    let library: PhotoLibrary
    var autoplay = false

    var body: some View {
        let style = post.shownStyle(for: item.id, library: library)
        let r = max(0.4, min(2.4, RenderedPreview.shape(of: item, style: style, aspect: post.aspect, frame: frame)))
        let w: CGFloat = r >= 1 ? 360 : 500 * r
        LivePhotoPlayer(item: item, style: style, aspect: post.aspect, frame: frame, sends: post.keepsLive, prepares: false,
                        pressToPlay: false, tag: "pick-live", autoplay: autoplay) {
            RenderedPreview(item: item, style: style, frame: frame, width: 1000, aspect: post.aspect, quick: true)
                .background {
                    if let thumb = library.cachedThumb(item, side: 360) {
                        Image(uiImage: thumb).resizable().scaledToFit()
                    }
                }
                // On the picture, so a Live Photo's mark keeps its own (`pick-live-badge-<n>`).
                .accessibilityIdentifier("pick-preview")
        }
        .frame(width: w, height: w / r)
        .environmentObject(store)
        .environmentObject(library)
    }
}

/// Picks the photos that look best, using the aesthetics score Photos itself uses for Memories.
enum Picks {
    /// The `count` best photos, kept in their original order. Falls back to the first ones.
    static func best(_ ids: [String], count: Int, library: PhotoLibrary) async -> [String] {
        guard ids.count > count else { return ids }
        var scores: [String: Float] = [:]
        let request = CalculateImageAestheticsScoresRequest()
        for id in ids {
            guard let img = await library.thumb(id, side: 512), let cg = img.cgImage else { continue }
            if let o = try? await request.perform(on: cg) {
                // Screenshots, receipts and other utility shots go last.
                scores[id] = o.overallScore - (o.isUtility ? 2 : 0)
            }
        }
        guard scores.count >= count else { return Array(ids.prefix(count)) }
        let top = Set(ids.sorted { (scores[$0] ?? -9) > (scores[$1] ?? -9) }.prefix(count))
        return ids.filter { top.contains($0) }
    }
}

// MARK: - caption

struct BodyCounter: View {
    let value: BodyCount

    var body: some View {
        Text(verbatim: "\(value.field) \(value.count)/\(value.limit)")
            .font(.caption).monospacedDigit()
            .foregroundStyle(value.count > value.limit ? Color.red : Color.secondary)
    }
}

struct TopicsEditor: View {
    let pid: UUID
    let id: UUID
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    /// The agent writing now.
    @State private var writing = false
    @State private var newTag = ""
    /// Topics the agent offered, not picked yet.
    @State private var offered: [String] = []
    @FocusState private var typing: Bool
    /// The model that writes (设置 → 模型), named on the button.
    @ObservedObject private var models = SubscriptionModels.shared

    var body: some View {
        NavigationStack {
            if let post = store.project(pid)?.post(id) {
                Form {
                    Section {
                        ForEach(post.caption.tags, id: \.self) { t in Text("#" + t) }
                            .onDelete { idx in store.updatePost(pid, id) { $0.caption.tags.remove(atOffsets: idx) } }
                        // What the agent offered: tap one to add it.
                        if !offered.isEmpty {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(offered, id: \.self) { t in
                                        Button { take(t) } label: { Label("#" + t, systemImage: "plus") }
                                            .buttonStyle(.bordered)
                                            .accessibilityIdentifier("offered-\(t)")
                                    }
                                }
                            }
                        }
                        HStack {
                            TextField("添加话题", text: $newTag).onSubmit(addTag).focused($typing)
                                .accessibilityIdentifier("topic-field")
                            Button("添加", action: addTag).disabled(newTag.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                        // The line under it from the field's start, not under 「添加」 (the button's text is the row's first).
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                        if writer == nil {
                            // Not signed in: the button goes where to sign in (nothing else is tried).
                            NavigationLink { ModelSettingsView() } label: { LabeledContent("生成话题", value: "未登录") }
                                .accessibilityIdentifier("writeTags")
                        } else {
                            ModelSharingButton(action: {
                                typing = false
                                Task { await suggest() }
                            }) {
                                HStack {
                                    Text(writing ? "生成中…" : "生成话题")
                                    Spacer()
                                    if writing { ProgressView() } else { Text(writer ?? "").foregroundStyle(.secondary) }
                                }
                            }
                            .disabled(writing)
                            .accessibilityIdentifier("writeTags")
                        }
                    }
                }
                .macSheetFit()
                .navigationTitle("话题")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { addTag(); dismiss() }
                    }
                }
            }
        }
        .task { await models.load() }
        .overlay(alignment: .bottom) { ToastView().padding(.bottom, 24) }
        .presentationBackground(Color(.systemGroupedBackground))
    }

    /// Who writes when 生成话题 is tapped: the model picked in 设置 → 模型, or nil (未登录).
    private var writer: String? { CaptionAgent.writer(models) }

    private func addTag() {
        let t = newTag.trimmingCharacters(in: CharacterSet(charactersIn: "# ").union(.whitespacesAndNewlines))
        guard !t.isEmpty else { return }
        store.updatePost(pid, id) { if !$0.caption.tags.contains(t) { $0.caption.tags.append(t) } }
        newTag = ""
    }

    /// An offered topic picked.
    private func take(_ t: String) {
        store.updatePost(pid, id) { if !$0.caption.tags.contains(t) { $0.caption.tags.append(t) } }
        offered.removeAll { $0 == t }
    }

    private func suggest() async {
        writing = true
        defer { writing = false }
        let (written, error) = await CaptionAgent.ask(store: store, library: library, pid: pid, id: id)
        guard let written else {
            if let error { toaster.show(error) }
            return
        }
        var topics: [String] = []
        store.updatePost(pid, id) { pp in
            topics = CaptionAgent.fill(&pp.caption, with: written, platform: pp.platform, fill: false)
        }
        offered = topics
        if topics.isEmpty { toaster.show("没有新的话题") }
    }
}

struct WriteForMe: View {
    let pid: UUID
    let id: UUID
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var toaster: Toaster
    @ObservedObject private var models = SubscriptionModels.shared
    @State private var busy = false

    var body: some View {
        let writer = CaptionAgent.writer(models)
        Group {
            if writer == nil {
                NavigationLink { ModelSettingsView() } label: { row("未登录", chevron: true) }
            } else {
                ModelSharingButton(action: { Task { await write() } }) { row(busy ? nil : writer, chevron: false) }
                    .disabled(busy)
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("writeCaption")
        .task { await models.load() }
    }

    private func row(_ trailing: String?, chevron: Bool) -> some View {
        HStack(spacing: 8) {
            Text(busy ? "生成中…" : "帮我写").foregroundStyle(.primary)
            Spacer()
            if busy { ProgressView() } else if let trailing { Text(trailing).foregroundStyle(.secondary).lineLimit(1) }
            if chevron { Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary) }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 46)
        .contentShape(Rectangle())
    }

    private func write() async {
        busy = true
        defer { busy = false }
        let (written, error) = await CaptionAgent.ask(store: store, library: library, pid: pid, id: id)
        guard let written else {
            if let error { toaster.show(error) }
            return
        }
        store.updatePost(pid, id) { pp in _ = CaptionAgent.fill(&pp.caption, with: written, platform: pp.platform, fill: true) }
    }
}

/// The Mac's ways into a 发布稿 from files (`PhotoFiles`), in place of the Photos app: 选图 on one of 发布 → 新建, the
/// video's 封面 (the project's photos or a file), and 导出到文件夹…. One modifier, so the page's body stays small for
/// the compiler.
struct MacPostChoosers: ViewModifier {
    let pid: UUID
    let draft: UUID
    /// The most pictures a platform of the 发布稿 takes.
    let limit: Int
    @Binding var files: Bool
    @Binding var coverFile: Bool
    @Binding var coverAsk: Bool
    @Binding var coverFromProject: Bool
    @Binding var exporting: Bool
    let picked: () -> Void
    let export: (URL) -> Void
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var toaster: Toaster

    func body(content: Content) -> some View {
        content
            .background {
                Color.clear
                    .fileChooser(isPresented: $files) { urls in
                        guard let items = FileImport.items(Array(urls.prefix(limit)), toaster: toaster) else { return }
                        if urls.count > limit { toaster.show("最多 \(limit) 张，已取前 \(limit) 张") }
                        store.setFilePhotos(items, on: draft, in: pid)
                        picked()
                    }
                    .background {
                        Color.clear.fileChooser(isPresented: $coverFile, multiple: false) { urls in
                            if let items = FileImport.items(urls, toaster: toaster), let cover = store.addFilePhotos(items, to: pid).first {
                                store.updateDraft(pid, draft) { $0.cover = cover }
                            }
                        }
                    }
                    .background { Color.clear.folderChooser(isPresented: $exporting, perform: export) }
            }
            .confirmationDialog("选择封面", isPresented: $coverAsk) {
                Button("项目里的照片") { coverFromProject = true }
                Button("选择文件…") { coverFile = true }
            }
            .sheet(isPresented: $coverFromProject) {
                ArticlePhotoSheet(pid: pid, pick: .cover) { photos in
                    if let cover = photos.first { store.updateDraft(pid, draft) { $0.cover = cover } }
                }
                .appEnv()
            }
    }
}

/// Asks the Mac's agent to write one post's caption in its platform's style.
enum CaptionAgent {
    enum Ask { case caption, tags }

    /// A model is there to write: signed in on this device (设置 → 模型), or the test package's Mac.
    @MainActor static var canWrite: Bool {
        #if PUBFLOW_TESTING
        if ModelTestMailbox.enabled { return true }
        #endif
        return SubscriptionModels.shared.available || byCodex
    }

    @MainActor static var byCodex: Bool {
        #if targetEnvironment(macCatalyst)
        return !ModelSource.usesEndpoint && !SubscriptionModels.shared.signedIn && MacBrain.codexToken() != nil
        #else
        return false
        #endif
    }

    /// Who writes: the model picked in 设置 → 模型 (or the test package's Mac), nil when none is signed in.
    @MainActor static func writer(_ models: SubscriptionModels) -> String? {
        #if PUBFLOW_TESTING
        if ModelTestMailbox.enabled { return SubscriptionModels.preferred + " · 测试经 Mac" }
        #endif
        #if targetEnvironment(macCatalyst)
        if byCodex { return MacBrain.codexSlug + " · Codex" }
        #endif
        if let endpoint = ModelSource.endpoint { return models.configured ? endpoint.name : nil }
        guard models.signedIn else { return nil }
        return models.selected.isEmpty ? "ChatGPT" : models.title(of: models.selected)
    }

    /// What the agent wrote.
    struct Written: Equatable {
        var title = ""
        var body = ""
        var tags: [String] = []
        /// The model that wrote it, as the settings name it.
        var model = ""
    }

    @MainActor
    static func ask(store: Store, library: PhotoLibrary, pid: UUID, id: UUID) async -> (Written?, String?) {
        let models = SubscriptionModels.shared
        if !canWrite { return (nil, ModelSource.endpoint.map(SubscriptionModels.noToken) ?? SubscriptionModels.signInFirst) }
        guard let p = store.project(pid), let post = p.post(id) else { return (nil, nil) }
        let c = p.collection(post.cid)
        let dates = post.ids.compactMap { p.item($0)?.date }
        let f = DateFormatter()
        f.dateFormat = "yyyy年M月d日"
        let noted = post.caption.note.isEmpty ? (c?.caption.note ?? "") : post.caption.note
        let place = p.draft(of: post.id)?.placeForPublishing(on: post.platform)
        let note = [noted, place.map { "地点：" + $0 } ?? ""].filter { !$0.isEmpty }
            .joined(separator: "\n")
        let stock = await film(p, post, library: library)
        let input = [
            c.map { "合集：" + $0.name }, "项目：" + p.name, dates.min().map { "拍摄日期：" + f.string(from: $0) },
            stock.map { "胶卷：\($0)（不一定要提）" }, "作者想说的：" + (note.isEmpty ? "（没写）" : note),
            post.caption.title.isEmpty ? nil : "现在的标题：" + post.caption.title,
            post.caption.body.isEmpty ? nil : "现在的正文：" + post.caption.body,
        ].compactMap { $0 }.filter { !$0.hasSuffix("：") }.joined(separator: "\n")
        do {
            let text: String, model: String
            #if PUBFLOW_TESTING
            if ModelTestMailbox.enabled {
                model = SubscriptionModels.preferred
                text = try await ModelTestMailbox.ask(instructions: instructions(post.platform), observation: input,
                                                      schema: schema, model: model)
            } else {
                (text, model) = try await write(instructions: instructions(post.platform), input: input)
            }
            #else
            (text, model) = try await write(instructions: instructions(post.platform), input: input)
            #endif
            guard let v = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
                return (nil, "模型没有按格式给出文案，请再试一次")
            }
            return (Written(title: v["title"] as? String ?? "", body: v["body"] as? String ?? "",
                            tags: v["tags"] as? [String] ?? [], model: models.title(of: model)), nil)
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    /// The model signed in under 设置 → 模型, else (the Mac) Codex's sign-in.
    @MainActor
    private static func write(instructions: String, input: String) async throws -> (text: String, model: String) {
        #if targetEnvironment(macCatalyst)
        if byCodex { return try await MacBrain.write(instructions: instructions, input: input) }
        #endif
        return try await SubscriptionModels.shared.write(instructions: instructions, input: input, schema: schema)
    }

    static var schema: [String: Any] { [
        "type": "object", "additionalProperties": false, "required": ["title", "body", "tags"],
        "properties": ["title": ["type": "string"], "body": ["type": "string"],
                       "tags": ["type": "array", "items": ["type": "string"]]],
    ] }

    /// How the caption reads on each platform: 小红书 a short note, 抖音 a line under a video, 朋友圈 a sentence to friends.
    static func instructions(_ pl: Platform) -> String {
        let shape: String
        switch pl {
        case .mo: shape = "这是发朋友圈的：一两句话，20 到 60 字，像发给朋友看的。不要标题，不要话题（title 留空，tags 为空）。"
        case .dy: shape = "这是发抖音的：标题不超过 20 个字；正文一两句话，20 到 80 字；话题 3 到 5 个，不带 # 号。"
        case .sph: shape = "这是发视频号的：标题 6 到 16 个字，只用文字和空格，不要｜、·、逗号这类符号（视频号的短标题不收）；正文一两句话，20 到 100 字；话题 3 到 5 个，不带 # 号。"
        default: shape = "这是发\(pl.label)的：标题不超过 20 个字。正文 60 到 200 字，可以分两三段。话题 3 到 5 个，不带 # 号，优先用地点和题材。"
        }
        return """
        你在帮一位摄影作者给一组照片写发布文案。

        要求：
        - 用作者自己的口吻，第一人称，平实、具体，像本人随手写的。
        - 不要套话和营销腔：不要“绝绝子、宝子们、家人们、谁懂啊、氛围感拉满”之类，不要排比和感叹号堆叠，emoji 最多一个。
        - 只写作者给出的事实和感受，不要编造地名、天气、器材或经历。
        - 不要写照片张数、边框或排版这类制作细节，读者不关心。
        - 已有标题或正文时，写的内容要和它们接得上。
        - \(shape)
        - 只输出 JSON：{"title":"…","body":"…","tags":["…"]}
        """
    }

    @MainActor
    private static func film(_ project: Project, _ post: Post, library: PhotoLibrary) async -> String? {
        if let stock = project.collection(post.cid)?.stock, !stock.isEmpty { return stock }
        let manual = post.styleNow.manual.film.trimmingCharacters(in: .whitespacesAndNewlines)
        if !manual.isEmpty { return manual }
        for item in post.ids.prefix(12).compactMap({ project.item($0) }) {
            let info = await PhotoInfoCache.shared.info(for: item, library: library, geocode: false)
            if let stock = (item.film ?? info.film)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !stock.isEmpty { return stock }
        }
        return nil
    }

    static func fill(_ caption: inout Caption, with w: Written, platform: Platform, fill: Bool) -> [String] {
        if fill {
            if !w.model.isEmpty { caption.generatedBy = w.model }
            if platform == .mo {
                if caption.body.isEmpty { caption.body = w.body.isEmpty ? w.title : w.body }
            } else {
                if caption.title.isEmpty { caption.title = w.title }
                if caption.body.isEmpty { caption.body = w.body }
            }
        }
        guard platform != .mo else { return [] }
        var seen = Set(caption.tags)
        return w.tags.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "# ").union(.whitespacesAndNewlines)) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

// MARK: - new posts

struct NewPostSheet: View {
    let pid: UUID
    let cid: UUID?
    /// Photos picked in the collection first; empty means the whole collection.
    var only: [String] = []
    /// Told which posts were made, before the sheet goes away (the collection opens a single new post).
    var onMade: ([UUID]) -> Void = { _ in }
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @State private var on: Set<Platform> = Set(Platform.usual)
    enum Format: Hashable { case post, video, article }
    @State private var format: Format = .post
    /// The platforms a 文章 goes to.
    @State private var onArticle: Set<Platform> = Set(Platform.usualArticle)
    @State private var moPick: [String]?
    @State private var making = false
    /// The video picked alone: what it is, for the line that says what will happen to it when it goes.
    @State private var clipFacts: Clip.Facts?
    @ObservedObject private var machine = Machine.shared

    private var video: Bool { format == .video }
    private var article: Bool { format == .article }
    /// The ticked platforms of the format shown.
    private func isOn(_ pl: Platform) -> Bool { article ? onArticle.contains(pl) : on.contains(pl) }
    private func setOn(_ pl: Platform, _ v: Bool) {
        if article { if v { onArticle.insert(pl) } else { onArticle.remove(pl) } }
        else { if v { on.insert(pl) } else { on.remove(pl) } }
    }

    /// The video picked alone, when it is one.
    private var clip: PItem? {
        guard only.count == 1, let it = store.project(pid)?.item(only[0]), it.isVideo else { return nil }
        return it
    }

    var body: some View {
        if let clip { clipBody(clip) } else { photoBody }
    }

    /// A 发布稿 of one video: the platforms that take one; it goes out as it is, with the default cover until one is
    /// picked on the 发布稿.
    private func clipBody(_ clip: PItem) -> some View {
        let length = Clip.time(clip.duration ?? 0)
        let chosen = Platform.video.filter { on.contains($0) }
        return NavigationStack {
            List {
                Section {
                    ForEach(Platform.video) { pl in
                        BrandToggle(isOn: Binding(get: { on.contains(pl) }, set: { v in if v { on.insert(pl) } else { on.remove(pl) } })) {
                            HStack(spacing: 10) {
                                PlatformMark(key: pl.rawValue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(pl.label)
                                    Text(pl == .mo ? "视频朋友圈还不能自动发：复制文案，在微信里选这个视频"
                                         : "视频 \(length) · " + Clip.plan(clipFacts, quality: store.settings.sendQuality,
                                                                         limit: Clip.limit(way: machine.way, upload: machine.reported?.upload)))
                                        .font(.footnote).foregroundStyle(.secondary).numbers()
                                }
                            }
                        }
                        .accessibilityIdentifier("new-\(pl.rawValue)")
                    }
                } footer: {
                    if on.contains(.bili) {
                        Text("B 站视频走投稿。封面用 B 站推荐，也可以在发布稿里选一张。")
                    } else {
                        Text(Clip.covers ? "视频不加边框和水印。封面默认是视频第一帧，可在发布稿里另选一张。" : "视频不加边框和水印。封面用视频第一帧。")
                    }
                }
            }
            .navigationTitle("用这个视频发")
            .navigationBarTitleDisplayMode(.inline)
            .task { clipFacts = await Clip.facts(clip.id, library: library) }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("创建") {
                        making = true
                        onMade(Array(store.addClip(pid, video: clip.id, platforms: chosen).prefix(1)))
                        dismiss()
                    }
                    .disabled(chosen.isEmpty || making)
                    .accessibilityIdentifier("makePosts")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(Color(.systemGroupedBackground))
    }

    private func formatButton(_ title: String, on: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(on ? .semibold : .regular))
                .foregroundStyle(Color.primary)
                .frame(maxWidth: .infinity, minHeight: 32)
                .background(on ? Color(.systemBackground) : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier(id)
    }

    private var photoBody: some View {
        let p = store.project(pid)
        let c = p?.collection(cid)
        // Photos only: a video goes in a 发布稿 of its own.
        let pool = (only.isEmpty ? (cid == nil ? p?.items.map(\.id) ?? [] : c?.ids ?? []) : only).filter { p?.item($0)?.isVideo != true }
        // Nothing picked by hand but stars or flags given: those photos, most stars first.
        let ranked = only.isEmpty ? p?.picksByStars(pool, limit: Platform.photo.map(\.limit).max() ?? 35) : nil
        let platforms = article ? Platform.article : video ? Platform.video : Platform.photo
        return NavigationStack {
            List {
                Section {
                        // Real buttons, each named and marked selected, so a screen reader (and Poki) can find and press
                        // them; a segmented Picker showed them no segment at all.
                        HStack(spacing: 0) {
                            formatButton("图文", on: format == .post, id: "new-format-photo") { format = .post }
                            formatButton("文章", on: article, id: "new-format-article") { format = .article }
                    }
                    .padding(2)
                    .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }
                Section {
                    ForEach(platforms) { pl in
                        BrandToggle(isOn: Binding(get: { isOn(pl) }, set: { setOn(pl, $0) })) {
                            HStack(spacing: 10) {
                                PlatformMark(key: pl.rawValue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(pl.label)
                                    Text(summary(pl, pool, ranked)).font(.footnote).foregroundStyle(.secondary).numbers()
                                }
                            }
                        }
                        .accessibilityIdentifier("new-\(pl.rawValue)")
                    }
                } footer: {
                    if article {
                        Text("文章有标题、摘要、封面和正文，可以插入项目里的照片。照片按原图发出，不加边框和水印。小红书至少要一张图。")
                    } else if video {
                        Text(MusicLibrary.shared.folderName != nil || !MusicStore.all().isEmpty
                             ? "将从曲库随机配乐，每张 1.5 秒，画幅按照片方向自动选定。创建后可在「编辑视频」中调整照片、音乐和画幅。"
                             : "尚未关联曲库，将先创建无声视频；可在「设置 → 曲库」关联，或在「编辑视频」中选择音乐。")
                    }
                }
            }
            .navigationTitle("新建发布稿")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("创建") {
                        if article { makeArticle(ranked ?? pool) } else if video { makeVideo(ranked ?? pool) } else { make(ranked ?? pool, ranked != nil, c) }
                    }
                    .disabled(!platforms.contains(where: isOn) || making || (pool.isEmpty && !article))
                    .accessibilityIdentifier("makePosts")
                }
            }
            .task {
                guard ranked == nil else { return }
                moPick = only.isEmpty && pool.count > 9 ? await Picks.best(pool, count: 9, library: library) : Array(pool.prefix(9))
            }
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(Color(.systemGroupedBackground))
    }

    private func summary(_ pl: Platform, _ pool: [String], _ ranked: [String]?) -> String {
        if article { return Self.articleLine(pl) }
        if video {
            let all = (ranked ?? pool).count, n = min(all, Self.videoPhotos)
            if pl == .mo { return "视频朋友圈还不能自动发：存入相簿并复制文案，在微信里选它发布" }
            return (all > n ? "前 \(n) 张照片" : "\(n) 张照片") + " · 约 \(Int(min(VideoEdit.maxTotal, Double(n) * 1.5).rounded())) 秒视频"
        }
        let shape = look(pl)
        if let ranked {
            return "高星 \(min(ranked.count, pl.limit)) 张 · \(shape)"
        }
        switch pl {
        case .xhs: return "\(min(pool.count, 18)) 张 · \(shape)"
        case .dy:
            return "\(min(pool.count, 35)) 张 · \(shape)"
        case .mo:
            // 自动发布 when the 发布机 publishes 朋友圈 photos itself (an iPad); else they are kept for WeChat.
            let how = machine.momentsGoTo ? " · 自动发布" : " · 存入相簿并复制文案"
            if pool.count <= 9 { return "\(pool.count) 张 · \(shape)" + how }
            if !only.isEmpty { return "前 9 张 · \(shape)" + how }
            return moPick == nil ? "正在优选 9 张…" : "优选 9 张 · \(shape)" + how
        case .sph: return "只发视频"
        case .bili: return "\(min(pool.count, 9)) 张 · \(shape)"
        case .x: return "\(min(pool.count, 20)) 张"
        case .wx: return "\(min(pool.count, 20)) 张 · 贴图"
        }
    }

    private func look(_ pl: Platform) -> String { "原图" }

    /// `ranked`: the pool is the starred photos, most stars first; every platform takes its first ones.
    private func make(_ pool: [String], _ ranked: Bool, _ c: PCollection?) {
        making = true
        let mo = ranked ? Array(pool.prefix(9)) : (moPick ?? Array(pool.prefix(9)))
        let picks = Platform.photo.filter { on.contains($0) }.map { pl in (pl, pl == .mo ? mo : Array(pool.prefix(pl.limit))) }
        let ids = store.addPosts(pid, cid: cid, picks: picks)
        // Something said but nothing written yet: let the agent write the caption, once, for the first platform with a
        // title (its topics are offered in the editor with 生成话题, not added unasked).
        if let c, c.caption.isEmpty, !c.caption.note.isEmpty, CaptionAgent.canWrite,
           let first = ids.first(where: { store.project(pid)?.post($0)?.platform != .mo }) ?? ids.first {
            Task {
                let (written, _) = await CaptionAgent.ask(store: store, library: library, pid: pid, id: first)
                if let written {
                    store.updatePost(pid, first) { pp in _ = CaptionAgent.fill(&pp.caption, with: written, platform: pp.platform, fill: true) }
                }
            }
        }
        onMade(Array(ids.prefix(1)))
        dismiss()
    }

    /// A 文章 发布稿 on the platforms ticked, its cover the first photo (the others in the body when picked by hand),
    /// opened right away.
    private func makeArticle(_ pool: [String]) {
        making = true
        let first = store.addArticle(pid, cid: cid, photos: pool, handPicked: !only.isEmpty, platforms: Array(onArticle))
        onMade(first.map { [$0] } ?? [])
        dismiss()
    }

    /// Photos a new music video takes at most: 60 s at 1.5 s each.
    static let videoPhotos = 40

    /// What a 文章 becomes on `pl`.
    static func articleLine(_ pl: Platform) -> String {
        switch pl {
        case .wx: return "公众号文章"
        case .xhs: return "图文笔记：封面和文中照片，标题和正文"
        default: return "X 长文（需要 X 会员）"
        }
    }

    /// A 音乐视频 发布稿 of `pool` (its first 40) on the platforms ticked, a song picked from the music library, opened
    /// right away.
    private func makeVideo(_ pool: [String]) {
        making = true
        let chosen = Platform.video.filter { on.contains($0) }
        Task {
            let pick = await MusicLibrary.shared.pick()
            let first = store.addMusicVideo(pid, cid: cid, photos: Array(pool.prefix(Self.videoPhotos)), song: pick.song, platforms: chosen)
            if pick.failed { toaster.show("曲库音乐读取失败，已创建无声视频，请在「编辑视频」中选择音乐") }
            onMade(first.map { [$0] } ?? [])
            dismiss()
        }
    }
}

struct PostStatusDetail: View {
    let pid: UUID
    let post: Post
    @Binding var open: Bool
    /// Why 撤回 could not be done, said here (not a toast over the page).
    @Binding var takeBackError: String?
    /// 重新发布: the page's 发布 sheet, once this has closed.
    let resend: () -> Void
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var router: Router
    @ObservedObject private var machine = Machine.shared

    var body: some View {
        let s = post.shown?.state(post.platform)
        let going = post.isActive && post.platform != .mo && (s?.state == .queued || s?.state == .running)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                StateDot(post: post)
                Text(post.platform.label).font(.subheadline.weight(.semibold))
                // On its way the line below says what the 发布机 is doing; this one only that it is.
                Text(going && PostStatus.note(post) == nil ? "发布中" : PostStatus.line(post)).font(.subheadline).foregroundStyle(.secondary)
            }
            if let later = post.seen.hiddenAfterShown(post.platform).first, let ls = later.state(post.platform) {
                Text(PostStatus.later(later.at, ls))
                    .font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("post-later-press")
            }
            if going, let s, PostStatus.note(post) == nil {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(PostStatus.progress(s)).font(.subheadline)
                        if s.sent { Text("已经发出，取消不了").font(.footnote).foregroundStyle(.secondary) }
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("post-progress")
            }
            if going, let scan = s?.scan, let record = post.shown {
                ScanCodeCard(record: record, platform: post.platform, scan: scan)
            }
            if let note = PostStatus.note(post) {
                Label {
                    Text(note.text).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: note.icon).foregroundStyle(note.color)
                }
                .font(.subheadline)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("post-status-note")
            }
            if s?.state == .failed, let record = post.shown, record.local == true {
                ModelRunDetails(job: record.id, platform: post.platform.rawValue)
            }
            if let takeBackError {
                Text(takeBackError).font(.footnote).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("post-takeback-error")
            }
            let note = PostStatus.note(post)
            let canTakeBack = post.isActive && s?.sent != true && s?.cancelling != true
            let canResend = !post.isActive && !post.wentOut
            let receipt = s.flatMap { $0.published ? $0.url : nil }.flatMap(URL.init(string:)).flatMap { $0.scheme == "https" && $0.host != nil ? $0 : nil }
            if canTakeBack || canResend || note?.machine == true || note.map({ RouteFailure.isNoShow($0.text) }) == true || receipt != nil {
                HStack(spacing: 10) {
                    if canTakeBack {
                        Button("撤回") { Task { takeBackError = await PostStatus.takeBack(post.id, pid: pid, store: store) } }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("post-takeback")
                    }
                    if canResend {
                        Button("重新发布") {
                            open = false
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { resend() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(store.project(pid).map { store.whyNotSend(post, in: $0) != nil } ?? true)
                        .accessibilityIdentifier("post-resend")
                    }
                    if let note, RouteFailure.isNoShow(note.text) {
                        Button("检查传送方式") {
                            open = false
                            AppObjects.router?.guideNote = RouteFailure.guideNote(way: post.shown?.way, name: machine.name)
                            AppObjects.router?.routeGuide = true
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("post-route")
                    } else if note?.machine == true {
                        // The 发布机 not reached or its pairing gone: 设置 → 发布机, the one place it is set.
                        Button("查看发布机") {
                            open = false
                            router.openPublisher(post.shown.flatMap { Relay.for($0)?.cfg.publisher })
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("post-machine")
                    }
                    if let receipt {
                        Link(destination: receipt) { Label("查看作品", systemImage: "link") }
                            .buttonStyle(.bordered)
                            .accessibilityValue(receipt.absoluteString)
                    }
                }
                .font(.subheadline.weight(.semibold))
            }
        }
        .padding(16)
        .frame(width: 300, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("post-status-detail")
    }
}

struct ScanCodeCard: View {
    let record: PubRecord
    let platform: Platform
    /// When the 发布机 sent the code: a new one is fetched when it changes.
    let scan: Date
    @State private var code: UIImage?
    @State private var missing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Group {
                if let code {
                    Image(uiImage: code).interpolation(.none).resizable().scaledToFit()
                        .padding(6)
                        .background(.white, in: RoundedRectangle(cornerRadius: PF.thumbRadius))
                        .accessibilityLabel("\(platform.label)验证二维码")
                        .accessibilityIdentifier("post-scan-code")
                } else if missing {
                    Text("暂时没有取到二维码，正在重试。")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                } else {
                    ProgressView()
                }
            }
            .frame(width: 200, height: 200)
            .frame(maxWidth: .infinity)
            if let code {
                ShareLink(item: Image(uiImage: code), preview: SharePreview("\(platform.label)验证二维码", image: Image(uiImage: code))) {
                    Label("隔空投送到另一台设备", systemImage: "airplayaudio")
                }
                .font(.subheadline.weight(.semibold))
                .accessibilityIdentifier("post-scan-share")
            }
            Text("同一部手机扫不了自己屏幕上的二维码，请先隔空投送到另一台设备，再用微信扫码。二维码换新时这里会同步更新。")
                .font(.footnote).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task(id: scan) { await load() }
    }

    /// Fetched until it comes (the 发布机 browser shows no window to look at instead); stops when the card goes away.
    private func load() async {
        var attempt = 0
        while !Task.isCancelled {
            if let relay = Relay.for(record), let d = try? await relay.scanCode(record.id, platform: platform.rawValue),
               let i = UIImage(data: d) {
                code = i
                missing = false
                return
            }
            attempt += 1
            if attempt >= 2, code == nil { missing = true }
            try? await Task.sleep(for: .seconds(3))
        }
    }
}

/// A platform's standing in words, for its chip's detail and the line under a 发布稿's title.
@MainActor
enum PostStatus {
    private static var machine: Machine { Machine.shared }

    /// "12月4日 12:09 的重新发布已撤回", "… 未发出": a press after the one that went out, which came to nothing.
    static func later(_ at: Date, _ s: PubPlatform) -> String {
        let f = DateFormatter()
        f.dateFormat = "M月d日 HH:mm"
        return f.string(from: at) + " 的重新发布" + (s.takenBack ? "已撤回" : Build.testing && s.dryRunDone ? "为试运行" : "未发出")
    }

    /// What a 发布机 is doing with a post on its way: "排队 · 前面还有 2 条", "试运行，只填写、不发布", "正在撤回".
    static func progress(_ s: PubPlatform) -> String {
        if s.cancelling == true { return "正在撤回" }
        if let stage = s.stage { return stage }
        if s.state == .queued { return s.ahead.map { $0 == 0 ? "排队 · 下一个轮到" : "排队 · 前面还有 \($0) 条" } ?? "排队中" }
        return "正在发布"
    }

    /// Where a post on its way is held up, in a few words for the line under the title (the whole of it is in the chip's
    /// detail): the 发布机 offline or not reached, the pairing gone, something to do on the 发布机.
    static func holdUp(_ post: Post) -> String? {
        guard let r = post.last, r.local != true, r.active, post.platform != .mo else { return nil }
        if Relay.for(r) == nil { return "看不到进度" }
        switch machine.status {
        case .offline: return "\(machine.name)离线"
        case .invalid: return "配对已失效"
        case .unreachable: return "连不上\(machine.name)"
        case .online:
            if machine.attentionText != nil { return "发布机需处理" }
            // Not here when its Live Photos go out Live: a phone or iPad posts those, not the Mac's browser.
            let viaBrowser = AppObjects.library.map { post.sendsLive(library: $0) } != true
            if r.state(post.platform)?.state == .scheduled, viaBrowser, machine.logins[post.platform.rawValue] == false {
                return "\(post.platform.label)未登录"
            }
            return nil
        default: return nil
        }
    }

    /// The line under the title once 发布 was pressed: "已发布 11月26日", "21:00 发", "发布中", "发布失败".
    static func line(_ post: Post) -> String {
        if post.dryRunDone {
            return post.last?.local == true && post.platform == .xhs ? "已填好，停在发布前" : "试运行完成"
        }
        if post.takenBack { return "已撤回" }
        switch post.standing {
        case 0:
            // On its way: what the 发布机 is doing, or where it is held up, in a few words (the whole of it opens from the chip).
            if let hold = holdUp(post) { return hold }
            // 当场发: nothing is uploaded; the pictures are made, then the step this device is on, in about ten characters
            // (朋友圈 too: it is driven here like 小红书).
            if post.last?.local == true, let s = post.state {
                if s.state == .uploading { return "在准备图片" }
                if s.state == .running { return s.stage.flatMap { $0.isEmpty ? nil : $0 } ?? "正在发布" }
            }
            if let s = post.state, post.platform != .mo, s.state == .queued || s.state == .running { return progress(s) }
            return post.last.flatMap { $0.scheduled.map { shortTime($0) + " 发" } } ?? (post.state.map { stateText($0) } ?? "发布中")
        case 2: return post.state.map { stateText($0) } ?? "发布失败"
        default:
            guard let r = post.shown else { return "已发布" }
            let f = DateFormatter()
            f.dateFormat = "M月d日"
            return "已发布 " + f.string(from: r.at)
        }
    }

    static func note(_ post: Post) -> (icon: String, color: Color, text: String, machine: Bool)? {
        guard !post.isDraft, let r = post.shown else { return nil }
        // A 试运行 that stopped before the Post button: done, in the 发布机's plain words (as the 发布 sheet shows it).
        if Build.testing, let s = r.state(post.platform), s.dryRunDone { return ("checkmark.circle.fill", PF.ok, s.message ?? stateText(s), false) }
        if let s = r.state(post.platform), s.published, let said = s.message, !said.isEmpty {
            return ("checkmark.circle.fill", PF.ok, said, false)
        }
        if let s = r.state(post.platform), s.state == .failed || s.state == .needsUser {
            let why = RouteFailure.tell(s.message, way: r.way, name: machine.name) ?? r.error ?? ""
            // Earlier model rehearsals stored their diagnostic as the status message. Keep it
            // in the trace and give those saved drafts the same recovery instruction.
            if r.local == true, post.platform == .xhs, UUID(uuidString: r.id) != nil,
               why.contains("账号") || why.contains("小红书号"),
               FileManager.default.fileExists(atPath: RunRecord.documents.appending(path: "publisher-runs").appending(path: r.id).appending(path: "xhs/model").path) {
                return ("exclamationmark.circle.fill", .orange, PhoneAgent.accountRecovery, false)
            }
            if why.hasPrefix("已撤回") { return ("arrow.uturn.backward.circle", .secondary, why == "已撤回" ? "已撤回，可以重新发布" : why + "。可以重新发布", false) }
            // The line above it already says 发布失败 / 需处理: here only why, in the 发布机's words.
            if !why.isEmpty { return ("exclamationmark.circle.fill", .orange, why, false) }
            if r.local == true {
                return ("exclamationmark.circle.fill", .orange, "在\(Dev.thisModel)上没发出去，没有记下原因。可以重新发布。", false)
            }
            let named = r.publisher.flatMap { PublisherBook.shared.publisher($0)?.name } ?? machine.name
            // A name it was given goes in 「」; the plain word 发布机 does not.
            let name = named == "发布机" ? named : "「\(named)」"
            return ("exclamationmark.circle.fill", .orange, "\(name)报告没发出去，没说原因。可以重新发布；再失败就到\(name)上看看。", true)
        }
        guard r.local != true, r.active, post.platform != .mo else { return nil }
        if Relay.for(r) == nil {
            return ("exclamationmark.triangle.fill", .orange, "已不再配对这台发布机，看不到进度；这条照样会发，重新配对它后能接着看、能撤回。", true)
        }
        switch machine.status {
        case .offline:
            return ("moon.zzz.fill", .orange, "\(machine.name)离线，" + (r.scheduled == nil ? "30 分钟内上线就照发" : "到点后 30 分钟内上线就照发")
                    + "，过了算失败。", true)
        case .invalid:
            return ("exclamationmark.triangle.fill", .orange, "和「\(machine.name)」的配对已失效：这条照样会发，重新配对后接着看进度。", true)
        case .unreachable:
            // Which way and which step (`Machine.problem`); the progress follows when that works again. A tap opens 设置 → 发布机.
            return ("wifi.exclamationmark", .orange,
                    (machine.problem ?? .serverUnreachable).message(name: machine.name, offWiFi: machine.onLAN) + "进度待恢复后更新。", true)
        case .online:
            if let reason = machine.attentionText { return ("exclamationmark.triangle.fill", .orange, reason, true) }
            // Not here when its Live Photos go out Live: a phone or iPad posts those, not the Mac's browser.
            let viaBrowser = AppObjects.library.map { post.sendsLive(library: $0) } != true
            if r.state(post.platform)?.state == .scheduled, viaBrowser, machine.logins[post.platform.rawValue] == false {
                return ("exclamationmark.triangle.fill", .orange,
                        "「\(machine.name)」上\(post.platform.label)还没登录：到点前登录好，不然会报「需处理」。", true)
            }
            return nil
        default:
            return nil
        }
    }

    /// Takes platform `tid`'s job back while the Mac has not started on it; afterwards 发布 works again. What happens
    /// shows on the chip and under the title; only what could not be done is returned, for the chip's detail.
    static func takeBack(_ tid: UUID, pid: UUID, store: Store) async -> String? {
        guard let r = store.project(pid)?.post(tid)?.last, r.active else { return nil }
        let here = PublishRun.takeBackHere(r.id)
        // Asked of the 发布机 it went to.
        guard let relay = Relay.for(r) else {
            if here { store.setRecord(StatusSync.giveUp(r, PublishRun.takenBackNote), post: tid, pid: pid); return nil }
            return "这台手机已不再配对那台发布机：重新配对它后才能撤回"
        }
        do {
            if try await relay.cancel(job: r.id) {
                // The Mac was filling it in: it stops that and clears what it had put on the platform; the record follows
                // when the job says cancelled (or that it pressed 发布 first).
                var next = r
                for (k, v) in r.platforms where v.state.active { var p = v; p.cancelling = true; p.stage = "正在撤回"; next.platforms[k] = p }
                store.setRecord(next, post: tid, pid: pid)
                return nil
            }
            store.setRecord(StatusSync.giveUp(r, "已撤回"), post: tid, pid: pid)
        } catch RelayError.http(409, let why) where why.contains("finished") {
            // Over already (gone out, or given up as not sent): its record catches up.
            if let next = await StatusSync.refresh(r) { store.setRecord(next, post: tid, pid: pid) }
        } catch RelayError.http(let code, _) where code == 409 {
            return "发布机已开始发布，无法撤回"
        } catch RelayError.http(let code, _) where code == 404 {
            // Stopped here before anything of it reached the relay: taken back all the same.
            store.setRecord(StatusSync.giveUp(r, here ? PublishRun.takenBackNote : "发布机未找到该任务，已取消等待"), post: tid, pid: pid)
        } catch RelayError.revoked where !here {
            return "和发布机的配对已失效：重新配对后才能撤回"
        } catch {
            // Stopped here and never handed over: what reached the relay is given up there on its own.
            if here { store.setRecord(StatusSync.giveUp(r, PublishRun.takenBackNote), post: tid, pid: pid); return nil }
            return "撤回失败：\(error.localizedDescription)"
        }
        return nil
    }
}
