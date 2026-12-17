import CoreGraphics
import Foundation

/// Non-destructive geometry for one photo inside a project. The original in Photos never changes.
struct Geo: Codable, Hashable {
    var crop = "original"
    var rot = 0
    var straighten = 0.0
    /// Mirrored left to right, as the photo looks after `rot`. Missing in older saves.
    var flipH: Bool?
    /// A crop placed by hand: x, y, w, h as fractions of the rotated photo. Missing: `crop` centered.
    var box: [Double]?
    var vertical: Double?
    var horizontal: Double?

    var isEdited: Bool { crop != "original" || rot % 4 != 0 || straighten != 0 || flipH == true || box != nil || hasPerspective }
    /// Cache key. Unchanged for photos that were never flipped or placed by hand.
    var key: String {
        var k = "\(crop)|\(rot)|\(straighten)"
        if flipH == true { k += "|f" }
        if hasPerspective { k += "|p\(vertical ?? 0),\(horizontal ?? 0)" }
        if let box { k += "|b" + box.map { String(format: "%.4f", $0) }.joined(separator: ",") }
        return k
    }
}

struct PItem: Codable, Identifiable, Hashable {
    var id: String
    var w: Int
    var h: Int
    var date: Date?
    var lat: Double?
    var lon: Double?
    var geo = Geo()
    /// Set for stitched images: the photos they were made from.
    var sources: [String]?
    /// Light and color (调整). Missing in older saves and for photos never adjusted.
    var adjust: Adjust?
    var photoStyle: FrameStyle?
    /// The film a scan was shot on, as projects brought from the old Mac workbench carry it, e.g. "Kodak Vision3 250D 5207".
    /// "" is a film scan whose stock is unknown. It wins over the film typed in for the collection. Missing otherwise.
    var film: String?
    /// 旗标: kept on a first pass through the photos (筛选 can show only these). Missing: not flagged.
    var flag: Bool?
    /// 星级 1…5, given by hand. Missing: none. Photos picked for a post without choosing go most stars first.
    var rating: Int?
    /// A video's length in seconds. Missing: a photo (older saves hold photos only).
    var duration: Double?
    /// Cross-device catalog metadata (EXIF, filename, byte size, volume, bundle index). Nil for local projects.
    var remote: RemoteItemMeta?

    var isStitch: Bool { sources != nil }
    var isVideo: Bool { duration != nil }
    /// Anything changed in the editor: crop, rotation, flip, straighten or adjustments.
    var isEdited: Bool { geo.isEdited || !(adjust?.isNeutral ?? true) }
    /// Cache key for every rendering of this photo: geometry plus adjustments.
    var editKey: String {
        guard let adjust, !adjust.isNeutral else { return geo.key }
        return geo.key + "|" + adjust.key
    }
    /// Fixed per photo, so film grain never flickers between renders.
    var seed: Int { Adjust.seed(id) }

    /// Width / height after rotation and crop.
    var ratio: CGFloat {
        var a = CGFloat(max(w, 1)), b = CGFloat(max(h, 1))
        if geo.rot % 2 != 0 { swap(&a, &b) }
        let r = cropBox(a, b, geo.crop, geo.box)
        return min(max(r.width / max(r.height, 1), 0.3), 3.2)
    }
}

enum Look: String, Codable, CaseIterable, Identifiable {
    case none, white, black, film, sprocket, paper, info

    var id: String { rawValue }
    var label: String {
        switch self {
        case .none: return "原图"
        case .white: return "白边"
        case .black: return "黑边"
        case .film: return "窄黑边"
        case .sprocket: return "齿孔"
        case .paper: return "相纸"
        case .info: return "参数"
        }
    }
    var isFilm: Bool { self == .film || self == .sprocket || self == .paper }
}

enum Platform: String, Codable, CaseIterable, Identifiable {
    case xhs, dy, sph, mo, bili, x, wx

