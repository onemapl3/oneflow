import AVFoundation
import XCTest
@testable import PubFlow

final class MusicVideoTests: XCTestCase {
    private let ids = (1...6).map { "p\($0)" }

    private func ends(_ t: VideoTimeline) -> [Double] { t.clips.map { ($0.t1 * 1000).rounded() / 1000 } }

    /// 120 BPM from 0.1 s, `seconds` long, quiet except a loud stretch from 30 to 40 s.
    private func beat(seconds: Double = 120) -> BeatInfo {
        let peaks = (0..<480).map { i -> Double in
            let t = Double(i) / 480 * seconds
            return t >= 30 && t < 40 ? 1 : 0.3
        }
        return BeatInfo(duration: seconds, bpm: 120, beats: stride(from: 0.1, to: seconds, by: 0.5).map { $0 }, peaks: peaks)
    }

    func testSecondsEachPhotoAndLeftOut() {
        var e = VideoEdit(song: nil)
        XCTAssertEqual(ends(VideoTimeline.make(ids: ids, edit: e, beat: nil)), [1.5, 3, 4.5, 6, 7.5, 9])
        e.perPhoto = 2
        e.photoSeconds = ["p2": 0.5]
        e.skip = ["p4"]
        let t = VideoTimeline.make(ids: ids, edit: e, beat: nil)
        XCTAssertEqual(t.clips.map(\.id), ["p1", "p2", "p3", "p5", "p6"])
        XCTAssertEqual(ends(t), [2, 4, 6, 8, 10])
        XCTAssertFalse(t.onBeat)
    }

    func testAtMostSixtySeconds() {
        let many = (1...50).map { "p\($0)" }
        let t = VideoTimeline.make(ids: many, edit: VideoEdit(song: nil), beat: nil)
        XCTAssertEqual(t.clips.count, 40)
        XCTAssertEqual(t.dropped, 10)
        XCTAssertLessThanOrEqual(t.total, 60.001)
    }

    func testMovingTheSongNeverChangesPhotoLengths() {
        var e = VideoEdit(song: "x.m4a")
        for start in [10.0, 10.3, 31.7] {
            e.songStart = start
            let t = VideoTimeline.make(ids: ids, edit: e, beat: beat())
            XCTAssertEqual(ends(t), [1.5, 3, 4.5, 6, 7.5, 9], "start \(start)")
            XCTAssertFalse(t.onBeat)
            XCTAssertEqual(t.songStart, start)
        }
    }

    /// 一键出片: with no start set, the video starts at the loudest stretch of the song, on a beat.
    func testStartsAtTheLoudestStretch() {
        let t = VideoTimeline.make(ids: ids, edit: VideoEdit(song: "x.m4a"), beat: beat())
        XCTAssertEqual(t.songStart, 30.1, accuracy: 0.51)
        XCTAssertTrue(beat().beats.contains { abs($0 - t.songStart) < 0.001 })
    }

    func testByBeats() {
        var e = VideoEdit(song: "x.m4a")
        e.songStart = 10.1
        e.beatsPerPhoto = 2
        let t = VideoTimeline.make(ids: ids, edit: e, beat: beat())
        XCTAssertEqual(ends(t), [1, 2, 3, 4, 5, 6])
        XCTAssertEqual(t.beatsPerPhoto, 2)
        // 0: 2 or 4 beats, whichever is nearer 2.2 s (at 120 BPM: 4 beats, 2 s), as 抖音 videos were cut before.
        e.beatsPerPhoto = 0
        XCTAssertEqual(ends(VideoTimeline.make(ids: ids, edit: e, beat: beat())), [2, 4, 6, 8, 10, 12])
    }

    /// A song shorter than the photos need: what would run past its end is left out.
    func testTheSongBoundsTheVideo() {
        var e = VideoEdit(song: "x.m4a")
        e.songStart = 0
        e.snap = false
        let t = VideoTimeline.make(ids: ids, edit: e, beat: beat(seconds: 5))
        XCTAssertEqual(t.clips.count, 3)
        XCTAssertEqual(t.dropped, 3)
    }

