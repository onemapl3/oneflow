import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct ViewerStart: Identifiable {
    let id = UUID()
    let ids: [String]
    let index: Int
}

struct EditTarget: Identifiable {
    let id: String
}

struct StitchTarget: Identifiable {
    let id = UUID()
    let ids: [String]

    /// Why the picked photos can't be stitched, or nil when they can. 拼图 stays readable when they can't (dimmed, not
    /// disabled: a disabled toolbar button on the Mac lost its words) and says this when pressed.
    static func problem(count: Int, video: Bool = false) -> String? {
        if video { return "视频不能拼图" }
        if !(2...4).contains(count) { return "拼图要选 2–4 张，现在选了 \(count) 张" }
        return nil
    }
}

/// A project: its collections (posts), or all of its photos. One switch at the bottom.
struct ProjectView: View {
    let pid: UUID
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var toaster: Toaster
    @EnvironmentObject private var library: PhotoLibrary
    @State private var showingPhotoPicker = false
    @AppStorage("macTile") private var tile: Double = 210
    @State private var choosingFiles = false
    @State private var choosingFolder = false
    @State private var pickedPhotos: [PhotosPickerItem] = []
    @State private var showingVideoPicker = false
    @State private var pickedVideos: [PhotosPickerItem] = []
    /// 从「文件」导入视频.
    @State private var importingFile = false
    @State private var photoAccessMessage: String?
    @State private var scrollToPhoto: String?
    @State private var saving = false
    /// The Mac's 导出到文件夹… for the photos picked: the folder is chosen first.
    @State private var exporting = false
    /// What that 导出到文件夹… takes: the picked photos, or the one right-clicked or highlighted.
    @State private var exportIDs: [String] = []
    @State private var mode = Mode.collections
    @State private var modeSet = false
    @State private var filter = Filter.all
    @State private var choosingPostPhotos = false
    @State private var newPost = false
    @State private var madePosts: [UUID] = []
    @State private var selecting = false
    @State private var selected: [String] = []
    #if targetEnvironment(macCatalyst)
    @State private var managingCollections = false
    #endif
    @State private var viewer: ViewerStart?
    @State private var editing: EditTarget?
    @State private var stitching: StitchTarget?
    @State private var naming: [String]?
    @State private var newName = ""
    @State private var reviewing = false
    @State private var renamingColl: PCollection?
    @State private var deletingColl: PCollection?
    /// 旗标, 星级 and 高星在前 over the photo grid; they stack with the group filter.
    @State private var culling = Culling()
    /// How the grid is scrolled: the 旗标/星级 row steps aside going down.
    @State private var scroll = GridScroll()
    /// The photo the arrow keys move on the Mac (`GridKeys`), and which photos are on screen.
    @State private var cursor: String?
    @State private var seen = GridSeen()
    /// Where a ⇧-click's run starts (Mac): the photo clicked last.
    @State private var anchor: String?
    /// Another device's project (跨设备项目): where it is, and 下载原片 of the photos picked (the Mac: to a folder chosen first).
    @ObservedObject private var space = SpaceSync.shared
    @State private var downloading = false
    @State private var choosingDownloadFolder = false

    enum Mode: Hashable { case collections, photos }
    enum Filter: Hashable { case all, free, edited, stitch, videos, collection(UUID) }

    var body: some View {
        if let p = store.project(pid) {
            content(p)
        } else {
            Color.clear.onAppear { router.path.removeAll() }
        }
    }

    /// The photos the grid shows: the group filter, then 旗标 and 星级.
    private func filtered(_ p: Project) -> [PItem] {
        culling.apply(grouped(p))
    }

    private func grouped(_ p: Project) -> [PItem] {
        switch filter {
        case .all: return p.items
        case .free:
            let used = Set(p.collections.flatMap(\.ids))
            return p.items.filter { !used.contains($0.id) }
        case .edited: return p.editedItems
        case .stitch: return p.items.filter(\.isStitch)
        case .videos: return p.items.filter(\.isVideo)
        case .collection(let cid): return p.photos(p.collection(cid)?.ids ?? [])
        }
    }

