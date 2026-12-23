import Foundation
import VideoToolbox

/// YouTube videos and Shorts, asked from YouTube's own player API (the same one its apps use).
/// Picture and sound come as separate streams; they're joined on the phone without re-encoding.
enum YouTube {
    struct Client {
        let name: String, version: String, id: String, userAgent: String
        let extra: [String: Any]
    }

    // Tried in order. These give direct links without extra tokens or running YouTube's own script.
    // Same list and versions as yt-dlp (Dec 2026): when YouTube breaks one, look there for new values
    // (INNERTUBE_CLIENTS in yt_dlp/extractor/youtube/_base.py).
    static let clients = [
        // up to 8K; no "made for kids" videos
        Client(name: "VISIONOS", version: "1.02", id: "101",
               userAgent: "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15",
               extra: ["deviceMake": "Apple", "deviceModel": "RealityDevice17,1", "osName": "visionOS", "osVersion": "26.5.23O471"]),
        // same formats, but its downloads are refused now and then
        Client(name: "ANDROID_VR", version: "1.65.10", id: "28",
               userAgent: "com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip",
               extra: ["deviceMake": "Oculus", "deviceModel": "Quest 3", "androidSdkVersion": 32, "osName": "Android", "osVersion": "12L"]),
        // these two stop at 1080p
        Client(name: "IOS_PRODUCER", version: "0.147.945", id: "92",
               userAgent: "com.google.ios.youtubeproducer/0.147.945 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
               extra: ["deviceMake": "Apple", "deviceModel": "iPhone16,2", "osName": "iPhone", "osVersion": "18.3.2.22D82"]),
        Client(name: "IOS", version: "21.26.4", id: "5",
               userAgent: "com.google.ios.youtube/21.26.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
               extra: ["deviceMake": "Apple", "deviceModel": "iPhone16,2", "osName": "iPhone", "osVersion": "18.3.2.22D82"]),
    ]

    private static func label(_ c: Client) -> String {
        switch c.name {
        case "VISIONOS": return "YouTube (Vision Pro player)"
        case "ANDROID_VR": return "YouTube (Quest player)"
        case "IOS_PRODUCER": return "YouTube (Producer app player)"
        default: return "YouTube (iPhone player)"
        }
    }

