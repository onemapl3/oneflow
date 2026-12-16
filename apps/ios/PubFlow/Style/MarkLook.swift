import CoreImage
import UIKit

enum MarkLook: String, Codable, CaseIterable, Identifiable {
    case auto, white, dark, box, tint, glass, metal
    /// The picture's own colors (an imported logo); only for pictures and text, not for a kit.
    case original
    /// One color picked in the system picker (`FrameStyle.markColor`), as 剪映 and Photoshop let type take any color.
    case color
    var id: String { rawValue }
    var label: String {
        switch self {
        case .auto: return "自动"
        case .white: return "白色"
        case .dark: return "黑色"
        case .box: return "黑底"
        case .tint: return "取色"
        case .glass: return "毛玻璃"
        case .metal: return "金属"
        case .original: return "原色"
        case .color: return "自选"
        }
    }
}

/// What the mark is for (the batch tool's presets). Picks the kit part, the size, the place and the rules 自动 uses.
enum MarkUse: String, Codable, CaseIterable, Identifiable {
    /// 落款: the wordmark and optional tiny line, small, bottom centre (landscape, street: low presence).
    case quiet
    /// 大字标: wordmark and tiny line (with the year), 42% of the short side, placed where the photo is calmest.
    case cover
    case veil
    /// 枫叶: the leaf alone in a corner (the lowest presence).
    case leaf
    var id: String { rawValue }
    var label: String {
        switch self {
        case .quiet: return "落款"
        case .cover, .veil: return "大字标"
        case .leaf: return "枫叶"
        }
    }
    /// The kinds offered in 样式 → 水印, in this order.
    static let kinds: [MarkUse] = [.quiet, .cover, .leaf]
    /// The kind it is offered as: 大而淡 is a 大字标.
    var kind: MarkUse { self == .veil ? .cover : self }
    var part: MarkPart {
        switch self {
        case .quiet, .cover, .veil: return .lockup
        case .leaf: return .leaf
        }
    }
    /// Size as a fraction of the photo's short side: the mark's width (the leaf: its height).
    var size: Double {
        switch self {
        case .quiet: return 0.22
        case .cover: return 0.46
        case .veil: return 0.80
        case .leaf: return 0.045
        }
    }
    var place: SignPlace {
        switch self {
        case .quiet: return .bottomCenter
        case .cover: return .auto
        case .veil: return .lower
        case .leaf: return .bottomRight
        }
    }
    /// Margin from the photo's edge, as a fraction of the short side.
    var margin: Double {
        switch self {
        case .cover, .veil: return 0.06
        case .quiet, .leaf: return 0.045
        }
    }
    /// Where 自动 may put it, best first (the busiest spot loses).
    var autoPlaces: [SignPlace] {
        switch self {
        case .cover: return [.upper, .lower, .center, .topCenter, .bottomCenter]
        case .veil: return [.lower, .center, .upper]
        case .quiet: return [.bottomCenter, .bottomRight, .bottomLeft]
        case .leaf: return [.bottomRight, .bottomLeft, .topRight, .topLeft]
        }
    }
}

/// Brightness under the mark: perceptual (sRGB-encoded) luminance, 0…1.
struct MarkStats: Equatable {
    var mean: Double
    var std: Double
    var p90: Double
}

/// What is actually drawn: a fixed look and the opacity of the letters (the black box has its own).
struct MarkTreatment: Equatable {
    var look: MarkLook
    var alpha: Double
    var boxAlpha: Double = 0.86

    /// Prefer white lettering. A flat highlight takes dark ink, while detail in the highlights needs a backing.
    static func auto(_ use: MarkUse, _ s: MarkStats) -> MarkTreatment {
        switch use {
        case .quiet, .cover:
            if s.mean >= 0.82, s.std <= 0.10 {
                return MarkTreatment(look: .dark, alpha: 1)
            }
            if s.p90 >= 0.90, s.std > 0.10 {
                return MarkTreatment(look: .box, alpha: 1, boxAlpha: use == .quiet ? 0.80 : 0.86)
            }
            return MarkTreatment(look: .white, alpha: 1)
        case .veil:
            if s.mean < 0.76 {
                return MarkTreatment(look: .white, alpha: ((0.17 + 0.16 * s.mean) * 1000).rounded() / 1000)
            }
            return MarkTreatment(look: .dark, alpha: 0.15)
        case .leaf:
            return MarkTreatment(look: s.mean < 0.80 ? .white : .dark, alpha: 1)
        }
    }

    /// Solid ink except for the deliberately faint white and dark veil presets.
    static func fixed(_ look: MarkLook, _ use: MarkUse) -> MarkTreatment {
        let fixedLook: MarkLook = look == .auto ? .white : look
        if use == .veil, fixedLook == .white { return MarkTreatment(look: .white, alpha: 0.24) }
        if use == .veil, fixedLook == .dark { return MarkTreatment(look: .dark, alpha: 0.16) }
        if use == .veil, fixedLook == .color { return MarkTreatment(look: .color, alpha: 0.2) }
        return MarkTreatment(look: fixedLook, alpha: 1)
    }
}

/// What the mark is made of.
enum MarkSource {
    /// A kit part, built at the size it is drawn.
    case kit(MarkKit, MarkRequest)
    /// The imported picture or the text signature; its alpha is the shape, `original` keeps its colors.
    case picture(UIImage)
}

/// Process-wide shared CoreImage context and lightweight identity caches for watermark/frame rendering.
enum MarkRenderCache {
    static let ci = CIContext(options: [.cacheIntermediates: false])

    private static let lock = NSLock()

    // 1-slot TTL cache for the active photo's 512px grayscale buffer (speeds up live preview slider drags by >20x).
    private static var grayPhoto: CGImage?
    private static var grayValue: (px: [Double], w: Int, h: Int)?
    private static var grayClearWork: DispatchWorkItem?

    // 1-slot TTL cache for blurred 360px backdrop (speeds up glass/blurBar frames).
    private static var blurPhoto: CGImage?
    private static var blurStrength: CGFloat = -1
    private static var blurImage: CGImage?
    private static var blurClearWork: DispatchWorkItem?

