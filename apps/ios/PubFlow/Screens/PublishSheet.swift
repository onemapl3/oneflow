import AVFoundation
import Photos
import SwiftUI
import UIKit

/// Publishes one post: renders its images in the post's shape (or cuts its music video), keeps a
/// 朋友圈 post on the phone (photos go to a 发布机 that publishes 朋友圈 itself, an iPad), and hands the others to the
/// publishing Mac.
@MainActor
final class PublishRun: ObservableObject, Identifiable {
    enum Phase: Equatable {
        case waiting
        case preparing(Int, Int)
        case composing
        /// A video from the library being put into an MP4 (`Clip.export`).
        case exporting
        case uploading(Int, Int)
        case uploadingVideo
        /// 当场发: this device is publishing the post itself; the line is the step it is on.
        case onDevice(String)
        case sent
        case failed(String)
    }

    /// The post being published.
    let id: UUID
    @Published var phase: Phase = .waiting
    /// What 出图 is doing at this moment (「第 2 张 · 画边框 40%」): said while a photo takes long, so nobody waits on a line
    /// that does not move.
    @Published var step: String?
    @Published var jobId: String?
    /// Why the Mac never got the job, when it didn't.
    @Published var sendError: String?
    @Published var photoRetry: (number: Int, attempt: Int)?
    private var pendingPhotos = Set<Int>()
    /// Why the 抖音 video could not be made.
    @Published var videoError: String?
    /// 发布时同时存入相簿: how many pictures could not be saved, when some could not.
    @Published var copyNote: String?
    /// How a video from the library went: as it is, or made again and why.
    @Published var made: Clip.Made?
    @Published var sentBytes: Int?
    @Published var sentShort: Int?
    /// The limit its way to the 发布机 had, when that is why it was made smaller.
    @Published var limitWhy: String?
    /// A video going up in parts: how many are up, of how many.
    @Published var parts: (done: Int, total: Int)?
    /// Live byte/part/speed/retry/stall/assembling progress for honest upload reporting.
    @Published var uploadProgress: UploadProgress?
    /// The 清晰度 a music video went out at (a step lower than asked when it was over one upload).
    @Published var videoQuality: VideoResolution?
    /// Sent, and the relay's answer lost: waiting to find out whether it got there (`RelayError.uncertain`).
    @Published var unconfirmed = false
    /// The music video's cut stopped when the app went to the background: made again once it is back.
    @Published var waitingForApp = false
    @Published var asVideo = false
    /// The batch's 发布机 publishes 朋友圈 photos itself (an iPad, `Machine.takesMoments`), as it said when 发布 was pressed.
    let momentsToPublisher: Bool
    /// The way this post goes to its 发布机, once it is being sent: what every step of the progress says.
    @Published var way: Way?
    /// The 发布机 it goes to, by name (a 朋友圈 post standing in on an iPad is not the batch's Mac).
    @Published var toName: String?
    /// 实况 (小红书, 朋友圈) goes to the paired iPad beside the Mac picked (it does not take the Mac's 发布 checks).
    private(set) var viaLiveDevice = false

    /// 发布方式 「在这台设备上发」 was picked for this batch (`OnDevicePublisher`), and 正式发布 (not 试运行) with it.
    let onDevice: Bool
    let real: Bool
    /// This post went out that way: set once it is known to be one the device can publish.
    @Published var local = false
    /// The pictures were made: a failure after that (on the device, or sending) leaves 准备图片 done, not 已中止.
    @Published var prepared = false
    /// The last word of a 当场发 run.
    @Published var localResult: PubPlatform?

    init(post: UUID, moments: Bool = false, onDevice: Bool = false, real: Bool = false) {
        id = post
        momentsToPublisher = moments
        self.onDevice = onDevice
        self.real = real
    }

    /// 朋友圈 kept on the phone (存入相簿并复制文案): always for a video, and for photos unless the 发布机 publishes them
    /// itself (`moments`).
    static func onPhone(_ post: Post, moments: Bool) -> Bool {
        post.platform == .mo && (post.isClip || post.isVideo || !moments)
    }

    /// The name of the 发布机 a relay leads to, for what is said when it fails.
    static func publisherName(_ relay: Relay) -> String {
        relay.cfg.publisher.flatMap { PublisherBook.shared.publisher($0)?.name } ?? Machine.shared.name
    }

    /// Why nothing went to the Mac when nothing is paired (the sheet holds 发布 back first; this is the last word).
    static let noPublisher = "还没配对发布机"
    /// The jobs a run is making or sending right now (its record says 上传中 meanwhile).
    @MainActor static var inFlight = Set<String>()

    var working: Bool {
        switch phase {
        case .preparing, .composing, .exporting, .uploading, .uploadingVideo, .onDevice: return true
        default: return false
        }
    }

    func start(store: Store, library: PhotoLibrary, pid: UUID, schedule: Date?, relay batchRelay: Relay?, momentsRelay: Relay? = nil,
               liveRelay: Relay? = nil, renderCache: PublishRenderCache? = nil) async {
        guard let p0 = store.project(pid), let before = p0.post(id) else { return }
        if let why = store.whyNotSend(before, in: p0) {
            sendError = why + "，没发"
            phase = .failed(sendError ?? "")
            return
        }
        if before.isVideo, before.videoEdit == nil { store.updatePost(pid, id) { $0.videoEdit = VideoEdit.of(before) } }
        // What goes out is kept as it is now, so what is changed on the 发布稿's other platforms does not reach it.
        store.freeze(pid, id)
        guard let p = store.project(pid), let post = p.post(id) else { return }
        let c = p.collection(post.cid)
        var bg = UIBackgroundTaskIdentifier.invalid
        bg = UIApplication.shared.beginBackgroundTask(withName: "pubflow-publish") {
            UIApplication.shared.endBackgroundTask(bg)
        }
        defer { UIApplication.shared.endBackgroundTask(bg) }

        let pl = post.platform
        let items = post.ids.prefix(pl.limit).compactMap { p.item($0) }
        let bgmNow = p.draft(of: post.id)?.bgm
        let album = !post.isClip && !post.isVideo && bgmNow?.asAlbum(pl) == true
        let hasLive = !album && post.keepsLive && items.indices.contains { LivePhoto.isLive(library.asset(items[$0].id)) }
        let toLiveDevice = (hasLive || album) && liveRelay != nil
        var byAccount: Relay?
        var accountDevice = false
        if case .to(let p)? = Machine.shared.route(post, live: hasLive || album, album: album) {
            byAccount = Machine.shared.relay(toOther: p)
            accountDevice = p.isDevice
        }
        let relay = byAccount ?? (toLiveDevice ? liveRelay : post.platform == .mo ? (momentsRelay ?? batchRelay) : batchRelay)
        viaLiveDevice = byAccount != nil ? accountDevice : toLiveDevice
        let jid = UUID().uuidString.lowercased()
        jobId = jid
        // While this run is on it, nothing else decides its job was never sent (StatusSync takes such a job back).
        PublishRun.inFlight.insert(jid)
        defer {
            PublishRun.inFlight.remove(jid)
            if let current = self.jobId { PublishRun.inFlight.remove(current) }
        }
        // 当场发: this device publishes it itself (the pictures are made as ever, then handed to the scripts, not uploaded).
        let local = onDevice && OnDevicePublisher.eligible(post, in: p)
        self.local = local
        let onPhone = !local && Self.onPhone(post, moments: momentsToPublisher)
        var record = PubRecord(id: jid, scheduled: local || onPhone ? nil : schedule)
        if local { record.local = true }
        // Which 发布机 it goes to, so its progress is asked of that one (none for 朋友圈 kept on the phone, nor for the
        // built-in token).
        if !onPhone, !local {
            record.publisher = relay?.cfg.publisher
            // The way it went (the same Wi-Fi network, the server, iCloud): its progress is asked there, whatever way the 发布机
            // can be reached later, and every step says it.
            record.way = relay?.cfg.way
            way = relay?.cfg.way
            toName = relay.map { Self.publisherName($0) }
        }
        record.platforms[pl.rawValue] = PubPlatform(state: .uploading)
        save(record, store, pid)

        // Cross-device remote project: delegate full-resolution rendering & submission to the origin device
        // so originals never leave the origin (0 photo bytes transferred when origin == target publisher).
        if p.isRemote && !onPhone && !local {
            // Its photos are rendered on that device, which sends no song with them: said, never posted without it.
            if album {
                fail(&record, Self.remoteAlbum, store, pid)
                return
            }
            await RemotePublishClient.run(
                run: self, store: store, library: library, project: p, post: post, collection: c,
                record: record, schedule: schedule, relay: relay
            )
            return
        }

        if post.isClip {
            await sendClip(store: store, library: library, pid: pid, post: post, c: c, record: record, schedule: schedule, relay: relay)
            return
        }
        if post.isVideo {
            await sendVideo(store: store, library: library, pid: pid, post: post, c: c, record: record, schedule: schedule, relay: relay)
            return
        }
        // 小红书 takes a 文章 as a note of its photos, title and words (`Draft.post`), sent as any 发布稿 of photos.
        if post.isArticle, pl != .xhs {
            await sendArticle(store: store, library: library, pid: pid, post: post, c: c, record: record, schedule: schedule, relay: relay, renderCache: renderCache)
            return
        }
        if album, let bgm = bgmNow {
            let live = post.keepsLive ? items.indices.filter { LivePhoto.isLive(library.asset(items[$0].id)) } : []
            await sendLive(store: store, library: library, pid: pid, post: post, c: c, items: Array(items),
                           live: Set(live), record: record, schedule: schedule, relay: relay, local: local, album: bgm)
            return
        }
        if let bgm = p.draft(of: post.id)?.bgm, bgm.asVideo(pl) {
            asVideo = true
            await sendVideo(store: store, library: library, pid: pid, post: post, c: c, record: record, schedule: schedule, relay: relay,
                            edit: bgm.edit(for: post, in: p), source: VideoSource.of(post, in: p, signature: store.settings.signature),
                            owner: post.id)
            return
        }
        // 朋友圈 kept on the phone (no 发布机 posts it) is saved to the album as ever, below.
        if post.keepsLive, !onPhone {
            let live = items.indices.filter { LivePhoto.isLive(library.asset(items[$0].id)) }
            if !live.isEmpty {
                await sendLive(store: store, library: library, pid: pid, post: post, c: c, items: Array(items),
                               live: Set(live), record: record, schedule: schedule, relay: relay, local: local)
                return
            }
        }

        // Images in the post's shape: rendered in bounded parallel workers (deduplicated across multi-platform batches via
        // `renderCache`) and streamed immediately into `BackgroundUploader` (for `.server`) or concurrent upload workers as
        // each JPEG completes, so rendering and uploading overlap and uploads survive switching apps or locking the phone.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pubflow-\(jid)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        if local || onPhone {
            var sources: [String: URL] = [:]
            if p.isRemote {
                let from = p.origin.map { SpaceSync.shared.originName(for: $0.memberID) } ?? "源设备"
                phase = .preparing(1, items.count)
                step = "从「\(from)」取原片"
                let got = await SpaceSync.shared.originals(Array(items), in: p, to: dir.appendingPathComponent("originals", isDirectory: true))
                step = nil
                if let why = got.error {
                    fail(&record, "没能从「\(from)」取到原片：\(why)", store, pid)
                    return
                }
                sources = got.files
            }
            guard let files = await renderPicturesParallel(Array(items), post: post, store: store, library: library,
                                                           to: dir, renderCache: renderCache, sources: sources,
                                                           record: &record, pid: pid) else { return }
            if local {
                let names = files.indices.map { LivePhoto.imageName($0) }
                var manifest = Self.manifest(jid, p, post, c, images: files.count)
                var spec: [String: Any] = ["count": files.count, "mode": "images"]
                if pl == .mo, let v = post.visibility, ["private", "friends"].contains(v) { spec["visibility"] = v }
                if pl == .xhs, post.visibility == "private" { spec["visibility"] = "private" }
                manifest["platforms"] = [pl.rawValue: spec]
                await sendOnDevice(store: store, library: library, pid: pid, post: post, items: Array(items), record: record,
                                   manifest: manifest, stills: Dictionary(uniqueKeysWithValues: zip(names, files)), videos: [:])
                return
            }
            let now = Date()
            // Newest first in Recents, so picking left to right in WeChat keeps the order.
            let dates = files.indices.map { now.addingTimeInterval(-Double($0) * 2) }
            do {
                _ = try await library.save(files: files, album: "OneFlow 朋友圈", dates: dates)
            } catch {
                fail(&record, "存入相簿失败", store, pid)
                return
            }
            UIPasteboard.general.string = post.caption.text
            let copied = post.caption.text.isEmpty ? "" : "，文案已复制"
            let why = Machine.shared.momentsWhyNot.map { $0 + "，没有自动发。" } ?? ""
            record.platforms[pl.rawValue] = PubPlatform(state: .ready, message: why + "\(files.count) 张已存入手机相册「OneFlow 朋友圈」\(copied)，请在微信里自己发")
            save(record, store, pid)
            phase = .sent
            await keepCopies(Array(items), post: post, store: store, library: library, project: p, sources: sources)
            return
        }

        guard let relay else {
            sendError = PublishRun.noPublisher
            record.platforms[pl.rawValue] = PubPlatform(state: .failed, message: PublishRun.noPublisher)
            save(record, store, pid)
            phase = .sent
            return
        }

