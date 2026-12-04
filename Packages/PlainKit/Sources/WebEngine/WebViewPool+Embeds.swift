#if canImport(UIKit) && DEBUG
import BrowserCore
import UIKit
import WebKit

/// The official embeds' web views (docs/research/messages.md §6, "Its own web view configuration",
/// and §4, "No preloading"), for the Messages phase 0 proofs (docs/research/messages-proofs.md).
/// Debug only until Messages is built.
///
/// Each embed gets a configuration of its own: a non-persistent data store (no cookies: every
/// embed is seen logged out and no platform learns who opened it), no content rule lists and no
/// page scripts of Plain's, inline media, media that plays only after the user's own tap, and one
/// listening script in its own content world (`EmbedHostPage.bridge`). The pool owns them, as it
/// owns every web view; at most `EmbedChoices.maxLive` live at once, and a new one evicts the
/// oldest.
public enum EmbedChoices {
    /// Two: a conversation's Reels-style paging keeps the one on screen and the next
    /// (docs/research/messages.md §4).
    public static let maxLive = 2
}

/// Where a screen keeps one embed web view.
public struct EmbedSlot: Hashable, Sendable {
    let id = UUID()
    public init() {}
}

/// What happens inside an embed's web view, for the screen showing it.
public enum EmbedEvent: Sendable {
    /// The host page itself loaded (it makes no request).
    case hostLoaded
    /// A checked message from the host page's bridge.
    case message(EmbedMessage)
    /// The embed tried to take the whole page somewhere (a link out, "View more on Instagram",
    /// a redirect). Refused here; the post frame will load the full site in the same tab.
    /// `tapped`: the user's own tap started it.
    case leftEmbed(URL?, tapped: Bool)
    /// A custom scheme (`instagram://`, `barcelona://`) refused.
    case refusedScheme(URL?)
    /// `window.open` (or `target=_blank`) refused.
    case refusedWindow(URL?)
    /// A navigation inside the embed's frame (login walls show up here).
    case frameNavigation(URL)
    /// The embed's web content process ended (crash, jetsam, or killed on purpose).
    case processTerminated
    /// The pool took this embed's web view for a newer one.
    case evicted
    /// The host page failed to load.
    case failed(String)
}

@MainActor
public protocol EmbedObserver: AnyObject {
    func embed(_ slot: EmbedSlot, did event: EmbedEvent)
}

/// One live embed: its web view and the object answering its delegates.
@MainActor
final class EmbedEntry {
    let slot: EmbedSlot
    let webView: WKWebView
    let handler: EmbedHandler
    let page: EmbedHostPage
    let dark: Bool

    init(slot: EmbedSlot, webView: WKWebView, handler: EmbedHandler, page: EmbedHostPage, dark: Bool) {
        self.slot = slot
        self.webView = webView
        self.handler = handler
        self.page = page
        self.dark = dark
    }
}

extension WebViewPool {
    /// A new embed web view in `slot`, loading `page`'s host page. A view the slot held is
    /// released first; with `EmbedChoices.maxLive` already live, the oldest is evicted (its
    /// observer hears `.evicted`). The caller puts the view on screen and releases the slot
    /// after.
    public func embedWebView(
        for page: EmbedHostPage, dark: Bool, in slot: EmbedSlot, observer: any EmbedObserver
    ) -> WKWebView {
        releaseEmbedWebView(in: slot)
        while embeds.count >= EmbedChoices.maxLive {
            let oldest = embeds.removeFirst()
            discardEmbed(oldest)
            oldest.handler.observer?.embed(oldest.slot, did: .evicted)
        }
        let handler = EmbedHandler(slot: slot, observer: observer)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = true
        // Plain never presses play: the user's own tap does.
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.dataDetectorTypes = []
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.upgradeKnownHostsToHTTPS = true
        let controller = WKUserContentController()
        let world = WKContentWorld.world(name: EmbedHostPage.worldName)
        controller.addUserScript(WKUserScript(
            source: page.bridge(), injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world
        ))
        // A weak hop: the controller keeps its handlers.
        controller.add(WeakEmbedMessages(handler), contentWorld: world, name: EmbedHostPage.handlerName)
        configuration.userContentController = controller
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.isInspectable = true
        webView.navigationDelegate = handler
        webView.uiDelegate = handler
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        let entry = EmbedEntry(slot: slot, webView: webView, handler: handler, page: page, dark: dark)
        embeds.append(entry)
        loadHost(entry)
        return webView
    }

