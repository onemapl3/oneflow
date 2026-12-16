import Foundation

/// A job taken out of iCloud, ready for the 发布机's own queue.
struct CloudJobIn: Sendable {
    var id: String
    /// The manifest as the phone made it (what the relay takes in `POST jobs/<id>`).
    var manifest: Data
    /// The files of the job, whole again (`01.jpg`, `01.mov`, `video.mp4`, `cover.jpg`), in a folder this call owns.
    var files: [(name: String, url: URL)]
    var by: String
}

enum CloudAccept: Sendable {
    /// In the queue now.
    case taken
    /// The queue had this job already (it came another way, or this one came twice): nothing was added.
    case duplicate
    /// The queue would not take it, and why (shown on the phone).
    case refused(String)
    /// Not now (the queue could not be reached): the inbox tries again on its next look.
    case later
}

/// What a 发布机 says about itself (the relay's `GET worker`).
struct CloudBeat: Sendable {
    var name: String
    var kind: String
    var can: [String] = []
    var online = true
    var busy = false
    var doing: RelayDoing?
    var logins: [String: Bool] = [:]
    var loginsChecked: Date?
    var attention: String?
    /// Who is logged in where, and each one's avatar as a small JPEG (what a Mac's relay knows; none from an iPad).
    var accounts: [String: RelayAccount] = [:]
    var avatars: [String: Data] = [:]
    var uses: [String: String]?
    var login: RelayLoginNow?
    /// A device 发布机's last 切换, as JSON (`RelaySwitch`).
    var switching: String?
}

/// A 发布机's own queue, as the inbox sees it: an iPad's built-in one (`HostCloudSink`), or the relay a Mac's publishing
/// program takes its jobs from (`RelaySink`). The inbox only carries jobs from iCloud into it and its progress back; the
/// queue decides when a job runs and whether it is taken at all. The same job id never gets in twice (`accept` says
/// `.duplicate`), whichever way it came.
protocol CloudSink: Sendable {
    /// The relay's id for this 发布机: the name of its record in iCloud.
    func publisherID() async -> String?
    func beat() async -> CloudBeat?
    func accept(_ job: CloudJobIn) async -> CloudAccept
    func status(_ id: String) async -> RelayJob?
    /// 重新检查 was asked on a phone.
    func checkLogins() async
    func use(_ platform: String, account: String, kinds: [String]) async -> String?
    /// 去登录 or 添加账号 on a phone: the server's id for the login, or why it could not start.
    func startLogin(_ platform: String, account: String) async -> (id: String?, why: String?)
    /// The login as the server has it now, with its QR code; nil when it could not be asked this time.
    func login(_ id: String) async -> (login: RelayLogin, qr: Data?)?
    func cancelLogin(_ id: String) async
    /// 切换 was asked on a phone (the ask as JSON: id, platform, name, number).
    func switchAccount(_ ask: String) async
    /// 刷新 on a phone's 小红书 accounts: the 切换账号 list is read again too.
    func readSaved() async
}

/// A 发布机 that does not log in from a phone through iCloud (an iPad's own queue, for now).
extension CloudSink {
    func use(_ platform: String, account: String, kinds: [String]) async -> String? { "这台发布机还不能经 iCloud 切换账号" }
    func startLogin(_ platform: String, account: String) async -> (id: String?, why: String?) { (nil, "这台发布机还不能经 iCloud 登录") }
    func login(_ id: String) async -> (login: RelayLogin, qr: Data?)? { nil }
    func cancelLogin(_ id: String) async {}
    func switchAccount(_ ask: String) async {}
    func readSaved() async { await checkLogins() }
}

