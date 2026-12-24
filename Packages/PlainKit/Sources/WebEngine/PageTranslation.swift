#if canImport(UIKit)
import BrowserCore
import Foundation
import WebKit

/// What translation is doing on a tab's page (`Tab.translation`). The page menu offers "Translate
/// Page" on `.original` (when the page is in a language the user doesn't read) and "Show Original"
/// otherwise (docs/state-rules.md, section 4).
public enum TranslationState: Sendable, Equatable {
    /// As the site wrote it.
    case original
    /// Asked for; the first translated text is on its way (a language may be downloading).
    case translating
    /// Translated text is on screen, and text the page adds is translated as it arrives.
    case translated
}

/// The translation engine, provided by the shell (Apple's Translation framework on the device).
/// The engine finds the text and puts translations back; it never sees the framework.
public protocol PageTranslator: AnyObject {
    /// The language to translate a page in `language` into, or nil when the user reads it or the
    /// device can't translate it. Called once per page, off the critical path of the load.
    func target(for language: Locale.Language) async -> Locale.Language?
    /// Makes the pair ready, which may show the system's download sheet. False when the user
    /// declined or the download failed.
    func prepare(from source: Locale.Language, to target: Locale.Language) async -> Bool
    /// Translates `texts` in order. Throws when the pair can't be used (the page goes back to
    /// its original text).
    func translate(_ texts: [String], from source: Locale.Language, to target: Locale.Language) async throws -> [String]
    /// Translates `units` in order. A unit is one block's sentence split in runs, one per text
    /// node or attribute (`["Read ", "the guide", " first."]` for a link mid-sentence); the answer
    /// has the same shape, each run's translation where the run was, so the sentence is
    /// translated with its context and each part goes back to its own node. Throws like
    /// `translate(_:from:to:)`.
    func translate(units: [[String]], from source: Locale.Language, to target: Locale.Language) async throws -> [[String]]
}

extension PageTranslator {
    /// Without context: each run that has letters is translated alone, in one batch; the others
    /// (spaces, punctuation) come back as they were.
    public func translate(units: [[String]], from source: Locale.Language, to target: Locale.Language) async throws -> [[String]] {
        try await PageTranslationRuns.eachRunAlone(units) { try await translate($0, from: source, to: target) }
    }
}

/// How runs become requests and come back, shared by every `PageTranslator`.
public enum PageTranslationRuns {
    /// Whether a run is words to translate (a letter in any script), not spacing or punctuation.
    public nonisolated static func hasLetters(_ run: String) -> Bool {
        run.unicodeScalars.contains { $0.properties.isAlphabetic }
    }

    /// The scheme of the marks on a block's runs (`attributed(_:)`).
    nonisolated static let runScheme = "x-plain-run"

    /// A block's runs as one `AttributedString` for a translator that keeps formatting: each run
    /// is marked with its index, as a link to `x-plain-run:<index>` (an attribute translation
    /// keeps on the words it marks).
    public nonisolated static func attributed(_ runs: [String]) -> AttributedString {
        var text = AttributedString()
        for (index, run) in runs.enumerated() {
            var piece = AttributedString(run)
            piece.link = URL(string: "\(runScheme):\(index)")
            text += piece
        }
        return text
    }

    /// The translated text of each marked run of `text`, with the translation's own spacing.
    /// Text outside every mark joins the run before it (the first, at the start). Nil, so the
    /// caller translates the block run by run, when a run of `source` that had words came back
    /// with none, or when the translation moved the runs: the nodes stay in the page's order, so
    /// "le livre de Jean" as "Jean's book" can't go back in place.
    public nonisolated static func runs(of text: AttributedString, source: [String]) -> [String]? {
        var parts = [String](repeating: "", count: source.count)
        guard !parts.isEmpty else { return nil }
        var last = 0
        for run in text.runs {
            if let url = run.link, url.scheme == runScheme,
               let index = Int(url.absoluteString.dropFirst(runScheme.count + 1)), parts.indices.contains(index) {
                // Out of order, or a run that comes back in two places.
                if index < last || (index != last && !parts[index].isEmpty) { return nil }
                last = index
            }
            parts[last] += String(text[run.range].characters)
        }
        for (part, original) in zip(parts, source) where hasLetters(original) && !hasLetters(part) {
            return nil
        }
        return parts
    }

