import Combine
import Foundation
import PokiCore

/// The developer disk image Poki's native services need mounted, and mounting it again after the device restarts (iOS
/// unmounts it on every restart; until it is back, every read of the screen fails). After Poki's
/// native/ios-app/Poki/Runtime/DiskImageStore.swift (the download, kept in this app's container, checked against its
/// BuildManifest by PokiCore's DeveloperDiskImage) and its RustLauncher (PokiLauncher's C ABI): the launcher with
/// `in_process` mounts the image when `ddi::mounted` says it is not, reports `running`, and is stopped again.
@MainActor
final class DiskImage: ObservableObject {
    static let shared = DiskImage()

    enum State: Equatable { case missing, downloading(String), ready(String), failed(String) }
    @Published private(set) var state: State = .missing
    /// The last mount in a sentence, for 设置 → 当发布机 and the run's record; empty before one ran.
    @Published private(set) var mountNote = ""
    /// Mounted (or found mounted) since this app started: not asked again until a read of the screen fails.
    private(set) var mounted = false
    private var mounting: Task<Bool, Never>?

    private init() {
        if let build = try? DeveloperDiskImage.verify(AppFiles.ddiDirectory) { state = .ready(build) }
    }

    var isReady: Bool { if case .ready = state { return true } else { return false } }

    /// Downloads the image once (PokiCore checks every file); true when it is there and whole.
    func ensureDownloaded() async -> Bool {
        if let build = try? DeveloperDiskImage.verify(AppFiles.ddiDirectory) { state = .ready(build); return true }
        state = .downloading("开始下载")
        do {
            let build = try await DeveloperDiskImage.ensure(in: AppFiles.ddiDirectory) { step in
                Task { @MainActor [weak self] in
                    let file = step.hasPrefix("Downloading ") ? String(step.dropFirst("Downloading ".count)) : step
                    if case .downloading = self?.state { self?.state = .downloading(file) }
                }
            }
            state = .ready(build)
            return true
        } catch {
            state = .failed("\(error)")
            return false
        }
    }

    /// The image mounted on this device, mounting it when it is not (after a restart). Needs the pairing and the
    /// loopback, as every read of the screen does. `again`: ask the device even when this app mounted it before (a read
    /// failed since: the device may have restarted under a running app).
    @discardableResult
    func ensureMounted(again: Bool = false) async -> Bool {
        if mounted, !again { return true }
        if let mounting { return await mounting.value }
        let task = Task { await mount() }
        mounting = task
        let ok = await task.value
        mounting = nil
        return ok
    }

    private func mount() async -> Bool {
        guard FileManager.default.fileExists(atPath: AppFiles.pairingFile.path) else { mountNote = "还没有配对"; return false }
        guard await ensureDownloaded() else { mountNote = "开发者磁盘映像没有下载好"; return false }
        mountNote = "正在挂载开发者磁盘映像…"
        let config: [String: Any] = ["device_address": "10.7.0.1", "pairing_file": AppFiles.pairingFile.path, "host_name": DeviceSetup.hostName,
                                     "ddi_dir": AppFiles.ddiDirectory.path, "wda_port": 8100, "in_process": true, "local_ddi": false]
        let outcome = await Launcher.run(config, timeout: 90)
        switch outcome {
        case .running:
            mounted = true
            mountNote = "开发者磁盘映像已挂载"
        case .failed(let detail, let code):
            mounted = false
            if code == "ddi_bad" { try? FileManager.default.removeItem(at: AppFiles.ddiDirectory); state = .missing }
            mountNote = "开发者磁盘映像没有挂上：" + detail
        case .timedOut(let last):
            mounted = false
            mountNote = "开发者磁盘映像没有挂上（停在「\(last)」）"
        case .unavailable:
            mounted = false
            mountNote = "这个安装包不能挂载开发者磁盘映像"
        }
        return mounted
    }

    #if PUBFLOW_TESTING
    /// Test builds (`-pfDDICheck`): download and check the image, then one launcher run as `ensureMounted` makes it, and
    /// write what happened to Documents/ddi-check.txt. On the simulator there is no device at 10.7.0.1, so the launcher
    /// is to fail and say why; on a device it mounts.
    static func check() async {
        var lines = ["start \(Date())"]
        let downloaded = await shared.ensureDownloaded()
        lines.append("download: \(downloaded) \(shared.state)")
        let files = (try? FileManager.default.contentsOfDirectory(atPath: AppFiles.ddiDirectory.path)) ?? []
        lines.append("files: " + files.sorted().joined(separator: ", "))
        let config: [String: Any] = ["device_address": "10.7.0.1", "pairing_file": AppFiles.pairingFile.path, "host_name": DeviceSetup.hostName,
                                     "ddi_dir": AppFiles.ddiDirectory.path, "wda_port": 8100, "in_process": true, "local_ddi": false]
        let began = Date()
        let outcome = await Launcher.run(config, timeout: 30)
        lines.append("launcher: \(outcome) after \(String(format: "%.1f", Date().timeIntervalSince(began))) s")
        let mounted = await shared.ensureMounted()
        lines.append("ensureMounted: \(mounted) · \(shared.mountNote)")
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("ddi-check.txt")
        try? lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
    }
    #endif

    /// One launcher run until it says running or failed: PokiLauncher's events (Poki's RunnerStatus JSON) on its threads.
    enum Launcher {
        enum Outcome: Equatable { case running, failed(String, code: String?), timedOut(String), unavailable }

        private final class Box: @unchecked Sendable {
            let lock = NSLock()
            var continuation: CheckedContinuation<Outcome, Never>?
            var last = "connecting"
            func finish(_ outcome: Outcome) {
                lock.withLock {
                    continuation?.resume(returning: outcome)
                    continuation = nil
                }
            }
        }

        static func run(_ config: [String: Any], timeout: Double) async -> Outcome {
            guard let data = try? JSONSerialization.data(withJSONObject: config) else { return .unavailable }
            let box = Box()
            let retained = Unmanaged.passRetained(box)
            var handle: OpaquePointer?
            let outcome: Outcome = await withCheckedContinuation { continuation in
                box.continuation = continuation
                handle = String(decoding: data, as: UTF8.self).withCString { json in
                    poki_launcher_new(json, { context, text in
                        guard let context, let text else { return }
                        let box = Unmanaged<Box>.fromOpaque(context).takeUnretainedValue()
                        guard let event = (try? JSONSerialization.jsonObject(with: Data(String(cString: text).utf8))) as? [String: Any],
                              let state = event["state"] as? String else { return }
                        box.lock.withLock { box.last = state }
                        switch state {
                        case "running": box.finish(.running)
                        case "failed": box.finish(.failed(event["detail"] as? String ?? "failed", code: event["code"] as? String))
                        default: break
                        }
                    }, retained.toOpaque())
                }
                guard let handle, poki_launcher_start(handle) == 0 else { box.finish(.unavailable); return }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { box.finish(.timedOut(box.lock.withLock { box.last })) }
            }
            if let handle { poki_launcher_free(handle) } // stops it, then frees it
            // An event may still be on its way from a launcher thread; the box outlives it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { retained.release() }
            return outcome
        }
    }
}
