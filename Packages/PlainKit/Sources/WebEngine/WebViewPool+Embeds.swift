#if canImport(UIKit)
import BrowserCore
import UIKit
import WebKit

/// The official embeds' web views, for the post frame (`PostFrame`) and the Debug proofs.
///
/// Each embed gets a configuration of its own: a non-persistent data store (every embed is seen
/// logged out and no platform learns who opened it), no content rule lists and no page scripts of
/// Plain's, media that plays only after the user's own tap, and one listening script in its own
/// content world (`EmbedHostPage.bridge`). At most `EmbedChoices.maxLive` live at once; a new one
/// evicts the oldest.
public enum EmbedChoices {
    public static let maxLive = FixedChoices.postFrameMaxLiveEmbeds
    #if DEBUG
    /// How long the memory proof's kill waits for WebKit to tell of the process' end before it
    /// tries the next way.
    public static let killWait: Duration = .seconds(3)
    #endif
}

#if DEBUG
public struct EmbedKill: Sendable {
    /// The delegate heard the process end.
    public var ended: Bool
    /// The process id, each way tried and what came of it.
    public var how: String
}
#endif

public struct EmbedSlot: Hashable, Sendable {
    let id = UUID()
    public init() {}
}

public enum EmbedEvent: Sendable {
    case hostLoaded
    /// A checked message from the host page's bridge.
    case message(EmbedMessage)
    /// The embed tried to take the whole page somewhere (a link out, a redirect): refused here.
    /// `tapped`: the user's own tap started it.
    case leftEmbed(URL?, tapped: Bool)
    /// A custom scheme (`instagram://`, `barcelona://`) refused.
    case refusedScheme(URL?)
    /// `window.open` (or `target=_blank`) refused.
    case refusedWindow(URL?)
    /// A navigation inside the embed's frame (login walls show up here).
    case frameNavigation(URL)
    /// A crash, jetsam, or killed on purpose.
    case processTerminated
    /// From the diagnostics probe (`EmbedHostPage.probe`).
    case probe(String)
    /// The pool took this embed's web view for a newer one.
    case evicted
    case failed(String)
}

@MainActor
public protocol EmbedObserver: AnyObject {
    func embed(_ slot: EmbedSlot, did event: EmbedEvent)
}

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
    /// Loads `page`'s host page in a new embed web view. A view the slot held is released first;
    /// with `EmbedChoices.maxLive` already live, the oldest is evicted (its observer hears
    /// `.evicted`). The caller puts the view on screen and releases the slot after. `diagnostics`
    /// adds the listening probe to every frame (Debug builds only).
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
        // Plain never presses play. WebKit holds the media until a touch where the platform's
        // player can live with that.
        configuration.mediaTypesRequiringUserActionForPlayback = page.holdsMediaForTap ? .all : []
        configuration.dataDetectorTypes = []
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.upgradeKnownHostsToHTTPS = true
        let controller = WKUserContentController()
        let world = WKContentWorld.world(name: EmbedHostPage.worldName)
        controller.addUserScript(WKUserScript(
            source: page.bridge(), injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world
        ))
        // Weak: the controller keeps its handlers.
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
        // otherwise stay wider than the frame.
        let webView = WKWebView(frame: CGRect(origin: .zero, size: size), configuration: configuration)
        #if DEBUG
        webView.isInspectable = true
        #endif
        webView.navigationDelegate = handler
        webView.uiDelegate = handler
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.isOpaque = false
        // What shows below a post's end.
        webView.backgroundColor = framed && page.isAlwaysWhite ? .white : .clear
        webView.scrollView.contentInsetAdjustmentBehavior = .never
        // A framed player fills its page: nothing to scroll, and no rubber band under a video.
        if framed, !page.measuresItself { webView.scrollView.isScrollEnabled = false }
        let entry = EmbedEntry(slot: slot, webView: webView, handler: handler, page: page, dark: dark, framed: framed)
        embeds.append(entry)
        loadHost(entry)
        return webView
    }

    public func releaseEmbedWebView(in slot: EmbedSlot) {
        guard let index = embeds.firstIndex(where: { $0.slot == slot }) else { return }
        discardEmbed(embeds.remove(at: index))
    }

    public func reloadEmbed(in slot: EmbedSlot) {
        guard let entry = embeds.first(where: { $0.slot == slot }) else { return }
        loadHost(entry)
    }

    public var liveEmbedCount: Int { embeds.count }

    #if DEBUG
    /// For the memory proof's samples.
    public var liveTabWebViewCount: Int { liveWebViewCount }

    /// Ends `slot`'s web content process on purpose, to prove recovery (WebKit SPI, Debug only,
    /// never in a release).
    ///
    /// First `_killWebContentProcess`, which ends the process as a crash does. On a device the
    /// delegate may never hear of it, so after `EmbedChoices.killWait` WebKit is asked to end the
    /// process itself (`_killWebContentProcessAndResetState`), which tells the delegate at once.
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
        // The embed may be gone meanwhile.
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

/// Lets the host page and the embed's own frames load, and refuses every way out.
@MainActor
final class EmbedHandler: NSObject, WKNavigationDelegate, WKUIDelegate {
    let slot: EmbedSlot
    weak var observer: (any EmbedObserver)?
    /// The next main-frame load is the host page.
    var expectsHost = false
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
        // frame.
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

/// Holds the embed's handler weakly.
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
