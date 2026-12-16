import AVFoundation
import Photos
import SwiftUI

/// 设置 → 曲库: the folder linked, how many songs it has (on the phone / still in iCloud), linking another or none.
struct MusicLibraryRow: View {
    @ObservedObject private var library = MusicLibrary.shared
    @State private var picking = false

    var body: some View {
        Group {
            if let name = library.folderName {
                LabeledContent {
                    Text(count).foregroundStyle(.secondary)
                } label: {
                    Label(name, systemImage: "folder")
                }
                Button("更换曲库文件夹") { picking = true }
                    .accessibilityIdentifier("music-folder-change")
                Button("取消关联", role: .destructive) { library.forget() }
                    .accessibilityIdentifier("music-folder-forget")
            } else {
                Button { picking = true } label: { Label("关联曲库文件夹", systemImage: "folder.badge.plus") }
                    .accessibilityIdentifier("music-folder-link")
            }
        }
        .filePanel(isPresented: $picking, types: [.folder]) { urls in library.choose(urls[0]) }
        .task { if library.folderName != nil, library.songs.isEmpty { await library.refresh() } }
    }

    private var count: String {
        if library.loading { return "正在读取…" }
        let cloud = library.songs.filter(\.inCloud).count
        if library.songs.isEmpty { return "暂无音频文件" }
        return "\(library.songs.count) 首" + (cloud > 0 ? "（\(cloud) 首在 iCloud）" : "")
    }
}

@MainActor
final class MusicLibrary: ObservableObject {
    static let shared = MusicLibrary()

    struct Song: Identifiable, Hashable {
        var url: URL
        /// The sub-folder it is in (a group, like 「轻快」), "" at the top.
        var group: String
        /// Still only in iCloud.
        var inCloud: Bool
        var id: String { url.path }
        var title: String {
            var name = url.lastPathComponent
            // An iCloud placeholder: ".歌名.m4a.icloud".
            if name.hasPrefix("."), name.hasSuffix(".icloud") { name = String(name.dropFirst().dropLast(7)) }
            return (name as NSString).deletingPathExtension
        }
    }

    @Published private(set) var folderName: String?
    @Published private(set) var songs: [Song] = []
    @Published private(set) var loading = false
    /// A song added on the phone that could not be put into the folder, and why.
    @Published var keepFailure: String?

    private static let bookmarkKey = "pubflow.musicFolder"
    static let audioTypes: Set<String> = ["mp3", "m4a", "aac", "wav", "aif", "aiff", "flac", "caf", "mp4"]

    private init() {
        folderName = folder?.lastPathComponent
    }

