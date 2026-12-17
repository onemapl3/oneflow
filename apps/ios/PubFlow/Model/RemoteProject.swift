import Foundation

/// Identifies the device that holds the original files of a cross-device project.
/// Local projects have `Project.origin == nil`, preserving 100% backward compatibility with `projects.json`.
struct RemoteOrigin: Codable, Hashable, Sendable {
    /// Space member id (`m_...`).
    var memberID: String
    var deviceName: String
    /// Device kind ("macbook", "macmini", "imac", "mac", "ipad", "iphone").
    var deviceKind: String
    /// Relay publisher id (`p_...`) if the origin device is also a publisher.
    var publisherID: String?
    /// Monotonic catalog revision synced from the origin device.
    var revision: Int
    /// Number of packed `.pfpack` thumbnail bundles currently available on the server.
    var thumbBundles: Int
    /// Removable volumes referenced by files in this project (e.g. ["EOS_DIGITAL"]).
    var volumes: [String]?
}

/// Optional metadata carried for cross-device items so accessing devices render EXIF frames,
/// file sizes, and filenames with zero extra network round-trips. Local items leave `PItem.remote == nil`.
struct RemoteItemMeta: Codable, Hashable, Sendable {
    var filename: String?
    var bytes: Int64?
    var volume: String?
    var thumbBundle: Int?
    var exif: PhotoInfo?
    /// Optional iCloud Photos cloud identifier for same-Apple-ID zero-transfer lookup (Step 5).
    var cloudID: String?
    /// A Live Photo on its device: shown with 实况 here, its moving part served as the item's video proxy.
    var live: Bool?
}

struct SpaceLANEndpoint: Codable, Hashable, Sendable {
    var host: String
    var port: Int
    var pin: String

    var baseURL: URL? { URL(string: "https://\(host):\(port)/api/") }
}

struct SpaceDevice: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var kind: String
    var publisherId: String?
    var sharesProjects: Bool
    var online: Bool
    var lastSeen: Date?
    var volumes: [String]?
    var lan: SpaceLANEndpoint?

    enum CodingKeys: String, CodingKey {
        case id, name, kind, publisherId, sharesProjects, online, lastSeen, volumes, lan
    }

    init(id: String, name: String, kind: String, publisherId: String? = nil, sharesProjects: Bool = true,
         online: Bool = false, lastSeen: Date? = nil, volumes: [String]? = nil, lan: SpaceLANEndpoint? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.publisherId = publisherId
        self.sharesProjects = sharesProjects
        self.online = online
        self.lastSeen = lastSeen
        self.volumes = volumes
        self.lan = lan
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "mac"
        publisherId = try? c.decodeIfPresent(String.self, forKey: .publisherId)
        sharesProjects = (try? c.decodeIfPresent(Bool.self, forKey: .sharesProjects)) ?? true
        online = (try? c.decodeIfPresent(Bool.self, forKey: .online)) ?? false
        lastSeen = RelayTime.decode(c, .lastSeen)
        volumes = try? c.decodeIfPresent([String].self, forKey: .volumes)
        lan = try? c.decodeIfPresent(SpaceLANEndpoint.self, forKey: .lan)
    }
}

struct SpacePublisherInfo: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var kind: String
    var online: Bool
    var lastSeen: Date?
    var platforms: [String]

    enum CodingKeys: String, CodingKey { case id, name, kind, online, lastSeen, platforms }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "发布机"
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "mac"
        online = (try? c.decodeIfPresent(Bool.self, forKey: .online)) ?? false
        lastSeen = RelayTime.decode(c, .lastSeen)
        platforms = (try? c.decodeIfPresent([String].self, forKey: .platforms)) ?? []
    }
}

struct SpaceProjectSummary: Decodable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var originMember: String
    var origin: SpaceDevice
    var revision: Int
    var itemCount: Int
    var videoCount: Int
    var collectionCount: Int
    var draftCount: Int
    var coverItem: String?
    var thumbBundles: Int
    var volumes: [String]?
    var updated: Double?
}

/// Live reachability status of a remote project's origin device.
enum OriginStatus: Equatable, Sendable {
    case local
    case online(name: String, way: Way, isMobile: Bool)
    case volumeUnmounted(name: String, volume: String)
    case offline(name: String, lastSeen: Date?, isMobile: Bool)
    case serverUnreachable(name: String)

    var canMutate: Bool {
        if case .local = self { return true }
        if case .online = self { return true }
        return false
    }

    var canFetchMedia: Bool { canMutate }

    var originLabel: String {
        switch self {
        case .local: return ""
        case let .online(name, _, _), let .volumeUnmounted(name, _),
             let .offline(name, _, _), let .serverUnreachable(name):
            return name
        }
    }

    /// Honest human-readable reason why edit/download/publish is blocked; nil when available.
    var blockReason: String? {
        switch self {
        case .local, .online:
            return nil
        case let .volumeUnmounted(name, vol):
            return "\(name)在线，但存储卡「\(vol)」未插"
        case let .offline(name, _, isMobile):
            return isMobile ? "要在\(name)上打开 OneFlow 才能操作" : "要等\(name)在线"
        case .serverUnreachable:
            return Way.after("连不上")
        }
    }

