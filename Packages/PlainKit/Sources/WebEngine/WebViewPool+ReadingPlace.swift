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
    /// `isBack` runs once: the page shows its lines at their place in the new width, or did not say so in time.
    /// While the window itself changes size its hold on the line keeps the place, and this does nothing.
    public func keepReadingPlace(of tab: Tab, within wait: Double? = nil, isBack: @escaping @MainActor () -> Void) {
        guard let slot = attachedSlots().first(where: { $0.tab === tab }) else { return isBack() }
        let webView = slot.webView
        guard let url = webView.url, url.scheme == "http" || url.scheme == "https", !webView.isLoading else {
            return isBack()
        }
        let mode = slot.contentMode
        guard !(modeChecks.panesChanging && mode.readsPlace && !mode.placeUnheld && mode.placeChange == modeChecks.changeID) else {
            return isBack()
        }
        // The shell tells the pool of this change too: nothing else holds the page's place meanwhile.
        slot.contentMode.framelessPlaceToken += 1
        slot.contentMode.framelessKeepsPlace = true
        // The first notice of a change can be frameless's own, or the window's before its new size is announced.
        // This one goes on; once announced, the window's takes the place over.
        slot.contentMode.placeUnheld = true
        let token = slot.contentMode.framelessPlaceToken
        let isCurrent = { @MainActor [weak slot] in slot?.contentMode.framelessPlaceToken == token }
        var isOver = false
        let isBack = { @MainActor [weak slot] in
            guard !isOver else { return }
            isOver = true
            if isCurrent() { slot?.contentMode.endFramelessPlace() }
            isBack()
        }
        // A page too busy to answer is left where it is.
        let asked = ContinuousClock.now
        let limit = (wait ?? 0) + FixedChoices.framelessPageWait
        DispatchQueue.main.asyncAfter(deadline: .now() + limit) { isBack() }
        let top = Double(webView.obscuredContentInsets.top / max(webView.scrollView.zoomScale, 0.01))
        webView.callAsyncJavaScript(
            Self.readingPlace, arguments: ["topInset": top], in: nil, in: UserScripts.world
        ) { [weak webView] result in
            guard let webView, isCurrent(), webView.url == url, let answer = (try? result.get()) as? [String: Any],
                  !webView.scrollView.isTracking, !webView.scrollView.isDecelerating else { return isBack() }
            // What is left of it when the page answers, counted on in the page's own time from its answer.
            let left = limit - (ContinuousClock.now - asked) / .seconds(1)
            let putBack = { @MainActor [weak webView] in
                guard let webView, isCurrent() else { return isBack() }
                // The same lines at the same height on screen. The page counts from under what covers its top, and
                // that may have changed too: the Duo's outer screen has no status items over the page beside its column.
                let now = Double(webView.obscuredContentInsets.top / max(webView.scrollView.zoomScale, 0.01))
                var arguments = ContentModeProbe(answer).restoreArguments(top: top)
                arguments["shift"] = top - now
                arguments["time"] = answer["time"]
                arguments["scrolled"] = answer["scrolled"]
                arguments["left"] = left * 1000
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
        await ask(tab, "return plainFieldHasKeys()", within: FixedChoices.framelessFieldWait).map { $0 != 0 }
    }

    /// The page's answer; nil when it takes longer than `limit` seconds. A later one is dropped.
    private func ask(_ tab: Tab, _ question: String, within limit: Double) async -> Double? {
        guard let webView = attachedSlots().first(where: { $0.tab === tab })?.webView else { return nil }
        return await withCheckedContinuation { continuation in
            var waiting: CheckedContinuation<Double?, Never>? = continuation
            let answer: @MainActor (Double?) -> Void = {
                waiting?.resume(returning: $0)
                waiting = nil
            }
            webView.callAsyncJavaScript(question, arguments: [:], in: nil, in: UserScripts.world) {
                answer(((try? $0.get()) as? NSNumber)?.doubleValue)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + limit) { answer(nil) }
        }
    }

    /// Where the reader is, sideways too, and a watch for the reader's next move. `time` names this
    /// question: a newer one (in and straight out again) takes over.
    private static let readingPlace = """
        \(ContentModeScripts.placeSource)
        \(ContentModeScripts.lineSource)
        const kinds = ['touchstart', 'wheel', 'pointerdown', 'keydown'];
        // One keeper: a line held through a fold, or a reload's way back, is let go where it is, and this one goes on.
        for (const other of [globalThis.plainLineHold, globalThis.plainReading, globalThis.plainRestore]) {
          if (other instanceof Object && other.stop instanceof Function) other.stop();
        }
        const reading = { time: performance.now(), width: innerWidth, height: innerHeight, x: scrollX, moved: false };
        const move = () => { reading.moved = true; };
        reading.stop = () => { move(); for (const kind of kinds) removeEventListener(kind, move, { capture: true }); };
        for (const kind of kinds) addEventListener(kind, move, { capture: true, passive: true });
        // The line a fold would hold, or the part of a picture. Zoomed in, the share of the element stands for it.
        try {
          if (Math.abs((visualViewport ? visualViewport.scale : 1) - 1) < 0.01) reading.line = findLine();
        } catch (e) {}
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
        \(ContentModeScripts.lineSource)
        const reading = globalThis.plainReading;
        if (!reading || reading.time !== time) return;
        for (let frame = 0; frame < 12 && !reading.moved && innerWidth === reading.width; frame++) {
          await new Promise((done) => requestAnimationFrame(done));
        }
        if (scrolled && !reading.moved && (innerWidth !== reading.width || innerHeight !== reading.height)) {
          const line = reading.line, top = line ? lineTop(line) : null;
          const y = (top === null ? aim() : scrollY + top - line.top) - shift;
          const place = {
            left: Math.min(reading.x, Math.max(0, scroller.scrollWidth - innerWidth)),
            top: Math.min(Math.max(0, y), Math.max(0, scroller.scrollHeight - innerHeight)), behavior: 'instant'
          };
          if (performance.now() - time < left) scrollTo(place);
        }
        reading.stop();
        await frames();
        """
}
#endif