    var id: String { rawValue }
    var label: String {
        switch self {
        case .xhs: return "小红书"
        case .dy: return "抖音"
        case .sph: return "视频号"
        case .mo: return "朋友圈"
        case .bili: return "哔哩哔哩"
        case .x: return "X"
        case .wx: return "公众号"
        }
    }
    /// Most images one post can carry (视频号: none, it takes a video only).
    var limit: Int {
        switch self {
        case .xhs: return 18
        case .dy: return 35
        case .sph: return 0
        case .mo: return 9
        case .bili: return 9
        case .x: return 20
        case .wx: return 20
        }
    }
    var takesLive: Bool { self == .xhs || self == .mo }
    /// Where a 发布稿 of photos can go. 视频号 takes videos only.
    static let photo: [Platform] = [.xhs, .dy, .mo, .bili, .x, .wx]
    static let article: [Platform] = [.wx, .xhs, .x]
    static let usualArticle: [Platform] = [.wx, .xhs]
    /// The platforms a new 发布稿 has on: the ones from before. 哔哩哔哩, X and 公众号 are switched on by the person.
    static let usual: [Platform] = [.xhs, .dy, .sph, .mo]
    /// Where a 发布稿 of one video (`Draft.clip`) can go: 小红书, 抖音 and 视频号 through the 发布机; 朋友圈 on the phone,
    /// by hand (the Mac cannot reach WeChat: the caption is copied, the video is in the library already).
    static let video: [Platform] = [.xhs, .dy, .sph, .bili, .mo]
    /// The platforms a draft of this kind can go to.
    static func cases(clip: Bool) -> [Platform] { clip ? video : photo }
    /// The platforms draft `d` can go to.
    static func cases(for d: Draft) -> [Platform] { d.isArticle ? article : cases(clip: d.isVideo) }
}

struct Targets: Codable, Hashable {
    var xhs = true
    var dy = true
    var mo = false
    var bili: Bool?

    subscript(p: Platform) -> Bool {
        get {
            switch p {
            case .xhs: return xhs
            case .dy: return dy
            case .sph, .x, .wx: return false
            case .mo: return mo
            case .bili: return bili ?? false
            }
        }
        set {
            switch p {
            case .xhs: xhs = newValue
            case .dy: dy = newValue
            case .sph, .x, .wx: break
            case .mo: mo = newValue
            case .bili: bili = newValue ? true : nil
            }
        }
    }

    var on: [Platform] { Platform.allCases.filter { self[$0] } }
}

struct Caption: Codable, Hashable {
    var note = ""
    var title = ""
    var body = ""
    var tags: [String] = []

    var generatedBy: String?

    var isEmpty: Bool { title.isEmpty && body.isEmpty }
    /// The text a person pastes: title, body, then tags.
    var text: String {
        let t = tags.filter { !$0.isEmpty }.map { "#" + $0 }.joined(separator: " ")
        return [title, body, t].filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

/// Count the published text before optional topics. Only 小红书 turns articles into ordinary notes.
struct BodyCount {
    let platform: Platform
    let count: Int
    let limit: Int

    init?(platform: Platform, title: String, body: String, article: Bool) {
        guard !article || platform == .xhs else { return nil }
        self.platform = platform
        switch platform {
        case .x:
            // Match the title separator and weights used by x-publish.mjs.
            let text = [title, body].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }.joined(separator: "\n\n")
            count = text.unicodeScalars.reduce(0) { $0 + ($1.value > 0x10ff ? 2 : 1) }
            limit = 280
        case .xhs, .dy, .sph, .wx:
            count = body.unicodeScalars.count
            limit = 1000
        case .mo:
            count = body.unicodeScalars.count
            limit = 1500
        case .bili:
            // The relay's body field, for both video descriptions and dynamics.
            count = body.unicodeScalars.count
            limit = 2000
        }
    }

    var field: String { platform == .x ? "标题和正文" : "正文" }
    var warning: String? {
        guard count > limit else { return nil }
        return "\(platform.label)\(field)超出 \(count - limit) 字，请缩短到 \(limit) 字以内"
    }
}

extension Post {
    var bodyCount: BodyCount? {
        BodyCount(platform: platform, title: caption.title, body: caption.body, article: isArticle)
    }
}

enum PubState: String, Codable {
    case uploading, queued, scheduled, running, done, failed, ready
    case needsUser = "needs_user"

