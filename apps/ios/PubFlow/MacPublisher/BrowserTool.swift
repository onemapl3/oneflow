#if targetEnvironment(macCatalyst)
import Foundation

/// What the model is handed on the Mac: agent-browser's own commands, one account's browser, nothing else (the `ab` wrapper
/// of ops/mac-publisher/model, moved into the app). It may not run scripts in the page, read cookies or saved logins, close the
/// browser or switch profiles; while a run only fills (试运行, and always before the final check), clicks on publish /
/// logout / delete controls are refused and said so.
final class BrowserTool: @unchecked Sendable {
    let session: AgentBrowser.Session
    @MainActor var attemptedRecommendations: [String] = []
    /// Fill only: the final buttons are refused.
    let fillOnly: Bool
    /// Where screenshots the model asks for are kept (the job's folder).
    let folder: URL
    /// The files of this post the model may upload, by full path.
    let files: Set<String>
    /// Each call and what came of it, one line each, for the run's log.
    private(set) var log: [String] = []
    /// Everything the browser printed back, in full (not what the model said): a link the model reports must be in here.
    private(set) var transcript = ""
    private(set) var refused = 0
    private(set) var calls = 0
    private var names: [String: String] = [:]
    private let lock = NSLock()

    #if PUBFLOW_TESTING
    /// A 试运行's 收尾 (WebPublish.tidyUp): discarding what the platform kept of this post (放弃, 删除) may be clicked;
    /// final buttons, saving, logging out and emptying a whole box still may not.
    let tidying: Bool
    #endif

    init(session: AgentBrowser.Session, fillOnly: Bool, tidying: Bool = false, folder: URL, files: [URL]) {
        self.session = session
        self.fillOnly = fillOnly
        #if PUBFLOW_TESTING
        self.tidying = tidying
        #endif
        self.folder = folder
        self.files = Set(files.map(\.path))
    }

    static let name = "browser"
    static let description = """
    Run one agent-browser command in this account's own browser (already logged in). Pass the command and its arguments as \
    separate strings, e.g. ["open","https://…"], ["snapshot","-i"], ["click","@e3"], ["fill","@e3","文字"], ["type","@e3","文字"], \
    ["keyboard","type","文字"], ["press","Enter"], ["upload","input[type=file]","/path/a.jpg","/path/b.jpg"], ["select","@e3","值"], \
    ["check","@e3"], ["scroll","down","600"], ["wait","2000"], ["wait","@e3"], ["get","text","@e3"], ["find","text","草稿箱","click"], \
    ["screenshot"], ["back"], ["reload"], ["tab","list"]. Refs (@eN) are valid only from the latest snapshot.
    """
    static let schema: [String: Any] = [
        "type": "object",
        "properties": ["args": ["type": "array", "items": ["type": "string"], "description": "agent-browser command and arguments"]],
        "required": ["args"],
    ]

    private static let blocked: Set<String> = ["eval", "close", "quit", "exit", "connect", "cookies", "storage", "state", "auth",
        "profiles", "install", "upgrade", "doctor", "dashboard", "chat", "mouse", "download", "pdf", "pushstate", "react",
        "profiler", "stream", "session", "skills", "network", "set", "trace", "record", "inspect", "clipboard", "confirm", "deny",
        "batch", "addinitscript", "removeinitscript", "vitals", "diff"]
    private static let clicks: Set<String> = ["click", "dblclick", "check", "uncheck", "hover", "focus", "press"]
    /// The final buttons of the six platforms, and anything that logs out, deletes or switches accounts.
    static let forbidden = try! NSRegularExpression(pattern:
        "^(发布|发表|立即发布|立即投稿|投稿|发帖|全部发帖|发推|回复|发送|群发|定时发表|保存并群发|Post|Post all|Tweet|Reply|Publish|Submit|保存为草稿|保存草稿|存草稿|暂存离开)$|退出|登出|Log ?out|Sign out|删除|注销|切换账号|解绑|Delete|Remove account")

