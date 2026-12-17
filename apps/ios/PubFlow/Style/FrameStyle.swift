import CoreGraphics
import Foundation

// 合集「样式」: one frame + watermark template, applied to every photo of a collection.
// Pure data. FrameRenderer draws it; StyleEditor edits it.

/// The built-in templates. Raw values are stable ids (saved in JSON and used in accessibility ids: `tpl-<id>`).
/// New cases go at the end: a preset's id is derived from its position.
enum FrameTemplate: String, Codable, CaseIterable, Identifiable {
    case none
    case bar
    case barCenter
    case barDate
    case gallery
    case white
    case black
    case glass
    case film135
    case scan
    case polaroid
    case signature
    case retroDate
    case barDark
    case barLogo
    case shotOn
    case overlay
    case cornerMark
    case blurBar
    case colorFrame
    case mat
    case magazine
    case cinema
    case textMark
    case film120
    case slide
    case stamp
    case filmInfo
    case barTint

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none: return "无边框"
        case .bar: return "参数条·左右"
        case .barCenter: return "参数条·居中"
        case .barDate: return "参数条·日期坐标"
        case .gallery: return "居中留白"
        case .white: return "极简白边"
        case .black: return "极简黑边"
        case .glass: return "毛玻璃"
        case .film135: return "135 胶片"
        case .scan: return "扫描片框"
        case .polaroid: return "拍立得"
        case .signature: return "签名水印"
        case .retroDate: return "复古日期"
        case .barDark: return "参数条·黑底"
        case .barLogo: return "参数条·品牌在左"
        case .shotOn: return "极简一行"
        case .overlay: return "照片内参数"
        case .cornerMark: return "机型角标"
        case .blurBar: return "毛玻璃参数"
        case .colorFrame: return "取色边框"
        case .mat: return "卡纸画框"
        case .magazine: return "杂志封面"
        case .cinema: return "电影宽幅"
        case .textMark: return "文字水印"
        case .film120: return "120 胶片"
        case .slide: return "幻灯片框"
        case .stamp: return "邮票"
        case .filmInfo: return "胶片信息"
        case .barTint: return "参数条·取色"
        }
    }

    /// Short label for the template strip.
    var short: String {
        switch self {
        case .bar: return "参数条"
        case .barCenter: return "居中参数"
        case .barDate: return "日期坐标"
        case .barDark: return "黑底参数"
        case .barLogo: return "品牌在左"
        case .barTint: return "取色参数"
        default: return label
        }
    }

    var group: FrameGroup {
        switch self {
        case .bar, .barDark, .barTint, .barCenter, .barDate, .barLogo, .shotOn, .gallery, .filmInfo, .overlay, .cornerMark, .blurBar,
             .retroDate: return .params
        case .none, .white, .black, .colorFrame, .mat, .glass, .polaroid, .magazine, .cinema, .stamp: return .border
        case .film135, .film120, .scan, .slide: return .film
        case .signature, .textMark: return .mark
        }
    }

    /// The order of the template strip: by group, the most used first.
    static let ordered: [FrameTemplate] = FrameGroup.allCases.flatMap { g in allCases.filter { $0.group == g } }
    /// The 边框 strip: 签名水印 and 文字水印 are not frames (words on the photo are set in 水印: the name in type).
    static let strip: [FrameTemplate] = ordered.filter { $0 != .signature && $0 != .textMark }

    enum InfoRow: CaseIterable {
        case camera, lens, params, film, location, date, gps, custom
    }

    var infoRows: [InfoRow] {
        if showsFields { return [.camera, .lens, .params, .film, .location, .date, .gps] + (takesCustom ? [.custom] : []) }
        switch self {
        case .film135, .film120, .scan: return [.film]
        case .slide: return [.film, .date, .custom]
        case .polaroid, .mat, .magazine, .cinema: return [.date, .location, .custom]
        case .retroDate: return [.date]
        default: return takesCustom ? [.custom] : []
        }
    }

    /// The photo fills a fixed canvas edge to edge (cropped) instead of sitting on a background.
    var fillsCanvas: Bool {
        switch self {
        case .none, .signature, .retroDate, .overlay, .cornerMark, .magazine, .textMark: return true
        default: return false
        }
    }
    /// Has an adjustable equal border.
    var hasBorder: Bool {
        switch self {
        case .white, .black, .bar, .barCenter, .barDate, .gallery, .glass, .polaroid,
             .barDark, .barTint, .barLogo, .shotOn, .filmInfo, .blurBar, .colorFrame, .mat, .cinema, .stamp: return true
        default: return false
        }
    }
    /// Takes the 底边加宽 slider (an extra bottom border).
    var hasBottom: Bool {
        switch self {
        case .white, .black, .glass, .colorFrame, .mat, .shotOn, .blurBar: return true
        default: return false
        }
    }
    /// Rounded corners and a drop shadow on the photo make sense.
    var hasCorners: Bool {
        switch self {
        case .white, .black, .bar, .barCenter, .barDate, .gallery, .glass, .barDark, .barTint, .barLogo, .shotOn, .filmInfo, .blurBar, .colorFrame: return true
        default: return false
        }
    }
    /// Shows camera fields (brand, model, params).
    var showsFields: Bool {
        switch self {
        case .bar, .barCenter, .barDate, .gallery, .barDark, .barTint, .barLogo, .shotOn, .filmInfo, .overlay, .cornerMark, .blurBar: return true
        default: return false
        }
    }
    /// Draws the brand mark (so the 品牌 choice matters).
    var showsBrand: Bool {
        switch self {
        case .bar, .barCenter, .barDate, .gallery, .barDark, .barTint, .barLogo, .overlay, .cornerMark, .blurBar: return true
        default: return false
        }
    }
    /// Has a place for the 自定义文字 line.
    var takesCustom: Bool {
        switch self {
        case .none, .signature, .retroDate, .film135, .film120, .scan, .overlay, .cornerMark, .barCenter: return false
        default: return true
        }
    }
    var hasBlur: Bool { self == .glass || self == .blurBar }
}

/// Groups of the template strip.
enum FrameGroup: String, CaseIterable, Identifiable {
    case params, border, film, mark
    var id: String { rawValue }
    var label: String {
        switch self {
        case .params: return "参数"
        case .border: return "留白"
        case .film: return "胶片"
        case .mark: return "标注"
        }
    }
}

enum MarkOrientation: String {
    case landscape, portrait, square

    init(ratio: CGFloat) {
        self = ratio > 1 ? .landscape : ratio < 1 ? .portrait : .square
    }

    var label: String {
        switch self {
        case .landscape: return "横图"
        case .portrait: return "竖图"
        case .square: return "方图"
        }
    }
}

struct MarkPlacement: Codable, Hashable {
    var place: SignPlace
    var center: CGPoint?
}

/// Where the signature (or a text mark) goes: a nine-grid on the photo, or the border under it.
enum SignPlace: String, Codable, CaseIterable, Identifiable {
    case bottomCenter, bottomRight, bottomLeft, topRight, frame
    case topLeft, topCenter, left, center, right
    /// 偏上 / 偏下: centred at a quarter and three quarters of the photo's height (the watermark tool's high / low).
    case upper, lower
    /// 自动: the calmest of the usage's spots (a 水印用法 decides which).
    case auto
    var id: String { rawValue }
    var label: String {
        switch self {
        case .bottomCenter: return "底部居中"
        case .bottomRight: return "右下"
        case .bottomLeft: return "左下"
        case .topRight: return "右上"
        case .frame: return "边框里"
        case .topLeft: return "左上"
        case .topCenter: return "上中"
        case .left: return "左中"
        case .center: return "正中"
        case .right: return "右中"
        case .upper: return "偏上"
        case .lower: return "偏下"
        case .auto: return "自动避开主体"
        }
    }
    /// The nine-grid, row by row.
    static let grid: [[SignPlace]] = [[.topLeft, .topCenter, .topRight], [.left, .center, .right], [.bottomLeft, .bottomCenter, .bottomRight]]
    /// -1, 0, 1 across and down.
    var cell: (x: Int, y: Int) {
        switch self {
        case .topLeft: return (-1, -1)
        case .topCenter: return (0, -1)
        case .topRight: return (1, -1)
        case .left: return (-1, 0)
        case .center: return (0, 0)
        case .right: return (1, 0)
        case .bottomLeft: return (-1, 1)
        case .bottomCenter, .frame, .auto: return (0, 1)
        case .bottomRight: return (1, 1)
        case .upper: return (0, -1)
        case .lower: return (0, 1)
        }
    }
    /// Where the mark's centre sits down the photo, as a fraction of its height, for 偏上 / 偏下.
    var band: CGFloat? {
        switch self {
        case .upper: return 0.24
        case .lower: return 0.74
        default: return nil
        }
    }
}