    var active: Bool { self == .uploading || self == .queued || self == .scheduled || self == .running }
}

struct PubPlatform: Codable, Hashable {
    var state: PubState
    var message: String?
    var url: String?
    /// While queued on a 发布机: how many jobs are done before this one (any device's; never which). Not kept once it starts.
    var ahead: Int?
    /// While a 发布机 is at it: what it is doing (正在接收稿件 37%, 试运行，只填写、不发布, 正在发布).
    var stage: String?
    var phase: String?
    var cancelling: Bool?
    var scan: Date?

    /// Pressed 发布 on the platform: nothing is taken back from here.
    var sent: Bool { phase != nil }

    /// Mac and iPad publishers use a successful terminal receipt for a rehearsal. Older
    /// iPads used needs_user for the same outcome; keep their saved receipts readable.
    var dryRunDone: Bool {
        guard state == .done || state == .needsUser, let message else { return false }
        return message.hasPrefix("试运行")
    }

    var published: Bool { state == .done && !dryRunDone }

    var takenBack: Bool { state == .failed && message?.hasPrefix("已撤回") == true }
}

/// One press of 发布: what was sent where, and how each platform went.
struct PubRecord: Codable, Hashable, Identifiable {
    var id: String
    var at = Date()
    var scheduled: Date?
    var platforms: [String: PubPlatform] = [:]
    var error: String?
    var publisher: String?
    /// The way the job went to its 发布机 (the same Wi-Fi network, the server, iCloud 同步): its progress is asked there, and
    /// every step says it. Missing in every save before.
    var way: Way?
    /// Published by this device itself (当场发), no 发布机: nobody else can tell how it went. Missing in every save before.
    var local: Bool?

    var active: Bool { error == nil && platforms.values.contains { $0.state.active } }
    func state(_ p: Platform) -> PubPlatform? { platforms[p.rawValue] }
    var published: [Platform] { Platform.allCases.filter { platforms[$0.rawValue]?.published == true } }
    var failed: Bool { error != nil || platforms.values.contains { $0.state == .failed || $0.state == .needsUser } }
}

extension Array where Element == PubRecord {
    func seen(_ p: Platform) -> [PubRecord] {
        Build.testing ? self : filter { $0.state(p)?.dryRunDone != true }
    }

    func shown(_ p: Platform) -> PubRecord? {
        guard let newest = first, !newest.active, newest.state(p)?.published != true,
              let out = dropFirst().first(where: { $0.state(p)?.published == true }) else { return first }
        return out
    }

    /// Presses after the one shown that came to nothing (`shown`): the 重发 taken back or failed while an earlier one stays
    /// 已发. Empty when the newest is the one shown.
    func hiddenAfterShown(_ p: Platform) -> [PubRecord] {
        guard let s = shown(p), let i = firstIndex(of: s) else { return [] }
        return Array(prefix(i))
    }
}

/// A themed set of photos with one look. What gets posted where lives in `Post`.
/// `targets`, `records` and `dyVideo` are from before posts existed: read once to move them into posts.
struct PCollection: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var ids: [String] = []
    var look: Look = .white
    var sign = false
    var stock = ""
    var caption = Caption()
    var targets = Targets()
    var records: [PubRecord] = []
    var created = Date()
    /// 抖音 gets a music video cut from these photos instead of an image post. Missing in older saves: images.
    var dyVideo: Bool?
    var style: FrameStyle?
    /// Older saves: watermark looks picked for single photos in this collection (moved onto its posts).
    var photoMarkLooks: [String: MarkLook]?

    var isDyVideo: Bool { dyVideo ?? false }
}

struct Suggestion: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var ids: [String]
}

/// The shape a post's images are cut to.
enum PostAspect: String, Codable, CaseIterable, Identifiable {
    case r3x4 = "3:4", r4x5 = "4:5", r1x1 = "1:1", r9x16 = "9:16", original = "original"

    var id: String { rawValue }
    var label: String { self == .original ? "原比例" : rawValue }

    /// Pixel size for a fixed shape; nil for 原比例, which follows each photo.
    var size: CGSize? {
        switch self {
        case .r3x4: return CGSize(width: 1080, height: 1440)
        case .r4x5: return CGSize(width: 1080, height: 1350)
        case .r1x1: return CGSize(width: 1080, height: 1080)
        case .r9x16: return CGSize(width: 1080, height: 1920)
        case .original: return nil
        }
    }