    /// The pool lets go of `slot`'s embed: its load stops and its process can go.
    public func releaseEmbedWebView(in slot: EmbedSlot) {
        guard let index = embeds.firstIndex(where: { $0.slot == slot }) else { return }
        discardEmbed(embeds.remove(at: index))
    }

    /// Loads the host page again (after its process ended: "Tap to reload").
    public func reloadEmbed(in slot: EmbedSlot) {
        guard let entry = embeds.first(where: { $0.slot == slot }) else { return }
        loadHost(entry)
    }

    /// How many embed web views are live.
    public var liveEmbedCount: Int { embeds.count }

    /// How many tabs have a live web view (the memory proof's samples).
    public var liveTabWebViewCount: Int { liveWebViewCount }

    /// Ends `slot`'s web content process on purpose, to prove recovery (WebKit SPI
    /// `_killWebContentProcess`, Debug only, never in a release). False when WebKit lacks it.
    public func killEmbedProcess(in slot: EmbedSlot) -> Bool {
        guard let webView = embeds.first(where: { $0.slot == slot })?.webView else { return false }
        let selector = NSSelectorFromString("_killWebContentProcess")
        guard webView.responds(to: selector) else { return false }
        webView.perform(selector)
        return true
    }

    private func loadHost(_ entry: EmbedEntry) {
        entry.handler.expectsHost = true
        entry.webView.loadHTMLString(entry.page.html(dark: entry.dark), baseURL: EmbedHostPage.baseURL)
    }

    private func discardEmbed(_ entry: EmbedEntry) {
        entry.webView.stopLoading()
        entry.webView.navigationDelegate = nil
        entry.webView.uiDelegate = nil
        entry.webView.configuration.userContentController.removeAllScriptMessageHandlers()
        entry.webView.removeFromSuperview()
    }
}

/// An embed's navigation, UI and message delegate: lets the host page and the embed's own frames
/// load, and refuses every way out (docs/research/messages.md §6, "Every exit is caught").
@MainActor
final class EmbedHandler: NSObject, WKNavigationDelegate, WKUIDelegate {
    let slot: EmbedSlot
    weak var observer: (any EmbedObserver)?
    /// The next main-frame load is the host page.
    var expectsHost = false

    init(slot: EmbedSlot, observer: any EmbedObserver) {
        self.slot = slot
        self.observer = observer
    }

    private func report(_ event: EmbedEvent) {
        observer?.embed(slot, did: event)
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor action: WKNavigationAction, preferences: WKWebpagePreferences
    ) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        let url = action.request.url
        let scheme = url?.scheme?.lowercased() ?? ""
        let isMain = action.targetFrame?.isMainFrame ?? true
        if isMain {
            if expectsHost, url == EmbedHostPage.baseURL {
                expectsHost = false
                return (.allow, preferences)
            }
            if !["https", "http", "about"].contains(scheme) {
                report(.refusedScheme(url))
            } else {
                report(.leftEmbed(url, tapped: action.navigationType == .linkActivated))
            }
            return (.cancel, preferences)
        }
        // A link the user tapped inside the embed leaves it, even when it targets the embed's own
        // frame: the post frame loads it as the full site.
        if action.navigationType == .linkActivated {
            report(scheme == "https" || scheme == "http" ? .leftEmbed(url, tapped: true) : .refusedScheme(url))
            return (.cancel, preferences)
        }
        // The embed's own frame: https pages (and the blank pages frames start on).
        if scheme == "https" || scheme == "about" || scheme == "blob" || scheme == "data" {
            if scheme == "https", let url { report(.frameNavigation(url)) }
            return (.allow, preferences)
        }
        report(.refusedScheme(url))
        return (.cancel, preferences)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        report(.hostLoaded)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        report(.failed(error.localizedDescription))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        report(.failed(error.localizedDescription))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        report(.processTerminated)
    }

    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for action: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        report(.refusedWindow(action.request.url))
        return nil
    }

    func webView(
        _ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin, initiatedByFrame frame: WKFrameInfo,
        type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        .deny
    }

    fileprivate func received(_ body: Any) {
        guard let message = EmbedMessage.parse(body) else { return }
        report(.message(message))
    }
}

/// The script message handler, holding the embed's handler weakly.
@MainActor
private final class WeakEmbedMessages: NSObject, WKScriptMessageHandler {
    weak var handler: EmbedHandler?

    init(_ handler: EmbedHandler) {
        self.handler = handler
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        // Only the host page's own frame, in the bridge's world.
        guard message.frameInfo.isMainFrame, message.world.name == EmbedHostPage.worldName else { return }
        handler?.received(message.body)
    }
}
#endif
