import Foundation

/// 水印套件 sent from the Mac (apps/ios/scripts/mark_to_app.py). The Mac copies a folder into this app's
/// `Documents/marks/<name>/` over USB or Wi-Fi (`xcrun devicectl device copy to … --domain-type appDataContainer`):
/// kit.json and the files it names, then an empty `ready`, so a folder still being copied is left alone. When the app
/// comes to the front it installs each ready kit into Application Support/PubFlow/marks/kits/<id>/ (an older copy of
/// the same kit is replaced), makes it the signature when kit.json says `"use": true`, writes `result.json` and moves
/// the folder to `marks/done/`, where the Mac reads the result.
enum MarkInbox {
    static var root: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("marks", isDirectory: true)
    }

    /// Ready folders, oldest name first.
    static func pending(in root: URL = root) -> [URL] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return [] }
        return dirs
            .filter { $0.lastPathComponent != "done" && fm.fileExists(atPath: $0.appendingPathComponent("ready").path) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Installs one folder. Returns the kit and whether it asks to become the signature.
    static func install(_ dir: URL) throws -> (kit: MarkKit, use: Bool) {
        let kit = try MarkKits.install(from: dir)
        let raw = (try? JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("kit.json")))) as? [String: Any]
        return (kit, (raw?["use"] as? Bool) ?? false)
    }

    @MainActor private static var running = false

    @MainActor
    static func importPending(store: Store, toaster: Toaster) async {
        // Nothing can be saved this run (`Store.blocked`): the kits wait, untouched.
        guard !running, !store.saveBlocked else { return }
        running = true
        defer { running = false }
        for dir in pending() {
            var result: [String: Any] = ["time": ISO8601DateFormatter().string(from: Date())]
            do {
                let (kit, use) = try install(dir)
                result["state"] = "done"
                result["kit"] = kit.id
                result["version"] = kit.version
                if use {
                    store.settings.signature.kit = kit.id
                    store.flush()
                    result["signature"] = kit.id
                }
                let have = store.settings.savedMarks ?? []
                let pictures = MarkKits.pictureMarks(kit).filter { p in !have.contains { $0.id == p.id || $0.mark.source == p.mark.source } }
                if !pictures.isEmpty { store.settings.savedMarks = have + pictures }
                MarkSync.shared.soon()
                toaster.show("已安装 Mac 发来的水印套件「\(kit.name)」")
            } catch {
                result["state"] = "failed"
                result["message"] = error.localizedDescription
                toaster.show("水印套件安装失败：\(error.localizedDescription)")
            }
            finish(dir, result: result)
        }
    }

    static func finish(_ dir: URL, result: [String: Any]) {
        let fm = FileManager.default
        if let json = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
            try? json.write(to: dir.appendingPathComponent("result.json"))
        }
        let done = dir.deletingLastPathComponent().appendingPathComponent("done", isDirectory: true)
        try? fm.createDirectory(at: done, withIntermediateDirectories: true)
        let target = done.appendingPathComponent(dir.lastPathComponent, isDirectory: true)
        try? fm.removeItem(at: target)
        if (try? fm.moveItem(at: dir, to: target)) == nil {
            try? fm.removeItem(at: dir.appendingPathComponent("ready"))  // never install the same folder twice
        }
    }
}
