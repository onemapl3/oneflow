import UIKit

enum BrandWatermark {
    struct Content: Hashable {
        var brand: BrandMark?
        var model: String?
        var params: String?
        var isEmpty: Bool { brand == nil && model == nil && params == nil }
    }

    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 60
        return c
    }()

    /// What the watermark says for this photo: a camera typed in (信息 → 相机) wins over the file's, since a scan
    /// carries the scanner's name; the brand is the one picked, else guessed from the camera.
    static func content(_ style: FrameStyle, _ info: PhotoInfo) -> Content {
        let typed = style.manual.camera.trimmingCharacters(in: .whitespaces)
        let fileCamera = FrameFields.cameraName(make: info.make, model: info.model)
        var c = Content()
        c.model = typed.isEmpty ? fileCamera : typed
        // The watermark's own brand and parameters switch (not the frame's). A camera typed in names the brand.
        if let id = style.markBrand {
            c.brand = BrandMark.byId(id)
        } else {
            c.brand = typed.isEmpty ? (BrandMark.guess(info.make) ?? BrandMark.guess(info.model) ?? BrandMark.guess(fileCamera)) : BrandMark.guess(typed)
        }
        if style.markParams == true {
            var s = style
            s.show.params = true
            c.params = FrameFields.resolve(info, s).params
        }
        return c
    }

    /// The watermark as a transparent picture, or nil when the photo says nothing of its camera and none is typed.
    static func image(_ layout: BrandLayout, style: FrameStyle, info: PhotoInfo) -> UIImage? {
        image(layout, content(style, info))
    }

    static func image(_ layout: BrandLayout, _ c: Content) -> UIImage? {
        guard !c.isEmpty else { return nil }
        let key = "\(layout.rawValue)|\(c.brand?.id ?? "")|\(c.model ?? "")|\(c.params ?? "")" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        let img: UIImage?
        switch layout {
        case .logo: img = logo(c)
        case .model: img = modelLockup(c)
        case .shotOn: img = shotOn(c)
        }
        if let img { cache.setObject(img, forKey: key) }
        return img
    }

    // MARK: layouts

    /// Reference unit: the model's cap height is about this many pixels.
    private static let u: CGFloat = 100

    private static func logo(_ c: Content) -> UIImage? {
        if let b = c.brand { return draw([wordmark(b, height: 1.3 * u)]) }
        guard let model = c.model else { return nil }
        return draw([text(model, size: 1.15 * u, weight: .bold)])
    }

    private static func modelLockup(_ c: Content) -> UIImage? {
        let model = c.model.map { trimmedModel($0, brand: c.brand) }.flatMap { $0.isEmpty ? nil : $0 }
        var column: [Piece] = []
        if let model { column.append(text(model, size: 0.95 * u, weight: .semibold)) }
        if let p = c.params { column.append(text(p, size: 0.56 * u, weight: .regular, kern: 0.04)) }
        let stack = column.isEmpty ? nil : vstack(column, gap: 0.22 * u, align: .leading)
        guard let b = c.brand else { return stack.flatMap { draw([$0]) } }
        let mark = wordmark(b, height: 1.25 * u)
        guard let stack else { return draw([mark]) }
        let ruleHeight = max(mark.size.height, stack.size.height) * 0.86
        return draw([hstack([mark, rule(height: ruleHeight), stack], gap: 0.42 * u)])
    }

    private static func shotOn(_ c: Content) -> UIImage? {
        let name = c.model ?? c.brand?.text
        var lines: [Piece] = []
        if let name {
            lines.append(line([text("Shot on ", size: 0.82 * u, weight: .light), text(name, size: 0.82 * u, weight: .semibold)]))
        }
        if let p = c.params { lines.append(text(p, size: 0.5 * u, weight: .regular, kern: 0.06)) }
        guard !lines.isEmpty else { return nil }
        return draw([vstack(lines, gap: 0.2 * u, align: .center)])
    }

    /// "FUJIFILM X-T5" beside the FUJIFILM wordmark reads "X-T5".
    static func trimmedModel(_ model: String, brand: BrandMark?) -> String {
        guard let brand else { return model }
        var m = model.trimmingCharacters(in: .whitespaces)
        for word in [brand.text, brand.id] where m.lowercased().hasPrefix(word.lowercased() + " ") {
            m = String(m.dropFirst(word.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        return m
    }

    // MARK: pieces

    /// Something drawn at the origin of a box this size.
    private struct Piece {
        var size: CGSize
        var draw: (CGContext, CGPoint) -> Void
    }

    private enum Align { case leading, center }

    private static func text(_ s: String, size: CGFloat, weight: UIFont.Weight, kern: CGFloat = 0) -> Piece {
        let font = UIFont.systemFont(ofSize: size, weight: weight)
        let str = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: UIColor.white, .kern: kern * size])
        let b = str.boundingRect(with: CGSize(width: 10_000, height: 10_000), options: [.usesLineFragmentOrigin], context: nil)
        let box = CGSize(width: ceil(b.width), height: ceil(font.lineHeight))
        return Piece(size: box) { _, o in str.draw(at: o) }
    }

    private static func line(_ parts: [Piece]) -> Piece { hstack(parts, gap: 0) }

    private static func rule(height: CGFloat) -> Piece {
        let w = max(2, (0.05 * u).rounded())
        return Piece(size: CGSize(width: w, height: height)) { c, o in
            c.setFillColor(UIColor.white.cgColor)
            c.fill(CGRect(origin: o, size: CGSize(width: w, height: height)))
        }
    }

    /// The brand's wordmark as the frames draw it (`BrandMark.Face`), in its color when that reads on a photo.
    private static func wordmark(_ b: BrandMark, height h: CGFloat) -> Piece {
        let color = readableColor(b.color)
        if b.face == .dot {
            let d = h * 1.25
            let f = UIFont(name: "Georgia-BoldItalic", size: d * 0.36) ?? .italicSystemFont(ofSize: d * 0.36)
            let str = NSAttributedString(string: b.text, attributes: [.font: f, .foregroundColor: UIColor.white])
            let ts = str.size()
            return Piece(size: CGSize(width: d, height: d)) { c, o in
                c.setFillColor(UIColor(hex: b.color).cgColor)
                c.fillEllipse(in: CGRect(origin: o, size: CGSize(width: d, height: d)))
                // The letters are cut out of the dot, so a one-color look still shows them.
                c.saveGState()
                c.setBlendMode(.clear)
                str.draw(at: CGPoint(x: o.x + (d - ts.width) / 2, y: o.y + (d - ts.height) / 2))
                c.restoreGState()
            }
        }
        let f = FrameRenderer.brandFont(b.face, size: h)
        let str = NSAttributedString(string: b.text, attributes: [.font: f, .foregroundColor: color, .kern: b.kern * h])
        let sz = str.size()
        return Piece(size: CGSize(width: ceil(max(0, sz.width - max(0, b.kern * h))), height: ceil(sz.height))) { _, o in str.draw(at: o) }
    }

    /// The brand color, or white for the near-black ones (they would vanish on a dark photo).
    private static func readableColor(_ hex: String) -> UIColor {
        let c = UIColor(hex: hex)
        var r: CGFloat = 0, g: CGFloat = 0, bl: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &bl, alpha: &a)
        return 0.299 * r + 0.587 * g + 0.114 * bl < 0.3 ? .white : c
    }

    private static func hstack(_ items: [Piece], gap: CGFloat) -> Piece {
        let h = items.map(\.size.height).max() ?? 0
        let w = items.map(\.size.width).reduce(0, +) + gap * CGFloat(max(0, items.count - 1))
        return Piece(size: CGSize(width: w, height: h)) { c, o in
            var x = o.x
            for it in items {
                it.draw(c, CGPoint(x: x, y: o.y + (h - it.size.height) / 2))
                x += it.size.width + gap
            }
        }
    }

    private static func vstack(_ items: [Piece], gap: CGFloat, align: Align) -> Piece {
        let w = items.map(\.size.width).max() ?? 0
        let h = items.map(\.size.height).reduce(0, +) + gap * CGFloat(max(0, items.count - 1))
        return Piece(size: CGSize(width: w, height: h)) { c, o in
            var y = o.y
            for it in items {
                let x = align == .center ? o.x + (w - it.size.width) / 2 : o.x
                it.draw(c, CGPoint(x: x, y: y))
                y += it.size.height + gap
            }
        }
    }

    private static func draw(_ items: [Piece]) -> UIImage? {
        guard let p = items.first else { return nil }
        let pad = 0.12 * u
        let size = CGSize(width: ceil(p.size.width + 2 * pad), height: ceil(p.size.height + 2 * pad))
        guard size.width > 2 * pad, size.height > 2 * pad else { return nil }
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = false
        return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            p.draw(ctx.cgContext, CGPoint(x: pad, y: pad))
        }
    }
}
