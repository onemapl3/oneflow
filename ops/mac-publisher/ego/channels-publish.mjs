const D = __DATA__;
__NATIVE_SCHEDULE__
// When this run began: the worker gives it 15 minutes.
const STARTED = Date.now();
__FIND_TEXT__
const out = (v) => console.log(JSON.stringify(v));
if (D.mode !== "video") {
  out({ state: "failed", message: "视频号只发视频，这条稿是图" });
  process.exit(0);
}
// 视频号助手 has no 谁可以看 when posting (only for a post already out, 可见权限), so a post asked to be 仅自己可见
// is never published: a dry run still fills everything and says so.
const VIS = { private: "仅自己可见", friends: "好友可见" };
const hidden = VIS[D.visibility];
if (hidden && !D.dry) {
  out({ state: "failed", message: `视频号发的时候选不了「${hidden}」，按要求没发` });
  process.exit(0);
}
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

async function leave(page) {
  await page.goto("https://channels.weixin.qq.com/platform", { timeout: 30000 }).catch(() => {});
  const info = await page.info().catch(() => null);
  if (info && info.dialog) await page.acceptDialog().catch(() => {});
}

// Ends the run: says how it went, leaves the page. `shot` false keeps the screenshot of the filled form.
async function stop(page, state, message, shot = true) {
  if (shot) await page.screenshot({ path: D.shot }).catch(() => {});
  out({ state, message });
  await leave(page);
  process.exit(0);
}

// The text of the post page (inside the shadow root).
const pageText = (page) => page.evaluate(() =>
  (document.querySelector("wujie-app")?.shadowRoot?.querySelector("body")?.innerText || "")).catch(() => "");

const COVER_CELLS = 8;
const COVER_PART = [0.04, 0.96, 0.04, 0.96];
const CROP_MEAN = 4, CROP_CELL = 16;
const CARD_LIKE = 0.88, CARD_HUE = 25;
const CARD_LUM = 25, CARD_CONTRAST = 0.6;

// The cards of 封面预览, by their labels: [{ i, label }], each 编辑 and picture marked (data-pf-cover-edit /
// data-pf-cover-img) for the steps after; { error } when the layout is not one of the two known.
async function coverCards(page) {
  const r = await page.evaluate(() => {
    const sr = document.querySelector("wujie-app")?.shadowRoot;
    if (!sr) return { error: "发表页没打开好" };
    const shown = (e) => {
      const b = e.getBoundingClientRect();
      const s = getComputedStyle(e);
      return b.width > 0 && b.height > 0 && s.visibility !== "hidden" && s.display !== "none";
    };
    const items = [...sr.querySelectorAll(".form-item")].filter((f) => (f.querySelector(".label")?.textContent || "").trim() === "封面预览");
    if (items.length !== 1) return { error: `「封面预览」找到 ${items.length} 处` };
    sr.querySelectorAll("[data-pf-cover-edit],[data-pf-cover-img]").forEach((e) => {
      e.removeAttribute("data-pf-cover-edit");
      e.removeAttribute("data-pf-cover-img");
    });
    const edits = [...items[0].querySelectorAll("*")].filter((e) => shown(e) && !e.children.length && (e.textContent || "").trim() === "编辑");
    const cards = [];
    for (const [i, ed] of edits.entries()) {
      // The card: the nearest box around 编辑 holding a picture and a label with 卡片 in it.
      let card = ed.parentElement;
      while (card && card !== items[0] && !(/卡片/.test(card.innerText || "") && card.querySelector("img"))) card = card.parentElement;
      if (!card || card === items[0]) return { error: "认不出封面卡片" };
      if (cards.some((c) => c.card === card)) return { error: "一张封面卡片上有两个「编辑」" };
      card.scrollIntoView({ block: "center" });
      const cb = card.getBoundingClientRect();
      const main = sr.elementFromPoint(cb.left + cb.width / 2, cb.top + cb.height * 0.4);
      if (!main || main.tagName !== "IMG" || !card.contains(main)) return { error: "认不出封面卡片上的图" };
      const mb = main.getBoundingClientRect();
      const inside = Math.max(0, Math.min(mb.right, cb.right) - Math.max(mb.left, cb.left)) * Math.max(0, Math.min(mb.bottom, cb.bottom) - Math.max(mb.top, cb.top));
      if (mb.width < 20 || mb.height < 20 || inside < mb.width * mb.height * 0.9) return { error: "封面卡片上的图位置不对" };
      ed.setAttribute("data-pf-cover-edit", String(i));
      main.setAttribute("data-pf-cover-img", String(i));
      cards.push({ card, i, label: (card.innerText || "").replace(/编辑/g, "").replace(/\s+/g, "") });
    }
    // A card shown without its own 编辑 (a preview only) is not left unchecked: every 卡片 label belongs to one found.
    const tags = [...items[0].querySelectorAll("*")].filter((e) => shown(e) && !e.children.length && /卡片/.test(e.textContent || ""));
    if (tags.length !== cards.length) return { error: `封面卡片的标签有 ${tags.length} 个，「编辑」有 ${cards.length} 个` };
    return { cards: cards.map(({ i, label }) => ({ i, label })) };
  }).catch((e) => ({ error: `读不出封面卡片：${String(e?.message || e).slice(0, 60)}` }));
  if (r.error) return r;
  const labels = r.cards.map((c) => c.label);
  const shared = labels.length === 1 && /个人主页和分享卡片/.test(labels[0]);
  const pair = labels.length === 2 && labels.some((l) => /个人主页卡片/.test(l)) && labels.some((l) => /分享卡片/.test(l) && !/个人主页/.test(l));
  if (!shared && !pair) return { error: `封面卡片认不出来（${labels.join("、") || "没有"}）` };
  return r;
}

