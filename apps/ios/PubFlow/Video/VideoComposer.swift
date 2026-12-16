import AVFoundation
import CoreImage
import Photos
import UIKit

/// When each photo is on screen, and which part of the song plays.
struct VideoPlan: Equatable {
    struct Clip: Equatable {
        var index: Int
        var t0: Double
        var t1: Double
    }

    var clips: [Clip]
    var total: Double
    /// Where the song starts playing, seconds into the file.
    var audioStart: Double
    var bpm: Double
    var beatsPerPhoto: Int

    static let maxTotal = 60.0
    static let silentPerPhoto = 2.5
    static let fade = 0.3

    /// Cuts land on beats: 2 or 4 beats per photo, whichever is closer to about 2.2 s (1.5–3 s for 40–160 BPM).
    /// Photos that would run past 60 s, or past the end of the song, are left out.
    static func make(count: Int, beat: BeatInfo?, maxTotal: Double = maxTotal) -> VideoPlan {
        guard count > 0 else { return VideoPlan(clips: [], total: 0, audioStart: 0, bpm: 0, beatsPerPhoto: 0) }
        guard let b = beat, b.hasBeat else {
            let per = silentPerPhoto
            let n = min(count, max(1, Int(maxTotal / per)))
            let clips = (0..<n).map { Clip(index: $0, t0: Double($0) * per, t1: Double($0 + 1) * per) }
            // A song without a clear beat still plays, from its loudest stretch.
            let start = beat?.loudestStart(length: Double(n) * per) ?? 0
            return VideoPlan(clips: clips, total: Double(n) * per, audioStart: start, bpm: 0, beatsPerPhoto: 0)
        }
        let spb = 60 / b.bpm
        let bpp = [2, 4].min { abs(Double($0) * spb - 2.2) < abs(Double($1) * spb - 2.2) }!
        let per = Double(bpp) * spb
        let room = min(maxTotal, b.duration)
        let n = min(count, max(1, Int((room + 0.05) / per)))
        let start = b.loudestStart(length: Double(n) * per)
        var rel = b.beats.filter { $0 >= start - 0.02 }.map { max(0, $0 - start) }
        if rel.isEmpty || rel[0] > 0.08 { rel.insert(0, at: 0) }
        rel[0] = 0
        var clips: [Clip] = []
        var t = 0.0
        for i in 0..<n {
            let a = i * bpp, z = (i + 1) * bpp
            var d = (a < rel.count && z < rel.count) ? rel[z] - rel[a] : per
            if d < per * 0.5 || d > per * 1.5 { d = per }
            if t + d > maxTotal + 0.001 || t + d > b.duration - start + 0.05 { break }
            clips.append(Clip(index: i, t0: t, t1: t + d))
            t += d
        }
        if clips.isEmpty { clips = [Clip(index: 0, t0: 0, t1: min(per, b.duration))]; t = clips[0].t1 }
        return VideoPlan(clips: clips, total: t, audioStart: start, bpm: b.bpm, beatsPerPhoto: bpp)
    }
}

enum VideoError: LocalizedError {
    case noPhotos
    case photo(Int)
    case writer(String)
    case cancelled
    case tooBig(Int)
    /// The song set for the video is not on the phone any more.
    case songMissing(String)
    case away

    var errorDescription: String? {
        switch self {
        case let .songMissing(title): return "未在手机上找到音乐「\(title)」：请在「编辑视频」中重新选择，或选择「不使用音乐」"
        case .noPhotos: return "发布稿中没有照片"
        case let .photo(i): return "第 \(i + 1) 张无法读取，可能尚未从 iCloud 下载"
        case let .writer(why): return "视频合成失败：\(why)"
        case .cancelled: return "已取消"
        case .away: return "合成视频时 OneFlow 进入了后台，回到 App 后重新合成"
        case let .tooBig(bytes): return "降至 720p 后文件仍有 \(bytes / 1_048_576) MB，超出单次上传上限（95 MB）；请减少照片或缩短曲段后重试"
        }
    }
}

/// Makes a 9:16 music video from a collection: each photo in the collection's look, cut to the beat,
/// a gentle Ken Burns move and short crossfades; H.264 30 fps with the song as AAC, faded in and out.
enum VideoComposer {
    struct Slide {
        var geo: Geo
        /// The project photo, for its adjustments, grain seed, date and place. Nil in tests that feed raw images.
        var item: PItem? = nil
        var load: () async -> SourcePhoto?
    }

    static let fps: Int32 = 30

