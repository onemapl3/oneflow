import AVKit
import Photos
import SwiftUI
import UniformTypeIdentifiers

// MARK: - viewer

/// Full-screen photos, like the Photos app, and moved the same way: drag a photo down and it follows the finger,
/// shrinks and lets the page behind show through; let go and the viewer closes (a short drag springs back). Drag it up
/// and the details come up under it with the finger; drag down, on the photo or on the details from their top, to put
/// them away (a tap on the photo too). Sideways turns the page: the row of photos follows the finger and settles on the
/// next one in the direction it went (`pager`). A pinch or a double tap zooms the photo (`ViewerZoom.swift`).
/// Another device's photo is looked at the same way: its thumbnail fills the page at once and the whole picture
/// replaces it in place when it is in; while it is on its way, a small spinner in the top corner, no words, no bar.
/// Nothing is written under the photo, and the bottom bar has no horizontal row for a page swipe to catch:
/// 合集 is a menu that puts the photo in or takes it out of a collection.
/// Opened from a collection (`collection` set), each photo shows in the collection's look, frame and signature included,
/// the way its grid shows it. The original is the Photos asset before all PubFlow edits.
struct ViewerView: View {
    let pid: UUID
    let ids: [String]
    private let collectionID: UUID?
    @State private var index: Int
    /// The page the row of photos rests on (the scroll view's); `index` follows it, and the Mac's ← → move it.
    @State private var shownPage: Int?
    /// Which photos are still coming in full: watched only by the corner spinner, so a picture arriving does not draw
    /// the pages again.
    @State private var waits = ViewerWaits()
    /// Which way the last swipe went (+ forward), so the photos that way are read ahead first.
    @State private var lastStep = 1
    /// Where the row stood when it began to move (a plain box: setting it draws nothing).
    @State private var rowStart = RowStart()
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var toaster: Toaster
    @EnvironmentObject private var router: Router
    @Environment(\.dismiss) private var dismiss
    @State private var naming = false
    @State private var newName = ""
    @State private var saving = false
    /// The Mac's 导出到文件夹…: the folder is chosen first.
    @State private var exporting = false
    @State private var editing: EditTarget?
    /// 用这个视频发: the video a 发布稿 is being made of, and what was made (opened once the viewer is closed).
    @State private var posting: EditTarget?
    @State private var made: [UUID] = []
    @State private var chrome = true
    /// How much of the details panel shows, in points; it follows the finger and settles at 0 or the full height.
    @State private var reveal: CGFloat = 0
    @State private var revealAtStart: CGFloat = 0
    /// Where a downward drag has taken the photo.
    @State private var pull: CGSize = .zero
    @State private var mode = DragMode.none
    @State private var closing = false
    /// The zoom of the photo on screen (`ViewerZoom.swift`): a pinch or a double tap, the same on every device.
    @StateObject private var zoom = ViewerZoom()
    /// Told the photo on screen as it changes, so the grid comes back to it (Mac).
    private let onShow: ((String) -> Void)?
    /// Another device's project (跨设备项目): 下载原片 of the photo shown (the Mac: to a folder chosen first), and looked at
    /// only while that device cannot be reached. What the viewer needs of `SpaceSync`, kept apart: the device list it
    /// refreshes every few seconds would otherwise draw the whole viewer again, mid-swipe too.
    @State private var gate = RemoteGate()
    @State private var downloading = false
    @State private var choosingDownloadFolder = false
    /// The details panel's height, as a share of the screen; the photo shrinks into the space above it.
    private let infoShare: CGFloat = 0.5

    /// What a drag on the photo does, fixed by its first direction; `left`: two fingers pinch the photo, so the drag is
    /// the zoom's until it ends.
    private enum DragMode { case none, page, close, info, left }

    init(pid: UUID, ids: [String], start: Int, collection: PCollection? = nil, onShow: ((String) -> Void)? = nil) {
        self.pid = pid
        self.ids = ids
        self.collectionID = collection?.id
        self.onShow = onShow
        let first = min(max(start, 0), max(ids.count - 1, 0))
        _index = State(initialValue: first)
        _shownPage = State(initialValue: first)
    }

    private var collection: PCollection? { store.project(pid)?.collection(collectionID) }
    private var currentIsVideo: Bool { current.flatMap { store.project(pid)?.item($0) }?.isVideo == true }
    private var current: String? { ids.indices.contains(index) ? ids[index] : nil }
    private var showsInfo: Bool { reveal > 1 }
    private var isRemote: Bool { store.project(pid)?.isRemote == true }
    /// Why another device's project cannot be changed now; nil when it can (and for this device's projects).
    private var remoteBlock: String? { gate.block }

    /// Another device's project: whether it can be changed and its originals fetched now (always, for this device's).
    struct RemoteGate: Equatable {
        var block: String?
        var canFetch = true
    }

    /// Reads the gate again, and changes it (drawing the viewer again) only when it has changed.
    private func refreshGate() {
        var g = RemoteGate()
        if let p = store.project(pid), p.isRemote {
            let s = SpaceSync.shared.originStatus(for: p)
            g = RemoteGate(block: s.blockReason, canFetch: s.canFetchMedia)
        }
        if g != gate { gate = g }
    }

