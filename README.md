<img src="assets/icon.svg" width="64" height="64" alt="">

# LiveRecorder

iOS-App für verlustfreie Dauer-Aufnahme mit gerichtsfester Beweiskette und automatischem Upload nach Google Drive (Google One).

## Screenshots

<p>
<img src="docs/screenshots/01-aufnahme.png" width="23%" alt="Aufnahme">
<img src="docs/screenshots/02-wiedergabe.png" width="23%" alt="Wiedergabe">
<img src="docs/screenshots/03-beweis.png" width="23%" alt="Beweis">
<img src="docs/screenshots/04-einstellungen.png" width="23%" alt="Einstellungen">
</p>

*Aufnahme · Wiedergabe · Beweis · Einstellungen (iOS-Simulator, mit Testaufnahme).*

## Funktionen

- **Audio:** ALAC (verlustfrei), 48 kHz, 16 Bit, Mono, ohne Sprachverarbeitung (`.measurement`-Modus, kein AGC/Rauschfilter), integriertes Mikrofon fest gewählt. 15-Minuten-Segmente im CAF-Container (nach Absturz rettbar). Ca. 4–5 GB pro Tag.
- **Beweiskette:** pro Segment SHA-256 → Hash-Kette → ECDSA-P-256-Signatur (Secure Enclave, nicht exportierbar) → OpenTimestamps (Bitcoin) für den Kettenkopf alle 6 h → Apple App Attest. Lücken (Anruf, Neustart, Absturz) werden mit Ursache signiert protokolliert.
- **Cloud:** Resumable Upload per Background-URLSession (WLAN und Mobilfunk, „Nur WLAN“ optional). Lokal gelöscht wird erst, wenn Drive dieselbe MD5 meldet und das Segment älter als 24 h ist.
- **Zuverlässigkeit:** Totmannschalter (gestaffelte „Aufnahme läuft NICHT“-Benachrichtigungen, die bei laufender Aufnahme ständig verschoben werden), Wiederaufnahme nach Anruf/Siri/Route-Wechsel, Rettung verwaister Segmente, Hintergrund-Tasks, Live Activity, Kurzbefehle/Action-Button.
- **Wiedergabe:** Tages-Timeline mit Lautstärke-Heatmap, Lücken, Ereignissen und Lesezeichen; Detail-Wellenform zum Scrubben; 0,75–3×; Stille überspringen; Sperrbildschirm-Steuerung; Cloud-Segmente werden geladen und gegen den signierten Hash geprüft.
- **Export:** ZIP mit Audio, Manifesten, Signaturen, Zeitstempeln, öffentlichem Schlüssel, Prüfbericht (PDF/TXT/JSON). Prüfbar mit `lrverify` oder manuell.

## Einrichten

1. `brew install xcodegen`. Das Xcode-Projekt wird nicht eingecheckt, sondern aus `project.yml` erzeugt (nach Schritt 2: `xcodegen generate`, dann `LiveRecorder.xcodeproj` öffnen).
2. `cp Config/Local.xcconfig.example Config/Local.xcconfig` und die eigene **Team-ID** eintragen (die Datei ist git-ignoriert). Danach `xcodegen generate` erneut ausführen. Bundle-ID bei Bedarf ändern (dann auch in der Google-Client-ID).
   Für Aufnahme ohne Ablauf nach 7 Tagen: kostenpflichtiger Developer-Account (App Attest und Time-Sensitive-Benachrichtigungen setzen ihn voraus; sonst die beiden Einträge in `entitlements` entfernen).
3. **Google Drive:** console.cloud.google.com → Projekt → *Google Drive API* aktivieren → OAuth-Zustimmungsbildschirm → **„In Produktion“ veröffentlichen** (im Testmodus läuft der Login nach 7 Tagen ab; `drive.file` ist ein nicht-sensibler Scope, es ist keine Prüfung nötig) → Anmeldedaten → *OAuth-Client-ID*, Typ **iOS**, Bundle-ID eintragen. Die Client-ID in der App unter *Einstellungen* eintragen und anmelden.
4. Auf dem iPhone: Mikrofon und Benachrichtigungen erlauben. Aufnahme starten (Tippen), stoppen durch 1,2 s Gedrückthalten.
5. Autostart nach Neustart: iOS erlaubt das nicht. Die App warnt per Benachrichtigung (Tipp startet sofort). Zusätzlich Kurzbefehle → Automation → *Ladegerät verbunden* → „LiveRecorder: Aufnahme starten“, „Vor Ausführung nicht fragen“.

## Prüfen

Die Screenshots erzeugt `xcodebuild -scheme LiveRecorder -destination 'platform=iOS Simulator,name=iPhone 17' test -only-testing:LiveRecorderUITests` (Ausgabe nach `LR_SHOT_DIR`).

```
xcodebuild -scheme lrverify -destination 'platform=macOS' build   # Mac-Prüftool
lrverify <Export-Ordner> --online                                 # prüft auch Bitcoin-Blöcke
xcodebuild -scheme LiveRecorder -destination 'platform=iOS Simulator,name=iPhone 17' test
```

## Grenzen (iOS)

- Anrufe, Siri, Wecker unterbrechen jede Aufnahme-App; LiveRecorder setzt danach fort und protokolliert die Lücke.
- Manuelles Beenden der App aus dem App-Umschalter oder Neustart stoppt die Aufnahme bis zum nächsten Öffnen.
- Der orange Mikrofon-Punkt ist nicht abschaltbar.
- Technische Integrität ist nicht Zulässigkeit: Das Aufzeichnen nichtöffentlich gesprochener Worte ohne Einwilligung kann strafbar sein (z. B. § 201 StGB). Vorab anwaltlich klären.
