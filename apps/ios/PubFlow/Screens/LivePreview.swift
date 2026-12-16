import AVFoundation
import Photos
import SwiftUI

extension Post {
    var keepsLive: Bool { platform.takesLive && live != false && !isVideo && !isClip }

    /// It goes out Live: it keeps its Live Photos and some of the photos that go out are Live (it then goes to a phone or
    /// iPad 发布机, not to a Mac's browser).
    @MainActor
    func sendsLive(library: PhotoLibrary) -> Bool {
        keepsLive && ids.prefix(platform.limit).contains { LivePhoto.isLive(library.asset($0)) }
    }

    @MainActor
    func shownStyle(for id: String, library: PhotoLibrary) -> FrameStyle {
        let style = frameStyle(for: id)
        return keepsLive && LivePhoto.isLive(library.asset(id)) ? style.withoutSignature : style
    }
}

extension LivePhoto {
    /// A photo to show as Live: a Live Photo in this device's library, or another device's that its device says is one
    /// (`RemoteItemMeta.live`). Files (a Mac's imports) are never Live; they are not looked up in Photos.
    @MainActor
    static func shows(_ item: PItem, library: PhotoLibrary) -> Bool {
        if item.isVideo { return false }
        if item.remote != nil || RemoteMediaRegistry.shared.isRemote(item.id) { return item.remote?.live == true }
        if PhotoFiles.isFile(item.id) { return false }
        return isLive(library.asset(item.id))
    }
}

enum LiveMark: Equatable {
    /// On a post that sends it Live (小红书 or 朋友圈, 保留实况照片 on).
    case kept
    /// A photo looked at on its own (a project's, another device's).
    case photo

    /// The mark of `item` on a post that does (`true`) or does not send its Live Photos Live, or on its own (`nil`);
    /// nil when it is not a Live Photo, or when the post does not send it Live. Only a Live Photo of this device's library
    /// goes out Live.
    @MainActor
    static func of(_ item: PItem, sends: Bool?, library: PhotoLibrary) -> LiveMark? {
        guard LivePhoto.shows(item, library: library) else { return nil }
        guard let sends else { return .photo }
        return sends && LivePhoto.isLive(library.asset(item.id)) ? .kept : nil
    }

    var symbol: String { "livephoto" }
    var text: String { "实况" }
}

