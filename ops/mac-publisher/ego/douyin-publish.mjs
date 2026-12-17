// ego-browser script, run by worker.mjs: one Douyin post, either images (图文) or, with D.mode "video",
// one video file (D.video, the music video the phone made).
// D is filled in by the worker. With D.dry it fills everything, takes a screenshot and leaves without publishing.
const D = __DATA__;
__NATIVE_SCHEDULE__
const VIDEO = D.mode === "video";
const UPLOAD_URL = VIDEO ? "https://creator.douyin.com/creator-micro/content/upload"
                         : "https://creator.douyin.com/creator-micro/content/upload?default-tab=3";
const HOME_URL = "https://creator.douyin.com/creator-micro/home";
__FIND_TEXT__
__FIT__
const out = (v) => console.log(JSON.stringify(v));
let snaps = 0;
const snap = (page, what) => D.dry
  ? page.screenshot({ path: D.shot.replace(/\.png$/, `-${String(++snaps).padStart(2, "0")}-${what}.png`) }).catch(() => {}) : null;
const SUGGEST = D.suggest !== false;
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

// Who can see the post: 发布设置 → 谁可以看 (公开 / 好友可见 / 仅自己可见, labels wrapping checkboxes).
// Test posts go out as 仅自己可见. When the choice cannot be confirmed on the page, nothing is published.
const VIS = { private: "仅自己可见", friends: "好友可见" };
async function setVisibility(page, want) {
  const label = VIS[want];
  if (!label) return { ok: true };
  const find = () => page.evaluate((label) => {
    for (const e of document.querySelectorAll("[data-pf-vis]")) e.removeAttribute("data-pf-vis");
    for (const el of document.querySelectorAll("label")) {
      if ((el.innerText || "").trim() !== label) continue;
      el.setAttribute("data-pf-vis", "");
      return { checked: !!el.querySelector("input")?.checked };
    }
    return null;
  }, label);
  const b = await find();
  if (!b) return { ok: false, why: "没找到「谁可以看」的设置" };
  if (!b.checked) {
    await page.click("[data-pf-vis]", { label });
    await page.waitForTimeout(800);
  }
  const state = await page.evaluate(() => {
    const o = {};
    for (const el of document.querySelectorAll("label")) {
      const t = (el.innerText || "").trim();
      if (t === "公开" || t === "好友可见" || t === "仅自己可见") o[t] = !!el.querySelector("input")?.checked;
    }
    return o;
  });
  return state[label] && !state["公开"] ? { ok: true } : { ok: false, why: `选了「${label}」，但页面上没变过来` };
}

