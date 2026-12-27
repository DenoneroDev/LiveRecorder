import Foundation
import AVFoundation
import UIKit

/// Erstellt ein prüfbares Export-Paket (ZIP). Audio nur für den gewählten Zeitraum, die komplette Beweiskette immer.
final class ExportService {
    private let library: LibraryStore
    private let uploads: UploadService
    private let cache: PlaybackCache
    var stampHook: (() async -> Void)?

    init(library: LibraryStore, uploads: UploadService, cache: PlaybackCache) {
        self.library = library; self.uploads = uploads; self.cache = cache
    }

    struct Options {
        var from: Date
        var to: Date
        var includeAudio = true
        var listeningCopy = true
        var minimal = true
    }

    struct Selection: Codable {
        struct Source: Codable { var recordId: String; var sequence: Int; var startUTC: String; var endUTC: String; var audioSHA256: String }
        var fromUTC: String
        var toUTC: String
        var createdUTC: String
        var segments: [Source]
        var partialExtract = false
        var chainSpanFromSequence: Int?
        var chainSpanToSequence: Int?
        var listeningCopyFile: String?
        var listeningCopySHA256: String?
        var note = "Die Original-Segmente sind unverändert und signiert; sie enthalten den gewählten Zeitraum vollständig (Segmente werden nie zugeschnitten). Die Hörkopie ist eine abgeleitete Kopie nur für das bequeme Anhören und kein Beweisstück. Alle Manifeste und Signaturen der gesamten Aufnahmehistorie liegen bei, damit keine Lücken oder Auslassungen verborgen werden können."
    }

    func segments(from: Date, to: Date) -> [SegmentInfo] {
        var out: [SegmentInfo] = []
        let cal = Calendar.current
        var day = cal.startOfDay(for: from.addingTimeInterval(-86400))
        let last = cal.startOfDay(for: to.addingTimeInterval(86400))
        let existing = Set(library.days())
        while day <= last {
            let name = Store.dayString(day)
            if existing.contains(name) {
                out += library.load(day: name).segments.filter { $0.end > from && $0.start < to }
            }
            day = cal.date(byAdding: .day, value: 1, to: day) ?? last.addingTimeInterval(1)
        }
        return out.sorted { $0.start < $1.start }
    }

    struct ExportResult { var zip: URL; var audio: URL?
        var items: [URL] { [zip] + (audio.map { [$0] } ?? []) } }

    func makePackage(_ opt: Options, status: @escaping (String) -> Void) async throws -> ExportResult {
        let fm = FileManager.default
        let stamp = ISO.string(Date()).replacingOccurrences(of: ":", with: "-")
        let dir = Store.caches.appendingPathComponent("Export/LiveRecorder-Export-\(stamp)", isDirectory: true)
        try? fm.removeItem(at: dir.deletingLastPathComponent())
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        func place(_ src: URL, _ dst: URL) throws {
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? fm.linkItem(at: src, to: dst)) == nil { try fm.copyItem(at: src, to: dst) }
        }

        if opt.minimal { status("Setze Zeitstempel …"); await stampHook?() }
        let selected = segments(from: opt.from, to: opt.to)
        let selectedIDs = Set(selected.map(\.id))
        let selectedDays = Set(selected.map { Store.dayString($0.start) })
        var spanFrom: Int?
        var spanTo: Int?

        let keyFiles = opt.minimal ? [Store.publicKeyFile, Store.attestationFile] : [Store.publicKeyFile, Store.attestationFile, Store.bookmarksFile]
        for f in keyFiles where fm.fileExists(atPath: f.path) {
            try place(f, dir.appendingPathComponent(f.lastPathComponent))
        }

