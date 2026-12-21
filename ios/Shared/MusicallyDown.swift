import Foundation

/// MusicallyDown straight from the phone, the same steps as the asafa helper:
/// token from /verify → ticket for the link → /download page → the "HD" button's file
/// (the original from before TikTok's compression).
enum MusicallyDown {
    static let site = "https://musicaldown.com"

    struct Result { let urls: [URL]; let hd: Bool }

    static func hdVideo(_ link: URL) async throws -> Result {
        var jar: [String: String] = [:]
        func send(_ path: String, _ params: [String: String]?, xhr: Bool = false) async throws -> (Data, Int) {
            let url = URL(string: site + path)!
            var headers = ["User-Agent": Net.desktopUA, "Accept-Language": "en-US,en;q=0.9",
                           "Origin": site, "Referer": site + "/en"]
            if xhr { headers["X-Requested-With"] = "XMLHttpRequest" }
            if !jar.isEmpty { headers["Cookie"] = jar.map { "\($0.key)=\($0.value)" }.joined(separator: "; ") }
            var body: Data? = nil
            if let params {
                headers["Content-Type"] = "application/x-www-form-urlencoded"
                var c = URLComponents()
                c.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
                body = (c.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
            }
            let (data, response) = try await Net.session.data(for: Net.request(url, method: params == nil ? "GET" : "POST",
                                                                                 headers: headers, body: body))
            let http = response as? HTTPURLResponse
            if let fields = http?.allHeaderFields as? [String: String] {
                for c in HTTPCookie.cookies(withResponseHeaderFields: fields, for: url) { jar[c.name] = c.value }
            }
            return (data, http?.statusCode ?? 0)
        }
        func verify(_ params: [String: String]) async throws -> ([String: Any], Int) {
            let (data, status) = try await send("/verify", params, xhr: true)
            return ((try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:], status)
        }

        _ = try await send("/en", nil)
        guard var token = try await verify(["action": "token", "lang": "en"]).0["token"] as? String else {
            throw AppError("MusicallyDown gave no token")
        }
        var (answer, status) = try await verify(["action": "submit", "url": link.absoluteString, "lang": "en", "token": token])
        if answer["ticket"] == nil, status == 403,
           let again = try await verify(["action": "token", "lang": "en", "retry": "1"]).0["token"] as? String {
            token = again
            (answer, status) = try await verify(["action": "submit", "url": link.absoluteString, "lang": "en", "token": token])
        }
        guard let ticket = answer["ticket"] as? String else {
            throw AppError("MusicallyDown refused the link" + ((answer["error"] as? String).map { " (\($0))" } ?? ""))
        }

        let (page, _) = try await send("/download", ["url": link.absoluteString, "lang": "en", "ticket": ticket, "token": token])
        let html = String(decoding: page, as: UTF8.self)
        let buttons = Self.buttons(html)
        let hd = buttons["hd_download_click"]
        guard let proxied = hd ?? buttons["mp4_download_click"], let proxiedURL = URL(string: proxied) else {
            throw AppError("MusicallyDown gave no video link")
        }
        var urls: [URL] = []
        if let direct = directURL(proxied) { urls.append(direct) }
        urls.append(proxiedURL)
        return Result(urls: urls, hd: hd != nil)
    }

    /// href of every <a> that has a data-event, keyed by that event name.
    static func buttons(_ html: String) -> [String: String] {
        var out: [String: String] = [:]
        guard let tagRE = try? NSRegularExpression(pattern: "<a\\b[^>]*>", options: [.caseInsensitive]) else { return out }
        for m in tagRE.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let r = Range(m.range, in: html) else { continue }
            let tag = String(html[r])
            if let event = capture(#"data-event\s*=\s*"([^"]*)""#, tag), let href = capture(#"href\s*=\s*"([^"]*)""#, tag) {
                out[event] = href.replacingOccurrences(of: "&amp;", with: "&")
            }
        }
        return out
    }

    /// The real file address is inside the link's token (a JWT).
    static func directURL(_ proxied: String) -> URL? {
        guard let token = capture(#"[?&]token=([^&]+)"#, proxied)?.removingPercentEncoding else { return nil }
        let parts = token.split(separator: ".")
        guard parts.count > 1 else { return nil }
        var b64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
        guard let data = Data(base64Encoded: b64),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let s = payload["url"] as? String else { return nil }
        return URL(string: s)
    }
}