const EDITOR = "[data-slate-editor='true']";
const MAX_TOPICS = 10;
const THEIRS_FIRST = 5;
const TITLE_MAX = 20;
const bare = (s) => String(s || "").replace(/^#+/, "").replace(/\s+/g, "");
const same = (a, b) => bare(a).toLowerCase() === bare(b).toLowerCase();
// White space and zero-width marks out: texts compared however the editor lays out their lines.
const squash = (s) => String(s || "").replace(/[\s\u200b-\u200d\ufeff]/g, "");
// The text without the editor's zero-width marks and without its placeholder (shown while it is empty); null when it
// cannot be read (an empty text is "").
const plain = (page) => page.evaluate((sel) => {
  const el = document.querySelector(sel);
  if (!el) return null;
  let t = el.innerText ?? "";
  for (const ph of el.querySelectorAll("[data-slate-placeholder]")) t = t.replace(ph.innerText || ph.textContent || "", "");
  return t.replace(/\u200b/g, "");
}, EDITOR).catch(() => null);
// The names of the topics picked; null when they cannot be read.
const topicNames = (page) => page.evaluate((sel) => {
  const el = document.querySelector(sel);
  return el ? [...el.querySelectorAll('[data-mention="#"]')]
    .map((m) => (m.textContent || "").replace(/[\s\u200b-\u200d\ufeff]/g, "").replace(/^#/, "")) : null;
}, EDITOR).catch(() => null);
const rest = (page) => page.evaluate((sel) => {
  const el = document.querySelector(sel);
  if (!el) return null;
  const c = el.cloneNode(true);
  c.querySelectorAll('[data-mention="#"], [data-slate-placeholder]').forEach((m) => m.remove());
  return (c.textContent || "").replace(/[\s\u200b-\u200d\ufeff]/g, "");
}, EDITOR).catch(() => null);
// Both, to know the text is as it was; null when either cannot be read.
const state = async (page) => {
  const r = await rest(page);
  const t = await topicNames(page);
  return r === null || t === null ? null : { rest: r, topics: t.length };
};
const inEditor = (page) => page.evaluate((sel) => !!document.activeElement?.closest(sel), EDITOR).catch(() => false);
// Characters as shown, one Backspace each (a flag, an emoji with its parts); code points where the runtime has no
// Intl.Segmenter (then more keys than needed at most, each one looked after).
const graphemes = (s) => (typeof Intl.Segmenter === "function"
  ? [...new Intl.Segmenter("zh", { granularity: "grapheme" }).segment(s)].length : [...s].length);
// A topic's views as its row shows them ("701.1亿"); "0" (or "0.0") is a name nobody uses yet.
const known = (v) => /^\d+(\.\d+)?[万亿]?$/.test(v || "") && Number.parseFloat(v) > 0;
const zero = (v) => /^0+(\.0+)?$/.test(v || "");

// The cursor to the end of the text with the focus in it; false when the text will not take the focus (then nothing is
// typed, and no key is pressed that a button with the focus would take).
async function toEnd(page) {
  for (let i = 0; i < 3; i++) {
    if (!(await inEditor(page))) {
      const clicked = await page.click(EDITOR, { label: "post description" }).then(() => true).catch(() => false);
      if (!clicked) return false;
      await page.waitForTimeout(400);
    }
    if (await inEditor(page)) {
      await page.keyboard.press("Meta+ArrowDown");
      await page.keyboard.press("End");
      return true;
    }
  }
  return false;
}

async function takeBack(page, was, keys) {
  await page.keyboard.press("Escape");
  await page.waitForTimeout(200);
  const back = (n) => n.rest === was.rest && n.topics === was.topics;
  const intact = (n) => !!n && n.rest.startsWith(was.rest) && n.topics >= was.topics;
  let now = await state(page);
  if (now && back(now)) return true;
  if (!intact(now) || !(await toEnd(page))) return false;
  for (let i = 0; i < keys; i++) {
    if (!(await inEditor(page))) return false;
    await page.keyboard.press("Backspace");
    await page.waitForTimeout(80);
    now = await state(page);
    if (!intact(now)) return false;
    if (back(now)) return true;
  }
  return false;
}

// No topic went on: the blank lines made for them go again, white space only (`was`: the text before them).
async function unlines(page, was) {
  for (let i = 0; i < 4; i++) {
    const now = await plain(page);
    if (now === null || now === was || now === now.trimEnd() || now.trimEnd() !== was.trimEnd()) return;
    if (!(await toEnd(page))) return;
    await page.keyboard.press("Backspace");
    await page.waitForTimeout(80);
  }
}

// 抖音's recommendations for the note (推荐 under the text; the row shows four, +N hides the rest). The first ones are
// general until the pictures are read: wait until the list stops changing.
async function suggested(page) {
  const read = () => page.evaluate(() => {
    const t = [...document.querySelectorAll("*")].find((e) => !e.childElementCount && (e.textContent || "").trim() === "推荐");
    return t ? [...t.parentElement.querySelectorAll(".semi-tag-content")].map((c) => (c.textContent || "").trim()).filter((s) => s.startsWith("#")) : [];
  }).catch(() => []);
  await page.waitForTimeout(3000);
  let list = await read();
  for (let i = 0, steady = 0; i < 12 && steady < 3; i++) {
    await page.waitForTimeout(1000);
    const now = await read();
    steady = now.join("|") === list.join("|") ? steady + 1 : 0;
    list = now;
  }
  return [...new Set(list.map(bare).filter(Boolean))];
}

// The ones that fit the post, as the model says (fit.inc.mjs; none without a model).
const choose = (theirs) => fitAsk({ title: D.title, body: D.body, tags: D.tags, place: D.place }, theirs);

// One topic: "ok", "new" (a dry run that would make it), "missing", or "stuck" when what was typed for it could not be
// taken back out (then nothing more is typed, and the post does not go).
async function addTopic(page, name) {
  const typed = "#" + name;
  const was = await state(page);
  if (!was || !(await toEnd(page))) return "missing";
  await page.keyboard.type(typed, { delay: 50 }).catch(topicActionFailed);
  let landed = false;
  for (let i = 0; i < 6 && !landed; i++) {
    await page.waitForTimeout(300);
    landed = ((await plain(page)) ?? "").endsWith(typed);
  }
  let item = null;
  for (let i = 0; landed && i < 20 && !item; i++) {
    await page.waitForTimeout(400);
    item = await page.evaluate((want) => {
      const n = (s) => String(s || "").replace(/^#+/, "").replace(/\s+/g, "").toLowerCase();
      for (const e of document.querySelectorAll("[data-pf-topic]")) e.removeAttribute("data-pf-topic");
      for (const row of document.querySelectorAll("[class*='tag-hash']")) {
        const nameEl = row.querySelector("[class*='tag-hash-view-name']");
        if (!nameEl || !row.getBoundingClientRect().height || n(nameEl.textContent) !== n(want)) continue;
        const views = (row.innerText || "").split("\n").map((s) => s.trim()).filter(Boolean).pop() || "";
        row.setAttribute("data-pf-topic", "");
        row.scrollIntoView({ block: "nearest" });
        const r = row.getBoundingClientRect();
        const x = r.x + r.width / 2, y = r.y + r.height / 2;
        const hit = document.elementFromPoint(x, y);
        return { x, y, views, fresh: /^0+(\.0+)?$/.test(views), lands: !!hit && row.contains(hit) };
      }
      return null;
    }, name).catch(() => null);
  }
  const still = item && await page.evaluate((want) => {
    const n = (s) => String(s || "").replace(/^#+/, "").replace(/\s+/g, "").toLowerCase();
    const row = document.querySelector("[data-pf-topic]");
    const nameEl = row?.querySelector("[class*='tag-hash-view-name']");
    if (!nameEl || !row.getBoundingClientRect().height || n(nameEl.textContent) !== n(want)) return null;
    return (row.innerText || "").split("\n").map((s) => s.trim()).filter(Boolean).pop() || "";
  }, name).catch(() => null);
  if (item && item.lands && still !== null && (known(still) || (zero(still) && !D.dry))) {
    await page.click("[data-pf-topic]", { label: `topic ${name}`, timeout: 4000 }).catch(topicActionFailed);
    for (let i = 0; i < 12; i++) {
      await page.waitForTimeout(300);
      const names = await topicNames(page);
      // This one, in place of what was typed: one topic more, no #name left as text (else it is taken back below).
      if (names && names.length === was.topics + 1 && names.some((t) => same(t, name)) && (await rest(page)) === was.rest) return "ok";
    }
  }
  if (!(await takeBack(page, was, graphemes(typed) + 3))) return "stuck";
  return item?.fresh && D.dry ? "new" : "missing";
}

// `fit` while the post has fewer than 5, then `own`, then the rest of `fit` while there is room; room is counted from the
// topics really on the post after each one.
async function addTopics(page, fit, own) {
  const res = { fresh: [], theirs: 0, stuck: "" };
  const tried = ((await topicNames(page)) ?? []).map(bare);
  let have = tried.length;
  const tryOne = async (name, theirs) => {
    if (res.stuck || tried.some((t) => same(t, name))) return;
    tried.push(name);
    const r = await addTopic(page, name);
    if (r === "ok") {
      if (theirs) res.theirs++;
      have = (await topicNames(page))?.length ?? have + 1;
    } else if (r === "stuck") {
      res.stuck = name;
    } else if (r === "new") {
      res.fresh.push(name);
    }
  };
  for (const t of fit) {
    if (have >= THEIRS_FIRST || res.stuck) break;
    await tryOne(t, true);
  }
  for (const t of own) {
    if (res.stuck) break;
    if (have < MAX_TOPICS) await tryOne(t, false);
  }
  for (const t of fit) {
    if (have >= MAX_TOPICS || res.stuck) break;
    await tryOne(t, true);
  }
  return res;
}

function topicNote(t, total, pick) {
  return [
    `话题 ${total} 个${t.theirs ? `（推荐的 ${t.theirs} 个）` : ""}`,
    pick.note,
    t.fresh.length && "有新话题，正式发时建",
  ].filter(Boolean).join("，");
}

const tune = (t) => String(t || "").toLowerCase().replace(/[\s\u200b·•\-—_()（）《》"“”'‘’,，.。!！?？:：、|/]+/g, "");
async function musicRow(page) {
  return page.evaluate(() => {
    const vis = (e) => { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0; };
    for (const e of document.querySelectorAll("[data-pf-music-open]")) e.removeAttribute("data-pf-music-open");
    const labels = [...document.querySelectorAll("*")]
      .filter((e) => e.childElementCount === 0 && (e.innerText || "").trim() === "选择音乐" && vis(e));
    if (!labels.length) return null;
    labels.sort((a, b) => a.getBoundingClientRect().x - b.getBoundingClientRect().x);
    let row = labels[0];
    while (row && row.getBoundingClientRect().width < 500) row = row.parentElement;
    if (!row) return null;
    const text = (row.innerText || "").replace(/^\s*选择音乐\s*/, "").trim();
    const btn = [...row.querySelectorAll("*")]
      .filter((e) => vis(e) && /^(选择音乐|更换音乐|修改音乐|更换|修改)$/.test((e.innerText || "").trim())).pop();
    if (btn && btn !== labels[0]) btn.setAttribute("data-pf-music-open", "");
    return { text, button: !!btn && btn !== labels[0] };
  });
}
const sheetCards = (page) => page.evaluate(() =>
  [...document.querySelectorAll(".semi-sidesheet [class*=card-wrapper]")].map((c) => ({
    name: (c.querySelector("[class*=song-name]")?.innerText || "").trim(),
    author: (c.querySelector("[class*=song-author]")?.innerText || "").trim(),
  })));
// The song asked for, picked and read back from the row: { ok, name, author } or { ok: false, why }. By name: the first
// card whose name is in what was asked, the rest of it (if any) being its singer; else 抖音's first recommendation.
// Every click and the typing are on elements (the page brings them into view itself).
async function pickMusic(page, want) {
  if (!(await musicRow(page))?.button) return { ok: false, why: "找不到「选择音乐」" };
  await page.click("[data-pf-music-open]", { label: "选择音乐" });
  const opened = await page.waitForSelector(".semi-sidesheet [class*=card-wrapper]", { state: "visible", timeout: 10000 })
    .then(() => true).catch(() => false);
  if (!opened) return { ok: false, why: "「选择音乐」没打开" };
  const before = await sheetCards(page);
  if (want.name) {
    const box = ".semi-sidesheet input[placeholder='搜索音乐']";
    const has = await page.waitForSelector(box, { state: "visible", timeout: 5000 }).then(() => true).catch(() => false);
    if (!has) return { ok: false, why: "选歌面板里没有搜索框" };
    await page.click(box, { label: "搜索音乐" });
    await page.keyboard.type(want.name, { delay: 50 });
    await page.press(box, "Enter");
    const was = JSON.stringify(before.slice(0, 3).map((c) => c.name));
    const came = await page.waitForFunction((was) => {
      const sheet = document.querySelector(".semi-sidesheet");
      const spinning = !!sheet?.querySelector("[class*=spin], [class*=loading], [class*=Loading]");
      const names = [...(sheet?.querySelectorAll("[class*=card-wrapper] [class*=song-name]") || [])]
        .slice(0, 3).map((e) => (e.innerText || "").trim());
      return !spinning && names.length > 0 && JSON.stringify(names) !== was;
    }, was, { timeout: 30000 }).then(() => true).catch(() => false);
    if (!came && !(await sheetCards(page)).length) return { ok: false, why: `曲库搜「${want.name}」30 秒没出结果` };
  }
  const cards = await sheetCards(page);
  let k = -1;
  if (want.name) {
    const q = tune(want.name);
    k = cards.findIndex((c) => {
      const n = tune(c.name), a = tune(c.author);
      if (!n || !q.includes(n)) return false;
      const rest = q.replace(n, "");
      return rest === "" || (a !== "" && (a.includes(rest) || rest.includes(a)));
    });
  } else if (cards.length) {
    k = 0;
  }
  if (k < 0) return { ok: false, why: want.name ? `没找到这首歌「${want.name}」` : "推荐里没有歌" };
  const pick = cards[k];
  // The card marked, hovered (its 使用 shows on hover), then its 使用 clicked.
  const marked = await page.evaluate((k) => {
    for (const e of document.querySelectorAll("[data-pf-song]")) e.removeAttribute("data-pf-song");
    const c = document.querySelectorAll(".semi-sidesheet [class*=card-wrapper]")[k];
    if (!c) return false;
    c.setAttribute("data-pf-song", "");
    return true;
  }, k);
  if (!marked) return { ok: false, why: "选中的歌不见了" };
  await page.hover("[data-pf-song]", { label: `选中 ${pick.name}` });
  // Its 使用, once shown, marked [data-pf-use].
  const shows = await page.waitForFunction(() => {
    for (const e of document.querySelectorAll("[data-pf-use]")) e.removeAttribute("data-pf-use");
    const b = [...(document.querySelector("[data-pf-song]")?.querySelectorAll("button") || [])]
      .find((x) => (x.innerText || "").trim() === "使用" && x.getBoundingClientRect().width > 0);
    if (b) b.setAttribute("data-pf-use", "");
    return !!b;
  }, undefined, { timeout: 5000 }).then(() => true).catch(() => false);
  if (!shows) return { ok: false, why: `「${pick.name}」没有「使用」按钮` };
  await page.click("[data-pf-use]", { label: `使用 ${pick.name}` });
  await page.waitForSelector(".semi-sidesheet [class*=card-wrapper]", { state: "hidden", timeout: 8000 }).catch(() => {});
  // The row shows the song once it is on the post.
  await page.waitForFunction((n) => {
    const tune = (t) => String(t || "").toLowerCase().replace(/\s+/g, "");
    return [...document.querySelectorAll("*")].some((e) => e.childElementCount === 0 && tune(e.innerText) === tune(n));
  }, pick.name, { timeout: 8000 }).catch(() => {});
  const after = await musicRow(page);
  if (!tune(after?.text).includes(tune(pick.name))) {
    return { ok: false, why: `配乐没选上（页面显示「${(after?.text || "").slice(0, 30)}」）` };
  }
  return { ok: true, name: pick.name, author: pick.author };
}

const KIND = VIDEO ? "video" : "image";
const kept = (page) => page.evaluate(() => {
  const out = [];
  for (let i = 0; i < localStorage.length; i++) {
    const k = localStorage.key(i) || "";
    const video = k.startsWith("publish_form_cache:");
    if (!video && !k.startsWith("publish_cache:")) continue;
    let j = null;
    const raw = localStorage.getItem(k) || "";
    if (raw.trim() === "null") continue;
    try { j = JSON.parse(raw); } catch {}
    const file = j?.cache?.longFileInfo;
    out.push({ kind: video ? "video" : k.split(":").pop(),
      md5s: Array.isArray(j?.files) ? j.files.map((f) => String(f?.uploadFile?.imageMd5 || "")) : [],
      file: file ? { name: String(file.name || ""), size: Number(file.size) || 0 } : null });
  }
  return out;
}).catch(() => null);
// Only those of this run's kind: the other kind's is neither touched nor written over by this run.
const keptHere = async (page) => (await kept(page))?.filter((c) => c.kind === KIND) ?? null;

let ours = [];
let ourVideo = null;
try {
  if (VIDEO) {
    const { stat } = await import("node:fs/promises");
    ourVideo = { name: String(D.video).split("/").pop(), size: (await stat(D.video)).size };
  } else {
    const { createHash } = await import("node:crypto");
    const { readFile } = await import("node:fs/promises");
    ours = await Promise.all(D.images.map(async (f) => createHash("md5").update(await readFile(f)).digest("hex")));
  }
} catch {
  ours = [];
  ourVideo = null;
}
// An unfinished post is this run's when it holds this run's files: every picture one of this run's, the video this run's.
function isThisRuns(c) {
  if (VIDEO) return !!c.file && !!ourVideo && c.file.name === ourVideo.name && c.file.size === ourVideo.size;
  const pics = c.md5s.filter(Boolean);
  return pics.length > 0 && ours.length > 0 && pics.every((m) => ours.includes(m));
}

// The 放弃 inside the prompt itself, not any 放弃 on the page: marked [data-pf-drop] to be clicked as an element.
const dropPoint = (page) => page.evaluate(() => {
  for (const e of document.querySelectorAll("[data-pf-drop]")) e.removeAttribute("data-pf-drop");
  for (const b of document.querySelectorAll("button, span, div")) {
    if (b.childElementCount || (b.textContent || "").trim() !== "放弃" || !b.getBoundingClientRect().width) continue;
    let box = b.parentElement;
    for (let i = 0; i < 6 && box; i++, box = box.parentElement) {
      if (/你还有上次未发布的/.test(box.innerText || "")) {
        b.setAttribute("data-pf-drop", "");
        return true;
      }
    }
  }
  return false;
}).catch(() => false);

let started = false;
async function leave(page) {
  await page.goto(HOME_URL, { timeout: 30000 }).catch(() => {});
  const info = await page.info().catch(() => null);
  if (info && info.dialog) await page.acceptDialog().catch(() => {});
  if (!started) return "";
  // Written as the editor is left: looked for a few times before it is taken as nothing left.
  let left = null;
  for (let i = 0; i < 4 && !(left && left.length); i++) {
    await page.waitForTimeout(700);
    left = await keptHere(page);
  }
  if (left && !left.length) return "";
  const mine = (k) => !!k && k.length === 1 && isThisRuns(k[0]);
  if (!mine(left)) {
    // Plain text, not JSON: the worker reads the last JSON line as the result.
    console.log("unfinished post kept: not certainly this run's");
    return left === null ? "看不出抖音里有没有留下本次没发完的作品" : "抖音里留着一份没发完的作品，认不出是这次的，没放弃";
  }
  await page.goto(UPLOAD_URL, { timeout: 60000 }).catch(() => {});
  await page.waitForSelector("input[type=file]", { timeout: 30000 }).catch(() => {});
  let gone = false;
  for (let i = 0; i < 6 && !gone; i++) {
    await page.waitForTimeout(600);
    const k = await keptHere(page);
    gone = !!k && !k.length;
    // Looked at again before each click: changed in between, it stays.
    if (gone || !mine(k)) break;
    if (await dropPoint(page)) {
      await page.click("[data-pf-drop]", { label: "drop this run's draft" });
      await page.waitForTimeout(1200);
    }
  }
  if (!gone) {
    const k = await keptHere(page);
    gone = !!k && !k.length;
  }
  console.log(gone ? "unfinished post dropped" : "unfinished post not dropped");
  await page.waitForTimeout(500);
  await page.goto(HOME_URL, { timeout: 30000 }).catch(() => {});
  return gone ? "" : "本次没发完的作品没能放弃，下次发之前要在抖音里放弃";
}

// The result, after leaving: what leaving adds goes into its message.
async function end(result) {
  let note = "";
  try {
    note = await leave(page);
  } catch {
    note = "收尾时出了错，抖音里可能留着本次没发完的作品";
  }
  out(note ? { ...result, message: `${result.message}；${note}` } : result);
  process.exit(0);
}

const page = (await task.pages())[0] ?? await task.newPage();
// The upload page opens on 发布视频 by default; tab 3 is 发布图文.
await page.goto(UPLOAD_URL, { timeout: 60000 });
await page.waitForTimeout(4000);
const url = await page.url();
const text = await page.evaluate(() => document.body.innerText.slice(0, 400));
if (url.includes("login") || /扫码登录|登录后/.test(text)) {
  out({ state: "needs_user", message: "抖音要先登录：在 Mac 的 ego lite 里打开抖音创作者中心扫码" });
  process.exit(0);
}

const ready = await page.waitForSelector("input[type=file]", { timeout: 30000 }).then(() => true).catch(() => false);
const before = ready ? await keptHere(page) : null;
const prompt = ready ? await page.evaluate(() => /你还有上次未发布的/.test(document.body.innerText)).catch(() => null) : null;
if (before === null || prompt === null) {
  await page.screenshot({ path: D.shot }).catch(() => {});
  out({ state: "failed", message: "抖音上传页没打开好，看不出有没有上次没发完的作品，没发" });
  process.exit(0);
}
if (before.length || prompt) {
  out({ state: "needs_user", message: "抖音里有上次没发完的作品：在 Mac 的 ego lite 里打开抖音创作者中心，继续编辑或放弃后再重发" });
  process.exit(0);
}
if (VIDEO) {
  // Prefer the input that takes videos; fall back to the first file input.
  const hasVideoInput = await page.evaluate(() => document.querySelectorAll("input[type=file][accept*='video']").length > 0);
  await page.setInputFiles(hasVideoInput ? "input[type=file][accept*='video'] >> nth=0" : "input[type=file] >> nth=0", [D.video]);
} else {
  await page.setInputFiles("input[type=file] >> nth=0", D.images);
}
// From here leaving keeps this run's post as 「上次未发布的」: `leave` drops it.
started = true;
const editor = await page.waitForSelector("input[placeholder*='标题']", { state: "visible", timeout: 120000 })
  .then(() => true).catch(() => false);
if (!editor) {
  await page.screenshot({ path: D.shot }).catch(() => {});
  await end({ state: "failed", message: "抖音上传页没出现编辑框，页面可能改版了" });
}
if (VIDEO) {
  // The editor opens while the video is still uploading: wait until the page offers to replace it
  // (重新上传 / 更换视频) and no longer says it is uploading. Publishing earlier would fail or post nothing.
  const uploaded = await page.waitForFunction(() => {
    const t = document.body.innerText;
    return /重新上传|更换视频|替换视频|上传成功|上传完成/.test(t) && !/正在上传|取消上传|上传中\s*\d/.test(t);
  }, undefined, { timeout: D.videoWait || 10 * 60 * 1000 }).then(() => true).catch(() => false);
  if (!uploaded) {
    await page.screenshot({ path: D.shot }).catch(() => {});
    await end({ state: "failed", message: "视频没传完（等了 10 分钟），或者抖音页面改版了" });
  }
}
await page.waitForTimeout(4000);
await snap(page, VIDEO ? "传完视频" : "传完图");
await page.fill("input[placeholder*='标题']", D.title);
await page.click(EDITOR, { label: "post description" });
if (!(await inEditor(page))) {
  await page.screenshot({ path: D.shot }).catch(() => {});
  await end({ state: "failed", message: "抖音的作品描述没拿到光标，没填也没发" });
}
await page.keyboard.insertText(D.body);
const bodyTyped = await plain(page);
const bodyRest = await rest(page);
if (bodyTyped === null || bodyRest === null || bodyRest !== squash(D.body)) {
  await page.screenshot({ path: D.shot }).catch(() => {});
  await end({ state: "failed", message: bodyTyped === null || bodyRest === null
    ? "抖音的作品描述读不出来，没填话题也没发" : "抖音的作品描述没填全（和要发的不一样），没发" });
}
await snap(page, "标题正文");
const own = (D.tags || []).map(bare).filter(Boolean);
const theirs = SUGGEST && FIT_MODEL ? await suggested(page) : [];
// The topics go on a line of their own after a blank one: Enter only while the focus is in the text (on a button that
// has it, Enter would press it).
const beforeLines = await plain(page);
if (D.body && (await toEnd(page))) {
  for (let i = 0; i < 2 && (await inEditor(page)); i++) await page.keyboard.press("Enter");
}
const pick = SUGGEST ? await choose(theirs) : { topics: [], note: "" };
const topics = await addTopics(page, pick.topics, own);
const topicsNow = (await topicNames(page)) ?? [];
if (!topicsNow.length && beforeLines !== null) await unlines(page, beforeLines);
await page.waitForTimeout(800);
await page.keyboard.press("Escape");
await page.waitForTimeout(700);
// One-time feature tips ("我知道了") sit over the editor; close them.
await page.evaluate(() => {
  for (const e of document.querySelectorAll("button, [role=button]")) {
    const r = e.getBoundingClientRect();
    if ((e.innerText || "").trim() === "我知道了" && r.width > 0 && r.height > 0) { e.click(); break; }
  }
});
await page.waitForTimeout(500);
await snap(page, "话题");
// The text as it is to go out: checked again before 发布.
const textSet = await plain(page);
const vis = await setVisibility(page, D.visibility);
if (!vis.ok) {
  await page.screenshot({ path: D.shot }).catch(() => {});
  await end({ state: "failed", message: `${vis.why}，按要求不能公开发，没发` });
}
const visNote = VIS[D.visibility] ? `，「谁可以看」选好了「${VIS[D.visibility]}」` : "";
await snap(page, "谁可以看");
// The song asked for (图文): picked and read back, else nothing goes (never without the music asked for).
let music = null;
if (!VIDEO && D.music) {
  music = await pickMusic(page, D.music);
  if (!music.ok) {
    await page.screenshot({ path: D.shot }).catch(() => {});
    await end({ state: "failed", message: `抖音${music.why}，没发` });
  }
}
const musicNote = music?.ok ? `，配乐选好了「${music.name}${music.author ? ` - ${music.author}` : ""}」` : "";
if (VIDEO && D.cover != null) {
  const vertical = "^竖(版)?封面(3[:：]4)?$";
  const horizontal = "^横(版)?封面(4[:：]3)?$";
  const entry = "^(选择|设置|更换|修改|编辑|上传)封面$";
  for (const [name, label, otherLabel] of [["竖封面", vertical, horizontal], ["横封面", horizontal, vertical]]) {
    const error = await uploadVideoCover(page, D.cover, { label, otherLabel, entry });
    if (error) {
      await page.screenshot({ path: D.shot }).catch(() => {});
      await end({ state: "failed", message: `抖音封面没换成：${name}${error}，没发` });
    }
  }
  if (D.dry) await page.evaluate(() =>
    document.querySelector("[data-pf-video-cover-card]")?.scrollIntoView({ block: "center" })).catch(() => {});
}
await page.screenshot({ path: D.shot }).catch(() => {});

const musicNow = music?.ok ? (await musicRow(page))?.text ?? "" : null;
const musicKept = !music?.ok || tune(musicNow).includes(tune(music.name));

// 发布 is a plain <button> on Douyin's page (not in a shadow root): bring it into view and check that a click at
// its center reaches the button itself, not a tip or pop-up over it.
let confirmTime;
try { confirmTime = await nativeSchedule(page, "dy", D.nativeSchedule); }
catch (e) { await end({ state: "failed", message: e.message }); }
if (D.nativeSchedule) await page.screenshot({ path: D.shot });
const pressPoint = () => page.evaluate(() => {
  const btns = [...document.querySelectorAll("button")].filter((b) => (b.innerText || "").trim() === "发布");
  if (btns.length !== 1) return { n: btns.length };
  const b = btns[0];
  for (const e of document.querySelectorAll("[data-pf-publish]")) e.removeAttribute("data-pf-publish");
  b.setAttribute("data-pf-publish", "");
  b.scrollIntoView({ block: "center" });
  const r = b.getBoundingClientRect();
  const x = r.x + r.width / 2;
  const y = r.y + r.height / 2;
  const hit = document.elementFromPoint(x, y);
  return { n: 1, x, y, lands: !!hit && (hit === b || b.contains(hit)), disabled: b.disabled };
});
await page.waitForTimeout(300);
let press = await pressPoint();
if (press.n === 1 && !press.lands) {
  await page.keyboard.press("Escape");
  await page.waitForTimeout(600);
  press = await pressPoint();
}
const publishBoxes = press.n === 1 ? [{ x: press.x, y: press.y }] : new Array(press.n).fill(null);
const canPress = press.n === 1;
const textNow = await plain(page);
const restNow = await rest(page);
const finalTopics = await topicNames(page);
const skipped = skippedTopicNote(own, pick.topics, finalTopics ?? topicsNow);
const extra = topicNote(topics, finalTopics?.length ?? 0, pick) + skipped;
const titleNow = await page.evaluate(() => document.querySelector("input[placeholder*='标题']")?.value ?? null).catch(() => null);
const wantTitle = String(D.title || "").replace(/\r\n?|\n/g, " ");
// As given, or as the box cuts it: at 20 UTF-16 units (half an emoji dropped or kept), or at 20 characters as shown.
const cut16 = wantTitle.slice(0, TITLE_MAX);
const titles = [wantTitle, cut16, cut16.replace(/[\uD800-\uDBFF]$/, ""), [...wantTitle].slice(0, TITLE_MAX).join("")];
const titleOk = typeof titleNow === "string" && titles.includes(titleNow);
// A chip may vanish when the editor loses focus. Only a subset is safe, with all required text intact.
const missingOnly = finalTopics && finalTopics.length < topicsNow.length && finalTopics.every(t => topicsNow.includes(t));
const why = textNow === null || textSet === null || !finalTopics || !squash(textNow).startsWith(squash(bodyTyped))
    || (!missingOnly && (squash(textNow) !== squash(textSet) || finalTopics.length !== topicsNow.length)) ? "正文在填完话题后被改动了"
  : topics.stuck && finalTopics.some(t => !own.concat(pick.topics).some(name => same(t, name))) ? "描述里多出了别的话题"
  : restNow !== bodyRest ? "正文里多了话题以外的字"
  : !titleOk ? "标题和要填的不一样" : "";
const textKept = !why && musicKept;

if (D.dry) {
  await page.screenshot({ path: D.shot.replace(/\.png$/, "-button.png") }).catch(() => {});
  const lands = canPress && press.lands;
  const button = canPress ? (lands ? (press.disabled ? "发布按钮找到了，但是灰的（可能还在上传）" : "发布按钮找到了，点击位置正落在按钮上")
    : "发布按钮找到了，但上面盖着别的东西") : `发布按钮找到 ${publishBoxes.length} 个`;
  await end({ state: textKept && canPress && lands && !press.disabled ? "done" : "failed",
    detail: { topics: finalTopics, suggested: theirs, picked: pick, text: textNow, title: titleNow, typedAsGiven: bodyRest === squash(D.body) },
    message: `试运行，没点发布：${textKept ? "" : `${why || "配乐不见了"}（正式发会停下），`}填好了${VIDEO ? "视频" : "图"}和文案${musicNote}${visNote}，${button}，${extra}` });
}

if (!textKept) {
  await page.screenshot({ path: D.shot }).catch(() => {});
  await end({ state: "failed", message: `${why || "选好的配乐不见了"}，没发；去 Mac 上看一眼再重发` });
}

if (!canPress) {
  await end({ state: "failed", message: `发布按钮找到 ${publishBoxes.length} 个，没敢点，页面可能改版了` });
}
if (!press.lands || press.disabled) {
  await page.screenshot({ path: D.shot }).catch(() => {});
  await end({ state: "failed", message: press.disabled ? "发布按钮是灰的（可能还在上传），没点" : "发布按钮上盖着别的东西（提示或弹窗），没点；去 Mac 上看一眼再重发" });
}
press = await pressPoint();
if (press.n !== 1 || !press.lands || press.disabled) {
  await page.screenshot({ path: D.shot }).catch(() => {});
  await end({ state: "failed", message: "发布按钮被盖住或是灰的，没点；去 Mac 上看一眼再重发" });
}
await confirmTime();
console.log("ONEFLOW_SUBMIT " + JSON.stringify({ at: Date.now(), title: titleNow, body: D.body, topicNote: skipped }));
await page.click("[data-pf-publish]", { label: "publish post" });
const said = new Set();
const sayNow = () => page.evaluate(() => {
  const vis = (e) => { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0; };
  return [...document.querySelectorAll("[class*=toast], [class*=Toast], [class*=modal], [class*=Modal], [role=dialog], [class*=notification]")]
    .filter(vis).map((e) => (e.innerText || "").trim().replace(/\s+/g, " ").slice(0, 80)).filter(Boolean);
}).catch(() => []);
const verifying = () => page.evaluate(() => /接收短信验证码|短信验证码|身份验证|使用原设备扫码/.test(document.body.innerText)).catch(() => false);
const publishing = () => page.evaluate(() => /正在发布|发布中/.test(document.body.innerText)).catch(() => false);
const verifyWait = Number(D.verifyWaitMs) > 0 ? Number(D.verifyWaitMs) : 600000;
let asked = false;
let answeredAt = 0;
let pressedAgain = false;
let ok = false;
let until = Date.now() + 120000;
for (let i = 0; !ok && Date.now() < until; i++) {
  await page.waitForTimeout(1000);
  const now = await verifying();
  if (now && !asked) {
    asked = true;
    until = Date.now() + verifyWait;
    await page.screenshot({ path: D.shot.replace(/\.png$/, "-verify.png") }).catch(() => {});
  }
  if (asked && !now && !answeredAt) {
    answeredAt = Date.now();
    until = Math.max(until, answeredAt + 120000);
  }
  if (now) answeredAt = 0;
  if (!D.nativeSchedule && answeredAt && !pressedAgain && Date.now() - answeredAt > 10000 && !(await publishing())) {
    const again = await pressPoint();
    if (again.n === 1 && again.lands && !again.disabled) {
      await confirmTime();
      pressedAgain = true;
      await page.click("[data-pf-publish]", { label: "publish post again" });
    }
  }
  for (const t of await sayNow()) said.add(t);
  if (i === 3) await page.screenshot({ path: D.shot.replace(/\.png$/, "-3s.png") }).catch(() => {});
  ok = await page.evaluate(() => /发布成功|作品管理/.test(document.body.innerText) || /content\/manage/.test(location.href)).catch(() => false);
}
await page.screenshot({ path: D.shot.replace(/\.png$/, "-after.png") }).catch(() => {});
if (ok) {
  const how = asked ? (pressedAgain ? "过了短信验证后重点了一次发布，" : "过了短信验证，") : "";
  await end({ state: "submitted", message: how + (VIS[D.visibility] ? `已发布（${VIS[D.visibility]}）` : "已发布") + `；${extra}` });
}
// Videos can be held back for a cover; say so instead of a generic failure.
const pageText = await page.evaluate(() => document.body.innerText).catch(() => "");
const cover = VIDEO && /请(先)?(设置|选择)封面|封面.{0,6}(必填|未设置)/.test(pageText);
const heard = [...said].join(" / ").slice(0, 90);
if (asked && await verifying()) {
  await end({ state: "needs_user", message: "抖音要短信验证码才能发：在 Mac 的 ego lite 里打开抖音创作者中心，按提示输入验证码或用手机扫码，再在手机上重发" });
}
await end({ state: "failed", message: cover ? "抖音要先选封面：在 Mac 上打开抖音创作者中心补一下"
  : `点了发布，但没看到成功提示${heard ? `（页面提示：${heard}）` : ""}，去抖音确认一下` });
