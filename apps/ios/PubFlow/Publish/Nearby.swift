import Foundation
import Network


/// A 发布机 on this Wi-Fi network: found over Bonjour, or brought by its QR code. What it says about itself is not taken
/// on its word: its certificate is checked against `pin` on every request, and the 4 digits shown when pairing are made
/// from that certificate (`PairPin.check`), so one standing in for it shows other digits than the Mac.
struct NearbyPublisher: Identifiable, Hashable {
    /// As it calls itself on the network; empty when it came in a QR code.
    let name: String
    /// The relay's id for it (`p_…`); empty when it came in a QR code.
    let publisher: String
    let url: URL
    let pin: String
    /// What it is, as it says on the network (`kind=ipad`); nil from a 发布机 that does not say (a Mac's relay).
    var kind: String? = nil

    var id: String { publisher + "|" + url.absoluteString }

    init(name: String = "", publisher: String = "", url: URL, pin: String, kind: String? = nil) {
        self.kind = kind
        self.name = name
        self.publisher = publisher
        self.url = url
        self.pin = pin
    }

    /// From a Bonjour service: its name and TXT record (`v=1 pub=p_… host=mac-mini.local port=47291 pin=…`). Nil for
    /// anything not quite right, and for a host not on this network (in demo runs: not on this Mac).
    init?(service: String, txt: [String: String]) {
        guard txt["v"] == "1",
              let pub = txt["pub"], pub.range(of: #"^p_[0-9a-f]{16}$"#, options: .regularExpression) != nil,
              let host = txt["host"]?.lowercased(), host.range(of: #"^[a-z0-9][a-z0-9.-]{0,252}$"#, options: .regularExpression) != nil,
              let port = txt["port"].flatMap({ Int($0) }), (1...65535).contains(port),
              let pin = txt["pin"], PairPin.valid(pin),
              let url = URL(string: "https://\(host):\(port)/api/") else { return nil }
        #if DEBUG
        // Demo runs reach a relay on this Mac only (`Relay.allowed`): the test's, never a real 发布机 on the network.
        if DemoSeed.enabled && !DemoSeed.lanPublishers {
            guard ["127.0.0.1", "localhost"].contains(host) else { return nil }
        } else {
            guard RelayAddress.onLAN(url) else { return nil }
        }
        #else
        guard RelayAddress.onLAN(url) else { return nil }
        #endif
        let shown = String(service.filter { !$0.isNewline }.prefix(40)).trimmingCharacters(in: .whitespaces)
        let kind = txt["kind"].flatMap { ["macmini", "macbook", "imac", "mac", "ipad", "iphone"].contains($0) ? $0 : nil }
        self.init(name: shown.isEmpty ? "发布机" : shown, publisher: pub, url: url, pin: pin, kind: kind)
    }
}

/// Looks for 发布机 on this Wi-Fi network while 添加发布机 is open.
@MainActor
final class NearbyPublishers: ObservableObject {
    enum State: Equatable {
        case searching
        /// The 本地网络 permission was turned down: nothing on the network can be seen.
        case denied
        case failed
    }

    static let service = "_oneflow._tcp"

    @Published private(set) var found: [NearbyPublisher] = []
    @Published private(set) var state: State = .searching
    private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: Self.service, domain: "local."), using: .tcp)
        b.stateUpdateHandler = { [weak self] s in
            MainActor.assumeIsolated { self?.update(s) }
        }
        b.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated {
                // One 发布机 seen on two interfaces (Wi-Fi and Ethernet) is listed once.
                var seen = Set<String>()
                self?.found = results.compactMap(Self.publisher).filter { seen.insert($0.id).inserted }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            }
        }
        b.start(queue: .main)
        browser = b
        state = .searching
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }

    /// Looked for again: back from Settings with 本地网络 turned on, or 重试 after a failure (a browser turned down once
    /// stays so).
    func restart() {
        stop()
        found = []
        start()
    }

    private static func publisher(_ r: NWBrowser.Result) -> NearbyPublisher? {
        guard case let .service(name, _, _, _) = r.endpoint, case let .bonjour(txt) = r.metadata else { return nil }
        return NearbyPublisher(service: name, txt: txt.dictionary)
    }

    private func update(_ s: NWBrowser.State) {
        switch s {
        case .ready:
            state = .searching
        case let .waiting(error), let .failed(error):
            if case let .dns(code) = error, code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) {
                state = .denied
            } else if case .failed = s {
                state = .failed
            }
        default:
            break
        }
    }
}
