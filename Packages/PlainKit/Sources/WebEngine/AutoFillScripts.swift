#if canImport(UIKit)
import BrowserCore
import WebKit

/// The page side of AutoFill (docs/research/autofill.md, docs/decisions.md "AutoFill").
///
/// One script in every frame, in a content world of its own that pages can't reach. It does three
/// things and decides nothing:
/// - **Describes** the form around a field the user focuses: what the site wrote about each field
///   (its `autocomplete`, name, label, placeholder), whether a person can see it, never its value.
///   The classifier is Swift (`AutoFillClassifier`).
/// - **Fills** when the engine calls `fill` with the values as arguments. The values exist in the
///   page only from that call on, in the fields themselves; nothing is kept in JavaScript.
/// - **Reports a sent form**: the values of the fields the engine marked (classified, never the
///   security code), once the form was submitted or its page went away. Never in a private tab:
///   there the script is built without this part's switch (`captures`).
///
/// The world is made with WebKit's AutoFill configuration (iOS 27): fields Plain fills take the
/// system's filled tint, and fields inside closed shadow roots are found.
enum AutoFillScripts {
    static let handlerName = "plainAutoFill"

    static let world: WKContentWorld = {
        let configuration = WKContentWorld.Configuration()
        configuration.autofillScriptingEnabled = true
        configuration.allowAccessingClosedShadowRoots = true
        return WKContentWorld(configuration: configuration)
    }()

    /// The launch argument that lets a loopback page (the UI tests' local server, plain HTTP)
    /// count as secure for cards. Never set outside a test; Debug builds only read it.
    static let trustsLoopbackArgument = "-PlainAutoFillTrustsLoopback"

