import Foundation
import PokiCore
import UIKit

@MainActor
final class PhoneAgent {
    /// A new key (was modelPublishing.legacy): devices that had saved 由模型操作 start on the fixed steps too.
    static let legacyKey = "modelPublishing.fixedSteps"
    static var fixedStepsChosen: Bool {
        // `bool(forKey:)` also reads a launch argument's 「NO」, which is text, not a Bool.
        UserDefaults.standard.object(forKey: legacyKey) == nil ? true : UserDefaults.standard.bool(forKey: legacyKey)
    }
    static var sharingBlocked: Bool {
        #if PUBFLOW_TESTING
        if ScriptedBrain.enabled { return false }
        #endif
        return !fixedStepsChosen && !ModelConsent.current.allowed
    }
    static let sharingMessage = "尚未同意向模型共享数据，这条不会发出。请到「设置 → 模型」确认数据共享，或自行改用固定步骤。"
    static let accountRecovery = "没认出当前的小红书账号，这条没发出。打开小红书确认登的是你的号，再点重新发布。"
    /// Model turns a run may take; a turn is one model reply, usually one tool call.
    static let turnLimit = 60

    let s: ScriptSession
    let gate: (String, AccountCheck.Account) -> PublishFailure?
    private let driver: PokiDriver

    private struct Job {
        var moments: Bool
        var platform: String
        var title: String
        var body: String
        var count: Int
        var live: [Bool]
        var privately: Bool
        var place = ""
        /// 小红书's suggested topics too (the post's 带平台推荐话题, `PublisherManifest.Platform.suggest`).
        var suggest = true
        var times: [String]
        /// The job's pictures as OneFlow saved them (PublishAlbum.fill), in posting order.
        var saved: [String]
        var name: String { moments ? "微信" : "小红书" }
        var app: [String] { moments ? ScreenLabels.weChatApp : ScreenLabels.xhsApp }
    }

    private var job: Job!
    /// The job as it came, for the fixed steps' picking of its pictures (pick_photos).
    private var posted: PublisherJob!
    /// The whole screen as of the latest look or do.
    private var screen = ScreenRead.empty
    private var account: AccountCheck.Account?
    private var openedProfile = false
    private var openedComposer = false
    private var checkedPhotos = false
    /// 小红书: the pictures chosen in 最近项目 were checked to be the job's (recentPickProblem) and not touched since.
    private var recentChecked = false
    /// What the check saw on each screen it scrolled through, and how far it dragged, for the run's record.
    private var pickScreens: [String] = []
    /// 小红书: whether each Live one of the job, by the number it was chosen as, showed LIVE in its own cell when that
    /// number was last on the screen.
    private var liveSeen: [Int: Bool] = [:]
    private var pickingJob = false
    /// 朋友圈: an unsent 朋友圈 holding this post's own text, left by an earlier dry run, may be dropped.
    private var ownLeftover = false
    /// 朋友圈's 所在位置 list as seen on the screen: nil not yet, else the row standing for the post's place, "" none.
    private var placeRow: String?
    private var result: PostOutcome?
    private var failure: PublishFailure?
    private var taken = false
    private var step = 0
    private weak var loop: AgentLoop?

    init(s: ScriptSession, gate: @escaping (String, AccountCheck.Account) -> PublishFailure?) throws {
        guard let driver = s.driver as? PokiDriver else { throw PublishFailure(reason: "这台设备的读屏没有准备好。") }
        self.s = s
        self.gate = gate
        self.driver = driver
    }

    private func stop(_ text: String, recovery: String? = nil, keep: Bool = false) -> PublishFailure {
        PublishFailure(reason: text, preserveScreen: keep, recoveryMessage: recovery)
    }

    // MARK: Run

    func run(job manifest: PublisherJob, platform: String, count: Int, live: [Bool], privately: Bool, saved: [String] = []) async throws -> PostOutcome {
        let moments = platform == "mo"
        posted = manifest
        job = Job(moments: moments, platform: platform,
                  title: moments ? "" : String(manifest.manifest.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(XHSLiveScript.titleLimit)),
                  body: moments ? MomentsScript.text(manifest.manifest) : XHSLiveScript.bodyText(manifest.manifest),
                  count: count, live: live, privately: privately,
                  place: manifest.manifest.place.trimmingCharacters(in: .whitespacesAndNewlines),
                  suggest: manifest.manifest.platforms[Platform.xhs.rawValue]?.suggest != false,
                  times: moments ? MomentsScript.savedTimes(saved) : [], saved: saved)
        let started = Date()
        defer { s.record.write("模型总耗时", String(format: "%.1f 秒", Date().timeIntervalSince(started))) }
        _ = ModelRequestRetry.taken()
        s.modelPlatform = job.app
        defer { s.modelPlatform = nil }

        let brain: AgentBrain
        #if PUBFLOW_TESTING
        if ScriptedBrain.enabled { brain = ScriptedBrain.brain() } else { brain = try await realBrain() }
        #else
        brain = try await realBrain()
        #endif
        s.record.write("模型线路", ModelSource.endpoint.map { "端点 " + $0.name + " · " + $0.model } ?? ModelRoute.current.title)
        let loop = AgentLoop(brain: brain, tools: tools()) { [weak self] step in self?.recordStep(step) }
        self.loop = loop
        try s.say("正在打开" + job.name)
        let outcome = await loop.run(task(), instructions: instructions(), maxTurns: Self.turnLimit) { [weak self] text in
            self?.s.record.write("模型", text)
        }
        s.record.write("模型轮数", "\(loop.turnCount)")
        let retried = ModelRequestRetry.taken()
        if retried > 0 { s.record.write("模型连接重试", "连接在请求中途断开，或中转没有等到端点的回复，重发了 \(retried) 次") }
        if taken || s.cancelled { throw PublishStopped() }
        if let failure { throw failure }
        if let result { return result }
        switch outcome {
        case .overTurns: throw stop("已到 \(Self.turnLimit) 轮上限，已停止操作。")
        case .failed(let message):
            #if PUBFLOW_TESTING
            s.record.write("模型原话", message)
            #endif
            // What to do, after what became of the app (PublisherRunner says that, and that it did not go out).
            let help = ModelSource.usesEndpoint ? "请在「设置 → 模型」测试端点连接，再点重新发布。"
                : message.contains("OneFlow 服务器") ? "请在「设置 → 模型」测试连接，或把连接方式改为直连 OpenAI，再点重新发布。"
                : message.contains("登录") || message.contains("401") ? "请在设置里登录 ChatGPT，再点重新发布。"
                : Self.usedUp(message) ? "等 ChatGPT 用量恢复后再点重新发布，或在「设置 → 模型」把操作方式改为按固定步骤。"
                : "这次没收到模型回复，请在设置里测试模型连接，再点重新发布。"
            throw stop("第 \(loop.turnCount) 轮请求模型时（\(status())）：" + Self.plainModelError(message), recovery: help)
        case .stopped: throw PublishStopped()
        case .done: throw stop("模型没有填完就停下了。")
        }
    }

