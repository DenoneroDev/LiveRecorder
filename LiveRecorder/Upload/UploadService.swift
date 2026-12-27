import Foundation
import Network

struct UploadEntry: Codable {
    enum State: String, Codable { case pending, uploading, done }
    var state: State = .pending
    var driveId: String?
    var md5: String?
    var localMD5: String?
    var sessionURI: String?
    var attempts = 0
    var lastError: String?
    var uploadedAt: Date?
    var nextAttempt: Date?
}

/// Persistente Upload-Warteschlange.
final class UploadStore {
    private var entries: [String: UploadEntry] = [:]
    private let lock = NSLock()
    private let url = Store.support.appendingPathComponent("uploads.json")
    private var saveScheduled = false

    init() {
        if let e = Store.readJSON([String: UploadEntry].self, from: url) { entries = e }
    }

    func entry(_ rel: String) -> UploadEntry? { lock.lock(); defer { lock.unlock() }; return entries[rel] }
    func all() -> [String: UploadEntry] { lock.lock(); defer { lock.unlock() }; return entries }

    func update(_ rel: String, _ block: (inout UploadEntry) -> Void) {
        lock.lock()
        var e = entries[rel] ?? UploadEntry()
        block(&e)
        entries[rel] = e
        lock.unlock()
        scheduleSave()
    }

    func remove(_ rel: String) { lock.lock(); entries[rel] = nil; lock.unlock(); scheduleSave() }

    var pendingCount: Int { lock.lock(); defer { lock.unlock() }; return entries.values.filter { $0.state != .done }.count }
    var lastUpload: Date? { lock.lock(); defer { lock.unlock() }; return entries.values.compactMap(\.uploadedAt).max() }

    private func scheduleSave() {
        lock.lock()
        if saveScheduled { lock.unlock(); return }
        saveScheduled = true
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + 1) { [self] in
            lock.lock(); let snapshot = entries; saveScheduled = false; lock.unlock()
            Store.writeJSON(snapshot, to: url)
        }
    }
}

/// Lädt Dateien per Resumable Upload in Google Drive. Die Datenübertragung läuft in einer
/// Background-URLSession und übersteht damit auch ein Anhalten der App.
final class UploadService: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate {
    static let sessionID = "dev.denonero.liverecorder.upload"
    static let maxConcurrent = 2

    let store = UploadStore()
    let api: DriveAPI
    private let queue = DispatchQueue(label: "dev.denonero.liverecorder.upload.queue")
    private let monitor = NWPathMonitor()
    private var path: NWPath?
    private var starting = Set<String>()
    private var received: [Int: Data] = [:]
    private var pumpScheduled = false

    var backgroundCompletion: (() -> Void)?
    var onChange: (() -> Void)?
    var onError: ((String) -> Void)?

    private lazy var bgSession: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        c.sessionSendsLaunchEvents = true
        c.isDiscretionary = false
        c.allowsCellularAccess = true
        c.allowsExpensiveNetworkAccess = true
        c.allowsConstrainedNetworkAccess = true
        c.waitsForConnectivity = true
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    init(auth: DriveAuth) {
        api = DriveAPI(auth: auth)
        super.init()
        monitor.pathUpdateHandler = { [weak self] p in
            guard let self else { return }
            let wasUnsat = self.path?.status != .satisfied
            self.path = p
            if p.status == .satisfied && wasUnsat { self.pump() }
        }
        monitor.start(queue: queue)
        reconcileRunningTasks()
    }

    // MARK: Einreihen

    func enqueueExisting() {
        queue.async { [self] in
            let fm = FileManager.default
            var files: [URL] = [Store.publicKeyFile, Store.attestationFile]
            if let days = try? fm.contentsOfDirectory(atPath: Store.recordings.path) {
                for day in days.sorted() {
                    let dir = Store.recordings.appendingPathComponent(day)
                    for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasSuffix(".manifest.json") {
                        let base = String(f.dropLast(".manifest.json".count))
                        for ext in ["caf", "levels", "sig", "manifest.json"] {
                            let u = dir.appendingPathComponent(base + "." + ext)
                            if fm.fileExists(atPath: u.path) { files.append(u) }
                        }
                    }
                }
            }
            if let ts = try? fm.contentsOfDirectory(atPath: Store.timestamps.path) {
                files += ts.map { Store.timestamps.appendingPathComponent($0) }
            }
            enqueueLocked(files, mutable: true)
            pumpNow()
        }
    }

