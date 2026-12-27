import SwiftUI

struct PlaybackView: View {
    @Environment(AppModel.self) private var model
    @State private var days: [String] = []
    @State private var selected: String?
    @State private var data: DayData?
    @State private var heat: [UInt8] = []
    @State private var showClip = false
    @State private var shareItems: SharedItems?
    @State private var pickDate = Date()
    @State private var showCalendar = false

    private struct ReloadKey: Equatable { var day: String?; var version: Int }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    DayStrip(days: days, selected: $selected)
                    if let data, !data.segments.isEmpty {
                        content(data)
                    } else if selected != nil {
                        ContentUnavailableView("Keine Aufnahmen", systemImage: "waveform.slash", description: Text("An diesem Tag wurde nichts aufgenommen."))
                            .padding(.top, 40)
                    } else {
                        ContentUnavailableView("Noch keine Aufnahmen", systemImage: "waveform", description: Text("Starte die Aufnahme im ersten Tab."))
                            .padding(.top, 40)
                    }
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Wiedergabe")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showCalendar = true } label: { Image(systemName: "calendar") }
                }
            }
            .sheet(isPresented: $showCalendar) {
                NavigationStack {
                    DatePicker("Tag", selection: $pickDate, in: ...Date(), displayedComponents: .date)
                        .datePickerStyle(.graphical).padding()
                        .navigationTitle("Tag wählen").navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Öffnen") { selected = Store.dayString(pickDate); showCalendar = false } } }
                }
                .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showClip) {
                if let data { ClipSheet(day: data) { shareItems = $0 } }
            }
            .sheet(item: $shareItems) { ShareSheet(items: $0.urls) }
        }
        .task(id: model.libraryVersion) {
            days = model.library.days()
            if selected == nil || (selected.map { !days.contains($0) } ?? false) && pickDate > Date().addingTimeInterval(-86400) { selected = days.first }
        }
        .task(id: ReloadKey(day: selected, version: model.libraryVersion)) { await reload() }
    }

    private func reload() async {
        guard let day = selected else { data = nil; return }
        let lib = model.library
        let loaded = await Task.detached { lib.load(day: day) }.value
        data = loaded
        heat = Self.heat(for: loaded)
        model.playback.load(day: loaded)
    }

    nonisolated static func heat(for d: DayData, columns: Int = 480) -> [UInt8] {
        let step = 86400.0 / Double(columns)
        return (0..<columns).map { i in
            let t0 = d.dayStart.addingTimeInterval(Double(i) * step)
            var best: UInt8? = nil
            var s = 0.0
            while s < step {
                if let b = d.levelByte(at: t0.addingTimeInterval(s)) { best = max(best ?? 0, b) }
                s += 15
            }
            return best.map { max($0, 1) } ?? 0
        }
    }

    @ViewBuilder private func content(_ data: DayData) -> some View {
        let pb = model.playback
        Card {
            VStack(spacing: 12) {
                HStack {
                    VStack(alignment: .leading) {
                        Text(clock(pb.position)).font(.system(size: 34, weight: .light, design: .rounded).monospacedDigit())
                        Text(data.dayStart.formatted(.dateTime.weekday(.wide).day().month(.wide))).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing) {
                        Text(formatHours(data.totalSeconds)).font(.subheadline.weight(.semibold))
                        Text("\(data.segments.count) Segmente").font(.caption).foregroundStyle(.secondary)
                    }
                }
                OverviewTimeline(data: data, heat: heat, position: pb.position) { pb.seekWithinDay(to: $0) }
                    .frame(height: 64)
                DetailWave(data: data, position: pb.position) { pb.seekWithinDay(to: $0) }
                    .frame(height: 88)
                if let t = pb.loadingText { HStack { ProgressView(); Text(t).font(.caption) } }
                if let e = pb.errorText { Text(e).font(.caption).foregroundStyle(.red) }
                controls(pb, data)
            }
        }
        if !data.bookmarks.isEmpty { bookmarksCard(data) }
        if !data.events.isEmpty { eventsCard(data) }
        segmentsCard(data)
    }

    private func controls(_ pb: PlaybackEngine, _ data: DayData) -> some View {
        VStack(spacing: 14) {
            HStack(spacing: 30) {
                Button { pb.skip(by: -15) } label: { Image(systemName: "gobackward.15").font(.title2) }
                Button { pb.togglePlay() } label: {
                    Image(systemName: pb.isPlaying ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 60))
                }
                Button { pb.skip(by: 15) } label: { Image(systemName: "goforward.15").font(.title2) }
            }
            .buttonStyle(.plain)
            HStack {
                Menu {
                    ForEach([0.75, 1.0, 1.25, 1.5, 2.0, 3.0], id: \.self) { r in
                        Button { pb.rate = Float(r) } label: { Label(String(format: "%g×", r), systemImage: Float(r) == pb.rate ? "checkmark" : "") }
                    }
                } label: { Label(String(format: "%g×", pb.rate), systemImage: "speedometer").frame(minWidth: 64) }
                Spacer()
                Toggle(isOn: Binding(get: { pb.skipSilence }, set: { pb.skipSilence = $0 })) { Label("Stille überspringen", systemImage: "forward.end.alt.fill").font(.footnote) }
                    .toggleStyle(.button)
                Spacer()
                Button { model.library.bookmarks.add(at: pb.position); model.libraryVersion += 1 } label: { Image(systemName: "bookmark") }
                Button { showClip = true } label: { Image(systemName: "scissors") }
            }
            .buttonStyle(.bordered)
        }
    }

    private func bookmarksCard(_ data: DayData) -> some View {
        Card(title: "Lesezeichen", symbol: "bookmark.fill") {
            ForEach(data.bookmarks) { b in
                HStack {
                    Button { model.playback.seekWithinDay(to: b.time); model.playback.play(at: b.time) } label: {
                        Text(clock(b.time)).font(.body.monospacedDigit())
                    }
                    TextField("Notiz", text: Binding(get: { b.note }, set: { model.library.bookmarks.update(id: b.id, note: $0) }))
                        .textFieldStyle(.roundedBorder)
                    Button(role: .destructive) { model.library.bookmarks.remove(id: b.id); model.libraryVersion += 1 } label: { Image(systemName: "trash") }
                }
            }
        }
    }

    private func eventsCard(_ data: DayData) -> some View {
        Card(title: "Ereignisse", symbol: "list.bullet") {
            ForEach(data.events, id: \.recordId) { e in
                HStack(alignment: .top) {
                    Text(clock(e.start)).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    VStack(alignment: .leading) {
                        Text(Self.eventTitle(e.event ?? "")).font(.footnote.weight(.medium))
                        if let d = e.detail, !d.isEmpty { Text(d).font(.caption2).foregroundStyle(.secondary) }
                    }
                    Spacer()
                }
            }
        }
    }

    private func segmentsCard(_ data: DayData) -> some View {
        Card(title: "Segmente", symbol: "square.stack.fill") {
            ForEach(data.segments) { s in
                Button { model.playback.play(at: s.start) } label: {
                    HStack {
                        Text(clock(s.start)).font(.footnote.monospacedDigit())
                        Text(formatDuration(s.duration)).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                        Spacer()
                        Image(systemName: s.localExists ? "iphone" : "icloud").foregroundStyle(.secondary)
                        Image(systemName: s.uploaded ? "checkmark.icloud.fill" : "icloud.and.arrow.up")
                            .foregroundStyle(s.uploaded ? Theme.good : Theme.warn)
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    static func eventTitle(_ name: String) -> String {
        switch name {
        case "recording_started": return "Aufnahme gestartet"
        case "recording_stopped": return "Aufnahme gestoppt"
        case "recording_resumed": return "Aufnahme fortgesetzt"
        case "interruption_began": return "Unterbrechung (Anruf, Siri oder andere App)"
        case "interruption_ended": return "Unterbrechung beendet"
        case "engine_lost": return "Audio-System neu gestartet"
        case "route_change": return "Mikrofon gewechselt"
        case "segment_recovered": return "Segment nach hartem Beenden gerettet"
        case "unclean_termination": return "Unplanmäßiges Ende (App beendet / Neustart)"
        default: return name
        }
    }
}

// MARK: Tagesleiste

struct DayStrip: View {
    @Environment(AppModel.self) private var model
    let days: [String]
    @Binding var selected: String?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(days.prefix(120), id: \.self) { day in
                        DayChip(day: day, isSelected: day == selected)
                            .id(day)
                            .onTapGesture { selected = day }
                    }
                }
            }
            .onChange(of: selected) { _, new in if let new { withAnimation { proxy.scrollTo(new, anchor: .center) } } }
        }
    }
}

