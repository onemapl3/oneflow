import Foundation
import Photos
import UIKit

@MainActor
struct MomentsScript {
    let s: ScriptSession

    func run(job: PublisherJob, count: Int, privately: Bool, saved: [String] = [], live: [Bool] = [], place: String = "") async throws -> PostOutcome {
        var text = Self.text(job.manifest)
        if !text.isEmpty { UIPasteboard.general.string = text }
        // A page an earlier run of this post left holds the text with its 📍 line or without.
        let ours = place.isEmpty ? [text] : [text, Self.withPlace(text, place)]
        do {
            try s.say("正在打开微信")
            try await openMoments(texts: ours)
            try s.say("正在打开最近项目")
            try await openPicker(texts: ours)
        } catch var failure as PublishFailure {
            // Until the Moments picker is verified there is no editor belonging to this job to discard.
            failure.preserveScreen = true
            throw failure
        }
        try await pickPhotos(count: count, saved: saved, live: live, shoot: !s.mayPost)
        if !place.isEmpty {
            try s.say("正在添加所在位置「\(place)」")
            if try await tagLocation(place) {
                s.topicsNote = "，所在位置：\(place)"
            } else if !text.isEmpty {
                text = Self.withPlace(text, place)
                // The edit menu's 粘贴 is the fallback (`fill`): the clipboard gets the text as it now goes.
                UIPasteboard.general.string = text
                s.topicsNote = "，微信的所在位置只能选 \(Dev.model) 附近的地点，「\(place)」已写在文案末尾（📍\(place)）"
                s.record.write("location", "\(place): none listed near the iPad; written in the text")
            }
        }
        try s.say(privately ? "正在设为仅自己可见" : "正在设为公开")
        try await setVisibility(privately: privately)
        try s.say("正在填文案")
        try await fill(text)
        if live.contains(true) {
            try s.say("正在核对实况")
            try await checkLiveMarks(live.filter { $0 }.count)
        }
        try s.say("正在核对发表按钮")
        let button = try findPostElement()
        #if PUBFLOW_TESTING
        if !s.mayPost {
            s.record.write("ready", "已核对「\(button.label)」，准备取消")
            if let picture = await s.shot("发表前留图（给查试运行的人看）") {
                try? picture.write(to: s.record.folder.appendingPathComponent("发表前.png"), options: .atomic)
            }
            try s.say("已填好，正在退出")
            try await leave()
            return .stoppedBefore(button.label)
        }
        #endif
        try s.say("正在点「\(button.label)」")
        let tapped = Date()
        try await s.post(button, "点「\(button.label)」")
        try await confirmPosted(text: text, since: tapped)
        return .posted(button.label)
    }

    /// How long, after the Post button, OneFlow stays in WeChat for the post to show as sent.
    static let sendWait: TimeInterval = 600

    func confirmPosted(text: String, since tapped: Date) async throws {
        // Until it shows as sent, WeChat may still be sending it: not restarted then (`leaveWholePicture`).
        UserDefaults.standard.set(tapped, forKey: Self.unconfirmedKey)
        do {
            try await waitInAlbum(text: text, since: tapped)
            UserDefaults.standard.removeObject(forKey: Self.unconfirmedKey)
        } catch var failure as PublishFailure {
            if !failure.uncertain {
                failure = PublishFailure(reason: "点了「发表」之后没能确认发出去了（\(failure.reason)）：请先在微信「我 → 朋友圈」里看一下，不要直接重发，以免发两条",
                                         needsOwner: true)
                failure.uncertain = true
            }
            throw failure
        }
    }

    private func waitInAlbum(text: String, since tapped: Date) async throws {
        var seen = 0, composing = 0, away = 0
        // When the album list was last opened, and whether this post's page was opened from it since (an older post with
        // the same words, or this one still going: the list is opened afresh before it is looked at again).
        var entered = Date.distantPast, opened = false
        try await Task.sleep(for: .seconds(2))
        var r = try await s.look("等这条发出")
        func again() async throws {
            try await Task.sleep(for: .seconds(4))
            r = try await s.look("等这条出现在相册")
        }
        while Date().timeIntervalSince(tapped) < Self.sendWait {
            try s.say("已点发表，正在等微信发完（\(Int(Date().timeIntervalSince(tapped))) 秒）")
            guard r.appIs(ScreenLabels.weChatApp) else {
                // It goes up only while WeChat is in front: brought back as it is (not restarted).
                away += 1
                seen = 0
                if away >= 2 {
                    r = try await s.launch(ScreenLabels.weChatBundle, "回到微信等这条发完")
                    away = 0
                } else {
                    try await again()
                }
                continue
            }
            away = 0
            if Self.onPostPage(r) {
                switch Self.postPageState(r, text: text, since: tapped) {
                case .sent(let time):
                    seen += 1
                    if seen >= 2 {
                        s.record.write("sent", "after \(Int(Date().timeIntervalSince(tapped))) s: on its page in the album, \(time)")
                        return
                    }
                    try await again()
                case .failed(let words):
                    s.record.write("send-failed", words)
                    var failure = PublishFailure(reason: "微信显示这条朋友圈没发出去（\(words)）：请打开微信，在「我 → 朋友圈」里那条上点重发或删掉它，不要在 OneFlow 里重发，以免发两条", needsOwner: true)
                    failure.uncertain = true
                    throw failure
                case .notYet:
                    seen = 0
                    opened = true
                    r = try await s.tapUntil("回到相册", find: { $0.first(ScreenLabels.back, roles: ["Button"]) }, changed: { !Self.onPostPage($0) })
                }
                continue
            }
            seen = 0
            if Self.inAlbum(r) {
                if !opened, Self.albumRow(r, text: text) != nil {
                    r = try await s.tapUntil("打开这条", find: { Self.albumRow($0, text: text) }, changed: Self.onPostPage)
                } else if Date().timeIntervalSince(entered) > 20 {
                    // Opened afresh: back to the 朋友圈 page, then My Moments again.
                    r = try await s.tapUntil("刷新相册", find: { $0.first(ScreenLabels.back, roles: ["Button"]) }, changed: { !Self.inAlbum($0) })
                } else {
                    try await again()
                }
                continue
            }
            if Self.stillComposing(r) {
                composing += 1
                if composing >= 15 {
                    var failure = PublishFailure(reason: "点了「发表」，但微信的编辑页一直没有关掉，没能确认发出去了：请先在微信「我 → 朋友圈」里看一下，确认没发出再重发", needsOwner: true)
                    failure.uncertain = true
                    throw failure
                }
                try await again()
                continue
            }
            r = try await towardAlbum(r)
            if Self.inAlbum(r) { entered = Date(); opened = false }
        }
        var failure = PublishFailure(reason: "点了「发表」，等了 \(Int(Self.sendWait / 60)) 分钟，「我 → 朋友圈」里还没看到这条发出去：微信可能还没传完，\(Dev.model) 上的微信回到前台时会接着传。请先在 \(Dev.model) 的微信「我 → 朋友圈」里看一下，不要直接重发，以免发两条",
                                     needsOwner: true)
        failure.uncertain = true
        throw failure
    }

