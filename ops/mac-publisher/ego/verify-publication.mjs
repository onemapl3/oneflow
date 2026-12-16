// Read only the signed-in author's published works. Also runnable on historical posts without opening a composer.
// Input: platform, mode, space, optional profileId, submitted {at (Unix ms), title?, body?}, shot.
const D = __DATA__;
const missing = reason => ({ state: "needs_user", message: "没核实到：" + reason + "。请先到平台确认，再决定是否重发" });
const norm = s => String(s ?? "").replace(/\s+/gu, " ").trim();
const seconds = n => Number(n) * 1000;
const ownLists = {
  xhs: ["https://creator.xiaohongshu.com/new/note-manager", "/api/galaxy/v2/creator/note/user/posted"],
  dy: ["https://creator.douyin.com/creator-micro/content/manage", "/janus/douyin/creator/pc/work_list"],
  sph: ["https://channels.weixin.qq.com/platform/post/list", "/post/post_list"],
  bili: ["https://member.bilibili.com/platform/upload-manager/article", "/x/web/archives"],
};
const go = (page, url) => page.goto(url, { waitUntil: "domcontentloaded", timeout: 24000 });

async function listResponse(page, url, host, suffix) {
  await page.cdp("Network.enable");
  await page.events();
  await go(page, url);
  // Response headers can arrive before the body. Collect only this list's completed request, in either event order.
  const pending = new Set(), complete = new Set();
  const until = Date.now() + 14000;
  while (Date.now() < until) {
    for (const { method, params } of await page.events()) {
      if (method === "Network.loadingFinished") complete.add(params.requestId);
      if (method !== "Network.responseReceived") continue;
      const u = new URL(params.response.url);
      if (u.hostname === host && u.pathname.endsWith(suffix) && params.response.status >= 200 && params.response.status < 300)
        pending.add(params.requestId);
    }
    for (const id of pending) {
      if (!complete.has(id)) continue;
      pending.delete(id);
      const body = await page.cdp("Network.getResponseBody", { requestId: id }).catch(() => null);
      if (body) return JSON.parse(body.base64Encoded ? Buffer.from(body.body, "base64").toString() : body.body);
    }
    await page.waitForTimeout(250);
  }
  throw Error("管理后台的作品列表没有载入");
}

async function backendRows(page, platform, url, host, path, owner) {
  const v = await listResponse(page, url, host, path);
  switch (platform) {
    case "xhs":
      // The creator console's 已发布 and 审核中 tabs are 1 and 2. Neither drafts nor rejected notes qualify.
      return v.data.notes.filter(o => [1, 2].includes(o.tab_status) && /^[a-f\d]{24}$/.test(o.id)).map(o => {
        const link = new URL("https://www.xiaohongshu.com/explore/" + o.id);
        if (o.xsec_token) {
          link.searchParams.set("xsec_token", o.xsec_token);
          link.searchParams.set("xsec_source", o.xsec_source || "pc_creatormng");
        }
        return { title: o.display_title, at: Date.parse(o.time.replace(" ", "T") + ":00+08:00"),
          reviewing: o.tab_status === 2, url: link.href, id: o.id };
      });
    case "dy":
      return v.aweme_list.filter(o => o.status && !o.status.in_reviewing && !o.status.is_delete && !o.status.is_prohibited).flatMap(o => {
        // The creator list supplies the share route (note or video) even for private posts.
        const share = String(o.share_url).match(/^https:\/\/www\.iesdouyin\.com\/share\/(note|video)\/(\d+)\/?(?:\?|$)/);
        if (!share || share[2] !== o.aweme_id) return [];
        return [{ title: o.item_title, body: o.caption || o.desc, at: seconds(o.create_time),
          url: "https://www.douyin.com/" + share[1] + "/" + share[2] }];
      });
    case "sph":
      return v.data.list.filter(o => o.status === 1 && o.objectId).map(o => ({
        id: o.objectId, at: seconds(o.createTime), title: o.desc.shortTitle?.[0]?.shortTitle, body: o.desc.description,
      }));
    case "bili":
      return v.data.arc_audits.map(o => o.Archive).filter(o => (o.state === 0 || o.is_only_self === 1 && o.had_passed === 1)
        && /^BV[0-9a-zA-Z]{10}$/.test(o.bvid)).map(o => ({
        title: o.title, at: seconds(o.ptime), url: "https://www.bilibili.com/video/" + o.bvid,
      }));
    case "dynamic":
      return v.data.items.filter(o => ["DYNAMIC_TYPE_DRAW", "DYNAMIC_TYPE_WORD"].includes(o.type)
        && String(o.modules.module_author.mid) === owner && /^\d+$/.test(o.id_str)).map(o => ({
        body: o.modules.module_dynamic.desc?.text, at: seconds(o.modules.module_author.pub_ts),
        url: "https://t.bilibili.com/" + o.id_str,
      }));
  }
}

