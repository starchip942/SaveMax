import SwiftUI
import UIKit

struct Job: Identifiable {
    enum State { case waiting, working, done, failed }
    let id = UUID()
    let link: URL
    let platform: Platform
    var quality: Quality
    var state: State = .waiting
    var detail = "Waiting…"
    var progress: Double? = nil
    var method: String? = nil
    var skipped: [String] = []
    /// Set while the app waits to hear which pictures to save.
    var choice: Choice? = nil
}

@MainActor
final class AppModel: ObservableObject {
    @Published var jobs: [Job] = []
    /// Used for every new link; remembered between launches.
    @Published var quality = Quality.saved { didSet { Quality.saved = quality } }
    /// Puts a copied link in the Bulk download box. Used instead of saving at once while that tab is open.
    var collect: ((String) -> Void)?
    private var onBulkTab: Bool { defaults.string(forKey: "tab") == "bulk" }   // the app remembers the open tab there
    /// Links are saved one after another, but one that waits for a choice of pictures doesn't hold up the rest.
    private var active: UUID?
    private var works: [UUID: Task<Pipeline.Outcome, Error>] = [:]
    private let defaults = UserDefaults.standard

    init() {
        NotificationCenter.default.addObserver(forName: UIPasteboard.changedNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.checkClipboard() }
        }
        removeLeftovers(olderThan: 0)
        // Links iOS cut off by closing the app get one more try.
        let left = unfinished
        unfinished = [:]
        for (link, tries) in left where tries < 2 { submit(link, tries: tries + 1) }
    }

    // MARK: clipboard

    /// Called whenever the app opens. Saves a new supported link from the clipboard by itself.
    func checkClipboard() {
        let pb = UIPasteboard.general
        guard pb.changeCount != defaults.integer(forKey: "lastChangeCount") else { return }
        defaults.set(pb.changeCount, forKey: "lastChangeCount")
        guard pb.hasStrings || pb.hasURLs else { return }
        // Peeks at the kind of content without reading it (no paste prompt for non-links).
        pb.detectPatterns(for: [UIPasteboard.DetectionPattern.probableWebURL]) { result in
            guard case .success(let found) = result, found.contains(.probableWebURL) else { return }
            Task { @MainActor in
                let text = pb.string ?? pb.url?.absoluteString ?? ""
                let shared = SharedSaves.take()
                SavedPosts.add(shared)
                // Copied and also shared: the Share button already saved it.
                if let link = findLink(in: text), let site = Platform.detect(link), let id = Links.postID(link, site),
                   shared.contains(Pipeline.key(site, id)) { return }
                if self.onBulkTab {
                    if findLink(in: text) != nil { self.collect?(text) }
                } else {
                    self.submit(text, automatic: true)
                }
            }
        }
    }

    private var seen: [String] {
        get { defaults.stringArray(forKey: "seenLinks") ?? [] }
        set { defaults.set(Array(newValue.suffix(300)), forKey: "seenLinks") }
    }

    /// Links being worked on, with how often they were started.
    private var unfinished: [String: Int] {
        get { (defaults.dictionary(forKey: "unfinishedLinks") as? [String: Int]) ?? [:] }
        set { defaults.set(newValue, forKey: "unfinishedLinks") }
    }

    // MARK: queue

    @discardableResult
    func submit(_ text: String, automatic: Bool = false, tries: Int = 1) -> Bool {
        guard let url = findLink(in: text), let platform = Platform.detect(url) else { return false }
        let key = url.absoluteString
        if jobs.contains(where: { $0.link == url && ($0.state == .waiting || $0.state == .working) }) { return true }
        if automatic && seen.contains(key) { return false }
        unfinished[key] = tries
        jobs.insert(Job(link: url, platform: platform, quality: quality), at: 0)
        startNext()
        return true
    }

    func clearFinished() { jobs.removeAll { $0.state == .done || $0.state == .failed } }

    func retry(_ job: Job) {
        guard let i = jobs.firstIndex(where: { $0.id == job.id }) else { return }
        jobs[i].state = .waiting
        jobs[i].quality = quality
        jobs[i].detail = "Waiting…"
        unfinished[job.link.absoluteString] = 1
        startNext()
    }

    func stop(_ job: Job) {
        if let work = works[job.id] {
            work.cancel()
        } else {
            unfinished[job.link.absoluteString] = nil
            update(job.id) { if $0.state == .waiting { $0.state = .failed; $0.detail = "Stopped" } }
        }
    }

    /// After signing in: give the posts that failed on that site another go.
    func retryFailed(on platforms: Set<Platform>) {
        for job in jobs where platforms.contains(job.platform) && job.state == .failed && job.detail != "Stopped" { retry(job) }
    }

    private func startNext() {
        guard active == nil, let id = jobs.last(where: { $0.state == .waiting })?.id else { return }
        active = id
        Task {
            await process(id)
            pass(from: id)
        }
    }

    /// This link is done, or waits for an answer: the next one can start.
    private func pass(from id: UUID) {
        guard active == id else { return }
        active = nil
        startNext()
    }

    private func update(_ id: UUID, _ change: (inout Job) -> Void) {
        if let i = jobs.firstIndex(where: { $0.id == id }) { change(&jobs[i]) }
    }

    private func process(_ id: UUID) async {
        guard let job = jobs.first(where: { $0.id == id }), job.state == .waiting else { return }
        let background = BackgroundTime()
        defer { background.end() }
        defer { unfinished[job.link.absoluteString] = nil }
        KeepAwake.begin()
        defer { KeepAwake.end() }
        update(id) { $0.state = .working; $0.detail = "Finding the best quality…"; $0.progress = nil }
        let ask: Pipeline.Choose = { [weak self] previews in
            let choice = Choice(previews)
            self?.update(id) { $0.choice = choice }
            self?.pass(from: id)
            KeepAwake.end()   // nobody may be looking
            defer {
                KeepAwake.begin()
                self?.update(id) { $0.choice = nil }
            }
            return try await choice.wait()
        }
        let work = Task {
            try await Pipeline.run(job.link, platform: job.platform, quality: job.quality, choose: Choosing.isOn ? ask : nil) { [weak self] text, progress in
                self?.update(id) { $0.detail = text; $0.progress = progress }
            }
        }
        works[id] = work
        defer { works[id] = nil }
        do {
            let result = try await work.value
            if let post = result.post { SavedPosts.add([post]) }
            seen.append(job.link.absoluteString)
            update(id) { $0.state = .done; $0.progress = nil; $0.detail = result.summary
                $0.method = result.method; $0.skipped = result.skipped }
        } catch {
            let message = work.isCancelled ? "Stopped" : error.localizedDescription
            update(id) { $0.state = .failed; $0.progress = nil; $0.detail = message }
        }
    }
}

/// A little time to finish when the app is left. iOS closes the app if this isn't ended in time.
@MainActor
final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init() {
        id = UIApplication.shared.beginBackgroundTask(withName: "save") { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
