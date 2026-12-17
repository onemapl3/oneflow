import Foundation

/// The required body is already in place. Try the author's topics and the model's picks individually,
/// removing unselected text before continuing. A damaged body still cannot be posted.
@MainActor
struct XHSTopics {
    let s: ScriptSession

    static let button = ["Topic", "话题", "#话题", "# 话题"]
    static let most = 10

    func add(_ m: PublisherManifest, body: (ScreenRead) -> ScreenElement?, away: () async throws -> Void) async throws {
        var seen = Set<String>()
        let own = m.tags.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "#＃ ")) }
            .filter { !$0.isEmpty && seen.insert(TopicPick.bare($0)).inserted }
        var recommended: [String] = []
        var added: [String] = []
        defer {
            let check = XhsTopicRules.check(requested: own, recommended: recommended, selected: added, suggestionsEnabled: true)
            let picks = recommended.filter { added.contains($0) }
            if !picks.isEmpty { s.topicsNote = "，加了推荐话题 " + picks.map { "#" + $0 }.joined(separator: " ") }
            if !check.note.isEmpty { s.topicsNote += "。" + check.note }
            s.record.write("话题结果", s.topicsNote)
        }
        let room = min(TopicPick.most, Self.most - own.count)
        var suggest = m.platforms["xhs"]?.suggest != false && room > 0 && (!m.body.isEmpty || !own.isEmpty)
        if suggest && !TopicPick.available {
            let reason = SubscriptionModels.shared.configured ? "未同意向模型共享数据" : "这台设备没有设置模型"
            s.topicsNote = "，" + reason + "，没加推荐话题"
            suggest = false
        }
        guard suggest || !own.isEmpty else { return }
        guard let field = body(s.screen) else { return }
        let intended = m.body.filter { !$0.isWhitespace }
        // A shortened accessibility label hides what comes after the body. Never type a partial tag there.
        let start = Self.text(field)
        guard start == intended else { return }
        var before = start
        var names = own
        var index = 0
        while added.count < Self.most && (index < names.count || suggest) {
            guard let button = Self.topicButton(s.screen) else {
                s.record.write("话题", "没找到「话题」按钮")
                if suggest { s.topicsNote = "，没找到小红书的「话题」按钮，没加推荐话题" }
                break
            }
            do {
                try await s.tap(button, "点「话题」", settleMs: 2500)
                let r = try await s.look("读话题列表")
                let listed = Self.listed(r)
                if suggest {
                    suggest = false
                    await shot("topics-list.jpg")
                    do {
                        let answer = try await TopicPick.ask(.init(m), listed: listed.map(\.name), room: room)
                        recommended = answer.picks + answer.search
                        names += recommended
                        if recommended.isEmpty { s.topicsNote = "，推荐话题里没有和这篇相关的" }
                    } catch {
                        s.topicsNote = "，模型没有回复，没加推荐话题"
                    }
                }
                if index < names.count, body(r).map(Self.text) == before + "#" {
                    let name = names[index]
                    if try await put(name, listed: listed, before: before, shot: "topics-\(index + 1)", body: body) {
                        added.append(name)
                        before += "#" + name.filter { !$0.isWhitespace }
                    }
                } else {
                    try await takeBackHash(before: before, body: body)
                }
            } catch let error as PublishFailure where !error.interrupted && !error.needsOwner && !error.preserveScreen {
                suggest = false
                s.record.write("跳过话题", error.reason)
                try await takeBackHash(before: before, body: body)
            }
            index += 1
            try await away()
            let end = try await s.look("核对话题后的正文")
            guard let field = body(end) else { throw PublishFailure(reason: "加话题后读不到正文，已停下，没有发出") }
            let text = Self.text(field)
            if text != before {
                // A topic may disappear on blur. Only accept a subset of the confirmed chips, never stray text.
                let remaining = added.filter { Self.holds(field, $0, after: start) }
                guard text == start + remaining.map({ "#" + $0.filter { !$0.isWhitespace } }).joined() else {
                    throw PublishFailure(reason: "加话题后正文和稿子不一致，已停下，没有发出")
                }
                added = remaining
                before = text
            }
        }
    }

    private static func text(_ field: ScreenElement) -> String {
        XHSLiveScript.isEmpty(field) ? "" : XHSLiveScript.fieldText(field)
    }

    private func put(_ name: String, listed: [(name: String, element: ScreenElement)], before: String, shot tag: String,
                     body: (ScreenRead) -> ScreenElement?) async throws -> Bool {
        var r: ScreenRead
        if let row = listed.first(where: { $0.name == name }) {
            r = try await s.tap(row.element, "选话题「\(name)」", settleMs: 2000)
            r = try await s.look("读回话题「\(name)」")
            if !Self.holds(body(r), name, after: before), body(r).map(Self.text) == before + "#" {
                r = try await s.act("等一下再读「\(name)」", [.wait(ms: 2000), .settle(ms: 1500)])
                r = try await s.look("再读回话题「\(name)」")
            }
            await shot(tag + "-picked.jpg")
            if Self.holds(body(r), name, after: before) {
                try await dropAfter(name, before: before, body: body)
                return true
            }
            guard body(r).map(Self.text) == before + "#" else {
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
                let was = body(r).map(Self.text)
                r = try await s.tap(row.element, "从联想里点「\(name)」", settleMs: 2000)
                r = try await s.look("读回话题「\(name)」")
                wait = body(r).map(Self.text) == was && Self.listed(r).contains { $0.name == name }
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
        guard let text = field.map(Self.text), text.hasPrefix(before + "#") else { return nil }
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
        #if PUBFLOW_TESTING
        guard s.dryRun, let picture = await s.shot("试运行留图：" + name) else { return }
        s.record.keep(picture, name)
        #endif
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
        guard let now = body(r).map(Self.text), now != want, now.hasPrefix(want) else { return }
        s.record.write("推荐话题", "「\(pick)」后面多出了「\(now.dropFirst(want.count))」")
        try await deleteBack(to: want, r, "删掉话题后多出的字", body: body) { Self.holds(body($0), pick, after: before) }
    }

    /// What the 话题 button left with no topic (a #, or a # and the name typed after it) is deleted with the keyboard's delete
    /// key, one character at a time, the text read back after each.
    private func takeBackHash(before: String, body: (ScreenRead) -> ScreenElement?) async throws {
        let r = try await s.look("看正文末尾有没有多出的 #")
        guard let now = body(r).map(Self.text), now != before else { return }
        try await deleteBack(to: before, r, "删掉多出的字", body: body) { _ in true }
    }

    private func deleteBack(to want: String, _ first: ScreenRead, _ why: String, body: (ScreenRead) -> ScreenElement?,
                            done: (ScreenRead) -> Bool) async throws {
        var r = first
        var now = body(r).map(Self.text) ?? ""
        var left = now.count - want.count + 3
        var keysAsked = false
        while now.hasPrefix(want), now.count > want.count, left > 0 {
            left -= 1
            let was = now
            // The model session treats a tap labelled “delete” as a destructive button. Use the
            // focused field's backspace there, checking the known suffix after each character.
            if s.modelPlatform == nil, let key = r.first(["delete", "删除"], roles: ["Key"]) {
                r = try await s.tap(key, why, settleMs: 1200)
            } else {
                r = try await s.act(why + "（按删除键）", [.key("delete"), .settle(ms: 1200)])
            }
            r = try await s.look("读回正文")
            now = body(r).map(Self.text) ?? ""
            if now == want, done(r) { return }
            if now == was, !keysAsked {
                keysAsked = true
                r = try await showKeys(r)
                now = body(r).map(Self.text) ?? now
            }
        }
        throw PublishFailure(reason: "加话题时正文多出了字，没能删掉，已停下，没有发出")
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
