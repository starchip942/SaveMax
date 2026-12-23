import Foundation

/// X / Twitter. X never gives out the uploaded file; the largest MP4 it makes is the best there is.
/// X itself is asked first (as a visitor who isn't signed in), then FxTwitter and vxTwitter, which also
/// know some posts X hides from visitors.
enum Twitter {
    static func methods(_ link: URL, _ quality: Quality) async throws -> [Method] {
        guard let id = Links.postID(try await Links.resolved(link, .twitter), .twitter) else {
            throw AppError("Paste a link to a post (it has /status/ in it)")
        }
        // Only the last one settles for a smaller file, and says so.
        let sources: [(String, (String, Quality) async throws -> [MediaItem])] =
            [("X website", { try await fromX($0, $1) }), ("FxTwitter", fromFx), ("vxTwitter", fromVx),
             ("X website (smaller version)", { try await fromX($0, $1, smaller: true) })]
        return sources.map { name, source in
            Method(name: name) {
                let items: [MediaItem]
                do { items = try await source(id, quality) } catch let error where !(error is NotShown) {
                    try Task.checkCancellation()
                    try await Task.sleep(nanoseconds: 700_000_000)   // these often work the second time
                    items = try await source(id, quality)
                }
                return Extraction(items: items)
            }
        }
    }

    /// A clear no, so asking again is pointless.
    private struct NotShown: LocalizedError { var errorDescription: String? { "X doesn't show this post to visitors" } }

    /// Every part has to be readable, otherwise the next method gets a try.
    private static func complete(_ media: [[String: Any]], _ read: ([String: Any]) -> MediaItem?) throws -> [MediaItem] {
        try media.map { m in
            guard let item = read(m) else { throw AppError("part of the post couldn't be read") }
            return item
        }
    }

    // MARK: X's own site

    /// The key every visitor of x.com gets in the site's own code; it isn't tied to an account.
    private static let webKey = "Bearer AAAAAAAAAAAAAAAAAAAAANRILgAAAAAAnNwIzUejRCOuH5E6I8xnZz4puTs%3D1Zv7ttfk8LF81IUq16cHjhLTvJu4FA33AGWWjCpTnA"

    private static func fromX(_ id: String, _ quality: Quality, smaller: Bool = false) async throws -> [MediaItem] {
        var headers = ["Authorization": webKey, "User-Agent": Net.desktopUA]
        let guest = try await Net.json(Net.request(URL(string: "https://api.x.com/1.1/guest/activate.json")!, method: "POST", headers: headers))
        guard let token = guest["guest_token"] as? String else { throw AppError("no visitor pass") }
        headers["x-guest-token"] = token

        let on = ["creator_subscriptions_tweet_preview_api_enabled", "tweetypie_unmention_optimization_enabled",
                  "responsive_web_edit_tweet_api_enabled", "graphql_is_translatable_rweb_tweet_is_translatable_enabled",
                  "view_counts_everywhere_api_enabled", "longform_notetweets_consumption_enabled",
                  "freedom_of_speech_not_reach_fetch_enabled", "standardized_nudges_misinfo",
                  "tweet_with_visibility_results_prefer_gql_limited_actions_policy_enabled",
                  "longform_notetweets_rich_text_read_enabled", "longform_notetweets_inline_media_enabled",
                  "responsive_web_graphql_exclude_directive_enabled", "responsive_web_graphql_timeline_navigation_enabled"]
        let off = ["responsive_web_twitter_article_tweet_consumption_enabled", "tweet_awards_web_tipping_enabled",
                   "verified_phone_label_enabled", "responsive_web_media_download_video_enabled",
                   "responsive_web_graphql_skip_user_profile_image_extensions_enabled", "responsive_web_enhance_cards_enabled"]
        var features: [String: Bool] = [:]
        on.forEach { features[$0] = true }
        off.forEach { features[$0] = false }
        let query = Net.form([
            "variables": try jsonText(["tweetId": id, "withCommunity": false, "includePromotedContent": false, "withVoice": false] as [String: Any]),
            "features": try jsonText(features), "fieldToggles": #"{"withArticleRichContentState":false}"#,
        ])
        let address = "https://api.x.com/graphql/2ICDjqPd81tulZcYrtpTuQ/TweetResultByRestId?" + String(decoding: query, as: UTF8.self)
        let o = try await Net.json(Net.request(URL(string: address)!, headers: headers))
        guard let found = ((o["data"] as? [String: Any])?["tweetResult"] as? [String: Any])?["result"] as? [String: Any] else {
            throw NotShown()
        }
        let tweet = (found["tweet"] as? [String: Any]) ?? found   // posts with limited replies are wrapped once more
        guard tweet["legacy"] is [String: Any] else { throw NotShown() }
        let items = try xMedia(tweet, quality, smaller)
        if items.isEmpty, let quote = (tweet["quoted_status_result"] as? [String: Any])?["result"] as? [String: Any] {
            return try xMedia((quote["tweet"] as? [String: Any]) ?? quote, quality, smaller)
        }
        return items
    }

