#if DEBUG
import AVFoundation
import Photos
import SwiftUI
import UIKit

/// Debug builds only. Launched with `-pfDemo -pfRoute <screen>`, builds a sample project from the
/// photo library and opens one screen, so the simulator can take screenshots without taps.
enum DemoSeed {
    static let args = ProcessInfo.processInfo.arguments
    static var enabled: Bool { args.contains("-pfDemo") }
    static var route: String {
        guard let i = args.firstIndex(of: "-pfRoute"), i + 1 < args.count else { return "home" }
        return args[i + 1]
    }

    /// The 音乐图集 demo's song in the music folder: 30 s, a tone stepping up every 3 s (written once).
    static func albumSong() -> URL? {
        let url = MusicStore.dir.appendingPathComponent("演示配乐.wav")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let rate = 22050, count = rate * 30
        var data = Data()
        func le<T: FixedWidthInteger>(_ v: T) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); le(UInt32(36 + count * 2)); data.append(contentsOf: Array("WAVEfmt ".utf8))
        le(UInt32(16)); le(UInt16(1)); le(UInt16(1)); le(UInt32(rate)); le(UInt32(rate * 2)); le(UInt16(2)); le(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); le(UInt32(count * 2))
        data.reserveCapacity(data.count + count * 2)
        for i in 0..<count {
            let t = Double(i) / Double(rate)
            le(Int16(sin(2 * .pi * (330 + 55 * Double(Int(t / 3) % 6)) * t) * 6000))
        }
        return (try? data.write(to: url)) != nil ? url : nil
    }

    static func `is`(_ name: String) -> Bool { enabled && route == name }

    /// Demo runs draw the name builds before 95 had by default when none is typed, so their pictures and the tests on them
    /// stay as they were; `-pfNewUser` leaves it as a new install has it (none).
    @MainActor static func nameSignature(_ store: Store) {
        guard enabled, !args.contains("-pfNewUser"),
              store.settings.signature.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        store.settings.signature.text = SignatureSettings.earlierName
    }

    static var previewViewport: CGSize? {
        guard enabled, args.contains("-pfPreviewFolder"), let index = args.firstIndex(of: "-pfPreviewViewport"),
              index + 2 < args.count, let width = Int(args[index + 1]), let height = Int(args[index + 2]),
              width > 0, height > 0 else { return nil }
        return CGSize(width: width, height: height)
    }
    /// `-pfFakeLive`: every demo photo counts as a Live Photo (the generated ones are stills), for the Live controls.
    static var fakeLive: Bool { enabled && args.contains("-pfFakeLive") }
    /// `-pfLiveSlow`: a Live preview's frames drawn about as slowly as on a phone (50 ms each), to see playing while the
    /// frames are still being drawn.
    static var liveSlow: Bool { enabled && args.contains("-pfLiveSlow") }

    /// `-pfRelay <url> -pfRelayToken <token>`: a relay started on this Mac for a test (relay.py on 127.0.0.1), to see a
    /// 发布稿 leave the app. Demo runs never reach the real relay: anything but this Mac is refused.
    static var testRelay: RelayConfig? {
        guard enabled, let i = args.firstIndex(of: "-pfRelay"), i + 1 < args.count, let url = URL(string: args[i + 1]),
              ["127.0.0.1", "localhost"].contains(url.host ?? ""),
              let j = args.firstIndex(of: "-pfRelayToken"), j + 1 < args.count else { return nil }
        return RelayConfig(url: url, token: args[j + 1])
    }

    static var lanPublishers: Bool { enabled && UserDefaults.standard.bool(forKey: "pfLANPublisher") }

    static var relayTwins: Bool { enabled && lanPublishers && UserDefaults.standard.bool(forKey: "pfRelayTwin") }

    /// `-pfAwayFromLAN YES` (with `-pfLANPublisher YES`): a 发布机 paired on this Wi-Fi network is not asked on it, as if the
    /// phone were away from home, so a simulator next to the iPad goes the way chosen for that (phone → 自建服务器 → iPad).
    static var awayFromLAN: Bool { enabled && lanPublishers && UserDefaults.standard.bool(forKey: "pfAwayFromLAN") }

    /// `-pfPairRelay <url>`: where 添加发布机 pairs in a demo run, a relay a test started on this Mac (anything else is
    /// refused). The pairing is kept in memory only (`PublisherBook`, `PublisherKeychain`).
    static var pairRelay: URL? {
        guard enabled, let i = args.firstIndex(of: "-pfPairRelay"), i + 1 < args.count, let url = URL(string: args[i + 1]),
              ["127.0.0.1", "localhost"].contains(url.host ?? "") else { return nil }
        return url
    }

    @MainActor
    private static func seedPublishers() {
        var seeded = false
        for (i, a) in args.enumerated() where a == "-pfSeedPublisher" && i + 1 < args.count {
            guard let d = args[i + 1].data(using: .utf8),
                  let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: String],
                  let relay = o["relay"].flatMap(URL.init(string:)), ["127.0.0.1", "localhost"].contains(relay.host ?? ""),
                  let pub = o["publisher"], let token = o["token"] else { continue }
            // "pin": one paired on the Wi-Fi network (an iPad at home), for a run where it is not reached that way.
            let p = PairedPublisher(publisher: pub, name: o["name"] ?? "发布机", relay: relay, device: o["device"] ?? "",
                                    deviceName: "iPhone", paired: Date(), pin: o["pin"], kind: o["kind"])
            if PublisherBook.shared.add(p, token: token) { seeded = true }
        }
        if seeded { Machine.shared.reset() }
    }

    static var caption: Caption { home ? homeCaption : tripCaption }
    static let tripCaption = Caption(note: "两组风景照", title: "林间小路，一天走过两个季节",
                                     body: "两组风景照，一组是树叶，一组是雪。试试把它们放在同一个相册里。",
                                     tags: ["林间小路", "旅行", "胶片"])

    static var home: Bool { enabled && args.contains("-pfDemoHome") }
    static let homeCaption = Caption(note: "午后的练习", title: "午后练习，纸上的颜色",
                                     body: "用几张彩纸练习构图，看看不同颜色在光线下的变化。",
                                     tags: ["午后的光", "构图", "静物", "生活碎片"], generatedBy: "ChatGPT")

    /// The route is taken once per launch. `run` hangs off the root view's `.task`, which starts again whenever
    /// the root reappears, e.g. after a full-screen UIKit presentation (the style editor's demo route) closes.
    @MainActor private static var started = false

    @MainActor
    static func run(store: Store, library: PhotoLibrary, router: Router) async {
        DebugProbe.start(args)
        if args.contains("-pfOpenMusic"), !enabled, !started {
            started = true
            for p in store.projects {
                guard let d = p.drafts.first(where: \.isMusic), let t = d.target(on: .dy) ?? d.targets.first,
                      let post = p.post(t.id) else { continue }
                router.open(p.id, post: post)
                break
            }
            return
        }
        // `-pfLiveReport`, without `-pfDemo`: only reads the Live Photos of this device and writes a report (LiveReport); the
        // projects are not touched.
        #if !targetEnvironment(macCatalyst)
        if args.contains("-pfLiveReport"), !enabled, !started {
            started = true
            if !library.canRead { await library.requestAccess() }
            if library.canRead { await LiveReport.run(library: library) }
            return
        }
        // `-pfLiveSoundCheck`, without `-pfDemo`: plays the newest Live Photo with a sound, as the preview does, and logs
        // its level (LiveReport.sound); the projects are not touched.
        if args.contains("-pfLiveSoundCheck"), !enabled, !started {
            started = true
            if !library.canRead { await library.requestAccess() }
            if library.canRead { await LiveReport.sound(library: library) }
            return
        }
        #endif
        // `-pfSpaceOriginFolder <dir>` + `-pfSpaceOriginSeed <name>`: seed a file-backed project (Mac Catalyst test).
        if !started, let fidx = args.firstIndex(of: "-pfSpaceOriginFolder"), fidx + 1 < args.count {
            started = true
            let folder = URL(fileURLWithPath: args[fidx + 1], isDirectory: true)
            let projectName: String = {
                if let nidx = args.firstIndex(of: "-pfSpaceOriginSeed"), nidx + 1 < args.count { return args[nidx + 1] }
                return folder.lastPathComponent
            }()
            for old in store.projects { store.deleteProject(old.id) }
            let scanned = PhotoFiles.scanPictures(in: [folder])
            let items = PhotoFiles.shared.addScanned(scanned, roots: [folder])
            if !items.isEmpty {
                // As an import does: sizes, dates and video lengths are read in after a big batch.
                let pid = store.createProject(name: projectName, items: items)
                let unread = items.filter { $0.w == 0 || $0.h == 0 }.map(\.id)
                if !unread.isEmpty { PhotoFiles.shared.enrich(projectID: pid, ids: unread, store: store) }
            }
            router.tab = .projects
            SpaceSync.shared.wake()
            SpaceOriginService.shared.refreshRunningState()
            return
        }
        // `-pfSpaceOriginSeed <projectName>` / `-pfSpaceViewerOnly`: automated 2-simulator cross-device E2E test hooks.
        if !started, let idx = args.firstIndex(of: "-pfSpaceOriginSeed"), idx + 1 < args.count {
            started = true
            let projectName = args[idx + 1]
            #if !targetEnvironment(macCatalyst)
            if !library.canRead { await library.requestAccess() }
            #endif
            // Remove older scratch projects so origin starts with a clean deterministic project.
            for old in store.projects { store.deleteProject(old.id) }
            let opts = PHFetchOptions()
            opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            opts.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
            let fetched = PHAsset.fetchAssets(with: opts)
            // `-pfSpaceOriginCount <n>`: how many of the newest photos (8 unless said), for a long swipe through them.
            let count: Int = {
                if let cidx = args.firstIndex(of: "-pfSpaceOriginCount"), cidx + 1 < args.count, let n = Int(args[cidx + 1]) { return n }
                return 8
            }()
            var picked: [PHAsset] = []
            for k in 0..<min(count, fetched.count) { picked.append(fetched.object(at: k)) }
            // 「郊游|远足」: several projects, the photos dealt out among them in turn (for picking which are shared).
            let names = projectName.split(separator: "|").map(String.init)
            for (n, name) in names.enumerated() {
                let mine = picked.enumerated().filter { $0.offset % names.count == n }.map(\.element)
                guard !mine.isEmpty else { continue }
                let pid = store.createProject(name: name, assets: mine)
                // A collection of three, for 存入相簿 of a whole collection on the other device (CrossDeviceUITests 4b).
                if n == 0, let items = store.project(pid)?.items {
                    _ = store.addCollection(pid, name: "跨设备合集", ids: items.prefix(3).map(\.id))
                }
            }
            router.tab = .projects
            SpaceSync.shared.wake()
            SpaceOriginService.shared.refreshRunningState()
            return
        }
        if !started, args.contains("-pfSpaceViewerOnly") {
            started = true
            SpaceSync.shared.clearPendingEdits()
            for old in store.projects { store.deleteProject(old.id) }
            for old in store.remoteProjects { store.removeRemoteProject(old.id) }
            RemoteMediaCache.shared.clearAll()
            seedPublishers()
            router.tab = .projects
            SpaceSync.shared.wake()
            return
        }
        // `-pfPreviewFolder <dir>`: a 发布 → 新建 发布稿 of the photos in <dir>/xhs on 小红书 (`-pfRoute preview-xhs`;
        // upright and sideways mixed) or of <dir>/mo on 朋友圈 (`preview-mo`), in file order, opened. Files, not the
        // photo library: the same run on the Mac.
        if enabled, !started, let i = args.firstIndex(of: "-pfPreviewFolder"), i + 1 < args.count {
            started = true
            if let inbox = store.inbox { store.deleteProject(inbox.id) }
            let folder = URL(fileURLWithPath: args[i + 1], isDirectory: true)
            if route == "preview-clip" || route == "preview-clip-pending" {
                let files = PhotoFiles.scanPictures(in: [folder]).filter(\.isVideo)
                guard var clip = PhotoFiles.shared.addScanned(files, roots: [folder]).first else { return }
                if route == "preview-clip-pending" {
                    clip.w = 0
                    clip.h = 0
                    clip.duration = 0
                }
                if let made = store.newVideoPost(item: clip, platforms: [.dy]), let post = store.project(made.pid)?.post(made.id) {
                    router.open(made.pid, post: post)
                }
                return
            }
            let moments = route == "preview-mo"
            let root = folder.appendingPathComponent(moments ? "mo" : "xhs")
            let photos = PhotoFiles.scanPictures(in: [root])
            let items = PhotoFiles.shared.addScanned(route == "preview-single" ? Array(photos.suffix(1)) : photos, roots: [root])
            if route == "body-limit", let body = ProcessInfo.processInfo.environment["PUBFLOW_TEST_BODY"] {
                seedPublishers()
                guard let made = store.newPhotoPost(items: items, platforms: [.xhs]) else { return }
                store.updatePost(made.pid, made.id) { $0.caption = Caption(title: tripCaption.title, body: body) }
                if let post = store.project(made.pid)?.post(made.id) { router.open(made.pid, post: post) }
                return
            }
            if route == "article-marks" {
                seedPublishers()
                store.settings.signature = SignatureSettings(text: SignatureSettings.earlierName)
                store.settings.publishQuality = .original
                let project = store.createProject(name: "长文配图", items: items)
                let ids = items.map(\.id)
                let collection = store.addCollection(project, name: "林间小路", ids: ids)
                store.updateColl(project, collection) { album in
                    album.style = FrameStyle.from(look: .white, sign: true, stock: "")
                }
                guard let article = store.addArticle(project, cid: collection, photos: ids, handPicked: true, platforms: [.wx]) else { return }
                store.updateDraft(project, article) { draft in
                    draft.article?.title = tripCaption.title
                    // The watermark path submits a full note at the limit.
                    let words = String(repeating: tripCaption.body, count: 26)
                    draft.article?.blocks[0] = .text(String(words.prefix(1000)))
                    draft.mirrorArticle()
                }
                if let post = store.project(project)?.post(article) { router.open(project, post: post) }
                return
            }
            if let made = store.newPhotoPost(items: items, platforms: [moments ? .mo : .xhs]),
               let post = store.project(made.pid)?.post(made.id) {
                if route == "preview-platforms" {
                    store.updateDraft(made.pid, made.id) {
                        $0.caption = Caption(title: "山里的秋天", body: "沿着山路走到湖边\n风一吹，叶子落在水面上\n天黑之前再走一圈。", tags: ["秋天", "红枫", "银杏"])
                    }
                    for platform in Platform.photo where platform != .xhs {
                        store.addTarget(made.pid, to: made.id, platform: platform)
                    }
                }
                if route == "preview-music" || route == "preview-music-wide" {
                    let slides = items.reversed().prefix(8).map(\.id)
                    guard let target = store.addMusicVideo(made.pid, cid: nil, photos: slides, song: nil, platforms: [.dy]) else { return }
                    store.updatePost(made.pid, target) { $0.videoEdit?.aspect = route == "preview-music" ? .r9x16 : .r16x9 }
                    if let music = store.project(made.pid)?.post(target) { router.open(made.pid, post: music) }
                } else {
                    router.open(made.pid, post: post)
                }
            }
            return
        }
        guard enabled, !started else { return }
        // `-pfMarkKit <folder>`: install a 水印套件 from a folder on the Mac (mark_to_app.py --dry) and make it the
        // signature, for UI tests of the 标识 panel.
        if let i = args.firstIndex(of: "-pfMarkKit"), i + 1 < args.count,
           let kit = try? MarkKits.install(from: URL(fileURLWithPath: args[i + 1])) {
            store.settings.signature.kit = kit.id
        }
        #if targetEnvironment(macCatalyst)
        // The Mac version reads files, not the Photos app: a demo run never asks for the library (and has no photos of
        // its own to seed from it).
        guard !started else { return }
        started = true
        seedPublishers()
        if store.projects.isEmpty { return }
        #else
        if !library.canRead { await library.requestAccess() }
        guard library.canRead, !started else { return }
        started = true
        seedPublishers()
        #endif
        // `-pfFreshInbox`: the 发布稿 made on 发布 → 新建 by earlier runs are gone, so a path test starts as on a new phone
        // (PathTests; their records point at test relays that are no longer there and would stay 发布中).
        if args.contains("-pfFreshInbox"), let inbox = store.inbox { store.deleteProject(inbox.id) }
        if args.contains("-pfSaveRecent") {
            for (taken, color) in [((2019, 6, 1), UIColor.systemTeal), ((2020, 1, 1), UIColor.systemRed)] {
                let size = CGSize(width: 600, height: 450)
                let image = UIGraphicsImageRenderer(size: size).image { ctx in
                    color.setFill()
                    ctx.fill(CGRect(origin: .zero, size: size))
                }
                guard let data = image.jpegData(compressionQuality: 0.8),
                      let date = DateComponents(calendar: .current, year: taken.0, month: taken.1, day: taken.2, hour: 10).date
                else { continue }
                _ = try? await library.save([data], album: nil, dates: [date])
                // Added one after the other, so 最近添加 has them in a known order.
                try? await Task.sleep(for: .seconds(1.2))
            }
        }
        #if !targetEnvironment(macCatalyst)
        if store.projects.isEmpty {
            var assets: [PHAsset] = []
            let o = PHFetchOptions()
            o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
            // The themed demo leaves out the sample photos every new simulator comes with (years old): only what was added.
            if home { o.predicate = NSPredicate(format: "creationDate > %@", Date().addingTimeInterval(-86400 * 60) as NSDate) }
            PHAsset.fetchAssets(with: .image, options: o).enumerateObjects { a, _, _ in assets.append(a) }
            guard assets.count >= 8 else { return }
            // 林间小路, 山间小湖, 草地, 河湾
            let places: [(Double, Double)] = [(41.00, 110.00), (42.00, 111.00), (43.00, 112.00), (44.00, 113.00)]
            let base = DateComponents(calendar: .current, year: 2025, month: 9, day: 28, hour: 9).date ?? Date()
            var items: [PItem] = []
            for (i, a) in assets.enumerated() {
                let g = min(places.count - 1, i * places.count / assets.count)
                let d = base.addingTimeInterval(Double(g) * 86400 * 1.5 + Double(i) * 600)
                items.append(PItem(id: a.localIdentifier, w: a.pixelWidth, h: a.pixelHeight, date: d,
                                   lat: places[g].0 + Double(i % 3) * 0.004, lon: places[g].1))
            }
            if home { for i in items.indices { items[i].lat = nil; items[i].lon = nil } }
            let pid = store.createProject(name: home ? "日常" : "远足", items: items)
            let first = home ? Array(items.prefix(8).map(\.id)) : Array(items.prefix(items.count / places.count).map(\.id))
            let cid = store.addCollection(pid, name: home ? "午后的光" : "林间小路", ids: first)
            store.updateColl(pid, cid) { c in
                c.look = .film
                c.sign = true
                c.stock = "Kodak Portra 400"
                c.caption = Self.caption
            }
            try? await Task.sleep(for: .seconds(5))
        }
        #endif
        // The seeded project, even after tests have made newer ones.
        guard var p = store.projects.first(where: { $0.name == (home ? "日常" : "远足") }) ?? store.projects.first else { return }
        if args.contains("-pfMoreProjects") {
            let names = ["山间小湖", "草地", "河湾", "河畔公园", "山谷"]
            let n = max(1, p.items.count / names.count)
            for (i, name) in names.enumerated() where !store.projects.contains(where: { $0.name == name }) {
                _ = store.createProject(name: name, items: Array(p.items.dropFirst(i * n).prefix(n)))
            }
        }
        // `-pfBoardMix` on the Mac: a project seeded from a folder (`-pfSpaceOriginFolder`) has no collection yet; give it
        // the demo's, so the project's 发布稿 (`-pfSent`) are made there too.
        let albumPhotos = args.firstIndex(of: "-pfAlbumPhotos").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil }
        if args.contains("-pfBoardMix"), p.collections.isEmpty {
            let photos = p.items.filter { !$0.isVideo }.prefix(albumPhotos ?? 8).map(\.id)
            _ = store.addCollection(p.id, name: "林间小路", ids: Array(photos))
            p = store.project(p.id) ?? p
        }
        // Projects that tests made pile up newest first; keep the demo project where every test looks for it.
        store.moveToFront(p.id)
        let cid = p.collections.first?.id
        // Saved templates (我的模板) start empty, unless a test reopens what it saved (`-pfKeepStyle`).
        let keep = args.contains("-pfKeepStyle")
        if !keep {
            store.settings.savedStyles = nil
            store.settings.savedMarks = nil
            store.settings.markByUse = nil
        }
        // No flags or stars left from earlier runs. `-pfStars` marks the first collection's 2nd, 4th and 6th photos:
        // 3 stars; 5 stars and a flag; a flag alone.
        store.update(p.id) { proj in
            // Drafts made from the project's photos are left by tests; the 发布 tab would list every one. So are the
            // collections TourTests makes (测试合集), which pile up until the viewer's 合集 menu has to scroll.
            proj.drafts.removeAll { $0.cid == nil && $0.isDraft }
            #if !targetEnvironment(macCatalyst)
            // `-pfBigClip`: the longest one instead (a large one added to the simulator for a test).
            let videos = PHAsset.fetchAssets(with: .video, options: nil)
            var demoVideo = videos.firstObject
            if args.contains("-pfBigClip") { videos.enumerateObjects { a, _, _ in if a.duration > (demoVideo?.duration ?? 0) { demoVideo = a } } }
            if let v = demoVideo, proj.item(v.localIdentifier) == nil {
                let last = proj.items.compactMap(\.date).max() ?? Date()
                proj.items.append(PItem(id: v.localIdentifier, w: v.pixelWidth, h: v.pixelHeight, date: last.addingTimeInterval(86400),
                                        lat: 42.00, lon: 111.00, duration: max(v.duration, 0)))
            }
            #endif
            proj.collections.removeAll { $0.name == "测试合集" }
            // Stitches FlowTests made inside the first collection (the project keeps them, like the ones made there).
            let stitches = Set(proj.items.filter(\.isStitch).map(\.id))
            if !proj.collections.isEmpty { proj.collections[0].ids.removeAll { stitches.contains($0) } }
            for i in proj.items.indices {
                proj.items[i].flag = nil
                proj.items[i].rating = nil
            }
            guard args.contains("-pfStars"), let ids = proj.collections.first?.ids else { return }
            let marks: [(at: Int, stars: Int, flag: Bool)] = [(1, 3, false), (3, 5, true), (5, 0, true)]
            for m in marks where ids.indices.contains(m.at) {
                guard let i = proj.items.firstIndex(where: { $0.id == ids[m.at] }) else { continue }
                proj.items[i].rating = m.stars == 0 ? nil : m.stars
                proj.items[i].flag = m.flag ? true : nil
            }
        }
        p = store.project(p.id) ?? p
        // Every demo run starts from the same caption and three drafts (all of the collection on 小红书 and 抖音,
        // four photos on 朋友圈), each in the demo look (135 胶片 with the signature), whatever earlier runs did, so
        // tests can rely on them. `-pfKeepStyle` keeps the drafts a test styled, to reopen them.
        if let c = p.collections.first {
            store.updateColl(p.id, c.id) { cc in
                cc.look = home ? .none : .film
                cc.sign = !home
                cc.stock = home ? "" : "Kodak Portra 400"
                cc.style = nil
                cc.photoMarkLooks = nil
                cc.caption = args.contains("-pfNoteOnly") ? Caption(note: Self.caption.note) : Self.caption
            }
            let look = home ? FrameStyle.from(look: .none, sign: false, stock: "")
                : FrameStyle.from(look: .film, sign: true, stock: "Kodak Portra 400")
            if args.contains("-pfPrivatePlace"), let first = c.ids.first {
                PhotoInfoCache.shared.store(PhotoInfo(place: "中国 示例酒店"), for: first)
            }
            let have = Set(p.posts(of: c.id).filter(\.isDraft).map(\.platform))
            let seeded: Set<Platform> = home ? [.xhs, .dy, .x] : [.xhs, .mo, .dy]
            if !keep || have != seeded {
                store.update(p.id) { $0.drafts.removeAll { $0.cid == c.id } }
                store.addPosts(p.id, cid: c.id, picks: home ? [(.xhs, c.ids), (.dy, c.ids), (.x, Array(c.ids.prefix(4)))]
                    : [(.xhs, c.ids), (.mo, Array(c.ids.prefix(4))), (.dy, c.ids)])
                for post in store.project(p.id)?.posts(of: c.id) ?? [] {
                    store.updatePost(p.id, post.id) { d in
                        d.style = look
                        d.photoMarkLooks = nil
                        d.photoMarkPlaces = nil
                        d.photoShapes = nil
                        d.photoMarks = nil
                        d.photoFrames = nil
                        d.ownStyle = nil
                    }
                }
            }
            if !keep {
                store.settings.lastStyles = Dictionary(uniqueKeysWithValues: Platform.allCases.map { ($0.rawValue, look) })
                store.settings.lastLook = look
            }
            p = store.project(p.id) ?? p
        }
        if home, args.contains("-pfDemoDone"), let c = p.collections.first {
            let when = Calendar.current.date(bySettingHour: 20, minute: 0, second: 0, of: Date().addingTimeInterval(86400)) ?? Date()
            let f = DateFormatter()
            f.locale = Locale(identifier: "zh_CN")
            f.dateFormat = "M月d日 HH:mm"
            store.update(p.id) { proj in
                for i in proj.drafts.indices where proj.drafts[i].cid == c.id {
                    for k in proj.drafts[i].targets.indices {
                        let pl = proj.drafts[i].targets[k].platform
                        let st: PubPlatform? = pl == .xhs ? PubPlatform(state: .done)
                            : pl == .dy ? PubPlatform(state: .scheduled, message: "平台定时 · " + f.string(from: when)) : nil
                        guard let st else { continue }
                        proj.drafts[i].targets[k].records = [PubRecord(id: UUID().uuidString, at: Date().addingTimeInterval(-1800),
                                                                       scheduled: pl == .dy ? when : nil, platforms: [pl.rawValue: st])]
                    }
                }
            }
            p = store.project(p.id) ?? p
        }
        // `-pfSent`: four more 发布稿 that went out (one failed), from different days and with names that sort apart from
        // their dates, for the 发布 page with 已发布 in it and for 按稿名.
        if args.contains("-pfSent"), let c = p.collections.first {
            let made: [(String, [(Platform, PubState)], Double)] = [
                ("山间小湖的蓝", [(.xhs, .done), (.dy, .done)], 1),
                ("河湾晨雾", [(.xhs, .done), (.mo, .done)], 3),
                ("草地夏牧场", [(.xhs, .failed)], 4),
                ("远足自驾路线", [(.xhs, .done), (.dy, .done), (.mo, .done)], 6),
            ]
            store.update(p.id) { $0.drafts.removeAll { d in made.contains { $0.0 == d.caption.title } } }
            for (title, states, daysAgo) in made {
                store.addPosts(p.id, cid: c.id, picks: states.map { ($0.0, c.ids) })
                store.update(p.id) { proj in
                    guard let i = proj.drafts.indices.last else { return }
                    let at = Date().addingTimeInterval(-86400 * daysAgo)
                    proj.drafts[i].caption.title = title
                    proj.drafts[i].created = at
                    for k in proj.drafts[i].targets.indices {
                        let t = proj.drafts[i].targets[k]
                        guard let s = states.first(where: { $0.0 == t.platform })?.1 else { continue }
                        proj.drafts[i].targets[k].records = [PubRecord(id: UUID().uuidString, at: at, platforms: [t.platform.rawValue: PubPlatform(state: s)])]
                    }
                }
            }
            let resent = "山谷大桥"
            store.update(p.id) { $0.drafts.removeAll { $0.caption.title == resent } }
            store.addPosts(p.id, cid: c.id, picks: [(.xhs, c.ids)])
            store.update(p.id) { proj in
                guard let i = proj.drafts.indices.last, let k = proj.drafts[i].targets.indices.first else { return }
                let at = Date().addingTimeInterval(-86400 * 2)
                proj.drafts[i].caption.title = resent
                proj.drafts[i].created = at
                proj.drafts[i].targets[k].records = [
                    PubRecord(id: UUID().uuidString, at: at.addingTimeInterval(1080), platforms: ["xhs": PubPlatform(state: .failed, message: "已撤回")], way: .server),
                    PubRecord(id: UUID().uuidString, at: at, platforms: ["xhs": PubPlatform(state: .done, message: "已在笔记管理核实",
                                                                                            url: "https://www.xiaohongshu.com/explore/demo")], way: .icloud),
                ]
            }
            let lake = "湖畔练习"
            store.update(p.id) { $0.drafts.removeAll { $0.article?.title == lake } }
            store.addArticle(p.id, cid: nil, photos: Array(c.ids.prefix(1)), handPicked: false, platforms: [.wx, .xhs])
            store.update(p.id) { proj in
                guard let i = proj.drafts.indices.last, proj.drafts[i].isArticle else { return }
                let at = Date().addingTimeInterval(-3600)
                proj.drafts[i].article?.title = lake
                proj.drafts[i].article?.blocks = [.text("白色的栈道和湖面，放在一起试试看。")]
                proj.drafts[i].mirrorArticle()
                proj.drafts[i].created = at
                for k in proj.drafts[i].targets.indices {
                    let pl = proj.drafts[i].targets[k].platform
                    let st = pl == .wx ? PubPlatform(state: .done, message: "已在公众号后台核实", url: "https://mp.weixin.qq.com/s/demo")
                        : PubPlatform(state: .failed, message: "小红书没有登录：在发布机上登录后重新发布")
                    proj.drafts[i].targets[k].records = [PubRecord(id: UUID().uuidString, at: at, platforms: [pl.rawValue: st])]
                    proj.drafts[i].targets[k].sent = proj.drafts[i].post(proj.drafts[i].targets[k])
                }
            }
            p = store.project(p.id) ?? p
        }
        if args.contains("-pfDryRun"), let c = p.collections.first {
            let title = "林间小路的三张实况"
            store.update(p.id) { $0.drafts.removeAll { $0.caption.title == title } }
            store.addPosts(p.id, cid: c.id, picks: [(.xhs, Array(c.ids.prefix(3)))])
            store.update(p.id) { proj in
                guard let i = proj.drafts.indices.last, let k = proj.drafts[i].targets.indices.first else { return }
                let at = Date().addingTimeInterval(-86400 * 2)
                proj.drafts[i].caption.title = title
                proj.drafts[i].created = at
                proj.drafts[i].targets[k].records = [PubRecord(id: UUID().uuidString, at: at, platforms: [
                    "xhs": PubPlatform(state: .done, message: "试运行完成：已填好，停在「发布」前，没有发出")])]
                proj.drafts[i].targets[k].sent = proj.drafts[i].post(proj.drafts[i].targets[k])
            }
            p = store.project(p.id) ?? p
        }
        // `-pfAllPlatforms`:发布稿 that go to every platform between them (哔哩哔哩, X, 公众号, and 视频号 with the
        // demo video), for the platform switch on the 发布 page with all of them in it.
        if args.contains("-pfAllPlatforms"), let c = p.collections.first {
            let made: [(String, [Platform])] = [("日落", [.xhs, .bili, .x, .wx]), ("河畔公园", [.dy, .x])]
            store.update(p.id) { $0.drafts.removeAll { d in made.contains { $0.0 == d.caption.title } } }
            for (title, pls) in made {
                store.addPosts(p.id, cid: c.id, picks: pls.map { ($0, c.ids) })
                store.update(p.id) { proj in
                    guard let i = proj.drafts.indices.last else { return }
                    proj.drafts[i].caption.title = title
                }
            }
            if let v = p.items.last(where: \.isVideo) {
                _ = store.addClip(p.id, video: v.id, platforms: [.xhs, .sph, .bili])
            }
            p = store.project(p.id) ?? p
        }
        if args.contains("-pfBoardMix") {
            if let inbox = store.inbox { store.deleteProject(inbox.id) }
            let photos = p.items.filter { !$0.isVideo }
            func stamp(_ made: (pid: UUID, id: UUID)?, _ title: String?, hoursAgo: Double, _ states: [Platform: PubPlatform]) {
                guard let made else { return }
                store.update(made.pid) { proj in
                    guard let i = proj.drafts.firstIndex(where: { $0.targets.contains { $0.id == made.id } }) else { return }
                    let at = Date().addingTimeInterval(-3600 * hoursAgo)
                    if let title { proj.drafts[i].caption.title = title }
                    proj.drafts[i].created = at
                    for k in proj.drafts[i].targets.indices {
                        let pl = proj.drafts[i].targets[k].platform
                        guard let s = states[pl] else { continue }
                        proj.drafts[i].targets[k].records = [PubRecord(id: UUID().uuidString, at: at, platforms: [pl.rawValue: s])]
                    }
                }
            }
            if photos.count >= 12 {
                stamp(store.newPhotoPost(items: Array(photos.prefix(3)), platforms: [.xhs, .dy, .mo, .bili, .x, .wx]), nil, hoursAgo: 1, [:])
                stamp(store.newPhotoPost(items: Array(photos.dropFirst(3).prefix(4)), platforms: [.xhs, .dy]), "杯子和桌面", hoursAgo: 0.2,
                      [.xhs: PubPlatform(state: .queued, ahead: 2), .dy: PubPlatform(state: .running, stage: "正在接收稿件 37%")])
                stamp(store.newPhotoPost(items: Array(photos.dropFirst(7).prefix(5)), platforms: [.xhs, .dy, .mo]), "周末去看海", hoursAgo: 30,
                      [.xhs: PubPlatform(state: .done), .dy: PubPlatform(state: .failed, message: "抖音要先登录：在发布机上登录后重新发布")])
            }
            if let v = p.items.last(where: \.isVideo) {
                stamp(store.newVideoPost(item: v, platforms: [.xhs, .dy, .sph]), "演示曲 - Demo", hoursAgo: 20, [.xhs: PubPlatform(state: .done)])
            }
            p = store.project(p.id) ?? p
        }
        func open(_ pl: Platform) {
            guard let post = p.posts.first(where: { $0.cid == cid && $0.platform == pl }) else { return }
            router.open(p.id, post: post)
        }
        if !["activity", "settings", "publisher", "route-guide"].contains(route) { router.tab = .projects }
        switch route {
        case "mixed-projects":
            let name = "帕米尔高原上的湖泊与村庄"
            if let existing = store.projects.first(where: { $0.name == name }) {
                store.moveToFront(existing.id)
            } else if let clip = p.items.first(where: \.isVideo) {
                let photos = Array(p.items.filter { !$0.isVideo }.suffix(10))
                let mixed = store.createProject(name: name, items: photos + [clip])
                _ = store.addCollection(mixed, name: "帕米尔", ids: photos.map(\.id))
            }
        case "article":
            if let first = store.addArticle(p.id, cid: nil, photos: Array(p.items.prefix(3).map(\.id)), handPicked: true, platforms: [.wx, .xhs]) {
                store.update(p.id) { project in
                    guard let index = project.drafts.indices.last else { return }
                    project.drafts[index].article?.title = tripCaption.title
                    project.drafts[index].article?.blocks.insert(.text(tripCaption.body), at: 0)
                    project.drafts[index].mirrorArticle()
                }
                if let post = store.project(p.id)?.post(first) { router.open(p.id, post: post) }
            }
        case "project", "photos", "select", "viewer", "stitch", "edit":
            router.path = [.project(p.id)]
        case "editor":
            // The photo editor on the first photo. The contact sheet shows the first six photos; all of them
            // start from their originals every run, whatever earlier tests edited.
            router.path = [.project(p.id)]
            for it in p.items.prefix(6) { store.setEdits(geo: Geo(), adjust: nil, for: it.id, in: p.id) }
            try? await Task.sleep(for: .seconds(1))
            EditorDemo.present(pid: p.id, store: store, library: library)
        case "collection", "newpost":
            if let cid { router.path = [.project(p.id), .collection(p.id, cid)] }
        case "posts":
            if let cid { router.path = [.project(p.id), .collection(p.id, cid), .posts(p.id, cid)] }
        case "styleeditor", "styleeditor2":
            // The style editor on the 小红书 draft (styleeditor2: on the 朋友圈 one).
            if let post = p.posts.first(where: { $0.cid == cid && $0.platform == (route == "styleeditor" ? .xhs : .mo) }) {
                router.open(p.id, post: post)
                try? await Task.sleep(for: .seconds(1.5))
                await StyleEditorPresenter.present(pid: p.id, postID: post.id, store: store, library: library)
            }
        case "post-xhs", "post-publish", "post-caption":
            open(.xhs)
        case "post-xhs-album":
            if let post = p.posts.first(where: { $0.cid == cid && $0.platform == .xhs }), let song = Self.albumSong() {
                store.updateDraft(p.id, post.id) { d in
                    d.bgm = DraftBGM(song: song.lastPathComponent, songID: MusicStore.digest(song, fresh: true), start: 0, album: true)
                    d.place = ""
                    if let wanted = albumPhotos {
                        let photos = Array(p.items.filter { !$0.isVideo }.prefix(wanted).map(\.id))
                        d.ids = photos
                        for k in d.targets.indices { d.targets[k].picks = photos }
                    }
                }
            }
            open(.xhs)
        case "post-xhs-live", "post-mo-live":
            #if !targetEnvironment(macCatalyst)
            var lives: [PHAsset] = []
            let o = PHFetchOptions()
            o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            PHAsset.fetchAssets(with: .image, options: o).enumerateObjects { a, _, _ in
                if a.mediaSubtypes.contains(.photoLive) { lives.append(a) }
            }
            guard !lives.isEmpty else { break }
            let moments = route == "post-mo-live"
            if moments {
                let rest = Set(lives.dropFirst(2).map(\.localIdentifier))
                lives = Array(lives.prefix(2))
                store.update(p.id) { proj in
                    proj.items.removeAll { rest.contains($0.id) }
                    for k in proj.collections.indices { proj.collections[k].ids.removeAll { rest.contains($0) } }
                }
            }
            store.update(p.id) { proj in
                let old = Set(proj.collections.filter { $0.name == "实况" }.map(\.id))
                proj.drafts.removeAll { d in d.cid.map(old.contains) ?? false }
                proj.collections.removeAll { $0.name == "实况" }
                for a in lives where proj.item(a.localIdentifier) == nil {
                    proj.items.append(PItem(id: a.localIdentifier, w: a.pixelWidth, h: a.pixelHeight, date: Date(), lat: 41.00, lon: 110.00))
                }
            }
            p = store.project(p.id) ?? p
            var ids = lives.map(\.localIdentifier) + Array((p.collections.first?.ids ?? []).prefix(2))
            let total = UserDefaults.standard.integer(forKey: "pfLivePost")
            if total > 0 {
                let live = Array(lives.prefix(min(3, total)).map(\.localIdentifier)), anyLive = Set(lives.map(\.localIdentifier))
                let stills = ((p.collections.first?.ids ?? []) + p.items.filter { !$0.isVideo }.map(\.id)).filter { !anyLive.contains($0) }
                ids = live + Array(NSOrderedSet(array: stills).array.compactMap { $0 as? String }.prefix(total - live.count))
            }
            let lid = store.addCollection(p.id, name: "实况", ids: ids)
            let plain = args.contains("-pfLivePlain")
            let look = FrameStyle.from(look: .film, sign: true, stock: "Kodak Portra 400")
            store.updateColl(p.id, lid) { c in
                c.look = plain ? .none : .film
                c.sign = !plain
                c.stock = plain ? "" : "Kodak Portra 400"
                c.caption = Self.caption
            }
            store.addPosts(p.id, cid: lid, picks: [(moments ? .mo : .xhs, ids)])
            if let post = store.project(p.id)?.posts(of: lid).first {
                store.updatePost(p.id, post.id) { d in
                    d.style = plain ? FrameStyle.from(look: .none, sign: false, stock: "") : look
                    d.live = !args.contains("-pfLiveOff")
                }
                p = store.project(p.id) ?? p
                if let post = p.post(post.id) { router.open(p.id, post: post) }
            }
            #endif
        case "post-mo", "post-pick":
            open(.mo)
        case "post-mo-publish":
            if let post = p.posts.first(where: { $0.cid == cid && $0.platform == .mo }) {
                store.updatePost(p.id, post.id) { $0.visibility = "private" }
            }
            open(.mo)
        case "post-dy":
            open(.dy)
        case "video":
            // A 音乐视频 发布稿 of the collection's photos with the defaults (一键出片), opened on 抖音; `-pfDemoSong`: with
            // a generated 120 BPM song. A new one every run, the ones before taken away.
            guard let cid, let c = p.collection(cid) else { break }
            store.update(p.id) { $0.drafts.removeAll { $0.isMusic } }
            let song = args.contains("-pfDemoSong") ? (DemoSong.file() ?? DemoSong.make()) : nil
            let photos = c.ids.filter { p.item($0)?.isVideo != true }
            if let first = store.addMusicVideo(p.id, cid: cid, photos: Array(photos.prefix(12)), song: song),
               let made = store.project(p.id)?.draft(of: first), let dy = made.target(on: .dy) ?? made.targets.first,
               var post = store.project(p.id)?.post(dy.id) {
                // `-pfFrozen`: the 抖音 post already went out, to see the editor of a 发布稿 that cannot be changed.
                if args.contains("-pfFrozen") {
                    store.freeze(p.id, dy.id)
                    store.updateDraft(p.id, dy.id) { d in
                        if let k = d.targets.firstIndex(where: { $0.id == dy.id }) { d.targets[k].records = [PubRecord(id: "demo-sent")] }
                    }
                    post = store.project(p.id)?.post(dy.id) ?? post
                }
                router.open(p.id, post: post)
            }
        case "post-clip":
            // A 发布稿 of the demo video on every platform that takes one, opened on 小红书, with the demo caption.
            // `-pfBigClip`: the longest video of the library (a large one added for a test), not the first.
            let videos = p.items.filter(\.isVideo)
            guard let v = args.contains("-pfBigClip") ? videos.max(by: { ($0.duration ?? 0) < ($1.duration ?? 0) }) : videos.first else { break }
            let made = store.addClip(p.id, video: v.id, platforms: Platform.video)
            if let first = made.first {
                store.updatePost(p.id, first) { $0.caption = Self.caption }
                router.path = [.project(p.id), .post(p.id, first)]
            }
        case "activity":
            router.tab = .activity
        case "projects":
            router.tab = .projects
        case "settings":
            router.tab = .settings
        case "publisher":
            router.tab = .settings
        case "route-guide":
            // 设置 with the guide over it, as it comes the first time a post is to go to another device.
            router.tab = .settings
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { router.routeGuide = true }
        default:
            break
        }
    }
}
/// A song for the simulator (no music of anyone's): 60 s at 120 BPM, a click on every beat over a soft chord, louder in
/// the middle so 高潮 has somewhere to go. Written once into the app's music folder.
enum DemoSong {
    static func file() -> URL? {
        let fm = FileManager.default
        guard let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first else { return nil }
        let src = docs.appendingPathComponent("pf-song.m4a")
        guard fm.fileExists(atPath: src.path) else { return nil }
        let url = MusicStore.dir.appendingPathComponent(DemoSeed.home ? "午后.m4a" : "测试歌.m4a")
        try? fm.removeItem(at: url)
        try? fm.createDirectory(at: MusicStore.dir, withIntermediateDirectories: true)
        return (try? fm.copyItem(at: src, to: url)) != nil ? url : nil
    }

    static func make() -> URL? {
        let url = MusicStore.dir.appendingPathComponent("演示节拍 120.wav")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let sr = 44100.0, seconds = 60.0
        guard let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2),
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(seconds * sr)) else { return nil }
        buf.frameLength = buf.frameCapacity
        for c in 0..<2 {
            let p = buf.floatChannelData![c]
            for i in 0..<Int(buf.frameLength) {
                let t = Double(i) / sr
                let loud = t > 24 && t < 44 ? 1.0 : 0.45
                let since = (t - 0.1).truncatingRemainder(dividingBy: 0.5)
                var v = 0.05 * loud * (sin(2 * .pi * 220 * t) + sin(2 * .pi * 277 * t) + sin(2 * .pi * 330 * t)) / 3
                if t >= 0.1 && since < 0.04 { v += 0.7 * loud * exp(-since * 120) * sin(2 * .pi * 900 * since) }
                p[i] = Float(v)
            }
        }
        guard let file = try? AVAudioFile(forWriting: url, settings: fmt.settings) else { return nil }
        try? file.write(from: buf)
        return url
    }
}
#endif
