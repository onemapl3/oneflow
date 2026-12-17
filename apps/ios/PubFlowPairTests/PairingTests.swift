import XCTest
@testable import PubFlow

@MainActor
final class PairingTests: XCTestCase {
    private var tmp: URL!
    private var made: [String] = []

    override func setUp() {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pair-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        // The simulator build these run in is unsigned and has no Keychain: tokens in memory (testKeychain checks the
        // real one where there is one).
        PublisherKeychain.inMemory = true
    }

    override func tearDown() {
        for id in made { PublisherKeychain.remove(id) }
        try? FileManager.default.removeItem(at: tmp)
    }

    /// The real Keychain: kept, read back, replaced, removed. Skipped where the build has none (unsigned simulator).
    func testKeychain() throws {
        PublisherKeychain.inMemory = false
        defer { PublisherKeychain.inMemory = true }
        let id = "p_test" + UUID().uuidString.prefix(8).lowercased()
        guard PublisherKeychain.set("pfd_one", for: id) else {
            throw XCTSkip("no Keychain in this build (OSStatus \(PublisherKeychain.lastStatus))")
        }
        defer { PublisherKeychain.remove(id) }
        XCTAssertEqual(PublisherKeychain.token(id), "pfd_one")
        XCTAssertTrue(PublisherKeychain.set("pfd_two", for: id))
        XCTAssertEqual(PublisherKeychain.token(id), "pfd_two", "a second token did not replace the first")
        PublisherKeychain.remove(id)
        XCTAssertNil(PublisherKeychain.token(id))
    }

    private func publisher(_ name: String = "Mac mini", relay: String = "https://relay.example.com/api/",
                           id: String? = nil) -> PairedPublisher {
        let pid = id ?? "p_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16).lowercased()
        let p = PairedPublisher(publisher: pid, name: name, relay: URL(string: relay)!, device: "d_0123456789abcdef",
                                deviceName: "iPhone", paired: Date())
        made.append(p.id)
        return p
    }

    func testRelaysNamingAlikeStayApart() {
        let book = PublisherBook(file: tmp.appendingPathComponent("publishers.json"))
        let a = publisher("A", relay: "https://a.example.com/api/", id: "p_0123456789abcdef")
        let b = publisher("B", relay: "https://B.example.com/api/", id: "p_0123456789abcdef")
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertEqual(b.id, "https://b.example.com/api/|p_0123456789abcdef", "the host is not taken in small letters")
        XCTAssertTrue(book.add(a, token: "pfd_a"))
        XCTAssertTrue(book.add(b, token: "pfd_b"))
        XCTAssertEqual(book.saved.publishers.count, 2)
        var rec = PubRecord(id: "to-a")
        rec.publisher = a.id
        XCTAssertEqual(Relay.target(rec, in: book, builtIn: nil)?.cfg.token, "pfd_a")
        XCTAssertEqual(Relay.target(rec, in: book, builtIn: nil)?.cfg.url.host, "a.example.com")
        // Paired again with the same relay and id: the same pairing, its token replaced.
        XCTAssertTrue(book.add(publisher("A again", relay: "https://a.example.com/api/", id: "p_0123456789abcdef"), token: "pfd_a2"))
        XCTAssertEqual(book.saved.publishers.count, 2)
        XCTAssertEqual(Relay.target(rec, in: book, builtIn: nil)?.cfg.token, "pfd_a2")
    }

    func testSwitchingTheDefault() {
        let file = tmp.appendingPathComponent("publishers.json")
        let book = PublisherBook(file: file)
        let a = publisher("Mac mini", relay: "https://relay.example.com/api/")
        let b = publisher("Laptop", relay: "https://mac-mini.local:47291/api/")
        XCTAssertTrue(book.add(a, token: "pfd_a"))
        XCTAssertTrue(book.add(b, token: "pfd_b"))
        XCTAssertEqual(book.current?.id, b.id, "the last paired is not the default")
        XCTAssertEqual(Relay.current(in: book, builtIn: nil)?.cfg.token, "pfd_b")
        var sent = PubRecord(id: "sent-to-b")
        sent.publisher = b.id
        XCTAssertTrue(book.setDefault(a.id))
        XCTAssertEqual(book.current?.id, a.id)
        XCTAssertEqual(Relay.current(in: book, builtIn: nil)?.cfg.token, "pfd_a", "new posts do not go to the one picked")
        XCTAssertEqual(Relay.target(sent, in: book, builtIn: nil)?.cfg.token, "pfd_b", "a post sent before moved with the default")
        XCTAssertEqual(PublisherBook(file: file).current?.id, a.id, "the choice is lost on a restart")
        let c = publisher("Laptop at work", relay: "https://relay.example.com/api/", id: "p_1111222233334444")
        XCTAssertTrue(book.add(c, token: "pfd_c", lead: false))
        XCTAssertEqual(book.current?.id, a.id, "pairing another Mac took the default")
        XCTAssertFalse(book.setDefault("https://elsewhere.example.com/api/|p_0000000000000000"))
        XCTAssertEqual(book.current?.id, a.id)
        XCTAssertTrue(book.remove(a.id))
        XCTAssertEqual(book.current?.id, b.id, "the default removed, the other does not take over")
        XCTAssertEqual(a.connection, "自建中转站")
        XCTAssertEqual(b.connection, "自建中转站", "no certificate kept: not one on the network")
        let lan = PairedPublisher(publisher: "p_0123456789abcdef", name: "Laptop", relay: URL(string: "https://mac.local:47291/api/")!,
                                  device: "d_0123456789abcdef", deviceName: "iPhone", paired: Date(),
                                  pin: "h43xdDqnZxekTJ_0hiZIn5lHhjaEl95qIT8liUmiI6U")
        XCTAssertEqual(lan.connection, "局域网")
        let owner = PairedPublisher(publisher: "p_0123456789abcdef", name: "Test Desktop", relay: RelayAddress.owner,
                                    device: "d_0123456789abcdef", deviceName: "iPhone", paired: Date())
        XCTAssertEqual(owner.connection, "中转站")
    }

