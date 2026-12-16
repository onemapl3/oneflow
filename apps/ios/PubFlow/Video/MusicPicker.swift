import AVFoundation
import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

enum MusicStore {
    /// Where the songs are; tests point it elsewhere.
    nonisolated(unsafe) static var root: URL?

    static var dir: URL {
        let base = root ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let d = base.appendingPathComponent("PubFlow/music", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Imported songs, newest first.
    static func all() -> [URL] {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: .skipsHiddenFiles)) ?? []
        func date(_ u: URL) -> Date { (try? u.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast }
        return files.sorted { date($0) > date($1) }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var digests: [String: String] = [:]

    static func digest(_ url: URL, fresh: Bool = false) -> String? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let size = a[.size] as? Int ?? 0
        let date = (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let k = "\(url.path)|\(size)|\(date)"
        if !fresh {
            lock.lock()
            if let hit = digests[k] { lock.unlock(); return hit }
            lock.unlock()
        }
        guard let h = FileHandle(forReadingAtPath: url.path) else { return nil }
        defer { try? h.close() }
        var sha = SHA256()
        while let chunk = try? h.read(upToCount: 1 << 20), !chunk.isEmpty { sha.update(data: chunk) }
        let hex = sha.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
        lock.lock()
        digests[k] = hex
        lock.unlock()
        return hex
    }

    /// The song a music video names: the file `name` in the folder when it holds song `id` (or no id was kept), else the
    /// file that does; nil when neither is there.
    static func resolve(_ name: String?, id: String?) -> URL? {
        guard let name else { return nil }
        let u = dir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: u.path), id == nil || digest(u) == id { return u }
        guard let id else { return nil }
        return all().first { digest($0) == id }
    }

    /// Copies a file the person picked (from Files, iCloud Drive, …) into the music folder and returns the copy: the one
    /// already there when the folder holds the same song (by content), else a new file under a name not taken.
    static func importFile(_ src: URL) throws -> URL {
        let scoped = src.startAccessingSecurityScopedResource()
        defer { if scoped { src.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let size = (try? fm.attributesOfItem(atPath: src.path)[.size] as? Int) ?? -1
        let id = digest(src, fresh: true)
        if let id {
            // The same song again (under any name): reuse it.
            let same = all().filter { (try? fm.attributesOfItem(atPath: $0.path)[.size] as? Int) == size }.first { digest($0) == id }
            if let same {
                try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: same.path)
                remember(same, id)
                return same
            }
        }
        let dst = free(src.lastPathComponent)
        try fm.copyItem(at: src, to: dst)
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: dst.path)
        if let id { remember(dst, id) }
        return dst
    }

    /// `url` holds song `id` (just copied), so it is not read through again.
    private static func remember(_ url: URL, _ id: String) {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path) else { return }
        let k = "\(url.path)|\(a[.size] as? Int ?? 0)|\((a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        lock.lock()
        digests[k] = id
        lock.unlock()
    }

    /// `name` in the music folder, or 「name 2」, 「name 3」… when it is taken.
    static func free(_ name: String) -> URL {
        let fm = FileManager.default
        var dst = dir.appendingPathComponent(name)
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var i = 2
        while fm.fileExists(atPath: dst.path) {
            dst = dir.appendingPathComponent("\(stem) \(i)").appendingPathExtension(ext)
            i += 1
        }
        return dst
    }

    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    private static func key(_ collection: UUID) -> String { "pubflow.music.\(collection.uuidString)" }

    static func choice(for collection: UUID) -> URL? {
        guard let name = choiceName(for: collection) else { return nil }
        let u = dir.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    /// The song's name as it was remembered, whether or not the file is still there.
    static func choiceName(for collection: UUID) -> String? {
        UserDefaults.standard.string(forKey: key(collection))
    }

    static func setChoice(_ url: URL?, for collection: UUID) {
        setChoiceName(url?.lastPathComponent, for: collection)
    }

    static func setChoiceName(_ name: String?, for collection: UUID) {
        if let name { UserDefaults.standard.set(name, forKey: key(collection)) }
        else { UserDefaults.standard.removeObject(forKey: key(collection)) }
    }

    static func title(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent }

    // MARK: A video's sound

    static func videoSound(_ title: String) -> String? {
        guard let m = title.wholeMatch(of: #/(视频音频 \d{4}-\d{2}-\d{2} \d{4})( \d+)?/#) else { return nil }
        return String(m.1)
    }

    static func shown(_ title: String) -> String { videoSound(title) ?? title }

    nonisolated(unsafe) private static var lengths: [String: Double] = [:]

    /// How long the song is, seconds (read once per path and date); nil when it cannot be read.
    static func length(_ url: URL) -> Double? {
        let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        let k = "\(url.path)|\(date)"
        lock.lock()
        if let hit = lengths[k] { lock.unlock(); return hit }
        lock.unlock()
        guard let f = try? AVAudioFile(forReading: url), f.processingFormat.sampleRate > 0 else { return nil }
        let d = Double(f.length) / f.processingFormat.sampleRate
        lock.lock()
        lengths[k] = d
        lock.unlock()
        return d
    }

    static func isVideoSound(_ url: URL, _ stem: String, length: Double) -> Bool {
        guard videoSound(title(url)) == stem, let d = self.length(url) else { return false }
        return abs(d - length) < 0.1
    }

    static func recent() -> [URL] {
        var kept: [URL] = []
        for u in all() {
            if let stem = videoSound(title(u)), let d = length(u), kept.contains(where: { isVideoSound($0, stem, length: d) }) { continue }
            kept.append(u)
        }
        return kept
    }
}

/// A button that shows the chosen song and offers: pick a file, reuse an earlier song, or no music.
struct MusicPicker: View {
    @Binding var music: URL?
    @State private var importing = false
    @State private var tracks: [URL] = []
    @State private var error: String?

    var body: some View {
        Menu {
            Button {
                importing = true
            } label: {
                Label("从文件导入…", systemImage: "folder")
            }
            if !tracks.isEmpty {
                Section("最近使用") {
                    ForEach(tracks.prefix(12), id: \.self) { t in
                        Button {
                            music = t
                        } label: {
                            if t == music { Label(MusicStore.title(t), systemImage: "checkmark") } else { Text(MusicStore.title(t)) }
                        }
                    }
                }
            }
            if music != nil {
                Button(role: .destructive) {
                    music = nil
                } label: {
                    Label("移除音乐", systemImage: "speaker.slash")
                }
            }
        } label: {
            Label(music.map(MusicStore.title) ?? "选择音乐", systemImage: music == nil ? "music.note" : "music.note.list")
                .lineLimit(1)
        }
        .onAppear { tracks = MusicStore.all() }
        .filePanel(isPresented: $importing, types: [.audio]) { urls in
            do {
                music = try MusicStore.importFile(urls[0])
                tracks = MusicStore.all()
            } catch {
                self.error = "导入失败：\(error.localizedDescription)"
            }
        }
        .alert("音乐", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }
}
