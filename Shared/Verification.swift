import Foundation
import CryptoKit

struct VerificationIssue: Codable {
    enum Severity: String, Codable { case error, warning, info }
    var severity: Severity
    var message: String
}

struct GapInfo: Codable {
    var fromUTC: String
    var toUTC: String
    var seconds: Double
    var explanation: String?
}

struct TimestampStatus: Codable {
    var file: String
    var headSequence: Int?
    var digestMatches: Bool
    var pendingCalendars: [String]
    var bitcoinHeights: [Int]
    var bitcoinVerified: Bool?
}

struct VerificationReport: Codable {
    var generatedUTC = ISO.string(Date())
    var root = ""
    var publicKeyFingerprint: String?
    var recordCount = 0
    var segmentCount = 0
    var eventCount = 0
    var signaturesValid = 0
    var signaturesInvalid = 0
    var chainBreaks = 0
    var audioVerified = 0
    var audioMismatch = 0
    var audioMissing = 0
    var totalAudioSeconds = 0.0
    var firstUTC: String?
    var lastUTC: String?
    var gaps: [GapInfo] = []
    var timestamps: [TimestampStatus] = []
    var issues: [VerificationIssue] = []

    var errorCount: Int { issues.filter { $0.severity == .error }.count }
    var warningCount: Int { issues.filter { $0.severity == .warning }.count }
    var ok: Bool { errorCount == 0 && recordCount > 0 }

    mutating func add(_ s: VerificationIssue.Severity, _ m: String) { issues.append(.init(severity: s, message: m)) }
}

struct VerificationEngine {
    var root: URL
    var publicKey: P256.Signing.PublicKey?
    var online = false

    private struct Loaded {
        var url: URL
        var bytes: Data
        var record: ChainRecord
    }

