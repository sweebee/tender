import CryptoKit
import Foundation
import Security

/// What an extension needs to reach a Frigate server the way the app does: its addresses, the
/// sign-in cookie, a proxy's headers, a client certificate and the server certificates the user
/// trusted. Extensions run in their own process, without the app's Keychain items or its session
/// delegate.
protocol ServerAccess {
    /// The server's id in the app.
    var signInID: UUID { get }
    /// The server's addresses, local first.
    var urls: [String] { get }
    /// Frigate's sign-in cookie, when the server has auth on.
    var authToken: String? { get }
    /// The user the app signs in at Frigate as, for when that cookie has run out.
    var username: String? { get }
    var password: String? { get }
    /// Extra headers for a proxy in front of the server, and its sign-in cookies.
    var headers: [String: String]? { get }
    var clientCertificate: Data? { get }
    var clientCertificatePassword: String? { get }
    /// SHA-256 fingerprints of the server certificates trusted in the app.
    var trustedCertificates: [String]? { get }
}

extension PushShared.Subscription: ServerAccess {
    var signInID: UUID { serverID }
}

/// A URL session for one server, through whichever of its addresses answers. Signs in again when the
/// app's sign-in has run out.
final class ServerSession: @unchecked Sendable {
    private let server: ServerAccess
    private let timeout: TimeInterval
    private let lock = NSLock()
    private var token: String?
    private var session: URLSession
    /// The address that answered last.
    private var answered: String?

    init(_ server: ServerAccess, timeout: TimeInterval = 5) {
        self.server = server
        self.timeout = timeout
        token = SharedSignIn.saved(server)?.token ?? server.authToken
        session = Self.session(server, token: token, timeout: timeout)
    }

    deinit { session.finishTasksAndInvalidate() }

    fileprivate static func session(_ server: ServerAccess, token: String?, timeout: TimeInterval) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        var headers = server.headers ?? [:]
        // Frigate's sign-in, next to a proxy's sign-in cookies from the app.
        if let token {
            headers["Cookie"] = [headers["Cookie"], "frigate_token=\(token)"].compactMap { $0 }.joined(separator: "; ")
        }
        if !headers.isEmpty { config.httpAdditionalHeaders = headers }
        return URLSession(configuration: config, delegate: ServerTLSDelegate(server), delegateQueue: nil)
    }

    /// From the address that answered before, else from the first that does: each next one starts a
    /// second later, as away from home the home address only times out. Throws `ServerSession.Failure`.
    func data(_ path: String, query: [String: String] = [:]) async throws -> Data {
        if let known = lock.withLock({ answered }) {
            do { return try await data(path, query: query, at: known) } catch Failure.unreachable {}
        }
        return try await withThrowingTaskGroup(of: Result<Data, Failure>.self) { group in
            for (i, base) in server.urls.enumerated() {
                group.addTask {
                    if i > 0 { try await Task.sleep(for: .seconds(i)) }
                    do {
                        let data = try await self.data(path, query: query, at: base)
                        self.lock.withLock { self.answered = base }
                        return .success(data)
                    } catch let failure as Failure {
                        return .failure(failure)
                    }
                }
            }
            var failure = Failure.unreachable
            while let result = try await group.next() {
                switch result {
                case .success(let data):
                    group.cancelAll()
                    return data
                case .failure(let other):
                    // An answer says more than none, a refused sign-in the most.
                    if failure != .signIn, other != .unreachable { failure = other }
                }
            }
            throw failure
        }
    }

    private func data(_ path: String, query: [String: String], at base: String) async throws -> Data {
        guard var url = URL(string: base) else { throw Failure.unreachable }
        url.append(path: path.hasPrefix("/") ? String(path.dropFirst()) : path)
        if !query.isEmpty {
            url.append(queryItems: query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) })
        }
        let (session, token) = lock.withLock { (self.session, self.token) }
        var (data, status) = try await Self.get(url, session)
        if status == 401, let fresh = await SharedSignIn.shared.token(for: server, at: base, insteadOf: token, timeout: timeout) {
            (data, status) = try await Self.get(url, use(fresh))
        }
        switch status {
        case 200: return data
        case 401, 403: throw Failure.signIn
        default: throw Failure.http(status)
        }
    }

    private static func get(_ url: URL, _ session: URLSession) async throws -> (Data, Int) {
        do {
            let (data, response) = try await session.data(from: url)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        } catch {
            try Task.checkCancellation()
            throw Failure.unreachable
        }
    }

    /// The session with the new sign-in, from now on for every request.
    private func use(_ fresh: String) -> URLSession {
        lock.withLock {
            guard fresh != token else { return session }
            session.finishTasksAndInvalidate()
            token = fresh
            session = Self.session(server, token: fresh, timeout: timeout)
            return session
        }
    }

    enum Failure: Error, Equatable {
        /// No address answered.
        case unreachable
        /// The sign-in has run out and signing in again did not work: the app says why when it opens.
        case signIn
        case http(Int)
    }
}

