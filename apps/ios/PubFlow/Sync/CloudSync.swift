import CloudKit
import Combine
import Foundation
import SwiftUI
import UIKit

@MainActor
final class CloudSync: ObservableObject {
    static let shared = CloudSync()

    private static let routeKey = "CloudSync.route"
    private static let removedKey = "CloudSync.removed"

    /// What the person chose for when the 发布机 is not on the same Wi-Fi network. Nil until they choose: iCloud is theirs,
    /// and only used when they say so. Set with `choose`.
    @Published private(set) var route: OffNetworkRoute? {
        didSet { Way.officialChosen = route == .official }
    }

    /// iCloud is the way chosen: this phone sends through it.
    var enabled: Bool { route == .icloud }

    /// This device uses iCloud: it sends through it (chosen), or it is a 发布机 and takes jobs out of it (nothing to choose).
    var usesICloud: Bool { enabled || listening }

    /// This device is a 发布机 and listens for jobs (`serve`).
    @Published private(set) var listening = false

    /// Whether the server this 发布机 takes jobs from answers: nil when it has none (not paired with one). Set by whatever
    /// takes jobs from the server (`RelaySink` on a Mac; the iPad's own link to the server), for what 设置 says it listens on.
    @Published private(set) var serverLinked: Bool?

    func setServer(_ linked: Bool?) { if serverLinked != linked { serverLinked = linked } }

    func listeningLine(server: String) -> String { cloudLine + " · " + server }

    /// The iCloud half of it: all of it on a Mac 发布机 with no server (`MacWorker.cloudOnly`).
    var cloudLine: String {
        switch account {
        case .available?: return "iCloud 可用"
        case .noAccount?: return "iCloud 未登录"
        case .restricted?: return "iCloud 受限制"
        case .unavailable?: return "iCloud 暂时连不上"
        case nil: return "正在检查 iCloud"
        }
    }
    var effective: OffNetworkRoute? {
        if let route { return route }
        let book = PublisherBook.shared
        if book.saved.publishers.contains(where: { $0.isServer && !OfficialRelay.isOfficial($0.relay) }) { return .server }
        if book.saved.publishers.contains(where: \.isServer) { return .official }
        if book.saved.publishers.isEmpty, book.saved.legacyDone != true, Relay.builtIn != nil { return .server }
        return nil
    }

    /// The way was not the person's choice but what 跳过 on the first page gives (`skipSignIn`): a server of their own paired
    /// after it takes over, as it did when nothing was chosen.
    private(set) var byDefault = UserDefaults.standard.bool(forKey: CloudSync.byDefaultKey)
    private static let byDefaultKey = "CloudSync.byDefault"

    /// 跳过 on the first page: iCloud 同步, which has nothing to set up; a server of one's own needs one, which a
    /// stranger rarely has.
    func skipSignIn() {
        choose(.icloud)
        byDefault = true
        if remembers { UserDefaults.standard.set(true, forKey: Self.byDefaultKey) }
    }

    private var remembers: Bool {
        #if DEBUG
        !DemoSeed.enabled
        #else
        true
        #endif
    }

    /// The person chose (设置, or the guide). The way a 发布机 is reached is asked again, and the way chosen looked at.
    func choose(_ next: OffNetworkRoute?) {
        byDefault = false
        if remembers { UserDefaults.standard.removeObject(forKey: Self.byDefaultKey) }
        guard next != route else { return }
        let was = enabled
        route = next
        if remembers { UserDefaults.standard.set(next?.rawValue, forKey: Self.routeKey) }
        // Only the phone's sending changes: a 发布机 goes on listening on iCloud whatever is chosen here.
        if usesICloud { Task { await start() } } else if was { stop() }
        Machine.shared.reset()
        Task {
            await RouteChecker.shared.check(next)
            await Machine.shared.refresh(force: true)
        }
    }

    /// Nil until asked.
    @Published private(set) var account: CloudAccount?
    /// 发布机 found in the iCloud (their last beat), by id.
    @Published private(set) var found: [String: CloudRelay.Found] = [:]
    /// What the last send or look through iCloud said, for the settings line.
    @Published private(set) var lastProblem: String?

