import CoreImage
import UIKit
import XCTest
@testable import PubFlow

/// The photo editor's model and Core Image pipeline: old saves, neutral sliders, slider extremes,
/// orientation against the renderer, stable grain, and how fast a live preview frame is.
final class EditPipelineTests: XCTestCase {

    // MARK: helpers

    /// An asymmetric test picture: a gray ramp left to right, a color ramp top to bottom, a red block top-left.
    private func testImage(_ w: Int = 300, _ h: Int = 200) -> CGImage {
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for y in 0..<h {
            for x in 0..<w {
                let g = CGFloat(x) / CGFloat(w - 1)
                let t = CGFloat(y) / CGFloat(h - 1)
                ctx.setFillColor(red: 0.15 + 0.7 * g, green: 0.2 + 0.6 * g * (1 - t * 0.5), blue: 0.25 + 0.5 * t, alpha: 1)
                ctx.fill(CGRect(x: x, y: h - 1 - y, width: 1, height: 1))
            }
        }
        ctx.setFillColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: h - h / 4, width: w / 5, height: h / 4))
        // Fine texture (bottom middle) so clarity and sharpness have edges to work on.
        let cell = max(2, w / 75)
        for y in stride(from: h / 20, to: h / 4, by: cell) {
            for x in stride(from: w / 3, to: w * 3 / 5, by: cell) where (x / cell + y / cell) % 2 == 0 {
                ctx.setFillColor(red: 0.85, green: 0.85, blue: 0.8, alpha: 1)
                ctx.fill(CGRect(x: x, y: y, width: cell, height: cell))
            }
        }
        return ctx.makeImage()!
    }

    private struct Pixels {
        let w: Int, h: Int
        let data: [UInt8]
        func at(_ x: Int, _ y: Int) -> (Double, Double, Double) {
            let i = (y * w + x) * 4
            return (Double(data[i]) / 255, Double(data[i + 1]) / 255, Double(data[i + 2]) / 255)
        }
        func mean(_ r: CGRect? = nil) -> (r: Double, g: Double, b: Double, l: Double) {
            let box = r ?? CGRect(x: 0, y: 0, width: w, height: h)
            var s = (0.0, 0.0, 0.0), n = 0.0
            for y in Int(box.minY)..<Int(box.maxY) {
                for x in Int(box.minX)..<Int(box.maxX) {
                    let p = at(x, y)
                    s.0 += p.0; s.1 += p.1; s.2 += p.2; n += 1
                }
            }
            let m = (s.0 / n, s.1 / n, s.2 / n)
            return (m.0, m.1, m.2, 0.299 * m.0 + 0.587 * m.1 + 0.114 * m.2)
        }
        var lumaStd: Double {
            let m = mean().l
            var v = 0.0
            for y in 0..<h { for x in 0..<w { let p = at(x, y); let l = 0.299 * p.0 + 0.587 * p.1 + 0.114 * p.2; v += (l - m) * (l - m) } }
            return (v / Double(w * h)).squareRoot()
        }
        /// Average distance of each pixel's channels from its own gray.
        var chroma: Double {
            var s = 0.0
            for y in 0..<h { for x in 0..<w { let p = at(x, y); let m = (p.0 + p.1 + p.2) / 3; s += abs(p.0 - m) + abs(p.1 - m) + abs(p.2 - m) } }
            return s / Double(w * h)
        }
        /// Mean absolute difference between neighbours: how busy the picture is.
        var busy: Double {
            var s = 0.0
            for y in 0..<h { for x in 1..<w { s += abs(at(x, y).0 - at(x - 1, y).0) } }
            return s / Double(w * h)
        }
    }

    private func pixels(_ cg: CGImage) -> Pixels {
        let w = cg.width, h = cg.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        data.withUnsafeMutableBytes { buf in
            let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return Pixels(w: w, h: h, data: data)
    }

    private func render(_ a: Adjust, _ image: CGImage, seed: Int = 7) -> Pixels {
        let out = Edits.apply(a, to: CIImage(cgImage: image), seed: seed)
        return pixels(Edits.cgImage(out, colorSpace: image.colorSpace)!)
    }

    private func adjust(_ k: AdjustKey, _ v: Double) -> Adjust {
        var a = Adjust()
        a[k] = v
        return a
    }

    // MARK: model

    func testOldSavesStillDecode() throws {
        let old = #"{"id":"A/L0/001","w":4000,"h":3000,"geo":{"crop":"=1:1","rot":1,"straighten":0}}"#
        let it = try JSONDecoder().decode(PItem.self, from: Data(old.utf8))
        XCTAssertNil(it.adjust)
        XCTAssertNil(it.geo.flipH)
        XCTAssertNil(it.geo.box)
        XCTAssertTrue(it.isEdited)
        XCTAssertEqual(it.geo.key, "=1:1|1|0.0", "Geo.key changed for photos edited before the editor existed")
        XCTAssertEqual(it.editKey, it.geo.key)

        let plain = try JSONDecoder().decode(PItem.self, from: Data(#"{"id":"b","w":1,"h":1,"geo":{"crop":"original","rot":0,"straighten":0}}"#.utf8))
        XCTAssertFalse(plain.isEdited)
        XCTAssertEqual(Geo().key, "original|0|0.0")

        // A whole project saved by the previous version.
        let project = #"[{"id":"6B3C2D1E-0000-4000-8000-000000000001","name":"远足","created":0,"items":[\#(old)],"collections":[],"suggestions":[]}]"#
        let list = try JSONDecoder().decode([Project].self, from: Data(project.utf8))
        XCTAssertEqual(list.first?.items.first?.id, "A/L0/001")
    }

    func testAdjustSavesOnlyMovedSliders() throws {
        let partial = try JSONDecoder().decode(Adjust.self, from: Data(#"{"contrast":20,"someFutureSlider":5}"#.utf8))
        XCTAssertEqual(partial.contrast, 20)
        XCTAssertEqual(partial.changed, [.contrast])

        var it = PItem(id: "x", w: 10, h: 10)
        it.adjust = adjust(.warmth, -12)
        it.geo.flipH = true
        let data = try JSONEncoder().encode(it)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(json.contains(#""adjust":{"warmth":-12}"#), json)
        let back = try JSONDecoder().decode(PItem.self, from: data)
        XCTAssertEqual(back, it)
        XCTAssertTrue(back.isEdited)
        XCTAssertEqual(back.editKey, "original|0|0.0|f|warmth=-12")

        var neutral = PItem(id: "y", w: 10, h: 10)
        neutral.adjust = Adjust()
        XCTAssertFalse(neutral.isEdited)
        XCTAssertEqual(neutral.editKey, "original|0|0.0")
        XCTAssertEqual(Adjust.seed("abc"), Adjust.seed("abc"))
        XCTAssertNotEqual(Adjust.seed("abc"), Adjust.seed("abd"))
    }

    func testCropGeometry() {
        var g = Geo()
        g.setRatio("=1:1", 3000, 2000)
        XCTAssertEqual(g.crop, "=1:1")
        XCTAssertNil(g.box, "a centered crop needs no box")
        XCTAssertEqual(g.normBox(3000, 2000).width, 2.0 / 3.0, accuracy: 0.0001)

        g.place(CGRect(x: 0.9, y: 0, width: 2.0 / 3.0, height: 1), 3000, 2000)
        XCTAssertEqual(g.box?[0] ?? -1, 1.0 / 3.0, accuracy: 0.0001, "box must stay inside the photo")

        let before = g
        for _ in 0..<4 { g.rotateCCW() }
        XCTAssertEqual(g.rot, before.rot)
        for (a, b) in zip(g.box ?? [], before.box ?? []) { XCTAssertEqual(a, b, accuracy: 0.0002) }

        g.setRatio("=4:5", 3000, 2000)
        g.swapOrientation(3000, 2000)
        XCTAssertEqual(g.crop, "=5:4")
        g.rotateCCW()
        XCTAssertEqual(g.crop, "=4:5", "the crop turns with the photo")
        XCTAssertEqual(g.rot, 3, "counter-clockwise is three clockwise quarter turns")

        var f = Geo()
        f.straighten = 3
        f.toggleFlip()
        XCTAssertEqual(f.flipH, true)
        XCTAssertEqual(f.straighten, -3)
        f.rotateCCW()
        XCTAssertEqual(f.rot, 1, "flipped photos turn the other way round to look counter-clockwise")
        f.toggleFlip()
        XCTAssertNil(f.flipH)

        // PItem.ratio and Layout honor a hand-placed box.
        var it = PItem(id: "r", w: 3000, h: 2000)
        it.geo.crop = "free"
        it.geo.box = [0, 0, 0.5, 1]
        XCTAssertEqual(it.ratio, 0.75, accuracy: 0.001)
    }

    // MARK: pipeline

    func testNeutralAdjustLeavesPixelsUnchanged() {
        let img = testImage()
        let ci = CIImage(cgImage: img)
        XCTAssertTrue(Edits.apply(Adjust(), to: ci, seed: 3) === ci, "neutral sliders must not touch the image")
        let src = SourcePhoto(image: img, facts: PhotoFacts())
        XCTAssertTrue(Edits.prepare(src, adjust: Adjust(), geo: Geo(), seed: 3).image === img, "nothing to do: same image")

        // Through the Core Image round trip (used whenever a flip or any slider is on): within 2/255.
        let a = pixels(img), b = render(Adjust(), img)
        var worst = 0
        for i in 0..<a.data.count where i % 4 != 3 { worst = max(worst, abs(Int(a.data[i]) - Int(b.data[i]))) }
        XCTAssertLessThanOrEqual(worst, 2, "neutral render drifted by \(worst)/255")
    }

    func testSliderMappingAtTheExtremes() {
        XCTAssertEqual(AdjustMap.ev(1), 2); XCTAssertEqual(AdjustMap.ev(-1), -2)
        XCTAssertEqual(AdjustMap.contrast(1), 1.5); XCTAssertEqual(AdjustMap.contrast(-1), 0.5)
        XCTAssertEqual(AdjustMap.saturation(-1), 0); XCTAssertEqual(AdjustMap.saturation(1), 2)
        XCTAssertEqual(AdjustMap.brightness(1), 0.2, accuracy: 1e-9)
        XCTAssertEqual(AdjustMap.highlightAmount(-1), 0.3, accuracy: 1e-9); XCTAssertEqual(AdjustMap.highlightAmount(1), 1)
        XCTAssertEqual(AdjustMap.grain(1), 0.5); XCTAssertEqual(AdjustMap.grain(0), 0)
        XCTAssertEqual(AdjustMap.neutral(warmth: 1, tint: 0).x, 9000); XCTAssertEqual(AdjustMap.neutral(warmth: -1, tint: 0).x, 4000)
        var all = Adjust()
        for k in AdjustKey.allCases { all[k] = 500 } // clamped by the subscript
        XCTAssertEqual(all.contrast, 100); XCTAssertEqual(all.grain, 100)
        all.grain = -50 // direct set skips the clamp; the map ignores negative grain
        XCTAssertEqual(AdjustMap.grain(all.grain / 100), 0)
        for sign in [-100.0, 100.0] {
            var a = Adjust()
            for k in [AdjustKey.whites, .blacks, .fade, .highlights] { a[k] = sign }
            for y in AdjustMap.curve(a) { XCTAssertTrue((0...1).contains(y)) }
        }
    }

    func testEverySliderMovesThePictureTheRightWay() {
        let img = testImage()
        let base = pixels(img)
        let m0 = base.mean()
        func m(_ k: AdjustKey, _ v: Double) -> Pixels { render(adjust(k, v), img) }

        for k in AdjustKey.allCases {
            for v in [k.range.lowerBound, k.range.upperBound] where v != 0 {
                let p = m(k, v)
                XCTAssertEqual(p.w, base.w); XCTAssertEqual(p.h, base.h)
                var diff = 0
                for i in 0..<p.data.count where i % 4 != 3 { diff += abs(Int(p.data[i]) - Int(base.data[i])) }
                XCTAssertGreaterThan(diff, p.w * p.h / 4, "\(k.rawValue) at \(v) barely changes the picture")
            }
        }
        XCTAssertGreaterThan(m(.exposure, 100).mean().l, m0.l + 0.15)
        XCTAssertLessThan(m(.exposure, -100).mean().l, m0.l - 0.15)
        XCTAssertGreaterThan(m(.brightness, 100).mean().l, m0.l + 0.05)
        XCTAssertLessThan(m(.brightness, -100).mean().l, m0.l - 0.05)
        XCTAssertGreaterThan(m(.contrast, 100).lumaStd, base.lumaStd * 1.15)
        XCTAssertLessThan(m(.contrast, -100).lumaStd, base.lumaStd * 0.85)
        XCTAssertLessThan(m(.saturation, -100).chroma, 0.01, "saturation −100 is black and white")
        XCTAssertGreaterThan(m(.saturation, 100).chroma, base.chroma * 1.2)
        XCTAssertGreaterThan(m(.vibrance, 100).chroma, base.chroma)
        XCTAssertLessThan(m(.vibrance, -100).chroma, base.chroma)
        let warm = m(.warmth, 100).mean(), cool = m(.warmth, -100).mean()
        XCTAssertGreaterThan(warm.r - warm.b, m0.r - m0.b + 0.03, "warmth + is warmer")
        XCTAssertLessThan(cool.r - cool.b, m0.r - m0.b - 0.03, "warmth − is cooler")
        let magenta = m(.tint, 100).mean(), green = m(.tint, -100).mean()
        XCTAssertLessThan(magenta.g - (magenta.r + magenta.b) / 2, green.g - (green.r + green.b) / 2, "tint + is magenta, − is green")
        // Brightest column: whites; darkest: blacks and fade.
        let bright = CGRect(x: base.w - 20, y: 0, width: 20, height: base.h), dark = CGRect(x: 60, y: 0, width: 20, height: base.h)
        XCTAssertGreaterThan(m(.whites, 100).mean(bright).l, base.mean(bright).l)
        XCTAssertLessThan(m(.whites, -100).mean(bright).l, base.mean(bright).l)
        XCTAssertLessThan(m(.blacks, -100).mean(dark).l, base.mean(dark).l)
        XCTAssertGreaterThan(m(.blacks, 100).mean(dark).l, base.mean(dark).l)
        XCTAssertGreaterThan(m(.fade, 100).mean(dark).l, base.mean(dark).l + 0.02)
        XCTAssertGreaterThan(m(.shadows, 100).mean(dark).l, base.mean(dark).l)
        XCTAssertLessThan(m(.highlights, -100).mean(bright).l, base.mean(bright).l)
        let corner = CGRect(x: 0, y: base.h - 30, width: 30, height: 30)
        let corner0 = base.mean(corner).l
        XCTAssertLessThan(m(.vignette, 100).mean(corner).l, corner0 - 0.03, "vignette + darkens the corners")
        XCTAssertGreaterThan(m(.vignette, -100).mean(corner).l, corner0, "vignette − lightens them")
        XCTAssertGreaterThan(m(.grain, 100).busy, base.busy * 3, "grain adds texture")
        XCTAssertGreaterThan(m(.sharpness, 100).busy, base.busy)
        XCTAssertLessThan(m(.sharpness, -100).busy, base.busy)
        XCTAssertGreaterThan(m(.clarity, 100).lumaStd, base.lumaStd)
        XCTAssertLessThan(m(.clarity, -100).busy, base.busy)
    }

    func testGrainIsTheSameEveryRender() {
        let img = testImage()
        let a = render(adjust(.grain, 60), img, seed: 42), b = render(adjust(.grain, 60), img, seed: 42)
        XCTAssertEqual(a.data, b.data, "grain flickers between renders")
        let c = render(adjust(.grain, 60), img, seed: 43)
        XCTAssertNotEqual(a.data, c.data, "every photo should get its own grain")
    }

    /// The editor turns and flips with Core Image; publishing does it with `Renderer`. They must agree.
    func testEditorOrientationMatchesRenderer() {
        let img = testImage(240, 160)
        let src = SourcePhoto(image: img, facts: PhotoFacts())
        for rot in 0..<4 {
            for flip in [false, true] {
                var geo = Geo()
                geo.rot = rot
                geo.flipH = flip ? true : nil
                let editor = pixels(Edits.cgImage(Edits.orient(CIImage(cgImage: img), rot: rot, flipH: flip))!)
                let ready = Edits.prepare(src, adjust: nil, geo: geo, seed: 0)
                let out = Renderer.render(ready, recipe: Recipe(geo: geo), outLong: 240, signature: SignatureSettings(text: "studio"))
                let renderer = pixels(out.cgImage!)
                XCTAssertEqual(editor.w, renderer.w, "rot \(rot) flip \(flip)")
                XCTAssertEqual(editor.h, renderer.h, "rot \(rot) flip \(flip)")
                guard editor.w == renderer.w, editor.h == renderer.h else { continue }
                var sum = 0.0
                for i in 0..<editor.data.count where i % 4 != 3 { sum += Double(abs(Int(editor.data[i]) - Int(renderer.data[i]))) }
                let avg = sum / Double(editor.w * editor.h * 3)
                XCTAssertLessThan(avg, 4, "rot \(rot) flip \(flip): editor and renderer disagree by \(avg)/255 on average")
            }
        }
    }

    func testPublishRenderCarriesTheEdits() {
        let src = SourcePhoto(image: testImage(), facts: PhotoFacts())
        let spec = OutputSpec(look: .none, sign: false)
        let size = CGSize(width: 300, height: 400)
        let plain = pixels(Output.render(src, geo: Geo(), spec: spec, signature: SignatureSettings(text: "studio"), size: size).cgImage!)
        var it = PItem(id: "p", w: 300, h: 200)
        it.adjust = adjust(.exposure, 80)
        let edited = pixels(Output.render(src, item: it, spec: spec, signature: SignatureSettings(text: "studio"), size: size).cgImage!)
        XCTAssertGreaterThan(edited.mean().l, plain.mean().l + 0.1)
    }

    private func alignmentTarget(horizon: Bool = false, blank: Bool = false) -> CGImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 800, height: 600), format: format).image { drawing in
            UIColor.white.setFill()
            drawing.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
            guard !blank else { return }
            let context = drawing.cgContext
            context.setStrokeColor(UIColor.red.cgColor)
            context.setLineWidth(8)
            if horizon {
                context.move(to: CGPoint(x: 0, y: 250))
                context.addLine(to: CGPoint(x: 800, y: 350))
            } else {
                for offset in [-220.0, -90, 90, 220] {
                    context.move(to: CGPoint(x: 400 + offset * 0.85, y: 0))
                    context.addLine(to: CGPoint(x: 400 + offset * 1.15, y: 600))
                }
            }
            context.strokePath()
        }.cgImage!
    }

    private func assertPlumb(_ image: CGImage, file: StaticString = #filePath, line: UInt = #line) throws {
        let result = pixels(image)
        func firstLine(_ row: Int) throws -> Int {
            try XCTUnwrap((0..<result.w).first { result.at($0, row).1 < 0.3 }, file: file, line: line)
        }
        let top = try firstLine(result.h / 8)
        XCTAssertGreaterThan(top, 40, file: file, line: line)
        XCTAssertEqual(top, try firstLine(result.h * 7 / 8), accuracy: 3, file: file, line: line)
        XCTAssertTrue(stride(from: 0, to: result.data.count, by: 4).allSatisfy { result.data[$0] > 240 },
                      "A red-on-white target should have no dark or transparent edges", file: file, line: line)
    }

    func testUprightSavedPerspectiveReachesOutput() throws {
        let src = SourcePhoto(image: alignmentTarget(), facts: PhotoFacts())
        let json = #"{"crop":"original","rot":0,"straighten":0,"vertical":50}"#
        let geo = try JSONDecoder().decode(Geo.self, from: Data(json.utf8))
        let item = PItem(id: "building", w: 800, h: 600, geo: geo)
        XCTAssertTrue(item.isEdited && Edits.needsRender(item))
        XCTAssertNotEqual(item.editKey, PItem(id: "building", w: 800, h: 600).editKey)
        try assertPlumb(Output.prepared(src, item: item))
        let published = Output.render(src, item: item, spec: OutputSpec(look: .none, sign: false),
                                      signature: SignatureSettings(text: "studio"), aspect: .original, long: 800)
        try assertPlumb(XCTUnwrap(published.cgImage))
        let live = LiveStyle.Look(item: item, style: .preset(.none), info: PhotoInfo(), signature: SignatureSettings(text: "studio"),
                                  facts: src.facts, reference: Output.prepared(src, item: item), canvas: .original(long: 800))
        try assertPlumb(XCTUnwrap(live.render(src.image).cgImage))
    }

    func testUprightPastePreservesIndependentCompositionAndColor() throws {
        var color = adjust(.exposure, 26)
        var target = Geo(crop: "free", rot: 1, flipH: true, box: [0.2, 0.1, 0.6, 0.7])
        let original = target
        let source = Geo(straighten: -4.5, vertical: 36, horizontal: -11)
        let copied = try XCTUnwrap(CopiedEdits(nil, geo: source))
        copied.paste(into: &color, geo: &target)
        XCTAssertEqual(color.exposure, 26)
        XCTAssertEqual(target.upright, source.upright)
        let colorOnly = try XCTUnwrap(CopiedEdits(adjust(.contrast, 20), geo: Geo()))
        colorOnly.paste(into: &color, geo: &target)
        XCTAssertEqual(color.contrast, 20)
        XCTAssertEqual(target.upright, source.upright)
        target.upright = Upright()
        XCTAssertEqual(target, original)
    }

    func testUprightFindsHorizonAndBuildings() throws {
        let horizon = alignmentTarget(horizon: true)
        var geo = Geo()
        geo.upright = try XCTUnwrap(Upright.detect(horizon, geo: geo))
        XCTAssertEqual(geo.straighten, -7.1, accuracy: 0.3)
        let result = pixels(Output.prepared(SourcePhoto(image: horizon, facts: PhotoFacts()), geo: geo))
        for column in [80, 400, 720] {
            XCTAssertLessThan(result.at(column, 300).1, 0.2)
        }
        XCTAssertTrue(stride(from: 0, to: result.data.count, by: 4).allSatisfy { result.data[$0] > 240 })

        let source = SourcePhoto(image: alignmentTarget(), facts: PhotoFacts())
        geo.upright = try XCTUnwrap(Upright.detect(source.image, geo: geo))
        try assertPlumb(Output.prepared(source, geo: geo))
        let saved = try JSONDecoder().decode(Geo.self, from: JSONEncoder().encode(geo))
        XCTAssertEqual(geo, saved)
        geo.rotateCCW()
        geo.toggleFlip()
        let rotated = try XCTUnwrap(Upright.detect(source.image, geo: geo))
        XCTAssertEqual(rotated.horizontal, geo.horizontal ?? 0, accuracy: 2)
        geo.upright = rotated
        let turned = Output.prepared(source, geo: geo)
        XCTAssertEqual(turned.width, 600)
        XCTAssertEqual(turned.height, 800)
        try assertPlumb(XCTUnwrap(Edits.cgImage(Edits.orient(CIImage(cgImage: turned), rot: 1, flipH: false))))
        geo.toggleFlip()
        for _ in 0..<3 { geo.rotateCCW() }
        geo.upright = Upright()
        XCTAssertEqual(geo, Geo())
        XCTAssertTrue(Output.prepared(source, geo: geo) === source.image)
        XCTAssertNil(Upright.detect(alignmentTarget(blank: true), geo: geo))
    }

    func testUprightKeepsCornersCoveredAfterCropFlipAndRotation() {
        let source = SourcePhoto(image: alignmentTarget(blank: true), facts: PhotoFacts())
        var geo = Geo(crop: "=3:4", straighten: -13.7, box: [0, 0, 0.5625, 1], vertical: 100, horizontal: -95)
        for _ in 0..<4 {
            let image = pixels(Output.prepared(source, geo: geo))
            XCTAssertEqual(image.w * image.h, 450 * 600)
            XCTAssertTrue(stride(from: 0, to: image.data.count, by: 4).allSatisfy { image.data[$0] > 245 })
            geo.rotateCCW()
        }
    }

    func testAutoWritesSlidersWithinRange() {
        // A dull, dark picture: auto should find something to do, and only write sane values.
        let ctx = CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 1600,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for x in 0..<400 {
            let g = 0.12 + 0.18 * CGFloat(x) / 400
            ctx.setFillColor(red: g * 1.1, green: g, blue: g * 0.8, alpha: 1)
            ctx.fill(CGRect(x: x, y: 0, width: 1, height: 300))
        }
        let a = Edits.auto(CIImage(cgImage: ctx.makeImage()!))
        print("AUTO_RESULT \(a.key)")
        for k in AdjustKey.allCases { XCTAssertTrue(k.range.contains(a[k]), "\(k.rawValue) = \(a[k])") }
        XCTAssertGreaterThan(a.exposure + a.brightness + a.shadows, 0, "auto should brighten a dark, dull picture: \(a.key)")
    }

    /// One live preview frame: all sliders moved, 1500 px proxy, orient, render to a CGImage.
    func testLivePreviewSpeed() {
        let img = testImage(1500, 1000)
        let ci = Edits.proxy(img)
        var a = Adjust()
        for k in AdjustKey.allCases { a[k] = 40 }
        _ = Edits.cgImage(Edits.orient(Edits.apply(a, to: ci, seed: 1), rot: 1, flipH: false)) // warm up
        var times: [Double] = []
        for i in 0..<12 {
            a.contrast = Double(i * 5)
            let t0 = CFAbsoluteTimeGetCurrent()
            let cg = Edits.cgImage(Edits.orient(Edits.apply(a, to: ci, seed: 1), rot: 1, flipH: false))
            times.append((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            XCTAssertNotNil(cg)
        }
        let avg = times.reduce(0, +) / Double(times.count)
        let msg = String(format: "PREVIEW_MS avg %.1f min %.1f max %.1f (1500x1000, all 16 sliders)", avg, times.min() ?? 0, times.max() ?? 0)
        print(msg)
        XCTContext.runActivity(named: msg) { _ in }
        XCTAssertLessThan(avg, 400, msg)

        // The everyday case: one slider moving.
        var one = Adjust()
        times = []
        for i in 0..<12 {
            one.contrast = Double(10 + i * 5)
            let t0 = CFAbsoluteTimeGetCurrent()
            _ = Edits.cgImage(Edits.orient(Edits.apply(one, to: ci, seed: 1), rot: 0, flipH: false))
            times.append((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        }
        // Where the time goes: no filter at all (only the GPU -> CGImage read back), and a smaller proxy.
        func timeIt(_ make: () -> CGImage?) -> Double {
            _ = make()
            let t0 = CFAbsoluteTimeGetCurrent()
            for _ in 0..<8 { _ = make() }
            return (CFAbsoluteTimeGetCurrent() - t0) * 1000 / 8
        }
        let readback = timeIt { Edits.cgImage(ci) }
        let small = Edits.proxy(testImage(1000, 667))
        let smallOne = timeIt { Edits.cgImage(Edits.apply(one, to: small, seed: 1)) }
        print(String(format: "PREVIEW_MS readback only %.1f, one slider at 1000 px %.1f", readback, smallOne))
        let single = String(format: "PREVIEW_MS one slider avg %.1f max %.1f", times.reduce(0, +) / Double(times.count), times.max() ?? 0)
        print(single)
        XCTContext.runActivity(named: single) { _ in }
    }

    // MARK: edits meet styles (main line wiring)

    /// Posts publish through the style renderer: the photo's adjustments first, then the frame on the post's canvas.
    func testStyleRenderCarriesTheEdits() {
        let src = SourcePhoto(image: testImage(), facts: PhotoFacts())
        let style = FrameStyle.preset(.white)
        let canvas = CanvasSpec.fixed(.r3x4, width: 300)
        var it = PItem(id: "p", w: 300, h: 200)
        let plain = Output.render(src, item: it, style: style, info: PhotoInfo(), canvas: canvas, signature: SignatureSettings(text: "studio")).cgImage!
        XCTAssertEqual(plain.width, 300)
        XCTAssertEqual(plain.height, 400)
        it.adjust = adjust(.exposure, 80)
        let edited = Output.render(src, item: it, style: style, info: PhotoInfo(), canvas: canvas, signature: SignatureSettings(text: "studio")).cgImage!
        XCTAssertEqual(edited.width, 300)
        XCTAssertEqual(edited.height, 400)
        XCTAssertGreaterThan(pixels(edited).mean().l, pixels(plain).mean().l + 0.05, "the adjustment did not reach the styled render")
    }

    /// The photo handed to the frame step has every edit: adjustments, a quarter turn and a crop.
    func testCollectionWatermarkPreservesCompositionThroughPreviewAndAlbumExport() throws {
        let input = testImage(300, 200)
        let source = SourcePhoto(image: input, facts: PhotoFacts())
        let reference = pixels(input)
        var item = PItem(id: "landscape", w: 300, h: 200)
        let sig = SignatureSettings(text: "studio")
        let style = FrameStyle.preset(.signature)
        XCTAssertEqual(Output.renderFull(source, item: item, style: style, info: PhotoInfo(), aspect: .original, signature: sig,
                                         limit: .album).size, CGSize(width: 300, height: 200))
        let framed = Output.renderFull(source, item: item, style: .preset(.white), info: PhotoInfo(), aspect: .original, signature: sig,
                                       limit: .album)
        XCTAssertGreaterThan(framed.size.width, 300, "the white frame squeezed the photo instead of going round it")
        for canvas in [CanvasSpec(.original, long: 300), CanvasSpec(.original, long: 900)] {
            let image = Output.render(source, item: item, style: style, info: PhotoInfo(), canvas: canvas, signature: sig)
            let out = pixels(try XCTUnwrap(image.cgImage))
            XCTAssertEqual(Double(out.w) / Double(out.h), 1.5, accuracy: 0.002)
            for x in [0.02, 0.25, 0.75, 0.98] {
                let src = reference.at(Int(x * Double(reference.w)), reference.h / 2)
                let dst = out.at(Int(x * Double(out.w)), out.h / 2)
                XCTAssertEqual(src.0, dst.0, accuracy: 0.025)
                XCTAssertEqual(src.1, dst.1, accuracy: 0.025)
                XCTAssertEqual(src.2, dst.2, accuracy: 0.025)
            }
        }
        for (geo, expected) in [(Geo(rot: 1), 2.0 / 3), (Geo(crop: "1:1"), 1.0), (Geo(crop: "=3:4"), 0.75)] {
            item.geo = geo
            let image = Output.render(source, item: item, style: style, info: PhotoInfo(), canvas: .original(long: 300), signature: sig)
            XCTAssertEqual(image.size.width / image.size.height, expected, accuracy: 0.005)
        }
        item.geo = Geo()
        let fixed = Output.render(source, item: item, style: style, info: PhotoInfo(), canvas: .xhs, signature: sig)
        XCTAssertEqual(fixed.size, CGSize(width: 1080, height: 1440))
    }

    @MainActor
    func testEditorComparisonUsesSameTurnAndFlipBeforeAdjustments() async throws {
        let input = testImage(300, 200)
        let preview = EditPreview(seed: 7)
        let geo = Geo(rot: 1, flipH: true)
        preview.load(input)
        preview.update(adjust(.exposure, 65), geo)
        for _ in 0..<100 where preview.oriented == nil { try await Task.sleep(for: .milliseconds(20)) }
        let before = pixels(try XCTUnwrap(preview.original?.cgImage))
        let after = pixels(try XCTUnwrap(preview.oriented?.cgImage))
        XCTAssertEqual(before.w, 200)
        XCTAssertEqual(before.h, 300)
        XCTAssertEqual(after.w, before.w)
        XCTAssertEqual(after.h, before.h)
        let oriented = Edits.orient(Edits.proxy(input), rot: geo.rot, flipH: true)
        let expected = pixels(try XCTUnwrap(Edits.cgImage(oriented, colorSpace: input.colorSpace)))
        XCTAssertEqual(before.data, expected.data)
        XCTAssertGreaterThan(after.mean().l, before.mean().l + 0.05)
    }

    func testPreparedAppliesAdjustmentsAndGeometry() {
        let src = SourcePhoto(image: testImage(300, 200), facts: PhotoFacts())
        var it = PItem(id: "p", w: 300, h: 200)
        let untouched = Output.prepared(src, item: it)
        XCTAssertEqual(untouched.width, 300)
        XCTAssertEqual(untouched.height, 200)
        it.geo.rot = 1
        let turned = Output.prepared(src, item: it)
        XCTAssertEqual(turned.width, 200, "a quarter turn should make the photo portrait")
        XCTAssertEqual(turned.height, 300)
        it.geo.rot = 0
        it.geo.crop = "=1:1"
        let square = Output.prepared(src, item: it)
        XCTAssertEqual(square.width, square.height, "1:1 crop")
        it.adjust = adjust(.exposure, 80)
        XCTAssertGreaterThan(pixels(Output.prepared(src, item: it)).mean().l, pixels(square).mean().l + 0.05)
    }

    /// A post's own template wins over the collection's; older saves (no `style`) still decode and follow the collection.
    func testPostStyleOverridesTheCollection() throws {
        var c = PCollection(name: "c")
        c.style = FrameStyle.preset(.film135)
        var post = Post(cid: c.id, platform: .xhs, ids: [], aspect: .r3x4, caption: Caption())
        XCTAssertEqual(post.frameStyle(c).template, .film135)
        post.style = c.frameStyle.switched(to: .polaroid)
        XCTAssertEqual(post.frameStyle(c).template, .polaroid)

        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(post)) as? [String: Any])
        json.removeValue(forKey: "style")
        let old = try JSONDecoder().decode(Post.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.style)
        XCTAssertEqual(old.frameStyle(c).template, .film135)
    }
}
