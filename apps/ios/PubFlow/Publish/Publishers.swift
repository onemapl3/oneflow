import CryptoKit
import Foundation
import Security
import SwiftUI
import UIKit


/// A publishing Mac this phone is paired with. Nothing here is secret: the phone's token for it is in the Keychain
/// (`PublisherKeychain`), on this phone only.
struct PairedPublisher: Codable, Hashable, Identifiable {
    var id: String
    /// The relay's id for it (`p_…`).
    var publisher: String
    var name: String
    var relay: URL
    /// This phone as the relay knows it (`d_…`), and the name it was paired under.
    var device: String
    var deviceName: String
    var paired: Date
    var pin: String?
    var kind: String?
    var twin: String?

    /// An iPad or iPhone: it posts 朋友圈 and 小红书实况 itself and cannot take the web platforms.
    var isDevice: Bool { kind == "ipad" || kind == "iphone" }

    init(publisher: String, name: String, relay: URL, device: String, deviceName: String, paired: Date, pin: String? = nil,
         kind: String? = nil, twin: String? = nil) {
        self.kind = kind
        self.twin = twin
        id = Self.key(relay: relay, publisher: publisher)
        self.publisher = publisher
        self.name = name
        self.relay = relay
        self.device = device
        self.deviceName = deviceName
        self.paired = paired
        self.pin = pin
    }

    /// Reached on this Wi-Fi network, with nothing in between.
    var onLAN: Bool { pin != nil }

    /// Found through iCloud 同步 and reached only that way (it has no relay of its own on this phone): its "relay" is
    /// `icloud://<id>`, and there is no token.
    var cloudOnly: Bool { relay.scheme == "icloud" }

    /// How the phone reaches it, as shown in the list of 发布机: 同一 Wi-Fi 网络, 自建服务器, or iCloud 同步.
    var connection: String {
        if cloudOnly { return "iCloud 同步" }
        if onLAN { return "同一 Wi-Fi 网络" }
        return OfficialRelay.isOfficial(relay) ? "OneFlow 官方服务器" : "自建服务器"
    }

    static func key(relay: URL, publisher: String) -> String {
        guard var c = URLComponents(url: relay, resolvingAgainstBaseURL: false) else { return relay.absoluteString + "|" + publisher }
        let scheme = c.scheme?.lowercased()
        let host = c.host?.lowercased()
        let port = c.port
        c.scheme = scheme
        c.host = host
        if (scheme == "https" && port == 443) || (scheme == "http" && port == 80) { c.port = nil }
        return (c.string ?? relay.absoluteString) + "|" + publisher
    }
}

/// The phone's tokens, one per publisher: readable once the phone was unlocked after it started (a locked phone goes
/// on uploading in the background), never synced and never moved to another phone (a new phone pairs again).
enum PublisherKeychain {
    private static let service = "org.example.oneflow.publisher"
    #if DEBUG
    /// Demo runs and unit tests keep tokens in memory only: nothing of theirs is left on the simulator (and an unsigned
    /// simulator build has no Keychain).
    @MainActor static var inMemory = DemoSeed.enabled
    @MainActor private static var memory: [String: String] = [:]
    /// What the Keychain said last, for a test to tell "no Keychain here" from a failure.
    @MainActor private(set) static var lastStatus: OSStatus = errSecSuccess
    #endif

    /// Tokens read this run: screens ask for the publisher on every redraw (`Relay.shared`). Only found ones are kept, so
    /// one not readable yet (before the first unlock) is asked again.
    @MainActor private static var read: [String: String] = [:]

    @MainActor
    static func token(_ publisher: String) -> String? {
        #if DEBUG
        if inMemory { return memory[publisher] }
        #endif
        if let t = read[publisher] { return t }
        var q = query(publisher)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data,
              let t = String(data: d, encoding: .utf8) else {
            #if targetEnvironment(macCatalyst)
            if let t = MacTokenFile.token(publisher) { read[publisher] = t; return t }
            #endif
            return nil
        }
        read[publisher] = t
        return t
    }

    @discardableResult @MainActor
    static func set(_ token: String, for publisher: String) -> Bool {
        #if DEBUG
        if inMemory {
            memory[publisher] = token
            return true
        }
        #endif
        let data = Data(token.utf8)
        var status = SecItemUpdate(query(publisher) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query(publisher)
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(add as CFDictionary, nil)
        }
        #if DEBUG
        lastStatus = status
        #endif
        #if targetEnvironment(macCatalyst)
        // The Mac build has no keychain access group (no provisioning profile): the Keychain refuses, and the token is kept in
        // a file only this user can read, in the app's data folder.
        if status != errSecSuccess, MacTokenFile.set(token, for: publisher) {
            read[publisher] = token
            return true
        }
        #endif
        read[publisher] = status == errSecSuccess ? token : nil
        return status == errSecSuccess
    }

