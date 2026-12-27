import Foundation
import UserNotifications
import BackgroundTasks
import UIKit

/// Totmannschalter: Solange aufgenommen wird, werden gestaffelte Benachrichtigungen („Aufnahme läuft nicht“)
/// laufend nach hinten geschoben. Stirbt die App (Absturz, Neustart, Akku leer), feuern sie von selbst.
final class WatchdogService {
    static let category = "RECORDING_DOWN"
    static let actionStart = "START_RECORDING"
    static let refreshTaskID = "dev.denonero.liverecorder.refresh"
    static let processingTaskID = "dev.denonero.liverecorder.processing"
    private static let ids = ["deadman-1", "deadman-2", "deadman-3", "deadman-4"]
    private static let offsets: [TimeInterval] = [180, 600, 1800, 3600]

    private let center = UNUserNotificationCenter.current()
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "dev.denonero.liverecorder.watchdog")
    private var lastBuffer: () -> Date = { .distantPast }
    private var lastLowBatteryWarn = Date.distantPast

    func registerCategories() {
        let action = UNNotificationAction(identifier: Self.actionStart, title: "Aufnahme starten", options: [.foreground])
        let cat = UNNotificationCategory(identifier: Self.category, actions: [action], intentIdentifiers: [], options: [])
        center.setNotificationCategories([cat])
    }

    func requestAuthorization() async -> Bool {
        (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    func authorizationStatus() async -> UNAuthorizationStatus { await center.notificationSettings().authorizationStatus }

    /// Beginnt zu überwachen. `lastBuffer` liefert den Zeitpunkt des letzten Audio-Puffers.
    func arm(lastBuffer: @escaping () -> Date) {
        self.lastBuffer = lastBuffer
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 30)
        var ticks = 0
        t.setEventHandler { [weak self] in
            guard let self else { return }
            ticks += 1
            let healthy = Date().timeIntervalSince(self.lastBuffer()) < 15
            if healthy {
                Pref.lastHeartbeat = Date()
                if ticks % 2 == 1 { self.scheduleDeadMan() }
            }
        }
        t.resume()
        timer = t
        scheduleDeadMan()
    }

    func disarm() {
        timer?.cancel()
        timer = nil
        clearDeadMan()
    }

    private func scheduleDeadMan() {
        center.removePendingNotificationRequests(withIdentifiers: Self.ids)
        for (id, offset) in zip(Self.ids, Self.offsets) {
            let c = UNMutableNotificationContent()
            c.title = "Aufnahme läuft NICHT"
            c.body = "LiveRecorder nimmt gerade nicht auf. Tippen, um sofort fortzusetzen."
            c.sound = .default
            c.interruptionLevel = .timeSensitive
            c.categoryIdentifier = Self.category
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: offset, repeats: false)
            center.add(UNNotificationRequest(identifier: id, content: c, trigger: trigger))
        }
    }

    func clearDeadMan() {
        center.removePendingNotificationRequests(withIdentifiers: Self.ids)
        center.removeDeliveredNotifications(withIdentifiers: Self.ids)
    }

    func notifyNow(title: String, body: String, id: String = UUID().uuidString) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = .default
        c.interruptionLevel = .timeSensitive
        c.categoryIdentifier = Self.category
        center.add(UNNotificationRequest(identifier: id, content: c, trigger: nil))
    }

    func batteryCheck() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let level = Int(UIDevice.current.batteryLevel * 100)
        let charging = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
        if level >= 0, level <= Pref.lowBattery, !charging, Date().timeIntervalSince(lastLowBatteryWarn) > 1800 {
            lastLowBatteryWarn = Date()
            notifyNow(title: "Akku niedrig (\(level) %)", body: "Bitte laden, sonst endet die Aufnahme.", id: "lowbattery")
        }
    }

    func storageCheck() {
        let free = Store.freeDiskBytes()
        if free > 0, free < 3_000_000_000 {
            notifyNow(title: "Speicher knapp", body: String(format: "Nur noch %.1f GB frei. Drive-Upload prüfen.", Double(free) / 1e9), id: "lowdisk")
        }
    }

    // MARK: Background Tasks

    func scheduleBackgroundTasks() {
        let refresh = BGAppRefreshTaskRequest(identifier: Self.refreshTaskID)
        refresh.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(refresh)
        let proc = BGProcessingTaskRequest(identifier: Self.processingTaskID)
        proc.requiresNetworkConnectivity = true
        proc.requiresExternalPower = false
        proc.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        try? BGTaskScheduler.shared.submit(proc)
    }
}
