import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import PubFlow

/// Collection styles: model compatibility, EXIF reading, field resolution, and every template rendered
/// for a landscape, a portrait and a square photo on several canvases.
/// PUBFLOW_STYLE_PHOTOS: a folder of JPEGs to use (synthetic gradients otherwise).
/// PUBFLOW_STYLE_OUT: a folder for the PNGs and contact.png (pass both with the TEST_RUNNER_ prefix).
final class FrameStyleTests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    // MARK: model

    func testOldSavesDecode() throws {
        // A collection saved before styles existed.
        let old = PCollection(name: "林间小路", ids: ["a", "b"], look: .sprocket, sign: true, stock: "Kodak Portra 400")
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as! [String: Any]
        json.removeValue(forKey: "style")
        let back = try JSONDecoder().decode(PCollection.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(back.style)
        XCTAssertNil(back.photoMarkLooks)
        XCTAssertEqual(back.frameStyle(for: "a"), back.frameStyle)
        XCTAssertEqual(back.frameStyle.template, .film135)
        XCTAssertEqual(back.frameStyle.manual.film, "Kodak Portra 400")
        XCTAssertTrue(back.frameStyle.sign)

        var settings = try JSONSerialization.jsonObject(with: JSONEncoder().encode(AppSettings())) as! [String: Any]
        settings.removeValue(forKey: "savedStyles")
        let s = try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: settings))
        XCTAssertNil(s.savedStyles)

        // A whole project file from before, with the style key absent at every level.
        var p = Project(name: "远足")
        p.collections = [old]
        let pdata = try JSONEncoder().encode([p])
        let ptext = String(data: pdata, encoding: .utf8)!
        XCTAssertFalse(ptext.contains("\"style\""))
        XCTAssertEqual(try JSONDecoder().decode([Project].self, from: pdata).first?.collections.first?.frameStyle.template, .film135)
    }

    func testStyleRoundTripAndPartialJSON() throws {
        var st = FrameStyle.preset(.gallery)
        st.manual.camera = "Nikon F3"
        st.sign = true
        st.signPlace = .bottomRight
        var c = PCollection(name: "x")
        c.style = st
        let back = try JSONDecoder().decode(PCollection.self, from: JSONEncoder().encode(c))
        XCTAssertEqual(back.style, st)

        var settings = AppSettings()
        settings.savedStyles = [st]
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings)).savedStyles, [st])

        // Partial and unknown values fall back to the template's defaults.
        let partial = #"{"template":"film135","border":0.1,"font":"comic-sans","show":{"date":true}}"#
        let f = try JSONDecoder().decode(FrameStyle.self, from: Data(partial.utf8))
        XCTAssertEqual(f.template, .film135)
        XCTAssertEqual(f.border, 0.1)
        XCTAssertEqual(f.font, .sans)
        XCTAssertTrue(f.show.date)
        XCTAssertTrue(f.show.camera)
        XCTAssertEqual(f.bg, FrameStyle.preset(.film135).bg)
        let unknown = try JSONDecoder().decode(FrameStyle.self, from: Data(#"{"template":"hologram"}"#.utf8))
        XCTAssertEqual(unknown.template, .white)
    }

    func testCollectionPhotoMarkLooksRoundTrip() throws {
        let base = FrameStyle.preset(.signature).withMarkLook(.white)
        var first = PCollection(name: "First", ids: ["a", "b"], style: base)
        var second = PCollection(name: "Second", ids: ["a"], style: base)
        first.photoMarkLooks = ["a": .dark]
        second.photoMarkLooks = ["a": .glass]
        let project = Project(name: "Shared asset", collections: [first, second])
        let saved = try JSONEncoder().encode(project)
        let back = try JSONDecoder().decode(Project.self, from: saved)
        XCTAssertEqual(back, project)
        XCTAssertEqual(back.collections[0].frameStyle(for: "a").markLook, .dark)
        XCTAssertEqual(back.collections[0].frameStyle(for: "b"), base)
        XCTAssertEqual(back.collections[1].frameStyle(for: "a").markLook, .glass)
        XCTAssertEqual(back.collections[0].style, base)

        first.ids.reverse()
        XCTAssertEqual(first.frameStyle(for: "a").markLook, .dark)
        first.photoMarkLooks?.removeValue(forKey: "a")
        XCTAssertEqual(first.frameStyle(for: "a"), base)
    }

    /// A post carries its style: every photo goes out in it, with the watermark color picked for that photo. Its
    /// 比例 lives in the style; an older post's fixed shape still counts.
    func testPostCarriesItsStyle() throws {
        var look = FrameStyle.preset(.white)
        look.sign = true
        look.markUse = .cover
        look.canvas = .r3x4
        var post = Post(cid: nil, platform: .xhs, ids: ["a", "b"], aspect: .original, caption: Caption())
        XCTAssertEqual(post.styleNow, FrameStyle.preset(.none), "a post without a style sends the photos as they are")
        XCTAssertEqual(post.shapeLabel, "原比例")
        post.style = look
        post.photoMarkLooks = ["a": .dark]
        XCTAssertEqual(post.frameStyle(for: "a"), look)
        XCTAssertEqual(post.frameStyle(for: "b"), look)
        XCTAssertEqual(post.photoStyleTable.count, 2)
        XCTAssertEqual(post.shape, .r3x4)
        XCTAssertEqual(post.shapeLabel, "3:4 · 1080×1440")
        XCTAssertEqual(CanvasSpec(post.aspect, style: post.frameStyle(for: "b")).size, CGSize(width: 1080, height: 1440))
        post.setShape(.r1x1)
        XCTAssertEqual(post.style?.canvas, .r1x1)
        XCTAssertEqual(post.aspect, .original)
        post.setShape(.original)
        XCTAssertNil(post.style?.canvas)
        // An older post kept its shape on the side.
        var old = Post(cid: nil, platform: .xhs, ids: ["a"], aspect: .r4x5, caption: Caption())
        XCTAssertEqual(old.shape, .r4x5)
        old.style = .preset(.white)
        XCTAssertEqual(CanvasSpec(old.aspect, style: old.frameStyle(for: "a")).size, CGSize(width: 1080, height: 1350))
        // What the 样式 row says.
        // What the 样式 row says: each kind of watermark by its name.
        XCTAssertEqual(look.summary(.kit("studio")), "极简白边 · 3:4 · 大字标")
        XCTAssertEqual(look.summary(.text(.script)), "极简白边 · 3:4 · 手写签名")
        XCTAssertEqual(look.summary(.kit("studio"), shape: false), "极简白边 · 大字标")
        XCTAssertEqual(FrameStyle.preset(.none).summary(.kit("studio")), "原图")
        XCTAssertEqual(FrameStyle.preset(.signature).summary(.kit("studio")), "无边框 · 落款")
        var branded = look
        branded.mark = .brand(.model)
        XCTAssertEqual(branded.summary(.kit("studio")), "极简白边 · 3:4 · 品牌型号")
        // The publish page says the 比例 once, with its size or 原图画质.
        XCTAssertEqual(old.shapeText(quality: .platform), "4:5（1080×1350）")
        XCTAssertEqual(old.shapeText(quality: .original), "4:5 · 原图画质")
        var proj = Project(name: "郊游", posts: [post])
        proj = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(proj))
        var back = proj.posts.first
        XCTAssertEqual(back?.draftID, proj.drafts.first?.id)
        back?.draftID = nil
        back?.sharing = nil
        XCTAssertEqual(back, post)
    }

    func testPostPhotoPlacesOverrideThePostsPosition() throws {
        var look = FrameStyle.preset(.signature)
        look.setPlacement(MarkPlacement(place: .bottomRight), for: .landscape)
        look.setPlacement(MarkPlacement(place: .topLeft), for: .portrait)
        var post = Post(cid: nil, platform: .xhs, ids: ["a", "b"], aspect: .original, caption: Caption())
        post.style = look
        XCTAssertEqual(post.frameStyle(for: "a"), look)
        let own = MarkPlacement(place: .center, center: CGPoint(x: 0.3, y: 0.7))
        post.photoMarkPlaces = ["a": own]
        for o in [MarkOrientation.landscape, .portrait, .square] {
            XCTAssertEqual(post.frameStyle(for: "a").placement(for: o), own)
        }
        XCTAssertEqual(post.frameStyle(for: "b").placement(for: .landscape).place, .bottomRight)
        XCTAssertEqual(post.frameStyle(for: "b").placement(for: .portrait).place, .topLeft)
        XCTAssertEqual(post.photoStyleTable["a"]?.placement(for: .portrait), own)
        // A color picked for the photo then is not used (the post's for every photo); its position still is.
        post.photoMarkLooks = ["a": .dark]
        XCTAssertEqual(post.frameStyle(for: "a").markLook, look.markLook)
        XCTAssertEqual(post.frameStyle(for: "a").placement(for: .portrait), own)
        XCTAssertEqual(try JSONDecoder().decode(Post.self, from: JSONEncoder().encode(post)), post)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(post)) as! [String: Any]
        json.removeValue(forKey: "photoMarkPlaces")
        let old = try JSONDecoder().decode(Post.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.photoMarkPlaces)
        XCTAssertEqual(old.frameStyle(for: "a").placement(for: .landscape).place, .bottomRight)
    }

    func testDraftsOfAProjectShareOneLook() throws {
        let a = PCollection(name: "松树林", ids: ["p1", "p2", "p3"])
        let b = PCollection(name: "红石林", ids: ["q1", "q2"])
        func draft(_ pl: Platform, _ c: PCollection?, _ ids: [String], canvas: CanvasSpec.Kind? = nil, film: String = "") -> Post {
            var p = Post(cid: c?.id, platform: pl, ids: ids, aspect: .original, caption: Caption())
            var s = FrameStyle.preset(.film135)
            s.canvas = canvas
            s.manual.film = film
            p.style = s
            return p
        }
        let xhs = draft(.xhs, a, ["p1", "p2"], canvas: .r3x4, film: "Kodak Gold 200")
        let mo = draft(.mo, a, ["p1", "p3"], film: "Kodak Gold 200")
        var dy = draft(.dy, b, ["q1", "q2"], canvas: .r4x5, film: "Portra 400")
        dy.photoMarkLooks = ["q1": .dark, "p2": .white]
        let loose = draft(.xhs, nil, ["p3"])
        var own = draft(.mo, b, ["q2"])
        own.ownStyle = true
        var sent = draft(.xhs, b, ["q1"])
        sent.records = [PubRecord(id: "j1")]
        var project = Project(name: "郊游", collections: [a, b], posts: [xhs, mo, dy, loose, own, sent])

        XCTAssertEqual(Set(project.lookGroup(of: xhs).map(\.id)), [xhs.id, mo.id, dy.id, loose.id])
        XCTAssertEqual(project.lookGroup(of: own).map(\.id), [own.id])
        XCTAssertEqual(project.lookGroup(of: sent).map(\.id), [sent.id])

        // 应用 in the 小红书 draft: 极简白边 with the signature, made 1:1 there; p1 毛玻璃, p2 back to the post's color.
        var look = FrameStyle.preset(.white)
        look.sign = true
        look.canvas = .r1x1
        look.manual.film = "Kodak Gold 200"
        XCTAssertEqual(project.putLook(look, looks: ["p1": .glass], places: nil, on: xhs.id), 4)
        func now(_ p: Post) -> Post { project.post(p.id)! }
        XCTAssertEqual(now(xhs).style?.template, .white)
        XCTAssertEqual(now(xhs).shape, .r1x1)
        XCTAssertEqual(now(mo).style?.template, .white)
        XCTAssertEqual(now(mo).style?.sign, true)
        XCTAssertEqual(now(mo).shape, .original, "each draft keeps its own 比例")
        XCTAssertEqual(now(mo).style?.manual.film, "Kodak Gold 200")
        XCTAssertEqual(now(dy).style?.template, .white, "a draft of another collection takes the look too")
        XCTAssertEqual(now(dy).shape, .r4x5)
        XCTAssertEqual(now(dy).style?.manual.film, "Portra 400", "…and keeps the facts typed in for its own photos")
        XCTAssertEqual(now(loose).style?.template, .white)
        XCTAssertEqual(now(own).style?.template, .film135, "这条单独调 keeps its own")
        XCTAssertEqual(now(sent).style?.template, .film135, "a post that went out keeps what it went out with")
        XCTAssertEqual(now(xhs).photoMarkLooks, ["p1": .glass])
        XCTAssertEqual(now(dy).photoMarkLooks, ["q1": .dark, "p1": .glass], "q1 is not in the 小红书 draft: kept")
        XCTAssertTrue(now(dy).styleNow.sameLook(as: now(xhs).styleNow))
        XCTAssertFalse(now(own).styleNow.sameLook(as: now(xhs).styleNow))

        // The next draft of collection 红石林: the shared look with that collection's facts, in its platform's 比例,
        // with the single-photo colors the drafts have.
        var settings = AppSettings()
        var moLast = FrameStyle.preset(.none)
        moLast.canvas = .r4x5
        settings.lastStyles = ["mo": moLast]
        let next = project.startingLook(cid: b.id, for: .mo, first: .xhs, settings: settings)
        XCTAssertEqual(next.style?.template, .white)
        XCTAssertEqual(next.style?.canvas, .r4x5)
        XCTAssertEqual(next.style?.manual.film, "Portra 400")
        XCTAssertEqual(next.looks?["p1"], .glass)
        XCTAssertEqual(next.looks?["q1"], .dark)
        // A collection with no drafts yet: the look, nobody's facts.
        let fresh = project.startingLook(cid: UUID(), for: .xhs, first: .xhs, settings: settings)
        XCTAssertEqual(fresh.style?.template, .white)
        XCTAssertEqual(fresh.style?.manual.film, "")
        XCTAssertNil(fresh.style?.canvas)
        // 用到其他发布稿 to the draft with its own look: that one alone, its 比例 and facts kept.
        XCTAssertEqual(project.applyStyle(.preset(.black), toPosts: [own.id]), 1)
        XCTAssertEqual(now(own).style?.template, .black)
        XCTAssertEqual(now(xhs).style?.template, .white)
        // A project with no shared draft starts from the look last applied anywhere, in the platform's 比例.
        settings.lastLook = .preset(.gallery)
        let first = Project(name: "柯达金 200").startingLook(cid: nil, for: .mo, first: .xhs, settings: settings)
        XCTAssertEqual(first.style?.template, .gallery)
        XCTAssertEqual(first.style?.canvas, .r4x5)
    }

    func testPhotoOwnShapeAndOlderPosts() throws {
        var post = Post(cid: nil, platform: .xhs, ids: ["a", "b"], aspect: .original, caption: Caption())
        var s = FrameStyle.preset(.white)
        s.canvas = .r3x4
        post.style = s
        post.photoShapes = ["b": .original]
        XCTAssertEqual(post.shape(of: "a"), .r3x4)
        XCTAssertEqual(post.shape(of: "b"), .original)
        XCTAssertEqual(post.frameStyle(for: "a").canvas, .r3x4)
        XCTAssertNil(post.frameStyle(for: "b").canvas)
        XCTAssertNil(CanvasSpec(post.aspect, style: post.frameStyle(for: "b")).size, "原比例 follows the photo")
        XCTAssertEqual(CanvasSpec(post.aspect, style: post.frameStyle(for: "a")).size, CGSize(width: 1080, height: 1440))
        XCTAssertEqual(try JSONDecoder().decode(Post.self, from: JSONEncoder().encode(post)), post)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(post)) as! [String: Any]
        json.removeValue(forKey: "photoShapes")
        json.removeValue(forKey: "ownStyle")
        let old = try JSONDecoder().decode(Post.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.photoShapes)
        XCTAssertNil(old.ownStyle)
        XCTAssertTrue(old.sharesLook)
        var settings = try JSONSerialization.jsonObject(with: JSONEncoder().encode(AppSettings())) as! [String: Any]
        settings.removeValue(forKey: "lastLook")
        XCTAssertNil(try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: settings)).lastLook)
    }

    func testCaptionSizeForEveryLockup() throws {
        var s = FrameStyle.preset(.signature)
        XCTAssertEqual(s.captionHeight(for: .quiet), 0.36)
        XCTAssertNil(s.captionHeight(for: .cover), "older styles keep the kit's size")
        XCTAssertNil(s.captionHeight(for: .veil))
        XCTAssertNil(s.captionHeight(for: .leaf))
        s.markCaptionHeight = 0.3
        s.quietCaptionHeight = 0.5
        XCTAssertEqual(s.captionHeight(for: .cover), 0.3)
        XCTAssertEqual(s.captionHeight(for: .veil), 0.3)
        XCTAssertEqual(s.captionHeight(for: .quiet), 0.5)
        s.markCaptionHeight = 2
        XCTAssertEqual(s.captionHeight(for: .cover), FrameStyle.quietCaptionRange.upperBound)
        s.markCaptionHeight = 0.3
        let back = try JSONDecoder().decode(FrameStyle.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
        XCTAssertEqual(s.switched(to: .white).markCaptionHeight, 0.3, "the person's mark settings stay across templates")
    }

    func testWatermarkApartFromTheFrame() throws {
        let sig = FrameStyle.preset(.signature)
        let apart = sig.apart
        XCTAssertEqual(apart.template, .none)
        XCTAssertTrue(apart.sign)
        XCTAssertEqual(apart.mark, sig.mark)
        XCTAssertFalse(FrameTemplate.strip.contains(.signature), "签名水印 is not a frame")
        let s = samples()[0]
        let a = FrameRenderer.render(photo: s.image, style: sig, info: s.info, canvas: .fixed(.r3x4, width: 300), signature: SignatureSettings(text: "studio"))
        let b = FrameRenderer.render(photo: s.image, style: apart, info: s.info, canvas: .fixed(.r3x4, width: 300), signature: SignatureSettings(text: "studio"))
        XCTAssertEqual(a.pngData(), b.pngData(), "签名水印 and 无边框 with the watermark should draw the same")

        var white = FrameStyle.preset(.white)
        var m = MarkSettings.builtin(.cover)
        white.mark = m
        XCTAssertEqual(white.template, .white, "a watermark does not change the frame")
        XCTAssertTrue(white.sign)
        XCTAssertEqual(white.markUse, .cover)
        XCTAssertEqual(white.signSize, m.signSize)
        var old = FrameStyle.preset(.signature)
        old.mark = m
        XCTAssertEqual(old.template, .none)

        // Saved and read back; a partial or odd save falls back to the defaults.
        m.markPlacements = ["portrait": MarkPlacement(place: .center, center: CGPoint(x: 0.4, y: 0.8))]
        XCTAssertEqual(try JSONDecoder().decode(MarkSettings.self, from: JSONEncoder().encode(m)), m)
        let partial = try JSONDecoder().decode(MarkSettings.self, from: Data(#"{"signSize":0.3,"signPlace":"nowhere"}"#.utf8))
        XCTAssertEqual(partial.signSize, 0.3)
        XCTAssertEqual(partial.signPlace, .bottomCenter)
        XCTAssertTrue(partial.sign)

        // What each 用法 starts with before it has been used: 落款 with thinner letters a little wider apart, a larger
        // tiny line than before (0.36).
        let quiet = MarkSettings.builtin(.quiet)
        XCTAssertEqual(quiet.markUse, .quiet)
        XCTAssertLessThan(quiet.wordWeight ?? 0, 0)
        XCTAssertGreaterThan(quiet.wordTracking ?? 0, 0)
        XCTAssertGreaterThan(quiet.quietCaptionHeight ?? 0, 0.36)
        for u in MarkUse.allCases {
            XCTAssertEqual(MarkSettings.builtin(u).markUse, u)
            XCTAssertEqual(MarkSettings.builtin(u).signPlace, u.place)
        }
    }

    func testOnePhotosOwnWatermarkParts() throws {
        var look = FrameStyle.preset(.white)
        look.mark = .builtin(.quiet)
        var mine = look.mark
        mine.markLook = .dark
        mine.signPlace = .topLeft
        mine.markPlacements = nil
        let fields = mine.fields(differingFrom: look.mark)
        XCTAssertEqual(fields, [.look, .place])
        var post = Post(cid: nil, platform: .xhs, ids: ["a", "b"], aspect: .original, caption: Caption())
        post.style = look
        post.photoMarks = ["a": PhotoMark(fields: fields, values: mine)]
        XCTAssertEqual(post.frameStyle(for: "a").markLook, look.markLook, "a photo's own color is not used")
        XCTAssertEqual(post.frameStyle(for: "a").placement(for: .landscape).place, .topLeft)
        XCTAssertEqual(post.frameStyle(for: "b"), look)
        XCTAssertTrue(post.photoHasOwn("a"))
        XCTAssertFalse(post.photoHasOwn("b"))
        // A photo that kept only a color has nothing of its own.
        post.photoMarks?["b"] = PhotoMark(fields: [.look], values: mine)
        XCTAssertFalse(post.photoHasOwn("b"))
        XCTAssertEqual(post.frameStyle(for: "b"), look)

        // The post's watermark grows: the photo grows with it and keeps its place.
        var bigger = look
        bigger.signSize = 0.4
        post.style = bigger
        XCTAssertEqual(post.frameStyle(for: "a").signSize, 0.4)
        XCTAssertEqual(post.frameStyle(for: "a").placement(for: .portrait).place, .topLeft)
        XCTAssertEqual(post.frameStyle(for: "b").signSize, 0.4)
        // A photo switched off before keeps the watermark: whether there is one is the post's.
        var off = bigger.mark
        off.sign = false
        post.photoMarks?["b"] = PhotoMark(fields: off.fields(differingFrom: bigger.mark), values: off)
        XCTAssertEqual(post.photoMarks?["b"]?.fields, [.sign])
        XCTAssertTrue(post.frameStyle(for: "b").sign)
        XCTAssertEqual(post.photoStyleTable["b"]?.sign, true)
        // Its own size is its own.
        var small = bigger.mark
        small.signSize = 0.15
        post.photoMarks?["b"] = PhotoMark(fields: [.size, .look], values: small)
        XCTAssertEqual(post.frameStyle(for: "b").signSize, 0.15)
        XCTAssertEqual(post.frameStyle(for: "b").markLook, bigger.markLook)

        XCTAssertEqual(try JSONDecoder().decode(Post.self, from: JSONEncoder().encode(post)), post)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(post)) as! [String: Any]
        json.removeValue(forKey: "photoMarks")
        XCTAssertNil(try JSONDecoder().decode(Post.self, from: JSONSerialization.data(withJSONObject: json)).photoMarks)

        let project = Project(name: "郊游", posts: [post])
        let next = project.startingLook(cid: nil, for: .mo, first: .xhs, settings: AppSettings())
        XCTAssertEqual(next.marks?["a"]?.fields, [.look, .place])
        XCTAssertEqual(next.marks?["b"]?.fields, [.size, .look])
    }

    func testStyleReachesEveryPhoto() throws {
        var look = FrameStyle.preset(.white)
        look.mark = .builtin(.quiet)
        var own = look.mark
        own.markLook = .dark
        own.signPlace = .topLeft
        own.markPlacements = nil
        own.signSize = 0.4
        own.markEffects = MarkEffects()
        own.markEffects?.shadow = MarkEffects.Shadow()
        let fields = own.fields(differingFrom: look.mark)
        XCTAssertEqual(fields, [.look, .place, .size, .effects])
        var film = ManualFields()
        film.film = "Portra 160"
        var a = Post(cid: nil, platform: .xhs, ids: ["p1", "p2", "p3"], aspect: .original, caption: Caption())
        a.style = look
        a.photoMarks = ["p1": PhotoMark(fields: fields, values: own)]
        a.photoMarkLooks = ["p2": .white]
        a.photoMarkPlaces = ["p3": MarkPlacement(place: .left)]
        // The first photo's own frame carries a line typed for it and leaves the place out; the second's is only black.
        var titled = FrameStyle.preset(.black)
        titled.custom = "第一站"
        titled.show.location.toggle()
        a.photoFrames = ["p1": titled.frameOnly, "p2": FrameStyle.preset(.black).frameOnly]
        a.photoFacts = ["p1": film]
        a.photoShapes = ["p2": .original]
        // Another draft of the project, sharing the look and the photos' own settings.
        var b = a
        b.id = UUID()
        b.platform = .mo
        var project = Project(name: "郊游", posts: [a, b])
        // Drawn: only the first photo's own size and place; its color and shadow are the post's from the start.
        XCTAssertEqual(a.frameStyle(for: "p1").markEffects, look.markEffects)
        XCTAssertEqual(a.frameStyle(for: "p1").markLook, look.markLook)
        XCTAssertEqual(a.frameStyle(for: "p1").signSize, 0.4)
        XCTAssertEqual(a.frameStyle(for: "p1").placement(for: .landscape).place, .topLeft)
        XCTAssertEqual(a.frameStyle(for: "p2").markLook, look.markLook, "the older 仅这张 color is not used")

        // 样式 sets a plate: every photo has it; the first photo's own shadow goes from what it keeps.
        var plated = look
        plated.markEffects = MarkEffects()
        plated.markEffects?.plate = MarkEffects.Plate()
        XCTAssertEqual(project.putLook(plated, looks: a.photoMarkLooks, places: a.photoMarkPlaces, on: a.id, follow: [.effects]), 2)
        for post in project.posts {
            XCTAssertEqual(post.frameStyle(for: "p1").markEffects, plated.markEffects)
            XCTAssertEqual(post.frameStyle(for: "p2").markEffects, plated.markEffects)
            XCTAssertEqual(post.photoMarks?["p1"]?.fields, [.look, .place, .size])
            XCTAssertEqual(post.frameStyle(for: "p1").markLook, plated.markLook)
            XCTAssertEqual(post.frameStyle(for: "p2").markLook, plated.markLook)
        }

        // 样式 sets the color: the photos' own colors go, the older 仅这张 one too. The rest stays.
        var white = plated
        white.markLook = .white
        project.putLook(white, looks: project.posts[0].photoMarkLooks, places: a.photoMarkPlaces, on: a.id, follow: [.look])
        for post in project.posts {
            XCTAssertNil(post.photoMarkLooks)
            XCTAssertEqual(post.photoMarks?["p1"]?.fields, [.place, .size])
            XCTAssertEqual(post.frameStyle(for: "p1").markLook, .white)
            XCTAssertEqual(post.frameStyle(for: "p1").placement(for: .landscape).place, .topLeft)
            XCTAssertEqual(post.frameStyle(for: "p1").template, .black)
            XCTAssertEqual(post.photoFacts?["p1"]?.film, "Portra 160")
            XCTAssertEqual(post.photoShapes?["p2"], .original)
        }

        var moved = white
        moved.template = .film135
        moved.signPlace = .bottomRight
        moved.signSize = 0.3
        project.putLook(moved, looks: nil, places: a.photoMarkPlaces, on: a.id, follow: [.place, .size], followFrame: true)
        for post in project.posts {
            XCTAssertEqual(post.photoMarks?["p1"]?.fields, [.place, .size])
            XCTAssertEqual(post.frameStyle(for: "p1").placement(for: .landscape).place, .topLeft)
            XCTAssertEqual(post.frameStyle(for: "p1").signSize, 0.4)
            XCTAssertEqual(post.frameStyle(for: "p2").placement(for: .landscape).place, .bottomRight)
            XCTAssertEqual(post.frameStyle(for: "p2").signSize, 0.3)
            XCTAssertEqual(post.frameStyle(for: "p3").placement(for: .portrait).place, .left)
            XCTAssertEqual(post.frameStyle(for: "p3").signSize, 0.3)
            XCTAssertEqual(post.photoFrames?.keys.sorted(), ["p1"])
            XCTAssertEqual(post.frameStyle(for: "p1").template, .film135)
            XCTAssertEqual(post.frameStyle(for: "p1").custom, "第一站", "the line typed for the photo went with the frame")
            XCTAssertEqual(post.frameStyle(for: "p1").show.location, !FieldToggles().location)
            XCTAssertEqual(post.frameStyle(for: "p2").template, .film135)
            XCTAssertEqual(post.frameStyle(for: "p1").manual.film, "Portra 160")
            XCTAssertEqual(post.photoShapes?["p2"], .original)
        }
        // The next frame 样式 sets reaches it the same way.
        var framed = moved
        framed.template = .white
        project.putLook(framed, looks: nil, places: a.photoMarkPlaces, on: a.id, followFrame: true)
        XCTAssertEqual(project.posts[1].frameStyle(for: "p1").template, .white)
        XCTAssertEqual(project.posts[1].frameStyle(for: "p1").custom, "第一站")

        // A plain 完成, nothing set: what the photos keep stays.
        project.drafts[0].photoMarks = ["p2": PhotoMark(fields: [.look], values: own)]
        project.putLook(moved, looks: nil, places: nil, on: a.id)
        XCTAssertEqual(project.posts[0].photoMarks?["p2"]?.fields, [.look])
    }

    func testOnePhotoKeepsWhatItSetItself() throws {
        var post = MarkSettings.builtin(.quiet)
        post.signPlace = .topLeft
        // Its record: a color and a shadow from before (unused now) and a place that happens to be the post's.
        var kept = post
        kept.markLook = .dark
        kept.markEffects = MarkEffects()
        kept.markEffects?.shadow = MarkEffects.Shadow()
        let existing = PhotoMark(fields: [.look, .effects, .place], values: kept)
        // Only the size changed here.
        var draft = post
        draft.signSize = 0.5
        let saved = try XCTUnwrap(PhotoMark.saving(existing, draft: draft, changed: [.size], reverted: false, legacyPlace: nil))
        XCTAssertEqual(saved.fields, [.look, .effects, .place, .size], "nothing it kept was dropped")
        XCTAssertEqual(saved.values.markLook, .dark)
        XCTAssertEqual(saved.values.signSize, 0.5)
        // Its place stays its own when the post's moves.
        var moved = post
        moved.signPlace = .bottomRight
        XCTAssertEqual(saved.used?.applied(to: moved).signPlace, .topLeft)
        XCTAssertEqual(saved.used?.applied(to: moved).markLook, moved.markLook, "its color is not used")
        // A size set equal to the post's is its own too.
        let same = try XCTUnwrap(PhotoMark.saving(nil, draft: post, changed: [.size], reverted: false, legacyPlace: nil))
        XCTAssertEqual(same.fields, [.size])
        // Nothing set here: nothing to write but what it had.
        XCTAssertEqual(PhotoMark.saving(existing, draft: post, changed: [], reverted: false, legacyPlace: nil), existing)
        XCTAssertNil(PhotoMark.saving(nil, draft: post, changed: [], reverted: false, legacyPlace: nil))
        // 复原: its own size and position go, the unused parts stay; set again after it, they are its own again.
        let reverted = try XCTUnwrap(PhotoMark.saving(saved, draft: post, changed: [], reverted: true, legacyPlace: nil))
        XCTAssertEqual(reverted.fields, [.look, .effects])
        XCTAssertNil(reverted.used)
        let again = try XCTUnwrap(PhotoMark.saving(saved, draft: draft, changed: [.size], reverted: true, legacyPlace: nil))
        XCTAssertEqual(again.fields, [.look, .effects, .size])
        // An older 仅这张 position moves in when the size is set, unless the place was set here or 复原 was tapped.
        let legacy = MarkPlacement(place: .left)
        let moved1 = try XCTUnwrap(PhotoMark.saving(nil, draft: draft, changed: [.size], reverted: false, legacyPlace: legacy))
        XCTAssertEqual(moved1.fields, [.size, .place])
        XCTAssertEqual(moved1.used?.applied(to: post).signPlace, .left)
        var dragged = draft
        dragged.signPlace = .center
        dragged.signCenter = CGPoint(x: 0.3, y: 0.6)
        let moved2 = try XCTUnwrap(PhotoMark.saving(nil, draft: dragged, changed: [.place], reverted: false, legacyPlace: legacy))
        XCTAssertEqual(moved2.used?.applied(to: post).signCenter, CGPoint(x: 0.3, y: 0.6))
        XCTAssertNil(PhotoMark.saving(nil, draft: post, changed: [], reverted: true, legacyPlace: legacy))
    }

    func testDraftKeptApartBecomesTheSharedLook() throws {
        var group = FrameStyle.preset(.signature)
        group.markLook = .auto
        var mine = FrameStyle.preset(.none)
        mine.mark = .builtin(.quiet)
        mine.markLook = .white
        mine.markEffects = MarkEffects()
        mine.markEffects?.shadow = MarkEffects.Shadow()
        var xhs = Post(cid: nil, platform: .xhs, ids: ["a", "b", "c"], aspect: .original, caption: Caption())
        xhs.style = group
        xhs.style?.canvas = .r3x4
        var dy = xhs
        dy.id = UUID()
        dy.platform = .dy
        dy.style?.canvas = .r9x16
        var mo = Post(cid: nil, platform: .mo, ids: ["a", "b"], aspect: .original, caption: Caption())
        mo.style = mine
        mo.ownStyle = true
        // The group's own size for a, place for b and c, facts for c; this draft's own place for a, frame for b and an
        // older 仅这张 place for b.
        var big = group.mark
        big.signSize = 0.5
        var left = mine.mark
        left.signPlace = .left
        left.markPlacements = nil
        var topRight = group.mark
        topRight.signPlace = .topRight
        topRight.markPlacements = nil
        var film = ManualFields()
        film.film = "Portra 160"
        xhs.photoMarks = ["a": PhotoMark(fields: [.size], values: big), "b": PhotoMark(fields: [.place], values: topRight),
                          "c": PhotoMark(fields: [.place], values: left)]
        xhs.photoFacts = ["c": film]
        dy.photoMarks = xhs.photoMarks
        dy.photoFacts = xhs.photoFacts
        mo.photoMarks = ["a": PhotoMark(fields: [.place], values: left)]
        mo.photoMarkPlaces = ["b": MarkPlacement(place: .bottomLeft)]
        mo.photoFrames = ["b": FrameStyle.preset(.black).frameOnly]
        dy.created = xhs.created.addingTimeInterval(60)
        var gold = ManualFields()
        gold.film = "Gold 200"
        dy.photoFacts = ["a": gold, "c": film]
        dy.photoMarks?["c"] = nil
        var p = Project(name: "柯达金 200", posts: [xhs, dy, mo])

        // 设为项目共用样式, then 完成 (`Store.setPostStyle` with `join`).
        p.join(mo.id)
        XCTAssertNil(p.posts[2].ownStyle)
        XCTAssertEqual(p.putLook(mine, looks: nil, places: nil, on: mo.id, photoSettings: false), 3)
        for post in p.posts {
            let a = post.frameStyle(for: "a")
            XCTAssertEqual(a.template, .none, "\(post.platform)")
            XCTAssertEqual(a.markLook, .white)
            XCTAssertEqual(a.markEffects, mine.markEffects)
            XCTAssertEqual(a.signSize, 0.5, "the group's own size for a stays")
            XCTAssertEqual(a.placement(for: .landscape).place, .left, "this draft's own place for a")
            XCTAssertEqual(post.frameStyle(for: "b").template, .black, "this draft's own frame for b")
            XCTAssertEqual(post.frameStyle(for: "b").placement(for: .landscape).place, .bottomLeft,
                           "this draft's older place for b beats the group's newer one")
        }
        // Nothing the others set is lost: 抖音's film for a stays, 小红书 had none; this draft takes the newest one's.
        XCTAssertEqual(p.posts[1].frameStyle(for: "a").manual.film, "Gold 200")
        XCTAssertNil(p.posts[0].photoFacts?["a"])
        XCTAssertEqual(p.posts[2].frameStyle(for: "a").manual.film, "Gold 200")
        // A photo this draft does not show keeps what each of the others set for it.
        XCTAssertEqual(p.posts[0].frameStyle(for: "c").placement(for: .portrait).place, .left)
        XCTAssertNil(p.posts[1].photoMarks?["c"])
        XCTAssertEqual(p.posts[0].frameStyle(for: "c").manual.film, "Portra 160")
        // Each keeps its 比例; the three share one look now.
        XCTAssertEqual(p.posts.map(\.shape), [.r3x4, .r9x16, .original])
        XCTAssertEqual(p.lookGroup(of: p.posts[0]).count, 3)
    }

    func testOnePhotoChangeLandsOnEachDraftsOwnRecord() throws {
        var look = FrameStyle.preset(.white)
        look.mark = .builtin(.quiet)
        var xhs = Post(cid: nil, platform: .xhs, ids: ["a", "b"], aspect: .original, caption: Caption())
        xhs.style = look
        var dy = xhs
        dy.id = UUID()
        dy.platform = .dy
        // 抖音 keeps its own place and camera for a, and an older 仅这张 place for b; 小红书 nothing.
        var topRight = look.mark
        topRight.signPlace = .topRight
        topRight.markPlacements = nil
        dy.photoMarks = ["a": PhotoMark(fields: [.place], values: topRight)]
        var m6 = ManualFields()
        m6.camera = "Leica M6"
        dy.photoFacts = ["a": m6]
        dy.photoMarkPlaces = ["b": MarkPlacement(place: .left)]
        var p = Project(name: "郊游", posts: [xhs, dy])

        // From 小红书: a's size and its film.
        var bigger = look.mark
        bigger.signSize = 0.4
        var typed = look.manual
        typed.film = "Gold 200"
        p.setPhotoLook(on: xhs.id, photo: "a", mark: (bigger, [.size], false), frame: nil, setsFrame: false,
                       facts: (typed, look.manual, look.manual), shape: nil, setsShape: false)
        XCTAssertEqual(p.posts[0].photoMarks?["a"]?.fields, [.size])
        XCTAssertEqual(p.posts[1].photoMarks?["a"]?.fields, [.place, .size], "抖音's own place for a was lost")
        XCTAssertEqual(p.posts[1].frameStyle(for: "a").placement(for: .landscape).place, .topRight)
        XCTAssertEqual(p.posts[1].frameStyle(for: "a").signSize, 0.4)
        XCTAssertEqual(p.posts[0].photoFacts?["a"]?.film, "Gold 200")
        XCTAssertEqual(p.posts[1].photoFacts?["a"]?.camera, "Leica M6", "抖音's own camera for a was lost")
        XCTAssertEqual(p.posts[1].photoFacts?["a"]?.film, "Gold 200")
        // From 小红书: b's size; 抖音's older place for b goes into its record.
        p.setPhotoLook(on: xhs.id, photo: "b", mark: (bigger, [.size], false), frame: nil, setsFrame: false,
                       facts: nil, shape: nil, setsShape: false)
        XCTAssertEqual(p.posts[1].photoMarks?["b"]?.fields, [.size, .place])
        XCTAssertEqual(p.posts[1].frameStyle(for: "b").placement(for: .portrait).place, .left)
        XCTAssertNil(p.posts[1].photoMarkPlaces)
        XCTAssertEqual(p.posts[0].photoMarks?["b"]?.fields, [.size])
        // 复原 on a: neither keeps a size or place of its own; 抖音's camera stays.
        p.setPhotoLook(on: xhs.id, photo: "a", mark: (look.mark, [], true), frame: nil, setsFrame: false,
                       facts: nil, shape: nil, setsShape: false)
        XCTAssertNil(p.posts[0].photoMarks?["a"])
        XCTAssertNil(p.posts[1].photoMarks?["a"])
        XCTAssertEqual(p.posts[1].photoFacts?["a"]?.camera, "Leica M6")
        // The film typed back to the post's: not this photo's own any more, on either draft.
        p.setPhotoLook(on: xhs.id, photo: "a", mark: nil, frame: nil, setsFrame: false,
                       facts: (look.manual, typed, look.manual), shape: nil, setsShape: false)
        XCTAssertNil(p.posts[0].photoFacts?["a"])
        XCTAssertEqual(p.posts[1].photoFacts?["a"]?.camera, "Leica M6")
        XCTAssertEqual(p.posts[1].photoFacts?["a"]?.film, "")
    }

    func testALookOfNothingKeepsTypedFacts() {
        var framed = FrameStyle.preset(.white)
        framed.manual.camera = "Leica M6"
        let a = Post(cid: UUID(), platform: .xhs, ids: ["a"], aspect: .original, caption: Caption())
        var b = Post(cid: UUID(), platform: .mo, ids: ["b"], aspect: .original, caption: Caption())
        b.style = framed
        var p = Project(name: "郊游", posts: [a, b])
        p.putLook(.preset(.none), looks: nil, places: nil, on: a.id)
        XCTAssertFalse(p.posts[1].styleNow.addsSomething)
        XCTAssertEqual(p.posts[1].styleNow.manual.camera, "Leica M6", "the other collection's typed camera went")
        XCTAssertNil(p.posts[0].style, "nothing drawn, nothing typed: no style")
    }

    func testCollageHasNoBorderRoundIt() throws {
        let W: CGFloat = 1080, H: CGFloat = 1440
        for layout in StitchLayout.allCases {
            for g: CGFloat in [0, 17, 45] {
                let cells = layout.cells(W, H, g)
                let all = cells.dropFirst().reduce(cells[0]) { $0.union($1) }
                XCTAssertEqual(all.minX, 0, accuracy: 0.01, "\(layout) \(g)")
                XCTAssertEqual(all.minY, 0, accuracy: 0.01, "\(layout) \(g)")
                XCTAssertEqual(all.maxX, W, accuracy: 0.01, "\(layout) \(g)")
                XCTAssertEqual(all.maxY, H, accuracy: 0.01, "\(layout) \(g)")
                // Neighbours are `g` apart, never overlapping: what the cells cover is the picture less the gaps.
                for (i, a) in cells.enumerated() {
                    for b in cells[(i + 1)...] {
                        XCTAssertFalse(a.insetBy(dx: 0.01, dy: 0.01).intersects(b), "\(layout) cells overlap")
                    }
                }
                if g == 0 {
                    let area = cells.reduce(0) { $0 + $1.width * $1.height }
                    XCTAssertEqual(area, W * H, accuracy: 1, "\(layout): seamless covers the whole picture")
                }
            }
        }
    }

    func testAnotherFrameKeepsTheWatermark() {
        var s = FrameStyle.preset(.none)
        s.mark = .builtin(.quiet)
        s.signSize = 0.6
        s.markEffects = MarkEffects()
        s.markEffects?.plate = MarkEffects.Plate()
        s.sign = false
        let framed = s.switched(keepingMarkTo: .white)
        XCTAssertEqual(framed.template, .white)
        XCTAssertEqual(framed.mark, s.mark)
        s.sign = true
        XCTAssertEqual(s.switched(keepingMarkTo: .film135).mark, s.mark)
    }

    @MainActor
    func testPreviewSizeFollowsTheShapeWithinLimits() {
        let original = CanvasSpec.original(long: 1440)
        XCTAssertEqual(RenderedPreview.renderLong(width: 1600, canvas: original, photoRatio: 0.56), (1600 / 0.56).rounded())
        XCTAssertEqual(RenderedPreview.renderLong(width: 1600, canvas: original, photoRatio: 1.5), 1600)
        XCTAssertEqual(RenderedPreview.renderLong(width: 1600, canvas: original, photoRatio: 0.05), 3200)
        XCTAssertEqual(RenderedPreview.renderLong(width: 300, canvas: .fixed(.r3x4), photoRatio: 0.05), 400)
        XCTAssertEqual(RenderedPreview.renderLong(width: 300, canvas: .fixed(.r9x16), photoRatio: 3), (300 / (9.0 / 16.0)).rounded())
    }

    @MainActor
    func testPageTakesTheCardsShapeAtOriginal() {
        let item = PItem(id: "page-shape", w: 1500, h: 2000)
        var st = FrameStyle.preset(.filmInfo)
        st.border = 0.08
        let drawn = FrameRenderer.render(photo: gradient(300, 400, .orange, .blue), style: st, info: PhotoInfo().merged(with: item),
                                         canvas: CanvasSpec(.original, style: st), signature: SignatureSettings(text: "studio"))
        let shape = RenderedPreview.shape(of: item, style: st, aspect: .original)
        XCTAssertEqual(shape, drawn.size.width / drawn.size.height, accuracy: 0.004)
        XCTAssertGreaterThan(shape, 0.76, "the card is wider than the 3:4 photo")
        XCTAssertEqual(RenderedPreview.shape(of: item, style: st, aspect: .r3x4), 0.75, accuracy: 0.001)
    }

    func testWatermarkOnlyTemplatesBecomeMyWatermarks() throws {
        var s = AppSettings()
        var sig = FrameStyle.preset(.signature)
        sig.wordTracking = 0.05
        var bare = FrameStyle.preset(.none)
        bare.sign = true
        var framed = FrameStyle.preset(.white)
        framed.sign = true
        s.savedStyles = [sig.savedTemplate(named: "松树林"), bare.savedTemplate(named: "素"), framed.savedTemplate(named: "红石林·河谷")]
        var veil = FrameStyle.preset(.signature)
        veil.mark = .builtin(.veil)
        var quiet = FrameStyle.preset(.white)
        quiet.mark = .builtin(.quiet)
        quiet.signSize = 0.167
        s.lastStyles = ["mo": veil, "xhs": quiet, "dy": .preset(.film135)]
        Store.marksApart(&s)
        XCTAssertEqual(s.savedMarks?.map(\.name), ["松树林", "素"])
        XCTAssertEqual(s.savedMarks?.first?.mark.wordTracking, 0.05)
        XCTAssertEqual(s.savedMarks?.first?.mark.sign, true)
        XCTAssertEqual(s.savedStyles?.map(\.name), ["红石林·河谷"])
        XCTAssertEqual(s.markByUse?["quiet"]?.signSize, 0.167)
        XCTAssertEqual(s.markByUse?["veil"]?.markUse, .veil)
        XCTAssertNil(s.markByUse?["cover"])
        let once = s
        Store.marksApart(&s)
        XCTAssertEqual(s, once, "running it again changes nothing")
        // Older settings without the new keys read back.
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(AppSettings())) as! [String: Any]
        json.removeValue(forKey: "savedMarks")
        json.removeValue(forKey: "markByUse")
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(back.savedMarks)
        XCTAssertNil(back.markByUse)
    }

    func testKitMarksFoldIntoTheirKinds() {
        var s = AppSettings()
        func kit(_ use: MarkUse?, size: Double) -> MarkSettings {
            var m = MarkSettings()
            m.source = .kit("studio")
            m.markUse = use
            m.signSize = size
            return m
        }
        var credit = kit(.quiet, size: 0.2)
        credit.markWith = "XIAOXI"
        s.savedMarks = [SavedMark(name: "松树林", mark: kit(nil, size: 0.167)), SavedMark(name: "小池塘", mark: kit(.quiet, size: 0.145)),
                        SavedMark(name: "合作", mark: credit), SavedMark(name: "我的图片", mark: .image("a.png")),
                        SavedMark(name: "大", mark: kit(.veil, size: 0.7))]
        s.markByUse = ["kit.studio.quiet": kit(.quiet, size: 0.22)]
        Store.marksKinds(&s)
        XCTAssertEqual(s.savedMarks?.map(\.name), ["合作", "我的图片"])
        XCTAssertEqual(s.retiredMarks?.map(\.name), ["松树林", "小池塘", "大"])
        XCTAssertEqual(s.markByUse?["kit.studio.quiet"]?.signSize, 0.22, "what 落款 was last used with stays")
        XCTAssertEqual(s.markByUse?["kit.studio.cover"]?.signSize, 0.7, "大字标 starts from the saved 大而淡")
        XCTAssertEqual(MarkUse.kinds.map(\.label), ["落款", "大字标", "枫叶"])
        let once = s
        Store.marksKinds(&s)
        XCTAssertEqual(s, once, "running it again changes nothing")
        let leaf = SavedMark(id: MarkSync.stableID("pubflow.kit-picture.studio.leaf"), name: "Studio 枫叶", mark: .image("kit-studio-leaf.png"))
        Store.marksBack(&s, kitPictures: [leaf])
        XCTAssertEqual(s.savedMarks?.map(\.name), ["合作", "我的图片", "松树林", "小池塘", "大", "Studio 枫叶"])
        XCTAssertNil(s.retiredMarks)
        let back = s
        Store.marksBack(&s, kitPictures: [leaf])
        XCTAssertEqual(s, back, "running it again changes nothing")
    }

    func testFrameAsksForWhatItPrints() {
        XCTAssertEqual(FrameTemplate.film135.infoRows, [.film])
        XCTAssertEqual(FrameTemplate.none.infoRows, [])
        XCTAssertTrue(FrameTemplate.bar.infoRows.contains(.camera))
        XCTAssertTrue(FrameTemplate.bar.infoRows.contains(.params))
        XCTAssertFalse(FrameTemplate.white.infoRows.contains(.camera))
        XCTAssertEqual(FrameTemplate.retroDate.infoRows, [.date])
    }

    func testStandalonePhotoStyleRoundTrips() throws {
        let styled = PItem(id: "a", w: 30, h: 20, photoStyle: .preset(.signature))
        let other = PItem(id: "b", w: 20, h: 30)
        let model = Project(name: "Test", items: [styled, other])
        let saved = try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(model))
        XCTAssertEqual(saved.item("a")?.photoStyle?.template, .signature)
        XCTAssertNil(saved.item("b")?.photoStyle)
    }

    /// Older posts drew with their collection's style; `frameStyle(_:)` still reads them that way (to move them).
    func testOlderPostsReadTheirCollectionsStyle() {
        let c = PCollection(name: "Film", ids: ["a", "b"], look: .sprocket, sign: true, stock: "Portra", photoMarkLooks: ["a": .dark])
        var post = Post(cid: c.id, platform: .xhs, ids: ["b", "a"], aspect: .r3x4, caption: Caption())
        XCTAssertEqual(post.frameStyle(c), c.frameStyle)
        post.sign = false
        XCTAssertFalse(post.frameStyle(c).sign)
        post.sign = nil
        post.look = .paper
        XCTAssertEqual(post.frameStyle(c).template, .polaroid)
        XCTAssertEqual(post.frameStyle(c).manual.film, "Portra")
        post.style = .preset(.bar)
        XCTAssertEqual(post.frameStyle(c), .preset(.bar))
    }

    func testStylesMoveOntoPosts() throws {
        var signed = FrameStyle.preset(.white)
        signed.sign = true
        signed.markUse = .cover
        var hu = PCollection(name: "松树林", ids: ["a", "b"], style: .preset(.signature))
        hu.photoMarkLooks = ["a": .dark]
        let kashi = PCollection(name: "城中广场", ids: ["c"], style: signed)
        let plain = PCollection(name: "冰川", ids: ["d"], style: .preset(.white))
        var draft = Post(cid: hu.id, platform: .xhs, ids: ["a", "b"], aspect: .r3x4, caption: Caption())
        draft.style = {
            var s = FrameStyle.preset(.black)
            s.bg = "#0E0E0E"; s.ink = "#C9C6BE"; s.bottom = 0.06; s.textScale = 1.4
            return s
        }()
        draft.created = Date(timeIntervalSince1970: 100)
        var sent = Post(cid: hu.id, platform: .mo, ids: ["a"], aspect: .r4x5, caption: Caption())
        sent.style = .preset(.black)
        sent.records = [PubRecord(id: "j1")]
        sent.created = Date(timeIntervalSince1970: 50)
        var old = Project(name: "郊游 · 胶片", collections: [hu, kashi, plain])
        old.legacyPosts = [draft, sent]

        var settings = AppSettings()
        var moved = Store.stylesOnPosts(old, settings: &settings)
        moved.drafts = (moved.legacyPosts ?? []).map(DraftMigration.alone)
        XCTAssertEqual(moved.posts[0].style?.template, .signature, "the draft shows the collection's latest look")
        XCTAssertNil(moved.posts[0].style?.canvas, "the collection's shape, not the 3:4 the draft was made with")
        XCTAssertEqual(moved.posts[0].aspect, .original)
        XCTAssertEqual(moved.posts[0].photoMarkLooks, ["a": .dark])
        XCTAssertEqual(moved.posts[1].style?.template, .black, "a sent post keeps what it went out with")
        XCTAssertEqual(moved.posts[1].style?.canvas, .r4x5, "and the shape it went out in")
        XCTAssertEqual(moved.posts[1].aspect, .original)
        XCTAssertEqual(settings.savedStyles?.map(\.name), ["松树林", "城中广场"], "every collection given a signature")
        XCTAssertEqual(settings.savedStyles?.last?.markUse, .cover)
        XCTAssertEqual(settings.savedStyles?.last?.manual, ManualFields())
        let last = Store.lastStyles([moved])
        XCTAssertEqual(last?["xhs"]?.template, .signature)
        XCTAssertEqual(last?["mo"]?.template, .black)
        XCTAssertNil(last?["dy"])
        // Running it again changes nothing more.
        var again = settings
        XCTAssertEqual(Store.stylesOnPosts(moved, settings: &again).legacyPosts, moved.legacyPosts)
        XCTAssertEqual(again.savedStyles, settings.savedStyles)

        // Sorting: going out first, then drafts (newest first), then not sent, then sent.
        var newer = draft
        newer.id = UUID()
        newer.created = Date(timeIntervalSince1970: 200)
        var failed = sent
        failed.id = UUID()
        failed.records = [PubRecord(id: "j2", error: "没连上")]
        var going = sent
        going.id = UUID()
        going.records = [PubRecord(id: "j3", platforms: ["xhs": PubPlatform(state: .queued)])]
        XCTAssertEqual([sent, draft, failed, newer, going].sortedForRow.map(\.id), [going.id, newer.id, draft.id, failed.id, sent.id])
    }

    func testChangingMarkUsePreservesSelectedLook() {
        var style = FrameStyle.preset(.signature)
        XCTAssertNil(style.markLook)
        style.applyMarkUse(.quiet)
        XCTAssertEqual(style.markLook, .auto)
        for look in MarkLook.allCases {
            style.markLook = look
            style.applyMarkUse(.cover, for: .portrait)
            XCTAssertEqual(style.markLook, look)
            style.applyMarkUse(.leaf)
            XCTAssertEqual(style.markLook, look)
            XCTAssertEqual(style.signSize, MarkUse.leaf.size)
        }
    }

    @MainActor
    func testVideoKeyTracksPhotoLooksForIncludedAssets() {
        let a = PItem(id: "a", w: 100, h: 100)
        let b = PItem(id: "b", w: 100, h: 100)
        var c = PCollection(name: "Video", ids: ["a", "b", "c"])
        // The music video draws the photos it shows in their own styles (`VideoEdit.mark`): their looks are in the key,
        // a look of a photo it does not show is not.
        func key(_ own: [String: FrameStyle] = [:]) -> String {
            let styles = Dictionary(uniqueKeysWithValues: c.ids.map { ($0, own[$0] ?? c.frameStyle(for: $0)) })
            let source = VideoSource(ids: ["b", "a"], items: ["a": a, "b": b], styles: styles, signature: SignatureSettings(text: "studio"))
            return VideoMaker.key(edit: VideoEdit(), source: source, song: nil)
        }
        let initial = key()
        c.photoMarkLooks = ["a": .dark, "b": .white]
        let picked = key()
        XCTAssertNotEqual(initial, picked)
        c.photoMarkLooks?["c"] = .glass
        XCTAssertEqual(key(), picked)
        c.photoMarkLooks = ["a": .white, "b": .dark]
        XCTAssertNotEqual(key(), picked)
        c.photoMarkLooks = nil
        XCTAssertEqual(key(), initial)
        let mixed = ["a": FrameStyle.preset(.white), "b": .preset(.black)]
        XCTAssertNotEqual(key(mixed), initial)
        XCTAssertEqual(key(mixed.merging(["c": .preset(.bar)]) { $1 }), key(mixed))
        XCTAssertNotEqual(key(["a": .preset(.black), "b": .preset(.white)]), key(mixed))
    }

    func testLookMapping() {
        let map: [(Look, FrameTemplate)] = [(.none, .none), (.white, .white), (.black, .black), (.film, .film135),
                                            (.sprocket, .film135), (.paper, .polaroid), (.info, .bar)]
        for (look, t) in map {
            var c = PCollection(name: "x")
            c.look = look
            XCTAssertEqual(c.frameStyle.template, t, "\(look)")
        }
        var c = PCollection(name: "x")
        c.style = FrameStyle.preset(.glass)
        c.look = .black
        XCTAssertEqual(c.frameStyle.template, .glass, "a saved style wins over the old look")
    }

    func testSwitchKeepsHandFields() {
        var s = FrameStyle.preset(.bar)
        s.manual.camera = "Nikon F3"
        s.manual.film = "Kodak Gold 200"
        s.brand = "NIKON"
        s.border = 0.15
        let t = s.switched(to: .polaroid)
        XCTAssertEqual(t.template, .polaroid)
        XCTAssertEqual(t.manual.camera, "Nikon F3")
        XCTAssertEqual(t.manual.film, "Kodak Gold 200")
        XCTAssertEqual(t.brand, "NIKON")
        XCTAssertEqual(t.border, FrameStyle.preset(.polaroid).border)
    }

    // MARK: 比例 and 我的模板

    /// The 比例 picked in the style editor is saved with the style, and every place that draws a collection uses it.
    func testRatioIsPartOfTheStyle() throws {
        let dec = JSONDecoder()
        // Older saves have none: 原比例. A style without one writes no key, so old files read back the same.
        let old = try dec.decode(FrameStyle.self, from: Data(#"{"template":"white"}"#.utf8))
        XCTAssertNil(old.canvas)
        XCTAssertEqual(old.shapeLabel, "原比例")
        XCTAssertNil(try dec.decode(FrameStyle.self, from: Data(#"{"template":"white","canvas":"original"}"#.utf8)).canvas)
        XCTAssertEqual(try dec.decode(FrameStyle.self, from: Data(#"{"template":"white","canvas":"hexagon"}"#.utf8)).canvas, nil)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(FrameStyle.preset(.white)), as: UTF8.self).contains("canvas"))
        var st = FrameStyle.preset(.white)
        st.canvas = .r3x4
        XCTAssertEqual(try dec.decode(FrameStyle.self, from: JSONEncoder().encode(st)), st)
        XCTAssertEqual(st.shapeLabel, "3:4")
        // Switching templates, or back to a template's defaults, keeps it.
        XCTAssertEqual(st.switched(to: .polaroid).canvas, .r3x4)
        XCTAssertEqual(st.switched(to: .signature).canvas, .r3x4)
        XCTAssertEqual(st.withDefaults(of: .white, keeping: st).canvas, .r3x4)

        // 存到相簿 and the screens draw the style's 比例; a post's own 比例 wins; a post at 原比例 follows the style.
        XCTAssertEqual(st.canvasSpec(long: 3072).size, CGSize(width: 2304, height: 3072))
        XCTAssertNil(FrameStyle.preset(.white).canvasSpec(long: 3072).size)
        XCTAssertEqual(CanvasSpec(.original, style: st).size, CGSize(width: 1080, height: 1440))
        XCTAssertEqual(CanvasSpec(.r1x1, style: st).size, CGSize(width: 1080, height: 1080))
        XCTAssertNil(CanvasSpec(.original, style: .preset(.white)).size)
        XCTAssertEqual(CanvasSpec.published(.original, style: st, large: true).size, CGSize(width: 1440, height: 1920))
        XCTAssertEqual(CanvasSpec.published(.r3x4, style: .preset(.white), large: true).size, CGSize(width: 1440, height: 1920))
        var square = st
        square.canvas = .r1x1
        XCTAssertEqual(CanvasSpec.published(.original, style: square, large: true).size, CGSize(width: 1080, height: 1080))

        // A landscape photo on a white 3:4 card: the picture is 3:4 and the whole photo is in it.
        let photo = gradient(600, 400, .orange, .blue)
        for canvas in [st.canvasSpec(long: 1440), CanvasSpec(.original, style: st)] {
            let out = FrameRenderer.renderWithReport(photo: photo, style: st, info: PhotoInfo(), canvas: canvas, signature: SignatureSettings(text: "studio"))
            XCTAssertEqual(out.size.width / out.size.height, 0.75, accuracy: 0.002)
            XCTAssertEqual(out.photoRect.width / out.photoRect.height, 1.5, accuracy: 0.01)
        }

        XCTAssertEqual(FrameStyle.followShape([st, square]), "各按样式")
        XCTAssertEqual(FrameStyle.followShape([]), "原比例")
    }

    /// 我的模板 keeps the whole look (frame, signature usage, place, size, color, 比例) and leaves the typed-in facts
    /// with each post; 用到其他发布稿 puts one look on several posts at once.
    func testSavedTemplateCarriesTheLookAndSpreads() throws {
        var look = FrameStyle.preset(.white)
        look.canvas = .r3x4
        look.sign = true
        look.markUse = .cover
        look.markLook = .auto
        look.signSize = 0.354
        look.setPlacement(MarkPlacement(place: .center, center: CGPoint(x: 0.12, y: 0.93)), for: .landscape)
        look.manual.film = "Kodak Vision3 250D"
        look.manual.camera = "Arriflex 416"
        look.custom = "STUDIO"

        let t = look.savedTemplate(named: "极简白边 · 3:4 · 封面")
        XCTAssertNotEqual(t.id, look.id)
        XCTAssertEqual(t.name, "极简白边 · 3:4 · 封面")
        XCTAssertEqual(t.manual, ManualFields(), "a template does not carry one collection's typed-in facts")
        XCTAssertEqual(t.canvas, .r3x4)
        XCTAssertEqual(t.markUse, .cover)
        XCTAssertEqual(t.placement(for: .landscape).center, CGPoint(x: 0.12, y: 0.93))
        var settings = AppSettings()
        settings.savedStyles = [t]
        XCTAssertEqual(try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings)).savedStyles, [t])

        // On another collection: the look comes across, that collection's facts stay.
        var other = FrameStyle.preset(.film135)
        other.manual.film = "Kodak Portra 400"
        other.custom = "郊游"
        let applied = t.applied(keepingFactsOf: other)
        XCTAssertNil(applied.name)
        XCTAssertEqual(applied.template, .white)
        XCTAssertEqual(applied.canvas, .r3x4)
        XCTAssertEqual(applied.markUse, .cover)
        XCTAssertEqual(applied.signSize, 0.354)
        XCTAssertEqual(applied.placement(for: .landscape).center, CGPoint(x: 0.12, y: 0.93))
        XCTAssertEqual(applied.manual, other.manual)
        XCTAssertEqual(applied.custom, "STUDIO", "the template's own line comes with it")
        var plain = t
        plain.custom = ""
        XCTAssertEqual(plain.applied(keepingFactsOf: other).custom, "郊游", "a template without a line keeps the collection's")
        XCTAssertTrue(applied.looksLike(t.applied(keepingFactsOf: applied)), "the strip finds the template a collection uses")

        var a = Post(cid: nil, platform: .xhs, ids: ["1"], aspect: .original, caption: Caption())
        a.style = look
        var b = Post(cid: nil, platform: .mo, ids: ["2"], aspect: .r4x5, caption: Caption())
        b.style = other
        b.photoMarkLooks = ["2": .dark]
        b.ownStyle = true
        var c = Post(cid: nil, platform: .dy, ids: ["3"], aspect: .original, caption: Caption())
        c.records = [PubRecord(id: "went-out")]
        var p = Project(name: "郊游", posts: [a, b, c])
        XCTAssertEqual(p.applyStyle(look, toPosts: [b.id]), 1)
        XCTAssertEqual(p.posts[0].style, look, "the one not picked is untouched")
        let s = p.posts[1].styleNow
        XCTAssertEqual(s.template, .white)
        XCTAssertEqual(s.markUse, .cover)
        XCTAssertEqual(s.placement(for: .landscape).center, CGPoint(x: 0.12, y: 0.93))
        XCTAssertEqual(p.posts[1].shape, .r4x5, "each keeps its own 比例, an older post's shape kept on the side too")
        XCTAssertEqual(p.posts[1].aspect, .original, "…moved into its style")
        // The one that went out shows what went out, given the look or not.
        p.applyStyle(look, toPosts: [c.id])
        XCTAssertEqual(p.posts[2].styleNow, c.styleNow, "a platform that went out changed")
        XCTAssertEqual(p.posts[2].shape, .original)
        XCTAssertEqual(p.posts[1].ownStyle, true, "still kept apart")
        XCTAssertEqual(p.posts[1].styleNow.manual.film, "Kodak Portra 400")
        XCTAssertEqual(p.posts[1].photoMarkLooks, ["2": .dark])
        XCTAssertEqual(p.posts[1].frameStyle(for: "2").markLook, look.markLook)
        XCTAssertEqual(p.posts[2].styleNow.manual, ManualFields(), "another post's facts do not spread")
        XCTAssertEqual(try JSONDecoder().decode(Project.self, from: JSONEncoder().encode(p)), p)
    }

    // MARK: EXIF

    static func jpegWithExif() throws -> Data {
        let img = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 200)).image { ctx in
            UIColor.orange.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
        }
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        let props: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Hasselblad", kCGImagePropertyTIFFModel: "X2D 100C"],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifLensModel: "XCD 28P", kCGImagePropertyExifFocalLength: 28.0, kCGImagePropertyExifFNumber: 2.4,
                kCGImagePropertyExifExposureTime: 0.01, kCGImagePropertyExifISOSpeedRatings: [200],
                kCGImagePropertyExifDateTimeOriginal: "2023:08:01 05:09:22",
            ],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 52.2206, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 124.0814, kCGImagePropertyGPSLongitudeRef: "W",
            ],
        ]
        CGImageDestinationAddImage(dest, try XCTUnwrap(img.cgImage), props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
    }

    func testPhotoInfoReadsExif() throws {
        let data = try Self.jpegWithExif()
        let src = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let p = PhotoInfo.read(src)
        XCTAssertEqual(p.make, "Hasselblad")
        XCTAssertEqual(p.model, "X2D 100C")
        XCTAssertEqual(p.lens, "XCD 28P")
        XCTAssertEqual(p.focal, 28)
        XCTAssertEqual(p.aperture, 2.4)
        XCTAssertEqual(p.shutter ?? 0, 0.01, accuracy: 1e-6)
        XCTAssertEqual(p.iso, 200)
        XCTAssertNotNil(p.date)
        XCTAssertEqual(p.lat ?? 0, 52.2206, accuracy: 1e-3)
        XCTAssertEqual(p.lon ?? 0, -124.0814, accuracy: 1e-3)

        var st = FrameStyle.preset(.barDate)
        st.show.lens = true
        let f = FrameFields.resolve(p, st)
        XCTAssertEqual(f.camera, "Hasselblad X2D 100C")
        XCTAssertEqual(f.params, "28mm  f/2.4  1/100s  ISO200")
        XCTAssertEqual(f.date, "2023.08.01 05:09")
        XCTAssertEqual(f.gps, "52°13'14\"N 124°04'53\"W")
        XCTAssertEqual(f.brand?.id, "HASSELBLAD")
        XCTAssertEqual(f.retroDate, "'23 8 1")

        // Optional: keep the file for a simulator photo library (UI tests).
        if let out = env["PUBFLOW_STYLE_OUT"] {
            try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
            try? data.write(to: URL(fileURLWithPath: out).appendingPathComponent("exif-sample.jpg"))
        }
    }

    func testManualFieldsFillTheGaps() {
        var st = FrameStyle.preset(.bar)
        st.manual = ManualFields()
        st.manual.camera = "Nikon F3"
        st.manual.film = "Kodak Portra 400"
        st.manual.aperture = "2.8"
        st.manual.shutter = "125"
        st.manual.iso = "400"
        st.manual.focal = "50"
        let film = FrameFields.resolve(PhotoInfo(), st)
        XCTAssertEqual(film.camera, "Nikon F3")
        XCTAssertEqual(film.film, "KODAK PORTRA 400")
        XCTAssertEqual(film.params, "50mm  f/2.8  1/125s  ISO400")
        XCTAssertEqual(film.brand?.id, "NIKON")
        // The camera typed in names the brand over the file's make (a Leica scanned with a Nikon).
        var nikonScan = PhotoInfo()
        nikonScan.make = "NIKON CORPORATION"
        nikonScan.model = "NIKON Z 6_2"
        var leica = st
        leica.manual.camera = "Leica M6"
        XCTAssertEqual(FrameFields.resolve(nikonScan, leica).brand?.id, "LEICA")

        // Typed in, the camera wins over what the file says (a scanner's make and model); left empty, the file's.
        var scan = PhotoInfo()
        scan.make = "EPSON"; scan.model = "Perfection V600"
        XCTAssertEqual(FrameFields.resolve(scan, st).camera, "Nikon F3")
        st.manual.camera = ""
        XCTAssertEqual(FrameFields.resolve(scan, st).camera, "EPSON Perfection V600")
        st.manual.camera = "Nikon F3"

        // Toggles hide fields.
        st.show.params = false
        st.show.camera = false
        let hidden = FrameFields.resolve(PhotoInfo(), st)
        XCTAssertNil(hidden.camera)
        XCTAssertNil(hidden.params)

        XCTAssertEqual(FrameFields.cameraName(make: "NIKON CORPORATION", model: "NIKON Z 6_2"), "NIKON Z 6_2")
        XCTAssertEqual(FrameFields.cameraName(make: "Apple", model: "iPhone 16 Pro"), "iPhone 16 Pro")
        XCTAssertEqual(FrameFields.cameraName(make: "FUJIFILM", model: "X-T5"), "FUJIFILM X-T5")
    }


    /// Every watermark draws its own signature: a kit's, the name in a typeface, a picture, or the camera's brand.
    func testWatermarkTemplatesAndSources() {
        let all = MarkTemplates.all(kits: [])
        XCTAssertEqual(all.map(\.id), ["text.script", "text.sans", "text.serif", "brand.logo", "brand.model", "brand.shotOn"])
        XCTAssertEqual(all.first?.name, "手写签名")
        XCTAssertTrue(all.allSatisfy { $0.start.templateID == $0.id })
        var sig = SignatureSettings(text: "studio")
        sig.text = "sample"
        sig.kit = "studio"
        sig.image = "old.png"
        XCTAssertEqual(sig.source, .kit("studio"))
        XCTAssertEqual(sig.resolved(for: .text(.serif)).kit, nil)
        XCTAssertEqual(sig.resolved(for: .text(.serif)).image, nil)
        XCTAssertEqual(sig.resolved(for: .text(.serif)).style, .serif)
        XCTAssertEqual(sig.resolved(for: .image("logo.png")).image, "logo.png")
        XCTAssertNil(sig.resolved(for: .image("logo.png")).kit)
        XCTAssertEqual(sig.resolved(for: .kit("other")).kit, "other")
        XCTAssertNil(sig.resolved(for: .brand(.logo)).kit)
        XCTAssertEqual(sig.resolved(for: nil), sig, "a watermark naming none draws the settings' signature")
        // A style keeps its watermark's source through the frame switching and coding.
        var st = FrameStyle.preset(.white)
        st.mark = .text(.sans)
        XCTAssertEqual(st.signatureSource, .text(.sans))
        XCTAssertEqual(st.switched(to: .black).signatureSource, .text(.sans))
        let back = try? JSONDecoder().decode(FrameStyle.self, from: JSONEncoder().encode(st))
        XCTAssertEqual(back?.signatureSource, .text(.sans))
        XCTAssertEqual(MarkSettings.image("a.png").markLook, .original, "a picture keeps its own colors")
    }

    /// The camera brand watermark: a typed camera wins over the file's (a scan says the scanner); nothing to say, no
    /// watermark.
    func testBrandWatermarkContent() {
        var st = FrameStyle.preset(.none)
        st.mark = .brand(.model)
        var info = PhotoInfo()
        info.make = "NORITSU KOKI"
        info.model = "EZ Controller"
        st.manual.camera = "Leica M6"
        let c = BrandWatermark.content(st, info)
        XCTAssertEqual(c.brand?.id, "LEICA")
        XCTAssertEqual(c.model, "Leica M6")
        XCTAssertNotNil(BrandWatermark.image(.model, c))
        XCTAssertNotNil(BrandWatermark.image(.logo, c))
        XCTAssertNotNil(BrandWatermark.image(.shotOn, c))
        // The camera typed in names the brand over the scanner's; one the app does not know names none.
        info.make = "NIKON"
        st.manual.camera = "Contax T2"
        XCTAssertEqual(BrandWatermark.content(st, info).brand?.id, "CONTAX")
        st.manual.camera = "Holga 120N"
        XCTAssertNil(BrandWatermark.content(st, info).brand)
        st.manual.camera = ""
        info.make = "FUJIFILM"
        info.model = "X-T5"
        XCTAssertEqual(BrandWatermark.content(st, info).brand?.id, "FUJIFILM")
        // Its own brand and parameters switch: the frame's are not touched.
        st.markBrand = "SONY"
        XCTAssertEqual(BrandWatermark.content(st, info).brand?.id, "SONY")
        XCTAssertEqual(st.brand, FrameStyle.preset(.none).brand)
        XCTAssertEqual(MarkSettings.brand(.model).markParams, true)
        XCTAssertNil(MarkSettings.brand(.logo).markParams)
        var saved = st.mark
        saved.markParams = false
        var other = FrameStyle.preset(.bar)
        other.mark = saved
        XCTAssertEqual(other.markBrand, "SONY", "a 我的水印 brings its brand back")
        XCTAssertEqual(other.markParams, false)
        XCTAssertTrue(other.show.params, "the frame's 参数 stay on")
        st.markBrand = nil
        XCTAssertNil(BrandWatermark.image(.model, style: st, info: PhotoInfo()), "no camera at all: no watermark")
    }

    /// Settings from before each watermark had a source: 我的水印 and the remembered ones take the signature in use, a
    /// picture used as the signature becomes a 我的水印 of its own. Once: running it again changes nothing.
    func testMarksOwnSourceMigration() throws {
        var s = AppSettings()
        s.signature.kit = "studio"
        s.signature.image = "mine.png"
        s.savedMarks = [SavedMark(name: "落款大", mark: .builtin(.quiet))]
        var cover = MarkSettings.builtin(.cover)
        cover.signSize = 0.5
        s.markByUse = ["cover": cover]
        Store.marksOwnSource(&s)
        XCTAssertEqual(s.savedMarks?.first?.mark.source, .kit("studio"))
        XCTAssertEqual(s.savedMarks?.last?.name, "我的图片")
        XCTAssertEqual(s.savedMarks?.last?.mark.source, .image("mine.png"))
        XCTAssertEqual(s.markByUse.map { Array($0.keys) }, ["kit.studio.cover"])
        XCTAssertEqual(s.markByUse?["kit.studio.cover"]?.signSize, 0.5)
        let once = s
        Store.marksOwnSource(&s)
        XCTAssertEqual(s, once, "running it again changes nothing")
        // No kit: remembered 用法 had nothing to draw with and go; 我的水印 take the text.
        var t = AppSettings()
        t.savedMarks = [SavedMark(name: "签名", mark: MarkSettings())]
        t.markByUse = ["quiet": .builtin(.quiet)]
        Store.marksOwnSource(&t)
        XCTAssertEqual(t.savedMarks?.first?.mark.source, .text(t.signature.style))
        XCTAssertNil(t.markByUse)
    }

    func testOnePhotosOwnFrame() {
        var post = Post(cid: nil, platform: .xhs, ids: ["a", "b"], aspect: .original, caption: Caption())
        var look = FrameStyle.preset(.white)
        look.canvas = .r3x4
        look.mark = .text(.script)
        post.style = look
        post.photoFrames = ["b": FrameStyle.preset(.black).frameOnly]
        XCTAssertEqual(post.frameStyle(for: "a").template, .white)
        let b = post.frameStyle(for: "b")
        XCTAssertEqual(b.template, .black)
        XCTAssertEqual(b.canvas, .r3x4, "the photo keeps the post's 比例")
        XCTAssertEqual(b.mark, look.mark, "the photo keeps the post's watermark")
        XCTAssertTrue(post.photoHasOwn("b"))
        XCTAssertFalse(post.photoHasOwn("a"))
        XCTAssertFalse(FrameStyle.preset(.black).frameOnly.sign, "a frame alone has no watermark")
        XCTAssertNil(FrameStyle.preset(.black).frameOnly.canvas)
        // The facts typed for the post reach a photo with its own frame (facts are not part of a frame).
        post.style?.manual.camera = "Leica M6"
        XCTAssertEqual(post.frameStyle(for: "b").manual.camera, "Leica M6", "a frame set for one photo froze the camera")
        var withFacts = FrameStyle.preset(.black)
        withFacts.manual.camera = "Nikon F3"
        XCTAssertEqual(withFacts.frameOnly, FrameStyle.preset(.black).frameOnly)
        // A fact typed for one photo comes apart from its frame: the photo keeps following the post's frame.
        var mineOnly = ManualFields()
        mineOnly.film = "Kodak Portra 400"
        post.photoFacts = ["a": mineOnly]
        XCTAssertEqual(post.frameStyle(for: "a").template, .white)
        XCTAssertEqual(post.frameStyle(for: "a").manual.film, "Kodak Portra 400")
        XCTAssertEqual(post.frameStyle(for: "a").manual.camera, "Leica M6")
        XCTAssertTrue(post.photoHasOwn("a"))
        post.style?.template = .black
        XCTAssertEqual(post.frameStyle(for: "a").template, .black, "a fact typed for a photo held its frame")
        // A film typed for that photo wins over the roll it carries; the post's typed film does not.
        var st = FrameStyle.preset(.white)
        st.show.film = true
        st.manual.film = "Kodak Gold 200"
        var scan = PhotoInfo()
        scan.film = "Kodak Vision3 250D"
        XCTAssertEqual(FrameFields.resolve(scan, st).film, edgeText("Kodak Vision3 250D"))
        XCTAssertEqual(FrameFields.resolve(scan, st.withFacts(mineOnly)).film, edgeText("Kodak Portra 400"))
        XCTAssertNil(st.withFacts(mineOnly).frameOnly.photoFilm, "the flag never reaches a saved frame")
        var typed = ManualFields()
        typed.camera = "Leica M6"
        typed.film = "Kodak Gold 200"
        var mine = typed
        mine.film = "Kodak Portra 400"
        let diff = mine.differing(from: typed)
        XCTAssertEqual(diff.camera, "", "only what this photo typed differently is kept")
        XCTAssertEqual(diff.film, "Kodak Portra 400")
        XCTAssertEqual(diff.over(typed), mine)
    }

    /// 完成 without 恢复项目共用样式 leaves what single photos set on each draft, so an older copy never overwrites what
    /// another draft set since; after a restore they are shared again.
    func testSavingALookLeavesSinglePhotoSettings() {
        var p = Project(name: "t", items: [])
        var a = Post(cid: nil, platform: .xhs, ids: ["x"], aspect: .original, caption: Caption())
        a.photoFrames = ["x": FrameStyle.preset(.black).frameOnly]
        var b = Post(cid: nil, platform: .dy, ids: ["x"], aspect: .original, caption: Caption())
        b.photoFrames = ["x": FrameStyle.preset(.white).frameOnly]
        p.drafts = [a, b].map(DraftMigration.alone)
        p.putLook(.preset(.white), looks: nil, places: nil, on: b.id)
        XCTAssertEqual(p.post(a.id)?.photoFrames?["x"]?.template, .black, "saving B's look overwrote A's frame for x")
        XCTAssertEqual(p.post(b.id)?.photoFrames?["x"]?.template, .white)
        p.putLook(.preset(.white), looks: nil, places: nil, frames: ["x": FrameStyle.preset(.white).frameOnly], on: b.id)
        XCTAssertEqual(p.post(a.id)?.photoFrames?["x"]?.template, .white, "after a restore the frames are shared again")
        var film = ManualFields()
        film.film = "Ilford HP5"
        p.putLook(.preset(.white), looks: nil, places: nil, facts: ["x": film], on: b.id)
        XCTAssertEqual(p.post(a.id)?.photoFacts?["x"]?.film, "Ilford HP5")
        p.putLook(.preset(.white), looks: nil, places: nil, on: b.id)
        XCTAssertEqual(p.post(a.id)?.photoFacts?["x"]?.film, "Ilford HP5", "a plain save dropped a photo's own facts")
    }

    /// 设置 → 出图: those who had picked 1440×1920 publish at 原图画质; everyone else at the platform's size.
    func testPublishQualityDefaults() {
        var s = AppSettings()
        XCTAssertEqual(s.quality, .platform)
        s.output = .large
        XCTAssertEqual(s.quality, .original)
        s.publishQuality = .platform
        XCTAssertEqual(s.quality, .platform)
    }

    /// 原图画质: the canvas grows until the photo in it is at its own pixels (frame round it included), then stays
    /// within the long edge and the pixel budget.
    func testNativeCanvasGrowsToThePhotoThenStaysWithinTheLimits() {
        let probe = CanvasSpec.fixed(.r3x4, width: 480)
        let out = CGSize(width: 480, height: 640)
        let free = Output.FullSize(long: 100_000, pixels: .infinity)
        // The photo showed 400 px wide in the probe and is 4032 wide.
        XCTAssertEqual(Output.nativeCanvas(probe, out: out, grow: 4032.0 / 400, limit: free).px, (480 * 4032.0 / 400).rounded(.down))
        let capped = Output.nativeCanvas(probe, out: out, grow: 4032.0 / 400, limit: Output.FullSize(long: 6000, pixels: .infinity))
        XCTAssertEqual(capped.size?.height ?? 0, 6000, accuracy: 8)
        let budget = Output.nativeCanvas(probe, out: out, grow: 20, limit: .publish)
        XCTAssertLessThanOrEqual((budget.size?.width ?? 0) * (budget.size?.height ?? 0), Output.FullSize.publish.pixels * 1.01)
        let original = Output.nativeCanvas(.original(long: 640), out: CGSize(width: 640, height: 480), grow: 6.3, limit: .album)
        XCTAssertEqual(original.kind, .original)
        XCTAssertEqual(original.px, (640 * 6.3).rounded(.down))
    }

    // MARK: rendering

    private struct Sample {
        let name: String
        let image: CGImage
        let info: PhotoInfo
        let manual: ManualFields
    }

    private func gradient(_ w: Int, _ h: Int, _ a: UIColor, _ b: UIColor) -> CGImage {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: fmt).image { ctx in
            let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [a.cgColor, b.cgColor] as CFArray, locations: [0, 1])!
            ctx.cgContext.drawLinearGradient(g, start: .zero, end: CGPoint(x: w, y: h), options: [])
        }.cgImage!
    }

    private func load(_ path: String) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        let o: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                                  kCGImageSourceThumbnailMaxPixelSize: 1600]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, o as CFDictionary)
    }

    private func samples() -> [Sample] {
        var land: CGImage?, port: CGImage?
        if let dir = env["PUBFLOW_STYLE_PHOTOS"], let files = try? FileManager.default.contentsOfDirectory(atPath: dir) {
            for f in files.sorted() where f.lowercased().hasSuffix(".jpg") {
                guard let im = load(dir + "/" + f) else { continue }
                if im.width > im.height, land == nil { land = im }
                if im.height > im.width, port == nil { port = im }
            }
        }
        let landscape = land ?? gradient(1600, 1067, .systemTeal, .systemIndigo)
        let portrait = port ?? gradient(1067, 1600, .systemOrange, .systemPink)
        let side = min(landscape.width, landscape.height)
        let square = landscape.cropping(to: CGRect(x: (landscape.width - side) / 2, y: 0, width: side, height: side)) ?? gradient(1200, 1200, .systemGreen, .systemBlue)

        var digital = PhotoInfo()
        digital.make = "Hasselblad"; digital.model = "X2D 100C"; digital.lens = "XCD 28P"
        digital.focal = 28; digital.aperture = 2.4; digital.shutter = 0.01; digital.iso = 200
        digital.date = DateComponents(calendar: .current, year: 2025, month: 9, day: 28, hour: 9, minute: 12).date
        digital.lat = 42.00; digital.lon = 111.00; digital.place = "中国 山间小湖"; digital.frame = 12

        var film = PhotoInfo()
        film.date = DateComponents(calendar: .current, year: 2025, month: 9, day: 30, hour: 17, minute: 40).date
        film.lat = 41.00; film.lon = 110.00; film.place = "中国 林间小路"; film.frame = 7
        var hand = ManualFields()
        hand.camera = "Nikon F3"; hand.lens = "Nikkor 50mm f/1.4"; hand.film = "Kodak Portra 400"

        var phone = PhotoInfo()
        phone.make = "Apple"; phone.model = "iPhone 17 Pro"; phone.focal = 24; phone.aperture = 1.78; phone.shutter = 1.0 / 2000; phone.iso = 80
        phone.date = DateComponents(calendar: .current, year: 2025, month: 10, day: 2, hour: 7, minute: 3).date
        phone.lat = 44.00; phone.lon = 113.00; phone.place = "中国 河湾"; phone.frame = 36

        return [Sample(name: "landscape", image: landscape, info: digital, manual: ManualFields()),
                Sample(name: "portrait", image: portrait, info: film, manual: hand),
                Sample(name: "square", image: square, info: phone, manual: ManualFields())]
    }

    private func style(_ t: FrameTemplate, _ s: Sample) -> FrameStyle {
        var st = FrameStyle.preset(t)
        let film = st.manual.film
        st.manual = s.manual
        if st.manual.film.isEmpty, t == .film135 || t == .scan { st.manual.film = film.isEmpty ? "Kodak Portra 400" : film }
        if t == .white || t == .polaroid || t == .glass { st.sign = true; st.signPlace = t == .white ? .frame : .bottomCenter }
        return st
    }

    func testRenderEveryTemplate() throws {
        let outDir = env["PUBFLOW_STYLE_OUT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let outDir { try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true) }
        let sig = SignatureSettings(text: "studio")
        let canvases: [CanvasSpec] = [.xhs, .original(long: 1440), .portrait45, .square, .story]
        let shown: Set<String> = [CanvasSpec.xhs.id, CanvasSpec.original(long: 1440).id]
        let all = samples()
        var sheet: [(String, [UIImage])] = []
        var problems: [String] = []
        for t in FrameTemplate.allCases {
            var row: [UIImage] = []
            for s in all {
                let st = style(t, s)
                for cv in canvases {
                    let r = FrameRenderer.renderWithReport(photo: s.image, style: st, info: s.info, canvas: cv, signature: sig)
                    let label = "\(t.rawValue)/\(s.name)/\(cv.label)"
                    // Exact sizes.
                    if let want = cv.size {
                        XCTAssertEqual(r.size, want, label)
                    } else {
                        XCTAssertEqual(max(r.size.width, r.size.height), 1440, accuracy: 1, label)
                        let predicted = FrameRenderer.outputSize(photoSize: CGSize(width: s.image.width, height: s.image.height), style: st, info: s.info, canvas: cv)
                        XCTAssertEqual(predicted.width, r.size.width, accuracy: 1, label)
                        XCTAssertEqual(predicted.height, r.size.height, accuracy: 1, label)
                    }
                    // Text sits inside the canvas and never on top of other text.
                    let bounds = CGRect(origin: .zero, size: r.size).insetBy(dx: -0.5, dy: -0.5)
                    for b in r.textBoxes where !bounds.contains(b) {
                        problems.append("\(label): text box \(b) outside \(r.size)")
                    }
                    for i in r.textBoxes.indices {
                        for j in r.textBoxes.indices where j > i {
                            let x = r.textBoxes[i].intersection(r.textBoxes[j])
                            if !x.isNull, x.width * x.height > 4 { problems.append("\(label): text \(r.textBoxes[i]) overlaps \(r.textBoxes[j])") }
                        }
                    }
                    // The photo is on the canvas (fill templates crop it on purpose).
                    if !t.fillsCanvas {
                        XCTAssertTrue(CGRect(origin: .zero, size: r.size).insetBy(dx: -1, dy: -1).contains(r.photoRect), "\(label): photo \(r.photoRect)")
                    }
                    if t.showsFields {
                        XCTAssertFalse(r.textBoxes.isEmpty, "\(label): no fields drawn")
                    }
                    if shown.contains(cv.id) {
                        row.append(r.image)
                        if let outDir, let png = r.image.pngData() {
                            try png.write(to: outDir.appendingPathComponent("\(t.rawValue)-\(s.name)-\(cv.kind.rawValue).png"))
                        }
                    }
                }
            }
            sheet.append((t.label, row))
        }
        XCTAssertTrue(problems.isEmpty, problems.joined(separator: "\n"))
        if let outDir {
            let full = contactSheet(sheet)
            try XCTUnwrap(full.pngData()).write(to: outDir.appendingPathComponent("contact.png"))
            // A small copy that is quick to pass around.
            let k = 1800 / full.size.width
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1
            let small = UIGraphicsImageRenderer(size: CGSize(width: 1800, height: (full.size.height * k).rounded()), format: fmt).image { _ in
                full.draw(in: CGRect(x: 0, y: 0, width: 1800, height: (full.size.height * k).rounded()))
            }
            try XCTUnwrap(small.jpegData(compressionQuality: 0.6)).write(to: outDir.appendingPathComponent("contact-small.jpg"))
            print("STYLE contact sheet: \(outDir.appendingPathComponent("contact.png").path)")
        }
    }

    /// One row per template: landscape, portrait, square, each at 3:4 then 原比例.
    private func contactSheet(_ rows: [(String, [UIImage])]) -> UIImage {
        let cellW: CGFloat = 300, cellH: CGFloat = 400, label: CGFloat = 150, gap: CGFloat = 16
        let cols = rows.map(\.1.count).max() ?? 0
        let size = CGSize(width: label + CGFloat(cols) * (cellW + gap) + gap, height: CGFloat(rows.count) * (cellH + gap) + gap + 40)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            UIColor(white: 0.86, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let heads = ["横 3:4", "横 原比例", "竖 3:4", "竖 原比例", "方 3:4", "方 原比例"]
            for (i, h) in heads.enumerated() where i < cols {
                (h as NSString).draw(at: CGPoint(x: label + gap + CGFloat(i) * (cellW + gap), y: 12),
                                     withAttributes: [.font: UIFont.systemFont(ofSize: 18, weight: .semibold), .foregroundColor: UIColor.darkGray])
            }
            for (r, (name, imgs)) in rows.enumerated() {
                let y = 40 + gap + CGFloat(r) * (cellH + gap)
                (name as NSString).draw(in: CGRect(x: 12, y: y + cellH / 2 - 14, width: label - 16, height: 60),
                                        withAttributes: [.font: UIFont.systemFont(ofSize: 20, weight: .semibold), .foregroundColor: UIColor.black])
                for (c, im) in imgs.enumerated() {
                    let box = CGRect(x: label + gap + CGFloat(c) * (cellW + gap), y: y, width: cellW, height: cellH)
                    UIColor(white: 0.78, alpha: 1).setFill()
                    ctx.fill(box)
                    let s = min(box.width / im.size.width, box.height / im.size.height)
                    let w = im.size.width * s, h = im.size.height * s
                    im.draw(in: CGRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h))
                }
            }
        }
    }

    func testRenderIsQuickEnoughForPreviews() {
        let s = samples()[0]
        let st = style(.glass, s)
        measure {
            _ = FrameRenderer.render(photo: s.image, style: st, info: s.info, canvas: .fixed(.r3x4, width: 600), signature: SignatureSettings(text: "studio"))
        }
    }
}
