import Photos
import UIKit
import UniformTypeIdentifiers

@MainActor
enum AlbumSaver {
    static let album = "OneFlow"

    struct Outcome {
        var saved = 0
        /// Of `saved` (the Mac's 导出): untouched photos and videos copied as their originals.
        var originals = 0
        /// Untouched photos outside a collection: already in the library.
        var skipped = 0
        var failed = 0
        /// Another device's originals could not be had: why, and nothing was saved.
        var why: String?
    }

    /// `styles`: each photo's style in the post being saved (its place in `items` numbers the 135 edge print; `indices`,
    /// when `items` are only some of the post's, gives each one's place in the post).
    /// `project`: another device's (跨设备项目): the originals are fetched from that device first, but those in `sources`
    /// (fetched already, by photo).
    static func save(_ items: [PItem], styles: [String: FrameStyle]?, indices: [Int]? = nil, store: Store,
                     library: PhotoLibrary, folder: URL? = nil, reveal: Bool = true,
                     project: Project? = nil, sources: [String: URL] = [:]) async -> Outcome {
        var out = Outcome()
        // Each picture goes to a file as soon as it is made: full-size pictures are not all held in memory.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pubflow-album-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var sources = sources
        // Another device's photos are not in this library: each one is saved, untouched too.
        let remote = project?.isRemote == true
        if let project, remote {
            let need = items.filter { sources[$0.id] == nil }
            if !need.isEmpty {
                let got = await SpaceSync.shared.originals(need, in: project, to: dir.appendingPathComponent("originals", isDirectory: true))
                if let why = got.error {
                    out.failed = need.count
                    out.why = why
                    return out
                }
                sources.merge(got.files) { a, _ in a }
            }
        }
        var files: [URL] = []
        /// Each file's photo, by its place in `items`.
        var made: [Int] = []
        let sig = store.settings.signature
        struct Job: Sendable {
            let order: Int
            let item: PItem
            let style: FrameStyle?
            let place: Int
            let url: URL
            let isFile: Bool
            let fileURL: URL?
            let asset: PHAsset?
            let cachedInfo: PhotoInfo?
        }
        var jobs: [Job] = []
        jobs.reserveCapacity(items.count)
        /// The Mac's 导出: untouched photos and videos, copied as they are.
        var originals: [(order: Int, file: URL?, asset: PHAsset?)] = []
        for (i, it) in items.enumerated() {
            let style = styles?[it.id]
            let original = folder != nil && style == nil && (!it.isEdited || it.isVideo)
            if style == nil, !it.isEdited, !original, !remote {
                out.skipped += 1
                continue
            }
            let source = sources[it.id]
            let isFile = source != nil || PhotoFiles.isFile(it.id)
            let fileURL = source ?? (isFile ? PhotoFiles.shared.url(for: it.id) : nil)
            let asset = isFile ? nil : library.asset(it.id)
            if (isFile && fileURL == nil) || (!isFile && asset == nil) {
                out.failed += 1
                continue
            }
            if original {
                originals.append((i, fileURL, asset))
                continue
            }
            let place = indices.flatMap { i < $0.count ? $0[i] : nil } ?? i
            let url = dir.appendingPathComponent(String(format: "%03d.jpg", i))
            jobs.append(Job(order: i, item: it, style: style, place: place, url: url, isFile: isFile,
                            fileURL: fileURL, asset: asset, cachedInfo: PhotoInfoCache.shared.cached(it.id)))
        }

        #if targetEnvironment(macCatalyst)
        let concurrency = 4
        #else
        let concurrency = 3
        #endif
        var rendered: [Int: URL] = [:]
        var failedCount = 0
        await withTaskGroup(of: (Int, URL?).self) { group in
            var next = 0
            func submit(_ job: Job) {
                group.addTask(priority: .userInitiated) {
                    let maxPx = Output.fullPixel(w: job.item.w, h: job.item.h, limit: .album)
                    let loaded: (SourcePhoto, PhotoInfo)?
                    if job.isFile, let u = job.fileURL {
                        loaded = PhotoSource.load(file: u, maxPixel: maxPx)
                    } else if let a = job.asset {
                        loaded = await PhotoSource.loadWithInfo(a, maxPixel: maxPx)
                    } else {
                        loaded = nil
                    }
                    guard let (src, rawInfo) = loaded else { return (job.order, nil) }
                    let ok: Bool
                    if let style = job.style {
                        var info = job.cachedInfo ?? rawInfo.merged(with: job.item)
                        if style.show.location, style.manual.location.trimmingCharacters(in: .whitespaces).isEmpty,
                           info.place == nil, let la = info.lat, let lo = info.lon {
                            info.place = await PhotoInfoCache.shared.place(la, lo)
                        }
                        let finalInfo = Output.info(info, index: job.place)
                        ok = Output.write(Output.renderFull(src, item: job.item, style: style, info: finalInfo, aspect: .original, signature: sig, limit: .album),
                                          to: job.url, quality: 0.97)
                    } else {
                        let long = CGFloat(max(src.image.width, src.image.height))
                        ok = Output.write(Edits.render(src, item: job.item, outLong: long), to: job.url, quality: 0.97)
                    }
                    return (job.order, ok ? job.url : nil)
                }
            }
            while next < min(concurrency, jobs.count) {
                submit(jobs[next])
                next += 1
            }
            for await (order, url) in group {
                if let url { rendered[order] = url } else { failedCount += 1 }
                if next < jobs.count {
                    submit(jobs[next])
                    next += 1
                }
            }
        }
        out.failed += failedCount
        for job in jobs {
            if let u = rendered[job.order] {
                files.append(u)
                made.append(job.order)
            }
        }
        if let folder {
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            for o in originals {
                let ok: Bool
                if let u = o.file {
                    ok = copyOriginal(u, to: folder)
                } else if let a = o.asset {
                    ok = await writeOriginal(a, to: folder, scratch: dir.appendingPathComponent("o\(o.order)", isDirectory: true))
                } else {
                    ok = false
                }
                if ok { out.saved += 1; out.originals += 1 } else { out.failed += 1 }
            }
            for (n, file) in files.enumerated() {
                let to = freeName(in: folder, for: items[made[n]], at: made[n])
                do { try FileManager.default.moveItem(at: file, to: to); out.saved += 1 } catch { out.failed += 1 }
            }
            if out.saved > 0, reveal { await UIApplication.shared.open(folder) }
            return out
        }
        guard !files.isEmpty else { return out }
        do {
            out.saved = try await library.save(files: files, album: album).count
            out.failed += files.count - out.saved
        } catch {
            out.failed += files.count
        }
        return out
    }

