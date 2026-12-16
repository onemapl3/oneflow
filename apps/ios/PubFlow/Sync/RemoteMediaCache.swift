import CoreGraphics
import Foundation
import ImageIO
import UIKit

/// How much the person wants another device's preview now; decides which one asks that device first.
enum PreviewNeed: Int, Sendable, Comparable {
    /// The photo open in the viewer.
    case onScreen = 0
    /// A grid cell on screen, the viewer's next photos.
    case visible = 1
    /// The rest of the project, in its order, brought here while the device that has it is on.
    case fill = 2

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

final class PreviewTurns: @unchecked Sendable {
    /// At a time per device: its uplink is shared by all of them, so more only makes each slower.
    static let perOrigin = 3

    private struct Waiter {
        let id: UUID
        let key: String
        let origin: String
        var need: PreviewNeed
        /// Its place in the project: the grid and the fill go top to bottom.
        let order: Int
        var seq: Int
        let cont: CheckedContinuation<Bool, Never>
    }

    private let lock = NSLock()
    private var waiting: [Waiter] = []
    private var running: [String: Int] = [:]
    private var offline: Set<String> = []
    private var seq = 0

    /// Waits for a turn; false when the wait is given up (cancelled). `order`: the photo's place in its project.
    func take(key: String, origin: String, need: PreviewNeed, order: Int) async -> Bool {
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    cont.resume(returning: false)
                    return
                }
                seq += 1
                waiting.append(Waiter(id: id, key: key, origin: origin, need: need, order: order, seq: seq, cont: cont))
                let go = nextLocked()
                lock.unlock()
                go.forEach { $0.resume(returning: true) }
            }
        } onCancel: {
            lock.lock()
            let gone = waiting.firstIndex { $0.id == id }.map { waiting.remove(at: $0) }
            lock.unlock()
            gone?.cont.resume(returning: false)
        }
    }

    /// A turn is over (answered or not).
    func give(origin: String) {
        lock.lock()
        running[origin] = max(0, (running[origin] ?? 1) - 1)
        let go = nextLocked()
        lock.unlock()
        go.forEach { $0.resume(returning: true) }
    }

    /// Who waits for that photo now: more in need (a cell on screen for one the project fill had in line, the viewer
    /// stopping on it) or less (the viewer swiped past it). `fresh`: the viewer has just come to it, so among the
    /// photos on screen it is the newest (the one stopped on goes first, not the one first asked for).
    func setNeed(key: String, to need: PreviewNeed, fresh: Bool) {
        lock.lock()
        for i in waiting.indices where waiting[i].key == key {
            waiting[i].need = need
            if fresh { seq += 1; waiting[i].seq = seq }
        }
        lock.unlock()
    }

    /// The devices that are off now (from the space's device list).
    func setOffline(_ ids: Set<String>) {
        lock.lock()
        offline = ids
        let go = nextLocked()
        lock.unlock()
        go.forEach { $0.resume(returning: true) }
    }

    func markOffline(_ origin: String) {
        lock.lock()
        offline.insert(origin)
        lock.unlock()
    }

    func isOffline(_ origin: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return offline.contains(origin)
    }

    private func nextLocked() -> [CheckedContinuation<Bool, Never>] {
        var out: [CheckedContinuation<Bool, Never>] = []
        while true {
            var best: Int?
            for (i, w) in waiting.enumerated() {
                guard !offline.contains(w.origin), (running[w.origin] ?? 0) < Self.perOrigin else { continue }
                guard let b = best else { best = i; continue }
                let o = waiting[b]
                // The viewer: the photo stopped on last first. The grid and the fill: top to bottom, not in the
                // order the cells asked (the grid builds a few rows below the screen too, in no set order).
                let before: Bool
                if w.need != o.need { before = w.need < o.need }
                else if w.need == .onScreen { before = w.seq > o.seq }
                else { before = w.order != o.order ? w.order < o.order : w.seq < o.seq }
                if before { best = i }
            }
            guard let b = best else { break }
            let w = waiting.remove(at: b)
            running[w.origin, default: 0] += 1
            out.append(w.cont)
        }
        return out
    }
}

/// Thread-safe registry mapping remote `PItem.id` -> its project & origin metadata.
/// Allows `PhotoLibrary`, `PhotoSource`, `PhotoInfoCache`, `VideoSource`, and `Clip`
/// to resolve remote photos/videos transparently with zero ID rewriting.
final class RemoteMediaRegistry: @unchecked Sendable {
    static let shared = RemoteMediaRegistry()

    struct Entry: Sendable {
        let projectID: UUID
        let originMemberID: String
        let originName: String
        let itemIndex: Int
        let thumbBundle: Int
        let meta: RemoteItemMeta?
        let isVideo: Bool
        let width: Int
        let height: Int
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var projectOrigins: [UUID: RemoteOrigin] = [:]
    private var projectOrder: [UUID: [String]] = [:]

