import Combine
import UIKit

@MainActor
final class PublisherRunner: ObservableObject {
    enum State: Equatable {
        case idle
        case working(String)
        case problem(String)
    }

    @Published private(set) var state: State = .idle
    /// The last outcome, e.g. 「18:20 朋友圈：试运行：已填好，停在发布前，未发布」.
    @Published private(set) var lastResult: String?
    /// Between start() and stop().
    @Published private(set) var isOn = false

    /// Called with true before a job and false after it: the host keeps OneFlow running while WeChat or 小红书 is in
    /// front (silent audio, as Poki's KeepAlive does). The runner itself only asks iOS for background time.
    var keepRunning: ((Bool) -> Void)?
    #if PUBFLOW_TESTING
    var publishesForReal: (() -> Bool)?
    #endif
    /// 当场发: who is logged in to the platform is read off the screen before anything is filled in, and this decides
    /// whether the post may go out as that account (nil: it may; a failure: it stops there, nothing is switched).
    var accountGate: ((_ platform: String, _ found: AccountCheck.Account) -> PublishFailure?)?
    /// What a check of the accounts found (AccountCheck): logged in or not per platform ("mo", "xhs"), and the accounts as
    /// `GET worker` gives them (`accounts`).
    var onAccounts: (([String: Bool], [String: [String: Any]]) -> Void)?

    #if PUBFLOW_TESTING
    static let fakeDone = "试运行（模拟）"
    static func dryDone(_ platform: String) -> String {
        platform == "mo" ? "试运行完成：\(Dev.model) 上已填好，停在发表前，没有发出" : "试运行完成：\(Dev.model) 上已填好，停在发布前，没有发出"
    }
    #endif
    /// What the phone shows when the Post button was tapped and the post seen to go.
    static func posted(_ platform: String) -> String {
        platform == "mo" ? "已发布：\(Dev.model) 上已点发表，「我 → 朋友圈」里已看到这条发出" : "已发布：\(Dev.model) 上已点发布，填写页已关闭"
    }
    /// The platforms an iPad takes, in the order they run.
    static let platforms = ["mo", "xhs"]
    /// How long to wait for a poke before looking for a due job again.
    static let pollSeconds: Double = 30
    /// While it cannot take jobs (locked, sideways, another app in front): how often it looks again, and how long that
    /// lasts before the standby page and the phones are told.
    static let notReadyPoll: Double = 2
    static let notReadyGrace: Double = 5

    private let jobs: PublisherJobs
    private let driver: DeviceDriver
    /// What a run says when it was stopped (the 发布机's words by default; 当场发 says its own).
    var stoppedMessage = "发布机停下了，这条没有发"
    /// While the on-device publisher (当场发) has the screen, the loop takes no job.
    var paused: (() -> Bool)?
    /// Why it waits for its standby page (an iPhone off it, PublisherMode), said to the phones as `attention`; nil when it
    /// does not.
    var offStandby: (() -> String?)?
    private var loop: Task<Void, Never>?
    private var poked = false
    private var session: ScriptSession?
    /// The phones asked to look at the accounts again (重新检查), or 当发布机 just started: done when no job is in hand.
    private var checkWanted = true
    /// What keeps the runner from taking jobs (sideways, locked), as told to phones in `attention`.
    private var waitingFor: String?

    init(jobs: PublisherJobs, driver: DeviceDriver) {
        self.jobs = jobs
        self.driver = driver
    }

    func start() {
        guard !isOn else { return poke() }
        isOn = true
        // A loop still finishing its job after stop() ends first: never two runs on the screen at once.
        let previous = loop
        loop = Task { [weak self] in
            await previous?.value
            await self?.run()
        }
    }

    /// Stops after the step in progress: the job in hand leaves the app without saving and is reported failed.
    func stop() {
        isOn = false
        session?.cancelled = true
        poked = true
    }

    /// 当场发: this one job, on this device, now (no loop, no polling). Returns when every platform of it has been reported.
    func runOnce(_ job: PublisherJob) async {
        guard !isOn else { return }
        isOn = true
        poked = false
        await work(job)
        isOn = false
        if case .working = state { state = .idle }
    }

    /// A new job came in.
    func poke() { poked = true }

    func requestCheck(saved: Bool = false) {
        checkWanted = true
        savedWanted = savedWanted || saved
        poke()
    }

    private var savedWanted = false

