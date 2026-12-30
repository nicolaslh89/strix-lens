import AuthenticationServices
import CryptoKit
import Foundation
import Network
import Security
import UIKit

// MARK: - Dot with the person's own ChatGPT plan ("Sign in with ChatGPT")
//
// Follows developers.openai.com/siwc/token-sharing-open-source: a public client with PKCE that
// registers on first sign-in and gets the answer on a 127.0.0.1 callback. There is no client
// secret, Strix never sees the password, and the tokens stay in this iPhone's Keychain.

enum ChatGPTPlanError: LocalizedError {
    case cancelled, noPlan, signInAgain, limitReached
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: return String(localized: "No terminaste de entrar en ChatGPT.")
        case .noPlan: return String(localized: "Tu cuenta no dio permiso para usar el plan. Hace falta ChatGPT Plus o Pro.")
        case .signInAgain: return String(localized: "Vuelve a entrar en ChatGPT desde Ajustes.")
        case .limitReached: return String(localized: "Llegaste al límite de tu plan de ChatGPT. Revísalo en los ajustes de ChatGPT.")
        case .failed(let detail): return "ChatGPT: \(detail.prefix(120))"
        }
    }
}

@MainActor
final class ChatGPTAccount: NSObject, ObservableObject {
    static let shared = ChatGPTAccount()

    /// OpenAI opens this sign-in to open-source apps. Strix qualifies while its source is
    /// public; set this to false in a closed build.
    static let available = true

    static let usagePage = URL(string: "https://chatgpt.com/settings/usage")!

    @Published private(set) var connected = false
    @Published private(set) var email = ""
    @Published private(set) var busy = false

    /// What one sign-in leaves behind. After signing out, only the registration is kept.
    private struct Record: Codable {
        var clientID: String
        var subject: String
        var email = ""
        var accessToken = ""
        var refreshToken = ""
        var expires = Date.distantPast
        var signedIn: Bool { !refreshToken.isEmpty }
    }

    private static let issuer = "https://auth.openai.com"
    private static let authorizeURL = URL(string: "https://auth.openai.com/api/accounts/authorize")!
    private static let tokenURL = URL(string: "https://auth.openai.com/api/accounts/oauth/token")!
    private static let revokeURL = URL(string: "https://auth.openai.com/api/accounts/oauth/revoke")!
    private static let keysURL = URL(string: "https://auth.openai.com/.well-known/jwks.json")!
    private static let resource = "https://api.openai.com/v1"
    private static let planScope = "chatgpt.tokens.use.direct"
    private static let callbackPath = "/auth/callback"

    private let store = KeychainItem(service: "strix.chatgpt", account: "session")
    private let hostStore = KeychainItem(service: "strix.chatgpt", account: "host")
    private var record: Record?
    private var refreshing: Task<String, Error>?
    private var webSession: ASWebAuthenticationSession?

    private override init() {
        super.init()
        if let data = store.load().data(using: .utf8) { record = try? JSONDecoder().decode(Record.self, from: data) }
        publish()
    }

    private func save(_ new: Record) {
        record = new
        if let data = try? JSONEncoder().encode(new), let text = String(data: data, encoding: .utf8) { store.save(text) }
        publish()
    }

    private func publish() {
        connected = Self.available && record?.signedIn == true
        email = record?.email ?? ""
    }

    /// A stable name for this install, needed to register.
    private var hostID: String {
        let saved = hostStore.load()
        if !saved.isEmpty { return saved }
        let new = "strix-" + UUID().uuidString.lowercased()
        hostStore.save(new)
        return new
    }

    // MARK: Sign in

