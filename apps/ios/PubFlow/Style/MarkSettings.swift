import CoreGraphics
import Foundation

struct MarkSettings: Codable, Hashable {
    var sign = true
    /// Which signature: nil (older saves) uses the app's signature settings as they are.
    var source: SignatureSource?
    var markUse: MarkUse?
    var signSize = 0.18
    var signOpacity = 1.0
    var markLook: MarkLook?
    var markAutoOpacity: Bool?
    var signPlace: SignPlace = .bottomCenter
    var signCenter: CGPoint?
    var markPlacements: [String: MarkPlacement]?
    var wordWeight: Double?
    var captionWeight: Double?
    var wordTracking: Double?
    var captionTracking: Double?
    var quietCaptionHeight: Double?
    var markCaptionHeight: Double?
    var markTiny: String?
    var markWith: String?
    var markRole: String?
    /// A camera brand watermark's brand (`BrandMark.id`; nil: read from the camera typed in or the photo) and whether
    /// it prints the parameters. Its own, not the frame's (the frame's brand and 参数 stay as they are).
    var markBrand: String?
    var markParams: Bool?
    /// 自选: the color the letters are inked in ("#RRGGBB"), with `markLook` `.color`.
    var markColor: String?
    /// 阴影、描边、背景 (`MarkEffects`); nil: none.
    var markEffects: MarkEffects?

    init() {}

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let def = MarkSettings()
        sign = (try? c.decodeIfPresent(Bool.self, forKey: .sign)) ?? def.sign
        source = try? c.decodeIfPresent(SignatureSource.self, forKey: .source)
        markUse = try? c.decodeIfPresent(MarkUse.self, forKey: .markUse)
        signSize = (try? c.decodeIfPresent(Double.self, forKey: .signSize)) ?? def.signSize
        signOpacity = (try? c.decodeIfPresent(Double.self, forKey: .signOpacity)) ?? def.signOpacity
        markLook = try? c.decodeIfPresent(MarkLook.self, forKey: .markLook)
        markAutoOpacity = try? c.decodeIfPresent(Bool.self, forKey: .markAutoOpacity)
        signPlace = (try? c.decodeIfPresent(SignPlace.self, forKey: .signPlace)) ?? def.signPlace
        signCenter = try? c.decodeIfPresent(CGPoint.self, forKey: .signCenter)
        markPlacements = try? c.decodeIfPresent([String: MarkPlacement].self, forKey: .markPlacements)
        wordWeight = try? c.decodeIfPresent(Double.self, forKey: .wordWeight)
        captionWeight = try? c.decodeIfPresent(Double.self, forKey: .captionWeight)
        wordTracking = try? c.decodeIfPresent(Double.self, forKey: .wordTracking)
        captionTracking = try? c.decodeIfPresent(Double.self, forKey: .captionTracking)
        quietCaptionHeight = try? c.decodeIfPresent(Double.self, forKey: .quietCaptionHeight)
        markCaptionHeight = try? c.decodeIfPresent(Double.self, forKey: .markCaptionHeight)
        markTiny = try? c.decodeIfPresent(String.self, forKey: .markTiny)
        markWith = try? c.decodeIfPresent(String.self, forKey: .markWith)
        markRole = try? c.decodeIfPresent(String.self, forKey: .markRole)
        markBrand = try? c.decodeIfPresent(String.self, forKey: .markBrand)
        markParams = try? c.decodeIfPresent(Bool.self, forKey: .markParams)
        markColor = try? c.decodeIfPresent(String.self, forKey: .markColor)
        markEffects = (try? c.decodeIfPresent(MarkEffects.self, forKey: .markEffects)).flatMap { $0.isEmpty ? nil : $0 }
    }

    private enum CodingKeys: String, CodingKey {
        case sign, source, markUse, signSize, signOpacity, markLook, markAutoOpacity, signPlace, signCenter, markPlacements
        case wordWeight, captionWeight, wordTracking, captionTracking, quietCaptionHeight, markCaptionHeight
        case markTiny, markWith, markRole, markBrand, markParams, markColor, markEffects
    }

    static func builtin(_ use: MarkUse) -> MarkSettings {
        var m = MarkSettings()
        m.markUse = use
        m.signPlace = use.place
        m.markLook = .auto
        m.markAutoOpacity = true
        switch use {
        case .quiet:
            m.signSize = 0.18
            m.wordWeight = -0.15
            m.wordTracking = 0.08
            m.quietCaptionHeight = 0.42
            m.captionWeight = 0.15
        case .cover:
            m.signSize = 0.42
            m.wordWeight = -0.15
            m.wordTracking = 0.08
            m.markCaptionHeight = 0.3
        case .veil:
            m.signSize = 0.62
            m.wordWeight = -0.45
            m.wordTracking = 0.35
        case .leaf:
            m.signSize = use.size
        }
        return m
    }

    static func text(_ face: SignatureStyle) -> MarkSettings {
        var m = MarkSettings()
        m.sign = true
        m.source = .text(face)
        m.markLook = .auto
        m.markAutoOpacity = true
        m.signPlace = .bottomCenter
        switch face {
        case .script: m.signSize = 0.30
        case .serif: m.signSize = 0.26
        case .sans:
            m.signSize = 0.22
            m.wordTracking = 0.12
        }
        return m
    }

    /// The camera's brand from the photo (or typed in), drawn in one of `BrandLayout`.
    static func brand(_ layout: BrandLayout) -> MarkSettings {
        var m = MarkSettings()
        m.sign = true
        m.source = .brand(layout)
        m.markLook = .auto
        m.markAutoOpacity = true
        m.markParams = layout == .logo ? nil : true
        switch layout {
        case .logo:
            m.signSize = 0.16
            m.signPlace = .bottomRight
        case .model:
            m.signSize = 0.34
            m.signPlace = .bottomLeft
        case .shotOn:
            m.signSize = 0.38
            m.signPlace = .bottomCenter
        }
        return m
    }

    /// An imported picture, in its own colors, small in the corner.
    static func image(_ name: String) -> MarkSettings {
        var m = MarkSettings()
        m.sign = true
        m.source = .image(name)
        m.markLook = .original
        m.markAutoOpacity = false
        m.signSize = 0.22
        m.signPlace = .bottomRight
        return m
    }

    var templateID: String? {
        guard let source else { return markUse?.rawValue }
        switch source.kind {
        case .kit: return "kit.\(source.id).\((markUse ?? .quiet).kind.rawValue)"
        case .text: return "text.\(source.id)"
        case .brand: return "brand.\(source.id)"
        case .image: return "image.\(source.id)"
        }
    }

    /// Copies one part from `o`.
    mutating func take(_ f: MarkField, from o: MarkSettings) {
        switch f {
        case .sign: sign = o.sign
        case .source: source = o.source
        case .use: markUse = o.markUse
        case .size: signSize = o.signSize
        case .opacity:
            signOpacity = o.signOpacity
            markAutoOpacity = o.markAutoOpacity
        case .look:
            markLook = o.markLook
            markColor = o.markColor
        case .effects: markEffects = o.markEffects
        case .place:
            signPlace = o.signPlace
            signCenter = o.signCenter
            markPlacements = o.markPlacements
        case .wordWeight: wordWeight = o.wordWeight
        case .captionWeight: captionWeight = o.captionWeight
        case .wordTracking: wordTracking = o.wordTracking
        case .captionTracking: captionTracking = o.captionTracking
        case .captionHeight:
            quietCaptionHeight = o.quietCaptionHeight
            markCaptionHeight = o.markCaptionHeight
        case .tiny: markTiny = o.markTiny
        case .credit:
            markWith = o.markWith
            markRole = o.markRole
        case .brandMark:
            markBrand = o.markBrand
            markParams = o.markParams
        }
    }

    /// The parts where this watermark is not `o`.
    func fields(differingFrom o: MarkSettings) -> Set<MarkField> {
        Set(MarkField.allCases.filter { f in
            var a = o
            a.take(f, from: self)
            return a != o
        })
    }
}

