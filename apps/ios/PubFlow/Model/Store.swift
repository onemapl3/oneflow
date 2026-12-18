import Foundation
import Photos
import SwiftUI

/// All projects, saved as one JSON file in Application Support. Photos stay in the system library.
@MainActor
final class Store: ObservableObject {
    @Published private(set) var projects: [Project] = [] {
        didSet {
            rebuildActiveJobs()
        }
    }
    /// Cross-device projects synced from other devices in the user's Space.
    /// Persisted ONLY under `Application Support/PubFlow/RemoteProjects/` — NEVER written to `projects.json`.
    @Published private(set) var remoteProjects: [Project] = [] {
        didSet {
            rebuildActiveJobs()
            RemoteMediaRegistry.shared.update(remoteProjects: remoteProjects)
        }
    }
    private func rebuildActiveJobs() {
        cachedActiveRecords = nil
        // Handed to the 发布机 (not still going up, not set for later): those are the ones it can be working on.
        MyJobs.byPublisher = activeRecords.filter { $0.record.platforms.values.contains { $0.state == .queued || $0.state == .running } }
            .reduce(into: [:]) { $0[$1.record.publisher ?? MyJobs.legacy, default: []].insert($1.record.id) }
    }
    /// Callbacks hooked by `SpaceOriginService` and `SpaceSync` without creating circular singletons in unit tests.
    var onLocalProjectChanged: ((UUID) -> Void)?
    var onLocalProjectDeleted: ((UUID) -> Void)?
    var onRemoteProjectMutated: ((Project, Project) -> Void)?
    var canMutateRemote: ((Project) -> Bool)?
    /// 我的水印 changed here (added, renamed, deleted, or taken from the Space): `MarkSync` sends it soon.
    var onSavedMarksChanged: (() -> Void)?
    private var cachedActiveRecords: [(pid: UUID, post: UUID, record: PubRecord)]?
    @Published var settings = AppSettings() {
        didSet {
            if settings.defaultAccounts != oldValue.defaultAccounts { Machine.defaultAccounts = settings.defaultAccounts }
            writeSettings()
            if settings.savedMarks != oldValue.savedMarks { onSavedMarksChanged?() }
            if settings.shareLocalProjects != oldValue.shareLocalProjects || settings.sharedProjects != oldValue.sharedProjects {
                SpaceOriginService.shared.refreshRunningState()
            }
            #if targetEnvironment(macCatalyst)
            if settings.keepInMenuBarOnClose != oldValue.keepInMenuBarOnClose {
                MacMenuBar.shared.updateStatus()
            }
            #endif
        }
    }

    private let dir: URL
    private var saveTask: Task<Void, Never>?
    @Published private(set) var blocked: SaveBlock?
    var saveBlocked: Bool { blocked != nil }

    enum SaveBlock: Equatable {
        /// projects.json or settings.json is there and could not be read.
        case unreadable
        /// The one-time change to 发布稿 could not be checked, or the file as it was could not be kept aside first.
        case upgrade
    }

    convenience init() {
        var name = "PubFlow"
        #if DEBUG
        // `-pfScratchStore`: a demo run on a device that has real data (the iPad 发布机) keeps its own projects, apart.
        if ProcessInfo.processInfo.arguments.contains("-pfScratchStore") {
            if let directory = ProcessInfo.processInfo.environment["PUBFLOW_SCRATCH_DIR"] {
                self.init(dir: URL(fileURLWithPath: directory, isDirectory: true))
                return
            }
            name = "PubFlowScratch"
        }
        #endif
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(name, isDirectory: true)
        self.init(dir: base)
        #if DEBUG
        // UI tests: the app as it is when nothing can be saved.
        if ProcessInfo.processInfo.arguments.contains("-pfSaveBlocked") { blocked = .upgrade }
        #endif
    }

    /// The projects and settings saved in `dir`, with the one-time changes made since (`now` names the copy kept aside).
    init(dir base: URL, now: Date = Date()) {
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        dir = base
        let dec = JSONDecoder()
        var block: SaveBlock?
        var original: Data?
        var list: [Project] = []
        switch Store.read(base.appendingPathComponent("projects.json")) {
        case .missing:
            break
        case .failed:
            block = .unreadable
        case .data(let d):
            original = d
            if let l = try? dec.decode([Project].self, from: d) {
                list = l.map(Store.migrated)
            } else {
                block = .unreadable
                try? d.write(to: base.appendingPathComponent("projects-unreadable-\(Store.stamp(now)).json"))
            }
        }
        var s = AppSettings()
        switch Store.read(base.appendingPathComponent("settings.json")) {
        case .missing:
            break
        case .failed:
            block = .unreadable
        case .data(let d):
            if let v = try? dec.decode(AppSettings.self, from: d) { s = v } else { block = .unreadable }
        }
        let loaded = s
        var done = s.done ?? []
        var pending: [String] = []
        var changed = false
        var checked = true
        if block == nil {
            if !done.contains(Store.stylesOnPostsKey) {
                let before = list
                list = list.map { Store.stylesOnPosts($0, settings: &s) }
                if s.lastStyles == nil { s.lastStyles = Store.lastStyles(list) }
                if list != before {
                    changed = true
                    pending.append(Store.stylesOnPostsKey)
                } else {
                    done.append(Store.stylesOnPostsKey)
                }
            }
            if list.contains(where: { $0.legacyPosts != nil }) {
                let places = Store.readPlaces(base.appendingPathComponent(Store.placesFile))
                list = list.map { p in
                    let (made, ok) = Store.withDrafts(p, places: places)
                    if !ok { checked = false }
                    return made
                }
                changed = true
            }
            if !done.contains(Store.marksApartKey) {
                Store.marksApart(&s)
                done.append(Store.marksApartKey)
            }
            if !done.contains(Store.marksOwnSourceKey) {
                Store.marksOwnSource(&s)
                done.append(Store.marksOwnSourceKey)
            }
            if !done.contains(Store.marksKindsKey) {
                Store.marksKinds(&s)
                done.append(Store.marksKindsKey)
            }
            if !done.contains(Store.marksBackKey) {
                Store.marksBack(&s, kitPictures: MarkKits.installed().flatMap { MarkKits.pictureMarks($0) })
                done.append(Store.marksBackKey)
            }
        }
        if block == nil, s.sharedProjects == nil {
            s.sharedProjects = s.sharesLocalProjects ? list.filter { $0.inbox != true }.map(\.id) : []
        }
        if block == nil {
            let kept = Store.readVideoEdits(base.appendingPathComponent(Store.videoEditsFile))
            if !kept.isEmpty { list = list.map { Store.withVideoEdits($0, kept) } }
            let music = Store.readMusic(base.appendingPathComponent(Store.musicFile))
            if !music.isEmpty { list = list.map { Store.withMusic($0, music) } }
            list = list.map { p in
                let (made, moved) = Store.musicDrafts(p)
                guard moved else { return p }
                guard Store.targetsKept(p, made) else {
                    checked = false
                    return p
                }
                changed = true
                return made
            }
        }
        projects = list
        if block == nil, changed {
            if checked, let original, Store.keepAside(original, as: "projects-before-drafts-\(Store.stamp(now)).json", in: base),
               Store.write(list, to: base) {
                done += pending
            } else {
                block = .upgrade
            }
        }
        if !done.isEmpty { s.done = done }
        // Set before the settings, so nothing is written when nothing may be.
        blocked = block
        settings = s
        Machine.defaultAccounts = s.defaultAccounts
        if s != loaded { writeSettings() }
        remoteProjects = Store.readRemoteProjects(from: base)
        RemoteMediaRegistry.shared.update(remoteProjects: remoteProjects)
    }

    nonisolated static let stylesOnPostsKey = "styles-on-posts-1122"
    nonisolated static let marksApartKey = "marks-apart-1126"
    nonisolated static let marksOwnSourceKey = "marks-own-source-1126"
    nonisolated static let marksKindsKey = "marks-kinds-1206"
    nonisolated static let marksBackKey = "marks-back-1208"
    nonisolated static let signatureKey = "signature-default-1218"

    /// Once, the first time a build from 95 opens: the signature a device had by
    /// default. Builds before saved their default name with the settings, and drew it for an empty one too.
    /// A device already in use (`inUse`: `Welcome.inUse`) goes on drawing it, so nothing it sends changes; one that is not
    /// (just installed, or installed and never used) has no name, as a new install does. A name of one's own stays.
    func settleSignature(inUse: Bool) {
        guard !saveBlocked, !(settings.done ?? []).contains(Store.signatureKey) else { return }
        var s = settings
        let typed = s.signature.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if inUse, typed.isEmpty {
            s.signature.text = SignatureSettings.earlierName
        } else if !inUse, typed == SignatureSettings.earlierName {
            s.signature.text = ""
        }
        s.done = (s.done ?? []) + [Store.signatureKey]
        settings = s
    }

    nonisolated static func withDrafts(_ project: Project, places: [KeptPlace] = []) -> (Project, Bool) {
        guard let old = project.legacyPosts else { return (project, true) }
        var p = project
        p.legacyPosts = nil
        p.drafts = DraftMigration.drafts(from: old).drafts
        if !allBack(old, p) {
            p.drafts = old.map(DraftMigration.alone)
            guard allBack(old, p) else { return (p, false) }
        }
        p.drafts = placed(p.drafts, places)
        return (p, true)
    }