    /// Short status badge text for project tiles and headers.
    var badgeText: String {
        switch self {
        case .local:
            return ""
        case let .online(name, _, _):
            return "在 \(name) 上"
        case let .volumeUnmounted(name, vol):
            return "\(name) · 未插「\(vol)」"
        case let .offline(name, lastSeen, isMobile):
            if isMobile { return "\(name) 离线 · 需打开 OneFlow" }
            if let lastSeen { return "\(name) 离线 · \(Self.agoText(lastSeen))" }
            return "\(name) 离线"
        case let .serverUnreachable(name):
            return "在 \(name) 上 · " + Way.after("连不上")
        }
    }

    /// Full one-line subtitle for the project detail screen.
    var detailLine: String {
        switch self {
        case .local:
            return ""
        case let .online(name, way, _):
            let route = way == .lan ? "同一 Wi-Fi" : Way.after("经")
            return "在 \(name) 上 · 在线 · \(route)"
        case let .volumeUnmounted(name, vol):
            return "\(name) 在线，但存储卡「\(vol)」未插"
        case let .offline(name, lastSeen, isMobile):
            if isMobile { return "\(name) 离线 · 要在 \(name) 上打开 OneFlow 才能改、下、发" }
            let ago = lastSeen.map { "（最后在线 \(Self.agoText($0))）" } ?? ""
            return "\(name) 离线\(ago) · 上线后可改、下、发"
        case .serverUnreachable:
            return Way.after("连不上") + " · 仅可查看已缓存内容"
        }
    }

    private static func agoText(_ d: Date) -> String {
        let s = max(0, Int(Date().timeIntervalSince(d)))
        if s < 60 { return "刚刚" }
        if s < 3600 { return "\(s / 60) 分钟前" }
        if s < 86400 { return "\(s / 3600) 小时前" }
        return "\(s / 86400) 天前"
    }
}

/// Active media fetch or original download progress line shown cleanly in UI.
struct ActiveTransferInfo: Equatable, Identifiable, Sendable {
    let id: String
    let originName: String
    var way: Way
    let kind: Kind
    var doneCount: Int
    var totalCount: Int
    var bytesDone: Int64
    var bytesTotal: Int64
    var bytesPerSec: Double
    var detail: String?

    enum Kind: Equatable, Sendable {
        case preview, original, videoProxy
    }

    var routeLabel: String {
        way == .lan ? "同一 Wi-Fi" : "经自建服务器"
    }

    var summaryLine: String {
        let verb: String
        switch kind {
        case .preview: verb = "取大图"
        case .original: verb = totalCount > 1 ? "下原片 \(doneCount)/\(totalCount)" : "下原片"
        case .videoProxy: verb = "准备视频预览"
        }
        var parts = ["从 \(originName) \(verb)", routeLabel]
        if bytesTotal > 0 {
            let pct = Int(min(100, Double(bytesDone) / Double(bytesTotal) * 100))
            parts.append("\(pct)%")
        }
        if bytesPerSec > 1024 {
            let mb = bytesPerSec / 1_048_576
            if mb >= 1 {
                parts.append(String(format: "%.1f MB/s", mb))
            } else {
                parts.append("\(Int(bytesPerSec / 1024)) KB/s")
            }
        }
        if let detail, !detail.isEmpty { parts.append(detail) }
        return parts.joined(separator: " · ")
    }
}

/// Compact structured mutation sent from an accessing device to the origin device.
struct ProjectPatch: Codable, Equatable, Sendable {
    var op: String
    var ids: [String]?
    var flag: Bool?
    var stars: Int?
    var itemID: String?
    var geo: Geo?
    var adjust: Adjust?
    var name: String?
    var collection: PCollection?
    var collectionID: UUID?
    var draft: Draft?
    var draftID: UUID?
    /// Fallback full project snapshot (items metadata/edits + collections + drafts + name) when complex multi-field edits occur.
    var projectSnapshot: Project?
}

/// Catalog document persisted on the relay (`catalog.json.gz`).
struct SpaceProjectCatalog: Codable, Sendable {
    var id: String
    var name: String
    var created: Date
    var revision: Int
    var coverItem: String?
    var volumes: [String]?
    var items: [PItem]
    var collections: [PCollection]
    var suggestions: [Suggestion]
    var drafts: [Draft]

    func toProject(origin: RemoteOrigin) -> Project {
        var p = Project(id: UUID(uuidString: id) ?? UUID(), name: name, created: created,
                        items: items, collections: collections, suggestions: suggestions, drafts: drafts)
        p.origin = origin
        return p
    }
}

/// Recipe sent from phone to origin Mac when publishing a remote project's post.
struct RemotePublishRecipe: Codable, Sendable {
    var post: Post
    var collection: PCollection?
    var draftBGM: DraftBGM?
    var place: String?
    var signature: SignatureSettings
    var quality: PublishQuality
    var videoSendQuality: VideoSend
    var videoResolution: VideoResolution
    var targetPublisherID: String
    var targetPublisherName: String
    var targetAccount: String?
    var suggestXHS: Bool?
    /// Optional SHA-256 of custom signature image or BGM file staged at `/api/space/assets/<sha>`.
    var signatureImageSHA: String?
    var signatureImageName: String?
    var songSHA: String?
    var songName: String?
}

struct SpaceCommandStatus: Codable, Sendable {
    var id: String
    var state: String
    var stage: String?
    var progress: Double?
    var jobId: String?
    var targetPublisher: String?
    var localSelf: Bool?
    var platforms: [String: RelayPlatform]?
    var error: String?
    var cancelRequested: Bool?
}