    /// 去登录 from a phone: the app is opened once no job is in hand, and left in front for the person to log in on the
    /// iPad; back in OneFlow, the accounts are read again (PublisherMode).
    func requestLogin(_ platform: String) {
        loginWanted = platform
        poke()
    }

    private var loginWanted: String?

    /// 切换 from a phone (XHSSwitch): one at a time, run once no job is in hand; no job is taken until it is over.
    struct SwitchAsk: Equatable {
        let id: String; let platform: String; let name: String; let number: String?
        /// When the phone asked (as the server or iCloud says it; now, on this Wi-Fi network).
        var asked = Date()
        var waited: TimeInterval { Date().timeIntervalSince(asked) }
    }
    private var switchWanted: SwitchAsk?
    /// How a switch goes, for the phones: (id, "running" / "done" / "failed", what it is doing or why it stopped).
    var onSwitch: ((String, String, String) -> Void)?

    func requestSwitch(_ ask: SwitchAsk) {
        switchWanted = ask
        poke()
    }

    // MARK: The loop

    private func dropStaleSwitch() {
        guard let ask = switchWanted, ask.waited >= XHSSwitch.ttl else { return }
        switchWanted = nil
        let why = XHSSwitch.voided
        onSwitch?(ask.id, "failed", why)
        lastResult = "\(Self.clock()) 小红书切到「\(ask.name)」的请求\(why)"
    }

    private func run() async {
        var notReadySince: Date?
        while isOn {
            dropStaleSwitch()
            if paused?() == true {
                await nap(Self.notReadyPoll)
                continue
            }
            if let wait = notReady() {
                // A moment away is not reported: a launch reads not active for a moment, and so does a pulled-down
                // notification. Looked at again every few seconds, and at once when OneFlow comes back (PublisherMode
                // pokes), so the line goes away as soon as it no longer holds.
                let since = notReadySince ?? Date()
                notReadySince = since
                if Date().timeIntervalSince(since) >= Self.notReadyGrace {
                    waitingFor = wait
                    state = .problem(wait)
                    jobs.attention = wait
                }
                await nap(Self.notReadyPoll)
                continue
            }
            notReadySince = nil
            if let was = waitingFor {
                waitingFor = nil
                if jobs.attention == was { jobs.attention = nil }
                if state == .problem(was) { state = .idle }
            }
            guard let job = jobs.claimNext() else {
                if let ask = switchWanted {
                    switchWanted = nil
                    await switchAccount(ask)
                    continue
                }
                if let platform = loginWanted {
                    loginWanted = nil
                    await openForLogin(platform)
                    continue
                }
                if checkWanted {
                    checkWanted = false
                    let saved = savedWanted
                    savedWanted = false
                    await checkAccounts(saved: saved)
                    continue
                }
                await nap(Self.pollSeconds)
                continue
            }
            await work(job)
        }
        jobs.busy = false
        if waitingFor != nil, jobs.attention == waitingFor { jobs.attention = nil }
        waitingFor = nil
        state = .idle
    }

    /// What keeps the runner from taking a job now, said for the phone; nil when it can.
    private func notReady() -> String? {
        if let off = offStandby?() { return off }
        if !Self.upright { return PublishFailure.sideways.reason }
        if UIApplication.shared.applicationState != .active {
            if PublisherHost.shared.loginPending { return "正在 \(Dev.model) 上登录：登录完成后回到 OneFlow，会接着领稿" }
            return "\(Dev.model) 锁屏了，或 OneFlow 不在前台：解锁并回到 OneFlow 后会接着领"
        }
        return nil
    }

    /// The window's screen is taller than wide (touches land wrong when the iPad lies sideways: Poki does no rotation).
    static var upright: Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let bounds = (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.screen.bounds else { return true }
        return bounds.height >= bounds.width
    }

    private func nap(_ seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        while !poked, isOn, Date() < end {
            try? await Task.sleep(for: .milliseconds(500))
        }
        poked = false
    }

    // MARK: The accounts

