import Foundation
import Network

struct HostRequest {
    let method: String
    let parts: [String]
    let authorization: String?
    let length: Int
    let close: Bool
    let expectsContinue: Bool
    var path: String { parts.joined(separator: "/") }
    var claim: Bool { method == "POST" && path == "pairings/claim" }
    var result: Bool { method == "POST" && parts.count == 3 && parts.first == "pairings" && parts.last == "result" }
    var jobID: String? {
        guard parts.count >= 2, parts[0] == "jobs", HostJobs.validID(parts[1]) else { return nil }
        return parts[1]
    }
    var isManagementRoute: Bool {
        switch method {
        case "GET":
            return path == "devices" || (parts.first == "pairings" && parts.count == 2) ||
                (jobID != nil && parts.count == 4 && parts[2] == "files")
        case "POST":
            return ["pairings", "publishers", "devices/upgrade", "devices/local", "worker/claim",
                    "worker/claim-caption", "worker/heartbeat"].contains(path) ||
                (parts.first == "pairings" && parts.count == 3 && ["approve", "deny"].contains(parts[2])) ||
                (parts.first == "captions" && parts.count == 2) ||
                (jobID != nil && parts.count == 3 && parts[2] == "status")
        case "DELETE": return parts.first == "devices" && parts.count == 2
        default: return false
        }
    }

    var upload: String? {
        guard method == "PUT", jobID != nil, parts.count == 4, parts[2] == "files" else { return nil }
        let name = parts[3]
        return HostJobs.numbered(name, "jpg") || HostJobs.numbered(name, "mov") || name == AlbumMusic.fileName ? name : nil
    }

