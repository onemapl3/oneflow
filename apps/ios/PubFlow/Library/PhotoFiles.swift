import Foundation
import AVFoundation
import ImageIO
import Photos
import UniformTypeIdentifiers

final class PhotoFiles: @unchecked Sendable {
    static let prefix = "file:"
    static let shared: PhotoFiles = {
        var name = "PubFlow"
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-pfScratchStore") { name = "PubFlowScratch" }
        #endif
        return PhotoFiles(dir: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(name, isDirectory: true))
    }()

    struct Ref: Codable, Equatable {
        var path: String
        /// A bookmark of the file, to find it again where it went (a volume renamed, a file moved inside it).
        /// For large folder imports, the parent folder holds one shared bookmark in `folders.json` instead.
        var bookmark: Data?
        var size: Int64
        var mtime: Double
    }

    struct ScannedFile: Sendable {
        let url: URL
        let path: String
        let size: Int64
        let mtime: Double
        let date: Date?
        let isVideo: Bool
    }

    /// The kinds of picture read from a folder. Raw files are read through the system's own decoders.
    static let extensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "webp", "dng", "raf", "arw", "cr2", "cr3",
                                          "nef", "orf", "rw2"]
    /// Videos taken the same way (a 发布稿 of one video goes out as it is).
    static let videoExtensions: Set<String> = ["mov", "mp4", "m4v"]
    static let allExtensions: Set<String> = extensions.union(videoExtensions)
    static func isVideoFile(_ url: URL) -> Bool { videoExtensions.contains(url.pathExtension.lowercased()) }

    private let lock = NSLock()
    private var refs: [String: Ref] = [:]
    private var byPath: [String: String] = [:]
    /// Folder-level bookmarks (`folders.json`): one bookmark per imported root folder instead of thousands per file.
    private var folders: [String: Data] = [:]
    /// Active security-scoped URLs retained for the session (e.g. removable SD cards chosen via fileImporter).
    private var scopedURLs: [String: URL] = [:]
    private let file: URL
    private let foldersFile: URL
    private let saveQueue = DispatchQueue(label: "pubflow.photofiles.save", qos: .utility)
    private var savePending = false

    init(dir: URL) {
        file = dir.appendingPathComponent("files.json")
        foldersFile = dir.appendingPathComponent("folders.json")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let d = try? Data(contentsOf: file), let r = try? JSONDecoder().decode([String: Ref].self, from: d) {
            refs = r
            byPath.reserveCapacity(r.count)
            for (id, ref) in r { byPath[ref.path] = id }
        }
        if let d = try? Data(contentsOf: foldersFile), let f = try? JSONDecoder().decode([String: Data].self, from: d) {
            folders = f
        }
    }

    static func isFile(_ id: String) -> Bool { id.hasPrefix(prefix) }

    /// Retains security-scoped access for user-chosen folders/files (such as removable volumes / SD cards)
    /// so subsequent thumbnail and photo reads keep working after `FileImport.add` returns.
    func retainAccess(_ urls: [URL]) {
        var started: [(String, URL)] = []
        for u in urls {
            let key = u.standardizedFileURL.path
            lock.lock()
            let already = scopedURLs[key] != nil
            lock.unlock()
            if !already, u.startAccessingSecurityScopedResource() {
                started.append((key, u))
            }
        }
        guard !started.isEmpty else { return }
        lock.lock()
        for (k, u) in started { scopedURLs[k] = u }
        lock.unlock()
    }

    // MARK: finding files

    /// The pictures in `urls` (files, or folders searched all the way down), in the order of their names.
    static func pictures(in urls: [URL]) -> [URL] {
        scanPictures(in: urls).map(\.url)
    }

    private static let packageExtensions: Set<String> = ["app", "bundle", "framework", "photoslibrary", "photolibrary", "pkg", "xcodeproj", "xcworkspace", "cocatalog", "lrcat"]

    /// Fast natural string compare over contiguous UTF-8 bytes (avoids ICU collation & Swift index overhead in Debug).
    private static func naturalLess(_ a: String, _ b: String) -> Bool {
        var sa = a, sb = b
        return sa.withUTF8 { ab in
            sb.withUTF8 { bb in
                let na = ab.count, nb = bb.count
                var i = 0, j = 0
                while i < na && j < nb {
                    let ca = ab[i], cb = bb[j]
                    if ca >= 48 && ca <= 57 && cb >= 48 && cb <= 57 {
                        let i0 = i, j0 = j
                        while i < na && ab[i] == 48 { i += 1 }
                        while j < nb && bb[j] == 48 { j += 1 }
                        let id0 = i, jd0 = j
                        while i < na && ab[i] >= 48 && ab[i] <= 57 { i += 1 }
                        while j < nb && bb[j] >= 48 && bb[j] <= 57 { j += 1 }
                        let lenA = i - id0, lenB = j - jd0
                        if lenA != lenB { return lenA < lenB }
                        var p = id0, q = jd0
                        while p < i {
                            if ab[p] != bb[q] { return ab[p] < bb[q] }
                            p += 1; q += 1
                        }
                        let rawA = i - i0, rawB = j - j0
                        if rawA != rawB { return rawA < rawB }
                    } else {
                        let la = (ca >= 65 && ca <= 90) ? ca &+ 32 : ca
                        let lb = (cb >= 65 && cb <= 90) ? cb &+ 32 : cb
                        if la != lb { return la < lb }
                        i += 1; j += 1
                    }
                }
                if i != na || j != nb { return i == na }
                return a < b
            }
        }
    }

    /// Scans `urls` via POSIX `opendir`/`readdir` + `stat`, avoiding Foundation `URL`/`URLResourceValues` overhead (~20x faster).
    static func scanPictures(in urls: [URL]) -> [ScannedFile] {
        var out: [ScannedFile] = []
        var st = stat()
        for raw in urls {
            let root = raw.standardizedFileURL.path
            guard stat(root, &st) == 0 else { continue }
            if (st.st_mode & S_IFMT) == S_IFDIR {
                var inside: [(rel: String, file: ScannedFile)] = []
                inside.reserveCapacity(512)
                func walk(_ dir: String, relPrefix: String) {
                    guard let d = opendir(dir) else { return }
                    defer { closedir(d) }
                    var lst = stat()
                    while let entry = readdir(d) {
                        let nameLen = Int(entry.pointee.d_namlen)
                        guard nameLen > 0 else { continue }
                        let name: String = withUnsafePointer(to: entry.pointee.d_name) { ptr in
                            ptr.withMemoryRebound(to: CChar.self, capacity: nameLen + 1) { cstr in
                                if cstr[0] == 46 { return "" } // skip hidden files & . ..
                                return String(cString: cstr)
                            }
                        }
                        if name.isEmpty { continue }
                        let full = dir == "/" ? "/" + name : dir + "/" + name
                        let rel = relPrefix.isEmpty ? name : relPrefix + "/" + name
                        var dtype = Int32(entry.pointee.d_type)
                        if dtype == DT_UNKNOWN || dtype == DT_LNK {
                            guard stat(full, &lst) == 0 else { continue }
                            if (lst.st_mode & S_IFMT) == S_IFDIR { dtype = DT_DIR }
                            else if (lst.st_mode & S_IFMT) == S_IFREG { dtype = DT_REG }
                            else { continue }
                        }
                        if dtype == DT_DIR {
                            if let dot = name.lastIndex(of: ".") {
                                let ext = name[name.index(after: dot)...].lowercased()
                                if packageExtensions.contains(ext) { continue }
                            }
                            walk(full, relPrefix: rel)
                        } else if dtype == DT_REG {
                            guard let dot = name.lastIndex(of: ".") else { continue }
                            let ext = name[name.index(after: dot)...].lowercased()
                            guard allExtensions.contains(ext) else { continue }
                            guard stat(full, &lst) == 0 else { continue }
                            let mtime = Double(lst.st_mtimespec.tv_sec) + Double(lst.st_mtimespec.tv_nsec) * 1e-9
                            let btime = Double(lst.st_birthtimespec.tv_sec) + Double(lst.st_birthtimespec.tv_nsec) * 1e-9
                            let ts = btime > 0 && btime < mtime ? btime : mtime
                            let sf = ScannedFile(url: URL(fileURLWithPath: full), path: full,
                                                 size: Int64(lst.st_size), mtime: mtime,
                                                 date: ts > 0 ? Date(timeIntervalSince1970: ts) : nil,
                                                 isVideo: videoExtensions.contains(ext))
                            inside.append((rel, sf))
                        }
                    }
                }
                walk(root, relPrefix: "")
                inside.sort { naturalLess($0.rel, $1.rel) }
                out.reserveCapacity(out.count + inside.count)
                for item in inside { out.append(item.file) }
            } else if (st.st_mode & S_IFMT) == S_IFREG {
                let name = (root as NSString).lastPathComponent
                guard let dot = name.lastIndex(of: ".") else { continue }
                let ext = name[name.index(after: dot)...].lowercased()
                guard allExtensions.contains(ext) else { continue }
                let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) * 1e-9
                let btime = Double(st.st_birthtimespec.tv_sec) + Double(st.st_birthtimespec.tv_nsec) * 1e-9
                let ts = btime > 0 && btime < mtime ? btime : mtime
                out.append(ScannedFile(url: URL(fileURLWithPath: root), path: root,
                                       size: Int64(st.st_size), mtime: mtime,
                                       date: ts > 0 ? Date(timeIntervalSince1970: ts) : nil,
                                       isVideo: videoExtensions.contains(ext)))
            }
        }
        return out
    }

    // MARK: the book

    /// Fast O(1) path lookup with zero filesystem syscalls (for hot paths like thumbnail decoding).
    func fastURL(for id: String) -> URL? {
        lock.lock()
        let path = refs[id]?.path
        lock.unlock()
        return path.map { URL(fileURLWithPath: $0) }
    }

    /// Fast O(1) cached metadata lookup for disk thumbnail cache keys (zero syscalls).
    func meta(for id: String) -> (path: String, size: Int64, mtime: Double)? {
        lock.lock()
        let ref = refs[id]
        lock.unlock()
        guard let ref else { return nil }
        return (ref.path, ref.size, ref.mtime)
    }

    /// Where the photo is now. nil: the file is gone (moved without a bookmark to follow, deleted, the disk unplugged).
    func url(for id: String) -> URL? {
        lock.lock()
        guard let ref = refs[id] else { lock.unlock(); return nil }
        let path = ref.path
        lock.unlock()
        if FileManager.default.fileExists(atPath: path) { return URL(fileURLWithPath: path) }
        return resolveMoved(for: id)
    }

    /// Attempts to relocate a missing file via its own bookmark or a parent folder bookmark in `folders.json`.
    func resolveMoved(for id: String) -> URL? {
        lock.lock()
        guard let ref = refs[id] else { lock.unlock(); return nil }
        let path = ref.path
        let bookmark = ref.bookmark
        let matchingFolder: (prefix: String, data: Data)? = folders
            .filter { path.hasPrefix($0.key.hasSuffix("/") ? $0.key : $0.key + "/") }
            .max(by: { $0.key.count < $1.key.count })
            .map { ($0.key, $0.value) }
        lock.unlock()

        if FileManager.default.fileExists(atPath: path) { return URL(fileURLWithPath: path) }

        if let data = bookmark {
            var stale = false
            if let found = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale),
               FileManager.default.fileExists(atPath: found.path) {
                lock.lock()
                byPath[path] = nil
                refs[id]?.path = found.path
                byPath[found.path] = id
                scheduleSaveLocked()
                lock.unlock()
                return found
            }
        }

        if let folder = matchingFolder {
            var stale = false
            if let movedDir = try? URL(resolvingBookmarkData: folder.data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) {
                _ = movedDir.startAccessingSecurityScopedResource()
                let oldPrefix = folder.prefix.hasSuffix("/") ? folder.prefix : folder.prefix + "/"
                let newPrefix = movedDir.path.hasSuffix("/") ? movedDir.path : movedDir.path + "/"
                let rel = String(path.dropFirst(oldPrefix.count))
                let candidate = newPrefix + rel
                if FileManager.default.fileExists(atPath: candidate) {
                    // Relocate every photo under this moved folder in one shot.
                    lock.lock()
                    scopedURLs[movedDir.path] = movedDir
                    folders.removeValue(forKey: folder.prefix)
                    folders[movedDir.path] = (try? movedDir.bookmarkData()) ?? folder.data
                    for (k, r) in refs where r.path.hasPrefix(oldPrefix) {
                        let updated = newPrefix + String(r.path.dropFirst(oldPrefix.count))
                        byPath[r.path] = nil
                        refs[k]?.path = updated
                        byPath[updated] = k
                    }
                    scheduleSaveLocked()
                    lock.unlock()
                    return URL(fileURLWithPath: candidate)
                }
            }
        }
        return nil
    }

    func exists(_ id: String) -> Bool { url(for: id) != nil }

    /// When the file was last written: a picture exported again from Lightroom reads as a new one in the caches.
    func version(_ id: String) -> String {
        guard let u = url(for: id),
              let m = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { return "-" }
        return String(format: "%.3f", m.timeIntervalSince1970)
    }

    /// Points a photo at another file (找回: the file was moved or renamed).
    func move(_ id: String, to url: URL) {
        let bookmark = try? url.bookmarkData()
        lock.lock()
        guard var ref = refs[id] else { lock.unlock(); return }
        byPath[ref.path] = nil
        ref.path = url.path
        ref.bookmark = bookmark
        refs[id] = ref
        byPath[ref.path] = id
        scheduleSaveLocked()
        lock.unlock()
    }

    /// Threshold above which `add` uses instant registration + background EXIF enrichment instead of blocking on every file header.
    static let instantThreshold = 32

    /// Adds the pictures as photos for a project (the same file twice is the same photo).
    /// Small batches (<= 32) read full EXIF/dimensions in parallel immediately; large folders register in milliseconds
    /// and populate exact EXIF dimensions/dates/GPS in the background so the first screen opens at once.
    func add(_ urls: [URL], roots: [URL] = []) -> [PItem] {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .creationDateKey]
        if urls.count <= Self.instantThreshold {
            let scanned = urls.map { u -> ScannedFile in
                let rv = try? u.resourceValues(forKeys: keys)
                return ScannedFile(url: u, path: u.standardizedFileURL.path,
                                   size: Int64(rv?.fileSize ?? 0),
                                   mtime: rv?.contentModificationDate?.timeIntervalSince1970 ?? 0,
                                   date: rv?.creationDate ?? rv?.contentModificationDate,
                                   isVideo: Self.isVideoFile(u))
            }
            return addScanned(scanned, roots: roots)
        }
        // Large URL list without pre-fetched attributes: stat in parallel.
        var scanned = Array<ScannedFile?>(repeating: nil, count: urls.count)
        let box = UnsafeMutableBufferPointer<ScannedFile?>.allocate(capacity: urls.count)
        box.initialize(repeating: nil)
        defer { box.deinitialize(); box.deallocate() }
        DispatchQueue.concurrentPerform(iterations: urls.count) { i in
            let u = urls[i]
            let rv = try? u.resourceValues(forKeys: keys)
            box[i] = ScannedFile(url: u, path: u.standardizedFileURL.path,
                                 size: Int64(rv?.fileSize ?? 0),
                                 mtime: rv?.contentModificationDate?.timeIntervalSince1970 ?? 0,
                                 date: rv?.creationDate ?? rv?.contentModificationDate,
                                 isVideo: Self.isVideoFile(u))
        }
        scanned = Array(box)
        return addScanned(scanned.compactMap { $0 }, roots: roots)
    }

    /// Fast batch registration from pre-scanned files (0 extra syscalls, 1 lock acquisition, 1 bookmark per folder).
    func addScanned(_ files: [ScannedFile], roots: [URL] = []) -> [PItem] {
        var unique: [ScannedFile] = []
        unique.reserveCapacity(files.count)
        var seen = Set<String>()
        seen.reserveCapacity(files.count)
        for f in files where seen.insert(f.path).inserted { unique.append(f) }
        guard !unique.isEmpty else { return [] }

        // Small batch: read full metadata in parallel immediately so single/few-photo drops keep exact validation.
        if unique.count <= Self.instantThreshold {
            typealias Facts = (w: Int, h: Int, date: Date?, lat: Double?, lon: Double?, dur: Double?)
            let results = UnsafeMutableBufferPointer<Facts?>.allocate(capacity: unique.count)
            results.initialize(repeating: nil)
            defer { results.deinitialize(); results.deallocate() }
            DispatchQueue.concurrentPerform(iterations: unique.count) { i in
                let f = unique[i]
                guard let facts = Self.read(f.url) else { return }
                let len = f.isVideo ? Self.videoLength(f.url) : nil
                results[i] = (facts.w, facts.h, facts.date, facts.lat, facts.lon, len)
            }
            var items: [PItem] = []
            items.reserveCapacity(unique.count)
            var newLoose: [(id: String, url: URL)] = []
            lock.lock()
            for i in 0..<unique.count {
                guard let facts = results[i] else { continue }
                let f = unique[i]
                let id: String
                if let known = byPath[f.path] {
                    id = known
                } else {
                    id = Self.prefix + UUID().uuidString
                    refs[id] = Ref(path: f.path, bookmark: nil, size: f.size, mtime: f.mtime)
                    byPath[f.path] = id
                    if roots.isEmpty { newLoose.append((id, f.url)) }
                }
                items.append(PItem(id: id, w: facts.w, h: facts.h, date: facts.date, lat: facts.lat, lon: facts.lon, duration: facts.dur))
            }
            scheduleSaveLocked()
            lock.unlock()
            recordBookmarksAsync(roots: roots, loose: newLoose)
            return items
        }

        // Large batch (> 32 files): register instantly (< 30 ms for 2710 files) using kernel-prefetched metadata.
        // Exact EXIF dimensions, dates, GPS and video lengths are enriched right after in the background.
        var items: [PItem] = []
        items.reserveCapacity(unique.count)
        lock.lock()
        refs.reserveCapacity(refs.count + unique.count)
        byPath.reserveCapacity(byPath.count + unique.count)
        for f in unique {
            let id: String
            if let known = byPath[f.path] {
                id = known
            } else {
                id = Self.prefix + UUID().uuidString
                refs[id] = Ref(path: f.path, bookmark: nil, size: f.size, mtime: f.mtime)
                byPath[f.path] = id
            }
            items.append(PItem(id: id, w: 0, h: 0, date: f.date, lat: nil, lon: nil, duration: f.isVideo ? 0 : nil))
        }
        scheduleSaveLocked()
        lock.unlock()

        // Record ONE bookmark per root folder (or inferred parent directories) off the main thread.
        let folderRoots: [URL]
        if !roots.isEmpty {
            folderRoots = roots
        } else {
            var dirs = Set<URL>()
            for f in unique { dirs.insert(f.url.deletingLastPathComponent()) }
            folderRoots = Array(dirs)
        }
        recordBookmarksAsync(roots: folderRoots, loose: [])
        return items
    }

    private func recordBookmarksAsync(roots: [URL], loose: [(id: String, url: URL)]) {
        guard !roots.isEmpty || !loose.isEmpty else { return }
        saveQueue.async { [weak self] in
            guard let self else { return }
            var dirMarks: [(String, Data)] = []
            for r in roots {
                var isDir: ObjCBool = false
                let target = (FileManager.default.fileExists(atPath: r.path, isDirectory: &isDir) && isDir.boolValue) ? r : r.deletingLastPathComponent()
                let key = target.standardizedFileURL.path
                self.lock.lock()
                let exists = self.folders[key] != nil
                self.lock.unlock()
                if !exists, let data = try? target.bookmarkData() {
                    dirMarks.append((key, data))
                }
            }
            var fileMarks: [(String, Data)] = []
            for (id, u) in loose {
                if let data = try? u.bookmarkData() { fileMarks.append((id, data)) }
            }
            guard !dirMarks.isEmpty || !fileMarks.isEmpty else { return }
            self.lock.lock()
            for (k, d) in dirMarks { self.folders[k] = d }
            for (id, d) in fileMarks where self.refs[id] != nil { self.refs[id]?.bookmark = d }
            self.scheduleSaveLocked()
            self.lock.unlock()
        }
    }

    /// Background EXIF & dimension enrichment for fast-imported projects.
    /// Runs at `.utility` priority in small chunks after first-screen thumbnails have loaded, so it never competes with scrolling.
    func enrich(projectID: UUID, ids: [String], store: Store) {
        guard !ids.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            // Let the first screen's thumbnails grab disk I/O first.
            try? await Task.sleep(for: .milliseconds(350))
            let batchSize = 128
            for start in stride(from: 0, to: ids.count, by: batchSize) {
                if Task.isCancelled { return }
                let slice = Array(ids[start..<min(start + batchSize, ids.count)])
                let box = UnsafeMutableBufferPointer<(String, Int, Int, Date?, Double?, Double?, Double?)?>.allocate(capacity: slice.count)
                box.initialize(repeating: nil)
                let workers = min(4, slice.count)
                DispatchQueue.concurrentPerform(iterations: workers) { w in
                    var i = w
                    while i < slice.count {
                        let id = slice[i]
                        if let u = self.fastURL(for: id), let facts = Self.read(u) {
                            let len = Self.isVideoFile(u) ? Self.videoLength(u) : nil
                            box[i] = (id, facts.w, facts.h, facts.date, facts.lat, facts.lon, len)
                        }
                        i += workers
                    }
                }
                var updates: [String: Store.ItemMeta] = [:]
                updates.reserveCapacity(slice.count)
                for i in 0..<slice.count {
                    if let r = box[i] {
                        updates[r.0] = Store.ItemMeta(w: r.1, h: r.2, date: r.3, lat: r.4, lon: r.5, duration: r.6)
                    }
                }
                box.deinitialize()
                box.deallocate()
                if !updates.isEmpty {
                    await MainActor.run { store.mergeMetadata(projectID, updates: updates) }
                }
            }
        }
    }

    /// Pixel size (turned the way the photo is shown), when taken and where, without decoding the picture.
    static func read(_ url: URL) -> (w: Int, h: Int, date: Date?, lat: Double?, lon: Double?)? {
        if isVideoFile(url) { return readVideo(url) }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(src) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              var w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              var h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue, w > 0, h > 0 else { return nil }
        // Orientations 5…8 lie on their side: the photo is shown with the sides swapped.
        if let o = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue, (5...8).contains(o) { swap(&w, &h) }
        let info = PhotoInfo.read(props: props)
        var date = info.date
        if date == nil {
            date = (try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey]))
                .flatMap { $0.creationDate ?? $0.contentModificationDate }
        }
        return (w, h, date, info.lat, info.lon)
    }

    /// A video's picture size (turned the way it is shown) and when it was made, without playing it.
    static func readVideo(_ url: URL) -> (w: Int, h: Int, date: Date?, lat: Double?, lon: Double?)? {
        let asset = AVURLAsset(url: url)
        guard let track = asset.tracks(withMediaType: .video).first else { return nil }
        let size = track.naturalSize.applying(track.preferredTransform)
        let w = Int(abs(size.width).rounded()), h = Int(abs(size.height).rounded())
        guard w > 0, h > 0 else { return nil }
        var date = asset.creationDate?.dateValue
        if date == nil {
            date = (try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey]))
                .flatMap { $0.creationDate ?? $0.contentModificationDate }
        }
        return (w, h, date, nil, nil)
    }

    static func videoLength(_ url: URL) -> Double {
        let d = AVURLAsset(url: url).duration.seconds
        return d.isFinite ? max(d, 0) : 0
    }

    private func scheduleSaveLocked() {
        guard !savePending else { return }
        savePending = true
        saveQueue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.savePending = false
            let refsCopy = self.refs
            let foldersCopy = self.folders
            self.lock.unlock()
            if let d = try? JSONEncoder().encode(refsCopy) {
                try? d.write(to: self.file, options: .atomic)
            }
            if !foldersCopy.isEmpty, let fd = try? JSONEncoder().encode(foldersCopy) {
                try? fd.write(to: self.foldersFile, options: .atomic)
            }
        }
    }
}

