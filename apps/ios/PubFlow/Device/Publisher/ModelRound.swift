import Foundation

/// Both inference paths receive the same numbered controls, picture and instructions.
struct ModelRound {
    let instructions: String
    let observation: String
    let jpeg: Data
    let actions: [String]

    var replySchema: [String: Any] {
        let optionalNumber = ["type": ["integer", "null"]]
        return ["type": "object", "additionalProperties": false,
                "properties": ["action": ["type": "string", "enum": actions], "reason": ["type": "string"],
                               "element": optionalNumber, "accountID": optionalNumber],
                "required": ["action", "reason", "element", "accountID"]]
    }

    @MainActor func ask() async throws -> String {
        #if PUBFLOW_TESTING
        if ModelTestMailbox.enabled {
            return try await ModelTestMailbox.ask(instructions: instructions, observation: observation,
                                                  schema: replySchema, jpeg: jpeg)
        }
        #endif
        return try await SubscriptionModels.shared.decide(self)
    }

}

#if PUBFLOW_TESTING
enum ModelTestMailbox {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("-oneflow-codex-test") }

    /// The paired Mac copies the request from this app's container and answers through devicectl.
    /// A unique reply path keeps late replies from an interrupted run out of the next one.
    static func ask(instructions: String, observation: String, schema: [String: Any],
                    jpeg: Data? = nil, model: String? = nil) async throws -> String {
        let id = UUID()
        var folder = RunRecord.documents.appendingPathComponent("model-test", isDirectory: true)
        if model != nil { folder.appendPathComponent("captions/" + id.uuidString, isDirectory: true) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let request = folder.appendingPathComponent("current.json")
        let reply = folder.appendingPathComponent(id.uuidString + ".json")
        var payload: [String: Any] = ["id": id.uuidString, "instructions": instructions, "observation": observation,
                                      "schema": schema]
        payload["jpeg"] = jpeg?.base64EncodedString()
        payload["model"] = model
        try JSONSerialization.data(withJSONObject: payload).write(to: request, options: .atomic)
        defer {
            try? FileManager.default.removeItem(at: request)
            try? FileManager.default.removeItem(at: reply)
            if model != nil { try? FileManager.default.removeItem(at: folder) }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(120))
        while ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(350))
            if let data = try? Data(contentsOf: reply), let answer = String(data: data, encoding: .utf8),
               let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                if let error = payload["error"] as? String { throw ModelError(error) }
                return answer
            }
        }
        throw ModelError("这一轮等待 Mac 上的 Codex 超时。")
    }
}
#endif

/// Only the fields defined for this action may reach the device. In particular, a reply with
/// x/y, a URL, arbitrary text to type or a batch of actions fails before any input.
struct ModelMove: Decodable {
    let action: String
    let element: Int?
    let accountID: Int?
    let reason: String

    init(_ text: String, allowed: [String]) throws {
        let data = Data(text.utf8)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let action = json["action"] as? String, allowed.contains(action),
              let reason = json["reason"] as? String, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ModelError("模型返回了这一步不能执行的动作。")
        }
        let needsElement = ["tap", "title", "body", "account", "ready", "submit"].contains(action)
        guard Set(json.keys).isSubset(of: ["action", "reason", "element", "accountID"]) else {
            throw ModelError("动作中有未授权的参数。")
        }
        self.action = action
        self.reason = reason
        self.element = needsElement ? json["element"] as? Int : nil
        self.accountID = action == "account" ? json["accountID"] as? Int : nil
        guard self.reason.count <= 240, !needsElement || (element ?? 0) > 0 else {
            throw ModelError("模型没有给出有效的元素编号或简短理由。")
        }
    }
}
