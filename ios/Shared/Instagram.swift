import Foundation
import VideoToolbox

/// Instagram posts, reels and carousels. Public posts are read as a visitor. For posts visitors
/// can't see, such as those of private accounts you follow, sign in once inside the app.
/// Either way the best stream comes from the DASH list, the same one Instagram's player uses. Requests say
/// they're Safari to get H.264, which Photos can play, but there Instagram stops at 720p. Chrome gets 1080p,
/// up to 60 pictures a second, in VP9; if that's sharper it's taken and converted on the phone.
enum Instagram {
    static let appID = "936619743392459"
    static let headersCDN = ["User-Agent": Net.desktopUA, "Referer": "https://www.instagram.com/"]

    static func methods(_ link: URL, _ quality: Quality) async throws -> [Method] {
        guard let code = Links.postID(try await Links.resolved(link, .instagram), .instagram), let id = mediaID(code) else { throw AppError("Paste a link to an Instagram post or reel. For a whole profile, use the Bulk tab.") }

        let visitor = Method(name: "Instagram (without signing in)") { try await asVisitor(id, code, quality) }
        let plain = Method(name: "Instagram (without signing in, not converted)") { try await asVisitor(id, code, quality, sharpest: false) }
        let page = Method(name: "Instagram post page") { try await fromPage(code, quality) }
        // Instagram's ready-made file has a lower bitrate; only for when joining picture and sound fails
        let ready = Method(name: "Instagram (ready-made file)") { try await asVisitor(id, code, quality, ready: true) }
        guard WebLogin.instagram.isSignedIn else { return [visitor, plain, page, ready] }
        // Visitor first: the files are the same, and your account isn't used more than needed.
        return [visitor, plain, Method(name: "Instagram (your account)") { try await fromAPI(id, quality) }, page, ready,
                Method(name: "Instagram (your account, ready-made file)") { try await fromAPI(id, quality, ready: true) }]
    }

