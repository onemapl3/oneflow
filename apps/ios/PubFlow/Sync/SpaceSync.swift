import CryptoKit
import Foundation
import Photos
import SwiftUI
import UIKit

/// Central coordinator for Cross-Device Projects ("Space"):
/// - Zero-config auto-enrollment using existing server publisher/device tokens (or 1-scan Space invite)
/// - Live device presence & online/offline/volume-unmounted state
/// - Delta project catalog sync (gzipped JSON + ETag/304) + automatic bundle-0 thumbnail prefetch
/// - Step-4 same-Wi-Fi LAN direct HTTPS routing with automatic fallback to self-hosted relay
/// - Original file download (4-way parallel Range + SHA-256 verify + immediate server DELETE -> Photos / folder)
/// - Coalesced optimistic remote mutations synced synchronously to the authoritative origin device
@MainActor
final class SpaceSync: ObservableObject {
    static let shared = SpaceSync()

    struct SavedIdentity: Codable, Equatable {
        var spaceID: String
        var spaceName: String
        var memberID: String
        var deviceKey: String
        var relayURL: URL
        var deviceName: String
        var deviceKind: String
        /// Signed in with Apple (the official relay): its 发布机 come to this device by themselves.
        var apple: Bool? = nil
    }

    struct DownloadOutcome: Sendable {
        var saved: Int = 0
        var failed: Int = 0
        var totalBytes: Int64 = 0
        var errorMessage: String?
        var savedFilenames: [String] = []
    }

    @Published private(set) var identity: SavedIdentity?
    @Published private(set) var devices: [SpaceDevice] = [] {
        // Previews waiting for a device that is off stay in line, and go when it is on again.
        didSet { RemoteMediaCache.shared.turns.setOffline(Set(devices.filter { !$0.online }.map(\.id))) }
    }
    @Published private(set) var publishers: [SpacePublisherInfo] = []
    @Published private(set) var serverReachable: Bool = true
    @Published private(set) var lastSync: Date?
    @Published private(set) var activeTransfer: ActiveTransferInfo?
    @Published private(set) var lastError: String?
    @Published private(set) var lanReachableOrigins: Set<String> = []
    @Published private(set) var pendingEdits: [PendingEdit] = []
    @Published private(set) var syncingPendingProjects: Set<UUID> = []
    @Published private(set) var unreachableOrigins: [String: UnreachableMark] = [:]
    /// Shared per-Space 256-bit LAN secret distributed by the self-hosted server over HTTPS.
    private(set) var lanKey: String?

    struct UnreachableMark: Equatable, Sendable {
        let markedAt: Date
        let baselineLastSeen: Date?
    }

    /// Active Space client pointing to the self-hosted relay.
    private(set) var serverClient: SpaceClient?
    private weak var store: Store?
    private var syncLoop: Task<Void, Never>?
    private var etags: [UUID: String] = [:]
    private var lanCache: [String: (endpoint: SpaceLANEndpoint, ok: Bool, checkedAt: Date)] = [:]
    private var mutationQueues: [UUID: Task<Void, Never>] = [:]
    private var pendingQueue = PendingEditQueue(fileURL: nil)
    private var flushingProjects: Set<UUID> = []
    private var needsReflush: Set<UUID> = []
    private var started = false
    private var enrolling = false
    private var takingPublishers = false

    private static let tokenAccount = "space.member.token"
    /// Which space and which member this device is (`SavedIdentity`), and the device key it signs in with: in the Keychain
    /// with the token, so the App deleted and put back finds its space again. Before that they were in the App's
    /// own files (space-member.json, UserDefaults), gone with the App; read once from there and moved.
    private static let identityAccount = "space.member.identity"
    private static let deviceKeyAccount = "space.deviceKey"

    private static var appSupportFolder: URL? {
        #if DEBUG
        if DemoSeed.enabled && !hasSpaceTestArgs { return nil }
        #endif
        var name = "PubFlow"
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-pfScratchStore") { name = "PubFlowScratch" }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(name, isDirectory: true)
    }

    private static var identityFile: URL? {
        appSupportFolder?.appendingPathComponent("space-member.json")
    }

    private static var pendingEditsFile: URL? {
        appSupportFolder?.appendingPathComponent("pending-edits.json")
    }

    #if DEBUG
    static var hasSpaceTestArgs: Bool {
        ProcessInfo.processInfo.arguments.contains("-pfSpaceRelay")
    }
    static func testArg(_ flag: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }
    static var disableLANForTesting: Bool {
        testArg("-pfSpaceDisableLAN") == "YES" || ProcessInfo.processInfo.arguments.contains("-pfSpaceDisableLAN")
    }
    #endif

    private init() {
        loadSavedIdentity()
        pendingQueue = PendingEditQueue(fileURL: Self.pendingEditsFile)
        pendingEdits = pendingQueue.entries
    }

    // MARK: - Lifecycle

    func start(store: Store) {
        self.store = store
        wireStoreCallbacks(store)
        // Re-apply any durable pending edits loaded from disk on top of cached remote projects.
        if !pendingQueue.isEmpty {
            for existing in store.remoteProjects where pendingQueue.totalCount(for: existing.id) > 0 {
                var patched = existing
                pendingQueue.apply(to: &patched)
                if patched != existing { store.upsertRemoteProject(patched) }
            }
        }
        // Seed PhotoInfoCache from any cached remote projects immediately at launch (< 1 ms).
        seedInfoCache(from: store.remoteProjects)
        guard !started else { return }
        started = true
        syncLoop = Task { [weak self] in
            guard let self else { return }
            await self.bootstrapAndSync()
            while !Task.isCancelled {
                var waitSec: Double = (!self.pendingQueue.isEmpty || !self.unreachableOrigins.isEmpty) ? 4 : 8
                #if targetEnvironment(macCatalyst)
                // The Mac keeps the other devices' project lists and thumbnails current with its window closed too (in
                // the menu bar, from login on), so a project opened later is already here: every 30 s while no window is
                // in front.
                if UIApplication.shared.applicationState != .active { waitSec = 30 }
                #endif
                try? await Task.sleep(for: .seconds(waitSec))
                if Task.isCancelled { break }
                #if targetEnvironment(macCatalyst)
                await self.refreshNow()
                #else
                if UIApplication.shared.applicationState == .active {
                    await self.refreshNow()
                }
                #endif
            }
        }
    }

    func wake() {
        Task { [weak self] in
            await self?.bootstrapAndSync()
        }
    }

    private func wireStoreCallbacks(_ store: Store) {
        store.canMutateRemote = { [weak self] project in
            self?.originStatus(for: project).canMutate ?? false
        }
        store.onRemoteProjectMutated = { [weak self] before, after in
            self?.enqueueRemoteMutation(before: before, after: after)
        }
        store.onSavedMarksChanged = { MarkSync.shared.soon() }
    }

    private func seedInfoCache(from projects: [Project]) {
        for p in projects {
            for it in p.items {
                if let exif = it.remote?.exif, PhotoInfoCache.shared.cached(it.id) == nil {
                    PhotoInfoCache.shared.store(exif.merged(with: it), for: it.id)
                }
            }
        }
    }

    // MARK: - Identity & Auto-Enrollment

    var isEnrolled: Bool { identity != nil && serverClient != nil }

    var selfDeviceName: String {
        #if DEBUG
        if let n = Self.testArg("-pfSpaceName"), !n.isEmpty { return n }
        #endif
        #if targetEnvironment(macCatalyst)
        if let n = Self.macComputerName() { return n }
        let host = ProcessInfo.processInfo.hostName.replacingOccurrences(of: ".local", with: "")
        return host.isEmpty ? "Mac" : host
        #else
        // Since iOS 16 this is the user's own name only with Apple's user-assigned-device-name entitlement, «iPhone» /
        // «iPad» otherwise.
        let n = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? PhoneInfo.standard.name : n
        #endif
    }

