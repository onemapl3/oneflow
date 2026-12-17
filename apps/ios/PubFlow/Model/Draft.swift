import Foundation


/// A platform a 发布稿 goes to and what is its own there.
struct DraftTarget: Codable, Identifiable, Hashable {
    /// For drafts moved from before, the old post's id (the song a 抖音 video was cut to is kept under it).
    var id = UUID()
    var platform: Platform
    /// The photos it sends, in the draft's order (`Draft.ids`); no more than `platform.limit` go out.
    var picks: [String]
    /// 比例 on this platform; nil: 原比例.
    var canvas: CanvasSpec.Kind?
    /// 比例 picked for single photos on this platform (a long panorama kept at 原比例 in a 3:4 post).
    var photoShapes: [String: CanvasSpec.Kind]?
    /// Its own text (朋友圈 written apart). Nil: the draft's (`Draft.caption(for:)`).
    var caption: Caption?
    /// 抖音: a music video cut from the photos instead of images.
    var video: Bool?
    /// 小红书: its Live Photos go as Live.
    var live: Bool?
    var visibility: String?
    /// 小红书 and 抖音: 带平台推荐话题 (`Post.suggestTopics`); false only when unticked, nil (older drafts too) is ticked.
    var suggestTopics: Bool?
    var account: String?
    var records: [PubRecord] = []
    var created = Date()
    /// What went out: this platform's post as it was when 发布 was last pressed (`Store.freeze`), records aside. Shown
    /// instead of the draft while it is going out or went out (`frozen`).
    var sent: Post?

    /// Never pressed 发布 on this platform: in the package people install, a 试运行 is not a press (`[PubRecord].seen`).
    var isDraft: Bool { records.seen(platform).isEmpty }
    var last: PubRecord? { records.seen(platform).first }
    var isActive: Bool { last?.active ?? false }
    var frozen: Bool {
        let shown = records.seen(platform).shown(platform)
        let dryRun = shown.map { !$0.active && $0.state(platform)?.dryRunDone == true } ?? false
        return sent != nil && !isDraft && !(shown?.failed ?? false) && !dryRun
    }
}

struct Draft: Codable, Identifiable, Hashable {
    var id = UUID()
    /// Nil for a draft made straight from the project's photos.
    var cid: UUID?
    /// The photos, in posting order. A platform sends the ones it picked (`DraftTarget.picks`), in this order.
    var ids: [String]
    /// The caption every platform goes out with, unless it has its own.
    var caption: Caption
    /// The frame and the watermark (比例 is each platform's: `DraftTarget.canvas`). Nil: the photos as they are.
    var style: FrameStyle?
    /// A look of its own (创建副本 makes one): it does not share the project's look (`Project.putLook`).
    var ownStyle: Bool?
    /// What single photos set (调整此张), as on posts before: watermark parts, frames, facts, the older colors and
    /// positions.
    var photoMarks: [String: PhotoMark]?
    var photoFrames: [String: FrameStyle]?
    var photoFacts: [String: ManualFields]?
    var photoMarkLooks: [String: MarkLook]?
    var photoMarkPlaces: [String: MarkPlacement]?
    var place: String?
    var selectedPlace: String? {
        guard let name = place?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return name
    }

    func placeForPublishing(on platform: Platform) -> String? {
        platform == .xhs || platform == .mo ? selectedPlace : nil
    }

    var clip: String?
    /// The cover the video goes out with: a photo in the library, picked on the 发布稿 (上传封面). Nil: each platform's
    /// default, the video's first frame.
    var cover: String?
    var videoEdit: VideoEdit?
    var music: Bool?
    var bgm: DraftBGM?
    var article: Article?
    var targets: [DraftTarget]
    var created = Date()

    var isClip: Bool { clip != nil }
    var isArticle: Bool { article != nil }
    var isMusic: Bool { music == true && clip == nil }
    /// Goes out as a video on every platform (a video of the project, or a music video).
    var isVideo: Bool { isClip || isMusic }

