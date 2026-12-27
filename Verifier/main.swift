import Foundation

// lrverify <Ordner> [--online] [--json]
// Prüft ein LiveRecorder-Exportpaket (Signaturen, Hash-Kette, Audio-Hashes, Zeitstempel).

let args = Array(CommandLine.arguments.dropFirst())
let flags = Set(args.filter { $0.hasPrefix("--") })
guard let path = args.first(where: { !$0.hasPrefix("--") }) else {
    FileHandle.standardError.write(Data("Verwendung: lrverify <Ordner> [--online] [--json]\n  --online  Bitcoin-Attestierungen gegen blockstream.info prüfen\n".utf8))
    exit(64)
}

let engine = VerificationEngine(root: URL(fileURLWithPath: path), publicKey: nil, online: flags.contains("--online"))
let sem = DispatchSemaphore(value: 0)
var exitCode: Int32 = 0
Task {
    let report = await engine.run { p in
        if !flags.contains("--json") { FileHandle.standardError.write(Data(String(format: "\r%.0f %%", p * 100).utf8)) }
    }
    if flags.contains("--json") {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: (try? enc.encode(report)) ?? Data(), as: UTF8.self))
    } else {
        FileHandle.standardError.write(Data("\r        \r".utf8))
        print(report.textSummary())
    }
    exitCode = report.ok ? 0 : 1
    sem.signal()
}
sem.wait()
exit(exitCode)
