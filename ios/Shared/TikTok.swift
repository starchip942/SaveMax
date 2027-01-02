import AVFoundation
import Foundation

/// TikTok. The best file is the one the creator uploaded, from before TikTok's compression. TikTok
/// doesn't hand it out; TikWM does ("original" tasks), and MusicallyDown's and TikVid's HD buttons
/// give that very same file. So TikWM is asked directly, with the other two as backups. After those come
/// TikTok's own compressed versions, and last the Cloudflare helper.
/// None of those services can see private posts, so with one of those only TikTok itself is asked, with
/// your account. Your sign-in never goes to the services.
enum TikTok {
    static let helper = URL(string: "https://asafa.metesahin10.workers.dev/")!
    static let headers = ["User-Agent": Net.desktopUA, "Referer": "https://www.tiktok.com/"]

    static func methods(_ link: URL, _ quality: Quality) async throws -> [Method] {
        let full = try await resolve(link)
        let verdict = Verdict()
        let tikwm = Method(name: "TikWM") { try await tikwmStandard(full, quality) }
        let site = Method(name: "TikTok website") { try await website(full, quality) }
        let own = Method(name: "SaveMax helper") { try await viaHelper(full) }
        // Last, and named, because these settle for less quality.
        let small = [Method(name: "TikWM (smaller version)") { try await tikwmStandard(full, quality, smaller: true) },
                     Method(name: "SaveMax helper (smaller version)") { try await viaHelper(full, smaller: true) }]
        let mine = Method(name: "TikTok (your account)") { try await website(full, quality, WebLogin.tiktok) }
        if WebLogin.tiktok.isSignedIn, await isPrivate(full) {
            return [mine]
        }
        // Also when TikTok didn't call it private: posts can be for followers or signed-in people only.
        let account = WebLogin.tiktok.isSignedIn ? [mine] : []
        if full.path.contains("/photo/") { return [site, tikwm, own] + account }

        return [
            Method(name: "TikWM original upload") { try await original(quality, verdict) { try await tikwmOriginal(full) } },
            Method(name: "TikVid original upload") { try await original(quality, verdict) { try await tikvid(full) } },
            Method(name: "MusicallyDown original upload") {
                try await original(quality, verdict) {
                    let r = try await MusicallyDown.hdVideo(full)
                    guard r.hd else { throw AppError("HD wasn't offered") }
                    return r.urls
                }
            },
        ] + (quality == .best ? [tikwm, site] : [site, tikwm]) + [own] + account + small
    }

    /// Every kind of link → the post's full address, which also tells videos and photo posts apart.
    private static func resolve(_ link: URL) async throws -> URL {
        // If a short link can't be followed, the services still get it as it is; they can read it too.
        guard let url = try? await Links.resolved(link, .tiktok) else { return link }
        guard let id = Links.postID(url, .tiktok) else {
            throw AppError(Links.profile(url, .tiktok) == nil ? "Paste a link to a TikTok video or photo post"
                           : "That's a link to a profile. The Bulk tab can save all of it.")
        }
        let user = Links.profile(url, .tiktok) ?? "_"
        return URL(string: "https://www.tiktok.com/@\(user)/\(url.path.contains("/photo/") ? "photo" : "video")/\(id)")!
    }

    // MARK: the original upload

    /// The three "original" methods give the same file, so one look at its size is enough for all.
    private actor Verdict {
        private(set) var tooBig = false
        func setTooBig() { tooBig = true }
    }

    private static func original(_ quality: Quality, _ verdict: Verdict, _ find: () async throws -> [URL]) async throws -> Extraction {
        let tooBig = AppError("the original is above \(quality.rawValue)p")
        if await verdict.tooBig { throw tooBig }
        let urls = try await find()
        guard let first = urls.first else { throw AppError("no original file") }
        if let cap = quality.cap {
            guard let lines = await lines(first) else { throw AppError("couldn't check the size of the original") }
            if lines > cap {
                await verdict.setTooBig()
                throw tooBig
            }
        }
        return Extraction(items: [.video(RemoteFile(urls: urls, headers: headers))])
    }

    /// Short side of a video online, without downloading it. nil if that didn't work.
    private static func lines(_ url: URL) async -> Int? {
        try? await withTimeout(15) {
            guard let track = try await AVURLAsset(url: url).loadTracks(withMediaType: .video).first else { throw AppError("no video") }
            let size = try await track.load(.naturalSize)
            return Int(min(abs(size.width), abs(size.height)))
        }
    }

    /// TikWM allows about one request a second.
    private static func tikwmCall(_ request: URLRequest) async throws -> [String: Any] {
        for attempt in 1...3 {
            let o = try await Net.json(request)
            if intValue(o["code"]) == 0, let data = o["data"] as? [String: Any] { return data }
            let message = (o["msg"] as? String) ?? "no answer"
            guard attempt < 3, message.lowercased().contains("limit") else { throw AppError(message) }
            try await Task.sleep(nanoseconds: 1_200_000_000)
        }
        throw AppError("no answer")
    }

