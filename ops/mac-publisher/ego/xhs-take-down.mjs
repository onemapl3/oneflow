// ego-browser script, run by take-down.mjs: deletes ONE 小红书 note posted by PubFlow (a test post), found in
// 笔记管理 by its exact title. It only acts when exactly one note matches the title, was posted after D.since and,
// with D.privateOnly, is marked 仅自己可见. Then it checks the note is gone after a reload.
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

const MANAGER = "https://creator.xiaohongshu.com/new/note-manager";
const cards = () => page.evaluate(() => [...document.querySelectorAll(".note-card")].map((c, i) => ({
  i,
  title: (c.querySelector(".note-card__title")?.innerText || "").trim(),
  time: (c.querySelector(".note-card__time")?.innerText || "").trim(),
  // 仅自己可见 is a badge on the cover, 未通过 / 审核中 a tag next to the title: read the whole card.
  tag: ["仅自己可见", "仅互关好友可见", "审核中", "未通过"].filter((t) => (c.innerText || "").includes(t)).join(" "),
})));
const when = (s) => {
  const m = s.match(/(\d{4})-(\d{2})-(\d{2})\s+(\d{2}):(\d{2})/);
  return m ? new Date(+m[1], +m[2] - 1, +m[3], +m[4], +m[5]).getTime() : NaN;
};
const matching = (list) => list.filter((c) => c.title === D.title
  && (!D.privateOnly || c.tag.includes("仅自己可见"))
  && when(c.time) >= D.since - 120000);

await page.goto(MANAGER, { timeout: 60000 });
await page.waitForFunction(() => document.querySelectorAll(".note-card").length > 0, undefined, { timeout: 30000 }).catch(() => {});
await page.waitForTimeout(1500);
if ((await page.url()).includes("login")) {
  out({ state: "needs_user", message: "小红书要重新登录：在 Mac 的 ego lite 里扫码" });
  process.exit(0);
}
const list = await cards();
const hits = matching(list);
if (hits.length !== 1) {
  const same = list.filter((c) => c.title === D.title).map((c) => `${c.time} ${c.tag || "公开"}`);
  out({ state: hits.length ? "failed" : "not_found",
        message: hits.length ? `有 ${hits.length} 条都对得上，没敢删` : `笔记管理里没找到这条（同标题：${same.join("；") || "无"}）` });
  process.exit(0);
}
const target = hits[0];

// The actions are icons; the one whose tooltip says 删除 is the delete button.
const icons = await page.evaluate((i) => {
  const c = document.querySelectorAll(".note-card")[i];
  c.scrollIntoView({ block: "center" });
  return [...c.querySelectorAll(".note-card__action-btn")].map((b) => {
    const r = b.getBoundingClientRect();
    return { x: r.x + r.width / 2, y: r.y + r.height / 2, w: r.width };
  }).filter((b) => b.w > 0);
}, target.i);
let del = null;
for (const b of icons) {
  await page.mouse.move(b.x, b.y, { label: "find delete" });
  await page.waitForTimeout(600);
  const tip = await page.evaluate(() => [...document.querySelectorAll("[class*='tooltip'], [role=tooltip]")]
    .filter((e) => { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0; })
    .map((e) => (e.innerText || "").trim()).join("|"));
  if (/(^|\|)删除($|\|)/.test(tip)) { del = b; break; }
}
if (!del) {
  await page.screenshot({ path: D.shot }).catch(() => {});
  out({ state: "failed", message: "找到了这条笔记，但没找到删除按钮" });
  process.exit(0);
}
await page.mouse.click(del.x, del.y, { label: "delete note" });
await page.waitForTimeout(1200);
// Confirm in the dialog that opens.
const confirm = await page.evaluate(() => {
  const dlg = [...document.querySelectorAll("[class*='modal'], [class*='dialog'], [role=dialog]")]
    .filter((e) => { const r = e.getBoundingClientRect(); return r.width > 0 && r.height > 0 && /删除/.test(e.innerText || ""); });
  for (const d of dlg) {
    for (const b of d.querySelectorAll("button, [role=button], [class*='btn']")) {
      const t = (b.innerText || "").trim();
      const r = b.getBoundingClientRect();
      if ((t === "删除" || t === "确定" || t === "确认") && r.width > 0) return { x: r.x + r.width / 2, y: r.y + r.height / 2, t, text: (d.innerText || "").slice(0, 80) };
    }
  }
  return null;
});
if (!confirm) {
  await page.screenshot({ path: D.shot }).catch(() => {});
  await page.keyboard.press("Escape");
  out({ state: "failed", message: "点了删除，但没出现确认框，没删" });
  process.exit(0);
}
await page.mouse.click(confirm.x, confirm.y, { label: "confirm delete" });
await page.waitForTimeout(2500);
await page.goto(MANAGER, { timeout: 60000 });
await page.waitForFunction(() => document.querySelectorAll(".note-card").length > 0, undefined, { timeout: 30000 }).catch(() => {});
await page.waitForTimeout(1500);
const left = matching(await cards());
await page.screenshot({ path: D.shot }).catch(() => {});
out(left.length
  ? { state: "failed", message: "点了确认删除，但笔记管理里还在，去小红书看一眼" }
  : { state: "done", message: `已删除「${D.title}」（${target.time}，${target.tag || "公开"}）` });
