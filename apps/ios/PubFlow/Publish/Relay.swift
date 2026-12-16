import Foundation
import SwiftUI
import UIKit

struct RelayConfig: Decodable {
    let url: URL
    let token: String
    /// The paired publisher this goes to (`PubRecord.publisher`); nil for the built-in token.
    var publisher: String? = nil
    /// The certificate of a 发布机 on this Wi-Fi network (`PairedPublisher.pin`); nil for a relay on the internet.
    var pin: String? = nil
    /// Goes through the user's iCloud (设置 → iCloud 同步) instead of to a relay: `cloudID` is the relay's id for the 发布机,
    /// the name of its record in iCloud. Nil in every config made before.
    var cloud: Bool? = nil
    var cloudID: String? = nil
    /// The 发布机's name, for what a job through iCloud says of who has taken it.
    var cloudName: String? = nil

    /// The way this config reaches its 发布机 (`PubRecord.way`): iCloud, the same Wi-Fi network (a certificate pinned), or a server.
    var way: Way { cloud == true ? .icloud : pin != nil ? .lan : .server }

    static let bundled: RelayConfig? = nil
}

/// Times the relay sends: seconds since 1970 (0 or null: never), or an ISO 8601 string.
enum RelayTime {
    static func decode<K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> Date? {
        if let s = try? c.decodeIfPresent(Double.self, forKey: key) { return s > 0 ? Date(timeIntervalSince1970: s) : nil }
        if let t = try? c.decodeIfPresent(String.self, forKey: key) {
            if let d = ISO8601DateFormatter().date(from: t) { return d }
            if let s = Double(t), s > 0 { return Date(timeIntervalSince1970: s) }
        }
        return nil
    }
}

struct RelayPlatform: Codable {
    let state: String
    let message: String?
    let url: String?
    /// "submitted" (发布 pressed, waiting for the platform) or "verifying" (checking the work on the platform): past taking back.
    /// Missing from a relay of before.
    var phase: String? = nil
    var scan: Double? = nil
}

struct RelayJob: Codable {
    let id: String
    let state: String
    let platforms: [String: RelayPlatform]
    var ahead: Int? = nil
    /// Once the 发布机 has it: what it is doing with it (taking its files, on the platform's page). Missing from a relay of before.
    var doing: RelayDoing? = nil
    /// Set once 撤回 was asked of a job the Mac was already filling in: it is stopping it (the job ends as cancelled).
    var cancelRequested: String? = nil
}

struct RelayUpload: Decodable, Equatable, Sendable {
    /// Server's default part size (e.g. 32 MB on relay.py; kept for older clients).
    let partBytes: Int
    let maxPart: Int?
    /// The most a video put together can be.
    let maxVideo: Int?
    /// True when the relay accepts `/parts` + `/complete` for any job file (`NN.jpg`, `NN.mov`, `cover.jpg`, `video.mp4`).
    var anyFile: Bool? = nil

    /// Files larger than 2 MB switch to resumable chunked upload so slow/flaky uplinks never restart from byte 0.
    static let chunkThreshold = 2 * 1024 * 1024

    var effectivePartCap: Int { max(1, min(partBytes, maxPart ?? partBytes)) }

    /// Picks a disconnect-resilient chunk size:
    /// - <= 512 MB: 1 MB (~20 s at 50 KB/s, safely under ~50-90 s proxy/NAT disconnects)
    /// - <= 2 GB:   2 MB (<= 1024 parts)
    /// - <= 4 GB:   4 MB (<= 1024 parts)
    /// Clamped to the server's max part size and bounded to <= 9500 parts (relay cap is 10,000).
    func chunkSize(for totalBytes: Int) -> Int {
        let cap = effectivePartCap
        let preferred: Int
        if totalBytes <= 512 * 1024 * 1024 {
            preferred = 1 * 1024 * 1024
        } else if totalBytes <= 2 * 1024 * 1024 * 1024 {
            preferred = 2 * 1024 * 1024
        } else {
            preferred = 4 * 1024 * 1024
        }
        let minForLimit = max(1, (totalBytes + 9499) / 9500)
        return min(cap, max(preferred, minForLimit))
    }

    /// True when `name` of `bytes` should upload via `/parts` + `/complete`.
    func shouldChunk(name: String, bytes: Int) -> Bool {
        guard bytes > min(Self.chunkThreshold, effectivePartCap) else { return false }
        if name == "video.mp4" { return true }
        return anyFile == true
    }
}

struct RelayDoing: Codable, Equatable {
    /// "fetch" (taking the job's files), "run" (on the platform's page), "caption" (writing text), "login".
    let step: String
    let job: String?
    let dry: Bool?
    let platform: String?
    let percent: Int?
}

struct RelayWorker: Decodable, Equatable {
    let online: Bool
    let name: String?
    /// By platform: true logged in, false not; a platform left out was not found out ("没查到").
    let logins: [String: Bool]?
    let lastSeen: Date?
    /// Working on something now.
    let busy: Bool?
    /// What it is working on, when it says.
    let doing: RelayDoing?
    /// When it last looked at its logins.
    let loginsChecked: Date?
    /// "permission_prompt": ego lite handed its task space to the person over a browser prompt.
    let attention: String?
    /// Macs that reported in the last 3 minutes as this 发布机 (more than one: the same identity on two Macs).
    let instances: Int?
    /// What it publishes beyond the web platforms, as "平台:方式" (`PublisherCan`): an iPad says 朋友圈 and 小红书实况.
    /// A Mac or a relay from before says nothing.
    let can: [String]?
    let kind: String?
    /// The platforms it publishes and logs into ("xhs", "dy", "sph" on a Mac; "mo", "xhs" on an iPad).
    let platforms: [String]?
    let accounts: [String: RelayAccount]?
    /// An iPad with its own line through a 自建服务器 too (`GET me/relay` hands this phone its token for it).
    let relay: Bool?
    /// When it last took a job (any phone's): what the 发布机 details say, so a stalled post shows where it stopped.
    let lastClaim: Date?
    let upload: RelayUpload?
    var platformAccounts: [String: [RelayAccount]]?
    var switching: RelaySwitch?
    /// What the 发布机 and the server between understand beyond what they always did: "account" when a post can name its
    /// account (a server of before drops it, so a phone offers the choice only then).
    var capabilities: [String]?
    var uses: [String: String]?
    /// A login going on there, whichever phone started it: every phone shows it and can follow it.
    var login: RelayLoginNow?

    enum CodingKeys: String, CodingKey { case online, name, logins, lastSeen, busy, doing, loginsChecked, attention, instances, can, kind, platforms, accounts, relay, lastClaim, upload, platformAccounts, capabilities, uses, login, switching }

    init(online: Bool, name: String? = nil, logins: [String: Bool]? = nil, lastSeen: Date? = nil, busy: Bool? = nil, doing: RelayDoing? = nil,
         loginsChecked: Date? = nil, attention: String? = nil, instances: Int? = nil, can: [String]? = nil,
         kind: String? = nil, platforms: [String]? = nil, accounts: [String: RelayAccount]? = nil, relay: Bool? = nil, upload: RelayUpload? = nil) {
        self.relay = relay
        self.lastClaim = nil
        self.upload = upload
        self.kind = kind
        self.platforms = platforms
        self.accounts = accounts
        self.online = online
        self.name = name
        self.logins = logins
        self.lastSeen = lastSeen
        self.busy = busy
        self.doing = doing
        self.loginsChecked = loginsChecked
        self.attention = attention
        self.instances = instances
        self.can = can
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        online = try c.decode(Bool.self, forKey: .online)
        name = try? c.decodeIfPresent(String.self, forKey: .name)
        logins = try? c.decodeIfPresent([String: Bool].self, forKey: .logins)
        lastSeen = RelayTime.decode(c, .lastSeen)
        busy = try? c.decodeIfPresent(Bool.self, forKey: .busy)
        doing = try? c.decodeIfPresent(RelayDoing.self, forKey: .doing)
        loginsChecked = RelayTime.decode(c, .loginsChecked)
        attention = try? c.decodeIfPresent(String.self, forKey: .attention)
        instances = try? c.decodeIfPresent(Int.self, forKey: .instances)
        can = try? c.decodeIfPresent([String].self, forKey: .can)
        kind = try? c.decodeIfPresent(String.self, forKey: .kind)
        platforms = try? c.decodeIfPresent([String].self, forKey: .platforms)
        accounts = try? c.decodeIfPresent([String: RelayAccount].self, forKey: .accounts)
        relay = try? c.decodeIfPresent(Bool.self, forKey: .relay)
        lastClaim = RelayTime.decode(c, .lastClaim)
        upload = try? c.decodeIfPresent(RelayUpload.self, forKey: .upload)
        platformAccounts = try? c.decodeIfPresent([String: [RelayAccount]].self, forKey: .platformAccounts)
        capabilities = try? c.decodeIfPresent([String].self, forKey: .capabilities)
        uses = try? c.decodeIfPresent([String: String].self, forKey: .uses)
        login = try? c.decodeIfPresent(RelayLoginNow.self, forKey: .login)
        switching = try? c.decodeIfPresent(RelaySwitch.self, forKey: .switching)
    }
}

struct RelayLoginNow: Codable, Equatable {
    let id: String
    let platform: String
    /// "default", "new" (an account being added), or an added one's id.
    let account: String
    let state: String
    let message: String?

    /// What it waits for, in a few words for a row: 等你扫码, 在发布机上登录, 正在打开登录页.
    var short: String {
        switch state {
        case "qr": return "等你扫码"
        case "device": return "等你在发布机上登录"
        default:
            if message?.hasPrefix("确认") == true || message?.contains("确认登录") == true { return "等你确认登录" }
            if message?.hasPrefix("检查") == true { return "正在核对账号" }
            return "正在打开登录页"
        }
    }
}

/// A 切换 on a device 发布机 (`POST worker/switch`): 小红书 switched to an account kept in its 切换账号 list, by the device itself.
struct RelaySwitch: Decodable, Equatable {
    let id: String
    let platform: String
    /// The account asked for (its nickname, as the list showed it).
    let name: String
    /// "running", "done", "failed".
    let state: String
    let message: String?
    let updated: Date?

