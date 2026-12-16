import Foundation
import PiSwiftAI

enum ModelRoute: String, CaseIterable, Identifiable {
    case server, direct

    var id: String { rawValue }
    var title: String { self == .server ? "经 OneFlow 服务器" : "直连 OpenAI" }

    static let key = "oneflow.model.route"

    /// The line in use: the one set in 设置 → 模型, else this device's own.
    static var current: ModelRoute { UserDefaults.standard.string(forKey: key).flatMap(Self.init) ?? standard }

    /// The line a device takes until one is set: an iPad (or iPhone) 当发布机 the server, anything else direct. The Mac
    /// has no loopback VPN and reaches OpenAI through its own network.
    static var standard: ModelRoute {
        #if targetEnvironment(macCatalyst)
        return .direct
        #else
        return UserDefaults.standard.bool(forKey: PublisherMode.enabledKey) ? .server : .direct
        #endif
    }

    /// The server a request goes through: where it is, the token this device has there, and what it is called.
    struct Server {
        let base: URL
        let token: String
        let host: String
        let name: String

        init?(_ relay: URL, token: String, name: String? = nil, official: Bool = false) {
            guard !token.isEmpty, let host = relay.host, !host.isEmpty, relay.user == nil, relay.query == nil, relay.fragment == nil else { return nil }
            #if DEBUG && targetEnvironment(simulator)
            // A test server on this Mac, as RelayIdentity and DemoSeed.testRelay allow.
            let local = relay.scheme == "http" && ["127.0.0.1", "localhost"].contains(host)
            #else
            let local = false
            #endif
            guard relay.scheme == "https" || local else { return nil }
            base = relay.appendingPathComponent("model/openai")
            self.token = token
            self.host = host
            if official {
                self.name = "OneFlow 服务器"
            } else if let name, !name.isEmpty {
                self.name = "自建服务器「\(name)」"
            } else {
                self.name = "自建服务器"
            }
        }
    }

    /// The server this device has a token for: as a 发布机, its own identity on the 自建服务器; as a phone, its pairing
    /// with a 发布机 there (one paired on this Wi-Fi network: that iPad's place on the server; the 发布机 on this network
    /// itself has no model line), else the token built into the app while it is still used. Nil when there is none.
    @MainActor
    static func server() -> Server? {
        if let id = try? RelayIdentity.load(), let server = Server(id.relay, token: id.token) { return server }
        #if targetEnvironment(macCatalyst)
        // The Mac 发布机: its publisher token on the server (MacWorker), as the Node publisher had it.
        if let config = MacWorker.shared.config,
           let token = (try? String(contentsOf: config.tokenFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines),
           let server = Server(config.relay, token: token) { return server }
        #endif
        let book = PublisherBook.shared
        for p in [book.current].compactMap({ $0 }) + book.saved.publishers where !p.cloudOnly {
            guard let place = book.serverPairing(for: p), !place.onLAN, !place.cloudOnly,
                  let token = PublisherKeychain.token(place.id), let server = Server(place.relay, token: token, name: p.name) else { continue }
            return server
        }
        if book.saved.legacyDone != true, let built = Relay.builtIn, built.pin == nil, built.cloud != true {
            return Server(built.url, token: built.token, official: true)
        }
        return nil
    }

    /// The five OpenAI addresses OneFlow calls, by their name on the server.
    enum Endpoint {
        /// `models`, `responses`: api.openai.com/v1.
        case api(String)
        /// `token`, `revoke`: ChatGPT sign-in.
        case oauth(String)
        /// OpenAI's signing keys, to check the account a sign-in names.
        case keys

        var direct: URL {
            switch self {
            case .api(let name): URL(string: "https://api.openai.com/v1/" + name)!
            case .oauth(let name): URL(string: "https://auth.openai.com/api/accounts/oauth/" + name)!
            case .keys: URL(string: "https://auth.openai.com/.well-known/jwks.json")!
            }
        }

        var onServer: String {
            switch self {
            case .api(let name): "v1/" + name
            case .oauth(let name): "oauth/" + name
            case .keys: "jwks.json"
            }
        }
    }

    /// The request for `endpoint` on the line in use, with the ChatGPT token `openAI` for api.openai.com.
    @MainActor
    static func request(_ endpoint: Endpoint, token openAI: String? = nil) throws -> URLRequest {
        switch current {
        case .direct:
            var request = URLRequest(url: endpoint.direct)
            if let openAI { request.setValue("Bearer " + openAI, forHTTPHeaderField: "Authorization") }
            return request
        case .server:
            guard let server = server() else { throw ModelError(noServer) }
            var request = URLRequest(url: server.base.appendingPathComponent(endpoint.onServer))
            request.setValue("Bearer " + server.token, forHTTPHeaderField: "Authorization")
            if let openAI { request.setValue("Bearer " + openAI, forHTTPHeaderField: upstream) }
            return request
        }
    }

    /// pi's HTTP client on the ChatGPT sign-in: on the server line the server's; nil on the direct line, where pi uses
    /// its own. (An endpoint in use takes its own: AgentModels.)
    @MainActor
    static func piClient() throws -> (any ProviderHTTPClient)? {
        guard current == .server else {
            #if targetEnvironment(macCatalyst)
            return nil
            #else
            return ModelTransport(service: .openAI(relay: nil))
            #endif
        }
        guard let server = server() else { throw ModelError(noServer) }
        return ServerHTTPClient(server: server)
    }

    // MARK: What a failure says

    /// Where the ChatGPT sign-in goes on the server line; the server passes it on to OpenAI as Authorization.
    static let upstream = "X-Upstream-Authorization"
    /// On every answer that really came from OpenAI; one without it is the server's own.
    static let fromOpenAI = "X-OneFlow-Proxy-Upstream"

    static let noServer = "这台设备还没有连上 OneFlow 服务器，无法经服务器连接模型。可在「设置 → 模型」把连接方式改为直连 OpenAI。"

    /// Whether `request` went to the server rather than to OpenAI itself.
    static func viaServer(_ request: URLRequest) -> Bool {
        !["api.openai.com", "auth.openai.com"].contains(request.url?.host ?? "")
    }

    /// Whether `request` was for ChatGPT sign-in (auth.openai.com), on either line.
    static func forSignIn(_ request: URLRequest) -> Bool {
        guard let url = request.url else { return false }
        if url.host == "auth.openai.com" { return true }
        return viaServer(request) && (url.path.contains("/model/openai/oauth/") || url.path.hasSuffix("/model/openai/jwks.json"))
    }

    static func unreachable(_ error: URLError, retried: Bool = false) -> String {
        switch error.code {
        case .timedOut: "连接 OneFlow 服务器超时，请稍后再试。"
        case .networkConnectionLost: "和 OneFlow 服务器的连接在请求中途断开\(retried ? "，重试一次仍未成功" : "")，请稍后再试。"
        case .notConnectedToInternet, .dataNotAllowed: "这台设备没有联网，连不上 OneFlow 服务器。"
        default: "连不上 OneFlow 服务器，请检查网络后再试。"
        }
    }

    /// The server's own answer `status` (no OpenAI mark), in the person's words. The server says what it is in a JSON
    /// `{"error": "…"}`; anything else (the tunnel in front of it, say) means the server itself is out of reach.
    static func refusal(_ status: Int, body: Data) -> String {
        guard let said = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any], said["error"] is String else {
            return "OneFlow 服务器暂时无法访问，请稍后再试。"
        }
        switch status {
        case 401, 403: return "OneFlow 服务器未接受这台设备的身份，请重新配对或重新导入发布机身份。"
        case 404: return "OneFlow 服务器尚未开通模型线路。可在「设置 → 模型」把连接方式改为直连 OpenAI。"
        case 503: return "OneFlow 服务器的模型线路已关闭。可在「设置 → 模型」把连接方式改为直连 OpenAI。"
        case 429: return "经 OneFlow 服务器的模型请求过于频繁，请稍后再试。"
        case 413: return "这次请求的内容超出了 OneFlow 服务器的上限。"
        case 502, 504: return "OneFlow 服务器暂时连不上 OpenAI，请稍后再试。"
        default: return "OneFlow 服务器没有完成这次请求，请稍后再试。"
        }
    }
}

