import ImageIO
import UIKit
import XCTest
@testable import PubFlow

final class MarkEffectsTests: XCTestCase {
    private let canvas = CanvasSpec.fixed(.r3x4, width: 1080)

    // MARK: drawing

    func testShadowDarkensAroundWhiteLettersButNotUnderThem() throws {
        let photo = solid(UIColor(white: 0.72, alpha: 1), 1200, 1600)
        let plain = try render(photo, look: .white)
        var fx = MarkEffects()
        fx.shadow = shadow("#000000", opacity: 1, spread: 0.3, blur: 0.3, distance: 0)
        let shaded = try render(photo, look: .white, effects: fx)
        let d = diff(shaded, plain)
        XCTAssertGreaterThan(d.darkened, 300, "a dark shadow round the letters")
        XCTAssertEqual(d.lightened, 0)
        XCTAssertGreaterThanOrEqual(count(shaded) { $0 > 0.97 }, count(plain) { $0 > 0.97 } * 98 / 100, "the letters stay white")
    }

    func testShadowFallsTheWayOfItsAngle() throws {
        let photo = solid(UIColor(white: 0.72, alpha: 1), 1200, 1600)
        let plain = try render(photo, look: .white)
        let letters = centroid(plain) { $0 > 0.97 }
        for (angle, below) in [(-90.0, true), (90.0, false)] {
            var fx = MarkEffects()
            fx.shadow = shadow("#000000", opacity: 1, spread: 0, blur: 0, distance: 1, angle: angle)
            let img = try render(photo, look: .white, effects: fx)
            let shade = centroid(img) { $0 < 0.5 }
            XCTAssertNotNil(shade, "\(angle)°")
            if let shade, let letters {
                if below { XCTAssertGreaterThan(shade.y, letters.y + 3, "falls down at -90°") }
                else { XCTAssertLessThan(shade.y, letters.y - 3, "falls up at 90°") }
                XCTAssertEqual(shade.x, letters.x, accuracy: 6)
            }
        }
    }

    func testStrokeOutlinesTheLettersAndGrowsWithItsWidth() throws {
        let photo = solid(UIColor(white: 0.72, alpha: 1), 1200, 1600)
        let plain = try render(photo, look: .white)
        var counts: [Int] = []
        for width in [0.3, 1.0] {
            var fx = MarkEffects()
            var s = MarkEffects.Stroke()
            s.color = "#000000"
            s.width = width
            fx.stroke = s
            let img = try render(photo, look: .white, effects: fx)
            let d = diff(img, plain)
            XCTAssertEqual(d.lightened, 0)
            XCTAssertGreaterThanOrEqual(count(img) { $0 > 0.97 }, count(plain) { $0 > 0.97 } * 98 / 100, "outside the letters")
            counts.append(d.darkened)
        }
        XCTAssertGreaterThan(counts[0], 100)
        XCTAssertGreaterThan(counts[1], counts[0] * 2, "a thicker outline")
    }

    func testPlateSitsRoundTheInkNotTheSignatureCanvas() throws {
        let photo = solid(.white, 1200, 1600)
        var fx = MarkEffects()
        fx.plate = plate("#000000", opacity: 1, radius: 0, padding: 0.4)
        let img = try render(photo, look: .white, effects: fx)
        let dark = try XCTUnwrap(bounds(img) { $0 < 0.1 }, "a black plate")
        let ink = try XCTUnwrap(bounds(img, in: dark) { $0 > 0.9 }, "white letters on it")
        XCTAssertTrue(dark.insetBy(dx: -1, dy: -1).contains(ink))
        XCTAssertGreaterThan(ink.minY - dark.minY, 2, "room above the letters")
        XCTAssertGreaterThan(dark.maxY - ink.maxY, 2, "room under them")
        // The text signature is drawn on a 900×260 canvas mostly empty: the plate hugs the letters, not that.
        let rect = try XCTUnwrap(FrameRenderer.renderWithReport(photo: photo, style: style(look: .white, effects: fx), info: PhotoInfo(),
                                                                canvas: canvas, signature: SignatureSettings(text: "studio")).signatureRect)
        XCTAssertLessThan(dark.height, rect.height * 0.95)
        // Solid: a filled rectangle, not an outline.
        XCTAssertGreaterThan(Double(count(img, in: dark) { $0 < 0.1 }), Double(dark.width * dark.height) * 0.45)
    }

    func testAutoColorsGoAgainstTheLetters() throws {
        let photo = solid(UIColor(white: 0.5, alpha: 1), 1200, 1600)
        var fx = MarkEffects()
        fx.shadow = shadow(MarkEffects.auto, opacity: 1, spread: 0.4, blur: 0.15, distance: 0)
        let white = diff(try render(photo, look: .white, effects: fx), try render(photo, look: .white))
        XCTAssertGreaterThan(white.darkened, 200, "a dark shadow round white letters")
        XCTAssertEqual(white.lightened, 0)
        let dark = diff(try render(photo, look: .dark, effects: fx), try render(photo, look: .dark))
        XCTAssertGreaterThan(dark.lightened, 200, "a light glow round dark letters")
        XCTAssertEqual(dark.darkened, 0)
    }

