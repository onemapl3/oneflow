#if targetEnvironment(macCatalyst)
import SwiftUI
import UIKit


/// The editor's colours (dark): design §六, the app's accent (#FF6B3D in the dark) and theme colour (`PF.track`).
enum MacEditLook {
    static let canvas = Color(hex: 0x141414)
    static let bar = Color(hex: 0x1E1E1E)
    static let panel = Color(hex: 0x232323)
    static let field = Color(hex: 0x2E2E2E)
    static let text = Color(hex: 0xF2F2F2)
    static let sub = Color(hex: 0x9B9B9B)
    static let zero = Color(hex: 0x6B6B6B)
    static let track = Color(hex: 0x3A3A3A)
}

/// A number box in the panel: one per slider, and 拉直.
enum EditField: Hashable {
    case key(AdjustKey)
    case geometry(GeometryAxis)
}

/// Light, colour and the crop together: one step of undo.
struct EditState: Equatable {
    var adjust: Adjust
    var geo: Geo
}

/// The panel's rows, where they are, for the wheel (kept out of SwiftUI's state: they change as the panel scrolls).
final class WheelTargets {
    var frames: [EditField: CGRect] = [:]
}

struct MacPhotoEditor: View {
    let pid: UUID
    let id: String
    var startTab: EditTab = .adjust
    var onSave: (Bool) -> Void = { _ in }

    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(\.dismiss) private var dismiss
    @StateObject private var preview: EditPreview
    @ObservedObject private var clipboard = EditClipboard.shared
    @State private var tab: EditTab
    @State private var geo = Geo()
    @State private var adjust = Adjust()
    @State private var startGeo = Geo()
    @State private var startAdjust = Adjust()
    @State private var autoOn = false
    @State private var beforeAuto: Adjust?
    @State private var holding = false
    @State private var loaded = false
    @State private var failed = false
    @State private var confirmCancel = false
    @State private var saved = false
    @State private var confirmRevert = false
    @State private var collapsed: Set<String> = ["detail"]
    @State private var copied = false
    // Which number box has the cursor (a UIKit field: SwiftUI's lets the text take ↑↓ first).
    @State private var focus: EditField?
    // Undo: each change is a step; a drag, a run of wheel notches or arrow presses is one. The steps live in an
    // UndoManager that the editor's key view hands out as its own, so ⌘Z, ⇧⌘Z and Edit › Undo (the menu takes the keys
    // before any shortcut of ours) reach it; a number box with the cursor keeps its own typing undo.
    @State private var history = EditHistory()
    @State private var sessionBase: EditState?
    @State private var replay: EditState?
    @State private var burstEnd: Task<Void, Never>?
    // The photo's zoom (调整 only): pinch, ⌘+ ⌘− ⌘0, two fingers to move round it.
    @State private var zoom: CGFloat = 1
    @State private var pan: CGSize = .zero
    @State private var pinchStart: (CGFloat, CGSize) = (1, .zero)
    @State private var wheel = WheelTargets()

    init(pid: UUID, id: String, startTab: EditTab = .adjust, onSave: @escaping (Bool) -> Void = { _ in }) {
        self.pid = pid
        self.id = id
        self.startTab = startTab
        self.onSave = onSave
        _preview = StateObject(wrappedValue: EditPreview(seed: Adjust.seed(id)))
        _tab = State(initialValue: startTab)
    }