    func run(progress: ((Double) -> Void)? = nil) async -> VerificationReport {
        var rep = VerificationReport()
        rep.root = root.path
        let fm = FileManager.default

        // 1. Manifeste einsammeln
        var manifestURLs: [URL] = []
        var otsURLs: [URL] = []
        if let en = fm.enumerator(at: root, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for case let u as URL in en {
                if u.lastPathComponent.hasSuffix(".manifest.json") { manifestURLs.append(u) }
                else if u.pathExtension == "ots" { otsURLs.append(u) }
            }
        }
        var loaded: [Loaded] = []
        let dec = JSONDecoder()
        for u in manifestURLs {
            guard let bytes = try? Data(contentsOf: u), let rec = try? dec.decode(ChainRecord.self, from: bytes) else {
                rep.add(.error, "Manifest nicht lesbar: \(u.lastPathComponent)")
                continue
            }
            loaded.append(Loaded(url: u, bytes: bytes, record: rec))
        }
        loaded.sort { $0.record.sequence < $1.record.sequence }
        rep.recordCount = loaded.count
        if loaded.isEmpty { rep.add(.error, "Keine Manifeste gefunden."); return rep }

        // 2. Öffentlicher Schlüssel
        var key = publicKey
        var keyFile: PublicKeyFile?
        for candidate in [root.appendingPathComponent("publickey.json"), root.deletingLastPathComponent().appendingPathComponent("publickey.json")] {
            if let d = try? Data(contentsOf: candidate), let f = try? dec.decode(PublicKeyFile.self, from: d) {
                keyFile = f
                if key == nil, let raw = Data(base64Encoded: f.publicKeyX963Base64) { key = try? P256.Signing.PublicKey(x963Representation: raw) }
                break
            }
        }
        if let key {
            rep.publicKeyFingerprint = sha256Hex(key.x963Representation)
            if let kf = keyFile, kf.fingerprintSHA256 != rep.publicKeyFingerprint {
                rep.add(.error, "publickey.json: Fingerabdruck passt nicht zum Schlüssel.")
            }
        } else {
            rep.add(.error, "Kein öffentlicher Schlüssel (publickey.json) gefunden – Signaturen nicht prüfbar.")
        }

        // 3. Signaturen, Kette, Audio
        var seen = Set<Int>()
        var prev: Loaded?
        var segments: [ChainRecord] = []
        var events: [ChainRecord] = []
        let total = Double(loaded.count)
        for (i, item) in loaded.enumerated() {
            let r = item.record
            if i % 20 == 0 { progress?(Double(i) / total); await Task.yield() }
            if !seen.insert(r.sequence).inserted { rep.add(.error, "Doppelte Sequenznummer \(r.sequence).") }

            let base = String(item.url.lastPathComponent.dropLast(".manifest.json".count))
            let sigURL = item.url.deletingLastPathComponent().appendingPathComponent(base + ".sig")
            if let key, let sigText = try? String(contentsOf: sigURL, encoding: .utf8),
               let der = Data(base64Encoded: sigText.trimmingCharacters(in: .whitespacesAndNewlines)),
               let sig = try? P256.Signing.ECDSASignature(derRepresentation: der) {
                if key.isValidSignature(sig, for: item.bytes) { rep.signaturesValid += 1 }
                else { rep.signaturesInvalid += 1; rep.add(.error, "Signatur UNGÜLTIG: \(r.recordId) (#\(r.sequence))") }
            } else {
                rep.signaturesInvalid += 1
                rep.add(.error, "Signatur fehlt oder unlesbar: \(r.recordId) (#\(r.sequence))")
            }
            if let fp = rep.publicKeyFingerprint, r.keyFingerprint != fp {
                rep.add(.error, "Eintrag #\(r.sequence) wurde mit anderem Schlüssel erstellt.")
            }

            if let p = prev {
                if r.sequence != p.record.sequence + 1 {
                    rep.chainBreaks += 1
                    rep.add(.error, "Lücke in der Kette: #\(p.record.sequence) → #\(r.sequence) (fehlende Einträge).")
                } else if r.prevHash != sha256Hex(p.bytes) {
                    rep.chainBreaks += 1
                    rep.add(.error, "Kettenhash falsch bei #\(r.sequence): Vorgänger wurde verändert.")
                }
            } else if r.prevHash != genesisHash {
                rep.add(.info, "Teilauszug: Erster Eintrag #\(r.sequence) verweist auf einen Vorgänger außerhalb dieses Pakets.")
            }
            prev = item

            switch r.type {
            case .event:
                rep.eventCount += 1
                events.append(r)
            case .segment:
                rep.segmentCount += 1
                segments.append(r)
                rep.totalAudioSeconds += r.durationSeconds ?? 0
                if let name = r.audioFile, let expected = r.audioSHA256 {
                    let audioURL = item.url.deletingLastPathComponent().appendingPathComponent(name)
                    if fm.fileExists(atPath: audioURL.path) {
                        if let h = try? fileSHA256(audioURL), h == expected { rep.audioVerified += 1 }
                        else { rep.audioMismatch += 1; rep.add(.error, "Audio VERÄNDERT oder beschädigt: \(name)") }
                    } else {
                        rep.audioMissing += 1
                    }
                }
            }
        }
        progress?(1)
        if rep.audioMissing > 0 {
            rep.add(.info, "\(rep.audioMissing) Audiodatei(en) liegen nicht im Paket; ihre Hashes stehen aber signiert im Manifest.")
        }
        rep.firstUTC = loaded.first?.record.startUTC
        rep.lastUTC = loaded.last?.record.endUTC

        // 4. Lücken
        let sortedSeg = segments.sorted { $0.start < $1.start }
        for (a, b) in zip(sortedSeg, sortedSeg.dropFirst()) {
            let gap = b.start.timeIntervalSince(a.end)
            if gap > 2.0 {
                let reasons = events
                    .filter { $0.start >= a.end.addingTimeInterval(-5) && $0.start <= b.start.addingTimeInterval(5) }
                    .sorted { $0.start < $1.start }
                    .map { ($0.event ?? "event") + ($0.detail.map { " (\($0))" } ?? "") }
                rep.gaps.append(.init(fromUTC: a.endUTC, toUTC: b.startUTC, seconds: gap,
                                      explanation: reasons.isEmpty ? nil : reasons.joined(separator: "; ")))
            }
        }
        let unexplained = rep.gaps.filter { $0.explanation == nil }.count
        if unexplained > 0 { rep.add(.warning, "\(unexplained) Aufnahmelücke(n) ohne protokollierte Ursache.") }
        if sortedSeg.count > 1 {
            for (a, b) in zip(sortedSeg, sortedSeg.dropFirst()) where b.start < a.end.addingTimeInterval(-2.0) {
                rep.add(.warning, "Zeitliche Überlappung zwischen #\(a.sequence) und #\(b.sequence) (Uhr zurückgestellt?).")
            }
        }

        // 5. OpenTimestamps
        let bySeq = Dictionary(loaded.map { ($0.record.sequence, $0) }, uniquingKeysWith: { a, _ in a })
        var maxStamped = -1
        for ots in otsURLs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let data = try? Data(contentsOf: ots), let proof = try? OTSProof.parse(data) else {
                rep.add(.error, "Zeitstempel unlesbar: \(ots.lastPathComponent)")
                continue
            }
            let infoURL = ots.deletingPathExtension().appendingPathExtension("json")
            let info = (try? Data(contentsOf: infoURL)).flatMap { try? dec.decode(TimestampInfo.self, from: $0) }
            var matches = false
            if let info {
                let digestHex = Hex.encode(proof.digest)
                if digestHex != info.headHash {
                    rep.add(.error, "Zeitstempel \(ots.lastPathComponent): Digest passt nicht zur Beschreibung.")
                } else if let rec = bySeq[info.headSequence] {
                    matches = sha256Hex(rec.bytes) == digestHex
                    if !matches { rep.add(.error, "Zeitstempel \(ots.lastPathComponent): Digest passt nicht zum Manifest #\(info.headSequence).") }
                } else {
                    matches = true
                    rep.add(.info, "Zeitstempel \(ots.lastPathComponent) bezieht sich auf Eintrag #\(info.headSequence), der nicht im Paket liegt.")
                }
                if matches { maxStamped = max(maxStamped, info.headSequence) }
            } else {
                rep.add(.warning, "Zeitstempel \(ots.lastPathComponent): Beschreibungsdatei fehlt.")
            }
            let heights = proof.bitcoinHeights
            var btcOK: Bool?
            if online, !heights.isEmpty, let atts = try? proof.attestations() {
                var all = true
                for a in atts { if case .bitcoin(let h) = a.kind { if await !OTSCalendar.verifyBitcoin(message: a.message, height: h) { all = false } } }
                btcOK = all
                if !all { rep.add(.error, "Bitcoin-Attestierung in \(ots.lastPathComponent) konnte nicht bestätigt werden.") }
            }
            rep.timestamps.append(.init(file: ots.lastPathComponent, headSequence: info?.headSequence, digestMatches: matches,
                                        pendingCalendars: proof.pendingURIs, bitcoinHeights: heights, bitcoinVerified: btcOK))
        }
        if rep.timestamps.isEmpty {
            rep.add(.warning, "Keine OpenTimestamps-Zeitstempel im Paket.")
        } else {
            let last = loaded.last!.record.sequence
            if maxStamped >= 0, last > maxStamped {
                rep.add(.info, "\(last - maxStamped) Einträge liegen nach dem letzten Zeitstempel.")
            }
            if rep.timestamps.allSatisfy({ $0.bitcoinHeights.isEmpty }) {
                rep.add(.info, "Alle Zeitstempel sind noch nicht in der Bitcoin-Blockchain bestätigt (dauert meist wenige Stunden).")
            }
        }
        return rep
    }
}