    /// The collection's photos, read from Photos in collection order.
    static func make(items: [PItem], collection: PCollection, music: URL?, size: CGSize = CGSize(width: 1080, height: 1920),
                     signature: SignatureSettings = SignatureSettings(), photoStyles: [String: FrameStyle] = [:],
                     progress: @escaping (Double) -> Void) async throws -> URL {
        let slides = items.map { it in
            Slide(geo: it.geo, item: it) {
                await PhotoSource.load(id: it.id, maxPixel: Int(max(size.width, size.height) * 1.1))
            }
        }
        return try await make(slides: slides, collection: collection, music: music, size: size, signature: signature, photoStyles: photoStyles, progress: progress)
    }

    static func make(slides: [Slide], collection: PCollection, music: URL?, size: CGSize = CGSize(width: 1080, height: 1920),
                     signature: SignatureSettings = SignatureSettings(), photoStyles: [String: FrameStyle] = [:],
                     progress: @escaping (Double) -> Void) async throws -> URL {
        guard !slides.isEmpty else { throw VideoError.noPhotos }
        progress(0)
        var beat: BeatInfo?
        if let music { beat = try await BeatDetector.analyze(url: music) }
        let plan = VideoPlan.make(count: slides.count, beat: beat)
        progress(0.03)

        let W = Int(size.width.rounded()) & ~1, H = Int(size.height.rounded()) & ~1
        let canvas = CGRect(x: 0, y: 0, width: W, height: H)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pubflow-\(UUID().uuidString.prefix(8)).mp4")
        try? FileManager.default.removeItem(at: url)

        let ci = VideoColor.ci
        let sRGB = VideoColor.space
        let black = CIImage(color: .black).cropped(to: canvas)
        var frames: [Int: CIImage] = [:]
        var frameTasks: [Int: Task<CIImage, Error>] = [:]
        defer { for t in frameTasks.values { t.cancel() } }

        // Each photo: its edits first, then the collection's style on a 9:16 canvas. Styles that fill a fixed
        // canvas edge to edge (无边框, 签名水印, 复古日期) would crop most of a photo in a tall frame, so those
        // keep the photo's own shape and sit whole on black, as before.
        func startFrame(_ k: Int) {
            guard k >= 0, k < plan.clips.count, frames[k] == nil, frameTasks[k] == nil else { return }
            let index = plan.clips[k].index
            let slide = slides[index]
            let style = slide.item.map { photoStyles[$0.id] ?? collection.frameStyle(for: $0.id) } ?? collection.frameStyle
            let fills = style.template.fillsCanvas
            let target = fills ? CanvasSpec.original(long: CGFloat(H)) : CanvasSpec.fixed(.r9x16, width: CGFloat(W))
            let geo = slide.geo, adjust = slide.item?.adjust, seed = slide.item?.seed ?? 0
            frameTasks[k] = Task.detached(priority: .userInitiated) {
                guard let src = await slide.load() else { throw VideoError.photo(index) }
                // Place names were looked up for the previews; otherwise what the file itself says.
                var info = PhotoInfo(facts: src.facts).merged(with: slide.item)
                if let id = slide.item?.id, let known = await MainActor.run(body: { PhotoInfoCache.shared.cached(id) }) { info = known }
                info.frame = index + 1
                let img = FrameRenderer.render(photo: Output.prepared(src, geo: geo, adjust: adjust, seed: seed), style: style, info: info,
                                               canvas: target, signature: signature)
                guard let cg = img.cgImage else { throw VideoError.photo(index) }
                var c = CIImage(cgImage: cg)
                if fills {
                    // Whole photo, centered on black.
                    let s = min(CGFloat(W) / CGFloat(cg.width), CGFloat(H) / CGFloat(cg.height))
                    let w = CGFloat(cg.width) * s, h = CGFloat(cg.height) * s
                    c = c.transformed(by: CGAffineTransform(scaleX: s, y: s).concatenating(
                        CGAffineTransform(translationX: (CGFloat(W) - w) / 2, y: (CGFloat(H) - h) / 2)))
                    c = c.composited(over: black)
                } else if cg.width != W || cg.height != H {
                    // The renderer can land a pixel off the canvas size: stretch the last pixel away.
                    c = c.transformed(by: CGAffineTransform(scaleX: CGFloat(W) / CGFloat(cg.width), y: CGFloat(H) / CGFloat(cg.height)))
                }
                return c
            }
        }

        // Kick off parallel rendering of the opening slides while AVAssetWriter and audio decode start up.
        for i in 0..<min(plan.clips.count, 3) { startFrame(i) }

        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: url, fileType: .mp4) } catch { throw VideoError.writer(error.localizedDescription) }
        writer.shouldOptimizeForNetworkUse = true
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: W,
            AVVideoHeightKey: H,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 6_000_000,
                AVVideoExpectedSourceFrameRateKey: Int(fps),
                AVVideoMaxKeyFrameIntervalKey: Int(fps) * 2,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ])
        vIn.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: W,
            kCVPixelBufferHeightKey as String: H,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        guard writer.canAdd(vIn) else { throw VideoError.writer("不能写视频轨") }
        writer.add(vIn)

        var audio: [CMSampleBuffer] = []
        var aIn: AVAssetWriterInput?
        if let music, plan.total > 0 {
            audio = try await readAudio(music, start: plan.audioStart, length: plan.total)
            if !audio.isEmpty {
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 44100,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 192_000,
                ])
                input.expectsMediaDataInRealTime = false
                if writer.canAdd(input) { writer.add(input); aIn = input }
            }
        }

        guard writer.startWriting() else { throw VideoError.writer(writer.error?.localizedDescription ?? "?") }
        writer.startSession(atSourceTime: .zero)
        let videoSignal = WriterReadySignal()
        videoSignal.startHeartbeat()
        defer { videoSignal.stop() }
        vIn.requestMediaDataWhenReady(on: DispatchQueue(label: "pubflow.video.composer.ready", qos: .userInitiated)) {
            videoSignal.wake()
        }

        func frame(_ k: Int) async throws -> CIImage {
            if let hit = frames[k] { return hit }
            startFrame(k)
            guard let task = frameTasks[k] else { throw VideoError.photo(plan.clips[k].index) }
            let img = try await task.value
            frameTasks[k] = nil
            frames[k] = img
            return img
        }

        /// Clip `k` at time `t`: a slow zoom (in on even clips, out on odd ones) with a slight drift.
        func moved(_ img: CIImage, _ k: Int, _ t: Double) -> CIImage {
            let c = plan.clips[k]
            let u = max(0, min(1, (t - c.t0) / max(0.1, c.t1 + VideoPlan.fade - c.t0)))
            let e = u * u * (3 - 2 * u) * 0.6 + u * 0.4
            let z = k % 2 == 0 ? 1 + 0.06 * e : 1.06 - 0.06 * e
            // Drift stays inside the zoom's spare margin, so no edge ever shows.
            let dx = (k % 4 < 2 ? 1.0 : -1.0) * (z - 1) * 0.4 * Double(W)
            let cx = CGFloat(W) / 2, cy = CGFloat(H) / 2
            let tr = CGAffineTransform(translationX: cx + CGFloat(dx), y: cy).scaledBy(x: CGFloat(z), y: CGFloat(z)).translatedBy(x: -cx, y: -cy)
            return img.transformed(by: tr).cropped(to: canvas)
        }

        func withAlpha(_ img: CIImage, _ a: Double) -> CIImage {
            img.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: CGFloat(a))])
        }

        func dimmed(_ img: CIImage, _ k: Double) -> CIImage {
            img.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: CGFloat(k), y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: CGFloat(k), z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(k), w: 0),
            ])
        }

        func waitReady(_ input: AVAssetWriterInput) async throws {
            while !input.isReadyForMoreMediaData {
                if writer.status == .failed { throw VideoError.writer(writer.error?.localizedDescription ?? "?") }
                if Task.isCancelled { throw VideoError.cancelled }
                await videoSignal.wait { input.isReadyForMoreMediaData || writer.status == .failed }
            }
        }

        // The song goes in on its own queue, whenever the writer takes more of it, and the pictures go in as they are
        // drawn: neither waits for the other. (Feeding one from the other's loop stood still on the Mac, where the writer
        // wants the two kept close and each waited for the other to move.)
        let feed = AudioFeed(buffers: audio)
        if let aIn {
            aIn.requestMediaDataWhenReady(on: DispatchQueue(label: "pubflow.video.audio")) {
                feed.run(aIn)
            }
        }

        let total = Int((plan.total * Double(fps)).rounded())
        var k = 0
        let endFade = 0.5
        let renderQueue = DispatchQueue(label: "pubflow.video.composer.render", qos: .userInitiated)
        guard let pool = adaptor.pixelBufferPool else { throw VideoError.writer(writer.error?.localizedDescription ?? "没有像素缓冲") }
        func renderAsync(_ img: CIImage) -> Task<CVPixelBuffer, Error> {
            Task {
                try await withCheckedThrowingContinuation { cont in
                    renderQueue.async {
                        var pb: CVPixelBuffer?
                        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
                        guard let pb else {
                            cont.resume(throwing: VideoError.writer("没有像素缓冲"))
                            return
                        }
                        VideoColor.tag(pb)
                        autoreleasepool { ci.render(img, to: pb, bounds: canvas, colorSpace: sRGB) }
                        cont.resume(returning: pb)
                    }
                }
            }
        }
        var pendingRender: (frame: Int, task: Task<CVPixelBuffer, Error>)?
        defer { pendingRender?.task.cancel() }
        do {
            for f in 0..<total {
                if Task.isCancelled { throw VideoError.cancelled }
                let t = Double(f) / Double(fps)
                while k < plan.clips.count - 1 && t >= plan.clips[k].t1 { k += 1 }
                for old in frames.keys where old < k - 2 { frames[old] = nil }
                // Non-blocking parallel lookahead prefetch for the next 3 slides while encoding clip `k`.
                for ahead in (k + 1)..<min(plan.clips.count, k + 4) { startFrame(ahead) }
                var img = moved(try await frame(k), k, t)
                let into = t - plan.clips[k].t0
                if k > 0 && into < VideoPlan.fade {
                    let prev = moved(try await frame(k - 1), k - 1, t)
                    img = withAlpha(img, into / VideoPlan.fade).composited(over: prev)
                }
                let left = plan.total - t
                if left < endFade { img = dimmed(img, max(0, left / endFade)) }

                // Pipeline rendering frame `f` on `renderQueue` while frame `f-1` encodes in `adaptor.append`.
                let nextTask = renderAsync(img)
                if let prev = pendingRender {
                    let pb = try await prev.task.value
                    try await waitReady(vIn)
                    if !adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(prev.frame), timescale: fps)) {
                        throw VideoError.writer(writer.error?.localizedDescription ?? "视频写入失败")
                    }
                    if prev.frame % 10 == 0 { progress(0.03 + 0.95 * Double(prev.frame) / Double(total)) }
                }
                pendingRender = (f, nextTask)
            }
            if let last = pendingRender {
                pendingRender = nil
                let pb = try await last.task.value
                try await waitReady(vIn)
                if !adaptor.append(pb, withPresentationTime: CMTime(value: CMTimeValue(last.frame), timescale: fps)) {
                    throw VideoError.writer(writer.error?.localizedDescription ?? "视频写入失败")
                }
            }
        } catch {
            pendingRender?.task.cancel()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        vIn.markAsFinished()
        // The rest of the song goes in now that the pictures are all there; the writer finishes when it is.
        if aIn != nil {
            while !feed.finished {
                if writer.status == .failed { break }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        writer.endSession(atSourceTime: CMTime(value: CMTimeValue(total), timescale: fps))
        await writer.finishWriting()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: url)
            throw VideoError.writer(writer.error?.localizedDescription ?? "没写完")
        }
        progress(1)
        return url
    }

    /// The song from `start` for `length` seconds as 44.1 kHz stereo PCM, faded in (when it starts mid-song)
    /// and out, retimed to start at zero.
    static func readAudio(_ url: URL, start: Double, length: Double) async throws -> [CMSampleBuffer] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard !tracks.isEmpty else { throw BeatError.noAudio }
        let reader = try AVAssetReader(asset: asset)
        let t0 = CMTime(seconds: start, preferredTimescale: 44100)
        let dur = CMTime(seconds: length, preferredTimescale: 44100)
        reader.timeRange = CMTimeRange(start: t0, duration: dur)
        let out = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsBigEndianKey: false,
        ])
        let mix = AVMutableAudioMix()
        mix.inputParameters = tracks.map { tr in
            let p = AVMutableAudioMixInputParameters(track: tr)
            if start > 0.05 {
                p.setVolumeRamp(fromStartVolume: 0, toEndVolume: 1,
                                timeRange: CMTimeRange(start: t0, duration: CMTime(seconds: 0.25, preferredTimescale: 44100)))
            }
            let fadeOut = min(1.5, length / 3)
            p.setVolumeRamp(fromStartVolume: 1, toEndVolume: 0,
                            timeRange: CMTimeRange(start: CMTime(seconds: start + length - fadeOut, preferredTimescale: 44100),
                                                   duration: CMTime(seconds: fadeOut, preferredTimescale: 44100)))
            return p
        }
        out.audioMix = mix
        reader.add(out)
        guard reader.startReading() else { throw BeatError.unreadable(reader.error?.localizedDescription ?? "?") }
        var list: [CMSampleBuffer] = []
        while let sb = out.copyNextSampleBuffer() {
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

/// The song's buffers, written to the audio input from its own queue (`requestMediaDataWhenReady`).
private final class AudioFeed: @unchecked Sendable {
    private let buffers: [CMSampleBuffer]
    private var next = 0
    private let lock = NSLock()
    private var done = false

    init(buffers: [CMSampleBuffer]) { self.buffers = buffers }

    var finished: Bool { lock.lock(); defer { lock.unlock() }; return done }

    func run(_ input: AVAssetWriterInput) {
        while input.isReadyForMoreMediaData {
            if next < buffers.count {
                if !input.append(buffers[next]) { finish(input); return }
                next += 1
            } else {
                finish(input)
                return
            }
        }
    }

    private func finish(_ input: AVAssetWriterInput) {
        lock.lock()
        let already = done
        done = true
        lock.unlock()
        if !already { input.markAsFinished() }
    }
}
