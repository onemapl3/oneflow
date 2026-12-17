import Foundation
import SwiftUI


/// The way one post went (or goes) to its 发布机, kept on its record so its progress is asked on that way and said in its words.
enum Way: String, Codable, Sendable {
    case lan, server, icloud

    /// "经 iCloud 同步", said beside the 发布机's name.
    var label: String {
        switch self {
        case .lan: return "经同一 Wi-Fi 网络"
        case .server: return Way.after("经")
        case .icloud: return "经 iCloud 同步"
        }
    }

    /// What the relay is called: the official one when that is the way chosen (`CloudSync.choose`), else the person's own.
    nonisolated(unsafe) static var officialChosen = false
    static var serverName: String { officialChosen ? "OneFlow 官方服务器" : "自建服务器" }
    /// `word` and the server's name, with the space Chinese takes before a Latin word ("经 OneFlow 官方服务器", "经自建服务器").
    static func after(_ word: String) -> String { word + (officialChosen ? " " : "") + serverName }
}

extension Way {
    /// The route in a few words, beside a 发布机's state: "在线 · iCloud 同步".
    var short: String {
        switch self {
        case .lan: return "同一 Wi-Fi"
        case .server: return Way.serverName
        case .icloud: return "iCloud 同步"
        }
    }
}

extension RouteProblem {
    /// Where it stops, said once and whole, as the state under a 发布机's name ("连不上自建服务器"); the full sentence is
    /// `message`, on its details page.
    var short: String {
        switch self {
        case .notChosen: return "未选择不在同一 Wi-Fi 时的传送方式"
        case .icloud(let a):
            switch a {
            case .noAccount: return "iCloud 未登录"
            case .restricted: return "iCloud 受限制"
            default: return "连不上 iCloud"
            }
        case .icloudSilent: return "iCloud 里没看到它"
        case .serverNotPaired: return Way.officialChosen ? "发布机还没连上官方服务器" : "自建服务器上还没有它"
        case .serverUnreachable: return Way.after("连不上")
        case .onlyICloud: return "只能经 iCloud，当前选的是自建服务器"
        case .onlyServer: return "只走自建服务器，当前选的是 iCloud 同步"
        }
    }

    /// The same in plain words for the person who pressed 发布 ("手机连不到你的自建服务器").
    var plain: String {
        switch self {
        case .notChosen: return "还没有选择经 iCloud 还是自建服务器传送"
        case .icloud(let a):
            switch a {
            case .noAccount: return "这台设备没有登录 iCloud"
            case .restricted: return "这台设备限制使用 iCloud"
            default: return "手机连不上 iCloud"
            }
        case .icloudSilent: return "iCloud 里没看到它（它可能没开机、没打开 OneFlow，或登录的不是同一个 Apple 账户）"
        case .serverNotPaired: return Way.after("它还没有接上")
        case .serverUnreachable: return Way.officialChosen ? "手机连不上 OneFlow 官方服务器" : "手机连不到你的自建服务器"
        case .onlyICloud: return "它只能经 iCloud 连接，而你选的是自建服务器"
        case .onlyServer: return "它只走自建服务器，不经 iCloud 同步"
        }
    }

    /// Something for the person to do (orange), or the way simply does not carry (red, only for 连不上).
    var needsAction: Bool {
        switch self {
        case .notChosen, .serverNotPaired, .onlyICloud, .onlyServer: return true
        case .icloud(let a): return a == .noAccount || a == .restricted
        case .icloudSilent, .serverUnreachable: return false
        }
    }
}

/// What the person chooses for when the 发布机 is not on the same Wi-Fi network: three ways side by side, the official relay
/// first and recommended, and no fourth: not sending at all would be an app that cannot publish. Nothing is chosen until the
/// person chooses.
enum OffNetworkRoute: String, CaseIterable, Identifiable, Sendable {
    case official, icloud, server

    var id: String { rawValue }

    /// The ways this build offers, in order: the official relay only when it has one (`OfficialRelay.address`).
    static var choices: [OffNetworkRoute] { allCases.filter { $0 != .official || OfficialRelay.offered } }

    /// The one marked 「推荐」: the official relay, or iCloud in a build without one.
    static var recommended: OffNetworkRoute { OfficialRelay.offered ? .official : .icloud }

    var title: String {
        switch self {
        case .official: return "OneFlow 官方服务器"
        case .icloud: return "iCloud 同步"
        case .server: return "自建服务器"
        }
    }

    /// A relay carries both the official and the person's own server.
    var way: Way { self == .icloud ? .icloud : .server }

