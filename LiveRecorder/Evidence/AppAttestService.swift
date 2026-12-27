import Foundation
import DeviceCheck
import CryptoKit

/// Apple App Attest: bindet den Signaturschlüssel an eine echte App-Instanz auf echter Apple-Hardware.
/// Das Attestierungsobjekt wird gespeichert und kann später gegen Apples Root-CA geprüft werden.
final class AppAttestService {
    func attestIfNeeded(fingerprint: String) async {
        guard !FileManager.default.fileExists(atPath: Store.attestationFile.path) else { return }
        let svc = DCAppAttestService.shared
        guard svc.isSupported else { return }
        do {
            let keyId = try await svc.generateKey()
            let clientData = "LiveRecorder|signing-key-sha256=\(fingerprint)"
            let hash = Data(SHA256.hash(data: Data(clientData.utf8)))
            let object = try await svc.attestKey(keyId, clientDataHash: hash)
            let file = AttestationFile(keyId: keyId, clientData: clientData,
                                       attestationObjectBase64: object.base64EncodedString(), createdUTC: ISO.string(Date()))
            Store.writeJSON(file, to: Store.attestationFile)
        } catch {
            // Offline oder nicht verfügbar: später erneut versuchen.
        }
    }
}
