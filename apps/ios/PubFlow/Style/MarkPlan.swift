import UIKit

/// How a 水印套件 mark is sized and placed (the watermark tool's place()); nil in layout: the picture and text rules.
struct SignFit: Equatable {
    /// Width ÷ height of the mark.
    var aspect: CGFloat
    /// The leaf is sized by its height, the wordmark by its width.
    var heightBased: Bool
    /// Margin from the photo's edge, as a fraction of its short side.
    var margin: CGFloat
    /// Where the letters' centre sits across the mark (0…1), so centred places centre the word, not word and leaf.
    var centerX: CGFloat
    var bottomMarginScale: CGFloat = 1
    /// Expanded width relative to the same lettering at its original spacing.
    var trackingWidthScale: CGFloat = 1

    /// The mark's rect for a place inside `vis` (any units), `size` a fraction of vis's short side.
    func rect(in vis: CGRect, size: CGFloat, place: SignPlace) -> CGRect {
        let short = min(vis.width, vis.height)
        var w: CGFloat, h: CGFloat
        if heightBased {
            h = size * short
            w = h * aspect
        } else {
            w = size * short * trackingWidthScale
            h = w / max(aspect, 0.01)
        }
        // Never wider or taller than the photo.
        let k = min(1, vis.width * 0.98 / max(w, 0.01), vis.height * 0.98 / max(h, 0.01))
        w *= k
        h *= k
        let mg = margin * short
        let cell = place.cell
        var x: CGFloat
        switch cell.x {
        case -1: x = vis.minX + mg
        case 1: x = vis.maxX - w - mg
        default: x = vis.midX - centerX * w
        }
        var y: CGFloat
        if let band = place.band {
            y = vis.minY + vis.height * band - h / 2
        } else {
            switch cell.y {
            case -1: y = vis.minY + mg
            case 1: y = vis.maxY - h - mg * bottomMarginScale
            default: y = vis.midY - h / 2
            }
        }
        x = min(max(x, vis.minX), vis.maxX - w)
        y = min(max(y, vis.minY), vis.maxY - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }
}

/// How one render draws the signature when a 水印套件 is the signature, or a picture/text has a look (MarkPainter).
/// Nil from `make`: the signature is drawn as before.
struct MarkPlan {
    var painter: MarkPainter
    /// Width ÷ height, for layout.
    var aspect: CGFloat
    /// Kit sizing and placement; nil keeps the picture rules.
    var fit: SignFit?
    /// 自动避开主体, decided for this photo.
    var place: SignPlace?
    /// The mark as built for the layout (a kit's at 1200 wide, or the picture), for where its effects reach.
    var shape: CGImage?

    /// `picture`: what a camera brand watermark draws (`BrandWatermark`), in place of the signature.
    static func make(style: FrameStyle, signature: SignatureSettings, info: PhotoInfo, photo: CGImage, picture: UIImage? = nil) -> MarkPlan? {
        guard style.sign || style.template == .signature else { return nil }
        let use = style.markUse ?? .quiet
        let bottomScale = min(1, CGFloat(photo.height) / CGFloat(photo.width))
        if let kit = signature.markKit {
            let cal = Calendar.current
            let year = cal.component(.year, from: info.date ?? Date())
            let part = use.part
            let req = MarkRequest(part: part,
                                  tiny: part == .lockup ? MarkRequest.tiny(style: style.markTiny, kit: kit, year: year, use: use) : nil,
                                  captionHeight: style.captionHeight(for: use),
                                  wordTracking: style.wordTracking, captionTracking: style.captionTracking,
                                  wordWeight: style.wordWeight, captionWeight: style.captionWeight,
                                  with: part == .leaf ? nil : nonEmpty(style.markWith),
                                  role: part == .leaf ? nil : nonEmpty(style.markRole))
            guard let m = MarkKits.mask(kit, req, width: 1200) else { return nil }
            let aspect = CGFloat(m.image.width) / CGFloat(max(1, m.image.height))
            var trackingWidthScale: CGFloat = 1
            if (req.wordTracking ?? 0) != 0 || (req.captionTracking ?? 0) != 0 || (req.wordWeight ?? 0) != 0 {
                var untracked = req
                untracked.wordWeight = nil
                untracked.wordTracking = nil
                untracked.captionTracking = nil
                if let base = MarkKits.mask(kit, untracked, width: 1200) {
                    trackingWidthScale = CGFloat(m.image.width) / CGFloat(base.image.width)
                }
            }
            let fit = SignFit(aspect: aspect, heightBased: part == .leaf, margin: CGFloat(use.margin),
                              centerX: m.centerX / CGFloat(max(1, m.image.width)), bottomMarginScale: bottomScale, trackingWidthScale: trackingWidthScale)
            var look = style.markLook ?? .auto
            if look == .original { look = .auto }  // a kit has no colors of its own
            var painter = MarkPainter(source: .kit(kit, req), look: look, use: use,
                                      opacity: (style.markAutoOpacity ?? true) ? nil : style.signOpacity, photo: photo, trackingWidthScale: trackingWidthScale)
            painter.color = style.markColor.map { UIColor(hex: $0) }
            painter.effects = style.markEffects
            return MarkPlan(painter: painter, aspect: aspect, fit: fit,
                            place: style.signCenter == nil && style.signPlace == .auto ? calmest(use, fit: fit, size: CGFloat(style.signSize), photo: photo) : nil,
                            shape: m.image)
        }
        // A picture or the text, given a look; without one (or 原色) it is drawn as it always was.
        guard let look = style.markLook, look != .original else { return nil }
        let img = picture ?? Signature.image(signature, tracking: style.wordTracking ?? 0, weight: style.wordWeight ?? 0, fullInk: style.markAutoOpacity == false)
        let aspect = img.size.width / max(img.size.height, 1)
        var painter = MarkPainter(source: .picture(img), look: look, use: use,
                                  opacity: style.markAutoOpacity == true ? nil : style.signOpacity, photo: photo)
        painter.color = style.markColor.map { UIColor(hex: $0) }
        painter.effects = style.markEffects
        let widthScale = signature.image == nil && picture == nil ? img.size.width / Signature.textCanvas.width : 1
        let probe = SignFit(aspect: aspect, heightBased: false, margin: 0.035, centerX: 0.5, bottomMarginScale: bottomScale, trackingWidthScale: widthScale)
        return MarkPlan(painter: painter, aspect: aspect, fit: nil,
                        place: style.signCenter == nil && style.signPlace == .auto ? calmest(use, fit: probe, size: CGFloat(style.signSize) * 1.25, photo: photo) : nil,
                        shape: img.cgImage)
    }

    /// The usage's spot where the photo is calmest (least gradient); earlier spots are preferred a little,
    /// as in the watermark tool.
    static func calmest(_ use: MarkUse, fit: SignFit, size: CGFloat, photo: CGImage) -> SignPlace {
        let places = use.autoPlaces
        guard let g = MarkPainter.gray(photo) else { return places[0] }
        let W = CGFloat(photo.width), H = CGFloat(photo.height)
        var best = places[0], score = Double.infinity
        for (i, p) in places.enumerated() {
            let r = fit.rect(in: CGRect(x: 0, y: 0, width: W, height: H), size: size, place: p)
            let unit = CGRect(x: r.minX / W, y: r.minY / H, width: r.width / W, height: r.height / H)
            let sc = MarkPainter.busyness(g.px, g.w, g.h, unit) * (1 + 0.08 * Double(i))
            if sc < score {
                score = sc
                best = p
            }
        }
        return best
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespaces), !t.isEmpty else { return nil }
        return t
    }
}