    /// Shortcode → numeric media ID (Instagram's own base64 alphabet).
    static func mediaID(_ code: String) -> String? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        var id: UInt64 = 0
        for ch in code.prefix(11) {
            guard let i = alphabet.firstIndex(of: ch) else { return nil }
            let (m, o1) = id.multipliedReportingOverflow(by: 64)
            let (a, o2) = m.addingReportingOverflow(UInt64(i))
            if o1 || o2 { return nil }
            id = a
        }
        return String(id)
    }

    // MARK: signed in: the web app's own media API (has the DASH list with the best quality)

    private static func fromAPI(_ id: String, _ quality: Quality, ready: Bool = false) async throws -> Extraction {
        let o = try await WebLogin.instagram.using {
            try await Net.json(Net.request(URL(string: "https://www.instagram.com/api/v1/media/\(id)/info/")!,
                                           headers: WebLogin.instagram.headers()))
        }
        guard let media = (o["items"] as? [[String: Any]])?.first else { throw AppError("Instagram sent no post") }
        return try extraction(media, quality, ready: ready)
    }

    /// Signed in or not, Instagram describes a post the same way.
    private static func extraction(_ media: [String: Any], _ quality: Quality, ready: Bool = false) throws -> Extraction {
        let items = try parts(media).map { part -> MediaItem in
            guard let found = item(part, quality, ready) else { throw AppError("part of the post couldn't be read") }
            return found
        }
        let previews = zip(parts(media), items).map { part, item -> Preview in
            if case .photo(let file) = item { return Preview(file: file, isVideo: false) }
            return Preview(file: remote(pictures(part), smaller: true), isVideo: true)   // a video's cover
        }
        return Extraction(items: items, previews: previews)
    }

    private static func pictures(_ m: [String: Any]) -> [[String: Any]] {
        ((m["image_versions2"] as? [String: Any])?["candidates"] as? [[String: Any]]) ?? []
    }

    private static func parts(_ media: [String: Any]) -> [[String: Any]] {
        let carousel = (media["carousel_media"] as? [[String: Any]]) ?? []
        return carousel.isEmpty ? [media] : carousel
    }

    private static func item(_ m: [String: Any], _ quality: Quality, _ ready: Bool) -> MediaItem? {
        func lines(_ v: [String: Any]) -> Int { min(intValue(v["width"]), intValue(v["height"])) }
        let versions = quality.allowed((m["video_versions"] as? [[String: Any]]) ?? [], lines: lines)
        let single = remote(versions, smaller: ready)
        let manifest = m["video_dash_manifest"] as? String
        guard single != nil || manifest != nil || intValue(m["media_type"]) == 2 else {
            return remote(pictures(m), smaller: ready).map { .photo($0) }
        }

        // From here it's a video, so its cover picture is never an answer.
        guard !ready, let manifest else { return single.map { .video($0) } }
        guard let dash = DASH.best(manifest, quality) else { return nil }   // the ready-made file has its own turn, under its own name
        guard dash.lines >= versions.map(lines).max() ?? 0 else { return single.map { .video($0) } }
        let video = RemoteFile(urls: [dash.video], headers: headersCDN)
        if let audio = dash.audio { return .split(video: video, audio: RemoteFile(urls: [audio], headers: headersCDN)) }
        // no sound in the list: fine for silent posts, otherwise the single file has it
        if let single, (m["has_audio"] as? Bool) != false { return .video(single) }
        return .video(video)
    }

    /// Largest first. Without sizes Instagram's own order stays, which is also best first. The smaller ones
    /// only come along when asked for.
    private static func remote(_ list: [[String: Any]], smaller: Bool) -> RemoteFile? {
        let sorted = list.enumerated().sorted { (pixels($0.element), -$0.offset) > (pixels($1.element), -$1.offset) }.map(\.element)
        let most = sorted.first.map(pixels) ?? 0
        let urls = (smaller ? sorted : most == 0 ? Array(sorted.prefix(1)) : sorted.filter { pixels($0) == most })
            .compactMap { ($0["url"] as? String).flatMap(webURL) }
        return urls.isEmpty ? nil : RemoteFile(urls: urls, headers: headersCDN)
    }

    private static func pixels(_ d: [String: Any]) -> Int { intValue(d["width"]) &* intValue(d["height"]) }

    // MARK: not signed in: what the website asks for when a visitor opens a post

    private static func asVisitor(_ id: String, _ code: String, _ quality: Quality, ready: Bool = false, sharpest: Bool = true) async throws -> Extraction {
        func ask(_ browser: String) async throws -> [String: Any] {
            try visitorMedia(try await visitorQuery("PolarisLoggedOutDesktopWWWPostRootContentQuery", "27130156389949648", ["media_id": id],
                                                    from: "https://www.instagram.com/p/\(code)/", as: browser))
        }
        let media = try await ask(WebLogin.userAgent)
        var found = try extraction(media, quality, ready: ready)
        let plain = parts(media).map { ($0["video_dash_manifest"] as? String).map { DASH.best($0, quality)?.lines ?? 0 } }
        guard sharpest, !ready, plain.contains(where: { $0 != nil }) else { return found }

        let other = parts(try await ask(Net.desktopUA))
        guard other.count == plain.count else { throw AppError("Instagram gave two different answers") }
        for (n, part) in other.enumerated() {
            guard let lines = plain[n], let manifest = part["video_dash_manifest"] as? String,
                  let sharp = DASH.best(manifest, quality, vp9: true), sharp.lines > lines,
                  quality.cap.map({ sharp.lines <= $0 }) ?? true,
                  sharp.audio != nil || part["has_audio"] as? Bool == false else { continue }
            func file(_ url: URL) -> RemoteFile { RemoteFile(urls: [url], headers: headersCDN) }
            found.items[n] = .convert(video: file(sharp.video), audio: sharp.audio.map(file))
            found.note = "converted from VP9 to H.265"
        }
        return found
    }

    /// One of the questions Instagram's website asks for someone who isn't signed in.
    static func visitorQuery(_ name: String, _ number: String, _ variables: [String: Any],
                             from page: String = "https://www.instagram.com/", as browser: String = WebLogin.userAgent) async throws -> [String: Any] {
        let lsd = "AVqbxe3J_YA"   // any value works, as long as the form and the header match
        return try await Net.json(Net.postForm("https://www.instagram.com/api/graphql", [
            "lsd": lsd, "fb_api_caller_class": "RelayModern", "fb_api_req_friendly_name": name,
            "server_timestamps": "true", "variables": try jsonText(variables), "doc_id": number,
        ], headers: [
            "User-Agent": browser, "X-IG-App-ID": appID, "X-ASBD-ID": "359341", "X-IG-WWW-Claim": "0",
            "X-FB-LSD": lsd, "X-FB-Friendly-Name": name, "X-Requested-With": "XMLHttpRequest",
            "Origin": "https://www.instagram.com", "Referer": page,
            // without these Instagram answers with its start page
            "Sec-Fetch-Site": "same-origin", "Sec-Fetch-Mode": "cors", "Sec-Fetch-Dest": "empty",
        ]))
    }

    /// The same data, when Instagram puts it in the page itself.
    private static func fromPage(_ code: String, _ quality: Quality) async throws -> Extraction {
        let page = try await Net.page(URL(string: "https://www.instagram.com/p/\(code)/")!,
                                      headers: [
            "User-Agent": WebLogin.userAgent, "Accept-Language": "en-US,en;q=0.9", "Accept": "text/html,application/xhtml+xml",
            "Sec-Fetch-Site": "none", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document", "Upgrade-Insecure-Requests": "1",
        ])
        if page.url.path.hasPrefix("/accounts/login") { throw AppError("Instagram asks to sign in") }
        for part in page.html.components(separatedBy: "<script").dropFirst() where part.contains("xig_polaris_media") {
            guard let open = part.range(of: ">"), let close = part.range(of: "</script>"), open.upperBound <= close.lowerBound,
                  let json = try? JSONSerialization.jsonObject(with: Data(part[open.upperBound..<close.lowerBound].utf8)) else { continue }
            return try extraction(try visitorMedia(json), quality)
        }
        throw AppError("the post isn't in the page")
    }

    private static func visitorMedia(_ json: Any) throws -> [String: Any] {
        guard let media = findObject("xig_polaris_media", in: json)?["if_not_gated_logged_out"] as? [String: Any] else {
            throw AppError("Instagram doesn't show this post to visitors")
        }
        return media
    }
}

