import CoreImage
import CoreText
import ImageIO
import UIKit

struct MarkKit: Codable, Equatable {
    /// Ink box of a wordmark picture, in the kit's units (cap height = `type.cap`, cap line at y = 0).
    struct Box: Codable, Equatable {
        var x0: Double
        var y0: Double
        var x1: Double
        var y1: Double
    }

    /// Type metrics, the names of the batch tool's geometry.json.
    struct Spec: Codable, Equatable {
        var letters_w: Double
        var cap: Double
        var tiny_cap: Double
        var tiny_gap: Double
        var ext_gap: Double
        var ext_rule: Double
        var ext_track: Double
        var small_below_px: Double
    }

    var id: String
    var name: String
    /// White pictures with alpha: the wordmark with its leaf, its small-size variant, the leaf alone.
    var wordmark: String
    var wordmarkSmall: String?
    var leaf: String?
    /// A variable font for the tiny line and the credit; `fontWidth` sets its width axis (Archivo: 112).
    var font: String?
    var fontWidth: Double?
    /// The tiny line under the letters; "{year}" becomes the year the photo was taken.
    var tiny: String
    /// "wordmark" and "wordmark-small".
    var geometry: [String: Box]
    var type: Spec
    /// Changes whenever the Mac exports the kit again, so cached renders refresh.
    var version: String
}

/// Which part of a kit a style draws.
enum MarkPart: String, Codable, CaseIterable {
    /// The wordmark with the tiny line under it.
    case lockup
    /// The wordmark alone (the leaf on its E).
    case wordmark
    /// The leaf alone.
    case leaf
}

/// A built mark: white, its alpha the coverage. `centerX` is where the letters' centre sits, so centred
/// placements centre the word rather than the word plus its leaf.
struct MarkMask {
    let image: CGImage
    let centerX: CGFloat
}

/// What to build: the part, the tiny line (nil: none) and a co-produced credit.
struct MarkRequest: Hashable {
    var part: MarkPart
    var tiny: String?
    var captionHeight: Double?
    var wordTracking: Double?
    var captionTracking: Double?
    var wordWeight: Double?
    var captionWeight: Double?
    var with: String?
    var role: String?

    static func defaultCaption(_ kit: MarkKit, use: MarkUse) -> String {
        use == .quiet && kit.tiny == "PHOTOGRAPHY · {year}" ? "PHOTOGRAPHY" : kit.tiny
    }

    /// The tiny line as the style asks for it: nil takes the kit's own, "" means none; "{year}" filled in.
    static func tiny(style: String?, kit: MarkKit, year: Int, use: MarkUse = .quiet) -> String? {
        let t = (style ?? defaultCaption(kit, use: use)).trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? nil : t.replacingOccurrences(of: "{year}", with: String(year))
    }
}

enum MarkKits {
    static var folder: URL { MarkStore.folder.appendingPathComponent("kits", isDirectory: true) }

    private static let lock = NSLock()
    private static var kits: [String: (stamp: Date, kit: MarkKit)] = [:]
    private static let pictures = NSCache<NSString, KitPicture>()
    /// Cut only in fully transparent columns so a letter keeps its contours and attached artwork.
    private final class WordStrips {
        let strips: [(image: CGImage, x: CGFloat)]
        init(_ image: CGImage) {
            let width = min(image.width, 1024)
            let height = max(1, image.height * width / image.width)
            var cuts = [0]
            if let pixels = MarkPixels.rgba(image, size: CGSize(width: width, height: height)) {
                var lastInk = -1
                for x in 0..<width where (0..<height).contains(where: { pixels[($0 * width + x) * 4 + 3] > 0 }) {
                    if lastInk >= 0, x > lastInk + 2 {
                        cuts.append((x + lastInk + 1) * image.width / (2 * width))
                    }
                    lastInk = x
                }
            }
            cuts.append(image.width)
            strips = zip(cuts, cuts.dropFirst()).compactMap { start, end in
                let rect = CGRect(x: start, y: 0, width: end - start, height: image.height)
                return image.cropping(to: rect).map { ($0, CGFloat(start)) }
            }
        }
    }
    private static let strips = NSCache<NSString, WordStrips>()
    private static func wordStrips(_ kit: MarkKit, file: String, image: CGImage) -> WordStrips {
        let key = "\(kit.id)|\(kit.version)|\(file)" as NSString
        if let hit = strips.object(forKey: key) { return hit }
        let cut = WordStrips(image)
        strips.setObject(cut, forKey: key)
        return cut
    }

