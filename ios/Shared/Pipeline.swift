import Foundation

/// Link → best-quality files → cleaned → saved to Photos. Used by the app and by the Share button.
enum Pipeline {
    typealias Status = @MainActor (String, Double?) -> Void

    struct Outcome {
        let summary: String     // "Video saved to Photos · 1080p60 H.265 · 19.4 MB"
        let method: String      // "TikWM original upload"
        let skipped: [String]   // better methods that didn't work, with the reason
        let post: String?       // "TikTok:7710449624397450509", to recognise it later
    }

    private struct Ready { let file: URL, isVideo: Bool }

    /// What a post is remembered by, however its link was written.
    static func key(_ platform: Platform, _ id: String) -> String { "\(platform.rawValue):\(id)" }

    /// Asks which items of a post to save.
    typealias Choose = @MainActor ([Preview]) async throws -> Set<Int>

    static func run(_ given: URL, platform: Platform, quality: Quality, choose: Choose? = nil, status: @escaping Status) async throws -> Outcome {
        try await Saver.ensureAccess()
        let link = (try? await Links.resolved(given, platform)) ?? given
        let post = Links.postID(link, platform).map { key(platform, $0) }
        let methods: [Method]
        switch platform {
        case .tiktok: methods = try await TikTok.methods(link, quality)
        case .youtube: methods = try YouTube.methods(link, quality)
        case .twitter: methods = try await Twitter.methods(link, quality)
        case .instagram: methods = try await Instagram.methods(link, quality)
        }

        // Nothing goes into Photos until a method has delivered the whole post, so a backup never makes doubles.
        var skipped: [String] = []
        var picked: Set<Int>?, outOf = 0   // asked once, also when a backup takes over
        for (n, method) in methods.enumerated() {
            if n > 0 { await status("Trying \(method.name)…", nil) }
            var tries = 0
            while true {
                let leftBefore = await AppLeft.times
                tries += 1
                do {
                    var found = try await withTimeout(45) { try await method.find() }
                    if let choose, found.items.count > 1, found.previews.count == found.items.count {
                        if picked == nil || outOf != found.items.count {
                            await status("Choose what to save", nil)
                            outOf = found.items.count
                            picked = try await choose(found.previews)
                        }
                        found.items = found.items.enumerated().filter { picked!.contains($0.offset) }.map(\.element)
                    }
                    let files = try await prepare(found, status: status)
                    return try await save(files, method: method.name + (found.note.map { ", " + $0 } ?? ""), skipped: skipped,
                                          post: picked.map { $0.count == outOf } ?? true ? post : nil)   // a part doesn't count as saved
                } catch let error as SaveError {
                    throw error.reason
                } catch {
                    try Task.checkCancellation()
                    if StorageFull.isReason(for: error) { throw StorageFull() }
                    // iOS stopped the download because the app was left. The method itself is fine, so it isn't
                    // given up for one with less quality.
                    if await AppLeft.times != leftBefore, tries < 3 { continue }
                    skipped.append("\(method.name): \(error.localizedDescription)")
                    break
                }
            }
        }
        var message = "Couldn't get this post. It may be private or deleted.\n" + skipped.joined(separator: "\n")
        if let login = WebLogin.of(platform) {
            let site = platform.rawValue
            message = (login.isSignedIn ? "\(site) didn't show this post, also not to your account. It may be deleted, or from someone you don't follow.\n"
                : "\(site) didn't show this post. If it's from a private account you follow, sign in to \(site) in SaveMax, then try again.\n")
                + skipped.joined(separator: "\n")
        }
        throw AppError(message)
    }

    /// Photos can't be written to at all: another download method won't help.
    private struct SaveError: Error { let reason: Error }

    private static func save(_ files: [Ready], method: String, skipped: [String], post: String?) async throws -> Outcome {
        defer { files.forEach { try? FileManager.default.removeItem(at: $0.file) } }
        let info = files.count == 1 ? await Saver.describe(files[0].file, isVideo: files[0].isVideo) : ""
        try Task.checkCancellation()
        do { try await Saver.add(files.map { ($0.file, $0.isVideo) }) } catch {
            // Anything else, such as a kind of video Photos can't take, is worth another method.
            if Saver.isPhotosUnavailable(error) { throw SaveError(reason: error) }
            throw error
        }
        let what = files.count > 1 ? "\(files.count) items" : (files[0].isVideo ? "Video" : "Photo")
        return Outcome(summary: "\(what) saved to Photos" + (info.isEmpty ? "" : " · \(info)"), method: method, skipped: skipped, post: post)
    }

