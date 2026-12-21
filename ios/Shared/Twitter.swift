import Foundation

/// X / Twitter through two free services. FxTwitter lists every video quality X has, but it
/// sometimes errors or says "not found" for posts that exist, so vxTwitter is the backup.
enum Twitter {
    static func extract(_ link: URL) async throws -> Extraction {
        guard let id = capture(#"/status(?:es)?/(\d+)"#, link.path) else {
            throw AppError("Paste a link to a post (it has /status/ in it)")
        }
        var problems: [String] = []
        var postFound = false
        for (name, source) in [("FxTwitter", fromFx), ("vxTwitter", fromVx)] {
            for attempt in 1...2 {
                do {
                    let items = try await source(id)
                    if !items.isEmpty { return Extraction(items: items, note: "best quality X has") }
                    postFound = true
                    break
                } catch {
                    if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
                    if attempt == 2 { problems.append("\(name): \(error.localizedDescription)") }
                    else { try await Task.sleep(nanoseconds: 700_000_000) }
                }
            }
        }
        if postFound { throw AppError("This post has no video or photo") }
        throw AppError("Couldn't read that post. It may be private or deleted. (\(problems.joined(separator: " · ")))")
    }

    private static func answer(_ address: String) async throws -> [String: Any] {
        try await Net.json(Net.request(URL(string: address)!, headers: ["User-Agent": "SaveMax/1.0"]))
    }

    // MARK: FxTwitter

    private static func fromFx(_ id: String) async throws -> [MediaItem] {
        let o = try await answer("https://api.fxtwitter.com/i/status/\(id)")
        guard let tweet = o["tweet"] as? [String: Any] else {
            throw AppError((o["message"] as? String) ?? "no post in the answer")
        }
        let items = fxMedia(tweet)
        if items.isEmpty, let quote = tweet["quote"] as? [String: Any] { return fxMedia(quote) }
        return items
    }

    private static func fxMedia(_ tweet: [String: Any]) -> [MediaItem] {
        let all = ((tweet["media"] as? [String: Any])?["all"] as? [[String: Any]]) ?? []
        return all.compactMap { m in
            guard let s = m["url"] as? String else { return nil }
            switch m["type"] as? String {
            case "photo":
                return photo(s)
            case "video", "gif":
                let best = ((m["variants"] as? [[String: Any]]) ?? [])
                    .filter { ($0["content_type"] as? String) == "video/mp4" }
                    .sorted { ($0["bitrate"] as? Int ?? 0) > ($1["bitrate"] as? Int ?? 0) }
                    .compactMap { $0["url"] as? String }
                return video(best + [s])
            default:
                return nil
            }
        }
    }

    // MARK: vxTwitter (gives only the best quality of each video)

    private static func fromVx(_ id: String) async throws -> [MediaItem] {
        let o = try await answer("https://api.vxtwitter.com/i/status/\(id)")
        let items = vxMedia(o)
        if items.isEmpty, let quote = o["qrt"] as? [String: Any] { return vxMedia(quote) }
        return items
    }

    private static func vxMedia(_ tweet: [String: Any]) -> [MediaItem] {
        let all = (tweet["media_extended"] as? [[String: Any]]) ?? []
        return all.compactMap { m in
            guard let s = m["url"] as? String else { return nil }
            switch m["type"] as? String {
            case "image": return photo(s)
            case "video", "gif": return video([s])
            default: return nil
            }
        }
    }

    // MARK: shared

    /// The original-size photo first, then the address as given.
    private static func photo(_ s: String) -> MediaItem? {
        guard let plain = URL(string: s) else { return nil }
        var urls: [URL] = []
        if var c = URLComponents(string: s) {
            c.queryItems = (c.queryItems ?? []).filter { $0.name != "name" } + [URLQueryItem(name: "name", value: "orig")]
            if let u = c.url { urls.append(u) }
        }
        if !urls.contains(plain) { urls.append(plain) }
        return .photo(RemoteFile(urls: urls))
    }

    private static func video(_ addresses: [String]) -> MediaItem? {
        var urls: [URL] = []
        for u in addresses.compactMap({ URL(string: $0) }) where !urls.contains(u) { urls.append(u) }
        return urls.isEmpty ? nil : .video(RemoteFile(urls: urls))
    }
}
