import XCTest
@testable import PubFlow

final class DraftTests: XCTestCase {
    private let cid = UUID()
    private let made = Date(timeIntervalSince1970: 1_000)

    private func post(_ pl: Platform, _ ids: [String], at: Date? = nil, shape: CanvasSpec.Kind? = nil,
                      caption: Caption = Caption(title: "秋的讯息", body: "Kodak Gold 200\n共青森林公园", tags: ["秋天"])) -> Post {
        var p = Post(cid: cid, platform: pl, ids: ids, aspect: .original, caption: Store.caption(caption, for: pl))
        var s = FrameStyle.preset(.white)
        s.canvas = shape
        p.style = s
        p.created = at ?? made
        return p
    }

    private var three: (xhs: Post, dy: Post, mo: Post) {
        let all = (1...20).map { "p\($0)" }
        return (post(.xhs, Array(all.prefix(18)), shape: .r3x4), post(.dy, all, at: made.addingTimeInterval(0.01), shape: .r3x4),
                post(.mo, ["p2", "p5", "p7", "x1"], at: made.addingTimeInterval(0.02), shape: .r1x1))
    }

    func testPostsMadeTogetherBecomeOneDraft() throws {
        let (xhs, dy, mo) = three
        let r = DraftMigration.drafts(from: [xhs, dy, mo])
        XCTAssertEqual(r.drafts.count, 1)
        XCTAssertEqual(r.merged.map(Set.init), [Set([xhs.id, dy.id, mo.id])])
        let d = try XCTUnwrap(r.drafts.first)
        // The longest one's order, 朋友圈's own photo next to the one it came after there (p7).
        XCTAssertEqual(d.ids, Array(dy.ids.prefix(7)) + ["x1"] + Array(dy.ids.dropFirst(7)))
        // Each platform keeps its id, its photos, its 比例; the look is one, without 比例.
        XCTAssertEqual(d.targets.map(\.id), [xhs.id, dy.id, mo.id])
        XCTAssertEqual(d.posts().map(\.ids), [xhs.ids, dy.ids, ["p2", "p5", "p7", "x1"]])
        XCTAssertEqual(d.targets.map(\.canvas), [.r3x4, .r3x4, .r1x1])
        XCTAssertNil(d.style?.canvas)
        XCTAssertEqual(d.style?.template, .white)
        // One caption; 朋友圈 follows it as the title and the body together.
        XCTAssertEqual(d.caption.title, "秋的讯息")
        XCTAssertNil(d.target(mo.id)?.caption)
        XCTAssertEqual(d.post(d.target(mo.id)!).caption.body, "秋的讯息\nKodak Gold 200\n共青森林公园")
        // Nothing is lost: every post reads back the same, its draft now known.
        for old in [xhs, dy, mo] {
            var back = d.post(d.target(old.id)!)
            back.draftID = nil
            back.sharing = nil
            XCTAssertEqual(back, old)
        }
    }

    func testOnlyWhatCertainlyBelongsTogetherGoesTogether() {
        let (xhs, dy, mo) = three
        var sent = mo
        sent.records = [PubRecord(id: "j1", platforms: ["mo": PubPlatform(state: .ready)])]
        var apart = dy
        apart.ownStyle = true
        var later = dy
        later.created = made.addingTimeInterval(60)
        var other = dy
        other.style = .preset(.black)
        var swapped = dy
        swapped.ids = ["p2", "p1"] + dy.ids.dropFirst(2)
        // Sent, kept apart, made later, another look, an order that does not fit: each stays a draft of its own.
        for odd in [apart, later, other, swapped] {
            let r = DraftMigration.drafts(from: [xhs, odd])
            XCTAssertEqual(r.drafts.count, 2, "\(odd)")
            XCTAssertEqual(r.drafts.flatMap(\.targets).map(\.id), [xhs.id, odd.id])
        }
        let r = DraftMigration.drafts(from: [xhs, dy, sent])
        XCTAssertEqual(r.drafts.map(\.targets.count), [2, 1])
        XCTAssertEqual(r.drafts[1].targets[0].records, sent.records)
        // Two of the same platform made together: the second stays apart.
        var twin = xhs
        twin.id = UUID()
        XCTAssertEqual(DraftMigration.drafts(from: [xhs, twin]).drafts.count, 2)
    }

