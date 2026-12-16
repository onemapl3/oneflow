import UIKit
import Combine
import Network
import Security

@MainActor final class PublisherHost: NSObject, ObservableObject, PublisherJobs, @preconcurrency NetServiceDelegate {
    static let shared = PublisherHost()
    @Published private(set) var running = false
    @Published private(set) var lastError: String?
    @Published private(set) var pairing: HostPairing?
    @Published private(set) var phones = [HostPhone]()
    @Published private(set) var pin: String?
    @Published private(set) var url: URL?

    var name: String {
        get { UserDefaults.standard.string(forKey: "PublisherHost.name") ?? UIDevice.current.name }
        set {
            let value = hostLabel(newValue, fallback: UIDevice.current.name)
            UserDefaults.standard.set(value, forKey: "PublisherHost.name")
            if listener?.port != nil { advertise() }
        }
    }
    let relay = RelayInbox()
    var accounts: HostJSON = [:] { didSet { settleLogins() } }
    var logins = [String: Bool]() { didSet { loginsChecked = Date().timeIntervalSince1970 } }
    var lastClaim: TimeInterval? = UserDefaults.standard.object(forKey: "PublisherHost.lastClaim") as? TimeInterval {
        didSet { UserDefaults.standard.set(lastClaim, forKey: "PublisherHost.lastClaim") }
    }
    /// A phone asked to log in to a platform here (去登录): the runner opens the app, the person logs in on the iPad.
    var onLogin: ((String) -> Void)?
    /// Logins asked for from phones, by id: the app opened here, done once the accounts read show it logged in.
    private var loginsAsked: [String: (platform: String, state: String, message: String, started: Date, updated: Date)] = [:]
    var busy = false {
        didSet {
            if oldValue && !busy && notifyWhenIdle {
                notifyWhenIdle = false
                notifyJobs()
            }
        }
    }
    var attention: String?
    var onCheckLogins: (() -> Void)?
    /// 刷新 on a phone's 小红书 accounts here: the 切换账号 list is read again with them.
    var onReadSaved: (() -> Void)?
    /// 切换 from a phone (any way it came: Wi-Fi, 自建服务器, iCloud): the runner switches 小红书 to that account.
    var onSwitch: ((PublisherRunner.SwitchAsk) -> Void)?
    /// The switch asked for last, as the phones see it (`GET worker` → `switching`): id, platform, the account, state
    /// ("running", "done", "failed"), what it is doing or why it stopped, when that was said.
    private(set) var switching: HostJSON?

    func askSwitch(platform: String, name: String, number: String?, id given: String? = nil, asked: Date = Date()) throws -> String {
        guard platform == "xhs" else { throw HostFailure(400, "这个平台还不能在这里切换账号") }
        let name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !name.isEmpty else { throw HostFailure(400, "没有要切到的账号") }
        if let given, switching?["id"] as? String == given { return given }
        if let s = switching, s["state"] as? String == "running" {
            if s["name"] as? String == name { return s["id"] as? String ?? "" }
            throw HostFailure(409, "正在切换另一个账号")
        }
        let id = given ?? ("sw-" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased())
        var row: HostJSON = ["id": id, "platform": platform, "name": name, "state": "running", "message": "等发布机空下来",
                             "updated": Date().timeIntervalSince1970]
        if let number { row["number"] = number }
        if Date().timeIntervalSince(asked) >= XHSSwitch.ttl {
            row["state"] = "failed"
            row["message"] = XHSSwitch.voided
            switching = row
            relay.beatSoon()
            return id
        }
        switching = row
        onSwitch?(PublisherRunner.SwitchAsk(id: id, platform: platform, name: name, number: number, asked: asked))
        relay.beatSoon()
        return id
    }

    /// How the switch goes, from the runner.
    func switchProgress(_ id: String, _ state: String, _ message: String) {
        guard var s = switching, s["id"] as? String == id else { return }
        s["state"] = state
        s["message"] = message
        s["updated"] = Date().timeIntervalSince1970
        switching = s
        relay.beatSoon()
    }
    /// A login asked for from a phone is still open (the person has the app in front to log in).
    var loginPending: Bool { loginsAsked.values.contains { $0.state == "device" } }
    var onJob: (() -> Void)? { didSet { if onJob != nil && running { notifyJobs() } } }