// Card `i`'s picture as shown, scrolled into view: { src, loaded, x, y, w, h } in page coordinates, or null.
const coverImg = (page, i) => page.evaluate((i) => {
  const e = document.querySelector("wujie-app")?.shadowRoot?.querySelector(`[data-pf-cover-img="${i}"]`);
  if (!e) return null;
  e.scrollIntoView({ block: "center" });
  const b = e.getBoundingClientRect();
  return { src: e.currentSrc || e.src, loaded: e.complete && e.naturalWidth > 0, x: b.left + scrollX, y: b.top + scrollY, w: b.width, h: b.height };
}, i).catch(() => null);

const coverGrid = (page, src, aspect, part) => page.evaluate(async ({ src, aspect, part, n }) => {
  const blocksOf = (data, w, h, n) => {
    const out = new Array(n * n * 3).fill(0), cnt = new Array(n * n).fill(0);
    for (let y = 0; y < h; y++) {
      const by = Math.min(n - 1, Math.floor((y * n) / h));
      for (let x = 0; x < w; x++) {
        const bk = by * n + Math.min(n - 1, Math.floor((x * n) / w)), q = (y * w + x) * 4;
        out[bk * 3] += data[q]; out[bk * 3 + 1] += data[q + 1]; out[bk * 3 + 2] += data[q + 2]; cnt[bk]++;
      }
    }
    return out.map((v, k) => v / (cnt[Math.floor(k / 3)] || 1));
  };
  const img = new Image();
  img.src = src;
  await img.decode();
  let sx = 0, sy = 0, sw = img.naturalWidth, sh = img.naturalHeight;
  if (aspect) {
    if (sw / sh > aspect) { const cw = sh * aspect; sx = (sw - cw) / 2; sw = cw; }
    else { const ch = sw / aspect; sy = (sh - ch) / 2; sh = ch; }
  }
  const rx = sx + sw * part[0], ry = sy + sh * part[2], rw = sw * (part[1] - part[0]), rh = sh * (part[3] - part[2]);
  const k = Math.min(1, 640 / Math.max(rw, rh));
  const c = document.createElement("canvas");
  c.width = Math.max(n, Math.round(rw * k));
  c.height = Math.max(n, Math.round(rh * k));
  const g = c.getContext("2d");
  g.imageSmoothingQuality = "high";
  g.drawImage(img, rx, ry, rw, rh, 0, 0, c.width, c.height);
  return blocksOf(g.getImageData(0, 0, c.width, c.height).data, c.width, c.height, n);
}, { src, aspect, part, n: COVER_CELLS }).catch(() => null);

// The hue of a colour, or null when it has too little colour to have one.
function coverHue(r, g, b) {
  const mx = Math.max(r, g, b), mn = Math.min(r, g, b), d = mx - mn;
  if (!d || mx < 50 || d / mx < 0.35) return null;
  const h = mx === r ? ((g - b) / d) % 6 : mx === g ? (b - r) / d + 2 : (r - g) / d + 4;
  return (h * 60 + 360) % 360;
}