    static let myMoments = ["My Moments", "我的朋友圈", "我的相册", "相册"]
    static let comment = ["Comment", "评论"]
    static let more = ["More", "更多"]
    static let failWords = ["发送失败", "Failed to send", "Failed", "Resend", "重新发送", "重发", "未发送", "Not sent"]
    static let goingWords = ["Sending", "发送中", "正在发送", "Uploading", "上传中", "正在上传"]

    private func towardAlbum(_ r: ScreenRead) async throws -> ScreenRead {
        let me = AccountCheck.weChatMe
        func meShown(_ r: ScreenRead) -> Bool { r.first(me, roles: ["Button"])?.value == "1" }
        if r.has(me, roles: ["Button"]) {
            if meShown(r), r.has(ScreenLabels.weChatMoments, roles: ["Button", "Cell"]) {
                return try await s.tapUntil("我的朋友圈", find: { meShown($0) ? $0.first(ScreenLabels.weChatMoments, roles: ["Button", "Cell"]) : nil },
                                            changed: { !ScreenLabels.weChatOnTabs($0) })
            }
            return try await s.tapUntil("我", find: { $0.first(me, roles: ["Button"]) }, changed: meShown)
        }
        if r.has(Self.myMoments, roles: ["Button"]) {
            return try await s.tapUntil("My Moments", find: { $0.first(Self.myMoments, roles: ["Button"]) }, changed: Self.inAlbum)
        }
        if r.has(ScreenLabels.discard, roles: ["Button"]) {
            throw PublishFailure(reason: "微信里停着「是否保留」的提示", needsOwner: true)
        }
        guard r.has(ScreenLabels.back, roles: ["Button"]) else { throw PublishFailure(reason: "微信里找不到去「我 → 朋友圈」的路") }
        return try await s.tapUntil("返回", find: { $0.first(ScreenLabels.back, roles: ["Button"]) })
    }

    static func stillComposing(_ r: ScreenRead) -> Bool {
        r.first(ScreenLabels.weChatPost, roles: ["Button"]) != nil
            || r.first(ScreenLabels.weChatPost + ["私密发表"], .prefix, roles: ["Button"]) != nil
            || ScreenLabels.weChatComposeField(r) != nil
    }

    enum SendState: Equatable { case sent(String), failed(String), notYet }

    /// The beginning of the text, as the album and the post's page show it (whitespace and line breaks dropped).
    static func probe(_ text: String) -> String { String(text.filter { !$0.isWhitespace }.prefix(12)) }

    static func holdsProbe(_ e: ScreenElement, _ probe: String) -> Bool {
        !probe.isEmpty && !e.isTextInput && e.label.filter { !$0.isWhitespace }.contains(probe)
    }

    static func onPostPage(_ r: ScreenRead) -> Bool {
        r.has(["Details", "详情"], roles: ["StaticText"]) || r.has(["Delete", "删除"], roles: ["Button"])
    }

    static func inAlbum(_ r: ScreenRead) -> Bool {
        !onPostPage(r) && r.has(["Profile Photo", "头像"], roles: ["Button"]) && !r.has(ScreenLabels.weChatCamera, roles: ["Button"])
            && !r.has(AccountCheck.weChatMe, roles: ["Button"])
    }

    /// The topmost post in the album holding the beginning of the text (the newest such).
    static func albumRow(_ r: ScreenRead, text: String) -> ScreenElement? {
        let p = probe(text)
        return r.elements.filter { holdsProbe($0, p) && $0.frame.width >= 300 && $0.role != "Button" }
            .sorted(by: ScreenElement.onScreenOrder).first
    }

    static func postPageState(_ r: ScreenRead, text: String, since tapped: Date) -> SendState {
        let p = probe(text)
        guard r.elements.contains(where: { holdsProbe($0, p) }) else { return .notYet }
        // WeChat's own words: not the post's text.
        let words = r.elements.filter { ($0.role == "Button" || $0.role == "StaticText") && !holdsProbe($0, p) }
        for e in words {
            if let w = failWords.first(where: { e.label.localizedCaseInsensitiveContains($0) }) { return .failed(w) }
        }
        if words.contains(where: { e in goingWords.contains { e.label.localizedCaseInsensitiveContains($0) } }) { return .notYet }
        let minutes = Int(Date().timeIntervalSince(tapped) / 60) + 1
        guard let time = words.first(where: { $0.role == "StaticText" && minutesAgo($0.label) != nil }),
              let age = minutesAgo(time.label), age <= minutes, r.has(comment, roles: ["Button"]),
              r.has(more, roles: ["Button"]) else { return .notYet }
        return .sent(time.label)
    }

