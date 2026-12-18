import Photos
import PhotosUI
import SwiftUI

// MARK: - 项目 tab

struct ProjectsView: View {
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var toaster: Toaster
    @State private var showNew = false
    @State private var choosingFolder = false
    @State private var choosingMedia = false
    @State private var renaming: Project?
    @State private var newName = ""
    @State private var deleting: Project?
    /// Projects of other devices (跨设备项目): where they are and whether they can be changed now.
    @ObservedObject private var space = SpaceSync.shared

    @AppStorage("macTile") private var tile: Double = 210
    private var columns: [GridItem] { PFGrid.columns(phone: 2, spacing: 14, tile: tile * 1.6) }

    var body: some View {
        ScrollView {
            if !library.canRead {
                AccessCard().padding(.horizontal, 16).padding(.top, 8)
            }
            LazyVGrid(columns: columns, alignment: .leading, spacing: 22) {
                // The 发布稿 of 发布 → 新建 are on 发布, not a project here.
                ForEach(store.shownProjects) { p in
                    NavigationLink(value: Route.project(p.id)) {
                        ProjectTile(project: p)
                            .frame(maxHeight: .infinity, alignment: .top)
                    }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier(p.isRemote ? "project-tile-remote-\(p.id.uuidString)" : "")
                        .contextMenu {
                            if p.isRemote {
                                // Another device's project: renamed there or from here while it is on; deleted only there.
                                Button("重命名", systemImage: "pencil") { newName = p.name; renaming = p }
                                    .disabled(!space.originStatus(for: p).canMutate)
                            } else {
                                Button("重命名", systemImage: "pencil") { newName = p.name; renaming = p }
                                Button("删除项目", systemImage: "trash", role: .destructive) { deleting = p }
                            }
                        }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        // Pulled down: the other devices' projects asked for again.
        .refreshable { await SpaceSync.shared.refreshNow() }
        .navigationTitle("项目")
        .tabTitle()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("新建项目", systemImage: "plus") { newProject() }
            }
        }
        .overlay {
            if store.shownProjects.isEmpty && library.canRead {
                #if targetEnvironment(macCatalyst)
                ContentUnavailableView {
                    Label("拖入照片、视频或文件夹", systemImage: "photo.stack")
                } description: {
                    Text("照片留在原处，不会被复制。")
                } actions: {
                    HStack {
                        Button("选择照片或视频…") { choosingMedia = true }.glassProminentButton()
                        Button("选择文件夹…") { choosingFolder = true }.glassButton()
                    }
                }
                #else
                ContentUnavailableView {
                    Label("还没有项目", systemImage: "photo.stack")
                } description: {
                    Text("一次导入一批照片，挑好再新建发布稿。")
                } actions: {
                    Button("新建项目") { showNew = true }.glassProminentButton()
                }
                #endif
            }
        }
        .sheet(isPresented: $showNew) { NewProjectSheet()
            .appEnv()
        }
        .folderImporter(isPresented: $choosingFolder) { urls in
            FileImport.add(urls, to: FileImport.Target(), store: store, router: router, toaster: toaster)
        }
        // A second panel on a view of its own: two file panels on one view, only one answers.
        .background {
            Color.clear.mediaImporter(isPresented: $choosingMedia) { urls in
                FileImport.add(urls, to: FileImport.Target(), store: store, router: router, toaster: toaster)
            }
        }
        .alert("重命名", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("项目名", text: $newName)
            Button("保存") {
                if let p = renaming { store.renameProject(p.id, newName) }
                renaming = nil
            }
            Button("取消", role: .cancel) { renaming = nil }
        }
        .confirmationDialog("删除「\(deleting?.name ?? "")」？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("删除项目", role: .destructive) {
                if let p = deleting { store.deleteProject(p.id) }
                deleting = nil
            }
        } message: {
            Text("仅删除项目和合集，系统相册中的照片不受影响。")
        }
        .task {
            #if DEBUG
            if DemoSeed.is("new") { showNew = true }
            #endif
        }
    }
}

extension ProjectsView {
    /// 新建项目: from the Photos app on the phone; on the Mac a folder, with the photos where they are.
    fileprivate func newProject() {
        #if targetEnvironment(macCatalyst)
        choosingFolder = true
        #else
        showNew = true
        #endif
    }
}

