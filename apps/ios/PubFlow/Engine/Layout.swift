import CoreGraphics
import Foundation

// Port of apps/web/src/lib/engine.ts `layout()`: recipe -> display list (pure geometry).

struct PhotoFacts: Equatable {
    var make: String?
    var model: String?
    var lens: String?
    var f: Double?
    var s: Double?
    var iso: Double?
    var focal: Double?
    var stock: String?
    var frameNo: String?
    var place: String?
}

enum FontRole { case ui, uibold, edge, hand }
enum TextAlign { case left, right, center }
enum Ink { case dark, light }

enum Op {
    case rect(CGRect, fill: String)
    case rrect(CGRect, radius: CGFloat, fill: String)
    case photo(crop: CGRect, dst: CGRect, clip: CGRect?, radius: CGFloat)
    case text(String, at: CGPoint, size: CGFloat, font: FontRole, fill: String, align: TextAlign, rotate: CGFloat, letter: CGFloat)
    case signature(CGRect, alpha: CGFloat, ink: Ink?)
}

struct DisplayList {
    var size: CGSize
    var bg: String
    var ops: [Op]
    var photoRect: CGRect
    var rot: Int
    var straighten: Double
    var temp: Double
    var tint: Double
    var light: Double
}

/// Crop box for a crop string. "3:4" follows the photo's orientation; "=3:4" means exactly 3:4.
func cropRect(_ sw: CGFloat, _ sh: CGFloat, _ crop: String) -> CGRect {
    let exact = crop.hasPrefix("=")
    let key = exact ? String(crop.dropFirst()) : crop
    guard key != "original", let ar = ASPECTS[key] else { return CGRect(x: 0, y: 0, width: sw, height: sh) }
    var a = ar.0, b = ar.1
    if !exact && sw > sh && a < b { swap(&a, &b) }
    if !exact && sh > sw && a > b { swap(&a, &b) }
    let want = a / b
    if sw / sh > want {
        let w = sh * want
        return CGRect(x: (sw - w) / 2, y: 0, width: w, height: sh)
    }
    let h = sw / want
    return CGRect(x: 0, y: (sh - h) / 2, width: sw, height: h)
}

/// The hand-placed box when there is one, else the centered crop for `crop`.
func cropBox(_ sw: CGFloat, _ sh: CGFloat, _ crop: String, _ box: [Double]?) -> CGRect {
    guard let b = box, b.count == 4, b[2] > 0, b[3] > 0 else { return cropRect(sw, sh, crop) }
    let full = CGRect(x: 0, y: 0, width: sw, height: sh)
    let r = CGRect(x: b[0] * sw, y: b[1] * sh, width: b[2] * sw, height: b[3] * sh).intersection(full)
    return r.isNull || r.width < 1 || r.height < 1 ? cropRect(sw, sh, crop) : r
}

func fitRect(_ sw: CGFloat, _ sh: CGFloat, _ box: CGRect, _ mode: FitMode) -> CGRect {
    let s = mode == .cover ? max(box.width / sw, box.height / sh) : min(box.width / sw, box.height / sh)
    let w = sw * s, h = sh * s
    return CGRect(x: box.minX + (box.width - w) / 2, y: box.minY + (box.height - h) / 2, width: w, height: h)
}

func fmtNumber(_ v: Double) -> String {
    v == v.rounded() ? String(Int(v)) : String(format: "%.1f", v)
}

func fmtShutter(_ s: Double?) -> String {
    guard let s, s > 0 else { return "" }
    if s >= 1 { return fmtNumber(s) + "s" }
    return "1/\(Int((1 / s).rounded()))s"
}