    mutating func mirrorSlides() {
        guard isMusic, let slides = videoEdit?.slides else { return }
        var seen = Set<String>()
        ids = slides.map(\.photo).filter { seen.insert($0).inserted }
        for k in targets.indices where !targets[k].frozen { targets[k].picks = [] }
    }

    /// The article's photos as `ids` and its title and summary as the caption, for the lists (the 发布稿 board shows
    /// the caption's first line and the first photos). Its platforms pick none.
    mutating func mirrorArticle() {
        guard let a = article else { return }
        ids = a.photos
        caption.title = a.title
        caption.body = a.summaryNow
        for k in targets.indices where !targets[k].frozen { targets[k].picks = [] }
    }

    func target(_ id: UUID) -> DraftTarget? { targets.first { $0.id == id } }
    func target(on pl: Platform) -> DraftTarget? { targets.first { $0.platform == pl } }

    /// No platform has gone out yet.
    var isDraft: Bool { targets.allSatisfy(\.isDraft) }
    var isActive: Bool { targets.contains(where: \.isActive) }
    var sharesLook: Bool { isDraft && !(ownStyle ?? false) && clip == nil && !isMusic }
    var styleNow: FrameStyle { style ?? .preset(.none) }

    /// The photos target `t` sends, in the draft's order, no more than its platform takes.
    func shown(_ t: DraftTarget) -> [String] {
        let picked = Set(t.picks)
        return Array(ids.filter { picked.contains($0) }.prefix(t.platform.limit))
    }

    /// The text `t` goes out with: its own, else the draft's (朋友圈: the title and the body together, no topics).
    func caption(for t: DraftTarget) -> Caption {
        if let own = t.caption {
            var c = own
            c.note = caption.note
            return c
        }
        return Store.caption(caption, for: t.platform)
    }

    /// The draft as platform `t`'s post: what the screens, the style editor and 发布 work on. Its id is the target's.
    /// A platform that went out shows what went out.
    func post(_ t: DraftTarget) -> Post {
        if t.frozen, var s = t.sent {
            s.id = t.id
            s.draftID = id
            s.sharing = false
            s.frozen = true
            s.records = t.records
            return s
        }
        // A music video sends the video's photos as one video, on any platform (no 9-photo limit on 朋友圈).
        var p = Post(cid: cid, platform: t.platform, ids: isMusic || isArticle ? ids : shown(t), aspect: .original, caption: caption(for: t))
        p.id = t.id
        p.draftID = id
        p.sharing = sharesLook
        p.style = Self.style(style, canvas: t.canvas)
        p.ownStyle = ownStyle
        p.photoMarks = photoMarks
        p.photoFrames = photoFrames
        p.photoFacts = photoFacts
        p.photoMarkLooks = photoMarkLooks
        p.photoMarkPlaces = photoMarkPlaces
        p.photoShapes = t.photoShapes
        p.video = isMusic ? true : (t.platform == .dy && clip == nil ? t.video : nil)
        p.live = t.platform.takesLive && clip == nil && !isMusic ? t.live : nil
        p.visibility = t.platform == .mo || t.platform == .xhs ? t.visibility : nil
        p.suggestTopics = t.platform == .xhs || t.platform == .dy ? t.suggestTopics : nil
        p.account = t.account
        p.clip = clip
        p.article = article
        if let a = article, t.platform == .xhs {
            p.caption = Caption(note: caption.note, title: a.title, body: a.words)
        }
        p.cover = isVideo ? cover : nil
        p.videoEdit = clip == nil ? videoEdit : nil
        p.records = t.records
        p.created = t.created
        return p
    }

    /// The look with a platform's 比例 on it.
    static func style(_ look: FrameStyle?, canvas: CanvasSpec.Kind?) -> FrameStyle? {
        var s = look ?? .preset(.none)
        s.canvas = canvas == .original ? nil : canvas
        return s.addsSomething || !s.manual.isBlank ? s : nil
    }

