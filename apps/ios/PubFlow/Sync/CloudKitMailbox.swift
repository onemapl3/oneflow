import CloudKit
import Foundation

actor CloudKitMailbox: CloudMailbox {
    static let containerID = "iCloud.org.example.oneflow"
    private let container = CKContainer(identifier: CloudKitMailbox.containerID)
    private var db: CKDatabase { container.privateCloudDatabase }
    private var zonesReady = Set<CloudZone>()

    private func zoneID(_ zone: CloudZone) -> CKRecordZone.ID {
        CKRecordZone.ID(zoneName: zone.rawValue, ownerName: CKCurrentUserDefaultName)
    }

    private func recordID(_ id: String) -> CKRecord.ID { CKRecord.ID(recordName: id, zoneID: zoneID(CloudWire.zone(of: id))) }

    private func ready(_ zone: CloudZone) async throws {
        guard !zonesReady.contains(zone) else { return }
        _ = try await mapped { try await self.db.modifyRecordZones(saving: [CKRecordZone(zoneID: self.zoneID(zone))], deleting: []) }
        zonesReady.insert(zone)
    }

    // MARK: errors

    private func map(_ error: Error) -> MailboxError {
        if let e = error as? MailboxError { return e }
        guard let ck = error as? CKError else { return .other(error.localizedDescription) }
        switch ck.code {
        case .quotaExceeded: return .full
        case .notAuthenticated: return .account(.noAccount)
        case .managedAccountRestricted, .permissionFailure: return .account(.restricted)
        case .networkUnavailable, .networkFailure, .requestRateLimited, .zoneBusy, .serviceUnavailable, .serverResponseLost,
             .internalError, .badContainer, .accountTemporarilyUnavailable:
            return .network
        case .partialFailure:
            if let one = ck.partialErrorsByItemID?.values.first { return map(one) }
            return .other(ck.localizedDescription)
        default: return .other("\(ck.code.rawValue): \(ck.localizedDescription)")
        }
    }

    /// Runs `body`, turning what CloudKit throws into `MailboxError`.
    private func mapped<T>(_ body: () async throws -> T) async throws -> T {
        do { return try await body() } catch { throw map(error) }
    }

    // MARK: account

    func account() async -> CloudAccount {
        do {
            switch try await container.accountStatus() {
            case .available: return .available
            case .noAccount: return .noAccount
            case .restricted: return .restricted
            case .couldNotDetermine, .temporarilyUnavailable: return .unavailable
            @unknown default: return .unavailable
            }
        } catch { return .unavailable }
    }

    // MARK: records

    private func ckRecord(_ r: MailRecord) -> CKRecord {
        let rec = CKRecord(recordType: r.type, recordID: recordID(r.id))
        apply(r, to: rec)
        return rec
    }

    private func apply(_ r: MailRecord, to rec: CKRecord) {
        for (k, v) in r.fields {
            switch v {
            case .string(let s): rec[k] = s as CKRecordValue
            case .int(let i): rec[k] = Int64(i) as CKRecordValue
            case .date(let d): rec[k] = d as CKRecordValue
            case .file(let u): rec[k] = CKAsset(fileURL: u)
            }
        }
    }

    private func mail(_ rec: CKRecord) -> MailRecord {
        var out = MailRecord(type: rec.recordType, id: rec.recordID.recordName, modified: rec.modificationDate)
        for k in rec.allKeys() {
            switch rec[k] {
            case let s as String: out.fields[k] = .string(s)
            case let i as Int64: out.fields[k] = .int(Int(i))
            case let d as Date: out.fields[k] = .date(d)
            case let a as CKAsset: if let u = a.fileURL { out.fields[k] = .file(u) }
            default: break
            }
        }
        return out
    }

    // CloudKit serializes the per-record and final callbacks of each operation. An individual
    // error (e.g. a conflict) is more specific than the operation's partialFailure.
    private func run(_ operation: CKDatabaseOperation, id: CKRecord.ID,
                     configure: (@escaping (CKRecord.ID, Result<CKRecord, Error>) -> Void,
                                 @escaping (Result<Void, Error>) -> Void) -> Void) async throws -> CKRecord {
        operation.qualityOfService = .userInitiated
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var item: Result<CKRecord, Error>?
                configure({ _, result in item = result }, { result in
                    do {
                        if case .failure(let error) = item { throw error }
                        try result.get()
                        guard let item else { throw MailboxError.other("Missing CloudKit record result") }
                        continuation.resume(returning: try item.get())
                    } catch {
                        let detail = (error as? CKError)?.partialErrorsByItemID?[id]
                        continuation.resume(throwing: detail ?? error)
                    }
                })
                db.add(operation)
            }
        } onCancel: { operation.cancel() }
    }

    private func save(_ record: CKRecord, policy: CKModifyRecordsOperation.RecordSavePolicy) async throws -> CKRecord {
        let op = CKModifyRecordsOperation(recordsToSave: [record])
        op.savePolicy = policy
        return try await run(op, id: record.recordID) { item, done in
            op.perRecordSaveBlock = item
            op.modifyRecordsResultBlock = done
        }
    }

    private func read(_ id: String, keys: [CKRecord.FieldKey]?) async throws -> CKRecord? {
        let rid = recordID(id)
        let op = CKFetchRecordsOperation(recordIDs: [rid])
        op.desiredKeys = keys
        do {
            return try await run(op, id: rid) { item, done in
                op.perRecordResultBlock = item
                op.fetchRecordsResultBlock = done
            }
        } catch let error as CKError where error.code == .unknownItem { return nil }
    }

    func create(_ record: MailRecord) async throws {
        try await ready(CloudWire.zone(of: record.id))
        do { _ = try await save(ckRecord(record), policy: .ifServerRecordUnchanged) }
        catch let error as CKError where error.code == .serverRecordChanged { throw MailboxError.exists }
        catch { throw map(error) }
    }

    func put(_ record: MailRecord) async throws {
        try await ready(CloudWire.zone(of: record.id))
        _ = try await mapped { try await self.save(self.ckRecord(record), policy: .allKeys) }
    }

    func fetch(_ id: String) async throws -> MailRecord? { try await get(id, keys: nil) }
    func peek(_ id: String) async throws -> MailRecord? { try await get(id, keys: Self.plainKeys) }

    private func get(_ id: String, keys: [CKRecord.FieldKey]?) async throws -> MailRecord? {
        try await ready(CloudWire.zone(of: id))
        do { return try await read(id, keys: keys).map(mail) }
        catch { throw map(error) }
    }

    /// Every field but the file ("data"): what `peek` and `changes` ask for.
    private static let plainKeys: [CKRecord.FieldKey] = [
        "publisher", "state", "manifest", "files", "by", "submitted", "claimedBy", "claimedAt", "cancel", "json", "updated", "name",
        "kind", "can", "logins", "lastSeen", "busy", "doing", "loginsChecked", "attention", "instance", "version", "job", "index", "count",
        "size", "checkLogins", "digest", "online", "accounts", "avatars", "uses", "login", "at", "switchAccount", "switching", "readSaved",
    ]

    @discardableResult
    func update(_ id: String, _ change: @Sendable (inout MailRecord) -> Bool) async throws -> MailRecord? {
        try await ready(CloudWire.zone(of: id))
        for _ in 0..<6 {
            do {
                guard let server = try await read(id, keys: Self.plainKeys) else { return nil }
                var m = mail(server)
                guard change(&m) else { return m }
                apply(m, to: server)
                return mail(try await save(server, policy: .ifServerRecordUnchanged))
            } catch {
                if (error as? CKError)?.code == .serverRecordChanged { continue }
                throw map(error)
            }
        }
        throw MailboxError.other("the record kept changing")
    }

    func delete(_ ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        for batch in stride(from: 0, to: ids.count, by: 100).map({ Array(ids[$0..<min($0 + 100, ids.count)]) }) {
            let result = try await mapped { try await self.db.modifyRecords(saving: [], deleting: batch.map(self.recordID)) }
            for (_, r) in result.deleteResults {
                if case .failure(let e) = r, (e as? CKError)?.code != .unknownItem { throw map(e) }
            }
        }
    }

    func changes(in zone: CloudZone, since token: Data?) async throws -> (records: [MailRecord], token: Data) {
        try await ready(zone)
        var since = token.flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0) }
        var records: [MailRecord] = []
        do {
            while true {
                let r = try await db.recordZoneChanges(inZoneWith: zoneID(zone), since: since, desiredKeys: Self.plainKeys)
                for (_, m) in r.modificationResultsByID {
                    if case .success(let m) = m { records.append(mail(m.record)) }
                }
                since = r.changeToken
                if !r.moreComing { break }
            }
        } catch let e as CKError where e.code == .changeTokenExpired && token != nil {
            // The token is not this iCloud's (expired, or kept by a build on the other environment: a development build's
            // ledger read by a TestFlight one): the zone is read again from the start, not asked with it for ever.
            return try await changes(in: zone, since: nil)
        } catch { throw map(error) }
        let data = since.flatMap { try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) } ?? Data()
        return (records, data)
    }

    func subscribe(_ zones: [CloudZone]) async throws {
        var subs: [CKSubscription] = []
        for z in zones {
            try await ready(z)
            let s = CKRecordZoneSubscription(zoneID: zoneID(z), subscriptionID: "oneflow-" + z.rawValue)
            let info = CKSubscription.NotificationInfo()
            info.shouldSendContentAvailable = true
            s.notificationInfo = info
            subs.append(s)
        }
        _ = try await mapped { try await self.db.modifySubscriptions(saving: subs, deleting: []) }
    }
}

