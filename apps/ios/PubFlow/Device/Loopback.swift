import Foundation
import Network
import NetworkExtension
import OSLog
import UIKit

/// The loopback VPN (PubFlowTunnel, Poki's local connection): only 10.7.0.1, and only back to this device, so Poki's
/// native services reach this device's own developer services without a computer. Nothing leaves the device. After
/// Poki's LoopbackTunnel (native/ios-app/Poki/Loopback) and the sample's manager.
@MainActor
final class Loopback: ObservableObject {
    enum Status: Equatable {
        /// The simulator, or a build without PubFlowTunnel.appex.
        case unsupported
        /// No VPN configuration yet: the first `ensureOn()` adds it (the system asks to allow it).
        case notInstalled
        case off
        case connecting
        case on
        case disconnecting
        /// 10.7.0.1 already answers through another VPN on this device (Poki's external VPN choices: a proxy app with
        /// the 10.7.0.1 setting, or another loopback). OneFlow does not add its own then: only one VPN runs at a time.
        case external
        case failed(String)
    }

    @Published private(set) var status: Status
    @Published private(set) var busy = false

    /// Why the remote pairing service could not be found, after discovery.
    enum PortProblem: Equatable {
        /// Bonjour found no service that answers at this device.
        case notFound
        /// 设置 › OneFlow › 本地网络 is off.
        case localNetworkDenied
    }

    private var pairingPort: UInt16?
    var pairingPortChanged: (() async -> Void)?
    private(set) var portProblem: PortProblem?

    var isOn: Bool { status == .on || status == .external }

    /// The checklist's line.
    var label: String {
        switch status {
        case .unsupported: return "此设备不支持"
        case .notInstalled: return "未安装"
        case .off: return "未开启"
        case .connecting: return "正在开启…"
        case .on: return "已开启"
        case .disconnecting: return "正在关闭…"
        case .external: return "由其他 VPN 提供"
        case .failed(let why): return "开启失败：\(why)"
        }
    }

    /// PubFlowTunnel's bundle id: this app's plus `.tunnel` (project.yml).
    static var providerID: String { (Bundle.main.bundleIdentifier ?? "org.example.oneflow") + ".tunnel" }
    static let serverAddress = "10.7.0.1"
    static let name = "OneFlow 本机回环"

    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?
    /// Whether this process started the tunnel. A relaunch ends the extension while its status can still read
    /// connected, so the first `ensureOn()` of a launch always starts it afresh; later ones keep a running one (Poki's
    /// native services hold their connections through it).
    private var startedThisRun = false