    static func supportsWordTracking(_ kit: MarkKit) -> Bool {
        guard let image = picture(kit, kit.wordmark) else { return false }
        let count = wordStrips(kit, file: kit.wordmark, image: image).strips.count
        guard count > 1 else { return false }
        if let file = kit.wordmarkSmall, kit.geometry["wordmark-small"] != nil, let small = picture(kit, file) {
            return wordStrips(kit, file: file, image: small).strips.count == count
        }
        return true
    }

    private static let built: NSCache<NSString, MarkMaskBox> = {
        let cache = NSCache<NSString, MarkMaskBox>()
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()
    private static var fonts: [String: CTFontDescriptor] = [:]

    /// The installed kit, or nil (unknown id, or kit.json unreadable). Re-read when kit.json changes.
    static func load(_ id: String) -> MarkKit? {
        guard valid(id) else { return nil }
        let file = folder.appendingPathComponent(id).appendingPathComponent("kit.json")
        guard let stamp = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if let hit = kits[id], hit.stamp == stamp { return hit.kit }
        guard let data = try? Data(contentsOf: file), let kit = try? JSONDecoder().decode(MarkKit.self, from: data),
              kit.id == id else { return nil }
        kits[id] = (stamp, kit)
        return kit
    }

    static func installed() -> [MarkKit] {
        let ids = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return ids.filter { !$0.hasPrefix(".") }.sorted().compactMap(load)
    }

    /// Copies a kit folder (kit.json and the files it names) into place, replacing an older copy of the same kit.
    @discardableResult
    static func install(from dir: URL) throws -> MarkKit {
        let data = try Data(contentsOf: dir.appendingPathComponent("kit.json"))
        let kit = try JSONDecoder().decode(MarkKit.self, from: data)
        guard valid(kit.id) else { throw KitError.badId }
        guard kit.geometry["wordmark"] != nil else { throw KitError.missing("geometry.wordmark") }
        let files = [kit.wordmark, kit.wordmarkSmall, kit.leaf, kit.font].compactMap { $0 }
        let fm = FileManager.default
        for f in files where !valid(f) || !fm.fileExists(atPath: dir.appendingPathComponent(f).path) {
            throw KitError.missing(f)
        }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let tmp = folder.appendingPathComponent(".\(kit.id)-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        do {
            for f in files { try fm.copyItem(at: dir.appendingPathComponent(f), to: tmp.appendingPathComponent(f)) }
            try data.write(to: tmp.appendingPathComponent("kit.json"))
            let target = folder.appendingPathComponent(kit.id, isDirectory: true)
            if fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: target)
            }
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
        lock.lock()
        kits[kit.id] = nil
        fonts[kit.id] = nil
        lock.unlock()
        pictures.removeAllObjects()
        built.removeAllObjects()
        strips.removeAllObjects()
        return kit
    }

