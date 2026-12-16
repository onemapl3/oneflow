import Foundation
import UIKit

/// A Mac writes iCloud attachments into its own publishing worker's inbox.
struct RelaySink: CloudSink {
    /// The relay as this Mac's OneFlow reaches it (never through iCloud).
    let relay: Relay
    /// The relay's id for the 发布机 (`PairedPublisher.publisher`).
    let id: String

    let device: String
    /// A simulator test playing a Mac (`-pfBridge`): no publishing program on this device to hand jobs to.
    var testing = false

    private struct Binding: Decodable {
        let relay: URL
        let namespace: String
        let devices: [String]
    }

    private var support: URL {
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Library/Application Support/PubFlow")
    }

    private var localJobs: URL? {
        let inbox = support.appendingPathComponent("cloud-inbox")
        guard let data = try? Data(contentsOf: inbox.appendingPathComponent("worker.json")),
              let binding = try? JSONDecoder().decode(Binding.self, from: data),
              binding.relay.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ==
                relay.cfg.url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
              binding.devices.contains(device),
              binding.namespace.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil else { return nil }
        return inbox.appendingPathComponent(binding.namespace).appendingPathComponent("jobs")
    }

    private func serverOnly() async -> Bool {
        #if targetEnvironment(macCatalyst)
        return await MainActor.run { MacWorker.shared.running }
        #else
        return false
        #endif
    }

    func publisherID() async -> String? {
        if await serverOnly() { return id }
        return localJobs == nil && !testing ? nil : id
    }

    func beat() async -> CloudBeat? {
        // Whether the server answers is what 设置 says of what this Mac listens on.
        let seen = try? await relay.worker()
        await MainActor.run { CloudSync.shared.setServer(seen != nil) }
        guard let w = seen else { return nil }
        var attention = w.attention
        #if targetEnvironment(macCatalyst)
        if w.online && w.busy != true {
            let control = await MacBrowserControl.check()
            if control == "reclaimed" { try? await relay.checkLogins() }
            switch control {
            case "ready": attention = w.attention?.hasPrefix("permission_prompt:") == true ? w.attention : nil
            case "reclaimed": attention = nil
            case "browser_in_use": attention = w.attention?.hasPrefix("permission_prompt:") == true ? w.attention : control
            default: attention = control ?? (w.attention == "permission_prompt" ? nil : w.attention)
            }
        } else if attention == "permission_prompt" {
            attention = nil // A legacy worker also sets this for an ordinary handoff.
        }
        #endif
        var accounts = w.accounts ?? [:]
        for (p, list) in w.platformAccounts ?? [:] {
            for a in list where !a.isMain { if let id = a.id { accounts["\(p)/\(id)"] = a } }
        }
        var avatars: [String: Data] = [:]
        for (key, a) in accounts where a.state == .in && a.avatar == true {
            if let d = await AvatarCache.shared.small(key, stamp: a.checked, from: relay) { avatars[key] = d }
        }
        var can = (w.can ?? []) + (w.capabilities ?? []).filter { ["nativeSchedule", "wxNativeSchedule", "account"].contains($0) }
        if await serverOnly() { can.append(PublisherCan.serverOnly) }
        return CloudBeat(name: w.name ?? "发布机", kind: "mac", can: can, online: w.online, busy: w.busy ?? false, doing: w.doing,
                         logins: w.logins ?? [:], loginsChecked: w.loginsChecked, attention: attention,
                         accounts: accounts, avatars: avatars, uses: w.uses, login: w.login)
    }