    nonisolated static func allBack(_ old: [Post], _ p: Project) -> Bool {
        old.allSatisfy { post in p.post(post.id).map { DraftMigration.check(post, $0).isEmpty } ?? false }
    }

    /// A 发布稿's 地点, with its platforms (`DraftTarget.id`, the post ids an older version saves), kept beside
    /// projects.json: a post has no 地点.
    struct KeptPlace: Codable, Hashable, Sendable {
        var place: String
        var targets: [UUID]
        /// Its 小红书, the platform that takes the 地点.
        var xhs: UUID?
    }

    nonisolated static let placesFile = "places-beside-projects.json"

    nonisolated static func keptPlaces(_ projects: [Project]) -> [KeptPlace] {
        projects.flatMap { p in
            p.drafts.compactMap { d in
                d.place.map { KeptPlace(place: $0, targets: d.targets.map(\.id), xhs: d.target(on: .xhs)?.id) }
            }
        }
    }

    nonisolated static func readPlaces(_ url: URL) -> [KeptPlace] {
        guard case .data(let d) = read(url), let v = try? JSONDecoder().decode([KeptPlace].self, from: d) else { return [] }
        return v
    }

    struct KeptVideoEdit: Codable, Hashable, Sendable {
        var edit: VideoEdit
        var targets: [UUID]
        var sent: Bool
        var job: String?
    }

    nonisolated static let videoEditsFile = "video-edits-beside-projects.json"

    nonisolated static func keptVideoEdits(_ projects: [Project]) -> [KeptVideoEdit] {
        projects.flatMap { p in
            p.drafts.flatMap { d -> [KeptVideoEdit] in
                var out: [KeptVideoEdit] = []
                if let e = d.videoEdit { out.append(KeptVideoEdit(edit: e, targets: d.targets.map(\.id), sent: false)) }
                for t in d.targets {
                    if let e = t.sent?.videoEdit { out.append(KeptVideoEdit(edit: e, targets: [t.id], sent: true, job: t.last?.id)) }
                }
                return out
            }
        }
    }

    nonisolated static func readVideoEdits(_ url: URL) -> [KeptVideoEdit] {
        guard case .data(let d) = read(url), let v = try? JSONDecoder().decode([KeptVideoEdit].self, from: d) else { return [] }
        return v
    }

    /// The settings kept beside the file put back where they are missing: on a 发布稿 of photos without any, those kept
    /// for one of its platforms; on what a platform went out with, those kept for it and that same publish. Settings
    /// there are never replaced.
    nonisolated static func withVideoEdits(_ project: Project, _ kept: [KeptVideoEdit]) -> Project {
        var drafts: [UUID: VideoEdit] = [:], sent: [UUID: KeptVideoEdit] = [:]
        for k in kept {
            for t in k.targets {
                if k.sent { sent[t] = k } else { drafts[t] = k.edit }
            }
        }
        var p = project
        for i in p.drafts.indices {
            if p.drafts[i].videoEdit == nil, p.drafts[i].clip == nil,
               let e = p.drafts[i].targets.lazy.compactMap({ drafts[$0.id] }).first {
                p.drafts[i].videoEdit = e
            }
            for k in p.drafts[i].targets.indices {
                let t = p.drafts[i].targets[k]
                if t.sent != nil, t.sent?.videoEdit == nil, let e = sent[t.id], e.job == t.last?.id {
                    p.drafts[i].targets[k].sent?.videoEdit = e.edit
                }
            }
        }
        return p
    }

    struct KeptMusic: Codable, Hashable, Sendable {
        var edit: VideoEdit
        var cover: String?
        var targets: [UUID]
        var sent: [KeptSent]?
    }

    struct KeptSent: Codable, Hashable, Sendable {
        var target: UUID
        var job: String?
        var edit: VideoEdit
    }

    nonisolated static let musicFile = "music-videos-beside-projects.json"

    nonisolated static func keptMusic(_ projects: [Project]) -> [KeptMusic] {
        projects.flatMap { p in
            p.drafts.compactMap { d in
                guard d.isMusic, let e = d.videoEdit else { return nil }
                let sent = d.targets.compactMap { t in
                    t.sent?.videoEdit.flatMap { $0.slides == nil ? nil : KeptSent(target: t.id, job: t.last?.id, edit: $0) }
                }
                return KeptMusic(edit: e, cover: d.cover, targets: d.targets.map(\.id), sent: sent.isEmpty ? nil : sent)
            }
        }
    }

    nonisolated static func readMusic(_ url: URL) -> [KeptMusic] {
        guard case .data(let d) = read(url), let v = try? JSONDecoder().decode([KeptMusic].self, from: d) else { return [] }
        return v
    }

    /// A 发布稿 an older version saved as photos made a 音乐视频 again, from what was kept beside the file for one of its
    /// platforms: only one that is not one (or a video of the project) now, and its video's photos only when it holds
    /// none of its own.
    nonisolated static func withMusic(_ project: Project, _ kept: [KeptMusic]) -> Project {
        var byTarget: [UUID: KeptMusic] = [:]
        var sent: [UUID: KeptSent] = [:]
        for k in kept {
            for t in k.targets { byTarget[t] = k }
            for s in k.sent ?? [] { sent[s.target] = s }
        }
        var p = project
        // What went out, back in full where an older version left it without the video's own photos, for that same
        // publish only.
        for i in p.drafts.indices {
            for t in p.drafts[i].targets.indices {
                let target = p.drafts[i].targets[t]
                guard let was = target.sent, was.videoEdit != nil, was.videoEdit?.slides == nil,
                      let k = sent[target.id], k.job == target.last?.id else { continue }
                p.drafts[i].targets[t].sent?.videoEdit = k.edit
            }
        }
        for i in p.drafts.indices where !p.drafts[i].isVideo {
            guard let k = p.drafts[i].targets.lazy.compactMap({ byTarget[$0.id] }).first else { continue }
            p.drafts[i].music = true
            if p.drafts[i].videoEdit?.slides == nil { p.drafts[i].videoEdit = k.edit }
            if p.drafts[i].cover == nil { p.drafts[i].cover = k.cover }
            p.drafts[i].ownStyle = true
            for t in p.drafts[i].targets.indices { p.drafts[i].targets[t].video = nil }
            p.drafts[i].mirrorSlides()
        }
        return p
    }

    nonisolated static func musicDrafts(_ project: Project) -> (Project, Bool) {
        var out: [Draft] = []
        var changed = false
        for d in project.drafts {
            guard !d.isVideo, let k = d.targets.firstIndex(where: { $0.platform == .dy && $0.video == true }) else {
                out.append(d)
                continue
            }
            changed = true
            var t = d.targets[k]
            var e = d.videoEdit ?? .legacy(song: MusicStore.choiceName(for: t.id) ?? d.cid.flatMap { MusicStore.choiceName(for: $0) })
            let photos = d.shown(t).filter { project.item($0)?.isVideo != true }
            e.slides = e.slides(from: photos)
            e.photoSeconds = nil
            e.skip = nil
            e.aspect = .r9x16
            e.aspectPicked = true
            var m = d
            m.id = d.targets.count == 1 ? d.id : UUID()
            m.music = true
            m.ownStyle = true
            m.videoEdit = e
            m.clip = nil
            m.cover = nil
            t.video = nil
            m.targets = [t]
            m.mirrorSlides()
            var rest = d
            rest.targets.remove(at: k)
            rest.videoEdit = nil
            if !rest.targets.isEmpty { out.append(rest) }
            out.append(m)
        }
        var p = project
        p.drafts = out
        return (p, changed)
    }

    /// Every platform of `before` is in `after` once, with its records and what went out (`musicDrafts` moves them).
    nonisolated static func targetsKept(_ before: Project, _ after: Project) -> Bool {
        let old = before.drafts.flatMap(\.targets), new = after.drafts.flatMap(\.targets)
        guard old.count == new.count, Set(new.map(\.id)).count == new.count else { return false }
        let byID = Dictionary(uniqueKeysWithValues: new.map { ($0.id, $0) })
        return old.allSatisfy { t in
            guard let n = byID[t.id] else { return false }
            return n.records == t.records && n.sent == t.sent && n.platform == t.platform
        }
    }

    nonisolated static func placed(_ drafts: [Draft], _ places: [KeptPlace]) -> [Draft] {
        var out = drafts
        func at(_ id: UUID?) -> Int? { id.flatMap { id in out.firstIndex { $0.target(id) != nil } } }
        let byXhs = places.filter { at($0.xhs) != nil }
        let rest = places.filter { at($0.xhs) == nil }
        for k in byXhs + rest {
            guard let i = at(k.xhs) ?? k.targets.lazy.compactMap({ at($0) }).first, out[i].place == nil else { continue }
            out[i].place = k.place
        }
        return out
    }

    enum FileRead {
        case missing
        case failed
        case data(Data)
    }

    /// A file's bytes; `.missing` only when it is certainly not there (anything else that stops the read is `.failed`).
    nonisolated static func read(_ url: URL) -> FileRead {
        do {
            return .data(try Data(contentsOf: url))
        } catch {
            let e = error as NSError
            let none = (e.domain == NSCocoaErrorDomain && e.code == NSFileReadNoSuchFileError)
                || (e.domain == NSPOSIXErrorDomain && e.code == Int(ENOENT))
            return none && !FileManager.default.fileExists(atPath: url.path) ? .missing : .failed
        }
    }

