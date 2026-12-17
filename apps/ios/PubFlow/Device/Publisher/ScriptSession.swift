import Foundation
import UIKit

/// Why a run stopped, in plain Chinese for the phone (relay `failed` message).
struct PublishFailure: Error, LocalizedError {
    let reason: String
    var needsOwner = false
    var preserveScreen = false
    var recoveryMessage: String?
    /// The Post button was tapped and nobody could tell whether the post went out: said as it is, never cleaned up as a
    /// run that did not send, and never offered for sending again without a look at the app first.
    var uncertain = false
    /// The person went to another app (a message, a call) and did not come back in time: nothing is cleaned up and nobody
    /// is pulled back from where they are; what was saved into the library is removed on the next run.
    var interrupted = false

    var errorDescription: String? { reason }

    static var locked: PublishFailure { PublishFailure(reason: "\(Dev.model) 锁屏了：解锁后再发", needsOwner: true) }
    static var sideways: PublishFailure { PublishFailure(reason: "请把 \(Dev.model) 竖着放：横屏时点按会点错位置", needsOwner: true) }
    static var xhsLeftoverNote: PublishFailure {
        let says = "小红书里有一篇没发完的笔记挡着，这条没有发出：请在 \(Dev.model) 上打开小红书，把那篇存草稿或发完，再重新发布"
        return PublishFailure(reason: says, needsOwner: true, preserveScreen: true, recoveryMessage: says)
    }
}

/// What a script did about the Post button: looked at it and left (every 试运行), or tapped it once and saw the post go.
enum PostOutcome: Equatable {
    case stoppedBefore(String)
    case posted(String)
}

/// The job was taken back or settled meanwhile (a report answered false), or the runner was stopped: nothing more may
/// be done for it.
struct PublishStopped: Error {}

/// One action of PokiCore's `do`, as the JSON it takes. Taps name an element number, never a measured point; the one
/// exception is words read off the picture where the tree leaves them out (`ScriptSession.tapText`).
enum PokiAction {
    case tap(Int)
    /// The middle of words read in the picture (`ScriptSession.tapText` only), in screen points.
    case tapText(x: Double, y: Double)
    /// Poki's paste typing (`via: "paste"`): key presses cannot type Chinese. Poki puts the clipboard back afterwards.
    case paste(String, into: Int)
    case type(String)
    case key(String)
    case launch(String)
    case relaunch(String)
    case settle(ms: Int)
    case waitFor(String, ms: Int)
    case waitForAny([String], ms: Int)
    case wait(ms: Int)
    /// A flick inside the biggest list on screen (Poki works out where); `up` shows what is further down.
    case swipe(String)
    case scrollTo(String)
    /// A drag that comes to rest before the finger lifts (Poki's `drag`): a list moves about as far as the finger went,
    /// where a flick carries it on by screens. Screen points.
    case drag(fromX: Double, fromY: Double, toX: Double, toY: Double)
    /// A long press on an element (opens a text field's edit menu: 粘贴 / Paste).
    case longPress(Int)
    /// Poki's own back (the screen's back control, or the edge gesture): 小红书's post page has no back button in the tree.
    case back

    var json: [String: Any] {
        switch self {
        case .longPress(let n): return ["long_press": n]
        case .back: return ["back": true]
        case .tap(let n): return ["tap": n]
        case let .tapText(x, y): return ["tap": [x.rounded(), y.rounded()]]
        case let .paste(text, n): return ["type": text, "ref": n, "via": "paste"]
        case .type(let text): return ["type": text]
        case .key(let name): return ["key": name]
        case .launch(let bundle): return ["launch": bundle]
        case .relaunch(let bundle): return ["launch": ["bundle": bundle, "fresh": true]]
        case .settle(let ms): return ["wait_until": ["settled": true, "ms": min(ms, 10_000)]]
        case let .waitFor(text, ms): return ["wait_until": ["text": text, "ms": min(ms, 10_000)]]
        case let .waitForAny(texts, ms): return ["wait_until": ["any": texts, "ms": min(ms, 10_000)]]
        case .wait(let ms): return ["wait": min(ms, 3000)]
        case .swipe(let direction): return ["swipe": direction]
        case .scrollTo(let text): return ["scroll_to": ["text": text]]
        case let .drag(x1, y1, x2, y2): return ["drag": ["from": [x1.rounded(), y1.rounded()], "to": [x2.rounded(), y2.rounded()], "ms": 500]]
        }
    }

