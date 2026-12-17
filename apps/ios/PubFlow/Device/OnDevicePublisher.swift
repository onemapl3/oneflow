import Combine
import Foundation
import Network
import Photos
import UIKit

@MainActor
final class OnDevicePublisher: ObservableObject {
    static let shared = OnDevicePublisher()

    /// Why something stops 当场发, in the person's words, and whether 设置 → 在本机发布 can fix it.
    struct Blocker: Equatable {
        var message: String
        var fixable = true
        /// Another VPN is the cause: the sheet offers 设置 › VPN instead.
        var vpn = false
    }

    /// A run has the screen: the 发布机 loop (iPad) takes no job meanwhile.
    @Published private(set) var running = false
    /// The id of the job in hand; StatusSync leaves such a record alone.
    private(set) var jobID: String?

    let setup = DeviceSetup.shared
    private let jobs = LocalJobs()
    let accounts = LocalAccounts.shared
    /// What 读取账号 is doing, while it does.
    @Published private(set) var reading: String?
    private var onReport: ((String, String, String?) -> Void)?
    private(set) lazy var runner: PublisherRunner = {
        let r = PublisherRunner(jobs: jobs, driver: setup.driver)
        r.stoppedMessage = "已停止，这条没有发出"
        // Who is logged in is read before anything is filled in, shown, and checked against the account this device is set to.
        r.accountGate = { [weak self] platform, found in self?.gate(platform, found) }
        // Silent audio while WeChat or 小红书 is in front, or iOS suspends OneFlow halfway through a run.
        r.keepRunning = { on in on ? KeepAlive.shared.start() : KeepAlive.shared.stop() }
        return r
    }()

    /// 在这台设备上发 is offered on a phone or iPad (the Mac has its own 发布机). On a device it needs iOS 27 (the sheet says so
    /// when it is older); DEBUG builds offer it on the simulator too, to look at the screens with the fake runner.
    static var offered: Bool {
        #if targetEnvironment(macCatalyst)
        return false
        #elseif DEBUG
        return true
        #else
        return UIDevice.current.userInterfaceIdiom == .phone || UIDevice.current.userInterfaceIdiom == .pad
        #endif
    }

    /// Tells 设置 → 发布机's account routing who this device posts as (its 本机账号): a post whose account is that one and has Live
    /// Photos is then published here (`Machine.AccountRoute.here`). Called once when the app opens.
    static func bindAccounts() {
        guard offered else { return }
        Machine.thisDevice = { platform in
            // The account set to 「只在这个号上发」, else the one last read as logged in on this device.
            MainActor.assumeIsolated { (LocalAccounts.shared.pinned[platform] ?? LocalAccounts.shared.seen[platform]).map { (name: $0.name, number: $0.number) } }
        }
    }

    /// 「在这台手机上发」 / 「在这台 iPad 上发」.
    static var title: String { UIDevice.current.userInterfaceIdiom == .pad ? "在这台 iPad 上发" : "在这台手机上发" }

    // MARK: Which posts

    /// What keeps a post from going out this way; nil when it can. Photos to 朋友圈, and photos or Live Photos to 小红书.
    static func whyNot(_ post: Post, in project: Project) -> String? {
        guard post.platform == .mo || post.platform == .xhs else {
            return "\(post.platform.label)只能由发布机发"
        }
        if post.isClip || post.isVideo || post.isArticle {
            return post.platform == .mo ? "视频朋友圈要在微信里自己发" : "视频和文章要由发布机发"
        }
        if post.platform == .xhs, project.draft(of: post.id)?.bgm?.xhsVideo == true {
            return "带配乐的小红书是音乐视频，要由发布机发"
        }
        return nil
    }

    static func eligible(_ post: Post, in project: Project) -> Bool { whyNot(post, in: project) == nil }

    // MARK: Ready?

    static var ready: Bool {
        guard offered else { return false }
        if PublisherRunner.fake { return true }
        #if PUBFLOW_TESTING
        if FakePhone.enabled { return true }
        #endif
        #if DEBUG
        if FakeLeftoverDriver.enabled { return true }
        #endif
        return DeviceSetup.shared.isSupported && DeviceSetup.shared.paired
    }

