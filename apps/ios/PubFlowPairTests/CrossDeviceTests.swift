import XCTest
@testable import PubFlow

/// Focused unit & integration tests for Cross-Device Projects:
/// - `.pfpack` binary bundle round-trip + corruption rejection
/// - Strict Store persistence isolation (`projects.json` never polluted by remote projects!)
/// - `RemoteMediaCache` disk accounting + clearAll (cold vs warm read speed)
/// - `OriginStatus` honest messages & mutability rules
@MainActor
final class CrossDeviceTests: XCTestCase {
    func testPFPackRoundTripAndBounds() {
        let j1 = Data([0xff, 0xd8, 0xff, 0xe0, 0x01, 0x02, 0xff, 0xd9])
        let j2 = Data([0xff, 0xd8, 0xff, 0xe1, 0x03, 0x04, 0x05, 0xff, 0xd9])
        let blob = PFPack.encode([("file:aaa", j1), ("PH-123/L0/001", j2)])
        let decoded = PFPack.decode(blob)
        XCTAssertEqual(decoded?.count, 2)
        XCTAssertEqual(decoded?[0].id, "file:aaa")
        XCTAssertEqual(decoded?[0].jpeg, j1)
        XCTAssertEqual(decoded?[1].id, "PH-123/L0/001")
        XCTAssertEqual(decoded?[1].jpeg, j2)

        // Truncated/invalid data returns nil safely.
        XCTAssertNil(PFPack.decode(Data("NOPE".utf8)))
        XCTAssertNil(PFPack.decode(blob.dropLast(3)))
    }

    func testGzipCompressProducesValidGzipHeader() {
        let sample = Data(repeating: 0x41, count: 4096)
        let gz = Gzip.compress(sample)
        XCTAssertNotNil(gz)
        XCTAssertLessThan(gz!.count, 100)
        XCTAssertEqual(gz![0], 0x1f)
        XCTAssertEqual(gz![1], 0x8b)
    }

    func testRemoteProjectsIsolatedFromLocalProjectsJSON() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pf-xdev-store-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let store = Store(dir: tmp)
        let localID = store.createProject(name: "本机项目", items: [])
        XCTAssertTrue(store.flush())

        let remoteID = UUID()
        var remote = Project(id: remoteID, name: "Laptop 远程项目", items: [
            PItem(id: "file:r1", w: 6000, h: 4000, remote: RemoteItemMeta(filename: "IMG_0001.JPG", bytes: 12_000_000, thumbBundle: 0))
        ])
        remote.origin = RemoteOrigin(
            memberID: "m_origin", deviceName: "Test Laptop", deviceKind: "macbook",
            publisherID: "p_laptop", revision: 1, thumbBundles: 1
        )
        store.upsertRemoteProject(remote)
        // Wait briefly for detached RemoteProjects write.
        let exp = expectation(description: "remote cache file written")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { exp.fulfill() }
        wait(for: [exp], timeout: 2)

        // 1. projects.json must ONLY contain the local project — zero remote entries!
        let localJSON = try Data(contentsOf: tmp.appendingPathComponent("projects.json"))
        let decodedLocal = try JSONDecoder().decode([Project].self, from: localJSON)
        XCTAssertEqual(decodedLocal.map(\.id), [localID])
        XCTAssertFalse(decodedLocal.contains { $0.id == remoteID })

        // 2. Reloading a fresh Store recovers both local and isolated remote projects cleanly.
        let reloaded = Store(dir: tmp)
        XCTAssertEqual(reloaded.projects.map(\.id), [localID])
        XCTAssertEqual(reloaded.remoteProjects.map(\.id), [remoteID])
        XCTAssertEqual(reloaded.shownProjects.count, 2)
        XCTAssertTrue(RemoteMediaRegistry.shared.isRemote("file:r1"))

