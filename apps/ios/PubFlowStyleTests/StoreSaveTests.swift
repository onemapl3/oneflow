import XCTest
@testable import PubFlow

@MainActor
final class StoreSaveTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-store-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    private func file(_ name: String) -> URL { dir.appendingPathComponent(name) }

    private func names(_ prefix: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix(prefix) }
    }

    func testNothingThereIsANewLibrary() {
        let s = Store(dir: dir)
        XCTAssertNil(s.blocked)
        XCTAssertTrue(s.flush())
        XCTAssertTrue(FileManager.default.fileExists(atPath: file("projects.json").path))
    }

    func testAFileThatCannotBeReadIsNotWrittenOver() throws {
        // A folder where the file is: there, and not readable as a file.
        try FileManager.default.createDirectory(at: file("projects.json"), withIntermediateDirectories: true)
        let s = Store(dir: dir)
        XCTAssertEqual(s.blocked, .unreadable)
        XCTAssertFalse(s.flush())
        var folder: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: file("projects.json").path, isDirectory: &folder))
        XCTAssertTrue(folder.boolValue)
    }

    func testAFileThisVersionCannotReadIsKept() throws {
        let junk = Data("{ not projects".utf8)
        try junk.write(to: file("projects.json"))
        let s = Store(dir: dir)
        XCTAssertEqual(s.blocked, .unreadable)
        XCTAssertFalse(s.flush())
        XCTAssertEqual(try Data(contentsOf: file("projects.json")), junk)
        XCTAssertEqual(names("projects-unreadable-").count, 1)
    }

    func testSettingsThatCannotBeReadAreNotWrittenOver() throws {
        let junk = Data("{ not settings".utf8)
        try junk.write(to: file("settings.json"))
        let s = Store(dir: dir)
        XCTAssertEqual(s.blocked, .unreadable)
        s.settings.keepOutputs.toggle()
        XCTAssertEqual(try Data(contentsOf: file("settings.json")), junk)
    }

    private func oldSave() throws -> Data {
        var c = PCollection(name: "松树林")
        c.ids = ["a", "b"]
        c.look = .white
        let post = Post(cid: c.id, platform: .xhs, ids: ["a", "b"], aspect: .original, caption: Caption(title: "松树林", body: "秋天"))
        let p = Project(name: "郊游", items: [PItem(id: "a", w: 3, h: 4), PItem(id: "b", w: 3, h: 4)], collections: [c], posts: [post])
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode([p])) as? [[String: Any]])
        json[0]["drafts"] = nil
        return try JSONSerialization.data(withJSONObject: json)
    }

    private func settingsSaved() throws -> AppSettings {
        try JSONDecoder().decode(AppSettings.self, from: Data(contentsOf: file("settings.json")))
    }

    func testAnOldSaveIsKeptAsideCheckedAndWritten() throws {
        let old = try oldSave()
        try old.write(to: file("projects.json"))
        let s = Store(dir: dir)
        XCTAssertNil(s.blocked)
        XCTAssertEqual(s.projects.first?.drafts.count, 1)
        XCTAssertEqual(s.projects.first?.drafts.first?.style?.template, .white, "the collection's look moved onto the post")
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file("projects.json"))) as? [[String: Any]])
        XCTAssertNotNil(saved.first?["drafts"])
        let kept = try XCTUnwrap(names("projects-before-drafts-").first)
        XCTAssertEqual(try Data(contentsOf: file(kept)), old)
        XCTAssertTrue(try settingsSaved().done?.contains(Store.stylesOnPostsKey) == true)
    }

    /// The file as it was cannot be kept aside: nothing is written, nothing marked done, so the next start does it all.
    func testAnOldSaveThatCannotBeKeptAsideIsNotWritten() throws {
        let old = try oldSave()
        try old.write(to: file("projects.json"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try Data("taken".utf8).write(to: file("projects-before-drafts-\(Store.stamp(now)).json"))
        let s = Store(dir: dir, now: now)
        XCTAssertEqual(s.blocked, .upgrade)
        XCTAssertEqual(try Data(contentsOf: file("projects.json")), old)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file("settings.json").path))
        XCTAssertFalse(s.settings.done?.contains(Store.stylesOnPostsKey) ?? false)
        XCTAssertFalse(s.flush())
    }

    /// Saved by this version, then by an older one (posts only): the 地点 comes back from beside the file.
    func testPlaceComesBackAfterAnOlderVersionSaved() throws {
        let s = Store(dir: dir)
        var x = Post(cid: nil, platform: .xhs, ids: ["a"], aspect: .original, caption: Caption(title: "松树林"))
        x.style = .preset(.white)
        var d = DraftMigration.alone(x)
        d.place = "城市森林公园"
        s.addImported(Project(name: "郊游", items: [PItem(id: "a", w: 3, h: 4)], drafts: [d]))
        XCTAssertTrue(s.flush())
        XCTAssertEqual(Store.readPlaces(file(Store.placesFile)).first?.place, "城市森林公园")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file("projects.json"))) as? [[String: Any]])
        json[0]["drafts"] = nil
        try JSONSerialization.data(withJSONObject: json).write(to: file("projects.json"))
        let again = Store(dir: dir)
        XCTAssertNil(again.blocked)
        XCTAssertEqual(again.projects.first?.drafts.first?.place, "城市森林公园")
        XCTAssertEqual(again.projects.first?.drafts.first?.targets.map(\.id), [x.id])
    }

    /// A 发布稿 with 小红书 sent and 抖音 not, and one with nothing sent.
    private func twoDrafts(_ s: Store) throws -> (pid: UUID, mixed: Draft, unsent: Draft) {
        var x = Post(cid: nil, platform: .xhs, ids: ["a"], aspect: .original, caption: Caption(title: "松树林"))
        x.style = .preset(.white)
        var y = x
        y.id = UUID()
        y.platform = .dy
        var mixed = try XCTUnwrap(DraftMigration.drafts(from: [x, y]).drafts.first)
        XCTAssertEqual(mixed.targets.count, 2)
        mixed.targets[0].sent = mixed.post(mixed.targets[0])
        mixed.targets[0].records = [PubRecord(id: "j1", platforms: ["xhs": PubPlatform(state: .done)])]
        var z = x
        z.id = UUID()
        let unsent = DraftMigration.alone(z)
        let p = Project(name: "郊游", items: [PItem(id: "a", w: 3, h: 4)], drafts: [mixed, unsent])
        s.addImported(p)
        return (p.id, mixed, unsent)
    }

    func testRemoveOnlyCollectionMembersAndKeepProjectPhotos() throws {
        let store = Store(dir: dir)
        let photos = ["cover", "middle", "last", "extra"]
        let pid = store.createProject(name: "远足", items: photos.map { PItem(id: $0, w: 3, h: 4) })
        let cid = store.addCollection(pid, name: "公路", ids: ["cover", "middle", "last"])
        let other = store.addCollection(pid, name: "风景", ids: photos)
        let targets = [DraftTarget(platform: .xhs, picks: photos), DraftTarget(platform: .dy, picks: ["middle", "last"])]
        store.update(pid) { $0.drafts = [Draft(cid: cid, ids: photos, caption: Caption(), targets: targets)] }
        XCTAssertEqual(store.project(pid)?.posts(of: cid).first { $0.platform == .xhs }?.ids, photos)
        store.remove(["middle"], from: cid, in: pid)
        XCTAssertEqual(store.project(pid)?.collection(cid)?.ids, ["cover", "last"])
        XCTAssertEqual(store.project(pid)?.posts(of: cid).first { $0.platform == .dy }?.ids, ["last"])
        store.remove(["cover", "last", "extra"], from: cid, in: pid)
        XCTAssertTrue(store.flush())
        let saved = try XCTUnwrap(Store(dir: dir).project(pid))
        XCTAssertEqual(saved.collection(cid)?.ids, [])
        XCTAssertEqual(saved.collection(other)?.ids, photos)
        XCTAssertEqual(saved.items.map(\.id), photos)
        XCTAssertEqual(saved.posts(of: cid).first { $0.platform == .xhs }?.ids, ["extra"])
    }

    func testCollectionUndoRestoresOrderAndDraftPicksAcrossDevices() throws {
        let store = Store(dir: dir)
        let photos = ["cover", "middle", "last"]
        let collection = PCollection(name: "公路", ids: photos)
        let sent = DraftTarget(platform: .dy, picks: ["cover"], records: [PubRecord(id: "published", platforms: ["dy": PubPlatform(state: .done)])])
        let draft = Draft(cid: collection.id, ids: photos, caption: Caption(), targets: [sent, DraftTarget(platform: .xhs, picks: ["middle", "last"])])
        var origin = Project(name: "远足", items: photos.map { PItem(id: $0, w: 3, h: 4) }, collections: [collection], drafts: [draft])
        var remote = origin
        remote.origin = RemoteOrigin(memberID: "test", deviceName: "Mac", deviceKind: "macbook", publisherID: nil, revision: 1, thumbBundles: 0)
        store.upsertRemoteProject(remote)
        store.onRemoteProjectMutated = { before, after in
            for change in PendingEditQueue.extractPatches(before: before, after: after) {
                PendingEditQueue.applyPatch(change.patch, to: &origin)
            }
        }
        store.canMutateRemote = { _ in false }
        XCTAssertNil(store.remove(photos, from: collection.id, in: remote.id))
        XCTAssertEqual(store.project(remote.id)?.collections, [collection])
        store.canMutateRemote = { _ in true }
        let removal = try XCTUnwrap(store.remove(["cover", "last"], from: collection.id, in: remote.id))
        XCTAssertEqual(origin.collection(collection.id)?.ids, ["middle"])
        XCTAssertEqual(origin.drafts.first?.ids, ["cover", "middle"])
        XCTAssertEqual(origin.drafts.first?.target(on: .xhs)?.picks, ["middle"])
        XCTAssertEqual(origin.drafts.first?.target(on: .dy), sent)
        store.setStars(4, for: ["middle"], in: remote.id)
        store.putBack(removal)
        XCTAssertEqual(origin.collections, [collection])
        XCTAssertEqual(origin.drafts, [draft])
        XCTAssertEqual(origin.item("middle")?.rating, 4)
        XCTAssertEqual(origin.items.map(\.id), photos)
    }

    func testSelectingDraftsDeletesOnlyWhatWasNeverSent() throws {
        let s = Store(dir: dir)
        let (pid, mixed, unsent) = try twoDrafts(s)
        let r = s.deletePosts(pid, [mixed.id, unsent.id], unsentOnly: true)
        XCTAssertEqual(s.project(pid)?.drafts.map(\.id), [mixed.id])
        XCTAssertEqual(s.project(pid)?.drafts.first?.targets.map(\.platform), [.xhs])
        XCTAssertEqual(s.project(pid)?.drafts.first?.targets.first?.records.first?.id, "j1", "what went out keeps its record")
        s.putBack(r)
        XCTAssertEqual(s.project(pid)?.drafts.map(\.id), [mixed.id, unsent.id])
        XCTAssertEqual(s.project(pid)?.drafts.first?.targets.map(\.platform), [.xhs, .dy])
        // Not 全选草稿: the whole 发布稿, what went out too.
        s.deletePosts(pid, [mixed.id])
        XCTAssertEqual(s.project(pid)?.drafts.map(\.id), [unsent.id])
    }

    /// 撤销 puts back what went and nothing else: a platform kept because it was set for a time and is out meanwhile
    /// stays out.
    func testPutBackLeavesWhatWasKept() throws {
        let s = Store(dir: dir)
        let (pid, mixed, _) = try twoDrafts(s)
        s.update(pid) { $0.drafts[0].targets[0].records = [PubRecord(id: "j2", platforms: ["xhs": PubPlatform(state: .scheduled)])] }
        let r = s.deletePosts(pid, [mixed.id])
        XCTAssertEqual(r.kept, 1)
        XCTAssertEqual(s.project(pid)?.drafts.first?.targets.map(\.platform), [.xhs])
        s.update(pid) { $0.drafts[0].targets[0].records = [PubRecord(id: "j2", platforms: ["xhs": PubPlatform(state: .done)])] }
        s.putBack(r)
        let back = try XCTUnwrap(s.project(pid)?.drafts.first)
        XCTAssertEqual(back.targets.map(\.platform), [.xhs, .dy])
        XCTAssertEqual(back.targets[0].records.first?.state(.xhs)?.state, .done, "撤销 set the kept platform back to 定时发布")
    }
}
