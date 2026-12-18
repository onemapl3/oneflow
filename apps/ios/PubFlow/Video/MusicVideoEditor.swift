import AVFoundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct MusicVideoEditor: View {
    @ObservedObject var session: VideoSession
    /// The 发布稿 (its draft): the cut 导出 makes is the one 发布 uses.
    let owner: UUID
    let pid: UUID
    /// The collection the 发布稿 was made from: where 添加照片 starts.
    let cid: UUID?
    /// 复制一份再改, for a 发布稿 that went out and cannot be changed: makes a copy and goes to it. Nil: none offered.
    var onCopy: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: Store
    @State private var panel: Panel?
    /// 画幅, 边框, 水印: opened in the dock, so the picture stays whole above it and changes as they are chosen.
    @State private var tool: Tool?
    @State private var selected: String?
    @State private var exporting = false
    @State private var choosingSong = false
    @State private var trimming = false
    @State private var adding = false
    /// A word over the picture for a moment (水印, 移除), with 撤销 when it took something away.
    @State private var flash: Flash?

    struct Flash: Equatable {
        var text: String
        var undo = false
    }

    enum Panel: String, Identifiable {
        case length
        var id: String { rawValue }
    }

    enum Tool: String { case aspect, border, mark }

    @State private var column: CGFloat = .infinity

    var body: some View {
        let _ = hangMark("editor body")
        ZStack {
            Color.black.ignoresSafeArea()
            MusicVideoStage(session: session)
                .ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                StoryBars(session: session)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: column)
            .background(alignment: .top) {
                LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 170)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                Dock {
                    PhotoStrip(session: session, selected: $selected, onAdd: { adding = true }, onPick: pick)
                    if let id = selected, !session.locked, session.slide(id) != nil {
                        PhotoLengthPanel(session: session, id: id, onDone: { selected = nil }, onRemove: { remove(id) })
                            .padding(.horizontal, 16)
                            .padding(.top, 10)
                    } else if let t = tool, !session.locked {
                        toolPanel(t)
                            .padding(.horizontal, 16)
                            .padding(.top, 10)
                    } else {
                        knobs
                            .padding(.horizontal, 16)
                            .padding(.top, 12)
                    }
                    // For VoiceOver and the tests: how many photos and how long.
                    Color.clear.frame(width: 1, height: 1)
                        .accessibilityElement()
                        .accessibilityLabel("\(session.slides.count) 张 · 共 \(VideoClock.seconds(session.timeline.total))")
                        .accessibilityIdentifier("photos-summary")
                }
            }
            .frame(maxWidth: column)
        }
        .environment(\.colorScheme, .dark)
        .environment(\.stageColumn, column)
        .stageColumn(session: session, $column)
        .overlay(alignment: .bottom) { flashView }
        .sheet(item: $panel) { p in
            Group {
                switch p {
                case .length: LengthPanel(session: session)
                }
            }
            .presentationDetents([.height(400), .large])
            .presentationDragIndicator(.visible)
            // Solid, not glass: over the full-screen picture glass left the words hard to read.
            .presentationBackground(Color(white: 0.11))
            .environment(\.colorScheme, .dark)
            .appEnv()
        }
        .sheet(isPresented: $exporting) {
            ExportPanel(session: session, owner: owner)
                .presentationDetents([.height(360)])
                .presentationDragIndicator(.visible)
                .presentationBackground(Color(white: 0.11))
                .environment(\.colorScheme, .dark)
                .appEnv()
        }
        .sheet(isPresented: $choosingSong) {
            SongPicker(session: session) { used in
                choosingSong = false
                if used { Task { try? await Task.sleep(for: .milliseconds(450)); trimming = true } }
            }
            .appEnv()
        }
        .fullScreenCover(isPresented: $trimming) {
            TrimView(session: session)
                .appEnv()
        }
        .sheet(isPresented: $adding) {
            VideoPhotoPicker(pid: pid, cid: cid, have: Set(session.slides.map(\.photo))) { picked in
                session.addPhotos(picked, after: selected, ratios: ratios(of: picked + session.slides.map(\.photo)))
            }
            .appEnv()
        }
        .onAppear {
            session.hold(true)
        }
        .task {
            try? await Task.sleep(for: .milliseconds(450))
            if !Task.isCancelled && !session.playing && !session.timeline.clips.isEmpty { session.togglePlay() }
        }
        .onDisappear {
            session.pause()
            session.hold(false)
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.body.weight(.semibold)).frame(width: 38, height: 38)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("关闭")
            .accessibilityIdentifier("video-done")
            Spacer(minLength: 0)
            songCapsule
            Spacer(minLength: 0)
            Button {
                session.pause()
                exporting = true
            } label: {
                Text("导出").font(.subheadline.weight(.semibold)).padding(.horizontal, 6)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .disabled(session.timeline.clips.isEmpty)
            .accessibilityIdentifier("video-export")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.top, 4)
    }

    /// The song and the part used, in a capsule; tapped: 截取 (with no song yet, or its file gone: the songs).
    private var songCapsule: some View {
        let e = session.edit
        let tl = session.timeline
        return Button {
            guard !session.locked else { return }
            session.pause()
            if e.song == nil || session.songMissing { choosingSong = true } else { trimming = true }
        } label: {
            HStack(spacing: 7) {
                SongCover(title: e.songTitle ?? "", size: 22)
                    .clipShape(Circle())
                if e.song == nil {
                    Text("选择音乐").font(.subheadline.weight(.semibold))
                } else if session.songMissing {
                    Text("找不到这首歌，点按重选").font(.subheadline.weight(.semibold)).foregroundStyle(.orange)
                } else {
                    Text(e.songTitle ?? "").font(.subheadline.weight(.semibold)).lineLimit(1)
                    Text("\(VideoClock.minute(tl.songStart))–\(VideoClock.minute(tl.songStart + tl.total))")
                        .font(.subheadline.monospacedDigit()).foregroundStyle(.white.opacity(0.72))
                }
            }
            .padding(.leading, 8).padding(.trailing, 14)
            .frame(height: 36)
            .background(.ultraThinMaterial, in: Capsule())
            .frame(maxWidth: 240)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(e.song == nil ? "选择音乐" : "音乐：\(e.songTitle ?? "")，\(VideoClock.minute(tl.songStart)) 到 \(VideoClock.minute(tl.songStart + tl.total))")
        .accessibilityHint("截取用的一段")
        .accessibilityIdentifier("music-row")
    }

    /// A photo tapped: picked (again: let go), the video stands on it.
    private func pick(_ id: String) {
        guard !session.locked else { return }
        if selected == id {
            selected = nil
            return
        }
        selected = id
        session.pause()
        if let c = session.timeline.clips.first(where: { $0.id == id }) {
            session.seek(c.t0 + min(1.0 / 30, c.length / 2), exact: true)
        }
    }

    private func remove(_ id: String) {
        session.removeSlide(id)
        selected = nil
        show(Flash(text: "已移除这张照片", undo: true))
    }

    // MARK: 画幅, 每张, 水印

    private var knobs: some View {
        let e = session.edit
        return Group {
            if session.locked {
                // Already sent: the cut is what went out. Said, with the way on: a copy that can be changed.
                HStack(spacing: 12) {
                    Text("已发布，成片不能再改")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.7))
                        .accessibilityIdentifier("video-locked")
                    Spacer(minLength: 0)
                    if let onCopy {
                        Button(action: onCopy) {
                            Label("复制一份再改", systemImage: "plus.square.on.square")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 16)
                                .frame(minHeight: 44)
                                .background(Color.accentColor, in: Capsule())
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("video-copy")
                    }
                }
                .frame(minHeight: 50)
            } else {
                HStack(spacing: 8) {
                    knob("画幅", e.aspect.title) { tool = .aspect }
                        .accessibilityIdentifier("tile-aspect")
                    knob("边框", e.border == .none ? "无" : "\(e.border.title) \(e.borderColor.title)") { tool = .border }
                        .accessibilityIdentifier("tile-border")
                    knob("水印", !e.mark ? "无" : e.markSpot == .auto ? "开" : e.markSpot.title) { tool = .mark }
                        .accessibilityIdentifier("tile-mark")
                    knob("每张", e.beatsPerPhoto != nil ? "按拍" : VideoClock.seconds(e.perPhoto)) { panel = .length }
                        .accessibilityIdentifier("tile-length")
                }
            }
        }
    }

    private func knob(_ key: String, _ value: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Text(key).font(.caption).foregroundStyle(.white.opacity(0.6))
                Text(value).font(.subheadline.weight(.semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func toolPanel(_ t: Tool) -> some View {
        switch t {
        case .aspect: AspectPanel(session: session) { tool = nil }
        case .border: BorderPanel(session: session) { tool = nil }
        case .mark: MarkPanel(session: session) { tool = nil }
        }
    }

    // MARK: words over the picture

    private func show(_ f: Flash) {
        withAnimation(.easeOut(duration: 0.15)) { flash = f }
        Task {
            try? await Task.sleep(for: .seconds(f.undo ? 3 : 1.4))
            if flash == f { withAnimation(.easeIn(duration: 0.2)) { flash = nil } }
        }
    }

    @ViewBuilder
    private var flashView: some View {
        if let flash {
            HStack(spacing: 14) {
                Text(flash.text)
                if flash.undo {
                    Button("撤销") {
                        session.undoLast()
                        self.flash = nil
                    }
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("flash-undo")
                }
            }
            .font(.subheadline)
            .foregroundStyle(.white)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(.black.opacity(0.78), in: Capsule())
            .padding(.bottom, 170)
            .transition(.opacity)
            .accessibilityIdentifier("video-flash")
        }
    }

    private func ratios(of ids: [String]) -> [String: Double] {
        guard let p = store.project(pid) else { return [:] }
        var out: [String: Double] = [:]
        for id in ids { if let it = p.item(id) { out[id] = Double(it.ratio) } }
        return out
    }
}

struct MusicVideoStage: View {
    @ObservedObject var session: VideoSession

    var body: some View {
        let _ = hangMark("stage body")
        GeometryReader { g in
            let a = CGFloat(session.edit.aspect.ratio)
            let w = min(g.size.width, g.size.height * a)
            let h = w / a
            MusicVideoPreview(session: session, showsPlay: false, rounded: false)
                .frame(width: w, height: h)
                .position(x: g.size.width / 2, y: max(h / 2, g.size.height / 2 - 16))
        }
    }
}

/// One bar a photo across the top, as stories show it: the ones played full, the one on screen as far as it has played.
struct StoryBars: View {
    @ObservedObject var session: VideoSession

    var body: some View {
        let _ = hangMark("bars body")
        let tl = session.timeline
        let t = session.time
        HStack(spacing: 3) {
            ForEach(Array(tl.clips.prefix(40).enumerated()), id: \.offset) { _, c in
                let done = t >= c.t1 ? 1.0 : t <= c.t0 ? 0.0 : (t - c.t0) / max(0.01, c.length)
                GeometryReader { g in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.3))
                        Capsule().fill(.white.opacity(0.9)).frame(width: g.size.width * done)
                    }
                }
                .frame(height: 2.5)
            }
        }
        .allowsHitTesting(false)
    }
}