actor CloudInbox {
    private let box: CloudMailbox
    private let sink: CloudSink
    private let kind: String
    private let ledgerURL: URL
    private var ledger: Ledger
    private var task: Task<Void, Never>?
    private var woken = false
    private var ticking = false
    private var lastBeat = Date.distantPast
    private var lastBeatDigest = ""
    private var requestSeen: Date?
    private let pollEvery: TimeInterval
    /// A login asked through iCloud and going on: the request's id, the server's, and what was last written for it.
    private var login: (rid: String, id: String, me: String)?
    private var loginWritten = ""

    /// What this install knows of the jobs it took: kept on disk, so a restart carries on.
    struct Ledger: Codable {
        struct Entry: Codable {
            var seen = Date()
            var imported = false
            var finished: Date?
            var failed = false
            var manifestRemoved: Bool?
            var statusDigest: String?
            var downloadID: UUID?
            var tries = 0
        }
        var instance = UUID().uuidString
        var token: Data?
        var jobs: [String: Entry] = [:]
        var requestSeen: Date?
        var requestsDone: [String]?
    }

    init(box: CloudMailbox, sink: CloudSink, kind: String, folder: URL, publisher: String, pollEvery: TimeInterval = 30) {
        self.box = box
        self.sink = sink
        self.kind = kind
        self.pollEvery = pollEvery
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ledgerName = "cloud-inbox-\(publisher).json"
        ledgerURL = folder.appendingPathComponent(CloudChunks.validName(ledgerName) ? ledgerName : "cloud-inbox-\(CloudWire.digest(Data(publisher.utf8))).json")
        ledger = (try? JSONDecoder().decode(Ledger.self, from: Data(contentsOf: ledgerURL))) ?? Ledger()
    }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            var lastFull = Date.distantPast
            while !Task.isCancelled {
                guard let self else { return }
                if await self.due(lastFull) {
                    await self.tick()
                    lastFull = Date()
                } else if await self.loggingIn {
                    await self.mirrorLogin()
                } else if await self.hasActive {
                    // A job taken and not over: its queue is looked at every few seconds (a local look, or the relay on this
                    // Mac), and iCloud is written only when its account changed.
                    await self.mirrorOnly()
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// A full look at iCloud: asked for (a push, the app in front), or `pollEvery` since the last.
    private func due(_ last: Date) -> Bool {
        if woken { woken = false; return true }
        return Date().timeIntervalSince(last) >= pollEvery
    }

    private var hasActive: Bool { ledger.jobs.values.contains { $0.imported && $0.finished == nil } }

    private func mirrorOnly() async {
        guard !ticking else { return }
        ticking = true
        defer { ticking = false }
        await mirror()
        save()
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    /// Look now (a push came, or the app came to the front).
    func wake() { woken = true }

    private func save() { try? JSONEncoder().encode(ledger).write(to: ledgerURL, options: .atomic) }

    // MARK: one look

    func tick() async {
        guard !ticking else { return }
        ticking = true
        defer { ticking = false }
        guard await box.account() == .available, let me = await sink.publisherID() else { return }
        await beat(me)
        await take(me)
        await work(me)
        await mirror()
        await sweep()
        save()
    }


    private var loggingIn: Bool { login != nil }

    /// 在用 or a login asked on a phone: handed to the 发布机's server once; one older than ten minutes is let go.
    private func request(_ r: MailRecord, _ me: String) async {
        guard let t = r.string("json"), let o = (try? JSONSerialization.jsonObject(with: Data(t.utf8))) as? [String: Any],
              let rid = o["rid"] as? String, let op = o["op"] as? String,
              !(ledger.requestsDone ?? []).contains(rid) else { return }
        ledger.requestsDone = Array(((ledger.requestsDone ?? []) + [rid]).suffix(60))
        if Date().timeIntervalSince(r.date("at") ?? .distantPast) > 600 { return }
        let platform = o["platform"] as? String ?? ""
        switch op {
        case "use":
            _ = await sink.use(platform, account: o["account"] as? String ?? RelayAccount.main, kinds: o["kinds"] as? [String] ?? ["photo", "video"])
            lastBeatDigest = "" // the phone sees 在用 on the next beat, written now
            await beat(me)
        case "login":
            let started = await sink.startLogin(platform, account: o["account"] as? String ?? RelayAccount.main)
            if let id = started.id {
                login = (rid, id, me)
                loginWritten = ""
                await mirrorLogin()
            } else {
                await writeLogin(me, ["rid": rid, "state": "failed", "message": started.why ?? "登录页没能打开，请再试一次",
                                      "updated": Date().timeIntervalSince1970])
            }
        case "cancel":
            if let l = login, l.rid == o["of"] as? String {
                await sink.cancelLogin(l.id)
                await mirrorLogin()
            }
        default: break
        }
    }

    /// The login's progress and QR code, written for the phone whenever they change; done with once it is over.
    private func mirrorLogin() async {
        guard let l = login, let now = await sink.login(l.id) else { return }
        var o: [String: Any] = ["rid": l.rid, "state": now.login.state, "message": now.login.message ?? "",
                                "updated": (now.login.updated ?? Date()).timeIntervalSince1970]
        if let a = now.login.account { o["account"] = a }
        if now.login.state == "qr", let qr = now.qr { o["qr"] = qr.base64EncodedString() }
        if ["done", "failed", "expired"].contains(now.login.state) { login = nil }
        await writeLogin(l.me, o)
    }

    private func writeLogin(_ me: String, _ o: [String: Any]) async {
        guard let d = try? JSONSerialization.data(withJSONObject: o, options: [.sortedKeys]) else { return }
        let json = String(decoding: d, as: UTF8.self)
        guard json != loginWritten else { return }
        do {
            try await box.put(MailRecord(type: CloudWire.statusType, id: CloudWire.loginStatus(me),
                                         fields: ["json": .string(json), "updated": .date(Date())]))
            loginWritten = json
        } catch { /* next look */ }
    }

    /// "I am here", about every 90 seconds and whenever what it says changes; its own zone, so no one is woken by it.
    private func beat(_ me: String) async {
        let now = Date()
        let b = await sink.beat()
        let beat = b ?? CloudBeat(name: "发布机", kind: kind, online: false)
        func json(_ v: Any) -> String { (try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "" }
        func doingJSON(_ d: RelayDoing?) -> String {
            guard let d else { return "" }
            var o: [String: Any] = ["step": d.step]
            if let v = d.job { o["job"] = v }
            if let v = d.dry { o["dry"] = v }
            if let v = d.platform { o["platform"] = v }
            if let v = d.percent { o["percent"] = v }
            return json(o)
        }
        let digest = [beat.name, json(beat.can), "\(beat.online)", "\(beat.busy)", doingJSON(beat.doing), json(beat.logins), beat.attention ?? "",
                      beat.loginsChecked.map { "\($0.timeIntervalSince1970)" } ?? "",
                      json(beat.accounts.mapValues { $0.json }), "\(beat.avatars.mapValues { $0.count })",
                      json(beat.uses ?? [:]), beat.login.map { "\($0)" } ?? "", beat.switching ?? ""].joined(separator: "|")
        guard digest != lastBeatDigest || now.timeIntervalSince(lastBeat) >= CloudWire.beatEvery else { return }
        var f: [String: MailValue] = [
            "name": .string(beat.name), "kind": .string(beat.kind), "can": .string(json(beat.can)), "logins": .string(json(beat.logins)),
            "busy": .int(beat.busy ? 1 : 0), "online": .int(beat.online ? 1 : 0), "instance": .string(ledger.instance),
            "version": .string(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""),
        ]
        if let c = beat.loginsChecked { f["loginsChecked"] = .date(c) }
        f["attention"] = .string(beat.attention ?? "")
        if !beat.accounts.isEmpty { f["accounts"] = .string(json(beat.accounts.mapValues { $0.json })) }
        if !beat.avatars.isEmpty { f["avatars"] = .string(json(beat.avatars.mapValues { $0.base64EncodedString() })) }
        f["doing"] = .string(doingJSON(beat.doing))
        if let u = beat.uses { f["uses"] = .string(json(u)) }
        f["login"] = .string(beat.login.flatMap { try? JSONEncoder().encode($0) }.map { String(decoding: $0, as: UTF8.self) } ?? "")
        if let s = beat.switching { f["switching"] = .string(s) }
        do {
            try await box.put(MailRecord(type: CloudWire.beatType, id: CloudWire.beat(me), fields: f))
            lastBeat = now
            lastBeatDigest = digest
            await reportBeat(me, wrote: f, error: nil)
        } catch {
            /* next look */
            await reportBeat(me, wrote: f, error: error)
        }
    }

    /// What the last write of the beat did, and what iCloud holds for it now (read back the way a phone reads it): kept in
    /// `beat-last.json` beside the ledger, so "the phone shows no avatar" can be traced to the step that lost it.
    private func reportBeat(_ me: String, wrote: [String: MailValue], error: Error?) async {
        func size(_ v: MailValue) -> Int {
            switch v {
            case .string(let s): return s.utf8.count
            default: return 0
            }
        }
        var report: [String: Any] = ["at": ISO8601DateFormatter().string(from: Date()), "id": CloudWire.beat(me),
                                     "wrote": wrote.mapValues(size)]
        if let error { report["putError"] = "\(error)" }
        do {
            if let r = try await box.peek(CloudWire.beat(me)) {
                report["readBack"] = r.fields.mapValues(size)
                report["readBackModified"] = r.modified.map { ISO8601DateFormatter().string(from: $0) } ?? "nil"
            } else { report["readBack"] = "no record" }
        } catch { report["readBackError"] = "\(error)" }
        let url = ledgerURL.deletingLastPathComponent().appendingPathComponent("beat-last.json")
        if let d = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys, .prettyPrinted]) { try? d.write(to: url, options: .atomic) }
    }

    /// Jobs addressed to this 发布机 that are new in iCloud, written down before anything is done with them, so a failed
    /// download is picked up again without asking iCloud for the same change twice.
    private func take(_ me: String) async {
        do {
            let (records, token) = try await box.changes(in: .jobs, since: ledger.token)
            for r in records {
                if r.type == CloudWire.requestType, r.string("publisher") == me, let at = r.date("checkLogins"), at > (ledger.requestSeen ?? .distantPast) {
                    ledger.requestSeen = at
                    if r.date("readSaved") != nil { await sink.readSaved() } else { await sink.checkLogins() }
                }
                if r.type == CloudWire.requestType, r.string("publisher") == me, r.string("json") != nil { await request(r, me) }
                if r.type == CloudWire.requestType, r.string("publisher") == me, let ask = r.string("switchAccount") {
                    await sink.switchAccount(ask)
                }
                guard r.type == CloudWire.jobType, r.string("publisher") == me else { continue }
                let id = String(r.id.dropFirst("job-".count))
                guard CloudChunks.validName(id) else { continue }
                if r.string("state") == "cancelled" {
                    // Taken back by the phone before anyone took it: nothing to do but clear it away.
                    try? await deleteChunks(r, includingJob: true)
                    clearDownloads(id)
                    ledger.jobs[id] = nil
                    continue
                }
                guard r.string("state") == "submitted", ledger.jobs[id] == nil else { continue }
                ledger.jobs[id] = Ledger.Entry()
            }
            ledger.token = token
            save()
        } catch { /* next look */ }
    }

    /// Takes the jobs written down and not yet in the queue.
    private func work(_ me: String) async {
        for (id, e) in ledger.jobs.sorted(by: { $0.value.seen < $1.value.seen }) where !e.imported && e.finished == nil {
            await importJob(id, me)
        }
    }

    private func files(in record: MailRecord) -> [CloudRelay.Uploads.File]? {
        guard let text = record.string("files"),
              let files = try? JSONDecoder().decode([CloudRelay.Uploads.File].self, from: Data(text.utf8)) else { return nil }
        var names = Set<String>()
        for file in files {
            guard CloudChunks.validName(file.n), file.s >= 0, file.c == CloudChunks.count(size: file.s),
                  names.insert(file.n.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))).inserted
            else { return nil }
        }
        return files
    }

    private func deleteChunks(_ rec: MailRecord, includingJob: Bool = false) async throws {
        let job = String(rec.id.dropFirst("job-".count))
        var ids: [String] = []
        for file in files(in: rec) ?? [] {
            for index in 0..<file.c {
                ids.append(CloudWire.chunk(job: job, name: file.n, index: index))
                if ids.count == 100 {
                    try await box.delete(ids)
                    ids.removeAll(keepingCapacity: true)
                }
            }
        }
        if includingJob { ids.append(rec.id) }
        if !ids.isEmpty { try await box.delete(ids) }
    }

    private func downloadFolder(_ uuid: UUID) -> URL {
        ledgerURL.deletingLastPathComponent().appendingPathComponent("cloud-parts-" + uuid.uuidString, isDirectory: true)
    }

    private func clearDownloads(_ id: String) {
        if let uuid = ledger.jobs[id]?.downloadID {
            try? FileManager.default.removeItem(at: downloadFolder(uuid))
            ledger.jobs[id]?.downloadID = nil
        }
    }

    private func download(job: String, files: [CloudRelay.Uploads.File], cache: URL, output: URL) async throws -> [(name: String, url: URL)] {
        // Each index belongs to the manifest order. One window spans file boundaries.
        let chunks = files.indices.lazy.flatMap { file in
            (0..<files[file].c).lazy.map { (file, $0) }
        }
        @Sendable func part(_ file: Int, _ index: Int) -> URL {
            cache.appendingPathComponent("\(file)-\(index)")
        }
        try await CloudChunks.transfer(chunks) { [box] entry in
            let (fileIndex, index) = entry
            let file = files[fileIndex]
            let length = CloudChunks.length(size: file.s, index: index)
            let dest = part(fileIndex, index)
            if (try? CloudChunks.size(of: dest)) == length { return }
            let id = CloudWire.chunk(job: job, name: file.n, index: index)
            try await CloudChunks.retry {
                guard let rec = try await box.fetch(id), let asset = rec.file("data"),
                      rec.int("size") == length, try CloudChunks.size(of: asset) == length else { throw MailboxError.network }
                let data = try Data(contentsOf: asset)
                guard data.count == length else { throw MailboxError.network }
                try data.write(to: dest, options: .atomic)
            }
        }

        return try files.enumerated().map { fileIndex, file in
            let url = output.appendingPathComponent(file.n)
            try Data().write(to: url, options: .withoutOverwriting)
            let handle = try FileHandle(forWritingTo: url)
            do {
                for index in 0..<file.c {
                    try handle.write(contentsOf: Data(contentsOf: part(fileIndex, index)))
                }
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
            guard try CloudChunks.size(of: url) == file.s else { throw MailboxError.network }
            return (file.n, url)
        }
    }

    private func importJob(_ id: String, _ me: String) async {
        guard CloudChunks.validName(id) else {
            clearDownloads(id)
            ledger.jobs[id] = nil
            return
        }
        do {
            // The take: only one 发布机 (or one install of it) gets to write its name on the job, and a job the phone took
            // back first is no longer there to be taken.
            let instance = ledger.instance
            guard let rec = try await box.update(CloudWire.job(id), { r in
                guard r.string("state") == "submitted", r.string("claimedBy") == nil || r.string("claimedBy") == instance else { return false }
                if r.string("claimedBy") == nil {
                    r.fields["claimedBy"] = .string(instance)
                    r.fields["claimedAt"] = .date(Date())
                }
                return true
            }) else {
                clearDownloads(id)
                ledger.jobs[id] = nil
                return
            }
            guard rec.string("claimedBy") == instance, rec.string("state") == "submitted" else {
                clearDownloads(id)
                ledger.jobs[id] = nil
                return
            }
            guard let files = files(in: rec), let manifest = rec.string("manifest") else {
                await refuse(id, rec, "发布稿的内容不完整")
                return
            }
            let uuid = ledger.jobs[id]?.downloadID ?? UUID()
            if ledger.jobs[id]?.downloadID == nil {
                ledger.jobs[id]?.downloadID = uuid
                save()
            }
            // Completed parts survive a later tick or restart. A changed file list gets its own parts.
            let cache = downloadFolder(uuid).appendingPathComponent(CloudWire.digest(Data((rec.string("files") ?? "").utf8)))
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: output) }
            let got = try await download(job: id, files: files, cache: cache, output: output)
            let outcome = await sink.accept(CloudJobIn(id: id, manifest: Data(manifest.utf8), files: got, by: rec.string("by") ?? "iCloud"))
            switch outcome {
            case .taken, .duplicate:
                ledger.jobs[id]?.imported = true
                clearDownloads(id)
                try? await deleteChunks(rec)
            case .refused(let why):
                await refuse(id, rec, why)
            case .later:
                ledger.jobs[id]?.tries += 1
                if (ledger.jobs[id]?.tries ?? 0) > 40 { await refuse(id, rec, "发布机一直没有收下这条发布稿，没发出去，可以重发") }
            }
        } catch {
            // Not now (no network, a chunk not there yet): tried again on the next look; a job that keeps failing is let go.
            ledger.jobs[id]?.tries += 1
            if (ledger.jobs[id]?.tries ?? 0) > 40 { await refuse(id, nil, "从 iCloud 取回发布稿失败，没发出去，可以重发") }
        }
    }

    /// The queue would not take it (or it could not be read): the phone is told, with the reason.
    private func refuse(_ id: String, _ rec: MailRecord?, _ why: String) async {
        let platforms = rec.flatMap { r -> [String]? in
            guard let t = r.string("manifest"), let m = (try? JSONSerialization.jsonObject(with: Data(t.utf8))) as? [String: Any],
                  let p = m["platforms"] as? [String: Any] else { return nil }
            return Array(p.keys)
        } ?? []
        let job = RelayJob(id: id, state: "failed", platforms: platforms.reduce(into: [:]) { $0[$1] = RelayPlatform(state: "failed", message: why, url: nil) })
        guard await writeStatus(id, job) else { return }
        clearDownloads(id)
        if let rec { try? await deleteChunks(rec) }
        ledger.jobs[id]?.finished = Date()
        ledger.jobs[id]?.failed = true
        ledger.jobs[id]?.imported = true
    }

    private func encodeStatus(_ job: RelayJob) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(job)
    }

    @discardableResult
    private func writeStatus(_ id: String, _ job: RelayJob) async -> Bool {
        guard let data = encodeStatus(job) else { return false }
        let text = String(decoding: data, as: UTF8.self)
        let rec = MailRecord(type: CloudWire.statusType, id: CloudWire.status(id), fields: ["json": .string(text), "updated": .date(Date())])
        do {
            try await box.put(rec)
            ledger.jobs[id]?.statusDigest = CloudWire.digest(data)
            return true
        } catch { return false }
    }

    /// The queue's account of each job taken, written to iCloud when it changed.
    private func mirror() async {
        for (id, e) in ledger.jobs where e.imported && e.finished == nil {
            guard let job = await sink.status(id), let data = encodeStatus(job) else { continue }
            if CloudWire.digest(data) != e.statusDigest, !(await writeStatus(id, job)) { continue }
            if ["done", "failed", "cancelled"].contains(job.state) {
                ledger.jobs[id]?.finished = Date()
                ledger.jobs[id]?.failed = job.state != "done"
            }
        }
    }

    /// What is left in iCloud after the job is over goes: a published job after 10 minutes, one that did not go after a day.
    private func sweep() async {
        let now = Date()
        for (id, e) in ledger.jobs {
            guard let done = e.finished, now.timeIntervalSince(done) > (e.failed ? CloudWire.keepFailed : CloudWire.keepDone) else { continue }
            do {
                if e.manifestRemoved != true {
                    try await box.delete([CloudWire.job(id)])
                    ledger.jobs[id]?.manifestRemoved = true
                }
                // Keep just the receipt, as long as the relay does. A phone coming back to the app
                // later can still reconcile a submitted record after the media and manifest are gone.
                if now.timeIntervalSince(done) > 7 * 86400 {
                    try await box.delete([CloudWire.status(id)])
                    ledger.jobs[id] = nil
                }
            } catch { /* next look */ }
        }
    }
}