    /// The minutes in a WeChat time ("Just now" / "刚刚" 0, "3 mins ago" / "3分钟前" 3); nil for anything older or else.
    static func minutesAgo(_ s: String) -> Int? {
        let t = s.lowercased()
        if t.contains("just now") || t.contains("刚刚") { return 0 }
        for pattern in [#"(\d+)\s*(min|mins|minute|minutes)\s*ago"#, #"(\d+)\s*分钟前"#] {
            if let m = t.range(of: pattern, options: .regularExpression),
               let n = Int(t[m].prefix { $0.isNumber }) { return n }
        }
        return nil
    }

    // MARK: 所在位置

    struct LocationRow {
        let element: ScreenElement
        let name: String
    }

    static let locationEntryLabels = ["Location", "所在位置"]
    /// The compose page's 谁可以看 row: what a tap that comes back to that page waits for (`ScriptSession.tap`'s waitFor).
    static let composeMarks = ["Visible To", "谁可以看"]
    static let hideLocation = ["Hide location", "不显示位置"]
    /// The search's 「Location not found?, Create a new location: …」: it would make a place where the iPad is.
    static let createLocation = ["Create a new location", "创建新的位置", "创建新位置", "Location not found"]

    private func locationEntry(_ r: ScreenRead) -> ScreenElement? { r.first(Self.locationEntryLabels, .prefix, roles: ["Button"]) }

    static func onLocationPage(_ r: ScreenRead) -> Bool {
        r.elements.contains { $0.role == "SearchField" } && (r.has(hideLocation) || r.has(createLocation, .prefix) || !locationRows(r).isEmpty)
    }

