import Foundation
import CryptoKit

typealias HostJSON = [String: Any]

struct HostFailure: LocalizedError {
    let status: Int
    let message: String
    var errorDescription: String? { message }
    init(_ status: Int, _ message: String) { self.status = status; self.message = message }
}

func hostRandom(_ count: Int) -> Data {
    var random = SystemRandomNumberGenerator()
    return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &random) })
}

private func identifier(_ prefix: String) -> String {
    prefix + hostRandom(8).map { String(format: "%02x", $0) }.joined()
}

private func secret() -> String {
    hostRandom(32).base64EncodedString().replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
}

func hostDigest(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func hostLabel(_ value: String?, fallback: String = "") -> String {
    let trimmed = (value ?? "").components(separatedBy: .controlCharacters).joined()
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? fallback : String(trimmed.prefix(40))
}

struct HostPhone: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    let model: String
    let created: Date
    var lastUsed: Date?
    fileprivate let hash: String
    fileprivate var revoked = false

    /// The SHA-256 of this phone's token (never the token): what the 自建服务器 is given so this same pairing works there too
    /// (`RelayPhones.mirror`).
    var tokenDigest: String { hash }
}

struct HostPairing: Identifiable, Equatable, Codable {
    let id: String
    // Displayed during the issuing session. Across restarts the code can still be claimed using its digest.
    var code = ""
    fileprivate var codeHash: String
    var expires: Date
    var state = "waiting"
    var phoneName: String?
    var phoneModel: String?
    var check: String?
    fileprivate var pollHash: String?
    fileprivate var phoneID: String?
    enum CodingKeys: String, CodingKey {
        case id, codeHash, expires, state, phoneName, phoneModel, check, pollHash, phoneID
    }
}

/// All mutations are serialized with job admission on the main actor. Write credentials before acknowledging them.
@MainActor final class HostRegistry {
    private struct Ledger: Codable {
        var publisher = identifier("p_")
        var phones = [HostPhone]()
        var pairs = [String: HostPairing]()
        var current: String?

