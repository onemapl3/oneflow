import XCTest
@testable import PubFlow

final class XhsTopicRulesTests: XCTestCase {
    func testPhotographyActivityAndExistingTestTopic() {
        let photography = "#摄影\n活动话题·\n301.3亿浏览"
        let rows = ["#摄影老师请回答\n6.6亿浏览", photography, "#摄影跟拍\n3.3亿浏览"]
        XCTAssertEqual(XhsTopicRules.candidate(for: "摄影", rows: rows, isOwnTopic: true), photography)
        let existing = "#测试\n3053.6万浏览"
        let choices = ["#测试\n新建话题", "#测试一下\n6万浏览", existing]
        XCTAssertEqual(XhsTopicRules.candidate(for: "测试", rows: choices, isOwnTopic: true), existing)
        XCTAssertNil(XhsTopicRules.candidate(for: "摄影", rows: choices, isOwnTopic: true))
    }

    func testNoExtraTopicsWhenRecommendationsAreOff() {
        let own = ["摄影", "测试"]

        XCTAssertEqual(XhsTopicRules.missingOwnTopics(own, selected: ["日常练习"]), own)
        XCTAssertEqual(XhsTopicRules.missingOwnTopics(own, selected: ["#摄影", "#测试"]), [])
        XCTAssertEqual(XhsTopicRules.unexpectedTopics(["摄影", "测试", "日常练习"], requested: own,
                                                      suggestionsEnabled: false), ["日常练习"])
        XCTAssertEqual(XhsTopicRules.unexpectedTopics(["摄影", "测试", "日常练习"], requested: own,
                                                      suggestionsEnabled: true), [])
    }

    func testSimplifiedTestMustNotBecomeTraditionalTest() {
        let requested = "#测试\n新建话题"
        let traditional = "#測試\n3054.1万浏览"
        let rows = [requested, "#测试一下\n6万浏览", traditional]
        XCTAssertEqual(XhsTopicRules.candidate(for: "测试", rows: rows, isOwnTopic: true), requested)
        XCTAssertNil(XhsTopicRules.candidate(for: "测试", rows: rows, isOwnTopic: false))
        XCTAssertEqual(XhsTopicRules.missingOwnTopics(["测试"], selected: ["測試"]), ["测试"])
    }

    func testNewTopicCanBeSelectedOnlyForAnAuthorsOwnTopic() {
        let fresh = "#测试\n新建话题"
        XCTAssertEqual(XhsTopicRules.candidate(for: "测试", rows: [fresh], isOwnTopic: true), fresh)
        XCTAssertNil(XhsTopicRules.candidate(for: "测试", rows: [fresh], isOwnTopic: false))
        XCTAssertNil(XhsTopicRules.candidate(for: "测试", rows: [fresh + "模板"], isOwnTopic: true))
    }

    func testRecoveryNamesMissingTopicsAndRespectsSuggestionChoice() {
        let disabled = XhsTopicRules.recoveryTopicInstructions(ownTopics: ["摄影", "测试"], suggestionsEnabled: false)
        XCTAssertTrue(disabled.contains("#摄影 #测试"))
        XCTAssertTrue(disabled.contains("不得增加任何平台推荐话题"))
        XCTAssertTrue(disabled.contains("任何话题选不上就跳过该项"))

        let enabled = XhsTopicRules.recoveryTopicInstructions(ownTopics: ["摄影", "测试"], suggestionsEnabled: true)
        XCTAssertTrue(enabled.contains("推荐话题是附加项，不能代替"))
    }

    func testWebModelNamesSkippedAndMissingTopics() {
        let note = XhsTopicRules.modelNote(requested: ["摄影", "上海", "胶片"],
                                          filled: ["话题": ["#上海"], "跳过的话题": ["摄影", "#秋天", "上海"]])
        XCTAssertEqual(note, "话题没选上，已跳过：#摄影、#胶片、#秋天")
    }

    func testUnavailableTopicStillReachesPublishButton() {
        let requested = ["摄影", "选不到的测试话题", "枫叶"]
        let selected = ["摄影", "枫叶"]
        let result = XhsTopicRules.check(requested: requested, recommended: [], selected: selected, suggestionsEnabled: false)
        XCTAssertNil(result.problem)
        XCTAssertEqual(result.note, "话题没选上，已跳过：#选不到的测试话题")
        let extra = XhsTopicRules.check(requested: selected, recommended: ["推荐项"], selected: selected, suggestionsEnabled: true)
        XCTAssertNil(extra.problem)
        XCTAssertEqual(extra.note, "话题没选上，已跳过：#推荐项")
    }
}