    /// Each listed place, its name without the distance and the address; never Hide location nor Create a new location.
    static func locationRows(_ r: ScreenRead) -> [LocationRow] {
        r.elements.compactMap { e in
            guard e.role == "StaticText" || e.role == "Cell", !e.isTextInput else { return nil }
            let label = e.label.trimmingCharacters(in: .whitespaces)
            if hideLocation.contains(label) || createLocation.contains(where: { label.localizedCaseInsensitiveContains($0) }) { return nil }
            var name = label.components(separatedBy: " | ").first ?? label
            if let m = name.range(of: #",\s*<?\s*[\d.]+\s*(m|km|米|公里)$"#, options: .regularExpression) { name = String(name[..<m.lowerBound]) }
            name = name.trimmingCharacters(in: .whitespaces)
            return name.isEmpty ? nil : LocationRow(element: e, name: name)
        }
    }

    static func locationRow(_ r: ScreenRead, _ place: String) -> LocationRow? {
        locationRows(r).compactMap { row in placeRank(row.name, place).map { (row, $0) } }.min { $0.1 < $1.1 }?.0
    }

    /// How well a listed `name` stands for `place` (0 its very name … 3 a shorter name it begins with), nil not at all.
    static func placeRank(_ name: String, _ place: String) -> Int? {
        func n(_ s: String) -> String {
            squash(s).replacingOccurrences(of: "（", with: "(").replacingOccurrences(of: "）", with: ")")
        }
        let want = n(place), have = n(name)
        guard !want.isEmpty, !have.isEmpty else { return nil }
        if have == want { return 0 }
        if have.hasPrefix(want) { return 1 }
        if have.contains(want) { return 2 }
        return have.count >= 3 && want.hasPrefix(have) ? 3 : nil
    }

    /// The compose page's 所在位置 as it reads: the place it shows ("" for none), nil when the line is not there.
    static func shownPlace(_ r: ScreenRead) -> String? {
        guard let e = r.first(locationEntryLabels, .prefix, roles: ["Button"]) else { return nil }
        var name = e.label
        if let entry = locationEntryLabels.first(where: { name.hasPrefix($0) }) { name = String(name.dropFirst(entry.count)) }
        return name.trimmingCharacters(in: CharacterSet(charactersIn: " ,，:：·"))
    }

    /// The compose page shows `place` (or a listed name standing for it) as its 所在位置: on that line, or on a button of
    /// its own (WeChat may write the place in place of 「所在位置」).
    static func placeTagged(_ r: ScreenRead, _ place: String, row: String? = nil) -> Bool {
        if let shown = shownPlace(r), placeRank(shown, place) != nil { return true }
        let names = [place, row].compactMap { $0 }.map(squash).filter { !$0.isEmpty }
        return r.elements.contains { e in e.role == "Button" && names.contains { squash(e.label).contains($0) } }
    }

    /// 所在位置 → the row named as the post's 地点 → read back on the compose page: true. None of that name in the list
    /// (WeChat's own search looks only near the iPad too, and offers to make a new place where the iPad is): Cancel, the
    /// compose page as it was, false.
    private func tagLocation(_ place: String) async throws -> Bool {
        var r = s.screen.complete ? s.screen : try await s.look("找「所在位置」")
        guard let entry = locationEntry(r) else { throw PublishFailure(reason: "找不到「所在位置」：微信可能改版了") }
        if Self.squash(entry.label).contains(Self.squash(place)) { return true }
        // The places come a moment after the page (rows "name, 100m | address"): a list read before them has none.
        r = try await s.tapUntil("所在位置", find: locationEntry, changed: Self.onLocationPage, waitFor: [" | "] + Self.createLocation)
        s.record.write("location-list", r.elements.map { "\($0.role) \"\($0.text)\"" }.joined(separator: "\n"))
        guard let row = Self.locationRow(r, place) else {
            try await closeLocationPage()
            return false
        }
        let chosen = row.name
        func set(_ r: ScreenRead) -> Bool {
            !Self.onLocationPage(r) && r.elements.contains { $0.role == "Button" && Self.squash($0.label).contains(Self.squash(chosen)) }
        }
        r = try await s.tapUntil("选「\(chosen)」", find: { Self.locationRow($0, place)?.element }, changed: { set($0) || !Self.onLocationPage($0) })
        if !set(r) { r = try await s.look("读回所在位置") }
        guard set(r) else {
            if Self.onLocationPage(r) { try? await closeLocationPage() }
            throw PublishFailure(reason: "「所在位置」没能设成「\(chosen)」（读回来是「\(locationEntry(r)?.label ?? "看不到")」）")
        }
        s.record.write("location", "\(place) → \(chosen)")
        return true
    }

    private func closeLocationPage() async throws {
        var r = s.screen.complete ? s.screen : try await s.look("退出选地点")
        if Self.onLocationPage(r), r.first(["Cancel", "取消"], roles: ["Button"]) == nil,
           let clear = r.first(["Clear text", "清除文本", "清除"], roles: ["Button"]) {
            r = try await s.tap(clear, "清空地点搜索", settleMs: 2000)
            for _ in 0..<4 where r.first(["Cancel", "取消"], roles: ["Button"]) == nil {
                try await Task.sleep(for: .seconds(1))
                r = try await s.look("等地点列表回来")
            }
        }
        try await s.tapUntil("取消选地点", find: { Self.onLocationPage($0) ? $0.first(["Cancel", "取消"], roles: ["Button"]) : nil },
                             changed: { !Self.onLocationPage($0) }, waitFor: Self.composeMarks)
    }

    // MARK: Steps

    private func openMoments(texts: [String]) async throws {
        var r = try await s.launch(ScreenLabels.weChatBundle, "打开微信")
        r = try await s.answerPrompts("打开微信")
        for _ in 0..<3 where !r.appIs(ScreenLabels.weChatApp) {
            try await Task.sleep(for: .seconds(2))
            r = try await s.look("等微信到前台")
            r = try await s.answerPrompts("打开微信")
        }
        guard r.appIs(ScreenLabels.weChatApp) else {
            throw PublishFailure(reason: "微信没有打开（前台是 \(r.app ?? "未知")）：\(Dev.model) 上可能没装微信")
        }
        try await toTabs(texts: texts)
        if momentsEntry(s.screen) == nil {
            do {
                try await s.tapUntil("发现", find: { $0.first(ScreenLabels.weChatDiscover, roles: ["Button"]) },
                                     changed: { momentsEntry($0) != nil }, waitFor: ScreenLabels.weChatMoments)
            } catch let failure as PublishFailure where !failure.needsOwner {
                throw PublishFailure(reason: "微信没切到发现页，未能确认发现已选中和朋友圈入口")
            }
        }
        try await s.tapUntil("朋友圈", find: momentsEntry, changed: { $0.has(ScreenLabels.weChatCamera, roles: ["Button"]) },
                             waitFor: ScreenLabels.weChatCamera)
    }

    private func toTabs(texts: [String]) async throws {
        var recoveredLivePage = false
        var recoveredPicture = false
        for _ in 0..<8 {
            try await s.answerPrompts("回到微信主界面")
            let r = s.screen.complete ? s.screen : try await s.look("回到微信主界面")
            guard r.appIs(ScreenLabels.weChatApp) else {
                throw PublishFailure(reason: "微信被切走了（前台是 \(r.app ?? "未知")）")
            }
            if ScreenLabels.weChatOnTabs(r) { return }
            if PhoneAgent.isMomentsComposer(r) {
                // Its Cancel would only ask 「是否保留」: whose it is is decided first, by its text.
                try await clearLeftover(r, texts: texts)
            } else if r.has(ScreenLabels.discard, roles: ["Button"]) {
                throw PublishFailure(reason: "微信里停着「是否保留」的提示，可能是一条没发出的朋友圈，为免丢失已停下",
                                     needsOwner: true, preserveScreen: true,
                                     recoveryMessage: "打开微信选保留或不保留，再点重新发布。")
            } else if r.has(ScreenLabels.back, roles: ["Button"]) {
                try await s.tapUntil("返回", find: { $0.first(ScreenLabels.back, roles: ["Button"]) })
            } else if !recoveredLivePage, isLivePage(r) {
                // The identity sheet intercepts Minimize and exposes no dismiss button. Reopen only WeChat.
                recoveredLivePage = true
                try await s.act("重开微信退出直播身份页", [.relaunch(ScreenLabels.weChatBundle), .wait(ms: 2000), .settle(ms: 4000)])
            } else if !recoveredPicture, Self.onWholePicture(r) {
                recoveredPicture = true
                guard try await Self.leaveWholePicture(s) else {
                    throw PublishFailure(reason: Self.pictureKept, needsOwner: true, preserveScreen: true)
                }
            } else {
                throw PublishFailure(reason: "微信里回不到主界面（找不到返回）：微信可能改版了")
            }
        }
        throw PublishFailure(reason: "微信里回不到主界面")
    }

    private func isLivePage(_ r: ScreenRead) -> Bool {
        r.appIs(ScreenLabels.weChatApp) && r.has(["Minimize", "最小化"], roles: ["Button"])
            && r.has(["Profile Photo", "头像"], roles: ["Button"])
            && !r.elements.contains(where: \.isTextInput)
    }

    // MARK: A whole-screen picture

    static func onWholePicture(_ r: ScreenRead) -> Bool {
        guard r.appIs(ScreenLabels.weChatApp), !r.elements.isEmpty, r.elements.count <= 3,
              !r.elements.contains(where: { $0.role == "Button" || $0.isTextInput }) else { return false }
        return r.elements.contains(where: wholeScreen)
    }

    private static func wholeScreen(_ e: ScreenElement) -> Bool {
        e.frame.minX <= 1 && e.frame.minY <= 1 && e.frame.width >= 300 && e.frame.height >= 500
    }

    /// The time of a 朋友圈's Post tap, kept until the post shows as sent (`confirmPosted`).
    static let unconfirmedKey = "moments.unconfirmedPostAt"
    static let sendingWindow: TimeInterval = 30 * 60

    static var pictureKept: String {
        "微信停在一张整屏大图上、没有返回键，上一条朋友圈可能还在传，所以没有重开微信：请在 \(Dev.model) 上关掉这张图"
    }

    static func leaveWholePicture(_ s: ScriptSession) async throws -> Bool {
        try await Task.sleep(for: .seconds(2))
        var r = try await s.look("整屏大图：再读一次")
        guard onWholePicture(r) else { return true }
        if let picture = r.elements.first(where: wholeScreen) {
            r = try await s.tap(picture, "点一下整屏大图", settleMs: 2000)
            if !r.complete { r = try await s.look("点过整屏大图") }
            guard onWholePicture(r) else { return true }
        }
        if let at = UserDefaults.standard.object(forKey: unconfirmedKey) as? Date, Date().timeIntervalSince(at) < sendingWindow {
            s.record.write("整屏大图", "\(Int(Date().timeIntervalSince(at) / 60)) 分钟前点过发表、没确认发出，不重开微信")
            return false
        }
        r = try await s.act("重开微信关掉整屏大图", [.relaunch(ScreenLabels.weChatBundle), .wait(ms: 2000), .settle(ms: 4000)])
        if !r.complete { r = try await s.look("重开微信之后") }
        return !onWholePicture(r)
    }

    // WeChat can still report the old Discard button after dismissing the sheet. A second tap
    // at that moment reached the feed underneath on the iPad. Tap once, then only read.
    private func discard(_ button: ScreenElement) async throws {
        try await s.tap(button, "不保留")
        for _ in 0..<6 {
            try await Task.sleep(for: .milliseconds(550))
            let r = try await s.look("确认不保留弹窗已关闭")
            if !r.has(ScreenLabels.discard, roles: ["Button"]) { return }
        }
        throw PublishFailure(reason: "微信没有确认关闭「不保留」弹窗")
    }

    private func clearLeftover(_ r: ScreenRead, texts: [String]) async throws {
        guard let field = ScreenLabels.weChatComposeField(r), texts.contains(where: { !$0.isEmpty && Self.holds(field, $0) }) else {
            throw PublishFailure(reason: "微信里有一条没发出的朋友圈，不是这条稿的，为免丢失已停下", needsOwner: true,
                                 preserveScreen: true, recoveryMessage: "打开微信把那条朋友圈发完或取消，再点重新发布。")
        }
        try s.say("在关掉上次留下的朋友圈")
        try await leave()
    }

    /// The Moments row on Discover, a cell or button first; its label may carry a badge after the name.
    private func momentsEntry(_ r: ScreenRead) -> ScreenElement? {
        // Me also has a Moments row. Its camera changes the personal album rather than composing a post.
        guard r.first(ScreenLabels.weChatDiscover, roles: ["Button"])?.value == "1" else { return nil }
        var hits = r.find(ScreenLabels.weChatMoments)
        if hits.isEmpty { hits = r.find(ScreenLabels.weChatMoments, .prefix) }
        return hits.first { $0.role == "Cell" || $0.role == "Button" } ?? hits.first
    }

    private func openPicker(texts: [String]) async throws {
        for attempt in 0..<2 {
            let r = try await s.tapUntil("拍照分享", find: { $0.first(ScreenLabels.weChatCamera, roles: ["Button"]) },
                                         changed: { $0.has(ScreenLabels.weChatChooseFromPhotos, roles: ["Button"]) || PhoneAgent.isMomentsComposer($0) },
                                         waitFor: ScreenLabels.weChatChooseFromPhotos + Self.composeMarks)
            guard PhoneAgent.isMomentsComposer(r) else { break }
            guard attempt == 0 else { throw PublishFailure(reason: "关掉上次留下的朋友圈后，微信又打开了它，已停下", preserveScreen: true) }
            try await clearLeftover(r, texts: texts)
            try s.say("正在打开最近项目")
        }
        do {
            try await s.tapUntil("从手机相册选择", find: { $0.first(ScreenLabels.weChatChooseFromPhotos, roles: ["Button"]) },
                                 changed: ScreenLabels.weChatInPicker)
        } catch let failure as PublishFailure where !failure.needsOwner {
            throw PublishFailure(reason: "没能确认这是发朋友圈用的多选相册，已停止选图")
        }
    }

    static func savedTimes(_ ids: [String]) -> [String] {
        guard !ids.isEmpty else { return [] }
        let forms = timeForms()
        var out = Set<String>()
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil).enumerateObjects { asset, _, _ in
            guard let d = asset.creationDate else { return }
            out.formUnion(forms.map { $0.string(from: d) })
        }
        return Array(out)
    }

