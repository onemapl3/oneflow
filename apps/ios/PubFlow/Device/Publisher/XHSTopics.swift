import Foundation

@MainActor
struct XHSTopics {
    let s: ScriptSession

    static let button = ["Topic", "话题", "#话题", "# 话题"]
    static let most = 10

    /// The topics added, by name (empty when none fit, none could be read, or there is no model to ask).
    func add(_ m: PublisherManifest, body: (ScreenRead) -> ScreenElement?, away: () async throws -> Void) async throws -> [String] {
        let own = m.tags.map(TopicPick.bare).filter { !$0.isEmpty }
        let room = min(TopicPick.most, Self.most - own.count)
        guard room > 0 else { return [] }
        guard TopicPick.available else {
            let reason = SubscriptionModels.shared.configured ? "未同意向模型共享数据" : "这台设备没有设置模型"
            s.record.write("推荐话题", reason + "，没加推荐话题")
            s.topicsNote = "，" + reason + "，没加推荐话题"
            return []
        }
        var r = try await s.look("加推荐话题前")
        guard let start = body(r).map(XHSLiveScript.fieldText) else {
            s.record.write("推荐话题", "读不到正文，没加推荐话题")
            return []
        }
        guard let first = Self.topicButton(r) else {
            s.record.write("推荐话题", "没找到「话题」按钮")
            s.topicsNote = "，没找到小红书的「话题」按钮，没加推荐话题"
            return []
        }
        r = try await s.tap(first, "点「话题」", settleMs: 2500)
        r = try await s.look("读推荐话题")
        await shot("topics-list.jpg")
        var listed = Self.listed(r)
        s.record.write("推荐话题列表", listed.map(\.name).joined(separator: "\n"))
        let asked = Date()
        let answer: TopicPick.Answer
        do {
            answer = try await TopicPick.ask(m, listed: listed.map(\.name), room: room)
        } catch {
            s.record.write("推荐话题", "问模型没成（\(String(format: "%.1f", Date().timeIntervalSince(asked))) 秒）：\(error.localizedDescription)")
            try await takeBackHash(before: start, body: body)
            try await away()
            s.topicsNote = "，模型没有回复，没加推荐话题"
            return []
        }
        let names = answer.picks + answer.search
        s.record.write("模型挑的推荐话题（\(String(format: "%.1f", Date().timeIntervalSince(asked))) 秒）",
                       "列出的里挑：\(answer.picks.joined(separator: "、"))\n去搜：\(answer.search.joined(separator: "、"))")
        if names.isEmpty { try await takeBackHash(before: start, body: body) }
        var added: [String] = []
        var before = start
        for (i, name) in names.enumerated() {
            if i > 0 {
                // The # for the next one, and its list, from the 话题 button again.
                try await away()
                r = try await s.look("点标题后找「话题」按钮")
                guard let topic = Self.topicButton(r) else {
                    s.record.write("推荐话题", "没找到「话题」按钮")
                    break
                }
                before = body(r).map(XHSLiveScript.fieldText) ?? before
                r = try await s.tap(topic, "点「话题」", settleMs: 2500)
                r = try await s.look("读推荐话题")
                listed = Self.listed(r)
            }
            if try await put(name, listed: listed, before: before, shot: "topics-\(i + 1)", body: body) { added.append(name) }
        }
        try await away()
        let end = try await s.look("加完推荐话题")
        guard let text = body(end).map(XHSLiveScript.fieldText), text.hasPrefix(start) else {
            throw PublishFailure(reason: "加推荐话题时正文被改动了，已停下，没有发出")
        }
        // The text is what it was and the topics, nothing else.
        guard text == start + added.map({ "#" + $0.filter { !$0.isWhitespace } }).joined() else {
            s.record.write("推荐话题", "加完后正文是「\(text)」")
            throw PublishFailure(reason: "加推荐话题时正文多出了字，已停下，没有发出")
        }
        s.record.write("推荐话题", added.isEmpty ? "没有加上推荐话题" : added.map { "#" + $0 }.joined(separator: " "))
        s.topicsNote = !added.isEmpty ? "，加了推荐话题 " + added.map { "#" + $0 }.joined(separator: " ")
            : names.isEmpty ? "，推荐话题里没有和这篇相关的" : "，没加上推荐话题"
        return added
    }