    // Small bounded strong-key ring caches for tiny mark shapes (zero collision risk, 1ns `===` hit).
    private static var whiteShapes: [(key: CGImage, value: CGImage)] = []
    private static var measures: [(key: CGImage, value: (ink: CGRect, luminance: Double))] = []
    private static var inkedImages: [(key: CGImage, ink: Ink, value: UIImage)] = []

    // Bounded cache for MarkEffectsLayer.drawUnder CoreImage results across batch renders and opacity drags.
    struct EffectsCacheKey: Hashable {
        let shapeID: ObjectIdentifier
        let effects: MarkEffects
        let lettersBin: Int
        let workW: Int
        let workH: Int
        let fullW: Int
        let fullH: Int
        let cropX: Int
        let cropY: Int
        let cropW: Int
        let cropH: Int
    }
    private static var effectsHold: [CGImage] = []
    private static var effectsCache: [EffectsCacheKey: CGImage] = [:]
    private static var effectsOrder: [EffectsCacheKey] = []

    // Bounded ring caches for brushed metal texture, frosted glass 1px inner rim, and dilated region mask.
    private static var metalCache: [(key: CGImage, w: Int, h: Int, value: CGImage)] = []
    private static var glassEdgeCache: [(key: CGImage, w: Int, h: Int, value: CGImage)] = []
    private static var grownMaskCache: [(key: CGImage, w: Int, h: Int, value: (inside: [Bool], any: Bool))] = []

    static func cachedGray(for photo: CGImage, compute: () -> (px: [Double], w: Int, h: Int)?) -> (px: [Double], w: Int, h: Int)? {
        if let hit = lock.withLock({ grayPhoto === photo ? grayValue : nil }) { return hit }
        guard let computed = compute() else { return nil }
        lock.withLock {
            grayPhoto = photo
            grayValue = computed
            grayClearWork?.cancel()
            let w = DispatchWorkItem {
                lock.withLock { grayPhoto = nil; grayValue = nil; grayClearWork = nil }
            }
            grayClearWork = w
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15, execute: w)
        }
        return computed
    }

    static func cachedBlur(for photo: CGImage, strength: CGFloat, compute: () -> CGImage?) -> CGImage? {
        if let hit = lock.withLock({ blurPhoto === photo && blurStrength == strength ? blurImage : nil }) { return hit }
        guard let computed = compute() else { return nil }
        lock.withLock {
            blurPhoto = photo
            blurStrength = strength
            blurImage = computed
            blurClearWork?.cancel()
            let w = DispatchWorkItem {
                lock.withLock { blurPhoto = nil; blurImage = nil; blurStrength = -1; blurClearWork = nil }
            }
            blurClearWork = w
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 15, execute: w)
        }
        return computed
    }

    static func cachedWhiteShape(for img: CGImage, compute: () -> CGImage?) -> CGImage? {
        if let hit = lock.withLock({ whiteShapes.first(where: { $0.key === img })?.value }) { return hit }
        guard let computed = compute() else { return nil }
        lock.withLock {
            whiteShapes.removeAll { $0.key === img }
            whiteShapes.append((img, computed))
            if whiteShapes.count > 12 { whiteShapes.removeFirst() }
        }
        return computed
    }

    static func cachedMeasure(for img: CGImage, compute: () -> (ink: CGRect, luminance: Double)?) -> (ink: CGRect, luminance: Double)? {
        if let hit = lock.withLock({ measures.first(where: { $0.key === img })?.value }) { return hit }
        guard let computed = compute() else { return nil }
        lock.withLock {
            measures.removeAll { $0.key === img }
            measures.append((img, computed))
            if measures.count > 24 { measures.removeFirst() }
        }
        return computed
    }

    static func cachedInked(for img: CGImage, ink: Ink, compute: () -> UIImage) -> UIImage {
        if let hit = lock.withLock({ inkedImages.first(where: { $0.key === img && $0.ink == ink })?.value }) { return hit }
        let computed = compute()
        lock.withLock {
            inkedImages.removeAll { $0.key === img && $0.ink == ink }
            inkedImages.append((img, ink, computed))
            if inkedImages.count > 16 { inkedImages.removeFirst() }
        }
        return computed
    }

    static func cachedEffect(shape: CGImage, key: EffectsCacheKey, compute: () -> CGImage?) -> CGImage? {
        if let hit = lock.withLock({ effectsHold.contains(where: { $0 === shape }) ? effectsCache[key] : nil }) {
            return hit
        }
        guard let computed = compute() else { return nil }
        lock.withLock {
            if !effectsHold.contains(where: { $0 === shape }) {
                effectsHold.append(shape)
                if effectsHold.count > 8 {
                    let evicted = effectsHold.removeFirst()
                    let eid = ObjectIdentifier(evicted)
                    effectsOrder.removeAll { k in
                        if k.shapeID == eid { effectsCache.removeValue(forKey: k); return true }
                        return false
                    }
                }
            }
            effectsCache[key] = computed
            effectsOrder.removeAll { $0 == key }
            effectsOrder.append(key)
            if effectsOrder.count > 16 {
                let oldest = effectsOrder.removeFirst()
                effectsCache.removeValue(forKey: oldest)
            }
        }
        return computed
    }

    static func cachedMetal(for mask: CGImage, w: Int, h: Int, compute: () -> CGImage?) -> CGImage? {
        if let hit = lock.withLock({ metalCache.first(where: { $0.key === mask && $0.w == w && $0.h == h })?.value }) { return hit }
        guard let computed = compute() else { return nil }
        lock.withLock {
            metalCache.removeAll { $0.key === mask && $0.w == w && $0.h == h }
            metalCache.append((mask, w, h, computed))
            if metalCache.count > 8 { metalCache.removeFirst() }
        }
        return computed
    }

    static func cachedGlassEdge(for mask: CGImage, w: Int, h: Int, compute: () -> CGImage?) -> CGImage? {
        if let hit = lock.withLock({ glassEdgeCache.first(where: { $0.key === mask && $0.w == w && $0.h == h })?.value }) { return hit }
        guard let computed = compute() else { return nil }
        lock.withLock {
            glassEdgeCache.removeAll { $0.key === mask && $0.w == w && $0.h == h }
            glassEdgeCache.append((mask, w, h, computed))
            if glassEdgeCache.count > 8 { glassEdgeCache.removeFirst() }
        }
        return computed
    }

    static func cachedGrownMask(for mask: CGImage, w: Int, h: Int, compute: () -> (inside: [Bool], any: Bool)?) -> (inside: [Bool], any: Bool)? {
        if let hit = lock.withLock({ grownMaskCache.first(where: { $0.key === mask && $0.w == w && $0.h == h })?.value }) { return hit }
        guard let computed = compute() else { return nil }
        lock.withLock {
            grownMaskCache.removeAll { $0.key === mask && $0.w == w && $0.h == h }
            grownMaskCache.append((mask, w, h, computed))
            if grownMaskCache.count > 12 { grownMaskCache.removeFirst() }
        }
        return computed
    }
}

