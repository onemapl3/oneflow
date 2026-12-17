import AVFoundation
import SwiftUI


/// The 发布稿 whose photos a 音乐图集 shows.
struct AlbumPhotos {
    let pid: UUID
    let post: Post

    /// The photos that go out (小红书 takes 18), stills and Live Photos, no videos.
    @MainActor
    static func items(_ post: Post, in p: Project?) -> [PItem] {
        guard let p else { return [] }
        return post.ids.prefix(post.platform.limit).compactMap { p.item($0) }.filter { !$0.isVideo }
    }
}

/// What the slides show, kept off the page so only the bars and the playhead draw again as it plays.
@MainActor
final class AlbumClock: ObservableObject {
    /// Where the song is, seconds into it.
    @Published var time = 0.0
    /// How far the photo on screen is through its time, 0…1.
    @Published var progress = 0.0
}

@MainActor
final class AlbumPreview: ObservableObject {
    static let perPhoto = 2.0
    /// A Live Photo still getting ready after this long is left for the next photo.
    static let liveWait = 8.0

    @Published var page = 0
    @Published private(set) var playing = false
    let clock = AlbumClock()
    @Published var count = 0
    /// The photos (by place) whose Live Photo is playing or getting ready to: the one on screen holds the slides.
    var running: Set<Int> = []
    private(set) var range: ClosedRange<Double> = 0...0
    private let player = AVPlayer()
    #if targetEnvironment(macCatalyst)
    private var activity: MacPreviewActivity?
    #endif
    private var url: URL?
    private var observer: Any?
    private var ended: NSObjectProtocol?
    private var last: Double?
    private var shown = 0.0

    init() {
        #if targetEnvironment(macCatalyst)
        activity = MacPreviewActivity { [weak self] in self?.pause() }
        #endif
        player.isMuted = SimQuiet.muteOutput
        player.actionAtItemEnd = .pause
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
    }

    deinit {
        if let observer { player.removeTimeObserver(observer) }
        if let ended { NotificationCenter.default.removeObserver(ended) }
    }

    /// The song and the part of it to play.
    func set(song: URL?, range: ClosedRange<Double>) {
        self.range = range
        guard song != url else { return }
        url = song
        if let ended { NotificationCenter.default.removeObserver(ended) }
        ended = nil
        guard let song else {
            player.replaceCurrentItem(with: nil)
            return
        }
        let item = AVPlayerItem(url: song)
        player.replaceCurrentItem(with: item)
        // A part that runs to the song's end loops from there.
        ended = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.playing else { return }
                self.seek(self.range.lowerBound)
                self.player.play()
            }
        }
    }

    /// Plays the song from `t`; `restart`: the photos from the first (as it will be seen).
    func play(from t: Double, restart: Bool) {
        #if targetEnvironment(macCatalyst)
        guard activity?.active == true else { return }
        #endif
        guard url != nil else { return }
        if restart {
            page = 0
            turned()
        }
        seek(min(max(t, range.lowerBound), range.upperBound))
        VideoSession.soundOn()
        player.play()
        playing = true
        #if DEBUG
        AudioMeter.playing(player)
        #endif
    }

    func pause() {
        player.pause()
        playing = false
    }

    /// A tap on the photo: pause, or play on from where it stood.
    func toggle() {
        if playing {
            pause()
        } else {
            let t = player.currentTime().seconds
            play(from: t.isFinite && range.contains(t) ? t : range.lowerBound, restart: false)
        }
    }

    /// Another photo came up (swiped to, or its turn): its time starts.
    func turned() {
        shown = 0
        clock.progress = 0
    }

    private func seek(_ t: Double) {
        last = nil
        clock.time = t
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func tick(_ t: Double) {
        guard t.isFinite, playing else { return }
        // The part's end: round again from its start.
        if t >= range.upperBound - 0.02 {
            seek(range.lowerBound)
            return
        }
        clock.time = t
        // Moved on by the song's own clock (a seek or a stall does not count).
        let step = last.map { min(max(0, t - $0), 0.2) } ?? 0
        last = t
        shown += step
        clock.progress = min(1, shown / Self.perPhoto)
        guard count > 1, shown >= Self.perPhoto, !running.contains(page) || shown >= Self.liveWait else { return }
        let next = (page + 1) % count
        turned()
        if next == 0 { page = 0 } else { withAnimation(.easeInOut(duration: 0.35)) { page = next } }
    }
}