    /// Reads who is logged in to WeChat and 小红书 here (AccountCheck) and hands it on; every platform ends with an answer.
    private func checkAccounts(saved: Bool = false) async {
        if Self.fake {
            let why = ["state": "unknown", "why": "模拟运行，没有读取账号", "checked": Date().timeIntervalSince1970] as [String: Any]
            #if DEBUG
            // `-pfFakeXHS 示例甲,示例乙`: a pretend 小红书 in use (the first) with its 切换账号 list, for a simulator run of 切换.
            let args = ProcessInfo.processInfo.arguments
            if let i = args.firstIndex(of: "-pfFakeXHS"), i + 1 < args.count {
                let names = args[i + 1].split(separator: ",").map(String.init)
                let list = names.enumerated().map { ["name": $1, "number": $0 == 0 ? "demo_photo" : "demo_photo_\($0)"] }
                lastAccounts = ["mo": why, "xhs": ["state": "in", "name": names[0], "number": "demo_photo", "saved": list,
                                                   "checked": Date().timeIntervalSince1970]]
                lastLogins = ["xhs": true]
                onAccounts?(lastLogins, lastAccounts)
                lastResult = "\(Self.clock()) 模拟检查账号：" + (saved ? "读了小红书的切换账号列表" : "没进小红书的切换账号页")
                return
            }
            #endif
            onAccounts?([:], ["mo": why, "xhs": why])
            return
        }
        keepRunning?(true)
        defer { keepRunning?(false) }
        state = .working("正在检查账号")
        let record = RunRecord(job: "accounts-" + String(Int(Date().timeIntervalSince1970)), platform: "check")
        let session = ScriptSession(driver: driver, record: record, progress: { [weak self] line in
            guard let self, self.isOn else { throw PublishStopped() }
            self.state = .working(line)
        })
        self.session = session
        defer { self.session = nil }
        let found = await AccountCheck(s: session).run(saved: saved)
        var logins: [String: Bool] = [:]
        for (k, a) in found where a.state != .unknown { logins[k] = a.state == .in }
        record.write("accounts", found.map { "\($0.key): \($0.value.state.rawValue)" }.sorted().joined(separator: ", "))
        lastLogins = logins
        lastAccounts = found.mapValues(\.json)
        onAccounts?(logins, lastAccounts)
        if case .working = state { state = .idle }
    }

    /// Switches 小红书 to an account kept in its 切换账号 list (XHSSwitch), then hands on the accounts as read afterwards. Jobs
    /// wait meanwhile (the loop takes none: the phones see it busy), and it stops after `XHSSwitch.limit`.
    private func switchAccount(_ ask: SwitchAsk) async {
        jobs.busy = true
        keepRunning?(true)
        defer {
            jobs.busy = false
            keepRunning?(false)
            if case .working = state { state = .idle }
        }
        #if DEBUG
        if Self.fake {
            for line in ["正在打开小红书", "在打开小红书设置", "正在切到「\(ask.name)」", "在核对账号"] {
                onSwitch?(ask.id, "running", line)
                state = .working(line)
                try? await Task.sleep(for: .seconds(2))
            }
            onSwitch?(ask.id, "done", "已切到「\(ask.name)」")
            return
        }
        #endif
        let started = Date()
        let record = RunRecord(job: "switch-" + ask.id, platform: ask.platform)
        let session = ScriptSession(driver: driver, record: record, progress: { [weak self] line in
            guard let self, self.isOn else { throw PublishStopped() }
            if Date().timeIntervalSince(started) > XHSSwitch.limit {
                throw PublishFailure(reason: "超过 \(Int(XHSSwitch.limit / 60)) 分钟没切完，停在：\(line)")
            }
            self.state = .working(line)
            self.onSwitch?(ask.id, "running", line)
        })
        self.session = session
        defer { self.session = nil }
        onSwitch?(ask.id, "running", "正在打开小红书")
        do {
            let account = try await XHSSwitch(s: session).run(to: ask.name, number: ask.number)
            record.write("switched", account.shown ?? ask.name)
            if let list = account.saved { XHSSwitch.Kept.keep(list) }
            mergeAccount(ask.platform, account)
            onSwitch?(ask.id, "done", "已切到「\(account.name ?? ask.name)」")
            lastResult = "\(Self.clock()) 小红书已切到「\(account.name ?? ask.name)」"
        } catch let f as PublishFailure {
            record.write("switch-failed", f.reason)
            onSwitch?(ask.id, "failed", f.reason)
            lastResult = "\(Self.clock()) 小红书没切成：\(f.reason)"
        } catch {
            record.write("switch-failed", "\(error)")
            onSwitch?(ask.id, "failed", isOn ? "没切成，可以再试一次" : stoppedMessage)
        }
        try? await session.backToOneFlow()
    }

