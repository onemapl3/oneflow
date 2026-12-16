import Combine
import UIKit

/// Who keeps the screen from locking, by reason: the 发布机 while it waits or works, a video being made (VideoMaker). The
/// system's 自动锁定 applies again once none is left. One switch shared by several owners: each turning it off when done
/// turned it off under the others.
@MainActor
enum ScreenAwake {
    private static var reasons = Set<String>()

    static func hold(_ reason: String, _ on: Bool) {
        if on { reasons.insert(reason) } else { reasons.remove(reason) }
        UIApplication.shared.isIdleTimerDisabled = !reasons.isEmpty
    }

    static func holds(_ reason: String) -> Bool { reasons.contains(reason) }
}

@MainActor
final class StandbyScreen: ObservableObject {
    static let shared = StandbyScreen()

    enum Look: Equatable {
        /// Not the standby page, or OneFlow not in front: the person's brightness, nothing changed.
        case normal
        /// Waiting: black, the lowest brightness.
        case dark
        /// Working, or just tapped or done: the person's brightness.
        case lit
    }

    @Published private(set) var look: Look = .normal
    /// The screen is kept from locking (UIApplication.isIdleTimerDisabled, through ScreenAwake).
    @Published private(set) var holdsAwake = false
    /// Off the charger at `lowLevel` or less: the standby page lets iOS lock.
    @Published private(set) var lowBattery = false
    /// 待命时自动锁定: the standby page lets iOS lock as set (the screen goes off; jobs wait for an unlock).
    @Published var locksOnStandby = UserDefaults.standard.bool(forKey: StandbyScreen.locksKey) {
        didSet {
            UserDefaults.standard.set(locksOnStandby, forKey: Self.locksKey)
            apply()
        }
    }
    nonisolated static let locksKey = "publisherMode.standbyLocks"

    /// How long it stays lit after a job, or after a tap on the black page.
    static let litAfterWork: TimeInterval = 10
    static let litAfterTap: TimeInterval = 15
    static let lowLevel: Float = 0.2
    /// The lowest brightness iOS takes.
    static let darkBrightness: CGFloat = 0
    static let litFallback: CGFloat = 0.5
    nonisolated static let savedKey = "publisherMode.standbyBrightness"

    private var standby = false
    private var working = false
    private var active = UIApplication.shared.applicationState == .active
    private var litUntil: Date?
    /// The person's brightness, from before the page went dark; put back whenever it is lit or left. Kept on disk too, so
    /// it is put back after OneFlow was ended while dark (an install, a crash).
    private var saved: CGFloat? = (UserDefaults.standard.object(forKey: StandbyScreen.savedKey) as? Double).map { CGFloat($0) } {
        didSet {
            if let saved { UserDefaults.standard.set(Double(saved), forKey: Self.savedKey) }
            else { UserDefaults.standard.removeObject(forKey: Self.savedKey) }
        }
    }
    private var timer: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        // Before OneFlow leaves the front (a job opening 小红书, the person going home): the person's brightness first, as
        // iOS keeps an app's brightness until the screen locks, also in the next app.
        observers.append(center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { StandbyScreen.shared.setActive(false) }
        })
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { StandbyScreen.shared.setActive(true) }
        })
        for name in [UIDevice.batteryLevelDidChangeNotification, UIDevice.batteryStateDidChangeNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { StandbyScreen.shared.apply() }
            })
        }
    }

    /// The standby page is up or not.
    func setStandby(_ on: Bool) {
        guard on != standby else { return }
        standby = on
        if on {
            UIDevice.current.isBatteryMonitoringEnabled = true
            // Just opened: lit long enough to read how it stands, then dark (as a tap does).
            litUntil = Date().addingTimeInterval(Self.litAfterTap)
        } else {
            litUntil = nil
        }
        apply()
    }

    /// The 发布机 is doing something on the screen (PublisherRunner.State.working) or not.
    func setWorking(_ on: Bool) {
        guard on != working else { return }
        working = on
        // Done: lit a little longer, so the result can be read, and so the next platform of the same job, a moment
        // later, does not flash dark in between.
        if !on { litUntil = Date().addingTimeInterval(Self.litAfterWork) }
        apply()
    }

    /// A tap on the black page: lit, and the words shown, for `litAfterTap`.
    func wake() {
        litUntil = Date().addingTimeInterval(Self.litAfterTap)
        apply()
    }

    /// When the page goes dark next (nil: it is dark, or does not go dark).
    var darkAt: Date? { look == .lit ? litUntil : nil }

    private func setActive(_ on: Bool) {
        active = on
        apply()
    }

    private func apply() {
        let device = UIDevice.current
        let charging = device.batteryState == .charging || device.batteryState == .full
        let level = device.batteryLevel
        lowBattery = !charging && level >= 0 && level <= Self.lowLevel
        let hold = working || (standby && !lowBattery && !locksOnStandby)
        if hold != ScreenAwake.holds("publisher") { ScreenAwake.hold("publisher", hold) }
        if holdsAwake != hold { holdsAwake = hold }

        let lit = working || (litUntil.map { $0 > Date() } ?? false)
        let next: Look = !(standby && active) ? .normal : lit ? .lit : .dark
        if next != look { look = next }
        setBrightness(dark: next == .dark)

        timer?.cancel()
        timer = nil
        if next == .lit, !working, let until = litUntil {
            timer = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(0.1, until.timeIntervalSinceNow)))
                guard !Task.isCancelled else { return }
                self?.apply()
            }
        }
    }

    private func setBrightness(dark: Bool) {
        // Not while OneFlow is behind another app: iOS does not take it then (and the person's would be lost).
        guard active else {
            if let saved { restore(saved) }
            return
        }
        let screen = Self.screen
        if dark {
            if saved == nil { saved = screen.brightness }
            if screen.brightness != Self.darkBrightness { screen.brightness = Self.darkBrightness }
        } else if let saved {
            restore(saved)
        } else if look == .lit, screen.brightness <= Self.darkBrightness + 0.01 {
            screen.brightness = Self.litFallback
        }
    }

    private func restore(_ value: CGFloat) {
        Self.screen.brightness = value
        saved = nil
    }

    private static var screen: UIScreen {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.screen ?? UIScreen.main
    }

    /// One line for the standby page and the test console: how the screen stands.
    var line: String {
        switch look {
        case .normal: return holdsAwake ? "屏幕不自动锁定" : "屏幕照常自动锁定"
        case .dark: return holdsAwake ? "屏幕已调暗，不自动锁定" : "屏幕已调暗，照常自动锁定"
        case .lit: return working ? "屏幕亮着：正在处理" : "屏幕亮着，稍后调暗"
        }
    }

    #if DEBUG || PUBFLOW_TESTING
    /// For the test console: what was asked and what iOS reads back.
    var probe: String {
        "look=\(look) hold=\(holdsAwake) idleTimerDisabled=\(UIApplication.shared.isIdleTimerDisabled) "
            + "brightness=\(String(format: "%.3f", Double(Self.screen.brightness))) saved=\(saved.map { String(format: "%.3f", Double($0)) } ?? "-") "
            + "battery=\(UIDevice.current.batteryLevel) state=\(UIDevice.current.batteryState.rawValue) low=\(lowBattery) active=\(active) "
            + "standby=\(standby) working=\(working) locksOnStandby=\(locksOnStandby)"
    }
    #endif
}