    private static func xMedia(_ tweet: [String: Any], _ quality: Quality, _ smaller: Bool) throws -> [MediaItem] {
        let legacy = tweet["legacy"] as? [String: Any]
        let all = ((legacy?["extended_entities"] as? [String: Any])?["media"] as? [[String: Any]]) ?? []
        return try complete(all) { m in
            if (m["type"] as? String) == "photo" { return (m["media_url_https"] as? String).flatMap { photo($0, smaller: smaller) } }
            let versions = ranked((m["video_info"] as? [String: Any])?["variants"], quality)
            return video(smaller ? versions : Array(versions.prefix(1)))
        }
    }

    // MARK: the two services

    private static func answer(_ address: String) async throws -> [String: Any] {
        try await Net.json(Net.request(URL(string: address)!, headers: ["User-Agent": "SaveMax/1.0"]))
    }

    // MARK: FxTwitter

    private static func fromFx(_ id: String, _ quality: Quality) async throws -> [MediaItem] {
        let o = try await answer("https://api.fxtwitter.com/i/status/\(id)")
        guard let tweet = o["tweet"] as? [String: Any] else {
            throw AppError((o["message"] as? String) ?? "no post in the answer")
        }
        let items = try fxMedia(tweet, quality)
        if items.isEmpty, let quote = tweet["quote"] as? [String: Any] { return try fxMedia(quote, quality) }
        return items
    }

    private static func fxMedia(_ tweet: [String: Any], _ quality: Quality) throws -> [MediaItem] {
        let all = ((tweet["media"] as? [String: Any])?["all"] as? [[String: Any]]) ?? []
        return try complete(all) { m in
            guard let s = m["url"] as? String else { return nil }
            switch m["type"] as? String {
            case "photo":
                return photo(s)
            case "video", "gif":
                let best = ranked(m["variants"], quality)
                return video([best.first ?? s])
            default:
                return nil
            }
        }
    }

    // MARK: vxTwitter (gives only the best quality of each video)

    private static func fromVx(_ id: String, _ quality: Quality) async throws -> [MediaItem] {
        let o = try await answer("https://api.vxtwitter.com/i/status/\(id)")
        let items = try vxMedia(o)
        if items.isEmpty, let quote = o["qrt"] as? [String: Any] { return try vxMedia(quote) }
        return items
    }

    private static func vxMedia(_ tweet: [String: Any]) throws -> [MediaItem] {
        let all = (tweet["media_extended"] as? [[String: Any]]) ?? []
        return try complete(all) { m in
            guard let s = m["url"] as? String else { return nil }
            switch m["type"] as? String {
            case "image": return photo(s)
            case "video", "gif": return video([s])
            default: return nil
            }
        }
    }

    // MARK: shared

    /// MP4 addresses within the quality limit, best first. The size is part of the address (/1280x720/).
    private static func ranked(_ variants: Any?, _ quality: Quality) -> [String] {
        func bitrate(_ v: [String: Any]) -> Int { intValue(v["bitrate"]) }
        func lines(_ v: [String: Any]) -> Int {
            let address = (v["url"] as? String) ?? ""
            return min(Int(capture(#"/(\d+)x\d+/"#, address) ?? "") ?? 0, Int(capture(#"/\d+x(\d+)/"#, address) ?? "") ?? 0)
        }
        let mp4 = ((variants as? [[String: Any]]) ?? []).filter { ($0["content_type"] as? String) == "video/mp4" }
        return quality.allowed(mp4, lines: lines).sorted { bitrate($0) > bitrate($1) }.compactMap { $0["url"] as? String }
    }

    /// The original-size photo. With `smaller` also the address as given, which is a reduced one.
    private static func photo(_ s: String, smaller: Bool = false) -> MediaItem? {
        guard let plain = webURL(s) else { return nil }
        var urls: [URL] = []
        if var c = URLComponents(string: s) {
            c.queryItems = (c.queryItems ?? []).filter { $0.name != "name" } + [URLQueryItem(name: "name", value: "orig")]
            if let u = c.url { urls.append(u) }
        }
        if (smaller || urls.isEmpty) && !urls.contains(plain) { urls.append(plain) }
        return .photo(RemoteFile(urls: urls))
    }

    private static func video(_ addresses: [String]) -> MediaItem? {
        var urls: [URL] = []
        for u in addresses.compactMap(webURL) where !urls.contains(u) { urls.append(u) }
        return urls.isEmpty ? nil : .video(RemoteFile(urls: urls))
    }
}
