import AVFoundation
import ImageIO
import Photos
import SwiftUI
import UIKit

struct AlbumInfo: Identifiable {
    let id: String
    let title: String
    let count: Int
    var videos = 0
    let collection: PHAssetCollection
    let keyIds: [String]

    /// "13 张", "13 张 · 2 个视频", "1 个视频".
    var countText: String { Project.countText(photos: count - videos, videos: videos) }
}

private final class IdBox: @unchecked Sendable {
    var ids: [String] = []
}

/// Access to the system photo library: albums, assets by id, thumbnails, and saving new images.
@MainActor
final class PhotoLibrary: ObservableObject {
    @Published private(set) var status: PHAuthorizationStatus
    let manager = PHCachingImageManager()
    private var assetCache: [String: PHAsset] = [:]
    private let thumbs = NSCache<NSString, UIImage>()
    /// The viewer's pictures (`viewerImage`): the photo on screen and the ones beside it, read ahead.
    private let viewerImages = NSCache<NSString, UIImage>()

    init() {
        status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        thumbs.countLimit = 1200
        thumbs.totalCostLimit = 256 * 1024 * 1024
        viewerImages.countLimit = 7
        viewerImages.totalCostLimit = 140 * 1024 * 1024
        RemoteMediaCache.shared.ownCopy = { [weak self] id, px in
            guard let img = await self?.localImage(forRemoteID: id, side: CGFloat(px), contentMode: .aspectFit,
                                                   resizeMode: .exact, network: true) else { return nil }
            return img.jpegData(compressionQuality: 0.88)
        }
    }

    #if targetEnvironment(macCatalyst)
    /// On the Mac photos come from files (`PhotoFiles`); the Photos app is not needed to start.
    var canRead: Bool { true }
    #else
    var canRead: Bool { status == .authorized || status == .limited }
    #endif

    nonisolated static var hasPhotoLibraryAccess: Bool {
        let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return authorization == .authorized || authorization == .limited
    }

