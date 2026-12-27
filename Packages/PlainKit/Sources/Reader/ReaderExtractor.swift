import Foundation
import os
import PerfSignposts
import WebKit

/// Finds a page's main article with Mozilla Readability.
///
/// Everything runs in the reader's own `WKContentWorld` (`ReaderWorld`), never the page world, so
/// page scripts can neither see nor tamper with it.
///
/// Two steps, so ordinary browsing pays almost nothing:
/// 1. **Availability.** `install(in:)` adds only `Readability-readerable.js` (about 4 KB) as a
///    main-frame user script at document end (DOMContentLoaded). It runs `isProbablyReaderable`
///    and reports the answer; `onAvailability` hears it, so the shell can offer reader mode.
/// 2. **Extraction.** `article(in:)`, when the user opens reader mode, injects the full
///    `Readability.js` (about 90 KB) into that document's reader world and parses a clone of the
///    page. The page returns one JSON string, decoded off the main thread.
@MainActor public final class ReaderExtractor: NSObject, WKScriptMessageHandler {
    /// Called on the main thread when a page's readerable check reports: `true` when the page
    /// probably has an article.
    public var onAvailability: ((WKWebView, Bool) -> Void)?

    private struct Availability {
        weak var webView: WKWebView?
        let url: URL?
        let available: Bool
    }

    private struct Kept {
        weak var webView: WKWebView?
        let url: URL?
        /// The document the article came from (`ReaderExtractor.documentToken`), with how many
        /// times its page had changed by then.
        let document: DocumentToken
        let article: ReaderArticle?
    }

    /// Names the document a web view shows (a new document, a reload too, gets a new `id`) and
    /// how many times its page changed in place since the reader first read it (`changes`).
    private struct DocumentToken: Equatable {
        let id: String
        let changes: String
    }

    private static let messageName = "plainReaderAvailability"

    private let world = WKContentWorld.world(name: ReaderWorld.contentWorldName)
    private var availability: [ObjectIdentifier: Availability] = [:]
    private var kept: [ObjectIdentifier: Kept] = [:]

    public override init() {}

    // MARK: Availability

    /// Adds the readerable check to `controller`, in the reader world. Call it while building a
    /// web view's configuration, before its first navigation. Reads the script off the main thread.
    public func install(in controller: WKUserContentController) async throws {
        try await prepare()
        installPrepared(in: controller)
    }

    /// The check, once `prepare()` has read it: one script for every tab.
    private var checkScript: WKUserScript?

    /// Reads the readerable check off the main thread, once, so `installPrepared(in:)` can add it
    /// synchronously while a web view is being made.
    public func prepare() async throws {
        guard checkScript == nil else { return }
        let check = try await ReaderResources.readerableScript()
        let source = check + """

            ;(() => {
              // Once per document, whoever asked first (`checkLoadedPage`).
              if (globalThis.__plainReaderChecked) return;
              globalThis.__plainReaderChecked = true;
              let available = false;
              try { available = !!document.body && isProbablyReaderable(document); } catch (e) {}
              window.webkit.messageHandlers.\(Self.messageName).postMessage(available);
            })();
            """
        checkScript = WKUserScript(source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world)
    }

    /// True once `prepare()` has read the check.
    public var isPrepared: Bool { checkScript != nil }

    /// `install(in:)` without the wait: adds the check if `prepare()` has finished and returns
    /// whether it did. A script added to a web view that already exists runs from its next page on.
    @discardableResult
    public func installPrepared(in controller: WKUserContentController) -> Bool {
        guard let checkScript else { return false }
        // The handler first: a page that ends its load between the two has someone to report to.
        controller.add(WeakMessageHandler(self), contentWorld: world, name: Self.messageName)
        controller.addUserScript(checkScript)
        return true
    }

    /// Asks a page that loaded before its controller had the check: it reports as any page does.
    /// Nothing for a page that has reported. One still being parsed reports at its end by itself,
    /// and so does the page a load on its way will bring: `url` is that one's already, so the
    /// document still there is left alone.
    public func checkLoadedPage(in webView: WKWebView) {
        guard let checkScript, let url = webView.url, isAvailable(in: webView) == nil else { return }
        webView.callAsyncJavaScript(
            "if (document.readyState === 'loading' || document.URL !== url) return;\n" + checkScript.source,
            arguments: ["url": url.absoluteString], in: nil, in: world)
    }

