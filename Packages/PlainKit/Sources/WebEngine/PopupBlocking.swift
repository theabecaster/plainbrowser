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

/// The page-world watch over `window.open`.
enum PopupWatch {
    static let handlerName = "plainPopup"
    /// Where Plain opens a held-back pop-up: a world of its own, whose `window.open` is the
    /// browser's, whatever the page did to its own.
    static let world = WKContentWorld.world(name: "PlainPopups")

    /// Every frame, from document start. It must run in the page's world to see the page's calls.
    static let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)

    /// Reports a window the browser refused: `window.open` that returned null although the page
    /// had no tap to spend (`navigator.userActivation`). With `noopener` a null comes back either
    /// way, so only the missing tap says it was refused. A script's click on a `target=_blank`
    /// link is not watched: its link can change before and after the click, and the address,
    /// opener and referrer rules a later Open would use could not be read reliably (review round
    /// 3); such a refusal stays silent, as before. A blank window (`window.open()`) is never
    /// reported: there is nothing to show. The handler is looked up at each call; a page that
    /// posts on its own can only report a window it could have asked the user to open anyway.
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
          // `noopener` or `noreferrer` as window.open reads them (the HTML standard's tokenizer:
          // separators are ASCII whitespace, = and ,; a boolean is on when empty, yes, true or a
          // nonzero integer), as HeldPopup.protections reads them too.
          const severs = (features) => {
            const sep = (c) => c === '=' || c === ',' || c === ' ' || c === '\\t' || c === '\\n' || c === '\\f' || c === '\\r';
            const tokens = {};
            let i = 0;
            while (i < features.length) {
              while (i < features.length && sep(features[i])) i++;
              let name = '';
              while (i < features.length && !sep(features[i])) name += features[i++];
              while (i < features.length && features[i] !== '=') { if (features[i] === ',' || !sep(features[i])) break; i++; }
              let value = '';
              if (i < features.length && sep(features[i])) {
                while (i < features.length && sep(features[i])) { if (features[i] === ',') break; i++; }
                while (i < features.length && !sep(features[i])) value += features[i++];
              }
              if (name) tokens[name.toLowerCase()] = value.toLowerCase();
            }
            // ASCII whitespace, a sign, ASCII digits; any digit but 0 is on (a number too large for
            // WebKit's int reads as on: a replay never drops a protection).
            const on = (v) => {
              if (v === undefined) return false;
              if (v === '' || v === 'yes' || v === 'true') return true;
              const match = /^[ \\t\\n\\f\\r]*[-+]?([0-9]*)/.exec(v);
              return /[1-9]/.test(match ? match[1] : '');
            };
            return on(tokens.noopener) || on(tokens.noreferrer);
          };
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

/// A pop-up the browser refused, as the page asked for it. Its window name is not kept: Plain
/// opens it as a new window (`_blank`) whatever the page named, so a report can never load over
/// the page or one of its frames. Of its features only `noopener` and `noreferrer` are kept
/// (a tab has no size or position), read from the whole string.
struct HeldPopup {
    let url: URL
    let features: String
    /// The asking document's origin, as `location.origin` spells it: the open runs only while the
    /// frame still shows a document of it.
    let originText: String
    /// The same origin as an address, for its site.
    var origin: URL? { URL(string: originText) }

    /// The longest feature string read; a longer one keeps both protections, as if it named them.
    static let featuresReadLimit = 4_096

    /// An origin as `location.origin` spells it: "https://example.com", "http://[::1]:8080";
    /// "null" for an opaque one (a sandboxed frame), which no document matches.
    static func originText(of origin: WKSecurityOrigin) -> String {
        guard !origin.host.isEmpty, !origin.protocol.isEmpty else { return "null" }
        let host = origin.host.contains(":") ? "[\(origin.host)]" : origin.host
        return "\(origin.protocol)://\(host)" + (origin.port == 0 ? "" : ":\(origin.port)")
    }

    /// `noopener` and/or `noreferrer`, as `window.open` reads them from `features`: the HTML
    /// standard's "tokenize the features argument" (separators are ASCII whitespace, `=` and
    /// `,`), each read as a boolean feature (empty, `yes`, `true` or a nonzero integer is on),
    /// as WebKit's `WindowFeatures.cpp` does.
    static func protections(in features: String) -> String {
        guard features.utf16.count <= featuresReadLimit else { return "noopener,noreferrer" }
        let tokens = tokenized(features)
        let opener = tokens["noopener"].map(isOn) ?? false
        let referrer = tokens["noreferrer"].map(isOn) ?? false
        // `noreferrer` implies `noopener`, as in the HTML standard.
        return [opener || referrer ? "noopener" : nil, referrer ? "noreferrer" : nil].compactMap(\.self).joined(separator: ",")
    }

    /// The standard's tokenizer: name to value, ASCII-lowercased; a later name wins.
    static func tokenized(_ features: String) -> [String: String] {
        let text = Array(features.unicodeScalars)
        func isSeparator(_ c: Unicode.Scalar) -> Bool { c == "=" || c == "," || [" ", "\t", "\n", "\u{0C}", "\r"].contains(c) }
        var tokens: [String: String] = [:]
        var i = 0
        while i < text.count {
            while i < text.count, isSeparator(text[i]) { i += 1 }
            var name = ""
            while i < text.count, !isSeparator(text[i]) { name.unicodeScalars.append(text[i]); i += 1 }
            while i < text.count, text[i] != "=" {
                if text[i] == "," || !isSeparator(text[i]) { break }
                i += 1
            }
            var value = ""
            if i < text.count, isSeparator(text[i]) {
                while i < text.count, isSeparator(text[i]) {
                    if text[i] == "," { break }
                    i += 1
                }
                while i < text.count, !isSeparator(text[i]) { value.unicodeScalars.append(text[i]); i += 1 }
            }
            if !name.isEmpty { tokens[name.lowercased()] = value.lowercased() }
        }
        return tokens
    }

    /// The standard's boolean feature: empty, `yes` or `true`, else the integer it starts with
    /// (ASCII whitespace, a sign, ASCII digits; read scalar by scalar) is not zero. A number too
    /// large for WebKit's `int` reads as on here: a protection is never dropped by a replay.
    static func isOn(_ value: String) -> Bool {
        if value.isEmpty || value == "yes" || value == "true" { return true }
        var scalars = Substring(value).unicodeScalars[...]
        while let c = scalars.first, [" ", "\t", "\n", "\u{0C}", "\r"].contains(c) { scalars = scalars.dropFirst() }
        if let c = scalars.first, c == "-" || c == "+" { scalars = scalars.dropFirst() }
        let digits = scalars.prefix { $0.value >= 0x30 && $0.value <= 0x39 }
        return digits.contains { $0 != "0" }
    }

    /// The frame that asked: the pop-up opens from it, so `window.opener` is the frame's window.
    let frame: WKFrameInfo

    /// Reads a report of `PopupWatch.source`. Nil for anything else a page posts, an address
    /// that isn't a web page's (or a blob the page made), or one too long.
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
    /// The running open is one an allowed site made by itself (not the user's Open).
    var openingByItself: Int?
    var openedWhileOpening = false
    var nextOpen = 0
    /// The page that committed last: whose site the refusals are judged by.
    var pageURL: URL?
    /// This tab is a pop-up an allowed site opened by itself: it never opens one by itself in turn.
    var openedByItself = false
    /// Pop-ups this tab's pages opened by themselves, across page loads (`FixedChoices.popupsOpenedPerTab`).
    var openedInTab = 0
}

/// Receives `PopupWatch`'s reports for one tab.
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