    func testEffectsKeepTheirLookAtAnySize() throws {
        let photo = solid(UIColor(white: 0.72, alpha: 1), 1200, 1600)
        var fx = MarkEffects()
        fx.shadow = shadow("#000000", opacity: 1, spread: 0.5, blur: 0.5, distance: 0.3)
        func changed(_ width: CGFloat) throws -> Int {
            let c = CanvasSpec.fixed(.r3x4, width: width)
            return diff(try render(photo, look: .white, effects: fx, canvas: c), try render(photo, look: .white, canvas: c), step: 1).darkened
        }
        let small = try changed(540), large = try changed(1080)
        XCTAssertGreaterThan(small, 50)
        // Twice as wide, four times the area.
        XCTAssertEqual(Double(large) / Double(small), 4, accuracy: 0.8)
    }

    /// On a photo published at full size the outline and the shadow's spread are radii of a hundred pixels and more:
    /// they must reach as far as on the preview, not stop at some limit of the filter.
    func testWideOutlinesReachAsFarOnAFullSizePhoto() throws {
        let photo = solid(UIColor(white: 0.72, alpha: 1), 1200, 1600)
        var outline = MarkEffects()
        outline.stroke = MarkEffects.Stroke()
        outline.stroke?.color = "#000000"
        outline.stroke?.width = 1
        var spread = MarkEffects()
        spread.shadow = shadow("#000000", opacity: 1, spread: 1, blur: 0, distance: 0)
        for (name, fx) in [("outline", outline), ("spread", spread)] {
            // Sampled every 2 pixels at 1000 wide and every 8 at 4000: the same share of each picture.
            func share(_ width: CGFloat, step: Int) throws -> Int {
                let c = CanvasSpec.fixed(.r3x4, width: width)
                return diff(try render(photo, look: .white, effects: fx, canvas: c), try render(photo, look: .white, canvas: c), step: step).darkened
            }
            let small = try share(1000, step: 2), large = try share(4000, step: 8)
            XCTAssertGreaterThan(small, 200, name)
            XCTAssertEqual(Double(large) / Double(small), 1, accuracy: 0.2, "\(name): \(small) at 1000, \(large) at 4000")
        }
    }