    @MainActor
    static func remove(_ publisher: String) {
        #if DEBUG
        if inMemory {
            memory[publisher] = nil
            return
        }
        #endif
        read[publisher] = nil
        SecItemDelete(query(publisher) as CFDictionary)
        #if targetEnvironment(macCatalyst)
        MacTokenFile.remove(publisher)
        #endif
    }

    private static func query(_ publisher: String) -> [String: Any] {
        var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: publisher]
        #if targetEnvironment(macCatalyst)
        q[kSecUseDataProtectionKeychain as String] = false
        #endif
        return q
    }
}

/// Which publishing Macs this phone is paired with, which one new posts go to, and what became of the token built into
/// the app. Kept in publishers.json beside projects.json; demo runs keep it in memory.
@MainActor
final class PublisherBook: ObservableObject {
    static let shared = PublisherBook(file: PublisherBook.standardFile)

    struct Saved: Codable, Equatable {
        var publishers: [PairedPublisher] = []
        var defaultID: String?
        /// The publisher the records from before pairing went to (they name none): the one the built-in token stood
        /// for, learnt when it was swapped for this phone's own.
        var legacyPublisher: String?
        /// The built-in token was swapped, the person removed the publisher, or the relay no longer takes it: never used
        /// again.
        var legacyDone: Bool?
        var alsoIDs: [String]?
    }

    @Published private(set) var saved = Saved()
    private let file: URL?
    /// publishers.json is there and could not be read this run (the phone not unlocked since it started): nothing is
    /// written over it.
    private var unreadable = false
    private var upgrading = false

