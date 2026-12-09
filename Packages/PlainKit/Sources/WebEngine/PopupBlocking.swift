#if canImport(UIKit)
import BrowserCore
import Foundation
import WebKit

// Pop-ups a page opens without a tap (docs/decisions.md, "Pop-ups: held back without a tap, said
// once, allowed per site"). WebKit keeps the gate: `javaScriptCanOpenWindowsAutomatically` is off,
// so a window opens only from a user gesture, exactly as WebKit judges one, and a refused one
// never reaches `createWebViewWith`. This is how Plain learns of the refusal and opens it later
// when the user asks.

/// Whether the user let a site open pop-ups by itself, remembered automatically (Site Settings,
/// or Allow Pop-ups on the notice's menu). Read when a page's pop-up is refused, so it answers
/// from memory: load the stored list at launch and write changes behind it.
public protocol SitePopupStore: AnyObject {
    func popupsAllowed(forSite site: String) -> Bool
    func setPopupsAllowed(_ allowed: Bool, forSite site: String)
}

/// Pop-up choices kept in memory. The default until Storage provides a persistent store.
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

/// A private session's pop-up choices over the persistent ones: it reads them (a site allowed in
/// regular tabs is allowed in private ones too, as blocking's choices are), and keeps its own
/// changes in memory, gone with the private session.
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

/// What the shell says about pop-ups. Every requirement has a default, so a shell without it
/// keeps compiling.
public protocol PopupPresenter: AnyObject {
    /// A page in `tab` tried to open a pop-up without a tap and Plain held it back; `count` held
    /// back on this page load so far. The shell says so when `tab` is on screen and nothing covers
    /// the page, and returns whether it did: the engine asks again on this page load only after
    /// the user taps the page. Default: says nothing, returns false.
    func tab(_ tab: Tab, heldBackPopups count: Int) -> Bool
}

extension PopupPresenter {
    public func tab(_ tab: Tab, heldBackPopups count: Int) -> Bool { false }
}

/// The page-world watch over `window.open` and script clicks on `target=_blank` links.
enum PopupWatch {
    static let handlerName = "plainPopup"
    /// Where Plain opens a held-back pop-up: a world of its own, whose `window.open` is the
    /// browser's, whatever the page did to its own.
    static let world = WKContentWorld.world(name: "PlainPopups")

    /// Every frame, from document start. It must run in the page's world to see the page's calls.
    static let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)

    /// Reports a window the browser refused: `window.open` that returned null although the page
    /// had no tap to spend (`navigator.userActivation`), or a script's click on a `target=_blank`
    /// link with no tap behind it that nothing cancelled. With `noopener` a null comes back either
    /// way, so only the missing tap says it was refused. A blank window (`window.open()`) is never
    /// reported: there is nothing to show. The handler is looked up at each call; a page that
    /// posts on its own can only report a window it could have asked the user to open anyway.
    static let source = """
        (() => {
          const mark = Symbol.for('plainPopupWatch');
          const open = window.open;
          if (typeof open !== 'function' || open[mark]) return;
          const activation = navigator.userActivation;
          const tapped = () => activation ? activation.isActive : true;
          const post = (url, name, features) => {
            try { window.webkit.messageHandlers.\(handlerName).postMessage({ url, name, features }); } catch (e) {}
          };
          const resolve = (url) => {
            if (url === undefined || url === null) return null;
            const text = String(url);
            if (!text.trim()) return null;
            try { return new URL(text, document.baseURI).href; } catch (e) { return null; }
          };
          const severs = (features) => /(^|[\\s,])no(opener|referrer)(\\s*=\\s*(1|yes|true))?\\s*(,|$)/i.test(features);
          const wrapped = { open(...args) {
            const active = tapped();
            const opened = open.apply(this === undefined || this === null ? window : this, args);
            if (opened) return opened;
            const features = args.length > 2 && args[2] !== undefined ? String(args[2]) : '';
            if (active && severs(features)) return opened;
            const url = resolve(args[0]);
            if (url) post(url, args.length > 1 && args[1] !== undefined ? String(args[1]) : '', features);
            return opened;
          } }.open;
          wrapped[mark] = true;
          try { Object.defineProperty(window, 'open', { value: wrapped, writable: true, configurable: true }); } catch (e) {}
          // A script's click on a link that opens a new window: refused without a tap, unless the
          // page cancels the click itself (checked once every listener has run).
          window.addEventListener('click', (event) => {
            if (event.isTrusted || tapped()) return;
            const target = event.target;
            const link = target && target.closest ? target.closest('a[href]') : null;
            if (!link) return;
            // Read once every listener has run, as the browser read the link when it refused it:
            // a handler may change its address, target or rel, or cancel the click.
            setTimeout(() => {
              if (event.defaultPrevented) return;
              if ((link.target || '').toLowerCase() !== '_blank' || link.hasAttribute('download')) return;
              const url = resolve(link.href);
              // As the link would have: no opener unless it asks for one (a `_blank` link's
              // default), no referrer when it says so.
              const rel = (link.rel || '').toLowerCase().split(/\\s+/);
              const features = [rel.includes('opener') && !rel.includes('noopener') ? '' : 'noopener',
                rel.includes('noreferrer') ? 'noreferrer' : ''].filter(Boolean).join(',');
              if (url) post(url, '', features);
            }, 0);
          }, true);
        })();
        """
}

