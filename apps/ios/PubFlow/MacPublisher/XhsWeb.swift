#if targetEnvironment(macCatalyst)
import Foundation

@MainActor
enum XhsWeb {
    struct Recovery: Sendable {
        let stage: String
        let reason: String
        let draftsBefore: [String]?
        let recommended: [String]
    }

    enum Outcome {
        case filled(String, topicNote: String)
        case recover(Recovery)
        case failed(String)
        case cancelled
    }

    private enum Stop: Error {
        case failed(String)
        case recover(String, String)
        case cancelled
    }

    private static let publishURL = WebSite.xhs.publishURL.images

    static func run(_ post: WebPublish.Post, account: WebAccount, dir: URL, live: Bool,
                    baseline: [String]? = nil,
                    stop: @escaping @Sendable () async -> Bool,
                    progress: @escaping @MainActor (String) -> Void) async -> Outcome {
        let session = account.session
        let folder = dir.appending(path: "xhs-steps", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tool = BrowserTool(session: session, fillOnly: true, folder: folder, files: post.files)
        var draftsBefore: [String]?
        var shotNumber = 0
        var recommended: [String] = []

        func capture(_ name: String) async throws {
            #if PUBFLOW_TESTING
            guard !live else { return }
            shotNumber += 1
            try await AgentBrowser.screenshot(session, to: folder.appending(path: String(format: "%02d-%@.png", shotNumber, name)))
            #endif
        }

        func checkStop() async throws {
            if await stop() { throw Stop.cancelled }
        }

        do {
            try await checkStop()
            progress("正在打开小红书发布页")
            try await AgentBrowser.open(session, publishURL)
            guard await AgentBrowser.poll(45, every: 1, {
                if let page = await read(session, XhsWeb.Page.ready) {
                    return page["file"] as? Bool == true || page["login"] as? Bool == true
                }
                return false
            }) else {
                throw Stop.recover("打开发布页", "没读到小红书的发布页")
            }
            guard let page = await read(session, XhsWeb.Page.ready) else {
                throw Stop.recover("打开发布页", "小红书发布页暂时读不出来")
            }
            if page["login"] as? Bool == true { throw Stop.failed("小红书网页没有登录") }
            // Only the upload box until photos are picked: the title box comes with the editor, after them.
            guard page["file"] as? Bool == true else { throw Stop.recover("打开发布页", "页面上没有找到图片上传框") }
            try await capture("发布页")

            #if PUBFLOW_TESTING
            if !live {
                if let baseline { draftsBefore = baseline }
                else { draftsBefore = try await draftKeys(session, tool: tool) }
            }
            #endif

            try await checkStop()
            let initialUpload = await read(session, XhsWeb.Page.uploaded, ["n": post.images.count])
            let initialCount = initialUpload?["count"] as? Int ?? 0
            if initialUpload?["state"] as? String != "ok" {
                guard initialCount == 0 else {
                    throw Stop.failed("当前页面已有 \(initialCount)/\(post.images.count) 张图，无法确认顺序，已停止避免重复上传")
                }
                progress("正在上传 \(post.images.count) 张图片")
                let uploaded = await tool.perform(["upload", "[data-oneflow=\"file\"]"] + post.images.map(\.path))
                guard !uploaded.isError else { throw Stop.failed("小红书图片上传失败：\(uploaded.text.prefix(100))") }
                guard await AgentBrowser.poll(360, every: 1, {
                    if await stop() { return false }
                    return await read(session, XhsWeb.Page.uploaded, ["n": post.images.count])?["state"] as? String == "ok"
                }) else {
                    if await stop() { throw Stop.cancelled }
                    let state = await read(session, XhsWeb.Page.uploaded, ["n": post.images.count])
                    if state?["state"] as? String == "failed" { throw Stop.failed("小红书提示图片上传失败") }
                    throw Stop.failed("小红书图片上传超过 6 分钟仍未完成")
                }
            }
            try await capture("图片上传完成")

            try await checkStop()
            guard await AgentBrowser.poll(90, every: 0.5, { await read(session, XhsWeb.Page.titleShown)?["ok"] as? Bool == true }) else {
                throw Stop.recover("填写标题", "小红书标题框没有出现")
            }
            if !(await titleIs(session, post.title)) {
                try await fill(session, "[data-oneflow=\"title\"]", post.title, stage: "填写标题")
            }
            guard await titleIs(session, post.title) else { throw Stop.recover("填写标题", "小红书标题没有完整填入") }
            try await capture("标题完成")

            try await checkStop()
            guard await read(session, XhsWeb.Page.bodyShown)?["ok"] as? Bool == true else {
                throw Stop.recover("填写正文", "小红书正文框没有出现")
            }
            if !(await bodyIs(session, post.body)) {
                try await fill(session, "[data-oneflow=\"body\"]", post.body, stage: "填写正文")
            }
            guard await bodyIs(session, post.body) else { throw Stop.recover("填写正文", "小红书正文没有完整填入") }
            _ = await read(session, XhsWeb.Page.closeTips)
            try await capture("正文完成")

            var addedTopics: [String] = []
            var topicNote = ""
            let keep = (await read(session, XhsWeb.Page.lines)?["n"] as? Int) ?? 1
            if post.suggested || !post.tags.isEmpty {
                _ = await read(session, XhsWeb.Page.lines, ["split": true])
                let listed = post.suggested ? await stableSuggestions(session) : []
                if post.suggested, post.tags.count < 10, !listed.isEmpty, TopicPick.available {
                    progress("正在挑推荐话题")
                    do {
                        let words = TopicPick.Words(title: post.title, body: post.body, tags: post.tags, place: post.place)
                        let answer = try await TopicPick.ask(words, listed: listed, room: min(TopicPick.most, 10 - post.tags.count))
                        recommended = answer.picks
                    } catch {
                        topicNote = "模型没有回复，跳过推荐话题（\(error.localizedDescription.prefix(60))）"
                    }
                } else if post.suggested {
                    topicNote = listed.isEmpty ? "小红书没有读到推荐话题，跳过推荐话题" : "这台 Mac 没有可用模型，跳过推荐话题"
                }
                let ownNames = Set(post.tags.map(XhsTopicRules.normalized))
                let tags = Array((recommended + post.tags).reduce(into: [String]()) { result, tag in
                    let bare = TopicPick.bare(tag)
                    if !bare.isEmpty && !result.contains(where: { TopicPick.bare($0) == bare }) && result.count < 10 { result.append(bare) }
                })
                for tag in tags {
                    if await addTopic(tag, session: session, tool: tool,
                                      isOwnTopic: ownNames.contains(XhsTopicRules.normalized(tag)), isDry: !live) {
                        addedTopics.append(tag)
                    }
                }
                if addedTopics.isEmpty { _ = await read(session, XhsWeb.Page.trimTail, ["keep": keep]) }
            }
            try await checkStop()
            guard await bodyIs(session, post.body) else { throw Stop.recover("核对话题", "添加话题后正文发生了变化") }
            try await capture("话题完成")

            var shownPlace = ""
            if !post.place.isEmpty {
                try await checkStop()
                progress("正在填写地点")
                let place = try await setPlace(post.place, session: session, tool: tool)
                shownPlace = place.text
                if !place.selected {
                    let suffix = "📍\(post.place)"
                    try await appendBody(session, suffix)
                    topicNote += topicNote.isEmpty ? "地点未找到平台选项，已写入正文末尾" : "；地点未找到平台选项，已写入正文末尾"
                }
            }
            try await capture("地点完成")

            try await setVisibility(post.visibility, session: session, tool: tool)
            try await capture("可见范围完成")

            guard await titleIs(session, post.title), await bodyIs(session, post.body + (shownPlace.isEmpty && !post.place.isEmpty ? "📍\(post.place)" : "")) else {
                throw Stop.recover("最终核对", "标题或正文与稿件不一致")
            }
            let topics = await checkTopics(post, recommended: recommended, session: session)
            if let problem = topics.problem { throw Stop.recover("最终核对", problem) }
            guard await publishReady(session) else {
                throw Stop.recover("最终核对", "没有确认到可用的「发布」按钮")
            }
            try await capture("发布按钮前")

            #if PUBFLOW_TESTING
            if !live {
                guard let draftsBefore else { throw Stop.failed("发布按钮前已填好，但无法核对测试草稿") }
                let cleaned = await cleanup(post.title, baseline: draftsBefore, session: session, tool: tool, folder: folder,
                                            nextShot: { name in
                    shotNumber += 1
                    try await AgentBrowser.screenshot(session, to: folder.appending(path: String(format: "%02d-%@.png", shotNumber, name)))
                })
                guard cleaned else { throw Stop.failed("发布按钮前已填好，但无法确认清除这单测试草稿") }
                return .filled("试运行，停在「发布」前；标题、正文、\(post.images.count) 张图片、\(addedTopics.count) 个话题、地点已核对，没有留下草稿。" + (topicNote.isEmpty ? "" : "\(topicNote)。"), topicNote: topics.note)
            }
            #endif
            return .filled("已填好，停在「发布」前；标题、正文、\(post.images.count) 张图片、\(addedTopics.count) 个话题和地点已核对。" + (topicNote.isEmpty ? "" : "\(topicNote)。"), topicNote: topics.note)
        } catch let stop as Stop {
            switch stop {
            case .recover(let stage, let reason):
                return .recover(Recovery(stage: stage, reason: reason, draftsBefore: draftsBefore, recommended: recommended))
            case .failed(let reason):
                #if PUBFLOW_TESTING
                if !live, let draftsBefore {
                    let cleaned = await cleanup(post.title, baseline: draftsBefore, session: session, tool: tool, folder: folder,
                                                nextShot: { name in
                    shotNumber += 1
                    try await AgentBrowser.screenshot(session, to: folder.appending(path: String(format: "%02d-%@.png", shotNumber, name)))
                    })
                    if !cleaned { return .failed(reason + "；这单测试草稿无法确认清除") }
                }
                #endif
                return .failed(reason)
            case .cancelled:
                #if PUBFLOW_TESTING
                if !live, let draftsBefore {
                    let cleaned = await cleanup(post.title, baseline: draftsBefore, session: session, tool: tool, folder: folder,
                                                nextShot: { name in
                    shotNumber += 1
                    try await AgentBrowser.screenshot(session, to: folder.appending(path: String(format: "%02d-%@.png", shotNumber, name)))
                    })
                    if !cleaned { return .failed("这单已撤回，但无法确认清除测试草稿") }
                }
                #endif
                return .cancelled
            }
        } catch {
            #if PUBFLOW_TESTING
            if !live, let draftsBefore {
                let cleaned = await cleanup(post.title, baseline: draftsBefore, session: session, tool: tool, folder: folder,
                                            nextShot: { name in
                shotNumber += 1
                try await AgentBrowser.screenshot(session, to: folder.appending(path: String(format: "%02d-%@.png", shotNumber, name)))
                })
                if !cleaned { return .failed("小红书固定步骤中断：\(error.localizedDescription.prefix(100))；这单测试草稿无法确认清除") }
            }
            #endif
            return .failed("小红书固定步骤中断：\(error.localizedDescription.prefix(120))")
        }
    }

    static func recoveryTask(_ post: WebPublish.Post, _ recovery: Recovery) -> String {
        let visibility = ["private": "仅自己可见", "friends": "仅互关好友可见"][post.visibility] ?? "公开可见"
        let topicRules = XhsTopicRules.recoveryTopicInstructions(ownTopics: post.tags,
                                                                suggestionsEnabled: post.suggested)
        return """
        固定步骤在「\(recovery.stage)」遇到页面变化：\(recovery.reason)。继续处理这篇小红书图文，标题「\(post.title)」，正文「\(post.body)」，可见范围必须设为「\(visibility)」，图片共 \(post.images.count) 张，地点「\(post.place)」。\n\(topicRules)\n先读当前页面，只补缺少的内容；已经正确上传的图片和已填好的文字不要重做。标题、正文、图片、地点和可见范围只按页面控件操作。停在「发布」前，绝不点击发布，也不保存草稿。最后只回一行 JSON：{"ok":true或false,"filled":{"标题":…,"正文":…,"图片张数":…,"话题":[…],"地点":…},"stopped_before":"发布","why":"原因或空字符串"}。
        """
    }

    static let recoveryInstructions = """
    你是 OneFlow 小红书发布的页面恢复助手。只用 browser 工具按页面元素操作，先读当前页面，再补缺少的内容。不要重复上传已在页面上的图片，不要覆盖已经正确的标题和正文。话题选不上就跳过，继续填写，不得换成别的话题。是否允许平台推荐话题，以任务中的「带平台推荐话题」勾选状态为准。绝不点击「发布」、保存草稿、退出登录、删除或切换账号。页面要求登录时停止并回报。完成后停在发布按钮前，最后只输出约定的一行 JSON。
    """

    static func cleanup(_ title: String, baseline: [String], session: AgentBrowser.Session, tool: BrowserTool,
                        folder: URL, nextShot: @escaping @MainActor (String) async throws -> Void) async -> Bool {
        // Leaving the editor writes its draft a moment later (ops/mac-publisher/ego/xhs-publish.mjs): looked for again.
        var mine: [[String: Any]] = []
        for attempt in 0 ..< 3 where mine.isEmpty {
            if attempt > 0 { try? await Task.sleep(for: .seconds(2.5)) }
            guard (try? await AgentBrowser.open(session, publishURL)) != nil,
                  await AgentBrowser.poll(30, every: 0.5, { await read(session, XhsWeb.Page.draftButton)?["count"] as? Int == 1 }) else { return false }
            if await read(session, XhsWeb.Page.draftButton)?["total"] as? Int == 0 { continue }
            guard !(await tool.perform(["click", "[data-oneflow=\"drafts\"]"])).isError,
                  let rows = await draftList(session) else { return false }
            mine = rows.filter { ($0["title"] as? String) == title && !baseline.contains($0["key"] as? String ?? "") }
        }
        guard mine.count <= 1 else { return false }
        guard let key = mine.first?["key"] as? String else {
            try? await nextShot("草稿已清理")
            return true
        }
        guard await read(session, XhsWeb.Page.draftDelete, ["key": key])?["count"] as? Int == 1 else { return false }
        let deleted = await AgentBrowser.run(session, ["click", "[data-oneflow=\"draft-delete\"]"], timeout: 30)
        guard deleted.ok else { return false }
        // A pop-up beside the row asks first (取消 / 删除); without one the row goes at once.
        if await AgentBrowser.poll(5, every: 0.4, { await read(session, XhsWeb.Page.draftConfirm)?["count"] as? Int == 1 }) {
            let accepted = await AgentBrowser.run(session, ["click", "[data-oneflow=\"draft-confirm\"]"], timeout: 30)
            guard accepted.ok else { return false }
        }
        let gone = await AgentBrowser.poll(15, every: 0.5) {
            guard let state = await read(session, XhsWeb.Page.draftRows), state["ready"] as? Bool == true,
                  let rows = state["rows"] as? [[String: Any]] else { return false }
            return !rows.contains(where: { ($0["key"] as? String) == key })
        }
        guard gone else { return false }
        try? await nextShot("草稿已清理")
        return true
    }

    static func checkTopics(_ post: WebPublish.Post, recommended: [String], session: AgentBrowser.Session) async -> XhsTopicRules.Check {
        let names = await read(session, Page.topics)?["names"] as? [String] ?? []
        return XhsTopicRules.check(requested: post.tags, recommended: recommended, selected: names, suggestionsEnabled: post.suggested)
    }

    static func verifyFilled(_ post: WebPublish.Post, session: AgentBrowser.Session) async -> String? {
        guard await titleIs(session, post.title) else { return "标题与稿件不一致" }
        guard let uploaded = await read(session, Page.uploaded, ["n": post.images.count]),
              uploaded["state"] as? String == "ok" else { return "图片没有全部上传完成" }
        let placeText = await read(session, Page.placeShown)?["text"] as? String ?? ""
        let normalizedPlace = placeText.replacingOccurrences(of: #"[\s·・,，、()（）\-—]"#, with: "", options: .regularExpression).lowercased()
        let normalizedWant = post.place.replacingOccurrences(of: #"[\s·・,，、()（）\-—]"#, with: "", options: .regularExpression).lowercased()
        let placeSelected = !post.place.isEmpty && normalizedPlace.contains(normalizedWant) && !placeText.contains("添加地点")
        let expectedBody = post.body + (!post.place.isEmpty && !placeSelected ? "📍\(post.place)" : "")
        guard await bodyIs(session, expectedBody) else { return "正文与稿件不一致" }
        if !post.place.isEmpty, !placeSelected, !expectedBody.contains("📍\(post.place)") { return "地点既没有选中，也没有写进正文" }
        let wantVisibility = ["private": "仅自己可见", "friends": "仅互关好友可见"][post.visibility]
        if let wantVisibility, await read(session, Page.visibilityCurrent)?["text"] as? String != wantVisibility {
            return "可见范围没有设为「\(wantVisibility)」"
        }
        guard await publishReady(session) else { return "没有确认到可用的「发布」按钮" }
        return nil
    }

    /// One 发布 button, not disabled. It sits in a closed shadow root (<xhs-publish-btn>): page scripts do not see
    /// it, the accessibility tree does (`button "发布"`).
    private static func publishReady(_ session: AgentBrowser.Session) async -> Bool {
        guard let data = (try? await AgentBrowser.json(session, ["snapshot", "-i"], timeout: 30)) as? [String: Any],
              let tree = data["snapshot"] as? String else { return false }
        let buttons = tree.split(separator: "\n").filter { $0.contains("button \"发布\"") }
        return buttons.count == 1 && !buttons[0].contains("disabled")
    }

    private static func read(_ session: AgentBrowser.Session, _ script: String, _ args: [String: Any] = [:]) async -> [String: Any]? {
        await AgentBrowser.js(session, script, args)
    }

    private static func fill(_ session: AgentBrowser.Session, _ selector: String, _ text: String, stage: String) async throws {
        let r = await AgentBrowser.run(session, ["fill", selector, text], timeout: 60)
        guard r.ok else { throw Stop.recover(stage, r.lastLine.isEmpty ? "输入没有完成" : r.lastLine) }
    }

    private static func titleIs(_ session: AgentBrowser.Session, _ want: String) async -> Bool {
        guard let got = await read(session, XhsWeb.Page.readBack)?["title"] as? String else { return false }
        return got == want
    }

    private static func bodyIs(_ session: AgentBrowser.Session, _ want: String) async -> Bool {
        guard let got = await read(session, XhsWeb.Page.readBack)?["rest"] as? String else { return false }
        return squash(got) == squash(want)
    }

    private static func stableSuggestions(_ session: AgentBrowser.Session) async -> [String] {
        try? await Task.sleep(for: .seconds(2))
        var previous: [String] = []
        for _ in 0..<8 {
            let now = await read(session, XhsWeb.Page.suggested)?["names"] as? [String] ?? []
            if !now.isEmpty && now == previous { return unique(now) }
            previous = now
            try? await Task.sleep(for: .milliseconds(500))
        }
        return unique(previous)
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }

    static func addTopic(_ name: String, session: AgentBrowser.Session, tool: BrowserTool,
                                 isOwnTopic: Bool, isDry: Bool) async -> Bool {
        let want = TopicPick.bare(name)
        guard !want.isEmpty else { return false }
        let already = await read(session, XhsWeb.Page.topics)?["names"] as? [String] ?? []
        if already.contains(where: { TopicPick.bare($0) == want }) { return true }
        guard let start = await read(session, XhsWeb.Page.toEnd)?["at"] as? Int else { return false }
        let typed = await AgentBrowser.run(session, ["keyboard", "type", "#" + name], timeout: 30)
        guard typed.ok else { _ = await read(session, XhsWeb.Page.takeBack, ["start": start]); return false }
        var rows: [String] = []
        var candidate: String?
        _ = await AgentBrowser.poll(8, every: 0.4) {
            let current = await read(session, Page.topicRows)?["rows"] as? [String] ?? []
            defer { rows = current }
            guard current == rows else { return false }
            candidate = XhsTopicRules.candidate(for: want, rows: current, isOwnTopic: isOwnTopic)
            return candidate != nil
        }
        #if PUBFLOW_TESTING
        if isDry {
            let index = tool.calls
            let file = tool.folder.appending(path: "topic-\(index)-\(start)")
            try? JSONEncoder().encode(rows).write(to: file.appendingPathExtension("json"))
            try? await AgentBrowser.screenshot(session, to: file.appendingPathExtension("png"))
        }
        #endif
        guard let candidate, await read(session, Page.topicRows, ["row": candidate])?["ok"] as? Bool == true,
              !(await tool.perform(["click", "[data-oneflow=\"topic\"]"])).isError else {
            _ = await read(session, Page.takeBack, ["start": start])
            return false
        }
        let added = await AgentBrowser.poll(4, every: 0.3) {
            let names = await read(session, Page.topics)?["names"] as? [String] ?? []
            return names.contains { TopicPick.bare($0) == want }
        }
        if !added { _ = await read(session, Page.takeBack, ["start": start]) }
        #if PUBFLOW_TESTING
        if isDry {
            try? await AgentBrowser.screenshot(session, to: tool.folder.appending(path: "selected-\(tool.calls).png"))
        }
        #endif
        return added
    }

    private static func setPlace(_ name: String, session: AgentBrowser.Session, tool: BrowserTool) async throws -> (selected: Bool, text: String) {
        let current = await read(session, XhsWeb.Page.placeShown)?["text"] as? String ?? ""
        let normal = { (s: String) in s.replacingOccurrences(of: #"[\s·・,，、()（）\-—]"#, with: "", options: .regularExpression).lowercased() }
        if !current.contains("添加地点"), normal(current).contains(normal(name)) { return (true, current) }
        guard let box = await read(session, XhsWeb.Page.placeBox), box["found"] as? Bool == true else {
            throw Stop.recover("填写地点", "小红书的添加地点控件没有出现")
        }
        let opened = await tool.perform(["click", "[data-oneflow=\"place\"]"])
        guard !opened.isError else { throw Stop.recover("填写地点", opened.text) }
        guard await AgentBrowser.poll(8, every: 0.3, { await read(session, XhsWeb.Page.placeFocus)?["ok"] as? Bool == true }) else {
            throw Stop.recover("填写地点", "小红书的地点搜索框没有出现")
        }
        let typed = await AgentBrowser.run(session, ["fill", "[data-oneflow=\"place-input\"]", name], timeout: 30)
        guard typed.ok else { throw Stop.recover("填写地点", typed.lastLine) }
        _ = await AgentBrowser.poll(10, every: 0.5, { !(await read(session, XhsWeb.Page.placeOptions)?["names"] as? [String] ?? []).isEmpty })
        let names = await read(session, XhsWeb.Page.placeOptions)?["names"] as? [String] ?? []
        guard let candidate = names.first(where: { normal($0) == normal(name) })
            ?? names.first(where: { normal($0).contains(normal(name)) || normal(name).contains(normal($0)) }) else {
            return (false, "")
        }
        guard let option = await read(session, XhsWeb.Page.placeOption, ["want": candidate]), option["found"] as? Bool == true,
              option["lands"] as? Bool == true else { throw Stop.recover("填写地点", "地点结果「\(candidate)」没有落在可点的位置") }
        let picked = await tool.perform(["click", "[data-oneflow=\"place-option\"]"])
        guard !picked.isError else { throw Stop.recover("填写地点", picked.text) }
        guard await AgentBrowser.poll(8, every: 0.3, {
            let text = await read(session, XhsWeb.Page.placeShown)?["text"] as? String ?? ""
            return normal(text).contains(normal(candidate))
        }) else { throw Stop.recover("填写地点", "地点没有显示为「\(candidate)」") }
        return (true, candidate)
    }

    private static func appendBody(_ session: AgentBrowser.Session, _ text: String) async throws {
        guard await read(session, XhsWeb.Page.bodyShown)?["ok"] as? Bool == true,
              await read(session, XhsWeb.Page.toEnd)?["at"] != nil else { throw Stop.recover("补充地点", "正文框暂时不能输入") }
        let result = await AgentBrowser.run(session, ["keyboard", "type", "\n" + text], timeout: 30)
        guard result.ok else { throw Stop.recover("补充地点", result.lastLine) }
    }

    private static func setVisibility(_ visibility: String, session: AgentBrowser.Session, tool: BrowserTool) async throws {
        let want: String
        switch visibility {
        case "private": want = "仅自己可见"
        case "friends": want = "仅互关好友可见"
        default: return
        }
        var current = await read(session, XhsWeb.Page.visibilityCurrent)
        if current?["text"] as? String == want { return }
        if current?["count"] as? Int == 0 {
            let more = await AgentBrowser.run(session, ["find", "text", "更多设置", "click"], timeout: 20)
            guard more.ok else { throw Stop.recover("设置可见范围", "没有找到「更多设置」") }
            guard await AgentBrowser.poll(8, every: 0.5, { await read(session, XhsWeb.Page.visibilityCurrent)?["count"] as? Int == 1 }) else {
                throw Stop.recover("设置可见范围", "没有读到可见范围")
            }
            current = await read(session, XhsWeb.Page.visibilityCurrent)
        }
        guard let current, current["count"] as? Int == 1,
              let label = current["text"] as? String else { throw Stop.recover("设置可见范围", "没有读到可见范围") }
        _ = await read(session, XhsWeb.Page.settle)
        let opened = await tool.perform(["click", "[data-oneflow=\"visibility\"]"])
        guard !opened.isError else { throw Stop.recover("设置可见范围", opened.text) }
        guard await AgentBrowser.poll(5, every: 0.4, { await read(session, XhsWeb.Page.visibilityOption, ["want": want])?["count"] as? Int == 1 }) else {
            throw Stop.recover("设置可见范围", "可见范围菜单里没有「\(want)」")
        }
        let selected = await tool.perform(["click", "[data-oneflow=\"visibility-option\"]"])
        guard !selected.isError else { throw Stop.recover("设置可见范围", selected.text) }
        guard await AgentBrowser.poll(8, every: 0.4, { await read(session, XhsWeb.Page.visibilityCurrent)?["text"] as? String == want }) else {
            throw Stop.recover("设置可见范围", "可见范围仍是「\(label)」")
        }
    }

    /// The open draft box's 图文笔记 rows once all are in; its tab is clicked now and then, as the box can open on another
    /// list (ops/mac-publisher/ego/xhs-publish.mjs). Nil when the list did not come.
    private static func draftList(_ session: AgentBrowser.Session) async -> [[String: Any]]? {
        var tries = 0
        guard await AgentBrowser.poll(20, every: 0.5, {
            if tries % 8 == 0 { _ = await AgentBrowser.run(session, ["find", "text", "图文笔记", "click"], timeout: 10) }
            tries += 1
            return await read(session, XhsWeb.Page.draftRows)?["ready"] as? Bool == true
        }) else { return nil }
        return await read(session, XhsWeb.Page.draftRows)?["rows"] as? [[String: Any]]
    }

    static func draftKeys(_ session: AgentBrowser.Session, tool: BrowserTool) async throws -> [String] {
        try await AgentBrowser.open(session, publishURL)
        guard await AgentBrowser.poll(20, every: 0.5, { await read(session, XhsWeb.Page.draftButton)?["count"] as? Int == 1 }) else {
            throw Stop.failed("无法读取小红书草稿箱，不能安全试运行")
        }
        let button = await read(session, XhsWeb.Page.draftButton)
        guard let button else { throw Stop.failed("无法读取小红书草稿箱，不能安全试运行") }
        // The page was opened again above, so its upload box is marked again before the upload uses it (an empty 草稿箱
        // went straight to the upload with nothing marked: 「不是上传框」).
        if button["total"] as? Int == 0 {
            guard await AgentBrowser.poll(30, every: 0.5, { await read(session, XhsWeb.Page.ready)?["file"] as? Bool == true }) else {
                throw Stop.failed("发布页没有回来")
            }
            return []
        }
        let result = await tool.perform(["click", "[data-oneflow=\"drafts\"]"])
        guard !result.isError, let rows = await draftList(session) else { throw Stop.failed("无法读取小红书已有草稿，不能安全试运行") }
        _ = await AgentBrowser.run(session, ["press", "Escape"])
        try await AgentBrowser.open(session, publishURL)
        guard await AgentBrowser.poll(30, every: 0.5, { await read(session, XhsWeb.Page.ready)?["file"] as? Bool == true }) else {
            throw Stop.failed("关闭草稿箱后，发布页没有回来")
        }
        return rows.compactMap { $0["key"] as? String }
    }

    private static func squash(_ text: String) -> String { text.filter { !$0.isWhitespace && !$0.isNewline && !$0.isZeroWidth } }

}

private extension Character {
    var isZeroWidth: Bool { unicodeScalars.allSatisfy { (0x200B...0x200D).contains(Int($0.value)) || $0.value == 0xFEFF } }
}
#endif