/// The frosted dark band the controls sit on, over the bottom of the picture, fading in at its top.
struct Dock<Content: View>: View {
    @ViewBuilder let content: Content
    @Environment(\.stageColumn) private var column

    var body: some View {
        VStack(spacing: 0) { content }
            .padding(.top, 14)
            .padding(.bottom, 10)
            .frame(maxWidth: column)
            .background {
                Rectangle().fill(.ultraThinMaterial)
                    .overlay(Color.black.opacity(0.35))
                    .mask {
                        VStack(spacing: 0) {
                            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 28)
                            Color.black
                        }
                    }
                    .padding(.top, -28)
                    .ignoresSafeArea(edges: .bottom)
            }
    }
}

/// The photos in order, large enough to tell apart, each with its seconds; tap one to pick it, hold and drag to move
/// it; + adds photos.
private struct PhotoStrip: View {
    @ObservedObject var session: VideoSession
    @EnvironmentObject private var library: PhotoLibrary
    @Binding var selected: String?
    let onAdd: () -> Void
    let onPick: (String) -> Void

    var body: some View {
        let _ = hangMark("strip body")
        let slides = session.slides
        let lengths = Dictionary(session.timeline.clips.map { ($0.id, $0.length) }, uniquingKeysWith: { a, _ in a })
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(slides.enumerated()), id: \.element.id) { i, s in
                        thumb(i, s, lengths[s.id])
                            .id(s.id)
                    }
                    if !session.locked {
                        Button(action: onAdd) {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.secondary.opacity(0.45), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                                .frame(width: 58, height: 58)
                                .overlay { Image(systemName: "plus").font(.title2.weight(.light)).foregroundStyle(.secondary) }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("添加照片")
                        .accessibilityIdentifier("photos-add")
                    }
                }
                .padding(.horizontal, 16)
            }
            .accessibilityIdentifier("video-photo-strip")
            .onChange(of: selected) { _, id in
                if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
            }
        }
        .frame(height: 62)
    }

    private func thumb(_ i: Int, _ s: VideoSlide, _ length: Double?) -> some View {
        let on = selected == s.id
        let own = s.seconds != nil
        return Group {
            if let item = session.source.items[s.photo] {
                ItemThumb(item: item, side: 220)
            } else {
                Color.gray.opacity(0.2)
            }
        }
        .frame(width: 58, height: 58)
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(alignment: .topLeading) {
            Text("\(i + 1)").font(.caption2.weight(.semibold)).foregroundStyle(.white)
                .shadow(color: .black.opacity(0.6), radius: 2).padding(5)
        }
        .overlay(alignment: .bottomLeading) {
            Text(length.map { VideoClock.seconds($0).replacingOccurrences(of: " 秒", with: "s") } ?? "超出")
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 5).padding(.vertical, 1)
                .background(on || own ? Color.accentColor : Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 5))
                .padding(5)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(on ? Color.accentColor : .clear, lineWidth: 2.5)
        }
        .opacity(length == nil ? 0.5 : 1)
        .contentShape(Rectangle())
        .onTapGesture { onPick(s.id) }
        .draggable(s.id) {
            if let item = session.source.items[s.photo] { DragThumb(item: item, library: library) }
        }
        .dropDestination(for: String.self) { ids, _ in
            guard let from = ids.first, from != s.id, !session.locked else { return false }
            let all = session.slides
            guard let a = all.firstIndex(where: { $0.id == from }), let b = all.firstIndex(where: { $0.id == s.id }) else { return false }
            session.moveSlides(from: IndexSet(integer: a), to: b > a ? b + 1 : b)
            return true
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("第 \(i + 1) 张，\(length.map(VideoClock.seconds) ?? "超出时长")")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("clip-\(i)")
    }
}

private struct PhotoLengthPanel: View {
    @ObservedObject var session: VideoSession
    let id: String
    let onDone: () -> Void
    let onRemove: () -> Void