    private(set) var loginsChecked: TimeInterval?
    private var requestedCheck = Date.distantPast
    private var registry: HostRegistry?
    private var jobs: HostJobs?
    private var listener: NWListener?
    private var resolver: NetService?
    private var hostname: String?
    private var peers = [UUID: HostPeer]()
    private var maintenance: Timer?
    private var lastCleanup = Date.distantPast
    private var wake: Timer?
    private var wakeDate: Date?
    private var notifyWhenIdle = false
    private var generation = UUID()
    #if DEBUG
    private var simulating = false
    #endif

    func start() throws {
        guard listener == nil else { return }
        do {
            let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true).appendingPathComponent("PublisherHost", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            if UserDefaults.standard.string(forKey: "PublisherHost.name") == nil {
                name = UIDevice.current.name
            }
            let tls = try HostIdentity.load()
            let registry = try HostRegistry(root: root, pin: tls.pin)
            let jobs = try HostJobs(root: root)
            let options = NWProtocolTLS.Options()
            guard let local = sec_identity_create(tls.identity) else { throw HostFailure(500, "无法设置 TLS 身份") }
            sec_protocol_options_set_local_identity(options.securityProtocolOptions, local)
            sec_protocol_options_set_min_tls_protocol_version(options.securityProtocolOptions, .TLSv12)
            let parameters = NWParameters(tls: options)
            parameters.prohibitedInterfaceTypes = [.cellular]
            parameters.allowLocalEndpointReuse = true
            let port = UInt16(exactly: UserDefaults.standard.integer(forKey: "PublisherHost.port")) ?? 0
            let l = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port) ?? .any)
            listener = l
            self.registry = registry
            self.jobs = jobs
            retryRelayRevocations()
            pin = tls.pin
            lastError = nil
            sync()
            l.newConnectionHandler = { [weak self, weak l] connection in
                MainActor.assumeIsolated {
                    guard let self, let l, self.listener === l else { connection.cancel(); return }
                    self.accept(connection)
                }
            }
            l.stateUpdateHandler = { [weak self, weak l] state in
                MainActor.assumeIsolated {
                    guard let self, let l, self.listener === l else { return }
                    switch state {
                    case .ready:
                        guard let port = l.port else { self.fail(HostFailure(500, "无法取得监听端口")); return }
                        UserDefaults.standard.set(Int(port.rawValue), forKey: "PublisherHost.port")
                        self.lastError = nil
                        self.running = true
                        // Jobs a phone left in the user's iCloud (设置 → iCloud 同步) are taken into this queue too.
                        CloudSync.shared.serve(kind: Dev.kind) { HostCloudSink.shared }
                        self.maintenance?.invalidate()
                        self.advertise()
                        self.maintain()
                        self.change { try self.scheduleWake() }
                        self.maintenance = Timer.scheduledTimer(withTimeInterval: 45, repeats: true) { [weak self] _ in
                            MainActor.assumeIsolated { self?.maintain() }
                        }
                        self.notifyJobs()
                    case let .failed(e): self.fail(e)
                    case let .waiting(e):
                        self.running = false
                        self.maintenance?.invalidate()
                        self.lastError = e.localizedDescription
                    default: break
                    }
                }
            }
            l.serviceRegistrationUpdateHandler = { [weak self, weak l] change in
                MainActor.assumeIsolated {
                    guard let self, let l, self.listener === l,
                          case let .add(.service(instance, type, domain, _)) = change else { return }
                    self.resolve(instance, type: type, domain: domain)
                }
            }
            l.start(queue: .main)
        } catch {
            fail(error)
            throw error
        }
    }

    private func fail(_ error: Error) { stop(); lastError = error.localizedDescription }

    /// The accounts were read again: a login asked for is done once its platform reads logged in.
    private func settleLogins() {
        for (id, l) in loginsAsked where l.state == "device" {
            if (accounts[l.platform] as? HostJSON)?["state"] as? String == "in" {
                let app = l.platform == "mo" ? "微信" : "小红书"
                loginsAsked[id] = (l.platform, "done", "已登录\(app)", l.started, Date())
            }
        }
    }

    /// A login left open for 10 minutes is over; ones over for an hour are forgotten.
    private func expireLogins() {
        let now = Date()
        for (id, l) in loginsAsked {
            if l.state == "device", now.timeIntervalSince(l.started) > 600 {
                loginsAsked[id] = (l.platform, "expired", "10 分钟内没有完成登录。可以重新点「去登录」。", l.started, now)
            } else if l.state != "device", now.timeIntervalSince(l.updated) > 3600 {
                loginsAsked[id] = nil
            }
        }
    }

    func stop() {
        generation = UUID()
        resolver?.stop()
        resolver = nil
        listener?.cancel()
        listener = nil
        for peer in peers.values { peer.cancel() }
        peers.removeAll()
        maintenance?.invalidate()
        maintenance = nil
        wake?.invalidate()
        wake = nil
        wakeDate = nil
        notifyWhenIdle = false
        if running {
            do { try jobs?.contact() } catch { lastError = error.localizedDescription }
        }
        running = false
        CloudSync.shared.stopServing()
        #if DEBUG
        if simulating { simulating = false; busy = false }
        #endif
        url = nil
        hostname = nil
        registry = nil
        jobs = nil
        pairing = nil
        phones = []
    }

    private func advertise() {
        guard let listener, let port = listener.port, let pin, let registry else { return }
        var txt = ["v": "1", "pub": registry.publisher, "port": String(port.rawValue), "pin": pin, "kind": Dev.kind]
        if let hostname { txt["host"] = hostname }
        let service = NWListener.Service(name: name, type: "_oneflow._tcp", domain: "local.", txtRecord: NWTXTRecord(txt))
        if service != listener.service { listener.service = service }
    }

    // iOS owns the mDNS hostname, including collision suffixes. Resolve the instance actually registered by
    // NWListener and advertise its SRV target. The instance name and UIDevice.name are only display names.
    private func resolve(_ instance: String, type: String, domain: String) {
        resolver?.stop()
        let service = NetService(domain: domain, type: type, name: instance)
        resolver = service
        service.delegate = self
        service.resolve(withTimeout: 10)
    }
    func netServiceDidResolveAddress(_ sender: NetService) {
        guard sender === resolver, sender.port == Int(listener?.port?.rawValue ?? 0),
              let host = sender.hostName?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
              host.hasSuffix(".local"), let address = URL(string: "https://\(host):\(sender.port)/api/"),
              RelayAddress.onLAN(address) else { return }
        lastError = nil
        url = address
        if hostname != host { hostname = host; advertise() }
    }
    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        guard sender === resolver else { return }
        lastError = "无法解析本机 Bonjour 服务（\(errorDict[NetService.errorCode]?.intValue ?? 0)）"
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak sender] in
            guard let self, let sender, sender === self.resolver else { return }
            self.resolve(sender.name, type: sender.type, domain: sender.domain)
        }
    }

    private func accept(_ c: NWConnection) {
        guard case let .hostPort(host, _) = c.endpoint else { c.cancel(); return }
        let ip: String
        switch host {
        case let .ipv4(address): ip = address.debugDescription.components(separatedBy: "%")[0]
        case let .ipv6(address): ip = address.debugDescription.components(separatedBy: "%")[0]
        case let .name(name, _): ip = name
        @unknown default: c.cancel(); return
        }
        guard peers.count < 32, peers.values.filter({ $0.source == ip }).count < 8 else { c.cancel(); return }
        let id = UUID()
        let peer = HostPeer(c, source: ip, admit: { [weak self] head, source in
            guard let self, self.peers[id] != nil else { throw HostFailure(503, "stopped") }
            return try self.admit(head, source: source)
        }, handle: { [weak self] head, device, body, temp in
            guard let self, self.peers[id] != nil else { throw HostFailure(503, "stopped") }
            return try await self.handle(head, device: device, data: body, temp: temp)
        }, ended: { [weak self] in DispatchQueue.main.async { self?.peers[id] = nil } })
        peers[id] = peer
        peer.start()
    }

    private func sync() {
        if pairing != registry?.pairing { pairing = registry?.pairing }
        let active = registry?.phones ?? []
        if phones != active {
            phones = active
            retryRelayRevocations()
        }
    }

    func retryRelayRevocations() {
        let active = registry.map { Set($0.phones.map(\.id)) }
        do { try relay.phones?.reconcile(active: active) }
        catch { lastError = "暂时同步不了已配对的手机，稍后会再试" }
        if let registry { relay.phones?.mirror(registry.phones) }
    }

    @discardableResult func newPairing() throws -> HostPairing {
        guard let registry else { throw HostFailure(503, "请先开启发布机") }
        let p = try registry.issue()
        sync()
        return p
    }
    func approve() { change { try registry?.decide(approve: true) } }
    func deny() { change { try registry?.decide(approve: false) } }
    func revoke(_ phoneID: String) { change { try registry?.revoke(phoneID) } }

    private func change(_ action: () throws -> Void) {
        defer { sync() }
        do { try action() } catch { lastError = error.localizedDescription }
    }
    private func maintain() {
        change {
            try registry?.clean()
            try jobs?.contact()
            if Date().timeIntervalSince(lastCleanup) >= 120 {
                try jobs?.cleanup()
                lastCleanup = Date()
            }
        }
    }

    // What the iCloud inbox needs of this host (Host/HostCloudSink.swift): the same queue the phones on this Wi-Fi use.
    var registryID: String? { registry?.publisher }
    var cloudJobs: HostJobs? { jobs }
    var loginsCheckedDate: Date? { loginsChecked.map(Date.init(timeIntervalSince1970:)) }
    func requestLoginCheck() {
        if Date().timeIntervalSince(requestedCheck) >= 60 { requestedCheck = Date(); onCheckLogins?() }
    }
    /// A job put in the queue from iCloud: the runner is told, and the wake-up for a schedule is set, as for one from a phone.
    func cloudQueued() {
        change { try scheduleWake() }
        notifyJobs()
    }

    func claimNext() -> PublisherJob? {
        guard running else { return nil }
        do {
            let next = try jobs?.claim()
            // A single notification may cover multiple jobs restored or submitted while the runner was busy.
            if next != nil { notifyWhenIdle = true }
            return next
        } catch { lastError = error.localizedDescription; return nil }
    }

    @discardableResult func report(_ jobID: String, platform: String, state: String, message: String? = nil) -> Bool {
        guard running else { return false }
        do { return try jobs?.report(id: jobID, platform: platform, state: state, message: message) == true }
        catch { lastError = error.localizedDescription; return false }
    }

    private func notifyJobs() {
        guard running else { return }
        if busy { notifyWhenIdle = true; return }
        #if DEBUG
        if Self.argument("pfHostFakeWorker") { fakeWorker(); return }
        #endif
        onJob?()
    }

    // Notify again when the earliest future task becomes claimable, including schedules restored after a restart.
    private func scheduleWake() throws {
        let next = try jobs?.nextSchedule()
        guard next != wakeDate else { return }
        wake?.invalidate()
        wakeDate = next
        guard let next else { wake = nil; return }
        wake = Timer.scheduledTimer(withTimeInterval: max(0.01, next.timeIntervalSinceNow), repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.wakeDate = nil
                self.notifyJobs()
                self.change { try self.scheduleWake() }
            }
        }
    }

    private func admit(_ r: HostRequest, source: String) throws -> String? {
        guard let registry, let jobs else { throw HostFailure(503, "stopped") }
        defer { sync() }
        if r.parts.first == "install" { throw HostFailure(404, "not found") }
        if r.path == "lan" { throw HostFailure(403, "forbidden") }
        let device = try registry.authenticate(r.authorization)
        let health = r.method == "GET" && r.path == "health"
        guard device != nil || health || r.claim || r.result else { throw HostFailure(401, "unauthorized") }
        if r.claim || r.result {
            try registry.limit(source: source, claim: r.claim)
            guard r.length <= 4096 else { throw HostFailure(400, "bad request") }
        } else if let name = r.upload, let id = r.jobID {
            try jobs.canUpload(id)
            // A Live video or a 音乐图集's song: the same bounds.
            let movie = name.hasSuffix(".mov") || name == AlbumMusic.fileName
            guard r.length > (movie ? 12 : 0), r.length <= (movie ? 40 : 30) * 1024 * 1024 else { throw HostFailure(400, "bad size") }
        } else if r.method == "PUT" {
            throw HostFailure(404, "not found")
        } else if r.length > 256 * 1024 { throw HostFailure(400, "bad request") }
        return device
    }

    private func handle(_ r: HostRequest, device: String?, data: Data, temp: URL?) async throws -> HostReply {
        guard let registry, let jobs else { throw HostFailure(503, "stopped") }
        defer { sync() }
        if let device, !registry.phones.contains(where: { $0.id == device }) { throw HostFailure(401, "revoked") }
        func json(_ error: String = "bad request") throws -> HostJSON {
            guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? HostJSON else { throw HostFailure(400, error) }
            return obj
        }
        if r.claim || r.result {
            try registry.clean()
            let body = data.isEmpty ? [:] : try json()
            if r.claim {
                let reply = try registry.claim(body, name: name)
                #if DEBUG
                if Self.argument("pfHostAutoApprove") { try registry.decide(approve: true) }
                #endif
                return HostReply(reply)
            }
            return HostReply(try registry.result(id: r.parts[1], poll: body["poll"] as? String, name: name))
        }
        if r.method == "GET" && r.path == "health" { return HostReply(["ok": true]) }
        guard let device else { throw HostFailure(401, "unauthorized") }
        switch (r.method, r.path) {
        case ("GET", "worker"):
            return HostReply(["online": true, "name": name, "lastSeen": Date().timeIntervalSince1970, "instances": 1,
                              "kind": Dev.kind, "platforms": ["mo", "xhs"], "relay": relay.phones != nil, "accounts": accounts,
                              "lastClaim": lastClaim as Any,
                              "can": PublisherCan.device, "busy": busy, "logins": logins, "attention": attention as Any, "loginsChecked": loginsChecked as Any,
                              "switching": switching as Any])
        case ("POST", "worker/check-logins"):
            let body = data.isEmpty ? [:] : try json()
            if body["saved"] as? Bool == true { requestedCheck = Date(); onReadSaved?() }
            else if Date().timeIntervalSince(requestedCheck) >= 60 { requestedCheck = Date(); onCheckLogins?() }
            return HostReply(["ok": true])
        case ("POST", "worker/login"):
            // 去登录 from a phone: the app is opened here and the person logs in on the iPad (no code or QR crosses).
            let body = try json()
            guard let platform = body["platform"] as? String, ["mo", "xhs"].contains(platform) else { throw HostFailure(400, "bad platform") }
            if let open = loginsAsked.first(where: { $0.value.platform == platform && $0.value.state == "device" }) {
                return HostReply(["id": open.key])
            }
            let id = "l_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
            let app = platform == "mo" ? "微信" : "小红书"
            loginsAsked[id] = (platform, "device", "\(app)已在「\(name)」上打开。在 \(Dev.model) 上完成登录后回到 OneFlow，将自动重新检查。", Date(), Date())
            onLogin?(platform)
            return HostReply(["id": id])
        case ("POST", "worker/switch"):
            // 切换 from a phone on this Wi-Fi network: 小红书 switches to an account kept in its 切换账号 list (XHSSwitch).
            let body = try json()
            guard let platform = body["platform"] as? String, let name = body["name"] as? String else { throw HostFailure(400, "bad request") }
            let given = (body["id"] as? String).flatMap { RelayWork.validID($0) ? $0 : nil }
            return HostReply(["id": try askSwitch(platform: platform, name: name, number: body["number"] as? String, id: given)])
        case ("DELETE", "me"):
            if !data.isEmpty { _ = try json() }
            try registry.revoke(device)
            return HostReply(["ok": true])
        case ("GET", "me/relay"):
            guard let phones = relay.phones else { throw HostFailure(404, "no relay") }
            guard let phone = registry.phones.first(where: { $0.id == device }) else { throw HostFailure(401, "revoked") }
            let credential = try await phones.credential(for: phone)
            // A revoke or host restart can occur while the worker request is in flight.
            guard self.registry === registry, registry.phones.contains(where: { $0.id == device }) else {
                retryRelayRevocations()
                throw HostFailure(401, "revoked")
            }
            return HostReply(["relay": phones.identity.relay.absoluteString, "publisher": phones.identity.publisher,
                              "name": name, "device": credential.device.id, "token": credential.token])
        case ("GET", "me"):
            return HostReply(["publisher": ["id": registry.publisher, "name": name],
                              "device": ["id": device, "name": registry.phones.first { $0.id == device }!.name, "kind": "phone"]])
        default: break
        }
        if r.parts.count >= 3, r.parts[0] == "worker", r.parts[1] == "login" {
            expireLogins()
            guard let l = loginsAsked[r.parts[2]] else { throw HostFailure(404, "no such login") }
            if r.parts.count == 3, r.method == "GET" {
                return HostReply(["state": l.state, "message": l.message, "updated": l.updated.timeIntervalSince1970])
            }
            if r.parts.count == 4, r.parts[3] == "cancel", r.method == "POST" {
                if l.state == "device" { loginsAsked[r.parts[2]] = (l.platform, "failed", "已取消登录", l.started, Date()) }
                return HostReply(["ok": true])
            }
            throw HostFailure(404, "not here: this iPad opens the app for the login")
        }
        if let id = r.jobID {
            if let name = r.upload, let temp {
                if name.hasSuffix(".jpg") {
                    guard data.starts(with: [0xff, 0xd8]) else { throw HostFailure(400, "expected a JPEG") }
                } else if data.dropFirst(4).prefix(4) != Data("ftyp".utf8) { throw HostFailure(400, "expected a QuickTime or MP4 video") }
                try jobs.install(temp, id: id, name: name, device: device)
                return HostReply(["ok": true, "bytes": r.length])
            }
            if r.parts.count == 2 {
                switch r.method {
                case "GET":
                    return HostReply(try jobs.status(id).json())
                case "DELETE":
                    do { return HostReply(try jobs.cancel(id)) }
                    catch let failure as HostFailure where failure.message == "finished" {
                        return HostReply(["error": "finished", "state": try jobs.status(id).state], code: 409)
                    }
                case "POST":
                    let result = try jobs.submit(id: id, body: json("bad manifest"), device: device)
                    if result["again"] == nil {
                        try scheduleWake()
                        notifyJobs()
                    }
                    return HostReply(result)
                default: break
                }
            }
        }
        if r.isManagementRoute {
            throw HostFailure(403, "forbidden")
        }
        throw HostFailure(404, "not found")
    }

    #if DEBUG
    private static func argument(_ name: String) -> Bool {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-" + name), i + 1 < args.count else { return false }
        return args[i + 1] == "YES"
    }

    @objc static func debugLaunch() {
        guard argument("pfHostStart") else { return }
        let host = shared
        do {
            try host.start()
            let code = try host.newPairing().code
            let doc = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            try Data(code.utf8).write(to: doc.appendingPathComponent("host-pairing.txt"), options: .atomic)
        } catch {
            host.lastError = error.localizedDescription
            if let doc = try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true) {
                try? Data("\(error)".utf8).write(to: doc.appendingPathComponent("host-error.txt"), options: .atomic)
            }
        }
    }

    private func fakeWorker() {
        guard !simulating, let job = claimNext() else { return }
        let active = job.manifest.platforms.keys.sorted().filter { report(job.id, platform: $0, state: "running") }
        guard !active.isEmpty else { return }
        simulating = true
        busy = true
        let session = generation
        // `-pfHostFakeSeconds <n>`: how long the pretend run takes (to look at what the phone says while it runs).
        let args = ProcessInfo.processInfo.arguments
        let seconds = args.firstIndex(of: "-pfHostFakeSeconds").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil } ?? 2
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.generation == session else { return }
            for k in active { self.report(job.id, platform: k, state: "done", message: "试运行（模拟）") }
            self.simulating = false
            self.busy = false
        }
    }
    #endif
}
