import Foundation
import Security

enum Platform: String, CaseIterable, Identifiable {
    case tiktok = "TikTok", youtube = "YouTube", twitter = "X", instagram = "Instagram"

    var id: String { rawValue }

    static func detect(_ url: URL) -> Platform? {
        let host = (url.host ?? "").lowercased()
        func on(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        if on("tiktok.com") || on("tiktokv.com") || on("tiktokv.us") { return .tiktok }
        if on("youtube.com") || on("youtu.be") || on("youtube-nocookie.com") { return .youtube }
        if on("twitter.com") || on("x.com") || on("fxtwitter.com") || on("vxtwitter.com") || on("fixupx.com") || on("fixvx.com")
            || on("t.co") { return .twitter }
        if on("instagram.com") || on("instagr.am") { return .instagram }
        return nil
    }

    var symbol: String {
        switch self {
        case .tiktok: return "music.note"
        case .youtube: return "play.rectangle.fill"
        case .twitter: return "xmark"
        case .instagram: return "camera"
        }
    }
}

/// One file to download. The addresses are tried in order until one works.
struct RemoteFile {
    var urls: [URL]
    var headers: [String: String] = [:]
    var size: Int64? = nil
    /// YouTube slows down big single requests, so those files come in 10 MB pieces.
    var chunked = false
}

enum MediaItem {
    case video(RemoteFile)                          // one file with sound
    case split(video: RemoteFile, audio: RemoteFile) // picture and sound come separately, joined after
    case convert(video: RemoteFile, audio: RemoteFile?) // VP9, made into H.265 on the phone
    case photo(RemoteFile)
}

struct Extraction {
    var items: [MediaItem]
    /// Shown behind the method's name.
    var note: String? = nil
    /// A picture of each item, for posts someone can choose from.
    var previews: [Preview] = []
}

struct Preview {
    let file: RemoteFile?
    let isVideo: Bool
}

/// One way of getting a post. A platform lists its methods best first; if one fails, also halfway
/// through its download, the next one is tried. `name` is what the app shows after saving.
struct Method {
    let name: String
    let find: @Sendable () async throws -> Extraction
}

/// The quality picked on the main screen. It's remembered, so pasting still saves right away.
enum Quality: Int, CaseIterable, Identifiable {
    case best = 0, p2160 = 2160, p1440 = 1440, p1080 = 1080, p720 = 720, p480 = 480

    var id: Int { rawValue }
    /// The most lines allowed on the short side, nil for no limit.
    var cap: Int? { self == .best ? nil : rawValue }
    var label: String {
        switch self {
        case .best: return "Best available"
        case .p2160: return "Up to 4K"
        default: return "Up to \(rawValue)p"
        }
    }

    /// The versions within the limit. If all are above it, the smallest ones.
    func allowed<T>(_ list: [T], lines: (T) -> Int) -> [T] {
        guard let cap else { return list }
        let fitting = list.filter { lines($0) <= cap }
        if !fitting.isEmpty { return fitting }
        let smallest = list.map(lines).min()
        return list.filter { lines($0) == smallest }
    }

    private static let key = "quality"
    /// Kept in the shared keychain too, because the Share button can't read the app's own settings.
    static var saved: Quality {
        get {
            let shared = SharedKeychain.read(key).flatMap { String(data: $0, encoding: .utf8) }.flatMap(Int.init)
            return Quality(rawValue: shared ?? UserDefaults.standard.integer(forKey: key)) ?? .best
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
            SharedKeychain.write(Data(String(newValue.rawValue).utf8), key)
        }
    }
}

/// Small values the app and the Share button both need.
enum SharedKeychain {
    static let group = "C295W4CBW6.com.metesahin.savemax.shared"

    /// The shared group first. Signed under another team the app has no right to it; then the value stays in
    /// the app's own keychain, which works for the app but not for the Share button.
    private static func places(_ service: String) -> [[CFString: Any]] {
        let own: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service]
        return [own.merging([kSecAttrAccessGroup: group]) { a, _ in a }, own]
    }

    static func read(_ service: String) -> Data? {
        for place in places(service) {
            var q = place
            q[kSecReturnData] = true
            var out: CFTypeRef?
            if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess { return out as? Data }
        }
        return nil
    }

    /// nil removes the value. Returns whether it was kept.
    @discardableResult
    static func write(_ data: Data?, _ service: String) -> Bool {
        for place in places(service) { SecItemDelete(place as CFDictionary) }
        guard let data else { return true }
        for place in places(service) {
            var add = place
            add[kSecValueData] = data
            add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly   // never in a backup
            if SecItemAdd(add as CFDictionary, nil) == errSecSuccess { return true }
        }
        return false
    }
}

struct AppError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

func debugNote(_ s: String) {
    #if DEBUG
    let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("debug.txt")
    if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data((s + "\n").utf8)); try? h.close() }
    #endif
}

/// The site no longer accepts the saved sign-in.
struct SignedOut: Error {}

/// Nothing more fits on the phone, so no other method can help.
struct StorageFull: LocalizedError {
    var errorDescription: String? { "Your iPhone is full. Free up some space, then try again." }

    static func isReason(for error: Error) -> Bool {
        let e = error as NSError
        switch (e.domain, e.code) {
        case (NSCocoaErrorDomain, 640), (NSPOSIXErrorDomain, 28), ("AVFoundationErrorDomain", -11823): return true
        default: return (e.userInfo[NSUnderlyingErrorKey] as? Error).map(isReason) ?? false
        }
    }
}

/// How often the app was left. iOS cuts work off then, which says nothing about the method being used.
@MainActor enum AppLeft { static var times = 0 }

/// Posts saved with the Share button. It can't reach the app's own list, so it leaves a note for the app.
enum SharedSaves {
    private static let key = "saved-by-share"

