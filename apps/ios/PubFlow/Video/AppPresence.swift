import UIKit

final class AppPresence: @unchecked Sendable {
    static let shared = AppPresence()
    private let lock = NSLock()
    private var isAway = false
    private var left = 0

    private init() {
        let nc = NotificationCenter.default
        nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.set(away: true)
        }
        nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil) { [weak self] _ in
            self?.set(away: false)
        }
    }

    /// Starts watching (at launch, while the app is in front).
    @MainActor static func start() {
        shared.set(away: UIApplication.shared.applicationState == .background)
    }

    private func set(away: Bool) {
        lock.withLock {
            if away && !isAway { left += 1 }
            isAway = away
        }
    }

    /// In the background (locked, or another app in front).
    var away: Bool { lock.withLock { isAway } }

    /// How many times the app has gone to the background: a cut that saw this change was not wholly made in front.
    var leaves: Int { lock.withLock { left } }

    /// Returns once the app is in front again.
    func back() async {
        while away {
            if Task.isCancelled { return }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }
}