    private static let common = [1.0, 2.5, 3.5, 5.0]

    var body: some View {
        let e = session.edit
        let byBeats = e.beatsPerPhoto != nil
        let index = session.slides.firstIndex { $0.id == id }
        let len = e.seconds(of: id)
        let actual = session.timeline.clips.first { $0.id == id }?.length
        let tl = session.timeline
        VStack(spacing: 0) {
            HStack {
                Text(index.map { "第 \($0 + 1) 张" } ?? "这张照片").font(.headline)
                Spacer()
                Button("移除", role: .destructive, action: onRemove)
                    .foregroundStyle(.red)
                    .padding(.trailing, 18)
                    .accessibilityIdentifier("photo-remove")
                Button("完成", action: onDone)
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("photo-done")
            }
            if byBeats {
                Text("按拍切换 · 约 \(VideoClock.seconds(actual ?? len))")
                    .font(.title2.weight(.semibold).monospacedDigit())
                    .padding(.top, 14)
                Text("在「每张」里改回按秒后，可以单独设这张的时长").font(.footnote).foregroundStyle(.secondary).padding(.top, 6)
            } else {
                HStack(spacing: 28) {
                    round("minus") { set(len - 0.5) }
                        .disabled(len <= VideoEdit.perPhotoRange.lowerBound)
                        .accessibilityLabel("短半秒")
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(Self.number(len)).font(.system(size: 34, weight: .semibold).monospacedDigit())
                        Text("秒").font(.headline).foregroundStyle(.secondary)
                    }
                    .frame(minWidth: 110)
                    .accessibilityIdentifier("photo-length")
                    round("plus") { set(len + 0.5) }
                        .disabled(len >= VideoEdit.perPhotoRange.upperBound)
                        .accessibilityLabel("长半秒")
                }
                .padding(.top, 6)
                HStack(spacing: 8) {
                    ForEach(Self.common, id: \.self) { v in
                        chip(VideoClock.seconds(v), on: abs(len - v) < 0.01) { set(v) }
                            .accessibilityIdentifier("photo-chip-\(Self.number(v))")
                    }
                }
                .padding(.top, 12)
                Text("其余照片不变，音乐跟着变成 \(VideoClock.minute(tl.songStart)) – \(VideoClock.minute(tl.songStart + tl.total))")
                    .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    .padding(.top, 10)
            }
        }
    }

    private func round(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.title3.weight(.medium))
                .frame(width: 44, height: 44)
                .background(.white.opacity(0.14), in: Circle())
        }
        .buttonStyle(.plain)
    }

    /// Its own length, or none when it is the common one.
    private func set(_ v: Double) {
        let r = VideoEdit.perPhotoRange
        let v = (min(max(v, r.lowerBound), r.upperBound) * 10).rounded() / 10
        session.updateSlide(id) { $0.seconds = v == session.edit.perPhoto ? nil : v }
    }

    /// 3.5, 2 (no trailing .0).
    static func number(_ v: Double) -> String {
        let r = (v * 10).rounded() / 10
        return r == r.rounded() ? String(format: "%.0f", r) : String(format: "%.1f", r)
    }
}

/// A square standing for a song: a soft gradient of its own (no artwork in the files), a note on it.
struct SongCover: View {
    let title: String
    var size: CGFloat = 44

    private static let pairs: [(UInt32, UInt32)] = [
        (0xC9A27A, 0x7C5B44), (0x8BA7B5, 0x45606E), (0xD9B26B, 0x9A6A3A),
        (0x9FB89E, 0x4F6A55), (0xB9A6C9, 0x6B5A82), (0xE3A08E, 0xA2523F),
    ]

    var body: some View {
        let k = title.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF } % Self.pairs.count
        let p = Self.pairs[k]
        RoundedRectangle(cornerRadius: size * 0.2, style: .continuous)
            .fill(LinearGradient(colors: [Color(hex: p.0), Color(hex: p.1)], startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: size, height: size)
            .overlay { Image(systemName: "music.note").font(.system(size: size * 0.38, weight: .medium)).foregroundStyle(.white.opacity(0.9)) }
    }
}

// MARK: - panels

struct AspectPanel: View {
    @ObservedObject var session: VideoSession
    let done: () -> Void

    var body: some View {
        let now = session.edit.aspect
        let fill = session.edit.backdrop
        VStack(alignment: .leading, spacing: 12) {
            ToolHeader("画幅", done: done)
            HStack(spacing: 6) {
                ForEach(VideoAspect.allCases) { a in
                    Button { session.setAspect(a) } label: {
                        VStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 3)
                                .strokeBorder(a == now ? Color.accentColor : Color.white.opacity(0.5), lineWidth: 2)
                                .frame(width: a.ratio >= 1 ? 34 : 34 * a.ratio, height: a.ratio >= 1 ? 34 / a.ratio : 34)
                                .frame(width: 38, height: 38)
                            Text(a.title).font(.footnote.weight(.semibold))
                        }
                        .foregroundStyle(a == now ? Color.accentColor : Color.white)
                        .frame(maxWidth: .infinity)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(a.title)、\(a.note)")
                    .accessibilityAddTraits(a == now ? .isSelected : [])
                    .accessibilityIdentifier("aspect-\(a.rawValue)")
                }
            }
            ToolRow("空白处") {
                ForEach(VideoFit.offered) { f in
                    chip(f.title, on: fill == f) { session.change { $0.fit = f } }
                        .accessibilityIdentifier("fill-\(f.rawValue)")
                }
            }
        }
    }
}

/// 边框: a frame round each photo, how wide and what colour; the photo and its frame go whole into the 画幅.
struct BorderPanel: View {
    @ObservedObject var session: VideoSession
    let done: () -> Void

    var body: some View {
        let e = session.edit
        VStack(alignment: .leading, spacing: 12) {
            ToolHeader("边框", done: done)
            ToolRow("宽度") {
                ForEach(VideoBorder.allCases) { b in
                    chip(b.title, on: e.border == b) { session.change { $0.border = b } }
                        .accessibilityIdentifier("border-\(b.rawValue)")
                }
            }
            ToolRow("颜色") {
                ForEach(VideoBorderColor.allCases) { c in
                    chip(c.title, on: e.borderColor == c) {
                        session.change { x in
                            x.borderColor = c
                            // A colour chosen with no frame: a thin one, or nothing would change on the picture.
                            if x.border == .none { x.border = .thin }
                        }
                    }
                    .accessibilityIdentifier("border-color-\(c.rawValue)")
                }
            }
        }
    }
}

/// 水印: none, or one of the signatures the app has (设置里的水印, 我的水印, 水印套件), and where it goes.
struct MarkPanel: View {
    @ObservedObject var session: VideoSession
    let done: () -> Void

    private struct Choice: Identifiable {
        var id: String
        var sign: SignatureSettings
    }

