import Photos
import UIKit

/// What a collection's look asks for, per photo.
struct OutputSpec: Hashable {
    var look: Look
    var sign: Bool
    var stock = ""
    var frameNo = ""
    var note = ""
    /// Canvas shape for the canvas looks: "3:4" for the photo posts, "9:16" for video frames.
    var aspect = "3:4"
}

/// Platform images: every platform gets the same 3:4 picture, so one render serves 小红书, 抖音 and 朋友圈.
enum Output {
    static func recipe(_ spec: OutputSpec, geo: Geo) -> Recipe {
        var r = Recipe(geo: geo)
        switch spec.look {
        case .none:
            r.frame = .canvas
            // Posts fill their shape; a tall video frame would crop most of a photo, so it shows it whole on black.
            let fit: FitMode = spec.aspect == "9:16" ? .contain : .cover
            r.canvas = CanvasOptions(aspect: spec.aspect, landscape: false, margin: 0, bg: "#000000", fit: fit, info: false)
        case .white:
            r.frame = .canvas
            r.canvas = CanvasOptions(aspect: spec.aspect, landscape: false, margin: 0.07, bg: "#F5F2EC", fit: .contain, info: false)
        case .black:
            r.frame = .canvas
            r.canvas = CanvasOptions(aspect: spec.aspect, landscape: false, margin: 0.07, bg: "#0B0B0B", fit: .contain, info: false)
        case .info:
            r.frame = .canvas
            r.canvas = CanvasOptions(aspect: spec.aspect, landscape: false, margin: 0.05, bg: "#F6F4EF", fit: .contain, info: true)
        case .film:
            r.frame = .film
            r.film.style = .narrow
        case .sprocket:
            r.frame = .film
            r.film.style = .sprocket
        case .paper:
            r.frame = .film
            r.film.style = .paper
        }
        if spec.look.isFilm {
            r.film.stock = spec.stock
            r.film.frame = spec.stock.isEmpty ? "" : spec.frameNo
            r.film.note = spec.note
        }
        if spec.sign {
            r.wm.on = true
            if spec.look.isFilm {
                r.wm.anchor = .photo
                r.wm.L = WMPos(x: 0.5, y: 0.9, size: 0.2, opacity: 0.85)
                r.wm.P = WMPos(x: 0.5, y: 0.93, size: 0.32, opacity: 0.85)
            } else {
                r.wm.anchor = .canvas
            }
        }
        return r
    }

    /// Renders one photo with all its edits (adjustments, flip, crop) at exactly `size`.
    static func render(_ src: SourcePhoto, item: PItem, spec: OutputSpec, signature: SignatureSettings, size: CGSize) -> UIImage {
        render(src, geo: item.geo, spec: spec, signature: signature, size: size, adjust: item.adjust, seed: item.seed)
    }

