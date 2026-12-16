import XCTest
@testable import PubFlow

@MainActor
final class MusicDraftTests: XCTestCase {
    private let ids = (1...6).map { "p\($0)" }

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-mv2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func items(landscape: Set<String> = []) -> [PItem] {
        ids.map { landscape.contains($0) ? PItem(id: $0, w: 4, h: 3) : PItem(id: $0, w: 3, h: 4) }
    }

    func testADouyinVideoBecomesADraftOfItsOwn() throws {
        var e = VideoEdit.fresh(song: nil)
        e.perPhoto = 2
        e.skip = ["p2"]
        e.photoSeconds = ["p3": 4]
        let xhs = DraftTarget(platform: .xhs, picks: ids)
        var dy = DraftTarget(platform: .dy, picks: Array(ids.prefix(5)))
        dy.video = true
        dy.records = [PubRecord(id: "job1")]
        var d = Draft(cid: nil, ids: ids, caption: Caption(note: "", title: "小路", body: "秋天", tags: ["胶片"]), style: nil, targets: [xhs, dy])
        d.videoEdit = e
        d.place = "草地"
        let p = Project(name: "远足", items: items(), drafts: [d])
        let (made, moved) = Store.musicDrafts(p)
        XCTAssertTrue(moved)
        XCTAssertTrue(Store.targetsKept(p, made))
        XCTAssertEqual(made.drafts.count, 2)
        let photos = made.drafts[0], video = made.drafts[1]
        XCTAssertEqual(photos.id, d.id)
        XCTAssertEqual(photos.targets.map(\.platform), [.xhs])
        XCTAssertNil(photos.videoEdit)
        XCTAssertTrue(video.isMusic)
        XCTAssertEqual(video.targets.map(\.id), [dy.id])
        XCTAssertEqual(video.targets[0].records.map(\.id), ["job1"])
        XCTAssertNil(video.targets[0].video)
        XCTAssertEqual(video.caption.title, "小路")
        XCTAssertEqual(video.place, "草地")
        let slides = try XCTUnwrap(video.videoEdit?.slides)
        // 抖音's five photos less the one left out.
        XCTAssertEqual(slides.map(\.photo), ["p1", "p3", "p4", "p5"])
        XCTAssertEqual(video.videoEdit?.perPhoto, 2)
        XCTAssertEqual(video.videoEdit?.aspect, .r9x16)
        XCTAssertNil(video.videoEdit?.skip)
        XCTAssertEqual(video.ids, ["p1", "p3", "p4", "p5"])
        // The same timetable as before the move.
        let before = VideoTimeline.make(ids: d.shown(dy), edit: e, beat: nil)
        let after = VideoTimeline.make(ids: video.ids, edit: try XCTUnwrap(video.videoEdit), beat: nil)
        XCTAssertEqual(before.clips.map(\.t1), after.clips.map(\.t1))
        // It goes out as a video on every platform it has, all its photos.
        let post = video.post(video.targets[0])
        XCTAssertTrue(post.isVideo)
        XCTAssertEqual(post.ids, video.ids)
        // A 发布稿 of a 抖音 video alone is moved in place.
        let alone = Draft(cid: nil, ids: ids, caption: Caption(), style: nil, targets: [dy])
        let (one, _) = Store.musicDrafts(Project(name: "x", items: items(), drafts: [alone]))
        XCTAssertEqual(one.drafts.map(\.id), [alone.id])
        XCTAssertTrue(one.drafts[0].isMusic)
        // Nothing to move: nothing changes.
        let (same, none) = Store.musicDrafts(made)
        XCTAssertFalse(none)
        XCTAssertEqual(same, made)
    }