    /// The look without 比例 (kept per platform).
    static func look(_ style: FrameStyle?) -> FrameStyle? {
        guard var s = style else { return nil }
        s.canvas = nil
        return s.addsSomething || !s.manual.isBlank ? s : nil
    }

    /// Puts back what was changed on `post`, platform `tid`'s view of this draft (`post(_:)`, which gave `old`): the
    /// photos it sends and their order, the text, the look and this platform's 比例, what single photos set, and what
    /// is this platform's own. Only what changed is written. A platform that went out takes only its records.
    mutating func take(_ post: Post, from old: Post, target tid: UUID) {
        guard let k = targets.firstIndex(where: { $0.id == tid }) else { return }
        if targets[k].frozen {
            if post.records != old.records { targets[k].records = post.records }
            if post.account != old.account { targets[k].account = post.account }
            return
        }
        if post.ids != old.ids { arrange(post.ids, for: tid) }
        if post.caption != old.caption { setCaption(post.caption, for: tid, was: old.caption) }
        if post.style != old.style {
            style = Self.look(post.style)
            targets[k].canvas = post.style?.canvas
        }
        if post.ownStyle != old.ownStyle { ownStyle = post.ownStyle }
        if post.cid != old.cid { cid = post.cid }
        if post.photoMarks != old.photoMarks { photoMarks = post.photoMarks }
        if post.photoFrames != old.photoFrames { photoFrames = post.photoFrames }
        if post.photoFacts != old.photoFacts { photoFacts = post.photoFacts }
        if post.photoMarkLooks != old.photoMarkLooks { photoMarkLooks = post.photoMarkLooks }
        if post.photoMarkPlaces != old.photoMarkPlaces { photoMarkPlaces = post.photoMarkPlaces }
        if post.photoShapes != old.photoShapes { targets[k].photoShapes = post.photoShapes }
        if post.video != old.video, !isMusic { targets[k].video = post.video }
        if post.live != old.live { targets[k].live = post.live }
        if post.visibility != old.visibility { targets[k].visibility = post.visibility }
        if post.suggestTopics != old.suggestTopics { targets[k].suggestTopics = post.suggestTopics }
        if post.account != old.account { targets[k].account = post.account }
        if post.cover != old.cover, isVideo { cover = post.cover }
        if post.article != old.article, isArticle { article = post.article; mirrorArticle() }
        if post.videoEdit != old.videoEdit, clip == nil {
            videoEdit = post.videoEdit
            mirrorSlides()
        }
        if post.records != old.records { targets[k].records = post.records }
    }

    mutating func arrange(_ list: [String], for tid: UUID) {
        guard let k = targets.firstIndex(where: { $0.id == tid }) else { return }
        var seen = Set<String>()
        let list = list.filter { seen.insert($0).inserted }
        var once = Set<String>()
        let current = ids.filter { once.insert($0).inserted }
        let picked = Set(list)
        let had = Set(current)
        var next = list.filter { had.contains($0) }.makeIterator()
        var order = current.map { picked.contains($0) ? (next.next() ?? $0) : $0 }
        for (i, id) in list.enumerated() where !had.contains(id) {
            let at = i == 0 ? (order.firstIndex { picked.contains($0) } ?? 0)
                : (order.firstIndex(of: list[i - 1]).map { $0 + 1 } ?? order.count)
            order.insert(id, at: at)
        }
        ids = order
        targets[k].picks = order.filter { picked.contains($0) }
    }

    /// 设为首图: photo `id` first in the draft, so every platform sending it opens on it (one that went out keeps what
    /// went out).
    mutating func makeCover(_ id: String) {
        guard ids.contains(id) else { return }
        ids.removeAll { $0 == id }
        ids.insert(id, at: 0)
        for k in targets.indices where targets[k].picks.contains(id) {
            targets[k].picks.removeAll { $0 == id }
            targets[k].picks.insert(id, at: 0)
        }
    }

