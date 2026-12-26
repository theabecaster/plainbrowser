import Foundation

/// The page scripts behind a desktop/mobile switch. They run only when a switch is due (a fold
/// or unfold that changed the wanted mode), in Plain's own content world, never on every page.
nonisolated enum ContentModeScripts {
    /// Asks the page whether a reload would lose anything, which mode its document was really
    /// loaded in (a page from the back-forward cache keeps its own), and where it is scrolled to.
    /// Takes `topInset`: how far below the page's own top edge to look, in CSS pixels. That edge is already
    /// under what the browser's bar covers.
    ///
    /// - Typed input: a text field, text area, select, checkbox or radio whose value differs from
    ///   what the page served, in the document, its open shadow roots or a same-origin frame, or a
    ///   page in `designMode`. Edits this can't compare (an editable area left after typing, a
    ///   closed shadow root, a cross-origin frame) are caught by every frame reporting its first
    ///   `input` event (`UserScripts.subframePressSource`); a cross-origin frame with the focus
    ///   counts as editing.
    /// - The anchor: the element under the top edge of the visible page, by id when it or an
    ///   ancestor has one, else by its child-index path from `body`, with how far into it the
    ///   edge was; plus the scroll fraction as a fallback.
    static let probe = """
        const textTypes = ['', 'text', 'search', 'email', 'url', 'tel', 'password', 'number', 'date',
          'datetime-local', 'month', 'week', 'time'];
        const roots = (doc) => {
          const found = [doc];
          for (const el of doc.querySelectorAll('*')) if (el.shadowRoot) found.push(...roots(el.shadowRoot));
          return found;
        };
        const changedIn = (root) => {
          if (root.designMode === 'on') return true;
          for (const el of root.querySelectorAll('input, textarea, select')) {
            const type = (el.type || '').toLowerCase();
            if (el.tagName === 'SELECT') {
              // With no option marked selected, a single select shows its first one.
              const options = Array.from(el.options);
              const marked = options.some((option) => option.defaultSelected);
              if (el.multiple || marked) {
                if (options.some((option) => option.selected !== option.defaultSelected)) return true;
              } else if (el.selectedIndex > 0) {
                return true;
              }
            } else if (type === 'checkbox' || type === 'radio') {
              if (el.checked !== el.defaultChecked) return true;
            } else if (el.tagName === 'TEXTAREA' || textTypes.includes(type)) {
              if (el.value !== el.defaultValue) return true;
            } else if (type === 'file' && el.files && el.files.length) {
              return true;
            }
          }
          for (const frame of root.querySelectorAll('iframe')) {
            try { if (frame.contentDocument && changed(frame.contentDocument)) return true; } catch (e) {}
          }
          return false;
        };
        const changed = (doc) => roots(doc).some(changedIn);
        const editingIn = (doc) => {
          const el = doc.activeElement;
          if (!el) return false;
          // Focus inside a web component: follow it into an open shadow root; a closed one can't
          // be read, so a focused custom element counts as editing.
          if (el.shadowRoot && el.shadowRoot.activeElement) return editingIn(el.shadowRoot);
          if (el.tagName.includes('-') && !el.shadowRoot) return true;
          if (el.isContentEditable) return true;
          if (el.tagName === 'TEXTAREA') return true;
          if (el.tagName === 'INPUT') {
            return !['button', 'submit', 'reset', 'image', 'hidden', 'checkbox', 'radio', 'range', 'color', 'file']
              .includes((el.type || '').toLowerCase());
          }
          if (el.tagName === 'IFRAME') {
            try { return el.contentDocument ? editingIn(el.contentDocument) : true; } catch (e) { return true; }
          }
          return false;
        };
        \(placeSource)
        return {
          typed: changed(document),
          editing: editingIn(document),
          desktop: navigator.platform === 'MacIntel',
          anchor,
          fraction: range > 0 ? scrollY / range : 0,
          scrolled: scrollY > 0
        };
        """

    /// Where the reader is: the element under the top edge of the visible page (not a sticky or
    /// fixed header), by id when it or an ancestor has one, else by its child-index path from
    /// `body`, with how far into it the edge was; plus the scroll fraction as a fallback. Defines
    /// `anchor`, `scroller` and `range`; takes `topInset`.
    static let placeSource = """
        const edge = Math.max(0, topInset) + 1;
        // The first element under the edge that scrolls with the page: a sticky or fixed header
        // (or anything inside one) stays put, so it can't tell where the reader was.
        const pinned = (node) => {
          for (let n = node; n && n !== document.body && n !== document.documentElement; n = n.parentElement) {
            const position = getComputedStyle(n).position;
            if (position === 'fixed' || position === 'sticky') return true;
          }
          return false;
        };
        // The edge can fall in the gap between two blocks (a margin is the body's): look a little
        // lower for content, and remember how far above it the edge was.
        const content = (node) => node !== document.body && node !== document.documentElement && !pinned(node);
        let el = null;
        for (const dy of [0, 8, 16, 32, 48, 64, 96]) {
          const y = Math.min(edge + dy, innerHeight - 1);
          el = document.elementsFromPoint(innerWidth / 2, y).find(content) || null;
          if (el) break;
        }
        let anchor = null;
        if (el && el !== document.body && el !== document.documentElement) {
          const rect = el.getBoundingClientRect();
          // Negative when the edge is in the gap above the element.
          const into = rect.height > 0 ? Math.min(1, (edge - rect.top) / rect.height) : 0;
          let id = null, path = [], node = el;
          while (node && node !== document.body) {
            if (node.id) { id = node.id; break; }
            const parent = node.parentElement;
            if (!parent) break;
            path.unshift(Array.prototype.indexOf.call(parent.children, node));
            node = parent;
          }
          anchor = { id, path, into, text: (el.textContent || '').trim().slice(0, 40) };
        }
        const scroller = document.scrollingElement || document.documentElement;
        const range = scroller.scrollHeight - innerHeight;
        """

    /// Where the reader is, read when a pane starts to change size (before the fold reflows the
    /// page), so a switch afterwards puts back the place the reader saw, not the reflowed one.
    ///
    /// Then holds the line there through the change (`holdLine`), unless `holds` is false.
    static let place = """
        \(placeSource)
        const answer = { anchor, fraction: range > 0 ? scrollY / range : 0, scrolled: scrollY > 0,
          width: innerWidth, y: Math.round(scrollY) };
        // Never at the cost of the answer.
        try { \(holdLine) } catch (e) {}
        return answer;
        """

    /// A line of text on the page, known by the letter it starts with: `findLine` gives the first whole one below the
    /// page's top edge (or the part of a picture there), `lineTop` where one is now. `holdLine` and
    /// `WebViewPool.keepReadingPlace` keep the same line. `findLine` needs `placeSource`.
    static let lineSource = """
        // Where a letter's line is; null once the letter is gone or not shown.
        const letterTop = (node, offset) => {
          if (!node.isConnected || offset >= node.length) return null;
          const letter = document.createRange();
          letter.setStart(node, offset);
          letter.setEnd(node, offset + 1);
          const rect = letter.getClientRects()[0];
          return rect && rect.height > 0 ? rect.top : null;
        };
        const letterAt = (x, y) => {
          const caret = document.caretRangeFromPoint(x, y);
          const node = caret && caret.startContainer;
          return node && node.nodeType === Node.TEXT_NODE && node.length > 0
            ? { node, offset: Math.min(caret.startOffset, node.length - 1) } : null;
        };
        const findLine = () => {
          // How far down a fixed or sticky header reaches: a line it cuts is not a whole one.
          let covered = 0;
          for (let y = 1; y < innerHeight * 0.4; y += 8) {
            if (pinned(document.elementFromPoint(innerWidth / 2, y))) { covered = y; continue; }
            const under = letterAt(innerWidth / 2, y);
            if (!under || pinned(under.node.parentElement)) continue;
            const top = letterTop(under.node, under.offset);
            if (top === null || top < covered || top > y + 8) continue;
            // The letter the line starts with: the text goes on from it at any width.
            let block = under.node.parentElement;
            while (block.parentElement && getComputedStyle(block).display.startsWith('inline')) block = block.parentElement;
            const box = block.getBoundingClientRect();
            const start = getComputedStyle(block).direction === 'rtl' ? Math.min(box.right, innerWidth) - 2 : Math.max(box.left, 0) + 2;
            const first = letterAt(start, top + 4);
            for (const step of [0, 1]) {
              if (first && block.contains(first.node) && Math.abs((letterTop(first.node, first.offset + step) ?? -99) - top) < 2) {
                return { node: new WeakRef(first.node), offset: first.offset + step, top };
              }
            }
            return { node: new WeakRef(under.node), offset: under.offset, top };
          }
          const box = document.elementsFromPoint(innerWidth / 2, 1).find(content);
          const rect = box && box.getBoundingClientRect();
          return rect && rect.height > 0 ? { node: new WeakRef(box), into: -rect.top / rect.height, top: 0 } : null;
        };
        // Where the line is now; null once it is gone or not shown.
        const lineTop = (line) => {
          const node = line.node.deref();
          if (!node || !node.isConnected) return null;
          if (line.offset !== undefined) return letterTop(node, line.offset);
          const rect = node.getBoundingClientRect();
          return rect.height > 0 ? rect.top + rect.height * line.into : null;
        };
        """

    /// Keeps the line the reader is on at its distance under the bar while the page is laid out for
    /// its new size (docs/decisions.md, "The line stays under the bar through a fold").
    ///
    /// The line is the first whole one below the page's top edge, known by the letter it starts
    /// with; where a picture fills the top of the page, the part of the picture at the edge. The
    /// page scrolls in the frame of the new layout and before each frame after it is drawn, until
    /// 0.25 s after the last resize, so the page draws no frame with the line elsewhere and WebKit's
    /// own later move is answered in the frame it comes in. Never past 1.5 s after the
    /// last new width. A touch, a wheel, a key or the page's own scroll for its new size ends it at once.
    /// Left alone: a page at its top, zoomed in, being typed in, that snaps its own scrolling, or
    /// that will not go where it is put. A change that starts where the last one left the page
    /// keeps the last one's letter, so there and back ends where the reading was.
    static let holdLine = """
        // A page's element of this name would answer here too.
        const last = globalThis.plainLineHold instanceof Object && globalThis.plainLineHold.line ? globalThis.plainLineHold : null;
        if (last) last.stop();
        globalThis.plainLineHold = null;
        const active = document.activeElement;
        const typing = active && (active.isContentEditable || ['INPUT', 'TEXTAREA', 'SELECT', 'IFRAME'].includes(active.tagName));
        const snaps = [document.documentElement, document.body].some((node) => {
          const type = node && getComputedStyle(node).scrollSnapType;
          return type && type !== 'none';
        });
        if (holds && scrollY > 0 && !typing && !snaps && Math.abs((visualViewport ? visualViewport.scale : 1) - 1) < 0.01) {
          \(lineSource)
          const line = last && Math.abs(scrollY - last.leftAt) < 1 && innerWidth === last.width && lineTop(last.line) !== null
            ? last.line : findLine();
          if (line) {
            // Frameless, or a reload, was putting the page back: the window's own change is this one's to answer.
            for (const other of [globalThis.plainReading, globalThis.plainRestore]) {
              if (other instanceof Object && other.stop instanceof Function) other.stop();
            }
            const hold = { line, leftAt: scrollY, width: innerWidth };
            const inputs = ['touchstart', 'wheel', 'pointerdown', 'keydown'];
            let until = 0, limit = 0, wide = innerWidth, drawing = false, stopped = false, moves = 0;
            const put = () => {
              const top = lineTop(line);
              // Gone, or something else keeps moving the page: it is theirs.
              if (top === null || moves > 12) return hold.stop();
              const end = Math.max(0, (document.scrollingElement || document.documentElement).scrollHeight - innerHeight);
              const goal = Math.min(Math.max(0, scrollY + top - line.top), end);
              if (Math.abs(goal - scrollY) >= 1) {
                moves += 1;
                scrollTo({ left: scrollX, top: goal, behavior: 'instant' });
              }
              hold.leftAt = scrollY;
              hold.width = innerWidth;
            };
            const renew = () => {
              const now = performance.now();
              // The hard end: only a width that is still changing (a divider, a window) moves it.
              if (!limit || innerWidth !== wide) { wide = innerWidth; limit = now + 1500; }
              until = Math.min(now + 250, limit);
              moves = 0;
            };
            const draw = () => {
              if (stopped) return;
              // A new width can reach a frame before its resize event; a frame can come late.
              if (innerWidth !== wide) renew();
              if (performance.now() >= limit) return hold.stop();
              put();
              if (!stopped && performance.now() < until) requestAnimationFrame(draw); else hold.stop();
            };
            const resized = () => {
              renew();
              if (performance.now() >= limit) return hold.stop();
              put();
              if (!drawing && !stopped) { drawing = true; requestAnimationFrame(draw); }
            };
            // After the page's own resize listeners: one that scrolled the page knows better.
            const answered = () => { if (Math.abs(scrollY - hold.leftAt) >= 1) hold.stop(); };
            // The new layout can be drawn a frame before the resize event comes, longer while the app
            // is busy with the fold: the observer answers in the frame of the layout itself.
            // A new height alone corrects the line and renews nothing: a page may grow for ever.
            const watch = new ResizeObserver(() => {
              if (innerWidth !== wide) resized(); else if (drawing && performance.now() < limit) put();
            });
            // Long enough for a divider dragged before the page gets its new width.
            const waited = setTimeout(() => { if (!drawing) hold.stop(); }, 10000);
            hold.stop = () => {
              stopped = true;
              clearTimeout(waited);
              watch.disconnect();
              removeEventListener('resize', resized, true);
              removeEventListener('resize', answered);
              for (const type of inputs) removeEventListener(type, hold.stop, { capture: true });
            };
            globalThis.plainLineHold = hold;
            addEventListener('resize', resized, true);
            addEventListener('resize', answered);
            watch.observe(document.documentElement);
            for (const type of inputs) addEventListener(type, hold.stop, { capture: true, passive: true });
          }
        }
        """

    /// Answers two frames on, when WebKit's own move of a reloaded page has run (as `restore` waits).
    static let twoFrames = "await new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done)));"

    /// Where to scroll for the place `placeSource` found: defines `goal` and `frames`; takes `topInset`,
    /// `anchor` and `fraction`.
    static let aimSource = """
        const scroller = document.scrollingElement || document.documentElement;
        const edge = Math.max(0, topInset) + 1;
        const find = () => {
          if (!anchor) return null;
          let node = anchor.id ? document.getElementById(anchor.id) : document.body;
          for (const index of anchor.path) { node = node && node.children[index]; }
          return node && (node.textContent || '').trim().slice(0, 40) === anchor.text ? node : null;
        };
        const aim = () => {
          const node = find();
          if (node) {
            const rect = node.getBoundingClientRect();
            return scrollY + rect.top + rect.height * anchor.into - edge;
          }
          return fraction * Math.max(0, scroller.scrollHeight - innerHeight);
        };
        const goal = () => Math.min(Math.max(0, aim()), Math.max(0, scroller.scrollHeight - innerHeight));
        const frames = () => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done)));
        """

    /// Puts the page back where `probe` found it: the anchor's element under the top edge when
    /// it is still there with the same text, else the same scroll fraction. Takes `topInset`,
    /// `anchor` and `fraction` as `probe` returned them. Waits two frames, so WebKit's own
    /// restore of the reloaded page has run and the result is painted before the picture over
    /// the page fades.
    static let restore = """
        \(aimSource)
        let reader = false;
        const stop = () => { reader = true; };
        // A newer keeper of the place (`holdLine`, `keepReadingPlace`) ends this one.
        globalThis.plainRestore = { stop };
        scrollTo(0, goal());
        await frames();
        // The result is not held for this: WebKit puts the reloaded page back where its history
        // item says (the place the page had in the layout before the switch), and under load that
        // can come after our scroll. A guard keeps watching a while after the return and puts the
        // place back if the page left it, until the reader touches, wheels or types.
        for (const type of ['touchstart', 'wheel', 'pointerdown', 'keydown']) {
          addEventListener(type, stop, { capture: true, passive: true });
        }
        (async () => {
          for (let check = 0; check < 12 && !reader; check++) {
            await frames();
            if (!reader && Math.abs(scrollY - goal()) > 2) scrollTo(0, goal());
          }
          for (const type of ['touchstart', 'wheel', 'pointerdown', 'keydown']) {
            removeEventListener(type, stop, { capture: true });
          }
        })();
        return scrollY;
        """
}