    private var state: EditState { EditState(adjust: adjust, geo: geo) }
    private var changed: Bool { geo != startGeo || adjust != startAdjust }
    private var hasEdits: Bool { geo.isEdited || !adjust.changed.isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Rectangle().fill(Color.black).frame(height: 1)
            HStack(spacing: 0) {
                canvas
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(MacEditLook.canvas)
                Rectangle().fill(Color.black).frame(width: 1)
                Group {
                    switch tab {
                    case .adjust: adjustPanel
                    case .crop: cropPanel
                    }
                }
                .frame(width: 300)
                .frame(maxHeight: .infinity)
                .background(MacEditLook.panel)
            }
        }
        .background(MacEditLook.bar.ignoresSafeArea())
        .foregroundStyle(MacEditLook.text)
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(.dark)
        .background {
            KeyHold(key: "m", enabled: tab == .adjust && focus == nil && loaded,
                    active: focus == nil && loaded && !confirmCancel && !confirmRevert,
                    undoManager: history.manager, onEscape: { cancel() }, onReturn: { save() }) { holding = $0 }
        }
        .onDisappear { history.manager.removeAllActions() }
        .macKeys(keys)
        .task { await load() }
        .onChange(of: adjust) { _, a in preview.update(a, geo) }
        .onChange(of: geo.rot) { _, _ in preview.update(adjust, geo) }
        .onChange(of: geo.flipH) { _, _ in preview.update(adjust, geo) }
        .onChange(of: geo.projection) { _, _ in preview.update(adjust, geo) }
        .onChange(of: state) { old, new in record(old, new) }
        .onChange(of: tab) { _, _ in
            focus = nil
            holding = false
            fitZoom()
        }
        .onChange(of: focus) { old, _ in if old != nil { endSession() } }
        .alert("放弃这次的修改？", isPresented: $confirmCancel) {
            Button("放弃修改", role: .destructive) { dismiss() }
            Button("继续编辑", role: .cancel) {}
        }
        .alert("复原所有调整和裁剪？", isPresented: $confirmRevert) {
            Button("复原", role: .destructive) { revertAll() }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: keys

    /// Design §五. Off while a dialog is up; while a number box has the cursor, the box keeps ↩, Esc, Tab and the letters.
    private var keys: [MacKey] {
        let on = loaded && !confirmCancel && !confirmRevert
        let free = on && focus == nil
        return [
            MacKey(title: "完成", key: .return, enabled: free) { save() },
            MacKey(title: "取消", key: .escape, enabled: free) { cancel() },
            MacKey(title: "调整", key: "a", enabled: free) { tab = .adjust },
            MacKey(title: "裁剪", key: "c", enabled: free) { tab = .crop },
            MacKey(title: "横竖互换", key: "x", enabled: free && tab == .crop) { swapOrientation() },
            MacKey(title: "自动", key: "e", modifiers: .command, enabled: free) { runAuto() },
            MacKey(title: "向左旋转 90°", key: "r", modifiers: .command, enabled: free) { withAnimation(.snappy) { geo.rotateCCW() } },
            MacKey(title: "拷贝调整", key: "c", modifiers: [.command, .shift], enabled: free && canCopy) { copyAdjust() },
            MacKey(title: "粘贴调整", key: "v", modifiers: [.command, .shift], enabled: free && clipboard.edits != nil) { pasteAdjust() },
            MacKey(title: "放大", key: "=", modifiers: .command, enabled: free && tab == .adjust) { zoomBy(1.6) },
            MacKey(title: "放大", key: "+", modifiers: .command, enabled: free && tab == .adjust) { zoomBy(1.6) },
            MacKey(title: "缩小", key: "-", modifiers: .command, enabled: free && tab == .adjust) { zoomBy(1 / 1.6) },
            MacKey(title: "适合窗口", key: "0", modifiers: .command, enabled: free && tab == .adjust) { fitZoom() },
            MacKey(title: "下一项", key: .tab, enabled: free) { focus = fields.first },
            MacKey(title: "上一项", key: .tab, modifiers: .shift, enabled: free) { focus = fields.last },
        ]
    }

    // MARK: top bar

    private var topBar: some View {
        ZStack {
            HStack(spacing: 10) {
                Button("取消") { cancel() }
                    .buttonStyle(MacPill())
                    .help("取消  Esc")
                    .accessibilityIdentifier("editor-cancel")
                if hasEdits {
                    Button("复原") { confirmRevert = true }
                        .buttonStyle(MacPill())
                        .accessibilityIdentifier("editor-revert")
                }
                Spacer()
                if tab == .adjust {
                    HoldPill(title: "原图", symbol: "rectangle.split.2x1", holding: $holding)
                        .help("按住看原图  M")
                }
                Button("完成") { save() }
                    .buttonStyle(MacPill(prominent: true))
                    .disabled(!loaded)
                    .help("完成  ↩")
                    .accessibilityIdentifier("editor-done")
            }
            MacSegments(items: [("调整", EditTab.adjust, "A", "editor-adjust"), ("裁剪", EditTab.crop, "C", "editor-crop")],
                        selection: $tab)
        }
        .padding(.horizontal, 16)
        .frame(height: 56)
        .background(MacEditLook.bar)
    }

    // MARK: picture

    @ViewBuilder
    private var canvas: some View {
        if let img = preview.oriented {
            GeometryReader { g in
                EditCanvas(image: holding ? (preview.original ?? img) : img, geo: $geo, cropping: tab == .crop,
                           matte: MacEditLook.canvas, inset: (48, 24), desktop: true)
                    .scaleEffect(zoom)
                    .offset(pan)
                    .frame(width: g.size.width, height: g.size.height)
                    .clipped()
                    .overlay {
                        if tab == .adjust {
                            CanvasGestures(onPinch: { scale, at, phase in pinch(scale, at: at, phase: phase, in: g.size) },
                                           onScroll: { d in scroll(d, in: g.size) },
                                           onHold: { holding = $0 })
                        }
                    }
                    .overlay(alignment: .top) {
                        if holding {
                            Text("原图").font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 12).padding(.vertical, 6)
                                .background(.black.opacity(0.55), in: Capsule())
                                .padding(.top, 14)
                                .allowsHitTesting(false)
                        }
                    }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("正在编辑的照片")
            .accessibilityValue(holding ? "原图" : (tab == .crop ? geo.key : (zoom > 1.01 ? "放大" : "原大")))
            .accessibilityIdentifier("editor-canvas")
        } else if failed {
            ContentUnavailableView("无法读取该照片", systemImage: "exclamationmark.triangle", description: Text("可能尚未从 iCloud 下载"))
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func pinch(_ scale: CGFloat, at p: CGPoint, phase: UIGestureRecognizer.State, in size: CGSize) {
        if phase == .began { pinchStart = (zoom, pan) }
        let (z0, p0) = pinchStart
        let to = min(max(z0 * scale, 1), 8)
        // About the point under the fingers.
        let c = CGPoint(x: p.x - size.width / 2, y: p.y - size.height / 2)
        let k = to / max(z0, 0.01)
        setZoom(to, pan: CGSize(width: c.x - (c.x - p0.width) * k, height: c.y - (c.y - p0.height) * k), in: size)
        if phase == .ended && zoom < 1.02 { fitZoom() }
    }

    private func scroll(_ d: CGPoint, in size: CGSize) {
        guard zoom > 1.01 else { return }
        setZoom(zoom, pan: CGSize(width: pan.width + d.x, height: pan.height + d.y), in: size)
    }

    private func zoomBy(_ f: CGFloat) {
        let to = min(max(zoom * f, 1), 8)
        withAnimation(.snappy(duration: 0.2)) {
            if to < 1.02 { zoom = 1; pan = .zero } else { pan = CGSize(width: pan.width * to / zoom, height: pan.height * to / zoom); zoom = to }
        }
    }

    private func fitZoom() {
        withAnimation(.snappy(duration: 0.2)) {
            zoom = 1
            pan = .zero
        }
    }

    private func setZoom(_ z: CGFloat, pan p: CGSize, in size: CGSize) {
        zoom = z
        let mx = size.width * (z - 1) / 2, my = size.height * (z - 1) / 2
        pan = CGSize(width: min(max(p.width, -mx), mx), height: min(max(p.height, -my), my))
    }

    // MARK: 调整

    private static let groups: [(id: String, title: String, keys: [AdjustKey])] = [
        ("light", "光线", [.exposure, .brightness, .contrast, .highlights, .shadows, .whites, .blacks]),
        ("color", "颜色", [.saturation, .vibrance, .warmth, .tint]),
        ("detail", "细节与效果", [.clarity, .sharpness, .vignette, .grain, .fade]),
    ]

    /// The number boxes in order, for Tab (only the ones showing).
    private var fields: [EditField] {
        if tab == .crop { return GeometryAxis.allCases.map(EditField.geometry) }
        return Self.groups.filter { !collapsed.contains($0.id) }.flatMap { $0.keys.map(EditField.key) }
    }

    private var adjustPanel: some View {
        VStack(spacing: 0) {
            Button { runAuto() } label: {
                Label("自动", systemImage: "wand.and.stars")
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity, minHeight: 30)
                    .foregroundStyle(autoOn ? Color.accentColor : MacEditLook.text)
                    .background(autoOn ? Color.accentColor.opacity(0.2) : MacEditLook.field,
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("自动  ⌘E")
            .accessibilityIdentifier("dial-auto")
            .accessibilityValue(autoOn ? "开" : "关")
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Divider().overlay(Color.black)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Self.groups, id: \.id) { g in
                        group(g.id, g.title, g.keys)
                        Divider().overlay(Color.black)
                    }
                }
                .background(WheelCatcher(targets: wheel) { f, n in nudge(f, by: Double(n)) })
                .coordinateSpace(name: "panel")
            }
            .scrollIndicators(.automatic)
            Divider().overlay(Color.black)
            HStack(spacing: 10) {
                Button(copied ? "已拷贝" : "拷贝调整") { copyAdjust() }
                    .buttonStyle(MacBlock())
                    .disabled(!canCopy)
                    .help("拷贝调整  ⇧⌘C")
                    .accessibilityIdentifier("editor-copy")
                Button("粘贴调整") { pasteAdjust() }
                    .buttonStyle(MacBlock())
                    .disabled(clipboard.edits == nil)
                    .help("粘贴调整  ⇧⌘V")
                    .accessibilityIdentifier("editor-paste")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    private func group(_ gid: String, _ title: String, _ ks: [AdjustKey]) -> some View {
        let n = ks.filter { adjust[$0] != 0 }.count
        let open = !collapsed.contains(gid)
        return VStack(spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.2)) {
                    if open { collapsed.insert(gid) } else { collapsed.remove(gid) }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .foregroundStyle(MacEditLook.sub)
                    Text(title).font(.subheadline.weight(.semibold))
                    Spacer()
                    if n > 0 {
                        Text("\(n) 项").font(.caption).numbers().foregroundStyle(Color.accentColor)
                    }
                }
                .frame(height: 38)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityIdentifier("group-\(gid)")
            .accessibilityValue(open ? "展开" : "收起")
            if open {
                VStack(spacing: 2) {
                    ForEach(ks) { k in
                        row(k)
                    }
                }
                .padding(.bottom, 10)
            }
        }
        .padding(.horizontal, 16)
    }

    private func row(_ k: AdjustKey) -> some View {
        let f = EditField.key(k)
        return MacValueRow(title: k.label, value: Binding(get: { adjust[k] }, set: { adjust[k] = $0 }),
                           range: k.range, step: 1, unit: "", field: f, focus: $focus,
                           onBegin: beginSession, onEnd: endSession, onNudge: { nudge(f, by: $0) },
                           onTab: { back in tabFrom(f, back: back) })
            .accessibilityIdentifier("adjust-\(k.rawValue)")
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("panel")) } action: { wheel.frames[f] = $0 }
            .onDisappear { wheel.frames[f] = nil }
    }

