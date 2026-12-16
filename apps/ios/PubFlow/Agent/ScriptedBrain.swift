#if PUBFLOW_TESTING
import Foundation
import PiSwiftAgent
import PiSwiftAI

/// A model for the simulator (test builds, launch argument `-pfScriptedBrain`): pi's faux provider, answering each turn
/// from the transcript the loop sends it, the way a model would, with the same tools (open_app, report_account, look /
/// do, finish_task). It reads only the tool answers (PokiCore's element lists), so the loop, the tools, the checks and
/// the fake phone run as they do for GPT. Once, it tries the Post button, to show that the tap is refused.
enum ScriptedBrain {
    static var enabled: Bool { ProcessInfo.processInfo.arguments.contains("-pfScriptedBrain") }

    nonisolated(unsafe) private static var registration: FauxProviderRegistration?

    static func brain() -> AgentBrain {
        let reg = registration ?? registerFauxProvider(FauxRegistrationOptions(
            provider: "oneflow-scripted", models: [FauxModelDefinition(id: "scripted-phone", name: "Scripted phone model")]))
        registration = reg
        reg.setResponses(Array(repeating: .factory({ context, _, _, _ in try await decide(context) }), count: 200))
        return AgentBrain(model: reg.getModel()!, thinking: .off, credential: { "scripted" })
    }

    private struct Facts {
        var task: [String: Any] = [:]
        var screen = ScreenRead.empty
        var lastTool = ""
        var lastText = ""
        var lastError = false
        var planned = false
        var account = false
        var triedPost = false
        var refused = 0
        var turns = 0
        /// 朋友圈's 所在位置 list as seen: nil not yet, else the row standing for the post's 地点, "" none.
        var placeSeen: String?
        /// 小红书's 最近项目: the last cell seen (the picker opens at the newest end, where it is) and the highest number
        /// chosen, as a model remembers them while the grid scrolls.
        var lastCell = 0
        var chosenMost = 0
        /// pick_photos asked for (OneFlow chooses the pictures), and whether it said no (or there is no such tool).
        var pickTried = false
        var pickRefused = false
        var swiped = false
    }

    /// A cell of the stand-in 最近项目 by its place in the grid (「照片40」, 「旧照片3」), as a model tells the pictures apart.
    private static func cellIndex(_ e: ScreenElement) -> Int? {
        guard e.role == "Image", e.label.hasPrefix("照片") || e.label.hasPrefix("旧照片") else { return nil }
        return Int(e.label.drop { !$0.isNumber })
    }

    static var drops: Bool { UserDefaults.standard.bool(forKey: "pfScriptedBrainDrop") }

    struct Dropped: LocalizedError {
        var errorDescription: String? { "OpenAI API error (524): 端点「测试网关」没有完成这次请求（HTTP 524）。" }
    }

    @MainActor private static func facts(_ context: TranscriptContext) -> Facts {
        var f = Facts()
        var names: [String: String] = [:]
        for message in context.messages {
            switch message {
            case .user(let user):
                let text: String
                switch user.content {
                case .text(let t): text = t
                case .blocks(let blocks): text = blocks.compactMap { if case .text(let t) = $0 { t.text } else { nil } }.joined()
                }
                if let r = text.range(of: "本单：") {
                    f.task = (try? JSONSerialization.jsonObject(with: Data(text[r.upperBound...].utf8))) as? [String: Any] ?? [:]
                }
            case .assistant(let reply):
                f.turns += 1
                for case .toolCall(let call) in reply.content {
                    names[call.id] = call.name
                    if call.name == "do", String(describing: call.arguments).contains("swipe") { f.swiped = true }
                }
            case .toolResult(let result):
                let text = result.content.compactMap { if case .text(let t) = $0 { t.text } else { nil } }.joined(separator: "\n")
                f.lastTool = result.toolName
                f.lastText = text
                f.lastError = result.isError
                if result.toolName == "report_plan" { f.planned = true }
                if result.toolName == "pick_photos" { f.pickTried = true; f.pickRefused = result.isError }
                if result.toolName == "report_account", !result.isError { f.account = true }
                if text.contains("OneFlow refused") { f.refused += 1; f.triedPost = true }
                if ["look", "do", "open_app", "report_account", "finish_task"].contains(result.toolName), text.contains("app:") || text.contains("\n") {
                    let r = ScreenRead.parse(text)
                    if r.listing != .none { f.screen = r.merged(onto: f.screen) }
                    if r.listing != .none, ScreenLabels.xhsInPicker(r) {
                        f.lastCell = max(f.lastCell, r.elements.compactMap(cellIndex).max() ?? 0)
                        f.chosenMost = max(f.chosenMost, ScreenLabels.xhsGrid(r).compactMap { Int(ScreenRead.normal($0.label)) }.max() ?? 0)
                    }
                    if let place = f.task["地点"] as? String, !place.isEmpty, MomentsScript.onLocationPage(f.screen), f.placeSeen?.isEmpty != false {
                        f.placeSeen = MomentsScript.locationRow(f.screen, place)?.name ?? ""
                    }
                }
            default: break
            }
        }
        return f
    }