    var body: some View {
        let p = store.project(pid)
        GeometryReader { g in
            let screen = g.size.height
            let panel = (screen * infoShare).rounded()
            // 0 … 1 as the photo is pulled down; the background clears and the photo shrinks with it.
            let down = closing ? 1 : min(max(pull.height, 0) / 420, 1)
            ZStack(alignment: .top) {
                Color.black.opacity(1 - down).ignoresSafeArea()
                VStack(spacing: 0) {
                    pager(p)
                        .padding(.top, showsInfo ? g.safeAreaInsets.top : 0)
                        .scaleEffect(1 - down * 0.4)
                        .offset(pull)
                        // Zoomed in, a drag moves round the photo instead.
                        .simultaneousGesture(drag(panel: panel), including: zoom.zoomed ? .subviews : .all)
                    PhotoInfoPanel(pid: pid, id: current, look: nil, pull: Dev.isMac ? nil : panelPull(panel: panel))
                        .frame(height: panel, alignment: .top)
                        .frame(height: reveal, alignment: .top)
                        .clipped()
                        .opacity(showsInfo ? 1 : 0)
                        .accessibilityHidden(!showsInfo)
                }
            }
            .ignoresSafeArea()
        }
        .ignoresSafeArea()
        .overlay(alignment: .top) {
            if chrome, mode != .close, !closing {
                ZStack {
                    Text("\(index + 1) / \(ids.count)")
                        .font(.subheadline.weight(.medium)).numbers()
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .glassBackground(in: .capsule)
                        .accessibilityIdentifier("viewer-counter")
                    HStack {
                        Button("关闭", systemImage: "xmark") { dismiss() }
                            .labelStyle(.iconOnly)
                            .glassButton()
                            .buttonBorderShape(.circle)
                            .controlSize(.large)
                        Spacer()
                        ViewerWaitIcon(waits: waits, id: current)
                            .padding(.trailing, currentIsVideo ? 8 : 4)
                        // Frames and watermarks are a post's; here the photo itself is adjusted. A video is already cut.
                        if !currentIsVideo {
                            #if targetEnvironment(macCatalyst)
                            // On the Mac a word, not just an icon, and the keys say themselves on hover (design 01).
                            Button { edit() } label: {
                                Label("编辑", systemImage: "slider.horizontal.3")
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 4)
                            }
                            .glassButton()
                            .controlSize(.large)
                            .help("编辑  E 或 ↩")
                            .disabled(remoteBlock != nil)
                            .accessibilityIdentifier("viewer-adjust")
                            #else
                            Button("编辑", systemImage: "slider.horizontal.3") {
                                if let id = current { editing = EditTarget(id: id) }
                            }
                            .labelStyle(.iconOnly)
                            .glassButton()
                            .buttonBorderShape(.circle)
                            .controlSize(.large)
                            .disabled(remoteBlock != nil)
                            .accessibilityIdentifier("viewer-adjust")
                            #endif
                        }
                    }
                }
                .padding(.horizontal, 16)
                .transition(.opacity)
            }
        }
        .overlay(alignment: .bottom) {
            if chrome, !showsInfo, mode != .close, !closing, let p, let id = current, p.item(id)?.isVideo == true {
                VStack(spacing: 10) {
                    if p.isRemote { RemoteTransferBar(padded: false) }
                    if let why = remoteBlock { remoteBlockLine(why) }
                    HStack(spacing: 10) {
                        if p.isRemote { downloadButton(p) }
                        // A video goes out as it is, in a 发布稿 of its own.
                        Button {
                            posting = EditTarget(id: id)
                        } label: {
                            Label("用这个视频发", systemImage: "paperplane").font(.headline).padding(.horizontal, 8)
                        }
                        .glassProminentButton()
                        .controlSize(.large)
                        .disabled(remoteBlock != nil)
                        .accessibilityIdentifier("viewer-video-post")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
                .transition(.opacity)
            } else if chrome, !showsInfo, mode != .close, !closing, let p, let id = current {
                VStack(spacing: 12) {
                    // Originals or a larger picture on their way from the device that has them.
                    if p.isRemote { RemoteTransferBar(padded: false) }
                    // 旗标 and 星级 while going through the photos; the grids and the post picker filter on them. Another
                    // device's project that cannot be changed now says why instead (looked at only).
                    if let why = remoteBlock {
                        remoteBlockLine(why)
                    } else if let it = p.item(id) {
                        RatingBar(item: it,
                                  onFlag: { store.setFlag(!it.isFlagged, for: [id], in: pid) },
                                  onStars: { n in store.setStars(n, for: [id], in: pid) })
                    }
                    HStack(spacing: 10) {
                        if p.isRemote {
                            downloadButton(p)
                        } else {
                        Button(Dev.isMac ? "导出到文件夹…" : "存入相簿", systemImage: saving ? "hourglass" : "square.and.arrow.down") { saveCurrent(p) }
                            .labelStyle(.iconOnly)
                            .glassButton()
                            .buttonBorderShape(.circle)
                            .controlSize(.large)
                            .disabled(saving)
                            .accessibilityIdentifier("viewer-save")
                        }
                        Button("信息", systemImage: "info.circle") { setInfo(true) }
                            .labelStyle(.iconOnly)
                            .glassButton()
                            .buttonBorderShape(.circle)
                            .controlSize(.large)
                            .accessibilityIdentifier("viewer-info")
                        Spacer()
                        #if targetEnvironment(macCatalyst)
                        if let collection, collection.ids.contains(id) {
                            Button("移出合集", systemImage: "minus.circle") {
                                let edits = GridEdits(pid: pid, store: store, library: library, toaster: toaster)
                                if edits.remove([id], from: collection.id) { dismiss() }
                            }
                            .glassButton()
                            .controlSize(.large)
                            .disabled(remoteBlock != nil)
                            .accessibilityIdentifier("viewer-remove-from-collection")
                        }
                        #endif
                        CollectionMenu(project: p, id: id, current: collectionID,
                                       onToggle: { cid in store.toggle(id, in: cid, pid: pid) },
                                       onNew: { newName = ""; naming = true })
                            .disabled(remoteBlock != nil)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
                .transition(.opacity)
            }
        }
        // The app's own toast sits under this full-screen cover.
        .overlay(alignment: .bottom) { ToastView().padding(.bottom, 120) }
        .preferredColorScheme(.dark)
        // See-through, so the page underneath shows while a photo is pulled down.
        .presentationBackground(.clear)
        .background { Color.clear.folderChooser(isPresented: $exporting) { folder in saveCurrent(store.project(pid), folder: folder) } }
        // 文件 → 导出到文件夹… (⇧⌘E): this photo (the grid under the viewer leaves it to it).
        .onChange(of: router.menuAsk) { _, ask in
            if ask?.what == .export, editing == nil, posting == nil { saveCurrent(store.project(pid)) }
        }
        // A second panel on a view of its own: two file panels on one view, only one answers.
        .background { Color.clear.folderChooser(isPresented: $choosingDownloadFolder) { folder in downloadCurrent(folder: folder) } }
        .fullScreenCover(item: $editing) { e in EditView(pid: pid, id: e.id, tab: .adjust)
            .appEnv()
        }
        .sheet(item: $posting, onDismiss: {
            // The new 发布稿 opens on the page under the viewer.
            guard let first = made.first else { return }
            made = []
            dismiss()
            router.path.append(.post(pid, first))
        }) { v in
            NewPostSheet(pid: pid, cid: nil, only: [v.id], onMade: { made = $0 })
            .appEnv()
        }
        .macKeys(keys(p))
        .onAppear {
            refreshGate()
            if let current { onShow?(current) }
        }
        .onReceive(SpaceSync.shared.objectWillChange) { _ in
            // Sent before the change: read it once it is made.
            DispatchQueue.main.async { refreshGate() }
        }
        .onChange(of: index) { old, new in
            lastStep = new - old
            if let current { onShow?(current) }
        }
        // Zoomed in on a phone or an iPad, the buttons go, as in Photos (a tap brings them back), and two fingers closing
        // from the edges land on the photo, not on a button. The Mac's stay in its window.
        .onChange(of: zoom.zoomed) { _, z in
            if z, chrome, !Dev.isMac { withAnimation(.easeOut(duration: 0.2)) { chrome = false } }
            // The drag left to a pinch was cancelled as the zoom took the touches, without its end: the next one is new.
            if mode == .left { mode = .none }
        }
        // The photos beside the one on screen, read ahead (nearest first, the way the swipe went first) once it is in,
        // so the next swipe finds its picture ready: a page sliding in shows the whole photo from its first frame.
        .task(id: index) {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let p = store.project(pid) else { return }
            let order = lastStep >= 0 ? [1, -1, 2, -2] : [-1, 1, -2, 2]
            let near = order.compactMap { d -> PItem? in
                let j = index + d
                return ids.indices.contains(j) ? p.item(ids[j]) : nil
            }
            await library.preloadViewer(near)
        }
        .alert("新合集", isPresented: $naming) {
            TextField("合集名", text: $newName)
            Button("创建") {
                guard let id = current else { return }
                let n = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                store.addCollection(pid, name: n.isEmpty ? "合集 \((p?.collections.count ?? 0) + 1)" : n, ids: [id])
            }
            Button("取消", role: .cancel) {}
        }
    }

    private func pager(_ p: Project?) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(ids.indices, id: \.self) { i in
                        Group {
                            if let it = p?.item(ids[i]) {
                                if it.isVideo {
                                    ClipPlayer(item: it, active: i == index, waits: waits)
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                } else {
                                    ViewerPhoto(item: it, style: nil,
                                                frameNumber: i + 1, active: i == index, controls: chrome && !showsInfo && !closing,
                                                zoom: zoom, waits: waits, onPinchAway: { dismiss() }) {
                                        // A tap on the photo puts the details away when they show (as in Photos), else
                                        // shows or hides the buttons.
                                        if showsInfo {
                                            setInfo(false)
                                        } else {
                                            withAnimation(.easeOut(duration: 0.2)) { chrome.toggle() }
                                        }
                                    }
                                }
                            } else {
                                Color.clear
                            }
                        }
                        .contentShape(Rectangle())
                        .containerRelativeFrame([.horizontal, .vertical])
                        // Which photo the page is (the checks hold it against the counter drawn and where it sits).
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("viewer-page-\(i + 1)")
                        // Only the photo on screen is read out (the ones beside it wait in the row, out of sight).
                        .accessibilityHidden(i != index)
                    }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: $shownPage)
            .scrollIndicators(.hidden)
            // A zoomed photo keeps the two-finger scroll for itself.
            .scrollDisabled(zoom.zoomed)
            .onScrollPhaseChange { old, phase, context in settle(old, phase, context.geometry, proxy) }
            .onScrollGeometryChange(for: Int?.self, of: { Self.restingPage($0) }) { _, page in
                if rowStart.decelerating, let page, ids.indices.contains(page), page != index { index = page }
            }
            // A new width (the window resized on the Mac, the iPad turned): back on the photo shown, not between two.
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.containerSize.width }) { _, w in
                if w > 0, rowStart.x == nil { place(proxy) }
            }
            .accessibilityIdentifier("viewer-pager")
        }
    }

    /// The row put on `index` at once, without sliding.
    private func place(_ proxy: ScrollViewProxy) {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) {
            proxy.scrollTo(index, anchor: .leading)
            if shownPage != index { shownPage = index }
        }
    }

    /// The photo the row stands on, to within half a point; nil while it is between two.
    private static func restingPage(_ g: ScrollGeometry) -> Int? {
        let w = g.containerSize.width
        guard w > 0 else { return nil }
        let x = g.contentOffset.x + g.contentInsets.leading
        let page = (x / w).rounded()
        return abs(x - page * w) < 0.5 ? Int(page) : nil
    }

    /// The row came to rest after moving: `index` follows the photo it rests on. Stopped between two photos (two fingers
    /// on the Mac's trackpad that lift without a flick: UIKit pages only a flick), it goes on to the photo it was moving
    /// to, or back for a nudge, as a swipe would.
    private func settle(_ old: ScrollPhase, _ phase: ScrollPhase, _ g: ScrollGeometry, _ proxy: ScrollViewProxy) {
        let w = g.containerSize.width
        let x = g.contentOffset.x + g.contentInsets.leading
        // Only a swipe's slide (finger, trackpad) is followed as it comes to rest; one begun here (← →, the snap below)
        // has `index` set as it begins.
        rowStart.decelerating = phase == .decelerating
        if old == .idle, phase == .idle {
            if w > 0, Int((x / w).rounded()) != index { place(proxy) }
            return
        }
        if old == .idle { rowStart.x = x }
        // A finger on the row: where it goes now is the swipe's, not a slide begun before.
        if phase == .interacting { rowStart.aim = nil }
        guard phase == .idle else { return }
        let from = rowStart.x
        rowStart.x = nil
        guard w > 0, !ids.isEmpty else { return }
        let at = x / w
        if old == .animating, let aim = rowStart.aim {
            if abs(at - CGFloat(aim)) * w > 2 {
                withAnimation(.smooth(duration: 0.25)) {
                    proxy.scrollTo(aim, anchor: .leading)
                    if shownPage != aim { shownPage = aim }
                }
                if index != aim { index = aim }
                return
            }
            rowStart.aim = nil
        }
        let page: Int
        if abs(at - at.rounded()) * w > 2 {
            let start = from ?? CGFloat(index) * w
            let moved = x - start
            let to = abs(moved) < w * 0.1 ? Int((start / w).rounded()) : Int(moved > 0 ? at.rounded(.up) : at.rounded(.down))
            page = min(max(to, 0), ids.count - 1)
            rowStart.aim = page
            withAnimation(.smooth(duration: 0.25)) {
                proxy.scrollTo(page, anchor: .leading)
                if shownPage != page { shownPage = page }
            }
        } else {
            page = min(max(Int(at.rounded()), 0), ids.count - 1)
        }
        if page != index { index = page }
        // The scroll view's own idea of its page, kept in step (it lags after the nudge above).
        if shownPage != page { shownPage = page }
    }

    /// The Mac's keys (`MacViewing.swift`): ← → page, Esc or Space back to the grid, ⌘+ ⌘− ⌘0 zoom, ⌘I the details,
    /// 0–5 and P/. the stars and the flag. Off while something is open over the viewer.
    private func keys(_ p: Project?) -> [MacKey] {
        let on = editing == nil && posting == nil && !naming && !closing
        let photo = on && !currentIsVideo && current != nil
        // Another device's project that cannot be changed now: no editor, stars or flag.
        let changes = photo && remoteBlock == nil
        return [
            MacKey(title: "上一张", key: .leftArrow, enabled: on && index > 0) { page(-1) },
            MacKey(title: "下一张", key: .rightArrow, enabled: on && index < ids.count - 1) { page(1) },
            MacKey(title: "返回", key: .escape, enabled: on) {
                if showsInfo { setInfo(false) } else { close() }
            },
            // A video keeps Space for playing.
            MacKey(title: "返回", key: .space, enabled: on && !currentIsVideo) { close() },
            MacKey(title: "放大", key: "=", modifiers: .command, enabled: photo) { zoom.zoomIn() },
            MacKey(title: "放大", key: "+", modifiers: .command, enabled: photo) { zoom.zoomIn() },
            MacKey(title: "缩小", key: "-", modifiers: .command, enabled: photo) { zoom.zoomOut() },
            MacKey(title: "适合窗口", key: "0", modifiers: .command, enabled: photo) { zoom.fit() },
            MacKey(title: "信息", key: "i", modifiers: .command, enabled: on) { setInfo(!showsInfo) },
            MacKey(title: "编辑", key: "e", enabled: changes) { edit() },
            MacKey(title: "编辑", key: .return, enabled: changes) { edit() },
        ] + MacMarkKeys.keys(enabled: changes, stars: { n in
            guard let id = current else { return }
            store.setStars(n, for: [id], in: pid)
        }, flag: {
            guard let id = current, let it = p?.item(id) else { return }
            store.setFlag(!it.isFlagged, for: [id], in: pid)
        })
    }

    private func edit() {
        guard let id = current, !currentIsVideo, remoteBlock == nil else { return }
        editing = EditTarget(id: id)
    }

    /// Why another device's project is looked at only now, in one small line over the buttons (no banner).
    private func remoteBlockLine(_ why: String) -> some View {
        Text(why)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .accessibilityIdentifier("viewer-remote-blocked")
    }

    /// 下载原片: the original of the photo shown, byte for byte (iPhone, iPad: into Photos; the Mac: a folder chosen first).
    private func downloadButton(_ p: Project) -> some View {
        Button(Dev.isMac ? "下载原片到文件夹…" : "下载原片", systemImage: downloading ? "hourglass" : "arrow.down.circle") {
            downloadCurrent()
        }
        .labelStyle(.iconOnly)
        .glassButton()
        .buttonBorderShape(.circle)
        .controlSize(.large)
        .disabled(downloading || !gate.canFetch)
        .accessibilityIdentifier("viewer-download-original")
    }

    private func downloadCurrent(folder: URL? = nil) {
        guard !downloading, let p = store.project(pid), let id = current, let it = p.item(id) else { return }
        let space = SpaceSync.shared
        if let why = space.originStatus(for: p).blockReason {
            toaster.show(why)
            return
        }
        if Dev.isMac, folder == nil {
            choosingDownloadFolder = true
            return
        }
        downloading = true
        Task {
            let out = await space.downloadOriginals([it], in: p, library: library, folder: folder)
            downloading = false
            toaster.show(RemoteDownload.message(out, folder: folder))
        }
    }

    /// ← →: the row slides to the photo before or after, the way a swipe moves it.
    private func page(_ by: Int) {
        let to = index + by
        guard ids.indices.contains(to) else { return }
        index = to
        rowStart.aim = to
        withAnimation(.smooth(duration: 0.3)) { shownPage = to }
    }

    /// One drag, locked to its first direction: sideways is the pager's; down from a plain photo pulls it away;
    /// up, or down while the details show, moves the details panel. Global coordinates, since the photo moves.
    private func drag(panel: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 10, coordinateSpace: .global)
            .onChanged { v in
                let t = v.translation
                // Two fingers pinching the photo: the zoom's. A pull already begun goes back.
                if zoom.pinching || mode == .left {
                    if mode == .close { withAnimation(.spring(duration: 0.32, bounce: 0.15)) { pull = .zero } }
                    if mode == .info { setInfo(revealAtStart > panel / 2, panel: panel) }
                    mode = .left
                    return
                }
                if mode == .none {
                    guard max(abs(t.width), abs(t.height)) > 10 else { return }
                    revealAtStart = reveal
                    if abs(t.width) > abs(t.height) {
                        mode = .page
                    } else {
                        mode = t.height > 0 && reveal < 1 ? .close : .info
                    }
                }
                switch mode {
                case .close: pull = t
                case .info: reveal = min(max(revealAtStart - t.height, 0), panel)
                default: break
                }
            }
            .onEnded { v in
                let was = mode
                mode = .none
                switch was {
                case .close:
                    if v.translation.height > 110 || v.predictedEndTranslation.height > 280 {
                        close()
                    } else {
                        withAnimation(.spring(duration: 0.32, bounce: 0.15)) { pull = .zero }
                    }
                case .info:
                    let aim = revealAtStart - v.predictedEndTranslation.height
                    setInfo(aim > panel / 2, panel: panel)
                default: break
                }
            }
    }

    private func panelPull(panel: CGFloat) -> PanelPull {
        PanelPull(moved: { d in
            if mode == .none { reveal = min(max(panel - d, 0), panel) }
        }, ended: { d, speed in
            setInfo(panel - (d + speed / 4) > panel / 2, panel: panel)
        })
    }

    private func setInfo(_ on: Bool, panel: CGFloat? = nil) {
        let h = panel ?? (UIScreen.main.bounds.height * infoShare).rounded()
        withAnimation(.smooth(duration: 0.3)) { reveal = on ? h : 0 }
    }

    /// Carries on the pull: the background finishes clearing while the cover slides away under the finger's motion.
    private func close() {
        withAnimation(.easeOut(duration: 0.2)) { closing = true }
        dismiss()
    }

    /// Saves the photo with its edits (crop, colour). Frames and watermarks come out of a post.
    /// On the Mac (导出到文件夹…) the folder is chosen first, then the photo goes there as a file (untouched: the original).
    private func saveCurrent(_ p: Project?, folder: URL? = nil) {
        guard !saving, let id = current, let it = p?.item(id) else { return }
        // The Mac: an untouched photo goes as its original.
        if Dev.isMac, folder == nil {
            exporting = true
            return
        }
        if !it.isEdited, folder == nil, p?.isRemote != true {
            toaster.show("此照片未编辑，原图已在系统相册中")
            return
        }
        saving = true
        Task {
            let out = await AlbumSaver.save([it], styles: nil, store: store, library: library, folder: folder, project: p)
            saving = false
            toaster.show(folder.map { AlbumSaver.message(out, folder: $0) } ?? AlbumSaver.message(out))
        }
    }
}

