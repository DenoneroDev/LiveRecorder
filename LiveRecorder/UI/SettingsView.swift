import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("wifiOnly") private var wifiOnly = false
    @AppStorage("retentionHours") private var retentionHours = 24
    @AppStorage("autoStart") private var autoStart = true
    @AppStorage("lowBattery") private var lowBattery = 15
    @AppStorage("driveClientID") private var clientID = ""
    @State private var signingIn = false
    @State private var authError: String?

    var body: some View {
        NavigationStack {
            Form {
                driveSection
                uploadSection
                recordingSection
                permissionsSection
                automationSection
                aboutSection
            }
            .navigationTitle("Einstellungen")
        }
    }

    private var driveSection: some View {
        Section {
            TextField("Client-ID (….apps.googleusercontent.com)", text: $clientID)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .font(.system(.footnote, design: .monospaced))
            if model.driveSignedIn {
                Label("Verbunden", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Button("Abmelden", role: .destructive) { model.auth.signOut(); model.driveSignedIn = false }
            } else {
                Button {
                    Task {
                        signingIn = true; authError = nil
                        Pref.driveClientID = clientID
                        do { try await model.auth.signIn(); model.driveSignedIn = true; model.uploader.enqueueExisting() }
                        catch DriveError.signInCancelled {}
                        catch { authError = error.localizedDescription }
                        signingIn = false
                    }
                } label: { signingIn ? AnyView(ProgressView()) : AnyView(Label("Mit Google anmelden", systemImage: "person.badge.key")) }
                .disabled(clientID.isEmpty)
            }
            if let authError { Text(authError).font(.footnote).foregroundStyle(.red) }
        } header: { Text("Google Drive (Google One)") } footer: {
            Text("Einmalig in der Google Cloud Console: Projekt → Drive API aktivieren → OAuth-Zustimmungsbildschirm auf „In Produktion“ stellen (sonst läuft der Login nach 7 Tagen ab) → Anmeldedaten → OAuth-Client-ID, Typ „iOS“, Bundle-ID dev.denonero.liverecorder.")
        }
    }

    private var uploadSection: some View {
        Section {
            Toggle("Nur über WLAN hochladen", isOn: $wifiOnly)
            Stepper("Lokal behalten: \(retentionHours) Std.", value: $retentionHours, in: 24...168, step: 24)
            LabeledContent("Lokal belegt", value: String(format: "%.1f GB", model.localAudioGB))
            LabeledContent("Wartend", value: "\(model.uploadPending) Dateien")
        } header: { Text("Upload & Speicher") } footer: {
            Text("Standard: Upload auch über Mobilfunk. Verlustfreies Audio sind ca. 4–5 GB pro Tag. Lokale Audiodateien werden erst gelöscht, wenn sie in Drive liegen (Prüfsumme identisch) und älter als die eingestellte Zeit sind.")
        }
    }

    private var recordingSection: some View {
        Section {
            Toggle("Beim Öffnen automatisch fortsetzen", isOn: $autoStart)
            Stepper("Akku-Warnung bei \(lowBattery) %", value: $lowBattery, in: 5...50, step: 5)
            LabeledContent("Format", value: "ALAC verlustfrei")
            LabeledContent("Abtastung", value: "48 kHz · 16 Bit · Mono")
            LabeledContent("Segmentlänge", value: "15 Minuten")
            LabeledContent("Verarbeitung", value: "keine (Rohsignal)")
        } header: { Text("Aufnahme") }
    }

    private var permissionsSection: some View {
        Section("Berechtigungen") {
            LabeledContent("Mikrofon", value: model.micStatus == .granted ? "erlaubt" : (model.micStatus == .denied ? "verweigert" : "offen"))
            LabeledContent("Benachrichtigungen", value: model.notificationStatus == .authorized ? "erlaubt" : (model.notificationStatus == .denied ? "verweigert" : "offen"))
            Button("iOS-Einstellungen öffnen") {
                if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
            }
        }
    }

    private var automationSection: some View {
        Section {
            Text("Nach einem Neustart darf iOS keine App von selbst starten. LiveRecorder warnt dann per Benachrichtigung („Aufnahme läuft NICHT“) – ein Tipp startet die Aufnahme. Zusätzlich kannst du in der Kurzbefehle-App Automationen anlegen, z. B. „Wenn Ladegerät verbunden → LiveRecorder: Aufnahme starten“ (ohne Nachfrage ausführen).")
                .font(.footnote)
        } header: { Text("Autostart nach Neustart") }
    }

    private var aboutSection: some View {
        Section("Info") {
            LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?")
            Text("Rechtlicher Hinweis: Das Aufzeichnen nichtöffentlich gesprochener Worte ohne Einwilligung kann strafbar sein (z. B. § 201 StGB). Bitte vorab rechtlich klären.")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}