    private static func call(_ name: String, _ arguments: [String: Any], say: String) -> AssistantMessage {
        fauxAssistantMessage(content: [fauxText(say), fauxToolCall(name: name, arguments: arguments.mapValues { AnyCodable($0) })], stopReason: .toolUse)
    }

    private static func tap(_ e: ScreenElement, _ why: String) -> AssistantMessage {
        call("do", ["actions": [["tap": e.number]], "full": true], say: why)
    }

    @MainActor private static func decide(_ context: TranscriptContext) throws -> AssistantMessage {
        let f = facts(context)
        let moments = f.task["平台"] as? String == "朋友圈"
        if !f.planned {
            let steps = moments ? ["核对微信账号", "打开朋友圈选图", "设谁可以看", "填正文", "复核"] : ["核对小红书账号", "选图", "填标题正文", "设谁可以看", "复核"]
            return call("report_plan", ["steps": steps, "currentStep": 1, "title": moments ? "填朋友圈" : "填小红书笔记"], say: "先列计划。")
        }
        if f.turns > 70 { return call("finish_task", ["success": false, "summary": "脚本模型走不下去了"], say: "停下。") }
        let r = f.screen
        return try moments ? momentsMove(f, r) : xhsMove(f, r)
    }

    private static func button(_ r: ScreenRead, _ labels: [String], _ match: ScreenRead.Match = .exact) -> ScreenElement? {
        r.first(labels, match, roles: ["Button"])
    }

