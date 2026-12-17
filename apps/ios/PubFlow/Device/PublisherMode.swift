import Combine
import Photos
import SwiftUI
import UIKit

@MainActor
final class PublisherMode: ObservableObject {
    static let shared = PublisherMode()
    nonisolated static let enabledKey = "publisherMode.enabled"
    private static let publishKey = "publisherMode.publish"

    @Published private(set) var enabled = UserDefaults.standard.bool(forKey: PublisherMode.enabledKey)
    #if PUBFLOW_TESTING
    enum Publish: String, CaseIterable, Identifiable {
        case dry, live
        var id: String { rawValue }
        var title: String { self == .dry ? "试运行" : "正式发布" }
    }

    @Published var publish = Publish(rawValue: UserDefaults.standard.string(forKey: PublisherMode.publishKey) ?? "") ?? .dry {
        didSet { UserDefaults.standard.set(publish.rawValue, forKey: Self.publishKey) }
    }
    #endif
    /// The full-screen black page while it waits: the only place the screen is kept from locking (StandbyScreen).
    @Published var standby = false {
        didSet {
            StandbyScreen.shared.setStandby(standby)
            // On an iPhone this starts or ends its work (`offStandby`): the runner looks at once.
            if standby != oldValue { runner.poke() }
        }
    }

    var offStandby: String? {
        guard UIDevice.current.userInterfaceIdiom == .phone, !standby else { return nil }
        return "iPhone 未进入待命：在 iPhone 上进入待命后会接着领"
    }
    /// Why it could not start, in the person's words.
    @Published private(set) var problem: String?

    let host = PublisherHost.shared
    var relay: RelayInbox { host.relay }
    let setup = DeviceSetup.shared
    private(set) lazy var runner: PublisherRunner = {
        let r = PublisherRunner(jobs: JobSources(lan: host, relay: relay), driver: setup.driver)
        #if PUBFLOW_TESTING
        r.publishesForReal = { [weak self] in self?.publish == .live }
        #endif
        // 当场发 has the screen: no job is taken meanwhile.
        r.paused = { OnDevicePublisher.shared.running }
        r.offStandby = { [weak self] in self?.offStandby }
        // Silent audio while WeChat or 小红书 is in front, or iOS suspends OneFlow halfway through a run.
        r.keepRunning = { on in on ? KeepAlive.shared.start() : KeepAlive.shared.stop() }
        // Who is logged in here, for the phones' 平台账号 (AccountCheck).
        r.onAccounts = { [weak self] logins, accounts in
            guard let self else { return }
            self.host.accounts = accounts
            self.host.logins = logins
        }
        r.onSwitch = { [weak self] id, state, message in self?.host.switchProgress(id, state, message) }
        // Lit while it works (a job, the accounts, a login, a switch), dark again after.
        stateWatch = r.$state.sink { state in
            if case .working = state { StandbyScreen.shared.setWorking(true) } else { StandbyScreen.shared.setWorking(false) }
        }
        return r
    }()
    private var stateWatch: AnyCancellable?

    private var resumed = false
    private var activeObserver: NSObjectProtocol?