    /// Renders one photo at exactly `size`. Film looks sit centered on a canvas in their own border color.
    /// Order: adjustments and flip (`Edits.prepare`) -> rotate/straighten/crop -> frame.
    static func render(_ src: SourcePhoto, geo: Geo, spec: OutputSpec, signature: SignatureSettings, size: CGSize,
                       adjust: Adjust? = nil, seed: Int = 0) -> UIImage {
        let src = Edits.prepare(src, adjust: adjust, geo: geo, seed: seed)
        let r = recipe(spec, geo: geo)
        let img = Renderer.render(src, recipe: r, outLong: max(size.width, size.height), signature: signature)
        if abs(img.size.width - size.width) < 1.5 && abs(img.size.height - size.height) < 1.5 { return img }
        // Film frames lie on a light table so the black frame reads; paper keeps its own color.
        let lightTable = spec.look == .film || spec.look == .sprocket
        let bg = lightTable ? UIColor(hex: "#F2EFE9") : cornerColor(img)
        let inset = lightTable ? size.width * 0.05 : 0
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            bg.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let box = CGRect(origin: .zero, size: size).insetBy(dx: inset, dy: inset)
            let s = min(box.width / img.size.width, box.height / img.size.height)
            let w = img.size.width * s, h = img.size.height * s
            img.draw(in: CGRect(x: box.midX - w / 2, y: box.midY - h / 2, width: w, height: h))
        }
    }

    private static func cornerColor(_ img: UIImage) -> UIColor {
        guard let cg = img.cgImage?.cropping(to: CGRect(x: 2, y: 2, width: 1, height: 1)) else { return .black }
        var px: [UInt8] = [0, 0, 0, 0]
        px.withUnsafeMutableBytes { buf in
            if let ctx = CGContext(data: buf.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
        }
        return UIColor(red: CGFloat(px[0]) / 255, green: CGFloat(px[1]) / 255, blue: CGFloat(px[2]) / 255, alpha: 1)
    }

    /// One photo for a post: a fixed shape at its pixel size, or 原比例 at `long` pixels on the long edge.
    static func render(_ src: SourcePhoto, geo: Geo, spec: OutputSpec, signature: SignatureSettings,
                       aspect: PostAspect, long: CGFloat = 2160, adjust: Adjust? = nil, seed: Int = 0) -> UIImage {
        var s = spec
        s.aspect = aspect.rawValue
        if let size = aspect.size { return render(src, geo: geo, spec: s, signature: signature, size: size, adjust: adjust, seed: seed) }
        let ready = Edits.prepare(src, adjust: adjust, geo: geo, seed: seed)
        return Renderer.render(ready, recipe: recipe(s, geo: geo), outLong: long, signature: signature)
    }

    /// A post's shape with all of the photo's edits (adjustments, flip, crop).
    static func render(_ src: SourcePhoto, item: PItem, spec: OutputSpec, signature: SignatureSettings,
                       aspect: PostAspect, long: CGFloat = 2160) -> UIImage {
        render(src, geo: item.geo, spec: spec, signature: signature, aspect: aspect, long: long, adjust: item.adjust, seed: item.seed)
    }

    /// The per-photo spec inside a collection (frame number follows the order).
    static func spec(_ c: PCollection, index: Int) -> OutputSpec {
        OutputSpec(look: c.look, sign: c.sign, stock: c.stock, frameNo: String(index + 1), note: c.name)
    }

    // MARK: collection styles (FrameStyle + CanvasSpec)

    /// The photo with all of its own edits, at full resolution and before any frame:
    /// adjustments and flip (`Edits.prepare`), then crop (hand-placed box or ratio), quarter turns and straighten.
    static func prepared(_ src: SourcePhoto, geo: Geo, adjust: Adjust? = nil, seed: Int = 0) -> CGImage {
        let ready = Edits.prepare(src, adjust: adjust, geo: geo, seed: seed)
        let turned = ((geo.rot % 4) + 4) % 4
        guard geo.crop != "original" || turned != 0 || geo.canvasAngle != 0 || geo.box != nil else { return ready.image }
        var w = CGFloat(ready.image.width), h = CGFloat(ready.image.height)
        if turned % 2 == 1 { swap(&w, &h) }
        let crop = cropBox(w, h, geo.crop, geo.box)
        let img = Renderer.render(ready, recipe: Recipe(geo: geo), outLong: max(crop.width, crop.height).rounded(), signature: SignatureSettings())
        return img.cgImage ?? ready.image
    }

    /// `prepared` with the item's own adjustments and grain seed.
    static func prepared(_ src: SourcePhoto, item: PItem) -> CGImage {
        prepared(src, geo: item.geo, adjust: item.adjust, seed: item.seed)
    }

    /// A decoded bitmap copy of `image`. A photo straight from the library can stay backed by its file's decoder, and
    /// several renders drawing one HEIC at once deadlocked inside the HEVC decoder (the style editor froze in the
    /// simulator); renders that share a photo get this copy, so drawing it never goes back to the file.
    static func bitmap(_ image: CGImage) -> CGImage {
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let own = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
        for space in [own, CGColorSpace(name: CGColorSpace.sRGB)].compactMap({ $0 }) {
            guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space, bitmapInfo: info) else { continue }
            ctx.interpolationQuality = .none
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            if let copy = ctx.makeImage() { return copy }
        }
        return image
    }

    /// One photo of a collection with the collection's style on the post's canvas (geometry only, no adjustments).
    static func render(_ src: SourcePhoto, geo: Geo, style: FrameStyle, info: PhotoInfo, canvas: CanvasSpec, signature: SignatureSettings) -> UIImage {
        FrameRenderer.render(photo: prepared(src, geo: geo), style: style, info: info, canvas: canvas, signature: signature)
    }

    /// The published picture: the photo with all its edits (adjustments, flip, crop), then the style on the canvas.
    static func render(_ src: SourcePhoto, item: PItem, style: FrameStyle, info: PhotoInfo, canvas: CanvasSpec, signature: SignatureSettings) -> UIImage {
        FrameRenderer.render(photo: prepared(src, item: item), style: style, info: info, canvas: canvas, signature: signature)
    }

    /// The facts for photo `index` of a collection: its own info plus the frame number (135 edge print).
    static func info(_ base: PhotoInfo, index: Int) -> PhotoInfo {
        var p = base
        p.frame = index + 1
        return p
    }

    // MARK: 原图画质

    /// Limits for pictures at the photo's own resolution, on the long edge and in pixels all told: publishing (the
    /// relay takes 30 MB a file) and 存入相簿 (a 48 MP photo still saves whole). They also bound the memory one picture
    /// takes while it is drawn.
    struct FullSize {
        var long: CGFloat
        var pixels: CGFloat
        static let publish = FullSize(long: 6000, pixels: 36_000_000)
        static let album = FullSize(long: 8192, pixels: 50_000_000)
    }

    /// Bytes one published file may have (the relay refuses over 30 MB).
    static let publishBytes = 28 << 20

    /// How many pixels to read on the long edge for a picture at the photo's own resolution, within `limit`.
    static func fullPixel(_ asset: PHAsset, limit: FullSize) -> Int {
        fullPixel(w: asset.pixelWidth, h: asset.pixelHeight, limit: limit)
    }

    static func fullPixel(w pw: Int, h ph: Int, limit: FullSize) -> Int {
        guard pw > 0, ph > 0 else { return Int(limit.long) }
        let w = CGFloat(pw), h = CGFloat(ph)
        var long = min(max(w, h), limit.long)
        if w * h > limit.pixels { long = min(long, max(w, h) * (limit.pixels / (w * h)).squareRoot()) }
        return max(1, Int(long))
    }

    /// The published or saved picture at the photo's own resolution, in the post's shape (`aspect`; 原比例: what the
    /// style sets). The canvas is as large as the photo at its own pixels needs, the frame round it included, computed
    /// purely from layout geometry (zero probe rasterization), within `limit`.
    static func renderFull(_ src: SourcePhoto, item: PItem, style: FrameStyle, info: PhotoInfo, aspect: PostAspect,
                           signature: SignatureSettings, limit: FullSize) -> UIImage {
        let photo = prepared(src, item: item)
        let kind = CanvasSpec(aspect, style: style).kind
        let probe: CanvasSpec = kind.tall.map { .fixed(kind, width: (640 / max($0, 1)).rounded()) } ?? .original(long: 640)
        let m = FrameRenderer.measureLayout(photoSize: CGSize(width: photo.width, height: photo.height), style: style, info: info, canvas: probe)
        let canvas = nativeCanvas(probe, out: m.out, grow: CGFloat(photo.width) / max(m.drawnRect.width, 1), limit: limit)
        return FrameRenderer.render(photo: photo, style: style, info: info, canvas: canvas, signature: signature)
    }

    /// `probe` (drawn `out` large) grown by `grow`, so the photo in it is at its own pixels, then brought within `limit`.
    static func nativeCanvas(_ probe: CanvasSpec, out: CGSize, grow: CGFloat, limit: FullSize) -> CanvasSpec {
        var k = max(grow, 0.01)
        let long = max(out.width, out.height) * k
        if long > limit.long { k *= limit.long / long }
        let area = out.width * out.height * k * k
        if area > limit.pixels { k *= (limit.pixels / area).squareRoot() }
        return CanvasSpec(kind: probe.kind, px: max(1, (probe.px * k).rounded(.down)))
    }

    /// JPEG at `quality`, stepped down while it is over `limit` bytes; still over at 0.6, the picture is made a little
    /// smaller and tried again. Nil when it cannot be brought under.
    static func jpeg(_ image: UIImage, quality: CGFloat, limit: Int? = nil) -> Data? {
        var img = image
        for _ in 0..<4 {
            var q = quality
            var data = img.jpegData(compressionQuality: q)
            while let d = data, let limit, d.count > limit, q > 0.6 {
                q -= 0.08
                data = img.jpegData(compressionQuality: q)
            }
            guard let d = data, let limit, d.count > limit else { return data }
            img = shrunk(img, by: 0.85)
        }
        return nil
    }

    private static func shrunk(_ image: UIImage, by k: CGFloat) -> UIImage {
        let size = CGSize(width: (image.size.width * k).rounded(), height: (image.size.height * k).rounded())
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        return UIGraphicsImageRenderer(size: size, format: fmt).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
    }

    /// Writes a picture as a JPEG file (pictures go to disk as they are made, so many large ones are never all in
    /// memory at once).
    static func write(_ image: UIImage, to url: URL, quality: CGFloat, limit: Int? = nil) -> Bool {
        guard let data = jpeg(image, quality: quality, limit: limit) else { return false }
        return (try? data.write(to: url)) != nil
    }

    /// The per-photo spec inside a post: the post's own look when it has one, else the collection's.
    static func spec(_ post: Post, _ c: PCollection?, index: Int) -> OutputSpec {
        OutputSpec(look: post.look ?? c?.look ?? .none, sign: post.sign ?? c?.sign ?? false, stock: c?.stock ?? "",
                   frameNo: String(index + 1), note: c?.name ?? "", aspect: post.aspect.rawValue)
    }
}

