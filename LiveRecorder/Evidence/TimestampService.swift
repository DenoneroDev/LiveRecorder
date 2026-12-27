import Foundation

/// OpenTimestamps: stempelt den Kettenkopf regelmäßig und aktualisiert ausstehende Zeitstempel,
/// sobald die Bitcoin-Bestätigung vorliegt.
final class TimestampService {
    private let evidence: EvidenceService
    private let queue = DispatchQueue(label: "dev.denonero.liverecorder.ots")
    private var running = false
    static let interval: TimeInterval = 6 * 3600

    var onFilesChanged: (([URL]) -> Void)?
    var onChange: (() -> Void)?

    init(evidence: EvidenceService) { self.evidence = evidence }

    struct Summary { var total = 0; var pending = 0; var confirmed = 0; var last: Date? }

    func summary() -> Summary {
        var s = Summary()
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: Store.timestamps.path)) ?? []).filter { $0.hasSuffix(".ots") }
        for f in files {
            guard let d = try? Data(contentsOf: Store.timestamps.appendingPathComponent(f)), let p = try? OTSProof.parse(d) else { continue }
            s.total += 1
            if p.bitcoinHeights.isEmpty { s.pending += 1 } else { s.confirmed += 1 }
        }
        s.last = Pref.lastOTSStamp
        return s
    }

    /// Stempelt sofort den aktuellen Kettenkopf und wartet auf das Ergebnis (für Exporte).
    func stampNowAndWait() async {
        await stampIfNeeded(force: true)
        DispatchQueue.main.async { self.onChange?() }
    }

    /// Stempelt den aktuellen Kettenkopf (`force` ignoriert das Intervall).
    func tick(force: Bool = false) {
        queue.async { [self] in
            guard !running else { return }
            running = true
            Task {
                await stampIfNeeded(force: force)
                await upgradePending()
                queue.async { self.running = false }
                DispatchQueue.main.async { self.onChange?() }
            }
        }
    }

    private func stampIfNeeded(force: Bool) async {
        let head = evidence.chainInfo
        guard head.sequence >= 0, head.sequence > Pref.lastStampedSequence else { return }
        if !force, let last = Pref.lastOTSStamp, Date().timeIntervalSince(last) < Self.interval { return }
        guard let digest = Hex.decode(head.head) else { return }
        do {
            let (proof, calendars) = try await OTSCalendar.stamp(digest: Array(digest))
            let name = Self.fileName(seq: head.sequence)
            let otsURL = Store.timestamps.appendingPathComponent(name + ".ots")
            let infoURL = Store.timestamps.appendingPathComponent(name + ".json")
            try proof.serialized().write(to: otsURL, options: .atomic)
            Store.writeJSON(TimestampInfo(headSequence: head.sequence, headHash: head.head, createdUTC: ISO.string(Date()), calendars: calendars), to: infoURL)
            Pref.lastOTSStamp = Date()
            Pref.lastStampedSequence = head.sequence
            let cb = onFilesChanged
            DispatchQueue.main.async { cb?([otsURL, infoURL]) }
        } catch {
            // Offline o. Ä.: nächster Versuch beim nächsten Tick.
        }
    }

    private func upgradePending() async {
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: Store.timestamps.path)) ?? []).filter { $0.hasSuffix(".ots") }
        for f in files.sorted() {
            let url = Store.timestamps.appendingPathComponent(f)
            guard let data = try? Data(contentsOf: url), let proof = try? OTSProof.parse(data), !proof.pendingURIs.isEmpty else { continue }
            if let up = await OTSCalendar.upgrade(proof) {
                try? up.serialized().write(to: url, options: .atomic)
                let infoURL = url.deletingPathExtension().appendingPathExtension("json")
                if var info = Store.readJSON(TimestampInfo.self, from: infoURL) {
                    info.upgradedUTC = ISO.string(Date())
                    Store.writeJSON(info, to: infoURL)
                }
                let cb = onFilesChanged
                DispatchQueue.main.async { cb?([url, infoURL]) }
            }
        }
    }

    private static func fileName(seq: Int) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return f.string(from: Date()) + "_head\(seq)"
    }
}
