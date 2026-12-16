import Foundation
import PokiCore
import UIKit

/// A multi-call composition owns the input lane through read-back and removal.
private final class NativeInputGate: @unchecked Sendable {
    private let lock = NSLock()
    private var occupied = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func acquire() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if occupied { waiting.append(continuation); lock.unlock() }
            else { occupied = true; lock.unlock(); continuation.resume() }
        }
    }
    func release() {
        lock.lock()
        if waiting.isEmpty { occupied = false; lock.unlock() }
        else { let next = waiting.removeFirst(); lock.unlock(); next.resume() }
    }
}

/// A persistent banner-free client through PokiLauncher's paired CoreDevice services. Requests are
/// serial at both layers, like WDA and the desktop bridge, and the expensive tunnel/media handshake
/// is paid once per active transport rather than once per action.
private final class NativeServicesBridge: @unchecked Sendable {
    final class Box: @unchecked Sendable {
        let continuation: CheckedContinuation<[String: Any], Error>
        init(_ continuation: CheckedContinuation<[String: Any], Error>) { self.continuation = continuation }
        func finish(_ value: [String: Any]) {
            if value["ok"] as? Bool == true, let answer = value["value"] as? [String: Any] { continuation.resume(returning: answer) }
            else { continuation.resume(throwing: NSError(domain: "PokiNativeServices", code: 1, userInfo: [NSLocalizedDescriptionKey: value["error"] as? String ?? "native services returned no result"])) }
        }
    }

    private let handle: OpaquePointer?

    init() {
        let config: [String: Any] = [
            "device_address": "10.7.0.1", "pairing_file": AppFiles.pairingFile.path,
            "host_name": "Poki",
            "input_without_media": UserDefaults.standard.object(forKey: NativeServicesWDA.inputWithoutScreenSharingKey) as? Bool ?? true,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: config) else { handle = nil; return }
        let text = String(decoding: data, as: UTF8.self)
        handle = text.withCString { poki_native_client_new($0) }
    }

    deinit { if let handle { poki_native_client_free(handle) } }

    func call(_ request: [String: Any]) async throws -> [String: Any] {
        guard let handle else { throw NSError(domain: "PokiNativeServices", code: 2, userInfo: [NSLocalizedDescriptionKey: "native services could not be created"]) }
        let data = try JSONSerialization.data(withJSONObject: request)
        let text = String(decoding: data, as: UTF8.self)
        return try await withCheckedThrowingContinuation { continuation in
            let box = Box(continuation)
            let retained = Unmanaged.passRetained(box)
            let queued = text.withCString { json in
                poki_native_client_call(handle, json, { context, result in
                    guard let context, let result else { return }
                    let box = Unmanaged<Box>.fromOpaque(context).takeRetainedValue()
                    let data = Data(String(cString: result).utf8)
                    let value = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                    box.finish(value ?? ["ok": false, "error": "native services returned invalid JSON"])
                }, retained.toOpaque())
            }
            guard queued == 0 else {
                retained.release()
                continuation.resume(throwing: NSError(domain: "PokiNativeServices", code: 2, userInfo: [NSLocalizedDescriptionKey: "native services could not queue the request"]))
                return
            }
        }
    }
}

/// Experimental WDA-shaped transport backed by accessibility, DVT screenshots and CoreDevice HID.
/// It never opens an XCTest session, so iOS does not show the Automation Running banner.
final class NativeServicesWDA: HTTPTransport, @unchecked Sendable {
    private struct Tree: @unchecked Sendable { var value: [String: Any] }
    private let screen: CGSize
    private let inputGate = NativeInputGate()
    /// Reads/launches, screenshots, and HID each keep their own tunnel. PokiCore reads the tree and
    /// picture together; separate lanes preserve the production path's parallel read latency.
    private let native = NativeServicesBridge()
    private let pictures = NativeServicesBridge()
    private let input = NativeServicesBridge()
    private let queue = DispatchQueue(label: "poki.native-services.wda")
    private var focused: [String: Any]?
    private var cachedTree: (at: Date, tree: Tree, inputs: Int)?
    private var treeTask: (task: Task<Tree, Error>, inputs: Int)?
    /// OneFlow (12-10): touches and keys sent so far. A tree read before the latest of them is not the screen after it:
    /// the do's lock check read the tree, the tap went in 60 ms later, and the read after the tap, inside the 150 ms
    /// cache, answered the tree from before it ("held still after 4 ms", "none changed": every tap on the iPad, 12-10).
    private var inputs = 0
    /// The latest tree whatever came after it, for the lock check only.
    private var lastTree: (at: Date, tree: Tree)?
    /// Testing Options: touches and keys go out with no screen-sharing session at all. Read when Poki turns on.
    static let inputWithoutScreenSharingKey = "poki.native.inputWithoutScreenSharing"

    init(screen: CGSize) { self.screen = screen }

    /// PokiCore asks Poki's keyboard first (`keyboard: true` on /wda/keys) and types the old way when
    /// the keyboard declines.
    var typesThroughKeyboard: Bool { !Self.pasteAllowed }