    func ratio(for photoRatio: CGFloat) -> CGFloat {
        size.map { $0.width / $0.height } ?? photoRatio
    }
}

struct Post: Codable, Identifiable, Hashable {
    var id = UUID()
    /// Nil for a draft made directly from the project.
    var cid: UUID?
    var platform: Platform
    var ids: [String]
    var aspect: PostAspect
    var caption: Caption
    /// 抖音 only: a music video cut from the photos instead of an image post.
    var video: Bool?
    /// Older saves only: a look of its own and a signature switch over the collection's (see `Post.frameStyle(_:)`).
    var look: Look?
    var sign: Bool?
    var style: FrameStyle?
    /// Older saves only: styles captured when photos entered a project's draft.
    var photoStyles: [String: FrameStyle]?
    /// Watermark colors picked for single photos of this post (样式 → 标识 → 仅这张). Missing in older saves.
    var photoMarkLooks: [String: MarkLook]?
    var photoMarkPlaces: [String: MarkPlacement]?
    var ownStyle: Bool?
    var photoShapes: [String: CanvasSpec.Kind]?
    var photoMarks: [String: PhotoMark]?
    var photoFrames: [String: FrameStyle]?
    /// Facts typed for single photos of this post (调整此张 → 边框 → 信息: another roll, another camera), only those
    /// that differ from the post's; the rest follow the post's. Apart from `photoFrames`, so a fact typed for a photo
    /// does not hold its frame, nor a frame its facts. Shared like them. Missing in older saves.
    var photoFacts: [String: ManualFields]?
    /// 小红书 only: send its Live Photos as Live, through the 小红书 app on the Xiaomi (LivePhoto). Missing in older saves.
    var live: Bool?
    var visibility: String?
    /// The account it goes out on (`DraftTarget.account`). Nil: the platform's default.
    var account: String?
    var suggestTopics: Bool?
    var clip: String?
    /// The video's own cover, a photo in the library (`Draft.cover`). Missing: the platform's default, the first frame.
    var cover: String?
    /// The music video's settings (`Draft.videoEdit`). Missing in older saves.
    var videoEdit: VideoEdit?
    /// The article this sends (`Draft.article`): no photo picks, style or 比例. Missing: photos or a video.
    var article: Article?
    var records: [PubRecord] = []
    var created = Date()
    /// The draft this is a platform of (`Draft.post(_:)`). Nil on posts read from older saves.
    var draftID: UUID?
    /// Whether its draft shares the project's look (`Draft.sharesLook`). Nil on posts read from older saves.
    var sharing: Bool?
    /// It went out (or is going out) and shows what went out (`DraftTarget.frozen`): nothing on it can be changed.
    var frozen: Bool?

    var isVideo: Bool { (video ?? false) && clip == nil }
    /// Sends one video from the library as it is.
    var isClip: Bool { clip != nil }
    var isArticle: Bool { article != nil }
    /// Its presses as shown (`[PubRecord].seen`): in the package people install, without the 试运行.
    var seen: [PubRecord] { records.seen(platform) }
    var last: PubRecord? { seen.first }
    /// The press its status shows (`[PubRecord].shown`): the newest, or an earlier one that went out when the newest came to
    /// nothing. Taking back and following a job go by `last`.
    var shown: PubRecord? { seen.shown(platform) }
    var state: PubPlatform? { shown?.state(platform) }
    /// Its last 发布 was a 试运行 that stopped before the Post button (`PubPlatform.dryRunDone`): nothing went out, so it
    /// can be changed and sent again, and it shows as done, not failed.
    var dryRunDone: Bool { Build.testing && !isActive && state?.dryRunDone == true }
    var takenBack: Bool { !isActive && state?.takenBack == true }
    var isDraft: Bool { seen.isEmpty }
    var isActive: Bool { last?.active ?? false }
    /// 发布 was pressed and it did not fail (or was not taken back): it went out, or is going out.
    var wentOut: Bool { !isDraft && !dryRunDone && !(shown?.failed ?? false) }
}

extension Project {
    static func countText(photos: Int, videos: Int) -> String {
        if videos == 0 { return "\(photos) 张" }
        if photos == 0 { return "\(videos) 个视频" }
        return "\(photos) 张 · \(videos) 个视频"
    }

