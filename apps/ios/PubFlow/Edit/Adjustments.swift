import CoreImage
import CoreImage.CIFilterBuiltins
import Metal
import UIKit


/// Applies the sliders to an image. `seed` places the film grain, so one photo always gets the same grain.
func apply(_ a: Adjust, to image: CIImage, seed: Int) -> CIImage {
    Edits.apply(a, to: image, seed: seed)
}

/// Slider value (−100…100, grain 0…100) to filter parameter. `v` is the slider value / 100.
enum AdjustMap {
    /// CIExposureAdjust EV: ±2 stops.
    static func ev(_ v: Double) -> Double { v * 2 }
    /// CIColorControls brightness offset: ±0.2.
    static func brightness(_ v: Double) -> Double { v * 0.2 }
    /// CIColorControls contrast: 0.5…1.5.
    static func contrast(_ v: Double) -> Double { 1 + v * 0.5 }
    /// CIColorControls saturation: 0 (gray)…2.
    static func saturation(_ v: Double) -> Double { 1 + v }
    /// CIVibrance amount: −1…1.
    static func vibrance(_ v: Double) -> Double { v }
    /// CIHighlightShadowAdjust highlight amount: 0.3 (pulled down)…1 (unchanged). Brighter highlights go through the tone curve.
    static func highlightAmount(_ v: Double) -> Double { 1 + min(v, 0) * 0.7 }
    /// CIHighlightShadowAdjust shadow amount: −1…1.
    static func shadowAmount(_ v: Double) -> Double { v }
    /// CITemperatureAndTint source white point (the target stays at 6500 K, tint 0):
    /// a higher source temperature warms the picture, a positive source tint turns it magenta. 4000…9000 K, tint −100…100.
    static func neutral(warmth w: Double, tint t: Double) -> CGPoint { CGPoint(x: 6500 + w * 2500, y: t * 100) }
    /// CIUnsharpMask with a radius of 2 % of the long edge, intensity 0…0.7. Below 0, a dissolve of up to 60 %
    /// toward a blur of the same radius (softer local contrast).
    static func clarity(_ v: Double) -> Double { v * 0.7 }
    static func clarityBlend(_ v: Double) -> Double { -min(v, 0) * 0.6 }
    static func clarityRadius(long: Double) -> Double { long * 0.02 }
    /// CISharpenLuminance sharpness 0…1.2 (radius 1.69 px, more above 1500 px); below 0 a Gaussian blur of up to 1.2 px
    /// (more above 1500 px).
    static func sharpness(_ v: Double) -> Double { v * 1.2 }
    /// CIVignette intensity −1…1 at radius 1.5 (positive darkens the corners).
    static func vignette(_ v: Double) -> Double { v }
    static let vignetteRadius = 1.5
    /// Grain contrast: 0…0.5 of a mid-gray noise layer, overlay-blended. Grain size grows with the image (1 px per 1500 px).
    static func grain(_ v: Double) -> Double { max(v, 0) * 0.5 }

    /// CIToneCurve y values at x = 0, .25, .5, .75, 1 for whites, blacks, fade and brighter highlights.
    static func curve(_ a: Adjust) -> [Double] {
        var y = [0, 0.25, 0.5, 0.75, 1.0]
        let w = a.whites / 100, b = a.blacks / 100, f = a.fade / 100, h = a.highlights / 100
        if w > 0 { y[3] += 0.08 * w } else { y[4] += 0.15 * w; y[3] += 0.05 * w }
        if b > 0 { y[0] += 0.12 * b; y[1] += 0.04 * b } else { y[1] += 0.08 * b }
        if f > 0 { y[0] += 0.2 * f; y[1] += 0.08 * f; y[4] -= 0.05 * f } else { y[1] += 0.05 * f; y[3] -= 0.05 * f }
        if h > 0 { y[3] += 0.07 * h }
        return y.map { min(max($0, 0), 1) }
    }
}

