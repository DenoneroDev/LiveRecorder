import Foundation
import CryptoKit
import Security

/// Signaturschlüssel im Secure Enclave (nicht exportierbar). Auf dem Simulator Software-Fallback.
final class SigningKeyStore {
    enum KeyType: String { case secureEnclave = "secure-enclave", software = "software" }

    private enum Backend {
        case enclave(SecureEnclave.P256.Signing.PrivateKey)
        case software(P256.Signing.PrivateKey)
    }

    private let backend: Backend
    let keyType: KeyType
    let publicKey: P256.Signing.PublicKey
    var fingerprint: String { sha256Hex(publicKey.x963Representation) }

    private static let seAccount = "signing-key-se-v1"
    private static let swAccount = "signing-key-sw-v1"

    /// Schlüssel-Blob in Keychain und (als Rückfall) in einer Datei ablegen. Der SE-Blob ist nur auf diesem Gerät nutzbar.
    private static func save(_ data: Data, account: String) {
        Keychain.set(data, account: account)
        try? data.write(to: Store.support.appendingPathComponent(account + ".bin"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private static func load(account: String) -> Data? {
        Keychain.get(account: account) ?? (try? Data(contentsOf: Store.support.appendingPathComponent(account + ".bin")))
    }

    init() throws {
        if let data = Self.load(account: Self.seAccount), SecureEnclave.isAvailable,
           let key = try? SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: data) {
            backend = .enclave(key); keyType = .secureEnclave; publicKey = key.publicKey
        } else if let data = Self.load(account: Self.swAccount), let key = try? P256.Signing.PrivateKey(rawRepresentation: data) {
            backend = .software(key); keyType = .software; publicKey = key.publicKey
        } else if SecureEnclave.isAvailable {
            var err: Unmanaged<CFError>?
            guard let ac = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, &err) else {
                throw err!.takeRetainedValue() as Error
            }
            let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: ac)
            Self.save(key.dataRepresentation, account: Self.seAccount)
            backend = .enclave(key); keyType = .secureEnclave; publicKey = key.publicKey
        } else {
            let key = P256.Signing.PrivateKey()
            Self.save(key.rawRepresentation, account: Self.swAccount)
            backend = .software(key); keyType = .software; publicKey = key.publicKey
        }
    }

    /// DER-kodierte ECDSA-Signatur über SHA-256(data).
    func sign(_ data: Data) throws -> Data {
        switch backend {
        case .enclave(let k): return try k.signature(for: data).derRepresentation
        case .software(let k): return try k.signature(for: data).derRepresentation
        }
    }

    func publicKeyFile() -> PublicKeyFile {
        PublicKeyFile(keyType: keyType.rawValue,
                      publicKeyX963Base64: publicKey.x963Representation.base64EncodedString(),
                      fingerprintSHA256: fingerprint,
                      createdUTC: ISO.string(Date()))
    }
}