    /// The small print under the option: what it is, and what has to be ready.
    func detail(on device: String = Dev.bare) -> String {
        switch self {
        case .official:
            // What signing in gets, not how long it keeps things: that is said on the privacy page only.
            return "用 Apple 登录，同一账户的设备自动连上、共享项目，稿件交给发布机发。"
        case .icloud:
            // One line (UI-SPEC §10); whether this device's iCloud is ready is said in the group below when chosen.
            return "经你的 iCloud 传送，发完自动删除；两台设备登录同一 Apple 账户。"
        case .server:
            return "经你自己的服务器传送，扫发布机的配对码自动填好。"
        }
    }
}

/// Why the way that was chosen does not work now, and what to do about it. One line each, saying which way and which step;
/// never a general "发送失败".
enum RouteProblem: Equatable, Sendable {
    /// Not on the 发布机's Wi-Fi network, and no way chosen for that.
    case notChosen
    /// iCloud chosen, and this device cannot use it.
    case icloud(CloudAccount)
    /// iCloud can be used, and the 发布机 has not been heard from there.
    case icloudSilent
    /// The server chosen, and this 发布机 has no server paired.
    case serverNotPaired
    /// The server chosen, and it does not answer.
    case serverUnreachable
    /// The 发布机 is only known through iCloud, and the server is what was chosen.
    case onlyICloud
    case onlyServer

    /// `offWiFi`: the 发布机 was paired on a Wi-Fi network and is not on this one, said first.
    func message(name: String, offWiFi: Bool, device: String = Dev.bare) -> String {
        let lead = offWiFi ? "\(device)与「\(name)」不在同一 Wi-Fi 网络。" : ""
        switch self {
        case .notChosen:
            if OfficialRelay.offered {
                return lead + "还没选不在同一 Wi-Fi 时的传送方式：请在 OneFlow 官方服务器、iCloud 同步、自建服务器中选一种。"
            }
            return lead + "「不在同一 Wi-Fi 网络时」的传送方式还没有选择。请选择 iCloud 同步或自建服务器。"
        case .icloud(let a):
            switch a {
            case .noAccount: return lead + "已选用 iCloud 同步，但这台设备未登录 iCloud，发布稿传送不了。请在系统设置中登录 Apple 账户。"
            case .restricted: return lead + "已选用 iCloud 同步，但此设备限制使用 iCloud，发布稿传送不了。"
            default: return lead + "已选用 iCloud 同步，但 iCloud 暂时连不上，发布稿传送不了。请检查网络后重新连接。"
            }
        case .icloudSilent:
            return lead + "iCloud 可用，但没有看到「\(name)」。请确认它也选择了「iCloud 同步」，并登录了同一个 Apple 账户。"
        case .serverNotPaired:
            if Way.officialChosen {
                return lead + "「\(name)」还没连上 OneFlow 官方服务器。请在「\(name)」的 OneFlow 里打开「当发布机」，用同一个 Apple 账户登录。"
            }
            // One paired on a Wi-Fi network (an iPad) gets its place on the server over that network by itself, once it has one.
            if offWiFi {
                return lead + "已选用自建服务器，但自建服务器上还没有「\(name)」：它还没有接上自建服务器。请在「\(name)」的「当发布机」页确认自建服务器一行显示「在线」，接上后这里会自动连上；或改用 iCloud 同步。"
            }
            return lead + "已选用自建服务器，但「\(name)」还没有配对自建服务器。请在发布机上出示配对码并扫码配对，或改用 iCloud 同步。"
        case .serverUnreachable:
            if Way.officialChosen { return lead + "连不上 OneFlow 官方服务器。请检查网络连接（含 VPN、代理）后再试。" }
            return lead + "连不上自建服务器。请检查网络连接（含 VPN、代理），并确认自建服务器已开启。"
        case .onlyICloud:
            return lead + "「\(name)」只能通过 iCloud 同步连接，而当前选择的是自建服务器。"
        case .onlyServer:
            return lead + "「\(name)」只走自建服务器，不经 iCloud 同步，发布稿经 iCloud 传不到它。请在「不在同一 Wi-Fi 网络时」改选自建服务器。"
        }
    }
}

// MARK: the seam with 发布机 paired on the Wi-Fi network (merge point)
//
// "自建服务器" is reached through a pairing with a server. A 发布机 paired on the Wi-Fi network (an iPad) has its own place on
// the server too: on the branch with the 发布机 page that is its twin (`PairedPublisher.twin`, `PublisherBook.twin(of:)`, taken
// from `GET me/relay` over the authenticated Wi-Fi connection). These two are the only places that know what counts as one, so
// that is all that changes there: `isServer` also says `twin == nil`, `serverPairing(for:)` returns `twin(of: p)` for one on
// the Wi-Fi network.

