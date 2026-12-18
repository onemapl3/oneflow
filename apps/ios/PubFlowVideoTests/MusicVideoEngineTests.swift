import AVFoundation
import UIKit
import XCTest
@testable import PubFlow

final class MusicVideoEngineTests: XCTestCase {
    private let beat = BeatInfo(duration: 12, bpm: 120, beats: Array(stride(from: 0.1, to: 12, by: 0.5)), peaks: [])
    private let ids = ["a", "b", "c"]

    func testEveryAspectAndResolution() {
        let ratios: [VideoAspect: Double] = [.r9x16: 9.0/16, .r16x9: 16.0/9, .r3x4: 0.75, .r4x3: 4.0/3]
        for (aspect, ratio) in ratios {
            var edit = VideoEdit()
            edit.aspect = aspect
            for quality in VideoResolution.allCases {
                let size = edit.canvas(quality)
                XCTAssertEqual(min(size.width, size.height), CGFloat(quality.short))
                XCTAssertEqual(Int(size.width) % 2, 0)
                XCTAssertEqual(Int(size.height) % 2, 0)
                XCTAssertEqual(size.width / size.height, ratio, accuracy: 0.002)
            }
            XCTAssertEqual(edit.previewCanvas.width / edit.previewCanvas.height, ratio, accuracy: 0.002)
        }
    }

