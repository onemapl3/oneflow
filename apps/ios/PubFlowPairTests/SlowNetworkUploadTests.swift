import CryptoKit
import XCTest
@testable import PubFlow

final class SlowNetworkUploadTests: XCTestCase {

    // MARK: - Pure Unit Tests (Always Run in CI)

    func testRelayUploadChunkPolicy() {
        // Legacy live relay (without anyFile): still supports arbitrary chunk sizes for video.mp4!
        let liveRelay = RelayUpload(partBytes: 32 * 1024 * 1024, maxPart: 64 * 1024 * 1024, maxVideo: 4 * 1024 * 1024 * 1024)
        XCTAssertNil(liveRelay.anyFile)
        XCTAssertFalse(liveRelay.shouldChunk(name: "video.mp4", bytes: 1 * 1024 * 1024))
        XCTAssertFalse(liveRelay.shouldChunk(name: "video.mp4", bytes: 2 * 1024 * 1024))
        XCTAssertTrue(liveRelay.shouldChunk(name: "video.mp4", bytes: 25_506_351))
        XCTAssertEqual(liveRelay.chunkSize(for: 25_506_351), 1 * 1024 * 1024)
        XCTAssertEqual(liveRelay.chunkSize(for: 1_000_000_000), 2 * 1024 * 1024)
        XCTAssertEqual(liveRelay.chunkSize(for: 3_500_000_000), 4 * 1024 * 1024)
        // Non-video files must NOT chunk on an older relay that does not advertise anyFile=true.
        XCTAssertFalse(liveRelay.shouldChunk(name: "01.jpg", bytes: 12 * 1024 * 1024))
        XCTAssertFalse(liveRelay.shouldChunk(name: "01.mov", bytes: 15 * 1024 * 1024))

        // Upgraded relay with anyFile=true: chunks video.mp4, large 原图画质 NN.jpg, and large Live NN.mov.
        let newRelay = RelayUpload(partBytes: 32 * 1024 * 1024, maxPart: 64 * 1024 * 1024, maxVideo: 4 * 1024 * 1024 * 1024, anyFile: true)
        XCTAssertTrue(newRelay.shouldChunk(name: "01.jpg", bytes: 8 * 1024 * 1024))
        XCTAssertTrue(newRelay.shouldChunk(name: "01.mov", bytes: 12 * 1024 * 1024))
        XCTAssertFalse(newRelay.shouldChunk(name: "01.jpg", bytes: 1_500_000))
    }

    func testAdaptiveUploadWindowSlowAndFast() {
        // Slow 50 KB/s link: starts at 1, stays strictly at 1 even after many successes so connections never starve.
        var slow = AdaptiveUploadWindow(initial: 1, max: 4)
        XCTAssertEqual(slow.window, 1)
        for _ in 0..<10 {
            slow.recordSuccess(bytes: 1_048_576, duration: 20.5) // ~51 KB/s
            XCTAssertEqual(slow.window, 1, "Slow 50 KB/s uplink must keep concurrency at 1")
        }

        // Fast 20 MB/s link: ramps up quickly (1 -> 2 -> 4).
        var fast = AdaptiveUploadWindow(initial: 1, max: 4)
        fast.recordSuccess(bytes: 1_048_576, duration: 0.05) // ~20 MB/s
        XCTAssertEqual(fast.window, 2)
        fast.recordSuccess(bytes: 1_048_576, duration: 0.05)
        XCTAssertEqual(fast.window, 4)

        // Any disconnect collapses concurrency immediately back to 1.
        fast.recordFailure()
        XCTAssertEqual(fast.window, 1)
    }

    func testUploadResumeStorePersistenceAndFingerprint() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-resume-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileA = dir.appendingPathComponent("a.mp4")
        let fileB = dir.appendingPathComponent("b.mp4")
        var dataA = Data(repeating: 0x41, count: 300_000)
        try dataA.write(to: fileA)
        dataA[150_000] = 0x42
        try dataA.write(to: fileB)

