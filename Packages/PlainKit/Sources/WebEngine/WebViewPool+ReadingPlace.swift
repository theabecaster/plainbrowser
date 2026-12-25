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
    /// `isBack` runs once: the page shows its lines at their place in the new width, or cannot say.
    public func keepReadingPlace(of tab: Tab, isBack: @escaping @MainActor () -> Void) {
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
            // The same lines at the same height on screen, whatever covers the page's top then.
            var arguments = ContentModeProbe(answer).restoreArguments(top: top)
            arguments["time"] = answer["time"]
            arguments["scrolled"] = answer["scrolled"]
            webView.callAsyncJavaScript(Self.readingPlaceBack, arguments: arguments, in: nil, in: UserScripts.world) { _ in isBack() }
        }
    }

    /// Whether a field of the page has the keys now. Nil: it did not say in time, or cannot (they are in a frame).
    public func fieldHasKeys(in tab: Tab) async -> Bool? {
        guard let webView = attachedSlots().first(where: { $0.tab === tab })?.webView else { return nil }
        return await withCheckedContinuation { continuation in
            var waiting: CheckedContinuation<Bool?, Never>? = continuation
            let answer: @MainActor (Bool?) -> Void = {
                waiting?.resume(returning: $0)
                waiting = nil
            }
            webView.callAsyncJavaScript("return plainFieldHasKeys()", arguments: [:], in: nil, in: UserScripts.world) {
                answer((try? $0.get()) as? Bool)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + FixedChoices.framelessFieldWait) { answer(nil) }
        }
    }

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