    /// The last readerable report for the page `webView` shows now, or `nil` before it reports.
    public func isAvailable(in webView: WKWebView) -> Bool? {
        guard let entry = availability[ObjectIdentifier(webView)], entry.webView === webView,
              entry.url == webView.url
        else { return nil }
        return entry.available
    }

    public func userContentController(
        _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) {
        guard message.name == Self.messageName, message.frameInfo.isMainFrame,
              let webView = message.webView, let available = message.body as? Bool
        else { return }
        let key = ObjectIdentifier(webView)
        prune()
        availability[key] = Availability(webView: webView, url: webView.url, available: available)
        // Every document reports once, including a reload of the same URL: a new report means the
        // kept article is out of date. (Hits are also checked against the live document's token.)
        kept[key] = nil
        onAvailability?(webView, available)
    }

    // MARK: Extraction

    #if DEBUG
    /// How many reads went to the page (Readability ran), not to what was kept: tests count it.
    private(set) var extractions = 0
    #endif

    /// The page's article, or `nil` when the page isn't readerable. Repeated calls for the same
    /// document return the article already found (with `install(in:)`, a reload starts over).
    /// Throws `CancellationError` when the web view navigates away or reloads while extracting.
    ///
    /// Each document gets a random token in the reader world, which a new document (a reload too)
    /// never has. A result counts only if the web view still shows the document it came from.
    public func article(in webView: WKWebView) async throws -> ReaderArticle? {
        let signposter = Signposts.signposter
        let state = signposter.beginInterval(Signposts.readerExtract)
        defer { signposter.endInterval(Signposts.readerExtract, state) }

        let key = ObjectIdentifier(webView)
        let url = webView.url
        // Kept only while the page is as it was: one that changed in place (a feed, an app that
        // swaps its article without a navigation) is read again.
        if let entry = kept[key], entry.webView === webView, entry.url == url,
           try await documentToken(in: webView) == entry.document {
            return entry.article
        }
        #if DEBUG
        extractions += 1
        #endif
        let (document, article) = try await extract(in: webView)
        // The page navigated or reloaded while extracting: the result belongs to a page no longer
        // shown. A change in place meanwhile does not count: the next read finds it.
        guard webView.url == url, try await documentToken(in: webView)?.id == document.id else {
            throw CancellationError()
        }
        prune()
        kept[key] = Kept(webView: webView, url: url, document: document, article: article)
        return article
    }

    /// The token of the document `webView` shows now, or `nil` if extraction never ran in it.
    private func documentToken(in webView: WKWebView) async throws -> DocumentToken? {
        let value = try await webView.callAsyncJavaScript(
            "return globalThis.\(Self.tokenName) ? globalThis.\(Self.tokenName) + '\\n' + (globalThis.\(Self.changesName) ?? 0) : null",
            in: nil, contentWorld: world) as? String
        return value.flatMap(Self.token(from:))
    }

    /// "<id>\n<changes>" as the page gives it.
    private static func token(from text: some StringProtocol) -> DocumentToken? {
        guard let newline = text.firstIndex(of: "\n") else { return nil }
        return DocumentToken(id: String(text[..<newline]), changes: String(text[text.index(after: newline)...]))
    }

    /// Forgets what was kept for `webView`, for example when its tab closes.
    public func forget(_ webView: WKWebView) {
        availability[ObjectIdentifier(webView)] = nil
        kept[ObjectIdentifier(webView)] = nil
    }

    /// Runs the check and the parse in the reader world, installing Readability first when this
    /// document's reader world doesn't have it yet.
    /// Returns the token of the document it ran in, with the article.
    private func extract(in webView: WKWebView) async throws -> (DocumentToken, ReaderArticle?) {
        var result = try await callExtract(in: webView)
        if result == Self.missing {
            let script = try await ReaderResources.readabilityScript()
            try Task.checkCancellation()
            _ = try await webView.evaluateJavaScript(script, in: nil, contentWorld: world)
            result = try await callExtract(in: webView)
        }
        // "<token>\n<changes>\n<payload>": the payload is a status or the article JSON.
        guard let first = result.firstIndex(of: "\n"),
              let second = result[result.index(after: first)...].firstIndex(of: "\n"),
              let token = Self.token(from: result[..<second])
        else { throw CancellationError() }
        let payload = result[result.index(after: second)...]
        guard payload != Self.notReaderable else { return (token, nil) }
        return (token, try await Self.decode(String(payload)))
    }

