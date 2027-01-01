import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// The "SaveMax" button in the share sheet. Saves right there and closes when done.
final class ShareViewController: UIViewController {
    private let state = ShareState()
    private var work: Task<Void, Never>?

    override func viewDidLoad() {
        super.viewDidLoad()
        let host = UIHostingController(rootView: ShareView(state: state) { [weak self] in self?.finish() })
        addChild(host)
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
        work = Task { await start() }
    }

    private func finish() {
        work?.cancel()
        extensionContext?.completeRequest(returningItems: nil)
    }

    private func start() async {
        guard let link = await sharedLink(), let platform = Platform.detect(link) else {
            state.fail("Share a TikTok, YouTube, X or Instagram link")
            return
        }
        state.platform = platform
        do {
            let summary = try await Pipeline.run(link, platform: platform) { [weak self] text, progress in
                self?.state.text = text
                self?.state.progress = progress
            }
            state.done = true
            state.progress = nil
            state.text = summary
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            finish()
        } catch {
            state.fail(error.localizedDescription)
        }
    }

    /// Apps share either a link or text with a link in it.
    private func sharedLink() async -> URL? {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let item = try? await p.loadItem(forTypeIdentifier: UTType.url.identifier, options: nil),
               let url = (item as? URL) ?? (item as? String).flatMap(URL.init(string:)),
               let found = findLink(in: url.absoluteString) { return found }
        }
        for p in providers where p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            if let item = try? await p.loadItem(forTypeIdentifier: UTType.plainText.identifier, options: nil),
               let text = item as? String, let found = findLink(in: text) { return found }
        }
        if let text = (extensionContext?.inputItems.first as? NSExtensionItem)?.attributedContentText?.string {
            return findLink(in: text)
        }
        return nil
    }
}

@MainActor final class ShareState: ObservableObject {
    @Published var text = "Finding the best quality…"
    @Published var progress: Double?
    @Published var done = false
    @Published var failed = false
    @Published var platform: Platform?

    func fail(_ message: String) {
        text = message
        failed = true
        progress = nil
    }
}

struct ShareView: View {
    @ObservedObject var state: ShareState
    let close: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Group {
                if state.done {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                } else if state.failed {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
                } else {
                    Image(systemName: state.platform?.symbol ?? "arrow.down.circle")
                }
            }
            .font(.system(size: 44))
            Text(state.text).multilineTextAlignment(.center).padding(.horizontal)
            if !state.done && !state.failed {
                if let p = state.progress { ProgressView(value: p).padding(.horizontal, 40) } else { ProgressView() }
                Text("Keep this open until it's saved").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(state.failed || state.done ? "Close" : "Cancel", action: close)
                .buttonStyle(.bordered)
                .padding(.bottom, 30)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground))
    }
}