    func signIn() async throws {
        guard Self.available, !busy else { return }
        busy = true
        defer { busy = false; webSession = nil }

        let state = try Self.random(), nonce = try Self.random(), verifier = try Self.random()
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let known = record?.clientID

        let server = LoopbackServer(path: Self.callbackPath, state: state, returnTo: "claudevision://chatgpt")
        let port = try await server.start(ports: [1455, 1457, 1461])
        defer { server.stop() }
        let redirect = "http://127.0.0.1:\(port)\(Self.callbackPath)"

        var query = [
            "client_id": known ?? "dynamic_agent_client",
            "ext_agent_host_id": hostID,
            "response_type": "code",
            "redirect_uri": redirect,
            "scope": "openid profile email offline_access resource.invoke \(Self.planScope)",
            "resource": Self.resource,
            "state": state,
            "nonce": nonce,
            "code_challenge_method": "S256",
            "code_challenge": challenge,
        ]
        if known == nil { query["agent_name_hint"] = "Strix" }
        let page = URL(string: Self.authorizeURL.absoluteString + "?" + Self.form(query))!

        // Whichever comes first: the answer on 127.0.0.1, or the person closing the page.
        let answer = try await withCheckedThrowingContinuation { (done: CheckedContinuation<[String: String], Error>) in
            var pending: CheckedContinuation<[String: String], Error>? = done
            let finish: (Result<[String: String], Error>) -> Void = { result in
                pending?.resume(with: result)
                pending = nil
            }
            server.onAnswer = { finish(.success($0)) }
            let session = ASWebAuthenticationSession(url: page, callbackURLScheme: "claudevision") { _, error in
                guard error != nil else { return }
                DispatchQueue.main.async { finish(.failure(ChatGPTPlanError.cancelled)) }
            }
            session.presentationContextProvider = self
            webSession = session
            if !session.start() { finish(.failure(ChatGPTPlanError.failed(String(localized: "no se abrió la página")))) }
        }

        if let error = answer["error"] {
            throw error == "access_denied" ? ChatGPTPlanError.cancelled : ChatGPTPlanError.failed(error)
        }
        guard let code = answer["code"], !code.isEmpty else { throw ChatGPTPlanError.failed(String(localized: "sin código")) }
        let issued = answer["client_id"]
        if let known, let issued, issued != known { throw ChatGPTPlanError.failed("client_id") }
        guard let clientID = known ?? issued, clientID != "dynamic_agent_client" else {
            throw ChatGPTPlanError.failed(String(localized: "registro incompleto"))
        }

        let (status, json) = try await Self.post(Self.tokenURL, [
            "grant_type": "authorization_code",
            "client_id": clientID,
            "code": code,
            "code_verifier": verifier,
            "redirect_uri": redirect,
            "resource": Self.resource,
        ])
        guard status == 200, let idToken = json["id_token"] as? String,
              let access = json["access_token"] as? String, let refresh = json["refresh_token"] as? String else {
            throw ChatGPTPlanError.failed(json["error"] as? String ?? "\(status)")
        }
        let claims = try await Self.verify(idToken, audience: clientID, nonce: nonce)
        guard let subject = claims["sub"] as? String else { throw ChatGPTPlanError.failed("sub") }
        let scopes = (json["scope"] as? String ?? "").split(separator: " ").map(String.init)
        guard scopes.contains(Self.planScope) else { throw ChatGPTPlanError.noPlan }

        save(Record(clientID: clientID, subject: subject, email: claims["email"] as? String ?? "",
                    accessToken: access, refreshToken: refresh, expires: Self.expiry(json)))
    }

    /// Signs out here and tells OpenAI. Returns false if OpenAI couldn't confirm it.
    func signOut() async -> Bool {
        guard var old = record else { return true }
        let token = old.refreshToken
        old.accessToken = ""; old.refreshToken = ""; old.email = ""; old.expires = .distantPast
        refreshing?.cancel()
        refreshing = nil
        save(old)
        guard !token.isEmpty else { return true }
        let result = try? await Self.post(Self.revokeURL, [
            "token": token, "token_type_hint": "refresh_token", "client_id": old.clientID,
        ])
        return result?.0 == 200
    }

    // MARK: Tokens