    /// Downloads and cleans every item of a post.
    private static func prepare(_ found: Extraction, status: @escaping Status) async throws -> [Ready] {
        guard !found.items.isEmpty else { throw AppError("This post has no video or photo") }
        var done: [Ready] = []
        do {
            for (n, item) in found.items.enumerated() {
                let label = found.items.count > 1 ? "\(n + 1) of \(found.items.count): " : ""
                done.append(try await prepare(item, label: label, status: status))
            }
        } catch {
            done.forEach { try? FileManager.default.removeItem(at: $0.file) }
            throw error
        }
        return done
    }

    private static func prepare(_ item: MediaItem, label: String, status: @escaping Status) async throws -> Ready {
        let tmp = FileManager.default.temporaryDirectory
        let throttle = Throttle()
        func progress(_ prefix: String) -> (Int64, Int64) -> Void {
            return { done, total in
                Task { @MainActor in
                    guard !throttle.finished, Date().timeIntervalSince(throttle.last) > 0.25 else { return }
                    throttle.last = Date()
                    let mb = String(format: "%.1f", Double(done) / 1_000_000)
                    let of = total > 0 ? " of " + String(format: "%.1f", Double(total) / 1_000_000) : ""
                    status("\(label)\(prefix)\(mb)\(of) MB", total > 0 ? min(1, Double(done) / Double(total)) : nil)
                }
            }
        }
        func finishing(_ text: String) async {
            await MainActor.run {
                throttle.finished = true   // a late progress update must not replace this line
                status("\(label)\(text)", nil)
            }
        }

        switch item {
        case .video(let f):
            let raw = tmp.appendingPathComponent(UUID().uuidString + ".mp4")
            defer { try? FileManager.default.removeItem(at: raw) }
            try await Downloader.fetch(f, to: raw, progress: progress("Downloading "))
            await finishing("Cleaning and saving…")
            return Ready(file: try await Saver.cleanVideo(video: raw, audio: nil), isVideo: true)

        case .split(let v, let a):
            let rawV = tmp.appendingPathComponent(UUID().uuidString + ".mp4")
            let rawA = tmp.appendingPathComponent(UUID().uuidString + ".m4a")
            defer { try? FileManager.default.removeItem(at: rawV); try? FileManager.default.removeItem(at: rawA) }
            try await Downloader.fetch(v, to: rawV, progress: progress("Video "))
            try await Downloader.fetch(a, to: rawA, progress: progress("Sound "))
            await finishing("Joining and saving…")
            return Ready(file: try await Saver.cleanVideo(video: rawV, audio: rawA), isVideo: true)

        case .convert(let v, let a):
            let rawV = tmp.appendingPathComponent(UUID().uuidString + ".mp4"), made = tmp.appendingPathComponent(UUID().uuidString + ".mp4")
            let rawA = tmp.appendingPathComponent(UUID().uuidString + ".m4a")
            defer { [rawV, rawA, made].forEach { try? FileManager.default.removeItem(at: $0) } }
            try await Downloader.fetch(v, to: rawV, progress: progress("Video "))
            if let a { try await Downloader.fetch(a, to: rawA, progress: progress("Sound ")) }
            await finishing("Converting to H.265…")
            var shown = -1
            try await VP9.convert(rawV, to: made) { part in
                let percent = Int(part * 100)
                guard percent != shown else { return }
                shown = percent
                Task { @MainActor in status("\(label)Converting to H.265: \(percent)%", part) }
            }
            await finishing("Joining and saving…")
            return Ready(file: try await Saver.cleanVideo(video: made, audio: a == nil ? nil : rawA), isVideo: true)

        case .photo(let f):
            let raw = tmp.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: raw) }
            try await Downloader.fetch(f, to: raw, progress: progress("Downloading "))
            return Ready(file: try Saver.cleanPhoto(raw), isVideo: false)
        }
    }
}

// Only touched from the main actor.
final class Throttle: @unchecked Sendable {
    var last = Date.distantPast
    var finished = false
}