    private func tabFrom(_ f: EditField, back: Bool) {
        let all = fields
        guard let i = all.firstIndex(of: f) else { focus = nil; return }
        let j = i + (back ? -1 : 1)
        focus = all.indices.contains(j) ? all[j] : nil
    }

    /// A wheel notch or an arrow press: ±1 (or ±0.5° for 拉直); a run of them is one undo step.
    private func nudge(_ f: EditField, by n: Double) {
        burst()
        switch f {
        case .key(let k): adjust[k] = adjust[k] + n
        case .geometry(let axis): geo[axis] = (geo[axis] / axis.step + n).rounded() * axis.step
        }
    }

    private var canCopy: Bool { CopiedEdits(adjust, geo: geo) != nil }

    private func copyAdjust() {
        guard let edits = CopiedEdits(adjust, geo: geo) else { return }
        clipboard.edits = edits
        copied = true
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            copied = false
        }
    }

    /// The copied light and colour on this photo; its crop and 胶片校色 stay.
    private func pasteAdjust() {
        guard let edits = clipboard.edits else { return }
        edits.paste(into: &adjust, geo: &geo)
        autoOn = false
        beforeAuto = nil
    }

    private func runAuto() {
        if autoOn, let b = beforeAuto {
            adjust = b
            autoOn = false
            beforeAuto = nil
            return
        }
        guard let proxy = preview.proxy else { return }
        let before = adjust
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                Edits.auto(CIImage(cgImage: proxy))
            }.value
            guard !found.isNeutral else { return }
            var a = adjust
            for k in found.changed { a[k] = found[k] }
            beforeAuto = before
            autoOn = true
            adjust = a
        }
    }

    /// 复原: the photo as it came (a 胶片校色 it carries stays).
    private func revertAll() {
        var a = Adjust()
        a.film = adjust.film
        withAnimation(.snappy) {
            adjust = a
            geo = Geo()
        }
        autoOn = false
        beforeAuto = nil
    }

    // MARK: 裁剪

    private var cropPanel: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    caption("比例")
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 6) {
                        ForEach(CropRatio.all) { r in
                            let on = r.matches(geo.crop)
                            Button(r.title(for: geo.crop)) {
                                if let s = orientedSize { withAnimation(.snappy) { geo.setRatio(r.key, s.width, s.height) } }
                            }
                            .buttonStyle(MacChip(on: on))
                            .accessibilityIdentifier("ratio-\(r.label)")
                            .accessibilityAddTraits(on ? .isSelected : [])
                        }
                    }
                    caption("方向").padding(.top, 10)
                    orientationSwitch
                    caption("旋转与翻转").padding(.top, 10)
                    HStack(spacing: 6) {
                        Button { withAnimation(.snappy) { geo.rotateCCW() } } label: {
                            Label("向左旋转 90°", systemImage: "rotate.left")
                        }
                        .buttonStyle(MacBlock())
                        .help("向左旋转 90°  ⌘R")
                        .accessibilityIdentifier("rotate90")
                        Button { withAnimation(.snappy) { geo.toggleFlip() } } label: {
                            Label("水平翻转", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                        }
                        .buttonStyle(MacBlock())
                        .accessibilityIdentifier("flip")
                    }
                    UprightButton(geo: $geo, image: preview.proxy)
                        .buttonStyle(MacBlock())
                        .padding(.top, 10)
                    ForEach(GeometryAxis.allCases, id: \.self) { axis in
                        let field = EditField.geometry(axis)
                        MacValueRow(title: axis.title, value: Binding(get: { geo[axis] }, set: { geo[axis] = $0 }),
                                    range: axis.range, step: axis.step, unit: axis == .straighten ? "°" : "", field: field,
                                    focus: $focus, onBegin: beginSession, onEnd: endSession,
                                    onNudge: { nudge(field, by: $0) }, onTab: { tabFrom(field, back: $0) })
                            .accessibilityIdentifier(axis.rawValue)
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("crop-panel")) } action: { wheel.frames[field] = $0 }
                            .onDisappear { wheel.frames[field] = nil }
                    }
                }
                .padding(16)
                .background(WheelCatcher(targets: wheel) { f, n in nudge(f, by: Double(n)) })
                .coordinateSpace(name: "crop-panel")
            }
            Divider().overlay(Color.black)
            Button("复原裁剪") { withAnimation(.snappy) { geo = Geo() } }
                .buttonStyle(MacBlock())
                .disabled(!geo.isEdited)
                .accessibilityIdentifier("crop-reset")
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
        }
    }

    private func caption(_ s: String) -> some View {
        Text(s).font(.caption).foregroundStyle(MacEditLook.sub)
    }

    /// 竖向 | 横向 for a ratio that has both (not 原比例, 自由 or 1:1).
    private var orientationSwitch: some View {
        let p = CropRatio.parts(geo.crop)
        let can = CropRatio.swapped(geo.crop) != geo.crop
        let landscape = p.map { $0.0 > $0.1 } ?? false
        return HStack(spacing: 2) {
            ForEach([false, true], id: \.self) { l in
                Button(l ? "横向" : "竖向") { if l != landscape { swapOrientation() } }
                    .buttonStyle(MacSegment(on: can && l == landscape))
                    .accessibilityIdentifier(l ? "orientation-landscape" : "orientation-portrait")
                    .accessibilityAddTraits(can && l == landscape ? .isSelected : [])
            }
        }
        .padding(2)
        .background(MacEditLook.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .disabled(!can)
        .help("横竖互换  X")
        .accessibilityIdentifier("orientation")
    }

    private func swapOrientation() {
        if let s = orientedSize { withAnimation(.snappy) { geo.swapOrientation(s.width, s.height) } }
    }

    private var orientedSize: CGSize? { preview.oriented?.size }

    // MARK: undo

    /// A change made outside a drag or a run of notches is a step of its own (the value it replaced is what undo brings back).
    private func record(_ old: EditState, _ new: EditState) {
        if let r = replay, r == new { replay = nil; return }
        guard loaded, sessionBase == nil, old != new else { return }
        push(old)
    }

    /// `s` is what undo brings back; whatever is showing then becomes the redo (and so on, back and forth).
    private func push(_ s: EditState) {
        history.manager.registerUndo(withTarget: history) { _ in restore(s) }
    }

    private func restore(_ s: EditState) {
        // A run of notches still open is let go of: the step before it comes back.
        burstEnd?.cancel()
        burstEnd = nil
        sessionBase = nil
        let current = state
        history.manager.registerUndo(withTarget: history) { _ in restore(current) }
        apply(s)
    }

    private func beginSession() {
        if sessionBase == nil { sessionBase = state }
    }

    private func endSession() {
        burstEnd?.cancel()
        burstEnd = nil
        guard let b = sessionBase else { return }
        sessionBase = nil
        if b != state { push(b) }
    }

    /// Wheel notches and arrow presses close together make one step.
    private func burst() {
        beginSession()
        burstEnd?.cancel()
        burstEnd = Task {
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            endSession()
        }
    }

    private func apply(_ s: EditState) {
        guard s != state else { return }
        replay = s
        withAnimation(.snappy(duration: 0.2)) {
            adjust = s.adjust
            geo = s.geo
        }
        autoOn = false
        beforeAuto = nil
    }

    // MARK: load and save

    private func load() async {
        guard !loaded else { return }
        if let it = store.project(pid)?.item(id) {
            geo = it.geo
            adjust = it.adjust ?? Adjust()
            startGeo = geo
            startAdjust = adjust
            if AdjustKey.allCases.suffix(5).contains(where: { adjust[$0] != 0 }) { collapsed.remove("detail") }
        }
        // Larger than the phone's proxy: a Mac window is wide, and the photo can be zoomed.
        guard let src = await PhotoSource.load(id: id, library: library, maxPixel: 2400) else {
            failed = true
            return
        }
        preview.load(src.image)
        preview.update(adjust, geo)
        loaded = true
    }

    private func cancel() {
        if changed { confirmCancel = true } else { dismiss() }
    }

    private func save() {
        // ↩ can come through both the shortcut and the key view.
        guard !saved else { return }
        saved = true
        focus = nil
        store.setEdits(geo: geo, adjust: adjust, for: id, in: pid)
        let edited = geo.isEdited || !adjust.isNeutral
        dismiss()
        onSave(edited)
    }
}

