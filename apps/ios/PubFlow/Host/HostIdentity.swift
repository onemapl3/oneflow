import Foundation
import Security

/// The certificate and its matching permanent key are separate keychain items.
struct HostIdentity {
    let identity: SecIdentity
    let pin: String

    private static let label = "OneFlow PublisherHost TLS v1"
    private static let tag = Data("org.example.oneflow.host.tls.v1".utf8)
    private static let accessible = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

    private static func lookup(_ attributes: [CFString: Any]) throws -> CFTypeRef? {
        var query = attributes
        query[kSecReturnRef] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        return result
    }

    static func load() throws -> Self {
        let certQuery: [CFString: Any] = [kSecClass: kSecClassCertificate, kSecAttrLabel: label]
        if try lookup(certQuery) == nil {
            let key: SecKey
            if let existing = try lookup([kSecClass: kSecClassKey, kSecAttrApplicationTag: tag,
                                          kSecAttrKeyClass: kSecAttrKeyClassPrivate]) {
                key = existing as! SecKey
            } else {
                var error: Unmanaged<CFError>?
                let attrs: [CFString: Any] = [
                    kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
                    kSecPrivateKeyAttrs: [kSecAttrIsPermanent: true, kSecAttrApplicationTag: tag,
                                          kSecAttrAccessible: accessible] as [CFString: Any]
                ]
                guard let created = SecKeyCreateRandomKey(attrs as CFDictionary, &error) else {
                    throw error!.takeRetainedValue()
                }
                key = created
            }
            let der = try certificate(key)
            guard let cert = SecCertificateCreateWithData(nil, der as CFData) else {
                throw HostFailure(500, "无效的发布机证书")
            }
            var add = certQuery
            add[kSecValueRef] = cert
            add[kSecAttrAccessible] = accessible
            let status = SecItemAdd(add as CFDictionary, nil)
            guard status == errSecSuccess else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        }
        guard let ref = try lookup([kSecClass: kSecClassIdentity, kSecAttrLabel: label]) else {
            throw HostFailure(500, "找不到发布机证书对应的私钥")
        }
        let identity = ref as! SecIdentity
        var cert: SecCertificate?
        guard SecIdentityCopyCertificate(identity, &cert) == errSecSuccess, let cert else {
            throw HostFailure(500, "无法读取发布机证书")
        }
        return HostIdentity(identity: identity, pin: PairPin.of(SecCertificateCopyData(cert) as Data))
    }

    private static func certificate(_ key: SecKey) throws -> Data {
        func der(_ tag: UInt8, _ value: Data) -> Data {
            var length = value.count
            var bytes = [UInt8]()
            if length < 128 {
                bytes = [UInt8(length)]
            } else {
                while length > 0 {
                    bytes.insert(UInt8(length & 255), at: 0)
                    length >>= 8
                }
                bytes.insert(0x80 | UInt8(bytes.count), at: 0)
            }
            return Data([tag] + bytes) + value
        }
        func sequence(_ values: Data...) -> Data { der(0x30, values.reduce(Data(), +)) }
        func oid(_ bytes: UInt8...) -> Data { der(6, Data(bytes)) }
        func bits(_ bytes: Data) -> Data { der(3, Data([0]) + bytes) }
        func date(_ value: Date) -> Data {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            let short = Calendar(identifier: .gregorian).component(.year, from: value) < 2050
            formatter.dateFormat = short ? "yyMMddHHmmss'Z'" : "yyyyMMddHHmmss'Z'"
            return der(short ? 0x17 : 0x18, Data(formatter.string(from: value).utf8))
        }

        var error: Unmanaged<CFError>?
        guard let pub = SecKeyCopyPublicKey(key),
              let point = SecKeyCopyExternalRepresentation(pub, &error) else {
            throw HostFailure(500, "无法读取发布机公钥")
        }
        let signature = sequence(oid(42,134,72,206,61,4,3,2)) // ecdsa-with-SHA256
        let curve = sequence(oid(42,134,72,206,61,2,1), oid(42,134,72,206,61,3,1,7))
        let name = sequence(der(0x31, sequence(oid(85,4,3), der(12, Data("OneFlow 发布机".utf8)))))
        let now = Date()
        let end = Calendar(identifier: .gregorian).date(byAdding: .year, value: 10, to: now)!
        var serial = hostRandom(16)
        serial[0] = (serial[0] & 0x3f) | 0x40
        let eku = sequence(oid(85,29,37), der(4, sequence(oid(43,6,1,5,5,7,3,1))))
        let tbs = sequence(der(0xa0, der(2, Data([2]))), der(2, serial), signature, name,
                           sequence(date(now.addingTimeInterval(-60)), date(end)), name,
                           sequence(curve, bits(point as Data)), der(0xa3, sequence(eku)))
        guard let signed = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, tbs as CFData, &error) else {
            throw error!.takeRetainedValue()
        }
        return sequence(tbs, signature, bits(signed as Data))
    }
}