    /// How text is entered (Setup › Advanced › Typing): "keyboard", the default, is Poki's keyboard
    /// with key presses behind it and never the clipboard; "paste" is key presses with a paste for
    /// what the keys cannot type, and no Poki keyboard.
    static let typingMethodKey = "poki.typing.method"
    static var pasteAllowed: Bool { UserDefaults.standard.string(forKey: typingMethodKey) == "paste" }
    private static let pasteOff = "Pasting is off: the owner can choose Paste under Setup › Advanced › Typing."

    /// Drops all paired tunnels without destroying the transport. The next call reconnects them,
    /// which gives PokiCore's existing restart policy the same clean boundary as the runner path.
    func reset() async {
        await inputGate.acquire()
        defer { inputGate.release() }
        async let state: [String: Any]? = try? native.call(["op": "reset"])
        async let picture: [String: Any]? = try? pictures.call(["op": "reset"])
        async let controls: [String: Any]? = try? input.call(["op": "reset"])
        _ = await (state, picture, controls)
        queue.sync {
            focused = nil
            cachedTree = nil
            treeTask = nil
        }
    }

    /// The AX read succeeded but a tap did not land. Serialize with pending HID so a late
    /// input cannot race a replay. Screenshot and AX workers have independent FIFO queues.
    func recoverInput() async throws {
        try await withDeadline(4, "reconnecting touch input") { [self] in
            await inputGate.acquire()
            defer { inputGate.release() }
            try Task.checkCancellation()
            _ = try await input.call(["op": "reset"])
        }
    }

    /// Testing Options: the tunnels are opened when Poki turns on and kept between tasks, so a
    /// phone that later has only cellular (where iOS opens no new tunnel) can still be used.
    static let keepTunnelKey = "poki.native.keepTunnel"
    static var keepsTunnel: Bool { UserDefaults.standard.object(forKey: keepTunnelKey) as? Bool ?? true }

    /// Opens the three tunnels now. How many are open afterwards.
    @discardableResult
    func hold() async -> Int {
        async let state: [String: Any]? = try? native.call(["op": "hold"])
        async let picture: [String: Any]? = try? pictures.call(["op": "hold"])
        async let controls: [String: Any]? = try? input.call(["op": "hold"])
        let answers = await [state, picture, controls]
        return answers.filter { $0?["held"] as? Bool == true }.count
    }

    /// OneFlow (12-09): one screenshot on the pictures lane at a time. A read that gives up on its picture (PokiCore's
    /// 4.5 s) leaves the native call running for up to 15 s, and on a slow iPad every read queued one more behind it.
    /// A read now joins the screenshot already on its way.
    private var shot: (id: Int, task: Task<String, Error>)?
    private var shotCount = 0

    private func screenshotOnLane(_ op: String, join: Bool) async throws -> String {
        let task: Task<String, Error> = queue.sync {
            if join, let shot { return shot.task }
            shotCount += 1
            let id = shotCount
            let task = Task { [pictures] in
                let result = try await pictures.call(["op": op])
                guard let base64 = result["base64"] as? String else { throw Self.failure("the screenshot service returned no image") }
                return base64
            }
            shot = (id, task)
            Task { [weak self] in
                _ = try? await task.value
                guard let self else { return }
                queue.sync { if shot?.id == id { shot = nil } }
            }
            return task
        }
        return try await task.value
    }

