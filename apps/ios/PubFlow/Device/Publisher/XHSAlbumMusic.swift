import Foundation
import UIKit

@MainActor
struct XHSAlbumMusic {
    let s: ScriptSession

    /// The editor's song button, read off the picture when the tree leaves it out.
    static let addMusic = ["Add Music", "添加音乐", "选择音乐"]
    /// The panel's tabs (the Chinese ones are a guess: the iPad is in English).
    static let tabs = ["Trends", "Collects", "Local", "推荐", "收藏", "本地"]
    static let localTab = ["Local", "本地"]
    static let entries: [AlbumSong.Way: [String]] = [
        .upload: ["Import Audio", "导入音频", "上传音乐", "导入音乐"],
        .extract: ["Extract audio", "提取音频", "从视频提取", "视频提取", "选择视频并提取音频"],
    ]
    static let extractButton = ["Extract audio from video", "从视频中提取音频", "提取视频中的音频", "提取音频", "提取视频中的声音"]
    static let close = ["Close", "关闭"]
    /// What the editor's song button says once a song is on, beside its name.
    static let songOn = ["Pause", "Play", "暂停", "播放"]

    func put(_ music: URL, album: PublisherManifest.Album, still: URL) async throws {
        // The video is as long as the file (not what the manifest says).
        let seconds = await AlbumSong.seconds(music)
        var missing: [String] = []
        var video: String?
        for way in AlbumSong.ways {
            try s.say("正在配乐：\(way.name)")
            try await openLocal()
            guard s.screen.first(Self.entries[way] ?? [], roles: Self.textRoles) != nil else {
                missing.append(way.name)
                s.record.write("no-entry", "小红书配乐面板的本地里找不到「\(way.name)」")
                continue
            }
            // Saved only now, after the photos were picked from 最近项目 by their order: the newest in the video picker.
            if video == nil { video = try await AlbumSong.saveVideo(music: music, still: still) }
            try await s.tapUntil("点「\(way.name)」", find: { $0.first(Self.entries[way] ?? [], roles: Self.textRoles) },
                                 changed: Self.inVideoPicker, settleMs: 5000)
            if let video { try AlbumSong.verifyNewest(video) }
            try await pickVideo(seconds: seconds)
            try s.say("正在从视频里提取配乐")
            try await s.tapUntil("从视频提取音频", find: { $0.first(Self.extractButton, roles: ["Button"]) },
                                 changed: { Self.panelOpen($0) && !Self.inVideoPicker($0) }, settleMs: 8000)
            try await closePanel()
            try await confirmSong()
            try await turnOnSlides()
            return
        }
        throw PublishFailure(reason: "小红书的配乐面板里找不到「\(missing.joined(separator: "」「"))」，没有发成没有配乐的图集")
    }

    private static let textRoles = ["StaticText", "Button", "Cell"]

    static func panelOpen(_ r: ScreenRead) -> Bool {
        r.elements.filter { ["StaticText", "Button"].contains($0.role) && tabs.contains($0.label) }.count >= 2
    }

    static func inVideoPicker(_ r: ScreenRead) -> Bool { r.has(extractButton, roles: ["Button"]) }

    private static func onLocal(_ r: ScreenRead) -> Bool {
        panelOpen(r) && entries.values.contains { r.has($0, roles: textRoles) }
    }

    /// The music panel on 本地: 「Add Music」 by element where the tree has it, else by its words in the picture.
    private func openLocal() async throws {
        if !Self.panelOpen(s.screen) { try await s.look("看配乐面板开没开") }
        for _ in 0..<2 where !Self.panelOpen(s.screen) {
            if let button = s.screen.first(Self.addMusic, .contains, roles: Self.textRoles) {
                try await s.tap(button, "打开配乐面板", settleMs: 4000)
            } else if try await s.tapText(Self.addMusic, "打开配乐面板（「Add Music」不在元素树里，按文字点）") == nil {
                break
            }
            if !Self.panelOpen(s.screen) { try await Task.sleep(for: .seconds(2)); try await s.look("等配乐面板") }
        }
        guard Self.panelOpen(s.screen) else {
            throw PublishFailure(reason: "小红书编辑页上找不到「Add Music」，打不开配乐面板，没有发成没有配乐的图集")
        }
        if !Self.onLocal(s.screen) {
            try await s.tapUntil("切到配乐面板的「本地」", find: { $0.first(Self.localTab, roles: Self.textRoles) },
                                 changed: Self.onLocal, settleMs: 3000)
        }
    }

