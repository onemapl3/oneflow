#if targetEnvironment(macCatalyst)
import Foundation

/// The six web platforms the Mac publishes to, and the few things the app itself reads on their pages: whether an account is
/// logged in and who it is, and where the login code is. Carried over from the Node publisher's ego scripts
/// (ops/mac-publisher/ego/login-check.mjs, remote-login.mjs), run through agent-browser's eval. Filling a post is not here: the
/// model does that with the browser tool.
enum WebSite: String, CaseIterable, Codable, Sendable {
    case xhs, dy, sph, bili, x, wx

    var name: String {
        switch self {
        case .xhs: return "小红书"
        case .dy: return "抖音"
        case .sph: return "视频号"
        case .bili: return "哔哩哔哩"
        case .x: return "X"
        case .wx: return "公众号"
        }
    }

    /// Who scans the login code (nil: X, logged in in a window on this Mac).
    var scanApp: String? {
        switch self {
        case .xhs: return "小红书"
        case .dy: return "抖音"
        case .bili: return "哔哩哔哩"
        case .sph, .wx: return "微信"
        case .x: return nil
        }
    }

    /// A page only a logged-in account sees (the publish page where there is one).
    var checkURL: String {
        switch self {
        case .xhs: return "https://creator.xiaohongshu.com/publish/publish?source=official&from=tab_switch&target=image"
        case .dy: return "https://creator.douyin.com/creator-micro/content/upload?default-tab=3"
        case .sph: return "https://channels.weixin.qq.com/platform/post/create"
        case .bili: return "https://api.bilibili.com/x/web-interface/nav"
        case .x: return "https://x.com/compose/post"
        case .wx: return "https://mp.weixin.qq.com/"
        }
    }

    var homeURL: String {
        switch self {
        case .xhs: return "https://creator.xiaohongshu.com/new/home"
        case .dy: return "https://creator.douyin.com/creator-micro/home"
        case .sph: return "https://channels.weixin.qq.com/platform"
        case .bili: return "https://member.bilibili.com/platform/home"
        case .x: return "https://x.com/home"
        case .wx: return "https://mp.weixin.qq.com/"
        }
    }

    var loginURL: String {
        switch self {
        case .xhs: return "https://creator.xiaohongshu.com/login"
        case .dy: return "https://creator.douyin.com/"
        case .bili: return "https://passport.bilibili.com/login"
        case .sph: return "https://channels.weixin.qq.com/login.html"
        case .wx: return "https://mp.weixin.qq.com/"
        case .x: return "https://x.com/i/flow/login"
        }
    }

    /// Where a post starts: the model is told this page.
    var publishURL: (images: String, video: String, article: String?) {
        switch self {
        case .xhs: return ("https://creator.xiaohongshu.com/publish/publish?source=official&from=tab_switch&target=image",
                           "https://creator.xiaohongshu.com/publish/publish?source=official&from=tab_switch&target=video", nil)
        case .dy: return ("https://creator.douyin.com/creator-micro/content/upload?default-tab=3",
                          "https://creator.douyin.com/creator-micro/content/upload", nil)
        case .sph: return ("https://channels.weixin.qq.com/platform/post/create", "https://channels.weixin.qq.com/platform/post/create", nil)
        case .bili: return ("https://t.bilibili.com/", "https://member.bilibili.com/platform/upload/video/frame", nil)
        case .x: return ("https://x.com/compose/post", "https://x.com/compose/post", "https://x.com/compose/articles")
        case .wx: return ("https://mp.weixin.qq.com/", "https://mp.weixin.qq.com/", "https://mp.weixin.qq.com/")
        }
    }

    /// Cookie domains a login on this platform lives under (for logins found elsewhere on this Mac).
    var domains: [String] {
        switch self {
        case .xhs: return ["xiaohongshu.com"]
        case .dy: return ["douyin.com"]
        case .sph: return ["channels.weixin.qq.com", "weixin.qq.com"]
        case .bili: return ["bilibili.com"]
        case .x: return ["x.com", "twitter.com"]
        case .wx: return ["mp.weixin.qq.com"]
        }
    }

    // MARK: Pages the app reads

