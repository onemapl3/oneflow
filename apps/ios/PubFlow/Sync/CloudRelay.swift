import Foundation

struct CloudRelay: Sendable {
    /// The relay's id for the 发布机 (`PairedPublisher.publisher`): the name of its record in iCloud.
    let publisher: String
    /// The 发布机's name, for what a job through iCloud says of who has taken it.
    var name = "发布机"
    let box: CloudMailbox

    /// What a mailbox error means to the person.
    static func relayError(_ e: Error) -> Error {
        guard let m = e as? MailboxError else { return e }
        switch m {
        case .full: return RelayError.cloud(.full)
        case .account(let a): return RelayError.cloud(a == .noAccount ? .noAccount : a == .restricted ? .restricted : .unavailable)
        case .network: return RelayError.unreachable
        case .exists: return RelayError.http(409, "exists")
        case .other(let why): return RelayError.http(502, why)
        }
    }

    // MARK: files

    /// What was put in iCloud for each job this run, so `submit` can say which files (and how many chunks of each) the job has.
    actor Uploads {
        static let shared = Uploads()
        struct File: Codable, Equatable, Sendable { var n: String; var c: Int; var s: Int }
        private var files: [String: [String: File]] = [:]
        func add(_ job: String, _ f: File) { files[job, default: [:]][f.n] = f }
        func list(_ job: String) -> [File] { (files[job] ?? [:]).values.sorted { $0.n < $1.n } }
        func forget(_ job: String) { files[job] = nil }
    }

    func upload(job: String, name: String, data: Data) async throws {
        guard CloudChunks.validName(name), CloudChunks.validName(job) else { throw CocoaError(.fileWriteInvalidFileName) }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pf-cloud-\(UUID().uuidString)")
        try data.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try await upload(job: job, name: name, file: tmp)
    }