    private static func tikwmOriginal(_ link: URL) async throws -> [URL] {
        let ua = ["User-Agent": Net.desktopUA]
        let task = try await tikwmCall(Net.postForm("https://www.tikwm.com/api/video/task/submit",
                                                    ["url": link.absoluteString, "web": "1"], headers: ua))
        guard let id = task["task_id"] as? String, var c = URLComponents(string: "https://www.tikwm.com/api/video/task/result") else {
            throw AppError("no task")
        }
        c.queryItems = [URLQueryItem(name: "task_id", value: id)]
        // Ready at once for most videos; new ones can take a few seconds.
        for attempt in 0..<10 {
            if attempt > 0 { try await Task.sleep(nanoseconds: 1_500_000_000) }
            let result = try await tikwmCall(Net.request(c.url!, headers: ua))
            let status = intValue(result["status"])
            if status == 2 {
                let detail = result["detail"] as? [String: Any] ?? [:]
                let urls = ["play_url", "download_url"].compactMap { (detail[$0] as? String).flatMap(webURL) }
                if urls.isEmpty { throw AppError("no original file") }
                return urls
            }
            if status > 2 { throw AppError("couldn't get the original") }
        }
        throw AppError("the original wasn't ready in time")
    }

    private static func tikvid(_ link: URL) async throws -> [URL] {
        let o = try await Net.json(Net.postForm("https://tikvid.app/api/ajaxSearch", ["q": link.absoluteString, "lang": "en"],
                                                headers: ["User-Agent": Net.desktopUA]))
        guard let html = o["data"] as? String,
              let re = try? NSRegularExpression(pattern: #"<a\b[^>]*href="([^"]+)"[^>]*>([\s\S]*?)</a>"#) else { throw AppError("no answer") }
        for m in re.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let h = Range(m.range(at: 1), in: html), let t = Range(m.range(at: 2), in: html),
                  html[t].contains("MP4 HD") else { continue }
            let href = html[h].replacingOccurrences(of: "&amp;", with: "&")
            return [MusicallyDown.directURL(href), webURL(href)].compactMap { $0 }
        }
        throw AppError("HD wasn't offered")
    }

    // MARK: TikTok's own versions

    private static func tikwmStandard(_ link: URL, _ quality: Quality, smaller: Bool = false) async throws -> Extraction {
        let d = try await tikwmCall(Net.postForm("https://www.tikwm.com/api/", ["url": link.absoluteString, "hd": "1"],
                                                 headers: ["User-Agent": Net.desktopUA]))
        if let images = d["images"] as? [String], !images.isEmpty { return try photos(images.map { [$0] }) }
        var urls = ["hdplay", "play"].compactMap { (d[$0] as? String).flatMap(webURL) }
        guard let hd = urls.first else { throw AppError("no video link") }
        // hdplay is never above 1080p. For lower limits it has to be measured; if that fails, play is the safe one.
        if urls.count > 1, let cap = quality.cap, cap < 1080, (await lines(hd) ?? .max) > cap { urls.removeFirst() }
        if !smaller { urls = Array(urls.prefix(1)) }
        return Extraction(items: [.video(RemoteFile(urls: urls, headers: headers))])
    }

