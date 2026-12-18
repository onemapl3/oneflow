import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import PubFlow

/// 水印套件: installing a kit from the Mac's folder, building the lockups like the watermark tool, the 自动 rules,
/// and what each look does on real renders. A made-up kit is used (no brand files in the tests); with
/// PUBFLOW_MARK_KIT set to a kit folder (apps/ios/scripts/mark_to_app.py --dry) a contact sheet of the real kit is
/// written to PUBFLOW_SHOTS as well.
final class MarkKitTests: XCTestCase {
    private let kitId = "testkit"
    private var dirs: [URL] = []

    override func tearDown() {
        MarkKits.remove(kitId)
        dirs.forEach { try? FileManager.default.removeItem(at: $0) }
        dirs = []
        super.tearDown()
    }

    // MARK: a made-up kit

    /// Letters 0…960 wide between the cap line (y 40) and the baseline (y 140), a leaf over the E's corner.
    /// The small variant has a marker square in its top-left corner.
    private func makeKit(use: Bool = true) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        dirs.append(dir)
        func word(_ small: Bool) -> Data {
            png(1000, 150) { c, _ in
                UIColor.white.setFill()
                for i in 0..<8 { c.fill(CGRect(x: CGFloat(i) * 122, y: 40, width: 96, height: 100)) }
                c.fillEllipse(in: CGRect(x: 920, y: 2, width: small ? 60 : 50, height: 40))
                if small { c.fill(CGRect(x: 0, y: 0, width: 14, height: 14)) }
            }
        }
        try word(false).write(to: dir.appendingPathComponent("wordmark.png"))
        try word(true).write(to: dir.appendingPathComponent("wordmark-small.png"))
        try png(200, 190) { c, s in
            UIColor.white.setFill()
            c.fillEllipse(in: CGRect(origin: .zero, size: s))
        }.write(to: dir.appendingPathComponent("leaf.png"))
        let box: [String: Double] = ["x0": 0, "y0": -40, "x1": 1000, "y1": 110]
        let kit: [String: Any] = [
            "id": kitId, "name": "Test", "version": UUID().uuidString, "wordmark": "wordmark.png",
            "wordmarkSmall": "wordmark-small.png", "leaf": "leaf.png", "tiny": "PHOTOGRAPHY · {year}",
            "geometry": ["wordmark": box, "wordmark-small": box],
            "type": ["letters_w": 960, "cap": 100, "tiny_cap": 0.17, "tiny_gap": 0.4, "ext_gap": 0.46, "ext_rule": 0.035,
                     "ext_track": 0.1, "small_below_px": 640],
            "use": use,
        ]
        try JSONSerialization.data(withJSONObject: kit).write(to: dir.appendingPathComponent("kit.json"))
        return dir
    }

    private func installedKit() throws -> MarkKit {
        let dir = try makeKit()
        return try MarkKits.install(from: dir)
    }

    // MARK: install

    func testInboxInstallsAndAsksToBeTheSignature() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("marks-\(UUID().uuidString)", isDirectory: true)
        dirs.append(root)
        let pkg = root.appendingPathComponent("studio-1", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: try makeKit(), to: pkg)
        XCTAssertTrue(MarkInbox.pending(in: root).isEmpty, "a folder without `ready` is still being copied")
        FileManager.default.createFile(atPath: pkg.appendingPathComponent("ready").path, contents: Data())
        XCTAssertEqual(MarkInbox.pending(in: root).map(\.lastPathComponent), ["studio-1"])

        let (kit, use) = try MarkInbox.install(pkg)
        XCTAssertTrue(use)
        XCTAssertEqual(kit.id, kitId)
        XCTAssertEqual(MarkKits.load(kitId), kit)
        XCTAssertTrue(MarkKits.installed().contains(kit))
        let folder = MarkKits.folder.appendingPathComponent(kitId)
        for f in ["kit.json", "wordmark.png", "wordmark-small.png", "leaf.png"] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent(f).path), f)
        }

        MarkInbox.finish(pkg, result: ["state": "done"])
        XCTAssertTrue(MarkInbox.pending(in: root).isEmpty)
        let result = root.appendingPathComponent("done/studio-1/result.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.path))

        // Sent again (a newer export): replaces the installed copy.
        let again = try makeKit()
        let k2 = try MarkKits.install(from: again)
        XCTAssertNotEqual(k2.version, kit.version)
        XCTAssertEqual(MarkKits.load(kitId)?.version, k2.version)
    }

    func testBrokenKitIsRefused() throws {
        let dir = try makeKit()
        try FileManager.default.removeItem(at: dir.appendingPathComponent("leaf.png"))
        XCTAssertThrowsError(try MarkKits.install(from: dir))
        XCTAssertNil(MarkKits.load(kitId))
    }

    // MARK: lockups (lockup_mask in the tool)

    func testLockupJustifiesTheTinyLineToTheLetters() throws {
        let kit = try installedKit()
        let word = try XCTUnwrap(MarkKits.mask(kit, MarkRequest(part: .wordmark), width: 1000))
        XCTAssertEqual(word.image.width, 1000)
        XCTAssertEqual(word.image.height, 150)
        XCTAssertEqual(word.centerX, 480, accuracy: 0.5, "centred places centre the letters, not letters and leaf")

        let lock = try XCTUnwrap(MarkKits.mask(kit, MarkRequest(part: .lockup, tiny: "PHOTOGRAPHY · 2026"), width: 1000))
        // Baseline 140; the tiny line ends at (100 × (1 + 0.4 + 0.17) + 40) = 197.
        XCTAssertEqual(lock.image.height, 199)
        let px = pixels(lock.image)
        var x0 = Int.max, x1 = -1, y0 = Int.max, y1 = -1
        for y in 150..<lock.image.height {
            for x in 0..<lock.image.width where px.at(x, y).a > 60 {
                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
            }
        }
        XCTAssertEqual(Double(x0), 0, accuracy: 3, "the tiny line starts with the letters")
        XCTAssertEqual(Double(x1), 959, accuracy: 4, "and ends with them")
        XCTAssertEqual(Double(y1), 196, accuracy: 3)
        XCTAssertEqual(Double(y1 - y0 + 1), 17, accuracy: 3, "capitals 0.17 of the letters' cap height")
    }

    func testIndependentWeightsAndFullWidthPhotography() throws {
        let kit = try installedKit()
        try checkWeights(kit)
        try checkFullWidthPhotography(kit)
    }

    private func checkFullWidthPhotography(_ kit: MarkKit) throws {
        let box = try XCTUnwrap(kit.geometry["wordmark"])
        let scale = 1000 / (box.x1 - box.x0)
        let cut = Int((kit.type.cap * (1 + kit.type.tiny_gap / 2) - box.y0) * scale)
        for tracking in [0.0, 0.4] {
            let request = MarkRequest(part: .lockup, tiny: "PHOTOGRAPHY", captionHeight: 0.36, wordTracking: tracking)
            let mask = try XCTUnwrap(MarkKits.mask(kit, request, width: 1000))
            let image = mask.image
            let crop = try XCTUnwrap(image.cropping(to: CGRect(x: 0, y: cut, width: image.width, height: image.height - cut)))
            let bounds = try XCTUnwrap(MarkPixels.alphaBounds(crop))
            let gaps = MarkKits.supportsWordTracking(kit) ? 7 : 0
            XCTAssertEqual(bounds.width, (kit.type.letters_w + CGFloat(gaps) * tracking * kit.type.cap) * scale, accuracy: 4)
        }
    }

    private func checkWeights(_ kit: MarkKit) throws {
        func ink(word: Double, caption: Double) throws -> (word: Int, caption: Int) {
            let width: CGFloat = 1000
            let request = MarkRequest(part: .lockup, tiny: "PHOTOGRAPHY", captionHeight: 0.36, wordWeight: word, captionWeight: caption)
            let mask = try XCTUnwrap(MarkKits.mask(kit, request, width: width))
            let geometry = try XCTUnwrap(kit.geometry["wordmark"])
            let scale = width / (geometry.x1 - geometry.x0)
            let pad = ceil(max(0, MarkPixels.strokeRadius(word, cap: kit.type.cap * scale)))
            let cut = Int((kit.type.cap * (1 + kit.type.tiny_gap / 2) - geometry.y0) * scale + pad)
            let bytes = pixels(mask.image).bytes
            let split = cut * mask.image.width * 4
            func sum(_ range: Range<Int>) -> Int {
                stride(from: range.lowerBound + 3, to: range.upperBound, by: 4).reduce(0) { $0 + Int(bytes[$1]) }
            }
            return (sum(0..<split), sum(split..<bytes.count))
        }
        let normal = try ink(word: 0, caption: 0)
        let thin = try ink(word: -1, caption: 0), bold = try ink(word: 1, caption: 0)
        let medium = try ink(word: 0.5, caption: 0)
        XCTAssertLessThan(thin.word, normal.word)
        XCTAssertLessThan(normal.word, medium.word)
        XCTAssertLessThan(medium.word, bold.word)
        XCTAssertEqual(bold.caption, normal.caption)
        let lightText = try ink(word: 0, caption: -1), heavyText = try ink(word: 0, caption: 1)
        XCTAssertLessThan(lightText.caption, normal.caption)
        XCTAssertLessThan(normal.caption, heavyText.caption)
        XCTAssertEqual(heavyText.word, normal.word)
    }

    func testSmallSizesUseTheThickerVariant() throws {
        let kit = try installedKit()
        let small = try XCTUnwrap(MarkKits.mask(kit, MarkRequest(part: .wordmark), width: 600))
        let big = try XCTUnwrap(MarkKits.mask(kit, MarkRequest(part: .wordmark), width: 800))
        XCTAssertGreaterThan(pixels(small.image).at(2, 2).a, 200, "under 640 px: the small variant")
        XCTAssertEqual(pixels(big.image).at(2, 2).a, 0)
        let leaf = try XCTUnwrap(MarkKits.mask(kit, MarkRequest(part: .leaf), width: 100))
        XCTAssertEqual(leaf.image.width, 100)
        XCTAssertEqual(leaf.image.height, 95)
    }

    func testCoProducedCreditFollowsARule() throws {
        let kit = try installedKit()
        let plain = try XCTUnwrap(MarkKits.mask(kit, MarkRequest(part: .lockup, tiny: "PHOTOGRAPHY · 2026"), width: 1000))
        let credit = try XCTUnwrap(MarkKits.mask(kit, MarkRequest(part: .lockup, tiny: "PHOTOGRAPHY · 2026", with: "Xiaoxi",
                                                                   role: "Model · Co-produced"), width: 1000))
        XCTAssertGreaterThan(credit.image.width, plain.image.width + 200)
        XCTAssertEqual(credit.centerX, CGFloat(credit.image.width) / 2, accuracy: 1)
        // The rule: a thin solid column right after the wordmark (0.30 cap past its end).
        let px = pixels(credit.image)
        let xr = 1000 + 30
        XCTAssertGreaterThan(px.at(xr + 1, 90).a, 200)
        XCTAssertEqual(px.at(xr - 8, 90).a, 0)
    }

    // MARK: 自动

    func testAutoRules() {
        let dark = MarkStats(mean: 0.2, std: 0.05, p90: 0.3)
        let brightFlat = MarkStats(mean: 0.85, std: 0.05, p90: 0.9)
        let brightBusy = MarkStats(mean: 0.6, std: 0.25, p90: 0.95)
        XCTAssertEqual(MarkTreatment.auto(.quiet, dark), MarkTreatment(look: .white, alpha: 1))
        XCTAssertEqual(MarkTreatment.auto(.quiet, brightFlat), MarkTreatment(look: .dark, alpha: 1))
        XCTAssertEqual(MarkTreatment.auto(.quiet, brightBusy), MarkTreatment(look: .box, alpha: 1, boxAlpha: 0.80))
        XCTAssertEqual(MarkTreatment.auto(.cover, dark).look, .white)
        XCTAssertEqual(MarkTreatment.auto(.cover, brightFlat).look, .dark)
        XCTAssertEqual(MarkTreatment.auto(.cover, brightBusy).look, .box)
        XCTAssertEqual(MarkTreatment.auto(.veil, dark), MarkTreatment(look: .white, alpha: 0.202))
        XCTAssertEqual(MarkTreatment.auto(.veil, brightFlat), MarkTreatment(look: .dark, alpha: 0.15))
        XCTAssertEqual(MarkTreatment.auto(.leaf, dark).look, .white)
        XCTAssertEqual(MarkTreatment.auto(.leaf, brightFlat).look, .dark)
        // A set opacity wins over the look's own.
        let kitSource = MarkSource.picture(UIImage())
        let p = MarkPainter(source: kitSource, look: .auto, use: .quiet, opacity: 0.5, photo: solid(.black, 10, 10))
        XCTAssertEqual(p.treatment(dark), MarkTreatment(look: .white, alpha: 0.5))
        XCTAssertEqual(MarkPainter(source: kitSource, look: .dark, use: .veil, opacity: nil, photo: solid(.black, 10, 10)).treatment(dark),
                       MarkTreatment(look: .dark, alpha: 0.16))
    }

    func testAutoPrefersWhiteThroughMidtones() {
        let textured = MarkStats(mean: 0.56, std: 0.18, p90: 0.80)
        let lightMidtone = MarkStats(mean: 0.74, std: 0.05, p90: 0.81)
        for use in MarkUse.allCases {
            XCTAssertEqual(MarkTreatment.auto(use, textured).look, .white, use.label)
            XCTAssertEqual(MarkTreatment.auto(use, lightMidtone).look, .white, use.label)
        }
        XCTAssertLessThan(MarkTreatment.auto(.veil, lightMidtone).alpha, 0.3)
    }

    // MARK: renders

    /// 落款 at the bottom of a photo that is white above and black below: the mark reads what is under it
    /// (the bottom), so it turns white. Reading the wrong half would make it dark.
    func testAutoReadsWhatIsUnderTheMark() throws {
        _ = try installedKit()
        let photo = halves(top: .white, bottom: .black, 1200, 1600)
        let (on, off) = try renderPair(photo, use: .quiet, look: nil)
        let changed = diff(on, off)
        XCTAssertGreaterThan(changed.count, 200)
        XCTAssertGreaterThan(changed.meanAfter, changed.meanBefore + 0.3, "white letters on the black half")
        XCTAssertGreaterThan(changed.minY, Double(on.height) * 0.6, "落款 sits at the bottom")
    }

    func testAutoDrawsWhiteLettersWithoutABoxOnMidtones() throws {
        _ = try installedKit()
        let photo = halves(top: UIColor(white: 0.60, alpha: 1), bottom: UIColor(white: 0.74, alpha: 1), 1200, 1600)
        for use in [MarkUse.quiet, .cover] {
            let (on, off) = try renderPair(photo, use: use, look: .auto)
            let change = diff(on, off)
            XCTAssertGreaterThan(change.count, 200, use.label)
            XCTAssertGreaterThan(change.meanAfter, change.meanBefore + 0.12, use.label)
            XCTAssertEqual(change.darkened, 0, "unexpected dark ink or backing for \(use.label)")
        }
    }

    func testAutoTurnsDarkOnBrightAndBoxesOnBusy() throws {
        _ = try installedKit()
        let bright = solid(UIColor(white: 0.93, alpha: 1), 1200, 1600)
        let (b1, b0) = try renderPair(bright, use: .quiet, look: nil)
        let d1 = diff(b1, b0)
        XCTAssertLessThan(d1.meanAfter, d1.meanBefore - 0.3, "dark letters on a bright, flat photo")

        let busy = checker(1200, 1600, cell: 6)
        let (c1, c0) = try renderPair(busy, use: .quiet, look: nil)
        let d2 = diff(c1, c0)
        XCTAssertLessThan(d2.meanAfter, 0.5, "a black box under the letters on a bright, busy photo")
        XCTAssertGreaterThan(d2.count, d1.count, "the box covers more than the letters")
    }

    func testEveryLookDrawsSomethingDifferent() throws {
        _ = try installedKit()
        let photo = gradient(1200, 1600)
        var seen: [MarkLook: [UInt8]] = [:]
        for look in [MarkLook.white, .dark, .box, .tint, .glass, .metal] {
            let (on, off) = try renderPair(photo, use: .cover, look: look)
            XCTAssertGreaterThan(diff(on, off).count, 100, "\(look) draws")
            seen[look] = pixels(on).bytes
        }
        let looks = Array(seen.keys)
        for i in 0..<looks.count {
            for j in (i + 1)..<looks.count {
                XCTAssertNotEqual(seen[looks[i]], seen[looks[j]], "\(looks[i]) and \(looks[j]) look the same")
            }
        }
    }

    /// A kit's mark takes 阴影、描边、背景 like any other (MarkEffectsTests has what each one draws).
    func testKitMarkTakesShadowOutlineAndPlate() throws {
        _ = try installedKit()
        let photo = solid(UIColor(white: 0.72, alpha: 1), 1200, 1600)
        var sig = SignatureSettings(text: "studio")
        sig.kit = kitId
        func render(_ fx: MarkEffects?) throws -> CGImage {
            var style = FrameStyle(template: .none)
            style.sign = true
            style.applyMarkUse(.cover)
            style.signPlace = .center
            style.markLook = .white
            style.markEffects = fx
            return try XCTUnwrap(FrameRenderer.render(photo: photo, style: style, info: PhotoInfo(), canvas: CanvasSpec.fixed(.r3x4, width: 1440),
                                                      signature: sig).cgImage)
        }
        let plain = try render(nil)
        var counts: [Int] = []
        for part in ["shadow", "stroke", "plate"] {
            var fx = MarkEffects()
            switch part {
            case "shadow": fx.shadow = MarkEffects.Shadow()
            case "stroke": fx.stroke = MarkEffects.Stroke()
            default: fx.plate = MarkEffects.Plate()
            }
            let d = diff(try render(fx), plain)
            XCTAssertGreaterThan(d.count, 200, part)
            XCTAssertEqual(d.darkened, d.count, "\(part): 自动 is dark round white letters")
            counts.append(d.count)
        }
        XCTAssertGreaterThan(counts[2], counts[0], "the plate covers more than the shadow")
    }

    func testPicturesWithoutALookStayAsBefore() throws {
        // An imported red picture, no look: drawn in its own colors (the old way), not through the painter.
        var style = FrameStyle(template: .white)
        style.sign = true
        var sig = SignatureSettings(text: "studio")
        let red = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 100)).image { ctx in
            UIColor.red.setFill()
            ctx.cgContext.fill(CGRect(x: 0, y: 0, width: 300, height: 100))
        }
        let name = try XCTUnwrap(MarkStore.save(try XCTUnwrap(red.pngData())))
        defer { MarkStore.remove(named: name) }
        sig.image = name
        XCTAssertNil(MarkPlan.make(style: style, signature: sig, info: PhotoInfo(), photo: solid(.gray, 100, 100)))
        let out = try XCTUnwrap(FrameRenderer.render(photo: solid(.black, 1200, 1600), style: style, info: PhotoInfo(),
                                                     canvas: CanvasSpec.fixed(.r3x4, width: 1440), signature: sig).cgImage)
        let px = pixels(out)
        var reds = 0
        for y in stride(from: 0, to: out.height, by: 4) {
            for x in stride(from: 0, to: out.width, by: 4) {
                let p = px.at(x, y)
                if p.r > 200, p.g < 60, p.b < 60 { reds += 1 }
            }
        }
        XCTAssertGreaterThan(reds, 50, "the picture keeps its red")
    }

    func testPlacesOnTheShortSide() {
        let fit = SignFit(aspect: 4, heightBased: false, margin: 0.045, centerX: 0.5)
        let vis = CGRect(x: 0, y: 0, width: 1000, height: 1500)
        let low = fit.rect(in: vis, size: 0.4, place: .lower)
        XCTAssertEqual(low.width, 400, accuracy: 0.01)
        XCTAssertEqual(low.midY, 1500 * 0.74, accuracy: 0.01)
        XCTAssertEqual(low.midX, 500, accuracy: 0.01)
        let br = fit.rect(in: vis, size: 0.4, place: .bottomRight)
        XCTAssertEqual(br.maxX, 1000 - 45, accuracy: 0.01)
        XCTAssertEqual(br.maxY, 1500 - 45, accuracy: 0.01)
        let leaf = SignFit(aspect: 1.05, heightBased: true, margin: 0.045, centerX: 0.5).rect(in: vis, size: 0.045, place: .bottomRight)
        XCTAssertEqual(leaf.height, 45, accuracy: 0.01)
        // 自动 picks the calm spot: busy top, calm bottom.
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 600), format: { let f = UIGraphicsImageRendererFormat(); f.scale = 1; return f }()).image { ctx in
            UIColor.gray.setFill()
            ctx.cgContext.fill(CGRect(x: 0, y: 0, width: 400, height: 600))
            // Stripes over the top half only; the bottom half stays flat grey.
            for i in 0..<100 { (i % 2 == 0 ? UIColor.white : UIColor.black).setFill(); ctx.cgContext.fill(CGRect(x: CGFloat(i * 4), y: 0, width: 4, height: 300)) }
        }.cgImage!
        XCTAssertEqual(MarkPlan.calmest(.cover, fit: fit, size: 0.46, photo: photo), .lower)
    }

    func testStyleFieldsDecodeAndSurviveATemplateSwitch() throws {
        // A style saved before marks had looks.
        let old = #"{"template":"white","sign":true,"signPlace":"bottomRight","signSize":0.3,"signOpacity":0.8}"#
        let s = try JSONDecoder().decode(FrameStyle.self, from: Data(old.utf8))
        XCTAssertNil(s.markUse)
        XCTAssertNil(s.markLook)
        XCTAssertNil(s.markAutoOpacity)
        XCTAssertEqual(s.signPlace, .bottomRight)

        var t = FrameStyle(template: .white)
        t.sign = true
        t.applyMarkUse(.veil)
        t.markLook = .glass
        t.markTiny = ""
        t.markWith = "XIAOXI"
        t.markRole = "MODEL"
        XCTAssertEqual(t.signPlace, .lower)
        XCTAssertEqual(t.signSize, 0.80)
        let back = try JSONDecoder().decode(FrameStyle.self, from: JSONEncoder().encode(t))
        XCTAssertEqual(back, t)
        let sw = t.switched(to: .black)
        XCTAssertEqual(sw.markUse, .veil)
        XCTAssertEqual(sw.markLook, .glass)
        XCTAssertEqual(sw.markTiny, "")
        XCTAssertEqual(sw.markWith, "XIAOXI")
        XCTAssertEqual(sw.signPlace, .lower)

        // An older signature without a kit, and one with: renders refresh when the kit is used (and only once it is installed).
        let sig = try JSONDecoder().decode(SignatureSettings.self, from: Data(#"{"text":"m","style":"sans","white":true}"#.utf8))
        XCTAssertNil(sig.kit)
        var k = sig
        k.kit = kitId
        XCTAssertEqual(k.cacheKey, sig.cacheKey, "a kit that is not installed changes nothing")
        let kit = try installedKit()
        XCTAssertNotEqual(k.cacheKey, sig.cacheKey)
        XCTAssertTrue(k.cacheKey.contains(kit.version))
    }

    func testTinyLineTakesTheYear() throws {
        let kit = try installedKit()
        XCTAssertEqual(MarkRequest.tiny(style: nil, kit: kit, year: 2025), "PHOTOGRAPHY")
        XCTAssertEqual(MarkRequest.tiny(style: nil, kit: kit, year: 2025, use: .cover), "PHOTOGRAPHY · 2025")
        XCTAssertEqual(MarkRequest.tiny(style: "PHOTOGRAPHY · {year}", kit: kit, year: 2025), "PHOTOGRAPHY · 2025")
        XCTAssertNil(MarkRequest.tiny(style: "", kit: kit, year: 2025))
        XCTAssertEqual(MarkRequest.tiny(style: "SHOT ON FILM · {year}", kit: kit, year: 1999), "SHOT ON FILM · 1999")
    }

    func testQuietMarkOnOldStyleDefaultsToPhotographyAndRespectsTinySwitch() throws {
        _ = try installedKit()
        let photo = solid(.black, 1000, 1200)
        var signature = SignatureSettings(text: "studio")
        signature.kit = kitId
        var info = PhotoInfo()
        info.date = Date(timeIntervalSince1970: 1_761_000_000)
        var style = try JSONDecoder().decode(FrameStyle.self, from: Data(#"{"template":"white","sign":true}"#.utf8))
        func request() throws -> MarkRequest {
            let plan = try XCTUnwrap(MarkPlan.make(style: style, signature: signature, info: info, photo: photo))
            guard case .kit(_, let req) = plan.painter.source else { throw NSError(domain: "Expected kit renderer", code: 1) }
            return req
        }
        XCTAssertEqual(try request(), MarkRequest(part: .lockup, tiny: "PHOTOGRAPHY", captionHeight: 0.36))
        let kit = try XCTUnwrap(signature.markKit)
        let standard = try XCTUnwrap(MarkKits.mask(kit, try request(), width: 1000))
        style.quietCaptionHeight = 0.52
        let enlarged = try XCTUnwrap(MarkKits.mask(kit, try request(), width: 1000))
        XCTAssertEqual(standard.image.width, enlarged.image.width)
        XCTAssertEqual(enlarged.image.height - standard.image.height, 16)
        XCTAssertEqual(style.switched(to: .black).resolvedQuietCaptionHeight, 0.52)
        style.applyMarkUse(.cover)
        XCTAssertNil(try request().captionHeight)
        style.applyMarkUse(.quiet)
        XCTAssertEqual(try request().captionHeight, 0.52)
        XCTAssertEqual(style.signSize, 0.22)
        XCTAssertEqual(style.signPlace, .bottomCenter)
        style.markTiny = ""
        XCTAssertNil(try request().tiny)
    }

    func testFreePositionOpacityAndSmallWatermarkPixels() throws {
        let kit = try installedKit()
        let photo = solid(.black, 400, 500)
        let canvas = CanvasSpec.fixed(.r3x4, width: 360)
        var style = FrameStyle(template: .none)
        style.sign = true
        style.applyMarkUse(.quiet)
        style.markLook = .white
        style.markAutoOpacity = false
        style.signCenter = CGPoint(x: 0.375, y: 0.62)
        var sig = SignatureSettings(text: "studio")
        sig.kit = kit.id
        func render() -> FrameRenderer.Result {
            FrameRenderer.renderWithReport(photo: photo, style: style, info: PhotoInfo(), canvas: canvas, signature: sig)
        }
        XCTAssertEqual(try JSONDecoder().decode(FrameStyle.self, from: JSONEncoder().encode(style)), style)
        for size in [0.010, 0.017, 0.0835, 0.2237, 0.47] {
            style.signSize = size
            let result = render()
            let rect = try XCTUnwrap(result.signatureRect)
            XCTAssertEqual(rect.midX / result.size.width, 0.375, accuracy: 0.0001)
            XCTAssertEqual(rect.midY / result.size.height, 0.62, accuracy: 0.0001)
            XCTAssertEqual(rect.width / result.size.width, size, accuracy: 0.0001)
            let crop = try XCTUnwrap(result.image.cgImage?.cropping(to: rect.integral))
            let rgba = try XCTUnwrap(MarkPixels.rgba(crop))
            XCTAssertTrue(stride(from: 0, to: rgba.count, by: 4).contains { rgba[$0] > 4 }, "missing mark at size \(size)")
        }
        style.signOpacity = 0.283
        let lower = try XCTUnwrap(render().image.cgImage)
        style.signOpacity = 0.712
        let higher = try XCTUnwrap(render().image.cgImage)
        let change = diff(higher, lower)
        XCTAssertGreaterThan(change.meanAfter - change.meanBefore, 0.2)
        style.signCenter = CGPoint(x: 0, y: 1)
        let edge = render()
        let rect = try XCTUnwrap(edge.signatureRect)
        XCTAssertEqual(rect.minX, 0, accuracy: 0.01)
        XCTAssertEqual(rect.maxY, edge.size.height, accuracy: 0.01)
        style.applyMarkUse(.leaf)
        XCTAssertNil(style.signCenter)
    }

    func testEveryKitLookRemainsVisibleAtMinimumSizeAndFadesToZero() throws {
        let kit = try installedKit()
        var signature = SignatureSettings(text: "studio")
        signature.kit = kit.id
        var style = FrameStyle(template: .none)
        style.sign = true
        style.applyMarkUse(.quiet)
        style.signSize = 0.01
        style.markAutoOpacity = false
        let photo = solid(.gray, 400, 500)
        let canvas = CanvasSpec.fixed(.r3x4, width: 360)
        func render() throws -> [UInt8] {
            let image = FrameRenderer.render(photo: photo, style: style, info: PhotoInfo(), canvas: canvas, signature: signature)
            return try XCTUnwrap(image.cgImage.flatMap { MarkPixels.rgba($0) })
        }
        style.sign = false
        let background = try render()
        style.sign = true
        for look in [MarkLook.auto, .white, .dark, .box, .tint, .glass, .metal] {
            style.markLook = look
            style.signOpacity = 1
            XCTAssertTrue(try render() != background, "invisible at minimum size: \(look)")
            style.signOpacity = 0
            XCTAssertTrue(try render() == background, "still visible at zero opacity: \(look)")
        }
    }

    func testOrientationPlacementSurvivesReopenAndPortraitCanvas() throws {
        var signature = SignatureSettings(text: "studio")
        signature.kit = try installedKit().id
        let wide = solid(.black, 600, 400)
        let tall = solid(.black, 400, 600)
        var style = FrameStyle(template: .white)
        style.sign = true
        style.applyMarkUse(.quiet)
        func result(_ photo: CGImage, canvas: CanvasSpec = .original(long: 720)) -> FrameRenderer.Result {
            FrameRenderer.renderWithReport(photo: photo, style: style, info: PhotoInfo(), canvas: canvas, signature: signature)
        }
        let h = result(wide), v = result(tall)
        let hRect = try XCTUnwrap(h.signatureRect), vRect = try XCTUnwrap(v.signatureRect)
        let wideGap = (h.photoRect.maxY - hRect.maxY) / h.photoRect.height
        let tallGap = (v.photoRect.maxY - vRect.maxY) / v.photoRect.height
        XCTAssertEqual(tallGap, 0.03, accuracy: 0.001)
        XCTAssertEqual(wideGap, tallGap, accuracy: 0.001)

        style.signCenter = CGPoint(x: 0.4, y: 0.7) // Earlier versions saved a single centre.
        style.setPlacement(MarkPlacement(place: .bottomRight), for: .landscape)
        XCTAssertEqual(style.placement(for: .portrait).center, style.signCenter)
        style.applyMarkUse(.quiet, for: .portrait)
        XCTAssertEqual(style.placement(for: .landscape).place, .bottomRight)
        style.setPlacement(MarkPlacement(place: .center, center: CGPoint(x: 0.3, y: 0.62)), for: .portrait)
        style = try JSONDecoder().decode(FrameStyle.self, from: JSONEncoder().encode(style))
        let portrait = result(tall)
        XCTAssertEqual(try XCTUnwrap(portrait.signatureRect).midY / portrait.size.height, 0.62, accuracy: 0.001)
        let wideOnTall = result(wide, canvas: .fixed(.r3x4, width: 600))
        XCTAssertEqual(wideOnTall.orientation, .landscape)
        XCTAssertGreaterThan(try XCTUnwrap(wideOnTall.signatureRect).midX, wideOnTall.size.width * 0.7)
        XCTAssertEqual(style.switched(to: .black).placement(for: .portrait), style.placement(for: .portrait))
        XCTAssertEqual(style.placement(for: .square).center, style.signCenter)
    }

    func testWordmarkAndCaptionTrackingChangeInkSeparately() throws {
        let kit = try installedKit()
        func mask(_ word: Double, _ caption: Double) throws -> MarkMask {
            try XCTUnwrap(MarkKits.mask(kit, MarkRequest(part: .lockup, tiny: "PHOTOGRAPHY · 2026", captionHeight: 0.36,
                                                        wordTracking: word, captionTracking: caption), width: 1000))
        }
        let original = try mask(0, 0), loose = try mask(0.4, 0), tight = try mask(-0.1, 0)
        let compact = try mask(0, -0.5), spaced = try mask(0, 0.8)
        func inkWidth(_ m: MarkMask, below: Bool) throws -> CGFloat {
            let cut = 150
            let region = CGRect(x: 0, y: below ? cut : 0, width: m.image.width, height: below ? m.image.height - cut : cut)
            return try XCTUnwrap(m.image.cropping(to: region).flatMap(MarkPixels.alphaBounds)).width
        }
        XCTAssertLessThan(try inkWidth(compact, below: true), try inkWidth(original, below: true) - 50)
        XCTAssertGreaterThan(try inkWidth(spaced, below: true), try inkWidth(original, below: true) + 50)
        XCTAssertEqual(try inkWidth(compact, below: false), try inkWidth(spaced, below: false), accuracy: 2)
        XCTAssertEqual(try inkWidth(loose, below: false) - inkWidth(tight, below: false), 350, accuracy: 3)
        XCTAssertEqual(try inkWidth(loose, below: true), try inkWidth(tight, below: true), accuracy: 2)
    }

    /// Measure an actual letter after fitting the mask to the final canvas, including the small-logo path.
    func testTrackingMovesLettersWithoutResizingThePrintedGlyphs() throws {
        try checkPrintedGlyphs(kit: installedKit())
    }

    func testRealKitTrackingKeepsPrintedGlyphsAtTheirSize() throws {
        guard let folder = ProcessInfo.processInfo.environment["PUBFLOW_MARK_KIT"] else { throw XCTSkip("External kit not set") }
        let kit = try MarkKits.install(from: URL(fileURLWithPath: folder))
        defer { MarkKits.remove(kit.id) }
        try checkPrintedGlyphs(kit: kit)
        try checkFullWidthPhotography(kit)
        try checkWeights(kit)

        var sig = SignatureSettings(text: "studio")
        sig.kit = kit.id
        var style = FrameStyle.preset(.signature)
        style.applyMarkUse(.quiet)
        style.signSize = 0.145
        style.wordTracking = 0.194
        style.markLook = .white
        style.markAutoOpacity = false
        for gray in [0.0, 0.35] {
            let photo = solid(UIColor(white: gray, alpha: 1), 1000, 1200)
            for alpha in [0.0, 0.5, 1.0] {
                style.signOpacity = alpha
                let result = FrameRenderer.renderWithReport(photo: photo, style: style, info: PhotoInfo(),
                                                            canvas: .original(long: 1200), signature: sig)
                let bounds = try XCTUnwrap(result.signatureRect)
                let crop = try XCTUnwrap(result.image.cgImage?.cropping(to: bounds.integral))
                let px = pixels(crop)
                let peak = stride(from: 0, to: px.bytes.count, by: 4).map { px.bytes[$0] }.max() ?? 0
                XCTAssertEqual(Double(peak), 255 * (gray + (1 - gray) * alpha), accuracy: 3)
            }
        }
    }

    private func checkPrintedGlyphs(kit: MarkKit) throws {
        var signature = SignatureSettings(text: "studio")
        signature.kit = kit.id
        var style = FrameStyle(template: .none)
        style.sign = true
        style.applyMarkUse(.quiet)
        style.markLook = .white
        let photo = solid(.black, 1200, 1600)

        func letter(in image: CGImage, rows: Range<Int>) throws -> CGRect {
            let px = pixels(image)
            var x0: Int?, x1 = 0, y0 = image.height, y1 = 0
            for x in 0..<image.width {
                let ys = rows.filter { px.at(x, $0).r > 128 }
                if let first = ys.first, let last = ys.last {
                    x0 = x0 ?? x
                    x1 = x
                    y0 = min(y0, first)
                    y1 = max(y1, last)
                } else if x0 != nil { break }
            }
            let left = try XCTUnwrap(x0)
            return CGRect(x: left, y: y0, width: x1 - left + 1, height: y1 - y0 + 1)
        }
        func printed(_ word: Double, _ caption: Double, _ canvas: CanvasSpec) throws -> (CGRect, CGRect, CGRect) {
            style.wordTracking = word
            style.captionTracking = caption
            let result = FrameRenderer.renderWithReport(photo: photo, style: style, info: PhotoInfo(), canvas: canvas, signature: signature)
            let bounds = try XCTUnwrap(result.signatureRect)
            let crop = try XCTUnwrap(result.image.cgImage?.cropping(to: bounds.integral))
            let h = crop.height
            return (bounds, try letter(in: crop, rows: (h / 5)..<(h * 7 / 10)),
                    try letter(in: crop, rows: (h * 4 / 5)..<h))
        }
        for width in [600, 1440] {
            let canvas = CanvasSpec.fixed(.r3x4, width: CGFloat(width))
            let base = try printed(0, 0, canvas)
            for (word, caption) in [(0.65, 0.0), (0.0, 1.2)] {
                let spaced = try printed(word, caption, canvas)
                XCTAssertGreaterThan(spaced.0.width, base.0.width * 1.12)
                XCTAssertEqual(spaced.0.height, base.0.height, accuracy: 1)
                XCTAssertEqual(spaced.1.width, base.1.width, accuracy: 2)
                XCTAssertEqual(spaced.1.height, base.1.height, accuracy: 2)
                XCTAssertEqual(spaced.2.width, base.2.width, accuracy: 2)
                XCTAssertEqual(spaced.2.height, base.2.height, accuracy: 2)
            }
        }
    }

    func testTranslucentPictureHasFullManualOpacityRange() throws {
        let name = try XCTUnwrap(MarkStore.save(png(120, 60) { c, _ in
            UIColor.red.withAlphaComponent(0.34).setFill()
            c.fill(CGRect(x: 5, y: 5, width: 110, height: 50))
        }))
        defer { MarkStore.remove(named: name) }
        var sig = SignatureSettings(text: "studio")
        sig.image = name
        var style = FrameStyle(template: .none)
        style.sign = true
        style.markAutoOpacity = false
        let photo = solid(.black, 600, 800)
        for look in [MarkLook.original, .white] {
            style.markLook = look
            for alpha in [0.0, 0.5, 1.0] {
                style.signOpacity = alpha
                let out = FrameRenderer.renderWithReport(photo: photo, style: style, info: PhotoInfo(),
                                                         canvas: .original(long: 800), signature: sig)
                let rect = try XCTUnwrap(out.signatureRect)
                let rgba = pixels(try XCTUnwrap(out.image.cgImage))
                let red = rgba.at(Int(rect.midX), Int(rect.midY)).r
                XCTAssertEqual(Double(red), 255 * alpha, accuracy: 3)
            }
        }
        style.signOpacity = 0.54
        style.applyMarkUse(.quiet)
        XCTAssertEqual(style.markAutoOpacity, false)
        XCTAssertEqual(style.signOpacity, 0.54)
    }

    func testTextSignatureKeepsFontSizeAsTrackingIncreases() throws {
        var sig = SignatureSettings(text: "studio")
        sig.text = "STUDIO STUDIO"
        sig.style = .sans
        let normal = Signature.image(sig), wide = Signature.image(sig, tracking: 0.6)
        XCTAssertGreaterThan(wide.size.width, normal.size.width)
        let a = try XCTUnwrap(normal.cgImage.flatMap(MarkPixels.alphaBounds))
        let b = try XCTUnwrap(wide.cgImage.flatMap(MarkPixels.alphaBounds))
        XCTAssertGreaterThan(b.width, a.width)
        XCTAssertEqual(b.height, a.height, accuracy: 1)
    }

    // MARK: the real kit (optional)

    /// With PUBFLOW_MARK_KIT (a kit folder from mark_to_app.py --dry) and PUBFLOW_MARK_PHOTOS (a folder of JPEGs):
    /// every usage × look on each photo, as one contact sheet in PUBFLOW_SHOTS/marks/.
    func testRealKitContactSheet() throws {
        let env = ProcessInfo.processInfo.environment
        guard let kitDir = env["PUBFLOW_MARK_KIT"], let shots = env["PUBFLOW_SHOTS"] else {
            throw XCTSkip("PUBFLOW_MARK_KIT not set")
        }
        let kit = try MarkKits.install(from: URL(fileURLWithPath: kitDir))
        defer { MarkKits.remove(kit.id) }
        var photos: [CGImage] = []
        if let dir = env["PUBFLOW_MARK_PHOTOS"] {
            let files = (try? FileManager.default.contentsOfDirectory(atPath: dir))?.filter { $0.lowercased().hasSuffix(".jpg") }.sorted() ?? []
            for f in files.prefix(6) {
                if let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: dir).appendingPathComponent(f) as CFURL, nil),
                   let img = CGImageSourceCreateImageAtIndex(src, 0, nil) { photos.append(img) }
            }
        }
        if photos.isEmpty { photos = [gradient(1200, 1600), halves(top: .white, bottom: .black, 1600, 1200)] }
        var sig = SignatureSettings(text: "studio")
        sig.kit = kit.id
        var tiles: [UIImage] = []
        let rows: [(MarkUse, MarkLook?)] = [(.quiet, nil), (.cover, nil), (.veil, nil), (.leaf, nil), (.quiet, .box), (.cover, .tint),
                                            (.cover, .glass), (.cover, .metal)]
        for photo in photos {
            for (use, look) in rows {
                var style = FrameStyle(template: .none)
                style.sign = true
                style.applyMarkUse(use)
                if let look { style.markLook = look }
                var info = PhotoInfo()
                info.date = Date(timeIntervalSince1970: 1_761_000_000)
                let img = FrameRenderer.render(photo: photo, style: style, info: info, canvas: CanvasSpec.fixed(.r3x4, width: 1440), signature: sig)
                tiles.append(label(img, "\(use.label) · \(look?.label ?? "自动")"))
            }
        }
        let cols = rows.count, w: CGFloat = 360, h: CGFloat = 480 + 28
        let sheet = UIGraphicsImageRenderer(size: CGSize(width: CGFloat(cols) * w, height: CGFloat((tiles.count + cols - 1) / cols) * h)).image { _ in
            for (i, t) in tiles.enumerated() { t.draw(in: CGRect(x: CGFloat(i % cols) * w, y: CGFloat(i / cols) * h, width: w, height: h)) }
        }
        let out = URL(fileURLWithPath: shots).appendingPathComponent("marks", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try XCTUnwrap(sheet.jpegData(compressionQuality: 0.88)).write(to: out.appendingPathComponent("kit-contact.jpg"))
    }

    // MARK: helpers

    private func renderPair(_ photo: CGImage, use: MarkUse, look: MarkLook?) throws -> (CGImage, CGImage) {
        var sig = SignatureSettings(text: "studio")
        sig.kit = kitId
        var style = FrameStyle(template: .none)
        style.sign = true
        style.applyMarkUse(use)
        if use == .cover { style.signPlace = .center }
        if let look { style.markLook = look }
        var off = style
        off.sign = false
        let a = try XCTUnwrap(FrameRenderer.render(photo: photo, style: style, info: PhotoInfo(), canvas: CanvasSpec.fixed(.r3x4, width: 1440), signature: sig).cgImage)
        let b = try XCTUnwrap(FrameRenderer.render(photo: photo, style: off, info: PhotoInfo(), canvas: CanvasSpec.fixed(.r3x4, width: 1440), signature: sig).cgImage)
        return (a, b)
    }

    private struct Diff {
        var count = 0
        var darkened = 0
        var meanBefore = 0.0
        var meanAfter = 0.0
        var minY = Double.infinity
    }

    private func diff(_ a: CGImage, _ b: CGImage) -> Diff {
        let pa = pixels(a), pb = pixels(b)
        var d = Diff()
        var sa = 0.0, sb = 0.0
        for y in stride(from: 0, to: a.height, by: 2) {
            for x in stride(from: 0, to: a.width, by: 2) {
                let p = pa.at(x, y), q = pb.at(x, y)
                let la = (Double(p.r) + Double(p.g) + Double(p.b)) / 765, lb = (Double(q.r) + Double(q.g) + Double(q.b)) / 765
                if abs(la - lb) > 0.04 {
                    d.count += 1
                    if la < lb { d.darkened += 1 }
                    sa += la
                    sb += lb
                    d.minY = min(d.minY, Double(y))
                }
            }
        }
        if d.count > 0 {
            d.meanAfter = sa / Double(d.count)
            d.meanBefore = sb / Double(d.count)
        }
        return d
    }

    private func label(_ img: UIImage, _ text: String) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 360, height: 508)).image { ctx in
            UIColor(white: 0.12, alpha: 1).setFill()
            ctx.cgContext.fill(CGRect(x: 0, y: 0, width: 360, height: 508))
            img.draw(in: CGRect(x: 0, y: 0, width: 360, height: 480))
            (text as NSString).draw(at: CGPoint(x: 8, y: 484), withAttributes: [.font: UIFont.systemFont(ofSize: 15), .foregroundColor: UIColor.white])
        }
    }

    private func png(_ w: Int, _ h: Int, _ draw: (CGContext, CGSize) -> Void) -> Data {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = false
        let size = CGSize(width: w, height: h)
        return UIGraphicsImageRenderer(size: size, format: fmt).pngData { ctx in draw(ctx.cgContext, size) }
    }

    private func solid(_ c: UIColor, _ w: Int, _ h: Int) -> CGImage {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: fmt).image { ctx in
            c.setFill()
            ctx.cgContext.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }.cgImage!
    }

    private func halves(top: UIColor, bottom: UIColor, _ w: Int, _ h: Int) -> CGImage {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: fmt).image { ctx in
            top.setFill()
            ctx.cgContext.fill(CGRect(x: 0, y: 0, width: w, height: h / 2))
            bottom.setFill()
            ctx.cgContext.fill(CGRect(x: 0, y: h / 2, width: w, height: h - h / 2))
        }.cgImage!
    }

    private func checker(_ w: Int, _ h: Int, cell: Int) -> CGImage {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: fmt).image { ctx in
            UIColor(white: 0.98, alpha: 1).setFill()
            ctx.cgContext.fill(CGRect(x: 0, y: 0, width: w, height: h))
            UIColor(white: 0.35, alpha: 1).setFill()
            for y in stride(from: 0, to: h, by: cell) {
                for x in stride(from: (y / cell) % 2 * cell, to: w, by: cell * 2) {
                    ctx.cgContext.fill(CGRect(x: x, y: y, width: cell, height: cell))
                }
            }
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

    private struct Pixels {
        let bytes: [UInt8]
        let w: Int
        func at(_ x: Int, _ y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
            let i = (y * w + x) * 4
            return (bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3])
        }
    }

    private func pixels(_ img: CGImage) -> Pixels {
        Pixels(bytes: MarkPixels.rgba(img) ?? [], w: img.width)
    }
}