    /// One platform's account read again (a switch), put in with the others as they were.
    private var lastAccounts: [String: [String: Any]] = [:]
    private var lastLogins: [String: Bool] = [:]
    private func mergeAccount(_ platform: String, _ a: AccountCheck.Account) {
        var j = a.json
        if a.saved == nil, let old = lastAccounts[platform]?["saved"] { j["saved"] = old }
        // The same account read again without its avatar (the cut failed this time): the one read before stays.
        if a.photo == nil, a.number != nil, lastAccounts[platform]?["number"] as? String == a.number,
           let old = lastAccounts[platform]?["photo"] { j["photo"] = old }
        lastAccounts[platform] = j
        lastLogins[platform] = a.state == .in
        onAccounts?(lastLogins, lastAccounts)
    }

    /// Opens WeChat or 小红书 here for the person to log in (by its bundle id: iOS asks nothing), and leaves it in front.
    private func openForLogin(_ platform: String) async {
        let name = platform == "mo" ? "微信" : "小红书"
        let bundle = platform == "mo" ? ScreenLabels.weChatBundle : ScreenLabels.xhsBundle
        let record = RunRecord(job: "login-" + String(Int(Date().timeIntervalSince1970)), platform: platform)
        let session = ScriptSession(driver: driver, record: record, progress: { _ in })
        state = .working("请在 \(Dev.model) 上登录\(name)")
        do {
            try await session.launch(bundle, "打开\(name)（登录）")
            try await session.answerPrompts("打开\(name)（登录）")
        } catch {
            record.write("login-open-failed", "\(error)")
        }
        lastResult = "\(Self.clock()) 已打开\(name)，请在 \(Dev.model) 上登录"
    }

    // MARK: One job

    private func work(_ job: PublisherJob) async {
        if let refusal = job.manifest.refusal {
            for platform in job.manifest.platforms.keys {
                _ = jobs.report(job.id, platform: platform, state: "failed", message: refusal.message)
            }
            return
        }
        jobs.busy = true
        keepRunning?(true)
        let app = UIApplication.shared
        var background = UIBackgroundTaskIdentifier.invalid
        background = app.beginBackgroundTask(withName: "oneflow-publisher") {
            app.endBackgroundTask(background)
            background = .invalid
        }
        defer {
            jobs.busy = false
            keepRunning?(false)
            if background != .invalid { app.endBackgroundTask(background) }
        }
        // Platforms an iPad does not take go back at once.
        for platform in job.manifest.platforms.keys.sorted() where !Self.platforms.contains(platform) {
            _ = jobs.report(job.id, platform: platform, state: "failed", message: "\(Dev.model) 上只能发朋友圈和小红书")
        }
        interruptedMessage = nil
        for platform in Self.platforms where job.manifest.platforms[platform] != nil {
            if !isOn {
                _ = jobs.report(job.id, platform: platform, state: "failed", message: stoppedMessage)
                continue
            }
            if let why = interruptedMessage {
                _ = jobs.report(job.id, platform: platform, state: "failed", message: "前面被打断了，这条没有发：" + why)
                continue
            }
            let more = await runPlatform(job, platform)
            // After an interruption nobody is pulled back to OneFlow: the copies are removed at the next run.
            if interruptedMessage == nil { await removeCopies() }
            if !more { break }
        }
    }

    /// Set when a platform of the job stopped because the person went to another app and did not come back.
    private var interruptedMessage: String?

    /// The photos this run saved into the library are deleted again (a person's phone is not left with copies of their
    /// own photos). A leftover from a run that was cut off goes too.
    private func removeCopies() async {
        guard !PublishAlbum.made.isEmpty else { return }
        let record = RunRecord(job: "cleanup-" + String(Int(Date().timeIntervalSince1970)), platform: "album")
        let quiet = ScriptSession(driver: driver, record: record, progress: { _ in })
        quiet.pausesWhenInterrupted = false
        if !Self.fake { try? await quiet.backToOneFlow() }
        if let problem = await PublishAlbum.removeCopies(session: quiet) { record.write("copies-left", problem) }
    }