    func accept(_ job: CloudJobIn) async -> CloudAccept {
        guard job.id.range(of: #"^[a-z0-9-]{8,64}$"#, options: .regularExpression) != nil,
              let manifest = (try? JSONSerialization.jsonObject(with: job.manifest)) as? [String: Any],
              let platforms = manifest["platforms"] as? [String: Any], !platforms.isEmpty,
              job.files.allSatisfy({ $0.name.range(of: #"^([0-9]{2}\.(jpg|mov)|cover\.jpg|video\.mp4)$"#,
                                                    options: .regularExpression) != nil })
        else { return .refused("发布稿的内容不完整") }
        // One sent through iCloud anyway (a phone of before): failed at once, saying why, never left waiting.
        if await serverOnly() {
            return .refused("这台发布机只走自建服务器，不经 iCloud 同步。请在「不在同一 Wi-Fi 网络时」改选自建服务器后重发")
        }
        guard let jobs = localJobs else { return .refused("请在这台 Mac 上更新发布程序，并确认本机已配对") }
        let fm = FileManager.default
        let target = jobs.appendingPathComponent(job.id)
        let receipt = jobs.deletingLastPathComponent().appendingPathComponent("receipts/\(job.id).json")
        if fm.fileExists(atPath: target.path) || fm.fileExists(atPath: receipt.path) { return .duplicate }
        let previous = support.appendingPathComponent("jobs").appendingPathComponent(job.id)
        if fm.fileExists(atPath: previous.path) {
            do {
                let old = try await relay.job(job.id)
                if old.state != "uploading" { return .duplicate }
            } catch RelayError.http(404, _) {
                // The old relay may have expired the receipt even though the Mac still has its files.
                return .refused("这台 Mac 已处理过同一条稿，请先查看原记录")
            } catch { return .later }
        }
        let stage = jobs.deletingLastPathComponent().appendingPathComponent(".incoming-" + UUID().uuidString)
        defer { try? fm.removeItem(at: stage) }
        do {
            let files = stage.appendingPathComponent("files")
            try fm.createDirectory(at: files, withIntermediateDirectories: true)
            for file in job.files {
                let dest = files.appendingPathComponent(file.name)
                do { try fm.linkItem(at: file.url, to: dest) }
                catch { try fm.copyItem(at: file.url, to: dest) }
            }
            try job.manifest.write(to: stage.appendingPathComponent("incoming.json"))
            let pending: [String: Any] = ["id": job.id, "state": "uploading",
                                          "platforms": platforms.mapValues { _ in ["state": "queued"] }]
            try JSONSerialization.data(withJSONObject: pending).write(to: stage.appendingPathComponent("status.json"))
            try fm.moveItem(at: stage, to: target)
            return .taken
        } catch {
            return fm.fileExists(atPath: target.path) ? .duplicate : .later
        }
    }

    func status(_ id: String) async -> RelayJob? {
        guard id.range(of: #"^[a-z0-9-]{8,64}$"#, options: .regularExpression) != nil else { return nil }
        if let jobs = localJobs {
            let status = jobs.appendingPathComponent(id).appendingPathComponent("status.json")
            let receipt = jobs.deletingLastPathComponent().appendingPathComponent("receipts/\(id).json")
            for url in [status, receipt] {
                if let data = try? Data(contentsOf: url), let job = try? JSONDecoder().decode(RelayJob.self, from: data) {
                    return job
                }
            }
        }
        // Jobs accepted by a previous version still belong to the original relay.
        return try? await relay.job(id)
    }

    func checkLogins() async { try? await relay.checkLogins() }

    func use(_ platform: String, account: String, kinds: [String]) async -> String? {
        do { try await relay.use(platform, account: account, kinds: kinds); return nil }
        catch { return error.localizedDescription }
    }

    func startLogin(_ platform: String, account: String) async -> (id: String?, why: String?) {
        do { return (try await relay.startLogin(platform, method: "qr", account: account), nil) }
        catch { return (nil, error.localizedDescription) }
    }

    func login(_ id: String) async -> (login: RelayLogin, qr: Data?)? {
        do {
            let l = try await relay.login(id)
            return (l, l.state == "qr" && l.qr == true ? try? await relay.loginQR(id) : nil)
        } catch RelayError.http(404, let why) {
            return (RelayLogin(state: "failed", message: RelayError.reason(why) ?? "这次登录已结束，请重新开始"), nil)
        } catch { return nil }
    }

    func cancelLogin(_ id: String) async { try? await relay.cancelLogin(id) }
}

/// The avatars the relay holds, as small pictures for the iCloud beat (a 96-point JPEG, a few KB), fetched again only when
/// the account was checked again.
actor AvatarCache {
    static let shared = AvatarCache()
    private var kept: [String: (stamp: Date?, data: Data)] = [:]

    func small(_ key: String, stamp: Date?, from relay: Relay) async -> Data? {
        if let k = kept[key], k.stamp == stamp { return k.data }
        let parts = key.split(separator: "/", maxSplits: 1).map(String.init)
        guard let raw = try? await relay.avatar(parts[0], account: parts.count > 1 ? parts[1] : nil), let image = UIImage(data: raw) else { return kept[key]?.data }
        let side: CGFloat = 96
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let scaled = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            let ratio = max(side / image.size.width, side / image.size.height)
            let size = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
            image.draw(in: CGRect(x: (side - size.width) / 2, y: (side - size.height) / 2, width: size.width, height: size.height))
        }
        guard let jpeg = scaled.jpegData(compressionQuality: 0.8) else { return nil }
        kept[key] = (stamp, jpeg)
        return jpeg
    }
}
