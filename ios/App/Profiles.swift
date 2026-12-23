import Foundation

/// Lists the posts of a TikTok or Instagram profile. The posts themselves are then saved like any other link.
enum Profiles {
    struct Post {
        let id: String
        let link: URL
        /// Both sites number their posts in the order they were made.
        let number: UInt64
    }

    struct Found {
        let posts: [Post]
        /// Why older posts may be missing, nil when the list is complete.
        let missing: String?
    }

    typealias Progress = @MainActor (Int) -> Void

    /// Newest first, at most `limit` posts (nil for all of them).
    static func posts(of username: String, on platform: Platform, limit: Int?, progress: @escaping Progress) async throws -> Found {
        switch platform {
        case .tiktok: return try await tiktok(username, limit, progress)
        case .instagram: return try await instagram(username, limit, progress)
        default: throw AppError("\(platform.rawValue) profiles can't be downloaded")
        }
    }

    /// Collects pages of posts without doubles.
    private struct Pile {
        let limit: Int?
        private(set) var posts: [Post] = []
        private var ids = Set<String>()
        /// Both sites put up to three pinned posts first, however old, so a few extra are needed to find the newest.
        var isFull: Bool { limit.map { posts.count >= $0 + 3 } ?? false }

        init(limit: Int?) { self.limit = limit }

        func found(missing: String? = nil) -> Found {
            let newest = posts.sorted { $0.number > $1.number }
            return Found(posts: limit.map { Array(newest.prefix($0)) } ?? newest, missing: missing)
        }

        /// Returns how many were new.
        mutating func add(_ page: [Post]) -> Int {
            var fresh = 0
            for post in page where !isFull && ids.insert(post.id).inserted {
                posts.append(post)
                fresh += 1
            }
            return fresh
        }
    }

    private static func pause(_ seconds: Double) async throws {
        try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }

    // MARK: TikTok (the list TikTok's website uses, walked back in time by date)

    private static func tiktok(_ username: String, _ limit: Int?, _ progress: @escaping Progress) async throws -> Found {
        let (secUid, headers) = try await tiktokID(username)
        var pile = Pile(limit: limit)
        var cursor = Int(Date().timeIntervalSince1970 * 1000)
        var device = newDevice(), repeats = 0

        while !pile.isFull {
            var c = URLComponents(string: "https://www.tiktok.com/api/creator/item_list/")!
            c.queryItems = [
                "aid": "1988", "app_language": "en", "app_name": "tiktok_web", "browser_language": "en-US",
                "browser_name": "Mozilla", "browser_online": "true", "browser_platform": "Win32",
                "browser_version": "5.0 (Windows)", "channel": "tiktok_web", "cookie_enabled": "true", "count": "15",
                "cursor": String(cursor), "device_id": device, "device_platform": "web_pc", "focus_state": "true",
                "from_page": "user", "history_len": "2", "is_fullscreen": "false", "is_page_visible": "true",
                "language": "en", "os": "windows", "priority_region": "", "referer": "", "region": "US",
                "screen_height": "1080", "screen_width": "1920", "secUid": secUid, "type": "1", "tz_name": "UTC",
                "verifyFp": "verify_" + String((0..<7).map { _ in "0123456789abcdef".randomElement()! }), "webcast_language": "en",
            ].map { URLQueryItem(name: $0.key, value: $0.value) }
            let page: [String: Any]
            do {
                page = try await retrying {
                    func ask() async throws -> [String: Any] { try await Net.json(Net.request(c.url!, headers: headers)) }
                    let answer = headers["Cookie"] == nil ? try await ask() : try await WebLogin.tiktok.using(ask)
                    guard intValue(answer["statusCode"]) == 0, answer["itemList"] != nil || answer["hasMorePrevious"] != nil else {
                        throw AppError("TikTok stopped sending posts")
                    }
                    return answer
                }
            } catch {
                try Task.checkCancellation()
                guard !pile.posts.isEmpty else { throw error }
                return pile.found(missing: error.localizedDescription)
            }
            let items = (page["itemList"] as? [[String: Any]]) ?? []

            let fresh = pile.add(items.compactMap { item in
                guard let id = item["id"] as? String else { return nil }
                let kind = item["imagePost"] == nil ? "video" : "photo"
                return URL(string: "https://www.tiktok.com/@\(username)/\(kind)/\(id)").map { Post(id: id, link: $0, number: UInt64(id) ?? 0) }
            })
            await progress(pile.posts.count)
            if !items.isEmpty && fresh == 0 && !pile.isFull {
                // TikTok sometimes keeps sending the same page; a new device number gets it going again.
                repeats += 1
                if repeats > 3 { return pile.found(missing: "TikTok kept sending the same posts") }
                device = newDevice()
                continue
            }
            repeats = 0

            let before = cursor
            cursor = intValue(items.last?["createTime"]) * 1000
            if cursor == 0 || cursor == before { cursor = before - 7 * 86_400_000 }   // nothing in this stretch, go back a week
            guard page["hasMorePrevious"] as? Bool == true, cursor > 1_472_706_000_000 else { break }   // TikTok began in 2016
            try await pause(.random(in: 0.8...1.5))
        }
        if pile.posts.isEmpty { throw AppError("TikTok shows no posts of @\(username)") }
        return pile.found()
    }

