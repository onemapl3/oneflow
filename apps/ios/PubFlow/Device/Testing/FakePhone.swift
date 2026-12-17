#if PUBFLOW_TESTING
import Foundation
import Photos
import PokiCore
import UIKit

final class FakePhone: HTTPTransport, @unchecked Sendable {
    static var enabled: Bool {
        #if targetEnvironment(simulator)
        return ProcessInfo.processInfo.arguments.contains("-pfFakePhone")
        #else
        return false
        #endif
    }

    static let shared = FakePhone()

    private static let slowKeys = ProcessInfo.processInfo.arguments.contains("-pfFakeSlowKeys")
    private static let fieldShift = ProcessInfo.processInfo.arguments.contains("-pfFakeFieldShift")
    private static let iPhone = ProcessInfo.processInfo.arguments.contains("-pfFakeIPhone")
    /// Taps before this are lost (`-pfFakeSlowKeys`).
    private var busyUntil: Date?
    private var keyboardMenu = false
    /// The # at the end came from 「Topic」: a name it listed, once typed out whole, becomes that topic however the keys came
    /// in (Poki types in bursts, after the first of which the list is for what was typed).
    private var hashFromButton = false
    /// The keys of one name were cut short already (once a run).
    private var slowCut = false
    /// Topics 小红书 has besides those 「Topic」 lists: a word typed after the # lists those that begin with it.
    private static let known = ["林间小路"]

    struct Node {
        var role: String
        var label: String
        var value: String? = nil
        var frame: CGRect
        var id: String
        var drawnOnly = false
    }

    enum Page: String {
        case home, oneflow
        case xhsHome, xhsProfile, xhsPicker, xhsAlbums, xhsEditor, xhsMusic, xhsVideoPicker, xhsPost, xhsVisibility
        case xhsPlace
        case wcChats, wcMe, wcDiscover, wcMoments, wcSheet, wcPicker, wcAlbums, wcCompose, wcVisibility
        case wcPreview
        case wcPlace
        case wcViewer
    }

    static let size = CGSize(width: 402, height: 874)
    private let lock = NSLock()
    private var page: Page = .oneflow
    private var xhsAlbum = "最近项目"
    private var wcAlbum = "最近项目"
    private var chosen: [Int] = []
    private var title = ""
    private var body = ""
    private var moment = ""
    private var xhsPrivate = false
    private var wcPrivate = false
    private var wcVisibilityPick = false
    private var wcLeft: Page? = UserDefaults.standard.string(forKey: "pfFakeWeChat") == "viewer" ? .wcViewer : nil
    /// The picker cell whose preview is open.
    private var wcPreviewing = 0
    /// The compose page's 所在位置 ("" none).
    private var wcPlace = ""
    /// 小红书's 标记地点 ("" none); its sheet's search (nil not opened) and the row chosen there before Next.
    private var xhsPlace = ""
    private var xhsQuery: String?
    private var xhsPick = ""
    private var topicRows: [String]?
    private var topicsFromButton = false
    private var topicNames: [String] = []
    private var keysHidden = false
    /// What 「Topic」 lists: 树叶 is in the demo post's text, the rest is not about it.
    private static let suggested = [("秋季风光", "198.6M views"), ("树叶", "1.3M views"), ("初冬日记", "52.3M views"),
                                    ("舞台演出", "58.8M views")]
    private let placeRows: [String] = UserDefaults.standard.stringArray(forKey: "pfFakePlaces")
        ?? ["示例广场, 100m | 测试区域 A", "示范路地铁站, 300m | 测试区域 B", "示例图书馆, 1.2km | 测试区域 C"]
    private var focused: String?
    /// The clipboard as WDA holds it (base64), and the edit menu a long press on a field opens (its 粘贴 item).
    private var clipboard = ""
    private var pasteMenu: CGRect?
    private(set) var posted = false
    private(set) var log: [String] = []
    /// 音乐图集: the panel's tab, the audios in 本地 (newest first, with their lengths), the song on the photos, the video chosen.
    private var musicTab = "Trends"
    private static let oldAudios = [("AudioDemo-03", "4:22"), ("AudioDemo-02", "2:12"), ("AudioDemo-01", "0:59")]
    private var audios = FakePhone.oldAudios
    private var song: String?
    private var slides = false
    private var editorMenu = false
    private var quitAsk = false
    private var videoChosen: Int?
    private static let ownVideos = ["0:57", "0:30", "4:10", "0:16"]