        // Resolve XHS location concurrently while photos render.
        let placeTask = Task { @MainActor in await Self.sentPlace(p, post, library: library) }
        do {
            guard relay.stillPaired else { throw RelayError.removed }
            let place = try await renderAndSubmitPhotos(
                items: Array(items), post: post, store: store, library: library, dir: dir, job: jid,
                relay: relay, quality: nil, renderCache: renderCache, pid: pid, platformKey: pl.rawValue,
                scheduled: schedule != nil, record: &record, placeTask: placeTask
            ) { count, placeVal in
                var manifest = Self.manifest(jid, p, post, c, images: count)
                if let placeVal { manifest["place"] = placeVal }
                var spec: [String: Any] = ["count": count, "mode": "images"]
                if pl == .dy, let want = p.draft(of: post.id)?.bgm?.douyin { spec["music"] = want }
                if pl == .mo, let v = post.visibility, ["private", "friends"].contains(v) { spec["visibility"] = v }
                manifest["platforms"] = [pl.rawValue: spec]
                if let schedule { manifest["schedule"] = ISO8601DateFormatter().string(from: schedule) }
                Self.stamp(&manifest, post)
                Self.stampXHS(&manifest, post, publisher: relay.cfg.publisher ?? DeviceTarget.current)
                return manifest
            }
            guard place else { return } // render failed & already marked failed
            record.platforms[pl.rawValue] = PubPlatform(state: schedule == nil ? .queued : .scheduled)
        } catch RelayError.uncertain {
            unsure(&record, pl.rawValue)
        } catch {
            sendError = RouteFailure.say(error, way: relay.cfg.way, name: Self.publisherName(relay))
            record.platforms[pl.rawValue] = PubPlatform(state: .failed, message: sendError)
        }
        placeTask.cancel()
        save(record, store, pid)
        phase = .sent
        // The copy for the album once the job is handed over, so it doesn't hold the publishing up.
        if sendError == nil { await keepCopies(Array(items), post: post, store: store, library: library) }
    }

    /// 当场发: the post's pictures (`stills`: NN.jpg, `videos`: NN.mov of the Live ones, by the names the manifest lists) become a
    /// job on this device and go through the same runner as the iPad 发布机's, in this process. Every progress line and the
    /// last word go into the record, so the sheet and the 发布稿 say how it went as they do for any other way.
    private func sendOnDevice(store: Store, library: PhotoLibrary, pid: UUID, post: Post, items: [PItem], record: PubRecord,
                              manifest given: [String: Any], stills: [String: URL], videos: [String: URL]) async {
        var record = record
        let key = post.platform.rawValue
        let jid = record.id
        func finish(_ message: String, state: PubState = .failed) {
            record.platforms[key] = PubPlatform(state: state, message: message)
            save(record, store, pid)
            localResult = record.platforms[key]
            phase = state == .failed ? .failed(message) : .sent
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pubflow-local-\(jid)", isDirectory: true)
        let folder = root.appendingPathComponent("files", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let job: PublisherJob
        do {
            for (name, url) in stills.merging(videos, uniquingKeysWith: { a, _ in a }) {
                try FileManager.default.copyItem(at: url, to: folder.appendingPathComponent(name))
            }
            var manifest = given
            if post.suggestTopics == false { Self.stampSuggest(&manifest, post) }
            // A 试运行 says so in the manifest: the scripts stop before the Post button whatever else is set.
            manifest["dry"] = !real
            manifest.removeValue(forKey: "schedule")
            if manifest["place"] == nil, let p = store.project(pid), let place = await Self.sentPlace(p, post, library: library) {
                manifest["place"] = place
            }
            let data = try JSONSerialization.data(withJSONObject: manifest)
            job = PublisherJob(id: jid, manifest: try JSONDecoder().decode(PublisherManifest.self, from: data), files: folder)
        } catch {
            sendError = "没能准备好要发的图：\(error.localizedDescription)"
            finish(sendError ?? "")
            return
        }
        record.platforms[key] = PubPlatform(state: .running, message: "准备开始")
        save(record, store, pid)
        prepared = true
        phase = .onDevice("准备开始")
        await OnDevicePublisher.shared.run(job, real: real) { [weak self] platform, state, message in
            guard let self, platform == key else { return }
            let s = PubState(rawValue: state) ?? .running
            record.platforms[key] = PubPlatform(state: s, message: message, stage: s == .running ? message : nil)
            store.setRecord(record, post: self.id, pid: pid)
            if s == .running {
                self.phase = .onDevice(message ?? "")
            } else {
                self.localResult = record.platforms[key]
                self.phase = s == .failed ? .failed(message ?? "") : .sent
            }
        }
        // The run ended without a last word (stopped before anything was reported): said, not left spinning.
        if case .onDevice = phase { finish("已停止，这条没有发出") }
        if store.settings.keepOutputs, sendError == nil, localResult?.state != .failed { await keepCopies(items, post: post, store: store, library: library) }
    }

    private func sendArticle(store: Store, library: PhotoLibrary, pid: UUID, post: Post, c: PCollection?, record: PubRecord,
                             schedule: Date?, relay: Relay?, renderCache: PublishRenderCache? = nil) async {
        var record = record
        guard let p = store.project(pid), let a = post.article else { return }
        let key = post.platform.rawValue
        var styled = post
        if a.framed == true { styled.style = post.frameStyle(c) }
        let photos = Array(a.photos.compactMap { p.item($0) }.filter { !$0.isVideo }.prefix(35))
        let jid = record.id
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pubflow-\(jid)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        guard let relay else {
            sendError = PublishRun.noPublisher
            record.platforms[key] = PubPlatform(state: .failed, message: PublishRun.noPublisher)
            save(record, store, pid)
            phase = .sent
            return
        }
        var names: [String: String] = [:]
        for (i, it) in photos.enumerated() { names[it.id] = String(format: "%02d.jpg", i + 1) }
        do {
            guard relay.stillPaired else { throw RelayError.removed }
            let ok = try await renderAndSubmitPhotos(
                items: photos, post: styled, store: store, library: library, dir: dir, job: jid,
                relay: relay, quality: .original, renderCache: renderCache, pid: pid, platformKey: key,
                scheduled: schedule != nil, record: &record, placeTask: nil
            ) { count, _ in
                var manifest = Self.manifest(jid, p, post, c, images: count)
                var article: [String: Any] = ["title": a.title, "summary": a.summaryNow,
                                              "blocks": a.blocks.compactMap { b -> [String: Any]? in
                                                  switch b.kind {
                                                  case .photo:
                                                      guard let photo = b.photo, let name = names[photo] else { return nil }
                                                      return ["kind": "photo", "text": b.text, "photo": name]
                                                  case .heading: return ["kind": "heading", "text": b.text]
                                                  case .text: return ["kind": "text", "text": b.text]
                                                  }
                                              }]
                if let cover = a.coverPhoto, let name = names[cover] { article["cover"] = name }
                manifest["article"] = article
                manifest["platforms"] = [key: ["mode": "article"]]
                if let schedule { manifest["schedule"] = ISO8601DateFormatter().string(from: schedule) }
                return manifest
            }
            guard ok else { return }
            record.platforms[key] = PubPlatform(state: schedule == nil ? .queued : .scheduled)
        } catch RelayError.uncertain {
            unsure(&record, key)
        } catch {
            sendError = RouteFailure.say(error, way: relay.cfg.way, name: Machine.shared.name)
            record.platforms[key] = PubPlatform(state: .failed, message: sendError)
        }
        save(record, store, pid)
        phase = .sent
    }

    private func sendVideo(store: Store, library: PhotoLibrary, pid: UUID, post: Post, c: PCollection?,
                           record: PubRecord, schedule: Date?, relay: Relay?,
                           edit given: VideoEdit? = nil, source givenSource: VideoSource? = nil, owner givenOwner: UUID? = nil) async {
        var record = record
        let key = post.platform.rawValue
        let toMac = post.platform != .mo
        if toMac, relay == nil {
            sendError = PublishRun.noPublisher
            record.platforms[key] = PubPlatform(state: .failed, message: PublishRun.noPublisher)
            save(record, store, pid)
            phase = .sent
            return
        }
        phase = .composing
        Clip.sending.insert(record.id)
        defer { Clip.sending.remove(record.id) }
        // Cut as the editor shows it (`VideoEdit`), through the same renderer, once per 发布稿 and settings.
        guard let project = store.project(pid) else { return }
        let edit = given ?? VideoEdit.of(post)
        let source = givenSource ?? VideoSource.of(post, in: project, signature: store.settings.signature)
        let owner = givenOwner ?? post.draftID ?? post.id
        let quality = edit.resolution ?? store.settings.videoQuality
        var mp4: URL?
        var stuck = 0
        while mp4 == nil {
            let leaves = AppPresence.shared.leaves
            do {
                // Over what one upload takes (a 4K cut), made again a step smaller, as a video from the library is.
                if toMac {
                    let made = try await VideoMaker.shared.makeForUpload(owner: owner, edit: edit, source: source, resolution: quality)
                    mp4 = made.url
                    videoQuality = made.resolution
                } else {
                    mp4 = try await VideoMaker.shared.make(owner: owner, edit: edit, source: source, resolution: quality)
                    videoQuality = quality
                }
            } catch {
                let wentAway: Bool
                if case VideoError.away = error { wentAway = true } else { wentAway = AppPresence.shared.leaves != leaves }
                var retry = false
                if case VideoError.cancelled = error {
                } else if wentAway {
                    waitingForApp = true
                    await AppPresence.shared.back()
                    waitingForApp = false
                    retry = !Task.isCancelled
                } else if case VideoError.writer = error, stuck == 0 {
                    stuck += 1
                    retry = true
                }
                if retry { continue }
                videoError = error.localizedDescription
                record.platforms[key] = PubPlatform(state: .failed, message: error.localizedDescription)
                save(record, store, pid)
                phase = .sent
                return
            }
        }
        guard let mp4 else { return }
        // Taken back while it was being cut: nothing is uploaded.
        if takenBack(record) { save(record, store, pid); return }
        // Held while it is saved or uploaded: no later cut removes it meanwhile.
        VideoMaker.shared.hold(mp4)
        defer { VideoMaker.shared.release(mp4) }
        if !toMac {
            do {
                try await library.saveVideo(mp4, album: "OneFlow 朋友圈")
                UIPasteboard.general.string = post.caption.text
                let copied = post.caption.text.isEmpty ? "" : "，文案已复制"
                record.platforms[key] = PubPlatform(state: .ready, message: "视频已存入「OneFlow 朋友圈」相簿" + copied)
            } catch {
                sendError = "视频没能存入相簿：\(error.localizedDescription)"
                record.platforms[key] = PubPlatform(state: .failed, message: "视频没能存入相簿：\(error.localizedDescription)")
            }
            save(record, store, pid)
            phase = .sent
            return
        }
        guard let relay else { return }
        if store.settings.keepOutputs { try? await library.saveVideo(mp4, album: "OneFlow") }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pubflow-mv-\(record.id)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            var cover: URL?
            // Use the same cover policy for a music video and a clip from the library.
            if let picked = Clip.sentCover(post) {
                let url = tmp.appendingPathComponent("cover.jpg")
                try await Clip.cover(picked, library: library, to: url)
                cover = url
            }
            guard relay.stillPaired else { throw RelayError.removed }
            let upload = await Self.partsCap(relay)
            sentBytes = Clip.size(mp4)
            try await uploadVideoAndSubmit(
                mp4: mp4, cover: cover, upload: upload, store: store, library: library,
                pid: pid, post: post, c: c, record: &record, schedule: schedule, relay: relay
            )
        } catch RelayError.uncertain {
            UploadResumeStore.shared.clear(jobId: record.id)
            unsure(&record, key)
        } catch {
            sendError = RouteFailure.say(error, way: relay.cfg.way, name: Self.publisherName(relay))
            record.platforms[key] = PubPlatform(state: .failed, message: sendError)
        }
        save(record, store, pid)
        phase = .sent
    }

    /// Uploads a prepared MP4 (`video.mp4`, plus optional `cover.jpg`) with resumable chunked upload, cross-attempt
    /// resume (`UploadResumeStore`), adaptive concurrency, and live byte/stage progress, then submits the manifest.
    private func uploadVideoAndSubmit(
        mp4: URL, cover: URL?, upload: RelayUpload?, store: Store, library: PhotoLibrary,
        pid: UUID, post: Post, c: PCollection?, record: inout PubRecord, schedule: Date?, relay: Relay
    ) async throws {
        let key = post.platform.rawValue
        let fileSize = Clip.size(mp4)
        phase = .uploadingVideo
        #if DEBUG
        // `-pfSlowUpload N` (a demo run only): the upload starts N s late, time for a test to press 撤回 while it says 上传中.
        if DemoSeed.enabled, case let n = UserDefaults.standard.integer(forKey: "pfSlowUpload"), n > 0 {
            for _ in 0..<(n * 4) where !takenBack(record) { try? await Task.sleep(for: .milliseconds(250)) }
        }
        #endif
        if takenBack(record) { throw CancellationError() }
        defer {
            uploadProgress = nil
            parts = nil
        }

        // Cross-attempt resume: if a previous publish of the exact same video failed halfway, adopt its jobId so
        // parts already stored on the relay are skipped instead of re-uploaded from byte 0.
        var preloadedParts: [Int: Int]? = nil
        if let upload, upload.shouldChunk(name: "video.mp4", bytes: fileSize),
           let fp = UploadResumeStore.fingerprint(of: mp4) {
            let partBytes = upload.chunkSize(for: fileSize)
            let rKey = UploadResumeStore.Key(
                postId: id, platform: key,
                relayURL: relay.cfg.url.absoluteString,
                publisherId: relay.cfg.publisher,
                fileName: "video.mp4",
                fileSize: fileSize,
                fingerprint: fp,
                partBytes: partBytes
            )
            if let prevJobId = UploadResumeStore.shared.lookup(key: rKey),
               let have = await relay.uploadedParts(job: prevJobId, name: "video.mp4"),
               !have.isEmpty {
                let oldId = record.id
                record.id = prevJobId
                self.jobId = prevJobId
                PublishRun.inFlight.remove(oldId)
                PublishRun.inFlight.insert(prevJobId)
                Clip.sending.remove(oldId)
                Clip.sending.insert(prevJobId)
                store.replaceRecord(oldId: oldId, with: record, post: id, pid: pid)
                preloadedParts = have
            } else {
                UploadResumeStore.shared.save(jobId: record.id, key: rKey)
            }
        }

        guard let p = store.project(pid) else { return }
        if relay.canUseBackgroundUpload {
            var manifest = Self.manifest(record.id, p, post, c, images: 0)
            if let place = await Self.sentPlace(p, post, library: library) { manifest["place"] = place }
            manifest["platforms"] = [key: Self.clipPlatform(cover: cover != nil)]
            if let schedule {
                guard schedule > Date().addingTimeInterval(30) else { throw Clip.Failure.late }
                manifest["schedule"] = ISO8601DateFormatter().string(from: schedule)
            }
            Self.stamp(&manifest, post)
            Self.stampXHS(&manifest, post, publisher: relay.cfg.publisher ?? DeviceTarget.current)
            let manifestData = try Self.encodeManifest(manifest)

            if let upload, upload.shouldChunk(name: "video.mp4", bytes: fileSize) {
                let partBytes = upload.chunkSize(for: fileSize)
                try await BackgroundUploader.shared.uploadVideoParts(
                    jobId: record.id, relay: relay, file: mp4, partBytes: partBytes, coverURL: cover,
                    projectId: pid, postId: id, platformKey: key, scheduled: schedule != nil,
                    manifestData: manifestData, preloadedParts: preloadedParts,
                    onProgress: { [weak self] prog in
                        Task { @MainActor in self?.uploadProgress = prog }
                    },
                    onPartDone: { [weak self] done, total in
                        Task { @MainActor in self?.parts = (done, total) }
                    }
                )
            } else {
                let expected = 1 + (cover != nil ? 1 : 0)
                try BackgroundUploader.shared.beginJob(
                    jobId: record.id, relay: relay, expectedCount: expected, trackPhotoReceipt: false,
                    projectId: pid, postId: id, platformKey: key, scheduled: schedule != nil
                )
                try BackgroundUploader.shared.enqueueFile(
                    jobId: record.id, fileKey: "video.mp4", remotePath: "jobs/\(record.id)/files/video.mp4",
                    sourceURL: mp4, contentType: "video/mp4"
                )
                if let cover {
                    try BackgroundUploader.shared.enqueueFile(
                        jobId: record.id, fileKey: "cover.jpg", remotePath: "jobs/\(record.id)/files/cover.jpg",
                        sourceURL: cover, contentType: "image/jpeg"
                    )
                }
                BackgroundUploader.shared.armSubmit(jobId: record.id, manifestData: manifestData, expectedCount: expected)
                try await BackgroundUploader.shared.waitForJob(
                    record.id,
                    onProgress: { [weak self] prog in
                        Task { @MainActor in self?.uploadProgress = prog }
                    }
                )
            }
            UploadResumeStore.shared.clear(jobId: record.id)
            record.platforms[key] = PubPlatform(state: schedule == nil ? .queued : .scheduled)
        } else {
            try await relay.upload(
                job: record.id, name: "video.mp4", file: mp4, parts: upload, preloadedParts: preloadedParts,
                onProgress: { [weak self] prog in
                    Task { @MainActor in self?.uploadProgress = prog }
                },
                progress: { [weak self] done, total in
                    Task { @MainActor in self?.parts = (done, total) }
                }
            )
            parts = nil
            uploadProgress = nil
            if let cover {
                do {
                    try await relay.upload(job: record.id, name: "cover.jpg", data: Data(contentsOf: cover))
                } catch RelayError.http(let code, _) where code == 404 {
                    // A relay from before covers does not know cover.jpg.
                    throw ClipRelayError.oldRelay
                }
            }
            var manifest = Self.manifest(record.id, p, post, c, images: 0)
            if let place = await Self.sentPlace(p, post, library: library) { manifest["place"] = place }
            manifest["platforms"] = [key: Self.clipPlatform(cover: cover != nil)]
            if let schedule {
                guard schedule > Date().addingTimeInterval(30) else { throw Clip.Failure.late }
                manifest["schedule"] = ISO8601DateFormatter().string(from: schedule)
            }
            guard relay.stillPaired else { throw RelayError.removed }
            Self.stamp(&manifest, post)
            Self.stampXHS(&manifest, post, publisher: relay.cfg.publisher ?? DeviceTarget.current)
            try await relay.submit(job: record.id, manifest: manifest)
            UploadResumeStore.shared.clear(jobId: record.id)
            record.platforms[key] = PubPlatform(state: schedule == nil ? .queued : .scheduled)
        }
    }

    /// A video from the library, as it is (`Clip`): 小红书, 抖音 and 视频号 get video.mp4 (and cover.jpg when a cover was
    /// picked) through the 发布机. 朋友圈 stays on the phone: the Mac cannot reach WeChat, so the caption is copied and
    /// the video, already in the library, is picked in WeChat by hand.
    private func sendClip(store: Store, library: PhotoLibrary, pid: UUID, post: Post, c: PCollection?,
                          record: PubRecord, schedule: Date?, relay: Relay?) async {
        var record = record
        let key = post.platform.rawValue
        guard let clip = post.clip, library.has(clip) else {
            fail(&record, (post.clip.map(PhotoFiles.isFile) == true ? Clip.Failure.fileMissing : Clip.Failure.missing).localizedDescription, store, pid)
            return
        }
        if post.platform == .mo {
            // Into 「OneFlow 朋友圈」 too, where the photos for 朋友圈 go (nothing copied), so it is at hand in WeChat.
            var filed = false
            if !PhotoFiles.isFile(clip) { filed = (try? await library.addToAlbum([clip], album: "OneFlow 朋友圈")) != nil }
            UIPasteboard.general.string = post.caption.text
            let copied = post.caption.text.isEmpty ? "" : "，文案已复制"
            record.platforms[key] = PubPlatform(state: .ready, message: (filed ? "视频已放进「OneFlow 朋友圈」相簿" : PhotoFiles.isFile(clip) ? "视频在原文件夹中" : "视频在系统相册中") + copied)
            save(record, store, pid)
            phase = .sent
            return
        }
        guard let relay else {
            sendError = PublishRun.noPublisher
            record.platforms[key] = PubPlatform(state: .failed, message: PublishRun.noPublisher)
            save(record, store, pid)
            phase = .sent
            return
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pubflow-clip-\(record.id)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        Clip.sending.insert(record.id)
        defer {
            Clip.sending.remove(record.id)
            try? FileManager.default.removeItem(at: tmp)
        }
        phase = .exporting
        let mp4 = tmp.appendingPathComponent("video.mp4")
        var cover: URL?
        // How large a video this way takes, asked of the server now (what it said before may be old): the same Wi-Fi network and
        // the server take it in parts when they say so; iCloud sends in pieces whatever the size.
        let upload = await Self.partsCap(relay)
        let limit = Clip.limit(way: relay.cfg.way, upload: upload)
        let quality = store.settings.sendQuality
        do {
            if PhotoFiles.isFile(clip) {
                made = try await Clip.export(file: clip, to: mp4, quality: quality, limit: limit.bytes)
            } else if let asset = library.asset(clip) {
                made = try await Clip.export(asset, to: mp4, quality: quality, limit: limit.bytes)
            } else {
                throw Clip.Failure.missing
            }
            sentBytes = Clip.size(mp4)
            sentShort = await Clip.dimensions(AVURLAsset(url: mp4))?.short
            if case .tooBig? = made { limitWhy = limit.why }
            // Send the chosen cover only to platforms that accept it.
            if let picked = Clip.sentCover(post) {
                let url = tmp.appendingPathComponent("cover.jpg")
                try await Clip.cover(picked, library: library, to: url)
                cover = url
            }
        } catch {
            videoError = error.localizedDescription
            fail(&record, error.localizedDescription, store, pid)
            return
        }
        do {
            guard relay.stillPaired else { throw RelayError.removed }
            try await uploadVideoAndSubmit(
                mp4: mp4, cover: cover, upload: upload, store: store, library: library,
                pid: pid, post: post, c: c, record: &record, schedule: schedule, relay: relay
            )
        } catch RelayError.uncertain {
            UploadResumeStore.shared.clear(jobId: record.id)
            unsure(&record, key)
        } catch {
            sendError = RouteFailure.say(error, way: relay.cfg.way, name: Self.publisherName(relay))
            record.platforms[key] = PubPlatform(state: .failed, message: sendError)
        }
        save(record, store, pid)
        phase = .sent
    }

    /// What a platform is told for a video from the library: the video, and the cover when one was picked.
    nonisolated static func clipPlatform(cover: Bool) -> [String: Any] {
        var v: [String: Any] = ["mode": "video", "video": "video.mp4"]
        if cover { v["cover"] = "cover.jpg" }
        return v
    }

    /// 小红书 or 朋友圈 with Live Photos, to a phone or iPad 发布机 (see LivePhoto): each Live photo as its own still plus its video,
    /// the other photos in the post's style at the platform's size whatever 出图 says (the phone there takes a group
    /// of nine at up to 200 MB; full-size pictures could go over).
    /// Another device's project as a 音乐图集: not yet (its photos are rendered there, the song is not sent along).
    static let remoteAlbum = "另一台设备的项目还不能发音乐图集，请在照片所在的设备上发，或在配乐里关闭「发表为音乐图集」"

    private func sendLive(store: Store, library: PhotoLibrary, pid: UUID, post: Post, c: PCollection?, items: [PItem],
                          live: Set<Int>, record: PubRecord, schedule: Date?, relay: Relay?, local: Bool = false,
                          album: DraftBGM? = nil) async {
        var record = record
        let key = post.platform.rawValue
        guard local || relay != nil else {
            sendError = PublishRun.noPublisher
            record.platforms[key] = PubPlatform(state: .failed, message: PublishRun.noPublisher)
            save(record, store, pid)
            phase = .sent
            return
        }
        // A 发布机 says what it publishes (`can`): one that is not a phone or iPad (`PublisherCan.xhsLive`) gets no Live post.
        let can = Machine.shared.can
        if !live.isEmpty, !local, !viaLiveDevice, !can.isEmpty, !can.contains(PublisherCan.xhsLive) {
            fail(&record, "这台发布机发不了实况照片", store, pid)
            return
        }
        // A 音乐图集 only to one that says it posts one (`PublisherCan.xhsAlbum`): one of before would drop the song.
        if album != nil, !local, let relay, !Machine.shared.postsAlbum(relay) {
            let name = Self.publisherName(relay)
            fail(&record, PublisherCan.isDevice(Machine.shared.can(of: relay)) ? "「\(name)」上的 OneFlow 还不能发音乐图集，请先更新"
                 : "「\(name)」不能发音乐图集，只有 iPad 和 iPhone 发布机可以", store, pid)
            return
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pubflow-live-\(record.id)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        var files: [URL] = []
        var videos: [Int: URL] = [:]
        for (i, it) in items.enumerated() {
            phase = .preparing(i + 1, items.count)
            guard library.has(it.id) else {
                fail(&record, PhotoFiles.isFile(it.id) ? "第 \(i + 1) 张的原文件找不到了" : "第 \(i + 1) 张已不在系统相册中", store, pid)
                return
            }
            let image = tmp.appendingPathComponent(String(format: "still-%02d.jpg", i + 1))
            if live.contains(i), let a = library.asset(it.id) {
                let n = i + 1
                let drawn: Bool
                do {
                    drawn = try await guarded(n, "画静态图", quiet: 60) { _ in
                        await self.picture(it, index: i, post: post, store: store, library: library, to: image, live: true)
                    }
                } catch {
                    fail(&record, "第 \(n) 张：\(error.localizedDescription)", store, pid)
                    return
                }
                guard drawn else {
                    fail(&record, "第 \(n) 张无法读取：可能尚未从 iCloud 下载", store, pid)
                    return
                }
                let raw = tmp.appendingPathComponent("raw-" + LivePhoto.videoName(i))
                let url = tmp.appendingPathComponent(LivePhoto.videoName(i))
                do {
                    try await guarded(n, "取实况视频", quiet: 90) { clock in
                        try await LivePhoto.exportVideo(a, to: raw, limit: false, progress: { clock.tick($0) })
                    }
                    let style = post.shownStyle(for: it.id, library: library)
                    let rawSize = (try? FileManager.default.attributesOfItem(atPath: raw.path)[.size] as? Int) ?? 0
                    if style.template == .none, post.aspect == .original, !it.isEdited, rawSize <= LivePhoto.maxVideoBytes {
                        try? FileManager.default.removeItem(at: url)
                        try FileManager.default.moveItem(at: raw, to: url)
                    } else {
                        let look: LiveStyle.Look? = try await guarded(n, "读原图", quiet: 60) { _ in
                            await LiveStyle.look(item: it, style: style, aspect: post.aspect, index: i,
                                                 signature: store.settings.signature, library: library, long: LivePhoto.videoPixels)
                        }
                        guard let look else { throw LivePhoto.Failure.noVideo }
                        // Said as what it does: 画边框 only when a border goes on it.
                        let framed = style.template.hasBorder || [.film135, .film120, .scan].contains(style.template)
                        try await guarded(n, framed ? "画边框" : "处理实况视频", quiet: 60) { clock in
                            try await LiveStyle.export(video: raw, to: url, look: look, progress: { clock.tick($0) })
                        }
                        try? FileManager.default.removeItem(at: raw)
                    }
                    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                    if size > LivePhoto.maxVideoBytes { throw LivePhoto.Failure.tooBig(size) }
                } catch {
                    fail(&record, "第 \(n) 张：\(error.localizedDescription)", store, pid)
                    return
                }
                files.append(image)
                videos[i] = url
            } else {
                guard await picture(it, index: i, post: post, store: store, library: library, to: image) else {
                    fail(&record, "第 \(i + 1) 张出图失败：可能尚未从 iCloud 下载", store, pid)
                    return
                }
                files.append(image)
            }
        }
        // 音乐图集: the song from the part picked to its end, as one file.
        var music: URL?
        var albumSpec: [String: Any]?
        if let album {
            let url = tmp.appendingPathComponent(AlbumMusic.fileName)
            do {
                let seconds = try await AlbumMusic.export(song: MusicStore.resolve(album.song, id: album.songID), start: album.start,
                                                          end: album.end, to: url)
                music = url
                albumSpec = AlbumMusic.spec(title: album.songTitle, seconds: seconds)
            } catch {
                fail(&record, "配乐：\(error.localizedDescription)", store, pid)
                return
            }
        }
        func spec(_ count: Int) -> [String: Any] {
            var s: [String: Any]
            if videos.isEmpty, albumSpec != nil {
                s = ["mode": "images", "count": count]
                if post.visibility == "private" { s["visibility"] = "private" }
                if post.suggestTopics == false { s["suggest"] = false }
            } else {
                s = LivePhoto.platform(count: count, live: Array(videos.keys), visibility: post.visibility,
                                       suggest: post.suggestTopics != false, moments: post.platform == .mo)
            }
            if let albumSpec { s["album"] = albumSpec }
            return s
        }
        // A 音乐图集 is tagged where the photos were, as any 小红书 of photos.
        var place: String?
        if albumSpec != nil, let p = store.project(pid) { place = await Self.sentPlace(p, post, library: library) }
        if local {
            guard let p = store.project(pid) else { return }
            var manifest = Self.manifest(record.id, p, post, c, images: files.count)
            manifest["platforms"] = [key: spec(files.count)]
            if let place { manifest["place"] = place }
            var stills: [String: URL] = [:]
            var movies: [String: URL] = [:]
            for i in files.indices {
                stills[LivePhoto.imageName(i)] = files[i]
                if let v = videos[i] { movies[LivePhoto.videoName(i)] = v }
            }
            // The song goes in the job's folder by its name, as the videos do.
            if let music { movies[AlbumMusic.fileName] = music }
            await sendOnDevice(store: store, library: library, pid: pid, post: post, items: items, record: record,
                               manifest: manifest, stills: stills, videos: movies)
            return
        }
        guard let relay else { return }
        do {
            guard relay.stillPaired else { throw RelayError.removed }
            var attachments: [(String, URL)] = []
            for i in files.indices {
                attachments.append((LivePhoto.imageName(i), files[i]))
                if let video = videos[i] { attachments.append((LivePhoto.videoName(i), video)) }
            }
            if let music { attachments.append((AlbumMusic.fileName, music)) }
            guard let p = store.project(pid) else { return }
            var manifest = Self.manifest(record.id, p, post, c, images: files.count)
            manifest["platforms"] = [key: spec(files.count)]
            if let place { manifest["place"] = place }
            if let schedule { manifest["schedule"] = ISO8601DateFormatter().string(from: schedule) }
            Self.stamp(&manifest, post)
            Self.stampXHS(&manifest, post, publisher: relay.cfg.publisher ?? DeviceTarget.current)
            let needsLargeCheck = attachments.contains { Clip.size($0.1) > RelayUpload.chunkThreshold }
            let upload = await Self.partsCap(relay, ask: needsLargeCheck)
            if relay.canUseBackgroundUpload {
                prepared = true
                phase = .uploading(1, attachments.count)
                defer { uploadProgress = nil }
                let manifestData = try Self.encodeManifest(manifest)
                try BackgroundUploader.shared.beginJob(
                    jobId: record.id, relay: relay, expectedCount: attachments.count, trackPhotoReceipt: false,
                    projectId: pid, postId: id, platformKey: key, scheduled: schedule != nil
                )
                for (name, url) in attachments {
                    let sz = Clip.size(url)
                    if let upload, upload.shouldChunk(name: name, bytes: sz) {
                        try await BackgroundUploader.shared.enqueueChunkedFile(
                            jobId: record.id, relay: relay, remoteName: name, file: url, partBytes: upload.chunkSize(for: sz)
                        )
                    } else {
                        let ctype = name.hasSuffix(".mov") ? "video/quicktime" : name == AlbumMusic.fileName ? "audio/mp4" : "image/jpeg"
                        try BackgroundUploader.shared.enqueueFile(
                            jobId: record.id, fileKey: name, remotePath: "jobs/\(record.id)/files/\(name)",
                            sourceURL: url, contentType: ctype
                        )
                    }
                }
                BackgroundUploader.shared.armSubmit(jobId: record.id, manifestData: manifestData, expectedCount: nil)
                try await BackgroundUploader.shared.waitForJob(
                    record.id,
                    onFileDone: { [weak self] done, total in
                        Task { @MainActor in self?.phase = .uploading(min(done + 1, total), total) }
                    },
                    onProgress: { [weak self] prog in
                        Task { @MainActor in self?.uploadProgress = prog }
                    }
                )
                record.platforms[key] = PubPlatform(state: schedule == nil ? .queued : .scheduled)
            } else {
                try await uploadAttachments(attachments, job: record.id, relay: relay, upload: upload)
                guard relay.stillPaired else { throw RelayError.removed }
                try await relay.submit(job: record.id, manifest: manifest)
                record.platforms[key] = PubPlatform(state: schedule == nil ? .queued : .scheduled)
            }
        } catch RelayError.uncertain {
            unsure(&record, key)
        } catch {
            sendError = RouteFailure.say(error, way: relay.cfg.way, name: Self.publisherName(relay))
            record.platforms[key] = PubPlatform(state: .failed, message: sendError)
        }
        save(record, store, pid)
        phase = .sent
        // The other photos' copies for the album (a Live photo's own original is in the library already).
        if sendError == nil {
            let others = items.indices.filter { !live.contains($0) }
            await keepCopies(others.map { items[$0] }, indices: others, post: post, store: store, library: library)
        }
    }

    @MainActor
    static func sentPlace(_ p: Project, _ post: Post, library: PhotoLibrary) async -> String? {
        guard post.platform == .xhs || post.platform == .mo else { return nil }
        let place: String
        if let set = p.draft(of: post.id)?.place { place = set } else { place = await Self.place(p, post, library: library) }
        return place.isEmpty ? nil : place
    }

    @MainActor
    static func place(_ p: Project, _ post: Post, library: PhotoLibrary) async -> String {
        let typed = post.isClip ? "" : post.styleNow.manual.location.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return typed }
        // A video: where it was shot.
        for item in (post.clip.map { [$0] } ?? Array(post.ids.prefix(12))).compactMap({ p.item($0) }) {
            if let area = area(await PhotoInfoCache.shared.info(for: item, library: library).place) { return area }
        }
        return ""
    }

    /// The place in a reverse-geocoded name, without the country: "中国 青山" → "青山"; nil for a country alone.
    static func area(_ geocoded: String?) -> String? {
        let parts = (geocoded ?? "").split(separator: " ").map(String.init)
        return parts.count > 1 ? parts.dropFirst().joined(separator: " ") : nil
    }

    nonisolated static func stamp(_ m: inout [String: Any], _ post: Post) {
        let k = post.platform.rawValue
        // A pick on another paired 发布机 is "<id>@<发布机>": that 发布机 is told the id alone.
        guard let a = post.account.map({ String($0.prefix { $0 != "@" }) }), a != RelayAccount.main,
              var ps = m["platforms"] as? [String: Any],
              var spec = ps[k] as? [String: Any] else { return }
        spec["account"] = a
        ps[k] = spec
        m["platforms"] = ps
    }

    static func stampXHS(_ m: inout [String: Any], _ post: Post, publisher: String) {
        stampSuggest(&m, post)
        guard post.platform == .xhs, var ps = m["platforms"] as? [String: Any], var spec = ps[Platform.xhs.rawValue] as? [String: Any],
              spec["mode"] as? String != "live" else { return }
        if post.visibility == "private" { spec["visibility"] = "private" }
        ps[Platform.xhs.rawValue] = spec
        m["platforms"] = ps
    }

    /// 小红书 and 抖音: their suggested topics and 活动 left out when the post has 带平台推荐话题 unticked (`Post.suggestTopics`).
    static func stampSuggest(_ m: inout [String: Any], _ post: Post, requested: Bool? = nil) {
        guard [.xhs, .dy].contains(post.platform), (requested ?? post.suggestTopics) == false || !ModelConsent.current.allowed,
              var ps = m["platforms"] as? [String: Any],
              var spec = ps[post.platform.rawValue] as? [String: Any] else { return }
        spec["suggest"] = false
        ps[post.platform.rawValue] = spec
        m["platforms"] = ps
    }

    static func partsCap(_ relay: Relay, ask: Bool = true) async -> RelayUpload? {
        guard relay.cfg.way == .server else { return nil }
        if ask, let w = try? await relay.worker() { return w.upload }
        return serverSaidParts(relay)
    }

    /// What the server said of parts when the 发布机 picked was last read through it; nil unless both this post and that
    /// reading went through the server.
    static func serverSaidParts(_ relay: Relay) -> RelayUpload? {
        guard relay.cfg.way == .server, Machine.shared.way == .server else { return nil }
        return Machine.shared.reported?.upload
    }

    private func uploadPhotos(_ files: [URL], job: String, relay: Relay) async throws {
        if relay.cfg.way == .server {
            pendingPhotos = Set(files.indices.map { $0 + 1 })
            try PhotoUploadReceipt.write(pendingPhotos.sorted(), job: job)
        }
        try await uploadAttachments(files.enumerated().map { (String(format: "%02d.jpg", $0.offset + 1), $0.element) },
                                    job: job, relay: relay)
    }

    private func uploadAttachments(_ files: [(String, URL)], job: String, relay: Relay, upload: RelayUpload? = nil) async throws {
        guard !files.isEmpty else { return }
        defer { photoRetry = nil }
        prepared = true
        phase = .uploading(1, files.count)
        try await Relay.transfer(files.count, progress: { done in
            self.phase = .uploading(min(done + 1, files.count), files.count)
        }) { index in
            let (name, url) = files[index]
            if name.hasSuffix(".mov") {
                do { try await relay.upload(job: job, name: name, file: url, type: "video/quicktime", parts: upload) }
                catch RelayError.http(404, _) { throw LivePhoto.Failure.oldRelay }
            } else if name == AlbumMusic.fileName {
                do { try await relay.upload(job: job, name: name, file: url, type: "audio/mp4", parts: upload) }
                catch RelayError.http(404, _) { throw AlbumMusic.Failure.oldRelay }
            } else {
                if let upload, upload.shouldChunk(name: name, bytes: Clip.size(url)) {
                    try await relay.upload(job: job, name: name, file: url, type: "image/jpeg", parts: upload)
                } else {
                    let data = try Data(contentsOf: url, options: .mappedIfSafe)
                    guard relay.cfg.way == .server else {
                        return try await relay.upload(job: job, name: name, data: data)
                    }
                    let number = Int(url.deletingPathExtension().lastPathComponent) ?? (index + 1)
                    do {
                        try await relay.upload(job: job, name: name, data: data) { attempt in
                            await MainActor.run { self.photoRetry = (number, attempt) }
                        }
                    } catch let error as RelayError {
                        let reason = error.interruptedUpload
                            ? "补传 4 次仍未传完。请检查网络后重新发布。"
                            : "上传失败。" + RouteFailure.say(error, way: .server, name: "")
                        throw PhotoTransferError(number: number, reason: reason)
                    }
                    try await self.receivedPhoto(number, job: job)
                }
            }
        }
    }

    private func receivedPhoto(_ number: Int, job: String) throws {
        if photoRetry?.number == number { photoRetry = nil }
        guard pendingPhotos.remove(number) != nil else { return }
        try PhotoUploadReceipt.write(pendingPhotos.sorted(), job: job)
    }

    private static func manifest(_ jid: String, _ p: Project, _ post: Post, _ c: PCollection?, images: Int) -> [String: Any] {
        var m: [String: Any] = [
            "id": jid, "project": p.name, "collection": c?.name ?? p.name,
            "title": post.caption.title, "body": post.caption.body, "tags": post.caption.tags,
            "images": (0..<images).map { String(format: "%02d.jpg", $0 + 1) },
            "confirm": true,
        ]
        // A run for checking the whole path (PUBFLOW_DRY_RUN=1 in the environment the app was started with): the 发布机
        // fills the forms and stops before 发布, whatever the relay is.
        if ProcessInfo.processInfo.environment["PUBFLOW_DRY_RUN"] == "1" { m["dry"] = true }
        return m
    }

    private static func encodeManifest(_ manifest: [String: Any]) throws -> Data {
        var m = manifest
        #if DEBUG
        if DemoSeed.enabled && UserDefaults.standard.bool(forKey: "pfDry") { m["dry"] = true }
        #endif
        return try JSONSerialization.data(withJSONObject: m)
    }

    private struct PictureTaskSpec: Sendable {
        let index: Int
        let item: PItem
        let name: String
        let dest: URL
        let style: FrameStyle
        let aspect: PostAspect
        let full: Bool
        let live: Bool
        let signature: SignatureSettings
        let isFile: Bool
        let fileURL: URL?
        let asset: PHAsset?
        let cachedInfo: PhotoInfo?
        let cacheKey: PublishRenderCache.Key
    }

    private static func renderConcurrency(full: Bool) -> Int {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        #if targetEnvironment(macCatalyst)
        return full ? min(4, max(2, cores / 2)) : min(6, max(2, cores))
        #else
        return full ? min(3, max(2, cores / 2)) : min(4, max(2, cores))
        #endif
    }

    /// `sources`: originals fetched from another device, by photo.
    private func buildSpecs(_ items: [PItem], post: Post, store: Store, library: PhotoLibrary,
                            dir: URL, quality: PublishQuality? = nil, live: Bool = false,
                            sources: [String: URL] = [:]) -> [PictureTaskSpec] {
        let full = (quality ?? store.settings.quality) == .original
        let aspect = post.aspect
        let sig = store.settings.signature
        return items.enumerated().map { (i, it) in
            let name = String(format: "%02d.jpg", i + 1)
            let dest = dir.appendingPathComponent(name)
            let style = live ? post.shownStyle(for: it.id, library: library) : post.frameStyle(for: it.id)
            let isFile = sources[it.id] != nil || PhotoFiles.isFile(it.id)
            let fileURL = sources[it.id] ?? (isFile ? PhotoFiles.shared.url(for: it.id) : nil)
            let asset = isFile ? nil : library.asset(it.id)
            let key = PublishRenderCache.Key(
                itemID: it.id, index: i, w: it.w, h: it.h, geo: it.geo, adjust: it.adjust, seed: it.seed,
                style: style, aspect: aspect, full: full, live: live, signature: sig
            )
            return PictureTaskSpec(
                index: i, item: it, name: name, dest: dest, style: style, aspect: aspect,
                full: full, live: live, signature: sig, isFile: isFile, fileURL: fileURL,
                asset: asset, cachedInfo: PhotoInfoCache.shared.cached(it.id), cacheKey: key
            )
        }
    }

    private nonisolated static func renderOne(_ spec: PictureTaskSpec, to dest: URL) async -> Bool {
        let maxPx = spec.full ? Output.fullPixel(w: spec.item.w, h: spec.item.h, limit: .publish) : 3200
        let loaded: (SourcePhoto, PhotoInfo)?
        if spec.isFile {
            guard let u = spec.fileURL else { return false }
            loaded = PhotoSource.load(file: u, maxPixel: maxPx)
        } else {
            guard let a = spec.asset else { return false }
            loaded = await PhotoSource.loadWithInfo(a, maxPixel: maxPx)
        }
        guard let (src, rawInfo) = loaded else { return false }
        var info: PhotoInfo
        if let hit = spec.cachedInfo {
            info = hit
        } else {
            info = rawInfo.merged(with: spec.item)
            let toStore = info
            let id = spec.item.id
            Task { @MainActor in
                if PhotoInfoCache.shared.cached(id) == nil { PhotoInfoCache.shared.store(toStore, for: id) }
            }
        }
        if spec.style.show.location, spec.style.manual.location.trimmingCharacters(in: .whitespaces).isEmpty,
           info.place == nil, let la = info.lat, let lo = info.lon {
            info.place = await PhotoInfoCache.shared.place(la, lo)
        }
        let finalInfo = Output.info(info, index: spec.index)
        if spec.full {
            let img = Output.renderFull(src, item: spec.item, style: spec.style, info: finalInfo, aspect: spec.aspect, signature: spec.signature, limit: .publish)
            return Output.write(img, to: dest, quality: 0.95, limit: Output.publishBytes)
        }
        let canvas = CanvasSpec.published(spec.aspect, style: spec.style, large: false)
        return Output.write(Output.render(src, item: spec.item, style: spec.style, info: finalInfo, canvas: canvas, signature: spec.signature), to: dest, quality: 0.92)
    }

    /// Parallel bounded rendering for local / on-phone paths (preserves exact output file ordering).
    private func renderPicturesParallel(_ items: [PItem], post: Post, store: Store, library: PhotoLibrary,
                                        to dir: URL, renderCache: PublishRenderCache?, sources: [String: URL] = [:],
                                        record: inout PubRecord, pid: UUID) async -> [URL]? {
        let specs = buildSpecs(items, post: post, store: store, library: library, dir: dir, sources: sources)
        guard !specs.isEmpty else { return [] }
        phase = .preparing(1, specs.count)
        let concurrency = Self.renderConcurrency(full: specs[0].full)
        var doneCount = 0
        var failedIndex: Int?
        await withTaskGroup(of: (Int, Bool).self) { group in
            var next = 0
            func submit(_ spec: PictureTaskSpec) {
                group.addTask(priority: .userInitiated) {
                    let ok: Bool
                    if let renderCache {
                        ok = await renderCache.materialize(key: spec.cacheKey, to: spec.dest) { slot in
                            await Self.renderOne(spec, to: slot)
                        }
                    } else {
                        ok = await Self.renderOne(spec, to: spec.dest)
                    }
                    return (spec.index, ok)
                }
            }
            while next < min(concurrency, specs.count) {
                submit(specs[next])
                next += 1
            }
            for await (idx, ok) in group {
                if !ok {
                    if failedIndex == nil || idx < failedIndex! { failedIndex = idx }
                    group.cancelAll()
                    break
                }
                doneCount += 1
                phase = .preparing(min(doneCount + 1, specs.count), specs.count)
                if next < specs.count {
                    submit(specs[next])
                    next += 1
                }
            }
        }
        if let bad = failedIndex {
            fail(&record, "第 \(bad + 1) 张出图失败：可能尚未从 iCloud 下载", store, pid)
            return nil
        }
        return specs.map(\.dest)
    }

    /// Pipelined parallel render + streaming upload + submit for remote photo/article posts.
    /// - For `.server`: enqueues each JPEG into `BackgroundUploader` (`URLSessionConfiguration.background`) the instant it
    ///   finishes rendering, then arms the manifest so uploads continue and auto-submit even if the user leaves OneFlow or locks the screen.
    /// - For `.lan` / `.icloud`: streams each finished JPEG immediately into concurrent upload workers overlapping render and upload.
    /// Returns `false` if a photo failed to render (and already updated `record` + `phase`).
    private func renderAndSubmitPhotos(
        items: [PItem], post: Post, store: Store, library: PhotoLibrary, dir: URL, job jid: String,
        relay: Relay, quality: PublishQuality?, renderCache: PublishRenderCache?, pid: UUID,
        platformKey: String, scheduled: Bool, record: inout PubRecord, placeTask: Task<String?, Never>?,
        buildManifest: @MainActor (Int, String?) -> [String: Any]
    ) async throws -> Bool {
        let specs = buildSpecs(items, post: post, store: store, library: library, dir: dir, quality: quality)
        let total = specs.count
        if total == 0 {
            prepared = true
            let placeVal = await placeTask?.value
            let manifest = buildManifest(0, placeVal)
            guard relay.stillPaired else { throw RelayError.removed }
            try await relay.submit(job: jid, manifest: manifest)
            return true
        }

        let concurrency = Self.renderConcurrency(full: specs[0].full)
        phase = .preparing(1, total)

        if relay.canUseBackgroundUpload {
            // Prepare persistent background upload job & receipt upfront so photo #1 starts uploading immediately once rendered.
            // For 原图画质 (or when cached worker already advertises anyFile), large photos (> 2 MB) automatically chunk.
            let uploadCap: RelayUpload?
            if let cached = Self.serverSaidParts(relay) {
                uploadCap = cached
            } else if specs[0].full {
                uploadCap = (try? await relay.worker())?.upload
            } else {
                uploadCap = nil
            }
            pendingPhotos = Set(1...total)
            try PhotoUploadReceipt.write(Array(1...total), job: jid)
            try BackgroundUploader.shared.beginJob(
                jobId: jid, relay: relay, expectedCount: total, trackPhotoReceipt: true,
                projectId: pid, postId: id, platformKey: platformKey, scheduled: scheduled
            )
            var renderedCount = 0
            var failedRenderIndex: Int?
            var earlyUploadError: Error?

            await withTaskGroup(of: (Int, Bool, Error?).self) { group in
                var next = 0
                func submit(_ spec: PictureTaskSpec) {
                    group.addTask(priority: .userInitiated) {
                        if let bgErr = BackgroundUploader.shared.failure(for: jid) {
                            return (spec.index, true, bgErr)
                        }
                        let ok: Bool
                        if let renderCache {
                            ok = await renderCache.materialize(key: spec.cacheKey, to: spec.dest) { slot in
                                await Self.renderOne(spec, to: slot)
                            }
                        } else {
                            ok = await Self.renderOne(spec, to: spec.dest)
                        }
                        guard ok else { return (spec.index, false, nil) }
                        do {
                            let sz = Clip.size(spec.dest)
                            if let uploadCap, uploadCap.shouldChunk(name: spec.name, bytes: sz) {
                                try await BackgroundUploader.shared.enqueueChunkedFile(
                                    jobId: jid, relay: relay, remoteName: spec.name, file: spec.dest,
                                    partBytes: uploadCap.chunkSize(for: sz), photoNumber: spec.index + 1
                                )
                            } else {
                                try BackgroundUploader.shared.enqueueFile(
                                    jobId: jid, fileKey: spec.name, remotePath: "jobs/\(jid)/files/\(spec.name)",
                                    sourceURL: spec.dest, contentType: "image/jpeg", photoNumber: spec.index + 1
                                )
                            }
                            return (spec.index, true, nil)
                        } catch {
                            return (spec.index, true, error)
                        }
                    }
                }
                while next < min(concurrency, total) {
                    submit(specs[next])
                    next += 1
                }
                for await (idx, ok, err) in group {
                    if let err {
                        earlyUploadError = err
                        group.cancelAll()
                        break
                    }
                    if !ok {
                        if failedRenderIndex == nil || idx < failedRenderIndex! { failedRenderIndex = idx }
                        group.cancelAll()
                        break
                    }
                    renderedCount += 1
                    phase = .preparing(min(renderedCount + 1, total), total)
                    if next < total {
                        submit(specs[next])
                        next += 1
                    }
                }
            }

            if let bad = failedRenderIndex {
                BackgroundUploader.shared.cancelJob(jid)
                try? PhotoUploadReceipt.clear(jid)
                fail(&record, "第 \(bad + 1) 张出图失败：可能尚未从 iCloud 下载", store, pid)
                return false
            }
            if let earlyUploadError {
                BackgroundUploader.shared.cancelJob(jid)
                throw earlyUploadError
            }

            prepared = true
            phase = .uploading(1, total)
            let placeVal = await placeTask?.value
            let manifest = buildManifest(total, placeVal)
            guard relay.stillPaired else {
                BackgroundUploader.shared.cancelJob(jid)
                throw RelayError.removed
            }
            let manifestData = try Self.encodeManifest(manifest)
            BackgroundUploader.shared.armSubmit(jobId: jid, manifestData: manifestData, expectedCount: nil)
            defer {
                photoRetry = nil
                uploadProgress = nil
            }
            try await BackgroundUploader.shared.waitForJob(
                jid,
                onFileDone: { [weak self] done, count in
                    Task { @MainActor in
                        self?.photoRetry = nil
                        self?.phase = .uploading(min(done + 1, total), total)
                    }
                },
                onRetry: { [weak self] number, attempt in
                    Task { @MainActor in self?.photoRetry = (number, attempt) }
                },
                onProgress: { [weak self] prog in
                    Task { @MainActor in self?.uploadProgress = prog }
                }
            )
            return true
        }

        // Non-server path (.lan / .icloud): pipeline bounded parallel renders directly into concurrent uploads.
        var renderedCount = 0
        var uploadedCount = 0
        var failedRenderIndex: Int?
        var uploadError: Error?

        enum PipeEvent {
            case rendered(Int, Bool)
            case uploaded(Error?)
        }

        let uploadLimit = relay.cfg.cloud == true ? 4 : 6
        await withTaskGroup(of: PipeEvent.self) { group in
            var nextRender = 0
            var activeRenders = 0
            var readyQueue: [PictureTaskSpec] = []
            var activeUploads = 0

            func pumpRenders() {
                while activeRenders < concurrency, nextRender < total, failedRenderIndex == nil, uploadError == nil {
                    let spec = specs[nextRender]
                    nextRender += 1
                    activeRenders += 1
                    group.addTask(priority: .userInitiated) {
                        let ok: Bool
                        if let renderCache {
                            ok = await renderCache.materialize(key: spec.cacheKey, to: spec.dest) { slot in
                                await Self.renderOne(spec, to: slot)
                            }
                        } else {
                            ok = await Self.renderOne(spec, to: spec.dest)
                        }
                        return .rendered(spec.index, ok)
                    }
                }
            }

            func pumpUploads() {
                while activeUploads < uploadLimit, !readyQueue.isEmpty, failedRenderIndex == nil, uploadError == nil {
                    let spec = readyQueue.removeFirst()
                    activeUploads += 1
                    group.addTask(priority: .userInitiated) {
                        do {
                            if relay.cfg.cloud == true {
                                try await relay.upload(job: jid, name: spec.name, file: spec.dest, type: "image/jpeg")
                            } else {
                                let data = try Data(contentsOf: spec.dest, options: .mappedIfSafe)
                                try await relay.upload(job: jid, name: spec.name, data: data)
                            }
                            return .uploaded(nil)
                        } catch {
                            return .uploaded(error)
                        }
                    }
                }
            }

            pumpRenders()
            for await event in group {
                switch event {
                case let .rendered(idx, ok):
                    activeRenders -= 1
                    if !ok {
                        if failedRenderIndex == nil || idx < failedRenderIndex! { failedRenderIndex = idx }
                        group.cancelAll()
                        break
                    }
                    renderedCount += 1
                    if renderedCount == total {
                        prepared = true
                        phase = .uploading(min(uploadedCount + 1, total), total)
                    } else {
                        phase = .preparing(min(renderedCount + 1, total), total)
                    }
                    readyQueue.append(specs[idx])
                    pumpRenders()
                    pumpUploads()
                case let .uploaded(err):
                    activeUploads -= 1
                    if let err {
                        uploadError = err
                        group.cancelAll()
                        break
                    }
                    uploadedCount += 1
                    if prepared {
                        phase = .uploading(min(uploadedCount + 1, total), total)
                    }
                    pumpUploads()
                }
            }
        }

        if let bad = failedRenderIndex {
            fail(&record, "第 \(bad + 1) 张出图失败：可能尚未从 iCloud 下载", store, pid)
            return false
        }
        if let uploadError { throw uploadError }
        let placeVal = await placeTask?.value
        let manifest = buildManifest(total, placeVal)
        guard relay.stillPaired else { throw RelayError.removed }
        try await relay.submit(job: jid, manifest: manifest)
        return true
    }

    /// One published picture written to `url` as a JPEG: at the platform's size (适应平台) or at the photo's own
    /// resolution (原图画质, within `Output.FullSize.publish` and the relay's 30 MB). `quality` overrides 出图.
    private func picture(_ it: PItem, index i: Int, post: Post, store: Store, library: PhotoLibrary, to url: URL,
                         quality: PublishQuality? = nil, live: Bool = false) async -> Bool {
        guard library.has(it.id) else { return false }
        let full = (quality ?? store.settings.quality) == .original
        let style = live ? post.shownStyle(for: it.id, library: library) : post.frameStyle(for: it.id)
        let isFile = PhotoFiles.isFile(it.id)
        let spec = PictureTaskSpec(
            index: i, item: it, name: url.lastPathComponent, dest: url, style: style, aspect: post.aspect,
            full: full, live: live, signature: store.settings.signature, isFile: isFile,
            fileURL: isFile ? PhotoFiles.shared.url(for: it.id) : nil,
            asset: isFile ? nil : library.asset(it.id),
            cachedInfo: PhotoInfoCache.shared.cached(it.id),
            cacheKey: PublishRenderCache.Key(itemID: it.id, index: i, w: it.w, h: it.h, geo: it.geo, adjust: it.adjust,
                                             seed: it.seed, style: style, aspect: post.aspect, full: full, live: live,
                                             signature: store.settings.signature)
        )
        return await Task.detached(priority: .userInitiated) {
            await Self.renderOne(spec, to: url)
        }.value
    }

    private func keepCopies(_ items: [PItem], indices: [Int]? = nil, post: Post, store: Store, library: PhotoLibrary,
                            project: Project? = nil, sources: [String: URL] = [:]) async {
        guard real, store.settings.keepOutputs, !items.isEmpty else { return }
        let out = await AlbumSaver.save(items, styles: post.albumStyles, indices: indices, store: store, library: library,
                                        project: project, sources: sources)
        copyNote = out.failed > 0 ? "\(out.failed) 张未能存入相簿" : nil
    }

    private func unsure(_ record: inout PubRecord, _ key: String) {
        unconfirmed = true
        record.platforms[key] = PubPlatform(state: .uploading, message: RelayError.uncertain.localizedDescription)
    }

    /// One step of making a Live Photo: its name goes on the 出图 line while it runs (with the percent when it has one), and
    /// when it reports no progress for `quiet` seconds it is given up with the step named, instead of waiting without end.
    private func guarded<T: Sendable>(_ n: Int, _ what: String, quiet: Double,
                                      _ work: @escaping @MainActor @Sendable (StepClock) async throws -> T) async throws -> T {
        let clock = StepClock()
        step = "第 \(n) 张 · \(what)"
        defer { step = nil }
        #if DEBUG
        let stall = UserDefaults.standard.string(forKey: "pfStall") == what
        #else
        let stall = false
        #endif
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            let job = Task {
                do {
                    if stall { try await Task.sleep(for: .seconds(3600)) }
                    let value = try await work(clock)
                    if clock.finish() { cont.resume(returning: value) }
                } catch {
                    if clock.finish() { cont.resume(throwing: error) }
                }
            }
            Task { @MainActor in
                while !clock.done {
                    try? await Task.sleep(for: .milliseconds(500))
                    if clock.done { break }
                    let idle = clock.idle
                    let percent = clock.fraction.map { " \(Int($0 * 100))%" } ?? ""
                    self.step = "第 \(n) 张 · \(what)\(percent)" + (idle > 15 ? "（\(Int(idle)) 秒没有进展）" : "")
                    if idle > quiet, clock.finish() {
                        job.cancel()
                        cont.resume(throwing: LivePhoto.Failure.stalled(what, Int(idle)))
                    }
                }
            }
        }
    }

    private func fail(_ record: inout PubRecord, _ message: String, _ store: Store, _ pid: UUID) {
        record.error = message
        for k in Array(record.platforms.keys) { record.platforms[k] = PubPlatform(state: .failed, message: message) }
        save(record, store, pid)
        if !takenBack(record) { phase = .failed(message) }
    }

    /// Every record this run writes goes through here: once it was taken back on the phone, its 已撤回 stays and the
    /// run says so instead of what became of the stopped upload.
    private func save(_ record: PubRecord, _ store: Store, _ pid: UUID) {
        if takenBack(record) {
            sendError = PublishRun.takenBackNote
            phase = .failed(PublishRun.takenBackNote)
            return
        }
        store.setRecord(record, post: id, pid: pid)
    }

    private func takenBack(_ record: PubRecord) -> Bool {
        Self.takenBack.contains(record.id) || jobId.map(Self.takenBack.contains) == true
    }

    static var takenBack = Set<String>()
    static let takenBackNote = "已撤回"

    /// 撤回 pressed while this phone is still making or uploading job `jid`: the upload stops here and nothing of it is
    /// submitted later (the relay alone could not stop it: the phone went on sending and handed the job over afterwards,
    /// or, cut and not yet uploaded, the relay knew nothing to take back). False when the phone is not on it.
    static func takeBackHere(_ jid: String) -> Bool {
        guard inFlight.contains(jid) || Clip.sending.contains(jid) || BackgroundUploader.shared.isActive(jid) else { return false }
        takenBack.insert(jid)
        BackgroundUploader.shared.stop(jid)
        try? PhotoUploadReceipt.clear(jid)
        return true
    }
}