    init(file: URL?) {
        self.file = file
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return }
        guard let d = try? Data(contentsOf: file) else {
            unreadable = true
            return
        }
        if let s = try? JSONDecoder().decode(Saved.self, from: d) {
            saved = s
        } else {
            // Not readable as it is: kept aside, and the phone pairs again.
            try? d.write(to: file.deletingLastPathComponent().appendingPathComponent("publishers-unreadable.json"))
        }
    }

    static var standardFile: URL? {
        #if DEBUG
        if DemoSeed.enabled { return nil }
        #endif
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PubFlow", isDirectory: true).appendingPathComponent("publishers.json")
    }

    var current: PairedPublisher? {
        let picked = saved.publishers.first { $0.id == saved.defaultID && $0.twin == nil } ?? listed.first
        if let p = picked, p.isDevice, let mac = listed.first(where: { !$0.isDevice }) { return mac }
        return picked
    }

    var lineup: [PairedPublisher] {
        guard let c = current else { return [] }
        return [c] + listed.filter { $0.id != c.id }
    }

    /// The 发布机 as the person sees them: the second ways to one (`PairedPublisher.twin`) are not listed.
    var listed: [PairedPublisher] { saved.publishers.filter { $0.twin == nil } }

    /// The second way to `p`, when it has one.
    func twin(of p: PairedPublisher) -> PairedPublisher? { saved.publishers.first { $0.twin == p.id } }


    func publisher(_ id: String) -> PairedPublisher? { saved.publishers.first { $0.id == id } }

    /// Still on the token built into the app: nothing paired, the built-in token not swapped or dropped yet.
    var onBuiltIn: Bool { saved.publishers.isEmpty && saved.legacyDone != true && Relay.builtIn != nil }

    @discardableResult
    func add(_ p: PairedPublisher, token: String, fromBuiltIn: Bool = false, lead: Bool = true) -> Bool {
        guard !unreadable else { return false }
        let before = PublisherKeychain.token(p.id)
        guard PublisherKeychain.set(token, for: p.id) else { return false }
        var next = saved
        next.publishers.removeAll { $0.id == p.id }
        // The same 发布机 found through iCloud before is this one now (one list, one entry): its records and the default
        // pass to the pairing.
        let wasCloud = next.publishers.filter { $0.cloudOnly && $0.publisher == p.publisher && !p.cloudOnly }.map(\.id)
        next.publishers.removeAll { wasCloud.contains($0.id) }
        next.publishers.append(p)
        let kept = next.defaultID.flatMap { d in next.publishers.first { $0.id == d && $0.twin == nil } }
        if lead || kept == nil || kept?.id == p.id { next.defaultID = p.id }
        if fromBuiltIn {
            next.legacyPublisher = p.id
            next.legacyDone = true
        }
        guard write(next) else {
            if let before { PublisherKeychain.set(before, for: p.id) } else { PublisherKeychain.remove(p.id) }
            return false
        }
        saved = next
        return true
    }

    /// A 发布机 found in the user's iCloud (设置 → iCloud 同步) that this phone does not have yet, added without becoming the
    /// one posts go to (unless it is the first). One the person removed is not added again; one already here by any other
    /// way (its relay's id is the same) stays as it is, and iCloud is its way when that one cannot be reached.
    func addCloud(_ f: CloudRelay.Found, removed: Set<String>) {
        guard !unreadable, !removed.contains(f.id), !saved.publishers.contains(where: { $0.publisher == f.id }),
              let url = URL(string: "icloud://\(f.id)") else { return }
        let p = PairedPublisher(publisher: f.id, name: f.name, relay: url, device: "icloud", deviceName: PhoneInfo.standard.name, paired: Date())
        var next = saved
        next.publishers.append(p)
        if next.defaultID == nil { next.defaultID = p.id }
        guard write(next) else { return }
        saved = next
    }

    /// Keeps the second way to a 发布机 paired here (its token too), without making it the one new posts go to; one kept
    /// before for the same 发布机 is replaced. False, and nothing changed, when it could not be kept.
    @discardableResult
    func addTwin(_ t: PairedPublisher, token: String) -> Bool {
        guard !unreadable, let of = t.twin, let parent = publisher(of), parent.twin == nil else { return false }
        let before = PublisherKeychain.token(t.id)
        guard PublisherKeychain.set(token, for: t.id) else { return false }
        var next = saved
        let replaced = next.publishers.filter { $0.twin == of && $0.id != t.id }.map(\.id)
        next.publishers.removeAll { $0.id == t.id || $0.twin == of }
        next.publishers.append(t)
        guard write(next) else {
            if let before { PublisherKeychain.set(before, for: t.id) } else { PublisherKeychain.remove(t.id) }
            return false
        }
        saved = next
        replaced.forEach(PublisherKeychain.remove)
        return true
    }

    /// What a 发布机 says it is, kept for its icon and its second way (an iPad reached through a 自建服务器 still is one).
    func setKind(_ kind: String, for id: String) {
        guard !unreadable, saved.publishers.contains(where: { ($0.id == id || $0.twin == id) && $0.kind != kind }) else { return }
        var next = saved
        for i in next.publishers.indices where next.publishers[i].id == id || next.publishers[i].twin == id {
            next.publishers[i].kind = kind
        }
        if write(next) { saved = next }
    }

    /// Forgets a publisher here (its token too), and its second way with it. The records stay. Removing the last one, the
    /// built-in token is not taken up again either: the phone is unpaired until it pairs. False, and nothing changed,
    /// when it could not be kept.
    @discardableResult
    func remove(_ id: String) -> Bool {
        var next = saved
        // One found through iCloud is not found again by the next look.
        if let p = publisher(id), p.cloudOnly { CloudSync.shared.forget(p.publisher) }
        let gone = next.publishers.filter { $0.id == id || $0.twin == id }.map(\.id)
        next.publishers.removeAll { gone.contains($0.id) }
        next.alsoIDs?.removeAll { gone.contains($0) }
        if let d = next.defaultID, gone.contains(d) { next.defaultID = next.publishers.first { $0.twin == nil }?.id }
        if next.legacyPublisher == id || next.publishers.isEmpty { next.legacyDone = true }
        guard write(next) else { return false }
        saved = next
        gone.forEach(PublisherKeychain.remove)
        return true
    }

    @discardableResult
    func setDefault(_ id: String) -> Bool {
        guard !unreadable, let p = publisher(id), p.twin == nil else { return false }
        guard current?.id != id else { return true }
        var next = saved
        next.defaultID = id
        next.alsoIDs?.removeAll { $0 == id }
        guard write(next) else { return false }
        saved = next
        return true
    }

    /// Stops using the token built into the app (移除 while still on it, or the relay no longer takes it).
    @discardableResult
    func dropBuiltIn() -> Bool {
        var next = saved
        next.legacyDone = true
        guard write(next) else { return false }
        saved = next
        return true
    }

    func upgradeIfNeeded() async {
        guard saved.publishers.isEmpty, saved.legacyDone != true, !upgrading, !unreadable, let built = Relay.builtIn else { return }
        #if DEBUG
        // Demo runs with a test relay only when asked (`-pfUpgrade`): the others use it as the built-in token.
        if DemoSeed.enabled && !DemoSeed.args.contains("-pfUpgrade") { return }
        #endif
        #if targetEnvironment(simulator)
        if !ProcessInfo.processInfo.arguments.contains("-pfUpgrade") { return }
        #endif
        upgrading = true
        defer { upgrading = false }
        let phone = PhoneInfo.standard
        do {
            let issued = try await Relay(cfg: built).upgrade(phone: phone)
            let p = PairedPublisher(publisher: issued.publisher.id, name: issued.publisher.name ?? "发布机", relay: built.url,
                                    device: issued.device.id, deviceName: issued.device.name ?? phone.name, paired: Date())
            guard add(p, token: issued.token, fromBuiltIn: true) else { return }
        } catch RelayError.revoked {
            // The relay no longer takes the built-in token (step 2 retires it): pair with the QR code instead.
            dropBuiltIn()
        } catch {
            return
        }
        Machine.shared.reset()
        await Machine.shared.refresh(force: true)
    }

    /// Writes `s` to publishers.json; false when it could not be (demo runs keep it in memory).
    private func write(_ s: Saved) -> Bool {
        guard let file else { return true }
        guard !unreadable else { return false }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(s).write(to: file, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}

/// This phone as the 发布机 is told: a name the person can tell apart on the Mac, and the model.
struct PhoneInfo: Equatable {
    var name: String
    var model: String

    /// "iPhone" or "iPad" (since iOS 16 an app is not told the name the person gave the phone), and "iPhone17,1".
    @MainActor
    static var standard: PhoneInfo {
        #if targetEnvironment(macCatalyst)
        let host = ProcessInfo.processInfo.hostName.replacingOccurrences(of: ".local", with: "")
        return PhoneInfo(name: host.isEmpty ? "Mac" : host, model: machine)
        #elseif targetEnvironment(simulator)
        // "iPhone 模拟器": test pairings made from a simulator would otherwise read "iPhone" on the 发布机, the same as a real phone.
        return PhoneInfo(name: UIDevice.current.model + " 模拟器", model: machine)
        #else
        return PhoneInfo(name: UIDevice.current.model, model: machine)
        #endif
    }

    static var machine: String {
        if let sim = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] { return sim }
        var u = utsname()
        uname(&u)
        return withUnsafeBytes(of: &u.machine) { raw in String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self) }
    }
}