function coverAlike(a, b) {
  const lum = (g) => { const out = []; for (let k = 0; k < g.length; k += 3) out.push(0.299 * g[k] + 0.587 * g[k + 1] + 0.114 * g[k + 2]); return out; };
  const stats = (l) => {
    const m = l.reduce((s, v) => s + v, 0) / l.length;
    return { m, sd: Math.sqrt(l.reduce((s, v) => s + (v - m) ** 2, 0) / l.length) };
  };
  const la = lum(a), lb = lum(b), sa = stats(la), sb = stats(lb);
  const sat = (r, g, b) => { const mx = Math.max(r, g, b); return mx < 50 ? 0 : (mx - Math.min(r, g, b)) / mx; };
  const hues = [];
  let coloured = 0, mixed = 0;
  for (let k = 0; k < a.length; k += 3) {
    const sa1 = sat(a[k], a[k + 1], a[k + 2]), sb1 = sat(b[k], b[k + 1], b[k + 2]);
    if (Math.max(sa1, sb1) >= 0.5) coloured++;
    if ((sa1 >= 0.5 && sb1 < 0.2) || (sb1 >= 0.5 && sa1 < 0.2)) mixed++;
    const x = coverHue(a[k], a[k + 1], a[k + 2]), y = coverHue(b[k], b[k + 1], b[k + 2]);
    if (x != null && y != null) hues.push(Math.min(Math.abs(x - y), 360 - Math.abs(x - y)));
  }
  const colourOk = mixed <= Math.max(1, coloured * 0.05);
  const loss = mixed ? `，${mixed} 格一边有颜色一边没有` : "";
  const dl = Math.abs(sa.m - sb.m);
  const lo = Math.min(sa.sd, sb.sd), hi = Math.max(sa.sd, sb.sd);
  if (hi >= 10 && lo >= 4) {
    const r = la.reduce((s, v, k) => s + (v - sa.m) * (lb[k] - sb.m), 0) / la.length / (sa.sd * sb.sd);
    hues.sort((p, q) => p - q);
    const p90 = hues.length >= 4 ? hues[Math.floor(hues.length * 0.9)] : 0;
    return { ok: r >= CARD_LIKE && p90 <= CARD_HUE && colourOk && dl <= CARD_LUM && lo / hi >= CARD_CONTRAST,
      how: `相似度 ${r.toFixed(2)}，色相差 ${p90.toFixed(0)}°，亮度差 ${dl.toFixed(0)}，反差比 ${(lo / hi).toFixed(2)}${loss}` };
  }
  if (hi >= 10) return { ok: false, how: "一张有图案、一张是纯色" };
  const mean = (g) => [0, 1, 2].map((c) => { let s = 0; for (let k = c; k < g.length; k += 3) s += g[k]; return s / (g.length / 3); });
  const [ma, mb] = [mean(a), mean(b)];
  const ha = coverHue(...ma), hb = coverHue(...mb);
  if (ha != null && hb != null) {
    const dh = Math.min(Math.abs(ha - hb), 360 - Math.abs(ha - hb));
    return { ok: colourOk && dh <= 20 && Math.abs(Math.max(...ma) - Math.max(...mb)) <= 64, how: `纯色，色相差 ${dh.toFixed(0)}°${loss}` };
  }
  return { ok: colourOk && ha == null && hb == null && dl <= 40, how: `纯色，亮度差 ${dl.toFixed(0)}${loss}` };
}

// Card `i` as it is now against the uploaded picture: { src, ok, how } or null when it cannot be read yet.
async function coverNow(page, i, fileUrl) {
  const now = await coverImg(page, i);
  if (!now || !now.loaded || now.w < 8 || now.h < 8) return null;
  const veil = (off) => page.evaluate(({ i, off }) => {
    const e = document.querySelector("wujie-app")?.shadowRoot?.querySelector(`[data-pf-cover-edit="${i}"]`);
    if (e) e.style.visibility = off ? "hidden" : "";
    return !!e;
  }, { i, off }).catch(() => false);
  if (!(await veil(true))) return null;
  await page.waitForTimeout(150);
  const shot = await page.cdp("Page.captureScreenshot", { format: "png",
    clip: { x: now.x, y: now.y, width: now.w, height: now.h, scale: 2 } }).catch(() => null);
  await veil(false);
  const got = shot?.data && await coverGrid(page, "data:image/png;base64," + shot.data, null, COVER_PART);
  const want = await coverGrid(page, fileUrl, now.w / now.h, COVER_PART);
  if (!got || !want) return null;
  return { src: now.src, ...coverAlike(got, want) };
}
const fmt = (m) => (m ? m.how : "读不出");

