#if targetEnvironment(macCatalyst)
import AVFoundation
import Foundation
import UIKit

/// One platform of one job, filled by the model with the browser tool in the account's own browser (one model and one
/// toolset for every platform: nothing here knows a page's buttons). The run always only fills; for a real post the
/// app itself presses the final button the model stopped before, once, and only that one.
enum WebPublish {
    /// How long the model may take to fill one post: under the relay's RUN_LIMIT (25 minutes of silence), so the Mac says
    /// why itself instead of the phone hearing 「Mac 发到一半没了回音」.
    static let modelLimit: TimeInterval = 20 * 60
    private enum Halt { case none, cancelled, late }

    struct Result {
        var state: String           // done, needs_user, failed; submitted (clicked, to be checked: `verify`), awaiting_schedule
        var message: String
        var submitted: [String: Any]? = nil
        var cancelled = false
        var topicNote = ""
        /// The work's own link, read back from the platform's works list (`verify`).
        var url: String? = nil
    }

    /// What the job asks of this platform, from its manifest.
    struct Post {
        let id: String
        let platform: WebSite
        let mode: String            // images, video, article
        let title: String
        let body: String
        let tags: [String]
        let place: String
        let images: [URL]
        let video: URL?
        var cover: URL?
        let music: String?
        let visibility: String
        let nativeSchedule: Date?
        let article: [String: Any]?
        /// 小红书 and 抖音: the platform's suggested topics (and 小红书's 活动) taken; off when the post has 「带平台推荐话题」 unticked.
        let suggested: Bool