    func testCaptionsThatDifferAreKeptAsTheirOwn() throws {
        let (xhs, dy, mo) = three
        var dyOwn = dy
        dyOwn.caption.body = "抖音另写的"
        var moOwn = mo
        moOwn.caption.body = "朋友圈一句话"
        let d = try XCTUnwrap(DraftMigration.drafts(from: [xhs, dyOwn, moOwn]).drafts.first)
        XCTAssertEqual(d.caption.body, xhs.caption.body, "小红书's is the draft's")
        XCTAssertEqual(d.post(d.target(dy.id)!).caption.body, "抖音另写的")
        XCTAssertEqual(d.post(d.target(mo.id)!).caption.body, "朋友圈一句话")
    }

    /// The caption is one: written on 小红书, 抖音 has it and 朋友圈 shows the title and body together; 朋友圈 written
    /// apart keeps its own until set back.
    func testOneCaptionForEveryPlatform() throws {
        let (xhs, dy, mo) = three
        var d = try XCTUnwrap(DraftMigration.drafts(from: [xhs, dy, mo]).drafts.first)
        func view(_ p: Post) -> Post { d.post(d.target(p.id)!) }
        var edited = view(xhs)
        edited.caption.title = "秋天来了"
        edited.caption.tags = ["秋天", "胶片"]
        d.take(edited, from: view(xhs), target: xhs.id)
        XCTAssertEqual(view(dy).caption.title, "秋天来了")
        XCTAssertEqual(view(dy).caption.tags, ["秋天", "胶片"])
        XCTAssertEqual(view(mo).caption.body, "秋天来了\nKodak Gold 200\n共青森林公园")
        XCTAssertEqual(view(mo).caption.tags, [])
        // 朋友圈 written apart.
        var moText = view(mo)
        moText.caption.body = "一句话"
        d.take(moText, from: view(mo), target: mo.id)
        XCTAssertEqual(view(mo).caption.body, "一句话")
        XCTAssertEqual(d.caption.body, "Kodak Gold 200\n共青森林公园", "the draft's text stays")
        edited = view(xhs)
        edited.caption.body = "新的正文"
        d.take(edited, from: view(xhs), target: xhs.id)
        XCTAssertEqual(view(mo).caption.body, "一句话", "written apart, it keeps its own")
        // Set back to the title and the body, it follows again.
        moText = view(mo)
        moText.caption.body = "秋天来了\n新的正文"
        d.take(moText, from: view(mo), target: mo.id)
        XCTAssertNil(d.target(mo.id)?.caption)
        // What the author noted is the draft's, whichever platform it was typed on.
        moText = view(mo)
        moText.caption.note = "去公园"
        d.take(moText, from: view(mo), target: mo.id)
        XCTAssertEqual(view(xhs).caption.note, "去公园")
        XCTAssertNil(d.target(mo.id)?.caption)
    }

    /// One order: moved on any platform, every platform has it; each sends the photos it picked, as many as it likes.
    func testOneOrderEachPlatformItsOwnPhotos() throws {
        let (xhs, dy, mo) = three
        var d = try XCTUnwrap(DraftMigration.drafts(from: [xhs, dy, mo]).drafts.first)
        func view(_ p: Post) -> Post { d.post(d.target(p.id)!) }
        // 朋友圈 puts p7 first among its photos: p7 takes p2's place in the draft, so 小红书 sees it there too.
        var m = view(mo)
        m.ids = ["p7", "p2", "p5", "x1"]
        d.take(m, from: view(mo), target: mo.id)
        XCTAssertEqual(Array(view(xhs).ids.prefix(8)), ["p1", "p7", "p3", "p4", "p2", "p6", "p5", "p8"])
        XCTAssertEqual(view(mo).ids, ["p7", "p2", "p5", "x1"])
        // 小红书 leaves two out (此平台不发): 抖音 still sends them.
        d.leaveOut("p3", on: xhs.id)
        d.leaveOut("p4", on: xhs.id)
        XCTAssertEqual(view(xhs).ids.count, 16)
        XCTAssertTrue(view(dy).ids.contains("p3"))
        // 设为首图: first in the draft, so every platform sending it opens on it.
        d.makeCover("p5")
        XCTAssertEqual(view(xhs).ids.first, "p5")
        XCTAssertEqual(view(dy).ids.first, "p5")
        XCTAssertEqual(view(mo).ids.first, "p5")
        // A photo new to the draft (选图 on 朋友圈) joins it, sent by 朋友圈 alone.
        m = view(mo)
        m.ids += ["y9"]
        d.take(m, from: view(mo), target: mo.id)
        XCTAssertTrue(d.ids.contains("y9"))
        XCTAssertEqual(view(mo).ids.last, "y9")
        XCTAssertFalse(view(xhs).ids.contains("y9"))
        // No platform sends more than it takes.
        var x = view(xhs)
        x.ids = d.ids
        d.take(x, from: view(xhs), target: xhs.id)
        XCTAssertEqual(view(xhs).ids.count, 18)
    }

