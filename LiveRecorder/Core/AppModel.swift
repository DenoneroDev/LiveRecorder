import Foundation
import SwiftUI
import AVFoundation
import UIKit
import UserNotifications
import BackgroundTasks
import ActivityKit
import Observation

struct AppWarning: Identifiable, Equatable {
    enum Level { case info, warning, critical }
    var id: String
    var level: Level
    var text: String
}

@MainActor @Observable
final class AppModel {
    static let shared = AppModel()

    // Dienste
    let auth = DriveAuth()
    let recorder = RecorderService()
    let evidence: EvidenceService?
    let uploader: UploadService
    let retention: RetentionService
    let timestamps: TimestampService?
    let watchdog = WatchdogService()
    let library: LibraryStore
    let cache: PlaybackCache
    let exporter: ExportService
    let playback = PlaybackEngine()
    private let attest = AppAttestService()
    private let liveActivity = LiveActivityController()

    // Zustand für die Oberfläche
    var recState: RecorderService.State = .idle
    var recordingSince: Date?
    var segmentStart: Date?
    var level: Float = -90
    var startError: String?
    var transientWarnings: [AppWarning] = []
    var micStatus: AVAudioApplication.recordPermission = .undetermined
    var notificationStatus: UNAuthorizationStatus = .notDetermined
    var driveSignedIn = false
    var uploadPending = 0
    var lastUpload: Date?
    var batteryLevel: Int = -1
    var charging = false
    var lowPower = false
    var freeDiskGB: Double = 0
    var localAudioGB: Double = 0
    var chainSequence = -1
    var keyType = "–"
    var keyFingerprint = ""
    var attested = false
    var otsSummary = TimestampService.Summary()
    var libraryVersion = 0
    var uncleanNote: String?

    private var housekeeping: DispatchSourceTimer?
    private var bootstrapped = false

    var isRecording: Bool { recState == .recording }

    private init() {
        Pref.registerDefaults()
        Store.bootstrap()
        let keys = try? SigningKeyStore()
        evidence = keys.map { EvidenceService(keys: $0) }
        uploader = UploadService(auth: auth)
        retention = RetentionService(uploads: uploader)
        timestamps = evidence.map { TimestampService(evidence: $0) }
        library = LibraryStore(uploads: uploader.store)
        cache = PlaybackCache(api: uploader.api)
        exporter = ExportService(library: library, uploads: uploader, cache: cache)
        if let keys {
            keyType = keys.keyType.rawValue
            keyFingerprint = keys.fingerprint
        }
        wire()
    }

    private func wire() {
        recorder.onState = { [weak self] s in
            DispatchQueue.main.async { self?.recorderStateChanged(s) }
        }
        recorder.onLevel = { [weak self] db in
            DispatchQueue.main.async { self?.level = db }
        }
        recorder.onSegmentStarted = { [weak self] d in
            DispatchQueue.main.async { self?.segmentStart = d }
        }
        recorder.onSegment = { [weak self] seg in self?.evidence?.enqueue(segment: seg) }
        recorder.onEvent = { [weak self] name, detail, date in self?.evidence?.enqueue(event: name, detail: detail, at: date) }
        recorder.onNeedsAttention = { [weak self] text in
            DispatchQueue.main.async { self?.watchdog.notifyNow(title: "LiveRecorder", body: text, id: "attention") }
        }
        evidence?.onRecord = { [weak self] rec, files in
            guard let self else { return }
            self.chainSequence = rec.sequence
            self.uploader.enqueue(files)
            self.libraryVersion += 1
            self.timestamps?.tick()
            self.refreshStats()
        }
        evidence?.onError = { [weak self] msg in
            self?.addTransient(.init(id: "evidence", level: .critical, text: "Beweis-Kette: \(msg)"))
        }
        uploader.onChange = { [weak self] in self?.refreshStats(); self?.libraryVersion += 1 }
        uploader.onError = { [weak self] msg in self?.addTransient(.init(id: "upload", level: .warning, text: msg)) }
        retention.onChange = { [weak self] in self?.refreshStats(); self?.libraryVersion += 1 }
        timestamps?.onFilesChanged = { [weak self] files in self?.uploader.enqueue(files, mutable: true) }
        timestamps?.onChange = { [weak self] in self?.refreshStats() }
        auth.onSignedOutUnexpectedly = { [weak self] in
            self?.driveSignedIn = false
            self?.watchdog.notifyNow(title: "Google-Drive-Login abgelaufen", body: "Bitte in den Einstellungen neu anmelden, sonst wird nicht hochgeladen.", id: "drive-login")
        }
        exporter.stampHook = { [weak self] in await self?.timestamps?.stampNowAndWait() }
        playback.downloader = { [cache] seg in try await cache.fetch(seg) }
        playback.recorderActive = { [weak self] in self?.recorder.state == .recording }
    }

