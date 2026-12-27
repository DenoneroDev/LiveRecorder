import UIKit
import UserNotifications
import BackgroundTasks

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        BGTaskScheduler.shared.register(forTaskWithIdentifier: WatchdogService.refreshTaskID, using: nil) { task in
            guard let task = task as? BGAppRefreshTask else { return }
            Task { @MainActor in AppModel.shared.handleBackgroundRefresh(task) }
        }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: WatchdogService.processingTaskID, using: nil) { task in
            guard let task = task as? BGProcessingTask else { return }
            Task { @MainActor in AppModel.shared.handleBackgroundProcessing(task) }
        }
        let inBackground = application.applicationState == .background
        Task { @MainActor in AppModel.shared.bootstrap(launchedInBackground: inBackground) }
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String, completionHandler: @escaping () -> Void) {
        Task { @MainActor in AppModel.shared.uploader.backgroundCompletion = completionHandler }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let isRecording = await MainActor.run { AppModel.shared.isRecording }
        if notification.request.content.categoryIdentifier == WatchdogService.category, isRecording { return [] }
        return [.banner, .sound]
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        if response.notification.request.content.categoryIdentifier == WatchdogService.category {
            await AppModel.shared.startRecording(reason: "notification_tap")
        }
    }
}