    /// The data TikTok puts in its pages for its own scripts.
    static func pageData(_ html: String) -> Any? {
        guard let mark = html.range(of: "__UNIVERSAL_DATA_FOR_REHYDRATION__"),
              let open = html.range(of: ">", range: mark.upperBound..<html.endIndex),
              let close = html.range(of: "</script>", range: open.upperBound..<html.endIndex) else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(html[open.upperBound..<close.lowerBound].utf8))
    }

    private static func postPage(_ link: URL, _ headers: [String: String]) async throws -> (html: String, url: URL, cookies: [String: String]) {
        // A photo post's own page doesn't have the pictures in it; the same post opened as a video does.
        let address = URL(string: link.absoluteString.replacingOccurrences(of: "/photo/", with: "/video/")) ?? link
        return try await Net.page(address, headers: headers.merging(["Accept-Language": "en-US,en;q=0.9"]) { a, _ in a })
    }

    /// Asked without your account: does TikTok call this post, or everything of its account, private?
    private static func isPrivate(_ link: URL) async -> Bool {
        guard let page = try? await postPage(link, headers) else { return false }
        return [10216, 10222].contains(status(page.html))
    }

    /// TikTok's own verdict on a post, 0 when all is well.
    private static func status(_ html: String) -> Int {
        pageData(html).flatMap { findObject("webapp.video-detail", in: $0) }.map { intValue($0["statusCode"]) } ?? 0
    }

    /// The versions TikTok's own web player picks from.
    private static func website(_ link: URL, _ quality: Quality, _ login: WebLogin? = nil) async throws -> Extraction {
        let page: (html: String, url: URL, cookies: [String: String])
        if let login { page = try await login.using { try await postPage(link, login.headers()) } } else { page = try await postPage(link, headers) }
        guard let data = pageData(page.html), let item = findObject("itemStruct", in: data) else {
            switch status(page.html) {
            case 10204: throw AppError("TikTok says this post was deleted")
            case 10216, 10222: throw AppError("TikTok says this post is private")
            default: throw AppError("TikTok didn't show the post")
            }
        }

        if let images = (item["imagePost"] as? [String: Any])?["images"] as? [[String: Any]] {
            return try photos(images.map { (($0["imageURL"] as? [String: Any])?["urlList"] as? [String]) ?? [] })
        }

        struct Version { let urls: [URL], lines: Int, bitrate: Int }
        let video = item["video"] as? [String: Any] ?? [:]
        let versions = ((video["bitrateInfo"] as? [[String: Any]]) ?? []).compactMap { b -> Version? in
            // bytevc2 is TikTok's private codec; media-video-hvc1 files have no sound
            guard let p = b["PlayAddr"] as? [String: Any], !((b["CodecType"] as? String) ?? "").contains("266"),
                  !((p["UrlKey"] as? String) ?? "").contains("bytevc2") else { return nil }
            let urls = ((p["UrlList"] as? [String]) ?? []).filter { !$0.contains("media-video-hvc1") }.compactMap(webURL)
            guard !urls.isEmpty else { return nil }
            return Version(urls: urls, lines: min(intValue(p["Width"]), intValue(p["Height"])), bitrate: intValue(b["Bitrate"]))
        }
        var urls = quality.allowed(versions) { $0.lines }.max { ($0.lines, $0.bitrate) < ($1.lines, $1.bitrate) }?.urls ?? []
        if urls.isEmpty, let s = video["playAddr"] as? String, let u = webURL(s) { urls = [u] }
        guard !urls.isEmpty else { throw AppError("no video link") }

        // The files are only given to whoever opened the page. This cookie proves it; the sign-in isn't needed for it.
        var h = headers
        if let login { h["User-Agent"] = login.headers()["User-Agent"] }
        if let pass = page.cookies["tt_chain_token"] ?? login?.cookies()["tt_chain_token"] { h["Cookie"] = "tt_chain_token=\(pass)" }
        return Extraction(items: [.video(RemoteFile(urls: urls, headers: h))])
    }

    private static func photos(_ lists: [[String]]) throws -> Extraction {
        // full-size JPEG first, WebP/HEIC last
        func score(_ u: URL) -> Int {
            let s = u.absoluteString.lowercased()
            return s.contains("jpeg") || s.contains("jpg") ? 0 : (s.contains("webp") || s.contains("heic") ? 2 : 1)
        }
        let files = try lists.map { list -> RemoteFile in
            let urls = list.compactMap(webURL).sorted { score($0) < score($1) }
            guard !urls.isEmpty else { throw AppError("one of the pictures couldn't be read") }
            return RemoteFile(urls: urls, headers: headers)
        }
        guard !files.isEmpty else { throw AppError("This photo post has no pictures") }
        return Extraction(items: files.map { .photo($0) }, previews: files.map { Preview(file: $0, isVideo: false) })
    }

    // MARK: the Cloudflare helper (MusicallyDown from another address; also does photo posts)

    private static func viaHelper(_ link: URL, smaller: Bool = false) async throws -> Extraction {
        var c = URLComponents(url: helper, resolvingAgainstBaseURL: false)!
        c.queryItems = [URLQueryItem(name: "url", value: link.absoluteString)]
        let o = try await Net.json(Net.request(c.url!))
        guard o["ok"] as? Bool == true else {
            throw AppError((o["error"] as? String) ?? "couldn't get this post")
        }
        if (o["type"] as? String) == "photo" { return try photos((o["images"] as? [[String]]) ?? []) }

        if !smaller && o["hd"] as? Bool == false { throw AppError("HD wasn't offered") }
        var urls: [URL] = []
        for key in ["direct", "proxied"] {
            if let s = o[key] as? String, let u = webURL(s), !urls.contains(u) { urls.append(u) }
        }
        guard let first = urls.first else { throw AppError("no video link") }
        // last resort: stream it through the helper
        var p = URLComponents(url: helper, resolvingAgainstBaseURL: false)!
        p.queryItems = [URLQueryItem(name: "file", value: first.absoluteString)]
        if let u = p.url { urls.append(u) }
        return Extraction(items: [.video(RemoteFile(urls: urls, headers: headers))])
    }
}
