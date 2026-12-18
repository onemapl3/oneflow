import CoreImage
import UIKit

/// Draws a collection style around one photo.
///
/// Every template is laid out in reference units around the photo (its long edge = 1000), as a "card".
/// The card is then scaled onto the canvas: 原比例 gives the card itself at the requested long edge; a fixed
/// canvas centers the card and fills the rest with the template's own background (the blur for 毛玻璃).
/// Templates that fill the canvas (无边框, 签名水印, 复古日期) crop the photo to the canvas instead and lay their
/// marks out on what stays visible. Type is sized from the photo, so it scales with the canvas, and text that
/// would not fit is shrunk, never clipped.
enum FrameRenderer {
    struct Result {
        let image: UIImage
        /// Every text and mark drawn, in output pixels.
        let textBoxes: [CGRect]
        let orientation: MarkOrientation
        let signatureRect: CGRect?
        /// Where the photo shows (a template may crop it).
        let photoRect: CGRect
        /// The whole photo as drawn, the part cropped away included.
        let drawnRect: CGRect
        var size: CGSize { image.size }
    }

    /// `photo` is already cropped, rotated (and adjusted).
    static func render(photo: CGImage, style: FrameStyle, info: PhotoInfo, canvas: CanvasSpec, signature: SignatureSettings,
                       reference: CGImage? = nil) -> UIImage {
        renderWithReport(photo: photo, style: style, info: info, canvas: canvas, signature: signature, reference: reference).image
    }

    /// Computes exact `(out, drawnRect)` geometry for `Output.renderFull` without rasterizing a probe image,
    /// running `MarkPlan.calmest`, blurring the background, or drawing any marks.
    static func measureLayout(photoSize rawSize: CGSize, style: FrameStyle, info: PhotoInfo, canvas: CanvasSpec) -> (out: CGSize, drawnRect: CGRect) {
        let photoRatio = rawSize.width / max(rawSize.height, 1)
        let orientation = MarkOrientation(ratio: photoRatio)
        let style = style.positioned(for: orientation)
        let fields = FrameFields.resolve(info, style)
        let ref = 1000 / max(rawSize.width, rawSize.height, 1)
        let photoSize = CGSize(width: rawSize.width * ref, height: rawSize.height * ref)
        let card: Card
        let out: CGSize
        let scale: CGFloat
        var offset = CGPoint.zero
        if style.template.fillsCanvas, let fixed = canvas.size {
            let k = 1000 / max(fixed.width, fixed.height)
            card = layout(photoSize: photoSize, style: style, fields: fields, visible: CGSize(width: fixed.width * k, height: fixed.height * k), signAspect: 900 / 260)
            out = fixed
            scale = fixed.width / card.size.width
        } else {
            card = layout(photoSize: photoSize, style: style, fields: fields, visible: nil, signAspect: 900 / 260)
            if let fixed = canvas.size {
                out = fixed
                let pad = card.outerPad * min(fixed.width, fixed.height)
                let avail = CGSize(width: fixed.width - 2 * pad, height: fixed.height - 2 * pad)
                scale = min(avail.width / card.size.width, avail.height / card.size.height)
                offset = CGPoint(x: (fixed.width - card.size.width * scale) / 2, y: (fixed.height - card.size.height * scale) / 2)
            } else {
                scale = canvas.px / max(card.size.width, card.size.height)
                out = CGSize(width: (card.size.width * scale).rounded(), height: (card.size.height * scale).rounded())
            }
        }
        let toOut = CGAffineTransform(translationX: offset.x, y: offset.y).scaledBy(x: scale, y: scale)
        return (out, card.photo.applying(toOut))
    }

    /// The output size for a photo of this shape (exact for fixed canvases).
    static func outputSize(photoSize: CGSize, style: FrameStyle, info: PhotoInfo, canvas: CanvasSpec) -> CGSize {
        if let s = canvas.size { return s }
        let card = layout(photoSize: photoSize, style: style, fields: FrameFields.resolve(info, style), visible: nil, signAspect: 900 / 260)
        let k = canvas.px / max(card.size.width, card.size.height)
        return CGSize(width: (card.size.width * k).rounded(), height: (card.size.height * k).rounded())
    }

    /// `reference`: what the colors the style takes from the photo (取色边框, a mark painted from what is under it) are read
    /// from, when the photo drawn is one frame of a Live Photo's video: the same picture for every frame, so none of
    /// them flickers.
    static func renderWithReport(photo: CGImage, style: FrameStyle, info: PhotoInfo, canvas: CanvasSpec, signature: SignatureSettings,
                                 reference: CGImage? = nil) -> Result {
        let photoRatio = CGFloat(photo.width) / CGFloat(photo.height)
        let orientation = MarkOrientation(ratio: photoRatio)
        var style = style.positioned(for: orientation)
        // The signature this watermark draws (its own source; older styles: the app's settings).
        let signature = signature.resolved(for: style.signatureSource)
        // A camera brand watermark is the camera read from the photo; with nothing to say it is left out.
        var brandImage: UIImage?
        if let src = style.signatureSource, src.kind == .brand, style.sign || style.template == .signature {
            brandImage = BrandWatermark.image(BrandLayout(rawValue: src.id) ?? .logo, style: style, info: info)
            if brandImage == nil {
                style.sign = false
                if style.template == .signature { style.template = .none }
            }
        } else if style.sign || style.template == .signature, Signature.blank(signature) {
            // No name typed (a new install has none) and no kit or picture: likewise left out, the frame as without it.
            style.sign = false
            if style.template == .signature { style.template = .none }
        }
        let fields = FrameFields.resolve(info, style)
        let sigImage = brandImage ?? Signature.image(signature, tracking: style.wordTracking ?? 0, weight: style.wordWeight ?? 0, fullInk: style.markAutoOpacity == false)
        // A picture mark keeps its own colors; only the text signature is inked to suit the border.
        let recolor = brandImage == nil && Signature.mark(signature) == nil
        // A 水印套件, or a picture or text given a look, is painted from what is under it (MarkPainter).
        let plan = MarkPlan.make(style: style, signature: signature, info: info, photo: reference ?? photo, picture: brandImage)
        let sigAspect = plan?.aspect ?? sigImage.size.width / max(sigImage.size.height, 1)
        let widthScale = plan?.fit?.trackingWidthScale ?? (recolor ? sigImage.size.width / Signature.textCanvas.width : 1)
        if let place = plan?.place { style.signPlace = place }
        if style.signCenter != nil { style.signPlace = .center }
        let ref = 1000 / CGFloat(max(photo.width, photo.height, 1))
        let photoSize = CGSize(width: CGFloat(photo.width) * ref, height: CGFloat(photo.height) * ref)
        let tint = style.autoBg ? paletteColor(reference ?? photo) : nil

        // Card geometry.
        var card: Card
        let out: CGSize
        let scale: CGFloat
        var offset = CGPoint.zero
        if style.template.fillsCanvas, let fixed = canvas.size {
            let k = 1000 / max(fixed.width, fixed.height)
            card = layout(photoSize: photoSize, style: style, fields: fields, visible: CGSize(width: fixed.width * k, height: fixed.height * k), signAspect: sigAspect, tint: tint, signFit: plan?.fit, trackingWidthScale: widthScale)
            out = fixed
            scale = fixed.width / card.size.width
        } else {
            card = layout(photoSize: photoSize, style: style, fields: fields, visible: nil, signAspect: sigAspect, tint: tint, signFit: plan?.fit, trackingWidthScale: widthScale)
            if let fixed = canvas.size {
                out = fixed
                let pad = card.outerPad * min(fixed.width, fixed.height)
                let avail = CGSize(width: fixed.width - 2 * pad, height: fixed.height - 2 * pad)
                scale = min(avail.width / card.size.width, avail.height / card.size.height)
                offset = CGPoint(x: (fixed.width - card.size.width * scale) / 2, y: (fixed.height - card.size.height * scale) / 2)
            } else {
                scale = canvas.px / max(card.size.width, card.size.height)
                out = CGSize(width: (card.size.width * scale).rounded(), height: (card.size.height * scale).rounded())
            }
        }

        let toOut = CGAffineTransform(translationX: offset.x, y: offset.y).scaledBy(x: scale, y: scale)
        var signatureRect: CGRect?
        // Where the watermark's 背景 and 描边 reach beyond it, kept on the photo like the mark itself.
        let reach: (effects: MarkEffects, ink: CGRect)? = style.markEffects.flatMap { fx in
            guard fx.plates || fx.outlines, let shape = plan?.shape ?? sigImage.cgImage, let m = MarkEffectsLayer.measure(shape) else { return nil }
            return (fx, m.ink)
        }
        for index in card.over.indices {
            guard case .signature(var rect, let alpha, let ink) = card.over[index] else { continue }
            let bounds = CGRect(origin: .zero, size: out).applying(toOut.inverted())
            if let center = style.signCenter {
                rect.origin.x = bounds.minX + min(max(0, center.x * bounds.width - rect.width / 2), max(0, bounds.width - rect.width))
                rect.origin.y = bounds.minY + min(max(0, center.y * bounds.height - rect.height / 2), max(0, bounds.height - rect.height))
            }
            if let reach {
                let vis = (card.photoClip.map { $0.intersection(card.photo) } ?? card.photo).intersection(bounds)
                rect = keeping(rect, outset: reach.effects.outset(of: rect, ink: reach.ink), place: style.signPlace, free: style.signCenter != nil,
                               photo: vis, canvas: bounds)
            }
            card.over[index] = .signature(rect, alpha: alpha, ink: ink)
            signatureRect = rect.applying(toOut)
        }
        var boxes: [CGRect] = []
        for it in card.over + card.under {
            if let b = it.textBounds { boxes.append(b.applying(toOut)) }
        }

        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        fmt.preferredRange = (photo.colorSpace?.isWideGamutRGB == true) ? .automatic : .standard
        let image = UIGraphicsImageRenderer(size: out, format: fmt).image { ctx in
            let c = ctx.cgContext
            c.interpolationQuality = .high
            let full = CGRect(origin: .zero, size: out)
            switch card.canvasFill {
            case .color(let col):
                col.setFill()
                c.fill(full)
            case .blur(let strength, let dim):
                UIColor.black.setFill()
                c.fill(full)
                drawBlur(c, photo: photo, in: full, strength: strength, dim: dim)
            }
            c.saveGState()
            c.concatenate(toOut)
            let cardRect = CGRect(origin: .zero, size: card.size)
            // The card itself (paper, strip, border), with its shadow when it sits on a background.
            if let bg = card.bg {
                c.saveGState()
                if card.cardShadow > 0, canvas.size != nil, !style.template.fillsCanvas {
                    let u = (card.size.width + card.size.height) / 2
                    c.setShadow(offset: CGSize(width: 0, height: 0.006 * u * scale), blur: 0.03 * u * scale * card.cardShadow,
                                color: UIColor(white: 0, alpha: 0.28 * card.cardShadow).cgColor)
                }
                bg.setFill()
                UIBezierPath(roundedRect: cardRect, cornerRadius: card.cardRadius).fill()
                c.restoreGState()
            }
            for it in card.under { draw(it, c, scale: scale, signature: sigImage, recolor: recolor, painter: plan?.painter, effects: style.markEffects) }
            drawPhoto(c, photo: photo, card: card, scale: scale)
            for it in card.over { draw(it, c, scale: scale, signature: sigImage, recolor: recolor, painter: plan?.painter, effects: style.markEffects) }
            c.restoreGState()
        }
        // Where the photo shows (a template may crop it, e.g. 电影宽幅).
        let shown = card.photoClip.map { $0.intersection(card.photo) } ?? card.photo
        return Result(image: image, textBoxes: boxes, orientation: orientation, signatureRect: signatureRect, photoRect: shown.applying(toOut),
                      drawnRect: card.photo.applying(toOut))
    }

