#if canImport(UIKit)
import BrowserCore
import Foundation
import WebKit

// Pop-ups a page opens without a tap (docs/decisions.md, "Pop-ups: held back without a tap, said
// once, allowed per site"). WebKit keeps the gate (`javaScriptCanOpenWindowsAutomatically` is off),
// and a refused window never reaches `createWebViewWith`. This is how Plain learns of the refusal
// and opens it later when the user asks.

/// Whether the user let a site open pop-ups by itself. Read when a page's pop-up is refused, so it
/// answers from memory: load the stored list at launch and write changes behind it.
public protocol SitePopupStore: AnyObject {
    func popupsAllowed(forSite site: String) -> Bool
    func setPopupsAllowed(_ allowed: Bool, forSite site: String)
}

/// The default until Storage provides a persistent store.
public final class InMemorySitePopupStore: SitePopupStore {
    private var allowed: Set<String> = []

    public init() {}

    public func popupsAllowed(forSite site: String) -> Bool {
        allowed.contains(site)
    }

    public func setPopupsAllowed(_ allowed: Bool, forSite site: String) {
        if allowed { self.allowed.insert(site) } else { self.allowed.remove(site) }
    }
}

/// A private session's pop-up choices over the persistent ones: a site allowed in regular tabs is
/// allowed in private ones too; the session's own changes stay in memory.
final class LayeredPopupStore: SitePopupStore {
    private let base: any SitePopupStore
    private var own: [String: Bool] = [:]

    init(base: any SitePopupStore) {
        self.base = base
    }

    func popupsAllowed(forSite site: String) -> Bool {
        own[site] ?? base.popupsAllowed(forSite: site)
    }

    func setPopupsAllowed(_ allowed: Bool, forSite site: String) {
        own[site] = allowed
    }
}

public protocol PopupPresenter: AnyObject {
    /// A page in `tab` tried to open a pop-up without a tap and Plain held it back; `count` held
    /// back on this page load so far. Returns whether the shell said so: the engine asks again on
    /// this page load only after the user taps the page. Default: false.
    func tab(_ tab: Tab, heldBackPopups count: Int) -> Bool
    /// The shell's side-pane ticket, captured synchronously when a pop-up request starts, so
    /// deferred callbacks carry it instead of claiming `.user`. Default: nil.
    func popupPaneTicket(for tab: Tab) -> IntentGate.Ticket?
    /// Opens a held-back pop-up's URL in a new tab when the originating main frame could not run
    /// its replay script. `ticket` is from the user's Open tap, so any side-pane effect runs as
    /// `.late` while the tab still opens.
    func tab(_ tab: Tab, openPopupFallback url: URL, ticket: IntentGate.Ticket?)
}

extension PopupPresenter {
    public func tab(_ tab: Tab, heldBackPopups count: Int) -> Bool { false }
    public func popupPaneTicket(for tab: Tab) -> IntentGate.Ticket? { nil }
    public func tab(_ tab: Tab, openPopupFallback url: URL, ticket: IntentGate.Ticket?) {
        if let linkHost = self as? any LinkMenuPresenter {
            linkHost.tab(tab, open: url, placement: .newTab)
        } else {
            tab.load(url)
        }
    }
}

/// The page-world watch over `window.open`.
enum PopupWatch {
    static let handlerName = "plainPopup"
    /// A world of its own, whose `window.open` is the browser's, whatever the page did to its own.
    static let world = WKContentWorld.world(name: "PlainPopups")

    /// It must run in the page's world to see the page's calls.
    static let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)

    /// Reports a `window.open` that returned null although the page had no tap to spend
    /// (`navigator.userActivation`). With `noopener` a null comes back either way, so only the
    /// missing tap says it was refused. A script's click on a `target=_blank` link is not watched:
    /// its link can change around the click, and the address, opener and referrer rules a later
    /// Open would use could not be read reliably. A blank window is never reported: there is
    /// nothing to show. A page that posts on its own can only report a window it could have asked
    /// the user to open anyway.
    static let source = """
        (() => {
          const open = window.open;
          if (typeof open !== 'function') return;
          // The page's own globals may change later: what the watch needs is kept now.
          const apply = Reflect.apply, toText = String, URLType = URL, activation = navigator.userActivation;
          const handlers = window.webkit && window.webkit.messageHandlers;
          let posts = 0;
          const tapped = () => activation ? activation.isActive : true;
          const post = (url, features) => {
            // A page that tries in a loop: past this many, nothing more is sent.
            if (++posts > \(FixedChoices.popupsCountedPerPage)) return;
            try { (handlers || window.webkit.messageHandlers).\(handlerName).postMessage({ url, features }); } catch (e) {}
          };
          const resolve = (text) => {
            if (!text.trim()) return null;
            try { return new URLType(text, document.baseURI).href; } catch (e) { return null; }
          };
          // The plain substring rule HeldPopup.protections uses: a call naming noopener or
          // noreferrer anywhere may return null although it opened.
          const severs = (features) => /noopener|noreferrer/i.test(features);
          const wrapped = { open(...args) {
            const active = tapped();
            // Read once, before the call, as the browser reads them.
            const url = args.length > 0 && args[0] !== undefined ? toText(args[0]) : '';
            const features = args.length > 2 && args[2] !== undefined ? toText(args[2]) : '';
            const call = [url, args.length > 1 ? args[1] : undefined, features].slice(0, Math.max(args.length, 1));
            const opened = apply(open, this === undefined || this === null ? window : this, call);
            if (opened) return opened;
            try {
              if (active && severs(features)) return opened;
              const address = resolve(url);
              if (address) post(address, features);
            } catch (e) {}
            return opened;
          } }.open;
          try { Object.defineProperty(window, 'open', { value: wrapped, writable: true, configurable: true, enumerable: true }); } catch (e) {}
        })();
        """
}

