import Foundation


/// One answer of Poki's `look` or `do` (PokiCore's ToolAnswer, without importing PokiCore here).
struct DeviceAnswer: Sendable {
    var text: String
    var jpeg: Data?
    var isError: Bool
}

/// This device driving itself with Poki: PokiCore's look/do over Poki's native services. PokiDriver is the real one; a
/// fake one stands in on the simulator (DEBUG).
protocol DeviceDriver: AnyObject, Sendable {
    /// PokiCore `look`. `full` lists every element as the tree has it.
    func look(full: Bool) async -> DeviceAnswer
    /// PokiCore `do`. `actions` is the JSON text of the actions array, e.g. `[{"tap":3},{"wait_until":{"settled":true}}]`.
    func act(_ actions: String) async -> DeviceAnswer
    /// Opens a link from this app (only while OneFlow is in front). Returns once asked: an "Open in …?" prompt is
    /// answered by a later `act`, never awaited here.
    @MainActor func open(_ url: URL) -> Bool
    /// A full screenshot (PNG) for the record, or nil when the service gives none in time.
    func screenshot() async -> Data?
    func screenshotPreview() async throws -> Data
    /// How the last `screenshotPreview` went (each try and its time), for the run's record.
    var shotNote: String { get }
    /// Rebuilds Poki's connection to this device's services (what PokiCore's host restartRunner asks for).
    func restart() async
    func recoverInput() async throws
    /// Puts `text` on this device's clipboard through its own services, whatever app is in front (UIPasteboard from
    /// OneFlow does not take while another app is in front, and Poki's paste puts back what was there before). True once set.
    func setClipboard(_ text: String) async -> Bool
    /// Brings `bundle` up with `url` for it to open (CoreDevice's launch with a payload URL), whatever app is in front:
    /// OneFlow need not come forward first, as `open` needs. `fresh` restarts the app. True once the launch went through.
    func openIn(_ bundle: String, _ url: URL, fresh: Bool) async -> Bool
}

extension DeviceDriver {
    func screenshotPreview() async throws -> Data {
        guard let image = await screenshot() else { throw PublishFailure(reason: "无法读取选图页截图") }
        return image
    }
    var shotNote: String { "" }
    func recoverInput() async throws { await restart() }
    func setClipboard(_ text: String) async -> Bool { false }
    func openIn(_ bundle: String, _ url: URL, fresh: Bool) async -> Bool { false }
}

/// Where the 发布机 takes its jobs and reports them: the in-app relay (Host/PublisherHost adapts to this).
@MainActor protocol PublisherJobs: AnyObject {
    /// The oldest job due, now claimed (relay.py `claim`), or nil.
    func claimNext() -> PublisherJob?
    /// relay.py `POST jobs/<id>/status`: state is running, queued, done, failed or needs_user. False: the job was taken
    /// back or settled meanwhile, and nothing more may be done for it (never publish after a false).
    func report(_ jobID: String, platform: String, state: String, message: String?) -> Bool
    /// Shown to phones in `GET worker`.
    var busy: Bool { get set }
    var attention: String? { get set }
}

struct PublisherJob: Sendable {
    let id: String
    let manifest: PublisherManifest
    /// The job's `files/` folder: NN.jpg, and NN.mov for the Live ones.
    let files: URL
}

/// `manifest.json` as the relay writes it (ops/relay/relay.py `submit`). Only 朋友圈 (`mo`, images) and 小红书实况
/// (`xhs`, live) reach an iPad.
struct PublisherManifest: Codable, Sendable {
    struct Platform: Codable, Sendable {
        var mode: String?
        var count: Int?
        /// 小红书实况: the NN.mov files paired with NN.jpg among the first `count` images.
        var live: [String]?
        var visibility: String?
        /// false when the post has 带平台推荐话题 unticked (`Post.suggestTopics`): only its own topics.
        var suggest: Bool?
        var album: Album?
    }

    struct Album: Codable, Sendable, Equatable {
        var music: String
        /// The song's name as OneFlow shows it.
        var title: String?
        /// How long it plays.
        var seconds: Double?
    }

    var id: String
    var title: String
    var body: String
    var tags: [String]
    var place: String
    var images: [String]
    var platforms: [String: Platform]
    var schedule: String?
    #if PUBFLOW_TESTING
    let dry: Bool
    static var requestedDryRun: Bool {
        #if DEBUG
        if DemoSeed.enabled && UserDefaults.standard.bool(forKey: "pfDry") { return true }
        #endif
        return ProcessInfo.processInfo.environment["PUBFLOW_DRY_RUN"] == "1"
    }
    #else
    private let dry: Bool
    #endif

    static func refusal(for flag: Any?) -> HostFailure? {
        #if PUBFLOW_TESTING
        return nil
        #else
        guard let flag, flag as? Bool != false else { return nil }
        return HostFailure(400, "这是测试单，正式版不接")
        #endif
    }

    var refusal: HostFailure? { Self.refusal(for: dry) }

    enum CodingKeys: String, CodingKey { case id, title, body, tags, place, images, platforms, schedule, dry }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        place = try c.decodeIfPresent(String.self, forKey: .place) ?? ""
        images = try c.decodeIfPresent([String].self, forKey: .images) ?? []
        platforms = try c.decodeIfPresent([String: Platform].self, forKey: .platforms) ?? [:]
        schedule = try c.decodeIfPresent(String.self, forKey: .schedule)
        dry = c.contains(.dry) && (try? c.decode(Bool.self, forKey: .dry)) != false
    }
}

/// What a 发布机 says it can publish, in `GET worker` (`can`): an iPad says these two. A Mac says nothing (field absent) or,
/// with WeChat logged in, 朋友圈 alone; without that the phone keeps 朋友圈 on the phone.
enum PublisherCan {
    static let moments = "mo:images"
    static let xhsLive = "xhs:live"
    static let xhsAlbum = "xhs:album"
    /// What an iPad or iPhone 发布机 of this build says.
    static let device = [moments, xhsLive, xhsAlbum]
    static let serverOnly = "serverOnly"
    /// An iPad or iPhone 发布机 (it says 小红书实况 too); a Mac with WeChat says 朋友圈 alone, and is still a Mac.
    static func isDevice(_ can: [String]) -> Bool { can.contains(xhsLive) }
    static let devicePlatforms: Set<String> = ["mo", "xhs"]
}
