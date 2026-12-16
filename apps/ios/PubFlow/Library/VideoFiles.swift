import AVFoundation
import Foundation

/// A video that is a file on the Mac (`PhotoFiles`): played from where it is, and put into an MP4 for a 发布稿 the way
/// a video of the library is (`Clip.export`): as it is when it can be, made again only when it must.
extension Clip {
    @MainActor
    static func playerItem(file id: String) -> AVPlayerItem? {
        PhotoFiles.shared.url(for: id).map { AVPlayerItem(url: $0) }
    }

    static func export(file id: String, to url: URL, quality: VideoSend = .original, limit: Int = maxBytes) async throws -> Made {
        guard let src = PhotoFiles.shared.url(for: id) else { throw Failure.fileMissing }
        let asset = AVURLAsset(url: src)
        let hdr = ((try? await asset.loadTracks(withMediaCharacteristic: .containsHDRVideo)) ?? []).isEmpty == false
        try? FileManager.default.removeItem(at: url)
        var made = Made.hdr
        if !hdr {
            if await lowered(asset, quality) {
                made = .setting(quality)
            } else {
                // Already an MP4 small enough: the file itself, nothing made again.
                if ["mp4", "m4v"].contains(src.pathExtension.lowercased()), size(src) <= limit {
                    do {
                        try FileManager.default.copyItem(at: src, to: url)
                        return .original
                    } catch {
                        throw Failure.export(error.localizedDescription)
                    }
                }
                do {
                    try await write(asset, preset: AVAssetExportPresetPassthrough, to: url)
                    if size(url) <= limit { return .original }
                    made = .tooBig(limit)
                } catch {
                    made = .format
                }
            }
        }
        return try await remake(asset, hdr: hdr, made: made, quality: quality, limit: limit, to: url) { preset in
            try await write(asset, preset: preset, to: url)
        }
    }

    private static func write(_ asset: AVAsset, preset: String, to url: URL) async throws {
        try? FileManager.default.removeItem(at: url)
        guard let s = AVAssetExportSession(asset: asset, presetName: preset) else { throw Failure.export("不支持的格式") }
        s.shouldOptimizeForNetworkUse = true
        do {
            try await s.export(to: url, as: .mp4)
        } catch {
            throw Failure.export(error.localizedDescription)
        }
    }
}