/// Several posts published one after another (全部发布), or just one.
@MainActor
final class PublishBatch: ObservableObject {
    @Published var runs: [PublishRun] = []
    @Published var started = false
    @Published var done = false
    /// 撤回 pressed on the sheet while it uploads: those not begun yet are not begun.
    var stopped = false

    /// `onDevice`: 发布方式 「在这台设备上发」, with `real` for 正式发布 (default 试运行): the posts that device can publish go
    /// through it, the others where they went before.
    /// `here`: the posts whose account is logged in on this device, which publishes them itself whatever the rest do.
    func start(store: Store, library: PhotoLibrary, pid: UUID, posts: [UUID], schedule: Date?, onDevice: Bool = false,
               here: Set<UUID> = [], real: Bool = false) {
        started = true
        // Whether that 发布机 publishes 朋友圈 itself, as it said last: fixed for the batch too.
        let machine = Machine.shared
        let moments = machine.momentsGoTo
        // The 发布机 for the whole batch, as it stands now: the usual way, or through iCloud when that is the way it answers.
        let relay = Relay.sending
        // 朋友圈 goes to the one paired beside it when it cannot post it itself.
        let momentsRelay = machine.takesMoments ? nil : machine.standInRelay
        // 实况 goes to the one paired beside it when the one picked cannot post it (a Mac).
        let liveRelay = machine.takesLive ? nil : machine.liveRelay
        runs = posts.map { PublishRun(post: $0, moments: moments, onDevice: onDevice || here.contains($0), real: real) }
        Task {
            await executeRuns(store: store, library: library, pid: pid, schedule: schedule,
                              relay: relay, momentsRelay: momentsRelay, liveRelay: liveRelay)
            done = true
        }
    }

