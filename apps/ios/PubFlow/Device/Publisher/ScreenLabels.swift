import CoreGraphics
import Foundation


enum ScreenLabels {
    /// The album the job's photos go into (PublishAlbum), picked by name in both apps.
    static let album = "OneFlow 发布"

    // MARK: Never tapped

    /// Buttons no script may tap, whatever screen they are on: the Post buttons first, then deleting and saving drafts.
    /// `ScriptSession.tap` refuses them, so no path through the scripts can reach one.
    static let neverTap = [
        "Post", "发表", "Publish notes", "Publish note", "发布笔记", "发笔记", "发布", "Publish", "Post privately", "Send", "发送",
        "发日常", "Delete", "删除", "Save draft", "存草稿", "保存草稿", "Save", "保存", "保留",
    ]
    static let neverTapPrefixes = ["post ", "publish", "发布", "发表", "发笔记", "发日常", "delete", "删除", "save draft", "保存草稿"]

    /// Words read off the picture (`ScriptSession.tapText`) that are a Post, delete or save-draft label.
    static func isNeverTapText(_ text: String) -> Bool {
        let label = ScreenRead.normal(text)
        return neverTap.contains { ScreenRead.normal($0) == label } || neverTapPrefixes.contains { label.hasPrefix($0) }
    }

    static func isNeverTap(_ e: ScreenElement) -> Bool {
        let label = ScreenRead.normal(e.label)
        if e.role == "Key", ["delete", "删除"].contains(label) { return false }
        if neverTap.contains(where: { ScreenRead.normal($0) == label }) { return true }
        return neverTapPrefixes.contains { label.hasPrefix($0) }
    }

    // MARK: Prompts any app may show

    static let openAppQuestion = ["wants to open", "想要打开", "要打开"]
    /// Only these are opened from that question: the two apps the scripts use.
    static let openAppTargets = ["rednote", "小红书", "wechat", "微信"]
    static let openApp = ["Open", "打开"]
    static let cancel = ["Cancel", "取消"]

    static func xhsLeftoverNote(_ r: ScreenRead) -> Bool {
        r.appIs(xhsApp) && r.elements.contains { e in
            guard e.role != "Button" else { return false }
            let t = ScreenRead.normal(e.text)
            return (t.contains("继续编辑") && t.contains("笔记")) || (t.contains("continue editing") && t.contains("note"))
        }
    }

    static func openAppAsked(_ r: ScreenRead) -> Bool {
        r.find(openAppQuestion, .contains, roles: ["StaticText"]).contains { e in
            let t = ScreenRead.normal(e.text)
            return openAppTargets.contains { t.contains($0) }
        }
    }

    /// iOS asks before an app reads the clipboard: always declined.
    static let declinePaste = ["Don't Allow Paste", "Don\u{2019}t Allow Paste", "不允许粘贴"]
    /// Leaving without keeping anything.
    static let discard = ["Discard", "不保留", "不保存", "Don't Save", "Don\u{2019}t Save", "Don't save", "放弃", "放弃编辑",
                          "退出不保存", "Don't Keep"]
    /// Back, close or cancel, in the order they are tried when leaving.
    static let back = ["Back", "返回", "Close", "close", "关闭", "Cancel", "取消"]
    /// The keyboard's Done (closes it).
    static let keyboardDone = ["Done", "完成"]

    // MARK: Photo pickers

    /// The album switcher at the top of a picker, showing the album in view.
    static let albumSwitcher = ["Recents", "Recent", "最近项目", "最近", "All Photos", "所有照片", "相机胶卷", "Camera Roll",
                                "全部照片", "图片和视频"]

    // MARK: 小红书

    static let xhsApp = ["rednote", "小红书", "RED", "com.xingin.discover"]
    static let xhsBundle = "com.xingin.discover"
    static let xhsPost = ["Publish notes", "Publish note", "发布笔记", "发笔记", "发布", "Post", "Publish"]
    static let xhsSaveDraft = ["Save draft", "存草稿", "保存草稿"]
    static let xhsDrafts = ["Drafts", "草稿箱", "草稿"]
    static let xhsAllTab = ["All", "全部"]
    static let xhsLiveTab = ["Live Photos", "实况", "实况图"]
    static let xhsNext = ["Next", "下一步"]
    static let xhsTitleHints = ["title", "标题"]
    static let xhsBodyHints = ["笔记内容", "body", "正文", "add text", "添加正文", "内容"]
    static let xhsLiveBadge = ["LIVE", "Live", "实况"]
    static let xhsVisibility = ["Public", "Private", "Visible to friends", "Visible to selected users", "Invisible to selected users",
                                "公开可见", "仅自己可见", "互关好友可见", "部分人可见", "不给谁看"]
    static let xhsVisibilityChoices = ["Invisible to selected users", "Visible to selected users", "Visible to friends",
                                       "不给谁看", "部分人可见", "互关好友可见"]
    static let xhsPrivate = ["Private", "仅自己可见"]
    static let xhsPublic = ["Public", "公开可见"]
    /// What the title and body fields show while empty.
    static let xhsPlaceholders = ["addatitle", "填写标题会有更多赞哦", "添加标题", "addtext", "添加正文", "笔记内容输入框", "bodytext,addbodytext",
                                  "addbodytext"]
    /// How the two fields describe themselves in their label (read only when a field has no value): "Title, filling in the
    /// title will get more likes!", "Body text, add body text", "笔记内容输入框".
    static let xhsFieldDescriptions = ["bodytext,addbodytext", "title,fillinginthetitle", "笔记内容输入框", "添加正文", "填写标题"]
    static let xhsLogin = ["Log in", "Login", "登录", "手机号登录", "一键登录"]
    static let xhsQuitQuestion = ["确定要退出发布", "退出发布"]
    static let xhsQuit = ["退出"]

