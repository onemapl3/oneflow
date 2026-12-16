import Accelerate
import AVFoundation
import CoreImage
import UIKit


enum VideoColor {
    static let space = CGColorSpace(name: CGColorSpace.sRGB)!
    static let ci = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, .cacheIntermediates: false])

    static func tag(_ pb: CVPixelBuffer) {
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
    }
}

/// One-shot thread-safe boolean claim used by cancellation handlers.
private final class ManagedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false
    func claim() -> Bool {
        lock.withLock {
            if claimed { return false }
            claimed = true
            return true
        }
    }
}

/// Bounded thread-safe cache for pre-rendered video watermarks (ink + soft drop shadow) across slides.
private enum VideoWatermarkCache {
    private static let lock = NSLock()
    private static var entries: [(mark: CGImage, w: Int, h: Int, dark: Bool, value: (image: CGImage, pad: CGFloat))] = []

    static func get(mark: CGImage, w: Int, h: Int, dark: Bool, compute: () -> (image: CGImage, pad: CGFloat)?) -> (image: CGImage, pad: CGFloat)? {
        if let hit = lock.withLock({ entries.first(where: { $0.mark === mark && $0.w == w && $0.h == h && $0.dark == dark })?.value }) {
            return hit
        }
        guard let computed = compute() else { return nil }
        lock.withLock {
            entries.removeAll { $0.mark === mark && $0.w == w && $0.h == h && $0.dark == dark }
            entries.append((mark, w, h, dark, computed))
            if entries.count > 12 { entries.removeFirst() }
        }
        return computed
    }
}

/// Every photo of a video as a bitmap the size of the canvas, ready to draw. `place` makes one (the photo with its edits,
/// in the draft's style or fitted); `keep` bounds how many stay in memory: the export keeps a few, the preview all.
final class VideoFrames: @unchecked Sendable {
    let size: CGSize
    let keep: Int
    private let place: (String, CGSize) async -> CGImage?
    private var cache: [String: CIImage] = [:]
    private var cgCache: [String: CGImage] = [:]
    private var order: [String] = []
    private var failed = Set<String>()
    private var inFlight: [String: (task: Task<CGImage?, Never>, waiters: Int)] = [:]
    private let lock = NSLock()

    init(size: CGSize, keep: Int, place: @escaping (String, CGSize) async -> CGImage?) {
        self.size = size
        self.keep = keep
        self.place = place
    }

    deinit {
        let tasks = lock.withLock { inFlight.values.map(\.task) }
        for t in tasks { t.cancel() }
    }

    var canvas: CGRect { CGRect(origin: .zero, size: size) }

    /// Photo `id` on the canvas; black until it is ready.
    func image(_ id: String) -> CIImage {
        lock.lock(); defer { lock.unlock() }
        return cache[id] ?? CIImage(color: .black).cropped(to: canvas)
    }

    func cgImage(_ id: String) -> CGImage? {
        lock.lock(); defer { lock.unlock() }
        return cgCache[id]
    }

    func has(_ id: String) -> Bool { lock.lock(); defer { lock.unlock() }; return cache[id] != nil }

    /// Photos that could not be read (not downloaded from iCloud, gone from the library).
    func missing(_ ids: [String]) -> [String] { lock.lock(); defer { lock.unlock() }; return ids.filter(failed.contains) }