/// Where the viewer's row of photos stood when it began to move, and the photo a slide begun by the viewer itself (← →,
/// the snap after a half swipe) is on its way to: kept, never drawn.
final class RowStart {
    var x: CGFloat?
    var aim: Int?
    /// The row is sliding on after a swipe (UIKit's deceleration), not on a slide begun by the viewer.
    var decelerating = false
}

/// The viewer's details panel pulled down by a drag on the details: how far down so far, and at the end how far and how
/// fast (points a second, down) it was going.
struct PanelPull {
    let moved: (CGFloat) -> Void
    let ended: (CGFloat, CGFloat) -> Void
}

/// Which of the viewer's photos are still coming in full. Only the corner spinner reads it, so a picture starting or
/// finishing its way in draws the spinner again and nothing else (never the row of photos under a finger).
@MainActor @Observable
final class ViewerWaits {
    private(set) var pending: Set<String> = []

    /// Says `id` is coming once it has taken a moment (a photo read from this device in a blink shows no spinner);
    /// cancel the task when it is in, then `end`.
    func after(_ id: String, delay: Duration = .milliseconds(350)) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, !self.pending.contains(id) else { return }
            self.pending.insert(id)
        }
    }

    func end(_ id: String) {
        if pending.contains(id) { pending.remove(id) }
    }
}