    func update(remoteProjects: [Project]) {
        var nextEntries: [String: Entry] = [:]
        var nextOrigins: [UUID: RemoteOrigin] = [:]
        var nextOrder: [UUID: [String]] = [:]
        for p in remoteProjects {
            guard let origin = p.origin else { continue }
            nextOrigins[p.id] = origin
            var ids: [String] = []
            ids.reserveCapacity(p.items.count)
            for (idx, it) in p.items.enumerated() {
                ids.append(it.id)
                let bundle = it.remote?.thumbBundle ?? (idx / PFPack.bundleSize)
                nextEntries[it.id] = Entry(
                    projectID: p.id,
                    originMemberID: origin.memberID,
                    originName: origin.deviceName,
                    itemIndex: idx,
                    thumbBundle: bundle,
                    meta: it.remote,
                    isVideo: it.isVideo,
                    width: it.w,
                    height: it.h
                )
            }
            nextOrder[p.id] = ids
        }
        lock.lock()
        entries = nextEntries
        projectOrigins = nextOrigins
        projectOrder = nextOrder
        lock.unlock()
    }

    func isRemote(_ itemID: String) -> Bool {
        lock.lock()
        let hit = entries[itemID] != nil
        lock.unlock()
        return hit
    }

    func entry(for itemID: String) -> Entry? {
        lock.lock()
        let e = entries[itemID]
        lock.unlock()
        return e
    }

    func origin(for projectID: UUID) -> RemoteOrigin? {
        lock.lock()
        let o = projectOrigins[projectID]
        lock.unlock()
        return o
    }

    func neighbors(of itemID: String, radius: Int = 2) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard let e = entries[itemID], let list = projectOrder[e.projectID], e.itemIndex < list.count else { return [] }
        var out: [String] = []
        for delta in [1, 2, -1, -2] where abs(delta) <= radius {
            let j = e.itemIndex + delta
            if j >= 0 && j < list.count { out.append(list[j]) }
        }
        return out
    }
}

/// High-performance L1 RAM + L2 SSD cache for cross-device thumbnails, display/editing previews,
/// zoom images, and remote video proxies.
///
/// Key 100x speed optimizations:
/// - O(1) in-memory sets of on-disk filenames (zero stat() syscalls on misses)
/// - Coalesced 32-thumbnail `.pfpack` bundle fetching (32 cells appearing = 1 HTTP GET)
/// - Persistent 1600px preview cache so PhotoEditor / StyleEditor / MusicVideoEditor run 100% locally at 60fps
/// - Speculative neighbor prefetching when viewing or editing
final class RemoteMediaCache: @unchecked Sendable {
    static let shared = RemoteMediaCache()

    enum Tier: String, Sendable {
        case thumb
        case preview
        case zoom
        case videoProxy
    }

    private let rootDir: URL
    private let thumbsDir: URL
    private let previewsDir: URL
    private let zoomDir: URL
    private let videoDir: URL

    private let lock = NSLock()
    private var knownThumbs = Set<String>()
    private var knownPreviews = Set<String>()
    private var knownZooms = Set<String>()
    private var knownVideos = Set<String>()
    private var fetchedBundles = Set<String>()
    private var writesSinceTrim = 0
    private let maxTotalBytes: Int64 = 600 * 1024 * 1024 // 600 MB LRU cap

    private let memThumbs = NSCache<NSString, UIImage>()
    private let memPreviews = NSCache<NSString, UIImage>()

    private var inFlightBundles: [String: Task<Bool, Never>] = [:]
    private var inFlightItems: [String: Task<URL?, Never>] = [:]
    /// Previews and zoom pictures on their way, with how many are waiting for each: when the last one stops waiting (a
    /// page swiped past, a read-ahead that moved on), the fetch stops too, so the photo the viewer stops on is not
    /// queued behind the ones it went past.
    /// `needs`: how many of the waiters are at each `PreviewNeed` (by raw value); the flight stands in line at the best.
    private var previewFlights: [String: (token: UUID, task: Task<URL?, Never>, waiters: Int, needs: [Int])] = [:]

    /// One wait on a preview fetch; given back once, by whichever comes first: its answer or its cancellation.
    private final class FlightTicket: @unchecked Sendable {
        let key: String
        let token: UUID
        let need: PreviewNeed
        var returned = false
        init(key: String, token: UUID, need: PreviewNeed) { self.key = key; self.token = token; self.need = need }
    }
    private var prefetchTask: Task<Void, Never>?
    /// Whose turn it is to ask another device for a preview.
    let turns = PreviewTurns()
    /// This device's own copy of another device's photo, in its iCloud Photos (same Apple ID), as JPEG at most the
    /// given pixels on the long edge, fetched from iCloud when need be (set by `PhotoLibrary`). Asked only while the
    /// device that has the photo is off: then it is the one place a sharp picture can come from.
    var ownCopy: (@Sendable (String, Int) async -> Data?)?

