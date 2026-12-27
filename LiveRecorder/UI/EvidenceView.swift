import SwiftUI

struct EvidenceView: View {
    @Environment(AppModel.self) private var model
    @State private var report: VerificationReport?
    @State private var progress: Double = 0
    @State private var verifying = false
    @State private var online = false
    @State private var exportFrom = Calendar.current.startOfDay(for: Date())
    @State private var exportTo = Date()
    @State private var includeAudio = true
    @State private var listeningCopy = true
    @State private var minimalExport = true
    @State private var exporting = false
    @State private var exportStatus = ""
    @State private var exportError: String?
    @State private var shareItems: SharedItems?

    var body: some View {
        NavigationStack {
            List {
                statusSection
                verifySection
                exportSection
                explainSection
            }
            .navigationTitle("Beweis")
            .sheet(item: $shareItems) { ShareSheet(items: $0.urls) }
        }
    }

    private var statusSection: some View {
        Section("Status") {
            row("Signaturschlüssel", model.keyType == "secure-enclave" ? "Secure Enclave (Hardware)" : "Software (nur Test)")
            VStack(alignment: .leading, spacing: 4) {
                Text("Schlüssel-Fingerabdruck (SHA-256)").font(.caption).foregroundStyle(.secondary)
                Text(model.keyFingerprint).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
            }
            row("Kettenlänge", "\(max(0, model.chainSequence + 1)) Einträge")
            row("App-Attest (Apple)", model.attested ? "vorhanden" : "ausstehend")
            row("Zeitstempel gesamt", "\(model.otsSummary.total)")
            row("Bitcoin-bestätigt", "\(model.otsSummary.confirmed)")
            row("Ausstehend", "\(model.otsSummary.pending)")
            if let l = model.otsSummary.last { row("Letzter Zeitstempel", l.formatted(.relative(presentation: .named))) }
            Button { model.timestamps?.tick(force: true) } label: { Label("Jetzt Zeitstempel setzen", systemImage: "clock.badge.checkmark") }
        }
    }

