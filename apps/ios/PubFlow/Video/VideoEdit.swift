import CoreGraphics
import Foundation

struct VideoEdit: Codable, Hashable {
    var slides: [VideoSlide]?
    var aspect: VideoAspect = .r9x16
    /// The 画幅 was picked by hand: photos added later do not change it (a new video takes the photos' direction).
    var aspectPicked: Bool?
    /// 清晰度 of the file; nil: the app's default (`AppSettings.videoResolution`, 1080p).
    var resolution: VideoResolution?
    var songEnd: Double?
    var style: FrameStyle?
    /// The song: a file in the app's music folder (`MusicStore`). Nil: no music, a silent video.
    var song: String?
    /// What the song file holds (`MusicStore.digest`), so another file of the same name is never taken for it. Nil in
    /// settings made from before (by name only).
    var songID: String?
    /// Where the video starts in the song, in seconds. Nil: at the song's loudest stretch (一键出片).
    var songStart: Double?
    /// Seconds each photo is on screen (0.5–5), unless it has its own (`photoSeconds`) or the cut goes by beats.
    var perPhoto: Double = 1.5
    /// Photos given their own length (只改这一张).
    var photoSeconds: [String: Double]?
    /// Photos left out of the video (移出), still in the draft for the other platforms.
    var skip: [String]?
    var beatsPerPhoto: Int?
    /// 卡点: every cut moved onto the nearest beat (at most half a beat away).
    var snap = true
    var look: VideoLook = .clean
    var fit: VideoFit = .blur
    /// 0…1.
    var volume = 1.0
    /// The song fades out over the last 1.5 s.
    var fadeOut = true
    /// Each photo in the draft's style (its frame and watermark, `FrameRenderer`) instead of the bare photo (`fit`).
    var mark = false
    var border: VideoBorder = .none
    var borderColor: VideoBorderColor = .white
    /// 水印: where it goes, and which one (nil: the app's own signature, 设置里的水印).
    var markSpot: VideoMarkSpot = .auto
    var markSign: SignatureSettings?
    var template: String?

    static let perPhotoRange = 0.5...5.0
    static let maxTotal = 60.0

    init(song: String? = nil, songID: String? = nil) {
        self.song = song
        self.songID = songID
    }

    /// A new music video (一键出片): 1.5 s a photo, on the beat, straight cuts, the whole photo on a blurred copy of itself.
    static func fresh(song: String?) -> VideoEdit {
        var e = VideoEdit(song: song, songID: song.flatMap { MusicStore.digest(MusicStore.dir.appendingPathComponent($0)) })
        e.fit = .white
        e.perPhoto = 2.5
        if song != nil { e.songStart = 0 }
        return e
    }

    static func legacy(song: String?) -> VideoEdit {
        var e = VideoEdit(song: song)
        e.perPhoto = VideoPlan.silentPerPhoto
        e.beatsPerPhoto = 0
        e.look = .soft
        e.mark = true
        return e
    }

    /// Plays `name` (holding `id`) from now on; nil: no music. Where it starts is worked out again for the new song.
    mutating func setSong(_ name: String?, id: String?) {
        guard name != song || id != songID else { return }
        song = name
        songID = name == nil ? nil : id
        songStart = name == nil ? nil : 0
        songEnd = nil
    }