// MARK: - a slider row

/// One row of the panel: the name and the number on top, the slider under them. Drag the slider; click the number and
/// type, ↑↓ ±1 (⇧ ±10), Tab to the next; the wheel over the row nudges it (`WheelCatcher`); double click the slider or the
/// name for 0. Untouched rows are grey; moved ones have a white name and an orange number.
struct MacValueRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let unit: String
    let field: EditField
    @Binding var focus: EditField?
    let onBegin: () -> Void
    let onEnd: () -> Void
    let onNudge: (Double) -> Void
    let onTab: (Bool) -> Void
    @State private var text = ""
    @State private var push = 0
    /// Esc: the box lets go without taking what was typed.
    @State private var discard = false

    private var focused: Bool { focus == field }
    private var moved: Bool { value != 0 }

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(moved ? MacEditLook.text : MacEditLook.sub)
                    .onTapGesture(count: 2) { value = 0 }
                Spacer()
                numberBox
            }
            .frame(height: 22)
            MacSlider(value: $value, range: range, step: step, onBegin: onBegin, onEnd: onEnd)
                .accessibilityElement()
                .accessibilityLabel(title)
                .accessibilityValue(Self.format(value, step: step, unit: unit))
                .accessibilityAdjustableAction { dir in
                    onNudge(dir == .increment ? 1 : -1)
                }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }

    private var numberBox: some View {
        MacNumberField(text: $text, push: push,
                       focused: Binding(get: { focus == field },
                                        set: { on in if on { focus = field } else if focus == field { focus = nil } }),
                       color: UIColor(focused ? MacEditLook.text : (moved ? Color.accentColor : MacEditLook.zero)),
                       label: title + " 数值", id: fieldID,
                       onArrow: { up, shift in
                           commit()
                           let n: Double = shift ? 10 : 1
                           onNudge(up ? n : -n)
                           text = Self.format(value, step: step, unit: "")
                           push += 1
                       },
                       onTab: { back in
                           commit()
                           onTab(back)
                       },
                       onEscape: {
                           discard = true
                           text = Self.format(value, step: step, unit: "")
                           push += 1
                           focus = nil
                       },
                       onSubmit: {
                           commit()
                           focus = nil
                       })
            .frame(width: 56, height: 18)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(MacEditLook.field.opacity(focused ? 1 : 0.55))
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(focused ? Color.accentColor.opacity(0.7) : Color.clear, lineWidth: 1.5)
            }
            .onAppear { text = Self.format(value, step: step, unit: unit) }
            .onChange(of: value) { _, v in
                text = Self.format(v, step: step, unit: focused ? "" : unit)
                push += 1
            }
            .onChange(of: focused) { _, on in
                if on {
                    text = Self.format(value, step: step, unit: "")
                } else {
                    if discard { discard = false } else { commit() }
                    text = Self.format(value, step: step, unit: unit)
                }
                push += 1
            }
    }

    private var fieldID: String {
        switch field {
        case .key(let k): return "field-\(k.rawValue)"
        case .geometry(let axis): return "field-\(axis.rawValue)"
        }
    }

    /// The typed number, rounded to the step and kept in range; anything that is not a number leaves the value.
    private func commit() {
        let s = text.replacingOccurrences(of: "−", with: "-").replacingOccurrences(of: "°", with: "")
            .replacingOccurrences(of: "+", with: "").trimmingCharacters(in: .whitespaces)
        guard let v = Double(s) else { return }
        let r = min(max((v / step).rounded() * step, range.lowerBound), range.upperBound)
        if r != value { value = r }
    }

    static func format(_ v: Double, step: Double, unit: String) -> String {
        let body = step < 1 ? String(format: "%.1f", abs(v)) : "\(Int(abs(v).rounded()))"
        if v == 0 { return "0" + unit }
        return (v > 0 ? "+" : "−") + body + unit
    }
}

