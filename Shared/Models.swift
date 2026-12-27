import Foundation

enum ChainRecordType: String, Codable { case segment, event }

/// Ein Eintrag der signierten Hash-Kette. Die Manifest-Datei enthält exakt diese Bytes;
/// Signatur und Kettenhash beziehen sich auf die rohen Dateibytes.
struct ChainRecord: Codable, Equatable {
    var version: Int = 1
    var type: ChainRecordType
    var recordId: String
    var sequence: Int
    var prevHash: String
    var startUTC: String
    var endUTC: String
    var event: String?
    var detail: String?
    var audioFile: String?
    var audioSHA256: String?
    var audioBytes: Int?
    var durationSeconds: Double?
    var sampleRate: Int?
    var channels: Int?
    var bitDepth: Int?
    var codec: String?
    var keyFingerprint: String
    var keyType: String
    var device: String
    var os: String
    var appVersion: String
    var bootTimeUTC: String?

    var start: Date { ISO.date(startUTC) ?? .distantPast }
    var end: Date { ISO.date(endUTC) ?? .distantPast }

    static func makeEncoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return e
    }
}

struct PublicKeyFile: Codable {
    var version: Int = 1
    var algorithm: String = "ECDSA-P256-SHA256"
    var keyType: String
    var publicKeyX963Base64: String
    var fingerprintSHA256: String
    var createdUTC: String
}

struct AttestationFile: Codable {
    var version: Int = 1
    var keyId: String
    var clientData: String
    var attestationObjectBase64: String
    var createdUTC: String
}

/// Sidecar zu einer .ots-Datei.
struct TimestampInfo: Codable {
    var version: Int = 1
    var headSequence: Int
    var headHash: String
    var createdUTC: String
    var calendars: [String]
    var upgradedUTC: String?
}

struct Bookmark: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var timeUTC: String
    var note: String
    var time: Date { ISO.date(timeUTC) ?? .distantPast }
}