    /// The look is one, 比例 each platform's: the style editor on 小红书 at 3:4 leaves 朋友圈 at 1:1.
    func testOneLookEachPlatformItsRatio() throws {
        let (xhs, dy, mo) = three
        var d = try XCTUnwrap(DraftMigration.drafts(from: [xhs, dy, mo]).drafts.first)
        func view(_ p: Post) -> Post { d.post(d.target(p.id)!) }
        var x = view(xhs)
        var black = FrameStyle.preset(.black)
        black.canvas = .r4x5
        x.style = black
        d.take(x, from: view(xhs), target: xhs.id)
        XCTAssertNil(d.style?.canvas)
        XCTAssertEqual(view(xhs).style?.canvas, .r4x5)
        XCTAssertEqual(view(mo).style?.canvas, .r1x1)
        XCTAssertEqual(view(mo).style?.template, .black)
        XCTAssertEqual(view(dy).style?.template, .black)
        // Through the project: putLook gives the look to the draft and the 比例 to the platform it came from.
        var p = Project(name: "柯达金 200", drafts: [d])
        var white = FrameStyle.preset(.white)
        white.canvas = .r9x16
        p.putLook(white, looks: nil, places: nil, on: dy.id)
        XCTAssertEqual(p.post(dy.id)?.style?.canvas, .r9x16)
        XCTAssertEqual(p.post(xhs.id)?.style?.canvas, .r4x5)
        XCTAssertEqual(p.post(mo.id)?.style?.template, .white)
    }