struct MarkPainter {
    var source: MarkSource
    var look: MarkLook
    var use: MarkUse
    /// The letters' opacity; nil lets the look pick it.
    var opacity: Double?
    /// The photo, for 取色.
    var photo: CGImage
    var trackingWidthScale: CGFloat = 1
    /// The color 自选 inks the letters in.
    var color: UIColor?
    /// 阴影、描边、背景 (`MarkEffects`).
    var effects: MarkEffects?

    static let white = UIColor.white
    static let ink = UIColor(red: 20 / 255, green: 20 / 255, blue: 20 / 255, alpha: 1)
    private static var ci: CIContext { MarkRenderCache.ci }

    /// The treatment for this spot: 自动 decides from `stats`; a fixed look takes its default opacity; a set opacity wins.
    func treatment(_ stats: MarkStats) -> MarkTreatment {
        var t = look == .auto ? MarkTreatment.auto(use, stats) : MarkTreatment.fixed(look, use)
        if let opacity {
            if t.look == .box { t.boxAlpha *= opacity / t.alpha }
            t.alpha = opacity
        }
        return t
    }

    /// Draws into `r` (the current user space of `c`, the renderer's bitmap context).
    func paint(_ c: CGContext, in r: CGRect) {
        guard opacity != 0 else { return }
        let toDevice = c.userSpaceToDeviceSpaceTransform
        let d = r.applying(toDevice)
        let k = d.width / max(r.width, 0.0001)  // device pixels per user unit
        guard d.width > 0, d.height > 0, let mask = shape(width: d.width) else { return }
        // Fit the built shape into the rect (a kit part's own aspect may differ a little from the layout's).
        let mw = CGFloat(mask.width), mh = CGFloat(mask.height)
        let f = min(d.width / mw, d.height / mh)
        let pw = max(1, (mw * f).rounded()), ph = max(1, (mh * f).rounded())
        let fitSize = CGSize(width: mw * f / k, height: mh * f / k)
        let rr = CGRect(x: r.midX - fitSize.width / 2, y: r.midY - fitSize.height / 2, width: fitSize.width, height: fitSize.height)
        let fx = MarkEffectsLayer(effects, shape: mask, rect: rr)
        let plate = fx.flatMap { $0.effects.plates ? $0.effects.plate : nil }
        let samplesRegion = look == .auto || look == .tint
        let deviceRR = rr.applying(toDevice)
        // Read ONLY the watermark bounding rect directly from `c.data` instead of calling `c.makeImage()`
        // (which copies the entire 60-108 MB bitmap context on full-resolution photos).
        var stats = (samplesRegion ? region(in: c, under: deviceRR, mask: mask) : nil)
            ?? MarkStats(mean: 0.4, std: 0.1, p90: 0.6)
        var t = treatment(stats)
        // 背景 goes down first. 自动 reads it as the letters' ground: one in a set color can turn them dark (a white
        // plate) or take the place of the black box (a dark one); one in 自动 takes the color against the letters, and
        // stands in for the box when it is enough of a ground. A 0% plate is none.
        if let fx, let plate {
            let a = CGFloat(max(0, min(1, plate.opacity)) * t.alpha)
            let auto = plate.color == MarkEffects.auto
            let ground = auto ? MarkEffects.against(lettersLuminance(t, stats: stats, measured: fx.luminance)) : UIColor(hex: plate.color)
            fx.drawPlate(c, color: ground, alpha: a)
            // Only a plate under all of the ink is the letters' ground.
            if samplesRegion, fx.plateCoversInk {
                let under = stats.under(MarkEffects.luminance(ground), Double(a))
                if !auto {
                    stats = under
                    t = treatment(stats)
                } else if look == .auto, t.look == .box, treatment(under).look != .box {
                    t.look = .white
                }
            }
        }
        let size = CGSize(width: pw, height: ph)
        // 黑底 picked with a 背景 under all of it: the plate is its ground, not a second box on it.
        if t.look == .box, !(look == .box && plate != nil && fx?.plateCoversInk == true) {
            let pad = ph * 0.16 / k
            c.saveGState()
            UIColor(red: 12 / 255, green: 12 / 255, blue: 12 / 255, alpha: CGFloat(t.boxAlpha)).setFill()
            c.fill(rr.insetBy(dx: -pad, dy: -pad))
            c.restoreGState()
        }
        fx?.drawUnder(c, alpha: CGFloat(t.alpha), letters: lettersLuminance(t, stats: stats, measured: fx?.luminance))
        switch t.look {
        case .original:
            UIImage(cgImage: mask).draw(in: rr, blendMode: .normal, alpha: CGFloat(t.alpha))
        case .white, .auto, .box:
            drawFilled(c, mask: mask, in: rr, color: MarkPainter.white, alpha: t.alpha)
        case .dark:
            drawFilled(c, mask: mask, in: rr, color: MarkPainter.ink, alpha: t.alpha)
        case .tint:
            drawFilled(c, mask: mask, in: rr, color: tint(stats), alpha: t.alpha)
        case .color:
            drawFilled(c, mask: mask, in: rr, color: color ?? MarkPainter.white, alpha: t.alpha)
        case .glass:
            drawGlass(in: c, deviceRR, rect: rr, mask: mask, size: size, alpha: t.alpha)
        case .metal:
            let w = Int(size.width), h = Int(size.height)
            if let out = MarkRenderCache.cachedMetal(for: mask, w: w, h: h, compute: { metal(mask, size, 1.0) }) {
                UIImage(cgImage: out).draw(in: rr, blendMode: .normal, alpha: CGFloat(t.alpha))
            }
        }
    }