struct DayChip: View {
    @Environment(AppModel.self) private var model
    let day: String
    let isSelected: Bool
    @State private var summary: LibraryStore.DaySummary?

    var body: some View {
        let date = Store.dayDate(day) ?? Date()
        VStack(spacing: 4) {
            Text(date.formatted(.dateTime.weekday(.abbreviated))).font(.caption2).foregroundStyle(isSelected ? .white.opacity(0.85) : .secondary)
            Text(date.formatted(.dateTime.day())).font(.title3.weight(.semibold))
            HStack(spacing: 1) {
                ForEach(0..<24, id: \.self) { h in
                    Rectangle().fill((isSelected ? Color.white : Theme.accent).opacity(0.25 + Double(summary?.hourly[h] ?? 0) * 0.75))
                        .frame(width: 1.6, height: 4)
                }
            }
        }
        .foregroundStyle(isSelected ? .white : .primary)
        .frame(width: 62, height: 70)
        .background(isSelected ? Theme.accent : Theme.cardBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .task(id: model.libraryVersion) {
            let lib = model.library
            let d = day
            summary = await Task.detached { lib.summary(day: d) }.value
        }
    }
}

// MARK: Zeitachsen

private func fraction(_ byte: UInt8) -> CGFloat {
    let db = Double(byte) / 255 * 90 - 90
    return CGFloat(max(0.04, min(1, (db + 60) / 60)))
}

struct OverviewTimeline: View {
    let data: DayData
    let heat: [UInt8]
    let position: Date
    let onSeek: (Date) -> Void
    @State private var dragging: Date?

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width, h = geo.size.height
            let shown = dragging ?? position
            Canvas { ctx, size in
                ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 8), with: .color(Color(.systemGray6)))
                guard !heat.isEmpty else { return }
                let colW = size.width / CGFloat(heat.count)
                for (i, b) in heat.enumerated() where b > 0 {
                    let fh = fraction(b) * (size.height - 20)
                    let rect = CGRect(x: CGFloat(i) * colW, y: size.height - 16 - fh, width: max(1, colW - 0.5), height: fh)
                    ctx.fill(Path(rect), with: .color(Theme.accent.opacity(0.85)))
                }
                let total = 86400.0
                let firstStart = data.segments.first?.start ?? data.dayStart
                let lastEnd = data.segments.last?.end ?? data.dayStart
                for (a, b) in data.gaps where a >= firstStart.addingTimeInterval(-1) && b <= lastEnd.addingTimeInterval(1) {
                    let x0 = CGFloat(a.timeIntervalSince(data.dayStart) / total) * size.width
                    let x1 = CGFloat(b.timeIntervalSince(data.dayStart) / total) * size.width
                    ctx.fill(Path(CGRect(x: x0, y: size.height - 14, width: max(2, x1 - x0), height: 6)), with: .color(.red.opacity(0.9)))
                }
                for e in data.events where e.event != "recording_started" && e.event != "recording_stopped" {
                    let x = CGFloat(e.start.timeIntervalSince(data.dayStart) / total) * size.width
                    ctx.fill(Path(CGRect(x: x - 1, y: size.height - 16, width: 2, height: 14)), with: .color(.orange))
                }
                for b in data.bookmarks {
                    let x = CGFloat(b.time.timeIntervalSince(data.dayStart) / total) * size.width
                    ctx.fill(Path(ellipseIn: CGRect(x: x - 3, y: 2, width: 6, height: 6)), with: .color(.yellow))
                }
                for hr in stride(from: 0, through: 24, by: 6) {
                    let x = CGFloat(hr) / 24 * size.width
                    ctx.draw(Text("\(hr)").font(.system(size: 9)).foregroundStyle(.secondary), at: CGPoint(x: min(max(x, 8), size.width - 8), y: size.height - 4), anchor: .bottom)
                }
            }
            let x = CGFloat(shown.timeIntervalSince(data.dayStart) / 86400) * w
            Rectangle().fill(.primary).frame(width: 2, height: h).position(x: min(max(x, 1), w - 1), y: h / 2)
                .allowsHitTesting(false)
            Color.clear.contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { v in dragging = data.dayStart.addingTimeInterval(Double(min(max(v.location.x / w, 0), 1)) * 86400) }
                    .onEnded { v in
                        let t = data.dayStart.addingTimeInterval(Double(min(max(v.location.x / w, 0), 1)) * 86400)
                        dragging = nil
                        onSeek(t)
                    })
        }
    }
}

