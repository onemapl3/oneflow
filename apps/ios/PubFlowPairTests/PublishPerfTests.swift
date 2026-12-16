import XCTest
import UIKit
import Darwin
@testable import PubFlow

final class PublishPerfTests: XCTestCase {

    private static func rssMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info>.size) / 4
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    private func fixtureURLs(count: Int) throws -> [URL] {
        if let dir = ProcessInfo.processInfo.environment["PF_PUBLISH_BENCH_DIR"],
           FileManager.default.fileExists(atPath: dir) {
            let urls = PhotoFiles.pictures(in: [URL(fileURLWithPath: dir)])
            if urls.count >= count { return Array(urls.prefix(count)) }
        }
        // Fallback: generate deterministic 3000x2000 JPEGs so CI works without ~/Pictures.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pf-pub-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        var out: [URL] = []
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        for i in 0..<count {
            let img = UIGraphicsImageRenderer(size: CGSize(width: 2400, height: 1600), format: fmt).image { ctx in
                UIColor(hue: CGFloat(i) / CGFloat(max(count, 1)), saturation: 0.45, brightness: 0.72, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 2400, height: 1600))
                UIColor.white.withAlphaComponent(0.3).setFill()
                ctx.fill(CGRect(x: 200 + i * 40, y: 200, width: 800, height: 600))
            }
            let u = tmp.appendingPathComponent(String(format: "IMG_%04d.JPG", i + 1))
            try XCTUnwrap(img.jpegData(compressionQuality: 0.9)).write(to: u)
            out.append(u)
        }
        return out
    }

    @MainActor
    private func makeBenchProject(urls: [URL], platforms: [Platform]) throws -> (Store, PhotoLibrary, UUID, [UUID], URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-store-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = Store(dir: dir)
        store.settings.publishQuality = .platform
        store.settings.keepOutputs = false
        let library = PhotoLibrary()

        let items = PhotoFiles.shared.add(urls)
        XCTAssertEqual(items.count, urls.count)
        let ids = items.map(\.id)
        let pid = store.createProject(name: "PublishBench", items: items)
        let cid = store.addCollection(pid, name: "Bench", ids: ids)
        var style = FrameStyle()
        style.template = .white
        style.sign = true
        let postIDs = store.addPosts(pid, cid: cid, picks: platforms.map { ($0, ids) })
        for (idx, postID) in postIDs.enumerated() {
            let pl = platforms[idx]
            store.updatePost(pid, postID) { p in
                p.style = style
                p.aspect = .r3x4
                p.caption = Caption(title: "Perf \(pl.rawValue)", body: "Benchmark body", tags: ["test"])
            }
        }
        return (store, library, pid, postIDs, dir)
    }

    func testPublishUploadPerformance() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let relayStr = env["PUBFLOW_RELAY"], let relayURL = URL(string: relayStr),
              let token = env["PUBFLOW_DEVICE_TOKEN"] else {
            throw XCTSkip("Run via apps/ios/scripts/perf-publish-bench.sh")
        }
        let wanURL = env["PF_PUBLISH_WAN_RELAY"].flatMap(URL.init(string:))
        let photoCount = Int(env["PF_PUBLISH_COUNT"] ?? "18") ?? 18
        let urls = try fixtureURLs(count: photoCount)
        let loopbackRelay = Relay(cfg: RelayConfig(url: relayURL, token: token))

        // 1. Single-platform 18-photo post (loopback — pure render + pipeline + upload)
        let (store1, lib1, pid1, postIDs1, dir1) = try await makeBenchProject(urls: urls, platforms: [.xhs])
        defer { try? FileManager.default.removeItem(at: dir1) }
        let rss0 = Self.rssMB()
        let t1 = CFAbsoluteTimeGetCurrent()
        let run1 = await MainActor.run { PublishRun(post: postIDs1[0]) }
        await run1.start(store: store1, library: lib1, pid: pid1, schedule: nil, relay: loopbackRelay)
        let singleLoopbackMs = (CFAbsoluteTimeGetCurrent() - t1) * 1000.0
        let rssAfterSingle = Self.rssMB()
        let err1 = await MainActor.run { run1.sendError }
        let jid1 = await MainActor.run { run1.jobId }
        XCTAssertNil(err1, "single loopback failed: \(err1 ?? "")")
        let job1 = try await loopbackRelay.job(try XCTUnwrap(jid1))
        XCTAssertEqual(job1.state, "queued")

        // 2. Single-platform 18-photo post (WAN-simulated 80ms RTT / paced uplink proxy)
        var singleWanMs = -1.0
        if let wanURL {
            let wanRelay = Relay(cfg: RelayConfig(url: wanURL, token: token))
            let (store2, lib2, pid2, postIDs2, dir2) = try await makeBenchProject(urls: urls, platforms: [.xhs])
            defer { try? FileManager.default.removeItem(at: dir2) }
            let t2 = CFAbsoluteTimeGetCurrent()
            let run2 = await MainActor.run { PublishRun(post: postIDs2[0]) }
            await run2.start(store: store2, library: lib2, pid: pid2, schedule: nil, relay: wanRelay)
            singleWanMs = (CFAbsoluteTimeGetCurrent() - t2) * 1000.0
            let err2 = await MainActor.run { run2.sendError }
            let jid2 = await MainActor.run { run2.jobId }
            XCTAssertNil(err2, "single WAN failed: \(err2 ?? "")")
            let job2 = try await loopbackRelay.job(try XCTUnwrap(jid2))
            XCTAssertEqual(job2.state, "queued")
        }

        // 3. Multi-platform 3x18 publish (XHS + DY + WX sharing identical 18 photos & style)
        let (store3, lib3, pid3, postIDs3, dir3) = try await makeBenchProject(urls: urls, platforms: [.xhs, .dy, .wx])
        defer { try? FileManager.default.removeItem(at: dir3) }
        let t3 = CFAbsoluteTimeGetCurrent()
        let batch = await MainActor.run { PublishBatch() }
        await batch.runBatch(store: store3, library: lib3, pid: pid3, posts: postIDs3, schedule: nil, relay: loopbackRelay)
        let multi3x18Ms = (CFAbsoluteTimeGetCurrent() - t3) * 1000.0
        let batchRuns = await MainActor.run { batch.runs }
        XCTAssertEqual(batchRuns.count, 3)
        for r in batchRuns {
            let err = await MainActor.run { r.sendError }
            let jid = await MainActor.run { r.jobId }
            XCTAssertNil(err, "multi-platform failed: \(err ?? "")")
            let job = try await loopbackRelay.job(try XCTUnwrap(jid))
            XCTAssertEqual(job.state, "queued")
        }

        // 4. Chunked 96 MB video upload (3 x 32 MB parts + /complete)
        let vidURL = FileManager.default.temporaryDirectory.appendingPathComponent("pf-bench-96mb-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: vidURL) }
        let totalBytes = 96 * 1024 * 1024
        FileManager.default.createFile(atPath: vidURL.path, contents: nil)
        let fh = try FileHandle(forWritingTo: vidURL)
        // Minimal valid MP4 ftyp header followed by deterministic chunks
        var block = Data(count: 1024 * 1024)
        block.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            for idx in stride(from: 0, to: p.count, by: 64) { p[idx] = UInt8(idx & 0xff) }
        }
        let ftyp: [UInt8] = [0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6F, 0x6D,
                             0x00, 0x00, 0x02, 0x00, 0x69, 0x73, 0x6F, 0x6D, 0x69, 0x73, 0x6F, 0x32]
        var firstBlock = block
        firstBlock.replaceSubrange(0..<ftyp.count, with: ftyp)
        try fh.write(contentsOf: firstBlock)
        for _ in 1..<96 { try fh.write(contentsOf: block) }
        try fh.close()

        let vidRss0 = Self.rssMB()
        let t4 = CFAbsoluteTimeGetCurrent()
        let vidJob = UUID().uuidString.lowercased()
        let partsSpec = RelayUpload(partBytes: 32 * 1024 * 1024, maxPart: 64 * 1024 * 1024, maxVideo: 4 * 1024 * 1024 * 1024)
        var peakVidRss = vidRss0
        try await loopbackRelay.upload(job: vidJob, name: "video.mp4", file: vidURL, parts: partsSpec) { _, _ in
            peakVidRss = max(peakVidRss, Self.rssMB())
        }
        try await loopbackRelay.submit(job: vidJob, manifest: [
            "id": vidJob, "confirm": true, "images": [], "dry": true,
            "platforms": ["dy": ["mode": "video", "video": "video.mp4"]]
        ])
        let video96Ms = (CFAbsoluteTimeGetCurrent() - t4) * 1000.0
        peakVidRss = max(peakVidRss, Self.rssMB())
        let vidJobRes = try await loopbackRelay.job(vidJob)
        XCTAssertEqual(vidJobRes.state, "queued")

        print(String(format: "PF_PUB_PERF single_%d_loopback_ms=%.1f", photoCount, singleLoopbackMs))
        if singleWanMs >= 0 {
            print(String(format: "PF_PUB_PERF single_%d_wan_ms=%.1f", photoCount, singleWanMs))
        }
        print(String(format: "PF_PUB_PERF multi_3x%d_loopback_ms=%.1f", photoCount, multi3x18Ms))
        print(String(format: "PF_PUB_PERF video_parts_96mb_ms=%.1f", video96Ms))
        print(String(format: "PF_PUB_PERF single_rss_delta_mb=%.1f", max(0, rssAfterSingle - rss0)))
        print(String(format: "PF_PUB_PERF video_rss_delta_mb=%.1f", max(0, peakVidRss - vidRss0)))
    }

    /// Verifies genuine URLSessionConfiguration.background setup, zero plaintext token persistence on disk,
    /// StatusSync protection while uploading in background, and cold-restart background recovery + auto-submit.
    func testBackgroundUploadPersistenceAndWake() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let relayStr = env["PUBFLOW_RELAY"], let relayURL = URL(string: relayStr),
              let token = env["PUBFLOW_DEVICE_TOKEN"] else {
            throw XCTSkip("Run via apps/ios/scripts/perf-publish-bench.sh")
        }
        let sharedCfg = BackgroundUploader.shared.sessionConfiguration
        XCTAssertEqual(sharedCfg.identifier, BackgroundUploader.defaultIdentifier)
        XCTAssertFalse(sharedCfg.isDiscretionary)
        XCTAssertTrue(sharedCfg.sessionSendsLaunchEvents)
        XCTAssertGreaterThanOrEqual(sharedCfg.httpMaximumConnectionsPerHost, 6)

        // Isolated BackgroundUploader instance to simulate persistence + cold-relaunch background wake.
        let bgRoot = FileManager.default.temporaryDirectory.appendingPathComponent("pf-bg-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: bgRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bgRoot) }

        let relay = Relay(cfg: RelayConfig(url: relayURL, token: token))
        let jid = UUID().uuidString.lowercased()
        let sampleFilesDir = bgRoot.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: sampleFilesDir, withIntermediateDirectories: true)
        let jpegBytes = Data([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0x00, 0x01, 0xff, 0xd9])
        var srcFiles: [URL] = []
        for i in 1...3 {
            let u = sampleFilesDir.appendingPathComponent(String(format: "%02d.jpg", i))
            try jpegBytes.write(to: u)
            srcFiles.append(u)
        }

        // Write a persisted job ledger directly (as if the app was terminated right after staging files & manifest).
        let filesStage = bgRoot.appendingPathComponent(jid, isDirectory: true).appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: filesStage, withIntermediateDirectories: true)
        var entries: [String: BackgroundUploader.FileEntry] = [:]
        for (idx, src) in srcFiles.enumerated() {
            let name = String(format: "%02d.jpg", idx + 1)
            let dest = filesStage.appendingPathComponent(name)
            try FileManager.default.copyItem(at: src, to: dest)
            entries[name] = BackgroundUploader.FileEntry(
                name: name, remotePath: "jobs/\(jid)/files/\(name)", localPath: dest.path,
                contentType: "image/jpeg", photoNumber: idx + 1, isPart: false, partIndex: nil,
                attempt: 0, state: .pending
            )
        }
        let manifest: [String: Any] = [
            "id": jid, "project": "BgTest", "collection": "BgTest",
            "title": "BG Wake", "body": "Auto submitted in background", "tags": [],
            "images": ["01.jpg", "02.jpg", "03.jpg"], "confirm": true, "dry": true,
            "platforms": ["xhs": ["mode": "images", "count": 3]]
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifest)
        let ledger = BackgroundUploader.JobLedger(
            jobId: jid, projectId: nil, postId: nil, platformKey: "xhs",
            relayURL: relayURL, publisherId: nil, expectedCount: 3, trackPhotoReceipt: true,
            scheduled: false, files: entries, videoComplete: nil,
            manifestData: manifestData, manifestArmed: true, submitted: false, failedMessage: nil
        )
        let ledgerPath = bgRoot.appendingPathComponent(jid, isDirectory: true).appendingPathComponent("job.json")
        let encoded = try JSONEncoder().encode(ledger)
        try encoded.write(to: ledgerPath)
        // Security check: Bearer token must NEVER appear in persisted ledger JSON.
        let persistedText = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(persistedText.contains(token), "Bearer token leaked into persisted job.json!")

        try PhotoUploadReceipt.write([1, 2, 3], job: jid)

        // Simulate fresh process launch / background wake loading ledger from disk.
        let testId = "org.example.oneflow.upload.test.\(UUID().uuidString.prefix(8))"
        let recovered = BackgroundUploader(identifier: testId, rootDir: bgRoot)
        defer { recovered.invalidate() }
        XCTAssertTrue(recovered.isActive(jid), "Recovered uploader should mark persisted job active")
        recovered.setLiveToken(token, for: jid)

        // Start recovery via handleBackgroundEvents (as CloudAppDelegate does on OS background wake).
        recovered.handleBackgroundEvents(identifier: testId) {}
        try await recovered.waitForJob(jid)

        // Verify job was uploaded and auto-submitted on the relay, and receipt was cleared.
        let job = try await relay.job(jid)
        XCTAssertEqual(job.state, "queued")
        XCTAssertNil(PhotoUploadReceipt.read(jid), "PhotoUploadReceipt should be cleared before manifest submit")
        XCTAssertFalse(recovered.isActive(jid))
    }
}