struct ViewerWaitIcon: View {
    let waits: ViewerWaits
    let id: String?

    var body: some View {
        let on = id.map { waits.pending.contains($0) } ?? false
        ZStack {
            if on {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                    .transition(.opacity)
                    .accessibilityLabel("正在载入")
                    .accessibilityIdentifier("viewer-loading")
            }
        }
        .frame(width: 28, height: 28)
        .animation(.easeOut(duration: 0.2), value: on)
    }
}

/// The viewer's 合集 button: a menu of the project's collections, ticked where the photo is; picking one puts the
/// photo in or takes it out. The label says where the photo is now.
struct CollectionMenu: View {
    let project: Project
    let id: String
    let current: UUID?
    let onToggle: (UUID) -> Void
    let onNew: () -> Void
    #if targetEnvironment(macCatalyst)
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var toaster: Toaster
    @EnvironmentObject private var library: PhotoLibrary
    #endif

    var body: some View {
        let inside = project.collections.filter { $0.ids.contains(id) }
        Menu {
            #if targetEnvironment(macCatalyst)
            if project.collections.contains(where: { $0.id != current }) {
                MacCollectionActions(project: project, ids: [id], edits: GridEdits(pid: project.id, store: store, library: library, toaster: toaster), excluding: current)
                Divider()
            }
            #else
            Section("合集") {
                ForEach(project.collections) { c in
                    BrandToggle(c.name, isOn: Binding(get: { c.ids.contains(id) }, set: { _ in onToggle(c.id) }))
                }
            }
            #endif
            Button("新合集…", systemImage: "plus", action: onNew)
        } label: {
            Label(title(inside), systemImage: inside.isEmpty ? "rectangle.stack.badge.plus" : "checkmark.rectangle.stack")
                .font(.subheadline.weight(.medium))
                .lineLimit(1)
                .padding(.horizontal, 4)
        }
        .glassButton()
        .controlSize(.large)
        .sensoryFeedback(.selection, trigger: inside.count)
        .accessibilityIdentifier("viewer-collections")
    }