struct DetailWave: View {
    let data: DayData
    let position: Date
    let onSeek: (Date) -> Void
    @State private var dragOffset: Double = 0
    private let window: Double = 1200

    var body: some View {
        GeometryReader { geo in
            let center = position.addingTimeInterval(-dragOffset)
            Canvas { ctx, size in
                ctx.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 8), with: .color(Color(.systemGray6)))
                let colW: CGFloat = 2
                let n = Int(size.width / colW)
                let perCol = window / Double(n)
                let start = center.addingTimeInterval(-window / 2)
                for i in 0..<n {
                    let t0 = start.addingTimeInterval(Double(i) * perCol)
                    var best: UInt8?
                    var s = 0.0
                    while s < perCol { if let b = data.levelByte(at: t0.addingTimeInterval(s)) { best = max(best ?? 0, b) }; s += 1 }
                    guard let b = best else { continue }
                    let fh = fraction(b) * (size.height - 12)
                    let played = t0 < position
                    ctx.fill(Path(CGRect(x: CGFloat(i) * colW, y: (size.height - fh) / 2, width: colW - 0.6, height: fh)),
                             with: .color(played ? Theme.accent : Theme.accent.opacity(0.45)))
                }
                for b in data.bookmarks {
                    let x = CGFloat(b.time.timeIntervalSince(start) / window) * size.width
                    if x >= 0, x <= size.width { ctx.fill(Path(ellipseIn: CGRect(x: x - 3, y: 2, width: 6, height: 6)), with: .color(.yellow)) }
                }
                for k in -4...4 {
                    let t = center.addingTimeInterval(Double(k) * 120)
                    let x = CGFloat(t.timeIntervalSince(start) / window) * size.width
                    ctx.draw(Text(clockShort(t)).font(.system(size: 8)).foregroundStyle(.secondary), at: CGPoint(x: x, y: size.height - 1), anchor: .bottom)
                }
            }
            Rectangle().fill(.primary).frame(width: 2).position(x: geo.size.width / 2, y: geo.size.height / 2).allowsHitTesting(false)
            Color.clear.contentShape(Rectangle())
                .gesture(DragGesture()
                    .onChanged { v in dragOffset = Double(v.translation.width) / Double(geo.size.width) * window }
                    .onEnded { v in
                        let target = position.addingTimeInterval(-Double(v.translation.width) / Double(geo.size.width) * window)
                        dragOffset = 0
                        onSeek(target)
                    })
        }
    }

    private func clockShort(_ d: Date) -> String {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f.string(from: d)
    }
}

