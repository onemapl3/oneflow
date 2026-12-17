#if targetEnvironment(macCatalyst)
import Foundation

/// The 小红书 fixed steps' reads for 「创建合集」 and the place (see `XhsWeb.Page`).
extension XhsWeb.Page {
    /// 「创建合集」 (opened when a click lands on 加入合集 instead): "none", "present" (its one 取消 marked), or "unclear".
    static let collection = script(#"""
    const shown = (e) => { const b = e.getBoundingClientRect(), s = getComputedStyle(e);
      return b.width > 0 && b.height > 0 && s.visibility !== "hidden" && s.display !== "none"; };
    const boxes = [...document.querySelectorAll("[class*=modal], [role=dialog]")]
      .filter((e) => shown(e) && /创建合集/.test(e.innerText || "") && /合集名称/.test(e.innerText || ""));
    if (!boxes.length) return JSON.stringify({ state: "none" });
    const box = boxes.find((b) => !boxes.some((o) => o !== b && b.contains(o)));
    const cancel = [...box.querySelectorAll("button, [role=button]")].filter((b) => shown(b) && (b.innerText || "").trim() === "取消");
    if (cancel.length !== 1) return JSON.stringify({ state: "unclear" });
    mark(cancel[0], "collection-cancel");
    return JSON.stringify({ state: "present" });
    """#)

    /// 添加地点 under 内容设置, brought to the middle and marked; its text, and whether a click at its middle lands on it.
    static let placeBox = script(#"""
    const b = [...document.querySelectorAll(".address-card-select")].find((e) => e.getBoundingClientRect().width > 0)
      || [...document.querySelectorAll(".d-select-wrapper")].find((e) => /添加地点/.test(e.innerText || ""));
    if (!b) return JSON.stringify({ found: false });
    b.scrollIntoView({ block: "center" });
    mark(b, "place");
    return JSON.stringify({ found: true, text: (b.innerText || "").trim(), lands: center(b).lands });
    """#)

    /// The focus in the place's own search box (`ok`), or anywhere in the control (`inBox`).
    static let placeFocus = script(#"""
    const a = document.activeElement;
    const inBox = !!a && a.tagName === "INPUT" && !!a.closest(".address-card-select");
    if (inBox) mark(a, "place-input");
    return JSON.stringify({ inBox, ok: inBox && !a.closest(".tiptap") && !/标题/.test(a.placeholder || "") });
    """#)

    /// The address box after choosing a place, or while the search list is open.
    static let placeShown = script(#"""
    const b = [...document.querySelectorAll(".address-card-select")].find((e) => e.getBoundingClientRect().width > 0)
      || [...document.querySelectorAll(".d-select-wrapper")].find((e) => /添加地点/.test(e.innerText || ""));
    return JSON.stringify({ text: (b?.innerText || "").replace(/\s+/g, " ").trim() });
    """#)

    /// The places listed under the search box, by name.
    static let placeOptions = script(#"""
    return JSON.stringify({ names: [...document.querySelectorAll(".d-dropdown-content .option-item")]
      .filter((e) => e.getBoundingClientRect().height > 0)
      .map((e) => ((e.querySelector(".option-name") || {}).textContent || "").trim()) });
    """#)

    /// The listed place named `want`, brought into view and marked; with `force`, chosen by itself when something lies
    /// over its middle (under a video the floating 发布 bar does).
    static let placeOption = script(#"""
    const n = (s) => String(s || "").replace(/[\s·・,，、()（）\-—]/g, "").toLowerCase();
    const it = [...document.querySelectorAll(".d-dropdown-content .option-item")]
      .find((e) => e.getBoundingClientRect().height > 0 && n((e.querySelector(".option-name") || {}).textContent) === n(A.want));
    if (!it) return JSON.stringify({ found: false });
    it.scrollIntoView({ block: "nearest" });
    mark(it, "place-option");
    const lands = center(it).lands;
    if (!lands && A.force) { it.click(); return JSON.stringify({ found: true, lands, clicked: true }); }
    return JSON.stringify({ found: true, lands });
    """#)
}
#endif
