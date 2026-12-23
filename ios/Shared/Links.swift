import Foundation

/// The sites hand out the same post under many addresses: the browser's, the app's Share button, short
/// links, embeds. Everything here answers one question: which post (or profile) does an address mean?
enum Links {
    /// A link inside another one, like Instagram's l.instagram.com/?u=… or YouTube's /redirect?q=….
    static func unwrapped(_ url: URL) -> URL {
        let host = (url.host ?? "").lowercased()
        guard host == "l.instagram.com" || host == "l.facebook.com" || host == "l.threads.com" || host.hasSuffix("google.com")
                || ["/redirect", "/attribution_link"].contains(url.path),
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return url }
        for item in items where ["u", "q", "url"].contains(item.name) {
            guard let inner = item.value else { continue }
            let full = inner.hasPrefix("/") ? "https://\(host)\(inner)" : inner
            if let found = webURL(full), Platform.detect(found) != nil { return found }
        }
        return url
    }

    /// The post's number or code, when the address has it.
    static func postID(_ url: URL, _ platform: Platform) -> String? {
        let path = url.path
        func query(_ names: String...) -> String? {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            return items.first { names.contains($0.name) && !($0.value ?? "").isEmpty }?.value
        }
        switch platform {
        case .tiktok:
            return capture(#"/(?:video|photo|v|embed|embed/v\d|player/v\d)/(\d{8,})"#, path)
                ?? query("item_id", "share_item_id").flatMap { capture(#"^(\d{8,})$"#, $0) }
        case .instagram:
            return isShare(url) ? nil : capture(#"/(?:p|reel|reels|tv)/(?!audio/)([A-Za-z0-9_-]{5,})"#, path)
        case .twitter:
            return capture(#"/status(?:es)?/(\d+)"#, path) ?? capture(#"/i/(?:videos/tweet|videos|cards/tfw/v1)/(\d+)"#, path)
                ?? query("post_id").flatMap { capture(#"^(\d+)$"#, $0) }
        case .youtube:
            let host = (url.host ?? "").lowercased()
            let id = (host.hasSuffix("youtu.be") ? capture(#"^/([^/]+)"#, path) : nil)
                ?? query("v", "vi") ?? capture(#"/(?:shorts|live|embed|v|vi|e|watch)/([^/]+)"#, path)
            return id.flatMap { capture(#"^([A-Za-z0-9_-]{11})(?![A-Za-z0-9_-])"#, $0) }
        }
    }

    /// Only the site itself knows where these lead.
    static func isShort(_ url: URL, _ platform: Platform) -> Bool {
        let host = (url.host ?? "").lowercased()
        switch platform {
        case .tiktok: return ["vm.tiktok.com", "vt.tiktok.com"].contains(host) || url.path.hasPrefix("/t/")
        case .instagram: return isShare(url)
        case .twitter: return host == "t.co"
        case .youtube: return false
        }
    }

    private static func isShare(_ url: URL) -> Bool { url.path.hasPrefix("/share/") }

    /// The full address behind a short link. Other links come back as they are.
    static func resolved(_ link: URL, _ platform: Platform) async throws -> URL {
        guard isShort(link, platform) else { return link }
        // t.co sends browsers a page instead of the address
        let headers = platform == .twitter ? ["User-Agent": "SaveMax/1.0"] : [
            "User-Agent": Net.desktopUA, "Accept-Language": "en-US,en;q=0.9", "Accept": "text/html,application/xhtml+xml",
            "Sec-Fetch-Site": "none", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document",
        ]
        // Step by step, because the last page may refuse visitors while its address is all that's needed.
        var place = link
        for _ in 0..<6 {
            let (data, response) = try await Net.staying.data(for: Net.request(place, headers: headers))
            guard let http = response as? HTTPURLResponse else { break }
            guard (300..<400).contains(http.statusCode), let s = http.value(forHTTPHeaderField: "Location"),
                  let next = URL(string: s, relativeTo: place).flatMap({ webURL($0.absoluteString) }) else {
                let html = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
                if platform == .instagram, let s = capture(#"(https://www\.instagram\.com/(?:[A-Za-z0-9._]+/)?(?:p|reel|tv)/[A-Za-z0-9_-]{5,})"#, html),
                   let found = URL(string: s) { return found }
                break
            }
            if let found = meant(next, platform) { return found }
            place = next
        }
        throw AppError("This short link doesn't lead to a post on \(platform.rawValue) any more")
    }

    /// The post or profile address in `url`, also when it's a sign-in page that remembers where you were going.
    private static func meant(_ url: URL, _ platform: Platform) -> URL? {
        func fits(_ u: URL) -> Bool {
            Platform.detect(u) == platform && !isShort(u, platform) && (postID(u, platform) != nil || profile(u, platform) != nil)
        }
        if fits(url) { return url }
        for item in URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? [] {
            guard let s = item.value, let inner = webURL(s.hasPrefix("/") ? "https://\(url.host ?? "")\(s)" : s), fits(inner) else { continue }
            return inner
        }
        return nil
    }

    /// The username a profile address is about.
    static func profile(_ url: URL, _ platform: Platform) -> String? {
        guard let first = url.path.split(separator: "/").first.map(String.init) else { return nil }
        switch platform {
        case .tiktok: return first.hasPrefix("@") ? username(String(first.dropFirst())) : nil
        case .instagram:
            if first == "_u" { return url.pathComponents.dropFirst(2).first.flatMap(username) }   // the app's own form
            let pages = ["accounts", "explore", "direct", "stories", "about", "legal", "share", "p", "reel", "reels", "tv", "s", "popular", "web"]
            return pages.contains(first) ? nil : username(first)
        default: return nil
        }
    }

    static func username(_ s: String) -> String? {
        s.range(of: #"^[A-Za-z0-9._]{1,30}$"#, options: .regularExpression) == nil ? nil : s.lowercased()
    }
}
