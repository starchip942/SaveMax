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
        for word in words(text) {
            guard let entry = entry(word, platform) else {
                out.unknown.append(word)
                continue
            }
            if !out.entries.contains(entry) { out.entries.append(entry) }
        }
        return out
    }

    /// The links and names in a pasted text. Around links, only names with an @ count: apps like to share
    /// "Look at this!" on one line and the link on the next.
    static func pieces(_ pasted: String) -> [String] {
        let all = words(pasted)
        guard all.contains(where: { link($0) != nil }) else { return all }
        return all.filter { link($0) != nil || $0.hasPrefix("@") }
    }

    /// Cuts text into links and names. A sentence stays in one piece, so its words aren't taken for usernames.
    private static func words(_ text: String) -> [String] {
        // Links pasted one after another end up glued together.
        let spaced = text.replacingOccurrences(of: #"(?i)(?=https?://)"#, with: " ", options: .regularExpression)
        return spaced.components(separatedBy: .newlines).flatMap { line -> [String] in
            let parts = line.components(separatedBy: CharacterSet(charactersIn: ",;")).map {
                $0.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
            }.filter { !$0.isEmpty }
            let links = parts.joined().filter { link($0) != nil }
            if !links.isEmpty { return links }
            return parts.flatMap { part in part.allSatisfy { $0.hasPrefix("@") } ? part : [part.joined(separator: " ")] }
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
