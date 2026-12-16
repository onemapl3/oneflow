import Photos
import SwiftUI
import UIKit

/// Which half of the editor is showing.
enum EditTab: Hashable { case adjust, crop }

/// Keeps the editor's picture current while sliders move: one render at a time, always of the latest values.
@MainActor
final class EditPreview: ObservableObject {
    /// Adjusted, flipped and rotated proxy: the canvas crops and straightens it on screen.
    @Published private(set) var oriented: UIImage?
    /// Before color adjustments, in the same orientation as the adjusted image.
    @Published private(set) var original: UIImage?
    /// Milliseconds the last render took.
    @Published private(set) var lastMs = 0.0
    private(set) var proxy: CGImage?
    private var ci: CIImage?
    private var referenceRotation = 0
    private var referenceFlipped = false
    private var referenceProjection: Upright?
    private var busy = false
    private var pending: (Adjust, Geo)?
    let seed: Int

    init(seed: Int) { self.seed = seed }

    func load(_ image: CGImage) {
        proxy = image
        ci = Edits.proxy(image)
        original = UIImage(cgImage: image)
        referenceRotation = 0
        referenceFlipped = false
        referenceProjection = nil
    }

    func update(_ a: Adjust, _ geo: Geo) {
        pending = (a, geo)
        if !busy { pump() }
    }

    private func pump() {
        guard let (a, geo) = pending, let ci, let proxy else { return }
        pending = nil
        busy = true
        let seed = self.seed
        let space = proxy.colorSpace
        let flipped = geo.flipH == true
        let projection = geo.projection
        let refreshReference = geo.rot != referenceRotation || flipped != referenceFlipped || projection != referenceProjection
        Task.detached(priority: .userInitiated) {
            let t0 = CFAbsoluteTimeGetCurrent()
            func render(_ input: CIImage) -> CGImage? {
                let out = Edits.orient(input, rot: geo.rot, flipH: flipped)
                return Edits.cgImage(projection?.project(out) ?? out, colorSpace: space)
            }
            let cg = render(Edits.apply(a, to: ci, seed: seed))
            let before = refreshReference ? (a.isNeutral ? cg : render(ci)) : nil
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            await MainActor.run {
                if let before {
                    self.original = UIImage(cgImage: before)
                    self.referenceRotation = geo.rot
                    self.referenceFlipped = flipped
                    self.referenceProjection = projection
                }
                if let cg { self.oriented = UIImage(cgImage: cg) }
                self.lastMs = ms
                self.busy = false
                if self.pending != nil { self.pump() }
            }
        }
    }
}

struct UprightButton: View {
    @Binding var geo: Geo
    let image: CGImage?
    @State private var prior: Upright?
    @State private var applied: Upright?
    @State private var analyzing = false
    @State private var note = ""

    private var canUndo: Bool { prior != nil && applied == geo.upright }

    var body: some View {
        Button {
            if canUndo, let prior {
                geo.upright = prior
                self.prior = nil
                return
            }
            analyzing = true
        } label: {
            if analyzing {
                ProgressView().controlSize(.small)
            } else if !note.isEmpty {
                Text(note)
            } else {
                Label(canUndo ? "撤销摆正" : "自动摆正", systemImage: canUndo ? "arrow.uturn.backward" : "wand.and.stars")
                    .foregroundStyle(Color.accentColor)
            }
        }
        .accessibilityIdentifier("upright-auto")
        .disabled(image == nil || analyzing)
        .task(id: analyzing) {
            guard analyzing, let image else { return }
            let initial = geo
            let result = await Task.detached(priority: .userInitiated) { Upright.detect(image, geo: initial) }.value
            guard !Task.isCancelled else { return }
            analyzing = false
            guard geo == initial else { return }
            if let result, result != geo.upright {
                prior = geo.upright
                applied = result
                geo.upright = result
            } else {
                note = result == nil ? "未找到可用线条" : "已经是正的"
            }
        }
        .task(id: note) {
            guard !note.isEmpty else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { note = "" }
        }
        .onChange(of: geo) { old, new in
            if old.rot != new.rot || old.flipH != new.flipH || applied != new.upright { prior = nil }
            note = ""
        }
    }
}

