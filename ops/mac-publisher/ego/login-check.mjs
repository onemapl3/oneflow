const D = __DATA__;
const result = { accounts: {} };
const sites = {
  xhs: {
    name: "小红书", home: "https://creator.xiaohongshu.com/new/home",
    url: "https://creator.xiaohongshu.com/publish/publish?source=official&from=tab_switch&target=image",
    box: () => !!document.querySelector("input[type=file]"),
    login: /扫一扫登录|扫码登录|手机号登录|短信登录|验证码登录/,
  },
  dy: {
    name: "抖音", home: "https://creator.douyin.com/creator-micro/home",
    url: "https://creator.douyin.com/creator-micro/content/upload?default-tab=3",
    box: () => !!document.querySelector("input[type=file]"),
    login: /扫码登录|验证码登录|登录后/,
  },
  sph: {
    name: "视频号", home: "https://channels.weixin.qq.com/platform",
    url: "https://channels.weixin.qq.com/platform/post/create",
    box: () => !!document.querySelector("wujie-app")?.shadowRoot?.querySelector("input[type=file]"),
    login: /扫码|登录/,
  },
  bili: { name: "哔哩哔哩", url: "https://api.bilibili.com/x/web-interface/nav" },
  x: {
    name: "X", home: "https://x.com/home",
    url: "https://x.com/compose/post",
    box: () => !!document.querySelector("[data-testid=tweetTextarea_0], [data-testid=SideNav_AccountSwitcher_Button]"),
    login: /登录|注册|Sign in|Log in|Create account/,
  },
  wx: {
    name: "公众号", home: "https://mp.weixin.qq.com/",
    url: "https://mp.weixin.qq.com/",
    box: () => /\/cgi-bin\/home|token=\d+/.test(location.href) && !!document.querySelector(".new-creation__menu-item, .weui-desktop-layout"),
    login: /使用账号登录|微信扫一扫，选择公众平台账号登录|立即注册/,
  },
};
function stopReason(error) {
  const text = String(error);
  const kind = /A browser permission prompt for ([^\r\n]{1,80}) has appeared\./i.exec(text)?.[1];
  if (kind) return "permission_prompt:" + kind;
  if (/browser permission prompt/i.test(text)) return "permission_prompt";
  return /now controls this task space|EGO_TASK_SPACE_NAME_IN_USE/i.test(text) ? "browser_in_use" : null;
}
const pending = D.platform ? [D.platform] : Object.keys(sites);
const unknown = why => ({ state: "unknown", why });
function record(key, account) {
  result.accounts[key] = { ...account, checked: Date.now() / 1000 };
  if (account.state !== "unknown") result[key] = account.state === "in";
  console.log(JSON.stringify(result));
}

async function loginPage(page, site) {
  const u = new URL(await page.url());
  if (u.hostname !== new URL(site.url).hostname) return false;
  if (/\/login(?:\/|$)/i.test(u.pathname)) return true;
  const text = await page.evaluate(() => document.body.innerText.slice(0, 700));
  return site.login.test(text);
}

