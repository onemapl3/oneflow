import CoreImage
import UIKit

struct MarkEffects: Codable, Hashable {
    var shadow: Shadow?
    var stroke: Stroke?
    /// 背景: a plate behind the mark.
    var plate: Plate?

    static let auto = "auto"

    /// What each 0…1 setting reaches at its end, in the mark's ink unit.
    static let maxSpread = 0.25, maxBlur = 0.25, maxDistance = 0.5, maxStroke = 0.15, maxPadding = 0.8

    var isEmpty: Bool { shadow == nil && stroke == nil && plate == nil }

    init() {}

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        shadow = try? c.decodeIfPresent(Shadow.self, forKey: .shadow)
        stroke = try? c.decodeIfPresent(Stroke.self, forKey: .stroke)
        plate = try? c.decodeIfPresent(Plate.self, forKey: .plate)
    }

    private enum CodingKeys: String, CodingKey { case shadow, stroke, plate }

    /// A drop shadow (or, at no distance, a glow) under the mark and its outline.
    struct Shadow: Codable, Hashable, MarkEffectPart {
        var color = MarkEffects.auto
        var opacity = 0.85
        /// 粗细: how far it spreads round the letters before it softens, 0…1.
        var spread = 0.15
        /// 模糊, 0…1.
        var blur = 0.3
        /// 距离, 0…1.
        var distance = 0.08
        /// 角度: the way it falls, in degrees counterclockwise from the right (-90 is straight down).
        var angle = -60.0

        init() {}

        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            let def = Shadow()
            color = (try? c.decodeIfPresent(String.self, forKey: .color)) ?? def.color
            opacity = (try? c.decodeIfPresent(Double.self, forKey: .opacity)) ?? def.opacity
            spread = (try? c.decodeIfPresent(Double.self, forKey: .spread)) ?? def.spread
            blur = (try? c.decodeIfPresent(Double.self, forKey: .blur)) ?? def.blur
            distance = (try? c.decodeIfPresent(Double.self, forKey: .distance)) ?? def.distance
            angle = (try? c.decodeIfPresent(Double.self, forKey: .angle)) ?? def.angle
        }

        private enum CodingKeys: String, CodingKey { case color, opacity, spread, blur, distance, angle }
    }

    /// An outline round the letters (outside them, so letters that are not solid do not show it through).
    struct Stroke: Codable, Hashable, MarkEffectPart {
        var color = MarkEffects.auto
        /// 粗细, 0…1. Thin to start: one width goes round a kit's small second line too.
        var width = 0.15
        var opacity = 1.0

        init() {}

        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            let def = Stroke()
            color = (try? c.decodeIfPresent(String.self, forKey: .color)) ?? def.color
            width = (try? c.decodeIfPresent(Double.self, forKey: .width)) ?? def.width
            opacity = (try? c.decodeIfPresent(Double.self, forKey: .opacity)) ?? def.opacity
        }

        private enum CodingKeys: String, CodingKey { case color, width, opacity }
    }

    /// A plate behind the mark, round what it inks.
    struct Plate: Codable, Hashable, MarkEffectPart {
        var color = MarkEffects.auto
        var opacity = 0.5
        /// 圆角, 0…1 (1: round ends).
        var radius = 0.35
        /// 边距, 0…1.
        var padding = 0.4

        init() {}

        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: CodingKeys.self)
            let def = Plate()
            color = (try? c.decodeIfPresent(String.self, forKey: .color)) ?? def.color
            opacity = (try? c.decodeIfPresent(Double.self, forKey: .opacity)) ?? def.opacity
            radius = (try? c.decodeIfPresent(Double.self, forKey: .radius)) ?? def.radius
            padding = (try? c.decodeIfPresent(Double.self, forKey: .padding)) ?? def.padding
        }

        private enum CodingKeys: String, CodingKey { case color, opacity, radius, padding }
    }

    /// The color for 自动: black round light letters, white round dark ones.
    static func against(_ letters: Double) -> UIColor { letters > 0.45 ? .black : .white }

    /// A color as set ("auto" or "#RRGGBB"), for letters this light.
    static func color(_ spec: String, letters: Double) -> UIColor {
        spec == auto ? against(letters) : UIColor(hex: spec)
    }

    /// How light a color reads (0…1), the way the ink of a picture and the photo under a mark are read
    /// (`MarkPainter.lum`), so one color is judged alike wherever it comes from.
    static func luminance(_ color: UIColor) -> Double {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        func byte(_ v: CGFloat) -> UInt8 { UInt8((min(max(v, 0), 1) * 255).rounded()) }
        return MarkPainter.lum(byte(r), byte(g), byte(b))
    }

    /// The outline is on (a 0% one is none: it does not widen the shadow either).
    var outlines: Bool { stroke.map { $0.opacity > 0 && $0.width > 0 } ?? false }
    /// The shadow is on.
    var shades: Bool { shadow.map { $0.opacity > 0 } ?? false }
    /// The plate is on.
    var plates: Bool { plate.map { $0.opacity > 0 } ?? false }

    /// The plate round `ink` (the ink's smaller side is the unit): the padding round it, a little more at the sides,
    /// like a label.
    func plateRect(ink: CGRect) -> CGRect? {
        guard let p = plate else { return nil }
        let pad = CGFloat(max(0, p.padding) * MarkEffects.maxPadding) * max(0.0001, min(ink.width, ink.height))
        return ink.insetBy(dx: -pad * 1.3, dy: -pad)
    }

    /// How far the plate and the outline reach out of `rect` for a mark that inks `ink` of it (unit square, top down),
    /// in rect's units; the layout keeps them on the photo (a shadow may run off it, as shadows do).
    func outset(of rect: CGRect, ink: CGRect) -> UIEdgeInsets {
        let inked = CGRect(x: rect.minX + ink.minX * rect.width, y: rect.minY + ink.minY * rect.height,
                           width: ink.width * rect.width, height: ink.height * rect.height)
        let u = max(0.0001, min(inked.width, inked.height))
        var outer = inked
        if outlines, let s = stroke {
            let r = CGFloat(min(1, s.width) * MarkEffects.maxStroke) * u
            outer = outer.union(inked.insetBy(dx: -r, dy: -r))
        }
        if plates, let box = plateRect(ink: inked) { outer = outer.union(box) }
        return UIEdgeInsets(top: max(0, rect.minY - outer.minY), left: max(0, rect.minX - outer.minX),
                            bottom: max(0, outer.maxY - rect.maxY), right: max(0, outer.maxX - rect.maxX))
    }
}