    // MARK: Start der App

    func bootstrap(launchedInBackground: Bool) {
        guard !bootstrapped else { return }
        bootstrapped = true
        watchdog.registerCategories()
        UIDevice.current.isBatteryMonitoringEnabled = true
        micStatus = AVAudioApplication.shared.recordPermission
        driveSignedIn = auth.isSignedIn
        detectUncleanTermination()
        recoverOrphans()
        uploader.enqueueExisting()
        startHousekeeping()
        Task {
            notificationStatus = await watchdog.authorizationStatus()
            await attestSoon()
        }
        refreshStats()
        if launchedInBackground, Pref.wantsRecording, !isRecording {
            watchdog.notifyNow(title: "Aufnahme läuft nicht", body: "Das Handy wurde neu gestartet oder die App beendet. Tippen, um fortzusetzen.", id: "relaunch")
        }
    }

    private func attestSoon() async {
        guard let e = evidence else { return }
        await attest.attestIfNeeded(fingerprint: e.keys.fingerprint)
        if FileManager.default.fileExists(atPath: Store.attestationFile.path) {
            attested = true
            uploader.enqueue([Store.attestationFile])
        }
    }

    private func detectUncleanTermination() {
        guard Pref.sessionActive, !isRecording else { return }
        let last = Pref.lastHeartbeat
        var bootNote = ""
        var tv = timeval(); var size = MemoryLayout<timeval>.stride; var mib = [CTL_KERN, KERN_BOOTTIME]
        if sysctl(&mib, 2, &tv, &size, nil, 0) == 0, let last, Date(timeIntervalSince1970: TimeInterval(tv.tv_sec)) > last {
            bootNote = "Gerät wurde neu gestartet (oder Akku war leer). "
        }
        let f = DateFormatter(); f.dateStyle = .short; f.timeStyle = .medium
        let detail = bootNote + "Aufnahme endete unplanmäßig; letzter Herzschlag: " + (last.map { f.string(from: $0) } ?? "unbekannt")
        evidence?.enqueue(event: "unclean_termination", detail: detail, at: last ?? Date())
        uncleanNote = detail
        Pref.sessionActive = false
    }

