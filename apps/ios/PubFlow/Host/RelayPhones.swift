import Foundation

/// One Keychain item per relay publisher. Moving a binding to pending removes its
/// secret in the same write that retains the remote device ID for DELETE.
@MainActor final class RelayPhones {
    struct Credential: Codable {
        struct Device: Codable { let id: String }
        let device: Device
        let token: String
    }

    private struct Ledger: Codable {
        var bindings = [String: Credential]()
        var pending = Set<String>()
        var mirrors = [String: String]()

        init() {}

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            bindings = try c.decodeIfPresent([String: Credential].self, forKey: .bindings) ?? [:]
            pending = try c.decodeIfPresent(Set<String>.self, forKey: .pending) ?? []
            mirrors = try c.decodeIfPresent([String: String].self, forKey: .mirrors) ?? [:]
        }
    }

    private let api: RelayWorkerAPI
    private let key: RelayKeychain
    private var issuing = [String: Task<Credential, Error>]()
    private var deleting = Set<String>()
    var identity: RelayIdentity { api.identity }

    init(api: RelayWorkerAPI) {
        self.api = api
        key = RelayKeychain(service: "relay-phones", account: api.identity.relay.absoluteString + "|" + api.identity.publisher)
    }

    private func read() throws -> Ledger {
        guard let data = try key.read() else { return Ledger() }
        return try JSONDecoder().decode(Ledger.self, from: data)
    }

    private func save(_ value: Ledger) throws {
        try key.write(JSONEncoder().encode(value))
    }

    func credential(for phone: HostPhone) async throws -> Credential {
        do {
            if let cached = try read().bindings[phone.id] { return cached }
            if let pending = issuing[phone.id] { return try await pending.value }
            let task = Task {
                defer { issuing[phone.id] = nil }
                let data = try await api.data("devices/local", post: ["name": phone.name])
                let value = try JSONDecoder().decode(Credential.self, from: data)
                guard value.token.hasPrefix("pfd_"),
                      value.device.id.range(of: #"\Ad_[a-f0-9]{16}\z"#, options: .regularExpression) != nil
                else { throw HostFailure(503, "手机身份无效") }
                do {
                    var ledger = try read()
                    ledger.bindings[phone.id] = value
                    try save(ledger)
                } catch {
                    // This credential was never handed to a phone.
                    try await api.revoke(device: value.device.id)
                    throw error
                }
                return value
            }
            issuing[phone.id] = task
            return try await task.value
        } catch { throw HostFailure(503, "暂时连不上，稍后再试") }
    }

    private var mirroring = false
    /// The server does not take a phone's own pairing (a server of before): not asked again this run.
    private var serverOfBefore = false

    func mirror(_ phones: [HostPhone]) {
        guard !mirroring, !serverOfBefore, let ledger = try? read() else { return }
        let todo = phones.filter { ledger.mirrors[$0.id] == nil }
        guard !todo.isEmpty else { return }
        mirroring = true
        Task {
            defer { mirroring = false }
            struct Answer: Decodable {
                struct Device: Decodable { let id: String }
                let device: Device
                let hashed: Bool?
            }
            for phone in todo {
                guard let data = try? await api.data("devices/local", post: ["name": phone.name, "hash": phone.tokenDigest]),
                      let a = try? JSONDecoder().decode(Answer.self, from: data) else { continue }
                guard a.hashed == true else {
                    // A server of before made a device with a token of its own, which nobody holds.
                    serverOfBefore = true
                    try? await api.revoke(device: a.device.id)
                    return
                }
                guard var next = try? read() else { return }
                next.mirrors[phone.id] = a.device.id
                try? save(next)
            }
        }
    }

    /// LAN revocation is durable in HostRegistry first. Reconciliation on start and
    /// heartbeat also covers termination between that write and updating the Keychain.
    func reconcile(active: Set<String>?) throws {
        var ledger = try read()
        let retired = active.map { ids in ledger.bindings.keys.filter { !ids.contains($0) } } ?? []
        for phone in retired {
            if let value = ledger.bindings.removeValue(forKey: phone) {
                ledger.pending.insert(value.device.id)
            }
        }
        // A phone no longer paired here cannot use that pairing on the server either.
        let unmirrored = active.map { ids in ledger.mirrors.keys.filter { !ids.contains($0) } } ?? []
        for phone in unmirrored {
            if let id = ledger.mirrors.removeValue(forKey: phone) { ledger.pending.insert(id) }
        }
        if !retired.isEmpty || !unmirrored.isEmpty { try save(ledger) }
        for id in ledger.pending where deleting.insert(id).inserted {
            Task {
                defer { deleting.remove(id) }
                do {
                    try await api.revoke(device: id)
                    var current = try read()
                    current.pending.remove(id)
                    try save(current)
                } catch {
                    // Retain the ID until the relay confirms removal (including already gone).
                }
            }
        }
    }
}