    private func title(_ inside: [PCollection]) -> String {
        switch inside.count {
        case 0: "加入合集"
        case 1: inside[0].name
        default: "\(inside[0].name) 等 \(inside.count) 个"
        }
    }
}

/// A video in the library, played with the system's controls, over its first frame until it can play. Paused when
/// it is not the one shown (`active`).
struct ClipPlayer: View {
    let item: PItem
    var active = true
    /// In the viewer: while the video is on its way, the corner spinner says so (no spinner over the picture).
    var waits: ViewerWaits?
    @EnvironmentObject private var library: PhotoLibrary
    @State private var player: AVPlayer?
    @State private var failed = false
    @State private var videoRatio: CGFloat?

    var body: some View {
        Color.clear
            .aspectRatio(videoRatio ?? item.ratio, contentMode: .fit)
            .overlay {
                ZStack {
                    if let player {
                        VideoPlayer(player: player)
                    } else {
                        ItemThumb(item: item, side: 1200)
                            .accessibilityHidden(true)
                    }
                    if failed {
                        Label(RemoteMediaRegistry.shared.isRemote(item.id) ? "视频预览加载失败（源设备可能离线）" : "视频读不出来：可能尚未从 iCloud 下载",
                              systemImage: "exclamationmark.triangle")
                            .font(.footnote).padding(10).glassBackground(in: .capsule)
                    } else if player == nil && waits == nil {
                        ProgressView()
                    }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("视频 " + Clip.time(item.duration ?? 0))
            .accessibilityIdentifier("clip-player")
            .task(id: "\(item.id)|\(active)") {
                guard active else {
                    player?.pause()
                    return
                }
                guard player == nil else { return }
                let waiting = waits?.after(item.id)
                defer { waiting?.cancel(); waits?.end(item.id) }
                let found: AVPlayerItem?
                if RemoteMediaRegistry.shared.isRemote(item.id) {
                    if let proxyURL = await RemoteMediaCache.shared.ensureVideoProxyFile(itemID: item.id) {
                        found = AVPlayerItem(url: proxyURL)
                    } else {
                        found = nil
                    }
                } else if PhotoFiles.isFile(item.id) { found = Clip.playerItem(file: item.id) } else if let a = library.asset(item.id) { found = await Clip.playerItem(a) } else { found = nil }
                guard let pi = found else {
                    failed = true
                    return
                }
                if item.w <= 0 || item.h <= 0,
                   let track = try? await pi.asset.loadTracks(withMediaType: .video).first,
                   let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) {
                    let display = size.applying(transform)
                    if display.width != 0, display.height != 0 {
                        videoRatio = abs(display.width / display.height)
                    }
                }
                guard !Task.isCancelled else { return }
                failed = false
                player = AVPlayer(playerItem: pi)
                player?.isMuted = SimQuiet.muteOutput
            }
            .onDisappear { player?.pause() }
    }
}

/// The control stays under a held finger. A tapped comparison follows the original photo’s bounds.
private struct ViewerPhoto: View {
    let item: PItem
    let style: FrameStyle?
    let frameNumber: Int
    let active: Bool
    let controls: Bool
    /// The viewer's zoom (`ZoomPhoto`); nil draws the photo fitted, unzoomable.
    var zoom: ViewerZoom?
    /// The viewer's corner spinner, told while the whole photo is still coming.
    var waits: ViewerWaits?
    var onPinchAway: () -> Void = {}
    let toggleChrome: () -> Void
    @EnvironmentObject private var library: PhotoLibrary
    @State private var original: UIImage?
    @State private var readFailed = false
    @State private var pinned = false
    @State private var pressStart: Date?
    @GestureState private var pressing = false

    private var needsSource: Bool { item.isEdited || style != nil }
    private var comparing: Bool { controls && active && (pinned || pressing) }

