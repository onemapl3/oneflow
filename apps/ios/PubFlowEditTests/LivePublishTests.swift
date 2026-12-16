import ImageIO
import UIKit
import XCTest
@testable import PubFlow

/// 小红书 Live Photos (LivePhoto): what the phone sends the relay, and older saves.
final class LivePublishTests: XCTestCase {
    func testLiveManifest() {
        let p = LivePhoto.platform(count: 5, live: [3, 0, 3])
        XCTAssertEqual(p["mode"] as? String, "live")
        XCTAssertEqual(p["count"] as? Int, 5)
        XCTAssertEqual(p["live"] as? [String], ["01.mov", "04.mov"], "sorted, no repeats, 1-based like the images")
        XCTAssertEqual(LivePhoto.imageName(0), "01.jpg")
        XCTAssertEqual(LivePhoto.videoName(11), "12.mov")
        // The relay's limits (ops/relay/relay.py): NN.mov names, at most 18 photos, videos up to 40 MB.
        XCTAssertNotNil(LivePhoto.videoName(17).range(of: #"^\d{2}\.mov$"#, options: .regularExpression))
        XCTAssertEqual(Platform.xhs.limit, 18)
        XCTAssertEqual(LivePhoto.maxVideoBytes, 40 * 1024 * 1024)
    }

    func testPostLiveDecodesOldSaves() throws {
        var post = Post(cid: UUID(), platform: .xhs, ids: ["a", "b"], aspect: .r3x4, caption: Caption())
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(post)) as? [String: Any])
        json.removeValue(forKey: "live")
        let old = try JSONDecoder().decode(Post.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.live)
        XCTAssertTrue(old.keepsLive, "保留实况照片 is on unless turned off (12-08 18:46)")
        post.live = true
        XCTAssertEqual(try JSONDecoder().decode(Post.self, from: JSONEncoder().encode(post)).live, true)
    }

    func testStillIsAPlainJpeg() throws {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        let img = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30), format: fmt).image { c in
            UIColor.red.setFill()
            c.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
        }
        let data = try XCTUnwrap(LivePhoto.jpeg(try XCTUnwrap(img.cgImage)))
        XCTAssertEqual(Array(data.prefix(2)), [0xFF, 0xD8], "the relay takes NN.jpg only when it is a JPEG")
        let src = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        XCTAssertNil(props[kCGImagePropertyGPSDictionary], "no location in what leaves the phone")
        XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 40)
    }

    func testFailuresSayWhatToDo() {
        XCTAssertTrue(LivePhoto.Failure.oldRelay.localizedDescription.contains("关闭「保留实况照片」"))
        XCTAssertTrue(LivePhoto.Failure.tooBig(45 * 1_048_576).localizedDescription.contains("45 MB"))
        XCTAssertFalse(LivePhoto.isLive(nil))
    }
}