    private func put(_ name: String, listed: [(name: String, element: ScreenElement)], before: String, shot tag: String,
                     body: (ScreenRead) -> ScreenElement?) async throws -> Bool {
        var r: ScreenRead
        if let row = listed.first(where: { $0.name == name }) {
            r = try await s.tap(row.element, "选推荐话题「\(name)」", settleMs: 2000)
            r = try await s.look("读回推荐话题「\(name)」")
            if !Self.holds(body(r), name, after: before), body(r).map(XHSLiveScript.fieldText) == before + "#" {
                r = try await s.act("等一下再读「\(name)」", [.wait(ms: 2000), .settle(ms: 1500)])
                r = try await s.look("再读回推荐话题「\(name)」")
            }
            await shot(tag + "-picked.jpg")
            if Self.holds(body(r), name, after: before) {
                try await dropAfter(name, before: before, body: body)
                return true
            }
            guard body(r).map(XHSLiveScript.fieldText) == before + "#" else {
                try await takeBackHash(before: before, body: body)
                s.record.write("推荐话题", "点了「\(name)」，正文里没读到它")
                return false
            }
        }
        r = try await s.act("在 # 后面打「\(name)」", [.type(name), .settle(ms: 2500)])
        r = try await s.look("读回打进去的「\(name)」")
        r = try await finish(name, before: before, r, body: body)
        await shot(tag + "-typed.jpg")
        if Self.holds(body(r), name, after: before) {
            try await dropAfter(name, before: before, body: body)
            return true
        }
        try await takeBackHash(before: before, body: body)
        s.record.write("推荐话题", "小红书上没有话题「\(name)」，没加")
        return false
    }

    private func finish(_ name: String, before: String, _ first: ScreenRead, body: (ScreenRead) -> ScreenElement?) async throws -> ScreenRead {
        let whole = name.filter { !$0.isWhitespace }
        var r = first
        var wait = Self.typed(body(r), whole, after: before).map { $0.count < whole.count } ?? false
        for _ in 0..<6 {
            if Self.holds(body(r), name, after: before) { break }
            let part = Self.typed(body(r), whole, after: before)
            if wait {
                r = try await s.act("等「\(name)」打完", [.wait(ms: 3000), .settle(ms: 2000)])
                r = try await s.look("再读回打进去的「\(name)」")
                wait = false
                continue
            }
            if let row = Self.listed(r).first(where: { $0.name == name }) {
                let was = body(r).map(XHSLiveScript.fieldText)
                r = try await s.tap(row.element, "从联想里点「\(name)」", settleMs: 2000)
                r = try await s.look("读回推荐话题「\(name)」")
                wait = body(r).map(XHSLiveScript.fieldText) == was && Self.listed(r).contains { $0.name == name }
                if wait { s.record.write("推荐话题", "点「\(name)」没有反应，等一下再点") }
                continue
            }
            guard let part, part.count < whole.count else { break }
            let rest = String(whole.dropFirst(part.count))
            r = try await s.act("补打「\(rest)」（「\(name)」只打进去「\(part)」）", [.type(rest), .settle(ms: 2500)])
            r = try await s.look("读回打进去的「\(name)」")
            wait = Self.typed(body(r), whole, after: before).map { $0.count < whole.count } ?? false
        }
        return r
    }

    /// What is typed after the # at the end of the text, when it is the start of `name` (all of it, part, or nothing yet).
    static func typed(_ field: ScreenElement?, _ name: String, after before: String) -> String? {
        guard let text = field.map(XHSLiveScript.fieldText), text.hasPrefix(before + "#") else { return nil }
        let part = String(text.dropFirst(before.count + 1))
        return name.hasPrefix(part) ? part : nil
    }

    static func topicButton(_ r: ScreenRead) -> ScreenElement? { r.first(button, roles: ["Button"]) }

    /// The text is what it was, then the topic, as 小红书 marks one: "#秋日配色[话题]#" (typed text without the mark is
    /// not a topic).
    static func holds(_ field: ScreenElement?, _ pick: String, after before: String) -> Bool {
        guard let field else { return false }
        let raw = (field.value ?? field.label).filter { !$0.isWhitespace && !$0.isNewline }
        return XHSLiveScript.fieldText(field).hasPrefix(before) && raw.contains("#" + pick.filter { !$0.isWhitespace } + "[")
    }

    private func shot(_ name: String) async {
        guard s.dryRun, let picture = await s.shot("试运行留图：" + name) else { return }
        s.record.keep(picture, name)
    }

