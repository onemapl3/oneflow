import CoreGraphics
import Foundation

/// One slider in 调整. The raw value is the JSON key and the English name used in accessibility ids.
enum AdjustKey: String, CaseIterable, Identifiable, CodingKey {
    case exposure, brightness, contrast, highlights, shadows, whites, blacks
    case saturation, vibrance, warmth, tint
    case clarity, sharpness, vignette, grain, fade

    var id: String { rawValue }

    var label: String {
        switch self {
        case .exposure: return "曝光"
        case .brightness: return "亮度"
        case .contrast: return "对比度"
        case .highlights: return "高光"
        case .shadows: return "阴影"
        case .whites: return "白色"
        case .blacks: return "黑色"
        case .saturation: return "饱和度"
        case .vibrance: return "自然饱和度"
        case .warmth: return "色温"
        case .tint: return "色调"
        case .clarity: return "清晰度"
        case .sharpness: return "锐化"
        case .vignette: return "暗角"
        case .grain: return "颗粒"
        case .fade: return "褪色"
        }
    }

    var symbol: String {
        switch self {
        case .exposure: return "plusminus.circle"
        case .brightness: return "sun.max"
        case .contrast: return "circle.lefthalf.filled"
        case .highlights: return "circle.tophalf.filled"
        case .shadows: return "circle.bottomhalf.filled"
        case .whites: return "circle"
        case .blacks: return "circle.fill"
        case .saturation: return "drop.halffull"
        case .vibrance: return "triangle.lefthalf.filled"
        case .warmth: return "thermometer.medium"
        case .tint: return "eyedropper.halffull"
        case .clarity: return "rays"
        case .sharpness: return "triangle"
        case .vignette: return "circle.circle"
        case .grain: return "circle.grid.3x3.fill"
        case .fade: return "circle.dotted"
        }
    }

    /// Grain only adds; everything else goes both ways around 0.
    var range: ClosedRange<Double> { self == .grain ? 0...100 : -100...100 }
}

/// Light and color for one photo, like the 调整 sliders in Photos. Every value is 0 when untouched.
/// Saved only with the values that are not 0, and older saves without some keys still decode.
struct Adjust: Codable, Hashable {
    var exposure = 0.0
    var brightness = 0.0
    var contrast = 0.0
    var highlights = 0.0
    var shadows = 0.0
    var whites = 0.0
    var blacks = 0.0
    var saturation = 0.0
    var vibrance = 0.0
    var warmth = 0.0
    var tint = 0.0
    var clarity = 0.0
    var sharpness = 0.0
    var vignette = 0.0
    var grain = 0.0
    var fade = 0.0
    /// 胶片校色 some older photos carry (FilmGrade, frozen): applied first, never set or changed here.
    var film: FilmGrade?

    init() {}

    subscript(k: AdjustKey) -> Double {
        get {
            switch k {
            case .exposure: return exposure
            case .brightness: return brightness
            case .contrast: return contrast
            case .highlights: return highlights
            case .shadows: return shadows
            case .whites: return whites
            case .blacks: return blacks
            case .saturation: return saturation
            case .vibrance: return vibrance
            case .warmth: return warmth
            case .tint: return tint
            case .clarity: return clarity
            case .sharpness: return sharpness
            case .vignette: return vignette
            case .grain: return grain
            case .fade: return fade
            }
        }
        set {
            let v = min(max(newValue, k.range.lowerBound), k.range.upperBound)
            switch k {
            case .exposure: exposure = v
            case .brightness: brightness = v
            case .contrast: contrast = v
            case .highlights: highlights = v
            case .shadows: shadows = v
            case .whites: whites = v
            case .blacks: blacks = v
            case .saturation: saturation = v
            case .vibrance: vibrance = v
            case .warmth: warmth = v
            case .tint: tint = v
            case .clarity: clarity = v
            case .sharpness: sharpness = v
            case .vignette: vignette = v
            case .grain: grain = v
            case .fade: fade = v
            }
        }
    }

    /// Nothing changes the pixels: sliders at 0 and no 胶片校色 on.
    var isNeutral: Bool { film?.isOn != true && AdjustKey.allCases.allSatisfy { self[$0] == 0 } }
    /// The sliders that are not 0, in dial order.
    var changed: [AdjustKey] { AdjustKey.allCases.filter { self[$0] != 0 } }
    /// Cache key: only what changes pixels, e.g. "contrast=30,warmth=-12".
    var key: String {
        let grade = film.flatMap { $0.isOn ? ["film=" + $0.key] : nil } ?? []
        return (grade + changed.map { "\($0.rawValue)=\(fmtNumber(self[$0]))" }).joined(separator: ",")
    }

    private enum ExtraKey: String, CodingKey { case film }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: AdjustKey.self)
        for k in AdjustKey.allCases { self[k] = try c.decodeIfPresent(Double.self, forKey: k) ?? 0 }
        film = try decoder.container(keyedBy: ExtraKey.self).decodeIfPresent(FilmGrade.self, forKey: .film)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: AdjustKey.self)
        for k in changed { try c.encode(self[k], forKey: k) }
        if let film {
            var x = encoder.container(keyedBy: ExtraKey.self)
            try x.encode(film, forKey: .film)
        }
    }

    /// A stable number per photo id (FNV-1a), the same on every launch, unlike `hashValue`.
    static func seed(_ id: String) -> Int {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in id.utf8 {
            h ^= UInt64(b)
            h = h &* 0x100_0000_01b3
        }
        return Int(h % 1_000_003)
    }
}