        init() {}
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            publisher = try c.decode(String.self, forKey: .publisher)
            phones = try c.decode([HostPhone].self, forKey: .phones)
            pairs = try c.decodeIfPresent([String: HostPairing].self, forKey: .pairs) ?? [:]
            current = try c.decodeIfPresent(String.self, forKey: .current)
        }
    }
    private let file: URL
    private let pin: String
    private var ledger: Ledger
    private var delivery = [String: String]()
    private var misses = [TimeInterval]()
    private var windows = [String: [TimeInterval]]()
    var publisher: String { ledger.publisher }
    var pairing: HostPairing? { ledger.current.flatMap { ledger.pairs[$0] } }
    var phones: [HostPhone] { ledger.phones.filter { !$0.revoked } }

    init(root: URL, pin: String) throws {
        self.pin = pin
        file = root.appendingPathComponent("registry.json")
        if FileManager.default.fileExists(atPath: file.path) {
            ledger = try JSONDecoder().decode(Ledger.self, from: Data(contentsOf: file))
        } else {
            ledger = Ledger()
        }
        var next = ledger
        for (id, pair) in next.pairs where pair.state == "approved" {
            Self.expire(id, in: &next)
        }
        try save(next)
        try clean()
    }

    private func save(_ value: Ledger) throws {
        try JSONEncoder().encode(value).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        ledger = value
    }

    private static func expire(_ id: String, in value: inout Ledger) {
        if let did = value.pairs[id]?.phoneID, let i = value.phones.firstIndex(where: { $0.id == did }) {
            value.phones[i].revoked = true
        }
        value.pairs[id]?.state = "expired"
    }

    func clean() throws {
        let now = Date()
        var next = ledger
        let expired = next.pairs.values.filter {
            $0.expires <= now && ["waiting", "pending", "approved"].contains($0.state)
        }
        for p in expired { Self.expire(p.id, in: &next) }
        for i in next.phones.indices where next.phones[i].lastUsed == nil && now.timeIntervalSince(next.phones[i].created) >= 86400 {
            next.phones[i].revoked = true
        }
        if !expired.isEmpty || next.phones != ledger.phones {
            try save(next)
            for p in expired { delivery[p.id] = nil }
        }
        let uptime = ProcessInfo.processInfo.systemUptime
        windows = windows.filter { uptime - ($0.value.last ?? 0) < 60 }
    }

    func issue() throws -> HostPairing {
        var next = ledger
        for (id, pair) in next.pairs where ["pending", "waiting"].contains(pair.state) {
            next.pairs[id]?.state = "expired"
        }
        var code: String
        var hash: String
        repeat {
            let head = String((0..<4).map { _ in PairCode.ordered.randomElement()! })
            code = head + PairPin.commitment(head: head, pin: pin)
            hash = hostDigest(Data(code.utf8))
        } while next.pairs.values.contains { $0.codeHash == hash }
        let p = HostPairing(id: identifier("pr_"), code: code, codeHash: hash, expires: Date().addingTimeInterval(600))
        next.pairs[p.id] = p
        next.current = p.id
        try save(next)
        return p
    }

    func limit(source: String, claim: Bool) throws {
        let key = (claim ? "c" : "r") + source
        let t = ProcessInfo.processInfo.systemUptime
        var window = (windows[key] ?? []).filter { t - $0 < 60 }
        guard window.count < (claim ? 5 : 120) else { throw HostFailure(429, "rate limited") }
        window.append(t)
        windows[key] = window
    }

    func claim(_ body: HostJSON, name: String) throws -> HostJSON {
        let code = (body["code"] as? String ?? "").uppercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: " ", with: "")
        var next = ledger
        guard var p = pairing, p.state == "waiting", hostDigest(Data(code.utf8)) == p.codeHash else {
            let t = ProcessInfo.processInfo.systemUptime
            misses = Array(misses.filter { t - $0 < 600 }.suffix(29)) + [t]
            if misses.count == 30, let current = next.current, next.pairs[current]?.state == "waiting" {
                next.pairs[current]?.state = "expired"
                try save(next)
            }
            throw HostFailure(404, "bad code")
        }
        let phone = body["phone"] as? HostJSON
        let poll = secret()
        p.pollHash = hostDigest(Data(poll.utf8))
        p.phoneName = hostLabel(phone?["name"] as? String, fallback: "iPhone")
        p.phoneModel = hostLabel(phone?["model"] as? String)
        p.check = PairPin.check(code: code, pin: pin)
        p.state = "pending"
        next.pairs[p.id] = p
        try save(next)
        return ["id": p.id, "poll": poll, "check": p.check!, "expires": p.expires.timeIntervalSince1970,
                "publisher": ["name": name]]
    }

    func decide(approve: Bool) throws {
        try clean()
        guard var p = pairing, p.state == "pending" else { throw HostFailure(409, "not pending") }
        var next = ledger
        var prepared: String?
        if approve {
            let token = "pfd_" + secret()
            let phone = HostPhone(id: identifier("d_"), name: p.phoneName!, model: p.phoneModel ?? "", created: Date(),
                                  hash: hostDigest(Data(token.utf8)))
            next.phones.append(phone)
            p.state = "approved"
            prepared = token
            p.phoneID = phone.id
            p.expires = Date().addingTimeInterval(600)
        } else {
            p.state = "denied"
        }
        next.pairs[p.id] = p
        try save(next)
        delivery[p.id] = prepared
    }

    func result(id: String, poll: String?, name: String) throws -> HostJSON {
        guard var p = ledger.pairs[id], let poll, p.pollHash == hostDigest(Data(poll.utf8)) else { throw HostFailure(404, "not found") }
        var reply: HostJSON = ["state": p.state]
        if p.state == "approved", let token = delivery[id], let did = p.phoneID {
            var next = ledger
            p.state = "done"
            next.pairs[id] = p
            try save(next)
            reply["token"] = token
            reply["device"] = ["id": did, "name": p.phoneName!]
            reply["publisher"] = ["id": publisher, "name": name]
            delivery[id] = nil
        }
        return reply
    }

    func authenticate(_ header: String?) throws -> String? {
        guard let header, header.hasPrefix("Bearer ") else { return nil }
        let hash = hostDigest(Data(header.dropFirst(7).trimmingCharacters(in: .whitespaces).utf8))
        guard let i = ledger.phones.firstIndex(where: { $0.hash == hash }) else { return nil }
        let phone = ledger.phones[i]
        if phone.revoked { throw HostFailure(401, "revoked") }
        if phone.lastUsed == nil && Date().timeIntervalSince(phone.created) >= 86400 {
            try revoke(phone.id)
            throw HostFailure(401, "revoked")
        }
        if phone.lastUsed.map({ Date().timeIntervalSince($0) >= 300 }) ?? true {
            var next = ledger
            next.phones[i].lastUsed = Date()
            try save(next)
        }
        return phone.id
    }

    func revoke(_ id: String) throws {
        guard let i = ledger.phones.firstIndex(where: { $0.id == id && !$0.revoked }) else { throw HostFailure(404, "not found") }
        var next = ledger
        next.phones[i].revoked = true
        let pending = next.pairs.values.filter { $0.phoneID == id && $0.state == "approved" }
        for p in pending { next.pairs[p.id]?.state = "expired" }
        try save(next)
        for p in pending { delivery[p.id] = nil }
    }
}