    /// 此平台不发: platform `tid` leaves photo `id` out; the draft and the other platforms keep it.
    mutating func leaveOut(_ id: String, on tid: UUID) {
        guard let k = targets.firstIndex(where: { $0.id == tid }), !targets[k].frozen else { return }
        targets[k].picks.removeAll { $0 == id }
    }

    mutating func setCaption(_ c: Caption, for tid: UUID, was: Caption) {
        guard let k = targets.firstIndex(where: { $0.id == tid }) else { return }
        caption.note = c.note
        guard c.title != was.title || c.body != was.body || c.tags != was.tags else { return }
        let pl = targets[k].platform
        if targets[k].caption != nil || pl == .mo {
            let follows = Store.caption(caption, for: pl)
            let same = c.title == follows.title && c.body == follows.body && c.tags == follows.tags
            targets[k].caption = same ? nil : Caption(title: c.title, body: c.body, tags: c.tags, generatedBy: c.generatedBy)
            return
        }
        caption.title = c.title
        caption.body = c.body
        caption.tags = c.tags
        caption.generatedBy = c.generatedBy
    }
}

// MARK: - drafts from posts

enum DraftMigration {
    struct Result {
        var drafts: [Draft]
        /// The posts put together, a group per draft made from more than one.
        var merged: [[UUID]]
    }

    static func drafts(from posts: [Post]) -> Result {
        var out: [Draft] = []
        var merged: [[UUID]] = []
        var used = Set<UUID>()
        for post in posts where !used.contains(post.id) {
            var group = mates(of: post, in: posts)
            if group.contains(where: { used.contains($0.id) }) { group = [post] }
            used.formUnion(group.map(\.id))
            if group.count > 1, let d = together(group) {
                out.append(d)
                merged.append(group.map(\.id))
            } else {
                for p in group { out.append(alone(p)) }
            }
        }
        return Result(drafts: out, merged: merged)
    }

    /// `post` and the drafts it was made with, among `posts` (all of them); itself alone when it does not qualify or the
    /// group is not certain.
    static func mates(of post: Post, in posts: [Post]) -> [Post] {
        func fits(_ p: Post) -> Bool { p.isDraft && !(p.ownStyle ?? false) }
        func near(_ p: Post) -> [Post] {
            posts.filter { $0.id != p.id && fits($0) && $0.cid == p.cid && abs($0.created.timeIntervalSince(p.created)) <= 5 }
        }
        guard fits(post) else { return [post] }
        let group = [post] + near(post)
        guard group.count > 1 else { return [post] }
        // One per platform, all within 5 seconds of each other, and no other draft within 5 seconds of any of them: else
        // it is not certain which go together.
        let ids = Set(group.map(\.id))
        guard ids.count == group.count, Set(group.map(\.platform)).count == group.count,
              let first = group.map(\.created).min(), let last = group.map(\.created).max(),
              last.timeIntervalSince(first) <= 5,
              group.allSatisfy({ m in Set(near(m).map(\.id)).union([m.id]) == ids }) else { return [post] }
        return group
    }

