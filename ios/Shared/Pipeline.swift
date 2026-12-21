import Foundation

/// Link → best-quality files → cleaned → saved to Photos. Used by the app and by the Share button.
enum Pipeline {
    typealias Status = @MainActor (String, Double?) -> Void

    /// Returns a short summary like "Video saved to Photos · 2160p60 AV1".
    static func run(_ link: URL, platform: Platform, status: @escaping Status) async throws -> String {
        let found: Extraction
        switch platform {
        case .tiktok: found = try await TikTok.extract(link)
        case .youtube: found = try await YouTube.extract(link)
        case .twitter: found = try await Twitter.extract(link)
        case .instagram: found = try await Instagram.extract(link)
        }
        try await Saver.ensureAccess()

        let count = found.items.count
        var date = Date()
        for (n, item) in found.items.enumerated() {
            let label = count > 1 ? "\(n + 1) of \(count): " : ""
            try await save(item, label: label, date: date, status: status)
            date = date.addingTimeInterval(1)   // keeps carousels in order
        }
        var what = "Video"
        if count > 1 { what = "\(count) items" } else if case .photo? = found.items.first { what = "Photo" }
        return "\(what) saved to Photos" + (found.note.map { " · \($0)" } ?? "")
    }

    private static func save(_ item: MediaItem, label: String, date: Date, status: @escaping Status) async throws {
        let tmp = FileManager.default.temporaryDirectory
        let throttle = Throttle()
        func progress(_ prefix: String) -> (Int64, Int64) -> Void {
            return { done, total in
                Task { @MainActor in
                    guard Date().timeIntervalSince(throttle.last) > 0.25 else { return }
                    throttle.last = Date()
                    let mb = String(format: "%.1f", Double(done) / 1_000_000)
                    let of = total > 0 ? " of " + String(format: "%.1f", Double(total) / 1_000_000) : ""
                    status("\(label)\(prefix)\(mb)\(of) MB", total > 0 ? Double(done) / Double(total) : nil)
                }
            }
        }

        switch item {
        case .video(let f):
            let raw = tmp.appendingPathComponent(UUID().uuidString + ".mp4")
            defer { try? FileManager.default.removeItem(at: raw) }
            try await Downloader.fetch(f, to: raw, progress: progress("Downloading "))
            await status("\(label)Cleaning and saving…", nil)
            let clean = try await Saver.cleanVideo(video: raw, audio: nil)
            try await Saver.add(clean, isVideo: true, date: date)

        case .split(let v, let a):
            let rawV = tmp.appendingPathComponent(UUID().uuidString + ".mp4")
            let rawA = tmp.appendingPathComponent(UUID().uuidString + ".m4a")
            defer { try? FileManager.default.removeItem(at: rawV); try? FileManager.default.removeItem(at: rawA) }
            try await Downloader.fetch(v, to: rawV, progress: progress("Video "))
            try await Downloader.fetch(a, to: rawA, progress: progress("Sound "))
            await status("\(label)Joining and saving…", nil)
            let clean = try await Saver.cleanVideo(video: rawV, audio: rawA)
            try await Saver.add(clean, isVideo: true, date: date)

        case .photo(let f):
            let raw = tmp.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: raw) }
            try await Downloader.fetch(f, to: raw, progress: progress("Downloading "))
            let clean = try Saver.cleanPhoto(raw)
            try await Saver.add(clean, isVideo: false, date: date)
        }
    }
}

// Only touched from the main actor.
final class Throttle: @unchecked Sendable { var last = Date.distantPast }