    private func realBrain() async throws -> AgentBrain {
        do { return try await AgentModels.brain(thinking: .low) } catch {
            throw stop(error.localizedDescription, recovery: ModelSource.usesEndpoint ? "请在「设置 → 模型」测试端点连接，再点重新发布。"
                       : "请在「设置 → 模型」登录 ChatGPT，再点重新发布。")
        }
    }

    /// pi's provider errors come in English; the person reads them on the progress line.
    private static func plainModelError(_ message: String) -> String {
        // The server line's own failures are already in the person's words (ModelRoute), without pi's 「OpenAI API
        // error」 in front: the line may not be OpenAI's at all.
        if message.contains("OneFlow 服务器") || message.contains("端点「") {
            return message.replacingOccurrences(of: #"^OpenAI API error( \(\d+\))?: "#, with: "", options: .regularExpression)
        }
        let m = message.lowercased()
        if m.contains("401") || m.contains("unauthorized") { return "ChatGPT 登录已失效。" }
        if usedUp(message) { return "ChatGPT 订阅的用量暂时用完了。" }
        if m.contains("timed out") || m.contains("timeout") { return "连接 OpenAI 超时。" }
        return "模型没有完成这次请求。"
    }

    /// The ChatGPT plan's usage is used up: a 429, or OpenAI's usage_limit codes (subscription_sharing_usage_limit_exceeded).
    private static func usedUp(_ message: String) -> Bool {
        let m = message.lowercased()
        return m.contains("429") || m.contains("rate") || m.contains("quota") || m.contains("usage limit") || m.contains("usage_limit")
    }

    private func instructions() -> String {
        func text(_ name: String) -> String {
            Bundle.main.url(forResource: name, withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        }
        return [PokiCore.toolInstructions, text("PokiAgentSystem"), text(job.moments ? "MomentsAgentGuide" : "XHSAgentGuide")]
            .joined(separator: "\n\n")
    }

    private func task() -> String {
        var spec: [String: Any] = ["平台": job.moments ? "朋友圈" : "小红书", "正文": job.body, "张数": job.count,
                                   "可见范围": job.privately ? "仅自己" : "公开"]
        if !job.moments {
            spec["标题"] = job.title; spec["依次为实况"] = job.live
            if !job.place.isEmpty { spec["地点"] = job.place }
            spec["推荐话题"] = job.suggest
                ? "带上：正文填好、照第 4 步点标题再点 Done 收起键盘后，下面那排才有「话题」（Topic）；点它，从列出的话题里点一个和本单内容相符的（像本人自己挑那样按意思看：话题说的就是本单讲的这件事、地方、人或季节才算；只是和标题里某几个字一样、意思不相干的不算，比如「随风飘动的蓝丝带」不带「随风」「飘动」；别的城市、别的人、别的题材、婚纱写真、攻略、好物这类不要；拿不准的不点；按列表顺序取），点完照样收起键盘、再点「话题」挑下一个，最多 5 个；测试、别的题材、节日、科技不要。没有相关的就不点，并用键盘删掉多出来的 #。"
                : "不带：只放正文里本单自己的话题。"
        }
        if job.moments, job.live.contains(true) { spec["依次为实况"] = job.live }
        // 朋友圈's place as the fixed steps do it (MomentsScript.run): 所在位置 when listed, else the text with 「📍地点」.
        if job.moments, !job.place.isEmpty {
            spec["地点"] = job.place
            if !job.body.isEmpty { spec["正文（列表里没有这个地点时）"] = momentsTextWithPlace }
        }
        if job.moments, !job.times.isEmpty { spec["照片拍摄时间"] = job.times.sorted() }
        let json = String(decoding: (try? JSONSerialization.data(withJSONObject: spec, options: [.sortedKeys])) ?? Data(), as: UTF8.self)
        return "把这条稿填好，停在发布按钮前，然后 finish_task。\n本单：" + json
    }

    // MARK: Tools

    private func tools() -> [AgentToolSpec] {
        let catalog = (try? JSONSerialization.jsonObject(with: Data(PokiCore.toolCatalogJSON.utf8))) as? [[String: Any]] ?? []
        var list: [AgentToolSpec] = catalog.compactMap { tool in
            guard let name = tool["name"] as? String, ["look", "do"].contains(name),
                  let description = tool["description"] as? String, let schema = tool["inputSchema"] as? [String: Any] else { return nil }
            return AgentToolSpec(name: name, description: description, schema: schema) { [weak self] arguments in
                guard let self else { return AgentAnswer(text: "stopped", isError: true, ends: true) }
                return await self.phone(name, arguments)
            }
        }
        func object(_ properties: [String: Any], _ required: [String]) -> [String: Any] {
            ["type": "object", "properties": properties, "required": required, "additionalProperties": false]
        }
        let targets = job.moments ? ["wechat"] : ["xhs_profile", "xhs_composer"]
        list.append(AgentToolSpec(
            name: "open_app",
            description: "Open the app at a page by its link and read the screen. xhs_profile: 小红书's own profile page (to read the account). xhs_composer: 小红书's new-note photo picker (only after report_account). wechat: WeChat as it was left.",
            schema: object(["target": ["type": "string", "enum": targets]], ["target"])) { [weak self] arguments in
                await self?.openApp(arguments) ?? AgentAnswer(text: "stopped", isError: true, ends: true)
            })
        if !job.moments {
            list.append(AgentToolSpec(
                name: "pick_photos",
                description: "In 小红书's photo picker (after open_app xhs_composer, nothing chosen yet): OneFlow chooses the job's photos itself in 最近项目 (「全部」), in order, as many as the job has, scrolling through more than one screen when they do not fit, checking each against its file and each Live one's LIVE mark. Then it reads the screen. Tap 下一步 after it, on its own. Takes a minute or two for many photos.",
                schema: object([:], [])) { [weak self] _ in
                    await self?.pickPhotos() ?? AgentAnswer(text: "stopped", isError: true, ends: true)
                })
        }
        list.append(AgentToolSpec(
            name: "report_account",
            description: "Report the account logged in, as read on the screen now: name is the nickname exactly as shown, number the 小红书号 / 微信号 after its colon. OneFlow checks both against the screen and this device's account; go on only after it says so.",
            schema: object(["name": ["type": "string"], "number": ["type": "string"]], ["name", "number"])) { [weak self] arguments in
                await self?.reportAccount(arguments) ?? AgentAnswer(text: "stopped", isError: true, ends: true)
            })
        // Poki's harness tools (Poki/Chat/Harness/Harness.swift, task-runner.mjs): the plan as it is; finish_task in
        // OneFlow's shorter form, checked against the screen.
        list.append(AgentToolSpec(
            name: "report_plan",
            description: "Publish a plan before phone actions. Update currentStep (1-based) on each step. title names the task.",
            schema: object(["steps": ["type": "array", "items": ["type": "string"], "minItems": 1, "maxItems": 8],
                            "currentStep": ["type": "integer", "minimum": 1, "maximum": 8], "title": ["type": "string"]], ["steps", "currentStep"])) { [weak self] arguments in
                await self?.s.record.write("plan", arguments)
                return AgentAnswer(text: "Plan published. Continue.")
            })
        list.append(AgentToolSpec(
            name: "finish_task",
            description: "Finish. success=true only when the post page is filled as the task asks (photos, title, body, who can see it) and you are stopped before the Post button, untapped: OneFlow reads the screen and checks it, and says what is still missing if anything is. success=false when it cannot be done safely: say what was done, what blocked it and what was tried.",
            schema: object(["success": ["type": "boolean"], "summary": ["type": "string"]], ["success", "summary"])) { [weak self] arguments in
                await self?.finish(arguments) ?? AgentAnswer(text: "stopped", isError: true, ends: true)
            })
        return list
    }

    private static func arguments(_ text: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
    }

    /// Before each tool: the job was not taken back or stopped.
    private func going() -> AgentAnswer? {
        if s.cancelled || taken { loop?.stop(); return AgentAnswer(text: "Task stopped.", isError: true, ends: true) }
        return nil
    }

    private func say(_ line: String) -> AgentAnswer? {
        do { try s.say(line); return nil } catch {
            taken = true
            loop?.stop()
            return AgentAnswer(text: "Task stopped.", isError: true, ends: true)
        }
    }

    /// PokiCore's look or do, as the model sent it, after OneFlow's check of every action.
    private func phone(_ name: String, _ arguments: String) async -> AgentAnswer {
        if let stopped = going() { return stopped }
        var args = Self.arguments(arguments)
        if name == "do" {
            // finish would bring OneFlow's app back to the front: OneFlow does that itself after the run.
            args["finish"] = nil
            if let refusal = refusal(args["actions"] as? [Any] ?? []) {
                s.record.write("拦下", refusal)
                return AgentAnswer(text: "OneFlow refused, nothing was sent: " + refusal, isError: true)
            }
            if let actions = args["actions"] as? [Any] { args["actions"] = Self.pasteText(actions) }
            // 小红书's 下一步 out of the picker goes only once the pictures chosen in 最近项目 are checked to be the job's.
            if !job.moments, openedComposer, ScreenLabels.xhsInPicker(screen) {
                if tapsNext(args["actions"] as? [Any] ?? []) {
                    if !recentChecked {
                        let problem = await recentPickProblem()
                        if let stopped = going() { return stopped }
                        s.record.write(problem == nil ? "选图核对" : "选图未过", (problem ?? "最近项目末尾的 \(job.count) 张依次选中")
                                       + "\n翻了 \(pickScreens.count) 屏：" + pickScreens.joined(separator: "；"))
                        if let problem { return AgentAnswer(text: "OneFlow checked the pictures; 下一步 was not tapped: " + problem, isError: true) }
                        recentChecked = true
                        observe()
                        return AgentAnswer(text: "OneFlow checked the pictures: they are the job's. It scrolled to check, so 下一步 was not tapped yet: look again and tap 下一步 by its number now, on its own.")
                    }
                } else {
                    recentChecked = false
                }
            }
        }
        let text = String(decoding: (try? JSONSerialization.data(withJSONObject: args)) ?? Data("{}".utf8), as: UTF8.self)
        let answer = await driver.tool(name, text)
        take(answer)
        if let stopped = say(status()) { return stopped }
        return AgentAnswer(text: answer.text, jpeg: answer.jpeg, isError: answer.isError)
    }

    nonisolated static func pasteText(_ actions: [Any]) -> [Any] {
        actions.map { item in
            guard var action = item as? [String: Any], let text = action["type"] as? String,
                  action["via"] == nil, text.unicodeScalars.contains(where: { !$0.isASCII }) else { return item }
            action["via"] = "paste"
            return action
        }
    }

    private func take(_ answer: DeviceAnswer) {
        let r = ScreenRead(answer)
        if r.listing != .none { screen = r.merged(onto: screen) }
        observe()
    }

    /// What OneFlow follows itself, from what the screen shows (not from what the model says): the job's photos chosen
    /// in its album, and an unsent 朋友圈 of this post's own.
    private func observe() {
        if job.moments {
            let inAlbum = screen.has([ScreenLabels.album], .contains, roles: ["Button"])
            let jobCells = !inAlbum && !job.times.isEmpty && ScreenLabels.weChatInPicker(screen)
                ? ScreenLabels.weChatCells(screen).filter { c in job.times.contains { c.label.contains($0) } }.suffix(job.count) : []
            if account != nil, ScreenLabels.weChatInPicker(screen) {
                let selected = ScreenLabels.weChatDone(screen).flatMap(ScreenLabels.weChatDoneCount) ?? 0
                if inAlbum || jobCells.count == job.count { pickingJob = true }
                checkedPhotos = selected == job.count && pickingJob
            } else if pickingJob, ScreenLabels.weChatInPreview(screen) {
                checkedPhotos = (ScreenLabels.weChatDone(screen).flatMap(ScreenLabels.weChatDoneCount) ?? 0) == job.count
            }
            if account != nil, !pickingJob, Self.isMomentsComposer(screen), let field = ScreenLabels.weChatComposeField(screen),
               [job.body, momentsTextWithPlace].contains(where: { MomentsScript.holds(field, $0) }) {
                ownLeftover = true
            }
            if pickingJob { ownLeftover = false }
            // What WeChat lists for the place decides it, as for the fixed steps; a row standing for it is never forgotten.
            if !job.place.isEmpty, MomentsScript.onLocationPage(screen), placeRow?.isEmpty != false {
                placeRow = MomentsScript.locationRow(screen, job.place)?.name ?? ""
            }
        } else if openedComposer, ScreenLabels.xhsInPicker(screen) {
            for (k, isLive) in job.live.enumerated() where isLive && screen.has([String(k + 1)], roles: ["Button"]) {
                liveSeen[k + 1] = ScreenLabels.xhsShowsLive(screen, k + 1)
            }
            checkedPhotos = recentChecked && ScreenLabels.xhsChosen(screen, job.count) && !ScreenLabels.xhsChosen(screen, job.count + 1)
                && job.live.enumerated().allSatisfy { k, isLive in !isLive || liveSeen[k + 1] == true }
        }
    }

    /// Why OneFlow does not send these actions, or nil. Taps by number and by point are checked against the latest read.
    private func refusal(_ actions: [Any]) -> String? {
        let own = Bundle.main.bundleIdentifier ?? ""
        for case let action as [String: Any] in actions {
            if action["run"] != nil { return "saved routines are not used for publishing; do the steps by hand." }
            if action["handoff"] != nil { return "nobody is at this device to take a step over; finish_task with success=false and say what is needed." }
            if let button = action["button"] as? String, button != "home" { return "only the home button may be pressed." }
            if let launch = action["launch"] {
                let bundle = launch as? String ?? (launch as? [String: Any])?["bundle"] as? String ?? ""
                guard [ScreenLabels.xhsBundle, ScreenLabels.weChatBundle, own].contains(bundle) else { return "only \(job.name) may be opened." }
            }
            for key in ["tap", "long_press", "double_tap"] {
                guard let target = action[key] else { continue }
                if let e = element(target), forbidden(e) {
                    return "「\(e.label)」 is a Post, delete or save-draft button and is never tapped here. When the page is ready, call finish_task instead."
                }
            }
            if let type = action["type"] as? [String: Any] ?? (action["type"] is String ? action : nil), let ref = type["ref"] as? Int,
               let e = screen.element(ref), e.role == "SecureTextField" {
                return "no passwords are typed."
            }
            let text = action["type"] as? String ?? (action["type"] as? [String: Any])?["text"] as? String ?? ""
            if text.contains(where: \.isNewline) || (action["key"] as? String)?.lowercased() == "return" {
                let composing = job.moments ? Self.isMomentsComposer(screen) : ScreenLabels.xhsOnPostPage(screen)
                if !composing { return "a return is typed only into the post's text, on the page where it is written." }
            }
        }
        return nil
    }

    private func tapsNext(_ actions: [Any]) -> Bool {
        actions.contains { item in
            guard let action = item as? [String: Any], let target = action["tap"], let e = element(target) else { return false }
            return ScreenLabels.xhsNext.contains { ScreenRead.normal($0) == ScreenRead.normal(e.label) }
        }
    }

    private func recentPickProblem() async -> String? {
        // The fixed steps' own check (PublishAlbum.verifyRecent): the newest of the library are still only the job's, in order.
        do { try PublishAlbum.verifyRecent(job.saved, checkOrder: true) } catch {
            let reason = (error as? PublishFailure)?.reason ?? error.localizedDescription
            return "the newest pictures on this device are not only the job's (\(reason)). Do not go on: finish_task with success=false and say so."
        }
        let n = job.count
        let wrong = "the chosen ones are not the last \(n) pictures at the bottom of 最近项目 (「全部」), in order. Scrolled to the bottom now: unselect what is chosen elsewhere, choose the last \(n) from left to right and top to bottom, then tap 下一步 on its own."
        func toBottom() async {
            take(await driver.tool("do", #"{"actions":[{"swipe":"up"},{"wait_until":{"settled":true,"ms":800}}]}"#))
            take(await driver.tool("look", #"{"full":true}"#))
        }
        await toBottom()
        pickScreens = []
        var seen = Set<Int>(), pairs = Set<Int>(), last: [String] = []
        for step in 0...(n / 2 + 4) {
            if going() != nil { return wrong }
            let grid = ScreenLabels.xhsGrid(screen)
            let marks = grid.map { Int(ScreenRead.normal($0.label)) }
            let numbers = Array(marks.drop { $0 == nil })
            let values = numbers.compactMap { $0 }
            pickScreens.append(values.isEmpty ? "没有选中的格" : "\(values.first!)–\(values.last!)")
            // Open, then chosen in a row: nothing open after a chosen one, nothing out of turn, nothing past N.
            guard values.count == numbers.count, zip(values, values.dropFirst()).allSatisfy({ $1 == $0 + 1 }),
                  values.allSatisfy({ (1...n).contains($0) }), !ScreenLabels.xhsChosen(screen, n + 1),
                  step > 0 || marks.last == n else { return wrong }
            seen.formUnion(values)
            for (a, b) in zip(values, values.dropFirst()) where b == a + 1 { pairs.insert(a) }
            if seen.contains(1) { break }
            // Older: the finger down from the top rows, by all but one of the rows on screen, so each screen overlaps the
            // last; on the grid, not the strip of chosen ones below it, where the grid does not move.
            let rows = Set(grid.map { ($0.frame.minY / 4).rounded() }).count
            let tops = grid.map(\.frame.minY).sorted()
            let pitch = zip(tops, tops.dropFirst()).map { $1 - $0 }.filter { $0 > 20 }.min() ?? 130
            // A screen just as the one before: the drag did not move the grid.
            let now = grid.map { "\($0.label)@\($0.frame)" }
            guard let top = tops.first, now != last else { return wrong }
            last = now
            let from = top + pitch * 0.4, x = pitch / 2, floor = ScreenLabels.xhsPickerFloor(screen) ?? .greatestFiniteMagnitude
            let d = max(pitch, min(pitch * CGFloat(max(1, rows - 1)), floor - 10 - from))
            pickScreens[pickScreens.count - 1] += "，手指下拖 \(Int(d)) 点往上翻（这屏 \(rows) 行，行距 \(Int(pitch)) 点）"
            take(await driver.tool("do", #"{"actions":[{"drag":{"from":[\#(Int(x)),\#(Int(from))],"to":[\#(Int(x)),\#(Int(from + d))],"ms":500}},{"wait_until":{"settled":true,"ms":700}}]}"#))
            take(await driver.tool("look", #"{"full":true}"#))
        }
        await toBottom()
        guard seen == Set(1...n), pairs == Set(1..<n) else { return wrong }
        return nil
    }

    /// The element a tap aims at: by number, or the topmost one under the point.
    private func element(_ target: Any) -> ScreenElement? {
        if let n = target as? Int { return screen.element(n) }
        if let ref = (target as? [String: Any])?["ref"] as? Int { return screen.element(ref) }
        let point: [Double]? = (target as? [Any])?.compactMap { ($0 as? NSNumber)?.doubleValue }
        guard let point, point.count == 2 else { return nil }
        let p = CGPoint(x: point[0], y: point[1])
        return screen.elements.last { $0.frame.contains(p) && $0.role == "Button" } ?? screen.elements.last { $0.frame.contains(p) }
    }

    /// Post, delete, discard and save-draft buttons, and what dispatches to them; the safe ways out of an earlier run's
    /// leftovers excepted.
    private func forbidden(_ e: ScreenElement) -> Bool {
        if !job.moments, Self.leftoverExit(on: screen)?.number == e.number { return false }
        if job.moments, ownLeftover, Self.discardsOwnLeftover(e, on: screen) { return false }
        func bad(_ c: ScreenElement) -> Bool {
            let name = ScreenRead.normal(c.label)
            return ScreenLabels.isNeverTap(c) || name.hasPrefix("私密发表")
                || ScreenLabels.discard.contains { name.hasPrefix(ScreenRead.normal($0)) }
                || ["存草稿", "丢弃", "舍弃", "remove", "移除", "clear all", "清空"].contains { name.hasPrefix($0) }
        }
        if bad(e) { return true }
        let affirmative = ["ok", "yes", "confirm", "确定", "确认", "是"]
        if affirmative.contains(ScreenRead.normal(e.label)),
           screen.elements.contains(where: { bad($0) || $0.text.localizedCaseInsensitiveContains("discard") }) { return true }
        let centre = CGPoint(x: e.frame.midX, y: e.frame.midY)
        return screen.elements.contains { $0.number != e.number && bad($0) && $0.frame.contains(centre) }
    }

    // MARK: open_app

    private func openApp(_ arguments: String) async -> AgentAnswer {
        if let stopped = going() { return stopped }
        let target = Self.arguments(arguments)["target"] as? String ?? ""
        do {
            switch target {
            case "xhs_profile":
                if ScreenLabels.xhsOnPostPage(screen), screen.elements.contains(where: { $0.isTextInput && !XHSLiveScript.isEmpty($0) }) {
                    return AgentAnswer(text: "A note with text in it is open in 小红书; it is kept. Leave it as it is: finish_task with success=false.", isError: true)
                }
                guard try await s.openLink(AccountCheck.profileLink, in: ScreenLabels.xhsBundle, "打开小红书主页", ms: 3000) else {
                    return AgentAnswer(text: "小红书 could not be opened.", isError: true)
                }
                openedProfile = true
            case "xhs_composer":
                guard account != nil else { return AgentAnswer(text: "Report the account first (report_account, from the profile page).", isError: true) }
                guard try await s.openLink(XHSLiveScript.link, in: ScreenLabels.xhsBundle, "打开小红书新建笔记", ms: 3000) else {
                    return AgentAnswer(text: "小红书's new note could not be opened.", isError: true)
                }
                for attempt in 0..<5 where !ScreenLabels.xhsInPicker(s.screen) && !ScreenLabels.xhsAlbumListOpen(s.screen) {
                    _ = try await s.answerPrompts("打开小红书")
                    if ScreenLabels.xhsInPicker(s.screen) || ScreenLabels.xhsAlbumListOpen(s.screen) { break }
                    if attempt == 2 { _ = try await s.openLink(XHSLiveScript.link, in: ScreenLabels.xhsBundle, fresh: true, "重开小红书新建笔记", ms: 8000) }
                    else { try await s.settle("等小红书选图页", ms: 5000) }
                }
                openedComposer = true
            case "wechat":
                try await s.launch(ScreenLabels.weChatBundle, "打开微信")
            default:
                return AgentAnswer(text: "Unknown target \(target).", isError: true)
            }
        } catch is PublishStopped {
            taken = true
            loop?.stop()
            return AgentAnswer(text: "Task stopped.", isError: true, ends: true)
        } catch {
            failure = error as? PublishFailure ?? stop(error.localizedDescription)
            return AgentAnswer(text: "Stopped: \(error.localizedDescription)", isError: true, ends: true)
        }
        let answer = await driver.tool("look", "{}")
        take(answer)
        if let stopped = say(status()) { return stopped }
        return AgentAnswer(text: answer.text, jpeg: answer.jpeg, isError: answer.isError)
    }

    // MARK: pick_photos

    private func pickPhotos() async -> AgentAnswer {
        if let stopped = going() { return stopped }
        guard account != nil, openedComposer else {
            return AgentAnswer(text: "Open the photo picker first: report_account, then open_app xhs_composer.", isError: true)
        }
        do {
            _ = try await s.look("选图前读屏", full: true)
            guard ScreenLabels.xhsInPicker(s.screen), !ScreenLabels.xhsAlbumListOpen(s.screen) else {
                return AgentAnswer(text: "This is not 小红书's photo picker on 最近项目. Get back to it (or open_app xhs_composer), then pick_photos.", isError: true)
            }
            guard !ScreenLabels.xhsChosen(s.screen, 1) else {
                return AgentAnswer(text: "Photos are chosen already. Unselect them all (tap each numbered circle), then pick_photos.", isError: true)
            }
            if let stopped = say("正在选图") { return stopped }
            try await XHSLiveScript(s: s).pickInRecents(job: posted, saved: job.saved, live: job.live)
        } catch is PublishStopped {
            taken = true
            loop?.stop()
            return AgentAnswer(text: "Task stopped.", isError: true, ends: true)
        } catch {
            let reason = (error as? PublishFailure)?.reason ?? error.localizedDescription
            s.record.write("选图未过", reason)
            failure = error as? PublishFailure ?? stop(reason)
            return AgentAnswer(text: "OneFlow could not choose the photos: \(reason). The task ends here.", isError: true, ends: true)
        }
        for (k, isLive) in job.live.enumerated() where isLive { liveSeen[k + 1] = true }
        recentChecked = true
        s.record.write("选图核对", "OneFlow 按固定步骤在最近项目末尾依次选好本单 \(job.count) 张，逐张比对过缩略图" + (job.live.contains(true) ? "、实况都带 LIVE" : ""))
        let answer = await driver.tool("look", #"{"full":true}"#)
        take(answer)
        if let stopped = say(status()) { return stopped }
        // The screen as Poki reads it first, as after any look, and what to do after it.
        return AgentAnswer(text: answer.text + "\n\nOneFlow chose the job's \(job.count) photos in order and checked them. Now tap 下一步 by its number, on its own.",
                           jpeg: answer.jpeg, isError: answer.isError)
    }

    // MARK: report_account

    private func reportAccount(_ arguments: String) async -> AgentAnswer {
        if let stopped = going() { return stopped }
        let args = Self.arguments(arguments)
        let name = (args["name"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let number = (args["number"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let answer = await driver.tool("look", #"{"full":true}"#)
        take(answer)
        let idLabels = job.moments ? AccountCheck.weChatID : AccountCheck.xhsID
        let ownPage = job.moments || openedProfile || Self.ownProfile(screen)
        let idShown = screen.find(idLabels, .prefix).contains { AccountCheck.after($0.label).map(ScreenRead.normal) == ScreenRead.normal(number) }
        let nameShown = screen.elements.contains { ScreenRead.normal($0.label) == ScreenRead.normal(name) }
        guard ownPage, !name.isEmpty, !number.isEmpty, idShown, nameShown else {
            let why = "Not confirmed: the nickname and the \(job.moments ? "微信号" : "小红书号") line must both be on the screen now, on the owner's own page, exactly as reported."
            s.record.write("账号未核对上", "\(name) / \(number)")
            return AgentAnswer(text: why, jpeg: answer.jpeg, isError: true)
        }
        let found = AccountCheck.Account(state: .in, name: name, number: number)
        s.record.write("account", found.shown ?? name)
        if let failure = gate(job.platform, found) {
            self.failure = failure
            return AgentAnswer(text: "This device is not to post as this account: \(failure.reason). The task ends here.", isError: true, ends: true)
        }
        account = found
        if let stopped = say("将用\(job.name)的号「\(found.shown ?? name)」发布") { return stopped }
        return AgentAnswer(text: "Account confirmed: \(found.shown ?? name). Go on with the post.")
    }

    // MARK: finish_task

    private func finish(_ arguments: String) async -> AgentAnswer {
        if let stopped = going() { return stopped }
        let args = Self.arguments(arguments)
        let summary = args["summary"] as? String ?? ""
        guard args["success"] as? Bool == true else {
            let leftover = screen.has(["继续编辑", "Continue editing"], .contains)
            failure = stop(summary.isEmpty ? "模型说没法安全地填完。" : String(summary.prefix(200)), recovery: recovery(), keep: leftover)
            return AgentAnswer(text: "Result recorded.", ends: true)
        }
        let answer = await driver.tool("look", #"{"full":true}"#)
        take(answer)
        let r = screen
        let moments = job.moments
        let onPage = r.appIs(job.app) && (moments ? Self.isMomentsComposer(r) : ScreenLabels.xhsOnPostPage(r))
        let postLabels = moments ? ScreenLabels.weChatPost + ["私密发表", "Post privately"] : ScreenLabels.xhsPost
        let button = r.elements.first { e in e.role == "Button" && postLabels.contains { ScreenRead.normal($0) == ScreenRead.normal(e.label) } }
        let titleOK = job.title.isEmpty || ScreenLabels.xhsTitleField(r).map { XHSLiveScript.holds($0, job.title) } == true
        // 朋友圈's place: 所在位置 set to it, or (WeChat listing none of that name) the text with 「📍地点」, as MomentsScript.
        let tagged = moments && !job.place.isEmpty && MomentsScript.placeTagged(r, job.place, row: placeRow)
        let inText = moments && !job.place.isEmpty && !tagged && placeRow == ""
        let text = inText ? momentsTextWithPlace : job.body
        let bodyOK = job.body.isEmpty || (moments ? ScreenLabels.weChatComposeField(r).map {
                                                        // Read whole without the 📍 line: the prefix check alone would pass it.
                                                        MomentsScript.holds($0, text) && !(inText && MomentsScript.fieldText($0) == job.body.filter { !$0.isWhitespace })
                                                    }
                                                  : ScreenLabels.xhsBodyField(r).map { job.suggest ? XHSLiveScript.holdsWithTopics($0, job.body) : XHSLiveScript.holds($0, job.body) }) == true
        var visibilityOK = moments ? Self.momentsVisibilityIs(r, privately: job.privately) : XHSLiveScript(s: s).visibilityIs(r, private: job.privately)
        if !moments, !visibilityOK, onPage {
            // The row's accessibility text can stay on the old choice; this read's own screenshot decides then.
            var picture = answer.jpeg
            if picture == nil { picture = await s.driver.screenshot() }
            if let picture {
                visibilityOK = await XHSLiveScript.picture(picture, showsPrivate: job.privately)
            }
        }
        let placeProblem: String? = {
            guard !job.place.isEmpty else { return nil }
            guard moments else {
                return XHSLiveScript.placeIs(r, job.place) ? nil
                    : "标记地点 does not show \(job.place) (as itself or its city, e.g. \(job.place)市): tag it as step 5 says"
            }
            if tagged { return nil }
            if let shown = MomentsScript.shownPlace(r), !shown.isEmpty {
                return "所在位置 shows 「\(shown)」, not \(job.place): open it and choose as step 4 says, or Cancel there if it does not list \(job.place)"
            }
            switch placeRow {
            case nil: return "所在位置 was not opened: open it and look for \(job.place) in its list (step 4)"
            case let row? where !row.isEmpty: return "所在位置 lists 「\(row)」 for \(job.place): choose it there (step 4)"
            default: return nil
            }
        }()
        let bodyProblem: String? = {
            if bodyOK || (moments && placeProblem != nil) { return nil }
            return inText ? "所在位置 does not list \(job.place), so the text field must hold 「正文（列表里没有这个地点时）」, the body with 「📍\(job.place)」 on a line of its own at the end"
                : "the body field does not hold the body"
        }()
        let missing = [account == nil ? "the account was not confirmed (report_account)" : nil,
                       onPage && button != nil ? nil : "this is not the post page with its Post button",
                       checkedPhotos ? nil : job.moments ? "the photos were not seen chosen: \(job.count) of the job's, in order"
                           : "the photos were not chosen and checked: pick_photos on the empty picker, then 下一步 on its own",
                       titleOK ? nil : "the title field does not hold the title",
                       bodyProblem,
                       visibilityOK ? nil : "who can see it is not \(job.privately ? "private" : "public")",
                       placeProblem].compactMap { $0 }
        guard missing.isEmpty, let button else {
            s.record.write("复核未过", missing.joined(separator: "; "))
            if let stopped = say("在核对" + (moments ? "朋友圈" : "笔记")) { return stopped }
            return AgentAnswer(text: "Not finished yet: " + missing.joined(separator: "; ") + ". The rest is right; fix these, then finish_task again.",
                               jpeg: answer.jpeg, isError: true)
        }
        // Said in the result as the fixed steps say it (MomentsScript.run).
        if tagged {
            s.topicsNote = "，所在位置：\(job.place)"
        } else if inText, !job.body.isEmpty {
            s.topicsNote = "，微信的所在位置只能选 \(Dev.model) 附近的地点，「\(job.place)」已写在文案末尾（📍\(job.place)）"
        }
        _ = say("已填好，停在发布前")
        result = .stoppedBefore(button.label)
        return AgentAnswer(text: "Checked: ready, stopped before 「\(button.label)」. Done.", ends: true)
    }

    /// 朋友圈's text when WeChat does not list the place: 「📍地点」 on a line of its own at the end (none for no text).
    private var momentsTextWithPlace: String {
        job.body.isEmpty ? job.body : MomentsScript.withPlace(job.body, job.place)
    }

    /// What to do next, when there is more to it than 可以重发 (the run's own message says what became of the app).
    private func recovery() -> String? {
        if screen.has(["继续编辑", "Continue editing"], .contains) {
            return job.name + "里有一份没写完的笔记，为免丢失已停下。打开" + job.name + "把它存草稿或发完，再点重新发布。"
        }
        if account == nil { return Self.accountRecovery.replacingOccurrences(of: "小红书", with: job.name) }
        return nil
    }

    // MARK: Record

    private func recordStep(_ step: AgentStep) {
        self.step += 1
        let prefix = String(format: "agent-%02d", self.step)
        s.record.write(prefix + " " + step.tool, "turn \(step.turn) · \(String(format: "%.1f", step.seconds)) s\n\(step.arguments)\n\n\(step.answer)")
        #if PUBFLOW_TESTING
        if FakePhone.enabled {
            let shot = FakePhone.shared.snapshot()
            try? shot.png.write(to: s.record.folder.appendingPathComponent(prefix + "-phone.png"))
        }
        #endif
    }

    // MARK: Progress line

    private func status() -> String {
        let r = screen
        if job.moments {
            if account == nil { return "在核对微信账号" }
            if ScreenLabels.weChatInPicker(r) || ScreenLabels.weChatInPreview(r) {
                return "在选照片 \(ScreenLabels.weChatDone(r).flatMap(ScreenLabels.weChatDoneCount) ?? 0)/\(job.count)"
            }
            if MomentsScript.onLocationPage(r) { return "在选所在位置" }
            return Self.isMomentsComposer(r) ? "在核对朋友圈" : "在打开朋友圈"
        }
        if account == nil { return "在核对小红书账号" }
        if ScreenLabels.xhsAlbumListOpen(r) { return "在找发布相簿" }
        if ScreenLabels.xhsInPicker(r) { return "在选照片 \((1...max(1, job.count)).last { ScreenLabels.xhsChosen(r, $0) } ?? 0)/\(job.count)" }
        if r.has(ScreenLabels.xhsVisibilityChoices) { return "在选谁可以看" }
        if ScreenLabels.xhsOnPostPage(r) { return "在填写笔记" }
        return "在看小红书"
    }


    static func ownProfile(_ screen: ScreenRead) -> Bool {
        screen.appIs(ScreenLabels.xhsApp) && screen.has(AccountCheck.xhsID, .prefix, roles: nil)
            && screen.has(["编辑资料", "Edit profile"], roles: ["Button"])
    }

    /// The safe way out of a prompt an earlier, unfinished run left in 小红书: 「是否退出上次选图」 → 退出, 「继续编辑图文笔记吗？」 →
    /// 存草稿 (the note is kept in its 本地草稿). nil when no such prompt is up.
    static func leftoverExit(on screen: ScreenRead) -> ScreenElement? {
        let texts = screen.elements.filter { $0.role != "Button" }.map { ScreenRead.normal($0.text) }
        let buttons = screen.elements.filter { $0.role == "Button" }
        func button(_ names: [String]) -> ScreenElement? {
            buttons.first { b in names.contains { ScreenRead.normal(b.label) == ScreenRead.normal($0) } }
        }
        if texts.contains(where: { $0.contains("退出上次选图") || ($0.contains("退出") && $0.contains("选图")) || ($0.contains("exit") && $0.contains("selection")) }) {
            return button(["退出", "确定", "确认", "是", "Exit", "Quit"])
        }
        if texts.contains(where: { ($0.contains("继续编辑") && $0.contains("笔记")) || ($0.contains("continue editing") && $0.contains("note")) }) {
            return button(["存草稿", "保存草稿", "Save draft"])
        }
        return nil
    }

    /// 取消 on the 朋友圈 page, then 不保留 / Discard on the sheet it opens: only for a 朋友圈 holding this post's own text.
    static func discardsOwnLeftover(_ e: ScreenElement, on screen: ScreenRead) -> Bool {
        let name = ScreenRead.normal(e.label)
        return e.role == "Button" && (["取消", "cancel"].contains(name) || ScreenLabels.discard.contains { ScreenRead.normal($0) == name })
    }

    static func isMomentsComposer(_ screen: ScreenRead) -> Bool {
        screen.appIs(ScreenLabels.weChatApp) && ScreenLabels.weChatComposeField(screen) != nil
            && screen.has(ScreenLabels.weChatPost + ["私密发表"], .prefix, roles: ["Button"])
    }

    static func momentsVisibilityIs(_ screen: ScreenRead, privately: Bool) -> Bool {
        guard let row = screen.first(["Visible To", "谁可以看"], .prefix, roles: ["Button"]) else { return false }
        let labels = privately ? ["Private", "私密", "仅自己"] : ["All", "公开"]
        return labels.contains { ScreenRead.normal(row.text).contains(ScreenRead.normal($0)) }
    }
}