/// The 8-letter 配对码 the Mac shows (no 0/O/1/I/L to misread).
enum PairCode {
    static let alphabet = Set("23456789ABCDEFGHJKMNPQRSTUVWXYZ")
    /// In the relay's order (its `CODE_ALPHABET`), for `PairPin.commitment`.
    static let ordered = Array("23456789ABCDEFGHJKMNPQRSTUVWXYZ")

    /// What was typed, as the relay takes it: capitals, no dashes or spaces; nil unless it is 8 letters of the alphabet.
    static func normalized(_ typed: String) -> String? {
        let s = typed.uppercased().filter { $0 != "-" && !$0.isWhitespace }
        guard s.count == 8, s.allSatisfy({ alphabet.contains($0) }) else { return nil }
        return s
    }

    /// As typed into the field: capitals, a dash after the fourth (K7M9-P4X2), no more than 8 letters.
    static func display(_ typed: String) -> String {
        let s = String(typed.uppercased().filter { $0.isLetter || $0.isNumber }.prefix(8))
        guard s.count > 4 else { return s }
        return String(s.prefix(4)) + "-" + String(s.dropFirst(4))
    }
}

enum RelayAddress {
    static let owner = URL(string: "https://relay.invalid/api/")!

    @MainActor
    static var home: URL? {
        #if DEBUG
        if DemoSeed.enabled { return DemoSeed.pairRelay ?? DemoSeed.testRelay?.url }
        #endif
        return RelayConfig.bundled?.url
    }

    /// A relay typed or read from a QR code: https only, except a relay on this Mac (127.0.0.1, localhost) in debug
    /// builds. "relay.example.com" is https://relay.example.com/api/.
    static func parse(_ typed: String) -> URL? {
        var s = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.contains("://") { s = "https://" + s }
        guard var c = URLComponents(string: s), let scheme = c.scheme?.lowercased(), let host = c.host?.lowercased(),
              !host.isEmpty else { return nil }
        let local = ["127.0.0.1", "localhost"].contains(host)
        #if DEBUG
        guard scheme == "https" || (scheme == "http" && local) else { return nil }
        #else
        guard scheme == "https", !local else { return nil }
        #endif
        if c.path.isEmpty || c.path == "/" { c.path = "/api/" }
        if !c.path.hasSuffix("/") { c.path += "/" }
        c.query = nil
        c.fragment = nil
        c.user = nil
        c.password = nil
        return c.url
    }