    /// One platform of a job. False: the job was taken back; nothing more may be done for it.
    private func runPlatform(_ job: PublisherJob, _ platform: String) async -> Bool {
        let name = platform == "mo" ? "朋友圈" : "小红书"
        guard jobs.report(job.id, platform: platform, state: "running", message: "开始\(name)") else { return false }
        state = .working("\(name)：开始")
        let record = RunRecord(job: job.id, platform: platform)
        var takenBack = false
        let say: (String) throws -> Void = { [weak self] line in
            guard let self, self.isOn else { throw PublishStopped() }
            self.state = .working("\(name)：\(line)")
            guard self.jobs.report(job.id, platform: platform, state: "running", message: line) else {
                takenBack = true
                throw PublishStopped()
            }
        }
        let album = platform == "xhs" && job.manifest.platforms["xhs"]?.album != nil
        let useModel = ["xhs", "mo"].contains(platform) && !PhoneAgent.fixedStepsChosen && !album
        let fixedSteps = ["mo", "xhs"].contains(platform) && !useModel
        let sessionDriver: DeviceDriver
        if let poki = driver as? PokiDriver, useModel || fixedSteps {
            sessionDriver = poki.with(mode: useModel ? .agent : .elementsOnly)
        } else {
            sessionDriver = driver
        }
        let session = ScriptSession(driver: sessionDriver, record: record, fixedSteps: fixedSteps, progress: say)
        self.session = session
        defer { self.session = nil }
        #if PUBFLOW_TESTING
        session.dryRun = job.manifest.dry
        if FakePhone.enabled { record.write("假手机计数（开始）", FakePhone.shared.countsLine) }
        defer { if FakePhone.enabled { record.write("假手机计数（结束）", FakePhone.shared.countsLine) } }
        #endif
        // Where the run's pictures went: each is in the record as 「截图 …」 with why.
        defer {
            record.write("截图合计", "\(session.screenshotsTaken) 张，共 \(Int(session.screenshotTime / .milliseconds(1))) ms；\(useModel ? "模型的读屏另带图" : "读屏不带图")")
        }
        var touchedApps = false
        do {
            if useModel, PhoneAgent.sharingBlocked { throw PublishFailure(reason: PhoneAgent.sharingMessage) }
            if useModel { session.modelService = ModelConsent.current }
            guard Self.upright else { throw PublishFailure.sideways }
            let p = job.manifest.platforms[platform]
            let limit = platform == "mo" ? 9 : 18
            let count = min(p?.count ?? job.manifest.images.count, job.manifest.images.count, limit)
            guard count > 0 else { throw PublishFailure(reason: "这条没有图片") }

            #if PUBFLOW_TESTING
            if Self.fake {
                try await PublishAlbum.fill(job: job, platform: platform, count: count, progress: say)
                try say("模拟填写中")
                #if DEBUG
                if UserDefaults.standard.bool(forKey: "pfFakeInterrupt") {
                    // The person goes to another app part-way and comes back: the run waits and goes on.
                    let hold = UserDefaults.standard.double(forKey: "pfFakeInterruptSeconds")
                    let fake = ScriptSession(driver: FakeInterruptDriver(awayAt: 6, awayFor: hold > 0 ? hold : 14), record: record, progress: say)
                    try await fake.look("模拟读屏")
                    for step in 1...8 {
                        try say("模拟填写中（\(step)/8）")
                        try await fake.act("模拟第 \(step) 步", [.settle(ms: 500)])
                        try await Task.sleep(for: .seconds(3))
                    }
                    finish(job, platform, name, state: "done", message: Self.fakeDone + "（中途切走过 \(fake.pauses) 次，已接着发）")
                    return true
                }
                #endif
                try await Task.sleep(for: .seconds(2))
                finish(job, platform, name, state: "done", message: Self.fakeDone)
                return true
            }
            #endif

            // Before anything: the screen can be read and is not locked.
            try await session.look("开始前读屏")
            var accountNote = ""
            let oneTrip = !useModel && platform == "xhs" && accountGate != nil
            var saved: [String]? = oneTrip ? try await PublishAlbum.fill(job: job, platform: platform, count: count, directRecents: true, progress: say) : nil
            if let gate = accountGate, !useModel {
                let app = platform == "mo" ? "微信" : "小红书"
                try say("正在确认\(app)登的是哪个号")
                touchedApps = true
                let found = await AccountCheck(s: session).read(platform, stay: oneTrip)
                record.write("account", "\(found.state.rawValue) \(found.name ?? "-") \(found.number ?? "-")")
                if let failure = gate(platform, found) { throw failure }
                if found.state == .in, let who = found.shown {
                    accountNote = "；账号：\(who)"
                    try say("将用\(app)现在登录的号发布：\(who)")
                }
            }
            if saved == nil { saved = try await PublishAlbum.fill(job: job, platform: platform, count: count, directRecents: true, progress: say) }
            touchedApps = true
            #if PUBFLOW_TESTING
            session.mayPost = publishesForReal?() == true && !job.manifest.dry
            #else
            session.mayPost = true
            #endif
            let outcome: PostOutcome
            let privately = job.manifest.platforms[platform]?.visibility == "private" || !session.mayPost
            let live = try PublishAlbum.items(for: job, platform: platform, count: count).map { $0.video != nil }
            if useModel {
                // As a 发布机 the phone chose this device for the account it is on: any account here is the one.
                let gate = accountGate ?? { _, _ in nil }
                let filled: PostOutcome
                do {
                    filled = try await PhoneAgent(s: session, gate: gate).run(job: job, platform: platform, count: count, live: live, privately: privately,
                                                                              saved: saved ?? [])
                } catch let failure as PublishFailure {
                    throw failure
                } catch is PublishStopped {
                    throw PublishStopped()
                } catch {
                    throw PublishFailure(reason: error.localizedDescription)
                }
                outcome = try await postFilled(filled, session: session, platform: platform, text: MomentsScript.text(job.manifest), say: say)
            } else if platform == "mo" {
                outcome = try await MomentsScript(s: session).run(job: job, count: count, privately: privately, saved: saved ?? [], live: live,
                                                                  place: job.manifest.place)
            } else {
                outcome = try await XHSLiveScript(s: session).run(job: job, count: count, saved: saved ?? [], live: live, privately: privately)
            }
            switch outcome {
            #if PUBFLOW_TESTING
            case .stoppedBefore(let button):
                record.write("result", "stopped before \"\(button)\" without tapping it")
                var tidy = ""
                if job.manifest.dry {
                    tidy = await leaveDryRun(session, platform) ? "；已收尾，没留草稿" : "；收尾时没能退出发布页，\(name)里可能还开着这一单"
                } else {
                    try? await session.backToOneFlow()
                }
                finish(job, platform, name, state: job.manifest.dry ? "done" : "needs_user", message: Self.dryDone(platform) + session.topicsNote + accountNote + tidy)
            #else
            case .stoppedBefore:
                throw PublishFailure(reason: "未能确认发布，这条没有发出")
            #endif
            case .posted(let button):
                record.write("result", platform == "mo" ? "tapped \"\(button)\" once; the post showed as sent in the album" : "tapped \"\(button)\" once; the page closed")
                try? await session.backToOneFlow()
                finish(job, platform, name, state: "done", message: Self.posted(platform) + session.topicsNote + accountNote)
            }
            jobs.attention = nil
            return true
        } catch let failure as PublishFailure where failure.uncertain || session.didPost {
            // The Post button was tapped and the outcome could not be told: nothing is cleaned up or retried, and it is
            // not said to be sendable again.
            let message = failure.uncertain ? failure.reason
                : "点了发布之后出了问题（\(failure.reason)），没能确认发出去了：请先去\(name)里看一下，确认没发出再重发"
            record.write("uncertain", message)
            try? await session.backToOneFlow()
            finish(job, platform, name, state: "failed", message: message)
            jobs.attention = message
            return true
        } catch let failure as PublishFailure where failure.interrupted {
            // Nothing is cleaned up and nobody is brought back from the app they are in.
            record.write("failed", failure.reason)
            let message = Self.clause(failure.reason) + "。\(name)里可能留着填到一半的页面，这条没有发出，可以重发"
            interruptedMessage = failure.reason
            finish(job, platform, name, state: "failed", message: message)
            jobs.attention = failure.reason
            return true
        } catch let failure as PublishFailure {
            record.write("failed", failure.reason)
            var tidy = Tidy.untouched
            if failure.preserveScreen {
                try? await session.backToOneFlow()
            } else {
                tidy = await cleanUp(session, platform, touchedApps)
            }
            // Tidied: what became of the app, then what to do next when there is more to it than 重发 (the model's own
            // failures: its connection, its login).
            let message = failure.preserveScreen ? failure.recoveryMessage ?? Self.clause(failure.reason) + "。这条没有发出，可以重发"
                : Self.plain(failure.reason, platform, tidy) + (failure.recoveryMessage.map { "。" + $0 } ?? "")
            finish(job, platform, name, state: "failed", message: message)
            if failure.needsOwner { jobs.attention = failure.reason }
            return true
        } catch where session.didPost {
            let message = "点了发布之后出了问题，没能确认发出去了：请先去\(name)里看一下，确认没发出再重发"
            record.write("uncertain", "\(error)")
            try? await session.backToOneFlow()
            finish(job, platform, name, state: "failed", message: message)
            jobs.attention = message
            return takenBack ? false : true
        } catch {
            // Stopped (PublishStopped), or taken back (a report answered false: nothing more is reported for it).
            let stopped = error is PublishStopped || error is CancellationError || !isOn
            record.write(stopped ? "stopped" : "failed", takenBack ? "taken back" : "\(error)")
            let tidy = await cleanUp(session, platform, touchedApps)
            if takenBack {
                lastResult = "\(Self.clock()) \(name)：任务被收回，已停下"
                state = .idle
                return false
            }
            finish(job, platform, name, state: "failed", message: stopped ? stoppedMessage : Self.plain("出错了", platform, tidy))
            return true
        }
    }