/// 阴影, 描边 and 背景 alike: off until a color is picked; the color is what the editor's chips set.
protocol MarkEffectPart: Hashable {
    init()
    var color: String { get set }
}

/// One mark's effects in one render: where the mark inks and how light that ink is, and the drawing. The renderer puts
/// the plate down first, then the shadow and the outline, then the mark itself on top.
struct MarkEffectsLayer {
    let effects: MarkEffects
    /// The mark's shape (its alpha; its colors are not used).
    let shape: CGImage
    /// Where the mark is drawn, in the context's user space.
    let rect: CGRect
    /// Where it inks inside `rect`, in user space.
    let ink: CGRect
    /// How light its own ink is (0…1), for 自动 when the mark keeps its colors.
    let luminance: Double

    private static var ci: CIContext { MarkRenderCache.ci }
    /// Most pixels the shadow and outline are worked out on. A bigger area (a mark filling a 6000-pixel photo, the
    /// shadow at its widest) is worked out smaller and drawn up: at that size it is soft anyway, and memory stays put.
    static let budget: CGFloat = 4_000_000
    /// The widest the outline or the shadow's spread is grown by in one go, in working pixels (wider: worked out smaller).
    static let widestGrowth: CGFloat = 128

    /// Nil with no effects, or nothing inked.
    init?(_ effects: MarkEffects?, shape: CGImage, rect: CGRect) {
        guard let effects, !effects.isEmpty, rect.width > 0, rect.height > 0,
              let m = MarkEffectsLayer.measure(shape) else { return nil }
        self.effects = effects
        self.shape = shape
        self.rect = rect
        ink = CGRect(x: rect.minX + m.ink.minX * rect.width, y: rect.minY + m.ink.minY * rect.height,
                     width: m.ink.width * rect.width, height: m.ink.height * rect.height)
        luminance = m.luminance
    }

    /// The ink unit every size is a fraction of, in user space.
    var unit: CGFloat { max(0.0001, min(ink.width, ink.height)) }

    /// The plate's rect.
    var plateRect: CGRect? { effects.plateRect(ink: ink) }