        if opt.minimal {
            guard let firstSeg = selected.first, let lastSeg = selected.last else { throw DriveError.invalid("Im gewählten Zeitraum gibt es keine Aufnahme.") }
            status("Kopiere Nachweis für den Zeitraum …")
            let startDay = Store.dayString(firstSeg.start)
            var records: [(seq: Int, dir: URL, base: String)] = []
            for day in library.days().filter({ $0 >= startDay }) {
                let src = Store.recordings.appendingPathComponent(day)
                for f in (try? fm.contentsOfDirectory(atPath: src.path)) ?? [] where f.hasSuffix(".manifest.json") {
                    guard let d = try? Data(contentsOf: src.appendingPathComponent(f)), let r = try? JSONDecoder().decode(ChainRecord.self, from: d) else { continue }
                    records.append((r.sequence, src, String(f.dropLast(".manifest.json".count))))
                }
            }
            records.sort { $0.seq < $1.seq }
            // Erster Zeitstempel, der den Zeitraum abdeckt
            var anchor: (info: TimestampInfo, name: String)?
            if let names = try? fm.contentsOfDirectory(atPath: Store.timestamps.path) {
                for n in names where n.hasSuffix(".json") {
                    guard let info = Store.readJSON(TimestampInfo.self, from: Store.timestamps.appendingPathComponent(n)),
                          info.headSequence >= lastSeg.record.sequence else { continue }
                    if anchor == nil || info.headSequence < anchor!.info.headSequence { anchor = (info, String(n.dropLast(5))) }
                }
            }
            let from = firstSeg.record.sequence
            let to = anchor?.info.headSequence ?? (records.last?.seq ?? lastSeg.record.sequence)
            spanFrom = from; spanTo = to
            for r in records where r.seq >= from && r.seq <= to {
                for ext in [".manifest.json", ".sig"] {
                    try place(r.dir.appendingPathComponent(r.base + ext), dir.appendingPathComponent("Recordings/\(r.dir.lastPathComponent)/\(r.base + ext)"))
                }
            }
            if let anchor {
                for ext in [".ots", ".json"] {
                    try place(Store.timestamps.appendingPathComponent(anchor.name + ext), dir.appendingPathComponent("Timestamps/\(anchor.name + ext)"))
                }
            }
        } else {
            if let ts = try? fm.contentsOfDirectory(atPath: Store.timestamps.path) {
                for f in ts { try place(Store.timestamps.appendingPathComponent(f), dir.appendingPathComponent("Timestamps/" + f)) }
            }
            status("Kopiere Beweiskette …")
            for day in library.days() {
                let src = Store.recordings.appendingPathComponent(day)
                let dst = dir.appendingPathComponent("Recordings/\(day)")
                for f in (try? fm.contentsOfDirectory(atPath: src.path)) ?? [] where !f.hasSuffix(".caf") {
                    if f.hasSuffix(".levels"), !selectedDays.contains(day) { continue }
                    try place(src.appendingPathComponent(f), dst.appendingPathComponent(f))
                }
            }
        }

        if opt.includeAudio {
            for (n, seg) in selected.enumerated() {
                status("Audio \(n + 1)/\(selected.count) …")
                let target = dir.appendingPathComponent("Recordings/\(Store.dayString(seg.start))/\(seg.audioURL.lastPathComponent)")
                if seg.localExists { try place(seg.audioURL, target) }
                else if seg.driveId != nil { try place(try await cache.fetch(seg), target) }
                else { throw DriveError.invalid("Segment \(seg.id) ist weder lokal noch in Drive vorhanden.") }
            }
        }

        var standaloneAudio: URL?
        var selection = Selection(fromUTC: ISO.string(opt.from), toUTC: ISO.string(opt.to), createdUTC: ISO.string(Date()),
                                  segments: selected.map { .init(recordId: $0.id, sequence: $0.record.sequence, startUTC: $0.record.startUTC,
                                                                 endUTC: $0.record.endUTC, audioSHA256: $0.record.audioSHA256 ?? "") })
        selection.partialExtract = opt.minimal
        selection.chainSpanFromSequence = spanFrom
        selection.chainSpanToSequence = spanTo
        if opt.listeningCopy, !selected.isEmpty {
            status("Erzeuge Hörkopie …")
            let copy = try await buildListeningCopy(from: opt.from, to: opt.to, segments: selected)
            standaloneAudio = copy
            let name = "Hoerkopie_abgeleitet_" + copy.lastPathComponent
            let dest = dir.appendingPathComponent(name)
            try fm.copyItem(at: copy, to: dest)
            selection.listeningCopyFile = name
            selection.listeningCopySHA256 = try? fileSHA256(dest)
        }
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(selection).write(to: dir.appendingPathComponent("Auswahl.json"))