    private var inbox: CloudInbox?
    private var inboxFor: String?
    private var bridgeFor: String?
    private var subscribed = false

    init() {
        var chosen = UserDefaults.standard.string(forKey: Self.routeKey).flatMap(OffNetworkRoute.init(rawValue:))
        #if DEBUG
        // Debug builds are set from the launch line (a simulator test): `-pfOffRoute official|icloud|server|none` (demo runs start with
        // nothing chosen), `-pfCloudSync` for iCloud.
        let args = ProcessInfo.processInfo.arguments
        if DemoSeed.enabled { chosen = nil }
        if let i = args.firstIndex(of: "-pfOffRoute"), i + 1 < args.count { chosen = OffNetworkRoute(rawValue: args[i + 1]) }
        if args.contains("-pfCloudSync") { chosen = .icloud }
        #endif
        route = chosen
        Way.officialChosen = chosen == .official
        // Another 发布机 chosen, or paired: the bridge follows. A 发布机 paired through the pairing page while nothing is chosen
        // for when it is not on the same Wi-Fi network: the guide comes once that page is closed (`RootView`), never over it
        // and never for one a test or iCloud put in the list.
        var count = PublisherBook.shared.saved.publishers.count
        book = PublisherBook.shared.$saved.dropFirst().sink { [weak self] saved in
            let grew = saved.publishers.count > count
            count = saved.publishers.count
            Task { @MainActor in
                guard let self else { return }
                self.applyBridge()
                guard grew, let router = AppObjects.router, router.pairing != nil else { return }
                if self.route == nil { router.guidePending = true }
                // iCloud only because 跳过 gave it: a server of their own, its code just scanned, is the way now.
                else if self.byDefault, saved.publishers.contains(where: { $0.isServer && !OfficialRelay.isOfficial($0.relay) }) {
                    self.choose(.server)
                }
            }
        }
    }

    private var book: AnyCancellable?

    /// The real iCloud, or (debug builds, `-pfCloudFolder`) a folder standing in for it. Made when first used.
    nonisolated static let mailbox: CloudMailbox = {
        #if DEBUG
        if let folder = FolderMailbox.asked { return folder }
        return CloudKitMailbox()
        #else
        #if targetEnvironment(macCatalyst)
        if !NoCloudMailbox.signedForICloud { return NoCloudMailbox() }
        #endif
        return CloudKitMailbox()
        #endif
    }()

    var box: CloudMailbox { Self.mailbox }

    /// Usable now: switched on, and the iCloud account was found available the last time it was asked.
    var canUse: Bool { enabled && account == .available }

    // MARK: lifecycle

    /// Asks the account, and when it is there: wakes for what iCloud sends, finds 发布机, and (on a 发布机) takes jobs.
    func start() async {
        // A Mac that publishes starts listening by itself (nothing is chosen on it): looked at first, whatever is chosen.
        applyBridge()
        guard usesICloud else { return }
        let a = await box.account()
        account = a
        guard a == .available else { return }
        if !subscribed {
            do {
                try await box.subscribe([.status, .jobs])
                subscribed = true
            } catch { lastProblem = "iCloud 通知未能开启：\((error as? MailboxError).map(Self.say) ?? error.localizedDescription)" }
        }
        UIApplication.shared.registerForRemoteNotifications()
        await discover()
        reconfigureInbox()
    }

