#if DEBUG
import Foundation

/// DEBUG: a stand-in for the phone's screen in which the person goes to another app (飞书) part-way and then comes back
/// through OneFlow (as a tap on the notification does), to look at what a run does then (`-pfRunnerFake YES
/// -pfFakeInterrupt YES`): 小红书 in front, `awayAt` seconds later 飞书, `awayFor` seconds after that OneFlow; a launch of
/// 小红书 puts it back in front.
final class FakeInterruptDriver: DeviceDriver, @unchecked Sendable {
    private let lock = NSLock()
    private let start = Date()
    private let awayAt: Double
    private let awayFor: Double
    private var launchedBack = false
    private(set) var log: [String] = []

    init(awayAt: Double = 6, awayFor: Double = 14) {
        self.awayAt = awayAt
        self.awayFor = awayFor
    }

    private var app: String {
        let t = Date().timeIntervalSince(start)
        if launchedBack || t < awayAt { return "rednote" }
        return t < awayAt + awayFor ? "飞书" : "OneFlow"
    }

    private func listing(_ did: [String] = []) -> String {
        let front = app
        let rows: [(String, String)] = front == "rednote" ? [("Button", "Next"), ("TextField", "Add a title")]
            : front == "飞书" ? [("StaticText", "消息"), ("Button", "回复")] : [("StaticText", "设置")]
        var out = ["app: \(front)   read: ok"] + did.map { "did: \($0)" } + ["screen_changed: false"]
        out.append("elements (\(rows.count), a new screen):")
        for (i, r) in rows.enumerated() { out.append(" \(i + 1) \(r.0) \"\(r.1)\" [0,\(60 + i * 50),300,40]") }
        return out.joined(separator: "\n")
    }

    func look(full: Bool) async -> DeviceAnswer {
        lock.lock(); defer { lock.unlock() }
        log.append("look \(app)")
        return DeviceAnswer(text: listing(), jpeg: nil, isError: false)
    }

    func act(_ actions: String) async -> DeviceAnswer {
        lock.lock(); defer { lock.unlock() }
        log.append("act \(app) \(actions)")
        var did: [String] = []
        if actions.contains("launch") { launchedBack = true; did.append("launch (sent, 5 ms)") } else { did.append("wait_until (sent, 5 ms)") }
        return DeviceAnswer(text: listing(did), jpeg: nil, isError: false)
    }

    @MainActor func open(_ url: URL) -> Bool { true }
    func screenshot() async -> Data? { nil }
    func restart() async {}
}
#endif
