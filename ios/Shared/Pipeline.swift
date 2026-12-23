import Foundation

/// Link → best-quality files → cleaned → saved to Photos. Used by the app and by the Share button.
enum Pipeline {
    typealias Status = @MainActor (String, Double?) -> Void

    struct Outcome {
        let summary: String     // "Video saved to Photos · 1080p60 H.265 · 19.4 MB"
        let method: String      // "TikWM original upload"
        let skipped: [String]   // better methods that didn't work, with the reason
    }

    private struct Ready { let file: URL, isVideo: Bool }

    static func run(_ link: URL, platform: Platform, quality: Quality, status: @escaping Status) async throws -> Outcome {
        try await Saver.ensureAccess()
        let methods: [Method]
        switch platform {
        case .tiktok: methods = await TikTok.methods(link, quality)
        case .youtube: methods = try await YouTube.methods(link, quality)
        case .twitter: methods = try Twitter.methods(link, quality)
        case .instagram: methods = try await Instagram.methods(link, quality)
        }

        // Nothing goes into Photos until a method has delivered the whole post, so a backup never makes doubles.
        var skipped: [String] = []
        for (n, method) in methods.enumerated() {
            if n > 0 { await status("Trying \(method.name)…", nil) }
            do {
                let files = try await prepare(method.find(), status: status)
                return try await save(files, method: method.name, skipped: skipped)
            } catch let error as SaveError {
                throw error.reason
            } catch {
                try Task.checkCancellation()
                skipped.append("\(method.name): \(error.localizedDescription)")
            }
        }
        var message = "Couldn't get this post. It may be private or deleted.\n" + skipped.joined(separator: "\n")
        if platform == .instagram, await !InstagramLogin.isSignedIn() {
            message = "Instagram didn't share this post. Tap the gear, sign in to Instagram, then try again.\n"
                + skipped.joined(separator: "\n")
        }
        throw AppError(message)
    }

    /// Photos refused the file: another download method won't help.
    private struct SaveError: Error { let reason: Error }

    private static func save(_ files: [Ready], method: String, skipped: [String]) async throws -> Outcome {
        defer { files.forEach { try? FileManager.default.removeItem(at: $0.file) } }
        let info = files.count == 1 ? await Saver.describe(files[0].file, isVideo: files[0].isVideo) : ""
        var date = Date()
        do {
            for f in files {
                try await Saver.add(f.file, isVideo: f.isVideo, date: date)
                date = date.addingTimeInterval(1)   // keeps carousels in order
            }
        } catch { throw SaveError(reason: error) }
        let what = files.count > 1 ? "\(files.count) items" : (files[0].isVideo ? "Video" : "Photo")
        return Outcome(summary: "\(what) saved to Photos" + (info.isEmpty ? "" : " · \(info)"), method: method, skipped: skipped)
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

        case .split(let v, let a, let backup):
            let rawV = tmp.appendingPathComponent(UUID().uuidString + ".mp4")
            let rawA = tmp.appendingPathComponent(UUID().uuidString + ".m4a")
            defer { try? FileManager.default.removeItem(at: rawV); try? FileManager.default.removeItem(at: rawA) }
            do {
                try await Downloader.fetch(v, to: rawV, progress: progress("Video "))
                try await Downloader.fetch(a, to: rawA, progress: progress("Sound "))
                await finishing("Joining and saving…")
                return Ready(file: try await Saver.cleanVideo(video: rawV, audio: rawA), isVideo: true)
            } catch {
                try Task.checkCancellation()
                guard let backup else { throw error }
                return try await prepare(.video(backup), label: label, status: status)
            }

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
