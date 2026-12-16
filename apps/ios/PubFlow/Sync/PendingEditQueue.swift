import Foundation

/// One durable pending remote mutation waiting to be confirmed by the authoritative origin device.
/// Persisted atomically to `pending-edits.json` so edits made during an origin exit/sleep/disconnect
/// window are never silently lost across retries or app restarts.
struct PendingEdit: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var projectID: UUID
    /// Coalescing key within a project (e.g. `stars:<itemID>`, `flag:<itemID>`, `edit:<itemID>`,
    /// `rename`, `coll:<cid>`, `draft:<did>`, or `snapshot`).
    var key: String
    /// Rotated on every coalesced overwrite so an in-flight ACK for an older value never erases a newer edit.
    var revisionTag: UUID
    var baseRevision: Int
    var patch: ProjectPatch
    var createdAt: Date
    var updatedAt: Date
    /// Marked `true` once delivery fails/stalls (or when reloaded on cold launch), driving the honest
    /// "有 N 项修改待同步" status indicator without flashing during normal < 1s online edits.
    var deferred: Bool
}

/// Durable, coalescing per-project queue backed by `pending-edits.json`.
struct PendingEditQueue: Sendable {
    private(set) var entries: [PendingEdit] = []
    let fileURL: URL?

    init(fileURL: URL?) {
        self.fileURL = fileURL
        if let fileURL {
            self.entries = Self.load(from: fileURL)
            // Any unconfirmed edit surviving an app restart must surface immediately as pending.
            if !self.entries.isEmpty {
                var changed = false
                for i in self.entries.indices where !self.entries[i].deferred {
                    self.entries[i].deferred = true
                    changed = true
                }
                if changed { save() }
            }
        }
    }

    var isEmpty: Bool { entries.isEmpty }

    func entries(for projectID: UUID) -> [PendingEdit] {
        entries.filter { $0.projectID == projectID }
    }

    func deferredCount(for projectID: UUID) -> Int {
        entries.reduce(0) { $0 + (($1.projectID == projectID && $1.deferred) ? 1 : 0) }
    }

    func totalCount(for projectID: UUID) -> Int {
        entries.reduce(0) { $0 + ($1.projectID == projectID ? 1 : 0) }
    }

    func projectIDsWithPending() -> [UUID] {
        var seen = Set<UUID>()
        var out: [UUID] = []
        for e in entries where seen.insert(e.projectID).inserted {
            out.append(e.projectID)
        }
        return out
    }

    /// Extracts minimal structured patches between `before` and `after`, coalesces them into the
    /// durable queue, and saves `pending-edits.json` atomically.
    @discardableResult
    mutating func record(before: Project, after: Project) -> [PendingEdit] {
        let pid = after.id
        let baseRev = after.origin?.revision ?? before.origin?.revision ?? 0
        let ops = Self.extractPatches(before: before, after: after)
        guard !ops.isEmpty else { return [] }
        let now = Date()
        let existingForProject = entries.filter { $0.projectID == pid }
        let hadSnapshot = existingForProject.contains { $0.key == "snapshot" }
        let incomingSnapshot = ops.contains { $0.key == "snapshot" }

        if hadSnapshot || incomingSnapshot {
            let wasDeferred = existingForProject.contains(where: \.deferred)
            let created = existingForProject.map(\.createdAt).min() ?? now
            entries.removeAll { $0.projectID == pid }
            let item = PendingEdit(
                id: UUID(),
                projectID: pid,
                key: "snapshot",
                revisionTag: UUID(),
                baseRevision: baseRev,
                patch: Self.snapshotPatch(after),
                createdAt: created,
                updatedAt: now,
                deferred: wasDeferred
            )
            entries.append(item)
            save()
            return [item]
        }

        var recorded: [PendingEdit] = []
        for (key, patch) in ops {
            if let idx = entries.firstIndex(where: { $0.projectID == pid && $0.key == key }) {
                entries[idx].patch = patch
                entries[idx].baseRevision = baseRev
                entries[idx].revisionTag = UUID()
                entries[idx].updatedAt = now
                recorded.append(entries[idx])
            } else {
                let item = PendingEdit(
                    id: UUID(),
                    projectID: pid,
                    key: key,
                    revisionTag: UUID(),
                    baseRevision: baseRev,
                    patch: patch,
                    createdAt: now,
                    updatedAt: now,
                    deferred: false
                )
                entries.append(item)
                recorded.append(item)
            }
        }
        save()
        return recorded
    }

    mutating func markDeferred(projectID: UUID) {
        var changed = false
        for i in entries.indices where entries[i].projectID == projectID && !entries[i].deferred {
            entries[i].deferred = true
            changed = true
        }
        if changed { save() }
    }

    mutating func markDeferred(id: UUID) {
        if let i = entries.firstIndex(where: { $0.id == id }), !entries[i].deferred {
            entries[i].deferred = true
            save()
        }
    }

    /// Removes the entry only if its `revisionTag` still matches the version that was acknowledged.
    @discardableResult
    mutating func removeIfMatching(projectID: UUID, key: String, revisionTag: UUID) -> Bool {
        guard let i = entries.firstIndex(where: { $0.projectID == projectID && $0.key == key && $0.revisionTag == revisionTag }) else {
            return false
        }
        entries.remove(at: i)
        save()
        return true
    }