    /// Runs a batch synchronously (also used by performance & integration tests).
    /// Shares one `PublishRenderCache` across every platform so multi-platform publishes render shared photos only once,
    /// and runs remote photo/article posts concurrently so all platforms enter `BackgroundUploader` immediately.
    func runBatch(store: Store, library: PhotoLibrary, pid: UUID, posts: [UUID], schedule: Date?,
                  relay: Relay?, momentsRelay: Relay? = nil, liveRelay: Relay? = nil,
                  onDevice: Bool = false, here: Set<UUID> = [], real: Bool = false, moments: Bool = false) async {
        started = true
        runs = posts.map { PublishRun(post: $0, moments: moments, onDevice: onDevice || here.contains($0), real: real) }
        await executeRuns(store: store, library: library, pid: pid, schedule: schedule,
                          relay: relay, momentsRelay: momentsRelay, liveRelay: liveRelay)
        done = true
    }

    private func executeRuns(store: Store, library: PhotoLibrary, pid: UUID, schedule: Date?,
                             relay: Relay?, momentsRelay: Relay?, liveRelay: Relay?) async {
        let cache = PublishRenderCache()
        let list = runs
        let p = store.project(pid)

        // Partition into concurrent remote photo/article runs vs sequential runs (onDevice UI driving, 朋友圈 album order, video).
        var concurrentRuns: [PublishRun] = []
        var sequentialRuns: [PublishRun] = []
        for r in list {
            if let post = p?.post(r.id),
               let p,
               !(r.onDevice && OnDevicePublisher.eligible(post, in: p)),
               !PublishRun.onPhone(post, moments: r.momentsToPublisher),
               !post.isClip, !post.isVideo {
                concurrentRuns.append(r)
            } else {
                sequentialRuns.append(r)
            }
        }

        if concurrentRuns.count > 1 {
            await withTaskGroup(of: Void.self) { group in
                for r in concurrentRuns {
                    group.addTask { @MainActor in
                        await r.start(store: store, library: library, pid: pid, schedule: schedule,
                                      relay: relay, momentsRelay: momentsRelay, liveRelay: liveRelay, renderCache: cache)
                    }
                }
            }
        } else {
            for r in concurrentRuns {
                await r.start(store: store, library: library, pid: pid, schedule: schedule,
                              relay: relay, momentsRelay: momentsRelay, liveRelay: liveRelay, renderCache: cache)
            }
        }
        for r in sequentialRuns where !stopped {
            await r.start(store: store, library: library, pid: pid, schedule: schedule,
                          relay: relay, momentsRelay: momentsRelay, liveRelay: liveRelay, renderCache: cache)
        }
        await cache.cleanup()
    }
}