    /// What is on the current page: "out" (a login page), "box" (the logged-in page has loaded), or "wait".
    var pageStateScript: String {
        """
        (() => {
          const host = \(json(URL(string: checkURL)!.host!));
          if (location.hostname !== host) return location.hostname.endsWith(host.split('.').slice(-2).join('.')) ? 'wait' : 'other';
          if (/\\/login(?:\\/|$|\\.html)/i.test(location.pathname)) return 'out';
          const text = (document.body?.innerText || '').slice(0, 700);
          if (\(loginWords).test(text)) return 'out';
          return (\(boxTest))() ? 'box' : 'wait';
        })()
        """
    }

    private var loginWords: String {
        switch self {
        case .xhs: return "/扫一扫登录|扫码登录|手机号登录|短信登录|验证码登录/"
        case .dy: return "/扫码登录|验证码登录|登录后/"
        case .sph: return "/扫码登录|微信扫码|登录视频号/"
        case .bili: return "/$^/"
        case .x: return "/^(登录|注册|Sign in|Log in|Create account)|\\n(登录|Sign in|Log in)\\n/"
        case .wx: return "/使用账号登录|微信扫一扫，选择公众平台账号登录|立即注册/"
        }
    }

    private var boxTest: String {
        switch self {
        case .xhs, .dy: return "() => !!document.querySelector('input[type=file]')"
        case .sph: return "() => !!document.querySelector('wujie-app')?.shadowRoot?.querySelector('input[type=file]')"
        case .bili: return "() => true"
        case .x: return "() => !!document.querySelector('[data-testid=tweetTextarea_0], [data-testid=SideNav_AccountSwitcher_Button]')"
        case .wx: return "() => /\\/cgi-bin\\/home|token=\\d+/.test(location.href) && !!document.querySelector('.new-creation__menu-item, .weui-desktop-layout')"
        }
    }

    /// Who is logged in on the current page: {name, number, photo (JPEG base64)} as far as it shows, or {state: "out"}.
    var identityScript: String { "(\(Self.readCard))(\(json(rawValue)))" }

    /// The login page as it is now: {state: qr, image} (PNG base64) or {state: qr, clip: {x,y,width,height}} (CSS pixels of the
    /// viewport), confirm, refresh, check (logged in now), device (X: log in in the window), failed {message}, or loading.
    var loginScript: String { "(\(Self.loginRead))(\(json(rawValue)))" }