    static func remove(_ id: String) {
        guard valid(id) else { return }
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(id))
        lock.lock()
        kits[id] = nil
        fonts[id] = nil
        lock.unlock()
        built.removeAllObjects()
        strips.removeAllObjects()
    }

    enum KitError: LocalizedError {
        case badId
        case missing(String)
        var errorDescription: String? {
            switch self {
            case .badId: return "水印套件名称无效"
            case .missing(let f): return "水印套件缺少文件：\(f)"
            }
        }
    }

    /// Only plain names: never read or write outside the folder.
    private static func valid(_ name: String) -> Bool {
        !name.isEmpty && !name.contains("/") && !name.hasPrefix(".") && name != ".."
    }

    // MARK: building

    /// Width ÷ height of what `request` builds (for layout), measured at a mid size.
    static func aspect(_ kit: MarkKit, _ request: MarkRequest) -> CGFloat {
        guard let m = mask(kit, request, width: 1200) else { return 900 / 260 }
        return CGFloat(m.image.width) / CGFloat(max(m.image.height, 1))
    }

    /// The mark `width` pixels wide (the leaf: `width` wide as well).
    static func mask(_ kit: MarkKit, _ request: MarkRequest, width: CGFloat) -> MarkMask? {
        let w = max(4, width.rounded())
        let key = "\(kit.id)|\(kit.version)|\(request.part.rawValue)|\(Int(w))|\(request.tiny ?? "")|\(request.captionHeight ?? kit.type.tiny_cap)|\(request.wordTracking ?? 0)|\(request.captionTracking ?? 0)|\(request.wordWeight ?? 0)|\(request.captionWeight ?? 0)|\(request.with ?? "")|\(request.role ?? "")"
        if let hit = built.object(forKey: key as NSString) { return hit.mask }
        let m: MarkMask?
        switch request.part {
        case .leaf:
            m = kit.leaf.flatMap { picture(kit, $0) }.flatMap { leaf in
                let h = max(1, (w * CGFloat(leaf.height) / CGFloat(leaf.width)).rounded())
                return scaled(leaf, CGSize(width: w, height: h)).map { MarkMask(image: $0, centerX: w / 2) }
            }
        case .lockup:
            m = lockup(kit, width: w, tiny: request.tiny, captionHeight: request.captionHeight, wordTracking: request.wordTracking ?? 0,
                       captionTracking: request.captionTracking ?? 0, wordWeight: request.wordWeight ?? 0, captionWeight: request.captionWeight ?? 0, name: request.with, role: request.role)
        case .wordmark:
            m = lockup(kit, width: w, tiny: nil, wordTracking: request.wordTracking ?? 0, wordWeight: request.wordWeight ?? 0, name: request.with, role: request.role)
        }
        if let m {
            built.setObject(MarkMaskBox(m), forKey: key as NSString, cost: m.image.bytesPerRow * m.image.height)
        }
        return m
    }

    private static func lockup(_ kit: MarkKit, width: CGFloat, tiny: String?, captionHeight: Double? = nil,
                               wordTracking: Double = 0, captionTracking: Double = 0, wordWeight: Double = 0, captionWeight: Double = 0, name: String?, role: String?) -> MarkMask? {
        let small = kit.wordmarkSmall != nil && kit.geometry["wordmark-small"] != nil && Double(width) < kit.type.small_below_px
        guard let g = kit.geometry[small ? "wordmark-small" : "wordmark"],
              let src = picture(kit, small ? kit.wordmarkSmall! : kit.wordmark) else { return nil }
        let ty = kit.type
        let s = width / CGFloat(g.x1 - g.x0)
        let mh = max(1, (width * CGFloat(src.height) / CGFloat(src.width)).rounded())
        let cap = CGFloat(ty.cap) * s
        let radius = MarkPixels.strokeRadius(wordWeight, cap: cap)
        let pad = ceil(max(0, radius))
        let left = CGFloat(0 - g.x0) * s
        let file = small ? kit.wordmarkSmall! : kit.wordmark
        let pieces = wordTracking != 0 && supportsWordTracking(kit) ? wordStrips(kit, file: file, image: src) : nil
        let spacing = cap * CGFloat(min(max(wordTracking, -0.12), 0.65))
        let extraWidth = CGFloat(max(0, (pieces?.strips.count ?? 1) - 1)) * spacing
        let baseLetters = CGFloat(ty.letters_w) * s
        let letters = baseLetters + extraWidth
        let yCap = CGFloat(0 - g.y0) * s
        let base = CGFloat(ty.cap - g.y0) * s
        var bottom = base
        var tinyImg: CGImage?
        if let tiny, !tiny.isEmpty {
            let height = captionHeight ?? ty.tiny_cap
            let base: CGFloat = small ? 700 : 600
            let adjustment = CGFloat(max(-1, min(1, captionWeight)))
            let weight = base + adjustment * (adjustment < 0 ? base - 250 : 900 - base)
            tinyImg = text(kit, tiny, cap: CGFloat(height) * cap, weight: weight, width: tiny.uppercased() == "PHOTOGRAPHY" ? letters : baseLetters, extraTracking: CGFloat(min(max(captionTracking, -0.6), 1.2)))
            bottom = CGFloat(ty.cap * (1 + ty.tiny_gap + height) - g.y0) * s
        }
        let captionX = left + (letters - CGFloat(tinyImg?.width ?? 0)) / 2
        // Keep the wordmark on the same pixel grid when the caption changes by a fraction of a pixel.
        let inset = max(pad, tinyImg == nil ? 0 : ceil(-captionX))
        let contentWidth = max(width + extraWidth + pad, tinyImg.map { captionX + CGFloat($0.width) } ?? 0)
        var size = CGSize(width: (inset + contentWidth).rounded(.up), height: pad + max(mh + pad, (bottom).rounded(.up) + 2))
        var nameImg: CGImage?, roleImg: CGImage?
        var xr: CGFloat = 0, xn: CGFloat = 0, rule: CGFloat = 0
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty {
            nameImg = text(kit, name.uppercased(), cap: cap, weight: 300, tracking: CGFloat(ty.ext_track))
            if let role, !role.trimmingCharacters(in: .whitespaces).isEmpty {
                roleImg = text(kit, role.uppercased(), cap: CGFloat(ty.tiny_cap) * cap, weight: 600, tracking: 0.30)
                if let r = roleImg, let n = nameImg, r.width < n.width {
                    roleImg = text(kit, role.uppercased(), cap: CGFloat(ty.tiny_cap) * cap, weight: 600, width: CGFloat(n.width))
                }
            }
            rule = max(1, (CGFloat(ty.ext_rule) * cap).rounded())
            xr = size.width + 0.30 * cap
            xn = xr + rule + CGFloat(ty.ext_gap) * cap
            size.width = (xn + CGFloat(max(nameImg?.width ?? 0, roleImg?.width ?? 0))).rounded(.up) + 2
        }
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = false
        func drawWord(at x: CGFloat) {
            if let pieces {
                let scale = width / CGFloat(src.width)
                for (i, strip) in pieces.strips.enumerated() {
                    let left = x + strip.x * scale + CGFloat(i) * spacing
                    UIImage(cgImage: strip.image).draw(in: CGRect(x: left, y: 0, width: CGFloat(strip.image.width) * scale, height: mh))
                }
            } else {
                UIImage(cgImage: src).draw(in: CGRect(x: x, y: 0, width: width, height: mh))
            }
        }
        let out = UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            let c = ctx.cgContext
            c.interpolationQuality = .high
            c.translateBy(x: 0, y: pad)
            if radius == 0 {
                drawWord(at: inset)
            } else {
                let layerSize = CGSize(width: ceil(width + extraWidth) + 2 * pad, height: mh + 2 * pad)
                let layer = UIGraphicsImageRenderer(size: layerSize, format: fmt).image { ctx in
                    ctx.cgContext.translateBy(x: 0, y: pad)
                    ctx.cgContext.interpolationQuality = .high
                    drawWord(at: pad)
                }
                MarkPixels.adjustStroke(layer, radius: radius).draw(at: CGPoint(x: inset - pad, y: -pad))
            }
            if let t = tinyImg {
                UIImage(cgImage: t).draw(at: CGPoint(x: inset + captionX, y: bottom - CGFloat(t.height)))
            }
            if let n = nameImg {
                UIColor.white.setFill()
                c.fill(CGRect(x: xr, y: yCap, width: rule, height: bottom - yCap))
                UIImage(cgImage: n).draw(at: CGPoint(x: xn, y: base - CGFloat(n.height)))
                if let r = roleImg {
                    let y = tinyImg != nil ? bottom - CGFloat(r.height) : base + 0.4 * cap
                    UIImage(cgImage: r).draw(at: CGPoint(x: xn, y: y))
                }
            }
        }
        guard let cg = out.cgImage else { return nil }
        return MarkMask(image: cg, centerX: nameImg != nil ? size.width / 2 : inset + left + letters / 2)
    }

    /// One of the kit's pictures, decoded once.
    private static func picture(_ kit: MarkKit, _ file: String) -> CGImage? {
        let key = "\(kit.id)|\(kit.version)|\(file)" as NSString
        if let hit = pictures.object(forKey: key) { return hit.image }
        guard valid(file) else { return nil }
        let url = folder.appendingPathComponent(kit.id).appendingPathComponent(file)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        pictures.setObject(KitPicture(img), forKey: key)
        return img
    }

    private static func scaled(_ img: CGImage, _ size: CGSize) -> CGImage? {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = false
        return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            ctx.cgContext.interpolationQuality = .high
            UIImage(cgImage: img).draw(in: CGRect(origin: .zero, size: size))
        }.cgImage
    }

    // MARK: type

    /// The kit's typeface at `size` with its width axis and `weight`; the system's expanded face without one.
    private static func font(_ kit: MarkKit, size: CGFloat, weight: CGFloat) -> CTFont {
        lock.lock()
        var base = fonts[kit.id]
        if base == nil, let f = kit.font, valid(f),
           let list = CTFontManagerCreateFontDescriptorsFromURL(folder.appendingPathComponent(kit.id).appendingPathComponent(f) as CFURL) as? [CTFontDescriptor] {
            base = list.first
            fonts[kit.id] = base
        }
        lock.unlock()
        if var d = base {
            if let w = kit.fontWidth { d = CTFontDescriptorCreateCopyWithVariation(d, NSNumber(value: tag("wdth")) as CFNumber, CGFloat(w)) }
            d = CTFontDescriptorCreateCopyWithVariation(d, NSNumber(value: tag("wght")) as CFNumber, weight)
            return CTFontCreateWithFontDescriptor(d, size, nil)
        }
        return UIFont.systemFont(ofSize: size, weight: UIFont.Weight(rawValue: (weight - 400) / 650), width: .expanded) as CTFont
    }

    private static func tag(_ s: String) -> UInt32 {
        s.utf8.reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// Cap height ÷ font size, measured on "H" (as the batch tool does).
    private static func capRatio(_ kit: MarkKit, weight: CGFloat) -> CGFloat {
        let f = font(kit, size: 1000, weight: weight)
        var ch: [UniChar] = Array("H".utf16)
        var glyph = CGGlyph(0)
        guard CTFontGetGlyphsForCharacters(f, &ch, &glyph, 1) else { return CTFontGetCapHeight(f) / 1000 }
        var rect = CGRect.zero
        CTFontGetBoundingRectsForGlyphs(f, .horizontal, &glyph, &rect, 1)
        return rect.height > 0 ? rect.height / 1000 : CTFontGetCapHeight(f) / 1000
    }

    /// White text cropped to its ink, its capitals `cap` pixels tall. `tracking` in ems between characters, or
    /// justified to an exact ink `width`.
    static func text(_ kit: MarkKit, _ s: String, cap: CGFloat, weight: CGFloat, tracking: CGFloat = 0, width: CGFloat? = nil, extraTracking: CGFloat = 0) -> CGImage? {
        let px = cap / max(capRatio(kit, weight: weight), 0.1)
        let f = font(kit, size: px, weight: weight)
        var tr = tracking * px
        var img = draw(s, f, tracking: tr)
        let n = s.count
        if let width, n > 1, var cur = img {
            for _ in 0..<3 {
                tr += (width - CGFloat(cur.width)) / CGFloat(n - 1)
                guard let next = draw(s, f, tracking: tr) else { break }
                cur = next
            }
            img = extraTracking == 0 ? cur : draw(s, f, tracking: max(-0.08 * px, tr + extraTracking * px))
        }
        return img
    }

    private static func draw(_ s: String, _ f: CTFont, tracking: CGFloat) -> CGImage? {
        let attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): f,
            NSAttributedString.Key(kCTKernAttributeName as String): tracking,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): UIColor.white.cgColor,
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: attrs))
        var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
        let lw = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let pad = ceil(CTFontGetSize(f) * 0.5)
        let w = Int(ceil(lw + abs(tracking) * CGFloat(s.count) + pad * 2)), h = Int(ceil(ascent + descent + pad * 2))
        guard w > 0, h > 0, let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.textPosition = CGPoint(x: pad, y: pad + descent)
        CTLineDraw(line, c)
        guard let img = c.makeImage() else { return nil }
        guard let ink = MarkPixels.alphaBounds(img) else { return nil }
        return img.cropping(to: ink)
    }
}