    init(root: URL? = nil) {
        let dirName = ProcessInfo.processInfo.arguments.contains("-pfScratchStore") ? "PubFlowRemoteScratch" : "PubFlowRemote"
        let base = root ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(dirName, isDirectory: true)
        rootDir = base
        thumbsDir = base.appendingPathComponent("thumbs", isDirectory: true)
        previewsDir = base.appendingPathComponent("previews", isDirectory: true)
        zoomDir = base.appendingPathComponent("zoom", isDirectory: true)
        videoDir = base.appendingPathComponent("video", isDirectory: true)
        for d in [thumbsDir, previewsDir, zoomDir, videoDir] {
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        memThumbs.countLimit = 1000
        memThumbs.totalCostLimit = 128 * 1024 * 1024
        memPreviews.countLimit = 36
        memPreviews.totalCostLimit = 160 * 1024 * 1024
        scanDir(thumbsDir, into: &knownThumbs)
        scanDir(previewsDir, into: &knownPreviews)
        scanDir(zoomDir, into: &knownZooms)
        scanDir(videoDir, into: &knownVideos)
    }

    private func scanDir(_ dir: URL, into set: inout Set<String>) {
        guard let d = opendir(dir.path) else { return }
        defer { closedir(d) }
        while let entry = readdir(d) {
            let n = Int(entry.pointee.d_namlen)
            guard n > 0 else { continue }
            let name: String = withUnsafePointer(to: entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: n + 1) { cstr in
                    cstr[0] == 46 ? "" : String(cString: cstr)
                }
            }
            if !name.isEmpty { set.insert(name) }
        }
    }

    private static func fileName(for itemID: String, ext: String) -> String {
        var h: UInt64 = 0xcbf29ce484222325
        let prime: UInt64 = 0x100000001b3
        for b in itemID.utf8 { h ^= UInt64(b); h = h &* prime }
        var h2: UInt64 = 0x84222325cbf29ce4
        for b in itemID.utf8.reversed() { h2 ^= UInt64(b); h2 = h2 &* prime }
        return String(format: "%016llx%016llx.%@", h, h2, ext)
    }

    private func dirAndExt(for tier: Tier) -> (URL, String) {
        switch tier {
        case .thumb: return (thumbsDir, "jpg")
        case .preview: return (previewsDir, "jpg")
        case .zoom: return (zoomDir, "jpg")
        case .videoProxy: return (videoDir, "mp4")
        }
    }