struct ProjectTile: View {
    let project: Project
    @ObservedObject private var space = SpaceSync.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Group {
                if let first = project.items.first {
                    ItemThumb(item: first, side: 700)
                } else {
                    Rectangle().fill(PF.fill)
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: PF.thumbRadius, style: .continuous))
            Text(project.name).font(.headline).lineLimit(1)
            let (photos, videos) = project.mediaCounts
            let collections = project.collections.count
            let summary = "\(Project.countText(photos: photos, videos: videos)) · \(collections) 个合集"
            ViewThatFits(in: .horizontal) {
                Text(summary)
                Text("照片\(photos)·视频\(videos)·合集\(collections)")
                Text("\(Image(systemName: "photo")) \(photos)  \(Image(systemName: "video")) \(videos)  \(Image(systemName: "rectangle.stack")) \(collections)")
            }
            .font(.subheadline).foregroundStyle(.secondary).numbers()
            .lineLimit(1).allowsTightening(true)
            .accessibilityLabel(summary)
            // Another device's: where it is, in grey; a small dot only when it cannot be changed now or edits are pending.
            if project.isRemote {
                let st = space.originStatus(for: project)
                let pending = space.deferredPendingCount(for: project.id)
                HStack(spacing: 5) {
                    if pending > 0 {
                        Circle().fill(Color.orange).frame(width: 6, height: 6)
                    } else if !st.canMutate {
                        Circle().fill(st.tint).frame(width: 6, height: 6)
                    }
                    Text(pending > 0 ? "\(st.badgeText) · \(pending) 项待同步" : st.badgeText).lineLimit(1)
                }
                .font(.footnote).foregroundStyle(.secondary).numbers()
                .accessibilityIdentifier("project-tile-origin")
            }
        }
        .contentShape(Rectangle())
    }
}

struct AccessCard: View {
    @EnvironmentObject private var library: PhotoLibrary

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("需要访问照片", systemImage: "photo.on.rectangle").font(.headline)
            Text("新建项目需要从系统相册选择照片，原图不会被修改。").font(.subheadline).foregroundStyle(.secondary)
            Button(library.status == .denied ? "前往设置" : "允许访问") {
                if library.status == .denied {
                    if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                } else {
                    Task { await library.requestAccess() }
                }
            }
            .glassProminentButton()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PF.card, in: RoundedRectangle(cornerRadius: PF.cardRadius, style: .continuous))
    }
}

// MARK: - new project

struct NewProjectSheet: View {
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var router: Router
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var showingLibrary = false
    @State private var albums: [AlbumInfo] = []
    /// The album being picked from, its photos newest first, and the ones picked.
    @State private var album: AlbumInfo?
    @State private var albumPhotos: [PHAsset] = []
    @State private var albumPicked: Set<String> = []
    @State private var chosen: [PHAsset]?
    @State private var name = ""
    @State private var picks: [PhotosPickerItem] = []