async function worksList(page) {
  if (D.platform === "x") {
    await go(page, "https://x.com/home");
    const sel = '[data-testid="AppTabBar_Profile_Link"]';
    await page.waitForSelector(sel, { timeout: 12000 });
    const path = await page.evaluate(s => document.querySelector(s).getAttribute("href"), sel);
    if (!/^\/[\w]{1,15}$/.test(path)) throw Error("读不到当前 X 账号");
    const url = "https://x.com" + path;
    return async () => {
      await go(page, url);
      await page.waitForSelector("article time", { timeout: 12000 });
      return page.evaluate(owner => [...document.querySelectorAll('article[data-testid="tweet"]')].flatMap(el => {
        const time = el.querySelector('[data-testid="User-Name"] time');
        const href = time?.closest("a")?.getAttribute("href");
        if (!href?.toLowerCase().startsWith(owner.toLowerCase() + "/status/") || !/\/status\/\d+$/.test(href)) return [];
        // Quoted posts can carry another author's matching text. Ignore their nested link cards.
        const text = [...el.querySelectorAll('[data-testid="tweetText"]')].find(n => !n.closest('[role="link"]'));
        const id = href.split("/").pop();
        const millis = Number((BigInt(id) >> 22n) + 1288834974657n);
        return [{ body: text?.innerText, at: Math.floor(millis / 1000) === Math.floor(Date.parse(time.dateTime) / 1000)
          ? millis : Date.parse(time.dateTime), url: "https://x.com" + href }];
      }), path);
    };
  }
  if (D.platform === "wx") {
    await go(page, "https://mp.weixin.qq.com/");
    const history = () => [...document.links].find(a => a.innerText.trim() === "发表记录" && a.pathname === "/cgi-bin/appmsgpublish")?.href;
    await page.waitForFunction(history, undefined, { timeout: 12000 });
    const url = await page.evaluate(history);
    return async () => {
      await go(page, url);
      await page.waitForFunction(() => Array.isArray(window.wx?.cgiData?.publish_list), undefined, { timeout: 12000 });
      return page.evaluate(() => window.wx.cgiData.publish_list.flatMap(record => {
        if (record.view?.status !== "已发表") return [];
        const at = Number(record.sent_info?.time || record.publish_info?.create_time) * 1000;
        return (record.appmsg_info || []).filter(a => !Number(a.is_deleted) && /^https?:\/\/mp\.weixin\.qq\.com\/s[/?]/.test(a.content_url)).map(a => ({
          title: a.title, at, url: a.content_url.replace(/^http:/, "https:"),
        }));
      }));
    };
  }
  if (D.platform === "bili" && D.mode !== "video") {
    await go(page, "https://api.bilibili.com/x/web-interface/nav");
    const owner = await page.evaluate(() => String(JSON.parse(document.body.innerText).data.mid));
    if (!/^[1-9]\d*$/.test(owner)) throw Error("读不到 B 站登录账号");
    return () => backendRows(page, "dynamic", "https://space.bilibili.com/" + owner + "/dynamic",
      "api.bilibili.com", "/feed/space", owner);
  }
  const [url, path] = ownLists[D.platform];
  return () => backendRows(page, D.platform, url, new URL(url).hostname, path);
}

async function channelsLink(page, id) {
  // The share popover loads the platform's short URL for this row. Opening it doesn't copy anything to the clipboard.
  const mark = await page.evaluate(id => {
    const root = document.querySelector("wujie-app")?.shadowRoot;
    const rows = [...root.querySelectorAll(".post-feed-item")].filter(el => el.__vue__?.post?.objectId === id);
    if (rows.length !== 1) return false;
    rows[0].setAttribute("data-oneflow-match", "");
    return true;
  }, id);
  if (!mark) return null;
  await page.hover("[data-oneflow-match]");
  await page.click("[data-oneflow-match] .more-actions", { label: "展开作品分享菜单" });
  const readLink = () => document.querySelector("wujie-app")?.shadowRoot
    ?.querySelector("[data-oneflow-match]")?.__vue__?.shortLink;
  await page.waitForFunction(readLink, undefined, { timeout: 6500 });
  const url = await page.evaluate(readLink);
  return /^https?:\/\/weixin\.qq\.com\/sph\/[a-zA-Z0-9_-]+\/?$/.test(url) ? url.replace(/^http:/, "https:") : null;
}