private final class CGImageBox {
    let image: CGImage
    init(_ i: CGImage) { image = i }
}

private final class SourceBox {
    let src: SourcePhoto
    init(_ s: SourcePhoto) { src = s }
}

/// Small renders for the screens, cached in memory.
@MainActor
final class PreviewCache {
    static let shared = PreviewCache()
    private let images = NSCache<NSString, UIImage>()
    private let sources = NSCache<NSString, SourceBox>()
    private let preparedImages = NSCache<NSString, CGImageBox>()
    /// Preparations under way, so previews asking for the same photo at once share one.
    private var preparing: [NSString: Task<CGImage?, Never>] = [:]
    /// `roughImage`'s pictures, and those being drawn.
    private let roughs = NSCache<NSString, UIImage>()
    private var roughing: [NSString: Task<UIImage?, Never>] = [:]

    init() {
        roughs.countLimit = 60
        images.countLimit = 160
        // A byte budget too: full-screen previews of tall pictures are several times the size of a grid's.
        images.totalCostLimit = 192 * 1024 * 1024
        sources.countLimit = 24
        preparedImages.countLimit = 24
    }

    /// A render kept under `key` (watermark tiles, `markThumb`).
    func cached(_ key: String) -> UIImage? { images.object(forKey: key as NSString) }
    func keep(_ img: UIImage, _ key: String) { store(img, key as NSString) }

