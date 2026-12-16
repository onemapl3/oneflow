#if targetEnvironment(macCatalyst)
import Foundation
import PiSwiftAgent
import PiSwiftAI

enum MacBrain {
    @MainActor
    static func brain() async throws -> AgentBrain {
        // 设置 → 模型's source: an endpoint, or the ChatGPT sign-in there.
        if ModelSource.usesEndpoint || SubscriptionModels.shared.signedIn { return try await AgentModels.brain() }
        guard codexToken() != nil else {
            throw ModelError("这台 Mac 还没有可用的模型：请在「设置 → 模型」登录 ChatGPT。")
        }
        let slug = codexModel() ?? SubscriptionModels.preferred
        guard let model = codexPiModel(slug) else { throw ModelError("所选模型暂时用不了，请在「设置 → 模型」换一个。") }
        return AgentBrain(model: model, thinking: .low, credential: { codexToken() })
    }

    /// Where the model comes from, in words for the 发布机 page.
    @MainActor
    static var source: String? {
        if let endpoint = ModelSource.endpoint {
            return ModelEndpoints.shared.token(endpoint) != nil ? endpoint.name + "（设置 → 模型）" : nil
        }
        if SubscriptionModels.shared.signedIn { return "ChatGPT（设置 → 模型）" }
        return codexToken() != nil ? "ChatGPT（这台 Mac 上 Codex 的登录）" : nil
    }

    /// The model Codex writes with on this Mac (its config, else OneFlow's own pick).
    static var codexSlug: String { codexModel() ?? SubscriptionModels.preferred }

    /// 帮我写 and 生成话题 when 设置 → 模型 is not signed in: Codex's sign-in on this Mac writes, the reply's JSON object
    /// (`instructions` ask for one) as text. Throws what went wrong in words for the page.
    static func write(instructions: String, input: String) async throws -> (text: String, model: String) {
        guard let token = codexToken() else { throw ModelError(SubscriptionModels.signInFirst) }
        let slug = codexSlug
        guard let model = codexPiModel(slug) else { throw ModelError("所选模型暂时用不了，请在「设置 → 模型」换一个。") }
        var options = SimpleStreamOptions()
        options.apiKey = token
        options.reasoning = .low
        let reply = try await completeSimple(model: model, context: Context(systemPrompt: instructions, messages: [.user(UserMessage(content: .text(input)))]),
                                             options: options)
        if reply.stopReason == .error || reply.stopReason == .aborted {
            throw ModelError(AgentModels.explained(reply.errorMessage ?? "模型没有回复，请再试一次。"))
        }
        let text = reply.content.compactMap { block -> String? in if case .text(let t) = block { return t.text } else { return nil } }.joined()
        // Only the JSON object, without a fence or words round it.
        guard let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a < b else {
            throw ModelError("模型没有按格式给出文案，请再试一次")
        }
        return (String(text[a...b]), slug)
    }

    private static var codexDir: URL { URL(fileURLWithPath: AgentBrowser.realHome).appending(path: ".codex", directoryHint: .isDirectory) }

    /// Codex's ChatGPT access token, while it has not run out.
    nonisolated static func codexToken() -> String? {
        guard let data = try? Data(contentsOf: codexDir.appending(path: "auth.json")),
              let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tokens = o["tokens"] as? [String: Any], let access = tokens["access_token"] as? String else { return nil }
        let parts = access.split(separator: ".")
        if parts.count == 3 {
            var b64 = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
            if let payload = Data(base64Encoded: b64).flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }),
               let exp = payload["exp"] as? Double, exp < Date().timeIntervalSince1970 + 60 { return nil }
        }
        return access
    }

    /// The model Codex is set to (config.toml's top-level `model`).
    private static func codexModel() -> String? {
        guard let text = try? String(contentsOf: codexDir.appending(path: "config.toml"), encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            if line.hasPrefix("[") { break }
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, parts[0] == "model" { return parts[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
        }
        return nil
    }

    /// pi's Codex model for `slug`; one pi's catalog lacks takes gpt-6-sol's shape with its own id (as AgentModels does).
    private static func codexPiModel(_ slug: String) -> Model? {
        if let model = getModel(provider: "openai-codex", modelId: slug) { return model }
        guard let base = getModel(provider: "openai-codex", modelId: "gpt-6-sol"),
              var json = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(base))) as? [String: Any] else { return nil }
        json["id"] = slug
        json["name"] = slug
        return (try? JSONSerialization.data(withJSONObject: json)).flatMap { try? JSONDecoder().decode(Model.self, from: $0) }
    }
}
#endif