    var mediaCounts: (photos: Int, videos: Int) {
        var videos = 0
        for it in items where it.isVideo { videos += 1 }
        return (items.count - videos, videos)
    }

    var countText: String {
        let counts = mediaCounts
        return Self.countText(photos: counts.photos, videos: counts.videos)
    }
}

/// Lazily built O(1) id -> index cache for `Project.items`, transparent to `Equatable`, `Hashable`, and `Codable`.
private final class ProjectItemIndex: Hashable, @unchecked Sendable {
    private let lock = NSLock()
    private var map: [String: Int]?

    func index(of id: String, in items: [PItem]) -> Int? {
        lock.lock()
        if map == nil {
            var m = Dictionary<String, Int>(minimumCapacity: items.count)
            for (i, it) in items.enumerated() where m[it.id] == nil { m[it.id] = i }
            map = m
        }
        let idx = map?[id]
        lock.unlock()
        if let idx, idx < items.count, items[idx].id == id { return idx }
        return items.firstIndex { $0.id == id }
    }

    static func == (lhs: ProjectItemIndex, rhs: ProjectItemIndex) -> Bool { true }
    func hash(into hasher: inout Hasher) {}
}

private enum ProjectDateFormats {
    static let lock = NSLock()
    static let full: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy.MM.dd"
        return f
    }()
    static let short: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM.dd"
        return f
    }()
}

struct Project: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var created = Date()
    var items: [PItem] = [] {
        didSet { itemIndex = ProjectItemIndex() }
    }
    var collections: [PCollection] = []
    var suggestions: [Suggestion] = []
    var drafts: [Draft] = []
    var inbox: Bool?
    /// Older saves: the posts, one per platform, read once to make `drafts` (`Store.init`). Never written.
    var legacyPosts: [Post]?
    /// Origin device for cross-device remote projects. Nil for local projects (never written to `projects.json`).
    var origin: RemoteOrigin?
    private var itemIndex = ProjectItemIndex()

    var isRemote: Bool { origin != nil }

    enum CodingKeys: String, CodingKey {
        case id, name, created, items, collections, suggestions, drafts, inbox, origin
        /// Older saves only.
        case posts
    }

    func item(_ id: String) -> PItem? {
        guard let i = itemIndex.index(of: id, in: items) else { return nil }
        return items[i]
    }
    func collection(_ id: UUID?) -> PCollection? { collections.first { $0.id == id } }
    func collections(containing id: String) -> [PCollection] { collections.filter { $0.ids.contains(id) } }

    /// Suggested groups minus photos that already sit in a collection.
    var openSuggestions: [Suggestion] {
        let used = Set(collections.flatMap(\.ids))
        return suggestions.compactMap { s in
            let ids = s.ids.filter { !used.contains($0) }
            return ids.count >= 2 ? Suggestion(id: s.id, name: s.name, ids: ids) : nil
        }
    }

    var rangeText: String {
        var minD: Date?, maxD: Date?
        for it in items {
            guard let d = it.date else { continue }
            if let cur = minD { if d < cur { minD = d } } else { minD = d }
            if let cur = maxD { if d > cur { maxD = d } } else { maxD = d }
        }
        guard let a = minD, let b = maxD else { return "" }
        ProjectDateFormats.lock.lock()
        defer { ProjectDateFormats.lock.unlock() }
        if Calendar.current.isDate(a, inSameDayAs: b) { return ProjectDateFormats.full.string(from: a) }
        let sameYear = Calendar.current.component(.year, from: a) == Calendar.current.component(.year, from: b)
        return ProjectDateFormats.full.string(from: a) + "—" + (sameYear ? ProjectDateFormats.short.string(from: b) : ProjectDateFormats.full.string(from: b))
    }
}

