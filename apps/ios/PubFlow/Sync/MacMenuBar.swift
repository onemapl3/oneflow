#if targetEnvironment(macCatalyst)
import Foundation
import ObjectiveC
import UIKit

/// Mac menu bar keep-alive service for OneFlow (Step 3).
/// Uses the already-loaded AppKit runtime via typed IMP calls (no extra Xcode target or signing changes needed):
/// - Shows a subtle menu bar icon with live cross-device sharing status ("在线 · 已共享 N 个项目")
/// - Holds `.userInitiatedAllowingIdleSystemSleep` activity to prevent App Nap while still allowing normal Mac sleep
/// - When `keepInMenuBarOnClose` is ON, closing the main window keeps OneFlow running in the menu bar to serve remote requests
/// - Clicking "打开 OneFlow" re-opens/focuses the window; clicking "退出 OneFlow" notifies the server offline and quits cleanly
@MainActor
final class MacMenuBar: NSObject {
    static let shared = MacMenuBar()

    private var statusItem: NSObject?
    private var statusTitleItem: NSObject?
    private var activityToken: NSObjectProtocol?
    private var installed = false
    private var quitting = false
    #if DEBUG
    private var usr1Source: DispatchSourceSignal?
    #endif

    private override init() { super.init() }

    func installIfNeeded() {
        guard !installed else {
            updateStatus()
            return
        }
        installed = true
        setupStatusItem()
        observeLifecycle()
        updateStatus()
        #if DEBUG
        setupDebugHooks()
        #endif
    }