    func requestAccess() async {
        status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    // MARK: assets

    func assets(_ ids: [String]) -> [String: PHAsset] {
        guard !ids.isEmpty, Self.hasPhotoLibraryAccess else { return [:] }
        let missing = ids.filter { assetCache[$0] == nil }
        if !missing.isEmpty {
            var found: [String: PHAsset] = [:]
            let r = PHAsset.fetchAssets(withLocalIdentifiers: missing, options: nil)
            r.enumerateObjects { a, _, _ in found[a.localIdentifier] = a }
            assetCache.merge(found) { _, new in new }
        }
        var out: [String: PHAsset] = [:]
        for id in ids { if let a = assetCache[id] { out[id] = a } }
        return out
    }

    func asset(_ id: String) -> PHAsset? { assets([id])[id] }

    private static var photosAndVideos: PHFetchOptions {
        let o = PHFetchOptions()
        o.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d", PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        return o
    }

    /// 最近添加 first (a photo that just came onto the phone is what people look for), then 全部照片 (every photo on
    /// the phone, by date taken, as the Photos app's library), 个人收藏, then the albums people made.
    func albums() -> [AlbumInfo] {
        var out: [AlbumInfo] = []
        func add(_ c: PHAssetCollection, title: String? = nil) {
            let r = Self.newestFirst(in: c)
            guard r.count > 0 else { return }
            let keys = (0..<min(3, r.count)).map { r.photo($0).localIdentifier }
            let o = PHFetchOptions()
            o.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
            let videos = PHAsset.fetchAssets(in: c, options: o).count
            out.append(AlbumInfo(id: c.localIdentifier, title: title ?? c.localizedTitle ?? "相簿", count: r.count, videos: videos,
                                 collection: c, keyIds: keys))
        }
        // Named here: the system names come in English in this app (it has no Chinese localization), e.g. 「Recently Added」.
        // 视频 right after 最近添加: someone with a video to send goes straight to it.
        let smart: [(PHAssetCollectionSubtype, String?)] = [(.smartAlbumRecentlyAdded, "最近添加"), (.smartAlbumVideos, "视频"),
                                                            (.smartAlbumUserLibrary, "全部照片"), (.smartAlbumFavorites, "个人收藏")]
        for (sub, title) in smart {
            PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: sub, options: nil).enumerateObjects { c, _, _ in add(c, title: title) }
        }
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil).enumerateObjects { c, _, _ in add(c) }
        return out
    }

    /// Every photo in an album, newest first. 最近添加 goes by when photos came onto the phone, so a camera's photo
    /// taken in October and saved today is at the top; the rest go by when they were taken.
    func photos(in c: PHAssetCollection) -> [PHAsset] {
        let r = Self.newestFirst(in: c)
        // One batch read: 全部照片 can be tens of thousands of photos.
        var list = r.result.objects(at: IndexSet(integersIn: 0..<r.count))
        if r.fromEnd { list.reverse() }
        for a in list { assetCache[a.localIdentifier] = a }
        return list
    }

    struct PhotoRun {
        fileprivate let result: PHFetchResult<PHAsset>
        fileprivate let fromEnd: Bool
        var count: Int { result.count }
        func asset(_ i: Int) -> PHAsset { result.object(at: fromEnd ? result.count - 1 - i : i) }
    }

    func pictures(in c: PHAssetCollection?) -> PhotoRun {
        let o = PHFetchOptions()
        o.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        // 最近添加 keeps the order photos came onto the phone in (see `newestFirst`).
        let byAdding = c?.assetCollectionSubtype == .smartAlbumRecentlyAdded
        if !byAdding { o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)] }
        let r = c.map { PHAsset.fetchAssets(in: $0, options: o) } ?? PHAsset.fetchAssets(with: o)
        return PhotoRun(result: r, fromEnd: byAdding)
    }

    /// The albums 选图 → 相册 can switch to, by name: 最近添加, 个人收藏, then the ones people made; only those with photos.
    func pictureAlbums() -> [(id: String, title: String, collection: PHAssetCollection)] {
        var out: [(id: String, title: String, collection: PHAssetCollection)] = []
        let o = PHFetchOptions()
        o.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        o.fetchLimit = 1
        func add(_ c: PHAssetCollection, title: String? = nil) {
            guard PHAsset.fetchAssets(in: c, options: o).count > 0 else { return }
            out.append((c.localIdentifier, title ?? c.localizedTitle ?? "相簿", c))
        }
        for (sub, title) in [(PHAssetCollectionSubtype.smartAlbumRecentlyAdded, "最近添加"), (.smartAlbumFavorites, "个人收藏")] {
            PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: sub, options: nil).enumerateObjects { c, _, _ in add(c, title: title) }
        }
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil).enumerateObjects { c, _, _ in add(c) }
        return out
    }

    /// An asset read from an album's grid, so looking it up by id (its Live mark, its preview) does not fetch it again.
    func remember(_ a: PHAsset) {
        if assetCache[a.localIdentifier] == nil { assetCache[a.localIdentifier] = a }
    }

    private struct NewestFirst {
        let result: PHFetchResult<PHAsset>
        /// The fetch is oldest first (最近添加's own order, by when photos were added): read it from the end.
        let fromEnd: Bool
        var count: Int { result.count }
        func photo(_ i: Int) -> PHAsset { result.object(at: fromEnd ? result.count - 1 - i : i) }
    }

    private static func newestFirst(in c: PHAssetCollection) -> NewestFirst {
        let o = photosAndVideos
        // 最近添加 keeps its own order, the order photos were added in; sorting it by date taken would bury a photo
        // that was taken long ago and added today.
        let byAdding = c.assetCollectionSubtype == .smartAlbumRecentlyAdded
        if !byAdding { o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)] }
        return NewestFirst(result: PHAsset.fetchAssets(in: c, options: o), fromEnd: byAdding)
    }

    // MARK: images

    private static func imageCost(_ img: UIImage) -> Int {
        let w = img.cgImage?.width ?? Int(img.size.width * img.scale)
        let h = img.cgImage?.height ?? Int(img.size.height * img.scale)
        return max(1, w * h * 4)
    }

    private static func rotated(_ img: UIImage, rot: Int) -> UIImage {
        let turns = ((rot % 4) + 4) % 4
        if turns != 0, let cg = img.cgImage {
            let o: [UIImage.Orientation] = [.up, .right, .down, .left]
            return UIImage(cgImage: cg, scale: img.scale, orientation: o[turns])
        }
        return img
    }

    /// Aspect-fill thumbnail, turned by quarter turns.
    func thumb(_ id: String, side: CGFloat, rot: Int = 0) async -> UIImage? {
        let bucket = PhotoFiles.isFile(id) ? FileThumbDecoder.bucket(for: side) : Int(side)
        let key = "\(id)|\(bucket)|\(rot)" as NSString
        if let hit = thumbs.object(forKey: key) { return hit }
        let img: UIImage?
        if RemoteMediaRegistry.shared.isRemote(id) {
            if RemoteMediaCache.shared.hasThumb(id), let here = await RemoteMediaCache.shared.loadThumb(itemID: id) {
                img = here
            } else if let local = await localImage(forRemoteID: id, side: side, contentMode: .aspectFill, resizeMode: .fast,
                                                   network: false) {
                img = local
            } else {
                img = await RemoteMediaCache.shared.loadThumb(itemID: id)
            }
        } else if PhotoFiles.isFile(id) {
            img = await Self.fileImage(id, maxPixel: bucket, isLarge: false)
        } else {
            guard let a = asset(id) else { return nil }
            let opts = PHImageRequestOptions()
            opts.deliveryMode = .highQualityFormat
            opts.resizeMode = .fast
            opts.isNetworkAccessAllowed = true
            let size = CGSize(width: side, height: side)
            let manager = self.manager
            img = await withCheckedContinuation { cont in
                manager.requestImage(for: a, targetSize: size, contentMode: .aspectFill, options: opts) { im, _ in
                    cont.resume(returning: im)
                }
            }
        }
        guard let loaded = img else { return nil }
        let out = Self.rotated(loaded, rot: rot)
        thumbs.setObject(out, forKey: key, cost: Self.imageCost(out))
        return out
    }

    /// Instant Stage-1 preview for file-backed photos (L2 disk cache hit or embedded EXIF/RAW thumbnail, < 1–15 ms).
    /// Returns `(image, isFinal)`: when `isFinal` is true, the image is already sharp and cached in L1, so no Stage-2 decode is needed.
    func fastFileThumb(_ item: PItem, side: CGFloat) async -> (image: UIImage, isFinal: Bool)? {
        guard !RemoteMediaRegistry.shared.isRemote(item.id), PhotoFiles.isFile(item.id), !Edits.needsRender(item) else { return nil }
        let bucket = FileThumbDecoder.bucket(for: side)
        let rot = item.geo.rot
        let memKey = "\(item.id)|\(bucket)|\(rot)" as NSString
        if let hit = thumbs.object(forKey: memKey) { return (hit, true) }
        guard let meta = PhotoFiles.shared.meta(for: item.id) else { return nil }
        let diskKey = ThumbDiskCache.shared.key(path: meta.path, size: meta.size, mtime: meta.mtime, bucket: bucket)
        let id = item.id
        let res: (UIImage, Bool)? = await ThumbWorkerPool.fast.run(key: "fast|\(id)|\(bucket)") { () -> UIImage? in
            if let cached = ThumbDiskCache.shared.load(key: diskKey) {
                return UIImage(cgImage: cached)
            }
            let url = URL(fileURLWithPath: meta.path)
            if let emb = FileThumbDecoder.embeddedPreview(url: url, maxPixel: bucket) {
                if emb.sharp {
                    ThumbDiskCache.shared.store(emb.image, key: diskKey)
                }
                return UIImage(cgImage: emb.image)
            }
            return nil
        }.map { loaded in
            let cg = loaded.cgImage
            let long = max(cg?.width ?? Int(loaded.size.width), cg?.height ?? Int(loaded.size.height))
            let isFinal = long >= min(bucket, 300)
            return (Self.rotated(loaded, rot: rot), isFinal)
        }
        if let (out, isFinal) = res, isFinal {
            thumbs.setObject(out, forKey: memKey, cost: Self.imageCost(out))
        }
        return res
    }

    /// `thumb(_ item:side:)`'s picture if it is already in memory, without waiting (a page sliding in shows it at once);
    /// else the same photo at another size the screens ask for (the 发布 list's small ones), soft until the right one is in,
    /// as the Photos app does, rather than an empty square.
    func cachedThumb(_ item: PItem, side: CGFloat) -> UIImage? {
        let primary = PhotoFiles.isFile(item.id) ? FileThumbDecoder.bucket(for: side) : Int(side)
        let edited = Edits.needsRender(item)
        let suffix = edited ? item.editKey : "\(item.geo.rot)"
        for s in [primary, 420, 220, 720, 120, 160, 180, 200, 240, 360, 400] {
            if let hit = thumbs.object(forKey: "\(item.id)|\(s)|\(suffix)" as NSString) { return hit }
        }
        if !edited, RemoteMediaRegistry.shared.isRemote(item.id),
           let hit = RemoteMediaCache.shared.cachedThumbImage(itemID: item.id) {
            return Self.rotated(hit, rot: item.geo.rot)
        }
        return nil
    }

    /// Aspect-fill thumbnail of a project photo with its edits (adjustments, flip, crop, straighten) applied.
    /// Photos that are only turned take the fast path above.
    func thumb(_ item: PItem, side: CGFloat) async -> UIImage? {
        guard Edits.needsRender(item) else { return await thumb(item.id, side: side, rot: item.geo.rot) }
        let bucket = PhotoFiles.isFile(item.id) ? FileThumbDecoder.bucket(for: side) : Int(side)
        let key = "\(item.id)|\(bucket)|\(item.editKey)" as NSString
        if let hit = thumbs.object(forKey: key) { return hit }
        // Crops cut into the picture: ask for more pixels so the square still fills.
        let cropped = item.geo.crop != "original" || item.geo.box != nil
        guard let base = await thumb(item.id, side: cropped ? side * 2 : side), let cg = base.cgImage else { return nil }
        let it = item
        let ratio = it.ratio
        let out = await Task.detached(priority: .userInitiated) { () -> UIImage in
            let src = SourcePhoto(image: cg, facts: PhotoFacts())
            return Edits.render(src, item: it, outLong: (side * max(ratio, 1 / ratio)).rounded())
        }.value
        thumbs.setObject(out, forKey: key, cost: Self.imageCost(out))
        return out
    }

    /// Another device's photo for a grid cell `px` pixels on its long side, more than its 360 px thumbnail: sharp, its
    /// edits applied, filling the square. This device's own copy if it has one on disk, else the other device's preview,
    /// brought here in line and kept (`RemoteMediaCache.loadGridImage`).
    func sharpRemoteThumb(_ item: PItem, px: Int) async -> UIImage? {
        let key = Self.sharpKey(item, px: px)
        if let hit = thumbs.object(forKey: key) { return hit }
        let r = max(item.ratio, 0.01)
        let long = min(1600, Int((Double(px) * max(r, 1 / r)).rounded(.up)))
        var base = await localImage(forRemoteID: item.id, side: CGFloat(long), contentMode: .aspectFit, resizeMode: .fast,
                                    network: false)
        if base == nil { base = await RemoteMediaCache.shared.loadGridImage(itemID: item.id, longPixel: long) }
        guard let base, !Task.isCancelled else { return nil }
        let out: UIImage
        if Edits.needsRender(item), let cg = base.cgImage {
            let it = item
            out = await Task.detached(priority: .userInitiated) { () -> UIImage in
                Edits.render(SourcePhoto(image: cg, facts: PhotoFacts()), item: it, outLong: CGFloat(long))
            }.value
        } else {
            out = Self.rotated(base, rot: item.geo.rot)
        }
        thumbs.setObject(out, forKey: key, cost: Self.imageCost(out))
        return out
    }

    func cachedSharpRemoteThumb(_ item: PItem, px: Int) -> UIImage? {
        thumbs.object(forKey: Self.sharpKey(item, px: px))
    }

    private static func sharpKey(_ item: PItem, px: Int) -> NSString {
        "\(item.id)|sharp\(px)|\(Edits.needsRender(item) ? item.editKey : "\(item.geo.rot)")" as NSString
    }

    /// Large aspect-fit image for the viewer. `neighbors`: another device's photos beside it are fetched ahead too.
    /// `need`, `waitForOrigin`: another device's photo, see `RemoteMediaCache.ensurePreviewFile`.
    func large(_ id: String, maxSide: CGFloat = 2400, neighbors: Bool = true,
               need: PreviewNeed = .onScreen, waitForOrigin: Bool = false) async -> UIImage? {
        if RemoteMediaRegistry.shared.isRemote(id) {
            if let local = await localImage(forRemoteID: id, side: maxSide, contentMode: .aspectFit, resizeMode: .none,
                                            network: false) {
                return local
            }
            let targetPx = maxSide > 2500 ? 2800 : 1600
            return await RemoteMediaCache.shared.loadPreviewImage(itemID: id, maxPixel: targetPx, triggerNeighbors: neighbors,
                                                                  need: need, waitForOrigin: waitForOrigin)
        }
        if PhotoFiles.isFile(id) { return await Self.fileImage(id, maxPixel: Int(maxSide), isLarge: true) }
        guard let a = asset(id) else { return nil }
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.isNetworkAccessAllowed = true
        let manager = self.manager
        return await withCheckedContinuation { cont in
            manager.requestImage(for: a, targetSize: CGSize(width: maxSide, height: maxSide), contentMode: .aspectFit, options: opts) { im, _ in
                cont.resume(returning: im)
            }
        }
    }

    // MARK: the viewer's pictures

    private static func viewerKey(_ item: PItem) -> NSString { "\(item.id)|\(item.editKey)" as NSString }

    /// The viewer's picture of a photo if it is in memory already: a page sliding in shows it from its first frame.
    func cachedViewerImage(_ item: PItem) -> UIImage? {
        viewerImages.object(forKey: Self.viewerKey(item))
    }

    /// The whole photo as the viewer shows it, its edits applied: 2400 on the long edge, 1600 for another device's photo
    /// (the preview `RemoteMediaCache` keeps on disk). The photo on screen and the ones beside it stay in memory. Read in
    /// the caller's task: a page swiped past stops its read (for another device's photo, its fetch), unless the read-ahead
    /// still wants it. The same for this device's photos and another device's.
    func viewerImage(_ item: PItem, need: PreviewNeed = .onScreen) async -> UIImage? {
        let key = Self.viewerKey(item)
        if let hit = viewerImages.object(forKey: key) { return hit }
        let remote = RemoteMediaRegistry.shared.isRemote(item.id)
        let long: CGFloat = remote ? 1600 : 2400
        let img: UIImage?
        if item.isEdited, let src = await PhotoSource.load(id: item.id, library: self, maxPixel: Int(remote ? long : long * 1.1)) {
            let it = item
            img = await Task.detached(priority: .userInitiated) { Edits.render(src, item: it, outLong: long) }.value
        } else {
            // The viewer reads its own neighbours ahead (`preloadViewer`).
            // Another device's: waits while that device is off, so the viewer keeps its thumbnail and corner spinner.
            img = await large(item.id, maxSide: long, neighbors: false, need: need, waitForOrigin: remote)
        }
        if let img { viewerImages.setObject(img, forKey: key, cost: Self.imageCost(img)) }
        return img
    }

    /// Another device's photo at 2800 on the long edge, for a screen with more pixels than its preview: fetched once,
    /// then kept on this device like the preview.
    func sharperViewerImage(_ item: PItem) async -> UIImage? {
        let key = "\(item.id)|\(item.editKey)|sharp" as NSString
        if let hit = viewerImages.object(forKey: key) { return hit }
        // The photo on screen: ahead of the grid behind the viewer.
        guard let img = await large(item.id, maxSide: 2800, neighbors: false, need: .onScreen) else { return nil }
        let px = max(img.cgImage?.width ?? 0, img.cgImage?.height ?? 0)
        // The device that has it gone: the preview again, not sharper.
        guard px > 1700 else { return nil }
        viewerImages.setObject(img, forKey: key, cost: Self.imageCost(img))
        return img
    }

    /// Reads the viewer's pictures of the photos beside the one on screen ahead, nearest first, so a swipe finds the
    /// next one ready. Stops when the viewer moves on (the reads already started finish and are kept).
    func preloadViewer(_ items: [PItem]) async {
        for it in items where !it.isVideo {
            if Task.isCancelled { return }
            _ = await viewerImage(it, need: .visible)
        }
    }

    /// A picture read from its file, upright, at most `maxPixel` on the long edge (shared by 缩略图 and the viewer).
    /// Runs through `ThumbWorkerPool` (bounded concurrency, LIFO visible-first, O(1) cancellation, dedup) + `ThumbDiskCache`.
    private static func fileImage(_ id: String, maxPixel: Int, isLarge: Bool) async -> UIImage? {
        guard let meta = PhotoFiles.shared.meta(for: id) else { return nil }
        let diskKey = isLarge ? nil : ThumbDiskCache.shared.key(path: meta.path, size: meta.size, mtime: meta.mtime, bucket: maxPixel)
        // Check L2 SSD disk cache via O(1) in-memory index first: zero syscalls/hops on cache miss, instant on cache hit!
        if let diskKey, ThumbDiskCache.shared.contains(key: diskKey) {
            if let hit = await ThumbWorkerPool.fast.run(key: "disk|\(diskKey)", work: {
                ThumbDiskCache.shared.load(key: diskKey).map { UIImage(cgImage: $0) }
            }) {
                return hit
            }
            if Task.isCancelled { return nil }
        }
        let poolKey = "\(isLarge ? "L" : "T")|\(id)|\(maxPixel)"
        return await ThumbWorkerPool.shared.run(key: poolKey) { () -> UIImage? in
            if let diskKey, let cached = ThumbDiskCache.shared.load(key: diskKey) {
                return UIImage(cgImage: cached)
            }
            var url = URL(fileURLWithPath: meta.path)
            var cg = isLarge ? FileThumbDecoder.decodeLarge(url: url, maxPixel: maxPixel)
                             : FileThumbDecoder.decodeThumb(url: url, maxPixel: maxPixel)
            if cg == nil, let moved = PhotoFiles.shared.resolveMoved(for: id), moved.path != url.path {
                url = moved
                cg = isLarge ? FileThumbDecoder.decodeLarge(url: url, maxPixel: maxPixel)
                             : FileThumbDecoder.decodeThumb(url: url, maxPixel: maxPixel)
            }
            guard let cg else { return nil }
            if let diskKey { ThumbDiskCache.shared.store(cg, key: diskKey) }
            return UIImage(cgImage: cg)
        }
    }

    /// Whether the photo can be read: in the Photos app, a remote Space project item, or a file that is still where it was.
    func has(_ id: String) -> Bool {
        if RemoteMediaRegistry.shared.isRemote(id) { return true }
        return PhotoFiles.isFile(id) ? PhotoFiles.shared.exists(id) : asset(id) != nil
    }

    /// A photo's version as the caches know it: moves on when the file is exported again.
    func version(_ id: String) -> String {
        if RemoteMediaRegistry.shared.isRemote(id) { return "remote" }
        return PhotoFiles.isFile(id) ? PhotoFiles.shared.version(id) : ""
    }

    func filename(_ id: String) -> String? {
        if let entry = RemoteMediaRegistry.shared.entry(for: id) { return entry.meta?.filename }
        if PhotoFiles.isFile(id) { return PhotoFiles.shared.url(for: id)?.lastPathComponent }
        guard let a = asset(id) else { return nil }
        return PHAssetResource.assetResources(for: a).first?.originalFilename
    }

    /// A shared item may already exist in this device's Photos library. Its synchronous lookup can wait on Photos.
    /// This device's own copy of another device's photo (the same iCloud photo), if it has one. `network`: may iCloud be
    /// asked for it; no for the grid and the viewer, which take the other device's preview in order instead.
    private func localImage(forRemoteID id: String, side: CGFloat, contentMode: PHImageContentMode,
                            resizeMode: PHImageRequestOptionsResizeMode, network: Bool = true) async -> UIImage? {
        guard let cloudID = RemoteMediaRegistry.shared.entry(for: id)?.meta?.cloudID, !cloudID.isEmpty else { return nil }
        let asset = await Task.detached(priority: .userInitiated) { () -> PHAsset? in
            guard Self.hasPhotoLibraryAccess else { return nil }
            let identifier = PHCloudIdentifier(stringValue: cloudID)
            let mappings = PHPhotoLibrary.shared().localIdentifierMappings(for: [identifier])
            guard let result = mappings[identifier], case .success(let localID) = result else { return nil }
            return PHAsset.fetchAssets(withLocalIdentifiers: [localID], options: nil).firstObject
        }.value
        guard let asset, !Task.isCancelled else { return nil }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = resizeMode
        options.isNetworkAccessAllowed = network
        return await withCheckedContinuation { continuation in
            manager.requestImage(for: asset, targetSize: CGSize(width: side, height: side), contentMode: contentMode, options: options) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }

    // MARK: saving

    private func findAlbum(_ title: String) -> PHAssetCollection? {
        let o = PHFetchOptions()
        o.predicate = NSPredicate(format: "title = %@", title)
        return PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: o).firstObject
    }

    private func album(_ title: String) async throws -> PHAssetCollection? {
        if let a = findAlbum(title) { return a }
        let box = IdBox()
        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
            box.ids = [req.placeholderForCreatedAssetCollection.localIdentifier]
        }
        return PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: box.ids, options: nil).firstObject
    }

    /// Saves JPEG data as new photos, optionally into an album. Returns the new asset ids in order.
    func save(_ items: [Data], album title: String?, dates: [Date]? = nil) async throws -> [String] {
        var col: PHAssetCollection?
        if let title { col = try await album(title) }
        let target = col
        let box = IdBox()
        try await PHPhotoLibrary.shared().performChanges {
            var placeholders: [PHObjectPlaceholder] = []
            for (i, d) in items.enumerated() {
                let req = PHAssetCreationRequest.forAsset()
                req.addResource(with: .photo, data: d, options: nil)
                if let dates, i < dates.count { req.creationDate = dates[i] }
                if let p = req.placeholderForCreatedAsset { placeholders.append(p) }
            }
            if let target, let change = PHAssetCollectionChangeRequest(for: target) {
                change.addAssets(placeholders as NSArray)
            }
            box.ids = placeholders.map(\.localIdentifier)
        }
        return box.ids
    }

    /// JPEG files PubFlow wrote into Photos, in order, optionally into an album; `dates` set their dates.
    func save(files: [URL], album title: String?, dates: [Date]? = nil) async throws -> [String] {
        var col: PHAssetCollection?
        if let title { col = try await album(title) }
        let target = col
        let box = IdBox()
        try await PHPhotoLibrary.shared().performChanges {
            var placeholders: [PHObjectPlaceholder] = []
            for (i, url) in files.enumerated() {
                let req = PHAssetCreationRequest.forAsset()
                req.addResource(with: .photo, fileURL: url, options: nil)
                if let dates, i < dates.count { req.creationDate = dates[i] }
                if let p = req.placeholderForCreatedAsset { placeholders.append(p) }
            }
            if let target, let change = PHAssetCollectionChangeRequest(for: target) {
                change.addAssets(placeholders as NSArray)
            }
            box.ids = placeholders.map(\.localIdentifier)
        }
        return box.ids
    }

    /// Puts photos or videos already in the library into an album too (朋友圈 for a 发布稿 of a video: the video is
    /// found there in WeChat's picker); nothing is copied.
    func addToAlbum(_ ids: [String], album title: String) async throws {
        guard let target = try await album(title) else { return }
        let found = Array(assets(ids).values)
        guard !found.isEmpty else { return }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCollectionChangeRequest(for: target)?.addAssets(found as NSArray)
        }
    }

    /// Puts a video file (from 文件) into Photos and returns its id: a project holds what is in the library.
    func importVideo(_ url: URL) async throws -> String? {
        let box = IdBox()
        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCreationRequest.forAsset()
            req.addResource(with: .video, fileURL: url, options: nil)
            box.ids = req.placeholderForCreatedAsset.map { [$0.localIdentifier] } ?? []
        }
        return box.ids.first
    }

    /// Copies a finished video (the 抖音 music video) into Photos, optionally into an album.
    func saveVideo(_ url: URL, album title: String?) async throws {
        var col: PHAssetCollection?
        if let title { col = try await album(title) }
        let target = col
        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCreationRequest.forAsset()
            req.addResource(with: .video, fileURL: url, options: nil)
            if let target, let change = PHAssetCollectionChangeRequest(for: target), let ph = req.placeholderForCreatedAsset {
                change.addAssets([ph] as NSArray)
            }
        }
    }
}
