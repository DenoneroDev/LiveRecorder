import AppIntents

struct StartRecordingIntent: AppIntent {
    static let title: LocalizedStringResource = "Aufnahme starten"
    static let description = IntentDescription("Startet die Dauer-Aufnahme.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        await AppModel.shared.startRecording(reason: "shortcut")
        return .result()
    }
}

struct StopRecordingIntent: AppIntent {
    static let title: LocalizedStringResource = "Aufnahme stoppen"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        AppModel.shared.stopRecording(reason: "shortcut")
        return .result()
    }
}

struct AddBookmarkIntent: AppIntent {
    static let title: LocalizedStringResource = "Lesezeichen setzen"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        AppModel.shared.addBookmark()
        return .result()
    }
}

struct LiveRecorderShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartRecordingIntent(), phrases: ["Starte \(.applicationName)", "\(.applicationName) Aufnahme starten"],
                    shortTitle: "Aufnahme starten", systemImageName: "record.circle")
        AppShortcut(intent: StopRecordingIntent(), phrases: ["Stoppe \(.applicationName)"],
                    shortTitle: "Aufnahme stoppen", systemImageName: "stop.circle")
        AppShortcut(intent: AddBookmarkIntent(), phrases: ["Lesezeichen in \(.applicationName)"],
                    shortTitle: "Lesezeichen", systemImageName: "bookmark")
    }
}
