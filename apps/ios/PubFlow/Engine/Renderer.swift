import ImageIO
import Photos
import UIKit

// Port of the web painter: draws a DisplayList with Core Graphics.

extension UIColor {
    convenience init(hex: String) {
        let c = rgba(hex)
        self.init(red: c.r, green: c.g, blue: c.b, alpha: c.a)
    }
}

enum SignatureStyle: String, Codable, CaseIterable, Identifiable {
    case script, sans, serif
    var id: String { rawValue }
    var label: String {
        switch self {
        case .script: return "手写"
        case .sans: return "无衬线"
        case .serif: return "衬线"
        }
    }
}

struct SignatureSettings: Codable, Hashable {
    /// The name drawn in type. Empty on a new install; a signature with nothing to draw is left out of the picture
    /// (`Signature.blank`).
    var text = ""
    var style: SignatureStyle = .script
    var white = true
    /// 我的水印: file name of an imported picture in MarkStore; nil uses the text above.
    /// Missing in older saves.
    var image: String?
    /// 水印套件 (MarkKits) used as the signature; it wins over the picture and the text. Missing in older saves.
    var kit: String?

    /// Everything that changes how the signature looks, for render caches.
    var cacheKey: String {
        let k = kit.flatMap { id in MarkKits.load(id).map { "\(id)@\($0.version)" } } ?? ""
        return "\(text)|\(style.rawValue)|\(white)|\(image ?? "")|\(k)"
    }

    /// The installed kit this signature uses, if any.
    var markKit: MarkKit? { kit.flatMap(MarkKits.load) }

    /// What builds before 95 drew when no name was typed (their default, and what an empty name fell back to). A device
    /// already in use keeps drawing it (`Store.settleSignature`).
    static let earlierName = "studio"
}

enum Signature {
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()

    static let textCanvas = CGSize(width: 900, height: 260)

    /// The picture used as the signature: the kit's wordmark with its tiny line (white), or the imported picture,
    /// when one is set and loads. The picture keeps its own colors unless the style gives it a look.
    static func mark(_ s: SignatureSettings) -> UIImage? {
        if let kit = s.markKit {
            let year = Calendar.current.component(.year, from: Date())
            let req = MarkRequest(part: .lockup, tiny: MarkRequest.tiny(style: nil, kit: kit, year: year))
            if let m = MarkKits.mask(kit, req, width: 900) { return UIImage(cgImage: m.image) }
        }
        return s.image.flatMap { MarkStore.image(named: $0) }
    }

    /// Nothing to draw: no name typed, and no kit or picture that loads. The watermark is then left out of the picture,
    /// with the room it takes in a frame (as a camera brand watermark with nothing to say), never a gap or a stand-in name.
    static func blank(_ s: SignatureSettings) -> Bool {
        s.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && mark(s) == nil
    }