    /// The rows of a topic list: a name, and on its right on the same line how many saw it ("568.5M views", "5.6亿浏览").
    /// 「Add new topic」 rows (a name nobody has used yet) are not suggestions.
    static func listed(_ r: ScreenRead) -> [(name: String, element: ScreenElement)] {
        let texts = r.elements.filter { $0.role == "StaticText" }
        func views(_ t: String) -> Bool {
            let l = t.lowercased()
            return l.hasSuffix("views") || l.hasSuffix("view") || t.hasSuffix("浏览") || t.hasSuffix("次浏览")
        }
        var out: [(String, ScreenElement)] = []
        for v in texts where views(v.label) {
            guard let name = texts.filter({ !views($0.label) && abs($0.frame.midY - v.frame.midY) < 8 && $0.frame.maxX < v.frame.minX })
                .min(by: { $0.frame.minX < $1.frame.minX }) else { continue }
            let n = name.label.trimmingCharacters(in: CharacterSet(charactersIn: "#＃ "))
            if !n.isEmpty, !out.contains(where: { $0.0 == n }) { out.append((n, name)) }
        }
        return out
    }

    /// Anything after the topic just put in (the name typed after a tap that took after all) is deleted with the keyboard's
    /// delete key, read back after each; the topic stays. Only the topic is left in the text, never what was typed.
    private func dropAfter(_ pick: String, before: String, body: (ScreenRead) -> ScreenElement?) async throws {
        let want = before + "#" + pick.filter { !$0.isWhitespace }
        let r = try await s.look("看话题「\(pick)」后面有没有多出的字")
        guard let now = body(r).map(XHSLiveScript.fieldText), now != want, now.hasPrefix(want) else { return }
        s.record.write("推荐话题", "「\(pick)」后面多出了「\(now.dropFirst(want.count))」")
        try await deleteBack(to: want, r, "删掉话题后多出的字", body: body) { Self.holds(body($0), pick, after: before) }
    }

    /// What the 话题 button left with no topic (a #, or a # and the name typed after it) is deleted with the keyboard's delete
    /// key, one character at a time, the text read back after each.
    private func takeBackHash(before: String, body: (ScreenRead) -> ScreenElement?) async throws {
        let r = try await s.look("看正文末尾有没有多出的 #")
        guard let now = body(r).map(XHSLiveScript.fieldText), now != before else { return }
        try await deleteBack(to: before, r, "删掉多出的字", body: body) { _ in true }
    }

    private func deleteBack(to want: String, _ first: ScreenRead, _ why: String, body: (ScreenRead) -> ScreenElement?,
                            done: (ScreenRead) -> Bool) async throws {
        var r = first
        var now = body(r).map(XHSLiveScript.fieldText) ?? ""
        var left = now.count - want.count + 3
        var keysAsked = false
        while now.hasPrefix(want), now.count > want.count, now.count - want.count <= 24, left > 0 {
            left -= 1
            let was = now
            if let key = r.first(["delete", "删除"], roles: ["Key"]) {
                r = try await s.tap(key, why, settleMs: 1200)
            } else {
                r = try await s.act(why + "（按删除键）", [.key("delete"), .settle(ms: 1200)])
            }
            r = try await s.look("读回正文")
            now = body(r).map(XHSLiveScript.fieldText) ?? ""
            if now == want, done(r) { return }
            if now == was, !keysAsked {
                keysAsked = true
                r = try await showKeys(r)
                now = body(r).map(XHSLiveScript.fieldText) ?? now
            }
        }
        throw PublishFailure(reason: "加推荐话题时正文多出了字，没能删掉，已停下，没有发出")
    }

    private func showKeys(_ first: ScreenRead) async throws -> ScreenRead {
        guard let keyboard = first.first(["Keyboard", "键盘"], roles: ["Button"]) else { return first }
        var r = try await s.tap(keyboard, "叫回键盘（删多出的字要用）", settleMs: 1500)
        r = try await s.look("叫回键盘后读屏")
        if let show = r.first(["Show Keyboard", "显示键盘"], roles: ["Button", "MenuItem"]) {
            r = try await s.tap(show, "点「Show Keyboard」", settleMs: 1500)
            r = try await s.look("叫出键盘后读屏")
        } else if let dismiss = r.first(["Dismiss context menu", "关闭菜单"], roles: ["Button"]) {
            r = try await s.tap(dismiss, "关掉键盘菜单", settleMs: 1200)
            r = try await s.look("关掉键盘菜单后读屏")
        }
        return r
    }
}