/// Plain 8-bit RGBA access for the mark code.
enum MarkPixels {
    private static var strokeContext: CIContext { MarkRenderCache.ci }

    static func strokeRadius(_ weight: Double, cap: CGFloat) -> CGFloat {
        CGFloat(max(-1, min(1, weight))) * cap * (weight < 0 ? 0.026 : 0.05)
    }

    /// Interpolate neighbouring pixel radii so the outline changes continuously even in a small preview.
    static func adjustStroke(_ image: UIImage, radius: CGFloat) -> UIImage {
        guard radius != 0, let cg = image.cgImage else { return image }
        let input = CIImage(cgImage: cg)
        let name = radius < 0 ? "CIMorphologyMinimum" : "CIMorphologyMaximum"
        func filtered(_ r: CGFloat) -> CIImage {
            r == 0 ? input : input.applyingFilter(name, parameters: [kCIInputRadiusKey: r]).cropped(to: input.extent)
        }
        let r = abs(radius), lower = floor(r)
        var result = filtered(lower)
        if r > lower {
            result = result.applyingFilter("CIDissolveTransition", parameters: [
                kCIInputTargetImageKey: filtered(lower + 1), kCIInputTimeKey: r - lower
            ])
        }
        guard let output = strokeContext.createCGImage(result, from: input.extent) else { return image }
        return UIImage(cgImage: output)
    }