    static func add(_ post: String) {
        SharedKeychain.write(try? JSONEncoder().encode(Array((read() + [post]).suffix(500))), key)
    }

    private static func read() -> [String] {
        SharedKeychain.read(key).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
    }

    static func take() -> [String] {
        let all = read()
        if !all.isEmpty { SharedKeychain.write(nil, key) }
        return all
    }
}

/// Leftovers of downloads that were cut off because iOS closed the app.
func removeLeftovers(olderThan age: TimeInterval) {
    let files = FileManager.default
    for url in (try? files.contentsOfDirectory(at: files.temporaryDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
        let changed = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        if Date().timeIntervalSince(changed) > age { try? files.removeItem(at: url) }
    }
}

/// First supported link in a piece of text.
func findLink(in text: String) -> URL? {
    guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
    let range = NSRange(text.startIndex..., in: text)
    for match in detector.matches(in: text, range: range) {
        if let url = match.url.map(Links.unwrapped), Platform.detect(url) != nil { return webURL(url.absoluteString) }
    }
    return nil
}

/// First capture group of a regex, or nil.
func capture(_ pattern: String, _ text: String) -> String? {
    guard let re = try? NSRegularExpression(pattern: pattern),
          let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
          m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { return nil }
    return String(text[r])
}

final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum Net {
    static let desktopUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36"

    static let session = newSession(following: true)
    /// Stops at redirects. For requests with a sign-in, so that never travels on, and for reading short links.
    static let staying = newSession(following: false)

    private static func newSession(following: Bool) -> URLSession {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 20   // only small lookups; a dead service shouldn't hold up the next method
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        return URLSession(configuration: c, delegate: following ? nil : NoRedirect(), delegateQueue: nil)
    }

    static func request(_ url: URL, method: String = "GET", headers: [String: String] = [:], body: Data? = nil) -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.httpBody = body
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        return r
    }

    static func data(_ r: URLRequest) async throws -> Data {
        let signedIn = r.value(forHTTPHeaderField: "Cookie") != nil
        let (data, response) = try await (signedIn ? staying : session).data(for: r)
        if signedIn { try checkSession(response, data) }
        if let h = response as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
            throw AppError("\(r.url?.host ?? "The server") said \(h.statusCode)")
        }
        return data
    }

    /// Sites send you to their sign-in page once they've ended a session.
    private static func checkSession(_ response: URLResponse, _ body: Data) throws {
        guard let h = response as? HTTPURLResponse, h.statusCode >= 300 else { return }
        let place = h.value(forHTTPHeaderField: "Location") ?? ""
        if h.statusCode == 401 || place.contains("/login") || String(decoding: body.prefix(2000), as: UTF8.self).contains("login_required") {
            throw SignedOut()
        }
    }

    /// Body for a normal web form.
    static func form(_ fields: [String: String]) -> Data {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        func esc(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: safe) ?? "" }
        return Data(fields.map { "\(esc($0.key))=\(esc($0.value))" }.joined(separator: "&").utf8)
    }

    static func postForm(_ address: String, _ fields: [String: String], headers: [String: String] = [:]) -> URLRequest {
        var h = headers
        h["Content-Type"] = "application/x-www-form-urlencoded; charset=UTF-8"
        return request(URL(string: address)!, method: "POST", headers: h, body: form(fields))
    }

    /// A page's text, where it ended up after redirects, and the cookies it set.
    static func page(_ url: URL, headers: [String: String]) async throws -> (html: String, url: URL, cookies: [String: String]) {
        let signedIn = headers["Cookie"] != nil
        let (data, response) = try await (signedIn ? staying : session).data(for: request(url, headers: headers))
        if signedIn { try checkSession(response, data) }
        guard let h = response as? HTTPURLResponse, (200..<300).contains(h.statusCode) else {
            throw AppError("\(url.host ?? "The server") said \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        var jar: [String: String] = [:]
        if let fields = h.allHeaderFields as? [String: String] {
            for c in HTTPCookie.cookies(withResponseHeaderFields: fields, for: h.url ?? url) { jar[c.name] = c.value }
        }
        return (String(decoding: data, as: UTF8.self), h.url ?? url, jar)
    }

    static func json(_ r: URLRequest) async throws -> [String: Any] {
        let data = try await data(r)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppError("Unexpected answer from \(r.url?.host ?? "the server")")
        }
        return object
    }
}

func jsonText(_ object: Any) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
}

/// JSON numbers sometimes arrive as text.
func intValue(_ v: Any?) -> Int {
    if let i = v as? Int { return i }
    if let d = v as? Double { return Int(exactly: d.rounded()) ?? 0 }
    if let s = v as? String { return Int(s) ?? 0 }
    return 0
}

/// A file address from a server's answer. Only https, so nothing can point the app at a local file.
func webURL(_ s: String) -> URL? {
    guard var c = URLComponents(string: s), c.host != nil else { return nil }
    if c.scheme == "http" { c.scheme = "https" }
    return c.scheme == "https" ? c.url : nil
}

/// First dictionary stored under `key`, however deep it is.
func findObject(_ key: String, in value: Any, depth: Int = 0) -> [String: Any]? {
    guard depth < 60 else { return nil }
    if let d = value as? [String: Any] {
        if let hit = d[key] as? [String: Any] { return hit }
        for v in d.values { if let hit = findObject(key, in: v, depth: depth + 1) { return hit } }
    } else if let a = value as? [Any] {
        for v in a { if let hit = findObject(key, in: v, depth: depth + 1) { return hit } }
    }
    return nil
}

/// Stops waiting after `seconds`.
func withTimeout<T: Sendable>(_ seconds: Double, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await work() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw AppError("took too long")
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}