    static var available: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        guard let plugins = Bundle.main.builtInPlugInsURL else { return false }
        return FileManager.default.fileExists(atPath: plugins.appendingPathComponent("PubFlowTunnel.appex").path)
        #endif
    }

    init() {
        status = Self.available ? .notInstalled : .unsupported
        observer = NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let connection = note.object as? NEVPNConnection, connection === self.manager?.connection else { return }
                self.show()
            }
        }
    }

    /// Reads the saved configuration (no prompt, nothing started).
    func refresh() async {
        guard Self.available, !busy else { return }
        do {
            manager = try await savedManager()
            show()
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    /// Turns the loopback on: adds the configuration the first time, and stops a tunnel whose status is not
    /// disconnected before starting it again (once per launch, see `startedThisRun`). True once it is connected.
    @discardableResult
    func ensureOn() async -> Bool {
        guard Self.available else { status = .unsupported; return false }
        if busy {
            while busy && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(250)) }
            return !Task.isCancelled && isOn
        }
        busy = true
        defer { busy = false }
        do {
            let saved = try await savedManager()
            if saved?.connection.status != .connected {
                // Some proxy loopbacks expose the pairing service even when lockdown refuses a connection.
                let lockdownAnswers = await Self.answers()
                let port = await findPairingPort()
                if lockdownAnswers || port != nil {
                    manager = saved
                    status = .external
                    await usePairingPort(port)
                    return true
                }
            }
            let m = saved ?? NETunnelProviderManager()
            manager = m
            if startedThisRun, m.connection.status == .connected {
                show()
                await usePairingPort(findPairingPort())
                return true
            }
            if m.connection.status != .disconnected, m.connection.status != .invalid {
                m.connection.stopVPNTunnel()
                for _ in 0..<40 where m.connection.status != .disconnected { try? await Task.sleep(for: .milliseconds(250)) }
            }
            let p = NETunnelProviderProtocol()
            p.providerBundleIdentifier = Self.providerID
            p.serverAddress = Self.serverAddress
            p.disconnectOnSleep = false
            p.includeAllNetworks = false
            m.protocolConfiguration = p
            m.localizedDescription = Self.name
            m.isEnabled = true
            // Never on demand: iOS must not bring it up by itself (it would push another VPN aside).
            m.isOnDemandEnabled = false
            status = .connecting
            try await m.saveToPreferences()
            try await m.loadFromPreferences()
            try m.connection.startVPNTunnel()
            startedThisRun = true
            for _ in 0..<60 where m.connection.status != .connected { try? await Task.sleep(for: .milliseconds(250)) }
            guard m.connection.status == .connected else {
                // As Poki does after 15 s: a tunnel that did not come up is stopped, so the next try starts clean.
                m.connection.stopVPNTunnel()
                status = .failed("15 秒内没有连上")
                return false
            }
            // The sample waited this long before its first call over the loopback.
            try? await Task.sleep(for: .seconds(2))
            show()
            await usePairingPort(findPairingPort())
            return isOn
        } catch {
            status = .failed(error.localizedDescription)
            return false
        }
    }

    /// Proxy apps that can loop 10.7.0.1 back (Poki's external VPN choice), by the link each answers to. iOS does not say
    /// which app runs the VPN that is on, so the name is the installed one of these (tunnel-only apps such as Tailscale
    /// do not loop 10.7.0.1 back and are not listed).
    private static let proxyApps: [(name: String, scheme: String)] = [
        ("Shadowrocket", "shadowrocket"), ("Surge", "surge"), ("Quantumult X", "quantumult-x"),
        ("Stash", "stash"), ("Loon", "loon"), ("Clash", "clash"),
    ]

    /// Who holds the loopback when `status` is `.external`, in a phrase: 「Shadowrocket」, or 「A」或「B」 when several of
    /// these apps are installed, or 其他 VPN when none is.
    static func externalVPNName() -> String {
        let installed = proxyApps.filter { app in URL(string: app.scheme + "://").map { UIApplication.shared.canOpenURL($0) } ?? false }
        return installed.isEmpty ? "其他 VPN" : installed.map { "「\($0.name)」" }.joined(separator: "或")
    }

    /// 设置. iOS 27 does not take `App-Prefs:VPN` to the VPN page (it opens 设置 on its 「App」 list, checked on a real iPhone),
    /// so the text next to the button says where to go: 设置 › VPN. OneFlow's own page in 设置 when the system will not open it.
    static func openVPNSettings() {
        guard let vpn = URL(string: "App-Prefs:VPN") else { return }
        UIApplication.shared.open(vpn) { opened in
            guard !opened, let own = URL(string: UIApplication.openSettingsURLString) else { return }
            UIApplication.shared.open(own)
        }
    }

    /// Whether this device's lockdownd (62078) takes a connection at 10.7.0.1 now: the loopback works, whoever runs it.
    static func answers(within seconds: Double = 2) async -> Bool { await reachable(port: 62078, within: seconds) }

    /// Whether a connection to `port` at 10.7.0.1 is taken now (through whichever VPN loops it back).
    static func reachable(port: UInt16, within seconds: Double = 2) async -> Bool {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return false }
        let conn = NWConnection(host: NWEndpoint.Host(serverAddress), port: nwPort, using: .tcp)
        let result: Bool = await withCheckedContinuation { c in
            let once = OnceFlag()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: if once.take() { c.resume(returning: true) }
                case .failed, .waiting, .cancelled: if once.take() { c.resume(returning: false) }
                default: break
                }
            }
            conn.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { if once.take() { c.resume(returning: false) } }
        }
        conn.cancel()
        return result
    }

    /// Only probe advertised ports at our own loopback address. Other devices can announce services on the same Wi-Fi.
    private func findPairingPort() async -> UInt16? {
        portProblem = nil
        if let pairingPort, await Self.reachable(port: pairingPort) { return pairingPort }
        switch await RemotePairingPort.browse() {
        case .denied:
            portProblem = .localNetworkDenied
        case .ports(let found):
            for port in found where port != pairingPort {
                if await Self.reachable(port: port) { return port }
            }
            portProblem = .notFound
        }
        // Previously supported devices can still pair when Bonjour is unavailable.
        if await Self.reachable(port: RemotePairingPort.standard) {
            portProblem = nil
            return RemotePairingPort.standard
        }
        return nil
    }

    private func usePairingPort(_ port: UInt16?) async {
        guard port != pairingPort else { return }
        pairingPort = port
        poki_set_remote_pairing_port(port ?? RemotePairingPort.standard)
        if let port {
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "OneFlow", category: "Pairing")
                .info("Local pairing port \(port, privacy: .public), route \(self.label, privacy: .public)")
        }
        await pairingPortChanged?()
    }

    func turnOff() {
        guard let m = manager, m.connection.status != .disconnected, m.connection.status != .invalid else { return }
        m.connection.stopVPNTunnel()
    }

    private func savedManager() async throws -> NETunnelProviderManager? {
        let all = try await NETunnelProviderManager.loadAllFromPreferences()
        return all.first { ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == Self.providerID }
    }

    private func show() {
        guard Self.available else { status = .unsupported; return }
        guard let m = manager else { status = .notInstalled; return }
        switch m.connection.status {
        case .connected: status = .on
        case .connecting, .reasserting: status = .connecting
        case .disconnecting: status = .disconnecting
        case .disconnected: status = .off
        case .invalid: status = .notInstalled
        @unknown default: status = .off
        }
    }
}

/// True the first time only (one answer to a continuation).
private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
}
