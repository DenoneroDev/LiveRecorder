import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var tab = 0

    var body: some View {
        TabView(selection: $tab) {
            HomeView().tabItem { Label("Aufnahme", systemImage: "waveform.circle.fill") }.tag(0)
            PlaybackView().tabItem { Label("Wiedergabe", systemImage: "play.circle.fill") }.tag(1)
            EvidenceView().tabItem { Label("Beweis", systemImage: "checkmark.seal.fill") }.tag(2)
            SettingsView().tabItem { Label("Einstellungen", systemImage: "gearshape.fill") }.tag(3)
        }
    }
}