async function noteTime(task, row) {
  // Note management lists minutes. Resolve a same-minute candidate against the detail page's original publish timestamp.
  const detail = await task.newPage();
  try {
    await go(detail, row.url);
    const publishedAt = id => {
      const map = window.__INITIAL_STATE__?.note?.noteDetailMap;
      const note = (map?.value ?? map?._value ?? map)?.[id]?.note;
      return note?.noteId === id ? Number(note.time) : null;
    };
    await detail.waitForFunction(publishedAt, row.id, { timeout: 3500 }).catch(() => {});
    return await detail.evaluate(publishedAt, row.id);
  } finally { await detail.close().catch(() => {}); }
}

async function verify() {
  const { at, title, body } = D.submitted;
  if (!Number.isFinite(at) || at <= 0 || !(norm(title) || norm(body))) return missing("缺少提交时间或可比对的文字");
  const space = (await listTaskSpaces()).find(s => s.name === D.space);
  if (!space || space.ownership !== "agent" || D.profileId && D.profileId !== space.profileId) return missing("无法读取提交作品的账号空间");
  const task = await taskSpace(D.space);
  const page = await task.newPage();
  try {
    const read = await worksList(page);
    let receiptID;
    if (D.platform === "xhs" && D.shot?.endsWith("xhs-verified.png")) {
      try {
        const fs = await import("node:fs/promises");
        const receipt = JSON.parse(await fs.readFile(D.shot.replace(/xhs-verified\.png$/, "xhs-submit.json"), "utf8"));
        if (receipt.at === at && receipt.title === title && /^[a-f\d]{24}$/.test(receipt.noteId)) receiptID = receipt.noteId;
      } catch { /* Historical submissions may have no local creation receipt. */ }
    }
    let reason = "后台没有找到提交后发表的同一作品";
    const delays = D.platform === "xhs" ? [0, 3000, 7000, 12000, 18000, 25000, 30000] : [0, 2500, 5000];
    for (const delay of delays) {
      if (delay) await page.waitForTimeout(delay);
      const hits = new Map();
      let rows;
      try { rows = await read(); }
      catch (error) {
        if (D.platform !== "xhs") throw error;
        reason = "管理后台的作品列表没有载入";
        continue;
      }
      reason = "后台没有找到提交后发表的同一作品";
      for (const row of rows) {
        // A titled work must match its whole submitted title. For untitled feeds, match the submitted text at the start,
        // allowing only a whitespace-separated suffix (e.g. topics added by the platform).
        const wanted = norm(body), actual = norm(row.body);
        const sameText = norm(title) ? norm(row.title) === norm(title)
          : wanted && (actual === wanted || actual.startsWith(wanted + " "));
        if (!sameText) continue;
        if (receiptID && row.id !== receiptID) continue;
        let when = row.at;
        if (D.platform === "xhs" && when <= at && when + 60000 > at) {
          if (receiptID === row.id) {
            hits.set(row.id, row);
            continue;
          }
          when = await noteTime(task, row).catch(() => null);
          if (row.reviewing) reason = "后台有同名笔记正在审核，暂时无法核准提交时间";
        }
        if (when > at && when <= Date.now()) hits.set(row.id || row.url, row);
      }
      if (hits.size > 1) return missing("有多条作品的文字和时间都符合");
      if (!hits.size) continue;
      const row = hits.values().next().value;
      const url = D.platform === "sph" ? await channelsLink(page, row.id) : row.url;
      if (url) return { state: "done", message: row.reviewing ? "已在作品后台核实，小红书审核中" : "已在作品后台核实", url };
      reason = "找到了作品，但没有读到作品链接";
    }
    return missing(reason);
  } finally {
    if (D.shot) await page.screenshot({ path: D.shot }).catch(() => {});
    await page.close().catch(() => {});
  }
}
try { console.log(JSON.stringify(await verify())); }
catch { console.log(JSON.stringify(missing("无法读取作品列表或链接"))); }