#if targetEnvironment(macCatalyst)
/// A Mac package signed without iCloud (a Mac not yet registered with the developer account has no profile, and iCloud
/// needs one): CloudKit would stop the app the moment it is touched, so iCloud reads as restricted here instead and the
/// rest of the app (the server, the same Wi-Fi network) works as usual.
struct NoCloudMailbox: CloudMailbox {
    /// A Mac app can carry iCloud only with a provisioning profile, embedded beside its Info.plist.
    static var signedForICloud: Bool {
        FileManager.default.fileExists(atPath: Bundle.main.bundleURL.appendingPathComponent("Contents/embedded.provisionprofile").path)
    }

    func account() async -> CloudAccount { .restricted }
    func create(_ record: MailRecord) async throws { throw MailboxError.account(.restricted) }
    func put(_ record: MailRecord) async throws { throw MailboxError.account(.restricted) }
    func fetch(_ id: String) async throws -> MailRecord? { throw MailboxError.account(.restricted) }
    func peek(_ id: String) async throws -> MailRecord? { throw MailboxError.account(.restricted) }
    func update(_ id: String, _ change: @Sendable (inout MailRecord) -> Bool) async throws -> MailRecord? {
        throw MailboxError.account(.restricted)
    }
    func delete(_ ids: [String]) async throws { throw MailboxError.account(.restricted) }
    func changes(in zone: CloudZone, since token: Data?) async throws -> (records: [MailRecord], token: Data) {
        throw MailboxError.account(.restricted)
    }
    func subscribe(_ zones: [CloudZone]) async throws { throw MailboxError.account(.restricted) }
}
#endif
