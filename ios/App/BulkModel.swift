import Foundation
import UIKit

/// The Bulk download tab: a list of links or profiles per site, and one run that saves them all.
@MainActor
final class BulkModel: ObservableObject {
    struct Line: Identifiable, Equatable {
        let id = UUID()
        var text = ""
        var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    struct Item: Identifiable {
        enum State { case waiting, working, done, failed }
        let id = UUID()
        let link: URL
        let platform: Platform
        var state: State = .waiting
        var detail = "Waiting…"
        var method: String? = nil
    }

    enum Limit: Int, CaseIterable, Identifiable {
        case all = 0, newest10 = 10, newest30 = 30, newest100 = 100
        var id: Int { rawValue }
        var label: String { self == .all ? "All posts" : "Newest \(rawValue)" }
        var count: Int? { self == .all ? nil : rawValue }
    }

    @Published var platform = Platform.instagram
    /// One field on the screen each. There's always an empty one at the end.
    @Published private(set) var lines: [Platform: [Line]] = [:]
    @Published var limit = Limit.all
    @Published private(set) var items: [Item] = []
    @Published private(set) var notes: [String] = []
    /// What's going on right now, nil when nothing runs.
    @Published private(set) var status: String?
    @Published private(set) var progress: Double?
    private var work: Task<Void, Never>?
    private var profileFailed = false

    init() { restore() }

    var isRunning: Bool { work != nil }
    var done: Int { items.filter { $0.state == .done }.count }
    var failed: Int { items.filter { $0.state == .failed }.count }

    // MARK: the fields

    var fields: [Line] { lines[platform].flatMap { $0.isEmpty ? nil : $0 } ?? [first] }
    private let first = Line()

    var input: BulkInput.Parsed { BulkInput.parse(fields.map(\.text).joined(separator: "\n"), platform) }

    func setText(_ text: String, of id: UUID) {
        var all = fields
        guard let i = all.firstIndex(where: { $0.id == id }), all[i].text != text else { return }
        all[i].text = text
        lines[platform] = all
        remember()
    }

    /// Adds an empty field and returns it, so the cursor can go there. An empty one at the end is used again.
    func addField() -> UUID {
        if let last = fields.last, last.isEmpty { return last.id }
        let new = Line()
        lines[platform] = fields + [new]
        return new.id
    }

    func remove(_ id: UUID) {
        let rest = fields.filter { $0.id != id }
        lines[platform] = rest.isEmpty ? nil : rest
        remember()
    }

    /// Pasted text gets a field per link, on the page of the site it belongs to.
    func add(_ pasted: String) {
        if let link = findLink(in: pasted), let site = Platform.detect(link) { platform = site }
        let present = Set(fields.map(\.text))
        let new = BulkInput.pieces(pasted).filter { !present.contains($0) }.map { Line(text: $0) }
        guard !new.isEmpty else { return }
        lines[platform] = fields.filter { !$0.isEmpty } + new
        remember()
    }

    // MARK: surviving a restart of the app

    private struct Stored: Codable {
        var fields: [String: [String]]
        var waiting: [[String]]   // site, link
    }

    private func remember() {
        let fields = lines.map { ($0.key.rawValue, $0.value.filter { !$0.isEmpty }.map(\.text)) }.filter { !$0.1.isEmpty }
        let waiting = items.filter { $0.state != .done }.map { [$0.platform.rawValue, $0.link.absoluteString] }
        let all = Stored(fields: Dictionary(uniqueKeysWithValues: fields), waiting: waiting)
        UserDefaults.standard.set(try? JSONEncoder().encode(all), forKey: "bulk")
    }

    private func restore() {
        guard let data = UserDefaults.standard.data(forKey: "bulk"), let old = try? JSONDecoder().decode(Stored.self, from: data) else { return }
        for (site, texts) in old.fields {
            if let site = Platform(rawValue: site) { lines[site] = texts.map { Line(text: $0) } }
        }
        items = old.waiting.compactMap { pair in
            guard pair.count == 2, let site = Platform(rawValue: pair[0]), let link = URL(string: pair[1]) else { return nil }
            return Item(link: link, platform: site, detail: "Not saved yet")
        }
        if let site = items.first?.platform ?? lines.keys.first { platform = site }
    }

    // MARK: running

    func saveAll(_ quality: Quality) {
        let entries = input.entries, platform = platform, limit = limit, before = fields
        guard !isRunning, !entries.isEmpty else { return }
        items = []
        notes = []
        profileFailed = false
        start {
            await self.list(entries, platform, limit)
            self.remember()
            if !Task.isCancelled { await self.saveWaiting(quality) }
            // Links leave their field as soon as they're saved, profiles once everything is in. What was added meanwhile stays.
            if !Task.isCancelled && self.items.allSatisfy({ $0.state == .done }) && !self.profileFailed {
                self.lines[platform] = self.lines[platform]?.filter { !before.contains($0) }
            }
            self.remember()
        }
    }

    func retryFailed(_ quality: Quality) {
        guard !isRunning else { return }
        for i in items.indices where items[i].state != .done {
            items[i].state = .waiting
            items[i].detail = "Waiting…"
        }
        notes = []
        start { await self.saveWaiting(quality) }
    }

