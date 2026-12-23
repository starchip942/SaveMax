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
        guard let url = webURL(full).map(Links.unwrapped), Platform.detect(url) != nil else { return nil }
        return url
    }

    private static func entry(_ word: String, _ platform: Platform) -> Entry? {
        if let url = link(word) { return entry(url, platform) }
        guard hasProfiles(platform) else { return nil }
        return Links.username(word.hasPrefix("@") ? String(word.dropFirst()) : word).map { .profile($0) }
    }

    static func entry(_ url: URL, _ platform: Platform) -> Entry? {
        guard Platform.detect(url) == platform else { return nil }
        if Links.postID(url, platform) != nil || Links.isShort(url, platform) { return .post(url) }
        return Links.profile(url, platform).map { .profile($0) }
    }
}
