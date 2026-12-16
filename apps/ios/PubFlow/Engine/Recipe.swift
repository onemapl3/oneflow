import CoreGraphics
import Foundation

// Same recipe model as the web app (apps/web/src/lib/types.ts), so edits mean the same thing everywhere.
enum FrameKind: String, Codable { case none, canvas, film }
enum FilmStyle: String, Codable { case narrow, sprocket, paper }
enum FitMode: String, Codable { case contain, cover }
enum WMAnchor: String, Codable { case canvas, photo }

struct WMPos: Codable, Equatable {
    var x: Double
    var y: Double
    var size: Double
    var opacity: Double
}

struct CanvasOptions: Codable, Equatable {
    var aspect = "3:4"
    var landscape = false
    var margin = 0.06
    var bg = "#FFFFFF"
    var fit: FitMode = .contain
    var info = false
}

struct FilmOptions: Codable, Equatable {
    var style: FilmStyle = .narrow
    var stock = ""
    var frame = ""
    var note = ""
}

struct WatermarkOptions: Codable, Equatable {
    var on = false
    var anchor: WMAnchor = .canvas
    var L = WMPos(x: 0.5, y: 0.92, size: 0.2, opacity: 0.9)
    var P = WMPos(x: 0.5, y: 0.94, size: 0.3, opacity: 0.9)
}

struct Recipe: Codable, Equatable {
    var frame: FrameKind = .none
    var canvas = CanvasOptions()
    var film = FilmOptions()
    var wm = WatermarkOptions()
    var crop = "original"
    var rot = 0
    var straighten = 0.0
    var temp = 0.0
    var tint = 0.0
    var light = 0.0
    var preset: String? = nil
    /// A crop placed by hand (x, y, w, h as fractions of the rotated photo); overrides the centered `crop`.
    var box: [Double]? = nil

    var isPlain: Bool {
        frame == .none && !wm.on && crop == "original" && box == nil && rot == 0 && straighten == 0 && temp == 0 && tint == 0 && light == 0
    }
}

let ASPECTS: [String: (CGFloat, CGFloat)] = [
    "1:1": (1, 1), "4:5": (4, 5), "3:4": (3, 4), "2:3": (2, 3), "3:5": (3, 5), "9:16": (9, 16), "16:9": (16, 9),
    "4:3": (4, 3), "5:4": (5, 4), "3:2": (3, 2),
]

struct FilmStock: Identifiable {
    let id: String
    let edge: String
    var short: String { id.replacingOccurrences(of: "Kodak ", with: "").replacingOccurrences(of: "Fujifilm ", with: "") }
}

let STOCKS: [FilmStock] = [
    FilmStock(id: "Kodak Portra 400", edge: "KODAK PORTRA 400"),
    FilmStock(id: "Kodak Ektar 100", edge: "KODAK EKTAR 100"),
    FilmStock(id: "Kodak UltraMax 400", edge: "KODAK ULTRAMAX 400"),
    FilmStock(id: "Kodak Gold 200", edge: "KODAK GOLD 200"),
    FilmStock(id: "Kodak 5207", edge: "KODAK 5207 VISION3 250D"),
    FilmStock(id: "Kodak 5203", edge: "KODAK 5203 VISION3 50D"),
    FilmStock(id: "Fujifilm C200", edge: "FUJIFILM C200"),
]

func edgeText(_ stock: String) -> String {
    STOCKS.first { $0.id == stock }?.edge ?? stock.uppercased()
}

struct Preset: Identifiable {
    let id: String
    let name: String
    let apply: (inout Recipe) -> Void
}

let PRESETS: [Preset] = [
    Preset(id: "narrow", name: "窄黑边") { $0.frame = .film; $0.film.style = .narrow },
    Preset(id: "narrow-sign", name: "窄黑边签名") { r in
        r.frame = .film; r.film.style = .narrow; r.wm.on = true; r.wm.anchor = .photo
        r.wm.L = WMPos(x: 0.5, y: 0.9, size: 0.2, opacity: 0.85)
        r.wm.P = WMPos(x: 0.5, y: 0.93, size: 0.32, opacity: 0.85)
    },
    Preset(id: "sprocket", name: "135 齿孔") { $0.frame = .film; $0.film.style = .sprocket },
    Preset(id: "paper", name: "相纸") { $0.frame = .film; $0.film.style = .paper },
    Preset(id: "white34", name: "白边 3:4") { $0.frame = .canvas; $0.canvas = CanvasOptions(aspect: "3:4", landscape: false, margin: 0.06, bg: "#FFFFFF", fit: .contain, info: false) },
    Preset(id: "white11", name: "白边 1:1") { $0.frame = .canvas; $0.canvas = CanvasOptions(aspect: "1:1", landscape: false, margin: 0.05, bg: "#FFFFFF", fit: .contain, info: false) },
    Preset(id: "info", name: "参数栏") { $0.frame = .canvas; $0.canvas = CanvasOptions(aspect: "original", landscape: false, margin: 0.035, bg: "#FFFFFF", fit: .contain, info: true) },
    Preset(id: "black45", name: "黑边 4:5") { $0.frame = .canvas; $0.canvas = CanvasOptions(aspect: "4:5", landscape: false, margin: 0.05, bg: "#111111", fit: .contain, info: false) },
    Preset(id: "sign", name: "仅签名") { r in r.frame = .none; r.wm.on = true; r.wm.anchor = .canvas },
]

/// Keeps crop, rotation, color and film facts from `base`; replaces the frame and signature with the preset's.
func applyPreset(_ base: Recipe?, _ id: String) -> Recipe {
    var r = Recipe()
    if let base {
        r.crop = base.crop; r.rot = base.rot; r.straighten = base.straighten
        r.temp = base.temp; r.tint = base.tint; r.light = base.light
        r.film.stock = base.film.stock; r.film.frame = base.film.frame; r.film.note = base.film.note
        r.wm.L = base.wm.L; r.wm.P = base.wm.P
    }
    if id == "none" {
        r.preset = "none"
        return r
    }
    PRESETS.first { $0.id == id }?.apply(&r)
    r.preset = id
    return r
}
