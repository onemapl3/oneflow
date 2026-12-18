import AVFoundation
import Combine
import Photos
import SwiftUI

/// What a draft's music video is made of, apart from its `VideoEdit`: the photos in order and how each is drawn.
struct VideoSource: Equatable {
    /// The draft's photos, in order (what the platform sends).
    var ids: [String]
    var items: [String: PItem]
    /// Each photo's style, for `VideoEdit.mark`.
    var styles: [String: FrameStyle]
    var signature: SignatureSettings

    static func == (a: VideoSource, b: VideoSource) -> Bool { a.key == b.key }

    /// Everything that changes how a photo is drawn, as the app keeps it.
    var key: String {
        ids.map { id in "\(id)@\(items[id]?.editKey ?? "")@\(styles[id]?.hashValue ?? 0)" }.joined(separator: "|") + "#" + signature.cacheKey
    }

    func photoVersions() -> String {
        guard !ids.isEmpty else { return "" }
        var at: [String: TimeInterval] = [:]
        let localPH = ids.filter { !PhotoFiles.isFile($0) && !RemoteMediaRegistry.shared.isRemote($0) }
        if !localPH.isEmpty {
            PHAsset.fetchAssets(withLocalIdentifiers: localPH, options: nil).enumerateObjects { a, _, _ in
                at[a.localIdentifier] = a.modificationDate?.timeIntervalSince1970 ?? 0
            }
        }
        for id in ids where PhotoFiles.isFile(id) && !RemoteMediaRegistry.shared.isRemote(id) {
            at[id] = Double(PhotoFiles.shared.version(id)) ?? 0
        }
        return ids.map { id in
            if RemoteMediaRegistry.shared.isRemote(id) { return "r" }
            return at[id].map { String(format: "%.3f", $0) } ?? "-"
        }.joined(separator: ",")
    }

    func place(_ e: VideoEdit) -> (String, CGSize) async -> CGImage? {
        let slides = Dictionary(e.slides(from: ids).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let fill = e.backdrop
        let sign = e.markSign ?? signature
        let mark = e.mark && !Signature.blank(sign) ? Signature.image(sign).cgImage : nil
        let spot = e.markSpot, border = e.border, borderColor = e.borderColor
        return { id, size in
            guard let slide = slides[id], !Task.isCancelled else { return nil }
            let item = items[slide.photo]
            let geo = item?.geo ?? Geo(), adjust = item?.adjust, seed = item?.seed ?? 0
            let maxPixel = Int(max(size.width, size.height) * 1.1)
            let src: SourcePhoto?
            if RemoteMediaRegistry.shared.isRemote(slide.photo) {
                src = await PhotoSource.load(id: slide.photo, maxPixel: maxPixel)
            } else if PhotoFiles.isFile(slide.photo) {
                src = await Task.detached(priority: .userInitiated) { () -> SourcePhoto? in
                    guard let url = PhotoFiles.shared.url(for: slide.photo) else { return nil }
                    // For interactive video preview (<= 1200 px, uncropped), prefer an embedded Full-HD camera preview
                    // (e.g. Canon R6 1620x1080 MPF / CR3 PRVW / RAF JPEG) when already >= maxPixel: zero resolution loss,
                    // 20-50x faster editor startup. Full-res export always decodes the original image.
                    if maxPixel <= 1200, geo.box == nil, geo.crop == "original",
                       let fastCG = FileThumbDecoder.decodeEmbeddedIfLargeEnough(url: url, maxPixel: maxPixel, minLongEdge: maxPixel) {
                        return SourcePhoto(image: fastCG, facts: PhotoFacts())
                    }
                    // VideoFrames.placed does not use EXIF facts; decode upright pixels directly without EXIF overhead.
                    // When uncropped and fitted whole (not .fill), compute the exact rendered bounding box from the
                    // header so landscape photos in a 9:16 canvas decode at ~1.1× drawn size instead of 2× oversized.
                    if let cgSrc = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) {
                        var decodeMax = maxPixel
                        if geo.box == nil, geo.crop == "original", geo.straighten == 0, fill != .fill,
                           let props = CGImageSourceCopyPropertiesAtIndex(cgSrc, 0, nil) as? [CFString: Any],
                           let rawW = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
                           let rawH = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
                           rawW > 0, rawH > 0 {
                            let orient = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
                            let exifSwaps = orient >= 5 && orient <= 8
                            let turnSwaps = (geo.rot % 2) != 0
                            let swaps = exifSwaps != turnSwaps
                            let pw = swaps ? rawH : rawW
                            let ph = swaps ? rawW : rawH
                            let b = (min(size.width, size.height) * border.fraction).rounded()
                            let s = min((size.width - 2 * b) / pw, (size.height - 2 * b) / ph)
                            let renderedLong = max(pw * s, ph * s)
                            decodeMax = min(maxPixel, max(256, Int((renderedLong * 1.1).rounded(.up))))
                        }
                        let opts: [CFString: Any] = [
                            kCGImageSourceCreateThumbnailFromImageAlways: true,
                            kCGImageSourceCreateThumbnailWithTransform: true,
                            kCGImageSourceThumbnailMaxPixelSize: decodeMax,
                            kCGImageSourceShouldCacheImmediately: true,
                        ]
                        if let cg = CGImageSourceCreateThumbnailAtIndex(cgSrc, 0, opts as CFDictionary) {
                            return SourcePhoto(image: cg, facts: PhotoFacts())
                        }
                    }
                    return PhotoSource.load(file: url, maxPixel: maxPixel)?.0
                }.value
            } else {
                src = await PhotoSource.load(id: slide.photo, maxPixel: maxPixel)
            }
            guard let src, !Task.isCancelled else { return nil }
            return await Task.detached(priority: .userInitiated) {
                VideoFrames.placed(Output.prepared(src, geo: geo, adjust: adjust, seed: seed), size: size, fill: fill, mark: mark,
                                   spot: spot, border: border, borderColor: borderColor)
            }.value
        }
    }
}