/// The parts of a watermark one photo can set its own way.
enum MarkField: String, Codable, CaseIterable {
    case sign, source, use, size, opacity, look, place, wordWeight, captionWeight, wordTracking, captionTracking, captionHeight, tiny, credit
    /// A camera brand watermark's brand and parameters switch.
    case brandMark
    /// 阴影、描边、背景.
    case effects

    static let keptByPhoto: Set<MarkField> = [.size, .place]
}

/// What one photo of a post sets its own way (全屏预览 → 调这张), part by part; the rest follows the post's watermark,
/// so changing that later still reaches the photo where it set nothing of its own.
struct PhotoMark: Codable, Hashable {
    var fields: Set<MarkField>
    var values: MarkSettings

    func applied(to m: MarkSettings) -> MarkSettings {
        var out = m
        for f in fields { out.take(f, from: values) }
        return out
    }

    /// What is left once 样式 has set `parts` for every photo; nil when nothing is.
    func without(_ parts: Set<MarkField>) -> PhotoMark? {
        let left = fields.subtracting(parts)
        return left.isEmpty ? nil : PhotoMark(fields: left, values: values)
    }

    /// The parts `parts` of it alone; nil when it sets none of them.
    func only(_ parts: Set<MarkField>) -> PhotoMark? {
        let kept = fields.intersection(parts)
        return kept.isEmpty ? nil : PhotoMark(fields: kept, values: values)
    }

    /// What a photo's own watermark settings still do: its size and position (`MarkField.keptByPhoto`).
    var used: PhotoMark? { only(MarkField.keptByPhoto) }

