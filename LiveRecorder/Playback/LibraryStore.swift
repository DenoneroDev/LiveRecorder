import Foundation

struct SegmentInfo: Identifiable, Equatable {
    var id: String { record.recordId }
    let record: ChainRecord
    let start: Date
    let end: Date
    let duration: Double
    let levels: [UInt8]
    let audioURL: URL
    let localExists: Bool
    let driveId: String?
    let uploaded: Bool

    static func == (a: SegmentInfo, b: SegmentInfo) -> Bool { a.id == b.id && a.localExists == b.localExists && a.uploaded == b.uploaded }

    func levelByte(at date: Date) -> UInt8? {
        let t = Int(date.timeIntervalSince(start))
        guard t >= 0, t < levels.count else { return nil }
        return levels[t]
    }
}

struct DayData {
    var day: String
    var dayStart: Date
    var segments: [SegmentInfo] = []
    var events: [ChainRecord] = []
    var bookmarks: [Bookmark] = []

    var dayEnd: Date { Calendar.current.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86400) }
    var totalSeconds: Double { segments.reduce(0) { $0 + $1.duration } }

    func segmentIndex(containing date: Date) -> Int? {
        var lo = 0, hi = segments.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let s = segments[mid]
            if date < s.start { hi = mid - 1 } else if date >= s.end { lo = mid + 1 } else { return mid }
        }
        return nil
    }

    func nextSegmentIndex(after date: Date) -> Int? { segments.firstIndex { $0.start >= date } }

    func levelByte(at date: Date) -> UInt8? {
        guard let i = segmentIndex(containing: date) else { return nil }
        return segments[i].levelByte(at: date)
    }

    var gaps: [(Date, Date)] {
        var out: [(Date, Date)] = []
        var cursor = dayStart
        for s in segments {
            if s.start.timeIntervalSince(cursor) > 2 { out.append((cursor, s.start)) }
            cursor = max(cursor, s.end)
        }
        return out
    }
}

final class BookmarkStore {
    private let lock = NSLock()
    private var items: [Bookmark]

    init() { items = Store.readJSON([Bookmark].self, from: Store.bookmarksFile) ?? [] }

    func all() -> [Bookmark] { lock.lock(); defer { lock.unlock() }; return items }

    func add(at date: Date, note: String = "") {
        lock.lock()
        items.append(Bookmark(timeUTC: ISO.string(date), note: note))
        items.sort { $0.timeUTC < $1.timeUTC }
        let snap = items
        lock.unlock()
        Store.writeJSON(snap, to: Store.bookmarksFile)
    }

    func remove(id: String) {
        lock.lock(); items.removeAll { $0.id == id }; let snap = items; lock.unlock()
        Store.writeJSON(snap, to: Store.bookmarksFile)
    }

    func update(id: String, note: String) {
        lock.lock()
        if let i = items.firstIndex(where: { $0.id == id }) { items[i].note = note }
        let snap = items
        lock.unlock()
        Store.writeJSON(snap, to: Store.bookmarksFile)
    }
}

final class LibraryStore {
    let uploads: UploadStore
    let bookmarks = BookmarkStore()

    init(uploads: UploadStore) { self.uploads = uploads }

    func days() -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Store.recordings.path)) ?? []
        return names.filter { Store.dayDate($0) != nil }.sorted(by: >)
    }

    func load(day: String) -> DayData {
        let fm = FileManager.default
        let dir = Store.recordings.appendingPathComponent(day)
        var data = DayData(day: day, dayStart: Store.dayDate(day) ?? Date())
        let uploadEntries = uploads.all()
        let dec = JSONDecoder()
        for f in ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() where f.hasSuffix(".manifest.json") {
            guard let d = try? Data(contentsOf: dir.appendingPathComponent(f)), let rec = try? dec.decode(ChainRecord.self, from: d) else { continue }
            switch rec.type {
            case .event:
                data.events.append(rec)
            case .segment:
                guard let audio = rec.audioFile else { continue }
                let audioURL = dir.appendingPathComponent(audio)
                let levels = (try? Data(contentsOf: dir.appendingPathComponent(rec.recordId + ".levels"))).map { [UInt8]($0) } ?? []
                let entry = uploadEntries[Store.relativePath(audioURL)]
                data.segments.append(SegmentInfo(record: rec, start: rec.start, end: rec.end, duration: rec.durationSeconds ?? rec.end.timeIntervalSince(rec.start),
                                                 levels: levels, audioURL: audioURL, localExists: fm.fileExists(atPath: audioURL.path),
                                                 driveId: entry?.driveId, uploaded: entry?.state == .done))
            }
        }
        data.segments.sort { $0.start < $1.start }
        data.events.sort { $0.start < $1.start }
        let lo = data.dayStart, hi = data.dayEnd
        data.bookmarks = bookmarks.all().filter { $0.time >= lo && $0.time < hi }
        return data
    }

    struct DaySummary: Identifiable {
        var id: String { day }
        var day: String
        var seconds: Double
        var segments: Int
        var allUploaded: Bool
        var hourly: [Float]
    }

    func summary(day: String) -> DaySummary {
        let d = load(day: day)
        var hours = [Double](repeating: 0, count: 24)
        let cal = Calendar.current
        for s in d.segments {
            var t = s.start
            while t < s.end {
                let h = cal.component(.hour, from: t)
                let nextHour = cal.dateInterval(of: .hour, for: t)?.end ?? s.end
                let next = min(s.end, max(nextHour, t.addingTimeInterval(1)))
                hours[h] += next.timeIntervalSince(t)
                t = next
            }
        }
        return DaySummary(day: day, seconds: d.totalSeconds, segments: d.segments.count,
                          allUploaded: d.segments.allSatisfy { $0.uploaded }, hourly: hours.map { Float(min(1, $0 / 3600)) })
    }
}