    /// Directly fills `mask` onto `c` using CoreGraphics alpha-mask clipping (zero offscreen bitmap allocation).
    private func drawFilled(_ c: CGContext, mask: CGImage, in rr: CGRect, color: UIColor, alpha: Double) {
        c.saveGState()
        c.translateBy(x: rr.minX, y: rr.maxY)
        c.scaleBy(x: 1, y: -1)
        let local = CGRect(origin: .zero, size: rr.size)
        c.clip(to: local, mask: mask)
        c.setFillColor(color.withAlphaComponent(CGFloat(alpha)).cgColor)
        c.fill(local)
        c.restoreGState()
    }

    /// 取色: the photo's color, lightened on a dark spot and darkened on a light one.
    private func tint(_ stats: MarkStats) -> UIColor {
        let col = MarkPainter.photoColor(photo)
        return stats.mean < 0.6 ? MarkPainter.mix(col, .white, 0.62) : MarkPainter.mix(col, .black, 0.55)
    }

    /// How light the letters come out (0…1), for the effects' 自动 colors. `measured`: the picture's own ink (原色).
    private func lettersLuminance(_ t: MarkTreatment, stats: MarkStats, measured: Double?) -> Double {
        switch t.look {
        case .white, .auto, .box: return 1
        case .dark: return 0.08
        case .tint: return MarkEffects.luminance(tint(stats))
        case .color: return MarkEffects.luminance(color ?? MarkPainter.white)
        case .glass: return 0.85
        case .metal: return 0.8
        case .original: return measured ?? 0.5
        }
    }

    // MARK: the shape

    /// The mark as a picture about `width` device pixels wide. A kit builds it at that size (small sizes use its
    /// thicker-stem variant); a picture keeps its colors (原色) or turns into a white shape.
    func shape(width: CGFloat) -> CGImage? {
        switch source {
        case .kit(let kit, let req):
            // Rasterize fine lettering large enough for antialiasing, then draw at the requested size.
            let minimum = min(320, max(4, CGFloat(kit.type.small_below_px) - 1))
            return MarkKits.mask(kit, req, width: max(width / trackingWidthScale, minimum))?.image
        case .picture(let img):
            guard let cg = img.cgImage else { return nil }
            return look == .original ? cg : MarkPainter.whiteShape(cg)
        }
    }

    /// Every visible pixel white, the alpha kept. Cached by CGImage identity for batch renders.
    static func whiteShape(_ img: CGImage) -> CGImage? {
        MarkRenderCache.cachedWhiteShape(for: img) {
            guard var px = MarkPixels.rgba(img) else { return nil }
            px.withUnsafeMutableBufferPointer { buf in
                let count = buf.count
                var i = 0
                while i + 3 < count {
                    let a = buf[i + 3]
                    buf[i] = a; buf[i + 1] = a; buf[i + 2] = a  // premultiplied white
                    i += 4
                }
            }
            return MarkPixels.image(px, width: img.width, height: img.height)
        }
    }

    // MARK: reading what is under it

