import Foundation
import CryptoKit

// Minimaler OpenTimestamps-Client (Dateiformat v1, Calendar-Protokoll).

enum OTSError: Error, CustomStringConvertible {
    case malformed(String)
    case unsupportedOp(UInt8)
    case network(String)
    var description: String {
        switch self {
        case .malformed(let s): return "OTS-Datei ungültig: \(s)"
        case .unsupportedOp(let t): return "OTS-Operation 0x\(String(t, radix: 16)) nicht unterstützt"
        case .network(let s): return "OTS-Netzwerkfehler: \(s)"
        }
    }
}

struct OTSReader {
    let data: [UInt8]
    var pos = 0
    init(_ d: [UInt8]) { data = d }
    var atEnd: Bool { pos >= data.count }
    mutating func byte() throws -> UInt8 {
        guard pos < data.count else { throw OTSError.malformed("unerwartetes Ende") }
        defer { pos += 1 }
        return data[pos]
    }
    mutating func bytes(_ n: Int) throws -> [UInt8] {
        guard n >= 0, pos + n <= data.count else { throw OTSError.malformed("unerwartetes Ende") }
        defer { pos += n }
        return Array(data[pos..<pos + n])
    }
    mutating func varuint() throws -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while true {
            let b = try byte()
            result |= UInt64(b & 0x7f) << shift
            if b & 0x80 == 0 { break }
            shift += 7
            if shift > 56 { throw OTSError.malformed("varuint zu groß") }
        }
        return result
    }
    mutating func varbytes() throws -> [UInt8] {
        let n = try varuint()
        guard n <= 1 << 20 else { throw OTSError.malformed("Feld zu groß") }
        return try bytes(Int(n))
    }
}

struct OTSWriter {
    var out: [UInt8] = []
    mutating func varuint(_ value: UInt64) {
        var v = value
        while true {
            let b = UInt8(v & 0x7f)
            v >>= 7
            if v != 0 { out.append(b | 0x80) } else { out.append(b); break }
        }
    }
    mutating func varbytes(_ b: [UInt8]) { varuint(UInt64(b.count)); out += b }
}

enum OTSOp: Equatable {
    case sha1, ripemd160, sha256, keccak256
    case append([UInt8]), prepend([UInt8])
    case reverse, hexlify

    static func read(tag: UInt8, _ r: inout OTSReader) throws -> OTSOp {
        switch tag {
        case 0x02: return .sha1
        case 0x03: return .ripemd160
        case 0x08: return .sha256
        case 0x67: return .keccak256
        case 0xf0: return .append(try r.varbytes())
        case 0xf1: return .prepend(try r.varbytes())
        case 0xf2: return .reverse
        case 0xf3: return .hexlify
        default: throw OTSError.unsupportedOp(tag)
        }
    }

    func write(_ w: inout OTSWriter) {
        switch self {
        case .sha1: w.out.append(0x02)
        case .ripemd160: w.out.append(0x03)
        case .sha256: w.out.append(0x08)
        case .keccak256: w.out.append(0x67)
        case .append(let a): w.out.append(0xf0); w.varbytes(a)
        case .prepend(let a): w.out.append(0xf1); w.varbytes(a)
        case .reverse: w.out.append(0xf2)
        case .hexlify: w.out.append(0xf3)
        }
    }

    func apply(_ m: [UInt8]) throws -> [UInt8] {
        switch self {
        case .sha256: return Array(SHA256.hash(data: m))
        case .sha1: return Array(Insecure.SHA1.hash(data: m))
        case .append(let a): return m + a
        case .prepend(let a): return a + m
        case .reverse: return m.reversed()
        case .hexlify: return Array(Hex.encode(m).utf8)
        case .ripemd160: throw OTSError.unsupportedOp(0x03)
        case .keccak256: throw OTSError.unsupportedOp(0x67)
        }
    }
}

enum OTSItem {
    case attestation(tag: [UInt8], payload: [UInt8])
    case op(OTSOp, OTSTimestamp)
}

struct OTSAttestation {
    enum Kind { case pending(uri: String), bitcoin(height: Int), unknown }
    var message: [UInt8]
    var kind: Kind
}

struct OTSTimestamp {
    var items: [OTSItem]