/// The small mark on a thumbnail of a Live Photo (the 发布稿's strip, the 朋友圈 cells, a project's grid): the Live
/// symbol. Said by the thumbnail's own accessibility value.
struct LiveGlyph: View {
    let mark: LiveMark
    var body: some View {
        Image(systemName: mark.symbol)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .padding(3)
            .background(.black.opacity(0.45), in: Circle())
            .padding(4)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

struct LivePhotoPlayer<Content: View>: View {
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var store: Store
    let item: PItem
    let style: FrameStyle
    let aspect: PostAspect
    /// Position in the post, from 1.
    let frame: Int
    /// On a post: whether the post sends its Live Photos Live (`Post.keepsLive`); nil for a photo looked at on its own.
    let sends: Bool?
    /// Its frames are drawn ahead once the page rests (not where the look keeps changing, nor for another device's photo,
    /// whose video comes over the network only when it is asked for).
    var prepares = true
    /// A long press on the photo plays it too (not in the viewer, where the photo's own gestures are).
    var pressToPlay = true
    /// Room left above the mark (the viewer's buttons at the top of the screen).
    var badgeTop: CGFloat = 0
    /// What the mark is called for the tests (`<tag>-badge-<n>`): a viewer over the 发布稿 has its own.
    var tag = "live"
    var autoplay = false
    var active: Bool? = nil
    /// Without its own sound (the 音乐图集's song plays over it).
    var silent = false
    /// Told when a run starts (true) and when it is over (false).
    var onRun: ((Bool) -> Void)? = nil
    @ViewBuilder let content: Content
    @StateObject private var model = LivePlayback()

    private var mark: LiveMark? { LiveMark.of(item, sends: sends, library: library) }

    var body: some View {
        if let mark {
            pressing(content.allowsHitTesting(pressToPlay))
                .overlay { FrameLayer(view: model.view).allowsHitTesting(false) }
                .overlay(alignment: .topLeading) { badge(mark).padding(10).padding(.top, badgeTop) }
                .task(id: style.hashValue) {
                    if autoplay || active == true { play(); return }
                    // Once the page has stayed in view for a moment, draw the frames, so a press plays at once.
                    guard prepares, library.asset(item.id) != nil else { return }
                    try? await Task.sleep(for: .milliseconds(600))
                    if !Task.isCancelled { model.prepare(item: item, style: style, aspect: aspect, index: frame - 1, signature: store.settings.signature, library: library) }
                }
                .onDisappear { model.stop() }
                .onChange(of: style) { _, _ in model.stop() }
                .onChange(of: active) { _, on in if on == true { play() } else if on == false { model.stop() } }
                .onChange(of: model.state == .loading || model.state == .playing) { _, running in onRun?(running) }
        } else {
            content
        }
    }

    @ViewBuilder
    private func pressing(_ view: some View) -> some View {
        if pressToPlay { view.onLongPressGesture(minimumDuration: 0.3) { play() } } else { view }
    }

    private func badge(_ mark: LiveMark) -> some View {
        Button(action: play) {
            HStack(spacing: 4) {
                switch model.state {
                case .loading: ProgressView().controlSize(.mini)
                case .failed: Image(systemName: "exclamationmark.triangle")
                default: Image(systemName: mark.symbol)
                }
                Text(model.state == .failed ? "无法播放" : mark.text)
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .glassBackground(in: .capsule)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.state == .failed ? "实况无法播放，再试一次" : "实况，播放")
        .accessibilityValue(value)
        .accessibilityIdentifier("\(tag)-badge-\(frame - 1)")
    }

    private func play() {
        model.play(item: item, style: style, aspect: aspect, index: frame - 1, signature: store.settings.signature, library: library,
                   silent: silent)
    }

    /// 播放中 while it plays; in the debug build also whether its sound played with it, kept after the run until the next
    /// one (the path check reads it, and a run of two seconds is soon over: a test run's simulator lets no sound out,
    /// `SimQuiet`, but the sound is played all the same).
    private var value: String {
        #if DEBUG
        switch (model.state == .playing, model.sounding) {
        case (true, true): return "播放中，有声音"
        case (true, false): return "播放中"
        case (false, true): return "放过，有声音"
        case (false, false): return model.ranSilent ? "放过" : ""
        }
        #else
        return model.state == .playing ? "播放中" : ""
        #endif
    }
}

private struct FrameLayer: UIViewRepresentable {
    let view: FrameView
    func makeUIView(context: Context) -> FrameView { view }
    func updateUIView(_ uiView: FrameView, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: FrameView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

/// An image view with no size of its own (see `FrameLayer`).
final class FrameView: UIImageView {
    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric) }
}

/// One Live Photo's styled frames, drawn ahead when the page is at rest, and played once.
@MainActor
final class LivePlayback: ObservableObject {
    enum State { case idle, loading, playing, failed }
    @Published private(set) var state: State = .idle
    let view: FrameView = {
        let v = FrameView()
        v.contentMode = .scaleAspectFit
        v.isUserInteractionEnabled = false
        v.isHidden = true
        return v
    }()
    private var clock: Ticker?
    private var started: CFTimeInterval = 0
    /// Seconds of the run played so far, and the last tick's time.
    private var played: CFTimeInterval = 0
    private var last: CFTimeInterval = 0
    private var shown = -1
    private var buffer: LiveStyle.FrameBuffer?
    private var sound: LiveSound?
    private var soundJob: Task<Void, Never>?
    private var soundKnown = false
    private var pressed: CFTimeInterval = 0
    /// The sound of this run (or of the last one, once over) was heard (debug: said in the mark's value for the path check).
    @Published private(set) var sounding = false
    /// A run without its sound (the 音乐图集's) got to play, kept after it until the next (debug: said in the mark's value).
    @Published private(set) var ranSilent = false

    /// Frames kept for the photos looked at last, so a second look is at once (the one looked at last first).
    private static var cache: [(key: String, buffer: LiveStyle.FrameBuffer)] = []
    private static var playing: Set<ObjectIdentifier> = []
    private static let longEdge: CGFloat = 720
    private static let fps = 24.0

    /// The buffer for this photo in this style: the one kept, or a new one drawn in the background.
    private func frames(item: PItem, style: FrameStyle, aspect: PostAspect, index: Int, signature: SignatureSettings, library: PhotoLibrary) -> LiveStyle.FrameBuffer {
        let key = "\(item.id)|\(item.editKey)|\(style.hashValue)|\(aspect.rawValue)|\(index)|\(signature.cacheKey)"
        if let at = Self.cache.firstIndex(where: { $0.key == key }), Self.cache[at].buffer.failure == nil, !Self.cache[at].buffer.cancelled {
            // Looked at again: it is the last one dropped.
            let hit = Self.cache.remove(at: at)
            Self.cache.insert(hit, at: 0)
            return hit.buffer
        }
        let buffer = LiveStyle.FrameBuffer(fps: Self.fps)
        Self.cache.removeAll { $0.key == key }
        Self.cache.insert((key, buffer), at: 0)
        while Self.cache.count > 2 {
            let old = Self.cache.removeLast().buffer
            if !Self.playing.contains(ObjectIdentifier(old)) { old.cancel() }
        }
        Task {
            do {
                // Another device's Live Photo: its video, as that device serves it (the video tier of its media).
                let url: URL
                if item.remote?.live == true {
                    guard let proxy = await RemoteMediaCache.shared.ensureVideoProxyFile(itemID: item.id) else { throw LivePhoto.Failure.noVideo }
                    url = proxy
                } else {
                    guard let asset = library.asset(item.id) else { throw LivePhoto.Failure.noVideo }
                    url = try await Self.video(of: asset, id: item.id)
                }
                buffer.setVideo(url)
                guard let look = await LiveStyle.look(item: item, style: style, aspect: aspect, index: index, signature: signature,
                                                      library: library, long: Self.longEdge) else { throw LivePhoto.Failure.noVideo }
                #if DEBUG
                let t0 = CACurrentMediaTime()
                #endif
                await LiveStyle.streamFrames(video: url, look: look, into: buffer)
                #if DEBUG
                DebugProbe.note("live: drew \(buffer.count) frames of \(index + 1) in \(String(format: "%.2f", CACurrentMediaTime() - t0)) s\(buffer.cancelled ? ", stopped" : "")")
                #endif
            } catch {
                buffer.finish(error)
            }
        }
        return buffer
    }

    /// The paired videos being written for a preview, by file: a second look at a photo whose video is still coming
    /// from iCloud waits for that one.
    private static var writing: [String: Task<Void, Error>] = [:]

    /// The paired video of a Live Photo as a file for the preview, written once a session. It is written under another
    /// name and put in place when whole, so a video still coming from iCloud (or one cut off) is never read as if it were
    /// all there, which would play only its first part.
    private static func video(of asset: PHAsset, id: String) async throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pubflow-live-preview", isDirectory: true)
        let url = dir.appendingPathComponent("\(abs(id.hashValue))-\(asset.modificationDate?.timeIntervalSince1970 ?? 0).mov")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        if let job = writing[url.path] { try await job.value; return url }
        let job = Task {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let part = url.appendingPathExtension("part")
            try await LivePhoto.exportVideo(asset, to: part, limit: false)
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: part, to: url)
        }
        writing[url.path] = job
        defer { writing[url.path] = nil }
        try await job.value
        return url
    }

    /// Draw the frames ahead (nothing is shown).
    func prepare(item: PItem, style: FrameStyle, aspect: PostAspect, index: Int, signature: SignatureSettings, library: PhotoLibrary) {
        if state == .idle { _ = frames(item: item, style: style, aspect: aspect, index: index, signature: signature, library: library) }
    }

    /// `silent`: without its sound (the 音乐图集's song plays over it).
    func play(item: PItem, style: FrameStyle, aspect: PostAspect, index: Int, signature: SignatureSettings, library: PhotoLibrary,
              silent: Bool = false) {
        if state == .loading || state == .playing { return }
        let buffer = frames(item: item, style: style, aspect: aspect, index: index, signature: signature, library: library)
        self.buffer = buffer
        Self.playing.insert(ObjectIdentifier(buffer))
        state = .loading
        shown = -1
        started = 0
        played = 0
        last = 0
        sounding = false
        ranSilent = false
        pressed = CACurrentMediaTime()
        #if DEBUG
        DebugProbe.note("live: play \(index + 1), \(buffer.count) frames ready")
        #endif
        if silent {
            soundJob?.cancel()
            soundJob = nil
            sound?.stop()
            sound = nil
            soundKnown = true
        } else {
            loadSound(of: buffer)
        }
        clock = Ticker { [weak self] now in self?.tick(now) }
    }

    /// The sound of the video the frames come from, made ready while the first frames are drawn; started at once if the
    /// frames could not wait for it.
    private func loadSound(of buffer: LiveStyle.FrameBuffer) {
        soundJob?.cancel()
        sound?.stop()
        sound = nil
        soundKnown = false
        soundJob = Task { [weak self] in
            var made: LiveSound?
            if let url = await buffer.video() { made = await LiveSound.make(video: url) }
            guard let self, !Task.isCancelled, self.buffer === buffer else { made?.stop(); return }
            self.sound = made
            self.soundKnown = true
            #if DEBUG
            DebugProbe.note("live: sound \(made == nil ? "none" : String(format: "%.2f s", made?.seconds ?? 0))")
            #endif
            if self.started > 0 { made?.start(at: self.played) }
        }
    }

    /// One tick of the display: the frame the playing time has reached, or a wait for the one still being drawn.
    private func tick(_ now: CFTimeInterval) {
        guard let buffer else { return }
        if buffer.failure != nil, buffer.count == 0 { finish(failed: true); return }
        if started == 0 {
            // Start once a few frames are there (or all of them), so it does not run out at once, and with the sound
            // (waited for a moment at most).
            guard buffer.count >= 6 || buffer.finished else { return }
            guard soundKnown || now - pressed > 0.4 else { return }
            started = now
            state = .playing
            if soundKnown, sound == nil, soundJob == nil { ranSilent = true }
            sound?.start(at: 0)
            #if DEBUG
            DebugProbe.note("live: running, \(buffer.count) frames ready, sound \(sound == nil ? "none" : "on")")
            #endif
        }
        // The playing time: the sound's while it plays (the picture keeps with it), else moved on by the time since the
        // last tick. The sound is never held for the picture (it would stutter, and Photos keeps it going): a frame not
        // drawn yet leaves the newest one drawn up, so a slow drawing shows every frame late rather than skipping to the end.
        let step = last == 0 ? 0 : now - last
        last = now
        if let heard = sound?.clock {
            played = max(played, heard)
            if !sounding { sounding = true }
        } else if sound != nil, !sounding, played == 0, now - started < 0.5 {
            // Its sound is starting (a player takes a moment): the first frame waits for it, half a second at most, so
            // they start together rather than the picture running ahead and then standing until the sound catches up.
        } else {
            played += step
        }
        let index = min(Int(played * buffer.fps), buffer.count - 1)
        if index >= 0, index != shown, let image = buffer.frame(index) {
            // The first frame of a run: a fade from the last run is cut short.
            if shown < 0 { view.layer.removeAllAnimations(); view.alpha = 1 }
            shown = index
            view.image = image
            view.isHidden = false
        }
        // Over once every frame is drawn and the last one has had its time.
        if buffer.finished, shown >= buffer.count - 1, played >= Double(buffer.count) / buffer.fps {
            #if DEBUG
            DebugProbe.note("live: played \(buffer.count) frames in \(String(format: "%.2f", now - started)) s (should be \(String(format: "%.2f", Double(buffer.count) / buffer.fps)) s)")
            #endif
            finish(failed: false, fade: true)
        }
    }

    /// `fade`: played to the end, the last frame fades into the still beneath, as in the Photos app, rather than being cut:
    /// an iPhone's Live Photo video sees about a tenth less than the still (it is cut in for steadying when shot), so a cut
    /// back to the still would jump.
    private func finish(failed: Bool, fade: Bool = false) {
        clock?.stop()
        clock = nil
        soundJob?.cancel()
        soundJob = nil
        sound?.stop()
        sound = nil
        if let buffer {
            Self.playing.remove(ObjectIdentifier(buffer))
            // Dropped from the cache while it played: nobody will play it again, so stop drawing it.
            if !Self.cache.contains(where: { $0.buffer === buffer }) { buffer.cancel() }
        }
        buffer = nil
        state = failed ? .failed : .idle
        guard fade, !view.isHidden else { hideFrames(); return }
        UIView.animate(withDuration: 0.3, delay: 0, options: [.curveEaseOut]) { self.view.alpha = 0 } completion: { [weak self] _ in
            // A new run that started meanwhile keeps the view.
            guard let self, self.buffer == nil else { return }
            self.hideFrames()
        }
    }

    private func hideFrames() {
        view.layer.removeAllAnimations()
        view.isHidden = true
        view.image = nil
        view.alpha = 1
    }

    func stop() {
        guard clock != nil else { return }
        finish(failed: false)
    }
}

/// A Live Photo's sound, played beside its frames (they are pictures drawn ahead with the post's border, so a player of
/// the video itself is not used). As the Photos app plays a Live Photo: silent when the ring switch is on silent, and
/// mixed with whatever else is playing (the ambient category). A 发布机 keeps its own category (`KeepAlive`'s, which
/// keeps it running in the background), so there it is heard whatever the switch.
@MainActor
final class LiveSound {
    private let player: AVPlayer
    /// Where its sound ends, in seconds into the video.
    let seconds: Double

