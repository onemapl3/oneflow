import AVFoundation
import Darwin
import UIKit
import XCTest
@testable import PubFlow

final class VideoPerfTests: XCTestCase {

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

    /// Generates a deterministic 120 BPM stereo WAV click track on disk.
    private func makeClickTrack(bpm: Double = 120, seconds: Double = 35) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("perf-click-\(Int(bpm))-\(Int(seconds)).wav")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let sr = 44100.0
        let fmt = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2)!
        let n = AVAudioFrameCount(seconds * sr)
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n)!
        buf.frameLength = n
        let period = 60.0 / bpm
        for c in 0..<2 {
            let p = buf.floatChannelData![c]
            for i in 0..<Int(n) {
                let t = Double(i) / sr
                let since = (t - 0.1).truncatingRemainder(dividingBy: period)
                var v = 0.005 * sin(2 * .pi * 220 * t)
                if t >= 0.1 && since < 0.03 { v += 0.75 * exp(-since * 150) * sin(2 * .pi * 1000 * since) }
                p[i] = Float(v)
            }
        }
        let file = try AVAudioFile(forWriting: url, settings: fmt.settings)
        try file.write(from: buf)
        return url
    }

    /// Returns real Canon R6 JPEG URLs when PF_VIDEO_BENCH_DIR is set, else writes deterministic 3000x2000 JPEGs.
    private func fixturePhotos(count: Int) throws -> [URL] {
        if let dir = ProcessInfo.processInfo.environment["PF_VIDEO_BENCH_DIR"],
           FileManager.default.fileExists(atPath: dir) {
            let urls = PhotoFiles.pictures(in: [URL(fileURLWithPath: dir)])
            if !urls.isEmpty {
                return (0..<count).map { urls[$0 % urls.count] }
            }
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-video-perf-synth", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        var out: [URL] = []
        for i in 0..<count {
            let u = dir.appendingPathComponent("p\(i).jpg")
            if !FileManager.default.fileExists(atPath: u.path) {
                let img = UIGraphicsImageRenderer(size: CGSize(width: 2400, height: 1600), format: fmt).image { ctx in
                    let c = ctx.cgContext
                    let colors = [
                        UIColor(hue: CGFloat(i % 6) / 6.0, saturation: 0.45, brightness: 0.85, alpha: 1).cgColor,
                        UIColor(hue: CGFloat((i + 2) % 6) / 6.0, saturation: 0.65, brightness: 0.25, alpha: 1).cgColor,
                    ] as CFArray
                    if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                        c.drawLinearGradient(g, start: .zero, end: CGPoint(x: 2400, y: 1600), options: [])
                    }
                }
                if let data = img.jpegData(compressionQuality: 0.9) { try data.write(to: u) }
            }
            out.append(u)
        }
        return out
    }

    func testVideoExportAndPipelinePerformance() async throws {
        let count = Int(ProcessInfo.processInfo.environment["PF_VIDEO_COUNT"] ?? "12") ?? 12
        let urls = try fixturePhotos(count: count)
        let song = try makeClickTrack(bpm: 120, seconds: 35)
        let sig = SignatureSettings(text: "Studio Photography", style: .serif, white: true)
        let markCG = Signature.image(sig).cgImage

        // Register file URLs in PhotoFiles so VideoSource.place / PhotoSource.load(id:) exercises the exact production load path.
        let pitems = await MainActor.run { PhotoFiles.shared.add(urls) }
        let ids = pitems.map(\.id)
        XCTAssertEqual(ids.count, count)
        let items = Dictionary(uniqueKeysWithValues: pitems.map { ($0.id, $0) })
        let source = VideoSource(ids: ids, items: items, styles: [:], signature: sig)

        // 1. Beat detection on 35s stereo audio
        let tBeat = CFAbsoluteTimeGetCurrent()
        let beat = try await BeatDetector.analyze(url: song)
        let beatMs = (CFAbsoluteTimeGetCurrent() - tBeat) * 1000.0
        XCTAssertEqual(beat.bpm, 120, accuracy: 2.0)

        // 2. Preview slide preparation (12 slides at previewCanvas, blur backdrop + border + watermark)
        var blurEdit = VideoEdit()
        blurEdit.aspect = .r9x16
        blurEdit.look = .clean
        blurEdit.fit = .blur
        blurEdit.border = .thin
        blurEdit.mark = true
        blurEdit.perPhoto = 2.0
        let blurTimeline = VideoTimeline.make(ids: ids, edit: blurEdit, beat: beat)
        let previewFrames = VideoFrames(size: blurEdit.previewCanvas, keep: 999, place: source.place(blurEdit))
        let tPreview = CFAbsoluteTimeGetCurrent()
        await previewFrames.ensure(blurTimeline.clips.map(\.id))
        let previewEnsureMs = (CFAbsoluteTimeGetCurrent() - tPreview) * 1000.0
        XCTAssertEqual(previewFrames.missing(blurTimeline.clips.map(\.id)).count, 0)

        // 3. Full 1080p export (hard cut .clean, .blur backdrop + thin border + watermark + audio, 12 photos ~24s)
        let rss0 = Self.rssMB()
        let exportBlurFrames = VideoFrames(size: blurEdit.canvas(.p1080), keep: 6, place: source.place(blurEdit))
        let exportBlurRenderer = VideoRenderer(timeline: blurTimeline, look: .clean, frames: exportBlurFrames)
        let tExportBlur = CFAbsoluteTimeGetCurrent()
        let blurMovie = try await VideoExport.run(renderer: exportBlurRenderer, song: song, songStart: blurTimeline.songStart,
                                                  volume: 1.0, fadeOut: true, bitRate: VideoResolution.p1080.bitRate) { _ in }
        let exportBlurMs = (CFAbsoluteTimeGetCurrent() - tExportBlur) * 1000.0
        let rssAfterExport = Self.rssMB()
        defer { try? FileManager.default.removeItem(at: blurMovie) }
        let blurAttrs = try FileManager.default.attributesOfItem(atPath: blurMovie.path)
        XCTAssertGreaterThan((blurAttrs[.size] as? Int) ?? 0, 50_000)

        // 4. Full 1080p export (.soft crossfade, .white backdrop + watermark + audio, 12 photos ~24s)
        var softEdit = VideoEdit()
        softEdit.aspect = .r9x16
        softEdit.look = .soft
        softEdit.fit = .white
        softEdit.border = .none
        softEdit.mark = true
        softEdit.perPhoto = 2.0
        let softTimeline = VideoTimeline.make(ids: ids, edit: softEdit, beat: beat)
        let exportSoftFrames = VideoFrames(size: softEdit.canvas(.p1080), keep: 6, place: source.place(softEdit))
        let exportSoftRenderer = VideoRenderer(timeline: softTimeline, look: .soft, frames: exportSoftFrames)
        let tExportSoft = CFAbsoluteTimeGetCurrent()
        let softMovie = try await VideoExport.run(renderer: exportSoftRenderer, song: song, songStart: softTimeline.songStart,
                                                  volume: 1.0, fadeOut: true, bitRate: VideoResolution.p1080.bitRate) { _ in }
        let exportSoftMs = (CFAbsoluteTimeGetCurrent() - tExportSoft) * 1000.0
        defer { try? FileManager.default.removeItem(at: softMovie) }
        let softAttrs = try FileManager.default.attributesOfItem(atPath: softMovie.path)
        XCTAssertGreaterThan((softAttrs[.size] as? Int) ?? 0, 50_000)

        // 5. VideoComposer 1080p export (10 photos, bar frame + Ken Burns + crossfade + music)
        let compCount = min(10, count)
        let compSlides = (0..<compCount).map { i in
            let u = urls[i]
            return VideoComposer.Slide(geo: Geo(), item: pitems[i]) {
                PhotoSource.load(file: u, maxPixel: 2112)?.0
            }
        }
        var barStyle = FrameStyle(template: .bar)
        barStyle.sign = true
        var col = PCollection(name: "Perf")
        col.style = barStyle
        let tComp = CFAbsoluteTimeGetCurrent()
        let compMovie = try await VideoComposer.make(slides: compSlides, collection: col, music: song,
                                                     size: CGSize(width: 1080, height: 1920), signature: sig) { _ in }
        let composerMs = (CFAbsoluteTimeGetCurrent() - tComp) * 1000.0
        defer { try? FileManager.default.removeItem(at: compMovie) }
        let compAttrs = try FileManager.default.attributesOfItem(atPath: compMovie.path)
        XCTAssertGreaterThan((compAttrs[.size] as? Int) ?? 0, 50_000)

        // Quick sanity check on markCG non-nil
        XCTAssertNotNil(markCG)

        print(String(format: "PF_VID_PERF beat_detect_35s_ms=%.1f", beatMs))
        print(String(format: "PF_VID_PERF preview_ensure_%d_ms=%.1f", count, previewEnsureMs))
        print(String(format: "PF_VID_PERF export_1080p_%d_clean_blur_mark_ms=%.1f", count, exportBlurMs))
        print(String(format: "PF_VID_PERF export_1080p_%d_soft_white_ms=%.1f", count, exportSoftMs))
        print(String(format: "PF_VID_PERF composer_1080p_%d_ms=%.1f", compCount, composerMs))
        print(String(format: "PF_VID_PERF video_export_rss_delta_mb=%.1f", max(0, rssAfterExport - rss0)))
    }
}
