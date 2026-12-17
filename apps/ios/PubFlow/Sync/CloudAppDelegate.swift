import CloudKit
import UIKit

final class CloudAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didReceiveRemoteNotification userInfo: [AnyHashable: Any]) async -> UIBackgroundFetchResult {
        // A change in the user's iCloud (a job for this 发布机, progress for this phone): look at once.
        if CKNotification(fromRemoteNotificationDictionary: userInfo)?.notificationType == .recordZone {
            await MainActor.run { CloudSync.shared.wake() }
        }
        return .newData
    }

    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        BackgroundUploader.shared.handleBackgroundEvents(identifier: identifier, completionHandler: completionHandler)
    }

    func applicationWillTerminate(_ application: UIApplication) {
        SpaceOriginService.shared.stop(notifyOffline: true, synchronous: true)
    }
}
