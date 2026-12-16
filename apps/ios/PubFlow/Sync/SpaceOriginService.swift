import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Photos
import UIKit
import UniformTypeIdentifiers

/// Origin-side daemon that publishes this device's local projects to the user's Space
/// and serves on-demand previews, video proxies, exact byte-for-byte originals,
/// synchronous remote edits, and remote publish commands.
///
/// Runs by default on Mac (and in Mac menu bar when window is closed), and on iPhone/iPad
/// while in foreground if the user turns on "共享本机项目" (Step 5).
@MainActor
final class SpaceOriginService: ObservableObject {
    static let shared = SpaceOriginService()

    @Published private(set) var running = false
    @Published private(set) var sharedProjectCount = 0
    @Published private(set) var lastHeartbeat: Date?
    @Published private(set) var activeUploads = 0

    private weak var store: Store?
    private weak var library: PhotoLibrary?
    private var heartbeatTask: Task<Void, Never>?
    private var pullTasks: [Task<Void, Never>] = []
    private var syncDebounceTasks: [UUID: Task<Void, Never>] = [:]
    private var revisions: [UUID: Int] = [:]
    private var uploadedBundleFingerprints: [String: String] = [:]
    private var localBundleCache: [String: Data] = [:] // "<pid>|<idx>" -> .pfpack data for LAN direct hits
    private var isForeground = true
    /// Previews and zoom pictures being read and sent to another device, a few at a time, in the order asked.
    private let serveTurns = ServeTurns(limit: 3)
    /// A sharing iPhone/iPad just sent to the background keeps answering for as long as iOS lets it (`beginGrace`).
    private var graceTask: Task<Void, Never>?
    private var graceBG: UIBackgroundTaskIdentifier = .invalid

    private static let revisionsFile: URL = {
        var name = "PubFlow"
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-pfScratchStore") { name = "PubFlowScratch" }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent("space-revisions.json")
    }()

