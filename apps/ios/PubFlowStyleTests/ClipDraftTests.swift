import XCTest
@testable import PubFlow

@MainActor
final class ClipDraftTests: XCTestCase {
    private var dir: URL!
    private var store: Store!
    private var pid: UUID!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-clip-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = Store(dir: dir)
        pid = store.createProject(name: "远足", items: [PItem(id: "a", w: 4, h: 3), PItem(id: "b", w: 3, h: 4),
                                                       PItem(id: "v", w: 1080, h: 1920, duration: 42.4)])
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: dir)
    }

    private var project: Project { store.project(pid)! }

    func testOlderSavesHoldPhotosAndAVideoKeepsItsLength() throws {
        let old = try JSONDecoder().decode(PItem.self, from: Data(#"{"id":"x","w":3,"h":4,"geo":{"crop":"original","rot":0,"straighten":0}}"#.utf8))
        XCTAssertFalse(old.isVideo)
        let v = try JSONDecoder().decode(PItem.self, from: JSONEncoder().encode(PItem(id: "v", w: 1080, h: 1920, duration: 42.4)))
        XCTAssertTrue(v.isVideo)
        XCTAssertEqual(v.duration, 42.4)
        XCTAssertEqual(Clip.time(42.4), "0:42")
        XCTAssertEqual(Clip.time(3725), "1:02:05")
    }

    func testAVideoMakesADraftOfItsOwnOnTheVideoPlatforms() throws {
        let ids = store.addClip(pid, video: "v", platforms: [.xhs, .dy, .sph, .mo, .xhs])
        XCTAssertEqual(ids.count, 4)
        let d = try XCTUnwrap(project.draft(of: ids[0]))
        XCTAssertEqual(d.clip, "v")
        XCTAssertNil(d.cover)
        XCTAssertEqual(d.ids, [])
        XCTAssertNil(d.style)
        XCTAssertEqual(d.posts().map(\.platform), [.xhs, .dy, .sph, .mo])
        for post in d.posts() {
            XCTAssertTrue(post.isClip)
            XCTAssertFalse(post.isVideo, "not 抖音's music video")
            XCTAssertEqual(post.clip, "v")
            XCTAssertEqual(post.ids, [])
            XCTAssertNil(Store.whyNotSend(post, in: project, blocked: false))
        }
        // A photo is not a video; nothing is made.
        XCTAssertEqual(store.addClip(pid, video: "a", platforms: [.xhs]), [])
        XCTAssertEqual(store.addClip(pid, video: "gone", platforms: [.xhs]), [])
    }

    func testPhotoDraftsLeaveVideosAndVideoPlatformsOut() throws {
        let ids = store.addPosts(pid, cid: nil, picks: [(.xhs, ["a", "v", "b"]), (.sph, ["a"]), (.mo, ["v", "b"])])
        let d = try XCTUnwrap(project.draft(of: ids[0]))
        XCTAssertNil(d.clip)
        XCTAssertEqual(d.ids, ["a", "b"])
        XCTAssertEqual(d.posts().map(\.platform), [.xhs, .mo])
        XCTAssertEqual(d.posts().map(\.ids), [["a", "b"], ["b"]])
        // 视频号 takes no photos; a 发布稿 of a video takes no photo platform it cannot fill, and 视频号 is added to it.
        XCTAssertNil(store.addTarget(pid, to: d.id, platform: .sph))
        let clip = store.addClip(pid, video: "v", platforms: [.xhs])
        let added = try XCTUnwrap(store.addTarget(pid, to: clip[0], platform: .sph))
        XCTAssertEqual(project.post(added)?.clip, "v")
        XCTAssertEqual(project.post(added)?.ids, [])
    }

    func testTheCoverIsTheDraftsAndWhatWentOutKeepsItsOwn() throws {
        let ids = store.addClip(pid, video: "v", platforms: [.xhs, .dy])
        store.updatePost(pid, ids[0]) { $0.cover = "c1" }
        XCTAssertEqual(project.draft(of: ids[0])?.cover, "c1")
        XCTAssertEqual(project.post(ids[1])?.cover, "c1", "every platform goes out with the same cover")
        // 小红书 goes out: it keeps the cover it went with; the caption and the cover changed afterwards are 抖音's.
        store.freeze(pid, ids[0], covers: true)
        store.setRecord(PubRecord(id: "j1", platforms: ["xhs": PubPlatform(state: .queued)]), post: ids[0], pid: pid)
        store.updatePost(pid, ids[1]) { p in
            p.cover = nil
            p.caption.title = "山间小湖"
        }
        XCTAssertEqual(project.post(ids[0])?.cover, "c1")
        XCTAssertEqual(project.post(ids[0])?.clip, "v")
        XCTAssertEqual(project.post(ids[0])?.caption.title, "")
        XCTAssertNil(project.post(ids[1])?.cover)
        XCTAssertEqual(project.post(ids[1])?.caption.title, "山间小湖")
        // A cover is never set on a 发布稿 of photos.
        let photos = store.addPosts(pid, cid: nil, picks: [(.xhs, ["a"])])
        store.updatePost(pid, photos[0]) { $0.cover = "c2" }
        XCTAssertNil(project.draft(of: photos[0])?.cover)
    }

    func testWithCoversOffWhatGoesOutHasNone() throws {
        XCTAssertFalse(Clip.covers, "covers are back on: check each platform's cover step on its real page first")
        let ids = store.addClip(pid, video: "v", platforms: [.xhs, .dy])
        store.updatePost(pid, ids[0]) { $0.cover = "c1" }
        // 发布 reads the 发布稿 before its record is set, so as the draft is: no cover goes out with it.
        XCTAssertNil(Clip.sentCover(try XCTUnwrap(project.post(ids[0]))))
        store.freeze(pid, ids[0])
        store.setRecord(PubRecord(id: "j1", platforms: ["xhs": PubPlatform(state: .queued)]), post: ids[0], pid: pid)
        XCTAssertNil(project.post(ids[0])?.cover, "what went out says it had a cover")
        XCTAssertEqual(project.draft(of: ids[0])?.cover, "c1", "the picked cover is kept for when covers come back")
    }

    func testWhatCannotGoOut() throws {
        let ids = store.addClip(pid, video: "v", platforms: [.xhs, .mo])
        var p = project
        p.items.removeAll { $0.id == "v" }
        XCTAssertEqual(Store.whyNotSend(project.post(ids[0])!, in: p, blocked: false), "视频已不在项目里")
        var mo = try XCTUnwrap(project.post(ids[1]))
        mo.records = [PubRecord(id: "j1", platforms: ["mo": PubPlatform(state: .ready)])]
        XCTAssertEqual(Store.whyNotSend(mo, in: project, blocked: false), "朋友圈的文案已复制；要再发，请先创建副本")
        let sph = Post(cid: nil, platform: .sph, ids: ["a"], aspect: .original, caption: Caption())
        XCTAssertEqual(Store.whyNotSend(sph, in: project, blocked: false), "视频号只发视频")
    }

    func testSavedAndReadBack() throws {
        let ids = store.addClip(pid, video: "v", platforms: [.sph, .xhs])
        store.updatePost(pid, ids[0]) { $0.cover = "c1" }
        XCTAssertTrue(store.flush())
        let again = Store(dir: dir)
        let d = try XCTUnwrap(again.project(pid)?.draft(of: ids[0]))
        XCTAssertEqual(d.clip, "v")
        XCTAssertEqual(d.cover, "c1")
        XCTAssertEqual(d.posts().map(\.platform), [.xhs, .sph])
        XCTAssertEqual(again.project(pid)?.item("v")?.duration, 42.4)
    }

    func testPhotosOnlyWhereALookIsDrawn() throws {
        let cid = store.addCollection(pid, name: "小路", ids: ["a", "v"])
        XCTAssertEqual(project.collection(cid)?.ids, ["a"])
        XCTAssertEqual(store.add(["v", "b"], to: cid, in: pid), ["b"])
        let ids = store.addPosts(pid, cid: nil, picks: [(.xhs, ["a"])])
        store.updatePost(pid, ids[0]) { $0.ids = ["a", "v"] }
        XCTAssertEqual(Store.whyNotSend(project.post(ids[0])!, in: project, blocked: false), "小红书的照片里混着视频，先在选图里去掉")
    }

    func testAVideoDraftSharesNoLook() throws {
        let photos = store.addPosts(pid, cid: nil, picks: [(.xhs, ["a"])])
        store.updateDraft(pid, photos[0]) { $0.ownStyle = nil }
        var look = FrameStyle.preset(.white)
        look.manual.location = "共青森林公园"
        store.update(pid) { p in _ = p.putLook(look, looks: nil, places: nil, on: photos[0]) }
        let clip = store.addClip(pid, video: "v", platforms: [.xhs])
        let d = try XCTUnwrap(project.draft(of: clip[0]))
        XCTAssertFalse(d.sharesLook)
        XCTAssertEqual(project.sharingDraft(cid: nil)?.draftID, project.draft(of: photos[0])?.id)
        store.update(pid) { p in _ = p.putLook(FrameStyle.preset(.black), looks: nil, places: nil, on: photos[0]) }
        XCTAssertNil(project.draft(of: clip[0])?.style)
    }

    func testWhatTheMacIsTold() {
        XCTAssertEqual(PublishRun.clipPlatform(cover: false) as NSDictionary, ["mode": "video", "video": "video.mp4"] as NSDictionary)
        XCTAssertEqual(PublishRun.clipPlatform(cover: true) as NSDictionary,
                       ["mode": "video", "video": "video.mp4", "cover": "cover.jpg"] as NSDictionary)
    }
}
