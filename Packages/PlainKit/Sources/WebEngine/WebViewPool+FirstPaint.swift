#if canImport(UIKit)
import BrowserCore
import Foundation
import UIKit
import WebKit

// Whether a tab's page has painted something (fix-relaunch-white): what lets a remembered page's
// picture give way to the live page without a blank screen between them. Asked only for the one
// web view a picture is held over, for its current document, in a world of its own: no script is
// installed on any web view, and a page can neither answer nor fake the answer (an isolated
// content world's `callAsyncJavaScript` result never passes through the page's own scripts).
extension WebViewPool {
    /// One probe's longest wait: the caller asks again at its next beat, so a page that never
    /// draws holds no promise, timer or web view for longer than this.
    public static let paintProbeLimitMs = 2000

    /// The world the probe runs in: apart from the page's and from the engine's other scripts.
    static let paintWorld = WKContentWorld.world(name: "PlainFirstPaint")

    /// Resolves once the document has drawn something: its first contentful paint (Paint Timing,
    /// buffered, so a paint before the probe counts), or, for a document that reports none (a
    /// background colour alone, an image document), a laid-out body two frames after it is
    /// parsed. Never resolves for a document with nothing to draw yet (the empty one before the
    /// load commits); a document replaced meanwhile makes the call fail.
    static let firstPaintSource = """
        // Only the document the tab committed: never the empty one a web view starts with, a
        // srcdoc, or the one before the commit (its paint is not the new page's).
        const here = location.href.split('#')[0];
        if (location.protocol === 'about:' || here !== expected) return false;
        return await new Promise((done) => {
          let settled = false;
          const finish = (value) => { if (!settled) { settled = true; done(value); } };
          // Bounded: the caller asks again, so nothing waits on a page that never draws.
          setTimeout(() => finish(false), limit);
          const framesThen = () => requestAnimationFrame(() => requestAnimationFrame(() => finish('drawn')));
          try {
            const observer = new PerformanceObserver((list) => {
              if (list.getEntriesByName('first-contentful-paint').length) { observer.disconnect(); finish('contentful'); }
            });
            observer.observe({ type: 'paint', buffered: true });
          } catch (e) {}
          const area = (node) => { const r = node.getBoundingClientRect(); return r.width * r.height; };
          // A ground of its own (not clear, not plain white) is the page's look; else something
          // drawn: text as rendered, or a picture, a canvas, a video, an embedded frame.
          const plain = (color) => color === 'transparent' || /rgba\\([^)]*,\\s*0\\)$/.test(color)
            || color === 'rgb(255, 255, 255)';
          const drawn = () => {
            const body = document.body;
            if (document.readyState === 'loading' || !body) return false;
            if (!plain(getComputedStyle(document.documentElement).backgroundColor)
              || !plain(getComputedStyle(body).backgroundColor)) return true;
            if ((body.innerText || '').trim().length > 0) return true;
            for (const node of body.querySelectorAll('img,svg,canvas,video,picture,iframe,embed,object')) {
              if (area(node) > 0) return true;
            }
            return false;
          };
          const check = () => {
            if (settled || contentfulOnly) return;
            if (drawn()) { framesThen(); return; }
            setTimeout(check, 50);
          };
          check();
        });
        """

    /// Whether `tab`'s committed document has painted: waits for it (at most
    /// `paintProbeLimitMs`), and answers false when the tab has no web view, its document is not
    /// the committed one yet, or it is replaced meanwhile, so the caller asks again. A PDF has no
    /// document to ask: it has drawn once its load ends.
    ///
    /// `contentfulOnly`: only the browser's own first contentful paint counts (text, a picture),
    /// for a picture of the page to keep (`LaunchSaveRules`): a laid-out body is not enough there.
    public func firstPaint(in tab: Tab, contentfulOnly: Bool = false, limitMs: Int = paintProbeLimitMs) async -> Bool {
        guard let webView = existingWebView(for: tab), let committed = tab.url else { return false }
        if tab.isPDF { return !tab.isLoading }
        let started = tab.navigationCount
        var expected = URLComponents(url: committed, resolvingAgainstBaseURL: false)
        expected?.fragment = nil
        do {
            let value = try await webView.callAsyncJavaScript(
                Self.firstPaintSource,
                arguments: [
                    "expected": expected?.url?.absoluteString ?? committed.absoluteString, "limit": limitMs,
                    "contentfulOnly": contentfulOnly,
                ],
                in: nil, contentWorld: Self.paintWorld
            )
            return value is String && tab.navigationCount == started
        } catch {
            return false
        }
    }

    /// Whether `tab` has a web view at all (live, or on its way to it).
    public func hasWebView(for tab: Tab) -> Bool {
        existingWebView(for: tab) != nil
    }
}
#endif
