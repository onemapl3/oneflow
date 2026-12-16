import CryptoKit
import Foundation
import Photos
import UIKit

/// Tracks remote publish command IDs keyed by job ID so `StatusSync` and 撤回 keep working even after `PublishSheet` closes.
@MainActor
final class SpaceCommandTracker {
    static let shared = SpaceCommandTracker()
    private var jobToCommand: [String: String] = [:]
    private let file: URL

    private init() {
        var name = "PubFlow"
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-pfScratchStore") { name = "PubFlowScratch" }
        #endif
        file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent("space-commands.json")
        if let data = try? Data(contentsOf: file),
           let map = try? JSONDecoder().decode([String: String].self, from: data) {
            jobToCommand = map
        }
    }

    func register(jobID: String, commandID: String) {
        jobToCommand[jobID] = commandID
        save()
    }

    func commandID(for jobID: String) -> String? { jobToCommand[jobID] }

    func remove(jobID: String) {
        guard jobToCommand.removeValue(forKey: jobID) != nil else { return }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(jobToCommand) {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
    }

    /// Queries Space command status for `StatusSync.refresh`. Returns updated `PubRecord` or nil.
    func refreshRecord(_ rec: PubRecord) async -> PubRecord? {
        guard let cid = commandID(for: rec.id), let client = SpaceSync.shared.serverClient else { return nil }
        guard let st = try? await client.getCommand(cid) else { return nil }
        var next = rec
        let keys = Array(rec.platforms.keys)
        switch st.state {
        case "queued", "rendering", "uploading":
            for k in keys {
                var p = next.platforms[k] ?? PubPlatform(state: .uploading)
                p.state = .uploading
                p.stage = st.stage
                if st.cancelRequested == true {
                    p.cancelling = true
                    p.stage = "正在撤回"
                }
                next.platforms[k] = p
            }
            return next == rec ? nil : next
        case "submitted":
            if st.localSelf == true, let plats = st.platforms, !plats.isEmpty {
                for (k, v) in plats {
                    let s = PubState(rawValue: v.state) ?? .running
                    var p = PubPlatform(state: s, message: v.message, url: v.url)
                    p.phase = v.phase
                    if s == .queued || s == .running { p.stage = st.stage }
                    next.platforms[k] = p
                }
                if !next.active { remove(jobID: rec.id) }
                return next == rec ? nil : next
            }
            // Cross-publisher handoff done: let standard Relay `StatusSync` track the target publisher's job!
            remove(jobID: rec.id)
            return nil
        case "done", "needs_user":
            if let plats = st.platforms, !plats.isEmpty {
                for (k, v) in plats {
                    let s = PubState(rawValue: v.state) ?? (st.state == "done" ? .done : .needsUser)
                    next.platforms[k] = PubPlatform(state: s, message: v.message, url: v.url)
                }
            } else {
                for k in keys {
                    next.platforms[k] = PubPlatform(state: st.state == "done" ? .done : .needsUser, message: st.stage)
                }
            }
            remove(jobID: rec.id)
            return next == rec ? nil : next
        case "cancelled":
            for k in keys where next.platforms[k]?.state.active == true {
                next.platforms[k] = PubPlatform(state: .failed, message: "已撤回")
            }
            remove(jobID: rec.id)
            return next == rec ? nil : next
        case "failed":
            let msg = st.error ?? st.stage ?? "源设备出图或发布失败"
            for k in keys where next.platforms[k]?.state.active == true {
                next.platforms[k] = PubPlatform(state: .failed, message: msg)
            }
            remove(jobID: rec.id)
            return next == rec ? nil : next
        default:
            return nil
        }
    }
}

// MARK: - Viewer-Side Remote Publish Orchestrator

@MainActor
enum RemotePublishClient {
    /// Extracts the raw relay publisher id (`p_...`) from a `Relay` or `PairedPublisher.id`.
    static func rawPublisherID(from relay: Relay?, fallback: String?) -> String? {
        if let pid = relay?.cfg.publisher {
            if let p = PublisherBook.shared.publisher(pid) { return p.publisher }
            if let bar = pid.lastIndex(of: "|") { return String(pid[pid.index(after: bar)...]) }
            return pid
        }
        return fallback
    }