    /// Photos of `ids` not made yet and not tried.
    func pending(_ ids: [String]) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return ids.filter { cache[$0] == nil && !failed.contains($0) }
    }

    /// Loads one slide with single-flight deduplication and ref-counted cancellation so foreground encoding and
    /// background prefetch share work while cancelling the export immediately cancels abandoned loads.
    private func loadOne(_ id: String, pinning pinned: Set<String>) async {
        let task: Task<CGImage?, Never>? = lock.withLock {
            if cache[id] != nil { return nil }
            if var existing = inFlight[id] {
                existing.waiters += 1
                inFlight[id] = existing
                return existing.task
            }
            let place = self.place
            let size = self.size
            let t = Task<CGImage?, Never> { await place(id, size) }
            inFlight[id] = (t, 1)
            return t
        }
        guard let task else { return }
        let decremented = ManagedFlag()
        func releaseWaiter(cancelIfLast: Bool) {
            guard decremented.claim() else { return }
            let toCancel: Task<CGImage?, Never>? = lock.withLock {
                guard var entry = inFlight[id], entry.task == task else { return nil }
                entry.waiters -= 1
                if entry.waiters <= 0 && cancelIfLast {
                    inFlight[id] = nil
                    return entry.task
                }
                inFlight[id] = entry
                return nil
            }
            toCancel?.cancel()
        }
        let cg = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            releaseWaiter(cancelIfLast: true)
        }
        let cancelled = Task.isCancelled || task.isCancelled
        releaseWaiter(cancelIfLast: false)
        lock.withLock {
            if inFlight[id]?.task == task { inFlight[id] = nil }
            if let cg {
                failed.remove(id)
                cgCache[id] = cg
                cache[id] = CIImage(cgImage: cg)
                order.removeAll { $0 == id }
                order.append(id)
                while order.count > keep, let j = order.firstIndex(where: { !pinned.contains($0) }) {
                    let evicted = order.remove(at: j)
                    cache[evicted] = nil
                    cgCache[evicted] = nil
                }
            } else if cache[id] == nil && !cancelled {
                failed.insert(id)
            }
        }
    }

    /// Makes the ones of `ids` not made yet using bounded parallelism; the oldest others go when more than `keep` are held.
    func ensure(_ ids: [String]) async {
        await prefetch(ids, pinning: Set(ids))
    }

    /// Prepares `ids` in bounded parallel while keeping `pinned` slides from being evicted.
    func prefetch(_ ids: [String], pinning pinned: Set<String>, skipInFlight: Bool = false) async {
        var unique: [String] = []
        var seen = Set<String>()
        lock.withLock {
            for id in ids where seen.insert(id).inserted && cache[id] == nil {
                if skipInFlight && inFlight[id] != nil { continue }
                unique.append(id)
            }
        }
        guard !unique.isEmpty else { return }
        let limit = min(6, unique.count)
        if limit == 1 {
            guard !Task.isCancelled else { return }
            await loadOne(unique[0], pinning: pinned)
            return
        }
        await withTaskGroup(of: Void.self) { group in
            var next = 0
            while next < limit {
                let id = unique[next]
                next += 1
                group.addTask { [self] in
                    guard !Task.isCancelled else { return }
                    await self.loadOne(id, pinning: pinned)
                }
            }
            while await group.next() != nil {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    break
                }
                if next < unique.count {
                    let id = unique[next]
                    next += 1
                    group.addTask { [self] in
                        guard !Task.isCancelled else { return }
                        await self.loadOne(id, pinning: pinned)
                    }
                }
            }
        }
    }

    /// Seed a newly configured preview with bitmaps whose placement is unchanged. In-flight work
    /// still belongs to the old preview and cannot overwrite a slide in the new one.
    func reuse(_ ids: [String], from old: VideoFrames) {
        old.lock.lock()
        let hits = ids.compactMap { id in old.cache[id].map { (id, $0, old.cgCache[id]) } }
        old.lock.unlock()
        lock.lock()
        for (id, image, cg) in hits {
            cache[id] = image
            if let cg { cgCache[id] = cg }
            order.append(id)
        }
        lock.unlock()
    }

    private static func oriented(_ photo: CGImage, frame: SlideFrame) -> CIImage {
        let rotations: [CGImagePropertyOrientation] = [.up, .right, .down, .left]
        var image = CIImage(cgImage: photo).oriented(rotations[(frame.turns % 4 + 4) % 4])
        if frame.flip { image = image.oriented(.upMirrored) }
        return image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
    }

    /// A styled slide zooms the window inside the oriented photo. Coordinates start at the top left.
    static func styledPhoto(_ photo: CGImage, frame: SlideFrame?) -> CGImage? {
        guard let frame, frame.turns % 4 != 0 || frame.flip || frame.scale > 1 else { return photo }
        let image = oriented(photo, frame: frame)
        let bounds = image.extent
        let zoom = max(1, frame.scale)
        let w = bounds.width / zoom, h = bounds.height / zoom
        let x = min(bounds.width - w, max(0, (bounds.width - w) / 2 + frame.x * bounds.width))
        let y = min(bounds.height - h, max(0, (bounds.height - h) / 2 - frame.y * bounds.height))
        let crop = CGRect(x: x, y: y, width: w, height: h).integral
        return VideoColor.ci.createCGImage(image, from: crop, format: .BGRA8, colorSpace: VideoColor.space)
    }

    static func fitted(_ photo: CGImage, size: CGSize, fit: VideoFit, frame: SlideFrame? = nil) -> CGImage? {
        let W = size.width, H = size.height
        let canvas = CGRect(origin: .zero, size: size)
        let frame = frame ?? SlideFrame()
        let p = oriented(photo, frame: frame)
        let pw = p.extent.width, ph = p.extent.height
        let fit = frame.fit ?? fit
        let fillS = max(W / pw, H / ph)
        let scale = (fit == .fill ? fillS : min(W / pw, H / ph)) * frame.scale
        let front = p.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            .transformed(by: CGAffineTransform(translationX: (W - pw * scale) / 2 + frame.x * W,
                                               y: (H - ph * scale) / 2 - frame.y * H))
        var back = CIImage(color: .black).cropped(to: canvas)
        if fit == .blur {
            // A quarter-size copy blurred and scaled back up: the same look for a fraction of the work.
            let q: CGFloat = 0.25
            let small = p.transformed(by: CGAffineTransform(scaleX: fillS * q, y: fillS * q))
            let blurred = small.clampedToExtent()
                .applyingGaussianBlur(sigma: Double(W * q * 0.035))
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0.62, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 0.62, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0.62, w: 0),
                ])
                .cropped(to: small.extent)
                .transformed(by: CGAffineTransform(scaleX: 1 / q, y: 1 / q))
            let backdrop = blurred.transformed(by: CGAffineTransform(translationX: (W - pw * fillS) / 2, y: (H - ph * fillS) / 2))
            back = backdrop.composited(over: back)
        }
        let out = front.composited(over: back)
        return VideoColor.ci.createCGImage(out.cropped(to: canvas), from: canvas, format: .BGRA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }

    /// Pre-built 0.62× darkening lookup table matching the original CIColorMatrix RGB darkening.
    private static let blurDarkenLUT: [UInt8] = (0..<256).map { UInt8(min(255, Int((Double($0) * 0.62).rounded()))) }

    /// Lock-free multi-core 3-pass box blur (Gaussian approximation) + 0.62× darkening via Accelerate vImage.
    private static func makeBlurredBackdrop(photo: CGImage, sw: Int, sh: Int, sigma: Double) -> CGImage? {
        let bitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let rowBytes = sw * 4
        guard let sc = CGContext(data: nil, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: rowBytes,
                                 space: VideoColor.space, bitmapInfo: bitmapInfo),
              let data = sc.data else { return nil }
        sc.interpolationQuality = .low
        sc.draw(photo, in: CGRect(x: 0, y: 0, width: sw, height: sh))

        // Match Gaussian sigma via 3 equal box-blur passes: kernel width ≈ sqrt(12 * sigma^2 / 3 + 1) = sqrt(4*sigma^2 + 1).
        let rawK = Int((sqrt(4.0 * sigma * sigma + 1.0)).rounded())
        let k = UInt32(max(3, rawK | 1))
        var bufA = vImage_Buffer(data: data, height: vImagePixelCount(sh), width: vImagePixelCount(sw), rowBytes: rowBytes)
        let tmpBytes = UnsafeMutableRawPointer.allocate(byteCount: sh * rowBytes, alignment: 16)
        defer { tmpBytes.deallocate() }
        var bufB = vImage_Buffer(data: tmpBytes, height: vImagePixelCount(sh), width: vImagePixelCount(sw), rowBytes: rowBytes)
        let flags = vImage_Flags(kvImageEdgeExtend)
        let scratchSize = max(
            vImageBoxConvolve_ARGB8888(&bufA, &bufB, nil, 0, 0, k, k, nil, flags | vImage_Flags(kvImageGetTempBufferSize)),
            0
        )
        let scratch = scratchSize > 0 ? UnsafeMutableRawPointer.allocate(byteCount: scratchSize, alignment: 16) : nil
        defer { scratch?.deallocate() }
        // 3 passes: A -> B -> A -> B, then darken in place on B and copy back to A (or wrap B).
        vImageBoxConvolve_ARGB8888(&bufA, &bufB, scratch, 0, 0, k, k, nil, flags)
        vImageBoxConvolve_ARGB8888(&bufB, &bufA, scratch, 0, 0, k, k, nil, flags)
        vImageBoxConvolve_ARGB8888(&bufA, &bufB, scratch, 0, 0, k, k, nil, flags)

        // Darken RGB channels by 0.62× while writing back to `sc`'s buffer (`data` = BGRA/BGRX).
        let src = tmpBytes.assumingMemoryBound(to: UInt8.self)
        let dst = data.assumingMemoryBound(to: UInt8.self)
        let count = sh * rowBytes
        blurDarkenLUT.withUnsafeBufferPointer { lut in
            var i = 0
            while i < count {
                dst[i] = lut[Int(src[i])]
                dst[i + 1] = lut[Int(src[i + 1])]
                dst[i + 2] = lut[Int(src[i + 2])]
                dst[i + 3] = 255
                i += 4
            }
        }
        return sc.makeImage()
    }

    static func placed(_ photo: CGImage, size: CGSize, fill: VideoFit, mark: CGImage?, spot: VideoMarkSpot = .auto,
                       border: VideoBorder = .none, borderColor: VideoBorderColor = .white) -> CGImage? {
        let W = size.width, H = size.height
        let outW = max(1, Int(W.rounded())), outH = max(1, Int(H.rounded()))
        let pw = CGFloat(photo.width), ph = CGFloat(photo.height)
        guard pw > 0, ph > 0 else { return nil }
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let c = CGContext(data: nil, width: outW, height: outH, bitsPerComponent: 8, bytesPerRow: 0,
                                space: VideoColor.space, bitmapInfo: bitmapInfo) else { return nil }
        let canvas = CGRect(x: 0, y: 0, width: W, height: H)
        // The photo and its 边框 go whole into the canvas.
        let b = (min(W, H) * border.fraction).rounded()
        let s = min((W - 2 * b) / pw, (H - 2 * b) / ph)
        let w = pw * s, h = ph * s
        let x = ((W - w) / 2).rounded(), y = ((H - h) / 2).rounded()

        switch fill {
        case .white, .fill:
            c.setFillColor(CGColor(colorSpace: VideoColor.space, components: [1, 1, 1, 1])!)
            c.fill(canvas)
        case .black:
            c.setFillColor(CGColor(colorSpace: VideoColor.space, components: [0, 0, 0, 1])!)
            c.fill(canvas)
        case .blur:
            c.setFillColor(CGColor(colorSpace: VideoColor.space, components: [0, 0, 0, 1])!)
            c.fill(canvas)
            let fillS = max(W / pw, H / ph), q: CGFloat = 0.25
            let sw = max(1, Int((pw * fillS * q).rounded())), sh = max(1, Int((ph * fillS * q).rounded()))
            if let blurCG = makeBlurredBackdrop(photo: photo, sw: sw, sh: sh, sigma: Double(W * q * 0.035)) {
                c.saveGState()
                c.interpolationQuality = .low
                c.draw(blurCG, in: CGRect(x: (W - pw * fillS) / 2, y: (H - ph * fillS) / 2, width: pw * fillS, height: ph * fillS))
                c.restoreGState()
            }
        }

        if b > 0 {
            let col = borderColor.rgb
            c.setFillColor(CGColor(colorSpace: VideoColor.space, components: [col.0, col.1, col.2, 1])!)
            c.fill(CGRect(x: x - b, y: y - b, width: w + 2 * b, height: h + 2 * b))
        }
        c.interpolationQuality = .high
        c.draw(photo, in: CGRect(x: x, y: y, width: w, height: h))

        if let mark {
            drawWatermark(mark, in: c, canvas: size, photo: CGRect(x: x, y: y, width: w, height: h),
                          outer: CGRect(x: x - b, y: y - b, width: w + 2 * b, height: h + 2 * b), fill: fill, spot: spot)
        }
        return c.makeImage()
    }

    /// Draws the watermark in `c` (y-up sRGB context), caching the inked + drop-shadow bitmap across slides.
    private static func drawWatermark(_ mark: CGImage, in c: CGContext, canvas: CGSize, photo r: CGRect, outer: CGRect,
                                      fill: VideoFit, spot: VideoMarkSpot) {
        let W = canvas.width, H = canvas.height, side = min(W, H)
        let srcW = CGFloat(mark.width), srcH = CGFloat(mark.height)
        guard srcW > 0, srcH > 0 else { return }
        let aspect = srcW / srcH
        let band = outer.minY
        let inBand = spot == .auto && band >= H * 0.07
        var mh = inBand ? min(band * 0.42, side * 0.07) : side * 0.085
        if mh * aspect > W * 0.4 { mh = W * 0.4 / aspect }
        let mw = mh * aspect
        let origin: CGPoint
        if inBand {
            origin = CGPoint(x: (W - mw) / 2, y: (band - mh) / 2)
        } else {
            let margin = side * 0.035
            switch spot {
            case .auto, .bottomRight: origin = CGPoint(x: r.maxX - margin - mw, y: r.minY + margin)
            case .bottomLeft: origin = CGPoint(x: r.minX + margin, y: r.minY + margin)
            case .bottom: origin = CGPoint(x: r.midX - mw / 2, y: r.minY + margin)
            case .topRight: origin = CGPoint(x: r.maxX - margin - mw, y: r.maxY - margin - mh)
            }
        }
        let darkInk = inBand && (fill == .white || fill == .fill)
        let iw = max(1, Int(mw.rounded())), ih = max(1, Int(mh.rounded()))
        guard let cached = VideoWatermarkCache.get(mark: mark, w: iw, h: ih, dark: darkInk, compute: {
            if darkInk {
                let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                guard let wc = CGContext(data: nil, width: iw, height: ih, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: VideoColor.space, bitmapInfo: bitmapInfo) else { return nil }
                let rect = CGRect(x: 0, y: 0, width: iw, height: ih)
                wc.interpolationQuality = .high
                wc.clip(to: rect, mask: mark)
                wc.setFillColor(CGColor(colorSpace: VideoColor.space, components: [0.11, 0.11, 0.12, 0.85])!)
                wc.fill(rect)
                guard let cg = wc.makeImage() else { return nil }
                return (cg, 0)
            }
            let sigma = mh * 0.08
            let pad = ceil(sigma * 3) + 1
            let m = CIImage(cgImage: mark)
            let placed = m.transformed(by: CGAffineTransform(scaleX: mw / m.extent.width, y: mh / m.extent.height)
                .concatenating(CGAffineTransform(translationX: pad - m.extent.minX * mw / m.extent.width,
                                                 y: pad - m.extent.minY * mh / m.extent.height)))
            let full = CGRect(x: 0, y: 0, width: mw + 2 * pad, height: mh + 2 * pad).integral
            func ink(_ col: CIColor) -> CIImage {
                CIImage(color: col).cropped(to: placed.extent).applyingFilter("CIBlendWithAlphaMask", parameters: [
                    kCIInputBackgroundImageKey: CIImage.empty(), kCIInputMaskImageKey: placed,
                ])
            }
            let shadow = ink(CIColor(red: 0, green: 0, blue: 0, alpha: 0.35)).applyingGaussianBlur(sigma: Double(sigma))
            let combined = ink(CIColor(red: 1, green: 1, blue: 1, alpha: 0.92)).composited(over: shadow).cropped(to: full)
            guard let cg = VideoColor.ci.createCGImage(combined, from: full, format: .BGRA8, colorSpace: VideoColor.space) else { return nil }
            return (cg, pad)
        }) else { return }
        c.interpolationQuality = .high
        c.draw(cached.image, in: CGRect(x: origin.x - cached.pad, y: origin.y - cached.pad,
                                        width: mw + 2 * cached.pad, height: mh + 2 * cached.pad))
    }

    /// A picture made in the draft's style, whatever its size, on the canvas: as tall as the canvas allows, on black.
    static func centered(_ img: CGImage, size: CGSize) -> CGImage? {
        let canvas = CGRect(origin: .zero, size: size)
        let c = CIImage(cgImage: img)
        let s = min(size.width / c.extent.width, size.height / c.extent.height)
        let w = c.extent.width * s, h = c.extent.height * s
        let placed = c.transformed(by: CGAffineTransform(scaleX: s, y: s).concatenating(
            CGAffineTransform(translationX: (size.width - w) / 2, y: (size.height - h) / 2)))
            .composited(over: CIImage(color: .black).cropped(to: canvas))
        return VideoColor.ci.createCGImage(placed.cropped(to: canvas), from: canvas, format: .BGRA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }
}