// MARK: - reading a picture from its file

extension PhotoSource {
    /// A picture from a file: upright, at most `maxPixel` on the long edge, with its facts.
    static func load(file url: URL, maxPixel: Int) -> (SourcePhoto, PhotoInfo)? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        var info = PhotoInfo.read(src)
        if info.date == nil {
            info.date = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
        }
        var facts = PhotoFacts()
        facts.make = info.make
        facts.model = info.model
        facts.lens = info.lens
        facts.f = info.aperture
        facts.s = info.shutter
        facts.iso = info.iso.map(Double.init)
        facts.focal = info.focal
        return (SourcePhoto(image: cg, facts: facts), info)
    }

    /// A project photo's picture, whether it is in the Photos app, a remote Space project, or a local file.
    static func load(id: String, maxPixel: Int) async -> SourcePhoto? {
        if RemoteMediaRegistry.shared.isRemote(id) {
            return await loadRemoteWithInfo(id: id, maxPixel: maxPixel)?.0
        }
        if PhotoFiles.isFile(id) {
            return await Task.detached(priority: .userInitiated) {
                guard let u = PhotoFiles.shared.url(for: id) else { return nil }
                return load(file: u, maxPixel: maxPixel)?.0
            }.value
        }
        guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else { return nil }
        return await load(a, maxPixel: maxPixel)
    }

    @MainActor
    static func load(id: String, library: PhotoLibrary, maxPixel: Int) async -> SourcePhoto? {
        await loadWithInfo(id: id, library: library, maxPixel: maxPixel)?.0
    }

    @MainActor
    static func loadWithInfo(id: String, library: PhotoLibrary, maxPixel: Int) async -> (SourcePhoto, PhotoInfo)? {
        if RemoteMediaRegistry.shared.isRemote(id) {
            return await loadRemoteWithInfo(id: id, maxPixel: maxPixel)
        }
        if PhotoFiles.isFile(id) {
            return await Task.detached(priority: .userInitiated) {
                guard let u = PhotoFiles.shared.url(for: id) else { return nil }
                return load(file: u, maxPixel: maxPixel)
            }.value
        }
        guard let a = library.asset(id) else { return nil }
        return await loadWithInfo(a, maxPixel: maxPixel)
    }

    /// Loads a remote item's 1600px cached preview from SSD + pre-synced catalog EXIF (zero network RTT on cache hit!).
    private static func loadRemoteWithInfo(id: String, maxPixel: Int) async -> (SourcePhoto, PhotoInfo)? {
        let targetPx = maxPixel > 2000 ? 2800 : 1600
        guard let fileURL = await RemoteMediaCache.shared.ensurePreviewFile(itemID: id, maxPixel: targetPx, triggerNeighbors: false) else {
            return nil
        }
        let syncedExif = RemoteMediaRegistry.shared.entry(for: id)?.meta?.exif
        return await Task.detached(priority: .userInitiated) {
            guard let (rawSrc, fileInfo) = load(file: fileURL, maxPixel: maxPixel) else { return nil }
            let info = syncedExif ?? fileInfo
            var facts = rawSrc.facts
            if let synced = syncedExif {
                facts.make = synced.make
                facts.model = synced.model
                facts.lens = synced.lens
                facts.f = synced.aperture
                facts.s = synced.shutter
                facts.iso = synced.iso.map(Double.init)
                facts.focal = synced.focal
            }
            return (SourcePhoto(image: rawSrc.image, facts: facts), info)
        }.value
    }
}