extension PairedPublisher {
    /// A pairing that reaches its 发布机 through a server: not one on the Wi-Fi network, not one found through iCloud.
    var isServer: Bool { !onLAN && !cloudOnly && twin == nil }
}

extension PublisherBook {
    /// The pairing to use for `p`'s 发布机 when the way chosen is the server: `p` itself when it is one, else its place on the
    /// server, else nil (`RouteProblem.serverNotPaired`).
    func serverPairing(for p: PairedPublisher) -> PairedPublisher? {
        if p.isServer { return p }
        return p.onLAN ? twin(of: p) : nil
    }
}

enum ServerLine {
    enum Found {
        case found(PairedPublisher)
        /// No server this phone knows has it.
        case none
        /// No server answered at all.
        case unreachable
    }

    /// When each 发布机 was last looked for and not found: looked for again after a minute, not at every refresh.
    @MainActor private static var missed: [String: Date] = [:]

    @MainActor
    static func find(for p: PairedPublisher) async -> Found {
        let book = PublisherBook.shared
        if let t = book.twin(of: p) { return .found(t) }
        guard p.onLAN, let token = PublisherKeychain.token(p.id) else { return .none }
        if let m = missed[p.id], Date().timeIntervalSince(m) < 60 { return .none }
        struct Me: Decodable {
            struct Named: Decodable { let id: String; let name: String? }
            let publisher: Named
            let device: Named
        }
        var answered = false
        for server in servers {
            do {
                let data = try await Relay.send(server.appendingPathComponent("me"), method: "GET", body: nil, type: nil, token: token, timeout: 15)
                answered = true
                let me = try JSONDecoder().decode(Me.self, from: data)
                let twin = PairedPublisher(publisher: me.publisher.id, name: p.name, relay: server, device: me.device.id,
                                           deviceName: p.deviceName, paired: Date(), kind: p.kind ?? "ipad", twin: p.id)
                guard book.publisher(p.id) != nil, book.addTwin(twin, token: token), let kept = book.twin(of: p) else { continue }
                missed[p.id] = nil
                return .found(kept)
            } catch RelayError.revoked {
                answered = true
            } catch is CancellationError {
                return .none
            } catch {
                if case RelayError.http = error { answered = true }
            }
        }
        if !answered && !servers.isEmpty { return .unreachable }
        missed[p.id] = Date()
        return .none
    }

    /// Every 自建服务器 this phone knows: those of its server pairings, and the one built into the app.
    @MainActor
    static var servers: [URL] {
        let book = PublisherBook.shared
        var urls = book.saved.publishers.filter { !$0.onLAN && !$0.cloudOnly }.map(\.relay)
        if let built = Relay.builtIn?.url { urls.append(built) }
        #if DEBUG
        if DemoSeed.relayTwins { urls.append(RelayAddress.owner) }
        #endif
        var seen = Set<String>()
        return urls.filter { u in
            guard allowed(u) else { return false }
            return seen.insert(PairedPublisher.key(relay: u, publisher: "")).inserted
        }
    }

    private static func allowed(_ u: URL) -> Bool {
        #if DEBUG
        if DemoSeed.enabled, u.scheme == "http", ["127.0.0.1", "localhost"].contains(u.host ?? "") { return true }
        #endif
        return Relay.allowedTwin(u)
    }
}

struct PhotoTransferError: LocalizedError {
    let number: Int
    let reason: String

    var errorDescription: String? { "第 \(number) 张图片" + reason }
}

