// Shared by the publish scripts (inlined by worker.mjs where __FIND_TEXT__ appears).
// Finds a visible text node by its exact text anywhere on the page, including closed shadow roots and
// same-process iframes, through the DevTools DOM tree; returns the center of its element in viewport pixels,
// with the backend ids of the text and its nearest ancestors (for clickLands).
async function findTextBox(page, text, within) {
  const { root } = await page.cdp("DOM.getDocument", { depth: -1, pierce: true });
  const hits = [];
  const walk = (n, chain) => {
    if (n.nodeType === 3 && (n.nodeValue || "").trim() === text && chain.length && (!within || chain.some(e => e.nodeName === within))) hits.push({ node: n, chain });
    const next = n.nodeType === 1 ? [...chain, n] : chain;
    for (const c of n.children || []) walk(c, next);
    for (const c of n.shadowRoots || []) walk(c, next);
    if (n.contentDocument) walk(n.contentDocument, next);
  };
  walk(root, []);
  const boxes = [];
  for (const { node, chain } of hits) {
    const p = chain[chain.length - 1];
    try {
      const { model } = await page.cdp("DOM.getBoxModel", { nodeId: p.nodeId });
      const q = model.border;
      if (model.width > 0 && model.height > 0) {
        boxes.push({ x: (q[0] + q[2] + q[4] + q[6]) / 4, y: (q[1] + q[3] + q[5] + q[7]) / 4, w: model.width, h: model.height, tag: p.nodeName,
          ids: [node.backendNodeId, ...chain.slice(-5).map((e) => e.backendNodeId)] });
      }
    } catch { /* node without a box */ }
  }
  return boxes;
}

// True when a click at the box's center would land on the text or its own element, not on something over it.
async function clickLands(page, box) {
  try {
    // Elements with pointer-events: none (小红书 lays a transparent window layer over the page) do not take
    // clicks, so the hit test skips them as a real click would.
    const hit = await page.cdp("DOM.getNodeForLocation", { x: Math.round(box.x), y: Math.round(box.y), includeUserAgentShadowDOM: false });
    return box.ids.includes(hit.backendNodeId);
  } catch {
    return false;
  }
}