    func updateStatus() {
        let sharing = SpaceOriginService.shared.running
        let count = SpaceOriginService.shared.sharedProjectCount
        let keep = AppObjects.store?.settings.keepsInMenuBarOnClose ?? true

        // Prevent App Nap while actively sharing projects (allows normal Mac idle/lid sleep).
        if sharing {
            if activityToken == nil {
                activityToken = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiatedAllowingIdleSystemSleep],
                    reason: "OneFlow 跨设备项目共享服务"
                )
            }
        } else if let tok = activityToken {
            ProcessInfo.processInfo.endActivity(tok)
            activityToken = nil
        }

        if let item = statusTitleItem {
            let text: String
            if sharing {
                text = "跨设备在线 · 已共享 \(count) 个项目"
            } else if SpaceSync.shared.isEnrolled {
                text = "跨设备共享已关闭"
            } else {
                text = "跨设备未连接自建服务器"
            }
            Self.callVoid(item, "setTitle:", arg: text as NSString)
        }

        if let sItem = statusItem {
            Self.callVoidBool(sItem, "setVisible:", arg: keep || sharing)
        }
    }

    private func setupStatusItem() {
        guard let barClass = NSClassFromString("NSStatusBar") as? NSObject.Type,
              let bar = Self.callObj(barClass, "systemStatusBar") else { return }

        // NSVariableStatusItemLength = -1.0
        guard let item = Self.callObjCGFloat(bar, "statusItemWithLength:", arg: -1.0) else { return }
        statusItem = item

        if let button = Self.callObj(item, "button") {
            var setImg = false
            if let img = Self.menuBarLeafImage() {
                Self.callVoidBool(img, "setTemplate:", arg: true)
                Self.callVoid(button, "setImage:", arg: img)
                Self.callVoid(button, "setToolTip:", arg: "OneFlow 跨设备项目" as NSString)
                setImg = true
            }
            if !setImg {
                Self.callVoid(button, "setTitle:", arg: "OneFlow" as NSString)
            }
        }

        guard let menuClass = NSClassFromString("NSMenu") as? NSObject.Type,
              let itemClass = NSClassFromString("NSMenuItem") as? NSObject.Type else { return }
        let menu = menuClass.init()

        // Status info line (non-clickable)
        if let info = Self.makeMenuItem(itemClass, title: "OneFlow 跨设备项目", action: nil, key: "") {
            Self.callVoidBool(info, "setEnabled:", arg: false)
            Self.callVoid(menu, "addItem:", arg: info)
            statusTitleItem = info
        }

        if let sep = Self.callObj(itemClass, "separatorItem") {
            Self.callVoid(menu, "addItem:", arg: sep)
        }

        if let openItem = Self.makeMenuItem(itemClass, title: "打开 OneFlow", action: #selector(openMainWindow), key: "") {
            Self.callVoid(openItem, "setTarget:", arg: self)
            Self.callVoid(menu, "addItem:", arg: openItem)
        }

        if let quitItem = Self.makeMenuItem(itemClass, title: "退出 OneFlow", action: #selector(quitApp), key: "q") {
            Self.callVoid(quitItem, "setTarget:", arg: self)
            Self.callVoid(menu, "addItem:", arg: quitItem)
        }

        Self.callVoid(item, "setMenu:", arg: menu)
    }

    private func observeLifecycle() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIScene.didDisconnectNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleSceneClosed()
            }
        }
        nc.addObserver(forName: Notification.Name("NSApplicationWillTerminateNotification"), object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                // Synchronous bounded `/api/space/offline` on Cmd+Q so the request leaves before exit.
                SpaceOriginService.shared.stop(notifyOffline: true, synchronous: true)
            }
        }
        if let wsClass = NSClassFromString("NSWorkspace") as? NSObject.Type,
           let ws = Self.callObj(wsClass, "sharedWorkspace"),
           let wsNC = Self.callObj(ws, "notificationCenter") as? NotificationCenter {
            wsNC.addObserver(self, selector: #selector(handleWorkspaceWillSleep),
                             name: Notification.Name("NSWorkspaceWillSleepNotification"), object: nil)
            wsNC.addObserver(self, selector: #selector(handleWorkspaceDidWake),
                             name: Notification.Name("NSWorkspaceDidWakeNotification"), object: nil)
        }
    }

    @objc private func handleWorkspaceWillSleep() {
        SpaceOriginService.shared.handleSystemSleep()
    }

    @objc private func handleWorkspaceDidWake() {
        SpaceOriginService.shared.handleSystemWake()
    }

    private func handleSceneClosed() {
        guard !quitting else { return }
        let remaining = UIApplication.shared.connectedScenes.filter { $0 is UIWindowScene }
        guard remaining.isEmpty else { return }
        let keep = AppObjects.store?.settings.keepsInMenuBarOnClose ?? true
        #if DEBUG
        fputs("[MacMenuBar] all scenes closed; keepInMenuBar=\(keep)\n", stderr)
        fflush(stderr)
        #endif
        if keep {
            updateStatus()
        } else {
            quitApp()
        }
    }

    @objc func openMainWindow() {
        // Activate NSApplication first.
        if let appClass = NSClassFromString("NSApplication") as? NSObject.Type,
           let nsApp = Self.callObj(appClass, "sharedApplication") {
            Self.callVoidBool(nsApp, "activateIgnoringOtherApps:", arg: true)
            if let wins = Self.callObj(nsApp, "windows") as? [NSObject] {
                for w in wins {
                    if Self.callBool(w, "canBecomeMainWindow") {
                        Self.callVoid(w, "makeKeyAndOrderFront:", arg: nil)
                    }
                }
            }
        }
        // If all UIWindowScenes were closed, ask UIKit to create/activate one.
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if scenes.isEmpty {
            UIApplication.shared.requestSceneSessionActivation(nil, userActivity: nil, options: nil, errorHandler: nil)
        } else if let first = scenes.first {
            UIApplication.shared.requestSceneSessionActivation(first.session, userActivity: nil, options: nil, errorHandler: nil)
        }
    }

    @objc func quitApp() {
        guard !quitting else { return }
        quitting = true
        AppObjects.store?.flush()
        Task { @MainActor in
            await SpaceOriginService.shared.goOfflineNow()
            if let tok = self.activityToken {
                ProcessInfo.processInfo.endActivity(tok)
                self.activityToken = nil
            }
            if let appClass = NSClassFromString("NSApplication") as? NSObject.Type,
               let nsApp = Self.callObj(appClass, "sharedApplication") {
                Self.callVoid(nsApp, "terminate:", arg: nil)
            } else {
                exit(0)
            }
        }
    }

    // MARK: - Typed Objective-C Runtime Bridges

    #if DEBUG
    private func setupDebugHooks() {
        let hasItem = statusItem != nil
        let hasBtn = statusItem.flatMap { Self.callObj($0, "button") } != nil
        fputs("[MacMenuBar] installed statusItem=\(hasItem) button=\(hasBtn)\n", stderr)
        fflush(stderr)

        let args = ProcessInfo.processInfo.arguments
        if let idx = args.firstIndex(of: "-pfMacShot"), idx + 1 < args.count {
            let shotPath = args[idx + 1]
            Task { @MainActor in
                // Give remote projects + thumbnails a moment to paint in the Mac sidebar & grid
                try? await Task.sleep(for: .seconds(4.5))
                guard let win = UIApplication.shared.connectedScenes
                    .compactMap({ $0 as? UIWindowScene })
                    .flatMap(\.windows)
                    .first(where: { $0.bounds.width > 300 && $0.bounds.height > 200 }) else {
                    fputs("[MacMenuBar] shot=none\n", stderr); fflush(stderr); return
                }
                let renderer = UIGraphicsImageRenderer(bounds: win.bounds)
                let img = renderer.image { _ in
                    win.drawHierarchy(in: win.bounds, afterScreenUpdates: true)
                }
                if let png = img.pngData() {
                    try? png.write(to: URL(fileURLWithPath: shotPath))
                    fputs("[MacMenuBar] shot=\(shotPath) size=\(Int(win.bounds.width))x\(Int(win.bounds.height))\n", stderr)
                    fflush(stderr)
                }
            }
        }
        if args.contains("-pfMacCloseOnUSR1") {
            signal(SIGUSR1, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
            src.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    guard self != nil else { return }
                    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                    fputs("[MacMenuBar] closing \(scenes.count) scenes via requestSceneSessionDestruction\n", stderr)
                    fflush(stderr)
                    for sc in scenes {
                        UIApplication.shared.requestSceneSessionDestruction(sc.session, options: nil)
                    }
                }
            }
            src.resume()
            usr1Source = src
        }
    }
    #endif

    private static func menuBarLeafImage() -> NSObject? {
        guard let imgClass = NSClassFromString("NSImage") as? NSObject.Type else { return nil }
        var img = callObjArg(imgClass, "imageNamed:", arg: "MenuBarLeaf" as NSString)
        if img == nil, let ui = UIImage(named: "MenuBarLeaf"),
           let png = UIGraphicsImageRenderer(size: ui.size, format: {
               let f = UIGraphicsImageRendererFormat(); f.scale = 3; return f
           }()).image(actions: { _ in ui.draw(at: .zero) }).pngData(),
           let alloc = callObj(imgClass, "alloc") {
            img = callObjArg(alloc, "initWithData:", arg: png as NSData)
        }
        if let img {
            let h: CGFloat = 16
            let size = (img.value(forKey: "size") as? CGSize) ?? CGSize(width: 18, height: 16)
            let w = size.height > 0 ? (h * size.width / size.height).rounded() : 18
            callVoidSize(img, "setSize:", arg: CGSize(width: w, height: h))
            callVoid(img, "setAccessibilityDescription:", arg: "OneFlow" as NSString)
            return img
        }
        return callObj2(imgClass, "imageWithSystemSymbolName:accessibilityDescription:",
                        arg1: "photo.stack" as NSString, arg2: "OneFlow" as NSString)
    }

    private static func callObjArg(_ target: AnyObject, _ selName: String, arg: AnyObject?) -> NSObject? {
        let sel = NSSelectorFromString(selName)
        guard let cls: AnyClass = object_getClass(target),
              let imp = class_getMethodImplementation(cls, sel),
              target.responds(to: sel) else { return nil }
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?) -> AnyObject?
        return unsafeBitCast(imp, to: Fn.self)(target, sel, arg) as? NSObject
    }

    private static func callVoidSize(_ target: AnyObject, _ selName: String, arg: CGSize) {
        let sel = NSSelectorFromString(selName)
        guard let cls: AnyClass = object_getClass(target),
              let imp = class_getMethodImplementation(cls, sel),
              target.responds(to: sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, CGSize) -> Void
        unsafeBitCast(imp, to: Fn.self)(target, sel, arg)
    }

    private static func makeMenuItem(_ cls: NSObject.Type, title: String, action: Selector?, key: String) -> NSObject? {
        let allocSel = NSSelectorFromString("alloc")
        let initSel = NSSelectorFromString("initWithTitle:action:keyEquivalent:")
        guard let allocImp = class_getMethodImplementation(object_getClass(cls), allocSel) else { return nil }
        typealias AllocFn = @convention(c) (AnyObject, Selector) -> UnsafeMutableRawPointer?
        guard let rawPtr = unsafeBitCast(allocImp, to: AllocFn.self)(cls, allocSel) else { return nil }
        guard let initImp = class_getMethodImplementation(cls, initSel) else { return nil }
        typealias InitFn = @convention(c) (UnsafeMutableRawPointer, Selector, NSString, Selector?, NSString) -> UnsafeMutableRawPointer?
        guard let inited = unsafeBitCast(initImp, to: InitFn.self)(rawPtr, initSel, title as NSString, action, key as NSString) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(inited).takeRetainedValue() as? NSObject
    }

    private static func callObj(_ target: AnyObject, _ selName: String) -> NSObject? {
        let sel = NSSelectorFromString(selName)
        guard let cls: AnyClass = object_getClass(target),
              let imp = class_getMethodImplementation(cls, sel),
              target.responds(to: sel) else { return nil }
        typealias Fn = @convention(c) (AnyObject, Selector) -> AnyObject?
        return unsafeBitCast(imp, to: Fn.self)(target, sel) as? NSObject
    }

    private static func callObjCGFloat(_ target: AnyObject, _ selName: String, arg: CGFloat) -> NSObject? {
        let sel = NSSelectorFromString(selName)
        guard let cls: AnyClass = object_getClass(target),
              let imp = class_getMethodImplementation(cls, sel),
              target.responds(to: sel) else { return nil }
        typealias Fn = @convention(c) (AnyObject, Selector, CGFloat) -> AnyObject?
        return unsafeBitCast(imp, to: Fn.self)(target, sel, arg) as? NSObject
    }

    private static func callObj2(_ target: AnyObject, _ selName: String, arg1: AnyObject?, arg2: AnyObject?) -> NSObject? {
        let sel = NSSelectorFromString(selName)
        guard let cls: AnyClass = object_getClass(target),
              let imp = class_getMethodImplementation(cls, sel),
              target.responds(to: sel) else { return nil }
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?, AnyObject?) -> AnyObject?
        return unsafeBitCast(imp, to: Fn.self)(target, sel, arg1, arg2) as? NSObject
    }

    private static func callVoid(_ target: AnyObject, _ selName: String, arg: AnyObject?) {
        let sel = NSSelectorFromString(selName)
        guard let cls: AnyClass = object_getClass(target),
              let imp = class_getMethodImplementation(cls, sel),
              target.responds(to: sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
        unsafeBitCast(imp, to: Fn.self)(target, sel, arg)
    }

    private static func callVoidBool(_ target: AnyObject, _ selName: String, arg: Bool) {
        let sel = NSSelectorFromString(selName)
        guard let cls: AnyClass = object_getClass(target),
              let imp = class_getMethodImplementation(cls, sel),
              target.responds(to: sel) else { return }
        typealias Fn = @convention(c) (AnyObject, Selector, ObjCBool) -> Void
        unsafeBitCast(imp, to: Fn.self)(target, sel, ObjCBool(arg))
    }

    private static func callBool(_ target: AnyObject, _ selName: String) -> Bool {
        let sel = NSSelectorFromString(selName)
        guard let cls: AnyClass = object_getClass(target),
              let imp = class_getMethodImplementation(cls, sel),
              target.responds(to: sel) else { return false }
        typealias Fn = @convention(c) (AnyObject, Selector) -> ObjCBool
        return unsafeBitCast(imp, to: Fn.self)(target, sel).boolValue
    }
}
#endif