/// The picture at time t: the photo on screen, the crossfade into it (渐变), the fade to black at the end.
final class VideoRenderer: @unchecked Sendable {
    let timeline: VideoTimeline
    let look: VideoLook
    private var held: VideoFrames
    private let lock = NSLock()
    var frames: VideoFrames {
        get { lock.withLock { held } }
        set { lock.withLock { held = newValue } }
    }
    var size: CGSize { frames.size }

    static let fade = 0.3
    static let endFade = 0.5

    init(timeline: VideoTimeline, look: VideoLook, frames: VideoFrames) {
        self.timeline = timeline
        self.look = look
        self.held = frames
    }

    func isStill(at t: Double, clip k: Int) -> Bool {
        (look != .soft || k == 0 || t - timeline.clips[k].t0 >= Self.fade)
            && timeline.total - t >= Self.endFade
    }

    func image(at t: Double) -> CIImage {
        let frames = self.frames
        let canvas = frames.canvas
        let black = CIImage(color: .black).cropped(to: canvas)
        guard !timeline.clips.isEmpty else { return black }
        let k = timeline.clip(at: t)
        let c = timeline.clips[k]
        var img = frames.image(c.id)
        let into = t - c.t0
        if look == .soft, k > 0, into < Self.fade {
            let prev = frames.image(timeline.clips[k - 1].id)
            img = img.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(into / Self.fade))])
                .composited(over: prev)
        }
        img = img.composited(over: black)
        let left = timeline.total - t
        if left < Self.endFade {
            let k = CGFloat(max(0, left / Self.endFade))
            img = img.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: k, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: k, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: k, w: 0),
            ])
        }
        return img.cropped(to: canvas)
    }

    /// Draws the picture at `t` into `pb` (scaled when the buffer is another size), tagged BT.709.
    /// Still frames at native canvas resolution copy directly via CoreGraphics, skipping CoreImage graph compilation.
    func draw(at t: Double, into pb: CVPixelBuffer) {
        VideoColor.tag(pb)
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        let frames = self.frames
        if !timeline.clips.isEmpty {
            let k = timeline.clip(at: t)
            if isStill(at: t, clip: k),
               let cg = frames.cgImage(timeline.clips[k].id),
               cg.width == w, cg.height == h,
               CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_32BGRA,
               CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess {
                defer { CVPixelBufferUnlockBaseAddress(pb, []) }
                if let base = CVPixelBufferGetBaseAddress(pb) {
                    let bpr = CVPixelBufferGetBytesPerRow(pb)
                    memset(base, 0, bpr * h)
                    let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                    if let ctx = CGContext(data: base, width: w, height: h, bitsPerComponent: 8, bytesPerRow: bpr,
                                           space: VideoColor.space, bitmapInfo: bitmapInfo) {
                        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
                        return
                    }
                }
            }
        }
        let wf = CGFloat(w), hf = CGFloat(h)
        var img = image(at: t)
        if wf != size.width || hf != size.height {
            img = img.transformed(by: CGAffineTransform(scaleX: wf / size.width, y: hf / size.height))
        }
        VideoColor.ci.render(img, to: pb, bounds: CGRect(x: 0, y: 0, width: wf, height: hf), colorSpace: VideoColor.space)
    }
}

