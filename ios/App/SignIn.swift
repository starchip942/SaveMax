import SwiftUI
import WebKit

/// Who's signed in, for every screen that shows it.
@MainActor
final class Accounts: ObservableObject {
    @Published private(set) var signedIn: Set<Platform> = []
    /// The site whose sign-in page is open.
    @Published var signingIn: Platform?

    init() { refresh() }

    func refresh() { signedIn = Set([WebLogin.instagram, .tiktok].filter(\.isSignedIn).map(\.platform)) }

    /// Keeps the session once the site has given one, and closes the page.
    func finish(_ login: WebLogin) async {
        guard await login.saveFromWebView() else { return }
        signingIn = nil
        refresh()
    }

    func signOut(_ login: WebLogin) async {
        await login.signOut()
        refresh()
    }
}

struct SignInButton: View {
    @EnvironmentObject var accounts: Accounts
    let platform: Platform

    var body: some View {
        Button { accounts.signingIn = platform } label: {
            Label("Sign in to \(platform.rawValue)", systemImage: "person.crop.circle.badge.plus")
        }
    }
}

/// The site's own sign-in page. The password only goes to the site; the app keeps the session it gives back.
struct SignInSheet: View {
    @EnvironmentObject var accounts: Accounts
    let login: WebLogin

    var body: some View {
        NavigationStack {
            SignInPage(login: login) { Task { await accounts.finish(login) } }
                .navigationTitle(login.platform.rawValue)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Cancel") { accounts.signingIn = nil } }
        }
    }
}

private struct SignInPage: UIViewRepresentable {
    let login: WebLogin
    let onSession: () -> Void

    func makeCoordinator() -> Watcher { Watcher(login, onSession) }

    func makeUIView(context: Context) -> WKWebView {
        let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        view.customUserAgent = WebLogin.userAgent
        view.configuration.websiteDataStore.httpCookieStore.add(context.coordinator)
        view.load(URLRequest(url: login.page))
        Task { await context.coordinator.check(view.configuration.websiteDataStore.httpCookieStore) }   // already signed in here
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Watcher) {
        view.configuration.websiteDataStore.httpCookieStore.remove(coordinator)
    }

    /// Notices the moment the site hands out a session.
    @MainActor
    final class Watcher: NSObject, WKHTTPCookieStoreObserver {
        private let login: WebLogin
        private let onSession: () -> Void
        private var found = false

        init(_ login: WebLogin, _ onSession: @escaping () -> Void) {
            self.login = login
            self.onSession = onSession
        }

        nonisolated func cookiesDidChange(in store: WKHTTPCookieStore) {
            Task { @MainActor in await check(store) }
        }

        func check(_ store: WKHTTPCookieStore) async {
            guard !found, await login.hasSession(store), !found else { return }
            found = true
            try? await Task.sleep(nanoseconds: 1_500_000_000)   // the other cookies follow right after
            onSession()
        }
    }
}
