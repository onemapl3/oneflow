import Combine
import Foundation

@MainActor final class RelayInbox: ObservableObject, PublisherJobs {
    enum Connection: Equatable {
        case unconfigured, connecting, online, unreachable(String), disabled

        var text: String {
            switch self {
            case .unconfigured: return "未设置"
            case .connecting: return "连接中"
            case .online: return "在线"
            case let .unreachable(reason): return "连不上：" + reason
            case .disabled: return "已关闭"
            }
        }
    }

    @Published private(set) var connection = Connection.unconfigured
    private(set) var phones: RelayPhones?
    var onJob: (() -> Void)?
    var busy = false {
        didSet {
            guard busy != oldValue else { return }
            if busy { waiting = false }
            else {
                for item in work.values where item.phase == .settled { discard(item) }
            }
            requestBeat()
        }
    }
    var attention: String? {
        didSet {
            if attention != nil { waiting = false }
            if attention != oldValue { requestBeat() }
        }
    }

    private let instance = UUID().uuidString
    private static let can = PublisherCan.device
    private var api: RelayWorkerAPI?
    private var enabled = false
    private var restored = false
    // Set only when the runner asked for work and the LAN had none.
    private var waiting = false
    private var work = [String: RelayWork]()
    private var polling: Task<Void, Never>?
    private var heartbeatTimer: Task<Void, Never>?
    private var sendingBeat = false
    private var beatAgain = false
    private var draining = Set<String>()

    init() { loadIdentity() }

    private func loadIdentity() {
        do {
            if let identity = try RelayIdentity.load() {
                let worker = RelayWorkerAPI(identity: identity)
                api = worker
                phones = RelayPhones(api: worker)
                connection = .disabled
            }
        } catch { connection = .unreachable(Self.reason(error)) }
    }