    nonisolated static func timeForms(twelve: Bool = false) -> [DateFormatter] {
        let forms = twelve ? [("zh_CN", "yyyy年M月d日 Bh:mm")]
            : [("en_US_POSIX", "MMMM d, yyyy 'at' HH:mm"), ("en_US_POSIX", "MMMM d, yyyy 'at' h:mm a"),
               ("zh_CN", "yyyy年M月d日 HH:mm"), ("zh_CN", "yyyy年M月d日 Bh:mm"), ("zh_CN", "yyyy年M月d日 ah:mm")]
        return forms.map { locale, format in
            let f = DateFormatter()
            f.locale = Locale(identifier: locale)
            f.dateFormat = format
            return f
        }
    }

    /// `shoot`: a test run, which keeps a picture of the first Live Photo's preview.
    private func pickPhotos(count: Int, saved: [String], live: [Bool], shoot: Bool = false) async throws {
        guard count == saved.count, s.screen.has(ScreenLabels.albumSwitcher, roles: ["Button"]),
              ScreenLabels.weChatInPicker(s.screen), (ScreenLabels.weChatDone(s.screen).flatMap(ScreenLabels.weChatDoneCount) ?? 0) == 0 else {
            throw PublishFailure(reason: "微信没有打开空的最近项目多选页，已停止选图", preserveScreen: true)
        }
        for (k, id) in saved.enumerated() {
            try PublishAlbum.verifyRecent(saved)
            // Even a photo added earlier can have the same shooting minute. Verify the
            // ID against every asset in that minute before using its label as identity.
            guard let date = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject?.creationDate,
                  let minute = Calendar.current.dateInterval(of: .minute, for: date) else {
                throw PublishFailure(reason: "读不到本单第 \(k + 1) 张照片的拍摄时间")
            }
            let options = PHFetchOptions()
            options.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate < %@", minute.start as NSDate, minute.end as NSDate)
            let matches = PHAsset.fetchAssets(with: options)
            guard matches.count == 1, matches.firstObject?.localIdentifier == id else {
                throw PublishFailure(reason: "微信只能显示到分钟，第 \(k + 1) 张与图库里另一项时间相同，已停止选图")
            }
            let labels = Self.savedTimes([id])
            func target(_ r: ScreenRead) -> ScreenElement? {
                let hits = ScreenLabels.weChatCells(r).filter { cell in labels.contains { cell.label.hasSuffix($0) } }
                return hits.count == 1 ? hits.first : nil
            }
            try s.say("正在选图 \(k + 1)/\(count)")
            guard let cell = target(s.screen) else { throw PublishFailure(reason: "微信最近项目中无法唯一识别本单第 \(k + 1) 张，已停止选图") }
            let isLive = live.indices.contains(k) && live[k]
            if isLive, !ScreenLabels.weChatLiveCell(cell.label) {
                throw PublishFailure(reason: "第 \(k + 1) 张在微信里不是实况照片（读到「\(cell.label.prefix(24))」），已停下，不会当静态图发")
            }
            func chosenHere(_ r: ScreenRead) -> Bool {
                guard let label = target(r)?.label else { return false }
                return label.hasPrefix("No.\(k + 1),") || label.hasPrefix("序号\(k + 1),")
            }
            try await s.tapUntil("打开第 \(k + 1) 张", find: target, changed: { ScreenLabels.weChatInPreview($0) || chosenHere($0) })
            if ScreenLabels.weChatInPreview(s.screen) {
                try await tick(k)
                if isLive { try await keepLive(k, shoot: shoot && live.firstIndex(of: true) == k) }
                try await returnToGrid()
            } else {
                s.record.write("第 \(k + 1) 张在相簿里选中", "点格子直接选中（序号 \(k + 1)），没有打开大图")
            }
            guard let label = target(s.screen)?.label, label.hasPrefix("No.\(k + 1),") || label.hasPrefix("序号\(k + 1),") else {
                throw PublishFailure(reason: "微信选中序号与本单第 \(k + 1) 张不符，已停止选图")
            }
        }
        try PublishAlbum.verifyRecent(saved)
        guard let done = ScreenLabels.weChatDone(s.screen), ScreenLabels.weChatDoneCount(done) == count else {
            let shown = ScreenLabels.weChatDone(s.screen).flatMap(ScreenLabels.weChatDoneCount).map(String.init) ?? "0"
            throw PublishFailure(reason: "微信里选中的是 \(shown) 张，不是 \(count) 张")
        }
        try await s.tapUntil("完成（\(count)）", find: ScreenLabels.weChatDone, changed: { ScreenLabels.weChatComposeField($0) != nil },
                             waitFor: Self.composeMarks)
    }

