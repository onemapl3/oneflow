import AVFoundation
import ImageIO
import XCTest
@testable import PubFlow

/// Checks the beat detector on a synthetic click track and renders real music videos.
/// PUBFLOW_VIDEO_PHOTOS: a folder of JPEGs to use (synthetic gradients otherwise).
/// PUBFLOW_VIDEO_OUT: a folder to copy the finished videos into (pass both with the TEST_RUNNER_ prefix).
final class VideoComposerTests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    /// A click every 60/bpm seconds, the first at `offset`.
    private func clickTrack(bpm: Double, seconds: Double, offset: Double) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("click-\(Int(bpm)).wav")
        try? FileManager.default.removeItem(at: url)
        let sr = 44100.0
        let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
        let n = AVAudioFrameCount(seconds * sr)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n)!
        buf.frameLength = n
        let period = 60 / bpm
        for c in 0..<2 {
            let p = buf.floatChannelData![c]
            for i in 0..<Int(n) {
                let t = Double(i) / sr
                let since = (t - offset).truncatingRemainder(dividingBy: period)
                var v = 0.002 * sin(2 * .pi * 220 * t) // a quiet bed so the log energy stays finite
                if t >= offset && since < 0.03 { v += 0.8 * exp(-since * 150) * sin(2 * .pi * 1000 * since) }
                p[i] = Float(v)
            }
        }
        let file = try AVAudioFile(forWriting: url, settings: fmt.settings)
        try file.write(from: buf)
        return url
    }

    func testBeatDetectorFindsTempoAndPhase() async throws {
        for bpm in [90.0, 120.0, 140.0] {
            let url = try clickTrack(bpm: bpm, seconds: 30, offset: 0.1)
            let info = try await BeatDetector.analyze(url: url)
            print("BEAT bpm=\(bpm) measured=\(info.bpm) beats=\(info.beats.count) first=\(info.beats.prefix(4))")
            XCTAssertEqual(info.bpm, bpm, accuracy: 1.0)
            XCTAssertEqual(info.duration, 30, accuracy: 0.05)
            let period = 60 / bpm
            // Every detected beat sits on a click (within 25 ms).
            let off = info.beats.map { b -> Double in
                let r = (b - 0.1).truncatingRemainder(dividingBy: period)
                return min(abs(r), abs(period - r))
            }
            print("BEAT phase error max=\(off.max() ?? -1)")
            XCTAssertLessThan(off.max() ?? 1, 0.025)
        }
    }

    func testBeatDetectorFollowsAcceleratingClicks() throws {
        let rate = 22_050.0, duration = 90.0, initialBPM = 115.0
        let slope = (125 - initialBPM) / duration
        // Integral of BPM(t)/60 from the first click at 0.1 s; invert for each integer beat.
        var samples = [Float](repeating: 0, count: Int(rate * duration))
        let firstClick = 0.1
        let firstBPM = initialBPM + slope * firstClick
        let cycles = (duration - firstClick) * (firstBPM + 125) / 120
        let clicks = (0..<Int(ceil(cycles))).map { k in
            (sqrt(firstBPM * firstBPM + 120 * slope * Double(k)) - initialBPM) / slope
        }
        for time in clicks {
            let first = Int((time * rate).rounded())
            for i in first..<min(samples.count, first + Int(0.03 * rate)) {
                let t = Double(i - first) / rate
                samples[i] = Float(exp(-150 * t) * sin(2 * .pi * 1000 * t))
            }
        }
        let info = BeatDetector.analyze(samples: samples, sampleRate: rate)
        let errors = info.beats.map { b in clicks.map { abs($0 - b) }.min()! }
        let found = clicks.filter { c in info.beats.contains { abs($0 - c) <= 0.035 } }.count
        let worst = try XCTUnwrap(errors.max())
        print("RAMP beats=\(info.beats.count) clicks=\(clicks.count) matched=\(found) maxError=\(worst)")
        XCTAssertLessThanOrEqual(worst, 0.035)
        XCTAssertGreaterThanOrEqual(Double(found) / Double(clicks.count), 0.95)
        let plan = VideoPlan.make(count: 12, beat: info)
        XCTAssertEqual(plan.clips.count, 12)
        for clip in plan.clips.dropFirst() {
            let cut = plan.audioStart + clip.t0
            XCTAssertTrue(clicks.contains { abs($0 - cut) <= 0.035 }, "Off-beat photo cut at \(cut)")
        }
    }

    func testHighlightsRankDisjointBeatAlignedWindows() {
        let info = BeatInfo(duration: 12, bpm: 120, beats: [0.5, 2.5, 4.5, 6.5, 8.5, 10.5],
                            peaks: [0, 0, 0.5, 0.5, 0, 0, 1, 1, 0, 0, 0.375, 0.375])
        XCTAssertEqual(info.highlights(length: 2), [6.5, 2.5, 10])
        XCTAssertEqual(info.highlights(length: 2, count: 1), [6.5])
        XCTAssertEqual(info.highlights(length: 13), [0])
        XCTAssertEqual(info.highlights(length: 2, count: 0), [])
        // Taking the loudest window at 1 would leave room for only one more.
        let packed = BeatInfo(duration: 6, bpm: 60, beats: [0, 1, 2, 3, 4], peaks: [0, 1, 1, 0, 0.125, 0.125])
        XCTAssertEqual(packed.highlights(length: 2, count: 1), [1])
        XCTAssertEqual(packed.highlights(length: 2), [0, 2, 4])
        XCTAssertEqual(packed.highlights(length: 2, count: 8), [0, 2, 4])
    }

    /// Export measurements for local comparison with the reference tracker.
    func testBeatDetectorOnLocalSongs() async throws {
        guard let dir = env["PUBFLOW_SONGS_DIR"] else { throw XCTSkip("PUBFLOW_SONGS_DIR not set") }
        let out = URL(fileURLWithPath: try XCTUnwrap(env["PUBFLOW_VIDEO_OUT"]))
        let songs = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: dir),
                                                                includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "m4a" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertFalse(songs.isEmpty)
        struct Measurement: Encodable {
            let bpm: Double
            let beats: [Double]
            let duration: Double
            let seconds: Double
        }
        var results: [String: Measurement] = [:]
        for song in songs {
            let start = ProcessInfo.processInfo.systemUptime
            let info = try await BeatDetector.analyze(url: song)
            let seconds = ProcessInfo.processInfo.systemUptime - start
            results[song.deletingPathExtension().lastPathComponent] = Measurement(
                bpm: info.bpm, beats: info.beats, duration: info.duration, seconds: seconds)
            XCTAssertTrue(info.hasBeat, song.lastPathComponent)
        }
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        try JSONEncoder().encode(results).write(to: out.appendingPathComponent("swift-beats.json"), options: .atomic)
    }

    func testPlanSnapsToBeats() {
        let beats = stride(from: 0.1, to: 120, by: 0.5).map { $0 }
        let info = BeatInfo(duration: 120, bpm: 120, beats: beats, peaks: Array(repeating: 0.5, count: 480))
        let p = VideoPlan.make(count: 6, beat: info)
        XCTAssertEqual(p.beatsPerPhoto, 4)
        XCTAssertEqual(p.clips.count, 6)
        XCTAssertEqual(p.total, 12, accuracy: 0.01)
        // 60 BPM: two beats (2 s) per photo; 40 photos are cut to 60 s.
        let slow = BeatInfo(duration: 200, bpm: 60, beats: stride(from: 0.0, to: 200, by: 1).map { $0 }, peaks: [1])
        let q = VideoPlan.make(count: 40, beat: slow)
        XCTAssertEqual(q.beatsPerPhoto, 2)
        XCTAssertEqual(q.clips.count, 30)
        XCTAssertLessThanOrEqual(q.total, 60.001)
        // No music: 2.5 s each.
        let s = VideoPlan.make(count: 5, beat: nil)
        XCTAssertEqual(s.total, 12.5, accuracy: 0.001)
        // A short song limits the video.
        let short = BeatInfo(duration: 7, bpm: 120, beats: stride(from: 0.0, to: 7, by: 0.5).map { $0 }, peaks: [1])
        XCTAssertLessThanOrEqual(VideoPlan.make(count: 10, beat: short).total, 7)
    }

    private func slides(_ count: Int) throws -> [VideoComposer.Slide] {
        var urls: [URL] = []
        if let dir = env["PUBFLOW_VIDEO_PHOTOS"] {
            urls = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: nil)
                .filter { ["jpg", "jpeg", "png", "heic"].contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        return (0..<count).map { i in
            let file = urls.isEmpty ? nil : urls[i % urls.count]
            return VideoComposer.Slide(geo: Geo()) {
                if let file, let src = CGImageSourceCreateWithURL(file as CFURL, nil),
                   let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                       kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: 2100,
                   ] as CFDictionary) {
                    return SourcePhoto(image: cg, facts: PhotoFacts())
                }
                let size = i % 2 == 0 ? CGSize(width: 1200, height: 1600) : CGSize(width: 1600, height: 1067)
                let img = UIGraphicsImageRenderer(size: size).image { ctx in
                    UIColor(hue: CGFloat(i) / CGFloat(count), saturation: 0.6, brightness: 0.8, alpha: 1).setFill()
                    ctx.fill(CGRect(origin: .zero, size: size))
                    UIColor.white.setFill()
                    ctx.fill(CGRect(x: size.width * 0.4, y: size.height * 0.4, width: size.width * 0.2, height: size.height * 0.2))
                }
                return img.cgImage.map { SourcePhoto(image: $0, facts: PhotoFacts()) }
            }
        }
    }

    private func check(_ url: URL, name: String, expect seconds: Double, audio: Bool) async throws {
        let asset = AVURLAsset(url: url)
        let dur = try await asset.load(.duration).seconds
        let v = try await asset.loadTracks(withMediaType: .video)
        let a = try await asset.loadTracks(withMediaType: .audio)
        let size = try await v.first?.load(.naturalSize) ?? .zero
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        print("VIDEO \(name) duration=\(dur) size=\(size) audioTracks=\(a.count) bytes=\(bytes)")
        XCTAssertEqual(dur, seconds, accuracy: 0.1)
        XCTAssertEqual(size, CGSize(width: 1080, height: 1920))
        XCTAssertEqual(a.count, audio ? 1 : 0)
        if let out = env["PUBFLOW_VIDEO_OUT"] {
            let dst = URL(fileURLWithPath: out).appendingPathComponent(name)
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.copyItem(at: url, to: dst)
        }
    }

    func testComposeWithMusic() async throws {
        let music = try clickTrack(bpm: 120, seconds: 40, offset: 0.1)
        var c = PCollection(name: "测试")
        c.look = .white
        let t0 = Date()
        var last = 0.0
        let url = try await VideoComposer.make(slides: try slides(6), collection: c, music: music) { last = $0 }
        print("VIDEO render seconds=\(Date().timeIntervalSince(t0))")
        XCTAssertEqual(last, 1)
        try await check(url, name: "music-white.mp4", expect: 12, audio: true)
        // The frame is covered at every moment of the Ken Burns move (no black slivers). 极简白边 is a thin
        // border around the photo on a white 9:16 canvas: above and below the card it is always white; at
        // full zoom the photo itself may touch the left and right edges, but never black.
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        for t in stride(from: 0.0, through: 11.0, by: 0.5) {
            let cg = try await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)).image
            for (x, y) in [(cg.width / 2, 0), (cg.width / 2, cg.height - 1)] {
                XCTAssertGreaterThan(luma(cg, x, y), 180, "edge pixel (\(x),\(y)) not white at \(t)s")
            }
            for (x, y) in [(0, cg.height / 2), (cg.width - 1, cg.height / 2)] {
                XCTAssertGreaterThan(luma(cg, x, y), 60, "black sliver at (\(x),\(y)) at \(t)s")
            }
        }
    }

    private func luma(_ cg: CGImage, _ x: Int, _ y: Int) -> Int {
        var px: [UInt8] = [0, 0, 0, 0]
        px.withUnsafeMutableBytes { buf in
            let ctx = CGContext(data: buf.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(cg, in: CGRect(x: -x, y: -(cg.height - 1 - y), width: cg.width, height: cg.height))
        }
        return (Int(px[0]) * 3 + Int(px[1]) * 6 + Int(px[2])) / 10
    }

    func testProjectVideoUsesTheStyleOfEachPhoto() async throws {
        var photos = try slides(2)
        photos[0].item = PItem(id: "first", w: 1200, h: 1600)
        photos[1].item = PItem(id: "second", w: 1600, h: 1067)
        let url = try await VideoComposer.make(slides: photos, collection: PCollection(name: "Project"), music: nil,
                                               size: CGSize(width: 180, height: 320),
                                               photoStyles: ["first": .preset(.white), "second": .preset(.none)]) { _ in }
        defer { try? FileManager.default.removeItem(at: url) }
        let reader = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        let framed = try await reader.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image
        reader.requestedTimeToleranceBefore = .zero
        reader.requestedTimeToleranceAfter = .zero
        let original = try await reader.image(at: CMTime(seconds: 3.5, preferredTimescale: 600)).image
        XCTAssertGreaterThan(luma(framed, framed.width / 2, 0), 180)
        XCTAssertLessThan(luma(original, original.width / 2, 0), 40)
    }

    func testComposeSilentFilm() async throws {
        var c = PCollection(name: "胶片")
        c.look = .sprocket
        c.stock = "Portra 400"
        let url = try await VideoComposer.make(slides: try slides(4), collection: c, music: nil) { _ in }
        try await check(url, name: "silent-sprocket.mp4", expect: 10, audio: false)
    }

    /// PUBFLOW_VIDEO_SONG: a real compressed song (m4a/mp3); 30 photos must stop at 60 s.
    func testComposeLongSong() async throws {
        guard let song = env["PUBFLOW_VIDEO_SONG"] else { throw XCTSkip("PUBFLOW_VIDEO_SONG not set") }
        let url = URL(fileURLWithPath: song)
        let info = try await BeatDetector.analyze(url: url)
        let plan = VideoPlan.make(count: 30, beat: info)
        print("SONG bpm=\(info.bpm) duration=\(info.duration) start=\(plan.audioStart) bpp=\(plan.beatsPerPhoto) clips=\(plan.clips.count) total=\(plan.total)")
        var c = PCollection(name: "长")
        c.look = .black
        let t0 = Date()
        let out = try await VideoComposer.make(slides: try slides(30), collection: c, music: url) { _ in }
        print("VIDEO long render seconds=\(Date().timeIntervalSince(t0))")
        XCTAssertLessThanOrEqual(plan.total, 60.001)
        try await check(out, name: "long-black.mp4", expect: plan.total, audio: true)
    }

    func testOutputKeepsThreeByFour() {
        let spec = Output.spec(PCollection(name: "x"), index: 0)
        XCTAssertEqual(spec.aspect, "3:4")
        XCTAssertEqual(Output.recipe(spec, geo: Geo()).canvas.aspect, "3:4")
        var tall = spec
        tall.aspect = "9:16"
        XCTAssertEqual(Output.recipe(tall, geo: Geo()).canvas.aspect, "9:16")
    }
}