    /// Kept at what it weighs in memory.
    private func store(_ img: UIImage, _ key: NSString) {
        let px = img.size.width * img.scale * img.size.height * img.scale
        images.setObject(img, forKey: key, cost: Int(px * 4))
    }

    /// A collection style drawn on one photo, `long` pixels on the long edge, for the screens.
    /// `info` overrides what the photo's file says (tests, hand edits); nil reads it (cached per asset).
    func styleImage(item: PItem, style: FrameStyle, canvas: CanvasSpec, signature: SignatureSettings, long: CGFloat,
                    frame: Int? = nil, info: PhotoInfo? = nil, library: PhotoLibrary) async -> UIImage? {
        guard let photo = await stylePhoto(item, library: library) else { return nil }
        var facts: PhotoInfo
        if let info { facts = info } else { facts = await PhotoInfoCache.shared.info(for: item, library: library) }
        facts.frame = frame ?? facts.frame
        let target = canvas.scaled(toLong: long)
        let key = Self.styleKey(item, style, target, facts, signature)
        if let hit = images.object(forKey: key) { return hit }
        let st = style, sig = signature, fx = facts
        let img = await Task.detached(priority: .userInitiated) {
            FrameRenderer.render(photo: photo, style: st, info: fx, canvas: target, signature: sig)
        }.value
        store(img, key)
        return img
    }

    func cachedStyleImage(item: PItem, style: FrameStyle, canvas: CanvasSpec, signature: SignatureSettings, long: CGFloat,
                          frame: Int? = nil) -> UIImage? {
        guard var facts = PhotoInfoCache.shared.cached(item.id) else { return nil }
        facts.frame = frame ?? facts.frame
        return images.object(forKey: Self.styleKey(item, style, canvas.scaled(toLong: long), facts, signature))
    }

