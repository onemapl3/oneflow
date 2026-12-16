import CloudKit
import Foundation
import UIKit


#if DEBUG
enum CloudProbe {
    static var on: Bool { UserDefaults.standard.bool(forKey: "pfCloudProbe") }
    private static let zone = CKRecordZone.ID(zoneName: "OneFlowProbe", ownerName: CKCurrentUserDefaultName)
    private static var started = Date()

    static var logURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("cloud-probe.log")
    }

    static func log(_ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let text = "\(stamp) \(line)\n"
        if let h = try? FileHandle(forWritingTo: logURL) {
            h.seekToEndOfFile()
            h.write(Data(text.utf8))
            try? h.close()
        } else {
            try? Data(text.utf8).write(to: logURL)
        }
        print("[cloud-probe] \(line)")
    }

    static var device: String {
        #if targetEnvironment(macCatalyst)
        return "mac:" + (ProcessInfo.processInfo.hostName)
        #else
        return UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        #endif
    }

    /// The run: account, a round trip, the push subscription, then the writes of the other devices for a while.
    @MainActor
    static func run() async {
        guard on else { return }
        started = Date()
        try? FileManager.default.removeItem(at: logURL)
        log("probe start on \(device), bundle \(Bundle.main.bundleIdentifier ?? "?")")
        let container = CKContainer(identifier: "iCloud.org.example.oneflow")
        let db = container.privateCloudDatabase
        do {
            let status = try await container.accountStatus()
            log("accountStatus = \(status.rawValue) (\(describe(status)))")
            log("ubiquityIdentityToken (iCloud 云盘 for this app) = \(FileManager.default.ubiquityIdentityToken == nil ? "nil" : "present")")
            guard status == .available else { return }
            log("push registration asked")
            UIApplication.shared.registerForRemoteNotifications()

            _ = try await db.modifyRecordZones(saving: [CKRecordZone(zoneID: zone)], deleting: [])
            log("zone saved")

            let t0 = Date()
            let rec = CKRecord(recordType: "ProbeNote", recordID: CKRecord.ID(recordName: "note-\(device)-\(Int(t0.timeIntervalSince1970))", zoneID: zone))
            rec["from"] = device as CKRecordValue
            rec["at"] = t0 as CKRecordValue
            let saved = try await db.modifyRecords(saving: [rec], deleting: [], savePolicy: .ifServerRecordUnchanged)
            log("record saved in \(ms(t0)) ms: \(saved.saveResults.count) result(s)")
            let t1 = Date()
            let back = try await db.record(for: rec.recordID)
            log("record read back in \(ms(t1)) ms: from=\(back["from"] as? String ?? "?")")

            // Conditional save: a second create of the same record must be refused (what keeps a job from being taken twice).
            let dup = CKRecord(recordType: "ProbeNote", recordID: rec.recordID)
            dup["from"] = "duplicate" as CKRecordValue
            do {
                let r = try await db.modifyRecords(saving: [dup], deleting: [], savePolicy: .ifServerRecordUnchanged)
                for (_, v) in r.saveResults {
                    if case .failure(let e) = v { log("second create refused as it should: \((e as? CKError)?.code.rawValue ?? -1) \(e.localizedDescription)") }
                    else { log("!! second create was accepted") }
                }
            } catch { log("second create refused (thrown): \(error.localizedDescription)") }

            // A 20 MB asset, to see the time of a big one.
            let big = FileManager.default.temporaryDirectory.appendingPathComponent("probe-20mb.bin")
            try Data(count: 20 * 1_048_576).write(to: big)
            let t2 = Date()
            let chunk = CKRecord(recordType: "ProbeChunk", recordID: CKRecord.ID(recordName: "chunk-\(device)-\(Int(t0.timeIntervalSince1970))", zoneID: zone))
            chunk["data"] = CKAsset(fileURL: big)
            _ = try await db.modifyRecords(saving: [chunk], deleting: [], savePolicy: .ifServerRecordUnchanged)
            log("20 MB asset saved in \(ms(t2)) ms")
            let t3 = Date()
            let fetched = try await db.record(for: chunk.recordID)
            let size = (fetched["data"] as? CKAsset)?.fileURL.flatMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.size] as? Int } ?? -1
            log("20 MB asset read back in \(ms(t3)) ms, \(size) bytes")
            _ = try await db.modifyRecords(saving: [], deleting: [chunk.recordID])
            try? FileManager.default.removeItem(at: big)

            // Silent push on any change in the zone.
            let sub = CKRecordZoneSubscription(zoneID: zone, subscriptionID: "probe-zone")
            let info = CKSubscription.NotificationInfo()
            info.shouldSendContentAvailable = true
            sub.notificationInfo = info
            _ = try await db.modifySubscriptions(saving: [sub], deleting: [])
            log("zone subscription saved (silent push)")

            // The other devices' notes, and then a note of our own for them to be woken by.
            await listNotes(db)
            let ping = CKRecord(recordType: "ProbeNote", recordID: CKRecord.ID(recordName: "ping-\(device)-\(Int(Date().timeIntervalSince1970))", zoneID: zone))
            ping["from"] = device as CKRecordValue
            ping["at"] = Date() as CKRecordValue
            _ = try await db.modifyRecords(saving: [ping], deleting: [], savePolicy: .ifServerRecordUnchanged)
            log("ping written at \(ISO8601DateFormatter().string(from: ping["at"] as! Date)); waiting for pushes")
        } catch {
            log("FAILED: \(error)")
            if let e = error as? CKError { log("CKError code \(e.code.rawValue): \(e.localizedDescription)") }
        }
    }

    static func listNotes(_ db: CKDatabase) async {
        do {
            let changes = try await db.recordZoneChanges(inZoneWith: zone, since: nil)
            let notes = changes.modificationResultsByID.compactMap { _, r -> String? in
                guard case .success(let m) = r, m.record.recordType == "ProbeNote" else { return nil }
                return "\(m.record.recordID.recordName)"
            }
            log("zone has \(notes.count) note(s): \(notes.sorted().joined(separator: ", "))")
        } catch { log("zone changes failed: \(error)") }
    }

    /// A push arrived (AppDelegate): what it was, and how long after the probe started.
    static func pushed(_ userInfo: [AnyHashable: Any]) async {
        let n = CKNotification(fromRemoteNotificationDictionary: userInfo)
        log("PUSH received (\(Int(Date().timeIntervalSince(started))) s after start): type \(n?.notificationType.rawValue ?? -1), subscription \(n?.subscriptionID ?? "?")")
        let db = CKContainer(identifier: "iCloud.org.example.oneflow").privateCloudDatabase
        await listNotes(db)
    }

    static func tokenOK(_ data: Data) { log("push token registered (\(data.count) bytes)") }
    static func tokenFailed(_ error: Error) { log("push token FAILED: \(error.localizedDescription)") }

    private static func ms(_ t: Date) -> Int { Int(Date().timeIntervalSince(t) * 1000) }

    private static func describe(_ s: CKAccountStatus) -> String {
        switch s {
        case .available: return "available"
        case .noAccount: return "noAccount"
        case .restricted: return "restricted"
        case .couldNotDetermine: return "couldNotDetermine"
        case .temporarilyUnavailable: return "temporarilyUnavailable"
        @unknown default: return "unknown"
        }
    }
}
#endif