    static func run(
        run: PublishRun,
        store: Store,
        library: PhotoLibrary,
        project p: Project,
        post: Post,
        collection c: PCollection?,
        record initialRecord: PubRecord,
        schedule: Date?,
        relay: Relay?
    ) async {
        var record = initialRecord
        let pl = post.platform
        let key = pl.rawValue
        let pid = p.id

        func failNow(_ msg: String) {
            run.sendError = msg
            record.platforms[key] = PubPlatform(state: .failed, message: msg)
            store.setRecord(record, post: post.id, pid: pid)
            run.phase = .sent
        }

        guard let origin = p.origin else {
            failNow("缺少源设备信息")
            return
        }
        let status = SpaceSync.shared.originStatus(for: p)
        if let why = status.blockReason {
            failNow(why)
            return
        }
        guard let client = SpaceSync.shared.serverClient else {
            failNow("未连接到自建服务器")
            return
        }

        let targetPubID = rawPublisherID(from: relay, fallback: origin.publisherID)
            ?? SpaceSync.shared.publishers.first(where: \.online)?.id
        guard let targetPubID, !targetPubID.isEmpty else {
            failNow(PublishRun.noPublisher)
            return
        }
        let targetName: String = {
            if let relay { return PublishRun.publisherName(relay) }
            if let pub = SpaceSync.shared.publishers.first(where: { $0.id == targetPubID }) { return pub.name }
            return origin.deviceName
        }()
        let sameAsOrigin = origin.publisherID == targetPubID

        run.toName = targetName
        run.way = .server
        run.phase = .preparing(1, max(1, post.ids.count))
        run.step = sameAsOrigin
            ? "交由 \(origin.deviceName) 用原片出图并直接发布（无需传图）"
            : "交由 \(origin.deviceName) 用原片出图，再转交 \(targetName)"

        // Stage custom watermark PNG or BGM audio by SHA-256 if the viewer chose one not already on the origin.
        var sigImageSHA: String?
        var sigImageName: String?
        if let imgName = customSignatureImageName(post: post, signature: store.settings.signature) {
            let url = MarkStore.folder.appendingPathComponent(imgName)
            if let data = try? Data(contentsOf: url) {
                let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                if (try? await client.uploadAsset(sha256: sha, data: data)) != nil {
                    sigImageSHA = sha
                    sigImageName = imgName
                }
            }
        }
        var songSHA: String?
        var songName: String?
        if post.isVideo || p.draft(of: post.id)?.bgm?.asVideo(pl) == true {
            let songURL: URL? = post.isVideo
                ? VideoEdit.of(post).songURL
                : p.draft(of: post.id)?.bgm?.song.map { MusicStore.dir.appendingPathComponent($0) }
            if let songURL, let data = try? Data(contentsOf: songURL) {
                let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                if (try? await client.uploadAsset(sha256: sha, data: data)) != nil {
                    songSHA = sha
                    songName = songURL.lastPathComponent
                }
            }
        }

        let place = await PublishRun.sentPlace(p, post, library: library)
        let isDry: Bool = {
            if ProcessInfo.processInfo.environment["PUBFLOW_DRY_RUN"] == "1" { return true }
            #if DEBUG
            if DemoSeed.enabled && UserDefaults.standard.bool(forKey: "pfDry") { return true }
            #endif
            return false
        }()
        // The post's 带平台推荐话题 (named for 小红书 when it was 小红书's alone; 抖音 reads it too).
        let suggestXHS = post.suggestTopics != false && ModelConsent.current.allowed
        let recipe = RemotePublishRecipe(
            post: post,
            collection: c,
            draftBGM: p.draft(of: post.id)?.bgm,
            place: place,
            signature: store.settings.signature,
            quality: store.settings.quality,
            videoSendQuality: store.settings.sendQuality,
            videoResolution: store.settings.videoQuality,
            targetPublisherID: targetPubID,
            targetPublisherName: targetName,
            targetAccount: post.account,
            suggestXHS: suggestXHS,
            signatureImageSHA: sigImageSHA,
            signatureImageName: sigImageName,
            songSHA: songSHA,
            songName: songName
        )

        let cid = "cmd_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
        let scheduleISO = schedule.map { ISO8601DateFormatter().string(from: $0) }
        SpaceCommandTracker.shared.register(jobID: record.id, commandID: cid)

        do {
            try await client.createCommand(
                id: cid,
                origin: origin.memberID,
                projectID: pid.uuidString,
                jobID: record.id,
                targetPublisher: targetPubID,
                dry: isDry,
                schedule: scheduleISO,
                recipe: recipe
            )
        } catch {
            SpaceCommandTracker.shared.remove(jobID: record.id)
            failNow(error.localizedDescription)
            return
        }

        // Poll command progress until origin finishes rendering & submits (or finishes local self-publish).
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(900))
            if Task.isCancelled { break }
            // Check if user tapped 撤回 locally.
            if store.project(pid)?.post(post.id)?.records.first(where: { $0.id == record.id })?.state(pl)?.takenBack == true {
                try? await client.cancelCommand(cid)
                SpaceCommandTracker.shared.remove(jobID: record.id)
                run.phase = .sent
                return
            }
            guard let st = try? await client.getCommand(cid) else { continue }
            if let stage = st.stage, !stage.isEmpty {
                run.step = stage
                record.platforms[key] = PubPlatform(state: .uploading, stage: stage)
                store.setRecord(record, post: post.id, pid: pid)
            }
            switch st.state {
            case "queued", "rendering":
                let pct = st.progress ?? 0
                let total = max(1, post.ids.count)
                let cur = max(1, min(total, Int((pct * Double(total)).rounded(.up))))
                run.phase = .preparing(cur, total)
            case "uploading":
                run.prepared = true
                let pct = st.progress ?? 0
                let total = max(1, post.ids.count)
                let cur = max(1, min(total, Int((pct * Double(total)).rounded(.up))))
                run.phase = .uploading(cur, total)
            case "submitted":
                run.prepared = true
                if st.localSelf == true {
                    // Origin IS the publisher and took it directly via local cloud-inbox (0 bytes over relay)!
                    if let plats = st.platforms, let rp = plats[key] {
                        let s = PubState(rawValue: rp.state) ?? .queued
                        record.platforms[key] = PubPlatform(state: s, message: rp.message, url: rp.url, stage: st.stage, phase: rp.phase)
                    } else {
                        record.platforms[key] = PubPlatform(state: schedule == nil ? .queued : .scheduled, stage: st.stage)
                    }
                    store.setRecord(record, post: post.id, pid: pid)
                    run.phase = .sent
                    return
                } else {
                    // Origin uploaded to targetPublisher's relay queue under `record.id`!
                    SpaceCommandTracker.shared.remove(jobID: record.id)
                    record.platforms[key] = PubPlatform(state: schedule == nil ? .queued : .scheduled)
                    store.setRecord(record, post: post.id, pid: pid)
                    run.phase = .sent
                    return
                }
            case "done", "needs_user":
                if let plats = st.platforms, let rp = plats[key] {
                    let s = PubState(rawValue: rp.state) ?? (st.state == "done" ? .done : .needsUser)
                    record.platforms[key] = PubPlatform(state: s, message: rp.message, url: rp.url)
                } else {
                    record.platforms[key] = PubPlatform(state: st.state == "done" ? .done : .needsUser, message: st.stage)
                }
                SpaceCommandTracker.shared.remove(jobID: record.id)
                store.setRecord(record, post: post.id, pid: pid)
                run.phase = .sent
                return
            case "cancelled":
                SpaceCommandTracker.shared.remove(jobID: record.id)
                record.platforms[key] = PubPlatform(state: .failed, message: "已撤回")
                store.setRecord(record, post: post.id, pid: pid)
                run.phase = .sent
                return
            case "failed":
                SpaceCommandTracker.shared.remove(jobID: record.id)
                failNow(st.error ?? st.stage ?? "源设备出图或发布失败")
                return
            default:
                break
            }
        }
    }

    private static func customSignatureImageName(post: Post, signature: SignatureSettings) -> String? {
        if let src = post.style?.signatureSource, src.kind == .image, !src.id.isEmpty { return src.id }
        if let name = signature.image, !name.isEmpty { return name }
        return nil
    }
}

