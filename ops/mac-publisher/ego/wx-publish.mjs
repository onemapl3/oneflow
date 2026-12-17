const D = __DATA__;
__PLAIN_TOPICS__
const out = (v) => console.log(JSON.stringify(v));
const SPACE = D.accountSpace ?? D.space ?? "pubflow 发布";
const HOME_URL = "https://mp.weixin.qq.com/";
const MAX_IMAGES = 20;
const clip = (s, max) => Array.from(String(s || "")).slice(0, max).join("");

const handed = (await listTaskSpaces()).find((s) => s.name === SPACE && s.ownership === "agentDelegatedToUser");
if (handed && D.dry === true && D.space != null) {
  out({ state: "needs_user", handoff: true, message: `ego lite 已把「${SPACE}」交给本人，试运行已停下` });
  process.exit(0);
}
let task;
try {
  task = handed ? await takeOverTaskSpace(handed.id) : await taskSpace(SPACE);
} catch (e) {
  console.error(String(e));
  out(handed
    ? { state: "needs_user", handoff: true, attention: "browser_in_use", message: (D.machine || "发布机") + " 的浏览器正在被人操作，操作完会自动接回" }
    : { state: "failed", message: `ego lite 打不开「${SPACE}」：${String(e?.message || e).slice(0, 100)}` });
  process.exit(0);
}

const page = (await task.pages())[0] ?? await task.newPage();
const startedAt = new Date();

const ARTICLE = D.mode === "article";
const A = ARTICLE ? (D.article || {}) : null;
const title = ARTICLE
  ? clip(String(A.title || D.title || "").trim(), 64)
  : clip(String(D.title || "").trim() || String(D.body || "").trim().split("\n")[0] || "图集", 20);
const tail = (s) => (s ? "，" + s : "");
let note = "";
let topicNote = "";
if (!ARTICLE && Array.from(String(D.title || "").trim()).length > 20) note += "，标题超过 20 字，已截短";

// A check that only a person can pass (登录, 验证): the run stops and says so, never tries again.
const BLOCK = /安全验证|身份验证|验证码|扫码验证|管理员.{0,8}(验证|扫码|确认)|操作频繁|账号.{0,6}(异常|被限制|封)|风险/;
const blocked = () => page.evaluate((src) => new RegExp(src).test(document.body.innerText.slice(0, 3000)), BLOCK.source).catch(() => false);
const shot = (suffix = "") => page.screenshot({ path: suffix ? D.shot.replace(/\.png$/, `${suffix}.png`) : D.shot }).catch(() => {});
const token = async () => new URL(await page.url()).searchParams.get("token");
const LOGIN_MSG = "公众号要重新扫码：在 Mac 的 ego lite 里打开 mp.weixin.qq.com 用微信扫码登录，再在手机上重发（发布机没有再试）";

// Leaves the editor (it asks nothing; what was typed stays as a 草稿) for the home page.
let editorOpened = false;
async function end(result) {
  if (D.dry && editorOpened) {
    const cleaned = await removeOwnDraft();
    if (cleaned === "removed") result.message += "；后台自动存的草稿已清掉";
    else if (cleaned !== "no draft") result.message += `；后台自动存的草稿没清掉（${cleaned}），请去草稿箱看一眼`;
  }
  try { await page.goto(HOME_URL, { timeout: 30000, waitUntil: "domcontentloaded" }); } catch { /* left as it is */ }
  out(result);
  process.exit(0);
}

