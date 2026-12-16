import AVFoundation

enum AlbumMusic {
    static let fileName = "music.m4a"

    enum Failure: LocalizedError {
        case noSong
        case unreadable
        case oldRelay

        var errorDescription: String? {
            switch self {
            case .noSong: return "找不到配乐的音乐文件"
            case .unreadable: return "配乐的音乐文件无法读取"
            case .oldRelay: return "当前发布服务还不能收音乐图集的配乐，请更新发布服务"
            }
        }
    }

    /// The song from `start` to `end` (seconds; nil: its start, its end) into `url`, as AAC in M4A, held within the song
    /// as the 配乐 page holds it (`DraftBGM.albumRange`). Returns how long it plays.
    static func export(song: URL?, start: Double?, end: Double? = nil, to url: URL) async throws -> Double {
        guard let song, FileManager.default.fileExists(atPath: song.path) else { throw Failure.noSong }
        let asset = AVURLAsset(url: song)
        let length = (try? await asset.load(.duration))?.seconds ?? 0
        guard length.isFinite, length > 0.5 else { throw Failure.unreadable }
        let part = DraftBGM(start: start, end: end).albumRange(length: length)
        let from = part.start, to = part.end ?? length
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else { throw Failure.unreadable }
        session.timeRange = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 600),
                                        end: CMTime(seconds: to, preferredTimescale: 600))
        try? FileManager.default.removeItem(at: url)
        try await session.export(to: url, as: .m4a)
        return to - from
    }

    /// What the manifest says of it (`PublisherManifest.Album`).
    static func spec(title: String?, seconds: Double) -> [String: Any] {
        var a: [String: Any] = ["music": fileName, "seconds": (seconds * 10).rounded() / 10]
        if let title, !title.isEmpty { a["title"] = String(title.prefix(80)) }
        return a
    }
}