/// A thin track with a zero mark; the part between 0 and the value in the theme colour; a white knob.
struct MacSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let onBegin: () -> Void
    let onEnd: () -> Void
    @State private var dragging = false

    var body: some View {
        GeometryReader { g in
            let w = g.size.width, knob: CGFloat = 14
            let span = range.upperBound - range.lowerBound
            let x = { (v: Double) -> CGFloat in knob / 2 + CGFloat((v - range.lowerBound) / span) * (w - knob) }
            let zx = x(min(max(0, range.lowerBound), range.upperBound))
            let vx = x(value)
            ZStack(alignment: .leading) {
                Capsule().fill(MacEditLook.track).frame(height: 3)
                Rectangle().fill(PF.track)
                    .frame(width: abs(vx - zx), height: 3)
                    .offset(x: min(vx, zx))
                Rectangle().fill(MacEditLook.zero).frame(width: 1.5, height: 9).offset(x: zx - 0.75)
                Circle().fill(Color.white)
                    .shadow(color: .black.opacity(0.4), radius: 1.5, y: 0.5)
                    .frame(width: knob, height: knob)
                    .offset(x: vx - knob / 2)
            }
            .frame(height: g.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { d in
                        if !dragging { dragging = true; onBegin() }
                        var v = range.lowerBound + Double((d.location.x - knob / 2) / max(w - knob, 1)) * span
                        v = (v / step).rounded() * step
                        if range.contains(0), abs(v) < span * 0.012 { v = 0 }
                        v = min(max(v, range.lowerBound), range.upperBound)
                        if v != value { value = v }
                    }
                    .onEnded { _ in dragging = false; onEnd() }
            )
            .onTapGesture(count: 2) { value = 0 }
        }
        .frame(height: 16)
    }
}

