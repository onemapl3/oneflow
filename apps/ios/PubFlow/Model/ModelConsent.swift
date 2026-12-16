import Foundation
import PiSwiftAI

enum ModelConsent: Codable, Hashable, Identifiable {
    case endpoint(ModelEndpoint)
    case openAI(relay: URL?)
    case unavailable

    static let key = "oneflow.model.sharing.v1"
    static let required = "尚未同意共享。请在「设置 → 模型 → 数据共享」确认接收方和发送内容。"
    var id: Self { self }

    @MainActor static var current: Self {
        if let endpoint = ModelSource.endpoint {
            return endpoint.url("responses") == nil ? .unavailable : .endpoint(endpoint)
        }
        if ModelRoute.current == .direct { return .openAI(relay: nil) }
        guard let server = ModelRoute.server() else { return .unavailable }
        return .openAI(relay: server.base)
    }

    @MainActor var allowed: Bool {
        #if targetEnvironment(macCatalyst)
        return true
        #else
        return self != .unavailable && self == SubscriptionModels.shared.consent && self == Self.current
        #endif
    }

    @MainActor func check() throws {
        guard allowed else { throw ModelError(Self.required) }
    }

    @MainActor static func checkOpenAI(_ request: URLRequest) throws {
        #if !targetEnvironment(macCatalyst)
        let service = current
        try service.check()
        guard case .openAI(let relay) = service, let url = request.url else { throw ModelError(required) }
        let paths: [ModelRoute.Endpoint] = [.api("models"), .api("responses"), .oauth("token"), .oauth("revoke"), .keys]
        guard paths.contains(where: { (relay?.appendingPathComponent($0.onServer) ?? $0.direct) == url }) else {
            throw ModelError(required)
        }
        #endif
    }
}

struct ModelTransport: ProviderHTTPClient {
    let service: ModelConsent

    func send(_ request: URLRequest) async throws -> ProviderHTTPResponse {
        try await send(request, timeoutPolicy: .request)
    }

    @MainActor
    func send(_ request: URLRequest, timeoutPolicy: ProviderHTTPTimeoutPolicy) async throws -> ProviderHTTPResponse {
        #if targetEnvironment(macCatalyst)
        return try await DefaultProviderHTTPClient().send(request, timeoutPolicy: timeoutPolicy)
        #else
        try service.check()
        if case .endpoint(let endpoint) = service {
            let path = endpoint.format == .chat ? "chat/completions" : "responses"
            guard request.url == endpoint.url(path) else { throw ModelError(ModelConsent.required) }
        } else {
            try ModelConsent.checkOpenAI(request)
        }
        var request = request
        if case .responseHeadersOnly = timeoutPolicy { request.timeoutInterval = .greatestFiniteMagnitude }
        let (bytes, response) = try await ModelHTTP.session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw ModelError("模型服务没有返回 HTTP 响应。") }
        let headers = http.allHeaderFields as? [String: String] ?? [:]
        let body = AsyncThrowingStream<Data, Error> { continuation in
            let reader = Task.detached {
                do {
                    var chunk = Data()
                    for try await byte in bytes {
                        chunk.append(byte)
                        if byte == 10 || byte == 13 || chunk.count == 16_384 {
                            continuation.yield(chunk)
                            chunk.removeAll(keepingCapacity: true)
                        }
                    }
                    if !chunk.isEmpty { continuation.yield(chunk) }
                    continuation.finish()
                } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in reader.cancel() }
        }
        return ProviderHTTPResponse(statusCode: http.statusCode, headers: headers, body: body)
        #endif
    }
}