    static func videoID(_ u: URL) -> String? {
        let host = (u.host ?? "").lowercased()
        if host.hasSuffix("youtu.be") { return u.pathComponents.dropFirst().first }
        if let v = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "v" })?.value { return v }
        return capture(#"/(?:shorts|live|embed|v)/([A-Za-z0-9_-]{11})"#, u.path)
    }

    static func methods(_ link: URL, _ quality: Quality) async throws -> [Method] {
        guard let id = videoID(link) else { throw AppError("Couldn't find the video in that YouTube link") }
        let visitor = try? await visitorID()
        return clients.map { client in
            Method(name: label(client)) {
                let player = try await fetchPlayer(id, client, visitor)
                let playability = player["playabilityStatus"] as? [String: Any]
                guard (playability?["status"] as? String) == "OK" else {
                    throw AppError((playability?["reason"] as? String) ?? "YouTube won't play this video here")
                }
                guard let pick = choose(player["streamingData"] as? [String: Any] ?? [:], client, quality) else {
                    throw AppError("no usable download")
                }
                return pick
            }
        }
    }

    /// A fresh anonymous visitor number. Without one the players that offer 4K answer
    /// "Sign in to confirm you're not a bot".
    private static func visitorID() async throws -> String? {
        let body: [String: Any] = ["context": ["client": ["clientName": "WEB", "clientVersion": "2.20260708.00.00", "hl": "en", "gl": "US"]]]
        let o = try await Net.json(Net.request(URL(string: "https://www.youtube.com/youtubei/v1/visitor_id?prettyPrint=false")!,
                                               method: "POST", headers: ["Content-Type": "application/json", "User-Agent": Net.desktopUA],
                                               body: try JSONSerialization.data(withJSONObject: body)))
        return (o["responseContext"] as? [String: Any])?["visitorData"] as? String
    }

    private static func fetchPlayer(_ id: String, _ c: Client, _ visitor: String?) async throws -> [String: Any] {
        var client: [String: Any] = ["clientName": c.name, "clientVersion": c.version, "userAgent": c.userAgent, "hl": "en", "gl": "US"]
        client.merge(c.extra) { a, _ in a }
        var headers = ["Content-Type": "application/json", "User-Agent": c.userAgent, "X-YouTube-Client-Name": c.id,
                       "X-YouTube-Client-Version": c.version, "Origin": "https://www.youtube.com"]
        if let visitor {
            client["visitorData"] = visitor
            headers["X-Goog-Visitor-Id"] = visitor
        }
        let body: [String: Any] = ["context": ["client": client], "videoId": id, "contentCheckOk": true, "racyCheckOk": true]
        return try await Net.json(Net.request(URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!,
                                              method: "POST", headers: headers,
                                              body: try JSONSerialization.data(withJSONObject: body)))
    }

    /// Highest resolution within the limit that this device can play in the Photos app: AV1 (up to 8K) where the chip
    /// decodes it (M3/A17 Pro and newer), otherwise H.264 (YouTube stops H.264 at 1080p).
    private static func choose(_ streaming: [String: Any], _ client: Client, _ quality: Quality) -> Extraction? {
        let av1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        let formats = ((streaming["adaptiveFormats"] as? [[String: Any]]) ?? []).filter { $0["url"] is String }
        func mime(_ f: [String: Any]) -> String { (f["mimeType"] as? String) ?? "" }
        func int(_ f: [String: Any], _ k: String) -> Int { intValue(f[k]) }
        /// "2160p60 HDR" → 2160. Wide films have fewer real lines, so YouTube's own label comes first.
        func lines(_ f: [String: Any]) -> Int {
            let label = ((f["qualityLabel"] as? String) ?? "").prefix { $0.isNumber }
            return Int(label) ?? min(int(f, "width"), int(f, "height"))
        }
        let headers = ["User-Agent": client.userAgent]
        func file(_ f: [String: Any]) -> RemoteFile? {
            guard let s = f["url"] as? String, let u = URL(string: s) else { return nil }
            let size = Int64(int(f, "contentLength"))
            return RemoteFile(urls: [u], headers: headers, size: size > 0 ? size : nil, chunked: size > 0)
        }

        let videos = formats.filter {
            let m = mime($0)
            return m.hasPrefix("video/mp4") && (m.contains("avc1") || (av1 && m.contains("av01")))
        }
        let best = quality.allowed(videos, lines: lines).max { a, b in
            let ka = (int(a, "width") * int(a, "height"), int(a, "fps"), mime(a).contains("av01") ? 1 : 0, int(a, "bitrate"))
            let kb = (int(b, "width") * int(b, "height"), int(b, "fps"), mime(b).contains("av01") ? 1 : 0, int(b, "bitrate"))
            return ka < kb
        }

        var audios = formats.filter { mime($0).hasPrefix("audio/mp4") && ($0["isDrc"] as? Bool) != true }
        func track(_ f: [String: Any]) -> [String: Any] { (f["audioTrack"] as? [String: Any]) ?? [:] }
        // The original voice, not an automatic translation.
        let originals = audios.filter { ((track($0)["displayName"] as? String) ?? "").lowercased().contains("original") }
        let defaults = audios.filter { (track($0)["audioIsDefault"] as? Bool) == true }
        if !originals.isEmpty { audios = originals } else if !defaults.isEmpty { audios = defaults }
        let audio = audios.max { int($0, "bitrate") < int($1, "bitrate") }

        // old-style single file (lower quality), if there's nothing else
        let single = ((streaming["formats"] as? [[String: Any]]) ?? []).filter { $0["url"] is String }
            .max { int($0, "bitrate") < int($1, "bitrate") }.flatMap(file)
        if let v = best, let a = audio, let vf = file(v), let af = file(a) {
            return Extraction(items: [.split(video: vf, audio: af, backup: nil)])
        }
        return single.map { Extraction(items: [.video($0)]) }
    }
}
