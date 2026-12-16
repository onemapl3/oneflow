import Combine
import Foundation
import UserNotifications

/// What this device needs before it can publish by itself (设置 → 当发布机's checklist): an iOS 27 device, the loopback
/// on, paired with itself, and one read of the screen through Poki that works. `driver` is what the runs use.
@MainActor
final class DeviceSetup: ObservableObject {
    static let shared = DeviceSetup()

    /// The loopback VPN. Its changes are this object's changes too, so a view needs to observe only `DeviceSetup`.
    let loopback = Loopback()
    /// A pairing record is saved (`AppFiles.pairingFile`).
    @Published private(set) var paired = false
    /// The code 设置 asks for while pairing; empty otherwise. Also posted as a notification.
    @Published private(set) var pin = ""
    /// Where pairing is, in a sentence; empty before the first try.
    @Published private(set) var pairNote = ""
    @Published private(set) var pairing = false
    /// The last `check()`: nil before one ran, then whether one look through Poki worked.
    @Published private(set) var reachable: Bool?
    /// The last `check()` in a sentence (what failed, or that it worked).
    @Published private(set) var checkNote = ""
    @Published private(set) var checking = false
    /// What `check()` is doing now, in a few words ("正在查找开发者服务…"); empty when it is not running.
    @Published private(set) var checkStep = ""
    /// The words under the last failed `check()` as the system or Poki said them (English), for 详情; empty after a success.
    @Published private(set) var checkDetail = ""
    /// The pairing service could not be reached through the external VPN.
    @Published private(set) var vpnBlocked = false

    /// A real device on iOS 27 or later: Poki's native services and on-device pairing need both.
    let isSupported: Bool

    /// PokiCore's look/do on this device. Made on first use; a DEBUG build may put a fake one here (simulator).
    lazy var driver: DeviceDriver = {
        #if PUBFLOW_TESTING
        // The simulator: PokiCore over a fake phone (test builds, -pfFakePhone).
        if FakePhone.enabled { return PokiDriver(transport: FakePhone.shared) }
        #endif
        #if DEBUG
        if FakeLeftoverDriver.enabled { return FakeLeftoverDriver() }
        #endif
        return PokiDriver()
    }()

    /// The name 设置 › 隐私与安全性 › 开发者模式 shows: 「与 OneFlow 配对」.
    static let hostName = "OneFlow"
    private static let pinNotice = "oneflow.device.pairing.pin"

    private var session: DevicePairing?
    private var forward: AnyCancellable?

