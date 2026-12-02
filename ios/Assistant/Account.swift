import Foundation
import Security
import CryptoKit

enum Keychain {
    private static let service = Bundle.main.bundleIdentifier ?? "assistant"

    static func get(_ key: String) -> Data? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: key, kSecReturnData as String: true]
        var item: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess ? item as? Data : nil
    }

    static func set(_ key: String, _ data: Data) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: key]
        if SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(item as CFDictionary, nil)
        }
    }

    static func delete(_ key: String) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: key]
        SecItemDelete(query as CFDictionary)
    }
}

enum Relay {
    // Keep live event reads near the database; HTTP fallback uses automatic routing.
    static let region = "us-east-1"
    static let url = URL(string: Bundle.main.object(forInfoDictionaryKey: "AssistantServerURL") as? String
                         ?? "https://koauvyfxewczcajnlrfp.supabase.co")!
    static let key = Bundle.main.object(forInfoDictionaryKey: "AssistantPublicKey") as? String
        ?? "sb_publishable_Xdsr05lmo4XjfYRiT3qnBQ_r0CGUqiI"
    static let googleSignIn = Bundle.main.object(forInfoDictionaryKey: "AssistantSignInProvider") as? String == "google"
}

struct AccountError: LocalizedError {
    let errorDescription: String?
    let invalidatesSession: Bool
    init(_ text: String, invalidatesSession: Bool = false) {
        errorDescription = text
        self.invalidatesSession = invalidatesSession
    }

    init(status: Int, body: [String: Any]) {
        let code = body["error_code"] as? String ?? body["error"] as? String ?? ""
        let revoked = ["refresh_token_not_found", "refresh_token_already_used", "session_expired",
                       "session_not_found", "user_not_found", "user_banned", "invalid_grant"]
        let message = body["msg"] as? String ?? body["error_description"] as? String ?? body["message"] as? String
        if status == 402 {
            self.init("Bunny Man’s server has reached its service limit. Access needs to be restored before you can connect. Signing in again won’t resolve this.")
        } else {
            self.init(message ?? "Sign-in is temporarily unavailable (\(status)). Try again shortly.",
                      invalidatesSession: [400, 401, 403].contains(status) && revoked.contains(code))
        }
    }
}

/// The signed-in owner on this phone. The session and PKCE verifier live in the Keychain.
@MainActor final class Account: ObservableObject {
    static let shared = Account()

    @Published private(set) var signedIn: Bool
    @Published var problem = ""
    let deviceID: String
    private var session: Session? {
        didSet {
            if let session, let data = try? JSONEncoder().encode(session) { Keychain.set("session", data) } else { Keychain.delete("session") }
            signedIn = session != nil
        }
    }
    private struct Session: Codable {
        var accessToken, refreshToken: String
        var expiresAt: Date
        var serverURL: String?
    }

    private init() {
        if let stored = Keychain.get("device"), let id = String(data: stored, encoding: .utf8) {
            deviceID = id
        } else {
            deviceID = UUID().uuidString.lowercased()
            Keychain.set("device", Data(deviceID.utf8))
        }
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["ASSISTANT_VOICE_TEST"] == "1" {
            let fixture = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("replay-session.json")
            if let data = try? Data(contentsOf: fixture), (try? JSONDecoder().decode(Session.self, from: data)) != nil {
                Keychain.set("session", data)
                try? FileManager.default.removeItem(at: fixture)
            }
        }
        #endif
        session = Keychain.get("session").flatMap { try? JSONDecoder().decode(Session.self, from: $0) }
        signedIn = session != nil
    }

    var registered: Bool {
        get { UserDefaults.standard.bool(forKey: "registered:" + deviceID) }
        set { UserDefaults.standard.set(newValue, forKey: "registered:" + deviceID) }
    }

    /// Where the link in the sign-in email brings the phone back. The Auth project allowlists it.
    static let callback = "personal-assistant://auth/callback"

    /// Kept in the Keychain because the link is usually tapped after the app has been closed.
    private var verifier: String? {
        get { Keychain.get("verifier").flatMap { String(data: $0, encoding: .utf8) } }
        set { if let newValue { Keychain.set("verifier", Data(newValue.utf8)) } else { Keychain.delete("verifier") } }
    }