    private static func newDevice() -> String { String(Int.random(in: 7_250_000_000_000_000_000...7_325_099_899_999_994_577)) }

    /// The profile's internal number, and the headers to ask for its posts with. Only a private profile
    /// is asked for with your account.
    private static func tiktokID(_ username: String) async throws -> (id: String, headers: [String: String]) {
        do { return (try await tiktokID(username, TikTok.headers), TikTok.headers) } catch let error as Private {
            guard WebLogin.tiktok.isSignedIn else { throw error }
            let mine = WebLogin.tiktok.headers()
            do { return (try await tiktokID(username, mine, asOwner: true), mine) } catch is Private {
                throw AppError("Your TikTok account can't see @\(username), or it was signed out")
            }
        }
    }

    private static func tiktokID(_ username: String, _ headers: [String: String], asOwner: Bool = false) async throws -> String {
        try await retrying {
            func ask() async throws -> (html: String, url: URL, cookies: [String: String]) {
                try await Net.page(URL(string: "https://www.tiktok.com/@\(username)")!, headers: headers)
            }
            let page = asOwner ? try await WebLogin.tiktok.using(ask) : try await ask()
            guard let data = TikTok.pageData(page.html) else { throw AppError("TikTok didn't show the profile") }
            let detail = findObject("webapp.user-detail", in: data)
            let user = (detail?["userInfo"] as? [String: Any])?["user"] as? [String: Any]
            if intValue(detail?["statusCode"]) == 10222 || (!asOwner && user?["privateAccount"] as? Bool == true) { throw Private(username: username) }
            guard let id = user?["secUid"] as? String, !id.isEmpty else { throw Final("There's no TikTok profile called @\(username)") }
            return id
        }
    }

    private struct Private: LocalizedError {
        let username: String
        var errorDescription: String? { "@\(username) is a private account. If you follow it, sign in to TikTok first." }
    }

    /// An answer that won't change by asking again.
    private struct Final: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private static func retrying<T>(_ work: () async throws -> T) async throws -> T {
        for wait in [2.0, 6.0] {
            do { return try await work() } catch let error where !(error is Final || error is Private || error is SignedOut) {
                try Task.checkCancellation()
                try await pause(wait)
            }
        }
        return try await work()
    }

    // MARK: Instagram

    /// Public profiles are read as a visitor, which keeps your account out of it. Only a profile that
    /// visitors can't see is asked for with your account.
    private static func instagram(_ username: String, _ limit: Int?, _ progress: @escaping Progress) async throws -> Found {
        do { return try await asVisitor(username, limit, progress) } catch {
            try Task.checkCancellation()
            guard WebLogin.instagram.isSignedIn else {
                throw error is Final ? AppError("Instagram shows visitors no posts of @\(username). Check the name. If it's a private account you follow, sign in to Instagram first.") : error
            }
            return try await withAccount(username, limit, progress)
        }
    }