    #if targetEnvironment(macCatalyst)
    /// The Mac's 电脑名称. `SCDynamicStoreCopyComputerName` is marked unavailable to Catalyst though the framework is
    /// there, so it is looked up at run time; the system preferences file (world-readable) is the fallback.
    private static func macComputerName() -> String? {
        typealias CopyName = @convention(c) (UnsafeRawPointer?, UnsafeMutablePointer<UInt32>?) -> Unmanaged<CFString>?
        if let fn = copyComputerName {
            let f = unsafeBitCast(fn, to: CopyName.self)
            if let cf = f(nil, nil)?.takeRetainedValue() {
                let s = (cf as String).trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { return s }
            }
        }
        let prefs = URL(fileURLWithPath: "/Library/Preferences/SystemConfiguration/preferences.plist")
        if let d = NSDictionary(contentsOf: prefs),
           let system = (d["System"] as? NSDictionary)?["System"] as? NSDictionary,
           let s = (system["ComputerName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
            return s
        }
        return nil
    }

    private static let copyComputerName: UnsafeMutableRawPointer? = {
        guard let h = dlopen("/System/Library/Frameworks/SystemConfiguration.framework/SystemConfiguration", RTLD_LAZY) else { return nil }
        return dlsym(h, "SCDynamicStoreCopyComputerName")
    }()
    #endif

    var selfDeviceKind: String {
        #if DEBUG
        if let k = Self.testArg("-pfSpaceKind"), !k.isEmpty { return k }
        #endif
        #if targetEnvironment(macCatalyst)
        return Self.macKind
        #else
        return UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        #endif
    }

    #if targetEnvironment(macCatalyst)
    private static let macKind: String = {
        func classify(_ s: String) -> String? {
            let t = s.lowercased().replacingOccurrences(of: " ", with: "")
            if t.contains("macmini") { return "macmini" }
            if t.contains("macbook") { return "macbook" }
            if t.contains("imac") { return "imac" }
            return nil
        }
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var buf = [CChar](repeating: 0, count: max(size, 1))
        sysctlbyname("hw.model", &buf, &size, nil, 0)
        if let k = classify(String(cString: buf)) { return k }
        if let name = macProductName(), let k = classify(name) { return k }
        return "mac"
    }()

    /// IODeviceTree:/product «product-name», looked up at run time like the computer name (IOKit's registry calls are
    /// not offered to Catalyst by the headers).
    private static func macProductName() -> String? {
        typealias FromPath = @convention(c) (UInt32, UnsafePointer<CChar>) -> UInt32
        typealias CopyProperty = @convention(c) (UInt32, CFString, CFAllocator?, UInt32) -> Unmanaged<CFTypeRef>?
        typealias Release = @convention(c) (UInt32) -> Int32
        guard let h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
              let fp = dlsym(h, "IORegistryEntryFromPath"), let cp = dlsym(h, "IORegistryEntryCreateCFProperty"),
              let rl = dlsym(h, "IOObjectRelease") else { return nil }
        let entry = unsafeBitCast(fp, to: FromPath.self)(0, "IODeviceTree:/product")
        guard entry != 0 else { return nil }
        defer { _ = unsafeBitCast(rl, to: Release.self)(entry) }
        guard let value = unsafeBitCast(cp, to: CopyProperty.self)(entry, "product-name" as CFString, nil, 0)?.takeRetainedValue() else { return nil }
        if let data = value as? Data {
            return String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
        }
        return value as? String
    }
    #endif

    private func loadSavedIdentity() {
        #if DEBUG
        if Self.hasSpaceTestArgs { return }
        #endif
        if PublisherKeychain.token(Self.identityAccount) == nil, let file = Self.identityFile, let data = try? Data(contentsOf: file),
           (try? JSONDecoder().decode(SavedIdentity.self, from: data)) != nil,
           PublisherKeychain.set(String(decoding: data, as: UTF8.self), for: Self.identityAccount) {
            try? FileManager.default.removeItem(at: file)
        }
        guard let kept = PublisherKeychain.token(Self.identityAccount),
              let saved = try? JSONDecoder().decode(SavedIdentity.self, from: Data(kept.utf8)),
              let token = PublisherKeychain.token(Self.tokenAccount), !token.isEmpty else { return }
        // A simulator that joined a real Space before this guard (`ensureEnrolled`) does not go back into it.
        if Self.onSimulator && !Self.isLoopback(saved.relayURL) { return }
        identity = saved
        serverClient = SpaceClient(baseURL: saved.relayURL, token: token)
    }

    private func saveIdentity(_ id: SavedIdentity, token: String) {
        identity = id
        serverClient = SpaceClient(baseURL: id.relayURL, token: token)
        #if DEBUG
        if Self.hasSpaceTestArgs { return }
        #endif
        _ = PublisherKeychain.set(token, for: Self.tokenAccount)
        if let data = try? JSONEncoder().encode(id) {
            _ = PublisherKeychain.set(String(decoding: data, as: UTF8.self), for: Self.identityAccount)
        }
    }

    func resetMembership() {
        identity = nil
        serverClient = nil
        devices = []
        publishers = []
        unreachableOrigins = [:]
        clearPendingEdits()
        PublisherKeychain.remove(Self.tokenAccount)
        PublisherKeychain.remove(Self.identityAccount)
        if let file = Self.identityFile { try? FileManager.default.removeItem(at: file) }
    }

    /// The space this device signed in to with Apple on the official relay, if that is the one it is in.
    var officialIdentity: SavedIdentity? {
        guard let id = identity, id.apple == true, OfficialRelay.isOfficial(id.relayURL) else { return nil }
        return id
    }

    var officialClient: SpaceClient? { officialIdentity == nil ? nil : serverClient }

    /// Into the space of an Apple account on the official relay (`OfficialAccount.signIn`): this device's membership there
    /// replaces any it had. The device key is the same as before, so signing in again is the same device.
    func signIn(relay: URL, apple: [String: String]) async throws {
        let res = try await SpaceClient.signIn(baseURL: relay, apple: apple, name: selfDeviceName, kind: selfDeviceKind,
                                               deviceKey: Self.persistedDeviceKey())
        guard let token = res.token, !token.isEmpty else { throw SpaceClient.SpaceError.badResponse }
        if identity != nil { resetMembership() }
        saveIdentity(SavedIdentity(spaceID: res.space.id, spaceName: res.space.name, memberID: res.member.id,
                                   deviceKey: Self.persistedDeviceKey(), relayURL: relay, deviceName: res.member.name,
                                   deviceKind: res.member.kind, apple: true), token: token)
        if let k = res.lanKey, !k.isEmpty { lanKey = k }
        serverReachable = true
        lastError = nil
        SpaceOriginService.shared.configure(store: store, library: AppObjects.library)
    }

    func clearPendingEdits() {
        for t in mutationQueues.values { t.cancel() }
        mutationQueues.removeAll()
        pendingQueue.clearAll()
        pendingEdits = []
        syncingPendingProjects = []
    }

    func deferredPendingCount(for projectID: UUID) -> Int {
        pendingQueue.deferredCount(for: projectID)
    }

    func totalPendingCount(for projectID: UUID) -> Int {
        pendingQueue.totalCount(for: projectID)
    }

    func isSyncingPending(for projectID: UUID) -> Bool {
        syncingPendingProjects.contains(projectID)
    }

    static let ownBundleID = "org.example.oneflow"

    static var onSimulator: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }

