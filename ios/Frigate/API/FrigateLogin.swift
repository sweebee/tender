import Foundation

/// Frigate's own sign-in: a cookie in the app's cookie store. In Frigate 0.18 and older it holds the
/// user and their role, and Frigate keeps renewing it with that same role. So a session that still
/// works says nothing about the username, password and role of now, and the app logs in again: in a
/// cookie store of its own, which leaves the session in use alone until the new login has worked.
enum FrigateLogin {
    static let cookieName = "frigate_token"

    /// A cookie store without a Frigate session, with the other cookies of the app (a proxy's sign-in).
    static func newStore() -> HTTPCookieStorage {
        // An ephemeral configuration is the only way to a store that is not the app's.
        let store = URLSessionConfiguration.ephemeral.httpCookieStorage ?? HTTPCookieStorage()
        for cookie in HTTPCookieStorage.shared.cookies ?? [] where cookie.name != cookieName { store.setCookie(cookie) }
        return store
    }

    /// Takes the new session at `url` into the app's store, in place of the old one.
    static func adopt(_ store: HTTPCookieStorage, for url: URL) {
        for cookie in store.cookies(for: url) ?? [] { HTTPCookieStorage.shared.setCookie(cookie) }
    }

    /// Forgets the sessions at the addresses of a removed or changed server, unless another server is at the same host (cookies
    /// do not tell ports apart).
    static func forget(_ server: ServerConfig, others: [ServerConfig]) {
        SharedSignIn.forget(server.id)
        let kept = Set(others.flatMap(ProxyLogin.hosts))
        let hosts = ProxyLogin.hosts(server).filter { !kept.contains($0) }
        for cookie in HTTPCookieStorage.shared.cookies ?? [] where cookie.name == cookieName {
            if hosts.contains(where: { ProxyLogin.matches(cookie, host: $0) }) { HTTPCookieStorage.shared.deleteCookie(cookie) }
        }
    }
}
