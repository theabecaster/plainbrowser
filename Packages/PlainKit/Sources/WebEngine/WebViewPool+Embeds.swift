#if canImport(UIKit)
import BrowserCore
import UIKit
import WebKit

/// The official embeds' web views (docs/research/messages.md §6, "Its own web view configuration",
/// and §4, "No preloading"), for the post frame (`PostFrame`) and the Debug proofs
/// (docs/research/messages-proofs.md).
///
/// Each embed gets a configuration of its own: a non-persistent data store (no cookies: every
/// embed is seen logged out and no platform learns who opened it), no content rule lists and no
/// page scripts of Plain's, inline media, media that plays only after the user's own tap (held by
/// WebKit itself where the platform's player allows it: `EmbedHostPage.holdsMediaForTap`), and one
/// listening script in its own content world (`EmbedHostPage.bridge`). The pool owns them, as it
/// owns every web view; at most `EmbedChoices.maxLive` live at once, and a new one evicts the
/// oldest.
public enum EmbedChoices {
    /// `FixedChoices.postFrameMaxLiveEmbeds` (docs/research/messages.md §4).
    public static let maxLive = FixedChoices.postFrameMaxLiveEmbeds
    #if DEBUG
    /// How long the memory proof's kill waits for WebKit to tell of the process' end before it
    /// tries the next way: a crash is told within a few hundred ms where it is told at all.
    public static let killWait: Duration = .seconds(3)
    #endif
}

#if DEBUG
/// What `killEmbedProcess` did.
public struct EmbedKill: Sendable {
    /// The delegate heard the process end.
    public var ended: Bool
    /// The process id, each way tried and what came of it.
    public var how: String
}
#endif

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
    /// A line from the diagnostics probe (`EmbedHostPage.probe`), when the screen asked for it.
    case probe(String)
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
    let framed: Bool

    init(slot: EmbedSlot, webView: WKWebView, handler: EmbedHandler, page: EmbedHostPage, dark: Bool, framed: Bool) {
        self.slot = slot
        self.webView = webView
        self.handler = handler
        self.page = page
        self.dark = dark
        self.framed = framed
    }
}

extension WebViewPool {
    /// A new embed web view in `slot`, loading `page`'s host page. A view the slot held is
    /// released first; with `EmbedChoices.maxLive` already live, the oldest is evicted (its
    /// observer hears `.evicted`). The caller puts the view on screen and releases the slot
    /// after.
    /// `framed`: the post frame's page (`EmbedHostPage.html`). `diagnostics` adds the listening
    /// probe to every frame (a look at a failing embed; never for a pass; Debug builds only).
    public func embedWebView(
        for page: EmbedHostPage, dark: Bool, in slot: EmbedSlot, observer: any EmbedObserver, framed: Bool = false,
        size: CGSize = .zero, diagnostics: Bool = false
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
        // Plain never presses play: the user's own tap does. WebKit holds the media until a
        // touch where the platform's player can live with that (`holdsMediaForTap`).
        configuration.mediaTypesRequiringUserActionForPlayback = page.holdsMediaForTap ? .all : []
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
        #if DEBUG
        if diagnostics {
            let probeWorld = WKContentWorld.world(name: EmbedHostPage.probeWorldName)
            controller.addUserScript(WKUserScript(
                source: EmbedHostPage.probe(), injectionTime: .atDocumentStart, forMainFrameOnly: false, in: probeWorld
            ))
            controller.add(WeakEmbedProbe(handler), contentWorld: probeWorld, name: EmbedHostPage.probeHandlerName)
        }
        #endif
        configuration.userContentController = controller
        // At the size it will show at: an embed that lays out once, as it loads (Threads'), would
        // otherwise take the width of a web view not yet placed and stay wider than the frame.
        let webView = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: configuration)
        #if DEBUG
        webView.isInspectable = true
        #endif
        webView.navigationDelegate = handler
        webView.uiDelegate = handler
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.isOpaque = false
        // Under the page, never on it: what shows below a post's end, and it fades in with the post.
        webView.backgroundColor = framed && page.isAlwaysWhite ? .white : .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        // A framed player fills its page: nothing to scroll, and no rubber band under a video.
        if framed, !page.measuresItself { webView.scrollView.isScrollEnabled = false }
        let entry = EmbedEntry(slot: slot, webView: webView, handler: handler, page: page, dark: dark, framed: framed)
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

