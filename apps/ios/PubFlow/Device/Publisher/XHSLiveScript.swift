import Foundation
import UIKit

@MainActor
struct XHSLiveScript {
    /// 小红书's official link to 发布作品 (https://pages.xiaohongshu.com/activity/deeplink). The home page's ＋ is not in the
    /// accessibility tree, so there is no way in by launching the app and tapping.
    static let link = URL(string: "xhsdiscover://post")!
    /// The title takes 20 characters at most.
    static let titleLimit = 20
    let s: ScriptSession

    /// `live`: which of the post's photos, in posting order, are Live. Returns what became of the publish button: seen and
    /// left alone, or (only when `posting` and the session `mayPost`) tapped once and the post seen to go.
    func run(job: PublisherJob, count: Int, saved: [String], live: [Bool], privately: Bool, posting: Bool = false) async throws -> PostOutcome {
        try s.say("正在打开小红书")
        try await openPicker()
        OwnNote.opened(String(job.manifest.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.titleLimit)))
        guard count == saved.count else { throw Self.notEmptyPicker }
        let items = try await openRecents(job: job, count: count)
        // A 音乐图集's song is checked before a photo is picked: never a post without it.
        let song = try AlbumSong.song(of: job)
        try await pickPhotos(saved: saved, items: items, live: live)
        if let song, let first = items.first {
            try s.say("正在进入编辑页")
            try await nextToEditor()
            await keep("编辑页", dry: job.manifest.dry)
            try await XHSAlbumMusic(s: s, dry: job.manifest.dry).put(song.url, album: song.album, still: first.still)
        }
        try s.say("正在进入填写页")
        try await nextToPostPage()
        if song != nil {
            // A 音乐图集's post page has one cover and 「Select Cover」; 9 photos in a row there would be an ordinary 图文.
            if !XHSAlbumMusic.onAlbumPostPage(s.screen) { try await Task.sleep(for: .seconds(1.5)); try await s.look("看填写页是不是音乐图集") }
            guard XHSAlbumMusic.onAlbumPostPage(s.screen) else {
                await keep("填写页不是音乐图集", dry: job.manifest.dry)
                throw PublishFailure(reason: "小红书的填写页不是音乐图集（没有「Select Cover」），没有发成普通图文")
            }
            await keep("填写页-音乐图集", dry: job.manifest.dry)
        }
        // Before the text: the line is under the keyboard afterwards.
        let place = job.manifest.place.trimmingCharacters(in: .whitespacesAndNewlines)
        if !place.isEmpty {
            try s.say("正在标记地点")
            try await tagLocation(place)
        }
        // Before the text: the keyboard covers the line afterwards.
        if privately {
            try s.say("正在设为仅自己可见")
            try await setVisibility(privately: true)
        }
        try s.say("正在填标题和正文")
        try await fill(job.manifest)
        try s.say("正在核对发布按钮")
        let button = try await findPostButton(privately: privately)
        if posting {
            try s.say("正在点「\(button.label)」")
            try await s.post(button, "点「\(button.label)」")
            try await confirmPosted()
            OwnNote.closed()
            return .posted(button.label)
        }
        if let picture = await s.shot("发布前留图（给查试运行的人看）") {
            try? picture.write(to: s.record.folder.appendingPathComponent("发布前.png"), options: .atomic)
        }
        s.record.write("ready", "已核对「\(button.label)」，准备取消")
        try s.say("已填好，正在退出")
        try await leave()
        return .stoppedBefore(button.label)
    }

    /// After the publish button: the post page has to go and stay gone on a second read, 小红书 still in front, and no
    /// 「failed」 line on it. Never tapped again; a post that cannot be told is reported as it is (`uncertain`).
    func confirmPosted() async throws {
        var gone = 0
        for _ in 0..<30 {
            try await Task.sleep(for: .seconds(1.5))
            let r = try await s.look("看发布之后")
            guard r.appIs(ScreenLabels.xhsApp) else { continue }
            if r.has(["发布失败", "Failed to publish", "Publish failed", "Failed to post"], .contains, roles: ["StaticText", "Button"]) {
                var failure = PublishFailure(reason: "小红书说发布失败：请在小红书里看一下草稿箱或首页，确认没发出再重发", needsOwner: true)
                failure.uncertain = true
                throw failure
            }
            gone = ScreenLabels.xhsOnPostPage(r) ? 0 : gone + 1
            if gone >= 2 { return }
        }
        var failure = PublishFailure(reason: "点了「发布」，但小红书的填写页一直没有关掉，没能确认发出去了：请先在小红书里看一下，确认没发出再重发", needsOwner: true)
        failure.uncertain = true
        throw failure
    }

    // MARK: Steps

    private func openPicker() async throws {
        let fresh = !s.screen.appIs(ScreenLabels.xhsApp)
        guard try await s.openLink(Self.link, in: ScreenLabels.xhsBundle, fresh: fresh, "打开小红书发布页", ms: 8000) else {
            throw PublishFailure(reason: "打不开小红书的发布页：\(Dev.model) 上可能没装小红书")
        }
        var dropped = false
        for attempt in 0..<4 {
            // iOS may ask first whether OneFlow may open 小红书: Open, by element.
            try await s.answerPrompts("打开小红书")
            let r = s.screen
            if ScreenLabels.xhsLeftoverNote(r) {
                guard !dropped, try await dropOwnLeftover() else { throw PublishFailure.xhsLeftoverNote }
                dropped = true
                guard try await s.openLink(Self.link, in: ScreenLabels.xhsBundle, fresh: true, "重开小红书发布页", ms: 8000) else {
                    throw PublishFailure(reason: "打不开小红书的发布页：\(Dev.model) 上可能没装小红书")
                }
                continue
            }
            if r.appIs(ScreenLabels.xhsApp) {
                if ScreenLabels.xhsInPicker(r) || ScreenLabels.xhsAlbumListOpen(r) { return }
                if r.has(ScreenLabels.xhsLogin, roles: ["Button", "StaticText"]) {
                    throw PublishFailure(reason: "小红书没登录：请在 \(Dev.model) 上登录小红书", needsOwner: true)
                }
            }
            if attempt < 3 { try await s.act("等小红书选图页", [.wait(ms: 1500), .settle(ms: 5000)]) }
        }
        if ScreenLabels.openAppAsked(s.screen) {
            throw PublishFailure(reason: "\(Dev.model) 上一直停在「要打开小红书吗」的提示，点「打开」没有反应")
        }
        if !s.screen.appIs(ScreenLabels.xhsApp) {
            throw PublishFailure(reason: "小红书没有打开（前台是 \(s.screen.app ?? "未知")）")
        }
        throw PublishFailure(reason: "小红书没有进入选图页：链接可能失效，或小红书改版了")
    }

    static let notEmptyPicker = PublishFailure(reason: "小红书没有打开空的最近项目选图页，已停止选图", preserveScreen: true)

    /// On the empty picker: 「全部」 of 最近项目, and the job's pictures as they were saved.
    private func openRecents(job: PublisherJob, count: Int) async throws -> [PublishAlbum.Item] {
        guard s.screen.has(ScreenLabels.albumSwitcher, roles: ["Button"]),
              !ScreenLabels.xhsAlbumListOpen(s.screen), !ScreenLabels.xhsChosen(s.screen, 1) else { throw Self.notEmptyPicker }
        if let all = s.screen.first(ScreenLabels.xhsAllTab, roles: ["Button"]) {
            try await s.tap(all, "查看最近项目的全部照片")
        }
        return try PublishAlbum.items(for: job, platform: "xhs", count: count)
    }

    func pickInRecents(job: PublisherJob, saved: [String], live: [Bool]) async throws {
        let items = try await openRecents(job: job, count: saved.count)
        try await pickPhotos(saved: saved, items: items, live: live)
    }

    private func pickPhotos(saved: [String], items: [PublishAlbum.Item], live: [Bool]) async throws {
        let count = saved.count
        var grid = PickerGrid()
        for k in saved.indices {
            let n = k + 1
            try s.say("正在选图 \(n)/\(count)")
            let target = n == 1 ? try await firstCell(count: count, items: items, grid: &grid)
                                : try await nextCell(number: n, items: items, grid: &grid)
            try PublishAlbum.verifyRecent(saved, checkOrder: true)
            let preceding = s.screen.first([String(n - 1)], roles: ["Button"])?.frame
            try await s.tap(target, "选第 \(n) 张", settleMs: 0)
            func confirmed(_ r: ScreenRead) -> Bool {
                guard let chip = r.first([String(n)], roles: ["Button"])?.frame else { return false }
                if chip == target.frame { return true }
                // Rednote sometimes scrolls the grid as the selected strip grows.
                // The new number must move with the preceding numbered photo.
                guard let preceding, let anchor = r.first([String(n - 1)], roles: ["Button"])?.frame,
                      chip.minX == target.frame.minX, anchor.minX == preceding.minX else { return false }
                return abs((chip.midY - anchor.midY) - (target.frame.midY - preceding.midY)) < 3
            }
            // The tap left no trace at all: the cell's circle still open where it was, no number n on any circle and no
            // 「Selected<n>」 in the strip below.
            func untouched(_ r: ScreenRead) -> Bool {
                ScreenLabels.xhsOpenCircles(r).contains { $0.frame == target.frame } && !ScreenLabels.xhsChosen(r, n)
            }
            func signature(_ r: ScreenRead) -> String { r.elements.map { "\($0.role) \($0.label) \($0.frame)" }.joined(separator: "|") }
            var read = s.screen
            for attempt in 0..<2 {
                if attempt == 1 {
                    guard untouched(read) else { break }
                    try await Task.sleep(for: .milliseconds(500))
                    let still = try await s.look("确认第 \(n) 张没点上")
                    guard untouched(still), signature(still) == signature(read) else { read = still; break }
                    try PublishAlbum.verifyRecent(saved, checkOrder: true)
                    s.record.write("restart-input", "第 \(n) 张点了没反应（格子还空着、没有序号），只重连点按，再点一次")
                    do { try await s.driver.recoverInput() }
                    catch { throw PublishFailure(reason: "点按连接没有恢复：\(error)", preserveScreen: true) }
                    let cell = ScreenLabels.xhsOpenCircles(still).first { $0.frame == target.frame } ?? target
                    try await s.tap(cell, "再选第 \(n) 张", settleMs: 0)
                    read = s.screen
                }
                let deadline = ContinuousClock.now + .seconds(8)
                while !confirmed(read), ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(250))
                    read = try await s.look("核对选中序号 \(n)")
                }
                if confirmed(read) { break }
            }
            guard confirmed(read) else {
                throw PublishFailure(reason: "小红书未确认本单第 \(n) 张已选中，已停止选图")
            }
            // A Live one shows LIVE in its cell once chosen: none means it went in as a still.
            if k < live.count, live[k], !ScreenLabels.xhsShowsLive(read, n),
               !ScreenLabels.xhsShowsLive(try await s.look("看第 \(n) 张的实况标"), n) {
                throw PublishFailure(reason: "第 \(n) 张选进去后没有实况标（LIVE），已停下，不会当静态图发")
            }
        }
        // Confirm the selected sequence actually ends at the newest edge of All.
        // A visually identical older copy outside this job cannot satisfy that anchor.
        _ = try await s.act("核对最近项目末尾", [.swipe(grid.ascending ? "up" : "down"), .settle(ms: 700)])
        let read = try await s.look("核对最后一张已选缩略图")
        let cells = self.grid(in: read)
        guard (grid.ascending ? cells.last : cells.first)?.label == String(count), !ScreenLabels.xhsChosen(read, count + 1) else {
            throw PublishFailure(reason: "小红书选中序号与最近项目末尾不符，已停止选图")
        }
        // Each photo sat where the job's order puts it and looked like its file, each next to the one before, and the run
        // ends at the newest edge: the selection is the job's. The library is checked once more.
        try PublishAlbum.verifyRecent(saved, checkOrder: true)
    }

    private func grid(in read: ScreenRead) -> [ScreenElement] {
        let numbered = read.elements.filter { $0.role == "Button" && Int($0.label) != nil }
        return (ScreenLabels.xhsOpenCircles(read) + numbered).sorted(by: ScreenElement.onScreenOrder)
    }

    /// Which way 最近项目 runs (the newest at the end, as on the iPad, or first) and the last picture of it, with where
    /// the cells and the numbers were when it was taken: a picture is taken again when they moved, and after every drag.
    private struct PickerGrid {
        var ascending = true
        var picture: (data: Data, cells: [CGRect], numbers: [String: CGRect], fromRead: Bool)?
    }

    /// The chosen photos' numbers and where they are.
    private func numbers(_ read: ScreenRead) -> [String: CGRect] {
        let chips = read.elements.filter { $0.role == "Button" && Int($0.label) != nil }
        return Dictionary(chips.map { ($0.label, $0.frame) }, uniquingKeysWith: { first, _ in first })
    }

    private func same(_ cells: [CGRect], _ numbers: [String: CGRect], as read: ScreenRead) -> Bool {
        guard grid(in: read).map(\.frame) == cells else { return false }
        let now = self.numbers(read)
        return numbers.allSatisfy { now[$0.key] == $0.value }
    }

    /// The grid's column pitch (three columns on the iPad and the iPhone: 278 and 134 points).
    private func pitch(_ cells: [ScreenElement]) -> (pitch: CGFloat, columns: Int) {
        let width = UIScreen.main.bounds.width
        let xs = Set(cells.map { $0.frame.midX.rounded() }).sorted()
        let gap = zip(xs, xs.dropFirst()).map { $1 - $0 }.filter { $0 > 40 }.min()
        let columns = max(1, Int((width / (gap ?? width / 3)).rounded()))
        return (width / CGFloat(columns), columns)
    }

    private func underTabs(_ cell: ScreenElement, _ read: ScreenRead) -> Bool {
        guard let ceiling = ScreenLabels.xhsPickerCeiling(read) else { return false }
        return cell.frame.minY < ceiling + 2
    }

    /// The open circle at a column and about a row's height (circle centres), if 小红书 lists it.
    private func cell(_ read: ScreenRead, column: Int, y: CGFloat, pitch: CGFloat) -> ScreenElement? {
        ScreenLabels.xhsOpenCircles(read).first { Int(floor($0.frame.midX / pitch)) == column && abs($0.frame.midY - y) < pitch / 3 }
    }

    /// The job's first photo: the end where 最近项目 opens holds the last; the first is count − 1 cells before it. The grid
    /// is dragged (coming to rest, so it moves as far as the finger went, less 小红书's slop) until that cell is in the top
    /// listed row; each drag's real move is read off the rows, which repeat every pitch.
    private func firstCell(count: Int, items: [PublishAlbum.Item], grid g: inout PickerGrid) async throws -> ScreenElement {
        let why = "在最近项目中找本单第 1 张"
        var read = s.screen
        var anchor: (cell: ScreenElement, ascending: Bool)?
        for attempt in 0..<2 {
            read = try await s.look("核对最近项目末尾（本单第 \(count) 张）")
            let circles = ScreenLabels.xhsOpenCircles(read)
            guard let last = circles.last, let first = circles.first else { break }
            if try await looks(last, number: count, items: items, read: read, grid: &g) == .same {
                anchor = (last, true)
            } else if try await looks(first, number: count, items: items, read: read, grid: &g) == .same {
                anchor = (first, false)
            }
            if anchor != nil { break }
            // Not at the newest end (it opens there): a flick toward it stops at the end itself.
            if attempt == 0 { _ = try await s.act("回到最近项目末尾", [.swipe("up"), .settle(ms: 700)]) }
        }
        guard let anchor else {
            throw PublishFailure(reason: "小红书最近项目末尾不是本单最后一张（第 \(count) 张），已停止选图")
        }
        g.ascending = anchor.ascending
        let (p, columns) = pitch(grid(in: read))
        let end = Int(floor(anchor.cell.frame.midX / p))
        let index = anchor.ascending ? end - (count - 1) : end + (count - 1)
        let row = Int(floor(Double(index) / Double(columns)))
        let column = index - row * columns
        var y = anchor.cell.frame.midY + CGFloat(row) * p
        for _ in 0..<(count / columns + 6) {
            var covered = false
            if let hit = cell(read, column: column, y: y, pitch: p) {
                if underTabs(hit, read) {
                    covered = true
                    s.record.write("第 1 张在分类标签下", "格子 (\(Int(hit.frame.midX)),\(Int(hit.frame.midY))) 被「全部 · 实况图」那一排挡着，先往下拖")
                } else {
                    switch try await looks(hit, number: 1, items: items, read: read, grid: &g) {
                    case .same: return hit
                    case .different: throw PublishFailure(reason: "小红书最近项目里本单第 1 张的位置上不是这张图，已停止选图")
                    case .hidden: break
                    }
                }
            }
            let rows = grid(in: read).map(\.frame.midY)
            guard let top = rows.min(), let bottom = rows.max() else { break }
            if y > top - p / 3, y < bottom + p / 3, cell(read, column: column, y: y, pitch: p) == nil {
                throw PublishFailure(reason: "小红书最近项目中算不准本单第 1 张在哪一格，已停止选图")
            }
            // Its row to the top listed row (the newest first: the bottom one), so the next ones show below it.
            var d = (anchor.ascending ? top : bottom) - y
            if abs(d) < p * 0.3 { d = d < 0 ? -p * 0.5 : p * 0.5 }
            // Under the tabs: down, out from under them.
            if covered { d = max(d, p * 0.5) }
            d = min(1.75 * p, max(-1.5 * p, d))
            if abs(d.remainder(dividingBy: p)) < p * 0.2 { d += d > 0 ? p * 0.25 : -p * 0.25 }
            let moved = try await drag(by: d, read: read, pitch: p, grid: &g, why)
            read = s.screen
            y += moved
        }
        throw PublishFailure(reason: "小红书最近项目中翻不到本单第 1 张，已停止选图")
    }

    /// The cell after the one numbered n − 1 (the next column, else the first of the next row), dragged into view by a row
    /// when it is off the listed rows or partly hidden.
    private func nextCell(number n: Int, items: [PublishAlbum.Item], grid g: inout PickerGrid) async throws -> ScreenElement {
        var read = s.screen
        for attempt in 0..<5 {
            let cells = grid(in: read)
            let (p, columns) = pitch(cells)
            guard let chip = cells.last(where: { $0.label == String(n - 1) }) else {
                if attempt == 0 { read = try await s.look("找第 \(n - 1) 张的序号"); continue }
                throw PublishFailure(reason: "小红书选图页上看不到第 \(n - 1) 张的序号，已停止选图")
            }
            var column = Int(floor(chip.frame.midX / p)) + (g.ascending ? 1 : -1), y = chip.frame.midY
            if column >= columns { column = 0; y += p } else if column < 0 { column = columns - 1; y -= p }
            let rows = cells.map(\.frame.midY)
            var d: CGFloat?
            if let hit = cell(read, column: column, y: y, pitch: p) {
                if underTabs(hit, read) { d = p * 0.5 } else {
                    switch try await looks(hit, number: n, items: items, read: read, grid: &g) {
                    case .same: return hit
                    case .different: throw PublishFailure(reason: "小红书最近项目里本单第 \(n) 张的位置上不是这张图，已停止选图")
                    case .hidden: d = hit.frame.midY > UIScreen.main.bounds.height / 2 ? -p * 0.5 : p * 0.5
                    }
                }
                read = s.screen
            } else if let bottom = rows.max(), y > bottom - p / 3 {
                d = -max(p * 0.5, y - bottom)
            } else if let top = rows.min(), y < top + p / 3 {
                d = max(p * 0.5, top - y)
            }
            guard let d else { throw PublishFailure(reason: "小红书最近项目中第 \(n - 1) 张后面那一格不见了，已停止选图") }
            _ = try await drag(by: min(1.2 * p, max(-1.2 * p, d)), read: read, pitch: p, grid: &g, "在最近项目中找本单第 \(n) 张")
            read = s.screen
        }
        throw PublishFailure(reason: "小红书最近项目中翻不到本单第 \(n) 张，已停止选图")
    }

    private func drag(by d: CGFloat, read: ScreenRead, pitch p: CGFloat, grid g: inout PickerGrid, _ why: String) async throws -> CGFloat {
        // The picture before it is of another screen, however the cells read after.
        g.picture = nil
        let cells = grid(in: read)
        guard let before = cells.first?.frame.midY, let top = cells.map(\.frame.minY).min(), let low = cells.map(\.frame.minY).max() else {
            throw PublishFailure(reason: "小红书选图页上没有照片格子，已停止选图")
        }
        let floor = ScreenLabels.xhsPickerFloor(read) ?? UIScreen.main.bounds.height
        let ceiling = ScreenLabels.xhsPickerCeiling(read) ?? 0
        let x = p / 2, from = d > 0 ? max(top + p * 0.4, ceiling + p * 0.25) : min(low + p * 0.15, floor - p * 0.15)
        let after = grid(in: try await s.act(why, [.drag(fromX: x, fromY: from, toX: x, toY: from + d), .settle(ms: 700)]))
        guard let now = after.first?.frame.midY else {
            throw PublishFailure(reason: "小红书选图页拖动后没有照片格子，已停止选图")
        }
        // Not moved at all (a drag of whole rows would read as moved by them).
        if after.map(\.frame) == cells.map(\.frame) { return 0 }
        return d + (now - (before + d)).remainder(dividingBy: p)
    }

    private enum Likeness { case same, different, hidden }

    private func looks(_ cell: ScreenElement, number: Int, items: [PublishAlbum.Item], read: ScreenRead, grid g: inout PickerGrid) async throws -> Likeness {
        let cells = grid(in: read).map(\.frame), chips = numbers(read)
        if g.picture.map({ !same($0.cells, $0.numbers, as: read) }) ?? true {
            if let jpeg = s.currentJPEG, let shown = s.currentJPEGScreen, same(grid(in: shown).map(\.frame), numbers(shown), as: read) {
                g.picture = (jpeg, cells, chips, true)
            } else {
                g.picture = (try await screenshot(), cells, chips, false)
            }
        }
        guard let taken = g.picture else { return .hidden }
        var score = RecentThumbnail.cellScore(picture: taken.data, read: read, circle: cell, expected: items[number - 1].still)
        if let found = score, !found.close, taken.fromRead {
            let picture = try await screenshot()
            g.picture = (picture, cells, chips, false)
            score = RecentThumbnail.cellScore(picture: picture, read: read, circle: cell, expected: items[number - 1].still)
        }
        let at = "(\(Int(cell.frame.midX)),\(Int(cell.frame.midY)))"
        guard let score else {
            s.record.write("第 \(number) 张缩略图", "格子 \(at) 露出的太少，没比")
            return .hidden
        }
        s.record.write("第 \(number) 张缩略图", "格子 \(at)：平均差 \(String(format: "%.1f", score.mean))，差得多的 \(score.far * 100 / max(1, score.count))%")
        return score.close ? .same : .different
    }

    private func screenshot() async throws -> Data {
        let started = ContinuousClock.now
        do {
            let picture = try await s.driver.screenshotPreview()
            s.record.write("选图页截图", s.driver.shotNote)
            s.note(why: "选图页（比对这一屏的缩略图）", took: ContinuousClock.now - started, got: true)
            return picture
        } catch {
            s.record.write("选图页截图", s.driver.shotNote)
            s.note(why: "选图页（比对这一屏的缩略图）", took: ContinuousClock.now - started, got: false)
            throw error
        }
    }

    /// Next on the picker → the editor (Close, Filter, Text…, Next): the picker gone, the post page not yet there.
    private func nextToEditor() async throws {
        func inEditor(_ r: ScreenRead) -> Bool {
            r.appIs(ScreenLabels.xhsApp) && !ScreenLabels.xhsInPicker(r) && !ScreenLabels.xhsOnPostPage(r)
                && r.has(ScreenLabels.xhsNext, roles: ["Button"])
        }
        try await s.answerPrompts("进入编辑页")
        try await s.tapUntil("下一步（进编辑页）", find: { $0.first(ScreenLabels.xhsNext, roles: ["Button"]) }, changed: inEditor, settleMs: 5000)
        guard inEditor(s.screen) else { throw PublishFailure(reason: "小红书没有进入编辑页") }
    }

    func keep(_ step: String, dry: Bool) async {
        guard dry, let picture = await s.shot("试运行留图：\(step)") else { return }
        s.shots += 1
        s.record.keep(picture, String(format: "%02d-", s.shots) + step + ".png")
    }

    /// Next (picker) → editor → Next → the page with the title and body fields.
    private func nextToPostPage() async throws {
        for _ in 0..<3 {
            // The page may have turned while the list of elements is still the old page's: read again before judging.
            if s.unsettled { try await s.look("看是不是已到填写页") }
            if ScreenLabels.xhsOnPostPage(s.screen) { return }
            try await s.answerPrompts("进入填写页")
            try await s.tapUntil("下一步", find: { $0.first(ScreenLabels.xhsNext, roles: ["Button"]) }, settleMs: 5000)
        }
        guard ScreenLabels.xhsOnPostPage(s.screen) else {
            throw PublishFailure(reason: "小红书没有进入填写页：找不到标题输入框")
        }
    }

    // MARK: 标记地点

    private func locationLine(_ r: ScreenRead) -> ScreenElement? { Self.locationLine(r) }

    static func locationLine(_ r: ScreenRead) -> ScreenElement? {
        r.first(["标记地点", "Tag Location", "Add location", "添加地点"], .prefix, roles: ["Button"])
            ?? r.first(["Tag Location", "标记地点"], .contains, roles: ["Button"])
    }

    /// The post page shows `place` tagged, as itself or as its city, prefecture … (新城 → 新城市, 新城地区): the model's
    /// finish check on the iPad.
    static func placeIs(_ r: ScreenRead, _ place: String) -> Bool {
        guard let line = locationLine(r) else { return false }
        return acceptedNames(placeQuery(place)).contains { line.label.hasSuffix($0) }
    }

    /// What the place is searched as: the last part of a "青山 小镇" kind of name.
    static func placeQuery(_ place: String) -> String {
        place.split(whereSeparator: \.isWhitespace).last.map(String.init) ?? place
    }

    /// A search result row: "新城市, 区县 | 新城市新城市, 新城" → "新城市".
    static func resultName(_ label: String) -> String? {
        guard label.contains(" | "), let comma = label.range(of: ", ") else { return nil }
        return String(label[..<comma.lowerBound]).trimmingCharacters(in: .whitespaces)
    }

    static func acceptedNames(_ query: String) -> [String] {
        [query] + ["市", "地区", "县", "区", "州", "自治州", "镇", "乡"].map { query + $0 }.filter { $0 != query }
    }

    /// The best result row for `query`: its exact name first, then as a city, and so on.
    func locationRow(_ r: ScreenRead, _ query: String) -> (ScreenElement, String)? {
        let rows = r.elements.filter { $0.role == "StaticText" || $0.role == "Cell" || $0.role == "Button" }
            .compactMap { e in Self.resultName(e.label).map { (e, $0) } }
        for name in Self.acceptedNames(query) {
            if let hit = rows.first(where: { ScreenRead.normal($0.1) == ScreenRead.normal(name) }) { return hit }
        }
        return nil
    }

    /// 标记地点 → Search → the place typed → the row with its very name (or as a city: 新城 → 新城市) → Next → read back. One
    /// not found stops the run and says so; a place near the iPad is never picked in its stead.
    private func tagLocation(_ place: String) async throws {
        var r = s.screen.complete ? s.screen : try await s.look("找「标记地点」")
        guard let line = locationLine(r) else { throw PublishFailure(reason: "找不到小红书的「标记地点」：小红书可能改版了") }
        let query = Self.placeQuery(place)
        if Self.acceptedNames(query).contains(where: { line.label.hasSuffix($0) }) { return }
        let sheetOpen = Self.locationSheetOpen
        try await s.tapUntil("标记地点", find: locationLine, changed: sheetOpen)
        let searchTab = { (r: ScreenRead) in r.first(["Search", "搜索"], roles: ["StaticText", "Button"]) }
        guard searchTab(s.screen) != nil else {
            try await closeLocationSheet()
            throw PublishFailure(reason: "小红书的地点页找不到「搜索」：小红书可能改版了")
        }
        try await s.tapUntil("地点搜索", find: searchTab, changed: { $0.has(["search", "Search", "搜索"], roles: ["Key"]) || searchTab($0) == nil })
        // The place, then (none of the results being it) as a city: 新城 lists only 新城路 and the like, 新城市 lists 新城市.
        var tries = [query]
        if !["市", "县", "区", "州", "镇", "乡"].contains(where: { query.hasSuffix($0) }) { tries.append("市") }
        var hit: (ScreenElement, String)?
        let searchText = { (r: ScreenRead) in r.elements.first { $0.role == "TextField" || $0.role == "SearchField" }.map(Self.fieldText) ?? "" }
        for (i, part) in tries.enumerated() {
            let why = i == 0 ? "搜地点「\(query)」" : "搜地点「\(query)市」"
            r = try await s.act(why, [.type(part), .settle(ms: 3000)])
            var resend = r.did.first?.outcome == .notSent
            if !resend, r.did.first?.outcome == .unknown {
                let before = tries.prefix(i).joined()
                if !r.complete { r = try await s.look("看「\(part)」打进去没有") }
                resend = searchText(r) == before
            }
            if resend { r = try await s.act(why + "（再发一次）", [.type(part), .settle(ms: 3000)]) }
            if !r.complete || locationRow(r, query) == nil { r = try await s.look("看地点搜索结果") }
            hit = locationRow(r, query)
            if hit != nil { break }
        }
        guard let (_, name) = hit else {
            try await closeLocationSheet()
            throw PublishFailure(reason: "小红书搜不到地点「\(place)」（只搜到名字里带它的路、店之类），已停下，没有发。可以在 OneFlow 里把地点改成小红书搜得到的名字（比如加上「市」），或去掉地点再发",
                                 needsOwner: true)
        }
        let done = { (r: ScreenRead) in sheetOpen(r) ? r.first(["Next", "下一步", "Done", "完成"], roles: ["StaticText", "Button"]) : nil }
        let applied = { (r: ScreenRead) in self.locationLine(r)?.label.hasSuffix(name) == true }
        let row = { (screen: ScreenRead) -> ScreenElement? in
            guard let (row, found) = self.locationRow(screen, query), found == name else { return nil }
            return row
        }
        r = try await s.tapUntil("选地点「\(name)」", find: row, changed: { applied($0) || done($0) != nil }, settleMs: 3000)
        for round in 0..<2 where !applied(r) {
            if !r.complete { r = try await s.look("找地点「下一步」") }
            if round > 0 {
                guard let again = row(r) else { break }
                _ = try await s.tap(again, "再选一次地点「\(name)」", settleMs: 3000)
                r = try await s.look("再选地点后找「下一步」")
            }
            guard let next = done(r) else { break }
            _ = try await s.tap(next, "地点「下一步」", settleMs: 3000)
            r = try await s.look("点地点「下一步」之后")
        }
        r = try await s.look("读回地点")
        guard let set = locationLine(r), set.label.hasSuffix(name) else {
            if sheetOpen(r) { try await closeLocationSheet() }
            throw PublishFailure(reason: "「标记地点」没能设成「\(name)」（读回来是「\(locationLine(r)?.label ?? "看不到")」）")
        }
    }

    enum OwnNote {
        private static let key = "pfXHSOwnNote"
        private static let mark = "open:"
        static var title: String? {
            guard let value = UserDefaults.standard.string(forKey: key), value.hasPrefix(mark) else { return nil }
            return String(value.dropFirst(mark.count))
        }
        static func opened(_ title: String) { UserDefaults.standard.set(mark + title, forKey: key) }
        static func closed() { UserDefaults.standard.removeObject(forKey: key) }
    }

    /// 「继续编辑图文笔记？」: a note left unsent. One this device's runs did not leave (`OwnNote`) is not touched at all: no
    /// Edit, nothing saved or deleted, and the post stops as blocked (the caller). One they left is opened: it is that note when
    /// 小红书 gives the empty picker instead (its pictures, the run's copies, are deleted after each run) or its title is the
    /// one typed; that one is left without saving. Anything else stays open as Edit showed it, and is never opened again.
    /// True when the prompt is gone.
    func dropOwnLeftover() async throws -> Bool {
        guard let mine = OwnNote.title else {
            s.record.write("上次没发完的那篇", "不是这台发布机留下的，没有点开，原样留着")
            return false
        }
        guard let edit = s.screen.first(["Edit", "编辑", "继续编辑"], roles: ["Button"]) else { return false }
        try await s.tap(edit, "打开这台发布机上次没发完的那篇", settleMs: 4000)
        var r = try await s.look("看上次那篇的标题")
        if Self.notePage(r) == Self.editorPage {
            for attempt in 0..<2 where !ScreenLabels.xhsOnPostPage(r) {
                guard let next = r.first(ScreenLabels.xhsNext, roles: ["Button"]) else { break }
                try await s.tap(next, attempt == 0 ? "下一步（看上次那篇的标题）" : "再点一次下一步（看上次那篇的标题）", settleMs: 3000)
                for _ in 0..<8 {
                    r = try await s.look("等上次那篇的填写页")
                    if ScreenLabels.xhsOnPostPage(r) { break }
                    try await Task.sleep(for: .seconds(2))
                }
            }
        }
        if ScreenLabels.xhsInPicker(r), !ScreenLabels.xhsChosen(r, 1) {
            s.record.write("上次没发完的那篇", "打不开了（图已不在），小红书给了空的选图页")
            OwnNote.closed()
            return true
        }
        let title = ScreenLabels.xhsTitleField(r).map(Self.fieldText) ?? ""
        s.record.write("上次没发完的那篇", title.isEmpty ? "读不到标题" : title)
        // Unread is not another note: it stays this device's, left as it is, for the next try.
        guard !title.isEmpty else { return false }
        // `fieldText` drops the spaces; the title kept has them («OneFlow 试运行 音乐图集 18 »).
        guard title == mine.filter({ !$0.isWhitespace && !$0.isNewline }) else {
            s.record.write("上次没发完的那篇", "标题对不上这台发布机打的「\(mine)」，原样留着")
            OwnNote.closed()
            return false
        }
        guard try await leave() == .out else { return false }
        let after = try await s.look("看上次那篇退出没有")
        return !ScreenLabels.xhsOnPostPage(after) && !ScreenLabels.xhsLeftoverNote(after)
    }

    static func notePage(_ r: ScreenRead) -> String? {
        if ScreenLabels.xhsLeftoverNote(r) { return "「继续编辑笔记」的提示" }
        if r.has(ScreenLabels.discard, roles: ["Button", "StaticText"]) { return "问存不存草稿的提示" }
        if r.has(ScreenLabels.xhsQuitQuestion, .contains, roles: ["StaticText"]) { return "问退不退出发布的提示" }
        if locationSheetOpen(r) { return "「标记地点」页" }
        if r.has(ScreenLabels.xhsVisibilityChoices, roles: ["StaticText", "Button"]) { return "「谁可以看」页" }
        if ScreenLabels.xhsOnPostPage(r) { return "填写页" }
        if ScreenLabels.xhsInPicker(r) || ScreenLabels.xhsAlbumListOpen(r) { return "选图页" }
        if XHSAlbumMusic.inVideoPicker(r) { return "选视频页" }
        if XHSAlbumMusic.panelOpen(r) { return "配乐面板" }
        if r.has(["Filter", "滤镜"], roles: ["Button"]), r.has(ScreenLabels.xhsNext, roles: ["Button", "StaticText"]) { return editorPage }
        return nil
    }

    static let editorPage = "编辑图片页"

    /// 标记地点's sheet: Nearby (附近) beside its search.
    static func locationSheetOpen(_ r: ScreenRead) -> Bool { r.has(["Nearby", "附近"], roles: ["StaticText", "Button", "Other"]) }

    @discardableResult
    private func closeLocationSheet() async throws -> Bool {
        _ = try await s.act("关掉地点页", [.back, .settle(ms: 2500)])
        var r = try await s.look("看地点页关了没有")
        if !Self.locationSheetOpen(r) { return true }
        if let hide = r.first(["Hide keyboard", "隐藏键盘"], roles: ["Key", "Button"]) {
            try await s.tap(hide, "收起地点页的键盘", settleMs: 1500)
            r = try await s.look("收起键盘后看地点页")
        }
        if Self.locationSheetOpen(r), let cancel = r.first(["Cancel", "取消", "Close", "关闭"], roles: ["Button", "StaticText"]) {
            try await s.tap(cancel, "点地点页的「\(cancel.label)」", settleMs: 2000)
            r = try await s.look("看地点页关了没有")
        }
        if Self.locationSheetOpen(r),
           let row = r.elements.first(where: { ["StaticText", "Cell", "Button"].contains($0.role) && Self.resultName($0.label) != nil }) {
            try await s.tap(row, "选个地点好关掉地点页（这篇不存）", settleMs: 2500)
            r = try await s.look("看地点页关了没有")
            if Self.locationSheetOpen(r), let next = r.first(["Next", "下一步", "Done", "完成"], roles: ["StaticText", "Button"]) {
                try await s.tap(next, "点地点页的「\(next.label)」关掉它（这篇不存）", settleMs: 2500)
                r = try await s.look("看地点页关了没有")
            }
        }
        let closed = !Self.locationSheetOpen(r)
        s.record.write("地点页", closed ? "已关掉" : "关不掉")
        return closed
    }

    /// The 谁可以看 line, not while its choices are open.
    private func visibilityLine(_ r: ScreenRead) -> ScreenElement? {
        guard !r.has(ScreenLabels.xhsVisibilityChoices, roles: ["StaticText", "Button"]) else { return nil }
        return r.first(ScreenLabels.xhsVisibility, roles: ["StaticText", "Button"])
    }

    func visibilityIs(_ r: ScreenRead, private wanted: Bool) -> Bool {
        guard let e = visibilityLine(r) else { return false }
        return r.find(wanted ? ScreenLabels.xhsPrivate : ScreenLabels.xhsPublic, roles: [e.role]).contains { $0.number == e.number }
    }

    func pictureShowsVisibility(private wanted: Bool) async -> Bool {
        guard let picture = await PictureText.screen(s, "核对谁可以看（这一行的元素文字不跟着变）") else { return false }
        return await Self.picture(picture, showsPrivate: wanted)
    }

    static func picture(_ picture: Data, showsPrivate wanted: Bool) async -> Bool {
        let mine = wanted ? ScreenLabels.xhsPrivate : ScreenLabels.xhsPublic
        let other = wanted ? ScreenLabels.xhsPublic : ScreenLabels.xhsPrivate
        return await PictureText.shows(picture, mine, not: other)
    }

    /// 谁可以看: the line → its choices → Private → read back. A post that is not as asked is never left as it is.
    private func setVisibility(privately: Bool) async throws {
        var r = s.screen.complete ? s.screen : try await s.look("找「谁可以看」")
        guard visibilityLine(r) != nil else { throw PublishFailure(reason: "找不到小红书的「谁可以看」：小红书可能改版了") }
        if visibilityIs(r, private: privately) { return }
        try await s.tapUntil("谁可以看", find: visibilityLine, changed: { $0.has(ScreenLabels.xhsVisibilityChoices, roles: ["StaticText", "Button"]) })
        let want = privately ? ScreenLabels.xhsPrivate : ScreenLabels.xhsPublic
        try await s.tapUntil(privately ? "仅自己可见" : "公开", find: { $0.first(want, roles: ["StaticText", "Button"]) },
                             changed: { visibilityLine($0) != nil })
        r = try await s.look("读回谁可以看")
        var shown = visibilityIs(r, private: privately)
        if !shown, visibilityLine(r) != nil { shown = await pictureShowsVisibility(private: privately) }
        guard shown else {
            throw PublishFailure(reason: "「谁可以看」没能设成\(privately ? "仅自己可见" : "公开")（读回来是「\(visibilityLine(r)?.label ?? "看不到")」）")
        }
    }

    private func fill(_ m: PublisherManifest) async throws {
        let title = String(m.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.titleLimit))
        let body = Self.bodyText(m)
        if !title.isEmpty {
            try await put(title, what: "标题", find: ScreenLabels.xhsTitleField, other: ScreenLabels.xhsBodyField, otherWant: nil)
        }
        if !body.isEmpty {
            try await put(body, what: "正文", find: ScreenLabels.xhsBodyField, other: ScreenLabels.xhsTitleField, otherWant: title.isEmpty ? nil : title)
        }
        let suggest = !body.isEmpty && m.platforms[Platform.xhs.rawValue]?.suggest != false
        if !body.isEmpty, !m.tags.isEmpty || suggest {
            try await leaveBody("点标题收起话题联想")
        }
        if suggest {
            try s.say("正在挑推荐话题")
            _ = try await XHSTopics(s: s).add(m, body: ScreenLabels.xhsBodyField) {
                try await leaveBody("点标题，让「话题」按钮出来")
            }
        }
        // The keyboard covers the publish button: close it with its Done.
        try await closeKeyboard()
    }

    private func put(_ text: String, what: String, find: (ScreenRead) -> ScreenElement?, other: (ScreenRead) -> ScreenElement?,
                     otherWant: String?) async throws {
        var r = try await s.look("找\(what)输入框")
        guard let first = find(r) else { throw PublishFailure(reason: "找不到小红书的\(what)输入框：小红书可能改版了") }
        if Self.holds(first, text) { return }
        guard Self.isEmpty(first) else { throw PublishFailure(reason: "\(what)输入框里已经有别的字，没有往里填") }
        // Focus it, and let the keyboard and the page settle before anything is aimed at it.
        r = try await s.tap(first, "点\(what)输入框", settleMs: 2500)
        r = try await focus(what, find: find)
        // Where it sits once focused: a filled field may read as its text only, and is found again by its place.
        let spot = find(r)?.frame
        func locate(_ r: ScreenRead) -> ScreenElement? {
            if let f = find(r) { return f }
            guard let spot else { return nil }
            return r.elements.filter(\.isTextInput).first { abs($0.frame.midY - spot.midY) < 6 && abs($0.frame.minX - spot.minX) < 6 }
        }
        let otherBefore = other(r).map(Self.fieldText)
        func check(_ r: ScreenRead) throws -> Bool {
            if let o = other(r), Self.fieldText(o) != otherBefore, !(otherWant.map { Self.holds(o, $0) } ?? Self.isEmpty(o)) {
                throw PublishFailure(reason: "\(what)填到了别的输入框里，已停下，没有保存")
            }
            guard let f = locate(r) else { throw PublishFailure(reason: "找不到小红书的\(what)输入框：小红书可能改版了") }
            if Self.holds(f, text) { return true }
            guard Self.isEmpty(f) else { throw PublishFailure(reason: "\(what)没能完整填进去（输入框里的字和稿子不一致）") }
            return false
        }
        for attempt in 0..<3 {
            guard let field = locate(r) else { throw PublishFailure(reason: "找不到小红书的\(what)输入框：小红书可能改版了") }
            if attempt < 2, editMenuPaste(r) == nil {
                do { try await s.paste(text, into: field, what: what) } catch { s.record.write("paste-try-\(attempt + 1)", "\(error)") }
            } else {
                try await pasteFromMenu(text, into: field, what: what)
            }
            r = try await s.look("读回\(what)")
            if locate(r) == nil { r = try await s.look("再看\(what)输入框") }
            if try check(r) { return }
        }
        throw PublishFailure(reason: "\(what)没能填进去")
    }

    private func focus(_ what: String, find: (ScreenRead) -> ScreenElement?) async throws -> ScreenRead {
        func keyboard(_ r: ScreenRead) -> Bool {
            r.elements.contains { $0.role == "Key" } || r.has(ScreenLabels.keyboardDone, roles: ["Button", "Key"])
        }
        var r = s.screen
        var before: CGRect?
        let deadline = ContinuousClock.now + .seconds(4)
        repeat {
            try await Task.sleep(for: .milliseconds(300))
            r = try await s.look("\(what)输入框聚焦后")
            let at = find(r)?.frame
            if keyboard(r), let at, at == before { return r }
            before = keyboard(r) ? at : nil
        } while ContinuousClock.now < deadline
        s.record.write("聚焦", "\(what)：4 秒内没等到键盘和输入框都不再动，按最后一次读到的位置填")
        return r
    }

    /// The field's own edit menu: the text on the clipboard through the device's services (never what was there before),
    /// a long press on the field, then 粘贴 by element, the menu given a few seconds to show (it came after Poki gave up).
    private func pasteFromMenu(_ text: String, into field: ScreenElement, what: String) async throws {
        guard await s.driver.setClipboard(text) else {
            s.record.write("paste-menu", "the clipboard could not be set through the device's services (\(what))")
            return
        }
        var r = s.screen
        if editMenuPaste(r) == nil {
            r = try await s.act("长按\(what)输入框", [.longPress(field.number), .settle(ms: 2000)])
        }
        var paste = editMenuPaste(r)
        for _ in 0..<2 where paste == nil {
            try await Task.sleep(for: .seconds(1))
            r = try await s.look("找「粘贴」（\(what)）")
            paste = editMenuPaste(r)
        }
        guard let paste else {
            s.record.write("paste-menu", "no Paste in the edit menu (\(what))")
            return
        }
        try await s.tap(paste, "点「粘贴」（\(what)）", settleMs: 2500)
    }

    private func editMenuPaste(_ r: ScreenRead) -> ScreenElement? {
        // The Chinese keyboard also has a permanent 粘贴 key. Only the field's edit menu is relevant here.
        let labels = ["Paste", "粘贴"]
        if let item = r.first(labels, roles: ["MenuItem", "StaticText"]) { return item }
        guard r.has(["Cut", "Copy", "Select", "Select All", "剪切", "拷贝", "选择", "全选"]) else { return nil }
        return r.first(labels, roles: ["Button"])
    }

    private func leaveBody(_ why: String) async throws {
        guard let t = ScreenLabels.xhsTitleField(s.screen) else { return }
        let middle = CGPoint(x: t.frame.midX, y: t.frame.midY)
        let covered = ScreenLabels.xhsBodyField(s.screen).map { $0.frame.contains(middle) } ?? false
        let r = try await s.tap(t, why, settleMs: 2000)
        guard covered, XHSTopics.topicButton(r) == nil, let done = r.first(ScreenLabels.keyboardDone, roles: ["Button"]) else { return }
        try await s.tap(done, "点标题落进了正文，点「完成」收起键盘", settleMs: 2000)
    }

    private func closeKeyboard() async throws {
        try await Task.sleep(for: .milliseconds(500))
        try await s.look("收起键盘之前")
        if let done = s.screen.first(ScreenLabels.keyboardDone, roles: ["Button"]) ?? s.screen.first(ScreenLabels.keyboardDone, roles: ["Key"]) {
            try await s.tap(done, "收起键盘", settleMs: 3000)
        }
    }

    static func fieldText(_ e: ScreenElement) -> String {
        let text = (e.value ?? e.label).replacingOccurrences(of: #"(#[^#\[\]\s]+)\[[^\[\]#]{1,12}\]#"#, with: "$1",
                                                             options: .regularExpression)
        return text.filter { !$0.isWhitespace && !$0.isNewline }
    }

    static func isEmpty(_ e: ScreenElement) -> Bool {
        if let v = e.value {
            let t = ScreenRead.normal(v.filter { !$0.isWhitespace && !$0.isNewline })
            return t.isEmpty || ScreenLabels.xhsPlaceholders.contains(t)
        }
        let t = ScreenRead.normal(e.label.filter { !$0.isWhitespace && !$0.isNewline })
        return t.isEmpty || ScreenLabels.xhsPlaceholders.contains(t) || ScreenLabels.xhsFieldDescriptions.contains { t.contains($0) }
    }

    /// The field holds the text: all of it, or as much as a read shows (PokiCore cuts long labels).
    static func holds(_ e: ScreenElement, _ text: String) -> Bool {
        let want = text.filter { !$0.isWhitespace && !$0.isNewline }
        var have = fieldText(e)
        if have.hasSuffix("…") { have.removeLast() }
        guard have.count >= min(want.count, 12) else { return false }
        return want.hasPrefix(have) || have == want
    }

    /// The same, or the text with topics after it that the post did not have (小红书's suggestions, `XHSTopics`).
    static func holdsWithTopics(_ e: ScreenElement, _ text: String) -> Bool {
        if holds(e, text) { return true }
        let want = text.filter { !$0.isWhitespace && !$0.isNewline }
        let have = fieldText(e)
        return have.hasPrefix(want) && have.dropFirst(want.count).hasPrefix("#")
    }

    /// The body, then the tags as #tag text.
    static func bodyText(_ m: PublisherManifest) -> String {
        let body = m.body.trimmingCharacters(in: .whitespacesAndNewlines)
        let tags = m.tags.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "#＃ ")) }.filter { !$0.isEmpty }.map { "#" + $0 }
        guard !tags.isEmpty else { return body }
        return body.isEmpty ? tags.joined(separator: " ") : body + "\n" + tags.joined(separator: " ")
    }

    /// The publish button (tapped only by `ScriptSession.post`); 谁可以看 read again once the keyboard is gone.
    private func findPostButton(privately: Bool) async throws -> ScreenElement {
        var r = try await s.look("找「发布」按钮")
        if r.first(ScreenLabels.xhsPost, roles: ["Button"]) == nil, r.has(ScreenLabels.keyboardDone, roles: ["Button"]) {
            try await closeKeyboard()
            r = try await s.look("再找「发布」按钮")
        }
        if r.first(ScreenLabels.xhsPost, roles: ["Button"]) == nil, let title = ScreenLabels.xhsTitleField(r) {
            try await s.tap(title, "点标题收起话题联想", settleMs: 2000)
            try await closeKeyboard()
            r = try await s.look("收起话题联想后找「发布」按钮")
        }
        if r.first(ScreenLabels.xhsPost, roles: ["Button"]) == nil, !r.has(ScreenLabels.keyboardDone, roles: ["Button"]),
           let body = ScreenLabels.xhsBodyField(r) {
            try await s.tap(body, "点正文，让键盘上方出现「完成」", settleMs: 2000)
            try await closeKeyboard()
            r = try await s.look("从正文收起键盘后找「发布」按钮")
        }
        guard let button = r.first(ScreenLabels.xhsPost, roles: ["Button"]) else {
            throw PublishFailure(reason: "找不到小红书的「发布」按钮：小红书可能改版了")
        }
        if privately, !visibilityIs(r, private: true), !(await pictureShowsVisibility(private: true)) {
            throw PublishFailure(reason: "填完文字后「谁可以看」读回来不是仅自己可见（是「\(visibilityLine(r)?.label ?? "看不到")」）")
        }
        return button
    }

    /// Where leaving got to: out of the note (小红书 in front on none of its pages; `OwnNote` cleared), still on one of
    /// its pages (`notePage`), or another app or an iOS question in front, so it cannot be told.
    enum Left: Equatable {
        case out
        case stuck(String)
        case unseen(String)
    }

    /// Post page (Poki's back: no back button in the tree) → editor Close → picker close → close → 小红书's home; a save
    /// prompt is answered with don't save, an iOS question with no.
    @discardableResult
    func leave() async throws -> Left {
        for _ in 0..<9 {
            if s.unsettled { try await s.look("退出：屏幕刚变过，再读一次") }
            let r = try await named(s.screen.complete ? s.screen : try await s.look("退出"))
            guard r.appIs(ScreenLabels.xhsApp) || ScreenLabels.openAppAsked(r) else { return .unseen(Self.front(r)) }
            if ScreenLabels.openAppAsked(r) || r.has(ScreenLabels.declinePaste, roles: ["Button"]) {
                try await s.answerPrompts("退出", open: false)
                if ScreenLabels.openAppAsked(s.screen) { return .unseen("系统的「要打开小红书吗」提示一直在") }
                continue
            }
            if r.has(ScreenLabels.discard, roles: ["Button", "StaticText"]) {
                try await s.tapUntil("不存草稿", find: { $0.first(ScreenLabels.discard, roles: ["Button", "StaticText"]) })
                continue
            }
            if r.has(ScreenLabels.xhsQuitQuestion, .contains, roles: ["StaticText"]), r.first(ScreenLabels.xhsQuit, roles: ["Button"]) != nil {
                try await s.tapUntil("退出发布（选好的图不要了）", find: { $0.first(ScreenLabels.xhsQuit, roles: ["Button"]) })
                continue
            }
            if Self.locationSheetOpen(r) {
                guard try await closeLocationSheet() else { return .stuck("「标记地点」页") }
                continue
            }
            if r.has(ScreenLabels.xhsVisibilityChoices, roles: ["StaticText", "Button"]) || ScreenLabels.xhsOnPostPage(r) {
                let menu = ScreenLabels.xhsOnPostPage(r) && !r.has(ScreenLabels.back, roles: ["Button"])
                try await s.act("返回", [.back, .settle(ms: 3000)])
                _ = try await s.look("返回之后")
                if menu, ScreenLabels.xhsOnPostPage(s.screen) {
                    _ = try await s.tapText(["Back", "返回"], "菜单里的「Back」：回到编辑页，不存草稿（这个菜单不在元素树里，按文字点）")
                }
                continue
            }
            if XHSAlbumMusic.panelOpen(r), r.first(ScreenLabels.back, roles: ["Button"]) == nil {
                guard try await XHSAlbumMusic.dragPanelDown(s) else { return .stuck("配乐面板") }
                continue
            }
            guard let back = r.first(ScreenLabels.back, roles: ["Button"]) else { return outOrStuck(r) }
            if Self.notePage(r) == Self.editorPage {
                try await closeEditor(back)
                continue
            }
            try await s.tapUntil("返回", find: { $0.first(ScreenLabels.back, roles: ["Button"]) })
        }
        return outOrStuck(try await named(s.screen.complete ? s.screen : try await s.look("退出之后")))
    }

    private func closeEditor(_ close: ScreenElement) async throws {
        let discard = ["Discard", "放弃", "不保存", "不保留"]
        for attempt in 0..<2 {
            let target = attempt == 0 ? close : (s.screen.first(ScreenLabels.back, roles: ["Button"]) ?? close)
            let r = try await s.tap(target, attempt == 0 ? "返回（编辑页的 Close）" : "再点一次 Close（上一下没打开菜单）", settleMs: 1500)
            // Out of the editor, or a prompt in the tree: `leave` goes on from there.
            if r.fresh || r.screenChanged == true || r.has(ScreenLabels.discard, roles: ["Button", "StaticText"]) { return }
            if try await s.tapText(discard, "不存草稿（编辑页 Close 的菜单不在元素树里，按文字点）") != nil { return }
        }
    }

    private func named(_ r: ScreenRead) async throws -> ScreenRead {
        var r = r
        for _ in 0..<2 where !Self.frontKnown(r) { r = try await s.look("读不出前台是哪个 App，再读一次") }
        return r
    }

    static func frontKnown(_ r: ScreenRead) -> Bool { r.app.map { ScreenRead.normal($0) != "unknown" && !$0.isEmpty } ?? false }

    static func front(_ r: ScreenRead) -> String { frontKnown(r) ? "前台是\(r.app ?? "")" : "读不出前台是哪个 App" }

    private func outOrStuck(_ r: ScreenRead) -> Left {
        guard r.appIs(ScreenLabels.xhsApp) else { return .unseen(Self.front(r)) }
        if let page = Self.notePage(r) {
            s.record.write("退出", "还停在\(page)")
            return .stuck(page)
        }
        OwnNote.closed()
        return .out
    }
}