const coverCrop = (page, fileUrl) => page.evaluate(async ({ fileUrl, n }) => {
  const blocksOf = (data, w, h, n) => {
    const out = new Array(n * n * 3).fill(0), cnt = new Array(n * n).fill(0);
    for (let y = 0; y < h; y++) {
      const by = Math.min(n - 1, Math.floor((y * n) / h));
      for (let x = 0; x < w; x++) {
        const bk = by * n + Math.min(n - 1, Math.floor((x * n) / w)), q = (y * w + x) * 4;
        out[bk * 3] += data[q]; out[bk * 3 + 1] += data[q + 1]; out[bk * 3 + 2] += data[q + 2]; cnt[bk]++;
      }
    }
    return out.map((v, k) => v / (cnt[Math.floor(k / 3)] || 1));
  };
  const wrap = document.querySelector("wujie-app")?.shadowRoot?.querySelector(".edit-cover-dialog .weui-desktop-dialog__wrp");
  const shown = (e) => { const b = e.getBoundingClientRect(); return b.width > 0 && b.height > 0; };
  const cvs = wrap ? [...wrap.querySelectorAll("canvas")].filter((c) => shown(c) && c.width > 50 && c.height > 50) : [];
  if (cvs.length !== 1) return { error: `封面编辑框里的画布找到 ${cvs.length} 个` };
  const c = cvs[0];
  const img = new Image();
  img.src = fileUrl;
  await img.decode();
  const k = Math.min(c.width / img.naturalWidth, c.height / img.naturalHeight);
  const w = Math.round(img.naturalWidth * k), h = Math.round(img.naturalHeight * k);
  if (w < n || h < n) return { error: "封面编辑框里的画布太小" };
  // The canvas's own pixels where the picture lies, and the uploaded picture drawn at that size.
  const t = document.createElement("canvas");
  t.width = w; t.height = h;
  const g = t.getContext("2d");
  g.drawImage(c, Math.round((c.width - w) / 2), Math.round((c.height - h) / 2), w, h, 0, 0, w, h);
  const a = blocksOf(g.getImageData(0, 0, w, h).data, w, h, n);
  g.clearRect(0, 0, w, h);
  g.imageSmoothingQuality = "high";
  g.drawImage(img, 0, 0, w, h);
  const b = blocksOf(g.getImageData(0, 0, w, h).data, w, h, n);
  const apart = (a, b) => {
    let sum = 0, cell = 0;
    for (let q = 0; q < a.length; q += 3) {
      const d = (Math.abs(a[q] - b[q]) + Math.abs(a[q + 1] - b[q + 1]) + Math.abs(a[q + 2] - b[q + 2])) / 3;
      sum += d;
      cell = Math.max(cell, d);
    }
    return { mean: sum / (a.length / 3), cell };
  };
  const crop = apart(a, b);
  // 上传封面: the picture in the box labelled so.
  const label = [...wrap.querySelectorAll("*")].filter((e) => shown(e) && !e.children.length && (e.textContent || "").trim() === "上传封面");
  if (label.length !== 1) return { error: `「上传封面」找到 ${label.length} 处` };
  let box = label[0].parentElement, up = null;
  for (let d = 0; box && box !== wrap && d < 4 && !up; d++, box = box.parentElement) {
    const imgs = [...box.querySelectorAll("img")].filter((e) => shown(e) && e.complete && e.naturalWidth > 0);
    if (imgs.length === 1) up = imgs[0];
    else if (imgs.length > 1) break;
  }
  if (!up) return { ...crop, upError: "「上传封面」里还没有图" };
  const uw = Math.min(up.naturalWidth, 640), uh = Math.round((up.naturalHeight * uw) / up.naturalWidth);
  if (Math.abs(up.naturalWidth / up.naturalHeight - img.naturalWidth / img.naturalHeight) > 0.02) return { ...crop, upError: "「上传封面」里的图形状不对" };
  t.width = uw; t.height = uh;
  g.imageSmoothingQuality = "high";
  g.drawImage(up, 0, 0, uw, uh);
  const ua = blocksOf(g.getImageData(0, 0, uw, uh).data, uw, uh, n);
  g.clearRect(0, 0, uw, uh);
  g.drawImage(img, 0, 0, uw, uh);
  const ub = blocksOf(g.getImageData(0, 0, uw, uh).data, uw, uh, n);
  const upd = apart(ua, ub);
  return { ...crop, upMean: upd.mean, upCell: upd.cell };
}, { fileUrl, n: COVER_CELLS }).catch((e) => ({ error: String(e?.message || e).slice(0, 60) }));
const cropOk = (c) => !!c && !c.error && !c.upError && c.mean <= CROP_MEAN && c.cell <= CROP_CELL && c.upMean <= CROP_MEAN && c.upCell <= CROP_CELL;
const cropFmt = (c) => (c.error || `画布 ${c.mean.toFixed(1)}/${c.cell.toFixed(0)}，` + (c.upError || `上传框 ${c.upMean.toFixed(1)}/${c.upCell.toFixed(0)}`));

