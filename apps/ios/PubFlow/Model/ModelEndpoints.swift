import Foundation
import PiSwiftAI

struct ModelEndpoint: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var address: String
    var model: String
    var format: Format

    enum Format: String, Codable, CaseIterable, Identifiable {
        /// POST {address}/responses, streamed (OpenAI's Responses API).
        case responses
        /// POST {address}/chat/completions (what most OpenAI-compatible servers take).
        case chat

        var id: String { rawValue }
        var title: String { self == .responses ? "Responses" : "Chat Completions" }
    }

    /// The address with nothing after the base: no trailing slash, no /responses or /chat/completions pasted with it.
    static func base(_ address: String) -> String {
        var s = address.trimmingCharacters(in: .whitespacesAndNewlines)
        for tail in ["/chat/completions", "/responses"] where s.lowercased().hasSuffix(tail) { s.removeLast(tail.count) }
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// The URL of `path` ("responses", "chat/completions") at this endpoint; nil for an address that is not http(s).
    func url(_ path: String) -> URL? {
        guard let base = URL(string: Self.base(address)), ["https", "http"].contains(base.scheme?.lowercased() ?? ""),
              let host = base.host, !host.isEmpty, base.query == nil, base.user == nil, base.fragment == nil else { return nil }
        return base.appendingPathComponent(path)
    }

    /// As the list shows it under the name: the address without its scheme, and the model.
    var caption: String {
        let shown = Self.base(address).replacingOccurrences(of: "https://", with: "").replacingOccurrences(of: "http://", with: "")
        return shown + " · " + model
    }
}

/// What 添加端点 starts from: picking one fills the address, format and model, and the person adds the token.
struct EndpointTemplate: Identifiable {
    let id: String
    let name: String
    let address: String
    let format: ModelEndpoint.Format
    let model: String
    /// The line under its name in the list.
    let caption: String

    static let all = [
        EndpointTemplate(id: "openai", name: "OpenAI", address: "https://api.openai.com/v1", format: .responses, model: "",
                         caption: "填 API 密钥和模型"),
        EndpointTemplate(id: "openai-compatible", name: "OpenAI 兼容", address: "", format: .chat, model: "",
                         caption: "填地址、令牌和模型"),
    ]
}

/// The endpoints set up on this device, and their tokens.
@MainActor
final class ModelEndpoints: ObservableObject {
    static let shared = ModelEndpoints()
    static let key = "oneflow.model.endpoints"

    @Published private(set) var all: [ModelEndpoint]

    private init() {
        all = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([ModelEndpoint].self, from: $0) } ?? []
    }

    func endpoint(_ id: String) -> ModelEndpoint? { all.first { $0.id.uuidString == id } }

    /// Saves `endpoint` (new or changed); `token` replaces the kept one when given. False when the token could not be kept.
    @discardableResult
    func save(_ endpoint: ModelEndpoint, token: String?) -> Bool {
        let oldToken = self.token(endpoint)
        if let token, !PublisherKeychain.set(token, for: Self.account(endpoint.id)) { return false }
        if ModelSource.selected == endpoint.id.uuidString,
           self.endpoint(ModelSource.selected) != endpoint || (token != nil && oldToken != nil && token != oldToken) {
            SubscriptionModels.shared.withdraw()
        }
        if let i = all.firstIndex(where: { $0.id == endpoint.id }) { all[i] = endpoint } else { all.append(endpoint) }
        write()
        return true
    }

    func delete(_ endpoint: ModelEndpoint) {
        all.removeAll { $0.id == endpoint.id }
        PublisherKeychain.remove(Self.account(endpoint.id))
        // The one in use is gone: back to the ChatGPT sign-in, said in the picker.
        if ModelSource.selected == endpoint.id.uuidString { ModelSource.selected = ModelSource.chatgpt }
        write()
    }

    func token(_ endpoint: ModelEndpoint) -> String? { PublisherKeychain.token(Self.account(endpoint.id)) }

    /// The kept token as the page shows it: its last four characters only.
    func masked(_ endpoint: ModelEndpoint) -> String? {
        guard let t = token(endpoint), !t.isEmpty else { return nil }
        return "••••" + String(t.suffix(4))
    }

    private static func account(_ id: UUID) -> String { "model-endpoint." + id.uuidString }

    private func write() {
        UserDefaults.standard.set(try? JSONEncoder().encode(all), forKey: Self.key)
    }
}

/// 设置 → 模型 → 模型来源: the ChatGPT sign-in (as before, the default) or one of the endpoints, by its id.
enum ModelSource {
    static let key = "oneflow.model.source"
    static let chatgpt = "chatgpt"