    #if DEBUG
    /// How many tabs have a live web view (the memory proof's samples).
    public var liveTabWebViewCount: Int { liveWebViewCount }

    /// Ends `slot`'s web content process on purpose, to prove recovery (WebKit SPI, Debug only,
    /// never in a release), and says what happened, for the result.
    ///
    /// First `_killWebContentProcess`, which ends the process as a crash does: WebKit tells the
    /// delegate once it sees the process gone. On the Duo that never came (run of 2026-12-05:
    /// the embed went on playing after the kill, so the process was never ended, or its end not
    /// seen). So when the delegate has heard nothing after `EmbedChoices.killWait`, it asks
    /// WebKit to end the process itself (`_killWebContentProcessAndResetState`), which marks it
    /// ended at once and tells the delegate from there. Each step is in the returned line.
    public func killEmbedProcess(in slot: EmbedSlot) async -> EmbedKill {
        guard let entry = embeds.first(where: { $0.slot == slot }) else {
            return EmbedKill(ended: false, how: "no embed in the slot")
        }
        let webView = entry.webView
        let handler = entry.handler
        let before = handler.terminations
        func pid() -> String {
            let selector = NSSelectorFromString("_webProcessIdentifier")
            guard webView.responds(to: selector), let value = webView.value(forKey: "_webProcessIdentifier") as? NSNumber else { return "?" }
            return value.stringValue
        }
        // Whether the delegate heard the end, within the wait. The embed may be gone meanwhile.
        func heard() async -> Bool {
            let deadline = ContinuousClock.now + EmbedChoices.killWait
            while ContinuousClock.now < deadline {
                if handler.terminations > before { return true }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return handler.terminations > before
        }
        var steps: [String] = ["pid \(pid())"]
        for name in ["_killWebContentProcess", "_killWebContentProcessAndResetState"] {
            let selector = NSSelectorFromString(name)
            guard webView.responds(to: selector) else {
                steps.append("\(name) missing")
                continue
            }
            let start = ContinuousClock.now
            webView.perform(selector)
            if await heard() {
                let took = ContinuousClock.now - start
                let ms = Int(Double(took.components.seconds) * 1000 + Double(took.components.attoseconds) / 1e15)
                steps.append("\(name) ended it, delegate told in \(ms) ms")
                return EmbedKill(ended: true, how: steps.joined(separator: "; "))
            }
            steps.append("\(name) not seen by the delegate in \(Int(EmbedChoices.killWait.components.seconds)) s (pid now \(pid()))")
        }
        return EmbedKill(ended: false, how: steps.joined(separator: "; "))
    }
    #endif

    private func loadHost(_ entry: EmbedEntry) {
        entry.handler.expectsHost = true
        entry.webView.loadHTMLString(entry.page.html(dark: entry.dark, framed: entry.framed), baseURL: EmbedHostPage.baseURL)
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
    /// How many times WebKit told of this embed's process ending.
    private(set) var terminations = 0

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
        var isEmbedScheme = scheme == "https" || scheme == "about" || scheme == "blob" || scheme == "data"
        #if DEBUG
        // The UI tests' local stand-in for the platforms (`PostViewTestSite`).
        if let origin = PostViewTestSite.origin, url?.absoluteString.hasPrefix(origin + "/") == true { isEmbedScheme = true }
        #endif
        if isEmbedScheme {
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
        terminations += 1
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

    #if DEBUG
    fileprivate func probed(_ body: Any) {
        guard let line = body as? String else { return }
        report(.probe(String(line.prefix(400))))
    }
    #endif
}

#if DEBUG
/// The probe's message handler (diagnostics only): any frame, the probe's own world.
@MainActor
private final class WeakEmbedProbe: NSObject, WKScriptMessageHandler {
    weak var handler: EmbedHandler?

    init(_ handler: EmbedHandler) {
        self.handler = handler
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.world.name == EmbedHostPage.probeWorldName else { return }
        handler?.probed(message.body)
    }
}
#endif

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
