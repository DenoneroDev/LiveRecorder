import Foundation

enum Store {
    private static let fm = FileManager.default

    static var root: URL {
        fm.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("LiveRecorder", isDirectory: true)
    }
    static var recordings: URL { root.appendingPathComponent("Recordings", isDirectory: true) }
    static var timestamps: URL { root.appendingPathComponent("Timestamps", isDirectory: true) }
    static var support: URL {
        let u = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("LiveRecorder", isDirectory: true)
        try? fm.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    static var caches: URL { fm.urls(for: .cachesDirectory, in: .userDomainMask)[0] }

    static var publicKeyFile: URL { root.appendingPathComponent("publickey.json") }
    static var attestationFile: URL { root.appendingPathComponent("attestation.json") }
    static var bookmarksFile: URL { root.appendingPathComponent("bookmarks.json") }

    static func bootstrap() {
        for dir in [root, recordings, timestamps] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        var rec = recordings
        try? rec.setResourceValues(rv)
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    private static let dayLock = NSLock()

    static func dayString(_ d: Date) -> String { dayLock.lock(); defer { dayLock.unlock() }; return dayFormatter.string(from: d) }
    static func dayDate(_ s: String) -> Date? { dayLock.lock(); defer { dayLock.unlock() }; return dayFormatter.date(from: s) }

    static func dayFolder(for date: Date) -> URL {
        let u = recordings.appendingPathComponent(dayString(date), isDirectory: true)
        try? fm.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    static func relativePath(_ url: URL) -> String {
        let base = root.resolvingSymlinksInPath().path
        let p = url.resolvingSymlinksInPath().path
        return p.hasPrefix(base + "/") ? String(p.dropFirst(base.count + 1)) : url.lastPathComponent
    }

    static func url(forRelative rel: String) -> URL { root.appendingPathComponent(rel) }

    static func writeJSON<T: Encodable>(_ value: T, to url: URL) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let d = try? enc.encode(value) { try? d.write(to: url, options: .atomic) }
    }

    static func readJSON<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(type, from: d)
    }

    static func localAudioBytes() -> Int64 {
        var total: Int64 = 0
        guard let en = fm.enumerator(at: recordings, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        for case let u as URL in en where u.pathExtension == "caf" {
            total += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    static func freeDiskBytes() -> Int64 {
        let v = try? root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return v?.volumeAvailableCapacityForImportantUsage ?? 0
    }
}

enum Pref {
    static let d = UserDefaults.standard
    static func registerDefaults() {
        d.register(defaults: [
            "wifiOnly": false,
            "retentionHours": 24,
            "autoStart": true,
            "lowBattery": 15,
        ])
    }
    static var wifiOnly: Bool { d.bool(forKey: "wifiOnly") }
    static var retentionHours: Int { max(1, d.integer(forKey: "retentionHours")) }
    static var autoStart: Bool { d.bool(forKey: "autoStart") }
    static var lowBattery: Int { d.integer(forKey: "lowBattery") }
    static var driveClientID: String {
        get { d.string(forKey: "driveClientID") ?? "" }
        set { d.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "driveClientID") }
    }
    /// Der Nutzer will, dass aufgenommen wird (nur durch explizites Stoppen false).
    static var wantsRecording: Bool {
        get { d.bool(forKey: "wantsRecording") }
        set { d.set(newValue, forKey: "wantsRecording") }
    }
    /// true, solange eine Aufnahme-Sitzung läuft; bleibt bei hartem Beenden stehen.
    static var sessionActive: Bool {
        get { d.bool(forKey: "sessionActive") }
        set { d.set(newValue, forKey: "sessionActive") }
    }
    static var lastHeartbeat: Date? {
        get { d.object(forKey: "lastHeartbeat") as? Date }
        set { d.set(newValue, forKey: "lastHeartbeat") }
    }
    static var lastOTSStamp: Date? {
        get { d.object(forKey: "lastOTSStamp") as? Date }
        set { d.set(newValue, forKey: "lastOTSStamp") }
    }
    static var lastStampedSequence: Int {
        get { d.object(forKey: "lastStampedSeq") as? Int ?? -1 }
        set { d.set(newValue, forKey: "lastStampedSeq") }
    }
}