    @MainActor static var selected: String {
        get { UserDefaults.standard.string(forKey: key) ?? chatgpt }
        set {
            if selected != newValue { SubscriptionModels.shared.withdraw() }
            UserDefaults.standard.set(newValue, forKey: key)
        }
    }

    /// The endpoint in use; nil on the ChatGPT sign-in (also when the one picked was deleted, or the value is from an
    /// older build, such as its fixed 「网关」).
    @MainActor static var endpoint: ModelEndpoint? { ModelEndpoints.shared.endpoint(selected) }
    @MainActor static var usesEndpoint: Bool { endpoint != nil }
}

/// Requests to an endpoint, for 文案、话题 and 测试连接 (the 发布机's agent goes through pi: AgentModels).
enum EndpointClient {
    /// What a reply says, and the model it names (as the endpoint gave it).
    struct Reply {
        let text: String
        let model: String?
    }

    /// One structured reply: `instructions` and `content` (input_text / input_image parts, as for the Responses API) in,
    /// JSON in `schema` out.
    static func respond(_ endpoint: ModelEndpoint, token: String, instructions: String, content: [[String: String]],
                        format name: String, schema: [String: Any], effort: String) async throws -> Reply {
        try await send(endpoint, token: token, instructions: instructions, content: content, format: name,
                       schema: schema, effort: effort, testOnly: false)
    }

