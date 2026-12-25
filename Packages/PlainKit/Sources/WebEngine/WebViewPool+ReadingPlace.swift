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
        await ask(tab, "return plainFieldHasKeys()", within: FixedChoices.framelessFieldWait).map { $0 != 0 }
    }

    /// How far a control of Plain's at `rect` goes up to stand clear of what the page holds in place at the bottom of
    /// the screen: a bar, a chat's bubble, a banner. What scrolls with the page does not count. 0 where nothing is
    /// there, or the page did not say in time; nil where the control would be above the screen's middle.
    /// `rect` and `screen` are in the page's scroll view.
    public func lift(of rect: CGRect, over screen: CGRect, gap: CGFloat, in tab: Tab) async -> CGFloat? {
        // Two zooms: the fingers', and the site's own size, which the page counts its pixels by.
        guard let webView = attachedSlots().first(where: { $0.tab === tab })?.webView else { return 0 }
        let zoom = webView.scrollView.zoomScale * webView.pageZoom
        guard zoom > 0 else { return 0 }
        let answer = await ask(tab, Self.liftOverHeld, [
            "left": rect.minX / zoom, "top": rect.minY / zoom, "right": rect.maxX / zoom, "bottom": rect.maxY / zoom,
            "middle": screen.midY / zoom, "most": screen.height / zoom * FixedChoices.framelessPageShare, "gap": gap / zoom,
        ], within: FixedChoices.framelessPlaceWait)
        guard let answer else { return 0 }
        return answer < 0 ? nil : (answer * zoom).rounded(.up)
    }

    /// The page's answer; nil when it takes longer than `limit` seconds. A later one is dropped.
    private func ask(_ tab: Tab, _ question: String, _ arguments: [String: Any] = [:], within limit: Double) async -> Double? {
        guard let webView = attachedSlots().first(where: { $0.tab === tab })?.webView else { return nil }
        return await withCheckedContinuation { continuation in
            var waiting: CheckedContinuation<Double?, Never>? = continuation
            let answer: @MainActor (Double?) -> Void = {
                waiting?.resume(returning: $0)
                waiting = nil
            }
            webView.callAsyncJavaScript(question, arguments: arguments, in: nil, in: UserScripts.world) {
                answer(((try? $0.get()) as? NSNumber)?.doubleValue)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + limit) { answer(nil) }
        }
    }

    /// Looks at the points of the control's place, the gap round it included, and at what each one lies in, out of
    /// shadow trees too, and goes up until nothing there is held in place.
    /// `elementFromPoint` counts from the layout viewport, which a zoomed page moves about in: so does the root's
    /// rectangle. `visualViewport`'s offset is wrong at a page size other than the site's own.
    private static let liftOverHeld = """
        const root = document.documentElement.getBoundingClientRect(), x0 = -root.left, y0 = -root.top;
        // Held at the bottom now: a sticky element elsewhere scrolls with the page.
        const isHeld = (el, style) => {
          if (style.position === 'fixed') return true;
          return style.position === 'sticky' && style.bottom !== 'auto'
            && Math.abs(el.getBoundingClientRect().bottom - (innerHeight - parseFloat(style.bottom))) < 2;
        };
        // The top of what is held where `hit` was found; null where the page only scrolls by. Once for each element.
        const tops = new Map();
        const topOf = (hit) => {
          let found = null, solid = hit;
          for (let el = hit; el; el = el.parentElement || (el.getRootNode() || {}).host) {
            if (el === document.documentElement || el === document.body) break;
            const style = getComputedStyle(el);
            // A frame round the screen that lets touches through: what is in it counts.
            if (style.pointerEvents !== 'none') solid = el;
            if (!isHeld(el, style) || style.opacity === '0') continue;
            const box = solid.getBoundingClientRect();
            if (box.height < most) found = found === null ? box.top : Math.min(found, box.top);
          }
          // A part of it that reaches out over its top.
          const own = found === null ? null : hit.getBoundingClientRect();
          return own && own.height < most ? Math.min(found, own.top) : found;
        };
        const hitAt = (x, y) => {
          let hit = document.elementFromPoint(x, y);
          while (hit && hit.shadowRoot) {
            const inner = hit.shadowRoot.elementFromPoint(x, y);
            if (!inner || inner === hit) break;
            hit = inner;
          }
          return hit;
        };
        let lift = 0;
        // Bars may stand on bars.
        for (let step = 0; step < 6; step++) {
          let held = null, isSeen = false;
          // A row every 2 px, and in turn a column every 8: neither a thin strip nor a narrow button fits between.
          for (let y = top - gap + 0.5, row = 0; y < bottom + gap; y += 2, row++) {
            for (let x = left - gap + 0.5 + row % 4 * 8; x < right + gap; x += 32) {
              const hit = hitAt(x - x0, y - lift - y0);
              if (!hit) continue;
              isSeen = true;
              if (!tops.has(hit)) tops.set(hit, topOf(hit));
              const found = tops.get(hit);
              if (found !== null) held = held === null ? found : Math.min(held, found);
            }
          }
          // No point of it had an answer: it is not known to be free.
          if (!isSeen) return lift || null;
          if (held === null) return lift;
          lift = Math.max(lift + 1, bottom - y0 - held + gap);
          if (top - lift < middle) return -1;
        }
        return -1;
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