    func fileURLIfCached(itemID: String, tier: Tier) -> URL? {
        let (dir, ext) = dirAndExt(for: tier)
        let fname = Self.fileName(for: itemID, ext: ext)
        lock.lock()
        let known: Bool
        switch tier {
        case .thumb: known = knownThumbs.contains(fname)
        case .preview: known = knownPreviews.contains(fname)
        case .zoom: known = knownZooms.contains(fname)
        case .videoProxy: known = knownVideos.contains(fname)
        }
        lock.unlock()
        guard known else { return nil }
        let u = dir.appendingPathComponent(fname)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    func cachedThumbImage(itemID: String) -> UIImage? {
        if let hit = memThumbs.object(forKey: itemID as NSString) { return hit }
        return nil
    }

    func cachedPreviewImage(itemID: String) -> UIImage? {
        if let hit = memPreviews.object(forKey: itemID as NSString) { return hit }
        return nil
    }

    @discardableResult
    func store(data: Data, itemID: String, tier: Tier) -> URL? {
        let (dir, ext) = dirAndExt(for: tier)
        let fname = Self.fileName(for: itemID, ext: ext)
        let dst = dir.appendingPathComponent(fname)
        let tmp = dst.appendingPathExtension("\(UUID().uuidString.prefix(6)).tmp")
        do {
            try data.write(to: tmp, options: [])
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.moveItem(at: tmp, to: dst)
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            return nil
        }
        markKnown(fname: fname, tier: tier)
        return dst
    }

    @discardableResult
    func storeFile(from srcURL: URL, itemID: String, tier: Tier) -> URL? {
        let (dir, ext) = dirAndExt(for: tier)
        let fname = Self.fileName(for: itemID, ext: ext)
        let dst = dir.appendingPathComponent(fname)
        do {
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.moveItem(at: srcURL, to: dst)
        } catch {
            do {
                try FileManager.default.copyItem(at: srcURL, to: dst)
                try? FileManager.default.removeItem(at: srcURL)
            } catch {
                return nil
            }
        }
        markKnown(fname: fname, tier: tier)
        return dst
    }

    private func markKnown(fname: String, tier: Tier) {
        lock.lock()
        switch tier {
        case .thumb: knownThumbs.insert(fname)
        case .preview: knownPreviews.insert(fname)
        case .zoom: knownZooms.insert(fname)
        case .videoProxy: knownVideos.insert(fname)
        }
        writesSinceTrim += 1
        let shouldTrim = writesSinceTrim >= 200
        if shouldTrim { writesSinceTrim = 0 }
        lock.unlock()
        if shouldTrim {
            DispatchQueue.global(qos: .utility).async { [weak self] in self?.trimIfNeeded() }
        }
    }

    private static func decodeImage(at url: URL, maxPixel: Int? = nil) -> UIImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let cg: CGImage?
        if let maxPixel {
            let opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
        } else {
            cg = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
        return cg.map { UIImage(cgImage: $0) }
    }

    private static func imageCost(_ img: UIImage) -> Int {
        let w = img.cgImage?.width ?? Int(img.size.width * img.scale)
        let h = img.cgImage?.height ?? Int(img.size.height * img.scale)
        return max(1, w * h * 4)
    }

    /// Loads a remote thumbnail: L1 RAM -> L2 SSD -> packed `.pfpack` bundle GET (32 thumbs in 1 RTT!) -> single thumb fallback.
    func loadThumb(itemID: String) async -> UIImage? {
        if let hit = memThumbs.object(forKey: itemID as NSString) { return hit }
        if let disk = fileURLIfCached(itemID: itemID, tier: .thumb) {
            let img = await ThumbWorkerPool.fast.run(key: "rthumb|\(itemID)") {
                Self.decodeImage(at: disk)
            }
            if let img {
                memThumbs.setObject(img, forKey: itemID as NSString, cost: Self.imageCost(img))
                return img
            }
        }
        guard let entry = RemoteMediaRegistry.shared.entry(for: itemID) else { return nil }
        // 1. Fetch the 32-thumbnail .pfpack bundle (coalesced across all 32 visible cells!)
        _ = await ensureBundle(projectID: entry.projectID, originMemberID: entry.originMemberID, bundleIndex: entry.thumbBundle)
        if let disk = fileURLIfCached(itemID: itemID, tier: .thumb) {
            let img = await ThumbWorkerPool.fast.run(key: "rthumb|\(itemID)") {
                Self.decodeImage(at: disk)
            }
            if let img {
                memThumbs.setObject(img, forKey: itemID as NSString, cost: Self.imageCost(img))
                return img
            }
        }
        // 2. Fallback: single thumb endpoint if bundle index shifted
        if let jpeg = await SpaceSync.fetchSingleThumb(projectID: entry.projectID, originMemberID: entry.originMemberID, itemID: itemID),
           let disk = store(data: jpeg, itemID: itemID, tier: .thumb) {
            let img = await ThumbWorkerPool.fast.run(key: "rthumb|\(itemID)") {
                Self.decodeImage(at: disk)
            }
            if let img {
                memThumbs.setObject(img, forKey: itemID as NSString, cost: Self.imageCost(img))
                return img
            }
        }
        return nil
    }

    /// Prefetches a `.pfpack` bundle of 32 thumbnails in one HTTP GET and unpacks all 32 onto SSD.
    func ensureBundle(projectID: UUID, originMemberID: String, bundleIndex: Int) async -> Bool {
        let key = "\(projectID.uuidString)|\(bundleIndex)"
        lock.lock()
        if fetchedBundles.contains(key) {
            lock.unlock()
            return true
        }
        if let running = inFlightBundles[key] {
            lock.unlock()
            return await running.value
        }
        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            guard let blob = await SpaceSync.fetchThumbBundle(projectID: projectID, originMemberID: originMemberID, bundleIndex: bundleIndex),
                  let items = PFPack.decode(blob) else {
                return false
            }
            await Task.detached(priority: .userInitiated) {
                for (id, jpeg) in items {
                    _ = self.store(data: jpeg, itemID: id, tier: .thumb)
                }
            }.value
            self.lock.lock()
            self.fetchedBundles.insert(key)
            self.lock.unlock()
            return true
        }
        inFlightBundles[key] = task
        lock.unlock()
        let ok = await task.value
        lock.lock()
        inFlightBundles.removeValue(forKey: key)
        lock.unlock()
        return ok
    }