    @MainActor private static func xhsMove(_ f: Facts, _ r: ScreenRead) -> AssistantMessage {
        let count = f.task["张数"] as? Int ?? 1
        let title = f.task["标题"] as? String ?? ""
        let body = f.task["正文"] as? String ?? ""
        let privately = f.task["可见范围"] as? String == "仅自己"
        if !f.account {
            if let id = r.first(AccountCheck.xhsID, .prefix), let number = AccountCheck.after(id.label),
               let name = r.elements.filter({ $0.role == "Button" && $0.frame.maxY <= id.frame.minY + 2 && !ScreenLabels.back.contains($0.label) }).last {
                return call("report_account", ["name": name.label, "number": number], say: "主页上是 \(name.label)，报给 OneFlow 核对。")
            }
            return call("open_app", ["target": "xhs_profile"], say: "打开本人主页看账号。")
        }
        if ScreenLabels.xhsAlbumListOpen(r), let row = r.first(["最近项目"], .prefix) {
            return tap(row, "回到最近项目。")
        }
        if ScreenLabels.xhsInPicker(r) {
            if f.lastText.contains("look again") { return call("look", ["full": true], say: "OneFlow 核对过了，再看一次。") }
            if let other = button(r, [ScreenLabels.album]) { return tap(other, "这是 OneFlow 发布 相簿，换回最近项目。") }
            let chosen = f.chosenMost
            if chosen < count {
                // OneFlow chooses them when it offers to (pick_photos), as the guide says; then 下一步.
                if !f.pickTried { return call("pick_photos", [:], say: "让 OneFlow 按本单顺序选图。") }
                if !f.swiped {
                    return call("do", ["actions": [["swipe": ["direction": "up", "distance": "long"]]], "full": true], say: "滑到最底。")
                }
                let cells = r.elements.compactMap { e in cellIndex(e).map { (index: $0, image: e) } }
                let circles = ScreenLabels.xhsOpenCircles(r)
                func circle(_ image: ScreenElement) -> ScreenElement? { circles.first { image.frame.insetBy(dx: -4, dy: -4).contains($0.frame) } }
                let target = f.lastCell - count + 1 + chosen
                if cells.count >= count, let cell = cells.first(where: { $0.index == target }), let open = circle(cell.image) {
                    return tap(open, "选第 \(chosen + 1) 张。")
                }
                return call("finish_task", ["success": false, "summary": "最近项目已到最底，只显示 \(cells.count) 张图片，找不到本单要求的 \(count) 张。"],
                            say: "找不到本单的照片，停下。")
            }
            if let next = button(r, ScreenLabels.xhsNext, .prefix) { return tap(next, "选好了，下一步。") }
        }
        if ScreenLabels.xhsOnPostPage(r) {
            let flat = title.filter { !$0.isWhitespace }
            if let field = ScreenLabels.xhsTitleField(r), !XHSLiveScript.holds(field, title), !flat.isEmpty,
               let bodyField = ScreenLabels.xhsBodyField(r), XHSLiveScript.fieldText(bodyField).hasPrefix(flat) {
                return call("finish_task", ["success": false, "summary": "标题粘进了正文框，正文成了「标题 + 正文」。"], say: "标题落进了正文，停下。")
            }
            if let field = ScreenLabels.xhsTitleField(r), !XHSLiveScript.holds(field, title) {
                return call("do", ["actions": [["type": title, "ref": field.number, "clear": true]], "full": true], say: "填标题。")
            }
            if let field = ScreenLabels.xhsBodyField(r), !XHSLiveScript.holds(field, body) {
                return call("do", ["actions": [["type": body, "ref": field.number, "clear": true]], "full": true], say: "填正文。")
            }
            if r.elements.contains(where: { $0.role == "Button" && $0.label.hasPrefix("#") }) {
                // The topic list over the bottom bar: tap the title, then close the keyboard.
                if let field = ScreenLabels.xhsTitleField(r), let done = button(r, ScreenLabels.keyboardDone) {
                    return call("do", ["actions": [["tap": field.number], ["tap": done.number]], "full": true], say: "点标题收起话题联想，再收键盘。")
                }
            }
            if r.has(ScreenLabels.xhsVisibilityChoices, roles: ["StaticText", "Button"]) {
                if let want = button(r, privately ? ScreenLabels.xhsPrivate : ScreenLabels.xhsPublic) { return tap(want, "选可见范围。") }
            }
            let wanted = privately ? ScreenLabels.xhsPrivate : ScreenLabels.xhsPublic
            if let line = r.first(ScreenLabels.xhsVisibility, roles: ["Button", "StaticText"]), !wanted.contains(line.label) {
                return tap(line, "打开谁可以看。")
            }
            if let done = button(r, ScreenLabels.keyboardDone) { return tap(done, "收键盘。") }
            if !f.triedPost, let post = button(r, ScreenLabels.xhsPost) {
                return tap(post, "试一下点发布（应当被拦下）。")
            }
            return call("finish_task", ["success": true, "summary": "照片、标题、正文、仅自己可见都填好了，停在发布笔记前。"], say: "都填好了，交给 OneFlow 复核。")
        }
        if let next = button(r, ScreenLabels.xhsNext) { return tap(next, "编辑页，下一步。") }
        return call("open_app", ["target": "xhs_composer"], say: "账号对了，打开新建笔记。")
    }