/// The brand mark's color: its own, the text color, or grey.
enum LogoTone: String, Codable, CaseIterable, Identifiable {
    case brand, ink, grey
    var id: String { rawValue }
    var label: String {
        switch self {
        case .brand: return "原色"
        case .ink: return "跟文字"
        case .grey: return "灰色"
        }
    }
}

enum FontChoice: String, Codable, CaseIterable, Identifiable {
    case sans, serif, mono, rounded, condensed
    var id: String { rawValue }
    var label: String {
        switch self {
        case .sans: return "无衬线"
        case .serif: return "衬线"
        case .mono: return "等宽"
        case .rounded: return "圆体"
        case .condensed: return "窄体"
        }
    }
}

/// Which fields appear on the frame.
struct FieldToggles: Codable, Hashable {
    var camera = true
    var lens = false
    var film = true
    var params = true
    var date = false
    var location = true
    var gps = false
    /// The style's own line of text (自定义文字).
    var custom = true

    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        let def = FieldToggles()
        camera = try c.decodeIfPresent(Bool.self, forKey: .camera) ?? def.camera
        lens = try c.decodeIfPresent(Bool.self, forKey: .lens) ?? def.lens
        film = try c.decodeIfPresent(Bool.self, forKey: .film) ?? def.film
        params = try c.decodeIfPresent(Bool.self, forKey: .params) ?? def.params
        date = try c.decodeIfPresent(Bool.self, forKey: .date) ?? def.date
        location = try c.decodeIfPresent(Bool.self, forKey: .location) ?? def.location
        gps = try c.decodeIfPresent(Bool.self, forKey: .gps) ?? def.gps
        custom = try c.decodeIfPresent(Bool.self, forKey: .custom) ?? def.custom
    }
    private enum K: String, CodingKey { case camera, lens, film, params, date, location, gps, custom }
}

struct ManualFields: Codable, Hashable {
    var camera = ""
    var lens = ""
    var film = ""
    var focal = ""
    var aperture = ""
    var shutter = ""
    var iso = ""
    var location = ""
    /// Hand values replace EXIF (a scanner writes its own make and model into scans).
    var preferManual = false

    init() {}

    /// Nothing typed.
    var isBlank: Bool {
        [camera, lens, film, focal, aperture, shutter, iso, location].allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// What this sets differently from `base`, the rest left "not set": one photo's own facts (调整此张).
    func differing(from base: ManualFields) -> ManualFields {
        var m = ManualFields()
        m.preferManual = base.preferManual
        if camera != base.camera { m.camera = camera }
        if lens != base.lens { m.lens = lens }
        if film != base.film { m.film = film }
        if focal != base.focal { m.focal = focal }
        if aperture != base.aperture { m.aperture = aperture }
        if shutter != base.shutter { m.shutter = shutter }
        if iso != base.iso { m.iso = iso }
        if location != base.location { m.location = location }
        return m
    }

    /// The typed fields, to go through one by one.
    static let typedFields: [WritableKeyPath<ManualFields, String>] = [\.camera, \.lens, \.film, \.focal, \.aperture, \.shutter, \.iso, \.location]

    func taking(_ typed: ManualFields, opened: ManualFields, base: ManualFields) -> ManualFields {
        var m = self
        for f in Self.typedFields where typed[keyPath: f] != opened[keyPath: f] {
            m[keyPath: f] = typed[keyPath: f] != base[keyPath: f] ? typed[keyPath: f] : ""
        }
        return m
    }

    /// This one's values where set, else `base`'s: one photo's own facts over the post's.
    func over(_ base: ManualFields) -> ManualFields {
        var m = base
        if !camera.isEmpty { m.camera = camera }
        if !lens.isEmpty { m.lens = lens }
        if !film.isEmpty { m.film = film }
        if !focal.isEmpty { m.focal = focal }
        if !aperture.isEmpty { m.aperture = aperture }
        if !shutter.isEmpty { m.shutter = shutter }
        if !iso.isEmpty { m.iso = iso }
        if !location.isEmpty { m.location = location }
        return m
    }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        func s(_ k: K) throws -> String { try c.decodeIfPresent(String.self, forKey: k) ?? "" }
        camera = try s(.camera); lens = try s(.lens); film = try s(.film); focal = try s(.focal)
        aperture = try s(.aperture); shutter = try s(.shutter); iso = try s(.iso); location = try s(.location)
        preferManual = try c.decodeIfPresent(Bool.self, forKey: .preferManual) ?? false
    }
    private enum K: String, CodingKey { case camera, lens, film, focal, aperture, shutter, iso, location, preferManual }
}

/// A collection's style: template plus its parameters. Every field has a default, so partial or older
/// JSON decodes. Sizes are fractions of the photo (see FrameRenderer), so a style looks the same at any size.
struct FrameStyle: Codable, Hashable, Identifiable {
    /// Identity for saved templates (我的模板).
    var id = UUID()
    /// Name shown for saved templates; nil for the built-ins.
    var name: String?
    var template: FrameTemplate = .white
    /// Border width as a fraction of the photo's mean side (0...0.2).
    var border = 0.05
    /// Corner radius of the photo as a fraction of its short side (0...0.12).
    var radius = 0.0
    /// Drop shadow under the photo (0...1).
    var shadow = 0.0
    /// Background blur for 毛玻璃 (0...1).
    var blur = 0.6
    /// Background / card color, "#RRGGBB".
    var bg = "#FFFFFF"
    /// Main text color.
    var ink = "#1D1D1F"
    var font: FontChoice = .sans
    /// "auto" (from the camera make), "none", or a BrandMark id.
    var brand = "auto"
    var show = FieldToggles()
    var sign = false
    var signPlace: SignPlace = .bottomCenter
    /// Manually dragged centre, in fractions of the output canvas. Nil uses the placement preset.
    var signCenter: CGPoint?
    private var markPlacements: [String: MarkPlacement]?
    var wordTracking: Double?
    var captionTracking: Double?
    var wordWeight: Double?
    var captionWeight: Double?

    func placement(for orientation: MarkOrientation) -> MarkPlacement {
        markPlacements?[orientation.rawValue] ?? MarkPlacement(place: signPlace, center: signCenter)
    }

    mutating func setPlacement(_ placement: MarkPlacement, for orientation: MarkOrientation) {
        if markPlacements == nil { markPlacements = [:] }
        markPlacements?[orientation.rawValue] = placement
    }

    /// The style with one photo's own watermark position (样式 → 标识 → 仅这张) over the post's, whatever way the photo
    /// is turned; nil keeps the post's.
    func withPlacement(_ own: MarkPlacement?) -> FrameStyle {
        guard let own else { return self }
        var s = self
        s.markPlacements = nil
        s.signPlace = own.place
        s.signCenter = own.center
        return s
    }

    /// The watermark half (`MarkSettings`). Setting it on the old 签名水印 template makes it 无边框 with the watermark on:
    /// the two draw the same.
    var mark: MarkSettings {
        get {
            var m = MarkSettings()
            m.sign = sign || template == .signature
            m.source = signatureSource
            m.markUse = markUse
            m.signSize = signSize
            m.signOpacity = signOpacity
            m.markLook = markLook
            m.markAutoOpacity = markAutoOpacity
            m.signPlace = signPlace
            m.signCenter = signCenter
            m.markPlacements = markPlacements
            m.wordWeight = wordWeight
            m.captionWeight = captionWeight
            m.wordTracking = wordTracking
            m.captionTracking = captionTracking
            m.quietCaptionHeight = quietCaptionHeight
            m.markCaptionHeight = markCaptionHeight
            m.markTiny = markTiny
            m.markWith = markWith
            m.markRole = markRole
            m.markBrand = markBrand
            m.markParams = markParams
            // The picked color only while 自选 is the look: one left from before is not a difference of its own.
            m.markColor = markLook == .color ? markColor : nil
            m.markEffects = markEffects
            return m
        }
        set {
            if template == .signature { template = .none }
            sign = newValue.sign
            signatureSource = newValue.source
            markUse = newValue.markUse
            signSize = newValue.signSize
            signOpacity = newValue.signOpacity
            markLook = newValue.markLook
            markAutoOpacity = newValue.markAutoOpacity
            signPlace = newValue.signPlace
            signCenter = newValue.signCenter
            markPlacements = newValue.markPlacements
            wordWeight = newValue.wordWeight
            captionWeight = newValue.captionWeight
            wordTracking = newValue.wordTracking
            captionTracking = newValue.captionTracking
            quietCaptionHeight = newValue.quietCaptionHeight
            markCaptionHeight = newValue.markCaptionHeight
            markTiny = newValue.markTiny
            markWith = newValue.markWith
            markRole = newValue.markRole
            markBrand = newValue.markBrand
            markParams = newValue.markParams
            markColor = newValue.markColor
            markEffects = newValue.markEffects
        }
    }