    static func label(_ url: URL) -> String {
        guard let host = url.host else { return url.absoluteString }
        return url.port.map { "\(host):\($0)" } ?? host
    }

    static func onLAN(_ url: URL) -> Bool {
        guard var host = url.host?.lowercased() else { return false }
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        while host.hasSuffix(".") { host.removeLast() }
        if host.hasSuffix(".local") || host == "local" { return true }
        var v4 = in_addr()
        if host.split(separator: ".", omittingEmptySubsequences: false).count == 4, inet_pton(AF_INET, host, &v4) == 1 {
            return privateIPv4(UInt32(bigEndian: v4.s_addr))
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host.split(separator: "%").first.map(String.init) ?? host, &v6) == 1 {
            let b = withUnsafeBytes(of: &v6) { Array($0) }
            if b[0] & 0xfe == 0xfc { return true }  // fc00::/7, private
            if b[0] == 0xfe, b[1] & 0xc0 == 0x80 { return true }  // fe80::/10, link-local
            if b[0..<10].allSatisfy({ $0 == 0 }), b[10] == 0xff, b[11] == 0xff {  // ::ffff:a.b.c.d
                return privateIPv4(UInt32(b[12]) << 24 | UInt32(b[13]) << 16 | UInt32(b[14]) << 8 | UInt32(b[15]))
            }
            return false
        }
        // A number not written as a whole address (10.1, 167772161, 0x0a.0.0.1): where it goes is not plain to see, so it
        // is held to a certificate like an address on this network.
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        func number(_ p: Substring) -> Bool {
            if p.hasPrefix("0x") { return p.count > 2 && p.dropFirst(2).allSatisfy(\.isHexDigit) }
            return !p.isEmpty && p.allSatisfy { $0.isASCII && $0.isNumber }
        }
        return (1...4).contains(parts.count) && parts.allSatisfy(number)
    }

    private static func privateIPv4(_ a: UInt32) -> Bool {
        let o1 = a >> 24, o2 = (a >> 16) & 0xff
        return o1 == 10 || (o1 == 172 && (16...31).contains(o2)) || (o1 == 192 && o2 == 168) || (o1 == 169 && o2 == 254)
    }
}

enum PairPin {
    static func valid(_ s: String) -> Bool { s.range(of: #"^[A-Za-z0-9_-]{43}$"#, options: .regularExpression) != nil }

    static func of(_ der: Data) -> String {
        Data(SHA256.hash(data: der)).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// The 4 digits shown on the phone and on the Mac when pairing on the local network, made from the code and the
    /// certificate: someone in between, with a certificate of their own, makes the phone show other digits than the Mac.
    /// `code` as the relay takes it (`PairCode.normalized`).
    static func check(code: String, pin: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(("oneflow-pair-check-v1:" + pin).utf8),
                                                  using: SymmetricKey(data: Data(code.utf8)))
        let n = mac.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return String(format: "%04d", n % 10000)
    }

    static func commitment(head: String, pin: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(("oneflow-pair-code-v1:" + pin).utf8),
                                                  using: SymmetricKey(data: Data(head.utf8)))
        var n = mac.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        var out = ""
        for _ in 0..<4 {
            out.append(PairCode.ordered[Int(n % UInt64(PairCode.ordered.count))])
            n /= UInt64(PairCode.ordered.count)
        }
        return out
    }

    static func fits(code: String, pin: String) -> Bool {
        code.count == 8 && commitment(head: String(code.prefix(4)), pin: pin) == String(code.suffix(4))
    }
}

struct PairLink: Equatable {
    var code: String
    var relay: URL?
    /// The certificate of the 发布机 at `relay`, read off the Mac's own screen: nobody on the network can stand in for it.
    var pin: String?

    init(code: String, relay: URL? = nil, pin: String? = nil) {
        self.code = code
        self.relay = relay
        self.pin = pin
    }