    /// The song's video in the picker: the one whose length reads as the song's, the last such (the picker opens at its
    /// end, where the newest are; `verifyNewest` said the newest is the song's), by the circle above its length.
    private func pickVideo(seconds: Double) async throws {
        let lengths = s.screen.elements.filter { $0.role == "StaticText" && Self.clock($0.label) != nil }
        let mine = lengths.filter { abs((Self.clock($0.label) ?? -9) - seconds) <= 1 }
        guard let length = mine.max(by: { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }) else {
            s.record.write("no-video", "song \(seconds) s; lengths on screen: \(lengths.map(\.label))")
            throw PublishFailure(reason: "小红书的选视频页里找不到刚存的配乐视频（\(VideoClock.minute(seconds))），没有选别的视频")
        }
        let circles = s.screen.elements.filter { $0.role == "Button" && ScreenRead.normal($0.label).hasPrefix("capa photo") }
        guard let circle = circles.filter({ abs($0.frame.maxX - length.frame.maxX) < 40 && $0.frame.minY < length.frame.minY })
            .max(by: { $0.frame.minY < $1.frame.minY }) else {
            throw PublishFailure(reason: "小红书的选视频页里，配乐视频（\(length.label)）上没有可点的圆圈")
        }
        try await s.tap(circle, "选刚存的配乐视频（\(length.label)）", settleMs: 2500)
    }