// The 草稿箱 holds what the editor saved by itself (a 贴图 shows up under 文章 as well as under 贴图, so both lists are
// looked at). A dry run takes its own out: the one card with exactly this title, updated today (shown as HH:MM) not
// before this run began, and only if it is the only one in that list. Others are never touched.
async function removeOwnDraft() {
  const results = [];
  try {
    const tk = await token();
    const lists = [
      `https://mp.weixin.qq.com/cgi-bin/appmsg?begin=0&count=10&type=77&action=list_card&token=${tk}&lang=zh_CN`,
      `https://mp.weixin.qq.com/cgi-bin/appmsg?begin=0&count=10&type=77&action=list&item_show_type=8&token=${tk}&lang=zh_CN`,
    ];
    const minute = startedAt.getHours() * 60 + startedAt.getMinutes() - 1;
    for (const list of lists) {
      await page.goto(list, { timeout: 40000, waitUntil: "domcontentloaded" });
      await page.waitForTimeout(3500);
      const found = await page.evaluate((args) => {
        const norm = (s) => String(s || "").replace(/\u00a0/g, " ").trim();
        const mine = [...document.querySelectorAll(".publish_card_container")].filter((c) => {
          const lines = norm(c.innerText).split("\n").map(norm).filter(Boolean);
          const m = (lines[lines.length - 1] || "").match(/^更新于 (\d\d):(\d\d)$/);
          return lines[0] === args.title && m && Number(m[1]) * 60 + Number(m[2]) >= args.minute;
        });
        if (mine.length !== 1) return { n: mine.length };
        mine[0].setAttribute("data-pf-mine", "");
        return { n: 1 };
      }, { title: title.replace(/\u00a0/g, " "), minute });
      if (found.n === 0) continue;
      if (found.n !== 1) { results.push("several drafts, left"); continue; }
      await page.hover("[data-pf-mine]");
      const trash = await page.evaluate(() => {
        const b = document.querySelector("[data-pf-mine] .weui-desktop-popover__target a.weui-desktop-icon-btn");
        if (!b) return false;
        b.setAttribute("data-pf-del", "");
        return true;
      });
      if (!trash) { results.push("no delete button"); continue; }
      await page.click("[data-pf-del]", { label: "delete own draft" });
      await page.waitForTimeout(1200);
      const confirm = await page.evaluate(() => {
        const bs = [...document.querySelectorAll("[data-pf-mine] button")].filter((b) => (b.innerText || "").trim() === "删除" && b.getBoundingClientRect().width > 0);
        if (bs.length !== 1) return false;
        bs[0].setAttribute("data-pf-confirm", "");
        return true;
      });
      if (!confirm) { results.push("no confirm button"); continue; }
      await page.click("[data-pf-confirm]", { label: "confirm delete own draft" });
      await page.waitForTimeout(2500);
      results.push("removed");
    }
  } catch (e) {
    results.push("cleanup failed: " + String(e?.message || e).slice(0, 80));
  }
  return results.length ? results.join("; ") : "no draft";
}

// ---- login ----
await page.goto(HOME_URL, { timeout: 60000, waitUntil: "domcontentloaded" });
await page.waitForTimeout(3500);
const loggedIn = async () => {
  const u = await page.url();
  return /mp\.weixin\.qq\.com\/cgi-bin\//.test(u) && /token=\d+/.test(u);
};
if (!(await loggedIn())) {
  await shot("-login");
  out({ state: "needs_user", message: LOGIN_MSG });
  process.exit(0);
}
if (await blocked()) {
  await shot("-verify");
  out({ state: "needs_user", message: "公众号后台要验证身份：在 Mac 的 ego lite 里处理验证，再在手机上重发（发布机没有再试）" });
  process.exit(0);
}