    /// Nil for anything else. A link never pairs on its own: it fills in the page where 配对 is pressed.
    init?(_ url: URL) {
        guard url.scheme?.lowercased() == "oneflow", url.host?.lowercased() == "pair",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let c = items.first(where: { $0.name == "c" })?.value.flatMap(PairCode.normalized) else { return nil }
        code = c
        if let r = items.first(where: { $0.name == "r" })?.value {
            guard let u = RelayAddress.parse(r) else { return nil }
            relay = u
        }
        if let k = items.first(where: { $0.name == "k" })?.value {
            guard PairPin.valid(k), relay != nil else { return nil }
            pin = k
        }
        // One on the local network is reached with its certificate only.
        if let r = relay, RelayAddress.onLAN(r), pin == nil { return nil }
    }

    init?(_ text: String) {
        guard let u = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        self.init(u)
    }
}

/// The relay's pairing calls that go without a token: the phone claims the code, then collects its token once the Mac
/// has said 允许.
enum PairingAPI {
    struct Named: Decodable {
        let id: String?
        let name: String?
    }

    struct Claimed: Decodable {
        let id: String
        /// The 4 digits shown on the phone and on the Mac.
        let check: String
        /// What collects the token: only this phone has it.
        let poll: String
        let publisher: Named?
        let expires: Date?

        enum CodingKeys: String, CodingKey { case id, check, poll, publisher, expires }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            check = try c.decode(String.self, forKey: .check)
            poll = try c.decode(String.self, forKey: .poll)
            publisher = try? c.decodeIfPresent(Named.self, forKey: .publisher)
            expires = RelayTime.decode(c, .expires)
        }
    }

    struct Result: Decodable {
        let state: String
        let token: String?
        let publisher: Named?
        let device: Named?
    }

    /// `pin`: the certificate of a 发布机 on this Wi-Fi network. Its 4 digits are made from the code and that certificate
    /// (`PairPin.check`): other digits from the relay mean someone in between, and nothing is shown to compare.
    static func claim(relay: URL, code: String, phone: PhoneInfo, pin: String? = nil) async throws -> Claimed {
        // On the local network the code has to be the one this 发布机 (this certificate) made, or none of it is sent.
        if let pin, !PairPin.fits(code: code, pin: pin) { throw RelayError.codeMismatch }
        let body = try JSONSerialization.data(withJSONObject: ["code": code, "phone": ["name": phone.name, "model": phone.model]])
        let d = try await Relay.send(relay.appendingPathComponent("pairings/claim"), method: "POST", body: body,
                                     type: "application/json", token: nil, timeout: 20, pin: pin)
        let claimed = try JSONDecoder().decode(Claimed.self, from: d)
        // Only what the relay should send: a pairing id it made, four digits.
        guard claimed.id.range(of: #"^pr_[0-9a-f]{16}$"#, options: .regularExpression) != nil,
              claimed.check.range(of: #"^[0-9]{4}$"#, options: .regularExpression) != nil else {
            throw RelayError.http(502, "bad claim")
        }
        if let pin, claimed.check != PairPin.check(code: code, pin: pin) { throw RelayError.checkMismatch }
        return claimed
    }

    static func result(relay: URL, id: String, poll: String, pin: String? = nil) async throws -> Result {
        let body = try JSONSerialization.data(withJSONObject: ["poll": poll])
        let d = try await Relay.send(relay.appendingPathComponent("pairings/\(id)/result"), method: "POST", body: body,
                                     type: "application/json", token: nil, timeout: 20, pin: pin)
        return try JSONDecoder().decode(Result.self, from: d)
    }
}

/// One pairing, from the code to the token kept: claim the code, wait for 允许 on the Mac (the 4 digits on both), then
/// keep the token and ask the Mac to look at its logins.
@MainActor
final class PairingFlow: ObservableObject {
    enum Step: Equatable {
        case form
        case claiming
        /// The code is claimed: waiting for 允许 on the Mac, the 4 digits shown on both.
        case waiting(check: String, mac: String)
        case paired(PairedPublisher)
    }

    @Published private(set) var step: Step = .form
    /// Why the last try did not pair, shown on top of the form.
    @Published private(set) var problem: String?
    /// The relay could not be reached a few times in a row while waiting for 允许: said, and asked again.
    @Published private(set) var retrying = false
    @Published var code: String
    @Published var phoneName: String
    @Published var otherRelay: Bool
    @Published var relayText: String
    @Published private(set) var lan: NearbyPublisher?
    @Published private(set) var awaitingConfirm = false
    private var confirmed = false
    /// The code came in a link (or a QR code read here): it is not sent to one found on the network instead.
    private var linked: Bool
    private var task: Task<Void, Never>?

