import SwiftUI
import UIKit
import WebKit

/// The in-app browser. You browse it on the Browser tab; the chat drives the
/// same page through `BrowserTools`. iOS doesn't let apps control Safari, so
/// logins here are separate from Safari's (they persist in the app).
@MainActor
final class BrowserController: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    /// Created on first use rather than at app launch.
    private(set) lazy var webView: WKWebView = makeWebView()
    @Published private(set) var url: URL?
    @Published private(set) var title = ""
    @Published private(set) var isLoading = false
    @Published private(set) var canGoBack = false
    /// What the assistant is doing right now, shown over the page.
    @Published var activity: String?

    private var loadWaiters: [CheckedContinuation<Void, Never>] = []
    private let world = WKContentWorld.world(name: "CoCode")

    private func makeWebView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.allowsInlineMediaPlayback = true
        // A real initial size: snapshots and layout code misbehave with a zero frame.
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: config)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        view.isOpaque = false
        view.backgroundColor = UIColor(red: 0x1B / 255, green: 0x3B / 255, blue: 0x8F / 255, alpha: 1)
        return view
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
        if let target { webView.load(URLRequest(url: target)) }
    }

    func goBack() { if webView.canGoBack { webView.goBack() } }
    func reload() { webView.reload() }

    /// Waits until the page stops loading, or `timeout` seconds pass.
    func settle(timeout: Double = 8) async {
        // Give a click or submit a moment to start a navigation.
        try? await Task.sleep(nanoseconds: 400_000_000)
        guard webView.isLoading else { return }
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
        config.snapshotWidth = NSNumber(value: Double(min(width, max(1, webView.bounds.width))))
        guard webView.bounds.width > 0, let image = try? await webView.takeSnapshot(configuration: config) else { return nil }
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
        url = webView.url
        title = webView.title ?? ""
        isLoading = webView.isLoading
        canGoBack = webView.canGoBack
    }
}

/// Hosts the shared WKWebView in SwiftUI. SwiftUI owns the container; the web
/// view moves into whichever container is on screen, so it's never handed to
/// SwiftUI directly (which can crash if SwiftUI rebuilds the view).
struct WebViewHost: UIViewRepresentable {
    let controller: BrowserController

    func makeUIView(context _: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .clear
        attach(to: container)
        return container
    }

    func updateUIView(_ container: UIView, context _: Context) {
        if controller.webView.superview !== container { attach(to: container) }
    }

    private func attach(to container: UIView) {
        let webView = controller.webView
        webView.removeFromSuperview()
        webView.frame = container.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(webView)
    }
}