        status("Prüfe Paket …")
        let engine = VerificationEngine(root: dir, publicKey: nil, online: false)
        var report = await engine.run()
        if opt.includeAudio {
            let missingInRange = selected.filter { !fm.fileExists(atPath: dir.appendingPathComponent("Recordings/\(Store.dayString($0.start))/\($0.audioURL.lastPathComponent)").path) }
            if !missingInRange.isEmpty { report.add(.error, "\(missingInRange.count) Segment(e) im gewählten Zeitraum fehlen im Paket.") }
        }
        report.add(.info, "Gewählter Zeitraum: \(ISO.string(opt.from)) bis \(ISO.string(opt.to)); \(selectedIDs.count) Segment(e) mit Audio.")
        try enc.encode(report).write(to: dir.appendingPathComponent("Pruefbericht.json"))
        try report.textSummary().write(to: dir.appendingPathComponent("Pruefbericht.txt"), atomically: true, encoding: .utf8)
        try ReportPDF.render(report).write(to: dir.appendingPathComponent("Pruefbericht.pdf"))
        try (opt.minimal ? Self.readmeMinimal : Self.readme).write(to: dir.appendingPathComponent("LIESMICH.txt"), atomically: true, encoding: .utf8)

        status("Packe ZIP …")
        return ExportResult(zip: try zip(dir), audio: standaloneAudio)
    }

    private func zip(_ dir: URL) throws -> URL {
        var err: NSError?
        var result: URL?
        var thrown: Error?
        NSFileCoordinator().coordinate(readingItemAt: dir, options: .forUploading, error: &err) { zipped in
            let out = dir.deletingLastPathComponent().appendingPathComponent(dir.lastPathComponent + ".zip")
            do { try? FileManager.default.removeItem(at: out); try FileManager.default.moveItem(at: zipped, to: out); result = out }
            catch { thrown = error }
        }
        if let e = err ?? thrown { throw e }
        guard let result else { throw DriveError.invalid("ZIP konnte nicht erstellt werden") }
        return result
    }

    // MARK: Hörkopie

    private func buildListeningCopy(from: Date, to: Date, segments: [SegmentInfo]) async throws -> URL {
        var parts: [ListeningCopy.Part] = []
        for seg in segments {
            let url = seg.localExists ? seg.audioURL : try await cache.fetch(seg)
            let s = max(0, from.timeIntervalSince(seg.start))
            let e = min(seg.duration, to.timeIntervalSince(seg.start))
            if e > s { parts.append(.init(url: url, startOffset: s, duration: e - s)) }
        }
        let dir = Store.caches.appendingPathComponent("Clips", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        let out = dir.appendingPathComponent("Aufnahme_\(f.string(from: from))_bis_\(f.string(from: to)).m4a")
        try await Task.detached { try ListeningCopy.write(parts: parts, to: out) }.value
        return out
    }

    /// Nur die Hörkopie (ohne Beweisdaten) zum schnellen Teilen.
    func exportListeningCopyOnly(from: Date, to: Date) async throws -> URL {
        let segs = segments(from: from, to: to)
        guard !segs.isEmpty else { throw DriveError.invalid("Im gewählten Bereich gibt es keine Aufnahme.") }
        return try await buildListeningCopy(from: from, to: to, segments: segs)
    }

    static let readmeMinimal = """
    LiveRecorder – Export-Paket (Teilauszug)
    ========================================
    Dies ist ein Teilauszug. Er enthält nur die Daten, die nötig sind, um die Aufnahmen des gewählten Zeitraums zu verifizieren.

    Inhalt
      Recordings/<Tag>/  Audio (<id>.caf, ALAC verlustfrei) nur für die Segmente im gewählten Zeitraum;
                         <id>.manifest.json + <id>.sig (signierte Metadaten) für die lückenlose Eintragsfolge vom Beginn des
                         Zeitraums bis zum ersten Bitcoin-Zeitstempel danach (Auswahl.json nennt die Sequenznummern)
      Auswahl.json       Zeitraum, enthaltene Segmente mit Hashes; "partialExtract": true kennzeichnet den Teilauszug
      Hoerkopie_*.m4a    Abgeleitete, zugeschnittene Kopie zum bequemen Anhören (KEIN Beweisstück)
      Timestamps/        OpenTimestamps-Beweis für den Kettenkopf (.ots) + Beschreibung (.json)
      publickey.json     Öffentlicher Signaturschlüssel (ECDSA P-256, Secure Enclave)
      attestation.json   Apple-App-Attest-Objekt
      Pruefbericht.*     Automatischer Prüfbericht

    Was dieser Auszug belegt
      - Die Audiodateien des Zeitraums sind unverändert (SHA-256 in den signierten Manifesten).
      - Die Manifeste stammen vom Signaturschlüssel dieses Geräts und sind lückenlos bis zum Zeitstempel verkettet.
      - Der Zeitstempel belegt, dass diese Einträge spätestens zum Zeitpunkt der Bitcoin-Verankerung existierten.
    Was er NICHT belegt
      - Dass außerhalb des Auszugs nichts weggelassen wurde. Die Vollständigkeit der Gesamtaufnahme ist nicht Gegenstand dieses Pakets.

    So lässt sich unabhängig prüfen
      1. Kommandozeile (Mac):   lrverify <dieser Ordner> --online
      2. Manuell:
         - SHA-256 der Audiodatei = Feld "audioSHA256" im Manifest.
         - Signatur: base64-dekodierte DER-ECDSA-Signatur aus <id>.sig über die exakten Bytes von <id>.manifest.json, Schlüssel: publickey.json (X9.63, P-256, SHA-256).
         - Kette: "prevHash" jedes Manifests = SHA-256 der Manifest-Datei des Vorgängers.
      3. Zeitstempel: https://opentimestamps.org  oder  `ots verify <datei>.ots`

    Hinweis: Dieses Paket belegt technische Integrität. Über die Verwertbarkeit entscheidet das Gericht.
    """

    static let readme = """
    LiveRecorder – Export-Paket
    ===========================
    Inhalt
      Recordings/<Tag>/  <id>.manifest.json (signierte Metadaten) und <id>.sig (Signatur) für die GESAMTE Aufnahmehistorie;
                         Audio (<id>.caf, ALAC verlustfrei) nur für die Segmente im gewählten Zeitraum
      Auswahl.json       Gewählter Zeitraum, enthaltene Segmente mit Hashes, Hinweis zur Hörkopie
      Hoerkopie_*.m4a    Abgeleitete, zugeschnittene Kopie zum bequemen Anhören (KEIN Beweisstück)
      Timestamps/        OpenTimestamps-Beweise (.ots) + Beschreibung (.json)
      publickey.json     Öffentlicher Signaturschlüssel (ECDSA P-256, Secure Enclave)
      attestation.json   Apple-App-Attest-Objekt
      Pruefbericht.*     Automatischer Prüfbericht (PDF, TXT, JSON)

    Warum die ganze Kette beiliegt
      Nur so ist erkennbar, dass nichts weggelassen oder ausgewählt wurde, um ein Bild zu verfälschen: Alle Einträge sind lückenlos
      verkettet und bis zum Bitcoin-Zeitstempel zurückführbar. Audio anderer Zeiträume liegt aus Platzgründen nicht bei, ihre Hashes
      stehen aber signiert in den Manifesten und können auf Anforderung nachgeliefert und geprüft werden.

    So lässt sich unabhängig prüfen
      1. Kommandozeile (Mac):   lrverify <dieser Ordner> --online
      2. Manuell:
         - SHA-256 der Audiodatei muss dem Feld "audioSHA256" im Manifest entsprechen.
         - Signatur: base64-dekodierte DER-ECDSA-Signatur aus <id>.sig über die exakten Bytes von <id>.manifest.json,
           Schlüssel: publickey.json (X9.63, P-256, SHA-256).
         - Kette: "prevHash" jedes Manifests = SHA-256 der Manifest-Datei des Vorgängers.
      3. Zeitstempel: https://opentimestamps.org  oder  `ots verify <datei>.ots`
         Der Digest ist der SHA-256 des Manifests des Kettenkopfs (headSequence); damit existierte die komplette Kette bis dahin
         spätestens zu diesem Zeitpunkt.

    Hinweis: Dieses Paket belegt technische Integrität. Über die Verwertbarkeit entscheidet das Gericht.
    """
}