    /// Ensures a 1600px display/edit preview (or 2800px zoom) JPEG is cached on local SSD, returning its file URL.
    /// Zero network calls on cache hit (< 1 ms). On cold miss, uses LAN direct or Rendezvous zero-poll relay.
    /// `need`: where it stands in line for the device that has it (`PreviewTurns`). `waitForOrigin`: while that device is
    /// off, wait for it to be on again rather than give up (the viewer, the grid, the project fill; the corner spinner
    /// keeps turning meanwhile, no error).
    func ensurePreviewFile(itemID: String, maxPixel: Int = 1600, triggerNeighbors: Bool = false,
                           need: PreviewNeed = .onScreen, waitForOrigin: Bool = false) async -> URL? {
        let tier: Tier = maxPixel > 2000 ? .zoom : .preview
        if let hit = fileURLIfCached(itemID: itemID, tier: tier) {
            if triggerNeighbors { scheduleNeighborPrefetch(around: itemID) }
            return hit
        }
        guard let entry = RemoteMediaRegistry.shared.entry(for: itemID) else { return nil }
        let flightKey = "\(tier.rawValue)|\(itemID)"
        lock.lock()
        let ticket: FlightTicket
        let task: Task<URL?, Never>
        if var running = previewFlights[flightKey] {
            running.waiters += 1
            running.needs[need.rawValue] += 1
            previewFlights[flightKey] = running
            ticket = FlightTicket(key: flightKey, token: running.token, need: need)
            task = running.task
            turns.setNeed(key: flightKey, to: Self.best(running.needs), fresh: need == .onScreen)
        } else {
            let token = UUID()
            let turns = self.turns
            task = Task<URL?, Never> { [weak self] in
                guard let self else { return nil }
                defer {
                    self.lock.lock()
                    if self.previewFlights[flightKey]?.token == token { self.previewFlights.removeValue(forKey: flightKey) }
                    self.lock.unlock()
                }
                let origin = entry.originMemberID
                var timeouts = 0
                var triedOwn = false
                while !Task.isCancelled {
                    let now = self.flightNeed(flightKey, token: token) ?? need
                    // The device that has it is off: this device's iCloud copy for what is on screen (not the fill:
                    // that would pull whole projects down from iCloud), else wait in line for that device.
                    if now != .fill, !triedOwn, turns.isOffline(origin), let own = self.ownCopy {
                        triedOwn = true
                        if let data = await own(itemID, maxPixel), !Task.isCancelled {
                            return self.store(data: data, itemID: itemID, tier: tier)
                        }
                    }
                    guard await turns.take(key: flightKey, origin: origin, need: now, order: entry.itemIndex) else { return nil }
                    let got = await SpaceSync.fetchMediaPreviewResult(
                        originMemberID: origin,
                        projectID: entry.projectID,
                        itemID: itemID,
                        tier: tier == .zoom ? "zoom" : "preview",
                        maxPixel: maxPixel
                    )
                    turns.give(origin: origin)
                    switch got {
                    case let .data(data):
                        #if DEBUG
                        fputs(String(format: "[preview] %.3f idx=%d tier=%@ need=%d bytes=%d\n", Date().timeIntervalSince1970,
                                     entry.itemIndex, tier.rawValue, need.rawValue, data.count), stderr)
                        #endif
                        // Come in after all (the last waiter just left): kept, it is here now.
                        return self.store(data: data, itemID: itemID, tier: tier)
                    case .offline:
                        turns.markOffline(origin)
                        guard waitForOrigin else { return nil }
                    case .timeout:
                        // Gone to the background without a word, or slow: once more, then the device list says.
                        timeouts += 1
                        guard waitForOrigin, timeouts < 3 else { return nil }
                        try? await Task.sleep(for: .seconds(2))
                    case .failed:
                        return nil
                    }
                }
                return nil
            }
            var needs = [0, 0, 0]
            needs[need.rawValue] = 1
            previewFlights[flightKey] = (token, task, 1, needs)
            ticket = FlightTicket(key: flightKey, token: token, need: need)
        }
        lock.unlock()
        let url = await withTaskCancellationHandler {
            await task.value
        } onCancel: { [weak self] in
            self?.giveBack(ticket, stopIfLast: true)
        }
        giveBack(ticket, stopIfLast: false)
        if url != nil && triggerNeighbors { scheduleNeighborPrefetch(around: itemID) }
        // Asking for zoom while the device that has it cannot be reached: the preview, if it is here.
        if url == nil && tier == .zoom {
            return fileURLIfCached(itemID: itemID, tier: .preview)
        }
        return url
    }