/// A pop-up the browser refused. Its window name is not kept: Plain opens it as `_blank` whatever
/// the page named, so a report can never load over the page or one of its frames. Of its features
/// only `noopener` and `noreferrer` are kept.
struct HeldPopup {
    let url: URL
    let features: String
    /// The asking document's `location.origin`: the open runs only while the frame still shows a
    /// document of it.
    let originText: String
    /// The same origin as an address, for its site.
    var origin: URL? { URL(string: originText) }

    /// As `location.origin` spells it: "https://example.com", "http://[::1]:8080"; "null" for an
    /// opaque one (a sandboxed frame), which no document matches.
    static func originText(of origin: WKSecurityOrigin) -> String {
        guard !origin.host.isEmpty, !origin.protocol.isEmpty else { return "null" }
        let host = origin.host.contains(":") ? "[\(origin.host)]" : origin.host
        return "\(origin.protocol)://\(host)" + (origin.port == 0 ? "" : ":\(origin.port)")
    }

    /// The longest features string searched; a longer one keeps both protections.
    static let featuresReadLimit = 16_384

    /// `noopener` and/or `noreferrer` for the replay, by a plain substring rule with no tokenizing
    /// and no values, so a replay can never lose a protection the page asked for. Odd strings such
    /// as `noopener=0` are over-protected (docs/decisions.md, "Pop-ups").
    static func protections(in features: String) -> String {
        // A page decides how long the string is: past this, no search runs on the main thread, and
        // the replay keeps both protections.
        guard features.utf16.count <= featuresReadLimit else { return "noopener,noreferrer" }
        let opener = features.range(of: "noopener", options: .caseInsensitive) != nil
        let referrer = features.range(of: "noreferrer", options: .caseInsensitive) != nil
        return [opener || referrer ? "noopener" : nil, referrer ? "noreferrer" : nil].compactMap(\.self).joined(separator: ",")
    }

    /// The pop-up opens from the frame that asked, so `window.opener` is the frame's window.
    let frame: WKFrameInfo

    /// Nil for anything but a report of `PopupWatch.source`, an address that isn't a web page's (or
    /// a blob the page made), or one too long.
    init?(body: Any, frame: WKFrameInfo) {
        guard let body = body as? [String: Any], let text = body["url"] as? String,
              text.utf16.count <= FixedChoices.popupMaxURLLength, let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), ["http", "https", "blob"].contains(scheme),
              scheme == "blob" || url.host()?.isEmpty == false
        else { return nil }
        self.url = url
        originText = Self.originText(of: frame.securityOrigin)
        features = Self.protections(in: body["features"] as? String ?? "")
        self.frame = frame
    }
}

struct SlotPopups {
    /// This page load's count; a new document starts a new one.
    var page = PagePopups()
    /// The last one held back: the notice's Open opens it.
    var waiting: HeldPopup?
    /// Bumped when a new document commits: an open queued for the old one never runs.
    var document = 0
    /// Held-back pop-ups Plain will open, one at a time. `fallBack`: a new tab stands in when their
    /// frame is gone. `ticket`: captured when the pop-up was requested.
    var queue: [(popup: HeldPopup, document: Int, fallBack: Bool, ticket: IntentGate.Ticket?)] = []
    /// The open running now: until its script returns, one child tab may open from this tab, and no
    /// other (`WebViewPool.mayOpenChild`).
    var opening: Int?
    /// The running open is one an allowed site made by itself (not the user's Open).
    var openingByItself: Int?
    /// The side-pane ticket captured when the running open was requested.
    var openingTicket: IntentGate.Ticket?
    var openedWhileOpening = false
    var nextOpen = 0
    /// The page that committed last: whose site the refusals are judged by.
    var pageURL: URL?
    /// This tab is a pop-up an allowed site opened by itself: it never opens one by itself in turn.
    var openedByItself = false
    /// Across page loads (`FixedChoices.popupsOpenedPerTab`).
    var openedInTab = 0
}

final class PopupMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var slot: WebViewPool.Slot?

    init(slot: WebViewPool.Slot) {
        self.slot = slot
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let slot, let tab = slot.tab, let pool = tab.pool, pool.readsPopupReports(in: slot),
              let popup = HeldPopup(body: message.body, frame: message.frameInfo)
        else { return }
        pool.popupWasRefused(popup, in: slot)
    }
}
#endif