    /// OneFlow (12-09): a screenshot taken after this call, for matching what is on screen now. It goes on the same
    /// lane as the reads' pictures, behind the one already on its way (a second tunnel taking screenshots beside this
    /// lane made one of the two time out on the iPad), and its own time starts when its turn comes. The tunnel is
    /// opened first with its own time: a tunnel dropped by a timeout would otherwise reopen inside the 15 s.
    /// `preview`: the CoreDevice JPEG where the launcher has it (screenshot-preview.patch), else the PNG.
    func freshScreenshot(preview: Bool) async throws -> Data {
        _ = try? await pictures.call(["op": "hold"])
        var base64: String
        do {
            base64 = try await screenshotOnLane(preview ? "screenshot_preview" : "screenshot", join: false)
        } catch where preview && (error as NSError).code == 2 {
            // An older launcher does not know the preview op and refuses it before queuing.
            base64 = try await screenshotOnLane("screenshot", join: false)
        }
        guard let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) else { throw Self.failure("the screenshot is not an image") }
        return data
    }

    /// The end of a task with the tunnels kept: only the keyboard and the screen-sharing session go.
    func release() async {
        await inputGate.acquire()
        defer { inputGate.release() }
        async let state: [String: Any]? = try? native.call(["op": "release"])
        async let picture: [String: Any]? = try? pictures.call(["op": "release"])
        async let controls: [String: Any]? = try? input.call(["op": "release"])
        _ = await (state, picture, controls)
        queue.sync {
            focused = nil
            cachedTree = nil
            treeTask = nil
        }
    }

    func send(method: String, url: URL, body: Data?, timeout: Double) async throws -> (status: Int, body: Data) {
        var parts = url.path.split(separator: "/").map(String.init)
        if parts.first == "session", parts.count >= 2 { parts.removeFirst(2) }
        var element: String?
        if parts.first == "element", parts.count >= 3 { element = parts[1]; parts.remove(at: 1) }
        let path = parts.isEmpty ? "/session" : "/" + parts.joined(separator: "/")
        let key = "\(method) \(path)"
        let ownsInput = method == "POST" && !["/session", "/appium/settings"].contains(path)
        if ownsInput { await inputGate.acquire() }
        if ownsInput, path != "/poki/keyboard/release" { holdKeyboard() }
        defer { if ownsInput { inputGate.release() } }
        // Runs before the gate opens: a read after this input never gets a tree from before it.
        defer { if ownsInput { inputSent() } }
        try Task.checkCancellation()
        let input = body.flatMap { try? JSON.parse($0) }
        let sourceIsXML = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "format" })?.value?.lowercased() == "xml"
        let started = Date()
        defer {
            let took = Int(Date().timeIntervalSince(started) * 1000)
            if took > 5 { NSLog("%@", "PokiNativeServices timing: \(key) \(took) ms") }
        }
        do {
            let value = try await answer(key, body: input, element: element, sourceIsXML: sourceIsXML, timeout: timeout)
            return (200, (["value": value] as JSON).data())
        } catch {
            // Only the owner's own tap on the keyboard panel's Take Over is a takeover. A field that
            // moved or a keyboard that closed is an ordinary failure the agent reads and decides on.
            let e = error as NSError
            // "poki typing stopped": the keyboard had the text and stopped part way, so it may be half
            // in the field and is not typed again.
            let code = e.domain != "PokiKeyboard" ? "unknown error" : e.code == 2 ? "poki user takeover" : "poki typing stopped"
            return (500, (["value": ["error": .string(code), "message": .string(error.localizedDescription)]] as JSON).data())
        }
    }

    private func answer(_ key: String, body: JSON?, element: String?, sourceIsXML: Bool, timeout: Double) async throws -> JSON {
        switch key {
        case "GET /status": return ["ready": true, "message": "experimental native services"]
        case "POST /session": return ["sessionId": "native-services"]
        case "DELETE /session", "POST /appium/settings": return .null
        case "GET /wda/screen": return ["screenSize": ["width": .number(screen.width), "height": .number(screen.height)]]
        case "GET /wda/locked":
            // OneFlow (12-10): a tree read in the last 2 s that was not locked answers for it. PokiCore checks before every
            // do, and on 小红书's photo picker a read takes 1–1.5 s: a third of each tap went to this check.
            if let recent = queue.sync(execute: { lastTree }), Date().timeIntervalSince(recent.at) < 2, !Self.looksLocked(recent.tree.value) {
                return .bool(false)
            }
            let tree = try await readTree()
            return .bool(Self.looksLocked(tree))
        case "GET /source":
            let tree = try await readTree()
            return .string(sourceIsXML ? Self.sourceXML(tree) : Self.sourceJSON(tree))
        case "GET /wda/activeAppInfo":
            let tree = try await readTree()
            let app = tree["foreground_app"] as? [String: Any] ?? [:]
            return ["bundleId": .string(app["bundle_id"] as? String ?? ""), "name": .string(app["name"] as? String ?? ""), "pid": .number(Double(app["pid"] as? Int ?? 0))]
        case "GET /screenshot":
            return .string(try await screenshotOnLane("screenshot", join: true))
        case "GET /element/active":
            let tree = try await readTree()
            let elements = tree["elements"] as? [[String: Any]] ?? []
            guard let field = elements.first(where: { $0["focused"] as? Bool == true }) else { throw Self.failure("no element has keyboard focus") }
            queue.sync { focused = field }
            return ["ELEMENT": "focused"]
        case "GET /element/attribute/value":
            guard element == "focused", let field = queue.sync(execute: { focused }) else { throw Self.failure("the focused element is gone") }
            return field["value"].map(Self.json) ?? .null
        case "GET /element/attribute/placeholderValue":
            guard element == "focused", let field = queue.sync(execute: { focused }) else { throw Self.failure("the focused element is gone") }
            return field["placeholder"].map(Self.json) ?? .null
        case "GET /element/rect":
            guard element == "focused", let field = queue.sync(execute: { focused }), let frame = field["frame"] as? [String: Any] else { throw Self.failure("the focused element is gone") }
            return Self.json(frame)
        case "POST /wda/tap":
            try await callPoint("tap", body: body); return .null
        case "POST /wda/touchAndHold":
            let point = try point(body, x: "x", y: "y")
            _ = try await input.call(["op": "long_press", "x": point.x, "y": point.y, "duration_ms": Int((body?["duration"]?.double ?? 1) * 1000)])
            return .null
        case "POST /wda/pressAndDragWithVelocity", "POST /wda/dragfromtoforduration":
            let from = try point(body, x: "fromX", y: "fromY"), to = try point(body, x: "toX", y: "toY")
            let duration = key.contains("pressAndDrag") ? Self.dragMilliseconds(body) : 300
            _ = try await input.call(["op": "drag", "x1": from.x, "y1": from.y, "x2": to.x, "y2": to.y, "duration_ms": duration, "hold_ms": Int((body?["duration"]?.double ?? body?["pressDuration"]?.double ?? 0) * 1000), "end_hold_ms": Int((body?["holdDuration"]?.double ?? 0) * 1000)])
            return .null
        case "POST /actions":
            try await actions(body); return .null
        case "POST /wda/keys":
            let text = (body?["value"]?.array ?? []).compactMap(\.string).joined()
            guard !text.isEmpty else { throw Self.failure("no keys given") }
            if body?["keyboard"]?.bool == true {
                return try await typeThroughKeyboard(text, body: body, timeout: timeout)
            }
            // Hardware key presses, and a paste for what the keys cannot type: the path before the
            // keyboard, and still the one for password fields and apps that take no third-party keyboard.
            let requests = Self.typingRequests(text, frequency: body?["frequency"]?.int)
            // Checked before anything is sent, so no part of the text goes in.
            if !Self.pasteAllowed, requests.contains(where: { $0["op"] as? String == "type_text" }) {
                let why = UserDefaults.standard.string(forKey: PokiKeyboardTyping.lastDeclineKey).map { " (\($0))" } ?? ""
                throw Self.failure("Nothing was typed. This text has characters that key presses cannot type, and Poki's keyboard was not used\(why). \(Self.pasteOff)")
            }
            for request in requests {
                let answer = try await input.call(request)
                try Self.checkTypingResult(answer)
            }
            return .null
        case "POST /poki/keyboard/release":
            await releaseKeyboard()
            return .null
        case "POST /wda/homescreen": _ = try await input.call(["op": "button", "button": "home"]); return .null
        case "POST /wda/lock": _ = try await input.call(["op": "button", "button": "lock"]); return .null
        case "POST /wda/pressButton": _ = try await input.call(["op": "button", "button": body?["name"]?.string ?? ""]); return .null
        case "POST /wda/apps/launch": try await launch(body, terminate: true); return .null
        case "POST /wda/apps/activate": try await launch(body, terminate: false); return .null
        case "POST /wda/apps/terminate":
            guard let bundle = body?["bundleId"]?.string, !bundle.isEmpty else { throw Self.failure("bundleId is needed") }
            _ = try await native.call(["op": "terminate_app", "bundle_id": bundle]); return .null
        case "POST /wda/getPasteboard":
            guard Self.pasteAllowed else { throw Self.failure("The clipboard is not read. \(Self.pasteOff)") }
            let result = try await native.call(["op": "pasteboard_get"])
            let text = result["text"] as? String ?? ""
            return .string(Data(text.utf8).base64EncodedString())
        case "POST /wda/setPasteboard":
            guard Self.pasteAllowed else { throw Self.failure("Nothing was pasted. \(Self.pasteOff)") }
            guard let encoded = body?["content"]?.string, let data = Data(base64Encoded: encoded) else { throw Self.failure("content must be base64 text") }
            _ = try await native.call(["op": "pasteboard_set", "text": String(decoding: data, as: UTF8.self)])
            return .null
        default: throw Self.failure("\(key) is not implemented in the experimental native-services path")
        }
    }

    /// One whole text through Poki's keyboard. `declined` when the keyboard never had the text, so
    /// PokiCore types it the old way; anything else is the keyboard's own account of what it typed.
    private func typeThroughKeyboard(_ text: String, body: JSON?, timeout: Double) async throws -> JSON {
        let keyboard = PokiKeyboardTyping { [weak self] fresh in
            guard let self else { return ("Poki was turned off", false) }
            return try await self.chooseKeyboardFromGlobe(fresh: fresh)
        }
        var options = PokiKeyboardTyping.Options()
        options.clear = body?["clear"]?.bool ?? false
        options.hidden = body?["hidden"]?.bool ?? false
        options.maySwitch = body?["focused"]?.bool ?? false
        options.app = body?["app"]?.string
        options.budget = timeout
        switch try await keyboard.type(text, options) {
        case .typed(let status):
            UserDefaults.standard.removeObject(forKey: PokiKeyboardTyping.lastDeclineKey)
            return ["keyboard": "typed", "check": .string((status.check ?? .unknown).rawValue), "moved": .bool(status.moved), "tail": status.tail.map(JSON.string) ?? .null]
        case .declined(let why):
            // Off unless the owner turns it on: Chinese through the system's Pinyin keyboard, which
            // reads the screen for every word it picks.
            if UserDefaults.standard.bool(forKey: Self.systemPinyinKey), !options.hidden, text.contains(where: NativeIME.isHan), (try? NativeIME.plan(text)) != nil {
                let engine = NativeIME(screen: screen) { [input] request in try await input.call(request) }
                let value = try await engine.type(text, clear: options.clear, frequency: body?["frequency"]?.int)
                return ["keyboard": "typed", "check": "matched", "moved": false, "tail": .string(String(value.suffix(200))), "via": "system Pinyin"]
            }
            UserDefaults.standard.set(why, forKey: PokiKeyboardTyping.lastDeclineKey)
            return ["keyboard": "declined", "why": .string(why)]
        }
    }
    static let systemPinyinKey = "poki.typing.systemPinyin"

    /// The globe key's name in the languages iOS ships most.
    static let globeLabels: Set<String> = ["Next keyboard", "Next Keyboard", "下一个键盘", "下一個鍵盤", "次のキーボード", "다음 키보드", "Clavier suivant", "Nächste Tastatur", "Teclado siguiente", "Siguiente teclado", "Tastiera successiva", "Próximo teclado", "Следующая клавиатура"]

    /// The keyboard the owner had when Poki's was chosen from the globe key's list, to go back to.
    private var keyboardBefore: String?

    /// Where each keyboard sits in the globe key's list, learnt the last time the list was read, with
    /// the globe key's own place then: `[name: [x, y]]` in screen points, "globe" among them. The
    /// list opens at the same place each time, so the next switch needs no look at it.
    static let keyboardListKey = "poki.keyboard.listPlaces"
    /// The keyboard the owner had the last time the list was seen open.
    static let ownerKeyboardKey = "poki.keyboard.ownerKeyboard"

    /// Switches keyboards as a person does with the globe key of the keyboard on screen. `to` nil is
    /// Poki's keyboard, else the keyboard of that name. Returns why it could not, or nil once the
    /// keyboard was chosen, and whether that was the quick way.
    ///
    /// The quick way, when the list's places are known: one touch that holds the globe key, slides to
    /// the keyboard and lifts, as a practised thumb does. Otherwise, or with `fresh`, the key is held,
    /// the list is read, and the keyboard is tapped; the places are kept for next time.
    private func chooseKeyboardFromGlobe(to other: String? = nil, fresh: Bool = false) async throws -> (why: String?, quick: Bool) {
        typealias Item = (label: String, frame: CGRect, selected: Bool)
        func items(_ tree: [String: Any]) -> [Item] {
            (tree["elements"] as? [[String: Any]] ?? []).compactMap { (e: [String: Any]) -> Item? in
                guard let label = e["label"] as? String, !label.isEmpty else { return nil }
                let frame = NativeIME.rect(e["frame"])
                guard frame.width > 4, frame.height > 4 else { return nil }
                // UIAccessibilityTraitSelected: the keyboard in use has the list's tick.
                let traits = e["traits"] as? Int ?? 0
                let selected = e["selected"] as? Bool == true || (traits & 0x4) != 0
                return (label: label, frame: frame, selected: selected)
            }
        }
        func unit(_ point: CGPoint) throws -> (x: Int, y: Int) {
            (try coordinate(point.x, across: screen.width), try coordinate(point.y, across: screen.height))
        }
        func send(_ op: String, at point: CGPoint, _ more: [String: Any] = [:]) async throws {
            let at = try unit(point)
            var request: [String: Any] = ["op": op, "x": at.x, "y": at.y]
            request.merge(more) { $1 }
            _ = try await input.call(request)
            queue.sync { cachedTree = nil }
        }
        func centre(_ frame: CGRect) -> CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
        // The list opens over the keyboard, in the lower part of the screen. Nothing near the top is
        // ever a row of it: Poki's own Live Activity sits in the Dynamic Island with a label that
        // starts with "Poki", and a tap there opens Poki in the middle of the task.
        func inList(_ point: CGPoint) -> Bool { point.y > max(140, screen.height * 0.3) }
        let defaults = UserDefaults.standard
        let name = other ?? PokiKeyboardTyping.displayName
        let places = defaults.dictionary(forKey: Self.keyboardListKey) as? [String: [Double]] ?? [:]
        func place(_ key: String) -> CGPoint? { places[key].flatMap { $0.count == 2 ? CGPoint(x: $0[0], y: $0[1]) : nil } }
        let ownerKnown = defaults.string(forKey: Self.ownerKeyboardKey) != nil
        // One touch: down on the globe key, a hold while the list opens, a slide to the row, up.
        func slide(from globe: CGPoint, to target: CGPoint, known: Set<String>?) async throws {
            let from = try unit(globe), to = try unit(target)
            // The list is read while it is open under the finger only when the owner's own keyboard
            // (the one with the tick) is not known yet: the read is the slow part of a switch.
            let learn = other == nil && !ownerKnown && known != nil
            async let touch = input.call(["op": "drag", "x1": from.x, "y1": from.y, "x2": to.x, "y2": to.y, "hold_ms": learn ? 680 : 460, "duration_ms": 140, "end_hold_ms": 60])
            if learn, let known {
                try? await Task.sleep(nanoseconds: 540_000_000)
                queue.sync { cachedTree = nil }
                if let open = try? await readTree(),
                   let had = items(open).first(where: { !known.contains($0.label) && inList(centre($0.frame)) && $0.selected && !$0.label.hasPrefix(name) })?.label {
                    queue.sync { keyboardBefore = had }
                    defaults.set(had, forKey: Self.ownerKeyboardKey)
                }
            }
            _ = try await touch
            queue.sync { cachedTree = nil }
        }
        // The last switch from these places worked a moment ago: no screen read at all. The caller
        // checks that the panel answered and asks again afresh when it did not.
        if !fresh, PokiKeyboardTyping.quickTrusted, ownerKnown || other != nil,
           let was = place("globe"), let target = place(name), inList(target), inList(was) {
            try await slide(from: was, to: target, known: nil)
            return (nil, true)
        }
        let before = items(try await readTree())
        guard let globe = before.first(where: { Self.globeLabels.contains($0.label) }) else {
            return ("no keyboard with a globe key is on screen (no text field has the focus, or the field takes only its own keyboard)", false)
        }
        if !fresh, let was = place("globe"), let target = place(name), inList(target),
           abs(was.x - globe.frame.midX) < 2, abs(was.y - globe.frame.midY) < 2 {
            try await slide(from: centre(globe.frame), to: target, known: Set(before.map(\.label)))
            return (nil, true)
        }
        try await send("long_press", at: centre(globe.frame), ["duration_ms": 560])
        let known = Set(before.map(\.label))
        // The list opens under the finger and stays after it lifts.
        var listed: [Item] = [], item: Item?
        for wait in [60, 200, 450] {
            try await Task.sleep(nanoseconds: UInt64(wait) * 1_000_000)
            listed = items(try await readTree()).filter { !known.contains($0.label) && inList(centre($0.frame)) }
            item = listed.first { $0.label == name } ?? listed.first { $0.label.hasPrefix(name) }
            if item != nil { break }
        }
        guard let item else {
            // Close the list where it opened, so the next touch is not spent on it.
            try? await send("tap", at: centre(globe.frame))
            defaults.removeObject(forKey: Self.keyboardListKey)
            return (other == nil
                ? "the globe key's list did not show \(name) (is the Poki keyboard turned on under Settings › Poki › Keyboards?)"
                : "the globe key's list did not show \(name)", false)
        }
        var learnt: [String: [Double]] = ["globe": [globe.frame.midX, globe.frame.midY]]
        for entry in listed { learnt[entry.label] = [entry.frame.midX, entry.frame.midY] }
        if item.label != name { learnt[name] = learnt[item.label] }
        defaults.set(learnt, forKey: Self.keyboardListKey)
        if other == nil {
            let had = listed.first { $0.selected && $0.label != item.label }?.label
            queue.sync { keyboardBefore = had }
            if let had { defaults.set(had, forKey: Self.ownerKeyboardKey) }
        }
        try await send("tap", at: centre(item.frame))
        return (nil, false)
    }

    /// Poki's keyboard gives way to the owner's own at the end of a task: through the globe key's
    /// list when Poki's keyboard was chosen from it, else by the keyboard itself.
    private func releaseKeyboard() async {
        if let directory = KeyboardLink.directory { KeyboardLink.remove(KeyboardLink.holdFile, in: directory) }
        heldAt = .distantPast
        let seen: String? = queue.sync { defer { keyboardBefore = nil }; return keyboardBefore }
        // The keyboard seen ticked in this task, else the one seen the last time the list was read.
        let had = seen ?? UserDefaults.standard.string(forKey: Self.ownerKeyboardKey)
        // Only when the panel is up: a globe key held on the owner's own keyboard would change it.
        if let had, PokiKeyboardTyping.setting(PokiKeyboardTyping.switchBackKey), PokiKeyboardTyping.lastStatus?.visible == true {
            do {
                let chosen = try await chooseKeyboardFromGlobe(to: had)
                if chosen.why == nil, await panelGone(within: chosen.quick ? 0.9 : 1.5) { return }
                // The list was not where it was last time: once more, reading it.
                if chosen.quick, try await chooseKeyboardFromGlobe(to: had, fresh: true).why == nil, await panelGone(within: 1.5) { return }
            } catch {}
        }
        PokiKeyboardTyping.release()
    }

    private func panelGone(within seconds: Double) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if PokiKeyboardTyping.lastStatus?.visible != true { return true }
            try? await Task.sleep(nanoseconds: 30_000_000)
        }
        return PokiKeyboardTyping.lastStatus?.visible != true
    }

    /// While an agent works, the panel is told to stay up with nothing to type (KeyboardLink.Hold),
    /// so it is there for the next field. Renewed with the agent's inputs, at most every 20 s.
    private var heldAt = Date.distantPast
    private func holdKeyboard() {
        guard typesThroughKeyboard, PokiKeyboardTyping.available, Date().timeIntervalSince(heldAt) > 20, let directory = KeyboardLink.directory else { return }
        heldAt = Date()
        // A leave asked for at the end of the last task must not send the panel away in this one.
        KeyboardLink.remove(KeyboardLink.releaseFile, in: directory)
        KeyboardLink.write(KeyboardLink.Hold(expires: Date().addingTimeInterval(180)), KeyboardLink.holdFile, in: directory)
    }

    private func callPoint(_ op: String, body: JSON?) async throws {
        let point = try point(body, x: "x", y: "y")
        _ = try await input.call(["op": op, "x": point.x, "y": point.y])
    }

    private func launch(_ body: JSON?, terminate: Bool) async throws {
        guard let bundle = body?["bundleId"]?.string, !bundle.isEmpty else { throw Self.failure("bundleId is needed") }
        var request: [String: Any] = ["op": "launch_app", "bundle_id": bundle, "terminate_existing": terminate]
        // OneFlow: a link for the app to open as it comes up (launch-payload-url.patch), from whatever app is in front.
        if let url = body?["url"]?.string, !url.isEmpty { request["payload_url"] = url }
        let result = try await native.call(request)
        if request["payload_url"] != nil, result["isError"] as? Bool == true {
            throw Self.failure(result["error"] as? String ?? "the app did not start with the link")
        }
    }

    /// PokiCore sends every humanized tap, hold, drag and pinch as W3C pointer actions. Preserve
    /// every sampled point and its relative time for the native multitouch HID service.
    private func actions(_ body: JSON?) async throws {
        let sources = body?["actions"]?.array ?? []
        guard (1...5).contains(sources.count) else { throw Self.failure("W3C actions need 1 to 5 touch pointers") }
        let fingers = try sources.map(finger)
        _ = try await input.call(["op": "draw_fingers", "fingers": fingers])
    }

    func finger(_ source: JSON) throws -> [[String: Any]] {
        guard source["type"]?.string == "pointer",
              source["parameters"]?["pointerType"]?.string == "touch"
        else { throw Self.failure("W3C actions support touch pointers only") }
        var x: Double?, y: Double?, elapsed = 0.0
        var touching = false, lifted = false
        var points: [[String: Any]] = []
        for action in source["actions"]?.array ?? [] {
            switch action["type"]?.string {
            case "pointerMove":
                guard let nextX = action["x"]?.double, let nextY = action["y"]?.double else {
                    throw Self.failure("a pointerMove needs x and y")
                }
                x = nextX; y = nextY
                if touching {
                    elapsed += max(0.001, action["duration"]?.double ?? 0)
                    points.append(["x": try coordinate(nextX, across: screen.width), "y": try coordinate(nextY, across: screen.height), "time_ms": elapsed])
                }
            case "pointerDown":
                guard !touching, let x, let y else { throw Self.failure("pointerDown needs an initial pointerMove") }
                touching = true
                points.append(["x": try coordinate(x, across: screen.width), "y": try coordinate(y, across: screen.height), "time_ms": 0.0])
            case "pause":
                guard touching, let x, let y else { throw Self.failure("pause needs a pointerDown") }
                elapsed += max(0.001, action["duration"]?.double ?? 0)
                points.append(["x": try coordinate(x, across: screen.width), "y": try coordinate(y, across: screen.height), "time_ms": elapsed])
            case "pointerUp":
                guard touching else { throw Self.failure("pointerUp needs a pointerDown") }
                touching = false; lifted = true
            default: throw Self.failure("unsupported W3C pointer action: \(action["type"]?.string ?? "missing type")")
            }
        }
        guard lifted, !touching, let x, let y, !points.isEmpty else { throw Self.failure("the touch pointer did not lift") }
        if points.count == 1 {
            points.append(["x": try coordinate(x, across: screen.width), "y": try coordinate(y, across: screen.height), "time_ms": 50.0])
        }
        return points
    }

    /// Coalesces PokiCore's parallel source and foreground requests into the one accessibility read
    /// the Mac/Linux bridge already returns. The short cache never survives an action's 300 ms settle.
    private func readTree() async throws -> [String: Any] {
        // OneFlow (12-10): neither the cache nor a read on its way is used across a touch or a key sent after it began.
        let (task, inputs): (Task<Tree, Error>, Int) = queue.sync {
            if let cachedTree, cachedTree.inputs == self.inputs, Date().timeIntervalSince(cachedTree.at) < 0.15 {
                return (Task { cachedTree.tree }, cachedTree.inputs)
            }
            if let treeTask, treeTask.inputs == self.inputs { return treeTask }
            let task = Task { Tree(value: try await native.call(["op": "ax_tree"])) }
            treeTask = (task, self.inputs)
            // A read never opens the input lane: its screen-sharing session takes the camera from every
            // app, so it opens only for a touch or a key and closes 5 s after the last one.
            return (task, self.inputs)
        }
        do {
            let tree = try await task.value
            queue.sync {
                lastTree = (Date(), tree)
                if inputs == self.inputs { cachedTree = (Date(), tree, inputs) }
                if treeTask?.inputs == inputs { treeTask = nil }
            }
            return tree.value
        } catch {
            queue.sync { if treeTask?.inputs == inputs { treeTask = nil } }
            throw error
        }
    }

    /// OneFlow (12-10): a touch or a key went out; trees read before it are the screen before it.
    private func inputSent() {
        queue.sync {
            inputs += 1
            cachedTree = nil
        }
    }

    /// WDA velocity is in screen points/second, not normalized HID units/second.
    static func dragMilliseconds(_ body: JSON?) -> Int {
        let distance = hypot((body?["toX"]?.double ?? 0) - (body?["fromX"]?.double ?? 0),
                             (body?["toY"]?.double ?? 0) - (body?["fromY"]?.double ?? 0))
        return max(80, Int(distance / max(1, body?["velocity"]?.double ?? 1000) * 1000))
    }

    private func point(_ body: JSON?, x: String, y: String) throws -> (x: Int, y: Int) {
        guard let px = body?[x]?.double, let py = body?[y]?.double else { throw Self.failure("\(x) and \(y) are needed") }
        return (try coordinate(px, across: screen.width), try coordinate(py, across: screen.height))
    }
    /// CoreDevice HID uses 0...65535 over each full display axis, while WDA and PokiCore use UIKit
    /// points. Use the same end-point mapping as the Mac/Linux bridge.
    private func coordinate(_ value: Double, across: CGFloat) throws -> Int {
        guard value.isFinite, across.isFinite, across > 1, value >= 0, value < Double(across) else {
            throw Self.failure("Touch coordinates must be finite and inside the current viewport")
        }
        return max(0, min(65_535, Int((value / Double(across - 1) * 65_535).rounded())))
    }
    static func checkTypingResult(_ answer: [String: Any]) throws {
        if answer["isError"] as? Bool == true {
            throw Self.failure(answer["instruction"] as? String ?? answer["reason"] as? String ?? "Typing was not confirmed; read the field before retrying")
        }
    }

    /// Keep edit keys as keystrokes, including those embedded in Unicode text.
    /// Never turn a count of backspaces into Select All/Delete or paste Tab/Return literally.
    static func typingRequests(_ text: String, frequency: Int?) -> [[String: Any]] {
        func keys(_ value: String) -> [String: Any] {
            var request: [String: Any] = ["op": "type_keys", "text": value]
            if let frequency { request["frequency"] = frequency }
            return request
        }
        if hidCanType(text) { return [keys(text)] }
        var requests: [[String: Any]] = []
        var run = ""
        var controls = false
        func flush() {
            guard !run.isEmpty else { return }
            requests.append(hidCanType(run) ? keys(run) : ["op": "type_text", "text": run, "clear": false, "submit": false])
            run = ""
        }
        for scalar in text.unicodeScalars {
            let isControl = scalar.value == 8 || scalar.value == 9 || scalar.value == 10
            if isControl != controls { flush(); controls = isControl }
            run.unicodeScalars.append(scalar)
        }
        flush()
        return requests
    }

    private static func hidCanType(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { scalar in
            scalar.value == 8 || scalar.value == 9 || scalar.value == 10 || (32...126).contains(scalar.value)
        }
    }
    private static func looksLocked(_ tree: [String: Any]) -> Bool {
        let app = tree["foreground_app"] as? [String: Any]
        guard app?["bundle_id"] as? String == "com.apple.springboard" else { return false }
        let elements = tree["elements"] as? [[String: Any]] ?? []
        let words = elements.flatMap { [$0["identifier"], $0["label"], $0["placeholder"]] }
            .compactMap { $0 as? String }.joined(separator: " ").lowercased()
        // SpringBoard also owns Home, alerts and the app switcher. Only lock/passcode vocabulary (or
        // a secure field on SpringBoard) is treated as locked, so ordinary system prompts still work.
        return words.contains("unlock") || words.contains("passcode") || words.contains("locked")
            || elements.contains { ($0["role"] as? String) == "SecureTextField" }
    }
    private static func failure(_ text: String) -> NSError { NSError(domain: "PokiNativeServices", code: 3, userInfo: [NSLocalizedDescriptionKey: text]) }

    /// Turns the bridge's flat preorder accessibility records back into the JSON hierarchy PokiCore
    /// already consumes from WDA. Parent indices preserve containment and hit testing.
    private static func sourceJSON(_ tree: [String: Any]) -> String {
        let elements = tree["elements"] as? [[String: Any]] ?? []
        var nodes: [[String: Any]] = elements.map { element in
            let frame = element["frame"] as? [String: Any] ?? [:]
            return ["type": "XCUIElementType\(element["role"] as? String ?? "Other")", "name": element["identifier"] ?? element["label"] ?? "", "label": element["label"] ?? "", "value": element["value"] ?? "", "rect": frame, "children": []]
        }
        if nodes.isEmpty { return "{\"type\":\"XCUIElementTypeApplication\",\"children\":[]}" }
        for index in nodes.indices.reversed() {
            guard let parent = elements[index]["parent"] as? Int, nodes.indices.contains(parent) else { continue }
            var children = nodes[parent]["children"] as? [[String: Any]] ?? []
            children.insert(nodes[index], at: 0)
            nodes[parent]["children"] = children
        }
        let roots = elements.indices.filter { elements[$0]["parent"] is NSNull || elements[$0]["parent"] == nil }.map { nodes[$0] }
        let root: [String: Any] = roots.count == 1 ? roots[0] : ["type": "XCUIElementTypeApplication", "children": roots]
        let data = (try? JSONSerialization.data(withJSONObject: root)) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    /// PokiCore's production configuration asks WDA for XML. The native AX service returns the same
    /// fields as a flat preorder list, so preserve its parent relationships in WDA's XML shape too.
    private static func sourceXML(_ tree: [String: Any]) -> String {
        let elements = tree["elements"] as? [[String: Any]] ?? []
        var children: [Int: [Int]] = [:]
        var roots: [Int] = []
        for index in elements.indices {
            if let parent = elements[index]["parent"] as? Int, elements.indices.contains(parent) {
                children[parent, default: []].append(index)
            } else {
                roots.append(index)
            }
        }
        func escaped(_ value: Any?) -> String {
            guard let value, !(value is NSNull) else { return "" }
            return String(describing: value)
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
                .replacingOccurrences(of: "'", with: "&apos;")
        }
        func node(_ index: Int) -> String {
            let element = elements[index]
            let frame = element["frame"] as? [String: Any] ?? [:]
            let type = "XCUIElementType\(element["role"] as? String ?? "Other")"
            let attributes = [
                ("name", element["identifier"] ?? element["label"]),
                ("label", element["label"]), ("value", element["value"]),
                ("x", frame["x"]), ("y", frame["y"]),
                ("width", frame["width"]), ("height", frame["height"]),
            ].map { "\($0.0)=\"\(escaped($0.1))\"" }.joined(separator: " ")
            let nested = (children[index] ?? []).map(node).joined()
            return nested.isEmpty ? "<\(type) \(attributes)/>" : "<\(type) \(attributes)>\(nested)</\(type)>"
        }
        let content = roots.map(node).joined()
        return "<?xml version=\"1.0\" encoding=\"UTF-8\"?><AppiumAUT>\(content.isEmpty ? "<XCUIElementTypeApplication/>" : content)</AppiumAUT>"
    }

    private static func json(_ value: Any) -> JSON {
        switch value {
        case let value as String: .string(value)
        case let value as Bool: .bool(value)
        case let value as NSNumber: .number(value.doubleValue)
        case let value as [String: Any]: .object(value.mapValues(json))
        case let value as [Any]: .array(value.map(json))
        default: .null
        }
    }
}