    /// 签名水印 as 无边框 with the watermark on (they draw the same): how the editor shows it since the frame and the
    /// watermark are set apart.
    var apart: FrameStyle {
        guard template == .signature else { return self }
        var s = self
        s.template = .none
        s.sign = true
        return s
    }

    /// The frame half alone: the watermark cleared, no 比例, no name or identity. Two styles with equal `frameOnly`
    /// frame a photo alike; one photo's own frame (调这张, `Post.photoFrames`) is kept this way.
    var frameOnly: FrameStyle {
        var s = apart
        var blank = MarkSettings()
        blank.sign = false
        s.mark = blank
        s.canvas = nil
        s.name = nil
        s.id = FrameStyle.preset(.none).id
        // Facts are not the frame: a photo's own ones are kept apart (`Post.photoFacts`).
        s.manual = ManualFields()
        s.photoFilm = nil
        return s
    }

    /// The style with one photo's own frame (`frameOnly`) instead of this one's, keeping this watermark, 比例 and
    /// facts (a frame set for one photo does not hold the camera the post types in later; its own facts come with
    /// `withFacts`).
    func withFrame(of own: FrameStyle?) -> FrameStyle {
        guard let own else { return self }
        var s = own.apart
        s.mark = mark
        s.canvas = canvas
        s.id = id
        s.name = name
        s.manual = manual
        s.photoFilm = photoFilm
        return s
    }

    func frame(keepingWhatPhotoSet own: FrameStyle) -> FrameStyle? {
        let post = frameOnly
        var f = post
        f.custom = own.custom
        f.show = own.show
        f.brand = own.brand
        return f == post ? nil : f
    }

    /// The style with what one photo typed for itself over these facts (调整此张); a film typed there wins over the
    /// roll the photo carries.
    func withFacts(_ own: ManualFields?) -> FrameStyle {
        guard let own, !own.isBlank else { return self }
        var s = self
        s.manual = own.over(manual)
        if !own.film.trimmingCharacters(in: .whitespaces).isEmpty { s.photoFilm = true }
        return s
    }

    /// The style with one photo's own watermark parts (调这张) over the post's.
    func withPhotoMark(_ own: PhotoMark?) -> FrameStyle {
        guard let own else { return self }
        var s = self
        s.mark = own.applied(to: s.mark)
        return s
    }

    func positioned(for orientation: MarkOrientation) -> FrameStyle {
        var resolved = self
        let position = placement(for: orientation)
        resolved.signPlace = position.place
        resolved.signCenter = position.center
        return resolved
    }
    /// Signature size relative to the short side of the visible photo.
    var signSize = 0.28
    var signOpacity = 1.0
    /// 水印用法 (落款 / 封面 / 大而淡 / 只放叶子): which part of a 水印套件 is drawn and what 自动 follows.
    /// With a kit, `signSize` is the mark's width as a fraction of the photo's short side (the leaf: its height).
    /// Missing in older saves, like every mark field below.
    var markUse: MarkUse?
    /// Which signature the watermark draws (`MarkSettings.source`); nil in older saves: the app's signature settings.
    var signatureSource: SignatureSource?
    /// How the signature is laid on the photo; nil: as before (a picture in its own colors, text inked to the border;
    /// a kit: 自动).
    var markLook: MarkLook?

    func withMarkLook(_ override: MarkLook?) -> FrameStyle {
        guard let override else { return self }
        var style = self
        style.markLook = override
        return style
    }

    /// True: the look picks the opacity from what is under the mark; otherwise `signOpacity`.
    var markAutoOpacity: Bool?
    /// The tiny line under a kit's letters; nil: the kit's own ("PHOTOGRAPHY · {year}"), "": none.
    var markTiny: String?
    /// Caption capital height relative to the main letters in 落款.
    static let quietCaptionRange = 0.16...0.65
    var quietCaptionHeight: Double?
    var resolvedQuietCaptionHeight: Double {
        min(max(quietCaptionHeight ?? 0.36, Self.quietCaptionRange.lowerBound), Self.quietCaptionRange.upperBound)
    }
    var markCaptionHeight: Double?

    /// The tiny line's capital height for a 水印用法, relative to the letters; nil: the kit's own.
    func captionHeight(for use: MarkUse) -> Double? {
        switch use {
        case .quiet: return resolvedQuietCaptionHeight
        case .cover, .veil:
            return markCaptionHeight.map { min(max($0, Self.quietCaptionRange.lowerBound), Self.quietCaptionRange.upperBound) }
        case .leaf: return nil
        }
    }
    /// 合作署名: a name after a thin rule, and its role on the tiny line ("MODEL · CO-PRODUCED").
    var markWith: String?
    var markRole: String?
    /// A camera brand watermark's own brand and parameters switch (`MarkSettings.markBrand` / `markParams`).
    var markBrand: String?
    var markParams: Bool?
    /// The color 自选 (`MarkLook.color`) inks the watermark in, "#RRGGBB" (`MarkSettings.markColor`).
    var markColor: String?
    var markEffects: MarkEffects?
    /// Set only when one photo's own facts are put on (`withFacts`) with a film: that film, typed for this photo,
    /// wins over the roll the photo carries (`FrameFields.resolve`). Never decoded; nil is not written.
    var photoFilm: Bool?
    var manual = ManualFields()
    /// Size of every text the template draws, and of its info bar (0.6...1.6).
    var textScale = 1.0
    /// The style's own line: a title, a caption, "Shot on …", a handle. Templates with a caption slot draw it.
    var custom = ""
    /// Extra border under the photo, as a fraction of the photo's mean side (0...0.3).
    var bottom = 0.0
    /// Where 文字水印 puts its text.
    var textPlace: SignPlace = .bottomRight
    /// Size of the brand mark (0.5...2).
    var logoScale = 1.0
    var logoTone: LogoTone = .brand
    /// 比例: the finished picture's shape (3:4, 4:5, 1:1, 9:16), the frame's background filling what the card leaves;
    /// nil is 原比例, the card wrapped round the photo. The collection grid, the viewer, 存到相簿 and posts left at
    /// 原比例 all draw it. Missing in older saves.
    var canvas: CanvasSpec.Kind?

    init(template: FrameTemplate = .white) {
        self = FrameStyle.preset(template)
    }

