import AVFoundation
import Photos
import UIKit


enum Clip {
    @MainActor static var sending = Set<String>()

    /// How the video went: as it is, or made again and why (`edited`: changed in Photos, slow motion or volume, which a
    /// copy of the streams would leave out).
    /// `setting`: 设置 → 视频画质 asked for a lower 清晰度 than the file has. `tooBig`: larger than its way takes (the limit, in bytes).
    enum Made: Equatable { case original, setting(VideoSend), tooBig(Int), hdr, format, edited }

    enum Failure: LocalizedError {
        case missing
        case unreadable
        case tooBig(Int, Int)
        case export(String)
        case cover
        case late
        case composed
        case tooLong(Int)
        case fileMissing

        var errorDescription: String? {
            switch self {
            case .missing: return "视频已不在系统相册中"
            case .unreadable: return "视频读不出来：可能尚未从 iCloud 下载"
            case let .tooBig(n, limit): return "视频压到 720p 仍有 \(Clip.megabytes(n))，超过这条传送方式能收的 \(Clip.megabytes(limit))；剪短一些再发"
            case let .export(why): return "视频导出失败：\(why)"
            case .late: return "视频传完时已过了定时的时间，没有提交；请重新选择时间再发"
            case .composed: return "视频在相册里改过，要按改过的样子导出"
            case let .tooLong(limit): return "视频太长，压到 \(Clip.megabytes(limit)) 以内画质会太差；剪短一些再发"
            case .fileMissing: return "视频的原文件找不到了：可能被移走或删除，请在项目里重新添加"
            case .cover: return "封面读不出来：可能已从系统相册删除，或尚未从 iCloud 下载；换一张或恢复默认封面"
            }
        }
    }

    static let covers = false

    /// B 站 accepts a chosen cover in its creator center. The other platforms keep their existing setting.
    static func supportsCover(_ platform: Platform) -> Bool { platform == .bili || (covers && platform != .mo) }

    static func sentCover(_ post: Post) -> String? { supportsCover(post.platform) ? post.cover : nil }

    /// What one upload can be through Cloudflare: its 100 MB a request, a little under. Still what a music video is made
    /// to fit (`VideoMaker`), and what a video is made to when the server cannot take it in parts.
    static let maxBytes = 95 * 1_048_576
    /// The relay of before parts takes 200 MB a request (on the same Wi-Fi network, with no Cloudflare in front), a little under.
    static let lanBytes = 195 * 1_048_576
    /// The most one video can be on any way (the relay's `MAX_VIDEO_TOTAL`).
    static let hardMax = 4 * 1024 * 1_048_576

    /// What a video can be on its way to its 发布机, and what to say when that is the reason it is made smaller.
    struct Limit: Equatable {
        let bytes: Int
        /// "自建服务器单次最多 100 MB"; "单个视频最多 4 GB" when there is nothing in the way short of `hardMax`.
        let why: String
        var limited: Bool { bytes < Clip.hardMax }
    }

    /// `upload`: what the 发布机's server said about taking a file in parts (nil: it did not, an older one).
    static func limit(way: Way?, upload: RelayUpload?) -> Limit {
        // Not known yet (nothing has answered): nothing is promised about making it smaller.
        if way == nil || way == .icloud || upload != nil { return Limit(bytes: hardMax, why: "单个视频最多 4 GB") }
        if way == .lan { return Limit(bytes: lanBytes, why: "这台发布机版本较旧，单个视频最多 200 MB") }
        return Limit(bytes: maxBytes, why: "自建服务器版本较旧，单个视频最多 100 MB")
    }

    /// "1.2 GB", "340 MB".
    static func megabytes(_ n: Int) -> String {
        n >= 1_073_741_824 ? String(format: "%.1f GB", Double(n) / 1_073_741_824) : "\(max(1, Int((Double(n) / 1_048_576).rounded()))) MB"
    }
    /// The cover is a JPEG of at most this long side, well within the relay's 30 MB.
    static let coverSide: CGFloat = 2560

    /// "0:42", "1:05:09".
    static func time(_ seconds: Double) -> String {
        let s = max(Int(seconds.rounded()), 0)
        return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
    }