enum ReportPDF {
    static func render(_ report: VerificationReport) -> Data {
        let text = report.textSummary()
        let pageRect = CGRect(x: 0, y: 0, width: 595, height: 842)
        let renderer = UIGraphicsPDFRenderer(bounds: pageRect)
        let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.monospacedSystemFont(ofSize: 8.5, weight: .regular)]
        let storage = NSTextStorage(string: text, attributes: attrs)
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let inset = pageRect.insetBy(dx: 36, dy: 40)
        return renderer.pdfData { ctx in
            var glyphIndex = 0
            let total = max(1, layout.numberOfGlyphs)
            while glyphIndex < total {
                ctx.beginPage()
                let container = NSTextContainer(size: inset.size)
                layout.addTextContainer(container)
                let range = layout.glyphRange(for: container)
                layout.drawGlyphs(forGlyphRange: range, at: inset.origin)
                if range.length == 0 { break }
                glyphIndex = NSMaxRange(range)
            }
        }
    }
}

/// Lädt Cloud-Segmente in den Cache (LRU, max. 3 GB).
final class PlaybackCache {
    private let api: DriveAPI
    private let dir = Store.caches.appendingPathComponent("Playback", isDirectory: true)
    private var inflight: [String: Task<URL, Error>] = [:]
    private let lock = NSLock()