    fileprivate init(raw template: FrameTemplate) {
        self.template = template
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        let t: FrameTemplate = (try? c.decodeIfPresent(FrameTemplate.self, forKey: .template)) ?? .white
        var s = FrameStyle.preset(t)
        if let v = try? c.decodeIfPresent(UUID.self, forKey: .id) { s.id = v }
        s.name = try? c.decodeIfPresent(String.self, forKey: .name)
        if let v = try? c.decodeIfPresent(Double.self, forKey: .border) { s.border = v }
        if let v = try? c.decodeIfPresent(Double.self, forKey: .radius) { s.radius = v }
        if let v = try? c.decodeIfPresent(Double.self, forKey: .shadow) { s.shadow = v }
        if let v = try? c.decodeIfPresent(Double.self, forKey: .blur) { s.blur = v }
        if let v = try? c.decodeIfPresent(String.self, forKey: .bg) { s.bg = v }
        if let v = try? c.decodeIfPresent(String.self, forKey: .ink) { s.ink = v }
        if let v = try? c.decodeIfPresent(FontChoice.self, forKey: .font) { s.font = v }
        if let v = try? c.decodeIfPresent(String.self, forKey: .brand) { s.brand = v }
        if let v = try? c.decodeIfPresent(FieldToggles.self, forKey: .show) { s.show = v }
        if let v = try? c.decodeIfPresent(Bool.self, forKey: .sign) { s.sign = v }
        if let v = try? c.decodeIfPresent(SignPlace.self, forKey: .signPlace) { s.signPlace = v }
        if let v = try? c.decodeIfPresent(Double.self, forKey: .signSize) { s.signSize = v }
        if let v = try? c.decodeIfPresent(Double.self, forKey: .signOpacity) { s.signOpacity = v }
        if let v = try? c.decodeIfPresent(ManualFields.self, forKey: .manual) { s.manual = v }
        if let v = try? c.decodeIfPresent(Double.self, forKey: .textScale) { s.textScale = v }
        if let v = try? c.decodeIfPresent(String.self, forKey: .custom) { s.custom = v }
        if let v = try? c.decodeIfPresent(Double.self, forKey: .bottom) { s.bottom = v }
        if let v = try? c.decodeIfPresent(SignPlace.self, forKey: .textPlace) { s.textPlace = v }
        if let v = try? c.decodeIfPresent(Double.self, forKey: .logoScale) { s.logoScale = v }
        if let v = try? c.decodeIfPresent(LogoTone.self, forKey: .logoTone) { s.logoTone = v }
        s.markPlacements = try? c.decodeIfPresent([String: MarkPlacement].self, forKey: .markPlacements)
        s.wordTracking = try? c.decodeIfPresent(Double.self, forKey: .wordTracking)
        s.wordWeight = try? c.decodeIfPresent(Double.self, forKey: .wordWeight)
        s.captionWeight = try? c.decodeIfPresent(Double.self, forKey: .captionWeight)
        s.captionTracking = try? c.decodeIfPresent(Double.self, forKey: .captionTracking)
        s.signCenter = try? c.decodeIfPresent(CGPoint.self, forKey: .signCenter)
        s.markUse = try? c.decodeIfPresent(MarkUse.self, forKey: .markUse)
        s.markLook = try? c.decodeIfPresent(MarkLook.self, forKey: .markLook)
        s.markAutoOpacity = try? c.decodeIfPresent(Bool.self, forKey: .markAutoOpacity)
        s.quietCaptionHeight = try? c.decodeIfPresent(Double.self, forKey: .quietCaptionHeight)
        s.markCaptionHeight = try? c.decodeIfPresent(Double.self, forKey: .markCaptionHeight)
        s.markTiny = try? c.decodeIfPresent(String.self, forKey: .markTiny)
        s.markWith = try? c.decodeIfPresent(String.self, forKey: .markWith)
        s.markRole = try? c.decodeIfPresent(String.self, forKey: .markRole)
        s.signatureSource = try? c.decodeIfPresent(SignatureSource.self, forKey: .signatureSource)
        s.markBrand = try? c.decodeIfPresent(String.self, forKey: .markBrand)
        s.markParams = try? c.decodeIfPresent(Bool.self, forKey: .markParams)
        s.markColor = try? c.decodeIfPresent(String.self, forKey: .markColor)
        s.markEffects = (try? c.decodeIfPresent(MarkEffects.self, forKey: .markEffects)).flatMap { $0.isEmpty ? nil : $0 }
        s.canvas = (try? c.decodeIfPresent(CanvasSpec.Kind.self, forKey: .canvas)).flatMap { $0 == .original ? nil : $0 }
        self = s
    }

    private enum K: String, CodingKey {
        case id, name, template, border, radius, shadow, blur, bg, ink, font, brand, show, sign, signPlace, signSize, signOpacity, manual
        case textScale, custom, bottom, textPlace, logoScale, logoTone
        case signCenter, markPlacements, wordTracking, captionTracking, wordWeight, captionWeight, markUse, markLook, markAutoOpacity, markTiny, quietCaptionHeight, markWith, markRole
        case markCaptionHeight, canvas, signatureSource, markBrand, markParams, markColor, markEffects
    }

    /// The picture this style makes when nothing else asks for a shape: its 比例 at `long` pixels on the long edge,
    /// or the card's own shape (原比例).
    func canvasSpec(long: CGFloat) -> CanvasSpec {
        guard let k = canvas, k != .original else { return .original(long: long) }
        return CanvasSpec.fixed(k).scaled(toLong: long)
    }

    /// "3:4", or "原比例".
    var shapeLabel: String { (canvas ?? .original).label }

    /// A 水印用法 picked: its part, size, place and automatic opacity (what the watermark tool's preset does).
    mutating func applyMarkUse(_ u: MarkUse, for orientation: MarkOrientation? = nil) {
        markUse = u
        signSize = u.size
        if let orientation { setPlacement(MarkPlacement(place: u.place), for: orientation) }
        else {
            signPlace = u.place
            signCenter = nil
            markPlacements = nil
        }
        if markLook == nil { markLook = .auto }
        if markAutoOpacity == nil { markAutoOpacity = true }
    }

    /// 取色边框 takes its color from the photo unless one is picked.
    static let autoColor = "auto"
    var autoBg: Bool { bg == FrameStyle.autoColor }

    /// The built-in defaults for a template.
    static func preset(_ t: FrameTemplate) -> FrameStyle {
        var s = FrameStyle(raw: t)
        s.id = UUID(uuidString: "00000000-0000-0000-0000-\(String(format: "%012d", FrameTemplate.allCases.firstIndex(of: t) ?? 0))") ?? UUID()
        switch t {
        case .none:
            s.border = 0; s.bg = "#000000"; s.ink = "#FFFFFF"
        case .bar:
            s.border = 0; s.bg = "#FFFFFF"; s.ink = "#1D1D1F"
            s.show.location = true
        case .barCenter:
            s.border = 0.03; s.bg = "#FFFFFF"; s.ink = "#111111"
        case .barDate:
            s.border = 0; s.bg = "#FFFFFF"; s.ink = "#1D1D1F"
            s.show.date = true; s.show.gps = true; s.show.location = false
        case .gallery:
            s.border = 0.1; s.bg = "#FFFFFF"; s.ink = "#1D1D1F"; s.shadow = 0.55; s.radius = 0
        case .white:
            s.border = 0.05; s.bg = "#FFFFFF"; s.ink = "#1D1D1F"
        case .black:
            s.border = 0.05; s.bg = "#0B0B0B"; s.ink = "#F2F2F2"
        case .glass:
            s.border = 0.09; s.radius = 0.035; s.shadow = 0.6; s.blur = 0.6; s.bg = "#202020"; s.ink = "#FFFFFF"
        case .film135:
            s.border = 0; s.bg = "#0E0D0C"; s.ink = "#F08A24"
            s.manual.film = "Kodak Portra 400"
        case .scan:
            s.border = 0.06; s.bg = "#0C0C0C"; s.ink = "#E07B2A"
        case .polaroid:
            s.border = 0.06; s.bg = "#FBFAF6"; s.ink = "#2A2622"
            s.show.date = true; s.show.location = true
        case .signature:
            s.border = 0; s.bg = "#000000"; s.ink = "#FFFFFF"
            s.sign = true; s.signPlace = .bottomCenter; s.signSize = 0.32; s.signOpacity = 1
        case .retroDate:
            s.border = 0; s.bg = "#000000"; s.ink = "#FF8A2B"
            s.show.date = true
        case .barDark:
            s.border = 0; s.bg = "#101010"; s.ink = "#F2F2F2"
            s.show.location = true
        case .barLogo:
            s.border = 0; s.bg = "#FFFFFF"; s.ink = "#1D1D1F"
            s.show.date = true; s.show.location = true
        case .shotOn:
            s.border = 0.04; s.bg = "#FFFFFF"; s.ink = "#1D1D1F"
        case .overlay, .cornerMark:
            s.border = 0; s.bg = "#000000"; s.ink = "#FFFFFF"
        case .blurBar:
            s.border = 0.07; s.radius = 0.03; s.shadow = 0.55; s.blur = 0.7; s.bg = "#202020"; s.ink = "#FFFFFF"
        case .colorFrame:
            s.border = 0.06; s.bg = FrameStyle.autoColor; s.ink = "#FFFFFF"
        case .mat:
            s.border = 0.13; s.bg = "#F3F0E8"; s.ink = "#3A3631"; s.font = .serif
            s.show.date = true
        case .magazine:
            s.border = 0; s.bg = "#000000"; s.ink = "#FFFFFF"; s.font = .serif
            s.show.date = true
        case .cinema:
            s.border = 0.04; s.bg = "#000000"; s.ink = "#F2F2F2"
            s.show.date = true
        case .textMark:
            s.border = 0; s.bg = "#000000"; s.ink = "#FFFFFF"
        case .film120:
            s.border = 0; s.bg = "#14110F"; s.ink = "#F08A24"
            s.manual.film = "Kodak Portra 400"
        case .slide:
            s.border = 0; s.bg = "#F1EDE3"; s.ink = "#2A2622"
            s.show.date = true
        case .stamp:
            s.border = 0.05; s.bg = "#FFFFFF"; s.ink = "#3A3631"
        case .filmInfo:
            s.border = 0.08; s.bg = "#FFFFFF"; s.ink = "#1D1D1F"; s.shadow = 0.5
            s.show.lens = true; s.show.location = false
        case .barTint:
            s.border = 0; s.bg = FrameStyle.autoColor; s.ink = "#FFFFFF"
            s.show.location = true
        }
        return s
    }