    /// Extracts ONLY `topDownCrop` pixels directly from `c.data` (zero full-canvas copy).
    /// Handles both `CGBitmapContext` (8-bit or 16-bit) and non-bitmap `CGIOSurfaceContext` fallback cleanly.
    static func cropContext(_ c: CGContext, topDownCrop: CGRect) -> CGImage? {
        if let base = c.data, c.width > 0, c.height > 0, let cs = c.colorSpace, c.bitsPerPixel > 0, c.bitsPerPixel % 8 == 0 {
            let bounds = CGRect(x: 0, y: 0, width: c.width, height: c.height)
            let clipped = topDownCrop.integral.intersection(bounds)
            let cw = Int(clipped.width), ch = Int(clipped.height)
            let x0 = Int(clipped.minX), y0 = Int(clipped.minY)
            guard cw >= 1, ch >= 1 else { return nil }
            let bpp = c.bitsPerPixel / 8
            let srcStride = c.bytesPerRow
            let dstStride = cw * bpp
            var out = Data(count: dstStride * ch)
            out.withUnsafeMutableBytes { dstRaw in
                guard let dstBase = dstRaw.baseAddress else { return }
                let srcStart = base.advanced(by: y0 * srcStride + x0 * bpp)
                for row in 0..<ch {
                    memcpy(dstBase.advanced(by: row * dstStride), srcStart.advanced(by: row * srcStride), dstStride)
                }
            }
            if let provider = CGDataProvider(data: out as CFData),
               let img = CGImage(width: cw, height: ch, bitsPerComponent: c.bitsPerComponent, bitsPerPixel: c.bitsPerPixel,
                                 bytesPerRow: dstStride, space: cs, bitmapInfo: c.bitmapInfo, provider: provider,
                                 decode: nil, shouldInterpolate: true, intent: .defaultIntent) {
                return img
            }
        }
        guard let snap = c.makeImage() else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: snap.width, height: snap.height)
        let clipped = topDownCrop.integral.intersection(bounds)
        guard clipped.width >= 1, clipped.height >= 1 else { return nil }
        return snap.cropping(to: clipped)
    }

    /// Converts a device-space rect into top-down pixel coordinates, handling both y-up (`d < 0`) and y-down (`d > 0`) contexts.
    private static func topDownRect(device: CGRect, contextHeight: CGFloat, toDevice: CGAffineTransform) -> CGRect {
        let y = toDevice.d < 0 ? contextHeight - device.maxY : device.minY
        return CGRect(x: device.minX, y: y, width: device.width, height: device.height)
    }

    /// Luminance under the mark read directly from `c` without copying the full canvas.
    func region(in c: CGContext, under device: CGRect, mask: CGImage) -> MarkStats? {
        let toDevice = c.userSpaceToDeviceSpaceTransform
        if c.data != nil && c.width > 0 && c.height > 0 {
            let bounds = CGRect(x: 0, y: 0, width: c.width, height: c.height)
            let crop = Self.topDownRect(device: device, contextHeight: CGFloat(c.height), toDevice: toDevice)
                .integral.intersection(bounds)
            guard crop.width >= 1, crop.height >= 1, let reg = Self.cropContext(c, topDownCrop: crop) else { return nil }
            return regionFromCropped(reg, mask: mask)
        }
        guard let snap = c.makeImage() else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: snap.width, height: snap.height)
        let crop = Self.topDownRect(device: device, contextHeight: CGFloat(snap.height), toDevice: toDevice)
            .integral.intersection(bounds)
        guard crop.width >= 1, crop.height >= 1, let reg = snap.cropping(to: crop) else { return nil }
        return regionFromCropped(reg, mask: mask)
    }

    /// Luminance under the mark, its shape grown a little (the tool's 7-pixel max filter at ≤360 px).
    func region(of snap: CGImage, under device: CGRect, mask: CGImage) -> MarkStats? {
        // Device space is y-up; the snapshot's rows run top-down.
        let crop = CGRect(x: device.minX, y: CGFloat(snap.height) - device.maxY, width: device.width, height: device.height).integral
            .intersection(CGRect(x: 0, y: 0, width: snap.width, height: snap.height))
        guard crop.width >= 1, crop.height >= 1, let reg = snap.cropping(to: crop) else { return nil }
        return regionFromCropped(reg, mask: mask)
    }

    private func regionFromCropped(_ reg: CGImage, mask: CGImage) -> MarkStats? {
        let cw = CGFloat(reg.width), ch = CGFloat(reg.height)
        let k = min(1, 360 / max(cw, ch))
        let w = max(1, Int(cw * k)), h = max(1, Int(ch * k))
        guard let rp = MarkPixels.rgba(reg, size: CGSize(width: w, height: h), quality: .low),
              let grown = MarkRenderCache.cachedGrownMask(for: mask, w: w, h: h, compute: {
                  guard let mp = MarkPixels.rgba(mask, size: CGSize(width: w, height: h), quality: .low) else { return nil }
                  let n = w * h
                  var inside = [Bool](repeating: false, count: n)
                  var any = false
                  mp.withUnsafeBufferPointer { mb in
                      inside.withUnsafeMutableBufferPointer { ib in
                          for i in 0..<n {
                              if mb[i &* 4 &+ 3] > 40 {
                                  ib[i] = true
                                  any = true
                              }
                          }
                      }
                  }
                  if any { inside = MarkPainter.grow(inside, w, h, 3) }
                  return (inside, any)
              }) else { return nil }
        let n = w * h
        let inside = grown.inside
        let any = grown.any

        // O(N) single-pass statistics + 2048-bin histogram for exact p90 (eliminates 100k Double sort).
        let bins = 2048
        var hist = [Int](repeating: 0, count: bins)
        var count = 0
        var sum = 0.0
        var sumSq = 0.0
        let scaleIdx = Double(bins - 1)

        rp.withUnsafeBufferPointer { rb in
            inside.withUnsafeBufferPointer { ib in
                Self.linear.withUnsafeBufferPointer { lin in
                    Self.srgbLUT.withUnsafeBufferPointer { srgb in
                        hist.withUnsafeMutableBufferPointer { hb in
                            for i in 0..<n {
                                if any && !ib[i] { continue }
                                let o = i &* 4
                                let y = 0.2126 * lin[Int(rb[o])] + 0.7152 * lin[Int(rb[o &+ 1])] + 0.0722 * lin[Int(rb[o &+ 2])]
                                let l = srgb[min(4095, max(0, Int(y * 4095.0 + 0.5)))]
                                sum += l
                                sumSq += l * l
                                hb[min(bins - 1, max(0, Int(l * scaleIdx + 0.5)))] &+= 1
                                count &+= 1
                            }
                        }
                    }
                }
            }
        }
        guard count > 0 else { return nil }
        let mean = sum / Double(count)
        let variance = max(0.0, sumSq / Double(count) - mean * mean)
        let std = variance.squareRoot()
        let targetLo = Int((0.9 * Double(count - 1)).rounded(.down))
        let targetHi = min(count - 1, targetLo + 1)
        let frac = 0.9 * Double(count - 1) - Double(targetLo)
        var acc = 0
        var loVal = 0.0
        var hiVal = 0.0
        var foundLo = false
        for b in 0..<bins {
            let c = hist[b]
            if c == 0 { continue }
            acc &+= c
            if !foundLo && acc > targetLo {
                loVal = Double(b) / scaleIdx
                foundLo = true
            }
            if acc > targetHi {
                hiVal = Double(b) / scaleIdx
                break
            }
        }
        let p90 = loVal + (hiVal - loVal) * frac
        return MarkStats(mean: mean, std: std, p90: p90)
    }

    /// A square max filter of radius `r` (separable O(w*h) sliding window).
    static func grow(_ m: [Bool], _ w: Int, _ h: Int, _ r: Int) -> [Bool] {
        guard w > 0, h > 0, r > 0 else { return m }
        var a = [Bool](repeating: false, count: w * h)
        var b = [Bool](repeating: false, count: w * h)
        m.withUnsafeBufferPointer { mb in
            a.withUnsafeMutableBufferPointer { ab in
                for y in 0..<h {
                    let row = y * w
                    var count = 0
                    let initEnd = min(w - 1, r)
                    for x in 0...initEnd { if mb[row + x] { count += 1 } }
                    for x in 0..<w {
                        ab[row + x] = count > 0
                        let removeX = x - r
                        if removeX >= 0 && mb[row + removeX] { count -= 1 }
                        let addX = x + r + 1
                        if addX < w && mb[row + addX] { count += 1 }
                    }
                }
            }
        }
        a.withUnsafeBufferPointer { ab in
            b.withUnsafeMutableBufferPointer { bb in
                for x in 0..<w {
                    var count = 0
                    let initEnd = min(h - 1, r)
                    for y in 0...initEnd { if ab[y * w + x] { count += 1 } }
                    for y in 0..<h {
                        bb[y * w + x] = count > 0
                        let removeY = y - r
                        if removeY >= 0 && ab[removeY * w + x] { count -= 1 }
                        let addY = y + r + 1
                        if addY < h && ab[addY * w + x] { count += 1 }
                    }
                }
            }
        }
        return b
    }

    private static let linear: [Double] = (0..<256).map {
        let v = Double($0) / 255
        return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
    }

    /// 4096-entry linear-to-sRGB LUT (max error < 0.0002, ~20x faster than per-pixel pow(y, 1/2.4)).
    private static let srgbLUT: [Double] = (0..<4096).map {
        let y = Double($0) / 4095.0
        return y <= 0.0031308 ? 12.92 * y : 1.055 * pow(y, 1 / 2.4) - 0.055
    }

    /// Perceptual luminance of an sRGB pixel (as perceptual_lum() in the tool).
    static func lum(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> Double {
        let y = 0.2126 * linear[Int(r)] + 0.7152 * linear[Int(g)] + 0.0722 * linear[Int(b)]
        return srgbLUT[min(4095, max(0, Int(y * 4095.0 + 0.5)))]
    }

    // MARK: the looks

    /// The shape filled with one color at `alpha`.
    private func fill(_ mask: CGImage, _ size: CGSize, _ color: UIColor, _ alpha: Double) -> CGImage? {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = false
        return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            let c = ctx.cgContext
            c.interpolationQuality = .high
            UIImage(cgImage: mask).draw(in: CGRect(origin: .zero, size: size))
            c.setBlendMode(.sourceIn)
            color.withAlphaComponent(CGFloat(alpha)).setFill()
            c.fill(CGRect(origin: .zero, size: size))
        }.cgImage
    }

    /// Brushed metal: a light band, a dark band below the middle, a glint near the top (the tool's curve).
    /// Mutates the mask RGBA buffer in-place and skips transparent pixels (~80% of the rect).
    private func metal(_ mask: CGImage, _ size: CGSize, _ alpha: Double) -> CGImage? {
        let w = Int(size.width), h = Int(size.height)
        guard w > 0, h > 0, var px = MarkPixels.rgba(mask, size: size) else { return nil }
        var rng = SplitMix(seed: 1)
        let noise = [Double](unsafeUninitializedCapacity: w) { buf, initCount in
            for x in 0..<w { buf[x] = rng.gauss() * 0.012 }
            initCount = w
        }
        let inv255Alpha = alpha / 255.0
        let invH = h > 1 ? 1.0 / Double(h - 1) : 0.0
        px.withUnsafeMutableBufferPointer { pb in
            noise.withUnsafeBufferPointer { nb in
                for y in 0..<h {
                    let t = Double(y) * invH
                    let d1 = (t - 0.58) / 0.16
                    let d2 = (t - 0.18) / 0.06
                    let g = 0.95 - 0.38 * exp(-(d1 * d1)) - 0.08 * t + 0.06 * exp(-(d2 * d2))
                    let row = y &* w
                    for x in 0..<w {
                        let i = (row &+ x) &* 4
                        let rawA = pb[i &+ 3]
                        if rawA == 0 {
                            pb[i] = 0; pb[i &+ 1] = 0; pb[i &+ 2] = 0
                            continue
                        }
                        let a = Double(rawA) * inv255Alpha
                        let shade = min(1.0, max(0.0, g + nb[x]))
                        let v = UInt8((shade * a * 255.0).rounded())
                        pb[i] = v; pb[i &+ 1] = v; pb[i &+ 2] = v
                        pb[i &+ 3] = UInt8((a * 255.0).rounded())
                    }
                }
            }
        }
        return MarkPixels.image(px, width: w, height: h)
    }

    /// Draws frosted glass letters directly onto `c`: tiny downscaled Gaussian blur + lift clipped to `mask`,
    /// followed by a cached 1px white inner edge (Porter-Duff associative equivalent to compositing both offscreen).
    private func drawGlass(in c: CGContext, _ device: CGRect, rect rr: CGRect, mask: CGImage, size: CGSize, alpha: Double) {
        guard size.width >= 1, size.height >= 1, alpha > 0 else { return }
        let reg: CGImage
        let crop: CGRect
        let clipped: CGRect
        let r: CGFloat
        let pad: CGFloat
        let toDevice = c.userSpaceToDeviceSpaceTransform
        if c.data != nil && c.width > 0 && c.height > 0 {
            r = max(4, (min(CGFloat(c.width), CGFloat(c.height)) * 0.012).rounded(.down))
            pad = r * 3
            let td = Self.topDownRect(device: device, contextHeight: CGFloat(c.height), toDevice: toDevice)
            crop = CGRect(x: td.minX - pad, y: td.minY - pad,
                          width: size.width + pad * 2, height: size.height + pad * 2).integral
            clipped = crop.intersection(CGRect(x: 0, y: 0, width: c.width, height: c.height))
            guard clipped.width >= 1, clipped.height >= 1, let sub = Self.cropContext(c, topDownCrop: clipped) else { return }
            reg = sub
        } else {
            guard let snap = c.makeImage() else { return }
            r = max(4, (min(CGFloat(snap.width), CGFloat(snap.height)) * 0.012).rounded(.down))
            pad = r * 3
            let td = Self.topDownRect(device: device, contextHeight: CGFloat(snap.height), toDevice: toDevice)
            crop = CGRect(x: td.minX - pad, y: td.minY - pad,
                          width: size.width + pad * 2, height: size.height + pad * 2).integral
            clipped = crop.intersection(CGRect(x: 0, y: 0, width: snap.width, height: snap.height))
            guard clipped.width >= 1, clipped.height >= 1, let sub = snap.cropping(to: clipped) else { return }
            reg = sub
        }

        let W = crop.width, H = crop.height
        let full = CGRect(x: 0, y: 0, width: W, height: H)
        // For tiny marks (< 16 px), the padded region is already tiny (< 100 px) — run the exact single-pass CI graph
        // so sub-pixel marks (e.g. minimum signSize = 0.01) keep their exact full visibility.
        if min(size.width, size.height) < 16 {
            var bg = CIImage(cgImage: reg)
                .transformed(by: CGAffineTransform(translationX: clipped.minX - crop.minX, y: crop.maxY - clipped.maxY))
                .clampedToExtent()
                .cropped(to: full)
            let blurred = bg.clampedToExtent().applyingGaussianBlur(sigma: Double(r)).cropped(to: full)
            let frost = blurred.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.55, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0.55, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0.55, w: 0), "inputBiasVector": CIVector(x: 0.45, y: 0.45, z: 0.45, w: 0),
            ])
            let shapeImg = CIImage(cgImage: mask)
                .transformed(by: CGAffineTransform(scaleX: size.width / CGFloat(mask.width), y: size.height / CGFloat(mask.height)))
                .transformed(by: CGAffineTransform(translationX: pad, y: pad))
            let clear = CIImage(color: .clear).cropped(to: full)
            let a = CIVector(x: 0, y: 0, z: 0, w: 1)
            let shapeGrey = shapeImg.composited(over: clear).cropped(to: full).applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": a, "inputGVector": a, "inputBVector": a,
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])
            let kAlpha = CGFloat(alpha)
            let lettersMask = shapeGrey.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: kAlpha, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: kAlpha, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: kAlpha, w: 0),
            ])
            let letters = frost.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: clear, kCIInputMaskImageKey: lettersMask,
            ])
            let shrunk = shapeGrey.applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: 1]).cropped(to: full)
            let edgeMask = shapeGrey.applyingFilter("CISubtractBlendMode", parameters: [kCIInputBackgroundImageKey: shrunk])
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0.4 * kAlpha, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0.4 * kAlpha, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0.4 * kAlpha, w: 0),
                ])
            let edge = CIImage(color: .white).cropped(to: full).applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: clear, kCIInputMaskImageKey: edgeMask,
            ])
            let out = edge.composited(over: letters).cropped(to: full)
            if let cg = MarkPainter.ci.createCGImage(out, from: full) {
                let kDev = device.width / max(rr.width, 0.0001)
                let uPad = pad / kDev
                UIImage(cgImage: cg).draw(in: rr.insetBy(dx: -uPad, dy: -uPad))
            }
            return
        }

        let down: CGFloat = r >= 16 ? 0.25 : (r >= 6 ? 0.5 : 1.0)
        let smallW = max(1, (W * down).rounded()), smallH = max(1, (H * down).rounded())
        let smallFull = CGRect(x: 0, y: 0, width: smallW, height: smallH)
        let sx = smallW / W, sy = smallH / H
        var bg = CIImage(cgImage: reg)
            .transformed(by: CGAffineTransform(translationX: clipped.minX - crop.minX, y: crop.maxY - clipped.maxY))
            .clampedToExtent()
            .cropped(to: full)
        if down < 1 {
            bg = bg.transformed(by: CGAffineTransform(scaleX: sx, y: sy)).clampedToExtent().cropped(to: smallFull)
        }
        let blurred = bg.clampedToExtent()
            .applyingGaussianBlur(sigma: Double(r * sx))
            .cropped(to: smallFull)
        let frost = blurred.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: 0.55, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0.55, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: 0.55, w: 0), "inputBiasVector": CIVector(x: 0.45, y: 0.45, z: 0.45, w: 0),
        ])
        let innerSmall = CGRect(x: (pad * sx).rounded(), y: (pad * sy).rounded(),
                                width: max(1, (size.width * sx).rounded()), height: max(1, (size.height * sy).rounded()))
            .intersection(smallFull)
        guard innerSmall.width >= 1, innerSmall.height >= 1,
              let frostCG = MarkPainter.ci.createCGImage(frost, from: innerSmall) else { return }

        // 1. Draw frosted backdrop clipped directly to the letters' alpha mask at `alpha`.
        c.saveGState()
        c.setAlpha(CGFloat(alpha))
        c.translateBy(x: rr.minX, y: rr.maxY)
        c.scaleBy(x: 1, y: -1)
        let local = CGRect(origin: .zero, size: rr.size)
        c.clip(to: local, mask: mask)
        c.interpolationQuality = .low
        c.draw(frostCG, in: local)
        c.restoreGState()

        // 2. Draw cached 1px white inner edge over the frosted letters.
        let ew = Int(size.width.rounded()), eh = Int(size.height.rounded())
        if let edgeCG = MarkRenderCache.cachedGlassEdge(for: mask, w: ew, h: eh, compute: {
            let inner = CGRect(x: 0, y: 0, width: size.width, height: size.height)
            let padded = inner.insetBy(dx: -2, dy: -2)
            let clear = CIImage(color: .clear).cropped(to: padded)
            let shapeImg = CIImage(cgImage: mask)
                .transformed(by: CGAffineTransform(scaleX: size.width / CGFloat(mask.width), y: size.height / CGFloat(mask.height)))
            let a = CIVector(x: 0, y: 0, z: 0, w: 1)
            let shapeGrey = shapeImg.composited(over: clear).cropped(to: padded).applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": a, "inputGVector": a, "inputBVector": a,
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])
            let shrunk = shapeGrey.applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: 1]).cropped(to: padded)
            let edgeMask = shapeGrey.applyingFilter("CISubtractBlendMode", parameters: [kCIInputBackgroundImageKey: shrunk])
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0.4, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0.4, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0.4, w: 0),
                ])
            let edge = CIImage(color: .white).cropped(to: inner).applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: inner), kCIInputMaskImageKey: edgeMask,
            ])
            return MarkPainter.ci.createCGImage(edge, from: inner)
        }) {
            UIImage(cgImage: edgeCG).draw(in: rr, blendMode: .normal, alpha: CGFloat(alpha))
        }
    }

    // MARK: the photo's color (theme_color in the tool)

    /// The photo's telling color: six clusters of a 64×64 copy; the most colorful one that covers at least 5%.
    static func photoColor(_ photo: CGImage) -> UIColor {
        guard let px = MarkPixels.rgba(photo, size: CGSize(width: 64, height: 64), quality: .low) else { return .gray }
        let n = 64 * 64
        var pts = [SIMD3<Double>](repeating: .zero, count: n)
        px.withUnsafeBufferPointer { pb in
            pts.withUnsafeMutableBufferPointer { ptb in
                for i in 0..<n {
                    let o = i &* 4
                    ptb[i] = SIMD3(Double(pb[o]), Double(pb[o &+ 1]), Double(pb[o &+ 2]))
                }
            }
        }
        var centers = (0..<6).map { pts[($0 * 683 + 101) % n] }
        var counts = [Int](repeating: 0, count: 6)
        pts.withUnsafeBufferPointer { ptb in
            for _ in 0..<12 {
                var sums = [SIMD3<Double>](repeating: .zero, count: 6)
                for k in 0..<6 { counts[k] = 0 }
                for i in 0..<n {
                    let p = ptb[i]
                    var best = 0, bd = Double.infinity
                    for k in 0..<6 {
                        let v = p - centers[k]
                        let dd = (v * v).sum()
                        if dd < bd { bd = dd; best = k }
                    }
                    sums[best] += p
                    counts[best] &+= 1
                }
                for k in 0..<6 where counts[k] > 0 {
                    centers[k] = sums[k] / Double(counts[k])
                }
            }
        }
        var best = centers[0], score = -1.0
        for k in 0..<6 {
            let share = Double(counts[k]) / Double(n)
            guard share >= 0.05 else { continue }
            let mx = centers[k].max() / 255, mn = centers[k].min() / 255
            let sc = (mx - mn) / (mx + 1e-6) * share.squareRoot()
            if sc > score { best = centers[k]; score = sc }
        }
        return UIColor(red: best.x / 255, green: best.y / 255, blue: best.z / 255, alpha: 1)
    }

    static func mix(_ c: UIColor, _ t: UIColor, _ k: CGFloat) -> UIColor {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        var tr: CGFloat = 0, tg: CGFloat = 0, tb: CGFloat = 0, ta: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        t.getRed(&tr, green: &tg, blue: &tb, alpha: &ta)
        return UIColor(red: r + (tr - r) * k, green: g + (tg - g) * k, blue: b + (tb - b) * k, alpha: 1)
    }
}