func infoTexts(_ p: PhotoFacts?, _ r: Recipe) -> (String, String) {
    guard let p else { return ("", "") }
    let stock = r.film.stock.isEmpty ? (p.stock ?? "") : r.film.stock
    if !stock.isEmpty {
        return (stock.uppercased(), [p.model, p.place].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "  "))
    }
    let make = p.make ?? "", model = p.model ?? ""
    let firstWord = make.split(separator: " ").first.map { String($0).lowercased() } ?? ""
    let showMake = !make.isEmpty && !model.lowercased().contains(firstWord)
    let left = [showMake ? make : "", model].filter { !$0.isEmpty }.joined(separator: " ")
    var parts: [String] = []
    if let focal = p.focal { parts.append("\(Int(focal.rounded()))mm") }
    if let f = p.f { parts.append("f/" + fmtNumber(f)) }
    let shutter = fmtShutter(p.s)
    if !shutter.isEmpty { parts.append(shutter) }
    if let iso = p.iso { parts.append("ISO\(Int(iso))") }
    return (left.isEmpty ? "OneFlow" : left, parts.joined(separator: "  "))
}

func isDark(_ hex: String) -> Bool {
    let c = rgba(hex)
    return 0.299 * c.r + 0.587 * c.g + 0.114 * c.b < 0.5
}

/// "#RRGGBB" or "#RRGGBBAA" -> components 0...1
func rgba(_ hex: String) -> (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) {
    var s = hex.trimmingCharacters(in: .whitespaces)
    if s.hasPrefix("#") { s.removeFirst() }
    var v: UInt64 = 0
    Scanner(string: s).scanHexInt64(&v)
    if s.count == 8 {
        return (CGFloat((v >> 24) & 255) / 255, CGFloat((v >> 16) & 255) / 255, CGFloat((v >> 8) & 255) / 255, CGFloat(v & 255) / 255)
    }
    return (CGFloat((v >> 16) & 255) / 255, CGFloat((v >> 8) & 255) / 255, CGFloat(v & 255) / 255, 1)
}