    /// One draft from posts made together, or nil when they do not all come back exactly as they were.
    static func together(_ group: [Post]) -> Draft? {
        // The same look and typed facts, 比例 aside; the same note or none.
        guard let head = group.first, group.allSatisfy({ sameLook($0, head) }) else { return nil }
        let notes = Set(group.map(\.caption.note).filter { !$0.isEmpty })
        guard notes.count <= 1 else { return nil }
        // No photo twice in one of them.
        guard group.allSatisfy({ Set($0.ids).count == $0.ids.count }) else { return nil }
        // One order holding every one's order: the longest's, each other photo put next to its neighbour.
        let main = group.filter { $0.platform != .mo }.max { $0.ids.count < $1.ids.count } ?? group[0]
        var order = main.ids
        for p in group where p.id != main.id {
            for (i, id) in p.ids.enumerated() where !order.contains(id) {
                if i > 0, let at = order.firstIndex(of: p.ids[i - 1]) {
                    order.insert(id, at: at + 1)
                } else if let after = p.ids[(i + 1)...].first(where: { order.contains($0) }), let at = order.firstIndex(of: after) {
                    order.insert(id, at: at)
                } else {
                    order.append(id)
                }
            }
        }
        var settings = PhotoSettings(main).only([])
        var shows = Set<String>()
        for p in group {
            let mine = PhotoSettings(p)
            guard agree(settings, shows, mine, Set(p.ids)) else { return nil }
            settings = PhotoSettings.merged(settings, mine) { _ in true }
            shows.formUnion(p.ids)
        }
        let first = group.first { $0.platform == .xhs } ?? group.first { $0.platform == .dy } ?? main
        var shared = first.caption
        shared.note = notes.first ?? ""
        var d = Draft(cid: main.cid, ids: order, caption: shared, style: Draft.look(first.style), ownStyle: nil, targets: [])
        settings.put(on: &d)
        d.created = group.map(\.created).min() ?? main.created
        for p in group.sorted(by: { Platform.allCases.firstIndex(of: $0.platform)! < Platform.allCases.firstIndex(of: $1.platform)! }) {
            var t = target(p)
            if !follows(p.caption, d.caption, p.platform) { t.caption = Caption(title: p.caption.title, body: p.caption.body, tags: p.caption.tags) }
            d.targets.append(t)
        }
        // Every one back exactly as it was, or none of them together.
        for p in group {
            guard let t = d.target(p.id), check(p, d.post(t)).isEmpty else { return nil }
        }
        return d
    }

    /// A draft of one platform, exactly as the post was: its own text when the draft's would show it otherwise; a sent
    /// one showing what it went out with.
    static func alone(_ p: Post) -> Draft {
        var d = Draft(cid: p.cid, ids: p.ids, caption: p.caption, style: Draft.look(p.style), ownStyle: p.ownStyle, targets: [])
        PhotoSettings(p).put(on: &d)
        d.created = p.created
        var t = target(p)
        if !follows(p.caption, p.caption, p.platform) { t.caption = Caption(title: p.caption.title, body: p.caption.body, tags: p.caption.tags) }
        if !p.isDraft {
            var sent = p
            sent.records = []
            t.sent = sent
        }
        d.targets.append(t)
        return d
    }

    static func target(_ p: Post) -> DraftTarget {
        var t = DraftTarget(id: p.id, platform: p.platform, picks: p.ids)
        t.canvas = p.shape == .original ? nil : p.shape
        t.photoShapes = p.photoShapes
        t.video = p.platform == .dy ? p.video : nil
        t.live = p.platform.takesLive ? p.live : nil
        t.visibility = p.platform == .mo || p.platform == .xhs ? p.visibility : nil
        t.suggestTopics = p.platform == .xhs || p.platform == .dy ? p.suggestTopics : nil
        t.records = p.records
        t.created = p.created
        return t
    }

    /// Whether `caption` is what the draft's caption `shared` shows on `pl` (its title, text and topics).
    static func follows(_ caption: Caption, _ shared: Caption, _ pl: Platform) -> Bool {
        let shows = Store.caption(shared, for: pl)
        return caption.title == shows.title && caption.body == shows.body && caption.tags == shows.tags
    }

    /// The same look and typed facts, 比例, name and identity aside.
    static func sameLook(_ a: Post, _ b: Post) -> Bool {
        var x = a.styleNow, y = b.styleNow
        x.canvas = nil
        y.canvas = nil
        x.name = nil
        y.name = nil
        x.id = y.id
        return x == y
    }