    private func json(_ s: String) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: [s]), as: UTF8.self).dropFirst().dropLast().description
    }

    private static let readCard = #"""
    async (platform) => {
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
        const nav = JSON.parse(document.querySelector("pre")?.textContent ?? document.body.innerText);
        if (nav.code === -101 || (nav.code === 0 && nav.data?.isLogin === false)) return { state: "out" };
        if (nav.code !== 0 || nav.data?.isLogin !== true || !nav.data.uname || !nav.data.mid) return {};
        name = nav.data.uname;
        number = nav.data.mid;
        if (typeof nav.data.face === "string") portrait = nav.data.face.replace(/^(?:http:)?\/\//, "https://");
      } else if (platform === "xhs") {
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
        const lines = text.split("\n").map((t) => t.trim()).filter(Boolean);
        name = name || lines[0];
        img = card?.querySelector("img.account_box-panel-head__thumb") || card?.querySelector("img") || img;
      } else if (platform === "dy") {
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
        let photo;
        try {
          photo = draw(img);
        } catch (tainted) {
          const copy = new Image();
          copy.crossOrigin = "anonymous";
          copy.src = img.currentSrc || img.src;
          const loaded = await Promise.race([copy.decode().then(() => true, () => false), new Promise(resolve => setTimeout(resolve, 2000, false))]);
          if (!loaded) throw tainted;
          photo = draw(copy);
        }
        if (photo.length < 43000) info.photo = photo;
      } catch {}
      return info;
    }
    """#

    private static let loginRead = #"""
    async (platform) => {
      const text = document.body?.innerText || "";
      const box = el => { const r = el.getBoundingClientRect(); return { x: r.left, y: r.top, width: r.width, height: r.height, vw: innerWidth, vh: innerHeight }; };
      const inView = r => r.x >= 0 && r.y >= 0 && r.x + r.width <= r.vw && r.y + r.height <= r.vh;
      if (/拖动.{0,10}(滑块|拼图)|请完成.{0,5}(安全验证|验证)|验证失败/.test(text)) return { state: "failed", message: "平台要求完成安全验证，请稍后再试" };
      if (platform === "x") {
        if (!["x.com", "twitter.com"].includes(location.hostname)) return { state: "loading" };
        if (/^\/home/.test(location.pathname) || document.querySelector('[data-testid="SideNav_AccountSwitcher_Button"]')) return { state: "check" };
        return { state: "device" };
      }
      if (platform === "sph" || platform === "wx") {
        const sph = platform === "sph";
        if (sph ? !/^\/login/.test(location.pathname) : /^\/cgi-bin\/(home|frame|appmsg)/.test(location.pathname)) return { state: "check" };
        if (/扫描成功|扫码成功|已扫码|请在.{0,12}(确认|选择)/.test(text)) return { state: "confirm" };
        if (/(二维码|扫码).{0,6}(失效|过期)|(失效|过期).{0,8}刷新/.test(text)) return { state: "refresh" };
        if (sph) {
          const frame = [...document.querySelectorAll('iframe[src*="open.weixin.qq.com/connect/qrconnect"]')]
            .find(f => { const r = f.getBoundingClientRect(); return r.width >= 150 && r.width <= 400 && Math.abs(r.width - r.height) <= 4; });
          if (!frame) return { state: "loading" };
          const b = box(frame);
          if (Math.round(b.width) === 208) Object.assign(b, { x: b.x + 21, width: 161, height: 161 });
          await new Promise(r => setTimeout(r, 600));
          return inView(b) ? { state: "qr", clip: b } : { state: "loading" };
        }
        const img = document.querySelector("img.login__type__container__scan__qrcode, img[src*='scanloginqrcode']");
        if (!img?.complete || !img.naturalWidth) return { state: "loading" };
        const b = box(img);
        return b.width >= 80 && Math.abs(b.width - b.height) <= 4 && inView(b) ? { state: "qr", clip: b } : { state: "loading" };
      }
      if (platform === "bili") {
        if (location.hostname !== "passport.bilibili.com") return { state: "check" };
        if (/登录成功/.test(text)) return { state: "check" };
        if (/二维码.{0,8}(失效|过期)|点击刷新二维码/.test(text)) return { state: "refresh" };
        if (/扫描成功|扫码成功|已扫码|请在.{0,16}确认登录/.test(text)) return { state: "confirm" };
        const codes = document.querySelectorAll('.login-scan-box :is(img,canvas), [class*="qrcode" i] :is(img,canvas,svg), :is(img,canvas,svg)[class*="qrcode" i], #qrcode :is(canvas,svg)');
        const visible = [...codes].filter(el => { const r = el.getBoundingClientRect();
          return r.width >= 100 && r.width <= 350 && Math.abs(r.width - r.height) <= 4 && (el.tagName === "CANVAS" || el.localName === "svg" || (el.complete && el.naturalWidth)); });
        if (visible.length !== 1) return { state: "loading" };
        const el = visible[0];
        if (el.src?.startsWith("data:image/png;base64,")) return { state: "qr", image: el.src.split(",")[1] };
        if (el.tagName === "CANVAS") { try { return { state: "qr", image: el.toDataURL("image/png").split(",")[1] }; } catch {} }
        const b = box(el);
        return inView(b) ? { state: "qr", clip: b } : { state: "loading" };
      }
      const xhs = platform === "xhs";
      if (/扫码成功|已扫码|请在.{0,12}确认登录/.test(text)) return { state: "confirm" };
      if (/(?:二维码|扫码).{0,6}(?:失效|过期)|(?:失效|过期).{0,6}刷新/.test(text)) {
        const refresh = xhs ? [...document.querySelectorAll("button")].find(b => b.innerText.trim() === "刷新")
          : document.querySelector("#douyin_login_comp_scan_code_qrcode_expired");
        if (refresh) refresh.click();
        return { state: refresh ? "loading" : "refresh" };
      }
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
        const toggle = [...document.images].find(i => i.parentElement?.querySelector('input[placeholder="手机号"]') &&
          Math.abs(i.getBoundingClientRect().width - 64) < 2);
        if (toggle) { toggle.click(); return { state: "loading" }; }
      }
      const dashboard = xhs ? /^\/(?:new|creator)\/(home|index)|^\/publish/ : /^\/creator-micro\/(home|content)/;
      if (dashboard.test(location.pathname) && !/短信登录|验证码登录|扫码登录|扫一扫登录/.test(text) &&
          /发布笔记|笔记管理|作品管理|内容管理|数据中心|发布作品|上传图文|上传视频/.test(text)) return { state: "check" };
      return { state: "loading" };
    }
    """#
}
#endif