    /// The smallest rectangle (in the image's own top-down pixel grid) holding every pixel with alpha > 0.
    static func alphaBounds(_ img: CGImage) -> CGRect? {
        guard let px = rgba(img) else { return nil }
        let w = img.width, h = img.height
        var x0 = w, y0 = h, x1 = -1, y1 = -1
        for y in 0..<h {
            let row = y * w * 4
            for x in 0..<w where px[row + x * 4 + 3] > 0 {
                if x < x0 { x0 = x }
                if x > x1 { x1 = x }
                if y < y0 { y0 = y }
                if y > y1 { y1 = y }
            }
        }
        guard x1 >= x0, y1 >= y0 else { return nil }
        return CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)
    }

    /// The image redrawn as premultiplied RGBA, row 0 at the top.
    static func rgba(_ img: CGImage, size: CGSize? = nil, quality: CGInterpolationQuality = .medium) -> [UInt8]? {
        let w = Int(size?.width ?? CGFloat(img.width)), h = Int(size?.height ?? CGFloat(img.height))
        guard w > 0, h > 0, let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let ok = buf.withUnsafeMutableBytes { p -> Bool in
            guard let c = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            c.interpolationQuality = quality
            c.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? buf : nil
    }

    /// A premultiplied RGBA buffer as an image.
    static func image(_ buf: [UInt8], width w: Int, height h: Int) -> CGImage? {
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(buf) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: cs,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

extension MarkKits {
    static func pictureMarks(_ kit: MarkKit, kitsFolder: URL? = nil, marksFolder: URL? = nil) -> [SavedMark] {
        let fm = FileManager.default
        let from = (kitsFolder ?? folder).appendingPathComponent(kit.id, isDirectory: true)
        let to = marksFolder ?? MarkStore.folder
        // A file name the Space keeps as it is: letters, digits, - and _ (else a short hash of the id).
        let plain = kit.id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_") }
        let tag = plain ? kit.id : String(MarkSync.sha256(Data(kit.id.utf8)).prefix(12))
        var out: [SavedMark] = []
        for (part, file, label) in [("wordmark", kit.wordmark as String?, "字标"), ("leaf", kit.leaf, "枫叶")] {
            guard let file, valid(file) else { continue }
            let ext = (file as NSString).pathExtension.lowercased()
            let name = "kit-\(tag)-\(part).\(ext.isEmpty ? "png" : ext)"
            let target = to.appendingPathComponent(name)
            if !fm.fileExists(atPath: target.path) {
                try? fm.createDirectory(at: to, withIntermediateDirectories: true)
                try? fm.copyItem(at: from.appendingPathComponent(file), to: target)
            }
            guard fm.fileExists(atPath: target.path) else { continue }
            out.append(SavedMark(id: MarkSync.stableID("pubflow.kit-picture.\(kit.id).\(part)"), name: "\(kit.name) \(label)",
                                 mark: .image(name)))
        }
        return out
    }
}

final class KitPicture {
    let image: CGImage
    init(_ image: CGImage) { self.image = image }
}

final class MarkMaskBox {
    let mask: MarkMask
    init(_ mask: MarkMask) { self.mask = mask }
}