    private func callExtract(in webView: WKWebView) async throws -> String {
        try Task.checkCancellation()
        let value = try await webView.callAsyncJavaScript(Self.extractBody, in: nil, contentWorld: world)
        guard let result = value as? String else { throw CancellationError() }
        return result
    }

    /// A copy of the page in the site's own words, an expression. A translated page (WebEngine's
    /// `PageTranslation`) puts its original text in place for the copy and its translation back
    /// inside the two dispatches, before anything paints; an untranslated page just clones. So
    /// the reader and a reading-list copy keep the original, and the reader follows the
    /// translation itself.
    static let originalCopy = """
        (() => { document.dispatchEvent(new Event("plain-translate-original"));
          try { return document.cloneNode(true); }
          finally { document.dispatchEvent(new Event("plain-translate-translated")); } })()
        """

    private static let missing = "missing"
    /// The reader-world global that names the current document.
    private static let tokenName = "__plainReaderDocument"
    /// The reader-world global that counts the page's changes in place, watched from each read
    /// until the first change after it (one observer callback, then none).
    private static let changesName = "__plainReaderChanges"
    private static let notReaderable = "none"

    /// The body of an async function run in the reader world. It returns one string: a status,
    /// or the article as JSON, so the app receives a single value instead of a bridged dictionary.
    ///
    /// Readability is not a sanitizer, so the content is cleaned here too, in an inert
    /// `<template>`: no elements that load, navigate, submit or style (`meta` refresh, `base`,
    /// frames, plugins, forms, SVG animation), no event handlers or inline styles, and no
    /// `javascript:`/`data:` URLs except `data:` images. The reader page's CSP and JavaScript-off
    /// configuration are the second layer.
    private static let extractBody = """
        if (typeof Readability !== "function" || typeof isProbablyReaderable !== "function") return "missing";
        const id = globalThis.\(tokenName) ??= Math.random().toString(36).slice(2) + Date.now().toString(36);
        globalThis.\(changesName) ??= 0;
        let token = id + "\\n" + globalThis.\(changesName);
        try {
          if (!document.body) return token + "\\nnone";
          // An earlier read's watch stops before the copy: a change it saw still counts, the
          // translation's swap around the copy (below) is no change.
          const earlier = globalThis.__plainReaderWatch;
          if (earlier) {
            if (earlier.takeRecords().length) globalThis.\(changesName) += 1;
            earlier.disconnect();
            globalThis.__plainReaderWatch = null;
          }
          // The check and the parse both read the site's words (a translation can shorten
          // paragraphs under the check's threshold).
          const copy = \(originalCopy);
          // From the copy on, the page's first change in place makes what is read now stale:
          // one observer callback, then none.
          const watch = new MutationObserver(() => {
            watch.disconnect();
            if (globalThis.__plainReaderWatch === watch) globalThis.__plainReaderWatch = null;
            globalThis.\(changesName) += 1;
          });
          watch.observe(document, { subtree: true, childList: true, characterData: true,
                                    attributeFilter: ["hidden", "aria-hidden"] });
          globalThis.__plainReaderWatch = watch;
          token = id + "\\n" + globalThis.\(changesName);
          if (!isProbablyReaderable(copy)) return token + "\\nnone";
          const a = new Readability(copy).parse();
          if (!a || !a.content || !(a.textContent || "").trim()) return token + "\\nnone";
          const t = document.createElement("template");
          t.innerHTML = a.content;
          t.content.querySelectorAll(
            "script,style,link,meta,base,iframe,frame,frameset,object,embed,applet,form,input,button," +
            "select,textarea,noscript,template,dialog,foreignObject,animate,set,animateMotion,animateTransform"
          ).forEach(e => e.remove());
          const urlAttrs = ["href", "src", "xlink:href", "action", "formaction", "poster", "srcset",
                            "background", "cite", "data", "ping"];
          for (const el of t.content.querySelectorAll("*")) {
            for (const { name, value } of Array.from(el.attributes)) {
              const n = name.toLowerCase();
              const v = value.replace(/[\\s\\u0000-\\u001f]+/g, "").toLowerCase();
              if (n.startsWith("on") || n === "style" || n === "srcdoc" || n === "http-equiv" || n === "formaction") {
                el.removeAttribute(name);
              } else if (urlAttrs.includes(n) && /^(javascript|vbscript|data):/.test(v)
                         && !(n === "src" && el.localName === "img" && v.startsWith("data:image/"))) {
                el.removeAttribute(name);
              }
            }
          }
          // Heading permalinks ("#", "¶", "§") are page chrome, not text.
          t.content.querySelectorAll("h1 a, h2 a, h3 a, h4 a, h5 a, h6 a").forEach(link => {
            const text = link.textContent.trim();
            const href = link.getAttribute("href") || "";
            const here = href.startsWith("#") || (href.includes("#") && href.split("#")[0] === document.URL.split("#")[0]);
            if ((text === "" || text === "#" || text === "¶" || text === "§") && here) link.remove();
          });
          // Opening blocks some sites put before the article: a short section label ending in a
          // dash ("Biz & IT —", the eyebrow) and a one-sentence summary heading (the dek, often the
          // page's description). They move to the reader's header instead of reading as headings.
          // Only headings among the first few blocks count, so a first paragraph always stays.
          const norm = s => (s || "").replace(/\\s+/g, " ").trim();
          const excerpt = norm(a.excerpt);
          let eyebrow = null, dek = null;
          const lead = Array.from(t.content.querySelectorAll("h1,h2,h3,h4,h5,h6,p")).slice(0, 3);
          for (const [i, el] of lead.entries()) {
            const text = norm(el.textContent);
            if (!text) continue;
            const heading = /^H[1-6]$/.test(el.tagName);
            if (!heading) break;
            // The title, if Readability kept it, is the header's already: look past it.
            if (text === norm(a.title)) continue;
            const next = lead[i + 1];
            const nextIsDek = next && /^H[1-6]$/.test(next.tagName) && norm(next.textContent).length >= 40;
            if (!eyebrow && !dek && text.length <= 40 && text.split(" ").length <= 5
                && (/\\s[\\u2014\\u2013|:-]$/.test(text) || /[\\u2014\\u2013]$/.test(text) || nextIsDek)) {
              eyebrow = text.replace(/\\s*[\\u2014\\u2013|:-]\\s*$/, "");
              el.remove();
              continue;
            }
            if (!dek && ((excerpt && text === excerpt) || (text.length >= 40 && /[.!?\\u2026]$/.test(text)))) {
              dek = text;
              el.remove();
              continue;
            }
            break;
          }
          const box = document.createElement("div");
          box.appendChild(t.content);
          return token + "\\n" + JSON.stringify({
            eyebrow: eyebrow || null,
            dek: dek || null,
            title: a.title || document.title || "",
            byline: a.byline || null,
            siteName: a.siteName || null,
            contentHTML: box.innerHTML,
            textLength: a.length || 0,
            lang: a.lang || document.documentElement.lang || null,
            dir: a.dir || null,
            excerpt: a.excerpt || null,
            url: document.URL
          });
        } catch (e) {
          return token + "\\nnone";
        }
        """

    /// Decodes the page's JSON off the main thread.
    @concurrent private static func decode(_ json: String) async throws -> ReaderArticle? {
        try JSONDecoder().decode(ReaderArticle.self, from: Data(json.utf8))
    }

    private func prune() {
        availability = availability.filter { $0.value.webView != nil }
        kept = kept.filter { $0.value.webView != nil }
    }
}

/// `WKUserContentController` keeps its message handlers strongly. This keeps the extractor weakly,
/// so a long-lived controller never keeps it alive.
@MainActor private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: (any WKScriptMessageHandler)?

    init(_ target: any WKScriptMessageHandler) {
        self.target = target
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}