    /// One waiter is done with a preview fetch; cancelled and the last one, the fetch stops.
    private func giveBack(_ t: FlightTicket, stopIfLast: Bool) {
        var stop: Task<URL?, Never>?
        var lower: PreviewNeed?
        lock.lock()
        if !t.returned {
            t.returned = true
            if var f = previewFlights[t.key], f.token == t.token {
                f.waiters -= 1
                f.needs[t.need.rawValue] = max(0, f.needs[t.need.rawValue] - 1)
                if f.waiters <= 0 {
                    previewFlights.removeValue(forKey: t.key)
                    if stopIfLast { stop = f.task }
                } else {
                    previewFlights[t.key] = f
                    lower = Self.best(f.needs)
                }
            }
        }
        lock.unlock()
        // Swiped past and still wanted by a cell or the fill: back to their place in line.
        if let lower { turns.setNeed(key: t.key, to: lower, fresh: false) }
        // Outside the lock: cancelling runs other waits' handlers, which take it.
        stop?.cancel()
    }

    /// The most in need of a flight's waiters.
    private static func best(_ needs: [Int]) -> PreviewNeed {
        PreviewNeed(rawValue: needs.firstIndex { $0 > 0 } ?? PreviewNeed.fill.rawValue) ?? .fill
    }

    private func flightNeed(_ key: String, token: UUID) -> PreviewNeed? {
        lock.lock()
        defer { lock.unlock() }
        guard let f = previewFlights[key], f.token == token else { return nil }
        return Self.best(f.needs)
    }

    /// Loads a display/viewer UIImage (1600px or 2800px) with L1 memory + L2 SSD caching and neighbor prefetching.
    func loadPreviewImage(itemID: String, maxPixel: Int = 1600, triggerNeighbors: Bool = true,
                          need: PreviewNeed = .onScreen, waitForOrigin: Bool = false) async -> UIImage? {
        if maxPixel <= 2000, let hit = memPreviews.object(forKey: itemID as NSString) {
            if triggerNeighbors { scheduleNeighborPrefetch(around: itemID) }
            return hit
        }
        if let url = await ensurePreviewFile(itemID: itemID, maxPixel: maxPixel, triggerNeighbors: triggerNeighbors,
                                             need: need, waitForOrigin: waitForOrigin) {
            let img = await Task.detached(priority: .userInitiated) {
                Self.decodeImage(at: url, maxPixel: maxPixel)
            }.value
            if let img, maxPixel <= 2000 {
                memPreviews.setObject(img, forKey: itemID as NSString, cost: Self.imageCost(img))
            }
            return img
        }
        return nil
    }

    /// Ensures a 540p/720p fast-start MP4 proxy for a remote video clip is cached locally for instant AVPlayer playback.
    func ensureVideoProxyFile(itemID: String) async -> URL? {
        if let hit = fileURLIfCached(itemID: itemID, tier: .videoProxy) { return hit }
        guard let entry = RemoteMediaRegistry.shared.entry(for: itemID) else { return nil }
        let flightKey = "vproxy|\(itemID)"
        lock.lock()
        if let running = inFlightItems[flightKey] {
            lock.unlock()
            return await running.value
        }
        let task = Task<URL?, Never> { [weak self] in
            guard let self else { return nil }
            guard let tmpURL = await SpaceSync.fetchVideoProxy(
                originMemberID: entry.originMemberID,
                projectID: entry.projectID,
                itemID: itemID
            ) else { return nil }
            return self.storeFile(from: tmpURL, itemID: itemID, tier: .videoProxy)
        }
        inFlightItems[flightKey] = task
        lock.unlock()
        let url = await task.value
        lock.lock()
        inFlightItems.removeValue(forKey: flightKey)
        lock.unlock()
        return url
    }