/// A failed send, by route and the step it stopped at.
enum RouteFailure {
    static func say(_ error: Error, way: Way?, name: String) -> String {
        if let photo = error as? PhotoTransferError { return photo.localizedDescription }
        if case let .noParts(file, code)? = error as? ClipRelayError {
            return ClipRelayError.noPartsSaid(file: file, code: code, way: way ?? .server, name: name)
        }
        if let clip = error as? ClipRelayError { return clip.localizedDescription }
        let way = way ?? .server
        switch error as? RelayError {
        case .cloud(let why)?:
            return why.message
        case .unreachable?:
            switch way {
            case .icloud: return "连不上 iCloud：发布稿没能放进 iCloud，没发出去。请检查网络后重发。"
            case .server where Way.officialChosen: return "连不上 OneFlow 官方服务器：发布稿没发出去。请检查网络连接（含 VPN、代理）后重发。"
            case .server: return "连不上自建服务器：发布稿没发出去。请检查网络连接（含 VPN、代理），并确认自建服务器已开启，然后重发。"
            case .lan: return "连不上「\(name)」：请确认与发布机连接同一 Wi-Fi 网络，且发布机已开启。"
            }
        case .revoked?:
            switch way {
            case .server where Way.officialChosen: return "OneFlow 官方服务器的登录已失效，没发出去。请在设置 → 传送方式里重新登录。"
            case .server: return "自建服务器的配对已失效，没发出去。请重新配对。"
            default: return "与「\(name)」的配对已失效，没发出去。请重新配对。"
            }
        case let .http(code, body)?:
            // Its own words when it gave a reason (a relay's monthly limit), as `RelayError` says them.
            if let why = RelayError.reason(body) { return why }
            switch way {
            case .icloud: return "iCloud 没有收下发布稿（错误码 \(code)），没发出去。"
            case .server: return Way.serverName + "拒收了这条稿，没发出去（错误码 \(code)）。"
            case .lan: return "「\(name)」没有收下发布稿（错误码 \(code)），没发出去。"
            }
        default:
            return "上传失败：\(error.localizedDescription)"
        }
    }

    static func noShow(way: Way, name: String, waited: TimeInterval) -> String {
        let t = CloudWire.said(waited)
        switch way {
        case .icloud: return "「\(name)」超过 \(t)没来领稿，这条没发出去，已从 iCloud 撤回，可以重发。"
        case .server, .lan: return "「\(name)」超过 \(t)没来领稿，这条没发出去，可以重发。"
        }
    }

    static func noShowReasons(way: Way?) -> [String] {
        switch way ?? .server {
        case .icloud:
            return ["发布机没有开机，或没有联网。", "发布机上的 OneFlow 没有在运行（iPad 或 iPhone 需要开着「当发布机」）。", "发布机上没有登录这台手机用的 Apple 账户。"]
        case .server:
            return ["发布机没有开机，或没有联网。", "发布机上的发布程序没有在运行。", "自建服务器与发布机之间不通。"]
        case .lan:
            return ["发布机没有开机。", "发布机与这台设备不在同一 Wi-Fi 网络。"]
        }
    }

    /// What the guide is told when it is opened from a 发布机 that did not come.
    static func guideNote(way: Way?, name: String) -> RouteGuideNote {
        RouteGuideNote(title: "「\(name)」没来领稿，可能的原因", reasons: noShowReasons(way: way))
    }

    /// A job a 发布机 did not come for (its text is `noShow`, or the relay's own words for it).
    static func isNoShow(_ message: String?) -> Bool {
        guard let message else { return false }
        return message.contains("没来领稿") || message.hasPrefix("发布机连不上，等了")
    }

    /// What a job's 发布机 or server wrote in the words of one way, so a stalled post says who did not come for it.
    static func tell(_ message: String?, way: Way?, name: String) -> String? {
        guard let message else { return nil }
        // The relay's (and an iPad's own queue's) words for a 发布机 that did not come: 30 minutes, said in full.
        if message.hasPrefix("发布机连不上，等了 30 分钟没发出去") { return noShow(way: way ?? .server, name: name, waited: 1800) }
        return message.replacingOccurrences(of: "中转站", with: "自建服务器")
    }
}

/// Why the guide was opened, when it was opened from a post a 发布机 did not come for: shown at its top (`RouteGuideView`).
struct RouteGuideNote: Equatable {
    var title: String
    var reasons: [String]
}

/// What 设置 and the guide say after the person chose a way: whether it works now, or the one thing that is wrong.
enum RouteStatus: Equatable {
    case none
    case checking
    case ok(String)
    case problem(String, fix: RouteFix?)

    var isProblem: Bool { if case .problem = self { return true } else { return false } }
}

/// A button that goes to the step that fixes a problem.
enum RouteFix: Equatable {
    /// The system's settings (sign in to iCloud).
    case systemSettings
    /// 添加发布机, to pair a server.
    case pairServer
}

/// Looks at the chosen way when it is chosen (and when the page is open): iCloud's account and the 发布机 in it, or the
/// server paired and whether it answers.
@MainActor
final class RouteChecker: ObservableObject {
    static let shared = RouteChecker()

    @Published private(set) var status: RouteStatus = .none
    private var running = 0

    func check(_ route: OffNetworkRoute?) async {
        guard let route else {
            status = .none
            return
        }
        running += 1
        let mine = running
        status = .checking
        let result = await Self.look(route)
        guard mine == running else { return }
        status = result
    }

