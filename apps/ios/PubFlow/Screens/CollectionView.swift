import Photos
import PhotosUI
import SwiftUI

/// A collection is a theme: its photos, in their own order. The posts made from it live on the 发布稿 page (one line
/// here leads there). Picking platforms, photos per platform, styles and captions all happens in a post, not here.
struct CollectionView: View {
    let pid: UUID
    let cid: UUID
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var toaster: Toaster
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(\.dismiss) private var dismiss
    @AppStorage("macTile") private var tile: Double = 210
    @State private var saving = false
    /// The Mac's 导出到文件夹…: the photos waiting for the folder to be chosen.
    @State private var exportIDs: [String] = []
    @State private var exporting = false
    @State private var newPost = false
    @State private var adding = false
    @State private var viewing: ViewerStart?
    @State private var editing: EditTarget?
    @State private var stitching: StitchTarget?
    @State private var selecting = false
    @State private var selected: [String] = []
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmDelete = false
    @State private var made: [UUID] = []
    @State private var ready = false
    /// 旗标, 星级 and 高星在前 over the grid.
    @State private var culling = Culling()
    /// How the grid is scrolled: the 旗标/星级 row steps aside going down.
    @State private var scroll = GridScroll()
    /// The photo the arrow keys move on the Mac (`GridKeys`), and which photos are on screen.
    @State private var cursor: String?
    /// Where a ⇧-click run starts (the last photo clicked in 选择), Mac.
    @State private var anchor: String?
    @State private var seen = GridSeen()
    @ObservedObject private var space = SpaceSync.shared

    var body: some View {
        if let p = store.project(pid), let c = p.collection(cid) {
            content(p, c)
        } else {
            Color.clear
        }
    }