    /// A Mac that publishes: its OneFlow takes jobs out of iCloud for the 发布机 it is paired with, and hands them to that
    /// 发布机's server (the one its publishing program takes jobs from). Nothing to switch on: it listens whenever iCloud can
    /// be used and this Mac is that 发布机 (`publishesHere`).
    func applyBridge() {
        #if DEBUG
        if let i = ProcessInfo.processInfo.arguments.firstIndex(of: "-pfBridge"), i + 1 < ProcessInfo.processInfo.arguments.count,
           let o = (try? JSONSerialization.jsonObject(with: Data(ProcessInfo.processInfo.arguments[i + 1].utf8))) as? [String: String],
           let url = o["relay"].flatMap(URL.init(string:)), ["127.0.0.1", "localhost"].contains(url.host ?? ""),
           let token = o["token"], let pub = o["publisher"] {
            if listening, sinkKind == "mac" { return }
            let sink = RelaySink(relay: Relay(cfg: RelayConfig(url: url, token: token, publisher: nil)), id: pub, device: "", testing: true)
            serve(kind: "mac") { sink }
            return
        }
        #endif
        guard Dev.isMac else { return }
        #if targetEnvironment(macCatalyst)
        // OneFlow on this Mac is the 发布机 and has no server (no publisher token here): it takes its jobs out of iCloud
        // itself (`MacCloudSink`), whichever 发布机 this Mac sends to.
        if MacWorker.shared.cloudOnly {
            if sinkKind == "mac", listening, bridgeFor == MacCloudSink.bridge { return }
            bridgeFor = MacCloudSink.bridge
            serve(kind: "mac") { MacCloudSink.shared }
            return
        }
        #endif
        // Not the official relay's: this Mac's own 发布机 there takes its posts from the relay itself (`MacWorker`), never
        // through iCloud (a test's official relay on 127.0.0.1 would otherwise count as on this Mac).
        guard let p = PublisherBook.shared.current, !p.cloudOnly, !OfficialRelay.isOfficial(p.relay), Self.publishesHere(p),
              let relay = Relay.paired(p) else {
            if sinkKind == "mac", listening { stopServing() }
            bridgeFor = nil
            return
        }
        // Already listening for this 发布机 (start and this call ask each other once, not for ever).
        if sinkKind == "mac", listening, bridgeFor == p.id { return }
        bridgeFor = p.id
        let sink = RelaySink(relay: relay, id: p.publisher, device: p.device)
        serve(kind: "mac") { sink }
    }

    static func publishesHere(_ p: PairedPublisher) -> Bool {
        let host = p.relay.host?.lowercased() ?? ""
        let me = ProcessInfo.processInfo.hostName.lowercased().replacingOccurrences(of: ".local", with: "")
        if ["127.0.0.1", "localhost", "::1"].contains(host) || host == me || host == me + ".local" { return true }
        return FileManager.default.fileExists(atPath: NSHomeDirectory() + "/.config/pubflow/worker.token")
    }

    func stop() {
        let old = inbox
        inbox = nil
        inboxFor = nil
        Task { await old?.stop() }
    }

    private var accountAsked = Date.distantPast

    /// The account as it was a moment ago (asked again after half a minute): what screens and the 发布 button ask before
    /// they say iCloud can carry something.
    @discardableResult
    func checkAccount(force: Bool = false) async -> CloudAccount {
        if !force, let a = account, Date().timeIntervalSince(accountAsked) < 30 { return a }
        let a = await box.account()
        accountAsked = Date()
        account = a
        return a
    }

    /// The app came to the front, or a push came: look again.
    func wake() {
        guard usesICloud else { return }
        Task {
            if account == nil || account != .available { await start() } else { await discover() }
            if let inbox { await inbox.wake() }
            if let store = AppObjects.store { await StatusSync.refreshAll(store) }
        }
    }

    static func say(_ e: MailboxError) -> String {
        switch e {
        case .full: return RelayError.CloudProblem.full.message
        case .account(let a): return (a == .noAccount ? RelayError.CloudProblem.noAccount : a == .restricted ? .restricted : .unavailable).message
        case .network: return "网络不可用"
        case .exists: return "已存在"
        case .other(let s): return s
        }
    }

    // MARK: as a 发布机