    static func xhsOpenCircles(_ r: ScreenRead) -> [ScreenElement] {
        r.elements.filter { e in
            guard e.role == "Button", e.value?.contains("图片选择器") != true else { return false }
            let l = ScreenRead.normal(e.label)
            return l.hasPrefix("capa photo") || l == "select" || l == "选择" || l == "未选中"
        }.sorted(by: ScreenElement.onScreenOrder)
    }

    /// 小红书's picker grid as listed: the open circles and the chosen ones' numbers, in on-screen order.
    static func xhsGrid(_ r: ScreenRead) -> [ScreenElement] {
        let numbered = r.elements.filter { $0.role == "Button" && Int(ScreenRead.normal($0.label)) != nil }
        return (xhsOpenCircles(r) + numbered).sorted(by: ScreenElement.onScreenOrder)
    }

    static func xhsPickerCeiling(_ r: ScreenRead) -> CGFloat? {
        guard let all = r.first(xhsAllTab, roles: ["Button"]) else { return nil }
        return r.elements.filter { $0.role == "Button" && abs($0.frame.midY - all.frame.midY) < 4 }.map(\.frame.maxY).max()
    }

    static func xhsPickerFloor(_ r: ScreenRead) -> CGFloat? {
        r.elements.filter { $0.role == "Button" && ($0.label.hasPrefix("Selected") || $0.label.hasPrefix("已选") || xhsNext.contains($0.label)) }
            .map { xhsNext.contains($0.label) ? $0.frame.minY : $0.frame.minY - $0.frame.height / 2 }.min()
    }

    /// The circle that shows `n` (chosen n-th), or the "Selected<n>" thumbnail below.
    static func xhsChosen(_ r: ScreenRead, _ n: Int) -> Bool {
        r.has(["\(n)", "Selected\(n)", "已选\(n)"], roles: ["Button"])
    }

    static func xhsShowsLive(_ r: ScreenRead, _ n: Int) -> Bool {
        guard let chip = r.first([String(n)], roles: ["Button"])?.frame else { return false }
        let row = { (f: CGRect) in abs(f.midY - chip.midY) < 8 }
        let numbered = r.elements.filter { $0.role == "Button" && Int($0.label) != nil }
        let circles = (xhsOpenCircles(r) + numbered).map(\.frame).filter { row($0) && $0 != chip }
        return r.find(xhsLiveBadge, roles: ["StaticText"]).contains { mark in
            row(mark.frame) && mark.frame.minX < chip.minX
                && !circles.contains { $0.minX > mark.frame.minX && $0.minX < chip.minX }
        }
    }

