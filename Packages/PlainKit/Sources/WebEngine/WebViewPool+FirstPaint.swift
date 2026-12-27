#if canImport(UIKit)
import BrowserCore
import Foundation
import UIKit
import WebKit

/// The one answer a paint ask gives (its result or its deadline, whichever comes first).
@MainActor private final class PaintAnswer {
    var done = false
}

/// The one answer to `isWrittenInto`: the page's, or the end of the wait.
@MainActor private final class WrittenAnswer {
    var continuation: CheckedContinuation<Bool, Never>?

    func give(_ value: Bool) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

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
        let arguments: [String: Any] = [
            "expected": expected?.url?.absoluteString ?? committed.absoluteString, "limit": limitMs, "contentfulOnly": contentfulOnly,
        ]
        // Bounded here too, not only in the page: a web content process the system has suspended
        // (the app leaving) answers nothing, and the caller must not wait on it (exactly one answer).
        let answered = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let once = PaintAnswer()
            let finish: @MainActor (Bool) -> Void = { value in
                guard !once.done else { return }
                once.done = true
                continuation.resume(returning: value)
            }
            webView.callAsyncJavaScript(Self.firstPaintSource, arguments: arguments, in: nil, in: Self.paintWorld) { result in
                if case .success(let value) = result { finish(value is String) } else { finish(false) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(limitMs + 200)) {
                MainActor.assumeIsolated { finish(false) }
            }
        }
        return answered && tab.navigationCount == started
    }

    /// Resolves once a script has put something to see into the empty document a web view starts
    /// with, and two frames have passed (or a moment: a hidden page has no frames). A title or a
    /// script alone is nothing to see. The browser's own first contentful paint counts too, for what
    /// the document's tree does not tell (a shadow root).
    static let writtenSource = """
        const isEmpty = () => {
          const root = document.documentElement, body = document.body;
          return !root || !body || !(body.childNodes.length || body.attributes.length || root.attributes.length
            || document.querySelector('head style, head link'));
        };
        if (isEmpty()) {
          await new Promise((done) => {
            const observers = [];
            const finish = () => { for (const one of observers) one.disconnect(); done(); };
            const tree = new MutationObserver(() => { if (!isEmpty()) finish(); });
            observers.push(tree);
            tree.observe(document, { childList: true, subtree: true, attributes: true });
            try {
              const paint = new PerformanceObserver((list) => {
                if (list.getEntriesByName('first-contentful-paint').length) finish();
              });
              observers.push(paint);
              paint.observe({ type: 'paint', buffered: true });
            } catch (e) {}
          });
        }
        await new Promise((done) => {
          requestAnimationFrame(() => requestAnimationFrame(done));
          setTimeout(done, 100);
        });
        return true;
        """

    /// Waits until the empty document of a window a script opened has been written into; false when
    /// it can't be asked, another document takes its place, or the wait is cancelled. The web view is
    /// not held meanwhile: the wait can be as long as the window's life.
    static func isWrittenInto(_ webView: @MainActor () -> WKWebView?) async -> Bool {
        let answer = WrittenAnswer()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                answer.continuation = continuation
                guard !Task.isCancelled, let webView = webView() else { return answer.give(false) }
                webView.callAsyncJavaScript(writtenSource, arguments: [:], in: nil, in: paintWorld) { result in
                    answer.give((try? result.get()) as? Bool == true)
                }
            }
        } onCancel: {
            Task { @MainActor in answer.give(false) }
        }
    }

    /// Whether `tab` has a web view at all (live, or on its way to it).
    public func hasWebView(for tab: Tab) -> Bool {
        existingWebView(for: tab) != nil
    }
}
#endif
