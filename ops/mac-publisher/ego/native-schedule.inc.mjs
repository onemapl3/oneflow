// Set the visible publisher form and read back the value committed by its date picker.
// Returns a last check to run before submission. A stale time must never become an immediate post.
async function nativeSchedule(page, site, stamp) {
  if (!stamp) return async () => {};
  const at = Date.parse(stamp);
  const minuteMs = Math.floor(at / 60000) * 60000;
  const requireFuture = () => {
    if (!Number.isFinite(minuteMs) || minuteMs <= Date.now()) throw Error("定时时间已过或无法识别，没提交");
  };
  requireFuture();
  const local = await page.evaluate(ms => {
    const d = new Date(ms), pad = n => String(n).padStart(2, "0");
    const year = d.getFullYear(), month = d.getMonth() + 1, day = d.getDate(), hour = d.getHours(), minute = d.getMinutes();
    return { year, month, day, hour, minute, text: year + "-" + pad(month) + "-" + pad(day) + " " + pad(hour) + ":" + pad(minute) };
  }, at);
  let check;
  if (site === "xhs" || site === "dy") {
    const xhs = site === "xhs";
    const ahead = minuteMs - Date.now();
    if (!xhs && (ahead < 2 * 3600000 || ahead > 14 * 86400000))
      throw Error("抖音只支持 2 小时后至 14 天内的定时，没提交");
    const toggle = isNote => {
      if (isNote) {
        const card = [...document.querySelectorAll(".custom-switch-card")].find(e => e.querySelector(".has-tips")?.textContent.trim() === "定时发布");
        if (!card?.querySelector('input')?.checked) card?.querySelector(".d-switch")?.click();
      } else {
        const label = [...document.querySelectorAll("label")].find(e => e.innerText.trim() === "定时发布");
        if (label?.dataset.checked !== "true") label?.click();
      }
    };
    await page.evaluate(toggle, xhs);
    const sel = xhs ? ".d-datepicker-content input.d-text" : 'input[placeholder="日期和时间"]';
    await page.waitForSelector(sel, { timeout: 4000 });
    await page.fill(sel, local.text);
    await page.press(sel, "Enter");
    await page.evaluate(s => { document.querySelector(s)?.blur(); }, sel);
    check = () => page.evaluate(({ xhs, sel, value }) => {
      const e = document.querySelector(sel);
      const on = xhs ? [...document.querySelectorAll(".custom-switch-card")].some(c => c.innerText.trim().startsWith("定时发布") && c.querySelector("input")?.checked)
        : [...document.querySelectorAll("label")].some(l => l.innerText.trim() === "定时发布" && l.dataset.checked === "true");
      return on && e?.value === value && e.getAttribute("value") === value;
    }, { xhs, sel, value: local.text });
  } else if (site === "sph") {
    await page.evaluate(() => {
      const root = document.querySelector("wujie-app")?.shadowRoot;
      const option = [...root.querySelectorAll(".post-time-wrap label")].find(e => e.innerText.trim() === "定时");
      if (!option?.querySelector("input")?.checked) option?.click();
    });
    await page.waitForSelector('input[placeholder="请选择发表时间"]', { timeout: 4000 });
    await page.evaluate(ms => {
      const p = document.querySelector("wujie-app").shadowRoot.querySelector(".post-time-wrap dl").__vue__;
      if (p?.$options.name === "mp-date-picker" && ms >= p.minTime && ms <= p.maxTime) p.$emit("input", ms);
    }, minuteMs);
    check = () => page.evaluate(({ ms, value }) => {
      const root = document.querySelector("wujie-app").shadowRoot;
      const vm = root.querySelector(".post-time-wrap")?.__vue__;
      return vm?.isChecked === 1 && vm.time === ms && !vm.errMsg &&
        [ms, ms / 1000].includes(Number(vm.postStore.effectiveTime)) && root.querySelector('input[placeholder="请选择发表时间"]')?.value === value;
    }, { ms: minuteMs, value: local.text });
  } else if (site === "bili") {
    await page.click(".time-container .switch-container:not(.switch-container-active)", { label: "启用投稿定时" });
    await page.waitForSelector(".d-time-container");
    await page.evaluate(ms => {
      const vm = document.querySelector(".d-time-container").__vue__;
      if (!vm.disabled && new Date(ms).getMinutes() % vm.minuteStep === 0) vm.selectDay(ms / 1000, true);
    }, minuteMs);
    check = () => page.evaluate(ms =>
      !!document.querySelector(".time-container .switch-container-active") &&
      document.querySelector(".d-time-container")?.__vue__?.time === ms / 1000 &&
      document.querySelector(".time-container")?.__vue__?.dtime === ms / 1000, minuteMs);
  } else if (site === "x") {
    await page.click("[data-testid=scheduleOption]", { label: "打开帖子预排期" });
    await page.waitForSelector("[data-testid=scheduledConfirmationPrimaryAction]");
    const fields = await page.evaluate(() => [...document.querySelectorAll('select[aria-labelledby]')].filter(e => e.getClientRects().length)
      .map(e => ({ id: e.getAttribute("aria-labelledby"), label: document.getElementById(e.getAttribute("aria-labelledby"))?.textContent.trim() })));
    for (const [name, pattern] of [["year", /^(年|Year)$/i], ["month", /^(月|Month)$/i], ["day", /^(日|Day)$/i],
      ["hour", /^(时|Hour)$/i], ["minute", /^(分|Minute)$/i]]) {
      const field = fields.find(f => pattern.test(f.label));
      if (fields.length !== 5 || !field || !/^[\w-]+$/.test(field.id)) throw Error("无法确认 X 的日期和时间格式");
      await page.selectOption('select[aria-labelledby="' + field.id + '"]', String(local[name]));
    }
    const actual = await page.evaluate(() => [...document.querySelectorAll('select[aria-labelledby]')].filter(e => e.getClientRects().length).map(e => Number(e.value)));
    if (actual.join() !== [local.month, local.day, local.year, local.hour, local.minute].join()) throw Error("X 预排期时间没有选中");
    await page.click("[data-testid=scheduledConfirmationPrimaryAction]", { label: "确认选择的时间" });
    check = () => page.evaluate(({ year, month, day, hour, minute }) => {
      const button = [...document.querySelectorAll('[data-testid=tweetButton]')].find(b => b.getClientRects().length);
      const indicator = (button?.closest('[role=dialog]') || document).querySelector('[data-testid=scheduledTweetIndicator]');
      const text = indicator?.innerText.replace(/\s/g, '') || '';
      const time = (hour < 12 ? "上午" : "下午") + (hour % 12 || 12) + ":" + String(minute).padStart(2, "0");
      const en = new Date(year, month - 1, day, hour, minute);
      const enTime = en.toLocaleTimeString('en-US', {hour: 'numeric', minute: '2-digit'}).replace(/\s/g, '');
      const enDay = en.toLocaleDateString('en-US', {month:'short', day:'numeric', year:'numeric'}).replace(/\s/g, '');
      const matches = (text.includes(year + '年' + month + '月' + day + '日') && text.includes(time)) ||
        (text.includes(enDay) && text.toUpperCase().includes(enTime));
      return matches && /^(安排表|预排期|排期|安排|Schedule)$/i.test(button?.innerText.trim()) && !button.disabled;
    }, local);
  } else throw Error("这类作品没有可用的平台定时");
  const confirm = async () => {
    requireFuture();
    if (!await check()) throw Error("平台没有确认定时到 " + local.text + "，没提交");
  };
  await confirm();
  console.log("平台定时已回读 " + site + " " + local.text);
  return confirm;
}