    /// An exported picture's name: the photo file's own name with 「-OneFlow」, else 「OneFlow-001」; never one already
    /// there (「-2」, 「-3」 … after it).
    private static func freeName(in folder: URL, for item: PItem, at n: Int) -> URL {
        let own = (PhotoFiles.isFile(item.id) ? PhotoFiles.shared.url(for: item.id) : nil)?.deletingPathExtension().lastPathComponent
        return freeName(in: folder, base: own.map { $0 + "-OneFlow" } ?? String(format: "OneFlow-%03d", n + 1), ext: "jpg")
    }

    #if targetEnvironment(macCatalyst)
    /// A photo dragged out of a grid to the Finder (as from 「照片」): the file 导出到文件夹… would write, made when it is
    /// dropped (an edited photo rendered then, an untouched one or a video its original).
    static func dragItem(_ it: PItem, store: Store, library: PhotoLibrary) -> NSItemProvider {
        let p = NSItemProvider()
        var type = UTType.jpeg
        // With its extension, as the file is named (the Finder would otherwise add the type's own: 「.JPG」 → 「.jpeg」).
        var name = "OneFlow-001.jpg"
        let file = PhotoFiles.isFile(it.id) ? PhotoFiles.shared.url(for: it.id) : nil
        if it.isEdited && !it.isVideo {
            if let file { name = file.deletingPathExtension().lastPathComponent + "-OneFlow.jpg" }
        } else if let file {
            type = UTType(filenameExtension: file.pathExtension) ?? .data
            name = file.lastPathComponent
        } else if let a = library.asset(it.id) {
            let all = PHAssetResource.assetResources(for: a)
            if let r = all.first(where: { $0.type == .photo || $0.type == .video }) ?? all.first {
                type = UTType(r.uniformTypeIdentifier) ?? .data
                name = r.originalFilename
            }
        }
        p.suggestedName = name
        p.registerFileRepresentation(forTypeIdentifier: type.identifier, fileOptions: [], visibility: .all) { done in
            Task { @MainActor in
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pubflow-drag-\(UUID().uuidString)", isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                _ = await save([it], styles: nil, store: store, library: library, folder: dir, reveal: false)
                let made = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?.first
                done(made, false, made == nil ? CocoaError(.fileNoSuchFile) : nil)
            }
            return nil
        }
        return p
    }
    #endif