/// A small seeded generator, so the metal's grain is the same every time.
struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func gauss() -> Double {
        let u = max(unit(), 1e-12), v = unit()
        return (-2 * log(u)).squareRoot() * cos(2 * .pi * v)
    }
}

extension MarkPainter {
    /// Busyness of the photo in a rect (unit coordinates of the photo): the mean gradient of a grey copy.
    static func busyness(_ gray: [Double], _ w: Int, _ h: Int, _ r: CGRect) -> Double {
        let x0 = max(0, min(w - 2, Int(r.minX * CGFloat(w)))), y0 = max(0, min(h - 2, Int(r.minY * CGFloat(h))))
        let x1 = max(x0 + 2, min(w, Int(r.maxX * CGFloat(w)))), y1 = max(y0 + 2, min(h, Int(r.maxY * CGFloat(h))))
        var sum = 0.0, n = 0
        gray.withUnsafeBufferPointer { gb in
            for y in y0..<y1 {
                let ym = max(y0, y - 1), yp = min(y1 - 1, y + 1)
                let invDy = 1.0 / Double(max(1, yp - ym))
                let row = y &* w, rowM = ym &* w, rowP = yp &* w
                for x in x0..<x1 {
                    let xm = max(x0, x - 1), xp = min(x1 - 1, x + 1)
                    let gx = (gb[row &+ xp] - gb[row &+ xm]) / Double(max(1, xp - xm))
                    let gy = (gb[rowP &+ x] - gb[rowM &+ x]) * invDy
                    sum += (gx * gx + gy * gy).squareRoot()
                    n &+= 1
                }
            }
        }
        return n > 0 ? sum / Double(n) : 0
    }

