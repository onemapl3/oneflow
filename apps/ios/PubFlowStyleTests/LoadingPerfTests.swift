import Foundation
import UIKit
import XCTest
@testable import PubFlow

@MainActor
final class LoadingPerfTests: XCTestCase {
    private func benchDir() -> URL? {
        guard let p = ProcessInfo.processInfo.environment["PF_BENCH_DIR"], !p.isEmpty else { return nil }
        let u = URL(fileURLWithPath: p)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    private func rssMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return kerr == KERN_SUCCESS ? Double(info.resident_size) / (1024 * 1024) : 0
    }

    func testLargeFolderImportAndFirstScreen() async throws {
        guard let folder = benchDir() else {
            // Fast smoke check when run as part of normal unit tests without PF_BENCH_DIR.
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-load-smoke-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let img = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).image { ctx in
                UIColor.systemOrange.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            }
            let jpg = dir.appendingPathComponent("smoke.jpg")
            try XCTUnwrap(img.jpegData(compressionQuality: 0.8)).write(to: jpg)
            let found = PhotoFiles.pictures(in: [dir])
            XCTAssertEqual(found.count, 1)
            let items = PhotoFiles.shared.add(found)
            XCTAssertEqual(items.count, 1)
            let lib = PhotoLibrary()
            let thumb = await lib.thumb(items[0], side: 360)
            XCTAssertNotNil(thumb)
            return
        }

        let rssStart = rssMB()

        // 1. Scan folder + import (exact path FileImport.add runs before navigating to ProjectView)
        let tImport0 = CFAbsoluteTimeGetCurrent()
        let scanned = PhotoFiles.scanPictures(in: [folder])
        let tScan = (CFAbsoluteTimeGetCurrent() - tImport0) * 1000
        XCTAssertGreaterThan(scanned.count, 100, "Expected large folder in PF_BENCH_DIR")

