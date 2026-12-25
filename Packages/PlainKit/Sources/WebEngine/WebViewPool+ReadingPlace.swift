#if canImport(UIKit)
import BrowserCore
import Foundation
import WebKit

extension WebViewPool {
    /// Keeps the lines being read in place over a change of the page's width that Plain makes by
    /// itself (the bar's column or the sidebar going away). Call it right before the change: the
    /// question is on its way before the web view has its new size, so the page answers from the
    /// layout the reader saw, and the answer puts it back once in the new one. A touch, a wheel or a
    /// key from the question on is the reader's own, and the place is then theirs.
    ///
    /// `within`: how long the new width may take, in seconds, where it does not come at once.
    /// `isBack` runs once: the page shows its lines at their place in the new width, or cannot say.
    public func keepReadingPlace(of tab: Tab, within wait: Double? = nil, isBack: @escaping @MainActor () -> Void) {
        guard let slot = attachedSlots().first(where: { $0.tab === tab }) else { return isBack() }
        let webView = slot.webView
        guard let url = webView.url, url.scheme == "http" || url.scheme == "https", !webView.isLoading else {
            return isBack()
        }
        let top = Double(webView.obscuredContentInsets.top / max(webView.scrollView.zoomScale, 0.01))
        webView.callAsyncJavaScript(
            Self.readingPlace, arguments: ["topInset": top], in: nil, in: UserScripts.world
        ) { [weak webView] result in
            guard let webView, webView.url == url, let answer = (try? result.get()) as? [String: Any],
                  !webView.scrollView.isTracking, !webView.scrollView.isDecelerating else { return isBack() }
            let putBack = { @MainActor [weak webView] in
                guard let webView else { return isBack() }
                // The same lines at the same height on screen. The page counts from under what covers its top, and
                // that may have changed too: the Duo's outer screen has no status items over the page beside its column.
                let now = Double(webView.obscuredContentInsets.top / max(webView.scrollView.zoomScale, 0.01))
                var arguments = ContentModeProbe(answer).restoreArguments(top: top + (top - now))
                arguments["time"] = answer["time"]
                arguments["scrolled"] = answer["scrolled"]
                webView.callAsyncJavaScript(Self.readingPlaceBack, arguments: arguments, in: nil, in: UserScripts.world) { _ in isBack() }
            }
            guard let wait else { return putBack() }
            webView.callAsyncJavaScript(Self.newWidth, arguments: ["time": answer["time"] ?? 0, "wait": wait * 1000], in: nil, in: UserScripts.world) {
                // No column came: the page is where the reader has it by now.
                (try? $0.get()) as? Bool == true ? putBack() : isBack()
            }
        }
    }

    /// Whether a field of the page has the keys now. Nil: it did not say in time, or cannot (they are in a frame).
    public func fieldHasKeys(in tab: Tab) async -> Bool? {
        await ask(tab, "return plainFieldHasKeys()", within: FixedChoices.framelessFieldWait)
    }

    /// Whether a control of Plain's may stand over `rect` of the page (in its scroll view's coordinates): nothing
    /// to tap, type in or play is there, nor anything the page itself holds in place. Nil: it did not say in time.
    public func isFree(_ rect: CGRect, in tab: Tab) async -> Bool? {
        guard let zoom = scrollView(for: tab)?.zoomScale, zoom > 0 else { return nil }
        return await ask(tab, Self.placeIsFree, [
            "left": rect.minX / zoom, "top": rect.minY / zoom, "right": rect.maxX / zoom, "bottom": rect.maxY / zoom,
        ], within: FixedChoices.framelessPlaceWait)
    }

