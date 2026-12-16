// ego-browser script, run by worker.mjs: one Xiaohongshu note, images or, with D.mode "video", one video (D.video).
// D is filled in by the worker. With D.dry it fills everything, takes a screenshot and leaves without publishing.
const D = __DATA__;
__NATIVE_SCHEDULE__
const VIDEO = D.mode === "video";
const SUGGEST = D.suggest !== false;
const PUBLISH_URL = `https://creator.xiaohongshu.com/publish/publish?source=official&from=tab_switch&target=${VIDEO ? "video" : "image"}`;
// When this run began: the draft it leaves behind is the one saved after this (dropDrafts).
const RUN_START = D.cleanup?.since ?? Date.now();
__FIND_TEXT__
__FIT__
const out = (v) => console.log(JSON.stringify(v));
let snaps = 0;
const snap = (page, what) => D.dry
  ? page.screenshot({ path: D.shot.replace(/\.png$/, `-${String(++snaps).padStart(2, "0")}-${what}.png`) }).catch(() => {}) : null;
const SPACE = D.accountSpace ?? D.space ?? "pubflow 发布";
const entry = (await listTaskSpaces()).find(s => s.name === SPACE);
if (D.profileId && entry?.profileId !== D.profileId) {
  out({ state: "failed", message: "账号空间和浏览器资料对不上，没发" });
  process.exit(0);
}
const handed = entry?.ownership === "agentDelegatedToUser" ? entry : null;
// A standalone dry run in an explicitly named space stops at a handoff; the worker's default-space retry is unchanged.
if (handed && D.dry === true && D.space != null) {
  out({ state: "needs_user", handoff: true, message: `ego lite 已把「${SPACE}」交给本人，试运行已停下` });
  process.exit(0);
}
let task;
try {
  task = handed ? await takeOverTaskSpace(handed.id) : await taskSpace(SPACE) /* the account space exists and was matched to D.profileId above; ego refuses profileId for it */;
} catch (e) {
  console.error(String(e));
  out(handed
    ? { state: "needs_user", handoff: true, attention: "browser_in_use", message: (D.machine || "发布机") + " 的浏览器正在被人操作，操作完会自动接回" }
    : { state: "failed", message: `ego lite 打不开「${SPACE}」：${String(e?.message || e).slice(0, 100)}` });
  process.exit(0);
}

// Who can see the note: 更多设置 → 公开可见 / 仅自己可见 / 仅互关好友可见 (a select inside the closed shadow root).
// Test posts go out as 仅自己可见. When the choice cannot be confirmed on the page, the note is not published.
const VIS = { private: "仅自己可见", friends: "仅互关好友可见" };
async function setVisibility(page, want) {
  const label = VIS[want];
  if (!label) return { ok: true };
  const reveal = async (box) => {
    await page.cdp("DOM.scrollIntoViewIfNeeded", { backendNodeId: box.ids[1] }).catch(() => {});
    await page.waitForTimeout(500);
  };
  let [cur] = await findTextBox(page, "公开可见");
  if (!cur) {
    // 更多设置 may be folded.
    let [more] = await findTextBox(page, "更多设置");
    if (more) {
      await reveal(more);
      [more] = await findTextBox(page, "更多设置");
      if (more) await page.mouse.click(more.x, more.y, { label: "more settings" });
      await page.waitForTimeout(800);
    }
    [cur] = await findTextBox(page, "公开可见");
  }
  if (!cur) return { ok: false, why: "没找到可见范围的设置" };
  await reveal(cur);
  [cur] = await findTextBox(page, "公开可见");
  if (!cur || !(await clickLands(page, cur))) return { ok: false, why: "可见范围的设置被挡住了" };
  await page.mouse.click(cur.x, cur.y, { label: "visibility menu" });
  await page.waitForTimeout(900);
  const opt = (await findTextBox(page, label)).find((b) => b.y > 0);
  if (!opt || !(await clickLands(page, opt))) {
    await page.keyboard.press("Escape");
    return { ok: false, why: `可见范围菜单里没有「${label}」` };
  }
  await page.mouse.click(opt.x, opt.y, { label });
  // The menu closes with an animation; until then its 公开可见 option is still on screen.
  const { h } = await page.info();
  const onScreen = async (t) => (await findTextBox(page, t)).filter((b) => b.y > 0 && b.y < h).length;
  for (let i = 0; i < 8; i++) {
    await page.waitForTimeout(500);
    if (!(await onScreen("公开可见")) && (await onScreen(label))) return { ok: true };
  }
  return { ok: false, why: `选了「${label}」，但页面上没变过来` };
}

