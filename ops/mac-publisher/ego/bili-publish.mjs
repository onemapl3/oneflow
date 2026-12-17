// ego-browser script for the Mac worker. Only the final click submits a contribution or dynamic.
const D = __DATA__;
__PLAIN_TOPICS__
__NATIVE_SCHEDULE__
const SPACE = D.accountSpace ?? D.space ?? "pubflow 发布";
const VIDEO_URL = "https://member.bilibili.com/platform/upload/video/frame";
const DYNAMIC_URL = "https://t.bilibili.com/";
const VIDEO_TITLE = 'input[placeholder="请输入稿件标题"]';
const DESCRIPTION = '.ql-editor[contenteditable=true][data-placeholder^="填写更全面"]';
const TAG_INPUT = '.tag-container .tag-input-wrp input';
const TAG_CHIP = '.tag-container .label-item-v2-content';
const RECOMMENDED_TAG = '.hot-tag-item span';
const COMPOSER = '.bili-dyn-publishing';
const DYNAMIC_TEXT = COMPOSER + ' [contenteditable=true]';
const IMAGE_INPUT = COMPOSER + ' input[type=file][accept*="image"], ' + COMPOSER + ' input[type=file][accept*="jpg" i]';
const tags = [...new Set((D.tags || []).map(t => t.trim().replace(/^#+|#+$/g, "")).filter(Boolean))];
const video = D.mode === "video";

async function wait(page, predicate, arg, message, timeout = 30000) {
  try { await page.waitForFunction(predicate, arg, { timeout }); }
  catch (e) {
    if (/permission prompt|now controls|TASK_SPACE_NAME_IN_USE/i.test(String(e))) throw e;
    throw Error(message);
  }
}

async function fillText(page, selector, text) {
  await page.waitForSelector(selector, { state: "visible", timeout: 20000 });
  await page.fill(selector, text);
  await wait(page, ({ selector, text }) => {
    const e = document.querySelector(selector);
    if (!e) return false;
    if (!e.isContentEditable) return e.value === text;
    const paragraphs = s => s.replace(/[\u200b-\u200d\ufeff]/g, "").replace(/#([^#\s]+)#/g, "#$1")
      .replace(/\r\n/g, "\n").replace(/\n{2,}/g, "\n\n").trim();
    return paragraphs(e.innerText) === paragraphs(text);
  }, { selector, text }, "编辑器里回读的文字和稿子不一致");
}

async function stepShot(page, name, selector) {
  if (!D.dry) return;
  if (selector) await page.evaluate(sel => document.querySelector(sel)?.scrollIntoView({ block: "center", behavior: "instant" }), selector);
  await page.screenshot({ path: D.shot.replace(/\.png$/, "-" + name + ".png") });
}

let topicNote = "";

async function videoTags(page) {
  const body = D.body || "";
  const hashtag = /[#＃]([\p{L}\p{N}\p{M}_-]+)(?:[#＃](?![\p{L}\p{N}\p{M}_-]))?/gu;
  const topics = [...body.matchAll(hashtag)].map(match => match[1]);
  const wanted = [...new Set([...topics, ...tags])];
  // B站 may have prefilled a previous recommendation while it was uploading the video.
  const chips = sel => Array.from(document.querySelectorAll(sel), el => el.textContent.trim());
  for (const old of await page.evaluate(chips, TAG_CHIP)) {
    if (wanted.includes(old)) continue;
    const remove = await page.evaluate(({ old, sel }) => {
      const chip = [...document.querySelectorAll(sel)].find(el => el.textContent.trim() === old);
      const close = chip?.parentElement.querySelector(".close");
      if (close) close.setAttribute("data-pubflow-tag-remove", "");
      return !!close;
    }, { old, sel: TAG_CHIP });
    if (remove) await page.click("[data-pubflow-tag-remove]", { label: "移除预填标签" });
  }
  async function tryTag(tag) {
    try {
      await page.fill(TAG_INPUT, tag, { timeout: 5000 });
      await page.press(TAG_INPUT, "Enter", { timeout: 5000 });
      await page.waitForFunction(({ tag, sel }) => [...document.querySelectorAll(sel)].some(e => e.textContent.trim() === tag),
        { tag, sel: TAG_CHIP }, { timeout: 5000 });
    } catch (e) {
      if (/permission prompt|now controls|TASK_SPACE_NAME_IN_USE/i.test(String(e))) throw e;
      // A rejected tag can still be in the input. The chips below decide what actually stuck.
      await page.fill(TAG_INPUT, "", { timeout: 2000 }).catch(() => {});
    }
  }
  let applied = await page.evaluate(chips, TAG_CHIP);
  for (const tag of wanted) {
    if (applied.length >= 10) break;
    if (applied.includes(tag)) continue;
    await tryTag(tag);
    applied = await page.evaluate(chips, TAG_CHIP);
  }
  // B 站 can require a tag. Use its category suggestions only when no requested tag made it.
  if (!applied.length) {
    await page.waitForSelector(RECOMMENDED_TAG, { state: "visible", timeout: 5000 }).catch(() => {});
    const suggestions = await page.evaluate(chips, RECOMMENDED_TAG);
    for (const tag of new Set(suggestions)) {
      if (!tag || wanted.includes(tag)) continue;
      wanted.push(tag);
      await tryTag(tag);
      applied = await page.evaluate(chips, TAG_CHIP);
      if (applied.length) break;
    }
  }
  const missed = wanted.filter(tag => !applied.includes(tag));
  if (missed.length) topicNote = "。话题没选上，已跳过：" + missed.map(t => "#" + t).join("、");
  return body.replace(hashtag, (whole, topic) => applied.includes(topic) ? "" : whole);
}

async function fillVideo(page) {
  // The visible upload area feeds this hidden input. A second, internal file input also accepts MP4.
  await page.waitForSelector('input[name="buploader"][accept*=".mp4"]', { state: "attached", timeout: 30000 });
  // The upload area is rendered before B站 finishes initializing the uploader. Files selected early can be silently ignored.
  await wait(page, () => {
    const paths = performance.getEntriesByType("resource").map(entry => new URL(entry.name).pathname);
    return paths.includes("/preupload") && paths.includes("/x/vupre/web/profile");
  }, null, "投稿页还没有载入上传配置");
  leftover = await page.evaluate(() => document.body.innerText.match(/本地浏览器存在\s*(\d+)\s*个未提交的视频/)?.[1] ?? "");
  if (leftover) console.error("投稿页另有 " + leftover + " 个以前没提交的视频，没动");
  const title = D.title.slice(0, 80).replace(/[\uD800-\uDBFF]$/, "");
  if (!title) throw Error("视频投稿需要标题");
  await stepShot(page, "upload");
  const chooser = page.waitForFileChooser({ timeout: 12000 });
  await page.click(".upload-area", { label: "选择投稿视频" });
  await (await chooser).setFiles(D.video);
  await page.waitForSelector(VIDEO_TITLE, { state: "visible", timeout: 20000 });
  await wait(page, () => [...document.querySelectorAll(".success")].some(e => e.textContent.trim() === "上传完成"),
    null, "没有确认视频上传完成", D.videoWait || 600000);
  await stepShot(page, "uploaded", VIDEO_TITLE);
  // B站 names the upload after its file: the form holds this run's video, not an earlier one left in the browser.
  const named = await page.evaluate(sel => document.querySelector(sel)?.value.trim() ?? "", VIDEO_TITLE);
  const file = D.video.split("/").pop().replace(/\.[^.]+$/, "");
  if (!named || !(file.startsWith(named) || named.startsWith(file)))
    throw Error("投稿页里的视频不是这次传的（" + (named || "没有名字") + "），没有继续");
  await fillText(page, VIDEO_TITLE, title);
  await wait(page, () => !!document.querySelector(".select-item-cont-inserted")?.textContent.trim(),
    null, "B 站还没有推荐分区");
  // The current uploader defaults to 内容无需标注 for original work. 禁止转载 is a separate optional rights statement.
  if (await page.evaluate(() => document.querySelector('input[placeholder*="创作声明"]')?.value === "内容为转载"))
    throw Error("B 站的创作声明是转载，请先核对");
  if (D.cover) {
    await page.click(".cover-slot", { label: "设置投稿封面" });
    await page.setInputFiles(".cover-editor-panel-select .cover-upload input[type=file]", [D.cover]);
    await wait(page, () => !document.querySelector(".cover-editor-panel-canvas-empty") &&
      document.querySelector(".cover-editor-button .submit"), null, "自选封面还没有载入");
    await page.click('.cover-editor-button .submit:text-is("完成")', { label: "确认自选封面" });
  } else if (await page.evaluate(() => !!document.querySelector(".cover-slot .cover-empty"))) {
    const first = ".card .img-item-cover";
    await page.waitForSelector(first, { state: "visible", timeout: 30000 });
    await page.click(first + " >> nth=0", { label: "采用首张系统推荐封面" });
  }
  await wait(page, () => !!document.querySelector('.cover-slot .cover-img[style*="background-image"]'),
    null, "未能确认投稿封面");
  await stepShot(page, "cover", ".cover-slot");
  const description = await videoTags(page);
  await fillText(page, DESCRIPTION, description);
  await stepShot(page, "title", VIDEO_TITLE);
  await stepShot(page, "description", DESCRIPTION);
  return { title };
}

function imagesReady(count) {
  const root = document.querySelector(".bili-dyn-publishing");
  if (!root || /上传中|上传失败/.test(root.innerText)) return false;
  const items = [...root.querySelectorAll(".bili-pics-uploader__item")];
  if (items.length) return items.length === count && items.every(el => el.classList.contains("success"));
  if (count === 0 && !root.querySelector(".bili-pics-uploader__item")) return true;
  const media = [...root.querySelectorAll('img, [style*="background-image"]')];
  return media.filter(el => /\/bfs\/(?:new_dyn|dynamic)\//.test(el.currentSrc || el.src || el.style.backgroundImage)
    && el.getClientRects().length && (el.tagName !== "IMG" || el.complete && el.naturalWidth)).length === count;
}

let filled = false;
// Set when the composer could not be read back empty after this run (the result then says so).
let leftInComposer = false;
async function clearDynamic(page) {
  const sleep = ms => new Promise(r => setTimeout(r, ms));
  const empty = () => page.evaluate(sel => !document.querySelector(sel)?.innerText.replace(/[\s\u200b-\u200d\ufeff]+/g, ""), DYNAMIC_TEXT);
  const pictures = () => page.evaluate(() => document.querySelectorAll(".bili-pics-uploader__item__remove").length).catch(() => 0);
  for (let round = 0; round < 3; round++) {
    // Each picture has its own remove button; mark one at a time so the click is unambiguous.
    for (let i = 0; i < 9 && await page.evaluate(() => {
      const el = document.querySelector(".bili-pics-uploader__item__remove");
      el?.setAttribute("data-pubflow-remove", "");
      return !!el;
    }); i++)
      await page.click("[data-pubflow-remove]", { label: "移除测试图片", timeout: 3000 });
    for (let i = 0; i < 5 && !await empty(); i++) {
      await page.click(DYNAMIC_TEXT, { label: "清空动态文字", timeout: 3000 });
      await page.keyboard.press("Meta+A");
      await page.keyboard.press("Backspace");
      await sleep(300);
    }
    // Time for B站 to save the now-empty composer, then the page again: what it puts back is what it kept.
    await sleep(4000);
    await page.goto(DYNAMIC_URL, { timeout: 30000 }).catch(() => {});
    await page.waitForSelector(DYNAMIC_TEXT, { state: "visible", timeout: 20000 }).catch(() => {});
    await sleep(2500);
    if (await empty() && !await pictures()) return true;
  }
  return false;
}

async function fillDynamic(page) {
  if (!D.images?.length || D.images.length > 9) throw Error("图文动态需要 1 至 9 张图片");
  await page.waitForSelector(DYNAMIC_TEXT, { state: "visible", timeout: 20000 });
  const existing = await page.evaluate(sel => document.querySelector(sel)?.innerText.replace(/[\s\u200b-\u200d\ufeff]+/g, ""), DYNAMIC_TEXT);
  if (existing || !await page.evaluate(imagesReady, 0)) throw Error("动态编辑器里已有草稿");
  const caption = [D.title, D.body].filter(Boolean).join("\n\n");
  let body = [caption, tags.map(t => "#" + t + "#").join(" ")].filter(Boolean).join("\n\n");
  filled = true;
  if (body) {
    try {
      await fillText(page, DYNAMIC_TEXT, body);
    } catch (error) {
      if (!tags.length || error.message !== "编辑器里回读的文字和稿子不一致") throw error;
      const actual = await page.evaluate(sel => document.querySelector(sel)?.innerText, DYNAMIC_TEXT);
      const normalize = value => value.replace(/#([^#\s]+)#/g, "#$1").replace(/[\s\u200b-\u200d\ufeff]/g, "");
      const note = plainTopicNote(caption, actual, tags, tags, normalize);
      if (!note) throw error;
      topicNote = note;
      body = actual;
    }
  }
  const PIC = COMPOSER + ' :is([title*="图片"],[aria-label*="图片"],.bili-dyn-publishing__tools__item.pic,.bili-dyn-publishing__tools__item--pic)';
  if (!await page.evaluate(sel => !!document.querySelector(sel), IMAGE_INPUT)) {
    const chooser = page.waitForFileChooser({ timeout: 10000 });
    await page.click(PIC, { label: "添加动态图片", timeout: 10000 });
    const fc = await chooser;
    await fc.setFiles(fc.isMultiple() ? D.images : [D.images[0]]);
    if (!fc.isMultiple()) throw Error("动态图片一次只能选一张");
    await wait(page, imagesReady, D.images.length, "动态编辑器里上传完成的图片数量和稿子不一致", 120000);
    return { body };
  }
  const multiple = await page.evaluate(sel => document.querySelector(sel)?.multiple, IMAGE_INPUT);
  const batches = multiple ? [D.images] : D.images.map(file => [file]);
  let count = 0;
  for (const files of batches) {
    await page.setInputFiles(IMAGE_INPUT, files);
    count += files.length;
    await wait(page, imagesReady, count, "动态编辑器里上传完成的图片数量和稿子不一致", 120000);
  }
  return { body };
}

let leftover = "";
const aside = () => leftover ? "（投稿页另有 " + leftover + " 个以前没提交的视频，没动）" : "";

async function publish() {
  if (!["images", "video"].includes(D.mode)) throw Error("无法识别 B 站稿件形式");
  if (D.visibility && D.visibility !== "public" && !D.dry) throw Error("哔哩哔哩暂不支持这条稿要求的可见范围");
  const owner = (await listTaskSpaces()).find(s => s.name === SPACE && s.ownership === "agentDelegatedToUser");
  if (owner && D.dry && D.space != null)
    return { state: "needs_user", handoff: true, message: "试运行的浏览器空间正在被人操作" };
  const task = owner ? await takeOverTaskSpace(owner.id) : await taskSpace(SPACE);
  const page = await task.newPage();
  let attempted = false;
  try {
    const target = video ? VIDEO_URL : DYNAMIC_URL;
    await page.goto(target, { timeout: 45000, waitUntil: "domcontentloaded" });
    const where = new URL(await page.url());
    if (where.hostname === "passport.bilibili.com" || /\/login\b/.test(where.pathname))
      return { state: "needs_user", message: "请先扫码登录哔哩哔哩" };
    if (where.origin !== new URL(target).origin) throw Error("没有打开哔哩哔哩的发布页");
    const submittedText = video ? await fillVideo(page) : await fillDynamic(page);

    const confirmTime = await nativeSchedule(page, "bili", D.nativeSchedule);
    if (D.nativeSchedule) await page.screenshot({ path: D.shot });
    const label = video ? "立即投稿" : "发布";
    const candidates = video ? 'button, .submit-add, .submit-btn, [role=button]' :
      COMPOSER + ' :is(button, [role=button], .bili-dyn-publishing__action__btn, .bili-dyn-publishing__action)';
    // Recheck the exact visible, enabled control. Mark only that element for the final click.
    await wait(page, ({ label, candidates }) => {
      const buttons = [...document.querySelectorAll(candidates)].filter(el => el.innerText.trim() === label &&
        el.getClientRects().length && !el.matches(':disabled,[aria-disabled=true]') && !/disabled|forbid/.test(el.className));
      if (buttons.length !== 1) return false;
      buttons[0].setAttribute("data-pubflow-bili-submit", "");
      return true;
    }, { label, candidates }, "没有找到可以点的「" + label + "」");
    if (video) await page.evaluate(() => document.querySelector("[data-pubflow-bili-submit]").scrollIntoView({ block: "center", behavior: "instant" }));
    await page.screenshot({ path: D.shot });
    if (D.dry) {
      const visibility = D.visibility && D.visibility !== "public" ? "。此可见范围暂不支持正式发布" : "";
      return { state: "done", message: "试运行完成，" + (video ? "视频已上传，停在「立即投稿」前" : "停在动态「发布」前") + topicNote + visibility + aside() };
    }
    await confirmTime();
    console.log("ONEFLOW_SUBMIT " + JSON.stringify({ at: Date.now(), topicNote, ...submittedText }));
    attempted = true;
    await page.click('[data-pubflow-bili-submit]:text-is("' + label + '")', { label });
    await wait(page, isVideo => {
      // A dynamic in the feed can contain the words “发布成功”. Only a receipt from the form counts.
      const receipts = document.querySelectorAll('[role=status], [role=alert], .bili-dyn-toast, .bili-toast, .b-toast-item, .bcc-message, [class*=toast i], .upload-success, .submit-success');
      const expected = isVideo ? /稿件投递成功|投稿成功/ : /动态发布成功|动态发送成功|发布成功/;
      return [...receipts].some(el => el.getClientRects().length && expected.test(el.innerText)) ||
        (isVideo && location.hostname === "member.bilibili.com" && /\/success\b/.test(location.pathname) && expected.test(document.body.innerText));
    }, video, "未看到成功回执", 60000);
    return { state: "submitted", message: "哔哩哔哩已提交" + topicNote + aside() };
  } catch (e) {
    await page.screenshot({ path: D.shot }).catch(() => {});
    if (attempted) return { state: "needs_user", message: "已尝试提交，请先去哔哩哔哩核对结果" };
    const loggedOut = await page.evaluate(() => location.hostname === "passport.bilibili.com" ||
      /请先登录|登录后即可投稿|登录后即可发布|扫码登录/.test(document.body.innerText)).catch(() => false);
    if (loggedOut) return { state: "needs_user", message: "请先扫码登录哔哩哔哩" };
    throw e;
  } finally {
    if (filled && !attempted && !video) leftInComposer = !(await clearDynamic(page).catch(() => false));
    await page.close().catch(() => {});
  }
}

try {
  const result = await publish();
  if (leftInComposer && result && typeof result.message === "string")
    result.message += "；动态框里还留着这次填的字，没能清干净，下次发图文动态前要先清掉";
  console.log(JSON.stringify(result));
}
catch (e) {
  const msg = String(e.message || e);
  const handoff = /permission prompt|now controls|TASK_SPACE_NAME_IN_USE/i.test(msg);
  console.error(msg.slice(0, 200));
  console.log(JSON.stringify(handoff ? { state: "needs_user", handoff: true, message: "哔哩哔哩的浏览器需要本人处理" }
    : { state: "failed", message: ("哔哩哔哩没发：" + msg).slice(0, 160) + topicNote }));
}