    private static func quadrants() -> CGImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 80, height: 40), format: format).image { ctx in
            for (i, color) in [UIColor.red, .green, .blue, .yellow].enumerated() {
                color.setFill()
                ctx.fill(CGRect(x: i % 2 * 40, y: i / 2 * 20, width: 40, height: 20))
            }
        }.cgImage!
    }

    private func rgb(_ image: CGImage, _ x: Int, _ y: Int) -> [UInt8] {
        let sample = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1))!
        var bytes = [UInt8](repeating: 0, count: 4)
        bytes.withUnsafeMutableBytes { buffer in
            let ctx = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: VideoColor.space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.draw(sample, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return Array(bytes.prefix(3))
    }

    func testPlacementTurnsThenFlipsAndMovesOnCanvas() throws {
        let p = Self.quadrants()
        let portrait = CGSize(width: 40, height: 80)
        var frame = SlideFrame(turns: 1)
        var image = try XCTUnwrap(VideoFrames.fitted(p, size: portrait, fit: .fill, frame: frame))
        XCTAssertEqual(rgb(image, 5, 5), [0, 0, 255])
        XCTAssertEqual(rgb(image, 35, 5), [255, 0, 0])
        frame.flip = true
        image = try XCTUnwrap(VideoFrames.fitted(p, size: portrait, fit: .fill, frame: frame))
        XCTAssertEqual(rgb(image, 5, 5), [255, 0, 0])
        XCTAssertEqual(rgb(image, 5, 75), [0, 255, 0])

        let landscape = CGSize(width: 80, height: 40)
        frame = SlideFrame(scale: 2, x: 0.5, y: -0.5)
        image = try XCTUnwrap(VideoFrames.fitted(p, size: landscape, fit: .fill, frame: frame))
        XCTAssertEqual(rgb(image, 70, 30), [0, 0, 255])
        XCTAssertEqual(rgb(image, 5, 5), [0, 0, 255])
        frame = SlideFrame(turns: 1, fit: .black)
        image = try XCTUnwrap(VideoFrames.fitted(p, size: landscape, fit: .fill, frame: frame))
        XCTAssertEqual(rgb(image, 5, 5), [0, 0, 0])
        frame.fit = .blur
        image = try XCTUnwrap(VideoFrames.fitted(p, size: landscape, fit: .black, frame: frame))
        let blurred = rgb(image, 5, 5)
        XCTAssertGreaterThan(blurred[2], blurred[0])
    }

    func testStyledCropUsesOrientedPhotoCoordinates() throws {
        let p = Self.quadrants()
        var frame = SlideFrame(turns: 1, flip: true, scale: 2, x: -1, y: 1)
        let crop = try XCTUnwrap(VideoFrames.styledPhoto(p, frame: frame))
        XCTAssertEqual(crop.width, 20)
        XCTAssertEqual(crop.height, 40)
        XCTAssertEqual(rgb(crop, 2, 2), [0, 255, 0])
        XCTAssertEqual(rgb(crop, 18, 38), [0, 255, 0])
        frame.scale = 0.5
        let full = try XCTUnwrap(VideoFrames.styledPhoto(p, frame: frame))
        XCTAssertEqual(full.width, 40)
        XCTAssertEqual(full.height, 80)
        XCTAssertEqual(rgb(full, 35, 75), [255, 255, 0])
    }

    private static func frames(size: CGSize) -> VideoFrames {
        let photo = quadrants()
        return VideoFrames(size: size, keep: 4) { id, size in
            VideoFrames.fitted(photo, size: size, fit: .fill, frame: SlideFrame(flip: id == "b"))
        }
    }

    private func renderer(look: VideoLook = .soft) -> VideoRenderer {
        var edit = VideoEdit()
        edit.perPhoto = 1
        edit.aspect = .r16x9
        return VideoRenderer(timeline: VideoTimeline.make(ids: ["a", "b"], edit: edit, beat: nil), look: look,
                             frames: Self.frames(size: edit.canvas(.p720)))
    }

    private func temporaryMovie() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("engine-\(UUID()).mp4")
    }

    func testHardCutExportMatchesEveryRedrawnFrame() async throws {
        try await checkExport(look: .clean)
    }

    func testCrossfadeExportMatchesEveryRedrawnFrame() async throws {
        try await checkExport(look: .soft)
    }

    private func checkExport(look: VideoLook) async throws {
        let r = renderer(look: look)
        var updates: [VideoProgress] = []
        let reused = try await VideoExport.run(renderer: r, song: nil, songStart: 0, volume: 1, fadeOut: true,
                                               bitRate: VideoResolution.p720.bitRate) { updates.append($0) }
        defer { try? FileManager.default.removeItem(at: reused) }
        let reference = temporaryMovie()
        defer { try? FileManager.default.removeItem(at: reference) }
        _ = try await VideoExport.write(renderer: r, song: nil, songStart: 0, volume: 1, fadeOut: true,
                                        bitRate: VideoResolution.p720.bitRate, url: reference, reuseStillFrames: false) { _ in }
        XCTAssertEqual(updates.first, VideoProgress(stage: .preparing, fraction: 0))
        XCTAssertEqual(updates.last, VideoProgress(stage: .finishing, fraction: 1))
        XCTAssertEqual(updates.map(\.fraction), updates.map(\.fraction).sorted())
        let encoding = updates.filter { $0.stage == .encoding }
        XCTAssertNil(encoding.first?.remaining)
        XCTAssertTrue(encoding.contains { ($0.remaining ?? 0) > 0 })

        let tracks = try await AVURLAsset(url: reused).loadTracks(withMediaType: .video)
        let size = try await tracks.first?.load(.naturalSize)
        XCTAssertEqual(size, CGSize(width: 1280, height: 720))
        let readers = [reused, reference].map { AVAssetImageGenerator(asset: AVURLAsset(url: $0)) }
        for reader in readers {
            reader.requestedTimeToleranceBefore = .zero
            reader.requestedTimeToleranceAfter = .zero
        }
        for f in 0..<60 {
            let t = CMTime(value: Int64(f), timescale: VideoExport.fps)
            let a = try await readers[0].image(at: t).image
            let b = try await readers[1].image(at: t).image
            let pixels = try XCTUnwrap(a.dataProvider?.data as Data?)
            XCTAssertEqual(pixels, b.dataProvider?.data as Data?, "frame \(f)")
        }
    }

    func testCancelledExportDeletesTemporaryMovie() async throws {
        for stage in [VideoProgress.Stage.encoding, .finishing] {
            let url = temporaryMovie()
            let r = renderer()
            let work = Task {
                try await VideoExport.write(renderer: r, song: nil, songStart: 0, volume: 1, fadeOut: true,
                                            bitRate: 4_000_000, url: url, reuseStillFrames: true) { p in
                    if p.stage == stage { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }
            do {
                _ = try await work.value
                XCTFail("cancelled export returned a file")
            } catch VideoError.cancelled {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
    }

    @MainActor
    func testUploadUsesTheNextQualityAndCachesBothCuts() async throws {
        let maker = VideoMaker { _, _, size in Self.frames(size: size) }
        let owner = UUID()
        let source = VideoSource(ids: [], items: [:], styles: [:], signature: SignatureSettings(text: "studio"))
        var edit = VideoEdit()
        edit.aspect = .r16x9
        edit.slides = [VideoSlide(id: "a", photo: "image"), VideoSlide(id: "b", photo: "image")]
        let high = try await maker.make(owner: owner, edit: edit, source: source)
        defer { try? FileManager.default.removeItem(at: high) }
        let highBytes = try XCTUnwrap(high.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let low = try await maker.makeForUpload(owner: owner, edit: edit, source: source, resolution: .p1080, maxBytes: highBytes - 1)
        defer { try? FileManager.default.removeItem(at: low.url) }
        XCTAssertEqual(low.resolution, .p720)
        let lowBytes = try XCTUnwrap(low.url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertLessThan(lowBytes, highBytes)
        let again = try await maker.make(owner: owner, edit: edit, source: source, resolution: .p1080)
        XCTAssertEqual(again, high)
        let exact = try await maker.makeForUpload(owner: owner, edit: edit, source: source, resolution: .p720, maxBytes: lowBytes)
        XCTAssertEqual(exact.url, low.url)
        do {
            _ = try await maker.makeForUpload(owner: owner, edit: edit, source: source, resolution: .k4, maxBytes: 1)
            XCTFail("oversized 720p movie returned")
        } catch VideoError.tooBig(let bytes) { XCTAssertEqual(bytes, lowBytes) }
        // Both upper rungs were actually encoded before the two cached lower resolutions were checked.
        for quality in [VideoResolution.k4, .k2] {
            let key = VideoMaker.key(edit: edit, source: source, song: nil, resolution: quality)
            let url = try XCTUnwrap(maker.ready(owner, key: key))
            defer { try? FileManager.default.removeItem(at: url) }
            let tracks = try await AVURLAsset(url: url).loadTracks(withMediaType: .video)
            let size = try await tracks.first?.load(.naturalSize)
            XCTAssertEqual(size, edit.canvas(quality))
        }
    }

    @MainActor
    func testMakerCancelsOwnersIndependentlyAndRestoresIdleTimer() async throws {
        let entered = expectation(description: "both exports preparing a photo")
        entered.expectedFulfillmentCount = 2
        let maker = VideoMaker { _, _, size in
            VideoFrames(size: size, keep: 4) { _, _ in
                entered.fulfill()
                try? await Task.sleep(for: .seconds(30))
                return nil
            }
        }
        let initial = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = false
        defer { UIApplication.shared.isIdleTimerDisabled = initial }
        let source = VideoSource(ids: [], items: [:], styles: [:], signature: SignatureSettings(text: "studio"))
        var edit = VideoEdit()
        edit.slides = [VideoSlide(photo: "p")]
        let owners = [UUID(), UUID()]
        let tasks = owners.map { owner in Task { try await maker.make(owner: owner, edit: edit, source: source) } }
        await fulfillment(of: [entered], timeout: 10)
        for (i, owner) in owners.enumerated() {
            XCTAssertTrue(UIApplication.shared.isIdleTimerDisabled)
            maker.cancel(owner)
            do {
                _ = try await tasks[i].value
                XCTFail("cancelled owner received a movie")
            } catch VideoError.cancelled {}
            XCTAssertNil(maker.progress[owner])
        }
        XCTAssertFalse(UIApplication.shared.isIdleTimerDisabled)
    }

    @MainActor
    func testTwoCutsOfOneDraftRunSideBySide() async throws {
        let entered = expectation(description: "the export preparing a photo")
        entered.assertForOverFulfill = false
        let maker = VideoMaker { _, edit, size in
            if edit.look == .soft {
                return VideoFrames(size: size, keep: 4) { _, _ in
                    entered.fulfill()
                    try? await Task.sleep(for: .seconds(30))
                    return nil
                }
            }
            return Self.frames(size: size)
        }
        let source = VideoSource(ids: [], items: [:], styles: [:], signature: SignatureSettings(text: "studio"))
        var sent = VideoEdit()
        sent.slides = [VideoSlide(id: "a", photo: "image"), VideoSlide(id: "b", photo: "image")]
        var changed = sent
        changed.look = .soft
        let owner = UUID()
        maker.noteExport(owner, edit: changed, source: source, resolution: .p720)
        let export = Task { try await maker.make(owner: owner, edit: changed, source: source, resolution: .p720) }
        await fulfillment(of: [entered], timeout: 10)
        let publish = Task { try await maker.make(owner: owner, edit: sent, source: source, resolution: .p720) }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(maker.exporting(owner))
        maker.cancelExport(owner)
        do {
            _ = try await export.value
            XCTFail("the cancelled export gave a movie")
        } catch VideoError.cancelled {}
        let url = try await publish.value
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "the publish cut was stopped by the export")
    }

    @MainActor
    func testAFileInUseOutlivesLaterCuts() async throws {
        let maker = VideoMaker { _, _, size in Self.frames(size: size) }
        let source = VideoSource(ids: [], items: [:], styles: [:], signature: SignatureSettings(text: "studio"))
        let owner = UUID()
        var urls: [URL] = []
        for i in 0..<6 {
            var e = VideoEdit()
            e.slides = [VideoSlide(id: "a", photo: "image")]
            e.perPhoto = 1 + Double(i) * 0.1
            let u = try await maker.make(owner: owner, edit: e, source: source, resolution: .p720)
            if i == 0 { maker.hold(u) }
            urls.append(u)
        }
        defer { for u in urls { try? FileManager.default.removeItem(at: u) } }
        XCTAssertTrue(FileManager.default.fileExists(atPath: urls[0].path), "the file in use was removed")
        XCTAssertFalse(FileManager.default.fileExists(atPath: urls[1].path), "an old file not in use was kept")
        maker.release(urls[0])
    }
}