    /// Everything 当场发 needs, looked at in the order the person can fix it; nil when it can go. `fake` (DEBUG, the
    /// runner's fake mode) has nothing to ask of a device.
    func preflight() async -> Blocker? {
        if PublisherRunner.fake { return nil }
        #if PUBFLOW_TESTING
        // The fake phone has nothing to ask of a device; the run itself is real (PhoneAgent, PokiCore).
        if FakePhone.enabled { return running ? Blocker(message: "上一条还在发，等它做完再发。", fixable: false) : nil }
        #endif
        #if DEBUG
        // The simulator's stand-in 小红书 (FakeLeftoverDriver) needs no pairing, loopback or apps.
        if FakeLeftoverDriver.enabled { return running ? Blocker(message: "上一条还在发，等它做完再发。", fixable: false) : nil }
        #endif
        let name = Dev.model
        guard setup.isSupported else {
            return Blocker(message: "在\(name)上发布需要 iOS 27 或更高版本。", fixable: false)
        }
        guard Loopback.available else {
            return Blocker(message: "这个安装包没有带本机回环，不能在\(name)上发布。", fixable: false)
        }
        guard await Self.onWiFi() else {
            return Blocker(message: "没有连上 Wi‑Fi：在\(name)上发布要连着 Wi‑Fi，用移动网络不行。", fixable: false)
        }
        setup.refreshPaired()
        guard setup.paired else {
            return Blocker(message: "还没有在这台\(name)上配对（只需配一次）。")
        }
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) != .authorized {
            return Blocker(message: "相册要选「完全访问」：在「设置 › OneFlow › 照片」里改一下。")
        }
        if !installed("weixin") && !installed("xhsdiscover") {
            return Blocker(message: "没有找到微信和小红书。", fixable: false)
        }
        guard await setup.check() else {
            // Another VPN holding the place is the usual reason the loopback does not come up.
            var why = setup.checkNote
            if case .failed = setup.loopback.status { why += " 使用 Shadowrocket 时，请在「设置 › 其他」中开启 10.7.0.1/32 回环路由。" }
            return Blocker(message: why, fixable: !setup.vpnBlocked, vpn: setup.vpnBlocked)
        }
        guard PublisherRunner.upright else {
            return Blocker(message: "请把\(name)竖着拿：横屏时点按会点错位置。", fixable: false)
        }
        if PublisherMode.shared.enabled, case .working = PublisherMode.shared.runner.state {
            return Blocker(message: "这台\(name)正在替发布机处理别的稿，等它做完再发。", fixable: false)
        }
        if running {
            return Blocker(message: "上一条还在发，等它做完再发。", fixable: false)
        }
        return nil
    }

    func installed(_ scheme: String) -> Bool {
        URL(string: scheme + "://").map { UIApplication.shared.canOpenURL($0) } ?? false
    }

    /// Whether a Wi‑Fi network is in use (the loopback answers only then).
    static func onWiFi() async -> Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        await withCheckedContinuation { continuation in
            let once = Once()
            let monitor = NWPathMonitor(requiredInterfaceType: .wifi)
            monitor.pathUpdateHandler = { path in
                if once.take() {
                    monitor.cancel()
                    continuation.resume(returning: path.status == .satisfied)
                }
            }
            monitor.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                if once.take() {
                    monitor.cancel()
                    continuation.resume(returning: false)
                }
            }
        }
        #endif
    }

    // MARK: A run

    /// Whether this record is the run in hand.
    func owns(_ id: String) -> Bool { running && jobID == id }

    /// Runs one job here, now. `real`: 正式发布 (the scripts tap the Post button); otherwise they stop before it. `report`
    /// gets every progress line (`running`) and each platform's last word (`done`, `needs_user`, `failed`).
    func run(_ job: PublisherJob, real: Bool, report: @escaping (_ platform: String, _ state: String, _ message: String?) -> Void) async {
        #if !PUBFLOW_TESTING
        guard real else {
            for platform in job.manifest.platforms.keys { report(platform, "failed", "没有确认正式发布，这条没有发出") }
            return
        }
        #endif
        guard !running else {
            for platform in job.manifest.platforms.keys { report(platform, "failed", "上一条还在发，这条没有发") }
            return
        }
        running = true
        RunNotice.requestQuietAccess()
        jobID = job.id
        onReport = report
        jobs.sink = { [weak self] platform, state, message in
            self?.onReport?(platform, state, message)
            return true
        }
        #if PUBFLOW_TESTING
        runner.publishesForReal = { real }
        #endif
        let startedLoopback = setup.loopback.status == .on
        await runner.runOnce(job)
        onReport = nil
        jobs.sink = nil
        jobID = nil
        running = false
        // The phone's own proxy may want its place back: the loopback was ours only for this run (and the iPad's 发布机
        // mode keeps it on for itself).
        if !PublisherMode.shared.enabled, startedLoopback || setup.loopback.status == .on { setup.loopback.turnOff() }
    }

    // MARK: Whose account

    /// Before anything is filled in: the account the platform is logged in as is shown. Posts go out as that account, the one
    /// 小红书 or 微信 is logged in to on this device; the run stops only when it cannot be read, when nobody is logged in, or
    /// when this device is set to 「只在这个号上发」 and the logged-in one is another (never switching it).
    private func gate(_ platform: String, _ found: AccountCheck.Account) -> PublishFailure? {
        let app = platform == "mo" ? "微信" : "小红书"
        let pinned = accounts.pinned[platform]
        func stop(_ reason: String) -> PublishFailure { PublishFailure(reason: reason, needsOwner: true, preserveScreen: true) }
        if found.blocked, platform == "xhs" { return PublishFailure.xhsLeftoverNote }
        switch found.state {
        case .out:
            return stop("\(Dev.model) 上的\(app)没有登录，请先登录要发布的号（OneFlow 不会替你登录或切号）")
        case .unknown:
            return stop("没能读出\(app)现在登的是哪个号\(found.why.map { "（\($0)）" } ?? "")，所以没有发")
        case .in:
            guard let now = LocalAccount(found) else {
                return stop("没能读出\(app)现在登的是哪个号，所以没有发")
            }
            accounts.seen[platform] = now
            if let pinned, !pinned.matches(now) {
                return stop("\(Dev.model) 上的\(app)现在登的是「\(now.shown)」，这台设备指定只在「\(pinned.shown)」上发。OneFlow 不会切号，这条没有发出")
            }
            return nil
        }
    }

    /// 读取账号 (设置 › 在本机发布): who WeChat and 小红书 are logged in as, for 本机账号. Nil when done, else why not.
    func readAccounts() async -> String? {
        if PublisherRunner.fake { return "模拟运行，没有读取账号" }
        if let blocker = await preflight() { return blocker.message }
        running = true
        reading = "正在读取"
        let startedLoopback = setup.loopback.status == .on
        KeepAlive.shared.start()
        let record = RunRecord(job: "accounts-" + String(Int(Date().timeIntervalSince1970)), platform: "check")
        let session = ScriptSession(driver: setup.driver, record: record, progress: { [weak self] line in self?.reading = line })
        let check = AccountCheck(s: session)
        for platform in ["xhs", "mo"] {
            let found = await check.read(platform)
            if found.state == .in, let now = LocalAccount(found) { accounts.seen[platform] = now }
        }
        KeepAlive.shared.stop()
        reading = nil
        running = false
        if !PublisherMode.shared.enabled, startedLoopback || setup.loopback.status == .on { setup.loopback.turnOff() }
        return nil
    }

    /// 停止: after the step in progress, the app is left without keeping anything and nothing is sent.
    func stop() { runner.stop() }
}