// MARK: - the wheel over a row

/// Wheel notches and two-finger scrolls over a row nudge its value; anywhere else the panel scrolls as usual.
/// One scroll-only recognizer on the panel's scroll view: it starts only over a row, and the scroll view waits for it.
struct WheelCatcher: UIViewRepresentable {
    let targets: WheelTargets
    let onStep: (EditField, Int) -> Void

    func makeUIView(context: Context) -> WheelView {
        let v = WheelView()
        v.targets = targets
        return v
    }

    func updateUIView(_ v: WheelView, context: Context) {
        v.targets = targets
        v.onStep = onStep
    }
}

final class WheelView: UIView, UIGestureRecognizerDelegate {
    var targets: WheelTargets?
    var onStep: ((EditField, Int) -> Void)?
    private var field: EditField?
    private var carried: CGFloat = 0
    private var last: CGPoint = .zero
    /// Points of scroll per step: about a wheel notch, or a short two-finger move.
    private let per: CGFloat = 24
    private lazy var recognizer: UIPanGestureRecognizer = {
        let g = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        g.allowedScrollTypesMask = .all
        g.maximumNumberOfTouches = 0
        g.delegate = self
        return g
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        recognizer.view?.removeGestureRecognizer(recognizer)
        guard window != nil else { return }
        var s = superview
        while let v = s, !(v is UIScrollView) { s = v.superview }
        guard let host = s ?? superview else { return }
        host.addGestureRecognizer(recognizer)
        (host as? UIScrollView)?.panGestureRecognizer.require(toFail: recognizer)
    }

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        let p = g.location(in: self)
        field = targets?.frames.first { $0.value.contains(p) }?.key
        return field != nil
    }

    @objc private func scrolled(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            carried = 0
            last = .zero
        case .changed:
            let t = g.translation(in: self)
            let d = CGPoint(x: t.x - last.x, y: t.y - last.y)
            last = t
            // As the photo would move: fingers up (natural scrolling) or the wheel pushed away adds.
            carried += abs(d.y) >= abs(d.x) ? d.y : d.x
            let n = Int(carried / per)
            if n != 0, let f = field {
                carried -= CGFloat(n) * per
                onStep?(f, n)
            }
        default:
            field = nil
        }
    }
}

// MARK: - the photo's gestures

/// Over the photo in 调整: pinch to zoom, two fingers to move round it while zoomed, press and hold for the original.
struct CanvasGestures: UIViewRepresentable {
    let onPinch: (CGFloat, CGPoint, UIGestureRecognizer.State) -> Void
    let onScroll: (CGPoint) -> Void
    let onHold: (Bool) -> Void

    func makeUIView(context: Context) -> CanvasGestureView { CanvasGestureView() }

    func updateUIView(_ v: CanvasGestureView, context: Context) {
        v.onPinch = onPinch
        v.onScroll = onScroll
        v.onHold = onHold
    }
}

final class CanvasGestureView: UIView, UIGestureRecognizerDelegate {
    var onPinch: ((CGFloat, CGPoint, UIGestureRecognizer.State) -> Void)?
    var onScroll: ((CGPoint) -> Void)?
    var onHold: ((Bool) -> Void)?
    private var last: CGPoint = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
        scroll.allowedScrollTypesMask = .all
        scroll.maximumNumberOfTouches = 0
        scroll.delegate = self
        addGestureRecognizer(scroll)
        let drag = UIPanGestureRecognizer(target: self, action: #selector(dragged(_:)))
        drag.delegate = self
        addGestureRecognizer(drag)
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
        hold.minimumPressDuration = 0.25
        hold.allowableMovement = 24
        addGestureRecognizer(hold)
        accessibilityElementsHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        g is UIPinchGestureRecognizer || other is UIPinchGestureRecognizer
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        onPinch?(g.scale, g.location(in: self), g.state)
    }

    @objc private func scrolled(_ g: UIPanGestureRecognizer) { move(g) }
    @objc private func dragged(_ g: UIPanGestureRecognizer) { move(g) }

    private func move(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: self)
        if g.state == .began { last = .zero }
        onScroll?(CGPoint(x: t.x - last.x, y: t.y - last.y))
        last = t
    }

    @objc private func held(_ g: UILongPressGestureRecognizer) {
        switch g.state {
        case .began: onHold?(true)
        case .ended, .cancelled, .failed: onHold?(false)
        default: break
        }
    }
}