/// A pop-up the browser refused, as the page asked for it. Its window name is not kept: Plain
/// opens it as a new window (`_blank`) whatever the page named, so a report can never load over
/// the page or one of its frames. Of its features only `noopener` and `noreferrer` are kept
/// (a tab has no size or position), read from the whole string.
struct HeldPopup {
    let url: URL
    let features: String

    /// The longest feature string read; a longer one keeps both protections, as if it named them.
    static let featuresReadLimit = 4_096

    /// `noopener` and/or `noreferrer`, as `window.open` would read them from `features`: a name
    /// alone, or with a value other than `0`, `no` or `false` (case aside).
    static func protections(in features: String) -> String {
        guard features.utf16.count <= featuresReadLimit else { return "noopener,noreferrer" }
        var opener = false, referrer = false
        let separators = CharacterSet(charactersIn: ",").union(.whitespacesAndNewlines)
        for part in features.components(separatedBy: separators) where !part.isEmpty {
            let pair = part.split(separator: "=", maxSplits: 1).map { $0.lowercased() }
            let value = pair.count > 1 ? pair[1] : ""
            guard !["0", "no", "false"].contains(value) else { continue }
            if pair[0] == "noopener" { opener = true }
            if pair[0] == "noreferrer" { referrer = true }
        }
        // `noreferrer` implies `noopener`, as in the HTML standard.
        return [opener || referrer ? "noopener" : nil, referrer ? "noreferrer" : nil].compactMap(\.self).joined(separator: ",")
    }
    /// The frame that asked: the pop-up opens from it, so `window.opener` is the frame's window.
    let frame: WKFrameInfo

    /// Reads a report of `PopupWatch.source`. Nil for anything else a page posts, an address
    /// that isn't a web page's (or a blob the page made), or one too long.
    init?(body: Any, frame: WKFrameInfo) {
        guard let body = body as? [String: Any], let text = body["url"] as? String,
              text.utf16.count <= FixedChoices.popupMaxURLLength, let url = URL(string: text),
              let scheme = url.scheme?.lowercased(), ["http", "https", "blob"].contains(scheme)
        else { return nil }
        self.url = url
        features = Self.protections(in: body["features"] as? String ?? "")
        self.frame = frame
    }
}

/// What a tab keeps about pop-ups.
struct SlotPopups {
    /// This page load's count (`PagePopups`); a new document starts a new one.
    var page = PagePopups()
    /// The last one held back: the notice's Open opens it.
    var waiting: HeldPopup?
    /// Bumped when a new document commits: an open queued for the old one never runs.
    var document = 0
    /// Held-back pop-ups Plain will open, one at a time, with the document they belong to and
    /// whether a new tab stands in when their frame is gone.
    var queue: [(popup: HeldPopup, document: Int, fallBack: Bool)] = []
    /// The open running now: until its script returns, one child tab may open from this tab, and
    /// no other (`WebViewPool.mayOpenChild`).
    var opening: Int?
    var openedWhileOpening = false
    var nextOpen = 0
}

/// Receives `PopupWatch`'s reports for one tab.
final class PopupMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var slot: WebViewPool.Slot?

    init(slot: WebViewPool.Slot) {
        self.slot = slot
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let slot, let tab = slot.tab, let pool = tab.pool,
              let popup = HeldPopup(body: message.body, frame: message.frameInfo)
        else { return }
        pool.popupWasRefused(popup, in: slot)
    }
}
#endif
