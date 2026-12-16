import Foundation


enum MailValue: Equatable, Sendable {
    case string(String)
    case int(Int)
    case date(Date)
    /// A file (a chunk of a photo or video): a path on this device, on the way out; the copy iCloud gave, on the way in.
    case file(URL)
}

struct MailRecord: Sendable {
    var type: String
    var id: String
    var fields: [String: MailValue] = [:]
    /// When the mailbox last changed it, by the mailbox's own clock (CloudKit's server): never the writer's, which may be
    /// wrong. Nil on a record not saved yet.
    var modified: Date?

    init(type: String, id: String, fields: [String: MailValue] = [:], modified: Date? = nil) {
        self.type = type
        self.id = id
        self.fields = fields
        self.modified = modified
    }

    func string(_ key: String) -> String? { if case let .string(s)? = fields[key] { return s } else { return nil } }
    func int(_ key: String) -> Int? { if case let .int(i)? = fields[key] { return i } else { return nil } }
    func date(_ key: String) -> Date? { if case let .date(d)? = fields[key] { return d } else { return nil } }
    func file(_ key: String) -> URL? { if case let .file(u)? = fields[key] { return u } else { return nil } }
}

/// The three places a mailbox keeps things, so each side is woken only by what is meant for it: jobs go to the 发布机,
/// their progress to the phone, and the 发布机's "I am here" (written every minute or so, wakes no one) apart from both.
enum CloudZone: String, CaseIterable, Sendable {
    case jobs = "OneFlowJobs"
    case status = "OneFlowStatus"
    case beat = "OneFlowBeat"
}

enum CloudAccount: Equatable, Sendable {
    case available
    /// Not signed in to iCloud on this device.
    case noAccount
    /// iCloud is restricted here (a managed device, parental limits).
    case restricted
    /// Could not tell now (no network, iCloud busy).
    case unavailable
}

enum MailboxError: Error, Equatable, Sendable {
    /// `create` of a record that is already there.
    case exists
    /// iCloud storage is full.
    case full
    case account(CloudAccount)
    /// No network, or iCloud did not answer: the save may or may not have gone through.
    case network
    case other(String)
}

protocol CloudMailbox: Sendable {
    func account() async -> CloudAccount
    /// Saves a record that is not there yet; throws `.exists` when it is.
    func create(_ record: MailRecord) async throws
    /// Saves a record over whatever is there (for a record only one side ever writes).
    func put(_ record: MailRecord) async throws
    /// A record with its files (when it has any); nil when there is none.
    func fetch(_ id: String) async throws -> MailRecord?
    /// A record without its files: for the ones that are only read to be looked at.
    func peek(_ id: String) async throws -> MailRecord?
    /// Reads, changes and saves again, losing to any change made in between (then it reads again and tries on the newer
    /// one). `change` returns false to leave the record as it is. Nil when there is no such record.
    @discardableResult
    func update(_ id: String, _ change: @Sendable (inout MailRecord) -> Bool) async throws -> MailRecord?
    func delete(_ ids: [String]) async throws
    /// Records of a zone changed since `token` (nil: all), without their files, and the token to ask from next time.
    func changes(in zone: CloudZone, since token: Data?) async throws -> (records: [MailRecord], token: Data)
    /// Asks to be woken (a silent push) when something changes in these zones.
    func subscribe(_ zones: [CloudZone]) async throws
}

/// What goes where: the record names, which carry their zone.
enum CloudWire {
    static let jobType = "Job", chunkType = "Chunk", statusType = "Status", beatType = "Publisher", requestType = "Request"

    static func zone(of id: String) -> CloudZone {
        if id.hasPrefix("status-") { return .status }
        if id.hasPrefix("pub-") { return .beat }
        return .jobs
    }

    static func job(_ id: String) -> String { "job-" + id }
    static func status(_ id: String) -> String { "status-" + id }
    static func beat(_ publisher: String) -> String { "pub-" + publisher }
    static func request(_ publisher: String) -> String { "req-" + publisher }
    static func loginStatus(_ publisher: String) -> String { "status-login-" + publisher }
    static func chunk(job: String, name: String, index: Int) -> String { "chunk-\(job)-\(name)-\(index)" }

    /// A file goes in pieces of this size (a 90 MB video in a dozen): one failing piece is sent again, not the whole file.
    static let chunkSize = 8 * 1_048_576
    /// A 发布机 whose last beat is older than this is offline (it beats about every 90 seconds).
    static let onlineWithin: TimeInterval = 240
    static let beatEvery: TimeInterval = 90
    /// A job nobody took in this long, while the 发布机 is offline, is called not sent (the 30 minutes of the relay). Debug
    /// builds can shorten it to see what the person is told: `-pfCloudGiveUp <seconds>`.
    static var unclaimedGivesUp: TimeInterval {
        #if DEBUG
        let a = ProcessInfo.processInfo.arguments
        if let i = a.firstIndex(of: "-pfCloudGiveUp"), i + 1 < a.count, let s = Double(a[i + 1]), s > 0 { return s }
        #endif
        return 1800
    }

    /// How long, as said to the person: 30 分钟, or (a shortened debug limit) 30 秒.
    static func said(_ t: TimeInterval) -> String { t >= 60 ? "\(Int(t / 60)) 分钟" : "\(Int(t)) 秒" }
    /// What is left in iCloud after the job is over: a published one 10 minutes, one that did not go a day.
    static let keepDone: TimeInterval = 600
    static let keepFailed: TimeInterval = 86400

    static func digest(_ data: Data) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for b in data { hash = (hash ^ UInt64(b)) &* 0x100000001b3 }
        return String(hash, radix: 16)
    }
}