    /// The page's grid, with the Mac's folder panel for 导出到文件夹… (apart from `content`, for the compiler).
    private func shown(_ p: Project) -> some View {
        Group {
            switch mode {
            case .collections: collectionsView(p)
            case .photos: photosView(p)
            }
        }
        .background { Color.clear.folderChooser(isPresented: $exporting) { folder in save(p, folder: folder) } }
        // 文件 → 导出到文件夹… (⇧⌘E), when this page is in front: the picked photos, else the highlighted one.
        .onChange(of: router.menuAsk) { _, ask in
            guard ask?.what == .export, gridKeysOn, router.tab == .projects, router.path.last == .project(pid) else { return }
            export(selecting && !selected.isEmpty ? selected : cursor.map { [$0] } ?? [])
        }
        // A second panel on a view of its own: two file panels on one view, only one answers.
        .background { Color.clear.folderChooser(isPresented: $choosingDownloadFolder) { folder in downloadOriginals(folder: folder) } }
        // Originals or a larger picture on their way from the device that has them: a thin bar, over nothing, gone when done.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if p.isRemote { RemoteTransferBar() }
        }
    }

    /// Another device's project that cannot be changed now (that device off, its card out, the server not reached): why.
    private func blocked(_ p: Project) -> String? {
        p.isRemote ? space.originStatus(for: p).blockReason : nil
    }

    /// The line under the title: what it holds, and for another device's project, where it is.
    private func subtitle(_ p: Project) -> String {
        guard let o = p.origin else { return "\(p.countText) · \(p.rangeText)" }
        return "\(p.countText) · \(space.device(for: o.memberID)?.name ?? o.deviceName)"
    }

    /// The Mac's 导出到文件夹…: the folder first, then edited photos as JPEGs with their edits, the rest as their originals.
    private func export(_ ids: [String]) {
        guard !ids.isEmpty else {
            toaster.show("请先选择要导出的照片")
            return
        }
        if store.project(pid)?.isRemote == true {
            exportIDs = ids
            choosingDownloadFolder = true
            return
        }
        exportIDs = ids
        exporting = true
    }

    private func content(_ p: Project) -> some View {
        shown(p)
        .navigationTitle(p.name)
        .navigationSubtitle(selecting ? pickedText(p) : subtitle(p))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(selecting)
        .toolbar { toolbar(p) }
        #if targetEnvironment(macCatalyst)
        .toolbar { ToolbarItem(placement: .topBarTrailing) { TileSlider(tile: $tile) } }
        #endif
        .gridSizeKeys($tile, enabled: gridKeysOn)
        .toolbar(.hidden, for: .tabBar)
        .fullScreenCover(item: $viewer) { v in ViewerView(pid: pid, ids: v.ids, start: v.index, onShow: { cursor = $0 })
            .appEnv()
        }
        .fullScreenCover(item: $editing) { e in EditView(pid: pid, id: e.id, tab: .adjust)
            .appEnv()
        }
        .fullScreenCover(item: $stitching) { s in StitchView(pid: pid, ids: s.ids)
            .appEnv()
        }
        .photosPicker(isPresented: $showingPhotoPicker, selection: $pickedPhotos, maxSelectionCount: nil,
                      selectionBehavior: .default, matching: .images, preferredItemEncoding: .current, photoLibrary: .shared())
        .modifier(FileChoosers(media: $choosingFiles, folder: $choosingFolder) { urls in
            FileImport.add(urls, to: FileImport.Target(pid: pid), store: store, router: router, toaster: toaster)
        })
        .onChange(of: pickedPhotos) { _, picks in
            guard !picks.isEmpty else { return }
            addPhotos(picks)
            pickedPhotos = []
        }
        .photosPicker(isPresented: $showingVideoPicker, selection: $pickedVideos, maxSelectionCount: nil,
                      selectionBehavior: .ordered, matching: .videos, preferredItemEncoding: .current, photoLibrary: .shared())
        .onChange(of: pickedVideos) { _, picks in
            guard !picks.isEmpty else { return }
            addPhotos(picks, videos: true)
            pickedVideos = []
        }
        .filePanel(isPresented: $importingFile, types: [.movie], multiple: true) { urls in importFiles(urls) }
        .alert("需要照片访问权限", isPresented: Binding(get: { photoAccessMessage != nil }, set: { if !$0 { photoAccessMessage = nil } })) {
            Button("前往设置") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            Button("好", role: .cancel) {}
        } message: {
            Text(photoAccessMessage ?? "")
        }
        .sheet(isPresented: $newPost, onDismiss: {
            // 用这个视频发 from a video's menu picks it without 选择: nothing made, nothing stays picked.
            if madePosts.isEmpty && !selecting { selected = [] }
            guard !madePosts.isEmpty else { return }
            endSelection()
            // One new post: open it. Several: the project's 发布稿, where they sit by platform.
            if madePosts.count == 1, let id = madePosts.first { router.path.append(.post(pid, id)) }
            else { router.path.append(.posts(pid, nil)) }
            madePosts = []
        }) {
            NewPostSheet(pid: pid, cid: nil, only: selected, onMade: { madePosts = $0 })
                .environmentObject(store).environmentObject(library).environmentObject(toaster)
            .appEnv()
        }
        .sheet(isPresented: $reviewing) { SuggestionSheet(pid: pid)
            .appEnv()
        }
        #if targetEnvironment(macCatalyst)
        .sheet(isPresented: $managingCollections) {
            NavigationStack {
                List {
                    let photos = selected.filter { p.item($0)?.isVideo == false }
                    MacCollectionActions(project: p, ids: photos, edits: gridEdits) {
                        managingCollections = false
                        endSelection()
                    }
                    Button("新合集…", systemImage: "plus") {
                        managingCollections = false
                        newName = ""
                        naming = photos
                    }
                }
                .disabled(blocked(p) != nil)
                .macSheetFit()
                .navigationTitle("加入或移出合集")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("关闭") { managingCollections = false } }
                }
            }
        }
        #endif
        .alert("新合集", isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField("合集名", text: $newName)
            Button("创建") { createCollection(p) }
            Button("取消", role: .cancel) { naming = nil }
        }
        .alert("重命名", isPresented: Binding(get: { renamingColl != nil }, set: { if !$0 { renamingColl = nil } })) {
            TextField("合集名", text: $newName)
            Button("保存") {
                let n = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                if let c = renamingColl, !n.isEmpty { store.updateColl(pid, c.id) { $0.name = n } }
                renamingColl = nil
            }
            Button("取消", role: .cancel) { renamingColl = nil }
        }
        .confirmationDialog("删除「\(deletingColl?.name ?? "")」？", isPresented: Binding(get: { deletingColl != nil }, set: { if !$0 { deletingColl = nil } }), titleVisibility: .visible) {
            Button("删除合集", role: .destructive) {
                if let c = deletingColl { store.deleteCollection(pid, c.id) }
                deletingColl = nil
            }
        } message: {
            Text("照片仍保留在项目中。")
        }
        .onChange(of: mode) { _, _ in scroll = GridScroll() }
        .onAppear {
            guard !modeSet else { return }
            modeSet = true
            mode = p.collections.isEmpty ? .photos : .collections
        }
        .task { demo(p) }
        // Another device's project: its previews come here in order, behind the cells on screen, and stay, so it reads
        // like a project of this device's. The Mac goes on with the other shared projects after it.
        .task(id: p.isRemote ? "\(p.id)|\(p.origin?.revision ?? 0)" : "") {
            guard p.isRemote else { return }
            #if targetEnvironment(macCatalyst)
            RemoteMediaCache.shared.fillPreviews(p, then: store.remoteProjects)
            #else
            RemoteMediaCache.shared.fillPreviews(p)
            #endif
        }
        .onChange(of: router.offerVideo) { _, v in
            // A video added while the project is open (on the Mac, from a file).
            guard let v else { return }
            router.offerVideo = nil
            Task {
                try? await Task.sleep(for: .seconds(0.5))
                offerPost(of: v)
            }
        }
        .task {
            // A project just made of one video: straight to what to do with it.
            guard let v = router.offerVideo else { return }
            router.offerVideo = nil
            try? await Task.sleep(for: .seconds(0.7))
            offerPost(of: v)
        }
    }

    // MARK: toolbar

    @ToolbarContentBuilder
    private func toolbar(_ p: Project) -> some ToolbarContent {
        if choosingPostPhotos {
            ToolbarItem(placement: .topBarLeading) { Button("取消") { endSelection() } }
            ToolbarItem(placement: .topBarTrailing) { filterMenu(p) }
            ToolbarItem(placement: .topBarTrailing) {
                Button("下一步") { newPost = true }
                    .disabled(!canPost(p) || blocked(p) != nil).accessibilityIdentifier("project-post-next")
            }
            // Filtered to the flagged or high-star ones (高星在前), all of them go in that order.
            ToolbarItem(placement: .bottomBar) {
                // Videos go one to a 发布稿: 全选 takes the photos only, and is not offered where there are none.
                let shown = filtered(p).filter { !$0.isVideo }.map(\.id)
                if !selected.isEmpty && Set(selected) == Set(shown) {
                    Button("全不选") { selected = [] }
                } else if !shown.isEmpty {
                    Button("全选 \(shown.count) 张") { selected = shown }
                        .accessibilityIdentifier("project-post-all")
                }
            }
            ToolbarGap(.flexible, placement: .bottomBar)
        } else if selecting {
            ToolbarItem(placement: .topBarLeading) {
                let all = filtered(p).map(\.id)
                Button(selected.count == all.count && !all.isEmpty ? "全不选" : "全选") {
                    selected = selected.count == all.count ? [] : all
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                // 旗标 and 星级 for all of them; the bottom bar is full.
                MarkMenu(items: p.photos(selected),
                         onFlag: { on in store.setFlag(on, for: selected, in: pid) },
                         onStars: { n in store.setStars(n, for: selected, in: pid) })
                    .disabled(blocked(p) != nil)
                Button("新建发布稿", systemImage: "paperplane") { newPost = true }
                    .disabled(!canPost(p) || blocked(p) != nil).accessibilityIdentifier("project-selected-post")
                // Edited photos with their edits; untouched ones are already in the library (the Mac: as their originals).
                // Another device's project has 下载原片 below instead: its originals are not here.
                if !p.isRemote {
                Button(Dev.isMac ? "导出到文件夹…" : "存入相簿", systemImage: saving ? "hourglass" : "square.and.arrow.down") {
                    if Dev.isMac { export(selected); return }
                    guard selected.compactMap({ p.item($0) }).contains(where: \.isEdited) else {
                        toaster.show("所选照片均未编辑，原图已在系统相册中")
                        return
                    }
                    save(p)
                }
                .disabled(selected.isEmpty || saving)
                .accessibilityIdentifier("saveSelected")
                }
            }
            // 完成 stays in the capsule with the three actions here: set apart, it squeezed 已选 N 张 out of the title
            // (the collection, with two actions, has room to set it apart).
            ToolbarItem(placement: .topBarTrailing) {
                Button("完成") { endSelection() }
            }
            ToolbarItem(placement: .bottomBar) {
                #if targetEnvironment(macCatalyst)
                let photos = selected.filter { p.item($0)?.isVideo == false }
                Button(p.collections.isEmpty ? "加入合集" : "加入或移出合集", systemImage: "rectangle.stack.badge.plus") {
                    managingCollections = true
                }
                .labelStyle(.titleAndIcon)
                .disabled(photos.isEmpty || blocked(p) != nil)
                .accessibilityIdentifier("project-selected-collections")
                #else
                Menu {
                    ForEach(p.collections) { c in
                        Button(c.name) { addSelected(to: c.id, p) }
                    }
                    Divider()
                    Button("新合集…", systemImage: "plus") { newName = ""; naming = selected }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "rectangle.stack.badge.plus")
                        Text("加入合集")
                    }
                    .padding(.horizontal, 6)
                }
                .disabled(selected.isEmpty || blocked(p) != nil)
                #endif
            }
            ToolbarGap(.flexible, placement: .bottomBar)
            ToolbarItemGroup(placement: .bottomBar) {
                // Another device's project: its originals, byte for byte (iPhone, iPad: into Photos; the Mac: a folder).
                if p.isRemote {
                    Button(Dev.isMac ? "下载原片到文件夹…" : "下载原片", systemImage: downloading ? "hourglass" : "arrow.down.circle") {
                        downloadPicked(p)
                    }
                    .disabled(selected.isEmpty || downloading || !space.originStatus(for: p).canFetchMedia)
                    .accessibilityIdentifier("project-download-originals")
                }
                let stitchProblem = StitchTarget.problem(count: selected.count, video: selected.contains { p.item($0)?.isVideo == true })
                Button("拼图", systemImage: "rectangle.split.1x2") {
                    if let why = stitchProblem { toaster.show(why); return }
                    let ids = selected
                    endSelection()
                    stitching = StitchTarget(ids: ids)
                }
                .foregroundStyle(stitchProblem == nil ? Color.primary : Color.secondary)
                .disabled(blocked(p) != nil)
                BatchEditMenu(pid: pid, ids: selected.filter { p.item($0)?.isVideo != true }) { id in
                    endSelection()
                    editing = EditTarget(id: id)
                }
                .disabled(blocked(p) != nil)
                Button("移出项目", systemImage: "trash", role: .destructive) {
                    let ids = selected
                    endSelection()
                    remove(ids)
                }
                .disabled(selected.isEmpty || blocked(p) != nil)
            }
        } else {
            // As in Photos: 筛选 and 添加 together, 选择 on its own at the end.
            if mode == .photos {
                ToolbarItem(placement: .topBarTrailing) { filterMenu(p) }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    // Another device's project: its photos are added on that device, not from here.
                    if !p.isRemote {
                    #if targetEnvironment(macCatalyst)
                    // On the Mac photos and videos are files, taken where they are: one panel for both.
                    Button("添加照片或视频…", systemImage: "photo.badge.plus") { choosingFiles = true }
                        .accessibilityIdentifier("project-add-photos")
                    Button("添加文件夹…", systemImage: "folder.badge.plus") { choosingFolder = true }
                    #else
                    Button("添加照片", systemImage: "photo.badge.plus") { Task { await openPhotoPicker() } }
                        .accessibilityIdentifier("project-add-photos")
                    Button("添加视频", systemImage: "video.badge.plus") { Task { await openPhotoPicker(videos: true) } }
                        .accessibilityIdentifier("project-add-videos")
                    Button("从「文件」导入视频", systemImage: "folder.badge.plus") { importingFile = true }
                        .accessibilityIdentifier("project-import-video")
                    #endif
                    }
                    Button("新合集", systemImage: "rectangle.stack.badge.plus") { newName = ""; naming = [] }
                        .disabled(blocked(p) != nil)
                } label: {
                    Label("添加", systemImage: "plus")
                }
                .disabled(p.isRemote && blocked(p) != nil)
                .accessibilityIdentifier("project-add-menu")
            }
            if mode == .photos {
                ToolbarGap(.fixed, placement: .topBarTrailing)
                ToolbarItem(placement: .topBarTrailing) {
                    Button("选择") { withAnimation { selecting = true } }
                }
            }
            ToolbarGap(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Picker("显示", selection: $mode) {
                    Text("合集").tag(Mode.collections)
                    Text("照片").tag(Mode.photos)
                }
                .pickerStyle(.segmented)
                .frame(width: 200)
            }
            // The segmented control has its own capsule; the toolbar's glass behind it read as a second one.
            .ownBackgroundHidden()
            ToolbarGap(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Button("新建发布稿", systemImage: "paperplane") { startPost() }
                    .disabled(p.items.isEmpty || blocked(p) != nil).accessibilityIdentifier("project-new-post")
            }
        }
    }

    private func filterMenu(_ p: Project) -> some View {
        let used = Set(p.collections.flatMap(\.ids))
        var free = 0, edited = 0, stitched = 0, videos = 0
        for it in p.items {
            if !used.contains(it.id) { free += 1 }
            if it.isEdited { edited += 1 }
            if it.isStitch { stitched += 1 }
            if it.isVideo { videos += 1 }
        }
        return Menu {
            Picker("筛选", selection: $filter) {
                Text("全部 \(p.items.count)").tag(Filter.all)
                Text("未入合集 \(free)").tag(Filter.free)
                Text("已编辑 \(edited)").tag(Filter.edited)
                Text("拼图 \(stitched)").tag(Filter.stitch)
                if videos > 0 { Text("视频 \(videos)").tag(Filter.videos) }
                ForEach(p.collections) { c in
                    Text(c.name).tag(Filter.collection(c.id))
                }
            }
        } label: {
            Label("筛选照片", systemImage: filter == .all ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
        }
        .accessibilityIdentifier("project-photo-filter")
    }

    // MARK: collections

    private func collectionsView(_ p: Project) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                // Another device's project: where it is and how it is reached, the first row (scrolls away, never pinned).
                if p.isRemote {
                    RemoteOriginLine(
                        status: space.originStatus(for: p),
                        pendingCount: space.deferredPendingCount(for: p.id),
                        syncingPending: space.isSyncingPending(for: p.id)
                    )
                }
                // The project's posts live on their own page, by platform; here one line leads there.
                if !p.posts.isEmpty {
                    PostsLink(pid: pid, cid: nil, drafts: p.drafts)
                }
                if p.items.contains(where: \.isVideo) {
                    Button {
                        mode = .photos
                        filter = .videos
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "video").foregroundStyle(.secondary)
                            Text("视频 \(p.items.filter(\.isVideo).count) 个").foregroundStyle(.primary)
                            Text("可直接发布").foregroundStyle(.secondary).lineLimit(1)
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .font(.subheadline)
                        .numbers()
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .background(PF.card, in: RoundedRectangle(cornerRadius: PF.cardRadius, style: .continuous))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("project-videos-link")
                }
                if !p.openSuggestions.isEmpty {
                    SuggestionsCard(project: p, onAccept: { acceptAll(p) }, onReview: { reviewing = true })
                }
                LazyVGrid(columns: PFGrid.columns(phone: 2, spacing: 14, tile: tile * 1.6), alignment: .leading, spacing: 22) {
                    ForEach(p.collections) { c in
                        NavigationLink(value: Route.collection(pid, c.id)) { CollectionTile(project: p, coll: c) }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Group {
                                    Button("重命名", systemImage: "pencil") { newName = c.name; renamingColl = c }
                                    Button("删除合集", systemImage: "trash", role: .destructive) { deletingColl = c }
                                }
                                .disabled(blocked(p) != nil)
                            }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .quietChrome($scroll, enabled: !selecting && !choosingPostPhotos)
        .overlay {
            if p.collections.isEmpty && p.openSuggestions.isEmpty && p.posts.isEmpty && !p.items.contains(where: \.isVideo) {
                ContentUnavailableView {
                    Label("还没有合集", systemImage: "rectangle.stack")
                } actions: {
                    Button("去选照片") { mode = .photos }.glassProminentButton()
                }
            }
        }
    }

    // MARK: photos

    private func photosView(_ p: Project) -> some View {
        let base = grouped(p)
        let items = culling.apply(base)
        let groups = groupLabels(p)
        let total = base.count
        let selectedSet = selecting ? Set(selected) : Set<String>()
        return ScrollViewReader { proxy in
            ScrollView {
                if p.isRemote {
                    RemoteOriginLine(
                        status: space.originStatus(for: p),
                        pendingCount: space.deferredPendingCount(for: p.id),
                        syncingPending: space.isSyncingPending(for: p.id)
                    )
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                }
                LazyVGrid(columns: PFGrid.columns(phone: 3, spacing: 2, tile: tile), spacing: 2) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, it in
                        let isSel = selectedSet.contains(it.id)
                        PhotoCell(item: it, group: groups[it.id], selecting: selecting, isSelected: isSel)
                            .macTap { mods in tap(it, in: p, mods: mods) }
                            .contextMenu { photoMenu(it, p) }
                            #if targetEnvironment(macCatalyst)
                            .onDrag { p.isRemote ? NSItemProvider() : AlbumSaver.dragItem(it, store: store, library: library) }
                            #endif
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(it.duration.map { "视频 " + Clip.time($0) } ?? groups[it.id] ?? "照片")
                            .accessibilityAddTraits(.isButton)
                            .accessibilityAddTraits(isSel ? .isSelected : [])
                            .accessibilityValue(LivePhoto.shows(it, library: library) ? "实况" : "")
                            .accessibilityIdentifier("project-photo-\(it.id)")
                            .gridCell(it.id, cursor: cursor, seen: seen)
                            .swipePickCell(i)
                            .id(it.id)
                    }
                }
                .swipePick(selecting ? swipePick(items, p) : nil)
            }
            .quietChrome($scroll, enabled: !selecting && !choosingPostPhotos)
            .gridKeys(ids: items.map(\.id), cursor: $cursor, tile: tile, spacing: 2, seen: seen, enabled: gridKeysOn,
                      selecting: selecting, open: { id in if let it = p.item(id) { tap(it, in: p) } },
                      pick: { id in if let it = p.item(id) { tap(it, in: p) } },
                      escape: { endSelection() },
                      marked: { marked(p) },
                      stars: { ids, n in
                          if let why = blocked(p) { toaster.show(why); return }
                          store.setStars(n, for: ids, in: pid)
                      },
                      flag: { ids in
                          if let why = blocked(p) { toaster.show(why); return }
                          store.setFlag(!ids.allSatisfy { p.item($0)?.isFlagged == true }, for: ids, in: pid)
                      })
            .macKeys(editKeys(p, items))
            #if targetEnvironment(macCatalyst)
            .background { MenuSelectAll(active: gridKeysOn && !items.isEmpty) { selectAll(items) } }
            #endif
            .task(id: scrollToPhoto) {
                if let id = scrollToPhoto {
                    proxy.scrollTo(id, anchor: .center)
                    scrollToPhoto = nil
                }
            }
        }
        // An inset, not a bar: the top bar's blur stays the height of the bar, and the chips float over the photos.
        .safeAreaInset(edge: .top, spacing: 0) {
            CullingBar(culling: $culling, shown: items.count, total: total).awayWhileScrolling(scroll.away)
        }
        .overlay {
            if items.isEmpty {
                if culling.narrows && total > 0 {
                    ContentUnavailableView {
                        Label(culling.flagged ? "没有标旗的照片" : "没有符合星级的照片", systemImage: culling.flagged ? "flag" : "star")
                    } actions: {
                        Button("清除筛选") { culling.flagged = false; culling.minStars = 0 }
                    }
                } else {
                    ContentUnavailableView(filter == .free ? "照片都已入合集" : "没有照片", systemImage: "photo")
                }
            }
        }
    }

    @ViewBuilder
    private func photoMenu(_ it: PItem, _ p: Project) -> some View {
        if it.isVideo {
            // Already cut: it goes out as it is, in a 发布稿 of its own; no 编辑, no 合集 (a collection's photos take a look).
            Group {
                Button("用这个视频发", systemImage: "paperplane") { selected = [it.id]; newPost = true }
                    .accessibilityIdentifier("project-video-post")
                #if targetEnvironment(macCatalyst)
                if !p.isRemote { exportItem(it) }
                #endif
                Button("移出项目", systemImage: "trash", role: .destructive) { remove([it.id]) }
            }
            .disabled(blocked(p) != nil)
        } else {
            // Another device's project while it cannot be changed: looked at only.
            photoOnlyMenu(it, p).disabled(blocked(p) != nil)
        }
    }

    @ViewBuilder
    private func photoOnlyMenu(_ it: PItem, _ p: Project) -> some View {
        #if targetEnvironment(macCatalyst)
        macPhotoMenu(it, p)
        #else
        phonePhotoMenu(it, p)
        #endif
    }

    /// The Mac's right-click menu (design 04): on the picked photos when the one clicked is among them, else on it.
    @ViewBuilder
    private func macPhotoMenu(_ it: PItem, _ p: Project) -> some View {
        let ids = selecting && selected.contains(it.id) ? selected.filter { p.item($0)?.isVideo != true } : [it.id]
        let items = ids.compactMap { p.item($0) }
        MacEditMenuItems(ids: ids, edits: gridEdits) { id in editing = EditTarget(id: id) }
        Divider()
        if !p.isRemote { exportItem(it) }
        Menu {
            MarkMenuItems(items: items,
                          onFlag: { on in store.setFlag(on, for: ids, in: pid) },
                          onStars: { n in store.setStars(n, for: ids, in: pid) })
        } label: {
            Label("旗标和星级", systemImage: "star")
        }
        Menu {
            #if targetEnvironment(macCatalyst)
            MacCollectionActions(project: p, ids: ids, edits: gridEdits) {
                if selecting && selected.contains(it.id) { endSelection() }
            }
            #endif
            Divider()
            Button("新合集…", systemImage: "plus") { newName = ""; naming = ids }
        } label: {
            Label("加入或移出合集", systemImage: "rectangle.stack")
        }
        Divider()
        if !selecting {
            Button("选择", systemImage: "checkmark.circle") {
                withAnimation {
                    selecting = true
                    if !selected.contains(it.id) { selected.append(it.id) }
                }
            }
        }
        Button("复原编辑", systemImage: "arrow.uturn.backward", role: .destructive) { gridEdits.reset(ids) }
            .disabled(!items.contains(where: \.isEdited))
        Button("移出项目", systemImage: "trash", role: .destructive) {
            selected.removeAll { ids.contains($0) }
            remove(ids)
        }
    }

    /// 导出到文件夹… in the right-click menu: the picked photos and videos when the one clicked is among them, else it.
    private func exportItem(_ it: PItem) -> some View {
        let ids = selecting && selected.contains(it.id) ? selected : [it.id]
        return Button(ids.count > 1 ? "导出 \(ids.count) 张到文件夹…" : "导出到文件夹…", systemImage: "square.and.arrow.up") { export(ids) }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(saving)
    }

    private func selectAll(_ items: [PItem]) {
        withAnimation {
            selecting = true
            selected = items.filter { !(choosingPostPhotos && $0.isVideo) }.map(\.id)
        }
    }

    private var gridEdits: GridEdits { GridEdits(pid: pid, store: store, library: library, toaster: toaster) }

    /// The grid's edit keys on the Mac (design §五): ⌘A all, E the editor, ⌘E 自动, ⌘R turn, ⇧⌘C / ⇧⌘V copy and paste
    /// adjustments. They act where 0–5 do: the picked photos, else the highlighted one.
    private func editKeys(_ p: Project, _ items: [PItem]) -> [MacKey] {
        let on = gridKeysOn && blocked(p) == nil
        let ids = marked(p)
        return [
            MacKey(title: "全选", key: "a", modifiers: .command, enabled: gridKeysOn && !items.isEmpty) { selectAll(items) },
            MacKey(title: "编辑照片", key: "e", enabled: on && ids.count == 1) { editing = EditTarget(id: ids[0]) },
            MacKey(title: "自动调整", key: "e", modifiers: .command, enabled: on && !ids.isEmpty) { gridEdits.auto(ids) },
            MacKey(title: "向左旋转 90°", key: "r", modifiers: .command, enabled: on && !ids.isEmpty) { gridEdits.rotate(ids) },
            MacKey(title: "拷贝调整", key: "c", modifiers: [.command, .shift], enabled: on && gridEdits.canCopy(ids)) { gridEdits.copy(ids) },
            MacKey(title: "粘贴调整", key: "v", modifiers: [.command, .shift], enabled: on && !ids.isEmpty) { gridEdits.paste(ids) },
        ]
    }

    /// A click with ⌘ adds the photo to the picked ones (starting 选择), with ⇧ the run from the last one clicked (Mac).
    private func tap(_ it: PItem, in p: Project, mods: UIKeyModifierFlags) {
        let items = filtered(p)
        if mods.contains(.shift), let from = anchor ?? cursor,
           let i = items.firstIndex(where: { $0.id == from }), let j = items.firstIndex(where: { $0.id == it.id }) {
            if !selecting {
                selected = []
                withAnimation { selecting = true }
            }
            for x in items[min(i, j)...max(i, j)] where !selected.contains(x.id) && !(choosingPostPhotos && x.isVideo) {
                selected.append(x.id)
            }
            cursor = it.id
            return
        }
        if mods.contains(.command) || mods.contains(.shift) {
            if !selecting {
                selected = []
                withAnimation { selecting = true }
            }
            tap(it, in: p)
            anchor = it.id
            cursor = it.id
            return
        }
        if selecting { anchor = it.id }
        tap(it, in: p)
    }

    @ViewBuilder
    private func phonePhotoMenu(_ it: PItem, _ p: Project) -> some View {
        Menu {
            ForEach(p.collections) { c in
                if c.ids.contains(it.id) {
                    Button(c.name, systemImage: "checkmark") { store.toggle(it.id, in: c.id, pid: pid) }
                } else {
                    Button(c.name) { store.toggle(it.id, in: c.id, pid: pid) }
                }
            }
            Divider()
            Button("新合集…", systemImage: "plus") { newName = ""; naming = [it.id] }
        } label: {
            Label("合集", systemImage: "rectangle.stack")
        }
        MarkMenuItems(items: [it],
                      onFlag: { on in store.setFlag(on, for: [it.id], in: pid) },
                      onStars: { n in store.setStars(n, for: [it.id], in: pid) })
        Button("编辑", systemImage: "slider.horizontal.3") { editing = EditTarget(id: it.id) }
        Button("选择", systemImage: "checkmark.circle") {
            withAnimation {
                selecting = true
                if !selected.contains(it.id) { selected.append(it.id) }
            }
        }
        Button("移出项目", systemImage: "trash", role: .destructive) { remove([it.id]) }
    }

    private func groupLabels(_ p: Project) -> [String: String] {
        if case .collection(let id) = filter, let c = p.collection(id) {
            return Dictionary(c.ids.map { ($0, c.name) }, uniquingKeysWith: { first, _ in first })
        }
        var out: [String: String] = [:]
        for c in p.collections {
            for id in c.ids where out[id] == nil { out[id] = c.name }
        }
        return out
    }

    // MARK: actions

    private func openPhotoPicker(videos: Bool = false) async {
        #if targetEnvironment(macCatalyst)
        if !videos {
            choosingFiles = true
            return
        }
        #endif
        if !library.canRead { await library.requestAccess() }
        guard library.canRead else {
            photoAccessMessage = videos ? "请允许 OneFlow 访问要加入项目的视频，然后重新选择。" : "请允许 OneFlow 访问要加入项目的照片，然后重新选择。"
            return
        }
        if videos { showingVideoPicker = true } else { showingPhotoPicker = true }
    }

    /// 下载原片 of the photos picked in another device's project: iPhone and iPad save them into Photos as they are; the Mac
    /// asks for a folder first.
    private func downloadPicked(_ p: Project) {
        guard !selected.isEmpty, !downloading else { return }
        if let why = space.originStatus(for: p).blockReason {
            toaster.show(why)
            return
        }
        if Dev.isMac { choosingDownloadFolder = true } else { downloadOriginals(folder: nil) }
    }

    private func downloadOriginals(folder: URL?) {
        guard let p = store.project(pid) else { return }
        let ids = folder != nil && !exportIDs.isEmpty ? exportIDs : selected
        let items = ids.compactMap { p.item($0) }
        guard !items.isEmpty, !downloading else { return }
        exportIDs = []
        downloading = true
        Task {
            let out = await space.downloadOriginals(items, in: p, library: library, folder: folder)
            downloading = false
            toaster.show(RemoteDownload.message(out, folder: folder))
        }
    }

    /// 存入相簿 of the edited photos picked; the Mac's 导出到文件夹… (`folder`) of `exportIDs`, edited or not.
    private func save(_ p: Project, folder: URL? = nil) {
        let items = (folder == nil ? selected : exportIDs).compactMap { p.item($0) }
        guard !saving, !items.isEmpty, folder != nil || items.contains(where: \.isEdited) else { return }
        saving = true
        if folder != nil { toaster.show("正在导出 \(items.count) 张…") }
        Task {
            let out = await AlbumSaver.save(items, styles: nil, store: store, library: library, folder: folder, project: p)
            saving = false
            toaster.show(folder.map { AlbumSaver.message(out, folder: $0) } ?? AlbumSaver.message(out))
        }
    }

    private func addPhotos(_ picks: [PhotosPickerItem], videos: Bool = false) {
        let ids = picks.compactMap(\.itemIdentifier)
        let available = library.assets(ids)
        let assets = ids.compactMap { available[$0] }
        let added = store.addPhotos(assets, to: pid)
        let unavailable = picks.count - assets.count
        let duplicates = assets.count - added.count
        let unit = videos ? "个" : "张"
        var result: [String] = []
        if let first = added.first {
            result.append(videos ? "已添加 \(added.count) 个视频" : "已添加 \(added.count) 张")
            mode = .photos
            filter = videos ? .videos : .all
            scrollToPhoto = first
        }
        // One video: straight to what to do with it, even when it was in the project already.
        if videos, picks.count == 1, unavailable == 0, let id = added.first ?? assets.first?.localIdentifier {
            toaster.show(result.joined(separator: "，"))
            offerPost(of: id)
            return
        }
        if duplicates > 0 { result.append("\(duplicates) \(unit)已在项目中") }
        if unavailable > 0 {
            result.append("\(unavailable) \(unit)无法读取，请检查照片访问权限后重新选择")
            photoAccessMessage = result.joined(separator: "，")
        } else {
            toaster.show(result.joined(separator: "，"))
        }
    }

    /// "3 张", "2 个视频", "3 张 · 1 个视频": what is picked, said as the project says what it holds.
    private func pickedText(_ p: Project) -> String {
        // Nothing picked yet: what to pick (a project of videos only: not 「0 张」, which reads as photos to pick).
        if selected.isEmpty {
            let hasVideos = p.items.contains(where: \.isVideo), hasPhotos = p.items.contains { !$0.isVideo }
            if !choosingPostPhotos { return "未选择" }
            return hasPhotos ? (hasVideos ? "选照片，或选一个视频" : "选照片") : "选一个视频"
        }
        let videos = selected.filter { p.item($0)?.isVideo == true }.count
        return "已选 " + Project.countText(photos: selected.count - videos, videos: videos)
    }

    /// A 发布稿 can be made of what is picked: photos (a video picked with them is left out), or one video alone. Several
    /// videos cannot go in one (each is its own 发布稿).
    private func canPost(_ p: Project) -> Bool {
        let videos = selected.filter { p.item($0)?.isVideo == true }.count
        if selected.isEmpty { return false }
        return videos == 0 || videos == 1 && selected.count == 1 || selected.count > videos
    }

    /// 用这个视频发, for a video just added: the platforms to tick, then the 发布稿 (closing the sheet leaves the video in
    /// the project).
    private func offerPost(of id: String) {
        guard store.project(pid)?.item(id)?.isVideo == true else { return }
        mode = .photos
        filter = .videos
        selected = [id]
        newPost = true
    }

    /// Videos picked in 文件: put into Photos (the project holds what is in the library), then added like the ones
    /// picked there.
    private func importFiles(_ urls: [URL]) {
        Task {
            if !library.canRead { await library.requestAccess() }
            guard library.canRead else {
                photoAccessMessage = "请允许 OneFlow 访问照片，才能把视频存进项目。"
                return
            }
            toaster.show(urls.count == 1 ? "正在导入视频…" : "正在导入 \(urls.count) 个视频…")
            var ids: [String] = []
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                if let id = try? await library.importVideo(url) { ids.append(id) }
            }
            let found = library.assets(ids)
            let assets = ids.compactMap { found[$0] }
            let added = store.addPhotos(assets, to: pid)
            guard let first = added.first else {
                toaster.show("没能导入视频，请确认文件是视频")
                return
            }
            mode = .photos
            filter = .videos
            scrollToPhoto = first
            let failed = urls.count - added.count
            toaster.show("已导入 \(added.count) 个视频" + (failed > 0 ? "，\(failed) 个没能导入" : ""))
            if added.count == 1, failed == 0 { offerPost(of: first) }
        }
    }

    /// 划选 over the grid while 选择 is on. Picking a 发布稿's photos, a swipe passes over videos and, once it picks a photo,
    /// takes off a video picked before (photos or one video, as `tap`).
    private func swipePick(_ items: [PItem], _ p: Project) -> SwipePick {
        SwipePick(count: items.count, id: { items[$0].id }, picked: selected, set: { ids in
            guard choosingPostPhotos, ids.contains(where: { p.item($0)?.isVideo == false }) else { selected = ids; return }
            if selected.contains(where: { p.item($0)?.isVideo == true }) { toaster.show("视频单独成一条发布稿，已换成照片") }
            selected = ids.filter { p.item($0)?.isVideo != true }
        }, skips: { choosingPostPhotos && items[$0].isVideo })
    }

    private func tap(_ it: PItem, in p: Project) {
        if selecting {
            if let i = selected.firstIndex(of: it.id) {
                selected.remove(at: i)
            } else if choosingPostPhotos, it.isVideo || selected.contains(where: { p.item($0)?.isVideo == true }) {
                // A 发布稿 sends photos or one video, never both (no platform takes them in one post).
                if !selected.isEmpty { toaster.show(it.isVideo ? "视频单独成一条发布稿，已换成这个视频" : "视频单独成一条发布稿，已换成照片") }
                selected = [it.id]
            } else {
                selected.append(it.id)
            }
        } else {
            cursor = it.id
            let items = filtered(p)
            viewer = ViewerStart(ids: items.map(\.id), index: items.firstIndex(where: { $0.id == it.id }) ?? 0)
        }
    }

    /// The grid's keys wait while anything is open over it.
    private var gridKeysOn: Bool {
        viewer == nil && editing == nil && stitching == nil && !newPost && !reviewing && naming == nil
            && renamingColl == nil && deletingColl == nil
    }

    /// What 0–5 and P/. mark in the grid: the picked photos in 选择, else the highlighted one (photos only).
    private func marked(_ p: Project) -> [String] {
        let ids = selecting && !selected.isEmpty ? selected : cursor.map { [$0] } ?? []
        return ids.filter { p.item($0).map { !$0.isVideo } ?? false }
    }

    private func startPost() {
        mode = .photos
        filter = .all
        selected = []
        choosingPostPhotos = true
        selecting = true
    }

    private func endSelection() {
        withAnimation {
            selecting = false
            choosingPostPhotos = false
            selected = []
        }
    }

    private func addSelected(to cid: UUID, _ p: Project) {
        let name = p.collection(cid)?.name ?? ""
        let added = store.add(selected.filter { p.item($0)?.isVideo != true }, to: cid, in: pid)
        endSelection()
        if added.isEmpty {
            toaster.show("所选照片已在「\(name)」中")
        } else {
            toaster.show("已加入「\(name)」\(added.count) 张") { store.remove(added, from: cid, in: pid) }
        }
    }

    private func createCollection(_ p: Project) {
        let ids = (naming ?? []).filter { p.item($0)?.isVideo != true }
        let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        let cid = store.addCollection(pid, name: name.isEmpty ? "合集 \(p.collections.count + 1)" : name, ids: ids)
        naming = nil
        if ids.isEmpty {
            router.path.append(.collection(pid, cid))
        } else {
            endSelection()
            toaster.show("已创建合集，加入 \(ids.count) 张")
        }
    }

    private func remove(_ ids: [String]) {
        guard let before = store.removeItems(Set(ids), from: pid) else { return }
        toaster.show("已移出 \(ids.count) 张，原图仍在系统相册中") { store.restore(before) }
    }

    private func acceptAll(_ p: Project) {
        let before = p
        let n = store.acceptSuggestions(pid)
        toaster.show("已创建 \(n) 个合集") { store.restore(before) }
    }

    private func demo(_ p: Project) {
        #if DEBUG
        if DemoSeed.is("photos") || DemoSeed.is("select") || DemoSeed.is("viewer") { mode = .photos }
        if DemoSeed.is("select") {
            selecting = true
            selected = Array(p.items.dropFirst(3).prefix(3).map(\.id))
        }
        if DemoSeed.is("viewer") { viewer = ViewerStart(ids: p.items.map(\.id), index: 9) }
        if DemoSeed.is("stitch") { stitching = StitchTarget(ids: Array(p.items.dropFirst(1).prefix(2).map(\.id))) }
        if DemoSeed.is("edit"), let it = p.items.dropFirst(2).first { editing = EditTarget(id: it.id) }
        #endif
    }
}