    func testHighlightsDoNotOverlap() {
        let tops = beat().highlights(length: 9)
        XCTAssertEqual(tops.count, 3)
        XCTAssertEqual(tops[0], 30.6, accuracy: 0.6)
        for (i, a) in tops.enumerated() { for b in tops[(i + 1)...] { XCTAssertGreaterThanOrEqual(abs(a - b), 9 - 0.6) } }
        XCTAssertEqual(beat(seconds: 5).highlights(length: 9), [0])
    }

    // MARK: kept in the 发布稿

    func testTheDraftKeepsOneVideoEditForItsPlatforms() {
        let t1 = DraftTarget(platform: .dy, picks: ids)
        let t2 = DraftTarget(platform: .xhs, picks: ids)
        var d = Draft(cid: nil, ids: ids, caption: Caption(), style: nil, targets: [t1, t2])
        XCTAssertNil(d.post(t1).videoEdit)
        let old = d.post(t1)
        var post = old
        var e = VideoEdit.fresh(song: "a.m4a")
        e.perPhoto = 2
        post.videoEdit = e
        d.take(post, from: old, target: t1.id)
        XCTAssertEqual(d.videoEdit, e)
        XCTAssertEqual(d.post(t2).videoEdit, e, "the draft's other platforms see the same settings")
        // Read back from a save.
        let back = try! JSONDecoder().decode(Draft.self, from: JSONEncoder().encode(d))
        XCTAssertEqual(back.videoEdit, e)
        // Older saves have none.
        var json = try! JSONSerialization.jsonObject(with: JSONEncoder().encode(d)) as! [String: Any]
        json["videoEdit"] = nil
        XCTAssertNil(try! JSONDecoder().decode(Draft.self, from: JSONSerialization.data(withJSONObject: json)).videoEdit)
    }

    func testOldVideosAreCutAsBefore() {
        let e = VideoEdit.legacy(song: "old.mp3")
        XCTAssertEqual(e.song, "old.mp3")
        XCTAssertEqual(e.beatsPerPhoto, 0)
        XCTAssertEqual(e.look, .soft)
        XCTAssertTrue(e.mark)
        XCTAssertEqual(e.perPhoto, 2.5)
        let fresh = VideoEdit.fresh(song: nil)
        XCTAssertEqual(fresh.perPhoto, 2.5)
        XCTAssertTrue(fresh.snap)
        XCTAssertEqual(fresh.look, .clean)
        XCTAssertEqual(fresh.fit, .white)
        XCTAssertFalse(fresh.mark)
        XCTAssertNotEqual(e.cacheKey, fresh.cacheKey)
    }

    func testSilentOldVideosAreCutAsBefore() {
        for count in [6, 30] {
            let many = (1...count).map { "p\($0)" }
            let old = VideoPlan.make(count: count, beat: nil)
            let now = VideoTimeline.make(ids: many, edit: .legacy(song: nil), beat: nil)
            XCTAssertEqual(now.clips.count, old.clips.count)
            XCTAssertEqual(now.clips.map(\.t1), old.clips.map(\.t1))
            XCTAssertEqual(now.total, old.total, accuracy: 0.001)
        }
        // A song in which no beat was heard: 2.5 s too.
        let flat = BeatInfo(duration: 120, bpm: 0, beats: [], peaks: Array(repeating: 0.5, count: 480))
        XCTAssertFalse(flat.hasBeat)
        let now = VideoTimeline.make(ids: ids, edit: .legacy(song: "old.mp3"), beat: flat)
        XCTAssertEqual(ends(now), [2.5, 5, 7.5, 10, 12.5, 15])
    }

