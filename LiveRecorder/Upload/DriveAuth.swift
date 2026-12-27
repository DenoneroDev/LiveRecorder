import Foundation
import AuthenticationServices
import CryptoKit
import UIKit

enum DriveError: LocalizedError {
    case notSignedIn, noClientID, http(Int, String), invalid(String), signInCancelled
    var errorDescription: String? {
        switch self {
        case .notSignedIn: return "Nicht bei Google Drive angemeldet."
        case .noClientID: return "Google-Client-ID fehlt (Einstellungen)."
        case .http(let c, let m): return "Drive HTTP \(c): \(m)"
        case .invalid(let m): return m
        case .signInCancelled: return "Anmeldung abgebrochen."
        }
    }
}

/// OAuth 2.0 (PKCE) für Google Drive, Scope drive.file. Refresh-Token liegt im Keychain.
final class DriveAuth: NSObject, ASWebAuthenticationPresentationContextProviding {
    private static let refreshAccount = "google-refresh-token"
    private static let scope = "https://www.googleapis.com/auth/drive.file"

    private var accessToken: String?
    private var expiry = Date.distantPast
    private let lock = NSLock()
    private var refreshTask: Task<String, Error>?
    private var webSession: ASWebAuthenticationSession?

    var onSignedOutUnexpectedly: (() -> Void)?

    var isSignedIn: Bool { Keychain.get(account: Self.refreshAccount) != nil }

    private var clientID: String { Pref.driveClientID }
    private var redirectScheme: String {
        "com.googleusercontent.apps." + clientID.replacingOccurrences(of: ".apps.googleusercontent.com", with: "")
    }
    private var redirectURI: String { redirectScheme + ":/oauth2redirect" }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? ASPresentationAnchor()
    }

    @MainActor
    func signIn() async throws {
        guard !clientID.isEmpty else { throw DriveError.noClientID }
        var verifierBytes = [UInt8](repeating: 0, count: 48)
        _ = SecRandomCopyBytes(kSecRandomDefault, verifierBytes.count, &verifierBytes)
        let verifier = Self.base64url(Data(verifierBytes))
        let challenge = Self.base64url(Data(SHA256.hash(data: Data(verifier.utf8))))

        var comps = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        comps.queryItems = [
            .init(name: "client_id", value: clientID),
            .init(name: "redirect_uri", value: redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: Self.scope),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "access_type", value: "offline"),
            .init(name: "prompt", value: "consent"),
        ]
        let callback: URL = try await withCheckedThrowingContinuation { cont in
            let session = ASWebAuthenticationSession(url: comps.url!, callbackURLScheme: redirectScheme) { url, error in
                if let url { cont.resume(returning: url) }
                else if let e = error as? ASWebAuthenticationSessionError, e.code == .canceledLogin { cont.resume(throwing: DriveError.signInCancelled) }
                else { cont.resume(throwing: error ?? DriveError.invalid("Anmeldung fehlgeschlagen")) }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.webSession = session
            session.start()
        }
        guard let code = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "code" })?.value else {
            throw DriveError.invalid("Kein Autorisierungscode erhalten.")
        }
        let json = try await tokenRequest([
            "client_id": clientID, "code": code, "code_verifier": verifier,
            "redirect_uri": redirectURI, "grant_type": "authorization_code",
        ])
        guard let refresh = json["refresh_token"] as? String, let access = json["access_token"] as? String else {
            throw DriveError.invalid("Google lieferte keinen Refresh-Token. Prüfe, ob die Client-ID vom Typ „iOS“ ist.")
        }
        Keychain.set(Data(refresh.utf8), account: Self.refreshAccount)
        store(access: access, expiresIn: json["expires_in"] as? Double ?? 3600)
    }

    func signOut() {
        Keychain.delete(account: Self.refreshAccount)
        lock.lock(); accessToken = nil; expiry = .distantPast; lock.unlock()
    }

    func validAccessToken() async throws -> String {
        lock.lock()
        if let t = accessToken, expiry > Date().addingTimeInterval(120) { lock.unlock(); return t }
        if let task = refreshTask { lock.unlock(); return try await task.value }
        guard let data = Keychain.get(account: Self.refreshAccount), let refresh = String(data: data, encoding: .utf8) else {
            lock.unlock(); throw DriveError.notSignedIn
        }
        let id = clientID
        let task = Task<String, Error> { [weak self] in
            guard let self else { throw DriveError.notSignedIn }
            defer { self.lock.lock(); self.refreshTask = nil; self.lock.unlock() }
            do {
                let json = try await self.tokenRequest(["client_id": id, "refresh_token": refresh, "grant_type": "refresh_token"])
                guard let access = json["access_token"] as? String else { throw DriveError.invalid("Kein Access-Token") }
                self.store(access: access, expiresIn: json["expires_in"] as? Double ?? 3600)
                return access
            } catch DriveError.http(let code, let msg) where code == 400 && msg.contains("invalid_grant") {
                self.signOut()
                DispatchQueue.main.async { self.onSignedOutUnexpectedly?() }
                throw DriveError.notSignedIn
            }
        }
        refreshTask = task
        lock.unlock()
        return try await task.value
    }

    private func store(access: String, expiresIn: Double) {
        lock.lock(); accessToken = access; expiry = Date().addingTimeInterval(expiresIn); lock.unlock()
    }

    private func tokenRequest(_ params: [String: String]) async throws -> [String: Any] {
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        req.httpBody = params.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&").data(using: .utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw DriveError.http(code, String(data: data, encoding: .utf8) ?? "") }
        return (try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    private static func base64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