    var body: some View {
        GeometryReader { page in
            ZStack {
                Color.clear.contentShape(Rectangle()).onTapGesture(perform: toggleChrome)
                if comparing && needsSource {
                    if let original {
                        Image(uiImage: original).resizable().scaledToFit()
                            .accessibilityLabel("原图")
                            .accessibilityIdentifier("viewer-original-image")
                            .allowsHitTesting(false)
                            .overlay {
                                if pinned { compareOverlay(in: page.size.height) }
                            }
                    } else if readFailed {
                        Text("暂时无法读取原图").font(.footnote).allowsHitTesting(false)
                    } else {
                        ProgressView().allowsHitTesting(false)
                    }
                }
                if style == nil, let zoom {
                    zoomPhoto(zoom, pageHeight: page.size.height)
                } else {
                    photo(pageHeight: page.size.height)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .coordinateSpace(name: item.id)
        }
        .task(id: active && needsSource) {
            guard active && needsSource else {
                original = nil
                return
            }
            readFailed = false
            let image = await library.large(item.id)
            guard !Task.isCancelled else { return }
            original = image
            readFailed = image == nil
        }
        .onChange(of: active && controls) { _, visible in
            if !visible { pinned = false; pressStart = nil }
        }
    }

    /// The photo zooms (`ZoomPhoto`); 原图 sits on the fitted photo's corner and goes while it is zoomed.
    private func zoomPhoto(_ zoom: ViewerZoom, pageHeight: CGFloat) -> some View {
        ZStack {
            ZoomPhoto(item: item, active: active, zoom: zoom, waits: waits, onTap: toggleChrome, onPinchAway: onPinchAway)
                .opacity(comparing && needsSource ? 0 : 1)
            Color.clear
                .aspectRatio(item.ratio, contentMode: .fit)
                .allowsHitTesting(false)
                .overlay {
                    if active && controls && needsSource && !(pinned && original != nil) {
                        WhileFitted(zoom: zoom) { compareOverlay(in: pageHeight) }
                    }
                }
                .overlay {
                    if active && controls && !comparing && LivePhoto.shows(item, library: library) {
                        WhileFitted(zoom: zoom) { liveOverlay }
                    }
                }
        }
    }

    /// The photo's moving part, played over it with nothing added, and its 实况 mark kept clear of the buttons at the top.
    private var liveOverlay: some View {
        GeometryReader { art in
            let top = art.frame(in: .named(item.id)).minY
            LivePhotoPlayer(item: item, style: Self.plain, aspect: .original, frame: frameNumber, sends: nil,
                            pressToPlay: false, badgeTop: max(0, 112 - top), tag: "viewer-live") {
                Color.clear
            }
        }
    }

    private static let plain = FrameStyle.from(look: .none, sign: false, stock: "")

    private func photo(pageHeight: CGFloat) -> some View {
        Group {
            if let style {
                RenderedPreview(item: item, style: style, frame: frameNumber, width: 1200)
                    .accessibilityIdentifier("viewer-styled")
            } else {
                FullItemImage(item: item, waits: waits, active: active)
            }
        }
        .allowsHitTesting(false)
        .opacity(comparing && needsSource ? 0 : 1)
        .overlay {
            // 原图 compares the photo's edits with the Photos original; untouched, there is nothing to compare.
            if active && controls && needsSource && !(pinned && original != nil) {
                compareOverlay(in: pageHeight)
            }
        }
    }

    private func compareOverlay(in pageHeight: CGFloat) -> some View {
        GeometryReader { art in
            let top = art.frame(in: .named(item.id)).minY
            // Leave space for the bottom toolbar when the photo reaches the screen edge.
            let y = min(art.size.height - 22, pageHeight - top - 94)
            compareButton.position(x: max(22, art.size.width - 27), y: max(22, y))
        }
    }

    private var compareButton: some View {
        Text("原图")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(comparing ? .black : .white)
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(comparing ? Color.white : Color.black.opacity(0.55), in: Capsule())
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($pressing) { _, state, _ in state = true }
                .onChanged { value in
                    if pressStart == nil { pressStart = value.time }
                }
                .onEnded { value in
                    if let pressStart, value.time.timeIntervalSince(pressStart) < 0.3,
                       hypot(value.translation.width, value.translation.height) < 10 {
                        pinned.toggle()
                    }
                    pressStart = nil
                })
            .onChange(of: pressing) { _, down in if !down { pressStart = nil } }
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("原图")
            .accessibilityValue(comparing ? "正在看原图" : "正在看成片")
            .accessibilityHint("轻点切换，或按住对比")
            .accessibilityAction { pinned.toggle() }
            .accessibilityIdentifier("viewer-original")
    }
}

/// What the Photos app shows when a photo is swiped up: when, the file, the camera, where; plus here the film,
/// edits, look and collections. Follows the viewer as it pages.
struct PhotoInfoPanel: View {
    let pid: UUID
    let id: String?
    let look: FrameStyle?
    /// The viewer's: a drag down on the details from their top pulls the panel down (`PanelPullHook`).
    var pull: PanelPull? = nil
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    @State private var info: PhotoInfo?
    @State private var file: FileFacts?

    struct FileFacts {
        var name: String?
        var format: String?
        var bytes: Int64?
        var width: Int?
        var height: Int?
    }

    var body: some View {
        let p = store.project(pid)
        let it = id.flatMap { p?.item($0) }
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                let date = info?.date ?? it?.date
                VStack(alignment: .leading, spacing: 2) {
                    Text(date.map { Self.day.string(from: $0) } ?? "没有拍摄日期")
                        .font(.title3.weight(.semibold))
                    if let date { Text(Self.time.string(from: date)).font(.subheadline).foregroundStyle(.secondary).numbers() }
                }
                card {
                    row("doc", file?.name ?? "…", trailing: file?.format)
                        .accessibilityIdentifier("info-file")
                    if let it { row("aspectratio", sizeText(it), trailing: nil) }
                    if let cam = FrameFields.cameraName(make: info?.make, model: info?.model) {
                        row("camera", cam, trailing: nil)
                    }
                    if let lens = info?.lens { row("camera.aperture", lens, trailing: nil) }
                    if let info, info.hasExif { params(info) }
                }
                if let it, it.film != nil || it.isEdited || it.isStitch || look != nil {
                    card {
                        if let film = it.film, !film.isEmpty { row("film", film, trailing: nil) }
                        if it.isStitch { row("rectangle.split.1x2", "拼图（\(it.sources?.count ?? 0) 张拼成）", trailing: nil) }
                        if it.isEdited { row("slider.horizontal.3", "已编辑（原图不变）", trailing: nil) }
                        if let look { row("camera.filters", "样式：\(look.template.label)", trailing: nil) }
                    }
                }
                if let p, let id {
                    let names = p.collections.filter { $0.ids.contains(id) }.map(\.name)
                    card {
                        row("rectangle.stack", names.isEmpty ? "未入合集" : names.joined(separator: "、"), trailing: nil)
                    }
                }
                if let la = info?.lat ?? it?.lat, let lo = info?.lon ?? it?.lon {
                    // The place's name once it is known; until then (or offline) the coordinates themselves.
                    card {
                        if let place = info?.place, !place.isEmpty {
                            row("mappin.and.ellipse", place, trailing: nil)
                            Text(FrameFields.gpsText(la, lo)).font(.caption).foregroundStyle(.secondary).numbers()
                        } else {
                            row("mappin.and.ellipse", FrameFields.gpsText(la, lo), trailing: nil)
                        }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 22)
            .padding(.bottom, 40)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background { if let pull { PanelPullHook(pull: pull) } }
        }
        .scrollBounceBehavior(.basedOnSize)
        .overlay(alignment: .top) {
            Capsule().fill(.secondary.opacity(0.5)).frame(width: 36, height: 5).padding(.top, 7)
        }
        .background(Color(white: 0.07))
        .accessibilityIdentifier("viewer-details")
        .task(id: id) { await load(it) }
    }