    enum CodingKeys: String, CodingKey { case id, platform, name, state, message, updated }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        platform = try c.decode(String.self, forKey: .platform)
        name = try c.decode(String.self, forKey: .name)
        state = try c.decode(String.self, forKey: .state)
        message = try? c.decodeIfPresent(String.self, forKey: .message)
        updated = RelayTime.decode(c, .updated)
    }
}

struct RelaySaved: Codable, Equatable, Hashable {
    let name: String
    let number: String?
}

/// An iPad's line through the 中转站, handed over its own (pinned, paired) Wi-Fi connection: the phone keeps it as the
/// second way to that iPad (`PairedPublisher.twin`).
struct RelayTwin: Decodable {
    let relay: URL
    let publisher: String
    let name: String?
    let device: String
    let token: String
}

/// One platform's account on a 发布机: logged in (and as whom), not logged in, or not found out and why.
struct RelayAccount: Decodable, Equatable {
    enum State: String, Decodable { case `in`, out, unknown }
    let state: State
    /// The nickname.
    let name: String?
    /// 小红书号, 抖音号, 视频号 ID, 微信号.
    let number: String?
    /// An avatar is at `worker/avatar/<platform>`.
    let avatar: Bool?
    /// Why it could not be found out, in plain words.
    let why: String?
    let checked: Date?
    /// 小红书 on a device 发布机: the accounts in its 切换账号 list (the one in use among them), when it read them.
    var saved: [RelaySaved]?
    var id: String?

    /// The 发布机's own account on the platform, the one a post goes out on when it names none.
    static let main = "default"
    var isMain: Bool { (id ?? Self.main) == Self.main }

    enum CodingKeys: String, CodingKey { case state, name, number, avatar, why, checked, id, saved }

    /// The same fields as the server sends them, for a copy that travels through iCloud (`CloudBeat`).
    var json: [String: Any] {
        var d: [String: Any] = ["state": state.rawValue]
        if let name { d["name"] = name }
        if let number { d["number"] = number }
        if let avatar { d["avatar"] = avatar }
        if let why { d["why"] = why }
        if let checked { d["checked"] = checked.timeIntervalSince1970 }
        if let id { d["id"] = id }
        if let saved { d["saved"] = saved.map { s -> [String: Any] in var j: [String: Any] = ["name": s.name]; if let n = s.number { j["number"] = n }; return j } }
        return d
    }

    init(state: State, name: String? = nil, number: String? = nil, avatar: Bool? = nil, why: String? = nil, checked: Date? = nil,
         id: String? = nil) {
        self.id = id
        self.state = state
        self.name = name
        self.number = number
        self.avatar = avatar
        self.why = why
        self.checked = checked
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = (try? c.decode(State.self, forKey: .state)) ?? .unknown
        name = try? c.decodeIfPresent(String.self, forKey: .name)
        number = try? c.decodeIfPresent(String.self, forKey: .number)
        avatar = try? c.decodeIfPresent(Bool.self, forKey: .avatar)
        why = try? c.decodeIfPresent(String.self, forKey: .why)
        checked = RelayTime.decode(c, .checked)
        id = try? c.decodeIfPresent(String.self, forKey: .id)
        saved = try? c.decodeIfPresent([RelaySaved].self, forKey: .saved)
    }
}

/// A login going on on a 发布机 (`worker/login/<id>`): on a Mac, its login page's QR code mirrored here or an SMS code
/// asked for; on an iPad, the app's login page opened there (on_device).
struct RelayLogin: Decodable, Equatable {
    let state: String
    let message: String?
    let qr: Bool?
    let updated: Date?
    var account: String?

    enum CodingKeys: String, CodingKey { case state, message, qr, updated, account }

    init(state: String, message: String? = nil, qr: Bool? = nil, updated: Date? = nil) {
        self.state = state
        self.message = message
        self.qr = qr
        self.updated = updated
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = (try? c.decode(String.self, forKey: .state)) ?? "failed"
        message = try? c.decodeIfPresent(String.self, forKey: .message)
        qr = try? c.decodeIfPresent(Bool.self, forKey: .qr)
        updated = RelayTime.decode(c, .updated)
        account = try? c.decodeIfPresent(String.self, forKey: .account)
    }
}

/// A token the relay gave this phone (`devices/upgrade`).
struct RelayIssued: Decodable {
    struct Named: Decodable {
        let id: String
        let name: String?
    }

    let token: String
    let publisher: Named
    let device: Named
}

enum RelayError: LocalizedError, Equatable {
    case notConfigured
    /// The relay could not be reached: no network, a proxy, Cloudflare or the server down. Not the 发布机's fault.
    case unreachable
    /// This phone's token was revoked on the Mac, or the relay does not know it (anymore).
    case revoked
    case http(Int, String)
    case uncertain
    case removed
    case untrusted
    /// Pairing on this Wi-Fi network: the relay's 4 digits are not the ones made from the code and its certificate.
    case checkMismatch
    /// Pairing on this Wi-Fi network: the code typed was not made by the 发布机 picked (a letter mistyped, or one
    /// standing in for it). Nothing was sent.
    case codeMismatch
    /// iCloud 同步 could not carry it (iCloud full, not signed in, restricted or busy): nothing was sent.
    case cloud(CloudProblem)

    enum CloudProblem: Equatable {
        case full, noAccount, restricted, unavailable

        var message: String {
            switch self {
            case .full: return "iCloud 空间已满：发布稿没能放进 iCloud，没发出去。请清理 iCloud 空间后重发。"
            case .noAccount: return "iCloud 没登录：发布稿没能放进 iCloud，没发出去。请在系统设置中登录 Apple 账户后重发。"
            case .restricted: return "此设备限制使用 iCloud：发布稿没能放进 iCloud，没发出去。"
            case .unavailable: return "iCloud 暂时连不上：发布稿没能放进 iCloud，没发出去。请稍后重发。"
            }
        }
    }

    var errorDescription: String? {
        switch self {
        case .notConfigured: return "尚未配对发布机"
        case .unreachable: return "无法连接发布机，请检查网络连接"
        case .revoked: return "与发布机的配对已失效，请重新配对"
        case let .http(code, body): return Self.reason(body) ?? "发布机请求失败（错误码 \(code)）"
        case .uncertain: return "未收到发布机的确认，正在查询结果"
        case .removed: return "发布机已移除，此条未发送"
        case .untrusted: return "发布机的安全证书与配对时不一致，已停止发送。如发布机曾重新安装，请重新配对；否则请检查当前网络是否安全。"
        case .checkMismatch: return "安全校验未通过，连接可能存在风险。"
        case .codeMismatch: return "配对码与所选的发布机不符。"
        case .cloud(let why): return why.message
        }
    }

    static func reason(_ body: String) -> String? {
        let text: String? = {
            if let d = body.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                return o["error"] as? String
            }
            guard let r = body.range(of: #""error"\s*:\s*"([^"]*)"#, options: .regularExpression) else { return nil }
            return String(body[r]).replacingOccurrences(of: #"^"error"\s*:\s*""#, with: "", options: .regularExpression)
        }()
        guard let t = text?.trimmingCharacters(in: .whitespaces), t.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) })
        else { return nil }
        return t
    }

    /// Shows that what was sent was not taken: the relay answered so (a refusal, not a server error, which can come after
    /// the job was kept), or the request was stopped before it went (its own connection refused, nothing to send to).
    var nothingTaken: Bool {
        switch self {
        case let .http(code, _): return code < 500
        case .revoked, .untrusted, .notConfigured, .removed, .checkMismatch, .codeMismatch, .cloud: return true
        case .unreachable, .uncertain: return false
        }
    }

    /// Only idempotent file PUTs retry these responses. A bad JPEG or a refused pairing stays failed.
    var interruptedUpload: Bool {
        switch self {
        case .unreachable: return true
        case .http(408, _), .http(499, _): return true
        case .http(400, let body):
            guard let reply = try? JSONDecoder().decode([String: String].self, from: Data(body.utf8)) else { return false }
            return reply["error"] == "short upload"
        default: return false
        }
    }

    static func isUncertain(_ message: String?) -> Bool {
        message == RelayError.uncertain.localizedDescription || message == "没收到中转站的回执，正在确认"
    }
}

struct Relay {
    let cfg: RelayConfig

    /// The token built into the app; in demo runs a relay a test started on this Mac (`DemoSeed.testRelay`) instead.
    @MainActor
    static var builtIn: RelayConfig? {
        #if DEBUG
        // Demo runs (simulator screenshots and UI tests) never reach the real publishing Mac.
        if DemoSeed.enabled { return DemoSeed.testRelay }
        #endif
        return RelayConfig.bundled
    }

    /// Where new posts go: the paired publisher, else the built-in token until it is swapped or dropped. Nil when
    /// nothing is paired, or the publisher's token is not on this phone (a new phone: 配对失效, pair again).
    @MainActor
    static var shared: Relay? { current(in: .shared, builtIn: builtIn) }

    @MainActor
    static func current(in book: PublisherBook, builtIn: RelayConfig?) -> Relay? {
        if let p = book.current { return paired(p) }
        if book.saved.legacyDone != true, let b = builtIn { return Relay(cfg: b) }
        return nil
    }

    /// Where a record's job went: its publisher; one from before pairing (no publisher) went where the built-in token
    /// led. Nil when that publisher is not paired here (anymore): nothing is asked, nothing changed.
    @MainActor
    static func `for`(_ record: PubRecord) -> Relay? { target(record, in: .shared, builtIn: builtIn) }

    @MainActor
    static func target(_ record: PubRecord, in book: PublisherBook, builtIn: RelayConfig?) -> Relay? {
        if let id = record.publisher ?? book.saved.legacyPublisher {
            // A job that went through iCloud is asked about there, whatever way the 发布机 can be reached now.
            if record.way == .icloud { return book.publisher(id).map(cloud) }
            return book.publisher(id).flatMap(paired)
        }
        if book.saved.legacyDone != true, let b = builtIn { return Relay(cfg: b) }
        return nil
    }

    @MainActor
    var stillPaired: Bool {
        let book = PublisherBook.shared
        if let id = cfg.publisher { return book.publisher(id) != nil }
        return book.saved.legacyDone != true
    }

    /// The way to a paired 发布机 itself: its relay, with this phone's token; for one found through iCloud, iCloud.
    @MainActor
    static func paired(_ p: PairedPublisher) -> Relay? {
        if p.cloudOnly { return cloud(p) }
        return PublisherKeychain.token(p.id).map { Relay(cfg: RelayConfig(url: p.relay, token: $0, publisher: p.id, pin: p.pin)) }
    }