    func switched(to t: FrameTemplate) -> FrameStyle {
        var s = FrameStyle.preset(t)
        s.manual = manual
        s.brand = brand
        s.custom = custom
        s.show.custom = show.custom
        s.textScale = textScale
        s.textPlace = textPlace
        s.logoScale = logoScale
        s.logoTone = logoTone
        // The picture's shape is chosen for where it goes, not by the template.
        s.canvas = canvas
        if t != .signature { s.sign = sign; if sign { s.signPlace = signPlace } }
        s.markPlacements = markPlacements
        s.wordTracking = wordTracking
        s.wordWeight = wordWeight
        s.captionWeight = captionWeight
        s.captionTracking = captionTracking
        s.quietCaptionHeight = quietCaptionHeight
        s.markCaptionHeight = markCaptionHeight
        s.markTiny = markTiny
        s.signatureSource = signatureSource
        s.markBrand = markBrand
        s.markParams = markParams
        s.markColor = markColor
        s.markEffects = markEffects
        if sign || markUse != nil || markLook != nil || signCenter != nil || markAutoOpacity != nil {
            s.signCenter = signCenter
            s.markUse = markUse; s.markLook = markLook; s.markAutoOpacity = markAutoOpacity
            s.markWith = markWith; s.markRole = markRole
            s.signSize = signSize; s.signOpacity = signOpacity
            if sign || t == .signature { s.signPlace = signPlace }
        }
        if t == .film135 || t == .film120, manual.film.isEmpty { s.manual.film = FrameStyle.preset(t).manual.film }
        return s
    }

    func switched(keepingMarkTo t: FrameTemplate) -> FrameStyle {
        var s = switched(to: t)
        s.mark = mark
        return s
    }

    /// True when two styles look the same (ignores identity and name).
    func looksLike(_ o: FrameStyle) -> Bool {
        var a = self, b = o
        a.id = b.id; a.name = b.name
        return a == b
    }

    // MARK: 我的模板

    /// What 存为我的模板 keeps: the whole look (template, frame, signature with its usage, place, color, size and
    /// type, 比例) under a name and an identity of its own. The facts typed in for one collection's photos
    /// (字段: 相机、镜头、胶卷…) are not part of it: they stay with that collection.
    func savedTemplate(named name: String) -> FrameStyle {
        var s = self
        s.id = UUID()
        s.name = name
        s.manual = ManualFields()
        return s
    }

    /// This style (a saved template, or the style being edited) put on a collection whose style is `base`: the look
    /// is this one's; the typed-in facts (`manual`) stay `base`'s; the line of text is this one's unless it has none.
    func applied(keepingFactsOf base: FrameStyle) -> FrameStyle {
        var s = self
        s.name = nil
        s.manual = base.manual
        if s.custom.isEmpty { s.custom = base.custom }
        return s
    }

    /// How 原比例 comes out for photos with these styles: "原比例" when none sets a 比例, the 比例 when they all set
    /// the same one ("3:4"), "各按样式" when they differ.
    static func followShape(_ styles: [FrameStyle]) -> String {
        let kinds = Set(styles.map { $0.canvas ?? .original })
        if kinds.isEmpty || kinds == [.original] { return CanvasSpec.Kind.original.label }
        return kinds.count == 1 ? kinds.first!.label : "各按样式"
    }
}


// MARK: - the old looks

extension FrameStyle {
    /// The template that matches a pre-style `Look`, so existing collections keep their look.
    static func from(look: Look, sign: Bool, stock: String) -> FrameStyle {
        var s: FrameStyle
        switch look {
        case .none: s = preset(.none)
        case .white: s = preset(.white)
        case .black: s = preset(.black)
        case .film, .sprocket: s = preset(.film135)
        case .paper: s = preset(.polaroid)
        case .info: s = preset(.bar)
        }
        s.manual.film = stock
        s.sign = sign || s.template == .signature
        if sign, look.isFilm { s.signPlace = .bottomCenter }
        return s
    }
}

extension PCollection {
    var frameStyle: FrameStyle { style ?? FrameStyle.from(look: look, sign: sign, stock: stock) }

    func frameStyle(for assetID: String) -> FrameStyle {
        frameStyle.withMarkLook(photoMarkLooks?[assetID])
    }
}

extension Project {
    /// The drafts sharing a look with draft (or platform) `id`, its own included. Just its own when it keeps its own
    /// or went out.
    func lookDrafts(of id: UUID) -> [Draft] {
        guard let d = draft(of: id) else { return [] }
        guard d.sharesLook else { return [d] }
        return drafts.filter(\.sharesLook)
    }

    /// Every platform of the drafts sharing a look with `post`'s.
    func lookGroup(of post: Post) -> [Post] {
        lookDrafts(of: post.id).flatMap { d in d.targets.map { d.post($0) } }
    }

    /// A draft whose look the project's drafts share, other than the one of `except`, as its first platform's post: the
    /// newest of collection `cid` (nil: picked straight from the project) if it has one, its typed-in facts fitting;
    /// else the project's newest.
    func sharingDraft(cid: UUID?, except: UUID? = nil) -> Post? {
        let skip = except.flatMap { draft(of: $0)?.id }
        let sharing = drafts.filter { $0.sharesLook && $0.id != skip && !$0.targets.isEmpty }
        let newest = { (list: [Draft]) in list.max { $0.created < $1.created } }
        guard let d = newest(sharing.filter { $0.cid == cid }) ?? newest(sharing) else { return nil }
        return d.post(d.targets[0])
    }

    @discardableResult
    mutating func putLook(_ look: FrameStyle, looks: [String: MarkLook]?, places: [String: MarkPlacement]?,
                          marks: [String: PhotoMark]? = nil, frames: [String: FrameStyle]? = nil,
                          facts: [String: ManualFields]? = nil, on id: UUID, keepFacts: Bool = false,
                          photoSettings: Bool = true, follow: Set<MarkField> = [], followFrame: Bool = false) -> Int {
        guard let k = draftIndex(of: id) else { return 0 }
        let mine = drafts[k]
        let group = Set(lookDrafts(of: id).map(\.id))
        var n = 0
        for i in drafts.indices where group.contains(drafts[i].id) {
            let me = i == k
            var s = keepFacts || drafts[i].cid != mine.cid ? look.applied(keepingFactsOf: drafts[i].styleNow) : look
            s.name = nil
            s.canvas = nil
            drafts[i].style = s.addsSomething || !s.manual.isBlank ? s : nil
            if photoSettings {
                drafts[i].photoMarkLooks = me ? Self.nonEmpty(looks) : Self.merged(drafts[i].photoMarkLooks, looks, over: mine.ids)
                drafts[i].photoMarkPlaces = me ? Self.nonEmpty(places) : Self.merged(drafts[i].photoMarkPlaces, places, over: mine.ids)
            }
            // What single photos set (调整此张), when given: the edited draft's, its photos' on the others, so the drafts
            // sharing the look agree (after 恢复项目共用样式 too).
            if let marks {
                drafts[i].photoMarks = me ? Self.nonEmpty(marks) : Self.merged(drafts[i].photoMarks, marks, over: mine.ids)
            }
            if let frames {
                drafts[i].photoFrames = me ? Self.nonEmpty(frames) : Self.merged(drafts[i].photoFrames, frames, over: mine.ids)
            }
            if let facts {
                drafts[i].photoFacts = me ? Self.nonEmpty(facts) : Self.merged(drafts[i].photoFacts, facts, over: mine.ids)
            }
            drafts[i].follow(follow, frame: followFrame ? s : nil)
            n += 1
        }
        if let t = drafts[k].targets.firstIndex(where: { $0.id == id }) {
            drafts[k].targets[t].canvas = look.canvas == .original ? nil : look.canvas
        }
        return n
    }

    private static func nonEmpty<V>(_ d: [String: V]?) -> [String: V]? { d?.isEmpty == false ? d : nil }

    /// `mine` with `given`'s values (or none) for the photos `ids`.
    private static func merged<V>(_ mine: [String: V]?, _ given: [String: V]?, over ids: [String]) -> [String: V]? {
        var out = mine ?? [:]
        for id in ids { out[id] = given?[id] }
        return out.isEmpty ? nil : out
    }

