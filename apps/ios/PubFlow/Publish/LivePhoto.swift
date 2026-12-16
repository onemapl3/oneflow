import ImageIO
import Photos
import UIKit
import UniformTypeIdentifiers

enum LivePhoto {
    /// The relay refuses longer videos (MAX_LIVE).
    static let maxVideoBytes = 40 * 1024 * 1024
    /// Long edge of the still: 小红书 shows less, and every megabyte crosses the relay twice.
    static let stillPixels = 2560
    /// Long edge of the styled video's frames (the still is drawn at the platform's size).
    static let videoPixels: CGFloat = 1920

    static func isLive(_ asset: PHAsset?) -> Bool {
        #if DEBUG
        // UI tests: the generated demo photos are stills; this lets them see the Live controls.
        if DemoSeed.fakeLive { return asset != nil }
        #endif
        guard let asset else { return false }
        return asset.mediaSubtypes.contains(.photoLive) && asset.playbackStyle != .image
    }

    static func imageName(_ index: Int) -> String { String(format: "%02d.jpg", index + 1) }
    static func videoName(_ index: Int) -> String { String(format: "%02d.mov", index + 1) }

    /// `platforms.xhs` or `platforms.mo` for a post of `count` photos whose photos at `live` (0-based, posting order) are
    /// Live. `visibility`: 谁可以看 when not 公开 ("private": 仅自己可见; on 朋友圈 also "friends"), set by the iPad.
    /// `suggest`: the post's 带平台推荐话题 (`Post.suggestTopics`).
    static func platform(count: Int, live: [Int], visibility: String? = nil, suggest: Bool = true, moments: Bool = false) -> [String: Any] {
        var spec: [String: Any] = ["mode": "live", "count": count, "live": Array(Set(live)).sorted().map(videoName)]
        if visibility == "private" || (moments && visibility == "friends") { spec["visibility"] = visibility }
        if !suggest { spec["suggest"] = false }
        return spec
    }

    enum Failure: LocalizedError {
        case noVideo
        case tooBig(Int)
        case oldRelay
        /// A step of making the photo stopped moving: its name and for how many seconds.
        case stalled(String, Int)

        var errorDescription: String? {
            switch self {
            case .noVideo: return "找不到该照片的实况视频（可能已在照片中关闭实况）"
            case .tooBig(let n): return "实况视频 \(n / 1_048_576) MB，超过 40 MB 上限"
            case .stalled(let what, let seconds):
                let photos = ["画静态图", "取实况视频", "读原图"].contains(what)
                return "卡在「\(what)」，\(seconds) 秒没有进展" + (photos ? "（照片可能还在从 iCloud 下载，或照片库没有回应）" : "")
            case .oldRelay: return "当前发布服务暂不支持实况照片，请更新发布服务或关闭「保留实况照片」"
            }
        }
    }

    /// The still as Photos shows it (its own edits included, upright), as a JPEG without metadata (no location).
    static func still(_ asset: PHAsset) async -> Data? {
        guard let src = await PhotoSource.load(asset, maxPixel: stillPixels) else { return nil }
        return jpeg(src.image)
    }

    static func jpeg(_ image: CGImage, quality: Double = 0.9) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? data as Data : nil
    }

    /// The resource holding the video: the one Photos rendered after an edit, else the original.
    static func videoResource(_ resources: [PHAssetResource]) -> PHAssetResource? {
        resources.first { $0.type == .fullSizePairedVideo } ?? resources.first { $0.type == .pairedVideo }
    }

    /// Writes the video paired with a Live Photo to `url` (downloading it from iCloud when needed).
    /// `progress` gets the download's fraction while iCloud is sending it.
    static func exportVideo(_ asset: PHAsset, to url: URL, limit: Bool = true, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        guard let r = videoResource(PHAssetResource.assetResources(for: asset)) else { throw Failure.noVideo }
        try? FileManager.default.removeItem(at: url)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        options.progressHandler = { progress?($0) }
        try await PHAssetResourceManager.default().writeData(for: r, toFile: url, options: options)
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        if limit, size > maxVideoBytes { throw Failure.tooBig(size) }
    }
}