// MARK: - pieces

struct PhotoCell: View {
    let item: PItem
    let group: String?
    let selecting: Bool
    let isSelected: Bool
    @EnvironmentObject private var library: PhotoLibrary

    var body: some View {
        // The photo itself, crop and colour included: frames and watermarks belong to posts.
        ItemThumb(item: item, side: 360)
            .aspectRatio(1, contentMode: .fit)
            .overlay(alignment: .bottomLeading) {
                if let group, !selecting {
                    Text(group).font(.caption2.weight(.semibold)).foregroundStyle(.white).lineLimit(1)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.black.opacity(0.45), in: Capsule())
                        .padding(5)
                }
            }
            .overlay(alignment: .topLeading) {
                HStack(spacing: 4) {
                    if item.isStitch {
                        Image(systemName: "rectangle.split.1x2.fill").font(.caption).foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.5), radius: 2)
                    }
                    MarkBadge(item: item)
                }
                .padding(5)
            }
            .overlay(alignment: .bottomLeading) {
                if group == nil || selecting, LivePhoto.shows(item, library: library) { LiveGlyph(mark: .photo) }
            }
            .overlay(alignment: .topTrailing) {
                if item.isEdited { EditedBadge().padding(5) }
            }
            .overlay(alignment: .bottomTrailing) {
                // A video, as in Photos: its length in the corner.
                if let d = item.duration, !selecting {
                    Text(Clip.time(d)).font(.caption2.weight(.semibold)).monospacedDigit().foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.6), radius: 2)
                        .padding(6)
                        .accessibilityIdentifier("video-length")
                }
            }
            .overlay {
                if isSelected { Color.white.opacity(0.2) }
            }
            .overlay(alignment: .bottomTrailing) {
                if selecting {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, isSelected ? Color.accentColor : Color.black.opacity(0.15))
                        .shadow(color: .black.opacity(0.3), radius: 1)
                        .padding(5)
                }
            }
            .contentShape(Rectangle())
    }
}