enum SimQuiet {
    static let on: Bool = {
        #if DEBUG && targetEnvironment(simulator)
        let a = ProcessInfo.processInfo.arguments
        return a.contains("-pfDemo") && !a.contains("-pfSound")
        #else
        return false
        #endif
    }()

    /// The sound is made and measured as always, only not let out (debug, `-pfSilentOut`: a device checked at night
    /// next to someone asleep), or nothing is made at all (`on`).
    static let muteOutput: Bool = {
        #if DEBUG
        return on || ProcessInfo.processInfo.arguments.contains("-pfSilentOut")
        #else
        return false
        #endif
    }()
}

/// Songs analysed once (剪映's library songs come analysed): in memory, and on disk, by what the file holds
/// (`MusicStore.digest`), so two songs of the same name never share beats.
@MainActor
enum BeatCache {
    private static var memory: [String: BeatInfo] = [:]
    private static var running: [String: Task<BeatInfo?, Never>] = [:]
    /// Files that could not be analysed, not tried again on every change.
    private static var failed = Set<String>()

    private struct Stored: Codable {
        var duration: Double
        var bpm: Double
        var beats: [Double]
        var peaks: [Double]
        var version: Int
    }

    static let version = 3

    private static func key(_ url: URL) -> String {
        if let d = MusicStore.digest(url) { return "sha-\(d)" }
        let a = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = a?[.size] as? Int ?? 0
        let date = (a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(url.lastPathComponent)-\(size)-\(Int(date))"
    }

    private static var dir: URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("PubFlow/beats", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func cached(_ url: URL) -> BeatInfo? { memory[key(url)] }

    static func info(_ url: URL) async -> BeatInfo? {
        let k = key(url)
        if let hit = memory[k] { return hit }
        if failed.contains(k) { return nil }
        if let r = running[k] { return await r.value }
        let file = dir.appendingPathComponent(k.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? k).appendingPathExtension("json")
        let task = Task<BeatInfo?, Never> {
            if let d = try? Data(contentsOf: file), let s = try? JSONDecoder().decode(Stored.self, from: d), s.version == version {
                return BeatInfo(duration: s.duration, bpm: s.bpm, beats: s.beats, peaks: s.peaks)
            }
            guard let b = try? await BeatDetector.analyze(url: url) else { return nil }
            let s = Stored(duration: b.duration, bpm: b.bpm, beats: b.beats, peaks: b.peaks, version: version)
            if let d = try? JSONEncoder().encode(s) { try? d.write(to: file) }
            return b
        }
        running[k] = task
        let b = await task.value
        running[k] = nil
        if let b { memory[k] = b } else { failed.insert(k) }
        return b
    }
}

#if targetEnvironment(macCatalyst)
/// A Catalyst window can remain visible and its scene active after switching apps. Also catch
/// UIKit background transitions (minimizing or moving to another Space). Returning never starts playback.
@MainActor
final class MacPreviewActivity {
    private var changes: AnyCancellable?
    private(set) var active = true

    init(pause: @escaping @MainActor () -> Void) {
        let center = NotificationCenter.default
        let resign = Notification.Name("NSApplicationDidResignActiveNotification")
        let activate = Notification.Name("NSApplicationDidBecomeActiveNotification")
        changes = Publishers.MergeMany([resign, activate, UIApplication.willResignActiveNotification,
                                        UIApplication.didEnterBackgroundNotification, UIApplication.didBecomeActiveNotification]
            .map { center.publisher(for: $0) })
            .sink { [weak self] notification in
                guard let self else { return }
                self.active = notification.name == activate || notification.name == UIApplication.didBecomeActiveNotification
                if !self.active { pause() }
            }
    }
}
#endif

/// One draft's music video while it is shown: the live preview (an AVPlayer whose frames the renderer draws), the
/// timetable, and the edits with undo. The 发布稿 page's card and the editor share it.
@MainActor
final class VideoSession: ObservableObject {
    @Published private(set) var edit: VideoEdit
    @Published private(set) var timeline: VideoTimeline = .empty
    @Published private(set) var beat: BeatInfo?
    /// The song's length, for the selection.
    @Published private(set) var songLength: Double?
    @Published private(set) var preparing = true
    @Published private(set) var missing: [String] = []
    @Published var time = 0.0
    @Published private(set) var playing = false
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    /// The picture as it will be, laid over the player while a new player item is put in (it shows black meanwhile).
    @Published private(set) var still: CGImage?
    /// Counts the changes now on screen: a pinch let go keeps showing until its picture is in (no jump back and forth).
    @Published private(set) var shown = 0

    let player = AVPlayer()
    private(set) var source: VideoSource
    /// Nothing can be changed: it went out.
    let locked: Bool
    private let save: (VideoEdit) -> Void
    private var holding = false
    private var unsaved: VideoEdit?
    private var resign: NSObjectProtocol?
    #if targetEnvironment(macCatalyst)
    private var activity: MacPreviewActivity?
    #endif
    private var frames: VideoFrames?
    private struct FrameKey: Equatable {
        var common: String
        var slides: [String: String]
    }
    private var framesKey: FrameKey?
    private var undo: [VideoEdit] = []
    private var redo: [VideoEdit] = []
    private var observer: Any?
    private var seeking = false
    private var pendingSeek: (Double, Bool)?
    private var building: Task<Void, Never>?
    private var ended: NSObjectProtocol?
    private var renderer: VideoRenderer?
    /// What the player item was made for: while it stays the same, new photos are swapped into its renderer instead.
    private struct ItemKey: Equatable {
        var timeline: VideoTimeline
        var look: VideoLook
        var song: URL?
        var volume: Double
        var fadeOut: Bool
        var size: CGSize
    }
    private var itemKey: ItemKey?
    /// The song (name and what it holds) `beat` belongs to.
    private var beatSong: String?
    private var installs = 0

    private static func songKey(_ e: VideoEdit) -> String { "\(e.song ?? "")|\(e.songID ?? "")" }

    init(edit: VideoEdit, source: VideoSource, locked: Bool, save: @escaping (VideoEdit) -> Void) {
        self.edit = edit
        self.source = source
        self.locked = locked
        self.save = save
        player.isMuted = SimQuiet.muteOutput
        #if targetEnvironment(macCatalyst)
        activity = MacPreviewActivity { [weak self] in self?.pause() }
        #endif
        Self.soundReady()
        resign = NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveNow() }
        }
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            MainActor.assumeIsolated {
                guard let self, !self.seeking else { return }
                self.time = t.seconds
            }
        }
    }

    deinit {
        if let observer { player.removeTimeObserver(observer) }
        if let ended { NotificationCenter.default.removeObserver(ended) }
        if let resign { NotificationCenter.default.removeObserver(resign) }
    }

    var songURL: URL? { edit.songURL }

    /// The song file is gone (removed from the music folder): the preview is silent, and nothing is exported or sent,
    /// until another is picked or the music is taken off.
    var songMissing: Bool { edit.songMissing }

    var songTitle: String {
        guard let title = edit.songTitle else { return "无音乐" }
        return songMissing ? "未找到音乐「\(title)」，请重新选择" : title
    }

    // MARK: picking a song

    private var songTicket = 0

    /// A ticket for a song that takes a while to get; any earlier one is no longer wanted.
    func songRequest() -> Int {
        songTicket += 1
        return songTicket
    }

    /// The songs still being fetched are no longer wanted (the list closed).
    func dropSongRequests() { songTicket += 1 }

    /// `ticket` is the latest song asked for, still wanted.
    func isCurrent(_ ticket: Int) -> Bool { ticket == songTicket }

    /// Plays `url` (what it holds: `id`) from now on, nil: no music; with a `ticket`, only when no later choice was made.
    /// True when it was set.
    @discardableResult
    func setSong(_ url: URL?, id: String?, ticket: Int? = nil) -> Bool {
        if let ticket, ticket != songTicket { return false }
        songTicket += 1
        change { $0.setSong(url?.lastPathComponent, id: id) }
        return true
    }

    /// Starts (or catches up after the draft's photos or styles changed elsewhere).
    func update(source new: VideoSource) {
        let changed = new != source
        source = new
        if changed || frames == nil { rebuild() }
    }

    func start() {
        if frames == nil { rebuild() }
    }

    // MARK: edits

    /// Changes the settings: one step of undo, saved into the draft, the preview rebuilt where it stands.
    func change(_ apply: (inout VideoEdit) -> Void) {
        guard !locked else { return }
        var e = edit
        apply(&e)
        guard e != edit else { return }
        undo.append(edit)
        if undo.count > 100 { undo.removeFirst() }
        redo = []
        set(e)
    }

    func undoLast() {
        guard let e = undo.popLast() else { return }
        redo.append(edit)
        set(e)
    }

    func redoLast() {
        guard let e = redo.popLast() else { return }
        undo.append(edit)
        set(e)
    }

    private func set(_ e: VideoEdit) {
        hangMark("set")
        edit = e
        canUndo = !undo.isEmpty
        canRedo = !redo.isEmpty
        if holding { unsaved = e } else { save(e) }
        hangMark("saved")
        if e.song == nil || (beat != nil && beatSong == Self.songKey(e)) {
            timeline = VideoTimeline.make(ids: source.ids, edit: e, beat: e.song == nil ? nil : beat)
        }
        hangMark("tl sync")
        rebuild()
        hangMark("set done")
    }

    /// The timetable for the settings as they are (also for what-ifs, like the total for another length).
    func timeline(for e: VideoEdit) -> VideoTimeline {
        VideoTimeline.make(ids: source.ids, edit: e, beat: e.song == edit.song && e.songID == edit.songID ? beat : nil)
    }

    // MARK: building the preview

    func checkPhotos() {
        guard frames != nil else { return }
        if framesKey != frameKey(edit, source, versions: source.photoVersions()) { rebuild() }
    }

    private func frameKey(_ e: VideoEdit, _ src: VideoSource, versions: String) -> FrameKey {
        let common = "\(src.key)|\(versions)|\(e.aspect)|\(e.dressKey)|\(e.backdrop)"
        var slides: [String: String] = [:]
        for (index, slide) in e.slides(from: src.ids).enumerated() {
            let number = e.mark && e.slides != nil ? index : 0
            slides[slide.id] = "\(slide.photo)@\(slide.frame?.key ?? "")@\(number)"
        }
        return FrameKey(common: common, slides: slides)
    }

    private func rebuild() {
        building?.cancel()
        let e = edit, src = source
        let url = e.songURL
        let song = url.flatMap { MusicStore.digest($0) }
        if beatFor != song {
            beat = nil
            beatFor = nil
            beatSong = nil
            songLength = nil
        }
        building = Task { [weak self] in
            guard let self else { return }
            hangMark("rebuild start")
            // Photos asked off the main thread (a fetch from the library on every change).
            let versions = await Task.detached(priority: .userInitiated) { src.photoVersions() }.value
            guard !Task.isCancelled else { return }
            // The song's beats, for this very file (once per song).
            var b: BeatInfo?
            if let url, let song {
                if self.beatFor == song, let known = self.beat { b = known } else { b = BeatCache.cached(url) }
                if b == nil { b = await BeatCache.info(url) }
            }
            guard !Task.isCancelled, self.edit.song == e.song, self.edit.songID == e.songID else { return }
            self.beat = b
            self.beatFor = b == nil ? nil : song
            self.beatSong = b == nil ? nil : Self.songKey(e)
            self.songLength = b?.duration
            let tl = VideoTimeline.make(ids: src.ids, edit: e, beat: b)
            self.timeline = tl
            hangMark("timeline")
            // The photos on the canvas, once per look of them.
            let fkey = self.frameKey(e, src, versions: versions)
            if self.frames == nil || self.framesKey != fkey {
                self.preparing = true
                // For remote music videos, batch-prefetch slide previews (4 concurrent) so playback is smooth & local.
                let remoteSlidePhotos = e.slides(from: src.ids).map(\.photo).filter { RemoteMediaRegistry.shared.isRemote($0) }
                if !remoteSlidePhotos.isEmpty {
                    await RemoteMediaCache.shared.prefetchPreviews(remoteSlidePhotos, maxPixel: 1600)
                    guard !Task.isCancelled else { return }
                }
                let f = VideoFrames(size: e.previewCanvas, keep: 999, place: src.place(e))
                if let old = self.frames, let previous = self.framesKey, previous.common == fkey.common {
                    f.reuse(fkey.slides.compactMap { previous.slides[$0.key] == $0.value ? $0.key : nil }, from: old)
                }
                // The photo on screen and the ones next to it first, so the picture never goes black; then the start.
                let k = tl.clips.isEmpty ? 0 : tl.clip(at: min(self.time, max(0, tl.total - 0.01)))
                let near = tl.clips.indices.filter { abs($0 - k) <= 1 }.map { tl.clips[$0].id }
                await f.ensure(near + tl.clips.prefix(2).map(\.id))
                guard !Task.isCancelled else { return }
                self.frames = f
                self.framesKey = fkey
                hangMark("frames")
            }
            guard let current = self.frames else { return }
            let key = ItemKey(timeline: tl, look: e.look, song: url, volume: e.volume, fadeOut: e.fadeOut, size: current.size)
            if let r = self.renderer, self.itemKey == key, self.player.currentItem != nil {
                // Only how the photos look changed: into the player as it is, the frame on screen drawn again.
                if r.frames !== current {
                    r.frames = current
                    self.redraw()
                }
            } else {
                hangMark("install")
                await self.install(tl, e)
                hangMark("installed")
                guard !Task.isCancelled else { return }
                self.itemKey = key
            }
            self.shown += 1
            guard !Task.isCancelled, let f = self.frames else { return }
            // The rest, also those a build cancelled half-way left unmade (they would stay black).
            let slideIDs = tl.clips.map(\.id)
            let rest = f.pending(slideIDs)
            if !rest.isEmpty {
                self.preparing = true
                await f.ensure(rest)
                guard !Task.isCancelled else { return }
                // Redraw the frame on screen now every photo is in.
                self.redraw()
            }
            self.missing = f.missing(slideIDs)
            self.preparing = false
            hangMark("ready")
        }
    }

    private func redraw() {
        hangMark("redraw")
        guard let item = player.currentItem, let r = renderer else { return }
        item.videoComposition = VideoComposition.videoComposition(r)
        if !playing { seek(time, exact: true) }
    }

    /// The song file `beat` was worked out from (`MusicStore.digest`).
    private var beatFor: String?

    /// A new player item for timeline `tl`, back where the playhead was.
    private func install(_ tl: VideoTimeline, _ e: VideoEdit) async {
        guard let frames else { return }
        let r = VideoRenderer(timeline: tl, look: e.look, frames: frames)
        guard let item = try? await VideoComposition.playerItem(renderer: r, song: songURL, songStart: tl.songStart, volume: e.volume, fadeOut: e.fadeOut),
              !Task.isCancelled else { return }
        let at = min(time, max(0, tl.total - 0.05))
        // The new picture over the player until the new item shows it (a new item is black for a moment).
        installs += 1
        let n = installs
        #if DEBUG
        var lap = CFAbsoluteTimeGetCurrent()
        func mark(_ what: String) {
            let now = CFAbsoluteTimeGetCurrent()
            DebugLog.write(String(format: "PF-INSTALL %@ %.1f ms", what, (now - lap) * 1000))
            lap = now
        }
        #else
        func mark(_ what: String) {}
        #endif
        let img = r.image(at: at)
        still = VideoColor.ci.createCGImage(img, from: img.extent, format: .BGRA8, colorSpace: VideoColor.space)
        mark("still")
        hangMark("still")
        renderer = r
        player.replaceCurrentItem(with: item)
        mark("replace")
        hangMark("replaced")
        if let ended { NotificationCenter.default.removeObserver(ended) }
        ended = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Loops, like the finished video on the platforms.
                self.player.seek(to: .zero)
                if self.playing { self.player.play() }
            }
        }
        await player.seek(to: CMTime(seconds: at, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        mark("seek (waited)")
        time = at
        if playing { player.play() }
        mark("play")
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            if let self, self.installs == n { self.still = nil }
        }
    }

    // MARK: playing

    func togglePlay() {
        #if targetEnvironment(macCatalyst)
        guard activity?.active == true else { return }
        #endif
        if playing {
            player.pause()
        } else {
            if time >= timeline.total - 0.05 { player.seek(to: .zero) }
            Self.soundOn()
            player.play()
            #if DEBUG
            AudioMeter.playing(player)
            #endif
        }
        playing.toggle()
    }

    static func soundOn() {
        if SimQuiet.on { return }
        audio.async {
            let s = AVAudioSession.sharedInstance()
            do {
                if s.category != .playback || s.mode != .moviePlayback { try s.setCategory(.playback, mode: .moviePlayback) }
                try s.setActive(true)
            } catch {
                #if DEBUG
                AudioMeter.log("session: \(error.localizedDescription)")
                #endif
            }
        }
    }

    /// The category only, which does not stop other apps' sound (that waits for playing).
    static func soundReady() {
        if SimQuiet.on { return }
        audio.async {
            let s = AVAudioSession.sharedInstance()
            if s.category != .playback || s.mode != .moviePlayback { try? s.setCategory(.playback, mode: .moviePlayback) }
        }
    }

    private static let audio = DispatchQueue(label: "pubflow.audio-session", qos: .userInitiated)

    /// The editor opened (`true`) or closed (`false`, the settings saved into the draft).
    func hold(_ on: Bool) {
        holding = on
        if !on { saveNow() }
    }

    /// The settings not yet in the draft, into it.
    func saveNow() {
        guard let e = unsaved else { return }
        unsaved = nil
        save(e)
    }

    func pause() {
        player.pause()
        playing = false
    }

    /// Plays from the start (试听 a part of the song just picked: the player made again for it starts there too).
    func playFromStart() {
        #if targetEnvironment(macCatalyst)
        guard activity?.active == true else { return }
        #endif
        seek(0, exact: true)
        Self.soundOn()
        player.play()
        playing = true
    }

    /// Dragging the timeline: quick, near seeks while the finger moves (剪映's smooth seek), an exact one when it lifts.
    func seek(_ t: Double, exact: Bool) {
        let t = max(0, min(t, max(0, timeline.total - 0.01)))
        time = t
        pendingSeek = (t, exact)
        guard !seeking else { return }
        seeking = true
        Task {
            while let (target, exact) = pendingSeek {
                pendingSeek = nil
                let tol = exact ? CMTime.zero : CMTime(value: 1, timescale: 15)
                await player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: tol, toleranceAfter: tol)
            }
            seeking = false
        }
    }

    // MARK: export

    /// The finished video at full size, through the same renderer (and the same cache as 发布).
    func export(owner: UUID) async throws -> URL {
        try await VideoMaker.shared.make(owner: owner, edit: edit, source: source)
    }
}
