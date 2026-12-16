// The page-side half of the check after a copy: is this page logged in, and as whom. The identity reading is the
// old publisher's (ops/mac-publisher/ego/login-check.mjs readCard) so OneFlow and the old publisher name an account
// the same way; it runs through agent-browser's `eval` instead of ego's page.evaluate. Reads only the logged-in
// account's own name, number and avatar.
enum IdentifyScript {
    static func source(platform: String) -> String {
        self.template.replacingOccurrences(of: "__PLATFORM__", with: platform)
    }

    private static let template = #"""
(async () => {
  const platform = "__PLATFORM__";
  const hosts = { xhs: "creator.xiaohongshu.com", dy: "creator.douyin.com", sph: "channels.weixin.qq.com", bili: "member.bilibili.com", x: "x.com", wx: "mp.weixin.qq.com" };
  const loginText = {
    xhs: /扫一扫登录|扫码登录|手机号登录|短信登录|验证码登录/,
    dy: /扫码登录|验证码登录|登录后/,
    sph: /扫码登录|微信扫码|登录视频号/,
    bili: /扫描二维码登录|密码登录|短信登录/,
    x: /Sign in to X|Log in to X|登录 X|Create account|创建账号/,
    wx: /使用账号登录|微信扫一扫，选择公众平台账号登录|立即注册/,
  }[platform];
  const box = {
    xhs: () => !!document.querySelector("input[type=file]"),
    dy: () => !!document.querySelector("input[type=file]"),
    sph: () => !!document.querySelector("wujie-app")?.shadowRoot?.querySelector("input[type=file]"),
    bili: () => !!document.querySelector("input[type=file]") || /投稿|上传视频/.test(document.body?.innerText?.slice(0, 3000) || ""),
    x: () => !!document.querySelector("[data-testid=tweetTextarea_0], [data-testid=SideNav_AccountSwitcher_Button]"),
    wx: () => /\/cgi-bin\/home|token=\d+/.test(location.href) && !!document.querySelector(".new-creation__menu-item, .weui-desktop-layout"),
  }[platform];
  const text = (document.body?.innerText || "").slice(0, 1500);
  const where = location.hostname + location.pathname;

  // B站's identity is the nav API, a JSON document Chrome shows in a <pre>.
  if (location.hostname === "api.bilibili.com") {
    try {
      const nav = JSON.parse(document.querySelector("pre")?.textContent ?? document.body.innerText);
      if (nav.code === -101 || (nav.code === 0 && nav.data?.isLogin === false)) return { state: "out", where };
      if (nav.code === 0 && nav.data?.isLogin === true)
        return { state: "in", where, name: nav.data.uname, number: String(nav.data.mid), photo: undefined };
    } catch {}
    return { state: "wait", where };
  }
  if (/(^|\.)passport\.bilibili\.com$/.test(location.hostname)) return { state: "out", where };
  if (platform === "x" && /^\/(i\/flow\/login|login|i\/flow\/signup)/.test(location.pathname)) return { state: "out", where };
  if (location.hostname === hosts[platform] && /\/login(\/|$)/i.test(location.pathname)) return { state: "out", where };
  if (location.hostname === hosts[platform] && loginText.test(text) && !box()) return { state: "out", where };
  if (location.hostname !== hosts[platform] || !box()) return { state: "wait", where };

  // From here: readCard of login-check.mjs (identity only).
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
  const cardText = card?.innerText || "";
  const numberLabel = { x: /(@[\w]{1,15})/, wx: /(?:原始ID|微信号)\s*[:：]?\s*([\w-]+)/, xhs: /小红书号\s*[:：]?\s*([\w.-]+)/, dy: /抖音号\s*[:：]?\s*([\w.-]+)/, sph: /(?:视频号(?:\s*ID)?|微信号)\s*[:：]\s*([\w@.-]+)/i }[platform];
  let name = card?.querySelector(nameSelector)?.innerText?.trim();
  let number = numberLabel && cardText.match(numberLabel)?.[1];
  let portrait;
  if (platform === "xhs") {
    const current = document.querySelector("#app")?.__vue_app__?.config?.globalProperties?.$store?.state?.Auth?.userInfo;
    if (current?.userName) { name = current.userName; number = current.redId; portrait = current.userAvatar; }
    else {
      try {
        const cached = JSON.parse(localStorage.getItem("USER_INFO_FOR_BIZ") || "{}");
        if (cached.userName && (!name || cached.userName === name)) { name = cached.userName; number ||= cached.redId; }
      } catch {}
    }
  } else if (platform === "x") {
    const lines = cardText.split("\n").map(t => t.trim()).filter(Boolean);
    name = lines.find(t => !t.startsWith("@")) || name;
    number = lines.find(t => /^@\w{1,15}$/.test(t))?.slice(1) || number?.replace(/^@/, "");
    const img = card?.querySelector("img");
    const imgAlt = img?.getAttribute("alt")?.trim();
    if (!name && imgAlt && !imgAlt.startsWith("@") && !/^(图像|图片|头像|Image|Avatar|Profile)$/i.test(imgAlt)) name = imgAlt;
    if ((!name || !number) && card) {
      const fk = Object.keys(card).find(k => k.startsWith("__reactFiber$"));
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
    portrait = img?.currentSrc || img?.src || portrait;
  } else if (platform === "wx") {
    const lines = cardText.split("\n").map(t => t.trim()).filter(Boolean);
    name = name || lines[0];
  } else if (platform === "dy") {
    const response = window.__prefetchUserInfo?.media;
    if (response) {
      const data = await Promise.race([
        Promise.resolve(response).then(r => r.clone().json()).catch(() => null),
        new Promise(resolve => setTimeout(resolve, 1500, null)),
      ]);
      const user = data?.status_code === 0 && data.user;
      if (user?.nickname) { name = user.nickname; number = user.unique_id || user.short_id || number; portrait = user.avatar_thumb?.url_list?.[0]; }
    }
  } else if (platform === "sph") {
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
    if (finder) { name = finder.nickname; number ||= finder.uniqId || finder.finderUsername; portrait = finder.headImgUrl; }
  }
  const out = { state: "in", where };
  if (typeof name === "string" && name.length <= 80 && !name.includes("\n")) out.name = name;
  if (number && /^[\w@.-]{1,100}$/.test(String(number))) out.number = String(number);
  if (typeof portrait === "string" && /^https?:\/\//.test(portrait)) out.photoURL = portrait.replace(/^http:/, "https:");
  return out;
})()
"""#
}