    func start() {
        guard !enabled else { return }
        if api == nil { loadIdentity() }
        guard let api else { return }
        do {
            if !restored { try restore(api.identity); restored = true }
        } catch { connection = .unreachable(Self.reason(error)); return }
        enabled = true
        connection = .connecting
        requestBeat()
        heartbeatTimer = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(40)) } catch { return }
                requestBeat()
            }
        }
        for id in work.keys { drain(id) }
        // Leave an in-flight claim alive across a switch toggle: the relay may already have assigned it.
        if polling == nil {
            polling = Task {
                while enabled {
                    do { try await receive(api) } catch { note(error) }
                    if enabled { try? await Task.sleep(for: .seconds(4)) }
                }
                polling = nil
            }
        }
    }

    func stop() {
        enabled = false
        waiting = false
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        if api != nil { connection = .disabled }
    }

    private static func reason(_ error: Error) -> String {
        if let e = error as? HostFailure { return e.message }
        if let e = error as? URLError {
            switch e.code {
            case .notConnectedToInternet: return "\(Dev.model) 没有联网"
            case .timedOut: return "自建服务器响应超时"
            case .secureConnectionFailed, .serverCertificateUntrusted: return "无法验证自建服务器的安全连接"
            default: return "连不上自建服务器，请检查网络和服务器地址"
            }
        }
        return "未能读取或保存发布机数据，请检查文件和剩余空间"
    }

    private func note(_ error: Error) {
        if enabled { connection = .unreachable(Self.reason(error)) }
    }

    /// A heartbeat now (a switch began or moved on), not at the next tick.
    func beatSoon() { requestBeat() }

    private func requestBeat() {
        guard enabled, let api else { return }
        if sendingBeat { beatAgain = true; return }
        sendingBeat = true
        Task {
            defer { sendingBeat = false }
            repeat {
                beatAgain = false
                do {
                    var beatBody: HostJSON = [
                        "name": PublisherHost.shared.name, "instance": instance, "version": Dev.kind + "-1", "kind": Dev.kind,
                        "can": Self.can, "logins": PublisherHost.shared.logins,
                        "loginsChecked": PublisherHost.shared.loginsChecked as Any, "busy": busy, "attention": attention as Any
                    ]
                    // Who is logged in here, for phones that reach this iPad through the 自建服务器 (sent again only when changed:
                    // the server keeps it by its revision).
                    let accounts = PublisherHost.shared.accounts
                    if !accounts.isEmpty, let d = try? JSONSerialization.data(withJSONObject: accounts, options: [.sortedKeys]) {
                        beatBody["accounts"] = accounts
                        beatBody["accountsRevision"] = String(d.hashValue, radix: 16)
                    }
                    // How the last 切换 went, for phones that asked through the server.
                    if let s = PublisherHost.shared.switching { beatBody["switching"] = s }
                    let data = try await api.data("worker/heartbeat", post: beatBody)
                    // `age`: how long ago the phone asked, by the server's clock (a server of before does not say).
                    struct Ask: Decodable { let id: String; let platform: String; let name: String; let number: String?; let age: Double? }
                    struct Beat: Decodable { let checkLogins: Bool; let readSaved: Bool?; let switchAccount: Ask? }
                    let beat = try JSONDecoder().decode(Beat.self, from: data)
                    if enabled {
                        connection = .online
                        if beat.readSaved == true { PublisherHost.shared.onReadSaved?() }
                        else if beat.checkLogins { PublisherHost.shared.onCheckLogins?() }
                        if let a = beat.switchAccount {
                            _ = try? PublisherHost.shared.askSwitch(platform: a.platform, name: a.name, number: a.number, id: a.id,
                                                                    asked: Date().addingTimeInterval(-max(0, a.age ?? 0)))
                        }
                        PublisherHost.shared.retryRelayRevocations()
                    }
                } catch { note(error) }
            } while beatAgain && enabled
        }
    }

    private func restore(_ identity: RelayIdentity) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: RelayWork.root, withIntermediateDirectories: true)
        var restoredWork = [String: RelayWork]()
        for dir in try fm.contentsOfDirectory(at: RelayWork.root, includingPropertiesForKeys: nil) {
            let journal = dir.appending(path: "work.json")
            guard fm.fileExists(atPath: journal.path) else { continue }
            var item = try JSONDecoder().decode(RelayWork.self, from: Data(contentsOf: journal))
            let id = item.manifest.id
            guard RelayWork.validID(id), id == dir.lastPathComponent,
                  item.publisher == identity.publisher, item.relay == identity.relay else { continue }
            if item.phase == .settled { try fm.removeItem(at: dir); continue }
            if let refusal = item.manifest.refusal {
                item.finishRemaining("failed", refusal.message)
                try item.save()
            } else if item.phase == .running {
                item.finishRemaining("needs_user", "发布机上次运行中断，请核对平台上的结果")
                try item.save()
            }
            restoredWork[id] = item
        }
        work = restoredWork
    }

    private func receive(_ api: RelayWorkerAPI) async throws {
        guard !busy, attention == nil || waiting else { return }
        if let next = work.values.first(where: { $0.phase == .downloading }) {
            try await prepare(next, api)
            return
        }
        guard waiting, !work.values.contains(where: { $0.phase == .ready }) else { return }
        let data = try await api.data("worker/claim", post: ["can": Self.can])
        if enabled, connection != .online {
            connection = .online
            PublisherHost.shared.retryRelayRevocations()
        }
        guard !data.isEmpty else { return }
        let m = try JSONDecoder().decode(PublisherManifest.self, from: data)
        guard RelayWork.validID(m.id) else { throw HostFailure(400, "自建服务器返回的稿件编号无效") }
        let item = RelayWork(relay: api.identity.relay, publisher: api.identity.publisher, manifest: m)
        try FileManager.default.createDirectory(at: item.files, withIntermediateDirectories: true)
        guard !FileManager.default.fileExists(atPath: item.folder.appending(path: "work.json").path) else {
            throw HostFailure(409, "本机已有同编号的稿件，请核对发布机身份")
        }
        work[m.id] = item
        try item.save()
        if enabled { try await prepare(item, api) }
    }

    private func prepare(_ pending: RelayWork, _ api: RelayWorkerAPI) async throws {
        var item = pending
        do {
            try await api.download(job: item.manifest.id, names: try item.media(), into: item.files,
                                   wanted: { [weak self] in await self?.enabled ?? false })
            item.phase = .ready
        } catch is CancellationError {
            return  // switched off while taking the files: they stay half taken and are taken again when it is on
        } catch let failure as HostFailure where [400, 404, 410].contains(failure.status) {
            item.finishRemaining("failed", item.manifest.refusal?.message ?? "准备素材失败：\(failure.message)")
        } catch let error as CocoaError {
            item.finishRemaining("failed", "无法在 \(Dev.model) 上保存素材：\(error.localizedDescription)")
        }
        try item.save()
        work[item.manifest.id] = item
        drain(item.manifest.id)
        if enabled && item.phase == .ready { onJob?() }
    }

    func claimNext() -> PublisherJob? {
        guard enabled, !busy else { return nil }
        guard var item = work.values.first(where: { $0.phase == .ready }) else { waiting = true; return nil }
        item.phase = .running
        do { try item.save() } catch { note(error); return nil }
        work[item.manifest.id] = item
        waiting = false
        return item.job
    }

    func report(_ jobID: String, platform: String, state: String, message: String?) -> Bool {
        guard var item = work[jobID], item.phase == .running else { return false }
        item.reports.append(RelayReport(platform: platform, state: state, message: message))
        work[jobID] = item
        do { try item.save() } catch { note(error) }
        drain(jobID)
        return true
    }

    /// One writer per job. Re-read its journal after every await: the runner may have appended more progress.
    private func drain(_ id: String) {
        guard enabled, let api, work[id]?.reports.isEmpty == false, draining.insert(id).inserted else { return }
        Task {
            defer { draining.remove(id) }
            while enabled, let item = work[id], let head = item.reports.first {
                do {
                    try item.save()
                    _ = try await api.data("jobs/\(id)/status", post: head.json)
                    guard var current = work[id] else { return }
                    current.reports.removeFirst()
                    if RelayReport.terminal(head.state) { current.acknowledged.insert(head.platform) }
                    if current.acknowledged == Set(current.manifest.platforms.keys) { current.phase = .settled }
                    try current.save()
                    work[id] = current
                    if current.phase == .settled { discard(current); return }
                } catch let error as HostFailure where error.status == 409 {
                    // The runner might still be reading a file. Reject its next
                    // progress call now and release the files when it leaves the job.
                    var revoked = item
                    revoked.phase = .settled
                    revoked.reports = []
                    work[id] = revoked
                    if busy {
                        do { try revoked.save() } catch { note(error) }
                    } else { discard(revoked) }
                    return
                } catch {
                    note(error)
                    try? await Task.sleep(for: .seconds(3))
                }
            }
        }
    }

    private func discard(_ item: RelayWork) {
        work[item.manifest.id] = nil // subsequent synchronous reports return false
        do {
            var ended = item
            ended.phase = .settled
            try ended.save()
            try FileManager.default.removeItem(at: item.folder)
        } catch { note(error) }
    }
}