    func stop() {
        status = "Stopping…"
        work?.cancel()
    }

    private func start(_ job: @escaping @MainActor () async -> Void) {
        status = "Starting…"
        work = Task {
            KeepAwake.begin()
            let background = BackgroundTime()
            await job()
            background.end()
            KeepAwake.end()
            status = nil
            progress = nil
            work = nil
        }
    }

    /// Turns what was filled in into single posts. Profiles go oldest first, so the newest post ends up last in the library.
    private func list(_ entries: [BulkInput.Entry], _ platform: Platform, _ limit: Limit) async {
        for given in entries {
            if Task.isCancelled { return }
            var entry = given
            // A short link can also lead to a profile.
            if case .post(let link) = given, BulkInput.hasProfiles(platform), Links.isShort(link, platform),
               let real = try? await Links.resolved(link, platform), let found = BulkInput.entry(real, platform) { entry = found }
            switch entry {
            case .post(let link):
                // The same post under another kind of link, or from a profile above.
                if let id = Links.postID(link, platform), items.contains(where: { Links.postID($0.link, platform) == id }) {
                    emptyField(of: link, platform)
                    continue
                }
                items.append(Item(link: link, platform: platform))
            case .profile(let name):
                status = "Looking up @\(name)…"
                do {
                    let found = try await Profiles.posts(of: name, on: platform, limit: limit.count) { [weak self] count in
                        self?.status = "@\(name): \(count) posts found…"
                    }
                    let posts = found.posts
                    if let reason = found.missing {
                        notes.append("@\(name): only \(posts.count) posts could be listed, older ones are missing (\(reason)). Save again later for the rest.")
                        profileFailed = true
                    }
                    SavedPosts.add(SharedSaves.take())
                    let fresh = posts.filter { !SavedPosts.contains(Pipeline.key(platform, $0.id)) }
                    if fresh.count < posts.count { notes.append("@\(name): \(posts.count - fresh.count) of \(posts.count) posts were saved before, so they're skipped.") }
                    let present = Set(items.compactMap { Links.postID($0.link, platform) })
                    items += fresh.reversed().filter { !present.contains($0.id) }.map { Item(link: $0.link, platform: platform) }
                } catch {
                    if Task.isCancelled { return }
                    notes.append("@\(name): \(error.localizedDescription)")
                    profileFailed = true
                }
            }
        }
    }

    /// So that tapping Save again after a stop or a failure doesn't save the link twice.
    private func emptyField(of link: URL, _ platform: Platform) {
        lines[platform] = lines[platform]?.filter { BulkInput.parse($0.text, platform).entries != [.post(link)] }
    }

    /// Empties the list of what was done.
    func clearItems() {
        guard !isRunning else { return }
        items = []
        notes = []
        remember()
    }

    private func saveWaiting(_ quality: Quality) async {
        var failuresInARow = 0
        while let i = items.firstIndex(where: { $0.state == .waiting }) {
            if Task.isCancelled { return }
            let item = items[i]
            items[i].state = .working
            items[i].detail = "Finding the best quality…"
            status = "Saving \(i + 1) of \(items.count)"
            do {
                let result = try await Pipeline.run(item.link, platform: item.platform, quality: quality) { [weak self] text, progress in
                    self?.items[i].detail = text
                    self?.progress = progress
                }
                if let post = result.post { SavedPosts.add([post]) }
                emptyField(of: item.link, item.platform)
                items[i].state = .done
                items[i].detail = result.summary
                items[i].method = result.method
                failuresInARow = 0
            } catch {
                if Task.isCancelled {
                    items[i].state = .waiting
                    items[i].detail = "Stopped"
                    return
                }
                items[i].state = .failed
                items[i].detail = error.localizedDescription
                failuresInARow += 1
                if error is StorageFull {
                    notes.append(error.localizedDescription)
                    return
                }
            }
            remember()
            progress = nil
            if failuresInARow == 5 {
                notes.append("Stopped after 5 failures in a row. \(item.platform.rawValue) may want a break; try again in a few minutes.")
                return
            }
            // Instagram blocks visitors who ask for too much at once.
            if item.platform == .instagram { try? await Task.sleep(nanoseconds: UInt64.random(in: 1_000_000_000...2_000_000_000)) }
        }
    }
}

/// The screen stays on while anything is being saved: iOS pauses downloads once it locks.
@MainActor
enum KeepAwake {
    private static var users = 0
    static func begin() { users += 1; UIApplication.shared.isIdleTimerDisabled = true }
    static func end() { users -= 1; UIApplication.shared.isIdleTimerDisabled = users > 0 }
}

/// Every post saved so far, so a profile only gets what's new. Only used on the main thread.
enum SavedPosts {
    private static let key = "savedProfilePosts"
    private static var known = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])

    static func contains(_ post: String) -> Bool { known.contains(post) }
    static func add(_ posts: [String]) {
        guard !posts.allSatisfy(known.contains) else { return }
        known.formUnion(posts)
        UserDefaults.standard.set(Array(known), forKey: key)
    }
    static var count: Int { known.count }
    static func forget() {
        known = []
        UserDefaults.standard.removeObject(forKey: key)
    }
}