struct CollectionTile: View {
    let project: Project
    let coll: PCollection

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Group {
                if let first = coll.ids.first.flatMap({ project.item($0) }) {
                    ItemThumb(item: first, side: 600)
                } else {
                    Rectangle().fill(PF.fill).overlay { Image(systemName: "photo.on.rectangle").font(.title).foregroundStyle(.tertiary) }
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: PF.thumbRadius, style: .continuous))
            .overlay(alignment: .topTrailing) {
                let posts = project.posts(of: coll.id)
                let active = posts.contains(where: \.isActive)
                if active || posts.contains(where: { $0.state?.published == true }) {
                    Image(systemName: active ? "paperplane" : "checkmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .glassBackground(in: .circle, tint: active ? .orange : PF.ok)
                        .padding(8)
                }
            }
            Text(coll.name).font(.headline).lineLimit(1)
            Text(collectionStatus(coll, posts: project.posts(of: coll.id))).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).numbers()
        }
        .contentShape(Rectangle())
    }
}

struct SuggestionsCard: View {
    let project: Project
    let onAccept: () -> Void
    let onReview: () -> Void

    var body: some View {
        let sugs = project.openSuggestions
        VStack(alignment: .leading, spacing: 14) {
            Label("分组建议（\(sugs.count) 组）", systemImage: "rectangle.stack").font(.headline)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(sugs) { s in
                        VStack(alignment: .leading, spacing: 4) {
                            Group {
                                if let first = s.ids.first.flatMap({ project.item($0) }) {
                                    ItemThumb(item: first, side: 240)
                                } else {
                                    Rectangle().fill(PF.fill)
                                }
                            }
                            .frame(width: 84, height: 84)
                            .clipShape(RoundedRectangle(cornerRadius: PF.thumbRadius, style: .continuous))
                            Text(s.name).font(.subheadline).lineLimit(1)
                            Text("\(s.ids.count) 张").font(.caption).foregroundStyle(.secondary).numbers()
                        }
                        .frame(width: 84, alignment: .leading)
                    }
                }
            }
            HStack(spacing: 10) {
                Button("全部创建", action: onAccept).glassProminentButton()
                Button("逐个选择", action: onReview).glassButton()
            }
        }
        .padding(16)
        .background(PF.card, in: RoundedRectangle(cornerRadius: PF.cardRadius, style: .continuous))
    }
}

