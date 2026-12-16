import CryptoKit
import Foundation

@MainActor
final class MarkSync {
    static let shared = MarkSync()

    /// What this device and the Space last agreed on, kept beside settings.json (marks-sync.json).
    struct State: Codable, Equatable {
        struct Mark: Codable, Equatable {
            /// sha256 of the 我的水印 as this device encodes it.
            var hash: String
            var added: Double
            var updated: Double
        }

        struct Kit: Codable, Equatable {
            var hash: String
            var updated: Double
        }

        /// The relay and Space it is about: another one starts afresh.
        var space = ""
        var rev = -1
        var marks: [String: Mark] = [:]
        var removed: [String: Double] = [:]
        var kits: [String: Kit] = [:]
    }

    /// The Space's 我的水印, as the relay sends it.
    struct Doc: Decodable {
        struct Entry: Decodable {
            var added: Double
            var updated: Double
            /// Nil when this version cannot read it (a newer app's): left on the relay as it is.
            var saved: SavedMark?

            private enum Key: String, CodingKey { case added, updated, saved }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: Key.self)
                added = (try? c.decode(Double.self, forKey: .added)) ?? 0
                updated = (try? c.decode(Double.self, forKey: .updated)) ?? 0
                saved = try? c.decode(SavedMark.self, forKey: .saved)
            }
        }

        struct KitEntry: Decodable {
            var updated: Double
            var files: [String: String]
        }

        var rev: Int
        var marks: [String: Entry]
        var removed: [String: Double]
        var files: [String: String]
        var kits: [String: KitEntry]
    }

    private struct Unchanged: Decodable { var unchanged: Bool? }

    /// What this device has, as sent.
    private struct Local {
        var json: [String: Any] = [:]
        /// Differs from what was last agreed (or was never sent).
        var changed = false
        /// Pictures and kit files by sha256, for the relay to have before the list names them.
        var files: [String: URL] = [:]
        var kits: [String: State.Kit] = [:]
        /// A picture a 我的水印 draws is not on this device yet.
        var missing = false
    }

    private weak var store: Store?
    private var client: SpaceClient?
    private var state = State()
    private var loaded = false
    private var running = false
    private var again = false
    /// A start always sends once, so what changed while the app was closed (or before this version) goes up.
    private var sentThisRun = false
    private var soonTask: Task<Void, Never>?
    /// Set while the list taken from the Space is put in, so that is not taken for a change made here.
    private var applying = false
    /// Files the relay is known to have (sha256), this run.
    private var onRelay: Set<String> = []
    private var shaCache: [String: (stamp: Date, size: Int, sha: String)] = [:]
    /// The last pass's error, for a test or a look in the debugger; the next refresh tries again.
    private(set) var lastError: String?

    private static var stateFile: URL {
        var name = "PubFlow"
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-pfScratchStore") { name = "PubFlowScratch" }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent("marks-sync.json")
    }

    // MARK: - When

    /// One pass with the Space `space` (its relay and id) through `client`. A pass already running runs once more after.
    func sync(store: Store, client: SpaceClient, space: String) async {
        self.store = store
        self.client = client
        if !loaded || state.space != space { load(space) }
        // Nothing can be saved this run: what is read may be nothing, and nothing taken could be kept.
        guard !store.saveBlocked else { return }
        if running {
            again = true
            return
        }
        running = true
        defer { running = false }
        repeat {
            again = false
            do {
                try await pass(store: store, client: client)
                lastError = nil
            } catch {
                lastError = error.localizedDescription
            }
        } while again
    }

    /// 我的水印 or a kit changed here: sent a second later (one send for several changes in a row).
    func soon() {
        guard !applying, let store, let client else { return }
        let space = state.space
        soonTask?.cancel()
        soonTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            await self.sync(store: store, client: client, space: space)
        }
    }

    private func load(_ space: String) {
        loaded = true
        var s = (try? Data(contentsOf: Self.stateFile)).flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
        if s.space != space {
            s = State()
            s.space = space
        }
        state = s
        sentThisRun = false
        onRelay = []
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(state) else { return }
        try? FileManager.default.createDirectory(at: Self.stateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: Self.stateFile, options: .atomic)
    }

    // MARK: - A pass

    private func pass(store: Store, client: SpaceClient) async throws {
        let sent = store.settings.savedMarks ?? []
        let local = await localDoc(sent, now: Date().timeIntervalSince1970)
        let doc: Doc
        if local.changed || !sentThisRun {
            try await upload(local.files, client: client)
            let body = try JSONSerialization.data(withJSONObject: local.json)
            let resp = try await client.rawRequest("space/marks", method: "POST", body: body,
                                                   headers: ["Content-Type": "application/json"])
            guard (200..<300).contains(resp.status) else { throw SpaceClient.decodeError(resp) }
            doc = try JSONDecoder().decode(Doc.self, from: resp.data)
            sentThisRun = true
        } else {
            // A picture still to fetch: the whole list again, whatever its revision.
            let resp = try await client.rawRequest(local.missing ? "space/marks" : "space/marks?rev=\(state.rev)")
            guard (200..<300).contains(resp.status) else { throw SpaceClient.decodeError(resp) }
            if (try? JSONDecoder().decode(Unchanged.self, from: resp.data))?.unchanged == true { return }
            doc = try JSONDecoder().decode(Doc.self, from: resp.data)
        }
        try await apply(doc, sent: sent, local: local, store: store, client: client)
    }

    /// The list as this device has it: each 我的水印 with when it was first seen and last changed (now, if it changed
    /// since the last pass), those deleted here since, the pictures they draw and the installed kits.
    private func localDoc(_ list: [SavedMark], now: Double) async -> Local {
        var out = Local()
        var marks: [String: Any] = [:]
        var seen = Set<String>()
        for (i, m) in list.enumerated() {
            let id = m.id.uuidString
            guard let data = try? Self.encoder.encode(m), let obj = try? JSONSerialization.jsonObject(with: data) else { continue }
            let hash = Self.sha256(data)
            // New here: first in the list is the newest (the list shows the newest first).
            var k = state.marks[id] ?? State.Mark(hash: "", added: now - Double(i) * 0.001, updated: now)
            if k.hash != hash {
                if !k.hash.isEmpty { k.updated = now }
                k.hash = hash
                out.changed = true
            }
            seen.insert(id)
            marks[id] = ["added": k.added, "updated": k.updated, "saved": obj]
        }
        var removed = state.removed
        for id in state.marks.keys where !seen.contains(id) {
            removed[id] = max(removed[id] ?? 0, now)
            out.changed = true
        }
        var files: [String: String] = [:]
        for m in list {
            guard let src = m.mark.source, src.kind == .image, Self.plainName(src.id) else { continue }
            let url = MarkStore.folder.appendingPathComponent(src.id)
            guard let sha = await fileSHA(url) else {
                out.missing = true
                continue
            }
            files[src.id] = sha
            out.files[sha] = url
        }
        var kits: [String: Any] = [:]
        for kit in MarkKits.installed() {
            let dir = MarkKits.folder.appendingPathComponent(kit.id, isDirectory: true)
            var kf: [String: String] = [:]
            var whole = true
            for f in ["kit.json"] + [kit.wordmark, kit.wordmarkSmall, kit.leaf, kit.font].compactMap({ $0 }) {
                guard let sha = await fileSHA(dir.appendingPathComponent(f)) else {
                    whole = false
                    break
                }
                kf[f] = sha
                out.files[sha] = dir.appendingPathComponent(f)
            }
            guard whole else { continue }
            let hash = Self.kitHash(kf)
            var k = state.kits[kit.id] ?? State.Kit(hash: "", updated: 0)
            if k.hash != hash {
                k.hash = hash
                let stamp = (try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent("kit.json").path))?[.modificationDate] as? Date
                k.updated = (stamp ?? Date()).timeIntervalSince1970
                out.changed = true
            }
            out.kits[kit.id] = k
            kits[kit.id] = ["updated": k.updated, "files": kf]
        }
        out.json = ["marks": marks, "removed": removed, "files": files, "kits": kits]
        return out
    }

    /// Puts the relay's file for each sha256 it does not have yet.
    private func upload(_ files: [String: URL], client: SpaceClient) async throws {
        for (sha, url) in files where !onRelay.contains(sha) {
            let check = try await client.rawRequest("space/markfiles/\(sha)", headers: ["X-Check-Only": "1"])
            guard (200..<300).contains(check.status) else { throw SpaceClient.decodeError(check) }
            if (try? JSONSerialization.jsonObject(with: check.data) as? [String: Any])?["exists"] as? Bool == true {
                onRelay.insert(sha)
                continue
            }
            guard let data = try? Data(contentsOf: url), Self.sha256(data) == sha else { continue }
            let put = try await client.rawRequest("space/markfiles/\(sha)", method: "PUT", body: data,
                                                  headers: ["Content-Type": "application/octet-stream"], timeout: 120)
            guard (200..<300).contains(put.status) else { throw SpaceClient.decodeError(put) }
            onRelay.insert(sha)
        }
    }

    /// Takes the Space's list: the pictures and kits this device lacks first, then the list, newest first.
    private func apply(_ doc: Doc, sent: [SavedMark], local: Local, store: Store, client: SpaceClient) async throws {
        var entries: [(id: UUID, added: Double, updated: Double, saved: SavedMark)] = []
        for (key, e) in doc.marks {
            guard let saved = e.saved, let id = UUID(uuidString: key), saved.id == id else { continue }
            entries.append((id, e.added, e.updated, saved))
        }
        entries.sort { $0.added != $1.added ? $0.added > $1.added : $0.id.uuidString < $1.id.uuidString }

        var missing = false
        let fm = FileManager.default
        for e in entries {
            guard let src = e.saved.mark.source, src.kind == .image, Self.plainName(src.id) else { continue }
            let target = MarkStore.folder.appendingPathComponent(src.id)
            if fm.fileExists(atPath: target.path) { continue }
            guard let sha = doc.files[src.id], let data = try? await fetch(sha, client: client) else {
                missing = true
                continue
            }
            try? fm.createDirectory(at: MarkStore.folder, withIntermediateDirectories: true)
            if (try? data.write(to: target, options: .atomic)) == nil { missing = true }
        }

        var kits = local.kits
        for (id, k) in doc.kits {
            let hash = Self.kitHash(k.files)
            if local.kits[id]?.hash != hash {
                guard (try? await install(id, files: k.files, client: client)) != nil else {
                    missing = true
                    continue
                }
            }
            kits[id] = State.Kit(hash: hash, updated: k.updated)
        }

        // Changed here meanwhile: that goes up first, then this list is taken again.
        guard (store.settings.savedMarks ?? []) == sent else {
            again = true
            return
        }
        let list = entries.map(\.saved)
        if list != sent {
            applying = true
            store.settings.savedMarks = list.isEmpty ? nil : list
            applying = false
        }
        var next = State()
        next.space = state.space
        next.rev = missing ? -1 : doc.rev
        next.removed = doc.removed
        next.kits = kits
        for e in entries {
            guard let data = try? Self.encoder.encode(e.saved) else { continue }
            next.marks[e.id.uuidString] = State.Mark(hash: Self.sha256(data), added: e.added, updated: e.updated)
        }
        state = next
        save()
    }

    private func fetch(_ sha: String, client: SpaceClient) async throws -> Data {
        let resp = try await client.rawRequest("space/markfiles/\(sha)", timeout: 120)
        guard (200..<300).contains(resp.status) else { throw SpaceClient.decodeError(resp) }
        guard Self.sha256(resp.data) == sha else { throw SpaceClient.SpaceError.badResponse }
        onRelay.insert(sha)
        return resp.data
    }

    /// Fetches a kit's files into a folder of their own, then installs it as one sent from the Mac would be.
    private func install(_ id: String, files: [String: String], client: SpaceClient) async throws {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("markkit-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        for (name, sha) in files {
            guard Self.plainName(name) else { throw MarkKits.KitError.missing(name) }
            try await fetch(sha, client: client).write(to: tmp.appendingPathComponent(name))
        }
        let kit = try MarkKits.install(from: tmp)
        guard kit.id == id else { throw MarkKits.KitError.badId }
    }

    /// sha256 of a file, remembered while its size and date stay the same; nil when it is not there.
    private func fileSHA(_ url: URL) async -> String? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path),
              let stamp = a[.modificationDate] as? Date, let size = (a[.size] as? NSNumber)?.intValue else { return nil }
        if let hit = shaCache[url.path], hit.stamp == stamp, hit.size == size { return hit.sha }
        let sha = await Task.detached(priority: .utility) { () -> String? in
            (try? Data(contentsOf: url, options: .mappedIfSafe)).map(MarkSync.sha256)
        }.value
        if let sha { shaCache[url.path] = (stamp, size, sha) }
        return sha
    }

    // MARK: - Helpers

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = .sortedKeys
        return e
    }()

    nonisolated static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// A UUID that is always the same for `seed` (name-based, as version 5).
    nonisolated static func stableID(_ seed: String) -> UUID {
        var b = Array(SHA256.hash(data: Data(seed.utf8)).prefix(16))
        b[6] = (b[6] & 0x0F) | 0x50
        b[8] = (b[8] & 0x3F) | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    private nonisolated static func kitHash(_ files: [String: String]) -> String {
        sha256(Data(files.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: "\n").utf8))
    }

    /// Only plain file names, as the relay keeps them: never a path.
    private nonisolated static func plainName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 120 && !name.contains("/") && !name.hasPrefix(".") && !name.contains("..")
    }
}