    /// Whether `a` (of posts showing `aShows`) and `b` (showing `bShows`) can be one set of single-photo settings without
    /// changing a photo either shows or losing what either sets: where both set a photo, the same; where only one does,
    /// the other does not show it (it would take it).
    static func agree(_ a: PhotoSettings, _ aShows: Set<String>, _ b: PhotoSettings, _ bShows: Set<String>) -> Bool {
        for id in a.photos.union(b.photos) {
            let x = a.entry(id), y = b.entry(id)
            if x == y || (x == nil && !aShows.contains(id)) || (y == nil && !bShows.contains(id)) { continue }
            return false
        }
        return true
    }

    /// What differs between a post and the same platform read back from its draft, as words (empty: nothing). What it
    /// sends and how each photo is drawn count; a note the post did not have, and the draft and sharing it now knows,
    /// do not.
    static func check(_ was: Post, _ back: Post) -> [String] {
        var out: [String] = []
        if back.platform != was.platform { out.append("平台") }
        if back.ids != Array(was.ids.prefix(was.platform.limit)) { out.append("照片") }
        if back.caption.title != was.caption.title || back.caption.body != was.caption.body || back.caption.tags != was.caption.tags {
            out.append("文案")
        }
        if !was.caption.note.isEmpty && back.caption.note != was.caption.note { out.append("写作要点") }
        if back.styleNow != was.styleNow { out.append("样式") }
        for id in back.ids where back.frameStyle(for: id) != was.frameStyle(for: id) || back.shape(of: id) != was.shape(of: id) {
            out.append("第 \((back.ids.firstIndex(of: id) ?? 0) + 1) 张的样子")
        }
        if back.isVideo != was.isVideo { out.append("视频") }
        if (back.live != false) != (was.live != false) { out.append("实况") }
        if back.visibility != was.visibility { out.append("谁可以看") }
        if (back.suggestTopics ?? true) != (was.suggestTopics ?? true) { out.append("带平台推荐话题") }
        if back.records != was.records { out.append("发布记录") }
        if (back.ownStyle ?? false) != (was.ownStyle ?? false) { out.append("单独样式") }
        let a = PhotoSettings(was), b = PhotoSettings(back)
        if a.photos.contains(where: { a.entry($0) != b.entry($0) })
            || !(was.photoShapes ?? [:]).allSatisfy({ back.photoShapes?[$0.key] == $0.value }) {
            out.append("单张设置")
        }
        if was.look != nil || was.sign != nil || was.photoStyles != nil { out.append("旧样式") }
        return out
    }
}

// MARK: - the project's posts

extension Project {
    /// Every platform of every draft as a post (`Draft.post(_:)`), the drafts in order.
    var posts: [Post] { drafts.flatMap { d in d.targets.map { d.post($0) } } }

    /// Platform `id`'s post (a target's id).
    func post(_ id: UUID) -> Post? {
        for d in drafts { if let t = d.target(id) { return d.post(t) } }
        return nil
    }

    func posts(of cid: UUID?) -> [Post] { drafts.filter { $0.cid == cid }.flatMap { d in d.targets.map { d.post($0) } } }

    func draft(_ id: UUID) -> Draft? { drafts.first { $0.id == id } }

    /// The draft platform `id` belongs to (a target's id), or the draft itself (a draft's id).
    func draft(of id: UUID) -> Draft? { drafts.first { $0.id == id || $0.target(id) != nil } }

    func draftIndex(of id: UUID) -> Int? { drafts.firstIndex { $0.id == id || $0.target(id) != nil } }

    func drafts(of cid: UUID?) -> [Draft] { drafts.filter { $0.cid == cid } }
}

struct DraftBGM: Codable, Hashable {
    var search: String?
    var recommend: Bool?
    /// A song file in the app's music folder (`MusicStore`); nil: no song of one's own.
    var song: String?
    var songID: String?
    var start: Double?
    /// 小红书 as photos without music rather than as a music video (set on the publish sheet).
    var xhsPhotos: Bool?
    var dyPhotos: Bool?
    var album: Bool?
    var end: Double?
    /// The shortest part of a song a 音乐图集 takes.
    static let albumMinimum = 5.0

