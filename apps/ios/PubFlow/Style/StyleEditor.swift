import PhotosUI
import SwiftUI
import UIKit

struct StyleEditor: View {
    let pid: UUID
    let postID: UUID
    /// The photo to open on.
    var startingPhoto: String? = nil
    /// 调这张: the photo whose own watermark and 比例 are edited; nil edits the look the drafts share.
    var photo: String? = nil
    /// Called instead of the environment's dismiss when presented from UIKit.
    var onClose: (() -> Void)?
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var toaster: Toaster
    @Environment(\.dismiss) private var envDismiss

    @State private var draft = FrameStyle.preset(.white)
    /// 调这张: the post's look for this photo, before anything the photo sets its own way.
    @State private var base = FrameStyle.preset(.white)
    /// 调这张: this photo's own 比例 (nil: the post's).
    @State private var ownShape: CanvasSpec.Kind?
    @State private var photoLooks: [String: MarkLook] = [:]
    @State private var photoPlaces: [String: MarkPlacement] = [:]
    /// 比例 single photos take, for the previews.
    @State private var photoShapes: [String: CanvasSpec.Kind] = [:]
    /// What single photos set their own way (调整此张): parts of the watermark, the frame. Shared with the drafts that
    /// share the look; 恢复项目共用样式 takes the project's.
    @State private var photoMarks: [String: PhotoMark] = [:]
    @State private var photoFrames: [String: FrameStyle] = [:]
    @State private var photoFacts: [String: ManualFields] = [:]
    /// 调整此张: the photo as the editor opened on it, so 完成 writes back only what changed here.
    @State private var opened = FrameStyle.preset(.white)
    @State private var openedShape: CanvasSpec.Kind?
    /// The name a signature in type writes, saved to 设置 on 完成 or 应用到其他发布稿 (× leaves it as it was).
    @State private var signatureText = ""
    /// 恢复项目共用样式 was picked: 完成 writes the single-photo settings it took to the drafts sharing the look.
    @State private var restored = false
    /// The draft keeps a look of its own (a version made with 复制一份).
    @State private var own = false
    /// 设为项目共用样式 was picked: on 完成 the drafts sharing the project's look take this one's, and a toast says how
    /// many.
    @State private var sharing = false
    @State private var loaded = false
    @State private var page = 0
    /// The photos full screen, as they go out with what is set here (tap the preview).
    @State private var fullScreen = false
    @State private var tab: Panel = .frame
    @State private var exif = PhotoInfo()
    @State private var adjustingMark = false
    @State private var displayedOrientation: (itemID: String, direction: MarkOrientation)?
    @State private var naming: Naming?
    @State private var newName = ""
    /// A saved template or watermark being renamed.
    @State private var renaming: FrameStyle?
    @State private var renamingMark: SavedMark?
    @State private var spreading = false
    /// Posts ticked in 用到其他发布稿, applied when its sheet has gone.
    @State private var spreadPicked: Set<UUID>?
    /// The frame strip's group; nil shows them all.
    @State private var group: FrameGroup?
    /// The watermark strip's group; nil shows them all.
    @State private var markGroup: MarkGroup?
    @State private var markTab: MarkTab = .look
    @State private var importing = false
    @State private var importItem: PhotosPickerItem?
    @State private var importFailed = false
    @State private var importTicket = UUID()
    @State private var touched: Set<MarkField> = []
    @State private var touchedFrame = false
    /// Changes to the draft are counted (not the editor putting the post's style in it).
    @State private var counting = false
    /// 调整此张: the watermark as the editor opened on it (or as 复原 left it), to tell what was set here; whether 复原
    /// was tapped (the photo's own size and position go).
    @State private var markBaseline = MarkSettings()
    @State private var revertedMark = false
    /// The color last picked for the letters, for the picker to open on after another look was chosen.
    @State private var lastPickedColor: String?
    /// 效果: the one whose sliders show (the last set); each as it was when turned off here, to come back the same;
    /// the color last picked in the system picker for each.
    @State private var settingEffect: EffectPart?
    @State private var parkedEffects = MarkEffects()
    @State private var pickedEffectColors: [EffectPart: String] = [:]

    private enum EffectPart: String { case shadow, stroke, plate }

    enum Panel: String, CaseIterable, Identifiable {
        case templates, frame, mark
        var id: String { rawValue }
        var label: String {
            switch self {
            case .templates: return "模板"
            case .frame: return "边框"
            case .mark: return "水印"
            }
        }
    }

    /// 模板 only for the whole post; a single photo takes a frame and a watermark.
    private var panels: [Panel] { isPhoto ? (base.mark.sign ? [.frame, .mark] : [.frame]) : Panel.allCases }

    private enum Naming { case template, mark }

    private enum MarkGroup: Hashable {
        case mine, kit(String), text, brand, image
    }

    private func dismiss() {
        if let onClose { onClose() } else { envDismiss() }
    }

    private var isPhoto: Bool { photo != nil }
    private var post: Post? { store.project(pid)?.post(postID) }
    private var items: [PItem] {
        guard let p = store.project(pid), let post else { return [] }
        if let photo { return p.item(photo).map { [$0] } ?? [] }
        return post.ids.compactMap { p.item($0) }
    }
    /// Other posts of the project that do not share this one's look already, for 用到其他发布稿.
    private var otherPosts: Int {
        guard let p = store.project(pid), let post else { return 0 }
        return SpreadSheet.others(p, post, own: own).count
    }
    private var current: PItem? { items.indices.contains(page) ? items[page] : items.first }
    private var markOrientation: MarkOrientation {
        if let displayedOrientation, displayedOrientation.itemID == current?.id { return displayedOrientation.direction }
        return MarkOrientation(ratio: current?.ratio ?? 1)
    }
    private var saved: [FrameStyle] { store.settings.savedStyles ?? [] }
    private var savedMarks: [SavedMark] { store.settings.savedMarks ?? [] }
    /// 调这张: this photo sets something its own way (复原 shows).
    private var photoHasOwn: Bool {
        isPhoto && (pendingMark?.used != nil || draft.frameOnly != base.frameOnly || draft.manual != base.manual || ownShape != nil)
    }

    /// 调整此张: what the photo keeps of its own watermark on 完成 (`PhotoMark.saving`): its record, the size and position
    /// changed here, an older position moved in, its own size and position dropped after 复原.
    private var pendingMark: PhotoMark? {
        guard let photo else { return nil }
        return PhotoMark.saving(photoMarks[photo], draft: draft.mark, changed: markChanged, reverted: revertedMark,
                                legacyPlace: photoPlaces[photo])
    }

    /// 调整此张: the size and position changed since the editor opened (or since 复原).
    private var markChanged: Set<MarkField> {
        draft.mark.fields(differingFrom: markBaseline).intersection(MarkField.keptByPhoto)
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            if Dev.isMac {
                HStack(spacing: 0) {
                    // Off the window's bottom edge.
                    preview.padding(.bottom, 20)
                    VStack(spacing: 0) {
                        panelTabs
                        panel.frame(maxHeight: .infinity)
                    }
                    .frame(width: PF.macSide)
                }
            } else {
                preview
                panelTabs
                panel
                    .frame(height: 292)
                    .frame(maxWidth: .infinity)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        // Presented from UIKit (StyleEditorPresenter) the preference does not reach the labels: force it.
        .environment(\.colorScheme, .dark)
        .fullScreenCover(isPresented: $fullScreen) {
            StylePreviewFullScreen(count: items.count, page: $page) { i in
                if items.indices.contains(i) {
                    StyleRender(item: items[i], style: shown(draft, items[i].id), canvas: canvasSpec(for: draft, photo: items[i].id),
                                long: 2400, frame: frameNumber(items[i]), signature: previewSignature)
                }
            }
            .environmentObject(store)
            .environmentObject(library)
        }
        .task {
            guard !loaded else { return }
            loaded = true
            guard let post else { return }
            var s = post.styleNow.apart
            // A fixed 比例 an older post kept on the side shows (and is saved) in the style.
            if post.aspect != .original, s.canvas == nil { s.canvas = CanvasSpec.Kind(post.aspect) }
            // An older watermark draws the settings' signature: name it, so the strip shows which one.
            if s.signatureSource == nil { s.signatureSource = store.settings.signature.source }
            photoLooks = post.photoMarkLooks ?? [:]
            photoPlaces = post.photoMarkPlaces ?? [:]
            photoShapes = post.photoShapes ?? [:]
            photoMarks = post.photoMarks ?? [:]
            photoFrames = post.photoFrames ?? [:]
            photoFacts = post.photoFacts ?? [:]
            signatureText = store.settings.signature.text
            own = post.ownStyle ?? false
            if let photo {
                base = s
                draft = s.withFrame(of: photoFrames[photo]).withFacts(photoFacts[photo])
                    .withPlacement(photoPlaces[photo]).withPhotoMark(photoMarks[photo]?.used)
                ownShape = photoShapes[photo]
                opened = draft
                markBaseline = draft.mark
                openedShape = ownShape
                tab = s.mark.sign ? .mark : .frame
            } else {
                base = s
                // Putting the post's style in is not a change made in 样式 (none to skip when the post's style is the
                // placeholder already).
                counting = s == draft
                draft = s
                if let startingPhoto, let index = items.firstIndex(where: { $0.id == startingPhoto }) { page = index }
            }
        }
        .onChange(of: draft) { old, new in
            guard !isPhoto else { return }
            guard counting else {
                counting = true
                return
            }
            touched.formUnion(new.mark.fields(differingFrom: old.mark))
            if new.frameOnly != old.frameOnly { touchedFrame = true }
        }
        .task(id: current?.id) {
            guard let it = current else { return }
            exif = await PhotoInfoCache.shared.info(for: it, library: library)
        }
        .alert(naming == .mark ? "存为我的水印" : "存为我的模板",
               isPresented: Binding(get: { naming != nil }, set: { if !$0 { naming = nil } })) {
            TextField("名字", text: $newName)
                .accessibilityIdentifier("template-name")
            Button("保存") { naming == .mark ? saveMark() : saveTemplate() }
            Button("取消", role: .cancel) {}
        }
        .alert("无法读取该图片", isPresented: $importFailed) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请确认文件未损坏且已从 iCloud 下载。")
        }
        .alert("重命名", isPresented: Binding(get: { renaming != nil || renamingMark != nil },
                                             set: { if !$0 { renaming = nil; renamingMark = nil } })) {
            TextField("名字", text: $newName)
            Button("保存") { rename() }
            Button("取消", role: .cancel) {}
        }
        // The editor closes only once the sheet is gone, so the two dismissals do not cross.
        .sheet(isPresented: $spreading, onDismiss: {
            if let picked = spreadPicked {
                spreadPicked = nil
                spread(to: picked)
            }
        }) {
            if let p = store.project(pid) {
                SpreadSheet(project: p, current: postID, own: own) { picked in spreadPicked = picked }
            }
        }
    }

