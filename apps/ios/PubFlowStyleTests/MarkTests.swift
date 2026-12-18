import ImageIO
import UIKit
import XCTest
@testable import PubFlow

/// 我的水印: the imported picture signature. Old saves, the file store, and rendering in its own colors.
final class MarkTests: XCTestCase {
    private var saved: [String] = []

    override func tearDown() {
        saved.forEach { MarkStore.remove(named: $0) }
        saved = []
        super.tearDown()
    }

    // MARK: model

    func testOldSignatureSavesDecode() throws {
        // A signature saved before pictures existed.
        let old = #"{"text":"sample","style":"serif","white":false}"#
        let s = try JSONDecoder().decode(SignatureSettings.self, from: Data(old.utf8))
        XCTAssertNil(s.image)
        XCTAssertEqual(s.text, "sample")
        XCTAssertEqual(s.style, .serif)
        XCTAssertFalse(s.white)

        // Whole settings without the key, then a round trip with it.
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(AppSettings())) as! [String: Any]
        var sig = json["signature"] as! [String: Any]
        sig.removeValue(forKey: "image")
        json["signature"] = sig
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(back.signature.image)
        XCTAssertEqual(back, AppSettings())

        var settings = AppSettings()
        settings.signature.image = "ABC.png"
        let round = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertEqual(round.signature.image, "ABC.png")
        XCTAssertEqual(round, settings)
        XCTAssertNotEqual(settings.signature.cacheKey, AppSettings().signature.cacheKey)
    }

    // MARK: store

    func testStoreKeepsAlphaAndCapsSize() throws {
        // An ellipse touching all four edges: nothing to trim, the corners stay transparent.
        let data = png(3000, 1000) { c, size in
            UIColor.red.setFill()
            c.fillEllipse(in: CGRect(origin: .zero, size: size))
        }
        let name = try XCTUnwrap(MarkStore.save(data))
        saved.append(name)
        XCTAssertTrue(name.hasSuffix(".png"))
        let img = try XCTUnwrap(MarkStore.image(named: name)?.cgImage)
        XCTAssertLessThanOrEqual(max(img.width, img.height), MarkStore.maxPixel)
        XCTAssertEqual(Double(img.width) / Double(img.height), 3, accuracy: 0.05)
        let px = pixels(img)
        XCTAssertEqual(px.at(0, 0).a, 0, "corner stays transparent")
        XCTAssertEqual(px.at(img.width - 1, img.height - 1).a, 0)
        let mid = px.at(img.width / 2, img.height / 2)
        XCTAssertEqual(mid.a, 255)
        XCTAssertGreaterThan(mid.r, 240)
        XCTAssertLessThan(mid.g, 15)

        // The file is a PNG on disk, and a second import gets its own name.
        let url = MarkStore.folder.appendingPathComponent(name)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        let second = try XCTUnwrap(MarkStore.save(data))
        saved.append(second)
        XCTAssertNotEqual(second, name)

        MarkStore.remove(named: name)
        XCTAssertNil(MarkStore.image(named: name))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(MarkStore.image(named: "../settings.json"))
        XCTAssertNil(MarkStore.save(Data("not an image".utf8)))
    }

    func testStoreTrimsTransparentMargins() throws {
        let data = png(1000, 800) { c, _ in
            UIColor.blue.setFill()
            c.fill(CGRect(x: 250, y: 200, width: 500, height: 300))
        }
        let name = try XCTUnwrap(MarkStore.save(data))
        saved.append(name)
        let img = try XCTUnwrap(MarkStore.image(named: name)?.cgImage)
        XCTAssertEqual(img.width, 500)
        XCTAssertEqual(img.height, 300)
    }

    func testSignatureImagePicksPictureOrText() throws {
        var s = SignatureSettings(text: "studio")
        let text = Signature.image(s)
        XCTAssertEqual(text.size, CGSize(width: 900, height: 260))
        let name = try XCTUnwrap(MarkStore.save(redMark()))
        saved.append(name)
        s.image = name
        XCTAssertNotNil(Signature.mark(s))
        XCTAssertEqual(Signature.image(s).size, CGSize(width: 600, height: 200))
        s.image = nil
        XCTAssertEqual(Signature.image(s).size, CGSize(width: 900, height: 260), "the text cache is not mixed with the picture")
        // A missing file falls back to the text.
        s.image = "gone.png"
        XCTAssertNil(Signature.mark(s))
        XCTAssertEqual(Signature.image(s).size, CGSize(width: 900, height: 260))
    }

    // MARK: rendering

    func testPictureMarkOnThePhotoKeepsItsColors() throws {
        let name = try XCTUnwrap(MarkStore.save(redMark()))
        saved.append(name)
        var sig = SignatureSettings(text: "studio")
        sig.image = name
        let photo = solid(1200, 900, gray: 0.5)

        var st = FrameStyle.preset(.signature)
        st.signOpacity = 1
        var px = pixels(try XCTUnwrap(FrameRenderer.render(photo: photo, style: st, info: PhotoInfo(), canvas: .original(long: 1200), signature: sig).cgImage))
        XCTAssertGreaterThan(px.count { $0.r > 240 && $0.g < 20 && $0.b < 20 }, 2000, "the mark shows in red")

        // Half opacity: red mixed with the gray photo, never full red.
        st.signOpacity = 0.5
        px = pixels(try XCTUnwrap(FrameRenderer.render(photo: photo, style: st, info: PhotoInfo(), canvas: .original(long: 1200), signature: sig).cgImage))
        XCTAssertEqual(px.count { $0.r > 240 && $0.g < 20 }, 0)
        XCTAssertGreaterThan(px.count { $0.r > 170 && $0.r < 215 && $0.g > 45 && $0.g < 85 && $0.b > 45 && $0.b < 85 }, 2000)

        // No picture: the text signature as before (white on the photo), nothing red.
        sig.image = nil
        st.signOpacity = 1
        px = pixels(try XCTUnwrap(FrameRenderer.render(photo: photo, style: st, info: PhotoInfo(), canvas: .original(long: 1200), signature: sig).cgImage))
        XCTAssertEqual(px.count { $0.r > 200 && $0.g < 60 }, 0)
        XCTAssertGreaterThan(px.count { $0.r > 230 && $0.g > 230 && $0.b > 230 }, 500, "the text signature still draws")
    }

    func testPictureMarkInTheBorderIsNotInked() throws {
        let name = try XCTUnwrap(MarkStore.save(redMark()))
        saved.append(name)
        var sig = SignatureSettings(text: "studio")
        sig.image = name
        let photo = solid(1200, 900, gray: 0.5)
        var st = FrameStyle.preset(.white)
        st.sign = true
        st.signPlace = .frame
        st.signOpacity = 1
        let r = FrameRenderer.renderWithReport(photo: photo, style: st, info: PhotoInfo(), canvas: .original(long: 1440), signature: sig)
        let cg = try XCTUnwrap(r.image.cgImage)
        let px = pixels(cg)
        // Output pixels per point of the reported photo rect.
        let k = CGFloat(cg.width) / r.image.size.width
        let below = Int((r.photoRect.maxY * k).rounded(.up))
        let red = px.count { $0.r > 240 && $0.g < 20 && $0.b < 20 }
        let redBelow = px.count(fromRow: below) { $0.r > 240 && $0.g < 20 && $0.b < 20 }
        XCTAssertGreaterThan(red, 1000, "the mark keeps its red in the white border")
        XCTAssertEqual(redBelow, red, "and sits in the border under the photo")

        // The text signature in the same spot is still inked dark.
        sig.image = nil
        let t = FrameRenderer.renderWithReport(photo: photo, style: st, info: PhotoInfo(), canvas: .original(long: 1440), signature: sig)
        let tp = pixels(try XCTUnwrap(t.image.cgImage))
        XCTAssertGreaterThan(tp.count(fromRow: below) { $0.r < 90 && $0.g < 90 && $0.b < 90 }, 200)
    }

    func testSquareMarkStaysSmall() throws {
        let square = png(400, 400) { c, size in
            UIColor.red.setFill()
            c.fill(CGRect(origin: .zero, size: size))
        }
        let name = try XCTUnwrap(MarkStore.save(square))
        saved.append(name)
        var sig = SignatureSettings(text: "studio")
        sig.image = name
        var st = FrameStyle.preset(.signature)
        st.signOpacity = 1
        let out = try XCTUnwrap(FrameRenderer.render(photo: solid(1200, 900, gray: 0.5), style: st, info: PhotoInfo(),
                                                     canvas: .original(long: 1200), signature: sig).cgImage)
        let px = pixels(out)
        var minX = px.w, minY = px.h, maxX = -1, maxY = -1
        for y in 0..<px.h {
            for x in 0..<px.w {
                let p = px.at(x, y)
                guard p.r > 240, p.g < 20, p.b < 20 else { continue }
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        XCTAssertGreaterThanOrEqual(maxX, 0, "the mark draws")
        let w = maxX - minX + 1, h = maxY - minY + 1
        XCTAssertEqual(Double(w), Double(h), accuracy: 4, "keeps its own shape")
        XCTAssertLessThan(Double(h), 0.3 * Double(min(out.width, out.height)), "no taller than a wide signature")
    }

    // MARK: helpers

    private func redMark() -> Data {
        png(600, 200) { c, size in
            UIColor.red.setFill()
            c.fill(CGRect(origin: .zero, size: size))
        }
    }

    private func png(_ w: Int, _ h: Int, _ draw: (CGContext, CGSize) -> Void) -> Data {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = false
        fmt.preferredRange = .standard
        let size = CGSize(width: w, height: h)
        return UIGraphicsImageRenderer(size: size, format: fmt).pngData { ctx in draw(ctx.cgContext, size) }
    }

    private func solid(_ w: Int, _ h: Int, gray: CGFloat) -> CGImage {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.preferredRange = .standard
        return UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: fmt).image { ctx in
            UIColor(white: gray, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        }.cgImage!
    }

    private struct Pixel { let r, g, b, a: UInt8 }

    private struct Pixels {
        let w, h: Int
        let data: [UInt8]
        func at(_ x: Int, _ y: Int) -> Pixel {
            let i = (y * w + x) * 4
            return Pixel(r: data[i], g: data[i + 1], b: data[i + 2], a: data[i + 3])
        }
        func count(fromRow y0: Int = 0, _ match: (Pixel) -> Bool) -> Int {
            var n = 0
            for y in max(0, y0)..<h {
                for x in 0..<w where match(at(x, y)) { n += 1 }
            }
            return n
        }
    }

    /// 8-bit sRGB RGBA, top row first.
    private func pixels(_ img: CGImage) -> Pixels {
        let w = img.width, h = img.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        data.withUnsafeMutableBytes { buf in
            let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return Pixels(w: w, h: h, data: data)
    }
}