struct PublishSheet: View {
    let pid: UUID
    let posts: [UUID]
    var offer: [UUID] = []
    @State private var also: Set<UUID> = []
    @State private var dropped: Set<UUID> = []
    /// What the 发布机 paired cannot do for these posts, said when 发布 is pressed.
    @State private var showBlock = false
    @State private var blockMessage = ""
    @State private var blockButton = ""
    /// The block above is one 当场发 can get past: its button opens the page that sets this device up.
    @State private var blockSetup = false
    @State private var blockVPN = false
    @State private var showSetup = false
    @State private var loginFor: LoginTarget?
    /// 去换号: the platform's page in 设置 → 平台, where 切换 is.
    @State private var switchFor: PlatformPick?
    /// 「在这台设备上发」 last picked (kept from one sheet to the next), and 正式发布 on it (not kept: 试运行 every time, in
    /// test builds only; the package people install always posts, `real`).
    @AppStorage("publish.onDevice") private var onDevicePick = false
    @State private var realPublish = false
    /// Where each post goes, picked on its row: true this device, false a 发布机; none picked, as above.
    @State private var localPick: [UUID: Bool] = [:]
    private var real: Bool { Build.testing ? realPublish : true }
    @State private var checking = false
    /// What each video of these 发布稿 is, for the line that says what will happen to it.
    @State private var clipFacts: [String: Clip.Facts] = [:]
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    @EnvironmentObject private var router: Router
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var batch = PublishBatch()
    @ObservedObject private var machine = Machine.shared
    @ObservedObject private var book = PublisherBook.shared
    /// Another device's project (跨设备项目): held back while that device cannot be reached; its own 发布机 needs no photos sent.
    @ObservedObject private var space = SpaceSync.shared
    @State private var when = 0
    @State private var timeGone = false
    /// 自定义: the time picked (the next full hour after an hour from now to start with).
    @State private var custom = Calendar.current.nextDate(after: Date().addingTimeInterval(3600), matching: DateComponents(minute: 0),
                                                         matchingPolicy: .nextTime) ?? Date().addingTimeInterval(3600)

    private var list: [Post] {
        guard let p = store.project(pid) else { return [] }
        return (posts + offer.filter { also.contains($0) && !posts.contains($0) }).filter { !dropped.contains($0) }.compactMap { p.post($0) }
    }