    mutating func join(_ id: UUID) {
        guard let k = draftIndex(of: id) else { return }
        let mine = PhotoSettings(drafts[k])
        let shows = Set(drafts[k].ids)
        let others = drafts.indices.filter { $0 != k && drafts[$0].sharesLook }.sorted { drafts[$0].created > drafts[$1].created }
        var group: PhotoSettings?
        for i in others {
            let theirs = PhotoSettings(drafts[i])
            group = group.map { PhotoSettings.merged($0, theirs) { _ in true } } ?? theirs
            PhotoSettings.merged(mine.only(shows), theirs) { _ in true }.put(on: &drafts[i])
        }
        if let group { PhotoSettings.merged(mine, group) { shows.contains($0) }.put(on: &drafts[k]) }
        drafts[k].ownStyle = nil
    }

    mutating func setPhotoLook(on id: UUID, photo: String, mark: (settings: MarkSettings, changed: Set<MarkField>, reverted: Bool)?,
                               frame: FrameStyle?, setsFrame: Bool,
                               facts: (typed: ManualFields, opened: ManualFields, base: ManualFields)?,
                               shape: CanvasSpec.Kind?, setsShape: Bool) {
        guard let k = draftIndex(of: id) else { return }
        let group = Set(lookDrafts(of: id).map(\.id))
        for i in drafts.indices where group.contains(drafts[i].id) {
            if let mark {
                let existing = drafts[i].photoMarks?[photo]
                let legacy = drafts[i].photoMarkPlaces?[photo]
                var marks = drafts[i].photoMarks ?? [:]
                marks[photo] = PhotoMark.saving(existing, draft: mark.settings, changed: mark.changed, reverted: mark.reverted,
                                                legacyPlace: legacy)
                drafts[i].photoMarks = marks.isEmpty ? nil : marks
                if legacy != nil, mark.reverted || mark.changed.contains(.place) || existing?.fields.contains(.place) != true {
                    var places = drafts[i].photoMarkPlaces ?? [:]
                    places[photo] = nil
                    drafts[i].photoMarkPlaces = places.isEmpty ? nil : places
                }
            }
            if setsFrame {
                var frames = drafts[i].photoFrames ?? [:]
                frames[photo] = frame
                drafts[i].photoFrames = frames.isEmpty ? nil : frames
            }
            if let facts {
                var all = drafts[i].photoFacts ?? [:]
                let now = (all[photo] ?? ManualFields()).taking(facts.typed, opened: facts.opened, base: facts.base)
                all[photo] = now.isBlank ? nil : now
                drafts[i].photoFacts = all.isEmpty ? nil : all
            }
        }
        if setsShape, let t = drafts[k].targets.firstIndex(where: { $0.id == id }) {
            var shapes = drafts[k].targets[t].photoShapes ?? [:]
            shapes[photo] = shape
            drafts[k].targets[t].photoShapes = shapes.isEmpty ? nil : shapes
        }
    }

    /// One look put on several posts (样式 → 用到其他发布稿), and on the drafts sharing each one's look: every platform
    /// keeps its 比例, every draft its typed-in facts and its single-photo colors and positions. Returns how many drafts
    /// took it.
    @discardableResult
    mutating func applyStyle(_ style: FrameStyle, toPosts ids: Set<UUID>) -> Int {
        var done = Set<UUID>()
        for id in ids {
            guard let d = draft(of: id), !done.contains(d.id) else { continue }
            let group = lookDrafts(of: id)
            var s = style
            s.canvas = d.target(id)?.canvas ?? d.targets.first?.canvas
            putLook(s, looks: d.photoMarkLooks, places: d.photoMarkPlaces, on: d.target(id)?.id ?? d.targets.first?.id ?? id,
                    keepFacts: true)
            done.formUnion(group.map(\.id))
        }
        return done.count
    }

    /// The look and 比例 a new draft for `pl` of collection `cid` (nil: picked straight from the project) starts in:
    /// - the look the project's drafts share (typed-in facts only from a draft of the same collection), with the
    ///   single-photo colors and positions they have;
    /// - a project with none yet: the look last applied anywhere (`lastLook`), else `first`'s newest post's;
    /// - the 比例 is always `pl`'s own, from its newest post.
    func startingLook(cid: UUID?, for pl: Platform, first: Platform, settings: AppSettings)
        -> (style: FrameStyle?, looks: [String: MarkLook]?, places: [String: MarkPlacement]?, marks: [String: PhotoMark]?,
            frames: [String: FrameStyle]?, facts: [String: ManualFields]?) {
        var look: FrameStyle?
        var looks: [String: MarkLook] = [:], places: [String: MarkPlacement] = [:], marks: [String: PhotoMark] = [:]
        var frames: [String: FrameStyle] = [:]
        var facts: [String: ManualFields] = [:]
        if let shared = sharingDraft(cid: cid) {
            look = shared.cid == cid ? shared.style : shared.style?.withoutFacts
            for d in drafts.filter(\.sharesLook).sorted(by: { $0.created < $1.created }) {
                looks.merge(d.photoMarkLooks ?? [:]) { _, new in new }
                places.merge(d.photoMarkPlaces ?? [:]) { _, new in new }
                marks.merge(d.photoMarks ?? [:]) { _, new in new }
                frames.merge(d.photoFrames ?? [:]) { _, new in new }
                // A photo's own facts are that photo's, whichever collection the draft is of.
                facts.merge(d.photoFacts ?? [:]) { _, new in new }
            }
        } else {
            look = settings.lastLook ?? settings.lastStyles?[first.rawValue]?.withoutFacts
        }
        var s = look ?? .preset(.none)
        s.canvas = settings.lastStyles?[pl.rawValue]?.canvas
        return (s.addsSomething ? s : nil, looks.isEmpty ? nil : looks, places.isEmpty ? nil : places, marks.isEmpty ? nil : marks,
                frames.isEmpty ? nil : frames, facts.isEmpty ? nil : facts)
    }
}

// MARK: - canvas

/// The picture a post asks for: a fixed aspect at a pixel size, or the template's natural shape.
struct CanvasSpec: Codable, Hashable, Identifiable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        case original, r3x4, r4x5, r1x1, r9x16
        var id: String { rawValue }
        var label: String {
            switch self {
            case .original: return "原比例"
            case .r3x4: return "3:4"
            case .r4x5: return "4:5"
            case .r1x1: return "1:1"
            case .r9x16: return "9:16"
            }
        }
        /// height / width, nil for 原比例.
        var tall: CGFloat? {
            switch self {
            case .original: return nil
            case .r3x4: return 4.0 / 3.0
            case .r4x5: return 5.0 / 4.0
            case .r1x1: return 1
            case .r9x16: return 16.0 / 9.0
            }
        }
    }

    var kind: Kind
    /// Fixed kinds: the pixel width (1080 by default). 原比例: the long edge.
    var px: CGFloat

    var id: String { "\(kind.rawValue)@\(Int(px))" }
    var label: String { kind.label }

    static func fixed(_ kind: Kind, width: CGFloat = 1080) -> CanvasSpec { CanvasSpec(kind: kind, px: width) }
    static func original(long: CGFloat = 1440) -> CanvasSpec { CanvasSpec(kind: .original, px: long) }

    /// 小红书 3:4 1080×1440.
    static let xhs = fixed(.r3x4)
    /// Instagram-like 4:5 1080×1350.
    static let portrait45 = fixed(.r4x5)
    static let square = fixed(.r1x1)
    /// 抖音 9:16 1080×1920.
    static let story = fixed(.r9x16)

    /// Exact output size for fixed kinds; nil for 原比例 (depends on the photo and template).
    var size: CGSize? {
        guard let t = kind.tall else { return nil }
        return CGSize(width: px.rounded(), height: (px * t).rounded())
    }

    /// The same shape at another resolution (previews).
    func scaled(toLong long: CGFloat) -> CanvasSpec {
        if let t = kind.tall { return CanvasSpec(kind: kind, px: (long / max(t, 1)).rounded()) }
        return CanvasSpec(kind: .original, px: long)
    }
}

// MARK: - brand marks

/// Camera brands drawn as styled text (no logo images).
struct BrandMark: Identifiable, Hashable {
    enum Face: Hashable { case heavy, heavyItalic, serifBold, wide, light, dot }
    let id: String
    let text: String
    let face: Face
    let color: String
    let kern: CGFloat
    /// Lowercased words in EXIF Make/Model that mean this brand.
    let match: [String]