    /// The way to a paired 发布机 through the user's iCloud (no token: the Apple account is what both sides share).
    static func cloud(_ p: PairedPublisher) -> Relay {
        Relay(cfg: RelayConfig(url: p.relay, token: "", publisher: p.id, pin: nil, cloud: true, cloudID: p.publisher, cloudName: p.name))
    }

    /// The way the 发布机 is reached now, as `Machine` found out: through iCloud when that is the way chosen (and the 发布机
    /// is not on this Wi-Fi network), else the one the pairing leads to. Where new posts go, and what is asked of it.
    @MainActor
    static var reaching: Relay? {
        guard let p = PublisherBook.shared.current else { return shared }
        switch Machine.shared.way {
        case .icloud?: return cloud(p)
        // A 发布机 paired on the Wi-Fi network, not on it now: its place on the server.
        case .server? where p.onLAN: return PublisherBook.shared.serverPairing(for: p).flatMap(paired)
        default: return shared
        }
    }

    @MainActor
    static var sending: Relay? { reaching }

    // MARK: calls

    /// Relay requests follow no redirect: a relay never sends one, and the token is not carried anywhere else.
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.timeoutIntervalForRequest = 120
        return URLSession(configuration: cfg, delegate: NoRedirect(), delegateQueue: nil)
    }()

    /// True when this relay targets a standard HTTP(S) server (not LAN pinned cert, not iCloud),
    /// so file uploads can run in `BackgroundUploader` (`URLSessionConfiguration.background`) and survive app switching / screen lock.
    var canUseBackgroundUpload: Bool {
        cfg.way == .server && cfg.pin == nil && !RelayAddress.onLAN(cfg.url) && Relay.allowed(cfg.url)
    }

    final class Pinned: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        let pin: String
        private let lock = NSLock()
        /// The requests (tasks) whose own connection was refused for its certificate.
        private var refusedTasks = Set<Int>()
        private(set) var session: URLSession!

        private init(pin: String) {
            self.pin = pin
            super.init()
            // Nothing of it kept on disk (no cache, no cookies).
            let cfg = URLSessionConfiguration.ephemeral
            cfg.httpMaximumConnectionsPerHost = 6
            session = URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
        }

        private static let lock = NSLock()
        private static var all: [String: Pinned] = [:]

        /// The one for this certificate, made the first time.
        static func `for`(_ pin: String) -> Pinned {
            lock.withLock {
                if let p = all[pin] { return p }
                let p = Pinned(pin: pin)
                all[pin] = p
                return p
            }
        }

        func refused(_ task: Int?) -> Bool {
            guard let task else { return false }
            return lock.withLock { refusedTasks.remove(task) != nil }
        }

        /// Task-level, so the refusal is known for the request whose connection it was: with no session-level handler,
        /// the server's certificate comes here with its task.
        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
                  let trust = challenge.protectionSpace.serverTrust else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            if let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first,
               PairPin.of(SecCertificateCopyData(leaf) as Data) == pin {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                lock.withLock { _ = refusedTasks.insert(task.taskIdentifier) }
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }

        /// No redirect either: the token is not carried anywhere else.
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// Learns which task a request became (for `Pinned.refused`) and optionally forwards live upload byte progress.
    final class TaskTag: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var value: Int?
        private let onBytes: (@Sendable (Int64, Int64, Int64) -> Void)?
        var id: Int? { lock.withLock { value } }

        init(onBytes: (@Sendable (Int64, Int64, Int64) -> Void)? = nil) {
            self.onBytes = onBytes
            super.init()
        }

        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            lock.withLock { value = task.taskIdentifier }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                        totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
            onBytes?(bytesSent, totalBytesSent, totalBytesExpectedToSend)
        }
    }

    static func allowed(_ url: URL) -> Bool {
        #if DEBUG
        if DemoSeed.enabled {
            if ["127.0.0.1", "localhost"].contains(url.host?.lowercased() ?? "") { return true }
            if DemoSeed.relayTwins, url.host?.lowercased() == RelayAddress.owner.host?.lowercased() { return true }
            return DemoSeed.lanPublishers && RelayAddress.onLAN(url)
        }
        #endif
        return true
    }

    /// Where an iPad's second way may go: anywhere a pairing may, over HTTPS.
    static func allowedTwin(_ url: URL) -> Bool { url.scheme?.lowercased() == "https" && allowed(url) }

    /// Where one request goes: the session of its pinned certificate, or the usual one (nil `Pinned`). One on this Wi-Fi
    /// network without a certificate to check, or a pinned one not over HTTPS, is not sent at all.
    static func route(_ url: URL, pin: String?) throws -> (URLSession, Pinned?) {
        guard let pin else {
            if RelayAddress.onLAN(url) { throw RelayError.untrusted }
            return (session, nil)
        }
        guard url.scheme?.lowercased() == "https" else { throw RelayError.untrusted }
        let p = Pinned.for(pin)
        return (p.session, p)
    }

    /// One request. 401 is `.revoked`; a network error or Cloudflare saying the server is down is `.unreachable`; another
    /// certificate than the pinned one is `.untrusted`.
    static func send(_ url: URL, method: String, body: Data?, type: String?, token: String?, timeout: TimeInterval,
                     pin: String? = nil) async throws -> Data {
        guard allowed(url) else { throw RelayError.unreachable }
        let (s, pinned) = try route(url, pin: pin)
        var r = URLRequest(url: url, timeoutInterval: timeout)
        r.httpMethod = method
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let type { r.setValue(type, forHTTPHeaderField: "Content-Type") }
        r.httpBody = body
        let data: Data
        let resp: URLResponse
        let tag = TaskTag()
        do {
            (data, resp) = try await s.data(for: r, delegate: tag)
        } catch {
            if let pinned, pinned.refused(tag.id) { throw RelayError.untrusted }
            throw wrap(error)
        }
        try check(resp, data)
        return data
    }

    static func check(_ resp: URLResponse, _ data: Data) throws {
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(code) { return }
        if code == 401 { throw RelayError.revoked }
        if [502, 503, 504, 520, 521, 522, 523, 524, 525, 526, 527, 530].contains(code) { throw RelayError.unreachable }
        throw RelayError.http(code, String((String(data: data, encoding: .utf8) ?? "").prefix(120)))
    }

    static func wrap(_ error: Error) -> Error {
        guard let u = error as? URLError else { return error }
        return u.code == .cancelled && Task.isCancelled ? CancellationError() : RelayError.unreachable
    }

    /// Capped backoff schedule for interrupted chunk/file uploads (attempt is 1-based).
    static func retryDelay(for attempt: Int) -> TimeInterval {
        let schedule: [TimeInterval] = [1, 2, 3, 5, 8, 10, 10, 10]
        let idx = max(0, min(attempt - 1, schedule.count - 1))
        return schedule[idx]
    }

    /// Network drops while uploading are tried again; nothing else is.
    private static func again(_ attempt: Int) async throws {
        try await Task.sleep(for: .seconds(retryDelay(for: attempt)))
    }

    private func call(_ path: String, method: String = "GET", body: Data? = nil, type: String? = nil, timeout: TimeInterval = 40,
                      retries: Int = 0, onRetry: (@Sendable (Int) async -> Void)? = nil) async throws -> Data {
        var attempt = 0
        while true {
            do {
                return try await Relay.send(cfg.url.appendingPathComponent(path), method: method, body: body, type: type,
                                            token: cfg.token, timeout: timeout, pin: cfg.pin)
            } catch let e as RelayError where attempt < retries && e.interruptedUpload {
                attempt += 1
                await onRetry?(attempt)
                try await Relay.again(attempt)
            }
        }
    }

    /// Queries the parts the relay already holds for `jobs/<job>/files/<name>`.
    /// Returns `nil` if the job is closed (`409`), token revoked (`401`), route unsupported (`404`), or unreachable.
    func uploadedParts(job: String, name: String) async -> [Int: Int]? {
        struct Have: Decodable { struct Part: Decodable { let n: Int; let bytes: Int }; let parts: [Part] }
        let url = cfg.url.appendingPathComponent("jobs/\(job)/files/\(name)/parts")
        guard let d = try? await Relay.send(url, method: "GET", body: nil, type: nil, token: cfg.token,
                                            timeout: 15, pin: cfg.pin),
              let h = try? JSONDecoder().decode(Have.self, from: d) else { return nil }
        var map: [Int: Int] = [:]
        for p in h.parts { map[p.n] = p.bytes }
        return map
    }

    /// Through iCloud (设置 → iCloud 同步) when this config says so.
    private var viaCloud: CloudRelay? { cfg.cloud == true ? CloudRelay.forPublisher(cfg.cloudID ?? "", name: cfg.cloudName) : nil }

    /// Keep at most `limit` (default 6) attachments or parts in flight. Only the parent advances progress.
    static func transfer(_ count: Int, limit: Int = 6, progress: (Int) async -> Void,
                         send: @escaping @Sendable (Int) async throws -> Void) async throws {
        let maxInFlight = max(1, limit)
        try await withThrowingTaskGroup(of: Void.self) { group in
            var next = 0
            var completed = 0
            while next < min(maxInFlight, count) {
                let index = next
                group.addTask { try Task.checkCancellation(); try await send(index) }
                next += 1
            }
            while try await group.next() != nil {
                completed += 1
                await progress(completed)
                if next < count {
                    let index = next
                    group.addTask { try Task.checkCancellation(); try await send(index) }
                    next += 1
                }
            }
        }
    }

    func upload(job: String, name: String, data: Data, retries: Int = 4, onRetry: (@Sendable (Int) async -> Void)? = nil) async throws {
        if let c = viaCloud { return try await c.upload(job: job, name: name, data: data) }
        _ = try await call("jobs/\(job)/files/\(name)", method: "PUT", body: data, type: "image/jpeg", timeout: 60, retries: retries, onRetry: onRetry)
    }

    /// Uploads a file from disk without loading it into memory (`video.mp4`, `NN.mov`, large `NN.jpg`).
    /// When the relay advertises chunked uploads (`parts`), any file matching `parts.shouldChunk(name:bytes:)` goes up
    /// in disconnect-resilient chunks (default 1 MB for <= 512 MB) with adaptive concurrency, per-part server resume,
    /// and honest byte/stage progress callbacks.
    func upload(job: String, name: String, file: URL, type: String = "video/mp4", parts: RelayUpload? = nil,
                preloadedParts: [Int: Int]? = nil,
                onProgress: (@Sendable (UploadProgress) -> Void)? = nil,
                progress: (@Sendable (Int, Int) -> Void)? = nil) async throws {
        if let c = viaCloud { return try await c.upload(job: job, name: name, file: file) }
        let fileSize = Clip.size(file)
        if let parts, parts.shouldChunk(name: name, bytes: fileSize) {
            let chunkBytes = parts.chunkSize(for: fileSize)
            return try await uploadParts(job: job, name: name, file: file, partBytes: chunkBytes,
                                         preloadedParts: preloadedParts, onProgress: onProgress, progress: progress)
        }
        let url = cfg.url.appendingPathComponent("jobs/\(job)/files/\(name)")
        guard Relay.allowed(url) else { throw RelayError.unreachable }
        var r = URLRequest(url: url, timeoutInterval: 60)
        r.httpMethod = "PUT"
        r.setValue("Bearer \(cfg.token)", forHTTPHeaderField: "Authorization")
        r.setValue(type, forHTTPHeaderField: "Content-Type")
        let total64 = Int64(fileSize)
        let maxAttempts = 4
        var attempt = 0
        while true {
            let lock = NSLock()
            var lastEmit = CFAbsoluteTimeGetCurrent()
            var speedWindowStart = lastEmit
            var speedWindowBytes: Int64 = 0
            var ewmaSpeed: Double = 0
            onProgress?(UploadProgress(sentBytes: 0, totalBytes: total64, doneParts: 0, totalParts: 1,
                                       resumedParts: 0, bytesPerSecond: 0, stage: .uploading))
            do {
                let (data, resp): (Data, URLResponse)
                let (s, pinned) = try Relay.route(url, pin: cfg.pin)
                let tag = TaskTag { bytesSent, totalSent, _ in
                    guard let onProgress else { return }
                    let now = CFAbsoluteTimeGetCurrent()
                    var emit: UploadProgress?
                    lock.withLock {
                        speedWindowBytes += max(0, bytesSent)
                        let sdt = now - speedWindowStart
                        if sdt >= 1.0 {
                            let inst = Double(speedWindowBytes) / sdt
                            ewmaSpeed = ewmaSpeed == 0 ? inst : 0.35 * inst + 0.65 * ewmaSpeed
                            speedWindowBytes = 0
                            speedWindowStart = now
                        }
                        if now - lastEmit >= 0.25 || totalSent >= total64 {
                            lastEmit = now
                            emit = UploadProgress(
                                sentBytes: min(total64, max(0, totalSent)), totalBytes: total64,
                                doneParts: 0, totalParts: 1, resumedParts: 0,
                                bytesPerSecond: ewmaSpeed, stage: .uploading
                            )
                        }
                    }
                    if let emit { onProgress(emit) }
                }
                do {
                    (data, resp) = try await s.upload(for: r, fromFile: file, delegate: tag)
                } catch {
                    if let pinned, pinned.refused(tag.id) { throw RelayError.untrusted }
                    throw Relay.wrap(error)
                }
                try Relay.check(resp, data)
                onProgress?(UploadProgress(sentBytes: total64, totalBytes: total64, doneParts: 1, totalParts: 1,
                                           resumedParts: 0, bytesPerSecond: ewmaSpeed, stage: .uploading))
                return
            } catch RelayError.unreachable where attempt < maxAttempts {
                attempt += 1
                let delay = Relay.retryDelay(for: attempt)
                onProgress?(UploadProgress(
                    sentBytes: 0, totalBytes: total64, doneParts: 0, totalParts: 1, resumedParts: 0,
                    bytesPerSecond: 0,
                    stage: .retrying(part: nil, totalParts: 1, attempt: attempt, maxAttempts: maxAttempts, waitSeconds: Int(delay.rounded()))
                ))
                try await Task.sleep(for: .seconds(delay))
            }
        }
    }

    /// A file in resumable chunks: asks the server which chunks it already holds, streams only missing chunks from disk
    /// with adaptive in-flight concurrency (window = 1 on slow/flaky links, ramping up to 4 on fast links), reconciles
    /// with `GET .../parts` on retries so already-landed chunks are never re-sent, and calls `POST .../complete`.
    private func uploadParts(job: String, name: String, file: URL, partBytes: Int,
                             preloadedParts: [Int: Int]? = nil,
                             onProgress: (@Sendable (UploadProgress) -> Void)? = nil,
                             progress: (@Sendable (Int, Int) -> Void)?) async throws {
        if canUseBackgroundUpload {
            try await BackgroundUploader.shared.uploadVideoParts(
                jobId: job, relay: self, file: file, partBytes: partBytes, remoteName: name,
                preloadedParts: preloadedParts, onProgress: onProgress, onPartDone: progress
            )
            return
        }
        let total = Clip.size(file)
        let total64 = Int64(total)
        let count = max(1, (total + partBytes - 1) / partBytes)
        let base = cfg.url.appendingPathComponent("jobs/\(job)/files/\(name)")
        let have: [Int: Int]
        if let preloadedParts {
            have = preloadedParts
        } else {
            have = await uploadedParts(job: job, name: name) ?? [:]
        }
        func partLen(_ i: Int) -> Int { min(partBytes, total - i * partBytes) }
        var missing = (0..<count).filter { have[$0] != partLen($0) }
        let resumedCount = count - missing.count
        let resumedBytes: Int64 = (0..<count).reduce(0) { acc, idx in
            have[idx] == partLen(idx) ? acc + Int64(partLen(idx)) : acc
        }
        progress?(resumedCount, count)
        onProgress?(UploadProgress(
            sentBytes: resumedBytes, totalBytes: total64, doneParts: resumedCount, totalParts: count,
            resumedParts: resumedCount, bytesPerSecond: 0, stage: .uploading
        ))

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-parts-\(job)-\(UUID().uuidString.prefix(6))", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let copyBufSize = 1024 * 1024
        let maxPartRetries = 8

        // Thread-safe progress & adaptive window state shared across active upload workers.
        final class PartsState: @unchecked Sendable {
            let lock = NSLock()
            var window = AdaptiveUploadWindow(initial: 1, max: 4)
            var doneParts: Int
            var doneBytes: Int64
            var inFlightBytes: [Int: Int64] = [:]
            var lastEmit: CFAbsoluteTime = 0
            var speedWindowStart = CFAbsoluteTimeGetCurrent()
            var speedWindowBytes: Int64 = 0
            let totalBytes: Int64
            let totalParts: Int
            let resumedParts: Int
            init(doneParts: Int, doneBytes: Int64, totalBytes: Int64, totalParts: Int, resumedParts: Int) {
                self.doneParts = doneParts
                self.doneBytes = doneBytes
                self.totalBytes = totalBytes
                self.totalParts = totalParts
                self.resumedParts = resumedParts
            }
            func snapshot(stage: UploadProgress.Stage) -> UploadProgress {
                let live = inFlightBytes.values.reduce(0, +)
                return UploadProgress(
                    sentBytes: min(totalBytes, doneBytes + live),
                    totalBytes: totalBytes,
                    doneParts: doneParts,
                    totalParts: totalParts,
                    resumedParts: resumedParts,
                    bytesPerSecond: window.ewmaBytesPerSec,
                    stage: stage
                )
            }
        }

        let state = PartsState(doneParts: resumedCount, doneBytes: resumedBytes,
                               totalBytes: total64, totalParts: count, resumedParts: resumedCount)

        // Adaptive worker scheduler: launches up to `state.window.window` concurrent chunk uploads at a time.
        enum PartOutcome { case done(Int, Int64, TimeInterval) }
        try await withThrowingTaskGroup(of: PartOutcome.self) { group in
            var active = 0

            func pump() {
                while !missing.isEmpty {
                    let limit = state.lock.withLock { state.window.window }
                    if active >= limit { break }
                    let i = missing.removeFirst()
                    active += 1
                    let length = partLen(i)
                    group.addTask {
                        try Task.checkCancellation()
                        let partURL = tmpDir.appendingPathComponent("part-\(i).bin")
                        defer { try? FileManager.default.removeItem(at: partURL) }
                        try await Task.detached(priority: .userInitiated) {
                            let reader = try FileHandle(forReadingFrom: file)
                            defer { try? reader.close() }
                            try reader.seek(toOffset: UInt64(i * partBytes))
                            FileManager.default.createFile(atPath: partURL.path, contents: nil)
                            let writer = try FileHandle(forWritingTo: partURL)
                            defer { try? writer.close() }
                            var remaining = length
                            while remaining > 0 {
                                let chunk = try reader.read(upToCount: min(copyBufSize, remaining)) ?? Data()
                                if chunk.isEmpty { throw RelayError.unreachable }
                                try writer.write(contentsOf: chunk)
                                remaining -= chunk.count
                            }
                        }.value
                        let partEndpoint = base.appendingPathComponent("parts/\(i)")
                        guard Relay.allowed(partEndpoint) else { throw RelayError.unreachable }
                        var req = URLRequest(url: partEndpoint, timeoutInterval: 45)
                        req.httpMethod = "PUT"
                        req.setValue("Bearer \(self.cfg.token)", forHTTPHeaderField: "Authorization")
                        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                        var attempt = 0
                        while true {
                            let started = CFAbsoluteTimeGetCurrent()
                            do {
                                let (s, pinned) = try Relay.route(partEndpoint, pin: self.cfg.pin)
                                let tag = TaskTag { bytesSent, totalSent, _ in
                                    let now = CFAbsoluteTimeGetCurrent()
                                    let emit: UploadProgress? = state.lock.withLock {
                                        state.inFlightBytes[i] = min(Int64(length), max(0, totalSent))
                                        state.speedWindowBytes += max(0, bytesSent)
                                        let sdt = now - state.speedWindowStart
                                        if sdt >= 1.0 {
                                            state.window.observeSpeed(Double(state.speedWindowBytes) / sdt)
                                            state.speedWindowBytes = 0
                                            state.speedWindowStart = now
                                        }
                                        guard now - state.lastEmit >= 0.25 else { return nil }
                                        state.lastEmit = now
                                        return state.snapshot(stage: .uploading)
                                    }
                                    if let emit { onProgress?(emit) }
                                }
                                let (data, resp): (Data, URLResponse)
                                do {
                                    (data, resp) = try await s.upload(for: req, fromFile: partURL, delegate: tag)
                                } catch {
                                    if let pinned, pinned.refused(tag.id) { throw RelayError.untrusted }
                                    throw Relay.wrap(error)
                                }
                                try Relay.check(resp, data)
                                return .done(i, Int64(length), max(0.001, CFAbsoluteTimeGetCurrent() - started))
                            } catch RelayError.unreachable where attempt < maxPartRetries {
                                attempt += 1
                                let delay = Relay.retryDelay(for: attempt)
                                let retrySnap: UploadProgress = state.lock.withLock {
                                    state.inFlightBytes.removeValue(forKey: i)
                                    state.window.recordFailure()
                                    return state.snapshot(stage: .retrying(
                                        part: i + 1, totalParts: count, attempt: attempt,
                                        maxAttempts: maxPartRetries, waitSeconds: Int(delay.rounded())
                                    ))
                                }
                                onProgress?(retrySnap)
                                try await Task.sleep(for: .seconds(delay))
                                // Reconcile with relay: if the part already landed before the connection dropped, skip re-upload!
                                if let latest = await self.uploadedParts(job: job, name: name), latest[i] == length {
                                    return .done(i, Int64(length), 0.001)
                                }
                            } catch RelayError.http(let code, _) where code == 404 || code == 405 {
                                throw ClipRelayError.noParts(file: name, code: code)
                            } catch RelayError.unreachable {
                                throw ClipRelayError.interrupted(maxPartRetries)
                            }
                        }
                    }
                }
            }

            pump()
            while let result = try await group.next() {
                active -= 1
                switch result {
                case let .done(partIndex, bytes, dur):
                    let (doneNow, snap): (Int, UploadProgress) = state.lock.withLock {
                        state.inFlightBytes.removeValue(forKey: partIndex)
                        state.doneParts += 1
                        state.doneBytes += bytes
                        state.window.recordSuccess(bytes: bytes, duration: dur)
                        state.lastEmit = CFAbsoluteTimeGetCurrent()
                        return (state.doneParts, state.snapshot(stage: .uploading))
                    }
                    progress?(doneNow, count)
                    onProgress?(snap)
                }
                pump()
            }
        }

        let assemblingSnap: UploadProgress = state.lock.withLock {
            state.snapshot(stage: .assembling(totalParts: count))
        }
        onProgress?(assemblingSnap)

        let body = try JSONSerialization.data(withJSONObject: ["parts": count, "bytes": total])
        var attempt = 0
        while true {
            do {
                _ = try await Relay.send(base.appendingPathComponent("complete"), method: "POST", body: body, type: "application/json",
                                         token: cfg.token, timeout: 300, pin: cfg.pin)
                return
            } catch RelayError.unreachable where attempt < 4 {
                attempt += 1
                try await Relay.again(attempt)
            }
        }
    }

    func submit(job: String, manifest: [String: Any]) async throws {
        if await MainActor.run(body: { PublishRun.takenBack.contains(job) }) { throw CancellationError() }
        var manifest = manifest
        // `-pfDry YES` (a demo run only): every job asks the 发布机 for a 试运行, so a test through the real 发布机 stops before
        // the platform's 发布 button and nothing goes out.
        #if DEBUG
        if DemoSeed.enabled && UserDefaults.standard.bool(forKey: "pfDry") { manifest["dry"] = true }
        #endif
        if let c = viaCloud { return try await c.submit(job: job, manifest: manifest) }
        let d = try JSONSerialization.data(withJSONObject: manifest)
        var attempt = 0
        while true {
            do {
                _ = try await Relay.send(cfg.url.appendingPathComponent("jobs/\(job)"), method: "POST", body: d,
                                         type: "application/json", token: cfg.token, timeout: 40, pin: cfg.pin)
                return
            } catch RelayError.unreachable {
                // Sent or not, nobody knows (the answer may be what got lost).
                guard attempt < 2 else { throw RelayError.uncertain }
                attempt += 1
                do { try await Relay.again(attempt) } catch { throw RelayError.uncertain }
            } catch RelayError.http(409, let why) where attempt > 0 {
                // The try before got through and only its answer was lost: the job is in already.
                guard let st = try? await self.job(job) else { throw RelayError.uncertain }
                if st.state != "uploading", st.state != "cancelled" { return }
                throw RelayError.http(409, why)
            } catch let e as RelayError where attempt == 0 && e.nothingTaken {
                // The relay's own answer, or this request's own connection refused before it was sent.
                throw e
            } catch {
                throw RelayError.uncertain
            }
        }
    }

    /// Takes back a job. False: done, nothing is going on. True: the Mac was already filling it in and is stopping it (202;
    /// the job turns cancelled a few seconds later, or says 已点发布 if it got to pressing it first).
    @discardableResult
    func cancel(job: String) async throws -> Bool {
        if let cid = await MainActor.run(body: { SpaceCommandTracker.shared.commandID(for: job) }),
           let client = await MainActor.run(body: { SpaceSync.shared.serverClient }) {
            try? await client.cancelCommand(cid)
            await MainActor.run { SpaceCommandTracker.shared.remove(jobID: job) }
            // Also try cancelling any already-submitted job on the target publisher (ignore 404).
            _ = try? await call("jobs/\(job)", method: "DELETE")
            return false
        }
        if let c = viaCloud { try await c.cancel(job: job); return false }
        let answer = try await call("jobs/\(job)", method: "DELETE")
        return (try? JSONSerialization.jsonObject(with: answer) as? [String: Any])?["cancelling"] as? Bool == true
    }

    func job(_ id: String) async throws -> RelayJob {
        if let c = viaCloud { return try await c.job(id) }
        return try JSONDecoder().decode(RelayJob.self, from: try await call("jobs/\(id)"))
    }

    /// The code job `id` waits on for `platform` (PNG, as the 发布机 cut it from the platform's page), while it waits.
    func scanCode(_ id: String, platform: String) async throws -> Data {
        if viaCloud != nil { throw RelayError.http(404, "") }
        return try await call("jobs/\(id)/scan/\(platform)", timeout: 15)
    }

    func worker(timeout: TimeInterval = 15) async throws -> RelayWorker {
        if let c = viaCloud { return try await c.worker() }
        return try JSONDecoder().decode(RelayWorker.self, from: try await call("worker", timeout: timeout))
    }

    /// An iPad's line through a 自建服务器 for this phone (asked of the iPad itself, on its Wi-Fi).
    func twinLine() async throws -> RelayTwin {
        try JSONDecoder().decode(RelayTwin.self, from: try await call("me/relay", timeout: 20))
    }

    /// Asks the 发布机 to look at its logins again (once a minute at most; the relay keeps the first).
    /// `saved`: 刷新 on a device 发布机's 小红书 accounts: its 切换账号 list is read again too.
    func checkLogins(saved: Bool = false) async throws {
        if let c = viaCloud { return try await c.checkLogins(saved: saved) }
        _ = try await call("worker/check-logins", method: "POST", body: Data((saved ? #"{"saved":true}"# : "{}").utf8),
                           type: "application/json", timeout: 15)
    }

    /// A platform account's avatar, as the 发布机 read it.
    func avatar(_ platform: String, account: String? = nil) async throws -> Data {
        if let c = viaCloud { return try await c.avatar(platform, account: account) }
        if let account, account != RelayAccount.main { return try await call("worker/avatar/\(platform)/\(account)", timeout: 15) }
        return try await call("worker/avatar/\(platform)", timeout: 15)
    }

    /// Asks a device 发布机 to switch `platform` (小红书) to an account kept in its 切换账号 list. `id` names this ask, so the same
    /// ask sent twice is one switch. How it goes is in `worker().switching`.
    func switchAccount(_ platform: String, name: String, number: String?, id: String) async throws {
        if let c = viaCloud { return try await c.switchAccount(platform, name: name, number: number, id: id) }
        var b: [String: Any] = ["platform": platform, "name": name, "id": id]
        if let number { b["number"] = number }
        _ = try await call("worker/switch", method: "POST", body: try JSONSerialization.data(withJSONObject: b), type: "application/json", timeout: 20)
    }

    /// Takes an added account off the 发布机 (its browser profile is deleted there). 409 when posts waiting still name it,
    /// unless `force`.
    func removeAccount(_ platform: String, _ account: String, force: Bool = false) async throws {
        var b: [String: Any] = ["platform": platform, "account": account]
        if force { b["force"] = true }
        _ = try await call("worker/accounts/remove", method: "POST", body: try JSONSerialization.data(withJSONObject: b), type: "application/json", timeout: 20)
    }

    func use(_ platform: String, account: String, kinds: [String] = ["photo", "video"]) async throws {
        if let c = viaCloud { return try await c.use(platform, account: account, kinds: kinds) }
        let b: [String: Any] = ["platform": platform, "account": account, "kinds": kinds]
        _ = try await call("worker/use", method: "POST", body: try JSONSerialization.data(withJSONObject: b), type: "application/json", timeout: 20)
    }

    /// Starts logging into `platform` on the 发布机 from here (`method`: "qr" or "sms"; on an iPad the app opens there).
    func startLogin(_ platform: String, method: String, phone: String? = nil, account: String? = nil) async throws -> String {
        if let c = viaCloud { return try await c.startLogin(platform, account: account) }
        var b: [String: Any] = ["platform": platform, "method": method]
        if let phone { b["phone"] = phone }
        // "new": an account added (a browser profile of its own); an added one's id: logged in again. None: the 发布机's own.
        if let account, account != RelayAccount.main { b["account"] = account }
        let r = try await call("worker/login", method: "POST", body: try JSONSerialization.data(withJSONObject: b), type: "application/json", timeout: 20)
        return (try JSONSerialization.jsonObject(with: r) as? [String: Any])?["id"] as? String ?? ""
    }

    func login(_ id: String) async throws -> RelayLogin {
        if let c = viaCloud { return try await c.login(id) }
        return try JSONDecoder().decode(RelayLogin.self, from: try await call("worker/login/\(id)", timeout: 15))
    }

    func loginQR(_ id: String) async throws -> Data {
        if let c = viaCloud { return try await c.loginQR(id) }
        return try await call("worker/login/\(id)/qr", timeout: 15)
    }

    func loginCode(_ id: String, _ code: String) async throws {
        _ = try await call("worker/login/\(id)/code", method: "POST", body: try JSONSerialization.data(withJSONObject: ["code": code]),
                           type: "application/json", timeout: 15)
    }

    func cancelLogin(_ id: String) async throws {
        if let c = viaCloud { return try await c.cancelLogin(id) }
        _ = try await call("worker/login/\(id)/cancel", method: "POST", body: Data("{}".utf8), type: "application/json", timeout: 15)
    }

    /// This phone takes itself off the 发布机 (移除): its token stops working at once.
    func leave() async throws {
        // A 发布机 found through iCloud has no token of this phone's to take back.
        if cfg.cloud == true { return }
        _ = try await call("me", method: "DELETE", timeout: 15)
    }

    /// The built-in token swapped for this phone's own.
    func upgrade(phone: PhoneInfo) async throws -> RelayIssued {
        let body = try JSONSerialization.data(withJSONObject: ["phone": ["name": phone.name, "model": phone.model]])
        return try JSONDecoder().decode(RelayIssued.self, from: try await call("devices/upgrade", method: "POST", body: body,
                                                                                type: "application/json", timeout: 20))
    }

}

@MainActor
final class Machine: ObservableObject {
    static let shared = Machine()
    static var defaultAccounts: [String: String]?

    enum Status: Equatable {
        /// Nothing paired.
        case unpaired
        /// Paired, not heard from yet.
        case connecting
        /// Reported in the last 3 minutes (`busy`: publishing something now).
        case online
        /// Not heard from for 3 minutes: off, asleep or without network. Posts wait for it.
        case offline
        /// The phone cannot reach the relay: its network, a proxy, Cloudflare. Not the Mac's doing.
        case unreachable
        /// This phone's token was revoked on the Mac, or is not on this phone (a new phone): pair again.
        case invalid
    }

    @Published private(set) var status: Status
    /// What the relay last said about the Mac.
    @Published private(set) var reported: RelayWorker?
    @Published private(set) var standIn: PairedPublisher?
    /// Why a paired one capable of it was not taken ("「iPad」现在不在线"); nil when none was passed over.
    @Published private(set) var standInWhy: String?
    private var standInWay: Way?
    @Published private(set) var liveVia: PairedPublisher?
    /// Why a paired one capable of 实况 was not taken; nil when none was passed over.
    @Published private(set) var liveWhy: String?
    private var liveWay: Way?
    /// 重新检查 asked and not answered yet.
    @Published private(set) var checking = false
    /// Last time it was asked, the 发布机 on this Wi-Fi network showed another certificate than the one paired with
    /// (`.invalid` then: pair again, from its QR code).
    @Published private(set) var untrusted = false
    /// The way the 发布机 answered: the same Wi-Fi network, the server, or iCloud (the one chosen in 设置). Nil when it did not.
    @Published private(set) var way: Way?
    /// Why the way that is to be used does not work, when `status` is `.unreachable`: which way, which step.
    @Published private(set) var problem: RouteProblem?
    private var last = Date.distantPast
    /// The one leading when it was last asked.
    private var readFor: String?
    /// The others whose logins are being checked again (`checkLogins(of:)`).
    @Published private(set) var checkingOthers: Set<String> = []

    /// New posts go through iCloud 同步.
    var viaCloud: Bool { way == .icloud }

    private init() {
        status = Relay.shared == nil ? (PublisherBook.shared.current != nil ? .invalid : .unpaired) : .connecting
    }

    var configured: Bool { Relay.shared != nil }
    var onLAN: Bool { PublisherBook.shared.current?.onLAN == true }
    /// For the screens that only ask on or off: true online, false offline, nil otherwise.
    var online: Bool? { status == .online ? true : status == .offline ? false : nil }
    /// The name this phone lists it under (as it was paired), so the list, its accounts and the messages say the same; what it
    /// reports itself only when none is paired.
    var name: String { PublisherBook.shared.current?.name ?? reported?.name ?? "发布机" }
    var logins: [String: Bool] { reported?.logins ?? [:] }
    var loginsChecked: Date? { reported?.loginsChecked }
    var lastSeen: Date? { reported?.lastSeen }
    var busy: Bool { status == .online && reported?.busy == true }
    /// ego lite is waiting on a browser prompt on the Mac.
    var attentionText: String? { Self.attentionText(for: reported) }

    static func attentionText(for worker: RelayWorker?) -> String? {
        guard let reason = worker?.attention else { return nil }
        let name = worker?.name ?? "发布机"
        if reason == "browser_in_use" { return "\(name) 的浏览器正在被人操作，操作完会自动接回" }
        // Older workers sent the same flag for a handoff and a permission request.
        if reason == "permission_prompt" { return "\(name) 正在等待浏览器恢复控制" }
        let prefix = "permission_prompt:"
        guard reason.hasPrefix(prefix) else { return nil }
        let kind = String(reason.dropFirst(prefix.count))
        let names = ["location access": "获取位置", "notifications": "发送通知", "camera access": "使用摄像头",
                     "microphone access": "使用麦克风"]
        return "请在\(name) 的 ego lite 中处理「\(names[kind] ?? kind)」权限框"
    }
    /// What the 发布机 last said it publishes beyond the web platforms (`PublisherCan`); none from a Mac or an older relay.
    var can: [String] { Self.can(reported, kind: kind) }

    /// What a 发布机 publishes beyond the web platforms, from what it said of itself and what it is.
    static func can(_ w: RelayWorker?, kind: String?) -> [String] {
        if let c = w?.can, !c.isEmpty { return c }
        // Reached through the 中转站, which does not pass `can` on: an iPad still is one.
        if kind == "ipad" || kind == "iphone" { return [PublisherCan.moments, PublisherCan.xhsLive] }
        if account(w, Platform.mo.rawValue)?.state == .in { return [PublisherCan.moments] }
        return []
    }
    /// What it is ("macmini", "ipad"…), as it says or as it said last.
    var kind: String? { reported?.kind ?? PublisherBook.shared.current?.kind }
    /// The platforms it logs into and publishes, in order.
    var platforms: [String] { Self.platforms(reported, can: can) }

    static func platforms(_ w: RelayWorker?, can: [String]) -> [String] {
        if let p = w?.platforms, !p.isEmpty {
            // A Mac that reports a 微信 account (installed, in or out) lists it too, whatever the server's list says.
            return p.contains("mo") || w?.accounts?["mo"] == nil ? p : p + ["mo"]
        }
        return PublisherCan.isDevice(can) ? ["mo", "xhs"] : ["xhs", "dy", "sph"]
    }
    var takesMoments: Bool { (PublisherBook.shared.current != nil || Self.demoRelay) && can.contains(PublisherCan.moments) }

    /// 朋友圈 photos go to a 发布机 to post (the one picked, or the paired one that stands in for it) and not to the phone's album.
    var momentsGoTo: Bool { takesMoments || standIn != nil }

    /// Why 朋友圈 is not posted by the 发布机 picked, in words ("「Mac mini」上没有检测到已登录的微信"); nil when it is, when
    /// another one paired posts it (`standIn`), or when nothing is paired (said elsewhere).
    var momentsWhyNot: String? {
        guard PublisherBook.shared.current != nil || Self.demoRelay, !momentsGoTo else { return nil }
        return momentsWhyBase + (standInWhy.map { "，\($0)" } ?? "")
    }

    /// "「Mac mini」上没有检测到已登录的微信": why the one picked does not post 朋友圈 itself.
    var momentsWhyBase: String {
        let who = "「\(name)」"
        switch account(Platform.mo.rawValue)?.state {
        case .some(.out): return "\(who)上的微信还没有登录"
        case .some(.unknown): return "\(who)上没有检测到微信：" + (account(Platform.mo.rawValue)?.why ?? "没能读到账号")
        default: return "\(who)上没有检测到已登录的微信"
        }
    }

    /// Whether a 发布机 posts 朋友圈, from what it said of itself (the same rule as `can`): an iPad does, a Mac when it is
    /// logged in to WeChat.
    static func postsMoments(_ w: RelayWorker?, kind: String?) -> Bool {
        if let c = w?.can, !c.isEmpty { return c.contains(PublisherCan.moments) }
        if (w?.kind ?? kind) == "ipad" || (w?.kind ?? kind) == "iphone" { return true }
        return w?.accounts?[Platform.mo.rawValue]?.state == .in
    }

    /// Whether a 发布机 fills 小红书实况 in (an iPad or iPhone; a Mac does not).
    static func postsLive(_ w: RelayWorker?, kind: String?) -> Bool {
        if let c = w?.can, !c.isEmpty { return c.contains(PublisherCan.xhsLive) }
        let k = w?.kind ?? kind
        return k == "ipad" || k == "iphone"
    }

    /// What the 发布机 `relay` goes to says it publishes (`PublisherCan`): one paired beside the one picked as it answered
    /// last, else the one picked.
    func can(of relay: Relay?) -> [String] { can(publisher: relay?.cfg.publisher) }

    /// The same, by the paired 发布机's id (`PairedPublisher.id`).
    func can(publisher id: String?) -> [String] {
        if let id, let o = others.first(where: { $0.publisher.id == id }) {
            return Self.can(o.reading.reported, kind: o.publisher.kind)
        }
        return can
    }

    /// The 发布机 `relay` goes to posts a 音乐图集 (`PublisherCan.xhsAlbum`): only one that says so; an iPad of before
    /// would post the photos without the song.
    func postsAlbum(_ relay: Relay?) -> Bool { can(of: relay).contains(PublisherCan.xhsAlbum) }

    /// Asks the other paired 发布机 which of them does what the one picked cannot: 朋友圈 (a Mac with no WeChat logged in) and
    /// 小红书实况 (a Mac): for each, the first that can and is online. One that can but is not online is said (`standInWhy`,
    /// `liveWhy`): 朋友圈 then goes to the album, and 实况 is not sent.
    func refreshStandIn() async {
        let book = PublisherBook.shared
        let needMoments = !takesMoments, needLive = !takesLive
        guard book.current != nil, book.lineup.count > 1 else {
            clearStandIns()
            return
        }
        let gen = generation
        var moments: (PairedPublisher, Way?)?
        var live: (PairedPublisher, Way?)?
        var momentsOff: String?
        var liveOff: String?
        var read: [Other] = []
        for p in book.lineup.dropFirst() {
            guard let r = await Self.read(p, direct: Relay.paired(p), route: CloudSync.shared.effective) else { return }
            if let w = r.reported, let d = r.direct { Self.learned(w, from: d, for: p) }
            UsedPlatforms.note(p.id, r.reported)
            read.append(Other(publisher: p, reading: r))
            let off = "「\(p.name)」现在不在线"
            if needMoments, Self.postsMoments(r.reported, kind: p.kind) {
                if r.status == .online { if moments == nil { moments = (p, r.way) } } else { momentsOff = momentsOff ?? off }
            }
            if needLive, Self.postsLive(r.reported, kind: p.kind) {
                if r.status == .online { if live == nil { live = (p, r.way) } } else { liveOff = liveOff ?? off }
            }
        }
        guard gen == generation else { return }
        standIn = moments?.0
        standInWay = moments?.1
        standInWhy = moments == nil ? momentsOff : nil
        liveVia = live?.0
        liveWay = live?.1
        liveWhy = live == nil ? liveOff : nil
        others = read
    }

    private func clearStandIns() {
        standIn = nil
        standInWhy = nil
        liveVia = nil
        liveWhy = nil
        others = []
    }

    /// A 发布机 paired beside the one picked, as it answered when last asked (`refreshStandIn`).
    struct Other {
        let publisher: PairedPublisher
        let reading: Reading
    }
    @Published private(set) var others: [Other] = []

    /// The way to another paired 发布机, as it answered when last asked; nil when it is not one of them.
    func relay(toOther p: PairedPublisher) -> Relay? {
        guard let o = others.first(where: { $0.publisher.id == p.id }) else { return nil }
        return relay(to: p, way: o.reading.way)
    }

    /// The way to a paired 发布机 beside the one picked, as it answered just now (the same ways as `Relay.reaching`).
    private func relay(to p: PairedPublisher, way: Way?) -> Relay? {
        switch way {
        case .icloud?: return Relay.cloud(p)
        case .server? where p.onLAN: return PublisherBook.shared.serverPairing(for: p).flatMap(Relay.paired)
        default: return Relay.paired(p)
        }
    }

    /// Where 朋友圈 goes when the one picked cannot post it.
    var standInRelay: Relay? { standIn.flatMap { relay(to: $0, way: standInWay) } }
    /// Where 小红书实况 goes when the one picked cannot fill it in.
    var liveRelay: Relay? { liveVia.flatMap { relay(to: $0, way: liveWay) } }
    /// A demo run on a test relay counts as paired (debug builds only).
    private static var demoRelay: Bool {
        #if DEBUG
        return DemoSeed.testRelay != nil
        #else
        return false
        #endif
    }

    var takesLive: Bool { PublisherBook.shared.current != nil && can.contains(PublisherCan.xhsLive) }

    /// 小红书实况 goes to a 发布机 that can fill it in: the one picked, or the paired one beside it (`liveVia`).
    var liveGoTo: Bool { takesLive || liveVia != nil }

    private var generation = 0

    /// Forgets what was heard: another publisher now, or the same one paired again, or another way chosen.
    func reset() {
        generation += 1
        reported = nil
        status = .connecting
        untrusted = false
        way = nil
        problem = nil
        clearStandIns()
        last = .distantPast
    }

    struct Reading {
        var status: Status
        var reported: RelayWorker?
        var untrusted = false
        /// The way that answered; nil when none did.
        var way: Way?
        /// Why the way that is to be used does not work, when `status` is `.unreachable`.
        var problem: RouteProblem?
        /// The pairing that answered directly (to learn what it says of itself).
        var direct: Relay?
        /// The paired 发布机 it is about (`PairedPublisher.id`): whose of this phone's jobs it can be working on. Set where it is shown.
        var publisher: String?

        static func stopped(_ why: RouteProblem) -> Reading { Reading(status: .unreachable, problem: why) }
    }

    static func read(_ p: PairedPublisher?, direct: Relay?, route: OffNetworkRoute?) async -> Reading? {
        var tryDirect = true
        if let p {
            // An iCloud entry, or iCloud chosen for one paired with a server, is not asked through its pairing.
            if p.cloudOnly { tryDirect = false } else if !p.onLAN, route == .icloud { tryDirect = false }
            #if DEBUG
            if p.onLAN, DemoSeed.awayFromLAN { tryDirect = false }
            #endif
        }
        if tryDirect {
            guard let direct else { return Reading(status: .invalid) }
            do {
                let w = try await direct.worker()
                return Reading(status: w.online ? .online : .offline, reported: w, way: direct.cfg.way, direct: direct)
            } catch RelayError.revoked {
                return Reading(status: .invalid)
            } catch RelayError.untrusted {
                return Reading(status: .invalid, untrusted: true)
            } catch is CancellationError {
                return nil
            } catch {
                // A server that does not answer is the way, and not working. One paired on a Wi-Fi network that does not answer
                // is a phone on another network: the way chosen for that, below.
                guard p?.onLAN == true else { return .stopped(.serverUnreachable) }
            }
        }
        guard let p else { return .stopped(.serverUnreachable) }
        switch route {
        case .icloud?: return await viaICloud(p)
        case .server?: return await viaServer(p)
        case nil: return .stopped(.notChosen)
        }
    }

    /// Answers through the server, for a 发布机 not reached on the Wi-Fi network (or only found through iCloud): its place on
    /// the server when it has one, and no other way when it has none.
    private static func viaServer(_ p: PairedPublisher) async -> Reading? {
        if p.cloudOnly { return .stopped(.onlyICloud) }
        var line = PublisherBook.shared.serverPairing(for: p)
        if line == nil, p.onLAN {
            // An iPad paired on the Wi-Fi network, not reached on it: looked for on the servers this phone knows, with that
            // same pairing (`ServerLine`).
            switch await ServerLine.find(for: p) {
            case .found(let t): line = t
            case .unreachable: return .stopped(.serverUnreachable)
            case .none: break
            }
        }
        guard let s = line, let relay = Relay.paired(s) else { return .stopped(.serverNotPaired) }
        do {
            let w = try await relay.worker()
            return Reading(status: w.online ? .online : .offline, reported: w, way: .server)
        } catch RelayError.revoked {
            return Reading(status: .invalid)
        } catch is CancellationError {
            return nil
        } catch {
            return .stopped(.serverUnreachable)
        }
    }

    /// Answers through iCloud (设置 → 不在同一 Wi-Fi 网络时): what the 发布机 last wrote there.
    private static func viaICloud(_ p: PairedPublisher) async -> Reading? {
        let account = await CloudSync.shared.checkAccount()
        guard account == .available else { return .stopped(.icloud(account)) }
        do {
            let w = try await Relay.cloud(p).worker()
            guard w.lastSeen != nil else { return .stopped(.icloudSilent) }
            // OneFlow on that Mac is the 发布机 and takes posts from the server only: said, and nothing goes into iCloud for it
            // (never moved to the server unasked, as above).
            if w.can?.contains(PublisherCan.serverOnly) == true {
                return Reading(status: .unreachable, reported: w, problem: .onlyServer)
            }
            return Reading(status: w.online ? .online : .offline, reported: w, way: .icloud)
        } catch {
            return .stopped(.icloud(.unavailable))
        }
    }

    /// The paired 发布机, asked now (`read`), and what was heard kept here.
    func refresh(force: Bool = false) async {
        let book = PublisherBook.shared
        guard let direct = Relay.shared else {
            status = book.current != nil ? .invalid : .unpaired
            reported = nil
            way = nil
            problem = nil
            clearStandIns()
            return
        }
        // Another one leads now (a Mac paired beside an iPad, or one found to be an iPad): what was heard is of the one before.
        if readFor != book.current?.id {
            readFor = book.current?.id
            reset()
        }
        if !force && Date().timeIntervalSince(last) < 20 { return }
        last = Date()
        if status == .unpaired { status = .connecting }
        let gen = generation
        guard let r = await Machine.read(book.current, direct: direct, route: CloudSync.shared.effective), gen == generation else { return }
        if let p = book.current { UsedPlatforms.note(p.id, r.reported) }
        reported = r.reported
        untrusted = r.untrusted
        way = r.way
        problem = r.problem
        status = r.status
        if let w = r.reported, let d = r.direct { learn(w, from: d) }
        await refreshStandIn()
    }

    static func learned(_ w: RelayWorker, from relay: Relay, for p: PairedPublisher) {
        let book = PublisherBook.shared
        guard relay.cfg.publisher == p.id, book.publisher(p.id) != nil else { return }
        if let k = w.kind { book.setKind(k, for: p.id) }
        if p.onLAN, w.relay == true, book.twin(of: p) == nil { Task { await shared.keepServerLine(of: p, from: relay) } }
    }

    private func learn(_ w: RelayWorker, from relay: Relay) {
        let book = PublisherBook.shared
        guard let p = book.current, relay.cfg.publisher == p.id else { return }
        if let k = w.kind { book.setKind(k, for: p.id) }
        if p.onLAN, w.relay == true, book.twin(of: p) == nil { Task { await keepServerLine(of: p, from: relay) } }
    }

    /// An iPad with a line through a 自建服务器: this phone's token for it, asked over the (pinned, paired) Wi-Fi
    /// connection and kept as its server pairing. Tried again at the next refresh when it could not be had.
    private func keepServerLine(of p: PairedPublisher, from direct: Relay) async {
        guard book(p), let t = try? await direct.twinLine(), t.relay.scheme == "https", !t.token.isEmpty, Relay.allowedTwin(t.relay),
              PublisherBook.shared.twin(of: p) == nil else { return }
        let twin = PairedPublisher(publisher: t.publisher, name: p.name, relay: t.relay, device: t.device, deviceName: p.deviceName,
                                   paired: Date(), kind: p.kind ?? "ipad", twin: p.id)
        PublisherBook.shared.addTwin(twin, token: t.token)
    }

    private func book(_ p: PairedPublisher) -> Bool { PublisherBook.shared.publisher(p.id) != nil }

    /// Just paired: what the Mac says now, then it is asked to look at its logins, so the whole way through is known to
    /// work, not only the relay.
    func pairedNow(_ id: String? = nil) async {
        await refresh(force: true)
        await checkLogins(of: id)
    }

    static func justChecked(_ name: String, _ at: Date?) -> String? {
        guard let at else { return nil }
        let ago = Date().timeIntervalSince(at)
        guard ago < 60 else { return nil }
        return "「\(name)」\(ago < 10 ? "刚刚" : "\(Int(ago)) 秒前")检查过账号，上面就是最新结果"
    }

    @discardableResult
    func checkLogins(of id: String?) async -> String? {
        guard let s = spot(id) else { return nil }
        if s.lead { return await checkLogins() }
        guard let relay = s.relay else { return RelayError.notConfigured.localizedDescription }
        guard !checkingOthers.contains(s.id) else { return nil }
        if let just = Self.justChecked(s.name, s.loginsChecked) {
            // Still asked: it looks again once its minute is up (a login made meanwhile is seen then), not waited for here.
            try? await relay.checkLogins()
            await refresh(force: true)
            return just
        }
        checkingOthers.insert(s.id)
        defer { checkingOthers.remove(s.id) }
        let before = s.loginsChecked
        do {
            try await relay.checkLogins()
        } catch RelayError.http(404, _) {
            return "发布机还不支持重新检查，需先更新发布程序"
        } catch is CancellationError {
            return nil
        } catch {
            return error.localizedDescription
        }
        for _ in 0..<25 {
            try? await Task.sleep(for: .seconds(3))
            if Task.isCancelled { return nil }
            await refresh(force: true)
            guard let now = spot(id) else { return nil }
            if now.status == .offline { return "\(now.name)离线了，这次没查成" }
            if now.status != .online { return nil }
            if let c = now.loginsChecked, c != before { return nil }
        }
        return "\(s.name)还没回报结果，过会儿下拉刷新看看"
    }

    @discardableResult
    func checkLogins() async -> String? {
        guard let relay = Relay.reaching else { return RelayError.notConfigured.localizedDescription }
        guard !checking else { return nil }
        if let just = Self.justChecked(name, loginsChecked) {
            try? await relay.checkLogins()
            await refresh(force: true)
            return just
        }
        checking = true
        defer { checking = false }
        let before = loginsChecked
        do {
            try await relay.checkLogins()
        } catch RelayError.http(404, _) {
            return "发布机还不支持重新检查，需先更新发布程序"
        } catch is CancellationError {
            return nil
        } catch {
            return error.localizedDescription
        }
        for _ in 0..<25 {
            try? await Task.sleep(for: .seconds(3))
            if Task.isCancelled { return nil }
            await refresh(force: true)
            if status == .offline { return "\(name)离线了，这次没查成" }
            // 连不上自建服务器 or 配对失效: the page says so itself.
            if status != .online { return nil }
            if let now = loginsChecked, now != before { return nil }
        }
        return busy ? "\(name)暂时忙，空闲后会接着查，过会儿再看" : "\(name)还没回报结果，过会儿下拉刷新看看"
    }
}

/// Keeps publish records in step with the Mac.
enum StatusSync {
    @MainActor private static var refreshing = Set<String>()

    /// Follows submitted work even after the sheet is closed. SwiftUI cancels this on backgrounding
    /// or when the final record settles. Each read uses the route saved at submission.
    @MainActor static func follow(_ store: Store) async {
        while !Task.isCancelled && (!store.activeRecords.isEmpty || !store.unsettledRecords.isEmpty) {
            await refreshAll(store)
            try? await Task.sleep(for: .seconds(store.activeRecords.isEmpty ? 20 : 3))
        }
    }

    /// What the 发布机 is doing with a job, said for its row.
    static func stage(_ d: RelayDoing) -> String? {
        switch d.step {
        case "fetch": return "正在接收稿件" + (d.percent.map { " \($0)%" } ?? "")
        case "run": return d.dry == true ? "试运行，只填写、不发布" : "正在发布"
        default: return nil
        }
    }

    @MainActor
    static func apply(_ job: RelayJob, to record: PubRecord) -> PubRecord {
        var r = record
        // 朋友圈 only from a 发布机 it was handed to (an iPad): one kept on the phone is the phone's to say.
        for (k, v) in job.platforms where k != Platform.mo.rawValue || record.publisher != nil {
            let state = PubState(rawValue: v.state) ?? .queued
            let waiting = state == .queued || state == .running
            var p = PubPlatform(state: state, message: v.message, url: v.url)
            // Where it stands in the queue, or what is being done with it: only while it goes on, never kept.
            if waiting, state == .queued, let n = job.ahead { p.ahead = n }
            if waiting, let d = job.doing { p.stage = StatusSync.stage(d) }
            if state == .running, let phase = v.phase { p.phase = phase }
            if state == .running, let t = v.scan {
                // A code to scan: said in the 发布机's words; the code itself shows in the chip's detail (`ScanCodeCard`).
                p.scan = Date(timeIntervalSince1970: t)
                p.stage = v.message.flatMap { $0.isEmpty ? nil : $0 } ?? "等你扫码"
            } else if state == .running, let phase = v.phase {
                p.stage = phase == "verifying" ? "正在作品后台核实" : "已点发布，等平台回应"
            } else if waiting, job.cancelRequested != nil {
                p.cancelling = true
                p.stage = "正在撤回"
            }
            r.platforms[k] = p
        }
        // Taken back: stop waiting. (One never submitted is `settle`'s: it is closed on the relay first.)
        if job.state == "cancelled" { r = giveUp(r, "已撤回") }
        return r
    }

    @MainActor
    static func settle(_ rec: PubRecord, job: RelayJob, relay: Relay) async -> PubRecord? {
        guard job.state == "uploading" else { return apply(job, to: rec) }
        guard Date().timeIntervalSince(rec.at) > 600 else { return nil }
        do {
            try await relay.cancel(job: rec.id)
        } catch {
            // Taken meanwhile (409), or not reached: what it is now shows next time.
            return nil
        }
        return giveUp(rec, "未送达发布机，请重新发布")
    }

    @MainActor
    static func giveUp(_ record: PubRecord, _ message: String) -> PubRecord {
        var r = record
        for (k, v) in r.platforms where v.state.active { r.platforms[k] = PubPlatform(state: .failed, message: message) }
        return r
    }

    /// The record as the relay sees it now; nil when there is nothing new. Asked of the 发布机 it went to only: one no
    /// longer paired here, or whose pairing is gone, is left as it is (it may still go out).
    @MainActor
    static func refresh(_ rec: PubRecord) async -> PubRecord? {
        // 当场发: no 发布机 to ask. Still going while this app runs it; one the app lost (closed, killed) can only be said so.
        if rec.local == true {
            if OnDevicePublisher.shared.owns(rec.id) || PublishRun.inFlight.contains(rec.id) { return nil }
            guard Date().timeIntervalSince(rec.at) > 90 else { return nil }
            return giveUp(rec, "在本机发到一半，OneFlow 被关掉了，没能确认发出去了：请先去平台里看一下，确认没发出再重发")
        }
        // Remote project publish command tracked via Space (origin rendering or local self-publish).
        if SpaceCommandTracker.shared.commandID(for: rec.id) != nil {
            if let updated = await SpaceCommandTracker.shared.refreshRecord(rec) { return updated }
            if SpaceCommandTracker.shared.commandID(for: rec.id) != nil { return nil }
        }
        // Still being made or sent here (including background URLSession uploads): not lost, whatever the relay says yet.
        if Clip.sending.contains(rec.id) || PublishRun.inFlight.contains(rec.id) || BackgroundUploader.shared.isActive(rec.id) { return nil }
        if rec.way == .server, rec.platforms.values.contains(where: { $0.state == .uploading }),
           let pending = PhotoUploadReceipt.read(rec.id) {
            let whereAt = pending.first.map { "第 \($0) 张图片还没确认传完" } ?? "图片已传完，交稿时中断"
            return giveUp(rec, whereAt + "，稿件未提交。请重新发布。")
        }
        guard let relay = Relay.for(rec) else { return nil }
        guard refreshing.insert(rec.id).inserted else { return nil }
        defer { refreshing.remove(rec.id) }
        do {
            let next = await settle(rec, job: try await relay.job(rec.id), relay: relay)
            return next == rec ? nil : next
        } catch let RelayError.http(code, _) where code == 404 {
            guard Date().timeIntervalSince(rec.at) > 120 else { return nil }
            let unsure = rec.platforms.values.contains { RelayError.isUncertain($0.message) }
            return giveUp(rec, unsure ? "没能确认这条有没有发出去：先去平台上看看，再决定要不要重发" : "未送达发布机，请重新发布")
        } catch {
            return nil
        }
    }

    /// What `refreshAll` found, in one line: the one, or how many and the first.
    static func say(_ news: [String]) -> String? {
        guard let first = news.first else { return nil }
        return news.count > 1 ? "\(news.count) 条发布要处理，其中\(first)" : first
    }

    /// Every record still going out brought up to date. What turned out to need the person, said once (打开 App 时，顶上
    /// 提示要处理的事): "抖音「林间小路」需处理：…".
    @MainActor @discardableResult
    static func refreshAll(_ store: Store) async -> [String] {
        var news: [String] = []
        // Also those whose outcome is not known yet (the Mac went quiet mid-way): a late result it sends still shows.
        for (pid, post, rec) in store.activeRecords + store.unsettledRecords {
            guard let next = await refresh(rec) else { continue }
            guard store.project(pid)?.post(post)?.records.first(where: { $0.id == rec.id }) == rec else { continue }
            store.setRecord(next, post: post, pid: pid)
            if next.failed, !rec.failed, !next.platforms.values.allSatisfy(\.takenBack), let p = store.project(pid), let po = p.post(post) {
                let s = next.state(po.platform)
                let what = p.draft(of: po.id)?.name ?? p.collection(po.cid)?.name ?? p.name
                let why = s?.message ?? next.error ?? ""
                news.append("\(po.platform.label)「\(what)」\(s.map { stateText($0) } ?? "发布失败")" + (why.isEmpty ? "" : "：\(why)"))
            }
        }
        for (pid, post, rec) in store.recentFailedRecords {
            guard let next = await refresh(rec), next.platforms.values.contains(where: \.published) else { continue }
            guard store.project(pid)?.post(post)?.records.first(where: { $0.id == rec.id }) == rec else { continue }
            store.setRecord(next, post: post, pid: pid)
        }
        return news
    }
}