    var body: some View {
        NavigationStack {
            Group {
                if let chosen { nameStep(chosen) } else if let album { albumStep(album) } else { albumList }
            }
            .navigationTitle(chosen != nil ? "项目名称" : album?.title ?? "新建项目")
            .navigationSubtitle(chosen == nil && album != nil && !albumPicked.isEmpty ? "已选 \(albumPicked.count) 项" : "")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if chosen != nil {
                        Button("返回", systemImage: "chevron.left") { chosen = nil }
                    } else if album != nil {
                        Button("返回", systemImage: "chevron.left") { album = nil; albumPicked = [] }
                    } else {
                        Button("取消", systemImage: "xmark") { dismiss() }
                    }
                }
                if chosen == nil && album == nil {
                    ToolbarItem(placement: .principal) {
                        Picker("来源", selection: $showingLibrary) {
                            Text("相簿").tag(false)
                            Text("图库").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 180)
                    }
                }
                if let chosen {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("创建") { create(chosen) }
                    }
                } else if let album {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("下一步") { albumDone(album) }.disabled(albumPicked.isEmpty)
                    }
                }
            }
        }
        .photosPicker(isPresented: $showingLibrary, selection: $picks, maxSelectionCount: nil,
                      matching: .any(of: [.images, .videos]), preferredItemEncoding: .current, photoLibrary: .shared())
        .onChange(of: picks) { _, items in
            guard !items.isEmpty else { return }
            pickDone(items)
            picks = []
        }
        .task {
            if !library.canRead { await library.requestAccess() }
            albums = library.albums()
        }
    }

    private var albumList: some View {
        List {
            if library.status == .limited {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("OneFlow 仅能访问部分照片")
                            .font(.subheadline)
                        Button("允许访问全部照片") { openSettings() }
                            .font(.subheadline.weight(.semibold))
                    }
                    .padding(.vertical, 4)
                    .accessibilityIdentifier("photo-access-limited")
                }
            }
            ForEach(albums) { a in
                Button {
                    albumPhotos = library.photos(in: a.collection)
                    albumPicked = []
                    album = a
                } label: { AlbumRow(album: a) }
                .buttonStyle(.plain)
            }
        }
        .overlay {
            if library.status == .denied || library.status == .restricted {
                ContentUnavailableView {
                    Label("无法访问照片", systemImage: "photo.badge.exclamationmark")
                } description: {
                    Text("请在设置中允许 OneFlow 访问全部照片。")
                } actions: {
                    Button("前往设置") { openSettings() }
                }
            } else if albums.isEmpty && library.status != .limited {
                ContentUnavailableView("没有相簿", systemImage: "rectangle.stack")
            }
        }
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }

    /// All of an album's photos, newest first; tap the ones for the project, or 全选 for the whole album.
    private func albumStep(_ a: AlbumInfo) -> some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 4), spacing: 2) {
                ForEach(Array(albumPhotos.enumerated()), id: \.element.localIdentifier) { i, asset in
                    let id = asset.localIdentifier
                    let on = albumPicked.contains(id)
                    ItemThumb(item: Self.thumbItem(asset), side: 260)
                        .aspectRatio(1, contentMode: .fit)
                        .overlay(alignment: .bottomLeading) { VideoBadge(asset: asset) }
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: on ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, on ? Color.accentColor : Color.black.opacity(0.15))
                                .padding(5)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            if on { albumPicked.remove(id) } else { albumPicked.insert(id) }
                        }
                        .accessibilityElement()
                        .accessibilityLabel(Self.takenLabel(asset))
                        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
                        .accessibilityIdentifier("album-photo")
                        .swipePickCell(i)
                }
            }
            .swipePick(SwipePick(count: albumPhotos.count, id: { albumPhotos[$0].localIdentifier }, picked: Array(albumPicked),
                                 set: { albumPicked = Set($0) }))
        }
        .toolbar {
            // 全部照片 is the whole phone: no 全选 there.
            if a.collection.assetCollectionSubtype != .smartAlbumUserLibrary {
                ToolbarItem(placement: .bottomBar) {
                    let all = !albumPhotos.isEmpty && albumPicked.count == albumPhotos.count
                    Button(all ? "全不选" : "全选") {
                        albumPicked = all ? [] : Set(albumPhotos.map(\.localIdentifier))
                    }
                    .accessibilityIdentifier("album-pick-all")
                }
            }
        }
    }

    /// 「照片，2025年10月1日 10:00」, as the system picker reads its photos out.
    private static func takenLabel(_ a: PHAsset) -> String {
        let kind = a.mediaType == .video ? "视频" : "照片"
        guard let d = a.creationDate else { return kind }
        return kind + "，" + takenFormat.string(from: d)
    }

    private static let takenFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy年M月d日 HH:mm"
        return f
    }()

    private func albumDone(_ a: AlbumInfo) {
        let list = albumPhotos.filter { albumPicked.contains($0.localIdentifier) }
        guard !list.isEmpty else { return }
        // An album the person made names the project; 最近添加 and 个人收藏 do not.
        name = a.collection.assetCollectionType == .album ? a.title : defaultName(list)
        chosen = list
    }

    private func pickDone(_ items: [PhotosPickerItem]) {
        let ids = items.compactMap(\.itemIdentifier)
        let map = library.assets(ids)
        let list = ids.compactMap { map[$0] }
        guard !list.isEmpty else { return }
        name = defaultName(list)
        chosen = list
    }

    private func nameStep(_ list: [PHAsset]) -> some View {
        Form {
            Section {
                TextField("项目名", text: $name).font(.title2.weight(.semibold))
            }
            // On the page, not on a white row: a short last line no longer looks like a photo that did not load.
            Section {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 4), spacing: 2) {
                    ForEach(list.prefix(40), id: \.localIdentifier) { a in
                        ItemThumb(item: Self.thumbItem(a), side: 240)
                            .aspectRatio(1, contentMode: .fit)
                            .overlay(alignment: .bottomLeading) { VideoBadge(asset: a) }
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    }
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
            } header: {
                let videos = list.filter { $0.mediaType == .video }.count
                Text(videos == 0 ? "\(list.count) 张照片" : Project.countText(photos: list.count - videos, videos: videos))
            }
        }
    }

    private func create(_ list: [PHAsset]) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = store.createProject(name: n.isEmpty ? defaultName(list) : n, assets: list)
        dismiss()
        if list.count == 1, list[0].mediaType == .video { router.offerVideo = list[0].localIdentifier }
        router.tab = .projects
        router.path = [.project(pid)]
    }

    private func defaultName(_ list: [PHAsset]) -> String {
        let dates = list.compactMap(\.creationDate)
        guard let a = dates.min(), let b = dates.max() else { return "新项目" }
        let f = DateFormatter()
        f.dateFormat = "M月d日"
        if Calendar.current.isDate(a, inSameDayAs: b) { return f.string(from: a) }
        return f.string(from: a) + "–" + f.string(from: b)
    }
}

