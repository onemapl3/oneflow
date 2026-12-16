// One short observation of the login page. Only the login method switch or an expired
// code's refresh is actionable. The worker closes this session's own tab on every exit.
const D = __DATA__;
if (D.profileId && !(await listTaskSpaces()).some(s => s.name === D.space && s.profileId === D.profileId))
  throw Error("账号资料与空间不符");
// The space was checked against the profile above; ego refuses profileId for a space that exists.
const task = await taskSpace(D.space);
const page = D.page ? task.page(D.page) : await task.newPage();
const url = { xhs: "https://creator.xiaohongshu.com/login", dy: "https://creator.douyin.com/",
  bili: "https://passport.bilibili.com/login", sph: "https://channels.weixin.qq.com/login.html",
  wx: "https://mp.weixin.qq.com/", x: "https://x.com/i/flow/login" }[D.platform];
const reply = value => console.log(JSON.stringify({ page: page.label, ...value }));

// Only the code itself, never the whole login screen, at twice the size so the phone shows it sharp.
async function shoot(r) {
  if (!r || r.left < 0 || r.top < 0 || r.right > r.vw || r.bottom > r.vh) return { state: "loading" };
  const { data } = await page.cdp("Page.captureScreenshot", { format: "png",
    clip: { x: r.left + r.sx, y: r.top + r.sy, width: r.width, height: r.height, scale: 2 } });
  return { state: "qr", image: data };
}

async function weChatLogin(where) {
  const sph = D.platform === "sph";
  if (where.protocol !== "https:" || where.hostname !== new URL(url).hostname) throw Error("unexpected site");
  if (sph ? !/^\/login/.test(where.pathname) : /^\/cgi-bin\/(home|frame|appmsg)/.test(where.pathname)) return { state: "check" };
  const result = await page.evaluate(sph => {
    const text = document.body.innerText;
    if (/请完成.{0,5}(安全验证|验证)|拖动.{0,10}(滑块|拼图)/.test(text)) return { state: "failed", message: "平台要求完成安全验证，请稍后再试" };
    if (/扫描成功|扫码成功|已扫码|请在.{0,12}(确认|选择)/.test(text)) return { state: "confirm" };
    if (/(二维码|扫码).{0,6}(失效|过期)|(失效|过期).{0,8}刷新/.test(text)) return { state: "refresh" };
    const box = el => {
      const r = el.getBoundingClientRect();
      return { left: r.left, top: r.top, right: r.right, bottom: r.bottom, width: r.width, height: r.height,
        sx: scrollX, sy: scrollY, vw: innerWidth, vh: innerHeight };
    };
    if (sph) {
      const frame = [...document.querySelectorAll('iframe[src*="open.weixin.qq.com/connect/qrconnect"]')]
        .find(f => { const r = f.getBoundingClientRect(); return r.width >= 150 && r.width <= 400 && Math.abs(r.width - r.height) <= 4; });
      if (!frame) return { state: "loading" };
      // WeChat's frame puts its white code card in the top 160 of its 208 and a dark caption under it: only the card.
      const b = box(frame);
      if (Math.round(b.width) === 208) Object.assign(b, { left: b.left + 21, width: 161, right: b.left + 182, height: 161, bottom: b.top + 161 });
      return { clip: b };
    }
    const img = document.querySelector("img.login__type__container__scan__qrcode, img[src*='scanloginqrcode']");
    if (!img?.complete || !img.naturalWidth) return { state: "loading" };
    const r = img.getBoundingClientRect();
    return r.width >= 80 && Math.abs(r.width - r.height) <= 4 ? { clip: box(img) } : { state: "loading" };
  }, sph);
  if (!result.clip) return result;
  // WeChat's frame paints its code a moment after it is placed.
  if (sph) await new Promise(r => setTimeout(r, 600));
  return shoot(result.clip);
}

async function xLogin(where) {
  if (where.protocol !== "https:" || !["x.com", "twitter.com"].includes(where.hostname)) throw Error("unexpected site");
  if (/^\/home/.test(where.pathname)) return { state: "check" };
  // Every step of its login (name, password, code, check) stays under these paths.
  if (/^\/(i\/flow|i\/jf|login|account)\b/.test(where.pathname)) return { state: "device" };
  return page.evaluate(() => {
    const text = document.body.innerText;
    if (/(电子邮箱|手机号码|用户名|email|username|phone)/i.test(text) || document.querySelector('input[autocomplete="username"]'))
      return { state: "device" };
    if (document.querySelector('[data-testid="SideNav_AccountSwitcher_Button"]')) return { state: "check" };
    return { state: "loading" };
  });
}