    /// The signature as a transparent image: the kit or the imported picture, or the text as a 900x260 image (clear when
    /// there is none, `blank`).
    static func image(_ s: SignatureSettings, tracking: Double = 0, weight: Double = 0, fullInk: Bool = false) -> UIImage {
        if fullInk, s.markKit == nil, let name = s.image, let solid = MarkStore.fullInkImage(named: name) { return solid }
        if let m = mark(s) { return m }
        // Text only: marks are cached by MarkStore under their own names, so the two never mix.
        let key = "\(s.text)|\(s.style.rawValue)|\(s.white)|\(tracking)|\(weight)"
        if let hit = cache.object(forKey: key as NSString) { return hit }
        var size = textCanvas
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let text = s.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : s.text
        var font: UIFont
        var kern: CGFloat = 0
        switch s.style {
        case .script:
            font = UIFont(name: "SnellRoundhand-Bold", size: 128) ?? .italicSystemFont(ofSize: 120)
        case .serif:
            font = UIFont(name: "Georgia", size: 108) ?? .systemFont(ofSize: 104)
        case .sans:
            font = .systemFont(ofSize: 100, weight: .semibold)
            kern = 6
        }
        var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: s.white ? UIColor.white : UIColor(red: 24 / 255, green: 22 / 255, blue: 20 / 255, alpha: 1)]
        if kern != 0 { attrs[.kern] = kern }
        var str = NSAttributedString(string: text, attributes: attrs)
        var fit = str.size()
        if fit.width > 760 {
            let scale = 760 / fit.width
            kern *= scale
            attrs[.kern] = kern
            font = font.withSize(font.pointSize * scale)
            attrs[.font] = font
            str = NSAttributedString(string: text, attributes: attrs)
            fit = str.size()
        }
        if tracking != 0, text.count > 1 {
            let baseWidth = fit.width
            let spaced = NSMutableAttributedString(attributedString: str)
            let last = (text as NSString).rangeOfComposedCharacterSequence(at: spaced.length - 1)
            spaced.addAttribute(.kern, value: kern + CGFloat(tracking) * font.pointSize,
                                range: NSRange(location: 0, length: last.location))
            str = spaced
            fit = str.size()
            size.width = max(1, ceil(size.width + fit.width - baseWidth))
        }
        let textImage = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            str.draw(at: CGPoint(x: (size.width - fit.width) / 2, y: (size.height - fit.height) / 2))
        }
        let img = MarkPixels.adjustStroke(textImage, radius: MarkPixels.strokeRadius(weight, cap: font.capHeight))
        if let cg = img.cgImage { cache.setObject(img, forKey: key as NSString, cost: cg.bytesPerRow * cg.height) }
        return img
    }

    static func inked(_ src: UIImage, _ ink: Ink) -> UIImage {
        if let cg = src.cgImage {
            return MarkRenderCache.cachedInked(for: cg, ink: ink) {
                let format = UIGraphicsImageRendererFormat()
                format.scale = src.scale
                format.opaque = false
                return UIGraphicsImageRenderer(size: src.size, format: format).image { ctx in
                    src.draw(at: .zero)
                    ctx.cgContext.setBlendMode(.sourceIn)
                    (ink == .dark ? UIColor(red: 34 / 255, green: 31 / 255, blue: 28 / 255, alpha: 1) : UIColor(red: 250 / 255, green: 248 / 255, blue: 244 / 255, alpha: 1)).setFill()
                    ctx.cgContext.fill(CGRect(origin: .zero, size: src.size))
                }
            }
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = src.scale
        format.opaque = false
        return UIGraphicsImageRenderer(size: src.size, format: format).image { ctx in
            src.draw(at: .zero)
            ctx.cgContext.setBlendMode(.sourceIn)
            (ink == .dark ? UIColor(red: 34 / 255, green: 31 / 255, blue: 28 / 255, alpha: 1) : UIColor(red: 250 / 255, green: 248 / 255, blue: 244 / 255, alpha: 1)).setFill()
            ctx.cgContext.fill(CGRect(origin: .zero, size: src.size))
        }
    }
}