// "editor" while the cover editor is up, "ask" while 「使用此素材作为封面？」 waits, "" otherwise.
const coverEditorState = (page) => page.evaluate(() => {
  const sr = document.querySelector("wujie-app")?.shadowRoot;
  const wrap = sr?.querySelector(".edit-cover-dialog .weui-desktop-dialog__wrp");
  if (wrap && getComputedStyle(wrap).display !== "none") return "editor";
  const shown = (e) => { const b = e.getBoundingClientRect(); return b.width > 0 && b.height > 0 && getComputedStyle(e).visibility !== "hidden"; };
  const direct = [...(sr ? sr.querySelectorAll("button, .weui-desktop-btn") : [])].filter((b) => shown(b) && (b.innerText || "").trim() === "直接编辑");
  return direct.length === 1 ? "ask" : "";
}).catch(() => "");
async function coverWait(page, states, ms) {
  for (let t = 0; t < ms; t += 400) {
    const s = await coverEditorState(page);
    if (states.includes(s)) return s;
    await page.waitForTimeout(400);
  }
  return await coverEditorState(page);
}

async function firstFrameCover(page, file) {
  const fs = await import("node:fs/promises");
  const bytes = await fs.readFile(file).catch(() => null);
  if (!bytes || !bytes.length) return { error: "读不到第一帧的图" };
  const fileUrl = "data:image/jpeg;base64," + bytes.toString("base64");
  const layout = await coverCards(page);
  if (layout.error) return { error: layout.error };
  const done = [];
  for (const { i, label } of layout.cards) {
    const name = /分享卡片/.test(label) && !/个人主页/.test(label) ? "分享卡片" : /个人主页卡片/.test(label) ? "个人主页卡片" : "封面";
    const before = await coverImg(page, i);
    if (!before || !before.loaded) return { error: `${name}的封面读不出来` };
    console.log(`cover ${name} before: ${fmt(await coverNow(page, i, fileUrl))}`);

    // 编辑 lies under the picture for the pointer (the picture takes the clicks), so it is clicked from page code.
    await page.evaluate((i) => document.querySelector("wujie-app").shadowRoot.querySelector(`[data-pf-cover-edit="${i}"]`)?.click(), i);
    let state = await coverWait(page, ["editor", "ask"], 10000);
    if (state === "ask") {
      const n = await page.evaluate(() => {
        const sr = document.querySelector("wujie-app").shadowRoot;
        const shown = (e) => { const b = e.getBoundingClientRect(); return b.width > 0 && b.height > 0 && getComputedStyle(e).visibility !== "hidden"; };
        const direct = [...sr.querySelectorAll("button, .weui-desktop-btn")].filter((b) => shown(b) && (b.innerText || "").trim() === "直接编辑");
        if (direct.length === 1) direct[0].click();
        return direct.length;
      });
      if (n !== 1) return { error: `「直接编辑」找到 ${n} 个` };
      state = await coverWait(page, ["editor"], 10000);
    }
    if (state !== "editor") return { error: `没打开${name}的封面编辑框` };

    // 上传封面: the editor's one input for pictures.
    const inputs = await page.evaluate(() => document.querySelector("wujie-app").shadowRoot
      .querySelectorAll(".edit-cover-dialog input[type=file][accept*='image']").length);
    if (inputs !== 1) return { error: `封面编辑框的「上传封面」找到 ${inputs} 个` };
    const set = await page.setInputFiles(".edit-cover-dialog input[type=file][accept*='image']", [file]).then(() => true).catch(() => false);
    if (!set) return { error: `${name}的封面传不上去` };
    let crop = null;
    for (let t = 0; t < 15000; t += 500) {
      await page.waitForTimeout(500);
      crop = await coverCrop(page, fileUrl);
      if (cropOk(crop)) break;
    }
    console.log(`cover ${name} crop: ${cropFmt(crop)}`);
    if (!cropOk(crop)) return { error: `${name}的封面编辑框里不是传上去的第一帧（${cropFmt(crop)}）` };

    const tips = (mark) => page.evaluate((mark) => {
      let all = 0, fresh = 0;
      for (const root of [document, document.querySelector("wujie-app")?.shadowRoot].filter(Boolean)) {
        for (const e of root.querySelectorAll("*")) {
          if (e.children.length || (e.textContent || "").trim() !== "封面已更新") continue;
          const b = e.getBoundingClientRect(), s = getComputedStyle(e);
          if (!(b.width > 0 && b.height > 0 && s.visibility !== "hidden" && s.display !== "none")) continue;
          all++;
          if (mark) e.setAttribute("data-pf-tip-old", "");
          else if (!e.hasAttribute("data-pf-tip-old")) fresh++;
        }
      }
      return { all, fresh };
    }, mark).catch(() => ({ all: 0, fresh: 0 }));
    for (let t = 0; t < 8000 && (await tips(false)).all > 0; t += 400) await page.waitForTimeout(400);
    await tips(true);
    const confirms = await page.evaluate(() => {
      const wrap = document.querySelector("wujie-app").shadowRoot.querySelector(".edit-cover-dialog .weui-desktop-dialog__wrp");
      const shown = (e) => { const b = e.getBoundingClientRect(); return b.width > 0 && b.height > 0 && getComputedStyle(e).visibility !== "hidden"; };
      const ok = wrap ? [...wrap.querySelectorAll("button, .weui-desktop-btn")].filter((b) => shown(b) && (b.innerText || "").trim() === "确认") : [];
      if (ok.length === 1) ok[0].click();
      return ok.length;
    });
    if (confirms !== 1) return { error: `封面编辑框的「确认」找到 ${confirms} 个` };

    // Saved: 视频号 says 「封面已更新」 (it goes in a few seconds, so it is looked for often), the editor is gone (hidden
    // or taken out), and the card shows a new picture that looks like the uploaded one.
    let now = null, saved = false, told = false;
    for (let t = 0; t < 20000 && !saved; t += 300) {
      await page.waitForTimeout(300);
      told = told || (await tips(false)).fresh > 0;
      if (!told || (await coverEditorState(page)) === "editor") continue;
      now = await coverNow(page, i, fileUrl);
      saved = !!now && now.src !== before.src && now.ok;
      if (!saved) await page.waitForTimeout(400);
    }
    console.log(`cover ${name} after: ${told ? "封面已更新，" : ""}${fmt(now)}${now && now.src === before.src ? " (same picture)" : ""}`);
    if (!told) return { error: `点了确认，没看到${name}「封面已更新」` };
    if (!now) return { error: `${name}的新封面读不出来` };
    if (now.src === before.src) return { error: `点了确认，${name}的封面没换` };
    if (!saved) return { error: `${name}换上的封面和第一帧对不上（${fmt(now)}）` };
    done.push({ i, name, src: now.src });
  }
  return { covers: done, fileUrl };
}