async function biliLogin(where) {
  // Passport redirects after mobile confirmation. The worker rechecks nav in this tab before reporting success.
  if (where.protocol !== "https:" || !["passport.bilibili.com", "www.bilibili.com", "member.bilibili.com"].includes(where.hostname))
    throw Error("unexpected site");
  if (where.hostname !== "passport.bilibili.com") return { state: "check" };
  const result = await page.evaluate(() => {
    const body = document.body.innerText;
    if (/请完成.{0,5}(安全验证|验证)|拖动.{0,10}(滑块|拼图)/.test(body))
      return { state: "failed", message: "哔哩哔哩要求完成安全验证，请稍后再试" };
    if (/登录成功/.test(body)) return { state: "check" };
    if (/二维码.{0,8}(失效|过期)|点击刷新二维码/.test(body)) return { state: "refresh" };
    if (/扫描成功|扫码成功|已扫码|请在.{0,16}确认登录/.test(body)) return { state: "confirm" };
    const codes = document.querySelectorAll(
      '.login-scan-box :is(img,canvas), [class*="qrcode" i] :is(img,canvas,svg), :is(img,canvas,svg)[class*="qrcode" i], #qrcode :is(canvas,svg)');
    const visible = [...codes].filter(el => {
      const r = el.getBoundingClientRect();
      return r.width >= 100 && r.width <= 350 && Math.abs(r.width - r.height) <= 4 &&
        (el.tagName === "CANVAS" || el.localName === "svg" || (el.complete && el.naturalWidth));
    });
    if (visible.length !== 1) return { state: "loading" };
    const el = visible[0];
    if (el.src?.startsWith("data:image/png;base64,")) return { state: "qr", image: el.src.split(",")[1] };
    if (el.tagName === "CANVAS") {
      try { return { state: "qr", image: el.toDataURL("image/png").split(",")[1] }; } catch {}
    }
    // A remote image may disallow canvas readback. Return just its visible QR, never the entire login screen.
    const r = el.getBoundingClientRect();
    if (r.left < 0 || r.top < 0 || r.right > innerWidth || r.bottom > innerHeight) return { state: "loading" };
    return { clip: { x: r.left + scrollX, y: r.top + scrollY, width: r.width, height: r.height, scale: 1 } };
  });
  if (!result.clip) return result;
  const { data } = await page.cdp("Page.captureScreenshot", { format: "png", clip: result.clip });
  return { state: "qr", image: data };
}
try {
  if (D.action === "close") {
    await page.close();
    reply({ state: "closed" });
  } else if (!D.page) {
    // Return the tab label before doing any navigation, so cancellation can always close it.
    reply({ state: "open" });
  } else if (D.platform === "bili") {
    if (D.action === "navigate") await page.goto(url, { waitUntil: "domcontentloaded", timeout: 30000 });
    reply(await biliLogin(new URL(await page.url())));
  } else if (["sph", "wx", "x"].includes(D.platform)) {
    if (D.action === "navigate") await page.goto(url, { waitUntil: "domcontentloaded", timeout: 30000 });
    const where = new URL(await page.url());
    reply(await (D.platform === "x" ? xLogin : weChatLogin)(where));
  } else {
    if (D.action === "navigate") await page.goto(url, { waitUntil: "domcontentloaded", timeout: 30000 });
    const where = new URL(await page.url());
    if (where.hostname !== new URL(url).hostname) throw Error("unexpected site");
    const result = await page.evaluate(platform => {
      const xhs = platform === "xhs";
      const text = document.body.innerText;
      if (/拖动.{0,10}(滑块|拼图)|请完成.{0,5}(安全验证|验证)|验证失败/.test(text))
        return { state: "failed", message: "平台要求完成安全验证，请稍后再试" };
      if (/扫码成功|已扫码|请在.{0,12}确认登录/.test(text))
        return { state: "confirm" };
      if (/(?:二维码|扫码).{0,6}(?:失效|过期)|(?:失效|过期).{0,6}刷新/.test(text)) {
        const refresh = xhs
          ? [...document.querySelectorAll("button")].find(b => b.innerText.trim() === "刷新")
          : document.querySelector("#douyin_login_comp_scan_code_qrcode_expired");
        if (refresh) refresh.click();
        return { state: refresh ? "loading" : "refresh" };
      }
      // Both creator sites render the code as a PNG in the login form. Exclude logos,
      // decorative images and small icons that switch between login methods.
      const images = xhs ? document.images : document.querySelectorAll("#douyin_login_comp_scan_code_qrcode img");
      for (const img of images) {
        if (!img.complete || !img.src.startsWith("data:image/png;base64,")) continue;
        const r = img.getBoundingClientRect();
        if (r.width < 100 || r.width > 350 || Math.abs(r.width - r.height) > 3) continue;
        let card = img.parentElement;
        for (let depth = 0; depth < 5 && card && card !== document.body; depth++, card = card.parentElement) {
          if ((xhs ? /APP扫一扫登录/ : /如何扫码|扫码登录/).test(card.innerText) && !card.innerText.includes("AI 工坊"))
            return { state: "qr", image: img.src.slice("data:image/png;base64,".length) };
        }
      }
      if (xhs && text.includes("短信登录") && document.querySelector('input[placeholder="手机号"]')) {
        // The 64px corner switch is the login form's direct child, next to its SMS panel.
        const toggle = [...document.images].find(i => i.parentElement?.querySelector('input[placeholder="手机号"]') &&
          Math.abs(i.getBoundingClientRect().width - 64) < 2);
        if (toggle) {
          toggle.click();
          return { state: "loading" };
        }
      }
      const dashboard = xhs ? /^\/(?:new|creator)\/(home|index)/ : /^\/creator-micro\/(home|content)/;
      if (dashboard.test(location.pathname) && !/短信登录|验证码登录|扫码登录|扫一扫登录/.test(text) &&
          /发布笔记|笔记管理|作品管理|内容管理|数据中心|发布作品/.test(text))
        return { state: "check" };
      return { state: "loading" };
    }, D.platform);
    reply(result);
  }
} catch (error) {
  console.error(String(error));
  const occupied = /now controls|TASK_SPACE_NAME_IN_USE/i.test(String(error));
  reply({ state: "failed", attention: occupied ? "browser_in_use" : null, message: "登录页没能打开，请再试一次" });
}