// ---- open the editor ----
const tk = await token();
const EDITOR = `https://mp.weixin.qq.com/cgi-bin/appmsg?t=media/appmsg_edit_v2&action=edit&isNew=1&type=77&createType=${ARTICLE ? 0 : 8}&token=${tk}&lang=zh_CN`;
editorOpened = true;
await page.goto(EDITOR, { timeout: 60000, waitUntil: "domcontentloaded" });
const editorUp = await page.waitForSelector(".ProseMirror", { timeout: 40000 }).then(() => true).catch(() => false);
if (!editorUp) {
  if (!(await loggedIn())) { await shot("-login"); out({ state: "needs_user", message: LOGIN_MSG }); process.exit(0); }
  await shot();
  await end({ state: "failed", message: "公众号的编辑页没打开，页面可能改版了" });
}
await page.waitForTimeout(2500);
// The editor greets with tips (「我知道了」) now and then: closed, a few times at most.
for (let i = 0; i < 4; i++) {
  const n = await page.evaluate(() => {
    const bs = [...document.querySelectorAll("button, a")].filter((b) => /^(我知道了|知道了)$/.test((b.innerText || "").trim()) && b.getBoundingClientRect().width > 0);
    bs.forEach((b, k) => b.setAttribute("data-pf-know", String(k)));
    return bs.length;
  }).catch(() => 0);
  if (!n) break;
  await page.click("[data-pf-know='0']", { label: "dismiss tip" }).catch(() => {});
  await page.waitForTimeout(800);
  await page.evaluate(() => document.querySelectorAll("[data-pf-know]").forEach((e) => e.removeAttribute("data-pf-know"))).catch(() => {});
}
await page.evaluate(() => {
  const pm = [...document.querySelectorAll(".ProseMirror")].filter((e) => e.getBoundingClientRect().width > 0);
  if (pm[0]) pm[0].setAttribute("data-pf-title", "");
  if (pm[1]) pm[1].setAttribute("data-pf-body", "");
});

const toMiddle = (sel) => page.evaluate((s) => document.querySelector(s)?.scrollIntoView({ block: "center", behavior: "instant" }), sel).catch(() => {});
async function typeInto(sel, text, label) {
  await toMiddle(sel);
  await page.click(sel, { label });
  await page.keyboard.insertText(text);
}
// Puts the caret at the end of the body, where the next paragraph or photo goes.
const caretToEnd = () => page.evaluate(() => {
  const el = document.querySelector("[data-pf-body]");
  el.focus();
  const sel = getSelection();
  sel.selectAllChildren(el);
  sel.collapseToEnd();
});
const bodyImages = () => page.evaluate(() => document.querySelector("[data-pf-body]")?.querySelectorAll("img").length ?? 0).catch(() => 0);
const bodyText = () => page.evaluate(() => document.querySelector("[data-pf-body]")?.innerText ?? "").catch(() => "");
const squash = (s) => String(s || "").replace(/[\s ]/g, "");

// ---- 贴图 ----
if (!ARTICLE) {
  if ((D.images || []).length > MAX_IMAGES) { await end({ state: "failed", message: `公众号贴图一条最多 ${MAX_IMAGES} 张，这条有 ${D.images.length} 张，没发` }); }
  const images = D.images || [];
  if (!images.length) { await end({ state: "failed", message: "这条稿没有图，公众号贴图至少要一张，没发" }); }
  const body = String(D.body || "").trim();
  if (Array.from(body).length > 1000) await end({ state: "failed", message: "公众号贴图正文超过 1000 字，没发" });
  const { text: desc, names, added } = plainTopics(body, D.tags || [], "\n", value => Array.from(value).length <= 1000);
  await page.setInputFiles("input[type=file] >> nth=1", images);
  const up = await page.waitForFunction((n) => {
    const items = [...document.querySelectorAll(".image-selector__bottom-list-item")];
    // Every thumbnail in, none still turning (the spinner is a .weui-desktop-loading), the large preview shown.
    return items.length >= n && !items.some((e) => e.querySelector(".weui-desktop-loading")) && !!document.querySelector("[class*=image-selector] img[src*=mmbiz]");
  }, images.length, { timeout: 180000 }).then(() => true).catch(() => false);
  if (!up) {
    await shot();
    await end({ state: "failed", message: "图片没在 3 分钟内都传上去，公众号页面可能改版了，没发" });
  }
  await page.waitForTimeout(1500);
  await typeInto("[data-pf-title]", title, "title");
  if (desc) {
    const lines = desc.split("\n");
    await toMiddle("[data-pf-body]");
    await page.click("[data-pf-body]", { label: "description" });
    for (let i = 0; i < lines.length; i++) {
      if (i) await page.keyboard.press("Enter");
      if (lines[i]) await page.keyboard.insertText(lines[i]);
    }
  }
  await page.waitForTimeout(800);
  const got = await page.evaluate(() => ({
    title: document.querySelector("[data-pf-title]")?.innerText ?? "",
    body: document.querySelector("[data-pf-body]")?.innerText ?? "",
    n: document.querySelectorAll(".image-selector__bottom-list-item").length,
  })).catch(() => null);
  topicNote = plainTopicNote(body, got?.body, names, added, squash);
  if (!got || squash(got.title) !== squash(title) || topicNote === null || got.n !== images.length) {
    await shot();
    await end({ state: "failed", message: `公众号贴图没填全（标题、描述或图片数和要发的不一样），没发${got ? `，页面上 ${got.n} 张图` : ""}` });
  }
  note += topicNote;
}