    /// A mark moved, and made smaller if it must, so what its effects add round it (`outset`) is all on the picture: a
    /// mark placed on the photo stays on the visible photo `vis`, the margin of a corner or an edge kept to their outer
    /// edge instead of the letters'; one in the border, or dragged anywhere, stays on the `canvas`.
    static func keeping(_ rect: CGRect, outset: UIEdgeInsets, place: SignPlace, free: Bool, photo vis: CGRect, canvas: CGRect) -> CGRect {
        guard outset != .zero else { return rect }
        let onPhoto = !free && rect.intersects(vis)
        let room = onPhoto ? vis : canvas
        var r = rect, o = outset
        let k = min(1, room.width / (r.width + o.left + o.right), room.height / (r.height + o.top + o.bottom))
        if k < 1 {
            r = CGRect(x: r.midX - r.width * k / 2, y: r.midY - r.height * k / 2, width: r.width * k, height: r.height * k)
            o = UIEdgeInsets(top: o.top * k, left: o.left * k, bottom: o.bottom * k, right: o.right * k)
        }
        if onPhoto {
            let cell = place.cell
            if cell.x > 0 { r.origin.x -= o.right } else if cell.x < 0 { r.origin.x += o.left }
            if place.band == nil {
                if cell.y > 0 { r.origin.y -= o.bottom } else if cell.y < 0 { r.origin.y += o.top }
            }
        }
        let outer = CGRect(x: r.minX - o.left, y: r.minY - o.top, width: r.width + o.left + o.right, height: r.height + o.top + o.bottom)
        let dx = min(max(outer.minX, room.minX), room.maxX - outer.width) - outer.minX
        let dy = min(max(outer.minY, room.minY), room.maxY - outer.height) - outer.minY
        return r.offsetBy(dx: dx, dy: dy)
    }

    /// The photo's telling color, softened for a border: saturated pixels count more than grey ones.
    static func paletteColor(_ photo: CGImage) -> UIColor {
        let n = 16
        var px = [UInt8](repeating: 0, count: n * n * 4)
        let ok: Bool = px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(photo, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        guard ok else { return UIColor(white: 0.5, alpha: 1) }
        var r = 0.0, g = 0.0, b = 0.0, w = 0.0
        for i in 0..<(n * n) {
            let R = Double(px[4 * i]) / 255, G = Double(px[4 * i + 1]) / 255, B = Double(px[4 * i + 2]) / 255
            let mx = max(R, G, B), mn = min(R, G, B)
            let sat = mx > 0 ? (mx - mn) / mx : 0
            let weight = sat * sat * (0.25 + mx) + 0.0005
            r += R * weight; g += G * weight; b += B * weight; w += weight
        }
        r /= w; g /= w; b /= w
        // A little greyer, and never so dark or so bright that it reads as black or white.
        let lum = 0.299 * r + 0.587 * g + 0.114 * b
        r = r * 0.85 + lum * 0.15; g = g * 0.85 + lum * 0.15; b = b * 0.85 + lum * 0.15
        if lum < 0.2 { let k = 0.28; r += (1 - r) * k; g += (1 - g) * k; b += (1 - b) * k }
        if lum > 0.86 { let k = 0.12; r *= 1 - k; g *= 1 - k; b *= 1 - k }
        return UIColor(red: r, green: g, blue: b, alpha: 1)
    }

    static func luminance(_ c: UIColor) -> CGFloat {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        return 0.299 * r + 0.587 * g + 0.114 * b
    }

    // MARK: - card model

    enum Fill {
        case color(UIColor)
        /// The photo, enlarged and blurred.
        case blur(CGFloat, dim: CGFloat)
    }

    struct TextRun {
        var str: NSAttributedString
        var size: CGSize
        var center: CGPoint = .zero
        /// Degrees, clockwise.
        var angle: CGFloat = 0
        var glow: UIColor?

        var bounds: CGRect {
            let r = CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
            guard angle != 0 else { return r }
            let t = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: angle * .pi / 180).translatedBy(x: -center.x, y: -center.y)
            return r.applying(t)
        }
    }

    enum Item {
        case rect(CGRect, UIColor)
        case rrect(CGRect, CGFloat, UIColor)
        case stroke(CGRect, CGFloat, UIColor, CGFloat)
        case oval(CGRect, UIColor)
        case path(CGPath, UIColor)
        case text(TextRun)
        case signature(CGRect, alpha: CGFloat, ink: Ink?)
        /// A vertical gradient, top color to bottom color (shade under text on a photo).
        case gradient(CGRect, UIColor, UIColor)

        var textBounds: CGRect? {
            switch self {
            case .text(let t): return t.bounds
            case .signature(let r, _, _): return r
            default: return nil
            }
        }
    }

    struct Card {
        var size: CGSize
        var bg: UIColor?
        var cardRadius: CGFloat = 0
        var cardShadow: CGFloat = 0
        var canvasFill: Fill
        /// Fraction of the fixed canvas's short side kept clear around the card.
        var outerPad: CGFloat = 0
        var photo: CGRect
        /// Visible part of the photo (cover templates crop it).
        var photoClip: CGRect?
        var photoPath: CGPath?
        var radius: CGFloat = 0
        var shadow: CGFloat = 0
        var under: [Item] = []
        var over: [Item] = []
    }

    // MARK: - fonts

    enum Weight { case regular, medium, semibold, bold, heavy }

    static func font(_ choice: FontChoice, _ size: CGFloat, _ w: Weight = .regular) -> UIFont {
        let weight: UIFont.Weight = {
            switch w {
            case .regular: return .regular
            case .medium: return .medium
            case .semibold: return .semibold
            case .bold: return .bold
            case .heavy: return .heavy
            }
        }()
        switch choice {
        case .sans:
            return .systemFont(ofSize: size, weight: weight)
        case .mono:
            return .monospacedSystemFont(ofSize: size, weight: weight)
        case .serif, .rounded:
            let base = UIFont.systemFont(ofSize: size, weight: weight)
            if let d = base.fontDescriptor.withDesign(choice == .serif ? .serif : .rounded) { return UIFont(descriptor: d, size: size) }
            return base
        case .condensed:
            let name = w == .regular || w == .medium ? "AvenirNextCondensed-Medium" : "AvenirNextCondensed-DemiBold"
            return UIFont(name: name, size: size * 1.08) ?? .systemFont(ofSize: size, weight: weight)
        }
    }

    static func edgeFont(_ size: CGFloat) -> UIFont {
        UIFont(name: "DINCondensed-Bold", size: size) ?? UIFont(name: "AvenirNextCondensed-DemiBold", size: size) ?? .systemFont(ofSize: size, weight: .semibold)
    }

    static func handFont(_ size: CGFloat) -> UIFont {
        UIFont(name: "BradleyHandITCTT-Bold", size: size) ?? UIFont(name: "Noteworthy-Bold", size: size) ?? .italicSystemFont(ofSize: size)
    }

    static func lcdFont(_ size: CGFloat) -> UIFont {
        UIFont(name: "DBLCDTempBlack", size: size) ?? .monospacedDigitSystemFont(ofSize: size, weight: .bold)
    }

    static func run(_ s: String, _ font: UIFont, _ color: UIColor, kern: CGFloat = 0) -> TextRun {
        var a: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        if kern != 0 { a[.kern] = kern }
        let str = NSAttributedString(string: s, attributes: a)
        let sz = str.size()
        // Trailing kern adds space after the last letter; take it off so centered text is centered.
        return TextRun(str: str, size: CGSize(width: max(0, sz.width - max(0, kern)), height: sz.height))
    }

    // MARK: - brand

    /// A brand mark as text runs, `h` tall (roughly the cap height x 1.4), left edge at x = 0, centered on y = 0.
    static func brandItems(_ m: BrandMark, height h0: CGFloat, ink: UIColor, darkBg: Bool, style: FrameStyle? = nil) -> (items: [Item], width: CGFloat) {
        let h = h0 * CGFloat(min(max(style?.logoScale ?? 1, 0.5), 2))
        var color = UIColor(hex: m.color)
        switch style?.logoTone ?? .brand {
        case .brand:
            if darkBg {
                let c = rgba(m.color)
                if 0.299 * c.r + 0.587 * c.g + 0.114 * c.b < 0.3 { color = ink }
            }
        case .ink: color = ink
        case .grey: color = darkBg ? UIColor(white: 0.72, alpha: 1) : UIColor(white: 0.45, alpha: 1)
        }
        let fs = h
        switch m.face {
        case .dot:
            let d = h * 1.25
            let f = UIFont(name: "Georgia-BoldItalic", size: d * 0.36) ?? .italicSystemFont(ofSize: d * 0.36)
            var t = run(m.text, f, .white)
            t.center = CGPoint(x: d / 2, y: 0)
            return ([.oval(CGRect(x: 0, y: -d / 2, width: d, height: d), color), .text(t)], d)
        default:
            let f = brandFont(m.face, size: fs)
            var t = run(m.text, f, color, kern: m.kern * fs)
            t.center = CGPoint(x: t.size.width / 2, y: 0)
            return ([.text(t)], t.size.width)
        }
    }

    /// The typeface a brand's wordmark is set in (frames and the brand watermark).
    static func brandFont(_ face: BrandMark.Face, size fs: CGFloat) -> UIFont {
        switch face {
        case .heavy: return .systemFont(ofSize: fs, weight: .heavy)
        case .heavyItalic:
            let b = UIFont.systemFont(ofSize: fs, weight: .black)
            return b.fontDescriptor.withSymbolicTraits([.traitItalic, .traitBold]).map { UIFont(descriptor: $0, size: fs) } ?? b
        case .serifBold:
            let b = UIFont.systemFont(ofSize: fs * 1.05, weight: .bold)
            return b.fontDescriptor.withDesign(.serif).map { UIFont(descriptor: $0, size: fs * 1.05) } ?? b
        case .wide:
            let b = UIFont.systemFont(ofSize: fs, weight: .bold)
            return b.fontDescriptor.withDesign(.serif).map { UIFont(descriptor: $0, size: fs) } ?? b
        default: return .systemFont(ofSize: fs, weight: .medium)
        }
    }

    static func offset(_ items: [Item], dx: CGFloat, dy: CGFloat) -> [Item] {
        items.map { it in
            switch it {
            case .text(var t): t.center.x += dx; t.center.y += dy; return .text(t)
            case .oval(let r, let c): return .oval(r.offsetBy(dx: dx, dy: dy), c)
            case .rect(let r, let c): return .rect(r.offsetBy(dx: dx, dy: dy), c)
            case .rrect(let r, let k, let c): return .rrect(r.offsetBy(dx: dx, dy: dy), k, c)
            case .stroke(let r, let k, let c, let w): return .stroke(r.offsetBy(dx: dx, dy: dy), k, c, w)
            case .signature(let r, let a, let i): return .signature(r.offsetBy(dx: dx, dy: dy), alpha: a, ink: i)
            case .gradient(let r, let a, let b): return .gradient(r.offsetBy(dx: dx, dy: dy), a, b)
            case .path(let p, let c):
                var t = CGAffineTransform(translationX: dx, y: dy)
                return .path(p.copy(using: &t) ?? p, c)
            }
        }
    }

