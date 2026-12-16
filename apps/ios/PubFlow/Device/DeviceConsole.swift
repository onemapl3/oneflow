#if DEBUG || PUBFLOW_TESTING
import Photos
import UIKit

@MainActor
enum DeviceConsole {
    static let launchKey = "pfDeviceConsole"
    private static var running = false

    static func startIfAsked() {
        guard UserDefaults.standard.bool(forKey: launchKey), !running else { return }
        running = true
        Task { await run() }
    }

    private static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    private static func run() async {
        let setup = DeviceSetup.shared
        log("console: starting; supported \(setup.isSupported), paired \(setup.paired)")
        // A relaunch from the Mac ends the tunnel extension while its status can still read connected: ensureOn
        // starts it afresh.
        let on = await setup.loopback.ensureOn()
        log("console: loopback \(on ? "on" : setup.loopback.label)")
        KeepAlive.shared.start()
        let driver = setup.driver
        let cmd = documents.appendingPathComponent("cmd.json")
        var last = (try? Data(contentsOf: cmd)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            .flatMap { ($0["id"] as? String) ?? ($0["id"] as? Int).map(String.init) } ?? ""
        log("console: on")
        while true {
            try? await Task.sleep(for: .milliseconds(500))
            guard let data = try? Data(contentsOf: cmd),
                  let c = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = (c["id"] as? String) ?? (c["id"] as? Int).map(String.init), id != last,
                  let tool = c["tool"] as? String else { continue }
            last = id
            let started = Date()
            var text: String
            var jpeg: Data?
            switch tool {
            case "look":
                let full = (object(c["arguments"])?["full"] as? Bool) ?? false
                let answer = await driver.look(full: full)
                text = (answer.isError ? "ERROR\n" : "") + answer.text
                jpeg = answer.jpeg
            case "do":
                guard let actions = actionsText(c["arguments"]) else {
                    text = "ERROR\ndo: arguments need an actions array"
                    break
                }
                let answer = await driver.act(actions)
                text = (answer.isError ? "ERROR\n" : "") + answer.text
                jpeg = answer.jpeg
            case "open":
                // Not awaited: iOS may first ask "Open in WeChat?", answered by a later `do` (by element).
                let link = (c["arguments"] as? String) ?? (object(c["arguments"])?["url"] as? String) ?? ""
                if let url = URL(string: link), url.scheme != nil {
                    text = "open \(link): " + (driver.open(url) ? "asked" : "not asked (OneFlow is not in front)")
                } else {
                    text = "ERROR\nopen \(link): not a URL"
                }
            case "shot":
                let png = await driver.screenshot()
                try? png?.write(to: documents.appendingPathComponent("ans-\(id).png"))
                text = png.map { "shot: \($0.count / 1024) KB" } ?? "ERROR\nshot: none"
            case "restart":
                await driver.restart()
                text = "restart: done"
            case "check":
                let ok = await setup.check()
                text = (ok ? "" : "ERROR\n") + "check: \(setup.checkNote) (loopback \(setup.loopback.label), paired \(setup.paired))"
            case "login":
                // Documents/model-login.json (copied in with devicectl) becomes this device's ChatGPT sign-in; the file
                // is removed once read.
                let file = documents.appendingPathComponent("model-login.json")
                if let data = try? Data(contentsOf: file) {
                    try? FileManager.default.removeItem(at: file)
                    text = await SubscriptionModels.shared.adopt(data)
                } else {
                    text = "ERROR\nlogin: no model-login.json in Documents"
                }
            case "ask":
                // One model turn on pi's loop with this device's sign-in, no tools: the model's own error, word for word.
                do {
                    let brain = try await AgentModels.brain()
                    let loop = AgentLoop(brain: brain, tools: [])
                    var said = ""
                    let outcome = await loop.run("Say ok.", instructions: "Answer in one word.", maxTurns: 1) { said += $0 }
                    text = (outcome == .done ? "" : "ERROR\n") + "ask \(brain.model.id): \(outcome) · said \(said)"
                } catch {
                    text = "ERROR\nask: \(error.localizedDescription)"
                }
            case "newest-video":
                text = await newestVideo()
            case "delete-video":
                // Not awaited: iOS asks 「Allow OneFlow to delete this video?」, answered by a later `do` (by element).
                guard let local = object(c["arguments"])?["id"] as? String,
                      let asset = PHAsset.fetchAssets(withLocalIdentifiers: [local], options: nil).firstObject else {
                    text = "ERROR\ndelete-video: no video with that id"
                    break
                }
                PHPhotoLibrary.shared().performChanges({ PHAssetChangeRequest.deleteAssets([asset] as NSArray) }) { ok, error in
                    Task { @MainActor in log("console: delete-video \(ok ? "deleted" : "not deleted: \(error?.localizedDescription ?? "")")") }
                }
                text = "delete-video: asked"
            case "save-test-photos":
                text = await saveTestPhotos()
            case "delete-test-photos":
                let ids = ((try? String(contentsOf: testPhotoIDs, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
                let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
                guard assets.count > 0 else { text = "ERROR\ndelete-test-photos: none of the saved test photos is there"; break }
                PHPhotoLibrary.shared().performChanges({ PHAssetChangeRequest.deleteAssets(assets) }) { ok, error in
                    Task { @MainActor in log("console: delete-test-photos \(ok ? "deleted" : "not deleted: \(error?.localizedDescription ?? "")")") }
                }
                text = "delete-test-photos: asked for \(assets.count)"
            case "recent":
                text = recent((object(c["arguments"])?["count"] as? Int) ?? 40)
            case "delete-ids":
                let ids = (object(c["arguments"])?["ids"] as? [String]) ?? []
                let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
                var outside: [String] = []
                assets.enumerateObjects { a, _, _ in if albums(a).contains(where: { !$0.hasPrefix("OneFlow") }) { outside.append(a.localIdentifier) } }
                guard assets.count == ids.count, !ids.isEmpty, outside.isEmpty else {
                    text = "ERROR\ndelete-ids: \(assets.count) of \(ids.count) found; in an album not OneFlow's: \(outside)"
                    break
                }
                PHPhotoLibrary.shared().performChanges({ PHAssetChangeRequest.deleteAssets(assets) }) { ok, error in
                    Task { @MainActor in log("console: delete-ids \(ok ? "deleted" : "not deleted: \(error?.localizedDescription ?? "")")") }
                }
                text = "delete-ids: asked for \(assets.count)"
            case "clean-test-files":
                text = cleanTestFiles(answer: id)
            case "setting":
                guard let a = object(c["arguments"]), let key = a["key"] as? String, !key.isEmpty else {
                    text = "ERROR\nsetting: arguments need a key"
                    break
                }
                let was = UserDefaults.standard.object(forKey: key).map { "\($0)" } ?? "unset"
                if let value = a["bool"] as? Bool { UserDefaults.standard.set(value, forKey: key) }
                text = "setting \(key): \(was) → \(UserDefaults.standard.object(forKey: key).map { "\($0)" } ?? "unset")"
            case "screen":
                let a = object(c["arguments"]) ?? [:]
                if let on = a["standby"] as? Bool { PublisherMode.shared.standby = on }
                if a["wake"] as? Bool == true { StandbyScreen.shared.wake() }
                if a["standby"] != nil || a["wake"] != nil { try? await Task.sleep(for: .milliseconds(800)) }
                text = StandbyScreen.shared.probe + "\n" + StandbyScreen.shared.line + "\nstatus: " + PublisherMode.shared.statusText
            default:
                text = "ERROR\nunknown tool \(tool): look, do, open, shot, restart, check, login, ask, newest-video, delete-video, save-test-photos, delete-test-photos, recent, delete-ids, clean-test-files, setting or screen"
            }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            try? jpeg?.write(to: documents.appendingPathComponent("ans-\(id).jpg"))
            try? "\(text)\n(\(ms) ms)".write(to: documents.appendingPathComponent("ans-\(id).txt"), atomically: true, encoding: .utf8)
            log("console: \(id) \(tool) \(ms) ms")
        }
    }

    private static var testPhotoIDs: URL { documents.appendingPathComponent("test-photos.txt") }

    /// Documents/test-photos/ into an album of their own, in name order, Live where an NN.mov lies beside NN.jpg.
    private static func saveTestPhotos() async -> String {
        let folder = documents.appendingPathComponent("test-photos")
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        let items = names.filter { ["jpg", "jpeg", "heic", "png"].contains(($0 as NSString).pathExtension.lowercased()) }.map { name in
            let stem = (name as NSString).deletingPathExtension
            let mov = names.first { ($0 as NSString).deletingPathExtension == stem && ($0 as NSString).pathExtension.lowercased() == "mov" }
            return PublishAlbum.Item(still: folder.appendingPathComponent(name), video: mov.map { folder.appendingPathComponent($0) })
        }
        guard !items.isEmpty else { return "ERROR\nsave-test-photos: no pictures in Documents/test-photos" }
        do {
            try await PublishAlbum.authorize()
            let name = "OneFlow 测试照片"
            let list = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil)
            var album: PHAssetCollection?
            list.enumerateObjects { c, _, stop in if c.localizedTitle == name { album = c; stop.pointee = true } }
            if album == nil {
                final class Made: @unchecked Sendable { var id = "" }
                let made = Made()
                try await PHPhotoLibrary.shared().performChanges {
                    made.id = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: name).placeholderForCreatedAssetCollection.localIdentifier
                }
                album = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [made.id], options: nil).firstObject
            }
            guard let album else { return "ERROR\nsave-test-photos: no album" }
            let ids = try await PublishAlbum.replace(in: album, with: items)
            try ids.joined(separator: "\n").write(to: testPhotoIDs, atomically: true, encoding: .utf8)
            let live = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
            var lives = 0
            live.enumerateObjects { a, _, _ in if a.mediaSubtypes.contains(.photoLive) { lives += 1 } }
            return "save-test-photos: \(ids.count) saved in 「\(name)」, \(lives) Live"
        } catch {
            return "ERROR\nsave-test-photos: \(error.localizedDescription)"
        }
    }

    private static func cleanTestFiles(answer id: String) -> String {
        let fm = FileManager.default
        var gone: [String] = []
        for name in (try? fm.contentsOfDirectory(atPath: documents.path)) ?? []
        where name == "test-photos" || name == "test-photos.txt" || name.hasPrefix("ans-") || name.hasPrefix("newest-video.") || name == "model-login.json" {
            if (try? fm.removeItem(at: documents.appendingPathComponent(name))) != nil { gone.append(name) }
        }
        let song = MusicStore.dir.appendingPathComponent("OneFlow 测试配乐.m4a")
        if (try? fm.removeItem(at: song)) != nil { gone.append("music/\(song.lastPathComponent)") }
        // save-test-photos' album, once its pictures are gone (delete-ids): iOS asks first; not awaited.
        var album: PHAssetCollection?
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: nil).enumerateObjects { c, _, stop in
            if c.localizedTitle == "OneFlow 测试照片" { album = c; stop.pointee = true }
        }
        if let album {
            let left = PHAsset.fetchAssets(in: album, options: nil).count
            if left == 0 {
                PHPhotoLibrary.shared().performChanges({ PHAssetCollectionChangeRequest.deleteAssetCollections([album] as NSArray) }) { ok, error in
                    Task { @MainActor in log("console: album \(ok ? "deleted" : "not deleted: \(error?.localizedDescription ?? "")")") }
                }
                gone.append("album 「OneFlow 测试照片」 (asked)")
            } else {
                gone.append("album 「OneFlow 测试照片」 kept: \(left) pictures in it")
            }
        }
        Task {
            try? await Task.sleep(for: .seconds(60))
            for name in ["cmd.json", "console.log", "ans-\(id).txt"] { try? fm.removeItem(at: documents.appendingPathComponent(name)) }
        }
        return "clean-test-files: \(gone.count) removed: \(gone.sorted().joined(separator: ", "))"
    }