    private static func styleKey(_ item: PItem, _ style: FrameStyle, _ target: CanvasSpec, _ facts: PhotoInfo,
                                 _ signature: SignatureSettings) -> NSString {
        "s|\(item.id)|\(item.editKey)|\(style.hashValue)|\(target.id)|\(facts.hashValue)|\(signature.cacheKey)" as NSString
    }

    func roughImage(item: PItem, style: FrameStyle, aspect: PostAspect, frame: Int?, signature: SignatureSettings,
                    library: PhotoLibrary) async -> UIImage? {
        let key = Self.roughKey(item, style, aspect, frame, signature)
        if let hit = roughs.object(forKey: key) { return hit }
        if let running = roughing[key] { return await running.value }
        let task = Task<UIImage?, Never> {
            guard let thumb = await library.thumb(item, side: 240), let photo = Self.upright(thumb) else { return nil }
            var facts = PhotoInfoCache.shared.cached(item.id) ?? PhotoInfo().merged(with: item)
            facts.frame = frame ?? facts.frame
            let canvas = CanvasSpec(aspect, style: style)
            let target = canvas.scaled(toLong: RenderedPreview.renderLong(width: 360, canvas: canvas, photoRatio: item.ratio))
            let st = style, sig = signature, fx = facts
            return await Task.detached(priority: .userInitiated) {
                FrameRenderer.render(photo: photo, style: st, info: fx, canvas: target, signature: sig)
            }.value
        }
        roughing[key] = task
        let img = await task.value
        roughing[key] = nil
        if let img { roughs.setObject(img, forKey: key) }
        return img
    }

    /// `roughImage`'s picture if it is drawn already, without waiting.
    func cachedRough(item: PItem, style: FrameStyle, aspect: PostAspect, frame: Int?, signature: SignatureSettings) -> UIImage? {
        roughs.object(forKey: Self.roughKey(item, style, aspect, frame, signature))
    }

    private static func roughKey(_ item: PItem, _ style: FrameStyle, _ aspect: PostAspect, _ frame: Int?,
                                 _ signature: SignatureSettings) -> NSString {
        "r|\(item.id)|\(item.editKey)|\(style.hashValue)|\(aspect.rawValue)|\(frame ?? 0)|\(signature.cacheKey)" as NSString
    }

    /// The thumbnail's bitmap the right way up (a turned photo's thumbnail is turned by its orientation flag only).
    private static func upright(_ image: UIImage) -> CGImage? {
        if image.imageOrientation == .up { return image.cgImage }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale), format: format)
            .image { _ in image.draw(in: CGRect(x: 0, y: 0, width: image.size.width * image.scale, height: image.size.height * image.scale)) }
            .cgImage
    }

    /// The edited photo shared by static previews and the live watermark editor.
    func stylePhoto(_ item: PItem, library: PhotoLibrary) async -> CGImage? {
        let key = "\(item.id)|\(item.editKey)" as NSString
        if let hit = preparedImages.object(forKey: key) { return hit.image }
        // One preparation per photo, however many previews ask at once, decoded once into a bitmap they all share.
        if let running = preparing[key] { return await running.value }
        let task = Task<CGImage?, Never> {
            guard let source = await self.styleSource(item, library: library) else { return nil }
            return await Task.detached(priority: .userInitiated) { Output.bitmap(Output.prepared(source, item: item)) }.value
        }
        preparing[key] = task
        let photo = await task.value
        preparing[key] = nil
        if let photo { preparedImages.setObject(CGImageBox(photo), forKey: key) }
        return photo
    }

    /// The preview-size source, reading EXIF into PhotoInfoCache from the same file read.
    private func styleSource(_ item: PItem, library: PhotoLibrary) async -> SourcePhoto? {
        if let hit = sources.object(forKey: item.id as NSString) { return hit.src }
        guard let (src, info) = await PhotoSource.loadWithInfo(id: item.id, library: library, maxPixel: 1500) else { return nil }
        sources.setObject(SourceBox(src), forKey: item.id as NSString)
        if PhotoInfoCache.shared.cached(item.id) == nil { PhotoInfoCache.shared.store(info.merged(with: item), for: item.id) }
        return src
    }

    func image(item: PItem, spec: OutputSpec, signature: SignatureSettings, width: CGFloat, library: PhotoLibrary) async -> UIImage? {
        let key = "\(item.id)|\(item.editKey)|\(spec.hashValue)|\(signature.cacheKey)|\(Int(width))" as NSString
        if let hit = images.object(forKey: key) { return hit }
        guard let src = await source(item.id, library: library) else { return nil }
        let it = item
        let aspect = PostAspect(rawValue: spec.aspect) ?? .r3x4
        let size = CGSize(width: width, height: (width / aspect.ratio(for: item.ratio)).rounded())
        let img = await Task.detached(priority: .userInitiated) {
            aspect == .original
                ? Output.render(src, item: it, spec: spec, signature: signature, aspect: .original, long: size.height)
                : Output.render(src, item: it, spec: spec, signature: signature, size: size)
        }.value
        store(img, key)
        return img
    }

    private func source(_ id: String, library: PhotoLibrary) async -> SourcePhoto? {
        if let hit = sources.object(forKey: id as NSString) { return hit.src }
        guard let src = await PhotoSource.load(id: id, library: library, maxPixel: 1500) else { return nil }
        sources.setObject(SourceBox(src), forKey: id as NSString)
        return src
    }
}

