import CryptoKit
import Foundation

/// Typed HTTP/HTTPS client for `/api/space/*` (both self-hosted server relay and Step-4 direct LAN HTTPS).
struct SpaceClient: Sendable {
    let baseURL: URL
    let token: String
    let pin: String?

    init(baseURL: URL, token: String, pin: String? = nil) {
        self.baseURL = baseURL
        self.token = token
        self.pin = pin
    }

    struct HTTPResponse: Sendable {
        let status: Int
        let headers: [String: String]
        let data: Data
    }

    enum SpaceError: LocalizedError, Equatable {
        case http(Int, String)
        case originOffline(String)
        case originUnreachable(String)
        case volumeUnmounted(String, String)
        case timeout
        case network(String)
        case badResponse

        var errorDescription: String? {
            switch self {
            case let .http(code, msg): return msg.isEmpty ? "服务器返回 \(code)" : msg
            case let .originOffline(name): return "「\(name)」目前离线，上线后可用"
            case let .originUnreachable(name): return "「\(name)」暂未回应，上线后自动同步"
            case let .volumeUnmounted(name, vol): return "「\(name)」在线，但存储卡「\(vol)」未插"
            case .timeout: return "源设备响应超时，请稍后重试"
            case let .network(msg): return msg
            case .badResponse: return "服务器返回的数据无法识别"
            }
        }
    }

    // MARK: - Low-level request with optional TLS certificate pinning