// MARK: - the number box

/// A row's number box: a plain UIKit field, because SwiftUI's TextField lets the text move its cursor on ↑ ↓ before the
/// editor sees them (every other press was lost). ↑ ↓ (⇧ for 10), Tab / ⇧Tab, Esc and Return go to the editor.
struct MacNumberField: UIViewRepresentable {
    @Binding var text: String
    /// A redraw keeps the text being typed. Value and focus changes explicitly replace it via `push`.
    let push: Int
    @Binding var focused: Bool
    let color: UIColor
    let label: String
    let id: String
    let onArrow: (Bool, Bool) -> Void
    let onTab: (Bool) -> Void
    let onEscape: () -> Void
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> NumberTextField {
        let f = NumberTextField()
        f.borderStyle = .none
        f.textAlignment = .right
        f.font = .monospacedDigitSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .subheadline).pointSize, weight: .regular)
        f.autocorrectionType = .no
        f.spellCheckingType = .no
        f.delegate = context.coordinator
        f.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        f.setContentHuggingPriority(.defaultLow, for: .horizontal)
        f.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return f
    }

    func updateUIView(_ f: NumberTextField, context: Context) {
        context.coordinator.parent = self
        if f.text != text && (!f.isFirstResponder || push != context.coordinator.push) {
            f.text = text
            // Clicked into: the whole number is selected, so typing replaces it.
            if f.isFirstResponder && context.coordinator.selectPending { f.selectAll(nil) }
        }
        context.coordinator.push = push
        f.textColor = color
        f.accessibilityLabel = label
        f.accessibilityIdentifier = id
        f.onArrow = onArrow
        f.onTab = onTab
        f.onEscape = onEscape
        if focused && !f.isFirstResponder {
            DispatchQueue.main.async { if self.focused { f.becomeFirstResponder() } }
        } else if !focused && f.isFirstResponder {
            DispatchQueue.main.async { f.resignFirstResponder() }
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: MacNumberField?
        var push = 0
        var selectPending = false

        @objc func changed(_ f: UITextField) {
            selectPending = false
            parent?.text = f.text ?? ""
        }

        func textFieldDidBeginEditing(_ f: UITextField) {
            if parent?.focused == false { parent?.focused = true }
            selectPending = true
            DispatchQueue.main.async { f.selectAll(nil) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.selectPending = false }
        }

        func textFieldDidEndEditing(_ f: UITextField) {
            if parent?.focused == true { parent?.focused = false }
        }

        func textFieldShouldReturn(_ f: UITextField) -> Bool {
            parent?.onSubmit()
            return false
        }
    }
}

final class NumberTextField: UITextField {
    var onArrow: ((Bool, Bool) -> Void)?
    var onTab: ((Bool) -> Void)?
    var onEscape: (() -> Void)?

    private func handled(_ presses: Set<UIPress>, act: Bool) -> Bool {
        // ⇧ and ↑ pressed together come as one set; the first may be ⇧ itself.
        let ours: [UIKeyboardHIDUsage] = [.keyboardUpArrow, .keyboardDownArrow, .keyboardTab, .keyboardEscape]
        guard let k = presses.compactMap(\.key).first(where: { ours.contains($0.keyCode) }) else { return false }
        let shift = k.modifierFlags.contains(.shift)
        guard k.modifierFlags.intersection([.command, .control, .alternate]).isEmpty else { return false }
        switch k.keyCode {
        case .keyboardUpArrow, .keyboardDownArrow:
            if act { onArrow?(k.keyCode == .keyboardUpArrow, shift) }
        case .keyboardTab:
            if act { onTab?(shift) }
        case .keyboardEscape:
            if act { onEscape?() }
        default:
            return false
        }
        return true
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if handled(presses, act: true) { return }
        super.pressesBegan(presses, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if handled(presses, act: false) { return }
        super.pressesEnded(presses, with: event)
    }
}

// MARK: - a key held down

/// A key that does something while it is held (M for the original): told when it goes down and when it comes up. Takes
/// the keyboard when nothing else has it, so the key's release reaches it; a number box takes it over while typing.
/// It is also the editor's key view while no number box has the cursor (`active`), and gives the editor's UndoManager as
/// its own: Edit › Undo, ⌘Z and ⇧⌘Z ask the view with the keyboard for its undo manager.
struct KeyHold: UIViewRepresentable {
    let key: String
    let enabled: Bool
    var active = true
    var undoManager: UndoManager?
    /// Esc as 取消: the editor's Esc shortcut never fired (presented full screen on Catalyst, Esc reaches the view with
    /// the keyboard as a plain key press), so this view takes it.
    var onEscape: (() -> Void)?
    /// ↩ as 完成, for the same reason: the shortcut alone was lost now and then (1 in ~4 long runs on the Mini).
    var onReturn: (() -> Void)?
    let onChange: (Bool) -> Void

    func makeUIView(context: Context) -> KeyHoldView { KeyHoldView() }

    func updateUIView(_ v: KeyHoldView, context: Context) {
        v.key = key
        v.onChange = onChange
        v.edits = undoManager
        v.onEscape = onEscape
        v.onReturn = onReturn
        v.enabled = enabled
        v.active = active
    }
}

/// Where the editor's steps are kept (a class, so the undo closures can name it as their target).
final class EditHistory {
    let manager: UndoManager = {
        let m = UndoManager()
        m.levelsOfUndo = 300
        return m
    }()
}

final class KeyHoldView: UIView {
    var key = "m"
    var onChange: ((Bool) -> Void)?
    var edits: UndoManager?
    var onEscape: (() -> Void)?
    var onReturn: (() -> Void)?
    var enabled = false {
        didSet {
            if !enabled && down { down = false; onChange?(false) }
        }
    }
    var active = false {
        didSet {
            // Only when it turns on (a number box let go of the keys), never on every redraw: a click into a number
            // box would lose its keys to this view before the editor knew the box had them.
            if active && !oldValue { DispatchQueue.main.async { [weak self] in self?.claim() } }
        }
    }
    override var undoManager: UndoManager? { edits ?? super.undoManager }
    private var down = false