    /// The plate is under all of the ink: round corners with little padding leave the ink's corners on the photo, and
    /// then 自动 does not take the plate for the letters' ground.
    var plateCoversInk: Bool {
        guard let p = effects.plate, let box = plateRect else { return false }
        let r = CGFloat(max(0, min(1, p.radius))) * min(box.width, box.height) / 2 * 1.05
        func inside(_ q: CGPoint) -> Bool {
            let cx = min(max(q.x, box.minX + r), box.maxX - r), cy = min(max(q.y, box.minY + r), box.maxY - r)
            return box.insetBy(dx: -0.5, dy: -0.5).contains(q) && hypot(q.x - cx, q.y - cy) <= r + 0.5
        }
        return [CGPoint(x: ink.minX, y: ink.minY), CGPoint(x: ink.maxX, y: ink.minY),
                CGPoint(x: ink.minX, y: ink.maxY), CGPoint(x: ink.maxX, y: ink.maxY)].allSatisfy(inside)
    }

    /// Where the inked mark is in `shape` (unit square, top down) and the mean luminance of its ink, read off a copy at
    /// most 256 pixels long. Cached by CGImage identity so batch renders and live previews measure each mark once.
    static func measure(_ img: CGImage) -> (ink: CGRect, luminance: Double)? {
        MarkRenderCache.cachedMeasure(for: img) {
            let k = min(1, 256 / CGFloat(max(img.width, img.height, 1)))
            let w = max(1, Int((CGFloat(img.width) * k).rounded())), h = max(1, Int((CGFloat(img.height) * k).rounded()))
            guard let px = MarkPixels.rgba(img, size: CGSize(width: w, height: h)) else { return nil }
            var x0 = w, y0 = h, x1 = -1, y1 = -1
            var lum = 0.0, weight = 0.0
            px.withUnsafeBufferPointer { pb in
                for y in 0..<h {
                    let row = y &* w
                    for x in 0..<w {
                        let i = (row &+ x) &* 4
                        let a = pb[i &+ 3]
                        guard a > 10 else { continue }
                        if x < x0 { x0 = x }; if x > x1 { x1 = x }
                        if y < y0 { y0 = y }; if y > y1 { y1 = y }
                        let af = Double(a) / 255.0
                        let invA = 1.0 / af
                        let r = UInt8(min(255.0, (Double(pb[i]) * invA).rounded()))
                        let g = UInt8(min(255.0, (Double(pb[i &+ 1]) * invA).rounded()))
                        let b = UInt8(min(255.0, (Double(pb[i &+ 2]) * invA).rounded()))
                        lum += MarkPainter.lum(r, g, b) * af
                        weight += af
                    }
                }
            }
            guard x1 >= x0, y1 >= y0 else { return nil }
            let ink = CGRect(x: CGFloat(x0) / CGFloat(w), y: CGFloat(y0) / CGFloat(h),
                             width: CGFloat(x1 - x0 + 1) / CGFloat(w), height: CGFloat(y1 - y0 + 1) / CGFloat(h))
            return (ink, weight > 0 ? lum / weight : 1)
        }
    }

    /// 背景, at `alpha` (its opacity times the mark's).
    func drawPlate(_ c: CGContext, color: UIColor, alpha: CGFloat) {
        guard let p = effects.plate, let box = plateRect, alpha > 0 else { return }
        let radius = CGFloat(max(0, min(1, p.radius))) * min(box.width, box.height) / 2
        c.saveGState()
        c.setFillColor(color.withAlphaComponent(alpha).cgColor)
        c.addPath(UIBezierPath(roundedRect: box, cornerRadius: radius).cgPath)
        c.fillPath()
        c.restoreGState()
    }