    // MARK: top

    private var topBar: some View {
        // The title on the screen's middle, whatever the buttons on either side.
        ZStack {
            Text(title).font(.headline).numbers()
            HStack {
                Button { dismiss() } label: { Image(systemName: "xmark").frame(width: 22, height: 22) }
                    .glassButton()
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("关闭")
                    .accessibilityIdentifier("style-close")
                Spacer()
                HStack(spacing: 8) {
                    if isPhoto {
                        if photoHasOwn {
                            Button("复原") {
                                draft = base
                                ownShape = nil
                                markBaseline = base.mark
                                revertedMark = true
                            }
                            .glassButton()
                            .accessibilityIdentifier("style-revert")
                        }
                    } else if hasMore {
                        moreMenu
                    }
                    Button("完成") { apply() }
                        .glassProminentButton()
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("style-apply")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 8)
    }

    private var title: String {
        guard let photo, let i = post?.ids.firstIndex(of: photo) else { return "样式" }
        return "第 \(i + 1) 张"
    }

    /// The draft the project's look is shared with, for a version kept apart (创建副本) to take it back.
    private var sharedDraft: Post? {
        guard own, let p = store.project(pid), let post else { return nil }
        return p.sharingDraft(cid: post.cid, except: post.id)
    }

    private var hasMore: Bool { otherPosts > 0 || sharedDraft != nil }

    private var moreMenu: some View {
        Menu {
            if otherPosts > 0 {
                Button("应用到其他发布稿…", systemImage: "square.on.square") { spreading = true }
                    .accessibilityIdentifier("style-spread")
            }
            // A version made with 创建副本 keeps its own look: it gives it to the project's drafts, or takes theirs back.
            if let shared = sharedDraft {
                if post?.isDraft == true {
                    Button("同步到其他发布稿", systemImage: "rectangle.stack") { makeShared() }
                        .accessibilityIdentifier("style-share")
                }
                Button("改回与其他发布稿相同", systemImage: "arrow.uturn.backward") { take(shared) }
                    .accessibilityIdentifier("style-follow")
            }
        } label: {
            Image(systemName: "ellipsis").frame(width: 22, height: 22)
        }
        .menuStyle(.button)
        .glassButton()
        .buttonBorderShape(.circle)
        .accessibilityLabel("更多")
        .accessibilityIdentifier("style-more")
    }

    /// The look the project's other drafts share, in this draft's own 比例 (its own typed-in facts when that one is
    /// of another collection); the draft shares it again from 完成.
    private func take(_ shared: Post) {
        var s = shared.styleNow.apart
        s.canvas = draft.canvas
        if shared.cid != post?.cid { s.manual = draft.manual }
        // The project's look in place of this copy's, with the project's single-photo settings: nothing is set here yet.
        if s != draft { counting = false }
        draft = s
        base = s
        touched = []
        touchedFrame = false
        importTicket = UUID()
        importItem = nil
        // What single photos set, as the project's drafts have it, for every photo (this version's own are dropped),
        // so the drafts sharing the look agree again, whichever photos this one shows now or later.
        photoLooks = shared.photoMarkLooks ?? [:]
        photoPlaces = shared.photoMarkPlaces ?? [:]
        photoMarks = shared.photoMarks ?? [:]
        photoFrames = shared.photoFrames ?? [:]
        photoFacts = shared.photoFacts ?? [:]
        restored = true
        own = false
    }

    private func makeShared() {
        guard var p = store.project(pid) else { return }
        p.join(postID)
        guard let me = p.post(postID) else { return }
        photoMarks = me.photoMarks ?? [:]
        photoFrames = me.photoFrames ?? [:]
        photoFacts = me.photoFacts ?? [:]
        photoLooks = me.photoMarkLooks ?? [:]
        photoPlaces = me.photoMarkPlaces ?? [:]
        own = false
        sharing = true
    }

    // MARK: preview

    private var preview: some View {
        Group {
            if tab == .mark, let item = current {
                LiveMarkPreview(item: item, style: shown(draft, item.id),
                                canvas: canvasSpec(for: draft, photo: item.id), frame: frameNumber(item),
                                adjusting: adjustingMark, signature: previewSignature,
                                draggable: !ownsPlace(item.id),
                                onOrientation: { displayedOrientation = (item.id, $0) },
                                onMove: { place, orientation in draft.setPlacement(place, for: orientation) }) { direction in
                    page = min(max(0, page + direction), max(0, items.count - 1))
                }
                .id(item.id)
                .padding(.horizontal, 18)
                // A tap (not a drag: that moves the watermark or turns the page) shows the photo full screen.
                .onTapGesture { fullScreen = true }
            } else {
                TabView(selection: $page) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { i, it in
                        LivePhotoPlayer(item: it, style: shown(draft, it.id), aspect: post?.aspect ?? .original, frame: frameNumber(it),
                                        sends: post?.keepsLive ?? false, prepares: false, tag: "style-live") {
                            StyleRender(item: it, style: shown(draft, it.id), canvas: canvasSpec(for: draft, photo: it.id), long: 1400, frame: frameNumber(it),
                                        signature: previewSignature)
                                .accessibilityAddTraits(.isButton)
                                .accessibilityIdentifier("style-preview-\(i)")
                        }
                            .padding(.horizontal, 18)
                            .contentShape(Rectangle())
                            .onTapGesture { fullScreen = true }
                            .tag(i)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
            }
        }
        .frame(maxHeight: .infinity)
        .overlay(alignment: .topTrailing) {
            if !isPhoto, items.count > 1 {
                HStack(spacing: 2) {
                    if Dev.isMac { turnButton(-1) }
                    Text("\(page + 1) / \(items.count)")
                        .font(.caption.weight(.medium)).numbers()
                        .accessibilityIdentifier("style-counter")
                        // Which way the photo showing is turned (positions are kept by orientation), for the tests.
                        .accessibilityValue(markOrientation.label)
                    if Dev.isMac { turnButton(1) }
                }
                .padding(.horizontal, Dev.isMac ? 4 : 10).padding(.vertical, 5)
                .glassBackground(in: .capsule)
                .padding(.trailing, 24).padding(.top, 6)
            }
        }
        .macKeys(isPhoto || items.count < 2 ? [] : [
            MacKey(title: "上一张", key: .leftArrow, enabled: page > 0) { turn(-1) },
            MacKey(title: "下一张", key: .rightArrow, enabled: page < items.count - 1) { turn(1) },
        ])
    }

    private func turn(_ step: Int) {
        withAnimation(.snappy) { page = min(max(0, page + step), max(0, items.count - 1)) }
    }

    private func turnButton(_ step: Int) -> some View {
        Button { turn(step) } label: {
            Image(systemName: step < 0 ? "chevron.left" : "chevron.right")
                .font(.caption.weight(.semibold))
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(step < 0 ? page == 0 : page >= items.count - 1)
        .accessibilityLabel(step < 0 ? "上一张" : "下一张")
        .accessibilityIdentifier(step < 0 ? "style-previous" : "style-next")
    }

    /// The app's signature with the name being typed (saved on 完成).
    private var previewSignature: SignatureSettings {
        var s = store.settings.signature
        s.text = signatureText
        return s
    }

    /// No name typed yet (a new install has none): a signature in type draws nothing on the photo until one is.
    private var nameMissing: Bool { signatureText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// What the watermark tiles draw: the name being typed; with none, a word in each typeface, so the three 签名 tiles
    /// show how they look instead of the bare photo three times. Only on the tiles: the photo itself shows no signature.
    private var tileSignature: SignatureSettings {
        var s = previewSignature
        if nameMissing { s.text = "Signature" }
        return s
    }

    /// A signature in type picked with no name to draw: 内容, where the name is typed, comes up.
    private func askNameIfMissing() {
        if markKind == .text, nameMissing, markTabs.contains(.content) { markTab = .content }
    }

    /// How photo `id` goes out with the look being edited: in the shared editor, with what that photo sets its own way
    /// (调整此张) but for what was set here, which every photo takes (not its own size and position); the 调整此张
    /// editor's own draft is that already.
    private func shown(_ s: FrameStyle, _ id: String) -> FrameStyle {
        shown(s, id, frame: touchedFrame)
    }

    /// `s` as photo `id` takes it, the frame set for every photo when `frame` (as on 完成): the post's watermark with
    /// the photo's own size and position (`PhotoMark.used`), as `Post.frameStyle(for:)` draws it.
    private func shown(_ s: FrameStyle, _ id: String, frame: Bool) -> FrameStyle {
        let out: FrameStyle
        if isPhoto {
            out = s
        } else {
            let ownFrame = frame ? photoFrames[id].flatMap { s.frame(keepingWhatPhotoSet: $0) } : photoFrames[id]
            out = s.withFrame(of: ownFrame).withFacts(photoFacts[id])
                .withPlacement(photoPlaces[id]).withPhotoMark(photoMarks[id]?.used)
        }
        // A Live Photo the post keeps goes out without a watermark; the editor shows it so.
        return post?.keepsLive == true && LivePhoto.isLive(library.asset(id)) ? out.withoutSignature : out
    }

    private func picked(_ s: FrameStyle, _ id: String) -> FrameStyle {
        shown(s, id, frame: touchedFrame || s.frameOnly != draft.frameOnly)
    }

    /// In the shared editor, photo `id` keeps a watermark position of its own (样式 does not move it): no dragging there.
    private func ownsPlace(_ id: String) -> Bool {
        guard !isPhoto else { return false }
        return photoPlaces[id] != nil || photoMarks[id]?.fields.contains(.place) == true
    }

    /// The photo's number in the post (the 135 edge print shows it).
    private func frameNumber(_ it: PItem) -> Int { (post?.ids.firstIndex(of: it.id) ?? page) + 1 }

    /// The canvas a style is previewed on: the photo's own 比例, else the style's, else the card's own shape.
    private func canvasSpec(for s: FrameStyle, photo id: String? = nil) -> CanvasSpec {
        let own = isPhoto ? ownShape : id.flatMap { photoShapes[$0] }
        let k = own ?? s.canvas ?? .original
        guard k != .original else { return .original(long: 1440) }
        return .fixed(k)
    }

    private var panelTabs: some View {
        tabCapsule
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 8)
    }

    private var tabCapsule: some View {
        HStack(spacing: 4) {
            ForEach(panels) { p in
                Button { withAnimation(.snappy(duration: 0.2)) { tab = p } } label: {
                    Text(p.label)
                        .font(.subheadline.weight(tab == p ? .semibold : .regular))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .foregroundStyle(tab == p ? Color.primary : Color.secondary)
                        .background(tab == p ? Color.white.opacity(0.14) : Color.clear, in: .capsule)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("style-tab-\(p.rawValue)")
            }
        }
        .padding(4)
        .glassBackground(in: .capsule)
    }

    @ViewBuilder private var panel: some View {
        switch tab {
        case .templates: templatesPanel
        case .frame: framePanel
        case .mark: markPanel
        }
    }

    // MARK: 边框

    /// The frame, then what goes with it: 比例, the information it prints, its brand mark, its details. 调这张: the same,
    /// for this photo alone.
    private var framePanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                frameStrip
                section("比例") { ratioChips }
                let rows = draft.template.infoRows
                if !rows.isEmpty { section("信息") { infoRows(rows) } }
                if draft.template.showsBrand { section("品牌标志") { brandControls } }
                section("细节") { detailControls }
            }
            .padding(.bottom, 16)
        }
        .scrollDismissesKeyboard(.interactively)
        .accessibilityIdentifier("frame-panel")
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
            content()
        }
        .padding(.horizontal, 16)
    }

    private var frameStrip: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    chip("全部", on: group == nil, id: "group-all") { group = nil }
                    ForEach(FrameGroup.allCases.filter { g in FrameTemplate.strip.contains { $0.group == g } }) { g in
                        chip(g.label, on: group == g, id: "group-\(g.rawValue)") { group = g }
                    }
                }
                .padding(.horizontal, 16)
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 10) {
                        ForEach(FrameTemplate.strip.filter { group == nil || $0.group == group }) { t in
                            let candidate = draft.template == t ? draft : draft.switched(keepingMarkTo: t)
                            thumb(style: candidate, label: t.short, selected: draft.template == t, mine: false) {
                                if draft.template != t { draft = draft.switched(keepingMarkTo: t) }
                            }
                            .id(t.rawValue)
                            .accessibilityIdentifier("tpl-\(t.rawValue)")
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .accessibilityIdentifier("frame-strip")
                .onAppear { proxy.scrollTo(draft.template.rawValue, anchor: .center) }
            }
        }
    }

    private func thumb(style: FrameStyle, label: String, selected: Bool, mine: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Group {
                    if let it = current {
                        StyleRender(item: it, style: picked(style, it.id), canvas: canvasSpec(for: style, photo: it.id), long: 320, frame: frameNumber(it), quiet: true,
                                    signature: previewSignature)
                    } else {
                        PF.fill
                    }
                }
                .frame(width: 72, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(alignment: .topTrailing) { if mine { starBadge } }
                .padding(3)
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(selected ? Color.accentColor : Color.white.opacity(0.08), lineWidth: selected ? 2.5 : 1)
                }
                Text(label).font(.caption2).lineLimit(mine ? 2 : 1).multilineTextAlignment(.center)
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                    .frame(width: 80)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// A 我的模板 picked: its frame, watermark and 比例 (调这张: the 比例 as this photo's own).
    private func take(template applied: FrameStyle) {
        var t = applied.apart
        if isPhoto {
            let k = t.canvas ?? .original
            ownShape = k == (base.canvas ?? .original) ? nil : k
            t.canvas = base.canvas
        }
        draft = t
    }

    /// The post's 比例; 调这张: this photo's, the post's own picked when it has none.
    private var ratioChips: some View {
        let postShape = base.canvas ?? .original
        let shown = isPhoto ? (ownShape ?? postShape) : (draft.canvas ?? .original)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(CanvasSpec.Kind.allCases) { k in
                    chip(k.label, on: shown == k, id: "canvas-\(k.rawValue)") {
                        if isPhoto { ownShape = k == postShape ? nil : k } else { draft.canvas = k == .original ? nil : k }
                    }
                }
            }
        }
    }

    /// The information this frame prints: what the photo's file says, shown as the placeholder; typed in, it takes
    /// over (the film stock, a scanned negative's real camera). A photo's own roll from the Mac still wins over the film.
    @ViewBuilder private func infoRows(_ rows: [FrameTemplate.InfoRow]) -> some View {
        VStack(spacing: 0) {
            ForEach(rows, id: \.self) { row in
                switch row {
                case .camera:
                    fieldRow("相机", key: "camera", text: $draft.manual.camera, exif: FrameFields.cameraName(make: exif.make, model: exif.model), show: $draft.show.camera)
                case .lens:
                    fieldRow("镜头", key: "lens", text: $draft.manual.lens, exif: exif.lens, show: $draft.show.lens)
                case .film:
                    fieldRow("胶卷", key: "film", text: $draft.manual.film, exif: exif.film, show: $draft.show.film)
                case .params:
                    fieldRow("焦距", key: "focal", text: $draft.manual.focal, exif: exif.focal.map { "\(Int($0.rounded()))mm" }, show: $draft.show.params)
                    fieldRow("光圈", key: "aperture", text: $draft.manual.aperture, exif: exif.aperture.map { "f/" + fmtNumber($0) }, show: $draft.show.params)
                    fieldRow("快门", key: "shutter", text: $draft.manual.shutter, exif: FrameFields.shutterText(exif.shutter), show: $draft.show.params)
                    fieldRow("ISO", key: "iso", text: $draft.manual.iso, exif: exif.iso.map { "\($0)" }, show: $draft.show.params)
                case .location:
                    fieldRow("地点", key: "location", text: $draft.manual.location, exif: exif.place, show: $draft.show.location)
                case .date:
                    toggleRow("日期", key: "date", detail: FrameFields.resolve(exif, withAll(draft)).date ?? "无", show: $draft.show.date)
                case .gps:
                    toggleRow("坐标", key: "gps", detail: FrameFields.resolve(exif, withAll(draft)).gps ?? "无", show: $draft.show.gps)
                case .custom:
                    fieldRow("文字", key: "custom", text: $draft.custom, exif: "标题、署名、Shot on…", show: $draft.show.custom)
                }
            }
        }
    }

    private func withAll(_ s: FrameStyle) -> FrameStyle {
        var t = s
        t.show.date = true
        t.show.gps = true
        return t
    }

    private func fieldRow(_ label: String, key: String, text: Binding<String>, exif: String?, show: Binding<Bool>) -> some View {
        HStack(spacing: 10) {
            Text(label).font(.subheadline).frame(width: 44, alignment: .leading)
            TextField(exif ?? "手填", text: text)
                .font(.subheadline)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(PF.fill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityIdentifier("field-\(key)")
            BrandToggle("", isOn: show)
                .labelsHidden()
                .accessibilityIdentifier("field-show-\(key)")
        }
        .padding(.vertical, 4)
    }

    private func toggleRow(_ label: String, key: String, detail: String, show: Binding<Bool>) -> some View {
        HStack(spacing: 10) {
            Text(label).font(.subheadline).frame(width: 44, alignment: .leading)
            Text(detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            Spacer()
            BrandToggle("", isOn: show)
                .labelsHidden()
                .accessibilityIdentifier("field-show-\(key)")
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder private var brandControls: some View {
        chipRow(leading: true) {
            chip("自动", on: draft.brand == "auto", id: "brand-auto") { draft.brand = "auto" }
            chip("不显示", on: draft.brand == "none", id: "brand-none") { draft.brand = "none" }
            ForEach(BrandMark.all) { b in
                chip(b.text, on: draft.brand == b.id, id: "brand-\(b.id)") { draft.brand = b.id }
            }
        }
        slider("大小", value: $draft.logoScale, in: 0.5...2, id: "logo-scale", pct: true)
        HStack(spacing: 8) {
            Text("颜色").font(.subheadline).frame(width: 64, alignment: .leading)
            ForEach(LogoTone.allCases) { t in
                chip(t.label, on: draft.logoTone == t, id: "logo-\(t.rawValue)") { draft.logoTone = t }
            }
        }
    }

    @ViewBuilder private var detailControls: some View {
        let t = draft.template
        let printsText = !t.infoRows.isEmpty
        if printsText {
            slider("文字大小", value: $draft.textScale, in: 0.6...1.6, id: "detail-text", pct: true)
        }
        if t.hasBorder || t == .scan {
            slider("边框", value: $draft.border, in: 0...0.2, id: "detail-border")
        }
        if t.hasBottom {
            slider("底边加宽", value: $draft.bottom, in: 0...0.3, id: "detail-bottom")
        }
        if t.hasCorners {
            slider("圆角", value: $draft.radius, in: 0...0.12, id: "detail-radius")
            slider("阴影", value: $draft.shadow, in: 0...1, id: "detail-shadow")
        }
        if t.hasBlur {
            slider("模糊", value: $draft.blur, in: 0...1, id: "detail-blur")
        }
        if t == .textMark {
            placeGrid($draft.textPlace, id: "text", frame: false)
            slider("不透明度", value: $draft.signOpacity, in: 0...1, id: "text-opacity")
        }
        colorRow("背景", hex: $draft.bg, swatches: ["#FFFFFF", "#F5F2EC", "#EDE6DA", "#0B0B0B", "#1F2A24", "#202020"], id: "bg", auto: true)
        if printsText {
            colorRow("文字", hex: $draft.ink, swatches: ["#1D1D1F", "#FFFFFF", "#8A8580", "#F08A24", "#FF8A2B", "#C8102E"], id: "ink")
            HStack(spacing: 8) {
                Text("字体").font(.subheadline).frame(width: 64, alignment: .leading)
                chipRow {
                    ForEach(FontChoice.allCases) { f in
                        chip(f.label, on: draft.font == f, id: "font-\(f.rawValue)") { draft.font = f }
                    }
                }
            }
        }
    }

    // MARK: 模板

    /// 我的模板: looks kept whole (frame, watermark and 比例), and ＋ to keep the one being set.
    private var templatesPanel: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6, alignment: .top)], alignment: .leading, spacing: 12) {
                ForEach(Array(saved.enumerated()), id: \.element.id) { i, s in
                    let applied = s.applied(keepingFactsOf: draft)
                    thumb(style: applied, label: s.name ?? "我的模板", selected: draft.looksLike(applied), mine: true) {
                        take(template: applied)
                    }
                    .accessibilityIdentifier("tpl-saved-\(i)")
                    .contextMenu {
                        Button("用当前样式更新", systemImage: "arrow.triangle.2.circlepath") { updateTemplate(s) }
                        Button("重命名", systemImage: "pencil") {
                            newName = s.name ?? ""
                            renaming = s
                        }
                        Divider()
                        Button("删除", systemImage: "trash", role: .destructive) {
                            let left = saved.filter { $0.id != s.id }
                            store.settings.savedStyles = left.isEmpty ? nil : left
                        }
                    }
                }
                Button { startSaving(.template) } label: {
                    VStack(spacing: 6) {
                        Image(systemName: "plus")
                            .font(.title3.weight(.medium))
                            .foregroundStyle(.primary)
                            .frame(width: 72, height: 96)
                            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .padding(3)
                        Text("存为模板").font(.caption2).foregroundStyle(.secondary).frame(width: 80)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("template-add")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }
        .accessibilityIdentifier("templates-panel")
    }

    // MARK: 水印

    private var markTemplates: [MarkTemplate] { MarkTemplates.all(kits: MarkKits.installed()) }

    /// The signature the watermark being set draws, and of which kind.
    private var markSignature: SignatureSettings { store.settings.signature.resolved(for: draft.signatureSource) }
    private var markKind: SignatureSource.Kind { (draft.signatureSource ?? store.settings.signature.source).kind }

    /// The settings of the watermark being set, in groups so they fit without a long scroll.
    private enum MarkTab: String, CaseIterable, Identifiable {
        case look, effects, place, content
        var id: String { rawValue }
        var label: String {
            switch self {
            case .look: return "外观"
            case .effects: return "效果"
            case .place: return "位置"
            case .content: return "内容"
            }
        }
    }

    /// 内容 only for a watermark with words or a camera to set (not a picture, not a kit's mark alone). A signature in
    /// type has only the name there, which is every photo's: 调整此张 leaves it out (set in 样式 or 设置).
    private var markTabs: [MarkTab] {
        let content: Bool
        switch markKind {
        case .text: content = !isPhoto
        case .brand: content = true
        case .image: content = false
        case .kit: content = markSignature.markKit != nil && (draft.markUse ?? .quiet).part != .leaf
        }
        return content ? MarkTab.allCases : [.look, .effects, .place]
    }

    private var markTabShown: MarkTab { markTabs.contains(markTab) ? markTab : .look }

    private var liveMarkNote: String? {
        guard let post, post.keepsLive else { return nil }
        if isPhoto { return current.map { LivePhoto.isLive(library.asset($0.id)) } == true ? "这张是实况照片，不加水印" : nil }
        let n = post.ids.prefix(post.platform.limit).filter { LivePhoto.isLive(library.asset($0)) }.count
        return n > 0 ? "\(n) 张实况照片不加水印，其余照常" : nil
    }

    private var markPanel: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12, pinnedViews: [.sectionHeaders]) {
                if let note = liveMarkNote {
                    Label(note, systemImage: "livephoto")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                        .accessibilityIdentifier("mark-live-note")
                }
                if isPhoto {
                    if draft.mark.sign {
                        VStack(alignment: .leading, spacing: 14) { photoMarkControls }
                            .padding(.horizontal, 16)
                            .padding(.top, 14)
                    }
                } else {
                    markStrip
                    if draft.mark.sign {
                        Section {
                            VStack(alignment: .leading, spacing: 14) { markControls }
                                .padding(.horizontal, 16)
                        } header: {
                            markTabBar
                                .padding(.vertical, 4)
                                .background(Color.black)
                        }
                    }
                }
            }
            .padding(.bottom, 12)
        }
        .scrollDismissesKeyboard(.interactively)
        // Come to with a signature in type and no name (a template that has one): the name first, as when it is picked.
        .onAppear { askNameIfMissing() }
        .accessibilityIdentifier("mark-panel")
        // `.current` hands over the original file, so a transparent PNG stays transparent.
        .photosPicker(isPresented: $importing, selection: $importItem, matching: .images, preferredItemEncoding: .current)
        .onChange(of: importItem) { _, item in
            guard let item else { return }
            let ticket = UUID()
            importTicket = ticket
            Task { await importPicture(item, ticket: ticket) }
        }
    }

    /// 外观 / 位置 / 内容, and 存为我的水印 for the watermark being set.
    private var markTabBar: some View {
        HStack(spacing: 6) {
            ForEach(markTabs) { t in
                chip(t.label, on: markTabShown == t, id: "mark-tab-\(t.rawValue)") { markTab = t }
            }
            Spacer(minLength: 8)
            Button { startSaving(.mark) } label: {
                Label("存为我的水印", systemImage: savedExactly ? "star.fill" : "star")
                    .font(.footnote)
                    .labelStyle(.titleAndIcon)
            }
            .buttonStyle(.plain)
            .foregroundStyle(savedExactly ? Color.secondary : Color.accentColor)
            .disabled(savedExactly)
            .accessibilityIdentifier("mark-save")
        }
        .padding(.horizontal, 16)
    }

    /// How a built-in watermark comes.
    private func fresh(_ t: MarkTemplate) -> MarkSettings {
        var m = t.start
        m.sign = true
        return m
    }

    /// How a built-in watermark starts: as it was last used, else as it comes.
    private func remembered(_ t: MarkTemplate) -> MarkSettings {
        var m = store.settings.markByUse?[t.id] ?? t.start
        m.sign = true
        m.source = t.start.source
        if m.markUse == nil { m.markUse = t.start.markUse }
        return m
    }

    /// The draft is one of 我的水印 exactly as it is.
    private var savedExactly: Bool { draft.mark.sign && savedMarks.contains { $0.mark == draft.mark } }

    /// The 我的水印 the draft is: the same watermark, else (an imported picture) the one with that picture.
    private var matchingMark: SavedMark? {
        guard draft.mark.sign else { return nil }
        if let same = savedMarks.first(where: { $0.mark == draft.mark }) { return same }
        guard let src = draft.signatureSource, src.kind == .image else { return nil }
        return savedMarks.first { $0.mark.source == src }
    }

    /// The built-in watermark the draft is drawn from.
    private var currentTemplateID: String? {
        guard draft.mark.sign else { return nil }
        var m = draft.mark
        if m.source == nil { m.source = store.settings.signature.source }
        return m.templateID
    }

    /// The watermarks, drawn on the photo showing: none, 我的水印, each kit's 用法, the name in three typefaces, the
    /// camera brand in three layouts, then 导入图片. Grouped: 我的 / 全部 / each kit / 签名 / 相机 / 图片.
    private var markStrip: some View {
        let kits = MarkKits.installed()
        let showing = markTemplates.filter { t in
            switch markGroup {
            case nil: return true
            case .mine, .image: return false
            case .kit(let id): return t.group == .kit(id)
            case .text: return t.group == .text
            case .brand: return t.group == .brand
            }
        }
        let marks: [SavedMark] = {
            switch markGroup {
            case nil, .mine: return savedMarks
            case .image: return savedMarks.filter { $0.mark.source?.kind == .image }
            default: return []
            }
        }()
        let savedOn = matchingMark?.id
        let templateOn = savedOn == nil ? currentTemplateID : nil
        return VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if !savedMarks.isEmpty {
                        chip("我的 \(savedMarks.count)", on: markGroup == .mine, id: "mark-group-mine") { markGroup = .mine }
                    }
                    chip("全部", on: markGroup == nil, id: "mark-group-all") { markGroup = nil }
                    ForEach(kits, id: \.id) { k in
                        chip(k.name, on: markGroup == .kit(k.id), id: "mark-group-kit-\(k.id)") { markGroup = .kit(k.id) }
                    }
                    chip("签名", on: markGroup == .text, id: "mark-group-text") { markGroup = .text }
                    chip("相机", on: markGroup == .brand, id: "mark-group-brand") { markGroup = .brand }
                    chip("图片", on: markGroup == .image, id: "mark-group-image") { markGroup = .image }
                }
                .padding(.horizontal, 16)
            }
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 8) {
                        if markGroup == nil {
                            markTile("无", mark: nil, selected: !draft.mark.sign, star: false, id: "mark-none") {
                                var m = draft.mark
                                m.sign = false
                                draft.mark = m
                            }
                            .id("none")
                        }
                        ForEach(marks) { m in
                            markTile(m.name, mark: m.mark, selected: savedOn == m.id, star: true,
                                     id: "mark-saved-\(savedMarks.firstIndex(of: m) ?? 0)") {
                                var picked = m.mark
                                picked.sign = true
                                draft.mark = picked
                                askNameIfMissing()
                            }
                            .id(m.id.uuidString)
                            .contextMenu {
                                Button("用当前水印更新", systemImage: "arrow.triangle.2.circlepath") { updateMark(m) }
                                    .disabled(!draft.mark.sign)
                                Button("重命名", systemImage: "pencil") {
                                    newName = m.name
                                    renamingMark = m
                                }
                                Divider()
                                Button("删除", systemImage: "trash", role: .destructive) {
                                    let left = savedMarks.filter { $0.id != m.id }
                                    store.settings.savedMarks = left.isEmpty ? nil : left
                                    if left.isEmpty, markGroup == .mine { markGroup = nil }
                                }
                            }
                        }
                        ForEach(showing) { t in
                            markTile(t.name, mark: remembered(t), selected: templateOn == t.id, star: false, id: tileID(t)) {
                                draft.mark = remembered(t)
                                askNameIfMissing()
                            }
                            .id(t.id)
                            .contextMenu {
                                // A built-in watermark starts from how it was last used; this takes it back to how it comes.
                                Button("复原", systemImage: "arrow.counterclockwise") {
                                    store.settings.markByUse?[t.id] = nil
                                    if templateOn == t.id { draft.mark = fresh(t) }
                                }
                                .disabled(store.settings.markByUse?[t.id] == nil)
                            }
                        }
                        if markGroup == nil || markGroup == .image { importTile }
                    }
                    .padding(.horizontal, 16)
                }
                .accessibilityIdentifier("mark-strip")
                .onAppear { proxy.scrollTo(savedOn?.uuidString ?? templateOn ?? "none", anchor: .center) }
            }
        }
    }

    /// Stable names for the tests: "mark-use-quiet" (a kit's 用法), "mark-text-script", "mark-brand-logo".
    private func tileID(_ t: MarkTemplate) -> String {
        switch t.group {
        case .kit: return "mark-use-\((t.start.markUse ?? .quiet).rawValue)"
        case .text: return "mark-text-\(t.start.source?.id ?? "")"
        case .brand: return "mark-brand-\(t.start.source?.id ?? "")"
        }
    }

    private func markTile(_ label: String, mark: MarkSettings?, selected: Bool, star: Bool, id: String,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Group {
                    if let it = current {
                        MarkThumb(item: it, style: thumbStyle(mark), canvas: canvasSpec(for: draft, photo: it.id), frame: frameNumber(it),
                                  signature: tileSignature)
                    } else {
                        PF.fill
                    }
                }
                .frame(width: 72, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(alignment: .topTrailing) { if star { starBadge } }
                .padding(3)
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(selected ? Color.accentColor : Color.white.opacity(0.08), lineWidth: selected ? 2.5 : 1)
                }
                Text(label).font(.caption2).lineLimit(1)
                    .foregroundStyle(selected ? Color.primary : Color.secondary)
                    .frame(width: 78)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier(id)
    }

    /// The little amber star on what was saved (我的水印, 我的模板).
    private var starBadge: some View {
        Image(systemName: "star.fill")
            .font(.system(size: 8, weight: .bold))
            .foregroundStyle(.yellow)
            .padding(3)
            .background(.black.opacity(0.55), in: Circle())
            .padding(3)
    }

    /// The frame being set with this watermark (nil: none; a blank one, so moving the watermark's sliders does not
    /// draw the 无 tile again and again).
    private func thumbStyle(_ mark: MarkSettings?) -> FrameStyle {
        var s = draft
        var m = mark ?? MarkSettings()
        m.sign = mark != nil
        s.mark = m
        // The watermark on the photo alone: the frame round it (a 135 strip's sprockets) would fill half the tile.
        // Kept when the watermark sits in the frame.
        let orientations: [MarkOrientation] = [.landscape, .portrait, .square]
        if !orientations.contains(where: { s.placement(for: $0).place == .frame }) { s.template = .none }
        // 淡印 at least half there, so it can be told apart at tile size.
        if m.sign, m.markUse == .veil {
            s.markAutoOpacity = false
            s.signOpacity = max(s.signOpacity, 0.55)
        }
        return s
    }

    /// 导入图片: a picture from Photos as a watermark of its own (a 我的水印), put on the photos.
    private var importTile: some View {
        Button { importing = true } label: {
            VStack(spacing: 5) {
                Image(systemName: "photo.badge.plus")
                    .font(.title3)
                    .foregroundStyle(.primary)
                    .frame(width: 72, height: 54)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .padding(3)
                Text("导入图片").font(.caption2).foregroundStyle(.secondary).frame(width: 78)
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("mark-import")
    }

    /// A picture picked: kept as 我的水印 and put on the photos (only the last one picked, when an earlier one is
    /// still coming down from iCloud).
    private func importPicture(_ item: PhotosPickerItem, ticket: UUID) async {
        defer { if importTicket == ticket { importItem = nil } }
        guard let name = await MarkImport.load(item) else {
            if importTicket == ticket { importFailed = true }
            return
        }
        let saved = SavedMark(name: freeName("图片水印"), mark: .image(name))
        store.settings.savedMarks = [saved] + savedMarks
        if importTicket == ticket { draft.mark = saved.mark }
    }

    @ViewBuilder private var markControls: some View {
        let kind = markKind
        let kit = kind == .kit ? markSignature.markKit : nil
        let use = draft.markUse ?? .quiet
        switch markTabShown {
        case .look: markLookControls(kind: kind, kit: kit, use: use)
        case .effects: markEffectControls
        case .place:
            let orientation = markOrientation
            let placement = draft.placement(for: orientation)
            placeGrid(Binding(get: { placement.place }, set: { draft.setPlacement(MarkPlacement(place: $0), for: orientation) }),
                      id: "sign", frame: true, bands: true, free: placement.center != nil, orientation: orientation)
        case .content: markContentControls(kind: kind, kit: kit, use: use)
        }
    }

    @ViewBuilder private var photoMarkControls: some View {
        slider("大小", value: $draft.signSize, in: 0.01...1, id: "mark-size", pct: true) { adjustingMark = $0 }
        let orientation = markOrientation
        let placement = draft.placement(for: orientation)
        placeGrid(Binding(get: { placement.place }, set: { draft.setPlacement(MarkPlacement(place: $0), for: orientation) }),
                  id: "sign", frame: true, bands: true, free: placement.center != nil, orientation: orientation)
    }

    /// 外观: size, opacity, color, and the lettering's weight and spacing (a kit's wordmark, the name).
    @ViewBuilder private func markLookControls(kind: SignatureSource.Kind, kit: MarkKit?, use: MarkUse) -> some View {
        let look = displayedLook(draft.markLook, hasKit: kit != nil)
        let autoOpacity = look != .original && (draft.markAutoOpacity ?? (kit != nil))
        slider("大小", value: $draft.signSize, in: 0.01...1, id: "mark-size", pct: true) { adjustingMark = $0 }
        HStack(spacing: 10) {
            Text("不透明度").font(.subheadline).frame(width: 64, alignment: .leading)
            Slider(value: Binding(get: { draft.signOpacity }, set: { draft.signOpacity = $0; draft.markAutoOpacity = false }), in: 0...1, onEditingChanged: { editing in
                adjustingMark = editing
                if editing { draft.markAutoOpacity = false }
            })
                .accessibilityIdentifier("mark-opacity")
                .opacity(autoOpacity ? 0.45 : 1)
            // One slot as wide as the other sliders' values, so they all line up: 自动 while on; once the slider is
            // moved, the percentage, which goes back to 自动 when tapped.
            Group {
                if look == .original {
                    Text(draft.signOpacity, format: .percent.precision(.fractionLength(0)))
                        .font(.caption).foregroundStyle(.secondary).numbers()
                } else {
                    Button { draft.markAutoOpacity = true } label: {
                        Group {
                            if autoOpacity {
                                Text("自动")
                            } else {
                                Text(draft.signOpacity, format: .percent.precision(.fractionLength(0)))
                            }
                        }
                        .font(.footnote.weight(autoOpacity ? .semibold : .regular))
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .foregroundStyle(autoOpacity ? Color.black : Color.primary)
                        .background(autoOpacity ? Color.white : Color.white.opacity(0.1), in: .capsule)
                        .numbers()
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("自动")
                    .accessibilityAddTraits(autoOpacity ? .isSelected : [])
                    .accessibilityIdentifier("mark-opacity-auto")
                }
            }
            .frame(width: 52, alignment: .trailing)
        }
        markColors(look: look, hasKit: kit != nil)
        if kit != nil ? use != .leaf : kind == .text {
            slider("主标粗细", value: Binding(get: { draft.wordWeight ?? 0 }, set: { draft.wordWeight = $0 }),
                   in: -1...1, id: "mark-word-weight", signed: true) { adjustingMark = $0 }
        }
        if kit.map({ use != .leaf && MarkKits.supportsWordTracking($0) }) ?? (kind == .text) {
            slider("主标字距", value: Binding(get: { draft.wordTracking ?? 0 }, set: { draft.wordTracking = $0 }),
                   in: -0.12...0.65, id: "mark-word-tracking", signed: true) { adjustingMark = $0 }
        }
    }

    /// 内容: the name (a signature in type); the brand, camera and parameters (a camera brand watermark); a kit's
    /// tiny line under the wordmark (副标) and the credit for who else made the photo.
    @ViewBuilder private func markContentControls(kind: SignatureSource.Kind, kit: MarkKit?, use: MarkUse) -> some View {
        switch kind {
        case .text:
            fieldLine("文字", placeholder: "你的名字", text: $signatureText, id: "mark-text")
            if nameMissing {
                Text("填写名字后，签名显示在照片上。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("mark-text-note")
            }
        case .brand:
            brandMarkControls
        case .kit:
            if let kit, use.part == .lockup {
                BrandToggle("副标", isOn: Binding(get: { draft.markTiny != "" }, set: { draft.markTiny = $0 ? nil : "" }))
                    .font(.subheadline)
                    .accessibilityIdentifier("mark-tiny-toggle")
                if draft.markTiny != "" {
                    let fallback = MarkRequest.defaultCaption(kit, use: use)
                    let caption = draft.markTiny ?? fallback
                    let withYear = caption.contains("{year}")
                    fieldLine("文字", placeholder: Self.words(fallback), text: Binding(get: { draft.markTiny.map(Self.words) ?? "" }, set: { typed in
                        let w = typed.trimmingCharacters(in: .whitespaces)
                        let full = (w.isEmpty ? Self.words(fallback) : w) + (withYear ? " · {year}" : "")
                        draft.markTiny = full == fallback ? nil : full
                    }), id: "mark-tiny", capitals: true)
                    BrandToggle("带年份", isOn: Binding(get: { withYear }, set: { on in
                        let full = Self.words(caption) + (on ? " · {year}" : "")
                        draft.markTiny = full == fallback ? nil : full
                    }))
                    .font(.subheadline)
                    .accessibilityIdentifier("mark-tiny-year")
                    // 落款 keeps its own size of the tiny line; 封面 and 淡印 share one.
                    slider("副标大小", value: Binding(get: { draft.captionHeight(for: use) ?? kit.type.tiny_cap },
                                                   set: { if use == .quiet { draft.quietCaptionHeight = $0 } else { draft.markCaptionHeight = $0 } }),
                           in: FrameStyle.quietCaptionRange, id: "mark-caption-size", pct: true) { adjustingMark = $0 }
                    slider("副标粗细", value: Binding(get: { draft.captionWeight ?? 0 }, set: { draft.captionWeight = $0 }),
                           in: -1...1, id: "mark-caption-weight", signed: true) { adjustingMark = $0 }
                    slider("副标字距", value: Binding(get: { draft.captionTracking ?? 0 }, set: { draft.captionTracking = $0 }),
                           in: -0.6...1.2, id: "mark-caption-tracking", signed: true) { adjustingMark = $0 }
                }
            }
            if kit != nil, use.part != .leaf {
                fieldLine("合作署名", placeholder: "名字", text: Binding(get: { draft.markWith ?? "" }, set: { draft.markWith = $0.isEmpty ? nil : $0 }),
                          id: "mark-with", capitals: true)
                if !(draft.markWith ?? "").isEmpty {
                    fieldLine("角色", placeholder: "如 MODEL", text: Binding(get: { draft.markRole ?? "" }, set: { draft.markRole = $0.isEmpty ? nil : $0 }),
                              id: "mark-role", capitals: true)
                }
            }
        case .image:
            EmptyView()
        }
    }

    /// A camera brand watermark: which brand (自动 reads it from the camera typed in, else the photo), the camera (a
    /// scan carries the scanner's name, so the real one can be typed; the frame's 相机 is the same fact), and whether
    /// the parameters show. Brand and parameters are the watermark's own: the frame's stay as they are.
    @ViewBuilder private var brandMarkControls: some View {
        let layout = BrandLayout(rawValue: draft.signatureSource?.id ?? "") ?? .logo
        HStack(spacing: 8) {
            Text("品牌").font(.subheadline).frame(width: 64, alignment: .leading)
            chipRow {
                chip("自动", on: draft.markBrand == nil, id: "mark-brand-auto") { draft.markBrand = nil }
                ForEach(BrandMark.all) { b in
                    chip(b.text, on: draft.markBrand == b.id, id: "mark-brand-id-\(b.id)") { draft.markBrand = b.id }
                }
            }
        }
        fieldLine("相机", placeholder: FrameFields.cameraName(make: exif.make, model: exif.model) ?? "型号", text: $draft.manual.camera,
                  id: "mark-camera")
        if layout != .logo {
            BrandToggle("参数", isOn: Binding(get: { draft.markParams ?? false }, set: { draft.markParams = $0 }))
                .font(.subheadline)
                .accessibilityIdentifier("mark-params")
        }
    }

    /// A labelled text field in the editor's one style (dark fill, rounded).
    private func fieldLine(_ label: String, placeholder: String, text: Binding<String>, id: String, capitals: Bool = false) -> some View {
        HStack(spacing: 10) {
            Text(label).font(.subheadline).frame(width: 64, alignment: .leading)
            TextField(placeholder, text: text)
                .font(.subheadline)
                .textInputAutocapitalization(capitals ? .characters : .never)
                .autocorrectionDisabled()
                .submitLabel(.done)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(PF.fill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .accessibilityLabel(label)
                .accessibilityIdentifier(id)
        }
    }

    @ViewBuilder
    private func chipRow<Content: View>(leading: Bool = false, @ViewBuilder _ content: () -> Content) -> some View {
        if Dev.isMac {
            // A container, as the scroll view is: an identifier on the row (mark-color-options) stays the row's and
            // the chips keep their own.
            ChipFlow(spacing: 8) { content() }
                .accessibilityElement(children: .contain)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) { content() }
                    .padding(.leading, leading ? 16 : 0)
                    .padding(.trailing, 16)
            }
            .padding(.leading, leading ? -16 : 0)
            .padding(.trailing, -16)
        }
    }

    /// A tiny line's words without the year a kit writes as {year}.
    private static func words(_ line: String) -> String {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·"))
        return line.replacingOccurrences(of: "{year}", with: "").trimmingCharacters(in: separators)
    }

    private func displayedLook(_ look: MarkLook?, hasKit: Bool) -> MarkLook {
        if hasKit {
            return look == .original ? .auto : (look ?? .auto)
        }
        return look ?? .original
    }

    /// 颜色: the plain inks, any other color from the system picker right after them, then the looks with a ground or
    /// a finish of their own.
    private func markColors(look: MarkLook, hasKit: Bool) -> some View {
        let plain: [MarkLook] = hasKit ? [.auto, .white, .dark] : [.original, .auto, .white, .dark]
        let finishes: [MarkLook] = [.box, .tint, .glass, .metal]
        return HStack(spacing: 8) {
            Text("颜色").font(.subheadline).frame(width: 64, alignment: .leading)
            chipRow {
                ForEach(plain) { choice in
                    chip(choice.label, on: look == choice, id: "mark-look-\(choice.rawValue)") { pickLook(choice) }
                }
                colorWell(draft.markColor ?? lastPickedColor, on: look == .color, id: "mark-look-color") { hex in
                    draft.markColor = hex
                    draft.markLook = .color
                }
                ForEach(finishes) { choice in
                    chip(choice.label, on: look == choice, id: "mark-look-\(choice.rawValue)") { pickLook(choice) }
                }
            }
            .accessibilityIdentifier("mark-color-options")
        }
    }

    /// A look other than 自选 drops the picked color from the watermark (it would otherwise be saved as a difference
    /// that shows nowhere); the picker still opens on it. In 样式 a look picked is every photo's, the one picked
    /// already too (a photo with a color of its own takes it).
    private func pickLook(_ choice: MarkLook) {
        if !isPhoto { touched.insert(.look) }
        if choice != .color, let picked = draft.markColor {
            lastPickedColor = picked
            draft.markColor = nil
        }
        draft.markLook = choice
    }

    @ViewBuilder private var markEffectControls: some View {
        let fx = draft.markEffects ?? MarkEffects()
        let open = openEffect(fx)
        effectColors("阴影", part: .shadow, color: fx.shadow?.color, open: open) { setEffect(\.shadow, part: .shadow, color: $0) }
        if open == .shadow {
            slider("不透明度", value: effect(\.shadow, \.opacity), in: 0...1, id: "mark-shadow-opacity", pct: true) { adjustingMark = $0 }
            slider("粗细", value: effect(\.shadow, \.spread), in: 0...1, id: "mark-shadow-spread") { adjustingMark = $0 }
            slider("模糊", value: effect(\.shadow, \.blur), in: 0...1, id: "mark-shadow-blur") { adjustingMark = $0 }
            slider("距离", value: effect(\.shadow, \.distance), in: 0...1, id: "mark-shadow-distance") { adjustingMark = $0 }
            slider("角度", value: effect(\.shadow, \.angle), in: -180...180, id: "mark-shadow-angle", degrees: true) { adjustingMark = $0 }
        }
        effectColors("描边", part: .stroke, color: fx.stroke?.color, open: open) { setEffect(\.stroke, part: .stroke, color: $0) }
            .padding(.top, open == .shadow ? 6 : 0)
        if open == .stroke {
            slider("粗细", value: effect(\.stroke, \.width), in: 0...1, id: "mark-stroke-width") { adjustingMark = $0 }
            slider("不透明度", value: effect(\.stroke, \.opacity), in: 0...1, id: "mark-stroke-opacity", pct: true) { adjustingMark = $0 }
        }
        effectColors("背景", part: .plate, color: fx.plate?.color, open: open) { setEffect(\.plate, part: .plate, color: $0) }
            .padding(.top, open == .stroke ? 6 : 0)
        if open == .plate {
            slider("不透明度", value: effect(\.plate, \.opacity), in: 0...1, id: "mark-plate-opacity", pct: true) { adjustingMark = $0 }
            slider("圆角", value: effect(\.plate, \.radius), in: 0...1, id: "mark-plate-radius") { adjustingMark = $0 }
            slider("边距", value: effect(\.plate, \.padding), in: 0...1, id: "mark-plate-padding") { adjustingMark = $0 }
        }
    }

    /// The effect whose sliders show: the one being set if it is on, else the first that is on.
    private func openEffect(_ fx: MarkEffects) -> EffectPart? {
        let on: [EffectPart] = [fx.shadow != nil ? .shadow : nil, fx.stroke != nil ? .stroke : nil, fx.plate != nil ? .plate : nil].compactMap { $0 }
        if let settingEffect, on.contains(settingEffect) { return settingEffect }
        return on.first
    }

    /// One effect's name and colors: 无 (off), 自动 (against the letters), 黑色, 白色, and any other from the system
    /// picker. The name of one that is on but folded opens its sliders.
    private func effectColors(_ label: String, part: EffectPart, color: String?, open: EffectPart?,
                              set: @escaping (String?) -> Void) -> some View {
        let id = "mark-\(part.rawValue)"
        let named = [("黑色", "#000000", "black"), ("白色", "#FFFFFF", "white")]
        let other = color.map { c in c != MarkEffects.auto && !named.contains { $0.1 == c.uppercased() } } ?? false
        let folded = color != nil && open != part
        return HStack(spacing: 8) {
            Button { settingEffect = part } label: {
                HStack(spacing: 3) {
                    Text(label).font(.subheadline)
                    if folded { Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.secondary) }
                }
                .frame(width: 64, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .accessibilityLabel(label)
            .accessibilityIdentifier("\(id)-name")
            chipRow {
                chip("无", on: color == nil, id: "\(id)-none") { set(nil) }
                chip("自动", on: color == MarkEffects.auto, id: "\(id)-auto") { set(MarkEffects.auto) }
                ForEach(named, id: \.1) { name, hex, key in
                    chip(name, on: color?.uppercased() == hex, id: "\(id)-\(key)") { set(hex) }
                }
                colorWell(other ? color : pickedEffectColors[part], on: other, id: "\(id)-color") { set($0) }
            }
        }
    }

    /// Any color, from the system picker (grid, spectrum, sliders, eyedropper), as a quiet swatch among the chips: a thin
    /// ring of hues, filled and ringed white while its color is the one in use. The picker opens on `hex` (the color
    /// last picked here), else on white.
    private func colorWell(_ hex: String?, on: Bool, id: String, set: @escaping (String) -> Void) -> some View {
        ZStack {
            // The system picker takes the tap; what shows is the swatch over it.
            ColorPicker("其他颜色", selection: Binding(get: { Color(uiColor: UIColor(hex: hex ?? "#FFFFFF")) }, set: { set(Self.hex($0)) }),
                        supportsOpacity: false)
                .labelsHidden()
                .opacity(0.02)
                // The Mac's well is a 48x24 capsule: kept to the swatch, not a faint bar out of its sides on a dark page.
                .frame(width: 30, height: 30)
                .clipShape(Circle())
                .accessibilityLabel("其他颜色")
                .accessibilityAddTraits(on ? .isSelected : [])
                .accessibilityIdentifier(id)
            Group {
                if on, let hex {
                    Circle().fill(Color(uiColor: UIColor(hex: hex)))
                        .frame(width: 18, height: 18)
                        .overlay { Circle().strokeBorder(Color.black.opacity(0.35), lineWidth: 0.5) }
                        .padding(3)
                        .overlay { Circle().strokeBorder(Color.white, lineWidth: 2) }
                } else {
                    Circle().strokeBorder(AngularGradient(colors: [.red, .yellow, .green, .cyan, .blue, .purple, .red], center: .center),
                                          lineWidth: 2.5)
                        .frame(width: 20, height: 20)
                        .opacity(0.75)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .frame(width: 30, height: 30)
    }

    /// "#RRGGBB" for a picked color (sRGB, clamped).
    private static func hex(_ color: Color) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        UIColor(color).getRed(&r, green: &g, blue: &b, alpha: &a)
        func byte(_ v: CGFloat) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(r), byte(g), byte(b))
    }

    private func setEffect<P: MarkEffectPart>(_ part: WritableKeyPath<MarkEffects, P?>, part which: EffectPart, color: String?) {
        if !isPhoto { touched.insert(.effects) }
        var e = draft.markEffects ?? MarkEffects()
        if let old = e[keyPath: part]?.color, Self.isPicked(old) { pickedEffectColors[which] = old }
        if let color {
            var p = e[keyPath: part] ?? parkedEffects[keyPath: part] ?? P()
            p.color = color
            e[keyPath: part] = p
            settingEffect = which
            if Self.isPicked(color) { pickedEffectColors[which] = color }
        } else {
            if let current = e[keyPath: part] { parkedEffects[keyPath: part] = current }
            e[keyPath: part] = nil
        }
        draft.markEffects = e.isEmpty ? nil : e
    }

    /// A color from the system picker, not one of the chips.
    private static func isPicked(_ color: String) -> Bool {
        color != MarkEffects.auto && color.uppercased() != "#000000" && color.uppercased() != "#FFFFFF"
    }

    /// One setting of an effect that is on.
    private func effect<P: MarkEffectPart>(_ part: WritableKeyPath<MarkEffects, P?>, _ value: WritableKeyPath<P, Double>) -> Binding<Double> {
        Binding(get: { (draft.markEffects?[keyPath: part] ?? P())[keyPath: value] },
                set: { v in
                    var e = draft.markEffects ?? MarkEffects()
                    var p = e[keyPath: part] ?? P()
                    p[keyPath: value] = v
                    e[keyPath: part] = p
                    draft.markEffects = e
                })
    }

    // MARK: controls

    /// `pct`: the value as a percentage (sizes); `signed`: as -15 / 0 / +8 (weight and spacing either side of the
    /// lettering's own); `degrees`: as -60°; else 0…100 along the range.
    private func slider(_ label: String, value: Binding<Double>, in range: ClosedRange<Double>, id: String? = nil, pct: Bool = false,
                        signed: Bool = false, degrees: Bool = false, onEditingChanged: @escaping (Bool) -> Void = { _ in }) -> some View {
        HStack(spacing: 10) {
            Text(label).font(.subheadline).frame(width: 64, alignment: .leading)
            Slider(value: value, in: range, onEditingChanged: onEditingChanged)
                .accessibilityIdentifier(id ?? "slider-\(label)")
            Text(signed ? Self.signedText(value.wrappedValue)
                 : degrees ? "\(Int(value.wrappedValue.rounded()))°"
                 : pct ? value.wrappedValue.formatted(.percent.precision(.fractionLength(0...1)))
                 : "\(Int((value.wrappedValue - range.lowerBound) / (range.upperBound - range.lowerBound) * 100))")
                .font(.caption).foregroundStyle(.secondary).numbers()
                .lineLimit(1).minimumScaleFactor(0.8)
                .frame(width: 52, alignment: .trailing)
        }
    }

    /// Nine spots on the photo (and, for the signature, the border under it).
    private func placeGrid(_ place: Binding<SignPlace>, id: String, frame: Bool, bands: Bool = false, free: Bool = false,
                           orientation: MarkOrientation? = nil) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Text("位置").font(.subheadline).frame(width: 64, alignment: .leading)
                .accessibilityIdentifier("\(id)-place-label")
            VStack(spacing: 4) {
                ForEach(0..<3, id: \.self) { r in
                    HStack(spacing: 4) {
                        ForEach(SignPlace.grid[r]) { p in
                            Button { place.wrappedValue = p } label: {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(!free && place.wrappedValue == p ? Color.white : Color.white.opacity(0.12))
                                    .frame(width: orientation == .portrait ? 21 : 30, height: orientation == .landscape ? 17 : orientation == nil ? 20 : 28)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(p.label)
                            .accessibilityAddTraits(!free && place.wrappedValue == p ? .isSelected : [])
                            .accessibilityIdentifier("\(id)-\(p.rawValue)")
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                if frame {
                    chip("边框里", on: !free && place.wrappedValue == .frame, id: "\(id)-frame") { place.wrappedValue = .frame }
                }
                if bands {
                    HStack(spacing: 6) {
                        chip("偏上", on: !free && place.wrappedValue == .upper, id: "\(id)-upper") { place.wrappedValue = .upper }
                        chip("偏下", on: !free && place.wrappedValue == .lower, id: "\(id)-lower") { place.wrappedValue = .lower }
                    }
                    chip("避开主体", on: !free && place.wrappedValue == .auto, id: "\(id)-auto") { place.wrappedValue = .auto }
                }
            }
        }
    }

    private func colorRow(_ label: String, hex: Binding<String>, swatches: [String], id: String, auto: Bool = false) -> some View {
        HStack(spacing: 8) {
            Text(label).font(.subheadline).frame(width: 64, alignment: .leading)
            if auto {
                Button { hex.wrappedValue = FrameStyle.autoColor } label: {
                    Circle().fill(AngularGradient(colors: [.red, .orange, .yellow, .green, .blue, .purple, .red], center: .center))
                        .frame(width: 24, height: 24)
                        .overlay { Circle().strokeBorder(hex.wrappedValue == FrameStyle.autoColor ? Color.accentColor : Color.white.opacity(0.25), lineWidth: hex.wrappedValue == FrameStyle.autoColor ? 2.5 : 1) }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("从照片取色")
                .accessibilityIdentifier("\(id)-auto")
            }
            ForEach(swatches, id: \.self) { h in
                Button { hex.wrappedValue = h } label: {
                    Circle().fill(Color(uiColor: UIColor(hex: h)))
                        .frame(width: 24, height: 24)
                        .overlay { Circle().strokeBorder(hex.wrappedValue.uppercased() == h ? Color.accentColor : Color.white.opacity(0.25), lineWidth: hex.wrappedValue.uppercased() == h ? 2.5 : 1) }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(h)
            }
            // The quiet swatch of the effect rows, not the bare system well: on the Mac that is a capsule of the color in
            // use, an empty-looking dark bar after the 背景 circles.
            let picked = hex.wrappedValue != FrameStyle.autoColor && !swatches.contains(hex.wrappedValue.uppercased())
            colorWell(hex.wrappedValue == FrameStyle.autoColor ? "#8A8580" : hex.wrappedValue, on: picked, id: "color-\(id)") {
                hex.wrappedValue = $0
            }
        }
    }

    /// -0.15 → "-15", 0.08 → "+8", 0 → "0".
    static func signedText(_ v: Double) -> String {
        let n = Int((v * 100).rounded())
        return n > 0 ? "+\(n)" : "\(n)"
    }

    private func chip(_ label: String, on: Bool, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.footnote.weight(on ? .semibold : .regular))
                .padding(.horizontal, 12).padding(.vertical, 6)
                .foregroundStyle(on ? Color.black : Color.primary)
                .background(on ? Color.white : Color.white.opacity(0.1), in: .capsule)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier(id)
    }

    // MARK: actions

    /// 完成: the look on the post and the drafts sharing it; 调这张: what this photo sets its own way (its frame and the
    /// parts of its watermark that differ from the post's, its 比例 when not the post's).
    private func apply() {
        if let photo {
            // Only its watermark's size and position are a photo's own (the rest is the post's for every photo). Each
            // draft sharing the look takes what was changed here on its own record (`Project.setPhotoLook`): its own
            // frame, and apart from it the facts typed for this photo only, so neither holds the other.
            let frame = draft.frameOnly == base.frameOnly ? nil : draft.frameOnly
            let shape = ownShape == (base.canvas ?? .original) ? nil : ownShape
            var parts: Set<Store.PhotoPart> = []
            if revertedMark || !markChanged.isEmpty { parts.insert(.mark) }
            if draft.frameOnly != opened.frameOnly { parts.insert(.frame) }
            if draft.manual != opened.manual { parts.insert(.facts) }
            if ownShape != openedShape { parts.insert(.shape) }
            store.setPhotoLook(pid, postID, photo: photo, mark: draft.mark, changed: markChanged, reverted: revertedMark,
                               frame: frame, facts: (draft.manual, opened.manual, base.manual), shape: shape, parts: parts)
        } else {
            save()
        }
        let others = joinedOthers
        dismiss()
        if others > 0 { toaster.show("已应用到另外 \(others) 条发布稿") }
    }

    /// 设为项目共用样式, once saved: how many other drafts took this look.
    private var joinedOthers: Int {
        guard sharing, let p = store.project(pid) else { return 0 }
        return p.lookDrafts(of: postID).count - 1
    }

    /// Writes the draft to the post and the drafts sharing its look (the single photos' old colors and positions as
    /// they were). What single photos set (调整此张) is written only after 恢复项目共用样式: otherwise each draft keeps
    /// its own, so an older copy here never overwrites what another draft set since.
    private func save() {
        commitSignature()
        // What was set here reaches every photo: their own settings of it go.
        store.setPostStyle(pid, postID, draft, looks: photoLooks, places: photoPlaces, marks: restored ? photoMarks : nil,
                           frames: restored ? photoFrames : nil, facts: restored ? photoFacts : nil, own: own, join: sharing,
                           follow: touched, followFrame: touchedFrame)
    }

    /// The name typed for a signature in type goes to 设置 (it is every post's).
    private func commitSignature() {
        if signatureText != store.settings.signature.text { store.settings.signature.text = signatureText }
    }

    /// 应用到其他发布稿: this post gets the draft as 完成 would give it, and `picked` get it too (each keeping its own
    /// 比例, typed-in facts and single-photo settings).
    private func spread(to picked: Set<UUID>) {
        guard !picked.isEmpty else { return }
        save()
        var n = joinedOthers
        store.update(pid) { p in n += p.applyStyle(draft, toPosts: picked) }
        dismiss()
        toaster.show("已应用到另外 \(n) 条发布稿")
    }

    /// A short name that says what it is: "极简白边 3:4 封面"; a watermark: "落款".
    private var suggestedName: String {
        var parts = [draft.template == .none ? "无边框" : draft.template.short]
        if draft.canvas != nil { parts.append(draft.shapeLabel) }
        if draft.mark.sign { parts.append(markLabel(draft.mark)) }
        return parts.joined(separator: " ")
    }

    private var suggestedMarkName: String { freeName(markLabel(draft.mark)) }

    /// `base`, or "base 2", "base 3"… when 我的水印 has it already.
    private func freeName(_ base: String) -> String {
        let taken = Set(savedMarks.map(\.name))
        guard taken.contains(base) else { return base }
        return (2...99).lazy.map { "\(base) \($0)" }.first { !taken.contains($0) } ?? base
    }

    /// What a watermark is called: its 我的水印 name, else its template's ("落款", "手写签名", "品牌型号", "图片水印").
    private func markLabel(_ m: MarkSettings) -> String {
        if let saved = savedMarks.first(where: { $0.mark == m }) { return saved.name }
        return m.label(store.settings.signature.source)
    }

    private func startSaving(_ what: Naming) {
        newName = what == .mark ? suggestedMarkName : suggestedName
        naming = what
    }

    /// Saves the draft first in 我的模板 (frame, watermark and 比例 together) and shows it there, selected.
    private func saveTemplate() {
        let n = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        store.settings.savedStyles = [draft.savedTemplate(named: n.isEmpty ? suggestedName : n)] + saved
        withAnimation(.snappy(duration: 0.2)) { tab = .templates }
    }

    /// Saves the watermark alone first in 我的水印.
    private func saveMark() {
        let n = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        var m = draft.mark
        m.sign = true
        store.settings.savedMarks = [SavedMark(name: n.isEmpty ? suggestedMarkName : n, mark: m)] + savedMarks
    }

    private func rename() {
        let n = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        defer {
            renaming = nil
            renamingMark = nil
        }
        guard !n.isEmpty else { return }
        if let s = renaming {
            store.settings.savedStyles = saved.map { t in
                guard t.id == s.id else { return t }
                var r = t
                r.name = n
                return r
            }
        } else if let m = renamingMark {
            store.settings.savedMarks = savedMarks.map { t in
                guard t.id == m.id else { return t }
                var r = t
                r.name = n
                return r
            }
        }
    }

    /// The saved template takes the draft's look, keeping its name and place in the list.
    private func updateTemplate(_ s: FrameStyle) {
        var t = draft.savedTemplate(named: s.name ?? suggestedName)
        t.id = s.id
        store.settings.savedStyles = saved.map { $0.id == s.id ? t : $0 }
    }

    /// The saved watermark takes the draft's, keeping its name and place in the list.
    private func updateMark(_ m: SavedMark) {
        var mark = draft.mark
        mark.sign = true
        store.settings.savedMarks = savedMarks.map { $0.id == m.id ? SavedMark(id: m.id, name: m.name, mark: mark) : $0 }
    }
}

extension FrameStyle {
    /// The template's default look, keeping what describes the photos (fields, brand, signature) and the 比例.
    func withDefaults(of t: FrameTemplate, keeping k: FrameStyle) -> FrameStyle {
        var s = FrameStyle.preset(t)
        s.manual = k.manual
        s.show = k.show
        s.brand = k.brand
        s.sign = k.sign || t == .signature
        s.signPlace = k.signPlace
        s.custom = k.custom
        s.canvas = k.canvas
        return s
    }
}

/// 应用到其他发布稿: the project's other posts, to tick the ones that take this style (drafts first, by collection). The
/// drafts sharing this one's look are left out: 应用 changes them anyway.
private struct SpreadSheet: View {
    let project: Project
    let current: UUID
    /// 这条单独调 is on in the editor: the project's other drafts do not take the look by themselves.
    let own: Bool
    let onApply: (Set<UUID>) -> Void
    @EnvironmentObject private var store: Store
    @Environment(\.dismiss) private var dismiss
    @State private var picked: Set<UUID> = []

    /// The other 发布稿, each as its first platform's post, that do not share this one's look already (this draft's own
    /// platforms share it by being one draft) and have a platform the look can still reach (one that went out keeps what
    /// went out).
    static func others(_ project: Project, _ post: Post, own: Bool) -> [Post] {
        let shares = post.isDraft && !own
        return project.drafts.filter { $0.id != post.draftID && $0.clip == nil && !(shares && $0.sharesLook) && $0.targets.contains { !$0.frozen } }
            .compactMap { d in d.posts().first { $0.frozen != true } }.sortedForRow
    }

    /// "小红书 · 抖音 · 朋友圈": where the 发布稿 goes.
    private func platformsText(_ post: Post) -> String {
        (project.draft(of: post.id)?.posts().map(\.platform.label) ?? [post.platform.label]).joined(separator: " · ")
    }

    var body: some View {
        let others = project.post(current).map { Self.others(project, $0, own: own) } ?? []
        let all = !others.isEmpty && picked.count == others.count
        let source = store.settings.signature.source
        NavigationStack {
            List {
                Section {
                    ForEach(others) { post in
                        Button {
                            if picked.contains(post.id) { picked.remove(post.id) } else { picked.insert(post.id) }
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(project.collection(post.cid)?.name ?? project.name).foregroundStyle(.primary).lineLimit(1)
                                        Text(platformsText(post)).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Text("\(project.draft(of: post.id)?.ids.count ?? post.ids.count) 张 · " + post.styleNow.summary(source, shape: false))
                                        .font(.footnote).foregroundStyle(.secondary).numbers().lineLimit(1)
                                }
                                Spacer()
                                Image(systemName: picked.contains(post.id) ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(picked.contains(post.id) ? Color.accentColor : Color.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .accessibilityAddTraits(picked.contains(post.id) ? .isSelected : [])
                        .accessibilityIdentifier("spread-\(others.firstIndex(of: post) ?? 0)")
                    }
                } header: {
                    HStack {
                        Text("\(others.count) 条发布稿").numbers()
                        Spacer()
                        Button(all ? "全不选" : "全选") { picked = all ? [] : Set(others.map(\.id)) }
                            .font(.footnote)
                            .accessibilityIdentifier("spread-all")
                    }
                }
            }
            .navigationTitle("应用到其他发布稿")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(picked.isEmpty ? "应用" : "应用到 \(picked.count) 条") {
                        onApply(picked)
                        dismiss()
                    }
                    .disabled(picked.isEmpty)
                    .accessibilityIdentifier("spread-apply")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// One photo drawn with a style. Keeps the last image on screen while the next one renders.
struct StyleRender: View {
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var store: Store
    let item: PItem
    let style: FrameStyle
    let canvas: CanvasSpec
    var long: CGFloat = 1200
    var frame: Int?
    /// Thumbnails: no spinner.
    var quiet = false
    /// The signature to draw (the editor's, with the name being typed); nil: the app's.
    var signature: SignatureSettings?
    @State private var image: UIImage?

    private var key: Int {
        var h = Hasher()
        h.combine(item.id)
        h.combine(item.editKey)
        h.combine(style)
        h.combine(canvas)
        h.combine(frame)
        h.combine(Int(long))
        h.combine((signature ?? store.settings.signature).cacheKey)
        return h.finalize()
    }

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else if !quiet {
                ProgressView()
            } else {
                PF.fill
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: key) {
            if image != nil { try? await Task.sleep(for: .milliseconds(40)) }
            if Task.isCancelled { return }
            let img = await PreviewCache.shared.styleImage(item: item, style: style, canvas: canvas, signature: signature ?? store.settings.signature,
                                                           long: long, frame: frame, library: library)
            if Task.isCancelled { return }
            if let img { image = img }
        }
    }
}

/// Opens the style editor over whatever is on screen (for routes that cannot add a modifier, e.g. DemoSeed).
enum StyleEditorPresenter {
    @MainActor
    static func present(pid: UUID, postID: UUID, store: Store, library: PhotoLibrary) async {
        weak var presented: UIViewController?
        let editor = StyleEditor(pid: pid, postID: postID, onClose: { presented?.dismiss(animated: true) })
        // Its toasts land under the full-screen editor here, where nothing shows them.
        let host = UIHostingController(rootView: editor.environmentObject(store).environmentObject(library).environmentObject(Toaster()))
        host.modalPresentationStyle = .fullScreen
        host.overrideUserInterfaceStyle = .dark
        presented = host
        // The screen underneath may still be animating in; try until the editor is up.
        for _ in 0..<20 {
            if host.presentingViewController != nil { return }
            if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
               var top = scene.keyWindow?.rootViewController ?? scene.windows.first?.rootViewController {
                while let next = top.presentedViewController, next !== host { top = next }
                if top.presentedViewController == nil, !top.isBeingPresented, !top.isBeingDismissed {
                    top.present(host, animated: true)
                }
            }
            try? await Task.sleep(for: .milliseconds(700))
        }
    }
}

/// Chips laid out as words are: on along the line, then onto the next (the Mac's style column). Its center is the first
/// line's, so the label in front of it (颜色, 字体) sits on that line.
private struct ChipFlow: Layout {
    var spacing: CGFloat = 8

    private func lines(_ width: CGFloat, _ subviews: Subviews) -> [[(index: Int, size: CGSize)]] {
        var lines: [[(index: Int, size: CGSize)]] = [[]]
        var x: CGFloat = 0
        for (i, s) in subviews.enumerated() {
            let size = s.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                lines.append([])
                x = 0
            }
            lines[lines.count - 1].append((i, size))
            x += size.width + spacing
        }
        return lines
    }

    private func height(_ line: [(index: Int, size: CGSize)]) -> CGFloat { line.map(\.size.height).max() ?? 0 }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let given = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let ls = lines(given ?? .infinity, subviews)
        let widest = ls.map { l in l.map(\.size.width).reduce(0, +) + spacing * CGFloat(max(0, l.count - 1)) }.max() ?? 0
        let tall = ls.map(height).reduce(0, +) + spacing * CGFloat(max(0, ls.count - 1))
        return CGSize(width: given ?? widest, height: tall)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for l in lines(bounds.width, subviews) {
            let h = height(l)
            var x = bounds.minX
            for (i, size) in l {
                subviews[i].place(at: CGPoint(x: x, y: y + (h - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += h + spacing
        }
    }

    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews,
                           cache: inout ()) -> CGFloat? {
        guard guide == .center, let first = lines(bounds.width, subviews).first else { return nil }
        return bounds.minY + height(first) / 2
    }
}
