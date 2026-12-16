// OneFlow's ChatGPT plan login, adapted from Poki's ChatGPTLogin and PiSwift's OpenAIChatGPTOAuth.
import AuthenticationServices
import CryptoKit
import Foundation
import PiSwiftLogin
import Security
import UIKit

struct ModelError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct ChatGPTRegistration: Codable {
    let clientID: String
    let subject: String
    let email: String
}

struct PlanCredentials: Codable {
    let refresh, access: String
    let expires: Date
    let clientId: String
}

struct ChatGPTLoginRecord: Codable {
    let account: ChatGPTRegistration
    var credentials: PlanCredentials?
}

enum ModelKeychain {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "OneFlow") + ".chatgpt",
         kSecAttrAccount as String: "subscription"]
    }

    static func read() throws -> ChatGPTLoginRecord? {
        var q = query
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw ModelError("无法读取本机钥匙串（\(status)）。") }
        return try JSONDecoder().decode(ChatGPTLoginRecord.self, from: data)
    }

    static func save(_ record: ChatGPTLoginRecord) throws {
        let attrs: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(record),
                                    kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attrs) { _, v in v } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ModelError("无法保存到本机钥匙串（\(status)）。") }
    }
}

@MainActor
final class ChatGPTLogin: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var browser: ASWebAuthenticationSession?
    private static let resource = "https://api.openai.com/v1"
    private static let permission = "chatgpt.tokens.use.direct"

    private static var hostID: String {
        let key = "oneflow.model.installationID"
        if let existing = UserDefaults.standard.string(forKey: key) { return existing }
        let id = "urn:uuid:" + UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: key)
        return id
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? ASPresentationAnchor()
    }

    func signIn(previous: ChatGPTRegistration?) async throws -> ChatGPTLoginRecord {
        let verifier = Self.random(), state = Self.random(), nonce = Self.random()
        let redirect = "http://127.0.0.1:1455/auth/callback"
        let listener = try await OAuthCallbackServer<[String: String]>.start(
            providerName: "OneFlow", port: 1455, path: "/auth/callback", state: state, timeoutMs: 600_000
        ) { url in
            let items = url.queryItems ?? []
            guard let code = items.first(where: { $0.name == "code" })?.value,
                  let client = items.first(where: { $0.name == "client_id" })?.value ?? previous?.clientID,
                  !client.isEmpty, client != "dynamic_agent_client", previous == nil || previous?.clientID == client
            else { throw ModelError("OpenAI 没有返回 OneFlow 的注册信息。") }
            return ["code": code, "client_id": client]
        }
        defer { browser?.cancel(); browser = nil; Task { await listener.close() } }
        var fields = [
            "client_id": previous?.clientID ?? "dynamic_agent_client", "ext_agent_host_id": Self.hostID,
            "redirect_uri": redirect, "response_type": "code", "resource": Self.resource,
            "scope": "openid profile email offline_access resource.invoke " + Self.permission,
            "state": state, "nonce": nonce, "code_challenge_method": "S256",
            "code_challenge": Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        ]
        if let previous { fields["login_hint"] = previous.email } else { fields["agent_name_hint"] = "OneFlow" }
        var url = URLComponents(string: "https://auth.openai.com/api/accounts/authorize")!
        url.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        #if PUBFLOW_TESTING
        // A simulator shares the Mac's 127.0.0.1: the test can finish this sign-in in a browser on the Mac.
        try? url.url!.absoluteString.write(to: RunRecord.documents.appendingPathComponent("model-sign-in-url.txt"),
                                           atomically: true, encoding: .utf8)
        #endif
        let session = ASWebAuthenticationSession(url: url.url!, callbackURLScheme: nil) { _, _ in
            Task { await listener.close() }
        }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = true
        browser = session
        try ModelConsent.current.check()
        guard session.start() else { throw ModelError("系统无法打开 OpenAI 登录页。") }
        guard let reply = try await listener.wait(), let client = reply["client_id"] else { throw CancellationError() }
        let data = try await Self.form("token", reply.merging([
            "grant_type": "authorization_code", "code_verifier": verifier, "redirect_uri": redirect, "resource": Self.resource
        ]) { _, value in value })
        let token = try JSONDecoder().decode(TokenReply.self, from: data)
        let scopes = token.scope.split(separator: " ").map(String.init)
        guard scopes.contains(Self.permission), token.expires_in > 0, !token.refresh_token.isEmpty, !token.access_token.isEmpty
        else { throw ModelError("这个账号没有授权 OneFlow 使用 ChatGPT 订阅。") }
        let account = try await OpenAIIdentity.account(token.id_token, client: client, nonce: nonce)
        guard previous == nil || previous?.subject == account.subject else { throw ModelError("登录账号与原来绑定的账号不一致。") }
        return ChatGPTLoginRecord(account: account, credentials: PlanCredentials(
            refresh: token.refresh_token, access: token.access_token,
            expires: Date().addingTimeInterval(token.expires_in), clientId: client))
    }

    private struct TokenReply: Decodable {
        let access_token, refresh_token, id_token, scope: String
        let expires_in: Double
    }

    private static func random() -> String {
        var rng = SystemRandomNumberGenerator()
        return Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &rng) }).base64URL
    }

    static func refresh(_ current: PlanCredentials) async throws -> PlanCredentials {
        struct Renewal: Decodable {
            let access_token: String
            let refresh_token, scope: String?
            let expires_in: Double
        }
        let data = try await form("token", ["grant_type": "refresh_token", "client_id": current.clientId,
                                            "refresh_token": current.refresh, "resource": resource])
        let token = try JSONDecoder().decode(Renewal.self, from: data)
        guard token.expires_in > 0, !token.access_token.isEmpty,
              token.scope?.split(separator: " ").contains(Substring(permission)) != false else {
            throw ModelError("续期后没有可用的订阅权限，请重新登录。")
        }
        return PlanCredentials(refresh: token.refresh_token ?? current.refresh, access: token.access_token,
                               expires: Date().addingTimeInterval(token.expires_in), clientId: current.clientId)
    }

    static func revoke(_ credentials: PlanCredentials) async throws {
        _ = try await form("revoke", ["token": credentials.refresh, "token_type_hint": "refresh_token",
                                      "client_id": credentials.clientId])
    }

    private static func form(_ endpoint: String, _ fields: [String: String]) async throws -> Data {
        var request = try ModelRoute.request(.oauth(endpoint))
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        form.queryItems = fields.map { URLQueryItem(name: $0.key, value: $0.value) }
        request.httpBody = Data((form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        return try await ModelHTTP.data(request)
    }
}

extension Data {
    fileprivate var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