    private func content(_ p: Project, _ c: PCollection) -> some View {
        let posts = p.posts(of: cid)
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if !posts.isEmpty {
                    PostsLink(pid: pid, cid: cid, drafts: p.drafts(of: cid))
                        .padding(.horizontal, 12)
                }
                if c.ids.isEmpty {
                    ContentUnavailableView {
                        Label("还没有照片", systemImage: "photo.on.rectangle")
                    } actions: {
                        Button("添加照片") { adding = true }.glassProminentButton()
                    }
                    .padding(.top, 60)
                } else {
                    grid(p, c)
                }
            }
            .padding(.top, 6)
            .padding(.bottom, 20)
        }
        .quietChrome($scroll, enabled: !selecting)
        .gridKeys(ids: culling.apply(p.photos(c.ids)).map(\.id), cursor: $cursor, tile: tile, spacing: 3, seen: seen,
                  enabled: keysOn,
                  selecting: selecting, open: { id in open(id, p, c) }, pick: { id in toggle(id) },
                  escape: { selecting = false; selected = [] },
                  marked: { marked },
                  stars: { ids, n in store.setStars(n, for: ids, in: pid) },
                  flag: { ids in store.setFlag(!ids.allSatisfy { p.item($0)?.isFlagged == true }, for: ids, in: pid) })
        .macKeys(editKeys(p, c))
        #if targetEnvironment(macCatalyst)
        .background { MenuSelectAll(active: keysOn && !c.ids.isEmpty) { selectAll(p, c) } }
        #endif
        // An inset, not a bar: the top bar's blur stays the height of the bar, and the chips float over the photos.
        .safeAreaInset(edge: .top, spacing: 0) {
            if !c.ids.isEmpty {
                let all = p.photos(c.ids)
                CullingBar(culling: $culling, shown: culling.apply(all).count, total: all.count).awayWhileScrolling(scroll.away)
            }
        }
        .background {
            Color.clear.folderChooser(isPresented: $exporting) { folder in save(exportIDs, p, c, folder: folder) }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if p.isRemote { RemoteTransferBar() }
        }
        // 文件 → 导出到文件夹… (⇧⌘E), when this collection is in front: the picked photos, else the highlighted one.
        .onChange(of: router.menuAsk) { _, ask in
            guard ask?.what == .export, keysOn, router.tab == .projects, router.path.last == .collection(pid, cid) else { return }
            if marked.isEmpty { toaster.show("请先选择要导出的照片") } else { save(marked, p, c) }
        }
        #if targetEnvironment(macCatalyst)
        .navigationTitle(c.name + " · " + (selecting ? "已选 \(selected.count) 张" : collectionStatus(c, posts: posts)))
        .onChange(of: c.ids) { _, ids in
            let remaining = Set(ids)
            if let cursor, !remaining.contains(cursor) { self.cursor = nil }
            if let anchor, !remaining.contains(anchor) { self.anchor = nil }
            if selecting {
                selected.removeAll { !remaining.contains($0) }
                if selected.isEmpty { selecting = false }
            }
        }
        #else
        .navigationTitle(c.name)
        .navigationSubtitle(selecting ? "已选 \(selected.count) 张" : collectionStatus(c, posts: posts))
        #endif
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(selecting)
        .toolbar(.hidden, for: .tabBar)
        #if targetEnvironment(macCatalyst)
        .toolbar { ToolbarItem(placement: .topBarTrailing) { TileSlider(tile: $tile) } }
        #endif
        .gridSizeKeys($tile, enabled: keysOn)
        .toolbar {
            if selecting {
                // The photos showing (filtered to 旗标 or 星级, 高星在前 when on), in that order.
                ToolbarItem(placement: .topBarLeading) {
                    let shown = culling.apply(p.photos(c.ids)).map(\.id)
                    if !selected.isEmpty && Set(selected) == Set(shown) {
                        Button("全不选") { selected = [] }
                    } else {
                        Button("全选") { selected = shown }.disabled(shown.isEmpty)
                    }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    // 旗标 and 星级 for all of them, and 存入相簿, up here: the bottom bar is full.
                    MarkMenu(items: p.photos(selected),
                             onFlag: { on in store.setFlag(on, for: selected, in: pid) },
                             onStars: { n in store.setStars(n, for: selected, in: pid) })
                    Button(Dev.isMac ? "导出到文件夹…" : "存入相簿", systemImage: saving ? "hourglass" : "square.and.arrow.down") { save(selected, p, c) }
                        .disabled(selected.isEmpty || saving)
                        .accessibilityIdentifier("saveSelected")
                }
                ToolbarGap(.fixed, placement: .topBarTrailing)
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { selecting = false; selected = [] }
                }
            } else {
                // As in Photos: ⋯ first, 选择 on its own at the end.
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("添加照片", systemImage: "plus") { adding = true }
                            .accessibilityIdentifier("collection-add-photos")
                        let edited = c.ids.compactMap { p.item($0) }.filter(\.isEdited).count
                        // The Mac: all of them, edited ones as JPEGs and the rest as their originals.
                        Button(Dev.isMac ? "导出全部 \(c.ids.count) 张到文件夹…" : p.isRemote ? "存入相簿（\(c.ids.count) 张）" : "存入相簿（已编辑 \(edited) 张）", systemImage: "square.and.arrow.down") { save(c.ids, p, c) }
                        .disabled((Dev.isMac ? c.ids.isEmpty : edited == 0 && !p.isRemote) || saving)
                        Button("重命名", systemImage: "pencil") { newName = c.name; renaming = true }
                        Divider()
                        Button("删除合集", systemImage: "trash", role: .destructive) { confirmDelete = true }
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .accessibilityIdentifier("collection-more")
                }
                ToolbarGap(.fixed, placement: .topBarTrailing)
                ToolbarItem(placement: .topBarTrailing) {
                    Button("选择") { selecting = true }.disabled(c.ids.isEmpty)
                }
            }
            if selecting {
                // Words, not icons: a toolbar shows a Label as its icon alone, and these two look alike.
                ToolbarItem(placement: .bottomBar) {
                    #if targetEnvironment(macCatalyst)
                    Button("移出合集") { gridEdits.remove(selected, from: cid) }
                        .disabled(selected.isEmpty || (p.isRemote && !space.originStatus(for: p).canMutate))
                        .accessibilityIdentifier("collection-remove")
                    #else
                    Button("移出合集", role: .destructive) {
                        store.remove(selected, from: cid, in: pid)
                        toaster.show("已移出 \(selected.count) 张，照片仍在项目中")
                        selected = []
                    }
                    .disabled(selected.isEmpty)
                    .accessibilityIdentifier("collection-remove")
                    #endif
                }
                ToolbarItem(placement: .bottomBar) {
                    // 2 to 4 of them as one picture, put in this collection where the first of them is.
                    let why = StitchTarget.problem(count: selected.count)
                    Button("拼图") {
                        if let why { toaster.show(why); return }
                        let ids = selected
                        selecting = false
                        selected = []
                        stitching = StitchTarget(ids: ids)
                    }
                    .foregroundStyle(why == nil ? Color.primary : Color.secondary)
                    .accessibilityIdentifier("collection-stitch")
                }
                ToolbarGap(.flexible, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        newPost = true
                    } label: {
                        Text(selected.isEmpty ? "创建发布稿" : "创建发布稿（\(selected.count)）")
                            .fixedSize(horizontal: Dev.isMac, vertical: false)
                    }
                    .glassProminentButton()
                    .disabled(selected.isEmpty)
                    .accessibilityIdentifier("postFromSelection")
                }
            } else {
                ToolbarGap(.flexible, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    // It makes drafts, one per platform; they go out from there.
                    Button { newPost = true } label: {
                        #if targetEnvironment(macCatalyst)
                        Text("\(Image(systemName: "plus")) 新建发布稿")
                            .padding(.horizontal, 6)
                            .fixedSize()
                            .accessibilityLabel("新建发布稿")
                        #else
                        HStack(spacing: 5) {
                            Image(systemName: "plus")
                            Text("新建发布稿")
                        }
                        .padding(.horizontal, 6)
                        #endif
                    }
                    .glassProminentButton()
                    .disabled(c.ids.isEmpty)
                    .accessibilityIdentifier("openNewPost")
                }
            }
        }
        .sheet(isPresented: $newPost, onDismiss: {
            if selecting { selecting = false; selected = [] }
            // One new post: open it. Several: this collection's 发布稿, by platform.
            if made.count == 1, let id = made.first { router.path.append(.post(pid, id)) }
            else if made.count > 1 { router.path.append(.posts(pid, cid)) }
            made = []
        }) {
            NewPostSheet(pid: pid, cid: cid, only: selecting ? selected : [], onMade: { made = $0 })
            .appEnv()
        }
        .sheet(isPresented: $adding) { AddPhotosSheet(pid: pid, cid: cid)
            .appEnv()
        }
        .fullScreenCover(item: $viewing) { v in ViewerView(pid: pid, ids: v.ids, start: v.index, collection: c, onShow: { cursor = $0 })
            .appEnv()
        }
        .fullScreenCover(item: $editing) { e in EditView(pid: pid, id: e.id, tab: .adjust)
            .appEnv()
        }
        .fullScreenCover(item: $stitching) { s in StitchView(pid: pid, ids: s.ids, from: cid)
            .appEnv()
        }
        .alert("重命名", isPresented: $renaming) {
            TextField("合集名", text: $newName)
            Button("保存") {
                let n = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !n.isEmpty { store.updateColl(pid, cid) { $0.name = n } }
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("删除「\(c.name)」？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除合集", role: .destructive) {
                dismiss()
                store.deleteCollection(pid, cid)
                toaster.show("已删除合集，照片仍在项目中")
            }
        } message: {
            Text(posts.isEmpty ? "照片仍保留在项目中。" : "其 \(posts.count) 条发布稿也将删除，已发布的内容不受影响。")
        }
        .task {
            if !ready {
                ready = true
                #if DEBUG
                if DemoSeed.is("newpost") { newPost = true }
                #endif
            }
        }
    }

    /// 存入相簿: the photos with their own edits (crop, colour), in collection order. Untouched ones are in the
    /// library already. Frames and watermarks come from a post (its ⋯ → 存入相簿).
    /// On the Mac (导出到文件夹…) the folder is chosen first, then the same pictures go there as files.
    private func save(_ ids: [String], _ p: Project, _ c: PCollection, folder: URL? = nil) {
        let wanted = Set(ids)
        let picked = c.ids.compactMap { id in wanted.contains(id) ? p.item(id) : nil }
        guard !picked.isEmpty, !saving else { return }
        let edited = picked.filter(\.isEdited).count
        if Dev.isMac, folder == nil {
            exportIDs = ids
            exporting = true
            return
        }
        guard edited > 0 || folder != nil || p.isRemote else {
            toaster.show("所选照片均未编辑，原图已在系统相册中")
            return
        }
        saving = true
        toaster.show(folder == nil ? "正在存入 \(edited) 张…" : "正在导出 \(picked.count) 张…")
        Task {
            let out = await AlbumSaver.save(picked, styles: nil, store: store, library: library, folder: folder, project: p)
            saving = false
            if selecting { selecting = false; selected = [] }
            toaster.show(folder.map { AlbumSaver.message(out, folder: $0) } ?? AlbumSaver.message(out))
        }
    }

    /// The grid's keys wait while anything is open over it (the viewer, the editor: their ⌘= ⌘0 and E are their own).
    private var keysOn: Bool {
        viewing == nil && editing == nil && stitching == nil && !newPost && !adding && !renaming && !confirmDelete
    }

    /// What 0–5, P and the edit keys act on: the picked photos in 选择, else the highlighted one.
    private var marked: [String] {
        selecting && !selected.isEmpty ? selected : cursor.map { [$0] } ?? []
    }

    private var gridEdits: GridEdits { GridEdits(pid: pid, store: store, library: library, toaster: toaster) }

    private func selectAll(_ p: Project, _ c: PCollection) {
        withAnimation {
            selecting = true
            selected = culling.apply(p.photos(c.ids)).map(\.id)
        }
    }

    /// The same edit keys as the project's grid (Mac, design §五): ⌘A, E, ⌘E 自动, ⌘R, ⇧⌘C / ⇧⌘V.
    private func editKeys(_ p: Project, _ c: PCollection) -> [MacKey] {
        let on = keysOn
        let ids = marked
        return [
            MacKey(title: "全选", key: "a", modifiers: .command, enabled: on && !c.ids.isEmpty) { selectAll(p, c) },
            MacKey(title: "编辑照片", key: "e", enabled: on && ids.count == 1) { editing = EditTarget(id: ids[0]) },
            MacKey(title: "自动调整", key: "e", modifiers: .command, enabled: on && !ids.isEmpty) { gridEdits.auto(ids) },
            MacKey(title: "向左旋转 90°", key: "r", modifiers: .command, enabled: on && !ids.isEmpty) { gridEdits.rotate(ids) },
            MacKey(title: "拷贝调整", key: "c", modifiers: [.command, .shift], enabled: on && gridEdits.canCopy(ids)) { gridEdits.copy(ids) },
            MacKey(title: "粘贴调整", key: "v", modifiers: [.command, .shift], enabled: on && !ids.isEmpty) { gridEdits.paste(ids) },
        ]
    }

    /// A click: ⌘ adds the photo to the picked ones (starting 选择), ⇧ the run from the last one clicked (Mac); a plain
    /// click picks in 选择, else opens the viewer.
    private func tap(_ id: String, at i: Int, ids: [String], mods: UIKeyModifierFlags) {
        if mods.contains(.shift), let from = anchor ?? cursor, let a = ids.firstIndex(of: from) {
            if !selecting {
                selected = []
                withAnimation { selecting = true }
            }
            for x in ids[min(a, i)...max(a, i)] where !selected.contains(x) { selected.append(x) }
            cursor = id
            return
        }
        if mods.contains(.command) {
            if !selecting {
                selected = []
                withAnimation { selecting = true }
            }
            toggle(id)
            anchor = id
            cursor = id
            return
        }
        if selecting {
            toggle(id)
            anchor = id
        } else {
            cursor = id
            viewing = ViewerStart(ids: ids, index: i)
        }
    }

    private func toggle(_ id: String) {
        if let k = selected.firstIndex(of: id) { selected.remove(at: k) } else { selected.append(id) }
    }

    /// Space or Return on the highlighted photo: the viewer, over the photos as the grid shows them.
    private func open(_ id: String, _ p: Project, _ c: PCollection) {
        let ids = culling.apply(p.photos(c.ids)).map(\.id)
        guard let i = ids.firstIndex(of: id) else { return }
        cursor = id
        viewing = ViewerStart(ids: ids, index: i)
    }

    @ViewBuilder
    private func grid(_ p: Project, _ c: PCollection) -> some View {
        let shown = culling.apply(p.photos(c.ids))
        let ids = shown.map(\.id)
        if shown.isEmpty {
            ContentUnavailableView {
                Label(culling.flagged ? "没有标旗的照片" : "没有符合星级的照片", systemImage: culling.flagged ? "flag" : "star")
            } actions: {
                Button("清除筛选") { culling.flagged = false; culling.minStars = 0 }
            }
            .padding(.top, 40)
        } else {
            let selectedSet = selecting ? Set(selected) : Set<String>()
            LazyVGrid(columns: PFGrid.columns(phone: 3, spacing: 3, tile: tile), spacing: 3) {
                ForEach(Array(shown.enumerated()), id: \.element.id) { i, it in
                    cell(it, at: i, ids: ids, isSelected: selectedSet.contains(it.id), c)
                        .swipePickCell(i)
                }
            }
            .swipePick(selecting ? SwipePick(count: ids.count, id: { ids[$0] }, picked: selected, set: { selected = $0 }) : nil)
        }
    }

    private func cell(_ it: PItem, at i: Int, ids: [String], isSelected on: Bool, _ c: PCollection) -> some View {
        let id = it.id
        // The photo itself, crop and colour included, in a square like Photos' grid.
        return ItemThumb(item: it, side: 360)
            .aspectRatio(1, contentMode: .fit)
            .overlay(alignment: .topLeading) { MarkBadge(item: it).padding(4) }
            .overlay(alignment: .topTrailing) {
                if it.isEdited && !selecting { EditedBadge() }
            }
            .overlay(alignment: .bottomLeading) { if LivePhoto.shows(it, library: library) { LiveGlyph(mark: .photo) } }
            .overlay(alignment: .bottomTrailing) {
                if selecting {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, on ? Color.accentColor : Color.black.opacity(0.2))
                        .shadow(color: .black.opacity(0.3), radius: 1)
                        .padding(5)
                }
            }
            .opacity(selecting && !on ? 0.75 : 1)
            .contentShape(Rectangle())
            .modifier(MacCellAccessibility(selected: on))
            .macTap { mods in tap(id, at: i, ids: ids, mods: mods) }
            .gridCell(id, cursor: cursor, seen: seen)
            // Dragging reorders the collection itself, so only while it shows in its own order.
            .modifier(Reorder(id: id, item: it, enabled: culling == Culling()) { s in
                guard s != id, c.ids.contains(s) else { return false }
                withAnimation(.smooth) { store.move(s, onto: id, in: cid, pid: pid) }
                return true
            })
            .contextMenu { cellMenu(it, c) }
            .accessibilityValue(LivePhoto.shows(it, library: library) ? "实况" : "")
            .accessibilityIdentifier("cell-\(i)")
    }

    @ViewBuilder
    private func cellMenu(_ it: PItem, _ c: PCollection) -> some View {
        let id = it.id
        #if targetEnvironment(macCatalyst)
        // As the project's grid: on the picked photos when the one clicked is among them, else on it.
        let ids = selecting && selected.contains(id) ? selected : [id]
        let items = store.project(pid)?.photos(ids) ?? [it]
        MacEditMenuItems(ids: ids, edits: gridEdits) { editing = EditTarget(id: $0) }
        Divider()
        if let p = store.project(pid) {
            Button(ids.count > 1 ? "导出 \(ids.count) 张到文件夹…" : "导出到文件夹…", systemImage: "square.and.arrow.up") { save(ids, p, c) }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(saving)
        }
        Menu {
            MarkMenuItems(items: items,
                          onFlag: { v in store.setFlag(v, for: ids, in: pid) },
                          onStars: { n in store.setStars(n, for: ids, in: pid) })
        } label: {
            Label("旗标和星级", systemImage: "star")
        }
        if ids.count == 1 && c.ids.first != id {
            Button("设为封面", systemImage: "photo") { store.makeCover(id, in: cid, pid: pid) }
        }
        Divider()
        if !selecting {
            Button("选择", systemImage: "checkmark.circle") {
                withAnimation {
                    selecting = true
                    if !selected.contains(id) { selected.append(id) }
                }
            }
        }
        Button("复原编辑", systemImage: "arrow.uturn.backward", role: .destructive) { gridEdits.reset(ids) }
            .disabled(!items.contains(where: \.isEdited))
        Button(ids.count == 1 ? "移出合集" : "移出合集（\(ids.count) 张）", systemImage: "minus.circle") {
            gridEdits.remove(ids, from: cid)
        }
        .disabled(store.project(pid).map { $0.isRemote && !space.originStatus(for: $0).canMutate } ?? true)
        #else
        if c.ids.first != id {
            Button("设为封面", systemImage: "photo") { store.makeCover(id, in: cid, pid: pid) }
        }
        MarkMenuItems(items: [it],
                      onFlag: { v in store.setFlag(v, for: [id], in: pid) },
                      onStars: { n in store.setStars(n, for: [id], in: pid) })
        Button("编辑", systemImage: "slider.horizontal.3") { editing = EditTarget(id: id) }
        Button("移出合集", systemImage: "minus.circle", role: .destructive) {
            store.remove([id], from: cid, in: pid)
        }
        #endif
    }
}