/// An account as read off the screen: nickname and the platform's own number.
struct LocalAccount: Codable, Equatable {
    var name: String?
    var number: String?

    init?(_ found: AccountCheck.Account) {
        guard found.state == .in, found.name != nil || found.number != nil else { return nil }
        name = found.name
        number = found.number
    }

    /// 「昵称（号）」.
    var shown: String {
        switch (name, number) {
        case let (n?, id?): return "\(n)（\(id)）"
        case let (n?, nil): return n
        case let (nil, id?): return id
        default: return "未知"
        }
    }

    /// The number when both have one (a nickname can be changed), else the nickname.
    func matches(_ other: LocalAccount) -> Bool {
        if let a = number, let b = other.number { return a == b }
        return name != nil && name == other.name
    }
}

/// 本机账号: the accounts last read on this device and the ones it is set to post as ("mo", "xhs"); kept on the device.
@MainActor
final class LocalAccounts: ObservableObject {
    static let shared = LocalAccounts()

    @Published var seen: [String: LocalAccount] { didSet { Self.save(seen, "onDevice.seen") } }
    @Published var pinned: [String: LocalAccount] { didSet { Self.save(pinned, "onDevice.pinned") } }

    private init() {
        seen = Self.load("onDevice.seen")
        pinned = Self.load("onDevice.pinned")
    }

    private static func load(_ key: String) -> [String: LocalAccount] {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([String: LocalAccount].self, from: $0) } ?? [:]
    }

    private static func save(_ value: [String: LocalAccount], _ key: String) {
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: key)
    }
}

/// The job in hand, as the runner's `PublisherJobs`: it never claims one, and what the runner reports goes to `report`.
@MainActor private final class LocalJobs: PublisherJobs {
    var sink: ((String, String, String?) -> Bool)?
    var busy = false
    var attention: String?

    func claimNext() -> PublisherJob? { nil }

    func report(_ jobID: String, platform: String, state: String, message: String?) -> Bool {
        sink?(platform, state, message) ?? false
    }
}

/// True the first time only (one answer to a continuation).
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
}
