#if targetEnvironment(macCatalyst)
import Foundation

/// What the 小红书 fixed steps read on the page, the web publisher's own reads (ops/mac-publisher/ego/xhs-publish.mjs,
/// checked on the real page). Each answers JSON text; `__ARGS__` is the step's arguments. What is to be
/// clicked is marked `data-oneflow="<name>"` here and clicked by agent-browser as a person would.
extension XhsWeb {
    enum Page {
        /// Puts `name` on `el` alone.
        static let markFn = #"""
        const mark = (el, name) => {
          document.querySelectorAll('[data-oneflow="' + name + '"]').forEach((e) => e.removeAttribute("data-oneflow"));
          el.dataset.oneflow = name;
        };
        const center = (el) => {
          const r = el.getBoundingClientRect();
          const x = r.x + r.width / 2, y = r.y + r.height / 2;
          const hit = document.elementFromPoint(x, y);
          return { x, y, lands: r.width > 0 && r.height > 0 && !!hit && el.contains(hit) };
        };
        const ed = () => document.querySelector(".tiptap.ProseMirror");
        """#

        static func script(_ body: String) -> String { "(async () => { const A = __ARGS__;\n" + markFn + "\n" + body + "\n})()" }

        static let ready = script(#"""
        const f = document.querySelector("input[type=file]");
        if (f) mark(f, "file");
        return JSON.stringify({ login: /login/.test(location.href), file: !!f });
        """#)

        static let titleShown = script(#"""
        const t = document.querySelector("input[placeholder*='标题']");
        if (t) mark(t, "title");
        return JSON.stringify({ ok: !!t && t.getBoundingClientRect().height > 0 });
        """#)

        static let bodyShown = script(#"""
        const e = ed();
        if (e) mark(e, "body");
        return JSON.stringify({ ok: !!e && e.getBoundingClientRect().height > 0 });
        """#)

        /// The photos in: the count (n/18) up to `n`, no thumbnail still spinning (发布 is enabled meanwhile).
        static let uploaded = script(#"""
        const t = document.body.innerText;
        if (/上传失败/.test(t)) return JSON.stringify({ state: "failed" });
        const m = t.match(/(\d+)\s*\/\s*18/);
        const busy = [...document.querySelectorAll("[class*='uploading'], .spinner-red, .progress-container")]
          .some((e) => { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0; });
        return JSON.stringify({ state: !!m && Number(m[1]) >= A.n && !busy && !t.includes("上传中") ? "ok" : "", count: m ? Number(m[1]) : 0 });
        """#)

        /// The cursor to the end of the text with tiptap's own command; where it is, or null when the text has no focus
        /// (then the last line is marked to be clicked).
        static let toEnd = script(#"""
        const el = ed();
        const e = el && el.editor;
        if (!e || !e.commands || !e.commands.focus) return JSON.stringify({ at: null });
        e.commands.focus("end");
        if (el.contains(document.activeElement)) return JSON.stringify({ at: e.state.selection.from });
        const last = el.lastElementChild || el;
        last.scrollIntoView({ block: "center" });
        mark(last, "body-end");
        return JSON.stringify({ at: null });
        """#)

        /// The text without the topics, white space and zero-width marks; and the title. Null text when unreadable.
        static let readBack = script(#"""
        const el = ed();
        const title = (document.querySelector("input[placeholder*='标题']") || {}).value;
        if (!el) return JSON.stringify({ rest: null, title: title == null ? null : title });
        const c = el.cloneNode(true);
        c.querySelectorAll("a.tiptap-topic").forEach((m) => m.remove());
        return JSON.stringify({ rest: (c.textContent || "").replace(/[\s\u200b-\u200d\ufeff]/g, ""), title: title == null ? null : title,
          shown: el.innerText || "" });
        """#)

        static let closeTips = script(#"""
        for (const e of document.querySelectorAll("button, [role=button]")) {
          const r = e.getBoundingClientRect();
          if ((e.innerText || "").trim() === "我知道了" && r.width > 0 && r.height > 0) { e.click(); break; }
        }
        return JSON.stringify({ ok: true });
        """#)

        /// 小红书's suggestions, all of them in order, from the hidden copy the chip row is measured with.
        static let suggested = script(#"""
        const names = (sel) => [...document.querySelectorAll(sel)].map((t) => (t.textContent || "").trim()).filter((t) => t.startsWith("#"));
        const all = names(".tag-group-measure .tag");
        return JSON.stringify({ names: all.length ? all : names(".recommend-topic-wrapper .tag") });
        """#)

        /// How many paragraphs; with `split`, two new lines at the end made with the editor's own command (not Enter).
        static let lines = script(#"""
        const e = ed() && ed().editor;
        if (!e) return JSON.stringify({ n: null });
        const n = e.state.doc.childCount;
        if (A.split) { e.commands.focus("end"); e.commands.splitBlock(); e.commands.splitBlock(); }
        return JSON.stringify({ n });
        """#)

        /// The empty lines made for the topics taken out again when none went on (the text had `keep` paragraphs).
        static let trimTail = script(#"""
        const e = ed() && ed().editor;
        while (e && e.state.doc.childCount > Math.max(1, A.keep)) {
          const doc = e.state.doc, last = doc.lastChild;
          if (!last || last.content.size > 0) break;
          e.commands.deleteRange({ from: doc.content.size - last.nodeSize, to: doc.content.size });
          if (e.state.doc.childCount === doc.childCount) break;
        }
        return JSON.stringify({ ok: true });
        """#)

        /// The topics in the text, by name.
        static let topics = script(#"""
        return JSON.stringify({ names: [...document.querySelectorAll(".tiptap.ProseMirror a.tiptap-topic")].map((a) => {
          try { return JSON.parse(a.dataset.topic || "{}").name || ""; } catch (x) { return (a.textContent || "").replace(/\[话题\]#$/, "").replace(/^#/, ""); }
        }) });
        """#)

        /// Whether all of `typed` went in after `start`.
        static let typed = script(#"""
        const e = ed() && ed().editor;
        const from = e ? e.state.selection.from : 0;
        return JSON.stringify({ ok: !!e && from > A.start && e.state.doc.textBetween(A.start, from).endsWith(A.typed) });
        """#)

        /// What was typed for a topic and not picked, from `start` to the end of that line, when it is plain text.
        static let takeBack = script(#"""
        const e = ed() && ed().editor;
        if (!e || !e.commands.deleteRange || typeof A.start !== "number" || A.start > e.state.doc.content.size) return JSON.stringify({ ok: false });
        const end = e.state.doc.resolve(A.start).end();
        if (end <= A.start) return JSON.stringify({ ok: true });
        let other = false;
        e.state.doc.nodesBetween(A.start, end, (n) => { if (n.isInline && !n.isText) other = true; });
        if (!other) e.commands.deleteRange({ from: A.start, to: end });
        return JSON.stringify({ ok: !other });
        """#)

        /// Keep all lines of each row. Re-find the exact row after the list settles, including its description.
        static let topicRows = script(#"""
        const box = document.querySelector("#creator-editor-topic-container");
        const items = box && box.getBoundingClientRect().height ? [...box.querySelectorAll(".item")] : [];
        if (!A.row) return JSON.stringify({ rows: items.map(it => it.innerText) });
        const item = items.find(it => it.innerText === A.row);
        if (!item) return JSON.stringify({ ok: false });
        item.scrollIntoView({ block: "nearest" });
        const target = item.querySelector(".name") || item;
        const { x, y } = center(target);
        const lands = item.contains(document.elementFromPoint(x, y));
        if (lands) mark(target, "topic");
        return JSON.stringify({ ok: lands });
        """#)

        /// The text as it is to go out: the editor's own document (topics with their ids) and the title.
        static let textOf = script(#"""
        const e = ed() && ed().editor;
        const title = (document.querySelector("input[placeholder*='标题']") || {}).value;
        return JSON.stringify({ text: e && typeof title === "string" ? JSON.stringify(e.getJSON()) + "\u0001" + title : null,
          count: document.querySelectorAll(".tiptap.ProseMirror a.tiptap-topic").length });
        """#)

        static let visibilityCurrent = script(#"""
        const shown = (e) => { const r = e.getBoundingClientRect(), s = getComputedStyle(e);
          return r.width > 0 && r.height > 0 && s.visibility !== "hidden" && s.display !== "none"; };
        const labels = ["公开可见", "仅自己可见", "仅互关好友可见"];
        const boxes = [...document.querySelectorAll(".d-select-wrapper")]
          .filter((e) => shown(e) && !e.closest(".d-dropdown-content"))
          .map((e) => ({ e, text: (e.innerText || "").replace(/\s+/g, " ").trim() }))
          .filter((v) => labels.includes(v.text));
        // It sits below the window once the photos are in, where a click does not open it: brought up first.
        if (boxes.length === 1) { mark(boxes[0].e, "visibility"); boxes[0].e.scrollIntoView({ block: "center" }); }
        return JSON.stringify({ count: boxes.length, text: boxes.length === 1 ? boxes[0].text : null });
        """#)

        /// The open menu's option saying exactly `want`, marked (the closed menu keeps its options, at no size).
        static let visibilityOption = script(#"""
        const options = [...document.querySelectorAll(".d-dropdown-content .name")].filter((e) => {
          const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0 && (e.textContent || "").trim() === A.want; });
        if (options.length === 1) mark(options[0], "visibility-option");
        return JSON.stringify({ count: options.length });
        """#)

        /// The publish page's 「草稿箱(2)」 (its icon and the count can sit inside it): the innermost element saying so.
        static let draftButton = script(#"""
        const visible = (e) => { const r = e.getBoundingClientRect(), s = getComputedStyle(e);
          return r.width > 0 && r.height > 0 && s.visibility !== "hidden" && s.display !== "none"; };
        const says = (e) => /^草稿箱\s*(\(\d+\))?$/.test((e.textContent || "").trim());
        const items = [...document.querySelectorAll("a, button, [role=button], span, div")]
          .filter((e) => visible(e) && says(e) && ![...e.querySelectorAll("*")].some((c) => says(c) && visible(c)));
        if (items.length === 1) mark(items[0], "drafts");
        return JSON.stringify({ count: items.length, total: Number((document.body.innerText.match(/草稿箱\((\d+)\)/) || [])[1] || 0) });
        """#)

        static let draftRows = script(#"""
        const visible = (e) => { const r = e.getBoundingClientRect(), s = getComputedStyle(e);
          return r.width > 0 && r.height > 0 && s.visibility !== "hidden" && s.display !== "none"; };
        // The list is in once its own count (图文笔记(n)) shows and that many rows do: not before it has come.
        const m = document.body.innerText.match(/图文笔记\((\d+)\)/), count = m ? Number(m[1]) : null;
        const rows = [...document.querySelectorAll("span, div")].filter((e) => visible(e) && !e.childElementCount && (e.textContent || "").trim() === "删除")
          .map((del) => { let row = del.parentElement;
            for (let i = 0; i < 6 && row && !/保存于/.test(row.innerText || ""); i++) row = row.parentElement;
            const lines = (row?.innerText || "").split("\n").map((s) => s.trim()).filter(Boolean);
            return row ? { key: `${lines[0] || ""}|${lines.find((s) => s.startsWith("保存于")) || ""}`, title: lines[0] || "" } : null;
          }).filter(Boolean);
        return JSON.stringify({ count, rows, ready: count !== null && rows.length === count });
        """#)

        static let draftDelete = script(#"""
        const visible = (e) => { const r = e.getBoundingClientRect(), s = getComputedStyle(e);
          return r.width > 0 && r.height > 0 && s.visibility !== "hidden" && s.display !== "none"; };
        const matches = [...document.querySelectorAll("span, div")].filter((e) => visible(e) && !e.childElementCount && (e.textContent || "").trim() === "删除")
          .map((del) => { let row = del.parentElement;
            for (let i = 0; i < 6 && row && !/保存于/.test(row.innerText || ""); i++) row = row.parentElement;
            const lines = (row?.innerText || "").split("\n").map((s) => s.trim()).filter(Boolean);
            return { del, key: `${lines[0] || ""}|${lines.find((s) => s.startsWith("保存于")) || ""}` };
          }).filter((v) => v.key === A.key);
        if (matches.length === 1) mark(matches[0].del, "draft-delete");
        return JSON.stringify({ count: matches.length });
        """#)

        /// The confirmation's own 删除 (or 确定): a small pop-up beside the row with 取消 and 删除 and no title, so the
        /// one such button that is not a draft row's (ops/mac-publisher/ego/xhs-publish.mjs).
        static let draftConfirm = script(#"""
        const visible = (e) => { const r = e.getBoundingClientRect(), s = getComputedStyle(e);
          return r.width > 0 && r.height > 0 && s.visibility !== "hidden" && s.display !== "none"; };
        const inRow = (e) => { for (let k = 0; k < 7 && e; k++, e = e.parentElement) if (/保存于/.test(e.innerText || "")) return true; return false; };
        const buttons = [...document.querySelectorAll("button, [role=button], span, div")]
          .filter((e) => visible(e) && !e.childElementCount && ["删除", "确定", "确认"].includes((e.textContent || "").trim()) && !inRow(e));
        if (buttons.length === 1) mark(buttons[0], "draft-confirm");
        return JSON.stringify({ count: buttons.length });
        """#)

        /// Waits until nothing on the page scrolls any more, across animation frames (tiptap scrolls a frame later).
        static let settle = script(#"""
        const read = () => new Promise((done) => {
          const r = () => {
            const pos = [scrollX, scrollY];
            for (const e of document.querySelectorAll("*")) if (e.scrollTop || e.scrollLeft) pos.push(e.scrollTop, e.scrollLeft);
            return pos.join(",");
          };
          const t = setTimeout(() => done(r()), 300);
          requestAnimationFrame(() => requestAnimationFrame(() => { clearTimeout(t); done(r()); }));
        });
        let last = null, steady = 0;
        const deadline = Date.now() + 3000;
        while (Date.now() < deadline && steady < 2) {
          const now = await read();
          steady = now === last ? steady + 1 : 0;
          last = now;
        }
        return JSON.stringify({ ok: steady >= 2 });
        """#)
    }
}
#endif
