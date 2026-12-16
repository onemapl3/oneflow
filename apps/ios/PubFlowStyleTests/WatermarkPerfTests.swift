import XCTest
import UIKit
import Darwin
@testable import PubFlow

final class WatermarkPerfTests: XCTestCase {

    private static func rssMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info>.size) / 4
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    /// Creates a realistic 4000x2667 (10.7 MP) textured photo (or loads real Canon R6 JPEGs when available).
    private func makeTestPhotos(count: Int) throws -> [(SourcePhoto, PItem, PhotoInfo)] {
        if let dir = ProcessInfo.processInfo.environment["PF_WM_BENCH_DIR"],
           FileManager.default.fileExists(atPath: dir) {
            let urls = PhotoFiles.pictures(in: [URL(fileURLWithPath: dir)])
            if !urls.isEmpty {
                var loaded: [(SourcePhoto, PItem, PhotoInfo)] = []
                for i in 0..<count {
                    let u = urls[i % urls.count]
                    if let (src, info) = PhotoSource.load(file: u, maxPixel: 4800) {
                        let it = PItem(id: "bench-\(i)", w: src.image.width, h: src.image.height)
                        loaded.append((src, it, info))
                    }
                }
                if loaded.count == count { return loaded }
            }
        }
        // Deterministic 4000x2667 synthetic photos with gradients & high-frequency texture so auto/glass/metal work realistically.
        let w = 4000, h = 2667
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        var out: [(SourcePhoto, PItem, PhotoInfo)] = []
        for i in 0..<count {
            let img = UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: fmt).image { ctx in
                let c = ctx.cgContext
                let colors = [
                    UIColor(hue: CGFloat(i % 6) / 6.0, saturation: 0.35, brightness: 0.85, alpha: 1).cgColor,
                    UIColor(hue: CGFloat((i + 2) % 6) / 6.0, saturation: 0.55, brightness: 0.25, alpha: 1).cgColor,
                ] as CFArray
                if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                    c.drawLinearGradient(g, start: .zero, end: CGPoint(x: w, y: h), options: [])
                }
                UIColor.white.withAlphaComponent(0.7).setFill()
                for b in 0..<12 {
                    c.fill(CGRect(x: 200 + b * 300, y: 1800 + (b % 3) * 200, width: 140, height: 120))
                }
            }
            let cg = try XCTUnwrap(img.cgImage)
            var facts = PhotoFacts()
            facts.make = "Canon"
            facts.model = "Canon EOS R6"
            facts.lens = "RF24-70mm F2.8 L IS USM"
            facts.f = 2.8
            facts.s = 1.0 / 500.0
            facts.iso = 200
            facts.focal = 50
            var info = PhotoInfo(facts: facts)
            info.date = Date(timeIntervalSince1970: 1_764_000_000)
            info.frame = i + 1
            let it = PItem(id: "synth-\(i)", w: w, h: h)
            out.append((SourcePhoto(image: cg, facts: facts), it, info))
        }
        return out
    }

    func testWatermarkAndFrameRenderingPerformance() throws {
        let count = Int(ProcessInfo.processInfo.environment["PF_WM_COUNT"] ?? "12") ?? 12
        let photos = try makeTestPhotos(count: count)
        let sig = SignatureSettings(text: "Studio Photography", style: .serif, white: true)

        // 1. Original-res renderFull with signature + auto look + auto placement + effects (shadow + stroke + plate)
        var autoFxStyle = FrameStyle()
        autoFxStyle.template = .signature
        autoFxStyle.sign = true
        autoFxStyle.signPlace = .auto
        autoFxStyle.markLook = .auto
        autoFxStyle.markUse = .cover
        var fx = MarkEffects()
        fx.shadow = MarkEffects.Shadow()
        fx.stroke = MarkEffects.Stroke()
        fx.plate = MarkEffects.Plate()
        autoFxStyle.markEffects = fx

        let rss0 = Self.rssMB()
        let tAuto = CFAbsoluteTimeGetCurrent()
        var lastAutoSize = CGSize.zero
        for (src, it, info) in photos {
            autoreleasepool {
                let out = Output.renderFull(src, item: it, style: autoFxStyle, info: info, aspect: .original, signature: sig, limit: .publish)
                lastAutoSize = out.size
            }
        }
        let autoFullMs = (CFAbsoluteTimeGetCurrent() - tAuto) * 1000.0
        let rssAuto = Self.rssMB()
        XCTAssertGreaterThan(lastAutoSize.width, 2000)

        // 2. Original-res renderFull with frosted glass watermark (MarkLook.glass)
        var glassStyle = FrameStyle()
        glassStyle.template = .signature
        glassStyle.sign = true
        glassStyle.signPlace = .bottomCenter
        glassStyle.markLook = .glass
        glassStyle.markUse = .cover

        let tGlass = CFAbsoluteTimeGetCurrent()
        for (src, it, info) in photos {
            autoreleasepool {
                let out = Output.renderFull(src, item: it, style: glassStyle, info: info, aspect: .original, signature: sig, limit: .publish)
                XCTAssertGreaterThan(out.size.width, 2000)
            }
        }
        let glassFullMs = (CFAbsoluteTimeGetCurrent() - tGlass) * 1000.0

        // 3. Original-res renderFull with brushed metal watermark (MarkLook.metal)
        var metalStyle = FrameStyle()
        metalStyle.template = .signature
        metalStyle.sign = true
        metalStyle.signPlace = .bottomCenter
        metalStyle.markLook = .metal
        metalStyle.markUse = .cover

        let tMetal = CFAbsoluteTimeGetCurrent()
        for (src, it, info) in photos {
            autoreleasepool {
                let out = Output.renderFull(src, item: it, style: metalStyle, info: info, aspect: .original, signature: sig, limit: .publish)
                XCTAssertGreaterThan(out.size.width, 2000)
            }
        }
        let metalFullMs = (CFAbsoluteTimeGetCurrent() - tMetal) * 1000.0

        // 4. Original-res renderFull with white frame + EXIF bar + auto watermark
        var barStyle = FrameStyle()
        barStyle.template = .bar
        barStyle.sign = true
        barStyle.signPlace = .bottomRight
        barStyle.markLook = .auto
        barStyle.markUse = .quiet

        let tBar = CFAbsoluteTimeGetCurrent()
        for (src, it, info) in photos {
            autoreleasepool {
                let out = Output.renderFull(src, item: it, style: barStyle, info: info, aspect: .original, signature: sig, limit: .publish)
                XCTAssertGreaterThan(out.size.width, 2000)
            }
        }
        let barFullMs = (CFAbsoluteTimeGetCurrent() - tBar) * 1000.0

        // 5. Original-res renderFull with frosted glass frame (blur background) + watermark
        var blurFrameStyle = FrameStyle()
        blurFrameStyle.template = .glass
        blurFrameStyle.sign = true
        blurFrameStyle.signPlace = .frame
        blurFrameStyle.markLook = .auto

        let tBlurFrame = CFAbsoluteTimeGetCurrent()
        for (src, it, info) in photos {
            autoreleasepool {
                let out = Output.renderFull(src, item: it, style: blurFrameStyle, info: info, aspect: .r3x4, signature: sig, limit: .publish)
                XCTAssertGreaterThan(out.size.width, 2000)
            }
        }
        let blurFrameMs = (CFAbsoluteTimeGetCurrent() - tBlurFrame) * 1000.0

        // 6. Interactive live preview: 30 renders at 1200px (slider drag responsiveness)
        let previewPhoto = photos[0]
        let previewCanvas = CanvasSpec.original(long: 1200)
        let tPreview = CFAbsoluteTimeGetCurrent()
        for i in 0..<30 {
            autoreleasepool {
                var s = autoFxStyle
                s.signOpacity = 0.5 + Double(i % 10) * 0.05
                let out = FrameRenderer.render(photo: previewPhoto.0.image, style: s, info: previewPhoto.2, canvas: previewCanvas, signature: sig)
                XCTAssertGreaterThan(out.size.width, 600)
            }
        }
        let preview30Ms = (CFAbsoluteTimeGetCurrent() - tPreview) * 1000.0

        print(String(format: "PF_WM_PERF batch_%d_auto_fx_ms=%.1f", count, autoFullMs))
        print(String(format: "PF_WM_PERF batch_%d_glass_ms=%.1f", count, glassFullMs))
        print(String(format: "PF_WM_PERF batch_%d_metal_ms=%.1f", count, metalFullMs))
        print(String(format: "PF_WM_PERF batch_%d_bar_auto_ms=%.1f", count, barFullMs))
        print(String(format: "PF_WM_PERF batch_%d_blur_frame_ms=%.1f", count, blurFrameMs))
        print(String(format: "PF_WM_PERF preview_30_auto_fx_ms=%.1f", preview30Ms))
        print(String(format: "PF_WM_PERF rss_delta_mb=%.1f", max(0, rssAuto - rss0)))
    }

    func testWatermarkOptimizationFidelity() throws {
        // 1. cropContext vs c.makeImage().cropping(to:) bit-for-bit equality (both CGBitmapContext fast path & UIGraphicsImageRenderer fallback)
        let cropRect = CGRect(x: 37, y: 53, width: 120, height: 80)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let bInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let bmpCtx = try XCTUnwrap(CGContext(data: nil, width: 300, height: 220, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: bInfo))
        bmpCtx.translateBy(x: 0, y: 220)
        bmpCtx.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(bmpCtx)
        UIColor.blue.setFill(); bmpCtx.fill(CGRect(x: 0, y: 0, width: 300, height: 220))
        UIColor.red.setFill(); bmpCtx.fill(CGRect(x: 50, y: 60, width: 80, height: 40))
        UIColor.green.setFill(); bmpCtx.fill(CGRect(x: 100, y: 90, width: 70, height: 60))
        UIGraphicsPopContext()
        let directCropBmp = try XCTUnwrap(MarkPainter.cropContext(bmpCtx, topDownCrop: cropRect))
        let fullCropBmp = try XCTUnwrap(bmpCtx.makeImage()?.cropping(to: cropRect))
        XCTAssertEqual(try XCTUnwrap(MarkPixels.rgba(directCropBmp)), try XCTUnwrap(MarkPixels.rgba(fullCropBmp)),
                       "CGBitmapContext direct cropContext must match c.makeImage().cropping bit-for-bit")

        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        var directCrop: CGImage?
        var fullCrop: CGImage?
        _ = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 220), format: fmt).image { ctx in
            let c = ctx.cgContext
            UIColor.blue.setFill(); c.fill(CGRect(x: 0, y: 0, width: 300, height: 220))
            UIColor.red.setFill(); c.fill(CGRect(x: 50, y: 60, width: 80, height: 40))
            UIColor.green.setFill(); c.fill(CGRect(x: 100, y: 90, width: 70, height: 60))
            directCrop = MarkPainter.cropContext(c, topDownCrop: cropRect)
            fullCrop = c.makeImage()?.cropping(to: cropRect)
        }
        let pxDirect = try XCTUnwrap(directCrop.flatMap { MarkPixels.rgba($0) })
        let pxFull = try XCTUnwrap(fullCrop.flatMap { MarkPixels.rgba($0) })
        XCTAssertEqual(pxDirect, pxFull, "UIGraphicsImageRenderer fallback cropContext must match bit-for-bit")

        // 2. lum LUT accuracy vs exact pow(y, 1/2.4)
        for r in stride(from: 0, through: 255, by: 17) {
            for g in stride(from: 0, through: 255, by: 51) {
                for b in stride(from: 0, through: 255, by: 85) {
                    func lin(_ v: Int) -> Double {
                        let d = Double(v) / 255.0
                        return d <= 0.04045 ? d / 12.92 : pow((d + 0.055) / 1.055, 2.4)
                    }
                    let y = 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
                    let exact = y <= 0.0031308 ? 12.92 * y : 1.055 * pow(y, 1.0 / 2.4) - 0.055
                    let fast = MarkPainter.lum(UInt8(r), UInt8(g), UInt8(b))
                    XCTAssertEqual(fast, exact, accuracy: 0.0005)
                }
            }
        }

        // 3. O(w*h) grow matches reference O(w*h*r) dilation bit-for-bit
        let w = 43, h = 29, r = 3
        var mask = [Bool](repeating: false, count: w * h)
        for p in [0, 5, w - 1, 7 * w + 12, 15 * w + 30, (h - 1) * w + (w - 1)] { mask[p] = true }
        var refA = mask
        for y in 0..<h { for x in 0..<w where mask[y * w + x] { for dx in max(0, x - r)...min(w - 1, x + r) { refA[y * w + dx] = true } } }
        var refB = refA
        for y in 0..<h { for x in 0..<w where refA[y * w + x] { for dy in max(0, y - r)...min(h - 1, y + r) { refB[dy * w + x] = true } } }
        XCTAssertEqual(MarkPainter.grow(mask, w, h, r), refB)

        // 4. measureLayout matches renderWithReport (out, drawnRect) exactly across templates
        let sample = try makeTestPhotos(count: 1)[0]
        let sig = SignatureSettings(text: "Studio", style: .serif, white: true)
        let templates: [FrameTemplate] = [.white, .bar, .glass, .signature, .film135, .polaroid, .cinema, .mat]
        for tmpl in templates {
            var st = FrameStyle()
            st.template = tmpl
            st.sign = true
            for aspect in [PostAspect.original, .r3x4] {
                let kind = CanvasSpec(aspect, style: st).kind
                let probe: CanvasSpec = kind.tall.map { .fixed(kind, width: (640 / max($0, 1)).rounded()) } ?? .original(long: 640)
                let fast = FrameRenderer.measureLayout(photoSize: CGSize(width: sample.0.image.width, height: sample.0.image.height), style: st, info: sample.2, canvas: probe)
                let full = FrameRenderer.renderWithReport(photo: sample.0.image, style: st, info: sample.2, canvas: probe, signature: sig)
                XCTAssertEqual(fast.out.width, full.image.size.width, accuracy: 0.5, "template=\(tmpl) aspect=\(aspect)")
                XCTAssertEqual(fast.out.height, full.image.size.height, accuracy: 0.5, "template=\(tmpl) aspect=\(aspect)")
                XCTAssertEqual(fast.drawnRect.width, full.drawnRect.width, accuracy: 0.5, "template=\(tmpl) aspect=\(aspect)")
                XCTAssertEqual(fast.drawnRect.height, full.drawnRect.height, accuracy: 0.5, "template=\(tmpl) aspect=\(aspect)")
            }
        }
    }
}