// MARK: - live preview: AVPlayer + a compositor calling the renderer

final class VideoInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]? = nil
    let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid
    let renderer: VideoRenderer

    init(timeRange: CMTimeRange, renderer: VideoRenderer) {
        self.timeRange = timeRange
        self.renderer = renderer
    }
}

final class VideoCompositor: NSObject, AVVideoCompositing {
    private let queue = DispatchQueue(label: "pubflow.video.compositor", qos: .userInteractive)

    var sourcePixelBufferAttributes: [String: any Sendable]? {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
    }

    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
         kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()]
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        queue.async {
            guard let ins = request.videoCompositionInstruction as? VideoInstruction, let pb = request.renderContext.newPixelBuffer() else {
                request.finish(with: NSError(domain: "pubflow.video", code: 1))
                return
            }
            autoreleasepool { ins.renderer.draw(at: request.compositionTime.seconds, into: pb) }
            request.finish(withComposedVideoFrame: pb)
        }
    }

    func cancelAllPendingVideoCompositionRequests() {}
}

enum VideoComposition {
    /// How long the blank clock runs: past the longest video.
    static let blankLength = 61

    /// A tiny black video at 30 frames a second, `blankLength` seconds: the clock the compositor draws on. A frame for
    /// every moment, so a seek while paused lands on a frame of its own and is drawn (one frame stretched over the whole
    /// length was the same frame everywhere: the picture stayed put while the playhead moved).
    static func blank() async throws -> AVURLAsset {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pubflow-blank-v2.mp4")
        if FileManager.default.fileExists(atPath: url.path) { return AVURLAsset(url: url) }
        let tmp = url.deletingLastPathComponent().appendingPathComponent("pubflow-blank-\(UUID().uuidString.prefix(6)).mp4")
        let w = try AVAssetWriter(outputURL: tmp, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
        ])
        let ad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64,
        ])
        w.add(input)
        w.startWriting()
        w.startSession(atSourceTime: .zero)
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &pb)
        let frames = blankLength * 30
        if let pb {
            CVPixelBufferLockBaseAddress(pb, [])
            memset(CVPixelBufferGetBaseAddress(pb), 0, CVPixelBufferGetDataSize(pb))
            CVPixelBufferUnlockBaseAddress(pb, [])
            for f in 0..<frames {
                while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
                ad.append(pb, withPresentationTime: CMTime(value: CMTimeValue(f), timescale: 30))
            }
        }
        input.markAsFinished()
        w.endSession(atSourceTime: CMTime(value: CMTimeValue(frames), timescale: 30))
        await w.finishWriting()
        guard w.status == .completed else { throw VideoError.writer(w.error?.localizedDescription ?? "?") }
        try? FileManager.default.moveItem(at: tmp, to: url)
        return AVURLAsset(url: url)
    }

    /// The fades: in over 0.25 s when the song starts mid-way, out over the last 1.5 s (a third of a short video).
    static func ramps(total: Double, songStart: Double, volume: Double, fadeOut: Bool) -> [(from: Double, to: Double, at: Double, length: Double)] {
        var out: [(Double, Double, Double, Double)] = []
        if songStart > 0.05 { out.append((0, volume, 0, 0.25)) }
        if fadeOut {
            let fo = min(1.5, total / 3)
            out.append((volume, 0, total - fo, fo))
        }
        return out
    }

    /// The player item of the live preview: the blank clock, the song from `songStart`, the renderer drawing every frame.
    static func playerItem(renderer: VideoRenderer, song: URL?, songStart: Double, volume: Double, fadeOut: Bool) async throws -> AVPlayerItem {
        let comp = AVMutableComposition()
        let total = max(renderer.timeline.total, 0.1)
        let T = CMTime(seconds: total, preferredTimescale: 600)
        let blank = try await blank()
        let src = try await blank.loadTracks(withMediaType: .video)[0]
        let bd = try await blank.load(.duration)
        let v = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)!
        if CMTimeCompare(T, bd) <= 0 {
            try v.insertTimeRange(CMTimeRange(start: .zero, duration: T), of: src, at: .zero)
        } else {
            try v.insertTimeRange(CMTimeRange(start: .zero, duration: bd), of: src, at: .zero)
            v.scaleTimeRange(CMTimeRange(start: .zero, duration: bd), toDuration: T)
        }
        var mix: AVAudioMix?
        var songAsset: AVURLAsset?
        var songTrack: AVAssetTrack?
        var songLen = total
        // Nothing to the speakers in a simulator demo or test run (`SimQuiet`): no sound track at all.
        if let song, !SimQuiet.on {
            #if DEBUG
            if AudioMeter.old {
                songTrack = try? await AVURLAsset(url: song).loadTracks(withMediaType: .audio).first
                songLen = (try? await AVURLAsset(url: song).load(.duration).seconds) ?? total
            }
            #endif
            if songTrack == nil {
                let a = AVURLAsset(url: song)
                songAsset = a
                songTrack = try await a.loadTracks(withMediaType: .audio).first
                songLen = (try? await a.load(.duration).seconds) ?? total
            }
        }
        if let st = songTrack {
            let at = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
            let len = max(0.1, min(total, songLen - songStart))
            do {
                try at.insertTimeRange(CMTimeRange(start: CMTime(seconds: songStart, preferredTimescale: 600),
                                                   duration: CMTime(seconds: len, preferredTimescale: 600)), of: st, at: .zero)
            } catch {
                #if DEBUG
                AudioMeter.log("song not put in: \(error.localizedDescription)")
                #endif
            }
            #if DEBUG
            AudioMeter.log(String(format: "song put in: %.2f s from %.2f s, track segments %d", len, songStart, at.segments.count))
            #endif
            let p = AVMutableAudioMixInputParameters(track: at)
            p.setVolume(Float(volume), at: .zero)
            for r in ramps(total: total, songStart: songStart, volume: volume, fadeOut: fadeOut) {
                p.setVolumeRamp(fromStartVolume: Float(r.from), toEndVolume: Float(r.to),
                                timeRange: CMTimeRange(start: CMTime(seconds: r.at, preferredTimescale: 600), duration: CMTime(seconds: r.length, preferredTimescale: 600)))
            }
            #if DEBUG
            p.audioTapProcessor = AudioMeter.tap()
            #endif
            let m = AVMutableAudioMix()
            m.inputParameters = [p]
            mix = m
        }
        _ = songAsset
        let item = AVPlayerItem(asset: comp)
        item.videoComposition = videoComposition(renderer)
        item.audioMix = mix
        return item
    }

    static func videoComposition(_ renderer: VideoRenderer) -> AVVideoComposition {
        let vc = AVMutableVideoComposition()
        vc.customVideoCompositorClass = VideoCompositor.self
        vc.frameDuration = CMTime(value: 1, timescale: 30)
        vc.renderSize = renderer.size
        vc.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        vc.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        vc.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2
        vc.instructions = [VideoInstruction(timeRange: CMTimeRange(start: .zero, duration: CMTime(seconds: max(renderer.timeline.total, 0.1), preferredTimescale: 600)),
                                            renderer: renderer)]
        return vc
    }
}