    func enqueue(_ urls: [URL], mutable: Bool = false) {
        queue.async { [self] in
            enqueueLocked(urls, mutable: mutable)
            pumpNow()
        }
    }

    private func enqueueLocked(_ urls: [URL], mutable: Bool) {
        for u in urls where FileManager.default.fileExists(atPath: u.path) {
            let rel = Store.relativePath(u)
            if let e = store.entry(rel) {
                let isMutableFile = rel.hasPrefix("Timestamps/") || !rel.contains("/")
                guard mutable, isMutableFile, e.state == .done, let old = e.localMD5, let now = try? fileMD5(u), now != old else { continue }
                store.update(rel) { $0.state = .pending; $0.attempts = 0; $0.nextAttempt = nil }
            } else {
                store.update(rel) { $0.state = .pending }
            }
        }
        DispatchQueue.main.async { [weak self] in self?.onChange?() }
    }

    // MARK: Pumpe

    func pump() {
        queue.async { [self] in
            if pumpScheduled { return }
            pumpScheduled = true
            queue.asyncAfter(deadline: .now() + 2) { [self] in pumpScheduled = false; pumpNow() }
        }
    }

    private var networkAllowed: Bool {
        guard let p = path, p.status == .satisfied else { return false }
        if Pref.wifiOnly && (p.isExpensive || p.usesInterfaceType(.cellular)) { return false }
        return true
    }

    private func pumpNow() {
        guard api.auth.isSignedIn, networkAllowed else { return }
        bgSession.getAllTasks { [weak self] tasks in
            guard let self else { return }
            self.queue.async {
                let active = Set(tasks.compactMap(\.taskDescription)).union(self.starting)
                var slots = Self.maxConcurrent - active.count
                guard slots > 0 else { return }
                let now = Date()
                let all = self.store.all()
                let candidates = all.filter { $0.value.state != .done && !active.contains($0.key) && ($0.value.nextAttempt ?? .distantPast) <= now }
                    .sorted { Self.priority($0.key) < Self.priority($1.key) }
                for (rel, _) in candidates where slots > 0 {
                    if rel.hasSuffix(".manifest.json"), !self.siblingsDone(rel, all: all) { continue }
                    guard FileManager.default.fileExists(atPath: Store.url(forRelative: rel).path) else { self.store.remove(rel); continue }
                    slots -= 1
                    self.starting.insert(rel)
                    Task { await self.start(rel) }
                }
            }
        }
    }

    /// Reihenfolge: Zeit, dann Audio vor Metadaten; das Manifest kommt zuletzt.
    private static func priority(_ rel: String) -> String {
        let name = (rel as NSString).lastPathComponent
        let order: String
        if rel.hasSuffix(".caf") { order = "0" } else if rel.hasSuffix(".levels") { order = "1" } else if rel.hasSuffix(".sig") { order = "2" }
        else if rel.hasSuffix(".manifest.json") { order = "3" } else { order = "4" }
        return name.prefix(20) + order + rel
    }

    private func siblingsDone(_ rel: String, all: [String: UploadEntry]) -> Bool {
        let base = String(rel.dropLast(".manifest.json".count))
        for ext in ["caf", "levels", "sig"] {
            if let e = all[base + "." + ext], e.state != .done { return false }
        }
        return true
    }

    private static func mime(_ rel: String) -> String {
        if rel.hasSuffix(".caf") { return "audio/x-caf" }
        if rel.hasSuffix(".json") { return "application/json" }
        if rel.hasSuffix(".sig") { return "text/plain" }
        return "application/octet-stream"
    }

