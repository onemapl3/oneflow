import Foundation

final class HostCloudSink: CloudSink, @unchecked Sendable {
    static let shared = HostCloudSink()

    func publisherID() async -> String? { await MainActor.run { PublisherHost.shared.cloudPublisherID } }
    func beat() async -> CloudBeat? { await MainActor.run { PublisherHost.shared.cloudBeat() } }
    func accept(_ job: CloudJobIn) async -> CloudAccept { await MainActor.run { PublisherHost.shared.cloudAccept(job) } }
    func status(_ id: String) async -> RelayJob? { await MainActor.run { PublisherHost.shared.cloudStatus(id) } }
    func checkLogins() async { await MainActor.run { PublisherHost.shared.cloudCheckLogins() } }
    func switchAccount(_ ask: String) async { await MainActor.run { PublisherHost.shared.cloudSwitch(ask) } }
    func readSaved() async { await MainActor.run { PublisherHost.shared.onReadSaved?() } }
}

extension PublisherHost {
    var cloudPublisherID: String? { running ? registryID : nil }

    func cloudBeat() -> CloudBeat? {
        guard running else { return nil }
        var beat = CloudBeat(name: name, kind: Dev.kind, can: PublisherCan.device, online: true, busy: busy,
                             logins: logins, loginsChecked: loginsCheckedDate, attention: attention)
        // Who is logged in here and 小红书's 切换账号 list, and the last 切换, for phones that reach this iPad through iCloud.
        if let d = try? JSONSerialization.data(withJSONObject: accounts), let a = try? JSONDecoder().decode([String: RelayAccount].self, from: d) {
            beat.accounts = a
        }
        if let s = switching, let d = try? JSONSerialization.data(withJSONObject: s, options: [.sortedKeys]) {
            beat.switching = String(decoding: d, as: UTF8.self)
        }
        return beat
    }

    func cloudAccept(_ job: CloudJobIn) -> CloudAccept {
        guard running, let queue = cloudJobs else { return .refused("发布机未开启，没发出去，可以重发") }
        // This id is in the queue already (it came over the Wi-Fi network, or this came twice): nothing is added.
        if (try? queue.status(job.id)) != nil { return .duplicate }
        do {
            guard let body = (try JSONSerialization.jsonObject(with: job.manifest)) as? HostJSON else { return .refused("发布稿的内容不完整") }
            if let refusal = PublisherManifest.refusal(for: body["dry"]) { return .refused(refusal.message) }
            for f in job.files {
                let size = (try? FileManager.default.attributesOfItem(atPath: f.url.path)[.size] as? Int) ?? 0
                let movie = f.name.hasSuffix(".mov") || f.name == AlbumMusic.fileName
                guard f.name.hasSuffix(".jpg") || movie else { return .refused("这台发布机只收照片、实况短片和配乐") }
                guard size > (movie ? 12 : 0), size <= (movie ? 40 : 30) * 1024 * 1024 else { return .refused("\(f.name) 的大小不在发布机能收的范围内") }
                let head = try FileHandle(forReadingFrom: f.url).read(upToCount: 12) ?? Data()
                if f.name.hasSuffix(".jpg") {
                    guard head.starts(with: [0xff, 0xd8]) else { return .refused("\(f.name) 不是 JPEG") }
                } else if head.dropFirst(4).prefix(4) != Data("ftyp".utf8) { return .refused("\(f.name) 不是 QuickTime 视频") }
                try queue.install(f.url, id: job.id, name: f.name, device: "icloud")
            }
            let result = try queue.submit(id: job.id, body: body, device: "icloud")
            if result["again"] == nil { cloudQueued() }
            return result["again"] == nil ? .taken : .duplicate
        } catch let e as HostFailure {
            // Seen in the queue by now (installed before, submitted before): the same job, not a new refusal.
            if e.status == 409, (try? queue.status(job.id)) != nil { return .duplicate }
            return .refused(e.message)
        } catch {
            return .refused(error.localizedDescription)
        }
    }

    func cloudStatus(_ id: String) -> RelayJob? {
        guard running, let s = try? cloudJobs?.status(id) else { return nil }
        return RelayJob(id: id, state: s.state, platforms: s.platforms.mapValues { RelayPlatform(state: $0.state, message: $0.message, url: nil) })
    }

    func cloudCheckLogins() { requestLoginCheck() }

    /// 切换 asked through iCloud: taken when it is new (not the one already in hand); one older than `XHSSwitch.ttl` is said
    /// void (`askSwitch`).
    func cloudSwitch(_ text: String) {
        guard let ask = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? HostJSON,
              let id = ask["id"] as? String, RelayWork.validID(id), let platform = ask["platform"] as? String,
              let name = ask["name"] as? String, let asked = ask["asked"] as? TimeInterval,
              // Older than an hour: from before this iPad last looked (iCloud keeps them); not said again.
              Date().timeIntervalSince1970 - asked < 3600 else { return }
        _ = try? askSwitch(platform: platform, name: name, number: ask["number"] as? String, id: id,
                           asked: Date(timeIntervalSince1970: asked))
    }
}