    private var choices: [Choice] {
        let base = session.source.signature
        // No name typed and nothing else set (a new install): no empty tile for it.
        let named = !Signature.blank(base)
        var out = named ? [Choice(id: "app", sign: base)] : []
        var seen: Set<String> = named ? [base.cacheKey] : []
        func add(_ id: String, _ s: SignatureSettings) {
            if seen.insert(s.cacheKey).inserted { out.append(Choice(id: id, sign: s)) }
        }
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: MarkStore.folder.path)) ?? [])
            .filter { $0.hasSuffix(".png") }.sorted()
        for f in files {
            var s = base
            s.image = f
            s.kit = nil
            add("image-\(f)", s)
        }
        for k in MarkKits.installed() {
            var s = base
            s.kit = k.id
            add("kit-\(k.id)", s)
        }
        return out
    }

    var body: some View {
        let e = session.edit
        let current = (e.markSign ?? session.source.signature).cacheKey
        VStack(alignment: .leading, spacing: 12) {
            ToolHeader("水印", done: done)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    tile(on: !e.mark || Signature.blank(e.markSign ?? session.source.signature), id: "mark-none") {
                        Text("无").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    } action: { session.change { $0.mark = false } }
                    ForEach(choices) { c in
                        tile(on: e.mark && c.sign.cacheKey == current, id: "mark-\(c.id)") {
                            Image(uiImage: Signature.image(c.sign))
                                .resizable().scaledToFit().padding(.horizontal, 10).padding(.vertical, 8)
                        } action: {
                            session.change { x in
                                x.mark = true
                                x.markSign = c.id == "app" ? nil : c.sign
                            }
                        }
                    }
                }
            }
            ToolRow("位置") {
                ForEach(VideoMarkSpot.allCases) { m in
                    chip(m.title, on: e.markSpot == m) {
                        session.change { x in
                            x.markSpot = m
                            x.mark = true
                        }
                    }
                    .accessibilityIdentifier("mark-spot-\(m.rawValue)")
                }
            }
        }
    }

    private func tile<Content: View>(on: Bool, id: String, @ViewBuilder _ content: () -> Content, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            content()
                .frame(width: 88, height: 48)
                .background(Color(white: 0.5).opacity(0.55), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(on ? Color.accentColor : .clear, lineWidth: 2.5)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier(id)
    }
}

/// The title of a tool in the dock with 完成.
struct ToolHeader: View {
    let title: String
    let done: () -> Void

    init(_ title: String, done: @escaping () -> Void) {
        self.title = title
        self.done = done
    }

    var body: some View {
        HStack {
            Text(title).font(.headline)
            Spacer()
            Button("完成", action: done)
                .fontWeight(.semibold)
                .accessibilityIdentifier("panel-done")
        }
    }
}

/// A label with its choices in one row.
struct ToolRow<Content: View>: View {
    let label: String
    @ViewBuilder let content: Content

    init(_ label: String, @ViewBuilder content: () -> Content) {
        self.label = label
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(label).font(.footnote).foregroundStyle(.white.opacity(0.6)).frame(width: 44, alignment: .leading)
            content
        }
    }
}


// MARK: - 截取音乐

struct TrimView: View {
    @ObservedObject var session: VideoSession
    /// 发表为音乐图集, for a 发布稿's 配乐 only (`DraftBGM.album`); nil in the music video's editor.
    var album: Binding<Bool>? = nil
    /// Where the 音乐图集's song stops (`DraftBGM.end`, nil: its end).
    var albumEnd: Binding<Double?>? = nil
    /// The 发布稿 the 音乐图集 shows.
    var albumPhotos: AlbumPhotos? = nil
    /// The switch and the end as they are here, given at the start and told back through `album` and `albumEnd`: read
    /// through the binding, the page's first drawing had the switch as it was before the 配乐 opened (on, it showed the
    /// music video's page).
    @State private var albumOn: Bool
    @State private var stop: Double?
    /// Between the bars over the top and the controls at the bottom (on screen): where the 音乐图集's photo sits clear.
    @State private var overTop: CGFloat = 0
    @State private var dockTop: CGFloat = 0
    @Environment(\.dismiss) private var dismiss
    @State private var choosing = false
    /// The song as it was when this opened, for back.
    @State private var was: (song: String?, id: String?, start: Double?)?
    @State private var wasAlbum: (on: Bool, end: Double?)?
    /// Where the part starts while the finger moves it.
    @State private var dragging: Double?
    @State private var column: CGFloat = .infinity
    /// The 音乐图集 playing, and a drag on its song.
    @StateObject private var slides = AlbumPreview()
    @State private var albumDrag: AlbumDrag?

    init(session: VideoSession, album: Binding<Bool>? = nil, albumEnd: Binding<Double?>? = nil, albumPhotos: AlbumPhotos? = nil,
         albumNow: (on: Bool, end: Double?) = (false, nil)) {
        self.session = session
        self.album = album
        self.albumEnd = albumEnd
        self.albumPhotos = albumPhotos
        _albumOn = State(initialValue: albumNow.on)
        _stop = State(initialValue: albumNow.end)
    }

    /// It shows the 音乐图集.
    private var asAlbum: Bool { album != nil && albumOn && albumPhotos != nil }

