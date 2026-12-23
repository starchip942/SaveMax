import SwiftUI
import UniformTypeIdentifiers

@main
struct SaveMaxApp: App {
    @StateObject private var model = AppModel()
    @StateObject private var bulk = BulkModel()
    @StateObject private var accounts = Accounts()
    @AppStorage("tab") private var tab = Screen.single
    @Environment(\.scenePhase) private var phase

    private enum Screen: String { case single, bulk }

    var body: some Scene {
        WindowGroup {
            TabView(selection: $tab) {
                ContentView()
                    .tabItem { Label("Video", systemImage: "arrow.down.circle") }
                    .tag(Screen.single)
                BulkView()
                    .tabItem { Label("Bulk", systemImage: "square.stack.3d.down.right") }
                    .tag(Screen.bulk)
            }
            .sheet(item: $accounts.signingIn) { platform in
                if let login = WebLogin.of(platform) { SignInSheet(login: login) }
            }
            .alert("Not signed in", isPresented: Binding(get: { accounts.problem != nil }, set: { if !$0 { accounts.problem = nil } })) {
                Button("OK") {}
            } message: { Text(accounts.problem ?? "") }
            .environmentObject(model)
            .environmentObject(bulk)
            .environmentObject(accounts)
            .onAppear { model.collect = { bulk.add($0) } }
            .onChange(of: accounts.signedIn) { before, now in model.retryFailed(on: now.subtracting(before)) }
        }
        .onChange(of: phase, initial: true) { _, now in
            if now == .active { model.checkClipboard() }
            if now == .background { AppLeft.times += 1 }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var accounts: Accounts
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Copy a TikTok, YouTube, X or Instagram link, then open SaveMax, or tap Share → SaveMax in the app. It saves to Photos by itself, in the quality picked here.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        PasteLinks { model.submit($0) }
                    }
                    .padding(.vertical, 4)
                    Picker("Quality", selection: $model.quality) {
                        ForEach(Quality.allCases) { Text($0.label).tag($0) }
                    }
                }

                if !model.jobs.isEmpty {
                    Section("Downloads") {
                        ForEach(model.jobs) { job in
                            JobRow(job: job)
                            if let choice = job.choice { PicturePicker(choice: choice) }
                            if job.state == .working || job.state == .waiting { Button("Stop", role: .destructive) { model.stop(job) } }
                            if job.state == .failed, WebLogin.of(job.platform) != nil, !accounts.signedIn.contains(job.platform) {
                                SignInButton(platform: job.platform)
                            }
                            if job.state == .failed { Button("Try again") { model.retry(job) } }
                        }
                    }
                }
            }
            .navigationTitle("SaveMax")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                }
                if model.jobs.contains(where: { $0.state == .done || $0.state == .failed }) {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Clear") { model.clearFinished() }
                    }
                }
            }
            .sheet(isPresented: $showSettings) { SettingsView() }
        }
    }
}

/// iOS's own Paste button, for text as well as for bare links (some apps copy only those).
struct PasteLinks: View {
    let action: (String) -> Void

    var body: some View {
        PasteButton(supportedContentTypes: [.url, .plainText]) { providers in
            Task { @MainActor in
                for p in providers {
                    // Text first: it can hold more than one link.
                    if let s = await load(p, String.self) { action(s) } else if let u = await load(p, URL.self) { action(u.absoluteString) }
                }
            }
        }
        .buttonBorderShape(.capsule)
    }

    private func load<T: _ObjectiveCBridgeable>(_ p: NSItemProvider, _ type: T.Type) async -> T? where T._ObjectiveCType: NSItemProviderReading {
        guard p.canLoadObject(ofClass: type) else { return nil }
        return await withCheckedContinuation { c in _ = p.loadObject(ofClass: type) { value, _ in c.resume(returning: value) } }
    }
}

struct JobRow: View {
    let job: Job

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: job.platform.symbol)
                .frame(width: 28, height: 28)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
            VStack(alignment: .leading, spacing: 4) {
                Text(job.link.absoluteString).font(.footnote).lineLimit(1).truncationMode(.middle)
                Text(job.detail).font(.caption).foregroundStyle(job.state == .failed ? .red : .secondary)
                if let method = job.method {
                    Label(method, systemImage: "arrow.down.circle").font(.caption).foregroundStyle(.secondary)
                }
                if !job.skipped.isEmpty {
                    DisclosureGroup("Tried first: \(job.skipped.count)") {
                        Text(job.skipped.joined(separator: "\n")).frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.caption2).foregroundStyle(.secondary)
                }
                if job.state == .working && job.choice == nil {
                    if let p = job.progress { ProgressView(value: p) } else { ProgressView().controlSize(.small) }
                }
            }
            Spacer(minLength: 0)
            switch job.state {
            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .failed: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
            default: EmptyView()
            }
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var accounts: Accounts
    @Environment(\.dismiss) private var dismiss
    @State private var savedCount = SavedPosts.count
    @State private var chooses = Choosing.isOn

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button("Open SaveMax in Settings") {
                        if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                    }
                } footer: {
                    Text("So it never asks before pasting: Settings → SaveMax → Paste from Other Apps → Allow.")
                }

                Section {
                    Toggle("Choose pictures", isOn: $chooses).onChange(of: chooses) { _, now in Choosing.isOn = now }
                } footer: {
                    Text("For TikTok and Instagram posts with more than one picture, asks which ones to save. Off, or in Bulk, all of them are saved.")
                }

                Section {
                    ForEach([Platform.instagram, .tiktok]) { platform in
                        if let login = WebLogin.of(platform), accounts.signedIn.contains(platform) {
                            HStack {
                                Label(platform.rawValue, systemImage: "checkmark.circle.fill")
                                Spacer()
                                Button("Sign out", role: .destructive) { Task { await accounts.signOut(login) } }
                            }
                        } else {
                            Button("Sign in to \(platform.rawValue)") {
                                dismiss()   // the sign-in page can't open on top of this one
                                Task {
                                    try? await Task.sleep(nanoseconds: 600_000_000)
                                    accounts.signingIn = platform
                                }
                            }
                        }
                    }
                } footer: {
                    Text("For posts and profiles of private accounts you follow. You sign in on the site's own page, and the sign-in stays between this phone and that site. Everything public is still read without your account.")
                }

                Section {
                    Button("Forget saved posts (\(savedCount))", role: .destructive) {
                        SavedPosts.forget()
                        savedCount = 0
                    }
                    .disabled(savedCount == 0)
                } footer: {
                    Text("Downloading a profile skips the posts you saved before. This makes it save them again.")
                }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