    func testNeverPastSixtySeconds() {
        let many = (1...200).map { "p\($0)" }
        var e = VideoEdit(song: "x.m4a")
        e.songStart = 0
        // A beat a hair late early on, so beat 120 falls at 60.03 s.
        let late = BeatInfo(duration: 120, bpm: 120, beats: [0] + (1..<240).map { 0.03 + 0.5 * Double($0) },
                            peaks: Array(repeating: 0.5, count: 480))
        for (bpp, snap) in [(nil, false), (nil, true), (Int?.some(1), true)] as [(Int?, Bool)] {
            e.beatsPerPhoto = bpp
            e.snap = snap
            let t = VideoTimeline.make(ids: many, edit: e, beat: late)
            XCTAssertLessThanOrEqual(t.total, 60, "beats \(String(describing: bpp)) snap \(snap)")
            XCTAssertLessThanOrEqual(Int((t.total * Double(VideoExport.fps)).rounded()), 1800)
            XCTAssertGreaterThan(t.total, 59)
            everyPhotoHasAFrame(t)
        }
        // Silent, by seconds, 40 × 1.5 s: on the edge.
        let silent = VideoEdit(song: nil)
        let t = VideoTimeline.make(ids: Array(many.prefix(40)), edit: silent, beat: nil)
        XCTAssertEqual(t.clips.count, 40)
        XCTAssertEqual(t.total, 60, accuracy: 1e-9)
        everyPhotoHasAFrame(t)
    }

    /// Every photo kept is on screen for at least one frame of the 30 a second written.
    private func everyPhotoHasAFrame(_ t: VideoTimeline, file: StaticString = #filePath, line: UInt = #line) {
        let n = Int((t.total * Double(VideoExport.fps)).rounded())
        let seen = Set((0..<n).map { t.clip(at: Double($0) / Double(VideoExport.fps)) })
        XCTAssertEqual(seen.count, t.clips.count, "a photo gets no frame", file: file, line: line)
        for c in t.clips { XCTAssertGreaterThanOrEqual(c.length, VideoTimeline.minClip - 1e-9, file: file, line: line) }
    }