    static let pendingTag: [UInt8] = [0x83, 0xdf, 0xe3, 0x0d, 0x2e, 0xf9, 0x0c, 0x8e]
    static let bitcoinTag: [UInt8] = [0x05, 0x88, 0x96, 0x0d, 0x73, 0xd7, 0x19, 0x01]

    static func parse(_ r: inout OTSReader, depth: Int = 0) throws -> OTSTimestamp {
        guard depth < 512 else { throw OTSError.malformed("zu tief verschachtelt") }
        var items: [OTSItem] = []
        var tag = try r.byte()
        while tag == 0xff {
            items.append(try parseItem(&r, tag: try r.byte(), depth: depth))
            tag = try r.byte()
        }
        items.append(try parseItem(&r, tag: tag, depth: depth))
        return OTSTimestamp(items: items)
    }

    private static func parseItem(_ r: inout OTSReader, tag: UInt8, depth: Int) throws -> OTSItem {
        if tag == 0x00 {
            let t = try r.bytes(8)
            let p = try r.varbytes()
            return .attestation(tag: t, payload: p)
        }
        let op = try OTSOp.read(tag: tag, &r)
        return .op(op, try parse(&r, depth: depth + 1))
    }

    func serialize(_ w: inout OTSWriter) {
        for (i, item) in items.enumerated() {
            if i < items.count - 1 { w.out.append(0xff) }
            switch item {
            case .attestation(let t, let p):
                w.out.append(0x00)
                w.out += t
                w.varbytes(p)
            case .op(let op, let ts):
                op.write(&w)
                ts.serialize(&w)
            }
        }
    }

    func attestations(message: [UInt8]) throws -> [OTSAttestation] {
        var result: [OTSAttestation] = []
        for item in items {
            switch item {
            case .attestation(let tag, let payload):
                if tag == Self.pendingTag {
                    var r = OTSReader(payload)
                    let uri = (try? r.varbytes()).flatMap { String(bytes: $0, encoding: .utf8) } ?? ""
                    result.append(.init(message: message, kind: .pending(uri: uri)))
                } else if tag == Self.bitcoinTag {
                    var r = OTSReader(payload)
                    let h = (try? r.varuint()) ?? 0
                    result.append(.init(message: message, kind: .bitcoin(height: Int(h))))
                } else {
                    result.append(.init(message: message, kind: .unknown))
                }
            case .op(let op, let ts):
                result += try ts.attestations(message: try op.apply(message))
            }
        }
        return result
    }

    /// Ersetzt eine ausstehende Attestierung durch den fertigen Teilbaum.
    func replacingPending(commitment: [UInt8], uri: String, with upgraded: OTSTimestamp, message: [UInt8]) throws -> OTSTimestamp {
        var out: [OTSItem] = []
        for item in items {
            switch item {
            case .attestation(let tag, let payload):
                var replaced = false
                if tag == Self.pendingTag, message == commitment {
                    var r = OTSReader(payload)
                    let u = (try? r.varbytes()).flatMap { String(bytes: $0, encoding: .utf8) } ?? ""
                    if u == uri { out += upgraded.items; replaced = true }
                }
                if !replaced { out.append(item) }
            case .op(let op, let ts):
                let next = try op.apply(message)
                out.append(.op(op, try ts.replacingPending(commitment: commitment, uri: uri, with: upgraded, message: next)))
            }
        }
        return OTSTimestamp(items: out)
    }
}

struct OTSProof {
    static let magic: [UInt8] = [0x00, 0x4f, 0x70, 0x65, 0x6e, 0x54, 0x69, 0x6d, 0x65, 0x73, 0x74, 0x61, 0x6d, 0x70, 0x73,
                                 0x00, 0x00, 0x50, 0x72, 0x6f, 0x6f, 0x66, 0x00, 0xbf, 0x89, 0xe2, 0xe8, 0x84, 0xe8, 0x92, 0x94]
    var digest: [UInt8]
    var root: OTSTimestamp

    func serialized() -> Data {
        var w = OTSWriter()
        w.out += Self.magic
        w.varuint(1)
        w.out.append(0x08)
        w.out += digest
        root.serialize(&w)
        return Data(w.out)
    }