    /// Saved as drafts, with each platform as a post beside them for an older version of the app; read back as drafts,
    /// and a save from before as posts waiting to become drafts.
    func testSavedAsDraftsReadBack() throws {
        let (xhs, dy, mo) = three
        let d = try XCTUnwrap(DraftMigration.drafts(from: [xhs, dy, mo]).drafts.first)
        let p = Project(name: "柯达金 200", drafts: [d])
        let data = try JSONEncoder().encode(p)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual((json["drafts"] as? [Any])?.count, 1)
        XCTAssertEqual((json["posts"] as? [Any])?.count, 3)
        let back = try JSONDecoder().decode(Project.self, from: data)
        XCTAssertEqual(back.drafts, [d])
        XCTAssertNil(back.legacyPosts)
        // A save from before drafts: no "drafts", its posts kept to be made into drafts.
        var old = json
        old["drafts"] = nil
        let before = try JSONDecoder().decode(Project.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertEqual(before.drafts, [])
        XCTAssertEqual(before.legacyPosts?.map(\.id), [xhs.id, dy.id, mo.id])
        let (made, allBack) = Store.withDrafts(before)
        XCTAssertTrue(allBack, "a post did not come back as it was")
        XCTAssertNil(made.legacyPosts)
        XCTAssertEqual(made.drafts.count, 1)
        XCTAssertEqual(made.drafts[0].targets.map(\.id), d.targets.map(\.id))
    }

    /// The project's look is shared draft by draft: a draft's own platforms share it by being one draft; a draft that
    /// went out keeps its look.
    func testDraftsShareTheProjectLook() throws {
        let (xhs, dy, mo) = three
        let d = try XCTUnwrap(DraftMigration.drafts(from: [xhs, dy, mo]).drafts.first)
        var other = post(.xhs, ["q1", "q2"], at: made.addingTimeInterval(500))
        other.cid = UUID()
        var sent = post(.mo, ["q1"], at: made.addingTimeInterval(900))
        sent.records = [PubRecord(id: "j9", platforms: ["mo": PubPlatform(state: .ready)])]
        var p = Project(name: "郊游", drafts: [d, DraftMigration.alone(other), DraftMigration.alone(sent)])
        XCTAssertEqual(p.lookDrafts(of: xhs.id).count, 2)
        XCTAssertEqual(p.lookDrafts(of: sent.id).count, 1)
        XCTAssertEqual(p.putLook(.preset(.black), looks: nil, places: nil, on: mo.id), 2)
        XCTAssertEqual(p.post(other.id)?.style?.template, .black)
        XCTAssertEqual(p.post(sent.id)?.style?.template, .white, "what went out keeps its look")
        // Once one of its platforms went out, a draft keeps its look too.
        p.drafts[0].targets[2].records = sent.records
        XCTAssertFalse(p.drafts[0].sharesLook)
        XCTAssertEqual(p.lookDrafts(of: xhs.id).count, 1)
    }


    /// One order holding both: 朋友圈's first photo stays first (it was put at the end before).
    func testMergedOrderKeepsEachOnesOrder() throws {
        let xhs = post(.xhs, ["a", "b", "c"])
        let mo = post(.mo, ["x", "a"], at: made.addingTimeInterval(0.01))
        let d = try XCTUnwrap(DraftMigration.drafts(from: [xhs, mo]).drafts.first)
        XCTAssertEqual(d.targets.count, 2)
        XCTAssertEqual(d.ids, ["x", "a", "b", "c"])
        XCTAssertEqual(d.post(d.target(mo.id)!).ids, ["x", "a"])
        XCTAssertEqual(d.post(d.target(xhs.id)!).ids, ["a", "b", "c"])
    }

    /// What differs between them keeps them apart: a photo's own watermark, one setting it and the other not, typed
    /// facts (the place among them), two notes.
    func testWhatWouldChangeKeepsThemApart() {
        let base = (post(.xhs, ["a", "b"]), post(.dy, ["a", "b", "c"], at: made.addingTimeInterval(0.01)))
        var bigger = PhotoMark(fields: [.size], values: FrameStyle.preset(.white).mark)
        bigger.values.signSize = 0.5
        var x = base.0, y = base.1
        x.photoMarks = ["a": bigger]
        XCTAssertEqual(DraftMigration.drafts(from: [x, y]).drafts.count, 2, "one sets photo a, the other shows it plain")
        var smaller = bigger
        smaller.values.signSize = 0.2
        y.photoMarks = ["a": smaller]
        XCTAssertEqual(DraftMigration.drafts(from: [x, y]).drafts.count, 2, "photo a set two ways")
        // A setting for a photo the other does not show is fine.
        x = base.0
        y = base.1
        y.photoMarks = ["c": bigger]
        let one = DraftMigration.drafts(from: [x, y]).drafts
        XCTAssertEqual(one.count, 1)
        XCTAssertEqual(one.first?.photoMarks?["c"], bigger)
        // Typed facts.
        x = base.0
        y = base.1
        var s = x.styleNow
        s.manual.location = "示例城"
        x.style = s
        XCTAssertEqual(DraftMigration.drafts(from: [x, y]).drafts.count, 2, "another typed place")
        // Notes.
        x = base.0
        y = base.1
        x.caption.note = "去公园"
        y.caption.note = "下雨"
        XCTAssertEqual(DraftMigration.drafts(from: [x, y]).drafts.count, 2, "two notes")
        y.caption.note = ""
        XCTAssertEqual(DraftMigration.drafts(from: [x, y]).drafts.first?.caption.note, "去公园")
        // A second candidate for a platform: not certain which goes with which.
        var z = base.1
        z.id = UUID()
        XCTAssertEqual(DraftMigration.drafts(from: [base.0, base.1, z]).drafts.count, 3)
    }

    /// A 朋友圈 post alone keeps its own words (its topics too); its text written apart stays apart when only the note
    /// changes, even once it reads like the draft's.
    func testMomentsOwnTextIsKept() throws {
        var mo = post(.mo, ["a"])
        mo.caption = Caption(note: "", title: "", body: "雨天", tags: ["雨"])
        var d = DraftMigration.alone(mo)
        XCTAssertEqual(d.post(d.targets[0]).caption.tags, ["雨"])
        XCTAssertNotNil(d.targets[0].caption)
        // The draft's text comes to read the same; the note is typed on 朋友圈: 朋友圈 keeps its own.
        d.caption = Caption(note: "", title: "", body: "雨天", tags: [])
        var view = d.post(d.targets[0])
        view.caption.note = "写点什么"
        d.take(view, from: d.post(d.targets[0]), target: mo.id)
        XCTAssertNotNil(d.targets[0].caption, "朋友圈's own text let go when only the note changed")
        XCTAssertEqual(d.caption.note, "写点什么")
    }

    /// A platform that went out keeps what went out: 设为首图, the caption or the look changed on another platform do not
    /// reach it, and it takes nothing but its records; failed, it shows the draft again.
    func testSentPlatformKeepsWhatWentOut() throws {
        let (xhs, dy, mo) = three
        var d = try XCTUnwrap(DraftMigration.drafts(from: [xhs, dy, mo]).drafts.first)
        func view(_ p: Post) -> Post { d.post(d.target(p.id)!) }
        let k = d.targets.firstIndex { $0.id == xhs.id }!
        var sent = view(xhs)
        sent.records = []
        sent.draftID = nil
        sent.sharing = nil
        d.targets[k].sent = sent
        d.targets[k].records = [PubRecord(id: "j1", platforms: ["xhs": PubPlatform(state: .done)])]
        let wentOut = view(xhs)
        XCTAssertEqual(wentOut.frozen, true)
        // On 抖音: a new cover, a new title, another look.
        d.makeCover("p9")
        var y = view(dy)
        y.caption.title = "新标题"
        y.style = .preset(.black)
        d.take(y, from: view(dy), target: dy.id)
        XCTAssertEqual(view(xhs).ids, wentOut.ids)
        XCTAssertEqual(view(xhs).caption, wentOut.caption)
        XCTAssertEqual(view(xhs).styleNow, wentOut.styleNow)
        XCTAssertEqual(view(dy).caption.title, "新标题")
        // Changing it on its own page does nothing but its records.
        var x = view(xhs)
        x.caption.body = "改了"
        x.records = [PubRecord(id: "j1", platforms: ["xhs": PubPlatform(state: .done, message: "已发布")])]
        d.take(x, from: view(xhs), target: xhs.id)
        XCTAssertEqual(view(xhs).caption, wentOut.caption)
        XCTAssertEqual(view(xhs).records.first?.platforms["xhs"]?.message, "已发布")
        // Failed: the draft again, to go out as it is now.
        d.targets[k].records = [PubRecord(id: "j2", platforms: ["xhs": PubPlatform(state: .failed)])]
        XCTAssertNil(view(xhs).frozen)
        XCTAssertEqual(view(xhs).caption.title, "新标题")
        // A sent post from before shows what it went out with.
        var old = mo
        old.records = [PubRecord(id: "j3", platforms: ["mo": PubPlatform(state: .ready)])]
        let alone = DraftMigration.alone(old)
        XCTAssertEqual(alone.post(alone.targets[0]).frozen, true)
        XCTAssertTrue(DraftMigration.check(old, alone.post(alone.targets[0])).isEmpty)
    }

    func testOlderVersionSavedSince() throws {
        let (xhs, dy, mo) = three
        var d = try XCTUnwrap(DraftMigration.drafts(from: [xhs, dy, mo]).drafts.first)
        d.place = "示例森林公园"
        let p = Project(name: "柯达金 200", drafts: [d])
        let places = Store.keptPlaces([p])
        XCTAssertEqual(places, [Store.KeptPlace(place: "示例森林公园", targets: [xhs.id, dy.id, mo.id], xhs: xhs.id)])
        // What the older version read and saved: the posts, 朋友圈 deleted, 抖音 sent, a new 小红书 post.
        var older = p
        var posts = p.posts.filter { $0.platform != .mo }
        let i = posts.firstIndex { $0.id == dy.id }!
        posts[i].records = [PubRecord(id: "j1", platforms: ["dy": PubPlatform(state: .done)])]
        var fresh = post(.xhs, ["q1"], at: made.addingTimeInterval(900))
        fresh.cid = UUID()
        posts.append(fresh)
        for k in posts.indices { posts[k].draftID = nil; posts[k].sharing = nil }
        older.drafts = []
        older.legacyPosts = posts
        let (back, ok) = Store.withDrafts(older, places: places)
        XCTAssertTrue(ok)
        XCTAssertEqual(back.drafts.map { $0.targets.map(\.id) }, [[xhs.id], [dy.id], [fresh.id]])
        XCTAssertEqual(back.draft(of: xhs.id)?.place, "示例森林公园", "the 地点 back where the 小红书 is")
        XCTAssertNil(back.draft(of: dy.id)?.place)
        // 抖音, sent by the older version, keeps what went out: the 小红书's text changed does not reach it.
        XCTAssertEqual(back.post(dy.id)?.frozen, true)
        XCTAssertEqual(back.post(dy.id)?.records.first?.id, "j1")
        var later = back
        let k = try XCTUnwrap(later.draftIndex(of: xhs.id))
        var x = try XCTUnwrap(later.post(xhs.id))
        let was = x
        x.caption.body = "改了"
        later.drafts[k].take(x, from: was, target: xhs.id)
        XCTAssertEqual(later.post(xhs.id)?.caption.body, "改了")
        XCTAssertEqual(later.post(dy.id)?.caption.body, dy.caption.body)
        // Both still drafts, 抖音's text changed alone: one 发布稿 again, 抖音 with its own text, the 地点 on it.
        var changed = older
        var cposts = posts
        cposts[i].records = []
        cposts[i].caption.body = "抖音另写"
        changed.legacyPosts = cposts
        let (apart, ok2) = Store.withDrafts(changed, places: places)
        XCTAssertTrue(ok2)
        XCTAssertEqual(apart.draft(of: xhs.id)?.targets.map(\.id), [xhs.id, dy.id])
        XCTAssertEqual(apart.post(dy.id)?.caption.body, "抖音另写")
        XCTAssertEqual(apart.post(xhs.id)?.caption.body, xhs.caption.body)
        XCTAssertEqual(apart.draft(of: xhs.id)?.place, "示例森林公园")
    }


    /// Who goes together does not depend on the order the posts come in: two 抖音 and a 小红书 made at once stay apart
    /// whichever comes first; one near two others that are not near each other goes with neither.
    func testGoingTogetherDoesNotDependOnOrder() {
        let (xhs, dy, _) = three
        var dy2 = dy
        dy2.id = UUID()
        for order in [[dy, dy2, xhs], [xhs, dy, dy2], [dy2, xhs, dy]] {
            XCTAssertEqual(DraftMigration.drafts(from: order).drafts.count, 3, "\(order.map(\.platform))")
        }
        // 小红书 at 0 s, 抖音 at 4 s, 朋友圈 at 8 s: 抖音 is near both, which are not near each other.
        var d4 = dy
        d4.created = made.addingTimeInterval(4)
        let m8 = post(.mo, ["p1"], at: made.addingTimeInterval(8))
        for order in [[xhs, d4, m8], [m8, d4, xhs], [d4, xhs, m8]] {
            XCTAssertEqual(DraftMigration.drafts(from: order).drafts.count, 3, "\(order.map(\.platform))")
        }
        // Made at once and nothing else near: together, whichever comes first.
        XCTAssertEqual(DraftMigration.drafts(from: [dy, xhs]).drafts.count, 1)
    }

    /// What a photo left out set stays with the merge, for when it is picked again; set two ways, or set on one where the
    /// other shows the photo plain, they stay apart; `check` sees a setting lost.
    func testWhatPhotosLeftOutSetIsKept() throws {
        let x0 = post(.xhs, ["a", "b"])
        let y0 = post(.dy, ["a", "b", "c"], at: made.addingTimeInterval(0.01))
        var facts = ManualFields()
        facts.film = "Kodak Portra 400"
        var x = x0
        x.photoFacts = ["z": facts]
        let r = DraftMigration.drafts(from: [x, y0])
        XCTAssertEqual(r.drafts.count, 1)
        let d = try XCTUnwrap(r.drafts.first)
        XCTAssertEqual(d.photoFacts?["z"], facts)
        XCTAssertEqual(d.post(d.target(x.id)!).photoFacts?["z"], facts)
        var y = y0
        var other = facts
        other.film = "Kodak Gold 200"
        y.photoFacts = ["z": other]
        XCTAssertEqual(DraftMigration.drafts(from: [x, y]).drafts.count, 2, "photo z set two ways")
        y = y0
        y.ids = ["a", "b", "z"]
        XCTAssertEqual(DraftMigration.drafts(from: [x, y]).drafts.count, 2, "z set on 小红书, shown plain on 抖音")
        var lost = d.post(d.target(x.id)!)
        lost.photoFacts = nil
        XCTAssertEqual(DraftMigration.check(x, lost), ["单张设置"])
    }

    /// An older 朋友圈 post with its own title and topics keeps them when only its text is changed, and follows the draft's
    /// again only when all of it reads as the draft's.
    func testMomentsOwnTitleAndTopicsAreKept() {
        var mo = post(.mo, ["a"])
        mo.caption = Caption(note: "", title: "雨天", body: "共青森林公园", tags: ["雨"])
        var d = DraftMigration.alone(mo)
        func edit(_ change: (inout Caption) -> Void) {
            var v = d.post(d.targets[0])
            let was = v
            change(&v.caption)
            d.take(v, from: was, target: mo.id)
        }
        edit { $0.body = "下雨的公园" }
        XCTAssertEqual(d.post(d.targets[0]).caption, Caption(note: "", title: "雨天", body: "下雨的公园", tags: ["雨"]))
        // The text made the draft's, the title and topics still its own: still its own.
        d.caption = Caption(note: "", title: "", body: "共青森林公园", tags: [])
        edit { $0.body = "共青森林公园" }
        XCTAssertNotNil(d.targets[0].caption)
        XCTAssertEqual(d.post(d.targets[0]).caption.title, "雨天")
        // All of it the draft's: it follows again.
        edit {
            $0.title = ""
            $0.tags = []
        }
        XCTAssertNil(d.targets[0].caption)
    }

    func testCheckReadsOwnStyleUnsetAsOffAndSeesLooksFromBefore() {
        let x = post(.xhs, ["a"])
        var y = x
        y.ownStyle = false
        XCTAssertEqual(DraftMigration.check(x, y), [])
        var old = x
        old.look = .white
        XCTAssertEqual(DraftMigration.check(old, x), ["旧样式"])
    }

    /// What cannot go out: nothing can be saved, it went out or is going out (发布 again: 创建副本), no photos (a music video
    /// is cut from them too), a photo gone from the project. Failed, it can go again.
    func testWhatCannotGoOut() {
        var p = Project(name: "柯达金 200")
        p.items = [PItem(id: "a", w: 3, h: 4)]
        var x = post(.xhs, ["a"])
        XCTAssertNil(Store.whyNotSend(x, in: p, blocked: false))
        XCTAssertNotNil(Store.whyNotSend(x, in: p, blocked: true))
        x.ids = []
        XCTAssertEqual(Store.whyNotSend(x, in: p, blocked: false), "小红书没有照片")
        x.ids = ["a", "gone"]
        XCTAssertEqual(Store.whyNotSend(x, in: p, blocked: false), "小红书有 1 张照片已不在项目里")
        var v = post(.dy, [])
        v.video = true
        XCTAssertEqual(Store.whyNotSend(v, in: p, blocked: false), "视频里没有照片")
        x.ids = ["a"]
        x.records = [PubRecord(id: "j1", platforms: ["xhs": PubPlatform(state: .scheduled)])]
        XCTAssertEqual(Store.whyNotSend(x, in: p, blocked: false), "小红书正在发布或定时中")
        x.records = [PubRecord(id: "j1", platforms: ["xhs": PubPlatform(state: .done)])]
        XCTAssertEqual(Store.whyNotSend(x, in: p, blocked: false), "小红书已发布；要再发，请先创建副本")
        x.records = [PubRecord(id: "j1", platforms: ["xhs": PubPlatform(state: .failed)])]
        XCTAssertNil(Store.whyNotSend(x, in: p, blocked: false))
    }
}
