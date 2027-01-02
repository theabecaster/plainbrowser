#if canImport(UIKit)
import BrowserCore
import DesignSystem
import Reader
import UIKit
import WebEngine
import WebKit

/// The reader view: a pool web view for the `plain-reader:` page, shown over the tab's page in the same container, so Back or Hide Reader
/// returns to the page exactly as it was. Only reader pages load in it: a tapped link closes the reader and opens in the tab
/// (`onOpenLink`); anything else is cancelled. Each presenter (one per pane) has its own slot in the pool.
final class ReaderPresenter: NSObject, WKNavigationDelegate {
    private(set) var webView: WKWebView?
    private var handler: ReaderSchemeHandler?
    private var slot = WebViewPool.AuxiliarySlot()
    private weak var pool: WebViewPool?
    var onOpenLink: (URL) -> Void = { _ in }
    var onShown: () -> Void = {}
    private var insets: (obscured: UIEdgeInsets, minimum: UIEdgeInsets, maximum: UIEdgeInsets)?

    var isShowing: Bool { webView != nil }
    /// For Site Comments' page capsule; nil once the reader closes.
    private(set) var articleURL: URL?

    isolated deinit {
        pool?.releaseAuxiliaryWebView(in: slot)
    }

    /// Once per opening; the web view goes, still clear, over the page. `pageURL`: the article's page.
    func prepare(
        pool: WebViewPool, pageURL: URL?, isPrivate: Bool, profile: ProfileID, in container: UIView, scrollDelegate: any UIScrollViewDelegate
    ) {
        guard webView == nil else { return }
        var schemeHandler: ReaderSchemeHandler?
        // The tab's own store: private, or its profile's.
        let webView = pool.auxiliaryWebView(in: slot, pageURL: pageURL, isPrivate: isPrivate, profile: profile) { configuration in
            schemeHandler = ReaderSchemeHandler.install(in: configuration)
        }
        self.pool = pool
        handler = schemeHandler
        webView.navigationDelegate = self
        webView.isFindInteractionEnabled = true
        webView.allowsLinkPreview = false
        webView.isOpaque = false
        Paper.apply(to: webView)
        Paper.apply(to: webView.scrollView)
        webView.scrollView.alwaysBounceVertical = true
        webView.scrollView.hideChromeEdgeEffects()
        webView.scrollView.delegate = scrollDelegate
        webView.accessibilityIdentifier = "readerView"
        webView.alpha = 0
        webView.frame = container.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(webView)
        self.webView = webView
        if let insets { setInsets(obscured: insets.obscured, minimumViewport: insets.minimum, maximumViewport: insets.maximum) }
    }

    func show(_ article: ReaderArticle) async throws {
        guard let webView, let handler else { return }
        articleURL = article.url
        try await handler.show(article, in: webView)
    }

    func close(animated: Bool) {
        guard let webView else { return }
        self.webView = nil
        articleURL = nil
        handler = nil
        webView.navigationDelegate = nil
        webView.scrollView.delegate = nil
        webView.stopLoading()
        // It keeps its content rules until it has left the screen; the next one has its own slot.
        let remove = { [pool, slot] in
            webView.removeFromSuperview()
            pool?.releaseAuxiliaryWebView(in: slot)
        }
        pool = nil
        slot = WebViewPool.AuxiliarySlot()
        guard animated, webView.alpha > 0 else { return remove() }
        Motion.animate(Motion.urlFocus, changes: { webView.alpha = 0 }, completion: Motion.ensured(Motion.urlFocusSpring, remove))
    }

    func setObscuredTop(_ top: CGFloat) {
        insets?.obscured.top = top
        guard let webView, webView.obscuredContentInsets.top != top else { return }
        webView.obscuredContentInsets.top = top
    }

    func setInsets(obscured: UIEdgeInsets, minimumViewport: UIEdgeInsets, maximumViewport: UIEdgeInsets) {
        insets = (obscured, minimumViewport, maximumViewport)
        guard let webView else { return }
        if webView.obscuredContentInsets != obscured { webView.obscuredContentInsets = obscured }
        webView.scrollView.followObscuredBottom(obscured.bottom)
        webView.scrollView.followObscuredSides(of: obscured)
        if webView.minimumViewportInset != minimumViewport || webView.maximumViewportInset != maximumViewport {
            webView.setMinimumViewportInset(minimumViewport, maximumViewportInset: maximumViewport)
        }
    }

    // MARK: WKNavigationDelegate

    func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        let url = action.request.url
        if ReaderRenderer.isReaderURL(url) {
            decisionHandler(.allow)
            return
        }
        decisionHandler(.cancel)
        // Only a tap leaves the reader; a page can't navigate on its own (JavaScript is off).
        if action.navigationType == .linkActivated, let url, action.targetFrame?.isMainFrame != false {
            onOpenLink(url)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView, webView.alpha == 0 else { return }
        Motion.animate(Motion.urlFocus, changes: { webView.alpha = 1 })
        onShown()
    }
}
#endif