    /// A reason without its closing mark, so a sentence can follow it (a reason ending in 。 read 「…。。这条没有发出」).
    static func clause(_ reason: String) -> String {
        var r = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = r.last, "。.！!；;，,".contains(last) { r.removeLast() }
        return r
    }

    /// What tidying up after a failure came to, as read afterwards (`cleanUp`).
    enum Tidy: Equatable {
        /// No app was opened, or the screen was kept for the person.
        case untouched
        /// The app was seen out of the post, nothing kept.
        case left
        /// Still on that page of the post (nothing saved).
        case stuck(String)
        /// Could not be seen (why).
        case unseen(String)
    }

    static func plain(_ reason: String, _ platform: String = "mo", _ tidy: Tidy = .left) -> String {
        var r = reason
        for (label, words) in [("Visible To", "谁可以看"), ("Post privately", "发表"), ("Choose from Photos", "从手机相册选择"), ("Recents", "最近项目"),
                               ("Publish notes", "发布笔记"), ("Save draft", "存草稿"), ("Live Photos", "实况")] {
            r = r.replacingOccurrences(of: label, with: words)
        }
        r = clause(r)
        if r.contains("可以重发") { return r }
        let app = platform == "mo" ? "微信" : "小红书"
        let kept = platform == "mo" ? "没有保存" : "没有存草稿"
        switch tidy {
        case .untouched: return r + "。这条没有发出，可以重发"
        case .left: return r + "。\(Dev.model) 上的\(app)已退出、\(kept)，这条没有发出，可以重发"
        case .stuck(let page): return r + "。收尾时没能退出：\(Dev.model) 上的\(app)还停在\(page)（\(kept)）。这条没有发出，可以重发"
        case .unseen(let why): return r + "。收尾时没能确认\(Dev.model) 上的\(app)退出了（\(why)）。这条没有发出，可以重发"
        }
    }

