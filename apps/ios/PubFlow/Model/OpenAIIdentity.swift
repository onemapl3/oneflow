import Foundation
import Security

/// Verify the ID token before using its subject or showing its email as the logged-in account.
enum OpenAIIdentity {
    private struct Header: Decodable { let kid, alg: String }
    private struct Claims: Decodable {
        let iss, sub, nonce, email: String
        let exp: Double
        let aud: Audience
        enum Audience: Decodable {
            case values([String])
            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                if let one = try? container.decode(String.self) { self = .values([one]) }
                else { self = .values(try container.decode([String].self)) }
            }
        }
    }
    private struct Keys: Decodable {
        struct Key: Decodable { let kid, kty: String; let n, e: String? }
        let keys: [Key]
    }

    static func account(_ jwt: String, client: String, nonce: String) async throws -> ChatGPTRegistration {
        let invalid = ModelError("OpenAI 返回的账号信息未通过验证，请重新登录。")
        let parts = jwt.split(separator: ".").map(String.init)
        guard parts.count == 3, let hdr = bytes(parts[0]), let body = bytes(parts[1]), let sig = bytes(parts[2]),
              let header = try? JSONDecoder().decode(Header.self, from: hdr), header.alg == "RS256" else { throw invalid }
        let data = try await ModelHTTP.data(ModelRoute.request(.keys))
        let keys = try JSONDecoder().decode(Keys.self, from: data)
        guard let key = keys.keys.first(where: { $0.kid == header.kid && $0.kty == "RSA" }),
              let n = key.n.flatMap(bytes), let e = key.e.flatMap(bytes), !n.isEmpty, !e.isEmpty else { throw invalid }
        let rsa = der(0x30, integer(n) + integer(e))
        let attrs = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
        guard let pub = SecKeyCreateWithData(rsa as CFData, attrs, nil),
              SecKeyVerifySignature(pub, .rsaSignatureMessagePKCS1v15SHA256, Data((parts[0] + "." + parts[1]).utf8) as CFData, sig as CFData, nil)
        else { throw invalid }
        let claims = try JSONDecoder().decode(Claims.self, from: body)
        guard claims.iss == "https://auth.openai.com", case let .values(aud) = claims.aud, aud.contains(client),
              claims.nonce == nonce, claims.exp > Date().timeIntervalSince1970, !claims.sub.isEmpty, !claims.email.isEmpty else { throw invalid }
        return ChatGPTRegistration(clientID: client, subject: claims.sub, email: claims.email)
    }

    private static func bytes(_ input: String) -> Data? {
        let base = input.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: base + String(repeating: "=", count: (4 - base.count % 4) % 4))
    }

    // Security.framework imports PKCS#1 DER. JWK provides unsigned modulus and exponent.
    private static func integer(_ data: Data) -> Data { der(2, (data.first ?? 0) >= 128 ? Data([0]) + data : data) }
    private static func der(_ tag: UInt8, _ body: Data) -> Data {
        var count = body.count
        if count < 128 { return Data([tag, UInt8(count)]) + body }
        var length: [UInt8] = []
        while count > 0 { length.insert(UInt8(count & 255), at: 0); count >>= 8 }
        return Data([tag, 128 | UInt8(length.count)] + length) + body
    }
}
