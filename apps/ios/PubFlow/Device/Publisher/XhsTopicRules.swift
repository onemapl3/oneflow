import Foundation

/// Topic selection and receipts for the device and web publishers.
enum XhsTopicRules {
    static func normalized(_ topic: String) -> String {
        TopicPick.bare(topic)
    }

    static func missingOwnTopics(_ requested: [String], selected: [String]) -> [String] {
        let selectedNames = Set(selected.map(normalized))
        return requested.filter { !selectedNames.contains(normalized($0)) }
    }

    static func unexpectedTopics(_ selected: [String], requested: [String], suggestionsEnabled: Bool) -> [String] {
        guard !suggestionsEnabled else { return [] }
        let requestedNames = Set(requested.map(normalized))
        return selected.filter { !requestedNames.contains(normalized($0)) }
    }

    static func candidate(for name: String, rows: [String], isOwnTopic: Bool) -> String? {
        let want = normalized(name)
        var newTopic: String?
        for row in rows {
            let lines = row.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let title = lines.first, normalized(title) == want else { continue }
            // An activity badge can occupy a line of its own. A new-topic entry can precede an existing one.
            let details = lines.dropFirst().joined()
            if details.contains("浏览") || details.localizedCaseInsensitiveContains("views") { return row }
            if isOwnTopic && details == "新建话题" { newTopic = row }
        }
        return newTopic
    }

    static func recoveryTopicInstructions(ownTopics: [String], suggestionsEnabled: Bool) -> String {
        let requested = ownTopics.map { "#" + normalized($0) }.joined(separator: " ")
        var lines = [
            "稿子自带的话题逐个尝试，不能替换或改写：\(requested.isEmpty ? "（没有）" : requested)。每个都要从小红书列表点选，回读确认是蓝色话题标签。",
        ]
        lines.append("每个稿件话题和你挑中的推荐话题直接调用一次 [\"pick-topic\", \"话题名\"]，工具会输入、精确点选并回读。不要自己再输入 #话题。")
        if suggestionsEnabled {
            lines.append("只有本稿勾选了「带平台推荐话题」才可追加平台推荐话题。推荐话题是附加项，不能代替上面稿子自带的话题。")
        } else {
            lines.append("本稿没有勾选「带平台推荐话题」，只选上面稿子自带的话题，不得增加任何平台推荐话题。")
        }
        lines.append("任何话题选不上就跳过该项，继续填到发布前，不重试、不留普通文字。仅因话题没选上仍回报 ok=true。")
        return lines.joined(separator: "\n")
    }

    struct Check {
        let problem: String?
        let note: String
    }

    /// Outside the 小红书 image editor the model reads the final chips (or plain hashtags) itself.
    static func modelNote(requested: [String], filled: [String: Any]) -> String {
        let skipped = filled["跳过的话题"] as? [String] ?? []
        let selected = filled["话题"] as? [String] ?? []
        return check(requested: requested, recommended: skipped, selected: selected, suggestionsEnabled: true).note
    }

    static func check(requested: [String], recommended: [String], selected: [String], suggestionsEnabled: Bool) -> Check {
        let unexpected = unexpectedTopics(selected, requested: requested, suggestionsEnabled: suggestionsEnabled)
        let problem = unexpected.isEmpty ? nil : "未勾选推荐却多出了话题：" + unexpected.joined(separator: "、")
        let attempted = (requested + (suggestionsEnabled ? recommended : []))
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "#＃ ")) }.filter { !$0.isEmpty }
        var seen = Set<String>()
        let missing = missingOwnTopics(attempted, selected: selected).filter { seen.insert(normalized($0)).inserted }
        let names = missing.map { "#" + $0 }.joined(separator: "、")
        return Check(problem: problem, note: missing.isEmpty ? "" : "话题没选上，已跳过：\(names)")
    }
}