/// The photos full screen as they go out (the post's shape and style; a Live Photo it keeps without its watermark and
/// moving when it comes up, its own sound off under the song), swiped between; a tap pauses or plays.
struct AlbumStage: View {
    let photos: AlbumPhotos
    @ObservedObject var preview: AlbumPreview
    /// Clear of the controls over it, on screen: a photo that fits sits in the middle of it, a taller one from its top.
    var room: ClosedRange<CGFloat>? = nil
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary

    var body: some View {
        let p = store.project(photos.pid)
        let post = p?.post(photos.post.id) ?? photos.post
        let items = AlbumPhotos.items(post, in: p)
        TabView(selection: $preview.page) {
            ForEach(Array(items.enumerated()), id: \.offset) { i, it in
                page(i, it, post)
                    .tag(i)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .onAppear { preview.count = items.count }
        .onChange(of: items.count) { _, n in preview.count = n }
        .onChange(of: preview.page) { _, _ in preview.turned() }
        .overlay {
            if !preview.playing {
                Image(systemName: "play.fill")
                    .font(.title)
                    .foregroundStyle(.white)
                    .padding(18)
                    .background(.black.opacity(0.45), in: Circle())
                    .allowsHitTesting(false)
            }
        }
    }

    /// Where a photo `h` tall has its middle: in the middle of the room clear of the controls if it fits, else from the
    /// room's top (the controls over its bottom only); with no room known, as the music video stands.
    private func place(_ h: CGFloat, in g: GeometryProxy) -> CGFloat {
        let old = max(h / 2, g.size.height / 2 - 16)
        guard let room else { return old }
        let top = room.lowerBound - g.frame(in: .global).minY, bottom = room.upperBound - g.frame(in: .global).minY
        if h <= bottom - top { return (top + bottom) / 2 }
        return max(h / 2, min(old, top + h / 2))
    }

    private func page(_ i: Int, _ it: PItem, _ post: Post) -> some View {
        GeometryReader { g in
            let style = post.shownStyle(for: it.id, library: library)
            let a = max(0.1, RenderedPreview.shape(of: it, style: style, aspect: post.aspect, frame: i + 1))
            let w = min(g.size.width, g.size.height * a)
            let h = w / a
            let y = place(h, in: g)
            LivePhotoPlayer(item: it, style: style, aspect: post.aspect, frame: i + 1, sends: post.keepsLive, pressToPlay: false,
                            badgeTop: max(0, (room.map { $0.lowerBound - g.frame(in: .global).minY } ?? 120) - (y - h / 2)),
                            tag: "album-live",
                            active: preview.playing && preview.page == i, silent: true,
                            onRun: { on in if on { preview.running.insert(i) } else { preview.running.remove(i) } }) {
                RenderedPreview(item: it, style: style, frame: i + 1, width: 1200, aspect: post.aspect, quick: true)
            }
            .frame(width: w, height: h)
            .position(x: g.size.width / 2, y: y)
        }
        .contentShape(Rectangle())
        .onTapGesture { preview.toggle() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("第 \(i + 1) 张")
        .accessibilityIdentifier("album-page-\(i)")
    }
}

/// One bar a photo across the top, as stories show it (`StoryBars`): the ones shown, the one on screen as far as its time.
struct AlbumBars: View {
    let count: Int
    let page: Int
    @ObservedObject var clock: AlbumClock

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<min(count, 40), id: \.self) { i in
                let done = i < page ? 1 : i > page ? 0 : clock.progress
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
        .accessibilityElement()
        .accessibilityLabel("第 \(min(page, max(count - 1, 0)) + 1) 张，共 \(count) 张")
        .accessibilityIdentifier("album-counter")
    }
}

/// A drag on the song: which end (or the whole part) and where it has taken them.
struct AlbumDrag: Equatable {
    enum Part { case start, end, move }
    let part: Part
    var start: Double
    var end: Double
    /// Where it was when the finger came down.
    let was: ClosedRange<Double>
    /// Held at the song's start or end, or at the shortest part.
    var held = false
}

/// The whole song as bars, the part picked framed between two handles (剪映's, iOS's trim): drag the left one for where
/// it starts, the right one for where it ends, inside for the whole part; they follow the finger, catch at the song's
/// start and end and stop at the shortest part, with a tap of the phone each time. A line runs through it as it plays.
struct AlbumRange: View {
    @ObservedObject var session: VideoSession
    @ObservedObject var clock: AlbumClock
    let playing: Bool
    /// The part as kept.
    let start: Double
    let end: Double
    @Binding var drag: AlbumDrag?
    let onBegin: () -> Void
    let onSet: (AlbumDrag) -> Void
    /// Each time an end is caught or stopped, for the tap.
    @State private var bumps = 0

    private static let handle: CGFloat = 16
    /// Within this of the song's start or end, an end goes to it.
    private static let snap: CGFloat = 10

    var body: some View {
        GeometryReader { g in
            let W = g.size.width, H = g.size.height
            let len = session.songLength ?? 0
            let x0 = Self.handle + 16
            let track = max(1, W - 2 * x0)
            let pps = track / CGFloat(max(len, 0.1))
            let s = drag?.start ?? start, e = drag?.end ?? end
            let xs = x0 + CGFloat(s) * pps, xe = x0 + CGFloat(e) * pps
            ZStack(alignment: .topLeading) {
                if let b = session.beat, len > 0 {
                    Canvas { ctx, size in
                        let n = b.peaks.count
                        guard n > 0 else { return }
                        let perSec = Double(n) / max(0.1, b.duration)
                        var x = x0
                        while x < x0 + track {
                            let t0 = Double((x - x0) / pps), t1 = Double((x + 4 - x0) / pps)
                            let i0 = min(n - 1, max(0, Int(t0 * perSec)))
                            let i1 = min(n, max(i0 + 1, Int(t1 * perSec)))
                            let amp = pow(min(1, max(0, b.peaks[i0..<i1].max() ?? 0)), 0.7)
                            let h = max(4, CGFloat(amp) * (size.height - 22))
                            let inside = x + 1.25 >= xs && x + 1.25 <= xe
                            ctx.fill(Path(roundedRect: CGRect(x: x, y: (size.height - h) / 2, width: 2.5, height: h), cornerRadius: 1.25),
                                     with: .color(inside ? Color.accentColor : Color(.systemGray3)))
                            x += 4
                        }
                    }
                    selection(xs: xs, xe: xe, H: H)
                    if drag == nil, playing, clock.time >= s, clock.time <= e {
                        Capsule().fill(Color.white)
                            .frame(width: 2, height: H - 14)
                            .offset(x: x0 + CGFloat(clock.time) * pps - 1, y: 7)
                            .allowsHitTesting(false)
                    }
                } else {
                    Text(session.songMissing ? "找不到这首歌的文件" : "正在读取音乐…")
                        .font(.footnote).foregroundStyle(.secondary)
                        .frame(width: W, height: H)
                }
            }
            .frame(width: W, height: H, alignment: .topLeading)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { v in moved(v, len: len, pps: pps, xs: xs, xe: xe) }
                    .onEnded { _ in
                        if let d = drag { onSet(d) }
                        drag = nil
                    }
            )
            .sensoryFeedback(.impact(weight: .medium), trigger: bumps)
            // The two ends for VoiceOver and the tests: each where its handle is, saying where the part starts or ends,
            // and moved a second at a time.
            .overlay(alignment: .topLeading) {
                if len > 0 {
                    endMark(.start, at: xs - Self.handle / 2, H: H, value: s, len: len)
                    endMark(.end, at: xe + Self.handle / 2, H: H, value: e, len: len)
                }
            }
        }
    }

    /// The part framed: the handles at its ends, a line along its top and bottom.
    private func selection(xs: CGFloat, xe: CGFloat, H: CGFloat) -> some View {
        let k = Self.handle
        return ZStack(alignment: .topLeading) {
            Rectangle().fill(Color.accentColor).frame(width: max(0, xe - xs), height: 2.5).offset(x: xs, y: 1)
            Rectangle().fill(Color.accentColor).frame(width: max(0, xe - xs), height: 2.5).offset(x: xs, y: H - 3.5)
            grip(left: true).frame(width: k, height: H - 2).offset(x: xs - k, y: 1)
            grip(left: false).frame(width: k, height: H - 2).offset(x: xe, y: 1)
        }
        .allowsHitTesting(false)
    }

    private func grip(left: Bool) -> some View {
        UnevenRoundedRectangle(topLeadingRadius: left ? 7 : 0, bottomLeadingRadius: left ? 7 : 0,
                               bottomTrailingRadius: left ? 0 : 7, topTrailingRadius: left ? 0 : 7, style: .continuous)
            .fill(Color.accentColor)
            .overlay { Capsule().fill(.white).frame(width: 3, height: 18) }
    }

    private func endMark(_ part: AlbumDrag.Part, at x: CGFloat, H: CGFloat, value: Double, len: Double) -> some View {
        let minimum = min(DraftBGM.albumMinimum, len)
        // Where this end can go: the start up to the shortest part before the end, the end from there to the song's end.
        let lo = part == .start ? 0 : start + minimum
        let hi = max(lo + 0.1, part == .start ? end - minimum : len)
        return Color.clear
            .frame(width: 44, height: H)
            .accessibilityRepresentation {
                Slider(value: Binding(get: { min(max(value, lo), hi) }, set: { v in
                    var d = AlbumDrag(part: part, start: start, end: end, was: start...end)
                    if part == .start { d.start = min(max(0, v), end - minimum) } else { d.end = max(min(len, v), start + minimum) }
                    onSet(d)
                }), in: lo...hi, step: 1)
                .accessibilityLabel(part == .start ? "开始" : "结束")
                .accessibilityValue("\(VideoClock.minute(value))，\(Int(value.rounded())) 秒")
            }
            .accessibilityIdentifier(part == .start ? "album-in" : "album-out")
            .position(x: x, y: H / 2)
            .allowsHitTesting(false)
    }

    private func moved(_ v: DragGesture.Value, len: Double, pps: CGFloat, xs: CGFloat, xe: CGFloat) {
        guard len > 1, !session.locked else { return }
        if drag == nil {
            // Which part, by where the finger came down: a handle (a finger's width round it, the nearer one), inside
            // the part, or outside it (the end on that side).
            let x = v.startLocation.x
            let dIn = abs(x - (xs - Self.handle / 2)), dOut = abs(x - (xe + Self.handle / 2))
            let part: AlbumDrag.Part
            if min(dIn, dOut) <= 26 { part = dIn <= dOut ? .start : .end }
            else if x > xs && x < xe { part = .move }
            else { part = x <= xs ? .start : .end }
            drag = AlbumDrag(part: part, start: start, end: end, was: start...end)
            onBegin()
        }
        guard var d = drag else { return }
        let dt = Double(v.translation.width / pps)
        let minimum = min(DraftBGM.albumMinimum, len)
        let snap = Double(Self.snap / pps)
        var held = false
        switch d.part {
        case .start:
            var s = d.was.lowerBound + dt
            if s <= snap { s = 0; held = true }
            if s >= d.was.upperBound - minimum { s = d.was.upperBound - minimum; held = true }
            d.start = max(0, s)
        case .end:
            var e = d.was.upperBound + dt
            if e >= len - snap { e = len; held = true }
            if e <= d.was.lowerBound + minimum { e = d.was.lowerBound + minimum; held = true }
            d.end = min(len, e)
        case .move:
            let w = d.was.upperBound - d.was.lowerBound
            var s = d.was.lowerBound + dt
            if s <= snap { s = 0; held = true }
            if s + w >= len - snap { s = len - w; held = true }
            d.start = max(0, s)
            d.end = d.start + w
        }
        if held && !d.held { bumps += 1 }
        d.held = held
        drag = d
    }
}