func layout(srcW: CGFloat, srcH: CGFloat, recipe r: Recipe, outLong: CGFloat, facts p: PhotoFacts?, wmAspect: CGFloat = 900 / 260) -> DisplayList {
    let rot = ((r.rot % 4) + 4) % 4
    var sw = srcW, sh = srcH
    if rot % 2 == 1 { swap(&sw, &sh) }
    let crop = cropBox(sw, sh, r.crop, r.box)
    let cw = crop.width, ch = crop.height
    var ops: [Op] = []
    var W: CGFloat = 0, H: CGFloat = 0
    var bg = "#000000"
    var photoRect = CGRect.zero

    switch r.frame {
    case .canvas:
        let C = r.canvas
        bg = C.bg
        var ar: (CGFloat, CGFloat)? = C.aspect == "original" ? nil : ASPECTS[C.aspect]
        if let a = ar, C.landscape { ar = (a.1, a.0) }
        let ibRatio: CGFloat = C.info ? 0.085 : 0
        let margin = CGFloat(C.margin)
        if let ar {
            if ar.0 <= ar.1 { H = outLong; W = (H * ar.0 / ar.1).rounded() } else { W = outLong; H = (W * ar.1 / ar.0).rounded() }
        } else {
            let u = min(cw, ch)
            let iw = cw + 2 * margin * u
            let ih = ch + 2 * margin * u + ibRatio * u
            let s = outLong / max(iw, ih)
            W = (iw * s).rounded(); H = (ih * s).rounded()
        }
        let m = min(W, H)
        let pad = (margin * m).rounded()
        let ib = (ibRatio * m).rounded()
        let inner = CGRect(x: pad, y: pad, width: W - 2 * pad, height: H - 2 * pad - ib)
        ops.append(.rect(CGRect(x: 0, y: 0, width: W, height: H), fill: bg))
        photoRect = fitRect(cw, ch, inner, C.fit)
        ops.append(.photo(crop: crop, dst: photoRect, clip: C.fit == .cover ? inner : nil, radius: 0))
        if C.info {
            let dark = isDark(bg)
            let ink = dark ? "#ECEAE6" : "#1D1D1F"
            let sub = dark ? "#ECEAE699" : "#1D1D1F8C"
            let (lt, rt) = infoTexts(p, r)
            let y = photoRect.maxY + (ib + pad) * 0.5
            let fs = max(9, (m * 0.026).rounded())
            ops.append(.text(lt, at: CGPoint(x: photoRect.minX, y: y), size: fs, font: .uibold, fill: ink, align: .left, rotate: 0, letter: 0))
            ops.append(.text(rt, at: CGPoint(x: photoRect.maxX, y: y), size: (fs * 0.86).rounded(), font: .ui, fill: sub, align: .right, rotate: 0, letter: 0))
        }

    case .film:
        let F = r.film
        let stock = F.stock.isEmpty ? (p?.stock ?? "") : F.stock
        let edge = stock.isEmpty ? "" : edgeText(stock)
        let frameNo = F.frame.isEmpty ? (p?.frameNo ?? "") : F.frame
        switch F.style {
        case .narrow:
            let k: CGFloat = 0.035
            let longPhoto = outLong / (1 + (2 * k * min(cw, ch)) / max(cw, ch))
            let s = longPhoto / max(cw, ch)
            let pw = (cw * s).rounded(), ph = (ch * s).rounded()
            let b = max(2, (k * min(pw, ph)).rounded())
            W = pw + 2 * b; H = ph + 2 * b; bg = "#0A0A09"
            ops.append(.rect(CGRect(x: 0, y: 0, width: W, height: H), fill: bg))
            photoRect = CGRect(x: b, y: b, width: pw, height: ph)
            ops.append(.photo(crop: crop, dst: photoRect, clip: nil, radius: max(1, b * 0.3)))
        case .paper:
            let s0 = min(cw, ch) / max(cw, ch)
            let s = (outLong / (1 + 0.12 * s0 + (cw > ch ? 0 : 0.14 * s0))) / max(cw, ch)
            let pw = (cw * s).rounded(), ph = (ch * s).rounded()
            let m = min(pw, ph)
            let side = (0.06 * m).rounded(), top = side, bot = (0.2 * m).rounded()
            W = pw + 2 * side; H = ph + top + bot; bg = "#F3F0E8"
            ops.append(.rect(CGRect(x: 0, y: 0, width: W, height: H), fill: bg))
            photoRect = CGRect(x: side, y: top, width: pw, height: ph)
            ops.append(.photo(crop: crop, dst: photoRect, clip: nil, radius: 0))
            let note = F.note.isEmpty ? (p?.place ?? "") : F.note
            if !note.isEmpty {
                ops.append(.text(note, at: CGPoint(x: side, y: top + ph + bot * 0.5), size: (m * 0.05).rounded(), font: .hand, fill: "#4D4A45", align: .left, rotate: 0, letter: 0))
            }
            if !edge.isEmpty {
                let short = edge.replacingOccurrences(of: "KODAK ", with: "").replacingOccurrences(of: "FUJIFILM ", with: "")
                ops.append(.text(short, at: CGPoint(x: W - side, y: top + ph + bot * 0.5), size: (m * 0.026).rounded(), font: .edge, fill: "#8B8578", align: .right, rotate: 0, letter: 1.5))
            }
        case .sprocket:
            let portrait = ch > cw
            let pl = portrait ? ch : cw, ps = portrait ? cw : ch
            let k0 = ps / 24
            let U0 = pl + 2 * 2.2 * k0 + 2 * 5 * k0, V0 = ps * (35.0 / 24.0)
            let s = outLong / max(U0, V0)
            let k = k0 * s, P = pl * s, S = ps * s
            let U = (U0 * s).rounded(), V = (V0 * s).rounded()
            var strip: [Op] = []
            let pu = (U - P) / 2, pv = (V - S) / 2
            strip.append(.rect(CGRect(x: 0, y: 0, width: U, height: V), fill: "#0D0C0B"))
            strip.append(.rect(CGRect(x: 0, y: pv, width: pu - 2.2 * k, height: S), fill: "#1B1916"))
            strip.append(.rect(CGRect(x: pu + P + 2.2 * k, y: pv, width: U - (pu + P + 2.2 * k), height: S), fill: "#1B1916"))
            let holeW = 2.8 * k, holeH = 1.98 * k, pitch = 4.75 * k, edgeOff = 2.0 * k
            var u = pitch * 0.35
            while u < U {
                strip.append(.rrect(CGRect(x: u, y: edgeOff, width: holeW, height: holeH), radius: 0.5 * k, fill: "#E7E1D3"))
                strip.append(.rrect(CGRect(x: u, y: V - edgeOff - holeH, width: holeW, height: holeH), radius: 0.5 * k, fill: "#E7E1D3"))
                u += pitch
            }
            let ts = max(6, 1.25 * k), amber = "#E39B3D"
            if !edge.isEmpty {
                strip.append(.text(edge, at: CGPoint(x: pu + P * 0.08, y: edgeOff * 0.5), size: ts, font: .edge, fill: amber, align: .left, rotate: 0, letter: 1))
            }
            if !frameNo.isEmpty {
                strip.append(.text(frameNo + "  >  " + frameNo + "A", at: CGPoint(x: pu + P * 0.72, y: edgeOff * 0.5), size: ts, font: .edge, fill: amber, align: .left, rotate: 0, letter: 1))
            }
            if !edge.isEmpty {
                let two = edge.split(separator: " ").prefix(2).joined(separator: " ")
                strip.append(.text(two, at: CGPoint(x: pu + P * 0.42, y: V - edgeOff * 0.5), size: ts, font: .edge, fill: amber, align: .left, rotate: 0, letter: 1))
            }
            if !portrait {
                W = U; H = V
                ops.append(contentsOf: strip)
                photoRect = CGRect(x: pu, y: pv, width: P, height: S)
            } else {
                W = V; H = U
                for o in strip {
                    switch o {
                    case let .rect(rc, fill):
                        ops.append(.rect(CGRect(x: V - rc.minY - rc.height, y: rc.minX, width: rc.height, height: rc.width), fill: fill))
                    case let .rrect(rc, radius, fill):
                        ops.append(.rrect(CGRect(x: V - rc.minY - rc.height, y: rc.minX, width: rc.height, height: rc.width), radius: radius, fill: fill))
                    case let .text(t, at, size, font, fill, align, _, letter):
                        ops.append(.text(t, at: CGPoint(x: V - at.y, y: at.x), size: size, font: font, fill: fill, align: align, rotate: 90, letter: letter))
                    default:
                        ops.append(o)
                    }
                }
                photoRect = CGRect(x: pv, y: pu, width: S, height: P)
            }
            bg = "#0D0C0B"
            ops.append(.photo(crop: crop, dst: photoRect, clip: nil, radius: 0))
        }

    case .none:
        let s = outLong / max(cw, ch)
        W = (cw * s).rounded(); H = (ch * s).rounded()
        photoRect = CGRect(x: 0, y: 0, width: W, height: H)
        ops.append(.photo(crop: crop, dst: photoRect, clip: nil, radius: 0))
    }

    if r.wm.on {
        let pos = photoRect.height > photoRect.width ? r.wm.P : r.wm.L
        let anchor = r.wm.anchor == .photo ? photoRect : CGRect(x: 0, y: 0, width: W, height: H)
        var ww = anchor.width * CGFloat(pos.size), wh = ww / wmAspect
        // A square or tall picture mark gets at most the height of a wide one.
        if wh > ww * 0.6 { wh = ww * 0.6; ww = wh * wmAspect }
        let cx = anchor.minX + anchor.width * CGFloat(pos.x), cy = anchor.minY + anchor.height * CGFloat(pos.y)
        let onFrame = r.frame != .none && !photoRect.contains(CGPoint(x: cx, y: cy))
        let ink: Ink? = onFrame ? (isDark(bg) ? .light : .dark) : nil
        ops.append(.signature(CGRect(x: cx - ww / 2, y: cy - wh / 2, width: ww, height: wh), alpha: CGFloat(pos.opacity), ink: ink))
    }

    return DisplayList(size: CGSize(width: W, height: H), bg: bg, ops: ops, photoRect: photoRect,
                       rot: rot, straighten: r.straighten, temp: r.temp, tint: r.tint, light: r.light)
}

/// Long edge to export at for a platform: Xiaohongshu keeps the short edge at 1440 or less.
func exportLong(for size: CGSize, xhs: Bool) -> CGFloat {
    let a = size.width / max(1, size.height)
    if xhs { return min(2560, a >= 1 ? 1440 * a : 1440 / a).rounded() }
    return 2560
}
