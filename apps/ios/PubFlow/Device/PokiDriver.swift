import Foundation
import ImageIO
import PokiCore
import UIKit
import UniformTypeIdentifiers

/// This device driving itself with Poki, as the Poki app wires it on iOS 27: PokiCore's `look` / `do` over Poki's
/// native services (NativeServicesWDA: accessibility tree, screenshots and HID through the loopback). Finding elements,
/// tapping by element number, waiting and converting points are all PokiCore's; nothing here measures the screen.
final class PokiDriver: DeviceDriver, @unchecked Sendable {
    /// PokiCore holds its host weakly: kept here.
    private let host: PokiDriverHost
    /// Poki's native services on a device; a test build's fake phone on the simulator (FakePhone).
    let transport: HTTPTransport
    private let core: PokiCore
    private let lock = NSLock()
    private var note = ""
    private var watcher: Task<Void, Never>?

    /// `agent`: the publishing agent's own (PhoneAgent): Poki's approval rules on, with every step they hold for
    /// answered no at once. A Post, 发表 or delete in 小红书 or WeChat is then never sent, whatever the model asks.
    enum ScreenMode { case standard, model, elementsOnly, agent }

    /// `screen`: the screen in points, in the current orientation, as the Poki app gives it (UIScreen.main by default).
    /// `transport`: what PokiCore talks to; Poki's native services when nil.
    @MainActor
    init(screen: CGSize? = nil, mode: ScreenMode = .standard, transport: HTTPTransport? = nil) {
        // Poki's paste typing (Setup › Advanced › Typing › Paste): key presses with a paste for what the keys cannot
        // type, so Chinese text goes in without Poki's own keyboard.
        UserDefaults.standard.set("paste", forKey: NativeServicesWDA.typingMethodKey)
        let transport = transport ?? NativeServicesWDA(screen: screen ?? UIScreen.main.bounds.size)
        let host = PokiDriverHost(transport: transport)
        var config = CoreConfig()
        config.includeScreenshots = mode != .elementsOnly
        if mode == .model || mode == .agent {
            // A Retina iPad image can take most of the native screenshot service’s 15-second budget.
            config.readTimeout = 15
            config.toolDeadline = 40
        }
        if let own = Bundle.main.bundleIdentifier { config.ownApps.append(own) }
        if mode == .agent {
            config.sensitive = Self.agentRules
            // Nobody is asked on this device: the watcher below says no as soon as a step asks.
            config.approvalWait = 3
        } else {
            // Runs stop before every Post button; nothing is sent, so no step waits for an approval on this device.
            config.sensitive.enabled = false
        }
        self.host = host
        self.transport = transport
        core = PokiCore(config: config, host: host, transport: transport)
        if mode == .agent {
            let core = self.core
            watcher = Task {
                for await event in core.events {
                    if case .approvalRequested(let approval) = event { core.resolveApproval(id: approval.id, approved: false) }
                }
            }
        }
    }

    deinit { watcher?.cancel() }

    /// The same device (and transport) in another mode: the runner's own driver, a fake phone included.
    @MainActor
    func with(mode: ScreenMode) -> PokiDriver { PokiDriver(mode: mode, transport: transport) }

    /// Poki's rules, with 小红书 counted among the apps where a sending word sends, and the words both apps give their Post
    /// buttons (发表, 发笔记, 发日常).
    static let agentRules: SensitivityRules = {
        var rules = SensitivityRules()
        rules.enabled = true
        rules.messagingApps.removeAll { $0 == ScreenLabels.weChatBundle }
        return rules
    }()

    /// One of PokiCore's tools (look, do, status) as a model calls it, `arguments` the JSON object it sent.
    func tool(_ name: String, _ arguments: String) async -> DeviceAnswer {
        Self.answer(await core.callTool(name, arguments: arguments))
    }