    private func card(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) { content() }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PF.card, in: RoundedRectangle(cornerRadius: PF.cardRadius, style: .continuous))
    }

    private func row(_ icon: String, _ text: String, trailing: String?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 20)
            Text(text).font(.subheadline).textSelection(.enabled)
            Spacer(minLength: 8)
            if let trailing {
                Text(trailing).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(PF.fill, in: Capsule())
            }
        }
    }

    private func params(_ i: PhotoInfo) -> some View {
        let cells = [i.focal.map { fmtNumber($0) + "mm" }, i.aperture.map { "f/" + fmtNumber($0) },
                     FrameFields.shutterText(i.shutter), i.iso.map { "ISO \($0)" }]
        return HStack {
            ForEach(cells.indices, id: \.self) { k in
                Text(cells[k] ?? "—").font(.caption.weight(.medium)).numbers()
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.top, 2)
    }

    private func sizeText(_ it: PItem) -> String {
        let w = it.w > 0 ? it.w : (file?.width ?? 0)
        let h = it.h > 0 ? it.h : (file?.height ?? 0)
        var s = w > 0 && h > 0 ? "\(w) × \(h)" : "—"
        let mp = Double(w * h) / 1_000_000
        if mp >= 0.1 { s += String(format: " · %.1f MP", mp) }
        if let b = file?.bytes, b > 0 { s += " · " + ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
        return s
    }

    private func load(_ it: PItem?) async {
        info = nil
        file = nil
        guard let it else { return }
        // Another device's photo: its file name, size and camera facts came with the project; nothing to fetch.
        if let meta = it.remote {
            let ext = meta.filename.map { ($0 as NSString).pathExtension.uppercased() }
            file = FileFacts(name: meta.filename, format: ext?.isEmpty == false ? ext : nil, bytes: meta.bytes,
                             width: it.w > 0 ? it.w : nil, height: it.h > 0 ? it.h : nil)
            info = meta.exif ?? PhotoInfoCache.shared.cached(it.id)
            // The place's name, when it has coordinates (from the geocoder here, not from the other device).
            if info?.lat != nil {
                info = await PhotoInfoCache.shared.info(for: it, library: library)
            }
            return
        }
        if PhotoFiles.isFile(it.id) {
            let needsSize = it.w == 0 || it.h == 0
            let id = it.id
            let facts: FileFacts? = await Task.detached(priority: .userInitiated) {
                guard let u = PhotoFiles.shared.url(for: id) else { return nil }
                var f = FileFacts(name: u.lastPathComponent)
                f.format = u.pathExtension.uppercased()
                f.bytes = (try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init)
                if needsSize, let dims = PhotoFiles.read(u) {
                    f.width = dims.w
                    f.height = dims.h
                }
                return f
            }.value
            file = facts
        } else if let a = library.asset(it.id) {
            let res = PHAssetResource.assetResources(for: a)
            let r = res.first { $0.type == .fullSizePhoto } ?? res.first { $0.type == .photo } ?? res.first
            var f = FileFacts(name: r?.originalFilename)
            if let r {
                f.format = UTType(r.uniformTypeIdentifier)?.preferredFilenameExtension?.uppercased()
                // Photos keeps the size on the resource but does not publish the property; ask only if it answers.
                if r.responds(to: NSSelectorFromString("fileSize")) {
                    f.bytes = (r.value(forKey: "fileSize") as? NSNumber)?.int64Value
                }
            }
            file = f
        }
        // The camera facts read the original once; places come from the geocoder, one at a time.
        info = await PhotoInfoCache.shared.info(for: it, library: library, geocode: false)
        if info?.lat != nil {
            info = await PhotoInfoCache.shared.info(for: it, library: library)
        }
    }

    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy年M月d日 EEEE"
        return f
    }()

    private static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
}

/// The details' scroll view pulls the viewer's panel down, as in Photos: a drag down from the details' top moves the
/// panel with the finger; scrolled down, the details scroll back to their top first and the panel follows from there,
/// in the same drag. Once the panel moves, the details stop scrolling for the rest of the drag, and they do not bounce
/// (they would move twice). UIKit's pan on the scroll view itself: a SwiftUI drag round a scroll view loses the touches
/// to it.
private struct PanelPullHook: UIViewRepresentable {
    let pull: PanelPull

    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ v: Probe, context: Context) {
        v.pull = pull
        v.attach()
    }

    final class Probe: UIView, UIGestureRecognizerDelegate {
        var pull: PanelPull?
        private weak var scroll: UIScrollView?
        private lazy var pan: UIPanGestureRecognizer = {
            let g = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
            g.delegate = self
            g.cancelsTouchesInView = false
            return g
        }()
        /// The drag's translation when the panel began to follow it (nil: the drag is the details' scroll).
        private var from: CGFloat?
        private var last: CGFloat?
        private var sideways = false

        override func didMoveToWindow() {
            super.didMoveToWindow()
            isUserInteractionEnabled = false
            attach()
        }

        func attach() {
            var v = superview
            while let s = v, !(s is UIScrollView) { v = s.superview }
            guard let s = v as? UIScrollView else { return }
            s.bounces = false
            if scroll !== s {
                scroll?.removeGestureRecognizer(pan)
                s.addGestureRecognizer(pan)
                scroll = s
            }
        }

        func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }

        @objc private func panned(_ g: UIPanGestureRecognizer) {
            let t = g.translation(in: nil)
            switch g.state {
            case .began, .changed:
                if g.state == .began { sideways = abs(t.x) > abs(t.y); from = nil; last = nil }
                guard !sideways, let s = scroll else { return }
                let atTop = s.contentOffset.y <= -s.adjustedContentInset.top + 0.5
                if from == nil, atTop, t.y > (last ?? 0) {
                    // At the top and going down: the panel's from here. The details' own pan stops for this drag.
                    from = last ?? 0
                    s.panGestureRecognizer.isEnabled = false
                    s.panGestureRecognizer.isEnabled = true
                }
                last = t.y
                if let from { pull?.moved(max(t.y - from, 0)) }
            case .ended, .cancelled, .failed:
                defer { from = nil; last = nil; sideways = false }
                guard let from else { return }
                pull?.ended(max(t.y - from, 0), g.velocity(in: nil).y)
            default:
                break
            }
        }
    }
}

// MARK: - crop and rotate

// `EditView` (the editor entry point) lives in Edit/BatchEdits.swift; the editor itself in Edit/PhotoEditor.swift.

struct RatioChip: View {
    let title: String
    let on: Bool
    let action: () -> Void

    var body: some View {
        if on {
            Button(title, action: action).glassProminentButton()
        } else {
            Button(title, action: action).glassButton()
        }
    }
}

// MARK: - stitch