    func requestLink(email: String) async throws {
        let challenge = try newChallenge()
        let redirect = Self.callback.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? Self.callback
        _ = try await auth("otp?redirect_to=" + redirect,
                           ["email": email, "create_user": false, "code_challenge": challenge, "code_challenge_method": "s256"])
    }

    private func newChallenge() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 48)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw AccountError("Couldn’t start sign-in.") }
        let verifier = base64url(Data(bytes))
        let challenge = base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
        self.verifier = verifier
        return challenge
    }

    func signInWithGoogle() async throws {
        var url = URLComponents(url: Relay.url.appendingPathComponent("auth/v1/authorize"), resolvingAgainstBaseURL: false)!
        url.queryItems = [URLQueryItem(name: "provider", value: "google"),
                          URLQueryItem(name: "redirect_to", value: Self.callback),
                          URLQueryItem(name: "code_challenge", value: try newChallenge()),
                          URLQueryItem(name: "code_challenge_method", value: "s256")]
        let callback = try await WebAuth.shared.run(url.url!)
        await open(callback)
        if !problem.isEmpty { throw AccountError(problem) }
    }

    /// The link lands here, on a running app or one launched by it. The code is exchanged with Auth; the link alone proves nothing.
    func open(_ url: URL) async {
        guard url.scheme == "personal-assistant", url.host == "auth" else { return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let description = items.first(where: { $0.name == "error_description" })?.value {
            problem = description.replacingOccurrences(of: "+", with: " "); return
        }
        guard let code = items.first(where: { $0.name == "code" })?.value else { problem = "The link didn’t carry a sign-in code."; return }
        guard let verifier else { problem = "Ask for a new link from this phone."; return }
        do {
            session = try parse(await auth("token?grant_type=pkce", ["auth_code": code, "code_verifier": verifier]))
            self.verifier = nil
            problem = ""
        } catch {
            problem = error.localizedDescription
        }
    }

    private func base64url(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private var refresh: (token: String, task: Task<String, Error>)?

    /// The phone and watch can wake at the same time. Rotate a refresh token once.
    func accessToken() async throws -> String {
        guard let current = session else { throw AccountError("Sign in to continue.") }
        if current.serverURL == Relay.url.absoluteString && current.expiresAt.timeIntervalSinceNow > 60 { return current.accessToken }
        let token = current.refreshToken
        if let refresh, refresh.token == token { return try await refresh.task.value }
        let task = Task {
            do {
                let updated = try parse(await auth("token?grant_type=refresh_token", ["refresh_token": token]))
                guard session?.refreshToken == token else { throw AccountError("The signed-in account changed.") }
                session = updated
                return updated.accessToken
            } catch let error as AccountError where error.invalidatesSession {
                if session?.refreshToken == token { session = nil }
                throw AccountError("Sign in again to continue.")
            }
        }
        refresh = (token, task)
        defer { if refresh?.token == token { refresh = nil } }
        return try await task.value
    }

    // Used only to partition the local display cache, never for authorization.
    var cacheID: String? {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--sample") {
            return ProcessInfo.processInfo.arguments.contains("--cache-check") ? "00000000-0000-0000-0000-000000000001" : nil
        }
        #endif
        guard let token = session?.accessToken else { return nil }
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var encoded = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
        guard let data = Data(base64Encoded: encoded), let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let subject = claims["sub"] as? String, let id = UUID(uuidString: subject) else { return nil }
        return id.uuidString
    }
    func signOut() {
        if let id = cacheID { ChatCache(account: id).clear() }
        session = nil
    }

    private func parse(_ json: [String: Any]) throws -> Session {
        guard let access = json["access_token"] as? String, let refresh = json["refresh_token"] as? String else {
            throw AccountError("The sign-in reply was incomplete.")
        }
        let expires = (json["expires_in"] as? NSNumber)?.doubleValue ?? 3600
        return Session(accessToken: access, refreshToken: refresh, expiresAt: Date().addingTimeInterval(expires),
                       serverURL: Relay.url.absoluteString)
    }

    private func auth(_ path: String, _ body: [String: Any]) async throws -> [String: Any] {
        guard let url = URL(string: Relay.url.absoluteString + "/auth/v1/" + path) else { throw AccountError("Bad sign-in address.") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue(Relay.key, forHTTPHeaderField: "apikey")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw AccountError(status: status, body: json)
        }
        return json
    }
}