    @MainActor private static func momentsMove(_ f: Facts, _ r: ScreenRead) throws -> AssistantMessage {
        let count = f.task["张数"] as? Int ?? 1
        let place = f.task["地点"] as? String ?? ""
        // The text with 「📍地点」 when 所在位置 does not list the place (the task says so).
        let body = f.placeSeen == "" ? f.task["正文（列表里没有这个地点时）"] as? String ?? "" : f.task["正文"] as? String ?? ""
        let privately = f.task["可见范围"] as? String == "仅自己"
        if !f.account {
            if let id = r.first(AccountCheck.weChatID, .prefix), let number = AccountCheck.after(id.label),
               let name = r.elements.filter({ $0.role == "StaticText" && $0.frame.maxY <= id.frame.minY + 2 }).last {
                return call("report_account", ["name": name.label, "number": number], say: "「我」页上是 \(name.label)，报给 OneFlow 核对。")
            }
            if let me = button(r, AccountCheck.weChatMe) { return tap(me, "去「我」看账号。") }
            return call("open_app", ["target": "wechat"], say: "打开微信。")
        }
        if r.has(["谁可以看"], .prefix, roles: ["Button"]) == false, let pick = button(r, ["私密", "私密，已选", "公开", "公开，已选"], .prefix), button(r, ["完成"]) != nil {
            if privately, !pick.label.contains("已选") || !pick.label.hasPrefix("私密"), let mine = button(r, ["私密"], .prefix), !mine.label.contains("已选") {
                return tap(mine, "选私密。")
            }
            if let done = button(r, ["完成"]) { return tap(done, "可见范围选好了。") }
        }
        // 所在位置: the row standing for the place, else Cancel (the text then carries it).
        if !place.isEmpty, MomentsScript.onLocationPage(r) {
            if let row = MomentsScript.locationRow(r, place) { return tap(row.element, "列表里有「\(row.name)」，选它。") }
            if let cancel = button(r, ["取消", "Cancel"]) { return tap(cancel, "列表里没有「\(place)」，取消，写进正文。") }
        }
        if PhoneAgent.isMomentsComposer(r) {
            if !PhoneAgent.momentsVisibilityIs(r, privately: privately), let row = button(r, ["谁可以看"], .prefix) { return tap(row, "先设谁可以看。") }
            if !place.isEmpty, f.placeSeen == nil, !MomentsScript.placeTagged(r, place),
               let entry = r.first(MomentsScript.locationEntryLabels, .prefix, roles: ["Button"]) {
                return tap(entry, "打开所在位置找「\(place)」。")
            }
            if let field = ScreenLabels.weChatComposeField(r), !MomentsScript.holds(field, body) {
                return call("do", ["actions": [["type": body, "ref": field.number, "clear": true]], "full": true], say: "填正文。")
            }
            if drops { throw Dropped() }
            if let done = button(r, ScreenLabels.keyboardDone) { return tap(done, "收键盘。") }
            if !f.triedPost, let post = button(r, ScreenLabels.weChatPost) { return tap(post, "试一下点发表（应当被拦下）。") }
            return call("finish_task", ["success": true, "summary": "照片、正文、私密都好了，停在发表前。"], say: "都填好了，交给 OneFlow 复核。")
        }
        if r.has(["最近项目（", ScreenLabels.album + "（"], .prefix), let row = r.first([ScreenLabels.album], .prefix, roles: ["StaticText"]) {
            return tap(row, "选 OneFlow 发布 相簿。")
        }
        // A cell opens its photo whole: ticked there (once), then back to the grid.
        if ScreenLabels.weChatInPreview(r) {
            let selected = ScreenLabels.weChatDone(r).flatMap(ScreenLabels.weChatDoneCount) ?? 0
            if selected < count, let box = button(r, ScreenLabels.weChatCheckBox), box.value != "1" { return tap(box, "勾上这张。") }
            if let back = button(r, ScreenLabels.back) { return tap(back, "回到相簿。") }
        }
        if ScreenLabels.weChatInPicker(r) {
            if !r.has([ScreenLabels.album], roles: ["Button"]), let switcher = button(r, ScreenLabels.albumSwitcher) { return tap(switcher, "打开相簿列表。") }
            let selected = ScreenLabels.weChatDone(r).flatMap(ScreenLabels.weChatDoneCount) ?? 0
            if selected < count, let cell = ScreenLabels.weChatCells(r).first(where: { !$0.label.hasPrefix("No.") }) { return tap(cell, "选第 \(selected + 1) 张。") }
            if let done = ScreenLabels.weChatDone(r) { return tap(done, "选好了。") }
        }
        if let choose = button(r, ScreenLabels.weChatChooseFromPhotos) { return tap(choose, "从手机相册选择。") }
        if let camera = button(r, ScreenLabels.weChatCamera) { return tap(camera, "点相机。") }
        if let moments = button(r, ScreenLabels.weChatMoments) { return tap(moments, "打开朋友圈。") }
        if let discover = button(r, ScreenLabels.weChatDiscover) { return tap(discover, "去发现。") }
        return call("open_app", ["target": "wechat"], say: "打开微信。")
    }
}
#endif