    // Read field by field, each with its default when missing, so settings saved by another version still read.
    private enum CodingKeys: String, CodingKey {
        case song, songID, songStart, perPhoto, photoSeconds, skip, beatsPerPhoto, snap, look, fit, volume, fadeOut, mark
        case slides, aspect, aspectPicked, resolution, songEnd, style, template, border, borderColor, markSpot, markSign
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = VideoEdit()
        slides = try? c.decodeIfPresent([VideoSlide].self, forKey: .slides)
        aspect = (try? c.decodeIfPresent(VideoAspect.self, forKey: .aspect)) ?? d.aspect
        aspectPicked = try? c.decodeIfPresent(Bool.self, forKey: .aspectPicked)
        resolution = try? c.decodeIfPresent(VideoResolution.self, forKey: .resolution)
        songEnd = try? c.decodeIfPresent(Double.self, forKey: .songEnd)
        style = try? c.decodeIfPresent(FrameStyle.self, forKey: .style)
        song = try c.decodeIfPresent(String.self, forKey: .song)
        songID = try c.decodeIfPresent(String.self, forKey: .songID)
        songStart = try c.decodeIfPresent(Double.self, forKey: .songStart)
        perPhoto = (try? c.decodeIfPresent(Double.self, forKey: .perPhoto)) ?? d.perPhoto
        photoSeconds = try? c.decodeIfPresent([String: Double].self, forKey: .photoSeconds)
        skip = try? c.decodeIfPresent([String].self, forKey: .skip)
        beatsPerPhoto = try? c.decodeIfPresent(Int.self, forKey: .beatsPerPhoto)
        snap = (try? c.decodeIfPresent(Bool.self, forKey: .snap)) ?? d.snap
        look = (try? c.decodeIfPresent(VideoLook.self, forKey: .look)) ?? d.look
        fit = (try? c.decodeIfPresent(VideoFit.self, forKey: .fit)) ?? d.fit
        volume = (try? c.decodeIfPresent(Double.self, forKey: .volume)) ?? d.volume
        fadeOut = (try? c.decodeIfPresent(Bool.self, forKey: .fadeOut)) ?? d.fadeOut
        mark = (try? c.decodeIfPresent(Bool.self, forKey: .mark)) ?? d.mark
        template = try? c.decodeIfPresent(String.self, forKey: .template)
        border = (try? c.decodeIfPresent(VideoBorder.self, forKey: .border)) ?? d.border
        borderColor = (try? c.decodeIfPresent(VideoBorderColor.self, forKey: .borderColor)) ?? d.borderColor
        markSpot = (try? c.decodeIfPresent(VideoMarkSpot.self, forKey: .markSpot)) ?? d.markSpot
        markSign = try? c.decodeIfPresent(SignatureSettings.self, forKey: .markSign)
    }

    /// What of the 边框 and 水印 changes how a photo is drawn (the preview's and the cache's key).
    var dressKey: String {
        "\(mark)|\(border.rawValue)|\(borderColor.rawValue)|\(markSpot.rawValue)|\(markSign?.cacheKey ?? "")"
    }

    var skipped: Set<String> { Set(skip ?? []) }

    func seconds(of id: String) -> Double {
        if let slides { return slides.first { $0.id == id }?.seconds ?? perPhoto }
        return photoSeconds?[id] ?? perPhoto
    }

    func slides(from ids: [String]) -> [VideoSlide] {
        if let slides { return slides.map { VideoSlide(id: $0.id, photo: $0.photo, seconds: $0.seconds) } }
        let skip = skipped
        return ids.filter { !skip.contains($0) }.map { VideoSlide(id: $0, photo: $0) }
    }

    var backdrop: VideoFit { fit == .fill ? .white : fit }

    /// The canvas of the file at `r` (even sides).
    func canvas(_ r: VideoResolution) -> CGSize { aspect.size(short: r.short) }

    /// The live preview's canvas: 540 on the short side.
    var previewCanvas: CGSize { aspect.size(short: 540) }

    /// For the cache of finished videos: everything that changes the picture or the sound (not the 清晰度, which the
    /// cache keeps apart).
    var cacheKey: String {
        let own = (photoSeconds ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
        let cut = (slides ?? []).map(\.key).joined(separator: ",")
        return [song ?? "-", songID ?? "", songStart.map { String(format: "%.3f", $0) } ?? "auto", String(perPhoto), own,
                (skip ?? []).joined(separator: ","), beatsPerPhoto.map(String.init) ?? "s", snap ? "snap" : "",
                look.rawValue, fit.rawValue, String(volume), fadeOut ? "fade" : "", dressKey,
                cut, aspect.rawValue, songEnd.map { String(format: "%.3f", $0) } ?? "free",
                style.map { String($0.hashValue) } ?? ""].joined(separator: "|")
    }
}

struct VideoSlide: Codable, Hashable, Identifiable {
    var id = UUID().uuidString
    /// The project's photo (`PItem.id`).
    var photo: String
    /// Its own length (只改这一张); nil: the video's (`VideoEdit.perPhoto`).
    var seconds: Double?
    /// How it is framed; nil: as the video's 画面 places it.
    var frame: SlideFrame?