    static var trustsLoopbackByArgument: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains(trustsLoopbackArgument)
        #else
        false
        #endif
    }

    /// - Parameters:
    ///   - captures: whether a sent form is reported (never in a private tab).
    ///   - allowsSynthetic: whether typing a page dispatched itself counts as the user's
    ///     (`UserScripts.allowsSyntheticPresses`: the package tests type with `dispatchEvent`).
    ///
    /// Made once per kind: every tab has the same one, and each copy holds its 28 KB of source.
    @MainActor static func script(captures: Bool, allowsSynthetic: Bool) -> WKUserScript {
        let kind = Kind(captures: captures, allowsSynthetic: allowsSynthetic)
        if let made = scripts[kind] { return made }
        let script = WKUserScript(
            source: source(captures: captures, allowsSynthetic: allowsSynthetic), injectionTime: .atDocumentStart,
            forMainFrameOnly: false, in: world
        )
        scripts[kind] = script
        return script
    }

    private struct Kind: Hashable { var captures: Bool; var allowsSynthetic: Bool }
    @MainActor private static var scripts: [Kind: WKUserScript] = [:]

    /// The smallest side, in CSS pixels, of a field a person could see and tap. Smaller is a
    /// field made to be filled unseen.
    static let smallestField = 8

    /// How far, in CSS pixels, a field may be above or below the focused one and still be filled
    /// or described as visible: about two screens. A field parked far down a page made tall for
    /// it is one the user never saw when they tapped.
    static let farthestField = 1500

    static func source(captures: Bool, allowsSynthetic: Bool = false) -> String {
        """
        (() => {
          if (globalThis.__plainAutoFill) return;
          const LIMIT = \(FixedChoices.autoFillFieldsRead), TEXT = \(FixedChoices.autoFillTextLimit);
          const OPTIONS = \(FixedChoices.autoFillOptionsRead), SMALLEST = \(smallestField);
          const CAPTURES = \(captures), SYNTHETIC = \(allowsSynthetic);
          const FRAME_FIELDS = \(FixedChoices.autoFillCardFrameFields * 2), FAR = \(farthestField);
          const SKIP = new Set(['hidden', 'password', 'submit', 'button', 'reset', 'image', 'file', 'checkbox',
            'radio', 'range', 'color', 'search', 'date', 'datetime-local', 'time', 'week', 'url']);
          const post = (message) => {
            try { webkit.messageHandlers.\(handlerName).postMessage(message); } catch (e) {}
          };
          const doc = (crypto.randomUUID ? crypto.randomUUID() : String(Math.random()).slice(2));
          const isSub = window !== window.top;
          // Snapshots by key: the elements, in the order they were described, and what each said
          // about itself then. A snapshot never changes: every focus makes a new one, so a fill
          // or a mark reaches exactly the fields the engine read, or none.
          const forms = new Map();
          // The newest snapshot of a form (or of the document's formless fields).
          const keys = new WeakMap();
          // Fields the user typed in or chose in themselves, each with a digest of what it held
          // when they last did (letters and digits only, so a site's own spacing of a card
          // number changes nothing). A value a page wrote there later is not the user's.
          const typed = new WeakMap();
          const digest = (text) => {
            const plain = String(text).toLowerCase().replace(/[^\\p{L}\\p{N}]/gu, '');
            let hash = 2166136261;
            for (let i = 0; i < plain.length; i++) hash = Math.imul(hash ^ plain.charCodeAt(i), 16777619) >>> 0;
            return plain.length + ':' + hash;
          };
          const heldText = (el) => el.localName === 'select'
            ? (el.selectedIndex >= 0 ? (el.options[el.selectedIndex].text || el.value) : '') : el.value;
          let serial = 0;
          let focused = null;

          const isField = (el) => {
            if (!el || el.nodeType !== 1) return false;
            const tag = el.localName;
            if (tag === 'select' || tag === 'textarea') return true;
            return tag === 'input' && !SKIP.has((el.getAttribute('type') || 'text').toLowerCase());
          };
          const REPLACED = new Set(['img', 'canvas', 'video', 'iframe', 'svg', 'picture', 'object', 'embed', 'input', 'select', 'textarea']);
          const clean = (text) => (text || '').replace(/\\s+/g, ' ').trim().slice(0, TEXT);

          const parentOf = (node) => node.parentElement || (node.getRootNode && node.getRootNode().host) || null;

          const visible = (el) => {
            if (!el.isConnected) return false;
            if (el.checkVisibility && !el.checkVisibility({
              opacityProperty: true, visibilityProperty: true, contentVisibilityAuto: true })) return false;
            const rect = el.getBoundingClientRect();
            if (rect.width < SMALLEST || rect.height < SMALLEST) return false;
            const root = document.documentElement;
            const width = Math.max(root.scrollWidth, innerWidth), height = Math.max(root.scrollHeight, innerHeight);
            const left = rect.left + scrollX, top = rect.top + scrollY;
            if (left + rect.width <= 0 || top + rect.height <= 0 || left >= width || top >= height) return false;
            let opacity = 1;
            for (let node = el; node; node = parentOf(node)) {
              if (node.getAttribute && node.getAttribute('aria-hidden') === 'true') return false;
              const style = getComputedStyle(node);
              opacity *= parseFloat(style.opacity);
              if (!(opacity >= 0.1)) return false;
              if (style.clip === 'rect(0px, 0px, 0px, 0px)' || /inset\\(\\s*(100%|50%)/.test(style.clipPath)) return false;
              if (node !== el && (style.overflowX === 'hidden' || style.overflowX === 'clip'
                  || style.overflowY === 'hidden' || style.overflowY === 'clip')) {
                const box = node.getBoundingClientRect();
                if (box.width < 2 || box.height < 2) return false;
                if (rect.right <= box.left || rect.left >= box.right || rect.bottom <= box.top || rect.top >= box.bottom) return false;
              }
            }
            return true;
          };

          // Something else is drawn over the field's middle: a cover a tap would land on.
          const covered = (el) => {
            const rect = el.getBoundingClientRect();
            const x = rect.left + rect.width / 2, y = rect.top + rect.height / 2;
            if (x < 0 || y < 0 || x > innerWidth || y > innerHeight) return false;
            let hit = document.elementFromPoint(x, y);
            while (hit && hit.shadowRoot && hit.shadowRoot.elementFromPoint) {
              const inner = hit.shadowRoot.elementFromPoint(x, y);
              if (!inner || inner === hit) break;
              hit = inner;
            }
            if (!hit) return false;
            // The field itself, something inside it (its own inner parts are a shadow tree this
            // world can see into), or something it is inside.
            for (let node = hit; node; node = node.parentNode || node.host) if (node === el) return false;
            if (hit.contains(el)) return false;
            // See-through text over the field is not a cover: the field's own label (a floating
            // label), or text beside it (a placeholder a site draws itself). It must paint
            // nothing but its words, itself and in its ::before and ::after.
            const label = hit.closest ? hit.closest('label') : null;
            const own = label && label === hit && el.labels && [...el.labels].includes(label);
            const beside = hit.parentElement === el.parentElement;
            if ((own || beside) && !REPLACED.has(hit.localName) && !hit.firstElementChild) {
              const paints = (style, pseudo) => {
                if (pseudo && (style.content === 'none' || style.content === 'normal')) return false;
                // A border, an outline or a shadow can be drawn as wide as a field.
                const edged = ['Top', 'Right', 'Bottom', 'Left'].some((side) =>
                  style['border' + side + 'Style'] !== 'none' && parseFloat(style['border' + side + 'Width']) > 0);
                if (edged || style.boxShadow !== 'none' || (style.outlineStyle !== 'none' && parseFloat(style.outlineWidth) > 0)) return true;
                return style.backgroundImage !== 'none' || style.backdropFilter !== 'none'
                  || !/^(transparent|rgba\\(.*,\\s*0\\))$/.test(style.backgroundColor)
                  || (pseudo && /url\\(|gradient\\(/.test(style.content));
              };
              if (!paints(getComputedStyle(hit), false) && !paints(getComputedStyle(hit, '::before'), true)
                  && !paints(getComputedStyle(hit, '::after'), true)) return false;
            }
            return true;
          };

          // Close enough to the field the user is in to be part of what they see as its form, and
          // not parked off to the side of the screen.
          const near = (el, from) => {
            const rect = el.getBoundingClientRect();
            if (rect.right <= 0 || rect.left >= innerWidth) return false;
            if (el === from || !from || !from.isConnected) return true;
            return Math.abs(rect.top - from.getBoundingClientRect().top) <= FAR;
          };

          // A label's own words: not the choices of a list it wraps, nor another field's text.
          const wordsOf = (node) => {
            let text = '';
            for (const child of node.childNodes) {
              if (child.nodeType === 3) text += child.textContent;
              else if (child.nodeType === 1 && !isField(child) && child.localName !== 'input') text += ' ' + wordsOf(child);
            }
            return text;
          };

          const labelOf = (el) => {
            if (el.labels && el.labels.length) return clean(wordsOf(el.labels[0]));
            const by = el.getAttribute('aria-labelledby');
            if (by) {
              const root = el.getRootNode();
              const text = by.split(/\\s+/).map((id) => {
                const node = root.getElementById ? root.getElementById(id) : null;
                return node ? node.textContent : '';
              }).join(' ');
              if (clean(text)) return clean(text);
            }
            // The text just before the field: a sibling, or the cell before it in a table.
            for (let node = el, hops = 0; node && hops < 3; node = node.parentElement, hops++) {
              let before = node.previousSibling;
              while (before && before.nodeType === 8) before = before.previousSibling;
              while (before && before.nodeType === 3 && !before.textContent.trim()) before = before.previousSibling;
              if (!before) continue;
              if (before.nodeType === 1 && (isField(before) || before.querySelector('input,select,textarea'))) return '';
              const text = clean(before.textContent);
              if (text) return text.length <= 80 ? text : '';
            }
            return '';
          };

          // What a field says it is. The engine classified it from this, so a field that says
          // something else later is no longer the field the engine read.
          const signature = (out) => [out.tag, out.type, out.ac, out.name, out.id, out.label, out.ph, out.aria, out.max].join('\\u0001');

          const describe = (el, from) => {
            const tag = el.localName;
            const out = {
              tag, type: tag === 'input' ? (el.getAttribute('type') || 'text') : '',
              ac: clean(el.getAttribute('autocomplete')), name: clean(el.getAttribute('name')), id: clean(el.id),
              label: labelOf(el), ph: clean(el.getAttribute('placeholder')), aria: clean(el.getAttribute('aria-label')),
              max: el.maxLength > 0 ? el.maxLength : 0, vis: visible(el) && near(el, from), edit: !el.disabled && !el.readOnly,
              empty: tag === 'select' ? (el.selectedIndex <= 0 || el.value === '') : el.value === '',
            };
            if (tag === 'select') {
              out.optCount = el.options.length;
              out.opts = [];
              for (let i = 0; i < el.options.length && out.opts.length < OPTIONS; i++) {
                out.opts.push(clean(el.options[i].value), clean(el.options[i].text));
              }
            }
            return out;
          };

          // Every field under `root`, through shadow roots, in document order.
          const deep = (root, out) => {
            const walker = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT);
            for (let node = walker.nextNode(); node && out.length < LIMIT * 4; node = walker.nextNode()) {
              if (isField(node)) out.push(node);
              if (node.shadowRoot) deep(node.shadowRoot, out);
            }
            return out;
          };

          // The fields that go with `el`: its form's, or with no form, the page's that have none.
          const scopeOf = (el) => {
            const form = el.form;
            if (form) return { owner: form, list: [...form.elements].filter(isField) };
            const root = el.getRootNode();
            if (root !== document) {
              // A component per field: read the whole page through its shadow roots.
              return { owner: document, list: deep(document, []).filter((field) => !field.form) };
            }
            return { owner: document, list: [...document.querySelectorAll('input,select,textarea')].filter((field) => isField(field) && !field.form) };
          };

          const snapshot = (el, pinned = false) => {
            let { owner, list } = scopeOf(el);
            let at = list.indexOf(el);
            if (at < 0) { list = [el]; at = 0; }
            if (list.length > LIMIT) {
              const start = Math.max(0, Math.min(at - LIMIT / 2, list.length - LIMIT));
              list = list.slice(start, start + LIMIT);
              at = list.indexOf(el);
            }
            const key = String(++serial);
            const fields = list.map((field) => describe(field, el));
            const before = forms.get(keys.get(owner));
            const entry = {
              els: Object.freeze(list.slice()), sigs: Object.freeze(fields.map(signature)), owner, pinned,
              roots: Object.freeze(list.map((field) => field.getRootNode())),
              marked: null, touched: before ? before.touched : false, held: null, watching: false,
            };
            keys.set(owner, key);
            forms.set(key, entry);
            // The oldest go, except the one a frame announced: its siblings' fill comes by that key.
            for (const [old, other] of forms) {
              if (forms.size <= 8) break;
              if (!other.pinned && old !== key) forms.delete(old);
            }
            return { key, focused: at, fields };
          };

          // The field at `index` of a snapshot, if it is still the field that was described.
          const same = (entry, index) => {
            const el = entry.els[index];
            if (!el || !isField(el) || !el.isConnected) return null;
            // Still in the form, and in the document or component, it was read in.
            if ((el.form || document) !== entry.owner || el.getRootNode() !== entry.roots[index]) return null;
            return signature(describe(el, el)) === entry.sigs[index] ? el : null;
          };
          // The snapshot a sent form is read from: its form's newest that the engine has marked.
          // (The mark for the very last focus may still be on its way when the form is sent.)
          const current = (owner) => {
            let found = null;
            for (const [key, entry] of forms) if (entry.owner === owner && entry.marked) found = { key, entry };
            return found;
          };
          const newest = (key, entry) => { const found = current(entry.owner); return !!found && found.key === key; };

          const target = (event) => {
            const path = event.composedPath ? event.composedPath() : [];
            return path.length ? path[0] : event.target;
          };

          // A frame is offered something only when it is the page's own direct frame, holds the
          // keyboard, and the user has tapped inside it: a frame can't take the bar by focusing
          // one of its fields itself.
          const frameMayOffer = () => {
            if (!isSub || SYNTHETIC) return true;
            if (window.parent !== window.top || !document.hasFocus()) return false;
            return !!(navigator.userActivation && navigator.userActivation.hasBeenActive);
          };

          const offer = (el) => {
            if (!frameMayOffer()) return;
            focused = el;
            const shot = snapshot(el);
            post({ t: 'focus', doc, key: shot.key, focused: shot.focused, fields: shot.fields, sub: isSub });
          };

          addEventListener('focusin', (event) => {
            if (!event.isTrusted) return;
            const el = target(event);
            if (isField(el)) { offer(el); return; }
            if (focused) { focused = null; post({ t: 'blur', doc }); }
          }, true);

          addEventListener('focusout', () => {
            if (!focused) return;
            setTimeout(() => {
              let active = document.activeElement;
              while (active && active.shadowRoot && active.shadowRoot.activeElement) active = active.shadowRoot.activeElement;
              if (focused && active !== focused) { focused = null; post({ t: 'blur', doc }); }
            }, 60);
          }, true);

          // Typing into the field puts the suggestion away; an emptied field offers it again.
          addEventListener('input', (event) => {
            const el = target(event);
            // Plain's own fill is not the user typing.
            if (filling || !(event.isTrusted || SYNTHETIC) || !isField(el)) return;
            filled.delete(el);
            if (el === focused) post({ t: 'edit', doc, empty: el.value === '' });
            if (!CAPTURES) return;
            typed.set(el, {
              digest: digest(heldText(el)), sig: signature(describe(el, el)), form: el.form || document, root: el.getRootNode(),
            });
            for (const entry of forms.values()) {
              if (entry.els.includes(el)) entry.touched = true;
            }
          }, true);

          // Fields Plain filled: sending them again is not something new to save.
          const filled = new WeakSet();
          let filling = false;
          // The frame `frameShown` found visible at the last offer.
          let shownFrame = null;

          const normalized = (text) => String(text).toLowerCase().normalize('NFD').replace(/[^a-z0-9]/g, '');

          const fire = (el, type, init) => {
            let event;
            if (type === 'input' || type === 'beforeinput') {
              event = new InputEvent(type, Object.assign({ bubbles: true, composed: true, cancelable: type === 'beforeinput' }, init));
            } else if (type.startsWith('key')) {
              event = new KeyboardEvent(type, { bubbles: true, composed: true, cancelable: true, key: 'Unidentified' });
            } else if (type === 'blur') {
              event = new FocusEvent(type, { bubbles: false, composed: true });
            } else {
              event = new Event(type, { bubbles: true, composed: true });
            }
            el.dispatchEvent(event);
          };

          const pick = (select, values) => {
            const wanted = values.map(normalized).filter((value) => value);
            const options = [...select.options];
            for (const want of wanted) {
              const found = options.find((option) => !option.disabled
                && (normalized(option.value) === want || normalized(option.text) === want));
              if (found) return found;
            }
            // "03 - March", "March (03)": the option says more than the value.
            for (const want of wanted) {
              if (want.length < 3) continue;
              const found = options.find((option) => !option.disabled && normalized(option.text).startsWith(want));
              if (found) return found;
            }
            return null;
          };

          const put = (el, values, still) => {
            if (el.localName === 'select') {
              const option = pick(el, values);
              if (!option) return false;
              if (el.value !== option.value) {
                el.value = option.value;
                option.selected = true;
                fire(el, 'input', {});
                fire(el, 'change');
              }
              return true;
            }
            const value = values[0];
            fire(el, 'keydown');
            // The page heard that: the field must still be what was checked before it gets a value.
            if (!still()) return false;
            // This world's own wrapper of the element: the native setter, whatever the page did
            // to its copy, so React, Vue and Angular see a change when `input` arrives.
            el.value = value;
            fire(el, 'input', { inputType: 'insertReplacementText', data: value });
            fire(el, 'keyup');
            fire(el, 'change');
            if (el !== document.activeElement && !(el.getRootNode().activeElement === el)) fire(el, 'blur');
            return el.value !== '';
          };

          const api = {
            doc,
            // Fills the snapshot `key` of this document. `origin` is the frame's origin as the
            // engine saw it when the user was offered the fill: a frame that went elsewhere since
            // gets nothing.
            fill(key, origin, instructions, next, from) {
              if (location.origin !== origin) return { filled: 0, refused: 'origin' };
              const entry = forms.get(key);
              if (!entry) return { filled: 0, refused: 'form' };
              // The field the user was in when they were offered the fill: gone or changed, and
              // nothing is filled.
              const base = same(entry, from);
              if (!base) return { filled: 0, refused: 'field' };
              let count = 0, skipped = 0;
              filling = true;
              try {
                for (const instruction of instructions) {
                  const fits = () => {
                    const el = same(entry, instruction.i);
                    return el && !el.disabled && !el.readOnly && visible(el) && near(el, base) && !covered(el) ? el : null;
                  };
                  const el = fits();
                  if (!el) {
                    skipped++;
                    continue;
                  }
                  if (put(el, instruction.v, () => fits() === el)) {
                    count++;
                    filled.add(el);
                    try { if ('autofilled' in el) el.autofilled = true; } catch (e) {}
                  } else {
                    skipped++;
                  }
                }
              } finally {
                filling = false;
              }
              const after = next >= 0 ? same(entry, next) : null;
              let moved = false;
              if (count && after && !after.disabled && visible(after)) {
                after.focus({ preventScroll: false });
                moved = true;
              }
              return { filled: count, skipped, moved };
            },
            // The fields whose values a sent form reports: the engine's pick, after it read the
            // snapshot. Never called in a private tab.
            mark(key, indexes) {
              const entry = forms.get(key);
              if (entry) entry.marked = indexes;
            },
            // Asked of the page's own document when a field in one of its frames has the
            // keyboard: is that frame something a person can see? A frame laid transparent over
            // the page's own fields would otherwise take a tap meant for them.
            // `again` is the check at the fill: the system's ask may have taken the keyboard
            // from the page, so the frame checked at the offer is checked again.
            frameShown(again) {
              let frame = document.activeElement;
              while (frame && frame.shadowRoot && frame.shadowRoot.activeElement) frame = frame.shadowRoot.activeElement;
              const isFrame = frame && (frame.localName === 'iframe' || frame.localName === 'frame');
              if (!isFrame) frame = again && shownFrame ? shownFrame.deref() : null;
              else if (again && shownFrame && shownFrame.deref() !== frame) return false;
              if (!frame || !frame.isConnected) return false;
              const rect = frame.getBoundingClientRect();
              const shown = rect.width >= 40 && rect.height >= 20 && rect.right > 0 && rect.left < innerWidth
                && rect.bottom > 0 && rect.top < innerHeight && visible(frame) && !covered(frame);
              if (!again) shownFrame = shown ? new WeakRef(frame) : null;
              return shown;
            },
            // How far, in CSS pixels, the page must scroll up so the focused field, the first
            // control after it that the bar over the keyboard covers (the next field) and the
            // form's submit button (a checkout's Pay) are clear of the bar: 0 when nothing needs to
            // move. The shell says where things are, in document CSS pixels: `top`, the visible
            // page's top; `bottom`, a small gap above the bar; `keyboard`, the keyboard's top. Not
            // the visual viewport: it does not shrink for the keyboard everywhere (the Duo), and
            // it knows nothing of the bar. The engine scrolls natively, into the room the shell
            // adds under the page while the bar shows. Asked of the page's own document: its
            // focused field, or the frame that holds the keyboard (a provider's card fields),
            // revealed as a whole.
            reveal(top, bottom, keyboard) {
              if (isSub) return 0;
              if (![top, bottom, keyboard].every(Number.isFinite) || !(top < bottom && bottom < keyboard)) return 0;
              // The field that has the focus now, not the one last reported: -1 (stale) when they
              // differ, so a field that lost the focus never moves the page.
              let el = document.activeElement;
              while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
              if (!el || (el !== focused && el.localName !== 'iframe')) return -1;
              // A field the page pins (fixed or sticky) does not move with the page: nothing to do.
              for (let x = el, n = 0; x && x.nodeType === 1 && n < 40; x = x.parentElement || (x.getRootNode() && x.getRootNode().host), n++) {
                const position = getComputedStyle(x).position;
                if (position === 'fixed' || position === 'sticky') return 0;
              }
              // In the document's own coordinates, as the shell's numbers are.
              const box = (x) => {
                const r = x.getBoundingClientRect();
                return { top: r.top + scrollY, bottom: r.bottom + scrollY, width: r.width, height: r.height };
              };
              const rect = box(el);
              // A field a screen or more below the keyboard is not what the user is looking at.
              if (![rect.top, rect.bottom].every(Number.isFinite) || rect.top > keyboard + (keyboard - top)) return 0;
              let want = rect.bottom;
              if (el.localName !== 'iframe') {
                // The first control after it in the form that the bar covers, when the two fit
                // on screen together. A field in a shadow root searches that root.
                const scope = el.form || el.closest('form') || el.getRootNode();
                const after = [...scope.querySelectorAll('input,select,textarea,button')].filter((x) =>
                  x !== el && x.type !== 'hidden' && !x.disabled && (el.compareDocumentPosition(x) & Node.DOCUMENT_POSITION_FOLLOWING));
                // Fits when the field's top can stay on screen, at the visible top if need be.
                const fits = (r) => r.bottom - rect.top <= bottom - top;
                // Covered by the bar once the page has moved up by `lift`: under it, not wholly
                // under the keyboard (the keyboard's own Next reaches those).
                const covered = (r, lift) => r.width >= 8 && r.height >= 8 && r.bottom - lift > bottom && r.top - lift < keyboard;
                const lift = () => Math.max(0, want - bottom);
                for (const x of after.slice(0, 20)) {
                  const r = box(x);
                  if (r.width < 8 || r.height < 8 || r.bottom <= bottom) continue;
                  if (r.top >= keyboard) break;
                  if (fits(r)) want = Math.max(want, r.bottom);
                  break;
                }
                // The form's own submit button, also where the move above brings it under the
                // bar: cleared too when it fits with the field.
                const submit = after.find((x) => (x.localName === 'button' && (x.type || 'submit') === 'submit')
                  || (x.localName === 'input' && (x.type === 'submit' || x.type === 'image')));
                if (submit) {
                  const r = box(submit);
                  if (covered(r, lift()) && fits(r)) want = Math.max(want, r.bottom);
                }
              }
              // `bottom` already keeps a small gap above the bar. The field's top stays on screen.
              if (want <= bottom) return 0;
              // Never more than the visible page is tall.
              return Math.min(want - bottom, Math.max(0, rect.top - top), keyboard - top);
            },
          };
          Object.defineProperty(globalThis, '__plainAutoFill', { value: Object.freeze(api) });

          // A frame of another document tells the engine it has fields, so a card picked in one
          // frame of a payment provider fills its sibling frames too.
          if (isSub) {
            const announce = () => {
              const list = [...document.querySelectorAll('input,select,textarea')].filter(isField);
              if (!list.length || list.length > FRAME_FIELDS) return false;
              const shot = snapshot(list[0], true);
              post({ t: 'frame', doc, key: shot.key, fields: shot.fields });
              return true;
            };
            const later = () => { if (!announce()) setTimeout(announce, 1500); };
            if (document.readyState === 'loading') addEventListener('DOMContentLoaded', later, { once: true });
            else later();
          }

          if (!CAPTURES) return;

          const values = (entry) => {
            const out = {};
            let any = false;
            for (const index of entry.marked || []) {
              // Only a field that is still what the engine read (a name field turned into a
              // security code field is not), and only what the user put in it themselves.
              const el = same(entry, index);
              if (!el || filled.has(el) || el.type === 'password') continue;
              const value = heldText(el);
              // Typed by the user, still what they typed, and typed into the field as it is
              // now: a code typed into a code field that then calls itself a ZIP field is not
              // reported under its new name.
              const mine = typed.get(el);
              if (!value || !mine || mine.digest !== digest(value) || mine.sig !== entry.sigs[index]
                  || mine.form !== entry.owner || mine.root !== entry.roots[index]) continue;
              out[index] = String(value).slice(0, TEXT);
              any = true;
            }
            return any ? out : null;
          };

          const send = (key, entry, how) => {
            if (!entry.touched || !entry.marked) return;
            const vals = entry.held || values(entry);
            if (!vals) return;
            entry.touched = false;
            entry.held = null;
            post({ t: 'sent', doc, key, how, vals });
          };

          // A form sent by script navigates nowhere: its fields going away after the send is the
          // sign it was accepted. With `hold`, the values are read now (a button press, before
          // the page clears them) and leave the page only if the form goes.
          const watch = (key, entry, hold) => {
            if (entry.watching) return;
            entry.watching = true;
            if (hold) entry.held = values(entry);
            const marked = entry.marked || [];
            let checks = 0;
            const timer = setInterval(() => {
              const first = entry.els[marked[0]];
              const gone = !first || !first.isConnected || !visible(first);
              if (!gone && ++checks <= 40) return;
              clearInterval(timer);
              entry.watching = false;
              if (!gone || !newest(key, entry)) { entry.held = null; return; }
              if (hold) send(key, entry, 'gone'); else post({ t: 'gone', doc, key });
            }, 500);
          };

          // Only events the browser made itself count: a page can't say a form was sent.
          addEventListener('submit', (event) => {
            if (!event.isTrusted && !SYNTHETIC) return;
            const found = current(event.target);
            if (!found || !found.entry.touched) return;
            const { key, entry } = found;
            send(key, entry, 'submit');
            watch(key, entry, false);
          }, true);

          addEventListener('click', (event) => {
            if (!event.isTrusted && !SYNTHETIC) return;
            const el = target(event);
            const button = el && el.closest ? el.closest('button, input[type=submit], input[type=button], [role=button], a') : null;
            if (!button) return;
            for (const [key, entry] of forms) {
              if (entry.touched && entry.marked && entry.owner === document && newest(key, entry)) watch(key, entry, true);
            }
          }, true);

          addEventListener('pagehide', (event) => {
            if (!event.isTrusted) return;
            for (const [key, entry] of forms) if (newest(key, entry)) send(key, entry, 'hide');
          }, true);
        })();
        """
    }
}
#endif
