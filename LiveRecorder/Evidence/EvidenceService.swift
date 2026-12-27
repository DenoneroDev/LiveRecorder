import Foundation
import UIKit

/// Erzeugt die signierte Hash-Kette. Alle Operationen laufen FIFO auf einer seriellen Queue,
/// damit die Reihenfolge der Sequenznummern der Ereignisreihenfolge entspricht.
final class EvidenceService {
    let keys: SigningKeyStore
    private let queue = DispatchQueue(label: "dev.denonero.liverecorder.evidence")
    private var sequence = -1
    private var headHash = genesisHash

    var onRecord: ((ChainRecord, [URL]) -> Void)?
    var onError: ((String) -> Void)?

    private struct ChainState: Codable { var sequence: Int; var headHash: String }
    private var stateURL: URL { Store.support.appendingPathComponent("chain.json") }

    private static let device: String = {
        var u = utsname(); uname(&u)
        return withUnsafePointer(to: &u.machine) { $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) } }
    }()
    private static let bootTime: String? = {
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        var mib = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &tv, &size, nil, 0) == 0 else { return nil }
        return ISO.string(Date(timeIntervalSince1970: TimeInterval(tv.tv_sec)))
    }()

    init(keys: SigningKeyStore) {
        self.keys = keys
        queue.sync {
            loadChain()
            writePublicKeyFile()
        }
    }

    var chainInfo: (sequence: Int, head: String) { queue.sync { (sequence, headHash) } }

    // MARK: Öffentliche API

    func enqueue(segment: FinishedSegment) {
        queue.async { [self] in
            do { try writeSegment(segment) } catch { report("Segment \(segment.recordId): \(error.localizedDescription)") }
        }
    }

    func enqueue(event: String, detail: String?, at date: Date) {
        queue.async { [self] in
            do { try writeEvent(event, detail: detail, at: date) } catch { report("Ereignis \(event): \(error.localizedDescription)") }
        }
    }

    // MARK: Intern

    private func report(_ message: String) {
        let cb = onError
        DispatchQueue.main.async { cb?(message) }
    }

    private func loadChain() {
        if let s = Store.readJSON(ChainState.self, from: stateURL) {
            sequence = s.sequence
            headHash = s.headHash
        }
        // Nachziehen, falls chain.json hinter den Manifesten auf der Platte zurückliegt (Absturz).
        let fm = FileManager.default
        let days = ((try? fm.contentsOfDirectory(atPath: Store.recordings.path)) ?? []).sorted().suffix(3)
        var pending: [(Int, Data)] = []
        for day in days {
            let dir = Store.recordings.appendingPathComponent(day)
            for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasSuffix(".manifest.json") {
                guard let data = try? Data(contentsOf: dir.appendingPathComponent(f)),
                      let rec = try? JSONDecoder().decode(ChainRecord.self, from: data), rec.sequence > sequence else { continue }
                pending.append((rec.sequence, data))
            }
        }
        for (seq, data) in pending.sorted(by: { $0.0 < $1.0 }) {
            sequence = seq
            headHash = sha256Hex(data)
        }
        if !pending.isEmpty { persistChain() }
    }

    private func persistChain() {
        Store.writeJSON(ChainState(sequence: sequence, headHash: headHash), to: stateURL)
    }

    private func writePublicKeyFile() {
        if let existing = Store.readJSON(PublicKeyFile.self, from: Store.publicKeyFile), existing.fingerprintSHA256 == keys.fingerprint { return }
        Store.writeJSON(keys.publicKeyFile(), to: Store.publicKeyFile)
    }

    private func base(type: ChainRecordType, id: String, start: Date, end: Date) -> ChainRecord {
        ChainRecord(type: type, recordId: id, sequence: sequence + 1, prevHash: headHash,
                    startUTC: ISO.string(start), endUTC: ISO.string(end),
                    keyFingerprint: keys.fingerprint, keyType: keys.keyType.rawValue,
                    device: Self.device, os: "iOS " + UIDevice.current.systemVersion,
                    appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?",
                    bootTimeUTC: Self.bootTime)
    }

    private func commit(_ rec: ChainRecord, dir: URL, extra: [URL]) throws {
        let data = try ChainRecord.makeEncoder().encode(rec)
        let sig = try keys.sign(data)
        let sigURL = dir.appendingPathComponent(rec.recordId + ".sig")
        let manURL = dir.appendingPathComponent(rec.recordId + ".manifest.json")
        try sig.base64EncodedString().write(to: sigURL, atomically: true, encoding: .utf8)
        try data.write(to: manURL, options: .atomic)
        sequence = rec.sequence
        headHash = sha256Hex(data)
        persistChain()
        let files = extra + [sigURL, manURL]
        let cb = onRecord
        DispatchQueue.main.async { cb?(rec, files) }
    }

    private func writeSegment(_ seg: FinishedSegment) throws {
        let fm = FileManager.default
        guard seg.frames > 0, fm.fileExists(atPath: seg.audioURL.path) else {
            try? fm.removeItem(at: seg.audioURL)
            return
        }
        let dir = seg.audioURL.deletingLastPathComponent()
        var rec = base(type: .segment, id: seg.recordId, start: seg.start, end: seg.end)
        rec.audioFile = seg.audioURL.lastPathComponent
        rec.audioSHA256 = try fileSHA256(seg.audioURL)
        rec.audioBytes = Int((try? seg.audioURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        rec.durationSeconds = Double(seg.frames) / Double(seg.sampleRate)
        rec.sampleRate = seg.sampleRate
        rec.channels = 1
        rec.bitDepth = RecorderService.bitDepth
        rec.codec = "ALAC"
        let levelsURL = dir.appendingPathComponent(seg.recordId + ".levels")
        try Data(seg.levels).write(to: levelsURL, options: .atomic)
        try commit(rec, dir: dir, extra: [seg.audioURL, levelsURL])
    }

    private func writeEvent(_ name: String, detail: String?, at date: Date) throws {
        let id = Self.recordId(date: date, suffix: "event")
        var rec = base(type: .event, id: id, start: date, end: date)
        rec.event = name
        rec.detail = detail
        try commit(rec, dir: Store.dayFolder(for: date), extra: [])
    }

    private static let idFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return f
    }()
    private static let idLock = NSLock()

    static func recordId(date: Date, suffix: String? = nil) -> String {
        idLock.lock(); defer { idLock.unlock() }
        let short = UUID().uuidString.prefix(6).lowercased()
        return idFormatter.string(from: date) + "_" + (suffix.map { $0 + "_" } ?? "") + short
    }
}