    /// The last `count` additions to the library, newest last: id, shooting time, kind and the albums each is in (no pictures).
    private static func recent(_ count: Int) -> String {
        guard let added = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .smartAlbumRecentlyAdded, options: nil).firstObject else {
            return "ERROR\nrecent: no Recently Added"
        }
        let all = PHAsset.fetchAssets(in: added, options: nil)
        let f = ISO8601DateFormatter()
        f.timeZone = .current
        let lines = (max(0, all.count - count)..<all.count).map { i -> String in
            let a = all.object(at: i)
            let kind = a.mediaType == .video ? "video" : a.mediaSubtypes.contains(.photoLive) ? "live" : "photo"
            return "\(a.localIdentifier) \(a.creationDate.map(f.string) ?? "?") \(kind) [\(albums(a).joined(separator: ", "))]"
        }
        return "recent: library \(PHAsset.fetchAssets(with: nil).count)\n" + lines.joined(separator: "\n")
    }

    private static func albums(_ asset: PHAsset) -> [String] {
        var out: [String] = []
        PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil).enumerateObjects { c, _, _ in
            out.append(c.localizedTitle ?? "?")
        }
        return out
    }

    /// The library's newest video, its original file written to Documents (to be copied out with devicectl).
    private static func newestVideo() async -> String {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 1
        guard let asset = PHAsset.fetchAssets(with: .video, options: options).firstObject,
              let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .video }) else {
            return "ERROR\nnewest-video: no video in the library (access \(PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue))"
        }
        let ext = (resource.originalFilename as NSString).pathExtension.isEmpty ? "mp4" : (resource.originalFilename as NSString).pathExtension
        let out = documents.appendingPathComponent("newest-video.\(ext)")
        try? FileManager.default.removeItem(at: out)
        let request = PHAssetResourceRequestOptions()
        request.isNetworkAccessAllowed = true
        let error: Error? = await withCheckedContinuation { done in
            PHAssetResourceManager.default().writeData(for: resource, toFile: out, options: request) { done.resume(returning: $0) }
        }
        if let error { return "ERROR\nnewest-video: \(error.localizedDescription)" }
        let size = ((try? FileManager.default.attributesOfItem(atPath: out.path)[.size]) as? Int ?? 0) / 1024
        return "newest-video: \(out.lastPathComponent) \(size) KB, \(Int(asset.duration)) s, made \(asset.creationDate.map { ISO8601DateFormatter().string(from: $0) } ?? "?"), name \(resource.originalFilename), id \(asset.localIdentifier)"
    }

    /// `arguments` as an object, whether it came as one or as its JSON text.
    private static func object(_ value: Any?) -> [String: Any]? {
        if let dict = value as? [String: Any] { return dict }
        guard let text = value as? String, let data = text.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// The actions array's JSON text, from {"actions": [...]}, its text, or the bare array (or its text).
    private static func actionsText(_ value: Any?) -> String? {
        var parsed: Any? = value
        if let text = value as? String, let data = text.data(using: .utf8) { parsed = try? JSONSerialization.jsonObject(with: data) }
        if let dict = parsed as? [String: Any] { parsed = dict["actions"] }
        guard let array = parsed as? [Any], let data = try? JSONSerialization.data(withJSONObject: array) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func log(_ line: String) {
        let url = documents.appendingPathComponent("console.log")
        let data = Data("\(ISO8601DateFormatter().string(from: Date())) \(line)\n".utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(data)
            try? h.close()
        } else {
            try? data.write(to: url)
        }
    }
}
#endif