    private init() {
        #if targetEnvironment(simulator)
        isSupported = false
        #else
        isSupported = ProcessInfo.processInfo.isOperatingSystemAtLeast(OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0))
        #endif
        forward = loopback.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        loopback.pairingPortChanged = { [weak self] in await self?.driver.restart() }
        refreshPaired()
    }

    func refreshPaired() {
        paired = FileManager.default.fileExists(atPath: AppFiles.pairingFile.path)
    }

    /// Poki's on-device pairing: 设置 › 隐私与安全性 › 开发者模式 then lists 「与 OneFlow 配对」 and asks for the code shown
    /// here (and in a notification, since 设置 is in front by then). OneFlow keeps running meanwhile (silent audio).
    func startPairing() {
        guard isSupported else {
            pairNote = "需要 iOS 27 及以上的 iPhone 或 iPad。"
            return
        }
        stopPairing()
        pin = ""
        pairing = true
        pairNote = "正在等待「设置」连接…"
        KeepAlive.shared.start()
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        let p = DevicePairing()
        session = p
        let started = p.start(hostName: Self.hostName) { [weak self] event in
            MainActor.assumeIsolated { self?.pairingEvent(event) }
        }
        if !started { finishPairing("配对没有启动。") }
    }

    /// Stops a pairing under way (nothing is saved).
    func stopPairing() {
        guard let session else { return }
        session.cancel()
        self.session = nil
        pairing = false
        pin = ""
        KeepAlive.shared.stop()
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [Self.pinNotice])
    }

    private func pairingEvent(_ event: DevicePairing.Event) {
        switch event {
        case .advertising:
            pairNote = "请打开「设置 › 隐私与安全性 › 开发者模式」，轻点「与 \(Self.hostName) 配对」。"
        case .connected:
            pairNote = "「设置」已连接，正在生成配对码…"
        case .pin(let code):
            pin = code
            pairNote = "在「设置」中输入配对码。"
            let content = UNMutableNotificationContent()
            content.title = "OneFlow 配对码"
            content.body = code
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: Self.pinNotice, content: content, trigger: nil))
        case .paired:
            finishPairing("配对完成。")
        case .failed(let why):
            finishPairing("配对失败：\(why)")
        }
    }

    private func finishPairing(_ note: String) {
        stopPairing()
        pairNote = note
        refreshPaired()
    }

    /// The loopback on, the remote pairing service found, then one `look` through Poki. True when that read worked.
    @discardableResult
    func check() async -> Bool {
        guard isSupported else {
            return checked(false, "需要 iOS 27 及以上的 iPhone 或 iPad。")
        }
        guard !checking else {
            for _ in 0..<240 where checking { try? await Task.sleep(for: .milliseconds(250)) }
            return reachable == true
        }
        checking = true
        defer { checking = false; checkStep = "" }
        vpnBlocked = false
        refreshPaired()
        guard paired else { return checked(false, "这台设备还没有配对：先点上面的「配对」。") }
        checkStep = "正在开启本机回环…"
        guard await loopback.ensureOn() else { return checked(false, "本机回环没有开起来（\(loopback.label)）。", detail: loopback.label) }
        if let problem = loopback.portProblem {
            switch problem {
            case .localNetworkDenied:
                return checked(false, "OneFlow 没有「本地网络」权限，找不到开发者服务：请在「设置 › OneFlow」里打开「本地网络」，再点「检查」。",
                               detail: "Bonjour _remotepairing._tcp: local network access denied")
            case .notFound:
                // Not fatal by itself: the look below says what is wrong.
                break
            }
        }
        checkStep = "正在读屏…"
        var answer = await driver.look(full: false)
        if answer.isError {
            checkStep = "正在准备开发者服务…"
            if await DiskImage.shared.ensureMounted(again: true) {
                await driver.restart()
                checkStep = "正在读屏…"
                answer = await driver.look(full: false)
            }
        }
        if answer.isError {
            if loopback.status == .external, loopback.portProblem == .notFound {
                vpnBlocked = true
                return checked(false, "通过\(Loopback.externalVPNName())没找到本机配对服务。请确认已连接 Wi‑Fi，并在代理里开启 10.7.0.1/32 回环路由。", detail: answer.text)
            }
            return checked(false, Self.plain(answer.text), detail: answer.text)
        }
        return checked(true, "已连上本机开发者服务。")
    }

    /// What Poki or the system said when the read failed, as one sentence in the person's words and what to do. The words
    /// themselves are kept for 详情.
    static func plain(_ raw: String) -> String {
        let text = raw.lowercased()
        if text.contains("remote pairing connect failed") {
            return "找不到这台设备的开发者服务。请确认已连上 Wi‑Fi。使用 Shadowrocket 时，请开启 10.7.0.1/32 回环路由，再点「检查」；还是不行就重启一次手机再试。"
        }
        if text.contains("handshake failed") {
            return "开发者服务没有应答。请重启一次手机，再点「检查」。"
        }
        if text.contains("pair-verify") || text.contains("rppairing") {
            return "这台设备的配对已失效：请在上面的「设备配对」里重新配对。"
        }
        if text.contains("developer mode") {
            return "开发者模式没有打开：请在「设置 › 隐私与安全性 › 开发者模式」里打开，手机会重启一次。"
        }
        if text.contains("tunnel failed") || text.contains("rsd") {
            return "开发者服务连上了，但没能读屏。请确认「开发者模式」已打开，再点「检查」。"
        }
        return "读屏没有成功。请点「检查」再试一次；详情里有原始信息。"
    }

    private func checked(_ ok: Bool, _ note: String, detail: String = "") -> Bool {
        reachable = ok
        checkNote = note
        checkDetail = ok ? "" : detail
        return ok
    }
}