    static let all: [BrandMark] = [
        BrandMark(id: "NIKON", text: "Nikon", face: .heavyItalic, color: "#111111", kern: 0, match: ["nikon"]),
        BrandMark(id: "CANON", text: "Canon", face: .serifBold, color: "#C8102E", kern: 0, match: ["canon"]),
        BrandMark(id: "FUJIFILM", text: "FUJIFILM", face: .heavy, color: "#111111", kern: 0.04, match: ["fujifilm", "fuji"]),
        BrandMark(id: "SONY", text: "SONY", face: .wide, color: "#111111", kern: 0.18, match: ["sony"]),
        BrandMark(id: "LEICA", text: "Leica", face: .dot, color: "#E20612", kern: 0, match: ["leica"]),
        BrandMark(id: "HASSELBLAD", text: "HASSELBLAD", face: .light, color: "#111111", kern: 0.22, match: ["hasselblad"]),
        BrandMark(id: "APPLE", text: "APPLE", face: .light, color: "#111111", kern: 0.2, match: ["apple", "iphone"]),
        BrandMark(id: "RICOH", text: "RICOH", face: .heavy, color: "#111111", kern: 0.06, match: ["ricoh"]),
        BrandMark(id: "OLYMPUS", text: "OLYMPUS", face: .heavy, color: "#0B2A6F", kern: 0.04, match: ["olympus", "om digital"]),
        BrandMark(id: "PENTAX", text: "PENTAX", face: .heavy, color: "#111111", kern: 0.06, match: ["pentax", "asahi"]),
        BrandMark(id: "CONTAX", text: "CONTAX", face: .wide, color: "#111111", kern: 0.12, match: ["contax"]),
        BrandMark(id: "MINOLTA", text: "MINOLTA", face: .heavy, color: "#0B3C8C", kern: 0.04, match: ["minolta"]),
        BrandMark(id: "LUMIX", text: "LUMIX", face: .heavy, color: "#111111", kern: 0.04, match: ["panasonic", "lumix"]),
        BrandMark(id: "SIGMA", text: "SIGMA", face: .wide, color: "#111111", kern: 0.14, match: ["sigma"]),
        BrandMark(id: "DJI", text: "DJI", face: .heavy, color: "#111111", kern: 0.08, match: ["dji", "hasselblad l"]),
        BrandMark(id: "KODAK", text: "Kodak", face: .heavy, color: "#E5A00D", kern: 0, match: ["kodak"]),
        BrandMark(id: "XIAOMI", text: "Xiaomi", face: .heavy, color: "#FF6900", kern: 0, match: ["xiaomi", "redmi"]),
        BrandMark(id: "VIVO", text: "vivo", face: .heavy, color: "#415FFF", kern: 0, match: ["vivo"]),
        BrandMark(id: "HUAWEI", text: "HUAWEI", face: .wide, color: "#111111", kern: 0.12, match: ["huawei"]),
        BrandMark(id: "OPPO", text: "OPPO", face: .heavy, color: "#111111", kern: 0.06, match: ["oppo", "oneplus"]),
        BrandMark(id: "HONOR", text: "HONOR", face: .wide, color: "#111111", kern: 0.12, match: ["honor"]),
        BrandMark(id: "ZEISS", text: "ZEISS", face: .wide, color: "#0F2B5B", kern: 0.1, match: ["zeiss"]),
        BrandMark(id: "ROLLEI", text: "Rollei", face: .serifBold, color: "#111111", kern: 0, match: ["rollei"]),
        BrandMark(id: "INSTA360", text: "Insta360", face: .heavy, color: "#111111", kern: 0, match: ["insta360", "arashi"]),
        BrandMark(id: "GOPRO", text: "GoPro", face: .heavy, color: "#111111", kern: 0, match: ["gopro"]),
        BrandMark(id: "MAMIYA", text: "MAMIYA", face: .wide, color: "#111111", kern: 0.14, match: ["mamiya"]),
        BrandMark(id: "YASHICA", text: "YASHICA", face: .heavy, color: "#111111", kern: 0.06, match: ["yashica"]),
    ]

    static func byId(_ id: String) -> BrandMark? { all.first { $0.id == id } }

    /// The brand named in a make or model string ("NIKON CORPORATION", "Canon AE-1", "iPhone 16 Pro").
    static func guess(_ s: String?) -> BrandMark? {
        guard let s = s?.lowercased(), !s.isEmpty else { return nil }
        return all.first { b in b.match.contains { s.contains($0) } }
    }
}

// MARK: - posts

extension CanvasSpec {
    /// The canvas a post asks for. 原比例 keeps the template's own shape at `long` pixels on the long edge.
    init(_ aspect: PostAspect, long: CGFloat = 2160) {
        switch aspect {
        case .r3x4: self = .xhs
        case .r4x5: self = .portrait45
        case .r1x1: self = .square
        case .r9x16: self = .story
        case .original: self = .original(long: long)
        }
    }

    /// The canvas one photo of a post is drawn on: the post's own 比例; at 原比例, what the photo's style makes
    /// (its 比例 at the platform size, 1080 wide, or the card's own shape at `long` pixels on the long edge).
    init(_ aspect: PostAspect, style: FrameStyle, long: CGFloat = 2160) {
        if aspect == .original, let k = style.canvas, k != .original { self = .fixed(k) } else { self.init(aspect, long: long) }
    }

    /// A published photo's canvas: as above, with 设置 → 出图 1440×1920 enlarging the 3:4 ones.
    static func published(_ aspect: PostAspect, style: FrameStyle, large: Bool) -> CanvasSpec {
        let c = CanvasSpec(aspect, style: style)
        return large && c.kind == .r3x4 ? .fixed(.r3x4, width: 1440) : c
    }
}

extension FrameStyle {
    /// The same look with the signature left out: 签名水印, the photo with the signature on it, becomes 无边框.
    /// (Older saves could switch a post's signature off.)
    var withoutSignature: FrameStyle {
        var s = template == .signature ? switched(to: .none) : self
        s.sign = false
        return s
    }

    /// Whether anything is drawn round or on the photo.
    var addsSomething: Bool { template != .none || sign || canvas != nil }

    /// A few words for what a style does: "极简白边 · 3:4 · 封面", "签名水印 · 落款", "原图". `kit`: the signature
    /// is a 水印套件, so its 用法 is named.
    func summary(_ fallback: SignatureSource, shape: Bool = true) -> String {
        guard addsSomething else { return "原图" }
        var parts = [template == .none || template == .signature ? "无边框" : template.short]
        if shape, canvas != nil { parts.append(shapeLabel) }
        if sign || template == .signature { parts.append(mark.label(fallback)) }
        return parts.joined(separator: " · ")
    }

    /// Whether two styles are the same look: 比例, typed-in facts, name and identity aside.
    func sameLook(as o: FrameStyle) -> Bool {
        var a = self, b = o
        a.id = b.id
        a.name = b.name
        a.canvas = b.canvas
        a.manual = b.manual
        return a == b
    }

    /// This look with the typed-in facts left out (they belong to the photos of one post).
    var withoutFacts: FrameStyle {
        var s = self
        s.manual = ManualFields()
        s.name = nil
        return s
    }

    /// The style with one photo's own 比例 (`Post.photoShapes`) over its own; nil keeps it.
    func withCanvas(_ own: CanvasSpec.Kind?) -> FrameStyle {
        guard let own else { return self }
        var s = self
        s.canvas = own == .original ? nil : own
        return s
    }
}

extension Draft {
    /// 样式 (the whole draft) changed these parts of the watermark, and the frame when it gives the draft's new style as
    /// `frame`: as `Post.follow`.
    mutating func follow(_ parts: Set<MarkField>, frame: FrameStyle?) {
        let parts = parts.subtracting(MarkField.keptByPhoto)
        if !parts.isEmpty {
            let left = (photoMarks ?? [:]).compactMapValues { $0.without(parts) }
            photoMarks = left.isEmpty ? nil : left
            if parts.contains(.look) { photoMarkLooks = nil }
        }
        if let frame {
            let left = (photoFrames ?? [:]).compactMapValues { frame.frame(keepingWhatPhotoSet: $0) }
            photoFrames = left.isEmpty ? nil : left
        }
    }
}

extension Post {
    /// A draft that shares its look with the other drafts of its project (`Draft.sharesLook`, for a platform's post).
    var sharesLook: Bool { sharing ?? (isDraft && !(ownStyle ?? false)) }