/// 2 to 4 photos laid out as one picture, saved to the library as a new photo and added to the project (and to a
/// collection, when 放进 names one). Opened from a collection, it goes back into that collection where its photos are.
struct StitchView: View {
    let pid: UUID
    /// The collection it was opened from, if any.
    private let from: UUID?
    @State private var ids: [String]
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var dismiss
    @State private var layout: StitchLayout
    @State private var ratio = "3:4"
    @State private var gap = 1
    @State private var white = true
    @State private var into: UUID?
    @State private var pick: Int?
    @State private var working = false

    init(pid: UUID, ids: [String], from collection: UUID? = nil) {
        self.pid = pid
        self.from = collection
        _ids = State(initialValue: Array(ids.prefix(4)))
        _layout = State(initialValue: StitchLayout.options(for: min(ids.count, 4)).first ?? .v2)
        _into = State(initialValue: collection)
    }

    private var parts: (CGFloat, CGFloat) {
        let p = ratio.split(separator: ":").compactMap { Double($0) }
        return p.count == 2 ? (CGFloat(p[0]), CGFloat(p[1])) : (3, 4)
    }

    private func gapFraction() -> CGFloat { [0, 0.016, 0.042][gap] }

    var body: some View {
        let p = store.project(pid)
        NavigationStack {
            VStack(spacing: 16) {
                preview(p)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.horizontal, 32)
                Form {
                    Picker("布局", selection: $layout) {
                        ForEach(StitchLayout.options(for: ids.count)) { Text($0.label).tag($0) }
                    }
                    Picker("比例", selection: $ratio) {
                        ForEach(["3:4", "9:16", "4:5", "1:1"], id: \.self) { Text($0).tag($0) }
                    }
                    Picker("间隔", selection: $gap) {
                        Text("无").tag(0)
                        Text("细").tag(1)
                        Text("宽").tag(2)
                    }
                    if gap > 0 {
                        Picker("间隔颜色", selection: $white) {
                            Text("白色").tag(true)
                            Text("黑色").tag(false)
                        }
                    }
                    if let p, !p.collections.isEmpty {
                        Picker("保存到", selection: $into) {
                            Text("仅当前项目").tag(UUID?.none)
                            ForEach(p.collections) { c in Text(c.name).tag(UUID?.some(c.id)) }
                        }
                    }
                }
                // Scrolls when large type or a small screen needs more than this.
                .frame(height: 280)
                .scrollBounceBehavior(.basedOnSize)
            }
            .navigationTitle("拼图")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if working {
                        ProgressView()
                    } else {
                        Button("生成") { Task { await make() } }
                    }
                }
            }
        }
    }

    private func preview(_ p: Project?) -> some View {
        let (rw, rh) = parts
        return GeometryReader { g in
            let W = g.size.width, H = g.size.height
            let cells = layout.cells(W, H, W * gapFraction())
            ZStack(alignment: .topLeading) {
                Rectangle().fill(white ? Color(hex: 0xF5F2EC) : Color(hex: 0x0B0B0B))
                ForEach(cells.indices, id: \.self) { i in
                    Group {
                        if i < ids.count, let it = p?.item(ids[i]) { ItemThumb(item: it, side: 700) } else { Rectangle().fill(PF.fill) }
                    }
                    .frame(width: cells[i].width, height: cells[i].height)
                    .overlay { if pick == i { Rectangle().strokeBorder(Color.accentColor, lineWidth: 3) } }
                    .contentShape(Rectangle())
                    .onTapGesture { tapCell(i) }
                    .offset(x: cells[i].minX, y: cells[i].minY)
                }
            }
        }
        .aspectRatio(rw / rh, contentMode: .fit)
        .shadow(color: .black.opacity(0.2), radius: 16, y: 8)
    }

    private func tapCell(_ i: Int) {
        guard i < ids.count else { return }
        if let a = pick {
            if a != i { ids.swapAt(a, i) }
            pick = nil
        } else {
            pick = i
        }
    }

    private func make() async {
        guard let p = store.project(pid) else { return }
        working = true
        defer { working = false }
        let (rw, rh) = parts
        let long: CGFloat = 2880
        let size = rh >= rw ? CGSize(width: (long * rw / rh).rounded(), height: long) : CGSize(width: long, height: (long * rh / rw).rounded())
        var images: [CGImage] = []
        for id in ids {
            guard let it = p.item(id), let src = await PhotoSource.load(id: id, library: library, maxPixel: 3072) else { continue }
            if it.isEdited {
                let ui = await Task.detached(priority: .userInitiated) {
                    Edits.render(src, item: it, outLong: 3072)
                }.value
                if let cg = ui.cgImage { images.append(cg) }
            } else {
                images.append(src.image)
            }
        }
        guard images.count == ids.count else {
            toaster.show("有照片无法读取，请换一张")
            return
        }
        let lay = layout, g = size.width * gapFraction()
        let bg = white ? UIColor(hex: "#F5F2EC") : UIColor(hex: "#0B0B0B")
        let out = await Task.detached(priority: .userInitiated) {
            Stitcher.compose(images, layout: lay, size: size, gap: g, bg: bg)
        }.value
        guard let data = out.jpegData(compressionQuality: 0.93) else { return }
        do {
            // The Mac: a file in 图片/OneFlow/拼图, taken by reference like every photo there; never the Photos app.
            let newIds = Dev.isMac ? try Self.file(data) : try await library.save([data], album: "OneFlow")
            guard let nid = newIds.first else { return }
            let item = PItem(id: nid, w: Int(size.width), h: Int(size.height), date: Date(), sources: ids)
            // Back into the collection it was made in: before the first of its photos, so it shows where they were.
            let home = into != nil && into == from
            let before = home ? p.collection(into)?.ids.first { ids.contains($0) } : nil
            store.addStitch(item, to: pid, into: into, before: before)
            let place = into.flatMap { cid in store.project(pid)?.collection(cid) }.map { c in
                (c.name, (c.ids.firstIndex(of: nid) ?? 0) + 1)
            }
            dismiss()
            if let place {
                toaster.show("拼图已加入「\(place.0)」第 \(place.1) 张" + (home ? "，原来的 \(ids.count) 张仍保留" : ""))
            } else {
                toaster.show(Dev.isMac ? "拼图已加入项目，文件在「图片/OneFlow/拼图」" : "拼图已加入项目，并存入相簿")
            }
        } catch {
            toaster.show((Dev.isMac ? "拼图没能存成文件：" : "存入相簿失败：") + error.localizedDescription)
        }
    }

    /// Where the Mac keeps 拼图: 图片/OneFlow/拼图, named by when it was made. Returns the new photo's id.
    private static func file(_ data: Data) throws -> [String] {
        let dir = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OneFlow", isDirectory: true).appendingPathComponent("拼图", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        var url = dir.appendingPathComponent("拼图-\(f.string(from: Date())).jpg")
        var k = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("拼图-\(f.string(from: Date()))-\(k).jpg")
            k += 1
        }
        try data.write(to: url, options: .atomic)
        return PhotoFiles.shared.add([url]).map(\.id)
    }
}