    /// The pictures OneFlow saved into 「OneFlow 发布」 (the real album on the simulator), at least one.
    private var albumCount: Int {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "localizedTitle = %@", ScreenLabels.album)
        guard let album = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: options).firstObject else { return 3 }
        return max(1, PHAsset.fetchAssets(in: album, options: nil).count)
    }

    private var recent: [PHAsset] {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 24
        let found = PHAsset.fetchAssets(with: .image, options: options)
        return (0..<found.count).map { found.object(at: $0) }.reversed()
    }
    private var shown: [String: UIImage] = [:]

    private var older: Int { 31 + (3 - (31 + recent.count) % 3 + 1) % 3 }
    /// Where the grid is: 0 at the newest end, more toward the older pictures (points).
    private var pickerOffset = 0.0
    private static let gridTop = 140.0, stripTop = 760.0
    private static let stripBand = iPhone ? 20.0 : 0
    private static let gridBottom = iPhone ? 591.0 : 642.0
    private var cell: Double { Self.size.width / 3 }
    private var pickerRows: Int { (older + recent.count + 2) / 3 }
    private var pickerMaxOffset: Double { max(0, Double(pickerRows) * cell - (Self.gridBottom - Self.gridTop)) }

    /// A move on 最近项目: a drag that stops moves it as far as the finger went; a flick carries it three screens.
    private func scrollPicker(by dy: Double, resting: Bool) {
        let move = resting ? dy : (dy > 0 ? 1 : -1) * 3 * Self.size.height
        pickerOffset = min(pickerMaxOffset, max(0, pickerOffset + move))
        log.append("\(resting ? "drag" : "flick") \(Int(dy)) → offset \(Int(pickerOffset))")
    }

    /// A grid picture as 小红书 shows it: the photo filling its square, cut from the middle.
    private func thumbnail(_ asset: PHAsset) -> UIImage? {
        if let image = shown[asset.localIdentifier] { return image }
        let options = PHImageRequestOptions()
        options.isSynchronous = true
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .exact
        var out: UIImage?
        PHImageManager.default().requestImage(for: asset, targetSize: CGSize(width: 512, height: 512), contentMode: .aspectFill,
                                              options: options) { image, _ in out = image }
        shown[asset.localIdentifier] = out
        return out
    }

    // MARK: The iPad's times

    private static let latency: (pickerTree: Double, tree: Double, shot: Double)? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-pfFakeLatency"), i + 1 < args.count else { return nil }
        let ms = args[i + 1].split(separator: ",").compactMap { Double($0) }
        guard ms.count == 3 else { return nil }
        return (ms[0] / 1000, ms[1] / 1000, ms[2] / 1000)
    }()
    private var counts = (trees: 0, pickerTrees: 0, shots: 0, pickerShots: 0, taps: 0, lockTrees: 0)

    private static let native: String? = {
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-pfFakeNative"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }()
    private var treeAnswer: (at: Date, xml: String, inputs: Int)?
    private var inputs = 0
    private var dropTap: Int? = { let n = UserDefaults.standard.integer(forKey: "pfFakeDropTap"); return n > 0 ? n : nil }()

    /// The reads, screenshots and taps the fake phone answered since `reset`, for the run's record.
    var countsLine: String {
        lock.withLock {
            "读树 \(counts.trees) 次（选图页 \(counts.pickerTrees)），锁屏检查另读树 \(counts.lockTrees) 次，截图 \(counts.shots) 张（选图页 \(counts.pickerShots)），点按 \(counts.taps) 次"
                + (Self.latency.map { "；按 iPad 的时间：选图页读树 \(Int($0.pickerTree * 1000)) ms，别的页 \(Int($0.tree * 1000)) ms，截图 \(Int($0.shot * 1000)) ms" } ?? "")
                + (Self.native.map { "；读树缓存照 \($0 == "old" ? "12-10 之前" : "12-10 之后")" } ?? "")
        }
    }

    /// Waits as the device would before answering `key`. A tree the native services would answer from their cache comes
    /// back here (`-pfFakeNative`), as it was when read.
    private func wait(for key: String) async -> (cached: String?, lockRead: Bool) {
        let (onPicker, cached, lockRead) = lock.withLock { () -> (Bool, String?, Bool) in
            let picker = page == .xhsPicker
            var cached: String?
            var lockRead = false
            switch key {
            case "GET /source":
                if let a = treeAnswer, Self.native != nil, Date().timeIntervalSince(a.at) < 0.15, Self.native == "old" || a.inputs == inputs {
                    cached = a.xml
                } else {
                    counts.trees += 1; if picker { counts.pickerTrees += 1 }
                }
            case "GET /wda/locked":
                let recent = treeAnswer.map { Date().timeIntervalSince($0.at) < (Self.native == "old" ? 0.15 : 2) } ?? false
                lockRead = Self.native != nil && !recent
                if lockRead { counts.lockTrees += 1 }
            case "GET /screenshot": counts.shots += 1; if picker { counts.pickerShots += 1 }
            case "POST /wda/tap", "POST /actions", "POST /wda/touchAndHold", "POST /wda/pressAndDragWithVelocity",
                 "POST /wda/dragfromtoforduration", "POST /wda/keys":
                counts.taps += 1
            default: break
            }
            return (picker, cached, lockRead)
        }
        if cached != nil { return (cached, false) }
        guard let l = Self.latency else { return (nil, lockRead) }
        let seconds: Double
        switch key {
        case "GET /source", "GET /wda/activeAppInfo": seconds = onPicker ? l.pickerTree : l.tree
        case "GET /wda/locked" where lockRead: seconds = onPicker ? l.pickerTree : l.tree
        case "GET /screenshot": seconds = l.shot
        default: return (nil, false)
        }
        try? await Task.sleep(for: .seconds(seconds))
        return (nil, lockRead)
    }

    // MARK: HTTPTransport

    func send(method: String, url: URL, body: Data?, timeout: Double) async throws -> (status: Int, body: Data) {
        var parts = url.path.split(separator: "/").map(String.init)
        if parts.first == "session", parts.count >= 2 { parts.removeFirst(2) }
        var element: String?
        if parts.first == "element", parts.count >= 3 { element = parts[1]; parts.remove(at: 1) }
        let path = parts.isEmpty ? "/session" : "/" + parts.joined(separator: "/")
        let input = body.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let key = "\(method) \(path)"
        if Self.slowKeys, ["POST /wda/tap", "POST /actions", "POST /wda/touchAndHold"].contains(key),
           let until = lock.withLock({ busyUntil.flatMap { $0 > Date() ? $0 : nil } }) {
            lock.withLock { log.append("tap lost: the runner is still on the keys") }
            try? await Task.sleep(for: .seconds(until.timeIntervalSinceNow))
            return (200, try JSONSerialization.data(withJSONObject: ["value": NSNull()], options: [.fragmentsAllowed]))
        }
        let startedInputs = lock.withLock { inputs }
        let (cached, lockRead) = await wait(for: key)
        do {
            let value = try lock.withLock { () throws -> Any in
                if let cached { return cached }
                let value = try answer(key, input, element)
                if key == "GET /source", let xml = value as? String { treeAnswer = (Date(), xml, startedInputs) }
                // The lock check is a tree read there, and what the next reads may be answered with.
                if lockRead { treeAnswer = (Date(), xml(), startedInputs) }
                if method == "POST", !["/session", "/appium/settings"].contains(path) { inputs += 1 }
                return value
            }
            return (200, try JSONSerialization.data(withJSONObject: ["value": value], options: [.fragmentsAllowed]))
        } catch {
            let message = (error as? Failure)?.text ?? "\(error)"
            return (500, try JSONSerialization.data(withJSONObject: ["value": ["error": "unknown error", "message": message]]))
        }
    }

    struct Failure: Error { let text: String }

    private func answer(_ key: String, _ body: [String: Any]?, _ element: String?) throws -> Any {
        switch key {
        case "GET /status": return ["ready": true, "message": "fake phone"]
        case "POST /session": return ["sessionId": "fake"]
        case "DELETE /session", "POST /appium/settings", "POST /poki/keyboard/release": return NSNull()
        case "GET /wda/screen": return ["screenSize": ["width": Self.size.width, "height": Self.size.height]]
        case "GET /wda/locked": return false
        case "GET /source": return xml()
        case "GET /wda/activeAppInfo":
            let (bundle, name) = app
            return ["bundleId": bundle, "name": name, "pid": 1]
        case "GET /screenshot": return picture().base64EncodedString()
        case "GET /element/active":
            guard focused != nil else { throw Failure(text: "no element has keyboard focus") }
            return ["ELEMENT": "focused"]
        case "GET /element/attribute/value":
            guard element == "focused", let f = focused else { throw Failure(text: "the focused element is gone") }
            return nodes().first { $0.id == f }?.value ?? NSNull()
        case "GET /element/attribute/placeholderValue": return NSNull()
        case "POST /wda/tap":
            tap(CGPoint(x: body?["x"] as? Double ?? 0, y: body?["y"] as? Double ?? 0), long: false); return NSNull()
        case "POST /wda/touchAndHold":
            tap(CGPoint(x: body?["x"] as? Double ?? 0, y: body?["y"] as? Double ?? 0), long: true); return NSNull()
        case "POST /actions":
            pointer(body); return NSNull()
        case "POST /wda/pressAndDragWithVelocity", "POST /wda/dragfromtoforduration":
            if page == .xhsPicker, xhsAlbum != ScreenLabels.album {
                let dy = (body?["toY"] as? Double ?? 0) - (body?["fromY"] as? Double ?? 0)
                scrollPicker(by: dy, resting: (body?["holdDuration"] as? Double ?? 0) > 0)
            } else { log.append("drag") }
            return NSNull()
        case "POST /wda/keys":
            let cut = busyUntil
            type(((body?["value"] as? [Any]) ?? []).compactMap { $0 as? String }.joined())
            if busyUntil != cut { throw Failure(text: "the keys did not finish") }
            return NSNull()
        case "POST /wda/homescreen": leaving(); page = .home; focused = nil; return NSNull()
        case "POST /wda/apps/launch", "POST /wda/apps/activate":
            launch(body?["bundleId"] as? String ?? "", url: body?["url"] as? String); return NSNull()
        case "POST /wda/apps/terminate":
            // WeChat ended: its next launch starts on its chats.
            if body?["bundleId"] as? String == ScreenLabels.weChatBundle {
                log.append("terminate WeChat")
                wcLeft = nil
                if page.rawValue.hasPrefix("wc") { page = .home; focused = nil }
            }
            return NSNull()
        case "POST /wda/setPasteboard": clipboard = body?["content"] as? String ?? ""; return NSNull()
        case "POST /wda/getPasteboard": return clipboard
        default:
            if key.hasPrefix("POST ") { log.append("ignored \(key)"); return NSNull() }
            throw Failure(text: "\(key) is not on the fake phone")
        }
    }

    private var app: (String, String) {
        switch page {
        case .home: return ("com.apple.springboard", "SpringBoard")
        case .oneflow: return (Bundle.main.bundleIdentifier ?? "org.example.oneflow", "OneFlow")
        case .xhsHome, .xhsProfile, .xhsPicker, .xhsAlbums, .xhsEditor, .xhsMusic, .xhsVideoPicker, .xhsPost, .xhsVisibility, .xhsPlace:
            return (ScreenLabels.xhsBundle, "小红书")
        default: return (ScreenLabels.weChatBundle, "微信")
        }
    }

    // MARK: Apps and links

    /// WeChat going to the background keeps its page.
    private func leaving() {
        if page.rawValue.hasPrefix("wc") { wcLeft = page }
    }

    private func launch(_ bundle: String, url: String?) {
        focused = nil
        log.append("launch \(bundle) \(url ?? "")")
        if bundle != ScreenLabels.weChatBundle { leaving() }
        switch bundle {
        case ScreenLabels.xhsBundle:
            if url?.contains("user/me") == true { page = .xhsProfile }
            else if url?.contains("post") == true {
                page = .xhsPicker; chosen = []; quitAsk = false; xhsAlbum = "最近项目"; title = ""; body = ""; xhsPrivate = false; xhsPlace = ""; focused = nil
                song = nil; slides = false; editorMenu = false; videoChosen = nil; musicTab = "Trends"; pickerOffset = 0
                topicRows = nil; topicsFromButton = false; topicNames = []; keysHidden = false
            }
            else if !page.rawValue.hasPrefix("xhs") { page = .xhsHome }
        case ScreenLabels.weChatBundle:
            if !page.rawValue.hasPrefix("wc") { page = wcLeft ?? .wcChats }
        case Bundle.main.bundleIdentifier ?? "": page = .oneflow
        default: page = .home
        }
    }

    // MARK: Screens

    private func n(_ role: String, _ label: String, _ x: Double, _ y: Double, _ w: Double, _ h: Double, value: String? = nil, id: String? = nil,
                   drawnOnly: Bool = false) -> Node {
        Node(role: role, label: label, value: value, frame: CGRect(x: x, y: y, width: w, height: h), id: id ?? "\(role)-\(label)-\(Int(x))-\(Int(y))",
             drawnOnly: drawnOnly)
    }

    /// The library's videos, oldest first (the picker shows the newest at its end, as the photo picker does).
    private var libraryVideos: [PHAsset] {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        options.fetchLimit = 4
        let found = PHAsset.fetchAssets(with: .video, options: options)
        return (0..<found.count).map { found.object(at: $0) }.reversed()
    }

    private static func clock(_ seconds: Double) -> String {
        let s = Int(seconds.rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    private var videos: [String] { Self.ownVideos + libraryVideos.map { Self.clock($0.duration) } }

    func nodes() -> [Node] {
        if keyboardMenu {
            return [n("Button", "Dismiss context menu", 0, 0, Self.size.width, Self.size.height)]
                + ["Keyboard Settings…", "Minimize", "Show Keyboard", "Show Emoji", "简体拼音", "English (US)"].enumerated()
                .map { n("Button", $0.1, 16, 560 + Double($0.0) * 40, 224, 38) }
        }
        if quitAsk {
            return [n("StaticText", "都已经选好了，确定要退出发布么", 69, 467, 255, 19), n("Button", "退出", 69, 502, 113, 35),
                    n("Button", "留下", 212, 502, 112, 35)]
        }
        var list = pageNodes()
        if let m = pasteMenu { list.append(n("MenuItem", "粘贴", m.minX, m.minY, m.width, m.height)) }
        return list
    }

    private func pageNodes() -> [Node] {
        let w = Self.size.width
        switch page {
        case .home: return [n("Icon", "小红书", 30, 120, 70, 80), n("Icon", "微信", 120, 120, 70, 80), n("Icon", "OneFlow", 210, 120, 70, 80)]
        case .oneflow: return [n("StaticText", "发布中", 20, 120, 200, 30), n("StaticText", "请先别动手机", 20, 160, 300, 24)]
        case .xhsHome:
            return [n("Button", "发现", 120, 60, 60, 30), n("Button", "关注", 40, 60, 60, 30), n("Button", "我", 330, 820, 50, 40),
                    n("Button", "首页", 20, 820, 50, 40)]
        case .xhsProfile:
            return [n("Button", "返回", 10, 54, 44, 44), n("Image", "头像", 20, 110, 72, 72), n("Button", "Sample", 104, 116, 200, 28),
                    n("StaticText", "小红书号：demo_sample", 104, 150, 220, 20), n("Button", "编辑资料", 20, 200, 120, 34),
                    n("StaticText", "笔记", 20, 260, 60, 24), n("StaticText", "收藏", 100, 260, 60, 24)]
        case .xhsPicker:
            // `-pfFakeIPhone`: the tabs down to 147, over the grid's top row; they and the bar above are listed after the
            // grid (on top for a tap), which runs on under them.
            let tabs = Self.iPhone ? ["全部", "视频", "照片", "实况", "全屏图"].enumerated().map { i, t in n("Button", t, Double(i) * w / 5, 100, w / 5, 47) }
                : [n("Button", "全部", 20, 100, 60, 30), n("Button", "实况", 90, 100, 60, 30)]
            let head = [n("Button", "close", 10, 54, 44, 44), n("Button", xhsAlbum, 140, 58, 122, 32), n("Button", "草稿箱", 300, 58, 90, 32)] + tabs
            var list = Self.iPhone ? [] : head
            if xhsAlbum == ScreenLabels.album {
                for i in 0..<albumCount {
                    // Each picture square, where the circle on its corner says it is (RecentThumbnail's grid).
                    let x = Double(i % 3) * (w / 3), y = 140 + Double(i / 3) * 134
                    list.append(n("Image", "OneFlow 照片\(i + 1)", x, y + 1, w / 3 - 2, w / 3 - 2))
                    let k = chosen.firstIndex(of: i).map { "\($0 + 1)" }
                    list.append(n("Button", k ?? "capa photo\(i + 1) c", x + w / 3 - 36, y + 6, 30, 30, id: "circle-\(xhsAlbum)-\(i)"))
                }
            } else {
                let pictures = recent, first = older, all = first + pictures.count, rows = (all + 2) / 3
                for i in 0..<all {
                    let x = Double(i % 3) * cell
                    let y = Self.gridBottom - Double(rows - i / 3) * cell + pickerOffset
                    guard y + cell > Self.gridTop, y < Self.size.height else { continue }
                    list.append(n("Image", i < first ? "旧照片\(i + 1)" : "照片\(i + 1)", x, y + 1, cell - 2, cell - 2, id: "photo-\(i)"))
                    guard y + 6 >= Self.gridTop - (Self.iPhone ? 36 : 0), y + 36 <= 800 else { continue }
                    let k = chosen.firstIndex(of: i).map { "\($0 + 1)" }
                    list.append(n("Button", k ?? "capa photo\(i + 1) c", x + cell - 36, y + 6, 30, 30, id: "circle-\(xhsAlbum)-\(i)"))
                    if k != nil, i >= first, pictures[i - first].mediaSubtypes.contains(.photoLive) {
                        list.append(n("StaticText", "LIVE", x + 8, y + 11, 40, 20))
                    }
                }
            }
            if !chosen.isEmpty {
                for (k, _) in chosen.enumerated() where 10 + Double(k) * 46 + 40 <= w {
                    list.append(n("Button", "Selected\(k + 1)", 10 + Double(k) * 46, Self.stripTop, 40, 40))
                }
                list.append(n("Button", "下一步", 280, 810, 110, 40))
            }
            if Self.iPhone { list += head }
            return list
        case .xhsAlbums:
            let rows = ["最近项目 1200", "\(ScreenLabels.album) \(albumCount)", "Instagram 1", "截图 34", "个人收藏 8", "视频 20"]
            return [n("Button", xhsAlbum, 140, 58, 122, 32)] + rows.enumerated().map { i, r in n("StaticText", r, 20, 110 + Double(i) * 56, 360, 50) }
        case .xhsEditor:
            return [n("Button", "返回", 10, 54, 44, 44), n("Image", slides ? "图集播放中" : "图片 1/\(chosen.count)", 0, 110, w, 520),
                    n("Button", "滤镜", 40, 700, 60, 40), n("Button", "文字", 120, 700, 60, 40), n("Button", "下一步", 290, 54, 100, 36),
                    n("Button", Self.iPhone ? (slides ? "音乐图集已开启" : "音乐图集未开启") : "capa slides switch \(slides ? "on" : "off") en",
                      300, 100, 54, 26, id: "slides"),
                    n("StaticText", song.map { "\($0) | \(slides ? "✕" : "Pause")" } ?? "Add Music", 58, 60, 228, 28, id: "song-button", drawnOnly: true)]
                    + (editorMenu ? [n("StaticText", "✕ Discard", 40, 110, 140, 30, id: "menu-discard", drawnOnly: true),
                                     n("StaticText", "Save draft", 40, 150, 140, 30, id: "menu-save", drawnOnly: true)] : [])
                    // `-pfFakeIPhone`: the strip of thumbnails under the picture says 未选中, as the picker's circles might.
                    + (Self.iPhone ? (0..<min(chosen.count, 7)).map { k in
                        n("Button", k == 0 ? "已选中第1张，共\(chosen.count)张" : "未选中", 16 + Double(k) * 50, 640, 42, 42, value: "图片选择器，上下滑动可切换")
                    } : [])
        case .xhsMusic:
            var list = [Self.iPhone ? n("StaticText", "搜索更多音乐", 54, 312, 300, 21) : n("Button", "Close", 10, 54, 44, 44),
                        n("Image", "图片 1/\(chosen.count)", 0, 110, w, 200),
                        n("StaticText", song.map { "\($0) | Pause" } ?? "Add Music", 58, 60, 228, 28, id: "song-button", drawnOnly: true)]
            for (i, (tab, x)) in [("Trends", 16.0), ("Collects", 90.0), ("Local", 174.0), ("Music", 330.0)].enumerated() {
                list.append(n(Self.iPhone ? "Button" : "StaticText", tab, x, 340, tab == "Collects" ? 70 : 56, 22, id: "tab-\(i)"))
            }
            if musicTab == "Local" {
                let cell = (w - 16) / 3
                list += Self.iPhone ? [n("Button", "选择视频并提取音频", 16, 400, w - 32, 44)]
                    : [n("StaticText", "Import Audio", 14, 400, cell - 12, 18), n("StaticText", "Extract audio", 14, 440, cell - 12, 20)]
                for (k, a) in audios.enumerated() {
                    let x = 8 + Double((k + 1) % 3) * cell, y = 380 + Double((k + 1) / 3) * 130
                    if a.0 == song {
                        // The audio on: no label in the tree, its 「Delete」 only in the picture.
                        list.append(n("StaticText", "Delete", x + 16, y + 92, cell - 32, 24, id: "audio-delete", drawnOnly: true))
                    } else {
                        list += [n("StaticText", a.0, x + 6, y + 86, cell - 12, 14), n("StaticText", a.1, x + 6, y + 102, cell - 12, 20)]
                    }
                }
            } else if musicTab == "Trends" {
                for (k, t) in [("微醺后的漫步", "0:44"), ("沉思", "0:22")].enumerated() {
                    list += [n("StaticText", t.0, 16, 390 + Double(k) * 60, 200, 20, id: "trend-\(k)"), n("StaticText", t.1, 300, 390 + Double(k) * 60, 50, 20)]
                }
            }
            return list
        case .xhsVideoPicker:
            var list = [n("Button", "close", 10, 54, 44, 44), n("Button", "Recents", 160, 58, 80, 24)]
            let cell = w / 3
            for (i, length) in videos.enumerated() {
                let x = Double(i % 3) * cell, y = 96 + Double(i / 3) * cell
                list += [n("Button", "capa photo3 c", x + cell - 32, y + 6, 24, 24, id: "vcircle-\(i)"),
                         n("StaticText", length, x + cell - 44, y + cell - 26, 38, 18)]
            }
            list.append(n("Button", Self.iPhone ? "提取视频中的声音" : "Extract audio from video", 16, 800, w - 32, 44))
            return list
        case .xhsPost, .xhsVisibility:
            var list = [n("Button", "返回", 10, 54, 44, 44)]
            if slides {
                list += [n("Image", "音乐图集封面", 16, 104, 78, 78), n("Button", "Select Cover", 16, 160, 78, 22)]
            } else {
                for i in 0..<chosen.count { list.append(n("Image", "已选图片\(i + 1)", 16 + Double(i) * 84, 104, 78, 78)) }
            }
            let lift: Double = Self.fieldShift && page == .xhsPost && focused != nil && !keysHidden ? 40 : 0
            let emptyTitle = !Self.fieldShift ? "填写标题会有更多赞哦"
                : focused == "title" ? "Title, filling in the title will get more likes!" : "Add a title"
            list.append(n("TextField", title.isEmpty ? emptyTitle : title, 16, 200 - lift, w - 32, 44, value: title.isEmpty ? nil : title, id: "title"))
            // `-pfFakeIPhone`: the filled body over the title's lower edge.
            // A 音乐图集's cover pushes the title down: the body's top above the title's middle.
            let bodyTop: Double = Self.iPhone && !body.isEmpty ? (slides ? 202 : 241) : 252
            list.append(n("TextView", "笔记内容输入框", 16, bodyTop - lift, w - 32, 160, value: body.isEmpty ? nil : body, id: "body"))
            if focused == "body", topicRows == nil, let tag = trailingTag {
                for (i, t) in ["#\(tag)", "#\(tag)旅行", "#\(tag)攻略"].enumerated() {
                    list.append(n("Button", t + " \(i + 1).2亿浏览", 0, 560 + Double(i) * 50, w, 48))
                }
            }
            if page == .xhsPost, let rows = topicRows {
                for (i, name) in rows.enumerated() {
                    let views = Self.suggested.first { $0.0 == name }?.1 ?? "\(i + 1).6M views"
                    list += [n("StaticText", name, 16, 560 + Double(i) * 44, 220, 40, id: "topic-\(i)"),
                             n("StaticText", views, 300, 560 + Double(i) * 44, 90, 40)]
                }
            }
            if page == .xhsPost, focused == nil || focused == "title" { list.append(n("Button", "Topic", 16, 520, 80, 34)) }
            if page == .xhsPost, focused != nil, keysHidden { list.append(n("Button", "Keyboard", 110, 520, 80, 34)) }
            if page == .xhsPost, focused != nil, !keysHidden { list.append(n("Key", "delete", 330, 760, 60, 40, id: "key-delete")) }
            if focused != nil, !(Self.iPhone && focused == "title") { list.append(n("Button", "完成", 330, 520, 60, 34)) }
            if Self.iPhone, focused != nil { list.append(n("StaticText", "完成", 310, 230, 80, 42)) }
            list.append(n("Button", xhsPrivate ? "仅自己可见" : "公开可见", 16, 440, w - 32, 44))
            list.append(n("Button", "标记地点：" + (xhsPlace.isEmpty ? "Tag Location" : xhsPlace), 16, 488, 300, 30))
            if !(Self.iPhone && focused != nil && page == .xhsPost) {
                list.append(n("Button", "存草稿", 20, 810, 120, 44))
                list.append(n("Button", "发布笔记", 160, 810, 220, 44))
            }
            if page == .xhsVisibility {
                list += ["公开可见", "仅自己可见", "互关好友可见", "部分人可见", "不给谁看"].enumerated().map { i, t in
                    n("Button", t, 0, 560 + Double(i) * 52, w, 50, id: "vis-\(t)")
                }
            }
            return list
        case .wcChats, .wcMe, .wcDiscover:
            // The tab shown reads 1 (seen on the iPad: Discover's value says Moments' row is that of Discover, not of 我).
            let shown: [Page: String] = [.wcChats: "微信", .wcDiscover: "发现", .wcMe: "我"]
            var list = [("微信", 10.0), ("通讯录", 105), ("发现", 205), ("我", 305)].map { name, x in
                n("Button", name, x, 820, 90, 50, value: shown[page] == name ? "1" : "0")
            }
            if page == .wcChats { list.append(n("StaticText", "文件传输助手", 70, 120, 200, 24)) }
            if page == .wcMe { list += [n("StaticText", "Sample", 100, 130, 200, 30), n("StaticText", "微信号：demo_wechat", 100, 166, 220, 22), n("Button", "设置", 20, 600, 120, 44)] }
            if page == .wcDiscover { list += [n("Button", "朋友圈", 0, 110, w, 54), n("Button", "视频号", 0, 170, w, 54)] }
            return list
        case .wcMoments:
            return [n("Button", "返回", 10, 54, 44, 44), n("Button", "拍照分享", 350, 54, 44, 44), n("StaticText", "Sample", 220, 300, 120, 24)]
        case .wcSheet:
            return [n("Button", "拍摄", 0, 690, w, 54), n("Button", "从手机相册选择", 0, 746, w, 54), n("Button", "取消", 0, 810, w, 54)]
        case .wcPicker:
            var list = [n("Button", "取消", 10, 54, 60, 40), n("Button", wcAlbum, 140, 58, 122, 32)]
            for (i, base) in wcCellLabels.enumerated() {
                let x = Double(i % 4) * (w / 4), y = 110 + Double(i / 4) * (w / 4)
                let label = chosen.firstIndex(of: i).map { (Self.iPhone ? "序号" : "No.") + "\($0 + 1),\(base)" } ?? base
                list.append(n("Image", label, x + 1, y, w / 4 - 2, w / 4 - 2, id: "cell-\(wcAlbum)-\(i)"))
            }
            list += [n("Button", chosen.isEmpty ? "预览" : "预览(\(chosen.count))", 20, 820, 80, 40), wcDone]
            return list
        case .wcPreview:
            return [n("Button", "返回", 10, 54, 60, 40), n("Image", "预览大图", 0, 110, w, 600),
                    n("Button", "勾选框", 340, 54, 50, 40, value: chosen.contains(wcPreviewing) ? "1" : "0"), wcDone]
        case .wcViewer:
            return [n("Other", "Photos,January 1, 2025 at 12:00", 0, 0, w, Self.size.height)]
        case .xhsPlace:
            var list = [n("StaticText", "附近", 20, 60, 60, 30), n("Button", "下一步", 300, 54, 90, 36)]
            var rows = ["示例广场, 100m | 测试区域 A", "示范路地铁站, 300m | 测试区域 B"]
            if let q = xhsQuery {
                list.append(n("SearchField", "搜索地点", 16, 104, w - 32, 40, value: q.isEmpty ? nil : q, id: "search"))
                rows = q.isEmpty ? [] : (q.hasSuffix("市") ? ["\(q), 区县 | \(q)\(q), \(q.dropLast())"] : []) + ["\(q)路, 道路 | 测试区域 D \(q)路"]
            } else {
                list.append(n("StaticText", "搜索", 100, 60, 60, 30))
            }
            for (i, row) in rows.enumerated() { list.append(n("StaticText", row, 0, 160 + Double(i) * 52, w, 50)) }
            return list
        case .wcPlace:
            var list = [n("Button", "取消", 10, 54, 60, 40), n("Button", "完成", 320, 54, 70, 36),
                        n("SearchField", "搜索附近位置", 16, 104, w - 32, 40), n("StaticText", "不显示位置", 0, 152, w, 50),
                        n("StaticText", "示例城市", 0, 204, w, 50)]
            for (i, row) in placeRows.enumerated() { list.append(n("StaticText", row, 0, 256 + Double(i) * 52, w, 50)) }
            return list
        case .wcAlbums:
            let rows = ["最近项目（1200）", "\(ScreenLabels.album)（\(albumCount)）", "截图（34）", "个人收藏（8）"]
            return [n("Button", wcAlbum, 140, 58, 122, 32)] + rows.enumerated().map { i, r in n("StaticText", r, 20, 110 + Double(i) * 56, 360, 50) }
        case .wcCompose:
            var list = [n("Button", "取消", 10, 54, 60, 40), n("Button", "发表", 320, 54, 70, 36),
                        n("TextView", moment.isEmpty ? "这一刻的想法..." : String(moment.prefix(60)), 16, 110, w - 32, 140, value: moment.isEmpty ? nil : moment, id: "moment")]
            for i in 0..<chosen.count { list.append(n("Image", "已选照片\(i + 1)", 16 + Double(i % 3) * 100, 270 + Double(i / 3) * 100, 94, 94)) }
            list += [n("Button", wcPlace.isEmpty ? "所在位置" : "所在位置，" + wcPlace, 0, 600, w, 50),
                     n("Button", "谁可以看，" + (wcPrivate ? "私密" : "公开"), 0, 652, w, 50)]
            if focused != nil { list.append(n("Button", "完成", 330, 520, 60, 34)) }
            return list
        case .wcVisibility:
            return [n("Button", "取消", 10, 54, 60, 40), n("Button", "完成", 320, 54, 70, 36),
                    n("Button", (Self.iPhone ? "公开所有朋友可见" : "公开") + (!wcVisibilityPick ? (Self.iPhone ? "已选定" : "，已选中") : ""), 0, 110, w, 54, id: "wcv-pub"),
                    n("Button", (Self.iPhone ? "私密仅自己可见" : "私密") + (wcVisibilityPick ? (Self.iPhone ? "已选定" : "，已选中") : ""), 0, 166, w, 54, id: "wcv-pri"),
                    n("Button", "部分可见", 0, 222, w, 54), n("Button", "不给谁看", 0, 278, w, 54)]
        }
    }

    /// The picker's cells. 最近项目: the library's newest pictures, oldest first, as WeChat names them with their shooting
    /// minute ("Photos1000,Shooting Time,January 1, 2025 at 12:00"; a Live Photo "Live…"), which the fixed steps find
    /// the job's by. 「OneFlow 发布」 (which the iPad's WeChat does not list; the scripted model picks there): its pictures.
    private var wcCellLabels: [String] {
        if wcAlbum == ScreenLabels.album { return (0..<albumCount).map { "Photos\(2700 + $0),Shooting Time,2025年1月1日" } }
        if Self.iPhone {
            let f = MomentsScript.timeForms(twelve: true)[0]
            return recent.enumerated().map { i, asset in
                "\(asset.mediaSubtypes.contains(.photoLive) ? "实况" : "照片")\(2700 + i),拍摄时间,\(asset.creationDate.map { f.string(from: $0) } ?? "")"
            }
        }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMMM d, yyyy 'at' HH:mm"
        return recent.enumerated().map { i, asset in
            "\(asset.mediaSubtypes.contains(.photoLive) ? "Live" : "Photos")\(2700 + i),Shooting Time,\(asset.creationDate.map { f.string(from: $0) } ?? "")"
        }
    }

    private var wcDone: Node {
        n("Button", chosen.isEmpty ? "完成" : "完成(\(chosen.count))", 300, 820, 90, 40)
    }

    /// A place row's name, as WeChat sets it on the compose page: without its distance and address.
    private static func placeName(_ row: String) -> String {
        var name = row.components(separatedBy: " | ").first ?? row
        if let m = name.range(of: #",\s*[\d.]+\s*(m|km)$"#, options: .regularExpression) { name = String(name[..<m.lowerBound]) }
        return name.trimmingCharacters(in: .whitespaces)
    }

    private var trailingTag: String? {
        guard let hash = body.lastIndex(where: { $0 == "#" }) else { return nil }
        let tag = body[body.index(after: hash)...]
        return tag.isEmpty || tag.contains(where: { $0.isWhitespace }) ? nil : String(tag)
    }

    // MARK: Input

    private func pointer(_ body: [String: Any]?) {
        guard let source = (body?["actions"] as? [[String: Any]])?.first, let steps = source["actions"] as? [[String: Any]] else { return }
        var points: [CGPoint] = [], ms = 0.0, down = false
        // How the finger ended: still (a pause) or slow (Poki's scroll drag, 12 pt in its last 250 ms) stops a list where
        // the finger stopped; a lift at speed is a flick.
        var endSpeed = Double.infinity
        for step in steps {
            switch step["type"] as? String {
            case "pointerMove":
                let p = CGPoint(x: step["x"] as? Double ?? 0, y: step["y"] as? Double ?? 0)
                let duration = step["duration"] as? Double ?? 0
                if down, let before = points.last { endSpeed = hypot(p.x - before.x, p.y - before.y) / max(1, duration) * 1000 }
                if down || points.isEmpty { points.append(p) } else { points[0] = p }
                if down { ms += duration }
            case "pointerDown": down = true
            case "pause": if down { ms += step["duration"] as? Double ?? 0; if (step["duration"] as? Double ?? 0) >= 80 { endSpeed = 0 } }
            default: break
            }
        }
        guard let first = points.first, let last = points.last else { return }
        if hypot(last.x - first.x, last.y - first.y) > 30 {
            if page == .xhsPicker, xhsAlbum != ScreenLabels.album {
                if !chosen.isEmpty, first.y >= Self.stripTop - Self.stripBand { log.append("drag on the strip, the grid stays"); return }
                scrollPicker(by: last.y - first.y, resting: endSpeed < 150)
            } else if page == .xhsMusic, Self.iPhone, first.y < 340, last.y - first.y > 200 {
                page = .xhsEditor; log.append("music panel dragged down")
            } else { log.append("swipe") }
            return
        }
        tap(first, long: ms >= 450)
    }

    private func tap(_ point: CGPoint, long: Bool) {
        // The topmost element under the finger: the last listed that holds the point.
        let rows = [.xhsAlbums, .wcAlbums, .xhsMusic, .wcPlace, .xhsPlace].contains(page)
        guard let hit = nodes().last(where: { $0.frame.contains(point) && ($0.role != "StaticText" || rows || $0.drawnOnly || $0.id.hasPrefix("topic-")) }) else {
            log.append("tap on nothing at \(Int(point.x)),\(Int(point.y))")
            return
        }
        log.append((long ? "long press " : "tap ") + hit.label)
        let l = hit.label
        if quitAsk {
            quitAsk = false
            if l == "退出" { page = .xhsHome }
            return
        }
        if keyboardMenu {
            keyboardMenu = false
            if l == "Show Keyboard" { keysHidden = false }
            return
        }
        if hit.role == "MenuItem", l == "粘贴" { pasteMenu = nil; paste(); return }
        pasteMenu = nil
        if long, ["title", "body", "moment"].contains(hit.id) {
            focused = hit.id
            pasteMenu = CGRect(x: hit.frame.minX + 10, y: max(60, hit.frame.minY - 40), width: 60, height: 36)
            return
        }
        if ["发布笔记", "发表", "发布"].contains(l) {
            posted = true
            log.append("POSTED")
            return
        }
        switch page {
        case .xhsHome where l == "我": page = .xhsProfile
        case .xhsProfile where l == "返回": page = .xhsHome
        case .xhsPicker:
            if l == "close", Self.iPhone, !chosen.isEmpty { quitAsk = true }
            else if l == "close" { page = .xhsHome }
            else if l == xhsAlbum { page = .xhsAlbums }
            else if l.hasPrefix("下一步") { page = .xhsEditor }
            else if hit.id.hasPrefix("circle-"), let i = Int(hit.id.split(separator: "-").last ?? "") {
                if !chosen.contains(i), dropTap == chosen.count + 1 { dropTap = nil; log.append("tap lost"); return }
                if let k = chosen.firstIndex(of: i) { chosen.remove(at: k) } else { chosen.append(i) }
            }
        case .xhsAlbums:
            if l == xhsAlbum { page = .xhsPicker }
            else if let name = l.split(separator: " ").dropLast().joined(separator: " ") as String?, !name.isEmpty {
                if name != xhsAlbum { chosen = [] }
                xhsAlbum = name; page = .xhsPicker
            }
        case .xhsEditor:
            // The menu 返回 opened with Slides on: Discard leaves, any other tap (返回 again) only shuts it.
            if editorMenu {
                editorMenu = false
                if hit.id == "menu-discard" { page = .xhsPicker } else if hit.id == "menu-save" { log.append("SAVED DRAFT from the editor's menu") }
                break
            }
            if l == "下一步" { page = .xhsPost } else if l == "返回" { if slides { editorMenu = true } else { page = .xhsPicker } }
            else if hit.id == "song-button" { page = .xhsMusic; musicTab = "Trends" }
            else if hit.id == "slides" {
                slides.toggle()
                log.append("Slides \(slides ? "on" : "off")")
                if slides, song == nil { song = "沉浸音乐系"; log.append("LIBRARY SONG 沉浸音乐系: put on by Slides with no song") }
            }
        case .xhsMusic:
            if l == "Close" { page = .xhsEditor }
            else if hit.id.hasPrefix("tab-"), l != "Music" { musicTab = l }
            else if hit.id.hasPrefix("trend-") { log.append("LIBRARY SONG \(l): not put on") }
            else if l == "Import Audio" || l == "Extract audio" || l == "选择视频并提取音频" { page = .xhsVideoPicker; videoChosen = nil }
            else if hit.id == "audio-delete" { log.append("tap Delete on the audio") }
        case .xhsVideoPicker:
            if l == "close" { page = .xhsMusic }
            else if hit.id.hasPrefix("vcircle-"), let i = Int(hit.id.split(separator: "-").last ?? "") { videoChosen = videoChosen == i ? nil : i }
            else if l == "Extract audio from video" || l == "提取视频中的声音", let i = videoChosen {
                page = .xhsMusic; musicTab = "Local"; videoChosen = nil
                // Only the newest video, the one OneFlow saved, gives the song (the test's check, as `posted` is).
                guard i == videos.count - 1, !libraryVideos.isEmpty else { log.append("WRONG VIDEO \(videos[i]): no song"); break }
                let day = DateFormatter()
                day.dateFormat = "yyMMdd"
                let name = "Audio\(day.string(from: Date()))-\(String(format: "%02d", audios.count - Self.oldAudios.count + 1))"
                audios.insert((name, videos[i]), at: 0)
                song = name
                log.append("song from the newest video (\(videos[i])): \(name)")
            }
        case .xhsPost:
            if hit.id == "title" || hit.id == "body" { focused = hit.id; keysHidden = Self.slowKeys; topicRows = nil }
            else if l == "完成" { focused = nil; keysHidden = false; topicRows = nil }
            else if l == "Topic" {
                body += "#"; focused = "body"; keysHidden = Self.slowKeys
                topicsFromButton = true; topicNames = Self.suggested.map(\.0); topicRows = topicNames; hashFromButton = true
            }
            else if l == "Keyboard" { keyboardMenu = true }
            else if hit.id == "key-delete" { deleteBack() }
            else if hit.id.hasPrefix("topic-"), let rows = topicRows, let i = Int(hit.id.dropFirst(6)), i < rows.count {
                if !topicsFromButton, let hash = body.lastIndex(of: "#") { body = String(body[..<hash]) + "#" + rows[i] + "[话题]# " }
                topicRows = nil
            }
            else if l.hasPrefix("#"), let tag = trailingTag, let hash = body.lastIndex(of: "#") {
                // Choosing a topic puts it in as the app does: its name and a space; the list closes.
                let name = String(l.split(separator: " ").first ?? "").dropFirst()
                body = String(body[..<hash]) + "#" + name + " "
                _ = tag
            }
            else if l == "公开可见" || l == "仅自己可见" { focused = nil; page = .xhsVisibility }
            else if l.hasPrefix("标记地点") { focused = nil; xhsQuery = nil; xhsPick = ""; page = .xhsPlace }
            else if l == "返回" { page = .xhsEditor }
        case .xhsPlace:
            // A row is chosen (the keyboard goes), Next puts it on the post page; Next with none chosen does nothing.
            if l == "搜索" { xhsQuery = ""; focused = "search" }
            else if l == "下一步", !xhsPick.isEmpty { xhsPlace = xhsPick; xhsQuery = nil; focused = nil; page = .xhsPost }
            else if hit.role == "StaticText", let comma = l.range(of: ", "), l.contains(" | ") {
                xhsPick = String(l[..<comma.lowerBound]); focused = nil
            }
        case .xhsVisibility:
            if hit.id.hasPrefix("vis-") { xhsPrivate = l == "仅自己可见"; page = .xhsPost }
        case .wcChats, .wcMe, .wcDiscover:
            if l == "我" { page = .wcMe } else if l == "发现" { page = .wcDiscover } else if l == "微信" { page = .wcChats }
            else if l == "朋友圈" { page = .wcMoments }
        case .wcMoments:
            if l == "拍照分享" { page = .wcSheet } else if l == "返回" { page = .wcDiscover }
        case .wcSheet:
            if l == "从手机相册选择" { page = .wcPicker; chosen = []; wcAlbum = "最近项目" } else if l == "取消" { page = .wcMoments }
        case .wcPicker:
            if l == "取消" { page = .wcMoments }
            else if l == wcAlbum { page = .wcAlbums }
            else if l.hasPrefix("完成"), !chosen.isEmpty { page = .wcCompose; moment = ""; wcPrivate = false; wcPlace = "" }
            else if hit.id.hasPrefix("cell-"), let i = Int(hit.id.split(separator: "-").last ?? "") {
                if !Self.iPhone { wcPreviewing = i; page = .wcPreview }
                else if let k = chosen.firstIndex(of: i) { chosen.remove(at: k) } else if chosen.count < 9 { chosen.append(i) }
            }
        case .wcPreview:
            if l == "返回" { page = .wcPicker }
            else if l == "勾选框" {
                if let k = chosen.firstIndex(of: wcPreviewing) { chosen.remove(at: k) } else if chosen.count < 9 { chosen.append(wcPreviewing) }
            }
            else if l.hasPrefix("完成"), !chosen.isEmpty { page = .wcCompose; moment = ""; wcPrivate = false; wcPlace = "" }
        case .wcPlace:
            if l == "不显示位置" { wcPlace = ""; page = .wcCompose }
            else if l == "取消" || l == "完成" { page = .wcCompose }
            else if hit.role == "StaticText" { wcPlace = Self.placeName(l); page = .wcCompose }
        case .wcAlbums:
            if l == wcAlbum { page = .wcPicker }
            else if let open = l.firstIndex(of: "（") {
                let name = String(l[..<open])
                if name != wcAlbum { chosen = [] }
                wcAlbum = name; page = .wcPicker
            }
        case .wcCompose:
            if hit.id == "moment" { focused = "moment" }
            else if l == "完成" { focused = nil }
            else if l.hasPrefix("谁可以看") { focused = nil; wcVisibilityPick = wcPrivate; page = .wcVisibility }
            else if l.hasPrefix("所在位置") { focused = nil; page = .wcPlace }
            else if l == "取消" { page = .wcMoments; chosen = [] }
        case .wcVisibility:
            if hit.id == "wcv-pub" { wcVisibilityPick = false } else if hit.id == "wcv-pri" { wcVisibilityPick = true }
            else if l == "完成" { wcPrivate = wcVisibilityPick; page = .wcCompose } else if l == "取消" { page = .wcCompose }
        default: break
        }
    }

    private func paste() {
        guard let data = Data(base64Encoded: clipboard, options: .ignoreUnknownCharacters) else { log.append("paste of an unreadable clipboard"); return }
        type(String(decoding: data, as: UTF8.self))
    }

    private func type(_ keys: String) {
        guard let f = focused else { log.append("typed with no field focused"); return }
        var keys = keys
        // The keys come in bursts (Poki types word-sized ones): what is after the # counts.
        if Self.slowKeys, !slowCut, f == "body", page == .xhsPost, topicsFromButton || topicRows != nil, !keys.contains("\u{8}"),
           let hash = body.lastIndex(of: "#"), (String(body[body.index(after: hash)...]) + keys).hasPrefix("哈希勒") {
            let room = 3 - body[body.index(after: hash)...].count
            if room >= 0, keys.count > room {
                log.append("the runner gave up on the keys after 3 characters of the name")
                keys = String(keys.prefix(room))
                slowCut = true
                busyUntil = Date().addingTimeInterval(8)
                if keys.isEmpty { return }
            }
        }
        func apply(_ text: inout String) {
            for c in keys { if c == "\u{8}" { if !text.isEmpty { text.removeLast() } } else { text.append(c) } }
        }
        switch f {
        case "title": apply(&title)
        case "body": apply(&body)
        case "moment": apply(&moment)
        case "search": var q = xhsQuery ?? ""; apply(&q); xhsQuery = q
        default: break
        }
        log.append("typed \(keys.count) characters into \(f)")
        guard f == "body", page == .xhsPost, topicsFromButton || topicRows != nil, let hash = body.lastIndex(of: "#") else { return }
        let typed = String(body[body.index(after: hash)...])
        // A rejected author tag and an unavailable recommendation only have similar, unrelated matches.
        if ProcessInfo.processInfo.arguments.contains("-pfMissingTopics"), ["山野旅行", "小镇"].contains(typed) {
            topicsFromButton = false
            topicNames = [typed + "攻略"]
            topicRows = topicNames
            return
        }
        if topicNames.contains(typed) || hashFromButton && Self.suggested.contains(where: { $0.0 == typed }) {
            body = String(body[..<hash]) + "#" + typed + "[话题]# " + typed.prefix(2)
            topicRows = nil; topicsFromButton = false; topicNames = []; keysHidden = true; hashFromButton = false
        } else if !typed.isEmpty, !typed.contains(where: \.isWhitespace) {
            topicsFromButton = false
            topicNames = [typed] + (Self.slowKeys ? Self.known.filter { $0.hasPrefix(typed) && $0 != typed } : []) + [typed + "旅行", typed + "攻略"]
            topicRows = topicNames
        }
    }

    /// The keyboard's delete: one character, a topic as a whole; the list goes with its #.
    private func deleteBack() {
        func back(_ s: inout String) {
            if let r = s.range(of: #"#[^#\[\]\s]+\[[^\[\]#]{1,12}\]#$"#, options: .regularExpression) { s.removeSubrange(r) }
            else if !s.isEmpty { s.removeLast() }
        }
        switch focused {
        case "title": back(&title)
        case "body": back(&body)
        default: return
        }
        if focused == "body", !body.hasSuffix("#"), trailingTag == nil { topicRows = nil; topicsFromButton = false; topicNames = [] }
        log.append("delete in \(focused ?? "")")
    }

    // MARK: Output

    private func xml() -> String {
        func esc(_ s: String) -> String {
            s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;").replacingOccurrences(of: "'", with: "&apos;")
        }
        let (_, name) = app
        let inner = nodes().filter { !$0.drawnOnly }.map { e in
            let focus = e.id == focused ? " focused=\"true\"" : ""
            return "<XCUIElementType\(e.role) name=\"\(esc(e.label))\" label=\"\(esc(e.label))\" value=\"\(esc(e.value ?? ""))\" x=\"\(Int(e.frame.minX))\" y=\"\(Int(e.frame.minY))\" width=\"\(Int(e.frame.width))\" height=\"\(Int(e.frame.height))\"\(focus)/>"
        }.joined()
        return "<?xml version=\"1.0\" encoding=\"UTF-8\"?><AppiumAUT><XCUIElementTypeApplication name=\"\(esc(name))\" label=\"\(esc(name))\" value=\"\" x=\"0\" y=\"0\" width=\"\(Int(Self.size.width))\" height=\"\(Int(Self.size.height))\"><XCUIElementTypeWindow name=\"\" label=\"\" value=\"\" x=\"0\" y=\"0\" width=\"\(Int(Self.size.width))\" height=\"\(Int(Self.size.height))\">\(inner)</XCUIElementTypeWindow></XCUIElementTypeApplication></AppiumAUT>"
    }

    /// The screen drawn from its elements, one pixel per point, as a phone's screenshot would be.
    func picture() -> Data {
        let list = nodes()
        let (_, name) = app
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: Self.size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: Self.size))
            let header = [NSAttributedString.Key.font: UIFont.boldSystemFont(ofSize: 13), .foregroundColor: UIColor.gray]
            ("\(name) · \(page.rawValue)" as NSString).draw(at: CGPoint(x: 12, y: 18), withAttributes: header)
            let grid = page == .xhsPicker && xhsAlbum != ScreenLabels.album
            let photos = grid ? recent : [], first = grid ? older : 0
            if page == .xhsVideoPicker, let i = videoChosen, let circle = list.first(where: { $0.id == "vcircle-\(i)" }) {
                // A chosen video: a red disc on its circle, in the picture only.
                UIColor(red: 0.95, green: 0.2, blue: 0.3, alpha: 1).setFill()
                UIBezierPath(ovalIn: circle.frame).fill()
            }
            for e in list {
                // 最近项目's squares only below the 全部 / 实况 bar; the newest (the library's) as their photos.
                let shown = grid && e.id.hasPrefix("photo-") ? e.frame.intersection(CGRect(x: 0, y: Self.gridTop, width: Self.size.width, height: Self.size.height)) : e.frame
                if grid, e.id.hasPrefix("photo-"), shown.isEmpty { continue }
                if grid, let i = Int(e.id.dropFirst("photo-".count)), i >= first, i - first < photos.count, let photo = thumbnail(photos[i - first]) {
                    let fill = max(e.frame.width / photo.size.width, e.frame.height / photo.size.height)
                    let size = CGSize(width: photo.size.width * fill, height: photo.size.height * fill)
                    context.cgContext.saveGState()
                    context.cgContext.clip(to: shown)
                    photo.draw(in: CGRect(x: e.frame.midX - size.width / 2, y: e.frame.midY - size.height / 2, width: size.width, height: size.height))
                    context.cgContext.restoreGState()
                    continue
                }
                if grid, e.id.hasPrefix("photo-") {
                    UIColor.systemGray4.setFill()
                    context.fill(shown)
                    continue
                }
                let color: UIColor
                switch e.drawnOnly ? "Text" : e.role {
                case "Button": color = UIColor(red: 0.95, green: 0.3, blue: 0.35, alpha: 1)
                case "TextField", "TextView": color = .systemBlue
                case "Image": color = .systemGray3
                default: color = .darkGray
                }
                if e.role == "Image" {
                    UIColor.systemGray5.setFill()
                    context.fill(e.frame)
                }
                color.setStroke()
                let path = UIBezierPath(roundedRect: e.frame.insetBy(dx: 1, dy: 1), cornerRadius: 6)
                path.lineWidth = e.id == focused ? 3 : 1
                path.stroke()
                let text = (e.value?.isEmpty == false ? e.value! : e.label) as NSString
                let size: CGFloat = e.role == "Image" ? 10 : e.drawnOnly ? 16 : 14
                let attributes = [NSAttributedString.Key.font: UIFont.systemFont(ofSize: size, weight: e.drawnOnly ? .semibold : .regular), .foregroundColor: color]
                text.draw(in: e.frame.insetBy(dx: 6, dy: 4), withAttributes: attributes)
            }
            if page == .xhsPicker, !chosen.isEmpty, Self.stripBand > 0 {
                UIColor.black.setFill()
                context.fill(CGRect(x: 0, y: Self.stripTop - Self.stripBand, width: Self.size.width, height: Self.stripBand))
            }
        }
        return image.pngData() ?? Data()
    }

    /// For the record: what the fake phone shows now, as a picture, and what was done on it.
    func snapshot() -> (png: Data, log: [String], posted: Bool) {
        lock.withLock { (picture(), log, posted) }
    }

    func reset() {
        lock.withLock {
            page = .oneflow; chosen = []; quitAsk = false; title = ""; body = ""; moment = ""; xhsPrivate = false; wcPrivate = false
            focused = nil; pasteMenu = nil; posted = false; log = []; wcLeft = nil; wcPlace = ""; xhsPlace = ""; xhsQuery = nil; xhsPick = ""
            topicRows = nil; topicsFromButton = false; topicNames = []; keysHidden = false; keyboardMenu = false; busyUntil = nil; slowCut = false; hashFromButton = false
            song = nil; slides = false; editorMenu = false; videoChosen = nil; musicTab = "Trends"; audios = Self.oldAudios; pickerOffset = 0
            counts = (0, 0, 0, 0, 0, 0)
        }
    }
}

#endif