enum Edits {
    /// One Metal-backed context for every edit render in the app.
    static let context: CIContext = {
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: [.cacheIntermediates: false, .name: "PubFlow.edits"])
        }
        return CIContext(options: [.cacheIntermediates: false])
    }()

    static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    static func apply(_ a: Adjust, to image: CIImage, seed: Int) -> CIImage {
        guard !a.isNeutral else { return image }
        let ext = image.extent
        let long = Double(max(ext.width, ext.height))
        var img = image
        if let film = a.film, film.isOn { img = film.apply(to: img) }

        if a.exposure != 0 {
            let f = CIFilter.exposureAdjust()
            f.inputImage = img
            f.ev = Float(AdjustMap.ev(a.exposure / 100))
            img = f.outputImage ?? img
        }
        if a.warmth != 0 || a.tint != 0 {
            let f = CIFilter.temperatureAndTint()
            f.inputImage = img
            let n = AdjustMap.neutral(warmth: a.warmth / 100, tint: a.tint / 100)
            f.neutral = CIVector(x: n.x, y: n.y)
            f.targetNeutral = CIVector(x: 6500, y: 0)
            img = f.outputImage ?? img
        }
        if a.highlights < 0 || a.shadows != 0 {
            let f = CIFilter.highlightShadowAdjust()
            f.inputImage = img.clampedToExtent()
            f.highlightAmount = Float(AdjustMap.highlightAmount(a.highlights / 100))
            f.shadowAmount = Float(AdjustMap.shadowAmount(a.shadows / 100))
            img = (f.outputImage ?? img).cropped(to: ext)
        }
        if a.whites != 0 || a.blacks != 0 || a.fade != 0 || a.highlights > 0 {
            let y = AdjustMap.curve(a)
            let f = CIFilter.toneCurve()
            f.inputImage = img
            f.point0 = CGPoint(x: 0, y: y[0])
            f.point1 = CGPoint(x: 0.25, y: y[1])
            f.point2 = CGPoint(x: 0.5, y: y[2])
            f.point3 = CGPoint(x: 0.75, y: y[3])
            f.point4 = CGPoint(x: 1, y: y[4])
            img = f.outputImage ?? img
        }
        if a.brightness != 0 || a.contrast != 0 || a.saturation != 0 {
            let f = CIFilter.colorControls()
            f.inputImage = img
            f.brightness = Float(AdjustMap.brightness(a.brightness / 100))
            f.contrast = Float(AdjustMap.contrast(a.contrast / 100))
            f.saturation = Float(AdjustMap.saturation(a.saturation / 100))
            img = f.outputImage ?? img
        }
        if a.vibrance != 0 {
            let f = CIFilter.vibrance()
            f.inputImage = img
            f.amount = Float(AdjustMap.vibrance(a.vibrance / 100))
            img = f.outputImage ?? img
        }
        if a.clarity > 0 {
            let f = CIFilter.unsharpMask()
            f.inputImage = img.clampedToExtent()
            f.radius = Float(AdjustMap.clarityRadius(long: long))
            f.intensity = Float(AdjustMap.clarity(a.clarity / 100))
            img = (f.outputImage ?? img).cropped(to: ext)
        } else if a.clarity < 0 {
            let soft = img.clampedToExtent().applyingGaussianBlur(sigma: AdjustMap.clarityRadius(long: long) / 2).cropped(to: ext)
            let f = CIFilter.dissolveTransition()
            f.inputImage = img
            f.targetImage = soft
            f.time = Float(AdjustMap.clarityBlend(a.clarity / 100))
            img = (f.outputImage ?? img).cropped(to: ext)
        }
        if a.sharpness > 0 {
            let f = CIFilter.sharpenLuminance()
            f.inputImage = img.clampedToExtent()
            f.sharpness = Float(AdjustMap.sharpness(a.sharpness / 100))
            f.radius = Float(1.69 * max(1, long / 1500))
            img = (f.outputImage ?? img).cropped(to: ext)
        } else if a.sharpness < 0 {
            img = img.clampedToExtent()
                .applyingGaussianBlur(sigma: -AdjustMap.sharpness(a.sharpness / 100) * max(1, long / 1500))
                .cropped(to: ext)
        }
        if a.vignette != 0 {
            let f = CIFilter.vignette()
            f.inputImage = img
            f.intensity = Float(AdjustMap.vignette(a.vignette / 100))
            f.radius = Float(AdjustMap.vignetteRadius)
            img = (f.outputImage ?? img).cropped(to: ext)
        }
        if a.fade < 0 {
            // Negative fade: a touch of extra density as well as the deeper curve.
            img = img.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1 - a.fade / 100 * 0.1])
        }
        if a.grain > 0 { img = grain(img, amount: AdjustMap.grain(a.grain / 100), seed: seed, long: long) }
        return img.cropped(to: ext)
    }

    /// Mono noise around mid-gray, overlay-blended. The same seed always gives the same grain.
    private static func grain(_ img: CIImage, amount: Double, seed: Int, long: Double) -> CIImage {
        let ext = img.extent
        let scale = max(0.5, long / 1500)
        let dx = CGFloat(seed % 997) * 13, dy = CGFloat((seed / 997) % 997) * 7
        guard let random = CIFilter.randomGenerator().outputImage else { return img }
        let noise = random
            .transformed(by: CGAffineTransform(translationX: dx, y: dy))
            .samplingNearest()
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: ext.minX, y: ext.minY))
            .cropped(to: ext)
        let a = CGFloat(amount)
        let mono = noise.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: a, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: a, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: a, y: 0, z: 0, w: 0),
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 0.5 - a / 2, y: 0.5 - a / 2, z: 0.5 - a / 2, w: 1),
        ])
        return mono.applyingFilter("CIOverlayBlendMode", parameters: [kCIInputBackgroundImageKey: img]).cropped(to: ext)
    }

    // MARK: geometry for the editor

    /// Turned by quarter turns clockwise (like `Renderer`), then mirrored left to right if flipped: what the editor shows.
    static func orient(_ image: CIImage, rot: Int, flipH: Bool) -> CIImage {
        let turns = ((rot % 4) + 4) % 4
        let o: [CGImagePropertyOrientation] = [.up, .right, .down, .left]
        var img = image.oriented(o[turns])
        if flipH { img = img.oriented(.upMirrored) }
        return img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
    }

    /// The flip done before rotation, so that `Renderer`'s rotation afterwards gives the editor's picture.
    static func preFlip(_ image: CIImage, geo: Geo) -> CIImage {
        guard geo.flipH == true else { return image }
        let img = image.oriented(geo.rot % 2 == 0 ? .upMirrored : .downMirrored)
        return img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
    }

    /// The editor's proxy. (Pinning it as a cached GPU intermediate measured slower in the simulator, so it stays plain.)
    static func proxy(_ cg: CGImage) -> CIImage {
        CIImage(cgImage: cg)
    }

    static func cgImage(_ image: CIImage, colorSpace: CGColorSpace? = nil) -> CGImage? {
        let space = colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? sRGB
        return context.createCGImage(image, from: image.extent.integral, format: .RGBA8, colorSpace: space)
    }

    // MARK: render paths

    /// Adjustments and flip baked into the source, ready for `Renderer` (rotation, straighten, crop, frame).
    /// Returns `src` untouched when there is nothing to do.
    static func prepare(_ src: SourcePhoto, adjust: Adjust?, geo: Geo, seed: Int) -> SourcePhoto {
        let a = adjust ?? Adjust()
        guard !a.isNeutral || geo.flipH == true || geo.hasPerspective else { return src }
        var ci = CIImage(cgImage: src.image)
        ci = apply(a, to: ci, seed: seed)
        if let projection = geo.projection {
            let oriented = orient(ci, rot: geo.rot, flipH: geo.flipH == true)
            ci = orient(projection.project(oriented), rot: -geo.rot, flipH: false)
        } else {
            ci = preFlip(ci, geo: geo)
        }
        guard let cg = cgImage(ci, colorSpace: src.image.colorSpace) else { return src }
        return SourcePhoto(image: cg, facts: src.facts)
    }

    /// The photo with all its edits and no frame, `outLong` pixels on the long edge.
    static func render(_ src: SourcePhoto, item: PItem, outLong: CGFloat) -> UIImage {
        let ready = prepare(src, adjust: item.adjust, geo: item.geo, seed: item.seed)
        return Renderer.render(ready, recipe: Recipe(geo: item.geo), outLong: outLong, signature: SignatureSettings())
    }

    /// Needs more than a quarter-turned library thumbnail.
    static func needsRender(_ item: PItem) -> Bool {
        let g = item.geo
        return !(item.adjust?.isNeutral ?? true) || g.flipH == true || g.box != nil || g.crop != "original" || g.straighten != 0 || g.hasPerspective
    }

    // MARK: 自动

    /// Runs Core Image's auto enhance once and writes what it found into the sliders, like 自动 in Photos.
    /// Vibrance and shadows/highlights come straight from the auto filters; exposure and contrast are then
    /// solved so the sliders reach the same mean and spread of brightness as the auto result.
    static func auto(_ image: CIImage) -> Adjust {
        let small = image.transformed(by: CGAffineTransform(scaleX: min(1, 256 / max(image.extent.width, image.extent.height)),
                                                           y: min(1, 256 / max(image.extent.width, image.extent.height))))
        var a = Adjust()
        let filters = small.autoAdjustmentFilters(options: [.redEye: false])
        guard !filters.isEmpty else { return a }
        var target = small
        for f in filters {
            f.setValue(target, forKey: kCIInputImageKey)
            target = f.outputImage ?? target
            switch f.name {
            case "CIVibrance":
                if let v = f.value(forKey: "inputAmount") as? NSNumber { a.vibrance = (v.doubleValue * 100).rounded() }
            case "CIHighlightShadowAdjust":
                if let s = f.value(forKey: "inputShadowAmount") as? NSNumber { a.shadows = (s.doubleValue * 100).rounded() }
                if let h = f.value(forKey: "inputHighlightAmount") as? NSNumber, h.doubleValue < 1 {
                    a.highlights = ((h.doubleValue - 1) / 0.7 * 100).rounded()
                }
            default:
                break
            }
        }
        guard let goal = lumaStats(target), let now = lumaStats(apply(a, to: small, seed: 0)) else { return a }
        func lin(_ x: Double) -> Double { pow(max(x, 0.01), 2.2) }
        let ev = log2(lin(goal.mean) / lin(now.mean))
        a.exposure = min(max((ev / 2 * 100).rounded(), -60), 60)
        if let mid = lumaStats(apply(a, to: small, seed: 0)), mid.std > 0.005 {
            a.contrast = min(max(((goal.std / mid.std - 1) / 0.5 * 100).rounded(), -50), 50)
        }
        if abs(a.exposure) < 3 { a.exposure = 0 }
        if abs(a.contrast) < 3 { a.contrast = 0 }
        for k in AdjustKey.allCases { a[k] = a[k] } // clamp into each slider's range
        return a
    }

    /// Mean and spread of brightness (sRGB values, 0…1) of a small image.
    static func lumaStats(_ image: CIImage) -> (mean: Double, std: Double)? {
        let ext = image.extent.integral
        let w = Int(ext.width), h = Int(ext.height)
        guard w > 0, h > 0, w * h < 400_000 else { return nil }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        context.render(image, toBitmap: &px, rowBytes: w * 4, bounds: ext, format: .RGBA8, colorSpace: sRGB)
        var sum = 0.0, sq = 0.0
        for i in stride(from: 0, to: px.count, by: 4) {
            let l = (0.299 * Double(px[i]) + 0.587 * Double(px[i + 1]) + 0.114 * Double(px[i + 2])) / 255
            sum += l
            sq += l * l
        }
        let n = Double(w * h), m = sum / n
        return (m, max(0, sq / n - m * m).squareRoot())
    }
}

extension Recipe {
    /// Only the geometry of a photo: no frame, no signature.
    init(geo: Geo) {
        self.init()
        crop = geo.crop
        rot = geo.rot
        straighten = geo.canvasAngle
        box = geo.box
    }
}
