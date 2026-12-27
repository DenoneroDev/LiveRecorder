import Foundation
import CryptoKit

enum Hex {
    static func encode<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        var s = ""
        for b in bytes { s += String(format: "%02x", b) }
        return s
    }

    static func decode(_ string: String) -> Data? {
        let chars = Array(string.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 97...102: return c - 87
            case 65...70: return c - 55
            default: return nil
            }
        }
        var i = 0
        while i < chars.count {
            guard let h = nibble(chars[i]), let l = nibble(chars[i + 1]) else { return nil }
            out.append(h << 4 | l)
            i += 2
        }
        return out
    }
}

func sha256Hex(_ data: Data) -> String { Hex.encode(SHA256.hash(data: data)) }

func streamHash<H: HashFunction>(url: URL, using hasher: H) throws -> String {
    var h = hasher
    let fh = try FileHandle(forReadingFrom: url)
    defer { try? fh.close() }
    while true {
        let chunk: Data = try autoreleasepool { try fh.read(upToCount: 1 << 20) ?? Data() }
        if chunk.isEmpty { break }
        h.update(data: chunk)
    }
    return Hex.encode(h.finalize())
}

func fileSHA256(_ url: URL) throws -> String { try streamHash(url: url, using: SHA256()) }
func fileMD5(_ url: URL) throws -> String { try streamHash(url: url, using: Insecure.MD5()) }

enum ISO {
    private static let lock = NSLock()
    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    static func string(_ d: Date) -> String { lock.lock(); defer { lock.unlock() }; return formatter.string(from: d) }
    static func date(_ s: String) -> Date? { lock.lock(); defer { lock.unlock() }; return formatter.date(from: s) }
}

let genesisHash = String(repeating: "0", count: 64)