/// Signs in at Frigate for the extensions when the app's cookie has run out: Frigate's sign-in lasts
/// a day by default, and only the app renews it. The new one is kept for the next notification
/// or widget, until the app has another.
actor SharedSignIn {
    static let shared = SharedSignIn()
    private var running: [UUID: Task<String?, Never>] = [:]

    struct Saved: Codable {
        /// The app's cookie this one is for: once the app has another, that one counts.
        var replaces: String?
        /// nil: Frigate refused the username or password, so they are not sent again.
        var token: String?
    }

    private static func account(_ id: UUID) -> String { "sign-in-" + id.uuidString }

    static func saved(_ server: ServerAccess) -> Saved? {
        guard let data = PushShared.read(account(server.signInID)),
              let saved = try? JSONDecoder().decode(Saved.self, from: data), saved.replaces == server.authToken else { return nil }
        return saved
    }

    /// For a server that was removed or changed.
    static func forget(_ id: UUID) { PushShared.delete(account(id)) }

    /// A sign-in other than `old`, which Frigate no longer takes. One request at a time per server:
    /// notifications come several at once, and Frigate can limit how often one signs in.
    func token(for server: ServerAccess, at base: String, insteadOf old: String?, timeout: TimeInterval) async -> String? {
        guard let user = server.username, !user.isEmpty, let password = server.password, !password.isEmpty else { return nil }
        let id = server.signInID
        if let task = running[id] { return await task.value }
        if let saved = Self.saved(server), saved.token != old || saved.token == nil { return saved.token }
        let task = Task<String?, Never> {
            let result = await Self.signIn(server, at: base, user: user, password: password, timeout: timeout)
            if let result, let data = try? JSONEncoder().encode(Saved(replaces: server.authToken, token: result.token)) {
                PushShared.write(data, Self.account(id))
            }
            return result?.token
        }
        running[id] = task
        defer { running[id] = nil }
        return await task.value
    }

    private enum Answer {
        case signedIn(String), refused

        var token: String? {
            if case .signedIn(let token) = self { return token }
            return nil
        }
    }

    /// nil when Frigate gave no clear answer, so the next request may try again.
    private static func signIn(_ server: ServerAccess, at base: String, user: String, password: String,
                               timeout: TimeInterval) async -> Answer? {
        guard var url = URL(string: base) else { return nil }
        url.append(path: "api/login")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "X-CSRF-TOKEN")
        request.httpBody = try? JSONEncoder().encode(["user": user, "password": password])
        let session = ServerSession.session(server, token: nil, timeout: timeout)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request), let http = response as? HTTPURLResponse else { return nil }
        if http.statusCode == 200 {
            let fields = http.allHeaderFields as? [String: String] ?? [:]
            guard let cookie = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url).first(where: { $0.name == "frigate_token" })
            else { return nil }
            return .signedIn(cookie.value)
        }
        // Only Frigate's own refusal: another 401 can come from a proxy, or a device at the same address elsewhere.
        let message = (try? JSONDecoder().decode([String: String].self, from: data))?["message"]
        return message == "Login failed" ? .refused : nil
    }
}