    init(_ bytes: Data) throws {
        let bad = HostFailure(400, "bad request")
        guard let text = String(data: bytes, encoding: .utf8) else { throw bad }
        let lines = text.components(separatedBy: "\r\n")
        let line = lines[0].split(separator: " ")
        guard line.count == 3, line[2] == "HTTP/1.1" || line[2] == "HTTP/1.0" else { throw bad }
        method = String(line[0])
        let target = line[1].prefix { $0 != "?" }
        var route = String(target)
        while route.hasSuffix("/") { route.removeLast() }
        parts = route.hasPrefix("/api/") ? String(route.dropFirst(5)).components(separatedBy: "/") : []
        var fields = [String: String]()
        for header in lines.dropFirst() {
            guard let colon = header.firstIndex(of: ":") else { throw bad }
            let key = header[..<colon].lowercased()
            guard !key.isEmpty, key.utf8.allSatisfy({ (97...122).contains($0) || $0 == 45 || (48...57).contains($0) }),
                  fields[key] == nil else { throw bad }
            fields[key] = header[header.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let size = fields["content-length"] ?? "0"
        guard fields["transfer-encoding"] == nil, !size.isEmpty, size.utf8.allSatisfy({ (48...57).contains($0) }),
              let length = Int(size) else { throw bad }
        self.length = length
        authorization = fields["authorization"]
        close = fields["connection"]?.lowercased() == "close" || line[2] == "HTTP/1.0"
        expectsContinue = fields["expect"]?.lowercased() == "100-continue"
    }
}

struct HostReply {
    var code: Int
    var json: HostJSON
    init(_ json: HostJSON, code: Int = 200) { self.json = json; self.code = code }
    init(error: Error) {
        let failure = error as? HostFailure ?? HostFailure(500, "storage error")
        self.init(["error": failure.message], code: failure.status)
    }
}

/// One serial queue per TLS connection. At most 64 KiB of an upload is in memory here.
/// The main actor admits each request before any file is created and commits after the final byte.
final class HostPeer: @unchecked Sendable {
    typealias Admit = @MainActor (HostRequest, String) throws -> String?
    typealias Handle = @MainActor (HostRequest, String?, Data, URL?) async throws -> HostReply

    private let connection: NWConnection
    let source: String
    private let queue = DispatchQueue(label: "OneFlow.PublisherHost.connection")
    private let admit: Admit
    private let handle: Handle
    private let ended: () -> Void
    private var timer: DispatchSourceTimer?
    private var deadline = DispatchTime.distantFuture
    private var stopped = false
    private var buffer = Data()
    private var request: HostRequest?
    private var device: String?
    private var remaining = 0
    private var body = Data()
    private var file: FileHandle?
    private var temporary: URL?
    private static let delimiter = Data("\r\n\r\n".utf8)

    init(_ connection: NWConnection, source: String, admit: @escaping Admit, handle: @escaping Handle, ended: @escaping () -> Void) {
        self.connection = connection
        self.source = source
        self.admit = admit
        self.handle = handle
        self.ended = ended
    }

    func start() {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            self.timer = timer
            timer.setEventHandler { [weak self] in self?.finishIfLate() }
            self.arm(10)
            timer.resume()
            self.connection.stateUpdateHandler = { [weak self] state in
                guard let self, !self.stopped else { return }
                switch state {
                case .ready:
                    guard !self.finishIfLate() else { return }
                    self.arm(15)
                    self.read()
                case .failed, .cancelled: self.finish()
                default: break
                }
            }
            self.connection.start(queue: self.queue)
        }
    }
    func cancel() { queue.async { self.finish() } }
    private func arm(_ seconds: Int) {
        deadline = .now() + .seconds(seconds)
        timer?.schedule(deadline: deadline)
    }
    @discardableResult private func finishIfLate() -> Bool {
        if DispatchTime.now() >= deadline { finish() }
        return stopped
    }
    private func finish() {
        guard !stopped else { return }
        stopped = true
        timer?.cancel()
        timer = nil
        connection.cancel()
        cleanup()
        ended()
    }
    private func cleanup() {
        try? file?.close()
        file = nil
        if let temporary { try? FileManager.default.removeItem(at: temporary) }
        temporary = nil
    }

    private func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self, !self.finishIfLate() else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                self.consume()
            } else if complete || error != nil {
                self.finish()
            } else { self.read() }
        }
    }

    private func consume() {
        do {
            if request == nil {
                guard let split = buffer.range(of: Self.delimiter) else {
                    guard buffer.count <= 65536 else { throw HostFailure(400, "headers too large") }
                    read()
                    return
                }
                guard split.lowerBound - buffer.startIndex <= 65536 else { throw HostFailure(400, "headers too large") }
                let head = try HostRequest(buffer[..<split.lowerBound])
                buffer.removeSubrange(buffer.startIndex..<split.upperBound)
                device = try DispatchQueue.main.sync { try admit(head, source) }
                guard !finishIfLate() else { return }
                request = head
                remaining = head.length
                arm(device == nil ? 15 : 120)
                if head.upload != nil {
                    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw HostFailure(500, "storage error") }
                    temporary = url
                    file = try FileHandle(forWritingTo: url)
                }
                if head.expectsContinue && remaining > 0 {
                    connection.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .idempotent)
                }
            }
            guard let request else { return }
            let chunk = buffer.prefix(remaining)
            if !chunk.isEmpty {
                if let file {
                    if body.count < 12 { body.append(chunk.prefix(12 - body.count)) }
                    try file.write(contentsOf: chunk)
                } else { body.append(chunk) }
                remaining -= chunk.count
                buffer.removeFirst(chunk.count)
                if device != nil { arm(120) }
            }
            if remaining > 0 { read(); return }
            try file?.close()
            file = nil
            Task { @MainActor [device, body, temporary, deadline] in
                do {
                    guard DispatchTime.now() < deadline else { throw HostFailure(408, "request timeout") }
                    let reply = try await handle(request, device, body, temporary)
                    queue.async { if !self.stopped { self.send(reply, close: request.close) } }
                } catch {
                    let reply = HostReply(error: error)
                    queue.async { if !self.stopped { self.send(reply, close: true) } }
                }
            }
        } catch {
            send(HostReply(error: error), close: true)
        }
    }

    private func send(_ reply: HostReply, close: Bool) {
        cleanup()
        arm(120)
        let payload = (try? JSONSerialization.data(withJSONObject: reply.json)) ?? Data("{}".utf8)
        let reason = HTTPURLResponse.localizedString(forStatusCode: reply.code)
        let headers = "HTTP/1.1 \(reply.code) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nCache-Control: no-store\r\nConnection: \(close ? "close" : "keep-alive")\r\n\r\n"
        connection.send(content: Data(headers.utf8) + payload, completion: .contentProcessed { [weak self] error in
            guard let self, !self.stopped else { return }
            guard !close, error == nil else { self.finish(); return }
            self.request = nil
            self.device = nil
            self.body = Data()
            self.arm(15)
            if self.buffer.isEmpty { self.read() } else { self.consume() }
        })
    }
}
