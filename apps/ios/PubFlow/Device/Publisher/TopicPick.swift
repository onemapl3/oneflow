import Foundation

enum TopicPick {
    static let most = 5
    static let seconds = 30.0

    struct Answer {
        /// From the names listed, best first.
        var picks: [String]
        /// Topics to look for (typed after the #), kept only when 小红书 has them.
        var search: [String]
    }

    struct NoAnswer: LocalizedError {
        var errorDescription: String? { "模型 \(Int(TopicPick.seconds)) 秒没有回复" }
    }

    /// There is a model to ask on this device (an endpoint with its token, or the ChatGPT sign-in; on the Mac 发布机 also
    /// Codex's sign-in on that Mac, as `MacBrain`).
    @MainActor static var available: Bool {
        #if targetEnvironment(macCatalyst)
        if MacBrain.codexToken() != nil { return true }
        #endif
        return SubscriptionModels.shared.available
    }

    /// The post in words: all the model is told of it.
    struct Words {
        var title: String
        var body: String
        var tags: [String]
        var place: String
    }

    static func bare(_ s: String) -> String {
        String(s.drop { $0 == "#" || $0 == "＃" }.filter { !$0.isWhitespace }).lowercased()
    }

    static func rules(_ n: Int) -> String {
        """
        你替发帖的人从平台列出的话题里挑几个带上，像认真发帖的人自己挑那样，只要贴切的：
        - 贴切：话题说的就是这篇讲的事、地方、人、东西或季节。
        - 不要：只是字面相同、意思不相干的（「随风飘动的蓝丝带」不带「随风」「飘动」；叫「王子」的狗不带「小王子」）；别的城市、人、季节；帖子没讲的题材和服务（写真、婚纱、穿搭、攻略、教程、探店、好物、团购、约拍之类）；只是沾边、不贴切的（比如讲枫叶的不带「季节限定」「周末好去处」）；和帖子自己的话题意思重复的。
        - 拿不准就不要。最多 \(n) 个，一般两三个就够，宁少勿滥。
        picks 只从候选里原样抄，最贴切的在前；没有贴切的就回空列表。
        search：候选只有平台首屏的几个，常常不相干。另给几个小红书上常见、又贴切这篇的话题名（地名、主题这类短词，不带 #，不和帖子自己的话题重复），发布机会到平台上搜，真有这个话题才加。picks 和 search 加起来最多 \(n) 个。
        """
    }

    /// What the model is told of the post and the list: words only.
    static func request(_ m: Words, listed: [String]) -> String {
        var lines = ["标题：" + m.title, "正文：" + m.body]
        if !m.tags.isEmpty { lines.append("帖子自己的话题：" + m.tags.joined(separator: "、")) }
        if !m.place.isEmpty { lines.append("地点：" + m.place) }
        return lines.joined(separator: "\n") + "\n\n候选话题（平台列出的顺序）：\n" + listed.joined(separator: "\n")
    }

    /// One ask: what to take of `listed` and what to look for, `room` at most in all, none of the post's own.
    @MainActor static func ask(_ m: Words, listed: [String], room: Int) async throws -> Answer {
        let instructions = rules(room), input = request(m, listed: listed)
        let text = try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { @MainActor in
                let models = SubscriptionModels.shared
                #if targetEnvironment(macCatalyst)
                if !models.available {
                    return try await MacBrain.write(instructions: instructions + "\n只输出一个 JSON 对象：{\"picks\": [...], \"search\": [...]}",
                                                    input: input).text
                }
                #endif
                let model = try await models.generationModel()
                let list = ["type": "array", "items": ["type": "string"]] as [String: Any]
                return try await models.response(model: model, instructions: instructions,
                                                  content: [["type": "input_text", "text": input]], format: "topic_pick",
                                                  schema: ["type": "object", "additionalProperties": false, "required": ["picks", "search"],
                                                           "properties": ["picks": list, "search": list]])
            }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw NoAnswer()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
        struct Said: Decodable { var picks: [String]; var search: [String] }
        guard let said = try? JSONDecoder().decode(Said.self, from: Data(text.utf8)) else {
            throw ModelError("模型的回复读不懂")
        }
        var seen = Set(m.tags.map(bare))
        func fresh(_ name: String) -> Bool {
            let b = bare(name)
            return !b.isEmpty && seen.insert(b).inserted
        }
        let picks = said.picks.filter { listed.contains($0) && fresh($0) }
        let search = said.search.map { String($0.drop { $0 == "#" || $0 == "＃" }).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.contains(where: \.isWhitespace) && $0.count <= 20 && fresh($0) }
        let keep = Array(picks.prefix(room))
        return Answer(picks: keep, search: Array(search.prefix(room - keep.count)))
    }
}

extension TopicPick.Words {
    init(_ m: PublisherManifest) { self.init(title: m.title, body: m.body, tags: m.tags, place: m.place) }
}
