import Foundation

enum Platform: String {
    case tiktok = "TikTok", youtube = "YouTube", twitter = "X", instagram = "Instagram"

    static func detect(_ url: URL) -> Platform? {
        let host = (url.host ?? "").lowercased()
        func on(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        if on("tiktok.com") { return .tiktok }
        if on("youtube.com") || on("youtu.be") || on("youtube-nocookie.com") { return .youtube }
        if on("twitter.com") || on("x.com") || on("fxtwitter.com") || on("vxtwitter.com") || on("fixupx.com") { return .twitter }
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
    case photo(RemoteFile)
}

struct Extraction {
    var items: [MediaItem]
    var note: String? = nil   // e.g. "2160p60 AV1"
}

struct AppError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// First supported link in a piece of text.
func findLink(in text: String) -> URL? {
    guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
    let range = NSRange(text.startIndex..., in: text)
    for match in detector.matches(in: text, range: range) {
        if let url = match.url, Platform.detect(url) != nil { return url }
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

enum Net {
    static let desktopUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36"

    static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 60
        c.httpShouldSetCookies = false
        c.httpCookieAcceptPolicy = .never
        return URLSession(configuration: c)
    }()

    static func request(_ url: URL, method: String = "GET", headers: [String: String] = [:], body: Data? = nil) -> URLRequest {
        var r = URLRequest(url: url)
        r.httpMethod = method
        r.httpBody = body
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        return r
    }

    static func data(_ r: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: r)
        if let h = response as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
            throw AppError("\(r.url?.host ?? "The server") said \(h.statusCode)")
        }
        return data
    }

    static func json(_ r: URLRequest) async throws -> [String: Any] {
        let data = try await data(r)
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AppError("Unexpected answer from \(r.url?.host ?? "the server")")
        }
        return object
    }
}