    /// Where jobs from iCloud are taken into: set by what this device is a 发布机 with (`PublisherHost` on an iPad, the Mac
    /// bridge in a Mac's OneFlow). Nil: this device takes none.
    private var sink: (() -> CloudSink?)?
    private var sinkKind = "ipad"
    private var sinkFolder: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("PubFlow", isDirectory: true) }

    /// This device is a 发布机 now (`kind` "ipad" or "mac"): jobs in iCloud addressed to it are taken, whatever the person
    /// chose for sending (nothing is chosen on a 发布机). The account is looked at first.
    func serve(kind: String, sink make: @escaping () -> CloudSink?) {
        sink = make
        sinkKind = kind
        listening = true
        Task { await start() }
    }

    func stopServing() {
        sink = nil
        listening = false
        serverLinked = nil
        stop()
    }

    /// OneFlow on this Mac became the 发布机 or stopped being it (`MacWorker`): whether it beats and takes iCloud jobs, and
    /// for whom, is asked again (`RelaySink.publisherID`).
    func publisherChanged() { reconfigureInbox() }

    private func reconfigureInbox() {
        guard account == .available, let make = sink, let s = make() else { return }
        Task {
            guard let id = await s.publisherID() else {
                if inbox != nil { stop() }
                return
            }
            if inboxFor == id, inbox != nil { return }
            // Made and kept before anything is waited for, so two looks at once do not make two inboxes.
            let old = inbox
            let i = CloudInbox(box: box, sink: s, kind: sinkKind, folder: sinkFolder, publisher: id)
            inbox = i
            inboxFor = id
            await old?.stop()
            await i.start()
        }
    }

    // MARK: finding 发布机

    /// The 发布机 that have beaten in this iCloud. Those this phone does not know yet are added to its list (without
    /// becoming the one posts go to), each as "iCloud 同步" in 连接方式; those the person removed are left out.
    func discover() async {
        guard enabled, account == .available else { return }
        await refreshFound()
        let had = PublisherBook.shared.saved.publishers.count
        for f in found.values { PublisherBook.shared.addCloud(f, removed: removed) }
        // A 发布机 just taken into the list: the phone asks it at once, so 设置 and 发布 do not say 未配对 until it is asked.
        if PublisherBook.shared.saved.publishers.count != had {
            Machine.shared.reset()
            await Machine.shared.refresh(force: true)
        }
    }

    /// Who has beaten in this iCloud, whatever is chosen (the guide looks before the choice is kept). Nothing is added to the
    /// list here.
    func refreshFound() async {
        guard account == .available else { return }
        do {
            // All of the zone every time: a 发布机's record is one small line, and the list is rebuilt after a restart.
            let (records, _) = try await box.changes(in: .beat, since: nil)
            for r in records where r.type == CloudWire.beatType {
                let id = String(r.id.dropFirst("pub-".count))
                let can = r.string("can").flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) } as? [String] ?? []
                found[id] = CloudRelay.Found(id: id, name: r.string("name") ?? "发布机", kind: r.string("kind") ?? "mac", seen: r.modified,
                                             serverOnly: can.contains(PublisherCan.serverOnly))
            }
            lastProblem = nil
        } catch let e as MailboxError {
            lastProblem = Self.say(e)
        } catch {}
    }

    var removed: Set<String> { Set(UserDefaults.standard.stringArray(forKey: Self.removedKey) ?? []) }

    /// A 发布机 found through iCloud was removed from the list: not added again.
    func forget(_ publisher: String) {
        var r = removed
        r.insert(publisher)
        UserDefaults.standard.set(Array(r), forKey: Self.removedKey)
    }

    func remember(_ publisher: String) {
        var r = removed
        r.remove(publisher)
        UserDefaults.standard.set(Array(r), forKey: Self.removedKey)
    }
}

extension CloudRelay {
    /// A 发布机 seen in iCloud.
    struct Found: Equatable, Sendable {
        var id: String
        var name: String
        var kind: String
        var seen: Date?
        /// It takes posts from the server only (`PublisherCan.serverOnly`): iCloud does not reach it.
        var serverOnly = false
    }

    static func forPublisher(_ id: String, name: String? = nil) -> CloudRelay {
        CloudRelay(publisher: id, name: name ?? "发布机", box: CloudSync.mailbox)
    }
}