    var body: some View {
        NavigationStack {
            Group {
                if batch.started { progress } else { review }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !batch.started {
                    ToolbarItem(placement: .cancellationAction) { Button("取消", systemImage: "xmark") { dismiss() } }
                } else if canMinimize {
                    ToolbarItem(placement: .cancellationAction) { Button("收起") { dismiss() } }
                }
            }
            .interactiveDismissDisabled(batch.started && !batch.done && !canMinimize)
        }
        .task {
            await machine.refresh(force: true)
            // Test package: the 试运行 asked for by oneflow://rehearse, pressed once the sheet is up.
            if Build.testing, !real, let rehearsal = router.rehearsal, list.map(\.id) == [rehearsal], !batch.started {
                router.rehearsal = nil
                try? await Task.sleep(for: .seconds(1))
                confirm()
            }
        }
        .sheet(item: $loginFor, onDismiss: { Task { await machine.refresh(force: true) } }) {
            LoginSheet(platform: $0.platform, account: $0.account)
        }
        .sheet(item: $switchFor, onDismiss: { Task { await machine.refresh(force: true) } }) { pick in
            NavigationStack {
                PlatformPage(key: pick.id)
                    .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { switchFor = nil } } }
            }
            .environmentObject(store)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, !batch.started { Task { await machine.refresh(force: true) } }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                if !batch.started, scenePhase == .active { await machine.refresh(force: true) }
            }
        }
    }

    /// 发布 / 试运行 pressed (also by the test link oneflow://rehearse, which starts a dry run with no tap on the device).
    private func confirm() {
        let remote = list.contains(where: toPublisher)
        if remote && customGone {
            timeGone = true
            return
        }
        if remote, when != 0, list.contains(where: isLocal) {
            blockMessage = "在\(Dev.model)上发布只能马上发，不能定时。请把发布时间改成「现在」，或改用发布机。"
            blockButton = ""
            blockSetup = false
            blockVPN = false
            showBlock = true
            return
        }
        if let why = pressBlock {
            blockMessage = why.message
            blockButton = why.button
            blockSetup = false
            blockVPN = false
            showBlock = true
            return
        }
        let go = {
            stampAccounts()
            batch.start(store: store, library: library, pid: pid, posts: list.map(\.id), schedule: remote ? schedule : nil,
                        here: Set(list.filter(isLocal).map(\.id)), real: real)
        }
        guard list.contains(where: isLocal) else { return go() }
        // 当场发: what this device needs is looked at before any picture is made.
        checking = true
        Task {
            let blocker = await OnDevicePublisher.shared.preflight()
            checking = false
            if let blocker {
                blockMessage = blocker.message
                blockButton = blocker.vpn ? "打开设置" : blocker.fixable ? "去设置" : ""
                blockSetup = blocker.fixable
                blockVPN = blocker.vpn
                showBlock = true
            } else {
                go()
            }
        }
    }

    private var canMinimize: Bool {
        Build.testing && !batch.done && batch.runs.count == 1 && batch.runs.first?.onDevice == true
            && !real && [.xhs, .mo].contains(list.first?.platform) && !PhoneAgent.fixedStepsChosen
    }

    private var confirmLabel: String {
        let timed = list.contains(where: toPublisher) && when != 0
        if list.contains(where: isLocal) {
            if list.count == 1, let post = list.first { return real ? "发布到" + post.platform.label : "试运行：填好但不发出" }
            return real ? "发布所选" : "试运行所选"
        }
        if list.count == 1, let post = list.first {
            let pl = post.platform
            if !toPublisher(post) { return post.isClip ? "放进相簿并复制文案" : "存入相簿并复制文案" }
            return (timed ? "定时发布到" : "发布到") + pl.label
        }
        let drafts = Set(list.compactMap(\.draftID))
        return drafts.count == 1 ? (timed ? "定时发布到 " : "发布到 ") + "\(list.count) 个平台" : (timed ? "定时发布所选" : "发布所选")
    }

    private var title: String {
        guard batch.started else { return "发布" }
        guard batch.done else { return "发布中" }
        if !batch.runs.isEmpty, batch.runs.allSatisfy(\.local) {
            if batch.runs.contains(where: { $0.localResult?.state == .failed || $0.sendError != nil }) { return "发布失败" }
            return batch.runs.allSatisfy { $0.localResult?.dryRunDone == true } ? "试运行完成" : "已发布"
        }
        // As the batch went (where 朋友圈 went was fixed when 发布 was pressed).
        let moments = batch.runs.first?.momentsToPublisher ?? false
        let remote = list.contains { !PublishRun.onPhone($0, moments: moments) }
        // Taken back while it uploaded: said so, not as a failure.
        let back: (PublishRun) -> Bool = { $0.sendError == PublishRun.takenBackNote }
        if !batch.runs.isEmpty, batch.runs.allSatisfy(back) { return PublishRun.takenBackNote }
        if batch.runs.contains(where: { $0.sendError != nil && !back($0) }) { return "发送失败" }
        let failed = batch.runs.contains { r in
            if back(r) { return false }
            if r.videoError != nil { return true }
            if case .failed = r.phase { return true }
            return false
        }
        if failed { return "发布失败" }
        // Sent, the relay's answer lost: found out from its progress.
        if batch.runs.contains(where: \.unconfirmed) { return "等待确认" }
        return remote ? "已提交" : "已就绪"
    }

    // MARK: review

    private var schedule: Date? {
        switch when {
        case 1: return Self.next(21)
        case 2: return Self.next(8)
        case 3: return custom
        default: return nil
        }
    }

    /// 自定义 with a time already gone (or within the minute): 定时发布 asks for another instead of going out at once.
    private var customGone: Bool { when == 3 && custom < Date().addingTimeInterval(60) }

    /// The next time the clock says `hour`:00.
    private static func next(_ hour: Int) -> Date {
        let cal = Calendar.current
        let now = Date()
        let today = cal.date(bySettingHour: hour, minute: 0, second: 0, of: now) ?? now
        return today > now ? today : (cal.date(byAdding: .day, value: 1, to: today) ?? today)
    }

    /// The two set hours, the sooner first (at 4 a.m. 8 o'clock comes before 9 in the evening).
    private var presets: [(tag: Int, label: String)] {
        let list = [(1, Self.next(21), whenLabel(21, true)), (2, Self.next(8), whenLabel(8, false))]
        return list.sorted { $0.1 < $1.1 }.map { ($0.0, $0.2) }
    }

    private func whenLabel(_ hour: Int, _ evening: Bool) -> String {
        let cal = Calendar.current
        let now = Date()
        let today = cal.date(bySettingHour: hour, minute: 0, second: 0, of: now) ?? now
        let isToday = today > now
        if evening { return isToday ? "今晚 9 点" : "明晚 9 点" }
        return isToday ? "今早 8 点" : "明早 8 点"
    }

    private func openPublisherSettings() {
        dismiss()
        router.publisherPage = nil
        router.tab = .settings
    }

    private var cannotLive: String? {
        // A 音乐图集 says it itself (`cannotAlbum`), Live photos or not.
        guard machine.status != .unpaired, list.contains(where: { toPublisher($0) && liveCount($0) > 0 && !isAlbum($0) && accountRoute($0) == nil }),
              !machine.liveGoTo else { return nil }
        // An iPad already paired but not online: say so, so the one to wait for is known.
        if let why = machine.liveWhy {
            return "「\(machine.name)」不能发布实况照片，\(why)。等它上线后再发布，或关闭这条稿件的「保留实况照片」。"
        }
        return "「\(machine.name)」不能发布实况照片，iPad 和 iPhone 发布机可以。请在「设置 → 发布机」中添加 iPad 或 iPhone 发布机后再发布，或关闭这条稿件的「保留实况照片」。"
    }

    private var momentsByHand: String? {
        guard machine.status != .unpaired, !book.listed.isEmpty, let why = machine.momentsWhyNot,
              list.contains(where: { !isLocal($0) && $0.platform == .mo && !$0.isClip && !$0.isVideo }) else { return nil }
        // An iPad already paired but not online: waiting for it is the way to have it posted (not pairing another).
        let how = machine.standInWhy != nil ? "要自动发，等 iPad 或 iPhone 发布机上线后再发，或在「\(machine.name)」上登录电脑版微信。"
            : "要自动发，请在「\(machine.name)」上登录电脑版微信，或在「设置 → 发布机」中添加 iPad 或 iPhone 发布机。"
        return "\(why)：成片将存入手机相册「OneFlow 朋友圈」并复制文案，请在微信里自己发。\(how)"
    }

    /// 实况 (小红书, 朋友圈) handed to the paired iPad beside the Mac picked.
    private var liveByDevice: String? {
        guard machine.status != .unpaired, let via = machine.liveVia else { return nil }
        let live = list.filter { viaLive($0) && !isAlbum($0) }.map(\.platform.label)
        let album = list.filter { viaLive($0) && isAlbum($0) }.map(\.platform.label)
        guard !live.isEmpty || !album.isEmpty else { return nil }
        var said: [String] = []
        if !live.isEmpty { said.append("「\(machine.name)」不能发实况照片，\(live.joined(separator: "、"))实况改由「\(via.name)」自动发布。") }
        if !album.isEmpty { said.append("「\(machine.name)」不能发音乐图集，\(album.joined(separator: "、"))音乐图集改由「\(via.name)」自动发布。") }
        return said.joined(separator: "")
    }

    /// 朋友圈 posted by a Mac with WeChat logged in: said before 发布 is pressed, with the account. 朋友圈 with Live Photos
    /// kept goes to a phone or iPad instead (`viaLive`), never through the Mac.
    private var momentsByMac: String? {
        guard machine.status != .unpaired, machine.takesMoments, !PublisherCan.isDevice(machine.can),
              list.contains(where: { !isLocal($0) && $0.platform == .mo && !$0.isClip && !$0.isVideo && liveCount($0) == 0 }) else { return nil }
        let who = machine.account(Platform.mo.rawValue)?.name.map { "「\($0)」" } ?? "已登录的微信"
        return "朋友圈由「\(machine.name)」上的电脑版微信（\(who)）自动发布。"
    }

    private var remoteBlock: String? {
        guard let p = store.project(pid), p.isRemote else { return nil }
        return space.originStatus(for: p).blockReason
    }

    /// The 发布机 that is the device holding this remote project's originals: they are rendered there, nothing sent over.
    private func isOrigin(_ publisherID: String?) -> Bool {
        guard let p = store.project(pid), p.isRemote else { return false }
        return space.isOriginPublisher(publisherID, for: p)
    }

    private var pressBlock: (message: String, button: String)? {
        if list.contains(where: { isLocal($0) && !isAlbum($0) }), PhoneAgent.sharingBlocked {
            return (PhoneAgent.sharingMessage, "")
        }
        // Another device's project: nothing goes until that device can be reached (no empty job sent).
        if let why = remoteBlock { return (why, "") }
        for post in list {
            // Changed on this sheet (another account, 保留实况照片 off), not in 设置: no button to go there.
            if case .blocked(let why)? = accountRoute(post) { return (why, "") }
        }
        if let why = cannotAlbum { return (why, "去设置") }
        let remote = list.filter(toPublisher).filter { !viaStandIn($0) && !viaLive($0) && !routedAway($0) }
        guard !remote.isEmpty else { return nil }
        let name = machine.name
        let cant = needsMac
        if !cant.isEmpty {
            let what = cant.map(\.platform.label).joined(separator: "、")
            return ("「\(name)」只能发朋友圈和小红书，不能发\(what)。要发这些平台，请在「设置 → 发布机」中添加一台电脑发布机。", "去设置添加")
        }
        let to = remote.map(\.platform.label).joined(separator: "、")
        if !machine.configured || machine.status == .unpaired { return ("还没有添加发布机，不能发到\(to)。", "去设置添加") }
        if machine.status == .invalid {
            if machine.untrusted { return (Machine.untrustedNote, "去设置") }
            return ("「\(name)」的配对已失效：需要重新配对后再发布到\(to)。", "去设置重新配对")
        }
        if unreached, machine.problem == .onlyServer { return (unreachedNote(name), "去设置") }
        if unreached { return ("「\(name)」连不上：" + (machine.problem ?? .serverUnreachable).plain + "。", "去设置换一台") }
        if cannotLive != nil { return ("「\(name)」不能发实况照片，iPad 和手机可以。请换一台，或关闭这条稿的「保留实况照片」。", "去设置换一台") }
        if let has = machine.reported?.platforms, !has.isEmpty, let miss = remote.first(where: { !has.contains($0.platform.rawValue) }) {
            return ("「\(name)」还不能发布到\(miss.platform.label)，更新发布机后再发。", "去设置")
        }
        let out = remote.filter(notLoggedIn).map { p in
            machine.hasChoice(p.platform.rawValue) ? p.platform.label + "账号「" + (chosen(p).map(Machine.title) ?? "") + "」" : p.platform.label
        }
        if when == 0, !out.isEmpty { return ("「\(name)」上的" + out.joined(separator: "、") + "没有登录。", "去设置登录") }
        return nil
    }

    /// The 发布机 could not be reached by the way that is to be used. Said before 发布 (`Machine.problem`).
    private var unreached: Bool { machine.status == .unreachable }

    /// Why, and what to do: which way, which step (`RouteProblem`).
    private func unreachedNote(_ name: String) -> String {
        (machine.problem ?? .serverUnreachable).message(name: name, offWiFi: machine.onLAN)
    }

    /// 在这台设备上发 is offered here: some post of the sheet is one this device can publish.
    private var onDeviceOffered: Bool {
        guard OnDevicePublisher.offered, let p = store.project(pid) else { return false }
        return list.contains { OnDevicePublisher.eligible($0, in: p) }
    }

    /// 发布方式 picked: this device publishes the posts it can.
    private var useDevice: Bool { onDeviceOffered && onDevicePick }

    /// This post is published by this device itself: 发布方式 is 「在这台设备上发」, or the account it goes out on is logged in on
    /// this device and it has Live Photos (`Machine.thisDevice`, set from 本机账号), or the sheet picked it as the one that
    /// can (`autoPick`).
    private func isLocal(_ post: Post) -> Bool { isLocal(post, auto: true) }

    /// `auto` false: as picked or by default, without the sheet's own pick (`autoPick` asks so).
    private func isLocal(_ post: Post, auto: Bool) -> Bool {
        guard let p = store.project(pid), OnDevicePublisher.eligible(post, in: p) else { return false }
        if let pick = localPick[post.id] { return pick && OnDevicePublisher.offered }
        if useDevice || routedHere(post) { return true }
        if auto, case .here? = autoPick(post)?.pick { return true }
        return false
    }

    private enum AutoPick: Equatable {
        case here
        case account(Machine.AccountChoice)
    }

    private func autoPick(_ post: Post) -> (pick: AutoPick, why: String)? {
        guard localPick[post.id] == nil, post.account == nil, let why = cannotByDefault(post) else { return nil }
        if canHere(post), OnDevicePublisher.ready { return (.here, why) }
        let k = post.platform.rawValue
        guard toDevice(post), machine.hasChoice(k) else { return nil }
        let base = shownChoice(post, auto: false)
        let album = isAlbum(post)
        for c in machine.choices(k) where c.id != base?.id && c.account.state == .in {
            switch machine.route(post, live: true, album: album, shown: c) {
            case .to(let p)?:
                if !album || machine.can(publisher: p.id).contains(PublisherCan.xhsAlbum) { return (.account(c), why) }
            case .picked?:
                if !album || machine.can.contains(PublisherCan.xhsAlbum) { return (.account(c), why) }
            default:
                continue
            }
        }
        return nil
    }

    private func cannotByDefault(_ post: Post) -> String? {
        guard store.project(pid)?.isRemote != true, !isLocal(post, auto: false), toPublisher(post, auto: false) else { return nil }
        if !machine.configured || machine.status == .unpaired { return "还没有添加发布机" }
        guard toDevice(post) else { return nil }
        let album = isAlbum(post)
        let what = album ? "音乐图集" : "实况照片"
        let noAlbum = { (name: String, can: [String]) in album && !can.contains(PublisherCan.xhsAlbum) ? "「\(name)」发不了音乐图集" : nil }
        switch accountRoute(post, auto: false) {
        case .here?:
            return nil
        case .blocked?:
            // One that posts it is there but off: waited for, not gone round.
            guard let c = shownChoice(post, auto: false), !c.spots.contains(where: \.live) else { return nil }
            return c.places + "发不了" + what
        case .to(let p)?:
            return noAlbum(p.name, machine.can(publisher: p.id))
        case .picked?:
            return noAlbum(machine.name, machine.can)
        case nil:
            if machine.takesLive { return noAlbum(machine.name, machine.can) }
            if let via = machine.liveVia { return noAlbum(via.name, machine.can(publisher: via.id)) }
            return "「\(machine.name)」发不了" + what
        }
    }

    /// Said in gray under the capsule when the sheet picked by itself: what could not and who posts it instead.
    private func autoNote(_ post: Post) -> String? {
        guard let a = autoPick(post) else { return nil }
        switch a.pick {
        case .here: return a.why + "，改由" + Dev.thisModel + "发"
        case .account:
            if case .to(let p)? = accountRoute(post) { return a.why + "，改由「\(p.name)」发" }
            return a.why + "，改由「\(machine.name)」发"
        }
    }

    private func pickedHere(_ post: Post) -> Bool {
        guard let p = store.project(pid), OnDevicePublisher.eligible(post, in: p) else { return false }
        if let pick = localPick[post.id] { return pick && OnDevicePublisher.offered }
        return useDevice
    }

    /// This device can post it itself (offered here, and a post it can do).
    private func canHere(_ post: Post) -> Bool {
        guard OnDevicePublisher.offered, let p = store.project(pid) else { return false }
        return OnDevicePublisher.eligible(post, in: p)
    }

    /// The account picked for this post is the one this device is set to post as, and the post goes as Live: it is posted here,
    /// whatever 发布方式 says (a 小红书 account lives on one phone, and Live goes out from where it is logged in).
    private func routedHere(_ post: Post) -> Bool {
        guard OnDevicePublisher.offered, toDevice(post), let p = store.project(pid), OnDevicePublisher.eligible(post, in: p) else { return false }
        // The account picked or the default: one the sheet picks by itself never comes back here (`autoPick` tries this
        // device first).
        if case .here? = machine.route(post, live: true, album: isAlbum(post), shown: shownChoice(post, auto: false)) { return true }
        return false
    }

    /// Goes to the 发布机: every platform but 朋友圈 kept on the phone (`PublishRun.onPhone`), and what this device publishes itself.
    private func toPublisher(_ post: Post) -> Bool { toPublisher(post, auto: true) }

    private func toPublisher(_ post: Post, auto: Bool) -> Bool {
        !isLocal(post, auto: auto) && !PublishRun.onPhone(post, moments: machine.momentsGoTo)
    }

    /// 朋友圈 photos that the paired 发布机 beside the one picked posts, as the one picked has no WeChat logged in.
    private func viaStandIn(_ post: Post) -> Bool { !isLocal(post) && standInRule(post) }

    /// The rule alone: 朋友圈 photos, and the one picked has no WeChat while one beside it has.
    private func standInRule(_ post: Post) -> Bool {
        post.platform == .mo && !post.isClip && !post.isVideo && !machine.takesMoments && machine.standIn != nil
    }

    /// 实况 (小红书, 朋友圈) handed to the paired iPad beside the Mac picked, which cannot post it.
    private func viaLive(_ post: Post) -> Bool { !isLocal(post) && viaLiveRule(post) && accountRoute(post) == nil }

    private func viaLiveRule(_ post: Post) -> Bool {
        toDevice(post) && !machine.takesLive && machine.liveVia != nil
    }

    private func isAlbum(_ post: Post) -> Bool {
        !post.isVideo && !post.isClip && store.project(pid)?.draft(of: post.id)?.bgm?.asAlbum(post.platform) == true
    }

    /// Only a phone or iPad posts it: Live Photos, or a 音乐图集.
    private func toDevice(_ post: Post) -> Bool { liveCount(post) > 0 || isAlbum(post) }

    /// A 音乐图集 that the 发布机 it goes to cannot post: a Mac, or an iPad of before (it would drop the song). Said before
    /// 发布 is pressed; nothing is sent another way instead.
    private var cannotAlbum: String? {
        guard machine.status != .unpaired else { return nil }
        let off = "，或在配乐里关闭「发表为音乐图集」。"
        if store.project(pid)?.isRemote == true, list.contains(where: { toPublisher($0) && isAlbum($0) }) { return PublishRun.remoteAlbum + "。" }
        for post in list where toPublisher(post) && isAlbum(post) {
            let target: (name: String, can: [String])
            switch accountRoute(post) {
            case .here?, .blocked?: continue
            case .to(let p)?: target = (p.name, machine.can(publisher: p.id))
            case .picked?: target = (machine.name, machine.can)
            case nil:
                if machine.takesLive { target = (machine.name, machine.can) }
                else if let via = machine.liveVia { target = (via.name, machine.can(publisher: via.id)) }
                else if let why = machine.liveWhy { return "「\(machine.name)」不能发音乐图集，\(why)。等它上线后再发" + off }
                else { return "「\(machine.name)」不能发音乐图集，iPad 和 iPhone 发布机可以。请在「设置 → 发布机」中添加 iPad 或 iPhone 发布机后再发" + off }
            }
            guard !target.can.contains(PublisherCan.xhsAlbum) else { continue }
            if PublisherCan.isDevice(target.can) { return "「\(target.name)」上的 OneFlow 还不能发音乐图集，请先更新" + off }
            return "「\(target.name)」不能发音乐图集，只有 iPad 和 iPhone 发布机可以" + off
        }
        return nil
    }

    private func accountRoute(_ post: Post, auto: Bool = true) -> Machine.AccountRoute? {
        toPublisher(post, auto: auto) ? machine.route(post, live: toDevice(post), album: isAlbum(post), shown: shownChoice(post, auto: auto)) : nil
    }

    private func scheduleLine(_ post: Post, at date: Date) -> String? {
        var name = machine.name
        var worker = machine.reported
        switch accountRoute(post) {
        case .here?, .blocked?: return nil
        case .to(let target)?:
            name = target.name
            worker = machine.others.first { $0.publisher.id == target.id }?.reading.reported
        default:
            if let target = viaStandIn(post) ? machine.standIn : viaLive(post) ? machine.liveVia : nil {
                name = target.name
                worker = machine.others.first { $0.publisher.id == target.id }?.reading.reported
            }
        }
        let nativeForm = (!post.isArticle || post.platform == .xhs) && !toDevice(post) &&
            ([Platform.xhs, .dy, .sph, .x].contains(post.platform) || (post.platform == .bili && (post.isVideo || post.isClip)))
        let time = date.formatted(.dateTime.hour().minute())
        let day = Calendar.current.isDateInToday(date) ? "今天 " : Calendar.current.isDateInTomorrow(date) ? "明天 " : date.formatted(.dateTime.month().day()) + " "
        let clock = Calendar.current.dateComponents([.hour, .minute], from: date)
        let tonight = Calendar.current.isDateInToday(date) && clock.hour == 21 && clock.minute == 0
        let tomorrowMorning = Calendar.current.isDateInTomorrow(date) && clock.hour == 8 && clock.minute == 0
        let whenText = tonight ? "今晚 9 点" : tomorrowMorning ? "明早 8 点" : day + time
        let wxNative = post.platform == .wx && worker?.capabilities?.contains("wxNativeSchedule") == true
        if (nativeForm || wxNative) && worker?.capabilities?.contains("nativeSchedule") == true {
            return "平台定时 · " + whenText
        }
        return "到点由" + name + "发 · " + whenText
    }

    /// Sent by its account to another paired 发布机 (or this phone): the one picked has nothing to say about it.
    private func routedAway(_ post: Post) -> Bool {
        switch accountRoute(post) {
        case .to?, .here?: return true
        default: return false
        }
    }

    private var needsMac: [Post] {
        guard machine.status != .unpaired, machine.takesLive, PublisherCan.isDevice(machine.can) else { return [] }
        return list.filter { toPublisher($0) && !viaStandIn($0) && !routedAway($0) && !PublisherCan.devicePlatforms.contains($0.platform.rawValue) }
    }

    /// A platform the 发布机 reported as not logged in. 小红书 with Live Photos goes through the Xiaomi (Mika), whatever
    /// the browser's login; one not found out (没查到) is not held back.
    private func notLoggedIn(_ post: Post) -> Bool {
        guard toPublisher(post), !viaStandIn(post), !viaLive(post), machine.status != .unpaired else { return false }
        if machine.hasChoice(post.platform.rawValue) { return chosen(post)?.state == .out }
        return machine.logins[post.platform.rawValue] == false
    }

    private func chosen(_ post: Post) -> RelayAccount? { shownChoice(post)?.account }

    /// The account a post goes out on, wherever it is: the one picked for it; else where the platform rule sends it (实况 to
    /// the paired iPad, the account there); else the platform's default on the 发布机 picked.
    private func shownChoice(_ post: Post, auto: Bool = true) -> Machine.AccountChoice? {
        let all = machine.choices(post.platform.rawValue)
        if let c = machine.choice(post) { return c }
        // The default cannot post it and another account's 发布机 can: that one, said so under it (`autoPick`).
        if auto, case .account(let c)? = autoPick(post)?.pick { return c }
        // 朋友圈 photos the paired one beside posts (no WeChat on the one picked): its WeChat is the one shown, as that is
        // the one it goes out on. (Not `isLocal`: it asks the account's route, which comes back here.)
        if !pickedHere(post), standInRule(post), let s = machine.standIn,
           let c = all.first(where: { $0.spots.contains { $0.on?.id == s.id } }) { return c }
        let here = machine.chosen(post, defaults: store.settings.defaultAccounts)
        return all.first { $0.spots.contains { $0.on == nil && $0.account.id == here?.id } } ?? all.first
    }

    /// Puts on each post the account it goes out on, where the 发布机 has more than one; none where it has one (the
    /// manifest stays as it always was).
    private func stampAccounts() {
        for post in list where toPublisher(post) {
            let k = post.platform.rawValue
            let c = machine.hasChoice(k) ? shownChoice(post) : nil
            let keep: String? = c.map { c in c.spots.contains { $0.pick == post.account } ? post.account : c.id } ?? nil
            if post.account != keep { store.updatePost(pid, post.id) { $0.account = keep } }
        }
    }

    /// Why platforms listed cannot go now (`Store.whyNotSend`): then nothing goes.
    private var unsendable: [String] {
        guard let p = store.project(pid) else { return [] }
        return list.compactMap { store.whyNotSend($0, in: p) }
    }

    private func liveCount(_ post: Post) -> Int {
        guard post.keepsLive else { return 0 }
        return post.ids.prefix(post.platform.limit).filter { LivePhoto.isLive(library.asset($0)) }.count
    }

    @ViewBuilder private func routeMenu(_ post: Post) -> some View {
        let k = post.platform.rawValue
        let all = machine.choices(k)
        let shown = shownChoice(post)
        let local = isLocal(post)
        let here = canHere(post)
        let remoteAccount: RelayAccount? = machine.hasChoice(k) ? shown?.account : all.first?.account
        let hereName = Machine.thisDevice?(k)?.name
        Menu {
            Section {
                if here {
                    Button {
                        localPick[post.id] = true
                        onDevicePick = true
                    } label: {
                        if local { Label(hereName ?? Dev.thisModel, systemImage: "checkmark") } else { Text(hereName ?? Dev.thisModel) }
                        if hereName != nil { Text(Dev.thisModel) }
                    }
                }
                if machine.hasChoice(k) {
                    ForEach(all) { c in
                        Button {
                            store.updatePost(pid, post.id) { $0.account = c.id }
                            // Where the account is decides (one logged in here with Live Photos goes out here).
                            localPick[post.id] = nil
                            onDevicePick = false
                        } label: {
                            let title = Machine.title(c.account) + (c.account.state == .out ? "（未登录）" : "")
                            if !local && c.id == shown?.id { Label(title, systemImage: "checkmark") } else { Text(title) }
                            Text(([c.spots.map(\.place).joined(separator: "、")] + numberText(k, c.account)
                                  + (c.spots.count == 1 && isOrigin(c.spots[0].on?.id ?? book.current?.id) ? ["原片在这台，不用再传"] : []))
                                .joined(separator: " · "))
                        }
                    }
                } else if machine.configured {
                    Button {
                        localPick[post.id] = false
                        onDevicePick = false
                    } label: {
                        let title = remoteAccount.flatMap { $0.state == .in ? Machine.title($0) : nil } ?? machine.name
                        if !local { Label(title, systemImage: "checkmark") } else { Text(title) }
                        Text(([machine.name] + numberText(k, remoteAccount)
                              + (isOrigin(book.current?.id) ? ["原片在这台，不用再传"] : [])).joined(separator: " · "))
                    }
                }
            }
            if !local, let c = shown, c.spots.count > 1 {
                Section("由哪台发") {
                    ForEach(c.spots, id: \.pick) { s in
                        Button {
                            store.updatePost(pid, post.id) { $0.account = s.pick }
                            localPick[post.id] = nil
                            onDevicePick = false
                        } label: {
                            if sendsFrom(post, s) { Label(s.place, systemImage: "checkmark") } else { Text(s.place) }
                            // The device that holds this project's originals makes the pictures from them itself.
                            Text((s.online ? "在线" : "不在线") + (isOrigin(s.on?.id ?? book.current?.id) ? " · 原片在这台，不用再传" : ""))
                        }
                        .accessibilityIdentifier("route-\(k)-via-\(s.place)")
                    }
                }
            }
            Section {
                Button("管理账号和设备…") { if local { showSetup = true } else { openPublisherSettings() } }
            }
            if Build.testing, local {
                Section {
                    Toggle("试运行", isOn: Binding(get: { !realPublish }, set: { realPublish = !$0 }))
                        .accessibilityIdentifier("publish-dry")
                }
            }
        } label: {
            let who = local ? hereName : remoteAccount.flatMap { $0.state == .in ? Machine.title($0) : nil }
            HStack(spacing: 5) {
                Image(systemName: senderSymbol(post)).imageScale(.small)
                Text(([who].compactMap { $0 } + [sender(post)]).joined(separator: " · ")).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(Color.accentColor)
            .padding(.vertical, 5)
            .padding(.horizontal, 10)
            .background(Color.accentColor.opacity(0.12), in: Capsule())
        }
        .simultaneousGesture(TapGesture().onEnded { Task { await machine.refresh(force: true) } })
        .accessibilityIdentifier("route-\(k)")
        if let why = cannotSend(post) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(why).font(.footnote).foregroundStyle(.orange).lineLimit(2)
                    .accessibilityIdentifier("route-problem-\(k)")
                Spacer(minLength: 0)
                ForEach(fixes(post), id: \.self) { fix in
                    Button(fix) {
                        if fix == "去登录" { loginFor = LoginTarget(platform: k, account: chosen(post)?.id) }
                        else { switchFor = PlatformPick(id: k) }
                    }
                    .font(.footnote.weight(.medium))
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("publish-\(fix == "去登录" ? "login" : "switch")-\(k)")
                }
            }
        } else if let note = autoNote(post) {
            // Picked by the sheet, not by hand: why, in one gray line (UI-SPEC 账号和设备, no banner).
            Text(note).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                .accessibilityIdentifier("route-why-\(k)")
        }
    }

    /// The 发布机 that sends this post among those its account is on: where it is routed, or the one picked when that one is
    /// not online (it is said so, never swapped).
    private func sendsFrom(_ post: Post, _ s: Machine.AccountSpot) -> Bool {
        switch accountRoute(post) {
        case .to(let p)?: return s.on?.id == p.id
        case .blocked?: return s.pick == post.account
        default: return s.on == nil
        }
    }

    /// The other 发布机 picked for it under 由哪台发 while it is off: still the one named on it, with why below (never the
    /// one leading shown instead).
    private func pickedOff(_ post: Post) -> PairedPublisher? {
        guard case .blocked? = accountRoute(post), let c = machine.choice(post), c.spots.count > 1 else { return nil }
        return c.spots.first { $0.pick == post.account && !$0.online }?.on
    }

    private func fixes(_ post: Post) -> [String] {
        let k = post.platform.rawValue
        if case .blocked? = accountRoute(post) {
            // The 发布机 picked for it is off: another is picked under 由哪台发, no other account is needed.
            let pickedOff = machine.choice(post).map { c in c.spots.count > 1 && c.spots.contains { $0.pick == post.account && $0.on != nil && !$0.online } }
            return pickedOff == true ? [] : ["去换号"]
        }
        guard notLoggedIn(post), machine.status == .online else { return [] }
        let other = machine.accounts(k).contains { $0.state == .in && $0.id != chosen(post)?.id }
        return other ? ["去登录", "去换号"] : ["去登录"]
    }
    /// 「小红书号 95001」 when the account has one.
    private func numberText(_ k: String, _ a: RelayAccount?) -> [String] {
        guard let n = a?.shownNumber, a?.state == .in else { return [] }
        return [DeviceKind.numberLabel(k) + " " + n]
    }

    /// Which device sends this post: this phone, the paired 发布机 its account is on, the one standing in, or the one picked.
    private func sender(_ post: Post) -> String {
        if isLocal(post) { return Dev.thisModel }
        if case .to(let p)? = accountRoute(post) { return p.name }
        if let p = pickedOff(post) { return p.name }
        if viaStandIn(post), let p = machine.standIn { return p.name }
        if viaLive(post), let p = machine.liveVia { return p.name }
        return machine.name
    }

    /// The icon of what posts it, beside its name (an iPad as an iPad, not every 发布机 as a computer).
    private func senderSymbol(_ post: Post) -> String {
        if isLocal(post) { return Dev.model == "iPad" ? "ipad" : "iphone" }
        if case .to(let p)? = accountRoute(post) { return machine.spot(p.id)?.symbol ?? DeviceKind.symbol(p.kind) }
        if let p = pickedOff(post) { return machine.spot(p.id)?.symbol ?? DeviceKind.symbol(p.kind) }
        if viaStandIn(post), let p = machine.standIn { return machine.spot(p.id)?.symbol ?? DeviceKind.symbol(p.kind) }
        if viaLive(post), let p = machine.liveVia { return machine.spot(p.id)?.symbol ?? DeviceKind.symbol(p.kind) }
        return machine.here.symbol
    }

    /// Why this post cannot go now, in a few words on its row; nil when it can.
    private func cannotSend(_ post: Post) -> String? {
        if case .blocked(let why)? = accountRoute(post) {
            return why.split(separator: "。").first.map(String.init)
        }
        guard toPublisher(post), machine.status != .unpaired else { return nil }
        if needsMac.contains(where: { $0.id == post.id }) { return "「\(machine.name)」不能发\(post.platform.label)" }
        if machine.configured, autoPick(post) == nil, let why = cannotByDefault(post) { return why }
        if notLoggedIn(post) { return "「\(sender(post))」上未登录" }
        return nil
    }

    private var review: some View {
        let remote = list.contains(where: toPublisher)
        let p = store.project(pid)
        return List {
            Section {
                ForEach(list) { post in
                    HStack(alignment: .top, spacing: 12) {
                        PlatformMark(key: post.platform.rawValue)
                        VStack(alignment: .leading, spacing: 2) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(post.platform.label)
                                Text(spec(post, p?.collection(post.cid))).font(.footnote).foregroundStyle(.secondary).numbers()
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("review-\(post.platform.rawValue)")
                            if isLocal(post) || toPublisher(post) { routeMenu(post).padding(.top, 5) }
                            if toPublisher(post), let schedule, let line = scheduleLine(post, at: schedule) {
                                Text(line).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        // One paired to go along can be left out again; so can one not logged in, the others going now.
                        if also.contains(post.id) {
                            Spacer()
                            Button {
                                if also.contains(post.id) { also.remove(post.id) } else { dropped.insert(post.id) }
                            } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("不发\(post.platform.label)")
                            .accessibilityIdentifier("drop-\(post.platform.rawValue)")
                        }
                    }
                }
                ForEach(posts.filter { dropped.contains($0) }.compactMap { p?.post($0) }) { post in
                    Button {
                        dropped.remove(post.id)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "arrow.uturn.backward.circle").foregroundStyle(Color.accentColor)
                            Text("恢复发\(post.platform.label)").foregroundStyle(.primary)
                        }
                    }
                    .accessibilityIdentifier("restore-\(post.platform.rawValue)")
                }
                // The 发布稿's other platforms, ticked to go along.
                ForEach(offer.filter { id in !posts.contains(id) && !also.contains(id) }.compactMap { p?.post($0) }) { post in
                    Button {
                        also.insert(post.id)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "plus.circle").foregroundStyle(Color.accentColor)
                            Text("同时发\(post.platform.label)").foregroundStyle(.primary)
                            Spacer()
                            Text(alsoWord(post)).foregroundStyle(.secondary).numbers()
                        }
                    }
                    .accessibilityIdentifier("also-\(post.platform.rawValue)")
                }
                ForEach(DraftBGM.videoPlatforms, id: \.self) { pl in
                    if let x = list.first(where: { $0.platform == pl && !$0.isVideo && !$0.isClip && !$0.isArticle }),
                       let d = p?.draft(of: x.id), d.bgm?.song != nil, d.bgm?.asAlbum(pl) != true {
                        BrandToggle(isOn: Binding(get: { d.bgm?.photosOnly(pl) != true },
                                                  set: { v in store.updateDraft(pid, d.id) { $0.bgm?.setPhotosOnly(!v, pl) } })) {
                            Text("\(pl.label)改发音乐视频")
                        }
                        .accessibilityIdentifier("\(pl.rawValue)-as-video")
                    }
                }
            } header: {
                Text("发布平台")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    if let why = remoteBlock {
                        Text(why).foregroundStyle(.orange).accessibilityIdentifier("publish-remote-blocked")
                    } else if let why = momentsByHand {
                        Text(why).accessibilityIdentifier("publish-cannot")
                    } else if let why = unsendable.first {
                        Text(why)
                    } else if let why = liveByDevice {
                        Text(why).accessibilityIdentifier("publish-live-device")
                    } else if let why = momentsByMac {
                        Text(why).accessibilityIdentifier("publish-moments-mac")
                    } else if !remote && !list.contains(where: isLocal) {
                        Text(list.contains(where: \.isClip) ? "视频朋友圈还不能自动发：视频放进「OneFlow 朋友圈」相簿并复制文案，请在微信里选它发布"
                             : list.contains(where: \.isVideo) ? "视频朋友圈还不能自动发：视频存入「OneFlow 朋友圈」相簿并复制文案，请在微信里选它发布"
                             : "成片存入「OneFlow 朋友圈」相簿并复制文案")
                    }
                    if list.contains(where: isLocal) {
                        Text(Dev.keepStill).accessibilityIdentifier("publish-device-note")
                    }
                }
            }
            if remote {
                // One row, its choices in a menu (no row of segments).
                Section {
                    Picker("发布时间", selection: $when) {
                        Text("现在").tag(0)
                        ForEach(presets, id: \.tag) { Text($0.label).tag($0.tag) }
                        Text("自定义").tag(3)
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("publish-when")
                    if when == 3 {
                        DatePicker("时间", selection: $custom, in: Date().addingTimeInterval(60)...Date().addingTimeInterval(7 * 86400),
                                   displayedComponents: [.date, .hourAndMinute])
                            .accessibilityIdentifier("publish-custom-time")
                    }
                }
            }
        }
        .macSheetFit()
        .safeAreaInset(edge: .bottom) {
            Button { confirm() } label: {
                Text(confirmLabel)
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .glassProminentButton()
            .accessibilityIdentifier("confirmPublish")
            .controlSize(.large)
            .padding(.horizontal, 20)
            .padding(.bottom, 8)
            .disabled(list.isEmpty || !unsendable.isEmpty || checking || remoteBlock != nil)
        }
        .alert("所选时间已过", isPresented: $timeGone) {
            Button("好", role: .cancel) {}
        } message: {
            Text("请重新选择发布时间。")
        }
        .alert("现在发不了", isPresented: $showBlock) {
            if !blockButton.isEmpty {
                Button(blockButton) {
                    if blockVPN { Loopback.openVPNSettings() } else if blockSetup { showSetup = true } else { openPublisherSettings() }
                }
            }
            Button(blockButton.isEmpty ? "好" : "取消", role: .cancel) {}
        } message: {
            Text(blockMessage)
        }
        .navigationDestination(isPresented: $showSetup) { OnDeviceSetupView() }
        .task(id: list.compactMap(\.clip)) {
            for id in list.compactMap(\.clip) where clipFacts[id] == nil { clipFacts[id] = await Clip.facts(id, library: library) }
        }
    }

    private func alsoWord(_ post: Post) -> String {
        let n = min(post.ids.count, post.platform.limit)
        if post.isArticle { return post.platform == .wx ? "文章" : post.platform == .x ? "长文" : "图文 · \(n) 张" }
        if (post.isClip || post.isVideo) && post.platform == .mo { return "在微信里发" }
        return post.isVideo || post.isClip ? "视频" : "\(n) 张"
    }

    private func spec(_ post: Post, _ c: PCollection?) -> String {
        let n = min(post.ids.count, post.platform.limit)
        // An article: its words and photos, not a 比例, look or 实况 (it read 「0 张 · 实况照片」 on 小红书 with no cover).
        if let a = post.article {
            // 小红书 takes it as a note of its photos.
            if post.platform == .xhs { return "图文 · \(n) 张" }
            // 「文章」 under 公众号, not 「公众号文章」 again; no photos, not said.
            return "\(post.platform == .wx ? "文章" : "长文") · \(a.count) 字" + (a.photos.isEmpty ? "" : " · \(a.photos.count) 张图")
        }
        // The 比例 once, with the size it goes out at; the look without it.
        if post.isClip {
            let seconds = post.clip.flatMap { store.project(pid)?.item($0)?.duration } ?? 0
            let length = Clip.time(seconds)
            if post.platform == .mo { return "视频 \(length) · 放进相簿并复制文案，视频朋友圈要在微信里发" }
            let plan = Clip.plan(post.clip.flatMap { clipFacts[$0] }, quality: store.settings.sendQuality,
                                 limit: Clip.limit(way: machine.way, upload: machine.reported?.upload))
            return "视频 \(length) · " + plan + " · " + (Clip.sentCover(post) == nil ? "默认封面" : "自选封面") + placeNote(post)
        }
        let look = post.styleNow.summary(store.settings.signature.source, shape: false)
        if post.isVideo {
            let e = VideoEdit.of(post)
            let q = (e.resolution ?? store.settings.videoQuality).title
            var s = "视频 · " + (e.songTitle ?? "无音乐") + " · \(e.aspect.title) \(e.backdrop.title)底 · \(q)" + (e.mark ? " · 水印" : "")
            if let p = store.project(pid), let n = videoLeftOut(post, e, p), n > 0 { s += " · 末尾 \(n) 张超出时长" }
            if post.platform == .mo { return s + " · 存入相簿并复制文案" }
            return s + " · " + (Clip.sentCover(post) == nil ? "默认封面" : "自选封面") + placeNote(post)
        }
        let shape = post.shapeText(quality: store.settings.quality)
        if isAlbum(post), let bgm = store.project(pid)?.draft(of: post.id)?.bgm {
            let length = bgm.song.flatMap { MusicStore.resolve($0, id: bgm.songID) }.flatMap { BeatCache.cached($0) }?.duration
            let live = min(liveCount(post), n)
            let photos = live >= n ? "\(n) 张实况" : live > 0 ? "\(n) 张 · 其中 \(live) 张实况" : "\(n) 张"
            let steps = isLocal(post) && !PhoneAgent.fixedStepsChosen ? " · 按固定步骤" : ""
            return "音乐图集 · \(bgm.songTitle ?? "") \(bgm.albumPart(length: length))\(steps) · \(photos) · \(shape) · \(look)" + placeNote(post)
        }
        if isLocal(post) {
            let live = liveCount(post)
            if live >= n { return "\(n) 张 · 实况照片" }
            if live > 0 { return "\(n) 张 · 其中 \(live) 张实况 · 其余 \(shape) · \(look)" }
            return "\(n) 张 · \(shape) · \(look)" + placeNote(post)
        }
        if !toPublisher(post) { return "\(n) 张存入相簿 · \(shape) · \(look)" }
        let bgm = store.project(pid)?.draft(of: post.id)?.bgm
        if let bgm, bgm.asVideo(post.platform), let p = store.project(pid) {
            let part = bgm.part(for: post, in: p).map { " \($0)" } ?? ""
            return "改发音乐视频 · \(bgm.songTitle ?? "")\(part) · 照片完整放入、白底" + placeNote(post)
        }
        if let bgm, bgm.song != nil, bgm.photosOnly(post.platform) {
            return "照发图文、不带音乐 · \(n) 张 · \(shape) · \(look)" + placeNote(post)
        }
        if post.platform == .dy, let bgm, bgm.douyin != nil {
            let want = bgm.recommend == true ? "抖音推荐" : "抖音曲库「\(bgm.search ?? "")」"
            return "\(n) 张 · \(shape) · \(look) · 配乐 \(want)，搜不到不发"
        }
        let live = liveCount(post)
        if live >= n { return "\(n) 张 · 实况照片" }
        if live > 0 { return "\(n) 张 · 其中 \(live) 张实况 · 其余 \(shape) · \(look)" }
        return "\(n) 张 · \(shape) · \(look)" + (post.platform == .mo ? " · 自动发布" : "") + placeNote(post)
    }

    /// Photos of a music video past 60 s or the end of the song, which it goes out without; nil while the song's beats
    /// (which move the cuts) are not known yet.
    private func videoLeftOut(_ post: Post, _ e: VideoEdit, _ p: Project) -> Int? {
        var beat: BeatInfo?
        if let url = e.songURL {
            guard let b = BeatCache.cached(url) else { return nil }
            beat = b
        }
        let ids = VideoSource.of(post, in: p, signature: store.settings.signature).ids
        return VideoTimeline.make(ids: ids, edit: e, beat: beat).dropped
    }

    /// " · 地点 示例森林公园" on 小红书 when the 发布稿 has one set (where the photos were taken is shown on the
    /// 发布稿 itself).
    private func placeNote(_ post: Post) -> String {
        guard post.platform == .xhs, let set = store.project(pid)?.draft(of: post.id)?.place else { return "" }
        return set.isEmpty ? " · 不添加地点" : " · 地点 \(set)"
    }

    // MARK: progress

    private var canTakeBack: Bool {
        !batch.done && batch.runs.contains { $0.working && !$0.local && $0.jobId != nil }
    }

    /// Takes back what is being cut or uploaded, the way the 发布稿's own 撤回 does; those not begun are not begun.
    private func takeBackUploads() {
        batch.stopped = true
        for run in batch.runs {
            if run.working, !run.local, run.jobId != nil {
                Task { _ = await PostStatus.takeBack(run.id, pid: pid, store: store) }
            } else if run.phase == .waiting {
                run.sendError = PublishRun.takenBackNote
                run.phase = .failed(PublishRun.takenBackNote)
            }
        }
    }

    private var waitNote: String? {
        if batch.done { return nil }
        if batch.runs.contains(where: { $0.phase == .composing || $0.waitingForApp }) { return "正在合成视频，请停留在此页" }
        if publishingHere { return "正在自动操作，保持解锁，先别碰\(Dev.model)" }
        // 当场发 makes the pictures here and uploads nothing.
        if batch.runs.contains(where: { $0.working && $0.local }) { return "正在准备图片" }
        if batch.runs.contains(where: { $0.working && $0.way == .server }) { return "正在上传，可切换到其他 App；请勿从后台关闭 OneFlow，否则上传会中断" }
        if batch.runs.contains(where: \.working) { return "正在上传，请稍候" }
        // 当场发 finishing (its copies cleared from 相簿): nothing goes on without this device.
        if batch.runs.contains(where: \.local) { return "正在收尾" }
        return nil
    }

    /// This device is driving the platform's app for one of the posts: 停止发布 is offered.
    private var publishingHere: Bool {
        batch.runs.contains { if case .onDevice = $0.phase { return true }; return false }
    }

    private var progress: some View {
        List {
            ForEach(batch.runs) { run in
                RunSection(run: run, pid: pid)
            }
        }
        .macSheetFit()
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 12) {
                if let waitNote {
                    Text(waitNote).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        .accessibilityIdentifier("publishWait")
                }
                if publishingHere {
                    Button(role: .destructive) {
                        OnDevicePublisher.shared.stop()
                    } label: {
                        Text("停止发布").font(.headline).frame(maxWidth: .infinity)
                    }
                    .glassButton()
                    .controlSize(.large)
                    .accessibilityIdentifier("publish-stop")
                } else if canTakeBack {
                    Button(role: .destructive) {
                        takeBackUploads()
                    } label: {
                        Text("撤回").font(.headline).frame(maxWidth: .infinity)
                    }
                    .glassButton()
                    .controlSize(.large)
                    .accessibilityIdentifier("publish-takeback")
                } else if waitNote == nil {
                    Button {
                        dismiss()
                    } label: {
                        Text(batch.done ? "完成" : "关闭，发布机继续发布").font(.headline).frame(maxWidth: .infinity)
                    }
                    .glassButton()
                    .controlSize(.large)
                    .accessibilityIdentifier("publishDone")
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 8)
        }
        .task(id: batch.done) {
            while !Task.isCancelled && batch.done {
                for run in batch.runs {
                    guard let jid = run.jobId, let post = store.project(pid)?.post(run.id),
                          let r = post.records.first(where: { $0.id == jid }), r.active,
                          let next = await StatusSync.refresh(r) else { continue }
                    store.setRecord(next, post: run.id, pid: pid)
                    if next.state(post.platform)?.state != .uploading { run.unconfirmed = false }
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}

/// The steps of one post's publishing, as they happen.
private struct RunSection: View {
    @ObservedObject var run: PublishRun
    let pid: UUID
    @EnvironmentObject private var store: Store
    @EnvironmentObject private var library: PhotoLibrary
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var maker = VideoMaker.shared
    @ObservedObject private var machine = Machine.shared

    var body: some View {
        if let post = store.project(pid)?.post(run.id) {
            let rec = post.records.first { $0.id == run.jobId }
            Section(post.platform.label) {
                if post.isClip {
                    if post.platform != .mo { step(exportIcon, "导出视频", exportText) }
                } else if post.isVideo || run.asVideo {
                    step(videoIcon, "合成视频", videoText(post))
                } else {
                    step(prepIcon, post.isArticle ? "准备内容" : "准备图片", prepText)
                }
                if run.local {
                    localStep
                } else if !PublishRun.onPhone(post, moments: run.momentsToPublisher) {
                    sendStep
                }
                if run.sendError == nil && (!run.local || (run.real && !failed)) {
                    resultRow(post, rec)
                }
            }
        }
    }

    private var failed: Bool { if case .failed = run.phase { return true }; return false }

    private var sendStep: some View {
        let prog: UploadProgress? = {
            switch run.phase {
            case .uploading, .uploadingVideo: return run.uploadProgress
            default: return nil
            }
        }()
        let warn: Bool = {
            guard let stage = prog?.stage else { return false }
            switch stage {
            case .retrying, .stalled: return true
            case .uploading, .assembling: return false
            }
        }()
        return HStack(spacing: 14) {
            sendIcon.frame(width: 26)
            VStack(alignment: .leading, spacing: 4) {
                Text("提交发布机")
                Text(sendText)
                    .font(.subheadline)
                    .foregroundStyle(warn ? Color.orange : Color.secondary)
                    .monospacedDigit()
                if let prog, prog.totalBytes > 0 {
                    ProgressView(value: Double(min(prog.sentBytes, prog.totalBytes)), total: Double(prog.totalBytes))
                        .tint(warn ? .orange : .accentColor)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func step(_ icon: AnyView, _ title: String, _ sub: String) -> some View {
        HStack(spacing: 14) {
            icon.frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(sub).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private var pending: AnyView { AnyView(Image(systemName: "circle").foregroundStyle(.tertiary)) }
    private var check: AnyView { AnyView(Image(systemName: "checkmark.circle.fill").foregroundStyle(PF.ok)) }
    private var cross: AnyView { AnyView(Image(systemName: "xmark.circle.fill").foregroundStyle(.red)) }

    private var prepIcon: AnyView {
        switch run.phase {
        case .waiting: return pending
        case .preparing: return AnyView(ProgressView())
        case .failed: return run.prepared ? check : cross
        default: return check
        }
    }

    private var prepText: String {
        switch run.phase {
        case .waiting: return "等待中"
        case let .preparing(i, n): return "出图 \(i)/\(n)" + (run.step.map { "：\($0)" } ?? "")
        case .failed: return run.prepared ? "已完成" : "已中止"
        default: return "已完成"
        }
    }

    private var videoIcon: AnyView {
        if run.videoError != nil { return cross }
        if run.waitingForApp { return AnyView(Image(systemName: "pause.circle.fill").foregroundStyle(.orange)) }
        switch run.phase {
        case .waiting: return pending
        case .composing: return AnyView(ProgressView())
        case .failed: return cross
        default: return run.sendError == PublishRun.noPublisher ? pending : check
        }
    }

    private func videoText(_ post: Post) -> String {
        if let e = run.videoError { return e }
        if run.waitingForApp { return "已暂停：视频需在 App 内合成，回到 OneFlow 后自动继续" }
        switch run.phase {
        case .waiting: return "等待中"
        case .composing:
            // One cut for the whole 发布稿, shared by its platforms.
            if let p = maker.progress[post.draftID ?? post.id] {
                var s = "正在生成 \(Int((p.fraction * 100).rounded()))%"
                if let r = p.remaining, r > 3 { s += " · 约 \(Int(r.rounded())) 秒" }
                return s
            }
            return "使用已生成的视频"
        case .failed: return "已中止"
        default:
            if run.sendError == PublishRun.noPublisher { return "未合成（还没配对发布机）" }
            if run.asVideo { return "已合成音乐视频 · \((run.videoQuality ?? store.settings.videoQuality).title)" }
            let e = VideoEdit.of(post)
            let asked = e.resolution ?? store.settings.videoQuality
            let went = run.videoQuality ?? asked
            return "已合成 · \(e.aspect.title) · \(went.title)" + (went != asked ? "（超过上传上限，已从 \(asked.title) 降档）" : "")
        }
    }

    private var exportIcon: AnyView {
        if run.videoError != nil { return cross }
        switch run.phase {
        case .waiting: return pending
        case .exporting: return AnyView(ProgressView())
        case .failed: return cross
        default: return run.sendError == PublishRun.noPublisher ? pending : check
        }
    }

    private var exportText: String {
        if let e = run.videoError { return e }
        switch run.phase {
        case .waiting: return "等待中"
        case .exporting: return "正在导出"
        case .failed: return "已中止"
        default:
            if run.sendError == PublishRun.noPublisher { return "未导出（还没配对发布机）" }
            let size = run.sentBytes.map { Clip.megabytes($0) } ?? ""
            let res = run.sentShort.map { "\($0)p" } ?? "H.264"
            switch run.made {
            case .tooBig?: return (run.limitWhy.map { $0 + "，" } ?? "") + "已压成 \(res)，\(size)"
            case let .setting(q)?: return "按设置压成 \(q.title)，\(size)"
            case .hdr?: return "HDR 视频，网页版会显示发灰，已转成普通 \(res)，\(size)"
            case .format?: return "不能原样封装，已转成 H.264，\(size)"
            case .edited?: return "相册里改过，已按改过的样子导出，\(size)"
            default: return "原画，没有重新压缩" + (size.isEmpty ? "" : "，\(size)")
            }
        }
    }

    /// 当场发: this device is publishing the post, and the step it is on (停止发布 is at the bottom of the sheet).
    private var localStep: some View {
        let icon: AnyView
        let text: String
        switch run.phase {
        case .onDevice(let line):
            icon = AnyView(ProgressView())
            text = line.isEmpty ? "正在发" : line
        case .sent:
            icon = check
            text = run.localResult?.dryRunDone == true ? "已填好，没有发出" : "已完成"
        case .failed(let why):
            icon = cross
            text = why
        default:
            icon = pending
            text = "等待出图"
        }
        return step(icon, "在 \(Dev.model) 上发", text)
    }

    private var sendIcon: AnyView {
        if run.sendError != nil { return cross }
        if run.videoError != nil { return pending }
        if run.unconfirmed { return AnyView(ProgressView()) }
        switch run.phase {
        case .uploading, .uploadingVideo, .onDevice: return AnyView(ProgressView())
        case .waiting, .preparing, .composing, .exporting: return pending
        case .failed: return cross
        case .sent: return check
        }
    }

    private var sendText: String {
        if let e = run.sendError { return e }
        if run.videoError != nil { return "未提交" }
        if run.unconfirmed {
            switch run.way {
            case .icloud?: return "未收到 iCloud 的确认，正在查询结果"
            case .server?: return "未收到自建服务器的确认，正在查询结果"
            default: return RelayError.uncertain.localizedDescription
            }
        }
        let who = run.toName ?? machine.name
        switch run.phase {
        case .uploading where store.project(pid)?.isRemote == true && run.step?.isEmpty == false:
            return run.step ?? ""
        case let .uploading(i, n):
            let head: String
            switch run.way {
            case .icloud?: head = "放进 iCloud \(i)/\(n)"
            case .server?: head = "上传到自建服务器 \(i)/\(n)"
            case .lan?: head = "传给「\(who)」\(i)/\(n)"
            case nil: head = "上传 \(i)/\(n)"
            }
            if let prog = run.uploadProgress {
                switch prog.stage {
                case .retrying, .stalled, .assembling:
                    return "\(head) · \(prog.detailText)"
                case .uploading:
                    if let retry = run.photoRetry { return "正在补传第 \(retry.number) 张图片（第 \(retry.attempt) 次）" }
                    return prog.totalBytes > 0 ? "\(head) · \(prog.detailText)" : head
                }
            }
            if let retry = run.photoRetry { return "正在补传第 \(retry.number) 张图片（第 \(retry.attempt) 次）" }
            return head
        case .uploadingVideo:
            let prefix: String
            switch run.way {
            case .icloud?: prefix = "放进 iCloud · 视频"
            case .server?: prefix = "上传到自建服务器 · 视频"
            case .lan?: prefix = "传给「\(who)」· 视频"
            case nil: prefix = "上传视频"
            }
            if let prog = run.uploadProgress, !prog.detailText.isEmpty {
                return "\(prefix) \(prog.detailText)"
            }
            return prefix
        case .onDevice(let line): return line
        case .composing, .exporting: return "等待视频"
        case .waiting, .preparing: return "等待出图"
        case .failed: return "上传失败"
        case .sent:
            let leave = Dev.bare == "Mac" ? "可关闭窗口" : "可锁屏离开"
            switch run.way {
            case .icloud?: return "已放进 iCloud，\(leave)"
            case .server?: return "已交给自建服务器" + (PublisherBook.shared.saved.publishers.count > 1 ? "，由「\(who)」发" : "") + "，\(leave)"
            case .lan?: return "已传给「\(who)」，\(leave)"
            case nil: return "已接收，\(leave)"
            }
        }
    }

    private var onPhone: Bool {
        if run.waitingForApp { return true }
        switch run.phase {
        case .waiting, .preparing, .composing, .exporting: return true
        default: return false
        }
    }

    private func resultRow(_ post: Post, _ rec: PubRecord?) -> some View {
        let s = rec?.state(post.platform).flatMap { onPhone && $0.state == .uploading ? nil : $0 }
        // A 发布机 that did not come: the post can be sent again, so it needs the person (orange); red is for what cannot connect.
        let needsYou = RouteFailure.isNoShow(s?.message)
        let waitingHere = run.local && (s?.state.active ?? true)
        // With a code to scan under it the row is tall: the icon stays by its two lines, not halfway down the code.
        let scanning = s?.state == .running && s?.scan != nil
        return HStack(alignment: scanning ? .top : .center, spacing: 14) {
            stateIcon(waitingHere ? nil : s, needsYou: needsYou).frame(width: 26, height: scanning ? 40 : nil)
            VStack(alignment: .leading, spacing: 2) {
                Text(PublishRun.onPhone(post, moments: run.momentsToPublisher) && !run.local ? "朋友圈" : "发布结果")
                Text(waitingHere ? "等待" : rowText(s, post, way: rec?.way ?? run.way, via: rec?.publisher)).font(.subheadline).foregroundStyle(Self.dryRunDone(s) ? PF.ok : waitingHere ? .secondary : needsYou ? .orange : s.map { stateColor($0.state) } ?? .secondary)
                if let note = run.copyNote {
                    Text(note).font(.footnote).foregroundStyle(.orange)
                }
                // The 发布机 waits on a code to scan (公众号's administrator): the code, and 隔空投送 to another screen.
                if let rec, let s, s.state == .running, let scan = s.scan {
                    ScanCodeCard(record: rec, platform: post.platform, scan: scan).padding(.top, 6)
                }
                // A 发布机 that did not come for it: the way to look at how the post is sent.
                if RouteFailure.isNoShow(s?.message) {
                    Button("检查传送方式") {
                        AppObjects.router?.guideNote = RouteFailure.guideNote(way: rec?.way ?? run.way, name: machine.name)
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { AppObjects.router?.routeGuide = true }
                    }
                    .font(.footnote.weight(.semibold))
                    .accessibilityIdentifier("publish-route")
                }
            }
            Spacer()
            if post.platform == .mo, s?.state == .ready {
                Button("打开微信") {
                    if let u = URL(string: "weixin://") { UIApplication.shared.open(u) }
                }
                .glassProminentButton()
            }
        }
        .padding(.vertical, 2)
    }

    /// `via`: the 发布机 the job went to (`PubRecord.publisher`): 朋友圈 may go to the paired iPad while the rest goes to the Mac.
    private func rowText(_ s: PubPlatform?, _ post: Post, way: Way?, via: String? = nil) -> String {
        guard let s else { return "等待中" }
        if post.platform == .bili, s.state == .done || s.dryRunDone, let message = s.message { return message }
        let other = via.flatMap { PublisherBook.shared.publisher($0) }.flatMap { $0.id == PublisherBook.shared.current?.id ? nil : $0 }
        if s.dryRunDone { return other.map { "「\($0.name)」试运行完成" } ?? "试运行完成" }
        if s.state == .done, let o = other { return "「\(o.name)」" + stateText(s) }
        let who = other?.name ?? machine.name
        let offline = other.map { o in machine.others.first { $0.publisher.id == o.id }?.reading.status == .offline }
            ?? (machine.status == .offline)
        // What the 发布机 or the server said, in the words of the way it went (who did not come for it, and for how long).
        var message = RouteFailure.tell(s.message, way: way, name: who)
        if PublisherBook.shared.saved.publishers.count > 1 {
            message = message?.replacingOccurrences(of: "在 Mac 的", with: "在「\(who)」的")
        }
        if let m = message, s.state == .failed || s.state == .needsUser || s.state == .ready { return m }
        // Live posts say where they are on the Xiaomi (正在把 3 张传给小米, 小米锁屏了，在等解锁 …).
        if let m = message, s.state == .running, !m.isEmpty { return m }
        // iCloud says each step: put there, waiting for the 发布机 (how long), taken from there.
        if let m = message, s.state == .queued, !m.isEmpty {
            return offline ? m + "。「\(who)」离线，30 分钟内上线就发" : m
        }
        let viaBrowser = post.platform != .mo && !post.sendsLive(library: library)
        let loggedOut = viaBrowser && other == nil && machine.logins[post.platform.rawValue] == false
        if let stage = s.stage, s.state == .queued || s.state == .running, way != nil { return "「\(who)」" + stage }
        switch s.state {
        case .scheduled:
            if let message, message.hasPrefix("平台定时") { return message }
            if loggedOut { return "已定时 · 到点前请在\(who)上登录\(post.platform.label)" }
            if offline { return "已定时 · 到点时\(who)要在线" }
            return "发布机将准时发布"
        case .queued where offline:
            return "排队中 · \(who)离线，30 分钟内上线就发"
        case .queued where s.ahead != nil:
            return "排队 · " + (s.ahead == 0 ? "下一个轮到" : "前面还有 \(s.ahead!) 条")
        case .queued:
            switch way {
            case .icloud?: return "「\(who)」已从 iCloud 领到，排队中"
            case .server?: return "已交给自建服务器，等「\(who)」来领取"
            case .lan?: return "已传给「\(who)」，排队中"
            case nil: return stateText(s.state)
            }
        case .running where way != nil: return "「\(who)」正在发布"
        case .done: return stateText(s)
        default: return stateText(s.state)
        }
    }

    /// A 发布机's 试运行 that stopped before the Post button as it should (an iPad 当发布机 in 试运行): done, not a failure.
    static func dryRunDone(_ s: PubPlatform?) -> Bool { s?.dryRunDone == true }

    private func stateIcon(_ p: PubPlatform?, needsYou: Bool = false) -> AnyView {
        if Self.dryRunDone(p) { return check }
        if needsYou { return AnyView(Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)) }
        switch p?.state {
        case .some(.done), .some(.ready): return check
        case .some(.running), .some(.uploading): return AnyView(ProgressView())
        case .some(.failed), .some(.needsUser): return AnyView(Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange))
        case .some(.scheduled): return AnyView(Image(systemName: "clock").foregroundStyle(.orange))
        default: return pending
        }
    }
}

/// A relay from before video covers answers cover.jpg with 404.
enum ClipRelayError: LocalizedError {
    case oldRelay
    /// A file went up in parts and the other end did not know the address (404, 405): which file, what it answered.
    case noParts(file: String, code: Int)
    /// The big file kept breaking off: tried this many times.
    case interrupted(Int)
    var errorDescription: String? {
        switch self {
        case .oldRelay: return "发布机还不收封面：先更新发布机，或恢复默认封面再发"
        case let .noParts(file, code): return "传\(Self.said(file))时对方不收分片（错误码 \(code)），没发出去。"
        case .interrupted(let n): return "网络太差，试了 \(n) 次没传完。网好了再点发布，已传的部分会接着传。"
        }
    }

    static func noPartsSaid(file: String, code: Int, way: Way, name: String) -> String {
        let what = said(file)
        switch way {
        case .server:
            return "自建服务器不收分片（传\(what)时回错误码 \(code)），没发出去：服务器是 12-03 以前的版本。更新服务器后重发"
                + (file == "video.mp4" ? "，或在设置里把视频画质改成 1080p 再发" : "") + "。"
        case .lan:
            return "「\(name)」（同一 Wi-Fi 直连）不收分片（传\(what)时回错误码 \(code)），没发出去。可以重发；仍不行就在设置里改走自建服务器。"
        case .icloud:
            return "iCloud 没收下\(what)（错误码 \(code)），没发出去，可以重发。"
        }
    }

    static func said(_ file: String) -> String {
        let n = Int(file.prefix { $0.isNumber })
        if file == AlbumMusic.fileName { return "配乐" }
        if file == "video.mp4" { return "视频" }
        if file == "cover.jpg" { return "封面" }
        if let n, file.hasSuffix(".mov") { return "第 \(n) 张的实况视频" }
        if let n, file.hasSuffix(".jpg") { return "第 \(n) 张图" }
        return file
    }
}


/// When a step of 出图 last moved, for `PublishRun.guarded`.
final class StepClock: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date()
    private var ended = false
    private var shown: Double?

    /// The step made progress (`fraction` 0…1 when it knows how far).
    func tick(_ fraction: Double? = nil) {
        lock.withLock {
            if fraction != shown { last = Date() }
            if let fraction { shown = fraction }
        }
    }

    var idle: Double { lock.withLock { Date().timeIntervalSince(last) } }
    var fraction: Double? { lock.withLock { shown } }
    var done: Bool { lock.withLock { ended } }

    /// True for the first caller only: the step's one end.
    func finish() -> Bool { lock.withLock { if ended { return false }; ended = true; return true } }
}

/// A platform whose page opens over the 发布 sheet (去换号).
struct PlatformPick: Identifiable { let id: String }
