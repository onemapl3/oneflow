import CryptoKit
import Darwin
import Foundation
import Network
import Security

/// Step-4 Same-Wi-Fi Direct HTTPS Server for Cross-Device Projects.
/// Serves thumbnails, previews, video proxies, exact originals, and mutations directly over local Wi-Fi
/// using TLS certificate pinning (`HostIdentity`) and the Space's shared 256-bit `lanKey` (Bearer token).
/// Falls back cleanly (no-op) if Keychain TLS identity is unavailable (e.g., unsigned simulator).
@MainActor
final class SpaceLANServer {
    static let shared = SpaceLANServer()

    private(set) var endpoint: SpaceLANEndpoint?
    private var listener: NWListener?
    private var pin: String?
    private var activeConnections: [UUID: NWConnection] = [:]
    private let queue = DispatchQueue(label: "pubflow.space.lan.server", qos: .userInitiated)

    private init() {}

    func startIfPossible() {
        #if DEBUG
        if SpaceSync.disableLANForTesting { return }
        #endif
        guard listener == nil else { return }
        guard let tls = try? HostIdentity.load(),
              let localSec = sec_identity_create(tls.identity),
              let ip = Self.localWiFiIPv4() else {
            return
        }
        let tlsOpts = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tlsOpts.securityProtocolOptions, localSec)
        sec_protocol_options_set_min_tls_protocol_version(tlsOpts.securityProtocolOptions, .TLSv12)
        let params = NWParameters(tls: tlsOpts)
        params.prohibitedInterfaceTypes = [.cellular]
        params.allowLocalEndpointReuse = true

        guard let l = try? NWListener(using: params, on: .any) else { return }
        self.pin = tls.pin
        self.listener = l