    /// The model's call; the answer is what agent-browser printed, or why it was not run. A screenshot comes back as a JPEG.
    func perform(_ args: [String]) async -> (text: String, jpeg: Data?, isError: Bool) {
        lock.withLock { calls += 1 }
        guard let cmd = args.first?.lowercased(), !cmd.isEmpty else { return note(args, "参数为空", error: true) }
        if Self.blocked.contains(cmd) || cmd.hasPrefix("-") {
            return note(args, "「\(cmd)」在这里不能用", error: true)
        }
        if cmd == "find", args.contains(where: { ["click", "dblclick", "check"].contains($0.lowercased()) }), fillOnly {
            // find <locator> <value> click: the value names the control.
            if args.count >= 3, matches(args[2]) { return refuse(args, args[2]) }
        }
        if cmd == "upload" {
            let paths = args.dropFirst(2)
            if paths.isEmpty { return note(args, "upload 要给出元素和文件", error: true) }
            if let bad = paths.first(where: { !files.contains($0) }) { return note(args, "只能上传这条稿的文件，\(bad) 不在其中", error: true) }
            let direct = await AgentBrowser.run(session, args, timeout: 600)
            if direct.ok { return note(args, direct.out.isEmpty ? "完成" : direct.out, error: false) }
            // No file input there: the element is a button that opens a file chooser (B站's 图片, for one).
            return await viaChooser(args, target: args[1], paths: Array(paths), direct: direct)
        }
        if fillOnly, Self.clicks.contains(cmd), cmd != "press", args.count >= 2 {
            let target = args[1]
            let label = target.hasPrefix("@") ? await name(of: String(target.dropFirst())) : target
            if let label, matches(label) { return refuse(args, label) }
        }
        if cmd == "press", fillOnly, args.count >= 2, args[1].lowercased() == "enter" {
            // Enter in a focused final button would press it: only when the focus is not on one.
            if let focused = try? await AgentBrowser.eval(session, "(document.activeElement?.innerText||document.activeElement?.value||'').trim().slice(0,40)") as? String,
               matches(focused) { return refuse(args, focused) }
        }
        if cmd == "screenshot" {
            let file = folder.appending(path: "step-\(calls).jpg")
            let r = await AgentBrowser.run(session, ["screenshot", "--screenshot-format", "jpeg", "--screenshot-quality", "60", file.path], timeout: 30)
            let jpeg = try? Data(contentsOf: file)
            return note(args, r.ok ? "截图如下" : r.lastLine, jpeg: jpeg, error: !r.ok || jpeg == nil)
        }
        if ["click", "dblclick", "check", "uncheck", "hover"].contains(cmd), args.count >= 2, args[1].hasPrefix("@") {
            _ = await AgentBrowser.run(session, ["scrollintoview", args[1]], timeout: 30)
        }
        let r = await AgentBrowser.run(session, args, timeout: cmd == "upload" ? 600 : cmd == "wait" ? 120 : 60)
        if cmd == "snapshot" { remember(r.out) }
        var text = (r.out + (r.err.isEmpty ? "" : "\n" + r.err)).trimmingCharacters(in: .whitespacesAndNewlines)
        if r.timedOut { text = "超时，没有回应。" + text }
        if text.count > 40000 { text = String(text.prefix(40000)) + "\n…（后面省略）" }
        return note(args, text.isEmpty ? (r.ok ? "完成" : "失败") : text, error: !r.ok)
    }

    /// Pages whose upload button opens the system's file chooser straight away (a file input made on the spot, never in the
    /// page) cannot be given files by agent-browser, which only fills inputs in the page. So before clicking the button,
    /// the page is made to keep such an input (in the page, marked) instead of opening the chooser; the files go to it,
    /// and the page's own change handler takes them as if picked by hand.
    private static let keepChooser = """
    (() => {
      document.querySelectorAll('[data-oneflow-chooser]').forEach(e => e.removeAttribute('data-oneflow-chooser'));
      if (window.__oneflowChooser) return true;
      window.__oneflowChooser = true;
      const keep = (el) => {
        if (!(el instanceof HTMLInputElement) || el.type !== 'file') return false;
        el.setAttribute('data-oneflow-chooser', '1');
        if (!el.isConnected) { el.style.display = 'none'; document.body.appendChild(el); }
        return true;
      };
      const click = HTMLInputElement.prototype.click;
      HTMLInputElement.prototype.click = function () { if (!keep(this)) return click.call(this); };
      const pick = HTMLInputElement.prototype.showPicker;
      if (pick) HTMLInputElement.prototype.showPicker = function () { if (!keep(this)) return pick.call(this); };
      return true;
    })()
    """
    /// After the click: the kept input (or, when the page had one all along, its file input) and whether it takes several.
    private static let findChooser = """
    (() => {
      let el = document.querySelector('input[type=file][data-oneflow-chooser]');
      if (!el) {
        const all = [...document.querySelectorAll('input[type=file]')];
        el = all.find(i => /image|jpe?g|png/i.test(i.accept)) || all[0];
        if (el) el.setAttribute('data-oneflow-chooser', '1');
      }
      return el ? { ok: true, multiple: el.multiple } : { ok: false };
    })()
    """