    var key: String {
        "\(id)=\(photo)@\(seconds.map { String($0) } ?? "")@\(frame?.key ?? "")"
    }
}

struct SlideFrame: Codable, Hashable {
    /// Quarter turns clockwise, 0–3.
    var turns = 0
    /// Mirrored left to right (after turning).
    var flip = false
    /// 1: as `fit` places it (the whole photo, or filling for 铺满); more zooms in. 0.5…4; with a style, 1…4 and the
    /// zoom is of the photo inside the frame (the frame keeps its size).
    var scale = 1.0
    /// The photo's centre moved by these fractions of the canvas's width and height (with a style: of the photo's own).
    var x = 0.0
    var y = 0.0
    /// Its own 画面; nil: the video's.
    var fit: VideoFit?

    static let scales = 0.5...4.0

    var isIdentity: Bool { turns % 4 == 0 && !flip && scale == 1 && x == 0 && y == 0 && fit == nil }

    var key: String {
        String(format: "%d%@%.4f,%.4f,%.4f%@", turns % 4, flip ? "f" : "", scale, x, y, fit?.rawValue ?? "")
    }
}

enum VideoAspect: String, Codable, CaseIterable, Identifiable {
    case r16x9 = "16:9"
    case r4x3 = "4:3"
    case r1x1 = "1:1"
    case r3x4 = "3:4"
    case r9x16 = "9:16"

    var id: String { rawValue }
    var title: String { rawValue }
    var note: String {
        switch self {
        case .r9x16: return "竖屏"
        case .r16x9: return "横屏"
        case .r3x4: return "竖幅"
        case .r4x3: return "横幅"
        case .r1x1: return "方形"
        }
    }

    /// Width over height.
    var ratio: Double {
        switch self {
        case .r9x16: return 9.0 / 16
        case .r16x9: return 16.0 / 9
        case .r3x4: return 3.0 / 4
        case .r4x3: return 4.0 / 3
        case .r1x1: return 1
        }
    }

    var isLandscape: Bool { ratio > 1 }

    /// The canvas with `short` on its short side, both sides even.
    func size(short: Int) -> CGSize {
        let long = Int((Double(short) / min(ratio, 1 / ratio)).rounded()) & ~1
        let s = short & ~1
        return isLandscape ? CGSize(width: long, height: s) : CGSize(width: s, height: long)
    }

    static func forPhotos(_ ratios: [Double]) -> VideoAspect {
        guard !ratios.isEmpty else { return .r9x16 }
        return ratios.filter { $0 > 1 }.count * 2 > ratios.count ? .r16x9 : .r9x16
    }
}

enum VideoResolution: String, Codable, CaseIterable, Identifiable {
    case p720
    case p1080
    case k2
    case k4

    var id: String { rawValue }
    /// Pixels on the short side.
    var short: Int {
        switch self {
        case .p720: return 720
        case .p1080: return 1080
        case .k2: return 1440
        case .k4: return 2160
        }
    }
    var bitRate: Int {
        switch self {
        case .p720: return 4_000_000
        case .p1080: return 8_000_000
        case .k2: return 14_000_000
        case .k4: return 28_000_000
        }
    }
    var title: String {
        switch self {
        case .p720: return "720p"
        case .p1080: return "1080p"
        case .k2: return "2K"
        case .k4: return "4K"
        }
    }
    var note: String {
        switch self {
        case .p720: return "轻量画质，文件较小"
        case .p1080: return "高清画质，各平台通用"
        case .k2: return "超清画质，细节更丰富"
        case .k4: return "极清画质，文件较大"
        }
    }
    /// One step down, for a file too big to upload (`Clip.maxBytes`); nil at 720p.
    var lower: VideoResolution? {
        switch self {
        case .p720: return nil
        case .p1080: return .p720
        case .k2: return .p1080
        case .k4: return .k2
        }
    }
}

enum VideoLook: String, Codable, CaseIterable, Identifiable {
    /// 直接切换 (the default).
    case clean
    /// 渐变: each photo fades in over the one before, 0.3 s.
    case soft