/// Answers the TLS challenges the app answers for this server: its client certificate for a proxy
/// that asks for one (the app's `ClientCertificate`), and a server certificate the user trusted in
/// the app, such as the one Frigate makes itself for port 8971 (`ServerTrust`). Only for the
/// server's own addresses; everything else gets the system's handling.
final class ServerTLSDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let certificate: Data?
    private let password: String?
    private let trusted: [String]
    private let hosts: Set<String>
    /// Read once, on the session's serial delegate queue.
    private lazy var identity: SecIdentity? = importIdentity()

    init(_ server: ServerAccess) {
        certificate = server.clientCertificate
        password = server.clientCertificatePassword
        trusted = server.trustedCertificates ?? []
        hosts = Set(server.urls.compactMap { URL(string: $0)?.host?.lowercased() })
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard hosts.contains(space.host.lowercased()) else { return completionHandler(.performDefaultHandling, nil) }
        switch space.authenticationMethod {
        case NSURLAuthenticationMethodClientCertificate:
            guard let identity else { return completionHandler(.performDefaultHandling, nil) }
            completionHandler(.useCredential, URLCredential(identity: identity, certificates: nil, persistence: .forSession))
        case NSURLAuthenticationMethodServerTrust:
            if let trust = space.serverTrust, trusts(trust) {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        default:
            completionHandler(.performDefaultHandling, nil)
        }
    }

    /// A certificate the system does not trust, but whose fingerprint the user trusted in the app.
    private func trusts(_ trust: SecTrust) -> Bool {
        guard !trusted.isEmpty, !SecTrustEvaluateWithError(trust, nil),
              let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else { return false }
        let fingerprint = SHA256.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02x", $0) }.joined()
        return trusted.contains(fingerprint)
    }

    private func importIdentity() -> SecIdentity? {
        guard let p12 = certificate else { return nil }
        var options: [String: Any] = [kSecImportExportPassphrase as String: password ?? ""]
        if #available(iOS 18.0, macCatalyst 18.0, *) { options[kSecImportToMemoryOnly as String] = true }
        var items: CFArray?
        guard SecPKCS12Import(p12 as CFData, options as CFDictionary, &items) == errSecSuccess,
              let ref = (items as? [[String: Any]])?.first?[kSecImportItemIdentity as String] else { return nil }
        return (ref as! SecIdentity)
    }
}

/// The servers and cameras the widgets can show, written by the app to the keychain it shares
/// with its extensions.
enum WidgetShared {
    private static let account = "widget-servers"

    struct Camera: Codable, Hashable {
        /// Frigate's name, as in the API.
        var name: String
        /// The name the app shows (Frigate's friendly name, or the name tidied up).
        var title: String
    }

    struct Server: Codable, Hashable, Identifiable, ServerAccess {
        var id: UUID
        var name: String
        var urls: [String]
        /// In the app's order, only those the user may see.
        var cameras: [Camera]
        var authToken: String?
        var username: String?
        var password: String?
        var headers: [String: String]?
        var clientCertificate: Data?
        var clientCertificatePassword: String?
        var trustedCertificates: [String]?

        var signInID: UUID { id }
    }

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "nl.wiebenieuwenhuis.frigate.push",
            kSecAttrAccount as String: account,
            kSecAttrAccessGroup as String: PushShared.keychainGroup,
        ]
    }

    static func load() -> [Server] {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return [] }
        return (try? JSONDecoder().decode([Server].self, from: data)) ?? []
    }

    /// Saves the servers; false when they were already saved this way.
    @discardableResult
    static func save(_ servers: [Server]) -> Bool {
        guard servers != load(), let data = try? JSONEncoder().encode(servers) else { return false }
        if servers.isEmpty {
            SecItemDelete(query as CFDictionary)
            return true
        }
        // Readable by the widgets after the first unlock, so they refresh on a locked phone.
        let update: [String: Any] = [kSecValueData as String: data,
                                     kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        if SecItemUpdate(query as CFDictionary, update as CFDictionary) == errSecItemNotFound {
            SecItemAdd(query.merging(update) { $1 } as CFDictionary, nil)
        }
        return true
    }
}
