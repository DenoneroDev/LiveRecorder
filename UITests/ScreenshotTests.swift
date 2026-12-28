import XCTest

/// Erzeugt die README-Screenshots im Simulator.
/// Ausgabeordner: Umgebungsvariable LR_SHOT_DIR (Standard: /tmp/lr-shots).
final class ScreenshotTests: XCTestCase {
    func testScreenshots() throws {
        let dir = ProcessInfo.processInfo.environment["LR_SHOT_DIR"] ?? "/tmp/lr-shots"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        func shot(_ name: String) {
            try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
        }
        addUIInterruptionMonitor(withDescription: "alerts") { alert in
            for b in ["Erlauben", "Allow", "Beim Verwenden der App erlauben", "OK"] where alert.buttons.matching(identifier: b).count > 0 {
                alert.buttons.matching(identifier: b).firstMatch.tap(); return true
            }
            return false
        }
        let app = XCUIApplication()
        app.launchEnvironment["LR_SEGMENT_SECONDS"] = "20"
        app.launch()
        app.tap()
        let start = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "Aufnahme starten")).firstMatch
        if start.waitForExistence(timeout: 8) { start.tap() }
        app.tap()
        sleep(75)
        app.tap()
        shot("01-aufnahme")
        app.tabBars.buttons["Wiedergabe"].tap(); sleep(2); shot("02-wiedergabe")
        app.tabBars.buttons["Beweis"].tap(); sleep(2); shot("03-beweis")
        app.tabBars.buttons["Einstellungen"].tap(); sleep(2); shot("04-einstellungen")
    }
}
