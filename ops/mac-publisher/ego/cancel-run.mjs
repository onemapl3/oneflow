const D = __DATA__;
const SPACE = D.accountSpace ?? D.space ?? "pubflow 发布";
try {
  const task = await taskSpace(SPACE);
  for (const p of await task.pages().catch(() => [])) await p.close().catch(() => {});
  console.log(JSON.stringify({ state: "failed", message: "已撤回", cleaned: true }));
} catch (e) {
  console.log(JSON.stringify({ state: "failed", message: "没能关掉发布机的浏览器页：" + String(e?.message || e).slice(0, 80) }));
}
