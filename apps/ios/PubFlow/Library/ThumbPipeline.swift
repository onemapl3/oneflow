import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UIKit

// MARK: - Persistent L2 Disk Thumbnail Cache

/// Fast, lock-free-friendly L2 disk cache of decoded JPEG thumbnails under Caches/PubFlowThumbs.
/// Keyed by `(path, size, mtime, bucket)` from `PhotoFiles`'s in-memory index — zero extra `stat()` syscalls.
final class ThumbDiskCache: @unchecked Sendable {
    static let shared = ThumbDiskCache()

    private let dir: URL
    private let writeQueue = DispatchQueue(label: "pubflow.thumb.diskwrite", qos: .utility, attributes: .concurrent)
    private let writeSem = DispatchSemaphore(value: 4)
    private let lock = NSLock()
    /// In-memory index of keys currently on disk: turns cache misses into O(1) zero-syscall checks.
    private var knownKeys = Set<String>()
    private var writesSinceTrim = 0
    private let maxBytes: Int64 = 400 * 1024 * 1024

    init(dir: URL? = nil) {
        let base = dir ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PubFlowThumbs", isDirectory: true)
        self.dir = base
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        if let d = opendir(base.path) {
            defer { closedir(d) }
            while let entry = readdir(d) {
                let n = Int(entry.pointee.d_namlen)
                guard n > 0 else { continue }
                let name: String = withUnsafePointer(to: entry.pointee.d_name) { ptr in
                    ptr.withMemoryRebound(to: CChar.self, capacity: n + 1) { cstr in
                        cstr[0] == 46 ? "" : String(cString: cstr)
                    }
                }
                if name.hasSuffix(".jpg") { knownKeys.insert(name) }
            }
        }
    }

    func contains(key cacheKey: String) -> Bool {
        lock.lock()
        let hit = knownKeys.contains(cacheKey)
        lock.unlock()
        return hit
    }

    func key(path: String, size: Int64, mtime: Double, bucket: Int) -> String {
        // 64-bit FNV-1a over path + size + mtime + bucket (deterministic across launches, fast, no CryptoKit overhead).
        var h: UInt64 = 0xcbf29ce484222325
        let prime: UInt64 = 0x100000001b3
        func feed(_ bytes: UnsafeRawBufferPointer) {
            for b in bytes { h ^= UInt64(b); h = h &* prime }
        }
        path.utf8.withContiguousStorageIfAvailable { buf in
            feed(UnsafeRawBufferPointer(buf))
        } ?? {
            for b in path.utf8 { h ^= UInt64(b); h = h &* prime }
        }()
        var s = size, m = Int64((mtime * 1000).rounded()), bk = Int64(bucket)
        withUnsafeBytes(of: &s) { feed($0) }
        withUnsafeBytes(of: &m) { feed($0) }
        withUnsafeBytes(of: &bk) { feed($0) }
        return String(format: "%016llx-%d.jpg", h, bucket)
    }

    private func fileURL(for cacheKey: String) -> URL {
        dir.appendingPathComponent(cacheKey, isDirectory: false)
    }

    /// Reads a cached thumbnail as a decoded CGImage (~0.2–0.4 ms from SSD).
    func load(key cacheKey: String) -> CGImage? {
        let u = fileURL(for: cacheKey)
        guard let src = CGImageSourceCreateWithURL(u as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    /// Encodes and persists `image` asynchronously on a bounded concurrent background queue.
    func store(_ image: CGImage, key cacheKey: String) {
        let u = fileURL(for: cacheKey)
        writeQueue.async { [weak self] in
            guard let self else { return }
            self.writeSem.wait()
            defer { self.writeSem.signal() }
            let tmp = u.appendingPathExtension("\(UUID().uuidString.prefix(6)).tmp")
            guard let dest = CGImageDestinationCreateWithURL(tmp as CFURL, "public.jpeg" as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.78] as CFDictionary)
            if CGImageDestinationFinalize(dest) {
                try? FileManager.default.removeItem(at: u)
                try? FileManager.default.moveItem(at: tmp, to: u)
                self.lock.lock()
                self.knownKeys.insert(cacheKey)
                self.lock.unlock()
            } else {
                try? FileManager.default.removeItem(at: tmp)
            }
            self.maybeTrim()
        }
    }

    private func maybeTrim() {
        lock.lock()
        writesSinceTrim += 1
        let should = writesSinceTrim >= 500
        if should { writesSinceTrim = 0 }
        lock.unlock()
        guard should else { return }
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                                                      options: [.skipsHiddenFiles]) else { return }
        var total: Int64 = 0
        var entries: [(url: URL, size: Int64, date: Date)] = []
        entries.reserveCapacity(files.count)
        for u in files {
            let rv = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let sz = Int64(rv?.fileSize ?? 0)
            total += sz
            entries.append((u, sz, rv?.contentModificationDate ?? .distantPast))
        }
        guard total > maxBytes else { return }
        entries.sort { $0.date < $1.date }
        let target = maxBytes * 3 / 4
        for e in entries where total > target {
            try? fm.removeItem(at: e.url)
            lock.lock()
            knownKeys.remove(e.url.lastPathComponent)
            lock.unlock()
            total -= e.size
        }
    }
}