    private static func read(_ connection: [String: Any]) -> (posts: [Post], next: String?) {
        let posts = ((connection["edges"] as? [[String: Any]]) ?? []).compactMap { edge -> Post? in
            guard let code = (edge["node"] as? [String: Any])?["code"] as? String,
                  let link = URL(string: "https://www.instagram.com/p/\(code)/") else { return nil }
            return Post(id: code, link: link, number: Instagram.mediaID(code).flatMap { UInt64($0) } ?? 0)
        }
        let info = connection["page_info"] as? [String: Any]
        return (posts, info?["has_next_page"] as? Bool == true ? info?["end_cursor"] as? String : nil)
    }

    /// Goes through the pages. `load` gets the place to continue from, nil for the first page.
    private static func collect(_ limit: Int?, _ progress: @escaping Progress,
                                _ load: (String?) async throws -> [String: Any]) async throws -> Found {
        var pile = Pile(limit: limit)
        var place: String?
        repeat {
            let page: (posts: [Post], next: String?)
            do { page = read(try await load(place)) } catch {
                try Task.checkCancellation()
                guard !pile.posts.isEmpty else { throw error }
                return pile.found(missing: error.localizedDescription)   // what's there is still worth saving
            }
            let fresh = pile.add(page.posts)
            await progress(pile.posts.count)
            place = fresh == 0 ? nil : page.next
            if place != nil && !pile.isFull { try await pause(.random(in: 1...2)) }
        } while place != nil && !pile.isFull
        return pile.found()
    }

    private static func asVisitor(_ username: String, _ limit: Int?, _ progress: @escaping Progress) async throws -> Found {
        let noCrawler = ["__relay_internal__pv__PolarisSEOIsCrawlerrelayprovider": false]
        var userID = ""
        let found = try await collect(limit, progress) { place in
            try await retrying {
                let name = "PolarisLoggedOutDesktopWWWProfilePostsTabContentQuery"
                var variables: [String: Any] = noCrawler
                variables["first"] = 12
                let answer: [String: Any]
                if let place {
                    variables["after"] = place
                    variables["id"] = userID
                    answer = try await Instagram.visitorQuery(name + "_connection", "28904005159232689", variables)
                } else {
                    variables["username"] = username
                    answer = try await Instagram.visitorQuery(name, "29483846714553007", variables)
                    guard let data = answer["data"] as? [String: Any] else { throw AppError("Instagram didn't answer. Wait a few minutes and try again.") }
                    guard let user = data["xig_user_by_username"] as? [String: Any] else { throw Final("not shown") }
                    userID = (user["id"] as? String) ?? ""
                }
                guard let list = findObject("polaris_ordered_timeline_connection", in: answer) else {
                    if place == nil { throw Final("not shown") }
                    throw AppError("Instagram stopped sending posts. Wait a few minutes and try again.")
                }
                return list
            }
        }
        if found.posts.isEmpty { throw Final("not shown") }
        return found
    }

    private static func withAccount(_ username: String, _ limit: Int?, _ progress: @escaping Progress) async throws -> Found {
        try await WebLogin.instagram.using { try await accountPosts(username, limit, progress) }
    }

