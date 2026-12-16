import ImageIO
import UIKit
import UniformTypeIdentifiers

enum MarkStore {
    /// Long edge of a stored mark.
    static let maxPixel = 1200

    private static let cache = NSCache<NSString, UIImage>()

    static var folder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PubFlow", isDirectory: true)
            .appendingPathComponent("marks", isDirectory: true)
    }

    /// Decodes any image (PNG, HEIC, JPEG…), keeps its alpha, caps the long edge at `maxPixel`,
    /// trims fully transparent margins and stores it as PNG. Returns the new file name.
    static func save(_ data: Data) -> String? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let decoded = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary),
              let rgba = redrawn(decoded) else { return nil }
        let img = trimmed(rgba) ?? rgba
        let name = UUID().uuidString + ".png"
        let url = folder.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch { return nil }
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, img, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return name
    }

    /// The stored mark, or nil when the name is unknown or the file is gone.
    static func image(named name: String) -> UIImage? {
        if let hit = cache.object(forKey: name as NSString) { return hit }
        // Only plain file names: never read outside the folder.
        guard !name.isEmpty, !name.contains("/"),
              let img = UIImage(contentsOfFile: folder.appendingPathComponent(name).path) else { return nil }
        cache.setObject(img, forKey: name as NSString)
        return img
    }

    /// For a manual opacity setting, treat the strongest ink in a translucent PNG as full coverage.
    /// Scale premultiplied RGB with alpha to retain its colors and antialiased edges.
    static func fullInkImage(named name: String) -> UIImage? {
        let key = ("full-ink/" + name) as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let original = image(named: name), let cg = original.cgImage,
              var pixels = MarkPixels.rgba(cg) else { return nil }
        var peak = 0
        for i in stride(from: 3, to: pixels.count, by: 4) {
            peak = max(peak, Int(pixels[i]))
            if peak == 255 { break }
        }
        var result = original
        if peak > 0 && peak < 255 {
            for i in pixels.indices {
                pixels[i] = UInt8(clamping: (Int(pixels[i]) * 255 + peak / 2) / peak)
            }
            if let solid = MarkPixels.image(pixels, width: cg.width, height: cg.height) {
                result = UIImage(cgImage: solid)
            }
        }
        cache.setObject(result, forKey: key)
        return result
    }

    static func remove(named name: String) {
        guard !name.isEmpty, !name.contains("/") else { return }
        cache.removeObject(forKey: name as NSString)
        cache.removeObject(forKey: ("full-ink/" + name) as NSString)
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
    }

    /// The image in 8-bit premultiplied RGBA sRGB, so trimming can read its alpha directly.
    private static func redrawn(_ image: CGImage) -> CGImage? {
        let w = image.width, h = image.height
        guard w > 0, h > 0, let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    /// Crops away rows and columns that are fully transparent. Nil when there is nothing to trim
    /// (or the image is fully transparent, which is kept as is).
    private static func trimmed(_ image: CGImage) -> CGImage? {
        guard image.bitsPerPixel == 32, let data = image.dataProvider?.data, let p = CFDataGetBytePtr(data) else { return nil }
        let w = image.width, h = image.height, row = image.bytesPerRow
        let alphaOffset: Int
        switch image.alphaInfo {
        case .premultipliedLast, .last: alphaOffset = 3
        case .premultipliedFirst, .first: alphaOffset = 0
        default: return nil
        }
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h {
            let base = y * row + alphaOffset
            for x in 0..<w where p[base + x * 4] > 0 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX >= 0 else { return nil }
        let box = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
        guard box.width < CGFloat(w) || box.height < CGFloat(h) else { return nil }
        return image.cropping(to: box)
    }
}