    /// The 音乐图集's part of the song as kept: from the part's start (not held to the photos' length) to its end.
    private var albumPart: (start: Double, end: Double) {
        let r = DraftBGM(start: session.edit.songStart, end: stop).albumRange(length: session.songLength)
        return (r.start, r.end ?? r.start)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if asAlbum, let albumPhotos {
                AlbumStage(photos: albumPhotos, preview: slides, room: overTop < dockTop - 40 ? overTop...dockTop : nil)
                    .padding(.top, overTop)
                    .ignoresSafeArea()
            } else {
                MusicVideoStage(session: session)
                    .ignoresSafeArea()
            }
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    topBar
                    if asAlbum {
                        AlbumBars(count: slides.count, page: slides.page, clock: slides.clock)
                            .padding(.horizontal, 16)
                            .padding(.top, 10)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).maxY + 8 } action: { overTop = $0 }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: column)
            .background(alignment: .top) {
                LinearGradient(colors: [.black.opacity(0.55), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 150)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                Dock {
                    if asAlbum { albumControls } else { songControls }
                    if album != nil {
                        RowSwitch(title: "发表为音乐图集", isOn: $albumOn) { Text("发表为音乐图集") }
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16)
                            .padding(.top, 12)
                            .accessibilityIdentifier("trim-album")
                    }
                    Button {
                        dismiss()
                    } label: {
                        Text("应用").font(.headline).frame(maxWidth: .infinity, minHeight: 46)
                    }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                    .accessibilityIdentifier("trim-apply")
                }
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY - 14 } action: { dockTop = $0 }
            }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .environment(\.stageColumn, column)
        .stageColumn(session: session, $column)
        .onAppear {
            if was == nil { was = (session.edit.song, session.edit.songID, session.edit.songStart) }
            if wasAlbum == nil, album != nil { wasAlbum = (albumOn, stop) }
            play()
        }
        .onDisappear {
            session.pause()
            slides.pause()
        }
        // The switch turned: the other way of showing it plays.
        .onChange(of: asAlbum) { _, _ in play() }
        .onChange(of: albumOn) { _, on in album?.wrappedValue = on }
        .onChange(of: stop) { _, t in albumEnd?.wrappedValue = t }
        // The song read (its length known), or another song: the 音乐图集 plays it from its start.
        .onChange(of: session.songLength) { _, _ in if asAlbum { playAlbum(restart: !slides.playing) } }
        .onChange(of: session.edit.song) { _, _ in stop = nil }
        // The music taken off (换歌 → 不使用音乐): nothing left to cut, so this closes too once the songs have.
        .sheet(isPresented: $choosing, onDismiss: { if session.edit.song == nil { dismiss() } }) {
            SongPicker(session: session) { used in
                choosing = false
                if used { play() }
            }
            .appEnv()
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button { back() } label: {
                Image(systemName: "chevron.left").font(.body.weight(.semibold)).frame(width: 38, height: 38)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("返回")
            .accessibilityIdentifier("trim-back")
            Spacer(minLength: 0)
            HStack(spacing: 7) {
                SongCover(title: session.edit.songTitle ?? "", size: 22).clipShape(Circle())
                Text(session.songTitle).font(.subheadline.weight(.semibold)).lineLimit(1)
            }
            .padding(.leading, 8).padding(.trailing, 14)
            .frame(height: 36)
            .background(.ultraThinMaterial, in: Capsule())
            .frame(maxWidth: 220)
            Spacer(minLength: 0)
            Button("换歌") {
                session.pause()
                slides.pause()
                choosing = true
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(.ultraThinMaterial, in: Capsule())
            .accessibilityIdentifier("trim-change")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.top, 4)
    }

    /// The music video's: a window as long as the photos, the song moved under it.
    @ViewBuilder
    private var songControls: some View {
        let tl = session.timeline
        let start = dragging ?? tl.songStart
        VStack(spacing: 3) {
            Text("\(VideoClock.minute(start)) – \(VideoClock.minute(start + tl.total))")
                .font(.system(size: 22, weight: .semibold).monospacedDigit())
                .accessibilityIdentifier("trim-range")
            Text(dragging != nil ? "松手后用这段循环播放" : "\(VideoClock.seconds(tl.total)) · 和照片总时长一样")
                .font(.footnote.monospacedDigit()).foregroundStyle(.white.opacity(0.6))
        }
        SongWindow(session: session, dragging: $dragging) { s in
            let s = (s * 100).rounded() / 100
            if abs(s - session.timeline.songStart) > 0.005 { session.change { $0.songStart = s } }
            session.playFromStart()
        }
        .frame(height: 64)
        .padding(.top, 10)
        overview(start: start, length: tl.total)
            .padding(.horizontal, 16)
            .padding(.top, 10)
    }

    /// The 音乐图集's: the whole song, its part between two handles.
    @ViewBuilder
    private var albumControls: some View {
        let kept = albumPart
        let s = albumDrag?.start ?? kept.start, e = albumDrag?.end ?? kept.end
        // In whole seconds, as the two ends read above it (0:07 – 0:25 is 18 秒, not 17.7).
        let d = Double(max(0, Int(e.rounded()) - Int(s.rounded())))
        VStack(spacing: 3) {
            Text("\(VideoClock.minute(s)) – \(VideoClock.minute(e))")
                .font(.system(size: 22, weight: .semibold).monospacedDigit())
                .accessibilityIdentifier("trim-range")
            Text(albumDrag?.part == .end ? "松手后试听结尾" : albumDrag != nil ? "松手后从头试听"
                 : "\(d >= 60 ? VideoClock.minute(d) : VideoClock.seconds(d)) · \(slides.count) 张照片轮播")
                .font(.footnote.monospacedDigit()).foregroundStyle(.white.opacity(0.6))
                .accessibilityIdentifier("trim-length")
        }
        AlbumRange(session: session, clock: slides.clock, playing: slides.playing, start: kept.start, end: kept.end,
                   drag: $albumDrag, onBegin: { slides.pause() }, onSet: setAlbum)
            .frame(height: 64)
            .padding(.top, 10)
        HStack {
            Text("0:00")
            Spacer()
            Text(VideoClock.minute(session.songLength ?? 0))
        }
        .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        .padding(.horizontal, 32)
        .padding(.top, 4)
    }

    /// The whole song as a thin line, the part used on it.
    private func overview(start: Double, length: Double) -> some View {
        let len = max(session.songLength ?? 1, 0.1)
        return VStack(spacing: 5) {
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color(.systemGray5))
                    Capsule().fill(Color.accentColor)
                        .frame(width: max(4, g.size.width * min(1, length / len)))
                        .offset(x: g.size.width * min(1, start / len))
                }
            }
            .frame(height: 4)
            HStack {
                Text("0:00")
                Spacer()
                Text(VideoClock.minute(session.songLength ?? 0))
            }
            .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    /// Plays the way it is shown: the 音乐图集 from its start, or the music video.
    private func play() {
        if asAlbum {
            session.pause()
            playAlbum(restart: true)
        } else {
            slides.pause()
            session.playFromStart()
        }
    }

    private func playAlbum(restart: Bool, from t: Double? = nil) {
        let part = albumPart
        guard session.songLength != nil, part.end > part.start else { return }
        slides.set(song: session.songURL, range: part.start...part.end)
        slides.play(from: t ?? part.start, restart: restart)
    }

    /// An end of the 音乐图集's part let go: kept, then heard (where it ends: its last seconds; else from its start, the
    /// photos from the first).
    private func setAlbum(_ d: AlbumDrag) {
        let len = session.songLength ?? d.end
        let s = (d.start * 100).rounded() / 100
        if abs(s - (session.edit.songStart ?? 0)) > 0.005 { session.change { $0.songStart = s } }
        stop = d.end >= len - 0.05 ? nil : (d.end * 100).rounded() / 100
        if d.part == .end { playAlbum(restart: false, from: max(s, d.end - 3)) } else { playAlbum(restart: true) }
    }

    /// Back: the song as it was before this opened.
    private func back() {
        if let was, was.song != session.edit.song || was.id != session.edit.songID || was.start != session.edit.songStart {
            session.change { e in
                e.song = was.song
                e.songID = was.id
                e.songStart = was.start
            }
        }
        if let wasAlbum {
            albumOn = wasAlbum.on
            stop = wasAlbum.end
            album?.wrappedValue = wasAlbum.on
            albumEnd?.wrappedValue = wasAlbum.end
        }
        dismiss()
    }
}

/// The song under a fixed window as long as the video: even, rounded bars, bright in the window, grey outside; the
/// window keeps still and one finger moves the song (its only gesture); a line runs through the window as it plays.
struct SongWindow: View {
    @ObservedObject var session: VideoSession
    @Binding var dragging: Double?
    let onSet: (Double) -> Void
    @State private var from: Double?

    var body: some View {
        GeometryReader { g in
            let W = g.size.width, H = g.size.height
            let clip = max(session.timeline.total, 0.5)
            let winW = min(W * 0.6, 240)
            let winX = (W - winW) / 2
            let pps = winW / clip
            let len = session.songLength ?? 0
            let start = dragging ?? session.timeline.songStart
            ZStack(alignment: .topLeading) {
                if let b = session.beat, len > 0 {
                    Canvas { ctx, size in
                        let n = b.peaks.count
                        guard n > 0 else { return }
                        let perSec = Double(n) / max(0.1, b.duration)
                        var x: CGFloat = 1
                        while x < size.width {
                            let t = start + Double((x - winX) / pps)
                            if t >= 0 && t <= len {
                                let i0 = min(n - 1, max(0, Int(t * perSec)))
                                let i1 = min(n, max(i0 + 1, Int((t + Double(5 / pps)) * perSec)))
                                let amp = pow(min(1, max(0, b.peaks[i0..<i1].max() ?? 0)), 0.7)
                                let h = max(4, CGFloat(amp) * (size.height - 18))
                                let inside = x >= winX && x <= winX + winW
                                ctx.fill(Path(roundedRect: CGRect(x: x, y: (size.height - h) / 2, width: 3, height: h), cornerRadius: 1.5),
                                         with: .color(inside ? Color.accentColor : Color(.systemGray4)))
                            }
                            x += 5
                        }
                    }
                } else {
                    Text(session.songMissing ? "找不到这首歌的文件" : "正在读取音乐…")
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(width: W, height: H)
                }
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.accentColor.opacity(0.10))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.accentColor, lineWidth: 2))
                    .frame(width: winW, height: H - 4)
                    .offset(x: winX, y: 2)
                    .allowsHitTesting(false)
                if dragging == nil && session.playing {
                    Capsule().fill(Color.primary)
                        .frame(width: 2, height: H - 20)
                        .offset(x: winX + CGFloat(min(1, max(0, session.time / clip))) * winW - 1, y: 10)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: W, height: H, alignment: .topLeading)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { v in
                        guard len > 0, !session.locked else { return }
                        if from == nil {
                            from = session.timeline.songStart
                            session.pause()
                        }
                        let last = max(0, len - clip)
                        dragging = min(max(0, (from ?? 0) - Double(v.translation.width / pps)), last)
                    }
                    .onEnded { _ in
                        if let s = dragging { onSet(s) }
                        dragging = nil
                        from = nil
                    }
            )
            // A real slider for VoiceOver and for the automation that checks the screen: its value is where the part starts, in
            // seconds, and it can be set (the plain adjustable element read as NaN).
            .accessibilityRepresentation {
                Slider(value: Binding(get: { min(start, max(0, len - clip)) },
                                      set: { onSet(min(max(0, $0), max(0, len - clip))) }),
                       in: 0...max(0.1, len - clip))
                    .accessibilityLabel("音乐片段，从 \(VideoClock.minute(start)) 起")
                    .accessibilityValue("\(Int(start.rounded())) 秒")
                    .accessibilityHint("左右滑动选择用的一段")
            }
            .accessibilityIdentifier("trim-wave")
        }
    }
}