// MARK: - export

struct VideoProgress: Equatable {
    enum Stage: Equatable { case preparing, encoding, finishing }
    var stage: Stage
    var fraction: Double
    var remaining: Double? = nil

    // The first-edition editor and publish sheet still consume a numeric progress value.
    static func * (lhs: Self, rhs: Double) -> Double { lhs.fraction * rhs }
}

func ?? (value: VideoProgress?, fallback: @autoclosure () -> Double) -> Double {
    value?.fraction ?? fallback()
}

/// Event-driven wakeup bridge for `AVAssetWriterInput.requestMediaDataWhenReady(on:)`, avoiding polling timer slack.
final class WriterReadySignal: @unchecked Sendable {
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Void, Never>?
    private var signalled = false
    private let timerQueue = DispatchQueue(label: "pubflow.video.ready.timer", qos: .userInitiated)
    private var timer: DispatchSourceTimer?

    func startHeartbeat() {
        let t = DispatchSource.makeTimerSource(queue: timerQueue)
        t.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.wake() }
        lock.withLock { timer = t }
        t.resume()
    }

    func stop() {
        let (t, c): (DispatchSourceTimer?, CheckedContinuation<Void, Never>?) = lock.withLock {
            let oldT = timer; timer = nil
            let oldC = waiter; waiter = nil
            return (oldT, oldC)
        }
        t?.cancel()
        c?.resume()
    }

    func wake() {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
            if let c = waiter {
                waiter = nil
                return c
            }
            signalled = true
            return nil
        }
        cont?.resume()
    }

    func wait(ready: () -> Bool) async {
        if ready() || Task.isCancelled { return }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let immediate: Bool = lock.withLock {
                    if signalled || ready() || Task.isCancelled {
                        signalled = false
                        return true
                    }
                    waiter = cont
                    return false
                }
                if immediate { cont.resume() }
            }
        } onCancel: {
            self.wake()
        }
    }
}