    /// Audiodateien ohne Manifest stammen von hart beendeten Aufnahmen: retten und in die Kette aufnehmen.
    private func recoverOrphans() {
        let fm = FileManager.default
        let days = ((try? fm.contentsOfDirectory(atPath: Store.recordings.path)) ?? []).sorted().suffix(3)
        for day in days {
            let dir = Store.recordings.appendingPathComponent(day)
            for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasSuffix(".caf") {
                let base = String(f.dropLast(4))
                guard !fm.fileExists(atPath: dir.appendingPathComponent(base + ".manifest.json").path) else { continue }
                let url = dir.appendingPathComponent(f)
                if let seg = RecorderService.recoverSegment(url: url) {
                    evidence?.enqueue(event: "segment_recovered", detail: "Segment \(base) nach hartem Beenden gerettet", at: seg.end)
                    evidence?.enqueue(segment: seg)
                } else {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    // MARK: Aufnahme

    func requestMicrophone() async -> Bool {
        let granted = await AVAudioApplication.requestRecordPermission()
        micStatus = AVAudioApplication.shared.recordPermission
        return granted
    }

    func startRecording(reason: String = "user") async {
        guard !isRecording else { return }
        startError = nil
        if micStatus != .granted {
            guard await requestMicrophone() else { startError = "Mikrofon-Zugriff fehlt. Bitte in den iOS-Einstellungen erlauben."; return }
        }
        if notificationStatus == .notDetermined {
            Task { [weak self] in
                guard let self else { return }
                _ = await self.watchdog.requestAuthorization()
                self.notificationStatus = await self.watchdog.authorizationStatus()
            }
        }
        do {
            try recorder.start(reason: reason)
            Pref.wantsRecording = true
            Pref.sessionActive = true
            uncleanNote = nil
            recordingSince = Date()
            watchdog.arm { [weak recorder] in recorder?.lastBufferDate ?? .distantPast }
            watchdog.scheduleBackgroundTasks()
            liveActivity.start(since: recordingSince ?? Date(), pending: uploader.store.pendingCount)
        } catch {
            startError = error.localizedDescription
            NSLog("LR start failed: %@", "\(error)")
        }
    }

    func stopRecording(reason: String = "user") {
        recorder.stop(reason: reason)
        Pref.wantsRecording = false
        Pref.sessionActive = false
        watchdog.disarm()
        liveActivity.end()
        recordingSince = nil
    }

    private func recorderStateChanged(_ s: RecorderService.State) {
        recState = s
        if s == .recording { Pref.sessionActive = true }
        liveActivity.update(isRecording: s == .recording, pending: uploader.store.pendingCount)
    }

    func addBookmark(note: String = "") {
        library.bookmarks.add(at: Date(), note: note)
        libraryVersion += 1
    }

    // MARK: Lebenszyklus

    func didBecomeActive() {
        refreshStats()
        micStatus = AVAudioApplication.shared.recordPermission
        driveSignedIn = auth.isSignedIn
        Task { notificationStatus = await watchdog.authorizationStatus() }
        if Pref.wantsRecording {
            if isRecording { recorder.ensureRunning() }
            else if Pref.autoStart { Task { await startRecording(reason: "auto_start_on_open") } }
        }
        uploader.pump()
        retention.run()
        timestamps?.tick()
    }

    func handleBackgroundRefresh(_ task: BGAppRefreshTask) {
        watchdog.scheduleBackgroundTasks()
        if Pref.wantsRecording, !recorder.isRunning {
            watchdog.notifyNow(title: "Aufnahme läuft NICHT", body: "Tippen, um sofort fortzusetzen.", id: "bg-check")
        }
        uploader.pump()
        timestamps?.tick()
        task.setTaskCompleted(success: true)
    }

    func handleBackgroundProcessing(_ task: BGProcessingTask) {
        watchdog.scheduleBackgroundTasks()
        uploader.pump()
        retention.run()
        timestamps?.tick(force: false)
        task.expirationHandler = { }
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { task.setTaskCompleted(success: true) }
    }

    private func startHousekeeping() {
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 60, repeating: 300)
        var n = 0
        t.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                n += 1
                self.refreshStats()
                self.watchdog.batteryCheck()
                self.recorder.ensureRunning()
                self.uploader.pump()
                if n % 3 == 0 { self.retention.run() }
                if n % 12 == 0 { self.watchdog.storageCheck() }
                self.timestamps?.tick()
                self.liveActivity.update(isRecording: self.isRecording, pending: self.uploader.store.pendingCount)
                if let last = self.uploader.store.lastUpload, self.uploader.store.pendingCount > 0,
                   Date().timeIntervalSince(last) > 6 * 3600, n % 12 == 0 {
                    self.watchdog.notifyNow(title: "Upload hängt", body: "Seit über 6 Stunden wurde nichts nach Google Drive hochgeladen.", id: "upload-stuck")
                }
            }
        }
        t.resume()
        housekeeping = t
    }

    // MARK: Statistiken / Warnungen

    func refreshStats() {
        batteryLevel = Int(UIDevice.current.batteryLevel * 100)
        charging = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
        lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        uploadPending = uploader.store.pendingCount
        lastUpload = uploader.store.lastUpload
        if let e = evidence { chainSequence = e.chainInfo.sequence }
        let summary = timestamps?.summary() ?? .init()
        otsSummary = summary
        attested = FileManager.default.fileExists(atPath: Store.attestationFile.path)
        Task.detached {
            let free = Double(Store.freeDiskBytes()) / 1e9
            let local = Double(Store.localAudioBytes()) / 1e9
            await MainActor.run { AppModel.shared.freeDiskGB = free; AppModel.shared.localAudioGB = local }
        }
    }

    func addTransient(_ w: AppWarning) {
        transientWarnings.removeAll { $0.id == w.id }
        transientWarnings.append(w)
    }

    var warnings: [AppWarning] {
        var w: [AppWarning] = []
        if micStatus == .denied { w.append(.init(id: "mic", level: .critical, text: "Mikrofon-Zugriff verweigert – ohne ihn keine Aufnahme.")) }
        if Pref.wantsRecording && !isRecording {
            w.append(.init(id: "notrec", level: .critical, text: recState == .interrupted ? "Aufnahme unterbrochen – versuche fortzusetzen …" : "Aufnahme läuft NICHT."))
        }
        if let n = uncleanNote { w.append(.init(id: "unclean", level: .warning, text: "Lücke: " + n)) }
        if notificationStatus == .denied { w.append(.init(id: "notif", level: .critical, text: "Benachrichtigungen aus – du würdest nicht gewarnt, wenn die Aufnahme stoppt.")) }
        if !driveSignedIn { w.append(.init(id: "drive", level: .warning, text: "Google Drive nicht verbunden – nichts wird gesichert (Einstellungen).")) }
        if batteryLevel >= 0, batteryLevel <= Pref.lowBattery, !charging { w.append(.init(id: "batt", level: .warning, text: "Akku bei \(batteryLevel) % – bitte laden.")) }
        if freeDiskGB > 0, freeDiskGB < 3 { w.append(.init(id: "disk", level: .warning, text: String(format: "Nur noch %.1f GB Speicher frei.", freeDiskGB))) }
        if keyType == "software" { w.append(.init(id: "swkey", level: .info, text: "Software-Schlüssel (kein Secure Enclave) – nur Simulator/Test.")) }
        return w + transientWarnings
    }
}

// MARK: Live Activity

@MainActor
final class LiveActivityController {
    private var activity: Activity<RecordingActivityAttributes>?

    func start(since: Date, pending: Int) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        for a in Activity<RecordingActivityAttributes>.activities where a.id != activity?.id { Task { await a.end(nil, dismissalPolicy: .immediate) } }
        let state = RecordingActivityAttributes.ContentState(isRecording: true, statusText: "Aufnahme läuft", pendingUploads: pending)
        activity = try? Activity.request(attributes: .init(startedAt: since), content: .init(state: state, staleDate: nil))
    }

    func update(isRecording: Bool, pending: Int) {
        guard let activity else { return }
        let state = RecordingActivityAttributes.ContentState(isRecording: isRecording, statusText: isRecording ? "Aufnahme läuft" : "Aufnahme unterbrochen", pendingUploads: pending)
        Task { await activity.update(.init(state: state, staleDate: Date().addingTimeInterval(600))) }
    }

    func end() {
        guard let activity else { return }
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
        self.activity = nil
    }
}
