#if targetEnvironment(macCatalyst)
import Foundation

@MainActor
enum WxArticle {
    typealias Result = WebPublish.Result

    /// The posts these steps take: a 公众号 article without photos and without the platform's own schedule.
    static func takes(_ p: WebPublish.Post) -> Bool {
        guard p.platform == .wx, p.mode == "article", p.nativeSchedule == nil, let a = p.article else { return false }
        return !(a["blocks"] as? [[String: Any]] ?? []).contains { $0["kind"] as? String == "photo" }
    }

    static func run(_ post: WebPublish.Post, account: WebAccount, dir: URL, live: Bool,
                    stop: @escaping @Sendable () async -> Bool, progress: @escaping @MainActor (String) -> Void,
                    pressing: @escaping @MainActor () async -> Void,
                    scan: @escaping @MainActor (Data?) async -> Void = { _ in }) async -> Result {
        let s = account.session
        let a = post.article ?? [:]
        let title = ((a["title"] as? String) ?? post.title).trimmingCharacters(in: .whitespacesAndNewlines)
        let summary = ((a["summary"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let blocks = (a["blocks"] as? [[String: Any]] ?? []).map { ["kind": $0["kind"] as? String ?? "text", "text": $0["text"] as? String ?? ""] }
        let cover = (a["cover"] as? String).map { URL(fileURLWithPath: $0) }

        func shot(_ name: String) async { try? await AgentBrowser.screenshot(s, to: dir.appending(path: "wx-\(name).png")) }
        func failed(_ why: String, _ state: String = "failed") async -> Result {
            await shot("stopped")
            return Result(state: state, message: why)
        }
        if title.isEmpty { return Result(state: "failed", message: "文章没有标题，没发") }
        if title.count > 64 { return Result(state: "failed", message: "公众号标题最多 64 字，这篇有 \(title.count) 字，没发") }
        if summary.count > 120 { return Result(state: "failed", message: "公众号摘要最多 120 字，这篇有 \(summary.count) 字，没发") }

        progress("正在打开公众号")
        try? await AgentBrowser.open(s, "https://mp.weixin.qq.com/")
        var token = ""
        _ = await poll(20) {
            guard let u = await AgentBrowser.url(s), let r = u.range(of: #"[?&]token=\d+"#, options: .regularExpression) else { return false }
            token = String(u[r].drop { !$0.isNumber })
            return true
        }
        if token.isEmpty { return await failed("公众号没有登录（后台没打开），没发", "needs_user") }

        progress("正在打开文章编辑器")
        try? await AgentBrowser.open(s, "https://mp.weixin.qq.com/cgi-bin/appmsg?t=media/appmsg_edit_v2&action=edit&isNew=1&type=77&createType=0&token=\(token)&lang=zh_CN")
        guard await poll(30, { await js(s, editorsJS)?["n"] as? Int == 2 }) else { return await failed("公众号的文章编辑器没打开，没发") }
        if await stop() { return Result(state: "failed", message: "已撤回，还没填", cancelled: true) }

        func leave(_ why: String, done: Bool = false, cancelled: Bool = false, state: String = "failed") async -> Result {
            await WxArticle.leave(s, dir: dir, token: token, title: title, why: why, done: done, cancelled: cancelled, state: state)
        }

        progress("正在填标题和正文")
        let filled = await js(s, fillJS, ["title": title, "blocks": blocks])
        guard filled?["ok"] as? Bool == true, let want = filled?["want"] as? [[String]] else {
            let why = filled?["why"] as? String
            return await leave("正文填不进公众号编辑器" + (why.map { "（\($0)）" } ?? "") + "，没发")
        }
        var check: [String: Any]?
        let same = await poll(20) {
            check = await js(s, checkJS, ["title": title, "want": want])
            return check?["ok"] as? Bool == true
        }
        guard same else {
            let at = ((check?["diff"] as? [String: Any])?["at"] as? Int).map { "第 \($0 + 1) 段" } ?? "标题"
            return await leave("填进去的正文和稿子对不上（\(at)不一样），没发")
        }
        let paragraphs = want.count

        if !summary.isEmpty {
            progress("正在填摘要")
            _ = await AgentBrowser.run(s, ["fill", "#js_description", summary], timeout: 20)
            _ = await AgentBrowser.run(s, ["press", "Space"], timeout: 10)
            _ = await AgentBrowser.run(s, ["press", "Backspace"], timeout: 10)
            let got = await js(s, summaryJS)
            guard got?["value"] as? String == summary, got?["counted"] as? Int == summary.count else {
                return await leave("摘要没填上，没发")
            }
        }

        if let cover {
            progress("正在上传封面")
            if let why = await setCover(s, cover) { return await leave(why + "，没发") }
            await shot("cover")
        }
        if await stop() { return await leave("已撤回", cancelled: true) }

        progress("正在打开发表设置")
        guard await mark(s, "button.mass_send", text: "发表", name: "publish-open"),
              await AgentBrowser.run(s, ["click", "[data-oneflow=\"publish-open\"]"], timeout: 20).ok else {
            return await failed("没找到页面下方的「发表」按钮，没发")
        }
        var dialog: [String: Any]?
        let opened = await poll(20) {
            dialog = await js(s, publishDialogJS)
            return dialog?["open"] as? Bool == true
        }
        guard opened else {
            let other = (await js(s, dialogsJS)?["dialogs"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.first
            return await leave("发表设置没打开" + (other.map { "（页面说：\($0.prefix(60))）" } ?? "") + "，没发")
        }

        // 群发通知 off, read back as off, before anything else.
        if dialog?["notify"] as? Bool == true {
            progress("正在关掉群发通知")
            _ = await AgentBrowser.run(s, ["click", "[data-oneflow=\"publish-dialog\"] .mass_send__notify .weui-desktop-switch__box"], timeout: 20)
            _ = await poll(6) {
                dialog = await js(s, publishDialogJS)
                return dialog?["notify"] as? Bool == false
            }
        }
        let quiet = dialog?["open"] as? Bool == true && dialog?["notify"] as? Bool == false
            && dialog?["groups"] as? Bool == false && dialog?["schedule"] as? Bool == false
        await shot("notify-off")
        guard quiet else { return await leave("没能确认「群发通知」已关掉，没点发表", state: "needs_user") }
        let filledSay = "标题、正文 \(paragraphs) 段逐段核对一致" + (cover == nil ? "" : "、封面") + (summary.isEmpty ? "" : "、摘要") + "已填，群发通知已关"

        if !live { return await leave("试运行，\(filledSay)，停在「发表」前。", done: true) }
        if await stop() { return await leave("已撤回", cancelled: true) }

        // The one press.
        guard await mark(s, ".weui-desktop-dialog__ft button", text: "发表", within: "发表", name: "publish-final") else {
            return await leave("发表框里没找到「发表」按钮，没发", state: "needs_user")
        }
        progress("正在点「发表」")
        let submitted: [String: Any] = ["at": Date().timeIntervalSince1970 * 1000, "title": title, "body": String(post.body.prefix(200)),
                                        "button": "发表", "notify": false, "accountNumber": account.number as Any]
        await pressing()
        let clicked = await AgentBrowser.run(s, ["click", "[data-oneflow=\"publish-final\"]"], timeout: 30)
        if !clicked.ok { return await failed("点「发表」时出错，请到公众号后台确认这篇是否发出", "needs_user").with(submitted) }

        if let why = await afterPress(s, dir: dir, progress: progress, scan: scan) {
            await shot("after")
            return Result(state: "needs_user", message: why, submitted: submitted)
        }
        await shot("after")
        progress("正在发表记录里找这篇")
        guard let found = await record(s, token: token, title: title) else {
            return Result(state: "needs_user", message: "已点发表，发表记录里还没看到这篇，请到公众号后台确认", submitted: submitted)
        }
        await shot("records")
        return Result(state: "done", message: "已发表（没有群发通知）", submitted: submitted, url: found)
    }

    // MARK: Steps

    /// The cover from the image library's upload, cut by the platform's own default crops (2.35:1 and 1:1, both centred).
    /// nil when set, else why not.
    private static func setCover(_ s: AgentBrowser.Session, _ file: URL) async -> String? {
        // The link sits in a menu shown on hover, in the cover box under the body; the box holds two alike (the menu
        // before a cover and the one after) and the first opens the library.
        guard await mark(s, "a.js_imagedialog", text: "从图片库选择", scope: ".setting-group__cover_primary", name: "cover-pick",
                         visible: false, jsClick: true, first: true) else {
            return "没找到封面的「从图片库选择」"
        }
        guard await poll(15, { await mark(s, "input[type=file]", within: "选择图片", name: "cover-file", visible: false) }) else {
            return "选图片的框没打开"
        }
        let up = await AgentBrowser.run(s, ["upload", "[data-oneflow=\"cover-file\"]", file.path], timeout: 90)
        if !up.ok { return "封面没传上去" }
        var picked: [String: Any]?
        let ready = await poll(60) {
            picked = await js(s, pickerJS, ["name": file.lastPathComponent])
            return picked?["ready"] as? Bool == true
        }
        guard ready else { return "封面传上去后没选中" }
        guard await mark(s, "button", text: "下一步", within: "选择图片", name: "cover-next", visible: false, jsClick: true) else {
            return "选图片的框里没找到「下一步」"
        }
        guard await poll(30, { await js(s, cropReadyJS)?["ready"] as? Bool == true }) else {
            return "封面裁剪框没打开或图没载入"
        }
        try? await Task.sleep(for: .seconds(1))
        guard await mark(s, "button", text: "确认", within: "编辑封面", name: "cover-ok", visible: false, jsClick: true) else {
            return "封面裁剪框里没找到「确认」"
        }
        guard await poll(30, { await js(s, coverSetJS)?["set"] as? Bool == true }) else { return "封面没设上" }
        return nil
    }

    /// After the press: waits out 「发表中」, answers the 原创 question with 「无需声明并发表」 (原创 stays as the post left
    /// it), goes on past 「未开启群发通知」 with 「继续发表」, and waits up to ten minutes for an administrator's scan when
    /// 公众号 asks for one. nil when the dialogs are gone
    /// (the post went), else why it stopped there; nothing else is pressed. While it waits on the scan, the code is cut
    /// from the page and handed to `scan` (again whenever it changes), so the phone shows it and can send it to another
    /// screen; `scan(nil)` once the code is gone.
    private static func afterPress(_ s: AgentBrowser.Session, dir: URL, progress: @escaping @MainActor (String) -> Void,
                                   scan: @escaping @MainActor (Data?) async -> Void) async -> String? {
        let start = Date()
        var quietSince: Date?, strange: (text: String, since: Date)?, scanning = false, declared = false, quietGo = false
        // The code sent on; the job's last report (done, needs_user) ends it at the relay too.
        var sent: Data?, cutAt = Date.distantPast
        while Date().timeIntervalSince(start) < (scanning ? 660 : 90) {
            try? await Task.sleep(for: .seconds(2))
            guard let page = await js(s, dialogsJS) else { continue }
            if page["editor"] as? Bool == false { return nil }
            let dialogs = page["dialogs"] as? [[String: Any]] ?? []
            let texts = dialogs.map { ($0["title"] as? String ?? "") + " " + ($0["text"] as? String ?? "") }
            let buttons = dialogs.flatMap { $0["buttons"] as? [String] ?? [] }
            let verify = !(page["verify"] as? String ?? "").isEmpty || (page["frames"] as? Int ?? 0) > 0
            // Waiting for the scan stays on the page: leaving it would take the code away before anyone scans.
            if verify || texts.contains(where: { $0.range(of: "扫码|二维码|微信验证|管理员", options: .regularExpression) != nil })
                || page["qr"] as? Bool == true {
                quietSince = nil
                // The code as the page shows it now, every few seconds: sent on when it is new or has changed. Said in
                // words only when no code can be cut (a word sent alongside would race the code and end it).
                let first = !scanning
                if first {
                    scanning = true
                    try? await AgentBrowser.screenshot(s, to: dir.appending(path: "wx-scan.png"))
                }
                if Date().timeIntervalSince(cutAt) > 5, let code = await cutCode(s), code != sent {
                    cutAt = Date()
                    if sent == nil { try? code.write(to: dir.appending(path: "wx-scan-code.png")) }
                    sent = code
                    await scan(code)
                } else if first {
                    progress("公众号要管理员用微信扫码确认，等扫码")
                }
                continue
            }
            if sent != nil {
                sent = nil
                await scan(nil)
            }
            if dialogs.isEmpty {
                quietSince = quietSince ?? Date()
                if Date().timeIntervalSince(quietSince!) > 8 { return nil }
                continue
            }
            quietSince = nil
            if !declared, buttons.contains("无需声明并发表") {
                declared = true
                if await mark(s, "button", text: "无需声明并发表", name: "no-declare") {
                    _ = await AgentBrowser.run(s, ["click", "[data-oneflow=\"no-declare\"]"], timeout: 20)
                }
                continue
            }
            if !quietGo, dialogs.count == 1, let text = texts.first, text.contains("未开启群发通知"),
               !text.contains("已开启"), buttons.contains("继续发表") {
                quietGo = true
                try? await AgentBrowser.screenshot(s, to: dir.appending(path: "wx-quiet-confirm.png"))
                if await mark(s, "button", text: "继续发表", within: dialogs[0]["title"] as? String ?? "", name: "quiet-go") {
                    _ = await AgentBrowser.run(s, ["click", "[data-oneflow=\"quiet-go\"]"], timeout: 20)
                }
                continue
            }
            if texts.contains(where: { $0.contains("发表中") || $0.contains("正在") }) { continue }
            let text = texts.joined(separator: " ")
            if let st = strange, st.text == text {
                if Date().timeIntervalSince(st.since) > 12 {
                    return "点了发表后公众号弹出「\(String(text.prefix(60)))」，没再点。请到公众号后台确认这篇是否发出"
                }
            } else { strange = (text, Date()) }
        }
        return scanning ? "等了十分钟没等到管理员扫码确认，请到公众号后台看看" : "点了发表后页面一直没变，请到公众号后台确认这篇是否发出"
    }

    static func cutCode(_ s: AgentBrowser.Session) async -> Data? {
        guard let c = await js(s, scanCodeJS), let x = c["x"] as? Double, let y = c["y"] as? Double,
              let w = c["width"] as? Double, let h = c["height"] as? Double, w >= 80 else { return nil }
        return try? await AgentBrowser.clip(s, rect: CGRect(x: x - 12, y: y - 12, width: w + 24, height: h + 24), scale: 1)
    }

    static let scanCodeJS = #"""
    (() => {
      const shown = (e) => {
        const r = e.getBoundingClientRect(), st = getComputedStyle(e);
        return r.width >= 80 && r.height >= 80 && st.visibility !== "hidden" && st.display !== "none" && +st.opacity !== 0;
      };
      const e = [...document.querySelectorAll('img[src*="safeqrcode"], .qrcode_scan img, .dialog_wrp img[src*="qrcode"], img[src*="qrcode"], [class*="qrcode" i] img, [class*="qrcode" i] canvas')]
        .filter((e) => !e.closest(".ProseMirror") && shown(e))
        .filter((e) => { const r = e.getBoundingClientRect(); return r.width / r.height > 0.8 && r.width / r.height < 1.25; })
        .sort((a, b) => b.getBoundingClientRect().width - a.getBoundingClientRect().width)[0];
      if (!e) return JSON.stringify({});
      const r = e.getBoundingClientRect();
      return JSON.stringify({ x: r.x, y: r.y, width: r.width, height: r.height });
    })()
    """#

    /// The article's link from 发表记录: the newest one titled `title` (the list is newest first), tried for three minutes
    /// (after a scan it can sit at 发表中 a while).
    private static func record(_ s: AgentBrowser.Session, token: String, title: String) async -> String? {
        var url: String?
        _ = await poll(180, every: 10) {
            try? await AgentBrowser.open(s, "https://mp.weixin.qq.com/cgi-bin/appmsgpublish?sub=list&begin=0&count=10&token=\(token)&lang=zh_CN")
            try? await Task.sleep(for: .seconds(3))
            let r = await js(s, recordJS, ["title": title])
            if let u = r?["url"] as? String, u.range(of: #"^https://mp\.weixin\.qq\.com/s[/?]"#, options: .regularExpression) != nil { url = u }
            return url != nil
        }
        return url
    }

    /// Off the editor without pressing anything more: the 发表 dialog closed, and the draft the editor saved of this post
    /// deleted (found in 草稿箱 by its id and title; nothing else there is touched).
    private static func leave(_ s: AgentBrowser.Session, dir: URL, token: String, title: String, why: String, done: Bool,
                              cancelled: Bool, state: String) async -> Result {
        if !done { try? await AgentBrowser.screenshot(s, to: dir.appending(path: "wx-stopped.png")) }
        _ = await mark(s, ".weui-desktop-dialog__ft button", text: "取消", within: "发表", name: "publish-cancel", jsClick: true)
        try? await Task.sleep(for: .seconds(2))
        let id = await AgentBrowser.url(s).flatMap { u in u.range(of: #"[?&]appmsgid=\d+"#, options: .regularExpression).map { String(u[$0].drop { !$0.isNumber }) } }
        var tidy = "草稿箱里可能留着这一篇的草稿。"
        if let id {
            try? await AgentBrowser.open(s, "https://mp.weixin.qq.com/cgi-bin/appmsg?begin=0&count=10&type=77&action=list_card&token=\(token)&lang=zh_CN")
            if await poll(15, { await js(s, draftJS, ["id": id, "title": title, "step": "find"])?["n"] as? Int == 1 }) {
                _ = await AgentBrowser.run(s, ["hover", "[data-oneflow=\"draft\"]"], timeout: 15)
                try? await Task.sleep(for: .seconds(1))
                if await js(s, draftJS, ["id": id, "title": title, "step": "trash"])?["ok"] as? Bool == true {
                    _ = await AgentBrowser.run(s, ["click", "[data-oneflow=\"draft-trash\"]"], timeout: 15)
                    try? await Task.sleep(for: .seconds(1.5))
                    if await js(s, draftJS, ["id": id, "title": title, "step": "confirm"])?["ok"] as? Bool == true {
                        _ = await AgentBrowser.run(s, ["click", "[data-oneflow=\"draft-confirm\"]"], timeout: 15)
                        try? await Task.sleep(for: .seconds(2.5))
                        try? await AgentBrowser.open(s, "https://mp.weixin.qq.com/cgi-bin/appmsg?begin=0&count=10&type=77&action=list_card&token=\(token)&lang=zh_CN")
                        try? await Task.sleep(for: .seconds(3))
                        if await js(s, draftJS, ["id": id, "title": title, "step": "find"])?["n"] as? Int == 0 { tidy = "这一篇的草稿已删掉。" }
                    }
                }
            }
        } else if done || cancelled {
            tidy = "编辑器还没存草稿。"
        }
        try? await AgentBrowser.screenshot(s, to: dir.appending(path: "wx-tidy.png"))
        await AgentBrowser.close(s)
        let said = why + (why.hasSuffix("。") ? "" : "。") + tidy
        return Result(state: done ? "done" : state, message: said, cancelled: cancelled)
    }

    // MARK: Helpers

    /// Asks `check` every `every` seconds for up to `seconds`.
    private static func poll(_ seconds: Double, every: Double = 1, _ check: () async -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        repeat {
            if await check() { return true }
            try? await Task.sleep(for: .seconds(every))
        } while Date() < end
        return false
    }

    /// Runs one of the scripts below with `args`; they answer JSON text.
    private static func js(_ s: AgentBrowser.Session, _ script: String, _ args: [String: Any] = [:]) async -> [String: Any]? {
        guard let data = try? JSONSerialization.data(withJSONObject: args), let json = String(data: data, encoding: .utf8),
              let r = try? await AgentBrowser.eval(s, script.replacingOccurrences(of: "__ARGS__", with: json)) else { return nil }
        if let t = r as? String { return (try? JSONSerialization.jsonObject(with: Data(t.utf8))) as? [String: Any] }
        return r as? [String: Any]
    }

    /// Marks the one element matching `selector` (and `text`, inside a shown `scope` or the dialog titled `within`) as
    /// `name` for a click by selector; `jsClick` clicks it in the page (a hidden menu's link, a button below the fold of a
    /// tall dialog).
    private static func mark(_ s: AgentBrowser.Session, _ selector: String, text: String? = nil, scope: String? = nil,
                             within: String? = nil, name: String, visible: Bool = true, jsClick: Bool = false,
                             first: Bool = false) async -> Bool {
        var args: [String: Any] = ["sel": selector, "name": name, "visible": visible, "jsClick": jsClick, "first": first]
        if let text { args["text"] = text }
        if let scope { args["scope"] = scope }
        if let within { args["within"] = within }
        return await js(s, markJS, args)?["ok"] as? Bool == true
    }

    // MARK: Scripts

    static let editorsJS = #"""
    (() => JSON.stringify({ n: [...document.querySelectorAll(".ProseMirror")].filter((e) => e.getBoundingClientRect().width > 0).length }))()
    """#

    /// The blocks as HTML pasted into the empty editor, the title typed; answers what each paragraph must read.
    static let fillJS = #"""
    (() => {
      const A = __ARGS__;
      const esc = (s) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
      const html = [], want = [];
      for (const b of A.blocks) {
        const text = String(b.text || "");
        if (b.kind === "heading") {
          const t = text.trim();
          if (t) {
            html.push('<h2 style="text-align:center;font-size:20px;margin-top:40px;margin-bottom:24px"><strong>' + esc(t) + "</strong></h2>");
            want.push(["h2", t]);
          }
          continue;
        }
        let quote = null;
        const flush = () => {
          if (quote && quote.length) html.push("<blockquote>" + quote.map((t) => "<p>" + esc(t) + "</p>").join("") + "</blockquote>");
          quote = null;
        };
        for (const line of text.split("\n")) {
          const m = line.match(/^\s*>\s?(.*)$/);
          if (m) {
            quote = quote || [];
            const t = m[1].trim();
            if (t) { quote.push(t); want.push(["q", t]); }
            continue;
          }
          flush();
          const t = line.trim();
          if (t) { html.push("<p>" + esc(t) + "</p>"); want.push(["p", t]); }
        }
        flush();
      }
      const pms = [...document.querySelectorAll(".ProseMirror")].filter((e) => e.getBoundingClientRect().width > 0);
      if (pms.length < 2) return JSON.stringify({ ok: false, why: "没找到标题和正文编辑框" });
      if (!want.length) return JSON.stringify({ ok: false, why: "正文是空的" });
      const [title, body] = pms;
      const words = (el) => [...el.children].filter((c) => !c.classList.contains("ProseMirror-widget")).map((c) => c.textContent).join("").trim();
      if (title.textContent.trim() || words(body)) return JSON.stringify({ ok: false, why: "编辑器里已经有内容" });
      title.focus();
      document.execCommand("insertText", false, A.title);
      body.focus();
      const dt = new DataTransfer();
      dt.setData("text/html", html.join(""));
      dt.setData("text/plain", want.map((w) => w[1]).join("\n\n"));
      body.dispatchEvent(new ClipboardEvent("paste", { clipboardData: dt, bubbles: true, cancelable: true }));
      return JSON.stringify({ ok: true, want });
    })()
    """#

    /// The title and every paragraph as the editor holds them, against `want`.
    static let checkJS = #"""
    (() => {
      const A = __ARGS__;
      const pms = [...document.querySelectorAll(".ProseMirror")].filter((e) => e.getBoundingClientRect().width > 0);
      if (pms.length < 2) return JSON.stringify({ ok: false });
      const [title, body] = pms;
      const norm = (s) => String(s || "").replace(/ /g, " ").trim();
      const got = [];
      for (const c of body.children) {
        if (c.classList.contains("ProseMirror-widget")) continue;
        if (c.tagName === "BLOCKQUOTE") {
          for (const p of c.children) { const t = norm(p.textContent); if (t) got.push(["q", t]); }
          continue;
        }
        const t = norm(c.textContent);
        if (t) got.push([c.tagName === "H2" ? "h2" : "p", t]);
      }
      const titleOk = norm(title.textContent) === A.title;
      let diff = -1;
      for (let i = 0; i < Math.max(got.length, A.want.length); i++) {
        const g = got[i], w = A.want[i];
        if (!g || !w || g[0] !== w[0] || g[1] !== w[1]) { diff = i; break; }
      }
      const out = { ok: titleOk && diff < 0, title: titleOk, n: got.length };
      if (diff >= 0) out.diff = { at: diff };
      return JSON.stringify(out);
    })()
    """#

    static let summaryJS = #"""
    (() => {
      const d = document.querySelector("#js_description");
      const m = (d && d.parentElement ? d.parentElement.innerText : "").match(/(\d+)\s*\/\s*120/);
      return JSON.stringify({ value: d ? d.value : null, counted: m ? Number(m[1]) : null });
    })()
    """#

    static let markJS = #"""
    (() => {
      const A = __ARGS__;
      const shown = (e) => e.getBoundingClientRect().width > 0;
      document.querySelectorAll('[data-oneflow="' + A.name + '"]').forEach((e) => e.removeAttribute("data-oneflow"));
      let roots = [document];
      if (A.scope) roots = [...document.querySelectorAll(A.scope)].filter(shown);
      if (A.within) {
        roots = [...document.querySelectorAll(".weui-desktop-dialog")].filter((d) => shown(d)
          && ((d.querySelector(".weui-desktop-dialog__title") || {}).innerText || "").trim() === A.within);
      }
      const all = roots.flatMap((r) => [...r.querySelectorAll(A.sel)])
        .filter((e) => (!A.visible || shown(e)) && (A.text == null || (e.innerText || "").trim() === A.text));
      if (all.length !== 1 && !(A.first && all.length)) return JSON.stringify({ ok: false, n: all.length });
      all[0].setAttribute("data-oneflow", A.name);
      if (A.jsClick) all[0].click();
      return JSON.stringify({ ok: true });
    })()
    """#

    /// The image library after the upload: ready when the one picked is the first, named as the file, and 下一步 is on.
    static let pickerJS = #"""
    (() => {
      const A = __ARGS__;
      const d = [...document.querySelectorAll(".weui-desktop-dialog")].find((d) => d.getBoundingClientRect().width > 0
        && ((d.querySelector(".weui-desktop-dialog__title") || {}).innerText || "").trim() === "选择图片");
      if (!d) return JSON.stringify({ ready: false, open: false });
      const items = [...d.querySelectorAll(".weui-desktop-img-picker__item")];
      const picked = items.filter((i) => i.classList.contains("selected")).map((i) => i.innerText.trim());
      const next = [...d.querySelectorAll("button")].find((b) => b.innerText.trim() === "下一步");
      const on = !!next && !next.disabled && !/disabled/.test(next.className);
      const ready = on && picked.length === 1 && picked[0] === A.name && !!items[0] && items[0].classList.contains("selected");
      return JSON.stringify({ ready, open: true, picked });
    })()
    """#

    /// 编辑封面 ready: both crops hold the loaded image.
    static let cropReadyJS = #"""
    (() => {
      const d = [...document.querySelectorAll(".weui-desktop-dialog")].find((d) => d.getBoundingClientRect().width > 0
        && ((d.querySelector(".weui-desktop-dialog__title") || {}).innerText || "").trim() === "编辑封面");
      if (!d) return JSON.stringify({ ready: false, open: false });
      const imgs = [...d.querySelectorAll("img")];
      const ready = !!d.querySelector(".jcrop-holder") && imgs.length > 0 && imgs.every((i) => i.complete && i.naturalWidth > 0);
      return JSON.stringify({ ready, open: true, imgs: imgs.length });
    })()
    """#

    static let coverSetJS = #"""
    (() => {
      const a = document.querySelector("#js_cover_area");
      const shown = [...document.querySelectorAll(".weui-desktop-dialog")].filter((d) => d.getBoundingClientRect().width > 0).length;
      const bg = a ? [...a.querySelectorAll("*")].some((e) => /mmbiz\.qpic\.cn/.test(getComputedStyle(e).backgroundImage)) : false;
      if (bg && a) a.scrollIntoView({ block: "center" });
      return JSON.stringify({ set: bg && !shown });
    })()
    """#

    /// The 发表 dialog: 群发通知 and 定时发表 as their switches hold them, and whether 分组通知 shows (only with 群发通知 on).
    static let publishDialogJS = #"""
    (() => {
      const shown = (e) => e.getBoundingClientRect().width > 0;
      const d = [...document.querySelectorAll(".weui-desktop-dialog")].find((d) => shown(d)
        && ((d.querySelector(".weui-desktop-dialog__title") || {}).innerText || "").trim() === "发表");
      if (!d || !d.querySelector(".publish_container")) return JSON.stringify({ open: false });
      d.setAttribute("data-oneflow", "publish-dialog");
      const rows = [...d.querySelectorAll(".publish_container")];
      const row = (name) => rows.find((r) => ((r.querySelector(".weui-desktop-form__label") || {}).innerText || "").trim() === name);
      const on = (r) => { const i = r && r.querySelector("input.weui-desktop-switch__input"); return i ? i.checked : null; };
      const n = row("群发通知");
      return JSON.stringify({
        open: true,
        notify: n && n.classList.contains("mass_send__notify") ? on(n) : null,
        schedule: on(row("定时发表")),
        groups: d.innerText.includes("分组通知"),
      });
    })()
    """#

    /// What shows after the press: whether the editor is still there, the dialogs, a QR code.
    static let dialogsJS = #"""
    (() => {
      const shown = (e) => e.getBoundingClientRect().width > 0;
      const ds = [...document.querySelectorAll(".weui-desktop-dialog")].filter(shown);
      return JSON.stringify({
        editor: /appmsg_edit/.test(location.href) && [...document.querySelectorAll(".ProseMirror")].some(shown),
        dialogs: ds.map((d) => ({
          title: ((d.querySelector(".weui-desktop-dialog__title") || {}).innerText || "").trim(),
          text: d.innerText.replace(/\s+/g, " ").trim().slice(0, 200),
          buttons: [...d.querySelectorAll("button")].filter(shown).map((b) => b.innerText.trim()).filter(Boolean),
        })),
        qr: [...document.querySelectorAll('img[src*="qrcode"], [class*="qrcode"] img')].some(shown),
        verify: (() => {
          const box = (e) => { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0; };
          const w = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
          const out = [];
          let n;
          while ((n = w.nextNode())) {
            const p = n.parentElement;
            if (!p || p.closest(".ProseMirror, textarea, script, style") || !box(p)) continue;
            const t = n.nodeValue.trim();
            if (t) out.push(t);
          }
          const t = out.join(" ");
          const m = t.match(/微信验证|扫码验证|联系管理员进行验证|管理员.{0,6}(验证|扫码|确认)/);
          return m ? t.slice(Math.max(0, m.index - 10), m.index + 60) : "";
        })(),
        frames: [...document.querySelectorAll("iframe")].filter((f) => {
          const r = f.getBoundingClientRect();
          return r.width >= 150 && r.height >= 150;
        }).length,
      });
    })()
    """#

    static let recordJS = #"""
    (() => {
      const A = __ARGS__;
      const norm = (s) => String(s || "").replace(/ /g, " ").trim();
      const a = [...document.querySelectorAll("a.weui-desktop-mass-appmsg__title")]
        .find((a) => norm((a.innerText || "").split("\n")[0]) === norm(A.title));
      if (!a) return JSON.stringify({ found: false });
      a.scrollIntoView({ block: "center" });
      const row = a.closest(".publish_hover_content");
      return JSON.stringify({ found: true, url: a.href, row: row ? row.innerText.replace(/\s+/g, " ").slice(0, 120) : "" });
    })()
    """#

    /// 草稿箱: `find` marks the card of draft `id` titled `title` (n says how many there are); `trash` its delete icon
    /// (shown on hover); `confirm` the 删除 of the confirmation that opens on the card.
    static let draftJS = #"""
    (() => {
      const A = __ARGS__;
      // The lists write a title's spaces as no-break spaces.
      const norm = (s) => String(s || "").replace(/ /g, " ").trim();
      const cards = [...document.querySelectorAll(".publish_card_container")].filter((c) =>
        c.querySelector('[data-appid="' + A.id + '"]') && (c.innerText || "").split("\n").map(norm).filter(Boolean)[0] === norm(A.title));
      if (A.step === "find") {
        document.querySelectorAll('[data-oneflow="draft"]').forEach((e) => e.removeAttribute("data-oneflow"));
        if (cards.length === 1) cards[0].setAttribute("data-oneflow", "draft");
        return JSON.stringify({ n: cards.length });
      }
      const card = document.querySelector('[data-oneflow="draft"]');
      if (!card || cards.length !== 1 || cards[0] !== card) return JSON.stringify({ ok: false });
      if (A.step === "trash") {
        const b = card.querySelector(".weui-desktop-popover__target a.weui-desktop-icon-btn");
        if (!b) return JSON.stringify({ ok: false });
        b.setAttribute("data-oneflow", "draft-trash");
        return JSON.stringify({ ok: true });
      }
      const bs = [...card.querySelectorAll("button")].filter((b) => (b.innerText || "").trim() === "删除" && b.getBoundingClientRect().width > 0);
      if (bs.length !== 1) return JSON.stringify({ ok: false, n: bs.length });
      bs[0].setAttribute("data-oneflow", "draft-confirm");
      return JSON.stringify({ ok: true });
    })()
    """#
}

private extension WebPublish.Result {
    func with(_ submitted: [String: Any]) -> WebPublish.Result {
        var r = self
        r.submitted = submitted
        return r
    }
}
#endif