extension VerificationReport {
    func textSummary() -> String {
        var s = "LiveRecorder – Prüfbericht\n"
        s += "Erstellt: \(generatedUTC)\n"
        s += "Ergebnis: \(ok ? "BESTANDEN" : "FEHLER GEFUNDEN")\n\n"
        s += "Zeitraum: \(firstUTC ?? "–") bis \(lastUTC ?? "–")\n"
        s += "Schlüssel-Fingerabdruck (SHA-256): \(publicKeyFingerprint ?? "–")\n"
        s += "Einträge: \(recordCount) (Segmente \(segmentCount), Ereignisse \(eventCount))\n"
        s += "Signaturen gültig/ungültig: \(signaturesValid)/\(signaturesInvalid)\n"
        s += "Kettenbrüche: \(chainBreaks)\n"
        s += "Audio verifiziert/verändert/nicht im Paket: \(audioVerified)/\(audioMismatch)/\(audioMissing)\n"
        s += String(format: "Aufnahmedauer gesamt: %.1f Stunden\n", totalAudioSeconds / 3600)
        s += "Lücken: \(gaps.count)\n"
        for g in gaps { s += String(format: "  • %@ → %@ (%.0f s) %@\n", g.fromUTC, g.toUTC, g.seconds, g.explanation ?? "ohne Ursache") }
        s += "Zeitstempel: \(timestamps.count)\n"
        for t in timestamps {
            let state = t.bitcoinHeights.isEmpty ? "ausstehend" : "Bitcoin-Block \(t.bitcoinHeights.map(String.init).joined(separator: ","))"
            s += "  • \(t.file): \(state)\(t.digestMatches ? "" : " – DIGEST FALSCH")\n"
        }
        if !issues.isEmpty {
            s += "\nHinweise:\n"
            for i in issues { s += "  [\(i.severity.rawValue.uppercased())] \(i.message)\n" }
        }
        return s
    }
}