/// The photo editor, modeled on Photos: 调整 (light and color dials) and 裁剪 (ratio, rotate, flip, straighten).
/// Edits are saved on the project item; the original in Photos never changes.
struct PhotoEditor: View {
    let pid: UUID
    let id: String
    var startTab: EditTab = .adjust
    /// Called after 完成 with whether the photo now has any edits.
    var onSave: (Bool) -> Void = { _ in }

    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(\.dismiss) private var dismiss
    @StateObject private var preview: EditPreview
    @State private var tab: EditTab = .adjust
    @State private var geo = Geo()
    @State private var axis = GeometryAxis.straighten
    @State private var adjust = Adjust()
    @State private var startGeo = Geo()
    @State private var startAdjust = Adjust()
    @State private var selected: AdjustKey? = .exposure
    @State private var autoOn = false
    @State private var beforeAuto: Adjust?
    @State private var autoNote = ""
    @State private var holding = false
    @State private var loaded = false
    @State private var failed = false
    @State private var confirmCancel = false
    @State private var confirmRevert = false

    init(pid: UUID, id: String, startTab: EditTab = .adjust, onSave: @escaping (Bool) -> Void = { _ in }) {
        self.pid = pid
        self.id = id
        self.startTab = startTab
        self.onSave = onSave
        _preview = StateObject(wrappedValue: EditPreview(seed: Adjust.seed(id)))
        _tab = State(initialValue: startTab)
    }