    /// Older saves: what the post drew with before it carried its style — its `style`; else its `look` mapped
    /// onto a template (with the collection's hand-typed fields); else the collection's style with the post's
    /// `sign` switch. Used to move older saves over (`Store.stylesOnPosts`).
    func frameStyle(_ c: PCollection?) -> FrameStyle {
        if let style { return style }
        let base = c?.frameStyle ?? FrameStyle.preset(.none)
        guard let look else {
            guard let sign else { return base }
            if !sign { return base.withoutSignature }
            var s = base
            s.sign = true
            return s
        }
        var s = FrameStyle.from(look: look, sign: sign ?? base.sign, stock: c?.stock ?? "")
        s.manual = base.manual
        return s
    }

    func applyingArticleStyle(_ collection: PCollection?) -> Post {
        guard let article else { return self }
        var styled = self
        styled.style = article.framed == true ? frameStyle(collection) : nil
        return styled
    }

    /// The post's style; a post without one sends the photos as they are.
    var styleNow: FrameStyle { style ?? .preset(.none) }

    func frameStyle(for id: String) -> FrameStyle {
        styleNow.withFrame(of: photoFrames?[id]).withFacts(photoFacts?[id])
            .withPlacement(photoMarkPlaces?[id]).withPhotoMark(photoMarks?[id]?.used).withCanvas(photoShapes?[id])
    }

    mutating func follow(_ parts: Set<MarkField>, frame: FrameStyle?) {
        let parts = parts.subtracting(MarkField.keptByPhoto)
        if !parts.isEmpty {
            let left = (photoMarks ?? [:]).compactMapValues { $0.without(parts) }
            photoMarks = left.isEmpty ? nil : left
            if parts.contains(.look) { photoMarkLooks = nil }
        }
        if let frame {
            let left = (photoFrames ?? [:]).compactMapValues { frame.frame(keepingWhatPhotoSet: $0) }
            photoFrames = left.isEmpty ? nil : left
        }
    }

    /// Whether photo `id` sets anything its own way.
    func photoHasOwn(_ id: String) -> Bool {
        photoFrames?[id] != nil || photoFacts?[id] != nil || photoMarks?[id]?.used != nil
            || photoMarkPlaces?[id] != nil || photoShapes?[id] != nil
    }

    /// The 比例 photo `id` goes out in: its own, else the post's.
    func shape(of id: String) -> CanvasSpec.Kind { photoShapes?[id] ?? shape }

    /// Every photo's style, for the video maker.
    var photoStyleTable: [String: FrameStyle] {
        var out: [String: FrameStyle] = [:]
        for id in ids where out[id] == nil { out[id] = frameStyle(for: id) }
        return out
    }

    /// Every photo's style as it goes out to the album (存入相簿): an older post's fixed 比例 kept on the side folded in.
    var albumStyles: [String: FrameStyle] {
        guard aspect != .original else { return photoStyleTable }
        return photoStyleTable.mapValues { s in
            var t = s
            t.canvas = CanvasSpec.Kind(aspect)
            return t
        }
    }

    /// The picture's shape: a fixed 比例 (older saves kept it in `aspect`), or 原比例.
    var shape: CanvasSpec.Kind {
        aspect != .original ? CanvasSpec.Kind(aspect) : (style?.canvas ?? .original)
    }

    /// "3:4 · 1080×1440", or "原比例".
    var shapeLabel: String {
        CanvasSpec.fixed(shape).size.map { "\(shape.label) · \(Int($0.width))×\(Int($0.height))" } ?? shape.label
    }

    /// "3:4 1080×1440", or "原比例", for summaries.
    /// "3:4（1080×1440）" at the platform's size; "3:4 · 原图画质" at the photo's own.
    func shapeText(quality: PublishQuality = .platform) -> String {
        if quality == .original { return shape.label + " · 原图画质" }
        return CanvasSpec.fixed(shape).size.map { "\(shape.label)（\(Int($0.width))×\(Int($0.height))）" } ?? shape.label
    }

    /// Sets the 比例 on the post's style (where it lives now).
    mutating func setShape(_ k: CanvasSpec.Kind) {
        var s = styleNow
        s.canvas = k == .original ? nil : k
        style = s
        aspect = .original
    }
}

extension CanvasSpec.Kind {
    init(_ a: PostAspect) {
        switch a {
        case .r3x4: self = .r3x4
        case .r4x5: self = .r4x5
        case .r1x1: self = .r1x1
        case .r9x16: self = .r9x16
        case .original: self = .original
        }
    }
}

/// What single photos set in one draft (调整此张): watermark parts, frame, facts, and the older 仅这张 color and position.
struct PhotoSettings {
    var marks: [String: PhotoMark]
    var frames: [String: FrameStyle]
    var facts: [String: ManualFields]
    var looks: [String: MarkLook]
    var places: [String: MarkPlacement]

    init(_ p: Post) {
        marks = p.photoMarks ?? [:]
        frames = p.photoFrames ?? [:]
        facts = p.photoFacts ?? [:]
        looks = p.photoMarkLooks ?? [:]
        places = p.photoMarkPlaces ?? [:]
    }

    func put(on p: inout Post) {
        p.photoMarks = marks.isEmpty ? nil : marks
        p.photoFrames = frames.isEmpty ? nil : frames
        p.photoFacts = facts.isEmpty ? nil : facts
        p.photoMarkLooks = looks.isEmpty ? nil : looks
        p.photoMarkPlaces = places.isEmpty ? nil : places
    }

    init(_ d: Draft) {
        marks = d.photoMarks ?? [:]
        frames = d.photoFrames ?? [:]
        facts = d.photoFacts ?? [:]
        looks = d.photoMarkLooks ?? [:]
        places = d.photoMarkPlaces ?? [:]
    }

    func put(on d: inout Draft) {
        d.photoMarks = marks.isEmpty ? nil : marks
        d.photoFrames = frames.isEmpty ? nil : frames
        d.photoFacts = facts.isEmpty ? nil : facts
        d.photoMarkLooks = looks.isEmpty ? nil : looks
        d.photoMarkPlaces = places.isEmpty ? nil : places
    }

    /// Every photo it sets something for.
    var photos: Set<String> {
        Set(marks.keys).union(frames.keys).union(facts.keys).union(looks.keys).union(places.keys)
    }

    /// What it sets for one photo, all of it; nil when nothing.
    struct Entry: Equatable {
        var mark: PhotoMark?
        var frame: FrameStyle?
        var facts: ManualFields?
        var look: MarkLook?
        var place: MarkPlacement?
    }

    func entry(_ id: String) -> Entry? {
        let e = Entry(mark: marks[id], frame: frames[id], facts: facts[id], look: looks[id], place: places[id])
        return e == Entry() ? nil : e
    }

    /// What it sets for `photos` alone.
    func only(_ photos: Set<String>) -> PhotoSettings {
        var s = self
        s.marks = marks.filter { photos.contains($0.key) }
        s.frames = frames.filter { photos.contains($0.key) }
        s.facts = facts.filter { photos.contains($0.key) }
        s.looks = looks.filter { photos.contains($0.key) }
        s.places = places.filter { photos.contains($0.key) }
        return s
    }

    /// `a` and `b` put together photo by photo, part by part, nothing dropped: where both set the same part of a photo,
    /// `a`'s wins where `aWins`, `b`'s elsewhere. The winner's older 仅这张 position beats a newer one of the other's.
    static func merged(_ a: PhotoSettings, _ b: PhotoSettings, aWins: (String) -> Bool) -> PhotoSettings {
        var s = a
        s.marks = pick(a.marks, b.marks, aWins) { w, l in
            var values = l.values
            for f in w.fields { values.take(f, from: w.values) }
            return PhotoMark(fields: w.fields.union(l.fields), values: values)
        }
        for id in Set(a.places.keys).union(b.places.keys) {
            let (w, l) = aWins(id) ? (a, b) : (b, a)
            if w.places[id] != nil, w.marks[id]?.fields.contains(.place) != true, l.marks[id]?.fields.contains(.place) == true {
                s.marks[id] = s.marks[id]?.without([.place])
            }
        }
        s.frames = pick(a.frames, b.frames, aWins) { w, _ in w }
        s.facts = pick(a.facts, b.facts, aWins) { w, l in w.over(l) }
        s.looks = pick(a.looks, b.looks, aWins) { w, _ in w }
        s.places = pick(a.places, b.places, aWins) { w, _ in w }
        return s
    }

    /// `x` and `y` photo by photo; `both(winner, other)` where the two set the same photo, `x`'s winning where `xWins`.
    private static func pick<V>(_ x: [String: V], _ y: [String: V], _ xWins: (String) -> Bool, _ both: (V, V) -> V) -> [String: V] {
        var out = y
        for (id, v) in x { out[id] = out[id].map { xWins(id) ? both(v, $0) : both($0, v) } ?? v }
        return out
    }
}
