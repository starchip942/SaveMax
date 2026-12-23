import SwiftUI
import WebKit

@main
struct SaveMaxApp: App {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
        }
        .onChange(of: phase) { _, now in
            if now == .active { model.checkClipboard() }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Copy a TikTok, YouTube, X or Instagram link, then open SaveMax, or tap Share → SaveMax in the app. It saves to Photos by itself, in the quality picked here.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        PasteButton(payloadType: String.self) { strings in
                            Task { @MainActor in
                                for s in strings { model.submit(s) }
                            }
                        }
                        .buttonBorderShape(.capsule)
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
                                .swipeActions {
                                    if job.state == .failed {
                                        Button("Retry") { model.retry(job) }.tint(.blue)
                                    }
                                }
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
                if job.state == .working {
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
    @Environment(\.dismiss) private var dismiss
    @State private var signedIn = false
    @State private var showLogin = false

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
                    if signedIn {
                        Label("Signed in to Instagram", systemImage: "checkmark.circle.fill")
                        Button("Sign out", role: .destructive) {
                            Task { await InstagramLogin.signOut(); signedIn = await InstagramLogin.isSignedIn() }
                        }
                    } else {
                        Button("Sign in to Instagram") { showLogin = true }
                    }
                } footer: {
                    Text("Only needed if Instagram won't share a post. You sign in on Instagram's own page; it also gets reels in their best quality.")
                }
            }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() } }
            .task { signedIn = await InstagramLogin.isSignedIn() }
            .sheet(isPresented: $showLogin, onDismiss: {
                Task { await InstagramLogin.saveFromWebView(); signedIn = await InstagramLogin.isSignedIn() }
            }) {
                NavigationStack {
                    WebView(url: URL(string: "https://www.instagram.com/accounts/login/")!)
                        .navigationTitle("Instagram")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { Button("Done") { showLogin = false } }
                }
            }
        }
    }
}

struct WebView: UIViewRepresentable {
    let url: URL
    func makeUIView(context: Context) -> WKWebView {
        let w = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        w.load(URLRequest(url: url))
        return w
    }
    func updateUIView(_ view: WKWebView, context: Context) {}
}