// MARK: Ausschnitt

struct ClipSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let day: DayData
    let onDone: (SharedItems) -> Void
    @State private var start = Date()
    @State private var end = Date()
    @State private var evidencePackage = true
    @State private var working = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Zeitraum (sekundengenau)") {
                    DatePicker("Von", selection: $start, displayedComponents: [.date, .hourAndMinute])
                    DatePicker("Bis", selection: $end, in: start..., displayedComponents: [.date, .hourAndMinute])
                    HStack {
                        ForEach([1, 5, 15, 60], id: \.self) { m in
                            Button("+\(m) Min") { end = start.addingTimeInterval(Double(m) * 60) }.buttonStyle(.bordered)
                        }
                    }
                }
                Section {
                    Toggle("Beweis-Paket (Original-Segmente + Kette)", isOn: $evidencePackage)
                } footer: {
                    Text(evidencePackage ? "Enthält die unveränderten signierten Segmente des Zeitraums, den Nachweis bis zum nächsten Bitcoin-Zeitstempel, einen Prüfbericht und eine als „abgeleitet“ gekennzeichnete Hörkopie (Teilauszug). Mehr Optionen im Tab Beweis." : "Nur die zugeschnittene Hörkopie. Sie ist kein Beweisstück.")
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Ausschnitt exportieren")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Abbrechen") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if working { ProgressView() } else { Button("Exportieren") { Task { await export() } } }
                }
            }
            .onAppear { start = model.playback.position; end = start.addingTimeInterval(300) }
        }
        .presentationDetents([.medium, .large])
    }

    private func export() async {
        working = true; error = nil
        defer { working = false }
        do {
            let items: [URL]
            if evidencePackage {
                items = try await model.exporter.makePackage(.init(from: start, to: end)) { _ in }.items
            } else {
                items = [try await model.exporter.exportListeningCopyOnly(from: start, to: end)]
            }
            dismiss()
            onDone(SharedItems(urls: items))
        } catch { self.error = error.localizedDescription }
    }
}