    /// Settings saved by another version (a field missing, one not known) still read, each missing one as it starts.
    func testSettingsFromAnotherVersionRead() throws {
        let json = #"{"song":"a.m4a","perPhoto":2,"somethingNew":true}"#
        let e = try JSONDecoder().decode(VideoEdit.self, from: Data(json.utf8))
        XCTAssertEqual(e.song, "a.m4a")
        XCTAssertNil(e.songID)
        XCTAssertEqual(e.perPhoto, 2)
        XCTAssertTrue(e.snap)
        XCTAssertEqual(e.look, .clean)
        XCTAssertEqual(e.volume, 1)
        let back = try JSONDecoder().decode(VideoEdit.self, from: JSONEncoder().encode(e))
        XCTAssertEqual(back, e)
        let pushed = try JSONDecoder().decode(VideoEdit.self, from: Data(#"{"look":"push"}"#.utf8))
        XCTAssertEqual(pushed.look, .clean)
        let soft = try JSONDecoder().decode(VideoEdit.self, from: Data(#"{"look":"soft"}"#.utf8))
        XCTAssertEqual(soft.look, .soft)
    }

    // MARK: the song

    /// A temporary music folder for one test.
    private func musicFolder() -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("pf-music-\(UUID().uuidString)", isDirectory: true)
        MusicStore.root = root
        addTeardownBlock {
            MusicStore.root = nil
            try? FileManager.default.removeItem(at: root)
        }
        return root
    }

    private func file(_ name: String, bytes: [UInt8], in dir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let u = dir.appendingPathComponent(name)
        try Data(bytes).write(to: u)
        return u
    }

    @MainActor
    func testTheSongIsKnownByWhatItHolds() throws {
        let root = musicFolder()
        let a = try file("song.mp3", bytes: Array(repeating: 1, count: 4096), in: root.appendingPathComponent("from-a"))
        let b = try file("song.mp3", bytes: Array(repeating: 2, count: 4096), in: root.appendingPathComponent("from-b"))
        let inA = try MusicStore.importFile(a)
        let inB = try MusicStore.importFile(b)
        XCTAssertEqual(inA.lastPathComponent, "song.mp3")
        XCTAssertEqual(inB.lastPathComponent, "song 2.mp3")
        XCTAssertEqual(try Data(contentsOf: inA), try Data(contentsOf: a), "never written over")
        let again = try file("same.mp3", bytes: Array(repeating: 1, count: 4096), in: root.appendingPathComponent("again"))
        XCTAssertEqual(try MusicStore.importFile(again), inA, "the same song, under another name, is the one there")
        let idA = try XCTUnwrap(MusicStore.digest(inA)), idB = try XCTUnwrap(MusicStore.digest(inB))
        XCTAssertNotEqual(idA, idB)
        // Named by file and content: the file of that name holding another song is not it.
        XCTAssertEqual(MusicStore.resolve("song.mp3", id: idA), inA)
        XCTAssertEqual(MusicStore.resolve("song.mp3", id: idB), inB)
        XCTAssertEqual(MusicStore.resolve("song.mp3", id: nil), inA)
        XCTAssertNil(MusicStore.resolve("gone.mp3", id: nil))
        XCTAssertNil(MusicStore.resolve("song.mp3", id: "0000"))
        // Another song, another video; a photo edited in Photos, another video.
        let src = VideoSource(ids: ids, items: [:], styles: [:], signature: SignatureSettings(text: "studio"))
        let e = VideoEdit(song: "song.mp3")
        XCTAssertNotEqual(VideoMaker.key(edit: e, source: src, song: inA), VideoMaker.key(edit: e, source: src, song: inB))
        XCTAssertNotEqual(VideoMaker.key(edit: e, source: src, song: inA, photos: "1"), VideoMaker.key(edit: e, source: src, song: inA, photos: "2"))
        var pick = VideoEdit.fresh(song: "song 2.mp3")
        XCTAssertEqual(pick.songID, idB)
        pick.songStart = 12
        pick.setSong("song.mp3", id: idA)
        XCTAssertEqual(pick.songID, idA)
        XCTAssertEqual(pick.songStart, 0)
        XCTAssertEqual(pick.songURL, inA)
        // A file outside replaced in place by another of the same size and date: read again, not taken for the first.
        let fm = FileManager.default
        let when: [FileAttributeKey: Any] = [.modificationDate: Date(timeIntervalSince1970: 1_800_000_000)]
        let swap = try file("swap.mp3", bytes: Array(repeating: 5, count: 2048), in: root.appendingPathComponent("outside"))
        try fm.setAttributes(when, ofItemAtPath: swap.path)
        let first = try MusicStore.importFile(swap)
        try Data(Array(repeating: 6, count: 2048)).write(to: swap)
        try fm.setAttributes(when, ofItemAtPath: swap.path)
        XCTAssertEqual(try fm.attributesOfItem(atPath: swap.path)[.modificationDate] as? Date, when[.modificationDate] as? Date)
        let second = try MusicStore.importFile(swap)
        XCTAssertNotEqual(second, first)
        XCTAssertEqual(try Data(contentsOf: second), Data(Array(repeating: 6, count: 2048)))
    }

    @MainActor
    func testAMissingSongIsNotSentSilent() async throws {
        _ = musicFolder()
        var post = Post(cid: nil, platform: .dy, ids: ["a"], aspect: .original, caption: Caption())
        post.video = true
        let p = Project(name: "郊游", items: [PItem(id: "a", w: 3, h: 4)])
        XCTAssertNil(Store.whyNotSend(post, in: p, blocked: false))
        post.videoEdit = VideoEdit(song: "gone.m4a")
        XCTAssertTrue(VideoEdit.of(post).songMissing)
        XCTAssertNotNil(Store.whyNotSend(post, in: p, blocked: false))
        post.videoEdit = nil
        MusicStore.setChoice(URL(fileURLWithPath: "/nowhere/old.mp3"), for: post.id)
        defer { MusicStore.setChoice(nil, for: post.id) }
        XCTAssertEqual(VideoEdit.of(post).song, "old.mp3")
        XCTAssertNotNil(Store.whyNotSend(post, in: p, blocked: false))
        let src = VideoSource(ids: ["a"], items: [:], styles: [:], signature: SignatureSettings(text: "studio"))
        do {
            _ = try await VideoMaker.shared.make(owner: post.id, edit: VideoEdit.of(post), source: src)
            XCTFail("cut without its song")
        } catch VideoError.songMissing(let title) {
            XCTAssertEqual(title, "old")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = Store(dir: dir)
        store.addImported(Project(name: "郊游", items: [PItem(id: "a", w: 3, h: 4)], drafts: [DraftMigration.alone(post)]))
        let pid = try XCTUnwrap(store.projects.first?.id)
        let copy = try XCTUnwrap(store.duplicatePost(pid, post.id))
        defer { MusicStore.setChoice(nil, for: copy) }
        XCTAssertEqual(MusicStore.choiceName(for: copy), "old.mp3")
        let copied = try XCTUnwrap(store.projects.first?.post(copy))
        XCTAssertTrue(copied.isVideo)
        XCTAssertNotNil(Store.whyNotSend(copied, in: store.projects[0], blocked: false))
    }

    @MainActor
    func testOnlyTheLatestSongPickCounts() {
        _ = musicFolder()
        var saved: [VideoEdit] = []
        let s = VideoSession(edit: VideoEdit(song: nil), source: VideoSource(ids: [], items: [:], styles: [:], signature: SignatureSettings(text: "studio")),
                             locked: false) { saved.append($0) }
        let slow = s.songRequest()
        let quick = s.songRequest()
        XCTAssertTrue(s.setSong(URL(fileURLWithPath: "/m/b.m4a"), id: "b", ticket: quick))
        XCTAssertFalse(s.setSong(URL(fileURLWithPath: "/m/a.m4a"), id: "a", ticket: slow))
        XCTAssertEqual(s.edit.song, "b.m4a")
        // Picked straight away meanwhile (不使用音乐): what was still coming is not wanted.
        let coming = s.songRequest()
        s.setSong(nil, id: nil)
        XCTAssertFalse(s.setSong(URL(fileURLWithPath: "/m/c.m4a"), id: "c", ticket: coming))
        XCTAssertNil(s.edit.song)
        // The list closed.
        let late = s.songRequest()
        s.dropSongRequests()
        XCTAssertFalse(s.setSong(URL(fileURLWithPath: "/m/d.m4a"), id: "d", ticket: late))
        XCTAssertNil(s.edit.song)
        XCTAssertEqual(saved.map(\.song), ["b.m4a", nil])
    }

    func testOnlyTheFirstSoundTrackGoesOut() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-tracks-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func tone(_ name: String, loud: Float) throws -> URL {
            let url = dir.appendingPathComponent(name)
            let fmt = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
            let f = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1])
            let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 44100 * 2)!
            buf.frameLength = buf.frameCapacity
            for i in 0..<Int(buf.frameLength) { buf.floatChannelData![0][i] = loud * sinf(Float(i) * 2 * .pi * 440 / 44100) }
            try f.write(from: buf)
            return url
        }
        let quiet = try tone("first.m4a", loud: 0.3), loud = try tone("second.m4a", loud: 0.8)
        let comp = AVMutableComposition()
        for u in [quiet, loud] {
            let a = AVURLAsset(url: u)
            let src = try await a.loadTracks(withMediaType: .audio)[0]
            let t = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)!
            try t.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(seconds: 1.5, preferredTimescale: 44100)), of: src, at: .zero)
        }
        let two = dir.appendingPathComponent("two.mov")
        let ex = try XCTUnwrap(AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough))
        try await ex.export(to: two, as: .mov)
        let tracks = try await AVURLAsset(url: two).loadTracks(withMediaType: .audio)
        XCTAssertEqual(tracks.count, 2)
        let out = try await VideoExport.readAudio(two, start: 0, length: 1, volume: 1, fadeOut: false)
        var peak: Int16 = 0
        for sb in out {
            guard let block = CMSampleBufferGetDataBuffer(sb) else { continue }
            guard CMBlockBufferIsRangeContiguous(block, atOffset: 0, length: 0) else { XCTFail("pieces"); continue }
            var len = 0
            var ptr: UnsafeMutablePointer<CChar>?
            CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &len, totalLengthOut: nil, dataPointerOut: &ptr)
            guard let ptr else { continue }
            ptr.withMemoryRebound(to: Int16.self, capacity: len / 2) { p in
                for i in 0..<(len / 2) { peak = max(peak, p[i] == .min ? .max : abs(p[i])) }
            }
        }
        XCTAssertFalse(out.isEmpty)
        // The first track's level (0.3 of full), not the two together.
        XCTAssertGreaterThan(peak, 6500, "the first track is not in what goes out")
        XCTAssertLessThan(peak, 14800, "the second track is in what goes out")
    }

    @MainActor
    func testSettingsComeBackAfterAnOlderVersionSaved() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let s = Store(dir: dir)
        var e = VideoEdit.fresh(song: "a.m4a")
        e.perPhoto = 2
        e.skip = ["p2"]
        let t = DraftTarget(platform: .dy, picks: ids)
        var d = Draft(cid: nil, ids: ids, caption: Caption(), style: nil, targets: [t])
        d.videoEdit = e
        var other = Draft(cid: nil, ids: ids, caption: Caption(), style: nil, targets: [DraftTarget(platform: .dy, picks: ids)])
        other.videoEdit = VideoEdit.fresh(song: "b.m4a")
        // Two that went out with their settings: one as it is, one sent again by the older version (another publish).
        var wentOut: [Draft] = []
        for job in ["job1", "job2"] {
            var t = DraftTarget(platform: .dy, picks: ids)
            var sent = Post(cid: nil, platform: .dy, ids: ids, aspect: .original, caption: Caption())
            sent.video = true
            sent.videoEdit = e
            t.sent = sent
            t.records = [PubRecord(id: job)]
            wentOut.append(Draft(cid: nil, ids: ids, caption: Caption(), style: nil, targets: [t]))
        }
        s.addImported(Project(name: "郊游", items: ids.map { PItem(id: $0, w: 3, h: 4) }, drafts: [d, other] + wentOut))
        XCTAssertTrue(s.flush())
        // The older version saves: no videoEdit anywhere, except one it was given meanwhile (kept as it is).
        let projects = dir.appendingPathComponent("projects.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: projects)) as? [[String: Any]])
        var drafts = try XCTUnwrap(json[0]["drafts"] as? [[String: Any]])
        drafts[0]["videoEdit"] = nil
        drafts[1]["videoEdit"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(VideoEdit(song: "c.m4a")))
        for i in [2, 3] {
            var targets = try XCTUnwrap(drafts[i]["targets"] as? [[String: Any]])
            var sent = try XCTUnwrap(targets[0]["sent"] as? [String: Any])
            sent["videoEdit"] = nil
            targets[0]["sent"] = sent
            if i == 3 { targets[0]["records"] = [try JSONSerialization.jsonObject(with: JSONEncoder().encode(PubRecord(id: "job3")))] }
            drafts[i]["targets"] = targets
        }
        json[0]["drafts"] = drafts
        try JSONSerialization.data(withJSONObject: json).write(to: projects)
        let again = Store(dir: dir)
        XCTAssertNil(again.blocked)
        XCTAssertEqual(again.projects.first?.drafts.first?.videoEdit, e)
        XCTAssertEqual(again.projects.first?.drafts[1].videoEdit?.song, "c.m4a")
        XCTAssertEqual(again.projects.first?.drafts[2].targets[0].sent?.videoEdit, e, "what went out gets its settings back")
        XCTAssertNil(again.projects.first?.drafts[3].targets[0].sent?.videoEdit, "another publish is not given the last one's settings")
    }

    @MainActor
    func testAnotherSongDropsTheLastOnesBeatsAtOnce() async throws {
        _ = musicFolder()
        let a = try XCTUnwrap(DemoSong.make())
        let s = VideoSession(edit: VideoEdit(song: nil), source: VideoSource(ids: ids, items: [:], styles: [:], signature: SignatureSettings(text: "studio")),
                             locked: false) { _ in }
        s.setSong(a, id: MusicStore.digest(a))
        let deadline = Date().addingTimeInterval(20)
        while s.beat == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertNotNil(s.beat)
        XCTAssertNotNil(s.songLength)
        let b = MusicStore.dir.appendingPathComponent("静音.wav")
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
        let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 44100 * 3)!
        buf.frameLength = buf.frameCapacity
        try AVAudioFile(forWriting: b, settings: fmt.settings).write(from: buf)
        s.setSong(b, id: MusicStore.digest(b))
        XCTAssertNil(s.beat, "the last song's beats are still offered")
        XCTAssertNil(s.songLength)
    }

    func testExportWithASongFinishes() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("pf-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func tone(_ name: String, seconds: Double) throws -> URL {
            let url = dir.appendingPathComponent(name)
            let fmt = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
            let f = try AVAudioFile(forWriting: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 2])
            let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(44100 * seconds))!
            buf.frameLength = buf.frameCapacity
            for c in 0..<2 {
                for i in 0..<Int(buf.frameLength) { buf.floatChannelData![c][i] = 0.4 * sinf(Float(i) * 2 * .pi * 440 / 44100) }
            }
            try f.write(from: buf)
            return url
        }
        let e = VideoEdit(song: nil)
        let tl = VideoTimeline.make(ids: ids, edit: e, beat: nil)
        XCTAssertEqual(tl.total, 9, accuracy: 0.01)
        let f = frames(size: CGSize(width: 360, height: 640))
        let r = VideoRenderer(timeline: tl, look: .clean, frames: f)
        for (name, seconds) in [("short.m4a", 3.0), ("long.m4a", 14.0)] {
            let song = try tone(name, seconds: seconds)
            let url = try await withThrowingTaskGroup(of: URL?.self) { g in
                g.addTask { try await VideoExport.run(renderer: r, song: song, songStart: 0, volume: 1, fadeOut: true) { _ in } }
                g.addTask { try await Task.sleep(for: .seconds(60)); return nil }
                let first = try await g.next()!
                g.cancelAll()
                return first
            }
            let out = try XCTUnwrap(url, "\(name): 导出 did not finish in a minute")
            defer { try? FileManager.default.removeItem(at: out) }
            let a = AVURLAsset(url: out)
            let length = try await a.load(.duration).seconds
            let sound = try await a.loadTracks(withMediaType: .audio)
            XCTAssertEqual(length, 9, accuracy: 0.1, name)
            XCTAssertFalse(sound.isEmpty, "\(name): no sound")
        }
        let short = dir.appendingPathComponent("short.m4a")
        do {
            let url = try await VideoExport.run(renderer: r, song: short, songStart: 30, volume: 1, fadeOut: true) { _ in }
            try? FileManager.default.removeItem(at: url)
            XCTFail("a silent video came out with a song set")
        } catch VideoError.writer(let why) {
            XCTAssertTrue(why.contains("读不出声音"), why)
        }
    }

    // MARK: the preview is the export

    private func frames(size: CGSize) -> VideoFrames {
        VideoFrames(size: size, keep: 99) { id, size in
            let i = Int(id.dropFirst()) ?? 0
            let shape = i % 2 == 0 ? CGSize(width: 1200, height: 1600) : CGSize(width: 1600, height: 1067)
            let img = UIGraphicsImageRenderer(size: shape).image { ctx in
                UIColor(hue: CGFloat(i) / 7, saturation: 0.55, brightness: 0.8, alpha: 1).setFill()
                ctx.fill(CGRect(origin: .zero, size: shape))
                UIColor.white.setFill()
                ctx.fill(CGRect(x: shape.width * 0.3, y: shape.height * 0.3, width: shape.width * 0.4, height: shape.height * 0.2))
            }
            return img.cgImage.flatMap { VideoFrames.fitted($0, size: size, fit: .blur) }
        }
    }

    /// Mean difference per channel (0–255) of two pictures at 135×240, both in sRGB.
    private func diff(_ a: CGImage, _ b: CGImage) -> Double {
        func px(_ img: CGImage) -> [UInt8] {
            var buf = [UInt8](repeating: 0, count: 135 * 240 * 4)
            buf.withUnsafeMutableBytes { p in
                let ctx = CGContext(data: p.baseAddress, width: 135, height: 240, bitsPerComponent: 8, bytesPerRow: 135 * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
                ctx.interpolationQuality = .medium
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: 135, height: 240))
            }
            return buf
        }
        let x = px(a), y = px(b)
        var s = 0, n = 0
        for i in stride(from: 0, to: x.count, by: 4) {
            for c in 0..<3 { s += abs(Int(x[i + c]) - Int(y[i + c])) }
            n += 3
        }
        return Double(s) / Double(n)
    }

    /// The same moments drawn straight, through the live preview's compositor, and out of the exported file: the same
    /// picture (only H.264's loss between them).
    func testPreviewAndExportDrawTheSamePicture() async throws {
        var e = VideoEdit(song: nil)
        e.look = .soft
        let tl = VideoTimeline.make(ids: ids, edit: e, beat: nil)
        let full = CGSize(width: 1080, height: 1920)
        let f = frames(size: full)
        await f.ensure(tl.clips.map(\.id))
        let r = VideoRenderer(timeline: tl, look: e.look, frames: f)
        let t0 = Date()
        let url = try await VideoExport.run(renderer: r, song: nil, songStart: 0, volume: 1, fadeOut: true) { _ in }
        print("MUSICVIDEO export \(tl.total)s in \(Date().timeIntervalSince(t0))s")
        defer { try? FileManager.default.removeItem(at: url) }
        let size = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first?.load(.naturalSize)
        XCTAssertEqual(size, full)
        let fromFile = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        let item = try await VideoComposition.playerItem(renderer: r, song: nil, songStart: 0, volume: 1, fadeOut: true)
        let live = AVAssetImageGenerator(asset: item.asset)
        live.videoComposition = item.videoComposition
        for g in [fromFile, live] {
            g.requestedTimeToleranceBefore = .zero
            g.requestedTimeToleranceAfter = .zero
        }
        for t in [0.5, 1.6, 4.0, 8.8] {
            let ct = CMTime(seconds: t, preferredTimescale: 600)
            let direct = VideoColor.ci.createCGImage(r.image(at: t), from: f.canvas, format: .BGRA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))!
            let a = try await fromFile.image(at: ct).image
            let p = try await live.image(at: ct).image
            let fileDiff = diff(direct, a), liveDiff = diff(direct, p), same = diff(p, a)
            print(String(format: "MUSICVIDEO t=%.1f file/direct=%.2f live/direct=%.2f live/file=%.2f", t, fileDiff, liveDiff, same))
            // What is watched is what goes out: the preview's frame and the file's (H.264's loss between them).
            XCTAssertLessThan(same, 2.5, "the preview at \(t)s is not the exported video")
            XCTAssertLessThan(fileDiff, 10, "the exported file at \(t)s is far from the picture")
        }
    }
}