enum VideoExport {
    static let fps: Int32 = 30

    #if DEBUG
    /// `-pfEncoderStopsAway`: in the simulator the encoder takes nothing while the app is in the background, as on an
    /// iPhone (the simulator's goes on), so cutting with the phone locked can be tried here.
    static let encoderStopsAway = ProcessInfo.processInfo.arguments.contains("-pfEncoderStopsAway")
    #endif

    private static func takes(_ input: AVAssetWriterInput) -> Bool {
        #if DEBUG
        if encoderStopsAway && AppPresence.shared.away { return false }
        #endif
        return input.isReadyForMoreMediaData
    }

    /// Photos and shared beat analysis can wait on framework callbacks. Stop waiting as soon as
    /// this export is cancelled, even when the underlying callback has yet to return.
    static func interruptible<T>(_ operation: @escaping () async throws -> T) async throws -> T {
        if Task.isCancelled { throw VideoError.cancelled }
        let (stream, continuation) = AsyncStream<Result<T, Error>>.makeStream()
        let task = Task {
            do { continuation.yield(.success(try await operation())) }
            catch { continuation.yield(.failure(error)) }
            continuation.finish()
        }
        defer { task.cancel() }
        var iterator = stream.makeAsyncIterator()
        guard let result = await iterator.next(), !Task.isCancelled else { throw VideoError.cancelled }
        return try result.get()
    }

