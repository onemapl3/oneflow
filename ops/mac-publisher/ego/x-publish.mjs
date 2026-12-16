const D = __DATA__;
__NATIVE_SCHEDULE__
const out = (v) => console.log(JSON.stringify(v));
const SPACE = D.accountSpace ?? D.space ?? "pubflow 发布";
const COMPOSE_URL = "https://x.com/compose/post";
const HOME_URL = "https://x.com/home";
const MAX_IMAGES = 20;
// A post holds 280 weighted characters: a Chinese character counts 2, a link 23 (a member's limit is far higher, but
// whether the account is one is not told here).
const LIMIT = 280;
const weight = (s) => [...s].reduce((n, c) => n + (c.codePointAt(0) > 0x10ff ? 2 : 1), 0);
const clip = (s, max) => {
  let n = 0, r = "";
  for (const c of s) {
    const w = c.codePointAt(0) > 0x10ff ? 2 : 1;
    if (n + w > max) break;
    n += w; r += c;
  }
  return r;
};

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

// Leaves the compose page without saving anything: X keeps a post as a draft only when 保存 is chosen, which is never
// done here.
async function end(result) {
  try { await page.goto(HOME_URL, { timeout: 30000, waitUntil: "domcontentloaded" }); } catch { /* left as it is */ }
  out(result);
  process.exit(0);
}

// A check that only a person can pass (登录, 验证, 账号受限): the run stops and says so, never tries again.
const BLOCK = /确认你是真人|验证你是真人|Confirm you.re human|Verify you.re human|异常活动|unusual activity|账号.{0,6}(受限|被锁|暂时)|Your account (has been )?(locked|temporarily)|身份验证|请输入.{0,6}验证码|Authenticate/i;
const blocked = () => page.evaluate((src) => {
  const re = new RegExp(src, "i");
  const box = "[data-testid=tweetTextarea_0]";
  const dialogs = [...document.querySelectorAll("[role=dialog], [role=alertdialog]")].filter((d) => !d.querySelector(box));
  const text = dialogs.map((d) => d.innerText).join("\n") || (document.querySelector(box) || document.querySelector("article") ? "" : document.body.innerText.slice(0, 4000));
  return re.test(text);
}, BLOCK.source).catch(() => false);
const loggedOut = async () => {
  const u = await page.url();
  if (/\/i\/flow\/login|\/login|\/logout/.test(u)) return true;
  return await page.evaluate(() => !document.querySelector("[data-testid=SideNav_AccountSwitcher_Button], [data-testid=tweetTextarea_0], [data-testid=AppTabBar_Home_Link]")
    && /登录|Sign in|Log in/.test(document.body.innerText.slice(0, 600))).catch(() => false);
};

await page.goto(D.mode === "article" ? HOME_URL : COMPOSE_URL, { timeout: 60000, waitUntil: "domcontentloaded" });
await page.waitForTimeout(4000);
if (await loggedOut()) {
  out({ state: "needs_user", message: "X 要先登录：在 Mac 的 ego lite 里打开 x.com 登录" });
  process.exit(0);
}
if (await blocked()) {
  await page.screenshot({ path: D.shot.replace(/\.png$/, "-verify.png") }).catch(() => {});
  out({ state: "needs_user", message: "X 要验证身份：在 Mac 的 ego lite 里打开 x.com 处理验证，再在手机上重发（发布机没有再试）" });
  process.exit(0);
}

if (D.mode === "article") {
  // 长文 (X Articles) is a Premium feature; the entry is in the left menu only for members.
  const entry = await page.evaluate(() => [...document.querySelectorAll("nav a, [role=menuitem]")]
    .map((a) => ({ h: a.getAttribute("href") || "", t: (a.innerText || "").trim() }))
    .find((a) => /^(文章|Articles)$/i.test(a.t) || /\/(compose\/articles|i\/articles)/.test(a.h)) ?? null).catch(() => null);
  await page.screenshot({ path: D.shot }).catch(() => {});
  if (!entry) await end({ state: "needs_user", message: "X 长文需要 X 会员：这个账号没有长文入口，没发" });
  await end({ state: "failed", message: "这个账号有 X 长文入口，但长文的自动填写还没接上，没发" });
}