    mutating func removeAll(for projectID: UUID) {
        let beforeCount = entries.count
        entries.removeAll { $0.projectID == projectID }
        if entries.count != beforeCount { save() }
    }

    mutating func clearAll() {
        entries.removeAll()
        if let fileURL {
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    /// Re-applies all pending edits for `project.id` on top of a freshly fetched catalog so periodic
    /// server refreshes never wipe out local unconfirmed ratings, flags, edits, or drafts.
    func apply(to project: inout Project) {
        let mine = entries.filter { $0.projectID == project.id }.sorted { $0.createdAt < $1.createdAt }
        guard !mine.isEmpty else { return }
        for e in mine {
            Self.applyPatch(e.patch, to: &project)
        }
    }

    // MARK: - Patch Extraction & Application

    static func snapshotPatch(_ after: Project) -> ProjectPatch {
        var clean = after
        clean.origin = nil
        return ProjectPatch(op: "snapshot", projectSnapshot: clean)
    }

    static func extractPatches(before: Project, after: Project) -> [(key: String, patch: ProjectPatch)] {
        guard before != after else { return [] }
        // Structural item additions/removals/reordering or suggestion changes use a full snapshot.
        if before.items.map(\.id) != after.items.map(\.id) || before.suggestions != after.suggestions {
            return [("snapshot", snapshotPatch(after))]
        }
        // Collection reordering uses a full snapshot.
        let beforeCollIDs = before.collections.map(\.id)
        let afterCollIDs = after.collections.map(\.id)
        let sharedCollBefore = beforeCollIDs.filter { afterCollIDs.contains($0) }
        let sharedCollAfter = afterCollIDs.filter { beforeCollIDs.contains($0) }
        if sharedCollBefore != sharedCollAfter {
            return [("snapshot", snapshotPatch(after))]
        }

        var ops: [(key: String, patch: ProjectPatch)] = []
        if before.name != after.name {
            ops.append(("rename", ProjectPatch(op: "rename", name: after.name)))
        }

        for idx in after.items.indices {
            let b = before.items[idx]
            let a = after.items[idx]
            if b.flag != a.flag {
                ops.append(("flag:\(a.id)", ProjectPatch(op: "flag", ids: [a.id], flag: a.flag == true)))
            }
            if b.rating != a.rating {
                ops.append(("stars:\(a.id)", ProjectPatch(op: "stars", ids: [a.id], stars: a.rating ?? 0)))
            }
            if b.geo != a.geo || b.adjust != a.adjust {
                // Reverting adjust back to nil uses snapshot so legacy build-60 origins also clear it cleanly.
                if b.adjust != nil && a.adjust == nil {
                    return [("snapshot", snapshotPatch(after))]
                }
                ops.append(("edit:\(a.id)", ProjectPatch(op: "edit_item", itemID: a.id, geo: a.geo, adjust: a.adjust)))
            }
        }

        let bColls = Dictionary(uniqueKeysWithValues: before.collections.map { ($0.id, $0) })
        let aColls = Dictionary(uniqueKeysWithValues: after.collections.map { ($0.id, $0) })
        for cid in beforeCollIDs where aColls[cid] == nil {
            ops.append(("coll:\(cid.uuidString)", ProjectPatch(op: "delete_collection", collectionID: cid)))
        }
        for c in after.collections {
            if bColls[c.id] != c {
                ops.append(("coll:\(c.id.uuidString)", ProjectPatch(op: "upsert_collection", collection: c)))
            }
        }

        let bDrafts = Dictionary(uniqueKeysWithValues: before.drafts.map { ($0.id, $0) })
        let aDrafts = Dictionary(uniqueKeysWithValues: after.drafts.map { ($0.id, $0) })
        for d in before.drafts where aDrafts[d.id] == nil {
            ops.append(("draft:\(d.id.uuidString)", ProjectPatch(op: "delete_draft", draftID: d.id)))
        }
        for d in after.drafts {
            if bDrafts[d.id] != d {
                ops.append(("draft:\(d.id.uuidString)", ProjectPatch(op: "upsert_draft", draft: d)))
            }
        }

        if ops.isEmpty {
            return [("snapshot", snapshotPatch(after))]
        }
        return ops
    }

    static func applyPatch(_ patch: ProjectPatch, to p: inout Project) {
        if let snap = patch.projectSnapshot {
            let keepOrigin = p.origin
            let remoteByID = Dictionary(uniqueKeysWithValues: p.items.map { ($0.id, $0.remote) })
            p.name = snap.name
            var merged: [PItem] = []
            merged.reserveCapacity(snap.items.count)
            for var it in snap.items {
                if let r = remoteByID[it.id], it.remote == nil { it.remote = r }
                merged.append(it)
            }
            if !merged.isEmpty || snap.items.isEmpty {
                p.items = merged
            }
            p.collections = snap.collections
            p.suggestions = snap.suggestions
            p.drafts = snap.drafts
            p.origin = keepOrigin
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

    // MARK: - Persistence

    func save() {
        guard let fileURL else { return }
        if entries.isEmpty {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }

    static func load(from fileURL: URL) -> [PendingEdit] {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([PendingEdit].self, from: data) else {
            return []
        }
        return list
    }
}
