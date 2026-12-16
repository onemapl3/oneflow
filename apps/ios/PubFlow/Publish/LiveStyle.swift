import AVFoundation
import CoreImage
import CoreMedia
import Photos
import UIKit
import VideoToolbox

enum LiveStyle {
    /// What one photo is drawn with.
    struct Look: @unchecked Sendable {
        let item: PItem
        let style: FrameStyle
        let info: PhotoInfo
        let signature: SignatureSettings
        let facts: PhotoFacts
        /// The photo's still, with its edits: the colors the style takes from the picture are read from it, the same
        /// for every frame, so the border and the mark do not flicker while the picture moves.
        let reference: CGImage
        let canvas: CanvasSpec

        /// One frame of the video (upright), drawn.
        func render(_ frame: CGImage) -> UIImage {
            let photo = Output.prepared(SourcePhoto(image: frame, facts: facts), item: item)
            return FrameRenderer.render(photo: photo, style: style, info: info, canvas: canvas, signature: signature, reference: reference)
        }
    }

    /// `long`: the long edge of the canvas at most (the platform's size for the file that goes out, small for a preview).
    @MainActor
    static func look(item: PItem, style: FrameStyle, aspect: PostAspect, index: Int, signature: SignatureSettings,
                     library: PhotoLibrary, long: CGFloat) async -> Look? {
        guard let src = await PhotoSource.load(id: item.id, library: library, maxPixel: 1400) else { return nil }
        let info = Output.info(await PhotoInfoCache.shared.info(for: item, library: library), index: index)
        let base = CanvasSpec.published(aspect, style: style, large: false)
        let own = base.size.map { max($0.width, $0.height) } ?? base.px
        let canvas = own > long ? base.scaled(toLong: long) : base
        return Look(item: item, style: style, info: info, signature: signature, facts: src.facts,
                    reference: Output.prepared(src, item: item), canvas: canvas)
    }

    /// Frames of a preview, played at `fps`.
    struct Frames {
        let images: [UIImage]
        let fps: Double
        var duration: Double { Double(images.count) / max(fps, 1) }
    }

    enum Failure: LocalizedError {
        case unreadable
        case cannotWrite(String)
        var errorDescription: String? {
            switch self {
            case .unreadable: return "实况视频读取失败"
            case .cannotWrite(let why): return "实况视频写入失败：\(why)"
            }
        }
    }

    // MARK: reading

    /// The video's frames upright (a Live Photo's video is turned by a transform), as BGRA.
    ///
    /// An iPhone's Live Photo video is coded 1920×1440 with its picture the clean aperture inside (1744×1308), and its
    /// transform is reckoned on the coded size: turned the way the default composition does it, a portrait one comes out
    /// 1440 wide with the picture 132 in from the left and black there (cut to the still's shape, a black strip on the
    /// left and a strip of the picture gone on the right). So the picture is turned and moved to the corner, and the frame
    /// is just the picture.
    static func videoOutput(_ asset: AVAsset, _ track: AVAssetTrack) async throws -> AVAssetReaderVideoCompositionOutput {
        let composition = try await AVMutableVideoComposition.videoComposition(withPropertiesOf: asset)
        let size = try await track.load(.naturalSize), transform = try await track.load(.preferredTransform)
        let box = CGRect(origin: .zero, size: size).applying(transform)
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layer.setTransform(transform.concatenating(CGAffineTransform(translationX: -box.minX, y: -box.minY)), at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: try await asset.load(.duration))
        instruction.layerInstructions = [layer]
        composition.instructions = [instruction]
        composition.renderSize = CGSize(width: box.width.rounded(), height: box.height.rounded())
        let out = AVAssetReaderVideoCompositionOutput(videoTracks: [track], videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        out.videoComposition = composition
        out.alwaysCopiesSampleData = false
        return out
    }

    static func cgImage(_ buffer: CVPixelBuffer) -> CGImage? {
        var image: CGImage?
        VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image)
        return image
    }

    // MARK: preview