    /// The folder picked, resolved from its bookmark.
    var folder: URL? {
        guard let data = UserDefaults.standard.data(forKey: Self.bookmarkKey) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale) else { return nil }
        if stale, url.startAccessingSecurityScopedResource() {
            defer { url.stopAccessingSecurityScopedResource() }
            if let fresh = try? url.bookmarkData() { UserDefaults.standard.set(fresh, forKey: Self.bookmarkKey) }
        }
        return url
    }

    func choose(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? url.bookmarkData() else { return }
        UserDefaults.standard.set(data, forKey: Self.bookmarkKey)
        folderName = url.lastPathComponent
        Task { await refresh() }
    }

    func forget() {
        UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
        folderName = nil
        songs = []
    }

    /// Lists the folder and its sub-folders (one level): every audio file, downloaded or not.
    func refresh() async {
        guard let root = folder else { songs = []; return }
        loading = true
        defer { loading = false }
        songs = await Task.detached(priority: .userInitiated) { () -> [Song] in
            let scoped = root.startAccessingSecurityScopedResource()
            defer { if scoped { root.stopAccessingSecurityScopedResource() } }
            let fm = FileManager.default
            func audio(in dir: URL, group: String) -> [Song] {
                let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [])) ?? []
                return files.compactMap { u -> Song? in
                    var name = u.lastPathComponent
                    let cloud = name.hasPrefix(".") && name.hasSuffix(".icloud")
                    if cloud { name = String(name.dropFirst().dropLast(7)) } else if name.hasPrefix(".") { return nil }
                    guard Self.audioTypes.contains((name as NSString).pathExtension.lowercased()) else { return nil }
                    return Song(url: u, group: group, inCloud: cloud)
                }
            }
            var out = audio(in: root, group: "")
            let subs = ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? [])
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            for d in subs { out += audio(in: d, group: d.lastPathComponent) }
            return out.sorted { ($0.group, $0.title) < ($1.group, $1.title) }
        }.value
    }

    func pickSong() async -> URL? {
        await pick().song
    }

    func pick() async -> (song: URL?, failed: Bool) {
        #if DEBUG
        if DemoSeed.enabled, ProcessInfo.processInfo.arguments.contains("-pfNoAutoSong") { return (nil, false) }
        #endif
        if let u = await pickOne() { return (u, false) }
        return (nil, !songs.isEmpty)
    }

    private func pickOne() async -> URL? {
        if folder != nil, songs.isEmpty { await refresh() }
        let ready = songs.filter { !$0.inCloud }, cloud = songs.filter(\.inCloud)
        if !ready.isEmpty {
            let keys = ready.map { "lib:" + $0.id }
            for _ in 0..<min(keys.count, 4) {
                guard let key = Self.next(in: keys), let s = ready.first(where: { "lib:" + $0.id == key }) else { break }
                if let u = try? await take(s) { return u }
            }
        }
        if ready.isEmpty, !cloud.isEmpty, let key = Self.next(in: cloud.map { "lib:" + $0.id }),
           let s = cloud.first(where: { "lib:" + $0.id == key }), let u = await fetch(s, within: 20) {
            return u
        }
        // Else the songs imported here before.
        let own = MusicStore.all()
        guard let key = Self.next(in: own.map { "own:" + $0.lastPathComponent }) else { return nil }
        return own.first { "own:" + $0.lastPathComponent == key }
    }

    /// `song` brought down from iCloud and copied in, or nil when it takes longer than `seconds` (the download goes on;
    /// a task group would wait for it, so whichever ends first answers).
    private func fetch(_ song: Song, within seconds: Double) async -> URL? {
        final class Once { var done = false }
        let once = Once()
        return await withCheckedContinuation { (c: CheckedContinuation<URL?, Never>) in
            Task { @MainActor in
                let u = try? await self.take(song)
                if !once.done { once.done = true; c.resume(returning: u) }
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(seconds))
                if !once.done { once.done = true; c.resume(returning: nil) }
            }
        }
    }

    private static let bagKey = "pubflow.music.bag", lastKey = "pubflow.music.last"

    /// The next of `keys` from the shuffled order kept on the phone, shuffled again once all came (never the one just
    /// before first).
    static func next(in keys: [String]) -> String? {
        guard !keys.isEmpty else { return nil }
        let d = UserDefaults.standard
        let known = Set(keys)
        var bag = (d.stringArray(forKey: bagKey) ?? []).filter(known.contains)
        if bag.isEmpty {
            bag = keys.shuffled()
            if bag.count > 1, bag.first == d.string(forKey: lastKey) { bag.swapAt(0, 1) }
        }
        let pick = bag.removeFirst()
        d.set(bag, forKey: bagKey)
        d.set(pick, forKey: lastKey)
        return pick
    }

    /// The song copied into the app's music folder (downloaded from iCloud first if it has to be).
    func take(_ song: Song) async throws -> URL {
        guard let root = folder else { throw BeatError.unreadable("没有选曲库文件夹") }
        return try await Task.detached(priority: .userInitiated) { () throws -> URL in
            let scoped = root.startAccessingSecurityScopedResource()
            defer { if scoped { root.stopAccessingSecurityScopedResource() } }
            var file = song.url
            if song.inCloud {
                // ".歌名.m4a.icloud" stands for "歌名.m4a" (newer iOS lists the real name and fetches it on reading).
                let real = String(song.url.lastPathComponent.dropFirst().dropLast(7))
                file = song.url.deletingLastPathComponent().appendingPathComponent(real)
                try? FileManager.default.startDownloadingUbiquitousItem(at: file)
            }
            // Reading through a coordinator waits for iCloud to bring the file down.
            var copied: URL?
            var failure: Error?
            var coordError: NSError?
            NSFileCoordinator().coordinate(readingItemAt: file, options: [], error: &coordError) { readable in
                do { copied = try MusicStore.importFile(readable) } catch { failure = error }
            }
            if let failure { throw failure }
            if let coordError { throw coordError }
            guard let copied else { throw BeatError.unreadable("音频未能从 iCloud 下载") }
            return copied
        }.value
    }

    /// A song added on the phone goes into the 曲库 folder too, so the Mac has it: not again when the folder holds the
    /// same song, under 「name 2」 when its name is taken by another; never over a file there. What kept it from being
    /// written shows (`keepFailure`).
    func keep(_ local: URL) {
        guard let root = folder else { return }
        keepFailure = nil
        Task {
            do {
                try await Task.detached(priority: .utility) { try Self.copy(local, into: root) }.value
            } catch {
                keepFailure = "「\((local.lastPathComponent as NSString).deletingPathExtension)」未能存入曲库：\(error.localizedDescription)"
            }
            await refresh()
        }
    }

    /// Copies `local` into folder `root` as `keep` says, the folder held for writing meanwhile (iCloud may be writing too).
    nonisolated static func copy(_ local: URL, into root: URL) throws {
        let scoped = root.startAccessingSecurityScopedResource()
        defer { if scoped { root.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let size = (try? fm.attributesOfItem(atPath: local.path)[.size] as? Int) ?? -1
        let id = MusicStore.digest(local)
        // The same song there already (same size, then same bytes), looked for before the folder is held, so reading a
        // file iCloud has not brought down yet does not hold up iCloud's own writing.
        let files = (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey], options: .skipsHiddenFiles)) ?? []
        if let id, files.contains(where: { (try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) == size && MusicStore.digest($0, fresh: true) == id }) {
            return
        }
        var failure: Error?
        var coordError: NSError?
        NSFileCoordinator().coordinate(writingItemAt: root, options: .forMerging, error: &coordError) { dir in
            // Only names here: a name is taken by a file, or by its stand-in while it is still in iCloud (「.名.icloud」).
            func taken(_ n: String) -> Bool {
                fm.fileExists(atPath: dir.appendingPathComponent(n).path) || fm.fileExists(atPath: dir.appendingPathComponent(".\(n).icloud").path)
            }
            let name = local.lastPathComponent
            let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
            var pick = name
            var i = 2
            while taken(pick) {
                pick = "\(stem) \(i).\(ext)"
                i += 1
            }
            do { try fm.copyItem(at: local, to: dir.appendingPathComponent(pick)) } catch { failure = error }
        }
        if let failure { throw failure }
        if let coordError { throw coordError }
    }

    /// The sound of a video in Photos as an m4a in the app's music folder (从视频提取音频).
    static func extractAudio(fromVideo id: String) async throws -> URL {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
            throw BeatError.unreadable("未找到该视频")
        }
        let opts = PHVideoRequestOptions()
        opts.isNetworkAccessAllowed = true
        opts.version = .current
        let av: AVAsset? = await withCheckedContinuation { c in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: opts) { a, _, _ in c.resume(returning: a) }
        }
        guard let av, let track = try await av.loadTracks(withMediaType: .audio).first else { throw BeatError.noAudio }
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy-MM-dd HHmm"
        let stem = "视频音频 " + f.string(from: asset.creationDate ?? Date())
        if let before = taken(stem, length: try await track.load(.timeRange).duration.seconds) { return before }
        // Written aside, then brought in like any file.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let out = tmp.appendingPathComponent(stem).appendingPathExtension("m4a")
        guard let s = AVAssetExportSession(asset: av, presetName: AVAssetExportPresetAppleM4A) else { throw BeatError.unreadable("无法从该视频导出音频") }
        try await s.export(to: out, as: .m4a)
        return try MusicStore.importFile(out)
    }

    private static func taken(_ stem: String, length: Double) -> URL? {
        guard let u = MusicStore.all().first(where: { MusicStore.isVideoSound($0, stem, length: length) }) else { return nil }
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: u.path)
        return u
    }
}