    func look(full: Bool) async -> DeviceAnswer {
        Self.answer(await core.callTool("look", arguments: full ? #"{"full":true}"# : "{}"))
    }

    func act(_ actions: String) async -> DeviceAnswer {
        guard let data = actions.data(using: .utf8), (try? JSONSerialization.jsonObject(with: data)) is [Any] else {
            return DeviceAnswer(text: "actions is not a JSON array: \(actions.prefix(200))", jpeg: nil, isError: true)
        }
        return Self.answer(await core.callTool("do", arguments: #"{"actions":"# + actions + "}"))
    }

    /// Asked, not awaited: iOS may first ask "Open in WeChat?", and that is answered by a later `act` (by element).
    @MainActor
    func open(_ url: URL) -> Bool {
        guard UIApplication.shared.applicationState == .active else { return false }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
        return true
    }

    func screenshot() async -> Data? {
        if let native = transport as? NativeServicesWDA { return try? await native.freshScreenshot(preview: false) }
        // A fake phone: its own picture.
        guard let url = URL(string: "http://10.7.0.1/screenshot"), let r = try? await transport.send(method: "GET", url: url, body: nil, timeout: 5),
              let json = try? JSONSerialization.jsonObject(with: r.body) as? [String: Any], let base64 = json["value"] as? String else { return nil }
        return Data(base64Encoded: base64)
    }

    func screenshotPreview() async throws -> Data {
        guard let native = transport as? NativeServicesWDA else {
            if let png = await screenshot() { return png }
            throw PublishFailure(reason: "小红书选图页截图失败：没有截图服务")
        }
        var notes: [String] = []
        defer { lock.withLock { note = notes.joined(separator: "；") } }
        var last = ""
        let began = ContinuousClock.now
        var attempt = 0
        while true {
            attempt += 1
            let started = ContinuousClock.now
            func took() -> Int { Int((ContinuousClock.now - started) / .milliseconds(1)) }
            do {
                let image = try await native.freshScreenshot(preview: true)
                notes.append("第 \(attempt) 次 \(took()) ms，\(image.count / 1024) KB")
                return image
            } catch {
                last = error.localizedDescription
                notes.append("第 \(attempt) 次 \(took()) ms 没拿到：\(last)")
                if ContinuousClock.now - began >= Self.pickerShotPatience || Task.isCancelled { break }
                try? await Task.sleep(for: .seconds(2))
            }
        }
        let minutes = Int((ContinuousClock.now - began) / .seconds(60))
        throw PublishFailure(reason: "小红书选图页截图失败（\(max(1, minutes)) 分钟里试了 \(attempt) 次）：" + last)
    }

    /// How long the picker's screenshot is tried before the run stops.
    static let pickerShotPatience: Duration = .seconds(240)

    var shotNote: String { lock.withLock { note } }

    func setClipboard(_ text: String) async -> Bool {
        guard let url = URL(string: "http://10.7.0.1/wda/setPasteboard"),
              let body = try? JSONSerialization.data(withJSONObject: ["content": Data(text.utf8).base64EncodedString(), "contentType": "plaintext"]),
              let r = try? await transport.send(method: "POST", url: url, body: body, timeout: 3) else { return false }
        return r.status == 200
    }

    func openIn(_ bundle: String, _ url: URL, fresh: Bool) async -> Bool {
        guard let wda = URL(string: "http://10.7.0.1/wda/apps/" + (fresh ? "launch" : "activate")),
              let body = try? JSONSerialization.data(withJSONObject: ["bundleId": bundle, "url": url.absoluteString]) else { return false }
        for attempt in 0..<(transport is NativeServicesWDA ? 2 : 1) {
            if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
            if let r = try? await transport.send(method: "POST", url: wda, body: body, timeout: 15), r.status == 200 { return true }
        }
        return false
    }

    func recoverInput() async throws { try await (transport as? NativeServicesWDA)?.recoverInput() }

    /// What PokiCore's host restartRunner asks for: the native-services tunnels dropped, so the next call opens them
    /// again (Poki's AppModel does the same).
    func restart() async {
        guard let native = transport as? NativeServicesWDA else { return }
        await native.reset()
    }

    private static func answer(_ a: PokiCore.ToolAnswer) -> DeviceAnswer {
        DeviceAnswer(text: a.text, jpeg: a.jpeg, isError: a.isError)
    }
}

/// PokiCore's host, after Poki's AppCoreHost (native/ios-app/Poki/Runtime/LiveCore.swift), the parts OneFlow needs:
/// JPEG encoding as Poki does it; native services are always "running"; a restart drops their tunnels; no relay, so
/// no key. Text recognition stays PokiCore's default (Vision).
final class PokiDriverHost: CoreHost, @unchecked Sendable {
    struct NoRelay: Error {}
    private let transport: HTTPTransport

    init(transport: HTTPTransport) { self.transport = transport }

    func signingKey() throws -> RelayKey { throw NoRelay() }
    func accessHashes() -> [String] { [] }
    func runnerState() -> RunnerState { .running }
    func restartRunner() { Task { [transport] in await (transport as? NativeServicesWDA)?.reset() } }
    func warmUp() {}

    func jpeg(fromPNG png: Data, width: Int, quality: Double) throws -> Data {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                          kCGImageSourceThumbnailMaxPixelSize: Self.maxSide(source, width: width)] as CFDictionary) else {
            throw NSError(domain: "Poki", code: 2, userInfo: [NSLocalizedDescriptionKey: "the screenshot is not an image"])
        }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { throw NSError(domain: "Poki", code: 3) }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw NSError(domain: "Poki", code: 4) }
        return out as Data
    }

    /// The thumbnail limit is the longer side; a portrait screenshot `width` wide has a longer height, so the limit is
    /// the height that width gives (Poki's AppCoreHost.maxSide).
    private static func maxSide(_ source: CGImageSource, width: Int) -> Int {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Double, let h = props[kCGImagePropertyPixelHeight] as? Double, w > 0 else { return width }
        return Int((Double(width) * max(w, h) / w).rounded())
    }
}
