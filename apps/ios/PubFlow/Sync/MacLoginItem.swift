#if targetEnvironment(macCatalyst)
import Foundation
import ServiceManagement

@MainActor
final class MacLoginItem: ObservableObject {
    static let shared = MacLoginItem()

    @Published private(set) var status: SMAppService.Status = .notRegistered
    @Published private(set) var lastError: String?

    /// Set once the one automatic registration has happened on this Mac.
    private static let autoKey = "oneflow.mac.loginItem.auto"

    var isOn: Bool { status == .enabled }
    /// Registered, but switched off in 系统设置 → 通用 → 登录项: only the person can turn it back on there.
    var needsApproval: Bool { status == .requiresApproval }

    private init() {}

    /// At every launch: read where it stands; register the one time it has never been.
    func onLaunch() {
        refresh()
        guard Bundle.main.bundleIdentifier == SpaceSync.ownBundleID else { return }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-pfScratchStore") || DemoSeed.enabled { return }
        #endif
        guard !UserDefaults.standard.bool(forKey: Self.autoKey) else { return }
        UserDefaults.standard.set(true, forKey: Self.autoKey)
        // Never registered reads `.notFound` on macOS 27, not `.notRegistered` (home Mini, 12/8).
        if status == .notRegistered || status == .notFound { set(true) }
    }

    func refresh() {
        status = SMAppService.mainApp.status
    }

    /// The switch in 设置.
    func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
        refresh()
        #if DEBUG
        fputs("[MacLoginItem] set(\(on)) status=\(status.rawValue) error=\(lastError ?? "-")\n", stderr)
        #endif
    }

    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}
#endif