    /// A WeChat quick-reply popover can arrive on top of the preview. Closing it
    /// returns to the preview, which is a successful close, not a missed Back tap.
    private func returnToGrid() async throws {
        func inGrid(_ r: ScreenRead) -> Bool {
            ScreenLabels.weChatInPicker(r) && !ScreenLabels.weChatCells(r).isEmpty
        }
        func quickReplyClose(_ r: ScreenRead) -> ScreenElement? {
            guard r.appIs(ScreenLabels.weChatApp), !r.elements.contains(where: \.isTextInput),
                  r.has(["Mark as Unread", "标为未读"], roles: ["Button"]),
                  r.has(["Full Screen", "全屏"], roles: ["Button"]) else { return nil }
            return r.first(["Close", "关闭"], roles: ["Button"])
        }
        func previewBack(_ r: ScreenRead) -> ScreenElement? {
            ScreenLabels.weChatInPreview(r) ? r.first(ScreenLabels.back, roles: ["Button"]) : nil
        }
        if quickReplyClose(s.screen) == nil {
            try await s.tapUntil("回到相簿", find: previewBack, changed: { inGrid($0) || quickReplyClose($0) != nil })
        }
        if inGrid(s.screen) { return }
        try await s.tapUntil("收起微信浮窗", find: quickReplyClose, changed: { inGrid($0) || ScreenLabels.weChatInPreview($0) })
        if !inGrid(s.screen) {
            try await s.tapUntil("回到相簿", find: previewBack, changed: inGrid)
        }
    }

    private func tick(_ k: Int) async throws {
        let want = k + 1
        func count(_ r: ScreenRead) -> Int { ScreenLabels.weChatDone(r).flatMap(ScreenLabels.weChatDoneCount) ?? 0 }
        var r = try await s.look("看第 \(want) 张是否已选中")
        for _ in 0..<3 {
            let n = count(r)
            if n == want { return }
            guard n == k else { throw PublishFailure(reason: "微信里选中的是 \(n) 张，不是 \(want) 张") }
            guard let box = r.first(ScreenLabels.weChatCheckBox, roles: ["Button"]) else {
                throw PublishFailure(reason: "找不到第 \(want) 张的勾选框")
            }
            r = try await s.tap(box, "勾选第 \(want) 张")
            for _ in 0..<3 where count(r) == k {
                try await Task.sleep(for: .milliseconds(800))
                r = try await s.look("再看一眼（勾选第 \(want) 张）")
            }
        }
        if count(r) != want { throw PublishFailure(reason: "点了三次勾选框，第 \(want) 张都没有选上") }
    }

