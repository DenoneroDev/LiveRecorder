import SwiftUI

struct HomeView: View {
    @Environment(AppModel.self) private var model
    @State private var holdProgress: CGFloat = 0
    @State private var holding = false
    @State private var bookmarkFlash = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    ForEach(model.warnings) { WarningBanner(warning: $0) }
                    hero
                    if let e = model.startError { Text(e).font(.footnote).foregroundStyle(.red) }
                    HStack(spacing: 12) {
                        cloudCard
                        evidenceCard
                    }
                    deviceCard
                }
                .padding()
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("LiveRecorder")
        }
    }

    // MARK: Hero

    private var hero: some View {
        VStack(spacing: 18) {
            ZStack {
                if model.isRecording { PulseRing() }
                Circle()
                    .fill(model.isRecording ? Theme.accent : Color(.systemGray4))
                    .frame(width: 148, height: 148)
                    .shadow(color: (model.isRecording ? Theme.accent : .black).opacity(0.3), radius: 18)
                if model.isRecording {
                    Circle().trim(from: 0, to: holdProgress)
                        .stroke(.white, style: StrokeStyle(lineWidth: 6, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: 164, height: 164)
                }
                Image(systemName: model.isRecording ? "stop.fill" : "mic.fill")
                    .font(.system(size: 52, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .frame(height: 190)
            .contentShape(Circle())
            .onTapGesture { if !model.isRecording { Task { await model.startRecording() } } }
            .onLongPressGesture(minimumDuration: 1.2, maximumDistance: 40, perform: {
                if model.isRecording { UINotificationFeedbackGenerator().notificationOccurred(.success); model.stopRecording() }
            }, onPressingChanged: { pressing in
                guard model.isRecording else { return }
                holding = pressing
                withAnimation(pressing ? .linear(duration: 1.2) : .easeOut(duration: 0.2)) { holdProgress = pressing ? 1 : 0 }
            })
            .accessibilityLabel(model.isRecording ? "Aufnahme stoppen (gedrückt halten)" : "Aufnahme starten")

            if model.isRecording {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(formatDuration(ctx.date.timeIntervalSince(model.recordingSince ?? ctx.date)))
                        .font(.system(size: 40, weight: .light, design: .rounded).monospacedDigit())
                }
                LevelMeter()
                Text("Zum Stoppen gedrückt halten").font(.footnote).foregroundStyle(.secondary)
                Button {
                    model.addBookmark()
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    bookmarkFlash = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { bookmarkFlash = false }
                } label: {
                    Label(bookmarkFlash ? "Gesetzt" : "Lesezeichen", systemImage: bookmarkFlash ? "checkmark" : "bookmark.fill")
                        .frame(maxWidth: 220)
                }
                .buttonStyle(.borderedProminent)
                .tint(.gray)
            } else {
                Text(Pref.wantsRecording ? "Aufnahme läuft nicht – tippen zum Starten" : "Tippen, um die Dauer-Aufnahme zu starten")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    // MARK: Karten

    private var cloudCard: some View {
        Card(title: "Cloud", symbol: "icloud.fill") {
            if !model.driveSignedIn {
                Text("Nicht verbunden").font(.headline).foregroundStyle(Theme.warn)
            } else if model.uploadPending == 0 {
                Label("Alles gesichert", systemImage: "checkmark.circle.fill").font(.headline).foregroundStyle(Theme.good)
            } else {
                Text("\(model.uploadPending) Dateien warten").font(.headline)
            }
            if let last = model.lastUpload {
                Text("Zuletzt: " + last.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var evidenceCard: some View {
        Card(title: "Beweis", symbol: "checkmark.seal.fill") {
            Text("Eintrag #\(max(0, model.chainSequence))").font(.headline.monospacedDigit())
            Text(model.keyType == "secure-enclave" ? "Secure Enclave" : "Software-Schlüssel").font(.caption).foregroundStyle(.secondary)
            Text(model.otsSummary.confirmed > 0 ? "Bitcoin-Zeitstempel ✓ \(model.otsSummary.confirmed)" : (model.otsSummary.total > 0 ? "Zeitstempel ausstehend" : "Noch kein Zeitstempel"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var deviceCard: some View {
        Card(title: "Gerät", symbol: "iphone") {
            HStack {
                statItem("Akku", model.batteryLevel >= 0 ? "\(model.batteryLevel) %" + (model.charging ? " ⚡︎" : "") : "–")
                Divider()
                statItem("Frei", String(format: "%.0f GB", model.freeDiskGB))
                Divider()
                statItem("Lokal", String(format: "%.1f GB", model.localAudioGB))
            }
            if model.lowPower {
                Text("Stromsparmodus aktiv – Uploads können verzögert sein.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func statItem(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.headline.monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct WarningBanner: View {
    let warning: AppWarning
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: warning.level == .critical ? "exclamationmark.octagon.fill" : (warning.level == .warning ? "exclamationmark.triangle.fill" : "info.circle.fill"))
            Text(warning.text).font(.subheadline)
            Spacer(minLength: 0)
        }
        .padding(12)
        .foregroundStyle(warning.level == .critical ? Color.white : Color.primary)
        .background(warning.level == .critical ? Color.red : (warning.level == .warning ? Color.orange.opacity(0.25) : Color.blue.opacity(0.15)),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct PulseRing: View {
    @State private var animate = false
    var body: some View {
        Circle()
            .stroke(Theme.accent.opacity(0.5), lineWidth: 3)
            .frame(width: 150, height: 150)
            .scaleEffect(animate ? 1.35 : 1)
            .opacity(animate ? 0 : 0.8)
            .onAppear { withAnimation(.easeOut(duration: 1.8).repeatForever(autoreverses: false)) { animate = true } }
    }
}

struct LevelMeter: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let frac = CGFloat(max(0, min(1, (model.level + 60) / 60)))
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color(.systemGray5))
                Capsule()
                    .fill(LinearGradient(colors: [.green, .yellow, .red], startPoint: .leading, endPoint: .trailing))
                    .frame(width: geo.size.width * frac)
                    .animation(.linear(duration: 0.12), value: frac)
            }
        }
        .frame(height: 10)
        .padding(.horizontal, 40)
    }
}
