import UIKit

/// Finished cuts are shared by the editor and publisher, with a separate file for each resolution.
@MainActor
final class VideoMaker: ObservableObject {
    static let shared = VideoMaker()

    @Published private(set) var progress: [UUID: VideoProgress] = [:]
    /// Cuts made, newest last, a few per 发布稿 (`keep`): 发布 and 导出 at other settings or 清晰度 each find theirs.
    private var done: [UUID: [(key: String, url: URL, used: Date)]] = [:]
    private var running: [UUID: [String: (id: UUID, resolution: VideoResolution, task: Task<URL, Error>)]] = [:]
    /// The cut last started per 发布稿, whose progress shows.
    private var latest: [UUID: UUID] = [:]
    private var exports: [UUID: String] = [:]
    private var holds: [URL: Int] = [:]
    private static let keep = 4

    // An upload can still be active between two encoded files. A cancellation in that interval
    // must also stop it from starting the next resolution.
    private var uploads: [UUID: Set<UUID>] = [:]
    private let makeFrames: (VideoSource, VideoEdit, CGSize) -> VideoFrames

    init(makeFrames: @escaping (VideoSource, VideoEdit, CGSize) -> VideoFrames = { source, edit, size in
        VideoFrames(size: size, keep: 8, place: source.place(edit))
    }) {
        self.makeFrames = makeFrames
    }

    private static var active = 0

    static func key(edit: VideoEdit, source: VideoSource, song: URL?, photos: String = "",
                    resolution: VideoResolution? = nil) -> String {
        let quality = resolution ?? edit.resolution ?? .p1080
        // An explicitly empty slide list and the legacy nil list have different timelines.
        var parts = [edit.cacheKey, edit.slides == nil ? "legacy" : "slides", quality.rawValue, source.key, photos]
        if let song { parts.append(MusicStore.digest(song) ?? song.lastPathComponent) }
        return parts.joined(separator: "§")
    }

    func ready(_ owner: UUID, key: String) -> URL? {
        guard var list = done[owner], let k = list.lastIndex(where: { $0.key == key }),
              FileManager.default.fileExists(atPath: list[k].url.path) else { return nil }
        var d = list.remove(at: k)
        d.used = Date()
        list.append(d)
        done[owner] = list
        return d.url
    }

    func make(owner: UUID, edit: VideoEdit, source: VideoSource) async throws -> URL {
        try await make(owner: owner, edit: edit, source: source, resolution: edit.resolution ?? .p1080)
    }

    func make(owner: UUID, edit: VideoEdit, source: VideoSource, resolution: VideoResolution) async throws -> URL {
        if Task.isCancelled { throw VideoError.cancelled }
        if edit.songMissing { throw VideoError.songMissing(edit.songTitle ?? "") }
        let song = edit.songURL
        let key = Self.key(edit: edit, source: source, song: song, photos: source.photoVersions(), resolution: resolution)
        if let url = ready(owner, key: key) { return url }
        if let r = running[owner]?[key], !r.task.isCancelled { return try await r.task.value }
        let id = UUID()
        if Self.active == 0 { ScreenAwake.hold("video", true) }
        Self.active += 1
        let task = Task<URL, Error> {
            defer {
                Self.active -= 1
                if Self.active == 0 { ScreenAwake.hold("video", false) }
                if running[owner]?[key]?.id == id { running[owner]?[key] = nil }
                if running[owner]?.isEmpty == true { running[owner] = nil }
                if latest[owner] == id {
                    latest[owner] = nil
                    progress[owner] = nil
                }
            }
            var beat: BeatInfo?
            if let song { beat = try await VideoExport.interruptible { await BeatCache.info(song) } }
            if Task.isCancelled { throw VideoError.cancelled }
            let timeline = VideoTimeline.make(ids: source.ids, edit: edit, beat: beat)
            let frames = makeFrames(source, edit, edit.canvas(resolution))
            let renderer = VideoRenderer(timeline: timeline, look: edit.look, frames: frames)
            let url = try await VideoExport.run(renderer: renderer, song: song, songStart: timeline.songStart,
                                                volume: edit.volume, fadeOut: edit.fadeOut, bitRate: resolution.bitRate) { p in
                Task { @MainActor in
                    if self.latest[owner] == id, self.progress[owner]?.fraction ?? 0 <= p.fraction {
                        self.progress[owner] = p
                    }
                }
            }
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: url)
                throw VideoError.cancelled
            }
            // Kept with the few before it; older ones leave the list, and their files go unless used lately (one handed
            // out within half an hour may still be uploading or being saved; the system clears temporary files later).
            var list = (done[owner] ?? []).filter { $0.key != key }
            list.append((key, url, Date()))
            while list.count > Self.keep {
                let old = list.removeFirst()
                if (holds[old.url] ?? 0) == 0 { try? FileManager.default.removeItem(at: old.url) }
            }
            done[owner] = list
            return url
        }
        running[owner, default: [:]][key] = (id, resolution, task)
        latest[owner] = id
        progress[owner] = VideoProgress(stage: .preparing, fraction: 0)
        return try await task.value
    }

    func makeForUpload(owner: UUID, edit: VideoEdit, source: VideoSource, resolution: VideoResolution,
                       maxBytes: Int = Clip.maxBytes) async throws -> (url: URL, resolution: VideoResolution) {
        let request = UUID()
        uploads[owner, default: []].insert(request)
        defer {
            uploads[owner]?.remove(request)
            if uploads[owner]?.isEmpty == true { uploads[owner] = nil }
        }
        var quality = resolution
        while true {
            let url = try await make(owner: owner, edit: edit, source: source, resolution: quality)
            guard uploads[owner]?.contains(request) == true, !Task.isCancelled else { throw VideoError.cancelled }
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard let bytes = attributes[.size] as? Int else { throw VideoError.writer("无法读取视频大小") }
            if bytes <= maxBytes { return (url, quality) }
            guard let lower = quality.lower else { throw VideoError.tooBig(bytes) }
            quality = lower
        }
    }

    /// `url` is being used (uploaded, saved, shared): kept until `release`.
    func hold(_ url: URL) { holds[url, default: 0] += 1 }

    func release(_ url: URL) {
        let n = (holds[url] ?? 1) - 1
        holds[url] = n > 0 ? n : nil
    }

    /// 导出 asks for this cut: the one 取消导出 stops.
    func noteExport(_ owner: UUID, edit: VideoEdit, source: VideoSource, resolution: VideoResolution) {
        exports[owner] = Self.key(edit: edit, source: source, song: edit.songURL, photos: source.photoVersions(), resolution: resolution)
    }

    /// The cut 导出 asked for is being made.
    func exporting(_ owner: UUID) -> Bool {
        guard let key = exports[owner] else { return false }
        return running[owner]?[key] != nil
    }

    /// Stops the cut 导出 asked for (not another the 发布稿 is having made; a 发布 waiting on this very cut stops with it).
    func cancelExport(_ owner: UUID) {
        guard let key = exports[owner] else { return }
        running[owner]?[key]?.task.cancel()
    }

    /// The cut already made for these settings at `resolution`, if there is one.
    func ready(_ owner: UUID, edit: VideoEdit, source: VideoSource, resolution: VideoResolution) -> URL? {
        ready(owner, key: Self.key(edit: edit, source: source, song: edit.songURL, photos: source.photoVersions(), resolution: resolution))
    }

    /// Stops every cut of the 发布稿.
    func cancel(_ owner: UUID) {
        uploads[owner] = nil
        for r in (running[owner] ?? [:]).values { r.task.cancel() }
    }

}
