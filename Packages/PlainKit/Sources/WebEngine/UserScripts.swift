#if canImport(UIKit)
import BrowserCore
import WebKit

/// Scripts the engine adds to every web view, in their own content world so pages can't see or
/// tamper with them.
enum UserScripts {
    static let world = WKContentWorld.world(name: "PlainEngine")

    /// Preconnect on touch (docs/plan.md, "Engine rules" 7). When a finger lands on a link to
    /// another origin, add `<link rel=preconnect>` for it, so DNS, TCP and TLS overlap the ~100 ms
    /// until the tap completes. Once per origin per page; passive listeners never delay scrolling.
    static let preconnectSource = """
        (() => {
          const seen = new Set([location.origin]);
          const onDown = (event) => {
            const link = event.target && event.target.closest ? event.target.closest('a[href]') : null;
            if (!link) return;
            let origin;
            try { origin = new URL(link.href, location.href).origin; } catch (e) { return; }
            if (!origin.startsWith('http') || seen.has(origin)) return;
            seen.add(origin);
            const hint = document.createElement('link');
            hint.rel = 'preconnect';
            hint.href = origin;
            (document.head || document.documentElement).appendChild(hint);
          };
          addEventListener('touchstart', onDown, { passive: true, capture: true });
          addEventListener('pointerdown', onDown, { passive: true, capture: true });
        })();
        """

    static let preconnect = WKUserScript(
        source: preconnectSource, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: world
    )

    /// The launch argument that lets presses a page dispatched itself count, for the UI tests
    /// that show a page can't hide its image items only because presses must be real. Never set
    /// outside a test. A test switch, not a value Plain decides, so it stays beside its one use
    /// rather than in `FixedChoices`.
    static let syntheticPressesArgument = "-PlainSyntheticPresses"

