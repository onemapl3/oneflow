#if DEBUG
import AVFoundation
import Photos
import SwiftUI

enum ExportCheck {
    static let on = ProcessInfo.processInfo.arguments.contains("-pfExportCheck")

    /// The app's memory in use, in MB (what the system counts against it).
    static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    private final class Peak: @unchecked Sendable {
        var mb = 0.0
        var running = true
    }

    /// Runs `work` while sampling memory every 0.25 s; the seconds it took and the peak.
    static func measure(_ work: () async throws -> String) async -> String {
        let peak = Peak()
        peak.mb = footprintMB()
        let start = footprintMB()
        let sampler = Task.detached {
            while peak.running {
                peak.mb = max(peak.mb, footprintMB())
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        let t0 = Date()
        var out: String
        do { out = try await work() } catch { out = "失败：\(error.localizedDescription)" }
        peak.running = false
        sampler.cancel()
        return String(format: "%@ · 用时 %.1f 秒 · 内存 %.0f → 峰值 %.0f MB", out, Date().timeIntervalSince(t0), start, peak.mb)
    }

    static func isLocal(_ a: PHAsset) async -> Bool {
        let o = PHVideoRequestOptions()
        o.isNetworkAccessAllowed = false
        o.deliveryMode = .fastFormat
        return await withCheckedContinuation { cont in
            PHImageManager.default().requestAVAsset(forVideo: a, options: o) { av, _, info in
                let cloud = (info?[PHImageResultIsInCloudKey] as? Bool) ?? false
                cont.resume(returning: av != nil && !cloud)
            }
        }
    }

    static func mb(_ url: URL) -> Double { Double(Clip.size(url)) / 1_048_576 }

    static func exportAsset(_ a: PHAsset) async -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("export-check.mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        return await measure {
            let made = try await Clip.export(a, to: url)
            return String(format: "%.0f×%.0f %@ → %.1f MB (%@)", Double(a.pixelWidth), Double(a.pixelHeight), Clip.time(a.duration), mb(url), "\(made)")
        }
    }
}

struct ExportCheckView: View {
    @State private var lines: [String] = ["准备中"]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("视频导出自检").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, l in Text(l).font(.footnote.monospaced()).textSelection(.enabled) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityIdentifier("export-check-log")
        }
        .padding(20)
        .task { await run() }
    }

    private func say(_ s: String) {
        lines.append(s)
        print("PF-EXPORT", s)
        let url = URL.documentsDirectory.appendingPathComponent("export-check.log")
        let old = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        try? (old + s + "\n").write(to: url, atomically: true, encoding: .utf8)
    }

    private func run() async {
        lines = []
        say("start \(Date().formatted(date: .omitted, time: .standard)) · 内存 \(Int(ExportCheck.footprintMB())) MB")
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined { status = await PHPhotoLibrary.requestAuthorization(for: .readWrite) }
        guard status == .authorized || status == .limited else { say("没有照片访问权限"); return }
        let o = PHFetchOptions()
        o.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
        var videos: [PHAsset] = []
        PHAsset.fetchAssets(with: o).enumerateObjects { a, _, _ in videos.append(a) }
        say("相册里 \(videos.count) 个视频")
        // The classification (local or only in iCloud) of up to 60 of them, the long ones first.
        var local: [PHAsset] = [], cloud: [PHAsset] = []
        for a in videos.sorted(by: { $0.duration > $1.duration }).prefix(60) {
            if await ExportCheck.isLocal(a) { local.append(a) } else { cloud.append(a) }
        }
        say("其中本机有 \(local.count) 个，只在 iCloud 的 \(cloud.count) 个（只看了时长最长的 60 个）")
        let candidates = local.filter { $0.duration >= 60 }
        let a = candidates.filter { $0.duration <= 300 }.max { $0.duration < $1.duration } ?? candidates.min { $0.duration < $1.duration }
        if let a {
            say("本机视频 \(Clip.time(a.duration))：导出中…")
            say("本机视频：" + (await ExportCheck.exportAsset(a)))
        } else {
            say("没有 1 分钟以上的本机视频")
        }
        if let c = cloud.min(by: { $0.duration < $1.duration }) {
            say("iCloud 视频 \(Clip.time(c.duration))：下载并导出中…")
            say("iCloud 视频：" + (await ExportCheck.exportAsset(c)))
        } else {
            say("没有只在 iCloud 里的视频")
        }
        let file = URL.documentsDirectory.appendingPathComponent("check.mp4")
        if FileManager.default.fileExists(atPath: file.path) {
            let asset = AVURLAsset(url: file)
            let secs = (try? await asset.load(.duration).seconds) ?? 0
            say(String(format: "文件 check.mp4 %.1f MB %@：压缩中…", ExportCheck.mb(file), Clip.time(secs)))
            let out = FileManager.default.temporaryDirectory.appendingPathComponent("check-out.mp4")
            defer { try? FileManager.default.removeItem(at: out) }
            say("文件：" + (await ExportCheck.measure {
                try await Clip.transcode(asset, to: out)
                return String(format: "→ %.1f MB", ExportCheck.mb(out))
            }))
        }
        say("done")
    }
}
#endif