    init(api: DriveAPI) {
        self.api = api
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    func fetch(_ seg: SegmentInfo) async throws -> URL {
        guard let id = seg.driveId else { throw DriveError.invalid("Segment liegt weder lokal noch in Drive.") }
        let dest = dir.appendingPathComponent(seg.id + ".caf")
        if FileManager.default.fileExists(atPath: dest.path) {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dest.path)
            return dest
        }
        lock.lock()
        let task: Task<URL, Error>
        if let t = inflight[seg.id] { task = t } else {
            task = Task { [api] in
                try await api.download(id: id, to: dest)
                if let expected = seg.record.audioSHA256, let h = try? fileSHA256(dest), h != expected {
                    try? FileManager.default.removeItem(at: dest)
                    throw DriveError.invalid("Heruntergeladenes Audio stimmt nicht mit dem signierten Hash überein.")
                }
                return dest
            }
            inflight[seg.id] = task
        }
        lock.unlock()
        defer { lock.lock(); inflight[seg.id] = nil; lock.unlock() }
        let url = try await task.value
        trim()
        return url
    }

    private func trim() {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys) else { return }
        var items = files.compactMap { u -> (URL, Date, Int)? in
            let v = try? u.resourceValues(forKeys: Set(keys))
            return (u, v?.contentModificationDate ?? .distantPast, v?.fileSize ?? 0)
        }
        var total = items.reduce(0) { $0 + $1.2 }
        items.sort { $0.1 < $1.1 }
        while total > 3_000_000_000, let oldest = items.first {
            try? fm.removeItem(at: oldest.0)
            total -= oldest.2
            items.removeFirst()
        }
    }
}