    private var changed: Bool { geo != startGeo || adjust != startAdjust }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            canvas
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Group {
                switch tab {
                case .adjust: adjustTools
                case .crop: cropTools
                }
            }
            .frame(height: 196)
            tabSwitch
                .padding(.bottom, 8)
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .statusBarHidden()
        .task { await load() }
        .onChange(of: adjust) { _, a in preview.update(a, geo) }
        .onChange(of: geo.rot) { _, _ in preview.update(adjust, geo) }
        .onChange(of: geo.flipH) { _, _ in preview.update(adjust, geo) }
        .onChange(of: geo.projection) { _, _ in preview.update(adjust, geo) }
        .confirmationDialog("放弃这次的修改？", isPresented: $confirmCancel, titleVisibility: .visible) {
            Button("放弃修改", role: .destructive) { dismiss() }
            Button("继续编辑", role: .cancel) {}
        }
        .confirmationDialog("复原所有调整和裁剪？", isPresented: $confirmRevert, titleVisibility: .visible) {
            Button("复原", role: .destructive) { revertAll() }
            Button("取消", role: .cancel) {}
        }
    }

    // MARK: top and bottom

    /// The photo has edits of any kind (复原 shows, as in Photos).
    private var hasEdits: Bool { geo.isEdited || !adjust.changed.isEmpty }

    private var topBar: some View {
        ZStack {
            if holding {
                Text("调整前").font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .glassBackground(in: .capsule)
            }
            HStack {
                // × like the other full-screen editors.
                Button { if changed { confirmCancel = true } else { dismiss() } } label: {
                    Image(systemName: "xmark").frame(width: 22, height: 22)
                }
                .glassButton()
                .buttonBorderShape(.circle)
                .accessibilityLabel("取消")
                .accessibilityIdentifier("editor-cancel")
                Spacer()
                if hasEdits {
                    Button("复原") { confirmRevert = true }
                        .glassButton()
                        .accessibilityIdentifier("editor-revert")
                }
                Button("完成") { save() }
                    .glassProminentButton()
                    .disabled(!loaded)
                    .accessibilityIdentifier("editor-done")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    private var tabSwitch: some View {
        GlassGroup(spacing: 4) {
            HStack(spacing: 4) {
                tabButton("调整", "dial.medium", .adjust, "editor-adjust")
                tabButton("裁剪", "crop.rotate", .crop, "editor-crop")
            }
            .padding(4)
            .glassBackground(in: .capsule)
        }
    }

    private func tabButton(_ title: String, _ symbol: String, _ t: EditTab, _ ident: String) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.25)) { tab = t }
        } label: {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 16).padding(.vertical, 8)
                .foregroundStyle(tab == t ? Color.black : Color.white)
                .background { if tab == t { Capsule().fill(Color.white) } }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(ident)
        .accessibilityAddTraits(tab == t ? .isSelected : [])
    }

    // MARK: picture

    @ViewBuilder
    private var canvas: some View {
        if let img = preview.oriented {
            EditCanvas(image: holding ? (preview.original ?? img) : img, geo: $geo, cropping: tab == .crop)
            .contentShape(Rectangle())
            .onLongPressGesture(minimumDuration: 0.25, maximumDistance: 24, perform: {}, onPressingChanged: { p in
                if tab == .adjust { holding = p }
            })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("照片")
            .accessibilityIdentifier("editor-canvas")
        } else if failed {
            ContentUnavailableView("无法读取该照片", systemImage: "exclamationmark.triangle", description: Text("可能尚未从 iCloud 下载"))
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: 调整

    private var adjustTools: some View {
        VStack(spacing: 12) {
            Text(headline)
                .font(.footnote.weight(.semibold)).numbers()
                .foregroundStyle(.white.opacity(0.85))
                .frame(height: 18)
            ScrollViewReader { reader in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 14) {
                        AdjustDial(title: "自动", symbol: "wand.and.stars", value: nil, on: autoOn, selected: selected == nil) {
                            runAuto()
                        }
                        .accessibilityIdentifier("dial-auto")
                        .id("auto")
                        ForEach(AdjustKey.allCases) { k in
                            AdjustDial(title: k.label, symbol: k.symbol, value: adjust[k], on: adjust[k] != 0, selected: selected == k) {
                                withAnimation(.snappy(duration: 0.2)) { selected = k }
                            }
                            .accessibilityIdentifier("dial-\(k.rawValue)")
                            .id(k.rawValue)
                        }
                    }
                    .padding(.horizontal, 20)
                }
                .onChange(of: selected) { _, k in
                    withAnimation(.snappy) { reader.scrollTo(k?.rawValue ?? "auto", anchor: .center) }
                }
            }
            if let k = selected {
                RulerSlider(value: Binding(get: { adjust[k] }, set: { adjust[k] = $0 }), range: k.range, step: 1, unit: 3.2)
                    .accessibilityIdentifier("editor-ruler")
                    .padding(.horizontal, 8)
            } else {
                // The ruler's room kept, so the dials do not move.
                Color.clear.frame(height: 44)
            }
        }
        .padding(.top, 8)
    }

    private var headline: String {
        guard let k = selected else { return autoNote.isEmpty ? "自动" : autoNote }
        let v = adjust[k]
        return v == 0 ? k.label : "\(k.label)  \(v > 0 ? "+" : "")\(Int(v))"
    }

    private func runAuto() {
        withAnimation(.snappy(duration: 0.2)) { selected = nil }
        if autoOn, let b = beforeAuto {
            adjust = b
            autoOn = false
            beforeAuto = nil
            autoNote = "已取消自动"
            return
        }
        guard let proxy = preview.proxy else { return }
        let before = adjust
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                Edits.auto(CIImage(cgImage: proxy))
            }.value
            guard !found.isNeutral else {
                autoNote = "此照片无需自动调整"
                return
            }
            var a = adjust
            for k in found.changed { a[k] = found[k] }
            beforeAuto = before
            autoOn = true
            autoNote = "自动：" + found.changed.prefix(4).map(\.label).joined(separator: "、")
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
        autoNote = ""
    }

    // MARK: 裁剪

    private var cropTools: some View {
        VStack(spacing: 5) {
            HStack(spacing: 6) {
                Button("向左旋转", systemImage: "rotate.left") { withAnimation(.snappy) { geo.rotateCCW() } }
                    .labelStyle(.iconOnly)
                    .glassButton(.circle)
                    .accessibilityIdentifier("rotate90")
                Button("水平翻转", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right") {
                    withAnimation(.snappy) { geo.toggleFlip() }
                }
                .labelStyle(.iconOnly)
                .glassButton(.circle)
                .accessibilityIdentifier("flip")
                Spacer()
                UprightButton(geo: $geo, image: preview.proxy)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1).minimumScaleFactor(0.8)
                Spacer()
                Button(isLandscapeCrop ? "竖向" : "横向", systemImage: isLandscapeCrop ? "rectangle.portrait" : "rectangle") {
                    if let s = orientedSize { withAnimation(.snappy) { geo.swapOrientation(s.width, s.height) } }
                }
                .labelStyle(.iconOnly)
                .glassButton(.circle)
                .disabled(CropRatio.swapped(geo.crop) == geo.crop)
                .accessibilityIdentifier("orientation")
                Button("复原裁剪", systemImage: "arrow.counterclockwise") { geo = Geo() }
                    .labelStyle(.iconOnly)
                    .glassButton(.circle)
                    .disabled(!geo.isEdited)
                    .accessibilityIdentifier("crop-reset")
            }
            .padding(.horizontal, 16)
            HStack(spacing: 0) {
                ForEach(GeometryAxis.allCases, id: \.self) { choice in
                    let value = geo[choice]
                    Button {
                        axis = choice
                    } label: {
                        HStack(spacing: 4) {
                            Text(choice.title)
                            if value != 0 || choice == axis {
                                Text(String(format: choice == .straighten ? "%.1f°" : "%.0f", value)).numbers()
                            }
                        }
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(choice == axis ? Color.accentColor : Color.secondary)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(choice == axis ? .isSelected : [])
                    .accessibilityIdentifier("axis-\(choice.rawValue)")
                }
            }
            .frame(maxWidth: 400)
            RulerSlider(value: Binding(get: { geo[axis] }, set: { geo[axis] = $0 }), range: axis.range,
                        step: axis.step, unit: axis == .straighten ? 12 : 3.2, majorEvery: axis == .straighten ? 5 : 10)
                .accessibilityIdentifier("\(axis.rawValue)-ruler")
                .padding(.horizontal, 8)
            ScrollView(.horizontal, showsIndicators: false) {
                GlassGroup(spacing: 6) {
                    HStack(spacing: 6) {
                        ForEach(CropRatio.all) { r in
                            RatioChip(title: r.title(for: geo.crop), on: r.matches(geo.crop)) {
                                if let s = orientedSize { withAnimation(.snappy) { geo.setRatio(r.key, s.width, s.height) } }
                            }
                            .accessibilityIdentifier("ratio-\(r.label)")
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
        .padding(.top, 8)
    }

    private var orientedSize: CGSize? { preview.oriented?.size }

    private var isLandscapeCrop: Bool {
        guard let p = CropRatio.parts(geo.crop) else { return false }
        return p.0 > p.1
    }

    // MARK: load and save

    private func load() async {
        guard !loaded else { return }
        if let it = store.project(pid)?.item(id) {
            geo = it.geo
            adjust = it.adjust ?? Adjust()
            startGeo = geo
            startAdjust = adjust
        }
        guard let src = await PhotoSource.load(id: id, library: library, maxPixel: 1500) else {
            failed = true
            return
        }
        preview.load(src.image)
        preview.update(adjust, geo)
        loaded = true
    }

    private func save() {
        store.setEdits(geo: geo, adjust: adjust, for: id, in: pid)
        let edited = geo.isEdited || !adjust.isNeutral
        dismiss()
        onSave(edited)
    }
}

// MARK: - canvas

/// The photo inside its crop frame. Cropping: the frame stays put and the photo moves under it,
/// the rest of the photo shows dimmed, and in 自由 the corners resize the frame.
/// Straighten turns the photo around the frame's center and zooms just enough to fill it (same math as `Renderer`).
struct EditCanvas: View {
    let image: UIImage
    @Binding var geo: Geo
    let cropping: Bool
    /// What shows round the photo outside the crop while not cropping (the Mac editor's canvas is dark grey, not black).
    var matte: Color = .black
    /// Space kept round the frame: while cropping, and while not.
    var inset: (crop: CGFloat, view: CGFloat) = (28, 10)
    /// The Mac editor: handles in the middle of the four edges too, and the thirds always showing while cropping.
    var desktop = false
    @State private var drag: CGSize = .zero
    @State private var corner: (Int, CGSize)?

    var body: some View {
        GeometryReader { g in
            let iw = image.size.width, ih = image.size.height
            let nb = geo.normBox(iw, ih)
            let inset: CGFloat = cropping ? self.inset.crop : self.inset.view
            let area = CGSize(width: max(g.size.width - inset * 2, 10), height: max(g.size.height - inset * 2, 10))
            let s = min(area.width / (nb.width * iw), area.height / (nb.height * ih))
            let frame = CGRect(x: (g.size.width - nb.width * iw * s) / 2, y: (g.size.height - nb.height * ih * s) / 2,
                               width: nb.width * iw * s, height: nb.height * ih * s)
            let live = liveBox(nb, iw * s, ih * s)
            let liveFrame = cornerFrame(frame)
            let origin = CGPoint(x: frame.minX - live.minX * iw * s, y: frame.minY - live.minY * ih * s)
            let anchor = UnitPoint(x: live.midX, y: live.midY)
            let k = Geo.straightenZoom(geo.canvasAngle, ratio: frame.width / max(frame.height, 1))

            ZStack(alignment: .topLeading) {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: iw * s, height: ih * s)
                    .scaleEffect(k, anchor: anchor)
                    .rotationEffect(.degrees(geo.canvasAngle), anchor: anchor)
                    .position(x: origin.x + iw * s / 2, y: origin.y + ih * s / 2)
                Path { p in
                    p.addRect(CGRect(origin: .zero, size: g.size).insetBy(dx: -400, dy: -400))
                    p.addRect(liveFrame)
                }
                .fill(cropping ? Color.black.opacity(0.62) : matte, style: FillStyle(eoFill: true))
                .allowsHitTesting(false)
                if cropping {
                    CropFrameOverlay(rect: liveFrame, grid: desktop || drag != .zero || corner != nil || geo.upright != Upright(),
                                     edges: desktop)
                        .allowsHitTesting(false)
                    ForEach(0..<(desktop ? 8 : 4), id: \.self) { i in
                        handle(i, live: liveFrame, committed: frame, iw * s, ih * s, nb)
                    }
                }
            }
            .frame(width: g.size.width, height: g.size.height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(pan(nb, iw, ih, s), isEnabled: cropping)
            .animation(.snappy(duration: 0.25), value: geo.crop)
        }
    }

    private func liveBox(_ nb: CGRect, _ w: CGFloat, _ h: CGFloat) -> CGRect {
        var b = nb.offsetBy(dx: -drag.width / w, dy: -drag.height / h)
        b.origin.x = min(max(b.minX, 0), 1 - b.width)
        b.origin.y = min(max(b.minY, 0), 1 - b.height)
        return b
    }

    private func pan(_ nb: CGRect, _ iw: CGFloat, _ ih: CGFloat, _ s: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { v in drag = v.translation }
            .onEnded { _ in
                let b = liveBox(nb, iw * s, ih * s)
                drag = .zero
                if b != nb { geo.place(b, iw, ih) }
            }
    }

    // Corners: 0 top-left, 1 top-right, 2 bottom-left, 3 bottom-right. Edges (the Mac's): 4 top, 5 bottom, 6 left, 7 right.
    private func cornerFrame(_ f: CGRect) -> CGRect {
        guard let (i, d) = corner else { return f }
        var minX = f.minX, minY = f.minY, maxX = f.maxX, maxY = f.maxY
        if i < 4 {
            if i == 0 || i == 2 { minX += d.width } else { maxX += d.width }
            if i == 0 || i == 1 { minY += d.height } else { maxY += d.height }
        } else {
            switch i {
            case 4: minY += d.height
            case 5: maxY += d.height
            case 6: minX += d.width
            default: maxX += d.width
            }
        }
        if let p = CropRatio.parts(geo.crop), geo.crop != "free" {
            if i < 4 {
                // Keep the ratio: follow the width, move the free edge.
                let h = (maxX - minX) * p.1 / p.0
                if i == 0 || i == 1 { minY = maxY - h } else { maxY = minY + h }
            } else if i < 6 {
                // An edge: the other side follows, about the middle.
                let w = (maxY - minY) * p.0 / p.1
                minX = f.midX - w / 2
                maxX = f.midX + w / 2
            } else {
                let h = (maxX - minX) * p.1 / p.0
                minY = f.midY - h / 2
                maxY = f.midY + h / 2
            }
        }
        return CGRect(x: min(minX, maxX - 40), y: min(minY, maxY - 40), width: max(maxX - minX, 40), height: max(maxY - minY, 40))
    }

    private func handle(_ i: Int, live f: CGRect, committed: CGRect, _ w: CGFloat, _ h: CGFloat, _ nb: CGRect) -> some View {
        let x = i == 4 || i == 5 ? f.midX : (i == 0 || i == 2 || i == 6) ? f.minX : f.maxX
        let y = i == 6 || i == 7 ? f.midY : (i == 0 || i == 1 || i == 4) ? f.minY : f.maxY
        return Color.clear
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .position(x: x, y: y)
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { v in corner = (i, v.translation) }
                    .onEnded { _ in
                        // Screen frame -> fractions of the photo (w × h is the photo's size on screen).
                        let moved = cornerFrame(committed)
                        corner = nil
                        let r = CGRect(x: nb.minX + (moved.minX - committed.minX) / w, y: nb.minY + (moved.minY - committed.minY) / h,
                                       width: moved.width / w, height: moved.height / h)
                        if geo.crop == "original" { geo.crop = "free" }
                        geo.place(r, image.size.width, image.size.height)
                    }
            )
            // On the Mac the handles are elements of their own (the editor check drags them by name).
            .accessibilityElement()
            .accessibilityLabel("裁剪框" + ["左上角", "右上角", "左下角", "右下角", "上边", "下边", "左边", "右边"][i])
            .accessibilityIdentifier("crop-handle-\(i)")
            .accessibilityHidden(!desktop)
    }
}

/// White frame, corner marks, and thirds while the crop moves.
struct CropFrameOverlay: View {
    let rect: CGRect
    let grid: Bool
    /// Marks in the middle of each edge, where the Mac editor's edge handles are.
    var edges = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            Path { p in p.addRect(rect) }
                .stroke(Color.white.opacity(0.9), lineWidth: 1)
            if grid {
                Path { p in
                    for i in 1...2 {
                        let x = rect.minX + rect.width * CGFloat(i) / 3
                        let y = rect.minY + rect.height * CGFloat(i) / 3
                        p.move(to: CGPoint(x: x, y: rect.minY)); p.addLine(to: CGPoint(x: x, y: rect.maxY))
                        p.move(to: CGPoint(x: rect.minX, y: y)); p.addLine(to: CGPoint(x: rect.maxX, y: y))
                    }
                }
                .stroke(Color.white.opacity(0.45), lineWidth: 0.5)
            }
            Path { p in
                let l: CGFloat = 18
                for (x, y, sx, sy) in [(rect.minX, rect.minY, 1.0, 1.0), (rect.maxX, rect.minY, -1.0, 1.0),
                                       (rect.minX, rect.maxY, 1.0, -1.0), (rect.maxX, rect.maxY, -1.0, -1.0)] {
                    p.move(to: CGPoint(x: x + sx * l, y: y)); p.addLine(to: CGPoint(x: x, y: y)); p.addLine(to: CGPoint(x: x, y: y + sy * l))
                }
            }
            .stroke(Color.white, style: StrokeStyle(lineWidth: 3, lineCap: .square))
            if edges {
                Path { p in
                    let l: CGFloat = 12
                    p.move(to: CGPoint(x: rect.midX - l, y: rect.minY)); p.addLine(to: CGPoint(x: rect.midX + l, y: rect.minY))
                    p.move(to: CGPoint(x: rect.midX - l, y: rect.maxY)); p.addLine(to: CGPoint(x: rect.midX + l, y: rect.maxY))
                    p.move(to: CGPoint(x: rect.minX, y: rect.midY - l)); p.addLine(to: CGPoint(x: rect.minX, y: rect.midY + l))
                    p.move(to: CGPoint(x: rect.maxX, y: rect.midY - l)); p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY + l))
                }
                .stroke(Color.white, style: StrokeStyle(lineWidth: 3, lineCap: .square))
            }
        }
    }
}