extension NewProjectSheet {
    /// What the album and the name step show for an asset: a video keeps its length, which marks it as one.
    static func thumbItem(_ a: PHAsset) -> PItem {
        var it = PItem(id: a.localIdentifier, w: a.pixelWidth, h: a.pixelHeight)
        if a.mediaType == .video { it.duration = max(a.duration, 0) }
        return it
    }
}

/// A video's length in the corner of its thumbnail, as in Photos; nothing on a photo.
struct VideoBadge: View {
    let asset: PHAsset

    var body: some View {
        if asset.mediaType == .video {
            HStack(spacing: 3) {
                Image(systemName: "play.fill").font(.system(size: 8))
                Text(Clip.time(asset.duration)).font(.caption2.weight(.medium)).numbers()
            }
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.5), radius: 2)
            .padding(5)
        }
    }
}

struct AlbumRow: View {
    let album: AlbumInfo

    var body: some View {
        HStack(spacing: 14) {
            Group {
                if let id = album.keyIds.first {
                    ItemThumb(item: PItem(id: id, w: 1, h: 1), side: 180)
                } else {
                    Rectangle().fill(PF.fill)
                }
            }
            .frame(width: 60, height: 60)
            .clipShape(RoundedRectangle(cornerRadius: PF.thumbRadius, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(album.title).font(.body)
                Text(album.countText).font(.subheadline).foregroundStyle(.secondary).numbers()
            }
            Spacer()
            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
        }
        .contentShape(Rectangle())
    }
}

// MARK: - 发布 tab (PostsBoard.swift)

struct PublishingBadge: View {
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var router: Router
    @ObservedObject private var machine = Machine.shared

    /// Records seen on their way since the mark appeared, for saying how they ended.
    @State private var watched: Set<String> = []
    @State private var outcome: Outcome?
    @State private var clearing: Task<Void, Never>?

    enum Outcome: Equatable {
        case done(Int)
        case attention(Int)
    }

    /// The states that mean it is on its way now.
    private static let going: Set<PubState> = [.uploading, .queued, .running]

    private var working: [(pid: UUID, post: UUID, record: PubRecord)] {
        store.activeRecords.filter { $0.record.platforms.values.contains { Self.going.contains($0.state) } }
    }

    private var unreachable: Bool { machine.status == .unreachable || machine.status == .invalid }

