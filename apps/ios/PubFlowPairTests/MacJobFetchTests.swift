import XCTest
@testable import PubFlow

/// The Mac 发布机 takes a post's files from the relay before it fills anything in (JobFetch). Once a shared project's
/// originals came over a slow line: the Mac said nothing while it took them, so after 10 minutes the relay told the phone
/// 「Mac 领了任务却没开始」 while the Mac was still fetching, and every dropped connection started a file again from
/// nothing. What the user needs: the job goes on while bytes keep coming, the phone sees how far it is, a drop goes on from
/// where it was, and only a line that brings nothing at all ends it, saying so.
final class MacJobFetchTests: XCTestCase {

    /// Stands in for the relay's job files as its `send_file` answers them: `Range: bytes=N-` gets 206 and Content-Range
    /// (416 past the end), else 200 and the whole file. A file's first answer can stop half way (a dropped connection);
    /// bodies can come slowly, in pieces.
    final class Relay: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var files: [String: Data] = [:]
        /// The first answer for this file stops after these many bytes of its body.
        nonisolated(unsafe) static var cutAt: [String: Int] = [:]
        /// Bodies come `piece` bytes at a time, `wait` seconds apart (nil: at once).
        nonisolated(unsafe) static var pace: (piece: Int, wait: Double)?
        nonisolated(unsafe) static var bytesDelivered = 0
        /// Files asked for and never answered: no reply, no end (a line that hangs).
        nonisolated(unsafe) static var silent: Set<String> = []
        static let lock = NSLock()
        private let stopped = Flag()

        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            var isSet: Bool { lock.withLock { value } }
            func set() { lock.withLock { value = true } }
        }

        static func reset(files: [String: Data]) {
            lock.withLock { self.files = files; cutAt = [:]; pace = nil; bytesDelivered = 0; silent = [] }
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() { stopped.set() }

        override func startLoading() {
            let name = request.url?.lastPathComponent ?? ""
            if Self.lock.withLock({ Self.silent.contains(name) }) { return }
            let range = request.value(forHTTPHeaderField: "Range")
            typealias Plan = (status: Int, headers: [String: String], body: Data, cut: Int?, pace: (piece: Int, wait: Double)?)
            let plan: Plan = Self.lock.withLock {
                guard let all = Self.files[name] else { return (404, [:], Data(), nil, nil) }
                let cut = Self.cutAt.removeValue(forKey: name)
                guard let range, let m = range.firstMatch(of: /bytes=(\d+)-/) else {
                    return (200, ["Content-Length": "\(all.count)"], all, cut, Self.pace)
                }
                let a = Int(m.1)!
                guard a < all.count else {
                    return (416, ["Content-Range": "bytes */\(all.count)", "Content-Length": "0"], Data(), nil, nil)
                }
                return (206, ["Content-Range": "bytes \(a)-\(all.count - 1)/\(all.count)", "Content-Length": "\(all.count - a)"],
                        all.subdata(in: a ..< all.count), cut, Self.pace)
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: plan.status, httpVersion: "HTTP/1.1", headerFields: plan.headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            let body = plan.cut.map { plan.body.prefix($0) } ?? plan.body
            let step = plan.pace?.piece ?? max(1, body.count)
            let pieces = stride(from: 0, to: body.count, by: step).map { body.subdata(in: $0 ..< min(body.count, $0 + step)) }
            let stopped = stopped
            DispatchQueue.global().async {
                for piece in pieces {
                    if let wait = plan.pace?.wait { Thread.sleep(forTimeInterval: wait) }
                    if stopped.isSet { return }
                    Self.lock.withLock { Self.bytesDelivered += piece.count }
                    self.client?.urlProtocol(self, didLoad: piece)
                }
                if stopped.isSet { return }
                if plan.cut != nil {
                    // The drop after the bytes before it reached the app, as on a real line. Dropped at once, URLSession
                    // could take the bytes back and ask for the whole file again on its own (its retry of a dropped
                    // GET), which is not the Mac's doing (a full run showed exactly the cut bytes over).
                    Thread.sleep(forTimeInterval: 0.3)
                    if stopped.isSet { return }
                    self.client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                } else {
                    self.client?.urlProtocolDidFinishLoading(self)
                }
            }
        }
    }

    /// What the fetch told the relay and the phone.
    final class Told: @unchecked Sendable {
        private let lock = NSLock()
        private var _beats: [Int] = []
        private var _keeps = 0
        var beats: [Int] { lock.withLock { _beats } }
        var keeps: Int { lock.withLock { _keeps } }
        func beat(_ n: Int) { lock.withLock { _beats.append(n) } }
        func keep() { lock.withLock { _keeps += 1 } }
    }

    private var folder: URL!
    private var originals: [String: Data] = [:]

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("pf-jobfetch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        Relay.reset(files: [:])
        try? FileManager.default.removeItem(at: folder)
    }

    private func serve(_ sizes: [String: Int]) {
        originals = sizes.mapValues { size in Data((0 ..< size).map { _ in UInt8.random(in: 0 ... 255) }) }
        Relay.reset(files: originals)
    }

    private func fetcher(_ told: Told = Told(), timeout: TimeInterval = 1) -> JobFetch {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Relay.self]
        var fetch = JobFetch(session: URLSession(configuration: configuration), request: { path in
            var r = URLRequest(url: URL(string: "http://relay.test/")!.appending(path: path))
            r.timeoutInterval = timeout
            return r
        })
        fetch.delay = { _ in 0 }
        fetch.every = 0.2
        fetch.tick = 0.05
        fetch.stall = 5
        fetch.beat = { told.beat($0) }
        fetch.keepAlive = { told.keep(); return true }
        return fetch
    }

    struct Hung: Error {}

    /// The fetch, given `within` seconds: one that never ends (an answer lost on the way) fails the test, not the run.
    private func run(_ fetch: JobFetch, names: [String], within seconds: TimeInterval = 20) async throws {
        final class Box: @unchecked Sendable { var error: Error? }
        let box = Box(), folder = folder!
        let ended = expectation(description: "the fetch ended")
        Task {
            do { try await fetch.fetch(job: "j", names: names, into: folder) } catch { box.error = error }
            ended.fulfill()
        }
        guard await XCTWaiter().fulfillment(of: [ended], timeout: seconds) == .completed else {
            XCTFail("the fetch had not ended after \(Int(seconds)) s: the 发布机 would sit on this job for good")
            throw Hung()
        }
        if let error = box.error { throw error }
    }

    private func assertWhole(file: StaticString = #filePath, line: UInt = #line) throws {
        for (name, data) in originals {
            let got = try Data(contentsOf: folder.appending(path: name))
            XCTAssertTrue(got == data, "\(name) is not byte for byte the same (\(got.count) of \(data.count))", file: file, line: line)
        }
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { originals[$0] == nil }
        XCTAssertEqual(left, [], "half-taken leftovers after a finished fetch", file: file, line: line)
    }

    /// A connection dropped half way through a photo and half way through a video: the files still arrive whole, and what
    /// had come before the drop is not fetched again (every byte crosses the line once).
    func testDropHalfWayGoesOnFromWhereItWas() async throws {
        serve(["01.mov": 3 * (1 << 20) + 123, "01.jpg": 700_000, "02.jpg": 250_000, "03.jpg": 64])
        Relay.cutAt = ["01.mov": 1_200_000, "01.jpg": 300_000]
        try await run(fetcher(), names: originals.keys.sorted())
        try assertWhole()
        let total = originals.values.reduce(0) { $0 + $1.count }
        XCTAssertEqual(Relay.bytesDelivered, total, "bytes that had arrived before the drop were fetched again")
    }

    /// A slow line: while bytes keep coming the relay is told the job is going on (so it is not given back as 「领了任务却没
    /// 开始」), and the phone is told how far it is, the share only growing, up to 100.
    func testSlowLineKeepsTheJobAliveAndSaysHowFar() async throws {
        serve(["01.jpg": 60_000, "02.jpg": 60_000, "03.jpg": 60_000, "04.jpg": 60_000])
        Relay.pace = (6_000, 0.1)
        let told = Told()
        try await run(fetcher(told), names: originals.keys.sorted())
        try assertWhole()
        XCTAssertGreaterThanOrEqual(told.keeps, 3, "the relay was not told the job is going on while it fetched")
        let beats = told.beats
        XCTAssertGreaterThanOrEqual(beats.count, 3, "the phone was not told how far it is: \(beats)")
        XCTAssertEqual(beats, beats.sorted(), "the share went down: \(beats)")
        XCTAssertEqual(Set(beats).count, beats.count, "the same share said twice: \(beats)")
        XCTAssertEqual(beats.last, 100, "never said it had all of it: \(beats)")
    }

    /// The relay answers that the job is no longer the Mac's (taken back on the phone): the fetch stops within moments,
    /// it does not take the rest of the files first.
    func testTakenBackStopsAtOnce() async throws {
        serve(["01.jpg": 40_000, "02.jpg": 40_000, "03.jpg": 40_000, "04.jpg": 40_000])
        Relay.pace = (4_000, 0.1)
        var fetch = fetcher()
        fetch.keepAlive = { false }
        let start = Date()
        do {
            try await run(fetch, names: originals.keys.sorted())
            XCTFail("a job the relay took back should end the fetch")
        } catch let failure as JobFetch.Failure {
            XCTAssertEqual(failure, .ended)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.5, "went on fetching a job that was taken back")
    }

    /// Nothing at all comes for a long while: the fetch ends saying it stalled and how far it had got, not with a bare
    /// network error.
    func testNothingComingEndsAsStalled() async throws {
        serve(["01.jpg": 40_000])
        Relay.pace = (1_000, 3)
        var fetch = fetcher()
        fetch.stall = 0.5
        do {
            try await run(fetch, names: ["01.jpg"])
            XCTFail("a line that brings nothing should end the fetch")
        } catch let failure as JobFetch.Failure {
            XCTAssertEqual(failure, .stalled(minutes: 0, percent: 0))
        } catch {
            XCTFail("ended with \(error), not as stalled")
        }
    }

    /// A post of 18 photos: four files asked for at once, and every one arrives. Before, three of
    /// the first four never answered (two requests went under one number, an answer was lost) and the job sat at 「正在
    /// 接收稿件 83%」 until the relay gave it up as 「Mac 领了任务却没开始」. Each round a fresh fetch, as each job is.
    func testEighteenPhotosAllArrive() async throws {
        let names = (1 ... 18).map { String(format: "%02d.jpg", $0) }
        for _ in 0 ..< 10 {
            serve(Dictionary(uniqueKeysWithValues: names.enumerated().map { ($1, 20_000 + $0 * 997) }))
            try await run(fetcher(), names: names, within: 10)
            try assertWhole()
            for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    /// A file the relay never answers (the line hangs, no error either): once nothing has come for `stall` the fetch ends
    /// as stalled at once, not when that request's own timeout (5 minutes on the Mac) runs out, or never, as before;
    /// so the 发布机 says why and takes the next job.
    func testAFileNeverAnsweredStillEndsOnTime() async throws {
        serve(["01.jpg": 40_000, "02.jpg": 40_000])
        Relay.silent = ["02.jpg"]
        var fetch = fetcher(timeout: 120)
        fetch.stall = 0.5
        let start = Date()
        do {
            try await run(fetch, names: ["01.jpg", "02.jpg"], within: 30)
            XCTFail("a file that never comes should end the fetch")
        } catch let failure as JobFetch.Failure {
            guard case .stalled = failure else { return XCTFail("ended as \(failure), not as stalled") }
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 3, "went on waiting for a file after the fetch had stalled")
    }
}
