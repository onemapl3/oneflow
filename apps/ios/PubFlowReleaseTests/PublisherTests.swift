import XCTest
@testable import PubFlow

final class PublisherTests: XCTestCase {
    private let refusal = "这是测试单，正式版不接"
    private let body: HostJSON = ["images": ["01.jpg"], "platforms": ["xhs": ["mode": "images"]], "confirm": true]

    func testRejectsTestOrdersBeforeQueueAndAfterUpgrade() throws {
        XCTAssertFalse(Build.testing)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let queue = try HostJobs(root: root)
        defer { try? FileManager.default.removeItem(at: root) }
        func upload(_ id: String) throws {
            let photo = root.appendingPathComponent("test.jpg")
            try Data([0xff, 0xd8, 0xff, 0xd9]).write(to: photo)
            try queue.install(photo, id: id, name: "01.jpg", device: "phone")
        }
        var test = body
        test["dry"] = true
        try upload("new-test")
        XCTAssertThrowsError(try queue.submit(id: "new-test", body: test, device: "phone")) { error in
            let reply = HostReply(error: error)
            XCTAssertEqual(reply.code, 400)
            let data = (try? JSONSerialization.data(withJSONObject: reply.json)) ?? Data()
            XCTAssertEqual(RelayError.http(reply.code, String(decoding: data, as: UTF8.self)).localizedDescription, self.refusal)
        }
        XCTAssertNil(try queue.claim(), "新测试单被发布机领走了")

        try upload("old-test")
        _ = try queue.submit(id: "old-test", body: body, device: "phone")
        test["id"] = "old-test"
        try JSONSerialization.data(withJSONObject: test).write(to: queue.directory.appendingPathComponent("old-test/manifest.json"))
        let restored = try HostJobs(root: root)
        XCTAssertNil(try restored.claim(), "升级前排队的测试单被发布机领走了")
        let status = try restored.status("old-test")
        XCTAssertEqual(status.state, "failed")
        XCTAssertEqual(status.platforms["xhs"]?.message, refusal)

        try upload("real-job")
        var real = body
        real["dry"] = false
        _ = try restored.submit(id: "real-job", body: real, device: "phone")
        XCTAssertEqual(try restored.claim()?.id, "real-job")
    }

    func testRejectsRelayTestOrderBeforeDownload() throws {
        var test = body
        test["id"] = "test-job"
        test["dry"] = true
        let manifest = try JSONDecoder().decode(PublisherManifest.self, from: JSONSerialization.data(withJSONObject: test))
        let work = RelayWork(relay: URL(string: "https://relay.invalid")!, publisher: "ipad", manifest: manifest)
        XCTAssertThrowsError(try work.media()) { error in
            XCTAssertEqual(error.localizedDescription, self.refusal)
        }
    }

    func testOldRehearsalReceiptsRemainUnsent() throws {
        for state in [PubState.done, .needsUser] {
            let receipt = PubPlatform(state: state, message: "试运行完成：已填好，停在发布前，没有发出")
            let record = PubRecord(id: "old-test", platforms: ["xhs": receipt])
            XCTAssertFalse(receipt.published)
            XCTAssertEqual(stateText(receipt), "未发布")
            XCTAssertTrue(record.published.isEmpty)
            XCTAssertTrue([record].seen(.xhs).isEmpty)
        }
        XCTAssertTrue(PubPlatform(state: .done, message: "已发布").published)
    }
}
