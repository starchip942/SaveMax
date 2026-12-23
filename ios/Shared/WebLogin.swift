import Foundation
import WebKit

/// Signing in to Instagram or TikTok, for posts of private accounts you follow. You sign in on the site's
/// own page inside the app. The session is then kept in the keychain, shared with the Share button (which
/// can't see the app's web view), and is only ever sent to that site itself.
struct WebLogin {
    let platform: Platform
    let page: URL
    private let domain: String
    private let service: String

    static let instagram = WebLogin(platform: .instagram, page: URL(string: "https://www.instagram.com/accounts/login/")!,
                                    domain: "instagram.com", service: "instagram-cookies")
    static let tiktok = WebLogin(platform: .tiktok, page: URL(string: "https://www.tiktok.com/login")!,
                                 domain: "tiktok.com", service: "tiktok-cookies")

    /// nil for the sites that don't need it.
    static func of(_ platform: Platform) -> WebLogin? { [instagram, tiktok].first { $0.platform == platform } }

    /// The sign-in page and every later request say they're the same browser; a change could make the
    /// site distrust the session.
    static let userAgent = tested ?? "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Safari/605.1.15"
    #if DEBUG
    private static let tested = UserDefaults.standard.string(forKey: "testUA")   // for trying another browser in the simulator
    #else
    private static let tested: String? = nil
    #endif

    /// Empty when not signed in.
    func cookies() -> [String: String] {
        let saved = SharedKeychain.read(service).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
        return saved["sessionid"] == nil ? [:] : saved
    }

    var isSignedIn: Bool { !cookies().isEmpty }

    /// Headers for a request to the site itself. Never use these for file servers or other services.
    func headers() -> [String: String] {
        let cookies = cookies()
        var h = ["User-Agent": Self.userAgent, "Referer": "https://www.\(domain)/",
                 "Cookie": cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")]
        if platform == .instagram {
            h["X-IG-App-ID"] = Instagram.appID
            h["X-CSRFToken"] = cookies["csrftoken"] ?? ""
            h["X-Requested-With"] = "XMLHttpRequest"
        }
        return h
    }

    @discardableResult
    private func store(_ dict: [String: String]) -> Bool {
        SharedKeychain.write(dict.isEmpty ? nil : try? JSONEncoder().encode(dict), service)
    }

    static let changed = Notification.Name("WebLoginChanged")

    /// Runs a request that uses the account. If the site has ended the session, it's forgotten, so the app offers to sign in again.
    func using<T>(_ work: () async throws -> T) async throws -> T {
        do { return try await work() } catch is SignedOut {
            store([:])
            NotificationCenter.default.post(name: Self.changed, object: nil)
            throw AppError("\(platform.rawValue) signed you out. Sign in again.")
        }
    }

    // MARK: the web view

    private func isOurs(_ cookie: HTTPCookie) -> Bool { cookie.domain == domain || cookie.domain.hasSuffix("." + domain) }

    /// Whether the site has handed out a session.
    @MainActor func hasSession(_ jar: WKHTTPCookieStore) async -> Bool {
        await jar.allCookies().contains { isOurs($0) && $0.name == "sessionid" && !$0.value.isEmpty }
    }

    /// After signing in: copy the site's cookies from the web view into the keychain.
    @MainActor func saveFromWebView() async -> Bool {
        let jar = WKWebsiteDataStore.default().httpCookieStore
        guard await hasSession(jar) else { return false }
        var out: [String: String] = [:]
        for c in await jar.allCookies() where isOurs(c) { out[c.name] = c.value }
        return store(out)
    }

    /// Before showing the sign-in page: an old session that no longer works would look like a new one.
    @MainActor func dropOldSession(_ jar: WKHTTPCookieStore) async {
        for c in await jar.allCookies() where isOurs(c) && c.name == "sessionid" { await jar.deleteCookie(c) }
    }

    @MainActor func signOut() async {
        store([:])
        let s = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await s.dataRecords(ofTypes: types)
        await s.removeData(ofTypes: types, for: records.filter { $0.displayName.lowercased().contains(domain) })
    }
}