    static func run(renderer: VideoRenderer, song: URL?, songStart: Double, volume: Double, fadeOut: Bool,
                    bitRate: Int = VideoResolution.p1080.bitRate, progress: @escaping (VideoProgress) -> Void) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pubflow-\(UUID().uuidString).mp4")
        return try await write(renderer: renderer, song: song, songStart: songStart, volume: volume, fadeOut: fadeOut,
                               bitRate: bitRate, url: url, reuseStillFrames: true, progress: progress)
    }

    static func write(renderer: VideoRenderer, song: URL?, songStart: Double, volume: Double, fadeOut: Bool,
                      bitRate: Int, url: URL, reuseStillFrames: Bool, progress: @escaping (VideoProgress) -> Void) async throws -> URL {
        if Task.isCancelled { throw VideoError.cancelled }
        progress(VideoProgress(stage: .preparing, fraction: 0))
        let timeline = renderer.timeline
        guard !timeline.clips.isEmpty else { throw VideoError.noPhotos }
        let clips = timeline.clips
        let frames = renderer.frames
        let lookahead = max(1, min(6, frames.keep - 2))
        // Start preparing the opening slides in parallel while the writer initializes and audio is decoded.
        var prefetchTasks: [Task<Void, Never>] = [
            Task {
                let initial = Array(clips.prefix(min(clips.count, lookahead + 1)).map(\.id))
                await frames.prefetch(initial, pinning: Set(initial), skipInFlight: true)
            }
        ]
        defer { for t in prefetchTasks { t.cancel() } }
        let W = Int(renderer.size.width) & ~1, H = Int(renderer.size.height) & ~1
        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: url, fileType: .mp4) } catch { throw VideoError.writer(error.localizedDescription) }
        var completed = false
        defer {
            if !completed {
                if writer.status == .writing { writer.cancelWriting() }
                try? FileManager.default.removeItem(at: url)
            }
        }
        writer.shouldOptimizeForNetworkUse = true
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: W, AVVideoHeightKey: H,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitRate, AVVideoExpectedSourceFrameRateKey: Int(fps),
                AVVideoMaxKeyFrameIntervalKey: Int(fps) * 2, AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ])
        vIn.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: W, kCVPixelBufferHeightKey as String: H,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        guard writer.canAdd(vIn) else { throw VideoError.writer("不能写视频轨") }
        writer.add(vIn)
        var audio: [CMSampleBuffer] = []
        var aIn: AVAssetWriterInput?
        if let song {
            audio = try await interruptible {
                try await readAudio(song, start: songStart, length: timeline.total, volume: volume, fadeOut: fadeOut)
            }
            if audio.isEmpty { throw VideoError.writer("所选音乐这一段读不出声音，请换一段或换一首歌") }
            if !audio.isEmpty {
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 256_000,
                ])
                input.expectsMediaDataInRealTime = false
                guard writer.canAdd(input) else { throw VideoError.writer("不能写音频轨") }
                writer.add(input)
                aIn = input
            }
        }
        guard writer.startWriting() else { throw VideoError.writer(writer.error?.localizedDescription ?? "?") }
        writer.startSession(atSourceTime: .zero)
        let videoSignal = WriterReadySignal()
        videoSignal.startHeartbeat()
        defer { videoSignal.stop() }
        vIn.requestMediaDataWhenReady(on: DispatchQueue(label: "pubflow.video.export.ready", qos: .userInitiated)) {
            videoSignal.wake()
        }
        let leavesAtStart = AppPresence.shared.leaves

        var ai = 0
        func soundDone() {
            if ai >= audio.count, let input = aIn {
                input.markAsFinished()
                aIn = nil
            }
        }
        func feedSound(until limit: Double) throws {
            guard let input = aIn else { return }
            while ai < audio.count, takes(input),
                  CMSampleBufferGetPresentationTimeStamp(audio[ai]).seconds <= limit {
                if !input.append(audio[ai]) { throw VideoError.writer(writer.error?.localizedDescription ?? "音频写入失败") }
                ai += 1
            }
            soundDone()
        }
        // Waits until `input` takes more, giving the other input what it can meanwhile. Never for good: one that takes
        // nothing for 20 s is stuck and says where; in the background (the phone locked) the encoder stops, and that is
        // said at once (`VideoError.away`), to be cut again once the app is back.
        func waitReady(_ input: AVAssetWriterInput, at t: Double) async throws {
            if Task.isCancelled { throw VideoError.cancelled }
            #if DEBUG
            // As on an iPhone, where the encoder of a cut that went to the background is done for.
            if encoderStopsAway && AppPresence.shared.leaves != leavesAtStart { throw VideoError.away }
            #endif
            let since = Date()
            var spins = 0
            while !takes(input) {
                if input === vIn { try feedSound(until: .infinity) }
                if writer.status == .failed {
                    if AppPresence.shared.leaves != leavesAtStart { throw VideoError.away }
                    throw VideoError.writer(writer.error?.localizedDescription ?? "?")
                }
                if Task.isCancelled { throw VideoError.cancelled }
                let waited = Date().timeIntervalSince(since)
                if AppPresence.shared.away && waited > 2 { throw VideoError.away }
                if waited > 20 {
                    if AppPresence.shared.leaves != leavesAtStart { throw VideoError.away }
                    throw VideoError.writer(String(format: "写入停在第 %.1f 秒（%@）", t, input === vIn ? "画面" : "声音"))
                }
                if input === vIn {
                    await videoSignal.wait { takes(vIn) || writer.status == .failed }
                } else {
                    spins += 1
                    if spins <= 4 {
                        await Task.yield()
                    } else if spins <= 12 {
                        try? await Task.sleep(nanoseconds: 250_000)
                    } else if waited < 0.05 {
                        try? await Task.sleep(nanoseconds: 1_000_000)
                    } else {
                        try? await Task.sleep(nanoseconds: 2_000_000)
                    }
                }
            }
        }
        let n = Int((timeline.total * Double(fps)).rounded())
        var loadedClip: Int?
        var previousStill: (clip: Int, buffer: CVPixelBuffer)?
        let began = ProcessInfo.processInfo.systemUptime
        let renderQueue = DispatchQueue(label: "pubflow.video.export.render", qos: .userInitiated)
        guard let pool = adaptor.pixelBufferPool else { throw VideoError.writer("没有像素缓冲") }
        func renderAsync(at t: Double) -> Task<CVPixelBuffer, Error> {
            Task {
                try await withCheckedThrowingContinuation { cont in
                    renderQueue.async {
                        var buffer: CVPixelBuffer?
                        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
                        guard let buffer else {
                            cont.resume(throwing: VideoError.writer("没有像素缓冲"))
                            return
                        }
                        autoreleasepool { renderer.draw(at: t, into: buffer) }
                        cont.resume(returning: buffer)
                    }
                }
            }
        }
        var pendingRender: (frame: Int, t: Double, task: Task<CVPixelBuffer, Error>)?
        defer { pendingRender?.task.cancel() }
        func appendFrame(_ pb: CVPixelBuffer, frame f: Int, at t: Double) async throws {
            try feedSound(until: t + 1)
            try await waitReady(vIn, at: t)
            if Task.isCancelled { throw VideoError.cancelled }
            if !adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(f), timescale: fps)) {
                throw VideoError.writer(writer.error?.localizedDescription ?? "视频写入失败")
            }
            if f % 10 == 0 || f + 1 == n {
                let encoded = Double(f + 1) / Double(n)
                let elapsed = ProcessInfo.processInfo.systemUptime - began
                progress(VideoProgress(stage: .encoding, fraction: 0.05 + encoded * 0.92,
                                       remaining: encoded >= 0.05 ? elapsed * (1 - encoded) / encoded : nil))
            }
        }
        func flushPending() async throws {
            guard let prev = pendingRender else { return }
            pendingRender = nil
            let pb = try await prev.task.value
            try await appendFrame(pb, frame: prev.frame, at: prev.t)
        }
        for f in 0..<n {
            if Task.isCancelled { throw VideoError.cancelled }
            let t = Double(f) / Double(fps)
            let k = timeline.clip(at: t)
            if loadedClip != k {
                let pinRange = max(0, k - 1)...min(clips.count - 1, k + lookahead)
                let pinned = Set(clips[pinRange].map(\.id))
                let immediate = (k > 0 && renderer.look == .soft) ? [clips[k - 1].id, clips[k].id] : [clips[k].id]
                if immediate.contains(where: { !frames.has($0) }) {
                    try await flushPending()
                    try await interruptible { await frames.prefetch(immediate, pinning: pinned) }
                }
                guard frames.has(clips[k].id) else { throw VideoError.photo(k) }
                loadedClip = k
                if k + 1 < clips.count {
                    let upcoming = Array(clips[(k + 1)...min(clips.count - 1, k + lookahead)].map(\.id))
                    if upcoming.contains(where: { !frames.has($0) }) {
                        prefetchTasks.append(Task { await frames.prefetch(upcoming, pinning: pinned, skipInFlight: true) })
                    }
                }
            }
            let still = reuseStillFrames && renderer.isStill(at: t, clip: k)
            if still {
                let pb: CVPixelBuffer
                if let previousStill, previousStill.clip == k {
                    pb = previousStill.buffer
                } else {
                    let nextTask = renderAsync(at: t)
                    try await flushPending()
                    pb = try await nextTask.value
                    previousStill = (k, pb)
                }
                try await appendFrame(pb, frame: f, at: t)
            } else {
                previousStill = nil
                let nextTask = renderAsync(at: t)
                try await flushPending()
                pendingRender = (f, t, nextTask)
            }
        }
        try await flushPending()
        // The picture is all in: the writer no longer holds the sound back for it.
        vIn.markAsFinished()
        while let input = aIn, ai < audio.count {
            try await waitReady(input, at: timeline.total)
            try feedSound(until: .infinity)
        }
        aIn?.markAsFinished()
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(n), timescale: fps))
        progress(VideoProgress(stage: .finishing, fraction: 0.98))
        if Task.isCancelled { throw VideoError.cancelled }
        let finished = AsyncStream<Void> { continuation in
            writer.finishWriting { continuation.finish() }
        }
        for await _ in finished {}
        if Task.isCancelled { throw VideoError.cancelled }
        guard writer.status == .completed else {
            throw VideoError.writer(writer.error?.localizedDescription ?? "没写完")
        }
        completed = true
        progress(VideoProgress(stage: .finishing, fraction: 1))
        return url
    }

    static func readAudio(_ url: URL, start: Double, length: Double, volume: Double, fadeOut: Bool) async throws -> [CMSampleBuffer] {
        let asset = AVURLAsset(url: url)
        guard let first = try await asset.loadTracks(withMediaType: .audio).first else { throw BeatError.noAudio }
        let tracks = [first]
        let reader = try AVAssetReader(asset: asset)
        let t0 = CMTime(seconds: start, preferredTimescale: 44100)
        reader.timeRange = CMTimeRange(start: t0, duration: CMTime(seconds: length, preferredTimescale: 44100))
        let out = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
        ])
        let mix = AVMutableAudioMix()
        mix.inputParameters = tracks.map { tr in
            let p = AVMutableAudioMixInputParameters(track: tr)
            p.setVolume(Float(volume), at: t0)
            for r in VideoComposition.ramps(total: length, songStart: start, volume: volume, fadeOut: fadeOut) {
                p.setVolumeRamp(fromStartVolume: Float(r.from), toEndVolume: Float(r.to),
                                timeRange: CMTimeRange(start: CMTime(seconds: start + r.at, preferredTimescale: 44100),
                                                       duration: CMTime(seconds: r.length, preferredTimescale: 44100)))
            }
            return p
        }
        out.audioMix = mix
        reader.add(out)
        guard reader.startReading() else { throw BeatError.unreadable(reader.error?.localizedDescription ?? "?") }
        var list: [CMSampleBuffer] = []
        while let sb = out.copyNextSampleBuffer() {
            if Task.isCancelled {
                reader.cancelReading()
                throw VideoError.cancelled
            }
            var count: CMItemCount = 0
            CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
            var timing = [CMSampleTimingInfo](repeating: CMSampleTimingInfo(), count: max(1, count))
            CMSampleBufferGetSampleTimingInfoArray(sb, entryCount: count, arrayToFill: &timing, entriesNeededOut: &count)
            for i in 0..<Int(count) {
                timing[i].presentationTimeStamp = CMTimeSubtract(timing[i].presentationTimeStamp, t0)
                if timing[i].decodeTimeStamp.isValid { timing[i].decodeTimeStamp = CMTimeSubtract(timing[i].decodeTimeStamp, t0) }
            }
            var copy: CMSampleBuffer?
            CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: sb, sampleTimingEntryCount: count,
                                                  sampleTimingArray: &timing, sampleBufferOut: &copy)
            if let copy { list.append(copy) }
        }
        if reader.status == .failed { throw BeatError.unreadable(reader.error?.localizedDescription ?? "?") }
        return list
    }
}
