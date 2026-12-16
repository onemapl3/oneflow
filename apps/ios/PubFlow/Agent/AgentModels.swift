import Foundation
import PiSwiftAgent
import PiSwiftAI

/// The publishing agent's model: the one picked in 设置 → 模型, on the ChatGPT plan this device signed in to
/// (SubscriptionModels). pi runs it on the OpenAI Responses API with the plan's token, as Poki does for its ChatGPT
/// sign-in (Poki/Chat/ModelKeys.swift piModel).
enum AgentModels {
    /// pi's model for `slug`. pi's catalog (pi-mono, October 2026) lacks some of the plan's models; one it lacks takes the
    /// shape of gpt-6.1-sol (same API and inputs) with its own id, as Poki does for gpt-6.1-terra.
    static func piModel(_ slug: String) -> Model? {
        if let model = getModel(provider: "openai", modelId: slug) { return model }
        guard let base = getModel(provider: "openai", modelId: "gpt-6.1-sol"),
              var json = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(base))) as? [String: Any] else { return nil }
        json["id"] = slug
        json["name"] = slug
        return (try? JSONSerialization.data(withJSONObject: json)).flatMap { try? JSONDecoder().decode(Model.self, from: $0) }
    }

    /// pi's model for an endpoint (设置 → 模型 → 端点). Responses: the OpenAI shape for its model, sent to the endpoint by
    /// EndpointHTTPClient. Chat Completions: pi's own adapter at the endpoint's address, with nothing OpenAI-only in it.
    static func piModel(_ endpoint: ModelEndpoint) -> Model? {
        guard let base = piModel(endpoint.model) else { return nil }
        guard endpoint.format == .chat else { return base }
        guard var json = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(base))) as? [String: Any] else { return nil }
        json["api"] = Api.openAICompletions.rawValue
        json["provider"] = "oneflow-endpoint"
        json["baseUrl"] = ModelEndpoint.base(endpoint.address)
        json["compat"] = ["supportsStore": false, "supportsDeveloperRole": false]
        return (try? JSONSerialization.data(withJSONObject: json)).flatMap { try? JSONDecoder().decode(Model.self, from: $0) }
    }

    /// The brain for a publishing run: the model picked in 设置 → 模型, low thinking. On the ChatGPT sign-in the plan's
    /// token is read anew for each request, each request on the line set in 设置 → 模型 → 连接方式 (ModelRoute), also read
    /// anew; on an endpoint, its address and token.
    @MainActor
    static func brain(thinking: PiSwiftAgent.ThinkingLevel = .low) async throws -> AgentBrain {
        let service = ModelConsent.current
        let slug = try await SubscriptionModels.shared.generationModel()
        try service.check()
        if let endpoint = ModelSource.endpoint {
            guard let token = ModelEndpoints.shared.token(endpoint) else { throw ModelError(SubscriptionModels.noToken(endpoint)) }
            guard let model = piModel(endpoint) else { throw ModelError("端点「\(endpoint.name)」的模型用不了，请在「设置 → 模型」修改。") }
            let responses = endpoint.format == .responses
            return AgentBrain(model: model, thinking: thinking, credential: {
                // Responses: EndpointHTTPClient puts the token in; pi is given a key that is not an API key, so it builds
                // the request the ChatGPT sign-in sends (no fields a plan's model refuses).
                responses ? EndpointHTTPClient.piKey : token
            }, stream: { model, context, options in
                var options = options
                if responses { options.httpClient = EndpointHTTPClient(endpoint: endpoint, token: token) }
                #if !targetEnvironment(macCatalyst)
                if !responses { options.httpClient = ModelTransport(service: service) }
                #endif
                return try streamSimple(model: model, context: context, options: keepingErrors(options))
            })
        }
        guard let model = piModel(slug) else { throw ModelError("所选模型暂时用不了，请在「设置 → 模型」换一个。") }
        return AgentBrain(model: model, thinking: thinking, credential: {
            guard await service.allowed else { return nil }
            return try? await SubscriptionModels.shared.accessToken()
        }, stream: { model, context, options in
            try await service.check()
            var options = options
            if let client = try await ModelRoute.piClient() { options.httpClient = client }
            return try streamSimple(model: model, context: context, options: keepingErrors(options))
        })
    }

    /// `options` with each `error` event's own words kept (see `explained`).
    private static func keepingErrors(_ options: SimpleStreamOptions) -> SimpleStreamOptions {
        var options = options
        lastError.withLock { $0 = nil }
        let before = options.onProviderStreamEvent
        options.onProviderStreamEvent = { event, model in
            if let object = event.value as? [String: Any], object["type"] as? String == "error",
               let error = object["error"] as? [String: Any] {
                let said = "Error Code \(error["code"] as? String ?? "?"): \(error["message"] as? String ?? "")"
                lastError.withLock { $0 = said }
            }
            try await before?(event, model)
        }
        return options
    }

    private static let lastError = NSLockedValue<String?>(nil)

    static func explained(_ message: String) -> String {
        guard message.contains("Error Code undefined"), let said = lastError.withLock({ $0 }) else { return message }
        return message.replacingOccurrences(of: "Error Code undefined: undefined", with: said)
    }
}

/// A value behind an NSLock, for the few statics written from pi's stream callbacks.
final class NSLockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&value) } }
}