    private func finish(_ job: PublisherJob, _ platform: String, _ name: String, state: String, message: String) {
        _ = jobs.report(job.id, platform: platform, state: state, message: message)
        lastResult = "\(Self.clock()) \(name)：\(message)"
        self.state = state == "failed" ? .problem(message) : .idle
    }

    /// A real post the model filled: its finish_task has checked the whole page (PhoneAgent.finish) and stopped before
    /// Post. The one tap on Post is the fixed steps' own (ScriptSession.post: once, only when this device posts for real,
    /// the element from the latest read), and the page then has to close as it does for them.
    private func postFilled(_ filled: PostOutcome, session: ScriptSession, platform: String, text: String,
                            say: (String) throws -> Void) async throws -> PostOutcome {
        guard case .stoppedBefore = filled else { return filled }
        #if PUBFLOW_TESTING
        guard session.mayPost else { return filled }
        #endif
        let moments = platform == "mo"
        let labels = moments ? ScreenLabels.weChatPost + ["私密发表", "Post privately"] : ScreenLabels.xhsPost
        let r = try await session.look("点发布前再读一次", full: true)
        guard let button = r.elements.first(where: { e in
            e.role == "Button" && labels.contains { ScreenRead.normal($0) == ScreenRead.normal(e.label) }
        }) else {
            throw PublishFailure(reason: "填好了，但再看一眼时发布按钮不在了，没有点", preserveScreen: true)
        }
        try say("正在点「\(button.label)」")
        let tapped = Date()
        try await session.post(button, "点「\(button.label)」")
        if moments { try await MomentsScript(s: session).confirmPosted(text: text, since: tapped) } else { try await XHSLiveScript(s: session).confirmPosted() }
        return .posted(button.label)
    }