    /// The platforms the song goes to, each as a music video.
    static let videoPlatforms: [Platform] = [.xhs, .dy]
    static let albumPlatforms: [Platform] = [.xhs]

    /// `pl` goes as a 音乐图集.
    func asAlbum(_ pl: Platform) -> Bool { song != nil && album == true && Self.albumPlatforms.contains(pl) }

    var douyin: [String: Any]? {
        guard song == nil else { return nil }
        if recommend == true { return ["recommend": true] }
        if let s = search?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return ["name": String(s.prefix(60))] }
        return nil
    }

    /// `pl` gets a music video of the photos with the song.
    func asVideo(_ pl: Platform) -> Bool {
        guard song != nil, !asAlbum(pl) else { return false }
        switch pl {
        case .xhs: return xhsPhotos != true
        case .dy: return dyPhotos != true
        default: return false
        }
    }

    /// 小红书 goes as a music video.
    var xhsVideo: Bool { asVideo(.xhs) }

    /// Switched off for `pl` on the publish sheet: photos without music.
    func photosOnly(_ pl: Platform) -> Bool {
        switch pl {
        case .xhs: return xhsPhotos == true
        case .dy: return dyPhotos == true
        default: return false
        }
    }

    mutating func setPhotosOnly(_ on: Bool, _ pl: Platform) {
        if pl == .dy { dyPhotos = on ? true : nil } else { xhsPhotos = on ? true : nil }
    }

    var songTitle: String? { song.map { MusicStore.shown(($0 as NSString).deletingPathExtension) } }

    func edit(for post: Post, in project: Project) -> VideoEdit {
        var e = VideoEdit.fresh(song: song)
        if let songID { e.songID = songID }
        if song != nil, let start { e.songStart = start }
        let photos = Array(post.ids.filter { project.item($0).map { !$0.isVideo } ?? false }.prefix(40))
        e.slides = photos.map { VideoSlide(photo: $0) }
        e.aspect = VideoAspect.forPhotos(photos.compactMap { project.item($0).map { Double($0.ratio) } })
        return e
    }

    /// A 音乐图集's part of the song, seconds, held within a song `length` long (nil: not read yet).
    func albumRange(length: Double?) -> (start: Double, end: Double?) {
        let s = max(0, start ?? 0)
        guard let length, length > 0 else { return (s, end) }
        let from = min(s, max(0, length - Self.albumMinimum))
        let to = end.map { min(max($0, from + min(Self.albumMinimum, length)), length) } ?? length
        return (from, to)
    }

    /// A 音乐图集's part as said on the 发布稿 and the publish sheet: 「0:12–1:24」, 「整首」 (all of it), 「0:12 起到结尾」
    /// while the song's length is not known.
    func albumPart(length: Double?) -> String {
        let r = albumRange(length: length)
        guard let to = r.end else { return r.start < 0.5 ? "整首" : "\(VideoClock.minute(r.start)) 起到结尾" }
        if r.start < 0.5, let length, to > length - 0.5 { return "整首" }
        return "\(VideoClock.minute(r.start))–\(VideoClock.minute(to))"
    }

    /// The part of the song used, as the 发布稿 shows it: 「0:12–0:22」 (held to the song's end once it has been read).
    @MainActor
    func part(for post: Post, in project: Project) -> String? {
        guard song != nil else { return nil }
        let e = edit(for: post, in: project)
        let beat = e.songURL.flatMap { BeatCache.cached($0) }
        let tl = VideoTimeline.make(ids: [], edit: e, beat: beat)
        // 音乐图集: from its start to its end as picked, however many photos.
        if asAlbum(post.platform) { return albumPart(length: beat?.duration) }
        return "\(VideoClock.minute(tl.songStart))–\(VideoClock.minute(tl.songStart + tl.total))"
    }
}