    private init(item: AVPlayerItem, seconds: Double) {
        player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = false
        player.actionAtItemEnd = .pause
        // Played but not let out in a simulator demo or test run (`SimQuiet`).
        player.isMuted = SimQuiet.muteOutput
        self.seconds = seconds
    }

    /// The sound of the video at `url` (its sound track alone, in its place in the video); nil when it has none.
    static func make(video url: URL) async -> LiveSound? {
        sessionReady()
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let range = try? await track.load(.timeRange), range.duration.seconds > 0.05 else { return nil }
        let comp = AVMutableComposition()
        guard let mine = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid),
              (try? mine.insertTimeRange(range, of: track, at: range.start)) != nil else { return nil }
        let item = AVPlayerItem(asset: comp)
        #if DEBUG
        if let tap = AudioMeter.tap() {
            let p = AVMutableAudioMixInputParameters(track: mine)
            p.audioTapProcessor = tap
            let mix = AVMutableAudioMix()
            mix.inputParameters = [p]
            item.audioMix = mix
        }
        #endif
        return LiveSound(item: item, seconds: range.end.seconds)
    }

    /// Where it is while it plays (seconds into the video); nil while it does not (not started yet, or at its end).
    var clock: Double? {
        guard player.timeControlStatus == .playing else { return nil }
        let t = player.currentTime().seconds
        return t.isFinite ? t : nil
    }

    func start(at t: Double) {
        if t > 0.01 { player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) }
        player.play()
        #if DEBUG
        AudioMeter.playing(player)
        #endif
    }

    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private static let session = DispatchQueue(label: "pubflow.live-sound", qos: .userInitiated)

    private static func sessionReady() {
        if SimQuiet.on || KeepAlive.shared.isOn { return }
        session.async {
            let s = AVAudioSession.sharedInstance()
            do {
                if s.category != .ambient { try s.setCategory(.ambient) }
                try s.setActive(true)
            } catch {
                #if DEBUG
                AudioMeter.log("live session: \(error.localizedDescription)")
                #endif
            }
        }
    }
}

/// The display's clock: calls back once for every frame of the screen until stopped.
@MainActor
private final class Ticker: NSObject {
    private var link: CADisplayLink?
    private let handler: (CFTimeInterval) -> Void
    init(_ handler: @escaping (CFTimeInterval) -> Void) {
        self.handler = handler
        super.init()
        let link = CADisplayLink(target: self, selector: #selector(fire(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        self.link = link
    }
    @objc private func fire(_ link: CADisplayLink) {
        handler(link.timestamp)
    }
    func stop() { link?.invalidate(); link = nil }
}
