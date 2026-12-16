import XCTest
@testable import PubFlow

final class ParallelFetchResumeTests: XCTestCase {

    /// Stands in for the relay: answers `Range` for `.mov`, can be cut (every request fails as a dropped connection) and
    /// counts what it delivered, per range.
    final class FakeRelay: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var files: [String: Data] = [:]
        nonisolated(unsafe) static var cutAfter: Int? = nil     // requests that go through, then everything fails
        nonisolated(unsafe) static var blip = 0                  // the next N requests fail, then it is fine again
        nonisolated(unsafe) static var seen = 0
        nonisolated(unsafe) static var delivered: [String: Int] = [:]
        nonisolated(unsafe) static var bytesDelivered = 0
        private static let lock = NSLock()

        static func reset(files: [String: Data]) {
            lock.withLock { self.files = files; cutAfter = nil; blip = 0; seen = 0; delivered = [:]; bytesDelivered = 0 }
        }
        static func restore() { lock.withLock { cutAfter = nil; blip = 0 } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            let name = request.url?.lastPathComponent ?? ""
            let range = request.value(forHTTPHeaderField: "Range")
            let outcome: (Data, Int, [String: String])? = Self.lock.withLock {
                Self.seen += 1
                if Self.blip > 0 { Self.blip -= 1; return nil }
                if let cut = Self.cutAfter, Self.seen > cut { return nil }
                guard let all = Self.files[name] else { return (Data(), 404, [:]) }
                guard name.hasSuffix(".mov"), let range, let m = range.firstMatch(of: /bytes=(\d+)-(\d+)/) else {
                    Self.delivered[name + " all", default: 0] += 1
                    Self.bytesDelivered += all.count
                    return (all, 200, [:])
                }
                let a = Int(m.1)!, b = min(all.count - 1, Int(m.2)!)
                Self.delivered["\(name) \(a)", default: 0] += 1
                Self.bytesDelivered += b - a + 1
                return (all.subdata(in: a ..< b + 1), 206, ["Content-Range": "bytes \(a)-\(b)/\(all.count)"])
            }
            guard let (data, status, headers) = outcome else {
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: headers.merging(["Content-Length": "\(data.count)"]) { a, _ in a })!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private let chunk = 1 << 20
    private var folder: URL!
    private var originals: [String: Data] = [:]

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("pf-fetch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Two videos (not a multiple of the chunk size), three photos: like a small Live 朋友圈.
        var files: [String: Data] = [:]
        for (name, size) in [("01.mov", 7 * (1 << 20) + 12_345), ("02.mov", 5 * (1 << 20) + 777),
                             ("01.jpg", 300_000), ("02.jpg", 120_000), ("03.jpg", 64)] {
            files[name] = Data((0 ..< size).map { _ in UInt8.random(in: 0 ... 255) })
        }
        originals = files
        FakeRelay.reset(files: files)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: folder) }

    private func fetcher(slots: Int) -> ParallelFetch {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeRelay.self]
        var fetch = ParallelFetch(session: URLSession(configuration: configuration),
                                  request: { URLRequest(url: URL(string: "http://relay.test/")!.appending(path: $0)) },
                                  check: { response in
                                      let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                                      if code == 404 { throw HostFailure(404, "no such file") }
                                      if code >= 300 { throw HostFailure(code, "bad") }
                                  })
        fetch.slots = slots
        fetch.chunk = chunk
        fetch.delay = { _ in 0 }
        return fetch
    }

    private func assertWhole(file: StaticString = #filePath, line: UInt = #line) throws {
        for (name, data) in originals {
            let got = try Data(contentsOf: folder.appending(path: name))
            XCTAssertEqual(got.count, data.count, "\(name) size", file: file, line: line)
            XCTAssertTrue(got == data, "\(name) is not byte for byte the same", file: file, line: line)
        }
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".part") || $0.hasSuffix(".map") }
        XCTAssertEqual(left, [], "half-taken leftovers after a finished fetch", file: file, line: line)
    }

    /// Cut after a few requests for longer than the retries last, then back: the next try goes on, every chunk is
    /// delivered once, the files are the same byte for byte.
    func testCutHalfWayThenBackGoesOnWithoutFetchingAgain() async throws {
        let names = originals.keys.sorted()
        FakeRelay.cutAfter = 6
        let fetch = fetcher(slots: 1)
        do {
            try await fetch.fetch(job: "j", names: names, into: folder)
            XCTFail("a cut connection should end this try")
        } catch {}
        let before = FakeRelay.bytesDelivered
        XCTAssertGreaterThan(before, 0, "something was taken before the cut")
        XCTAssertLessThan(FakeRelay.delivered.count, 11, "the cut came before everything was taken")
        try await Task.sleep(for: .seconds(1))   // a while without a connection
        FakeRelay.restore()
        try await fetch.fetch(job: "j", names: names, into: folder)
        try assertWhole()
        XCTAssertEqual(FakeRelay.delivered.values.max(), 1, "a chunk or file that was already taken was fetched again: \(FakeRelay.delivered)")
        let total = originals.values.reduce(0) { $0 + $1.count }
        XCTAssertEqual(FakeRelay.bytesDelivered, total, "every byte crossed the connection once")
    }

    /// The same with the requests running side by side: whole at the end, and no more than the requests that were in
    /// the air when the cut came are taken twice.
    func testCutWithSeveralRequestsInFlight() async throws {
        let names = originals.keys.sorted()
        FakeRelay.cutAfter = 7
        let fetch = fetcher(slots: 4)
        do {
            try await fetch.fetch(job: "j", names: names, into: folder)
            XCTFail("a cut connection should end this try")
        } catch {}
        FakeRelay.restore()
        try await fetch.fetch(job: "j", names: names, into: folder)
        try assertWhole()
        let total = originals.values.reduce(0) { $0 + $1.count }
        XCTAssertLessThanOrEqual(FakeRelay.bytesDelivered, total + 4 * chunk, "chunks already taken were fetched again")
    }

    /// A short drop inside one try is ridden out by the retries: no second try needed.
    func testShortDropIsRiddenOut() async throws {
        FakeRelay.blip = 3
        try await fetcher(slots: 4).fetch(job: "j", names: originals.keys.sorted(), into: folder)
        try assertWhole()
    }

    /// A file that is not there ends the job (the inbox turns it into a failed post), it is not tried again for ever.
    func testMissingFileStopsAtOnce() async throws {
        do {
            try await fetcher(slots: 4).fetch(job: "j", names: ["01.jpg", "09.mov"], into: folder)
            XCTFail("a missing file should end the fetch")
        } catch let failure as HostFailure {
            XCTAssertEqual(failure.status, 404)
        }
    }
}
