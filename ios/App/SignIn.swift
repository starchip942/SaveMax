import SwiftUI
import WebKit

/// Who's signed in, for every screen that shows it.
@MainActor
final class Accounts: ObservableObject {
    @Published private(set) var signedIn: Set<Platform> = []
    /// The site whose sign-in page is open.
    @Published var signingIn: Platform?

    /// Something went wrong with a sign-in that did work on the site.
    @Published var problem: String?
    private var watcher: NSObjectProtocol?

    init() {
        refresh()
        watcher = NotificationCenter.default.addObserver(forName: WebLogin.changed, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    func refresh() { signedIn = Set([WebLogin.instagram, .tiktok].filter(\.isSignedIn).map(\.platform)) }

    /// Keeps the session once the site has given one, and closes the page.
    func finish(_ login: WebLogin) async {
        let kept = await login.saveFromWebView()
        signingIn = nil
        if !kept { problem = "You signed in to \(login.platform.rawValue), but this iPhone couldn't keep the sign-in. Try again." }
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
        view.uiDelegate = context.coordinator
        #if DEBUG
        view.configuration.userContentController.addUserScript(WKUserScript(source: "window.__e=[];window.addEventListener('error',e=>__e.push((e.message||'load')+' '+((e.target&&(e.target.src||e.target.href))||e.filename||'')),true);window.addEventListener('unhandledrejection',e=>__e.push('rejected '+e.reason));document.addEventListener('securitypolicyviolation',e=>__e.push('csp '+e.blockedURI+' '+e.violatedDirective));", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        Task {
            for _ in 0..<5 {
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                let s = try? await view.evaluateJavaScript("JSON.stringify({u:location.href,r:document.readyState,t:document.title,text:document.body.innerText.slice(0,300),n:document.querySelectorAll('*').length,inputs:document.querySelectorAll('input').length,scripts:document.scripts.length,e:__e.slice(0,12),h:document.body.scrollHeight,w:innerWidth+'x'+innerHeight,body:document.body.innerHTML.replace(/<script[\\s\\S]*?<\\/script>/g,'').slice(0,700)})")
                debugNote("page \(login.platform.rawValue) \(String(describing: s)) loading \(view.isLoading) \(view.estimatedProgress) frame \(view.frame)")
            }
        }
        #endif
        let jar = view.configuration.websiteDataStore.httpCookieStore
        Task {
            await login.dropOldSession(jar)
            jar.add(context.coordinator)
            view.load(URLRequest(url: login.page))
        }
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Watcher) {
        view.configuration.websiteDataStore.httpCookieStore.remove(coordinator)
    }

    /// Notices the moment the site hands out a session.
    @MainActor
    final class Watcher: NSObject, WKHTTPCookieStoreObserver, WKUIDelegate {
        private let login: WebLogin
        private let onSession: () -> Void
        private var found = false

        init(_ login: WebLogin, _ onSession: @escaping () -> Void) {
            self.login = login
            self.onSession = onSession
        }

        /// "Continue with Facebook" and the like open a second window; it's shown on top of the page.
        func webView(_ page: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            let window = WKWebView(frame: page.bounds, configuration: configuration)
            window.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            window.customUserAgent = WebLogin.userAgent
            window.uiDelegate = self
            page.addSubview(window)
            return window
        }

        func webViewDidClose(_ window: WKWebView) { window.removeFromSuperview() }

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
