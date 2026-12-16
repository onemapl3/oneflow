import XCTest
@testable import PubFlow

final class CaptionTests: XCTestCase {
    func testWhatTheAgentWritesFillsOnlyWhatIsEmpty() {
        let written = CaptionAgent.Written(title: "秋天里", body: "一段很长的文字", tags: ["#秋天", "胶片", " Kodak Gold 200 ", "胶片", ""])
        // The body typed in stays; the empty title is filled; topics are offered, those there already left out.
        var c = Caption(note: "", title: "", body: "Kodak Gold 200\n示例城", tags: ["胶片"])
        let offered = CaptionAgent.fill(&c, with: written, platform: .xhs, fill: true)
        XCTAssertEqual(c.title, "秋天里")
        XCTAssertEqual(c.body, "Kodak Gold 200\n示例城", "the body typed in was written over")
        XCTAssertEqual(c.tags, ["胶片"], "topics were added without being picked")
        XCTAssertEqual(offered, ["秋天", "Kodak Gold 200"])
        // A title typed in stays too.
        var typed = Caption(note: "", title: "秋的讯息", body: "", tags: [])
        _ = CaptionAgent.fill(&typed, with: written, platform: .dy, fill: true)
        XCTAssertEqual(typed.title, "秋的讯息")
        XCTAssertEqual(typed.body, "一段很长的文字")
        // 生成话题: topics only, nothing else touched.
        var only = Caption(note: "", title: "", body: "", tags: [])
        XCTAssertEqual(CaptionAgent.fill(&only, with: written, platform: .xhs, fill: false), ["秋天", "胶片", "Kodak Gold 200"])
        XCTAssertEqual(only, Caption(note: "", title: "", body: "", tags: []))
        // 朋友圈: its text where empty, no topics.
        var mo = Caption(note: "", title: "", body: "", tags: [])
        XCTAssertEqual(CaptionAgent.fill(&mo, with: written, platform: .mo, fill: true), [])
        XCTAssertEqual(mo.body, "一段很长的文字")
        var moTyped = Caption(note: "", title: "", body: "秋的讯息", tags: [])
        _ = CaptionAgent.fill(&moTyped, with: written, platform: .mo, fill: true)
        XCTAssertEqual(moTyped.body, "秋的讯息")
    }

    @MainActor
    func testPlaceForThePlatformLeavesTheCountryOut() {
        XCTAssertEqual(PublishRun.area("中国 青山"), "青山")
        XCTAssertEqual(PublishRun.area("中国 共青国家森林公园"), "共青国家森林公园")
        XCTAssertNil(PublishRun.area("中国"))
        XCTAssertNil(PublishRun.area(""))
        XCTAssertNil(PublishRun.area(nil))
    }

    @MainActor
    func testMomentsTakeTheTitleAndTheTextTogether() {
        let c = Caption(note: "去公园", title: "秋的讯息", body: "Kodak Gold 200\n示例城", tags: ["秋天"])
        let mo = Store.caption(c, for: .mo)
        XCTAssertEqual(mo.body, "秋的讯息\nKodak Gold 200\n示例城")
        XCTAssertEqual(mo.title, "")
        XCTAssertEqual(mo.tags, [])
        XCTAssertEqual(mo.note, "去公园")
        XCTAssertEqual(Store.caption(Caption(note: "", title: "", body: "示例城", tags: []), for: .mo).body, "示例城")
        XCTAssertEqual(Store.caption(c, for: .xhs), c)
    }
}