    /// A photo or video file of the disk, copied into `folder` under its own name (「-2」 … when one is there).
    private static func copyOriginal(_ file: URL, to folder: URL) -> Bool {
        let to = freeName(in: folder, base: file.deletingPathExtension().lastPathComponent, ext: file.pathExtension)
        return (try? FileManager.default.copyItem(at: file, to: to)) != nil
    }

    /// A library photo's or video's original data (as it was taken, not Photos' edit of it), under its own name.
    private static func writeOriginal(_ a: PHAsset, to folder: URL, scratch: URL) async -> Bool {
        let all = PHAssetResource.assetResources(for: a)
        let kinds: [PHAssetResourceType] = a.mediaType == .video ? [.video, .fullSizeVideo] : [.photo, .fullSizePhoto]
        guard let r = kinds.lazy.compactMap({ k in all.first { $0.type == k } }).first ?? all.first else { return false }
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let tmp = scratch.appendingPathComponent(r.originalFilename)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        let written: Bool = await withCheckedContinuation { c in
            PHAssetResourceManager.default().writeData(for: r, toFile: tmp, options: options) { error in c.resume(returning: error == nil) }
        }
        guard written else { return false }
        let to = freeName(in: folder, base: tmp.deletingPathExtension().lastPathComponent, ext: tmp.pathExtension)
        return (try? FileManager.default.moveItem(at: tmp, to: to)) != nil
    }

    private static func freeName(in folder: URL, base: String, ext: String) -> URL {
        var url = folder.appendingPathComponent(base).appendingPathExtension(ext)
        var k = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(base)-\(k)").appendingPathExtension(ext)
            k += 1
        }
        return url
    }

    /// The Mac's 导出到文件夹… of a finished file (a 音乐视频): a copy in `folder` named `base` (never over one there), the
    /// folder shown in the Finder.
    static func export(file: URL, named base: String, to folder: URL) throws {
        let scoped = folder.startAccessingSecurityScopedResource()
        defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
        try FileManager.default.copyItem(at: file, to: freeName(in: folder, base: base, ext: file.pathExtension))
        UIApplication.shared.open(folder)
    }

    static func message(_ o: Outcome, folder: URL) -> String {
        var parts: [String] = []
        if o.saved > 0 {
            let edited = o.saved - o.originals
            let how = o.originals == 0 ? "" : edited == 0 ? "（原片）" : "（\(edited) 张成片、\(o.originals) 张原片）"
            parts.append("\(o.saved) 张已导出到「\(folder.lastPathComponent)」" + how)
        }
        if o.skipped > 0 { parts.append("\(o.skipped) 张未编辑，原图就在原来的文件夹里") }
        if o.failed > 0 { parts.append("\(o.failed) 张导出失败（" + (o.why ?? "原图找不到，或文件夹不能写入") + "）") }
        return parts.isEmpty ? "没有需要导出的照片" : parts.joined(separator: "；")
    }

    static func message(_ o: Outcome) -> String {
        var parts: [String] = []
        if o.saved > 0 { parts.append("\(o.saved) 张已存入相簿「\(album)」") }
        if o.skipped > 0 { parts.append("\(o.skipped) 张未编辑，原图已在系统相册中") }
        if o.failed > 0 { parts.append("\(o.failed) 张存入失败（" + (o.why ?? "可能尚未从 iCloud 下载，或没有照片访问权限") + "）") }
        return parts.isEmpty ? "没有需要存入的照片" : parts.joined(separator: "；")
    }
}