    private static func send(_ endpoint: ModelEndpoint, token: String, instructions: String, content: [[String: String]],
                             format name: String, schema: [String: Any], effort: String, testOnly: Bool) async throws -> Reply {
        let path = endpoint.format == .responses ? "responses" : "chat/completions"
        guard let url = endpoint.url(path) else { throw ModelError("端点「\(endpoint.name)」的地址不是 http(s) 地址，请在「设置 → 模型」修改。") }
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let body: [String: Any]
        switch endpoint.format {
        case .responses:
            request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            body = ["model": endpoint.model, "instructions": instructions, "input": [["role": "user", "content": content]],
                    "reasoning": ["effort": effort],
                    "text": ["format": ["type": "json_schema", "name": name, "strict": true, "schema": schema]],
                    "stream": true, "store": false]
        case .chat:
            let parts: [[String: Any]] = content.map { part in
                part["type"] == "input_image" ? ["type": "image_url", "image_url": ["url": part["image_url"] ?? ""]]
                    : ["type": "text", "text": part["text"] ?? ""]
            }
            body = ["model": endpoint.model,
                    "messages": [["role": "system", "content": instructions], ["role": "user", "content": parts]],
                    "response_format": ["type": "json_schema", "json_schema": ["name": name, "strict": true, "schema": schema]],
                    "stream": false]
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let data = try await exchange(request, endpoint, testOnly: testOnly)
        return endpoint.format == .responses ? try responsesReply(data) : try chatReply(data)
    }

    /// 测试连接: one small request to the model; says it answered, how long it took, and the model the answer named.
    static func test(_ endpoint: ModelEndpoint, token: String, testOnly: Bool) async -> (message: String, failed: Bool) {
        let start = Date()
        do {
            let reply = try await send(endpoint, token: token, instructions: "这是连接测试。只输出 JSON。",
                                          content: [["type": "input_text", "text": "回复 {\"ok\": true}"]], format: "connection_test",
                                          schema: ["type": "object", "additionalProperties": false, "required": ["ok"],
                                                   "properties": ["ok": ["type": "boolean"]]], effort: "low", testOnly: testOnly)
            let seconds = String(format: "%.1f", Date().timeIntervalSince(start)) + " 秒"
            return ("连接正常 · " + seconds + (reply.model.map { " · 回复模型 " + $0 } ?? ""), false)
        } catch {
            return ("连接失败：" + error.localizedDescription, true)
        }
    }

    /// The exchange, its failures in the person's words with what the endpoint itself said.
    /// Sent once more as `ModelRequestRetry` does (a connection broken mid-request, a relay's 502/520…).
    @MainActor private static func exchange(_ request: URLRequest, _ endpoint: ModelEndpoint, testOnly: Bool) async throws -> Data {
        var retried = false
        while true {
            let data: Data, response: URLResponse
            if !testOnly { try ModelConsent.endpoint(endpoint).check() }
            do { (data, response) = try await ModelHTTP.session.data(for: request) } catch let error as URLError {
                if !testOnly, error.code == .networkConnectionLost, !retried { retried = true; ModelRequestRetry.note(); continue }
                throw ModelError(unreachable(error, endpoint, retried: retried))
            }
            guard let http = response as? HTTPURLResponse else { throw ModelError("端点「\(endpoint.name)」没有返回 HTTP 响应。") }
            if !testOnly, ModelRequestRetry.relayed.contains(http.statusCode), !retried { retried = true; ModelRequestRetry.note(); continue }
            guard (200..<300).contains(http.statusCode) else { throw ModelError(refusal(http.statusCode, body: data, endpoint, retried: retried)) }
            return data
        }
    }

    static func unreachable(_ error: URLError, _ endpoint: ModelEndpoint, retried: Bool = false) -> String {
        switch error.code {
        case .timedOut: "连接端点「\(endpoint.name)」超时。"
        case .networkConnectionLost: "和端点「\(endpoint.name)」的连接在请求中途断开\(retried ? "，重试一次仍未成功" : "")。"
        case .notConnectedToInternet, .dataNotAllowed: "这台设备没有联网，连不上端点「\(endpoint.name)」。"
        default: "连不上端点「\(endpoint.name)」，请检查地址和网络。"
        }
    }

    /// The endpoint's refusal, with its own words when it gave some.
    static func refusal(_ status: Int, body: Data, _ endpoint: ModelEndpoint, retried: Bool = false) -> String {
        let said = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let message = (said?["error"] as? [String: Any])?["message"] as? String ?? said?["error"] as? String
            ?? said?["message"] as? String
        let detail = message.map { "：" + String($0.prefix(160)) } ?? "（HTTP \(status)）。"
        if ModelRequestRetry.relayed.contains(status) {
            return "端点「\(endpoint.name)」那边没有回话（HTTP \(status)）：请求已经送到中转，中转没有等到端点或模型的回复"
                + (retried ? "，重试一次仍未成功" : "") + "；这台设备的网络是通的。"
        }
        switch status {
        case 401, 403: return "端点「\(endpoint.name)」没有接受这个令牌" + detail
        case 404: return "端点「\(endpoint.name)」的地址不对，或没有这个接口" + detail
        case 429: return "端点「\(endpoint.name)」的请求过于频繁或额度已用完" + detail
        default: return "端点「\(endpoint.name)」没有完成这次请求" + detail
        }
    }

    private static func responsesReply(_ data: Data) throws -> Reply {
        var answer = "", completed = false, model: String?
        for line in String(decoding: data, as: UTF8.self).components(separatedBy: .newlines) where line.hasPrefix("data:") {
            guard let event = (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8))) as? [String: Any] else { continue }
            let response = event["response"] as? [String: Any]
            if let named = response?["model"] as? String, !named.isEmpty { model = named }
            switch event["type"] as? String {
            case "response.output_text.delta": answer += event["delta"] as? String ?? ""
            case "error", "response.failed", "response.incomplete":
                throw ModelError((response?["error"] as? [String: Any])?["message"] as? String ?? event["message"] as? String ?? "端点未完成这次回复。")
            case "response.completed": completed = true
            default: break
            }
        }
        guard completed else { throw ModelError("连接在端点完成回复前中断。") }
        return Reply(text: answer, model: model)
    }

    private static func chatReply(_ data: Data) throws -> Reply {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let choice = (json["choices"] as? [[String: Any]])?.first,
              let text = (choice["message"] as? [String: Any])?["content"] as? String else {
            throw ModelError("端点已回复，但不是 Chat Completions 的格式。可在「设置 → 模型」把接口格式改为 Responses。")
        }
        return Reply(text: text, model: json["model"] as? String)
    }
}

/// pi's requests to an endpoint in the Responses format: the request pi built for OpenAI itself (the ChatGPT plan's shape,
/// which it builds for a key that is not an API key, so it is the same request the ChatGPT sign-in sends), sent to the
/// endpoint's address with its token. A refusal comes back in the person's words, which pi shows as the error.
struct EndpointHTTPClient: ProviderHTTPClient {
    let endpoint: ModelEndpoint
    let token: String