// MARK: - 选择音乐

struct SongPicker: View {
    @ObservedObject var session: VideoSession
    /// Closed; true when a song was taken.
    let done: (Bool) -> Void
    @ObservedObject private var library = MusicLibrary.shared
    @State private var query = ""
    @State private var importing = false
    @State private var pickingFolder = false
    @State private var video: PhotosPickerItem?
    /// The song being heard: its row and its file.
    @State private var hearing: String?
    @State private var heardURL: URL?
    @State private var player: AVAudioPlayer?
    @State private var working: String?
    @State private var failure: String?

    /// A search only once there are enough songs to look through.
    private var searching: Bool { MusicStore.all().count + library.songs.count > 8 }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { importing = true } label: {
                        Label("上传音乐文件", systemImage: "square.and.arrow.down")
                    }
                    .accessibilityIdentifier("song-import")
                    PhotosPicker(selection: $video, matching: .videos, photoLibrary: .shared()) {
                        Label("从视频提取", systemImage: "film")
                    }
                    .accessibilityIdentifier("song-from-video")
                    if let working {
                        Label(working, systemImage: "hourglass").foregroundStyle(.secondary)
                            .accessibilityIdentifier("song-working")
                    }
                    if let failure { Text(failure).foregroundStyle(.orange) }
                }
                recentRows
                libraryRows
                if session.edit.song != nil {
                    Section {
                        Button("不使用音乐", role: .destructive) {
                            stop()
                            session.setSong(nil, id: nil)
                            done(false)
                        }
                        .accessibilityIdentifier("song-none")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .macSheetFit()
            .modifier(SongSearch(on: searching, query: $query))
            .navigationTitle("选择音乐")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { stop(); session.dropSongRequests(); done(false) } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("关闭")
                        .accessibilityIdentifier("song-close")
                }
            }
            .task { await library.refresh() }
            .onDisappear { stop(); session.dropSongRequests() }
            .background {
                Color.clear.filePanel(isPresented: $pickingFolder, types: [.folder]) { urls in library.choose(urls[0]) }
            }
            .filePanel(isPresented: $importing, types: [.audio]) { urls in
                let src = urls[0]
                take("正在导入「\(src.deletingPathExtension().lastPathComponent)」…") {
                    let u = try await Task.detached(priority: .userInitiated) { try MusicStore.importFile(src) }.value
                    await MusicLibrary.shared.keep(u)
                    return u
                }
            }
            .onChange(of: video) { _, item in
                guard let id = item?.itemIdentifier else { return }
                video = nil
                take("正在提取视频里的声音…") {
                    let u = try await MusicLibrary.extractAudio(fromVideo: id)
                    await MusicLibrary.shared.keep(u)
                    return u
                }
            }
        }
    }

    private func matches(_ title: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || title.localizedCaseInsensitiveContains(q)
    }

    /// The songs taken before (a file, a video's sound, a 曲库 song), newest first; a video's sound once, by its name
    /// without the number taking it out again gave it.
    @ViewBuilder
    private var recentRows: some View {
        let recent = MusicStore.recent().filter { matches(MusicStore.shown(MusicStore.title($0))) }
        if !recent.isEmpty {
            Section("最近用过") {
                ForEach(recent, id: \.self) { u in
                    row(key: u.path, title: MusicStore.shown(MusicStore.title(u)), sub: nil, cloud: false) { u }
                }
            }
        }
    }

    /// The 曲库 folder's songs (in iCloud Drive, the Mac's too), or the way to link one.
    @ViewBuilder
    private var libraryRows: some View {
        if library.folderName == nil {
            Section {
                Button { pickingFolder = true } label: { Label("关联曲库文件夹", systemImage: "folder.badge.plus") }
                    .accessibilityIdentifier("library-folder")
            } footer: {
                Text("关联 iCloud 云盘中的「OneFlow/曲库」后，在 Mac 上放进去的歌也会出现在这里。")
            }
        } else {
            let used = Set(MusicStore.all().map { MusicStore.shown(MusicStore.title($0)) })
            let songs = library.songs.filter { matches($0.title) && !used.contains(MusicStore.shown($0.title)) }
            Section {
                if library.loading { ProgressView() }
                if songs.isEmpty && !library.loading {
                    Text(query.isEmpty ? "曲库里的歌都在上面" : "曲库里没有「\(query)」").foregroundStyle(.secondary)
                }
                ForEach(songs) { s in
                    row(key: s.url.path, title: s.title, sub: s.group.isEmpty ? nil : s.group, cloud: s.inCloud) {
                        try await library.take(s)
                    }
                }
                Button("更换曲库文件夹") { pickingFolder = true }
            } header: {
                Text("曲库 · \(library.folderName ?? "")")
            }
        }
    }

    /// A song: tapped, heard (fetched from iCloud first if need be); 使用 takes it.
    private func row(key: String, title: String, sub: String?, cloud: Bool, get: @escaping () async throws -> URL) -> some View {
        let on = hearing == key
        let current = session.edit.songTitle == title
        let note = [sub, on ? "试听中" : current ? "正在使用" : nil].compactMap { $0 }.joined(separator: " · ")
        // The row is a button (not a tap gesture on a combined element): a mouse click and an accessibility press both reach
        // it. 使用 is a button of its own beside it.
        return HStack(spacing: 12) {
            Button { hear(key: key, title: title, get: get) } label: {
                HStack(spacing: 12) {
                    SongCover(title: title, size: 40)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.body.weight(on ? .semibold : .regular)).foregroundStyle(on ? Color.accentColor : Color.primary).lineLimit(1)
                        if !note.isEmpty { Text(note).font(.footnote).foregroundStyle(.secondary) }
                    }
                    Spacer(minLength: 8)
                    if cloud && !on { Image(systemName: "icloud.and.arrow.down").foregroundStyle(.secondary) }
                    if !(on && heardURL != nil) {
                        Image(systemName: "play.circle").font(.title2.weight(.light)).foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("song-\(title)")
            if on, let u = heardURL {
                Button("使用") { use(u) }
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .controlSize(.small)
                    .accessibilityIdentifier("song-use")
            }
        }
        .listRowBackground(on ? Color.accentColor.opacity(0.10) : nil)
    }

    private func hear(key: String, title: String, get: @escaping () async throws -> URL) {
        if hearing == key {
            stop()
            return
        }
        stop()
        hearing = key
        failure = nil
        working = "正在读取「\(title)」…"
        Task {
            do {
                let u = try await get()
                guard hearing == key else { return }
                working = nil
                heardURL = u
                VideoSession.soundOn()
                let p = try AVAudioPlayer(contentsOf: u)
                p.numberOfLoops = -1
                // Shown as heard, not played, in a simulator demo or test run (`SimQuiet`).
                p.volume = SimQuiet.muteOutput ? 0 : 1
                if !SimQuiet.on { p.play() }
                player = p
            } catch {
                guard hearing == key else { return }
                working = nil
                hearing = nil
                failure = "无法读取：\(error.localizedDescription)"
            }
        }
    }

    private func stop() {
        player?.stop()
        player = nil
        hearing = nil
        heardURL = nil
    }

    /// Takes the song heard (or a file just imported) for the video, from its start.
    private func use(_ u: URL) {
        stop()
        let ticket = session.songRequest()
        Task {
            let id = await Task.detached(priority: .userInitiated) { MusicStore.digest(u) }.value
            if session.setSong(u, id: id, ticket: ticket) { done(true) }
        }
    }

    /// A song that takes a while to get (imported, a video's sound): taken once it is there.
    private func take(_ text: String, _ get: @escaping () async throws -> URL) {
        stop()
        failure = nil
        working = text
        Task {
            do {
                let u = try await get()
                working = nil
                use(u)
            } catch {
                working = nil
                failure = "没能读取：\(error.localizedDescription)"
            }
        }
    }
}