    /// `data` beside projects.json as `name`, never over a file already there.
    nonisolated static func keepAside(_ data: Data, as name: String, in dir: URL) -> Bool {
        (try? data.write(to: dir.appendingPathComponent(name), options: .withoutOverwriting)) != nil
    }

    nonisolated static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return f.string(from: date)
    }

    nonisolated static func marksOwnSource(_ s: inout AppSettings) {
        let now = s.signature.source
        var marks = s.savedMarks ?? []
        for i in marks.indices where marks[i].mark.source == nil { marks[i].mark.source = now }
        if let name = s.signature.image, !marks.contains(where: { $0.mark.source == .image(name) }) {
            marks.append(SavedMark(name: "我的图片", mark: .image(name)))
        }
        s.savedMarks = marks.isEmpty ? nil : marks
        var byUse: [String: MarkSettings] = [:]
        for (key, m) in s.markByUse ?? [:] {
            var m = m
            if m.source == nil {
                // Remembered by 用法 before: it was drawn with the kit (a 用法 is the kit's).
                guard let kit = s.signature.kit else { continue }
                m.source = .kit(kit)
                if m.markUse == nil { m.markUse = MarkUse(rawValue: key) }
            }
            if let id = m.templateID { byUse[id] = m }
        }
        s.markByUse = byUse.isEmpty ? nil : byUse
    }

    nonisolated static func marksKinds(_ s: inout AppSettings) {
        var byUse = s.markByUse ?? [:]
        for (key, m) in byUse where m.markUse == .veil {
            guard let id = m.templateID, id != key else { continue }
            if byUse[id] == nil { byUse[id] = m }
            byUse[key] = nil
        }
        var kept: [SavedMark] = []
        var retired = s.retiredMarks ?? []
        for saved in s.savedMarks ?? [] {
            let m = saved.mark
            let plain = m.source?.kind == .kit && (m.markWith ?? "").isEmpty && (m.markRole ?? "").isEmpty && m.markTiny == nil
            guard plain, let id = m.templateID else {
                kept.append(saved)
                continue
            }
            if byUse[id] == nil {
                var start = m
                start.sign = true
                byUse[id] = start
            }
            retired.append(saved)
        }
        s.savedMarks = kept.isEmpty ? nil : kept
        s.retiredMarks = retired.isEmpty ? nil : retired
        s.markByUse = byUse.isEmpty ? nil : byUse
    }

    nonisolated static func marksBack(_ s: inout AppSettings, kitPictures: [SavedMark]) {
        var list = s.savedMarks ?? []
        var ids = Set(list.map(\.id))
        for m in s.retiredMarks ?? [] where ids.insert(m.id).inserted { list.append(m) }
        let pictures = Set(list.compactMap { $0.mark.source?.kind == .image ? $0.mark.source?.id : nil })
        for m in kitPictures where !pictures.contains(m.mark.source?.id ?? "") && ids.insert(m.id).inserted { list.append(m) }
        s.savedMarks = list.isEmpty ? nil : list
        s.retiredMarks = nil
    }

    nonisolated static func marksApart(_ s: inout AppSettings) {
        var templates = s.savedStyles ?? []
        var marks = s.savedMarks ?? []
        templates.removeAll { t in
            guard t.template == .signature || (t.template == .none && t.sign) else { return false }
            // A fixed 比例 is part of the look: it stays 我的模板 (frame, watermark and 比例 together).
            guard t.canvas == nil else { return false }
            let name = t.name ?? "我的水印"
            // Two different ones under the same name both come; the same one twice comes once.
            if !marks.contains(where: { $0.name == name && $0.mark == t.mark }) { marks.append(SavedMark(name: name, mark: t.mark)) }
            return true
        }
        s.savedStyles = templates.isEmpty ? nil : templates
        s.savedMarks = marks.isEmpty ? nil : marks
        var byUse = s.markByUse ?? [:]
        for pl in [Platform.mo, .dy, .xhs] {
            guard let st = s.lastStyles?[pl.rawValue] else { continue }
            let m = st.mark
            guard m.sign else { continue }
            byUse[(m.markUse ?? .quiet).rawValue] = m
        }
        s.markByUse = byUse.isEmpty ? nil : byUse
    }

    nonisolated static func stylesOnPosts(_ project: Project, settings: inout AppSettings) -> Project {
        var p = project
        var posts = p.legacyPosts ?? []
        for j in posts.indices {
            let post = posts[j]
            let c = p.collection(post.cid)
            var s: FrameStyle
            if post.isDraft, let c {
                s = c.frameStyle
            } else {
                if post.cid == nil, post.style == nil, let first = post.ids.first, let snap = post.photoStyles?[first] {
                    s = snap
                } else {
                    s = post.frameStyle(c)
                }
                if post.aspect != .original, s.canvas == nil { s.canvas = CanvasSpec.Kind(post.aspect) }
            }
            posts[j].style = s.addsSomething ? s : nil
            posts[j].aspect = .original
            posts[j].look = nil
            posts[j].sign = nil
            posts[j].photoStyles = nil
            posts[j].photoMarkLooks = c?.photoMarkLooks
        }
        if p.legacyPosts != nil { p.legacyPosts = posts }
        var saved = settings.savedStyles ?? []
        for c in p.collections {
            guard let s = c.style, s.sign || s.template == .signature else { continue }
            let t = s.savedTemplate(named: c.name)
            if !saved.contains(where: { $0.name == c.name || $0.looksLike(t) }) { saved.append(t) }
        }
        settings.savedStyles = saved.isEmpty ? nil : saved
        return p
    }

    /// Where each platform's next post starts: the style of its newest post, typed-in facts left out.
    nonisolated static func lastStyles(_ projects: [Project]) -> [String: FrameStyle]? {
        var last: [String: FrameStyle] = [:]
        let all = projects.flatMap { $0.legacyPosts ?? $0.posts }
        for pl in Platform.allCases {
            if let s = all.filter({ $0.platform == pl && $0.style != nil }).max(by: { $0.created < $1.created })?.style {
                last[pl.rawValue] = s.withoutFacts
            }
        }
        return last.isEmpty ? nil : last
    }

    /// Earlier versions kept what was posted on the collection. Each platform it went to becomes a post (of an older
    /// save: drafts are made of them next), carrying the records, so the history and any job still running stay visible.
    static func migrated(_ project: Project) -> Project {
        var p = project
        for j in p.collections.indices where !p.collections[j].records.isEmpty {
            let c = p.collections[j]
            var platforms: [Platform] = []
            for r in c.records { for pl in Platform.allCases where r.state(pl) != nil && !platforms.contains(pl) { platforms.append(pl) } }
            var posts = p.legacyPosts ?? []
            for pl in platforms where !(posts + p.posts).contains(where: { $0.cid == c.id && $0.platform == pl }) {
                var post = Post(cid: c.id, platform: pl, ids: Array(c.ids.prefix(pl.limit)), aspect: pl == .mo ? .original : .r3x4,
                                caption: c.caption)
                post.video = pl == .dy ? c.dyVideo : nil
                post.records = c.records.filter { $0.state(pl) != nil }
                post.created = c.records.last?.at ?? c.created
                posts.append(post)
            }
            if !posts.isEmpty { p.legacyPosts = posts }
            p.collections[j].records = []
        }
        return p
    }

    // MARK: persistence

    private func scheduleSave() {
        saveTask?.cancel()
        guard !saveBlocked else { return }
        let snapshot = projects
        let dir = dir
        saveTask = Task.detached(priority: .utility) {
            try? await Task.sleep(for: .milliseconds(350))
            if Task.isCancelled { return }
            Store.write(snapshot, to: dir)
        }
    }

    /// Writes now (the app going to the background; an import kept before its package is let go). False when it was not
    /// written.
    @discardableResult
    func flush() -> Bool {
        saveTask?.cancel()
        guard !saveBlocked else { return false }
        return Store.write(projects, to: dir)
    }

    /// projects.json, with the 地点 of its 发布稿 beside it first (`placesFile`). True when projects.json was written.
    @discardableResult
    nonisolated static func write(_ projects: [Project], to dir: URL) -> Bool {
        let places = dir.appendingPathComponent(placesFile)
        let kept = (try? JSONEncoder().encode(keptPlaces(projects))).map { (try? $0.write(to: places, options: .atomic)) != nil } ?? false
        if !kept { try? FileManager.default.removeItem(at: places) }
        // The music video settings likewise (`videoEditsFile`).
        let edits = dir.appendingPathComponent(videoEditsFile)
        let keptEdits = (try? JSONEncoder().encode(keptVideoEdits(projects))).map { (try? $0.write(to: edits, options: .atomic)) != nil } ?? false
        if !keptEdits { try? FileManager.default.removeItem(at: edits) }
        // And the 音乐视频 发布稿 (`musicFile`).
        let music = dir.appendingPathComponent(musicFile)
        let keptMusic = (try? JSONEncoder().encode(keptMusic(projects))).map { (try? $0.write(to: music, options: .atomic)) != nil } ?? false
        if !keptMusic { try? FileManager.default.removeItem(at: music) }
        guard let data = try? JSONEncoder().encode(projects) else { return false }
        return (try? data.write(to: dir.appendingPathComponent("projects.json"), options: .atomic)) != nil
    }

    private func writeSettings() {
        guard !saveBlocked, let data = try? JSONEncoder().encode(settings) else { return }
        try? data.write(to: dir.appendingPathComponent("settings.json"), options: .atomic)
    }

    // MARK: isolated remote project cache (never touches projects.json)

    private var remoteDir: URL { dir.appendingPathComponent("RemoteProjects", isDirectory: true) }

    nonisolated private static func readRemoteProjects(from base: URL) -> [Project] {
        let rdir = base.appendingPathComponent("RemoteProjects", isDirectory: true)
        guard let urls = try? FileManager.default.contentsOfDirectory(at: rdir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return [] }
        let dec = JSONDecoder()
        var out: [Project] = []
        for u in urls where u.pathExtension == "json" {
            if let data = try? Data(contentsOf: u), let p = try? dec.decode(Project.self, from: data), p.isRemote {
                out.append(p)
            }
        }
        return out.sorted { $0.created > $1.created }
    }

    private func writeRemoteProject(_ p: Project) {
        let rdir = remoteDir
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: rdir, withIntermediateDirectories: true)
            guard let data = try? JSONEncoder().encode(p) else { return }
            let dst = rdir.appendingPathComponent(p.id.uuidString + ".json")
            try? data.write(to: dst, options: .atomic)
        }
    }

    private func deleteRemoteProjectFile(_ pid: UUID) {
        let dst = remoteDir.appendingPathComponent(pid.uuidString + ".json")
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: dst)
        }
    }

    /// Replaces or updates one remote project synced from the Space server. Never touches local `projects.json`.
    func upsertRemoteProject(_ p: Project) {
        guard p.isRemote else { return }
        // Never shadow a local project that lives on this device.
        guard !projects.contains(where: { $0.id == p.id }) else { return }
        if let i = remoteProjects.firstIndex(where: { $0.id == p.id }) {
            if remoteProjects[i] != p {
                remoteProjects[i] = p
                writeRemoteProject(p)
            }
        } else {
            remoteProjects.append(p)
            remoteProjects.sort { $0.created > $1.created }
            writeRemoteProject(p)
        }
    }

    /// Removes remote projects no longer present on the Space server.
    func pruneRemoteProjects(keeping validIDs: Set<UUID>) {
        let removed = remoteProjects.filter { !validIDs.contains($0.id) }.map(\.id)
        guard !removed.isEmpty else { return }
        remoteProjects.removeAll { !validIDs.contains($0.id) }
        for id in removed { deleteRemoteProjectFile(id) }
    }

    func removeRemoteProject(_ pid: UUID) {
        guard remoteProjects.contains(where: { $0.id == pid }) else { return }
        remoteProjects.removeAll { $0.id == pid }
        deleteRemoteProjectFile(pid)
    }

    /// Applies an authoritative update to a local project from a remote device (called by `SpaceOriginService`),
    /// flushing immediately and skipping the outbound debounce notification.
    @discardableResult
    func applyIncomingMutation(_ pid: UUID, _ change: (inout Project) -> Void) -> Project? {
        guard let i = projects.firstIndex(where: { $0.id == pid }) else { return nil }
        change(&projects[i])
        flush()
        return projects[i]
    }

    // MARK: lookup

    var allProjects: [Project] { projects + remoteProjects }

    func project(_ id: UUID) -> Project? {
        projects.first { $0.id == id } ?? remoteProjects.first { $0.id == id }
    }

    func update(_ pid: UUID, allowOfflineRemote: Bool = false, _ change: (inout Project) -> Void) {
        if let i = projects.firstIndex(where: { $0.id == pid }) {
            change(&projects[i])
            scheduleSave()
            if projects[i].inbox != true { onLocalProjectChanged?(pid) }
            return
        }
        if let i = remoteProjects.firstIndex(where: { $0.id == pid }) {
            let before = remoteProjects[i]
            if !allowOfflineRemote, let check = canMutateRemote, !check(before) {
                return
            }
            var after = before
            change(&after)
            guard after != before else { return }
            remoteProjects[i] = after
            writeRemoteProject(after)
            if !allowOfflineRemote {
                onRemoteProjectMutated?(before, after)
            }
        }
    }

    func updateColl(_ pid: UUID, _ cid: UUID, _ change: (inout PCollection) -> Void) {
        update(pid) { p in
            if let j = p.collections.firstIndex(where: { $0.id == cid }) { change(&p.collections[j]) }
        }
    }

    /// Puts back a whole project as it was (undo).
    func restore(_ p: Project) {
        if let i = projects.firstIndex(where: { $0.id == p.id }) {
            projects[i] = p
            scheduleSave()
            if p.inbox != true { onLocalProjectChanged?(p.id) }
            return
        }
        if let i = remoteProjects.firstIndex(where: { $0.id == p.id }) {
            let before = remoteProjects[i]
            if let check = canMutateRemote, !check(before) { return }
            remoteProjects[i] = p
            writeRemoteProject(p)
            onRemoteProjectMutated?(before, p)
        }
    }

    // MARK: projects

    @discardableResult
    func createProject(name: String, assets: [PHAsset]) -> UUID {
        let items = assets.map(Self.projectPhoto).sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
        var seen = Set<String>()
        return createProject(name: name, items: items.filter { seen.insert($0.id).inserted })
    }

    private static func projectPhoto(_ asset: PHAsset) -> PItem {
        var it = PItem(id: asset.localIdentifier, w: asset.pixelWidth, h: asset.pixelHeight, date: asset.creationDate,
                       lat: asset.location?.coordinate.latitude, lon: asset.location?.coordinate.longitude)
        if asset.mediaType == .video { it.duration = max(asset.duration, 0) }
        return it
    }

    /// Append in picker order, keeping edits and group membership on photos already in the project.
    func addPhotos(_ assets: [PHAsset], to pid: UUID) -> [String] {
        var added: [String] = []
        update(pid) { p in
            var seen = Set(p.items.map(\.id))
            for asset in assets where seen.insert(asset.localIdentifier).inserted {
                p.items.append(Self.projectPhoto(asset))
                added.append(asset.localIdentifier)
            }
        }
        return added
    }

    /// Photos that are files (`PhotoFiles`), appended in the order given; a photo already in the project stays as it is.
    func addItems(_ items: [PItem], to pid: UUID) {
        update(pid) { p in
            var seen = Set(p.items.map(\.id))
            for it in items where seen.insert(it.id).inserted { p.items.append(it) }
        }
    }

    struct ItemMeta: Sendable {
        var w: Int
        var h: Int
        var date: Date?
        var lat: Double?
        var lon: Double?
        var duration: Double?
    }

    /// Merges background-read EXIF metadata into fast-imported project items without touching user edits, flags, or stars.
    func mergeMetadata(_ pid: UUID, updates: [String: ItemMeta]) {
        guard !updates.isEmpty, let i = projects.firstIndex(where: { $0.id == pid }) else { return }
        var p = projects[i]
        var changed = false
        for j in p.items.indices {
            guard let m = updates[p.items[j].id] else { continue }
            if p.items[j].w != m.w || p.items[j].h != m.h {
                p.items[j].w = m.w
                p.items[j].h = m.h
                changed = true
            }
            if let d = m.date, p.items[j].date != d {
                p.items[j].date = d
                changed = true
            }
            if let la = m.lat, let lo = m.lon, (p.items[j].lat != la || p.items[j].lon != lo) {
                p.items[j].lat = la
                p.items[j].lon = lo
                changed = true
            }
            if let dur = m.duration, p.items[j].duration != dur {
                p.items[j].duration = dur
                changed = true
            }
        }
        guard changed else { return }
        projects[i] = p
        scheduleSave()
        if p.inbox != true { onLocalProjectChanged?(pid) }
    }

    @discardableResult
    func createProject(name: String, items: [PItem]) -> UUID {
        let p = Project(name: name, items: items)
        projects.insert(p, at: 0)
        scheduleSave()
        let pid = p.id
        onLocalProjectChanged?(pid)
        let photoItems = items.filter { !$0.isVideo }
        Task.detached(priority: .utility) { [weak self] in
            let found = await Grouper.suggest(photoItems)
            if !found.isEmpty {
                await MainActor.run {
                    self?.update(pid) { $0.suggestions = found }
                }
            }
        }
        return pid
    }

    // MARK: 发布 → 新建

    /// Where the 发布稿 made on 发布 → 新建 are kept (`Project.inbox`), once one was made.
    var inbox: Project? { projects.first { $0.inbox == true } }

    /// The projects the person made, as 项目 lists them: local projects (without 发布 → 新建 inbox) plus remote projects from Space.
    var shownProjects: [Project] { projects.filter { $0.inbox != true } + remoteProjects }

    /// The inbox's id, made the first time (last in the list, so it never takes a project's place).
    private func inboxID() -> UUID {
        if let p = inbox { return p.id }
        var p = Project(name: "发布稿")
        p.inbox = true
        projects.append(p)
        scheduleSave()
        return p.id
    }

    func newPhotoPost(_ assets: [PHAsset], platforms: [Platform]) -> (pid: UUID, id: UUID)? {
        let photos = Self.unique(assets.filter { $0.mediaType == .image }.map(\.localIdentifier))
        var seen = Set<Platform>()
        let chosen = Platform.photo.filter { pl in platforms.contains(pl) && seen.insert(pl).inserted }
        guard !photos.isEmpty, !chosen.isEmpty else { return nil }
        let pid = inboxID()
        _ = addPhotos(assets, to: pid)
        var d = Draft(cid: nil, ids: photos, caption: Caption(), style: nil, targets: chosen.map { DraftTarget(platform: $0, picks: photos) })
        d.ownStyle = true
        update(pid) { $0.drafts.append(d) }
        return d.targets.first.map { (pid, $0.id) }
    }

    /// 发布 → 新建 → 视频: a 发布稿 of one video from the album, as it is, on `platforms`.
    func newVideoPost(_ asset: PHAsset, platforms: [Platform]) -> (pid: UUID, id: UUID)? {
        guard asset.mediaType == .video else { return nil }
        let pid = inboxID()
        _ = addPhotos([asset], to: pid)
        return addClip(pid, video: asset.localIdentifier, platforms: platforms).first.map { (pid, $0) }
    }

    /// 发布 → 新建 → 文章: an empty article on `platforms`; its cover and photos are picked from the album on its page.
    func newArticle(platforms: [Platform]) -> (pid: UUID, id: UUID)? {
        let pid = inboxID()
        // The draft's own id, not its first platform's: the page then opens on the first tab it shows.
        guard let tid = addArticle(pid, cid: nil, photos: [], handPicked: false, platforms: platforms),
              let d = project(pid)?.draft(of: tid) else { return nil }
        return (pid, d.id)
    }

    func setAlbumPhotos(_ assets: [PHAsset], on id: UUID, in pid: UUID) {
        _ = addPhotos(assets, to: pid)
        setPicked(Self.unique(assets.filter { $0.mediaType == .image }.map(\.localIdentifier)), on: id, in: pid)
    }

    private func setPicked(_ photos: [String], on id: UUID, in pid: UUID) {
        updateDraft(pid, id) { d in
            let before = Set(d.ids)
            d.ids = photos
            for k in d.targets.indices where !d.targets[k].frozen {
                let had = Set(d.targets[k].picks)
                let kept = photos.filter { had.contains($0) || !before.contains($0) }
                d.targets[k].picks = kept.isEmpty ? photos : kept
            }
        }
    }

    /// 文章 of 发布 → 新建 left with nothing written or picked (opened with 新建 → 文章, then left): not kept. Taken when the
    /// 发布 page shows again, never while one is open.
    func dropEmptyArticles() {
        guard let p = inbox, p.drafts.contains(where: { $0.isDraft && $0.article?.isEmpty == true }) else { return }
        update(p.id) { $0.drafts.removeAll { $0.isDraft && $0.article?.isEmpty == true } }
    }

    /// Photos from the album (a 文章 of 发布 → 新建: its cover, its photos), kept with the 发布稿. Returns their ids in order.
    func addAlbumPhotos(_ assets: [PHAsset], to pid: UUID) -> [String] {
        _ = addPhotos(assets, to: pid)
        return Self.unique(assets.filter { $0.mediaType == .image }.map(\.localIdentifier))
    }

    // The same three for files (the Mac: `PhotoFiles`, chosen with 选择文件…; the Photos app is not asked).

    /// 发布 → 新建 → 图文 from files: as `newPhotoPost`, the pictures in the order chosen.
    func newPhotoPost(items: [PItem], platforms: [Platform]) -> (pid: UUID, id: UUID)? {
        let photos = Self.unique(items.filter { !$0.isVideo }.map(\.id))
        var seen = Set<Platform>()
        let chosen = Platform.photo.filter { pl in platforms.contains(pl) && seen.insert(pl).inserted }
        guard !photos.isEmpty, !chosen.isEmpty else { return nil }
        let pid = inboxID()
        addItems(items.filter { !$0.isVideo }, to: pid)
        var d = Draft(cid: nil, ids: photos, caption: Caption(), style: nil, targets: chosen.map { DraftTarget(platform: $0, picks: photos) })
        d.ownStyle = true
        update(pid) { $0.drafts.append(d) }
        return d.targets.first.map { (pid, $0.id) }
    }

    /// 发布 → 新建 → 视频 from a file: as `newVideoPost`.
    func newVideoPost(item: PItem, platforms: [Platform]) -> (pid: UUID, id: UUID)? {
        guard item.isVideo else { return nil }
        let pid = inboxID()
        addItems([item], to: pid)
        return addClip(pid, video: item.id, platforms: platforms).first.map { (pid, $0) }
    }

    /// 选图 from files on a 发布稿 of 发布 → 新建: as `setAlbumPhotos`, the pictures chosen in that order.
    func setFilePhotos(_ items: [PItem], on id: UUID, in pid: UUID) {
        setPicked(addFilePhotos(items, to: pid), on: id, in: pid)
    }

    /// Pictures from files kept with a 发布稿 (a 文章's cover and photos, a video's cover). Returns their ids in order.
    func addFilePhotos(_ items: [PItem], to pid: UUID) -> [String] {
        let pictures = items.filter { !$0.isVideo }
        addItems(pictures, to: pid)
        return Self.unique(pictures.map(\.id))
    }

    private static func unique(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    #if DEBUG
    /// Demo runs: the demo project first in the list, above the projects tests made.
    func moveToFront(_ pid: UUID) {
        guard let i = projects.firstIndex(where: { $0.id == pid }), i > 0 else { return }
        projects.insert(projects.remove(at: i), at: 0)
        scheduleSave()
    }
    #endif

    /// A whole project made elsewhere, first in the list.
    func addImported(_ p: Project) {
        projects.insert(p, at: 0)
        scheduleSave()
        if p.inbox != true { onLocalProjectChanged?(p.id) }
    }

    func renameProject(_ pid: UUID, _ name: String) {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return }
        update(pid) { $0.name = n }
    }

    func deleteProject(_ pid: UUID) {
        let hadLocal = projects.contains { $0.id == pid }
        projects.removeAll { $0.id == pid }
        if hadLocal {
            scheduleSave()
            if settings.sharedProjects?.contains(pid) == true { settings.sharedProjects?.removeAll { $0 == pid } }
            onLocalProjectDeleted?(pid)
        }
    }

    /// 设置 → 跨设备项目: whether the other devices of the Space see this project of this device.
    func isShared(_ pid: UUID) -> Bool {
        settings.sharedProjects?.contains(pid) == true
    }

    func setShared(_ pid: UUID, _ on: Bool) {
        var ids = settings.sharedProjects ?? []
        ids.removeAll { $0 == pid }
        if on, projects.contains(where: { $0.id == pid && $0.inbox != true }) { ids.append(pid) }
        if ids != (settings.sharedProjects ?? []) { settings.sharedProjects = ids }
    }

    /// Takes photos out of the project (and its collections). Returns the project as it was, for undo.
    @discardableResult
    func removeItems(_ ids: Set<String>, from pid: UUID) -> Project? {
        let before = project(pid)
        update(pid) { p in
            p.items.removeAll { ids.contains($0.id) }
            for j in p.collections.indices {
                p.collections[j].ids.removeAll { ids.contains($0) }
                p.collections[j].photoMarkLooks = p.collections[j].photoMarkLooks?.filter { !ids.contains($0.key) }
            }
            for j in p.drafts.indices {
                p.drafts[j].ids.removeAll { ids.contains($0) }
                p.drafts[j].photoMarkLooks = p.drafts[j].photoMarkLooks?.filter { !ids.contains($0.key) }
                p.drafts[j].photoMarkPlaces = p.drafts[j].photoMarkPlaces?.filter { !ids.contains($0.key) }
                p.drafts[j].photoMarks = p.drafts[j].photoMarks?.filter { !ids.contains($0.key) }
                p.drafts[j].photoFrames = p.drafts[j].photoFrames?.filter { !ids.contains($0.key) }
                p.drafts[j].photoFacts = p.drafts[j].photoFacts?.filter { !ids.contains($0.key) }
                for t in p.drafts[j].targets.indices {
                    p.drafts[j].targets[t].picks.removeAll { ids.contains($0) }
                    p.drafts[j].targets[t].photoShapes = p.drafts[j].targets[t].photoShapes?.filter { !ids.contains($0.key) }
                }
                p.drafts[j].videoEdit?.slides?.removeAll { ids.contains($0.photo) }
                p.drafts[j].mirrorSlides()
            }
            for j in p.suggestions.indices { p.suggestions[j].ids.removeAll { ids.contains($0) } }
            p.suggestions.removeAll { $0.ids.count < 2 }
        }
        return before
    }

    // MARK: 旗标 and 星级

    func setFlag(_ on: Bool, for ids: [String], in pid: UUID) {
        let wanted = Set(ids)
        update(pid) { p in
            for i in p.items.indices where wanted.contains(p.items[i].id) { p.items[i].flag = on ? true : nil }
        }
    }

    /// `n` stars (0 clears them).
    func setStars(_ n: Int, for ids: [String], in pid: UUID) {
        let wanted = Set(ids)
        let v = min(max(n, 0), 5)
        update(pid) { p in
            for i in p.items.indices where wanted.contains(p.items[i].id) { p.items[i].rating = v == 0 ? nil : v }
        }
    }

    func setGeo(_ geo: Geo, for id: String, in pid: UUID) {
        update(pid) { p in
            if let i = p.items.firstIndex(where: { $0.id == id }) { p.items[i].geo = geo }
        }
    }

    /// A stitched picture: first in the project and, given a collection, in it too: before photo `before` when the
    /// collection has it (stitched from inside the collection: where its photos were), else first.
    func addStitch(_ item: PItem, to pid: UUID, into cid: UUID?, before: String? = nil) {
        update(pid) { p in
            p.items.insert(item, at: 0)
            if let cid, let j = p.collections.firstIndex(where: { $0.id == cid }) {
                let at = before.flatMap { p.collections[j].ids.firstIndex(of: $0) } ?? 0
                p.collections[j].ids.insert(item.id, at: at)
            }
        }
    }

    // MARK: collections

    @discardableResult
    func addCollection(_ pid: UUID, name: String, ids: [String]) -> UUID {
        let videos = Set(project(pid)?.items.filter(\.isVideo).map(\.id) ?? [])
        var c = PCollection(name: name, ids: ids.filter { !videos.contains($0) })
        if let last = project(pid)?.collections.last {
            c.look = last.look
            c.sign = last.sign
            c.stock = last.stock
            c.style = last.style
            c.targets = last.targets
        }
        update(pid) { $0.collections.append(c) }
        return c.id
    }

    func deleteCollection(_ pid: UUID, _ cid: UUID) {
        update(pid) { p in
            p.collections.removeAll { $0.id == cid }
            p.drafts.removeAll { $0.cid == cid }
        }
    }

    /// Adds photos that are not in the collection yet; returns the ones added.
    @discardableResult
    func add(_ ids: [String], to cid: UUID, in pid: UUID) -> [String] {
        var added: [String] = []
        let videos = Set(project(pid)?.items.filter(\.isVideo).map(\.id) ?? [])
        updateColl(pid, cid) { c in
            added = ids.filter { !c.ids.contains($0) && !videos.contains($0) }
            c.ids.append(contentsOf: added)
        }
        return added
    }

    struct CollectionRemoval {
        let pid: UUID
        let collection: PCollection
        let ids: Set<String>
        let drafts: [Draft]
    }

    /// Takes photos out of a collection, and out of its drafts' platforms still to go out (a draft keeps a photo a
    /// platform that went out sent).
    @discardableResult
    func remove(_ ids: [String], from cid: UUID, in pid: UUID) -> CollectionRemoval? {
        guard let collection = project(pid)?.collection(cid) else { return nil }
        let members = Set(ids).intersection(collection.ids)
        guard !members.isEmpty else { return nil }
        var removal: CollectionRemoval?
        update(pid) { p in
            guard let index = p.collections.firstIndex(where: { $0.id == cid }) else { return }
            removal = CollectionRemoval(pid: pid, collection: collection, ids: members, drafts: p.drafts.filter { $0.cid == cid && !$0.isMusic })
            p.collections[index].ids.removeAll { members.contains($0) }
            for k in p.drafts.indices where p.drafts[k].cid == cid && !p.drafts[k].isMusic {
                for t in p.drafts[k].targets.indices where p.drafts[k].targets[t].isDraft {
                    p.drafts[k].targets[t].picks.removeAll { members.contains($0) }
                }
                let sent = Set(p.drafts[k].targets.filter { !$0.isDraft }.flatMap(\.picks))
                p.drafts[k].ids.removeAll { members.contains($0) && !sent.contains($0) }
            }
        }
        return removal
    }

    func putBack(_ removal: CollectionRemoval) {
        update(removal.pid) { project in
            let cid = removal.collection.id
            guard let index = project.collections.firstIndex(where: { $0.id == cid }) else { return }
            let available = removal.ids.filter { project.item($0) != nil }
            func restore(_ original: [String], in current: inout [String]) {
                let missing = available.subtracting(current)
                for (position, id) in original.enumerated() where missing.contains(id) {
                    current.insert(id, at: min(position, current.count))
                }
            }
            restore(removal.collection.ids, in: &project.collections[index].ids)
            for before in removal.drafts {
                guard let draft = project.drafts.firstIndex(where: { $0.id == before.id && $0.cid == cid && !$0.isMusic }) else { continue }
                restore(before.ids, in: &project.drafts[draft].ids)
                for target in project.drafts[draft].targets.indices {
                    let platform = project.drafts[draft].targets[target]
                    guard platform.isDraft, let old = before.target(platform.id), old.isDraft else { continue }
                    restore(old.picks, in: &project.drafts[draft].targets[target].picks)
                }
            }
        }
    }

    func toggle(_ id: String, in cid: UUID, pid: UUID) {
        if project(pid)?.collection(cid)?.ids.contains(id) == true {
            remove([id], from: cid, in: pid)
        } else {
            updateColl(pid, cid) { $0.ids.append(id) }
        }
    }

    /// Drag and drop: `id` takes the place of `target`.
    func move(_ id: String, onto target: String, in cid: UUID, pid: UUID) {
        updateColl(pid, cid) { c in
            guard let from = c.ids.firstIndex(of: id), let to = c.ids.firstIndex(of: target), from != to else { return }
            c.ids.remove(at: from)
            c.ids.insert(id, at: to)
        }
    }

    func makeCover(_ id: String, in cid: UUID, pid: UUID) {
        updateColl(pid, cid) { c in
            c.ids.removeAll { $0 == id }
            c.ids.insert(id, at: 0)
        }
    }

    /// Turns the suggested groups into collections. Returns how many were made.
    @discardableResult
    func acceptSuggestions(_ pid: UUID, only: Set<UUID>? = nil, names: [UUID: String] = [:]) -> Int {
        guard let p = project(pid) else { return 0 }
        let picked = p.openSuggestions.filter { only?.contains($0.id) ?? true }
        let template = p.collections.last
        update(pid) { p in
            for s in picked where !s.ids.isEmpty {
                var c = PCollection(name: names[s.id] ?? s.name, ids: s.ids)
                if let t = template {
                    c.look = t.look
                    c.sign = t.sign
                    c.stock = t.stock
                    c.style = t.style
                    c.targets = t.targets
                }
                p.collections.append(c)
            }
            p.suggestions = []
        }
        return picked.count
    }

    func dismissSuggestions(_ pid: UUID) { update(pid) { $0.suggestions = [] } }

    // MARK: drafts and their platforms

    /// Changes platform `id`'s post (a target's id): what changed on it goes back into its draft (`Draft.take`), what
    /// the platforms share once for all of them.
    func updatePost(_ pid: UUID, _ id: UUID, allowOfflineRemote: Bool = false, _ change: (inout Post) -> Void) {
        update(pid, allowOfflineRemote: allowOfflineRemote) { p in
            guard let i = p.drafts.firstIndex(where: { $0.target(id) != nil }), let t = p.drafts[i].target(id) else { return }
            let old = p.drafts[i].post(t)
            var post = old
            change(&post)
            if post != old { p.drafts[i].take(post, from: old, target: id) }
        }
    }

    /// Changes the draft of platform (or draft) `id` as a whole.
    func updateDraft(_ pid: UUID, _ id: UUID, _ change: (inout Draft) -> Void) {
        update(pid) { p in
            if let i = p.draftIndex(of: id) { change(&p.drafts[i]) }
        }
    }

    @discardableResult
    func addPosts(_ pid: UUID, cid: UUID?, picks: [(Platform, [String])]) -> [UUID] {
        guard let project = project(pid) else { return [] }
        let c = project.collection(cid)
        guard cid == nil || c != nil else { return [] }
        // Photos only: a video goes in a 发布稿 of its own (`addClip`), and 视频号 takes nothing but a video.
        let allowed = Set((c?.ids ?? project.items.map(\.id)).filter { project.item($0)?.isVideo != true })
        guard picks.contains(where: { Platform.photo.contains($0.0) }) else { return [] }
        var chosen: [(Platform, [String])] = []
        let ordered = picks.sorted { Platform.allCases.firstIndex(of: $0.0)! < Platform.allCases.firstIndex(of: $1.0)! }
        for (pl, ids) in ordered where Platform.photo.contains(pl) && !chosen.contains(where: { $0.0 == pl }) {
            var seen = Set<String>()
            let selected = Array(ids.filter { allowed.contains($0) && seen.insert($0).inserted }.prefix(pl.limit))
            if !selected.isEmpty { chosen.append((pl, selected)) }
        }
        guard let longest = chosen.filter({ $0.0 != .mo }).max(by: { $0.1.count < $1.1.count }) ?? chosen.first else { return [] }
        var order = longest.1
        for (_, ids) in chosen { for id in ids where !order.contains(id) { order.append(id) } }
        var d = Draft(cid: cid, ids: order, caption: c?.caption ?? Caption(), style: nil, targets: [])
        d.ownStyle = true
        for (pl, ids) in chosen { d.targets.append(DraftTarget(platform: pl, picks: order.filter { Set(ids).contains($0) })) }
        update(pid) { $0.drafts.append(d) }
        // In `picks`' order (the first is the one to open).
        return picks.compactMap { pick in d.targets.first { $0.platform == pick.0 }?.id }
    }

    @discardableResult
    func addClip(_ pid: UUID, video: String, platforms: [Platform]) -> [UUID] {
        guard let project = project(pid), project.item(video)?.isVideo == true else { return [] }
        var seen = Set<Platform>()
        let chosen = Platform.video.filter { pl in platforms.contains(pl) && seen.insert(pl).inserted }
        guard !chosen.isEmpty else { return [] }
        var d = Draft(cid: nil, ids: [], caption: Caption(), style: nil, targets: chosen.map { DraftTarget(platform: $0, picks: []) })
        d.clip = video
        update(pid) { $0.drafts.append(d) }
        var once = Set<Platform>()
        return platforms.filter { once.insert($0).inserted }.compactMap { pl in d.targets.first { $0.platform == pl }?.id }
    }

    @discardableResult
    func addArticle(_ pid: UUID, cid: UUID?, photos: [String], handPicked: Bool, platforms: [Platform]) -> UUID? {
        guard let project = project(pid) else { return nil }
        var seen = Set<Platform>()
        let chosen = Platform.article.filter { pl in platforms.contains(pl) && seen.insert(pl).inserted }
        guard !chosen.isEmpty else { return nil }
        let ok = photos.filter { project.item($0).map { !$0.isVideo } ?? false }
        var a = Article()
        a.cover = ok.first
        if handPicked { a.blocks += ok.dropFirst().map { ArticleBlock.photo($0) } }
        var d = Draft(cid: cid, ids: [], caption: Caption(), style: nil, targets: chosen.map { DraftTarget(platform: $0, picks: []) })
        d.article = a
        d.ownStyle = true
        d.mirrorArticle()
        update(pid) { $0.drafts.append(d) }
        return d.targets.first?.id
    }

    @discardableResult
    func addMusicVideo(_ pid: UUID, cid: UUID?, photos: [String], song: URL?, platforms: [Platform] = Platform.video) -> UUID? {
        guard let project = project(pid) else { return nil }
        let ok = photos.filter { project.item($0).map { !$0.isVideo } ?? false }
        var e = VideoEdit.fresh(song: song?.lastPathComponent)
        e.slides = ok.map { VideoSlide(photo: $0) }
        e.aspect = VideoAspect.forPhotos(ok.compactMap { project.item($0).map { Double($0.ratio) } })
        var seen = Set<Platform>()
        let chosen = Platform.video.filter { pl in platforms.contains(pl) && seen.insert(pl).inserted }
        var d = Draft(cid: cid, ids: [], caption: project.collection(cid)?.caption ?? Caption(), style: nil,
                      targets: chosen.map { DraftTarget(platform: $0, picks: []) })
        d.music = true
        d.ownStyle = true
        d.videoEdit = e
        d.mirrorSlides()
        update(pid) { $0.drafts.append(d) }
        for t in d.targets { MusicStore.setChoiceName(e.song, for: t.id) }
        return d.targets.first?.id
    }

    /// Another platform for the draft of `id` (发布稿 → +): the photos it can take, the first ones as many as it
    /// takes (朋友圈: the nine first), in its last 比例; for a 发布稿 of a video, the video. Returns its id; nil when the
    /// draft has it already or the platform takes no such 发布稿 (视频号 photos).
    @discardableResult
    func addTarget(_ pid: UUID, to id: UUID, platform pl: Platform) -> UUID? {
        guard let d = project(pid)?.draft(of: id), d.target(on: pl) == nil, Platform.cases(for: d).contains(pl) else { return nil }
        if d.isVideo || d.isArticle {
            let t = DraftTarget(platform: pl, picks: [])
            updateDraft(pid, d.id) { $0.targets.append(t) }
            return t.id
        }
        var t = DraftTarget(platform: pl, picks: Array(d.ids.prefix(pl.limit)))
        // A draft of photos as they are (原图) stays so on the new platform too.
        let shape = d.style == nil ? nil : settings.lastStyles?[pl.rawValue]?.canvas
        t.canvas = shape == .original ? nil : shape
        updateDraft(pid, d.id) { $0.targets.append(t) }
        return t.id
    }

    /// 设为首图 on platform `id`: the photo first in the draft, so every platform sending it opens on it.
    func makeCover(_ photo: String, on id: UUID, in pid: UUID) {
        updateDraft(pid, id) { $0.makeCover(photo) }
    }

    /// 此平台不发: platform `id` leaves the photo out; the draft and the other platforms keep it.
    func leaveOut(_ photo: String, on id: UUID, in pid: UUID) {
        updateDraft(pid, id) { $0.leaveOut(photo, on: id) }
    }

    func freeze(_ pid: UUID, _ id: UUID, covers: Bool = Clip.covers) {
        updateDraft(pid, id) { d in
            guard let k = d.targets.firstIndex(where: { $0.id == id }), !d.targets[k].frozen else { return }
            var t = d.targets[k]
            t.sent = nil
            var p = d.post(t)
            if !covers { p.cover = nil }
            p.records = []
            p.draftID = nil
            p.sharing = nil
            p.frozen = nil
            d.targets[k].sent = p
        }
    }

    /// 跟随标题和正文 (朋友圈) / 恢复共用文案: platform `id` goes out with the draft's caption again.
    func shareCaption(_ pid: UUID, _ id: UUID) {
        updateDraft(pid, id) { d in
            if let t = d.targets.firstIndex(where: { $0.id == id }), !d.targets[t].frozen { d.targets[t].caption = nil }
        }
    }

    /// The style a platform's newest post was given (its 比例 starts that platform's next post).
    func startingStyle(_ pl: Platform) -> FrameStyle? { settings.lastStyles?[pl.rawValue] }

    /// 应用 in a platform's style editor: the look on its draft and every draft sharing its look, the 比例 on this
    /// platform (`Project.putLook`), with its single-photo colors and positions. `own`: 这条单独调 turned on or off first.
    /// `join`: 设为项目共用样式, the draft shares the look again with what single photos set put together
    /// (`Project.join`). The platform's next post starts from this 比例, and a project's first drafts from this look.
    func setPostStyle(_ pid: UUID, _ id: UUID, _ style: FrameStyle, looks: [String: MarkLook]?, places: [String: MarkPlacement]?,
                      marks: [String: PhotoMark]? = nil, frames: [String: FrameStyle]? = nil, facts: [String: ManualFields]? = nil,
                      own: Bool? = nil, join: Bool = false, follow: Set<MarkField> = [], followFrame: Bool = false) {
        var platform: Platform?
        update(pid) { p in
            guard let k = p.draftIndex(of: id) else { return }
            if join { p.join(id) } else if let own { p.drafts[k].ownStyle = own ? true : nil }
            platform = p.drafts[k].target(id)?.platform
            p.putLook(style, looks: looks, places: places, marks: marks, frames: frames, facts: facts, on: id,
                      photoSettings: !join, follow: follow, followFrame: followFrame)
        }
        if let platform { remember(style, for: platform) }
    }

    /// Records the style a platform's post was just given, for that platform's next post, the look for the first
    /// drafts of a project, and the watermark for its 用法.
    func remember(_ style: FrameStyle, for pl: Platform) {
        var last = settings.lastStyles ?? [:]
        last[pl.rawValue] = style.addsSomething ? style.withoutFacts : nil
        settings.lastStyles = last.isEmpty ? nil : last
        var look = style.withoutFacts
        look.canvas = nil
        settings.lastLook = look.addsSomething ? look : nil
        var mark = style.mark
        if mark.source == nil { mark.source = settings.signature.source }
        if mark.sign, let key = mark.templateID {
            var byUse = settings.markByUse ?? [:]
            byUse[key] = mark
            settings.markByUse = byUse
        }
    }

    /// The parts of one photo's own look that 调整此张 writes back.
    enum PhotoPart { case mark, frame, facts, shape }

    /// 调整此张: what photo `photo` sets its own way, on the draft of platform `id` and the drafts sharing its look, each
    /// taking only what was changed there on its own record (`Project.setPhotoLook`): its watermark's size and position
    /// (from `mark`, `changed`; none of its own after 复原, `reverted`), its frame (`FrameStyle.frameOnly`, nil: the
    /// draft's), its facts field by field (as typed, against what the editor opened on and the draft's), and its 比例
    /// (this platform's). Only `parts` are written.
    func setPhotoLook(_ pid: UUID, _ id: UUID, photo: String, mark: MarkSettings, changed: Set<MarkField>, reverted: Bool,
                      frame: FrameStyle?, facts: (typed: ManualFields, opened: ManualFields, base: ManualFields),
                      shape: CanvasSpec.Kind?, parts: Set<PhotoPart>) {
        update(pid) { p in
            p.setPhotoLook(on: id, photo: photo, mark: parts.contains(.mark) ? (mark, changed, reverted) : nil,
                           frame: frame, setsFrame: parts.contains(.frame), facts: parts.contains(.facts) ? facts : nil,
                           shape: shape, setsShape: parts.contains(.shape))
        }
    }

    /// Deletes platform `id` from its draft (a draft left with none goes too), or the whole draft (a draft's id).
    func deletePost(_ pid: UUID, _ id: UUID) {
        deletePosts(pid, [id])
    }

    /// What a delete took away (`deletePosts`), to put back with 撤销 (`putBack`).
    struct Removal {
        struct Part {
            var pid: UUID
            /// Where the draft stood, and the draft as it was.
            var index: Int
            var draft: Draft
            /// Its platforms that went.
            var gone: [UUID]
        }
        var parts: [Part] = []
        /// Platforms kept because they are still going out.
        var kept = 0

        mutating func add(_ other: Removal) {
            parts += other.parts
            kept += other.kept
        }
    }

    @discardableResult
    func deletePosts(_ pid: UUID, _ ids: Set<UUID>, unsentOnly: Bool = false) -> Removal {
        var r = Removal()
        update(pid) { p in
            for k in p.drafts.indices {
                let d = p.drafts[k]
                let whole = ids.contains(d.id)
                let asked = d.targets.filter { whole || ids.contains($0.id) }
                guard !asked.isEmpty else { continue }
                r.kept += asked.filter(\.isActive).count
                let gone = asked.filter { !$0.isActive && (!unsentOnly || $0.isDraft) }.map(\.id)
                guard !gone.isEmpty else { continue }
                r.parts.append(Removal.Part(pid: p.id, index: k, draft: d, gone: gone))
                p.drafts[k].targets.removeAll { gone.contains($0.id) }
            }
            p.drafts.removeAll { $0.targets.isEmpty }
        }
        return r
    }

    func putBack(_ r: Removal) {
        for part in r.parts {
            update(part.pid) { p in
                if let i = p.drafts.firstIndex(where: { $0.id == part.draft.id }) {
                    for (n, t) in part.draft.targets.enumerated() where part.gone.contains(t.id) && p.drafts[i].target(t.id) == nil {
                        p.drafts[i].targets.insert(t, at: min(n, p.drafts[i].targets.count))
                    }
                } else {
                    var d = part.draft
                    d.targets.removeAll { !part.gone.contains($0.id) }
                    p.drafts.insert(d, at: min(part.index, p.drafts.count))
                }
            }
        }
    }

    nonisolated static func whyNotSend(_ post: Post, in p: Project, blocked: Bool) -> String? {
        let pl = post.platform.label
        if blocked { return "修改保存不了，暂不能发布" }
        if post.isActive { return "\(pl)正在发布或定时中" }
        if post.wentOut {
            if post.isClip && post.platform == .mo { return "朋友圈的文案已复制；要再发，请先创建副本" }
            return post.platform == .mo ? "朋友圈已存入相簿；要再发，请先创建副本" : "\(pl)已发布；要再发，请先创建副本"
        }
        if let warning = post.bodyCount?.warning { return warning }
        // A 发布稿 of 发布 → 新建 took its photos from the album: there is no project to speak of.
        let place = p.inbox == true ? "相册" : "项目"
        // A video goes out as it is: it must still be in the project (the 发布稿 holds no photos).
        if let clip = post.clip {
            return p.item(clip)?.isVideo == true ? nil : "视频已不在\(place)里"
        }
        if post.isVideo {
            let e = VideoEdit.of(post)
            let photos = e.slides(from: post.ids).map(\.photo)
            if photos.isEmpty { return "视频里没有照片" }
            let gone = Set(photos.filter { p.item($0) == nil }).count
            if gone > 0 { return "视频里有 \(gone) 张照片已不在\(place)里" }
            if photos.contains(where: { p.item($0)?.isVideo == true }) { return "视频的照片里混着视频，先在编辑视频里移除" }
            if !p.isRemote && e.songMissing { return "未找到视频的音乐「\(e.songTitle ?? "")」，请在「编辑视频」中重新选择" }
            return nil
        }
        if let a = post.article {
            let gone = a.photos.filter { p.item($0) == nil }.count
            if gone > 0 { return "文章有 \(gone) 张照片已不在\(place)里" }
            if post.platform == .xhs {
                if a.photos.isEmpty { return "小红书至少要一张图：先选封面" }
                if a.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && a.words.isEmpty { return "文章还没有内容" }
                return nil
            }
            if a.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "\(pl)文章还没有标题" }
            if a.words.isEmpty && a.photos.isEmpty { return "文章还没有正文" }
            return nil
        }
        if post.platform == .sph { return "视频号只发视频" }
        if post.platform == .x || post.platform == .wx, !post.isArticle,
           let d = p.draft(of: post.id), let t = d.target(post.id) {
            let picked = Set(t.picks)
            let n = d.ids.filter { picked.contains($0) }.count
            if n > post.platform.limit { return "\(pl)一条最多 \(post.platform.limit) 张，这条选了 \(n) 张，先在选图里去掉多的" }
        }
        let ids = post.ids.prefix(post.platform.limit)
        if ids.isEmpty { return "\(pl)没有照片" }
        let gone = ids.filter { p.item($0) == nil }.count
        if gone > 0 { return "\(pl)有 \(gone) 张照片已不在\(place)里" }
        if ids.contains(where: { p.item($0)?.isVideo == true }) { return "\(pl)的照片里混着视频，先在选图里去掉" }
        return nil
    }

    func whyNotSend(_ post: Post, in p: Project) -> String? { Store.whyNotSend(post, in: p, blocked: saveBlocked) }

    /// 创建副本（做另一个版本）: a new draft with the same photos, order, caption, platforms, 比例 and look, right after the
    /// original, nothing sent yet. It keeps a look of its own (这条单独调): it is there to be another version. Returns the
    /// copy's platform matching `id` (or its first).
    @discardableResult
    func duplicatePost(_ pid: UUID, _ id: UUID) -> UUID? {
        guard let old = project(pid)?.draft(of: id) else { return nil }
        var copy = old
        copy.id = UUID()
        copy.created = Date()
        copy.ownStyle = true
        var same: UUID?
        for k in copy.targets.indices {
            let was = copy.targets[k].id
            copy.targets[k].id = UUID()
            copy.targets[k].records = []
            copy.targets[k].created = Date()
            // The song's name as remembered, even when its file is gone (then the copy is not sent silent either).
            MusicStore.setChoiceName(MusicStore.choiceName(for: was), for: copy.targets[k].id)
            if was == id { same = copy.targets[k].id }
        }
        update(pid) { p in
            let at = (p.drafts.firstIndex { $0.id == old.id } ?? p.drafts.count - 1) + 1
            p.drafts.insert(copy, at: min(at, p.drafts.count))
        }
        return same ?? copy.targets.first?.id
    }

    nonisolated static func caption(_ c: Caption, for pl: Platform) -> Caption {
        guard pl == .mo else { return c }
        let text = [c.title, c.body].filter { !$0.isEmpty }.joined(separator: "\n")
        return Caption(note: c.note, title: "", body: text, tags: [], generatedBy: c.generatedBy)
    }

    func setRecord(_ r: PubRecord, post id: UUID, pid: UUID) {
        updatePost(pid, id, allowOfflineRemote: true) { post in
            if let i = post.records.firstIndex(where: { $0.id == r.id }) { post.records[i] = r } else { post.records.insert(r, at: 0) }
        }
        // Keep the interrupted-upload receipt until its failure is on disk, including after a relaunch.
        if r.failed, r.way == .server, PhotoUploadReceipt.read(r.id) != nil, flush() {
            try? PhotoUploadReceipt.clear(r.id)
        }
    }

    /// Replaces a transient `.uploading` record (e.g. when resuming an interrupted chunked upload under its prior `jobId`).
    func replaceRecord(oldId: String, with r: PubRecord, post id: UUID, pid: UUID) {
        updatePost(pid, id, allowOfflineRemote: true) { post in
            post.records.removeAll { $0.id == oldId || $0.id == r.id }
            post.records.insert(r, at: 0)
        }
    }

    var unsettledRecords: [(pid: UUID, post: UUID, record: PubRecord)] {
        var out: [(pid: UUID, post: UUID, record: PubRecord)] = []
        let since = Date().addingTimeInterval(-2 * 86400)
        for p in allProjects {
            for d in p.drafts {
                for t in d.targets {
                    for r in t.records where !r.active && r.at > since
                        && r.platforms.values.contains(where: {
                            ($0.state == .failed && ($0.message ?? "").contains("没了回音"))
                                || ($0.state == .needsUser && ($0.message ?? "").hasPrefix("没核实到"))
                        }) {
                        out.append((pid: p.id, post: t.id, record: r))
                    }
                }
            }
        }
        return out
    }

    /// Records of the last two days that failed on a 发布机 (not taken back): asked about once more when the app opens, in
    /// case the post went out later all the same (`StatusSync.refreshAll`).
    var recentFailedRecords: [(pid: UUID, post: UUID, record: PubRecord)] {
        var out: [(pid: UUID, post: UUID, record: PubRecord)] = []
        let since = Date().addingTimeInterval(-2 * 86400)
        for p in allProjects {
            for d in p.drafts {
                for t in d.targets {
                    for r in t.records where r.local != true && r.failed && r.at > since
                        && r.platforms.values.contains(where: { $0.state == .failed && !$0.takenBack }) {
                        out.append((pid: p.id, post: t.id, record: r))
                    }
                }
            }
        }
        return out
    }

    /// Every record still waiting on the publishing Mac, with the platform (post) it belongs to.
    var activeRecords: [(pid: UUID, post: UUID, record: PubRecord)] {
        if let cachedActiveRecords { return cachedActiveRecords }
        var out: [(pid: UUID, post: UUID, record: PubRecord)] = []
        for p in allProjects {
            for d in p.drafts {
                for t in d.targets {
                    for r in t.records where r.active { out.append((pid: p.id, post: t.id, record: r)) }
                }
            }
        }
        cachedActiveRecords = out
        return out
    }
}

enum MyJobs {
    nonisolated(unsafe) static var byPublisher: [String: Set<String>] = [:]
    /// Records from before `publisher` was kept, and 朋友圈, went to the token built into the app.
    static let legacy = "legacy"

    static func ids(for publisher: String?) -> Set<String> {
        byPublisher[publisher ?? legacy] ?? []
    }
}