    /// What pi is given as the key; this client puts the endpoint's token in its place.
    static let piKey = "oneflow-endpoint"

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        try await send(request, timeoutPolicy: .request)
    }

    func send(_ request: URLRequest, timeoutPolicy: ProviderHTTPTimeoutPolicy) async throws -> ProviderHTTPResponse {
        guard let url = request.url, url.host == "api.openai.com", url.path == "/v1/responses", url.query == nil,
              let target = endpoint.url("responses") else {
            throw ModelError("这个模型请求不能发到端点「\(endpoint.name)」。")
        }
        var routed = request
        routed.url = target
        routed.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let response: ProviderHTTPResponse, retried: Bool
        let transport = ModelTransport(service: .endpoint(endpoint))
        do { (response, retried) = try await ModelRequestRetry.send(transport, routed, timeoutPolicy) } catch let broken as ModelRequestRetry.Broken {
            throw ModelError(EndpointClient.unreachable(broken.error, endpoint, retried: broken.retried))
        }
        if (200..<300).contains(response.statusCode) { return response }
        var body = Data()
        for try await chunk in response.body {
            body.append(chunk)
            if body.count > 4096 { break }
        }
        return ProviderHTTPResponse(statusCode: response.statusCode, headers: response.headers,
                                    body: Data(EndpointClient.refusal(response.statusCode, body: body, endpoint, retried: retried).utf8))
    }
}

enum ModelRequestRetry {
    struct Broken: Error { let error: URLError; let retried: Bool }

    /// Statuses that come from what stands in front of the endpoint (a gateway, a tunnel's edge), saying it got no answer
    /// from the far side, not from the endpoint or the model themselves.
    static let relayed: Set<Int> = [502, 504, 520, 521, 522, 523, 524]

    private static let lock = NSLock()
    private static var count = 0

    static func note() { lock.withLock { count += 1 } }

    static func send(_ plain: ModelTransport, _ request: URLRequest,
                     _ policy: ProviderHTTPTimeoutPolicy) async throws -> (response: ProviderHTTPResponse, retried: Bool) {
        func again() async throws -> ProviderHTTPResponse {
            note()
            do { return try await plain.send(request, timeoutPolicy: policy) } catch let again as URLError {
                throw Broken(error: again, retried: true)
            }
        }
        let first: ProviderHTTPResponse
        do { first = try await plain.send(request, timeoutPolicy: policy) } catch let error as URLError {
            guard error.code == .networkConnectionLost else { throw Broken(error: error, retried: false) }
            return (try await again(), true)
        }
        guard relayed.contains(first.statusCode) else { return (first, false) }
        var drained = 0
        for try await chunk in first.body {
            drained += chunk.count
            if drained > 4096 { break }
        }
        return (try await again(), true)
    }

    /// Retries since the last call, and back to 0.
    static func taken() -> Int { lock.withLock { defer { count = 0 }; return count } }
}

enum ModelSettingsFromMac {
    struct Given: Decodable {
        let name: String
        let address: String
        let model: String
        let format: ModelEndpoint.Format?
        let token: String
        let use: Bool?
    }

    private static func argument(_ name: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-" + name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    @MainActor
    static func keep() {
        #if DEBUG || PUBFLOW_TESTING
        // Path checks: `-pfClearEndpoints YES` starts with none; `-pfModelEndpoint <json>` takes one in as the file does
        // (a demo run keeps tokens for its launch only, PublisherKeychain.inMemory, so a relaunched path brings its own).
        if argument("pfClearEndpoints") != nil {
            for e in ModelEndpoints.shared.all { ModelEndpoints.shared.delete(e) }
        }
        if let json = argument("pfModelEndpoint") { take(Data(json.utf8)) }
        #endif
        pickUp()
    }

    /// Where `model-endpoint.json` is put: the app's Documents; on a Mac, ~/Library/Application Support/OneFlow (its
    /// Documents is the person's own folder, which ssh cannot write and an app asks before reading).
    static var dropped: URL {
        #if targetEnvironment(macCatalyst)
        URL.applicationSupportDirectory.appending(path: "OneFlow/model-endpoint.json")
        #else
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("model-endpoint.json")
        #endif
    }

    /// `model-endpoint.json` taken in and removed. Also on coming to the front, so one put there while the app runs (a
    /// phone in someone's hand, a Mac in use, which nothing should relaunch) is in by the time they open OneFlow.
    @MainActor
    static func pickUp() {
        let file = dropped
        guard let data = try? Data(contentsOf: file) else { return }
        try? FileManager.default.removeItem(at: file)
        take(data)
    }

    @MainActor
    private static func take(_ data: Data) {
        guard let g = try? JSONDecoder().decode(Given.self, from: data), !g.token.isEmpty else { return }
        let book = ModelEndpoints.shared
        var endpoint = ModelEndpoint(name: g.name, address: ModelEndpoint.base(g.address), model: g.model, format: g.format ?? .responses)
        if let same = book.all.first(where: { $0.name == g.name }) { endpoint.id = same.id }
        guard book.save(endpoint, token: g.token) else { return }
        if g.use == true { ModelSource.selected = endpoint.id.uuidString }
    }
}