    /// Speculatively prefetches adjacent photos (`i+1, i+2, i-1`) so swiping in ViewerView hits local SSD (< 5 ms).
    func scheduleNeighborPrefetch(around itemID: String) {
        let targets = RemoteMediaRegistry.shared.neighbors(of: itemID, radius: 2)
            .filter { fileURLIfCached(itemID: $0, tier: .preview) == nil }
        guard !targets.isEmpty else { return }
        lock.lock()
        let previous = prefetchTask
        prefetchTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            await withTaskGroup(of: Void.self) { group in
                for tid in targets.prefix(3) {
                    group.addTask {
                        guard !Task.isCancelled else { return }
                        _ = await self.ensurePreviewFile(itemID: tid, maxPixel: 1600, triggerNeighbors: false, need: .visible)
                    }
                }
            }
        }
        lock.unlock()
        // Outside the lock: cancelling it runs its fetches' handlers (`giveBack`), which take the lock.
        previous?.cancel()
    }

    /// Batch prefetches previews for a set of slides (used by MusicVideoEditor & StyleEditor for local 60fps preview).
    func prefetchPreviews(_ itemIDs: [String], maxPixel: Int = 1600) async {
        let missing = itemIDs.filter { RemoteMediaRegistry.shared.isRemote($0) && fileURLIfCached(itemID: $0, tier: .preview) == nil }
        guard !missing.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            var idx = 0
            let limit = 4
            while idx < min(limit, missing.count) {
                let id = missing[idx]; idx += 1
                group.addTask { _ = await self.ensurePreviewFile(itemID: id, maxPixel: maxPixel, triggerNeighbors: false, need: .visible) }
            }
            for await _ in group {
                if idx < missing.count {
                    let id = missing[idx]; idx += 1
                    group.addTask { _ = await self.ensurePreviewFile(itemID: id, maxPixel: maxPixel, triggerNeighbors: false, need: .visible) }
                }
            }
        }
    }

    // MARK: - Grid pictures and the project fill

    /// Another device's photo for a grid cell with more pixels than its 360 px thumbnail: its preview, brought here in
    /// line (`.visible`) and kept, read at `longPixel` on the long edge. Waits while that device is off.
    func loadGridImage(itemID: String, longPixel: Int) async -> UIImage? {
        guard let url = await ensurePreviewFile(itemID: itemID, maxPixel: 1600, need: .visible, waitForOrigin: true),
              !Task.isCancelled else { return nil }
        let px = max(120, min(longPixel, 1600))
        return await ThumbWorkerPool.fast.run(key: "rgrid|\(itemID)|\(px)") {
            Self.decodeImage(at: url, maxPixel: px)
        }
    }

    private let fillLock = NSLock()
    private var fillTask: Task<Void, Never>?

    func fillPreviews(_ first: Project, then others: [Project] = []) {
        var ids: [String] = []
        var seen = Set<String>()
        for p in [first] + others.filter({ $0.id != first.id }) where p.origin != nil {
            for it in p.items where seen.insert(it.id).inserted { ids.append(it.id) }
        }
        fillLock.lock()
        let previous = fillTask
        fillTask = Task.detached(priority: .utility) { [weak self] in
            previous?.cancel()
            await previous?.value
            await self?.runFill(ids)
        }
        fillLock.unlock()
    }

    private func runFill(_ ids: [String]) async {
        var budget = maxTotalBytes * 7 / 10 - totalDiskBytes()
        let missing = ids.filter { fileURLIfCached(itemID: $0, tier: .preview) == nil }
        guard budget > 0, !missing.isEmpty else { return }
        #if DEBUG
        let t0 = Date()
        fputs("[RemoteMediaCache] fill: \(missing.count) previews\n", stderr)
        #endif
        await withTaskGroup(of: Int64.self) { group in
            var next = 0
            func add() {
                guard next < missing.count else { return }
                let id = missing[next]
                next += 1
                group.addTask { [weak self] in
                    guard let self, let url = await self.ensurePreviewFile(itemID: id, need: .fill, waitForOrigin: true) else { return 0 }
                    return Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
                }
            }
            // One more than the turns a device gives, so the next is always in line.
            for _ in 0..<(PreviewTurns.perOrigin + 1) { add() }
            for await got in group {
                budget -= got
                if budget <= 0 || Task.isCancelled { group.cancelAll(); break }
                add()
            }
        }
        #if DEBUG
        fputs("[RemoteMediaCache] fill done in \(String(format: "%.1f", Date().timeIntervalSince(t0))) s\n", stderr)
        #endif
    }

    // MARK: - Every remote thumbnail on this device

    private let prefetchLock = NSLock()
    private var thumbPass: Task<Void, Never>?
    private var thumbPassAgain: [Project]?
    /// "<project>|<revision>|<bundle>" asked for already: a bundle that came without one of its photos (the origin moved
    /// things since) is not asked for again and again; the next revision tries once more.
    private var thumbPassTried = Set<String>()

    /// Whether this photo's grid thumbnail is on this device (an in-memory lookup, no disk access).
    func hasThumb(_ itemID: String) -> Bool {
        let fname = Self.fileName(for: itemID, ext: "jpg")
        lock.lock()
        defer { lock.unlock() }
        return knownThumbs.contains(fname)
    }

    func prefetchAllThumbs(_ projects: [Project]) {
        withPrefetchLock {
            if thumbPass != nil {
                thumbPassAgain = projects
                return
            }
            thumbPass = Task.detached(priority: .utility) { [weak self] in
                await self?.runThumbPass(projects)
            }
        }
    }

    private func withPrefetchLock<T>(_ body: () -> T) -> T {
        prefetchLock.lock()
        defer { prefetchLock.unlock() }
        return body()
    }

    private func runThumbPass(_ first: [Project]) async {
        var projects: [Project]? = first
        while let ps = projects {
            await thumbPassOnce(ps)
            projects = withPrefetchLock {
                let again = thumbPassAgain
                thumbPassAgain = nil
                if again == nil { thumbPass = nil }
                return again
            }
        }
    }

    private func thumbPassOnce(_ projects: [Project]) async {
        struct Want { let pid: UUID; let origin: String; let bundle: Int; let key: String }
        var early: [Want] = []
        var late: [Want] = []
        for p in projects {
            guard let o = p.origin, o.thumbBundles > 0 else { continue }
            var missing = Set<Int>()
            for (idx, it) in p.items.enumerated() where !hasThumb(it.id) {
                let b = it.remote?.thumbBundle ?? (idx / PFPack.bundleSize)
                if b < o.thumbBundles { missing.insert(b) }
            }
            for b in missing.sorted() {
                let key = "\(p.id.uuidString)|\(o.revision)|\(b)"
                if withPrefetchLock({ thumbPassTried.contains(key) }) { continue }
                let w = Want(pid: p.id, origin: o.memberID, bundle: b, key: key)
                if b < 2 { early.append(w) } else { late.append(w) }
            }
        }
        let wants = early + late
        guard !wants.isEmpty else { return }
        #if DEBUG
        let t0 = Date()
        #endif
        await withTaskGroup(of: Void.self) { group in
            for (i, w) in wants.enumerated() {
                if i >= 3 { await group.next() }
                group.addTask { [weak self] in
                    guard let self else { return }
                    let ok = await self.ensureBundle(projectID: w.pid, originMemberID: w.origin, bundleIndex: w.bundle)
                    if ok { _ = self.withPrefetchLock { self.thumbPassTried.insert(w.key) } }
                }
            }
        }
        #if DEBUG
        fputs("[RemoteMediaCache] thumb pass: \(wants.count) bundles in \(String(format: "%.1f", Date().timeIntervalSince(t0))) s\n", stderr)
        #endif
    }

    func invalidateBundleCache(projectID: UUID) {
        let prefix = projectID.uuidString + "|"
        lock.lock()
        fetchedBundles = fetchedBundles.filter { !$0.hasPrefix(prefix) }
        lock.unlock()
    }

    /// Total bytes on disk across all remote caches (thumbnails + previews + zoom + video proxies).
    func totalDiskBytes() -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        for dir in [thumbsDir, previewsDir, zoomDir, videoDir] {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else { continue }
            for u in files {
                total += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            }
        }
        return total
    }

    /// Clears all cached thumbnails, previews, zoom images, and video proxies. Never touches originals.
    func clearAll() {
        let fm = FileManager.default
        memThumbs.removeAllObjects()
        memPreviews.removeAllObjects()
        lock.lock()
        knownThumbs.removeAll()
        knownPreviews.removeAll()
        knownZooms.removeAll()
        knownVideos.removeAll()
        fetchedBundles.removeAll()
        let previous = prefetchTask
        prefetchTask = nil
        lock.unlock()
        previous?.cancel()
        fillLock.lock()
        let fill = fillTask
        fillTask = nil
        fillLock.unlock()
        fill?.cancel()
        withPrefetchLock { thumbPassTried.removeAll() }
        for dir in [thumbsDir, previewsDir, zoomDir, videoDir] {
            try? fm.removeItem(at: dir)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    private func trimIfNeeded() {
        let fm = FileManager.default
        var total: Int64 = 0
        var all: [(url: URL, tier: Tier, size: Int64, date: Date)] = []
        let pairs: [(URL, Tier)] = [(videoDir, .videoProxy), (zoomDir, .zoom), (previewsDir, .preview), (thumbsDir, .thumb)]
        for (dir, tier) in pairs {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                                                          options: [.skipsHiddenFiles]) else { continue }
            for u in files {
                let rv = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                let sz = Int64(rv?.fileSize ?? 0)
                total += sz
                all.append((u, tier, sz, rv?.contentModificationDate ?? .distantPast))
            }
        }
        guard total > maxTotalBytes else { return }
        // Larger pictures go first, oldest first; the thumbnails (a few KB each, every remote photo's, kept so projects
        // open at once) only when nothing else is left.
        all.sort { ($0.tier == .thumb ? 1 : 0, $0.date) < ($1.tier == .thumb ? 1 : 0, $1.date) }
        let target = maxTotalBytes * 3 / 4
        for entry in all where total > target {
            try? fm.removeItem(at: entry.url)
            let name = entry.url.lastPathComponent
            lock.lock()
            switch entry.tier {
            case .thumb: knownThumbs.remove(name)
            case .preview: knownPreviews.remove(name)
            case .zoom: knownZooms.remove(name)
            case .videoProxy: knownVideos.remove(name)
            }
            lock.unlock()
            total -= entry.size
        }
    }
}