    /// A token that works now, renewed when it's about to expire. One renewal at a time,
    /// because each one replaces the refresh token.
    func accessToken() async throws -> String {
        guard let current = record, current.signedIn else { throw ChatGPTPlanError.signInAgain }
        if current.expires > Date().addingTimeInterval(120) { return current.accessToken }
        if let refreshing { return try await refreshing.value }
        let task = Task { try await self.renew(current) }
        refreshing = task
        defer { refreshing = nil }
        return try await task.value
    }

    private func renew(_ old: Record) async throws -> String {
        let (status, json) = try await Self.post(Self.tokenURL, [
            "grant_type": "refresh_token",
            "client_id": old.clientID,
            "refresh_token": old.refreshToken,
            "resource": Self.resource,
        ])
        // Signed out while waiting: don't bring the session back.
        guard record?.refreshToken == old.refreshToken else { throw ChatGPTPlanError.signInAgain }
        guard status == 200, let access = json["access_token"] as? String else {
            let code = json["error"] as? String ?? ((json["error"] as? [String: Any])?["code"] as? String) ?? ""
            let ended = ["invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired",
                         "refresh_token_invalidated", "refresh_token_reused"]
            guard ended.contains(code) else { throw ChatGPTPlanError.failed(code.isEmpty ? "\(status)" : code) }
            var gone = old
            gone.accessToken = ""; gone.refreshToken = ""; gone.expires = .distantPast
            save(gone)
            throw ChatGPTPlanError.signInAgain
        }
        var new = old
        new.accessToken = access
        new.refreshToken = json["refresh_token"] as? String ?? old.refreshToken
        new.expires = Self.expiry(json)
        save(new)
        return access
    }

    private static func expiry(_ json: [String: Any]) -> Date {
        Date().addingTimeInterval((json["expires_in"] as? NSNumber)?.doubleValue ?? 3600)
    }

    // MARK: Checking who signed in

    /// Checks the ID token's signature, issuer, audience, expiry and nonce, and returns its claims.
    private static func verify(_ token: String, audience: String, nonce: String) async throws -> [String: Any] {
        let bad = ChatGPTPlanError.failed(String(localized: "identidad no válida"))
        let parts = token.split(separator: ".").map(String.init)
        guard parts.count == 3,
              let header = json(Data(base64URL: parts[0])), let claims = json(Data(base64URL: parts[1])),
              let signature = Data(base64URL: parts[2]),
              header["alg"] as? String == "RS256", let kid = header["kid"] as? String else { throw bad }

        let (data, _) = try await URLSession.shared.data(from: keysURL)
        let keys = json(data)?["keys"] as? [[String: Any]] ?? []
        guard let jwk = keys.first(where: { $0["kid"] as? String == kid }),
              let n = (jwk["n"] as? String).flatMap({ Data(base64URL: $0) }),
              let e = (jwk["e"] as? String).flatMap({ Data(base64URL: $0) }),
              let key = SecKeyCreateWithData(rsaKey(n, e) as CFData, [
                  kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic,
              ] as CFDictionary, nil),
              SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256,
                                    Data("\(parts[0]).\(parts[1])".utf8) as CFData, signature as CFData, nil)
        else { throw bad }

        let audiences = claims["aud"] as? [String] ?? [claims["aud"] as? String ?? ""]
        let expires = (claims["exp"] as? NSNumber)?.doubleValue ?? 0
        guard claims["iss"] as? String == issuer, audiences.contains(audience), claims["nonce"] as? String == nonce,
              expires > Date().timeIntervalSince1970 - 60 else { throw bad }
        return claims
    }

    /// The key's two numbers in the DER form Security expects (PKCS#1 RSAPublicKey).
    private static func rsaKey(_ n: Data, _ e: Data) -> Data {
        func length(_ count: Int) -> [UInt8] {
            if count < 128 { return [UInt8(count)] }
            var bytes = [UInt8](), rest = count
            while rest > 0 { bytes.insert(UInt8(rest & 0xff), at: 0); rest >>= 8 }
            return [0x80 | UInt8(bytes.count)] + bytes
        }
        func integer(_ value: Data) -> [UInt8] {
            var bytes = Array(value.drop(while: { $0 == 0 }))
            if (bytes.first ?? 0) >= 0x80 || bytes.isEmpty { bytes.insert(0, at: 0) }
            return [0x02] + length(bytes.count) + bytes
        }
        let body = integer(n) + integer(e)
        return Data([0x30] + length(body.count) + body)
    }

    // MARK: Small helpers

    private static func json(_ data: Data?) -> [String: Any]? {
        data.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
    }

    private static func random() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw ChatGPTPlanError.failed(String(localized: "aleatorio"))
        }
        return Data(bytes).base64URL
    }

    private static func form(_ values: [String: String]) -> String {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return values.map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: safe) ?? "")" }
            .joined(separator: "&")
    }

    private static func post(_ url: URL, _ values: [String: String]) async throws -> (Int, [String: Any]) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(form(values).utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, json(data) ?? [:])
    }
}