    var body: some View {
        let now = working
        let ids = Set(now.map(\.record.id))
        Group {
            if router.postsOpen > 0 {
                // A 发布稿 page says where its post stands itself; the mark would sit over its cards.
                EmptyView()
            } else if !now.isEmpty {
                mark(now.count > 1 ? "\(now.count) 条发布中" : "发布中", count: now.count, tint: unreachable ? .red : .secondary,
                     icon: unreachable ? "exclamationmark" : nil)
                    .onTapGesture { open(now) }
            } else if let outcome {
                switch outcome {
                case .done(let n):
                    mark(n > 1 ? "\(n) 条已发布" : "已发布", count: n, tint: PF.ok, icon: "checkmark")
                case .attention(let n):
                    mark(n > 1 ? "\(n) 条需处理" : "需处理", count: n, tint: .orange, icon: "exclamationmark")
                        // Where they are: the 发布 tab, each with its state.
                        .onTapGesture { self.outcome = nil; router.tab = .activity }
                }
            }
        }
        .animation(.snappy, value: ids)
        .animation(.snappy, value: outcome)
        .onChange(of: ids) { old, new in
            watched.formUnion(new)
            guard new.isEmpty, !watched.isEmpty else { return }
            settle()
        }
        .onAppear { watched.formUnion(ids) }
        // Found on opening the app: what failed while it was away, said here for a few seconds (not a toast).
        .onChange(of: router.publishNews) { _, n in
            guard n > 0 else { return }
            router.publishNews = 0
            show(.attention(n))
        }
    }

    /// How the ones that were on their way ended: needs the person if any failed, else done. Gone after a few seconds.
    private func settle() {
        var done = 0, attention = 0
        for p in store.allProjects {
            for d in p.drafts {
                for t in d.targets {
                    // Taken back on purpose is neither done nor to be dealt with.
                    for r in t.records where watched.contains(r.id) && !r.platforms.values.allSatisfy(\.takenBack) {
                        if r.failed { attention += 1 } else { done += 1 }
                    }
                }
            }
        }
        watched = []
        guard done + attention > 0 else { return }
        show(attention > 0 ? .attention(attention) : .done(done))
    }

    private func show(_ next: Outcome) {
        outcome = next
        clearing?.cancel()
        clearing = Task {
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { outcome = nil }
        }
    }

    private func open(_ now: [(pid: UUID, post: UUID, record: PubRecord)]) {
        if now.count == 1, let first = now.first, let p = store.project(first.pid), let post = p.post(first.post) {
            router.open(first.pid, post: post)
        } else {
            router.tab = .activity
        }
    }

    /// A round mark; a short word beside it only when it is how a publishing ended.
    private func mark(_ label: String, count: Int, tint: Color, icon: String?) -> some View {
        HStack(spacing: 6) {
            if let icon {
                Image(systemName: icon).font(.footnote.weight(.bold)).foregroundStyle(tint)
            } else {
                ProgressView().controlSize(.small)
            }
            if icon != nil, tint != .red {
                Text(label).font(.footnote.weight(.medium)).foregroundStyle(tint)
            } else if count > 1 {
                Text("\(count)").font(.footnote.weight(.semibold)).foregroundStyle(.secondary).numbers()
            }
        }
        .padding(.horizontal, 11)
        .frame(minWidth: 36, minHeight: 36)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color(.separator).opacity(0.5), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        .contentShape(Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityIdentifier("publishing-badge")
    }
}

// MARK: - 设置 tab

struct SettingsView: View {
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var toaster: Toaster
    @EnvironmentObject private var router: Router

    @State private var renaming: SavedMark?
    @State private var newName = ""
    @ObservedObject private var machine = Machine.shared
    @ObservedObject private var cloud = CloudSync.shared
    /// 跨设备项目, opened from its row or by a scanned invite (`Router.spaceInviteURL`).
    @State private var spaceOpen = false

    private var savedMarks: [SavedMark] { store.settings.savedMarks ?? [] }

    private static var onMac: Bool {
        #if targetEnvironment(macCatalyst)
        true
        #else
        false
        #endif
    }