/// On the Mac a cell reads as 「照片」, a button, selected when picked (what the editor check finds it by); iPhone and
/// iPad keep theirs.
private struct MacCellAccessibility: ViewModifier {
    let selected: Bool
    func body(content: Content) -> some View {
        #if targetEnvironment(macCatalyst)
        content
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("照片")
            .accessibilityAddTraits(.isButton)
            .accessibilityAddTraits(selected ? .isSelected : [])
        #else
        content
        #endif
    }
}

/// Drag a photo onto another to move it there; off while the grid is filtered or sorted by stars.
private struct Reorder: ViewModifier {
    let id: String
    let item: PItem
    let enabled: Bool
    let onDrop: (String) -> Bool
    @EnvironmentObject private var library: PhotoLibrary

    func body(content: Content) -> some View {
        if enabled {
            content
                .draggable(id) { DragThumb(item: item, library: library) }
                .dropDestination(for: String.self) { dropped, _ in
                    guard let s = dropped.first else { return false }
                    return onDrop(s)
                }
        } else {
            content
        }
    }
}

// MARK: - posts link

/// One line into the 发布稿 page of a project (or of one collection): how many 发布稿, and where they stand.
struct PostsLink: View {
    let pid: UUID
    /// One collection's 发布稿; nil: all of the project's.
    let cid: UUID?
    let drafts: [Draft]