        let items = PhotoFiles.shared.addScanned(scanned, roots: [folder])
        let sorted = items.sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
        let storeDir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-bench-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: storeDir) }
        let store = Store(dir: storeDir)
        let pid = store.createProject(name: folder.lastPathComponent, items: sorted)
        let tImportTotal = (CFAbsoluteTimeGetCurrent() - tImport0) * 1000
        let project = try XCTUnwrap(store.project(pid))
        XCTAssertEqual(project.items.count, scanned.count)

        // 1b. Stage-1 instant first paint (what ItemThumb shows first on cold uncached SD cards)
        let libPaint = PhotoLibrary()
        let firstScreen = Array(project.items.prefix(24))
        let tPaint0 = CFAbsoluteTimeGetCurrent()
        var paintLoaded = 0
        await withTaskGroup(of: Bool.self) { group in
            for it in firstScreen {
                group.addTask { await libPaint.fastFileThumb(it, side: 360) != nil }
            }
            for await ok in group { if ok { paintLoaded += 1 } }
        }
        let tFirstPaint = (CFAbsoluteTimeGetCurrent() - tPaint0) * 1000
        XCTAssertEqual(paintLoaded, firstScreen.count, "Every first-screen instant preview must load")

        // 2. First screen crisp 420px thumbnails: 24 visible cells, cold memory cache
        let lib = PhotoLibrary()
        let tFirst0 = CFAbsoluteTimeGetCurrent()
        var firstOneMs: Double = 0
        var loadedCount = 0
        await withTaskGroup(of: (Int, Bool).self) { group in
            for (idx, it) in firstScreen.enumerated() {
                group.addTask {
                    let img = await lib.thumb(it, side: 360)
                    return (idx, img != nil)
                }
            }
            for await (_, ok) in group {
                if ok {
                    loadedCount += 1
                    if loadedCount == 1 {
                        firstOneMs = (CFAbsoluteTimeGetCurrent() - tFirst0) * 1000
                    }
                }
            }
        }
        let tFirstScreen = (CFAbsoluteTimeGetCurrent() - tFirst0) * 1000
        XCTAssertEqual(loadedCount, firstScreen.count, "Every first-screen thumbnail must load")
        let rssAfterFirst = rssMB()

        // 3. Fast scroll cancellation + jump to index 1500 (120 offscreen tasks started & cancelled after 10ms, then 24 visible)
        let offscreen = Array(project.items.dropFirst(24).prefix(120))
        let jumpStart = min(1500, max(0, project.items.count - 24))
        let jumpVisible = Array(project.items[jumpStart..<min(jumpStart + 24, project.items.count)])
        let offTasks = offscreen.map { it in
            Task { _ = await lib.thumb(it, side: 360) }
        }
        try await Task.sleep(for: .milliseconds(10))
        for t in offTasks { t.cancel() }

        let tJump0 = CFAbsoluteTimeGetCurrent()
        var jumpLoaded = 0
        await withTaskGroup(of: Bool.self) { group in
            for it in jumpVisible {
                group.addTask { await lib.thumb(it, side: 360) != nil }
            }
            for await ok in group { if ok { jumpLoaded += 1 } }
        }
        let tJump = (CFAbsoluteTimeGetCurrent() - tJump0) * 1000
        XCTAssertEqual(jumpLoaded, jumpVisible.count)
        let rssPeak = rssMB()

        // 4. Warm restart: brand new PhotoLibrary (cold RAM cache), reload first 24 cells from L2 disk cache
        try await Task.sleep(for: .milliseconds(80))
        let lib2 = PhotoLibrary()
        let tWarm0 = CFAbsoluteTimeGetCurrent()
        var warmLoaded = 0
        await withTaskGroup(of: Bool.self) { group in
            for it in firstScreen {
                group.addTask { await lib2.thumb(it, side: 360) != nil }
            }
            for await ok in group { if ok { warmLoaded += 1 } }
        }
        let tWarm = (CFAbsoluteTimeGetCurrent() - tWarm0) * 1000
        XCTAssertEqual(warmLoaded, firstScreen.count)

        // 5. Viewer lookup cost (what ViewerView.pager does across all items) + large photo load
        let ids = project.items.map(\.id)
        let tLookup0 = CFAbsoluteTimeGetCurrent()
        var foundItems = 0
        for id in ids { if project.item(id) != nil { foundItems += 1 } }
        let tLookup = (CFAbsoluteTimeGetCurrent() - tLookup0) * 1000
        XCTAssertEqual(foundItems, ids.count)

        let tLarge0 = CFAbsoluteTimeGetCurrent()
        let largeImg = await lib2.large(project.items[jumpStart].id)
        let tLarge = (CFAbsoluteTimeGetCurrent() - tLarge0) * 1000
        XCTAssertNotNil(largeImg)

        let tLargeRaw0 = CFAbsoluteTimeGetCurrent()
        let largeRaw = await lib2.large(project.items[0].id)
        let tLargeRaw = (CFAbsoluteTimeGetCurrent() - tLargeRaw0) * 1000
        XCTAssertNotNil(largeRaw)

        // Verify portrait orientation matches full PhotoSource.load on a rotated camera JPEG if present.
        for it in project.items.dropFirst(1355).prefix(80) {
            if let u = PhotoFiles.shared.fastURL(for: it.id), let facts = PhotoFiles.read(u), facts.h > facts.w {
                let rawThumb = await lib2.thumb(it, side: 360)
                let thumb = try XCTUnwrap(rawThumb)
                let tw = thumb.cgImage?.width ?? Int(thumb.size.width)
                let th = thumb.cgImage?.height ?? Int(thumb.size.height)
                XCTAssertGreaterThan(th, tw, "Portrait MPF thumbnail must stay upright (\(tw)x\(th) vs \(facts.w)x\(facts.h))")
                break
            }
        }

        // 6. Report
        let summary = """
        PERF_LOADING_BENCH count=\(project.items.count)
        PERF_ROW scan_ms=\(String(format: "%.1f", tScan))
        PERF_ROW import_total_ms=\(String(format: "%.1f", tImportTotal))
        PERF_ROW first_paint_24_ms=\(String(format: "%.1f", tFirstPaint))
        PERF_ROW first_thumb_ms=\(String(format: "%.1f", firstOneMs))
        PERF_ROW first_screen_24_ms=\(String(format: "%.1f", tFirstScreen))
        PERF_ROW scroll_jump_24_ms=\(String(format: "%.1f", tJump))
        PERF_ROW warm_reopen_24_ms=\(String(format: "%.1f", tWarm))
        PERF_ROW project_item_lookup_all_ms=\(String(format: "%.1f", tLookup))
        PERF_ROW viewer_large_jpg_ms=\(String(format: "%.1f", tLarge))
        PERF_ROW viewer_large_raw_ms=\(String(format: "%.1f", tLargeRaw))
        PERF_ROW rss_start_mb=\(String(format: "%.1f", rssStart))
        PERF_ROW rss_after_first_mb=\(String(format: "%.1f", rssAfterFirst))
        PERF_ROW rss_peak_mb=\(String(format: "%.1f", rssPeak))
        """
        print(summary)
    }
}