    /// The device reading elements only, as the fixed steps do: the way out after a run reads no picture at each step either
    /// (a step that needs one takes it, `ScriptSession.tapText`).
    private var elementsOnly: DeviceDriver { (driver as? PokiDriver)?.with(mode: .elementsOnly) ?? driver }

    #if PUBFLOW_TESTING
    /// A 试运行 stopped before Post: the screen kept (dry-stopped.jpg; a dry job's pictures are test pictures), the page
    /// left without saving a draft (the same way out as after a failure, from a fresh read: the model's loop reads past
    /// the session), the screen kept again (dry-left.jpg), and back to OneFlow. True when the post page is gone.
    private func leaveDryRun(_ session: ScriptSession, _ platform: String) async -> Bool {
        guard !Self.fake else { return true }
        let record = session.record
        // The filled page itself is 发布前.png / 发表前.png (the fixed steps back out before this); this is where tidying starts.
        if let shot = await driver.screenshot() { record.keep(shot, "dry-before-tidy.jpg") }
        let quiet = ScriptSession(driver: elementsOnly, record: record, progress: { _ in })
        quiet.pausesWhenInterrupted = false
        _ = try? await quiet.look("试运行收尾读屏")
        _ = try? await quiet.answerPrompts("试运行收尾", open: false)
        var stuck: String?
        if platform == "mo" {
            try? await MomentsScript(s: quiet).leave()
        } else if case .stuck(let page)? = try? await XHSLiveScript(s: quiet).leave() {
            stuck = page
        }
        let after = try? await quiet.look("收尾之后读屏")
        if let shot = await driver.screenshot() { record.keep(shot, "dry-left.jpg") }
        let open = stuck != nil || (after.map { platform == "mo" ? PhoneAgent.isMomentsComposer($0) : ScreenLabels.xhsOnPostPage($0) } ?? true)
        record.write("试运行收尾", stuck.map { "还停在\($0)" } ?? (open ? "发布页还开着" : "已退出发布页，没存草稿"))
        try? await quiet.backToOneFlow()
        return !open
    }
    #endif

    /// After a failure or a stop: leave the app without keeping anything, and come back to OneFlow. Best effort; what it came
    /// to is read, not assumed.
    private func cleanUp(_ session: ScriptSession, _ platform: String, _ touchedApps: Bool) async -> Tidy {
        guard touchedApps, !Self.fake else { return .untouched }
        let quiet = ScriptSession(driver: elementsOnly, record: session.record, progress: { _ in })
        quiet.pausesWhenInterrupted = false
        // An iOS question left up (「要打开小红书吗」) is answered no first: never left on the screen.
        _ = try? await quiet.look("收尾读屏")
        _ = try? await quiet.answerPrompts("收尾", open: false)
        var tidy = Tidy.unseen("读不到屏幕")
        #if PUBFLOW_TESTING
        let keep = UserDefaults.standard.bool(forKey: "pfTestNoLeave")
        #else
        let keep = false
        #endif
        if keep {
            quiet.record.write("收尾", "测试：不退出")
            if let r = try? await quiet.look("收尾：不退出") {
                tidy = platform == "mo" ? (PhoneAgent.isMomentsComposer(r) ? .stuck("发表页") : .left)
                    : (XHSLiveScript.notePage(r).map(Tidy.stuck) ?? .left)
            }
        } else if platform == "mo" {
            try? await MomentsScript(s: quiet).leave()
            if let r = try? await quiet.look("收尾之后读屏") { tidy = PhoneAgent.isMomentsComposer(r) ? .stuck("发表页") : .left }
        } else if let left = try? await XHSLiveScript(s: quiet).leave() {
            switch left {
            case .out: tidy = .left
            case .stuck(let page): tidy = .stuck(page)
            case .unseen(let why): tidy = .unseen(why)
            }
        }
        quiet.record.write("收尾结果", "\(tidy)")
        try? await quiet.backToOneFlow()
        return tidy
    }

    static func clock() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: Date())
    }

    static var fake: Bool {
        #if DEBUG
        return UserDefaults.standard.bool(forKey: "pfRunnerFake")
        #else
        return false
        #endif
    }
}