/// pi's requests on the server line: the request pi built for OpenAI itself, unchanged (so pi treats it as the ChatGPT
/// plan's, as on the direct line), sent to the same address on the server with the server's token, the ChatGPT token
/// moved to X-Upstream-Authorization. A refusal by the server comes back in the person's words, which pi shows as the
/// error.
struct ServerHTTPClient: ProviderHTTPClient {
    let server: ModelRoute.Server

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        try await send(request, timeoutPolicy: .request)
    }

    func send(_ request: URLRequest, timeoutPolicy: ProviderHTTPTimeoutPolicy) async throws -> ProviderHTTPResponse {
        guard let url = request.url, url.host == "api.openai.com", url.path.hasPrefix("/v1/"), url.query == nil else {
            throw ModelError("这个模型请求不能经 OneFlow 服务器发送。")
        }
        var routed = request
        routed.url = server.base.appendingPathComponent(String(url.path.dropFirst()))
        routed.setValue(request.value(forHTTPHeaderField: "Authorization"), forHTTPHeaderField: ModelRoute.upstream)
        routed.setValue("Bearer " + server.token, forHTTPHeaderField: "Authorization")
        let response: ProviderHTTPResponse
        let transport = ModelTransport(service: .openAI(relay: server.base))
        do { response = try await ModelRequestRetry.send(transport, routed, timeoutPolicy).response } catch let broken as ModelRequestRetry.Broken {
            throw ModelError(ModelRoute.unreachable(broken.error, retried: broken.retried))
        }
        let fromOpenAI = response.headers.keys.contains { $0.caseInsensitiveCompare(ModelRoute.fromOpenAI) == .orderedSame }
        if (200..<300).contains(response.statusCode) || fromOpenAI { return response }
        var body = Data()
        for try await chunk in response.body {
            body.append(chunk)
            if body.count > 4096 { break }
        }
        return ProviderHTTPResponse(statusCode: response.statusCode, headers: response.headers,
                                    body: Data(ModelRoute.refusal(response.statusCode, body: body).utf8))
    }
}