    /// 阴影 and 描边, under where the mark is about to be drawn. `alpha` is the mark's opacity; `letters` how light the
    /// letters are drawn, for 自动.
    func drawUnder(_ c: CGContext, alpha: CGFloat, letters: Double) {
        let outlines = effects.outlines, shades = effects.shades
        guard outlines || shades, alpha > 0 else { return }
        let toDevice = c.userSpaceToDeviceSpaceTransform
        // Device space may be y-up (d < 0, e.g. IOSurface / flipped CGBitmapContext) or y-down (d > 0, e.g. 8-bit standard renderer).
        let deviceYUp = toDevice.d < 0
        let d = rect.applying(toDevice)
        let k = d.width / rect.width
        guard k > 0, d.width >= 1, d.height >= 1 else { return }
        let u = unit * k
        let strokeR = outlines ? CGFloat(min(1, effects.stroke?.width ?? 0) * MarkEffects.maxStroke) * u : 0
        var spread: CGFloat = 0, sigma: CGFloat = 0, dx: CGFloat = 0, dy: CGFloat = 0
        if shades, let s = effects.shadow {
            spread = CGFloat(max(0, min(1, s.spread)) * MarkEffects.maxSpread) * u
            sigma = CGFloat(max(0, min(1, s.blur)) * MarkEffects.maxBlur) * u
            let dist = CGFloat(max(0, min(1, s.distance)) * MarkEffects.maxDistance) * u
            let a = CGFloat(s.angle) * .pi / 180
            dx = dist * cos(a)
            dy = dist * sin(a)
        }
        // How far it all reaches on each side, and the part of that the picture shows: nothing is worked out for
        // what would fall off it.
        let reach = shades ? strokeR + spread + 3 * sigma : 0
        let left = max(strokeR, reach + max(0, -dx)) + 2, right = max(strokeR, reach + max(0, dx)) + 2
        let below = max(strokeR, reach + max(0, -dy)) + 2, above = max(strokeR, reach + max(0, dy)) + 2
        let region = CGRect(x: d.minX - left,
                            y: deviceYUp ? d.minY - below : d.minY - above,
                            width: d.width + left + right,
                            height: d.height + below + above)
        let shown = region.intersection(c.boundingBoxOfClipPath.applying(toDevice))
        guard !shown.isNull, shown.width >= 1, shown.height >= 1 else { return }
        let s = min(1, (MarkEffectsLayer.budget / (shown.width * shown.height)).squareRoot(),
                    MarkEffectsLayer.widestGrowth / max(strokeR, spread, 1))
        // Working space is always CoreImage y-up, device pixels times `s`, from the region's bottom-left corner.
        func work(_ r: CGRect) -> CGRect {
            let y = deviceYUp ? (r.minY - region.minY) : (region.maxY - r.maxY)
            return CGRect(x: (r.minX - region.minX) * s, y: y * s, width: r.width * s, height: r.height * s)
        }
        let full = CGRect(x: 0, y: 0, width: region.width * s, height: region.height * s)
        let crop = work(shown).integral.intersection(full)
        guard crop.width >= 1, crop.height >= 1 else { return }
        let place = work(d)
        let cacheKey = MarkRenderCache.EffectsCacheKey(
            shapeID: ObjectIdentifier(shape),
            effects: effects,
            lettersBin: letters > 0.45 ? 1 : 0,
            workW: Int(place.width.rounded()),
            workH: Int(place.height.rounded()),
            fullW: Int(full.width.rounded()),
            fullH: Int(full.height.rounded()),
            cropX: Int(crop.minX),
            cropY: Int(crop.minY),
            cropW: Int(crop.width),
            cropH: Int(crop.height)
        )
        let cg = MarkRenderCache.cachedEffect(shape: shape, key: cacheKey) {
            let clear = CIImage(color: .clear).cropped(to: full)
            // The mark at its size, shrunk with a proper filter (a signature's canvas is often several times the size it is
            // drawn at), so the outline traced from it is as smooth as the letters.
            let sx = place.width / CGFloat(shape.width), sy = place.height / CGFloat(shape.height)
            var sized = CIImage(cgImage: shape)
            if sx < 0.75 || sy < 0.75 {
                sized = sized.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: sy, kCIInputAspectRatioKey: sx / sy])
            } else {
                sized = sized.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            }
            let mark = sized.transformed(by: CGAffineTransform(translationX: place.minX - sized.extent.minX, y: place.minY - sized.extent.minY))
                .composited(over: clear)
            // What the mark covers: its own alpha at the edges (their antialiasing), but solid inside, even where a picture
            // is all but clear, so the shadow and the outline do not show through it.
            let solid = mark.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: 64)])
                .applyingFilter("CIColorClamp", parameters: ["inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
                                                             "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)])
            let inside = solid.applyingFilter("CIMorphologyMinimum", parameters: [kCIInputRadiusKey: 1.5]).cropped(to: full)
            let covered = mark.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: inside]).cropped(to: full)
            // What casts the shadow: the mark and its outline.
            var outline = covered
            var out = clear
            if outlines, let st = effects.stroke {
                outline = MarkEffectsLayer.grown(covered, by: strokeR * s, in: full)
                let ring = outline.applyingFilter("CISourceOutCompositing", parameters: [kCIInputBackgroundImageKey: covered])
                out = MarkEffectsLayer.colored(ring, MarkEffects.color(st.color, letters: letters), CGFloat(min(1, st.opacity)), in: full)
            }
            if shades, let sh = effects.shadow {
                var m = MarkEffectsLayer.grown(outline, by: spread * s, in: full)
                let blurSigma = sigma * s
                if blurSigma >= 8 {
                    let down: CGFloat = 0.5
                    let smallFull = CGRect(x: 0, y: 0, width: max(1, (full.width * down).rounded()), height: max(1, (full.height * down).rounded()))
                    m = m.transformed(by: CGAffineTransform(scaleX: down, y: down))
                        .applyingGaussianBlur(sigma: Double(blurSigma * down))
                        .cropped(to: smallFull)
                        .transformed(by: CGAffineTransform(scaleX: full.width / smallFull.width, y: full.height / smallFull.height))
                        .cropped(to: full)
                } else if blurSigma > 0.05 {
                    m = m.applyingGaussianBlur(sigma: Double(blurSigma)).cropped(to: full)
                }
                m = m.transformed(by: CGAffineTransform(translationX: dx * s, y: dy * s)).cropped(to: full)
                // Not under the mark.
                m = m.applyingFilter("CISourceOutCompositing", parameters: [kCIInputBackgroundImageKey: outline])
                let shade = MarkEffectsLayer.colored(m, MarkEffects.color(sh.color, letters: letters), CGFloat(min(1, sh.opacity)), in: full)
                out = out.composited(over: shade)
            }
            return MarkEffectsLayer.ci.createCGImage(out.cropped(to: full), from: crop)
        }
        guard let cg else { return }
        let deviceY = deviceYUp ? (region.minY + crop.minY / s) : (region.maxY - crop.maxY / s)
        let device = CGRect(x: region.minX + crop.minX / s, y: deviceY, width: crop.width / s, height: crop.height / s)
        UIImage(cgImage: cg).draw(in: device.applying(toDevice.inverted()), blendMode: .normal, alpha: alpha)
    }

    /// The shape grown by `r` pixels all round; between whole pixels the two nearest are blended on small previews,
    /// so a slider moves it smoothly even at small sizes.
    private static func grown(_ img: CIImage, by r: CGFloat, in full: CGRect) -> CIImage {
        guard r > 0.01 else { return img }
        func at(_ r: CGFloat) -> CIImage {
            r < 0.5 ? img : img.applyingFilter("CIMorphologyMaximum", parameters: [kCIInputRadiusKey: r]).cropped(to: full)
        }
        if r >= 4 { return at(r.rounded()).cropped(to: full) }
        let lower = floor(r)
        let frac = r - lower
        if frac < 0.02 { return at(lower).cropped(to: full) }
        if frac > 0.98 { return at(lower + 1).cropped(to: full) }
        let out = at(lower).applyingFilter("CIDissolveTransition", parameters: [kCIInputTargetImageKey: at(lower + 1), kCIInputTimeKey: frac])
        return out.cropped(to: full)
    }

    /// `color` wherever `mask` is opaque, at `alpha`.
    private static func colored(_ mask: CIImage, _ color: UIColor, _ alpha: CGFloat, in full: CGRect) -> CIImage {
        let m = mask.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: alpha)])
        return CIImage(color: CIColor(color: color)).cropped(to: full).applyingFilter("CIBlendWithAlphaMask", parameters: [
            kCIInputBackgroundImageKey: CIImage(color: .clear).cropped(to: full), kCIInputMaskImageKey: m,
        ])
    }
}

extension MarkStats {
    /// What is under the letters once a plate of luminance `lum` at `alpha` covers it.
    func under(_ lum: Double, _ alpha: Double) -> MarkStats {
        let a = max(0, min(1, alpha))
        return MarkStats(mean: mean * (1 - a) + lum * a, std: std * (1 - a), p90: p90 * (1 - a) + lum * a)
    }
}