    /// The page's yes or no; nil when it takes longer than `limit` seconds. A later answer is dropped.
    private func ask(_ tab: Tab, _ question: String, _ arguments: [String: Any] = [:], within limit: Double) async -> Bool? {
        guard let webView = attachedSlots().first(where: { $0.tab === tab })?.webView else { return nil }
        return await withCheckedContinuation { continuation in
            var waiting: CheckedContinuation<Bool?, Never>? = continuation
            let answer: @MainActor (Bool?) -> Void = {
                waiting?.resume(returning: $0)
                waiting = nil
            }
            webView.callAsyncJavaScript(question, arguments: arguments, in: nil, in: UserScripts.world) {
                answer((try? $0.get()) as? Bool)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + limit) { answer(nil) }
        }
    }

    /// Looks at nine points, corners and middles, and at everything each one lies in, out of shadow trees too.
    /// `elementFromPoint` counts from the layout viewport, which a zoomed page moves about in.
    private static let placeIsFree = """
        const view = window.visualViewport;
        const x0 = view ? view.pageLeft - view.offsetLeft : scrollX, y0 = view ? view.pageTop - view.offsetTop : scrollY;
        const needed = 'a[href],button,input,select,textarea,label,summary,video,audio,iframe,embed,object,[onclick],'
          + '[role=button],[role=link],[role=checkbox],[role=radio],[role=switch],[role=tab],[role=menuitem],[role=slider],[role=textbox]';
        const seen = new Set();
        for (const x of [left + 1, (left + right) / 2, right - 1]) {
          for (const y of [top + 1, (top + bottom) / 2, bottom - 1]) {
            let hit = document.elementFromPoint(x - x0, y - y0);
            while (hit && hit.shadowRoot) {
              const inner = hit.shadowRoot.elementFromPoint(x - x0, y - y0);
              if (!inner || inner === hit) break;
              hit = inner;
            }
            for (let el = hit; el && !seen.has(el); el = el.parentElement || (el.getRootNode() || {}).host) {
              seen.add(el);
              if (el === document.documentElement || el === document.body) continue;
              if (el.matches(needed) || el.isContentEditable) return false;
              if (['fixed', 'sticky'].includes(getComputedStyle(el).position)) return false;
            }
          }
        }
        return true;
        """

    /// Where the reader is, sideways too, and a watch for the reader's next move. `time` names this
    /// question: a newer one (in and straight out again) takes over.
    private static let readingPlace = """
        \(ContentModeScripts.placeSource)
        const kinds = ['touchstart', 'wheel', 'pointerdown', 'keydown'];
        globalThis.plainReading?.stop();
        const reading = { time: performance.now(), width: innerWidth, height: innerHeight, x: scrollX, moved: false };
        const move = () => { reading.moved = true; };
        reading.stop = () => { move(); for (const kind of kinds) removeEventListener(kind, move, { capture: true }); };
        for (const kind of kinds) addEventListener(kind, move, { capture: true, passive: true });
        globalThis.plainReading = reading;
        return { anchor, fraction: range > 0 ? scrollY / range : 0, scrolled: scrollY > 0, time: reading.time };
        """

    /// Whether the page got a new width, as soon as it has it or after `wait` milliseconds.
    private static let newWidth = """
        const reading = globalThis.plainReading;
        while (reading && reading.time === time && !reading.moved && innerWidth === reading.width && performance.now() - time < wait) {
          await new Promise((done) => requestAnimationFrame(done));
        }
        if (!reading || reading.time !== time) return false;
        if (innerWidth === reading.width) reading.stop();
        return innerWidth !== reading.width;
        """

    /// Puts it back with one scroll, as soon as the page has its new width (a page of a fixed width only
    /// changes its height).
    private static let readingPlaceBack = """
        \(ContentModeScripts.aimSource)
        const reading = globalThis.plainReading;
        if (!reading || reading.time !== time) return;
        for (let frame = 0; frame < 12 && !reading.moved && innerWidth === reading.width; frame++) {
          await new Promise((done) => requestAnimationFrame(done));
        }
        if (scrolled && !reading.moved && (innerWidth !== reading.width || innerHeight !== reading.height)) {
          scrollTo(Math.min(reading.x, Math.max(0, scroller.scrollWidth - innerWidth)), goal());
        }
        reading.stop();
        await frames();
        """
}
#endif