    private func viaChooser(_ args: [String], target: String, paths: [String], direct: Spawn.Result) async -> (text: String, jpeg: Data?, isError: Bool) {
        if fillOnly {
            let label = target.hasPrefix("@") ? await name(of: String(target.dropFirst())) : target
            if let label, matches(label) { return refuse(args, label) }
        }
        guard (try? await AgentBrowser.eval(session, Self.keepChooser)) != nil else {
            return note(args, "上传失败：" + direct.lastLine, error: true)
        }
        let click = await AgentBrowser.run(session, ["click", target], timeout: 60)
        guard click.ok else { return note(args, "「\(target)」不是上传框，点它也没成：\(click.lastLine)", error: true) }
        var found: [String: Any]?
        for _ in 0..<10 {
            found = (try? await AgentBrowser.eval(session, Self.findChooser)) as? [String: Any]
            if found?["ok"] as? Bool == true { break }
            try? await Task.sleep(for: .milliseconds(300))
        }
        guard found?["ok"] as? Bool == true else {
            return note(args, "点了「\(target)」，没有弹出选文件框，页面上也没有上传框。换成真正的上传按钮再试，或先 screenshot 看看。", error: true)
        }
        let multiple = found?["multiple"] as? Bool ?? true
        let send = multiple ? paths : Array(paths.prefix(1))
        let r = await AgentBrowser.run(session, ["upload", "[data-oneflow-chooser]"] + send, timeout: 600)
        guard r.ok else { return note(args, "上传失败：" + r.lastLine, error: true) }
        var text = "已点「\(target)」并把 \(send.count) 个文件交给它弹出的选文件框。等缩略图出来后核对张数。"
        if send.count < paths.count {
            text += "这个上传框一次只收一个文件：只传了第一个，剩下的 \(paths.count - send.count) 个用同样的办法逐个再传（按顺序）。"
        }
        return note(args, text, error: false)
    }

    #if PUBFLOW_TESTING
    /// While tidying: the final buttons and saving as above, logging out or switching accounts, and anything that empties
    /// more than one thing at once.
    static let forbiddenWhileTidying = try! NSRegularExpression(pattern:
        "^(发布|发表|立即发布|立即投稿|投稿|发帖|全部发帖|发推|回复|发送|群发|定时发表|保存并群发|Post|Post all|Tweet|Reply|Publish|Submit|保存为草稿|保存草稿|存草稿|暂存离开|继续编辑)$|退出|登出|Log ?out|Sign out|注销|切换账号|解绑|Remove account|清空|全部删除|批量|Delete all")

    #endif

    private func matches(_ label: String) -> Bool {
        let s = label.trimmingCharacters(in: .whitespacesAndNewlines)
        #if PUBFLOW_TESTING
        let rule = tidying ? Self.forbiddenWhileTidying : Self.forbidden
        #else
        let rule = Self.forbidden
        #endif
        return rule.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// The accessible name of a ref from the model's latest snapshot (one more snapshot when it is not there).
    private func name(of ref: String) async -> String? {
        if let n = lock.withLock({ names[ref] }) { return n }
        let r = await AgentBrowser.run(session, ["snapshot", "-i"], timeout: 30)
        remember(r.out)
        return lock.withLock { names[ref] }
    }

    /// `- button "发布" [ref=e12]`: the names in quotes, by ref.
    private func remember(_ snapshot: String) {
        var found: [String: String] = [:]
        for line in snapshot.split(separator: "\n") {
            guard let refRange = line.range(of: #"\[ref=(e\d+)\]"#, options: .regularExpression) else { continue }
            let ref = line[refRange].dropFirst(5).dropLast()
            let quoted = line.split(separator: "\"", omittingEmptySubsequences: false)
            found[String(ref)] = quoted.count >= 3 ? String(quoted[1]) : String(line)
        }
        lock.withLock { names = found }
    }

    private func refuse(_ args: [String], _ label: String) -> (text: String, jpeg: Data?, isError: Bool) {
        lock.withLock { refused += 1 }
        #if PUBFLOW_TESTING
        if tidying {
            return note(args, "已拒绝：「\(label)」是最终按钮、保存、退出或一次清掉多份的按钮。收尾只放弃或删掉这一单自己的东西，不要点它。", error: true)
        }
        #endif
        return note(args, "已拒绝：「\(label)」是最终按钮或退出、删除类按钮。这次只填写，不要点它；填好就停下并按要求回报。", error: true)
    }

    private func note(_ args: [String], _ text: String, jpeg: Data? = nil, error: Bool) -> (text: String, jpeg: Data?, isError: Bool) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = "\(stamp) \(args.joined(separator: " ").prefix(200)) → \(text.replacingOccurrences(of: "\n", with: " ").prefix(160))"
        lock.withLock {
            log.append(line)
            if !error {
                transcript += text + "\n"
                if transcript.count > 600_000 { transcript = String(transcript.suffix(400_000)) }
            }
        }
        return (text, jpeg, error)
    }
}
#endif