// Just before 发表: the same cards, each still showing the picture it was given and looking like the first frame.
async function coversStillFirst(page, set) {
  const layout = await coverCards(page);
  if (layout.error) return layout.error;
  if (layout.cards.length !== set.covers.length) return `封面卡片从 ${set.covers.length} 张变成了 ${layout.cards.length} 张`;
  for (const c of set.covers) {
    const now = await coverNow(page, c.i, set.fileUrl);
    if (!now) return `${c.name}的封面读不出来`;
    if (now.src !== c.src) return `${c.name}的封面又变了`;
    if (!now.ok) return `${c.name}的封面和第一帧对不上了（${fmt(now)}）`;
  }
  return "";
}

// 短标题: 6 to 16 characters; the only symbols it takes are 书名号、引号、冒号、加号、问号、百分号、摄氏度 (the page says
// a comma can be a space). Other symbols become spaces; too short, and there is no 短标题 (it is optional).
function shortTitle(t) {
  const s = (t || "").replace(/[^\p{L}\p{N} 《》〈〉“”‘’"'：:+＋?？%％℃]/gu, " ").replace(/\s+/g, " ").trim();
  const chars = [...s];
  if (chars.length < 6) return "";
  return chars.slice(0, 16).join("").trim();
}

const page = (await task.pages())[0] ?? await task.newPage();
await page.goto("https://channels.weixin.qq.com/platform/post/create", { timeout: 60000 });
await page.waitForTimeout(2500);
const ready = await page.waitForFunction(
  () => !!document.querySelector("wujie-app")?.shadowRoot?.querySelector("input[type=file]"),
  undefined, { timeout: 60000 },
).then(() => true).catch(() => false);
if (!ready) {
  const url = await page.url();
  const text = await page.evaluate(() => document.body.innerText.slice(0, 300)).catch(() => "");
  if (url.includes("login") || /扫码|登录/.test(text)) {
    out({ state: "needs_user", message: "视频号要先登录：在 Mac 的 ego lite 里打开视频号助手（channels.weixin.qq.com），用微信扫码" });
    process.exit(0);
  }
  await stop(page, "failed", "视频号发表页没出现上传框，页面可能改版了");
}

await page.setInputFiles("input[type=file] >> nth=0", [D.video]);
// While the video goes up the page shows 「N% 取消上传」, then 「取消上传」 alone while 视频号 takes it in, and 「生成中」
// over the cover; 发表 stays greyed out (weui-desktop-btn_disabled) until all of that is over and 「删除」 shows
// under the video. A long video first sits at 0% for a while.
const settled = await page.waitForFunction(() => {
  const sr = document.querySelector("wujie-app")?.shadowRoot;
  const t = sr?.querySelector("body")?.innerText || "";
  if (/上传失败|重新上传|格式不支持|不支持该/.test(t)) return true;
  const pub = [...(sr ? sr.querySelectorAll("button") : [])].find((b) => (b.innerText || "").trim() === "发表");
  return !!pub && !/disabled/.test(pub.className) && !/取消上传|生成中/.test(t) && /删除/.test(t);
}, undefined, { timeout: D.videoWait || 11 * 60 * 1000 }).then(() => true).catch(() => false);
const afterUpload = await pageText(page);
if (!settled || /上传失败|重新上传|格式不支持|不支持该/.test(afterUpload)) {
  const why = (afterUpload.match(/[^\n]*(上传失败|格式不支持|不支持该)[^\n]*/) || [])[0];
  await stop(page, "failed", why ? `视频号没收下这个视频：${why.trim().slice(0, 60)}` : "视频没传完（等了 11 分钟），或者视频号页面改版了");
}
await page.waitForTimeout(1500);

// One-time tips (「我知道了」) can sit over the form; close the visible ones.
const closeTips = () => page.evaluate(() => {
  const sr = document.querySelector("wujie-app")?.shadowRoot;
  for (const b of sr ? sr.querySelectorAll("button") : []) {
    const r = b.getBoundingClientRect();
    if ((b.innerText || "").trim() === "我知道了" && r.width > 0 && r.height > 0) b.click();
  }
});
await closeTips();

// 视频描述: the caption, then plain #tags (the topic pop-up is closed, not picked from). With no usable 短标题 the
// title leads the description instead.
const short = shortTitle(D.title);
const lead = !short && D.title ? D.title + "\n" : "";
await page.click(".input-editor", { label: "post description" });
await page.keyboard.insertText(lead + (D.body || ""));
let topicNote = "";
if (D.tags.length) {
  let insertFailed = false;
  await page.keyboard.insertText((lead || D.body ? "\n\n" : "") + D.tags.map((t) => "#" + t).join(" ") + " ").catch(error => {
    if (/permission prompt|now controls|TASK_SPACE_NAME_IN_USE/i.test(String(error))) throw error;
    insertFailed = true;
  });
  await page.waitForTimeout(800);
  await page.keyboard.press("Escape");
  const description = await page.evaluate(() => document.querySelector("wujie-app")?.shadowRoot
    ?.querySelector(".input-editor")?.innerText).catch(() => null);
  if (description != null || insertFailed) {
    const hashtags = (description || "").replace(/[\u200b-\u200d\ufeff]/g, "").split(/\s+/);
    const missing = D.tags.filter(t => !hashtags.includes("#" + t));
    if (missing.length) topicNote = "。话题没选上，已跳过：" + missing.map(t => "#" + t).join("、");
  }
}
await page.waitForTimeout(600);
await page.keyboard.press("Escape");

// 短标题, checked against the page's own rule hints; one it refuses is cleared rather than blocking 发表.
let shortNote = "";
if (short) {
  const sel = "input[placeholder*='短标题']";
  await page.fill(sel, short);
  await page.click("text=视频描述", { label: "leave short title" }).catch(() => {});
  await page.waitForTimeout(700);
  const refused = /标题包含特殊字符|标题至少|标题超过/.test(await pageText(page));
  if (refused) {
    await page.fill(sel, "");
    shortNote = "，短标题视频号不收，空着";
  }
}

// 位置 starts at the city the Mac's network is in (示例城市), not where the video was shot: post without a place.
let placeNote = "，位置选了「不显示位置」";
const placeShown = () => page.evaluate(() => {
  const sr = document.querySelector("wujie-app")?.shadowRoot;
  const label = [...(sr ? sr.querySelectorAll("div.label") : [])].find((e) => (e.textContent || "").trim() === "位置");
  return (label?.parentElement?.innerText || "").replace(/\s+/g, " ").replace(/^位置\s*/, "").trim();
});
if (!/不显示位置/.test(await placeShown())) {
  await page.click("span.location-name", { label: "open place menu" }).catch(() => {});
  await page.waitForTimeout(1000);
  await page.click('div.name:text-is("不显示位置")', { label: "post without a place" }).catch(() => {});
  await page.waitForTimeout(800);
  const now = await placeShown();
  if (!/不显示位置/.test(now)) placeNote = `，位置没改掉（还是「${now.slice(0, 12) || "?"}」）`;
}
await closeTips();
let coverNote = "";
let firstSet = null;
if (D.cover == null) {
  // No cover picked: the first frame goes up as the cover (`firstFrameCover`).
  // The worker gives the first frame (worker.mjs); without it nothing goes out with 视频号's own cover.
  if (typeof D.firstFrame !== "string" || !D.firstFrame.startsWith("/")) await stop(page, "failed", "发布机没给视频号第一帧当封面，没发");
  firstSet = await firstFrameCover(page, D.firstFrame);
  if (firstSet.error) await stop(page, "failed", `视频号封面没换成第一帧：${firstSet.error}，没发`);
  coverNote = firstSet.covers.length > 1 ? "，两张封面都换成了第一帧" : "，封面换成了第一帧";
} else {
  // 封面区域和编辑弹窗都从视频号发表页的 wujie-app shadow root 找。
  // 未登录时不能验证编辑器，因此只接受明确的封面控件，找不到就停止。
  const error = await uploadVideoCover(page, D.cover, {
    host: "wujie-app",
    label: "^(视频)?封面$",
    entry: "^(上传|更换|设置|修改|编辑|选择)封面$",
  });
  if (error) await stop(page, "failed", `视频号封面没换成：${error}，没发`);
  if (D.dry) await page.evaluate(() => document.querySelector("wujie-app")?.shadowRoot
    ?.querySelector("[data-pf-video-cover-card]")?.scrollIntoView({ block: "center" })).catch(() => {});
}
if (firstSet) {
  const moved = await coversStillFirst(page, firstSet);
  if (moved) await stop(page, "failed", `视频号封面没换成第一帧：${moved}，没发`);
}
await page.screenshot({ path: D.shot }).catch(() => {});

// 发表 is a <button> inside the shadow root: bring it into view and check that a click at its center reaches it.
let confirmTime;
try { confirmTime = await nativeSchedule(page, "sph", D.nativeSchedule); }
catch (e) { await stop(page, "failed", e.message); }
if (D.nativeSchedule) await page.screenshot({ path: D.shot });
const pressPoint = () => page.evaluate(() => {
  const sr = document.querySelector("wujie-app")?.shadowRoot;
  if (!sr) return { n: 0 };
  const btns = [...sr.querySelectorAll("button")].filter((b) => (b.innerText || "").trim() === "发表");
  if (btns.length !== 1) return { n: btns.length };
  const b = btns[0];
  b.scrollIntoView({ block: "center" });
  const r = b.getBoundingClientRect();
  const x = r.x + r.width / 2;
  const y = r.y + r.height / 2;
  const hit = sr.elementFromPoint(x, y);
  return { n: 1, x, y, lands: !!hit && (hit === b || b.contains(hit)), disabled: b.disabled || /disabled/.test(b.className) };
});
await page.waitForTimeout(300);
let press = await pressPoint();
if (press.n === 1 && !press.lands) {
  await page.keyboard.press("Escape");
  await page.waitForTimeout(600);
  press = await pressPoint();
}

if (D.dry) {
  await page.screenshot({ path: D.shot.replace(/\.png$/, "-button.png") }).catch(() => {});
  const found = press.n === 1
    ? (press.lands && !press.disabled ? "发表按钮找到了，点击位置正落在按钮上" : press.disabled ? "发表按钮找到了，但还是灰的" : "发表按钮找到了，但上面盖着别的东西")
    : `发表按钮找到 ${press.n} 个`;
  const hiddenNote = hidden ? `；视频号发的时候选不了「${hidden}」，正式发会停下` : "";
  const late = Date.now() - STARTED > 11 * 60 * 1000;
  const lateNote = late ? "；用时超过 11 分钟，正式发会停下不点发表" : "";
  const would = press.n === 1 && press.lands && !press.disabled && !late && !hidden;
  await stop(page, would ? "done" : "failed", `试运行：视频传完了，描述${short && !shortNote ? "和短标题" : ""}填好了${shortNote}${placeNote}${coverNote}，${found}，没点发表${hiddenNote}${lateNote}${topicNote}`, false);
}

if (press.n !== 1) await stop(page, "failed", `发表按钮找到 ${press.n} 个，没敢点，页面可能改版了`);
if (Date.now() - STARTED > 11 * 60 * 1000) {
  await stop(page, "failed", "视频号这次上传和换封面用了太久，怕点了发表后等不到结果，没点发表；再发一次");
}
if (!press.lands || press.disabled) {
  await stop(page, "failed", press.disabled ? "发表按钮是灰的（视频可能还没处理完），没点" : "发表按钮上盖着别的东西（提示或弹窗），没点；去 Mac 上看一眼再重发");
}
await confirmTime();
console.log("ONEFLOW_SUBMIT " + JSON.stringify({ at: Date.now(), title: shortNote ? "" : short, topicNote, body: lead + (D.body || "") }));
await page.mouse.click(press.x, press.y, { label: "publish post" });
// After 发表 the page goes back to 视频管理 (/platform/post/list).
const ok = await page.waitForFunction(
  () => /\/platform\/post\/list/.test(location.href)
    || /发表成功|已发表/.test(document.querySelector("wujie-app")?.shadowRoot?.querySelector("body")?.innerText || ""),
  undefined,
  { timeout: 180000 },
).then(() => true).catch(() => false);
await page.screenshot({ path: D.shot.replace(/\.png$/, "-after.png") }).catch(() => {});
out(ok ? { state: "submitted", message: "已提交发表" + topicNote }
  : { state: "failed", message: "点了发表，但没看到发表成功，去视频号助手的「视频管理」看一眼" });
await leave(page);