    /// Whether presses a page made itself count (`syntheticPressesArgument`). Off in every real
    /// launch; Release never reads the argument (App Store audit A13).
    static let allowsSyntheticPresses: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains(syntheticPressesArgument)
        #else
        false
        #endif
    }()

    /// The first line of each press listener: a press a page dispatched itself (`isTrusted`
    /// false) is not a finger, so it can't move the pressed element (and hide a real press's image
    /// items) or report an iframe press.
    static func trustCheck(allowsSynthetic: Bool) -> String {
        allowsSynthetic ? "" : "if (!event.isTrusted) return;"
    }

    /// Remembers the element under the last finger down, so the link context menu can tell that a
    /// long press landed on an image (WebKit's public menu callback gives the link URL only). One
    /// passive listener storing a reference; nothing crosses to the app until a menu asks.
    static func pressedElementSource(allowsSynthetic: Bool) -> String {
        """
        (() => {
          addEventListener('pointerdown', (event) => {
            \(trustCheck(allowsSynthetic: allowsSynthetic))
            globalThis.__plainPressed = event.target;
            globalThis.__plainPressedAt = Date.now();
          }, { passive: true, capture: true });
        })();
        """
    }

    /// The two press scripts (`pressedElementSource`, `subframePressSource`), made once per kind.
    static func pressScripts(allowsSynthetic: Bool) -> [WKUserScript] {
        allowsSynthetic ? syntheticPressScripts : trustedPressScripts
    }

    private static let trustedPressScripts = makePressScripts(allowsSynthetic: false)
    private static let syntheticPressScripts = makePressScripts(allowsSynthetic: true)

    private static func makePressScripts(allowsSynthetic: Bool) -> [WKUserScript] {
        [
            WKUserScript(
                source: pressedElementSource(allowsSynthetic: allowsSynthetic), injectionTime: .atDocumentStart,
                forMainFrameOnly: true, in: world
            ),
            WKUserScript(
                source: subframePressSource(allowsSynthetic: allowsSynthetic), injectionTime: .atDocumentStart,
                forMainFrameOnly: false, in: world
            ),
        ]
    }

    /// The name of the message handler `subframePressSource` posts to.
    static let subframePressHandlerName = "plainPress"

    /// The longest image address an iframe sends with a press (`FixedChoices.subframeImageSourceLimit`).
    static let subframeImageSourceLimit = FixedChoices.subframeImageSourceLimit

    /// A press inside an iframe never reaches the main document, so the main document's last press
    /// could be an older one. Each iframe reports its presses (one small message per finger down in
    /// an iframe): the time, and the pressed image's address and enclosing link when the finger is
    /// on one, so the link menu offers Save Image and Copy Image there too. The menu ignores a
    /// main-frame press older than that. Every frame, the main one included, also says once that
    /// someone typed in it, and when a field in it takes or loses the keys.
    static func subframePressSource(allowsSynthetic: Bool) -> String {
        """
        (() => {
          // The first time someone types in this document or frame (a field, an editable area, a
          // shadow root, any origin), once: a fold never reloads typed text away
          // (`WebViewPool+ContentMode`). `input` comes only from the user and editing commands.
          // A page back from the back-forward cache keeps what was typed: it says so again.
          let typed = false;
          const tell = () => {
            try { webkit.messageHandlers.\(subframePressHandlerName).postMessage('typed'); } catch (e) {}
          };
          addEventListener('input', () => { if (!typed) { typed = true; tell(); } }, { passive: true, capture: true });
          addEventListener('pageshow', (e) => { if (e.persisted && typed) tell(); });
          // A field took the keys, or lost them, in any frame: the shell shows the site's address
          // before anything is typed (frameless mode). The keyboard's own notices do not come with a
          // hardware keyboard.
          const takesText = (e) => {
            const el = e.composedPath ? e.composedPath()[0] : e.target;
            if (!el || el.nodeType !== 1) return false;
            if (el.isContentEditable || el.tagName === 'TEXTAREA') return true;
            // A list opens a menu: nothing is typed.
            // An element that keeps its inside to itself (a closed shadow root) is all that shows of a
            // field in it: whatever may have one counts as a field, unless it says it is a plain control.
            // The page's own focus does not (body cannot be told apart, and `tabindex="-1"` is where pages
            // put it themselves: a skip link's target, a heading, a dialog).
            const mayHold = el.tagName.includes('-')
              || /^(ARTICLE|ASIDE|BLOCKQUOTE|DIV|FOOTER|H[1-6]|HEADER|MAIN|NAV|P|SECTION|SPAN)$/.test(el.tagName);
            const isControl = /^(button|link|checkbox|radio|switch|tab|menuitem(checkbox|radio)?|option|treeitem|slider)$/
              .test((el.getAttribute('role') || '').trim().toLowerCase());
            const isPages = !el.tagName.includes('-') && parseInt(el.getAttribute('tabindex'), 10) < 0;
            if (!el.shadowRoot && mayHold && !isControl && !isPages) return true;
            return el.tagName === 'INPUT'
              && !['button', 'submit', 'reset', 'image', 'checkbox', 'radio', 'range', 'color', 'file'].includes(el.type);
          };
          const tellFocus = (word) => (e) => {
            if (!takesText(e)) return;
            try { webkit.messageHandlers.\(subframePressHandlerName).postMessage(word); } catch (err) {}
          };
          addEventListener('focusin', tellFocus('field'), { passive: true, capture: true });
          addEventListener('focusout', tellFocus('noField'), { passive: true, capture: true });
          // Whether a field has the keys now; null where it can't be told (they are in a frame).
          globalThis.plainFieldHasKeys = () => {
            let el = document.activeElement;
            while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
            return el && el.tagName === 'IFRAME' ? null : takesText({ target: el });
          };
          if (window === window.top) return;
          let last = 0;
          addEventListener('pointerdown', (event) => {
            \(trustCheck(allowsSynthetic: allowsSynthetic))
            // At most one message per 100 ms, so a page can't flood the app.
            const now = Date.now();
            if (now - last < 100) return;
            last = now;
            const target = event.target;
            const image = target && target.closest ? target.closest('img') : null;
            const press = { at: now };
            const src = image ? (image.currentSrc || image.src) : '';
            // A huge inline (`data:`) picture is not sent with every press.
            if (src && src.length <= \(subframeImageSourceLimit)) {
              const link = image.closest('a[href]');
              press.src = src;
              press.href = link ? link.href : null;
            }
            try { webkit.messageHandlers.\(subframePressHandlerName).postMessage(press); } catch (e) {}
          }, { passive: true, capture: true });
        })();
        """
    }

    /// Asked when a link menu opens: when the last press here was, and the pressed image's
    /// address and its enclosing link when the press was on one.
    static let pressedImageQuery = """
        // A press in an iframe never reaches this document, so an old press here is not this
        // menu's: only one from the last two seconds (a long press takes about half of one).
        if (!globalThis.__plainPressedAt || Date.now() - globalThis.__plainPressedAt > 2000) return null;
        const at = globalThis.__plainPressedAt;
        const target = globalThis.__plainPressed;
        const image = target && target.closest ? target.closest('img') : null;
        if (!image || !image.isConnected) return { src: null, href: null, at };
        const link = image.closest('a[href]');
        return { src: image.currentSrc || image.src, href: link ? link.href : null, at };
        """

    /// The name of the message handler `mediaSource` posts to.
    static let mediaHandlerName = "plainMedia"

    /// Reports whether media plays, whether any of it can be heard (not muted, volume above
    /// zero: a muted autoplay video is not), and whether a video is in picture in picture, per
    /// frame, only when one changes. Media events don't bubble, so the listeners capture at the
    /// window. Each frame posts with its own id; the app combines the frames.
    static let mediaSource = """
        (() => {
          const id = Math.random().toString(36).slice(2);
          const playing = new Set();
          let pip = null;
          let sent = 'false,false,false';
          const heard = (el) => !el.muted && el.volume > 0;
          const post = () => {
            const audible = [...playing].some(heard);
            const state = { id, playing: playing.size > 0, audible, pip: pip !== null };
            const key = state.playing + ',' + audible + ',' + state.pip;
            if (key === sent) return;
            sent = key;
            try { webkit.messageHandlers.\(mediaHandlerName).postMessage(state); } catch (e) {}
          };
          const isMedia = (target) => target instanceof HTMLMediaElement;
          addEventListener('playing', (e) => { if (isMedia(e.target)) { playing.add(e.target); post(); } }, true);
          addEventListener('volumechange', (e) => { if (isMedia(e.target)) post(); }, true);
          for (const type of ['pause', 'ended', 'emptied', 'abort', 'error']) {
            addEventListener(type, (e) => { if (isMedia(e.target)) { playing.delete(e.target); post(); } }, true);
          }
          addEventListener('enterpictureinpicture', (e) => { pip = e.target; post(); }, true);
          addEventListener('leavepictureinpicture', (e) => { if (pip === e.target) pip = null; post(); }, true);
          addEventListener('webkitpresentationmodechanged', (e) => {
            const target = e.target;
            if (target.webkitPresentationMode === 'picture-in-picture') pip = target;
            else if (pip === target) pip = null;
            post();
          }, true);
          addEventListener('pagehide', () => { playing.clear(); pip = null; post(); });
        })();
        """

    static let media = WKUserScript(
        source: mediaSource, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world
    )

    /// The name of the message handler `blockedLoadsSource` posts to.
    static let blockedLoadsHandlerName = "plainBlockedLoads"

    /// The Privacy Report's eyes (docs/decisions.md, "Privacy Report"): the subresource loads of
    /// the main document that failed, with the address WebKit was asked for and the load's kind
    /// in WebKit's rule names. A load a content rule blocks fires a trusted `error` on its
    /// element (measured); the app then judges which of them a rule blocked for certain
    /// (`TrackerJudging`). One capture listener and nothing else: no work while loads succeed,
    /// no wrapped `fetch` or `XMLHttpRequest` a page could notice or break on. Each address once
    /// per document, at most `blockedLoadsPerPage`, sent together `blockedLoadBatchDelay` after
    /// the first. A load the page's own Content Security Policy refused (its origin got a
    /// `securitypolicyviolation`) is left out: Plain didn't block it. A page back from the
    /// back-forward cache says so (a trusted `pageshow`), and the app shows the count it kept for
    /// that page (`Slot.restoreTrackers`): nothing is reported or recorded again.
    static let blockedLoadsSource = """
        (() => {
          const kinds = { IMG: 'image', INPUT: 'image', SCRIPT: 'script', VIDEO: 'media', AUDIO: 'media', SOURCE: 'media', TRACK: 'media' };
          const refused = new Set();
          const seen = new Set();
          let queued = [];
          let timer = 0;
          // When this document was last shown: its load, or its trusted return from the cache.
          let shownAt = performance.timeOrigin;
          const post = (report) => {
            try { webkit.messageHandlers.\(blockedLoadsHandlerName).postMessage(report); } catch (e) {}
          };
          const origin = (url) => { try { return new URL(url).origin; } catch (e) { return null; } };
          addEventListener('securitypolicyviolation', (event) => {
            if (!event.isTrusted || !/^https?:/i.test(event.blockedURI || '')) return;
            const refusedOrigin = origin(event.blockedURI);
            if (refusedOrigin) refused.add(refusedOrigin);
          }, true);
          const flush = () => {
            timer = 0;
            const loads = queued.filter((load) => !refused.has(origin(load[0])));
            queued = [];
            if (!loads.length) return;
            // The document's start, so the app can tell this page's reports from a page before it.
            post({ origin: shownAt, loads });
          };
          addEventListener('error', (event) => {
            if (!event.isTrusted) return;
            const element = event.target;
            if (!(element instanceof Element)) return;
            const tag = element.tagName;
            let type = kinds[tag];
            let url;
            if (tag === 'LINK') {
              if (!/(^|\\s)stylesheet(\\s|$)/i.test(element.rel || '')) return;
              type = 'style-sheet';
              url = element.href;
            } else if (tag === 'IMG' || tag === 'VIDEO' || tag === 'AUDIO') {
              // The address chosen from srcset or the sources, not the src attribute.
              url = element.currentSrc;
            } else if (tag === 'INPUT') {
              if (element.type !== 'image') return;
              url = element.src;
            } else if (type) {
              url = element.src;
            } else {
              return;
            }
            if (typeof url !== 'string' || !/^https?:/i.test(url) || url.length > \(FixedChoices.blockedLoadAddressLimit)) return;
            if (seen.has(url) || seen.size >= \(FixedChoices.blockedLoadsPerPage)) return;
            seen.add(url);
            queued.push([url, type]);
            if (!timer) timer = setTimeout(flush, \(Int(FixedChoices.blockedLoadBatchDelay / .milliseconds(1))));
          }, true);
          addEventListener('pagehide', () => { if (timer) { clearTimeout(timer); flush(); } });
          // Back from the back-forward cache: the app shows the count it kept for this page.
          addEventListener('pageshow', (event) => {
            if (!event.isTrusted || !event.persisted) return;
            shownAt = performance.timeOrigin + performance.now();
            post({ origin: shownAt, restored: true });
          });
        })();
        """

    static let blockedLoads = WKUserScript(
        source: blockedLoadsSource, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: world
    )

    /// Reads a `blob:` URL from inside the page that made it and returns it as base64. The fallback
    /// for blob downloads WebKit could not turn into a `WKDownload`.
    static let readBlobSource = """
        const response = await fetch(url);
        const blob = await response.blob();
        const dataURL = await new Promise((resolve, reject) => {
          const reader = new FileReader();
          reader.onload = () => resolve(reader.result);
          reader.onerror = () => reject(reader.error);
          reader.readAsDataURL(blob);
        });
        return { type: blob.type, data: dataURL.slice(dataURL.indexOf(',') + 1) };
        """
}
#endif