    private static let sharedSession: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = 8
        cfg.timeoutIntervalForResource = 300
        return URLSession(configuration: cfg)
    }()

    func rawRequest(_ path: String, method: String = "GET", body: Data? = nil, headers: [String: String] = [:],
                    timeout: TimeInterval = 30) async throws -> HTTPResponse {
        guard let url = URL(string: path, relativeTo: baseURL) else { throw SpaceError.badResponse }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if !token.isEmpty {
            req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body

        let (data, resp): (Data, URLResponse)
        do {
            if let pin {
                let delegate = SpacePinDelegate(pin: pin)
                let cfg = URLSessionConfiguration.ephemeral
                cfg.timeoutIntervalForRequest = timeout
                cfg.timeoutIntervalForResource = max(timeout, 120)
                let s = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
                defer { s.finishTasksAndInvalidate() }
                (data, resp) = try await s.data(for: req)
            } else {
                (data, resp) = try await Self.sharedSession.data(for: req)
            }
        } catch let e as URLError where e.code == .timedOut {
            throw SpaceError.timeout
        } catch {
            throw SpaceError.network(error.localizedDescription)
        }
        guard let http = resp as? HTTPURLResponse else { throw SpaceError.badResponse }
        var hdrs: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            hdrs[String(describing: k).lowercased()] = String(describing: v)
        }
        return HTTPResponse(status: http.statusCode, headers: hdrs, data: data)
    }

    private func jsonRequest<T: Decodable>(_ path: String, method: String = "GET", jsonBody: Any? = nil,
                                           timeout: TimeInterval = 30) async throws -> T {
        var hdrs: [String: String] = [:]
        var body: Data?
        if let jsonBody {
            body = try JSONSerialization.data(withJSONObject: jsonBody)
            hdrs["Content-Type"] = "application/json"
        }
        let resp = try await rawRequest(path, method: method, body: body, headers: hdrs, timeout: timeout)
        guard (200..<300).contains(resp.status) else {
            throw Self.decodeError(resp)
        }
        return try JSONDecoder().decode(T.self, from: resp.data)
    }

    static func decodeError(_ resp: HTTPResponse) -> SpaceError {
        if let obj = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any] {
            let err = obj["error"] as? String ?? obj["code"] as? String ?? ""
            if err == "origin_offline" {
                return .originOffline(obj["name"] as? String ?? "源设备")
            }
            if err == "volume_unmounted" {
                return .volumeUnmounted(obj["name"] as? String ?? "源设备", obj["volume"] as? String ?? "存储卡")
            }
            if err == "origin_timeout" {
                if let picked = obj["pickedUp"] as? Bool, !picked {
                    return .originUnreachable(obj["name"] as? String ?? "源设备")
                }
                return .timeout
            }
            let msg = (obj["message"] as? String) ?? err
            return .http(resp.status, msg)
        }
        return .http(resp.status, "")
    }

    // MARK: - Enroll & Space Invites

    struct EnrollResponse: Decodable, Sendable {
        struct SpaceInfo: Decodable, Sendable { let id: String; let name: String }
        let space: SpaceInfo
        let member: SpaceDevice
        let token: String?
        let lanKey: String?
    }

    func enroll(name: String, kind: String, sharesProjects: Bool, deviceKey: String, publisherID: String? = nil) async throws -> EnrollResponse {
        var body: [String: Any] = [
            "name": name, "kind": kind, "sharesProjects": sharesProjects, "deviceKey": deviceKey
        ]
        if let publisherID { body["publisherId"] = publisherID }
        return try await jsonRequest("space/enroll", method: "POST", jsonBody: body, timeout: 20)
    }

    // MARK: - Signed in with Apple (the official relay)

    /// Into the space of this Apple account (opened now if it has none): `apple` is the token and nonce of Apple's own
    /// sign-in (iPhone, iPad), or the ticket and verifier of the browser one (Mac). The answer is the same as enrolling's.
    static func signIn(baseURL: URL, apple: [String: String], name: String, kind: String, deviceKey: String) async throws -> EnrollResponse {
        var body: [String: Any] = ["device": ["name": name, "kind": kind], "deviceKey": deviceKey]
        for (k, v) in apple { body[k] = v }
        let path = apple["ticket"] == nil ? "space/auth/apple" : "space/auth/apple/exchange"
        return try await SpaceClient(baseURL: baseURL, token: "").jsonRequest(path, method: "POST", jsonBody: body, timeout: 20)
    }

    struct Usage: Decodable, Sendable, Equatable {
        let used: Double
        let limit: Double?
        let resets: Double
        let stored: Double
        let storeLimit: Double?
        let paused: Bool?
    }

    func usage() async throws -> Usage {
        try await jsonRequest("space/usage", method: "GET", timeout: 15)
    }

    /// Everything of this space on the server: devices, projects, 发布机 and their jobs, files; every key stops working.
    func deleteSpace() async throws {
        let resp = try await rawRequest("space", method: "DELETE", timeout: 30)
        guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
    }

    /// One device out of the space (退出登录 takes this device's own): its key stops working; the rest stays.
    func removeMember(_ id: String) async throws {
        let resp = try await rawRequest("space/members/\(id)", method: "DELETE", timeout: 20)
        guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
    }

    struct OpenedPublisher: Decodable, Sendable {
        struct Info: Decodable, Sendable { let id: String; let name: String }
        let publisher: Info
        let token: String
    }

    /// This device becomes a 发布机 of its space (asked again: the same one, a new key).
    func openPublisher(name: String) async throws -> OpenedPublisher {
        try await jsonRequest("space/publishers", method: "POST", jsonBody: ["name": name], timeout: 20)
    }

    struct PublisherKey: Decodable, Sendable {
        struct Device: Decodable, Sendable { let id: String; let name: String? }
        struct Info: Decodable, Sendable { let id: String; let name: String }
        let token: String
        let device: Device
        let publisher: Info
    }

    /// A key for handing posts to a 发布机 of this space, no pairing (asked again: the old one stops working).
    func publisherKey(_ publisherID: String) async throws -> PublisherKey {
        // No body: the relay does not read one here, and what it leaves on the connection spoils the next request on it (501).
        try await jsonRequest("space/publishers/\(publisherID)/device", method: "POST", timeout: 20)
    }

    struct InviteIssued: Decodable, Sendable {
        let id: String
        let code: String
        let expires: Double
    }

    func issueInvite() async throws -> InviteIssued {
        try await jsonRequest("space/invites", method: "POST", jsonBody: [:], timeout: 20)
    }

    struct InviteClaimed: Decodable, Sendable {
        struct SpaceInfo: Decodable, Sendable { let id: String; let name: String }
        let id: String
        let check: String
        let poll: String
        let expires: Double
        let space: SpaceInfo
    }

    static func claimInvite(baseURL: URL, code: String, name: String, kind: String) async throws -> InviteClaimed {
        let c = SpaceClient(baseURL: baseURL, token: "")
        return try await c.jsonRequest("space/invites/claim", method: "POST",
                                       jsonBody: ["code": code, "device": ["name": name, "kind": kind]], timeout: 20)
    }

    struct InviteStatus: Decodable, Sendable {
        struct Dev: Decodable, Sendable { let name: String?; let kind: String? }
        let state: String
        let check: String?
        let device: Dev?
    }

    func inviteStatus(_ id: String) async throws -> InviteStatus {
        try await jsonRequest("space/invites/\(id)", method: "GET", timeout: 15)
    }

    func decideInvite(_ id: String, approve: Bool) async throws {
        let resp = try await rawRequest("space/invites/\(id)/\(approve ? "approve" : "deny")", method: "POST",
                                        body: Data("{}".utf8), headers: ["Content-Type": "application/json"], timeout: 15)
        guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
    }

    struct InviteResult: Decodable, Sendable {
        struct SpaceInfo: Decodable, Sendable { let id: String; let name: String }
        let state: String
        let token: String?
        let space: SpaceInfo?
        let member: SpaceDevice?
    }

    static func inviteResult(baseURL: URL, id: String, poll: String) async throws -> InviteResult {
        let c = SpaceClient(baseURL: baseURL, token: "")
        return try await c.jsonRequest("space/invites/\(id)/result", method: "POST", jsonBody: ["poll": poll], timeout: 15)
    }

    // MARK: - Heartbeat & Discovery

    struct DevicesResponse: Decodable, Sendable {
        let space: String
        let `self`: String?
        let lanKey: String?
        let devices: [SpaceDevice]
        let publishers: [SpacePublisherInfo]
        /// This month's use and the long-term storage (the official relay; also `GET space/usage`).
        let quota: Usage?
    }

    func heartbeat(name: String, kind: String, sharesProjects: Bool, volumes: [String],
                   publisherID: String?, lan: SpaceLANEndpoint?, heartbeatSec: Int? = nil) async throws {
        var body: [String: Any] = [
            "name": name, "kind": kind, "sharesProjects": sharesProjects, "volumes": volumes
        ]
        if let publisherID { body["publisherId"] = publisherID }
        if let heartbeatSec { body["heartbeatSec"] = heartbeatSec }
        if let lan {
            body["lan"] = ["host": lan.host, "port": lan.port, "pin": lan.pin]
        } else {
            body["lan"] = NSNull()
        }
        let resp = try await rawRequest("space/heartbeat", method: "POST",
                                        body: try JSONSerialization.data(withJSONObject: body),
                                        headers: ["Content-Type": "application/json"], timeout: 15)
        guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
    }

    func goOffline() async {
        _ = try? await rawRequest("space/offline", method: "POST", body: Data("{}".utf8),
                                  headers: ["Content-Type": "application/json"], timeout: 6)
    }

    /// Best-effort synchronous bounded `/api/space/offline` used on Cmd+Q / app termination / Mac sleep
    /// so the process does not exit before the TCP request leaves the machine.
    func goOfflineSync(timeout: TimeInterval = 1.5) {
        guard let url = URL(string: "space/offline", relativeTo: baseURL) else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if !token.isEmpty {
            req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{}".utf8)

        let cfg = URLSessionConfiguration.ephemeral
        cfg.waitsForConnectivity = false
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: cfg)
        let sem = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: req) { _, _, _ in
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + timeout)
        session.invalidateAndCancel()
    }

    func listDevices() async throws -> DevicesResponse {
        try await jsonRequest("space/devices", method: "GET", timeout: 15)
    }

    // MARK: - Projects & Packed Thumbnails

    struct ProjectsResponse: Decodable, Sendable {
        let space: String
        let serverTime: Double
        let projects: [SpaceProjectSummary]
    }

    func listProjects(since: Double? = nil) async throws -> ProjectsResponse {
        let path = since.map { String(format: "space/projects?since=%.3f", $0) } ?? "space/projects"
        return try await jsonRequest(path, method: "GET", timeout: 20)
    }

    func uploadProject(_ catalog: SpaceProjectCatalog) async throws {
        let raw = try JSONEncoder().encode(catalog)
        if let gz = Gzip.compress(raw), gz.count < raw.count {
            let resp = try await rawRequest("space/projects/\(catalog.id)", method: "PUT", body: gz,
                                            headers: ["Content-Type": "application/json", "Content-Encoding": "gzip"], timeout: 60)
            guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
        } else {
            let resp = try await rawRequest("space/projects/\(catalog.id)", method: "PUT", body: raw,
                                            headers: ["Content-Type": "application/json"], timeout: 60)
            guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
        }
    }

    func deleteProject(_ pid: String) async throws {
        let resp = try await rawRequest("space/projects/\(pid)", method: "DELETE", timeout: 20)
        guard (200..<300).contains(resp.status) || resp.status == 404 else { throw Self.decodeError(resp) }
    }

    func fetchProject(_ pid: String, etag: String? = nil) async throws -> (catalog: SpaceProjectCatalog, etag: String?)? {
        var hdrs: [String: String] = ["Accept-Encoding": "gzip"]
        if let etag { hdrs["If-None-Match"] = etag }
        let resp = try await rawRequest("space/projects/\(pid)", method: "GET", headers: hdrs, timeout: 30)
        if resp.status == 304 { return nil }
        guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
        let cat = try JSONDecoder().decode(SpaceProjectCatalog.self, from: resp.data)
        return (cat, resp.headers["etag"])
    }

    func uploadThumbBundle(projectID: String, index: Int, data: Data) async throws {
        let resp = try await rawRequest("space/projects/\(projectID)/thumbs/\(index)", method: "PUT", body: data,
                                        headers: ["Content-Type": "application/octet-stream"], timeout: 60)
        guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
    }

    func fetchThumbBundle(projectID: String, index: Int) async throws -> Data {
        let resp = try await rawRequest("space/projects/\(projectID)/thumbs/\(index)", method: "GET", timeout: 30)
        guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
        return resp.data
    }

    static let itemSegmentAllowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))

    static func encodeItemSegment(_ itemID: String) -> String {
        itemID.addingPercentEncoding(withAllowedCharacters: itemSegmentAllowed) ?? itemID
    }

    func fetchSingleThumb(projectID: String, itemID: String) async throws -> Data {
        let enc = Self.encodeItemSegment(itemID)
        let q = itemID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? enc
        let resp = try await rawRequest("space/projects/\(projectID)/thumb/\(enc)?itemId=\(q)", method: "GET", timeout: 20)
        guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
        return resp.data
    }

    // MARK: - Zero-Poll Pull Queue (Origin Side)

    struct PullRequest: @unchecked Sendable {
        let id: String
        let kind: String
        let requester: String?
        let payload: [String: Any]
    }

    func pullWait(timeout: TimeInterval = 50) async throws -> [PullRequest] {
        let resp = try await rawRequest("space/pull/wait?timeout=\(Int(timeout))", method: "POST",
                                        body: Data("{}".utf8), headers: ["Content-Type": "application/json"],
                                        timeout: timeout + 15)
        if resp.status == 204 { return [] }
        guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
        guard let obj = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any],
              let list = obj["requests"] as? [[String: Any]] else { return [] }
        return list.compactMap { row in
            guard let id = row["id"] as? String, let kind = row["kind"] as? String,
                  let payload = row["payload"] as? [String: Any] else { return nil }
            return PullRequest(id: id, kind: kind, requester: row["requester"] as? String, payload: payload)
        }
    }

    func pullReply(requestID: String, json: [String: Any]) async throws {
        let data = try JSONSerialization.data(withJSONObject: json)
        let resp = try await rawRequest("space/pull/\(requestID)/reply", method: "POST", body: data,
                                        headers: ["Content-Type": "application/json"], timeout: 20)
        guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
    }

    // MARK: - Media Rendezvous & Parallel Range Download

    func fetchMediaRendezvous(originMemberID: String, projectID: String, itemID: String,
                              tier: String = "preview", maxPixel: Int = 1600) async throws -> Data {
        let encItem = Self.encodeItemSegment(itemID)
        let qItem = itemID.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? encItem
        let path = "space/media/\(originMemberID)/\(projectID)/\(encItem)?tier=\(tier)&maxPixel=\(maxPixel)&itemId=\(qItem)"
        let resp = try await rawRequest(path, method: "GET", timeout: 55)
        guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
        return resp.data
    }

    struct MediaTransferRequested: Decodable, Sendable {
        let transferId: String
        let state: String
    }

    func requestMedia(originMemberID: String, projectID: String, itemID: String, tier: String,
                      maxPixel: Int? = nil) async throws -> MediaTransferRequested {
        var body: [String: Any] = ["origin": originMemberID, "projectId": projectID, "itemId": itemID, "tier": tier]
        if let maxPixel { body["maxPixel"] = maxPixel }
        return try await jsonRequest("space/media/request", method: "POST", jsonBody: body, timeout: 20)
    }

    struct TransferStatus: Decodable, Sendable {
        struct Err: Decodable, Sendable {
            let code: String?
            let message: String?
            let volume: String?
        }
        let transferId: String
        let state: String
        let bytes: Int64
        let sha256: String?
        let contentType: String?
        let filename: String?
        let error: Err?
    }

    func waitTransfer(_ tid: String, wait: Int = 25) async throws -> TransferStatus {
        try await jsonRequest("space/transfers/\(tid)/status?wait=\(wait)", method: "GET", timeout: TimeInterval(wait + 15))
    }

    func deleteTransfer(_ tid: String) async {
        _ = try? await rawRequest("space/transfers/\(tid)", method: "DELETE", timeout: 15)
    }

    func failTransfer(_ tid: String, code: String, message: String, volume: String? = nil) async {
        var body: [String: Any] = ["code": code, "message": message]
        if let volume { body["volume"] = volume }
        let raw = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
        _ = try? await rawRequest("space/transfers/\(tid)/fail", method: "POST", body: raw,
                                  headers: ["Content-Type": "application/json"], timeout: 15)
    }

    /// Uploads a buffer or file to a transfer slot. Files > 2 MB automatically use 1-4 MB chunked parts.
    func uploadTransfer(_ tid: String, data: Data, contentType: String = "image/jpeg", filename: String? = nil) async throws {
        var hdrs = ["Content-Type": contentType]
        if let filename, let enc = filename.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            hdrs["X-File-Name"] = enc
        }
        let resp = try await rawRequest("space/transfers/\(tid)", method: "PUT", body: data, headers: hdrs, timeout: 90)
        guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
    }

    func uploadTransferFile(_ tid: String, fileURL: URL, contentType: String, filename: String) async throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let total = (attrs[.size] as? Int64) ?? 0
        guard total > 0 else { throw SpaceError.badResponse }
        if total <= 2 * 1024 * 1024 {
            let data = try Data(contentsOf: fileURL)
            try await uploadTransfer(tid, data: data, contentType: contentType, filename: filename)
            return
        }
        let partSize = total <= 128 * 1024 * 1024 ? 2 * 1024 * 1024 : 4 * 1024 * 1024
        let count = Int((total + Int64(partSize) - 1) / Int64(partSize))
        // Upload chunks with up to 4 concurrent streams and retry per part.
        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            let maxConc = min(4, count)
            func enqueue(_ idx: Int) {
                group.addTask {
                    let off = Int64(idx) * Int64(partSize)
                    let len = Int(min(Int64(partSize), total - off))
                    let fh = try FileHandle(forReadingFrom: fileURL)
                    defer { try? fh.close() }
                    try fh.seek(toOffset: UInt64(off))
                    guard let chunk = try fh.read(upToCount: len), chunk.count == len else {
                        throw SpaceError.badResponse
                    }
                    var lastErr: Error?
                    for attempt in 0..<5 {
                        if attempt > 0 { try await Task.sleep(for: .seconds(Double(min(attempt * 2, 10)))) }
                        do {
                            let r = try await self.rawRequest("space/transfers/\(tid)/parts/\(idx)", method: "PUT",
                                                              body: chunk, headers: ["Content-Type": "application/octet-stream"], timeout: 120)
                            if (200..<300).contains(r.status) { return }
                            lastErr = Self.decodeError(r)
                            if ![429, 502, 503, 504, 520, 521, 522, 523, 524].contains(r.status) || RelayLimit.final(r.data) { throw lastErr! }
                        } catch { lastErr = error }
                    }
                    throw lastErr ?? SpaceError.timeout
                }
            }
            while next < maxConc { enqueue(next); next += 1 }
            for try await _ in group {
                if next < count { enqueue(next); next += 1 }
            }
        }
        let completeBody: [String: Any] = ["parts": count, "bytes": total, "filename": filename, "contentType": contentType]
        let resp = try await rawRequest("space/transfers/\(tid)/complete", method: "POST",
                                        body: try JSONSerialization.data(withJSONObject: completeBody),
                                        headers: ["Content-Type": "application/json"], timeout: 120)
        guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
    }

    func downloadTransferParallel(_ tid: String, totalBytes: Int64, expectedSHA256: String?, to destURL: URL,
                                  concurrency: Int = 4, onProgress: (@Sendable (Int64, Int64) async -> Void)? = nil) async throws {
        try? FileManager.default.removeItem(at: destURL)
        FileManager.default.createFile(atPath: destURL.path, contents: nil)
        let fh = try FileHandle(forWritingTo: destURL)
        defer { try? fh.close() }
        try fh.truncate(atOffset: UInt64(totalBytes))

        let writeLock = NSLock()
        let chunkSize: Int64 = totalBytes <= 1_048_576 ? totalBytes : min(4 * 1024 * 1024, max(512 * 1024, totalBytes / Int64(concurrency * 2)))
        var ranges: [(start: Int64, end: Int64)] = []
        var offset: Int64 = 0
        while offset < totalBytes {
            let end = min(totalBytes - 1, offset + chunkSize - 1)
            ranges.append((offset, end))
            offset = end + 1
        }

        final class Counter: @unchecked Sendable {
            let lock = NSLock()
            var done: Int64 = 0
            func add(_ n: Int64) -> Int64 {
                lock.lock(); done += n; let v = done; lock.unlock(); return v
            }
        }
        let counter = Counter()

        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            let maxConc = min(concurrency, ranges.count)
            func enqueue(_ r: (start: Int64, end: Int64)) {
                group.addTask {
                    let expected = Int(r.end - r.start + 1)
                    var lastErr: Error?
                    for attempt in 0..<5 {
                        if attempt > 0 { try await Task.sleep(for: .seconds(Double(min(attempt * 2, 8)))) }
                        do {
                            let resp = try await self.rawRequest("space/transfers/\(tid)", method: "GET",
                                                                 headers: ["Range": "bytes=\(r.start)-\(r.end)"], timeout: 120)
                            if (resp.status == 206 || (resp.status == 200 && r.start == 0)), resp.data.count == expected {
                                try writeLock.withLock {
                                    try fh.seek(toOffset: UInt64(r.start))
                                    try fh.write(contentsOf: resp.data)
                                }
                                let got = counter.add(Int64(expected))
                                await onProgress?(got, totalBytes)
                                return
                            }
                            lastErr = Self.decodeError(resp)
                            if ![429, 502, 503, 504, 520, 521, 522, 523, 524].contains(resp.status) || RelayLimit.final(resp.data) { throw lastErr! }
                        } catch { lastErr = error }
                    }
                    throw lastErr ?? SpaceError.timeout
                }
            }
            while next < maxConc { enqueue(ranges[next]); next += 1 }
            for try await _ in group {
                if next < ranges.count { enqueue(ranges[next]); next += 1 }
            }
        }
        try fh.synchronize()
        if let expectedSHA256, !expectedSHA256.isEmpty {
            let actual = try Self.sha256File(destURL)
            guard actual == expectedSHA256 else {
                try? FileManager.default.removeItem(at: destURL)
                throw SpaceError.http(500, "下载文件校验不一致，请重试")
            }
        }
    }

    static func sha256File(_ url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var hasher = SHA256()
        while true {
            let chunk = try fh.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Project Mutations

    struct MutateResponse: Decodable, Sendable {
        let ok: Bool
        let revision: Int?
        let error: String?
    }

    func mutateProject(_ pid: String, baseRevision: Int, patch: ProjectPatch) async throws -> MutateResponse {
        struct Payload: Encodable {
            let baseRevision: Int
            let patch: ProjectPatch
        }
        let body = try JSONEncoder().encode(Payload(baseRevision: baseRevision, patch: patch))
        let resp = try await rawRequest("space/projects/\(pid)/mutate", method: "POST", body: body,
                                        headers: ["Content-Type": "application/json"], timeout: 20)
        guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
        return try JSONDecoder().decode(MutateResponse.self, from: resp.data)
    }

    // MARK: - Transient Assets (Watermark PNG / BGM Audio)

    func uploadAsset(sha256: String, data: Data) async throws {
        let resp = try await rawRequest("space/assets/\(sha256)", method: "PUT", body: data,
                                        headers: ["Content-Type": "application/octet-stream"], timeout: 120)
        guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
    }

    func downloadAsset(sha256: String) async throws -> Data {
        let resp = try await rawRequest("space/assets/\(sha256)", method: "GET", timeout: 120)
        guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
        return resp.data
    }

    func deleteAsset(sha256: String) async {
        _ = try? await rawRequest("space/assets/\(sha256)", method: "DELETE", timeout: 15)
    }

    // MARK: - Remote Publish Commands & Space Cross-Publisher Relay

    func createCommand(id: String, origin: String, projectID: String, jobID: String, targetPublisher: String,
                       schedule: String?, recipe: RemotePublishRecipe) async throws {
        let recipeData = try JSONEncoder().encode(recipe)
        let recipeObj = try JSONSerialization.jsonObject(with: recipeData)
        var body: [String: Any] = [
            "id": id, "origin": origin, "projectId": projectID, "jobId": jobID,
            "targetPublisher": targetPublisher, "recipe": recipeObj
        ]
        #if PUBFLOW_TESTING
        body["dry"] = PublisherManifest.requestedDryRun
        #endif
        if let schedule { body["schedule"] = schedule }
        let raw = try JSONSerialization.data(withJSONObject: body)
        let resp = try await rawRequest("space/commands", method: "POST", body: raw,
                                        headers: ["Content-Type": "application/json"], timeout: 20)
        guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
    }

    func getCommand(_ cid: String) async throws -> SpaceCommandStatus {
        try await jsonRequest("space/commands/\(cid)", method: "GET", timeout: 15)
    }

    @discardableResult
    func reportCommand(_ cid: String, state: String, stage: String, progress: Double,
                       localSelf: Bool? = nil, platforms: [String: Any]? = nil, error: String? = nil) async throws -> Bool {
        var body: [String: Any] = ["state": state, "stage": stage, "progress": progress]
        if let localSelf { body["localSelf"] = localSelf }
        if let platforms { body["platforms"] = platforms }
        if let error { body["error"] = error }
        let resp = try await rawRequest("space/commands/\(cid)/report", method: "POST",
                                        body: try JSONSerialization.data(withJSONObject: body),
                                        headers: ["Content-Type": "application/json"], timeout: 15)
        if resp.status == 409 { return true } // cancelled
        guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
        if let obj = try? JSONSerialization.jsonObject(with: resp.data) as? [String: Any],
           obj["cancelRequested"] as? Bool == true {
            return true
        }
        return false
    }

    func cancelCommand(_ cid: String) async throws {
        let resp = try await rawRequest("space/commands/\(cid)", method: "DELETE", timeout: 15)
        guard (200..<300).contains(resp.status) || resp.status == 404 else { throw Self.decodeError(resp) }
    }

    func relayUploadJobFile(targetPublisher: String, jobID: String, name: String, fileURL: URL) async throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let total = (attrs[.size] as? Int64) ?? 0
        let ctype = name.hasSuffix(".mp4") ? "video/mp4" : (name.hasSuffix(".mov") ? "video/quicktime" : "image/jpeg")
        if total <= 2 * 1024 * 1024 {
            let data = try Data(contentsOf: fileURL)
            let resp = try await rawRequest("space/relay/\(targetPublisher)/jobs/\(jobID)/files/\(name)",
                                            method: "PUT", body: data, headers: ["Content-Type": ctype], timeout: 120)
            guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
            return
        }
        let partSize = total <= 128 * 1024 * 1024 ? 2 * 1024 * 1024 : 4 * 1024 * 1024
        let count = Int((total + Int64(partSize) - 1) / Int64(partSize))
        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            let maxConc = min(4, count)
            func enqueue(_ idx: Int) {
                group.addTask {
                    let off = Int64(idx) * Int64(partSize)
                    let len = Int(min(Int64(partSize), total - off))
                    let fh = try FileHandle(forReadingFrom: fileURL)
                    defer { try? fh.close() }
                    try fh.seek(toOffset: UInt64(off))
                    guard let chunk = try fh.read(upToCount: len), chunk.count == len else { throw SpaceError.badResponse }
                    var lastErr: Error?
                    for attempt in 0..<5 {
                        if attempt > 0 { try await Task.sleep(for: .seconds(Double(min(attempt * 2, 10)))) }
                        do {
                            let r = try await self.rawRequest("space/relay/\(targetPublisher)/jobs/\(jobID)/files/\(name)/parts/\(idx)",
                                                              method: "PUT", body: chunk,
                                                              headers: ["Content-Type": "application/octet-stream"], timeout: 120)
                            if (200..<300).contains(r.status) { return }
                            lastErr = Self.decodeError(r)
                            if ![429, 502, 503, 504, 520, 521, 522, 523, 524].contains(r.status) || RelayLimit.final(r.data) { throw lastErr! }
                        } catch { lastErr = error }
                    }
                    throw lastErr ?? SpaceError.timeout
                }
            }
            while next < maxConc { enqueue(next); next += 1 }
            for try await _ in group {
                if next < count { enqueue(next); next += 1 }
            }
        }
        let resp = try await rawRequest("space/relay/\(targetPublisher)/jobs/\(jobID)/files/\(name)/complete",
                                        method: "POST",
                                        body: try JSONSerialization.data(withJSONObject: ["parts": count, "bytes": total]),
                                        headers: ["Content-Type": "application/json"], timeout: 120)
        guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
    }

    func relaySubmitJob(targetPublisher: String, jobID: String, manifest: [String: Any]) async throws {
        let resp = try await rawRequest("space/relay/\(targetPublisher)/jobs/\(jobID)", method: "POST",
                                        body: try JSONSerialization.data(withJSONObject: manifest),
                                        headers: ["Content-Type": "application/json"], timeout: 30)
        guard (200..<300).contains(resp.status) else { throw Self.decodeError(resp) }
    }

    func relayCancelJob(targetPublisher: String, jobID: String) async {
        _ = try? await rawRequest("space/relay/\(targetPublisher)/jobs/\(jobID)", method: "DELETE", timeout: 15)
    }

    func relayJob(targetPublisher: String, jobID: String) async throws -> RelayJob {
        try await jsonRequest("space/relay/\(targetPublisher)/jobs/\(jobID)", method: "GET", timeout: 15)
    }
}

/// TLS server certificate SHA-256 fingerprint pinning delegate for Step-4 direct LAN HTTPS.
final class SpacePinDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    let pin: String
    init(pin: String) { self.pin = pin }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        let der = SecCertificateCopyData(leaf) as Data
        if PairPin.of(der) == pin {
            completionHandler(.useCredential, URLCredential(trust: trust))
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
