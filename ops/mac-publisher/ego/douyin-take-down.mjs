// ego-browser script, run by take-down.mjs: deletes ONE 抖音 post published by PubFlow (a test post), found in
// 内容管理 → 作品 by its title. It only acts when exactly one post shows the title, was published after D.since
// and, with D.privateOnly, is marked 仅自己可见 / 私密. Then it checks the post is gone after a reload.
// D: {title, since (ms since epoch), privateOnly, shot}
const D = __DATA__;
const out = (v) => console.log(JSON.stringify(v));
const SPACE = D.accountSpace ?? D.space ?? "pubflow 发布";
const entry = (await listTaskSpaces()).find(s => s.name === SPACE);
if (D.profileId && entry?.profileId !== D.profileId) {
  out({ state: "failed", message: "账号空间和浏览器资料对不上，未删除" });
  process.exit(0);
}
const handed = entry?.ownership === "agentDelegatedToUser" ? entry : null;
let task;
try {
  task = handed ? await takeOverTaskSpace(handed.id) : await taskSpace(SPACE) /* the account space exists and was matched to D.profileId above; ego refuses profileId for it */;
} catch (e) {
  out({ state: "failed", message: `ego lite 打不开「${SPACE}」：${String(e?.message || e).slice(0, 100)}` });
  process.exit(0);
}
let page = task.page("p1");
try { await page.url(); } catch { page = await task.newPage(); }

const MANAGE = "https://creator.douyin.com/creator-micro/content/manage";
const works = () => page.evaluate(() => {
  const res = [];
  const acts = [...document.querySelectorAll("*")].filter((e) => e.children.length === 0 && (e.innerText || "").trim() === "删除作品");
  for (const [k, a] of acts.entries()) {
    let card = a;
    while (card && !/\d{4}年\d{2}月\d{2}日\s*\d{2}:\d{2}/.test(card.innerText || "")) card = card.parentElement;
    if (!card) continue;
    const text = (card.innerText || "").replace(/\s+/g, " ");
    const m = text.match(/(\d{4})年(\d{2})月(\d{2})日\s*(\d{2}):(\d{2})/);
    const box = card.parentElement || card;  // the row also holds the cover
    const lock = [...box.querySelectorAll("[class*='work-cover-private'], [class*='work-cover-lock']")]
      .some((e) => { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0; });
    res.push({ k, text: text.slice(0, 300), priv: lock || /仅自己可见|私密/.test(text),
               t: m ? new Date(+m[1], +m[2] - 1, +m[3], +m[4], +m[5]).getTime() : NaN });
  }
  return res;
});
const matching = (list) => list.filter((w) => w.text.includes(D.title)
  && (!D.privateOnly || w.priv)
  && w.t >= D.since - 120000);

await page.goto(MANAGE, { timeout: 60000 });
await page.waitForFunction(() => /删除作品/.test(document.body.innerText), undefined, { timeout: 30000 }).catch(() => {});
await page.waitForTimeout(1500);
const list = await works();
const hits = matching(list);
if (hits.length !== 1) {
  const same = list.filter((w) => w.text.includes(D.title))
    .map((w) => `${(w.text.match(/\d{4}年\d{2}月\d{2}日\s*\d{2}:\d{2}/) || [""])[0]} ${w.priv ? "仅自己可见" : "公开"}`);
  out({ state: hits.length ? "failed" : "not_found",
        message: hits.length ? `有 ${hits.length} 条都对得上，没敢删` : `作品管理里没找到这条（同标题：${same.join("；") || "无"}）` });
  process.exit(0);
}
const box = await page.evaluate((k) => {
  const a = [...document.querySelectorAll("*")].filter((e) => e.children.length === 0 && (e.innerText || "").trim() === "删除作品")[k];
  a.scrollIntoView({ block: "center" });
  const r = a.getBoundingClientRect();
  return { x: r.x + r.width / 2, y: r.y + r.height / 2 };
}, hits[0].k);
await page.mouse.click(box.x, box.y, { label: "delete post" });
await page.waitForTimeout(1200);
const confirm = await page.evaluate(() => {
  const dlg = [...document.querySelectorAll("[class*='modal'], [class*='dialog'], [role=dialog], [class*='popconfirm'], [class*='popover']")]
    .filter((e) => { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0 && /删除|移除/.test(e.innerText || ""); });
  for (const d of dlg) {
    for (const b of d.querySelectorAll("button, [role=button]")) {
      const t = (b.innerText || "").trim();
      const r = b.getBoundingClientRect();
      if ((t === "确定" || t === "删除" || t === "确认删除" || t === "确认") && r.width > 0) return { x: r.x + r.width / 2, y: r.y + r.height / 2, t };
    }
  }
  return null;
});
if (!confirm) {
  await page.screenshot({ path: D.shot }).catch(() => {});
  await page.keyboard.press("Escape");
  out({ state: "failed", message: "点了删除作品，但没出现确认框，没删" });
  process.exit(0);
}
await page.mouse.click(confirm.x, confirm.y, { label: "confirm delete" });
await page.waitForTimeout(3000);
await page.goto(MANAGE, { timeout: 60000 });
await page.waitForFunction(() => /删除作品/.test(document.body.innerText), undefined, { timeout: 30000 }).catch(() => {});
await page.waitForTimeout(1500);
const left = matching(await works());
await page.screenshot({ path: D.shot }).catch(() => {});
out(left.length
  ? { state: "failed", message: "点了确认删除，但作品管理里还在，去抖音看一眼" }
  : { state: "done", message: `已删除「${D.title}」` });