// Read the current user's own identity only. The three creator portals expose different
// account headers. Douyin also keeps the response used to render that header on the page.
async function readCard(platform) {
  const hosts = { xhs: "creator.xiaohongshu.com", dy: "creator.douyin.com", sph: "channels.weixin.qq.com", bili: "api.bilibili.com", x: "x.com", wx: "mp.weixin.qq.com" };
  if (location.hostname !== hosts[platform]) return {};
  const selectors = {
    bili: [],
    xhs: [".user-info:has(> img.user_avatar)", "header .user-info"],
    dy: ['[class*="account-info" i]', '[class*="creator-info" i]', 'header [class*="user" i]'],
    sph: [".avatar-and-nickname", ".account-info", '[class*="finder-info" i]', "header"],
    x: ["[data-testid=SideNav_AccountSwitcher_Button]"],
    wx: ['[class*="account" i]:has(img)', '[class*="user-info" i]', '[class*="nickname" i]'],
  };
  let card;
  for (const selector of selectors[platform]) {
    for (const root of [document, document.querySelector("wujie-app")?.shadowRoot].filter(Boolean)) {
      card = [...root.querySelectorAll(selector)].find(e => e.getBoundingClientRect().width &&
        !e.closest('li, [role="list"], [class*="user-list"], [class*="feed-item"]'));
      if (card) break;
    }
    if (card) break;
  }
  const nameSelector = '.name-box, .nickname, [class*="nickname" i], [class*="user-name" i], [class*="userName" i], [class*="account-name" i]';
  const text = card?.innerText || "";
  const numberLabel = { x: /(@[\w]{1,15})/, wx: /(?:原始ID|微信号)\s*[:：]?\s*([\w-]+)/, xhs: /小红书号\s*[:：]?\s*([\w.-]+)/, dy: /抖音号\s*[:：]?\s*([\w.-]+)/, sph: /(?:视频号(?:\s*ID)?|微信号)\s*[:：]\s*([\w@.-]+)/i }[platform];
  let name = card?.querySelector(nameSelector)?.innerText?.trim();
  let number = numberLabel && text.match(numberLabel)?.[1];
  let img = card?.querySelector('img[class*="avatar" i], [class*="avatar" i] img, img[alt*="头像"]');
  let portrait;
  if (platform === "bili") {
    // Chrome renders a JSON document in a pre. Read only the identity fields of this session.
    const nav = JSON.parse(document.querySelector("pre")?.textContent ?? document.body.innerText);
    if (nav.code === -101 || (nav.code === 0 && nav.data?.isLogin === false)) return { state: "out" };
    if (nav.code !== 0 || nav.data?.isLogin !== true || !nav.data.uname || !nav.data.mid) return {};
    name = nav.data.uname;
    number = nav.data.mid;
    if (typeof nav.data.face === "string") portrait = nav.data.face.replace(/^(?:http:)?\/\//, "https://");
  } else if (platform === "xhs") {
    // The logged-in header renders userName and userAvatar from Auth.userInfo.
    const app = document.querySelector("#app")?.__vue_app__;
    const current = app?.config?.globalProperties?.$store?.state?.Auth?.userInfo;
    if (current?.userName) {
      name = current.userName;
      number = current.redId;
      portrait = current.userAvatar;
    } else if (name && img) {
      try {
        const cached = JSON.parse(localStorage.getItem("USER_INFO_FOR_BIZ") || "{}");
        if (cached.userName === name && cached.userAvatar === img.getAttribute("src")) number ||= cached.redId;
      } catch {}
    }
  } else if (platform === "x") {
    // The account switcher at the foot of the side menu holds the name, the @handle and the avatar of the logged-in account.
    const lines = text.split("\n").map((t) => t.trim()).filter(Boolean);
    name = lines.find((t) => !t.startsWith("@")) || name;
    number = lines.find((t) => /^@\w{1,15}$/.test(t))?.slice(1) || number?.replace(/^@/, "");
    img = card?.querySelector("img") || img;
    const imgAlt = img?.getAttribute("alt")?.trim();
    if (!name && imgAlt && !imgAlt.startsWith("@") && !/^(图像|图片|头像|Image|Avatar|Profile)$/i.test(imgAlt)) name = imgAlt;
    if ((!name || !number) && card) {
      const fk = Object.keys(card).find((k) => k.startsWith("__reactFiber$"));
      for (let f = fk ? card[fk] : null, i = 0; f && i < 25; f = f.return, i++) {
        const p = f.memoizedProps;
        const u = p?.user || p?.currentUser || p?.account || p?.accountUser;
        if (u && typeof u.screen_name === "string") {
          if (!name && typeof u.name === "string" && u.name.trim()) name = u.name.trim();
          if (!number && /^\w{1,15}$/.test(u.screen_name)) number = u.screen_name;
          if (name && number) break;
        }
      }
    }
    number ||= document.querySelector("[data-testid=AppTabBar_Profile_Link]")?.getAttribute("href")?.match(/^\/(\w{1,15})$/)?.[1];
  } else if (platform === "wx") {
    // The 公众号 name is shown beside its avatar at the top of the home page and at the foot of the side menu.
    const lines = text.split("\n").map((t) => t.trim()).filter(Boolean);
    name = name || lines[0];
    img = card?.querySelector("img.account_box-panel-head__thumb") || card?.querySelector("img") || img;
  } else if (platform === "dy") {
    // This is the creator page's already-requested self profile, not a user lookup by nickname.
    const response = window.__prefetchUserInfo?.media;
    if (response) {
      const data = await Promise.race([
        Promise.resolve(response).then(r => r.clone().json()).catch(() => null),
        new Promise(resolve => setTimeout(resolve, 1500, null)),
      ]);
      const user = data?.status_code === 0 && data.user;
      if (user?.nickname) {
        name = user.nickname;
        number = user.unique_id || user.short_id || number;
        portrait = user.avatar_thumb?.url_list?.[0];
      }
    }
  } else {
    let finder;
    for (let e = card; e && !finder; e = e.parentElement) {
      const f = e.__vue__?.postStore?.finder || e.__vue__?.finder;
      if (f?.nickname) finder = f;
    }
    if (!finder) {
      for (const e of document.querySelector("wujie-app")?.shadowRoot?.querySelectorAll("*") || []) {
        const f = e.__vue__?.postStore?.finder || e.__vue__?.finder;
        if (f?.nickname) { finder = f; break; }
      }
    }
    if (finder) {
      name = finder.nickname;
      // uniqId is the 视频号 ID shown on the profile; finderUsername is a long internal id.
      number ||= finder.uniqId || finder.finderUsername;
      portrait = finder.headImgUrl;
    }
  }
  const info = {};
  if (typeof name === "string" && name.length <= 80 && !name.includes("\n")) info.name = name;
  if (number && /^[\w@.-]{1,100}$/.test(String(number))) info.number = String(number);
  if (portrait && img?.src !== portrait) {
    img = [...document.images].find(i => i.src === portrait);
    if (!img && /^https:\/\//.test(portrait)) {
      img = new Image();
      img.crossOrigin = "anonymous";
      img.referrerPolicy = "no-referrer";
      img.src = portrait;
      await Promise.race([img.decode().catch(() => {}), new Promise(resolve => setTimeout(resolve, 1200))]);
    }
  }
  if (!img?.complete || !img.naturalWidth) return info;
  const draw = (source) => {
    const canvas = document.createElement("canvas");
    const scale = Math.min(1, 96 / Math.max(source.naturalWidth, source.naturalHeight));
    canvas.width = Math.max(1, Math.round(source.naturalWidth * scale));
    canvas.height = Math.max(1, Math.round(source.naturalHeight * scale));
    canvas.getContext("2d").drawImage(source, 0, 0, canvas.width, canvas.height);
    return canvas.toDataURL("image/jpeg", 0.78).split(",")[1];
  };
  try {
    try {
      info.photo = draw(img);
    } catch (tainted) {
      const copy = new Image();
      copy.crossOrigin = "anonymous";
      copy.src = img.currentSrc || img.src;
      const loaded = await Promise.race([copy.decode().then(() => true, () => false), new Promise(resolve => setTimeout(resolve, 2000, false))]);
      if (!loaded) throw tainted;
      info.photo = draw(copy);
    }
  } catch {
    // Some avatar CDNs disallow canvas readback. Crop just the visible portrait.
    const r = img.getBoundingClientRect();
    const root = img.getRootNode();
    if (r.width >= 12 && r.height >= 12 && r.x >= 0 && r.y >= 0 && r.right <= innerWidth && r.bottom <= innerHeight &&
        root.elementFromPoint?.(r.x + r.width / 2, r.y + r.height / 2) === img)
      info.clip = { x: r.x + scrollX, y: r.y + scrollY, width: r.width, height: r.height,
        scale: Math.min(1, 96 / (devicePixelRatio * Math.max(r.width, r.height))) };
  }
  return info;
}

async function identify(page, platform) {
  const info = await page.evaluate(readCard, platform).catch(() => ({})) || {};
  if (info.clip && !info.photo) {
    info.photo = (await page.cdp("Page.captureScreenshot", { format: "jpeg", quality: 75, clip: info.clip }).catch(() => ({}))).data;
  }
  delete info.clip;
  if (typeof info.photo !== "string" || info.photo.length * 3 / 4 - (info.photo.match(/=+$/)?.[0].length || 0) > 32768) delete info.photo;
  return info;
}

async function check(page, key) {
  const site = sites[key];
  await page.goto(site.url, { timeout: 30000, waitUntil: "domcontentloaded" });
  if (key === "bili") {
    const info = await identify(page, key);
    if (info.state === "out") return info;
    return info.name && info.number ? { ...info, state: "in" } : unknown("哔哩哔哩没有返回当前账号资料");
  }
  if (await loginPage(page, site)) return { state: "out" };
  const box = await page.waitForFunction(site.box, undefined, { timeout: 9000 }).then(() => true, () => false);
  if (await loginPage(page, site)) return { state: "out" };
  if (!box || new URL(await page.url()).hostname !== new URL(site.url).hostname)
    return unknown(site.name + "页面上没找到登录信息");
  let info = await identify(page, key);
  if (!info.name || !info.number || !info.photo) {
    try {
      await page.goto(site.home, { timeout: 10000, waitUntil: "domcontentloaded" });
      if (await loginPage(page, site)) return { state: "out" };
      await page.waitForFunction(() => !!document.querySelector('[class*="nick" i], [class*="avatar" i], [class*="user-info" i], wujie-app'), undefined, { timeout: 2500 }).catch(() => {});
      const home = await identify(page, key);
      const changed = ["name", "number"].some(field => info[field] && home[field] && info[field] !== home[field]);
      info = changed ? home : { ...info, ...home };
    } catch (e) {
      if (stopReason(e)) throw e;
    }
  }
  if (!info.name && !info.number) return unknown(site.name + "已登录，但没读到账号资料");
  return { ...info, state: "in", name: info.name || info.number };
}

try {
  const name = D.space || "pubflow 发布";
  const entry = typeof listTaskSpaces === "function" && (await listTaskSpaces()).find(s => s.name === name);
  if (D.profileId && entry?.profileId !== D.profileId) throw Error("账号资料与空间不符");
  let task;
  if (entry?.ownership === "agentDelegatedToUser") {
    console.log(JSON.stringify({ attention: "browser_in_use" }));
    if (D.stopOnHandoff) { result.attention = "browser_in_use"; throw Error("browser_in_use"); }
    try {
      task = await takeOverTaskSpace(entry.id);
    } catch (error) {
      result.attention = stopReason(error) || "browser_in_use";
      throw error;
    }
  } else {
    // ego only takes profileId when it creates the space; an existing one was matched to it above.
    task = await taskSpace(name, D.profileId && !entry ? { profileId: D.profileId } : undefined);
  }
  // Ego labels are never recycled. The remaining page can be p16 even when it is the only one.
  const page = D.page ? task.page(D.page) : (await task.pages())[0] ?? await task.newPage();
  for (const key of pending) {
    try { record(key, await check(page, key)); }
    catch (error) {
      if (stopReason(error)) throw error;
      record(key, unknown(/timeout|timed.out|deadline/i.test(String(error)) ? sites[key].name + "页面没能及时打开" : sites[key].name + "页面打不开"));
    }
  }
} catch (error) {
  const reason = stopReason(error);
  if (reason) result.attention = reason;
  else console.error("打开账号检查页失败", String(error).slice(0, 220));
}
for (const key of pending) {
  if (!result.accounts[key]) record(key, unknown(result.attention ? "浏览器暂时无法操作" : "浏览器没有打开检查页"));
}
console.log(JSON.stringify(result));