extension Project {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        created = try c.decodeIfPresent(Date.self, forKey: .created) ?? Date()
        items = try c.decodeIfPresent([PItem].self, forKey: .items) ?? []
        collections = try c.decodeIfPresent([PCollection].self, forKey: .collections) ?? []
        suggestions = try c.decodeIfPresent([Suggestion].self, forKey: .suggestions) ?? []
        drafts = try c.decodeIfPresent([Draft].self, forKey: .drafts) ?? []
        // A save from before drafts: its posts wait for `Store.init` to make drafts of them.
        if !c.contains(.drafts), let old = try c.decodeIfPresent([Post].self, forKey: .posts) { legacyPosts = old }
        inbox = try c.decodeIfPresent(Bool.self, forKey: .inbox)
        origin = try c.decodeIfPresent(RemoteOrigin.self, forKey: .origin)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(created, forKey: .created)
        try c.encode(items, forKey: .items)
        try c.encode(collections, forKey: .collections)
        try c.encode(suggestions, forKey: .suggestions)
        try c.encode(drafts, forKey: .drafts)
        // Each platform as a post too, for a version of the app from before drafts opening this file: it would
        // otherwise find no posts and save over the drafts. This version reads `drafts` when there are any.
        try c.encode(posts, forKey: .posts)
        try c.encodeIfPresent(inbox, forKey: .inbox)
        try c.encodeIfPresent(origin, forKey: .origin)
    }
}

enum PublishQuality: String, Codable, CaseIterable, Identifiable {
    case platform, original
    var id: String { rawValue }
    var label: String { self == .platform ? "适应平台" : "原图画质" }
}

enum VideoSend: String, Codable, CaseIterable, Identifiable {
    case original, p1080, p720

    var id: String { rawValue }
    var title: String {
        switch self {
        case .original: return "原画"
        case .p1080: return "1080p"
        case .p720: return "720p"
        }
    }
    /// Pixels on the short side it is brought down to; nil: left as it is.
    var short: Int? {
        switch self {
        case .original: return nil
        case .p1080: return 1080
        case .p720: return 720
        }
    }
}

enum OutputSize: String, Codable, CaseIterable, Identifiable {
    case native, large

    var id: String { rawValue }
    var size: CGSize { self == .large ? CGSize(width: 1440, height: 1920) : CGSize(width: 1080, height: 1440) }
    var label: String { self == .large ? "1440×1920" : "1080×1440" }
}

struct AppSettings: Codable, Equatable {
    var signature = SignatureSettings()
    /// Older saves only (see `quality`).
    var output = OutputSize.native
    var keepOutputs = false
    /// 设置 → 出图 → 发布. Missing in older saves: `quality` reads the old size.
    var publishQuality: PublishQuality?
    /// 我的模板: styles saved from the style editor, shown first. Missing in older saves.
    var savedStyles: [FrameStyle]?
    /// One-time changes already made to the saved projects (see `Store.init`). Missing in older saves.
    var done: [String]?
    var lastStyles: [String: FrameStyle]?
    var lastLook: FrameStyle?
    var savedMarks: [SavedMark]?
    var retiredMarks: [SavedMark]?
    var markByUse: [String: MarkSettings]?
    var videoResolution: VideoResolution?

    var videoQuality: VideoResolution { videoResolution ?? .p1080 }

    var videoSendQuality: VideoSend?

    var defaultAccounts: [String: String]?

    var sendQuality: VideoSend { videoSendQuality ?? .original }

    /// How published pictures are made: as picked, else 原图画质 for those who had picked 1440×1920.
    var quality: PublishQuality { publishQuality ?? (output == .large ? .original : .platform) }

    /// Cross-device projects: share this device's local projects with other devices in the same Space.
    /// Defaults to ON on Mac, OFF on iPhone/iPad (Step 5: mobile foreground sharing can be toggled on).
    var shareLocalProjects: Bool?
    var sharedProjects: [UUID]?
    /// Mac only: closing the last window keeps OneFlow alive in the menu bar to serve remote project requests.
    var keepInMenuBarOnClose: Bool?
    /// Cross-device projects: allow fetching large previews and originals over cellular data.
    var remoteAllowCellular: Bool?

    var sharesLocalProjects: Bool {
        #if targetEnvironment(macCatalyst)
        return shareLocalProjects ?? true
        #else
        return shareLocalProjects ?? false
        #endif
    }
    var keepsInMenuBarOnClose: Bool { keepInMenuBarOnClose ?? true }
    var allowsRemoteCellular: Bool { remoteAllowCellular ?? true }
}