enum Renderer {
    private static func rotated(_ image: CGImage, _ rot: Int) -> CGImage {
        guard rot != 0 else { return image }
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let size = rot % 2 == 1 ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let out = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let c = ctx.cgContext
            c.translateBy(x: size.width / 2, y: size.height / 2)
            c.rotate(by: CGFloat(rot) * .pi / 2)
            UIImage(cgImage: image).draw(in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h))
        }
        return out.cgImage ?? image
    }

    private static func font(_ role: FontRole, _ size: CGFloat) -> UIFont {
        switch role {
        case .ui: return .systemFont(ofSize: size, weight: .regular)
        case .uibold: return .systemFont(ofSize: size, weight: .semibold)
        case .edge: return UIFont(name: "DINCondensed-Bold", size: size) ?? UIFont(name: "AvenirNextCondensed-DemiBold", size: size) ?? .systemFont(ofSize: size, weight: .semibold)
        case .hand: return UIFont(name: "BradleyHandITCTT-Bold", size: size) ?? UIFont(name: "Noteworthy-Light", size: size) ?? .italicSystemFont(ofSize: size)
        }
    }

    /// Renders the list at `list.size * scale` pixels. `recolor` false keeps the signature's own colors (a picture mark).
    static func render(_ list: DisplayList, photo: CGImage, scale: CGFloat, signature: UIImage?, recolor: Bool = true) -> UIImage {
        let size = CGSize(width: (list.size.width * scale).rounded(), height: (list.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let source = rotated(photo, list.rot)
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let c = ctx.cgContext
            c.scaleBy(x: scale, y: scale)
            c.interpolationQuality = .high
            UIColor(hex: list.bg).setFill()
            c.fill(CGRect(origin: .zero, size: list.size))
            for op in list.ops {
                switch op {
                case let .rect(r, fill):
                    UIColor(hex: fill).setFill()
                    c.fill(r)
                case let .rrect(r, radius, fill):
                    UIColor(hex: fill).setFill()
                    UIBezierPath(roundedRect: r, cornerRadius: radius).fill()
                case let .photo(crop, dst, clip, radius):
                    drawPhoto(c, source, crop: crop, dst: dst, clip: clip, radius: radius, list: list)
                case let .text(t, at, size, role, fill, align, rotate, letter):
                    guard !t.isEmpty else { continue }
                    var attrs: [NSAttributedString.Key: Any] = [.font: font(role, size), .foregroundColor: UIColor(hex: fill)]
                    if letter > 0 { attrs[.kern] = letter }
                    let str = NSAttributedString(string: t, attributes: attrs)
                    let sz = str.size()
                    c.saveGState()
                    c.translateBy(x: at.x, y: at.y)
                    if rotate != 0 { c.rotate(by: rotate * .pi / 180) }
                    let dx: CGFloat = align == .left ? 0 : (align == .right ? -sz.width : -sz.width / 2)
                    str.draw(at: CGPoint(x: dx, y: -sz.height / 2))
                    c.restoreGState()
                case let .signature(r, alpha, ink):
                    guard let signature else { continue }
                    let img = recolor ? ink.map { Signature.inked(signature, $0) } ?? signature : signature
                    img.draw(in: r, blendMode: .normal, alpha: alpha)
                }
            }
        }
    }

    private static func drawPhoto(_ c: CGContext, _ image: CGImage, crop: CGRect, dst: CGRect, clip: CGRect?, radius: CGFloat, list: DisplayList) {
        let px = crop.integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let cropped = image.cropping(to: px) else { return }
        let img = UIImage(cgImage: cropped)
        c.saveGState()
        if let clip {
            UIBezierPath(rect: clip).addClip()
        } else if radius > 0 {
            UIBezierPath(roundedRect: dst, cornerRadius: radius).addClip()
        } else {
            UIBezierPath(rect: dst).addClip()
        }
        if list.straighten != 0 {
            let a = CGFloat(list.straighten) * .pi / 180
            let k = abs(cos(a)) + abs(sin(a)) * max(dst.width / dst.height, dst.height / dst.width)
            c.translateBy(x: dst.midX, y: dst.midY)
            c.rotate(by: a)
            c.scaleBy(x: k, y: k)
            img.draw(in: CGRect(x: -dst.width / 2, y: -dst.height / 2, width: dst.width, height: dst.height))
        } else {
            img.draw(in: dst)
        }
        c.restoreGState()
        if list.light != 0 || list.temp != 0 || list.tint != 0 {
            c.saveGState()
            UIBezierPath(rect: dst).addClip()
            if list.light != 0 {
                let v = CGFloat(min(1, abs(list.light) / 100))
                if list.light > 0 {
                    c.setBlendMode(.screen)
                    UIColor(white: 1, alpha: v * 0.45).setFill()
                } else {
                    c.setBlendMode(.multiply)
                    UIColor(white: 1 - v * 0.5, alpha: 1).setFill()
                }
                c.fill(dst)
            }
            c.setBlendMode(.softLight)
            if list.temp != 0 {
                let a = CGFloat(abs(list.temp) / 110)
                (list.temp > 0 ? UIColor(red: 1, green: 150 / 255, blue: 60 / 255, alpha: a) : UIColor(red: 60 / 255, green: 130 / 255, blue: 1, alpha: a)).setFill()
                c.fill(dst)
            }
            if list.tint != 0 {
                let a = CGFloat(abs(list.tint) / 130)
                (list.tint > 0 ? UIColor(red: 220 / 255, green: 60 / 255, blue: 200 / 255, alpha: a) : UIColor(red: 60 / 255, green: 200 / 255, blue: 90 / 255, alpha: a)).setFill()
                c.fill(dst)
            }
            c.restoreGState()
        }
    }

    /// One call for "render this photo with this recipe at this long edge".
    static func render(_ src: SourcePhoto, recipe: Recipe, outLong: CGFloat, signature: SignatureSettings) -> UIImage {
        let sig = Signature.image(signature)
        let list = layout(srcW: CGFloat(src.image.width), srcH: CGFloat(src.image.height), recipe: recipe,
                          outLong: 1000, facts: src.facts, wmAspect: sig.size.width / sig.size.height)
        let scale = outLong / max(list.size.width, list.size.height)
        return render(list, photo: src.image, scale: scale, signature: Signature.blank(signature) ? nil : sig,
                      recolor: Signature.mark(signature) == nil)
    }
}

