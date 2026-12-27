import SwiftUI

@main
struct LiveRecorderApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(AppModel.shared)
                .tint(Theme.accent)
        }
        .onChange(of: phase) { _, new in
            if new == .active { AppModel.shared.didBecomeActive() }
        }
    }
}