    func testAPictureInItsOwnColorsTakesEffectsToo() throws {
        let red = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 100)).image { ctx in
            UIColor.red.setFill()
            ctx.cgContext.fill(CGRect(x: 0, y: 0, width: 300, height: 100))
        }
        let name = try XCTUnwrap(MarkStore.save(try XCTUnwrap(red.pngData())))
        defer { MarkStore.remove(named: name) }
        var s = FrameStyle(template: .none)
        var m = MarkSettings.image(name)
        m.markEffects = MarkEffects()
        m.markEffects?.plate = plate("#FFFFFF", opacity: 1, radius: 0.5, padding: 0.5)
        s.mark = m
        let sig = SignatureSettings(text: "studio")
        XCTAssertNil(MarkPlan.make(style: s, signature: sig.resolved(for: s.signatureSource), info: PhotoInfo(), photo: solid(.gray, 100, 100)),
                     "原色 is drawn as it is, without the painter")
        let img = try XCTUnwrap(FrameRenderer.render(photo: solid(.black, 1200, 1600), style: s, info: PhotoInfo(), canvas: canvas, signature: sig).cgImage)
        XCTAssertGreaterThan(count(img) { $0 > 0.95 }, 300, "a white plate round the picture")
        let px = pixels(img)
        var reds = 0
        for y in stride(from: 0, to: img.height, by: 3) {
            for x in stride(from: 0, to: img.width, by: 3) {
                let p = px.at(x, y)
                if p.r > 200, p.g < 60, p.b < 60 { reds += 1 }
            }
        }
        XCTAssertGreaterThan(reds, 50, "the picture keeps its red on it")
    }

    func testPickedColorInksTheLetters() throws {
        var s = style(look: .color)
        s.markColor = "#FF0000"
        let img = try XCTUnwrap(FrameRenderer.render(photo: solid(UIColor(white: 0.5, alpha: 1), 1200, 1600), style: s, info: PhotoInfo(),
                                                     canvas: canvas, signature: SignatureSettings(text: "studio")).cgImage)
        let px = pixels(img)
        var reds = 0
        for y in stride(from: 0, to: img.height, by: 2) {
            for x in stride(from: 0, to: img.width, by: 2) {
                let p = px.at(x, y)
                if p.r > 220, p.g < 40, p.b < 40 { reds += 1 }
            }
        }
        XCTAssertGreaterThan(reds, 100)
    }

    func testAPlateInASetColorIsTheGroundAutoReads() throws {
        // A white plate on a dark photo: 自动 inks the letters dark, as on any bright flat spot.
        let photo = solid(UIColor(white: 0.12, alpha: 1), 1200, 1600)
        var fx = MarkEffects()
        fx.plate = plate("#FFFFFF", opacity: 1, radius: 0.3, padding: 0.4)
        let img = try render(photo, look: .auto, effects: fx)
        let plate = try XCTUnwrap(bounds(img) { $0 > 0.95 }, "a white plate")
        XCTAssertGreaterThan(count(img, in: plate) { $0 < 0.3 }, 200, "dark letters on it")
    }

    func testNoEffectsDrawExactlyAsBefore() throws {
        let photo = gradient(1200, 1600)
        let before = try render(photo, look: .auto)
        var s = style(look: .auto)
        let json = String(data: try JSONEncoder().encode(s), encoding: .utf8)!
        s = try JSONDecoder().decode(FrameStyle.self, from: Data(json.replacingOccurrences(of: "{", with: "{\"markEffects\":{},", range: json.range(of: "{")).utf8))
        XCTAssertNil(s.markEffects, "an empty set of effects is none")
        let after = try XCTUnwrap(FrameRenderer.render(photo: photo, style: s, info: PhotoInfo(), canvas: canvas, signature: SignatureSettings(text: "studio")).cgImage)
        XCTAssertEqual(pixels(after).bytes, pixels(before).bytes)
        XCTAssertNil(MarkEffectsLayer(MarkEffects(), shape: photo, rect: CGRect(x: 0, y: 0, width: 10, height: 10)))
    }


    /// A picture filling a 4000-pixel square photo with every effect at its widest: the work stays bounded (it would
    /// have asked for a bitmap of about 13,000 pixels square) and the effects are still drawn.
    func testAHugeMarkWithEverythingAtItsWidestStaysBounded() throws {
        let name = try savedPicture(400, 400) { c, s in
            UIColor.white.setFill()
            c.fill(CGRect(origin: .zero, size: s))
        }
        defer { MarkStore.remove(named: name) }
        var m = MarkSettings.image(name)
        m.signPlace = .center
        m.signSize = 1
        var fx = MarkEffects()
        fx.shadow = shadow("#000000", opacity: 1, spread: 1, blur: 1, distance: 1)
        fx.stroke = MarkEffects.Stroke()
        fx.stroke?.color = "#000000"
        fx.stroke?.width = 1
        m.markEffects = fx
        var s = FrameStyle(template: .none)
        s.mark = m
        let t0 = Date()
        let img = try XCTUnwrap(FrameRenderer.render(photo: solid(UIColor(white: 0.7, alpha: 1), 4000, 4000), style: s, info: PhotoInfo(),
                                                     canvas: CanvasSpec.fixed(.r1x1, width: 4000), signature: SignatureSettings(text: "studio")).cgImage)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 8)
        XCTAssertGreaterThan(count(img) { $0 < 0.1 }, 100_000, "the outline and the shadow are there")
    }

    /// An imported picture in the default corner with a plate: the plate stays on the photo, the margin kept to its edge.
    func testAPlateInTheCornerStaysOnThePhoto() throws {
        let name = try savedPicture(300, 300) { c, s in
            UIColor.white.setFill()
            c.fill(CGRect(origin: .zero, size: s))
        }
        defer { MarkStore.remove(named: name) }
        var m = MarkSettings.image(name)
        m.markEffects = MarkEffects()
        m.markEffects?.plate = plate("#000000", opacity: 1, radius: 0, padding: 0.4)
        var s = FrameStyle(template: .none)
        s.mark = m
        let size = 1080
        let r = FrameRenderer.renderWithReport(photo: solid(UIColor(white: 0.7, alpha: 1), 1200, 1200), style: s, info: PhotoInfo(),
                                               canvas: CanvasSpec.fixed(.r1x1, width: CGFloat(size)), signature: SignatureSettings(text: "studio"))
        let img = try XCTUnwrap(r.image.cgImage)
        let plateBox = try XCTUnwrap(bounds(img) { $0 < 0.1 }, "a black plate")
        XCTAssertLessThan(plateBox.maxX, CGFloat(size) - 10, "not cut at the right edge")
        XCTAssertLessThan(plateBox.maxY, CGFloat(size) - 10, "nor at the bottom")
        XCTAssertGreaterThan(plateBox.minX, CGFloat(size) / 2, "still in the corner")
        let logo = try XCTUnwrap(bounds(img, in: plateBox) { $0 > 0.95 }, "the picture on it")
        XCTAssertTrue(plateBox.contains(logo))
        // The handle the editor drags is where the picture is drawn.
        let rect = try XCTUnwrap(r.signatureRect)
        XCTAssertEqual(rect.midX, logo.midX, accuracy: 4)
        XCTAssertEqual(rect.midY, logo.midY, accuracy: 4)
    }

    /// A plate too big for the photo (the mark at 100%, the padding at its widest) makes the mark smaller instead of
    /// being cut at the edges; one in the border stays whole on the picture too.
    func testAPlateTooBigForThePhotoIsNotCut() throws {
        let name = try savedPicture(300, 300) { c, s in
            UIColor.red.setFill()
            c.fill(CGRect(origin: .zero, size: s))
        }
        defer { MarkStore.remove(named: name) }
        func check(_ s: FrameStyle, _ canvas: CanvasSpec, _ what: String) throws {
            let img = try XCTUnwrap(FrameRenderer.render(photo: solid(UIColor(white: 0.7, alpha: 1), 1200, 1200), style: s, info: PhotoInfo(),
                                                         canvas: canvas, signature: SignatureSettings(text: "studio")).cgImage)
            let plate = try XCTUnwrap(bounds(img) { $0 < 0.1 }, "\(what): a black plate")
            let px = pixels(img)
            var x0 = Int.max, y0 = Int.max, x1 = -1, y1 = -1
            for y in Int(plate.minY)..<Int(plate.maxY) {
                for x in Int(plate.minX)..<Int(plate.maxX) {
                    let p = px.at(x, y)
                    if p.r > 200, p.g < 60, p.b < 60 { x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y) }
                }
            }
            XCTAssertGreaterThanOrEqual(x1, x0, "\(what): the picture on the plate")
            // The padding is the same on both sides: nothing of the plate was cut off.
            XCTAssertEqual(CGFloat(x0) - plate.minX, plate.maxX - CGFloat(x1 + 1), accuracy: 3, "\(what): cut at a side")
            XCTAssertEqual(CGFloat(y0) - plate.minY, plate.maxY - CGFloat(y1 + 1), accuracy: 3, "\(what): cut at the top or bottom")
        }
        var big = MarkSettings.image(name)
        big.signPlace = .center
        big.signSize = 1
        big.markEffects = MarkEffects()
        big.markEffects?.plate = plate("#000000", opacity: 1, radius: 0, padding: 1)
        var onPhoto = FrameStyle(template: .none)
        onPhoto.mark = big
        try check(onPhoto, CanvasSpec.fixed(.r1x1, width: 1080), "on the photo")
        var inBorder = FrameStyle(template: .white)
        var small = MarkSettings.image(name)
        small.signPlace = .frame
        small.markEffects = big.markEffects
        inBorder.mark = small
        try check(inBorder, .original(long: 1080), "in the border")
    }

    /// A plate with round ends and no padding leaves the corners of a square picture on the photo: 自动 does not take
    /// it for their ground, so on a dark photo they stay light.
    func testAPlateThatLeavesInkOutIsNoGround() throws {
        let name = try savedPicture(300, 300) { c, s in
            UIColor.white.setFill()
            c.fill(CGRect(origin: .zero, size: s))
        }
        defer { MarkStore.remove(named: name) }
        var m = MarkSettings.image(name)
        m.markLook = .auto
        m.markAutoOpacity = true
        m.signPlace = .center
        m.signSize = 0.5
        m.markEffects = MarkEffects()
        m.markEffects?.plate = plate("#FFFFFF", opacity: 1, radius: 1, padding: 0)
        var s = FrameStyle(template: .none)
        s.mark = m
        let r = FrameRenderer.renderWithReport(photo: solid(UIColor(white: 0.08, alpha: 1), 1200, 1600), style: s, info: PhotoInfo(),
                                               canvas: canvas, signature: SignatureSettings(text: "studio"))
        let img = try XCTUnwrap(r.image.cgImage)
        let rect = try XCTUnwrap(r.signatureRect)
        // A corner of the square, outside the round plate.
        let corner = CGRect(x: rect.minX + rect.width * 0.02, y: rect.minY + rect.height * 0.02, width: rect.width * 0.05, height: rect.height * 0.05)
        XCTAssertGreaterThan(count(img, in: corner) { $0 > 0.8 }, Int(corner.width * corner.height * 0.8), "the corners stay light")
    }

    /// A picture with see-through parts: the shadow and the outline go round it, not into it.
    func testSeeThroughPartsOfAPictureStayAsTheyAre() throws {
        // Half see-through, and all but clear (6%): next to the solid half too.
        for clear in [0.5, 0.06] {
            let name = try savedPicture(400, 200) { c, s in
                UIColor.red.setFill()
                c.fill(CGRect(x: 0, y: 0, width: s.width / 2, height: s.height))
                UIColor.red.withAlphaComponent(clear).setFill()
                c.fill(CGRect(x: s.width / 2, y: 0, width: s.width / 2, height: s.height))
            }
            defer { MarkStore.remove(named: name) }
            let photo = solid(.white, 1200, 1600)
            func render(_ fx: MarkEffects?) throws -> (CGImage, CGRect) {
                var m = MarkSettings.image(name)
                m.signPlace = .center
                m.signSize = 0.5
                m.markEffects = fx
                var s = FrameStyle(template: .none)
                s.mark = m
                let r = FrameRenderer.renderWithReport(photo: photo, style: s, info: PhotoInfo(), canvas: canvas, signature: SignatureSettings(text: "studio"))
                return (try XCTUnwrap(r.image.cgImage), try XCTUnwrap(r.signatureRect))
            }
            let (plain, rect) = try render(nil)
            var shade = MarkEffects()
            shade.shadow = shadow("#000000", opacity: 1, spread: 1, blur: 0, distance: 0)
            var outline = MarkEffects()
            outline.stroke = MarkEffects.Stroke()
            outline.stroke?.color = "#000000"
            outline.stroke?.width = 1
            // The see-through half, from just past where it meets the solid half, away from the outer edges.
            let inside = CGRect(x: rect.midX + 3, y: rect.minY + rect.height * 0.2, width: rect.width * 0.4, height: rect.height * 0.6)
            for (what, fx) in [("shadow", shade), ("outline", outline)] {
                let (img, _) = try render(fx)
                let a = pixels(img), b = pixels(plain)
                var changed = 0
                for y in Int(inside.minY)..<Int(inside.maxY) {
                    for x in Int(inside.minX)..<Int(inside.maxX) where abs(a.lum(x, y) - b.lum(x, y)) > 0.02 { changed += 1 }
                }
                XCTAssertEqual(changed, 0, "\(what) shows through the \(Int(clear * 100))% half")
                XCTAssertGreaterThan(diff(img, plain).darkened, 100, "\(what) is drawn round it")
            }
        }
    }

    /// 背景 at 0% is no 背景: on a bright, busy photo 自动 keeps its black box.
    func testAPlateAtNothingIsNoPlate() throws {
        let photo = checker(1200, 1600, cell: 6)
        let off = try render(photo, look: .auto)
        for color in ["#000000", MarkEffects.auto] {
            var fx = MarkEffects()
            fx.plate = plate(color, opacity: 0, radius: 0.3, padding: 0.4)
            XCTAssertEqual(pixels(try render(photo, look: .auto, effects: fx)).bytes, pixels(off).bytes, color)
        }
        // A plate that is there does stand in for the box.
        var fx = MarkEffects()
        fx.plate = plate(MarkEffects.auto, opacity: 0.9, radius: 0.3, padding: 0.4)
        XCTAssertNotEqual(pixels(try render(photo, look: .auto, effects: fx)).bytes, pixels(off).bytes)
    }

    func testBlackBoxWithAPlateIsNotTwoBoxes() throws {
        let photo = solid(UIColor(white: 0.72, alpha: 1), 1200, 1600)
        var fx = MarkEffects()
        fx.plate = plate("#000000", opacity: 0.6, radius: 1, padding: 0.4)
        XCTAssertEqual(pixels(try render(photo, look: .box, effects: fx)).bytes, pixels(try render(photo, look: .white, effects: fx)).bytes)
        XCTAssertNotEqual(pixels(try render(photo, look: .box)).bytes, pixels(try render(photo, look: .white)).bytes, "without one, 黑底 keeps its box")
    }

    /// An outline at 0% is none: it does not widen the shadow either.
    func testAnOutlineAtNothingLeavesTheShadowAlone() throws {
        let photo = solid(UIColor(white: 0.72, alpha: 1), 1200, 1600)
        var fx = MarkEffects()
        fx.shadow = shadow("#000000", opacity: 1, spread: 0.2, blur: 0.3, distance: 0.2)
        let shadowOnly = try render(photo, look: .white, effects: fx)
        fx.stroke = MarkEffects.Stroke()
        fx.stroke?.width = 1
        fx.stroke?.opacity = 0
        XCTAssertEqual(pixels(try render(photo, look: .white, effects: fx)).bytes, pixels(shadowOnly).bytes)
    }

    func testOneColorReadsAlikeWhereverItComesFrom() throws {
        let red = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 20)).image { ctx in
            UIColor.red.setFill()
            ctx.cgContext.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
        }
        let measured = try XCTUnwrap(MarkEffectsLayer.measure(try XCTUnwrap(red.cgImage))).luminance
        XCTAssertEqual(MarkEffects.luminance(.red), measured, accuracy: 0.02, "原色 and 自选 judge red alike")
    }

    /// A color picked and then left for another look is not a difference of this photo's own, and a frame switch with
    /// the watermark off keeps the effects set for it.
    func testALeftoverColorIsNoDifference() {
        var post = style(look: .white)
        var photo = post
        photo.markColor = "#FF0000"
        XCTAssertNil(photo.mark.markColor)
        XCTAssertEqual(photo.mark.fields(differingFrom: post.mark), [])
        photo.markLook = .color
        XCTAssertEqual(photo.mark.fields(differingFrom: post.mark), [.look])

        post.markEffects = MarkEffects()
        post.markEffects?.shadow = MarkEffects.Shadow()
        var old = FrameStyle(template: .white)
        old.markEffects = post.markEffects
        old.sign = false
        XCTAssertNil(old.markLook)
        XCTAssertEqual(old.switched(to: .black).markEffects, post.markEffects)
    }

    // MARK: saving

    func testEffectsAreSavedWithTheWatermark() throws {
        // Older saves have none; missing or broken parts fall back, nothing fails.
        let old = try JSONDecoder().decode(FrameStyle.self, from: Data(#"{"template":"none","sign":true}"#.utf8))
        XCTAssertNil(old.markEffects)
        XCTAssertNil(old.markColor)
        let partial = try JSONDecoder().decode(FrameStyle.self, from: Data(#"""
            {"template":"none","sign":true,"markColor":"#AA3300","markEffects":{"shadow":{"opacity":0.3},"stroke":5,"plate":{"color":"#FFFFFF","radius":"x"}}}
            """#.utf8))
        XCTAssertEqual(partial.markColor, "#AA3300")
        XCTAssertEqual(partial.markEffects?.shadow?.opacity, 0.3)
        XCTAssertEqual(partial.markEffects?.shadow?.blur, MarkEffects.Shadow().blur)
        XCTAssertEqual(partial.markEffects?.shadow?.color, MarkEffects.auto)
        XCTAssertNil(partial.markEffects?.stroke)
        XCTAssertEqual(partial.markEffects?.plate?.color, "#FFFFFF")
        XCTAssertEqual(partial.markEffects?.plate?.radius, MarkEffects.Plate().radius)

        var fx = MarkEffects()
        fx.shadow = shadow("#000000", opacity: 0.8, spread: 0.2, blur: 0.4, distance: 0.1, angle: -30)
        fx.stroke = MarkEffects.Stroke()
        fx.plate = plate("#FFFFFF", opacity: 0.4, radius: 1, padding: 0.2)
        var s = style(look: .color, effects: fx)
        s.markColor = "#123456"
        let back = try JSONDecoder().decode(FrameStyle.self, from: try JSONEncoder().encode(s))
        XCTAssertEqual(back, s)
        // The watermark half carries them, so 我的水印, the remembered 用法 and one photo's own settings do.
        XCTAssertEqual(s.mark.markEffects, fx)
        XCTAssertEqual(s.mark.markColor, "#123456")
        let saved = SavedMark(name: "带阴影", mark: s.mark)
        XCTAssertEqual(try JSONDecoder().decode(SavedMark.self, from: try JSONEncoder().encode(saved)), saved)
        var white = FrameStyle(template: .white)
        white.mark = s.mark
        XCTAssertEqual(white.markEffects, fx)
        XCTAssertEqual(white.switched(to: .black).markEffects, fx, "a frame switch keeps the watermark")
        XCTAssertNil(white.frameOnly.markEffects, "the frame half has no watermark")
        XCTAssertEqual(FrameStyle(template: .bar).withFrame(of: white.frameOnly).markEffects, nil)
        XCTAssertEqual(white.withFrame(of: FrameStyle(template: .bar).frameOnly).markEffects, fx)

        // One photo sets them its own way: only that part differs and goes on the photo.
        var plain = s.mark
        plain.markEffects = nil
        XCTAssertEqual(s.mark.fields(differingFrom: plain), [.effects])
        var recolored = plain
        recolored.markColor = "#FFFFFF"
        XCTAssertEqual(recolored.fields(differingFrom: plain), [.look], "the picked color goes with the look")
        let own = PhotoMark(fields: [.effects], values: s.mark)
        XCTAssertEqual(own.applied(to: plain).markEffects, fx)
        XCTAssertEqual(try JSONDecoder().decode(PhotoMark.self, from: try JSONEncoder().encode(own)), own)
    }

    // MARK: contact sheet

    /// Every effect on a bright, a mid and a dark photo, for a look (PUBFLOW_SHOTS/effects/contact.png).
    func testEffectsContactSheet() throws {
        guard let shots = ProcessInfo.processInfo.environment["PUBFLOW_SHOTS"] else { throw XCTSkip("PUBFLOW_SHOTS not set") }
        let dir = URL(fileURLWithPath: shots).appendingPathComponent("effects", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let photos = [sky(1200, 1600), gradient(1200, 1600), solid(UIColor(white: 0.18, alpha: 1), 1200, 1600)]
        var variants: [(String, MarkLook, MarkEffects?)] = [("none", .white, nil)]
        var fx = MarkEffects()
        fx.shadow = MarkEffects.Shadow()
        variants.append(("shadow", .white, fx))
        fx.shadow = shadow(MarkEffects.auto, opacity: 0.8, spread: 0.35, blur: 0.5, distance: 0)
        variants.append(("halo", .white, fx))
        fx = MarkEffects()
        fx.stroke = MarkEffects.Stroke()
        variants.append(("stroke", .white, fx))
        fx = MarkEffects()
        fx.plate = MarkEffects.Plate()
        variants.append(("plate", .white, fx))
        fx.plate = plate("#FFFFFF", opacity: 0.85, radius: 1, padding: 0.35)
        variants.append(("plate-white-auto", .auto, fx))
        fx = MarkEffects()
        fx.shadow = MarkEffects.Shadow()
        fx.stroke = MarkEffects.Stroke()
        variants.append(("shadow+stroke-dark", .dark, fx))
        let tile = CGSize(width: 360, height: 270)
        let sheet = UIGraphicsImageRenderer(size: CGSize(width: tile.width * CGFloat(photos.count), height: tile.height * CGFloat(variants.count))).image { _ in
            for (row, v) in variants.enumerated() {
                for (col, photo) in photos.enumerated() {
                    let r = FrameRenderer.renderWithReport(photo: photo, style: style(look: v.1, effects: v.2), info: PhotoInfo(), canvas: canvas,
                                                           signature: SignatureSettings(text: "studio"))
                    guard let m = r.signatureRect, let cg = r.image.cgImage else { continue }
                    let w = m.width * 1.5, h = w * tile.height / tile.width
                    let box = CGRect(x: m.midX - w / 2, y: m.midY - h / 2, width: w, height: h).intersection(CGRect(origin: .zero, size: r.image.size))
                    guard let crop = cg.cropping(to: box.integral) else { continue }
                    UIImage(cgImage: crop).draw(in: CGRect(x: CGFloat(col) * tile.width, y: CGFloat(row) * tile.height, width: tile.width, height: tile.height))
                }
                (v.0 as NSString).draw(at: CGPoint(x: 6, y: CGFloat(row) * tile.height + 4),
                                       withAttributes: [.font: UIFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: UIColor.magenta])
            }
        }
        try XCTUnwrap(sheet.pngData()).write(to: dir.appendingPathComponent("contact.png"))
    }

    /// With PUBFLOW_MARK_KIT (a kit folder from mark_to_app.py --dry), and PUBFLOW_MARK_PHOTOS (JPEGs) if set: the kit's
    /// 落款 and 封面 with each effect (PUBFLOW_SHOTS/effects/kit.jpg), and how long a full-size photo takes with all three
    /// on (PUBFLOW_SHOTS/effects/timing.txt).
    func testRealKitEffects() throws {
        let env = ProcessInfo.processInfo.environment
        guard let kitDir = env["PUBFLOW_MARK_KIT"], let shots = env["PUBFLOW_SHOTS"] else { throw XCTSkip("PUBFLOW_MARK_KIT not set") }
        let kit = try MarkKits.install(from: URL(fileURLWithPath: kitDir))
        defer { MarkKits.remove(kit.id) }
        var sig = SignatureSettings(text: "studio")
        sig.kit = kit.id
        var photos = [sky(1200, 1600)]
        if let dir = env["PUBFLOW_MARK_PHOTOS"] {
            let files = (try? FileManager.default.contentsOfDirectory(atPath: dir))?.filter { $0.lowercased().hasSuffix(".jpg") }.sorted() ?? []
            for f in files.prefix(3) {
                if let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: dir).appendingPathComponent(f) as CFURL, nil),
                   let img = CGImageSourceCreateImageAtIndex(src, 0, nil) { photos.append(img) }
            }
        }
        var halo = MarkEffects()
        halo.shadow = shadow(MarkEffects.auto, opacity: 0.8, spread: 0.35, blur: 0.5, distance: 0)
        var outline = MarkEffects()
        outline.stroke = MarkEffects.Stroke()
        var plated = MarkEffects()
        plated.plate = MarkEffects.Plate()
        var shade = MarkEffects()
        shade.shadow = MarkEffects.Shadow()
        let rows: [(String, MarkEffects?)] = [("无", nil), ("阴影", shade), ("光晕", halo), ("描边", outline), ("背景", plated)]
        func kitStyle(_ use: MarkUse, _ fx: MarkEffects?) -> FrameStyle {
            var s = FrameStyle(template: .none)
            s.sign = true
            s.applyMarkUse(use)
            if use == .cover { s.signPlace = .center }
            s.markLook = .white
            s.markEffects = fx
            return s
        }
        var info = PhotoInfo()
        info.date = Date(timeIntervalSince1970: 1_761_000_000)
        let tile = CGSize(width: 400, height: 220)
        let cols = photos.count * 2
        let sheet = UIGraphicsImageRenderer(size: CGSize(width: tile.width * CGFloat(cols), height: tile.height * CGFloat(rows.count))).image { _ in
            for (row, v) in rows.enumerated() {
                for (p, photo) in photos.enumerated() {
                    for (u, use) in [MarkUse.quiet, .cover].enumerated() {
                        let r = FrameRenderer.renderWithReport(photo: photo, style: kitStyle(use, v.1), info: info, canvas: canvas, signature: sig)
                        guard let m = r.signatureRect, let cg = r.image.cgImage else { continue }
                        let w = m.width * 1.4, h = w * tile.height / tile.width
                        let box = CGRect(x: m.midX - w / 2, y: m.midY - h / 2, width: w, height: h).intersection(CGRect(origin: .zero, size: r.image.size))
                        guard let crop = cg.cropping(to: box.integral) else { continue }
                        UIImage(cgImage: crop).draw(in: CGRect(x: CGFloat(p * 2 + u) * tile.width, y: CGFloat(row) * tile.height,
                                                               width: tile.width, height: tile.height))
                    }
                }
                (v.0 as NSString).draw(at: CGPoint(x: 6, y: CGFloat(row) * tile.height + 4),
                                       withAttributes: [.font: UIFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: UIColor.magenta])
            }
        }
        let dir = URL(fileURLWithPath: shots).appendingPathComponent("effects", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try XCTUnwrap(sheet.jpegData(compressionQuality: 0.9)).write(to: dir.appendingPathComponent("kit.jpg"))

        // A full-size photo (6000 px, as 原图画质 publishes) with a 封面 mark and all three effects at their strongest.
        let big = sky(6000, 4500)
        var all = MarkEffects()
        all.shadow = shadow(MarkEffects.auto, opacity: 1, spread: 1, blur: 1, distance: 1)
        all.stroke = MarkEffects.Stroke()
        all.stroke?.width = 1
        all.plate = MarkEffects.Plate()
        func seconds(_ fx: MarkEffects?) -> Double {
            let t0 = Date()
            _ = FrameRenderer.render(photo: big, style: kitStyle(.cover, fx), info: info, canvas: .original(long: 6000), signature: sig)
            return Date().timeIntervalSince(t0)
        }
        _ = seconds(nil)
        let without = seconds(nil), with = seconds(all)
        try "without \(without)s, with \(with)s\n".write(to: dir.appendingPathComponent("timing.txt"), atomically: true, encoding: .utf8)
        XCTAssertLessThan(with, without + 3, "effects add seconds to a full-size photo")
    }

    // MARK: helpers

    private func style(look: MarkLook, effects: MarkEffects? = nil) -> FrameStyle {
        var s = FrameStyle(template: .none)
        var m = MarkSettings.text(.sans)
        m.markLook = look
        m.markAutoOpacity = true
        m.signPlace = .center
        m.signSize = 0.5
        m.markEffects = effects
        s.mark = m
        return s
    }

    private func render(_ photo: CGImage, look: MarkLook, effects: MarkEffects? = nil, canvas: CanvasSpec? = nil) throws -> CGImage {
        try XCTUnwrap(FrameRenderer.render(photo: photo, style: style(look: look, effects: effects), info: PhotoInfo(), canvas: canvas ?? self.canvas,
                                           signature: SignatureSettings(text: "studio")).cgImage)
    }

    private func shadow(_ color: String, opacity: Double, spread: Double, blur: Double, distance: Double, angle: Double = -60) -> MarkEffects.Shadow {
        var s = MarkEffects.Shadow()
        s.color = color
        s.opacity = opacity
        s.spread = spread
        s.blur = blur
        s.distance = distance
        s.angle = angle
        return s
    }

    private func plate(_ color: String, opacity: Double, radius: Double, padding: Double) -> MarkEffects.Plate {
        var p = MarkEffects.Plate()
        p.color = color
        p.opacity = opacity
        p.radius = radius
        p.padding = padding
        return p
    }

    private struct Pixels {
        let bytes: [UInt8]
        let w: Int
        func at(_ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
            let i = (y * w + x) * 4
            return (bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3])
        }
        func lum(_ x: Int, _ y: Int) -> Double {
            let p = at(x, y)
            return (Double(p.r) + Double(p.g) + Double(p.b)) / 765
        }
    }

    private func pixels(_ img: CGImage) -> Pixels { Pixels(bytes: MarkPixels.rgba(img) ?? [], w: img.width) }

    private struct Diff {
        var darkened = 0
        var lightened = 0
    }

    /// Pixels (every `step`) that got darker or lighter by more than 4%.
    private func diff(_ a: CGImage, _ b: CGImage, step: Int = 2) -> Diff {
        let pa = pixels(a), pb = pixels(b)
        var d = Diff()
        for y in stride(from: 0, to: a.height, by: step) {
            for x in stride(from: 0, to: a.width, by: step) {
                let delta = pa.lum(x, y) - pb.lum(x, y)
                if delta < -0.04 { d.darkened += 1 }
                if delta > 0.04 { d.lightened += 1 }
            }
        }
        return d
    }

    private func count(_ img: CGImage, in box: CGRect? = nil, _ test: (Double) -> Bool) -> Int {
        let px = pixels(img)
        let r = (box ?? CGRect(x: 0, y: 0, width: img.width, height: img.height)).integral
            .intersection(CGRect(x: 0, y: 0, width: img.width, height: img.height))
        var n = 0
        for y in Int(r.minY)..<Int(r.maxY) {
            for x in Int(r.minX)..<Int(r.maxX) where test(px.lum(x, y)) { n += 1 }
        }
        return n
    }

    private func bounds(_ img: CGImage, in box: CGRect? = nil, _ test: (Double) -> Bool) -> CGRect? {
        let px = pixels(img)
        let r = (box ?? CGRect(x: 0, y: 0, width: img.width, height: img.height)).integral
            .intersection(CGRect(x: 0, y: 0, width: img.width, height: img.height))
        var x0 = Int.max, y0 = Int.max, x1 = -1, y1 = -1
        for y in Int(r.minY)..<Int(r.maxY) {
            for x in Int(r.minX)..<Int(r.maxX) where test(px.lum(x, y)) {
                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
            }
        }
        guard x1 >= x0 else { return nil }
        return CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)
    }

    private func centroid(_ img: CGImage, _ test: (Double) -> Bool) -> CGPoint? {
        let px = pixels(img)
        var sx = 0.0, sy = 0.0, n = 0.0
        for y in 0..<img.height {
            for x in 0..<img.width where test(px.lum(x, y)) {
                sx += Double(x); sy += Double(y); n += 1
            }
        }
        return n > 0 ? CGPoint(x: sx / n, y: sy / n) : nil
    }

    /// A picture drawn by `draw`, saved as an imported watermark; returns its name in MarkStore.
    private func savedPicture(_ w: Int, _ h: Int, _ draw: (CGContext, CGSize) -> Void) throws -> String {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = false
        let img = UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: fmt).image { ctx in
            draw(ctx.cgContext, CGSize(width: w, height: h))
        }
        return try XCTUnwrap(MarkStore.save(try XCTUnwrap(img.pngData())))
    }

    private func checker(_ w: Int, _ h: Int, cell: Int) -> CGImage {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: fmt).image { ctx in
            UIColor(white: 0.98, alpha: 1).setFill()
            ctx.cgContext.fill(CGRect(x: 0, y: 0, width: w, height: h))
            UIColor(white: 0.62, alpha: 1).setFill()
            for y in stride(from: 0, to: h, by: cell) {
                for x in stride(from: (y / cell) % 2 * cell, to: w, by: cell * 2) {
                    ctx.cgContext.fill(CGRect(x: x, y: y, width: cell, height: cell))
                }
            }
        }.cgImage!
    }

    private func solid(_ c: UIColor, _ w: Int, _ h: Int) -> CGImage {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: fmt).image { ctx in
            c.setFill()
            ctx.cgContext.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }.cgImage!
    }

    private func gradient(_ w: Int, _ h: Int) -> CGImage {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: fmt).image { ctx in
            for i in 0..<h {
                UIColor(hue: CGFloat(i) / CGFloat(h) * 0.6, saturation: 0.55, brightness: 0.35 + 0.5 * CGFloat(i % 97) / 97, alpha: 1).setFill()
                ctx.cgContext.fill(CGRect(x: 0, y: i, width: w, height: 1))
            }
        }.cgImage!
    }

    /// A bright hazy sky with soft clouds: where white letters are hardest to read.
    private func sky(_ w: Int, _ h: Int) -> CGImage {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: fmt).image { ctx in
            for i in 0..<h {
                let t = CGFloat(i) / CGFloat(h)
                UIColor(red: 0.62 + 0.3 * t, green: 0.76 + 0.2 * t, blue: 0.92 + 0.06 * t, alpha: 1).setFill()
                ctx.cgContext.fill(CGRect(x: 0, y: i, width: w, height: 1))
            }
            var rng = SplitMix(seed: 7)
            for _ in 0..<40 {
                let r = CGFloat(40 + rng.unit() * 160)
                UIColor(white: 1, alpha: 0.35).setFill()
                ctx.cgContext.fillEllipse(in: CGRect(x: CGFloat(rng.unit()) * CGFloat(w), y: CGFloat(rng.unit()) * CGFloat(h), width: r * 2, height: r))
            }
        }.cgImage!
    }
}