struct SuggestionSheet: View {
    let pid: UUID
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @State private var on: Set<UUID> = []
    @State private var names: [UUID: String] = [:]
    @State private var ready = false

    var body: some View {
        NavigationStack {
            List {
                if let p = store.project(pid) {
                    ForEach(p.openSuggestions) { s in
                        Section {
                            BrandToggle(isOn: Binding(get: { on.contains(s.id) }, set: { if $0 { on.insert(s.id) } else { on.remove(s.id) } })) {
                                TextField("合集名", text: Binding(get: { names[s.id] ?? s.name }, set: { names[s.id] = $0 }))
                            }
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 3) {
                                    ForEach(s.ids.prefix(12), id: \.self) { id in
                                        if let it = p.item(id) {
                                            ItemThumb(item: it, side: 150).frame(width: 50, height: 50)
                                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        }
                                    }
                                }
                            }
                        } footer: {
                            Text("\(s.ids.count) 张")
                        }
                    }
                }
            }
            .navigationTitle("分组建议")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("创建 \(on.count) 个") {
                        let n = store.acceptSuggestions(pid, only: on, names: names)
                        dismiss()
                        toaster.show("已创建 \(n) 个合集")
                    }
                    .disabled(on.isEmpty)
                }
                ToolbarItem(placement: .bottomBar) {
                    Button("忽略建议", role: .destructive) {
                        store.dismissSuggestions(pid)
                        dismiss()
                    }
                }
            }
            .onAppear {
                guard !ready, let p = store.project(pid) else { return }
                ready = true
                on = Set(p.openSuggestions.map(\.id))
                for s in p.openSuggestions { names[s.id] = s.name }
            }
        }
    }
}
