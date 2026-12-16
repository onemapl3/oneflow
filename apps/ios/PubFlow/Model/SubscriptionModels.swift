import Foundation

@MainActor enum ModelHTTP {
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }
    private(set) static var session = makeSession()

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        #if PUBFLOW_TESTING
        // `-pfModelProxy`: through a Mac's proxy when this test device cannot reach OpenAI itself (ModelProxy).
        configuration.protocolClasses = [ModelProxy.self] + (configuration.protocolClasses ?? [])
        #endif
        return URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }

    static func cancel() {
        session.invalidateAndCancel()
        session = makeSession()
    }

    static func data(_ request: URLRequest) async throws -> Data {
        try await exchange(request).data
    }

    static func exchange(_ request: URLRequest) async throws -> (data: Data, response: HTTPURLResponse) {
        try ModelConsent.checkOpenAI(request)
        // On the server line (ModelRoute) a failure of the server itself says so, never as OpenAI's or the sign-in's.
        let viaServer = ModelRoute.viaServer(request)
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) } catch let error as URLError {
            if viaServer { throw ModelError(ModelRoute.unreachable(error)) }
            switch error.code {
            case .timedOut: throw ModelError("连接 OpenAI 超时，请检查网络后再试。")
            case .networkConnectionLost: throw ModelError("和 OpenAI 的连接在请求中途断开，请稍后再试。")
            case .notConnectedToInternet, .dataNotAllowed: throw ModelError("这台设备没有联网。")
            case .cannotFindHost, .cannotConnectToHost, .secureConnectionFailed: throw ModelError("连不上 OpenAI，请检查网络或代理。")
            default: throw ModelError("连不上 OpenAI，请稍后再试。")
            }
        }
        guard let http = response as? HTTPURLResponse else { throw ModelError("OpenAI 没有返回 HTTP 响应。") }
        guard (200..<300).contains(http.statusCode) else {
            #if PUBFLOW_TESTING
            if request.url?.host == "api.openai.com" || viaServer, request.url?.lastPathComponent == "responses" {
                let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                let detail = String(decoding: data.prefix(2048), as: UTF8.self)
                try? ("HTTP \(http.statusCode)\n" + detail).write(to: folder.appendingPathComponent("model-test-response.txt"), atomically: true, encoding: .utf8)
            }
            #endif
            if viaServer, http.value(forHTTPHeaderField: ModelRoute.fromOpenAI) == nil {
                throw ModelError(ModelRoute.refusal(http.statusCode, body: data))
            }
            if ModelRoute.forSignIn(request) { throw ModelError("ChatGPT 登录没有完成，请重新登录。") }
            switch http.statusCode {
            case 401: throw ModelError("登录已失效，请重新登录 ChatGPT。")
            case 400, 404: throw ModelError("OpenAI 没有接受这次请求，所选模型可能暂不可用，可以换一个模型再试。")
            case 403: throw ModelError("这个账号或当前网络不能使用所选模型。")
            case 429: throw ModelError("ChatGPT 订阅的用量暂时用完了，稍后再试。")
            case 500...: throw ModelError("OpenAI 暂时出了问题，稍后再试。")
            default: throw ModelError("OpenAI 没有完成这次请求，稍后再试。")
            }
        }
        return (data, http)
    }
}

struct SubscriptionModel: Decodable, Identifiable {
    var id: String { slug }
    var title: String { display_name ?? slug }
    let slug: String
    let display_name: String?
    let visibility: String
    let input_modalities: [String]?
}

@MainActor
final class SubscriptionModels: ObservableObject {
    static let shared = SubscriptionModels()
    static let preferred = "gpt-6-luna"
    @Published private(set) var record: ChatGPTLoginRecord?
    @Published private(set) var choices: [SubscriptionModel] = []
    @Published private(set) var selected = ""
    @Published private(set) var busy = false
    @Published private(set) var message: String?
    /// `message` says something went wrong.
    @Published private(set) var failed = false
    @Published private(set) var consent = UserDefaults.standard.data(forKey: ModelConsent.key)
        .flatMap { try? JSONDecoder().decode(ModelConsent.self, from: $0) }
    private let login = ChatGPTLogin()
    var signedIn: Bool { record?.credentials != nil }
    /// A model is there to use: the endpoint picked as 模型来源 (with its token kept here), else this device's ChatGPT
    /// sign-in.
    var configured: Bool {
        if let e = ModelSource.endpoint { return ModelEndpoints.shared.token(e) != nil }
        return signedIn
    }
    var available: Bool { configured && ModelConsent.current.allowed }

    func allow(_ service: ModelConsent) {
        guard service != .unavailable, service == ModelConsent.current else { return }
        UserDefaults.standard.set(try? JSONEncoder().encode(service), forKey: ModelConsent.key)
        consent = service
        clearMessage()
    }

    func withdraw() {
        guard consent != nil else { return }
        UserDefaults.standard.removeObject(forKey: ModelConsent.key)
        consent = nil
        ModelHTTP.cancel()
        clearMessage()
    }
    private static let selectionKey = "oneflow.model.selected"

