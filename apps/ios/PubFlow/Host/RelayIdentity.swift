import Foundation
import Security

/// The worker credential belongs to this installation, independently of any phone pairings.
struct RelayIdentity: Codable {
    let relay: URL
    let publisher: String
    let token: String
    let name: String

    private static let key = RelayKeychain(service: "relay-worker", account: "identity")
    #if DEBUG && targetEnvironment(simulator)
    nonisolated(unsafe) private static var seeded = false
    nonisolated(unsafe) private static var memory: Data?
    #endif

    private static func decode(_ data: Data) throws -> Self {
        guard let id = try? JSONDecoder().decode(Self.self, from: data),
              id.relay.host?.isEmpty == false, id.relay.user == nil, id.relay.password == nil,
              id.relay.query == nil, id.relay.fragment == nil,
              id.token.hasPrefix("pfw_"), id.publisher.hasPrefix("p_") else {
            throw HostFailure(400, "发布机身份文件格式有误")
        }
        #if DEBUG && targetEnvironment(simulator)
        if id.relay.scheme == "http", id.relay.host == "127.0.0.1" { return id }
        #endif
        guard id.relay.scheme == "https" else { throw HostFailure(400, "自建服务器地址不安全，请重新导入发布机身份") }
        return id
    }

    static func load() throws -> Self? {
        let file = URL.documentsDirectory.appending(path: "relay-identity.json")
        #if DEBUG && targetEnvironment(simulator)
        let args = ProcessInfo.processInfo.arguments
        if !seeded, let i = args.firstIndex(of: "-pfRelayIdentity"), i + 1 < args.count {
            seeded = true
            try? Data(args[i + 1].utf8).write(to: file, options: .atomic)
        }
        #endif
        if FileManager.default.fileExists(atPath: file.path) {
            let data = try Data(contentsOf: file)
            _ = try decode(data)
            #if DEBUG && targetEnvironment(simulator)
            // The unsigned simulator build has no keychain (-34018): the identity is then kept for this launch only.
            do { try key.write(data) } catch { memory = data }
            #else
            try key.write(data)
            #endif
            try FileManager.default.removeItem(at: file)
        }
        #if DEBUG && targetEnvironment(simulator)
        if let memory { return try decode(memory) }
        #endif
        return try key.read().map(decode)
    }
}

extension RelayIdentity {
    private static let spaceAccount = "relay.identity.space"

    /// This device as a 发布机 opened in its space on the official relay (`POST space/publishers`): kept with the
    /// device's other keys (`PublisherKeychain`: the Keychain, on the Mac a file only this user reads), so the App put back
    /// is the same 发布机.
    @MainActor
    static func spaceOpened() -> RelayIdentity? {
        PublisherKeychain.token(spaceAccount).flatMap { try? JSONDecoder().decode(Self.self, from: Data($0.utf8)) }
    }

    @MainActor @discardableResult
    static func keepSpaceOpened(_ id: RelayIdentity) -> Bool {
        guard let data = try? JSONEncoder().encode(id) else { return false }
        return PublisherKeychain.set(String(decoding: data, as: UTF8.self), for: spaceAccount)
    }

    @MainActor
    static func forgetSpaceOpened() { PublisherKeychain.remove(spaceAccount) }
}

struct RelayKeychain {
    let service: String
    let account: String

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "org.example.oneflow." + service,
         kSecAttrAccount as String: account]
    }

    func read() throws -> Data? {
        var q = query
        q[kSecReturnData as String] = true
        var found: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = found as? Data else {
            throw HostFailure(503, "暂时读不到发布机身份，请解锁 \(Dev.model) 再试")
        }
        return data
    }

    func write(_ data: Data) throws {
        let value = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw HostFailure(503, "暂时保存不了发布机身份") }
    }
}

/// Never forward a worker request or its credential to a redirect target.
private final class WorkerRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct RelayWorkerAPI {
    let identity: RelayIdentity
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 8
        return URLSession(configuration: configuration, delegate: WorkerRedirects(), delegateQueue: nil)
    }()

    fileprivate func request(_ path: String, post: HostJSON?) throws -> URLRequest {
        var r = URLRequest(url: identity.relay.appending(path: path))
        r.timeoutInterval = 25
        r.cachePolicy = .reloadIgnoringLocalCacheData
        r.setValue("Bearer " + identity.token, forHTTPHeaderField: "Authorization")
        if let post {
            r.httpMethod = "POST"
            r.httpBody = try JSONSerialization.data(withJSONObject: post)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return r
    }

    fileprivate func check(_ response: URLResponse) throws {
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch code {
        case 200, 204: break
        case 401, 403: throw HostFailure(code, "自建服务器未接受这台 \(Dev.model) 的身份，请重新导入身份文件")
        default: throw HostFailure(code, "自建服务器暂时处理不了，请稍后再试")
        }
    }

    func data(_ path: String, post: HostJSON? = nil) async throws -> Data {
        let (data, response) = try await session.data(for: request(path, post: post))
        try check(response)
        return data
    }

    func revoke(device: String) async throws {
        var r = try request("devices/" + device, post: nil)
        r.httpMethod = "DELETE"
        let (_, response) = try await session.data(for: r)
        if (response as? HTTPURLResponse)?.statusCode != 404 { try check(response) }
    }

    /// All of a job's files at once (see `ParallelFetch`). `wanted` turns false when the inbox is switched off.
    func download(job: String, names: [String], into folder: URL, wanted: @escaping @Sendable () async -> Bool) async throws {
        var fetch = ParallelFetch(session: session, request: { try request($0, post: nil) }, check: { try check($0) })
        fetch.wanted = wanted
        try await fetch.fetch(job: job, names: names, into: folder)
    }
}