/// The songs' search, shown only when asked for (`on`).
private struct SongSearch: ViewModifier {
    let on: Bool
    @Binding var query: String

    func body(content: Content) -> some View {
        if on {
            content.searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索用过的歌和曲库")
        } else {
            content
        }
    }
}

// MARK: - 每张

/// 每张: the photos' common length (or by beats), and 转场.
struct LengthPanel: View {
    @ObservedObject var session: VideoSession
    @State private var dragging: Double?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let e = session.edit
        let tl = dragging.map { v in
            var x = e
            x.perPhoto = v
            return session.timeline(for: x)
        } ?? session.timeline
        let byBeats = e.beatsPerPhoto != nil
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("每张照片").font(.headline)
                Spacer()
                PanelDone { dismiss() }
            }
            if session.beat?.hasBeat == true {
                Picker("切法", selection: Binding(get: { byBeats }, set: { b in session.change { $0.beatsPerPhoto = b ? 2 : nil } })) {
                    Text("按秒").tag(false)
                    Text("按拍").tag(true)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("length-mode")
            }
            if byBeats, let b = session.beat {
                let spb = 60 / b.bpm
                HStack(spacing: 8) {
                    ForEach([1, 2, 4], id: \.self) { n in
                        chip("每 \(n) 拍", on: e.beatsPerPhoto == n) { session.change { $0.beatsPerPhoto = n } }
                    }
                }
                Text(String(format: "%.0f BPM · 每拍 %.2f 秒；按拍时每张一样长", b.bpm, spb)).font(.footnote).foregroundStyle(.secondary)
            } else {
                Text("每张 \(VideoClock.seconds(dragging ?? e.perPhoto))").font(.title3.weight(.semibold)).monospacedDigit()
                    .accessibilityIdentifier("per-photo")
                Slider(value: Binding(get: { dragging ?? e.perPhoto }, set: { dragging = ($0 * 2).rounded() / 2 }),
                       in: VideoEdit.perPhotoRange, step: 0.5) { editing in
                    if !editing, let v = dragging {
                        dragging = nil
                        session.change { $0.perPhoto = v }
                    }
                }
                .accessibilityIdentifier("per-photo-slider")
                HStack(spacing: 8) {
                    ForEach([1.5, 2.0, 2.5, 3.0], id: \.self) { v in
                        chip(VideoClock.seconds(v), on: e.perPhoto == v) { session.change { $0.perPhoto = v } }
                    }
                }
                if session.slides.contains(where: { $0.seconds != nil }) {
                    HStack {
                        Text("单独设过时长的照片保持自己的时长").font(.footnote).foregroundStyle(.secondary)
                        Spacer()
                        Button("全部统一") { session.changeSlides { s in for i in s.indices { s[i].seconds = nil } } }
                            .font(.footnote)
                    }
                }
            }
            Divider()
            HStack {
                Text("转场").font(.subheadline)
                Spacer()
                ForEach(VideoLook.allCases) { l in
                    chip(l.title, on: e.look == l) { session.change { $0.look = l } }
                        .frame(width: 96)
                }
            }
            HStack {
                Text("总时长 · \(tl.clips.count) 张").font(.subheadline)
                Spacer()
                Text(VideoClock.text(tl.total)).font(.subheadline.monospacedDigit()).accessibilityIdentifier("total-length")
            }
            if tl.dropped > 0 {
                HStack {
                    Text("末尾 \(tl.dropped) 张超出时长，未排入（\(session.edit.song != nil && (session.songLength ?? 99) - tl.songStart < VideoEdit.maxTotal ? "音乐不够长" : "最长 60 秒")）")
                        .font(.footnote).foregroundStyle(.orange)
                    Spacer()
                    if !byBeats { Button("缩短每张以全部放下") { fitAll() }.font(.footnote).accessibilityIdentifier("fit-all") }
                }
            }
        }
        .padding(20)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func fitAll() {
        let e = session.edit
        let count = session.slides.count
        guard count > 0 else { return }
        var room = VideoEdit.maxTotal
        if e.song != nil, let len = session.songLength { room = min(room, len - session.timeline.songStart) }
        let per = (room / Double(count) * 2).rounded(.down) / 2
        let ids = session.source.ids
        session.change { x in
            var s = x.slides(from: ids)
            for i in s.indices { s[i].seconds = nil }
            x.slides = s
            x.skip = nil
            x.photoSeconds = nil
            x.perPhoto = max(VideoEdit.perPhotoRange.lowerBound, per)
        }
    }
}

struct ExportPanel: View {
    @ObservedObject var session: VideoSession
    let owner: UUID
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var store: Store
    @ObservedObject private var maker = VideoMaker.shared
    @Environment(\.dismiss) private var dismiss
    /// The 清晰度 picked here last (not the video's own for 发布).
    @AppStorage("pubflow.video.exportQuality") private var picked: String = ""
    /// The file made, and at what 清晰度.
    @State private var result: Exported?
    @State private var failure: String?

    struct Exported: Equatable {
        var file: URL
        var quality: VideoResolution
    }
    @State private var saved = false
    @State private var running = false
    /// The Mac's 导出到文件夹…: the folder is being chosen.
    @State private var choosingFolder = false

    private var quality: VideoResolution {
        VideoResolution(rawValue: picked) ?? session.edit.resolution ?? store.settings.videoQuality
    }