    private var verifySection: some View {
        Section {
            if verifying {
                ProgressView(value: progress) { Text("Prüfe … \(Int(progress * 100)) %") }
            } else {
                Toggle("Bitcoin-Block online prüfen", isOn: $online)
                Button { Task { await verifyAll() } } label: { Label("Alles prüfen", systemImage: "checkmark.shield") }
            }
            if let r = report {
                HStack {
                    Image(systemName: r.ok ? "checkmark.seal.fill" : "xmark.octagon.fill").foregroundStyle(r.ok ? .green : .red).font(.title2)
                    VStack(alignment: .leading) {
                        Text(r.ok ? "Bestanden" : "Fehler gefunden").font(.headline)
                        Text("\(r.recordCount) Einträge · \(r.signaturesValid) Signaturen gültig · \(r.audioVerified) Audios geprüft")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if r.gaps.count > 0 { Text("\(r.gaps.count) Aufnahmelücke(n) – \(r.gaps.filter { $0.explanation == nil }.count) ohne Ursache").font(.footnote) }
                ForEach(Array(r.issues.enumerated()), id: \.offset) { _, i in
                    Label(i.message, systemImage: i.severity == .error ? "xmark.circle.fill" : (i.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle"))
                        .font(.footnote)
                        .foregroundStyle(i.severity == .error ? .red : (i.severity == .warning ? .orange : .secondary))
                }
                Button { shareReport(r) } label: { Label("Prüfbericht teilen (PDF)", systemImage: "square.and.arrow.up") }
            }
        } header: { Text("Integrität prüfen") } footer: {
            Text("Prüft Signaturen, Hash-Kette, Audio-Hashes (lokale Dateien) und Zeitstempel.")
        }
    }

    private var exportSection: some View {
        Section {
            DatePicker("Von", selection: $exportFrom, displayedComponents: [.date, .hourAndMinute])
            DatePicker("Bis", selection: $exportTo, in: exportFrom..., displayedComponents: [.date, .hourAndMinute])
            HStack {
                Button("Heute") { exportFrom = Calendar.current.startOfDay(for: Date()); exportTo = Date() }
                Button("Gestern") {
                    let t = Calendar.current.startOfDay(for: Date())
                    exportFrom = Calendar.current.date(byAdding: .day, value: -1, to: t) ?? t; exportTo = t
                }
                Button("Letzte Std.") { exportTo = Date(); exportFrom = exportTo.addingTimeInterval(-3600) }
            }
            .buttonStyle(.bordered).font(.footnote)
            let segs = model.exporter.segments(from: exportFrom, to: exportTo)
            LabeledContent("Enthaltene Segmente", value: "\(segs.count) (\(formatHours(segs.reduce(0) { $0 + $1.duration })))")
            LabeledContent("Audio-Größe ca.", value: String(format: "%.1f GB", Double(segs.reduce(0) { $0 + ($1.record.audioBytes ?? 0) }) / 1e9))
            Toggle("Audio einschließen", isOn: $includeAudio)
            Toggle("Hörkopie (exakter Zuschnitt, gekennzeichnet)", isOn: $listeningCopy)
            Picker("Umfang", selection: $minimalExport) {
                Text("Minimal").tag(true)
                Text("Komplette Kette").tag(false)
            }
            .pickerStyle(.segmented)
            if exporting {
                HStack { ProgressView(); Text(exportStatus).font(.footnote) }
            } else {
                Button { Task { await export() } } label: { Label("Export-Paket erstellen", systemImage: "shippingbox") }
                    .disabled(segs.isEmpty)
            }
            if let e = exportError { Text(e).font(.footnote).foregroundStyle(.red) }
        } header: { Text("Export für Anwalt / Gericht") } footer: {
            Text("Minimal: nur die Segmente des Zeitraums samt Signaturen und der Nachweis bis zum nächsten Bitcoin-Zeitstempel (gekennzeichneter Teilauszug, belegt nicht die Vollständigkeit der übrigen Aufnahmen). Komplette Kette: alle Manifeste aller Zeiten, belegt Lückenlosigkeit, zeigt aber den gesamten Aufnahmeverlauf. Segmente werden nie zugeschnitten; Audio kommt bei Bedarf aus Drive.")
        }
    }

    private var explainSection: some View {
        Section("So entsteht der Beweis") {
            Text("Jedes 15-Minuten-Segment wird mit SHA-256 gehasht, in eine Kette eingetragen und mit einem Schlüssel aus dem Secure Enclave signiert (nicht auslesbar). Der Kettenkopf wird per OpenTimestamps in der Bitcoin-Blockchain verankert. Lücken (Anrufe, Neustart) werden mit Ursache protokolliert.")
                .font(.footnote)
        }
    }

    private func row(_ t: String, _ v: String) -> some View {
        HStack { Text(t); Spacer(); Text(v).foregroundStyle(.secondary).multilineTextAlignment(.trailing) }
    }

    private func verifyAll() async {
        verifying = true; progress = 0; report = nil
        let engine = VerificationEngine(root: Store.root, publicKey: nil, online: online)
        let r = await engine.run { p in Task { @MainActor in progress = p } }
        report = r
        verifying = false
    }

    private func shareReport(_ r: VerificationReport) {
        let url = Store.caches.appendingPathComponent("Pruefbericht.pdf")
        try? ReportPDF.render(r).write(to: url)
        shareItems = SharedItems(urls: [url])
    }

    private func export() async {
        exporting = true; exportError = nil
        defer { exporting = false }
        do {
            let url = try await model.exporter.makePackage(.init(from: exportFrom, to: exportTo, includeAudio: includeAudio, listeningCopy: listeningCopy, minimal: minimalExport)) { s in
                Task { @MainActor in exportStatus = s }
            }
            shareItems = SharedItems(urls: url.items)
        } catch { exportError = error.localizedDescription }
    }
}