    static func isLoopback(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "127.0.0.1" || host == "localhost" || host == "::1" || host == "[::1]"
    }

    func ensureEnrolled() async -> Bool {
        if serverClient != nil && identity != nil { return true }
        guard !enrolling else { return serverClient != nil }
        enrolling = true
        defer { enrolling = false }

        #if DEBUG
        if let relayStr = Self.testArg("-pfSpaceRelay"), let url = URL(string: relayStr),
           let token = Self.testArg("-pfSpaceToken"), !token.isEmpty {
            #if targetEnvironment(simulator)
            // The simulator: only a test relay on this Mac.
            guard Self.isLoopback(url) else { return false }
            #endif
            return await enrollWith(relayURL: url, bootstrapToken: token, publisherID: nil)
        }
        if DemoSeed.enabled { return false }
        #endif
        // The official relay is joined by signing in with Apple, never by itself (`signIn`).
        if CloudSync.shared.route == .official { return false }

        if Self.onSimulator { return false }
        guard Bundle.main.bundleIdentifier == Self.ownBundleID else { return false }

        #if targetEnvironment(macCatalyst)
        if let cfg = MacWorker.shared.config,
           let wt = try? String(contentsOf: cfg.tokenFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           !wt.isEmpty {
            if await enrollWith(relayURL: cfg.relay, bootstrapToken: wt, publisherID: nil) { return true }
        }
        #endif

        // 2. Any paired server publisher in PublisherBook (including twins for LAN publishers)
        let book = PublisherBook.shared
        for p in book.saved.publishers where !p.onLAN && !p.cloudOnly {
            if let tok = PublisherKeychain.token(p.id), !tok.isEmpty {
                if await enrollWith(relayURL: p.relay, bootstrapToken: tok, publisherID: nil) { return true }
            }
        }

        // 3. iPad publisher relay identity if present
        if let rid = try? RelayIdentity.load() {
            if await enrollWith(relayURL: rid.relay, bootstrapToken: rid.token, publisherID: rid.publisher) { return true }
        }

        // 4. Bundled relay token (if not dropped)
        if book.saved.legacyDone != true, let built = Relay.builtIn, !RelayAddress.onLAN(built.url) {
            if await enrollWith(relayURL: built.url, bootstrapToken: built.token, publisherID: nil) { return true }
        }

        return false
    }

    private func enrollWith(relayURL: URL, bootstrapToken: String, publisherID: String?) async -> Bool {
        let deviceKey: String
        #if DEBUG
        if let dk = Self.testArg("-pfSpaceDeviceKey"), !dk.isEmpty {
            deviceKey = dk
        } else {
            deviceKey = Self.persistedDeviceKey()
        }
        #else
        deviceKey = Self.persistedDeviceKey()
        #endif
        // Told the server again with every heartbeat; at enrolling the origin service may not have the store yet.
        let shares = SpaceOriginService.shared.shouldShare || !(store?.settings.sharedProjects ?? []).isEmpty
        let client = SpaceClient(baseURL: relayURL, token: bootstrapToken)
        do {
            let res = try await client.enroll(
                name: selfDeviceName,
                kind: selfDeviceKind,
                sharesProjects: shares,
                deviceKey: deviceKey,
                publisherID: publisherID
            )
            let memberToken = res.token ?? bootstrapToken
            let saved = SavedIdentity(
                spaceID: res.space.id,
                spaceName: res.space.name,
                memberID: res.member.id,
                deviceKey: deviceKey,
                relayURL: relayURL,
                deviceName: res.member.name,
                deviceKind: res.member.kind
            )
            saveIdentity(saved, token: memberToken)
            if let k = res.lanKey, !k.isEmpty { lanKey = k }
            serverReachable = true
            lastError = nil
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    private static func persistedDeviceKey() -> String {
        if let kept = PublisherKeychain.token(deviceKeyAccount), !kept.isEmpty { return kept }
        let old = "oneflow.space.deviceKey"
        let key = UserDefaults.standard.string(forKey: old).flatMap { $0.isEmpty ? nil : $0 } ?? UUID().uuidString.lowercased()
        if PublisherKeychain.set(key, for: deviceKeyAccount) { UserDefaults.standard.removeObject(forKey: old) }
        else { UserDefaults.standard.set(key, forKey: old) }
        return key
    }

    // MARK: - Space Invites (1-scan add new device to Space)

    struct ActiveInvite {
        let id: String
        let code: String
        let qrPayload: String
        let expires: Date
    }

    func issueInvite() async throws -> ActiveInvite {
        guard await ensureEnrolled(), let client = serverClient, let id = identity else {
            throw SpaceClient.SpaceError.http(401, "尚未连接到自建服务器")
        }
        let res = try await client.issueInvite()
        var comps = URLComponents()
        comps.scheme = "oneflow"
        comps.host = "space"
        comps.queryItems = [
            URLQueryItem(name: "c", value: res.code),
            URLQueryItem(name: "r", value: id.relayURL.absoluteString),
        ]
        return ActiveInvite(
            id: res.id,
            code: res.code,
            qrPayload: comps.string ?? "oneflow://space?c=\(res.code)",
            expires: Date(timeIntervalSince1970: res.expires)
        )
    }

    func joinViaInvite(relayURL: URL, code: String) async throws -> SpaceClient.InviteClaimed {
        try await SpaceClient.claimInvite(baseURL: relayURL, code: code, name: selfDeviceName, kind: selfDeviceKind)
    }

    func pollInviteResult(relayURL: URL, id: String, poll: String) async throws -> String {
        let res = try await SpaceClient.inviteResult(baseURL: relayURL, id: id, poll: poll)
        if res.state == "approved", let tok = res.token, let sp = res.space, let mem = res.member {
            let saved = SavedIdentity(
                spaceID: sp.id, spaceName: sp.name, memberID: mem.id,
                deviceKey: Self.persistedDeviceKey(), relayURL: relayURL,
                deviceName: mem.name, deviceKind: mem.kind
            )
            saveIdentity(saved, token: tok)
            SpaceOriginService.shared.configure(store: store, library: AppObjects.library)
            await refreshNow()
        }
        return res.state
    }

    // MARK: - Live Sync & Presence

    func bootstrapAndSync() async {
        let ok = await ensureEnrolled()
        guard ok else { return }
        SpaceOriginService.shared.configure(store: store, library: AppObjects.library)
        await refreshNow()
    }

    func refreshNow() async {
        if serverClient == nil {
            guard await ensureEnrolled() else { return }
        }
        guard let client = serverClient, let myID = identity?.memberID, let store else { return }
        do {
            async let devsTask = client.listDevices()
            async let projsTask = client.listProjects()
            let (devResp, projResp) = try await (devsTask, projsTask)
            serverReachable = true
            lastError = nil
            if let k = devResp.lanKey, !k.isEmpty { lanKey = k }
            devices = devResp.devices
            publishers = devResp.publishers
            lastSync = Date()
            if let official = officialIdentity {
                OfficialAccount.shared.took(devResp.quota)
                await takeSpacePublishers(devResp.publishers, of: official, client: client)
            }

            // Clear temporary unresponsive flags once the server marks the device offline,
            // reports a newer heartbeat `lastSeen`, or the grace period expires.
            let now = Date()
            for (mid, mark) in unreachableOrigins {
                guard let dev = devResp.devices.first(where: { $0.id == mid }) else {
                    unreachableOrigins.removeValue(forKey: mid)
                    continue
                }
                if !dev.online {
                    unreachableOrigins.removeValue(forKey: mid)
                } else if let seen = dev.lastSeen, mark.baselineLastSeen == nil || seen > mark.baselineLastSeen! {
                    unreachableOrigins.removeValue(forKey: mid)
                } else if now.timeIntervalSince(mark.markedAt) > 25 {
                    unreachableOrigins.removeValue(forKey: mid)
                }
            }

            // Probe LAN endpoints of online origin devices in background (non-blocking).
            probeLANEndpoints(devResp.devices.filter { $0.id != myID && $0.online && $0.lan != nil })

            var validRemoteIDs = Set<UUID>()
            var changed: [(summary: SpaceProjectSummary, pid: UUID)] = []
            for summary in projResp.projects {
                if summary.originMember == myID { continue }
                guard let pid = UUID(uuidString: summary.id) else { continue }
                // Never overwrite a local project on this device.
                if store.projects.contains(where: { $0.id == pid }) { continue }
                validRemoteIDs.insert(pid)

                let existing = store.remoteProjects.first { $0.id == pid }
                let existingRev = existing?.origin?.revision ?? -1
                if existing == nil || summary.revision != existingRev {
                    changed.append((summary, pid))
                } else if var cur = existing, var orig = cur.origin {
                    // Keep origin name, publisherID, thumbBundles, and volumes fresh even on unchanged revision.
                    let stale = orig.deviceName != summary.origin.name
                        || orig.publisherID != summary.origin.publisherId
                        || orig.thumbBundles != summary.thumbBundles
                        || orig.volumes != summary.volumes
                    if stale {
                        orig.deviceName = summary.origin.name
                        orig.publisherID = summary.origin.publisherId
                        orig.thumbBundles = summary.thumbBundles
                        orig.volumes = summary.volumes
                        cur.origin = orig
                        store.upsertRemoteProject(cur)
                    }
                }
            }
            // Changed catalogs side by side, four at a time: each is a round trip to the server (about a second from
            // China), and one after another a first sync of several projects took seconds before the last showed up.
            if !changed.isEmpty {
                await withTaskGroup(of: Void.self) { group in
                    for (i, c) in changed.enumerated() {
                        if i >= 4 { await group.next() }
                        group.addTask { @MainActor in
                            await self.fetchAndApplyCatalog(summary: c.summary, pid: c.pid, client: client, store: store)
                        }
                    }
                }
            }
            let waiting = Set(pendingQueue.projectIDsWithPending()).filter { pid in store.remoteProjects.contains { $0.id == pid } }
            store.pruneRemoteProjects(keeping: validRemoteIDs.union(waiting))
            // Every other device's thumbnails onto this one in the background, so opening a project shows them at once,
            // as a project of this device's would (only what is missing is asked for).
            RemoteMediaCache.shared.prefetchAllThumbs(store.remoteProjects)
            // Pending edits of a project no longer cached here have nothing to go with.
            for pid in pendingQueue.projectIDsWithPending() where !validRemoteIDs.contains(pid) && !waiting.contains(pid) {
                pendingQueue.removeAll(for: pid)
            }
            if pendingEdits != pendingQueue.entries {
                pendingEdits = pendingQueue.entries
            }
            // Automatically replay durable pending edits as soon as their origin device comes back online!
            for pid in pendingQueue.projectIDsWithPending() {
                if let p = store.remoteProjects.first(where: { $0.id == pid }),
                   originStatus(for: p).canMutate {
                    Task { [weak self] in
                        await self?.flushPendingEdits(for: pid)
                    }
                }
            }
        } catch {
            if case SpaceClient.SpaceError.http(401, _) = error {
                // Token revoked or expired; clear so next bootstrap re-enrolls if possible.
                lastError = "空间凭证已失效"
            } else {
                serverReachable = false
                lastError = error.localizedDescription
            }
        }
        if let id = identity {
            await MarkSync.shared.sync(store: store, client: client, space: id.relayURL.absoluteString + "|" + id.spaceID)
        }
    }

    /// Signed in with Apple: every 发布机 of the space is in this device's 发布机 list with no pairing (each gets its own key
    /// for this device), and one taken out of the space goes from it. A Mac's own 发布机 there is in its list too, as
    /// 「这台 Mac」: a Mac on its own writes and sends to itself through the relay, as a Mac paired with its own server
    /// does (otherwise a lone Mac says 还没有添加发布机). Not while this Mac runs as another 发布机 (this Mac's token
    /// file), which would leave it there with nothing taking its posts.
    private func takeSpacePublishers(_ list: [SpacePublisherInfo], of id: SavedIdentity, client: SpaceClient) async {
        // One at a time: a key asked for again revokes the one before, so two refreshes at once (signing in, the check of
        // the way, the loop) would leave the 发布机 with a dead key.
        guard !takingPublishers else { return }
        takingPublishers = true
        defer { takingPublishers = false }
        let book = PublisherBook.shared
        var own: String?
        var sendsToOwn = false
        #if targetEnvironment(macCatalyst)
        own = RelayIdentity.spaceOpened()?.publisher
        sendsToOwn = MacWorker.shared.runsSpaceOpened
        #endif
        let wanted = list.filter { $0.id != own || sendsToOwn }
        for p in book.saved.publishers where OfficialRelay.isOfficial(p.relay) && !wanted.contains(where: { $0.id == p.publisher }) {
            book.remove(p.id)
        }
        for p in wanted where book.publisher(PairedPublisher.key(relay: id.relayURL, publisher: p.id)) == nil {
            guard let key = try? await client.publisherKey(p.id) else { continue }
            let paired = PairedPublisher(publisher: p.id, name: p.id == own ? Dev.this : p.name, relay: id.relayURL,
                                         device: key.device.id, deviceName: id.deviceName, paired: Date(), kind: p.kind)
            book.add(paired, token: key.token, lead: false)
        }
    }

    private func fetchAndApplyCatalog(summary: SpaceProjectSummary, pid: UUID, client: SpaceClient, store: Store) async {
        do {
            guard let (catalog, etag) = try await client.fetchProject(summary.id, etag: etags[pid]) else { return }
            if let etag { etags[pid] = etag }
            let origin = RemoteOrigin(
                memberID: summary.originMember,
                deviceName: summary.origin.name,
                deviceKind: summary.origin.kind,
                publisherID: summary.origin.publisherId,
                revision: catalog.revision,
                thumbBundles: summary.thumbBundles,
                volumes: catalog.volumes ?? summary.volumes
            )
            var project = catalog.toProject(origin: origin)
            // Preserve any locally initiated active PubRecords not yet reflected in origin catalog.
            if let existing = store.remoteProjects.first(where: { $0.id == pid }) {
                mergeActiveRecords(from: existing, into: &project)
            }
            // Re-apply unconfirmed local pending edits so server refreshes never overwrite them.
            pendingQueue.apply(to: &project)
            store.upsertRemoteProject(project)
            seedInfoCache(from: [project])
            RemoteMediaCache.shared.invalidateBundleCache(projectID: pid)
            // Its thumbnails come with `prefetchAllThumbs` at the end of the refresh.
        } catch {
            // Leave existing cached catalog intact on transient network failure.
        }
    }

    private func mergeActiveRecords(from local: Project, into remote: inout Project) {
        for di in remote.drafts.indices {
            guard let ld = local.drafts.first(where: { $0.id == remote.drafts[di].id }) else { continue }
            for ti in remote.drafts[di].targets.indices {
                guard let lt = ld.targets.first(where: { $0.id == remote.drafts[di].targets[ti].id }) else { continue }
                for rec in lt.records where !remote.drafts[di].targets[ti].records.contains(where: { $0.id == rec.id }) {
                    remote.drafts[di].targets[ti].records.insert(rec, at: 0)
                }
            }
        }
    }

    // MARK: - Origin Reachability Status

    func device(for memberID: String) -> SpaceDevice? {
        devices.first { $0.id == memberID }
    }

    func originStatus(for project: Project) -> OriginStatus {
        guard let origin = project.origin else { return .local }
        let dev = device(for: origin.memberID)
        let name = dev?.name ?? origin.deviceName
        let kind = dev?.kind ?? origin.deviceKind
        let isMobile = kind == "iphone" || kind == "ipad"

        if !serverReachable && !lanReachableOrigins.contains(origin.memberID) {
            return .serverUnreachable(name: name)
        }
        guard let dev else {
            return .offline(name: name, lastSeen: nil, isMobile: isMobile)
        }
        if !dev.online || unreachableOrigins[origin.memberID] != nil {
            return .offline(name: name, lastSeen: dev.lastSeen, isMobile: isMobile)
        }
        if let needed = origin.volumes, !needed.isEmpty {
            let mounted = Set(dev.volumes ?? [])
            if let missing = needed.first(where: { !mounted.contains($0) }) {
                return .volumeUnmounted(name: name, volume: missing)
            }
        }
        let way: Way = lanReachableOrigins.contains(origin.memberID) ? .lan : .server
        return .online(name: name, way: way, isMobile: isMobile)
    }

    func originName(for memberID: String) -> String {
        device(for: memberID)?.name ?? "源设备"
    }

    func isOriginPublisher(_ publisherID: String?, for project: Project) -> Bool {
        guard let originPub = project.origin?.publisherID, let publisherID else { return false }
        // `PairedPublisher.id` is "<relay>|p_xxx"; `publisher` is "p_xxx". Match either cleanly.
        return publisherID == originPub || publisherID.hasSuffix("|" + originPub)
    }

    // MARK: - Step 4: LAN Probing & Route Selection

    private func probeLANEndpoints(_ candidates: [SpaceDevice]) {
        #if DEBUG
        if Self.disableLANForTesting { return }
        #endif
        guard let token = lanKey, !token.isEmpty else { return }
        let now = Date()
        for dev in candidates {
            guard let lan = dev.lan, let url = lan.baseURL else { continue }
            if let cached = lanCache[dev.id], cached.endpoint == lan, now.timeIntervalSince(cached.checkedAt) < 25 {
                continue
            }
            let memberID = dev.id
            Task.detached(priority: .utility) { [weak self] in
                let client = SpaceClient(baseURL: url, token: token, pin: lan.pin)
                let ok: Bool
                do {
                    let resp = try await client.rawRequest("space-lan/health", method: "GET", timeout: 0.45)
                    ok = resp.status == 200
                } catch {
                    ok = false
                }
                await MainActor.run {
                    guard let self else { return }
                    self.lanCache[memberID] = (lan, ok, Date())
                    if ok {
                        self.lanReachableOrigins.insert(memberID)
                    } else {
                        self.lanReachableOrigins.remove(memberID)
                    }
                }
            }
        }
        // Drop LAN status for devices no longer online or without LAN endpoint.
        let activeIDs = Set(candidates.map(\.id))
        lanReachableOrigins = lanReachableOrigins.intersection(activeIDs)
    }

    func lanClient(for originMemberID: String) -> SpaceClient? {
        #if DEBUG
        if Self.disableLANForTesting { return nil }
        #endif
        guard lanReachableOrigins.contains(originMemberID),
              let entry = lanCache[originMemberID], entry.ok,
              let url = entry.endpoint.baseURL,
              let token = lanKey, !token.isEmpty else { return nil }
        return SpaceClient(baseURL: url, token: token, pin: entry.endpoint.pin)
    }

    private func markLANFailed(_ originMemberID: String) {
        if let entry = lanCache[originMemberID] {
            lanCache[originMemberID] = (entry.endpoint, false, Date())
        }
        lanReachableOrigins.remove(originMemberID)
    }

    // MARK: - Media Fetch Helpers (called by RemoteMediaCache)

    static func fetchThumbBundle(projectID: UUID, originMemberID: String, bundleIndex: Int) async -> Data? {
        let (lan, server) = await MainActor.run { (shared.lanClient(for: originMemberID), shared.serverClient) }
        if let lan {
            if let data = try? await lan.rawRequest("space-lan/projects/\(projectID.uuidString)/thumbs/\(bundleIndex)", timeout: 8),
               data.status == 200 {
                return data.data
            }
        }
        guard let server else { return nil }
        return try? await server.fetchThumbBundle(projectID: projectID.uuidString, index: bundleIndex)
    }

    static func fetchSingleThumb(projectID: UUID, originMemberID: String, itemID: String) async -> Data? {
        let (lan, server) = await MainActor.run { (shared.lanClient(for: originMemberID), shared.serverClient) }
        if let lan {
            let enc = SpaceClient.encodeItemSegment(itemID)
            let q = itemID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? enc
            if let data = try? await lan.rawRequest("space-lan/projects/\(projectID.uuidString)/thumb/\(enc)?itemId=\(q)", timeout: 8),
               data.status == 200 {
                return data.data
            }
        }
        guard let server else { return nil }
        return try? await server.fetchSingleThumb(projectID: projectID.uuidString, itemID: itemID)
    }

    enum PreviewFetch: Sendable {
        case data(Data)
        /// The device that has it is off (the server says so).
        case offline
        /// It did not answer in time: gone to the background without a word, or slow.
        case timeout
        case failed
    }

    static func fetchMediaPreview(originMemberID: String, projectID: UUID, itemID: String,
                                  tier: String, maxPixel: Int) async -> Data? {
        if case let .data(d) = await fetchMediaPreviewResult(originMemberID: originMemberID, projectID: projectID,
                                                             itemID: itemID, tier: tier, maxPixel: maxPixel) {
            return d
        }
        return nil
    }

    static func fetchMediaPreviewResult(originMemberID: String, projectID: UUID, itemID: String,
                                        tier: String, maxPixel: Int) async -> PreviewFetch {
        let (lan, server) = await MainActor.run { (shared.lanClient(for: originMemberID), shared.serverClient) }
        let encItem = SpaceClient.encodeItemSegment(itemID)
        let qItem = itemID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? encItem
        if let lan {
            do {
                let resp = try await lan.rawRequest("space-lan/media/\(projectID.uuidString)/\(encItem)?tier=\(tier)&maxPixel=\(maxPixel)&itemId=\(qItem)", timeout: 25)
                if resp.status == 200 && !resp.data.isEmpty { return .data(resp.data) }
            } catch {
                // A fetch given up (the photo swiped past) says nothing about the LAN.
                if !Task.isCancelled { await MainActor.run { shared.markLANFailed(originMemberID) } }
            }
        }
        // Silent, as a photo of this device's would be: the viewer's corner spinner is the only sign (UI-SPEC,
        // 「跨设备项目」), no line or bar for a larger picture on its way.
        guard let server, !Task.isCancelled else { return .failed }
        do {
            return .data(try await server.fetchMediaRendezvous(
                originMemberID: originMemberID, projectID: projectID.uuidString,
                itemID: itemID, tier: tier, maxPixel: maxPixel
            ))
        } catch let err as SpaceClient.SpaceError {
            if case .originOffline = err {
                await MainActor.run {
                    if let idx = shared.devices.firstIndex(where: { $0.id == originMemberID }), shared.devices[idx].online {
                        shared.devices[idx].online = false
                    }
                    shared.markLANFailed(originMemberID)
                    Task { await shared.refreshNow() }
                }
                return .offline
            }
            switch err {
            case .timeout, .originUnreachable: return .timeout
            default: return .failed
            }
        } catch {
            return Task.isCancelled ? .failed : .timeout
        }
    }

    static func fetchVideoProxy(originMemberID: String, projectID: UUID, itemID: String) async -> URL? {
        let (lan, server, name) = await MainActor.run {
            (shared.lanClient(for: originMemberID), shared.serverClient, shared.originName(for: originMemberID))
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pf-vproxy-\(UUID().uuidString).mp4")
        let transferTag = UUID().uuidString
        let encItem = SpaceClient.encodeItemSegment(itemID)
        let qItem = itemID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? encItem

        if let lan {
            await MainActor.run {
                shared.activeTransfer = ActiveTransferInfo(
                    id: transferTag, originName: name, way: .lan, kind: .videoProxy,
                    doneCount: 0, totalCount: 1, bytesDone: 0, bytesTotal: 0, bytesPerSec: 0
                )
            }
            defer { Task { @MainActor in if shared.activeTransfer?.id == transferTag { shared.activeTransfer = nil } } }
            if let resp = try? await lan.rawRequest("space-lan/media/\(projectID.uuidString)/\(encItem)?tier=video_proxy&itemId=\(qItem)", timeout: 120),
               resp.status == 200 && !resp.data.isEmpty {
                do {
                    try resp.data.write(to: tmp, options: .atomic)
                    return tmp
                } catch {}
            } else {
                await MainActor.run { shared.markLANFailed(originMemberID) }
            }
        }

        guard let server else { return nil }
        await MainActor.run {
            shared.activeTransfer = ActiveTransferInfo(
                id: transferTag, originName: name, way: .server, kind: .videoProxy,
                doneCount: 0, totalCount: 1, bytesDone: 0, bytesTotal: 0, bytesPerSec: 0
            )
        }
        defer { Task { @MainActor in if shared.activeTransfer?.id == transferTag { shared.activeTransfer = nil } } }

        do {
            let req = try await server.requestMedia(
                originMemberID: originMemberID, projectID: projectID.uuidString,
                itemID: itemID, tier: "video_proxy"
            )
            defer { Task.detached { await server.deleteTransfer(req.transferId) } }
            var st: SpaceClient.TransferStatus?
            for _ in 0..<8 {
                let cur = try await server.waitTransfer(req.transferId, wait: 25)
                if cur.state == "ready" { st = cur; break }
                if cur.state == "failed" { return nil }
            }
            guard let ready = st, ready.bytes > 0 else { return nil }
            let startedAt = CFAbsoluteTimeGetCurrent()
            try await server.downloadTransferParallel(req.transferId, totalBytes: ready.bytes, expectedSHA256: ready.sha256, to: tmp) { done, total in
                let elapsed = max(0.05, CFAbsoluteTimeGetCurrent() - startedAt)
                let rate = Double(done) / elapsed
                Task { @MainActor in
                    if var cur = shared.activeTransfer, cur.id == transferTag {
                        cur.bytesDone = done
                        cur.bytesTotal = total
                        cur.bytesPerSec = rate
                        shared.activeTransfer = cur
                    }
                }
            }
            await server.deleteTransfer(req.transferId)
            return tmp
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            return nil
        }
    }

    // MARK: - Original File Download (Byte-for-Byte to System Photos or Mac Folder)

    func downloadOriginals(_ items: [PItem], in project: Project, library: PhotoLibrary, folder: URL? = nil) async -> DownloadOutcome {
        // Ensure Photos write authorization upfront on iOS when saving to Photos.
        if folder == nil {
            let auth = PHPhotoLibrary.authorizationStatus(for: .addOnly)
            if auth == .notDetermined {
                _ = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            }
            let nowAuth = PHPhotoLibrary.authorizationStatus(for: .addOnly)
            guard nowAuth == .authorized || nowAuth == .limited else {
                var outcome = DownloadOutcome()
                outcome.failed = items.count
                outcome.errorMessage = "没有照片写入权限，请在系统设置中允许访问照片"
                return outcome
            }
        }
        let scoped = folder?.startAccessingSecurityScopedResource() ?? false
        defer { if scoped { folder?.stopAccessingSecurityScopedResource() } }
        let outcome = await fetchOriginals(items, in: project) { item, file, name in
            if let folder {
                try FileManager.default.moveItem(at: file, to: Self.collisionFreeURL(in: folder, filename: name))
            } else {
                try await saveExactOriginalToPhotos(fileURL: file, filename: name, item: item)
            }
        }
        if let folder, outcome.saved > 0 {
            await UIApplication.shared.open(folder)
        }
        return outcome
    }

    func originals(_ items: [PItem], in project: Project, to dir: URL) async -> (files: [String: URL], error: String?) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var files: [String: URL] = [:]
        let outcome = await fetchOriginals(items, in: project) { item, file, name in
            let to = dir.appendingPathComponent("\(files.count)-\(name)")
            try FileManager.default.moveItem(at: file, to: to)
            files[item.id] = to
        }
        guard files.count == items.count else { return ([:], outcome.errorMessage ?? "没能从源设备取到原片") }
        return (files, nil)
    }

    /// Each original from the device that has it (this Wi-Fi first, else the server), handed to `take` as a file that is
    /// removed once it returns.
    private func fetchOriginals(_ items: [PItem], in project: Project,
                                take: (PItem, URL, String) async throws -> Void) async -> DownloadOutcome {
        var outcome = DownloadOutcome()
        guard let origin = project.origin else {
            outcome.errorMessage = "这是本机项目，原片已在本机"
            return outcome
        }
        let status = originStatus(for: project)
        if let reason = status.blockReason {
            outcome.failed = items.count
            outcome.errorMessage = reason
            return outcome
        }
        guard let server = serverClient else {
            outcome.failed = items.count
            outcome.errorMessage = "未连接到自建服务器"
            return outcome
        }

        let lan = lanClient(for: origin.memberID)
        let way: Way = lan != nil ? .lan : .server
        let originLabel = originName(for: origin.memberID)
        let transferTag = UUID().uuidString
        let meter = OriginalTransferMeter(items: items)
        activeTransfer = ActiveTransferInfo(
            id: transferTag, originName: originLabel, way: way, kind: .original,
            doneCount: 0, totalCount: items.count, bytesDone: 0, bytesTotal: meter.total, bytesPerSec: 0
        )
        defer {
            if activeTransfer?.id == transferTag { activeTransfer = nil }
        }

        let workDir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-orig-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        struct ResultFile: Sendable {
            let filename: String?
            let bytes: Int64
            let error: String?
            /// The origin itself did not deliver (offline, no answer, its card out): the ones not begun are not tried.
            var originDown = false
        }
        var fetched = Array<ResultFile?>(repeating: nil, count: items.count)
        var originDown: String?
        await withTaskGroup(of: (Int, ResultFile).self) { group in
            var next = 0
            func enqueue(_ idx: Int) {
                let item = items[idx]
                let defaultExt = item.isVideo ? "mp4" : "jpg"
                let rawName = item.remote?.filename ?? "OneFlow-\(idx + 1).\(defaultExt)"
                let safeName = rawName.replacingOccurrences(of: "/", with: "_")
                let dst = workDir.appendingPathComponent("\(idx)-\(safeName)")
                group.addTask {
                    do {
                        let (name, bytes) = try await self.fetchOriginalFile(
                            originMemberID: origin.memberID, projectID: project.id, item: item,
                            defaultFilename: safeName, to: dst, lan: lan, server: server,
                            transferTag: transferTag, doneIndex: idx, totalCount: items.count,
                            progress: { done, total in
                                meter.update(itemID: item.id, done: done, total: total)
                                let snapshot = meter.snapshot
                                await self.updateOriginalProgress(transferTag, snapshot: snapshot)
                            }
                        )
                        return (idx, ResultFile(filename: name, bytes: bytes, error: nil))
                    } catch {
                        let down: Bool
                        switch error as? SpaceClient.SpaceError {
                        case .timeout, .originOffline, .originUnreachable, .volumeUnmounted: down = true
                        default: down = false
                        }
                        return (idx, ResultFile(filename: nil, bytes: 0, error: error.localizedDescription, originDown: down))
                    }
                }
            }
            // An origin that does not deliver ends the save after the ones under way, not after every photo has waited its
            // own minutes.
            while next < min(4, items.count) { enqueue(next); next += 1 }
            for await (idx, file) in group {
                fetched[idx] = file
                if file.originDown { originDown = originDown ?? file.error }
                if originDown == nil, next < items.count { enqueue(next); next += 1 }
            }
        }
        for (idx, item) in items.enumerated() {
            guard !Task.isCancelled else { break }
            guard let file = fetched[idx], let actualName = file.filename else {
                outcome.failed += 1
                outcome.errorMessage = fetched[idx]?.error ?? originDown ?? "原片获取已取消"
                continue
            }
            let defaultExt = item.isVideo ? "mp4" : "jpg"
            let rawName = item.remote?.filename ?? "OneFlow-\(idx + 1).\(defaultExt)"
            let safeName = rawName.replacingOccurrences(of: "/", with: "_")
            let dst = workDir.appendingPathComponent("\(idx)-\(safeName)")
            do {
                try await take(item, dst, actualName)
                outcome.saved += 1
                outcome.totalBytes += file.bytes
                outcome.savedFilenames.append(actualName)
                meter.complete(item.id, bytes: file.bytes)
                await updateOriginalProgress(transferTag, snapshot: meter.snapshot, doneCount: outcome.saved)
            } catch {
                outcome.failed += 1
                outcome.errorMessage = error.localizedDescription
            }
        }
        return outcome
    }

    private func updateOriginalProgress(_ transferTag: String, snapshot: OriginalTransferMeter.Snapshot,
                                        doneCount: Int? = nil) {
        guard var current = activeTransfer, current.id == transferTag else { return }
        current.bytesDone = snapshot.done
        current.bytesTotal = snapshot.total
        if let doneCount { current.doneCount = doneCount }
        activeTransfer = current
    }

    private func updateOriginalRate(_ transferTag: String, _ rate: Double) {
        guard var current = activeTransfer, current.id == transferTag else { return }
        current.bytesPerSec = rate
        activeTransfer = current
    }

    private func fetchOriginalFile(originMemberID: String, projectID: UUID, item: PItem, defaultFilename: String,
                                   to dst: URL, lan: SpaceClient?, server: SpaceClient, transferTag: String,
                                   doneIndex: Int, totalCount: Int,
                                   progress: @escaping @Sendable (Int64, Int64) async -> Void) async throws -> (filename: String, bytes: Int64) {
        let encItem = SpaceClient.encodeItemSegment(item.id)
        let qItem = item.id.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? encItem
        let startedAt = CFAbsoluteTimeGetCurrent()

        // Once the LAN failed for this origin (another photo of this save found it gone), the rest go by the server at once.
        if let lan, lanReachableOrigins.contains(originMemberID) {
            do {
                // HEAD/GET over LAN direct HTTPS (30-100 MB/s on same Wi-Fi!)
                let resp = try await lan.rawRequest("space-lan/media/\(projectID.uuidString)/\(encItem)?tier=original&itemId=\(qItem)", timeout: 180)
                if resp.status == 200 && !resp.data.isEmpty {
                    let expectedSHA = resp.headers["x-content-sha256"]
                    if let expectedSHA, !expectedSHA.isEmpty {
                        let actual = SHA256.hash(data: resp.data).map { String(format: "%02x", $0) }.joined()
                        guard actual == expectedSHA else { throw SpaceClient.SpaceError.http(500, "原片校验失败") }
                    }
                    try resp.data.write(to: dst, options: .atomic)
                    let hdrName = resp.headers["x-file-name"]?.removingPercentEncoding
                    let finalName = (hdrName?.isEmpty == false ? hdrName! : defaultFilename)
                    let bytes = Int64(resp.data.count)
                    let rate = Double(bytes) / max(0.05, CFAbsoluteTimeGetCurrent() - startedAt)
                    await progress(bytes, bytes)
                    if var cur = activeTransfer, cur.id == transferTag { cur.bytesPerSec = rate; activeTransfer = cur }
                    return (finalName, bytes)
                }
                if resp.status == 409 {
                    throw SpaceClient.decodeError(resp)
                }
            } catch let e as SpaceClient.SpaceError {
                if case .volumeUnmounted = e { throw e }
                markLANFailed(originMemberID)
            } catch {
                markLANFailed(originMemberID)
            }
            if var current = activeTransfer, current.id == transferTag {
                current.way = .server
                activeTransfer = current
            }
        }

        // Self-hosted relay path: request -> origin chunked upload -> 4-way parallel Range download -> immediate DELETE
        if var cur = activeTransfer, cur.id == transferTag {
            cur.detail = "等待源设备上传"
            activeTransfer = cur
        }
        let req = try await server.requestMedia(
            originMemberID: originMemberID, projectID: projectID.uuidString,
            itemID: item.id, tier: "original"
        )
        defer { Task.detached { await server.deleteTransfer(req.transferId) } }

        var readyStatus: SpaceClient.TransferStatus?
        for _ in 0..<12 {
            try Task.checkCancellation()
            let st = try await server.waitTransfer(req.transferId, wait: 25)
            if st.state == "ready" { readyStatus = st; break }
            if st.state == "failed" {
                let code = st.error?.code ?? ""
                if code == "volume_unmounted" {
                    throw SpaceClient.SpaceError.volumeUnmounted(originName(for: originMemberID), st.error?.volume ?? "存储卡")
                }
                if code == "origin_offline" {
                    throw SpaceClient.SpaceError.originOffline(originName(for: originMemberID))
                }
                throw SpaceClient.SpaceError.http(500, st.error?.message ?? "源设备读取原片失败")
            }
        }
        guard let ready = readyStatus, ready.bytes > 0 else {
            throw SpaceClient.SpaceError.timeout
        }
        if var cur = activeTransfer, cur.id == transferTag {
            cur.detail = nil
            cur.bytesTotal = ready.bytes
            cur.bytesDone = 0
            activeTransfer = cur
        }
        let dlStart = CFAbsoluteTimeGetCurrent()
        try await server.downloadTransferParallel(
            req.transferId, totalBytes: ready.bytes, expectedSHA256: ready.sha256, to: dst, concurrency: 4
        ) { done, total in
            await progress(done, total)
            let rate = Double(done) / max(0.05, CFAbsoluteTimeGetCurrent() - dlStart)
            await MainActor.run { self.updateOriginalRate(transferTag, rate) }
        }
        // Delete immediately from server after SHA-256 verification succeeds!
        await server.deleteTransfer(req.transferId)
        let finalName = (ready.filename?.isEmpty == false ? ready.filename! : defaultFilename)
        return (finalName, ready.bytes)
    }

    /// Saves the exact original bytes (JPEG / HEIC / RAW / DNG / CR3 / MOV / MP4) into the system Photos app
    /// without re-encoding, preserving `originalFilename`, creation date, and location.
    private func saveExactOriginalToPhotos(fileURL: URL, filename: String, item: PItem) async throws {
        let isVideo = item.isVideo || PhotoFiles.videoExtensions.contains(fileURL.pathExtension.lowercased())
        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCreationRequest.forAsset()
            let opts = PHAssetResourceCreationOptions()
            opts.originalFilename = filename
            opts.shouldMoveFile = false
            req.addResource(with: isVideo ? .video : .photo, fileURL: fileURL, options: opts)
            if let d = item.date { req.creationDate = d }
            if let la = item.lat, let lo = item.lon { req.location = CLLocation(latitude: la, longitude: lo) }
        }
    }

    private static func collisionFreeURL(in folder: URL, filename: String) -> URL {
        let base = (filename as NSString).deletingPathExtension
        let ext = (filename as NSString).pathExtension
        var candidate = folder.appendingPathComponent(filename)
        var k = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            let next = ext.isEmpty ? "\(base)-\(k)" : "\(base)-\(k).\(ext)"
            candidate = folder.appendingPathComponent(next)
            k += 1
        }
        return candidate
    }

    // MARK: - Durable Coalesced Remote Mutations (`pending-edits.json`)

    func enqueueRemoteMutation(before: Project, after: Project) {
        let pid = after.id
        pendingQueue.record(before: before, after: after)
        pendingEdits = pendingQueue.entries
        mutationQueues[pid]?.cancel()
        mutationQueues[pid] = Task { [weak self] in
            // Short coalesce window (180 ms) so rapid slider/typing updates merge into 1 crisp round-trip.
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, let self else { return }
            await self.flushPendingEdits(for: pid)
        }
    }

    func flushPendingEdits(for pid: UUID) async {
        if flushingProjects.contains(pid) {
            needsReflush.insert(pid)
            return
        }
        flushingProjects.insert(pid)
        defer {
            flushingProjects.remove(pid)
            syncingPendingProjects.remove(pid)
            if needsReflush.remove(pid) != nil {
                Task { [weak self] in await self?.flushPendingEdits(for: pid) }
            }
        }

        while true {
            guard let entry = pendingQueue.entries(for: pid).sorted(by: { $0.createdAt < $1.createdAt }).first,
                  let store,
                  let current = store.remoteProjects.first(where: { $0.id == pid }),
                  let origin = current.origin else {
                break
            }
            let originLabel = device(for: origin.memberID)?.name ?? origin.deviceName

            if !originStatus(for: current).canMutate {
                pendingQueue.markDeferred(projectID: pid)
                pendingEdits = pendingQueue.entries
                break
            }

            if entry.deferred {
                syncingPendingProjects.insert(pid)
            }
            let slowNotice = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(1500))
                guard !Task.isCancelled, let self else { return }
                self.pendingQueue.markDeferred(id: entry.id)
                self.pendingEdits = self.pendingQueue.entries
                self.syncingPendingProjects.insert(pid)
            }

            let lan = lanClient(for: origin.memberID)
            let baseRev = current.origin?.revision ?? entry.baseRevision
            do {
                let res: SpaceClient.MutateResponse
                if let lan {
                    do {
                        res = try await lan.mutateProject(pid.uuidString, baseRevision: baseRev, patch: entry.patch)
                    } catch {
                        markLANFailed(origin.memberID)
                        guard let server = serverClient else { throw error }
                        res = try await server.mutateProject(pid.uuidString, baseRevision: baseRev, patch: entry.patch)
                    }
                } else {
                    guard let server = serverClient else { throw SpaceClient.SpaceError.network("未连接服务器") }
                    res = try await server.mutateProject(pid.uuidString, baseRevision: baseRev, patch: entry.patch)
                }
                slowNotice.cancel()

                if res.ok {
                    unreachableOrigins.removeValue(forKey: origin.memberID)
                    pendingQueue.removeIfMatching(projectID: pid, key: entry.key, revisionTag: entry.revisionTag)
                    pendingEdits = pendingQueue.entries
                    if let rev = res.revision, var latest = store.remoteProjects.first(where: { $0.id == pid }) {
                        latest.origin?.revision = rev
                        store.upsertRemoteProject(latest)
                    }
                } else {
                    // Explicit non-transient rejection from origin (e.g., project deleted on origin).
                    pendingQueue.removeIfMatching(projectID: pid, key: entry.key, revisionTag: entry.revisionTag)
                    pendingEdits = pendingQueue.entries
                    AppObjects.toaster?.show(res.error ?? "修改未能同步到 \(originLabel)")
                    await refreshNow()
                    break
                }
            } catch let err as SpaceClient.SpaceError {
                slowNotice.cancel()
                if case let .http(code, msg) = err, code == 404 {
                    pendingQueue.removeAll(for: pid)
                    pendingEdits = pendingQueue.entries
                    AppObjects.toaster?.show(msg.isEmpty ? "源设备上已找不到这个项目" : msg)
                    await refreshNow()
                    break
                }
                pendingQueue.markDeferred(projectID: pid)
                pendingEdits = pendingQueue.entries
                handleMutateFailure(err, originMemberID: origin.memberID)
                break
            } catch {
                slowNotice.cancel()
                pendingQueue.markDeferred(projectID: pid)
                pendingEdits = pendingQueue.entries
                handleMutateFailure(.network(error.localizedDescription), originMemberID: origin.memberID)
                break
            }
        }
    }

    private func handleMutateFailure(_ err: SpaceClient.SpaceError, originMemberID: String) {
        switch err {
        case .originOffline:
            unreachableOrigins.removeValue(forKey: originMemberID)
            if let idx = devices.firstIndex(where: { $0.id == originMemberID }), devices[idx].online {
                devices[idx].online = false
            }
            markLANFailed(originMemberID)
        case .originUnreachable, .timeout:
            let baseline = device(for: originMemberID)?.lastSeen
            unreachableOrigins[originMemberID] = UnreachableMark(markedAt: Date(), baselineLastSeen: baseline)
            markLANFailed(originMemberID)
        default:
            break
        }
        Task { [weak self] in
            await self?.refreshNow()
        }
    }

    private final class OriginalTransferMeter: @unchecked Sendable {
        struct Snapshot: Sendable {
            let done: Int64
            let total: Int64
        }

        private let lock = NSLock()
        private let itemCount: Int
        private var expected: [String: Int64]
        private var received: [String: Int64] = [:]

        init(items: [PItem]) {
            itemCount = items.count
            expected = Dictionary(uniqueKeysWithValues: items.compactMap { item in
                guard let bytes = item.remote?.bytes, bytes > 0 else { return nil }
                return (item.id, bytes)
            })
        }

        var total: Int64 {
            lock.withLock { expected.count == itemCount ? expected.values.reduce(0, +) : 0 }
        }

        var snapshot: Snapshot {
            lock.withLock {
                let hasAllSizes = expected.count == itemCount && expected.values.allSatisfy { $0 > 0 }
                return Snapshot(done: received.values.reduce(0, +), total: hasAllSizes ? expected.values.reduce(0, +) : 0)
            }
        }

        func update(itemID: String, done: Int64, total: Int64) {
            lock.withLock {
                if total > 0 { expected[itemID] = total }
                received[itemID] = max(received[itemID] ?? 0, done)
            }
        }

        func complete(_ itemID: String, bytes: Int64) {
            lock.withLock {
                if bytes > 0 { expected[itemID] = bytes }
                received[itemID] = bytes
            }
        }
    }
}
