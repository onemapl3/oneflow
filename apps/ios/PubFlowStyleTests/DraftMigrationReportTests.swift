import XCTest
@testable import PubFlow

final class DraftMigrationReportTests: XCTestCase {
    @MainActor
    func testRealSaveBecomesDrafts() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["PUBFLOW_BACKUP_JSON"], !path.isEmpty else { throw XCTSkip("no backup given") }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let projects = try JSONDecoder().decode([Project].self, from: data).map(Store.migrated)
        var lines = ["# 发布稿迁移清单", "", "手机备份：`\(path)`", ""]
        var postsTotal = 0, draftsTotal = 0, mergedTotal = 0
        for p in projects {
            let old = p.legacyPosts ?? []
            let made = DraftMigration.drafts(from: old)
            let (after, allBack) = Store.withDrafts(p)
            XCTAssertTrue(allBack, "\(p.name): a post did not come back as it was")
            postsTotal += old.count
            draftsTotal += after.drafts.count
            mergedTotal += made.merged.count
            XCTAssertEqual(after.drafts.flatMap(\.targets).count, old.count, "\(p.name): a platform went missing")
            // Nothing lost: each post, read back from its draft, is what it was (`DraftMigration.check`, and field by field).
            for post in old {
                guard var back = after.post(post.id) else {
                    XCTFail("\(p.name): post \(post.id) has no platform")
                    continue
                }
                XCTAssertEqual(DraftMigration.check(post, back), [], "\(p.name) \(post.platform.label)")
                back.draftID = nil
                back.sharing = nil
                var was = post
                was.aspect = .original
                XCTAssertEqual(back.platform, was.platform, "\(p.name)")
                XCTAssertEqual(back.ids, Array(was.ids.prefix(was.platform.limit)), "\(p.name) \(was.platform.label): photos")
                XCTAssertEqual(back.caption.title, was.caption.title, "\(p.name) \(was.platform.label): title")
                XCTAssertEqual(back.caption.body, was.caption.body, "\(p.name) \(was.platform.label): text")
                XCTAssertEqual(back.caption.tags, was.platform == .mo ? [] : was.caption.tags, "\(p.name) \(was.platform.label): topics")
                XCTAssertEqual(back.records, was.records, "\(p.name) \(was.platform.label): records")
                XCTAssertEqual(back.style.map(\.template), was.style.map(\.template), "\(p.name) \(was.platform.label): frame")
                XCTAssertEqual(back.shape, was.shape, "\(p.name) \(was.platform.label): 比例")
                XCTAssertEqual(back.video, was.video, "\(p.name) \(was.platform.label): video")
                XCTAssertEqual(back.live, was.live, "\(p.name) \(was.platform.label): live")
                XCTAssertEqual(back.photoMarks, was.photoMarks, "\(p.name) \(was.platform.label): single photos")
                XCTAssertEqual(back.photoShapes, was.photoShapes, "\(p.name) \(was.platform.label): single photos' 比例")
            }
            guard !old.isEmpty else { continue }
            lines.append("## \(p.name)：\(old.count) 条 → \(after.drafts.count) 条发布稿")
            lines.append("")
            for d in after.drafts {
                let c = p.collection(d.cid)?.name ?? "未归入合集"
                let platforms = d.posts().map { post -> String in
                    let state = post.isDraft ? "草稿" : (post.last?.state(post.platform)?.state).map(stateText) ?? "发过"
                    return "\(post.platform.label) \(post.ids.count) 张（\(state)）"
                }
                let together = d.targets.count > 1 ? "**合成一条**：" : ""
                lines.append("- \(together)\(c) · \(platforms.joined(separator: "、"))")
            }
            lines.append("")
        }
        lines.insert("共 \(postsTotal) 条（一个平台一条）→ \(draftsTotal) 条发布稿，其中 \(mergedTotal) 条由同一批建的几条合成；其余照原样各成一条。", at: 4)
        lines.insert("", at: 5)
        let report = lines.joined(separator: "\n")
        print(report)
        if let out = env["PUBFLOW_BACKUP_REPORT"], !out.isEmpty {
            try report.write(to: URL(fileURLWithPath: out), atomically: true, encoding: .utf8)
        }
    }

    /// The app starting on a copy of the phone's folder, as it will once installed (`Store(dir:)`): the phone's settings
    /// read, nothing blocked, the drafts written with every post back as it was, the file as it was kept beside it; started
    /// again, nothing more to do. Runs only when given the folder:
    ///   TEST_RUNNER_PUBFLOW_BACKUP_DIR=<backup>/PubFlow
    @MainActor
    func testRealFolderStartsUp() throws {
        guard let src = ProcessInfo.processInfo.environment["PUBFLOW_BACKUP_DIR"], !src.isEmpty else { throw XCTSkip("no backup folder given") }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("pf-real-\(UUID().uuidString)", isDirectory: true)
        try fm.copyItem(at: URL(fileURLWithPath: src, isDirectory: true), to: dir)
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("projects.json")
        let original = try Data(contentsOf: file)
        XCTAssertNoThrow(try JSONDecoder().decode(AppSettings.self, from: Data(contentsOf: dir.appendingPathComponent("settings.json"))),
                         "the phone's settings do not read")
        let old = try JSONDecoder().decode([Project].self, from: original).map(Store.migrated)
        let s = Store(dir: dir)
        XCTAssertNil(s.blocked, "the app would start read-only")
        let written = try JSONDecoder().decode([Project].self, from: Data(contentsOf: file))
        XCTAssertEqual(written.map(\.id), old.map(\.id))
        for p in old {
            let now = try XCTUnwrap(written.first { $0.id == p.id })
            XCTAssertTrue(Store.allBack(p.legacyPosts ?? [], now), "\(p.name): a post did not come back as it was")
        }
        let kept = try fm.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("projects-before-drafts-") }
        XCTAssertEqual(kept.count, 1)
        if let k = kept.first { XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(k)), original) }
        let again = Store(dir: dir)
        XCTAssertNil(again.blocked)
        XCTAssertEqual(again.projects.map(\.drafts.count), s.projects.map(\.drafts.count))
        print("started on the phone's folder: \(s.projects.count) projects, \(s.projects.map(\.drafts.count).reduce(0, +)) 发布稿")
    }
}