    /// `units` with every run that has letters translated alone by one call of `translate`, with
    /// the run's own leading and trailing spaces around it (so the words of a block keep their
    /// spacing); the rest unchanged.
    public static func eachRunAlone(
        _ units: [[String]], _ translate: ([String]) async throws -> [String]
    ) async throws -> [[String]] {
        var texts: [String] = []
        for unit in units {
            for run in unit where hasLetters(run) { texts.append(run.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
        let translated = texts.isEmpty ? [] : try await translate(texts)
        guard translated.count == texts.count else { throw CancellationError() }
        var next = 0
        return units.map { unit in
            unit.map { run in
                guard hasLetters(run) else { return run }
                defer { next += 1 }
                let lead = String(run.prefix { $0.isWhitespace })
                let trail = String(run.reversed().prefix { $0.isWhitespace })
                return lead + translated[next].trimmingCharacters(in: .whitespacesAndNewlines) + trail
            }
        }
    }
}

/// Translate Page (docs/research/translate.md): the page's own text nodes are translated in place,
/// on the device, and put back exactly as they were by Show Original.
///
/// Two scripts, both in their own content world (the page can't see or undo them):
/// - **Language check** (every page, main frame, at document end): reports `<html lang>` and a
///   sample of the visible text (`FixedChoices.translateSampleLength`), once. The app recognizes
///   the language off the main thread (`PageLanguage`).
/// - **Translator** (only on a page the user translates, injected then): collects the page's text
///   nodes, skipping code, form fields, `translate="no"` and `.notranslate`, and the words people
///   read in attributes (`placeholder`, `title`, `alt`, `aria-label`, a button input's `value`).
///   It walks into open shadow roots and same-origin frames (each frame again after it loads); a
///   cross-origin frame can't be reached. The text nodes of one block, across its links and
///   inline styles, go as one unit with a run per node, so a sentence is translated whole and
///   each part returns to its own node (`PageTranslator.translate(units:from:to:)`). Text near
///   the screen goes first, in batches (`FixedChoices.translateBatchCharacters`); the rest is
///   translated as it scrolls near (an `IntersectionObserver`), so a long page costs only what is
///   read. Each translation is written to the same text node's `nodeValue` (or the same
///   attribute), never as new nodes or HTML, so layout, links, styles and frameworks that hold
///   those nodes (React, Vue) keep working. A `MutationObserver` (throttled to
///   `FixedChoices.translateMutationDelay`) translates text and attributes the page adds or
///   changes; its own writes are recognized and skipped. Show Original writes every original
///   back where the page has not changed it since.
///
/// The reader runs the same translator in its own web view, over the tab's translation
/// (`WebViewPool.setReader(_:for:)`).
enum PageTranslation {
    static let world = WKContentWorld.world(name: "PlainTranslate")
    /// The one message handler, with replies (the translator awaits each batch).
    static let handlerName = "plainTranslate"

    static let languageScript = WKUserScript(
        source: languageSource(readsCodes: true), injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world
    )
    /// A private tab's: no package codes are read from its page at all (tracking-codes §7.4).
    static let privateLanguageScript = WKUserScript(
        source: languageSource(readsCodes: false), injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world
    )

    static func languageSource(readsCodes: Bool) -> String { """
        (() => {
          if (window !== window.top || !/^https?:$/.test(location.protocol)) return;
          const h = globalThis.webkit && webkit.messageHandlers && webkit.messageHandlers.\(handlerName);
          if (!h) return;
          const SKIP = /^(SCRIPT|STYLE|NOSCRIPT|TEMPLATE|CODE|PRE|TEXTAREA|SVG|MATH)$/;
          const sample = () => {
            const root = document.body || document.documentElement;
            if (!root) return '';
            const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, { acceptNode: (n) =>
              n.parentElement && SKIP.test(n.parentElement.tagName) ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT });
            let text = '';
            while (text.length < \(FixedChoices.translateSampleLength) && walker.nextNode()) {
              const t = walker.currentNode.nodeValue.trim();
              if (t.length > 1) text += t + ' ';
            }
            return text.slice(0, \(FixedChoices.translateSampleLength));
          };
          // Text that may hold a package tracking code (six digits, spaced or not): a few short
          // pieces, read by the app for the page menu's Save Package (tracking-codes §7.4). Never
          // in a private tab, whose script has none of this.
          const codes = () => {
            if (!\(readsCodes)) return '';
            const root = document.body;
            if (!root) return '';
            const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, { acceptNode: (n) =>
              n.parentElement && SKIP.test(n.parentElement.tagName) ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT });
            const found = [];
            let read = 0;
            while (found.length < \(FixedChoices.packagePagePieces) && read < \(FixedChoices.packagePageReadLength) && walker.nextNode()) {
              const t = walker.currentNode.nodeValue;
              read += t.length;
              if ((t.match(/[0-9]/g) || []).length >= 6) found.push(t.trim().slice(0, 300));
            }
            return found.join('\\n');
          };
          const report = (text) => h.postMessage({ type: 'language', lang: document.documentElement.lang || '', sample: text, codes: codes() }).catch(() => {});
          // A page shown again from the back-forward cache commits as a new page: its translation
          // (if any) is undone and its language reported again.
          addEventListener('pageshow', (event) => {
            if (!event.persisted) return;
            if (globalThis.__plainTranslate) globalThis.__plainTranslate.restore();
            report(sample());
          });
          const first = sample();
          // A page that builds its text with script has little at document end: wait for load.
          if (first.length >= \(FixedChoices.translateSampleLength / 4) || document.readyState === 'complete') report(first);
          else addEventListener('load', () => report(sample()), { once: true });
        })();
        """
    }

    /// The events the reader's world sends around its copy of the page: the original text goes
    /// in place for the copy, then the translation comes back (ReaderExtractor names them too;
    /// Reader doesn't import WebEngine).
    static let originalEvent = "plain-translate-original"
    static let translatedEvent = "plain-translate-translated"

    /// Starts translating the page (the translator is injected first, once per document).
    static let startSource = "globalThis.__plainTranslate.start();"
    /// Puts the original text back and stops watching the page.
    static let restoreSource = "globalThis.__plainTranslate && globalThis.__plainTranslate.restore();"

    static let translatorSource = """
        (() => {
          if (globalThis.__plainTranslate) return;
          const h = webkit.messageHandlers.\(handlerName);
          // Never translated: code, scripts, form fields' text, media, frames' own elements (a
          // same-origin frame's document is walked on its own).
          const SKIP = new Set(['SCRIPT','STYLE','NOSCRIPT','TEMPLATE','CODE','PRE','KBD','SAMP','VAR','TEXTAREA',
            'INPUT','SELECT','OPTION','SVG','MATH','CANVAS','IFRAME','FRAME','OBJECT','EMBED','VIDEO','AUDIO']);
          // Inline elements: their text is part of the sentence around them (a link, a bold word).
          const INLINE = new Set(['A','ABBR','ACRONYM','B','BDI','BDO','BIG','CITE','DATA','DEL','DFN','EM','FONT',
            'I','INS','LABEL','MARK','Q','S','SMALL','SPAN','STRIKE','STRONG','SUB','SUP','TIME','TT','U']);
          // Words people read that live in attributes: hints, tooltips, image descriptions, the
          // names VoiceOver speaks, and a button input's label (its `value`).
          const ATTRIBUTES = ['placeholder', 'title', 'alt', 'aria-label'];
          const BUTTON_INPUTS = new Set(['button', 'submit', 'reset']);
          const OBSERVE = { childList: true, characterData: true, subtree: true, attributes: true,
            attributeFilter: [...ATTRIBUTES, 'value'] };
          const BATCH_CHARS = \(FixedChoices.translateBatchCharacters);
          const BATCH_COUNT = \(FixedChoices.translateBatchCount);
          const IN_FLIGHT = \(FixedChoices.translateBatchesInFlight);
          const MUTATION_DELAY = \(FixedChoices.translateMutationDelay);
          const LETTER = /\\p{L}/u;
          // Translations by original text (a unit's runs), for this document: a repeated label or
          // a second Translate after Show Original costs nothing.
          const cache = new Map();
          let active = false, reported = false, failed = false, firstCheck = false;
          // Each start is a new run; answers from an earlier run are dropped.
          let run = 0;
          // A target is a text node, or { el, name } for an attribute (one object per pair).
          let originals = new Map();   // target -> its value before Plain touched it
          let written = new Map();     // target -> the value Plain wrote (to tell our writes apart)
          let waiting = new Map();     // element on watch -> its units, until it nears the screen
          let queue = [];              // units ready to translate, nearest the screen first
          let pending = new Set();     // targets waiting or queued
          let attributeTargets = new WeakMap();
          let watched = new WeakSet(); // the document, open shadow roots and same-origin frames' documents
          let frames = new Set();      // frame elements with a load listener
          let inFlight = 0, flushScheduled = false, mutationTimer = 0, records = [];
          let visible, mutations;

          const isText = (t) => t.nodeType === Node.TEXT_NODE;
          const read = (t) => isText(t) ? t.nodeValue : t.el.getAttribute(t.name);
          const write = (t, value) => { if (isText(t)) t.nodeValue = value; else t.el.setAttribute(t.name, value); };
          // In the page: connected, and if in a frame, the frame still in the page (a removed
          // frame's document keeps its nodes connected to itself).
          const live = (node) => {
            if (!node.isConnected) return false;
            const doc = node.ownerDocument;
            if (!doc || doc === document) return true;
            try {
              const frame = doc.defaultView && doc.defaultView.frameElement;
              return !!frame && live(frame);
            } catch (e) { return false; }
          };
          const connected = (t) => live(isText(t) ? t : t.el);
          const attributeTarget = (el, name) => {
            let names = attributeTargets.get(el);
            if (!names) { names = new Map(); attributeTargets.set(el, names); }
            let t = names.get(name);
            if (!t) { t = { el, name }; names.set(name, t); }
            return t;
          };

          const marked = (el) => el.getAttribute('translate') === 'no' ||
            (el.classList && el.classList.contains('notranslate')) || el.isContentEditable;
          const skipElement = (el) => SKIP.has(el.tagName) || marked(el);

          // The element above `node`: its parent, a shadow root's host, or a frame's own element
          // (true: only its marks count, not its tag).
          const above = (node) => {
            if (node.parentElement) return [node.parentElement, false];
            const parent = node.parentNode;
            if (parent && parent.host) return [parent.host, false];
            const doc = node.nodeType === Node.DOCUMENT_NODE ? node
              : parent && parent.nodeType === Node.DOCUMENT_NODE ? parent : null;
            if (doc) {
              try { const frame = doc.defaultView && doc.defaultView.frameElement; if (frame) return [frame, true]; } catch (e) {}
            }
            return [null, false];
          };

          // Inside code, a form field, translate="no" or an editor: never translated. `own`: the
          // node is the element whose attribute is translated, and only its marks count (an
          // input's placeholder is translated, its text never).
          const excluded = (node, own) => {
            let [el, frame] = node.nodeType === Node.ELEMENT_NODE ? [node, !!own] : above(node);
            while (el) {
              if (frame ? marked(el) : skipElement(el)) return true;
              [el, frame] = above(el);
            }
            return false;
          };
          const outOfBounds = (t) => isText(t) ? excluded(t) : excluded(t.el, true);

          // The block a text belongs to: its nearest ancestor that is not inline.
          const blockOf = (node) => {
            let el = node.parentElement;
            while (el && INLINE.has(el.tagName)) el = el.parentElement;
            return el || node.parentElement || (node.parentNode && node.parentNode.host) || null;
          };

          // `targets` as one unit, translated together: a block's sentence across its links and
          // bold words keeps its context. Waits for its element to near the screen.
          const consider = (targets, block) => {
            const fresh = targets.filter((t) => {
              const value = read(t);
              return value && written.get(t) !== value && !pending.has(t);
            });
            if (!fresh.some((t) => LETTER.test(read(t)))) return;
            const first = fresh[0];
            const el = block || (isText(first) ? first.parentElement : first.el);
            if (!el) return;
            for (const t of fresh) pending.add(t);
            let units = waiting.get(el);
            if (!units) { units = []; waiting.set(el, units); visible.observe(el); }
            units.push(fresh);
          };

          const attributes = (el) => {
            if (!el.hasAttributes()) return;
            for (const name of ATTRIBUTES) {
              const value = el.getAttribute(name);
              if (value && LETTER.test(value)) consider([attributeTarget(el, name)], el);
            }
            // A named submit button sends its value with the form: that value is the site's, not
            // a label to translate.
            const type = (el.getAttribute('type') || '').toLowerCase();
            if (el.tagName === 'INPUT' && BUTTON_INPUTS.has(type) && !(type === 'submit' && el.hasAttribute('name'))) {
              const value = el.getAttribute('value');
              if (value && LETTER.test(value)) consider([attributeTarget(el, 'value')], el);
            }
          };

          const watch = (root) => {
            if (watched.has(root)) return false;
            watched.add(root);
            mutations.observe(root, OBSERVE);
            return true;
          };

          // An open shadow root's text and attributes, watched like the document. Collected each
          // time its host is (a host the page takes away and puts back); what is translated or
          // waiting already is skipped.
          const enter = (el) => {
            if (!el.shadowRoot) return;
            watch(el.shadowRoot);
            collect(el.shadowRoot);
          };

          // A same-origin frame's document (a cross-origin one can't be reached), now and after
          // each load. A load is a new document: the last one's text is let go first.
          const frame = (el) => {
            if (!frames.has(el)) { frames.add(el); el.addEventListener('load', onFrameLoad); }
            let doc = null;
            try { doc = el.contentDocument; } catch (e) {}
            if (!doc || !doc.documentElement) return;
            watch(doc);
            collect(doc.body || doc.documentElement);
          };
          const onFrameLoad = (event) => {
            if (!active) return;
            prune();
            frame(event.currentTarget);
          };

          const collect = (root) => {
            if (!root) return;
            if (root.nodeType === Node.TEXT_NODE) {
              if (!excluded(root)) consider([root], blockOf(root));
              return;
            }
            if (root.nodeType === Node.ELEMENT_NODE) {
              if (excluded(root, SKIP.has(root.tagName))) return;
              if (root.tagName === 'IFRAME' || root.tagName === 'FRAME') return frame(root);
              attributes(root);
              if (SKIP.has(root.tagName)) return;
              enter(root);
            } else if (root.nodeType !== Node.DOCUMENT_FRAGMENT_NODE) {
              return;
            }
            let unit = [], block = null;
            const close = () => { if (unit.length) consider(unit, block); unit = []; block = null; };
            const doc = root.ownerDocument || root;
            const walker = doc.createTreeWalker(root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT, { acceptNode: (n) => {
              if (n.nodeType !== Node.ELEMENT_NODE) return NodeFilter.FILTER_ACCEPT;
              // A block, a line break or code ends the sentence.
              if (!INLINE.has(n.tagName)) close();
              if (marked(n)) return NodeFilter.FILTER_REJECT;
              if (n.tagName === 'IFRAME' || n.tagName === 'FRAME') { frame(n); return NodeFilter.FILTER_REJECT; }
              attributes(n);
              if (SKIP.has(n.tagName)) return NodeFilter.FILTER_REJECT;
              enter(n);
              return NodeFilter.FILTER_ACCEPT;
            } });
            for (let n = walker.nextNode(); n; n = walker.nextNode()) {
              if (n.nodeType !== Node.TEXT_NODE) continue;
              const b = blockOf(n);
              if (unit.length && b !== block) close();
              if (!unit.length) block = b;
              unit.push(n);
            }
            close();
          };

          const nearScreen = (entries) => {
            for (const entry of entries) {
              if (!entry.isIntersecting) continue;
              const units = waiting.get(entry.target) || [];
              waiting.delete(entry.target);
              visible.unobserve(entry.target);
              for (const unit of units) queue.push(unit);
            }
            // The first check found nothing near the screen to translate (the text is hidden or
            // far below): the first pass is done, so the tab leaves Translating. What comes
            // into view later is translated as it does.
            if (firstCheck) {
              firstCheck = false;
              if (!reported && queue.length === 0 && inFlight === 0) { reported = true; report('translated'); }
            }
            scheduleFlush();
          };

          const scheduleFlush = () => {
            if (flushScheduled || !active) return;
            flushScheduled = true;
            setTimeout(() => { flushScheduled = false; flush(); }, 0);
          };

          // Writes a unit's translated runs back, each to the target it came from. A lone text
          // keeps its own spaces around the translation; a block's runs keep the translation's
          // spacing between them (a language without spaces between words has none to give),
          // with the block's own space at its two ends. A target the page changed meanwhile
          // keeps the page's text; a run that came back empty keeps its original (a link never
          // goes blank).
          const apply = (unit, before, after) => {
            if (!active) return;
            const lead = (s) => s.match(/^\\s*/)[0], trail = (s) => s.match(/\\s*$/)[0];
            unit.forEach((t, i) => {
              const original = before[i];
              if (!connected(t) || read(t) !== original || outOfBounds(t)) return;
              const run = after[i] || '';
              const core = run.trim();
              let value = core;
              if (!core) {
                // A run of only spaces between a block's runs may go: the translation's spacing
                // decides (a language without spaces between words). A run with words never
                // goes blank.
                if (!isText(t) || unit.length === 1 || LETTER.test(original)) return;
                value = run.replace(/\\s+/g, ' ');
                if (value === original) return;
              } else if (isText(t)) {
                if (unit.length === 1) value = lead(original) + core + trail(original);
                else value = (i === 0 ? lead(original) : lead(run).replace(/\\s+/g, ' ')) + core
                  + (i === unit.length - 1 ? trail(original) : trail(run).replace(/\\s+/g, ' '));
              }
              if (!originals.has(t)) originals.set(t, original);
              written.set(t, value);
              write(t, value);
            });
          };

          // A text longer than a batch, cut after sentences (or spaces) into pieces that fit.
          const split = (text) => {
            if (text.length <= BATCH_CHARS) return [text];
            const parts = [];
            let rest = text;
            while (rest.length > BATCH_CHARS) {
              const head = rest.slice(0, BATCH_CHARS);
              let cut = Math.max(head.lastIndexOf('. '), head.lastIndexOf('! '), head.lastIndexOf('? '));
              if (cut < BATCH_CHARS / 2) cut = head.lastIndexOf(' ');
              cut = cut < BATCH_CHARS / 2 ? BATCH_CHARS : cut + 1;
              parts.push(rest.slice(0, cut).trim());
              rest = rest.slice(cut);
            }
            if (rest.trim()) parts.push(rest.trim());
            return parts;
          };

          const report = (type) => h.postMessage({ type }).catch(() => {});

          // Sends units in batches. A unit is one run (a lone text or attribute, trimmed) or a
          // block's runs with their spacing, so the translator sees the whole sentence.
          const flush = () => {
            while (active && inFlight < IN_FLIGHT && queue.length > 0) {
              const batch = [], units = [];
              let chars = 0;
              while (queue.length > 0 && batch.length < BATCH_COUNT) {
                const unit = queue[0].filter((t) => {
                  const value = read(t);
                  return connected(t) && value && written.get(t) !== value && !outOfBounds(t);
                });
                const before = unit.map(read);
                const runs = unit.length === 1 ? [before[0].trim()] : before.map((v) => v.replace(/\\s+/g, ' '));
                const size = runs.reduce((n, r) => n + r.length, 0);
                // A batch stays under the size; a text longer than a batch goes alone, in pieces.
                if (batch.length > 0 && chars + size > BATCH_CHARS) break;
                for (const t of queue.shift()) pending.delete(t);
                if (!runs.some((r) => LETTER.test(r))) continue;
                const key = runs.join('\\u0001');
                if (cache.has(key)) { apply(unit, before, cache.get(key)); continue; }
                if (unit.length > 1 && size > BATCH_CHARS) {
                  // A block too long for one request: its runs go one by one.
                  for (const t of unit) pending.add(t);
                  queue.unshift(...unit.map((t) => [t]));
                  continue;
                }
                const pieces = unit.length === 1 ? split(runs[0]) : null;
                if (pieces && pieces.length > 1) {
                  batch.push({ unit, before, key, pieces: pieces.length });
                  for (const piece of pieces) units.push([piece]);
                } else {
                  batch.push({ unit, before, key, pieces: 0 });
                  units.push(runs);
                }
                chars += size;
              }
              // Nothing left to send: the first pass is done, also when none of it had letters.
              if (batch.length === 0) { if (!reported && (originals.size > 0 || inFlight === 0)) { reported = true; report('translated'); } continue; }
              inFlight++;
              const mine = run;
              h.postMessage({ type: 'translate', units }).then((answer) => {
                if (!active || mine !== run) return;
                if (!Array.isArray(answer) || answer.length !== units.length ||
                    answer.some((runs, i) => !Array.isArray(runs) || runs.length !== units[i].length)) return fail(mine);
                let at = 0;
                for (const { unit, before, key, pieces } of batch) {
                  let translated;
                  if (pieces) { translated = [answer.slice(at, at + pieces).map((runs) => runs[0]).join(' ')]; at += pieces; }
                  else { translated = answer[at]; at += 1; }
                  cache.set(key, translated);
                  apply(unit, before, translated);
                }
                if (!reported) { reported = true; report('translated'); }
              }, () => fail(mine)).finally(() => {
                if (mine !== run) return;
                inFlight--;
                scheduleFlush();
              });
            }
          };

          // A batch that can't be translated puts the whole page back: half a translation is
          // worse than none.
          const fail = (mine) => {
            if (!active || failed || mine !== run) return;
            failed = true;
            restore();
            report('failed');
          };

          const onMutations = (list) => {
            records.push(...list);
            if (mutationTimer) return;
            mutationTimer = setTimeout(() => {
              mutationTimer = 0;
              // A copy for the reader is made inside one dispatch; one left open was the page's.
              swapped = null;
              const batch = records; records = [];
              let removed = false;
              for (const record of batch) {
                if (record.type === 'characterData') {
                  const node = record.target;
                  if (written.get(node) === node.nodeValue) continue;
                  // The page changed text Plain had translated: its new text is the original now.
                  originals.delete(node); written.delete(node);
                  if (live(node) && !excluded(node)) consider([node], blockOf(node));
                } else if (record.type === 'attributes') {
                  const el = record.target;
                  const names = attributeTargets.get(el);
                  const t = names && names.get(record.attributeName);
                  if (t && written.get(t) === el.getAttribute(record.attributeName)) continue;
                  if (t) { originals.delete(t); written.delete(t); }
                  if (live(el) && !excluded(el, true)) attributes(el);
                } else {
                  for (const node of record.addedNodes) if (live(node)) collect(node);
                  if (record.removedNodes.length > 0) removed = true;
                }
              }
              if (removed) prune();
            }, MUTATION_DELAY);
          };

          // What left the page (removed, or in a frame that left or loaded another document) is
          // let go, so an endless page doesn't keep it alive. A text Plain translated gets its
          // original back first, in case the page puts it back.
          const prune = () => {
                for (const el of frames) {
                  if (live(el)) continue;
                  el.removeEventListener('load', onFrameLoad);
                  frames.delete(el);
                }
                for (const [t, original] of originals) {
                  if (connected(t)) continue;
                  if (read(t) === written.get(t)) write(t, original);
                  originals.delete(t); written.delete(t);
                }
                for (const [el, units] of waiting) {
                  if (!live(el)) {
                    for (const unit of units) for (const t of unit) pending.delete(t);
                    waiting.delete(el); visible.unobserve(el);
                    continue;
                  }
                  const kept = units.map((unit) => unit.filter((t) => {
                    if (connected(t)) return true;
                    pending.delete(t);
                    return false;
                  })).filter((unit) => unit.length > 0);
                  waiting.set(el, kept);
                }
          };

          const start = () => {
            if (active) return;
            active = true; reported = false; failed = false; firstCheck = true; run++; inFlight = 0;
            visible = new IntersectionObserver(nearScreen, { rootMargin: '\(FixedChoices.translateLookahead) 0px' });
            mutations = new MutationObserver(onMutations);
            watched = new WeakSet();
            const top = document.body || document.documentElement;
            watched.add(document);
            mutations.observe(top, OBSERVE);
            collect(top);
            if (waiting.size === 0) report('translated');
          };

          const restore = () => {
            active = false;
            if (visible) visible.disconnect();
            if (mutations) mutations.disconnect();
            clearTimeout(mutationTimer); mutationTimer = 0; records = [];
            for (const el of frames) el.removeEventListener('load', onFrameLoad);
            frames = new Set();
            for (const [t, original] of originals) {
              if (read(t) === written.get(t)) write(t, original);
            }
            originals = new Map(); written = new Map(); waiting = new Map(); queue = []; pending = new Set();
          };

          // The reader reads the article from a copy of the page, made by its own world between
          // these two events (ReaderExtractor). Event listeners of every world run at once,
          // inside the dispatch: the original text is in place for the copy and the translation
          // back before anything paints, so the reader (and a reading-list copy) gets the
          // site's own words, and the reader then follows the translation itself. A page that
          // sends the first event alone changes nothing for long: the observer sees the text
          // change under Plain's writes and translates it again.
          let swapped = null;
          document.addEventListener('\(originalEvent)', () => {
            if (!active || swapped) return;
            swapped = [];
            for (const [t, original] of originals) {
              if (read(t) !== written.get(t)) continue;
              write(t, original);
              swapped.push(t);
            }
          });
          document.addEventListener('\(translatedEvent)', () => {
            if (!swapped) return;
            for (const t of swapped) if (read(t) === originals.get(t) && written.has(t)) write(t, written.get(t));
            swapped = null;
          });

          globalThis.__plainTranslate = { start, restore };
        })();
        """
}
#endif