    var body: some View {
        NavigationLink(value: Route.posts(pid, cid)) {
            HStack(spacing: 8) {
                Image(systemName: "paperplane").foregroundStyle(.secondary)
                Text("发布稿 \(drafts.count) 条").foregroundStyle(.primary)
                Text(summary).foregroundStyle(.secondary).lineLimit(1)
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
        .accessibilityIdentifier("posts-link")
    }

    /// "草稿 3 · 发布中 1 · 已发布 2", by where each 发布稿 stands (`Draft.standing`: one with a platform still to go
    /// is a draft).
    private var summary: String {
        let going = drafts.filter { $0.standing() == 0 }.count
        let open = drafts.filter { [1, 2].contains($0.standing()) }.count
        let sent = drafts.filter { $0.standing() == 3 }.count
        return [open > 0 ? "草稿 \(open)" : nil, going > 0 ? "发布中 \(going)" : nil, sent > 0 ? "已发布 \(sent)" : nil]
            .compactMap { $0 }.joined(separator: " · ")
    }
}

/// The project's photos to put in a collection, and 从手机相册选 for one that is only on the phone so far (it goes
/// into the project too).
struct AddPhotosSheet: View {
    let pid: UUID
    let cid: UUID
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var toaster: Toaster
    @EnvironmentObject private var router: Router
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(\.dismiss) private var dismiss
    @State private var picked: [String] = []
    @State private var choosing = false
    @State private var choosingFiles = false
    @State private var choosingFolder = false
    @State private var fromPhone: [PhotosPickerItem] = []

    var body: some View {
        let p = store.project(pid)
        let c = p?.collection(cid)
        let used = Set(p?.collections.flatMap(\.ids) ?? [])
        let all = p?.items ?? []
        let items = all.filter { !used.contains($0.id) } + all.filter { used.contains($0.id) }
        let insideSet = Set(c?.ids ?? [])
        let pickedSet = Set(picked)
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: 4), spacing: 2) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, it in
                        let inside = insideSet.contains(it.id)
                        let on = pickedSet.contains(it.id)
                        ItemThumb(item: it, side: 260)
                            .aspectRatio(1, contentMode: .fit)
                            .overlay {
                                if inside { Color.black.opacity(0.5) }
                            }
                            .overlay(alignment: .bottomTrailing) {
                                Image(systemName: inside ? "checkmark.circle" : (on ? "checkmark.circle.fill" : "circle"))
                                    .font(.title3)
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, on ? Color.accentColor : Color.black.opacity(0.15))
                                    .padding(5)
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                guard !inside else { return }
                                if let i = picked.firstIndex(of: it.id) { picked.remove(at: i) } else { picked.append(it.id) }
                            }
                            .swipePickCell(i)
                    }
                }
                .swipePick(SwipePick(count: items.count, id: { items[$0].id }, picked: picked, set: { picked = $0 },
                                     skips: { insideSet.contains(items[$0].id) }))
            }
            // Room under the last row for the button floating at the bottom.
            .contentMargins(.bottom, 16, for: .scrollContent)
            .navigationTitle("添加照片")
            .navigationSubtitle(picked.isEmpty ? "" : "已选 \(picked.count) 张")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(picked.isEmpty ? "加入" : "加入 \(picked.count) 张") {
                        let n = store.add(picked, to: cid, in: pid).count
                        dismiss()
                        if n > 0 { toaster.show("已添加 \(n) 张") }
                    }
                    .disabled(picked.isEmpty)
                }
                ToolbarItem(placement: .bottomBar) {
                    // Words, not an icon: a toolbar shows a Label as its icon alone.
                    #if targetEnvironment(macCatalyst)
                    Button("选择照片或视频…") { choosingFiles = true }
                        .accessibilityIdentifier("collection-add-from-phone")
                    Button("选择文件夹…") { choosingFolder = true }
                    #else
                    Button("从系统相册选择") { Task { await openPhone() } }
                        .accessibilityIdentifier("collection-add-from-phone")
                    #endif
                }
            }
        }
        // A second panel on a view of its own: two file panels on one view, only one answers.
        .background {
            Color.clear.mediaImporter(isPresented: $choosingFiles) { urls in
                dismiss()
                FileImport.add(urls, to: FileImport.Target(pid: pid, cid: cid), store: store, router: router, toaster: toaster)
            }
        }
        .folderImporter(isPresented: $choosingFolder) { urls in
            dismiss()
            FileImport.add(urls, to: FileImport.Target(pid: pid, cid: cid), store: store, router: router, toaster: toaster)
        }
        .photosPicker(isPresented: $choosing, selection: $fromPhone, maxSelectionCount: nil,
                      selectionBehavior: .default, matching: .images, preferredItemEncoding: .current, photoLibrary: .shared())
        .onChange(of: fromPhone) { _, list in
            guard !list.isEmpty else { return }
            addFromPhone(list)
            fromPhone = []
        }
    }

    private func openPhone() async {
        if !library.canRead { await library.requestAccess() }
        guard library.canRead else {
            toaster.show("请先在设置中允许 OneFlow 访问照片")
            return
        }
        choosing = true
    }

    /// Photos picked from the phone go into the project (if new to it) and into this collection, at the end.
    private func addFromPhone(_ list: [PhotosPickerItem]) {
        let ids = list.compactMap(\.itemIdentifier)
        let found = library.assets(ids)
        let assets = ids.compactMap { found[$0] }
        let newToProject = store.addPhotos(assets, to: pid).count
        let n = store.add(assets.map(\.localIdentifier), to: cid, in: pid).count
        let unreadable = list.count - assets.count
        dismiss()
        var parts: [String] = []
        if n > 0 {
            parts.append("已添加 \(n) 张" + (newToProject > 0 ? "，新照片已加入项目" : ""))
        } else if !assets.isEmpty {
            parts.append("所选照片已在合集中")
        }
        if unreadable > 0 { parts.append("\(unreadable) 张无法读取：请在设置中允许 OneFlow 访问全部照片") }
        if !parts.isEmpty { toaster.show(parts.joined(separator: "；")) }
    }
}