    private init() {
        do { record = try ModelKeychain.read() } catch { message = error.localizedDescription }
    }

    func select(_ slug: String) {
        guard choices.contains(where: { $0.slug == slug }) else { return }
        selected = slug
        UserDefaults.standard.set(slug, forKey: Self.selectionKey)
        message = nil
    }

    func signIn() async {
        await perform(failing: "登录失败：") {
            try ModelConsent.current.check()
            let next = try await login.signIn(previous: record?.account)
            #if PUBFLOW_TESTING
            // Test packages: the sign-in also goes to Documents/model-login.json, so a sign-in made in the simulator (the
            // Mac's browser, the Mac's ChatGPT) can be carried to a test iPad (DeviceConsole "login"). Moved, not
            // copied: whoever uses it next refreshes it, and the copy left behind stops working.
            try? JSONEncoder().encode(next).write(to: RunRecord.documents.appendingPathComponent("model-login.json"))
            #endif
            try store(next)
            try await list()
        }
    }

    func load() async {
        guard !ModelSource.usesEndpoint, signedIn, choices.isEmpty, ModelConsent.current.allowed else { return }
        await perform(failing: "连接失败：") { try await list() }
    }

    private func list() async throws {
        struct Catalog: Decodable { let models: [SubscriptionModel] }
        let request = try await authorizedRequest("models")
        let data = try await ModelHTTP.data(request)
        choices = try JSONDecoder().decode(Catalog.self, from: data).models.filter {
            $0.visibility == "list" && ($0.input_modalities?.contains("image") ?? true)
        }
        guard let first = choices.first else { selected = ""; throw ModelError("此订阅当前没有可选的看图模型。") }
        let saved = UserDefaults.standard.string(forKey: Self.selectionKey) ?? ""
        selected = [saved, Self.preferred].first(where: { id in choices.contains { $0.id == id } }) ?? first.id
    }

    func test() async {
        let start = Date()
        let route = ModelRoute.current
        if let endpoint = ModelSource.endpoint {
            await test(endpoint, token: nil)
            return
        }
        await perform {
            do {
                if choices.isEmpty { try await list() }
                var request = try await authorizedRequest("responses")
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                guard let url = Bundle.main.url(forResource: "XHSPreviewPrompt", withExtension: "txt") else {
                    throw ModelError("安装包缺少连接测试说明。")
                }
                let prompt = try String(contentsOf: url, encoding: .utf8)
                request.httpBody = try JSONSerialization.data(withJSONObject: [
                    "model": selected, "instructions": prompt, "input": [["role": "user", "content": [["type": "input_text", "text": "连接测试。本轮没有屏幕截图，也没有元素。"]]]],
                    "store": false, "stream": true
                ])
                let data = try await ModelHTTP.data(request)
                try Self.checkResponse(data)
                message = "连接正常 · " + route.title + " · " + String(format: "%.1f", Date().timeIntervalSince(start)) + " 秒"
            } catch { message = "连接失败：" + error.localizedDescription; failed = true }
        }
    }

    /// 测试连接 for `endpoint`, with `token` when given (the page's unsaved one), else the kept one.
    func test(_ endpoint: ModelEndpoint, token: String?, testOnly: Bool = false) async {
        await perform {
            if !testOnly { try ModelConsent.endpoint(endpoint).check() }
            guard let token = token ?? ModelEndpoints.shared.token(endpoint) else { throw ModelError("还没有填令牌。") }
            let result = await EndpointClient.test(endpoint, token: token, testOnly: testOnly)
            message = result.message
            failed = result.failed
        }
    }

    /// Clears what the last test said (the page it was said on was left).
    func clearMessage() {
        guard !busy else { return }
        message = nil
        failed = false
    }

    func decide(_ round: ModelRound) async throws -> String {
        let model = try await generationModel()
        let content = [["type": "input_text", "text": round.observation],
                       ["type": "input_image", "image_url": "data:image/jpeg;base64," + round.jpeg.base64EncodedString()]]
        return try await response(model: model, instructions: round.instructions, content: content,
                                  format: "publish_move", schema: round.replySchema)
    }

    static let signInFirst = "生成文案要用这台设备登录的 ChatGPT，请先在「设置 → 模型」登录。"

    /// The name the settings show for `slug`.
    func title(of slug: String) -> String { choices.first { $0.slug == slug }?.title ?? slug }

    /// Text to put in a post (文案、话题), as JSON in `schema`, from the model picked in 设置 → 模型.
    func write(instructions: String, input: String, schema: [String: Any]) async throws -> (text: String, model: String) {
        let model = try await generationModel()
        let text = try await response(model: model, instructions: instructions,
                                      content: [["type": "input_text", "text": input]], format: "caption", schema: schema)
        return (text, ModelSource.endpoint.map { $0.name + " · " + $0.model } ?? model)
    }

    func generationModel() async throws -> String {
        try ModelConsent.current.check()
        if let endpoint = ModelSource.endpoint {
            guard ModelEndpoints.shared.token(endpoint) != nil else { throw ModelError(Self.noToken(endpoint)) }
            return endpoint.model
        }
        guard signedIn else { throw ModelError(Self.signInFirst) }
        if choices.isEmpty { try await list() }
        return selected
    }

