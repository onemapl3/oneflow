import Foundation

@MainActor final class JobSources: PublisherJobs {
    private let lan: PublisherHost
    private let relay: RelayInbox
    private let receipts = URL.applicationSupportDirectory.appending(path: "PublisherHost/claimed-ids", directoryHint: .isDirectory)
    private var claims: [String: (source: PublisherJobs, platforms: Set<String>)] = [:]

    init(lan: PublisherHost, relay: RelayInbox) {
        self.lan = lan
        self.relay = relay
    }

    var busy: Bool {
        get { lan.busy }
        set { lan.busy = newValue; relay.busy = newValue }
    }
    var attention: String? {
        get { lan.attention }
        set { lan.attention = newValue; relay.attention = newValue }
    }

    func claimNext() -> PublisherJob? {
        for source: PublisherJobs in [lan, relay] {
            while let job = source.claimNext() {
                lan.lastClaim = Date().timeIntervalSince1970
                // A job ID belongs to both transports. Reserve it durably before
                // touching Photos or opening another app, even across relaunches.
                do {
                    try FileManager.default.createDirectory(at: receipts, withIntermediateDirectories: true)
                    try Data().write(to: receipts.appending(path: job.id), options: .withoutOverwriting)
                } catch {
                    let duplicate = (error as NSError).domain == NSCocoaErrorDomain &&
                        (error as NSError).code == NSFileWriteFileExistsError
                    let reason = duplicate ? "同一条稿已经领过，这次没有再发" : "保存不了领稿记录，这条没有发"
                    for platform in job.manifest.platforms.keys {
                        _ = source.report(job.id, platform: platform, state: "failed", message: reason)
                    }
                    continue
                }
                claims[job.id] = (source, Set(job.manifest.platforms.keys))
                return job
            }
        }
        return nil
    }

    func report(_ jobID: String, platform: String, state: String, message: String?) -> Bool {
        guard let source = claims[jobID]?.source else { return false }
        let ok = source.report(jobID, platform: platform, state: state, message: message)
        if RelayReport.terminal(state) { claims[jobID]?.platforms.remove(platform) }
        if !ok || claims[jobID]?.platforms.isEmpty == true { claims[jobID] = nil }
        return ok
    }
}