    static func parse(_ data: Data) throws -> OTSProof {
        var r = OTSReader(Array(data))
        guard try r.bytes(magic.count) == magic else { throw OTSError.malformed("Magic stimmt nicht") }
        guard try r.varuint() == 1 else { throw OTSError.malformed("Version") }
        guard try r.byte() == 0x08 else { throw OTSError.malformed("nur SHA-256-Digests unterstützt") }
        let digest = try r.bytes(32)
        let root = try OTSTimestamp.parse(&r)
        return OTSProof(digest: digest, root: root)
    }

    func attestations() throws -> [OTSAttestation] { try root.attestations(message: digest) }
    var pendingURIs: [String] {
        ((try? attestations()) ?? []).compactMap { if case .pending(let u) = $0.kind { return u } else { return nil } }
    }
    var bitcoinHeights: [Int] {
        ((try? attestations()) ?? []).compactMap { if case .bitcoin(let h) = $0.kind { return h } else { return nil } }
    }
}

enum OTSCalendar {
    static let defaults = [
        "https://alice.btc.calendar.opentimestamps.org",
        "https://bob.btc.calendar.opentimestamps.org",
        "https://finney.calendar.eternitywall.com",
    ]

    private static var session: URLSession {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 25
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }

    private static func request(_ url: URL, body: Data?) -> URLRequest {
        var req = URLRequest(url: url)
        req.setValue("application/vnd.opentimestamps.v1", forHTTPHeaderField: "Accept")
        req.setValue("LiveRecorder", forHTTPHeaderField: "User-Agent")
        if let body {
            req.httpMethod = "POST"
            req.httpBody = body
            req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    static func submit(digest: [UInt8], to calendar: String) async throws -> OTSTimestamp {
        guard let url = URL(string: calendar + "/digest") else { throw OTSError.network("URL") }
        let (data, resp) = try await session.data(for: request(url, body: Data(digest)))
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw OTSError.network("\(calendar): HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        var r = OTSReader(Array(data))
        return try OTSTimestamp.parse(&r)
    }

    /// Sendet den Digest an alle Calendars; mindestens einer muss antworten.
    static func stamp(digest: [UInt8], calendars: [String] = defaults) async throws -> (OTSProof, [String]) {
        var items: [OTSItem] = []
        var used: [String] = []
        await withTaskGroup(of: (String, OTSTimestamp?).self) { group in
            for cal in calendars {
                group.addTask { (cal, try? await submit(digest: digest, to: cal)) }
            }
            for await (cal, ts) in group {
                if let ts { items += ts.items; used.append(cal) }
            }
        }
        guard !items.isEmpty else { throw OTSError.network("kein Calendar erreichbar") }
        return (OTSProof(digest: digest, root: OTSTimestamp(items: items)), used.sorted())
    }

    /// Fragt ausstehende Attestierungen erneut ab. Liefert nur dann einen neuen Proof, wenn sich etwas geändert hat.
    static func upgrade(_ proof: OTSProof) async -> OTSProof? {
        guard let atts = try? proof.attestations() else { return nil }
        var current = proof
        var changed = false
        for att in atts {
            guard case .pending(let uri) = att.kind, let url = URL(string: uri + "/timestamp/" + Hex.encode(att.message)) else { continue }
            guard let (data, resp) = try? await session.data(for: request(url, body: nil)),
                  (resp as? HTTPURLResponse)?.statusCode == 200 else { continue }
            var r = OTSReader(Array(data))
            guard let up = try? OTSTimestamp.parse(&r),
                  let newRoot = try? current.root.replacingPending(commitment: att.message, uri: uri, with: up, message: current.digest)
            else { continue }
            current.root = newRoot
            changed = true
        }
        return changed ? current : nil
    }

    /// Prüft eine Bitcoin-Attestierung gegen den Merkle-Root des Blocks (öffentliche Esplora-API).
    static func verifyBitcoin(message: [UInt8], height: Int) async -> Bool {
        guard let hashURL = URL(string: "https://blockstream.info/api/block-height/\(height)"),
              let (hd, _) = try? await session.data(from: hashURL),
              let hash = String(data: hd, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              hash.count == 64,
              let blockURL = URL(string: "https://blockstream.info/api/block/\(hash)"),
              let (bd, _) = try? await session.data(from: blockURL),
              let obj = try? JSONSerialization.jsonObject(with: bd) as? [String: Any],
              let merkle = obj["merkle_root"] as? String,
              let merkleBytes = Hex.decode(merkle)
        else { return false }
        return Array(merkleBytes.reversed()) == message
    }
}
