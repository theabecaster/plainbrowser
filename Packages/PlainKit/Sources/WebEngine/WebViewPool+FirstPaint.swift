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
    /// The world the probe runs in: apart from the page's and from the engine's other scripts.
    static let paintWorld = WKContentWorld.world(name: "PlainFirstPaint")

    /// Resolves once the document has drawn something: its first contentful paint (Paint Timing,
    /// buffered, so a paint before the probe counts), or, for a document that reports none (a
    /// background colour alone, an image document), a laid-out body two frames after it is
    /// parsed. Never resolves for a document with nothing to draw yet (the empty one before the
    /// load commits); a document replaced meanwhile makes the call fail.
    static let firstPaintSource = """
        return await new Promise((done) => {
          let settled = false;
          const finish = () => { if (!settled) { settled = true; done(true); } };
          const framesThen = () => requestAnimationFrame(() => requestAnimationFrame(finish));
          try {
            const observer = new PerformanceObserver((list) => {
              if (list.getEntriesByName('first-contentful-paint').length) { observer.disconnect(); finish(); }
            });
            observer.observe({ type: 'paint', buffered: true });
          } catch (e) {}
          const clear = (color) => color === 'transparent' || /rgba\\([^)]*,\\s*0\\)$/.test(color);
          const drawn = () => {
            // The empty document a web view starts with (or keeps before the load commits) has
            // nothing of the page.
            if (location.protocol === 'about:') return false;
            const body = document.body;
            if (document.readyState === 'loading' || !body) return false;
            const coloured = !clear(getComputedStyle(document.documentElement).backgroundColor)
              || !clear(getComputedStyle(body).backgroundColor);
            const content = body.childElementCount > 0 || (body.textContent || '').trim().length > 0;
            return coloured || (content && body.getBoundingClientRect().height > 0);
          };
          const check = () => {
            if (settled) return;
            if (drawn()) { framesThen(); return; }
            setTimeout(check, 50);
          };
          check();
        });
        """

    /// Whether `tab`'s current document has painted: waits for it, and answers false at once when
    /// the tab has no web view or its document is replaced meanwhile (a commit of the next page),
    /// so the caller asks again for the new one.
    public func firstPaint(in tab: Tab) async -> Bool {
        guard let webView = existingWebView(for: tab) else { return false }
        let started = tab.navigationCount
        do {
            let value = try await webView.callAsyncJavaScript(
                Self.firstPaintSource, arguments: [:], in: nil, contentWorld: Self.paintWorld
            )
            return (value as? Bool) == true && tab.navigationCount == started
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