    private func keepLive(_ k: Int, shoot: Bool = false) async throws {
        let n = k + 1
        try await turnLiveOn(n)
        #if PUBFLOW_TESTING
        if shoot, let picture = await s.shot("试运行留图：第 \(n) 张的实况预览") {
            try? picture.write(to: s.record.folder.appendingPathComponent("实况-\(n).png"), options: .atomic)
        }
        #endif
    }

    private func turnLiveOn(_ n: Int) async throws {
        var r = try await s.look("看第 \(n) 张的实况开关")
        s.record.write("live-preview-\(n)", r.elements.map { "\($0.role) \"\($0.text)\"" }.joined(separator: "\n"))
        guard let toggle = Self.liveSwitch(r) else {
            s.record.write("live-switch-\(n)", "none found; checked on the compose page")
            return
        }
        s.record.write("live-switch-\(n)", toggle.text)
        guard Self.liveOn(toggle) == false else { return }
        r = try await s.tap(toggle, "打开第 \(n) 张的实况")
        for _ in 0..<3 where Self.liveSwitch(r).flatMap(Self.liveOn) == false {
            try await Task.sleep(for: .milliseconds(800))
            r = try await s.look("再看一眼第 \(n) 张的实况开关")
        }
        if Self.liveSwitch(r).flatMap(Self.liveOn) == false {
            throw PublishFailure(reason: "第 \(n) 张的实况没能打开，已停下，不会当静态图发")
        }
    }

    /// The Live switch on a preview: a button named Live or 实况 (not a photo cell of the strip).
    static func liveSwitch(_ r: ScreenRead) -> ScreenElement? {
        let hits = r.find(ScreenLabels.weChatLive, roles: ["Button"]) + r.find(ScreenLabels.weChatLive, .prefix, roles: ["Button"])
        return hits.first { !ScreenLabels.weChatCellLabel($0.label) }
    }

    /// Whether the switch reads on (its value, or "…selected" at the end of its label as WeChat's other choices do); nil
    /// when it does not say.
    static func liveOn(_ e: ScreenElement) -> Bool? {
        let v = squash(e.value ?? "")
        if ["1", "on", "true", "selected", "已选中", "开", "已开启", "打开"].contains(v) { return true }
        if ["0", "off", "false", "notselected", "未选中", "关", "已关闭", "关闭"].contains(v) { return false }
        let l = squash(e.label)
        if l.hasSuffix("selected") && !l.hasSuffix("notselected") || l.hasSuffix("已选中") || l.hasSuffix("已开启") { return true }
        if l.hasSuffix("notselected") || l.hasSuffix("未选中") || l.hasSuffix("已关闭") || l.contains("off") { return false }
        return nil
    }

    /// Lower case, no spaces: "Not Selected" and "notselected" alike.
    static func squash(_ s: String) -> String { ScreenRead.normal(s).filter { !$0.isWhitespace } }

    /// The compose page shows a Live mark for each Live Photo before the Post button is looked for: none or too few, and
    /// the run stops (never posts a still). What the page lists is kept in the run's record.
    private func checkLiveMarks(_ want: Int) async throws {
        var r = try await s.look("看发表页的实况标记")
        func marks(_ r: ScreenRead) -> [ScreenElement] {
            r.elements.filter { e in
                guard !e.isTextInput else { return false }
                let l = Self.squash(e.label)
                return ScreenLabels.weChatLive.contains { l == Self.squash($0) } || ScreenLabels.weChatLiveCell(e.label)
                    || l.contains("livephoto") || l.contains("实况")
            }
        }
        for _ in 0..<2 where marks(r).count < want {
            try await Task.sleep(for: .seconds(1))
            r = try await s.look("再看一次实况标记")
        }
        s.record.write("live-compose", r.elements.map { "\($0.role) \"\($0.text)\"" }.joined(separator: "\n"))
        let seen = marks(r).count
        guard seen >= want else {
            throw PublishFailure(reason: "微信发表页上只看到 \(seen) 个实况标记，应有 \(want) 个，已停下，不会当静态图发")
        }
    }

    /// The text in WeChat's field, then read back: it goes on only when the field holds the post's text. Poki's paste, a
    /// second try, then the field's own edit menu (long press → 粘贴, the clipboard OneFlow filled while in front). Never
    /// pasted again into a field that already holds the text, nor into one holding something else.
    private func fill(_ text: String) async throws {
        guard !text.isEmpty else { return }
        for attempt in 0..<3 {
            var r = try await s.look(attempt == 0 ? "找文字输入框" : "读回文案")
            for _ in 0..<3 where ScreenLabels.weChatComposeField(r) == nil {
                try await Task.sleep(for: .seconds(2))
                r = try await s.look("再读一次输入框")
            }
            guard let field = ScreenLabels.weChatComposeField(r) else {
                throw PublishFailure(reason: "找不到朋友圈的文字输入框：微信可能改版了")
            }
            if Self.holds(field, text) { return }
            guard Self.isEmpty(field) else {
                throw PublishFailure(reason: "文案没能完整填进去（输入框里的文字和稿子不一致）")
            }
            if attempt < 2 {
                do { try await s.paste(text, into: field, what: "文案") } catch { s.record.write("paste-try-\(attempt + 1)", "\(error)") }
            } else {
                try await pasteFromMenu(field)
            }
        }
        let r = try await s.look("最后读回文案")
        guard let field = ScreenLabels.weChatComposeField(r), Self.holds(field, text) else {
            throw PublishFailure(reason: "文案没能填进去")
        }
    }