struct SourcePhoto {
    let image: CGImage
    let facts: PhotoFacts
}

enum PhotoSource {
    /// Original image data from Photos, decoded upright at up to `maxPixel` on the long edge, plus EXIF facts.
    static func load(_ asset: PHAsset, maxPixel: Int = 3072) async -> SourcePhoto? {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.version = .current
        let data: Data? = await withCheckedContinuation { cont in
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                cont.resume(returning: data)
            }
        }
        guard let data, let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        var f = PhotoFacts()
        f.make = (tiff[kCGImagePropertyTIFFMake] as? String)?.trimmingCharacters(in: .whitespaces)
        f.model = (tiff[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespaces)
        f.lens = exif[kCGImagePropertyExifLensModel] as? String
        f.f = (exif[kCGImagePropertyExifFNumber] as? NSNumber)?.doubleValue
        f.s = (exif[kCGImagePropertyExifExposureTime] as? NSNumber)?.doubleValue
        f.iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first?.doubleValue
        f.focal = (exif[kCGImagePropertyExifFocalLength] as? NSNumber)?.doubleValue
        return SourcePhoto(image: cg, facts: f)
    }

    /// A smaller copy for interactive previews.
    static func downscaled(_ src: SourcePhoto, maxPixel: CGFloat) -> SourcePhoto {
        let w = CGFloat(src.image.width), h = CGFloat(src.image.height)
        let s = min(1, maxPixel / max(w, h))
        guard s < 1 else { return src }
        let size = CGSize(width: (w * s).rounded(), height: (h * s).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let img = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIImage(cgImage: src.image).draw(in: CGRect(origin: .zero, size: size))
        }
        return SourcePhoto(image: img.cgImage ?? src.image, facts: src.facts)
    }
}

enum PhotoSaver {
    /// Saves images to Photos in order; returns how many were saved.
    static func save(_ images: [UIImage]) async -> Int {
        var saved = 0
        for img in images {
            guard let data = img.jpegData(compressionQuality: 0.92) else { continue }
            let ok: Bool = await withCheckedContinuation { cont in
                PHPhotoLibrary.shared().performChanges({
                    let req = PHAssetCreationRequest.forAsset()
                    req.addResource(with: .photo, data: data, options: nil)
                }, completionHandler: { success, _ in cont.resume(returning: success) })
            }
            if ok { saved += 1 }
        }
        return saved
    }
}
