import AVFoundation
import CoreGraphics
import ImageIO
import Photos

enum AlbumSong {
    /// The two ways into 小红书's editor.
    enum Way: String, CaseIterable {
        case upload, extract
        var name: String { self == .upload ? "上传音乐" : "从视频提取" }
    }

    /// A test build may be told which way to go (`-pfAlbumMusicVia extract`), so each can be run on its own; otherwise
    /// both are tried in this order.
    static var ways: [Way] {
        #if DEBUG || PUBFLOW_TESTING
        if let w = UserDefaults.standard.string(forKey: "pfAlbumMusicVia").flatMap(Way.init(rawValue:)) { return [w] }
        #endif
        return Way.allCases
    }

    /// The job's song: its file, and what the manifest says of it.
    static func song(of job: PublisherJob, platform: String = "xhs") throws -> (url: URL, album: PublisherManifest.Album)? {
        guard let album = job.manifest.platforms[platform]?.album else { return nil }
        let url = job.files.appendingPathComponent((album.music as NSString).lastPathComponent)
        guard album.music == AlbumMusic.fileName, FileManager.default.fileExists(atPath: url.path) else {
            throw PublishFailure(reason: "素材里缺少配乐 \(album.music)：可能没传完，没有发成没有配乐的图集")
        }
        return (url, album)
    }

    /// How long the song plays, seconds.
    static func seconds(_ music: URL) async -> Double {
        let d = (try? await AVURLAsset(url: music).load(.duration))?.seconds ?? 0
        return d.isFinite ? d : 0
    }

    // MARK: 从视频提取

    /// Saves a video into the library, the post's first photo held still for as long as the song plays and the song as
    /// its sound, and returns its id (written into `PublishAlbum.made` before anything else can fail).
    @MainActor
    static func saveVideo(music: URL, still: URL) async throws -> String {
        try await PublishAlbum.authorize()
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("album-song-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let video = work.appendingPathComponent("song.mov")
        do {
            try await makeVideo(music: music, still: still, to: video)
        } catch let failure as PublishFailure {
            throw failure
        } catch {
            throw PublishFailure(reason: "配乐做不成视频：\(error.localizedDescription)")
        }
        let id = Box<String>()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                let options = PHAssetResourceCreationOptions()
                options.shouldMoveFile = false
                request.addResource(with: .video, fileURL: video, options: options)
                id.value = request.placeholderForCreatedAsset?.localIdentifier
            }
        } catch {
            throw PublishFailure(reason: "配乐的视频存不进图库：\(error.localizedDescription)")
        }
        guard let saved = id.value else { throw PublishFailure(reason: "配乐的视频存不进图库") }
        PublishAlbum.made += [saved]
        PublishAlbum.note("存进配乐视频 1 段，图库共 \(PublishAlbum.libraryCount) 张")
        return saved
    }

    /// The video: a silent one of the still first, then its picture and the song's sound together.
    static func makeVideo(music: URL, still: URL, to out: URL) async throws {
        let audio = AVURLAsset(url: music)
        let length = try await audio.load(.duration)
        guard length.seconds.isFinite, length.seconds > 0.5, let sound = try await audio.loadTracks(withMediaType: .audio).first else {
            throw PublishFailure(reason: "配乐的音乐文件读不出声音")
        }
        let silent = out.deletingLastPathComponent().appendingPathComponent("still.mov")
        try await writeStill(still, length: length, to: silent)
        let picture = AVURLAsset(url: silent)
        guard let frames = try await picture.loadTracks(withMediaType: .video).first else { throw PublishFailure(reason: "配乐的视频没有画面") }
        let pictureLength = try await picture.load(.duration)
        let range = CMTimeRange(start: .zero, duration: CMTimeMinimum(length, pictureLength))
        let mix = AVMutableComposition()
        guard let v = mix.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let a = mix.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw PublishFailure(reason: "配乐的视频合不上声音")
        }
        try v.insertTimeRange(range, of: frames, at: .zero)
        try a.insertTimeRange(range, of: sound, at: .zero)
        guard let export = AVAssetExportSession(asset: mix, presetName: AVAssetExportPresetPassthrough) else {
            throw PublishFailure(reason: "配乐的视频导不出来")
        }
        try? FileManager.default.removeItem(at: out)
        try await export.export(to: out, as: .mov)
    }

    /// A silent H.264 video of the still, at most 1080 points wide, `length` long (one frame at the start and one at the end).
    static func writeStill(_ still: URL, length: CMTime, to out: URL) async throws {
        guard let src = CGImageSourceCreateWithURL(still as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 1080,
              ] as CFDictionary) else { throw PublishFailure(reason: "读不了第 1 张图，做不成配乐的视频") }
        let width = image.width / 2 * 2, height = image.height / 2 * 2
        try? FileManager.default.removeItem(at: out)
        let writer = try AVAssetWriter(outputURL: out, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? PublishFailure(reason: "配乐的视频写不出来") }
        writer.startSession(atSourceTime: .zero)
        guard let pool = adaptor.pixelBufferPool else { throw PublishFailure(reason: "配乐的视频写不出来") }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { throw PublishFailure(reason: "配乐的视频写不出来") }
        CVPixelBufferLockBaseAddress(buffer, [])
        let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let last = CMTimeSubtract(length, CMTime(value: 1, timescale: 30))
        for time in [CMTime.zero, CMTimeMaximum(last, CMTime(value: 1, timescale: 30))] {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(10)) }
            guard adaptor.append(buffer, withPresentationTime: time) else { throw writer.error ?? PublishFailure(reason: "配乐的视频写不出来") }
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: length)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? PublishFailure(reason: "配乐的视频写不出来") }
    }

    /// The newest addition to the library is exactly the song's video (no photo or video came in after it).
    static func verifyNewest(_ id: String) throws {
        guard let collection = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumRecentlyAdded, options: nil).firstObject
        else { throw PublishFailure(reason: "读不到最近保存记录，没有选配乐的视频") }
        let recent = PHAsset.fetchAssets(in: collection, options: nil)
        guard recent.count > 0, recent.object(at: recent.count - 1).localIdentifier == id else {
            throw PublishFailure(reason: "最近保存的不是配乐的视频（可能有别的照片刚加入），没有选它")
        }
    }

    /// A value set inside a Photos change block.
    private final class Box<T>: @unchecked Sendable { var value: T? }
}