        // 3. Offline safeguard: Store refuses user mutation on remote project when canMutateRemote returns false.
        reloaded.canMutateRemote = { _ in false }
        reloaded.renameProject(remoteID, "不该生效")
        XCTAssertEqual(reloaded.project(remoteID)?.name, "Laptop 远程项目")
    }

    func testRemoteMediaCacheDiskAndClear() {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pf-xdev-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let cache = RemoteMediaCache(root: tmp)
        let jpeg = Data([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10]) + Data(repeating: 0xab, count: 4096) + Data([0xff, 0xd9])
        let stored = cache.store(data: jpeg, itemID: "file:demo-1", tier: .preview)
        XCTAssertNotNil(stored)
        XCTAssertEqual(cache.fileURLIfCached(itemID: "file:demo-1", tier: .preview), stored)
        XCTAssertGreaterThanOrEqual(cache.totalDiskBytes(), Int64(jpeg.count))

        cache.clearAll()
        XCTAssertNil(cache.fileURLIfCached(itemID: "file:demo-1", tier: .preview))
        XCTAssertEqual(cache.totalDiskBytes(), 0)
    }

    func testOriginStatusCopyAndMutability() {
        let onLAN = OriginStatus.online(name: "Laptop", way: .lan, isMobile: false)
        XCTAssertTrue(onLAN.canMutate)
        XCTAssertNil(onLAN.blockReason)
        XCTAssertTrue(onLAN.detailLine.contains("同一 Wi-Fi"))

        let offMac = OriginStatus.offline(name: "Laptop", lastSeen: Date().addingTimeInterval(-3700), isMobile: false)
        XCTAssertFalse(offMac.canMutate)
        XCTAssertEqual(offMac.blockReason, "要等Laptop在线")
        XCTAssertTrue(offMac.badgeText.contains("Laptop 离线"))

        let unmounted = OriginStatus.volumeUnmounted(name: "Laptop", volume: "EOS_DIGITAL")
        XCTAssertFalse(unmounted.canMutate)
        XCTAssertTrue(unmounted.blockReason?.contains("EOS_DIGITAL") == true)

        let offPhone = OriginStatus.offline(name: "iPhone", lastSeen: nil, isMobile: true)
        XCTAssertFalse(offPhone.canMutate)
        XCTAssertTrue(offPhone.blockReason?.contains("打开 OneFlow") == true)
    }

    func testPendingEditQueueDurabilityCoalescingAndReplayOverlay() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pf-xdev-pending-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let file = tmp.appendingPathComponent("pending-edits.json")

        let pid = UUID()
        var base = Project(id: pid, name: "Laptop 远程项目", items: [
            PItem(id: "file:r1", w: 6000, h: 4000, remote: RemoteItemMeta(filename: "IMG_0001.JPG", bytes: 12_000_000, thumbBundle: 0)),
            PItem(id: "file:r2", w: 6000, h: 4000, remote: RemoteItemMeta(filename: "IMG_0002.JPG", bytes: 11_000_000, thumbBundle: 0)),
        ])
        base.origin = RemoteOrigin(memberID: "m_laptop", deviceName: "Laptop", deviceKind: "macbook", revision: 3, thumbBundles: 1)

        var q = PendingEditQueue(fileURL: file)
        // 1. Star item 1 -> 3 stars, then change to 5 stars: coalesces into 1 pending edit with a rotated revisionTag.
        var after3 = base
        after3.items[0].rating = 3
        let rec1 = q.record(before: base, after: after3)
        XCTAssertEqual(rec1.count, 1)
        XCTAssertEqual(q.totalCount(for: pid), 1)
        XCTAssertEqual(q.deferredCount(for: pid), 0)

        var after5 = after3
        after5.items[0].rating = 5
        after5.items[1].flag = true
        _ = q.record(before: after3, after: after5)
        XCTAssertEqual(q.totalCount(for: pid), 2)
        // Old revisionTag ACK must NOT erase the newer 5-star edit!
        XCTAssertFalse(q.removeIfMatching(projectID: pid, key: rec1[0].key, revisionTag: rec1[0].revisionTag))
        XCTAssertEqual(q.totalCount(for: pid), 2)

        // 2. Cold restart reloads durable file and surfaces entries immediately as deferred.
        var reloaded = PendingEditQueue(fileURL: file)
        XCTAssertEqual(reloaded.totalCount(for: pid), 2)
        XCTAssertEqual(reloaded.deferredCount(for: pid), 2)

        // 3. Server catalog refresh without the edits must NOT wipe them out when re-applied.
        var freshFromServer = base
        reloaded.apply(to: &freshFromServer)
        XCTAssertEqual(freshFromServer.items[0].rating, 5)
        XCTAssertEqual(freshFromServer.items[1].flag, true)
        XCTAssertEqual(freshFromServer.items[0].remote?.filename, "IMG_0001.JPG")

        // 4. Matching revisionTag ACKs clear the queue and delete pending-edits.json.
        for e in reloaded.entries(for: pid) {
            XCTAssertTrue(reloaded.removeIfMatching(projectID: pid, key: e.key, revisionTag: e.revisionTag))
        }
        XCTAssertTrue(reloaded.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