    /// Frames of a preview as they are drawn: the player takes the ones that are ready and waits for the rest.
    final class FrameBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var list: [UIImage] = []
        private var done = false
        private var stopped = false
        private var problem: Error?
        private var source: URL?
        private var known = false
        private var waiting: [CheckedContinuation<URL?, Never>] = []
        let fps: Double
        init(fps: Double) { self.fps = fps }
        var count: Int { lock.withLock { list.count } }
        var finished: Bool { lock.withLock { done } }
        var failure: Error? { lock.withLock { problem } }
        var cancelled: Bool { lock.withLock { stopped } }
        func frame(_ i: Int) -> UIImage? { lock.withLock { i < list.count ? list[i] : nil } }
        func append(_ image: UIImage) { lock.withLock { list.append(image) } }
        func finish(_ error: Error? = nil) {
            lock.withLock { done = true; problem = error }
            setVideo(nil)
        }
        func cancel() { lock.withLock { stopped = true } }

        /// The video the frames are drawn from, once it is there (its sound is played with them); nil when there is none.
        func video() async -> URL? {
            await withCheckedContinuation { c in
                lock.lock()
                if known { lock.unlock(); c.resume(returning: source); return }
                waiting.append(c)
                lock.unlock()
            }
        }

        /// The video found (or, at the end, that there is none): said once.
        func setVideo(_ url: URL?) {
            let (calls, value): ([CheckedContinuation<URL?, Never>], URL?) = lock.withLock {
                guard !known else { return ([], nil) }
                known = true
                source = url
                defer { waiting = [] }
                return (waiting, url)
            }
            calls.forEach { $0.resume(returning: value) }
        }
    }

    /// The frame turned and cut to the shape of the still (what the style is drawn from): a video that came out turned or
    /// of another shape than the still would otherwise sit offset on it, with black where it does not reach.
    static func matched(_ frame: CGImage, to reference: CGImage, turn: CGImagePropertyOrientation) -> CGImage {
        var image = frame
        let portraitRef = reference.height > reference.width
        if (image.height > image.width) != portraitRef && abs(Double(image.width) / Double(image.height) - 1) > 0.02 {
            let ci = CIImage(cgImage: image).oriented(turn)
            if let out = ciContext.createCGImage(ci, from: ci.extent) { image = out }
        }
        let want = Double(reference.width) / Double(reference.height)
        let have = Double(image.width) / Double(image.height)
        guard abs(have / want - 1) > 0.004 else { return image }
        var w = Double(image.width), h = Double(image.height)
        if have > want { w = (h * want).rounded() } else { h = (w / want).rounded() }
        let rect = CGRect(x: (Double(image.width) - w) / 2, y: (Double(image.height) - h) / 2, width: w, height: h).integral
        return image.cropping(to: rect) ?? image
    }

    private static let ciContext = CIContext()

    /// A small run of the styled video for the preview in the app: every frame near `fps`, drawn at the look's canvas, put
    /// into `buffer` as it is drawn (and finished, with the error if the video could not be read). Pictures only: the
    /// sound is played beside them (`LiveSound`).
    static func streamFrames(video url: URL, look: Look, into buffer: FrameBuffer) async {
        do {
            let asset = AVURLAsset(url: url)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.unreadable }
            let transform = try await track.load(.preferredTransform)
            let turn: CGImagePropertyOrientation = transform.b > 0.5 ? .right : (transform.b < -0.5 ? .left : .right)
            let reader = try AVAssetReader(asset: asset)
            let output = try await videoOutput(asset, track)
            reader.add(output)
            let job = Unsafe((reader, output))
            let fps = buffer.fps
            #if DEBUG
            let slow = DemoSeed.liveSlow
            #endif
            try await Task.detached(priority: .userInitiated) {
                let (reader, output) = job.value
                guard reader.startReading() else { throw reader.error ?? Failure.unreadable }
                var next = 0.0
                while let sample = output.copyNextSampleBuffer() {
                    if buffer.cancelled { reader.cancelReading(); return }
                    let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sample))
                    guard t + 0.0001 >= next, let pb = CMSampleBufferGetImageBuffer(sample), let cg = cgImage(pb) else { continue }
                    #if DEBUG
                    if slow { Thread.sleep(forTimeInterval: 0.05) }
                    #endif
                    buffer.append(look.render(matched(cg, to: look.reference, turn: turn)))
                    next += 1 / fps
                    if next < t { next = t + 1 / fps }
                }
                if buffer.count == 0 { throw Failure.unreadable }
            }.value
            buffer.finish()
        } catch {
            buffer.finish(error)
        }
    }

    /// All of a preview's frames at once (for the report in the debug build).
    static func previewFrames(video url: URL, look: Look, fps: Double = 24) async throws -> Frames {
        let buffer = FrameBuffer(fps: fps)
        await streamFrames(video: url, look: look, into: buffer)
        if let error = buffer.failure { throw error }
        return Frames(images: (0..<buffer.count).compactMap { buffer.frame($0) }, fps: fps)
    }

    // MARK: the file that goes out

    /// A line in Documents/publish-album.log about the export (what it was doing when it stopped).
    static func trace(_ line: String) { PublishAlbum.note("LiveStyle " + line) }

    /// The video at `src` drawn with `look`, written to `dst` as a QuickTime movie: H.264 at the styled picture's size,
    /// the sound as it was, the pairing identifier (what makes it the other half of the still) and the moment of the
    /// still. Everything else in the source (place, device) is left out.
    static func export(video src: URL, to dst: URL, look: Look, progress: ((Double) -> Void)? = nil) async throws {
        let asset = AVURLAsset(url: src)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw LivePhoto.Failure.noVideo }
        let seconds = max(0.1, (try? await asset.load(.duration).seconds) ?? 3)
        let reader = try AVAssetReader(asset: asset)
        let output = try await videoOutput(asset, track)
        reader.add(output)

        // The sound, and the timed metadata that holds the moment of the still, are copied as they are.
        var copies: [(AVAssetReaderTrackOutput, AVMediaType, CMFormatDescription?)] = []
        for audio in try await asset.loadTracks(withMediaType: .audio) {
            let out = AVAssetReaderTrackOutput(track: audio, outputSettings: nil)
            out.alwaysCopiesSampleData = false
            reader.add(out)
            copies.append((out, .audio, try await audio.load(.formatDescriptions).first))
        }
        for meta in try await asset.loadTracks(withMediaType: .metadata) {
            let hint = try await meta.load(.formatDescriptions).first
            guard let hint, holdsStillTime(hint) else { continue }
            let out = AVAssetReaderTrackOutput(track: meta, outputSettings: nil)
            reader.add(out)
            copies.append((out, .metadata, hint))
        }
        var tags: [AVMetadataItem] = []
        for item in try await asset.load(.metadata) where item.identifier == .quickTimeMetadataContentIdentifier {
            tags.append(item)
        }
        guard !tags.isEmpty else { throw LivePhoto.Failure.noVideo }

        try? FileManager.default.removeItem(at: dst)
        let job = Unsafe((reader, output, copies, tags))
        try await Task.detached(priority: .userInitiated) {
            let (reader, output, copies, tags) = job.value
            guard reader.startReading() else { throw reader.error ?? Failure.unreadable }
            trace("start \(String(format: "%.2f", seconds))s extra=\(copies.map { "\($0.1.rawValue)" })")
            let writer = try AVAssetWriter(url: dst, fileType: .mov)
            writer.metadata = tags
            writer.shouldOptimizeForNetworkUse = true

            // The styled picture's size is known from the first frame.
            guard let first = output.copyNextSampleBuffer(), let fb = CMSampleBufferGetImageBuffer(first), let fcg = cgImage(fb) else {
                throw Failure.unreadable
            }
            var styled = look.render(fcg)
            trace("first frame drawn \(Int(styled.size.width))x\(Int(styled.size.height))")
            let width = max(2, Int(styled.size.width.rounded()) & ~1), height = max(2, Int(styled.size.height.rounded()) & ~1)
            let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: Double(width * height) * 6,
                    AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                ],
            ])
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ])
            writer.add(video)
            var outs: [(AVAssetReaderTrackOutput, AVAssetWriterInput)] = []
            for (out, type, hint) in copies {
                let input = AVAssetWriterInput(mediaType: type, outputSettings: nil, sourceFormatHint: hint)
                guard writer.canAdd(input) else { continue }
                writer.add(input)
                outs.append((out, input))
            }
            guard writer.startWriting() else { throw Failure.cannotWrite(writer.error?.localizedDescription ?? "无法开始") }
            writer.startSession(atSourceTime: .zero)

            // Each stream is fed from its own queue, whenever the writer wants more of it: the writer lines them up by time
            // itself. (Feeding all of them from one loop in order of time wedges: the video input stops taking frames while
            // it waits for the sound's next chunk, which the loop holds back because it is later than the frame.)
            let state = ExportState()
            let group = DispatchGroup()
            func fail(_ error: Error) {
                _ = state.failed(error)
            }

            func put(_ pb: CVPixelBuffer, from image: UIImage) {
                CVPixelBufferLockBaseAddress(pb, [])
                defer { CVPixelBufferUnlockBaseAddress(pb, []) }
                guard let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                      let cg = image.cgImage else { return }
                ctx.interpolationQuality = .high
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            }

            for (i, c) in outs.enumerated() {
                let (out, input) = c
                group.enter()
                input.requestMediaDataWhenReady(on: DispatchQueue(label: "liveStyle.copy.\(i)")) {
                    while input.isReadyForMoreMediaData {
                        if state.stopped { input.markAsFinished(); group.leave(); return }
                        guard let s = out.copyNextSampleBuffer() else {
                            input.markAsFinished()
                            group.leave()
                            return
                        }
                        if !input.append(s) {
                            fail(Failure.cannotWrite(writer.error?.localizedDescription ?? "写入失败"))
                            input.markAsFinished()
                            group.leave()
                            return
                        }
                    }
                }
            }

            let frames = Unsafe((output, adaptor, look))
            state.pending = first
            group.enter()
            video.requestMediaDataWhenReady(on: DispatchQueue(label: "liveStyle.video")) {
                let (output, adaptor, look) = frames.value
                while video.isReadyForMoreMediaData {
                    if state.stopped || Task.isCancelled {
                        if Task.isCancelled { fail(CancellationError()) }
                        video.markAsFinished(); group.leave(); return
                    }
                    guard let sample = state.pending ?? output.copyNextSampleBuffer() else {
                        video.markAsFinished()
                        group.leave()
                        return
                    }
                    state.pending = nil
                    let t = CMSampleBufferGetPresentationTimeStamp(sample)
                    if state.count > 0 {
                        guard let pb = CMSampleBufferGetImageBuffer(sample), let cg = cgImage(pb) else {
                            fail(Failure.unreadable); video.markAsFinished(); group.leave(); return
                        }
                        styled = look.render(cg)
                    }
                    var buffer: CVPixelBuffer?
                    guard let pool = adaptor.pixelBufferPool,
                          CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else {
                        fail(Failure.cannotWrite("没有可用的帧缓冲")); video.markAsFinished(); group.leave(); return
                    }
                    put(buffer, from: styled)
                    guard adaptor.append(buffer, withPresentationTime: t) else {
                        fail(Failure.cannotWrite(writer.error?.localizedDescription ?? "写入帧失败"))
                        video.markAsFinished(); group.leave(); return
                    }
                    state.count += 1
                    if state.count % 10 == 0 { trace("frame \(state.count) t=\(String(format: "%.2f", CMTimeGetSeconds(t)))/\(String(format: "%.2f", seconds))") }
                    progress?(min(0.99, CMTimeGetSeconds(t) / seconds))
                }
            }

            // Bounded: a writer that stops answering is reported, not waited on for good.
            if group.wait(timeout: .now() + 120) == .timedOut {
                trace("streams did not finish in 120s, frames \(state.count), writer status \(writer.status.rawValue)")
                writer.cancelWriting()
                throw Failure.cannotWrite("写入器 120 秒没有写完")
            }
            if let error = state.error {
                writer.cancelWriting()
                throw error
            }
            let done = DispatchSemaphore(value: 0)
            writer.finishWriting { done.signal() }
            done.wait()
            guard writer.status == .completed else { throw Failure.cannotWrite(writer.error?.localizedDescription ?? "没有写完") }
        }.value
        progress?(1)
    }

    /// The timed metadata that says which moment of the video is the still.
    private static func holdsStillTime(_ description: CMFormatDescription) -> Bool {
        guard CMFormatDescriptionGetMediaType(description) == kCMMediaType_Metadata,
              let ids = CMMetadataFormatDescriptionGetIdentifiers(description) as? [String] else { return false }
        return ids.contains { $0.contains("still-image-time") }
    }
}

/// What the queues feeding one export share: the first error (the others then stop), the frame in hand and the count.
private final class ExportState: @unchecked Sendable {
    private let lock = NSLock()
    private var firstError: Error?
    var pending: CMSampleBuffer?
    var count = 0
    var stopped: Bool { lock.withLock { firstError != nil } }
    var error: Error? { lock.withLock { firstError } }
    /// Records an error; true for the first one.
    func failed(_ error: Error) -> Bool {
        lock.withLock { if firstError == nil { firstError = error; return true }; return false }
    }
}

/// A box that carries AVFoundation objects (not Sendable) into a detached task that alone uses them.
private final class Unsafe<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
