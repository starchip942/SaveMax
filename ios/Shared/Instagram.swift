import Foundation
import WebKit

/// Instagram posts, reels and carousels. Public posts work without signing in; if Instagram
/// refuses, signing in once inside the app (gear button) makes it use your own session.
enum Instagram {
    static let appID = "936619743392459"
    static let headersCDN = ["User-Agent": Net.desktopUA, "Referer": "https://www.instagram.com/"]

    static func extract(_ link: URL) async throws -> Extraction {
        guard let code = capture(#"/(?:p|reel|reels|tv)/([A-Za-z0-9_-]+)"#, link.path) else {
            throw AppError("Paste a link to an Instagram post or reel")
        }
        let cookies = await InstagramLogin.cookies()
        var lastError: Error = AppError("Instagram didn't share this post")

        if cookies["sessionid"] != nil, let id = mediaID(code) {
            do { return try await fromAPI(id, cookies) } catch { lastError = error }
        }
        do { return try await fromGraphQL(code) } catch { lastError = error }

        if cookies["sessionid"] == nil {
            throw AppError("Instagram didn't share this post. Tap the gear, sign in to Instagram, then copy the link again.")
        }
        throw lastError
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

    private static func fromAPI(_ id: String, _ cookies: [String: String]) async throws -> Extraction {
        let cookieHeader = cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
        let o = try await Net.json(Net.request(URL(string: "https://www.instagram.com/api/v1/media/\(id)/info/")!, headers: [
            "User-Agent": Net.desktopUA, "X-IG-App-ID": appID, "X-CSRFToken": cookies["csrftoken"] ?? "",
            "X-Requested-With": "XMLHttpRequest", "Referer": "https://www.instagram.com/", "Cookie": cookieHeader,
        ]))
        guard let media = (o["items"] as? [[String: Any]])?.first else { throw AppError("Instagram sent no post") }
        let parts = (media["carousel_media"] as? [[String: Any]]) ?? [media]
        let items = parts.compactMap(apiItem)
        guard !items.isEmpty else { throw AppError("This post has no video or photo") }
        return Extraction(items: items, note: "best quality Instagram has")
    }

    private static func apiItem(_ m: [String: Any]) -> MediaItem? {
        if let versions = m["video_versions"] as? [[String: Any]], !versions.isEmpty {
            if let manifest = m["video_dash_manifest"] as? String, let dash = DASH.best(manifest) {
                let video = RemoteFile(urls: [dash.video], headers: headersCDN)
                if let audio = dash.audio { return .split(video: video, audio: RemoteFile(urls: [audio], headers: headersCDN)) }
                return .video(video)
            }
            let urls = versions.sorted { pixels($0) > pixels($1) }.compactMap { ($0["url"] as? String).flatMap(URL.init(string:)) }
            return urls.isEmpty ? nil : .video(RemoteFile(urls: urls, headers: headersCDN))
        }
        let candidates = ((m["image_versions2"] as? [String: Any])?["candidates"] as? [[String: Any]]) ?? []
        let urls = candidates.sorted { pixels($0) > pixels($1) }.compactMap { ($0["url"] as? String).flatMap(URL.init(string:)) }
        return urls.isEmpty ? nil : .photo(RemoteFile(urls: urls, headers: headersCDN))
    }

    private static func pixels(_ d: [String: Any]) -> Int {
        ((d["width"] as? Int) ?? (d["config_width"] as? Int) ?? 0) * ((d["height"] as? Int) ?? (d["config_height"] as? Int) ?? 1)
    }

    // MARK: not signed in: the public post query the website uses

    private static func fromGraphQL(_ code: String) async throws -> Extraction {
        let variables = #"{"shortcode":"\#(code)","fetch_tagged_user_count":null,"hoisted_comment_id":null,"hoisted_reply_id":null}"#
        var form = URLComponents()
        form.queryItems = [
            .init(name: "av", value: "0"), .init(name: "__d", value: "www"), .init(name: "__user", value: "0"),
            .init(name: "__a", value: "1"), .init(name: "__req", value: "3"), .init(name: "lsd", value: "AVqbxe3J_YA"),
            .init(name: "jazoest", value: "2957"), .init(name: "fb_api_caller_class", value: "RelayModern"),
            .init(name: "fb_api_req_friendly_name", value: "PolarisPostActionLoadPostQueryByShortcode"),
            .init(name: "variables", value: variables), .init(name: "server_timestamps", value: "true"),
            .init(name: "doc_id", value: "8845758582119845"),
        ]
        let body = (form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        let o = try await Net.json(Net.request(URL(string: "https://www.instagram.com/graphql/query")!, method: "POST", headers: [
            "User-Agent": Net.desktopUA, "Content-Type": "application/x-www-form-urlencoded",
            "X-IG-App-ID": appID, "X-FB-LSD": "AVqbxe3J_YA", "X-ASBD-ID": "129477",
            "X-FB-Friendly-Name": "PolarisPostActionLoadPostQueryByShortcode",
            "Origin": "https://www.instagram.com", "Referer": "https://www.instagram.com/p/\(code)/",
        ], body: body))
        guard let media = (o["data"] as? [String: Any])?["xdt_shortcode_media"] as? [String: Any] else {
            throw AppError("Instagram didn't share this post")
        }
        let edges = ((media["edge_sidecar_to_children"] as? [String: Any])?["edges"] as? [[String: Any]]) ?? []
        let nodes = edges.isEmpty ? [media] : edges.compactMap { $0["node"] as? [String: Any] }
        let items: [MediaItem] = nodes.compactMap { n in
            if (n["is_video"] as? Bool) == true, let s = n["video_url"] as? String, let u = URL(string: s) {
                return .video(RemoteFile(urls: [u], headers: headersCDN))
            }
            var urls = ((n["display_resources"] as? [[String: Any]]) ?? [])
                .sorted { pixels($0) > pixels($1) }.compactMap { ($0["src"] as? String).flatMap(URL.init(string:)) }
            if let s = n["display_url"] as? String, let u = URL(string: s) { urls.insert(u, at: 0) }
            return urls.isEmpty ? nil : .photo(RemoteFile(urls: urls, headers: headersCDN))
        }
        guard !items.isEmpty else { throw AppError("This post has no video or photo") }
        return Extraction(items: items, note: "public post quality")
    }
}

/// Reads an MPEG-DASH list and picks the highest-quality picture and sound streams.
final class DASH: NSObject, XMLParserDelegate {
    private struct Rep { var kind: String; var codecs: String; var bandwidth: Int; var pixels: Int; var url = "" }
    private var reps: [Rep] = []
    private var setKind = "", setCodecs = ""
    private var current: Rep?
    private var text = ""
    private var inBaseURL = false

    static func best(_ xml: String) -> (video: URL, audio: URL?)? {
        guard let data = xml.data(using: .utf8) else { return nil }
        let d = DASH()
        let parser = XMLParser(data: data)
        parser.delegate = d
        guard parser.parse() else { return nil }
        let video = d.reps.filter { $0.kind.contains("video") && !$0.codecs.contains("vp") }
            .max { ($0.pixels, $0.bandwidth) < ($1.pixels, $1.bandwidth) }
        let audio = d.reps.filter { $0.kind.contains("audio") }.max { $0.bandwidth < $1.bandwidth }
        guard let v = video, let vu = URL(string: v.url) else { return nil }
        return (vu, audio.flatMap { URL(string: $0.url) })
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String] = [:]) {
        switch name {
        case "AdaptationSet":
            setKind = a["mimeType"] ?? a["contentType"] ?? ""
            setCodecs = a["codecs"] ?? ""
        case "Representation":
            let w = Int(a["width"] ?? "") ?? 0, h = Int(a["height"] ?? "") ?? 0
            current = Rep(kind: a["mimeType"] ?? setKind, codecs: a["codecs"] ?? setCodecs,
                          bandwidth: Int(a["bandwidth"] ?? "") ?? 0, pixels: w * h)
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
    static let group = "C295W4CBW6.com.metesahin.savemax.shared"

    static func cookies() async -> [String: String] {
        let q: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
                                  kSecAttrAccessGroup: group, kSecReturnData: true]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data,
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return dict
    }

    static func isSignedIn() async -> Bool { await cookies()["sessionid"] != nil }

    private static func store(_ dict: [String: String]) {
        let base: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccessGroup: group]
        SecItemDelete(base as CFDictionary)
        guard !dict.isEmpty, let data = try? JSONEncoder().encode(dict) else { return }
        var add = base
        add[kSecValueData] = data
        add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(add as CFDictionary, nil)
    }

    /// After signing in: copy Instagram's cookies from the web view into the keychain.
    @MainActor static func saveFromWebView() async {
        let all = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        var out: [String: String] = [:]
        for c in all where c.domain.contains("instagram.com") { out[c.name] = c.value }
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
