import Foundation

/// Löscht lokale Audiodateien erst, wenn sie nachweislich in Drive liegen (Prüfsumme gleich) und alt genug sind.
final class RetentionService {
    private let uploads: UploadService
    private let queue = DispatchQueue(label: "dev.denonero.liverecorder.retention")
    private var running = false
    var onChange: (() -> Void)?

    init(uploads: UploadService) { self.uploads = uploads }

    func run() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            Task {
                await sweep()
                queue.async { self.running = false }
                DispatchQueue.main.async { self.onChange?() }
            }
        }
    }

    private func sweep() async {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-Double(Pref.retentionHours) * 3600)
        let entries = uploads.store.all()
        guard let days = try? fm.contentsOfDirectory(atPath: Store.recordings.path) else { return }
        for day in days.sorted() {
            // Nur Ordner prüfen, die älter als der Stichtag sein können.
            guard let dayStart = Store.dayDate(day), dayStart < cutoff else { continue }
            let dir = Store.recordings.appendingPathComponent(day)
            for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where f.hasSuffix(".caf") {
                let audio = dir.appendingPathComponent(f)
                let rel = Store.relativePath(audio)
                guard let e = entries[rel], e.state == .done, let id = e.driveId, let md5 = e.md5 else { continue }
                let base = String(f.dropLast(4))
                guard let rec = Store.readJSON(ChainRecord.self, from: dir.appendingPathComponent(base + ".manifest.json")) ?? decodeRecord(dir.appendingPathComponent(base + ".manifest.json")),
                      rec.end < cutoff else { continue }
                // Das Manifest muss ebenfalls in der Cloud liegen.
                guard entries[Store.relativePath(dir.appendingPathComponent(base + ".manifest.json"))]?.state == .done else { continue }
                do {
                    let meta = try await uploads.api.metadata(id: id)
                    guard !meta.trashed, let remote = meta.md5, remote.lowercased() == md5.lowercased() else { continue }
                    guard let localMD5 = try? fileMD5(audio), localMD5.lowercased() == remote.lowercased() else { continue }
                    try fm.removeItem(at: audio)
                } catch {
                    continue
                }
            }
        }
    }

    private func decodeRecord(_ url: URL) -> ChainRecord? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(ChainRecord.self, from: d)
    }
}