    /// The video as Photos has it now (trimmed in Photos: the trimmed one), fetched from iCloud when needed.
    static func avAsset(_ asset: PHAsset) async -> AVAsset? {
        let opts = PHVideoRequestOptions()
        opts.isNetworkAccessAllowed = true
        opts.deliveryMode = .highQualityFormat
        opts.version = .current
        let box: AVAssetBox = await withCheckedContinuation { cont in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: opts) { a, _, _ in cont.resume(returning: AVAssetBox(a)) }
        }
        return box.asset
    }

    /// Something to play on the 发布稿 and in the viewer.
    @MainActor
    static func playerItem(_ asset: PHAsset) async -> AVPlayerItem? {
        guard let a = await avAsset(asset) else { return nil }
        return AVPlayerItem(asset: a)
    }

    /// Writes the video to `url` as an MP4 through Photos' own export (so what was changed in Photos, slow motion and
    /// its sound go as they play): the same streams, not compressed again; made again only when 设置 → 视频画质 asks for
    /// less than it has, when it is HDR, when it cannot be put into an MP4 as it is, or when it is larger than `limit`
    /// (its way to the 发布机). Says which.
    @discardableResult
    static func export(_ asset: PHAsset, to url: URL, quality: VideoSend = .original, limit: Int = maxBytes) async throws -> Made {
        guard asset.mediaType == .video else { throw Failure.missing }
        guard let av = await avAsset(asset) else { throw Failure.unreadable }
        let hdr = ((try? await av.loadTracks(withMediaCharacteristic: .containsHDRVideo)) ?? []).isEmpty == false
        var made = Made.hdr
        if !hdr {
            if await lowered(av, quality) {
                made = .setting(quality)
            } else {
                do {
                    try await write(asset, preset: AVAssetExportPresetPassthrough, to: url, plain: true)
                    if size(url) <= limit { return .original }
                    made = .tooBig(limit)
                } catch Failure.composed {
                    made = .edited
                } catch {
                    made = .format
                }
            }
        }
        return try await remake(av, hdr: hdr, made: made, quality: quality, limit: limit, to: url) { preset in
            try await write(asset, preset: preset, to: url)
        }
    }

    /// Whether `quality` asks for a lower 清晰度 than the video has.
    static func lowered(_ av: AVAsset, _ quality: VideoSend) async -> Bool {
        guard let want = quality.short, let d = await dimensions(av) else { return false }
        return d.short > want
    }

    /// The video's size on the screen, as it is played (turned upright).
    static func dimensions(_ av: AVAsset) async -> (short: Int, long: Int)? {
        guard let t = try? await av.loadTracks(withMediaType: .video).first,
              let (n, tr) = try? await t.load(.naturalSize, .preferredTransform) else { return nil }
        let s = n.applying(tr)
        let w = Int(abs(s.width).rounded()), h = Int(abs(s.height).rounded())
        return (min(w, h), max(w, h))
    }

    /// Everything after the file as it is did not do: made again at the first 清晰度 that fits `limit`, and a rate worked
    /// out from its length when none does. `write` puts it into `url` through an export preset. Throws when nothing fits.
    static func remake(_ av: AVAsset, hdr: Bool, made: Made, quality: VideoSend, limit: Int, to url: URL,
                       write: (String) async throws -> Void) async throws -> Made {
        var n = 0
        let long = ((try? await av.load(.duration))?.seconds ?? 0) > 60
        if !hdr && long, case .tooBig = made {
            try await transcode(av, to: url, limit: limit)
            n = size(url)
            if n <= limit { return made }
        }
        // The 清晰度 asked for first, then one lower each time; a video with no say (HDR, not an MP4 as it is, changed in
        // Photos) keeps its own size while the way to the 发布机 takes it, and the 4K preset is the only one that does.
        let long4k = ((await dimensions(av))?.long ?? 0) > 1920
        var steps: [(String, Int)] = []
        switch (made, quality) {
        case (.tooBig, .original), (_, .p1080): steps = [(AVAssetExportPreset1920x1080, 1080), (AVAssetExportPreset1280x720, 720)]
        case (_, .p720): steps = [(AVAssetExportPreset1280x720, 720)]
        default:
            steps = [(AVAssetExportPreset1920x1080, 1080), (AVAssetExportPreset1280x720, 720)]
            if long4k { steps.insert((AVAssetExportPreset3840x2160, 2160), at: 0) }
        }
        for (preset, _) in steps {
            do {
                try await write(preset)
            } catch {
                // The 4K preset is not there for every video; the next one down is.
                if preset == AVAssetExportPreset3840x2160 { continue }
                throw error
            }
            n = size(url)
            if n <= limit { return made }
        }
        if !hdr && made != .edited {
            try await transcode(av, to: url, limit: limit)
            n = size(url)
            if n <= limit { return made }
        }
        try? FileManager.default.removeItem(at: url)
        throw Failure.tooBig(n, limit)
    }

    private static func write(_ asset: PHAsset, preset: String, to url: URL, plain: Bool = false) async throws {
        try? FileManager.default.removeItem(at: url)
        let opts = PHVideoRequestOptions()
        opts.isNetworkAccessAllowed = true
        opts.deliveryMode = .highQualityFormat
        opts.version = .current
        let box: ExportBox = await withCheckedContinuation { cont in
            PHImageManager.default().requestExportSession(forVideo: asset, options: opts, exportPreset: preset) { s, _ in
                cont.resume(returning: ExportBox(s))
            }
        }
        guard let s = box.session else { throw Failure.export("不支持的格式") }
        if plain && (s.videoComposition != nil || s.audioMix != nil) { throw Failure.composed }
        s.shouldOptimizeForNetworkUse = true
        do {
            try await s.export(to: url, as: .mp4)
        } catch {
            throw Failure.export(error.localizedDescription)
        }
    }

    /// H.264 and AAC at a bitrate that puts the file under `limit`: the budget, less 8% (and tried again with 22% less
    /// when VBR overshoots), spread over the video's length. 1080p when that leaves 4.5 Mbps or more, else 720p; never
    /// larger than the original. Throws `tooLong` when it would be under 0.5 Mbps.
    static func transcode(_ av: AVAsset, to url: URL, limit: Int = maxBytes) async throws {
        let seconds = try await av.load(.duration).seconds
        guard seconds > 0, let vt = try await av.loadTracks(withMediaType: .video).first else { throw Failure.unreadable }
        let audio = try await av.loadTracks(withMediaType: .audio).first
        let (natural, transform, rate) = try await vt.load(.naturalSize, .preferredTransform, .nominalFrameRate)
        for share in [0.92, 0.70] {
            let total = Double(limit) * share * 8 / seconds
            let video = total - (audio == nil ? 0 : 128_000)
            guard video >= 500_000 else { throw Failure.tooLong(limit) }
            let target: CGFloat = video >= 4_500_000 ? 1920 : 1280
            let k = min(1, target / max(natural.width, natural.height))
            let w = Int(natural.width * k / 2) * 2, h = Int(natural.height * k / 2) * 2
            try? FileManager.default.removeItem(at: url)
            do {
                try await run(av, vt, audio, size: (w, h), transform: transform, bitrate: Int(video), fps: min(max(Double(rate), 24), 60), to: url)
            } catch {
                throw Failure.export(error.localizedDescription)
            }
            if size(url) <= limit { return }
        }
    }

    private static func run(_ av: AVAsset, _ vt: AVAssetTrack, _ at: AVAssetTrack?, size: (Int, Int), transform: CGAffineTransform,
                            bitrate: Int, fps: Double, to url: URL) async throws {
        let reader = try AVAssetReader(asset: av)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let vOut = AVAssetReaderTrackOutput(track: vt, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: size.0, kCVPixelBufferHeightKey as String: size.1,
        ])
        reader.add(vOut)
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.0, AVVideoHeightKey: size.1,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitrate, AVVideoMaxKeyFrameIntervalKey: Int(fps * 2),
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel, AVVideoExpectedSourceFrameRateKey: fps,
            ],
        ])
        vIn.expectsMediaDataInRealTime = false
        vIn.transform = transform
        writer.add(vIn)
        var pairs: [(AVAssetReaderOutput, AVAssetWriterInput)] = [(vOut, vIn)]
        if let at {
            let aOut = AVAssetReaderTrackOutput(track: at, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            reader.add(aOut)
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 2, AVSampleRateKey: 44100, AVEncoderBitRateKey: 128_000,
            ])
            aIn.expectsMediaDataInRealTime = false
            writer.add(aIn)
            pairs.append((aOut, aIn))
        }
        guard reader.startReading(), writer.startWriting() else {
            throw Failure.export((reader.error ?? writer.error)?.localizedDescription ?? "不能读写这个视频")
        }
        writer.startSession(atSourceTime: .zero)
        let group = DispatchGroup()
        for (i, pair) in pairs.enumerated() {
            let output = UncheckedBox(pair.0), input = UncheckedBox(pair.1)
            group.enter()
            input.value.requestMediaDataWhenReady(on: DispatchQueue(label: "clip.transcode.\(i)")) {
                while input.value.isReadyForMoreMediaData {
                    if let sample = output.value.copyNextSampleBuffer() {
                        if !input.value.append(sample) { input.value.markAsFinished(); group.leave(); return }
                    } else {
                        input.value.markAsFinished()
                        group.leave()
                        return
                    }
                }
            }
        }
        await withCheckedContinuation { cont in group.notify(queue: .global()) { cont.resume() } }
        if reader.status == .failed { writer.cancelWriting(); throw reader.error ?? Failure.export("读取失败") }
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? Failure.export("写入失败") }
    }

    static func size(_ url: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    }

    // MARK: What the 发布稿 says before 发布

    /// What is known of a video without making it: its size, its short side, its length.
    struct Facts: Equatable {
        var bytes: Int?
        var short: Int
        var seconds: Double
    }

    /// The video's own file size and picture size, read without downloading it (a video only in iCloud has a size too).
    @MainActor
    static func facts(_ id: String, library: PhotoLibrary) async -> Facts? {
        if let e = RemoteMediaRegistry.shared.entry(for: id) {
            let dur = AppObjects.store?.project(e.projectID)?.item(id)?.duration ?? 0
            return Facts(bytes: e.meta?.bytes.map(Int.init), short: min(e.width, e.height), seconds: dur)
        }
        if PhotoFiles.isFile(id) {
            guard let url = PhotoFiles.shared.url(for: id) else { return nil }
            let av = AVURLAsset(url: url)
            let d = await dimensions(av)
            let seconds = (try? await av.load(.duration).seconds) ?? 0
            return Facts(bytes: size(url), short: d?.short ?? 0, seconds: seconds)
        }
        guard let a = library.asset(id), a.mediaType == .video else { return nil }
        let res = PHAssetResource.assetResources(for: a).first { $0.type == .fullSizeVideo } ??
            PHAssetResource.assetResources(for: a).first { $0.type == .video }
        let bytes = (res?.value(forKey: "fileSize") as? NSNumber)?.intValue
        return Facts(bytes: bytes, short: min(a.pixelWidth, a.pixelHeight), seconds: a.duration)
    }

    /// "4K", "2K", "1080p": a picture of that short side.
    static func name(short: Int) -> String {
        short >= 2000 ? "4K" : short >= 1400 ? "2K" : "\(short)p"
    }

    /// What a video larger than `limit` is made into: the short side, or nil when it is too long to make it fit.
    static func squeezed(_ f: Facts, limit: Int) -> Int? {
        guard f.seconds > 0 else { return min(f.short, 1080) }
        let total = Double(limit) * 0.92 * 8 / f.seconds - 128_000
        guard total >= 500_000 else { return nil }
        let want = total >= 4_500_000 ? 1080 : 720
        return f.short > 0 ? min(f.short, want) : want
    }

    static func plan(_ f: Facts?, quality: VideoSend, limit: Limit) -> String {
        guard let f else { return "原样发出" }
        let own = (f.short > 0 ? name(short: f.short) : "") + (f.bytes.map { (f.short > 0 ? " " : "") + megabytes($0) } ?? "")
        let head = own.isEmpty ? "" : "原画 \(own)，"
        if let want = quality.short, f.short > want { return head + "按设置压成 \(quality.title)" }
        if let b = f.bytes, b > limit.bytes {
            guard let to = squeezed(f, limit: limit.bytes) else { return head + limit.why + "，太长压不下，剪短一些再发" }
            return head + limit.why + "，将压成 \(name(short: to))"
        }
        return head + "原样发出"
    }

    /// The cover picked for the video, as a JPEG at `url`: the photo as it is in the library (no style), read from its
    /// original the way published pictures are (`PhotoSource.load`), upright, at most `coverSide` on the long edge.
    @MainActor
    static func cover(_ id: String, library: PhotoLibrary, to url: URL) async throws {
        guard library.asset(id).map({ $0.mediaType == .image }) ?? PhotoFiles.isFile(id),
              let src = await PhotoSource.load(id: id, library: library, maxPixel: Int(coverSide)) else { throw Failure.cover }
        let ok = await Task.detached(priority: .userInitiated) {
            Output.write(UIImage(cgImage: src.image), to: url, quality: 0.92, limit: 29 * 1_048_576)
        }.value
        guard ok else { throw Failure.cover }
    }
}

private final class UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ v: T) { value = v }
}

private final class ExportBox: @unchecked Sendable {
    let session: AVAssetExportSession?
    init(_ s: AVAssetExportSession?) { session = s }
}

private final class AVAssetBox: @unchecked Sendable {
    let asset: AVAsset?
    init(_ a: AVAsset?) { asset = a }
}