// MARK: - Fast File Thumbnail Decoder (RAW embedded preview + Canon CR3 PRVW + JPEG/Video)

enum FileThumbDecoder {
    static let rawExtensions: Set<String> = ["dng", "raf", "arw", "cr2", "cr3", "nef", "orf", "rw2"]

    static func isRaw(_ url: URL) -> Bool {
        rawExtensions.contains(url.pathExtension.lowercased())
    }

    /// Normalizes requested side into a small set of cache buckets so nearby views share cached thumbnails
    /// without oversampling (`side * 2` used to decode 4x too many pixels).
    static func bucket(for side: CGFloat) -> Int {
        let s = Int(side.rounded())
        if s <= 220 { return 220 }
        if s <= 420 { return 420 }
        if s <= 720 { return 720 }
        return min(max(s, 16), 2400)
    }

    /// Instant embedded-only preview (0.3–15 ms): reads ONLY the embedded EXIF/RAW preview without decoding the full
    /// sensor/image. Returns `(image, isSharpEnough)`.
    static func embeddedPreview(url: URL, maxPixel: Int) -> (image: CGImage, sharp: Bool)? {
        let ext = url.pathExtension.lowercased()
        if PhotoFiles.videoExtensions.contains(ext) { return nil }
        let minSharp = min(maxPixel, 300)

        // Canon CR3: extract the 1620x1080 PRVW JPEG box directly from the file header (~150 KB instead of 38 MB!).
        if ext == "cr3", let cg = cr3Preview(url: url, maxPixel: maxPixel) {
            return (cg, max(cg.width, cg.height) >= minSharp)
        }
        // Fujifilm RAF: read ONLY the first 64 KB of the embedded JPEG preview for an instant < 0.5 ms EXIF thumb.
        if ext == "raf", let cg = rafEmbeddedThumb(url: url, maxPixel: maxPixel) {
            return (cg, max(cg.width, cg.height) >= minSharp)
        }

        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        // Omit Always/IfAbsent: ImageIO returns ONLY an embedded preview/thumbnail if present.
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPixel, 16),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return (cg, max(cg.width, cg.height) >= minSharp)
    }

    /// Decodes a crisp thumbnail at `maxPixel` on the long edge.
    /// - For RAW files: uses the embedded JPEG preview (CR3 PRVW / RAF / ARW / NEF / DNG embedded preview) instead of
    ///   triggering a full Metal RAW demosaic (`Always: true`), falling back to full decode only if no usable preview exists.
    /// - For JPEGs/HEIC/PNG: uses ImageIO's thumbnail decoder at exact `maxPixel`.
    /// - For videos: extracts the first frame at `maxPixel`.
    static func decodeThumb(url: URL, maxPixel: Int) -> CGImage? {
        let px = max(maxPixel, 16)
        let ext = url.pathExtension.lowercased()
        if PhotoFiles.videoExtensions.contains(ext) {
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: px, height: px)
            return try? gen.copyCGImage(at: .zero, actualTime: nil)
        }

        if rawExtensions.contains(ext) {
            return decodeRawPreview(url: url, ext: ext, maxPixel: px, minAcceptable: min(px / 2, 180))
        }

        if (ext == "jpg" || ext == "jpeg"), px <= 900,
           let cg = mpfPreview(url: url, maxPixel: px), max(cg.width, cg.height) >= min(px / 2, 180) {
            return cg
        }

        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: px,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// Decodes a large preview for the full-screen Viewer.
    /// For RAW files, prefers the embedded high-res JPEG preview (typically 1620–2500 px) when >= 1000 px so viewing
    /// is instant; full RAW demosaic is reserved for editing and publishing (`PhotoSource.load`).
    static func decodeLarge(url: URL, maxPixel: Int) -> CGImage? {
        let px = max(maxPixel, 64)
        let ext = url.pathExtension.lowercased()
        if PhotoFiles.videoExtensions.contains(ext) {
            return decodeThumb(url: url, maxPixel: px)
        }
        if rawExtensions.contains(ext) {
            return decodeRawPreview(url: url, ext: ext, maxPixel: px, minAcceptable: min(px / 2, 1000))
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: px,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    /// Returns a fast embedded camera preview (JPEG MPF / CR3 PRVW / RAF JPEG) ONLY when its long edge is already
    /// `>= minLongEdge`, guaranteeing zero resolution loss while decoding 20-50x faster than full-res camera files.
    static func decodeEmbeddedIfLargeEnough(url: URL, maxPixel: Int, minLongEdge: Int) -> CGImage? {
        let px = max(maxPixel, minLongEdge)
        let ext = url.pathExtension.lowercased()
        if ext == "jpg" || ext == "jpeg" {
            if let cg = mpfPreview(url: url, maxPixel: px), max(cg.width, cg.height) >= minLongEdge {
                return cg
            }
            return nil
        }
        if rawExtensions.contains(ext) {
            if ext == "cr3", let cg = cr3Preview(url: url, maxPixel: px), max(cg.width, cg.height) >= minLongEdge {
                return cg
            }
            if ext == "raf", let cg = rafPreview(url: url, maxPixel: px), max(cg.width, cg.height) >= minLongEdge {
                return cg
            }
        }
        return nil
    }

    private static func decodeRawPreview(url: URL, ext: String, maxPixel: Int, minAcceptable: Int) -> CGImage? {
        // 1. Direct container preview extractors (zero RawCamera / zero Metal shaders / works identically on macOS & iOS!).
        if ext == "cr3", let cg = cr3Preview(url: url, maxPixel: maxPixel), max(cg.width, cg.height) >= minAcceptable {
            return cg
        }
        if ext == "raf", let cg = rafPreview(url: url, maxPixel: maxPixel), max(cg.width, cg.height) >= minAcceptable {
            return cg
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        // 2. Embedded preview directly (zero RAW demosaic when ImageIO exposes the embedded JPEG preview).
        let embeddedOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        if let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, embeddedOpts as CFDictionary),
           max(cg.width, cg.height) >= minAcceptable {
            return cg
        }
        // 3. Full RAW demosaic last resort (never double-decode via IfAbsent + Always).
        let alwaysOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, alwaysOpts as CFDictionary)
    }

    // MARK: CIPA MPF (Multi-Picture Format) fast preview extractor for camera JPEGs

    /// Extracts the embedded Full-HD / VGA display preview (`APP2 MPF\0`) from camera JPEGs (Canon EOS R series,
    /// Sony Alpha, Nikon Z, Fujifilm, etc.) while preserving the primary image's EXIF orientation.
    private static func mpfPreview(url: URL, maxPixel: Int) -> CGImage? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let head = try? fh.read(upToCount: 65536), head.count > 32, head[0] == 0xFF, head[1] == 0xD8 else { return nil }

        var mainOrient = 1
        var p = 2
        while p + 4 < head.count && head[p] == 0xFF {
            let m = head[p + 1]
            if m == 0xDA { break } // SOS: end of headers
            let segLen = Int(head[p + 2]) << 8 | Int(head[p + 3])
            guard segLen >= 2 else { break }

            // Parse primary EXIF orientation (tag 0x0112) from APP1 Exif\0\0 right out of `head` (zero extra I/O).
            if m == 0xE1, mainOrient == 1, p + 18 < head.count,
               head[p + 4] == 0x45, head[p + 5] == 0x78, head[p + 6] == 0x69, head[p + 7] == 0x66,
               head[p + 8] == 0x00, head[p + 9] == 0x00 {
                mainOrient = parseTiffOrientation(in: head, tiffStart: p + 10)
            }

            // Parse APP2 MPF\0 directory for embedded Large Thumbnail (type 0x010002 FullHD or 0x010001 VGA).
            if m == 0xE2, p + 16 < head.count,
               head[p + 4] == 0x4D, head[p + 5] == 0x50, head[p + 6] == 0x46, head[p + 7] == 0x00 {
                let mpStart = p + 8
                let little = head[mpStart] == 0x49 && head[mpStart + 1] == 0x49
                func u16(_ o: Int) -> Int {
                    little ? (Int(head[o]) | Int(head[o + 1]) << 8) : (Int(head[o]) << 8 | Int(head[o + 1]))
                }
                func u32(_ o: Int) -> Int {
                    little ? (Int(head[o]) | Int(head[o + 1]) << 8 | Int(head[o + 2]) << 16 | Int(head[o + 3]) << 24)
                           : (Int(head[o]) << 24 | Int(head[o + 1]) << 16 | Int(head[o + 2]) << 8 | Int(head[o + 3]))
                }
                guard mpStart + 8 <= head.count else { break }
                var pos = mpStart + u32(mpStart + 4)
                guard pos + 2 <= head.count else { break }
                let count = u16(pos)
                pos += 2
                var numImgs = 0, entriesOff = 0
                for _ in 0..<min(count, 32) {
                    guard pos + 12 <= head.count else { break }
                    let tag = u16(pos), val = u32(pos + 8)
                    if tag == 0xB001 { numImgs = val }
                    else if tag == 0xB002 { entriesOff = val }
                    pos += 12
                }
                var ep = mpStart + entriesOff
                for _ in 0..<min(numImgs, 8) {
                    guard ep + 16 <= head.count else { break }
                    let attr = u32(ep), size = u32(ep + 4), off = u32(ep + 8)
                    ep += 16
                    let typeCode = attr & 0x00FFFFFF
                    guard off > 0, size > 4096, size <= 8 * 1024 * 1024,
                          (typeCode == 0x010002 || typeCode == 0x010001) else { continue }
                    let absOff = UInt64(mpStart + off)
                    guard (try? fh.seek(toOffset: absOff)) != nil,
                          let previewData = try? fh.read(upToCount: size), previewData.count == size,
                          previewData[0] == 0xFF, previewData[1] == 0xD8,
                          let src = CGImageSourceCreateWithData(previewData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                          let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                              kCGImageSourceCreateThumbnailFromImageAlways: true,
                              kCGImageSourceCreateThumbnailWithTransform: true,
                              kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                              kCGImageSourceShouldCacheImmediately: true,
                          ] as CFDictionary) else { continue }
                    // Apply primary JPEG orientation if the MPF preview itself had default orientation (1).
                    if mainOrient != 1 {
                        let mProps = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
                        let mOrient = (mProps?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
                        if mOrient == 1 {
                            return applyOrientation(cg, orientation: mainOrient) ?? cg
                        }
                    }
                    return cg
                }
                break
            }
            p += 2 + segLen
        }
        return nil
    }

    /// Reads TIFF IFD0 orientation tag (0x0112) directly from an EXIF buffer without invoking ImageIO.
    private static func parseTiffOrientation(in data: Data, tiffStart: Int) -> Int {
        guard tiffStart + 8 <= data.count else { return 1 }
        let little: Bool
        if data[tiffStart] == 0x49 && data[tiffStart + 1] == 0x49 { little = true }
        else if data[tiffStart] == 0x4D && data[tiffStart + 1] == 0x4D { little = false }
        else { return 1 }
        func u16(_ o: Int) -> Int {
            little ? (Int(data[o]) | Int(data[o + 1]) << 8) : (Int(data[o]) << 8 | Int(data[o + 1]))
        }
        func u32(_ o: Int) -> Int {
            little ? (Int(data[o]) | Int(data[o + 1]) << 8 | Int(data[o + 2]) << 16 | Int(data[o + 3]) << 24)
                   : (Int(data[o]) << 24 | Int(data[o + 1]) << 16 | Int(data[o + 2]) << 8 | Int(data[o + 3]))
        }
        var pos = tiffStart + u32(tiffStart + 4)
        guard pos + 2 <= data.count else { return 1 }
        let count = u16(pos)
        pos += 2
        for _ in 0..<min(count, 64) {
            guard pos + 12 <= data.count else { break }
            if u16(pos) == 0x0112 {
                let val = u16(pos + 8)
                return (1...8).contains(val) ? val : 1
            }
            pos += 12
        }
        return 1
    }

    // MARK: Fujifilm RAF fast preview extractor

    /// Reads ONLY the first 64 KB of a Fujifilm `.RAF`'s embedded JPEG for an instant (< 0.5 ms) EXIF thumbnail.
    private static func rafEmbeddedThumb(url: URL, maxPixel: Int) -> CGImage? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let hdr = try? fh.read(upToCount: 92), hdr.count == 92 else { return nil }
        let off = Int(hdr.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 84, as: UInt32.self).bigEndian })
        let len = Int(hdr.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 88, as: UInt32.self).bigEndian })
        guard off >= 92, len > 128, (try? fh.seek(toOffset: UInt64(off))) != nil,
              let head = try? fh.read(upToCount: min(len, 65536)), head.count > 128,
              head[0] == 0xFF, head[1] == 0xD8,
              let src = CGImageSourceCreateWithData(head as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPixel, 16),
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }

    /// Reads a Fujifilm `.RAF`'s embedded full-size JPEG preview directly via bytes 84..92 (offset + length),
    /// bypassing RawCamera/Metal completely (~3 ms/photo in parallel vs 515 ms full RAW demosaic).
    private static func rafPreview(url: URL, maxPixel: Int) -> CGImage? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let hdr = try? fh.read(upToCount: 92), hdr.count == 92 else { return nil }
        // Verify "FUJIFILMCCD-RAW " header signature (first 8 bytes: "FUJIFILM").
        guard hdr[0] == 0x46, hdr[1] == 0x55, hdr[2] == 0x4A, hdr[3] == 0x49 else { return nil }
        let off = Int(hdr.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 84, as: UInt32.self).bigEndian })
        let len = Int(hdr.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 88, as: UInt32.self).bigEndian })
        guard off >= 92, len > 1000, len <= 32 * 1024 * 1024,
              (try? fh.seek(toOffset: UInt64(off))) != nil,
              let data = try? fh.read(upToCount: len), data.count == len,
              data[0] == 0xFF, data[1] == 0xD8,
              let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPixel, 16),
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }

    // MARK: Canon CR3 PRVW fast extractor

    /// Reads the embedded 1620×1080 `PRVW` JPEG from a Canon `.CR3` (ISO BMFF) without reading the multi-dozen-MB
    /// `mdat` RAW sensor payload, and applies the file's EXIF orientation so portrait photos come out upright.
    private static func cr3Preview(url: URL, maxPixel: Int) -> CGImage? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        // The `PRVW` box lives inside the `uuid(eaf42b5e-1c98-4b88-b9fb-b7dc406e4d16)` top-level box right after `moov`
        // (before `mdat`). Scan top-level boxes up to 16 MB offset without ever touching `mdat`.
        let previewUUID: [UInt8] = [0xea, 0xf4, 0x2b, 0x5e, 0x1c, 0x98, 0x4b, 0x88,
                                    0xb9, 0xfb, 0xb7, 0xdc, 0x40, 0x6e, 0x4d, 0x16]
        var offset: UInt64 = 0
        let scanLimit: UInt64 = 16 * 1024 * 1024
        var jpegData: Data?

        while offset < scanLimit {
            guard (try? fh.seek(toOffset: offset)) != nil,
                  let hdr = try? fh.read(upToCount: 8), hdr.count == 8 else { break }
            let boxSize32 = hdr.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).bigEndian }
            let typeBytes = Array(hdr[4..<8])
            var boxSize = UInt64(boxSize32)
            var headerLen: UInt64 = 8
            if boxSize == 1 {
                guard let ext = try? fh.read(upToCount: 8), ext.count == 8 else { break }
                boxSize = ext.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt64.self).bigEndian }
                headerLen = 16
            }
            guard boxSize >= headerLen else { break }
            // Stop before reading huge mdat payload
            if typeBytes == [0x6d, 0x64, 0x61, 0x74] { break } // "mdat"

            if typeBytes == [0x75, 0x75, 0x69, 0x64], boxSize > headerLen + 24, boxSize <= 8 * 1024 * 1024 { // "uuid"
                if let uuid = try? fh.read(upToCount: 16), uuid.count == 16, Array(uuid) == previewUUID {
                    // Skip 8 unknown bytes, then scan child boxes for "PRVW"
                    var childOff = offset + headerLen + 24
                    let end = offset + boxSize
                    while childOff + 24 <= end {
                        guard (try? fh.seek(toOffset: childOff)) != nil,
                              let ch = try? fh.read(upToCount: 24), ch.count == 24 else { break }
                        let cSize = UInt64(ch.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).bigEndian })
                        guard cSize >= 24, childOff + cSize <= end else { break }
                        if Array(ch[4..<8]) == [0x50, 0x52, 0x56, 0x57] { // "PRVW"
                            let jpegLen = Int(ch.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 20, as: UInt32.self).bigEndian })
                            if jpegLen > 64, UInt64(jpegLen) + 24 <= cSize,
                               let d = try? fh.read(upToCount: jpegLen), d.count == jpegLen,
                               d[0] == 0xFF, d[1] == 0xD8 {
                                jpegData = d
                            }
                            break
                        }
                        childOff += cSize
                    }
                    if jpegData != nil { break }
                }
            }
            offset += boxSize
        }

        guard let jpegData,
              let src = CGImageSourceCreateWithData(jpegData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        // Canon CR3 PRVW JPEGs often omit EXIF orientation while the CR3 container holds it in CMT1.
        let cr3Orient = exifOrientation(of: url)
        guard cr3Orient != 1 else { return cg }
        return applyOrientation(cg, orientation: cr3Orient) ?? cg
    }

    private static func exifOrientation(of url: URL) -> Int {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let o = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue, (1...8).contains(o) else { return 1 }
        return o
    }

    private static func applyOrientation(_ cg: CGImage, orientation: Int) -> CGImage? {
        guard orientation != 1 else { return cg }
        let sw = CGFloat(cg.width), sh = CGFloat(cg.height)
        let swapped = (5...8).contains(orientation)
        let dw = Int(swapped ? sh : sw), dh = Int(swapped ? sw : sh)
        let space = cg.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(data: nil, width: dw, height: dh, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info) else {
            return cg
        }
        let w = CGFloat(dw), h = CGFloat(dh)
        switch orientation {
        case 2: ctx.translateBy(x: w, y: 0); ctx.scaleBy(x: -1, y: 1)
        case 3: ctx.translateBy(x: w, y: h); ctx.rotate(by: .pi)
        case 4: ctx.translateBy(x: 0, y: h); ctx.scaleBy(x: 1, y: -1)
        case 5: ctx.translateBy(x: 0, y: h); ctx.rotate(by: -.pi / 2); ctx.translateBy(x: h, y: 0); ctx.scaleBy(x: -1, y: 1)
        case 6: ctx.translateBy(x: 0, y: h); ctx.rotate(by: -.pi / 2)
        case 7: ctx.translateBy(x: w, y: 0); ctx.rotate(by: .pi / 2); ctx.translateBy(x: h, y: 0); ctx.scaleBy(x: -1, y: 1)
        case 8: ctx.translateBy(x: w, y: 0); ctx.rotate(by: .pi / 2)
        default: break
        }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: sw, height: sh))
        return ctx.makeImage()
    }
}