    /// "1:04" → 64.
    static func clock(_ text: String) -> Double? {
        let parts = text.trimmingCharacters(in: .whitespaces).split(separator: ":")
        guard (2...3).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }), parts.last?.count == 2 else { return nil }
        return parts.compactMap { Double($0) }.reduce(0) { $0 * 60 + $1 }
    }

    /// 「Close」 while the panel is up closes it; on the editor the same button leaves for the picker, so only then.
    private func closePanel() async throws {
        if !Self.panelOpen(s.screen) { try await s.look("看配乐面板还在不在") }
        guard Self.panelOpen(s.screen) else { return }
        guard s.screen.first(Self.close, roles: ["Button"]) != nil else {
            guard try await Self.dragPanelDown(s) else { throw PublishFailure(reason: "小红书的配乐面板关不上") }
            return
        }
        try await s.tapUntil("关上配乐面板", find: { $0.first(Self.close, roles: ["Button"]) }, changed: { !Self.panelOpen($0) }, settleMs: 3000)
    }

    static func dragPanelDown(_ s: ScriptSession) async throws -> Bool {
        for attempt in 0..<2 where panelOpen(s.screen) {
            let tabTop = s.screen.elements.filter { ["StaticText", "Button"].contains($0.role) && tabs.contains($0.label) }.map(\.frame.minY).min()
            guard let tabTop else { break }
            let top = s.screen.elements.filter { $0.frame.maxY <= tabTop && $0.frame.minY > tabTop - 80 }.map(\.frame.minY).min() ?? tabTop
            let x = UIScreen.main.bounds.width / 2, from = max(0, top - 12)
            _ = try await s.act(attempt == 0 ? "下拉关上配乐面板（没有「关闭」）" : "再下拉一次配乐面板",
                                [.drag(fromX: x, fromY: from, toX: x, toY: UIScreen.main.bounds.height - 20), .settle(ms: 2000)])
            if panelOpen(s.screen) { try await s.look("看配乐面板关了没有") }
        }
        return !panelOpen(s.screen)
    }

    /// The editor shows the song on: its button no longer says 「Add Music」 and reads 「… | Pause」 (picture only, as the button).
    private func confirmSong() async throws {
        try await s.look("看配乐配上没有")
        guard let picture = await PictureText.screen(s, "核对配乐配上没有（按钮上的歌只画在画面上）"),
              await PictureText.shows(picture, Self.songOn, not: Self.addMusic) else {
            await keep("没配上配乐")
            throw PublishFailure(reason: "提取了配乐，但编辑页上没看到配上的歌（还写着「Add Music」），没有发成没有配乐的图集")
        }
        await keep("配上配乐")
    }

    // MARK: Slides

    static let slidesSwitch = "capa slides switch"
    static let slidesName = "音乐图集"
    static let albumCover = ["Select Cover", "选择封面", "选封面", "修改封面"]

    static func slides(_ r: ScreenRead) -> ScreenElement? {
        r.elements.first { $0.role == "Button" && (ScreenRead.normal($0.label).hasPrefix(slidesSwitch) || $0.label.hasPrefix(slidesName)) }
    }

    /// On, off, or nil when the switch is not on the screen.
    static func slidesOn(_ r: ScreenRead) -> Bool? {
        guard let e = slides(r) else { return nil }
        if e.label.hasPrefix(slidesName) {
            // 「音乐图集未开启」 when off; on, anything else it says (「音乐图集已开启」 is not yet seen).
            return !["未开启", "未打开", "已关闭"].contains { e.label.contains($0) }
        }
        let words = ScreenRead.normal(e.label).split(separator: " ")
        if words.contains("on") { return true }
        if words.contains("off") { return false }
        return nil
    }

    static func onAlbumPostPage(_ r: ScreenRead) -> Bool { r.has(albumCover, roles: ["Button", "StaticText"]) }

    static func ownSongName(_ line: String) -> Bool {
        line.range(of: #"(?i)audio|音频|\d{4,6}-\d{2}"#, options: .regularExpression) != nil
    }

    private func turnOnSlides() async throws {
        try s.say("正在打开 Slides（音乐图集）")
        if Self.slidesOn(s.screen) == nil { try await s.look("找 Slides 开关") }
        for attempt in 0..<2 {
            guard Self.slidesOn(s.screen) == false, let button = Self.slides(s.screen) else { break }
            try await s.tap(button, attempt == 0 ? "打开 Slides（音乐图集）" : "再点一次 Slides（点过 8 秒仍是关着的）", settleMs: 2500)
            for _ in 0..<4 where Self.slidesOn(s.screen) != true {
                try await Task.sleep(for: .seconds(2))
                try await s.look("看 Slides 开了没有")
            }
        }
        guard let on = Self.slidesOn(s.screen) else {
            await keep("找不到Slides")
            throw PublishFailure(reason: "小红书编辑页右上角找不到「Slides」开关，没有发成普通图文")
        }
        guard on else {
            await keep("Slides没打开")
            throw PublishFailure(reason: "点了小红书编辑页的「Slides」，它还是关着的，没有发成普通图文")
        }
        try await confirmOwnSong()
        await keep("打开Slides-音乐图集")
        #if PUBFLOW_TESTING
        if s.dryRun {
            try s.say("音乐图集在播")
            try await Task.sleep(for: .seconds(10))
            try await s.look("音乐图集在播")
            await keep("音乐图集在播")
        }
        #endif
    }

    private func confirmOwnSong() async throws {
        for k in 0..<4 {
            if k > 0 { try await Task.sleep(for: .seconds(1.5)) }
            try await s.look("看 Slides 打开后还是不是自己的配乐")
            guard let picture = await PictureText.screen(s, "核对 Slides 后还是自己的配乐（歌名只画在画面上）") else { continue }
            let lines = await PictureText.lines(picture)
            if lines.contains(where: Self.ownSongName) { return }
            s.record.write("slides-song", lines.prefix(16).joined(separator: " / "))
        }
        await keep("Slides后不是自己的配乐")
        throw PublishFailure(reason: "打开 Slides 后，编辑页上看不到自己的配乐（可能换成了小红书曲库的歌），没有发出")
    }

    private func keep(_ step: String) async {
        await XHSLiveScript(s: s).keep(step)
    }
}