extension ChatGPTAccount: ASWebAuthenticationPresentationContextProviding {
    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        // The system always asks on the main thread.
        MainActor.assumeIsolated {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
        }
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL text: String) {
        var plain = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while plain.count % 4 != 0 { plain += "=" }
        self.init(base64Encoded: plain)
    }
}

// MARK: - The 127.0.0.1 callback

/// Waits on this iPhone only (127.0.0.1) for the browser to come back from OpenAI, takes the
/// one answer that carries our `state`, and closes. Everything runs on the main queue.
final class LoopbackServer {
    var onAnswer: (([String: String]) -> Void)?
    private let path: String
    private let state: String
    private let returnTo: String
    private var listener: NWListener?
    private var connections: [NWConnection] = []

    init(path: String, state: String, returnTo: String) {
        self.path = path
        self.state = state
        self.returnTo = returnTo
    }

    func start(ports: [UInt16]) async throws -> UInt16 {
        for port in ports {
            let opened = await open(port)
            if opened { return port }
        }
        throw ChatGPTPlanError.failed("127.0.0.1")
    }

    private func open(_ port: UInt16) async -> Bool {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        guard let listener = try? NWListener(using: parameters) else { return false }
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        let ready = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            var pending: CheckedContinuation<Bool, Never>? = done
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: pending?.resume(returning: true); pending = nil
                case .failed, .cancelled, .waiting: pending?.resume(returning: false); pending = nil
                default: break
                }
            }
            listener.start(queue: .main)
        }
        if ready { self.listener = listener } else { listener.cancel() }
        return ready
    }

    func stop() {
        listener?.cancel()
        listener = nil
        // A moment for the last reply to leave before closing.
        let open = connections
        connections = []
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { open.forEach { $0.cancel() } }
    }

    private func accept(_ connection: NWConnection) {
        connections.append(connection)
        connection.start(queue: .main)
        read(connection, so: Data())
    }

    private func read(_ connection: NWConnection, so far: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, ended, error in
            guard let self else { return }
            let all = far + (data ?? Data())
            if let end = all.range(of: Data("\r\n".utf8)) {
                self.answer(connection, String(decoding: all[..<end.lowerBound], as: UTF8.self))
            } else if ended || error != nil || all.count > 16_384 {
                connection.cancel()
            } else {
                self.read(connection, so: all)
            }
        }
    }

    private func answer(_ connection: NWConnection, _ line: String) {
        let words = line.split(separator: " ")
        guard words.count >= 2, words[0] == "GET",
              let parts = URLComponents(string: "http://127.0.0.1" + words[1]), parts.path == path else {
            return reply(connection, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        }
        let values = Dictionary((parts.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { a, _ in a })
        guard values["state"] == state else {
            return reply(connection, "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        }
        // Back to Strix, without the code in the address. This also closes the sign-in page.
        reply(connection, "HTTP/1.1 302 Found\r\nLocation: \(returnTo)\r\nCache-Control: no-store\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        onAnswer?(values)
        onAnswer = nil
    }

    private func reply(_ connection: NWConnection, _ text: String) {
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}