    static func saving(_ existing: PhotoMark?, draft: MarkSettings, changed: Set<MarkField>, reverted: Bool,
                       legacyPlace: MarkPlacement?) -> PhotoMark? {
        var fields = existing?.fields ?? []
        var values = existing?.values ?? draft
        if reverted { fields.subtract(MarkField.keptByPhoto) }
        if let legacyPlace, !reverted, !fields.contains(.place), !changed.contains(.place) {
            values.signPlace = legacyPlace.place
            values.signCenter = legacyPlace.center
            values.markPlacements = nil
            fields.insert(.place)
        }
        for f in changed { values.take(f, from: draft) }
        fields.formUnion(changed)
        return fields.isEmpty ? nil : PhotoMark(fields: fields, values: values)
    }
}

/// 我的水印: a watermark saved under a name (水印 → 存为我的水印, or a picture imported), applied alone, whatever the
/// frame.
struct SavedMark: Codable, Hashable, Identifiable {
    var id = UUID()
    var name: String
    var mark: MarkSettings
}

extension MarkSettings {
    /// What the watermark is called: 落款 (a kit's 用法), 手写签名, 品牌型号, 图片水印. `fallback`: the signature it draws
    /// when it names none (the settings').
    func label(_ fallback: SignatureSource) -> String {
        let src = source ?? fallback
        switch src.kind {
        case .kit: return (markUse ?? .quiet).label
        case .text: return (SignatureStyle(rawValue: src.id) ?? .script).label + "签名"
        case .brand: return (BrandLayout(rawValue: src.id) ?? .logo).label
        case .image: return "图片水印"
        }
    }
}

struct SignatureSource: Codable, Hashable {
    enum Kind: String, Codable { case kit, text, image, brand }
    var kind: Kind
    /// The kit's id, the typeface (`SignatureStyle`), the picture's file in MarkStore, or the layout (`BrandLayout`).
    var id: String

    static func kit(_ id: String) -> SignatureSource { SignatureSource(kind: .kit, id: id) }
    static func text(_ face: SignatureStyle) -> SignatureSource { SignatureSource(kind: .text, id: face.rawValue) }
    static func image(_ name: String) -> SignatureSource { SignatureSource(kind: .image, id: name) }
    static func brand(_ layout: BrandLayout) -> SignatureSource { SignatureSource(kind: .brand, id: layout.rawValue) }
}

/// How a camera brand watermark is laid out (as on the photo in apps like 边框水印大师).
enum BrandLayout: String, Codable, CaseIterable, Identifiable {
    /// The brand's wordmark alone.
    case logo
    /// The wordmark, a thin rule, the model; the shooting parameters under the model.
    case model
    /// "SHOT ON" and the model; the parameters under them.
    case shotOn
    var id: String { rawValue }
    var label: String {
        switch self {
        case .logo: return "品牌标志"
        case .model: return "品牌型号"
        case .shotOn: return "Shot on"
        }
    }
}

/// One watermark to pick in 样式 → 水印, with what it starts as.
struct MarkTemplate: Identifiable, Hashable {
    enum Group: Hashable {
        /// A 水印套件, by its id.
        case kit(String)
        case text, brand
    }
    let id: String
    let name: String
    let group: Group
    let start: MarkSettings
}

enum MarkTemplates {
    /// Every built-in watermark: each installed kit's three kinds (落款, 大字标, 枫叶), the name in three typefaces, the
    /// camera brand in three layouts.
    static func all(kits: [MarkKit]) -> [MarkTemplate] {
        var out: [MarkTemplate] = []
        for kit in kits {
            for use in MarkUse.kinds {
                var m = MarkSettings.builtin(use)
                m.source = .kit(kit.id)
                out.append(MarkTemplate(id: m.templateID ?? use.rawValue, name: use.label, group: .kit(kit.id), start: m))
            }
        }
        for face in SignatureStyle.allCases {
            let m = MarkSettings.text(face)
            out.append(MarkTemplate(id: m.templateID ?? face.rawValue, name: face.label + "签名", group: .text, start: m))
        }
        for layout in BrandLayout.allCases {
            let m = MarkSettings.brand(layout)
            out.append(MarkTemplate(id: m.templateID ?? layout.rawValue, name: layout.label, group: .brand, start: m))
        }
        return out
    }
}

extension SignatureSettings {
    func resolved(for source: SignatureSource?) -> SignatureSettings {
        guard let source else { return self }
        var s = self
        switch source.kind {
        case .kit:
            s.kit = source.id
        case .text:
            s.kit = nil
            s.image = nil
            s.style = SignatureStyle(rawValue: source.id) ?? .script
        case .image:
            s.kit = nil
            s.image = source.id
        case .brand:
            s.kit = nil
            s.image = nil
        }
        return s
    }

    /// The source these settings stand for (what an older watermark without one draws).
    var source: SignatureSource {
        if let kit { return .kit(kit) }
        if let image { return .image(image) }
        return .text(style)
    }
}