// MARK: - stitching

enum StitchLayout: String, CaseIterable, Identifiable {
    case v2, h2, t12, v3, g4, v4

    var id: String { rawValue }
    var label: String {
        switch self {
        case .v2: return "上下"
        case .h2: return "左右"
        case .t12: return "一大两小"
        case .v3: return "三张竖排"
        case .g4: return "田字"
        case .v4: return "四张竖排"
        }
    }

    static func options(for n: Int) -> [StitchLayout] {
        switch n {
        case 2: return [.v2, .h2]
        case 3: return [.t12, .v3]
        default: return [.g4, .v4]
        }
    }

    func cells(_ W: CGFloat, _ H: CGFloat, _ g: CGFloat) -> [CGRect] {
        func rows(_ n: Int) -> [CGRect] {
            let h = (H - CGFloat(n - 1) * g) / CGFloat(n)
            return (0..<n).map { CGRect(x: 0, y: CGFloat($0) * (h + g), width: W, height: h) }
        }
        switch self {
        case .v2: return rows(2)
        case .v3: return rows(3)
        case .v4: return rows(4)
        case .h2:
            let w = (W - g) / 2
            return [CGRect(x: 0, y: 0, width: w, height: H), CGRect(x: w + g, y: 0, width: w, height: H)]
        case .t12:
            let h1 = (H - g) * 1.2 / 2.2, h2 = H - g - h1, w = (W - g) / 2
            return [CGRect(x: 0, y: 0, width: W, height: h1),
                    CGRect(x: 0, y: h1 + g, width: w, height: h2),
                    CGRect(x: w + g, y: h1 + g, width: w, height: h2)]
        case .g4:
            let w = (W - g) / 2, h = (H - g) / 2
            return [CGRect(x: 0, y: 0, width: w, height: h), CGRect(x: w + g, y: 0, width: w, height: h),
                    CGRect(x: 0, y: h + g, width: w, height: h), CGRect(x: w + g, y: h + g, width: w, height: h)]
        }
    }
}

enum Stitcher {
    /// Fills each cell with one image (centered crop).
    static func compose(_ images: [CGImage], layout: StitchLayout, size: CGSize, gap: CGFloat, bg: UIColor) -> UIImage {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        let cells = layout.cells(size.width, size.height, gap)
        return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            bg.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            ctx.cgContext.interpolationQuality = .high
            for (i, cell) in cells.enumerated() where i < images.count {
                let im = images[i]
                let iw = CGFloat(im.width), ih = CGFloat(im.height)
                let s = max(cell.width / iw, cell.height / ih)
                let sw = cell.width / s, sh = cell.height / s
                guard let part = im.cropping(to: CGRect(x: (iw - sw) / 2, y: (ih - sh) / 2, width: sw, height: sh)) else { continue }
                UIImage(cgImage: part).draw(in: cell)
            }
        }
    }
}
