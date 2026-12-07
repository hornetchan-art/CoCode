import SwiftUI
import UIKit
import WebKit

/// The in-app browser. You browse it on the Browser tab; the chat drives the
/// same page through `BrowserTools`. iOS doesn't let apps control Safari, so
/// logins here are separate from Safari's (they persist in the app).
@MainActor
final class BrowserController: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    /// Made on first use (a page opens, or the assistant needs one), so the Browser
    /// tab shows its top bar without building a web view first.
    private var existingWebView: WKWebView?
    var webView: WKWebView {
        if let existingWebView { return existingWebView }
        let view = makeWebView()
        existingWebView = view
        return view
    }
    /// True once a page has been opened. Until then the Browser tab shows only its welcome text.
    @Published private(set) var hasPage = false
    @Published private(set) var url: URL?
    @Published private(set) var title = ""
    @Published private(set) var isLoading = false
    @Published private(set) var canGoBack = false
    /// Incognito: a web view with its own non-persistent store. Cookies, logins and
    /// site data from this mode are dropped when it's switched off.
    @Published private(set) var isPrivate = false
    /// Blocks requests to common ad and tracker domains. Challenge pages are never blocked.
    @Published var blocksAds: Bool {
        didSet {
            UserDefaults.standard.set(blocksAds, forKey: Self.blockAdsKey)
            syncAdRules()
        }
    }
    /// True on a Cloudflare-style "verify you are human" page. The user completes it by hand.
    @Published private(set) var needsHumanCheck = false
    /// What the assistant is doing right now, shown over the page.
    @Published var activity: String?

    static let blockAdsKey = "browserBlocksAds"
    private var loadWaiters: [CheckedContinuation<Void, Never>] = []
    private let world = WKContentWorld.world(name: "CoCode")
    private var adRules: WKContentRuleList?

    override init() {
        blocksAds = UserDefaults.standard.object(forKey: Self.blockAdsKey) as? Bool ?? true
        super.init()
        compileAdRules()
    }

    private func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = isPrivate ? .nonPersistent() : .default()
        config.allowsInlineMediaPlayback = true
        if blocksAds, !needsHumanCheck, let adRules { config.userContentController.add(adRules) }
        // A real initial size: snapshots and layout code misbehave with a zero frame.
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: config)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        view.isOpaque = false
        view.backgroundColor = UIColor(red: 0x1B / 255, green: 0x3B / 255, blue: 0x8F / 255, alpha: 1)
        return view
    }

    /// Switches incognito on or off. Switching swaps in a new web view, so the open page closes.
    func setPrivate(_ on: Bool) {
        guard on != isPrivate else { return }
        if let old = existingWebView {
            old.stopLoading()
            old.navigationDelegate = nil
            old.uiDelegate = nil
            old.removeFromSuperview()
        }
        existingWebView = nil
        isPrivate = on
        hasPage = false
        resumeWaiters()
        refreshState()
    }

    // MARK: - Ad blocking

    private static let adDomains = [
        "doubleclick.net", "googlesyndication.com", "googleadservices.com", "adservice.google.com",
        "taboola.com", "outbrain.com", "criteo.com", "adnxs.com", "adsrvr.org", "moatads.com",
    ]

    /// Human-check services. A later `ignore-previous-rules` rule lets these through even if an ad rule matches.
    private static let challengeDomains = [
        "challenges.cloudflare.com", "hcaptcha.com", "recaptcha.net", "google.com/recaptcha", "gstatic.com/recaptcha",
    ]

    /// Matches the domain itself and its subdomains, but not lookalikes such as `notdoubleclick.net`.
    private static func hostFilter(_ domain: String) -> String {
        let parts = domain.split(separator: "/", maxSplits: 1).map(String.init)
        let host = NSRegularExpression.escapedPattern(for: parts[0])
        let path = parts.count > 1 ? "/" + NSRegularExpression.escapedPattern(for: parts[1]) : "[:/]"
        return "^[^:]+://+([^:/]+\\.)?" + host + path
    }

    private func compileAdRules() {
        let block: [[String: Any]] = Self.adDomains.map {
            ["trigger": ["url-filter": Self.hostFilter($0)], "action": ["type": "block"]]
        }
        let allow: [[String: Any]] = Self.challengeDomains.map {
            ["trigger": ["url-filter": Self.hostFilter($0)], "action": ["type": "ignore-previous-rules"]]
        }
        let rules = block + allow
        guard let data = try? JSONSerialization.data(withJSONObject: rules),
              let json = String(data: data, encoding: .utf8) else { return }
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "CoCodeAds", encodedContentRuleList: json) { [weak self] list, _ in
            Task { @MainActor in
                guard let self else { return }
                self.adRules = list
                self.syncAdRules()
            }
        }
    }

    /// Rules are off while a human-check page is showing, so nothing it loads gets blocked.
    private func syncAdRules() {
        guard let controller = existingWebView?.configuration.userContentController else { return }
        controller.removeAllContentRuleLists()
        if blocksAds, !needsHumanCheck, let adRules { controller.add(adRules) }
    }

    // MARK: - Navigation

    func open(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let target: URL?
        if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            target = url
        } else if trimmed.contains("."), !trimmed.contains(" "), let url = URL(string: "https://" + trimmed) {
            target = url
        } else {
            var components = URLComponents(string: "https://www.bing.com/search")!
            components.queryItems = [URLQueryItem(name: "q", value: trimmed)]
            target = components.url
        }
        guard let target else { return }
        hasPage = true
        webView.load(URLRequest(url: target))
    }

    func goBack() { if existingWebView?.canGoBack == true { existingWebView?.goBack() } }
    func reload() { existingWebView?.reload() }
    func stopLoading() { existingWebView?.stopLoading() }

    /// Waits until the page stops loading, or `timeout` seconds pass.
    func settle(timeout: Double = 8) async {
        // Give a click or submit a moment to start a navigation.
        try? await Task.sleep(nanoseconds: 400_000_000)
        guard existingWebView?.isLoading == true else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                await withCheckedContinuation { self.loadWaiters.append($0) }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            }
            await group.next()
            group.cancelAll()
            self.resumeWaiters()
        }
    }

    private func resumeWaiters() {
        let waiters = loadWaiters
        loadWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    // MARK: - Scripts

    func run(_ body: String, _ arguments: [String: Any] = [:]) async throws -> Any? {
        try await webView.callAsyncJavaScript(body, arguments: arguments, in: nil, contentWorld: world)
    }

    /// A JPEG of what's on screen, base64, at most `width` points wide.
    func screenshot(width: CGFloat = 800) async -> String? {
        let config = WKSnapshotConfiguration()
        guard let webView = existingWebView, webView.bounds.width > 0 else { return nil }
        config.snapshotWidth = NSNumber(value: Double(min(width, webView.bounds.width)))
        guard let image = try? await webView.takeSnapshot(configuration: config) else { return nil }
        return image.jpegData(compressionQuality: 0.6)?.base64EncodedString()
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation _: WKNavigation!) {
        refreshState()
    }

    func webView(_ webView: WKWebView, didFinish _: WKNavigation!) {
        refreshState()
        resumeWaiters()
    }

    func webView(_ webView: WKWebView, didFail _: WKNavigation!, withError _: Error) {
        refreshState()
        resumeWaiters()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError _: Error) {
        refreshState()
        resumeWaiters()
    }

    /// Links that open a new window load in the same view instead.
    func webView(_ webView: WKWebView, createWebViewWith _: WKWebViewConfiguration, for action: WKNavigationAction,
                 windowFeatures _: WKWindowFeatures) -> WKWebView?
    {
        if action.targetFrame == nil { webView.load(action.request) }
        return nil
    }

    private func refreshState() {
        guard let webView = existingWebView else {
            url = nil; title = ""; isLoading = false; canGoBack = false; needsHumanCheck = false
            return
        }
        url = webView.url
        title = webView.title ?? ""
        isLoading = webView.isLoading
        canGoBack = webView.canGoBack
        let host = webView.url?.host?.lowercased() ?? ""
        let check = host == "challenges.cloudflare.com" || title.lowercased().hasPrefix("just a moment")
        if check != needsHumanCheck {
            needsHumanCheck = check
            syncAdRules()
        }
    }
}

/// Hosts the shared WKWebView in SwiftUI. The web view goes into the container
/// once, when the container is made; it's never moved during a layout update.
/// Switching incognito makes a new web view; the caller keys this host on
/// `isPrivate` with `.id`, so SwiftUI makes a fresh container for it.
struct WebViewHost: UIViewRepresentable {
    let controller: BrowserController

    func makeUIView(context _: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .clear
        let webView = controller.webView
        webView.removeFromSuperview()
        webView.frame = container.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(webView)
        return container
    }

    func updateUIView(_: UIView, context _: Context) {}
}