// MARK: - controls

/// A round dial like the ones in Photos: icon, or the value while selected; a ring once moved.
struct AdjustDial: View {
    let title: String
    let symbol: String
    let value: Double?
    let on: Bool
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    Circle().fill(Color.white.opacity(selected ? 0.16 : 0.07))
                    Circle().strokeBorder(Color.white.opacity(selected ? 0.9 : 0.18), lineWidth: selected ? 1.5 : 1)
                    if on {
                        let frac = min(abs(value ?? 100) / 100, 1)
                        Circle()
                            .trim(from: 0, to: frac)
                            .stroke(Color.yellow, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .scaleEffect(x: (value ?? 1) < 0 ? -1 : 1, y: 1)
                            .padding(1.5)
                    }
                    if selected, let value {
                        Text(value == 0 ? "0" : "\(value > 0 ? "+" : "")\(Int(value))")
                            .font(.footnote.weight(.semibold)).numbers()
                    } else {
                        Image(systemName: symbol).font(.system(size: 17, weight: .medium))
                    }
                }
                .frame(width: 52, height: 52)
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(selected ? .white : .white.opacity(0.6))
                    .lineLimit(1)
                    .fixedSize()
            }
            .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(value.map { "\(Int($0))" } ?? (on ? "开" : "关"))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A horizontal ruler: drag the ticks under the center mark. Snaps to 0 with a tap of haptics; double-tap resets.