    private static let u8Norm: [Double] = (0..<256).map { Double($0) / 255.0 }

    /// A grey copy of the photo at most 512 pixels long, values 0…1. Cached per photo for live preview drags.
    /// Renders directly into 8-bit grayscale with bilinear downscale (4x less RAM and ~3x faster on 4K–6K photos).
    static func gray(_ photo: CGImage) -> (px: [Double], w: Int, h: Int)? {
        MarkRenderCache.cachedGray(for: photo) {
            let k = min(1, 512 / CGFloat(max(photo.width, photo.height)))
            let w = max(2, Int(CGFloat(photo.width) * k)), h = max(2, Int(CGFloat(photo.height) * k))
            let count = w * h
            var raw = [UInt8](repeating: 0, count: count)
            let ok = raw.withUnsafeMutableBytes { p -> Bool in
                guard let c = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                        space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
                c.interpolationQuality = .low
                c.draw(photo, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            guard ok else { return nil }
            let g = [Double](unsafeUninitializedCapacity: count) { gb, initCount in
                raw.withUnsafeBufferPointer { rb in
                    Self.u8Norm.withUnsafeBufferPointer { lut in
                        for i in 0..<count {
                            gb[i] = lut[Int(rb[i])]
                        }
                    }
                }
                initCount = count
            }
            return (g, w, h)
        }
    }
}