// MARK: - Bounded LIFO Cancellation-Aware Worker Pool with Deduplication

/// Executes blocking ImageIO thumbnail decodes off Swift's cooperative thread pool with:
/// - bounded concurrency (avoids saturating SD cards & GPU memory),
/// - LIFO ordering (currently visible cells jump ahead of scrolled-past cells),
/// - O(1) true cancellation before disk I/O begins,
/// - in-flight deduplication so duplicate requests share one decode.
final class ThumbWorkerPool: @unchecked Sendable {
    /// Heavy full-image / RAW preview decode pool (bounded to avoid SD card & GPU thrash).
    static let shared = ThumbWorkerPool()
    /// Dedicated fast pool for L2 SSD disk cache reads & < 1 ms embedded EXIF previews — never queued behind heavy decodes!
    static let fast = ThumbWorkerPool(maxConcurrent: max(ProcessInfo.processInfo.activeProcessorCount, 8))

    private let maxConcurrent: Int
    private let workerQueue = DispatchQueue(label: "pubflow.thumb.decode", qos: .userInitiated, attributes: .concurrent)
    private let lock = NSLock()

    private final class Waiter: @unchecked Sendable {
        var cont: CheckedContinuation<UIImage?, Never>?
        var cancelled = false
    }

    private final class Job {
        let key: String
        let work: () -> UIImage?
        var waiters: [Waiter] = []
        var started = false
        var finished = false
        var cancelled = false