    private init() {
        #if !PUBFLOW_TESTING
        let d = UserDefaults.standard
        if d.string(forKey: Self.publishKey) != "live" {
            d.set("live", forKey: Self.publishKey)
            if enabled {
                d.set(false, forKey: Self.enabledKey)
                enabled = false
            }
        }
        #endif
        activeObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil,
                                                                queue: .main) { _ in
            MainActor.assumeIsolated { PublisherMode.shared.becameActive() }
        }
    }

    /// OneFlow is in front again: a listener that failed meanwhile starts again (one waiting for the network goes on by
    /// itself), and the runner looks at once, so 「需要处理：…不在前台」 goes away without waiting for its next round.
    private func becameActive() {
        guard enabled else { return }
        if !host.running { try? host.start() }
        // Back from logging in (去登录 from a phone): who is logged in is read again.
        if host.loginPending { runner.requestCheck() }
        if runner.isOn { runner.poke() }
    }

    static var offered: Bool {
        #if targetEnvironment(macCatalyst)
        return false
        #elseif DEBUG
        return true
        #else
        return UIDevice.current.userInterfaceIdiom == .pad || UIDevice.current.userInterfaceIdiom == .phone
        #endif
    }

    func setEnabled(_ on: Bool) async {
        let previous = ModelRoute.current
        UserDefaults.standard.set(on, forKey: Self.enabledKey)
        if !ModelSource.usesEndpoint, previous != ModelRoute.current { SubscriptionModels.shared.withdraw() }
        enabled = on
        if on { await start() } else { stop() }
    }

    /// At launch, once: back to being the 发布机 when it was one. An iPad goes back to its standby page; an iPhone opens as
    /// OneFlow and waits for its standby page to be opened by hand (`offStandby`).
    func resumeIfEnabled() {
        guard !resumed else { return }
        resumed = true
        // `-pfNoResume`: a check that drives the iPad from outside (Poki) opens the app without it becoming the 发布机 again: its
        // runner holds the same developer channel as the check and the black standby page hides its words after 15 seconds,
        // so touches from outside were lost. The next ordinary launch is the 发布机 again.
        if ProcessInfo.processInfo.arguments.contains("-pfNoResume") { return }
        guard enabled else { return }
        Task {
            await start()
            if problem == nil, UIDevice.current.userInterfaceIdiom != .phone { standby = true }
        }
    }

    private func start() async {
        problem = nil
        relay.onJob = { [weak self] in self?.runner.poke() }
        relay.start()
        do {
            try host.start()
        } catch {
            problem = "发布机没能启动：\(error.localizedDescription)"
            guard relay.connection == .connecting || relay.connection == .online else { return }
        }
        UIDevice.current.isBatteryMonitoringEnabled = true
        host.onJob = { [weak self] in self?.runner.poke() }
        host.onCheckLogins = { [weak self] in self?.runner.requestCheck() }
        host.onReadSaved = { [weak self] in self?.runner.requestCheck(saved: true) }
        host.onLogin = { [weak self] platform in self?.runner.requestLogin(platform) }
        host.onSwitch = { [weak self] ask in self?.runner.requestSwitch(ask) }
        if setup.isSupported {
            await setup.loopback.ensureOn()
            setup.refreshPaired()
            if setup.paired {
                let setup = setup
                Task { if await setup.driver.look(full: false).isError { await DiskImage.shared.ensureMounted() } }
            }
        }
        if enabled { runner.start() }
    }

    private func stop() {
        runner.stop()
        relay.stop()
        host.stop()
        standby = false
        StandbyScreen.shared.setWorking(false)
    }

    // MARK: What the screens show

    /// One line for the status row and the standby page.
    var statusText: String {
        if let problem { return problem }
        if !host.running { return enabled ? "正在启动…" : "未开启" }
        switch runner.state {
        case .idle: return offStandby == nil ? "待命中" : "未进入待命"
        case .working(let text): return text
        case .problem(let text): return text == offStandby ? "未进入待命" : "需要处理：\(text)"
        }
    }

    var lastResult: String? { runner.lastResult }

    /// The pairing link for the QR code a phone scans (ops/mac-publisher/pair.mjs; PairLink on the phone).
    func pairLink(_ p: HostPairing) -> URL? {
        guard !p.code.isEmpty, let url = host.url, let pin = host.pin else { return nil }
        var c = URLComponents()
        c.scheme = "oneflow"
        c.host = "pair"
        c.queryItems = [URLQueryItem(name: "c", value: p.code), URLQueryItem(name: "r", value: url.absoluteString),
                        URLQueryItem(name: "k", value: pin)]
        return c.url
    }

    // MARK: The device items (DeviceSetup: Poki's loopback, on-device pairing and services)

    var loopbackOn: Bool { setup.loopback.isOn }
    var devicePaired: Bool { setup.paired }
    var devicePIN: String? { setup.pin.isEmpty ? nil : setup.pin }
    var devicePairNote: String? { setup.pairNote.isEmpty ? nil : setup.pairNote }
    var deviceReachable: Bool? { setup.reachable }
    func turnLoopbackOn() async { await setup.loopback.ensureOn() }
    func startDevicePairing() { setup.startPairing() }
    func checkDevice() async { await setup.check() }

    // MARK: The checklist's own items (the device ones are DeviceSetup's)

    var photosAllowed: Bool { PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized }

    func askPhotos() async -> Bool {
        await PHPhotoLibrary.requestAuthorization(for: .readWrite) == .authorized
    }

    /// Whether an app answering this link is installed (LSApplicationQueriesSchemes lists weixin and xhsdiscover).
    func installed(_ scheme: String) -> Bool {
        URL(string: scheme + "://").map { UIApplication.shared.canOpenURL($0) } ?? false
    }

    var upright: Bool {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return true }
        return scene.effectiveGeometry.interfaceOrientation.isPortrait
    }

    var powered: Bool {
        let s = UIDevice.current.batteryState
        return s == .charging || s == .full
    }
}
