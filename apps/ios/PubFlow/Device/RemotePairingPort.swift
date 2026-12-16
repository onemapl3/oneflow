import Foundation
import Network

/// The service is advertised on Wi-Fi. Loopback checks which of these ports answers on this device.
enum RemotePairingPort {
    static let standard: UInt16 = 49152

    enum Found {
        case ports([UInt16])
        /// 设置 › OneFlow › 本地网络 is off: Bonjour answers nothing then.
        case denied
    }

    /// The ports of the `_remotepairing._tcp` services in this network (this device's and others'), after `seconds`.
    static func browse(seconds: Double = 3) async -> Found {
        let collector = Collector()
        let browser = NWBrowser(for: .bonjour(type: "_remotepairing._tcp", domain: nil), using: .tcp)
        browser.stateUpdateHandler = { state in
            switch state {
            case .waiting(let error), .failed(let error):
                if case .dns(let code) = error, code == -65570 { collector.denied() }
            default: break
            }
        }
        browser.browseResultsChangedHandler = { results, _ in collector.set(results.map(\.endpoint)) }
        browser.start(queue: .global())
        try? await Task.sleep(for: .seconds(seconds))
        browser.cancel()
        let (endpoints, wasDenied) = collector.snapshot()
        if wasDenied && endpoints.isEmpty { return .denied }
        var ports: [UInt16] = []
        await withTaskGroup(of: UInt16?.self) { group in
            for endpoint in endpoints { group.addTask { await port(of: endpoint) } }
            for await found in group { if let found, !ports.contains(found) { ports.append(found) } }
        }
        return .ports(ports)
    }

    /// The port a Bonjour service is on, from a connection made to it (cut again at once).
    private static func port(of endpoint: NWEndpoint) async -> UInt16? {
        let connection = NWConnection(to: endpoint, using: .tcp)
        return await withCheckedContinuation { continuation in
            let once = Once()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if once.take() {
                        var port: UInt16?
                        if case .hostPort(_, let p)? = connection.currentPath?.remoteEndpoint { port = p.rawValue }
                        continuation.resume(returning: port)
                        connection.cancel()
                    }
                case .failed, .cancelled:
                    if once.take() { continuation.resume(returning: nil) }
                default: break
                }
            }
            connection.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                if once.take() { continuation.resume(returning: nil) }
                connection.cancel()
            }
        }
    }

    private final class Collector: @unchecked Sendable {
        private let lock = NSLock()
        private var endpoints: [NWEndpoint] = []
        private var wasDenied = false
        func set(_ new: [NWEndpoint]) { lock.withLock { endpoints = new } }
        func denied() { lock.withLock { wasDenied = true } }
        func snapshot() -> ([NWEndpoint], Bool) { lock.withLock { (endpoints, wasDenied) } }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func take() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
    }
}