    func testNothingHalfKept() throws {
        let blocker = tmp.appendingPathComponent("blocker")
        try Data("a file where a folder should be".utf8).write(to: blocker)
        let book = PublisherBook(file: blocker.appendingPathComponent("publishers.json"))
        let p = publisher()
        XCTAssertTrue(PublisherKeychain.set("pfd_before", for: p.id))
        XCTAssertFalse(book.add(p, token: "pfd_new"))
        XCTAssertEqual(PublisherKeychain.token(p.id), "pfd_before", "the token before was not put back")
        XCTAssertTrue(book.saved.publishers.isEmpty)
        let fresh = publisher()
        XCTAssertFalse(book.add(fresh, token: "pfd_fresh"))
        XCTAssertNil(PublisherKeychain.token(fresh.id), "a token was left for a pairing not kept")
        XCTAssertFalse(book.dropBuiltIn())
        XCTAssertNotEqual(book.saved.legacyDone, true)
    }

    func testRemoveNotKeptChangesNothing() throws {
        let dir = tmp.appendingPathComponent("book", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let book = PublisherBook(file: dir.appendingPathComponent("publishers.json"))
        let p = publisher()
        XCTAssertTrue(book.add(p, token: "pfd_kept"))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
        XCTAssertFalse(book.remove(p.id))
        XCTAssertEqual(book.current, p)
        XCTAssertEqual(PublisherKeychain.token(p.id), "pfd_kept")
        XCTAssertEqual(PairedPublisher.key(relay: URL(string: "https://Relay.example.com:443/api/")!, publisher: "p_1"),
                       PairedPublisher.key(relay: URL(string: "https://relay.example.com/api/")!, publisher: "p_1"),
                       "the scheme's own port makes another pairing")
    }

    // MARK: codes and links

    func testCodeIsTakenAsTypedOrNotAtAll() {
        XCTAssertEqual(PairCode.normalized("k7m9-p4x2"), "K7M9P4X2")
        XCTAssertEqual(PairCode.normalized(" K7M9 P4X2 "), "K7M9P4X2")
        XCTAssertNil(PairCode.normalized("K7M9P4X"), "7 letters")
        XCTAssertNil(PairCode.normalized("K7M9P4X22"), "9 letters")
        XCTAssertNil(PairCode.normalized("K7M9P4X0"), "0 is not in the alphabet")
        XCTAssertNil(PairCode.normalized("K7M9P4XI"), "I is not in the alphabet")
        XCTAssertEqual(PairCode.display("k7m9p4x2"), "K7M9-P4X2")
        XCTAssertEqual(PairCode.display("K7M"), "K7M")
        XCTAssertEqual(PairCode.display("K7M9-P4X2EXTRA"), "K7M9-P4X2", "more than 8 letters are cut")
        XCTAssertEqual(PairCode.display(PairCode.display("k7m9p4")), "K7M9-P4", "shown twice, the same")
    }

    func testLinkInTheQRCode() throws {
        let plain = try XCTUnwrap(PairLink(URL(string: "oneflow://pair?c=K7M9P4X2")!))
        XCTAssertEqual(plain, PairLink(code: "K7M9P4X2", relay: nil))
        let other = try XCTUnwrap(PairLink(URL(string: "oneflow://pair?c=k7m9-p4x2&r=https%3A%2F%2Frelay.example.com%2Fapi%2F")!))
        XCTAssertEqual(other.code, "K7M9P4X2")
        XCTAssertEqual(other.relay?.absoluteString, "https://relay.example.com/api/")
        XCTAssertNil(PairLink(URL(string: "oneflow://pair?c=K7M9P4X2&r=http%3A%2F%2Frelay.example.com")!), "a relay without https")
        XCTAssertNil(PairLink(URL(string: "oneflow://pair?c=K7M0")!), "a bad code")
        XCTAssertNil(PairLink(URL(string: "oneflow://open?c=K7M9P4X2")!), "not a pairing link")
        XCTAssertNil(PairLink(URL(string: "https://relay.invalid/pair?c=K7M9P4X2")!), "not the app's link")
        XCTAssertNil(PairLink("这不是链接"))
        // Debug builds (these tests) take a relay on this Mac.
        XCTAssertEqual(PairLink("oneflow://pair?c=K7M9P4X2&r=http%3A%2F%2F127.0.0.1%3A18100%2Fapi%2F")?.relay?.absoluteString,
                       "http://127.0.0.1:18100/api/")
    }

    func testRelayAddresses() {
        XCTAssertEqual(RelayAddress.parse("relay.example.com")?.absoluteString, "https://relay.example.com/api/")
        XCTAssertEqual(RelayAddress.parse(" https://relay.example.com/x ")?.absoluteString, "https://relay.example.com/x/")
        XCTAssertEqual(RelayAddress.parse("https://relay.example.com/api/?a=1#b")?.absoluteString, "https://relay.example.com/api/")
        XCTAssertNil(RelayAddress.parse("http://relay.example.com/api/"))
        XCTAssertNil(RelayAddress.parse("ftp://relay.example.com/"))
        XCTAssertNil(RelayAddress.parse(""))
        XCTAssertEqual(RelayAddress.parse("http://localhost:18100/api/")?.absoluteString, "http://localhost:18100/api/")
        XCTAssertEqual(RelayAddress.label(URL(string: "https://relay.invalid/api/")!), "relay.invalid")
        XCTAssertEqual(RelayAddress.label(URL(string: "http://127.0.0.1:18100/api/")!), "127.0.0.1:18100")
    }

    // MARK: what the relay says

    func testWorkerFromAnOldRelayAndANewOne() throws {
        let old = try JSONDecoder().decode(RelayWorker.self, from: Data(#"{"online":true,"name":"Mac mini","logins":{"xhs":true,"dy":false},"lastSeen":1764500000.5}"#.utf8))
        XCTAssertTrue(old.online)
        XCTAssertEqual(old.logins, ["xhs": true, "dy": false])
        XCTAssertEqual(old.lastSeen?.timeIntervalSince1970 ?? 0, 1764500000.5, accuracy: 0.01)
        XCTAssertNil(old.busy)
        XCTAssertNil(old.loginsChecked)
        let never = try JSONDecoder().decode(RelayWorker.self, from: Data(#"{"online":false,"name":null,"logins":{},"lastSeen":0}"#.utf8))
        XCTAssertNil(never.lastSeen, "0 is never")
        let new = try JSONDecoder().decode(RelayWorker.self, from: Data(#"""
            {"online":true,"name":"Mac mini","logins":{"xhs":true},"lastSeen":null,"busy":true,"loginsChecked":1764500100,
             "attention":"permission_prompt","instances":2}
            """#.utf8))
        XCTAssertEqual(new.busy, true)
        XCTAssertEqual(new.loginsChecked?.timeIntervalSince1970, 1764500100)
        XCTAssertEqual(new.attention, "permission_prompt")
        XCTAssertEqual(new.instances, 2)
        XCTAssertNil(new.lastSeen)
        let iso = try JSONDecoder().decode(RelayWorker.self, from: Data(#"{"online":false,"loginsChecked":"2026-12-01T10:00:00Z"}"#.utf8))
        XCTAssertNotNil(iso.loginsChecked, "an ISO time is read too")
    }

    func testClaimAnswer() throws {
        let c = try JSONDecoder().decode(PairingAPI.Claimed.self, from: Data(#"{"id":"pr_0123456789abcdef","check":"4829","poll":"x","publisher":{"name":"Mac mini"},"expires":1764500600}"#.utf8))
        XCTAssertEqual(c.check, "4829")
        XCTAssertEqual(c.publisher?.name, "Mac mini")
        XCTAssertEqual(c.expires?.timeIntervalSince1970, 1764500600)
        let bare = try JSONDecoder().decode(PairingAPI.Claimed.self, from: Data(#"{"id":"pr_0123456789abcdef","check":"4829","poll":"x"}"#.utf8))
        XCTAssertNil(bare.expires)
        XCTAssertNil(bare.publisher)
    }

    func testErrorsSaySoWhatHappened() {
        func status(_ code: Int) -> HTTPURLResponse {
            HTTPURLResponse(url: URL(string: "https://relay.example.com/api/worker")!, statusCode: code, httpVersion: nil, headerFields: nil)!
        }
        XCTAssertNoThrow(try Relay.check(status(200), Data()))
        XCTAssertThrowsError(try Relay.check(status(401), Data(#"{"error":"revoked"}"#.utf8))) { XCTAssertEqual($0 as? RelayError, .revoked) }
        for code in [502, 503, 504, 522, 530] {
            XCTAssertThrowsError(try Relay.check(status(code), Data())) { XCTAssertEqual($0 as? RelayError, .unreachable, "\(code)") }
        }
        XCTAssertThrowsError(try Relay.check(status(404), Data(#"{"error":"no such job"}"#.utf8))) {
            XCTAssertEqual($0 as? RelayError, .http(404, #"{"error":"no such job"}"#))
        }
        XCTAssertEqual(Relay.wrap(URLError(.notConnectedToInternet)) as? RelayError, .unreachable)
        XCTAssertEqual(Relay.wrap(URLError(.timedOut)) as? RelayError, .unreachable)
        XCTAssertEqual(Relay.wrap(URLError(.cancelled)) as? RelayError, .unreachable)
        XCTAssertEqual(RelayError.unreachable.localizedDescription, "无法连接发布机，请检查网络连接")
        for e in [RelayError.notConfigured, .unreachable, .revoked, .http(500, ""), .uncertain, .removed, .untrusted, .checkMismatch] {
            XCTAssertFalse(e.localizedDescription.contains("中转站"), e.localizedDescription)
        }
    }

    /// The batch let go: a request cancelled with it is the person's doing.
    func testCancelledWithTheBatch() async {
        let task = Task { () -> Bool in
            try? await Task.sleep(for: .seconds(10))
            return Relay.wrap(URLError(.cancelled)) is CancellationError
        }
        task.cancel()
        let cancelled = await task.value
        XCTAssertTrue(cancelled)
    }

    func testWhatShowsNothingWasTaken() {
        for e in [RelayError.http(400, ""), .http(409, ""), .revoked, .untrusted, .removed, .codeMismatch] {
            XCTAssertTrue(e.nothingTaken, "\(e)")
        }
        for e in [RelayError.http(500, ""), .http(503, ""), .unreachable, .uncertain] {
            XCTAssertFalse(e.nothingTaken, "\(e)")
        }
    }

    /// A relay that turns a post away says why in Chinese: the failure shows its words, not only the code. Without words
    /// the code is said as before.
    func testRefusalSaysTheRelaysReason() {
        let why = "这个月经官方服务器传的文件已满 30 GB，新的稿和跨设备传图要等到 1 月 1 日；已经交出去的稿照常发。"
        let said = RouteFailure.say(RelayError.http(429, #"{"error": "\#(why)"}"#), way: .server, name: "")
        XCTAssertTrue(said.contains(why), said)
        XCTAssertTrue(RouteFailure.say(RelayError.http(429, #"{"error": "rate limited"}"#), way: .server, name: "").contains("429"))
    }

    func testWaitingOnALostAnswerAsSaidBefore() {
        XCTAssertTrue(RelayError.isUncertain(RelayError.uncertain.localizedDescription))
        XCTAssertTrue(RelayError.isUncertain("没收到中转站的回执，正在确认"))
        XCTAssertFalse(RelayError.isUncertain("未送达发布机，请重新发布"))
        XCTAssertFalse(RelayError.isUncertain(nil))
    }

    // MARK: records

    func testOlderRecordsNameNoPublisher() throws {
        let old = try JSONDecoder().decode(PubRecord.self, from: Data(#"{"id":"j1","at":0,"platforms":{"xhs":{"state":"queued"}}}"#.utf8))
        XCTAssertNil(old.publisher)
        var r = PubRecord(id: "j2")
        r.publisher = "p_0123456789abcdef"
        let back = try JSONDecoder().decode(PubRecord.self, from: JSONEncoder().encode(r))
        XCTAssertEqual(back.publisher, "p_0123456789abcdef")
    }

    func testWhereEachRecordIsAsked() throws {
        let built = RelayConfig(url: URL(string: "https://relay.example.com/api/")!, token: "built-in")
        let book = PublisherBook(file: tmp.appendingPathComponent("publishers.json"))
        let before = PubRecord(id: "before")
        // Not swapped yet: everything goes through the built-in token.
        XCTAssertEqual(Relay.current(in: book, builtIn: built)?.cfg.token, "built-in")
        XCTAssertEqual(Relay.target(before, in: book, builtIn: built)?.cfg.token, "built-in")
        XCTAssertNil(Relay.current(in: book, builtIn: nil), "nothing paired and nothing built in")

        let mine = publisher()
        XCTAssertTrue(book.add(mine, token: "pfd_mine", fromBuiltIn: true))
        XCTAssertEqual(Relay.current(in: book, builtIn: built)?.cfg.token, "pfd_mine")
        XCTAssertEqual(Relay.current(in: book, builtIn: built)?.cfg.publisher, mine.id)
        XCTAssertEqual(Relay.target(before, in: book, builtIn: built)?.cfg.token, "pfd_mine", "a record from before pairing was lost")
        var after = PubRecord(id: "after")
        after.publisher = mine.id
        XCTAssertEqual(Relay.target(after, in: book, builtIn: built)?.cfg.token, "pfd_mine")
        var elsewhere = PubRecord(id: "elsewhere")
        elsewhere.publisher = "p_ffffffffffffffff"
        XCTAssertNil(Relay.target(elsewhere, in: book, builtIn: built), "a publisher not paired here is asked")

        // Kept: read back from the file.
        let again = PublisherBook(file: tmp.appendingPathComponent("publishers.json"))
        XCTAssertEqual(again.saved, book.saved)
        XCTAssertEqual(again.current, mine)

        book.remove(mine.id)
        XCTAssertNil(PublisherKeychain.token(mine.id), "the token stayed in the Keychain")
        XCTAssertNil(Relay.current(in: book, builtIn: built), "removed, the built-in token was taken up again")
        XCTAssertNil(Relay.target(before, in: book, builtIn: built))
        XCTAssertEqual(book.saved.legacyDone, true)
    }

    /// A phone that paired with the QR code (not swapped): the built-in token still serves the records from before.
    func testPairingWithTheCodeKeepsTheBuiltInRecords() {
        let built = RelayConfig(url: URL(string: "https://relay.example.com/api/")!, token: "built-in")
        let book = PublisherBook(file: tmp.appendingPathComponent("publishers.json"))
        let other = publisher("Studio", relay: "https://other.example.com/api/")
        XCTAssertTrue(book.add(other, token: "pfd_other"))
        XCTAssertEqual(Relay.current(in: book, builtIn: built)?.cfg.token, "pfd_other")
        XCTAssertEqual(Relay.target(PubRecord(id: "before"), in: book, builtIn: built)?.cfg.token, "built-in")
        XCTAssertNotEqual(book.saved.legacyDone, true)
    }

    /// The token gone from the Keychain (a new phone restored from a backup): paired, but nothing can be sent (配对失效).
    func testTokenGoneMeansPairAgain() {
        let book = PublisherBook(file: tmp.appendingPathComponent("publishers.json"))
        let mine = publisher()
        XCTAssertTrue(book.add(mine, token: "pfd_mine"))
        PublisherKeychain.remove(mine.id)
        XCTAssertNotNil(book.current)
        XCTAssertNil(Relay.current(in: book, builtIn: nil))
    }

    func testTimesAsSaid() {
        let now = Date()
        XCTAssertEqual(Machine.ago(now.addingTimeInterval(-30), now: now), "刚刚")
        XCTAssertEqual(Machine.ago(now.addingTimeInterval(-12 * 60 - 5), now: now), "12 分钟前")
        XCTAssertEqual(Machine.ago(now.addingTimeInterval(-3 * 3600 - 5), now: now), "3 小时前")
        XCTAssertEqual(Machine.howToLogIn("sph", on: "Mac mini"), "请用视频号管理员的微信扫描 OneFlow 显示的二维码，在手机上确认登录。")
        XCTAssertEqual(StatusSync.say([]), nil)
        XCTAssertEqual(StatusSync.say(["抖音「小路」需处理"]), "抖音「小路」需处理")
        XCTAssertEqual(StatusSync.say(["抖音「小路」需处理", "小红书「远足」发布失败"]), "2 条发布要处理，其中抖音「小路」需处理")
    }

    func testTypedCodeHints() {
        let flow = PairingFlow()
        flow.code = "K7M9-P4X0"
        XCTAssertNotNil(flow.codeHint, "a 0 typed is not pointed out")
        XCTAssertFalse(flow.canStart)
        flow.code = "K7M9-P4X2"
        XCTAssertNil(flow.codeHint)
        // The name left empty does not hold 配对 back: the phone goes by its kind.
        flow.phoneName = "  "
        XCTAssertEqual(flow.canStart, flow.relay != nil)
    }


    /// A P-256 certificate made with openssl for this test; its fingerprint worked out with Python's hashlib.
    private static let certificate = "MIIBKjCB0AIJALAF6zbBfhNwMAoGCCqGSM49BAMCMB0xGzAZBgNVBAMMEnB1YmZsb3ctdGVzdC5sb2NhbDAeFw0yNjEyMDExNTQ5MThaFw0zNjExMjgxNTQ5MThaMB0xGzAZBgNVBAMMEnB1YmZsb3ctdGVzdC5sb2NhbDBZMBMGByqGSM49AgEGCCqGSM49AwEHA0IABOLYyDP4LjWq+BFC9RoE0rMmfVba9PRs7UWJlpA8bo78TCQ9tqiZVLtazk0D4z9d5GJOztRefmZMVfRxLazvVjYwCgYIKoZIzj0EAwIDSQAwRgIhANC6g3Yz2VRcb94H/mSJ/kO/UMIqUqb1eEhncGS7OiRjAiEAl6leg8Z9IEHHBeSuN0C6KnuAYWiMvlMTi48GFJikaJk="
    private static let pin = "FNe8P63bBhyMaHmS2kHRR0t0QUQJmc3TrkrM1iKUNkU"
    private static let mac = URL(string: "https://mac-mini.local:47291/api/")!

    func testFingerprintOfACertificate() throws {
        let der = try XCTUnwrap(Data(base64Encoded: Self.certificate))
        XCTAssertNotNil(SecCertificateCreateWithData(nil, der as CFData), "not a certificate the system reads")
        XCTAssertEqual(PairPin.of(der), Self.pin)
        XCTAssertTrue(PairPin.valid(Self.pin))
        XCTAssertFalse(PairPin.valid(String(Self.pin.dropLast())), "42 characters")
        XCTAssertFalse(PairPin.valid(String(Self.pin.dropLast()) + "="), "padding")
        XCTAssertFalse(PairPin.valid(String(Self.pin.dropLast()) + "+"), "base64, not base64url")
    }

    func testCheckDigitsFromTheCertificate() {
        let vector = "h43xdDqnZxekTJ_0hiZIn5lHhjaEl95qIT8liUmiI6U"
        XCTAssertEqual(PairPin.check(code: "K7M9P4X2", pin: vector), "8908")
        XCTAssertEqual(PairPin.check(code: PairCode.normalized("k7m9-p4x2")!, pin: vector), "8908")
        XCTAssertEqual(PairPin.check(code: "K7M9P4X2", pin: Self.pin), "8059")
    }

    func testAddressesOnTheNetwork() {
        for s in ["https://mac-mini.local:47291/api/", "https://192.168.1.20:47291/api/", "https://10.0.0.5/api/",
                  "https://172.20.1.1/api/", "https://169.254.3.4/api/", "https://MAC-MINI.LOCAL/api/",
                  "https://mac-mini.local.:47291/api/", "https://[fd12:3456::1]:47291/api/", "https://[fe80::1]/api/",
                  "https://[::ffff:192.168.1.2]/api/", "https://10.1/api/", "https://167772161/api/",
                  "https://0x0a.0.0.1/api/", "https://192.168.1/api/", "https://192.168.1.300/api/"] {
            XCTAssertTrue(RelayAddress.onLAN(URL(string: s)!), s)
        }
        for s in ["https://relay.invalid/api/", "https://172.32.1.1/api/", "https://8.8.8.8/api/",
                  "http://127.0.0.1:18100/api/", "https://[2001:db8::1]/api/", "https://[::ffff:8.8.8.8]/api/",
                  "https://1password.com/api/", "https://123.example.com/api/", "https://deadbeef.com/api/"] {
            XCTAssertFalse(RelayAddress.onLAN(URL(string: s)!), s)
        }
    }

    func testCodeBoundToTheCertificate() async throws {
        let vector = "h43xdDqnZxekTJ_0hiZIn5lHhjaEl95qIT8liUmiI6U"
        XCTAssertEqual(PairPin.commitment(head: "K7M9", pin: vector), "5AEZ")
        XCTAssertEqual(PairPin.commitment(head: "K7M9", pin: Self.pin), "BFMN")
        XCTAssertTrue(PairPin.fits(code: "K7M95AEZ", pin: vector))
        XCTAssertFalse(PairPin.fits(code: "K7M95AEZ", pin: Self.pin), "another certificate")
        XCTAssertFalse(PairPin.fits(code: "K7M95AEY", pin: vector), "a letter mistyped")
        XCTAssertEqual(PairPin.check(code: "K7M95AEZ", pin: vector), "9720")
        // Not sent at all: no relay listens at this address, and the error is not 连不上.
        do {
            _ = try await PairingAPI.claim(relay: URL(string: "https://10.255.255.1:47291/api/")!, code: "K7M95AEZ",
                                           phone: PhoneInfo(name: "iPhone", model: "test"), pin: Self.pin)
            XCTFail("a code that does not fit was sent")
        } catch {
            XCTAssertEqual(error as? RelayError, .codeMismatch)
        }
    }

    func testCodeScannedGoesWhereItSays() {
        let n = NearbyPublisher(name: "Mac mini", publisher: "p_0123456789abcdef", url: Self.mac, pin: Self.pin)
        let flow = PairingFlow()
        flow.autoPick([n])
        XCTAssertEqual(flow.relay, Self.mac)
        flow.use(PairLink(code: "K7M9P4X2"))
        XCTAssertNil(flow.lan)
        XCTAssertEqual(flow.relay, RelayAddress.home)
        XCTAssertEqual(flow.code, "K7M9-P4X2")
        flow.autoPick([n])
        XCTAssertNil(flow.lan, "one found after the scan took the code")
        flow.use(PairLink(code: "K7M95AEZ", relay: Self.mac, pin: Self.pin))
        XCTAssertEqual(flow.pin, Self.pin)
        flow.use(PairLink(code: "K7M9P4X2", relay: URL(string: "https://relay.example.com/api/")!))
        XCTAssertTrue(flow.otherRelay)
        XCTAssertNil(flow.pin)
        XCTAssertEqual(flow.relay?.absoluteString, "https://relay.example.com/api/")
    }

    func testSessionsKeptApartByCertificate() throws {
        let a = Relay.Pinned.for(Self.pin)
        XCTAssertTrue(a === Relay.Pinned.for(Self.pin))
        XCTAssertFalse(a === Relay.Pinned.for("h43xdDqnZxekTJ_0hiZIn5lHhjaEl95qIT8liUmiI6U"))
        XCTAssertFalse(a.session === Relay.Pinned.for("h43xdDqnZxekTJ_0hiZIn5lHhjaEl95qIT8liUmiI6U").session)
        let (usual, none) = try Relay.route(URL(string: "https://relay.example.com/api/worker")!, pin: nil)
        XCTAssertNil(none)
        XCTAssertFalse(usual === a.session)
        XCTAssertTrue(try Relay.route(Self.mac.appendingPathComponent("worker"), pin: Self.pin).0 === a.session)
    }

    func testUnsentJobTakenBackBeforeItIsSentAgain() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["PUBFLOW_RELAY"].flatMap(URL.init(string:)), let token = env["PUBFLOW_DEVICE_TOKEN"] else {
            throw XCTSkip("no test relay (pair-ui-test.sh … PubFlowPair)")
        }
        let relay = Relay(cfg: RelayConfig(url: url, token: token))
        let jid = UUID().uuidString.lowercased()
        try await relay.upload(job: jid, name: "01.jpg", data: Data([0xff, 0xd8, 0x74, 0x65, 0x73, 0x74]))
        var rec = PubRecord(id: jid)
        rec.at = Date().addingTimeInterval(-700)
        rec.platforms["xhs"] = PubPlatform(state: .uploading, message: RelayError.uncertain.localizedDescription)
        let job = try await relay.job(jid)
        XCTAssertEqual(job.state, "uploading")
        // Not long enough yet: nothing done.
        var recent = rec
        recent.at = Date()
        let early = await StatusSync.settle(recent, job: job, relay: relay)
        XCTAssertNil(early)
        let settled = await StatusSync.settle(rec, job: job, relay: relay)
        XCTAssertEqual(settled?.platforms["xhs"]?.state, .failed)
        let after = try await relay.job(jid)
        XCTAssertEqual(after.state, "cancelled", "said 未送达 without taking it back on the relay")
        do {
            try await relay.submit(job: jid, manifest: ["id": jid, "confirm": true, "images": ["01.jpg"], "dry": true,
                                                        "platforms": ["xhs": ["mode": "images", "count": 1]]])
            XCTFail("a post arriving late was taken")
        } catch let RelayError.http(code, _) {
            XCTAssertEqual(code, 409)
        }
    }

    func testConnectionsKeepToTheirCertificate() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let lan = env["PUBFLOW_LAN_URL"].flatMap(URL.init(string:)), let pin = env["PUBFLOW_LAN_PIN"] else {
            throw XCTSkip("no relay on the network (pair-ui-test.sh --lan … PubFlowPair)")
        }
        let health = lan.appendingPathComponent("health")
        let wrong = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
        func ask(_ pin: String) async -> Error? {
            do {
                _ = try await Relay.send(health, method: "GET", body: nil, type: nil, token: nil, timeout: 10, pin: pin)
                return nil
            } catch { return error }
        }
        let first = await ask(pin)
        XCTAssertNil(first, "the right certificate: \(String(describing: first))")
        let refused = await ask(wrong)
        XCTAssertEqual(refused as? RelayError, .untrusted)
        let again = await ask(pin)
        XCTAssertNil(again)
        let stillRefused = await ask(wrong)
        XCTAssertEqual(stillRefused as? RelayError, .untrusted, "a connection made for the right certificate carried it")
    }

    /// The Mac's QR code brings its certificate; one on the network without it, or a certificate without its 发布机, is
    /// not a link.
    func testLinkOfAPublisherOnTheNetwork() throws {
        let link = try XCTUnwrap(PairLink("oneflow://pair?c=K7M9P4X2&r=https%3A%2F%2Fmac-mini.local%3A47291%2Fapi%2F&k=\(Self.pin)"))
        XCTAssertEqual(link.relay, Self.mac)
        XCTAssertEqual(link.pin, Self.pin)
        XCTAssertNil(PairLink("oneflow://pair?c=K7M9P4X2&r=https%3A%2F%2Fmac-mini.local%3A47291%2Fapi%2F"), "no certificate")
        XCTAssertNil(PairLink("oneflow://pair?c=K7M9P4X2&r=https%3A%2F%2F192.168.1.20%2Fapi%2F"), "no certificate")
        XCTAssertNil(PairLink("oneflow://pair?c=K7M9P4X2&k=\(Self.pin)"), "a certificate without its 发布机")
        XCTAssertNil(PairLink("oneflow://pair?c=K7M9P4X2&r=https%3A%2F%2Fmac-mini.local%2Fapi%2F&k=short"), "not a fingerprint")
    }

    /// What a 发布机 says about itself over Bonjour is taken only when all of it is right.
    func testFoundOnTheNetwork() throws {
        try XCTSkipIf(DemoSeed.enabled, "a demo run takes only a relay on this Mac")
        let txt = ["v": "1", "pub": "p_0123456789abcdef", "host": "Mac-mini.local", "port": "47291", "pin": Self.pin]
        let n = try XCTUnwrap(NearbyPublisher(service: "Sample 的 Mac mini", txt: txt))
        XCTAssertEqual(n.url, Self.mac)
        XCTAssertEqual(n.name, "Sample 的 Mac mini")
        XCTAssertEqual(n.publisher, "p_0123456789abcdef")
        XCTAssertEqual(n.pin, Self.pin)
        let wrong: [(String, String?, String)] = [
            ("v", "2", "another version"), ("pin", nil, "no certificate"), ("pin", "short", "not a fingerprint"),
            ("host", "relay.example.com", "not on this network"), ("host", "127.0.0.1", "this phone itself"),
            ("host", "evil.local/x?", "not a host"), ("port", "0", "no port"), ("port", "http", "no port"),
            ("pub", "p_xyz", "not an id"),
        ]
        for (key, value, why) in wrong {
            var t = txt
            t[key] = value
            XCTAssertNil(NearbyPublisher(service: "Mac", txt: t), why)
        }
    }

    /// A pairing on the network keeps its certificate; one from before has none and is read as it was.
    func testPairingKeepsItsCertificate() throws {
        let p = PairedPublisher(publisher: "p_0123456789abcdef", name: "Mac mini", relay: Self.mac, device: "d_0123456789abcdef",
                                deviceName: "iPhone", paired: Date(timeIntervalSince1970: 1_764_000_000), pin: Self.pin)
        let back = try JSONDecoder().decode(PairedPublisher.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(back, p)
        XCTAssertTrue(back.onLAN)
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(p)) as? [String: Any])
        old["pin"] = nil
        let before = try JSONDecoder().decode(PairedPublisher.self, from: JSONSerialization.data(withJSONObject: old))
        XCTAssertNil(before.pin)
        XCTAssertFalse(before.onLAN)
    }

    /// Nothing goes to one on the network without its certificate, nor to a pinned one not over HTTPS.
    func testNoRequestWithoutTheCertificate() throws {
        XCTAssertThrowsError(try Relay.route(Self.mac.appendingPathComponent("worker"), pin: nil)) {
            XCTAssertEqual($0 as? RelayError, .untrusted)
        }
        XCTAssertThrowsError(try Relay.route(URL(string: "https://[fe80::1]/api/worker")!, pin: nil)) {
            XCTAssertEqual($0 as? RelayError, .untrusted)
        }
        XCTAssertThrowsError(try Relay.route(URL(string: "http://127.0.0.1:18100/api/worker")!, pin: Self.pin)) {
            XCTAssertEqual($0 as? RelayError, .untrusted)
        }
        XCTAssertNil(try Relay.route(URL(string: "https://relay.example.com/api/worker")!, pin: nil).1)
        XCTAssertEqual(try Relay.route(Self.mac.appendingPathComponent("worker"), pin: Self.pin).1?.pin, Self.pin)
    }

    func testCodeGoesToTheOnePicked() {
        let n = NearbyPublisher(name: "Mac mini", publisher: "p_0123456789abcdef", url: Self.mac, pin: Self.pin)
        let other = NearbyPublisher(name: "iMac", publisher: "p_fedcba9876543210", url: URL(string: "https://imac.local:47291/api/")!,
                                    pin: "h43xdDqnZxekTJ_0hiZIn5lHhjaEl95qIT8liUmiI6U")
        let flow = PairingFlow()
        flow.code = "K7M9-P4X2"
        XCTAssertEqual(flow.relay, RelayConfig.bundled?.url, "picked nowhere: the built-in token's relay, or none")
        XCTAssertEqual(flow.canStart, RelayConfig.bundled != nil)
        XCTAssertEqual(flow.relayText, "", "自建中转站 filled in for the person")
        flow.autoPick([n, other])
        XCTAssertNil(flow.lan, "two found, one picked by itself")
        flow.autoPick([n])
        XCTAssertEqual(flow.relay, Self.mac)
        XCTAssertEqual(flow.pin, Self.pin)
        XCTAssertTrue(flow.canStart)
        flow.select(other)
        XCTAssertEqual(flow.relay, other.url)
        flow.select(other)
        XCTAssertEqual(flow.pin, other.pin, "tapped again to make sure, and unpicked")

        flow.relayText = Self.mac.absoluteString
        flow.otherRelay = true
        XCTAssertNil(flow.pin, "自建中转站 typed: no certificate goes with it")
        XCTAssertFalse(flow.canStart, "an address on the network without its certificate")

        let linked = PairingFlow(link: PairLink(code: "K7M9P4X2"))
        linked.autoPick([n])
        XCTAssertNil(linked.lan, "the code of a link went elsewhere")

        let scanned = PairingFlow(link: PairLink(code: "K7M9P4X2", relay: Self.mac, pin: Self.pin))
        XCTAssertEqual(scanned.relay, Self.mac)
        XCTAssertEqual(scanned.pin, Self.pin)
        XCTAssertTrue(scanned.canStart)
    }

    func testSaidForOneOnTheNetwork() {
        XCTAssertEqual(PairingFlow.message(RelayError.unreachable, claiming: true, lan: true), PairingFlow.lanUnreachable)
        XCTAssertEqual(PairingFlow.message(RelayError.unreachable, claiming: true), RelayError.unreachable.localizedDescription)
        // Both say what to do next: scan the QR code on the 发布机's own screen.
        XCTAssertTrue(PairingFlow.message(RelayError.checkMismatch, claiming: true, lan: true).contains("二维码"))
        XCTAssertTrue(PairingFlow.message(RelayError.untrusted, claiming: true, lan: true).contains("二维码"))
        XCTAssertTrue(PairingFlow.lanUnreachable.contains("本地网络"), "the permission turned down is not mentioned")
    }
}