    static func encode(_ actions: [PokiAction]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: actions.map(\.json), options: [.withoutEscapingSlashes])) ?? Data("[]".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}

final class RunRecord {
    let folder: URL
    private var step = 0
    private let started = ProcessInfo.processInfo.systemUptime
    private var previous: TimeInterval
    private var timings: [String]?

    static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    init(job: String, platform: String, under base: URL = RunRecord.documents) {
        func safe(_ s: String) -> String { String(s.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" }.prefix(80)) }
        previous = started
        if ["mo", "xhs"].contains(platform) { timings = ["step\tinterval_ms\telapsed_ms\tutc"] }
        folder = base.appendingPathComponent("publisher-runs", isDirectory: true)
            .appendingPathComponent(safe(job), isDirectory: true)
            .appendingPathComponent(safe(platform), isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func keep(_ picture: Data, _ name: String) {
        try? picture.write(to: folder.appendingPathComponent(name))
    }

    func write(_ title: String, _ text: String) {
        step += 1
        let name = String(format: "%02d", step) + "-" + String(title.map { "/\\:".contains($0) ? "_" : $0 }.prefix(40)) + ".txt"
        try? text.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
        if timings != nil {
            let now = ProcessInfo.processInfo.systemUptime
            let interval = Int(((now - previous) * 1000).rounded())
            let elapsed = Int(((now - started) * 1000).rounded())
            previous = now
            timings?.append("\(name)\t\(interval)\t\(elapsed)\t\(Date().ISO8601Format())")
            try? timings?.joined(separator: "\n").write(to: folder.appendingPathComponent("timings.tsv"), atomically: true, encoding: .utf8)
        }
    }
}

/// The scripts' one way to the device: PokiCore look/do through the DeviceDriver, with the whole screen kept up to
/// date (a do lists only what changed), every answer recorded, and taps only to numbers of the latest read.
@MainActor
final class ScriptSession {
    let driver: DeviceDriver
    let record: RunRecord
    /// Reports a progress line to the phone; throws PublishStopped when the job was taken back.
    let progress: (String) throws -> Void
    /// The whole screen as of the latest answer.
    private(set) var screen = ScreenRead.empty
    private let fixedSteps: Bool
    /// Misses on paths using the full connection restart policy.
    private var quiet = 0
    private var restarted = false
    /// Set by the runner's stop(): the next step throws PublishStopped.
    var cancelled = false
    /// The one thing that lets `post` tap a Post button: set by the runner only for a job that is to be published for
    /// real (发布方式 正式发布, the job not a dry run). Off, every Post button stays untouchable.
    var mayPost = false
    var modelService: ModelConsent?
    private(set) var unsettled = false
    /// The Post button was tapped: from then on nothing may be cleaned up or retried, whatever happens.
    private(set) var didPost = false
    /// Whether another app in front stops the run and waits (被打断). Off for the cleanup after a run.
    var modelPlatform: [String]?
    /// What the fixed steps say about 小红书's suggested topics, after the outcome (`XHSTopics`): 「，加了推荐话题 #…」.
    var topicsNote = ""
    #if PUBFLOW_TESTING
    /// Screenshots kept in the record so far (a 试运行's steps, `XHSLiveScript.keep`).
    var shots = 0
    /// A 试运行 (its pictures are test ones): pictures of the steps are kept in the record only then.
    var dryRun = false
    #endif
    /// Screenshots a step asked for (`shot`), and how long they took altogether.
    private(set) var screenshotsTaken = 0
    private(set) var screenshotTime: Duration = .zero
    private(set) var currentJPEG: Data?
    private(set) var currentJPEGScreen: ScreenRead?
    /// The latest read's picture is one pixel per screen point (Poki says so when it knows the screen's size).
    private(set) var pictureInPoints = false
    var pausesWhenInterrupted = true
    static var interruptionLimit: TimeInterval = 600
    private var inPause = false
    /// How many times a run has waited for the person to come back.
    private(set) var pauses = 0
    private var lastReadAt = Date()
    /// The app in front at the last read that was OneFlow, 小红书 or 微信 (Poki's name for it).
    private var lastAllowedApp: String?

    init(driver: DeviceDriver, record: RunRecord, fixedSteps: Bool = false, progress: @escaping (String) throws -> Void) {
        self.driver = driver
        self.fixedSteps = fixedSteps
        self.record = record
        self.progress = progress
    }

    func say(_ line: String) throws {
        if cancelled { throw PublishStopped() }
        try progress(line)
    }

    // MARK: look / do

    /// PokiCore `look`: the whole screen. A failed read is tried again, then once more after rebuilding the connection.
    @discardableResult
    func look(_ why: String, full: Bool = false) async throws -> ScreenRead {
        for attempt in 0..<3 {
            if cancelled { throw PublishStopped() }
            let answer = await driver.look(full: full)
            record.write("look " + why, answer.text)
            let r = ScreenRead(answer)
            if r.locked { throw PublishFailure.locked }
            if !r.readFailed, r.listing != .none {
                currentJPEG = answer.text.contains("screenshot is the one of the read before") ? nil : answer.jpeg
                pictureInPoints = answer.text.contains("1 px = 1 screen point")
                screen = r.merged(onto: screen)
                currentJPEGScreen = currentJPEG == nil ? nil : screen
                unsettled = false
                try await afterRead()
                return screen
            }
            if attempt == 0 {
                try await Task.sleep(for: .seconds(1.5))
            } else if attempt == 1 {
                await rebuild("读屏失败")
            }
        }
        throw PublishFailure(reason: "读不到 \(Dev.model) 的屏幕：Poki 的连接没有回应（\(why)）")
    }

    /// PokiCore `do`. The answer is laid over the screen before; when the whole screen cannot be known from it, the
    /// screen is read again.
    @discardableResult
    func act(_ why: String, _ actions: [PokiAction]) async throws -> ScreenRead {
        let r = try await perform(why, actions)
        try await afterRead()
        return inPause ? r : screen
    }

    private func perform(_ why: String, _ actions: [PokiAction]) async throws -> ScreenRead {
        if cancelled { throw PublishStopped() }
        let json = PokiAction.encode(actions)
        let answer = await driver.act(json)
        record.write("do " + why, "actions: \(json)\n\n\(answer.text)")
        let r = ScreenRead(answer)
        if r.locked { throw PublishFailure.locked }
        screen = r.merged(onto: screen)
        if r.listing == .unchanged, r.screenChanged == true { unsettled = true } else if r.listing != .unchanged { unsettled = false }
        if !r.refusals.isEmpty {
            // Refused as a whole (a busy runner…): nothing was sent. Give it a moment; the caller tries again.
            try await Task.sleep(for: .seconds(2))
            screen.screenChanged = false
            if screen.complete { return screen }
        }
        if !screen.complete {
            let after = try await look("读全屏（\(why)）")
            // Keep what the do said about itself.
            screen.did = r.did
            screen.errors = r.errors
            screen.refusals = r.refusals
            screen.screenChanged = r.screenChanged ?? (after.fresh ? true : nil)
        }
        return screen
    }

    // MARK: 被打断

    private static let systemApps = ["springboard", "主屏幕", "home screen"]

    /// The app in front when it is none of OneFlow, 小红书, 微信 or the home screen: the person went elsewhere.
    func foreignApp(_ r: ScreenRead) -> String? {
        guard pausesWhenInterrupted, let app = r.app?.trimmingCharacters(in: .whitespaces), !app.isEmpty,
              ScreenRead.normal(app) != "unknown" else { return nil }
        let own = [Bundle.main.bundleIdentifier ?? "org.example.oneflow", "OneFlow"]
        if let platform = modelPlatform {
            if r.appIs(own + platform) || ScreenLabels.openAppAsked(r) { return nil }
            return app
        }
        if r.appIs(own + ScreenLabels.xhsApp + ScreenLabels.weChatApp) { return nil }
        if Self.systemApps.contains(ScreenRead.normal(app)) { return nil }
        return app
    }

    private func bundle(ofApp name: String?) -> String? {
        guard let name else { return nil }
        let r = ScreenRead.parse("app: \(name)")
        if r.appIs(ScreenLabels.xhsApp) { return ScreenLabels.xhsBundle }
        if r.appIs(ScreenLabels.weChatApp) { return ScreenLabels.weChatBundle }
        return nil
    }

    /// After every read: the person in another app stops the run where it is (nothing is tapped, nobody is pulled back),
    /// a local notification says so, and it goes on from the same step when they are back in 小红书 or OneFlow.
    private func afterRead() async throws {
        lastReadAt = Date()
        guard !inPause else { return }
        guard let foreign = foreignApp(screen) else {
            lastAllowedApp = screen.app ?? lastAllowedApp
            return
        }
        try await pause(for: foreign)
    }

    private func pause(for foreign: String) async throws {
        inPause = true
        pauses += 1
        defer { inPause = false }
        let before = lastAllowedApp
        let started = Date()
        record.write("paused", "front: \(foreign); the run waits for 小红书 or OneFlow (after \(before ?? "-"))")
        RunNotice.paused()
        let appName = modelPlatform == ScreenLabels.weChatApp ? "微信" : "小红书"
        let pauseLine = modelPlatform == nil ? "发布暂停了：\(foreign) 在前台，回到小红书或 OneFlow 后接着发" : "切走了，回到\(appName)接着发"
        do { try progress(pauseLine) } catch { RunNotice.clear(); throw error }
        var back: ScreenRead?
        while Date().timeIntervalSince(started) < Self.interruptionLimit {
            try await Task.sleep(for: .seconds(2))
            if cancelled { RunNotice.clear(); throw PublishStopped() }
            let r = ScreenRead(await driver.look(full: false))
            if r.locked || r.readFailed || r.listing == .none || r.isError { continue }
            if foreignApp(r) == nil { back = r; break }
        }
        RunNotice.clear()
        guard let back else {
            let minutes = Int(Self.interruptionLimit / 60)
            record.write("paused-timeout", "\(foreign) still in front after \(Int(Date().timeIntervalSince(started))) s")
            var failure = PublishFailure(reason: "发布被打断了：你切到了「\(foreign)」，\(minutes) 分钟内没有回到小红书或 OneFlow", needsOwner: true)
            failure.interrupted = true
            throw failure
        }
        record.write("resumed", "back in \(back.app ?? "-") after \(Int(Date().timeIntervalSince(started))) s")
        quiet = 0
        // Back through the notification, in OneFlow: 小红书 or 微信 is brought forward again where it was left.
        if back.appIs([Bundle.main.bundleIdentifier ?? "org.example.oneflow", "OneFlow"]), let bundle = bundle(ofApp: before) {
            try? progress("已回来，接着发布")
            _ = try await perform("回到\(before ?? "")，接着发布", [.launch(bundle), .settle(ms: 3000)])
        } else {
            try? progress("已回来，接着发布")
            let full = ScreenRead(await driver.look(full: true))
            screen = full.listing == .all && !full.readFailed ? full : back
        }
        unsettled = false
    }

    /// Looks for a row in a long list (the album list) by scrolling down until it is on screen or the list stops moving
    /// (the end), then, from the top again, once more; a person with dozens of albums needs more than one 12-second
    /// `scroll_to`. True when `found` holds for the screen.
    func findInList(_ why: String, text: String, found: (ScreenRead) -> Bool) async throws -> Bool {
        if found(screen) { return true }
        func signature() -> String { screen.elements.map(\.label).joined(separator: "|") }
        // Down: one `scroll_to` is a dozen flicks within 12 s; call it again from where it stopped.
        func down(_ pass: String) async throws -> Bool {
            var same = 0
            for call in 1...60 {
                let before = signature()
                try await act("\(why)（\(pass)，第 \(call) 次往下找）", [.scrollTo(text)])
                if found(screen) { return true }
                same = signature() == before ? same + 1 : 0
                if same >= 2 { return false }
            }
            return false
        }
        if try await down("第一遍") { return true }
        // To the top, then the whole list again.
        var same = 0
        for flick in 1...80 {
            let before = signature()
            try await act("\(why)（回到列表顶部 \(flick)）", [.swipe("down"), .settle(ms: 600)])
            if found(screen) { return true }
            same = signature() == before ? same + 1 : 0
            if same >= 2 { break }
        }
        return try await down("从头再找一遍")
    }

    @discardableResult
    func settle(_ why: String, ms: Int = 4000) async throws -> ScreenRead {
        try await act(why, [.settle(ms: ms)])
    }

    /// Brings an app to the front as it is (not restarted) and waits for it to settle.
    @discardableResult
    func launch(_ bundle: String, _ why: String) async throws -> ScreenRead {
        try await act(why, [.launch(bundle), .settle(ms: 5000)])
    }

    func openLink(_ url: URL, in bundle: String, fresh: Bool = false, _ why: String, ms: Int) async throws -> Bool {
        if await driver.openIn(bundle, url, fresh: fresh) {
            record.write("open", url.absoluteString + (fresh ? "（重开）" : "") + "，未经 OneFlow")
            try await settle(why, ms: ms)
            return true
        }
        record.write("open", url.absoluteString + "，经 OneFlow")
        if fresh { try await act(why, [.relaunch(bundle), .wait(ms: 1500), .settle(ms: 4000)]) }
        try await backToOneFlow()
        guard driver.open(url) else { return false }
        try await settle(why, ms: ms)
        return true
    }

    /// Back to OneFlow (needed before `driver.open`, and after each run).
    func backToOneFlow() async throws {
        guard let me = Bundle.main.bundleIdentifier else { return }
        try await act("回到 OneFlow", [.launch(me), .wait(ms: 1500)])
    }

    // MARK: Taps

    /// Taps one element of the latest read and waits for the screen to settle. Refuses an element the read does not
    /// have, and every Post, delete and save-draft button (ScreenLabels.neverTap): no path through a script taps one.
    /// `settleMs` 0: no wait for the screen to hold still, only Poki's own pause after a tap before its read; the caller
    /// checks that read for what the tap was to do (小红书's picker: the photo's number).
    @discardableResult
    func tap(_ e: ScreenElement, _ why: String, settleMs: Int = 4000, waitFor: [String] = [],
             keepingLeftover: Bool = false) async throws -> ScreenRead {
        var e = e
        let pausesBefore = pauses
        if unsettled { try await look("点「\(e.label)」之前，屏幕刚变过，再读一次") }
        // A read that is a few seconds old may be of another app by now (the person went to a message): never tap by it.
        if pausesWhenInterrupted, Date().timeIntervalSince(lastReadAt) > 2 { try await look("点「\(e.label)」之前，确认前台还是同一个 App") }
        // The person left and came back during that read: the same element, by what it says, on the screen as it is now.
        if pauses != pausesBefore, let same = screen.elements.first(where: { $0.role == e.role && $0.text == e.text }) { e = same }
        guard let current = screen.element(e.number), current.role == e.role, current.text == e.text else {
            throw PublishFailure(reason: "屏幕变了，要点的「\(e.label)」不在最新一次读屏里（\(why)）")
        }
        let keeps = keepingLeftover && ScreenLabels.xhsSaveDraft.contains { ScreenRead.normal($0) == ScreenRead.normal(current.label) }
        if ScreenLabels.isNeverTap(current), !keeps {
            throw PublishFailure(reason: "已拦下：脚本要点「\(current.label)」，发布机不点发布、删除和存草稿（\(why)）")
        }
        if !waitFor.isEmpty { return try await act(why, [.tap(e.number), .waitForAny(waitFor, ms: max(settleMs, 1000))]) }
        return try await act(why, settleMs > 0 ? [.tap(e.number), .settle(ms: settleMs)] : [.tap(e.number)])
    }

    func shot(_ why: String) async -> Data? {
        let started = ContinuousClock.now
        let picture = await driver.screenshot()
        note(why: why, took: ContinuousClock.now - started, got: picture != nil)
        return picture
    }

    /// The same for a picture taken another way (the picker's, tried again for minutes: `XHSLiveScript.screenshot`).
    func note(why: String, took: Duration, got: Bool) {
        screenshotsTaken += 1
        screenshotTime += took
        let ms = Int(took / .milliseconds(1))
        record.write("截图 " + why, "第 \(screenshotsTaken) 张截图，\(ms) ms\(got ? "" : "，没拿到")")
    }

    /// The Post button, tapped once, and only when this session may post (`mayPost`). The element must be in the latest read
    /// and be a Post button as the scripts name them; there is no retry: a second tap could post twice.
    @discardableResult
    func post(_ e: ScreenElement, _ why: String) async throws -> ScreenRead {
        if let modelService, !modelService.allowed { throw PublishFailure(reason: PhoneAgent.sharingMessage) }
        guard mayPost else {
            throw PublishFailure(reason: "已拦下：没有确认发布，不点「\(e.label)」（\(why)）")
        }
        guard let current = screen.element(e.number), current.role == e.role, current.text == e.text else {
            throw PublishFailure(reason: "屏幕变了，要点的「\(e.label)」不在最新一次读屏里（\(why)）")
        }
        didPost = true
        record.write("post", "tapping \"\(current.label)\" once (\(why))")
        return try await act(why, [.tap(e.number), .settle(ms: 3000)])
    }

    @discardableResult
    func tapText(_ labels: [String], _ why: String, settleMs: Int = 4000) async throws -> ScreenRead? {
        try await look("读屏找字「\(labels.first ?? "")」（\(why)）")
        // The read's own picture when it has one, else one taken for these words.
        var picture = currentJPEG
        if picture == nil { picture = await shot("按文字点「\(labels.first ?? "")」（不在元素树里）") }
        guard let picture, let size = UIImage(data: picture)?.size, size.width > 0 else {
            record.write("tap-text", "no picture to read 「\(labels.joined(separator: "」「"))」 from")
            return nil
        }
        let lines = await PictureText.boxes(picture)
        let wanted = labels.map(ScreenRead.normal).filter { !$0.isEmpty }
        var hits = lines.filter { wanted.contains(ScreenRead.normal($0.text)) }
        if hits.isEmpty { hits = lines.filter { l in wanted.contains { ScreenRead.normal(l.text).contains($0) } } }
        guard hits.count == 1, let hit = hits.first else {
            record.write("tap-text", "「\(labels.joined(separator: "」「"))」 on \(hits.count) lines of the picture: \(lines.map(\.text))")
            return nil
        }
        if ScreenLabels.isNeverTapText(hit.text) || labels.contains(where: ScreenLabels.isNeverTapText) {
            throw PublishFailure(reason: "已拦下：脚本要按文字点「\(hit.text)」，发布机不点发布、删除和存草稿（\(why)）")
        }
        // The boxes are parts of the picture, the whole screen: in screen points whatever its pixels, turned as it is.
        let bounds = UIScreen.main.bounds.size
        let turned = (size.width > size.height) == (bounds.width > bounds.height) ? bounds : CGSize(width: bounds.height, height: bounds.width)
        let points = pictureInPoints && currentJPEG != nil ? size : turned
        let x = hit.box.midX * points.width, y = hit.box.midY * points.height
        record.write("tap-text", "「\(hit.text)」 read from the picture at \(Int(x)),\(Int(y)): not in the element tree (\(why))")
        return try await act(why, [.tapText(x: x, y: y), .settle(ms: settleMs)])
    }

    /// Taps what `find` picks and checks the screen changed as `changed` says (by default: any change). A tap that did
    /// nothing is checked once more with a fresh read (the app may have been slow), then tried again; two actions in a
    /// row that changed nothing rebuild Poki's connection once (touches stopped landing once on the iPad while reads
    /// still worked), and after that a tap that does nothing ends the run.
    @discardableResult
    func tapUntil(_ why: String, find: (ScreenRead) -> ScreenElement?, changed: ((ScreenRead) -> Bool)? = nil,
                  settleMs: Int = 4000, waitFor: [String] = []) async throws -> ScreenRead {
        var lastLabel = ""
        var recoveredInput = false
        for _ in 0..<4 {
            if unsettled { try await look("屏幕刚变过，再读一次（\(why)）") }
            var found = find(screen)
            if found == nil { found = find(try await look("找「\(why)」")) }
            guard let e = found else {
                throw PublishFailure(reason: lastLabel.isEmpty ? "找不到要点的元素：\(why)" : "点了「\(lastLabel)」之后，找不到下一步要点的元素：\(why)")
            }
            lastLabel = e.label
            let r = try await tap(e, why, settleMs: settleMs, waitFor: waitFor)
            if let changed { if changed(r) { quiet = 0; return r } } else if r.screenChanged == true || r.fresh { quiet = 0; return r }
            // Slow to show: one more read before counting it as a tap that did nothing.
            // Allow the transition to outlive the native tree cache (150 ms).
            if fixedSteps { try await Task.sleep(for: .milliseconds(350)) }
            let again = try await look("再看一眼（\(why)）")
            if let changed, changed(again) { quiet = 0; return again }
            if changed == nil, again.fresh { quiet = 0; return again }
            if fixedSteps {
                guard !recoveredInput else {
                    throw PublishFailure(reason: "点「\(e.label)」没有反应：重连点按后仍未到达预期页面")
                }
                recoveredInput = true
                record.write("restart-input", "点「\(e.label)」后复读仍未到达预期页面，只重连点按")
                do { try await driver.recoverInput() }
                catch { throw PublishFailure(reason: "点按连接没有恢复：\(error)", preserveScreen: true) }
                var after = try await look("重连点按后读屏")
                if changed?(after) ?? after.fresh { return after }
                func signature(_ r: ScreenRead) -> String { r.elements.map { "\($0.role) \($0.label) \($0.frame)" }.joined(separator: "|") }
                for _ in 0..<3 {
                    try await Task.sleep(for: .milliseconds(500))
                    let next = try await look("再点之前确认页面不再变（\(why)）")
                    if changed?(next) ?? next.fresh { return next }
                    if signature(next) == signature(after) { break }
                    after = next
                }
                continue
            }
            quiet += 1
            if quiet >= 2 {
                if restarted {
                    throw PublishFailure(reason: "点「\(e.label)」没有反应：\(Dev.model) 上的点按没有生效（已重建过一次连接）")
                }
                await rebuild("连续两次点按没有反应")
                try await look("重建连接后读屏")
            }
        }
        throw PublishFailure(reason: "点「\(lastLabel)」没有达到预期：\(why)")
    }

    /// Pastes `text` into a field (Poki's paste typing taps it first) and checks what the field reads afterwards.
    @discardableResult
    func paste(_ text: String, into field: ScreenElement, what: String) async throws -> ScreenRead {
        guard screen.element(field.number) != nil else {
            throw PublishFailure(reason: "找不到\(what)输入框")
        }
        let r = try await act("填\(what)", [.paste(text, into: field.number), .settle(ms: 2500)])
        // "may have been delivered; the actions after it were not sent" is not a failure: the field is read back.
        if r.did.first?.outcome == .notSent || r.errors.contains(where: { $0.contains("was not sent") || $0.contains("nothing was pasted") }) {
            record.write("paste-problem", r.problem ?? "Poki 没有执行")
            throw PublishFailure(reason: "\(what)没能填进去")
        }
        // The field as Poki read it back; long text comes back cut at 190 characters.
        if let back = r.typedReadBack, !back.isEmpty {
            let head = String(text.prefix(12)).trimmingCharacters(in: .whitespacesAndNewlines)
            let flat = { (s: String) in s.replacingOccurrences(of: "\n", with: "").replacingOccurrences(of: " ", with: "") }
            if !head.isEmpty, !flat(back).contains(flat(head)) {
                throw PublishFailure(reason: "\(what)填进去后读回来和稿子不一致")
            }
        }
        return r
    }

    // MARK: Prompts

    @discardableResult
    func answerPrompts(_ why: String, open: Bool = true) async throws -> ScreenRead {
        for _ in 0..<3 {
            if let no = screen.first(ScreenLabels.declinePaste, roles: ["Button"]) {
                try await tap(no, "不允许粘贴（\(why)）", settleMs: 2500)
                continue
            }
            if ScreenLabels.openAppAsked(screen) {
                let answer = open ? ScreenLabels.openApp : ScreenLabels.cancel
                if let b = screen.first(answer, roles: ["Button"]) {
                    try await tap(b, (open ? "打开 App" : "不打开") + "（\(why)）", settleMs: open ? 6000 : 2500)
                    continue
                }
            }
            break
        }
        return screen
    }

    private func rebuild(_ why: String) async {
        record.write("restart", "rebuilding Poki's connection: \(why)")
        restarted = true
        quiet = 0
        if driver is PokiDriver, DeviceSetup.shared.isSupported {
            if DiskImage.shared.isReady {
                let mounted = await DiskImage.shared.ensureMounted(again: true)
                record.write("ddi", DiskImage.shared.mountNote + (mounted ? "" : "（未挂上）"))
            } else {
                record.write("ddi", "开发者磁盘映像不在这台设备上：重连不等下载，直接重连")
            }
        }
        await driver.restart()
    }
}