    private func finishStarting(_ rel: String) { queue.async { self.starting.remove(rel) } }

    private func start(_ rel: String) async {
        defer { finishStarting(rel) }
        let local = Store.url(forRelative: rel)
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: local.path)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let md5 = try fileMD5(local)
            let comps = (rel as NSString).deletingLastPathComponent.split(separator: "/").map(String.init)
            let parent = try await api.folderID(for: ["LiveRecorder"] + comps)
            let existing = store.entry(rel)?.driveId
            let session = try await api.startUploadSession(name: (rel as NSString).lastPathComponent, parent: parent, existingID: existing,
                                                           mime: Self.mime(rel), size: size)
            store.update(rel) { $0.state = .uploading; $0.sessionURI = session; $0.localMD5 = md5; $0.lastError = nil }
            var req = URLRequest(url: URL(string: session)!)
            req.httpMethod = "PUT"
            req.allowsCellularAccess = !Pref.wifiOnly
            req.setValue(Self.mime(rel), forHTTPHeaderField: "Content-Type")
            let task = bgSession.uploadTask(with: req, fromFile: local)
            task.taskDescription = rel
            task.resume()
            DispatchQueue.main.async { [weak self] in self?.onChange?() }
        } catch {
            fail(rel, error)
        }
    }

    private func fail(_ rel: String, _ error: Error) {
        var attempts = 0
        store.update(rel) {
            $0.state = .pending
            $0.attempts += 1
            attempts = $0.attempts
            $0.lastError = error.localizedDescription
            $0.nextAttempt = Date().addingTimeInterval(min(1800, 30 * pow(2, Double(min($0.attempts, 6)))))
        }
        if case DriveError.http(let code, _) = error, code == 404 { Task { await api.resetFolderCache() } }
        if attempts == 5 { onError?("Upload wiederholt fehlgeschlagen: \(error.localizedDescription)") }
        queue.asyncAfter(deadline: .now() + 60) { [weak self] in self?.pumpNow() }
        DispatchQueue.main.async { [weak self] in self?.onChange?() }
    }

    private func reconcileRunningTasks() {
        bgSession.getAllTasks { [weak self] tasks in
            guard let self else { return }
            let running = Set(tasks.compactMap(\.taskDescription))
            for (rel, e) in self.store.all() where e.state == .uploading && !running.contains(rel) {
                self.store.update(rel) { $0.state = .pending }
            }
        }
    }

    // MARK: URLSession-Delegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        queue.async { self.received[dataTask.taskIdentifier, default: Data()].append(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        queue.async { [self] in
            let body = received.removeValue(forKey: task.taskIdentifier) ?? Data()
            guard let rel = task.taskDescription else { return }
            let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
            if let error {
                if (error as NSError).code == NSURLErrorCancelled { store.update(rel) { $0.state = .pending }; return }
                fail(rel, error); return
            }
            guard (200...201).contains(status),
                  let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any], let id = json["id"] as? String else {
                fail(rel, DriveError.http(status, String(data: body, encoding: .utf8)?.prefix(200).description ?? "")); return
            }
            let remoteMD5 = json["md5Checksum"] as? String
            let local = store.entry(rel)?.localMD5
            guard let remoteMD5, let local, remoteMD5.lowercased() == local.lowercased() else {
                fail(rel, DriveError.invalid("Prüfsumme nach Upload stimmt nicht (\(remoteMD5 ?? "–") ≠ \(local ?? "–"))")); return
            }
            store.update(rel) {
                $0.state = .done; $0.driveId = id; $0.md5 = remoteMD5; $0.sessionURI = nil
                $0.attempts = 0; $0.lastError = nil; $0.uploadedAt = Date(); $0.nextAttempt = nil
            }
            DispatchQueue.main.async { [weak self] in self?.onChange?() }
            pumpNow()
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async { [weak self] in
            self?.backgroundCompletion?()
            self?.backgroundCompletion = nil
        }
    }
}