    init(from decoder: Decoder) throws {
        self = VideoLook(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .clean
    }

    var id: String { rawValue }
    var title: String {
        switch self {
        case .clean: return "直接切换"
        case .soft: return "渐变"
        }
    }
}

/// 边框: the width of the frame round a photo (a part of the canvas's short side). The photo and its frame go whole
/// into the 画幅.
enum VideoBorder: String, Codable, CaseIterable, Identifiable {
    case none, thin, medium, wide
    var id: String { rawValue }
    var title: String {
        switch self {
        case .none: return "无"
        case .thin: return "细"
        case .medium: return "中"
        case .wide: return "宽"
        }
    }
    var fraction: CGFloat {
        switch self {
        case .none: return 0
        case .thin: return 0.012
        case .medium: return 0.03
        case .wide: return 0.06
        }
    }
}

enum VideoBorderColor: String, Codable, CaseIterable, Identifiable {
    case white, black, cream
    var id: String { rawValue }
    var title: String {
        switch self {
        case .white: return "白"
        case .black: return "黑"
        case .cream: return "米色"
        }
    }
    var rgb: (Double, Double, Double) {
        switch self {
        case .white: return (1, 1, 1)
        case .black: return (0.05, 0.05, 0.05)
        case .cream: return (0.96, 0.92, 0.84)
        }
    }
}

/// 水印位置: `auto` is under the photo when there is a band, else its lower right; the others are in the photo's own
/// corner or bottom edge.
enum VideoMarkSpot: String, Codable, CaseIterable, Identifiable {
    case auto, bottom, bottomRight, bottomLeft, topRight
    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return "自动"
        case .bottom: return "下中"
        case .bottomRight: return "右下"
        case .bottomLeft: return "左下"
        case .topRight: return "右上"
        }
    }
}

/// 画面: how a photo sits in the 9:16 frame when it is not drawn in the draft's style.
enum VideoFit: String, Codable, CaseIterable, Identifiable {
    /// The whole photo, over a blurred, darker copy of itself filling the frame.
    case blur
    /// The whole photo on black.
    case black
    case fill
    case white

    var id: String { rawValue }
    var title: String {
        switch self {
        case .blur: return "模糊"
        case .black: return "黑色"
        case .fill: return "铺满"
        case .white: return "白色"
        }
    }

    static let offered: [VideoFit] = [.white, .black, .blur]
}

extension VideoEdit {
    static func of(_ post: Post) -> VideoEdit {
        post.videoEdit ?? .legacy(song: MusicStore.choiceName(for: post.id) ?? post.cid.flatMap { MusicStore.choiceName(for: $0) })
    }

    /// The song file, when there is a song and its file is there.
    var songURL: URL? { MusicStore.resolve(song, id: songID) }

    /// A song is set but its file is not on the phone: nothing is cut or sent until another is picked or it is taken off.
    var songMissing: Bool { song != nil && songURL == nil }

    var songTitle: String? { song.map { MusicStore.shown(($0 as NSString).deletingPathExtension) } }
}

extension VideoSource {
    static func of(_ post: Post, in project: Project, signature: SignatureSettings) -> VideoSource {
        var ids: [String]
        if let slides = VideoEdit.of(post).slides {
            var seen = Set<String>()
            ids = slides.map(\.photo).filter { seen.insert($0).inserted }
        } else {
            ids = post.ids
        }
        ids = ids.filter { project.item($0) != nil && project.item($0)?.isVideo != true }
        var items: [String: PItem] = [:]
        for id in ids { items[id] = project.item(id) }
        return VideoSource(ids: ids, items: items, styles: post.photoStyleTable, signature: signature)
    }
}