    init(link: PairLink? = nil) {
        code = link.map { PairCode.display($0.code) } ?? ""
        phoneName = PhoneInfo.standard.name
        linked = link != nil
        let home = RelayAddress.home
        if let r = link?.relay, let k = link?.pin {
            lan = NearbyPublisher(url: r, pin: k)
            otherRelay = false
            relayText = ""
        } else {
            let picked = link?.relay
            let other = picked != nil && picked != home
            otherRelay = other
            relayText = other ? picked?.absoluteString ?? "" : ""
        }
    }

    /// Where the code is claimed: a relay typed under 自建中转站, else the 发布机 picked on this network, else the
    /// usual relay.
    var relay: URL? { otherRelay ? RelayAddress.parse(relayText) : lan?.url ?? RelayAddress.home }
    /// The certificate the relay has to show: that of the 发布机 picked on this network.
    var pin: String? { otherRelay ? nil : lan?.pin }
    var onLAN: Bool { pin != nil }
    var trimmedName: String { phoneName.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// One on the local network is never asked without its certificate (an address typed under 自建中转站).
    var canStart: Bool {
        guard PairCode.normalized(code) != nil, let relay, step == .form else { return false }
        return pin != nil || !RelayAddress.onLAN(relay)
    }

    func picked(_ n: NearbyPublisher) -> Bool { !otherRelay && lan?.url == n.url && lan?.pin == n.pin }

    func select(_ n: NearbyPublisher) {
        lan = n
        otherRelay = false
    }

    func use(_ link: PairLink) {
        code = PairCode.display(link.code)
        linked = true
        if let r = link.relay, let k = link.pin {
            lan = NearbyPublisher(url: r, pin: k)
            otherRelay = false
        } else if let r = link.relay, r != RelayAddress.home {
            lan = nil
            otherRelay = true
            relayText = r.absoluteString
        } else {
            lan = nil
            otherRelay = false
        }
    }

    /// The 4 digits on the phone are the ones the Mac shows: the token is collected once the Mac has said 允许.
    func confirmCheck() {
        confirmed = true
        awaitingConfirm = false
    }

    /// The only one found on this network is picked, unless something else was chosen or the code came in a link.
    func autoPick(_ found: [NearbyPublisher]) {
        guard lan == nil, !otherRelay, !linked, step == .form, found.count == 1 else { return }
        lan = found[0]
    }

    var codeHint: String? {
        let typed = code.uppercased().filter { $0 != "-" && !$0.isWhitespace }
        return typed.contains(where: { "01ILO".contains($0) }) ? "配对码里没有 0、1、I、L、O，核对一下是不是看错了" : nil
    }

    func start() {
        guard canStart, let c = PairCode.normalized(code), let relay else { return }
        // Left empty, the phone goes by its kind ("iPhone").
        let name = trimmedName.isEmpty ? PhoneInfo.standard.name : trimmedName
        let phone = PhoneInfo(name: String(name.prefix(40)), model: PhoneInfo.machine)
        problem = nil
        retrying = false
        confirmed = false
        awaitingConfirm = false
        step = .claiming
        task?.cancel()
        let pin = pin
        task = Task { await run(code: c, relay: relay, phone: phone, pin: pin) }
    }

    func cancel() {
        task?.cancel()
        task = nil
        awaitingConfirm = false
        if step != .form, !isPaired { step = .form }
    }

    var isPaired: Bool {
        if case .paired = step { return true }
        return false
    }

    /// Back to the form, saying why. A code that can no longer be used is cleared, so 配对 is not pressed on it again.
    private func stop(_ why: String, codeUsedUp: Bool = false) {
        problem = why
        retrying = false
        awaitingConfirm = false
        if codeUsedUp { code = "" }
        step = .form
    }

    private func run(code: String, relay: URL, phone: PhoneInfo, pin: String?) async {
        let lan = pin != nil
        let claimed: PairingAPI.Claimed
        do {
            claimed = try await PairingAPI.claim(relay: relay, code: code, phone: phone, pin: pin)
        } catch is CancellationError {
            return
        } catch {
            stop(Self.message(error, claiming: true, lan: lan))
            return
        }
        let mac = claimed.publisher?.name ?? "发布机"
        step = .waiting(check: claimed.check, mac: mac)
        var deadline = (claimed.expires ?? Date().addingTimeInterval(600)).addingTimeInterval(30)
        if lan {
            // Nothing collected before the person says the digits match: a fake 发布机 can approve itself, the person
            // comparing with the real Mac's screen cannot be made to see the same digits.
            awaitingConfirm = true
            let confirmBy = deadline.addingTimeInterval(600)
            while !confirmed {
                if Task.isCancelled { return }
                if Date() > confirmBy {
                    awaitingConfirm = false
                    stop("配对码过期了，请在 Mac 上重新出码", codeUsedUp: true)
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
            // Confirmed late, the token may still be waiting (允许 keeps it 10 minutes): asked until then.
            deadline = confirmBy
        }
        var misses = 0
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            if Task.isCancelled { return }
            do {
                let r = try await PairingAPI.result(relay: relay, id: claimed.id, poll: claimed.poll, pin: pin)
                misses = 0
                retrying = false
                switch r.state {
                case "approved":
                    guard let token = r.token, let pid = r.publisher?.id, let did = r.device?.id else {
                        stop("没拿到配对结果，请在 Mac 上重新出码", codeUsedUp: true)
                        return
                    }
                    let p = PairedPublisher(publisher: pid, name: r.publisher?.name ?? mac, relay: relay, device: did,
                                            deviceName: r.device?.name ?? phone.name, paired: Date(), pin: pin)
                    guard PublisherBook.shared.add(p, token: token, lead: false) else {
                        stop("配对信息没能存到这台手机上，请在 Mac 上重新出码再试", codeUsedUp: true)
                        return
                    }
                    step = .paired(p)
                    Machine.shared.reset()
                    Task { await Machine.shared.pairedNow(p.id) }
                    return
                case "denied":
                    stop("Mac 上拒绝了这次配对。要配对的话，在 Mac 上重新出码", codeUsedUp: true)
                    return
                case "expired":
                    stop("配对码过期了，请在 Mac 上重新出码", codeUsedUp: true)
                    return
                case "done":
                    stop("这个配对码已经用过了，请在 Mac 上重新出码", codeUsedUp: true)
                    return
                default:
                    if Date() > deadline {
                        stop("配对码过期了，请在 Mac 上重新出码", codeUsedUp: true)
                        return
                    }
                }
            } catch is CancellationError {
                return
            } catch RelayError.unreachable {
                // A moment without network: go on asking while the code is good, and say so after a few misses.
                misses += 1
                retrying = misses >= 3
                if Date() > deadline {
                    stop(Self.message(RelayError.unreachable, claiming: false, lan: lan))
                    return
                }
            } catch {
                stop(Self.message(error, claiming: false, lan: lan), codeUsedUp: true)
                return
            }
        }
    }

    /// Not reaching a 发布机 on this Wi-Fi network: most often the phone is on another network (or on cellular), or the
    /// 本地网络 permission was turned down (it stops the connection too, not only the search).
    static let lanUnreachable = "无法连接发布机。请确认手机与发布机连接同一 Wi-Fi 网络、发布机已开启，且 OneFlow 已获得「本地网络」权限。"

    static func message(_ error: Error, claiming: Bool, lan: Bool = false) -> String {
        switch error {
        case RelayError.http(404, _):
            return claiming ? "配对码不对，或者已经用过、过期了" : "这次配对已失效，请在 Mac 上重新出码"
        case RelayError.http(429, _):
            return "试得太多了，请过一分钟再试"
        case RelayError.untrusted:
            return "所连接设备的安全证书与预期不符，已停止配对。请确认当前网络安全，并扫描发布机屏幕上的二维码重试。"
        case RelayError.checkMismatch:
            return "安全校验未通过：核对码与发布机不一致，连接可能存在风险，已停止配对。请扫描发布机屏幕上的二维码配对。"
        case RelayError.codeMismatch:
            return "配对码与所选的发布机不符，未发送。请核对配对码；如确认无误，所选设备可能不是你的发布机，请扫描其屏幕上的二维码配对。"
        case RelayError.unreachable where lan:
            return lanUnreachable
        default:
            return error.localizedDescription
        }
    }
}

#if targetEnvironment(macCatalyst)
/// Mac only: tokens the Keychain would not take (no keychain access group without a provisioning profile), in
/// `publisher-tokens.json` beside publishers.json, readable by this user only (0600).
enum MacTokenFile {
    private static var url: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PubFlow", isDirectory: true).appendingPathComponent("publisher-tokens.json")
    }

    private static func load() -> [String: String] {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    private static func save(_ all: [String: String]) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(all).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }

    static func token(_ publisher: String) -> String? { load()[publisher] }

    static func set(_ token: String, for publisher: String) -> Bool {
        var all = load()
        all[publisher] = token
        return save(all)
    }

    static func remove(_ publisher: String) {
        var all = load()
        guard all.removeValue(forKey: publisher) != nil else { return }
        _ = save(all)
    }
}
#endif
