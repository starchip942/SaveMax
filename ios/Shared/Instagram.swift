import Foundation
import VideoToolbox
import WebKit

/// Instagram posts, reels and carousels. Public posts work without signing in; if Instagram
/// refuses, signing in once inside the app (gear button) makes it use your own session.
/// Either way the best stream comes from the DASH list, the same one Instagram's player uses.
enum Instagram {
    static let appID = "936619743392459"
    static let headersCDN = ["User-Agent": Net.desktopUA, "Referer": "https://www.instagram.com/"]

    static func methods(_ link: URL, _ quality: Quality) async throws -> [Method] {
        let pattern = #"/(?:p|reel|reels|tv)/([A-Za-z0-9_-]+)"#
        var found = link.path.contains("/share/") ? nil : capture(pattern, link.path)
        if found == nil, let page = try? await Net.page(link, headers: ["User-Agent": Net.desktopUA]) {
            found = capture(pattern, page.url.path)   // instagram.com/share/… links lead to the real one
        }
        guard let code = found, let id = mediaID(code) else { throw AppError("Paste a link to an Instagram post or reel") }

        let cookies = await InstagramLogin.cookies()
        let visitor = Method(name: "Instagram (without signing in)") { try await asVisitor(id, code, quality) }
        let page = Method(name: "Instagram post page") { try await fromPage(code, quality) }
        // Instagram's ready-made file has a lower bitrate; only for when joining picture and sound fails
        let ready = Method(name: "Instagram (ready-made file)") { try await asVisitor(id, code, quality, ready: true) }
        guard cookies["sessionid"] != nil else { return [visitor, page, ready] }
        return [Method(name: "Instagram (your account)") { try await fromAPI(id, cookies, quality) }, visitor, page, ready]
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

    private static func fromAPI(_ id: String, _ cookies: [String: String], _ quality: Quality) async throws -> Extraction {
        let cookieHeader = cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
        let o = try await Net.json(Net.request(URL(string: "https://www.instagram.com/api/v1/media/\(id)/info/")!, headers: [
            "User-Agent": Net.desktopUA, "X-IG-App-ID": appID, "X-CSRFToken": cookies["csrftoken"] ?? "",
            "X-Requested-With": "XMLHttpRequest", "Referer": "https://www.instagram.com/", "Cookie": cookieHeader,
        ]))
        guard let media = (o["items"] as? [[String: Any]])?.first else { throw AppError("Instagram sent no post") }
        return try extraction(media, quality)
    }

    /// Signed in or not, Instagram describes a post the same way.
    private static func extraction(_ media: [String: Any], _ quality: Quality, ready: Bool = false) throws -> Extraction {
        let carousel = (media["carousel_media"] as? [[String: Any]]) ?? []
        let items = try (carousel.isEmpty ? [media] : carousel).map { part -> MediaItem in
            guard let found = item(part, quality, ready) else { throw AppError("part of the post couldn't be read") }
            return found
        }
        return Extraction(items: items)
    }

    private static func item(_ m: [String: Any], _ quality: Quality, _ ready: Bool) -> MediaItem? {
        func lines(_ v: [String: Any]) -> Int { min(intValue(v["width"]), intValue(v["height"])) }
        let versions = quality.allowed((m["video_versions"] as? [[String: Any]]) ?? [], lines: lines)
        let single = remote(versions)
        let manifest = m["video_dash_manifest"] as? String
        guard single != nil || manifest != nil || intValue(m["media_type"]) == 2 else {
            return remote(((m["image_versions2"] as? [String: Any])?["candidates"] as? [[String: Any]]) ?? []).map { .photo($0) }
        }

        // From here it's a video, so its cover picture is never an answer.
        guard !ready, let manifest, let dash = DASH.best(manifest, quality),
              dash.lines >= versions.map(lines).max() ?? 0 else { return single.map { .video($0) } }
        let video = RemoteFile(urls: [dash.video], headers: headersCDN)
        if let audio = dash.audio { return .split(video: video, audio: RemoteFile(urls: [audio], headers: headersCDN)) }
        // no sound in the list: fine for silent posts, otherwise the single file has it
        if let single, (m["has_audio"] as? Bool) != false { return .video(single) }
        return .video(video)
    }

    /// Largest first. Without sizes Instagram's own order stays, which is also best first.
    private static func remote(_ list: [[String: Any]]) -> RemoteFile? {
        let urls = list.enumerated().sorted { (pixels($0.element), -$0.offset) > (pixels($1.element), -$1.offset) }
            .compactMap { ($0.element["url"] as? String).flatMap(webURL) }
        return urls.isEmpty ? nil : RemoteFile(urls: urls, headers: headersCDN)
    }

    private static func pixels(_ d: [String: Any]) -> Int { intValue(d["width"]) &* intValue(d["height"]) }

    // MARK: not signed in: what the website asks for when a visitor opens a post

    private static func asVisitor(_ id: String, _ code: String, _ quality: Quality, ready: Bool = false) async throws -> Extraction {
        let name = "PolarisLoggedOutDesktopWWWPostRootContentQuery"
        let lsd = "AVqbxe3J_YA"   // any value works, as long as the form and the header match
        let o = try await Net.json(Net.postForm("https://www.instagram.com/api/graphql", [
            "lsd": lsd, "fb_api_caller_class": "RelayModern", "fb_api_req_friendly_name": name,
            "server_timestamps": "true", "variables": #"{"media_id":"\#(id)"}"#, "doc_id": "27130156389949648",
        ], headers: [
            "User-Agent": Net.desktopUA, "X-IG-App-ID": appID, "X-ASBD-ID": "359341", "X-IG-WWW-Claim": "0",
            "X-FB-LSD": lsd, "X-FB-Friendly-Name": name, "X-Requested-With": "XMLHttpRequest",
            "Origin": "https://www.instagram.com", "Referer": "https://www.instagram.com/p/\(code)/",
            // without these Instagram answers with its start page
            "Sec-Fetch-Site": "same-origin", "Sec-Fetch-Mode": "cors", "Sec-Fetch-Dest": "empty",
        ]))
        return try visitorPost(o, quality, ready: ready)
    }

    /// The same data, when Instagram puts it in the page itself.
    private static func fromPage(_ code: String, _ quality: Quality) async throws -> Extraction {
        let page = try await Net.page(URL(string: "https://www.instagram.com/p/\(code)/")!,
                                      headers: [
            "User-Agent": Net.desktopUA, "Accept-Language": "en-US,en;q=0.9", "Accept": "text/html,application/xhtml+xml",
            "Sec-Fetch-Site": "none", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document", "Upgrade-Insecure-Requests": "1",
        ])
        if page.url.path.hasPrefix("/accounts/login") { throw AppError("Instagram asks to sign in") }
        for part in page.html.components(separatedBy: "<script").dropFirst() where part.contains("xig_polaris_media") {
            guard let open = part.range(of: ">"), let close = part.range(of: "</script>"), open.upperBound <= close.lowerBound,
                  let json = try? JSONSerialization.jsonObject(with: Data(part[open.upperBound..<close.lowerBound].utf8)) else { continue }
            return try visitorPost(json, quality)
        }
        throw AppError("the post isn't in the page")
    }

    private static func visitorPost(_ json: Any, _ quality: Quality, ready: Bool = false) throws -> Extraction {
        guard let media = findObject("xig_polaris_media", in: json)?["if_not_gated_logged_out"] as? [String: Any] else {
            throw AppError("Instagram doesn't show this post to visitors")
        }
        return try extraction(media, quality, ready: ready)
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

    static func best(_ xml: String, _ quality: Quality) -> (video: URL, audio: URL?, lines: Int)? {
        guard let data = xml.data(using: .utf8) else { return nil }
        let d = DASH()
        let parser = XMLParser(data: data)
        parser.delegate = d
        guard parser.parse() else { return nil }
        let av1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        let playable = d.reps.filter { $0.kind.contains("video") && !$0.codecs.contains("vp") && (av1 || !$0.codecs.contains("av01")) }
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

/// You sign in on Instagram's own page inside the app. The session cookies are then kept in the
/// keychain, shared with the Share button (which can't see the app's web view).
enum InstagramLogin {
    static let service = "instagram-cookies"

    static func cookies() async -> [String: String] {
        SharedKeychain.read(service).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    static func isSignedIn() async -> Bool { await cookies()["sessionid"] != nil }

    private static func store(_ dict: [String: String]) {
        SharedKeychain.write(dict.isEmpty ? nil : try? JSONEncoder().encode(dict), service)
    }

    /// After signing in: copy Instagram's cookies from the web view into the keychain.
    @MainActor static func saveFromWebView() async {
        let all = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        var out: [String: String] = [:]
        for c in all where c.domain == "instagram.com" || c.domain.hasSuffix(".instagram.com") { out[c.name] = c.value }
        if out["sessionid"] != nil { store(out) }
    }

    @MainActor static func signOut() async {
        store([:])
        let s = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await s.dataRecords(ofTypes: types)
        await s.removeData(ofTypes: types, for: records.filter { $0.displayName.contains("instagram") })
    }
}