        let fpA = try XCTUnwrap(UploadResumeStore.fingerprint(of: fileA))
        let fpB = try XCTUnwrap(UploadResumeStore.fingerprint(of: fileB))
        XCTAssertNotEqual(fpA, fpB, "Middle-of-file change must produce distinct fingerprint")

        let storeFile = dir.appendingPathComponent("resume.json")
        let store1 = UploadResumeStore(fileURL: storeFile)
        let key = UploadResumeStore.Key(
            postId: UUID(), platform: "xhs", relayURL: "https://example.test/api/",
            publisherId: "p_123", fileName: "video.mp4", fileSize: 300_000,
            fingerprint: fpA, partBytes: 1_048_576
        )
        store1.save(jobId: "job-abc-123", key: key)
        XCTAssertEqual(store1.lookup(key: key), "job-abc-123")

        // Reload from disk in a fresh instance
        let store2 = UploadResumeStore(fileURL: storeFile)
        XCTAssertEqual(store2.lookup(key: key), "job-abc-123")
        store2.clear(jobId: "job-abc-123")
        XCTAssertNil(store2.lookup(key: key))
    }

    func testUploadProgressFormattingHonesty() {
        let uploading = UploadProgress(
            sentBytes: 11_953_766, totalBytes: 26_738_688,
            doneParts: 11, totalParts: 26, resumedParts: 0,
            bytesPerSecond: 52_224, stage: .uploading
        )
        XCTAssertEqual(uploading.detailText, "11.4 / 25.5 MB · 44% · 51 KB/s")

        let retrying = UploadProgress(
            sentBytes: 11_534_336, totalBytes: 26_738_688,
            doneParts: 11, totalParts: 26, resumedParts: 0,
            bytesPerSecond: 0,
            stage: .retrying(part: 12, totalParts: 26, attempt: 2, maxAttempts: 8, waitSeconds: 2)
        )
        XCTAssertEqual(retrying.detailText, "11.0 / 25.5 MB · 网络断了，2 秒后接着传，已传的不用重来")

        let stalled = UploadProgress(
            sentBytes: 11_534_336, totalBytes: 26_738_688,
            doneParts: 11, totalParts: 26, resumedParts: 0,
            bytesPerSecond: 0,
            stage: .stalled(part: 12, totalParts: 26, quietSeconds: 15)
        )
        XCTAssertEqual(stalled.detailText, "11.0 / 25.5 MB · 15 秒没动静，在等网络")

        let assembling = UploadProgress(
            sentBytes: 26_738_688, totalBytes: 26_738_688,
            doneParts: 26, totalParts: 26, resumedParts: 0,
            bytesPerSecond: 0, stage: .assembling(totalParts: 26)
        )
        XCTAssertEqual(assembling.detailText, "传完了，正在收尾…")
    }

    // MARK: - Live Slow + Flaky Network Integration & Before/After Benchmark

    private static func sha256Hex(of url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var hasher = SHA256()
        while let chunk = try fh.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func makeSyntheticFile(at url: URL, sizeBytes: Int, header: [UInt8]) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        var block = Data(count: 256 * 1024)
        block.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            for i in 0..<p.count { p[i] = UInt8((i * 31 + 17) & 0xff) }
        }
        var written = 0
        var first = true
        while written < sizeBytes {
            let need = min(block.count, sizeBytes - written)
            var slice = block.prefix(need)
            if first {
                slice.replaceSubrange(0..<min(header.count, slice.count), with: header)
                first = false
            }
            try fh.write(contentsOf: slice)
            written += need
        }
    }

    private func resetProxyStats(controlURL: URL) async throws {
        var req = URLRequest(url: controlURL.appendingPathComponent("reset"))
        req.httpMethod = "POST"
        _ = try await URLSession.shared.data(for: req)
    }

    private func fetchProxyStats(controlURL: URL) async throws -> [String: Any] {
        let (data, _) = try await URLSession.shared.data(from: controlURL.appendingPathComponent("stats"))
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    func testSlowFlakyNetworkBeforeAfterAndResume() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let proxyStr = env["PF_SLOW_PROXY_URL"], let proxyURL = URL(string: proxyStr),
              let directStr = env["PF_DIRECT_RELAY_URL"], let directURL = URL(string: directStr),
              let controlStr = env["PF_SLOW_CONTROL_URL"], let controlURL = URL(string: controlStr),
              let token = env["PUBFLOW_DEVICE_TOKEN"],
              let relayDataDir = env["PF_RELAY_DATA_DIR"] else {
            throw XCTSkip("Run via apps/ios/scripts/perf-slow-upload-bench.sh")
        }

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pf-slow-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let slowRelay = Relay(cfg: RelayConfig(url: proxyURL, token: token))
        let directRelay = Relay(cfg: RelayConfig(url: directURL, token: token))

        // Locate real 25.5 MB music video if provided, otherwise synthesize a valid MP4 of requested size.
        let videoURL: URL
        if let fixture = env["PF_SLOW_VIDEO_PATH"], FileManager.default.fileExists(atPath: fixture) {
            videoURL = URL(fileURLWithPath: fixture)
        } else {
            let sizeMB = Double(env["PF_SLOW_VIDEO_MB"] ?? "4.5") ?? 4.5
            let synthetic = tmp.appendingPathComponent("video.mp4")
            let ftyp: [UInt8] = [0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6F, 0x6D,
                                 0x00, 0x00, 0x02, 0x00, 0x69, 0x73, 0x6F, 0x6D, 0x69, 0x73, 0x6F, 0x32]
            try Self.makeSyntheticFile(at: synthetic, sizeBytes: Int(sizeMB * 1024 * 1024), header: ftyp)
            videoURL = synthetic
        }
        let videoBytes = Clip.size(videoURL)
        let videoSHA = try Self.sha256Hex(of: videoURL)
        let skipBaseline = env["PF_SKIP_BASELINE"] == "1"

        // 1. BEFORE (Baseline): monolithic single PUT (simulating old sendVideo / 32 MB part > cut window)
        var beforeElapsed = 0.0
        var beforeFailed = false
        var beforeDrops = 0
        var beforeWireBytes = 0
        if !skipBaseline {
            try await resetProxyStats(controlURL: controlURL)
            let oldJob = UUID().uuidString.lowercased()
            let t0 = CFAbsoluteTimeGetCurrent()
            // Simulate old monolithic single-PUT behavior (parts: nil, 3 attempts max like old code)
            var attempts = 0
            while attempts < 3 {
                attempts += 1
                var req = URLRequest(url: proxyURL.appendingPathComponent("jobs/\(oldJob)/files/video.mp4"), timeoutInterval: 120)
                req.httpMethod = "PUT"
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                req.setValue("video/mp4", forHTTPHeaderField: "Content-Type")
                do {
                    let (data, resp) = try await URLSession.shared.upload(for: req, fromFile: videoURL)
                    try Relay.check(resp, data)
                    break
                } catch {
                    beforeFailed = true
                }
            }
            beforeElapsed = CFAbsoluteTimeGetCurrent() - t0
            let bStats = try await fetchProxyStats(controlURL: controlURL)
            beforeDrops = (bStats["forced_disconnects"] as? Int) ?? 0
            beforeWireBytes = (bStats["client_bytes"] as? Int) ?? 0
            // Confirm old monolithic upload NEVER produced a video or job on the relay.
            XCTAssertTrue(beforeFailed, "Baseline monolithic PUT should fail under slow+flaky proxy cut window")
            let relayVideo = URL(fileURLWithPath: relayDataDir).appendingPathComponent("jobs/\(oldJob)/files/video.mp4")
            XCTAssertFalse(FileManager.default.fileExists(atPath: relayVideo.path), "Baseline must not produce completed video")
            print(String(format: "PF_SLOW_BENCH before_failed=1 before_bytes=%d before_elapsed_s=%.2f before_drops=%d before_wire_bytes=%d",
                         videoBytes, beforeElapsed, beforeDrops, beforeWireBytes))
        }

        // 2. AFTER (New): Resumable chunked video.mp4 via BackgroundUploader + adaptive concurrency + honest progress
        try await resetProxyStats(controlURL: controlURL)
        let worker = try await slowRelay.worker()
        let uploadCap = try XCTUnwrap(worker.upload)
        XCTAssertEqual(uploadCap.anyFile, true)
        XCTAssertTrue(uploadCap.shouldChunk(name: "video.mp4", bytes: videoBytes))
        let chunkBytes = uploadCap.chunkSize(for: videoBytes)

        let afterJob = UUID().uuidString.lowercased()
        let progLock = NSLock()
        var sawUploadingBytes = false
        var maxReportedBytes: Int64 = 0
        var sawRetryStage = false
        var sawAssemblingStage = false
        var sampleProgressLines: [String] = []

        let manifest: [String: Any] = [
            "id": afterJob, "project": "SlowBench", "collection": "SlowBench",
            "title": "Slow Network Resumable Video", "body": "Dry run benchmark", "tags": ["test"],
            "images": [], "confirm": true, "dry": true,
            "platforms": ["xhs": ["mode": "video", "video": "video.mp4"]]
        ]
        let manifestData = try JSONSerialization.data(withJSONObject: manifest)

        let tAfter = CFAbsoluteTimeGetCurrent()
        try await BackgroundUploader.shared.uploadVideoParts(
            jobId: afterJob, relay: slowRelay, file: videoURL, partBytes: chunkBytes,
            manifestData: manifestData,
            onProgress: { prog in
                progLock.withLock {
                    if prog.sentBytes > 0 && prog.sentBytes < prog.totalBytes { sawUploadingBytes = true }
                    maxReportedBytes = max(maxReportedBytes, prog.sentBytes)
                    switch prog.stage {
                    case .retrying:
                        if !sawRetryStage { sampleProgressLines.append("RETRY: \(prog.detailText)") }
                        sawRetryStage = true
                    case .assembling:
                        if !sawAssemblingStage { sampleProgressLines.append("ASSEMBLE: \(prog.detailText)") }
                        sawAssemblingStage = true
                    case .uploading:
                        if sampleProgressLines.count < 3 && prog.sentBytes > 0 {
                            sampleProgressLines.append("UPLOAD: \(prog.detailText)")
                        }
                    case .stalled:
                        sampleProgressLines.append("STALL: \(prog.detailText)")
                    }
                }
            }
        )
        let afterElapsed = CFAbsoluteTimeGetCurrent() - tAfter
        let aStats = try await fetchProxyStats(controlURL: controlURL)
        let afterDrops = (aStats["forced_disconnects"] as? Int) ?? 0
        let afterWireBytes = (aStats["client_bytes"] as? Int) ?? 0
        let maxConcPuts = (aStats["max_concurrent_puts"] as? Int) ?? 0
        let partsGets = (aStats["parts_gets"] as? Int) ?? 0
        let partPuts = (aStats["part_puts"] as? Int) ?? 0
        let proxyKbps = (aStats["kbps"] as? Double) ?? 0

        let submittedJob = try await directRelay.job(afterJob)
        XCTAssertEqual(submittedJob.state, "queued")
        let assembledPath = URL(fileURLWithPath: relayDataDir).appendingPathComponent("jobs/\(afterJob)/files/video.mp4")
        XCTAssertTrue(FileManager.default.fileExists(atPath: assembledPath.path))
        let assembledSHA = try Self.sha256Hex(of: assembledPath)
        XCTAssertEqual(assembledSHA, videoSHA, "Assembled video SHA-256 must match source byte-for-byte!")
        XCTAssertTrue(sawUploadingBytes, "Must emit live byte progress during upload")
        XCTAssertTrue(sawAssemblingStage, "Must emit assembling stage before /complete")
        if afterDrops > 0 {
            XCTAssertTrue(sawRetryStage, "Must honestly report retry stage when proxy drops connection")
        }
        if proxyKbps > 0 && proxyKbps < 150 {
            XCTAssertEqual(maxConcPuts, 1, "Slow link (< 150 KB/s) must never exceed 1 concurrent PUT")
        }
        print(String(format: "PF_SLOW_BENCH after_ok=1 after_bytes=%d chunk_bytes=%d after_elapsed_s=%.2f after_drops=%d after_wire_bytes=%d max_conc_puts=%d part_puts=%d parts_gets=%d sha_match=1 saw_retry=%d saw_assemble=%d",
                     videoBytes, chunkBytes, afterElapsed, afterDrops, afterWireBytes, maxConcPuts, partPuts, partsGets, sawRetryStage ? 1 : 0, sawAssemblingStage ? 1 : 0))
        for line in sampleProgressLines { print("PF_SLOW_BENCH progress_sample=\(line)") }

        // 3. Cross-attempt resume: pre-seed 50% of parts on the relay, verify resume skips them and finishes with half the bytes!
        try await resetProxyStats(controlURL: controlURL)
        let resumeSize = 4 * 1024 * 1024 + 123_456
        let resumeVideo = tmp.appendingPathComponent("resume.mp4")
        let ftyp: [UInt8] = [0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6F, 0x6D,
                             0x00, 0x00, 0x02, 0x00, 0x69, 0x73, 0x6F, 0x6D, 0x69, 0x73, 0x6F, 0x32]
        try Self.makeSyntheticFile(at: resumeVideo, sizeBytes: resumeSize, header: ftyp)
        let resumeSHA = try Self.sha256Hex(of: resumeVideo)
        let resumePartBytes = uploadCap.chunkSize(for: resumeSize) // 1 MB -> 5 parts
        let resumeJob = UUID().uuidString.lowercased()

        // Pre-upload parts 0, 1, 2 directly to simulate an earlier attempt that failed at 60%.
        let rawData = try Data(contentsOf: resumeVideo)
        for pIdx in 0..<3 {
            let start = pIdx * resumePartBytes
            let end = min(resumeSize, start + resumePartBytes)
            _ = try await Relay.send(
                directURL.appendingPathComponent("jobs/\(resumeJob)/files/video.mp4/parts/\(pIdx)"),
                method: "PUT", body: rawData.subdata(in: start..<end),
                type: "application/octet-stream", token: token, timeout: 30
            )
        }

        let fp = try XCTUnwrap(UploadResumeStore.fingerprint(of: resumeVideo))
        let rKey = UploadResumeStore.Key(
            postId: UUID(), platform: "xhs", relayURL: proxyURL.absoluteString, publisherId: nil,
            fileName: "video.mp4", fileSize: resumeSize, fingerprint: fp, partBytes: resumePartBytes
        )
        UploadResumeStore.shared.save(jobId: resumeJob, key: rKey)
        let foundJob = try XCTUnwrap(UploadResumeStore.shared.lookup(key: rKey))
        XCTAssertEqual(foundJob, resumeJob)
        let fetchedParts = await slowRelay.uploadedParts(job: foundJob, name: "video.mp4")
        let have = try XCTUnwrap(fetchedParts)
        XCTAssertEqual(have.count, 3)

        var reportedResumedParts = 0
        let resumeManifestData = try JSONSerialization.data(withJSONObject: [
            "id": foundJob, "confirm": true, "dry": true, "images": [],
            "platforms": ["xhs": ["mode": "video", "video": "video.mp4"]]
        ])
        try await BackgroundUploader.shared.uploadVideoParts(
            jobId: foundJob, relay: slowRelay, file: resumeVideo, partBytes: resumePartBytes,
            manifestData: resumeManifestData, preloadedParts: have,
            onProgress: { prog in
                progLock.withLock { reportedResumedParts = max(reportedResumedParts, prog.resumedParts) }
            }
        )
        let rStats = try await fetchProxyStats(controlURL: controlURL)
        let resumeWireBytes = (rStats["client_bytes"] as? Int) ?? 0
        XCTAssertEqual(reportedResumedParts, 3, "Resume must report 3 already-uploaded parts skipped")
        XCTAssertLessThan(resumeWireBytes, resumeSize, "Resumed upload must transmit fewer wire bytes than full file size")
        let resumedFile = URL(fileURLWithPath: relayDataDir).appendingPathComponent("jobs/\(foundJob)/files/video.mp4")
        XCTAssertEqual(try Self.sha256Hex(of: resumedFile), resumeSHA)
        XCTAssertNil(UploadResumeStore.shared.lookup(key: rKey), "Resume checkpoint must be cleared once submitted")
        print(String(format: "PF_SLOW_BENCH resume_ok=1 resume_total=%d resume_resumed_parts=%d resume_wire_bytes=%d",
                     resumeSize, reportedResumedParts, resumeWireBytes))

        // 4. Generic anyFile chunked upload (large 原图画质 01.jpg + large Live 01.mov) over slow/flaky link
        try await resetProxyStats(controlURL: controlURL)
        let bigJpg = tmp.appendingPathComponent("01.jpg")
        let bigMov = tmp.appendingPathComponent("01.mov")
        let jpgSize = 2 * 1024 * 1024 + 300_000
        let movSize = 2 * 1024 * 1024 + 400_000
        try Self.makeSyntheticFile(at: bigJpg, sizeBytes: jpgSize, header: [0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46])
        try Self.makeSyntheticFile(at: bigMov, sizeBytes: movSize, header: ftyp)
        let jpgSHA = try Self.sha256Hex(of: bigJpg)
        let movSHA = try Self.sha256Hex(of: bigMov)

        let anyJob = UUID().uuidString.lowercased()
        try BackgroundUploader.shared.beginJob(jobId: anyJob, relay: slowRelay, expectedCount: 2, trackPhotoReceipt: false)
        try await BackgroundUploader.shared.enqueueChunkedFile(
            jobId: anyJob, relay: slowRelay, remoteName: "01.jpg", file: bigJpg,
            partBytes: uploadCap.chunkSize(for: jpgSize), photoNumber: 1
        )
        try await BackgroundUploader.shared.enqueueChunkedFile(
            jobId: anyJob, relay: slowRelay, remoteName: "01.mov", file: bigMov,
            partBytes: uploadCap.chunkSize(for: movSize)
        )
        let liveManifest = try JSONSerialization.data(withJSONObject: [
            "id": anyJob, "confirm": true, "dry": true, "images": ["01.jpg"],
            "platforms": ["xhs": ["mode": "live", "count": 1, "live": ["01.mov"]]]
        ])
        BackgroundUploader.shared.armSubmit(jobId: anyJob, manifestData: liveManifest, expectedCount: nil)
        try await BackgroundUploader.shared.waitForJob(anyJob)

        let liveJobStatus = try await directRelay.job(anyJob)
        XCTAssertEqual(liveJobStatus.state, "queued")
        let relayJpg = URL(fileURLWithPath: relayDataDir).appendingPathComponent("jobs/\(anyJob)/files/01.jpg")
        let relayMov = URL(fileURLWithPath: relayDataDir).appendingPathComponent("jobs/\(anyJob)/files/01.mov")
        XCTAssertEqual(try Self.sha256Hex(of: relayJpg), jpgSHA)
        XCTAssertEqual(try Self.sha256Hex(of: relayMov), movSHA)
        print("PF_SLOW_BENCH anyfile_ok=1 jpg_bytes=\(jpgSize) mov_bytes=\(movSize)")
    }
}