        init(manifest m: [String: Any], platform: WebSite, dir: URL) {
            let spec = (m["platforms"] as? [String: Any])?[platform.rawValue] as? [String: Any] ?? [:]
            id = m["id"] as? String ?? ""
            self.platform = platform
            let article = (spec["mode"] as? String) == "article" ? m["article"] as? [String: Any] : nil
            mode = spec["mode"] as? String == "video" ? "video" : article != nil ? "article" : "images"
            let t = ((m["title"] as? String) ?? (m["collection"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let biliVideo = platform == .bili && spec["mode"] as? String == "video"
            title = biliVideo || platform == .x ? t : String(t.prefix(platform == .xhs ? 20 : 30))
            body = m["body"] as? String ?? ""
            let requested = ((m["tags"] as? [String]) ?? []).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "# ")) }.filter { !$0.isEmpty }
            tags = platform == .xhs && mode == "images" ? requested : Array(requested.prefix(10))
            place = String((m["place"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
            let names = m["images"] as? [String] ?? []
            let count = spec["count"] as? Int ?? names.count
            images = mode == "video" ? [] : (article != nil ? names : Array(names.prefix(count))).map { dir.appending(path: $0) }
            video = mode == "video" ? dir.appending(path: spec["video"] as? String ?? "video.mp4") : nil
            cover = mode == "video" ? (spec["cover"] as? String).map { dir.appending(path: $0) } : nil
            music = mode == "images" ? spec["music"] as? String : nil
            visibility = spec["visibility"] as? String ?? "public"
            if let s = m["nativeSchedule"] as? String { nativeSchedule = ISO8601DateFormatter().date(from: s) }
            else if let n = m["nativeSchedule"] as? Double { nativeSchedule = Date(timeIntervalSince1970: n > 1e11 ? n / 1000 : n) }
            else { nativeSchedule = nil }
            if var a = article {
                if let c = a["cover"] as? String { a["cover"] = dir.appending(path: c).path }
                a["blocks"] = (a["blocks"] as? [[String: Any]] ?? []).map { b in
                    var b = b
                    if let p = b["photo"] as? String { b["photo"] = dir.appending(path: p).path }
                    return b
                }
                self.article = a
            } else { self.article = nil }
            // The post's 带平台推荐话题, sent as `platforms.xhs/dy.suggest: false` only when unticked (the phone's
            // `PublishSheet.stampSuggest`; the relay and worker.mjs read it the same way).
            suggested = spec["suggest"] as? Bool != false
        }

        var files: [URL] {
            var all = images + [video, cover].compactMap { $0 }
            if let a = article {
                if let c = a["cover"] as? String { all.append(URL(fileURLWithPath: c)) }
                for b in a["blocks"] as? [[String: Any]] ?? [] { if let p = b["photo"] as? String { all.append(URL(fileURLWithPath: p)) } }
            }
            return all
        }
    }

    /// Fills `post` in `account`'s browser. `live`: press the final button after the fill (never in a test build's runs
    /// unless the job asks). `stop` is asked every 2 seconds (the phone took the job back). `progress` gets a short line.
    /// `pressing` is told just before the final button is pressed (from then on the post may be out). A real post comes
    /// back `submitted`: whether it went out, and its link, is read from the works list after (`verify`). `scan` gets the
    /// code the platform shows for a person to scan with a phone (PNG) while it waits on one, and nil once it no longer does.
    @MainActor
    static func run(_ post: Post, account: WebAccount, dir: URL, live: Bool,
                    stop: @escaping @Sendable () async -> Bool, progress: @escaping @MainActor (String) -> Void,
                    pressing: @escaping @MainActor () async -> Void = {},
                    scan: @escaping @MainActor (Data?) async -> Void = { _ in }) async -> Result {
        let site = post.platform
        if let platform = Platform(rawValue: site.rawValue),
           let why = BodyCount(platform: platform, title: post.title, body: post.body, article: post.mode == "article")?.warning {
            return Result(state: "failed", message: why)
        }
        if let missing = AgentBrowser.missing { return Result(state: "failed", message: missing) }
        if post.mode == "video", ![.xhs, .dy, .sph, .bili, .x].contains(site) { return Result(state: "failed", message: "这个平台还不能发视频") }
        if post.mode != "video", site == .sph { return Result(state: "failed", message: "视频号只发视频，这条稿是图") }
        if let f = post.files.first(where: { !FileManager.default.fileExists(atPath: $0.path) }) {
            return Result(state: "failed", message: "稿里的文件没取到（\(f.lastPathComponent)）")
        }
        var post = post
        if site == .sph, post.mode == "video", post.cover == nil, let video = post.video {
            let first = dir.appending(path: "first-frame.jpg")
            guard await firstFrame(of: video, to: first) else { return Result(state: "failed", message: "取不出视频的第一帧当封面，没发") }
            post.cover = first
        }

        progress("正在检查\(site.name)账号")
        let who = await WebAccounts.read(account)
        WebAccounts.shared.set(account, who)
        if who.state == "out" { return Result(state: "needs_user", message: "\(site.name)账号「\(account.label)」没有登录") }
        if who.state != "in" { return Result(state: "needs_user", message: "没查到本次发布账号：" + (who.why ?? "没能读取账号资料")) }
        if let n = account.number, let m = who.number, n != m { return Result(state: "needs_user", message: "账号对不上，没发") }

        if WxArticle.takes(post) {
            return await WxArticle.run(post, account: account, dir: dir, live: live, stop: stop, progress: progress, pressing: pressing,
                                        scan: scan)
        }

        if site == .xhs, post.mode == "images" {
            // The 发布机's own 发布方式 (设置 → 模型): the relay passes on only the fields it knows, so a job cannot pick it.
            if PhoneAgent.fixedStepsChosen {
                return await runXhsFixed(post, account: account, dir: dir, live: live, stop: stop, progress: progress, pressing: pressing)
            }
        }

        var xhsDraftsBefore: [String]?
        #if PUBFLOW_TESTING
        if site == .xhs, post.mode == "images", !live {
            let folder = dir.appending(path: "xhs-steps", directoryHint: .isDirectory)
            let tool = BrowserTool(session: account.session, fillOnly: true, folder: folder, files: post.files)
            do { xhsDraftsBefore = try await XhsWeb.draftKeys(account.session, tool: tool) }
            catch { return Result(state: "failed", message: "无法读取原有草稿，不能安全试运行：\(error.localizedDescription)") }
        }
        #endif

        // 由模型操作 picked: a model that cannot get through says so and the post is not sent; it is not quietly
        // finished by the fixed steps instead.
        let brain: AgentBrain
        do { brain = try await MacBrain.brain() }
        catch { return Result(state: "failed", message: "模型不可用，没发：" + String(error.localizedDescription.prefix(120))) }

        let steps = dir.appending(path: "\(site.rawValue)-steps", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: steps, withIntermediateDirectories: true)
        let tool = BrowserTool(session: account.session, fillOnly: true, folder: steps, files: post.files)
        let spec = AgentToolSpec(name: BrowserTool.name, description: BrowserTool.description, schema: BrowserTool.schema) { json in
            let o = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
            let args = (o?["args"] as? [Any])?.map { "\($0)" } ?? []
            let r = await Self.performFill(args, post: post, tool: tool, live: live)
            #if PUBFLOW_TESTING
            if site == .xhs, !live {
                try? await AgentBrowser.screenshot(account.session, to: steps.appending(path: String(format: "auto-%03d.png", tool.calls)))
            }
            #endif
            return r
        }
        var texts: [String] = []
        let loop = AgentLoop(brain: brain, tools: [spec]) { step in
            progress(Self.say(step))
        }
        progress("正在填\(site.name)")
        // A model still filling after `modelLimit` is stopped and says so, before the relay gives the job up as gone quiet.
        let began = Date()
        let watcher = Task { () -> Halt in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if await stop() { await MainActor.run { loop.stop() }; return .cancelled }
                if Date().timeIntervalSince(began) > Self.modelLimit { await MainActor.run { loop.stop() }; return .late }
            }
            return .none
        }
        let outcome = await loop.run(task(post, live: live), instructions: instructions, maxTurns: post.mode == "video" ? 90 : 70) { text in
            texts.append(text)
        }
        watcher.cancel()
        let halt = await watcher.value
        let log = tool.log.joined(separator: "\n")
        try? log.write(to: steps.appending(path: "log.txt"), atomically: true, encoding: .utf8)
        try? texts.joined(separator: "\n\n").write(to: steps.appending(path: "model.txt"), atomically: true, encoding: .utf8)
        let shot = dir.appending(path: "\(site.rawValue).png")
        try? await AgentBrowser.screenshot(account.session, to: shot)

        if halt == .cancelled, xhsDraftsBefore == nil {
            await AgentBrowser.close(account.session)
            return Result(state: "failed", message: "已撤回，平台上可能留有草稿，请到草稿箱看看", cancelled: true)
        }
        var final: [String: Any]?
        var failure: String?
        switch outcome {
        case .failed(let why): failure = "模型出错，没发：" + String(why.prefix(120))
        case .overTurns: failure = "模型步数用完了还没填好，没发"
        case .stopped: failure = halt == .late ? "模型 \(Int(Self.modelLimit / 60)) 分钟还没填好，没发" : "模型中途停下，没填好，没发"
        case .done:
            final = texts.reversed().lazy.compactMap(Self.lastJSON).first
            if final == nil {
                failure = "模型没有回报填写结果，没发"
            } else if final?["ok"] as? Bool != true {
                failure = "模型没填好，没发：" + String(((final?["why"] as? String) ?? "").prefix(120))
            } else if site == .xhs, post.mode == "images", let problem = await XhsWeb.verifyFilled(post, session: account.session) {
                failure = "模型说填好了，但核对没过，没发：" + problem
            }
        }
        var topicNote = ""
        if site == .xhs, post.mode == "images" {
            let topics = await XhsWeb.checkTopics(post, recommended: tool.attemptedRecommendations, session: account.session)
            topicNote = topics.note
            if let problem = topics.problem { failure = problem + "，已停止发布" }
        } else if post.mode != "article", let filled = final?["filled"] as? [String: Any] {
            topicNote = XhsTopicRules.modelNote(requested: post.tags, filled: filled)
        }
        #if PUBFLOW_TESTING
        // A 试运行 of a 小红书 图文 by the model leaves nothing behind, filled or not: its drafts are removed by the same
        // fixed steps the fixed route uses, against the drafts that were there before.
        var tidied: String?
        if let baseline = xhsDraftsBefore {
            var n = 0
            let cleaned = await XhsWeb.cleanup(post.title, baseline: baseline, session: account.session, tool: tool, folder: steps,
                                               nextShot: { name in
                n += 1
                try await AgentBrowser.screenshot(account.session, to: steps.appending(path: String(format: "cleanup-%02d-%@.png", n, name)))
            })
            await AgentBrowser.close(account.session)
            if halt == .cancelled { return Result(state: "failed", message: cleaned ? "已撤回，草稿已清理" : "已撤回，无法确认清除草稿", cancelled: true) }
            tidied = cleaned ? "没有留下草稿。" : "这单测试草稿无法确认清除。"
        }
        #endif
        if let failure {
            #if PUBFLOW_TESTING
            if let tidied { return Result(state: "failed", message: failure + "；" + tidied) }
            #endif
            return Result(state: "failed", message: failure)
        }
        guard let final else { return Result(state: "failed", message: "模型没有回报填写结果，没发") }
        let filled = summary(final["filled"])
        let button = (final["stopped_before"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        #if PUBFLOW_TESTING
        if !live {
            let when = post.nativeSchedule.map { "，已填平台定时 · " + $0.formatted(date: .abbreviated, time: .shortened) } ?? ""
            let said = String("试运行\(when)，由模型填到「\(button.isEmpty ? "发布" : button)」前。\(filled)".prefix(150))
            let end = said.hasSuffix("。") ? "" : "。"
            let topicSentence = topicNote.isEmpty ? "" : topicNote + "。"
            if let tidied { return Result(state: tidied.hasPrefix("没有") ? "done" : "failed", message: said + end + topicSentence + tidied) }
            // The screenshot of the filled page is taken: now the page is left and nothing of this post kept.
            let tidy = await tidyUp(post, account: account, dir: dir, brain: brain, progress: progress)
            return Result(state: "done", message: said + end + topicSentence + tidy)
        }
        #endif
        // The real post: the final button the model stopped before, pressed by the app once.
        guard !button.isEmpty, let ref = await finalButton(account.session, named: button) else {
            return Result(state: "needs_user", message: "填好了，但没找到「\(button)」按钮，没发。请到平台确认")
        }
        progress("正在点「\(button)」")
        let topicSuffix = topicNote.isEmpty ? "" : "；" + topicNote
        let submitted: [String: Any] = ["at": Date().timeIntervalSince1970 * 1000, "title": post.title,
                                        "body": String(post.body.prefix(200)), "button": button, "topicNote": topicSuffix,
                                        "accountNumber": who.number as Any, "accountName": who.name as Any]
        await pressing()
        let r = await AgentBrowser.run(account.session, ["click", "@" + ref], timeout: 30)
        try? await Task.sleep(for: .seconds(6))
        try? await AgentBrowser.screenshot(account.session, to: dir.appending(path: "\(site.rawValue)-after.png"))
        if !r.ok { return Result(state: "needs_user", message: "点「\(button)」时出错，请到平台确认这条稿是否发出", submitted: submitted) }
        if post.nativeSchedule != nil { return Result(state: "awaiting_schedule", message: "已填平台定时并提交" + topicSuffix, submitted: submitted) }
        let aside = filled.range(of: #"投稿页另有.*没动"#, options: .regularExpression).map { "（\(filled[$0])）" } ?? ""
        return Result(state: "submitted", message: "已点「\(button)」" + aside, submitted: submitted, topicNote: topicSuffix)
    }

    /// Only the XHS image editor offers this command. The model supplies the name, never a selector.
    @MainActor
    private static func performFill(_ args: [String], post: Post, tool: BrowserTool, live: Bool) async -> AgentAnswer {
        if args.first == "pick-topic", post.platform == .xhs, post.mode == "images" {
            guard args.count == 2, !TopicPick.bare(args[1]).isEmpty else {
                return AgentAnswer(text: "请给出话题名", jpeg: nil, isError: true)
            }
            let name = TopicPick.bare(args[1])
            let own = post.tags.contains { TopicPick.bare($0) == name }
            if !own {
                guard post.suggested else { return AgentAnswer(text: "未勾选推荐话题，已跳过", jpeg: nil, isError: false) }
                tool.attemptedRecommendations.append(name)
            }
            let added = await XhsWeb.addTopic(name, session: tool.session, tool: tool, isOwnTopic: own, isDry: !live)
            return AgentAnswer(text: added ? "已选中蓝色话题 #\(name)" : "#\(name) 没选上，已跳过，继续填写下一项",
                               jpeg: nil, isError: false)
        }
        let result = await tool.perform(args)
        return AgentAnswer(text: result.text, jpeg: result.jpeg, isError: result.isError)
    }

    @MainActor
    private static func runXhsFixed(_ post: Post, account: WebAccount, dir: URL, live: Bool,
                                    stop: @escaping @Sendable () async -> Bool,
                                    progress: @escaping @MainActor (String) -> Void,
                                    pressing: @escaping @MainActor () async -> Void,
                                    baseline: [String]? = nil) async -> Result {
        var outcome = await XhsWeb.run(post, account: account, dir: dir, live: live, baseline: baseline,
                                       stop: stop, progress: progress)
        if case .recover(let recovery) = outcome {
            outcome = await recoverXhs(post, account: account, dir: dir, live: live, stop: stop,
                                       progress: progress, recovery: recovery)
        }
        switch outcome {
        case .failed(let message):
            return Result(state: "failed", message: message)
        case .cancelled:
            return Result(state: "failed", message: "已撤回", cancelled: true)
        case .recover(let recovery):
            return Result(state: "failed", message: "固定步骤在「\(recovery.stage)」没走完：\(recovery.reason)")
        case .filled(let message, let topicNote):
            #if PUBFLOW_TESTING
            if !live { return Result(state: "done", message: message + topicNote) }
            #endif
            guard let ref = await finalButton(account.session, named: "发布") else {
                return Result(state: "failed", message: "固定步骤已填好，但没找到可用的「发布」按钮，没发")
            }
            let topicSuffix = topicNote.isEmpty ? "" : "；" + topicNote
            let submitted: [String: Any] = ["at": Date().timeIntervalSince1970 * 1000, "title": post.title,
                                            "body": String(post.body.prefix(200)), "button": "发布", "topicNote": topicSuffix,
                                            "accountNumber": account.number as Any, "accountName": account.label]
            progress("正在点「发布」")
            await pressing()
            let result = await AgentBrowser.run(account.session, ["click", "@" + ref], timeout: 30)
            try? await Task.sleep(for: .seconds(6))
            try? await AgentBrowser.screenshot(account.session, to: dir.appending(path: "xhs-after.png"))
            if !result.ok { return Result(state: "needs_user", message: "点「发布」时出错，请到平台确认这条稿是否发出", submitted: submitted) }
            if post.nativeSchedule != nil { return Result(state: "awaiting_schedule", message: "已填平台定时并提交" + topicSuffix, submitted: submitted) }
            return Result(state: "submitted", message: "已点「发布」", submitted: submitted, topicNote: topicSuffix)
        }
    }

    @MainActor
    private static func recoverXhs(_ post: Post, account: WebAccount, dir: URL, live: Bool,
                                   stop: @escaping @Sendable () async -> Bool,
                                   progress: @escaping @MainActor (String) -> Void,
                                   recovery: XhsWeb.Recovery) async -> XhsWeb.Outcome {
        let folder = dir.appending(path: "xhs-recovery", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tool = BrowserTool(session: account.session, fillOnly: true, folder: folder, files: post.files)
        #if PUBFLOW_TESTING
        func cleanTrial() async -> Bool {
            guard !live else { return true }
            guard let baseline = recovery.draftsBefore else { return false }
            return await XhsWeb.cleanup(post.title, baseline: baseline, session: account.session, tool: tool, folder: folder,
                                        nextShot: { name in
                try await AgentBrowser.screenshot(account.session, to: folder.appending(path: "cleanup-\(name).png"))
            })
        }
        #endif
        guard let brain = try? await MacBrain.brain() else {
            var reason = "\(recovery.reason)，恢复模型不可用，已停止发布"
            #if PUBFLOW_TESTING
            if !(await cleanTrial()) { reason += "，无法确认清除测试草稿" }
            #endif
            return .failed(reason)
        }
        let spec = AgentToolSpec(name: BrowserTool.name, description: BrowserTool.description, schema: BrowserTool.schema) { json in
            let o = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
            let args = (o?["args"] as? [Any])?.map { "\($0)" } ?? []
            let result = await Self.performFill(args, post: post, tool: tool, live: live)
            #if PUBFLOW_TESTING
            if !live { try? await AgentBrowser.screenshot(account.session, to: folder.appending(path: String(format: "auto-%03d.png", tool.calls))) }
            #endif
            return result
        }
        var texts: [String] = []
        let loop = AgentLoop(brain: brain, tools: [spec]) { _ in progress("正在修复小红书页面") }
        let watcher = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if await stop() { await MainActor.run { loop.stop() }; return true }
            }
            return false
        }
        progress("固定步骤遇到页面变化，请模型补缺失内容")
        let result = await loop.run(XhsWeb.recoveryTask(post, recovery), instructions: XhsWeb.recoveryInstructions, maxTurns: 16) {
            texts.append($0)
        }
        watcher.cancel()
        if await watcher.value {
            #if PUBFLOW_TESTING
            if !(await cleanTrial()) { return .failed("已撤回，无法确认清除测试草稿") }
            #endif
            return .cancelled
        }
        try? tool.log.joined(separator: "\n").write(to: folder.appending(path: "log.txt"), atomically: true, encoding: .utf8)
        try? texts.joined(separator: "\n\n").write(to: folder.appending(path: "model.txt"), atomically: true, encoding: .utf8)
        #if PUBFLOW_TESTING
        if !live { try? await AgentBrowser.screenshot(account.session, to: folder.appending(path: "recovered.png")) }
        #endif
        let topics = await XhsWeb.checkTopics(post, recommended: recovery.recommended + tool.attemptedRecommendations,
                                              session: account.session)
        var failure = topics.problem
        if case .done = result, texts.reversed().lazy.compactMap(Self.lastJSON).first?["ok"] as? Bool == true {
            if let problem = await XhsWeb.verifyFilled(post, session: account.session) { failure = "模型恢复后核对不通过：\(problem)" }
        } else {
            failure = "\(recovery.reason)，模型未能恢复，已停止发布"
        }
        #if PUBFLOW_TESTING
        // Filled or not, a 试运行 leaves no draft (one the model could not finish would stay open in the editor).
        if !(await cleanTrial()) { return .failed((failure ?? "已填到发布前") + "，无法确认清除测试草稿") }
        #endif
        if let failure { return .failed(failure) }
        return .filled("固定步骤遇到问题（\(recovery.reason)），模型已补齐。标题、正文、图片、话题、地点和发布按钮已核对。", topicNote: topics.note)
    }

    #if PUBFLOW_TESTING
    // MARK: 试运行收尾

    @MainActor
    static func tidyUp(_ post: Post, account: WebAccount, dir: URL, brain: AgentBrain,
                       progress: @escaping @MainActor (String) -> Void) async -> String {
        let site = post.platform
        progress("正在收尾")
        let steps = dir.appending(path: "\(site.rawValue)-tidy", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: steps, withIntermediateDirectories: true)
        let tool = BrowserTool(session: account.session, fillOnly: true, tidying: true, folder: steps, files: [])
        let spec = AgentToolSpec(name: BrowserTool.name, description: BrowserTool.description, schema: BrowserTool.schema) { json in
            let o = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
            let args = (o?["args"] as? [Any])?.map { "\($0)" } ?? []
            let r = await tool.perform(args)
            return AgentAnswer(text: r.text, jpeg: r.jpeg, isError: r.isError)
        }
        var texts: [String] = []
        let loop = AgentLoop(brain: brain, tools: [spec]) { _ in progress("正在收尾") }
        let outcome = await loop.run(tidyTask(post), instructions: tidyInstructions, maxTurns: 30) { texts.append($0) }
        try? tool.log.joined(separator: "\n").write(to: steps.appending(path: "log.txt"), atomically: true, encoding: .utf8)
        try? texts.joined(separator: "\n\n").write(to: steps.appending(path: "model.txt"), atomically: true, encoding: .utf8)
        try? await AgentBrowser.screenshot(account.session, to: dir.appending(path: "\(site.rawValue)-tidy.png"))
        await AgentBrowser.close(account.session)
        let final = texts.reversed().lazy.compactMap(Self.lastJSON).first
        guard case .done = outcome, let final, final["clean"] as? Bool == true else {
            let why = ((final?["left"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return "收尾没做完" + (why.isEmpty ? "" : "（\(why.prefix(40))）") + "，\(site.name)上可能留着这一单的草稿。"
        }
        let removed = (final["removed"] as? [Any])?.count ?? 0
        return removed > 0 ? "已收尾，放弃了这一单留下的 \(removed) 份草稿。" : "已收尾，没留草稿。"
    }

    static let tidyInstructions = """
    你是 OneFlow 的收尾助手：一条试运行稿刚填到社交平台的网页发布页，停在最终按钮前，没有发出。现在替主人收尾：这一单在平台上什么也不留下，下一单从干净的发布页开始。只用 browser 这一个工具（OneFlow 自带的浏览器，主人已经在里面登录了这个号）：参数是 agent-browser 的命令和参数，分开写成字符串数组。["snapshot","-i"] 读出能操作的元素（带 @e 编号），按编号操作；["snapshot"] 读页面上的文字；页面在加载时用 ["wait","2000"]。
    硬规矩：绝不点「发布 / 发表 / 投稿 / Post」这类最终按钮，不点「暂存离开 / 存草稿 / 继续编辑」，不退出登录、不切换账号，不点「清空 / 全部删除」；工具会拦下这些。只放弃或删掉这一单自己的东西：对不上这一单的、拿不准的一律不动，在 left 里说明。平台问要不要保存时，选不保存、放弃或直接离开。
    结束时停在能看出这一单没留下东西的页面（重新打开的发布页，或草稿箱），最后一条回复只输出一行 JSON：{"clean": true 或 false, "removed": ["放弃或删掉的东西，各写一句"], "left": "还留着的这一单的东西和原因，干净就写空字符串"}。clean 只在这一单在平台上什么也没留下时才是 true。
    """

    static func tidyTask(_ p: Post) -> String {
        let site = p.platform
        let start: String = p.mode == "video" ? site.publishURL.video : p.mode == "article" ? (site.publishURL.article ?? site.publishURL.images) : site.publishURL.images
        let what = p.mode == "video" ? "视频" : p.mode == "article" ? "文章" : (site == .bili ? "图文动态" : "图文")
        var lines = ["这一单：\(site.name)的\(what)，标题「\(p.title)」，正文开头「\(p.body.prefix(30))」。", "",
                     "1. 离开现在这个发布页：直接 [\"open\",\"\(start)\"] 重新打开发布页（平台问要不要保存时选不保存、离开）。",
                     "2. 看重新打开的发布页：平台提示有上次没发完的作品（「继续编辑」「放弃」之类）时，按下面的说明判断是不是这一单，是就点放弃（或不恢复），再看一眼提示没了。"]
        switch site {
        case .dy:
            lines.append("   抖音会把没发完的作品记在这台浏览器里，重新打开发布页时顶上写「你还有上次未发布的\(what)，是否继续编辑？」，右边是「继续编辑」「放弃」。抖音只记最近一份，刚填完的就是这一单：点「放弃」。抖音网页版没有别的草稿箱，到这里就收完了。")
        case .xhs:
            lines.append("   小红书网页版离开时没点「暂存离开」就不存草稿。发布页上有「草稿箱」入口（带数字）时点开看：标题是「\(p.title)」的那一份删掉（删除后要确认就确认），别的不动；没有草稿箱入口就是没留下东西。")
        default:
            lines.append("3. 发布页上有「草稿箱」入口时点开看：标题或正文开头对得上这一单的删掉（删除后要确认就确认），别的不动。")
        }
        lines.append("最后停在重新打开的发布页（或草稿箱），回报 JSON。")
        return lines.joined(separator: "\n")
    }

    #endif

    // MARK: Reading the post back (回查作品链接)

    /// What was sent, to be found in the works list: when the final button was pressed (Unix ms) and what it said.
    struct Sent {
        let at: Double
        let title: String
        let body: String
    }

    /// Where a platform lists the account's own works, how a work's public link looks (its first group names the work),
    /// and a few words on getting at it. The model and the tool are the fill's; only these words differ by platform.
    struct WorksPage {
        let url: String
        let link: NSRegularExpression
        let tips: [String]
    }

    static func worksPage(_ site: WebSite, mode: String) -> WorksPage {
        func re(_ p: String) -> NSRegularExpression { try! NSRegularExpression(pattern: p) }
        switch site {
        case .xhs:
            return WorksPage(url: "https://creator.xiaohongshu.com/new/note-manager",
                             link: re(#"^https://www\.xiaohongshu\.com/(?:explore|discovery/item)/([0-9a-f]{24})"#),
                             tips: ["审核中的笔记在「审核中」那一栏。",
                                    "点笔记的封面图，会在新标签页打开它的公开页：用 [\"tab\",\"list\"] 读出那个标签页的地址（www.xiaohongshu.com/explore/…，带 xsec_token 的整串）。"])
        case .dy:
            return WorksPage(url: "https://creator.douyin.com/creator-micro/content/manage",
                             link: re(#"^https://www\.douyin\.com/(?:video|note)/(\d{8,})"#),
                             tips: ["点作品的封面或标题打开作品页（可能在新标签页，用 [\"tab\",\"list\"] 看地址），地址是 www.douyin.com/video/… 或 /note/…；也可以用 [\"get\",\"attr\",\"@eN\",\"href\"] 读链接。"])
        case .sph:
            return WorksPage(url: "https://channels.weixin.qq.com/platform/post/list",
                             link: re(#"^https://weixin\.qq\.com/sph/([A-Za-z0-9_-]+)"#),
                             tips: ["页面内容在嵌入的应用里，snapshot 能读到里面的文字和元素。",
                                    "这条作品右侧的「更多」或分享菜单里有它的分享链接（weixin.qq.com/sph/…）：打开菜单读出来就行，不点复制、不点别的。"])
        case .bili where mode == "video":
            return WorksPage(url: "https://member.bilibili.com/platform/upload-manager/article",
                             link: re(#"^https://www\.bilibili\.com/video/(BV[0-9A-Za-z]{10})"#),
                             tips: ["稿件列表里每条的标题链到视频页：用 [\"get\",\"attr\",\"@eN\",\"href\"] 读出 www.bilibili.com/video/BV…；审核中的稿件也在列表里。"])
        case .bili:
            return WorksPage(url: "https://www.bilibili.com/",
                             link: re(#"^https://(?:t\.bilibili\.com|www\.bilibili\.com/opus)/(\d{6,})"#),
                             tips: ["点右上角头像进自己的空间，打开「动态」，找到这条动态；点它的发布时间打开动态详情页，读出地址（t.bilibili.com/… 或 www.bilibili.com/opus/…）。"])
        case .x:
            return WorksPage(url: "https://x.com/home",
                             link: re(#"^https://(?:x|twitter)\.com/[A-Za-z0-9_]{1,15}/status/(\d+)"#),
                             tips: ["点左侧「Profile / 个人资料」到自己的主页，找到这条帖子；点它的时间打开帖子页，读出地址（x.com/用户名/status/数字）。"])
        case .wx:
            return WorksPage(url: "https://mp.weixin.qq.com/",
                             link: re(#"^https://mp\.weixin\.qq\.com/s[/?]([^\s"'<>]{6,})"#),
                             tips: ["在公众号后台左侧点「发表记录」，找到这篇；点标题打开文章（可能在新标签页，用 [\"tab\",\"list\"] 看），读出地址 mp.weixin.qq.com/s…。"])
        }
    }

    static let verifyInstructions = """
    你是 OneFlow 的核对助手：一条稿刚在社交平台发出（或平台定时已到），你到这个号自己的作品后台找到它，取它的公开链接。只用 browser 这一个工具（OneFlow 自带的浏览器，主人已经在里面登录了这个号）：参数是 agent-browser 的命令和参数，分开写成字符串数组。
    做法：["snapshot"] 读页面上的文字（标题、发布时间），["snapshot","-i"] 读能操作的元素（带 @e 编号），按编号操作；编号只在最近一次 snapshot 里有效。页面在加载时用 ["wait","2000"] 等。看不明白时用 ["screenshot"] 看画面。新标签页用 ["tab","list"] 看地址。
    硬规矩：只看不改。不发布、不编辑、不删除、不改可见范围、不置顶、不回复、不退出登录、不切换账号。
    结束时：最后一条回复只输出一行 JSON：{"found": true 或 false, "url": "作品的公开链接（原样）", "title": "列表里看到的标题", "time": "列表里看到的发布时间", "reviewing": 还在审核中为 true, "why": "没找到的原因，找到了写空字符串"}。
    """

    static func verifyTask(_ site: WebSite, mode: String, sent: Sent) -> String {
        let page = worksPage(site, mode: mode)
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        let what = mode == "video" ? "视频" : mode == "article" ? "文章" : (site == .bili ? "动态" : "图文")
        let body = sent.body.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines = ["到\(site.name)的作品后台找这条\(what)，取它的公开链接。从这个页面开始：\(page.url)", ""]
        if !sent.title.isEmpty { lines.append("标题：「\(sent.title)」（列表里可能只显示开头）") }
        if !body.isEmpty { lines.append("正文开头：「\(body.prefix(40))」") }
        lines.append("发出时间：北京时间 \(f.string(from: Date(timeIntervalSince1970: sent.at / 1000))) 之后（比这早的同名作品不是这条）。")
        lines.append("")
        lines.append("怎么找：")
        lines += page.tips.map { "- " + $0 }
        lines.append("- 列表里有搜索框时可以搜标题。刚发出的作品可能过一会儿才出现在列表里：没看到就 [\"wait\",\"8000\"] 再 [\"reload\"]，最多三次。")
        lines.append("- 同名的有几条时，取发出时间在上面这个时间之后、最早的那条；拿不准就 found 写 false，在 why 里说明。")
        return lines.joined(separator: "\n")
    }

    /// Reads `sent` back from the works list of `account` with the model: done with the work's link, or needs_user
    /// saying why not (the post may still be out: the person looks before sending it again). The link is taken from what
    /// the browser printed, never from the model's words, and must be the platform's kind of link to a work.
    @MainActor
    static func verify(_ site: WebSite, mode: String, sent: Sent, account: WebAccount, dir: URL,
                       progress: @escaping @MainActor (String) -> Void) async -> Result {
        func missing(_ why: String) -> Result {
            Result(state: "needs_user", message: "没核实到：\(why)。请先到平台确认，再决定是否重发")
        }
        if let m = AgentBrowser.missing { return missing(m) }
        let brain: AgentBrain
        do { brain = try await MacBrain.brain() } catch { return missing("模型用不了（\(error.localizedDescription.prefix(60))）") }
        let page = worksPage(site, mode: mode)
        let steps = dir.appending(path: "\(site.rawValue)-verify", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: steps, withIntermediateDirectories: true)
        let tool = BrowserTool(session: account.session, fillOnly: true, folder: steps, files: [])
        let spec = AgentToolSpec(name: BrowserTool.name, description: BrowserTool.description, schema: BrowserTool.schema) { json in
            let o = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
            let args = (o?["args"] as? [Any])?.map { "\($0)" } ?? []
            let r = await tool.perform(args)
            return AgentAnswer(text: r.text, jpeg: r.jpeg, isError: r.isError)
        }
        var texts: [String] = []
        progress("正在作品后台核实")
        let loop = AgentLoop(brain: brain, tools: [spec]) { _ in }
        let outcome = await loop.run(verifyTask(site, mode: mode, sent: sent), instructions: verifyInstructions, maxTurns: 40) { text in
            texts.append(text)
        }
        try? tool.log.joined(separator: "\n").write(to: steps.appending(path: "log.txt"), atomically: true, encoding: .utf8)
        try? texts.joined(separator: "\n\n").write(to: steps.appending(path: "model.txt"), atomically: true, encoding: .utf8)
        try? await AgentBrowser.screenshot(account.session, to: dir.appending(path: "\(site.rawValue)-verified.png"))
        guard case .done = outcome else { return missing("没能读完作品后台") }
        guard let final = texts.reversed().lazy.compactMap(Self.lastJSON).first else { return missing("模型没有回报") }
        guard final["found"] as? Bool == true else {
            let why = ((final["why"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return missing(why.isEmpty ? "作品后台里没找到这条" : String(why.prefix(80)))
        }
        guard let url = link(in: tool.transcript, like: (final["url"] as? String) ?? "", page: page) else {
            return missing("没读到这条作品的链接")
        }
        // The work found is this post: its title (or the start of its text) was on the page the model read.
        let name = norm(sent.title.isEmpty ? sent.body : sent.title)
        if !name.isEmpty, !norm(tool.transcript).contains(String(name.prefix(8))) {
            return missing("作品后台里没看到这条的标题")
        }
        let reviewing = final["reviewing"] as? Bool == true
        return Result(state: "done", message: "已在作品后台核实" + (reviewing ? "，\(site.name)审核中" : ""), url: url)
    }

    /// The work's link as the browser printed it: the one naming the same work as `said` (the model's), else the only
    /// one of the platform's kind on the page. nil when there is none or the page had several and the model named none.
    static func link(in transcript: String, like said: String, page: WorksPage) -> String? {
        func work(_ url: String) -> String? {
            let r = NSRange(url.startIndex..., in: url)
            guard let m = page.link.firstMatch(in: url, range: r), let g = Range(m.range(at: 1), in: url) else { return nil }
            return String(url[g])
        }
        let any = try! NSRegularExpression(pattern: #"(?:https?:)?//[^\s"'<>（）]+"#)
        var found: [(url: String, id: String)] = []
        for m in any.matches(in: transcript, range: NSRange(transcript.startIndex..., in: transcript)) {
            guard let r = Range(m.range, in: transcript) else { continue }
            var u = String(transcript[r]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;，。、)]}"))
            if u.hasPrefix("//") { u = "https:" + u } else if u.hasPrefix("http://") { u = "https://" + u.dropFirst(7) }
            if let id = work(u) { found.append((u, id)) }
        }
        if let want = work(said.hasPrefix("//") ? "https:" + said : said) {
            // The longest printing of that work (the one with all its parameters, as 小红书's xsec_token).
            return found.filter { $0.id == want }.max { $0.url.count < $1.url.count }?.url
        }
        let ids = Set(found.map(\.id))
        return ids.count == 1 ? found.max { $0.url.count < $1.url.count }?.url : nil
    }

    private static func norm(_ s: String) -> String {
        s.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    // MARK: What the model is told

    static let instructions = """
    你是 OneFlow 的发布助手，替主人把一条稿填到社交平台的网页发布页。只用 browser 这一个工具操作浏览器（OneFlow 自带的浏览器，主人已经在里面登录了这个号）：参数是 agent-browser 的命令和参数，分开写成字符串数组。
    做法：每步先 ["snapshot","-i"] 读出页面上能操作的元素（带 @e 编号），按编号操作，操作后再 snapshot 核对；编号只在最近一次 snapshot 里有效。页面在加载或上传时用 ["wait","2000"] 或 ["wait","@eN"] 等。遇到弹窗先看清楚再处理（引导、提示类的关掉）。看不明白时用 ["screenshot"] 看画面。
    文字框：先 click 让它获得焦点，再用 fill 或 ["keyboard","type","文字"]；富文本编辑器 fill 不进去时用 keyboard type。换行用 ["press","Enter"]。
    上传：["upload","input[type=file]","文件1","文件2"]，选择器要对准接收这类文件的那个上传框；只能传任务里给的文件。页面上没有上传框、要点按钮才弹出选文件框时，把那个按钮的 @e 编号当元素：["upload","@eN","文件1",…]，工具会点它并把文件交给弹出的选文件框。上传后等缩略图或进度完成。
    硬规矩：只填写、不发出。绝不点「发布 / 发表 / 投稿 / Post」这类最终按钮，不存草稿、不退出登录、不删除任何东西、不切换账号；工具会拦下这些点击，被拦了就说明点错了。页面要求扫码、验证、登录时停下，在 why 里说明。
    结束时：最后一条回复只输出一行 JSON：{"ok": true 或 false, "filled": {"标题": …, "正文": …, "图片张数" 或 "视频": …, "话题": [已加上的名称], "跳过的话题": [没加上的名称], "可见范围": …, "其他": …}, "stopped_before": "最终按钮上的字（原样）", "why": "没做到的原因，做到了写空字符串"}。话题列表只写名称，不带 #。稿子自带的话题、你挑的推荐话题和标签都逐个尝试，选不上、放不下就清掉这一项的残字，记入「跳过的话题」，继续下一项。不要重试、改写或换成相似词。话题和活动都是可选项，只要其他要求已满足、已停在最终按钮前，仍须回报 ok=true。
    """

    static func task(_ p: Post, live: Bool) -> String {
        let site = p.platform
        var lines: [String] = []
        let start: String = {
            switch p.mode {
            case "video": return site.publishURL.video
            case "article": return site.publishURL.article ?? site.publishURL.images
            default: return site.publishURL.images
            }
        }()
        let what = p.mode == "video" ? "视频" : p.mode == "article" ? "文章" : (site == .bili ? "图文动态" : "图文")
        lines.append("把下面这条\(what)稿填到\(site.name)的发布页，停在最终发布按钮前。从这个页面开始：\(start)")
        lines.append("")
        if p.mode == "article", let a = p.article {
            lines.append("文章标题：\(a["title"] as? String ?? p.title)")
            if let s = a["summary"] as? String, !s.isEmpty { lines.append("摘要：\(s)") }
            if let c = a["cover"] as? String { lines.append("封面图：\(c)") }
            lines.append("正文按顺序（heading 是小标题，photo 是插图文件，后面跟它的说明）：")
            for b in a["blocks"] as? [[String: Any]] ?? [] {
                let kind = b["kind"] as? String ?? "text"
                let text = b["text"] as? String ?? ""
                if kind == "photo" { lines.append("- photo：\(b["photo"] as? String ?? "")\(text.isEmpty ? "" : "（说明：\(text)）")") }
                else { lines.append("- \(kind)：\(text)") }
            }
        } else {
            if !p.title.isEmpty { lines.append("标题：\(p.title)") }
            lines.append("正文（照原样，换行保留）：\n<<<\n\(p.body)\n>>>")
            if !p.tags.isEmpty { lines.append("稿子自己的话题：" + p.tags.map { "#" + $0 }.joined(separator: " ")) }
            if !p.images.isEmpty { lines.append("图片（按这个顺序上传，共 \(p.images.count) 张）：\n" + p.images.map(\.path).joined(separator: "\n")) }
            if let v = p.video { lines.append("视频文件：\(v.path)") }
            if let c = p.cover { lines.append("封面图：\(c.path)（换成这张做封面）") } else if p.mode == "video" { lines.append("封面：用平台默认的（第一帧），不用改。") }
            if !p.place.isEmpty { lines.append("地点：\(p.place)（在发布页的添加地点里搜这个名字，选名字一致或包含它的第一个结果；没有合适的就不加）") }
            if let m = p.music { lines.append("配乐：在\(site.name)的音乐库里选「\(m)」（找不到就不加音乐、不拿别的歌顶替，在 filled 的「其他」里写「没找到配乐「\(m)」，没加」）") }
            else { lines.append("配乐：稿子没写音乐，不加音乐、不点「选择音乐」，保持平台默认（原声）。") }
        }
        let vis = ["private": "仅自己可见", "friends": "仅互关好友可见（或平台上最接近的「好友可见」）"][p.visibility]
        lines.append("可见范围：\(vis ?? "公开（平台默认，不用改）")")
        if let at = p.nativeSchedule {
            let f = DateFormatter()
            f.locale = Locale(identifier: "zh_CN")
            f.timeZone = TimeZone(identifier: "Asia/Shanghai")
            f.dateFormat = "yyyy-MM-dd HH:mm"
            lines.append("定时发布：打开平台自带的定时发布，时间设为 \(f.string(from: at))（北京时间）。")
        }
        lines.append("")
        lines.append("这个平台要注意：")
        lines += tips(p).map { "- " + $0 }
        lines.append("")
        #if PUBFLOW_TESTING
        lines.append(live ? "填好、核对无误后停下（最终按钮由 OneFlow 自己点）。" : "这是试运行：填好、核对无误后停下。")
        #else
        lines.append("填好、核对无误后停下（最终按钮由 OneFlow 自己点）。")
        #endif
        return lines.joined(separator: "\n")
    }

    private static func tips(_ p: Post) -> [String] {
        switch p.platform {
        case .xhs:
            var t = ["标题最多 20 个字，正文写在下面的正文编辑器里。"]
            if p.mode == "images" {
                t.append(XhsTopicRules.recoveryTopicInstructions(ownTopics: p.tags, suggestionsEnabled: p.suggested))
            } else {
                t.append("话题要在正文末尾输入 # 加话题名，等话题列表出来后点选对应的那一项（选中后变蓝才算），不要只打字。")
            }
            if p.suggested {
                t.append("话题顺序：先放小红书推荐的话题里和这条笔记内容相符的，最多 5 个：按意思看这条笔记讲的是什么（标题、正文、稿子自己的话题和地点合起来看），像本人自己挑话题那样：话题说的就是这件事、这个地方、这个人或这个季节才算相符；只是和标题里某几个字一样、意思不相干的不算（比如「随风飘动的蓝丝带」不带「随风」「飘动」）；别的城市、别的人、别的题材、别的季节的不要，婚纱写真、比赛、攻略教程、约拍、好物、开店加盟这类和这条不是一回事的不要，科技、节日、测试的不要；拿不准的不带；相符的按推荐列表的顺序取；后面放稿子自己的话题；话题总共不超过 10 个。")
                t.append("活动：只在有和这条笔记明显相关的活动时选一个参加（关联活动、参与活动）：活动名和标题、正文有两个相同的词（比如「秋天」「胶片」），或活动名里有稿子自己的话题或地点，或活动名有一个相同的词、简介里再有两个。泛泛的拍照、记录、打卡类（比如「此刻存档计划」「Pick你的每周时刻」）不算相关；要发视频、直播、播客、带货或指定品牌产品的不选；没有相关的就不选。活动看不清、拿不准就不关联，照常回报填好：活动不关联不算没填好。")
            } else {
                t.append("不要加小红书推荐的话题，也不要参加任何活动：只放稿子自己的话题，最多 10 个。")
            }
            t.append("可见范围在页面下方「更多设置」里（折叠着就先点开）：在快照里找到写着「公开可见」的那一项，用它的编号点开菜单（不要按文字点它）；菜单里的选项在页面快照里看不到，要按文字查找并点击「仅自己可见」等选项。按文字点击显示完成不代表点到了：菜单没打开时选项是藏着的，点了也没反应。菜单关上后原来写「公开可见」的地方变成所选的那一项才算设好；没变就再用编号点开菜单选一次。")
            t.append("最终按钮是「发布」。")
            return t
        case .dy:
            var t = ["图文在「发布图文」那一栏（页面默认就是），视频在「发布视频」。",
                     "作品标题：图文最多 20 字，视频最多 30 字；稿子的标题更长时只填前面能放下的部分，这不算出错，照常往下做，在 filled 的「其他」里写「标题截到 N 字」。",
                     "作品描述写正文，话题在描述里输入 # 加话题名后从列表点选。"]
            if p.suggested {
                t.append("话题顺序：先放描述下面「推荐」里和这条作品内容相符的话题，最多 5 个：按意思看这条作品讲的是什么（标题、正文、稿子自己的话题和地点合起来看），像本人自己挑话题那样：话题说的就是这件事、这个地方、这个人或这个季节才算相符；只是和标题里某几个字一样、意思不相干的不算（比如「随风飘动的蓝丝带」不带「随风」「飘动」）；别的城市、别的人、别的题材、别的季节的不要，婚纱写真、比赛、攻略教程、约拍、好物、开店加盟这类和这条不是一回事的不要，音乐、科技、节日、测试的不要；拿不准的不带；相符的按推荐列表的顺序取；后面放稿子自己的话题；话题总共不超过 10 个。")
            } else {
                t.append("不要加抖音推荐的话题：只放稿子自己的话题，最多 10 个。")
            }
            t += ["配乐只按任务里写的办：任务没写音乐就不选，页面默认的「原声」就是不加歌。",
                  "最终按钮是「发布」。"]
            return t
        case .sph:
            return ["页面内容在一个嵌入的应用里，snapshot 能读到里面的元素；上传框用 snapshot 看到的那个或 input[type=file]。",
                    "描述写标题和正文，话题用 # 加话题名。",
                    "封面在「封面」里换成任务给的那张。",
                    "最终按钮是「发表」。"]
        case .bili:
            if p.mode == "video" {
                let file = p.video?.deletingPathExtension().lastPathComponent ?? "video"
                return ["这是视频投稿：上传视频后填标题（最多 80 字）、简介（写正文）、标签（每个标签输完按回车，最多 10 个，用稿子自己的话题）。如果一个都没加上、平台要求至少一个，就从平台分区推荐里选可用的标签，选不上的仍要记下。",
                        "投稿页可能写着「本地浏览器存在 N 个未提交的视频」：那是以前留下的，不点、不清、不接着传它们，照常上传这次的视频；在 filled 的「其他」里写「投稿页另有 N 个以前没提交的视频，没动」。",
                        "视频传完后，B 站会按文件名自动填标题（这次的文件名是「\(file)」）：自动填的标题和它对不上，说明表单里是以前的视频，停下，ok 写 false，why 写「投稿页里的视频不是这次传的」。对得上再把标题改成稿子的标题。",
                        "「创作声明」保持页面默认（「内容无需标注」就是原创），不用找「自制」：投稿页现在没有自制 / 转载的单选。它要是写着「内容为转载」就停下，ok 写 false，why 写「创作声明是转载」。分区用平台自动推荐的。",
                        "最终按钮是「立即投稿」。"]
            }
            return ["这是动态：在发动态的输入框写标题和正文，话题写成 #话题# 放最后。",
                    "图片：页面上没有上传框，点输入框下面的图片按钮会直接弹选文件框，所以用 [\"upload\",\"图片按钮的 @eN\",文件…] 上传。",
                    "最终按钮是「发布」。"]
        case .x:
            if p.mode == "article" {
                return ["这是 X 的文章（Articles）：标题、正文按块填，插图用编辑器里的插入图片。", "最终按钮是「Publish」。"]
            }
            return ["X 一条帖子最多 280 字：标题和正文用空行隔开，话题写成 #话题 放最后，放不下的话题跳过。标题和正文放不下就停下，回报失败。",
                    "图片最多 4 张，多的不传。",
                    "最终按钮是「Post」（中文界面是「发帖」）。"]
        case .wx:
            if p.mode == "article" {
                return ["在公众号首页点「新的创作」→「文章」，编辑器会在新标签页打开：用 [\"tab\",\"list\"] 看标签页，切到新的那个。",
                        "填标题、正文（小标题加粗即可，插图用编辑器的图片 → 本地上传），封面用任务给的封面图，摘要填摘要。",
                        "不要点「保存为草稿」「群发」「发表」。最终按钮是「发表」。"]
            }
            return ["在公众号首页点「新的创作」→「贴图」，编辑器会在新标签页打开：用 [\"tab\",\"list\"] 看标签页，切到新的那个。",
                    "上传图片，填标题和正文，话题写成 #话题 放最后。", "不要点「保存为草稿」「群发」「发表」。最终按钮是「发表」。"]
        }
    }

    // MARK: Helpers

    /// A short line for the progress: what the model just did.
    @MainActor
    private static func say(_ step: AgentStep) -> String {
        let o = (try? JSONSerialization.jsonObject(with: Data(step.arguments.utf8))) as? [String: Any]
        let args = (o?["args"] as? [Any])?.map { "\($0)" } ?? []
        switch args.first ?? "" {
        case "upload": return "正在上传 \(max(0, args.count - 2)) 个文件"
        case "fill", "type", "keyboard": return "正在填写"
        case "click", "find": return "正在点选"
        case "open": return "正在打开页面"
        case "wait": return "正在等页面"
        default: return "正在看页面"
        }
    }

    /// The last line of the text that is a JSON object.
    static func lastJSON(_ text: String) -> [String: Any]? {
        for line in text.split(separator: "\n").reversed() {
            let s = line.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "`"))
            guard s.hasPrefix("{"), let o = (try? JSONSerialization.jsonObject(with: Data(s.utf8))) as? [String: Any] else { continue }
            return o
        }
        if let a = text.firstIndex(of: "{"), let b = text.lastIndex(of: "}"), a < b,
           let o = (try? JSONSerialization.jsonObject(with: Data(text[a...b].utf8))) as? [String: Any] { return o }
        return nil
    }

    private static func summary(_ filled: Any?) -> String {
        guard let f = filled as? [String: Any] else { return "" }
        var parts: [String] = []
        if let n = f["图片张数"] { parts.append("图片 \(n) 张") }
        if let t = f["话题"] as? [Any], !t.isEmpty { parts.append("话题 \(t.count) 个") }
        if let v = f["可见范围"] as? String, !v.isEmpty { parts.append("可见范围「\(v)」") }
        if let o = f["其他"] as? String, let r = o.range(of: #"投稿页另有\s*\d+\s*个以前没提交的视频，没动"#, options: .regularExpression) {
            parts.append(String(o[r]))
        }
        return parts.joined(separator: "，")
    }

    /// The ref of the button named `name` (the final one), from a fresh snapshot.
    private static func finalButton(_ s: AgentBrowser.Session, named name: String) async -> String? {
        let r = await AgentBrowser.run(s, ["snapshot", "-i"], timeout: 30)
        for line in r.out.split(separator: "\n") where line.contains("button") && line.contains("\"\(name)\"") {
            if let range = line.range(of: #"\[ref=(e\d+)\]"#, options: .regularExpression) {
                return String(line[range].dropFirst(5).dropLast())
            }
        }
        return nil
    }

    /// The video's first frame, upright and at most 1920 a side, as a JPEG.
    private static func firstFrame(of video: URL, to file: URL) async -> Bool {
        let g = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        g.appliesPreferredTrackTransform = true
        g.maximumSize = CGSize(width: 1920, height: 1920)
        g.requestedTimeToleranceBefore = .zero
        g.requestedTimeToleranceAfter = .zero
        guard let (image, _) = try? await g.image(at: .zero),
              let data = UIImage(cgImage: image).jpegData(compressionQuality: 0.9) else { return false }
        return (try? data.write(to: file)) != nil
    }
}
#endif