/// Reads an MPEG-DASH list and picks the highest-quality picture and sound streams.
final class DASH: NSObject, XMLParserDelegate {
    private struct Rep { var kind: String, codecs: String, bandwidth: Int, pixels: Int, lines: Int, url = "" }
    private var reps: [Rep] = []
    private var setKind = "", setCodecs = ""
    private var current: Rep?
    private var text = ""
    private var inBaseURL = false

    /// What Photos can play, or with `vp9` only the ordinary (8-bit) VP9 versions.
    static func best(_ xml: String, _ quality: Quality, vp9: Bool = false) -> (video: URL, audio: URL?, lines: Int)? {
        guard let data = xml.data(using: .utf8) else { return nil }
        let d = DASH()
        let parser = XMLParser(data: data)
        parser.delegate = d
        guard parser.parse() else { return nil }
        let av1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        let playable = d.reps.filter {
            $0.kind.contains("video") && (vp9 ? $0.codecs.hasPrefix("vp09.00") : !$0.codecs.contains("vp") && (av1 || !$0.codecs.contains("av01")))
        }
        let video = quality.allowed(playable) { $0.lines }
            .max { ($0.pixels, $0.bandwidth) < ($1.pixels, $1.bandwidth) }
        let audio = d.reps.filter { $0.kind.contains("audio") }.max { $0.bandwidth < $1.bandwidth }
        guard let v = video, let vu = webURL(v.url) else { return nil }
        return (vu, audio.flatMap { webURL($0.url) }, v.lines)
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String] = [:]) {
        switch name {
        case "AdaptationSet":
            setKind = a["mimeType"] ?? a["contentType"] ?? ""
            setCodecs = a["codecs"] ?? ""
        case "Representation":
            let w = Int(a["width"] ?? "") ?? 0, h = Int(a["height"] ?? "") ?? 0
            current = Rep(kind: a["mimeType"] ?? setKind, codecs: a["codecs"] ?? setCodecs,
                          bandwidth: Int(a["bandwidth"] ?? "") ?? 0, pixels: w &* h, lines: min(w, h))
        case "BaseURL":
            inBaseURL = true
            text = ""
        default: break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inBaseURL { text += string }
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == "BaseURL" {
            current?.url = text.trimmingCharacters(in: .whitespacesAndNewlines)
            inBaseURL = false
        } else if name == "Representation" {
            if let c = current, !c.url.isEmpty { reps.append(c) }
            current = nil
        }
    }
}
