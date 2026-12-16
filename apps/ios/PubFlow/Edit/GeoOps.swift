import CoreGraphics
import Foundation

/// A ratio chip in 裁剪. `key` is what goes into `Geo.crop`: "original", "free" or an exact "=a:b".
struct CropRatio: Identifiable, Hashable {
    let label: String
    let key: String
    var id: String { label }

    static let all: [CropRatio] = [
        CropRatio(label: "原比例", key: "original"), CropRatio(label: "自由", key: "free"),
        CropRatio(label: "1:1", key: "=1:1"), CropRatio(label: "4:5", key: "=4:5"), CropRatio(label: "3:4", key: "=3:4"),
        CropRatio(label: "2:3", key: "=2:3"), CropRatio(label: "9:16", key: "=9:16"), CropRatio(label: "16:9", key: "=16:9"),
    ]

    /// "=a:b" -> (a, b); nil for original and free.
    static func parts(_ crop: String) -> (CGFloat, CGFloat)? {
        let key = crop.hasPrefix("=") ? String(crop.dropFirst()) : crop
        return ASPECTS[key]
    }

    /// "=4:5" <-> "=5:4"; other keys unchanged.
    static func swapped(_ crop: String) -> String {
        guard crop.hasPrefix("=") else { return crop }
        let p = crop.dropFirst().split(separator: ":")
        guard p.count == 2 else { return crop }
        let s = "\(p[1]):\(p[0])"
        return ASPECTS[s] != nil ? "=" + s : crop
    }

    /// Whether this chip is the one in use, in either orientation.
    func matches(_ crop: String) -> Bool {
        if key == crop { return true }
        // 9:16 and 16:9 have their own chips; the others light up in both orientations.
        if key == "=9:16" || key == "=16:9" { return false }
        return CropRatio.swapped(key) == crop
    }

    /// The label as it reads now: "5:4" once a 4:5 crop is turned landscape.
    func title(for crop: String) -> String {
        guard matches(crop), crop != key, crop.hasPrefix("=") else { return label }
        return String(crop.dropFirst())
    }
}

extension Geo {
    /// The crop as fractions of the rotated photo (w × h pixels).
    func normBox(_ w: CGFloat, _ h: CGFloat) -> CGRect {
        let r = cropBox(w, h, crop, box)
        return CGRect(x: r.minX / w, y: r.minY / h, width: r.width / w, height: r.height / h)
    }

    /// Keeps a box inside the photo and stores it, or drops it when it is just the centered crop.
    mutating func place(_ r: CGRect, _ w: CGFloat, _ h: CGFloat) {
        var b = r.standardized
        b.size.width = min(max(b.width, 0.05), 1)
        b.size.height = min(max(b.height, 0.05), 1)
        b.origin.x = min(max(b.minX, 0), 1 - b.width)
        b.origin.y = min(max(b.minY, 0), 1 - b.height)
        let centered = Geo(crop: crop, rot: rot).normBox(w, h)
        let same = abs(b.minX - centered.minX) < 0.0005 && abs(b.minY - centered.minY) < 0.0005
            && abs(b.width - centered.width) < 0.0005 && abs(b.height - centered.height) < 0.0005
        box = same && crop != "free" ? nil : [b.minX, b.minY, b.width, b.height].map { (Double($0) * 10000).rounded() / 10000 }
    }

    /// Picks a ratio and keeps the crop around where it was.
    mutating func setRatio(_ key: String, _ w: CGFloat, _ h: CGFloat) {
        let current = normBox(w, h)
        switch key {
        case "original":
            crop = "original"
            box = nil
        case "free":
            crop = "free"
            place(current, w, h)
        default:
            crop = key
            let full = cropRect(w, h, key)
            let size = CGSize(width: full.width / w, height: full.height / h)
            place(CGRect(x: current.midX - size.width / 2, y: current.midY - size.height / 2, width: size.width, height: size.height), w, h)
        }
    }

    /// Portrait <-> landscape for the current ratio.
    mutating func swapOrientation(_ w: CGFloat, _ h: CGFloat) {
        let s = CropRatio.swapped(crop)
        guard s != crop else { return }
        setRatio(s, w, h)
    }

    /// 90° counter-clockwise as seen on screen, like Photos. The crop turns with the photo.
    mutating func rotateCCW() {
        rot = (rot + (flipH == true ? 1 : 3)) % 4
        (horizontal, vertical) = (vertical, horizontal.map { -$0 })
        if let b = box, b.count == 4 { box = [b[1], 1 - b[0] - b[2], b[3], b[2]] }
        crop = CropRatio.swapped(crop)
    }

    /// Mirror left to right as seen on screen. The crop and the straighten angle mirror with it.
    mutating func toggleFlip() {
        flipH = flipH == true ? nil : true
        if let b = box, b.count == 4 { box = [1 - b[0] - b[2], b[1], b[2], b[3]] }
        if straighten != 0 { straighten = -straighten }
        horizontal = horizontal.map { -$0 }
    }

    /// Zoom that keeps a box of aspect `ratio` covered when the photo turns by `degrees` (same as `Renderer`).
    static func straightenZoom(_ degrees: Double, ratio: CGFloat) -> CGFloat {
        let a = degrees * .pi / 180
        return abs(cos(a)) + abs(sin(a)) * max(ratio, 1 / max(ratio, 0.0001))
    }
}