    private static let videoProxyDir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PubFlowOriginVideoProxy", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private init() {
        loadRevisions()
        loadOnServer()
    }

    var shouldShare: Bool {
        !sharedLocalIDs.isEmpty
    }

    /// The local projects the other devices see: those picked in 设置 → 跨设备项目 that are still here. Debug runs can say
    /// `-pfSpaceShare YES` (all of them) or `NO` (none).
    var sharedLocalIDs: Set<UUID> {
        guard let store else { return [] }
        let locals = store.projects.filter { $0.inbox != true }
        #if DEBUG
        if let flag = SpaceSync.testArg("-pfSpaceShare") {
            let all = flag.uppercased() == "YES" || flag == "1" || flag.lowercased() == "true"
            return all ? Set(locals.map(\.id)) : []
        }
        #endif
        let picked = Set(store.settings.sharedProjects ?? [])
        return Set(locals.map(\.id).filter { picked.contains($0) })
    }

    func isShared(_ pid: UUID) -> Bool {
        sharedLocalIDs.contains(pid)
    }

    func configure(store: Store?, library: PhotoLibrary?) {
        self.store = store
        self.library = library
        if let store {
            store.onLocalProjectChanged = { [weak self] pid in
                self?.scheduleProjectSync(pid)
            }
            store.onLocalProjectDeleted = { [weak self] pid in
                self?.handleProjectDeleted(pid)
            }
        }
        refreshRunningState()
    }

    func refreshRunningState() {
        reconcileUnshared()
        guard SpaceSync.shared.isEnrolled else {
            stop(notifyOffline: false)
            stopPresence(notifyOffline: false)
            return
        }
        if shouldShare && appOpen {
            startIfNeeded()
        } else if shouldShare {
            // A sharing iPhone/iPad sent to the background: off the space at once, as before, so nobody waits on it.
            stop(notifyOffline: true)
            stopPresence(notifyOffline: true)
        } else {
            // Not sharing (or sharing just turned off): the presence heartbeat takes over at once (and tells the server
            // this device no longer shares), so no offline notice in between.
            stop(notifyOffline: false)
            refreshPresence()
        }
    }

    func setForeground(_ fg: Bool) {
        #if !targetEnvironment(macCatalyst)
        if !fg, isForeground, running {
            isForeground = false
            beginGrace()
            return
        }
        if fg { endGrace(stop: false) }
        #endif
        isForeground = fg
        #if !targetEnvironment(macCatalyst)
        refreshRunningState()
        // Back in front: say so now rather than at the next tick.
        if fg, presenceTask != nil { Task { await sendHeartbeat() } }
        #endif
    }

    /// The app counts as open on the Mac all the time (window or menu bar, from login on), on iPhone/iPad while in front
    /// and the short while after (`beginGrace`).
    private var appOpen: Bool {
        #if targetEnvironment(macCatalyst)
        return true
        #else
        return isForeground || graceTask != nil
        #endif
    }

    private func beginGrace() {
        endGrace(stop: false)
        graceBG = UIApplication.shared.beginBackgroundTask(withName: "SpaceServeGrace") { [weak self] in
            Task { @MainActor in self?.endGrace(stop: true) }
        }
        graceTask = Task { [weak self] in
            var idle = 0
            for _ in 0..<50 {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled else { return }
                idle = self.activeUploads == 0 ? idle + 1 : 0
                if idle >= 8 { break }
            }
            guard !Task.isCancelled else { return }
            self?.endGrace(stop: true)
        }
    }

    private func endGrace(stop: Bool) {
        let had = graceTask != nil
        graceTask?.cancel()
        graceTask = nil
        if stop && had { refreshRunningState() }
        if graceBG != .invalid {
            UIApplication.shared.endBackgroundTask(graceBG)
            graceBG = .invalid
        }
    }

    // MARK: - Presence (open, not sharing)

    private var presenceTask: Task<Void, Never>?

    private func refreshPresence() {
        let want = SpaceSync.shared.isEnrolled && !running && (appOpen || !shouldShare)
        if want, presenceTask == nil {
            let interval = heartbeatIntervalSec
            presenceTask = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.sendHeartbeat()
                    try? await Task.sleep(for: .seconds(interval))
                }
            }
        } else if !want {
            stopPresence(notifyOffline: false)
        }
    }

    private func stopPresence(notifyOffline: Bool, synchronous: Bool = false) {
        guard let t = presenceTask else { return }
        t.cancel()
        presenceTask = nil
        guard notifyOffline else { return }
        sendOffline(synchronous: synchronous)
    }

    var heartbeatIntervalSec: Int {
        #if DEBUG
        if let raw = SpaceSync.testArg("-pfSpaceHeartbeatSec"), let v = Int(raw), (2...60).contains(v) {
            return v
        }
        #endif
        return 15
    }

    func startIfNeeded() {
        guard !running, SpaceSync.shared.isEnrolled else { return }
        running = true
        stopPresence(notifyOffline: false)
        // Start Step-4 LAN HTTPS server alongside server relay.
        SpaceLANServer.shared.startIfPossible()

        let interval = heartbeatIntervalSec
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sendHeartbeat()
                try? await Task.sleep(for: .seconds(interval))
            }
        }

        // Launch 2 concurrent zero-poll Rendezvous pull loops so large downloads never block fast previews or edits.
        for _ in 0..<2 {
            let t: Task<Void, Never> = Task { [weak self] in
                await self?.pullLoop()
            }
            pullTasks.append(t)
        }

        // Publish the shared local projects right away; one picked later is published when it is picked.
        publishShared()
        #if targetEnvironment(macCatalyst)
        MacMenuBar.shared.updateStatus()
        #endif
    }

    func stop(notifyOffline: Bool, synchronous: Bool = false) {
        let wasRunning = running
        running = false
        heartbeatTask?.cancel()
        heartbeatTask = nil
        for t in pullTasks { t.cancel() }
        pullTasks.removeAll()
        for t in syncDebounceTasks.values { t.cancel() }
        syncDebounceTasks.removeAll()
        SpaceLANServer.shared.stop()
        if notifyOffline, wasRunning {
            sendOffline(synchronous: synchronous)
        }
        #if targetEnvironment(macCatalyst)
        MacMenuBar.shared.updateStatus()
        #endif
    }

    private func sendOffline(synchronous: Bool) {
        guard let client = SpaceSync.shared.serverClient else { return }
        if synchronous {
            client.goOfflineSync(timeout: 1.5)
            return
        }
        var bgTask: UIBackgroundTaskIdentifier = .invalid
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "SpaceGoOffline") {
            if bgTask != .invalid {
                UIApplication.shared.endBackgroundTask(bgTask)
                bgTask = .invalid
            }
        }
        Task.detached(priority: .userInitiated) {
            await client.goOffline()
            await MainActor.run {
                if bgTask != .invalid {
                    UIApplication.shared.endBackgroundTask(bgTask)
                    bgTask = .invalid
                }
            }
        }
    }

    /// Graceful synchronous-friendly shutdown hook (used when quitting on Mac or going background on iOS).
    func goOfflineNow() async {
        let wasRunning = running || presenceTask != nil
        presenceTask?.cancel(); presenceTask = nil
        running = false
        heartbeatTask?.cancel(); heartbeatTask = nil
        for t in pullTasks { t.cancel() }
        pullTasks.removeAll()
        for t in syncDebounceTasks.values { t.cancel() }
        syncDebounceTasks.removeAll()
        SpaceLANServer.shared.stop()
        if wasRunning, let client = SpaceSync.shared.serverClient {
            await client.goOffline()
        }
        #if targetEnvironment(macCatalyst)
        MacMenuBar.shared.updateStatus()
        #endif
    }

    func handleSystemSleep() {
        stop(notifyOffline: true, synchronous: true)
        stopPresence(notifyOffline: true, synchronous: true)
    }

    func handleSystemWake() {
        refreshRunningState()
        SpaceSync.shared.wake()
    }

    // MARK: - Heartbeat & Volume Detection

    func sendHeartbeat() async {
        // Sharing (`running`) or only present (open, not sharing): the latter without volumes or a LAN endpoint.
        let sharing = running
        guard sharing || presenceTask != nil, let client = SpaceSync.shared.serverClient else { return }
        let volumes = sharing ? Self.mountedRemovableVolumes() : []
        let pubID = resolveSelfPublisherID()
        let lan = sharing ? SpaceLANServer.shared.endpoint : nil
        do {
            try await client.heartbeat(
                name: SpaceSync.shared.selfDeviceName,
                kind: SpaceSync.shared.selfDeviceKind,
                sharesProjects: sharing && shouldShare,
                volumes: volumes,
                publisherID: pubID,
                lan: lan,
                heartbeatSec: heartbeatIntervalSec
            )
            lastHeartbeat = Date()
            sharedProjectCount = sharedLocalIDs.count
            #if targetEnvironment(macCatalyst)
            MacMenuBar.shared.updateStatus()
            #endif
        } catch {}
    }

    nonisolated static func mountedRemovableVolumes() -> [String] {
        #if targetEnvironment(macCatalyst)
        let root = URL(fileURLWithPath: "/Volumes", isDirectory: true)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.volumeIsRootFileSystemKey, .volumeIsInternalKey, .volumeNameKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var out: [String] = []
        for u in urls {
            let rv = try? u.resourceValues(forKeys: [.volumeIsRootFileSystemKey])
            if rv?.volumeIsRootFileSystem == true { continue }
            let name = u.lastPathComponent
            if !name.isEmpty { out.append(name) }
        }
        return out.sorted()
        #else
        return []
        #endif
    }

    nonisolated static func volumeName(forPath path: String) -> String? {
        guard path.hasPrefix("/Volumes/") else { return nil }
        let rest = path.dropFirst("/Volumes/".count)
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        let vol = String(rest[..<slash])
        return vol.isEmpty ? nil : vol
    }

    func resolveSelfPublisherID() -> String? {
        #if DEBUG
        if let pid = SpaceSync.testArg("-pfSpacePublisherID"), !pid.isEmpty { return pid }
        #endif
        if let myMember = SpaceSync.shared.devices.first(where: { $0.id == SpaceSync.shared.identity?.memberID }),
           let pid = myMember.publisherId, !pid.isEmpty {
            return pid
        }
        if let rid = try? RelayIdentity.load() { return rid.publisher }
        return nil
    }

    // MARK: - Project Catalog & .pfpack Thumbnail Bundle Publishing

    func scheduleProjectSync(_ pid: UUID, delayMs: Int = 500) {
        guard running, isShared(pid) else { return }
        syncDebounceTasks[pid]?.cancel()
        syncDebounceTasks[pid] = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled, let self else { return }
            await self.syncLocalProject(pid)
        }
    }

    private func handleProjectDeleted(_ pid: UUID) {
        syncDebounceTasks[pid]?.cancel()
        syncDebounceTasks.removeValue(forKey: pid)
        sharedProjectCount = sharedLocalIDs.count
        guard let client = SpaceSync.shared.serverClient else { return }
        Task { [weak self] in
            guard (try? await client.deleteProject(pid.uuidString)) != nil, let self else { return }
            if self.onServer.remove(pid) != nil { self.saveOnServer() }
        }
    }

    /// Every shared project not yet on the server (or changed), now; the count in 设置 follows.
    private func publishShared() {
        let ids = sharedLocalIDs
        sharedProjectCount = ids.count
        guard running else { return }
        for pid in ids where syncDebounceTasks[pid] == nil {
            scheduleProjectSync(pid, delayMs: 100)
        }
    }


    /// Local projects this device put on the server and has not taken off since, kept across launches. A project taken
    /// out of sharing is taken off the server (`DELETE`), so the other devices drop it at their next refresh; its photos
    /// and the project here stay as they are. A version from before kept no list: everything it ever sent counts.
    private var onServer: Set<UUID> = []
    private var unsharing: Set<UUID> = []

    private static let onServerFile: URL = revisionsFile.deletingLastPathComponent().appendingPathComponent("space-on-server.json")

    private func loadOnServer() {
        if let data = try? Data(contentsOf: Self.onServerFile),
           let ids = try? JSONDecoder().decode([UUID].self, from: data) {
            onServer = Set(ids)
        } else {
            onServer = Set(revisions.keys)
        }
    }

    private func saveOnServer() {
        try? FileManager.default.createDirectory(at: Self.onServerFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(Array(onServer).sorted { $0.uuidString < $1.uuidString }).write(to: Self.onServerFile, options: .atomic)
    }

    /// Takes off the server the projects of this device no longer shared, and starts sending the ones just picked.
    /// Runs on every change of 设置 → 跨设备项目 and at start; also when nothing is shared any more (the device then
    /// stops serving, but what it had sent must still go).
    func reconcileUnshared() {
        guard let store else { return }
        let shared = sharedLocalIDs
        let localIDs = Set(store.projects.map(\.id))
        // Projects deleted on this device are taken off by `handleProjectDeleted`; only those still here are dealt with.
        let off = onServer.subtracting(shared).intersection(localIDs).subtracting(unsharing)
        for pid in off {
            syncDebounceTasks[pid]?.cancel()
            syncDebounceTasks.removeValue(forKey: pid)
            // Pictures sent before must be sent again if it is shared again (the server dropped them with the project).
            uploadedBundleFingerprints = uploadedBundleFingerprints.filter { !$0.key.hasPrefix(pid.uuidString + "|") }
        }
        if !off.isEmpty, let client = SpaceSync.shared.serverClient {
            unsharing.formUnion(off)
            Task { [weak self] in
                for pid in off {
                    // Not there (404) counts as taken off; a failure is tried again at the next change or start.
                    let gone = (try? await client.deleteProject(pid.uuidString)) != nil
                    guard let self else { return }
                    self.unsharing.remove(pid)
                    guard gone else { continue }
                    self.onServer.remove(pid)
                    self.saveOnServer()
                    // Shared again while it was being taken off: sent again.
                    if self.isShared(pid) { self.scheduleProjectSync(pid, delayMs: 100) }
                }
            }
        }
        publishShared()
    }

    @discardableResult
    func syncLocalProject(_ pid: UUID, bumpRevision: Bool = true, uploadThumbsAsync: Bool = false) async -> Int? {
        guard running, isShared(pid), let store, let client = SpaceSync.shared.serverClient,
              let project = store.projects.first(where: { $0.id == pid && $0.inbox != true }) else { return nil }
        let rev: Int
        if bumpRevision {
            rev = (revisions[pid] ?? 0) + 1
            revisions[pid] = rev
            saveRevisions()
        } else {
            rev = max(1, revisions[pid] ?? 1)
            revisions[pid] = rev
        }

        // Enrich metadata off main actor (file sizes, filenames, /Volumes/<Vol>, fast EXIF header reads, cloudIDs).
        let enriched = await Self.enrichCatalog(project: project, revision: rev, library: library)
        // Skip uploading a stale catalog if a newer revision has already been scheduled/applied.
        guard running, revisions[pid] == rev else { return nil }
        // Taken out of sharing while it was read: not sent.
        guard isShared(pid) else { return nil }
        do {
            try await client.uploadProject(enriched)
        } catch {
            return nil
        }
        if !onServer.contains(pid) {
            onServer.insert(pid)
            saveOnServer()
        }

        // Generate & upload packed .pfpack thumbnail bundles (bundle 0 first, then parallel 4).
        if uploadThumbsAsync {
            Task { [weak self] in
                await self?.uploadThumbBundles(for: enriched, client: client)
            }
        } else {
            await uploadThumbBundles(for: enriched, client: client)
        }
        sharedProjectCount = sharedLocalIDs.count
        return rev
    }

    nonisolated private static func enrichCatalog(project: Project, revision: Int, library: PhotoLibrary?) async -> SpaceProjectCatalog {
        let items = project.items
        // PHAsset local info + optional cloud IDs, on a background thread (Photos is thread-safe for these reads).
        typealias PHInfo = (filename: String?, bytes: Int64?, cloudID: String?, live: Bool)
        let phIDs = items.filter { !PhotoFiles.isFile($0.id) }.map(\.id)
        // Without Photos access (a Mac build without the entitlement, or 照片 turned off) these reads hang or fail.
        let phInfo: [String: PHInfo] = (phIDs.isEmpty || !PhotoLibrary.hasPhotoLibraryAccess) ? [:] : await Task.detached(priority: .utility) {
            var out: [String: PHInfo] = [:]
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: phIDs, options: nil)
            var assetMap: [String: PHAsset] = [:]
            assets.enumerateObjects { a, _, _ in assetMap[a.localIdentifier] = a }
            let cloudMap = PHPhotoLibrary.shared().cloudIdentifierMappings(forLocalIdentifiers: phIDs)
            for id in phIDs {
                var fname: String?
                var bytes: Int64?
                if let a = assetMap[id], let res = PHAssetResource.assetResources(for: a).first {
                    fname = res.originalFilename
                    bytes = (res.value(forKey: "fileSize") as? NSNumber)?.int64Value
                }
                var cid: String?
                if let result = cloudMap[id], case .success(let cloud) = result {
                    cid = cloud.stringValue
                }
                out[id] = (fname, bytes, cid, LivePhoto.isLive(assetMap[id]))
            }
            return out
        }.value

        let cachedInfos: [String: PhotoInfo] = await MainActor.run {
            var m: [String: PhotoInfo] = [:]
            for it in items {
                if let hit = PhotoInfoCache.shared.cached(it.id) { m[it.id] = hit }
            }
            return m
        }

        // Parallel fast header EXIF read for file-backed items missing cached EXIF.
        let builtItems: [PItem] = await Task.detached(priority: .utility) {
            var out = items
            var volumesSet = Set<String>()
            for idx in out.indices {
                var it = out[idx]
                let bundle = idx / PFPack.bundleSize
                var meta = it.remote ?? RemoteItemMeta()
                meta.thumbBundle = bundle
                if PhotoFiles.isFile(it.id) {
                    if let fmeta = PhotoFiles.shared.meta(for: it.id) {
                        meta.filename = (fmeta.path as NSString).lastPathComponent
                        meta.bytes = fmeta.size
                        if let vol = SpaceOriginService.volumeName(forPath: fmeta.path) {
                            meta.volume = vol
                            volumesSet.insert(vol)
                        }
                        if let cached = cachedInfos[it.id] {
                            meta.exif = cached
                        } else if !it.isVideo {
                            let url = URL(fileURLWithPath: fmeta.path)
                            if let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) {
                                meta.exif = PhotoInfo.read(src).merged(with: it)
                            }
                        }
                    }
                } else if let info = phInfo[it.id] {
                    meta.filename = info.filename
                    meta.bytes = info.bytes
                    meta.cloudID = info.cloudID
                    meta.live = info.live ? true : nil
                    if let cached = cachedInfos[it.id] {
                        meta.exif = cached
                    }
                }
                it.remote = meta
                out[idx] = it
            }
            return out
        }.value

        let vols = Array(Set(builtItems.compactMap { $0.remote?.volume })).sorted()
        return SpaceProjectCatalog(
            id: project.id.uuidString,
            name: project.name,
            created: project.created,
            revision: revision,
            coverItem: builtItems.first?.id,
            volumes: vols.isEmpty ? nil : vols,
            items: builtItems,
            collections: project.collections,
            suggestions: project.suggestions,
            drafts: project.drafts
        )
    }

    private func uploadThumbBundles(for catalog: SpaceProjectCatalog, client: SpaceClient) async {
        let items = catalog.items
        guard !items.isEmpty else { return }
        let bundleCount = (items.count + PFPack.bundleSize - 1) / PFPack.bundleSize
        let pid = catalog.id

        func buildAndUpload(index b: Int) async {
            let start = b * PFPack.bundleSize
            let end = min(start + PFPack.bundleSize, items.count)
            let slice = Array(items[start..<end])
            let fp = slice.map { "\($0.id)|\($0.editKey)" }.joined(separator: ",")
            let cacheKey = "\(pid)|\(b)"
            if uploadedBundleFingerprints[cacheKey] == fp { return }

            let encoded: Data? = await Task.detached(priority: .utility) {
                var entries: [(String, Data)] = []
                entries.reserveCapacity(slice.count)
                for it in slice {
                    if let jpeg = await Self.encodeLocalThumbnail(item: it, maxPixel: 360, quality: 0.72) {
                        entries.append((it.id, jpeg))
                    }
                }
                guard !entries.isEmpty else { return nil }
                return PFPack.encode(entries)
            }.value
            guard let blob = encoded else { return }
            localBundleCache[cacheKey] = blob
            do {
                try await client.uploadThumbBundle(projectID: pid, index: b, data: blob)
                uploadedBundleFingerprints[cacheKey] = fp
            } catch {}
        }

        // Priority 1: Bundle 0 immediately so cover + first screen are live in < 1 second!
        await buildAndUpload(index: 0)
        if bundleCount <= 1 { return }

        // Priority 2: Remaining bundles in bounded parallel batches of 3.
        await withTaskGroup(of: Void.self) { group in
            var next = 1
            let limit = 3
            while next < min(1 + limit, bundleCount) {
                let idx = next; next += 1
                group.addTask { await self.buildAndUploadBundle(catalog: catalog, index: idx, client: client) }
            }
            for await _ in group {
                if next < bundleCount {
                    let idx = next; next += 1
                    group.addTask { await self.buildAndUploadBundle(catalog: catalog, index: idx, client: client) }
                }
            }
        }
    }

    private func buildAndUploadBundle(catalog: SpaceProjectCatalog, index b: Int, client: SpaceClient) async {
        let start = b * PFPack.bundleSize
        let end = min(start + PFPack.bundleSize, catalog.items.count)
        guard start < end else { return }
        let slice = Array(catalog.items[start..<end])
        let fp = slice.map { "\($0.id)|\($0.editKey)" }.joined(separator: ",")
        let cacheKey = "\(catalog.id)|\(b)"
        if uploadedBundleFingerprints[cacheKey] == fp { return }
        let encoded: Data? = await Task.detached(priority: .utility) {
            var entries: [(String, Data)] = []
            entries.reserveCapacity(slice.count)
            for it in slice {
                if let jpeg = await Self.encodeLocalThumbnail(item: it, maxPixel: 360, quality: 0.72) {
                    entries.append((it.id, jpeg))
                }
            }
            guard !entries.isEmpty else { return nil }
            return PFPack.encode(entries)
        }.value
        guard let blob = encoded else { return }
        localBundleCache[cacheKey] = blob
        do {
            try await client.uploadThumbBundle(projectID: catalog.id, index: b, data: blob)
            uploadedBundleFingerprints[cacheKey] = fp
        } catch {}
    }

    // MARK: - Zero-Poll Rendezvous Pull Loop

    private func pullLoop() async {
        while running && !Task.isCancelled {
            guard let client = SpaceSync.shared.serverClient else {
                try? await Task.sleep(for: .seconds(2))
                continue
            }
            do {
                let reqs = try await client.pullWait(timeout: 50)
                if reqs.isEmpty { continue }
                for req in reqs {
                    Task { [weak self] in
                        await self?.handlePullRequest(req, client: client)
                    }
                }
            } catch {
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func handlePullRequest(_ req: SpaceClient.PullRequest, client: SpaceClient) async {
        switch req.kind {
        case "media":
            await handleMediaPull(req.payload, client: client)
        case "mutate":
            await handleMutatePull(req, client: client)
        case "command":
            await RemotePublishExecutor.shared.handleCommand(req.payload, client: client)
        case "cancel_command":
            if let cid = req.payload["commandId"] as? String {
                RemotePublishExecutor.shared.cancel(commandID: cid)
            }
        default:
            break
        }
    }

    // MARK: - Serving Media (Preview / Zoom / Video Proxy / Exact Original)

    private func handleMediaPull(_ payload: [String: Any], client: SpaceClient) async {
        guard let tid = payload["transferId"] as? String,
              let pidStr = payload["projectId"] as? String,
              let itemID = payload["itemId"] as? String,
              let tier = payload["tier"] as? String else { return }
        let maxPixel = (payload["maxPixel"] as? Int) ?? (tier == "zoom" ? 2800 : 1600)

        activeUploads += 1
        defer { activeUploads = max(0, activeUploads - 1) }

        switch tier {
        case "preview", "zoom":
            let asked = Date()
            await serveTurns.take()
            defer { serveTurns.give() }
            guard Date().timeIntervalSince(asked) < 40 else { return }
            let res = await serveLocalPreview(projectID: pidStr, itemID: itemID, maxPixel: maxPixel)
            switch res {
            case let .success(jpeg):
                try? await client.uploadTransfer(tid, data: jpeg, contentType: "image/jpeg", filename: "preview.jpg")
            case let .failure(err):
                await client.failTransfer(tid, code: err.code, message: err.message, volume: err.volume)
            }

        case "video_proxy":
            let res = await serveLocalVideoProxy(projectID: pidStr, itemID: itemID)
            switch res {
            case let .success(url):
                try? await client.uploadTransferFile(tid, fileURL: url, contentType: "video/mp4", filename: "proxy.mp4")
            case let .failure(err):
                await client.failTransfer(tid, code: err.code, message: err.message, volume: err.volume)
            }

        case "original":
            let res = await serveLocalOriginalFile(projectID: pidStr, itemID: itemID)
            switch res {
            case let .success(file):
                defer { if file.isTemp { try? FileManager.default.removeItem(at: file.url) } }
                do {
                    try await client.uploadTransferFile(tid, fileURL: file.url, contentType: file.contentType, filename: file.filename)
                } catch {
                    await client.failTransfer(tid, code: "upload_failed", message: error.localizedDescription)
                }
            case let .failure(err):
                await client.failTransfer(tid, code: err.code, message: err.message, volume: err.volume)
            }

        default:
            await client.failTransfer(tid, code: "bad_tier", message: "不支持的媒体规格")
        }
    }

    struct MediaServeError: Error {
        let code: String
        let message: String
        let volume: String?
    }

    struct OriginalFileHandle {
        let url: URL
        let filename: String
        let contentType: String
        let isTemp: Bool
    }

    func serveLocalThumbBundle(projectID: String, index: Int) async -> Data? {
        let key = "\(projectID)|\(index)"
        if let hit = localBundleCache[key] { return hit }
        guard let pid = UUID(uuidString: projectID),
              let p = store?.projects.first(where: { $0.id == pid }) else { return nil }
        let start = index * PFPack.bundleSize
        let end = min(start + PFPack.bundleSize, p.items.count)
        guard start < end else { return nil }
        let slice = Array(p.items[start..<end])
        let blob: Data? = await Task.detached(priority: .userInitiated) {
            var entries: [(String, Data)] = []
            for it in slice {
                if let jpeg = await Self.encodeLocalThumbnail(item: it, maxPixel: 360, quality: 0.72) {
                    entries.append((it.id, jpeg))
                }
            }
            return entries.isEmpty ? nil : PFPack.encode(entries)
        }.value
        if let blob { localBundleCache[key] = blob }
        return blob
    }

    func serveLocalSingleThumb(projectID: String, itemID: String) async -> Data? {
        guard let pid = UUID(uuidString: projectID),
              let item = store?.projects.first(where: { $0.id == pid })?.item(itemID) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            await Self.encodeLocalThumbnail(item: item, maxPixel: 360, quality: 0.72)
        }.value
    }

    func serveLocalPreview(projectID: String, itemID: String, maxPixel: Int) async -> Result<Data, MediaServeError> {
        let item = UUID(uuidString: projectID).flatMap { pid in
            store?.projects.first(where: { $0.id == pid })?.item(itemID)
        }
        if PhotoFiles.isFile(itemID) {
            guard let url = PhotoFiles.shared.url(for: itemID) else {
                if let path = PhotoFiles.shared.meta(for: itemID)?.path, let vol = Self.volumeName(forPath: path),
                   !FileManager.default.fileExists(atPath: "/Volumes/\(vol)") {
                    return .failure(MediaServeError(code: "volume_unmounted", message: "存储卡「\(vol)」未插", volume: vol))
                }
                return .failure(MediaServeError(code: "file_missing", message: "原文件找不到了", volume: nil))
            }
            let data: Data? = await Task.detached(priority: .userInitiated) {
                if PhotoFiles.isVideoFile(url) {
                    return Self.encodeVideoPoster(url: url, maxPixel: maxPixel, quality: 0.82)
                }
                // Fast embedded JPEG preview when available and large enough (1-5 ms for Canon/Fuji/Sony RAW!)
                if maxPixel <= 1650,
                   let cg = FileThumbDecoder.decodeEmbeddedIfLargeEnough(url: url, maxPixel: maxPixel, minLongEdge: min(maxPixel, 1400)) {
                    return Self.jpegData(cg, quality: 0.82)
                }
                guard let cg = FileThumbDecoder.decodeLarge(url: url, maxPixel: maxPixel) else { return nil }
                return Self.jpegData(cg, quality: 0.82)
            }.value
            if let data { return .success(data) }
            return .failure(MediaServeError(code: "decode_failed", message: "图片解码失败", volume: nil))
        }
        // PHAsset path (iPhone/iPad/Simulator origin)
        guard PhotoLibrary.hasPhotoLibraryAccess else { return .failure(Self.noPhotosAccess) }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [itemID], options: nil).firstObject else {
            return .failure(MediaServeError(code: "file_missing", message: "照片已不在系统相册中", volume: nil))
        }
        if asset.mediaType == .video || item?.isVideo == true {
            let img = await Self.phImage(asset: asset, maxPixel: maxPixel)
            if let cg = img?.cgImage, let data = Self.jpegData(cg, quality: 0.82) { return .success(data) }
            return .failure(MediaServeError(code: "decode_failed", message: "视频封面读取失败", volume: nil))
        }
        if let img = await Self.phImage(asset: asset, maxPixel: maxPixel, exact: true),
           let cg = Self.upright(img), let data = Self.jpegData(cg, quality: 0.82) {
            return .success(data)
        }
        if let src = await PhotoSource.loadWithInfo(asset, maxPixel: maxPixel)?.0,
           let data = Self.jpegData(src.image, quality: 0.82) {
            return .success(data)
        }
        return .failure(MediaServeError(code: "decode_failed", message: "照片读取失败", volume: nil))
    }

    func serveLocalVideoProxy(projectID: String, itemID: String) async -> Result<URL, MediaServeError> {
        let key = itemID.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        let cached = Self.videoProxyDir.appendingPathComponent("\(key).mp4")
        if FileManager.default.fileExists(atPath: cached.path) {
            return .success(cached)
        }
        let avAsset: AVAsset?
        if PhotoFiles.isFile(itemID) {
            guard let url = PhotoFiles.shared.url(for: itemID) else {
                if let path = PhotoFiles.shared.meta(for: itemID)?.path, let vol = Self.volumeName(forPath: path),
                   !FileManager.default.fileExists(atPath: "/Volumes/\(vol)") {
                    return .failure(MediaServeError(code: "volume_unmounted", message: "存储卡「\(vol)」未插", volume: vol))
                }
                return .failure(MediaServeError(code: "file_missing", message: "视频文件找不到了", volume: nil))
            }
            // If file is already a small MP4 (< 12 MB), serve directly with zero transcoding!
            if ["mp4", "m4v"].contains(url.pathExtension.lowercased()),
               let sz = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64),
               sz > 0 && sz <= 12 * 1024 * 1024 {
                return .success(url)
            }
            avAsset = AVURLAsset(url: url)
        } else {
            guard PhotoLibrary.hasPhotoLibraryAccess else { return .failure(Self.noPhotosAccess) }
            guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [itemID], options: nil).firstObject else {
                return .failure(MediaServeError(code: "file_missing", message: "视频已不在系统相册中", volume: nil))
            }
            if a.mediaType == .image {
                guard LivePhoto.isLive(a) else {
                    return .failure(MediaServeError(code: "file_missing", message: "这张照片没有实况视频", volume: nil))
                }
                let paired = cached.appendingPathExtension("\(UUID().uuidString.prefix(6)).live.mov")
                defer { try? FileManager.default.removeItem(at: paired) }
                do {
                    try FileManager.default.createDirectory(at: Self.videoProxyDir, withIntermediateDirectories: true)
                    try await LivePhoto.exportVideo(a, to: paired, limit: false)
                } catch {
                    return .failure(MediaServeError(code: "decode_failed", message: error.localizedDescription, volume: nil))
                }
                return await Self.exportProxy(AVURLAsset(url: paired), to: cached)
            }
            avAsset = await Clip.avAsset(a)
        }
        guard let avAsset else {
            return .failure(MediaServeError(code: "decode_failed", message: "无法读取视频", volume: nil))
        }
        return await Self.exportProxy(avAsset, to: cached)
    }

    /// The video at 720p as a fast-start MP4, kept at `cached`.
    private static func exportProxy(_ avAsset: AVAsset, to cached: URL) async -> Result<URL, MediaServeError> {
        let tmp = cached.appendingPathExtension("\(UUID().uuidString.prefix(6)).tmp.mp4")
        try? FileManager.default.removeItem(at: tmp)
        guard let session = AVAssetExportSession(asset: avAsset, presetName: AVAssetExportPreset1280x720)
            ?? AVAssetExportSession(asset: avAsset, presetName: AVAssetExportPresetMediumQuality) else {
            return .failure(MediaServeError(code: "export_failed", message: "不支持此视频格式", volume: nil))
        }
        session.shouldOptimizeForNetworkUse = true
        do {
            try await session.export(to: tmp, as: .mp4)
            try? FileManager.default.removeItem(at: cached)
            try FileManager.default.moveItem(at: tmp, to: cached)
            return .success(cached)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            return .failure(MediaServeError(code: "export_failed", message: error.localizedDescription, volume: nil))
        }
    }

    func serveLocalOriginalFile(projectID: String, itemID: String) async -> Result<OriginalFileHandle, MediaServeError> {
        if PhotoFiles.isFile(itemID) {
            guard let url = PhotoFiles.shared.url(for: itemID) else {
                if let path = PhotoFiles.shared.meta(for: itemID)?.path, let vol = Self.volumeName(forPath: path),
                   !FileManager.default.fileExists(atPath: "/Volumes/\(vol)") {
                    return .failure(MediaServeError(code: "volume_unmounted", message: "存储卡「\(vol)」未插", volume: vol))
                }
                return .failure(MediaServeError(code: "file_missing", message: "原片文件找不到了", volume: nil))
            }
            let ctype = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            return .success(OriginalFileHandle(url: url, filename: url.lastPathComponent, contentType: ctype, isTemp: false))
        }
        // PHAsset original resource export (exact byte-for-byte original file, zero recompression!)
        guard PhotoLibrary.hasPhotoLibraryAccess else { return .failure(Self.noPhotosAccess) }
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [itemID], options: nil).firstObject else {
            return .failure(MediaServeError(code: "file_missing", message: "原片已不在系统相册中", volume: nil))
        }
        let resources = PHAssetResource.assetResources(for: asset)
        let preferred: PHAssetResource? = asset.mediaType == .video
            ? (resources.first { $0.type == .fullSizeVideo } ?? resources.first { $0.type == .video } ?? resources.first)
            : (resources.first { $0.type == .fullSizePhoto } ?? resources.first { $0.type == .photo } ?? resources.first)
        guard let res = preferred else {
            return .failure(MediaServeError(code: "file_missing", message: "读取不到原片资源", volume: nil))
        }
        let fname = res.originalFilename.isEmpty ? (asset.mediaType == .video ? "original.mov" : "original.jpg") : res.originalFilename
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pf-orig-src-\(UUID().uuidString)-\(fname)")
        try? FileManager.default.removeItem(at: tmp)
        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = true
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                PHAssetResourceManager.default().writeData(for: res, toFile: tmp, options: opts) { err in
                    if let err { cont.resume(throwing: err) } else { cont.resume() }
                }
            }
            let ext = (fname as NSString).pathExtension
            let ctype = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
            return .success(OriginalFileHandle(url: tmp, filename: fname, contentType: ctype, isTemp: true))
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            return .failure(MediaServeError(code: "export_failed", message: error.localizedDescription, volume: nil))
        }
    }

    // MARK: - Applying Remote Mutations Authoritatively on Origin

    private func handleMutatePull(_ req: SpaceClient.PullRequest, client: SpaceClient) async {
        guard let pidStr = req.payload["projectId"] as? String,
              let patchObj = req.payload["patch"],
              let patchData = try? JSONSerialization.data(withJSONObject: patchObj),
              let patch = try? JSONDecoder().decode(ProjectPatch.self, from: patchData) else {
            try? await client.pullReply(requestID: req.id, json: ["ok": false, "error": "无效的修改内容"])
            return
        }
        let result = await applyRemoteMutation(projectID: pidStr, patch: patch)
        try? await client.pullReply(requestID: req.id, json: result)
    }

    func applyRemoteMutation(projectID pidStr: String, patch: ProjectPatch) async -> [String: Any] {
        guard let store, let pid = UUID(uuidString: pidStr),
              store.projects.contains(where: { $0.id == pid }) else {
            return ["ok": false, "error": "源设备上已找不到这个项目"]
        }
        syncDebounceTasks[pid]?.cancel()
        syncDebounceTasks.removeValue(forKey: pid)
        let updated = store.applyIncomingMutation(pid) { p in
            if let snap = patch.projectSnapshot {
                p.name = snap.name
                // Preserve local PItem.remote == nil while taking edits, flags, ratings, order, removals.
                let localByID = Dictionary(uniqueKeysWithValues: p.items.map { ($0.id, $0) })
                var mergedItems: [PItem] = []
                mergedItems.reserveCapacity(snap.items.count)
                for var it in snap.items {
                    if let orig = localByID[it.id] {
                        it.remote = orig.remote
                        mergedItems.append(it)
                    }
                }
                // Only update items if snapshot has matching subset (never wipe all items accidentally).
                if !mergedItems.isEmpty || snap.items.isEmpty {
                    p.items = mergedItems
                }
                p.collections = snap.collections
                p.suggestions = snap.suggestions
                p.drafts = snap.drafts
                return
            }
            switch patch.op {
            case "rename":
                if let n = patch.name, !n.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { p.name = n }
            case "flag":
                let ids = Set(patch.ids ?? [])
                for i in p.items.indices where ids.contains(p.items[i].id) {
                    p.items[i].flag = patch.flag == true ? true : nil
                }
            case "stars":
                let ids = Set(patch.ids ?? [])
                let v = min(max(patch.stars ?? 0, 0), 5)
                for i in p.items.indices where ids.contains(p.items[i].id) {
                    p.items[i].rating = v == 0 ? nil : v
                }
            case "edit_item":
                if let id = patch.itemID, let i = p.items.firstIndex(where: { $0.id == id }) {
                    if let g = patch.geo { p.items[i].geo = g }
                    if let a = patch.adjust { p.items[i].adjust = a }
                }
            case "upsert_collection":
                if let c = patch.collection {
                    if let i = p.collections.firstIndex(where: { $0.id == c.id }) { p.collections[i] = c } else { p.collections.append(c) }
                }
            case "delete_collection":
                if let cid = patch.collectionID {
                    p.collections.removeAll { $0.id == cid }
                    p.drafts.removeAll { $0.cid == cid }
                }
            case "upsert_draft":
                if let d = patch.draft {
                    if let i = p.drafts.firstIndex(where: { $0.id == d.id }) { p.drafts[i] = d } else { p.drafts.append(d) }
                }
            case "delete_draft":
                if let did = patch.draftID {
                    p.drafts.removeAll { $0.id == did }
                }
            default:
                break
            }
        }
        guard updated != nil else { return ["ok": false, "error": "项目更新失败"] }
        if let rev = await syncLocalProject(pid, bumpRevision: true, uploadThumbsAsync: true) {
            return ["ok": true, "revision": rev]
        }
        return ["ok": true, "revision": revisions[pid] ?? 1]
    }

    nonisolated static let noPhotosAccess = MediaServeError(code: "photos_denied", message: "源设备未授予 OneFlow 照片访问权限", volume: nil)

    // MARK: - Local Image/Video Encoding Helpers

    nonisolated private static func encodeLocalThumbnail(item: PItem, maxPixel: Int, quality: CGFloat) async -> Data? {
        if PhotoFiles.isFile(item.id) {
            guard let url = PhotoFiles.shared.url(for: item.id) else { return nil }
            if item.isVideo || PhotoFiles.isVideoFile(url) {
                return encodeVideoPoster(url: url, maxPixel: maxPixel, quality: quality)
            }
            guard let cg = FileThumbDecoder.decodeThumb(url: url, maxPixel: maxPixel) else { return nil }
            return jpegData(cg, quality: quality)
        }
        guard PhotoLibrary.hasPhotoLibraryAccess,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [item.id], options: nil).firstObject,
              let img = await phImage(asset: asset, maxPixel: maxPixel),
              let cg = img.cgImage else { return nil }
        return jpegData(cg, quality: quality)
    }

    /// The picture as it stands, its orientation drawn in (Photos may hand one over turned by its `imageOrientation`).
    nonisolated private static func upright(_ img: UIImage) -> CGImage? {
        guard img.imageOrientation != .up else { return img.cgImage }
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        let size = CGSize(width: img.size.width * img.scale, height: img.size.height * img.scale)
        return UIGraphicsImageRenderer(size: size, format: fmt).image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }.cgImage
    }

    nonisolated private static func phImage(asset: PHAsset, maxPixel: Int, exact: Bool = false) async -> UIImage? {
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = exact ? .exact : .fast
        opts.isNetworkAccessAllowed = true
        let sz = CGSize(width: maxPixel, height: maxPixel)
        return await withCheckedContinuation { cont in
            var resumed = false
            PHImageManager.default().requestImage(for: asset, targetSize: sz, contentMode: .aspectFit, options: opts) { im, info in
                if resumed { return }
                let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                if !degraded || im == nil {
                    resumed = true
                    cont.resume(returning: im)
                }
            }
        }
    }

    nonisolated private static func encodeVideoPoster(url: URL, maxPixel: Int, quality: CGFloat) -> Data? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        guard let cg = try? gen.copyCGImage(at: CMTime(seconds: 0.1, preferredTimescale: 600), actualTime: nil) else { return nil }
        return jpegData(cg, quality: quality)
    }

    nonisolated static func jpegData(_ cg: CGImage, quality: CGFloat) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    // MARK: - Revision Persistence

    private func loadRevisions() {
        guard let data = try? Data(contentsOf: Self.revisionsFile),
              let map = try? JSONDecoder().decode([String: Int].self, from: data) else { return }
        for (k, v) in map {
            if let id = UUID(uuidString: k) { revisions[id] = v }
        }
    }

    private func saveRevisions() {
        var map: [String: Int] = [:]
        for (k, v) in revisions { map[k.uuidString] = v }
        if let data = try? JSONEncoder().encode(map) {
            try? FileManager.default.createDirectory(at: Self.revisionsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: Self.revisionsFile, options: .atomic)
        }
    }
}

/// Turns at reading and sending previews to other devices: `limit` at a time, the rest wait in the order they came.
@MainActor
private final class ServeTurns {
    private var free: Int
    private var line: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { free = limit }

    func take() async {
        if free > 0 {
            free -= 1
            return
        }
        await withCheckedContinuation { line.append($0) }
    }

    func give() {
        if line.isEmpty {
            free += 1
        } else {
            line.removeFirst().resume()
        }
    }
}