    override var canBecomeFirstResponder: Bool { true }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { DispatchQueue.main.async { [weak self] in self?.claim() } }
    }

    /// Only when no one else (a number box) is typing.
    private func claim() {
        guard active, window != nil, !isFirstResponder else { return }
        if let r = window?.typingResponder(), r !== self, r is UITextInput || r is UITextField { return }
        becomeFirstResponder()
    }

    private func mine(_ presses: Set<UIPress>) -> Bool {
        presses.contains { p in
            guard let k = p.key else { return false }
            return k.charactersIgnoringModifiers.lowercased() == key && k.modifierFlags.intersection([.command, .control, .alternate]).isEmpty
        }
    }

    private func escape(_ presses: Set<UIPress>) -> Bool {
        onEscape != nil && presses.contains { p in
            p.key?.keyCode == .keyboardEscape && p.key?.modifierFlags.intersection([.command, .control, .alternate, .shift]).isEmpty == true
        }
    }

    private func enter(_ presses: Set<UIPress>) -> Bool {
        onReturn != nil && presses.contains { p in
            (p.key?.keyCode == .keyboardReturnOrEnter || p.key?.keyCode == .keypadEnter)
                && p.key?.modifierFlags.intersection([.command, .control, .alternate, .shift]).isEmpty == true
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if active && escape(presses) {
            onEscape?()
            return
        }
        if active && enter(presses) {
            onReturn?()
            return
        }
        if enabled && mine(presses) {
            if !down { down = true; onChange?(true) }
            return
        }
        super.pressesBegan(presses, with: event)
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if active && (escape(presses) || enter(presses)) { return }
        if mine(presses) {
            if down { down = false; onChange?(false) }
            return
        }
        super.pressesEnded(presses, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if mine(presses), down { down = false; onChange?(false); return }
        super.pressesCancelled(presses, with: event)
    }
}

private extension UIView {
    /// The view that has the keyboard, under this one.
    func firstResponderInTree() -> UIResponder? {
        if isFirstResponder { return self }
        for v in subviews { if let r = v.firstResponderInTree() { return r } }
        return nil
    }
}

private extension UIWindow {
    func typingResponder() -> UIResponder? { firstResponderInTree() }
}

// MARK: - controls

/// The top bar's buttons: a see-through capsule, or the accent one (完成).
struct MacPill: ButtonStyle {
    var prominent = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 14)
            .frame(height: 30)
            .foregroundStyle(prominent ? Color.white : MacEditLook.text)
            .background(prominent ? Color.accentColor : Color.white.opacity(configuration.isPressed ? 0.18 : 0.1), in: Capsule())
            .opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
            .contentShape(Capsule())
    }
}

/// 原图: press and hold to see the photo before its adjustments.
struct HoldPill: View {
    let title: String
    let symbol: String
    @Binding var holding: Bool

    var body: some View {
        Label(title, systemImage: symbol)
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(Color.white.opacity(holding ? 0.22 : 0.1), in: Capsule())
            .contentShape(Capsule())
            .onLongPressGesture(minimumDuration: 0, maximumDistance: 60, perform: {}, onPressingChanged: { holding = $0 })
            .accessibilityElement()
            .accessibilityLabel(title)
            .accessibilityValue(holding ? "开" : "关")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("editor-original")
    }
}

/// 调整 | 裁剪 in the top bar.
struct MacSegments<T: Hashable>: View {
    let items: [(String, T, String, String)]
    @Binding var selection: T

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items.indices, id: \.self) { i in
                let (title, value, key, ident) = items[i]
                Button(title) { selection = value }
                    .buttonStyle(MacSegment(on: selection == value))
                    .frame(width: 72)
                    .help("\(title)  \(key)")
                    .accessibilityIdentifier(ident)
                    .accessibilityAddTraits(selection == value ? .isSelected : [])
            }
        }
        .padding(2)
        .background(MacEditLook.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

struct MacSegment: ButtonStyle {
    let on: Bool
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(on ? .semibold : .regular))
            .frame(maxWidth: .infinity, minHeight: 26)
            .foregroundStyle(on ? MacEditLook.text : MacEditLook.sub)
            .background(on ? Color.white.opacity(0.16) : Color.clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .opacity(enabled ? 1 : 0.5)
            .contentShape(Rectangle())
    }
}

/// A ratio in 裁剪: the one in use is orange.
struct MacChip: ButtonStyle {
    let on: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.footnote.weight(on ? .semibold : .regular)).numbers()
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 28)
            .foregroundStyle(on ? Color.accentColor : MacEditLook.text)
            .background(on ? Color.accentColor.opacity(0.2) : MacEditLook.field.opacity(configuration.isPressed ? 0.7 : 1),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
    }
}

/// A plain block button in the panel (拷贝调整, 向左旋转 90°, 复原裁剪).
struct MacBlock: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.footnote.weight(.medium))
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 30)
            .foregroundStyle(MacEditLook.text)
            .background(MacEditLook.field.opacity(configuration.isPressed ? 0.7 : 1), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .opacity(enabled ? 1 : 0.4)
            .contentShape(Rectangle())
    }
}
#endif