    static func look(_ route: OffNetworkRoute) async -> RouteStatus {
        switch route {
        case .icloud:
            let cloud = CloudSync.shared
            let account = await cloud.checkAccount(force: true)
            switch account {
            case .noAccount:
                return .problem("未登录 iCloud。请在系统设置中登录 Apple 账户；发布机上也要登录同一个 Apple 账户。", fix: .systemSettings)
            case .restricted:
                return .problem("此设备限制使用 iCloud，无法通过 iCloud 同步传送。", fix: nil)
            case .unavailable:
                return .problem("iCloud 暂时连不上。请检查网络后重试。", fix: nil)
            case .available:
                await cloud.refreshFound()
                if let why = cloud.lastProblem { return .problem(why, fix: nil) }
                let found = cloud.found.values.sorted { $0.name < $1.name }
                if found.isEmpty {
                    return .ok("iCloud 可用。尚未看到发布机：请在发布机上打开 OneFlow，并登录同一个 Apple 账户。")
                }
                // Seen lately (it beats about every 90 seconds): there. Seen long ago: said with when, so a post it did not come
                // for is not met with 「已看到发布机」.
                let there = found.filter { f in f.seen.map { Date().timeIntervalSince($0) < CloudWire.onlineWithin } ?? false }
                if there.isEmpty {
                    let who = found.map { f in "「\(f.name)」" + (f.seen.map { "最后出现在 " + Machine.ago($0) } ?? "") }.joined(separator: "、")
                    return .problem("iCloud 可用，但现在看不到在线的发布机：\(who)。请确认发布机已开机、联网，OneFlow 在运行，并登录了同一个 Apple 账户。", fix: nil)
                }
                return .ok("iCloud 可用。在线的发布机：" + there.map(\.name).joined(separator: "、") + "。")
            }
        case .official:
            let account = OfficialAccount.shared
            // Not signed in yet: nothing wrong to say; the sign-in button is right under the options.
            guard SpaceSync.shared.officialIdentity != nil else { return .none }
            await SpaceSync.shared.refreshNow()
            if let why = SpaceSync.shared.lastError, !SpaceSync.shared.serverReachable { return .problem(why, fix: nil) }
            let book = PublisherBook.shared
            let mine = book.saved.publishers.filter { OfficialRelay.isOfficial($0.relay) }
            await account.refreshUsage()
            guard !mine.isEmpty else {
                return .ok("已连接，还没有发布机。在 Mac 的 OneFlow 里打开 设置 →「这台 Mac 当发布机」，用同一个 Apple 账户登录。")
            }
            let online = Set(SpaceSync.shared.publishers.filter(\.online).map(\.id))
            let said = mine.map { "「\($0.name)」" + (online.contains($0.publisher) ? "在线" : "目前不在线") }
            return .ok("已连接。" + said.joined(separator: "；") + "。")
        case .server:
            let book = PublisherBook.shared
            // An iPad paired that has no place on the server here yet: looked for first (`ServerLine`).
            for p in book.lineup where p.onLAN && book.twin(of: p) == nil { _ = await ServerLine.find(for: p) }
            // The 发布机 paired first: its own place on the server (an iPad's, handed over its Wi-Fi pairing) or its server pairing.
            let mine = book.current.flatMap(book.serverPairing(for:)).map { [$0] } ?? []
            let servers = mine + book.saved.publishers.filter { $0.isServer && !mine.contains($0) }
            var relays: [(String, Relay)] = servers.compactMap { p in Relay.paired(p).map { (p.name, $0) } }
            if relays.isEmpty, book.saved.publishers.isEmpty, let built = Relay.builtIn { relays = [("发布机", Relay(cfg: built))] }
            guard !relays.isEmpty else {
                return .problem("还没有配对自建服务器。在发布机上出示配对码，用\(Dev.bare)扫码即可自动填好服务器地址。", fix: .pairServer)
            }
            // Every server paired is looked at, and each one said by the 发布机 it stands for.
            var good: [String] = [], gone: [String] = [], revoked = false
            for (name, relay) in relays {
                do {
                    let w = try await relay.worker()
                    good.append(w.online ? "「\(w.name ?? name)」在线" : "「\(w.name ?? name)」目前不在线")
                } catch RelayError.revoked {
                    revoked = true
                } catch {
                    gone.append("「\(name)」")
                }
            }
            if revoked { return .problem("自建服务器的配对已失效。请重新配对。", fix: .pairServer) }
            if !gone.isEmpty {
                return .problem(gone.joined(separator: "、") + "所用的自建服务器连不上。请检查网络连接（含 VPN、代理），并确认自建服务器已开启。", fix: nil)
            }
            return .ok("自建服务器可用。" + good.joined(separator: "；") + "。")
        }
    }
}