struct RulerSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double = 1
    /// Points per unit.
    var unit: CGFloat = 3
    var majorEvery: Double = 10
    @State private var start: Double?

    var body: some View {
        Canvas { ctx, size in
            let mid = size.width / 2
            let minor = majorEvery / 5
            var v = (range.lowerBound / minor).rounded(.up) * minor
            while v <= range.upperBound + 0.0001 {
                let x = mid + CGFloat(v - value) * unit
                if x >= -2 && x <= size.width + 2 {
                    let major = abs(v.truncatingRemainder(dividingBy: majorEvery)) < 0.0001
                    let zero = abs(v) < 0.0001
                    let h: CGFloat = zero ? 22 : (major ? 16 : 9)
                    let fade = 1 - min(abs(x - mid) / mid, 1) * 0.75
                    var p = Path()
                    p.move(to: CGPoint(x: x, y: size.height / 2 - h / 2))
                    p.addLine(to: CGPoint(x: x, y: size.height / 2 + h / 2))
                    ctx.stroke(p, with: .color(.white.opacity((zero ? 0.95 : 0.5) * fade)), lineWidth: zero ? 1.5 : 1)
                }
                v += minor
            }
            var c = Path()
            c.move(to: CGPoint(x: mid, y: 4))
            c.addLine(to: CGPoint(x: mid, y: size.height - 4))
            ctx.stroke(c, with: .color(.accentColor), lineWidth: 2)
        }
        .frame(height: 44)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { g in
                    if start == nil { start = value }
                    var v = (start ?? 0) - Double(g.translation.width / unit)
                    v = (v / step).rounded() * step
                    v = min(max(v, range.lowerBound), range.upperBound)
                    if abs(v) < step * 2.5 && range.contains(0) { v = 0 }
                    if v != value { value = v }
                }
                .onEnded { _ in start = nil }
        )
        .onTapGesture(count: 2) { value = 0 }
        .sensoryFeedback(trigger: value) { old, new in new == 0 && old != 0 ? .impact(weight: .medium) : nil }
        .accessibilityElement()
        .accessibilityLabel("数值")
        .accessibilityValue(step < 1 ? String(format: "%.1f", value) : "\(Int(value))")
        .accessibilityAdjustableAction { dir in
            switch dir {
            case .increment: value = min(value + step * 5, range.upperBound)
            case .decrement: value = max(value - step * 5, range.lowerBound)
            @unknown default: break
            }
        }
    }
}
