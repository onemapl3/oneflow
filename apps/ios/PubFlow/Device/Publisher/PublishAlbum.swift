import AVFoundation
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

/// Saves temporary copies in posting order and returns their PhotoKit identifiers.
/// Fixed steps select them from Recents. The named album remains available to other callers.
/// A Live Photo must retain its paired video.
enum PublishAlbum {
    static let title = ScreenLabels.album

    struct Item {
        let still: URL
        /// The paired video (NN.mov) of a Live Photo.
        let video: URL?
    }

    /// The job's images for one platform, in posting order.
    static func items(for job: PublisherJob, platform: String, count: Int) throws -> [Item] {
        let live = job.manifest.platforms[platform]?.live ?? []
        // `live` lists names like "03.mov"; compared by their stem with the image's.
        let liveStems = Set(live.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension })
        var out: [Item] = []
        for name in job.manifest.images.prefix(count) {
            let still = job.files.appendingPathComponent(name)
            guard FileManager.default.fileExists(atPath: still.path) else {
                throw PublishFailure(reason: "素材里缺少 \(name)：可能没传完")
            }
            let stem = ((name as NSString).lastPathComponent as NSString).deletingPathExtension
            var video: URL?
            if liveStems.contains(stem) {
                let mov = live.first { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension == stem } ?? "\(stem).mov"
                let url = job.files.appendingPathComponent((mov as NSString).lastPathComponent)
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw PublishFailure(reason: "素材里缺少实况视频 \(url.lastPathComponent)：可能没传完")
                }
                video = url
            }
            out.append(Item(still: still, video: video))
        }
        return out
    }

    /// Fills the album; `progress` gets 「正在存图 2/3」 lines (on the main actor). Returns the saved assets' local
    /// identifiers in order.
    @MainActor @discardableResult
    static func fill(job: PublisherJob, platform: String, count: Int, directRecents: Bool = false, progress: (String) throws -> Void) async throws -> [String] {
        try await authorize()
        note("开始前图库共 \(libraryCount) 张")
        let items = try items(for: job, platform: platform, count: count)
        guard !items.isEmpty else { throw PublishFailure(reason: "这条没有图片") }

        // Live stills get the video's content identifier written in first (Photos pairs the two by it).
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("publish-album-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        var prepared: [Item] = []
        for (i, item) in items.enumerated() {
            try progress("正在存图 \(i + 1)/\(items.count)")
            guard let video = item.video else {
                prepared.append(item)
                continue
            }
            guard let id = try await contentIdentifier(ofVideo: video) else {
                throw PublishFailure(reason: "第 \(i + 1) 张的实况视频里没有配对标识，存不成实况（没有改存成静态图）")
            }
            let still = work.appendingPathComponent(String(format: "%02d.jpg", i + 1))
            let source = item.still
            // Re-encoding a full-size JPEG takes a moment: off the main actor.
            try await Task.detached(priority: .userInitiated) { try writeStill(source, identifier: id, to: still) }.value
            prepared.append(Item(still: still, video: video))
        }

        let album = try await albumCollection()
        let ids = try await replace(in: album, with: prepared, minuteLabels: directRecents && platform == "mo")
        // Written down before anything else can fail: these are copies OneFlow made, and they go again after the run.
        made += ids
        note("存进相簿 \(ids.count) 张，图库共 \(libraryCount) 张")
        try check(ids, expected: prepared)
        return ids
    }

    // MARK: The copies are taken away again

    private static let madeKey = "publishAlbum.made"

    static var made: [String] {
        get { UserDefaults.standard.stringArray(forKey: madeKey) ?? [] }
        set { UserDefaults.standard.set(Array(Set(newValue)).sorted(), forKey: madeKey) }
    }

    /// What deleting the copies came to.
    private final class Deletion: @unchecked Sendable {
        let lock = NSLock()
        private var value: Result<Void, Error>?
        var result: Result<Void, Error>? { lock.withLock { value } }
        func set(_ r: Result<Void, Error>) { lock.withLock { value = r } }
    }

    /// After a run: deletes the copies it made, nothing else, and says why when it could not. iOS asks the person to allow
    /// the deletion (a question over OneFlow); the answer is tapped here by element, the one place that may tap a 删除 button,
    /// and only while this deletion is waiting for it. Deleted photos go to 「最近删除」 and are not in the library any more.
    @MainActor
    static func removeCopies(session: ScriptSession) async -> String? {
        let ids = made
        guard !ids.isEmpty else { return nil }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var assets: [PHAsset] = []
        fetched.enumerateObjects { a, _, _ in assets.append(a) }
        guard !assets.isEmpty else {
            made = []
            return nil
        }
        let deletion = Deletion()
        let box = Unsafe(assets as NSArray)
        Task {
            do {
                try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(box.value) }
                deletion.set(.success(()))
            } catch {
                deletion.set(.failure(error))
            }
        }
        for _ in 0..<30 {
            if deletion.result != nil { break }
            try? await Task.sleep(for: .milliseconds(1200))
            if deletion.result != nil { break }
            guard let screen = try? await session.look("找「允许删除」的提问") else { continue }
            if let yes = screen.find(["Delete", "删除"], .prefix, roles: ["Button"]).first(where: { askedDeletion($0, in: screen) }) {
                _ = try? await session.act("允许删除这次存的副本", [.tap(yes.number), .settle(ms: 2000)])
            }
        }
        switch deletion.result {
        case .success?:
            made = []
            note("副本已删，图库共 \(libraryCount) 张")
            return nil
        case .failure(let error)?:
            return "没能删掉这次存进图库的副本：\(error.localizedDescription)"
        case nil:
            return "没能删掉这次存进图库的副本：系统的删除提问没有答上，请在 OneFlow 里点「删除」"
        }
    }

    /// Photos and videos in the library now (the library as the person sees it: 最近删除 is not in it).
    static var libraryCount: Int { PHAsset.fetchAssets(with: nil).count }

    /// A line in Documents/publish-album.log: how many photos the library held before and after a run (kept on the device
    /// so a run can be checked afterwards).
    static func note(_ line: String) {
        guard let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = dir.appendingPathComponent("publish-album.log")
        let stamp = ISO8601DateFormatter().string(from: Date())
        let text = "\(stamp) \(line)\n"
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(Data(text.utf8))
            try? h.close()
        } else {
            try? text.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// The Delete button of iOS's own question 「Allow “OneFlow” to delete 8 photos?」 (「允许“OneFlow”删除 8 张照片？」), not any other
    /// button of a page: the question names OneFlow and deleting, and the button is the question's. Photos and a video
    /// together (a 音乐图集's song) are 「19 items」 (「19 个项目」).
    private static func askedDeletion(_ button: ScreenElement, in screen: ScreenRead) -> Bool {
        screen.find(["to delete", "删除"], .contains, roles: ["StaticText", "Heading"]).contains { question in
            let t = ScreenRead.normal(question.text)
            return t.contains("oneflow") && ["photo", "照片", "video", "视频", "item", "项目"].contains { t.contains($0) }
        }
    }

    // MARK: Photos

    static func authorize() async throws {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        switch status {
        case .authorized: return
        case .limited:
            throw PublishFailure(reason: "相册权限是「有限访问」：请在「设置 › OneFlow › 照片」里选「完全访问」", needsOwner: true)
        default:
            throw PublishFailure(reason: "没有相册权限：请在「设置 › OneFlow › 照片」里选「完全访问」", needsOwner: true)
        }
    }

    /// The album 「OneFlow 发布」, made when there is none.
    static func albumCollection() async throws -> PHAssetCollection {
        if let found = findAlbum() { return found }
        let made = Box<String>()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                made.value = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                    .placeholderForCreatedAssetCollection.localIdentifier
            }
        } catch {
            throw PublishFailure(reason: "建不了相簿「\(title)」：\(error.localizedDescription)")
        }
        if let id = made.value, let album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject {
            return album
        }
        guard let album = findAlbum() else { throw PublishFailure(reason: "建了相簿「\(title)」却找不到它") }
        return album
    }

    static func findAlbum() -> PHAssetCollection? {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "title = %@", title)
        return PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: options).firstObject
    }

    /// One change: the album's photos out of the album (they stay in the library), the new ones in, in order.
    static func replace(in album: PHAssetCollection, with items: [Item], minuteLabels: Bool = false) async throws -> [String] {
        let old = PHAsset.fetchAssets(in: album, options: nil)
        let dates: [Date]
        if minuteLabels {
            dates = freeMinutes(items.count)
            guard dates.count == items.count else { throw PublishFailure(reason: "图库里接下来一天的每一分钟都有照片，排不出本单每张各自的拍摄时间") }
        } else {
            let base = Date().addingTimeInterval(-Double(items.count + 1))
            dates = items.indices.map { base.addingTimeInterval(Double($0)) }
        }
        let ids = Box<[String]>()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                guard let change = PHAssetCollectionChangeRequest(for: album) else { return }
                if old.count > 0 { change.removeAssets(old) }
                var placeholders: [PHObjectPlaceholder] = []
                for (i, item) in items.enumerated() {
                    let request = PHAssetCreationRequest.forAsset()
                    request.creationDate = dates[i]
                    let options = PHAssetResourceCreationOptions()
                    options.shouldMoveFile = false
                    request.addResource(with: .photo, fileURL: item.still, options: options)
                    if let video = item.video {
                        request.addResource(with: .pairedVideo, fileURL: video, options: options)
                    }
                    if let p = request.placeholderForCreatedAsset { placeholders.append(p) }
                }
                change.addAssets(placeholders as NSArray)
                ids.value = placeholders.map(\.localIdentifier)
            }
        } catch {
            let live = items.contains { $0.video != nil }
            throw PublishFailure(reason: live ? "存不进相簿（实况照片可能配不上对）：\(error.localizedDescription)" : "存不进相簿：\(error.localizedDescription)")
        }
        guard let saved = ids.value, saved.count == items.count else { throw PublishFailure(reason: "存进相簿的张数不对") }
        return saved
    }

    static func freeMinutes(_ count: Int, after now: Date = Date()) -> [Date] {
        guard count > 0, let current = Calendar.current.dateInterval(of: .minute, for: now)?.start else { return [] }
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "creationDate >= %@", current as NSDate)
        var taken = Set<Int>()
        PHAsset.fetchAssets(with: options).enumerateObjects { asset, _, _ in
            if let d = asset.creationDate { taken.insert(Int((d.timeIntervalSince(current) / 60).rounded(.down))) }
        }
        var out: [Date] = []
        var k = 1
        while out.count < count, k <= 24 * 60 {
            if !taken.contains(k) { out.append(current.addingTimeInterval(Double(k) * 60 + 30)) }
            k += 1
        }
        return out
    }

    /// Every asset is there, and each Live one really is a Live Photo.
    static func check(_ ids: [String], expected items: [Item]) throws {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var byID: [String: PHAsset] = [:]
        fetched.enumerateObjects { asset, _, _ in byID[asset.localIdentifier] = asset }
        for (i, id) in ids.enumerated() {
            guard let asset = byID[id] else { throw PublishFailure(reason: "第 \(i + 1) 张没有存进相簿") }
            if items[i].video != nil, !asset.mediaSubtypes.contains(.photoLive) {
                throw PublishFailure(reason: "第 \(i + 1) 张没有存成实况照片，已停下（不会当静态图发）")
            }
        }
        guard let album = findAlbum(), PHAsset.fetchAssets(in: album, options: nil).count == ids.count else {
            throw PublishFailure(reason: "相簿「\(title)」里的张数和这条不一样")
        }
    }

    /// The newest additions must still be exactly the copies returned by our PhotoKit transaction.
    /// Use the system album's insertion order, including videos and photos synced with old shooting dates.
    static func verifyRecent(_ ids: [String], checkOrder: Bool = false) throws {
        guard !ids.isEmpty, Set(ids).count == ids.count,
              let collection = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumRecentlyAdded, options: nil).firstObject
        else { throw PublishFailure(reason: "读不到本单的最近保存记录，已停止选图") }
        let recent = PHAsset.fetchAssets(in: collection, options: nil)
        guard recent.count >= ids.count else { throw PublishFailure(reason: "最近保存里的照片不足，已停止选图") }
        let tail = (recent.count - ids.count..<recent.count).map { recent.object(at: $0).localIdentifier }
        guard Set(tail) == Set(ids) else { throw PublishFailure(reason: "最近保存的照片与本单不符，可能有其他照片或视频刚加入，已停止选图") }
        if checkOrder {
            // A picker may sort Recents by shooting date or by insertion. Accept a grid
            // position only when both Photos orders identify the very same local asset.
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            options.fetchLimit = ids.count
            let byDate = PHAsset.fetchAssets(with: options)
            let datedIDs = (0..<byDate.count).map { byDate.object(at: $0).localIdentifier }
            guard tail == ids, datedIDs.reversed().elementsEqual(ids) else {
                throw PublishFailure(reason: "小红书最近项目按拍摄时间与保存时间排列的照片不一致，已停止选图")
            }
        }
    }

    // MARK: Live Photo pairing

    /// QuickTime metadata `com.apple.quicktime.content.identifier` of the paired video.
    static func contentIdentifier(ofVideo url: URL) async throws -> String? {
        let asset = AVURLAsset(url: url)
        let items: [AVMetadataItem]
        do {
            items = try await asset.load(.metadata)
        } catch {
            throw PublishFailure(reason: "读不了实况视频 \(url.lastPathComponent)：\(error.localizedDescription)")
        }
        let tagged = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .quickTimeMetadataContentIdentifier)
        for item in tagged {
            if let s = try? await item.load(.stringValue), !s.isEmpty { return s }
        }
        for item in items where (item.key as? String) == "com.apple.quicktime.content.identifier" {
            if let s = try? await item.load(.stringValue), !s.isEmpty { return s }
        }
        return nil
    }

    /// The still with the identifier in its Apple maker note (key 17), which is how Photos pairs it with the video.
    static func writeStill(_ source: URL, identifier: String, to destination: URL) throws {
        guard let src = CGImageSourceCreateWithURL(source as CFURL, nil),
              let dest = CGImageDestinationCreateWithURL(destination as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw PublishFailure(reason: "读不了图片 \(source.lastPathComponent)")
        }
        var properties = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        var maker = (properties[kCGImagePropertyMakerAppleDictionary] as? [String: Any]) ?? [:]
        maker["17"] = identifier
        properties[kCGImagePropertyMakerAppleDictionary] = maker
        properties[kCGImageDestinationLossyCompressionQuality] = 0.95
        CGImageDestinationAddImageFromSource(dest, src, 0, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw PublishFailure(reason: "写不了实况的静态图 \(source.lastPathComponent)") }
        // Read it back: the identifier must be there, or Photos keeps the two apart.
        guard let back = CGImageSourceCreateWithURL(destination as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(back, 0, nil) as? [CFString: Any],
              let apple = props[kCGImagePropertyMakerAppleDictionary] as? [String: Any],
              apple["17"] as? String == identifier else {
            throw PublishFailure(reason: "实况的配对标识没写进 \(source.lastPathComponent)")
        }
    }

    /// A value set inside a Photos change block.
    private final class Box<T>: @unchecked Sendable { var value: T? }

    /// A value carried into a Photos change block.
    private final class Unsafe<T>: @unchecked Sendable {
        let value: T
        init(_ value: T) { self.value = value }
    }
}