    /// 小红书's picker with its album list open, as an earlier run left it (小红书 remembers it): rows of a name and a
    /// count (「Instagram 1」), no picture circles.
    static func xhsAlbumListOpen(_ r: ScreenRead) -> Bool {
        guard xhsOpenCircles(r).isEmpty else { return false }
        let rows = r.elements.filter { $0.role == "StaticText" && $0.label.range(of: #"^.+ \d+$"#, options: .regularExpression) != nil }
        return rows.count >= 5
    }

    static func xhsInPicker(_ r: ScreenRead) -> Bool {
        !xhsOpenCircles(r).isEmpty || (r.has(xhsDrafts, roles: ["Button"]) && r.has(xhsLiveTab, roles: ["Button"]))
    }

    static func xhsTitleField(_ r: ScreenRead) -> ScreenElement? {
        let fields = r.elements.filter(\.isTextInput).sorted(by: ScreenElement.onScreenOrder)
        if let e = fields.first(where: { e in xhsTitleHints.contains { ScreenRead.normal(e.label).contains($0) } }) { return e }
        guard let body = fields.first(where: { e in
            let l = ScreenRead.normal(e.label).filter { !$0.isWhitespace }
            return xhsFieldDescriptions.contains { l.contains($0) } && !l.contains("title,fillinginthetitle") && !l.contains("填写标题")
        }) else { return nil }
        let others = fields.filter { $0.number != body.number }
        if others.count == 1 { return others[0] }
        return others.last { $0.frame.midY <= body.frame.minY }
    }

    static func xhsBodyField(_ r: ScreenRead) -> ScreenElement? {
        let fields = r.elements.filter(\.isTextInput).sorted(by: ScreenElement.onScreenOrder)
        let title = xhsTitleField(r)
        if let e = fields.first(where: { e in e.number != title?.number && xhsBodyHints.contains { ScreenRead.normal(e.label).contains($0) } }) {
            return e
        }
        // The field below the title, when its label is neither.
        return fields.first { $0.number != title?.number && $0.frame.minY > (title?.frame.minY ?? -1) }
    }

    static func xhsOnPostPage(_ r: ScreenRead) -> Bool {
        if xhsTitleField(r) != nil { return true }
        let title = r.has(["添加标题", "add a title", "填写标题"], .contains)
        let body = r.has(["添加正文", "add text", "笔记内容输入框"], .contains)
        let draft = r.has(xhsSaveDraft, roles: ["Button", "StaticText"])
        let post = r.has(xhsPost, roles: ["Button"])
        return [title, body, draft, post].filter { $0 }.count >= 2
    }

    // MARK: 微信朋友圈

    static let weChatApp = ["WeChat", "微信", "com.tencent.xin"]
    static let weChatBundle = "com.tencent.xin"
    static let weChatDiscover = ["Discover", "发现"]
    static let weChatMoments = ["Moments", "朋友圈"]
    /// The camera button at the top of Moments (opens the action sheet).
    static let weChatCamera = ["Camera", "拍照分享", "Take Photo", "Take Photos", "拍照", "相机"]
    static let weChatChooseFromPhotos = ["Choose from Photos", "Choose from Album", "从手机相册选择", "从相册选择"]
    static let weChatCheckBox = ["Check box", "勾选框", "复选框", "选择", "Select"]
    static let weChatPost = ["Post", "发表", "发布"]
    static let weChatLive = ["Live", "LIVE", "Live Photo", "Live Photos", "实况", "实况照片"]

    /// A picker cell of a Live Photo: "Live2563,…" / "实况2563,…", chosen or not ("No.1,Live2563,…").
    static func weChatLiveCell(_ label: String) -> Bool {
        var label = Substring(label)
        if label.hasPrefix("No.") || label.hasPrefix("序号"), let comma = label.firstIndex(of: ",") { label = label[label.index(after: comma)...] }
        return ["Live", "实况"].contains { p in label.hasPrefix(p) && label.dropFirst(p.count).first?.isNumber == true }
    }

    /// Photo cells of WeChat's picker grid: Image "Photos2545,Shooting Time,…" / "Live2563,…" (the 64-point
    /// thumbnails of the preview's strip and the whole-screen preview image are not cells).
    static func weChatCells(_ r: ScreenRead) -> [ScreenElement] {
        r.elements.filter { e in
            guard e.role == "Image" || e.role == "Cell", e.frame.width >= 80, e.frame.width < 600 else { return false }
            return weChatCellLabel(e.label)
        }.sorted(by: ScreenElement.onScreenOrder)
    }

    static func weChatCellLabel(_ label: String) -> Bool {
        var label = Substring(label)
        if label.hasPrefix("No.") || label.hasPrefix("序号"), let comma = label.firstIndex(of: ",") { label = label[label.index(after: comma)...] }
        for p in ["Photos", "Photo", "Live", "照片", "实况", "图片", "Image"] where label.hasPrefix(p) {
            if label.dropFirst(p.count).first?.isNumber == true { return true }
        }
        return false
    }

    /// "Done (3)" / "完成(3)": the number chosen; nil when the button has no number.
    static func weChatDoneCount(_ e: ScreenElement) -> Int? {
        let l = e.label.trimmingCharacters(in: .whitespaces)
        for p in ["Done", "完成"] where l.hasPrefix(p) {
            let digits = l.dropFirst(p.count).filter(\.isNumber)
            return Int(String(digits))
        }
        return nil
    }

    static func weChatDone(_ r: ScreenRead) -> ScreenElement? {
        r.elements.filter { $0.role == "Button" && weChatDoneCount($0) != nil }.sorted(by: ScreenElement.onScreenOrder).last
    }

    static func weChatInPicker(_ r: ScreenRead) -> Bool {
        r.has(["Preview", "预览"], .prefix, roles: ["Button"])
            && r.has(["Done", "完成"], .prefix, roles: ["Button"])
            && r.has(albumSwitcher + [album], .contains, roles: ["Button"])
    }

    static func weChatInPreview(_ r: ScreenRead) -> Bool { r.has(weChatCheckBox, roles: ["Button"]) }

    static func weChatComposeField(_ r: ScreenRead) -> ScreenElement? {
        r.elements.filter(\.isTextInput).sorted(by: ScreenElement.onScreenOrder).first
    }

    static func weChatOnTabs(_ r: ScreenRead) -> Bool { r.has(weChatDiscover, .prefix, roles: ["Button"]) }
}