const MAX_TOPICS = 10;
const bare = (s) => String(s || "").replace(/^#+/, "").replace(/\s+/g, "");
const same = (a, b) => bare(a).toLowerCase() === bare(b).toLowerCase();
// White space and zero-width marks out: texts compared however the editor lays out their lines.
const squash = (s) => String(s || "").replace(/[\s\u200b-\u200d\ufeff]/g, "");
// The text without the topics picked (a.tiptap-topic), white space and zero-width marks: what is left must be the text as
// typed, so a #name that did not go on and was not taken back shows here. Null when it cannot be read.
const rest = (page) => page.evaluate(() => {
  const el = document.querySelector(".tiptap.ProseMirror");
  if (!el) return null;
  const c = el.cloneNode(true);
  c.querySelectorAll("a.tiptap-topic").forEach((m) => m.remove());
  return (c.textContent || "").replace(/[\s\u200b-\u200d\ufeff]/g, "");
}).catch(() => null);
// The topics in the text now, by name (a picked topic is a.tiptap-topic with data-topic {id, name}).
const topicNames = (page) => page.evaluate(() => [...document.querySelectorAll(".tiptap.ProseMirror a.tiptap-topic")].map((a) => {
  try { return JSON.parse(a.dataset.topic || "{}").name || ""; } catch { return (a.textContent || "").replace(/\[话题\]#$/, "").replace(/^#/, ""); }
})).catch(() => []);

// The cursor to the end of the text and the focus in it, with tiptap's own command (the editor keeps itself on its
// element). Something else may hold the focus (a closed drawer hands it back to its button): then a click into the
// last line first. Returns where the cursor is, or null when the text cannot get the focus: nothing is typed then.
async function toEnd(page) {
  for (let i = 0; i < 3; i++) {
    const at = await page.evaluate(() => {
      const el = document.querySelector(".tiptap.ProseMirror");
      const ed = el?.editor;
      if (!ed?.commands?.focus) return null;
      ed.commands.focus("end");
      return el.contains(document.activeElement) ? ed.state.selection.from : null;
    }).catch(() => null);
    if (at !== null) return at;
    const line = await page.evaluate(() => {
      const el = document.querySelector(".tiptap.ProseMirror");
      const last = el?.lastElementChild || el;
      if (!last) return null;
      last.scrollIntoView({ block: "center" });
      const r = last.getBoundingClientRect();
      return r.width ? { x: r.right - 6, y: r.top + r.height / 2 } : null;
    }).catch(() => null);
    if (line) await page.mouse.click(line.x, line.y, { label: "note text" });
    await page.waitForTimeout(500);
  }
  return null;
}

async function settle(page) {
  let last = null;
  const deadline = Date.now() + 3000;
  let steady = 0;
  for (; Date.now() < deadline && steady < 2;) {
    let timer;
    const now = await Promise.race([new Promise((r) => { timer = setTimeout(() => r(null), Math.max(deadline - Date.now(), 0) + 100); }),
      page.evaluate(() => new Promise((done) => {
      const read = () => {
        const pos = [scrollX, scrollY];
        for (const e of document.querySelectorAll("*")) if (e.scrollTop || e.scrollLeft) pos.push(e.scrollTop, e.scrollLeft);
        return pos.join(",");
      };
      const t = setTimeout(() => done(read()), 300);
      requestAnimationFrame(() => requestAnimationFrame(() => { clearTimeout(t); done(read()); }));
    })).catch(() => null)]);
    clearTimeout(timer);
    steady = now !== null && now === last ? steady + 1 : 0;
    last = now;
  }
  // What is clicked after this is still checked at its point right before the click.
  return steady >= 2;
}

// 「创建合集」 (opened when a click lands on 加入合集 instead of what was meant) is closed with its 取消, never 创建并加入,
// which would make a 合集 on the account; Escape when 取消 cannot be told. "none" (there was none), "closed", or "open"
// (it stays: 发布 is then covered and the note does not go).
async function dismissCollectionDialog(page) {
  // "none", "present" (取消 pressed), "unclear" (present, no one 取消: Escape), or null when the page could not be read.
  const step = (act) => page.evaluate((act) => {
    const shown = (e) => {
      const b = e.getBoundingClientRect();
      const s = getComputedStyle(e);
      return b.width > 0 && b.height > 0 && s.visibility !== "hidden" && s.display !== "none";
    };
    const boxes = [...document.querySelectorAll("[class*=modal], [role=dialog]")]
      .filter((e) => shown(e) && /创建合集/.test(e.innerText || "") && /合集名称/.test(e.innerText || ""));
    if (!boxes.length) return "none";
    if (!act) return "present";
    const box = boxes.find((b) => !boxes.some((o) => o !== b && b.contains(o)));
    const cancel = [...box.querySelectorAll("button, [role=button]")].filter((b) => shown(b) && (b.innerText || "").trim() === "取消");
    if (cancel.length !== 1) return "unclear";
    cancel[0].click();
    return "present";
  }, act).catch(() => null);
  let acted = false;
  for (let i = 0; i < 4; i++) {
    const r = await step(true);
    if (r === "none") return acted ? "closed" : "none";
    if (r === "unclear") await page.keyboard.press("Escape");
    if (r) acted = true;
    await page.waitForTimeout(700);
  }
  return (await step(false)) === "none" ? (acted ? "closed" : "none") : "open";
}

// 小红书's suggestions for this note, worked out from the pictures and the text. All of them, in order, are in the
// hidden copy the chip row under the editor is measured with (.tag-group-measure; the row shows a few, 更多 the rest).
// The first ones shown are general until the pictures are read: wait until the list stops changing.
async function suggested(page) {
  const read = () => page.evaluate(() => {
    const names = (sel) => [...document.querySelectorAll(sel)].map((t) => (t.textContent || "").trim()).filter((t) => t.startsWith("#"));
    const all = names(".tag-group-measure .tag");
    return all.length ? all : names(".recommend-topic-wrapper .tag");
  }).catch(() => []);
  await page.waitForTimeout(3000);
  let list = await read();
  for (let i = 0, steady = 0; i < 15 && steady < 3; i++) {
    await page.waitForTimeout(1000);
    const now = await read();
    steady = now.join("|") === list.join("|") ? steady + 1 : 0;
    list = now;
  }
  return [...new Set(list.map(bare).filter(Boolean))];
}

async function takeBack(page, start) {
  await page.keyboard.press("Escape");
  await page.evaluate((start) => {
    const ed = document.querySelector(".tiptap.ProseMirror")?.editor;
    if (!ed?.commands?.deleteRange || typeof start !== "number" || start > ed.state.doc.content.size) return;
    const end = ed.state.doc.resolve(start).end();
    if (end <= start) return;
    let other = false;
    ed.state.doc.nodesBetween(start, end, (n) => { if (n.isInline && !n.isText) other = true; });
    if (!other) ed.commands.deleteRange({ from: start, to: end });
  }, start).catch(() => {});
}

// One topic, typed as #name at the end of the text and picked from 小红书's list by its exact name. An existing topic
// shows its views on the second line ("33.8亿浏览"); a name with no topic yet is offered as "#名字 / 新建话题", picked
// only when publishing (a dry run must not make topics on the account). Anything else is not clicked, nor a row with
// something lying over it. "ok", "new" (a dry run that would make it), "missing" (what was typed is taken back out of
// the text), or "stuck": another topic went on with the click, which is not plain text to take back (the note does not
// go).
async function addTopic(page, name) {
  const typed = "#" + name;
  // The topics on the note before: what one click brings on must be this one alone.
  const beforeNames = await topicNames(page);
  // The text must have taken all of #name (the focus can move away while typing): else it is taken back and typed again.
  let start = null;
  let landed = false;
  for (let attempt = 0; attempt < 2 && !landed; attempt++) {
    if (attempt) {
      await takeBack(page, start);
      await page.waitForTimeout(800);
    }
    start = await toEnd(page);
    if (start === null) return "missing";
    await page.keyboard.type(typed, { delay: 50 });
    for (let i = 0; i < 4 && !landed; i++) {
      await page.waitForTimeout(300);
      landed = await page.evaluate(({ start, typed }) => {
        const ed = document.querySelector(".tiptap.ProseMirror")?.editor;
        const from = ed?.state.selection.from ?? 0;
        return from > start && ed.state.doc.textBetween(start, from).endsWith(typed);
      }, { start, typed }).catch(() => false);
    }
  }
  if (!landed) {
    await takeBack(page, start);
    return "missing";
  }
  let item = null;
  for (let i = 0; i < 20 && !item; i++) {
    await page.waitForTimeout(400);
    item = await page.evaluate((want) => {
      const n = (s) => String(s || "").replace(/^#+/, "").replace(/\s+/g, "").toLowerCase();
      const box = document.querySelector("#creator-editor-topic-container");
      if (!box || !box.getBoundingClientRect().height) return null;
      for (const it of box.querySelectorAll(".item")) {
        const [first = "", second = ""] = (it.innerText || "").split("\n").map((s) => s.trim());
        if (n(first) !== n(want)) continue;
        it.scrollIntoView({ block: "nearest" });
        const r = it.getBoundingClientRect();
        const x = r.x + r.width / 2, y = r.y + r.height / 2;
        const hit = document.elementFromPoint(x, y);
        return { x, y, fresh: second === "新建话题", known: /浏览/.test(second), lands: !!hit && it.contains(hit) };
      }
      return null;
    }, name).catch(() => null);
  }
  const still = item && await page.evaluate(({ want, x, y }) => {
    const n = (s) => String(s || "").replace(/^#+/, "").replace(/\s+/g, "").toLowerCase();
    const it = document.elementFromPoint(x, y)?.closest("#creator-editor-topic-container .item");
    if (!it) return null;
    const [first = "", second = ""] = (it.innerText || "").split("\n").map((s) => s.trim());
    return n(first) === n(want) ? second : null;
  }, { want: name, x: item.x, y: item.y }).catch(() => null);
  if (item && item.lands && typeof still === "string" && (/浏览/.test(still) || (still === "新建话题" && !D.dry))) {
    await page.mouse.click(item.x, item.y, { label: `topic ${name}` });
    for (let i = 0; i < 12; i++) {
      await page.waitForTimeout(300);
      // What the click brought on: this topic, and nothing else.
      const added = await topicNames(page);
      for (const b of beforeNames) {
        const k = added.indexOf(b);
        if (k >= 0) added.splice(k, 1);
      }
      if (added.length) return added.length === 1 && same(added[0], name) ? "ok" : "stuck";
    }
  }
  await takeBack(page, start);
  return item?.fresh && D.dry ? "new" : "missing";
}

async function openActivities(page) {
  // Open: its list on screen, not slid away.
  const opened = () => page.evaluate(() => {
    const d = document.querySelector(".all-events-drawer");
    const r = d?.getBoundingClientRect();
    return !!r && r.width > 0 && r.height > 0 && r.right > 0 && r.left < innerWidth && r.bottom > 0 && r.top < innerHeight;
  }).catch(() => false);
  for (let attempt = 0; attempt < 2 && !(await opened()); attempt++) {
    await settle(page);
    // "shown" (scrolled to, to be clicked), "pressed" (from page code, on the second try), or null (no one such button).
    const more = await page.evaluate((direct) => {
      const bs = [...document.querySelectorAll(".activity-plugin button.more")].filter((b) => b.getBoundingClientRect().width > 0);
      if (bs.length !== 1) return null;
      if (direct) {
        const d = document.querySelector(".all-events-drawer")?.getBoundingClientRect();
        if (d && d.width > 0 && d.height > 0 && d.right > 0 && d.left < innerWidth && d.bottom > 0 && d.top < innerHeight) return "pressed";
        bs[0].click();
        return "pressed";
      }
      bs[0].scrollIntoView({ block: "center" });
      return "shown";
    }, attempt > 0).catch(() => null);
    if (!more) return [];
    if (more === "shown") {
      await settle(page);
      const at = await page.evaluate(() => {
        const b = document.querySelector(".activity-plugin button.more");
        const r = b?.getBoundingClientRect();
        if (!r?.width) return null;
        const x = r.x + r.width / 2, y = r.y + r.height / 2;
        const hit = document.elementFromPoint(x, y);
        return { x, y, lands: !!hit && b.contains(hit) };
      }).catch(() => null);
      if (!at) return [];
      if (at.lands) await page.mouse.click(at.x, at.y, { label: "all activities" });
    }
    for (let i = 0; i < 8 && !(await opened()); i++) await page.waitForTimeout(400);
    if ((await dismissCollectionDialog(page)) !== "none") console.log("closed 创建合集 left by a click meant for 更多");
  }
  if (!(await opened())) return [];
  let list = [];
  for (let i = 0, steady = 0; i < 16 && steady < 2; i++) {
    await page.waitForTimeout(500);
    const now = await page.evaluate(() => [...document.querySelectorAll(".all-events-drawer .activity-card")].map((c) => ({
      name: (c.querySelector(".activity-name")?.textContent || "").trim(),
      about: (c.querySelector(".activity-desc")?.textContent || "").trim(),
      time: (c.querySelector(".activity-time")?.textContent || "").trim(),
    })).filter((a) => a.name)).catch(() => []);
    steady = now.length && now.length === list.length ? steady + 1 : 0;
    list = now;
  }
  return list.slice(0, 300);
}

// Closed by its ×, else a click beside it. The drawer hands the focus back to its button as it goes: wait that out, so
// what is typed next lands in the text.
async function closeActivities(page) {
  for (let i = 0; i < 4; i++) {
    const at = await page.evaluate((outside) => {
      const d = document.querySelector(".all-events-drawer");
      if (!d || !d.getBoundingClientRect().width) return "closed";
      const e = outside ? document.querySelector(".d-drawer-mask") : d.querySelector(".d-drawer-close");
      const r = e?.getBoundingClientRect();
      return r && r.width ? { x: outside ? r.x + 40 : r.x + r.width / 2, y: r.y + r.height / 2 } : null;
    }, i >= 2).catch(() => null);
    if (at === "closed") {
      if (i) await page.waitForTimeout(1200);
      return true;
    }
    if (at) await page.mouse.click(at.x, at.y, { label: "close activities" });
    else await page.keyboard.press("Escape");
    await page.waitForTimeout(800);
  }
  return false;
}

async function joinActivity(page, name) {
  // { cards, actions (cards showing their button), found (cards named so), mine (the one card named so is joined),
  // others (names of the other cards joined, "?" when unreadable), x, y, text, lands }, or null when unreadable.
  const look = (scroll) => page.evaluate(({ want, scroll }) => {
    const n = (s) => String(s || "").replace(/[\s\p{Extended_Pictographic}️]/gu, "");
    const cards = [...document.querySelectorAll(".all-events-drawer .activity-card")];
    const action = (c) => c.querySelector("button.activity-action");
    const isJoined = (c) => (action(c)?.textContent || "").trim() === "取消关联";
    const named = cards.filter((c) => n(c.querySelector(".activity-name")?.textContent) === n(want));
    const target = named.length === 1 ? named[0] : null;
    const others = cards.filter((c) => c !== target && isJoined(c))
      .map((c) => (c.querySelector(".activity-name")?.textContent || "").trim() || "?");
    const base = { cards: cards.length, actions: cards.filter(action).length, found: named.length,
      mine: !!target && isJoined(target), others };
    const b = target && action(target);
    if (!b) return base;
    if (scroll) b.scrollIntoView({ block: "center" });
    const r = b.getBoundingClientRect();
    const x = r.x + r.width / 2, y = r.y + r.height / 2;
    const hit = document.elementFromPoint(x, y);
    return { ...base, x, y, text: (b.textContent || "").trim(), lands: !!hit && b.contains(hit) };
  }, { want: name, scroll }).catch(() => null);
  // Another 活动 seen joined: remembered whatever is read after.
  let other = "";
  const seen = (r) => {
    if (r && r.others.length) other = other || r.others[0];
    return r;
  };
  const wrong = (why) => ({ ok: false, wrong: true, why });
  // Read whole: every card there with its button.
  const whole = (r) => !!r && r.cards > 0 && r.actions === r.cards;

  let b = seen(await look(true));
  if (other) return wrong(`打开活动列表时已经关联了「${other}」`);
  // Before any click in the drawer nothing can have been joined by this run: a list that cannot be read is no 活动.
  if (!whole(b)) return { ok: false, name, why: "活动列表读不出来" };
  if (b.found !== 1) return { ok: false, name, why: b.found ? "活动列表里有两个同名的" : "活动列表里找不到它" };
  if (b.mine) return { ok: true, name };
  let lands = false;
  for (let i = 0; i < 3 && !lands; i++) {
    const still = await settle(page);
    b = seen(await look(false));
    if (other) return wrong(`关联前列表里已经关联了「${other}」`);
    if (!whole(b) || b.found !== 1) return { ok: false, name, why: "活动列表变了" };
    if (b.mine) return { ok: true, name };
    lands = still && !!b.lands;
  }
  if (!lands) return { ok: false, name, why: "关联按钮被挡住了，或活动列表一直在动" };
  await page.mouse.click(b.x, b.y, { label: `join ${name}` });

  let last = null;
  for (let i = 0; i < 10 && !other; i++) {
    await page.waitForTimeout(400);
    last = seen(await look(false));
    if (whole(last) && last.found === 1 && last.mine) break;
  }
  if (!other) {
    await page.waitForTimeout(800);
    last = seen(await look(false));
  }
  if (other) return wrong(`关联活动时点成了「${other}」`);
  if (!whole(last) || last.found !== 1) return wrong("点了关联，读不出关联了哪个活动");
  if (last.mine) return { ok: true, name };
  return { ok: false, name, why: "点了关联，页面上没变过来" };
}

const joinable = (a) => !(VIDEO ? /播客|直播/ : /视频|短片|电影|播客|直播|vlog/i).test(`${a.name} ${a.about}`);

const choose = (theirs, acts) => fitAsk({ title: D.title, body: D.body, tags: D.tags, place: D.place }, theirs, acts.filter(joinable));

const THEIRS_FIRST = 5;
async function addTopics(page, fit, own) {
  const res = { added: [], fresh: [], missed: [], theirs: 0, left: 0, stuck: "" };
  const onNote = (await topicNames(page)).map(bare);
  const triedTheirs = [];
  let have = onNote.length;
  const tryOne = async (name, theirs) => {
    if (res.stuck || onNote.some((t) => same(t, name)) || (theirs && triedTheirs.some((t) => same(t, name)))) return;
    if (theirs) triedTheirs.push(name);
    const r = await addTopic(page, name);
    res.missed = res.missed.filter((t) => !same(t, name));
    res.fresh = res.fresh.filter((t) => !same(t, name));
    if (r === "ok") {
      onNote.push(name);
      res.added.push(name);
      if (theirs) res.theirs++;
      have = (await topicNames(page)).length;
    } else if (r === "stuck") {
      // Nothing more is typed: the note does not go out.
      res.stuck = name;
    } else {
      (r === "new" ? res.fresh : res.missed).push(name);
    }
  };
  for (const t of fit) {
    if (have >= Math.min(THEIRS_FIRST, MAX_TOPICS)) break;
    await tryOne(t, true);
  }
  for (const t of own) {
    if (have < MAX_TOPICS) await tryOne(t, false);
    else if (!onNote.some((x) => same(x, t))) res.left++;
  }
  return res;
}

// Nothing went on the topic line: the empty lines made for it are taken out again, and only those (the text had `keep`
// paragraphs before).
const trimTail = (page, keep) => page.evaluate((keep) => {
  const ed = document.querySelector(".tiptap.ProseMirror")?.editor;
  while (ed && ed.state.doc.childCount > Math.max(1, keep)) {
    const { doc } = ed.state;
    const last = doc.lastChild;
    if (!last || last.content.size > 0) break;
    ed.commands.deleteRange({ from: doc.content.size - last.nodeSize, to: doc.content.size });
    if (ed.state.doc.childCount === doc.childCount) break;
  }
}, keep).catch(() => {});

function topicNote(t, names, pick, activity, room = 200) {
  // Three names at most between the two lists.
  const fresh = t.fresh.slice(0, 3);
  const missed = t.missed.slice(0, 3 - fresh.length);
  const tags = (list, all) => list.map((n) => "#" + n).join(" ") + (all.length > list.length ? " 等" : "");
  const rest = [
    t.fresh.length && (fresh.length ? `${tags(fresh, t.fresh)} 要新建，正式发时建` : `${t.fresh.length} 个话题要新建`),
    t.missed.length && (missed.length ? `${tags(missed, t.missed)} 没选上` : `${t.missed.length} 个话题没选上`),
    t.left && `你的话题有 ${t.left} 个放不下`,
  ].filter(Boolean);
  const head = [activity?.ok && `活动「${activity.name}」`,
    activity && !activity.ok && !activity.wrong && `活动没关联上（${activity.why}）`, pick.note].filter(Boolean);
  const said = (n) => {
    const shown = names.slice(0, n).map((x) => "#" + x).join(" ");
    const topics = !names.length ? "没有话题" : `话题 ${shown}${n < names.length ? ` 等 ${names.length} 个` : ""}`;
    return [...head, topics, ...rest].join("，");
  };
  let n = names.length;
  while (n > 1 && said(n).length > room) n--;
  return said(n);
}

async function setPlace(page, place) {
  const box = () => page.evaluate(() => {
    const b = [...document.querySelectorAll(".address-card-select")].find((e) => e.getBoundingClientRect().width > 0)
      || [...document.querySelectorAll(".d-select-wrapper")].find((e) => /添加地点/.test(e.innerText || ""));
    if (!b) return null;
    b.scrollIntoView({ block: "center" });
    const r = b.getBoundingClientRect();
    if (!(r.width > 0 && r.height > 0)) return null;
    const x = r.x + r.width / 2, y = r.y + r.height / 2;
    const hit = document.elementFromPoint(x, y);
    return { x, y, text: (b.innerText || "").trim(), lands: !!hit && b.contains(hit) };
  }).catch(() => null);
  if (!(await box())) return { ok: false, why: "页面上没找到「添加地点」" };
  await settle(page);
  let at = await box();
  if (at && !at.lands) {
    await settle(page);
    at = await box();
  }
  if (!at?.lands) return { ok: false, why: "「添加地点」被挡住了" };
  await page.mouse.click(at.x, at.y, { label: "add a place" });
  await page.waitForTimeout(1000);
  if ((await dismissCollectionDialog(page)) !== "none") return { ok: false, why: "点「添加地点」打开了「创建合集」，已关掉" };
  const inSearch = await page.evaluate(() => {
    const a = document.activeElement;
    return !!a && a.tagName === "INPUT" && !a.closest(".tiptap") && !/标题/.test(a.placeholder || "")
      && !!a.closest(".address-card-select");
  }).catch(() => false);
  if (!inSearch) {
    await page.keyboard.press("Escape");
    return { ok: false, why: "地点的搜索框没拿到光标" };
  }
  const options = () => page.evaluate(() => [...document.querySelectorAll(".d-dropdown-content .option-item")]
    .filter((e) => e.getBoundingClientRect().height > 0)
    .map((e) => {
      const r = e.getBoundingClientRect();
      const name = (e.querySelector(".option-name")?.textContent || "").trim();
      const lines = (e.innerText || "").split("\n").map((l) => l.trim()).filter(Boolean);
      return { x: r.x + r.width / 2, y: r.y + r.height / 2, name, address: lines.find((l) => l !== name) || "" };
    })).catch(() => []);
  const giveUp = async () => {
    const open = () => page.evaluate(() => [...document.querySelectorAll(".d-dropdown-content .option-item")]
      .some((e) => e.getBoundingClientRect().height > 0)).catch(() => false);
    const inBox = () => page.evaluate(() => {
      const a = document.activeElement;
      return !!a && a.tagName === "INPUT" && !!a.closest(".address-card-select");
    }).catch(() => false);
    if (await inBox()) {
      await page.keyboard.press("Meta+a");
      await page.keyboard.press("Backspace");
    }
    await page.keyboard.press("Escape");
    await page.waitForTimeout(500);
    return !(await open());
  };
  const near = (await options()).map((o) => o.name).join("|");
  await page.keyboard.type(place, { delay: 60 });
  const n = (s) => String(s || "").replace(/[\s·・,，、()（）\-—]/g, "").toLowerCase();
  const want = n(place);
  const closest = (list) => {
    const same = list.find((o) => n(o.name) === want);
    if (same) return same;
    const holds = want ? list.filter((o) => n(o.name).includes(want)) : [];
    const chars = [...want];
    const inOrder = (s) => { let i = 0; for (const c of s) if (c === chars[i]) i++; return i === chars.length; };
    const ends = holds.filter((o) => n(o.name).endsWith(want));
    const loose = want ? list.filter((o) => n(o.name).endsWith(chars[chars.length - 1]) && inOrder(n(o.name))) : [];
    const pool = ends.length ? ends : loose.length ? loose : holds;
    return pool.reduce((a, o) => (!a || n(o.name).length < n(a.name).length ? o : a), null);
  };
  let pick = null;
  let last = "";
  let steady = 0;
  for (let i = 0; i < 25 && steady < 2; i++) {
    await page.waitForTimeout(400);
    const list = await options();
    const key = list.map((o) => o.name).join("|");
    if (!list.length || key === near) {
      steady = 0;
      continue;
    }
    steady = key === last ? steady + 1 : 0;
    last = key;
    pick = closest(list);
  }
  if (last && !last.split("|").some((s) => n(s) === want)) console.log(`ONEFLOW_LOG 地点「${place}」没有同名的，候选：${last}`);
  if (!pick || steady < 2) {
    const closed = await giveUp();
    return { ok: false, why: `小红书上没有对得上「${place}」的地点${closed ? "" : "，候选列表没关上"}` };
  }
  const still = await page.evaluate(({ x, y, name }) => {
    const n = (s) => String(s || "").replace(/[\s·・,，、()（）\-—]/g, "").toLowerCase();
    const it = document.elementFromPoint(x, y)?.closest(".d-dropdown-content .option-item");
    return !!it && n(it.querySelector(".option-name")?.textContent) === n(name);
  }, { x: pick.x, y: pick.y, name: pick.name }).catch(() => false);
  let spot = still ? { x: pick.x, y: pick.y } : null;
  let byItself = false;
  for (let i = 0; i < 3 && !spot; i++) {
    await page.waitForTimeout(500);
    const seen = await page.evaluate((name) => {
      const n = (s) => String(s || "").replace(/[\s·・,，、()（）\-—]/g, "").toLowerCase();
      const it = [...document.querySelectorAll(".d-dropdown-content .option-item")]
        .find((e) => e.getBoundingClientRect().height > 0 && n(e.querySelector(".option-name")?.textContent) === n(name));
      if (!it) return null;
      it.scrollIntoView({ block: "nearest" });
      const r = it.getBoundingClientRect();
      const x = r.x + r.width / 2, y = r.y + r.height / 2;
      return { x, y, top: document.elementFromPoint(x, y)?.closest(".d-dropdown-content .option-item") === it };
    }, pick.name).catch(() => null);
    if (!seen) break;
    if (seen.top) spot = seen;
    else if (i === 2) byItself = await page.evaluate((name) => {
      const n = (s) => String(s || "").replace(/[\s·・,，、()（）\-—]/g, "").toLowerCase();
      const it = [...document.querySelectorAll(".d-dropdown-content .option-item")]
        .find((e) => e.getBoundingClientRect().height > 0 && n(e.querySelector(".option-name")?.textContent) === n(name));
      if (!it) return false;
      it.click();
      return true;
    }, pick.name).catch(() => false);
  }
  if (!spot && !byItself) {
    const closed = await giveUp();
    return { ok: false, why: `地点列表还在变，没选${closed ? "" : "，候选列表没关上"}` };
  }
  if (spot) await page.mouse.click(spot.x, spot.y, { label: `place ${pick.name}` });
  await page.waitForTimeout(1200);
  const now = await box();
  if (now && pick.name && now.text.includes(pick.name)) return { ok: true, name: pick.name };
  if (now && now.text === at.text) return { ok: false, why: `选了「${pick.name}」，页面上没显示出来` };
  return { ok: false, wrong: true, why: now ? `地点选成了「${now.text.replace(/\s+/g, " ").slice(0, 20)}」` : "选完地点读不出选了什么" };
}

const placeNote = (p) => (!p ? "" : p.ok ? `地点「${p.name}」` : `地点没加上：${p.why}`);

// One-time feature tips ("我知道了") sit over the editor; close them.
const closeTips = (page) => page.evaluate(() => {
  for (const e of document.querySelectorAll("button, [role=button]")) {
    const r = e.getBoundingClientRect();
    if ((e.innerText || "").trim() === "我知道了" && r.width > 0 && r.height > 0) { e.click(); break; }
  }
}).catch(() => {});

// 视频文件下面是「设置封面」；悬停主封面才显示「编辑封面」。上传后编辑器自动选中图片，
// 「完成」用当前默认裁剪提交，不碰智能推荐或 PK 封面。
async function setVideoCover(page, file) {
  const card = ".cover-plugin-preview .default--ai-cover-layout";
  const empty = ".cover-plugin-preview .upload-cover.noCover";
  const modal = ".main-cover-editor-modal";
  const apply = `${modal} button.bg-red.mojito-button`;
  let step = "没找到设置封面的预览";
  try {
    if (typeof file !== "string" || !file.startsWith("/")) return "封面不是本机绝对路径";
    await page.waitForSelector(`${card}, ${empty}`, { state: "visible", timeout: 15000 });
    const before = (await page.evaluate((card) => document.querySelector(card)?.style.backgroundImage, card)) || "";
    step = "没打开编辑封面";
    const hasCard = await page.evaluate((card) => !!document.querySelector(card)?.getClientRects().length, card);
    if (hasCard) {
      await page.hover(card, { label: "reveal video cover controls" });
      await page.click(".cover-plugin-preview .cover-edit-entry", { label: "open video cover editor" });
    } else {
      await page.click(empty, { label: "open video cover editor" });
    }

    step = "没收下上传的封面图片";
    const input = `${modal} label.upload-btn input[type=file]`;
    await page.waitForSelector(input, { timeout: 15000 });
    const thumbs = (modal) => [...document.querySelectorAll(`${modal} .uploaded-thumbnail-img`)].map((i) => i.currentSrc || i.src);
    const had = await page.evaluate(thumbs, modal);
    await page.setInputFiles(input, [file]);
    await page.waitForFunction(({ modal, had }) => [...document.querySelectorAll(`${modal} .uploaded-thumbnail-img`)]
      .some((i) => i.complete && i.naturalWidth > 0 && !had.includes(i.currentSrc || i.src)), { modal, had }, { timeout: 30000 });

    step = "封面编辑器没有可用的「完成」按钮";
    const canApply = await page.evaluate((sel) => {
      const buttons = document.querySelectorAll(sel);
      return buttons.length === 1 && !buttons[0].disabled && buttons[0].innerText.trim() === "完成";
    }, apply);
    if (!canApply) return step;
    await page.click(apply, { label: "apply custom video cover" });

    step = "点完成后主封面没变，或编辑框没关掉";
    await page.waitForFunction(({ card, modal, before }) => {
      const image = document.querySelector(card)?.style.backgroundImage;
      return !!image && image !== "none" && image !== before && !document.querySelector(modal);
    }, { card, modal, before }, { timeout: 20000 });
    const refused = await page.evaluate(() => /上传失败|封面保存失败|封面设置失败/.test(document.body.innerText));
    if (refused) return "页面提示封面上传或保存失败";
    if (D.dry) await page.evaluate((card) =>
      document.querySelector(card)?.scrollIntoView({ block: "center" }), card).catch(() => {});
    return "";
  } catch {
    return step;
  }
}

async function leave(page) {
  await page.goto("https://creator.xiaohongshu.com/new/home", { timeout: 30000 }).catch(() => {});
  const info = await page.info().catch(() => null);
  if (info && info.dialog) await page.acceptDialog().catch(() => {});
  await dropDrafts(page);
}


// The rows of the open draft box's list once it has come in: "title|保存于…" each, or null when it did not come.
async function draftRows(page) {
  const total = () => page.evaluate(() => {
    const m = document.body.innerText.match(new RegExp((window.__pfKind || "图文笔记") + "\\((\\d+)\\)"));
    return m ? Number(m[1]) : null;
  }).catch(() => null);
  await page.evaluate((kind) => { window.__pfKind = kind; }, VIDEO ? "视频笔记" : "图文笔记").catch(() => {});
  for (let i = 0; i < 16; i++) {
    if (i % 4 === 0) await page.click(`text=${VIDEO ? "视频笔记" : "图文笔记"}`, { label: "drafts of this kind" }).catch(() => {});
    await page.waitForTimeout(500);
    const rows = await page.evaluate(() => [...document.querySelectorAll("span, div")]
      .filter((e) => (e.textContent || "").trim() === "删除" && !e.childElementCount)
      .map((e) => {
        let r = e.parentElement;
        for (let up = 0; up < 6 && r && !/保存于/.test(r.innerText || ""); up++) r = r.parentElement;
        const lines = (r?.innerText || "").split("\n").map((l) => l.trim()).filter(Boolean);
        return r ? `${lines[0] || ""}|${lines.find((l) => l.startsWith("保存于")) || ""}` : null;
      }).filter(Boolean)).catch(() => null);
    const n = await total();
    if (rows && n !== null && rows.length === n) return rows;
  }
  return null;
}

async function openDrafts(page) {
  await page.goto(PUBLISH_URL, { timeout: 60000 }).catch(() => {});
  let count = null;
  for (let i = 0; i < 12 && count === null; i++) {
    await page.waitForTimeout(500);
    count = await page.evaluate(() => {
      const m = document.body.innerText.match(/草稿箱\((\d+)\)/);
      return m ? Number(m[1]) : null;
    }).catch(() => null);
  }
  if (count === 0) return "none";
  const opened = await page.click("text=草稿箱", { label: "open the draft box" }).then(() => true).catch(() => false);
  await page.waitForTimeout(1500);
  return opened ? "open" : "failed";
}

let draftsBefore = null;
// The title a draft this run leaves carries ("": untitled, as before the title is in). Only a draft titled so is
// removed: once the title is in, an untitled draft of the author's is not taken for this run's.
let draftTitle = "";
async function noteDrafts(page) {
  const box = await openDrafts(page);
  draftsBefore = box === "open" ? await draftRows(page) : box === "none" ? [] : null;
  await page.keyboard.press("Escape").catch(() => {});
}

async function dropDrafts(page) {
  if (!draftsBefore || (await openDrafts(page)) !== "open") {
    console.log("draft removed: none (drafts not noted at the start, or none now)");
    return;
  }
  const titles = D.cleanup ? [...new Set([D.cleanup.title, D.title, "暂无笔记标题"].filter(Boolean))] : [draftTitle || "暂无笔记标题"];
  const since = RUN_START - 10000;
  const savedAt = (row) => {
    const m = row.match(/保存于\s*(\d{4})-(\d{1,2})-(\d{1,2})\s+(\d{1,2}):(\d{2})(?::(\d{2}))?/);
    return m ? new Date(+m[1], +m[2] - 1, +m[3], +m[4], +m[5], +(m[6] || 0)).getTime() : 0;
  };
  let rows = null;
  let mine = [];
  for (let i = 0; i < 3 && mine.length === 0; i++) {
    if (i) {
      await page.waitForTimeout(2500);
      if ((await openDrafts(page)) !== "open") continue;
    }
    rows = await draftRows(page);
    mine = (rows || []).filter((row) => !draftsBefore.includes(row) && titles.includes(row.split("|")[0]) && savedAt(row) >= since);
  }
  // Plain text, not JSON: the worker reads the last JSON line as the result.
  if (mine.length !== 1) {
    console.log(`draft removed: none (${rows ? mine.length : "list did not come"} new as titled)`);
    await page.goto("https://creator.xiaohongshu.com/new/home", { timeout: 30000 }).catch(() => {});
    return;
  }
  await page.evaluate(() => {
    for (const e of document.querySelectorAll("button, span, div")) {
      const t = (e.textContent || "").trim();
      const r = e.getBoundingClientRect();
      if ((t === "删除" || t === "确定" || t === "确认") && !e.childElementCount && r.width && r.height) e.dataset.pfBefore = "1";
    }
  }).catch(() => {});
  const hit = await page.evaluate((key) => {
    for (const del of document.querySelectorAll("span, div")) {
      if ((del.textContent || "").trim() !== "删除" || del.childElementCount) continue;
      let r = del.parentElement;
      for (let up = 0; up < 6 && r && !/保存于/.test(r.innerText || ""); up++) r = r.parentElement;
      const lines = (r?.innerText || "").split("\n").map((l) => l.trim()).filter(Boolean);
      if (r && `${lines[0] || ""}|${lines.find((l) => l.startsWith("保存于")) || ""}` === key) { del.click(); return true; }
    }
    return false;
  }, mine[0]).catch(() => false);
  let confirmed = false;
  if (hit) {
    // The confirmation's own 删除 (or 确定): a button that came up with the click and is not a draft row's.
    for (let i = 0; i < 8 && !confirmed; i++) {
      await page.waitForTimeout(400);
      const at = await page.evaluate(() => {
        const found = [...document.querySelectorAll("button, span, div")].filter((e) => {
          const t = (e.textContent || "").trim();
          if ((t !== "删除" && t !== "确定" && t !== "确认") || e.childElementCount || e.dataset.pfBefore) return false;
          const r = e.getBoundingClientRect();
          if (!r.width || !r.height) return false;
          let up = e;
          for (let k = 0; k < 7 && up; k++, up = up.parentElement) if (/保存于/.test(up.innerText || "")) return false;
          return true;
        });
        if (found.length !== 1) return null;
        const r = found[0].getBoundingClientRect();
        return { x: r.x + r.width / 2, y: r.y + r.height / 2 };
      }).catch(() => null);
      if (at) {
        await page.mouse.click(at.x, at.y, { label: "confirm draft deletion" });
        confirmed = true;
      }
    }
    if (!confirmed) await page.keyboard.press("Escape").catch(() => {});
    await page.waitForTimeout(1500);
  }
  console.log(confirmed ? `draft removed: ${mine[0].replace("|", " ")}` : "draft removed: none (the confirmation was not found)");
  await page.goto("https://creator.xiaohongshu.com/new/home", { timeout: 30000 }).catch(() => {});
}

const getPage = async () => (await task.pages())[0] ?? await task.newPage();
if (D.cleanup) {
  for (const p of await task.pages().catch(() => [])) await p.close().catch(() => {});
  draftsBefore = D.cleanup.before ?? null;
  await leave(await getPage());
  out({ state: "failed", message: "已撤回", cleaned: true });
  process.exit(0);
}
// What a taken-back run needs to clean up after it (the worker reads these lines while it runs): the drafts noted at the
// start, when the run began, and the title the note carries.
const sayDrafts = () => console.log("ONEFLOW_DRAFTS " + JSON.stringify({ before: draftsBefore, since: RUN_START, title: draftTitle }));
const page = await getPage();
await page.goto(PUBLISH_URL, { timeout: 60000 });
await page.waitForTimeout(3500);
if ((await page.url()).includes("login")) {
  out({ state: "needs_user", message: "小红书要重新登录：在 Mac 的 ego lite 里扫码" });
  process.exit(0);
}
// The drafts there before this run (`dropDrafts` removes only the one it leaves).
await noteDrafts(page);
sayDrafts();
await page.goto(PUBLISH_URL, { timeout: 60000 });
await page.waitForTimeout(2500);

await page.setInputFiles("input[type=file] >> nth=0", VIDEO ? [D.video] : D.images);
await page.waitForSelector("input[placeholder*='标题']", { state: "visible", timeout: 90000 });
const VIDEO_UPLOAD = () => {
  const t = document.body.innerText;
  if (/上传失败/.test(t)) return "failed";
  return /重新上传|替换视频/.test(t) && !/上传中/.test(t) ? "ok" : "";
};
const UPLOAD = (n) => {
  const t = document.body.innerText;
  if (/上传失败/.test(t)) return "failed";
  const m = t.match(/(\d+)\s*\/\s*18/);
  const busy = [...document.querySelectorAll("[class*='uploading'], .spinner-red, .progress-container")]
    .some((e) => { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0; });
  return !!m && Number(m[1]) >= n && !busy && !t.includes("上传中") ? "ok" : "";
};
// How far 小红书 has taken the video in, as the page shows it (a percentage next to 上传中), or null when it shows none.
const VIDEO_PERCENT = () => {
  const seen = [];
  for (const e of document.querySelectorAll("body *")) {
    if (e.children.length > 2) continue;
    const r = e.getBoundingClientRect();
    if (r.width <= 0 || r.height <= 0) continue;
    const m = (e.innerText || "").trim().match(/^(?:上传中\D{0,6})?(\d{1,3}(?:\.\d+)?)\s*%$/);
    if (m && Number(m[1]) <= 100) seen.push(Number(m[1]));
  }
  return seen.length ? Math.max(...seen) : null;
};
let lastPercent = null;
async function waitVideo() {
  const start = Date.now();
  let moved = Date.now();
  for (;;) {
    const state = await page.waitForFunction(VIDEO_UPLOAD, undefined, { timeout: 60000 })
      .then(() => page.evaluate(VIDEO_UPLOAD)).catch(() => page.evaluate(VIDEO_UPLOAD).catch(() => ""));
    if (state === "ok") console.log("ONEFLOW_PROGRESS " + JSON.stringify({ video: 100, done: true }));
    if (state) return state;
    const pct = await page.evaluate(VIDEO_PERCENT).catch(() => null);
    if (pct != null && (lastPercent == null || pct > lastPercent)) {
      lastPercent = pct;
      moved = Date.now();
      console.log("ONEFLOW_PROGRESS " + JSON.stringify({ video: Math.floor(pct) }));
    }
    if (Date.now() - start > (D.videoWait || 10 * 60 * 1000)) return "";
    if (lastPercent != null && Date.now() - moved > (D.videoStall || 10 * 60 * 1000)) return "stalled";
  }
}
let upload;
if (VIDEO) upload = await waitVideo();
else {
  await page.waitForFunction(UPLOAD, D.images.length, { timeout: 360000 }).catch(() => {});
  upload = await page.evaluate(UPLOAD, D.images.length).catch(() => "");
}
if (upload !== "ok") {
  await page.screenshot({ path: D.shot }).catch(() => {});
  const what = VIDEO ? "视频" : "图片";
  const at = lastPercent != null ? `传到 ${Math.floor(lastPercent)}% ` : "";
  const stuck = upload === "stalled" ? `视频${at}停了 ${Math.round((D.videoStall || 600000) / 60000)} 分钟不动，没发；多半是当前网络断了，网络好了再发一次`
    : `视频 ${Math.round((D.videoWait || 600000) / 60000)} 分钟还没传完（${at || "看不到进度"}），没发；当前网络太慢，换小一点的视频或晚点再发`;
  out({ state: "failed", message: upload === "failed" ? `小红书说${what}上传失败，没发；再发一次试试` : VIDEO ? stuck : "图片 6 分钟还没全部传完，没发" });
  await leave(page);
  process.exit(0);
}

await snap(page, VIDEO ? "传完视频" : "传完图");
await page.fill("input[placeholder*='标题']", D.title);
let inBody = await toEnd(page);
if (inBody === null) {
  await page.evaluate(() => document.querySelector("[contenteditable='true']")?.scrollIntoView({ block: "center" })).catch(() => {});
  await settle(page);
  inBody = await page.click("[contenteditable='true'] >> nth=0", { label: "note body" }).then(() => 0).catch(() => null);
}
if (inBody === null) {
  await page.screenshot({ path: D.shot }).catch(() => {});
  out({ state: "failed", message: "视频已传完，但小红书的正文框点不进去，没发；再发一次试试，连着这样就是小红书改版了" });
  await leave(page);
  process.exit(0);
}
await page.keyboard.insertText(D.body);
await closeTips(page);
const bodyRest = await rest(page);
const titleIn = await page.evaluate(() => document.querySelector("input[placeholder*='标题']")?.value ?? null).catch(() => null);
const wantTitle = String(D.title || "");
const titleOk = titleIn === wantTitle.replace(/\r\n?|\n/g, "") || titleIn === wantTitle.replace(/\r\n?|\n/g, " ");
if (bodyRest === null || bodyRest !== squash(D.body) || !titleOk) {
  await page.screenshot({ path: D.shot }).catch(() => {});
  out({ state: "failed", message: bodyRest === null ? "小红书的正文读不出来，没填话题也没发"
    : bodyRest !== squash(D.body) ? "小红书的正文没填全（和要发的不一样），没发" : "小红书的标题没填对（和要发的不一样），没发" });
  await leave(page);
  process.exit(0);
}
// From here a draft this run leaves carries the title (`dropDrafts`).
draftTitle = titleIn.trim();
sayDrafts();
await snap(page, "标题正文");
const own = (D.tags || []).map(bare).filter(Boolean);
// 小红书's suggestions and 活动 are read only when there is a model to pick from them (fit.inc.mjs).
const theirs = SUGGEST && FIT_MODEL ? await suggested(page) : [];
// The topics go on a line of their own after a blank one, the joined 活动's first (it lands where the cursor is). The
// lines are made with the editor's own command, not Enter (on a button that has the focus, Enter would press it).
const keep = await page.evaluate(() => document.querySelector(".tiptap.ProseMirror")?.editor?.state.doc.childCount ?? 1).catch(() => 1);
if (D.body && (await toEnd(page)) !== null) {
  await page.evaluate(() => {
    const ed = document.querySelector(".tiptap.ProseMirror").editor;
    ed.commands.focus("end");
    ed.commands.splitBlock();
    ed.commands.splitBlock();
  }).catch(() => {});
}
const acts = SUGGEST && FIT_MODEL ? await openActivities(page) : [];
const pick = SUGGEST ? await choose(theirs, acts) : { topics: [], activity: "", note: "" };
const activity = pick.activity ? await joinActivity(page, pick.activity) : null;
if (SUGGEST && FIT_MODEL) await closeActivities(page);
await dismissCollectionDialog(page);
const countTopics = () => page.evaluate(() => [...document.querySelectorAll(".tiptap.ProseMirror a.tiptap-topic")].length).catch(() => null);
let actTopics = await countTopics();
for (let i = 0; i < 6 && activity?.ok && actTopics === 0; i++) {
  await page.waitForTimeout(500);
  actTopics = await countTopics();
}
const activityText = actTopics === null ? "关联活动后读不出正文里的话题"
  : activity?.ok ? (actTopics <= 1 ? "" : `关联活动后正文里有 ${actTopics} 个话题`)
  : actTopics ? `没关联上活动，正文里却多了 ${actTopics} 个话题` : "";
const topics = await addTopics(page, pick.topics, own);
const topicsNow = await topicNames(page);
if (!topicsNow.length) await trimTail(page, keep);
await page.waitForTimeout(800);
await page.keyboard.press("Escape");
await page.waitForTimeout(700);
await closeTips(page);
await page.waitForTimeout(500);
await snap(page, "话题");
const textOf = () => page.evaluate(() => {
  const ed = document.querySelector(".tiptap.ProseMirror")?.editor;
  const title = document.querySelector("input[placeholder*='标题']")?.value;
  return ed && typeof title === "string" ? JSON.stringify(ed.getJSON()) + "\u0001" + title : null;
}).catch(() => null);
const textSet = await textOf();
const place = D.place ? await setPlace(page, D.place) : null;
// What went on the note besides the text, for the message the phone shows (the relay keeps 200 characters).
// The topics are said last and cut to what is left once the rest of the longest message (a dry run's) is counted.
const placed = placeNote(place);
const extra = [placed, topicNote(topics, topicsNow, pick, activity, 200 - 80 - (placed ? placed.length + 1 : 0))].filter(Boolean).join("，");
const vis = await setVisibility(page, D.visibility);
if (!vis.ok) {
  await page.screenshot({ path: D.shot }).catch(() => {});
  out({ state: "failed", message: `${vis.why}，按要求不能公开发，没发` });
  await leave(page);
  process.exit(0);
}
const visNote = VIS[D.visibility] ? `，可见范围选好了「${VIS[D.visibility]}」` : "";
await snap(page, "地点和可见范围");
if (VIDEO && D.cover != null) {
  const error = await setVideoCover(page, D.cover);
  if (error) {
    await page.screenshot({ path: D.shot }).catch(() => {});
    out({ state: "failed", message: `小红书封面没换成：${error}，没发` });
    await leave(page);
    process.exit(0);
  }
}
await page.screenshot({ path: D.shot }).catch(() => {});

const filled = await page.evaluate(() => ({
  title: document.querySelector("input[placeholder*='标题']")?.value || "",
  count: (document.body.innerText.match(/(\d+)\s*\/\s*18/) || [])[1] || "0",
}));

// 发布 is a button inside a closed shadow root; find it through the DevTools DOM tree. A 「创建合集」 still open is closed
// first (with 取消); measured once the page stopped moving.
const dialogLeft = (await dismissCollectionDialog(page)) === "open";
await settle(page);
let confirmTime;
try { confirmTime = await nativeSchedule(page, "xhs", D.nativeSchedule); }
catch (e) { await leave(page); out({ state: "failed", message: e.message }); process.exit(0); }
if (D.nativeSchedule) await page.screenshot({ path: D.shot });
const submitBoxes = () => D.nativeSchedule ? findTextBox(page, "定时发布", "XHS-PUBLISH-BTN") : findTextBox(page, "发布");
const publishBoxes = await submitBoxes();
const canPress = publishBoxes.length === 1;
// A tip or pop-up over the button would take the click: check what is under the point first.
let lands = canPress && await clickLands(page, publishBoxes[0]);
if (canPress && !lands) {
  await page.keyboard.press("Escape");
  await page.waitForTimeout(600);
  lands = await clickLands(page, publishBoxes[0]);
}
const textNow = await textOf();
const restNow = await rest(page);
const dialogStill = dialogLeft && (await dismissCollectionDialog(page)) === "open";
const topicsEnd = await countTopics();
const why = dialogStill ? "「创建合集」对话框关不掉"
  : activity?.wrong ? activity.why
  : activityText ? activityText
  // Before the count: a topic picked by mistake also puts the count off, and this says which one.
  : topics.stuck ? `点话题 #${topics.stuck} 时选上了别的话题，撤不掉`
  : topicsEnd === null || topicsEnd !== (actTopics || 0) + topics.added.length
    ? `正文里的话题数对不上（${topicsEnd ?? "读不出"}，应为 ${(actTopics || 0) + topics.added.length}）`
  : place?.wrong ? place.why
  : textSet === null || textNow !== textSet ? "正文在填完话题后被改动了"
  : restNow !== bodyRest ? "正文里多了话题以外的字" : "";
const textKept = !why;
if (!D.dry) {
  await page.cdp("Network.enable").catch(() => {});
  await page.events().catch(() => {});
}
const stillAtEnd = await settle(page);
const pressNow = await submitBoxes();
const landsNow = stillAtEnd && pressNow.length === 1 && await clickLands(page, pressNow[0]);

if (D.dry) {
  const button = pressNow.length !== 1 ? `发布按钮找到 ${pressNow.length} 个`
    : landsNow ? "发布按钮找到了，点击位置正落在按钮上" : "发布按钮找到了，但上面盖着别的东西或页面还在动";
  const what = VIDEO ? "视频传完了" : `${filled.count} 张图都传完了`;
  // detail is for whoever runs the test (the phone reads state and message only; the relay keeps 200 characters of it,
  // so 没点发布 and what would stop a real run come first).
  const shown = await page.evaluate(() => document.querySelector(".tiptap.ProseMirror")?.innerText || "").catch(() => "");
  const detail = { topics: topicsNow, suggested: theirs, picked: pick, activities: acts.map((a) => a.name), text: shown,
    typedAsGiven: bodyRest === squash(D.body) };
  out({ state: textKept && landsNow ? "done" : "failed", detail,
    message: `试运行，没点发布：${textKept ? "" : `${why}（正式发会停下），`}${what}${visNote}，${button}${extra ? "，" + extra : ""}` });
  await leave(page);
  process.exit(0);
}

if (!textKept) {
  await page.screenshot({ path: D.shot }).catch(() => {});
  out({ state: "failed", message: `${why}，没发；去 Mac 上看一眼再重发` });
  await leave(page);
  process.exit(0);
}

// Decided on the last look alone (`pressNow`, `landsNow`), the one the click uses.
if (pressNow.length !== 1) {
  out({ state: "failed", message: `发布按钮找到 ${pressNow.length} 个，没敢点，页面可能改版了` });
  await leave(page);
  process.exit(0);
}
if (!landsNow) {
  await page.screenshot({ path: D.shot }).catch(() => {});
  out({ state: "failed", message: "发布按钮上盖着别的东西（提示或弹窗），或页面还在动，没点；去 Mac 上看一眼再重发" });
  await leave(page);
  process.exit(0);
}
await confirmTime();
// The list rounds to minutes and note details round to seconds. Keep the platform's
// creation receipt so even a note created in the very second of the click can be identified.
const submission = { at: Date.now(), title: titleIn };
console.log("ONEFLOW_SUBMIT " + JSON.stringify(submission));
await page.mouse.click(pressNow[0].x, pressNow[0].y, { label: "publish note" });
const ok = await page.waitForFunction(
  () => /发布成功/.test(document.body.innerText) || /published=true|success/.test(location.href)
    || !document.querySelector("input[placeholder*='标题']"),
  undefined,
  { timeout: 90000 },
).then(() => true).catch(() => false);
await page.screenshot({ path: D.shot.replace(/\.png$/, "-after.png") }).catch(() => {});
try {
  const requests = new Set();
  const ids = new Set();
  for (const { method, params } of await page.events()) {
    if (method === "Network.requestWillBeSent" && params.request.method === "POST") {
      const url = new URL(params.request.url);
      if (url.protocol === "https:" && url.hostname.endsWith(".xiaohongshu.com") && url.pathname === "/web_api/sns/v2/note")
        requests.add(params.requestId);
    }
    if (method !== "Network.responseReceived" || !requests.has(params.requestId) || params.response.status !== 200) continue;
    const response = await page.cdp("Network.getResponseBody", { requestId: params.requestId });
    const value = JSON.parse(response.base64Encoded ? Buffer.from(response.body, "base64").toString() : response.body);
    const id = value.data?.id || value.data?.note_id;
    if ((value.success === true || value.code === 0) && /^[a-f\d]{24}$/.test(id)) ids.add(id);
  }
  if (ids.size === 1) [submission.noteId] = ids;
} catch { /* The creator list and detail timestamp can still verify the note independently. */ }
const fs = await import("node:fs/promises");
await fs.writeFile(D.shot.replace(/\.png$/, "-submit.json"), JSON.stringify(submission)).catch(() => {});
if (ok) {
  out({ state: "submitted", message: (VIS[D.visibility] ? `已发布（${VIS[D.visibility]}）` : "已发布") + (extra ? "；" + extra : "") });
} else {
  out({ state: "failed", message: "点了发布，但没看到发布成功，去小红书确认一下" });
}
await leave(page);