// MARK: - Origin-Side Remote Publish Executor

@MainActor
final class RemotePublishExecutor {
    static let shared = RemotePublishExecutor()
    private var cancelledIDs = Set<String>()
    private init() {}

    func cancel(commandID: String) {
        cancelledIDs.insert(commandID)
    }

    func handleCommand(_ payload: [String: Any], client: SpaceClient) async {
        guard let cid = payload["commandId"] as? String,
              let pidStr = payload["projectId"] as? String,
              let jid = payload["jobId"] as? String,
              let targetPub = payload["targetPublisher"] as? String,
              let recipeObj = payload["recipe"],
              let recipeData = try? JSONSerialization.data(withJSONObject: recipeObj),
              let recipe = try? JSONDecoder().decode(RemotePublishRecipe.self, from: recipeData) else {
            return
        }
        let dry = (payload["dry"] as? Bool) ?? false
        let schedule = payload["schedule"] as? String
        let selfName = SpaceSync.shared.selfDeviceName

        func report(_ state: String, _ stage: String, _ progress: Double,
                    localSelf: Bool? = nil, platforms: [String: Any]? = nil, error: String? = nil) async -> Bool {
            if cancelledIDs.contains(cid) { return true }
            let cancel = (try? await client.reportCommand(cid, state: state, stage: stage, progress: progress,
                                                          localSelf: localSelf, platforms: platforms, error: error)) ?? false
            if cancel { cancelledIDs.insert(cid) }
            return cancel
        }

        if await report("rendering", "\(selfName) 正在准备原片…", 0.02) { return }

        guard let store = AppObjects.store, let library = AppObjects.library,
              let pid = UUID(uuidString: pidStr),
              let project = store.projects.first(where: { $0.id == pid }) else {
            _ = await report("failed", "源设备上找不到该项目", 0, error: "源设备上找不到该项目")
            return
        }

        // Download any transient custom watermark PNG or BGM audio staged by the viewer, then DELETE from server.
        if let sha = recipe.signatureImageSHA, let name = recipe.signatureImageName, !name.contains("/") {
            let dest = MarkStore.folder.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: dest.path),
               let data = try? await client.downloadAsset(sha256: sha) {
                try? FileManager.default.createDirectory(at: MarkStore.folder, withIntermediateDirectories: true)
                try? data.write(to: dest, options: .atomic)
            }
            await client.deleteAsset(sha256: sha)
        }
        if let sha = recipe.songSHA, let name = recipe.songName, !name.contains("/") {
            let dest = MusicStore.dir.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: dest.path),
               let data = try? await client.downloadAsset(sha256: sha) {
                try? FileManager.default.createDirectory(at: MusicStore.dir, withIntermediateDirectories: true)
                try? data.write(to: dest, options: .atomic)
            }
            await client.deleteAsset(sha256: sha)
        }

        let post = recipe.post
        let pl = post.platform
        let plKey = pl.rawValue
        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-rpub-\(jid)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        var attachments: [(name: String, url: URL)] = []
        var manifest: [String: Any] = [
            "id": jid,
            "project": project.name,
            "collection": recipe.collection?.name ?? project.name,
            "title": post.caption.title,
            "body": post.caption.body,
            "tags": post.caption.tags,
            "images": [String](),
            "confirm": true,
        ]
        if dry || ProcessInfo.processInfo.environment["PUBFLOW_DRY_RUN"] == "1" {
            manifest["dry"] = true
        }
        if let place = recipe.place, !place.isEmpty { manifest["place"] = place }
        if let schedule { manifest["schedule"] = schedule }

        // Step 1: Render full-resolution outputs directly from local originals on this origin device!
        do {
            if let clipID = post.clip {
                if await report("rendering", "\(selfName) 正在导出视频原片…", 0.15) { return }
                let mp4 = workDir.appendingPathComponent("video.mp4")
                if PhotoFiles.isFile(clipID) {
                    _ = try await Clip.export(file: clipID, to: mp4, quality: recipe.videoSendQuality, limit: Clip.hardMax)
                } else if let a = library.asset(clipID) {
                    _ = try await Clip.export(a, to: mp4, quality: recipe.videoSendQuality, limit: Clip.hardMax)
                } else {
                    throw Clip.Failure.fileMissing
                }
                attachments.append(("video.mp4", mp4))
                var spec: [String: Any] = ["mode": "video", "video": "video.mp4"]
                if let picked = Clip.sentCover(post) {
                    let cov = workDir.appendingPathComponent("cover.jpg")
                    try await Clip.cover(picked, library: library, to: cov)
                    attachments.append(("cover.jpg", cov))
                    spec["cover"] = "cover.jpg"
                }
                manifest["platforms"] = [plKey: spec]
            } else if post.isVideo || recipe.draftBGM?.asVideo(pl) == true {
                if await report("rendering", "\(selfName) 正在用原片合成音乐视频…", 0.2) { return }
                let edit: VideoEdit
                if post.isVideo {
                    edit = VideoEdit.of(post)
                } else {
                    edit = (recipe.draftBGM ?? DraftBGM()).edit(for: post, in: project)
                }
                let source = VideoSource.of(post, in: project, signature: recipe.signature)
                let made = try await VideoMaker.shared.makeForUpload(owner: post.draftID ?? post.id, edit: edit, source: source,
                                                                     resolution: edit.resolution ?? recipe.videoResolution)
                let mp4 = workDir.appendingPathComponent("video.mp4")
                try? FileManager.default.removeItem(at: mp4)
                try FileManager.default.copyItem(at: made.url, to: mp4)
                attachments.append(("video.mp4", mp4))
                manifest["platforms"] = [plKey: ["mode": "video", "video": "video.mp4"]]
            } else if post.isArticle, pl != .xhs, let art = post.article {
                var styled = post
                if art.framed == true { styled.style = post.frameStyle(recipe.collection) }
                let photos = Array(art.photos.compactMap { project.item($0) }.filter { !$0.isVideo }.prefix(35))
                var names: [String: String] = [:]
                for (i, it) in photos.enumerated() {
                    if await report("rendering", "\(selfName) 正在用原片出图 (\(i + 1)/\(photos.count))", Double(i) / Double(max(1, photos.count))) { return }
                    let name = String(format: "%02d.jpg", i + 1)
                    let dst = workDir.appendingPathComponent(name)
                    let ok = await Self.renderLocalPhoto(item: it, index: i, post: styled, signature: recipe.signature, full: true, library: library, to: dst)
                    guard ok else { throw SpaceClient.SpaceError.http(500, "第 \(i + 1) 张原片出图失败") }
                    names[it.id] = name
                    attachments.append((name, dst))
                }
                manifest["images"] = attachments.map(\.name)
                var articleDict: [String: Any] = [
                    "title": art.title,
                    "summary": art.summaryNow,
                    "blocks": art.blocks.compactMap { b -> [String: Any]? in
                        switch b.kind {
                        case .photo:
                            guard let photo = b.photo, let nm = names[photo] else { return nil }
                            return ["kind": "photo", "text": b.text, "photo": nm]
                        case .heading: return ["kind": "heading", "text": b.text]
                        case .text: return ["kind": "text", "text": b.text]
                        }
                    }
                ]
                if let cov = art.coverPhoto, let nm = names[cov] { articleDict["cover"] = nm }
                manifest["article"] = articleDict
                manifest["platforms"] = [plKey: ["mode": "article"]]
            } else {
                // Standard photo post (小红书 / 抖音 / 哔哩哔哩 / X / 公众号 / 朋友圈)
                let items = Array(post.ids.prefix(pl.limit).compactMap { project.item($0) })
                guard !items.isEmpty else {
                    _ = await report("failed", "没有可发布的照片", 0, error: "没有可发布的照片")
                    return
                }
                let full = recipe.quality == .original
                for (i, it) in items.enumerated() {
                    if await report("rendering", "\(selfName) 正在用原片出图 (\(i + 1)/\(items.count))", Double(i) / Double(items.count)) { return }
                    let name = String(format: "%02d.jpg", i + 1)
                    let dst = workDir.appendingPathComponent(name)
                    let ok = await Self.renderLocalPhoto(item: it, index: i, post: post, signature: recipe.signature, full: full, library: library, to: dst)
                    guard ok else { throw SpaceClient.SpaceError.http(500, "第 \(i + 1) 张原片出图失败") }
                    attachments.append((name, dst))
                }
                manifest["images"] = attachments.map(\.name)
                var spec: [String: Any] = ["count": attachments.count, "mode": "images"]
                if pl == .dy, let want = recipe.draftBGM?.douyin { spec["music"] = want }
                if pl == .mo, let v = post.visibility, ["private", "friends"].contains(v) { spec["visibility"] = v }
                if pl == .xhs {
                    if post.visibility == "private" { spec["visibility"] = "private" }
                }
                manifest["platforms"] = [plKey: spec]
            }
        } catch {
            _ = await report("failed", error.localizedDescription, 0, error: error.localizedDescription)
            return
        }

        // Apply account selection stamp
        PublishRun.stamp(&manifest, post)
        PublishRun.stampSuggest(&manifest, post, requested: recipe.suggestXHS)
        if cancelledIDs.contains(cid) { return }

        // Step 2: Deliver rendered files!
        // FAST PATH (0 photo bytes transferred!): if targetPublisher == THIS Mac AND local Node worker's cloud-inbox exists,
        // hard-link directly into cloud-inbox and mirror status back!
        let selfPubID = SpaceOriginService.shared.resolveSelfPublisherID()
        if let selfPubID, selfPubID == targetPub, let inboxJobs = Self.localCloudInboxJobsDir() {
            do {
                let targetJobDir = inboxJobs.appendingPathComponent(jid, isDirectory: true)
                let stage = inboxJobs.deletingLastPathComponent().appendingPathComponent(".space-in-" + UUID().uuidString)
                let stageFiles = stage.appendingPathComponent("files", isDirectory: true)
                try FileManager.default.createDirectory(at: stageFiles, withIntermediateDirectories: true)
                for (name, srcURL) in attachments {
                    let dst = stageFiles.appendingPathComponent(name)
                    do { try FileManager.default.linkItem(at: srcURL, to: dst) }
                    catch { try FileManager.default.copyItem(at: srcURL, to: dst) }
                }
                let manifestData = try JSONSerialization.data(withJSONObject: manifest)
                try manifestData.write(to: stage.appendingPathComponent("incoming.json"))
                let initialStatus: [String: Any] = [
                    "id": jid, "state": "uploading",
                    "platforms": [plKey: ["state": "queued"]]
                ]
                try JSONSerialization.data(withJSONObject: initialStatus).write(to: stage.appendingPathComponent("status.json"))
                try FileManager.default.moveItem(at: stage, to: targetJobDir)

                _ = await report("submitted", "已直接交给本机发布机（原片未传图）", 1.0,
                                 localSelf: true, platforms: [plKey: ["state": "queued"]])
                // Mirror local worker.mjs status/receipt back to Space command until terminal!
                await Self.mirrorLocalInboxJob(cid: cid, jid: jid, inboxJobs: inboxJobs, client: client)
                return
            } catch {
                // Fall through to relay upload if local cloud-inbox write fails.
            }
        }

        // Cross-publisher (or relay worker) path: upload rendered outputs directly to targetPublisher's queue on the relay!
        do {
            for (i, att) in attachments.enumerated() {
                if await report("uploading", "\(selfName) 正在将成品交给 \(recipe.targetPublisherName) (\(i + 1)/\(attachments.count))",
                                Double(i) / Double(max(1, attachments.count))) {
                    await client.relayCancelJob(targetPublisher: targetPub, jobID: jid)
                    return
                }
                try await client.relayUploadJobFile(targetPublisher: targetPub, jobID: jid, name: att.name, fileURL: att.url)
            }
            try await client.relaySubmitJob(targetPublisher: targetPub, jobID: jid, manifest: manifest)
            _ = await report("submitted", "已交由 \(recipe.targetPublisherName) 排队发布", 1.0, localSelf: false)
        } catch {
            _ = await report("failed", "提交到 \(recipe.targetPublisherName) 失败：\(error.localizedDescription)", 0,
                             error: error.localizedDescription)
        }
    }

    private static func renderLocalPhoto(item: PItem, index: Int, post: Post, signature: SignatureSettings,
                                         full: Bool, library: PhotoLibrary, to dest: URL) async -> Bool {
        let style = post.frameStyle(for: item.id)
        let aspect = post.aspect
        let isFile = PhotoFiles.isFile(item.id)
        let fileURL = isFile ? PhotoFiles.shared.url(for: item.id) : nil
        let asset = isFile ? nil : library.asset(item.id)
        let cachedInfo = PhotoInfoCache.shared.cached(item.id)
        return await Task.detached(priority: .userInitiated) {
            let maxPx = full ? Output.fullPixel(w: item.w, h: item.h, limit: .publish) : 3200
            let loaded: (SourcePhoto, PhotoInfo)?
            if isFile, let u = fileURL {
                loaded = PhotoSource.load(file: u, maxPixel: maxPx)
            } else if let a = asset {
                loaded = await PhotoSource.loadWithInfo(a, maxPixel: maxPx)
            } else {
                loaded = nil
            }
            guard let (src, rawInfo) = loaded else { return false }
            var info = cachedInfo ?? rawInfo.merged(with: item)
            if style.show.location, style.manual.location.trimmingCharacters(in: .whitespaces).isEmpty,
               info.place == nil, let la = info.lat, let lo = info.lon {
                info.place = await PhotoInfoCache.shared.place(la, lo)
            }
            let finalInfo = Output.info(info, index: index)
            if full {
                let img = Output.renderFull(src, item: item, style: style, info: finalInfo, aspect: aspect, signature: signature, limit: .publish)
                return Output.write(img, to: dest, quality: 0.95, limit: Output.publishBytes)
            }
            let canvas = CanvasSpec.published(aspect, style: style, large: false)
            return Output.write(Output.render(src, item: item, style: style, info: finalInfo, canvas: canvas, signature: signature), to: dest, quality: 0.92)
        }.value
    }

    /// Detects the local Mac Node publisher's `cloud-inbox/<namespace>/jobs` directory for 0-byte self-publish.
    private static func localCloudInboxJobsDir() -> URL? {
        #if targetEnvironment(macCatalyst)
        // If OneFlow's built-in MacWorker is running, jobs go through the server queue rather than Node's cloud-inbox.
        if MacWorker.shared.running { return nil }
        struct Binding: Decodable { let namespace: String }
        let inbox = URL(fileURLWithPath: AgentBrowser.realHome, isDirectory: true)
            .appendingPathComponent("Library/Application Support/PubFlow/cloud-inbox", isDirectory: true)
        guard let data = try? Data(contentsOf: inbox.appendingPathComponent("worker.json")),
              let b = try? JSONDecoder().decode(Binding.self, from: data),
              b.namespace.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil else {
            return nil
        }
        return inbox.appendingPathComponent(b.namespace, isDirectory: true).appendingPathComponent("jobs", isDirectory: true)
        #else
        return nil
        #endif
    }

    private static func mirrorLocalInboxJob(cid: String, jid: String, inboxJobs: URL, client: SpaceClient) async {
        let statusFile = inboxJobs.appendingPathComponent(jid).appendingPathComponent("status.json")
        let receiptFile = inboxJobs.deletingLastPathComponent().appendingPathComponent("receipts/\(jid).json")
        let deadline = Date().addingTimeInterval(3600)
        while Date() < deadline && !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            for url in [receiptFile, statusFile] {
                guard let data = try? Data(contentsOf: url),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let state = obj["state"] as? String else { continue }
                let plats = obj["platforms"] as? [String: Any]
                let done = ["done", "failed", "needs_user", "cancelled"].contains(state)
                let stage = done ? (state == "done" ? "发布完成" : "发布结束") : "本机发布机正在处理"
                _ = try? await client.reportCommand(cid, state: done ? state : "submitted", stage: stage,
                                                    progress: 1.0, localSelf: true, platforms: plats)
                if done { return }
                break
            }
        }
    }
}