// ---- 图文 ----
// More than X takes is never cut quietly: the run stops and says so (the App says it before sending, too).
if ((D.images || []).length > MAX_IMAGES) {
  out({ state: "failed", message: `X 一条最多 ${MAX_IMAGES} 张，这条有 ${D.images.length} 张，没发` });
  process.exit(0);
}
const images = D.images || [];
// How many are really in the box: one 移除媒体 button each (the previews sit in a side-scrolling strip, so what shows is
// not the count); the pictures themselves when the page speaks another language.
const COUNT = () => {
  const att = document.querySelector("[data-testid=attachments]");
  if (!att) return 0;
  const rm = att.querySelectorAll("[aria-label='移除媒体'], [aria-label='Remove media']").length;
  return rm || att.querySelectorAll("img").length;
};
const full = [D.title, D.body].map((s) => String(s || "").trim()).filter(Boolean).join("\n\n");
const tags = (D.tags || []).map((t) => String(t).replace(/^#+/, "").replace(/\s+/g, "")).filter(Boolean).slice(0, 5);
let text = full;
if (tags.length) text += `${text ? "\n\n" : ""}${tags.map((t) => "#" + t).join(" ")}`;
let note = "";
if (weight(text) > LIMIT) {
  text = clip(text, LIMIT - 1) + "…";
  note = "，文字超过 X 的 280 字上限，已截短";
}
if (!images.length && !text) {
  out({ state: "failed", message: "这条稿没有图也没有文字，没发" });
  process.exit(0);
}

const ready = await page.waitForSelector("[data-testid=tweetTextarea_0]", { timeout: 30000 }).then(() => true).catch(() => false);
if (!ready) {
  await page.screenshot({ path: D.shot }).catch(() => {});
  await end({ state: "failed", message: "X 的发帖框没打开，页面可能改版了" });
}
if (images.length) {
  // The page may hold two (the compose box and the one behind it): the one in the dialog when there is a dialog.
  const inDialog = await page.evaluate(() => !!document.querySelector("[role=dialog] input[data-testid=fileInput]")).catch(() => false);
  await page.setInputFiles(inDialog ? "[role=dialog] input[data-testid=fileInput] >> nth=0" : "input[data-testid=fileInput] >> nth=0", images);
  // Every image up and the post button not grey: the previews are all in, none still loading.
  const up = await page.waitForFunction((n) => {
    const att = document.querySelector("[data-testid=attachments]");
    if (!att) return false;
    const rm = att.querySelectorAll("[aria-label='移除媒体'], [aria-label='Remove media']").length;
    const imgs = rm || att.querySelectorAll("img").length;
    return imgs >= n && !att.querySelector("[role=progressbar]");
  }, images.length, { timeout: 180000 }).then(() => true).catch(() => false);
  if (!up) {
    await page.screenshot({ path: D.shot }).catch(() => {});
    // X refuses the whole pick with 「请选择最多 N 张」 when there are more than it takes.
    const cap = await page.evaluate(() => (document.body.innerText.match(/最多\s*(\d+)\s*张|at most (\d+)/i) || [])[1] || null).catch(() => null);
    await end({ state: "failed", message: cap ? `X 一条最多 ${cap} 张，这条有 ${images.length} 张，没发` : "图片没在 3 分钟内都传上去，X 页面可能改版了，没发" });
  }
}
if (text) {
  await page.click("[data-testid=tweetTextarea_0]", { label: "post text" });
  await page.keyboard.insertText(text);
  await page.waitForTimeout(800);
}
const typed = await page.evaluate(() => document.querySelector("[data-testid=tweetTextarea_0]")?.innerText ?? null).catch(() => null);
const squash = (s) => String(s || "").replace(/[\s​-‍﻿]/g, "");
if (text && (typed === null || squash(typed) !== squash(text))) {
  await page.screenshot({ path: D.shot }).catch(() => {});
  await end({ state: "failed", message: "X 的文字没填全（和要发的不一样），没发" });
}
const attached = await page.evaluate(COUNT).catch(() => 0);
if (attached !== images.length) {
  await page.screenshot({ path: D.shot }).catch(() => {});
  await end({ state: "failed", message: `X 上挂着 ${attached} 张图，要发 ${images.length} 张，没发` });
}
await page.waitForTimeout(500);
await page.screenshot({ path: D.shot }).catch(() => {});

// The button: one 发帖, shown, not grey. (Whether something lies over it is left to the click itself: ego checks the
// element is the one hit, and a page-wide layer on X made a hit test of our own say 「covered」 over a free button.)
let confirmTime;
try { confirmTime = await nativeSchedule(page, "x", D.nativeSchedule); }
catch (e) { await end({ state: "failed", message: e.message }); }
if (D.nativeSchedule) await page.screenshot({ path: D.shot });
const BUTTON = "[data-testid=tweetButton]";
const press = () => page.evaluate((sel) => {
  const bs = [...document.querySelectorAll(sel)].filter((b) => { const r = b.getBoundingClientRect(); return r.width > 0 && r.height > 0; });
  if (bs.length !== 1) return { n: bs.length };
  const b = bs[0];
  return { n: 1, disabled: b.disabled || b.getAttribute("aria-disabled") === "true" };
}, BUTTON).catch(() => ({ n: 0 }));
let btn = await press();
const sentence = `${images.length ? `${images.length} 张图（编辑框里读到挂着 ${attached} 张）` : ""}${images.length && text ? "和" : ""}${text ? "文字" : ""}`;
if (D.dry) {
  const good = btn.n === 1 && !btn.disabled;
  await end({ state: good ? "done" : "failed",
    message: `试运行，没点发帖：填好了${sentence}${note}，${btn.n !== 1 ? `发帖按钮找到 ${btn.n} 个` : btn.disabled ? "发帖按钮是灰的" : "发帖按钮找到了，可以点"}` });
}
if (btn.n !== 1 || btn.disabled) {
  await end({ state: "failed", message: btn.disabled ? "发帖按钮是灰的，没点" : "发帖按钮找不到，没点；去 Mac 上看一眼再重发" });
}
await confirmTime();
console.log("ONEFLOW_SUBMIT " + JSON.stringify({ at: Date.now(), body: text }));
await page.click(BUTTON, { label: "publish post" });
let ok = false, why = "";
for (let i = 0; i < 90 && !ok; i++) {
  await page.waitForTimeout(1000);
  if (await blocked()) {
    await page.screenshot({ path: D.shot.replace(/\.png$/, "-verify.png") }).catch(() => {});
    out({ state: "needs_user", message: "X 点了发帖后要验证身份：在 Mac 的 ego lite 里处理验证，先去 X 看发出去没有，再决定要不要重发" });
    process.exit(0);
  }
  const s = await page.evaluate(() => ({
    toast: (document.querySelector("[data-testid=toast]")?.innerText || "").trim().slice(0, 80),
    empty: !document.querySelector("[data-testid=tweetTextarea_0]") || !(document.querySelector("[data-testid=tweetTextarea_0]").innerText || "").trim(),
    media: document.querySelector("[data-testid=attachments]") === null,
  })).catch(() => null);
  if (s?.toast) why = s.toast;
  ok = !!s && (/已发送|已发布|sent|posted/i.test(s.toast) || (s.empty && s.media && i > 2));
}
await page.screenshot({ path: D.shot.replace(/\.png$/, "-after.png") }).catch(() => {});
if (ok) await end({ state: "submitted", message: `已发到 X（${sentence}）${note}` });
await end({ state: "failed", message: `点了发帖，但没看到发出去${why ? `（页面提示：${why}）` : ""}，去 X 确认一下再决定要不要重发` });