// Cover controls differ across creator centers. Only use a file input in the labelled cover card or
// its editor, never the video input or a generic page-level "确定". A changed editor preview proves
// the upload was used; a changed card with the editor closed proves it was applied.
async function uploadVideoCover(page, file, { host, label, otherLabel, entry }) {
  if (typeof file !== "string" || !file.startsWith("/")) return "封面不是本机绝对路径";
  const find = (action) => page.evaluate(({ host, label, otherLabel, entry, action }) => {
    const root = host ? document.querySelector(host)?.shadowRoot : document;
    if (!root) return null;
    const shown = (e) => {
      const r = e.getBoundingClientRect();
      return r.width > 0 && r.height > 0 && getComputedStyle(e).visibility !== "hidden";
    };
    const text = (e) => (e.innerText || e.textContent || "").replace(/\s/g, "");
    const items = "button,[role=button],a,label,div,span";
    const matching = (box, rx, sel = items) => {
      const found = [...box.querySelectorAll(sel)].filter((e) => shown(e) && rx.test(text(e)));
      return found.filter((e) => !found.some((f) => f !== e && e.contains(f)));
    };
    const fileInputs = (box) => [...box.querySelectorAll("input[type=file][accept]")]
      .filter((e) => !e.disabled && !e.multiple && /image|\.(jpg|jpeg|png)\b/i.test(e.accept) && !/video|\.(mp4|mov)\b/i.test(e.accept));
    const previews = (box) => [...box.querySelectorAll("img,canvas,div,span")].filter(shown).flatMap((e) => {
      const r = e.getBoundingClientRect();
      if (r.width < 40 || r.height < 40) return [];
      if (e.tagName === "IMG") return e.complete && e.naturalWidth ? [e.currentSrc || e.src] : [];
      if (e.tagName === "CANVAS") {
        try {
          const small = document.createElement("canvas");
          small.width = small.height = 8;
          small.getContext("2d").drawImage(e, 0, 0, 8, 8);
          return [small.toDataURL()];
        } catch { return []; }
      }
      const bg = getComputedStyle(e).backgroundImage;
      return /^url\(/.test(bg) ? [bg] : [];
    });

    // Resolve from the label again if the site re-renders this piece of the form.
    let card = root.querySelector("[data-pf-video-cover-card]");
    if (!card || action === "locate") {
      const headings = matching(root, new RegExp(label));
      if (headings.length !== 1) return null;
      const other = otherLabel && matching(root, new RegExp(otherLabel))[0];
      let box = headings[0];
      card = null;
      for (let i = 0; box && i < 5; i++, box = box.parentElement) {
        if (box.contains(other || null) || box.querySelector("[contenteditable=true], input[accept*=video]")) break;
        if (matching(box, new RegExp(entry)).length === 1 || fileInputs(box).length === 1) {
          card = box;
          break;
        }
        if (!card && previews(box).length) card = box;
      }
      if (!card) return null;
      root.querySelector("[data-pf-video-cover-card]")?.removeAttribute("data-pf-video-cover-card");
      card.setAttribute("data-pf-video-cover-card", "");
    }

    const confirm = /^(完成|确定|确认|保存|应用|确认裁剪)$/;
    const confirmSel = "button,[role=button],a";
    const uploads = /^(上传封面|上传图片|本地上传|自定义封面|从本地上传)$/;
    const boxes = [...root.querySelectorAll("[role=dialog],[aria-modal=true],[class*=modal],[class*=Modal],[class*=dialog],[class*=Dialog]")]
      .filter((e) => shown(e) && /封面|裁剪/.test(text(e)) && !e.contains(card) && (
        fileInputs(e).length || matching(e, uploads).length || matching(e, confirm, confirmSel).length
      ));
    const dialogs = boxes.filter((e) => !boxes.some((f) => f !== e && e.contains(f)));
    if (dialogs.length > 1) return { ambiguous: true };
    const dialog = dialogs[0];
    const inputs = fileInputs(dialog || card);
    const input = inputs.length === 1 ? inputs[0] : null;
    const button = (matches) => {
      if (matches.length !== 1 || matches[0].closest("[aria-disabled=true], :disabled")) return null;
      const native = matches[0].closest("button");
      return native?.form && native.type === "submit" ? null : matches[0];
    };
    const open = button(matching(card, new RegExp(entry)));
    const upload = dialog && button(matching(dialog, uploads));
    const save = dialog && button(matching(dialog, confirm, confirmSel));
    if (action === "open" && !dialog && open) { open.click(); return true; }
    if (action === "uploadTab" && upload) { upload.click(); return true; }
    if (action === "markInput" && input) {
      root.querySelector("[data-pf-video-cover-file]")?.removeAttribute("data-pf-video-cover-file");
      input.setAttribute("data-pf-video-cover-file", "");
      return true;
    }
    if (action === "save" && save) { save.click(); return true; }
    if (action === "scroll") { card.scrollIntoView({ block: "center" }); return true; }
    const t = (root.querySelector("body") || root).innerText || "";
    return {
      card: previews(card),
      editor: dialog ? previews(dialog) : [],
      dialog: !!dialog,
      file: !!input,
      upload: !!upload,
      save: !!save,
      busy: /上传中|处理中|保存中/.test(dialog?.innerText || ""),
      refused: /(封面.{0,8}(上传|保存|设置)|(上传|保存|设置).{0,4}封面)失败|(图片|封面).{0,8}(格式不支持|尺寸不符|过大)/.test(t),
    };
  }, { host, label, otherLabel, entry, action });

  let step = "没找到封面区域";
  try {
    const wait = async (predicate, ms) => {
      const deadline = Date.now() + ms;
      do {
        const state = await find("read");
        if (state?.refused) throw new Error("refused");
        if (state?.ambiguous) throw new Error("ambiguous");
        if (state && predicate(state)) return state;
        await page.waitForTimeout(400);
      } while (Date.now() < deadline);
      throw new Error("timeout");
    };
    const changed = (now, before) => now.some((p) => p && !before.includes(p));
    const before = await find("locate");
    if (!before || before.ambiguous || before.dialog) return step;
    if (before.refused) return "页面提示封面图片上传或保存失败";
    if (!before.file) {
      step = "没打开封面编辑框";
      if ((await find("open")) !== true) return step;
      const editor = await wait((s) => s.file || s.upload, 10000);
      if (!editor.file && (await find("uploadTab")) !== true) return "没找到封面的本地上传入口";
    }
    step = "没找到封面图片上传框";
    const initial = await wait((s) => s.file, 10000);
    if ((await find("markInput")) !== true) return step;
    step = "图片没上传成功，或裁剪预览没变";
    await page.setInputFiles("input[data-pf-video-cover-file]", [file]);
    const uploaded = await wait((s) => !s.busy && (s.dialog
      ? s.save && changed(s.editor, initial.editor)
      : changed(s.card, before.card)), 30000);
    if (uploaded.dialog) {
      step = "裁剪确认后主封面没变，或编辑框没关掉";
      if ((await find("save")) !== true) return step;
      await wait((s) => !s.dialog && changed(s.card, before.card), 20000);
    }
    return "";
  } catch (e) {
    return e?.message === "refused" ? "页面提示封面图片上传或保存失败"
      : e?.message === "ambiguous" ? "找到多个封面编辑框" : step;
  }
}