        l.stateUpdateHandler = { [weak self, weak l] state in
            MainActor.assumeIsolated {
                guard let self, let l, self.listener === l else { return }
                switch state {
                case .ready:
                    if let port = l.port?.rawValue, let pin = self.pin {
                        self.endpoint = SpaceLANEndpoint(host: ip, port: Int(port), pin: pin)
                        Task { await SpaceOriginService.shared.sendHeartbeat() }
                    }
                case .failed:
                    self.stop()
                default:
                    break
                }
            }
        }
        l.newConnectionHandler = { [weak self, weak l] conn in
            MainActor.assumeIsolated {
                guard let self, let l, self.listener === l else { conn.cancel(); return }
                if self.activeConnections.count >= 24 { conn.cancel(); return }
                let id = UUID()
                self.activeConnections[id] = conn
                self.handleConnection(id: id, conn: conn)
            }
        }
        l.start(queue: .main)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        endpoint = nil
        for c in activeConnections.values { c.cancel() }
        activeConnections.removeAll()
    }

    private func handleConnection(id: UUID, conn: NWConnection) {
        let q = queue
        conn.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                Task { @MainActor in self?.activeConnections.removeValue(forKey: id) }
            } else if case .cancelled = state {
                Task { @MainActor in self?.activeConnections.removeValue(forKey: id) }
            }
        }
        conn.start(queue: q)
        readRequest(id: id, conn: conn, buffer: Data())
    }

    private static let headerDelim = Data("\r\n\r\n".utf8)

    private func readRequest(id: UUID, conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data, !data.isEmpty { buf.append(data) }
            if let split = buf.range(of: Self.headerDelim) {
                let headerData = buf[..<split.lowerBound]
                let bodyStart = buf[split.upperBound...]
                guard let headStr = String(data: headerData, encoding: .utf8) else {
                    self.sendJSON(conn, status: 400, obj: ["error": "bad request"])
                    return
                }
                let lines = headStr.components(separatedBy: "\r\n")
                guard let first = lines.first else {
                    self.sendJSON(conn, status: 400, obj: ["error": "bad request"])
                    return
                }
                let reqParts = first.split(separator: " ")
                guard reqParts.count >= 2 else {
                    self.sendJSON(conn, status: 400, obj: ["error": "bad request"])
                    return
                }
                let method = String(reqParts[0])
                let rawTarget = String(reqParts[1])
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let idx = line.firstIndex(of: ":") {
                        let k = line[..<idx].lowercased()
                        let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                        headers[k] = v
                    }
                }
                let contentLength = Int(headers["content-length"] ?? "0") ?? 0
                if contentLength > 16 * 1024 * 1024 {
                    self.sendJSON(conn, status: 413, obj: ["error": "too large"])
                    return
                }
                let initialBody = Data(bodyStart)
                if initialBody.count >= contentLength {
                    let body = initialBody.prefix(contentLength)
                    Task { @MainActor in
                        await self.dispatch(method: method, rawTarget: rawTarget, headers: headers, body: Data(body), conn: conn)
                    }
                } else {
                    self.readRemainingBody(conn: conn, method: method, rawTarget: rawTarget, headers: headers,
                                           accum: initialBody, expected: contentLength)
                }
                return
            }
            if buf.count > 65536 || isComplete || error != nil {
                conn.cancel()
                Task { @MainActor in self.activeConnections.removeValue(forKey: id) }
                return
            }
            self.readRequest(id: id, conn: conn, buffer: buf)
        }
    }

    private func readRemainingBody(conn: NWConnection, method: String, rawTarget: String, headers: [String: String],
                                   accum: Data, expected: Int) {
        let need = expected - accum.count
        if need <= 0 {
            Task { @MainActor in
                await self.dispatch(method: method, rawTarget: rawTarget, headers: headers, body: Data(accum.prefix(expected)), conn: conn)
            }
            return
        }
        conn.receive(minimumIncompleteLength: 1, maximumLength: min(need, 65536)) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var next = accum
            if let data { next.append(data) }
            if next.count >= expected {
                Task { @MainActor in
                    await self.dispatch(method: method, rawTarget: rawTarget, headers: headers, body: Data(next.prefix(expected)), conn: conn)
                }
                return
            }
            if isComplete || error != nil { conn.cancel(); return }
            self.readRemainingBody(conn: conn, method: method, rawTarget: rawTarget, headers: headers, accum: next, expected: expected)
        }
    }

    private func dispatch(method: String, rawTarget: String, headers: [String: String], body: Data, conn: NWConnection) async {
        // Constant-time verification against shared Space lanKey.
        guard let expectedKey = SpaceSync.shared.lanKey, !expectedKey.isEmpty,
              let auth = headers["authorization"], auth.hasPrefix("Bearer ") else {
            sendJSON(conn, status: 401, obj: ["error": "unauthorized"])
            return
        }
        let provided = String(auth.dropFirst("Bearer ".count)).trimmingCharacters(in: .whitespaces)
        guard Self.constantTimeEqual(provided, expectedKey) else {
            sendJSON(conn, status: 401, obj: ["error": "unauthorized"])
            return
        }

        let comps = URLComponents(string: "https://lan.local" + rawTarget)
        var path = comps?.path ?? rawTarget
        if path.hasPrefix("/api/") { path = String(path.dropFirst(5)) }
        while path.hasSuffix("/") { path.removeLast() }
        let parts = path.split(separator: "/").map { String($0).removingPercentEncoding ?? String($0) }
        var query: [String: String] = [:]
        for item in comps?.queryItems ?? [] { query[item.name] = item.value ?? "" }

        // GET /api/space-lan/health
        if method == "GET" && parts == ["space-lan", "health"] {
            sendJSON(conn, status: 200, obj: ["ok": true])
            return
        }

        // GET /api/space-lan/projects/<pid>/thumbs/<idx>
        if method == "GET", parts.count == 5, parts[0] == "space-lan", parts[1] == "projects", parts[3] == "thumbs",
           let idx = Int(parts[4]) {
            if let blob = await SpaceOriginService.shared.serveLocalThumbBundle(projectID: parts[2], index: idx) {
                sendBinary(conn, status: 200, data: blob, contentType: "application/octet-stream")
            } else {
                sendJSON(conn, status: 404, obj: ["error": "not found"])
            }
            return
        }

        // GET /api/space-lan/projects/<pid>/thumb/<itemId>
        if method == "GET", parts.count >= 5, parts[0] == "space-lan", parts[1] == "projects", parts[3] == "thumb" {
            let itemID = query["itemId"] ?? parts.dropFirst(4).joined(separator: "/")
            if let jpeg = await SpaceOriginService.shared.serveLocalSingleThumb(projectID: parts[2], itemID: itemID) {
                sendBinary(conn, status: 200, data: jpeg, contentType: "image/jpeg")
            } else {
                sendJSON(conn, status: 404, obj: ["error": "not found"])
            }
            return
        }

        // GET /api/space-lan/media/<pid>/<itemId>?tier=preview|zoom|original|video_proxy&maxPixel=...
        if method == "GET", parts.count >= 4, parts[0] == "space-lan", parts[1] == "media" {
            let pid = parts[2]
            let itemID = query["itemId"] ?? parts.dropFirst(3).joined(separator: "/")
            let tier = query["tier"] ?? "preview"
            let maxPixel = Int(query["maxPixel"] ?? "") ?? (tier == "zoom" ? 2800 : 1600)
            switch tier {
            case "preview", "zoom":
                let res = await SpaceOriginService.shared.serveLocalPreview(projectID: pid, itemID: itemID, maxPixel: maxPixel)
                switch res {
                case let .success(data):
                    sendBinary(conn, status: 200, data: data, contentType: "image/jpeg")
                case let .failure(err):
                    let code = err.code == "volume_unmounted" ? 409 : 404
                    var obj: [String: Any] = ["error": err.code, "message": err.message]
                    if let v = err.volume { obj["volume"] = v }
                    sendJSON(conn, status: code, obj: obj)
                }
            case "video_proxy":
                let res = await SpaceOriginService.shared.serveLocalVideoProxy(projectID: pid, itemID: itemID)
                switch res {
                case let .success(url):
                    sendFile(conn, fileURL: url, contentType: "video/mp4", filename: "proxy.mp4", deleteAfter: false)
                case let .failure(err):
                    let code = err.code == "volume_unmounted" ? 409 : 404
                    sendJSON(conn, status: code, obj: ["error": err.code, "message": err.message])
                }
            case "original":
                let res = await SpaceOriginService.shared.serveLocalOriginalFile(projectID: pid, itemID: itemID)
                switch res {
                case let .success(handle):
                    sendFile(conn, fileURL: handle.url, contentType: handle.contentType,
                             filename: handle.filename, deleteAfter: handle.isTemp)
                case let .failure(err):
                    let code = err.code == "volume_unmounted" ? 409 : 404
                    var obj: [String: Any] = ["error": err.code, "message": err.message]
                    if let v = err.volume { obj["volume"] = v }
                    sendJSON(conn, status: code, obj: obj)
                }
            default:
                sendJSON(conn, status: 400, obj: ["error": "bad tier"])
            }
            return
        }

        // POST /api/space/projects/<pid>/mutate (or /api/space-lan/projects/<pid>/mutate)
        if method == "POST", parts.count == 4, (parts[0] == "space" || parts[0] == "space-lan"),
           parts[1] == "projects", parts[3] == "mutate" {
            struct MutateBody: Decodable { let baseRevision: Int?; let patch: ProjectPatch }
            guard let decoded = try? JSONDecoder().decode(MutateBody.self, from: body) else {
                sendJSON(conn, status: 400, obj: ["error": "bad body"])
                return
            }
            let reply = await SpaceOriginService.shared.applyRemoteMutation(projectID: parts[2], patch: decoded.patch)
            sendJSON(conn, status: 200, obj: reply)
            return
        }

        sendJSON(conn, status: 404, obj: ["error": "not found"])
    }

    // MARK: - HTTP Response Writers

    private nonisolated func sendJSON(_ conn: NWConnection, status: Int, obj: [String: Any]) {
        let payload = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        sendBinary(conn, status: status, data: payload, contentType: "application/json")
    }

    private nonisolated func sendBinary(_ conn: NWConnection, status: Int, data: Data, contentType: String, extraHeaders: [String: String] = [:]) {
        let reason = HTTPURLResponse.localizedString(forStatusCode: status)
        var head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(data.count)\r\nCache-Control: no-store\r\nConnection: close\r\n"
        for (k, v) in extraHeaders { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        conn.send(content: Data(head.utf8) + data, completion: .contentProcessed { _ in conn.cancel() })
    }

    private nonisolated func sendFile(_ conn: NWConnection, fileURL: URL, contentType: String, filename: String, deleteAfter: Bool) {
        DispatchQueue.global(qos: .userInitiated).async {
            defer { if deleteAfter { try? FileManager.default.removeItem(at: fileURL) } }
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                  let size = attrs[.size] as? Int64, size > 0,
                  let sha = try? SpaceClient.sha256File(fileURL),
                  let fh = try? FileHandle(forReadingFrom: fileURL) else {
                self.sendJSON(conn, status: 404, obj: ["error": "file_missing"])
                return
            }
            defer { try? fh.close() }
            let encName = filename.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? filename
            let head = "HTTP/1.1 200 OK\r\nContent-Type: \(contentType)\r\nContent-Length: \(size)\r\nX-Content-SHA256: \(sha)\r\nX-File-Name: \(encName)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            let sem = DispatchSemaphore(value: 0)
            var sendErr: Error?
            conn.send(content: Data(head.utf8), completion: .contentProcessed { err in sendErr = err; sem.signal() })
            sem.wait()
            if sendErr != nil { conn.cancel(); return }
            while true {
                let chunk = (try? fh.read(upToCount: 512 * 1024)) ?? Data()
                if chunk.isEmpty { break }
                conn.send(content: chunk, completion: .contentProcessed { err in sendErr = err; sem.signal() })
                sem.wait()
                if sendErr != nil { conn.cancel(); return }
            }
            conn.cancel()
        }
    }

    private nonisolated static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8), bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    private nonisolated static func localWiFiIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var fallback: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            defer { ptr = cur.pointee.ifa_next }
            let flags = Int32(cur.pointee.ifa_flags)
            guard (flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING),
                  (flags & IFF_LOOPBACK) == 0,
                  let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            if ip.hasPrefix("169.254.") { continue }
            let name = String(cString: cur.pointee.ifa_name)
            if name == "en0" { return ip }
            if fallback == nil && (name.hasPrefix("en") || name.hasPrefix("bridge")) { fallback = ip }
        }
        return fallback
    }
}
