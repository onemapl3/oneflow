#if DEBUG
import Foundation

final class FakeLeftoverDriver: DeviceDriver, @unchecked Sendable {
    static var mode: String? {
        #if targetEnvironment(simulator)
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-pfFakeLeftover"), i + 1 < args.count else { return nil }
        return args[i + 1] == "launch" ? "launch" : "post"
        #else
        return nil
        #endif
    }
    static var enabled: Bool { mode != nil }

    private let lock = NSLock()
    private let everywhere = FakeLeftoverDriver.mode == "launch"
    private var front = "OneFlow"
    private var page = "profile"

    private func show(_ url: URL?) {
        front = "rednote"
        page = everywhere || url?.absoluteString.hasPrefix("xhsdiscover://post") == true ? "leftover" : "profile"
    }

    private func listing(_ did: [String] = []) -> String {
        let rows: [(String, String, String)]
        switch (front, page) {
        case ("rednote", "leftover"):
            rows = [("StaticText", "Continue editing image note?", "[120,420,560,30]"),
                    ("Button", "Save draft", "[120,480,270,50]"), ("Button", "Edit", "[410,480,270,50]")]
        case ("rednote", _):
            rows = [("StaticText", "示例甲", "[40,200,300,30]"), ("StaticText", "rednote ID：demo_photo", "[40,240,300,20]"),
                    ("Button", "Edit profile", "[40,280,200,36]")]
        default:
            rows = [("StaticText", "发布稿", "[40,100,300,30]")]
        }
        var out = ["app: \(front)   read: ok"] + did.map { "did: \($0)" } + ["screen_changed: false"]
        out.append("elements (\(rows.count), a new screen):")
        for (i, r) in rows.enumerated() { out.append(" \(i + 1) \(r.0) \"\(r.1)\" \(r.2)") }
        return out.joined(separator: "\n")
    }

    func look(full: Bool) async -> DeviceAnswer {
        lock.lock(); defer { lock.unlock() }
        return DeviceAnswer(text: listing(), jpeg: nil, isError: false)
    }

    func act(_ actions: String) async -> DeviceAnswer {
        lock.lock(); defer { lock.unlock() }
        if actions.contains("\"tap\"") { NSLog("FakeLeftover tap on \(front)/\(page): \(actions)") }
        var did = ["wait_until (sent, 5 ms)"]
        if actions.contains("launch") {
            if let me = Bundle.main.bundleIdentifier, actions.contains(me) { front = "OneFlow" } else { show(nil) }
            did = ["launch (sent, 5 ms)"]
        }
        return DeviceAnswer(text: listing(did), jpeg: nil, isError: false)
    }

    func openIn(_ bundle: String, _ url: URL, fresh: Bool) async -> Bool {
        lock.lock(); defer { lock.unlock() }
        show(url)
        return true
    }

    @MainActor func open(_ url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        show(url)
        return true
    }

    func screenshot() async -> Data? { nil }
    func restart() async {}
}
#endif
