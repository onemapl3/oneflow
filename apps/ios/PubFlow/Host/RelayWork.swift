import Foundation

struct RelayReport: Codable {
    let platform: String
    let state: String
    let message: String?

    static func terminal(_ state: String) -> Bool { ["done", "failed", "needs_user"].contains(state) }
    var json: HostJSON { ["platform": platform, "state": state, "message": message as Any] }
}

/// Small atomic journal beside files/. A running platform is never replayed after a crash.
struct RelayWork: Codable {
    enum Phase: String, Codable { case downloading, ready, running, settled }
    let relay: URL
    let publisher: String
    let manifest: PublisherManifest
    var phase = Phase.downloading
    var reports = [RelayReport]()
    var acknowledged = Set<String>()

    static let root = URL.applicationSupportDirectory.appending(path: "PublisherHost/relay-jobs", directoryHint: .isDirectory)
    var folder: URL { Self.root.appending(path: manifest.id, directoryHint: .isDirectory) }
    var files: URL { folder.appending(path: "files", directoryHint: .isDirectory) }
    var job: PublisherJob { PublisherJob(id: manifest.id, manifest: manifest, files: files) }
    static func validID(_ id: String) -> Bool {
        HostJobs.validID(id)
    }

    func save() throws {
        try JSONEncoder().encode(self).write(to: folder.appending(path: "work.json"), options: .atomic)
    }

    mutating func finishRemaining(_ state: String, _ message: String) {
        phase = .running
        let queued = reports.filter { RelayReport.terminal($0.state) }.map(\.platform)
        for p in Set(manifest.platforms.keys).subtracting(acknowledged).subtracting(queued).sorted() {
            reports.append(RelayReport(platform: p, state: state, message: message))
        }
    }

    func media() throws -> [String] {
        if let refusal = manifest.refusal { throw refusal }
        let platforms = manifest.platforms
        guard !platforms.isEmpty, platforms.allSatisfy({ key, spec in
            (key == "mo" || key == "xhs") && (spec.mode == "live" || spec.mode == "images")
        }) else { throw HostFailure(400, "\(Dev.model) 发布机只发朋友圈和小红书图文，这条没有发") }
        let names = Set(manifest.images + (platforms["xhs"]?.live ?? []) + (platforms["mo"]?.live ?? [])
                        + [platforms["xhs"]?.album?.music].compactMap { $0 })
        guard !names.isEmpty, names.allSatisfy({
            $0.range(of: #"\A[0-9]{2}\.(jpg|mov)\z"#, options: .regularExpression) != nil || $0 == AlbumMusic.fileName
        }) else { throw HostFailure(400, "这条稿的素材文件名有误") }
        return names.sorted()
    }
}