        init(key: String, work: @escaping () -> UIImage?) {
            self.key = key
            self.work = work
        }
    }

    private var active = 0
    /// LIFO stack of pending keys; most recently requested visible items pop first.
    private var pendingStack: [String] = []
    private var jobs: [String: Job] = [:]

    init(maxConcurrent: Int? = nil) {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        self.maxConcurrent = maxConcurrent ?? min(max(cores - 2, 4), 8)
    }

    func run(key: String, work: @escaping @Sendable () -> UIImage?) async -> UIImage? {
        if Task.isCancelled { return nil }
        let waiter = Waiter()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<UIImage?, Never>) in
                self.enqueue(key: key, waiter: waiter, cont: cont, work: work)
            }
        } onCancel: {
            self.cancel(key: key, waiter: waiter)
        }
    }

    private func enqueue(key: String, waiter: Waiter, cont: CheckedContinuation<UIImage?, Never>, work: @escaping () -> UIImage?) {
        lock.lock()
        if waiter.cancelled {
            lock.unlock()
            cont.resume(returning: nil)
            return
        }
        waiter.cont = cont
        if let existing = jobs[key], !existing.finished {
            existing.waiters.append(waiter)
            // Bump pending job to top of LIFO stack so visible items stay prioritized.
            if !existing.started, let idx = pendingStack.lastIndex(of: key) {
                pendingStack.remove(at: idx)
                pendingStack.append(key)
            }
            lock.unlock()
            return
        }
        let job = Job(key: key, work: work)
        job.waiters.append(waiter)
        jobs[key] = job
        pendingStack.append(key)
        drainLocked()
        lock.unlock()
    }

    private func cancel(key: String, waiter: Waiter) {
        var cancelledCont: CheckedContinuation<UIImage?, Never>?
        lock.lock()
        waiter.cancelled = true
        if let cont = waiter.cont {
            waiter.cont = nil
            cancelledCont = cont
        }
        if let job = jobs[key] {
            job.waiters.removeAll { $0 === waiter }
            if job.waiters.isEmpty && !job.started {
                job.cancelled = true
                job.finished = true
                jobs.removeValue(forKey: key)
                if let pIdx = pendingStack.lastIndex(of: key) { pendingStack.remove(at: pIdx) }
            }
        }
        lock.unlock()
        cancelledCont?.resume(returning: nil)
    }

    private func drainLocked() {
        while active < maxConcurrent, let nextKey = pendingStack.popLast() {
            guard let job = jobs[nextKey], !job.started, !job.cancelled else { continue }
            job.started = true
            active += 1
            workerQueue.async { [weak self] in
                guard let self else { return }
                let result: UIImage? = autoreleasepool { job.work() }
                self.finish(job: job, result: result)
            }
        }
    }

    private func finish(job: Job, result: UIImage?) {
        var toResume: [CheckedContinuation<UIImage?, Never>] = []
        lock.lock()
        job.finished = true
        if jobs[job.key] === job { jobs.removeValue(forKey: job.key) }
        for w in job.waiters {
            if let cont = w.cont {
                w.cont = nil
                toResume.append(cont)
            }
        }
        job.waiters.removeAll()
        active = max(0, active - 1)
        drainLocked()
        lock.unlock()
        for cont in toResume { cont.resume(returning: result) }
    }
}