// ---- 文章 ----
if (ARTICLE) {
  const blocks = Array.isArray(A.blocks) ? A.blocks : [];
  const hasContent = blocks.some((b) => (b.kind === "photo" && b.photo) || String(b.text || "").trim());
  if (!title || !hasContent) { await end({ state: "failed", message: "这篇文章没有标题或没有内容，没发" }); }
  await typeInto("[data-pf-title]", title, "title");
  await toMiddle("[data-pf-body]");
  await page.click("[data-pf-body]", { label: "body" });
  let first = true, photos = 0;
  for (const b of blocks) {
    const text = String(b.text || "").trim();
    if (b.kind === "photo" && b.photo) {
      const before = await bodyImages();
      await caretToEnd();
      await page.setInputFiles("input[type=file] >> nth=0", [b.photo]);
      const ok = await page.waitForFunction((n) => (document.querySelector("[data-pf-body]")?.querySelectorAll("img").length ?? 0) >= n, before + 1, { timeout: 90000 }).then(() => true).catch(() => false);
      if (!ok) { await shot(); await end({ state: "failed", message: "文章里的照片没传上去，公众号页面可能改版了，没发" }); }
      photos++;
      await page.waitForTimeout(1500);
      first = false;
      if (text) {
        await caretToEnd();
        await page.keyboard.press("Enter");
        await page.keyboard.insertText(text);
      }
    } else if (text) {
      await caretToEnd();
      if (!first) await page.keyboard.press("Enter");
      first = false;
      const lines = text.split("\n");
      const bold = b.kind === "heading";
      if (bold) await page.keyboard.press("Meta+b");
      for (let i = 0; i < lines.length; i++) {
        if (i) await page.keyboard.press("Enter");
        if (lines[i]) await page.keyboard.insertText(lines[i]);
      }
      if (bold) await page.keyboard.press("Meta+b");
    }
    await page.waitForTimeout(300);
  }
  await page.waitForTimeout(800);
  const gotTitle = await page.evaluate(() => document.querySelector("[data-pf-title]")?.innerText ?? "").catch(() => "");
  const wantText = squash(blocks.filter((b) => b.kind !== "photo").map((b) => b.text || "").join(""));
  const gotBody = squash(await bodyText());
  if (squash(gotTitle) !== squash(title) || (wantText && !gotBody.includes(wantText.slice(0, 40)))) {
    await shot();
    await end({ state: "failed", message: "公众号文章的标题或正文没填全，没发" });
  }
  const gotPhotos = await bodyImages();
  if (gotPhotos < photos) {
    await shot();
    await end({ state: "failed", message: `公众号文章里只有 ${gotPhotos} 张照片，要发 ${photos} 张，没发` });
  }
  // Summary: the 后台's own box (空 means: the first lines of the text).
  const summary = clip(String(A.summary || "").trim(), 120);
  if (summary) {
    await page.evaluate(() => document.querySelector("#js_description")?.scrollIntoView({ block: "center" }));
    await page.waitForTimeout(600);
    await page.click("#js_description", { label: "summary" });
    await page.keyboard.press("ControlOrMeta+a");
    await page.keyboard.press("Backspace");
    await page.keyboard.insertText(summary);
    await page.keyboard.press("Space");
    await page.keyboard.press("Backspace");
    await page.waitForTimeout(600);
    const sum = await page.evaluate(() => { const t = document.querySelector("#js_description"); return { v: t?.value ?? "", c: (t?.parentElement?.innerText || "").match(/(\d+)\s*\/\s*120/)?.[1] ?? null }; }).catch(() => null);
    if (!sum || squash(sum.v) !== squash(summary) || (sum.c !== null && Number(sum.c) === 0)) {
      await shot();
      await end({ state: "failed", message: "公众号文章的摘要没被页面认到（计数还是 0），没发" });
    }
  }
  // Cover: the one picked, else the first photo of the body; put in through 从图片库选择 → 上传文件.
  const coverFile = A.cover || blocks.find((b) => b.kind === "photo" && b.photo)?.photo || null;
  if (coverFile) {
    const opened = await page.evaluate(() => {
      const covers = [...document.querySelectorAll(".setting-group__cover_primary")].filter(e => e.offsetWidth);
      const link = covers.length === 1 && covers[0].querySelector("a.js_imagedialog");
      if (!link) return false;
      link.click();
      return true;
    });
    if (!opened) await end({ state: "failed", message: "公众号封面图库入口不存在或不唯一，没发" });
    await page.waitForSelector(".weui-desktop-dialog__bd input[type=file]", { state: "attached", timeout: 20000 }).catch(() => {});
    await page.setInputFiles(".weui-desktop-dialog__bd input[type=file]", [coverFile]);
    // The upload selects the new picture by itself and then 下一步 turns on; it can take a while.
    const nextOn = await page.waitForFunction(() => [...document.querySelectorAll(".weui-desktop-dialog button")].some((b) => (b.innerText || "").trim() === "下一步" && b.getBoundingClientRect().width > 0 && !/disabled/.test(String(b.className)) && !b.disabled), null, { timeout: 60000 }).then(() => true).catch(() => false);
    if (!nextOn) {
      await shot();
      await end({ state: "failed", message: "公众号文章的封面没传上去（图片库里下一步一直是灰的），没发" });
    }
    const clicked = async (re, label, scope) => {
      const ok = await page.evaluate((a) => {
        const bs = [...document.querySelectorAll(a.scope + " button, " + a.scope + " a")].filter((b) => new RegExp(a.re).test((b.innerText || "").trim()) && b.getBoundingClientRect().width > 0 && !/disabled/.test(String(b.className)));
        if (bs.length !== 1) return false;
        bs[0].setAttribute("data-pf-step", "");
        return true;
      }, { re, scope });
      if (!ok) return false;
      await page.click("[data-pf-step]", { label });
      await page.evaluate(() => document.querySelectorAll("[data-pf-step]").forEach((e) => e.removeAttribute("data-pf-step"))).catch(() => {});
      await page.waitForTimeout(2500);
      return true;
    };
    const next = await clicked("^下一步$", "cover next", ".weui-desktop-dialog");
    const sure = next && await clicked("^确认$", "cover confirm", ".weui-desktop-dialog");
    const coverSet = sure && await page.evaluate(() => [...document.querySelectorAll("[class*=cover]")].some((e) => /url\(.*mmbiz/.test(getComputedStyle(e).backgroundImage) || e.querySelector("img[src*=mmbiz]"))).catch(() => false);
    if (!coverSet) {
      await shot();
      await end({ state: "failed", message: "公众号文章的封面没设上，页面可能改版了，没发" });
    }
  } else {
    note += "，没有封面（文章里没有照片），发表前要补一张";
  }
}

if (await blocked()) {
  await shot("-verify");
  out({ state: "needs_user", message: "公众号后台要验证身份：在 Mac 的 ego lite 里处理验证，再在手机上重发（发布机没有再试）" });
  process.exit(0);
}
await page.waitForTimeout(500);
await shot();

// The button: exactly one 发表, shown, not grey.
const press = () => page.evaluate(() => {
  const bs = [...document.querySelectorAll("button.mass_send")].filter((b) => (b.innerText || "").trim() === "发表" && b.getBoundingClientRect().width > 0);
  if (bs.length !== 1) return { n: bs.length };
  const b = bs[0];
  b.setAttribute("data-pf-send", "");
  return { n: 1, disabled: b.disabled || /disabled/.test(String(b.className)) };
}).catch(() => ({ n: 0 }));
const btn = await press();
const sentence = ARTICLE ? `文章（标题、正文${(A.blocks || []).some((b) => b.kind === "photo") ? "、照片" : ""}${A.cover || (A.blocks || []).some((b) => b.kind === "photo") ? "、封面" : ""}）` : `${(D.images || []).length} 张图和标题、描述`;
// The editor's first 发表 opens the settings. Only the final button in that dialog can send the work.
async function scheduledForm(stamp) {
  const when = Math.floor(Date.parse(stamp) / 60000) * 60000;
  const slot = await page.evaluate(at => {
    const target = new Date(at), today = new Date();
    const day = d => Date.UTC(d.getFullYear(), d.getMonth(), d.getDate());
    return { offset: (day(target) - day(today)) / 86400000, clock: [target.getHours(), target.getMinutes()].map(n => String(n).padStart(2, "0")).join(":") };
  }, when);
  if (!Number.isFinite(when) || when < Date.now() + 300000 || slot.offset < 0 || slot.offset > 6)
    throw Error("公众号支持 5 分钟后至 7 天内的定时，请另选时间");
  await page.click("button.mass_send[data-pf-send]", { label: "打开公众号发表设置" });
  await page.waitForFunction(title => {
    const editor = [...document.querySelectorAll(".ProseMirror")].find(e => e.offsetWidth);
    if (editor?.innerText.trim() !== title) return false;
    const ds = [...document.querySelectorAll(".weui-desktop-dialog")].filter(d => d.offsetWidth &&
      d.querySelector(".weui-desktop-dialog__title")?.textContent.trim() === "发表");
    if (ds.length !== 1) return false;
    const rows = [...ds[0].querySelectorAll(".publish_container")].filter(e => e.querySelector(":scope > label")?.innerText === "定时发表");
    if (rows.length !== 1) return false;
    ds[0].setAttribute("data-pf-wx-dialog", "");
    rows[0].setAttribute("data-pf-wx-timer", "");
    return true;
  }, title, { timeout: 18000 }).catch(() => { throw Error("没有打开这份稿的定时发表设置"); });
  const dialog = "[data-pf-wx-dialog]";
  if (!await page.evaluate(() => document.querySelector("[data-pf-wx-timer] input")?.checked))
    await page.click("[data-pf-wx-timer] .weui-desktop-switch__box", { label: "启用定时发表" });
  const markPicker = () => page.evaluate(() => {
    const xs = [...document.querySelectorAll('[data-pf-wx-dialog] input[placeholder="请选择时间"]')].filter(e => e.offsetWidth);
    document.querySelectorAll("[data-pf-wx-clock]").forEach(e => e.removeAttribute("data-pf-wx-clock"));
    if (xs.length !== 1) return false;
    xs[0].setAttribute("data-pf-wx-clock", "");
    return true;
  });
  await page.waitForFunction(() => [...document.querySelectorAll('[data-pf-wx-dialog] input[placeholder="请选择时间"]')].some(e => e.offsetWidth), null, { timeout: 5000 });
  if (slot.offset) {
    const day = await page.evaluate(offset => {
      const dt = [...document.querySelectorAll("[data-pf-wx-dialog] .weui-desktop-form__dropdown-label")].find(e => e.offsetWidth && e.innerText.trim() === "今天");
      if (!dt) return null;
      dt.setAttribute("data-pf-wx-days", "");
      const d = new Date(); d.setDate(d.getDate() + offset);
      return offset === 1 ? "明天" : (d.getMonth() + 1) + "月" + d.getDate() + "日";
    }, slot.offset);
    if (!day) throw Error("公众号日期菜单没有打开");
    await page.click("[data-pf-wx-days]", { label: "展开发表日期" });
    await page.click(dialog + '.weui-desktop-dialog .weui-desktop-dropdown__list-ele__text:text-is("' + day + '")', { label: "选择" + day });
  }
  if (!await markPicker()) throw Error("公众号时间选择框不唯一");
  const [hour, minute] = slot.clock.split(":");
  for (const [part, choice] of [["hour", hour], ["minute", minute]]) {
    const visible = await page.evaluate(part => !!document.querySelector("[data-pf-wx-clock]")?.closest(".weui-desktop-picker__time")
      ?.querySelector(".weui-desktop-picker__time__" + part)?.offsetWidth, part);
    if (!visible) await page.click("[data-pf-wx-clock]", { label: "展开发表时分" });
    const offered = await page.evaluate(({ part, choice }) => {
      const picker = document.querySelector("[data-pf-wx-clock]").closest(".weui-desktop-picker__time");
      const opts = [...picker.querySelectorAll(".weui-desktop-picker__time__" + part + " li")]
        .filter(e => e.offsetWidth && !e.className.includes("disabled") && e.innerText.trim() === choice);
      picker.querySelectorAll("[data-pf-wx-option]").forEach(e => e.removeAttribute("data-pf-wx-option"));
      if (opts.length !== 1) return false;
      opts[0].setAttribute("data-pf-wx-option", "");
      return true;
    }, { part, choice });
    if (!offered) throw Error("公众号没有提供所选的定时时间");
    await page.click("[data-pf-wx-option]", { label: "选择" + choice + (part === "hour" ? "时" : "分") });
  }
  await page.click(dialog + " .weui-desktop-dialog__title", { label: "收起时间选择器" });
  const confirm = async () => {
    if (when < Date.now() + 300000 || !await page.evaluate(({ offset, clock }) => {
      const dlg = document.querySelector("[data-pf-wx-dialog]"), input = dlg?.querySelector("[data-pf-wx-clock]");
      let form = input?.closest(".weui-desktop-picker__time")?.__vue__;
      while (form && form.$options.name !== "masssend-send-new-dialog") form = form.$parent;
      if (!dlg?.offsetWidth || !input?.offsetWidth || input.value !== clock || form?.timer !== true ||
          Number(form.day) !== offset + 1 || (offset ? form.curTime2 : form.curTime) !== clock || form.submitDisabled) return false;
      const bs = [...dlg.querySelectorAll(".weui-desktop-dialog__ft button")].filter(b => b.offsetWidth && !b.disabled &&
        !/disabled/.test(b.className) && b.innerText.trim() === "发表");
      if (bs.length !== 1) return false;
      bs[0].setAttribute("data-pf-wx-final", "");
      return true;
    }, slot)) throw Error("公众号没有确认所选日期和时间，已停在发表前");
  };
  await confirm();
  return confirm;
}

if (D.nativeSchedule) {
  try {
    if (btn.n !== 1 || btn.disabled) throw Error("公众号发表设置按钮不可用");
    const confirm = await scheduledForm(D.nativeSchedule);
    await shot();
    if (D.dry) {
      await page.click('[data-pf-wx-dialog] .weui-desktop-dialog__ft button:text-is("取消")', { label: "取消发表" });
      await end({ state: "done", message: "试运行，已填写并核对公众号定时时间，没点最终发表" });
    }
    await confirm();
    console.log("ONEFLOW_SUBMIT " + JSON.stringify({ at: Date.now(), title, topicNote }));
    await page.click("[data-pf-wx-final]", { label: "提交公众号平台定时" });
    await page.waitForTimeout(2000);
    await shot("-after");
    out({ state: "submitted", message: "定时提交已尝试，到点后核实" });
    process.exit(0);
  } catch (e) {
    await shot("-schedule-error");
    const why = String(e.message).split("; last URL")[0].slice(0, 130);
    await end({ state: "failed", message: "公众号定时未完成：" + why });
  }
}
if (D.dry) {
  const good = btn.n === 1 && !btn.disabled;
  await end({ state: good ? "done" : "failed",
    message: `试运行，没点发表：填好了${sentence}${note}，${btn.n !== 1 ? `发表按钮找到 ${btn.n} 个` : btn.disabled ? "发表按钮是灰的" : "发表按钮找到了，可以点"}` });
}
if (btn.n !== 1 || btn.disabled) {
  await end({ state: "failed", message: btn.disabled ? "发表按钮是灰的，没点" : "发表按钮找不到，没点；去 Mac 上看一眼再重发" });
}

// ---- really publish (never run by a test) ----
console.log("ONEFLOW_SUBMIT " + JSON.stringify({ at: Date.now(), title, topicNote }));
await page.click("[data-pf-send]", { label: "publish" });
await page.waitForTimeout(2500);
let result = null;
for (let i = 0; i < 60 && !result; i++) {
  if (await blocked()) { await shot("-verify"); out({ state: "needs_user", message: "公众号点了发表后要验证身份：在 Mac 的 ego lite 里处理，先去公众号看发出去没有，再决定要不要重发" }); process.exit(0); }
  const s = await page.evaluate(() => {
    const dlg = [...document.querySelectorAll(".weui-desktop-dialog")].filter((d) => d.getBoundingClientRect().width > 0).map((d) => (d.innerText || "").replace(/\s+/g, " ").trim());
    return { url: location.href, dlg, text: document.body.innerText.slice(0, 600) };
  }).catch(() => null);
  if (s && /发表成功|发布成功|已发表|appmsgpublish|publish_records|operate_appmsg.*sub=list/.test(s.url + " " + s.text.slice(0, 300))) { result = { ok: true }; break; }
  const decl = s?.dlg.find((t) => /无需声明并发表/.test(t));
  if (decl) {
    const ok = await page.evaluate(() => {
      const d = [...document.querySelectorAll(".weui-desktop-dialog")].find((x) => x.getBoundingClientRect().width > 0 && /无需声明并发表/.test(x.innerText));
      const b = [...(d?.querySelectorAll("button, a") || [])].find((x) => /^无需声明并发表$/.test((x.innerText || "").trim()));
      if (!b) return false;
      b.setAttribute("data-pf-nodecl", "");
      return true;
    });
    if (ok) { await page.click("[data-pf-nodecl]", { label: "publish without declaring" }); await page.waitForTimeout(2500); continue; }
  }
  if (s?.dlg.some((t) => /扫码|二维码|管理员|微信确认/.test(t))) {
    await shot("-after");
    out({ state: "needs_user", message: "公众号发表要在微信里确认（扫码）：请在手机微信里确认，确认后会自动发出；没发成就在手机上重发" });
    process.exit(0);
  }
  await page.waitForTimeout(1000);
}
await shot("-after");
if (result?.ok) await end({ state: "submitted", message: `已发到公众号（${sentence}）${note}` });
await end({ state: "failed", message: "点了发表，但没看到发出去（页面停在没见过的步骤），去公众号确认一下再决定要不要重发；截图在发布机上" });
