import Foundation

/// What someone filled in on the Bulk download tab: links to posts, and for Instagram and TikTok also profiles.
enum BulkInput {
    enum Entry: Hashable {
        case post(URL)
        case profile(String)
    }

    struct Parsed {
        var entries: [Entry] = []
        /// Pieces that aren't a post or profile of the picked site.
        var unknown: [String] = []
    }

    static func hasProfiles(_ platform: Platform) -> Bool { platform == .instagram || platform == .tiktok }

    static func parse(_ text: String, _ platform: Platform) -> Parsed {
        var out = Parsed()
        for word in pieces(text) {
            guard let entry = entry(word, platform) else {
                out.unknown.append(word)
                continue
            }
            if !out.entries.contains(entry) { out.entries.append(entry) }
        }
        return out
    }

    /// Cuts text into links and names.
    static func pieces(_ text: String) -> [String] {
        // Links pasted one after another end up glued together.
        let spaced = text.replacingOccurrences(of: #"(?i)(?=https?://)"#, with: " ", options: .regularExpression)
        let gaps = CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",;"))
        return spaced.components(separatedBy: .newlines).flatMap { line -> [String] in
            let words = line.components(separatedBy: gaps).filter { !$0.isEmpty }
            // Apps like to share "Look at this! https://…". Next to a link, the other words mean nothing.
            let links = words.filter { link($0) != nil }
            return links.isEmpty ? words : links
        }
    }

    /// The word as a link to one of the four sites. "https://" may be missing.
    private static func link(_ word: String) -> URL? {
        guard word.contains("/") else { return nil }
        let full = "https://" + word.replacingOccurrences(of: #"^https?://"#, with: "", options: [.regularExpression, .caseInsensitive])
        guard let url = webURL(full), Platform.detect(url) != nil else { return nil }
        return url
    }

    private static func entry(_ word: String, _ platform: Platform) -> Entry? {
        if let url = link(word) {
            guard Platform.detect(url) == platform else { return nil }
            if isPost(url, platform) { return .post(url) }
            return profile(in: url, platform).map { .profile($0) }
        }
        guard hasProfiles(platform) else { return nil }
        return username(word.hasPrefix("@") ? String(word.dropFirst()) : word).map { .profile($0) }
    }

    private static func isPost(_ url: URL, _ platform: Platform) -> Bool {
        switch platform {
        case .youtube: return (try? YouTube.methods(url, .best)) != nil
        case .twitter: return (try? Twitter.methods(url, .best)) != nil
        case .instagram: return capture(#"/(?:p|reel|reels|tv|share)/([A-Za-z0-9_-]+)"#, url.path) != nil
        case .tiktok:
            if capture(#"/(?:video|photo)/(\d+)"#, url.path) != nil { return true }
            // short links: vm.tiktok.com/…, vt.tiktok.com/…, tiktok.com/t/…
            let host = (url.host ?? "").lowercased()
            return host.hasPrefix("vm.") || host.hasPrefix("vt.") || url.path.hasPrefix("/t/")
        }
    }

    private static func profile(in url: URL, _ platform: Platform) -> String? {
        guard let first = url.path.split(separator: "/").first.map(String.init) else { return nil }
        switch platform {
        case .tiktok: return first.hasPrefix("@") ? username(String(first.dropFirst())) : nil
        case .instagram: return ["accounts", "explore", "direct", "stories", "about", "legal"].contains(first) ? nil : username(first)
        default: return nil
        }
    }

    private static func username(_ s: String) -> String? {
        s.range(of: #"^[A-Za-z0-9._]{1,30}$"#, options: .regularExpression) == nil ? nil : s.lowercased()
    }
}