    /// Under 发布机 while there is none, as the way chosen has it (it once said to choose iCloud 同步 on a Mac signed in to
    /// the official relay): 朋友圈 still goes by hand; a Mac 发布机 on the same Apple account comes by itself with iCloud 同步,
    /// which the other ways need chosen; the official relay's come as said in the list.
    private var publisherListNote: String {
        switch cloud.effective {
        case .official?:
            return "没有发布机时，朋友圈仍可存入相簿后手动发布。"
        case .icloud?:
            return "未配对时，朋友圈仍可存入相簿后手动发布。登着同一 Apple 账户的 Mac 发布机不用配对，会自动出现在这里。"
        default:
            return "未配对时，朋友圈仍可存入相簿后手动发布。登着同一 Apple 账户的 Mac 发布机不用配对：在下方「传送方式」选 iCloud 同步，它就会出现。"
        }
    }

    var body: some View {
        Form {
            Section {
                ForEach(machine.spots) { s in
                    NavigationLink { PublisherPage(id: s.id) } label: { PublisherSpotRow(spot: s) }
                        .accessibilityIdentifier("publisher-row")
                }
                if machine.spots.isEmpty {
                    // The official relay chosen: its 发布机 come by signing in on the Mac, not by pairing. On a Mac,
                    // its own comes too, as 「这台 Mac」, once 当发布机 below is on.
                    Text(cloud.effective == .official
                         ? (Self.onMac ? "打开下方「这台 Mac 当发布机」，或在其他 Mac 上用同一个 Apple 账户登录并打开，就会出现在这里。"
                                       : "在 Mac 的 OneFlow 里打开「当发布机」、用同一个 Apple 账户登录，就会出现在这里。")
                         : "配对后，发布稿由发布机用它登录的账号发出。")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("publisher-none")
                }
                Button {
                    router.pairing = PairStart()
                } label: {
                    Label("添加发布机", systemImage: "plus")
                }
                .accessibilityIdentifier("publisher-add")
            } header: {
                Text("发布机")
            } footer: {
                if machine.spots.isEmpty {
                    Text(publisherListNote)
                        .accessibilityIdentifier("publisher-list-note")
                }
            }
            Section {
                // How a post gets to a 发布机 when this phone is not on its Wi-Fi network: the same for every one. Also before
                // any is paired: a Mac 发布机 with no server pairs with nobody and is found only through iCloud; with an
                // official relay, signing in there is how the first one comes.
                NavigationLink { TransportPage() } label: {
                    LabeledContent {
                        TransportChosen()
                    } label: {
                        Label("传送方式", systemImage: "arrow.left.arrow.right")
                    }
                }
                .accessibilityIdentifier("settings-transport")
                if PublisherMode.offered {
                    NavigationLink { PublisherModeView() } label: { PublisherModeRow() }
                        .accessibilityIdentifier("settings-publisher-mode")
                }
                #if targetEnvironment(macCatalyst)
                // This Mac as the web 发布机 (its own browsers and the model; PubFlow/MacPublisher).
                NavigationLink { MacPublisherView() } label: { MacPublisherRow() }
                    .accessibilityIdentifier("settings-mac-publisher")
                #endif
                // This device publishing for itself, when the publish sheet asks for it (当场发).
                if OnDevicePublisher.offered {
                    NavigationLink { OnDeviceSetupView() } label: { Label("在本机发布", systemImage: "iphone.gen3.radiowaves.left.and.right") }
                        .accessibilityIdentifier("settings-on-device")
                }
                ModelSettingsLink()
                #if !targetEnvironment(macCatalyst)
                NavigationLink { PrivacyView() } label: { Label("隐私政策", systemImage: "hand.raised") }
                    .accessibilityIdentifier("settings-privacy")
                #endif
            }
            Section {
                Button { spaceOpen = true } label: { SpaceSettingsRow() }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("settings-space")
            }
            Section {
                LabeledContent("签名文字") {
                    TextField("你的名字", text: Binding(get: { store.settings.signature.text }, set: { store.settings.signature.text = $0 }))
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("signature-text")
                }
                ForEach(savedMarks) { m in
                    SavedMarkRow(mark: m)
                        .contextMenu {
                            Button("重命名", systemImage: "pencil") {
                                newName = m.name
                                renaming = m
                            }
                            Button("删除", systemImage: "trash", role: .destructive) {
                                let left = savedMarks.filter { $0.id != m.id }
                                store.settings.savedMarks = left.isEmpty ? nil : left
                            }
                        }
                }
                    .onDelete { offsets in
                        var left = savedMarks
                        left.remove(atOffsets: offsets)
                        store.settings.savedMarks = left.isEmpty ? nil : left
                    }
                MarkImportButton { saved in toaster.show("「\(saved.name)」已添加到我的水印") }
            } header: {
                Text("水印")
            }
            Section {
                Picker("图片画质", selection: Binding(get: { store.settings.quality }, set: { store.settings.publishQuality = $0 })) {
                    ForEach(PublishQuality.allCases) { Text($0.label).tag($0) }
                }
                .accessibilityIdentifier("publish-quality")
                Picker("视频画质", selection: Binding(get: { store.settings.sendQuality }, set: { store.settings.videoSendQuality = $0 })) {
                    ForEach(VideoSend.allCases) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("video-send-quality")
                Picker("音乐视频清晰度", selection: Binding(get: { store.settings.videoQuality }, set: { store.settings.videoResolution = $0 })) {
                    ForEach(VideoResolution.allCases) { Text($0.title).tag($0) }
                }
                .accessibilityIdentifier("video-quality")
                BrandToggle("发布时同时存入相簿", isOn: Binding(get: { store.settings.keepOutputs }, set: { store.settings.keepOutputs = $0 }))
            } header: {
                Text("出图")
            } footer: {
                Text("原画不压缩，其他档只压缩超过所选分辨率的视频。音乐视频单独设置。")
            }
            Section {
                MusicLibraryRow()
            } header: {
                Text("曲库")
            } footer: {
                Text("选择 iCloud 云盘中的「OneFlow/曲库」文件夹，新建音乐视频时从中随机配乐。")
            }
            Section {
                LabeledContent("版本", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
            }
        }
        .macListMargins(largeTitle: true, actions: false)
        .navigationTitle("设置")
        .tabTitle()
        // 发布机 opened from elsewhere: a pairing link, the demo route `publisher`.
        .navigationDestination(item: $router.publisherPage) { PublisherPage(id: $0) }
        .navigationDestination(isPresented: $spaceOpen) { SpaceSettingsView() }
        .onAppear { if router.spaceInviteURL != nil { spaceOpen = true } }
        .onChange(of: router.spaceInviteURL) { _, url in if url != nil { spaceOpen = true } }
        .task { await Machine.shared.refresh() }
        .alert("重命名", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("名字", text: $newName)
            Button("保存") {
                let n = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                if let m = renaming, !n.isEmpty {
                    store.settings.savedMarks = savedMarks.map { $0.id == m.id ? SavedMark(id: m.id, name: n, mark: $0.mark) : $0 }
                }
                renaming = nil
            }
            Button("取消", role: .cancel) { renaming = nil }
        }
    }
}

/// One 我的水印 in 设置: what it draws, its name and kind.
private struct SavedMarkRow: View {
    let mark: SavedMark
    @EnvironmentObject private var store: Store

    private var source: SignatureSource { mark.mark.source ?? store.settings.signature.source }

    var body: some View {
        HStack(spacing: 12) {
            preview
                .frame(width: 64, height: 36)
                .background(Color(hex: 0x1C1A18), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(mark.name)
                Text(kind).font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var preview: some View {
        if source.kind == .brand {
            Image(systemName: "camera").foregroundStyle(.white)
        } else {
            Image(uiImage: signatureImage).resizable().scaledToFit().padding(5)
        }
    }

    /// The signature it draws, in white (shown on dark); a word in its typeface while no name is typed, as the style
    /// page's tiles have it.
    private var signatureImage: UIImage {
        var sig = store.settings.signature.resolved(for: source)
        sig.white = true
        if Signature.blank(sig) { sig.text = "Signature" }
        return Signature.image(sig)
    }

    private var kind: String {
        switch source.kind {
        case .kit:
            let name = MarkKits.load(source.id)?.name ?? "水印套件"
            return name + " · " + (mark.mark.markUse ?? .quiet).label
        case .text: return "文字签名 · " + (SignatureStyle(rawValue: source.id) ?? .script).label
        case .image: return "图片"
        case .brand: return "相机品牌 · " + (BrandLayout(rawValue: source.id) ?? .logo).label
        }
    }
}