    /// Rotates landscape-strip items into a portrait card `V` wide: (x, y) -> (V - y, x), text turned 90°.
    static func turned(_ items: [Item], V: CGFloat) -> [Item] {
        func r(_ rc: CGRect) -> CGRect { CGRect(x: V - rc.minY - rc.height, y: rc.minX, width: rc.height, height: rc.width) }
        return items.map { it in
            switch it {
            case .text(var t): t.center = CGPoint(x: V - t.center.y, y: t.center.x); t.angle += 90; return .text(t)
            case .oval(let rc, let c): return .oval(r(rc), c)
            case .rect(let rc, let c): return .rect(r(rc), c)
            case .rrect(let rc, let k, let c): return .rrect(r(rc), k, c)
            case .stroke(let rc, let k, let c, let w): return .stroke(r(rc), k, c, w)
            case .signature(let rc, let a, let i): return .signature(rc, alpha: a, ink: i)
            case .gradient(let rc, let a, let b): return .gradient(r(rc), a, b)
            case .path(let p, let c):
                var t = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: V, ty: 0)
                return .path(p.copy(using: &t) ?? p, c)
            }
        }
    }

    // MARK: - layout

    static func layout(photoSize: CGSize, style s: FrameStyle, fields f: FrameFields, visible: CGSize?, signAspect: CGFloat, tint: UIColor? = nil,
                       signFit: SignFit? = nil, trackingWidthScale: CGFloat = 1) -> Card {
        let pw = photoSize.width, ph = photoSize.height
        let ms = (pw + ph) / 2
        // 文字大小 scales the type and the info bars that hold it.
        let ts = CGFloat(min(max(s.textScale, 0.5), 2))
        let u = max(pw, ph * 0.75) / 100 * ts
        // 取色边框 takes its color from the photo, and the text follows it.
        let bg: UIColor, ink: UIColor, dark: Bool
        if s.autoBg {
            bg = tint ?? UIColor(hex: "#8A8580")
            dark = luminance(bg) < 0.55
            ink = dark ? UIColor(white: 1, alpha: 0.95) : UIColor(hex: "#1D1D1F")
        } else {
            bg = UIColor(hex: s.bg)
            dark = isDark(s.bg)
            ink = UIColor(hex: s.ink)
        }
        let sub = ink.withAlphaComponent(0.55)
        let b = (CGFloat(s.border) * ms).rounded()
        let extra = s.template.hasBottom ? (CGFloat(min(max(s.bottom, 0), 0.4)) * ms).rounded() : 0
        let radius = CGFloat(s.radius) * min(pw, ph)
        let signInFrame = (s.sign || s.template == .signature) && s.signPlace == .frame

        // The original polaroid places its signature alongside the caption. A manually placed
        // signature or an explicit photo preset uses the common photo layout instead.
        let polaroidCaptionMark = s.template == .polaroid && s.signCenter == nil &&
            (s.signPlace == .frame || (s.signPlace == .bottomCenter && s.markUse == nil))
        var card: Card
        switch s.template {
        case .none, .signature, .retroDate, .overlay, .cornerMark, .magazine, .textMark:
            let size = visible ?? photoSize
            let k = max(size.width / pw, size.height / ph)
            let photo = CGRect(x: (size.width - pw * k) / 2, y: (size.height - ph * k) / 2, width: pw * k, height: ph * k)
            card = Card(size: size, bg: nil, canvasFill: .color(bg), photo: photo, photoClip: CGRect(origin: .zero, size: size))
            let vis = CGRect(origin: .zero, size: size)
            switch s.template {
            case .retroDate:
                if let d = f.retroDate {
                    let fs = (0.042 * min(vis.width, vis.height) + 0.012 * max(vis.width, vis.height)) * ts
                    var t = run(d, lcdFont(fs), ink, kern: fs * 0.08)
                    t.glow = ink.withAlphaComponent(0.9)
                    let m = 0.05 * min(vis.width, vis.height)
                    t.center = CGPoint(x: vis.maxX - m - t.size.width / 2, y: vis.maxY - m - t.size.height / 2)
                    card.over.append(.text(t))
                }
            case .overlay: card.over += overlayItems(s, f, vis: vis, ts: ts, ink: ink)
            case .cornerMark: card.over += cornerItems(s, f, vis: vis, ts: ts, ink: ink)
            case .magazine: card.over += magazineItems(s, f, vis: vis, ts: ts, ink: ink)
            case .textMark: card.over += textMarkItems(s, f, vis: vis, ts: ts, ink: ink)
            default: break
            }

        case .white, .black, .colorFrame:
            let size = CGSize(width: pw + 2 * b, height: ph + 2 * b + extra)
            card = Card(size: size, bg: bg, canvasFill: .color(bg), photo: CGRect(x: b, y: b, width: pw, height: ph))
            card.radius = radius
            card.shadow = CGFloat(s.shadow)
            // Without a line of its own, a film scan from a known roll is captioned with its film (as on the Mac).
            if !signInFrame { bottomCaption(&card, f.custom ?? f.ownFilm, s, ink: ink, ms: ms, ts: ts) }

        case .bar, .barDate, .barDark, .barTint:
            card = barCard(s, f, pw: pw, ph: ph, b: b, u: u, bg: bg, ink: ink, sub: sub, dark: dark)
            card.radius = radius
            card.shadow = CGFloat(s.shadow)

        case .filmInfo:
            card = filmInfoCard(s, f, pw: pw, ph: ph, b: b, u: u, bg: bg, ink: ink, sub: sub)
            card.radius = radius
            card.shadow = CGFloat(s.shadow)

        case .barLogo:
            card = barLogoCard(s, f, pw: pw, ph: ph, b: b, u: u, bg: bg, ink: ink, sub: sub, dark: dark)
            card.radius = radius
            card.shadow = CGFloat(s.shadow)

        case .shotOn:
            card = shotOnCard(s, f, pw: pw, ph: ph, b: b, u: u, extra: extra, bg: bg, ink: ink, sub: sub)
            card.radius = radius
            card.shadow = CGFloat(s.shadow)

        case .barCenter:
            card = barCenterCard(s, f, pw: pw, ph: ph, b: b, u: u, bg: bg, ink: ink, sub: sub, dark: dark)
            card.radius = radius
            card.shadow = CGFloat(s.shadow)

        case .gallery:
            card = galleryCard(s, f, pw: pw, ph: ph, b: b, u: u, bg: bg, ink: ink, sub: sub, dark: dark)
            card.radius = radius
            card.shadow = CGFloat(s.shadow)

        case .glass:
            let size = CGSize(width: pw + 2 * b, height: ph + 2 * b + extra)
            card = Card(size: size, bg: nil, canvasFill: .blur(CGFloat(s.blur), dim: dark ? 0.18 : -0.12), photo: CGRect(x: b, y: b, width: pw, height: ph))
            card.radius = radius
            card.shadow = CGFloat(s.shadow)
            if !signInFrame { bottomCaption(&card, f.custom, s, ink: ink, ms: ms, ts: ts) }

        case .blurBar:
            card = blurBarCard(s, f, pw: pw, ph: ph, b: b, u: u, extra: extra, ink: ink)
            card.radius = radius
            card.shadow = CGFloat(s.shadow)

        case .mat:
            card = matCard(s, f, pw: pw, ph: ph, b: b, ms: ms, ts: ts, extra: extra, bg: bg, ink: ink, captioned: !signInFrame)

        case .cinema:
            card = cinemaCard(s, f, pw: pw, ph: ph, b: b, ts: ts, bg: bg, ink: ink, sub: sub)

        case .film135:
            card = filmCard(s, f, pw: pw, ph: ph, bg: bg, ink: ink)

        case .film120:
            card = film120Card(s, f, pw: pw, ph: ph, bg: bg, ink: ink)

        case .scan:
            card = scanCard(s, f, pw: pw, ph: ph, b: b, ms: ms, bg: bg, ink: ink)

        case .slide:
            card = slideCard(s, f, pw: pw, ph: ph, ts: ts, bg: bg, ink: ink)

        case .stamp:
            card = stampCard(s, f, pw: pw, ph: ph, b: b, ms: ms, ts: ts, bg: bg, ink: ink)

        case .polaroid:
            card = polaroidCard(s, f, pw: pw, ph: ph, b: b, ts: ts, bg: bg, ink: ink, signAspect: signAspect, trackingWidthScale: trackingWidthScale, captionMark: polaroidCaptionMark)
        }

        // Place a signature on the photo or in its border unless it already sits beside the caption.
        if (s.sign || s.template == .signature), !polaroidCaptionMark {
            let vis = card.photoClip.map { $0.intersection(card.photo) } ?? card.photo
            let baseWidth = min(vis.width * 0.98, CGFloat(s.signSize) * min(vis.width, vis.height) * 1.25)
            let ww = min(vis.width * 0.98, baseWidth * trackingWidthScale, baseWidth * 0.6 * signAspect)
            let wh = ww / signAspect
            let m = 0.035 * min(vis.width, vis.height)
            var rect: CGRect?
            if s.signPlace == .frame {
                // In the border under the photo, when there is room for it.
                let below = card.size.height - card.photo.maxY
                let roomy: Set<FrameTemplate> = [.white, .black, .glass, .scan, .colorFrame, .mat]
                if roomy.contains(s.template), below >= 0.035 * ms {
                    let h = min(wh, below * 0.95), w = h * signAspect
                    rect = CGRect(x: card.size.width / 2 - w / 2, y: card.photo.maxY + (below - h) / 2, width: w, height: h)
                }
                if let r = rect {
                    card.over.append(.signature(r, alpha: CGFloat(s.signOpacity), ink: s.template == .glass ? nil : (dark ? .light : .dark)))
                }
            }
            if rect == nil, let fit = signFit {
                // A kit: sized on the short side and placed like the watermark tool does.
                card.over.append(.signature(fit.rect(in: vis, size: CGFloat(s.signSize), place: s.signPlace), alpha: CGFloat(s.signOpacity), ink: nil))
            } else if rect == nil {
                let cell = s.signPlace.cell
                let cx: CGFloat = cell.x < 0 ? vis.minX + m + ww * 0.42 : cell.x > 0 ? vis.maxX - m - ww * 0.42 : vis.midX
                var cy: CGFloat = cell.y < 0 ? vis.minY + m + wh * 0.4 : cell.y > 0 ? vis.maxY - m * min(1, ph / pw) - wh * 0.4 : vis.midY
                if let band = s.signPlace.band { cy = vis.minY + vis.height * band }
                card.over.append(.signature(CGRect(x: cx - ww / 2, y: cy - wh / 2, width: ww, height: wh), alpha: CGFloat(s.signOpacity), ink: nil))
            }
        }
        return card
    }

    /// 参数条·左右 and 参数条·日期坐标: photo on top, a bar with camera on the left and brand | params on the right.
    private static func barCard(_ s: FrameStyle, _ f: FrameFields, pw: CGFloat, ph: CGFloat, b: CGFloat, u: CGFloat,
                                bg: UIColor, ink: UIColor, sub: UIColor, dark: Bool) -> Card {
        let u = u * 1.22
        let barH = (11 * u).rounded()
        let W = pw + 2 * b, H = ph + 2 * b + barH - (b > 0 ? b * 0.5 : 0)
        var card = Card(size: CGSize(width: W, height: H), bg: bg, canvasFill: .color(bg), photo: CGRect(x: b, y: b, width: pw, height: ph))
        let x0 = b > 0 ? b : 3.4 * u
        let top = b + ph + (b > 0 ? b * 0.5 : 0)
        let cy = top + (H - top) / 2
        let isDate = s.template == .barDate

        var used = Set<String>()
        func take(_ v: String?) -> String? {
            guard let v, !v.isEmpty, !used.contains(v) else { return nil }
            used.insert(v); return v
        }
        let l1 = take(f.camera) ?? take(f.film)
        let l2: String?
        let r1: String?
        let r2: String?
        if isDate {
            l2 = take(f.date) ?? take(f.dateShort) ?? take(f.place)
            r1 = take(f.params) ?? take(f.film) ?? take(f.lens)
            r2 = take(f.gps) ?? take(f.custom) ?? take(f.place)
        } else {
            l2 = take(f.custom) ?? take(f.place) ?? take(f.lens) ?? take(f.film) ?? take(f.dateShort)
            r1 = take(f.params) ?? take(f.film) ?? take(f.dateShort)
            r2 = r1 == f.params ? (take(f.lens) ?? take(f.film)) : nil
        }

        func build(_ k: CGFloat) -> (items: [Item], width: CGFloat) {
            var items: [Item] = []
            let big = 2.55 * u * k, small = 1.75 * u * k, mid = 2.1 * u * k
            let gap = 0.75 * u * k
            // Left column.
            var leftW: CGFloat = 0
            var a = l1.map { run($0, font(s.font, big, .bold), ink) }
            var c = l2.map { run($0, font(s.font, small), sub) }
            let lh = (a?.size.height ?? 0) + (c?.size.height ?? 0) + (a != nil && c != nil ? gap * 0.3 : 0)
            var y = cy - lh / 2
            if var t = a { t.center = CGPoint(x: x0 + t.size.width / 2, y: y + t.size.height / 2); y += t.size.height + gap * 0.3; a = t; items.append(.text(t)); leftW = max(leftW, t.size.width) }
            if var t = c { t.center = CGPoint(x: x0 + t.size.width / 2, y: y + t.size.height / 2); c = t; items.append(.text(t)); leftW = max(leftW, t.size.width) }
            // Right column, right-aligned: params (and a grey line under them).
            let pf: UIFont = s.font == .sans ? .monospacedDigitSystemFont(ofSize: mid, weight: .medium) : font(s.font, mid, .medium)
            var p = r1.map { run($0, pf, ink) }
            var q = r2.map { run($0, font(s.font, small), sub) }
            let rh = (p?.size.height ?? 0) + (q?.size.height ?? 0) + (p != nil && q != nil ? gap * 0.3 : 0)
            let xr = W - x0
            var rw: CGFloat = 0
            y = cy - rh / 2
            if var t = p { t.center = CGPoint(x: xr - t.size.width / 2, y: y + t.size.height / 2); y += t.size.height + gap * 0.3; p = t; items.append(.text(t)); rw = max(rw, t.size.width) }
            if var t = q { t.center = CGPoint(x: xr - t.size.width / 2, y: y + t.size.height / 2); q = t; items.append(.text(t)); rw = max(rw, t.size.width) }
            // Brand, then a thin divider, left of the params.
            if let m = f.brand {
                let (bi, bw) = brandItems(m, height: 2.6 * u * k, ink: ink, darkBg: dark, style: s)
                let divX = xr - rw - (rw > 0 ? 1.6 * u * k : 0)
                if rw > 0 {
                    items.append(.rect(CGRect(x: divX - 0.06 * u * k, y: cy - 2.0 * u * k, width: max(1, 0.12 * u * k), height: 4.0 * u * k), ink.withAlphaComponent(0.25)))
                }
                let bx = divX - (rw > 0 ? 1.6 * u * k : 0) - bw
                items.append(contentsOf: offset(bi, dx: bx, dy: cy))
                rw = xr - bx
            }
            return (items, leftW + rw)
        }
        let avail = W - 2 * x0 - 3 * u
        var r = build(1)
        if r.width > avail { r = build(max(0.3, avail / r.width * 0.98)) }
        card.over = r.items
        return card
    }

    /// 参数条·居中: brand wordmark centered under the photo, params below it.
    private static func barCenterCard(_ s: FrameStyle, _ f: FrameFields, pw: CGFloat, ph: CGFloat, b: CGFloat, u: CGFloat,
                                      bg: UIColor, ink: UIColor, sub: UIColor, dark: Bool) -> Card {
        let u = u * 1.22
        let barH = (15.5 * u).rounded()
        let W = pw + 2 * b, H = b + ph + barH
        var card = Card(size: CGSize(width: W, height: H), bg: bg, canvasFill: .color(bg), photo: CGRect(x: b, y: b, width: pw, height: ph))
        let top = b + ph
        let line2 = f.params ?? f.film ?? f.place ?? f.dateShort
        func build(_ k: CGFloat) -> (items: [Item], width: CGFloat) {
            var items: [Item] = []
            var width: CGFloat = 0
            let headCY = top + barH * 0.42
            if let m = f.brand {
                let (bi, bw) = brandItems(m, height: 3.7 * u * k, ink: ink, darkBg: dark, style: s)
                items += offset(bi, dx: W / 2 - bw / 2, dy: headCY - (line2 == nil ? 0 : 0.3 * u))
                width = bw
            } else if let cam = f.camera ?? f.film {
                var t = run(cam, font(s.font, 3.2 * u * k, .bold), ink, kern: 0.06 * u * k)
                t.center = CGPoint(x: W / 2, y: headCY)
                items.append(.text(t)); width = t.size.width
            }
            if let l = line2 {
                let pf: UIFont = s.font == .sans ? .monospacedDigitSystemFont(ofSize: 1.95 * u * k, weight: .regular) : font(s.font, 1.95 * u * k)
                var t = run(l, pf, sub, kern: 0.05 * u * k)
                t.center = CGPoint(x: W / 2, y: top + barH * 0.42 + 3.9 * u)
                items.append(.text(t)); width = max(width, t.size.width)
            }
            return (items, width)
        }
        let avail = W - 2 * max(b, 3 * u)
        var r = build(1)
        if r.width > avail { r = build(max(0.3, avail / r.width * 0.98)) }
        card.over = r.items
        return card
    }

    /// 居中留白: the photo floats on white with a soft shadow; under it the camera and four parameter boxes.
    private static func galleryCard(_ s: FrameStyle, _ f: FrameFields, pw: CGFloat, ph: CGFloat, b: CGFloat, u: CGFloat,
                                    bg: UIColor, ink: UIColor, sub: UIColor, dark: Bool) -> Card {
        let u = u * 1.35
        let m = max(b, 2 * u)
        func strip(_ v: String, _ junk: [String]) -> String {
            var t = v
            for j in junk { t = t.replacingOccurrences(of: j, with: "") }
            t = t.trimmingCharacters(in: .whitespaces)
            return t.isEmpty ? v : t
        }
        let boxes: [(String, String)] = [
            f.shutter.map { (strip($0, ["s", "S"]), "S") },
            f.iso.map { (strip($0, ["ISO", "iso"]), "ISO") },
            f.focal.map { (strip($0, ["mm", "MM"]), "MM") },
            f.aperture.map { (strip($0, ["f/", "F/"]), "F") },
        ].compactMap { $0 }
        let head = f.camera ?? f.film
        let tail = f.custom ?? (f.camera != nil ? f.film : nil)
        let footer = boxes.isEmpty ? (f.place ?? f.dateShort) : nil
        // Heights below the photo, in u.
        var below: CGFloat = 4.2
        if head != nil { below += 3.2 }
        if !boxes.isEmpty { below += 3.0 + 4.2 + 2.6 }
        if footer != nil || tail != nil { below += 3.2 }
        let W = pw + 2 * m
        let H = m + ph + below * u + m * 0.8
        var card = Card(size: CGSize(width: W, height: H), bg: bg, canvasFill: .color(bg), photo: CGRect(x: m, y: m, width: pw, height: ph))

        func build(_ k: CGFloat) -> (items: [Item], width: CGFloat) {
            var items: [Item] = []
            var width: CGFloat = 0
            var y = m + ph + 4.2 * u
            if let h = head {
                var t = run(h, font(s.font, 2.5 * u * k, .semibold), ink)
                var group: [Item] = []
                var gw = t.size.width
                var brandPart: ([Item], CGFloat)?
                if let bm = f.brand {
                    let (bi, bw) = brandItems(bm, height: 2.1 * u * k, ink: ink, darkBg: dark, style: s)
                    brandPart = (bi, bw)
                    gw += 3.2 * u * k + bw
                }
                let x = W / 2 - gw / 2
                t.center = CGPoint(x: x + t.size.width / 2, y: y + 1.3 * u)
                group.append(.text(t))
                if let (bi, bw) = brandPart {
                    let dx = x + t.size.width + 1.6 * u * k
                    group.append(.rect(CGRect(x: dx - 0.06 * u * k, y: y + 1.3 * u - 1.3 * u * k, width: max(1, 0.12 * u * k), height: 2.6 * u * k), ink.withAlphaComponent(0.3)))
                    group += offset(bi, dx: dx + 1.6 * u * k, dy: y + 1.3 * u)
                    _ = bw
                }
                items += group
                width = max(width, gw)
                y += 3.2 * u
            }
            if !boxes.isEmpty {
                y += 3.0 * u
                let vf: UIFont = .monospacedDigitSystemFont(ofSize: 1.85 * u * k, weight: .medium)
                let cf = font(s.font, 1.15 * u * k, .medium)
                let vals = boxes.map { run($0.0, vf, ink) }
                let caps = boxes.map { run($0.1, cf, sub, kern: 0.08 * u * k) }
                let bw = max((vals.map(\.size.width) + caps.map(\.size.width)).max() ?? 0, 5 * u * k) + 2.6 * u * k
                let bh = 4.2 * u * k
                let gap = 1.4 * u * k
                let total = CGFloat(boxes.count) * bw + CGFloat(boxes.count - 1) * gap
                var x = W / 2 - total / 2
                for i in boxes.indices {
                    let r = CGRect(x: x, y: y + (4.2 * u - bh) / 2, width: bw, height: bh)
                    items.append(.stroke(r, bh * 0.28, ink.withAlphaComponent(0.22), max(1, 0.14 * u)))
                    var v = vals[i]; v.center = CGPoint(x: r.midX, y: r.midY); items.append(.text(v))
                    var c = caps[i]; c.center = CGPoint(x: r.midX, y: r.maxY + 1.5 * u); items.append(.text(c))
                    x += bw + gap
                }
                width = max(width, total)
                y += 4.2 * u + 2.6 * u
            }
            if let l = tail ?? footer {
                var t = run(l, font(s.font, 1.7 * u * k), sub, kern: 0.05 * u * k)
                t.center = CGPoint(x: W / 2, y: y + 1.9 * u)
                items.append(.text(t))
                width = max(width, t.size.width)
            }
            return (items, width)
        }
        let avail = pw
        var r = build(1)
        if r.width > avail { r = build(max(0.3, avail / r.width * 0.98)) }
        card.over = r.items
        return card
    }

    /// 135 胶片: the photo on a strip of negative film with sprocket holes and amber edge print.
    private static func filmCard(_ s: FrameStyle, _ f: FrameFields, pw: CGFloat, ph: CGFloat, bg: UIColor, ink: UIColor) -> Card {
        let portrait = ph > pw
        let pl = portrait ? ph : pw, ps = portrait ? pw : ph
        let k = ps / 24 // one millimetre of 35 mm film
        let U = (pl + 2 * 6 * k).rounded(), V = (35 * k).rounded()
        let pu = (U - pl) / 2, pv = (V - ps) / 2
        var items: [Item] = []
        let base = UIColor(hex: "#1A1714")
        items.append(.rect(CGRect(x: 0, y: pv, width: pu - 1.8 * k, height: ps), base))
        items.append(.rect(CGRect(x: pu + pl + 1.8 * k, y: pv, width: U - (pu + pl + 1.8 * k), height: ps), base))
        let holeW = 2.8 * k, holeH = 1.98 * k, pitch = 4.75 * k, edgeOff = 2.0 * k
        let hole = UIColor(hex: "#ECE7DC")
        var x = pitch * 0.3
        while x + holeW < U {
            items.append(.rrect(CGRect(x: x, y: edgeOff, width: holeW, height: holeH), 0.45 * k, hole))
            items.append(.rrect(CGRect(x: x, y: V - edgeOff - holeH, width: holeW, height: holeH), 0.45 * k, hole))
            x += pitch
        }
        let ts = 1.35 * k
        let ef = edgeFont(ts)
        let topY = edgeOff * 0.5, botY = V - edgeOff * 0.5
        if let film = f.film {
            var t = run(film, ef, ink, kern: 0.12 * k)
            t.center = CGPoint(x: pu + pl * 0.06 + t.size.width / 2, y: topY)
            items.append(.text(t))
            let words = film.split(separator: " ")
            let shortFilm = words.count > 1 ? words.dropFirst().joined(separator: " ") : film
            var b = run(shortFilm, ef, ink, kern: 0.12 * k)
            b.center = CGPoint(x: pu + pl * 0.62 + b.size.width / 2, y: botY)
            items.append(.text(b))
        }
        if let n = f.frame {
            var t = run("▸ \(n)   \(n)A", ef, ink, kern: 0.12 * k)
            t.center = CGPoint(x: pu + pl * 0.94 - t.size.width / 2, y: topY)
            items.append(.text(t))
            var b = run("\(n)", ef, ink, kern: 0.12 * k)
            b.center = CGPoint(x: pu + pl * 0.12, y: botY)
            items.append(.text(b))
        }
        // Edge print must not run into itself on short strips: drop the second top run if it would.
        items = dropOverlaps(items)
        let size = portrait ? CGSize(width: V, height: U) : CGSize(width: U, height: V)
        let photo = portrait ? CGRect(x: pv, y: pu, width: ps, height: pl) : CGRect(x: pu, y: pv, width: pl, height: ps)
        var card = Card(size: size, bg: bg, canvasFill: .color(UIColor(hex: "#EDE9E2")), outerPad: 0.06, photo: photo)
        card.under = portrait ? turned(items, V: V) : items
        card.cardShadow = 0.5
        card.radius = 0.25 * k
        return card
    }

    private static func dropOverlaps(_ items: [Item]) -> [Item] {
        var kept: [Item] = []
        var boxes: [CGRect] = []
        for it in items {
            if let b = it.textBounds {
                if boxes.contains(where: { $0.insetBy(dx: -2, dy: 0).intersects(b) }) { continue }
                boxes.append(b)
            }
            kept.append(it)
        }
        return kept
    }

    /// 扫描片框: black film-holder edge around the frame, a little uneven like a flatbed scan.
    private static func scanCard(_ s: FrameStyle, _ f: FrameFields, pw: CGFloat, ph: CGFloat, b: CGFloat, ms: CGFloat, bg: UIColor, ink: UIColor) -> Card {
        let bb = max(b, 0.025 * ms)
        let size = CGSize(width: pw + 2 * bb, height: ph + 2 * bb)
        let photo = CGRect(x: bb, y: bb, width: pw, height: ph)
        var card = Card(size: size, bg: bg, canvasFill: .color(bg), photo: photo)
        // Film base just around the frame (slightly lighter than the holder), then the uneven frame edge.
        let baseRect = photo.insetBy(dx: -0.45 * bb, dy: -0.45 * bb)
        card.under.append(.path(wobbly(baseRect, amp: 0.004 * ms, radius: 0.01 * ms, seed: 3), UIColor(hex: "#1B1916")))
        card.photoPath = wobbly(photo.insetBy(dx: 0.002 * ms, dy: 0.002 * ms), amp: 0.0022 * ms, radius: 0.006 * ms, seed: 7)
        let ts = max(0.16 * bb, 0.011 * ms)
        if bb > 0.035 * ms {
            var parts: [String] = []
            if let film = f.film { parts.append(film) }
            if let n = f.frame { parts.append("▸ \(n)") }
            if !parts.isEmpty {
                var t = run(parts.joined(separator: "     "), edgeFont(ts), ink.withAlphaComponent(0.85), kern: ts * 0.12)
                t.center = CGPoint(x: photo.minX + 0.08 * pw + t.size.width / 2, y: (baseRect.minY + photo.minY) / 2)
                if t.bounds.maxX < photo.maxX { card.over.append(.text(t)) }
            }
        }
        return card
    }

    /// A rounded rectangle whose edges wander a little (deterministic).
    private static func wobbly(_ r: CGRect, amp: CGFloat, radius: CGFloat, seed: Double) -> CGPath {
        let p = CGMutablePath()
        func noise(_ t: Double, _ side: Double) -> CGFloat {
            let a = sin(t * 9.1 + seed + side) * 0.5 + sin(t * 23.7 + seed * 2 + side * 3) * 0.3 + sin(t * 57.3 + seed * 5 + side) * 0.2
            return CGFloat(a) * amp
        }
        let n = 48
        let rr = radius
        // Top edge, left to right.
        p.move(to: CGPoint(x: r.minX + rr, y: r.minY + noise(0, 1)))
        for i in 1...n { let t = Double(i) / Double(n); p.addLine(to: CGPoint(x: r.minX + rr + (r.width - 2 * rr) * CGFloat(t), y: r.minY + noise(t, 1))) }
        p.addQuadCurve(to: CGPoint(x: r.maxX - noise(0, 2), y: r.minY + rr), control: CGPoint(x: r.maxX, y: r.minY))
        for i in 1...n { let t = Double(i) / Double(n); p.addLine(to: CGPoint(x: r.maxX - noise(t, 2), y: r.minY + rr + (r.height - 2 * rr) * CGFloat(t))) }
        p.addQuadCurve(to: CGPoint(x: r.maxX - rr, y: r.maxY - noise(1, 3)), control: CGPoint(x: r.maxX, y: r.maxY))
        for i in 1...n { let t = Double(i) / Double(n); p.addLine(to: CGPoint(x: r.maxX - rr - (r.width - 2 * rr) * CGFloat(t), y: r.maxY - noise(1 - t, 3))) }
        p.addQuadCurve(to: CGPoint(x: r.minX + noise(1, 4), y: r.maxY - rr), control: CGPoint(x: r.minX, y: r.maxY))
        for i in 1...n { let t = Double(i) / Double(n); p.addLine(to: CGPoint(x: r.minX + noise(1 - t, 4), y: r.maxY - rr - (r.height - 2 * rr) * CGFloat(t))) }
        p.addQuadCurve(to: CGPoint(x: r.minX + rr, y: r.minY + noise(0, 1)), control: CGPoint(x: r.minX, y: r.minY))
        p.closeSubpath()
        return p
    }

    /// 拍立得: instant-film card with a wide bottom; handwriting (place, date) and the signature on it.
    private static func polaroidCard(_ s: FrameStyle, _ f: FrameFields, pw: CGFloat, ph: CGFloat, b: CGFloat, ts: CGFloat, bg: UIColor, ink: UIColor, signAspect: CGFloat, trackingWidthScale: CGFloat, captionMark: Bool) -> Card {
        let side = max(b, 0.025 * (pw + ph) / 2)
        let bottom = max(side * 3.4, 0.2 * min(pw, ph) + side)
        let size = CGSize(width: pw + 2 * side, height: ph + side + bottom)
        let photo = CGRect(x: side, y: side, width: pw, height: ph)
        var card = Card(size: size, bg: bg, canvasFill: .color(UIColor(hex: "#E7E3DC")), outerPad: 0.07, photo: photo)
        card.cardShadow = 0.6
        card.cardRadius = 0.004 * size.width
        let cy = photo.maxY + bottom * 0.48
        let hand = f.custom ?? [f.place, f.dateShort].compactMap { $0 }.joined(separator: "  ")
        var right = size.width - side
        if s.sign && captionMark {
            let availableWidth = hand.isEmpty ? size.width - 2 * side : size.width * 0.68
            let w = min(size.width * CGFloat(s.signSize) * (0.34 / 0.28) * trackingWidthScale, bottom * 0.5 * signAspect, availableWidth)
            let h = w / signAspect
            let r = hand.isEmpty
                ? CGRect(x: size.width / 2 - w / 2, y: cy - h / 2, width: w, height: h)
                : CGRect(x: size.width - side * 0.6 - w, y: cy - h / 2, width: w, height: h)
            card.over.append(.signature(r, alpha: CGFloat(s.signOpacity), ink: isDark(s.bg) ? .light : .dark))
            if !hand.isEmpty { right = r.minX - side * 0.3 }
        }
        if !hand.isEmpty {
            var fs = 0.052 * min(pw * 1.2, ph * 1.2, (pw + ph) / 2) * ts
            var t = run(hand, handFont(fs), ink.withAlphaComponent(0.88))
            let avail = right - side
            if t.size.width > avail { fs *= avail / t.size.width * 0.98; t = run(hand, handFont(fs), ink.withAlphaComponent(0.88)) }
            t.center = CGPoint(x: side + t.size.width / 2, y: cy)
            t.angle = -1.2
            card.over.append(.text(t))
        }
        return card
    }


    private static let shade0 = UIColor(red: 0, green: 0, blue: 0, alpha: 0)

    /// Text over a photo: a soft dark halo keeps it readable on bright skies.
    private static func onPhoto(_ s: String, _ font: UIFont, _ color: UIColor, kern: CGFloat = 0) -> TextRun {
        var t = run(s, font, color, kern: kern)
        t.glow = UIColor(red: 0, green: 0, blue: 0, alpha: 0.35)
        return t
    }

    private static func haloed(_ items: [Item]) -> [Item] {
        items.map { it in
            if case .text(var t) = it { t.glow = UIColor(red: 0, green: 0, blue: 0, alpha: 0.35); return .text(t) }
            return it
        }
    }

    private static func paramFont(_ s: FrameStyle, _ size: CGFloat, _ w: Weight = .regular) -> UIFont {
        s.font == .sans ? .monospacedDigitSystemFont(ofSize: size, weight: w == .medium ? .medium : .regular) : font(s.font, size, w)
    }

    /// A small centered line in the border under the photo, when there is room for it.
    private static func bottomCaption(_ card: inout Card, _ text: String?, _ s: FrameStyle, ink: UIColor, ms: CGFloat, ts: CGFloat) {
        guard let text else { return }
        let below = card.size.height - card.photo.maxY
        guard below >= 0.028 * ms else { return }
        var fs = min(below * 0.42, 0.022 * ms * ts)
        let color = ink.withAlphaComponent(0.78)
        var t = run(text, font(s.font, fs, .medium), color, kern: fs * 0.04)
        let avail = card.photo.width * 0.9
        if t.size.width > avail {
            fs *= avail / t.size.width * 0.98
            t = run(text, font(s.font, fs, .medium), color, kern: fs * 0.04)
        }
        t.center = CGPoint(x: card.size.width / 2, y: card.photo.maxY + below / 2)
        card.over.append(.text(t))
    }

    /// 照片内参数: model over params in the bottom-left of the photo on a soft shade, the brand on the right.
    private static func overlayItems(_ s: FrameStyle, _ f: FrameFields, vis: CGRect, ts: CGFloat, ink: UIColor) -> [Item] {
        let vm = min(vis.width, vis.height)
        let m = 0.055 * vm
        let model = f.camera ?? f.film
        let line2 = f.params ?? f.lens ?? f.place ?? f.dateShort
        guard model != nil || line2 != nil || f.brand != nil else { return [] }
        func build(_ k: CGFloat) -> (items: [Item], width: CGFloat, top: CGFloat) {
            var items: [Item] = []
            let big = 0.042 * vm * ts * k, small = 0.027 * vm * ts * k
            let a = model.map { onPhoto($0, font(s.font, big, .bold), ink) }
            let c = line2.map { onPhoto($0, paramFont(s, small, .medium), ink.withAlphaComponent(0.88)) }
            let gap = 0.3 * small
            var y = vis.maxY - m
            var leftW: CGFloat = 0
            if var t = c { t.center = CGPoint(x: vis.minX + m + t.size.width / 2, y: y - t.size.height / 2); y -= t.size.height + gap; items.append(.text(t)); leftW = max(leftW, t.size.width) }
            if var t = a { t.center = CGPoint(x: vis.minX + m + t.size.width / 2, y: y - t.size.height / 2); y -= t.size.height; items.append(.text(t)); leftW = max(leftW, t.size.width) }
            var rw: CGFloat = 0
            if let bm = f.brand {
                let (bi, bw) = brandItems(bm, height: 0.036 * vm * ts * k, ink: ink, darkBg: true, style: s)
                let cy = min((y + vis.maxY - m) / 2, vis.maxY - m - 0.03 * vm * k)
                items += haloed(offset(bi, dx: vis.maxX - m - bw, dy: cy))
                rw = bw + 0.05 * vm * k
            }
            return (items, leftW + rw, y)
        }
        var r = build(1)
        let avail = vis.width - 2 * m
        if r.width > avail { r = build(max(0.3, avail / r.width * 0.98)) }
        let shadeTop = max(vis.minY, r.top - 0.14 * vm)
        return [.gradient(CGRect(x: vis.minX, y: shadeTop, width: vis.width, height: vis.maxY - shadeTop), shade0, UIColor(red: 0, green: 0, blue: 0, alpha: 0.42))] + r.items
    }

    /// 机型角标: the model, a thin rule and the brand small in the bottom-left corner, params under them,
    /// like a phone camera's own watermark.
    private static func cornerItems(_ s: FrameStyle, _ f: FrameFields, vis: CGRect, ts: CGFloat, ink: UIColor) -> [Item] {
        let vm = min(vis.width, vis.height)
        let m = 0.045 * vm
        let model = f.camera ?? f.film
        func build(_ k: CGFloat) -> (items: [Item], width: CGFloat) {
            var items: [Item] = []
            let fs = 0.03 * vm * ts * k, small = 0.02 * vm * ts * k
            var y = vis.maxY - m
            var width: CGFloat = 0
            if var t = f.params.map({ onPhoto($0, paramFont(s, small, .medium), ink.withAlphaComponent(0.88)) }) {
                t.center = CGPoint(x: vis.minX + m + t.size.width / 2, y: y - t.size.height / 2)
                y -= t.size.height + 0.35 * small
                items.append(.text(t)); width = t.size.width
            }
            var x = vis.minX + m
            let cy = y - fs * 0.62
            if let mo = model {
                var t = onPhoto(mo, font(s.font, fs, .semibold), ink)
                t.center = CGPoint(x: x + t.size.width / 2, y: cy)
                items.append(.text(t)); x += t.size.width
            }
            if let bm = f.brand {
                if model != nil {
                    x += 0.5 * fs
                    items.append(.rect(CGRect(x: x, y: cy - 0.5 * fs, width: max(1, 0.06 * fs), height: fs), ink.withAlphaComponent(0.7)))
                    x += 0.5 * fs
                }
                let (bi, bw) = brandItems(bm, height: fs * 0.95, ink: ink, darkBg: true, style: s)
                items += haloed(offset(bi, dx: x, dy: cy)); x += bw
            }
            width = max(width, x - (vis.minX + m))
            return (items, width)
        }
        var r = build(1)
        let avail = vis.width - 2 * m
        if r.width > avail { r = build(max(0.3, avail / r.width * 0.98)) }
        return r.items
    }

    /// 杂志封面: a big title across the top of the photo, a spaced-out date under it, the camera and params small at the bottom.
    private static func magazineItems(_ s: FrameStyle, _ f: FrameFields, vis: CGRect, ts: CGFloat, ink: UIColor) -> [Item] {
        let vm = min(vis.width, vis.height)
        let m = 0.06 * vm
        var items: [Item] = []
        if let title = f.custom ?? f.place ?? f.film {
            var fs = 0.15 * vm * ts
            let w = vis.width - 2 * m
            var t = onPhoto(title.uppercased(), font(s.font, fs, .bold), ink, kern: fs * 0.02)
            if t.size.width > w { fs *= w / t.size.width * 0.98; t = onPhoto(title.uppercased(), font(s.font, fs, .bold), ink, kern: fs * 0.02) }
            var top = vis.minY + m
            t.center = CGPoint(x: vis.midX, y: top + t.size.height / 2)
            top += t.size.height
            items.append(.text(t))
            if let d = f.dateShort {
                let ds = max(0.022 * vm * ts, fs * 0.16)
                var dt = onPhoto(d, font(s.font, ds, .medium), ink.withAlphaComponent(0.92), kern: ds * 0.35)
                dt.center = CGPoint(x: vis.midX, y: top + 0.25 * ds + dt.size.height / 2)
                top += dt.size.height + 0.25 * ds
                items.append(.text(dt))
            }
            let h = min(vis.height * 0.55, top - vis.minY + 0.12 * vm)
            items.insert(.gradient(CGRect(x: vis.minX, y: vis.minY, width: vis.width, height: h), UIColor(red: 0, green: 0, blue: 0, alpha: 0.38), shade0), at: 0)
        }
        func build(_ k: CGFloat) -> (items: [Item], width: CGFloat) {
            var out: [Item] = []
            let fs = 0.022 * vm * ts * k
            var w: CGFloat = 0
            let y = vis.maxY - m * 0.8
            if let l = f.camera {
                var t = onPhoto(l, font(s.font, fs, .semibold), ink)
                t.center = CGPoint(x: vis.minX + m + t.size.width / 2, y: y - t.size.height / 2)
                out.append(.text(t)); w += t.size.width
            }
            if let p = f.params {
                var t = onPhoto(p, paramFont(s, fs, .medium), ink.withAlphaComponent(0.9))
                t.center = CGPoint(x: vis.maxX - m - t.size.width / 2, y: y - t.size.height / 2)
                out.append(.text(t)); w += t.size.width + 0.04 * vm * k
            }
            return (out, w)
        }
        var r = build(1)
        let avail = vis.width - 2 * m
        if r.width > avail { r = build(max(0.3, avail / r.width * 0.98)) }
        return items + r.items
    }

    /// 文字水印: the style's own line (or the camera) over the photo, at a nine-grid spot.
    private static func textMarkItems(_ s: FrameStyle, _ f: FrameFields, vis: CGRect, ts: CGFloat, ink: UIColor) -> [Item] {
        guard let text = f.custom ?? f.camera ?? f.dateShort else { return [] }
        let vm = min(vis.width, vis.height)
        let m = 0.05 * vm
        var fs = 0.045 * vm * ts
        let color = ink.withAlphaComponent(CGFloat(min(max(s.signOpacity, 0), 1)))
        var t = onPhoto(text, font(s.font, fs, .semibold), color, kern: fs * 0.03)
        let avail = vis.width - 2 * m
        if t.size.width > avail { fs *= avail / t.size.width * 0.98; t = onPhoto(text, font(s.font, fs, .semibold), color, kern: fs * 0.03) }
        let cell = s.textPlace.cell
        let x = cell.x < 0 ? vis.minX + m + t.size.width / 2 : cell.x > 0 ? vis.maxX - m - t.size.width / 2 : vis.midX
        let y = cell.y < 0 ? vis.minY + m + t.size.height / 2 : cell.y > 0 ? vis.maxY - m - t.size.height / 2 : vis.midY
        t.center = CGPoint(x: x, y: y)
        return [.text(t)]
    }

    /// 参数条·品牌在左: the brand on the left, a thin rule, then model over params; date and place on the right.
    private static func barLogoCard(_ s: FrameStyle, _ f: FrameFields, pw: CGFloat, ph: CGFloat, b: CGFloat, u: CGFloat,
                                    bg: UIColor, ink: UIColor, sub: UIColor, dark: Bool) -> Card {
        let u = u * 1.22
        let barH = (12 * u).rounded()
        let W = pw + 2 * b, H = ph + 2 * b + barH - (b > 0 ? b * 0.5 : 0)
        var card = Card(size: CGSize(width: W, height: H), bg: bg, canvasFill: .color(bg), photo: CGRect(x: b, y: b, width: pw, height: ph))
        let x0 = b > 0 ? b : 3.4 * u
        let top = b + ph + (b > 0 ? b * 0.5 : 0)
        let cy = top + (H - top) / 2
        var used = Set<String>()
        func take(_ v: String?) -> String? {
            guard let v, !v.isEmpty, !used.contains(v) else { return nil }
            used.insert(v); return v
        }
        let l1 = take(f.camera) ?? take(f.film)
        let l2 = take(f.params) ?? take(f.lens) ?? take(f.film)
        let r1 = take(f.custom) ?? take(f.date) ?? take(f.dateShort) ?? take(f.place)
        let r2 = take(f.place) ?? take(f.gps)
        func build(_ k: CGFloat) -> (items: [Item], width: CGFloat) {
            var items: [Item] = []
            var x = x0
            if let m = f.brand {
                let (bi, bw) = brandItems(m, height: 3.3 * u * k, ink: ink, darkBg: dark, style: s)
                items += offset(bi, dx: x, dy: cy)
                x += bw + 1.7 * u * k
                if l1 != nil || l2 != nil {
                    items.append(.rect(CGRect(x: x - 0.06 * u * k, y: cy - 2.4 * u * k, width: max(1, 0.12 * u * k), height: 4.8 * u * k), ink.withAlphaComponent(0.25)))
                    x += 1.7 * u * k
                }
            }
            let gap = 0.3 * u * k
            let a = l1.map { run($0, font(s.font, 2.35 * u * k, .bold), ink) }
            let c = l2.map { run($0, paramFont(s, 1.75 * u * k), sub) }
            let lh = (a?.size.height ?? 0) + (c?.size.height ?? 0) + (a != nil && c != nil ? gap : 0)
            var y = cy - lh / 2
            var stack: CGFloat = 0
            if var t = a { t.center = CGPoint(x: x + t.size.width / 2, y: y + t.size.height / 2); y += t.size.height + gap; items.append(.text(t)); stack = max(stack, t.size.width) }
            if var t = c { t.center = CGPoint(x: x + t.size.width / 2, y: y + t.size.height / 2); items.append(.text(t)); stack = max(stack, t.size.width) }
            let leftW = x + stack - x0
            let xr = W - x0
            let p = r1.map { run($0, font(s.font, 1.7 * u * k, .medium), ink.withAlphaComponent(0.8)) }
            let q = r2.map { run($0, font(s.font, 1.5 * u * k), sub) }
            let rh = (p?.size.height ?? 0) + (q?.size.height ?? 0) + (p != nil && q != nil ? gap : 0)
            y = cy - rh / 2
            var rw: CGFloat = 0
            if var t = p { t.center = CGPoint(x: xr - t.size.width / 2, y: y + t.size.height / 2); y += t.size.height + gap; items.append(.text(t)); rw = max(rw, t.size.width) }
            if var t = q { t.center = CGPoint(x: xr - t.size.width / 2, y: y + t.size.height / 2); items.append(.text(t)); rw = max(rw, t.size.width) }
            return (items, leftW + rw)
        }
        let avail = W - 2 * x0 - 3 * u
        var r = build(1)
        if r.width > avail { r = build(max(0.3, avail / r.width * 0.98)) }
        card.over = r.items
        return card
    }

    /// 极简一行: an even border and one quiet line under the photo, "Shot on …" and the params.
    private static func shotOnCard(_ s: FrameStyle, _ f: FrameFields, pw: CGFloat, ph: CGFloat, b: CGFloat, u: CGFloat, extra: CGFloat,
                                   bg: UIColor, ink: UIColor, sub: UIColor) -> Card {
        let bb = max(b, 2.2 * u)
        let lineH = (7 * u).rounded()
        let W = pw + 2 * bb, H = ph + 2 * bb + lineH + extra
        var card = Card(size: CGSize(width: W, height: H), bg: bg, canvasFill: .color(bg), photo: CGRect(x: bb, y: bb, width: pw, height: ph))
        let lead = f.custom ?? f.camera.map { "Shot on \($0)" } ?? f.film
        let tail = f.params
        let cy = bb + ph + (H - bb - ph) / 2
        func build(_ k: CGFloat) -> (items: [Item], width: CGFloat) {
            var items: [Item] = []
            let a = lead.map { run($0, font(s.font, 2.0 * u * k, .medium), ink) }
            let c = tail.map { run($0, paramFont(s, 1.75 * u * k), sub) }
            let gap = (a != nil && c != nil) ? 2.2 * u * k : 0
            let total = (a?.size.width ?? 0) + gap + (c?.size.width ?? 0)
            var x = W / 2 - total / 2
            if var t = a { t.center = CGPoint(x: x + t.size.width / 2, y: cy); x += t.size.width + gap; items.append(.text(t)) }
            if var t = c { t.center = CGPoint(x: x + t.size.width / 2, y: cy); items.append(.text(t)) }
            return (items, total)
        }
        var r = build(1)
        if r.width > pw { r = build(max(0.3, pw / r.width * 0.98)) }
        card.over = r.items
        return card
    }

    /// 胶片信息: the photo floating with a soft shadow, then centered lines: body, lens, film stock (and the custom line).
    private static func filmInfoCard(_ s: FrameStyle, _ f: FrameFields, pw: CGFloat, ph: CGFloat, b: CGFloat, u: CGFloat,
                                     bg: UIColor, ink: UIColor, sub: UIColor) -> Card {
        let m = max(b, 2.4 * u)
        var lines: [(String, Bool)] = []
        if let v = f.camera { lines.append((v, true)) }
        for v in [f.lens, f.film, f.custom] { if let v, !lines.contains(where: { $0.0 == v }) { lines.append((v, false)) } }
        let lineH = 3.0 * u
        let below = (lines.isEmpty ? 2 * u : 3.4 * u + CGFloat(lines.count) * lineH + 2.2 * u).rounded()
        let W = pw + 2 * m, H = m + ph + below
        var card = Card(size: CGSize(width: W, height: H), bg: bg, canvasFill: .color(bg), photo: CGRect(x: m, y: m, width: pw, height: ph))
        func build(_ k: CGFloat) -> (items: [Item], width: CGFloat) {
            var items: [Item] = []
            var width: CGFloat = 0
            var y = m + ph + 3.4 * u + lineH / 2
            for (text, head) in lines {
                var t = head ? run(text, font(s.font, 2.2 * u * k, .semibold), ink, kern: 0.04 * u * k)
                    : run(text, font(s.font, 1.75 * u * k), sub, kern: 0.08 * u * k)
                t.center = CGPoint(x: W / 2, y: y)
                items.append(.text(t)); width = max(width, t.size.width)
                y += lineH
            }
            return (items, width)
        }
        var r = build(1)
        if r.width > pw { r = build(max(0.3, pw / r.width * 0.98)) }
        card.over = r.items
        return card
    }

    /// 毛玻璃参数: the blurred photo behind, the photo with rounded corners, the brand and params in white under it.
    private static func blurBarCard(_ s: FrameStyle, _ f: FrameFields, pw: CGFloat, ph: CGFloat, b: CGFloat, u: CGFloat, extra: CGFloat,
                                    ink: UIColor) -> Card {
        let bb = max(b, 2 * u)
        let barH = (13 * u).rounded() + extra
        let W = pw + 2 * bb, H = bb + ph + barH
        var card = Card(size: CGSize(width: W, height: H), bg: nil, canvasFill: .blur(CGFloat(s.blur), dim: 0.24), photo: CGRect(x: bb, y: bb, width: pw, height: ph))
        let head: String? = f.brand == nil ? (f.camera ?? f.film) : nil
        let rest = [f.brand != nil ? f.camera : nil, f.params].compactMap { $0 }.joined(separator: "   ")
        let line2: String? = f.custom ?? (rest.isEmpty ? nil : rest)
        let headCY = bb + ph + 5.2 * u
        func build(_ k: CGFloat) -> (items: [Item], width: CGFloat) {
            var items: [Item] = []
            var width: CGFloat = 0
            if let m = f.brand {
                let (bi, bw) = brandItems(m, height: 3.0 * u * k, ink: ink, darkBg: true, style: s)
                items += haloed(offset(bi, dx: W / 2 - bw / 2, dy: headCY))
                width = bw
            } else if let h = head {
                var t = onPhoto(h, font(s.font, 2.6 * u * k, .bold), ink)
                t.center = CGPoint(x: W / 2, y: headCY)
                items.append(.text(t)); width = t.size.width
            }
            if let l = line2 {
                var t = onPhoto(l, paramFont(s, 1.8 * u * k, .medium), ink.withAlphaComponent(0.88))
                t.center = CGPoint(x: W / 2, y: headCY + 3.8 * u)
                items.append(.text(t)); width = max(width, t.size.width)
            }
            return (items, width)
        }
        var r = build(1)
        if r.width > pw { r = build(max(0.3, pw / r.width * 0.98)) }
        card.over = r.items
        return card
    }

    /// 卡纸画框: a thick mat around the photo with a thin bevel line, a caption on the mat under it.
    private static func matCard(_ s: FrameStyle, _ f: FrameFields, pw: CGFloat, ph: CGFloat, b: CGFloat, ms: CGFloat, ts: CGFloat, extra: CGFloat,
                                bg: UIColor, ink: UIColor, captioned: Bool) -> Card {
        let bb = max(b, 0.04 * ms)
        let below = (bb * 1.18).rounded() + extra
        let size = CGSize(width: pw + 2 * bb, height: ph + bb + below)
        let photo = CGRect(x: bb, y: bb, width: pw, height: ph)
        var card = Card(size: size, bg: bg, canvasFill: .color(bg), photo: photo)
        let gap = 0.011 * ms
        card.under.append(.stroke(photo.insetBy(dx: -gap, dy: -gap), 0, ink.withAlphaComponent(0.2), max(1, 0.0022 * ms)))
        let joined = [f.place, f.dateShort].compactMap { $0 }.joined(separator: "  ·  ")
        if captioned, let text = f.custom ?? (joined.isEmpty ? nil : joined) {
            var fs = min(0.024 * ms * ts, below * 0.3)
            let color = ink.withAlphaComponent(0.72)
            var t = run(text, font(s.font, fs), color, kern: fs * 0.08)
            let avail = pw * 0.86
            if t.size.width > avail { fs *= avail / t.size.width * 0.98; t = run(text, font(s.font, fs), color, kern: fs * 0.08) }
            t.center = CGPoint(x: size.width / 2, y: photo.maxY + gap + (below - gap) / 2)
            card.over.append(.text(t))
        }
        return card
    }

    /// 电影宽幅: landscape photos cut to a wide 2.2:1 frame on black, a subtitle and a small dated line under it.
    private static func cinemaCard(_ s: FrameStyle, _ f: FrameFields, pw: CGFloat, ph: CGFloat, b: CGFloat, ts: CGFloat,
                                   bg: UIColor, ink: UIColor, sub: UIColor) -> Card {
        let wide = pw / ph >= 1.2
        let showH = wide ? min(ph, (pw / 2.2).rounded()) : ph
        let c = max(pw, showH)
        let fs = 0.03 * c * ts
        let top = (0.07 * c).rounded()
        let title = f.custom ?? f.place
        let line = [f.dateShort, f.camera].compactMap { $0 }.joined(separator: "   ·   ")
        let small: String? = line.isEmpty ? nil : line
        let bottom = max(top, ((title != nil ? fs * 1.9 : 0) + (small != nil ? fs * 1.3 : 0) + 0.04 * c).rounded())
        let W = pw + 2 * b, H = top + showH + bottom
        let shown = CGRect(x: b, y: top, width: pw, height: showH)
        let photo = CGRect(x: b, y: top - (ph - showH) / 2, width: pw, height: ph)
        var card = Card(size: CGSize(width: W, height: H), bg: bg, canvasFill: .color(bg), photo: photo, photoClip: shown)
        var y = shown.maxY + 0.02 * c
        let avail = pw * 0.9
        if let title {
            var k = fs
            var t = run(title, font(s.font, k, .medium), ink, kern: k * 0.06)
            if t.size.width > avail { k *= avail / t.size.width * 0.98; t = run(title, font(s.font, k, .medium), ink, kern: k * 0.06) }
            t.center = CGPoint(x: W / 2, y: y + 0.2 * fs + t.size.height / 2)
            y = t.center.y + t.size.height / 2
            card.over.append(.text(t))
        }
        if let small {
            var k = fs * 0.6
            var t = run(small, font(s.font, k), sub, kern: k * 0.2)
            if t.size.width > avail { k *= avail / t.size.width * 0.98; t = run(small, font(s.font, k), sub, kern: k * 0.2) }
            t.center = CGPoint(x: W / 2, y: y + 0.25 * fs + t.size.height / 2)
            card.over.append(.text(t))
        }
        return card
    }

    /// 120 胶片: a medium-format frame on the film base, no sprocket holes, edge print along the film's edges.
    private static func film120Card(_ s: FrameStyle, _ f: FrameFields, pw: CGFloat, ph: CGFloat, bg: UIColor, ink: UIColor) -> Card {
        let ps = min(pw, ph)
        let gapX = (0.035 * ps).rounded(), edge = (0.075 * ps).rounded()
        let size = CGSize(width: pw + 2 * gapX, height: ph + 2 * edge)
        let photo = CGRect(x: gapX, y: edge, width: pw, height: ph)
        var card = Card(size: size, bg: bg, canvasFill: .color(UIColor(hex: "#EDE9E2")), outerPad: 0.06, photo: photo)
        card.cardShadow = 0.5
        card.radius = 0.004 * ps
        // The clear rebate right around the frame is a shade lighter than the base.
        card.under.append(.rrect(photo.insetBy(dx: -0.012 * ps, dy: -0.012 * ps), 0.01 * ps, UIColor(hex: "#221D19")))
        let es = 0.032 * ps
        let ef = edgeFont(es)
        let topY = edge / 2, botY = size.height - edge / 2
        var items: [Item] = []
        if let film = f.film {
            var t = run(film, ef, ink, kern: 0.12 * es)
            t.center = CGPoint(x: photo.minX + 0.05 * pw + t.size.width / 2, y: topY)
            items.append(.text(t))
        }
        if let n = f.frame {
            var t = run("▸ \(n)", ef, ink, kern: 0.12 * es)
            t.center = CGPoint(x: photo.maxX - 0.05 * pw - t.size.width / 2, y: topY)
            items.append(.text(t))
            var b = run("\(n)", ef, ink, kern: 0.12 * es)
            b.center = CGPoint(x: photo.minX + 0.08 * pw, y: botY)
            items.append(.text(b))
        }
        var t120 = run("120", ef, ink, kern: 0.12 * es)
        t120.center = CGPoint(x: photo.maxX - 0.08 * pw, y: botY)
        items.append(.text(t120))
        card.under += dropOverlaps(items)
        return card
    }

    /// 幻灯片框: a 35 mm slide mount, the photo in its window, a handwritten label on the mount.
    private static func slideCard(_ s: FrameStyle, _ f: FrameFields, pw: CGFloat, ph: CGFloat, ts: CGFloat, bg: UIColor, ink: UIColor) -> Card {
        let side = (max(pw, ph) * 1.36).rounded()
        let size = CGSize(width: side, height: side)
        let photo = CGRect(x: (side - pw) / 2, y: (side - ph) / 2 - 0.02 * side, width: pw, height: ph)
        var card = Card(size: size, bg: bg, canvasFill: .color(UIColor(hex: "#D9D4CA")), outerPad: 0.07, photo: photo)
        card.cardRadius = 0.035 * side
        card.cardShadow = 0.55
        card.radius = 0.012 * min(pw, ph)
        card.under.append(.stroke(photo.insetBy(dx: -0.008 * side, dy: -0.008 * side), 0.02 * min(pw, ph), ink.withAlphaComponent(0.14), max(1, 0.004 * side)))
        if let film = f.film {
            let fs = 0.022 * side
            var t = run(film, font(.sans, fs, .semibold), ink.withAlphaComponent(0.5), kern: fs * 0.25)
            t.center = CGPoint(x: side / 2, y: photo.minY / 2)
            if t.size.width < side * 0.8, photo.minY > t.size.height * 1.6 { card.over.append(.text(t)) }
        }
        let joined = [f.dateShort, f.place].compactMap { $0 }.joined(separator: "  ")
        if let hand = f.custom ?? (joined.isEmpty ? nil : joined) {
            let room = side - photo.maxY
            var fs = min(0.05 * side * ts, room * 0.45)
            var t = run(hand, handFont(fs), ink.withAlphaComponent(0.85))
            let avail = side * 0.8
            if t.size.width > avail { fs *= avail / t.size.width * 0.98; t = run(hand, handFont(fs), ink.withAlphaComponent(0.85)) }
            t.center = CGPoint(x: side / 2, y: photo.maxY + room / 2)
            t.angle = -1.5
            card.over.append(.text(t))
        }
        return card
    }

    /// 邮票: the photo on stamp paper with perforated edges, lying on the table, a caption under it.
    private static func stampCard(_ s: FrameStyle, _ f: FrameFields, pw: CGFloat, ph: CGFloat, b: CGFloat, ms: CGFloat, ts: CGFloat,
                                  bg: UIColor, ink: UIColor) -> Card {
        let pb = max(b, 0.035 * ms)
        let caption = f.custom ?? f.place
        let fs = 0.026 * ms * ts
        let capH = caption != nil ? (fs * 2.2).rounded() : 0
        let tm = (0.045 * ms).rounded()
        let paper = CGRect(x: tm, y: tm, width: pw + 2 * pb, height: ph + 2 * pb + capH)
        let size = CGSize(width: paper.width + 2 * tm, height: paper.height + 2 * tm)
        let table = UIColor(hex: "#E2DCD0")
        let photo = CGRect(x: paper.minX + pb, y: paper.minY + pb, width: pw, height: ph)
        var card = Card(size: size, bg: table, canvasFill: .color(table), photo: photo)
        card.under.append(.rect(paper.offsetBy(dx: 0.004 * ms, dy: 0.006 * ms), UIColor(red: 0, green: 0, blue: 0, alpha: 0.1)))
        card.under.append(.rect(paper, bg))
        // Perforations: half circles bitten out of every edge.
        let r = 0.011 * ms
        var holes: [Item] = []
        for (a, z) in [(CGPoint(x: paper.minX, y: paper.minY), CGPoint(x: paper.maxX, y: paper.minY)),
                       (CGPoint(x: paper.minX, y: paper.maxY), CGPoint(x: paper.maxX, y: paper.maxY)),
                       (CGPoint(x: paper.minX, y: paper.minY), CGPoint(x: paper.minX, y: paper.maxY)),
                       (CGPoint(x: paper.maxX, y: paper.minY), CGPoint(x: paper.maxX, y: paper.maxY))] {
            let len = hypot(z.x - a.x, z.y - a.y)
            let n = max(2, Int((len / (r * 3)).rounded()))
            for i in 0...n {
                let t = CGFloat(i) / CGFloat(n)
                let p = CGPoint(x: a.x + (z.x - a.x) * t, y: a.y + (z.y - a.y) * t)
                holes.append(.oval(CGRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r), table))
            }
        }
        card.under += holes
        if let caption {
            var k = fs
            var t = run(caption, font(s.font, k, .semibold), ink, kern: k * 0.06)
            if t.size.width > pw * 0.9 { k *= pw * 0.9 / t.size.width * 0.98; t = run(caption, font(s.font, k, .semibold), ink, kern: k * 0.06) }
            t.center = CGPoint(x: photo.midX, y: photo.maxY + (paper.maxY - photo.maxY) / 2)
            card.over.append(.text(t))
        }
        return card
    }

    // MARK: - drawing

    private static func drawPhoto(_ c: CGContext, photo: CGImage, card: Card, scale: CGFloat) {
        let r = card.photo
        let needsPathClip = card.photoPath != nil || card.radius > 0
        if card.shadow > 0 {
            c.saveGState()
            let u = (r.width + r.height) / 2
            c.setShadow(offset: CGSize(width: 0, height: 0.012 * u * scale * card.shadow), blur: 0.045 * u * scale * card.shadow,
                        color: UIColor(white: 0, alpha: 0.38 * card.shadow).cgColor)
            UIColor.black.setFill()
            if needsPathClip {
                let clipPath: CGPath = card.photoPath ?? UIBezierPath(roundedRect: r, cornerRadius: card.radius).cgPath
                c.addPath(clipPath)
                c.fillPath()
            } else {
                c.fill(r)
            }
            c.restoreGState()
        }
        c.saveGState()
        if let clip = card.photoClip { c.clip(to: clip) }
        if needsPathClip {
            let clipPath: CGPath = card.photoPath ?? UIBezierPath(roundedRect: r, cornerRadius: card.radius).cgPath
            c.addPath(clipPath)
            c.clip()
        }
        UIImage(cgImage: photo).draw(in: r)
        c.restoreGState()
    }

    /// `effects`: the watermark's 阴影、描边、背景 for a signature drawn as it is (the painter draws its own).
    private static func draw(_ it: Item, _ c: CGContext, scale: CGFloat, signature: UIImage, recolor: Bool, painter: MarkPainter? = nil,
                             effects: MarkEffects? = nil) {
        switch it {
        case .rect(let r, let col):
            col.setFill(); c.fill(r)
        case .rrect(let r, let k, let col):
            col.setFill(); UIBezierPath(roundedRect: r, cornerRadius: k).fill()
        case .stroke(let r, let k, let col, let w):
            col.setStroke()
            let p = UIBezierPath(roundedRect: r.insetBy(dx: w / 2, dy: w / 2), cornerRadius: k)
            p.lineWidth = w
            p.stroke()
        case .oval(let r, let col):
            col.setFill(); c.fillEllipse(in: r)
        case .path(let p, let col):
            col.setFill(); c.addPath(p); c.fillPath()
        case .text(let t):
            c.saveGState()
            c.translateBy(x: t.center.x, y: t.center.y)
            if t.angle != 0 { c.rotate(by: t.angle * .pi / 180) }
            if let g = t.glow {
                c.setShadow(offset: .zero, blur: t.size.height * 0.35 * scale, color: g.cgColor)
            }
            t.str.draw(at: CGPoint(x: -t.size.width / 2, y: -t.size.height / 2))
            c.restoreGState()
        case .signature(let r, let alpha, let ink):
            if let painter {
                painter.paint(c, in: r)
                return
            }
            let img = recolor ? ink.map { Signature.inked(signature, $0) } ?? signature : signature
            // In its own colors (or inked for the border): 自动 effects go against the ink it has.
            if let shape = img.cgImage, let fx = MarkEffectsLayer(effects, shape: shape, rect: r) {
                if let plate = fx.effects.plate {
                    fx.drawPlate(c, color: MarkEffects.color(plate.color, letters: fx.luminance), alpha: CGFloat(max(0, min(1, plate.opacity))) * alpha)
                }
                fx.drawUnder(c, alpha: alpha, letters: fx.luminance)
            }
            img.draw(in: r, blendMode: .normal, alpha: alpha)
        case .gradient(let r, let top, let bottom):
            guard let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [rgbColor(top), rgbColor(bottom)] as CFArray, locations: [0, 1]) else { return }
            c.saveGState()
            c.clip(to: r)
            c.drawLinearGradient(g, start: CGPoint(x: r.midX, y: r.minY), end: CGPoint(x: r.midX, y: r.maxY), options: [])
            c.restoreGState()
        }
    }

    private static func rgbColor(_ c: UIColor) -> CGColor {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        return CGColor(srgbRed: r, green: g, blue: b, alpha: a)
    }

    private static var ci: CIContext { MarkRenderCache.ci }

    /// The photo enlarged to cover `rect`, blurred, and dimmed (dim > 0) or lifted (dim < 0).
    /// Pre-downscales to 360 px in CoreGraphics before CoreImage blur (avoids uploading a 60 MB CGImage to CI)
    /// and uses bilinear upscaling for the already-Gaussian-blurred backdrop (~10x faster on 4K-6K canvases).
    private static func drawBlur(_ c: CGContext, photo: CGImage, in rect: CGRect, strength: CGFloat, dim: CGFloat) {
        let clampedStrength = max(0, min(1, strength))
        let cg: CGImage? = MarkRenderCache.cachedBlur(for: photo, strength: clampedStrength) {
            let small: CGFloat = 360
            let w = CGFloat(photo.width), h = CGFloat(photo.height)
            let k = min(1, small / max(w, h, 1))
            let sw = max(1, Int((w * k).rounded())), sh = max(1, Int((h * k).rounded()))
            let smallCG: CGImage
            if k < 0.99, let cs = CGColorSpace(name: CGColorSpace.sRGB),
               let sc = CGContext(data: nil, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: sw * 4,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                sc.interpolationQuality = .low
                sc.draw(photo, in: CGRect(x: 0, y: 0, width: sw, height: sh))
                smallCG = sc.makeImage() ?? photo
            } else {
                smallCG = photo
            }
            let extent = CGRect(x: 0, y: 0, width: smallCG.width, height: smallCG.height)
            let radius = 4 + 26 * clampedStrength
            let img = CIImage(cgImage: smallCG).clampedToExtent().applyingGaussianBlur(sigma: Double(radius)).cropped(to: extent)
            return ci.createCGImage(img, from: extent)
        }
        guard let cg else { return }
        let ew = CGFloat(cg.width), eh = CGFloat(cg.height)
        let s = max(rect.width / ew, rect.height / eh) * 1.08
        let dw = ew * s, dh = eh * s
        c.saveGState()
        c.clip(to: rect)
        c.interpolationQuality = .low
        UIImage(cgImage: cg).draw(in: CGRect(x: rect.midX - dw / 2, y: rect.midY - dh / 2, width: dw, height: dh))
        if dim > 0 { UIColor(white: 0, alpha: dim).setFill(); c.fill(rect) }
        if dim < 0 { UIColor(white: 1, alpha: -dim).setFill(); c.fill(rect) }
        c.restoreGState()
    }
}