    /// Opened by this version, a save with a 抖音 video is moved once and written, the file as it was kept beside it.
    func testTheMoveIsWrittenOnceWithTheOldFileKept() throws {
        let dir = try tempDir()
        var dy = DraftTarget(platform: .dy, picks: ids)
        dy.video = true
        let d = Draft(cid: nil, ids: ids, caption: Caption(), style: nil, targets: [DraftTarget(platform: .mo, picks: ids), dy])
        let s = Store(dir: dir)
        s.addImported(Project(name: "郊游", items: items(), drafts: [d]))
        XCTAssertTrue(s.flush())
        let again = Store(dir: dir)
        XCTAssertNil(again.blocked)
        let drafts = try XCTUnwrap(again.projects.first?.drafts)
        XCTAssertEqual(drafts.map(\.isMusic), [false, true])
        let kept = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("projects-before-") }
        XCTAssertEqual(kept.count, 1)
        // Written: opened again, nothing is moved again.
        let third = Store(dir: dir)
        XCTAssertEqual(third.projects.first?.drafts.map(\.isMusic), [false, true])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("projects-before-") }.count, 1)
    }

    func testAMusicVideoComesBackAfterAnOlderVersionSaved() throws {
        let dir = try tempDir()
        let s = Store(dir: dir)
        s.addImported(Project(name: "郊游", items: items()))
        let pid = try XCTUnwrap(s.projects.first?.id)
        let first = try XCTUnwrap(s.addMusicVideo(pid, cid: nil, photos: ["p4", "p2", "p4"], song: nil))
        s.updateDraft(pid, first) { $0.cover = "p2" }
        let made = try XCTUnwrap(s.projects.first?.draft(of: first))
        XCTAssertTrue(s.flush())
        let projects = dir.appendingPathComponent("projects.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: projects)) as? [[String: Any]])
        var drafts = try XCTUnwrap(json[0]["drafts"] as? [[String: Any]])
        drafts[0]["music"] = nil
        drafts[0]["cover"] = nil
        var edit = try XCTUnwrap(drafts[0]["videoEdit"] as? [String: Any])
        edit["slides"] = nil
        edit["aspect"] = nil
        drafts[0]["videoEdit"] = edit
        json[0]["drafts"] = drafts
        try JSONSerialization.data(withJSONObject: json).write(to: projects)
        let again = Store(dir: dir)
        let back = try XCTUnwrap(again.projects.first?.draft(of: first))
        XCTAssertTrue(back.isMusic)
        XCTAssertEqual(back.videoEdit, made.videoEdit)
        XCTAssertEqual(back.cover, "p2")
        XCTAssertEqual(back.ids, ["p4", "p2"])
    }

    /// 制作音乐视频: the photos in order (a photo twice is two slides), the 画幅 the photos' direction asks for, every
    /// platform that takes a video; each goes out as a video, all its photos, 视频号 and 朋友圈 too.
    func testANewMusicVideoGoesToEveryPlatform() throws {
        let dir = try tempDir()
        let s = Store(dir: dir)
        let more = (7...12).map { PItem(id: "p\($0)", w: 3, h: 4) }
        s.addImported(Project(name: "郊游", items: items(landscape: ["p1", "p2", "p3", "p4"]) + more))
        let pid = try XCTUnwrap(s.projects.first?.id)
        let first = try XCTUnwrap(s.addMusicVideo(pid, cid: nil, photos: ["p1", "p2", "p3", "p4", "p5", "p1"], song: nil))
        let d = try XCTUnwrap(s.projects.first?.draft(of: first))
        XCTAssertEqual(d.targets.map(\.platform), Platform.video)
        XCTAssertEqual(d.videoEdit?.slides?.map(\.photo), ["p1", "p2", "p3", "p4", "p5", "p1"])
        XCTAssertEqual(d.videoEdit?.aspect, .r16x9, "four landscapes of six")
        XCTAssertEqual(d.videoEdit?.look, .clean)
        XCTAssertEqual(d.ids, ["p1", "p2", "p3", "p4", "p5"])
        for t in d.targets {
            let post = d.post(t)
            XCTAssertTrue(post.isVideo, "\(t.platform)")
            XCTAssertEqual(post.ids, d.ids)
            XCTAssertNil(Store.whyNotSend(post, in: s.projects[0], blocked: false), "\(t.platform)")
        }
        // Mostly portraits: 9:16.
        let tall = try XCTUnwrap(s.addMusicVideo(pid, cid: nil, photos: (5...12).map { "p\($0)" }, song: nil))
        XCTAssertEqual(s.projects.first?.draft(of: tall)?.videoEdit?.aspect, .r9x16)
        // Changed in the editor (a photo added): the 发布稿's photos follow, on every platform.
        let mo = try XCTUnwrap(d.target(on: .mo)?.id)
        s.updatePost(pid, mo) { p in p.videoEdit?.slides?.append(VideoSlide(photo: "p9")) }
        let after = try XCTUnwrap(s.projects.first?.draft(of: first))
        XCTAssertEqual(after.ids.last, "p9")
        // Its platforms pick no photos: an older version of the app finds nothing to send as photos.
        XCTAssertTrue(after.targets.allSatisfy { $0.picks.isEmpty })
        // Another platform added later sends the video too.
        s.updateDraft(pid, first) { $0.targets.removeAll { $0.platform == .sph } }
        let sph = try XCTUnwrap(s.addTarget(pid, to: first, platform: .sph))
        XCTAssertTrue(try XCTUnwrap(s.projects.first?.post(sph)).isVideo)
    }

    func testAPhotoTakenOutOfTheProjectLeavesTheVideo() throws {
        let dir = try tempDir()
        let s = Store(dir: dir)
        s.addImported(Project(name: "郊游", items: items()))
        let pid = try XCTUnwrap(s.projects.first?.id)
        let first = try XCTUnwrap(s.addMusicVideo(pid, cid: nil, photos: ["p1", "p2", "p1"], song: nil))
        s.removeItems(["p1"], from: pid)
        let d = try XCTUnwrap(s.projects.first?.draft(of: first))
        XCTAssertEqual(d.videoEdit?.slides?.map(\.photo), ["p2"])
        XCTAssertEqual(d.ids, ["p2"])
        // One that still names a photo gone (an older save): held back, though the draft's photos look fine.
        var post = d.post(d.targets[0])
        post.videoEdit?.slides?.append(VideoSlide(photo: "gone"))
        XCTAssertEqual(Store.whyNotSend(post, in: s.projects[0], blocked: false), "视频里有 1 张照片已不在项目里")
    }

    func testWhatWentOutComesBackAfterAnOlderVersionSaved() throws {
        let dir = try tempDir()
        let s = Store(dir: dir)
        s.addImported(Project(name: "郊游", items: items()))
        let pid = try XCTUnwrap(s.projects.first?.id)
        let first = try XCTUnwrap(s.addMusicVideo(pid, cid: nil, photos: ["p3", "p1"], song: nil))
        s.freeze(pid, first)
        s.setRecord(PubRecord(id: "job1", platforms: ["xhs": PubPlatform(state: .done)]), post: first, pid: pid)
        let sent = try XCTUnwrap(s.projects.first?.draft(of: first)?.target(first)?.sent?.videoEdit)
        XCTAssertEqual(sent.slides?.map(\.photo), ["p3", "p1"])
        XCTAssertTrue(s.flush())
        // The older version: what went out without its photos and 画幅, the draft no longer a music video.
        let projects = dir.appendingPathComponent("projects.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: projects)) as? [[String: Any]])
        var drafts = try XCTUnwrap(json[0]["drafts"] as? [[String: Any]])
        drafts[0]["music"] = nil
        var targets = try XCTUnwrap(drafts[0]["targets"] as? [[String: Any]])
        var out = try XCTUnwrap(targets[0]["sent"] as? [String: Any])
        var edit = try XCTUnwrap(out["videoEdit"] as? [String: Any])
        edit["slides"] = nil
        edit["aspect"] = nil
        out["videoEdit"] = edit
        targets[0]["sent"] = out
        drafts[0]["targets"] = targets
        json[0]["drafts"] = drafts
        try JSONSerialization.data(withJSONObject: json).write(to: projects)
        let again = Store(dir: dir)
        let back = try XCTUnwrap(again.projects.first?.draft(of: first))
        XCTAssertTrue(back.isMusic)
        XCTAssertEqual(back.target(first)?.sent?.videoEdit, sent)
        // Its platforms pick no photos: an older version finds none to send as photos.
        XCTAssertTrue(back.targets.filter { !$0.frozen }.allSatisfy { $0.picks.isEmpty })
    }

    func testAnOldVideoKeepsTheSongOfItsCollection() {
        let cid = UUID()
        MusicStore.setChoiceName("旧歌.mp3", for: cid)
        defer { MusicStore.setChoiceName(nil, for: cid) }
        var dy = DraftTarget(platform: .dy, picks: ids)
        dy.video = true
        let d = Draft(cid: cid, ids: ids, caption: Caption(), style: nil, targets: [dy])
        let (made, _) = Store.musicDrafts(Project(name: "x", items: items(), drafts: [d]))
        XCTAssertEqual(made.drafts.first?.videoEdit?.song, "旧歌.mp3")
    }

    /// The default song comes from a shuffled order: none again before every other one came.
    func testTheDefaultSongDoesNotRepeatBeforeAllCame() {
        UserDefaults.standard.removeObject(forKey: "pubflow.music.bag")
        UserDefaults.standard.removeObject(forKey: "pubflow.music.last")
        let keys = ["a", "b", "c", "d"]
        var round: [String] = []
        for _ in keys { round.append(MusicLibrary.next(in: keys) ?? "") }
        XCTAssertEqual(Set(round), Set(keys))
        let next = MusicLibrary.next(in: keys)
        XCTAssertNotEqual(next, round.last, "the next round does not start with the one just before")
        XCTAssertNil(MusicLibrary.next(in: []))
    }
}
