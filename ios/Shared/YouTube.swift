import Foundation
import VideoToolbox

/// YouTube videos and Shorts, asked from YouTube's own player API (the same one its apps use).
/// Picture and sound come as separate streams; they're joined on the phone without re-encoding.
enum YouTube {
    struct Client {
        let name: String, version: String, id: String, userAgent: String
        let extra: [String: Any]
    }

    // Tried in order. These two give direct links without extra tokens.
    static let clients = [
        Client(name: "ANDROID_VR", version: "1.62.27", id: "28",
               userAgent: "com.google.android.apps.youtube.vr.oculus/1.62.27 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip",
               extra: ["deviceMake": "Oculus", "deviceModel": "Quest 3", "androidSdkVersion": 32, "osName": "Android", "osVersion": "12L"]),
        Client(name: "IOS", version: "20.10.4", id: "5",
               userAgent: "com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
               extra: ["deviceMake": "Apple", "deviceModel": "iPhone16,2", "osName": "iPhone", "osVersion": "18.3.2.22D82"]),
    ]

    static func videoID(_ u: URL) -> String? {
        let host = (u.host ?? "").lowercased()
        if host.hasSuffix("youtu.be") { return u.pathComponents.dropFirst().first }
        if let v = URLComponents(url: u, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "v" })?.value { return v }
        return capture(#"/(?:shorts|live|embed|v)/([A-Za-z0-9_-]{11})"#, u.path)
    }

    static func extract(_ link: URL) async throws -> Extraction {
        guard let id = videoID(link) else { throw AppError("Couldn't find the video in that YouTube link") }
        var lastError: Error = AppError("YouTube didn't give a download for this video")
        for client in clients {
            do {
                let player = try await fetchPlayer(id, client)
                let playability = player["playabilityStatus"] as? [String: Any]
                guard (playability?["status"] as? String) == "OK" else {
                    lastError = AppError((playability?["reason"] as? String) ?? "YouTube won't play this video here")
                    continue
                }
                if let pick = choose(player["streamingData"] as? [String: Any] ?? [:], client) { return pick }
            } catch { lastError = error }
        }
        throw lastError
    }

    private static func fetchPlayer(_ id: String, _ c: Client) async throws -> [String: Any] {
        var client: [String: Any] = ["clientName": c.name, "clientVersion": c.version, "hl": "en", "gl": "US"]
        client.merge(c.extra) { a, _ in a }
        let body: [String: Any] = ["context": ["client": client], "videoId": id, "contentCheckOk": true, "racyCheckOk": true]
        return try await Net.json(Net.request(URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!,
                                              method: "POST", headers: [
                                                  "Content-Type": "application/json", "User-Agent": c.userAgent,
                                                  "X-YouTube-Client-Name": c.id, "X-YouTube-Client-Version": c.version,
                                                  "Origin": "https://www.youtube.com",
                                              ], body: try JSONSerialization.data(withJSONObject: body)))
    }

    /// Highest resolution this device can play in the Photos app: AV1 (up to 8K) where the chip
    /// decodes it (M3/A17 Pro and newer), otherwise H.264 (YouTube stops H.264 at 1080p).
    private static func choose(_ streaming: [String: Any], _ client: Client) -> Extraction? {
        let av1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        let formats = ((streaming["adaptiveFormats"] as? [[String: Any]]) ?? []).filter { $0["url"] is String }
        func mime(_ f: [String: Any]) -> String { (f["mimeType"] as? String) ?? "" }
        func int(_ f: [String: Any], _ k: String) -> Int {
            if let i = f[k] as? Int { return i }
            if let s = f[k] as? String, let i = Int(s) { return i }
            return 0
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
        let best = videos.max { a, b in
            let ka = (int(a, "width") * int(a, "height"), int(a, "fps"), mime(a).contains("av01") ? 1 : 0, int(a, "bitrate"))
            let kb = (int(b, "width") * int(b, "height"), int(b, "fps"), mime(b).contains("av01") ? 1 : 0, int(b, "bitrate"))
            return ka < kb
        }

        var audios = formats.filter { mime($0).hasPrefix("audio/mp4") && ($0["isDrc"] as? Bool) != true }
        let defaults = audios.filter { (($0["audioTrack"] as? [String: Any])?["audioIsDefault"] as? Bool) == true }
        if !defaults.isEmpty { audios = defaults }
        let audio = audios.max { int($0, "bitrate") < int($1, "bitrate") }

        if let v = best, let a = audio, let vf = file(v), let af = file(a) {
            let height = min(int(v, "width"), int(v, "height"))
            let fps = int(v, "fps")
            let codec = mime(v).contains("av01") ? "AV1" : "H.264"
            return Extraction(items: [.split(video: vf, audio: af)], note: "\(height)p\(fps > 30 ? String(fps) : "") \(codec)")
        }
        // old-style single file (lower quality) if nothing else
        let progressive = ((streaming["formats"] as? [[String: Any]]) ?? []).filter { $0["url"] is String }
            .max { int($0, "bitrate") < int($1, "bitrate") }
        if let p = progressive, let f = file(p) { return Extraction(items: [.video(f)], note: "single-file quality") }
        return nil
    }
}