    var body: some View {
        let q = quality
        VStack(spacing: 16) {
            ZStack {
                Text(result != nil ? "视频已生成" : failure != nil ? "视频生成失败" : busy ? "正在生成视频" : "导出视频").font(.headline)
                HStack {
                    Spacer()
                    PanelDone { dismiss() }
                }
            }
            if let done = result {
                let size = session.edit.canvas(done.quality)
                Text(verbatim: "\(done.quality.title) · \(Self.pixels(size)) · \(VideoClock.text(session.timeline.total))")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                HStack(spacing: 12) {
                    // On the Mac the video is a file, not a photo: 分享 saves it anywhere (the Photos app is not asked).
                    #if !targetEnvironment(macCatalyst)
                    Button {
                        Task {
                            do {
                                try await library.saveVideo(done.file, album: "OneFlow")
                                saved = true
                            } catch { failure = error.localizedDescription }
                        }
                    } label: { Label(saved ? "已存入相簿" : "存入相簿", systemImage: saved ? "checkmark" : "square.and.arrow.down") }
                        .buttonStyle(.borderedProminent)
                        .disabled(saved)
                        .accessibilityIdentifier("export-save")
                    #else
                    // The Mac: a copy of the video in the folder chosen, shown in the Finder; never the Photos app.
                    Button { choosingFolder = true } label: {
                        Label(saved ? "已导出" : "导出到文件夹…", systemImage: saved ? "checkmark" : "folder")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(saved)
                    .accessibilityIdentifier("export-save")
                    .folderChooser(isPresented: $choosingFolder) { folder in
                        do {
                            try AlbumSaver.export(file: done.file, named: "OneFlow 音乐视频", to: folder)
                            saved = true
                        } catch { failure = error.localizedDescription }
                    }
                    #endif
                    ShareLink(item: done.file) { Label("分享", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.bordered)
                }
                let publish = session.edit.resolution ?? store.settings.videoQuality
                Text(done.quality == publish ? "发布时将直接使用此视频，无需重新生成。"
                     : "发布按设置中的视频清晰度（\(publish.title)）另行生成。")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("导出其他清晰度") {
                    result = nil
                    saved = false
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("export-other")
            } else if let failure {
                Text(failure).font(.footnote).foregroundStyle(.orange).multilineTextAlignment(.center)
                HStack(spacing: 12) {
                    Button("重试") { start(q) }.buttonStyle(.bordered).accessibilityIdentifier("export-retry")
                    if let lower = q.lower {
                        Button("以 \(lower.title) 重试") {
                            picked = lower.rawValue
                            start(lower)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            } else if busy {
                let p = maker.progress[owner]
                ProgressView(value: p?.fraction ?? 0).frame(width: 240)
                Text(stageText(p)).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    .accessibilityIdentifier("export-stage")
                Button("取消导出", role: .destructive) {
                    maker.cancelExport(owner)
                    running = false
                }
                .font(.subheadline)
                .accessibilityIdentifier("export-cancel")
            } else {
                HStack(spacing: 8) {
                    ForEach(VideoResolution.allCases) { r in
                        Button { picked = r.rawValue } label: {
                            VStack(spacing: 3) {
                                Text(r.title).font(.subheadline.weight(.semibold))
                                let size = session.edit.canvas(r)
                                Text(verbatim: Self.pixels(size)).font(.caption2.monospacedDigit())
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(r == q ? Color.accentColor.opacity(0.12) : PF.fill, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(r == q ? Color.accentColor : .clear, lineWidth: 1.5))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(r == q ? Color.accentColor : Color.primary)
                        .accessibilityAddTraits(r == q ? .isSelected : [])
                        .accessibilityIdentifier("export-\(r.rawValue)")
                    }
                }
                Text(q.note + "，约 \(megabytes(q)) MB").font(.caption).foregroundStyle(.secondary)
                Button { start(q) } label: {
                    Text("导出").font(.headline).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityIdentifier("export-start")
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 16)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onChange(of: result) { was, now in
            if let was { maker.release(was.file) }
            if let now { maker.hold(now.file) }
        }
        .onDisappear { if let r = result { maker.release(r.file) } }
        .onChange(of: maker.progress[owner] == nil) { _, idle in
            guard idle, !running, result == nil,
                  let u = maker.ready(owner, edit: session.edit, source: session.source, resolution: quality) else { return }
            result = Exported(file: u, quality: quality)
        }
    }

    /// 1080×1920 (no grouping).
    static func pixels(_ s: CGSize) -> String { "\(Int(s.width))×\(Int(s.height))" }

    /// Cutting now, from here or from before the panel was closed (that very cut, not one 发布 is having made).
    private var busy: Bool { running || (maker.progress[owner] != nil && maker.exporting(owner)) }

    private func start(_ q: VideoResolution) {
        failure = nil
        running = true
        let edit = session.edit, source = session.source
        maker.noteExport(owner, edit: edit, source: source, resolution: q)
        Task {
            do {
                let u = try await VideoMaker.shared.make(owner: owner, edit: edit, source: source, resolution: q)
                result = Exported(file: u, quality: q)
            } catch VideoError.cancelled {
            } catch {
                failure = error.localizedDescription
            }
            running = false
        }
    }

    /// 「正在生成画面 48% · 预计还需约 12 秒」.
    private func stageText(_ p: VideoProgress?) -> String {
        guard let p else { return "正在准备照片和音乐" }
        switch p.stage {
        case .preparing: return "正在准备照片和音乐"
        case .finishing: return "正在写入文件"
        case .encoding:
            var s = "正在生成画面 \(Int((p.fraction * 100).rounded()))%"
            if let r = p.remaining, r > 3 { s += " · 预计还需约 \(Int(r.rounded())) 秒" }
            return s
        }
    }

    /// About how big the file is at `q` for this length (its bit rate and the sound).
    private func megabytes(_ q: VideoResolution) -> Int {
        let bits = Double(q.bitRate + 256_000) * session.timeline.total
        return max(1, Int((bits / 8 / 1_048_576).rounded()))
    }
}

/// ✓ closing a panel.
struct PanelDone: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "checkmark").font(.body.weight(.semibold)).frame(width: 34, height: 34)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.primary)
        .accessibilityLabel("完成")
        .accessibilityIdentifier("panel-done")
    }
}

/// A rounded choice in the panels.
@MainActor
func chip(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        Text(title)
            .font(.footnote)
            .lineLimit(1)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity)
            .foregroundStyle(on ? Color(.systemBackground) : Color.primary)
            .background(on ? Color.primary : PF.fill, in: Capsule())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(on ? .isSelected : [])
}


// MARK: - the picture's column on the Mac

private struct StageColumnKey: EnvironmentKey { static let defaultValue: CGFloat = .infinity }

extension EnvironmentValues {
    /// How wide the controls over the picture may be: on the Mac's wide window the picture is a column in the middle (its
    /// shape fitted to the window's height) and the controls sit as wide as it. Without limit on the phone.
    var stageColumn: CGFloat {
        get { self[StageColumnKey.self] }
        set { self[StageColumnKey.self] = newValue }
    }
}

extension View {
    /// Measures the window and sets `column` to the picture's width (Mac only).
    @ViewBuilder
    func stageColumn(session: VideoSession, _ column: Binding<CGFloat>) -> some View {
        #if targetEnvironment(macCatalyst)
        background {
            GeometryReader { g in
                let size = session.edit.canvas(session.edit.resolution ?? .p1080)
                let ratio = size.height > 0 ? size.width / size.height : 9.0 / 16
                Color.clear
                    .onAppear { column.wrappedValue = min(g.size.width, g.size.height * ratio) }
                    .onChange(of: g.size) { _, n in column.wrappedValue = min(n.width, n.height * ratio) }
                    .onChange(of: ratio) { _, r in column.wrappedValue = min(g.size.width, g.size.height * r) }
            }
        }
        #else
        self
        #endif
    }
}