    /// Puts a file up in pieces of `CloudWire.chunkSize`, each saved on its own and sent again when the network drops.
    func upload(job: String, name: String, file: URL) async throws {
        guard CloudChunks.validName(name), CloudChunks.validName(job) else { throw CocoaError(.fileWriteInvalidFileName) }
        let size = try CloudChunks.size(of: file)
        let count = CloudChunks.count(size: size)
        if count == 1 {
            // Single-chunk files (nearly all photos) can be handed directly to CKAsset without duplicating to a temp file.
            let rec = MailRecord(type: CloudWire.chunkType, id: CloudWire.chunk(job: job, name: name, index: 0), fields: [
                "job": .string(job), "name": .string(name), "index": .int(0), "count": .int(1), "size": .int(size),
                "data": .file(file),
            ])
            do { try await CloudChunks.retry { try await box.put(rec) } }
            catch { throw Self.relayError(error) }
            await Uploads.shared.add(job, Uploads.File(n: name, c: 1, s: size))
            return
        }
        try await CloudChunks.transfer(0..<count) { i in
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(i * CloudWire.chunkSize))
            let piece = try handle.read(upToCount: CloudWire.chunkSize) ?? Data()
            guard piece.count == CloudChunks.length(size: size, index: i) else { throw CocoaError(.fileReadCorruptFile) }
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pf-chunk-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tmp) }
            try piece.write(to: tmp)
            let rec = MailRecord(type: CloudWire.chunkType, id: CloudWire.chunk(job: job, name: name, index: i), fields: [
                "job": .string(job), "name": .string(name), "index": .int(i), "count": .int(count), "size": .int(piece.count),
                "data": .file(tmp),
            ])
            do { try await CloudChunks.retry { try await box.put(rec) } }
            catch { throw Self.relayError(error) }
        }
        await Uploads.shared.add(job, Uploads.File(n: name, c: count, s: size))
    }

    // MARK: job

    /// Creates the job. The same job created again (the answer was lost) is taken as sent; another content under the same
    /// id is refused (409), as the relay does.
    func submit(job: String, manifest: [String: Any]) async throws {
        let body = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys])
        let files = await Uploads.shared.list(job)
        let filesJSON = String(decoding: try JSONEncoder().encode(files), as: UTF8.self)
        let digest = CloudWire.digest(body)
        let rec = MailRecord(type: CloudWire.jobType, id: CloudWire.job(job), fields: [
            "publisher": .string(publisher), "state": .string("submitted"), "manifest": .string(String(decoding: body, as: UTF8.self)),
            "files": .string(filesJSON), "by": .string(await MainActor.run { PhoneInfo.standard.name }), "submitted": .date(Date()), "digest": .string(digest),
        ])
        var attempt = 0
        while true {
            do {
                try await box.create(rec)
                await Uploads.shared.forget(job)
                return
            } catch MailboxError.exists {
                guard let there = try? await box.peek(CloudWire.job(job)) else { throw RelayError.uncertain }
                guard there.string("digest") == digest, there.string("state") != "cancelled" else { throw RelayError.http(409, "job already submitted") }
                await Uploads.shared.forget(job)
                return
            } catch MailboxError.network {
                // Created or not, nobody knows: created again it is either made or found to be there.
                guard attempt < 2 else { throw RelayError.uncertain }
                attempt += 1
                do { try await Task.sleep(for: .seconds(attempt == 1 ? 2 : 6)) } catch { throw RelayError.uncertain }
            } catch let e as MailboxError {
                throw Self.relayError(e)
            }
        }
    }

    /// Takes the job back while nobody has taken it: the change loses to a take (and the take to this), so one of the two
    /// happens, never both. Once the 发布机 has it, 409 (it asks its own queue whether it started; `StatusSync` shows how it ends).
    func cancel(job: String) async throws {
        do {
            let result = try await box.update(CloudWire.job(job)) { r in
                guard r.string("claimedBy") == nil, r.string("state") != "cancelled" else { return false }
                r.fields["state"] = .string("cancelled")
                return true
            }
            guard let result else { return }
            if result.string("state") == "cancelled" { return }
            throw RelayError.http(409, "already taken")
        } catch { throw Self.relayError(error) }
    }

    /// The job as the relay would say it: the 发布机's own account when it has written one, else "queued".
    func job(_ id: String) async throws -> RelayJob {
        do {
            if let s = try await box.peek(CloudWire.status(id)), let text = s.string("json"),
               let job = try? JSONDecoder().decode(RelayJob.self, from: Data(text.utf8)) { return job }
            guard let rec = try await box.peek(CloudWire.job(id)) else { throw RelayError.http(404, "no such job") }
            let keys = Self.platformKeys(rec)
            if rec.string("state") == "cancelled" {
                return RelayJob(id: id, state: "cancelled", platforms: keys.reduce(into: [:]) { $0[$1] = RelayPlatform(state: "failed", message: "已撤回", url: nil) })
            }
            if rec.string("claimedBy") == nil, await Self.gaveUp(rec, publisher: publisher, box: box) {
                // Nobody took it in half an hour and the 发布机 is not there: taken back, so it can never go out later.
                let ok = (try? await box.update(CloudWire.job(id)) { r in
                    guard r.string("claimedBy") == nil, r.string("state") != "cancelled" else { return false }
                    r.fields["state"] = .string("cancelled")
                    return true
                })??.string("state") == "cancelled"
                if ok {
                    let why = RouteFailure.noShow(way: .icloud, name: name, waited: CloudWire.unclaimedGivesUp)
                    return RelayJob(id: id, state: "failed", platforms: keys.reduce(into: [:]) { $0[$1] = RelayPlatform(state: "failed", message: why, url: nil) })
                }
            }
            // Put in iCloud, and not given an account by the 发布机 yet: waiting for it to come (said, with how long), or taken
            // from iCloud and not yet in its own queue.
            let said: String
            if rec.string("claimedBy") != nil {
                said = "「\(name)」已从 iCloud 领到，正在交给它的发布队列"
            } else {
                let waited = Int(Date().timeIntervalSince(rec.date("submitted") ?? Date()) / 60)
                said = "已放进 iCloud，等「\(name)」来领取" + (waited >= 2 ? "（已等 \(waited) 分钟）" : "")
            }
            return RelayJob(id: id, state: "queued", platforms: keys.reduce(into: [:]) { $0[$1] = RelayPlatform(state: "queued", message: said, url: nil) })
        } catch { throw Self.relayError(error) }
    }

    private static func platformKeys(_ rec: MailRecord) -> [String] {
        guard let text = rec.string("manifest"), let m = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let p = m["platforms"] as? [String: Any] else { return [] }
        return p.keys.sorted()
    }

    /// The job was due at least `unclaimedGivesUp` ago, and the 发布机 has not been heard from for that long either.
    private static func gaveUp(_ rec: MailRecord, publisher: String, box: CloudMailbox) async -> Bool {
        var due = rec.date("submitted") ?? Date()
        if let text = rec.string("manifest"), let m = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
           let s = m["schedule"] as? String, let d = ISO8601DateFormatter().date(from: s) { due = max(due, d) }
        guard Date().timeIntervalSince(due) > CloudWire.unclaimedGivesUp else { return false }
        let seen = (try? await box.peek(CloudWire.beat(publisher)))??.modified
        guard let seen else { return true }
        return Date().timeIntervalSince(max(due, seen)) > CloudWire.unclaimedGivesUp
    }

    // MARK: the 发布机

    func worker() async throws -> RelayWorker {
        do {
            guard let r = try await box.peek(CloudWire.beat(publisher)) else {
                return RelayWorker(online: false, name: nil)
            }
            return Self.worker(from: r)
        } catch { throw Self.relayError(error) }
    }

    static func worker(from r: MailRecord) -> RelayWorker {
        let seen = r.modified
        let online = (r.int("online") ?? 1) == 1 && seen.map { Date().timeIntervalSince($0) < CloudWire.onlineWithin } == true
        func json<T>(_ key: String, _: T.Type) -> T? {
            guard let t = r.string(key), let v = try? JSONSerialization.jsonObject(with: Data(t.utf8)) else { return nil }
            return v as? T
        }
        let logins = (json("logins", [String: Bool].self))
        let accounts = r.string("accounts").flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONDecoder().decode([String: RelayAccount].self, from: $0) }
        var w = RelayWorker(online: online, name: r.string("name"), logins: logins, lastSeen: seen, busy: (r.int("busy") ?? 0) == 1,
                            doing: (r.string("doing")).flatMap { try? JSONDecoder().decode(RelayDoing.self, from: Data($0.utf8)) },
                            loginsChecked: r.date("loginsChecked"), attention: r.string("attention"), instances: 1,
                            can: json("can", [String].self), accounts: accounts?.filter { !$0.key.contains("/") })
        // Accounts added beside the 发布机's own come as "<platform>/<id>" (`RelaySink.beat`): a 发布机 that has them takes a
        // post naming its account.
        if let all = accounts, all.keys.contains(where: { $0.contains("/") }) {
            var by: [String: [RelayAccount]] = [:]
            for (k, a) in all.sorted(by: { $0.key < $1.key }) {
                let parts = k.split(separator: "/", maxSplits: 1).map(String.init)
                var a = a
                a.id = parts.count > 1 ? parts[1] : RelayAccount.main
                if parts.count > 1 { by[parts[0], default: []].append(a) } else { by[parts[0], default: []].insert(a, at: 0) }
            }
            w.platformAccounts = by
            w.capabilities = ["account"]
        }
        let more = (w.can ?? []).filter { ["nativeSchedule", "wxNativeSchedule", "account"].contains($0) && !(w.capabilities ?? []).contains($0) }
        if !more.isEmpty { w.capabilities = (w.capabilities ?? []) + more }
        w.uses = r.string("uses").flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) }
        w.login = r.string("login").flatMap { try? JSONDecoder().decode(RelayLoginNow.self, from: Data($0.utf8)) }
        w.switching = r.string("switching").flatMap { try? JSONDecoder().decode(RelaySwitch.self, from: Data($0.utf8)) }
        return w
    }

    /// A platform account's avatar, from the beat the Mac's OneFlow wrote.
    func avatar(_ platform: String, account: String? = nil) async throws -> Data {
        let key = account.map { $0 == RelayAccount.main ? platform : platform + "/" + $0 } ?? platform
        do {
            guard let r = try await box.peek(CloudWire.beat(publisher)),
                  let t = r.string("avatars"), let obj = (try? JSONSerialization.jsonObject(with: Data(t.utf8))) as? [String: String],
                  let b = obj[key], let d = Data(base64Encoded: b) else { throw RelayError.http(404, "") }
            return d
        } catch let e as RelayError { throw e } catch { throw Self.relayError(error) }
    }


    /// 在用: as `Relay.use`.
    func use(_ platform: String, account: String, kinds: [String]) async throws {
        try await request("use-" + platform, ["op": "use", "platform": platform, "account": account, "kinds": kinds])
    }

    /// Starts (or joins) a login on the 发布机: the id is this request's, followed with `login`.
    func startLogin(_ platform: String, account: String?) async throws -> String {
        let rid = "\(Int(Date().timeIntervalSince1970))-" + UUID().uuidString.prefix(8).lowercased()
        try await request("login", ["op": "login", "rid": rid, "platform": platform, "account": account ?? RelayAccount.main])
        return rid
    }

    /// The login as the Mac last wrote it; until it has, waiting for it to take the request (and how long).
    func login(_ rid: String) async throws -> RelayLogin {
        if let o = try await loginRecord(rid) {
            var l = RelayLogin(state: o["state"] as? String ?? "starting", message: o["message"] as? String, qr: o["qr"] != nil,
                               updated: (o["updated"] as? Double).map { Date(timeIntervalSince1970: $0) })
            l.account = o["account"] as? String
            return l
        }
        let asked = Double(rid.prefix { $0 != "-" }).map { Date(timeIntervalSince1970: $0) } ?? Date()
        let waited = Date().timeIntervalSince(asked)
        if waited > 180 {
            return RelayLogin(state: "failed", message: "「\(name)」三分钟没有回应。请确认它开着 OneFlow 并已联网，再重新开始。")
        }
        return RelayLogin(state: "starting", message: "已放进 iCloud，等「\(name)」来打开登录页" + (waited >= 60 ? "（已等 \(Int(waited)) 秒）" : ""))
    }

    func loginQR(_ rid: String) async throws -> Data {
        guard let b = try await loginRecord(rid)?["qr"] as? String, let d = Data(base64Encoded: b) else { throw RelayError.http(404, "") }
        return d
    }

    func cancelLogin(_ rid: String) async throws {
        try await request("login", ["op": "cancel", "of": rid])
    }

    private func loginRecord(_ rid: String) async throws -> [String: Any]? {
        do {
            guard let r = try await box.peek(CloudWire.loginStatus(publisher)), let t = r.string("json"),
                  let o = (try? JSONSerialization.jsonObject(with: Data(t.utf8))) as? [String: Any], o["rid"] as? String == rid else { return nil }
            return o
        } catch { throw Self.relayError(error) }
    }

    private func request(_ what: String, _ body: [String: Any]) async throws {
        var o = body
        if o["rid"] == nil { o["rid"] = UUID().uuidString.lowercased() }
        let json = String(decoding: try JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]), as: UTF8.self)
        do {
            try await box.put(MailRecord(type: CloudWire.requestType, id: CloudWire.request(publisher) + "-" + what,
                                         fields: ["publisher": .string(publisher), "json": .string(json), "at": .date(Date())]))
        } catch { throw Self.relayError(error) }
    }

    /// 切换 on a device 发布机: a request it reads on its next look; `asked` keeps an old one from running again later.
    func switchAccount(_ platform: String, name: String, number: String?, id: String) async throws {
        var ask: [String: Any] = ["id": id, "platform": platform, "name": name, "asked": Date().timeIntervalSince1970]
        if let number { ask["number"] = number }
        let text = String(decoding: try JSONSerialization.data(withJSONObject: ask), as: UTF8.self)
        do {
            let rec = MailRecord(type: CloudWire.requestType, id: CloudWire.request(publisher),
                                 fields: ["publisher": .string(publisher), "switchAccount": .string(text)])
            try await box.put(rec)
        } catch { throw Self.relayError(error) }
    }

    /// 重新检查: a request the 发布机 reads on its next look. At most one a minute, as with the relay.
    func checkLogins(saved: Bool = false) async throws {
        do {
            let id = CloudWire.request(publisher)
            var fields: [String: MailValue] = ["publisher": .string(publisher), "checkLogins": .date(Date())]
            if saved { fields["readSaved"] = .date(Date()) }
            let rec = MailRecord(type: CloudWire.requestType, id: id, fields: fields)
            try await box.put(rec)
        } catch { throw Self.relayError(error) }
    }
}
