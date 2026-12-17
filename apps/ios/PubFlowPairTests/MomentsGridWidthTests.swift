import SwiftUI
import XCTest
@testable import PubFlow

/// A 朋友圈 发布稿 on the iPad: back from Photos, the 九宫格 ran past the right edge of the
/// screen, its third column cut off, until the 发布稿 was opened again. Leaving the App lays the page out once more at
/// the other orientation's width (the App switcher's picture), as turning the iPad does. Whatever widths the page goes
/// through, the card stays as wide as the page, its photos as on a 发布稿 opened at that width.
@MainActor
final class MomentsGridWidthTests: XCTestCase {

    final class Measured { var size: CGSize = .zero }

    private struct Page: View {
        let project: Project
        let post: Post
        let measured: Measured
        var body: some View {
            VStack(spacing: 0) {
                MomentsCard(project: project, post: post, coll: nil)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { measured.size = $0 }
                Spacer(minLength: 0)
            }
        }
    }

    func testGridComesBackToThePageWidth() async throws {
        let (store, project, post) = try makePost(photos: 9)
        let measured = Measured()
        let host = UIHostingController(rootView: Page(project: project, post: post, measured: measured)
            .environmentObject(store).environmentObject(PhotoLibrary()))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 834, height: 1194))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        await settle(window, CGSize(width: 834, height: 1194))
        let portrait = measured.size
        XCTAssertGreaterThan(portrait.height, 300, "the card was not laid out: \(portrait)")
        XCTAssertLessThanOrEqual(portrait.width, 834.5, "the card is wider than a portrait page: \(portrait)")

        // Out to Photos: the App switcher's picture is laid out landscape.
        await settle(window, CGSize(width: 1194, height: 834))
        XCTAssertLessThanOrEqual(measured.size.width, 1194.5, "the card is wider than a landscape page: \(measured.size)")

        // Back: portrait again.
        await settle(window, CGSize(width: 834, height: 1194))
        XCTAssertLessThanOrEqual(measured.size.width, 834.5, "the 九宫格 kept the landscape width, past the screen's edge: \(measured.size)")
        XCTAssertEqual(measured.size.height, portrait.height, accuracy: 1, "the photos are not their portrait size again: \(measured.size) vs \(portrait)")
    }

    private func settle(_ window: UIWindow, _ size: CGSize) async {
        window.frame = CGRect(origin: .zero, size: size)
        for _ in 0 ..< 8 {
            window.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(60))
        }
    }

    private func makePost(photos: Int) throws -> (Store, Project, Post) {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pf-moments-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent("store"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: tmp) }
        var urls: [URL] = []
        for i in 0 ..< photos {
            let img = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 200)).image { ctx in
                UIColor(hue: CGFloat(i) / CGFloat(photos), saturation: 0.5, brightness: 0.7, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
            }
            let u = tmp.appendingPathComponent(String(format: "MO_%04d.JPG", i + 1))
            try XCTUnwrap(img.jpegData(compressionQuality: 0.8)).write(to: u)
            urls.append(u)
        }
        let store = Store(dir: tmp.appendingPathComponent("store"))
        let items = PhotoFiles.shared.add(urls)
        let pid = store.createProject(name: "朋友圈宽度", items: items)
        let posts = store.addPosts(pid, cid: nil, picks: [(.mo, items.map(\.id))])
        let project = try XCTUnwrap(store.project(pid))
        let post = try XCTUnwrap(project.post(try XCTUnwrap(posts.first)))
        return (store, project, post)
    }
}