    private static func accountPosts(_ username: String, _ limit: Int?, _ progress: @escaping Progress) async throws -> Found {
        var headers = WebLogin.instagram.headers()
        let address = URL(string: "https://www.instagram.com/\(username)/")!
        var pageHeaders = headers
        for (k, v) in ["Accept": "text/html,application/xhtml+xml", "Sec-Fetch-Site": "none",
                       "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document"] { pageHeaders[k] = v }
        let html = String(decoding: try await Net.data(Net.request(address, headers: pageHeaders)), as: UTF8.self)
        guard let dtsg = capture(#""DTSGInitialData",\[\],\{"token":"([^"]+)""#, html) ?? capture(#""dtsg":\{"token":"([^"]+)""#, html),
              let lsd = capture(#""LSD",\[\],\{"token":"([^"]+)""#, html) else {
            throw AppError("Instagram wants you to sign in again")
        }

        let name = "PolarisProfilePostsTabContentQuery_connection"
        var doc = "30713472481587388", lookedUp = false
        for (k, v) in ["X-FB-LSD": lsd, "X-FB-Friendly-Name": name, "Origin": "https://www.instagram.com",
                       "Referer": address.absoluteString, "Sec-Fetch-Site": "same-origin", "Sec-Fetch-Mode": "cors",
                       "Sec-Fetch-Dest": "empty"] { headers[k] = v }
        var variables: [String: Any] = [
            "before": NSNull(), "last": NSNull(), "first": 12, "username": username, "include_multi_captions": true,
            "data": ["count": 12, "include_reel_media_seen_timestamp": true, "include_relationship_info": true,
                     "latest_besties_reel_media": true, "latest_reel_media": true] as [String: Any],
        ]
        for on in ["MultiCaptionCarouselEnabled", "LinksInMediaEnabled", "ProductTagIndicatorEnabled", "ShortDramaEnabled",
                   "FeaturesViewCountEnabled", "ThreadsStyleCommentsEnabled"] { variables["__relay_internal__pv__Polaris\(on)relayprovider"] = true }
        for off in ["SEOIsCrawler", "ReelsRecoDebugOverlayEnabled", "IsMobileWeb"] { variables["__relay_internal__pv__Polaris\(off)relayprovider"] = false }

        let found = try await collect(limit, progress) { place in
            variables["after"] = place ?? NSNull()
            func ask() async throws -> [String: Any]? {
                let o = try await Net.json(Net.postForm("https://www.instagram.com/graphql/query", [
                    "fb_dtsg": dtsg, "jazoest": "2" + String(dtsg.utf8.reduce(0) { $0 + Int($1) }), "lsd": lsd,
                    "fb_api_caller_class": "RelayModern", "fb_api_req_friendly_name": name, "server_timestamps": "true",
                    "variables": try jsonText(variables), "doc_id": doc,
                ], headers: headers))
                return findObject("xdt_api__v1__feed__user_timeline_graphql_connection", in: o)
            }
            if let list = try await retrying(ask) { return list }
            // Instagram renumbers this query now and then; the current number is in the site's own scripts.
            if !lookedUp {
                lookedUp = true
                if let now = await queryNumber(name, html) {
                    doc = now
                    if let list = try await ask() { return list }
                }
            }
            throw AppError("Instagram didn't give your account the posts of @\(username)")
        }
        if found.posts.isEmpty { throw AppError("@\(username) has no posts your account can see") }
        return found
    }

    private static func queryNumber(_ name: String, _ html: String) async -> String? {
        guard let re = try? NSRegularExpression(pattern: #"https:\\?/\\?/static\.cdninstagram\.com\\?/rsrc\.php[^"' ]+?\.js[^"' ]*"#) else { return nil }
        let clean = html.replacingOccurrences(of: "&amp;", with: "&")
        var seen = Set<String>()
        for m in re.matches(in: clean, range: NSRange(clean.startIndex..., in: clean)) {
            guard let r = Range(m.range, in: clean), seen.count < 40, !Task.isCancelled else { continue }
            let s = clean[r].replacingOccurrences(of: "\\/", with: "/").replacingOccurrences(of: "\\u0025", with: "%")
            guard seen.insert(s).inserted, let url = webURL(s),
                  let data = try? await Net.data(Net.request(url, headers: ["User-Agent": Net.desktopUA])) else { continue }
            let script = String(decoding: data, as: UTF8.self)
            if let id = capture("\"" + name + #"_instagramRelayOperation",\[\].{0,150}?exports="(\d+)""#, script) { return id }
        }
        return nil
    }
}
