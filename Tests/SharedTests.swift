import XCTest
import CryptoKit

final class OTSTests: XCTestCase {
    func testRoundTripAndUpgrade() throws {
        let digest = [UInt8](repeating: 7, count: 32)
        var w = OTSWriter(); w.varbytes(Array("https://cal.example".utf8))
        let pending = OTSItem.attestation(tag: OTSTimestamp.pendingTag, payload: w.out)
        let root = OTSTimestamp(items: [.op(.append([1, 2]), OTSTimestamp(items: [.op(.sha256, OTSTimestamp(items: [pending]))]))])
        let proof = OTSProof(digest: digest, root: root)
        let parsed = try OTSProof.parse(proof.serialized())
        XCTAssertEqual(parsed.pendingURIs, ["https://cal.example"])
        XCTAssertTrue(parsed.bitcoinHeights.isEmpty)

        let atts = try parsed.attestations()
        XCTAssertEqual(atts.count, 1)
        var hw = OTSWriter(); hw.varuint(777_000)
        let upgraded = OTSTimestamp(items: [.attestation(tag: OTSTimestamp.bitcoinTag, payload: hw.out)])
        let newRoot = try parsed.root.replacingPending(commitment: atts[0].message, uri: "https://cal.example", with: upgraded, message: digest)
        let done = try OTSProof.parse(OTSProof(digest: digest, root: newRoot).serialized())
        XCTAssertEqual(done.bitcoinHeights, [777_000])
        XCTAssertTrue(done.pendingURIs.isEmpty)
    }

    func testForkSerialization() throws {
        let a = OTSItem.attestation(tag: OTSTimestamp.bitcoinTag, payload: [0x01])
        let b = OTSItem.op(.sha256, OTSTimestamp(items: [.attestation(tag: OTSTimestamp.bitcoinTag, payload: [0x02])]))
        let proof = OTSProof(digest: [UInt8](repeating: 1, count: 32), root: OTSTimestamp(items: [a, b]))
        let parsed = try OTSProof.parse(proof.serialized())
        XCTAssertEqual(parsed.bitcoinHeights.sorted(), [1, 2])
    }

    func testRejectsGarbage() {
        XCTAssertThrowsError(try OTSProof.parse(Data([1, 2, 3])))
    }
}

final class VerificationTests: XCTestCase {
    var dir: URL!
    let key = P256.Signing.PrivateKey()

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("lrtest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("Recordings/2026-01-01"), withIntermediateDirectories: true)
        let pub = PublicKeyFile(keyType: "software", publicKeyX963Base64: key.publicKey.x963Representation.base64EncodedString(),
                                fingerprintSHA256: sha256Hex(key.publicKey.x963Representation), createdUTC: ISO.string(Date()))
        try JSONEncoder().encode(pub).write(to: dir.appendingPathComponent("publickey.json"))
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    @discardableResult
    private func writeChain(count: Int) throws -> [URL] {
        var prev = genesisHash
        var manifests: [URL] = []
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        for i in 0..<count {
            let id = "rec\(i)"
            let folder = dir.appendingPathComponent("Recordings/2026-01-01")
            let audio = folder.appendingPathComponent(id + ".m4a")
            try Data("audio-\(i)".utf8).write(to: audio)
            var rec = ChainRecord(type: .segment, recordId: id, sequence: i, prevHash: prev,
                                  startUTC: ISO.string(base.addingTimeInterval(Double(i) * 900)),
                                  endUTC: ISO.string(base.addingTimeInterval(Double(i + 1) * 900)),
                                  keyFingerprint: sha256Hex(key.publicKey.x963Representation), keyType: "software",
                                  device: "test", os: "test", appVersion: "1")
            rec.audioFile = id + ".m4a"
            rec.audioSHA256 = try fileSHA256(audio)
            rec.durationSeconds = 900
            let bytes = try ChainRecord.makeEncoder().encode(rec)
            let sig = try key.signature(for: bytes).derRepresentation
            try sig.base64EncodedString().write(to: folder.appendingPathComponent(id + ".sig"), atomically: true, encoding: .utf8)
            let m = folder.appendingPathComponent(id + ".manifest.json")
            try bytes.write(to: m)
            manifests.append(m)
            prev = sha256Hex(bytes)
        }
        return manifests
    }

    func testValidChainPasses() async throws {
        try writeChain(count: 4)
        let r = await VerificationEngine(root: dir, publicKey: nil).run()
        XCTAssertTrue(r.ok, r.textSummary())
        XCTAssertEqual(r.signaturesValid, 4)
        XCTAssertEqual(r.audioVerified, 4)
        XCTAssertEqual(r.chainBreaks, 0)
        XCTAssertTrue(r.gaps.isEmpty)
    }

    func testTamperedAudioDetected() async throws {
        try writeChain(count: 3)
        try Data("evil".utf8).write(to: dir.appendingPathComponent("Recordings/2026-01-01/rec1.m4a"))
        let r = await VerificationEngine(root: dir, publicKey: nil).run()
        XCTAssertFalse(r.ok)
        XCTAssertEqual(r.audioMismatch, 1)
    }

    func testTamperedManifestDetected() async throws {
        let m = try writeChain(count: 3)
        var text = try String(contentsOf: m[1], encoding: .utf8)
        text = text.replacingOccurrences(of: "\"device\" : \"test\"", with: "\"device\" : \"fake\"")
        try text.write(to: m[1], atomically: true, encoding: .utf8)
        let r = await VerificationEngine(root: dir, publicKey: nil).run()
        XCTAssertFalse(r.ok)
        XCTAssertGreaterThan(r.signaturesInvalid, 0)
        XCTAssertGreaterThan(r.chainBreaks, 0)
    }

    func testDeletedRecordDetected() async throws {
        let m = try writeChain(count: 4)
        let base = m[1].deletingPathExtension().deletingPathExtension()
        try FileManager.default.removeItem(at: m[1])
        try? FileManager.default.removeItem(at: base.appendingPathExtension("sig"))
        let r = await VerificationEngine(root: dir, publicKey: nil).run()
        XCTAssertFalse(r.ok)
        XCTAssertGreaterThan(r.chainBreaks, 0)
    }

    func testWrongKeyRejected() async throws {
        try writeChain(count: 2)
        let other = P256.Signing.PrivateKey()
        let r = await VerificationEngine(root: dir, publicKey: other.publicKey).run()
        XCTAssertFalse(r.ok)
        XCTAssertEqual(r.signaturesValid, 0)
    }
}