    static func noToken(_ endpoint: ModelEndpoint) -> String {
        "端点「\(endpoint.name)」还没有令牌，请在「设置 → 模型」填写，或把模型来源改回 ChatGPT 账号。"
    }

    func response(model: String, instructions: String, content: [[String: String]],
                  format: String, schema: [String: Any]) async throws -> String {
        let effort = format == "publish_move" ? "medium" : "low"
        if let endpoint = ModelSource.endpoint {
            guard let token = ModelEndpoints.shared.token(endpoint) else { throw ModelError(Self.noToken(endpoint)) }
            return try await EndpointClient.respond(endpoint, token: token, instructions: instructions, content: content,
                                                    format: format, schema: schema, effort: effort).text
        }
        var request = try await authorizedRequest("responses")
        request.timeoutInterval = 60
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model, "instructions": instructions, "input": [["role": "user", "content": content]],
            "reasoning": ["effort": effort],
            "text": ["format": ["type": "json_schema", "name": format, "strict": true, "schema": schema]],
            "stream": true, "store": false
        ])
        return try Self.responseText(try await ModelHTTP.data(request))
    }

    private static func responseText(_ data: Data) throws -> String {
        var answer = "", completed = false
        for line in String(decoding: data, as: UTF8.self).components(separatedBy: .newlines) where line.hasPrefix("data:") {
            let payload = Data(line.dropFirst(5).utf8)
            guard let event = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else { continue }
            switch event["type"] as? String {
            case "response.output_text.delta": answer += event["delta"] as? String ?? ""
            case "error", "response.failed", "response.incomplete":
                let response = event["response"] as? [String: Any]
                throw ModelError((response?["error"] as? [String: Any])?["message"] as? String ?? event["message"] as? String ?? "OpenAI 未完成本轮请求。")
            case "response.completed": completed = true
            default: break
            }
        }
        guard completed else { throw ModelError("连接在 OpenAI 完成回复前中断。") }
        return answer
    }

    private static func checkResponse(_ data: Data) throws {
        let answer = try responseText(data)
        guard let json = (try? JSONSerialization.jsonObject(with: Data(answer.utf8))) as? [String: Any],
              json["action"] as? String == "inspect" else { throw ModelError("模型已回复，但未按约定返回检查结果。") }
    }

    /// The plan's access token, refreshed when it is about to run out: for the publishing agent's loop (AgentModels),
    /// which sends it to the OpenAI API itself.
    func accessToken() async throws -> String {
        try ModelConsent.current.check()
        guard var account = record, var credential = account.credentials else { throw ModelError("请先登录 ChatGPT。") }
        if credential.expires.timeIntervalSinceNow <= 60 {
            credential = try await ChatGPTLogin.refresh(credential)
            account.credentials = credential
            try store(account)
        }
        return credential.access
    }

    private func authorizedRequest(_ endpoint: String) async throws -> URLRequest {
        let token = try await accessToken()
        var request = try ModelRoute.request(.api(endpoint), token: token)
        request.timeoutInterval = 60
        return request
    }

    func signOut() async {
        await perform(failing: "退出失败：") {
            guard var saved = record, let credentials = saved.credentials else { return }
            var revoked = false
            for attempt in 0..<2 where ModelConsent.current.allowed {
                if attempt > 0 { try await Task.sleep(for: .seconds(1)) }
                do { try await ChatGPTLogin.revoke(credentials); revoked = true; break } catch { continue }
            }
            saved.credentials = nil
            try store(saved)
            withdraw()
            choices = []
            selected = ""
            UserDefaults.standard.removeObject(forKey: Self.selectionKey)
            if !revoked { message = "本机已退出。OpenAI 未确认撤销授权，可在 ChatGPT 设置中断开 OneFlow。" }
        }
    }

    #if DEBUG || PUBFLOW_TESTING
    /// Test packages: a sign-in made on another device (the simulator's model-login.json), kept here as if signed in on
    /// this one. Answers the account and how many models it lists; never the tokens.
    func adopt(_ data: Data) async -> String {
        do {
            let next = try JSONDecoder().decode(ChatGPTLoginRecord.self, from: data)
            // The unsigned simulator build has no keychain (-34018): the sign-in is then kept for this launch only.
            do { try store(next) } catch {
                #if targetEnvironment(simulator)
                record = next
                #else
                throw error
                #endif
            }
            choices = []
            try await list()
            return "signed in as \(next.account.email); \(choices.count) models, using \(selected)"
        } catch {
            return "ERROR\nlogin: \(error.localizedDescription)"
        }
    }
    #endif

    private func store(_ new: ChatGPTLoginRecord) throws {
        try ModelKeychain.save(new)
        record = new
    }

    /// One thing at a time; a failure is said as `failing` and the reason (「连接失败：…」), the same way everywhere on the page.
    private func perform(failing: String = "", _ operation: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        message = nil
        failed = false
        defer { busy = false }
        do { try await operation() } catch { message = failing + error.localizedDescription; failed = true }
    }
}