    /// Long press on the field, then the edit menu's 粘贴 by element.
    private func pasteFromMenu(_ field: ScreenElement) async throws {
        let r = try await s.act("长按输入框", [.longPress(field.number), .settle(ms: 2000)])
        let menu = ["Paste", "粘贴"]
        var found = r.first(menu, roles: nil)
        if found == nil { found = try await s.look("找「粘贴」").first(menu, roles: nil) }
        guard let paste = found else {
            s.record.write("paste-menu", "no 粘贴 in the edit menu")
            return
        }
        _ = try await s.tap(paste, "点「粘贴」", settleMs: 2500)
    }

    /// What WeChat's field shows (its label, or its value after " = "), spaces and line breaks aside.
    static func fieldText(_ e: ScreenElement) -> String {
        let raw = e.value ?? e.label
        return raw.filter { !$0.isWhitespace && !$0.isNewline }
    }

    static func isEmpty(_ e: ScreenElement) -> Bool {
        let t = fieldText(e)
        return t.isEmpty || ["Saysomething...", "Saysomething…", "这一刻的想法...", "这一刻的想法…"].contains(t)
    }

    /// The field holds the post's text: all of it, or as much as a read shows (PokiCore cuts long labels).
    static func holds(_ e: ScreenElement, _ text: String) -> Bool {
        let want = text.filter { !$0.isWhitespace && !$0.isNewline }
        var have = fieldText(e)
        if have.hasSuffix("…") { have.removeLast() }
        guard have.count >= min(want.count, 12) else { return false }
        return want.hasPrefix(have) || have == want
    }

    private func setVisibility(privately: Bool) async throws {
        let entry = ["Visible To", "谁可以看"]
        let want = privately ? ["Private", "私密", "仅自己可见"] : ["All", "公开"]
        func current(_ r: ScreenRead) -> ScreenElement? { r.first(entry, .prefix, roles: ["Button"]) }
        func isAsWanted(_ r: ScreenRead) -> Bool {
            guard let e = current(r) else { return false }
            let label = ScreenRead.normal(e.label)
            return want.contains { label.contains(ScreenRead.normal($0)) }
        }
        var r = s.screen.complete ? s.screen : try await s.look("找「谁可以看」")
        guard current(r) != nil else { throw PublishFailure(reason: "找不到「谁可以看」：微信可能改版了") }
        if isAsWanted(r) { return }
        try await s.tapUntil("谁可以看", find: current, changed: { $0.has(want, .prefix, roles: ["Button"]) },
                             waitFor: ["Share With", "Don't Share", "部分可见", "不给谁看"])
        try await s.tapUntil(privately ? "仅自己可见" : "公开", find: { $0.first(want, .prefix, roles: ["Button"]) },
                             changed: { r in r.elements.contains { e in
                                 let label = ScreenRead.normal(e.label)
                                 return want.contains { label.hasPrefix(ScreenRead.normal($0)) }
                                     && ["selected", "已选中", "已选定"].contains { label.hasSuffix($0) }
                             } })
        try await s.tapUntil("完成", find: { $0.first(["Done", "完成"], roles: ["Button"]) }, changed: { current($0) != nil },
                             waitFor: Self.locationEntryLabels)
        r = try await s.look("读回谁可以看")
        guard isAsWanted(r) else {
            throw PublishFailure(reason: "「谁可以看」没能设成\(privately ? "仅自己可见" : "公开")（读回：\(current(r)?.label ?? "无")）")
        }
    }

    static func withPlace(_ text: String, _ place: String) -> String {
        let place = place.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !place.isEmpty, !text.contains("📍" + place), !text.contains("📍 " + place) else { return text }
        return text.isEmpty ? "📍" + place : text + "\n📍" + place
    }

    /// The body; the title when the body is empty.
    static func text(_ m: PublisherManifest) -> String {
        let body = m.body.trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? m.title.trimmingCharacters(in: .whitespacesAndNewlines) : body
    }

    /// The Post button (it stays at the top while the keyboard is up): tapped only by `ScriptSession.post`.
    private func findPostElement() throws -> ScreenElement {
        guard let button = s.screen.first(ScreenLabels.weChatPost, roles: ["Button"])
                ?? s.screen.first(ScreenLabels.weChatPost + ["私密发表"], .prefix, roles: ["Button"]) else {
            throw PublishFailure(reason: "找不到「发表」按钮：微信可能改版了")
        }
        return button
    }

    /// Cancel → 「Save current content?」 → Discard; then back out of whatever is left (the picker, a preview).
    func leave() async throws {
        var recoveredPicture = false
        for _ in 0..<6 {
            if s.unsettled { try await s.look("退出：屏幕刚变过，再读一次") }
            let r = s.screen.complete ? s.screen : try await s.look("退出")
            guard r.appIs(ScreenLabels.weChatApp) else { return }
            if r.has(ScreenLabels.weChatCamera, roles: ["Button"]) || ScreenLabels.weChatOnTabs(r) { return }
            if Self.onLocationPage(r) {
                // 所在位置 (its search shows no Cancel): back to the compose page first.
                try await closeLocationPage()
            } else if let button = r.first(ScreenLabels.discard, roles: ["Button"]) {
                try await discard(button)
            } else if r.has(ScreenLabels.back, roles: ["Button"]) {
                try await s.tapUntil("取消", find: { $0.first(ScreenLabels.back, roles: ["Button"]) },
                                     waitFor: ScreenLabels.discard + ScreenLabels.weChatCamera + ScreenLabels.weChatDiscover)
            } else if !recoveredPicture, Self.onWholePicture(r) {
                recoveredPicture = true
                guard try await Self.leaveWholePicture(s) else { return }
            } else {
                return
            }
        }
    }
}
