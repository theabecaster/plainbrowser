#if canImport(UIKit)
import BrowserCore
import Foundation
import UIKit
import WebKit

/// The items hidden per site (Hide Distracting Items), answered from memory: every page's start
/// script is built from `choices`, so the shell keeps a launch copy and writes behind it.
public protocol HiddenItemsStore: AnyObject {
    var choices: HiddenItemsChoices { get }
    /// Replaces `site`'s items; an empty list shows them all again.
    func setItems(_ selectors: [String], forSite site: String)
}

/// Hidden items kept in memory: tests and previews.
public final class InMemoryHiddenItemsStore: HiddenItemsStore {
    public private(set) var choices = HiddenItemsChoices()

    public init() {}

    public func setItems(_ selectors: [String], forSite site: String) {
        choices.set(selectors, forSite: site)
    }
}

/// A private session's hidden items over the regular ones: the regular sites read through, the
/// session's own lists kept in memory and dropped with it (an explicit empty list shows a site's
/// regular items in private tabs only). Nothing a private tab hides or shows is saved.
final class LayeredHiddenItemsStore: HiddenItemsStore {
    private let base: any HiddenItemsStore
    private var own: [String: [String]] = [:]

    init(base: any HiddenItemsStore) {
        self.base = base
    }

    var choices: HiddenItemsChoices {
        guard !own.isEmpty else { return base.choices }
        var choices = base.choices
        for (site, selectors) in own { choices.set(selectors, forSite: site) }
        return choices
    }

    func setItems(_ selectors: [String], forSite site: String) {
        own[site] = selectors
    }
}

/// How picking looks and moves, from the shell's design values (the engine doesn't see
/// DesignSystem): the outline's color and the dissolve.
public struct HiddenItemsLook: Sendable {
    public var accent: UIColor
    /// How long an item takes to go (seconds).
    public var dissolve: TimeInterval
    public var scale: CGFloat
    /// CSS px.
    public var blur: CGFloat
    /// Reduce Motion: the item only fades.
    public var reduceMotion: Bool

    public init(accent: UIColor, dissolve: TimeInterval, scale: CGFloat, blur: CGFloat, reduceMotion: Bool) {
        self.accent = accent
        self.dissolve = dissolve
        self.scale = scale
        self.blur = blur
        self.reduceMotion = reduceMotion
    }
}

/// What one tap in pick mode did.
public enum HiddenItemPick: Sendable, Equatable {
    /// An item went: its selector, and whether the page's scroll lock went with it.
    case hidden(selector: String, unlocksScroll: Bool)
    /// The tap was on something Plain won't hide (the page itself, most of the screen, an item
    /// with no selector that would find it again).
    case refused
}

/// Hide Distracting Items' page side (docs/decisions.md, "Hide Distracting Items"). Two scripts,
/// both in the engine's content world:
///
/// - `userScript(choices:)`, at every main-frame document start: the sites' selectors as one JSON
///   string; for the page's own site it adds one `<style>` (`display:none !important`) before the
///   page draws, so a hidden item never flashes. Once the document is parsed it drops any rule
///   that finds the page itself (its body, its main column or an open modal, or an ancestor): a
///   selector that matched an ad yesterday never takes the article today. A page that removes the
///   style gets it back. Sites without items pay one parse and one lookup.
/// - `pickerSource`, added only when the user starts picking: the outline under the finger, the
///   tap that hides with a dissolve, and the selector built for it.
enum HiddenItems {
    /// The first line of the start script, so the pool can tell it from the others.
    static let marker = "// Plain hidden items"

    static func isHiddenItemsScript(_ script: WKUserScript) -> Bool {
        script.source.hasPrefix(marker)
    }

    /// The start script for one kind of tab.
    static func userScript(choices: HiddenItemsChoices) -> WKUserScript {
        WKUserScript(source: source(choices: choices), injectionTime: .atDocumentStart, forMainFrameOnly: true, in: UserScripts.world)
    }

    /// The sites' selectors as a JS string literal holding JSON (`JSON.parse` is the fastest way
    /// in for data).
    static func literal(_ sites: [String: [String]]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: sites, options: [.sortedKeys])) ?? Data("{}".utf8)
        let json = String(decoding: data, as: UTF8.self)
        let encoded = (try? JSONSerialization.data(withJSONObject: [json], options: [])) ?? Data("[\"{}\"]".utf8)
        // `["…"]` → `"…"`: JSON's string escaping is valid JS, and U+2028/9 are legal in JS strings since ES2019.
        return String(String(decoding: encoded, as: UTF8.self).dropFirst().dropLast())
    }

    static func source(choices: HiddenItemsChoices) -> String {
        """
        \(marker)
        (() => {
          if (globalThis.__plainHidden) return;
          const all = \(choices.sites.isEmpty ? "{}" : "JSON.parse(\(literal(choices.sites)))");
          \(coreSource)
          let host = location.hostname.toLowerCase();
          if (host.startsWith('www.')) host = host.slice(4);
          engine.site = host;
          const own = all[host];
          if (own) engine.set(own, false);
        })();
        """
    }

    /// The live part every page gets: the style, the rules, the guard. `engine.set(list, animate)`
    /// replaces the site's list (the pool calls it when the list changes under an open page).
    static let coreSource = """
        const maxShare = \(FixedChoices.hiddenItemMaxViewportShare);
        const unlockMark = '\(HiddenItemsChoices.unlockScroll)';
        const engine = globalThis.__plainHidden = {
          site: '', list: [], extra: [], dropped: new Set(), style: null, observer: null, guarded: false, forced: [],
        };
        // The page itself: never hidden, and no ancestor of it either.
        engine.keeps = () => {
          let keeps = [];
          try { keeps = [...document.querySelectorAll('main, [role=main]')]; } catch (e) {}
          try { keeps = keeps.concat([...document.querySelectorAll(':modal')]); } catch (e) {}
          return keeps;
        };
        engine.isProtected = (el, keeps) => {
          if (!el || el === document.documentElement || el === document.body) return true;
          for (const keep of keeps || engine.keeps()) {
            if (el === keep || el.contains(keep)) return true;
          }
          return false;
        };
        // Most of the screen: the share of the viewport the element covers.
        engine.tooBig = (el) => {
          const r = el.getBoundingClientRect();
          const w = innerWidth, h = innerHeight;
          const x = Math.max(0, Math.min(r.right, w) - Math.max(r.left, 0));
          const y = Math.max(0, Math.min(r.bottom, h) - Math.max(r.top, 0));
          return w * h > 0 && (x * y) / (w * h) > maxShare;
        };
        engine.css = () => {
          let text = '';
          let unlock = false;
          for (const selector of engine.list.concat(engine.extra)) {
            if (selector === unlockMark) { unlock = true; continue; }
            if (engine.dropped.has(selector)) continue;
            text += selector + '{display:none!important}\\n';
          }
          if (unlock) text += 'html,body{overflow:auto!important}\\n';
          return text;
        };
        engine.attach = () => {
          const root = document.documentElement;
          if (!root) return;
          if (!engine.style) {
            engine.style = document.createElement('style');
            engine.style.setAttribute('data-plain', '');
          }
          if (engine.style.parentNode !== root) root.appendChild(engine.style);
          if (!engine.observer) {
            // A page that rebuilds its root's children (some single-page apps) gets the style back.
            engine.observer = new MutationObserver(() => {
              if (engine.style && engine.style.parentNode !== document.documentElement && engine.css()) engine.attach();
            });
            engine.observer.observe(root, { childList: true });
          }
        };
        // An item whose own inline style says `display: … !important` beats any sheet: the rule
        // goes on the item itself then, and comes off again (the page's own value back) when the
        // item is shown again.
        engine.unforce = () => {
          for (const [el, value, priority] of engine.forced) {
            // Only where the value is still Plain's: a page that set its own since keeps it.
            if (el.style.getPropertyValue('display') !== 'none' || el.style.getPropertyPriority('display') !== 'important') continue;
            if (value) el.style.setProperty('display', value, priority); else el.style.removeProperty('display');
          }
          engine.forced = [];
        };
        engine.active = () => engine.list.concat(engine.extra).filter((s) => s !== unlockMark && !engine.dropped.has(s));
        // One item: forced when its own inline style insists on showing.
        engine.forceOne = (el) => {
          if (el.style.getPropertyPriority('display') !== 'important' || el.style.getPropertyValue('display') === 'none') return;
          engine.forced = engine.forced.filter((entry) => entry[0] !== el);
          engine.forced.push([el, el.style.getPropertyValue('display'), 'important']);
          el.style.setProperty('display', 'none', 'important');
        };
        // The matched items' own style is watched: a page that later writes `display: … !important`
        // on one is answered at once (Plain's own write changes nothing it would act on).
        engine.styleWatch = null;
        engine.enforce = () => {
          if (!engine.styleWatch) {
            engine.styleWatch = new MutationObserver((records) => {
              const active = engine.active();
              for (const record of records) {
                const el = record.target;
                if (active.some((s) => { try { return el.matches(s); } catch (e) { return false; } })) engine.forceOne(el);
              }
            });
          }
          for (const selector of engine.active()) {
            let found;
            try { found = document.querySelectorAll(selector); } catch (e) { continue; }
            for (const el of found) {
              engine.styleWatch.observe(el, { attributes: true, attributeFilter: ['style'] });
              engine.forceOne(el);
            }
          }
        };
        engine.render = () => {
          engine.unforce();
          const text = engine.css();
          if (!text && !engine.style) return;
          if (!engine.style) engine.attach();
          if (engine.style.textContent !== text) engine.style.textContent = text;
          if (text) { engine.attach(); engine.enforce(); }
        };
        // Drops each rule that finds the page itself (once the document is parsed, and again after
        // load). Structural only: a hidden element has no size to measure.
        engine.guard = () => {
          // Nothing left to check (every rule dropped): no scan, no watching.
          if (!engine.list.some((s) => s !== unlockMark && !engine.dropped.has(s))) {
            if (engine.watcher) { engine.watcher.disconnect(); engine.watcher = null; }
            engine.unforce();
            return;
          }
          const keeps = engine.keeps();
          const total = document.body ? (document.body.textContent || '').length : 0;
          // Sizes are measured with the rules off for one moment, inside this task: nothing paints
          // in between, so nothing shows.
          engine.unforce();
          if (engine.style) engine.style.disabled = true;
          for (const selector of engine.list) {
            if (selector === unlockMark || engine.dropped.has(selector)) continue;
            let found;
            try { found = document.querySelectorAll(selector); } catch (e) { engine.dropped.add(selector); continue; }
            for (const el of found) {
              // The page itself, most of its text or most of the screen (a selector that now lands
              // on the article or a page-size view).
              if (engine.isProtected(el, keeps) || (total > 2000 && (el.textContent || '').length > total * 0.5)
                || engine.tooBig(el)) {
                engine.dropped.add(selector);
                break;
              }
            }
          }
          if (engine.style) engine.style.disabled = false;
          engine.render();
        };
        // A page that builds itself later (a single-page app) is checked again, at most once a second.
        engine.watch = () => {
          if (engine.watcher || !document.documentElement) return;
          let pending = 0;
          engine.watcher = new MutationObserver(() => {
            if (pending || !engine.list.length) return;
            pending = setTimeout(() => { pending = 0; engine.guard(); }, 1000);
          });
          // The whole document: a page that swaps its body is watched too.
          engine.watcher.observe(document.documentElement, { childList: true, subtree: true });
        };
        engine.armGuard = () => {
          if (engine.guarded) return;
          engine.guarded = true;
          const start = () => { engine.guard(); engine.watch(); };
          if (document.readyState === 'loading') {
            document.addEventListener('DOMContentLoaded', start, { once: true });
          } else {
            start();
          }
          addEventListener('load', engine.guard, { once: true });
        };
        // Replaces the site's list. `animate`: the items coming back fade in (Show Hidden Items).
        engine.set = (list, animate, fade) => {
          const back = [];
          if (animate) {
            for (const selector of engine.list) {
              if (list.includes(selector) || selector === unlockMark) continue;
              try { for (const el of document.querySelectorAll(selector)) back.push(el); } catch (e) {}
            }
          }
          engine.list = list.slice();
          engine.dropped = new Set();
          if (engine.styleWatch) engine.styleWatch.disconnect();
          if (engine.list.length) engine.armGuard();
          engine.render();
          if (engine.list.length && document.readyState !== 'loading') { engine.guard(); engine.watch(); }
          for (const el of back) {
            const before = el.style.getPropertyValue('opacity');
            const priority = el.style.getPropertyPriority('opacity');
            const transition = el.style.getPropertyValue('transition');
            el.style.setProperty('opacity', '0', 'important');
            el.style.setProperty('transition', 'none', 'important');
            requestAnimationFrame(() => {
              el.style.setProperty('transition', 'opacity ' + fade + 'ms ease-out', 'important');
              el.style.setProperty('opacity', before || '1', before ? priority : 'important');
              setTimeout(() => {
                if (before) el.style.setProperty('opacity', before, priority); else el.style.removeProperty('opacity');
                if (transition) el.style.setProperty('transition', transition); else el.style.removeProperty('transition');
              }, fade + 50);
            });
          }
          return engine.list.length;
        };
        """

    /// Tells an open page its site's list now (Show Hidden Items, or a change made in another
    /// window or tab). `fade`: the items coming back fade in over that long (ms).
    static func setSource(_ selectors: [String], fade: Int?) -> String {
        let list = (try? JSONSerialization.data(withJSONObject: selectors)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
        return "globalThis.__plainHidden ? globalThis.__plainHidden.set(\(list), \(fade != nil), \(fade ?? 0)) : null"
    }

    /// Options for one pick session (`HiddenItemsLook`, with Plain's fixed choices).
    static func optionsJSON(_ look: HiddenItemsLook) -> String {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        look.accent.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        let rgb = "\(Int(red * 255)),\(Int(green * 255)),\(Int(blue * 255))"
        let dissolve = Int((look.dissolve * 1000).rounded())
        return """
            {"rgb":"\(rgb)","dissolve":\(dissolve),"reduce":\(look.reduceMotion),"scale":\(look.scale),\
            "blur":\(look.blur),"steps":\(FixedChoices.hiddenItemPathSteps),\
            "limit":\(FixedChoices.hiddenItemSelectorLimit)}
            """
    }

    /// Starts picking on the page (`callAsyncJavaScript` body). Defines the picker once per
    /// document; the start script's engine is made here too for a page that loaded without it.
    static func beginBody(_ look: HiddenItemsLook) -> String {
        """
        if (!globalThis.__plainHidden) {
          (() => {
            \(coreSource)
            let host = location.hostname.toLowerCase();
            if (host.startsWith('www.')) host = host.slice(4);
            engine.site = host;
          })();
        }
        if (!globalThis.__plainHidden.picker) { \(pickerSource) }
        globalThis.__plainHidden.picker.begin(\(optionsJSON(look)));
        return globalThis.__plainHidden.site;
        """
    }

    /// Waits for the next tap in pick mode: `{selector, unlock}`, `{refused: true}`, or null once
    /// picking ended.
    static let nextBody = """
        const picker = globalThis.__plainHidden && globalThis.__plainHidden.picker;
        if (!picker) return null;
        return await picker.next();
        """

    /// Ends picking: `keep` leaves what was hidden hidden; otherwise it all comes back. Answers
    /// what was hidden this session and is kept: `{selector, unlock}` each.
    static func endSource(keep: Bool) -> String {
        "globalThis.__plainHidden && globalThis.__plainHidden.picker ? globalThis.__plainHidden.picker.end(\(keep)) : []"
    }

    /// The picker. Its listeners sit on the window in the capture phase and stop the page's own
    /// handling of a press (never the scrolling: no touch's default is prevented), so a tap on a
    /// link or a button hides it instead of acting. Frames take no touches while it runs, so a
    /// tap on an embedded ad reaches it and the frame itself is the item.
    static let pickerSource = """
        const engine = globalThis.__plainHidden;
        const P = engine.picker = {
          on: false, opts: null, overlay: null, pickStyle: null, target: null, queue: [], waiting: null, down: null, tappedAt: 0,
          session: [], textTotal: 0,
        };
        const itemTags = new Set(['iframe', 'img', 'video', 'picture', 'svg', 'canvas', 'embed', 'object', 'aside',
          'figure', 'section', 'nav', 'header', 'footer', 'form', 'dialog', 'li', 'ins', 'table']);
        const itemRoles = new Set(['dialog', 'alertdialog', 'banner', 'complementary', 'region', 'alert', 'contentinfo',
          'navigation', 'figure', 'listitem']);
        const itemWords = /(^|[-_])(ad|ads|advert|advertisement|banner|promo|promotion|sponsor|sponsored|popup|pop|modal|overlay|newsletter|subscribe|signup|cookie|consent|related|recommend|recommended|social|share|sharing|outbrain|taboola|widget|sidebar|sticky|toast|interstitial)([-_]|$)/i;
        const hashy = (s) => !s || s.length > 40 || /\\d{4,}/.test(s) || /^[a-f0-9]{6,}$/i.test(s)
          || /^(css|sc|jsx|emotion|styled|svelte|tw|astro|_)[-_]?[a-z0-9]{4,}$/i.test(s)
          || /__[a-z0-9]{5,}$/i.test(s) || /(?=.*[a-z])(?=.*[A-Z])(?=.*\\d)[A-Za-z\\d]{6,}/.test(s);
        const esc = (s) => CSS.escape(s);
        const quote = (v) => '"' + v.replace(/["\\\\]/g, '\\\\$&').replace(/\\n/g, ' ') + '"';
        const unique = (selector, el) => {
          try { const found = document.querySelectorAll(selector); return found.length === 1 && found[0] === el; }
          catch (e) { return false; }
        };
        const stableId = (el) => {
          const id = el.id;
          if (!id || hashy(id)) return null;
          const selector = '#' + esc(id);
          return unique(selector, el) ? selector : null;
        };
        // One step of a selector for `el`, without its position: its id, else its tag with one
        // stable attribute and up to two stable classes.
        const step = (el) => {
          const id = stableId(el);
          if (id) return { text: id, anchored: true, plain: false };
          let text = el.localName;
          let plain = true;
          for (const name of ['data-testid', 'data-test', 'data-component', 'data-module', 'data-ad', 'data-ad-slot',
            'aria-label', 'role', 'name']) {
            const value = el.getAttribute(name);
            if (value && value.length <= 60 && !hashy(value.replace(/\\s+/g, ''))) {
              text += '[' + name + '=' + quote(value) + ']';
              plain = false;
              break;
            }
          }
          const classes = [...el.classList].filter((c) => !hashy(c)).slice(0, 2);
          if (classes.length) { text += classes.map((c) => '.' + esc(c)).join(''); plain = false; }
          return { text, anchored: false, plain };
        };
        const nth = (el) => {
          const parent = el.parentElement;
          if (!parent) return '';
          const same = [...parent.children].filter((c) => c.localName === el.localName);
          return same.length > 1 ? ':nth-of-type(' + (same.indexOf(el) + 1) + ')' : '';
        };
        // The most robust selector that finds `el` and nothing else on this page, or null.
        P.selector = (el) => {
          const limit = P.opts.limit, steps = P.opts.steps;
          const own = step(el);
          const fits = (s) => s && s.length <= limit ? s : null;
          if (own.anchored) return fits(own.text);
          if (!own.plain && unique(own.text, el)) return fits(own.text);
          // Under an ancestor that names itself (an id, a class, an attribute).
          let up = el.parentElement;
          for (let i = 0; up && up !== document.documentElement && i < steps; i++, up = up.parentElement) {
            const anc = step(up);
            if (anc.plain) continue;
            const s = anc.text + ' ' + own.text;
            if (unique(s, el)) return fits(s);
            if (anc.anchored) break;
          }
          // A position path from the nearest stable id (or the body) within `steps`.
          const path = [];
          let node = el;
          for (let i = 0; node && i < steps; i++) {
            path.unshift(step(node).text + (step(node).anchored ? '' : nth(node)));
            if (step(node).anchored) break;
            const parent = node.parentElement;
            if (!parent || parent === document.documentElement) break;
            if (parent === document.body) { path.unshift('body'); node = null; break; }
            const parentStep = step(parent);
            if (parentStep.anchored) { path.unshift(parentStep.text); node = null; break; }
            node = parent;
          }
          if (node) return null;
          const s = path.join(' > ');
          return unique(s, el) ? fits(s) : null;
        };
        const isItem = (el) => {
          if (itemTags.has(el.localName)) return true;
          const role = el.getAttribute('role');
          if (role && itemRoles.has(role)) return true;
          if (el.id && itemWords.test(el.id)) return true;
          for (const c of el.classList) if (itemWords.test(c)) return true;
          return false;
        };
        const sameBox = (a, b) => {
          const r = a.getBoundingClientRect(), s = b.getBoundingClientRect();
          return Math.abs(r.left - s.left) <= 4 && Math.abs(r.top - s.top) <= 4
            && Math.abs(r.right - s.right) <= 4 && Math.abs(r.bottom - s.bottom) <= 4;
        };
        const mostText = (el) => P.textTotal > 2000 && (el.textContent || '').length > P.textTotal * 0.5;
        // The element under a point, in the document (frames and shadow roots resolve to their host).
        P.at = (x, y) => {
          const stack = document.elementsFromPoint(x, y).filter((e) => e !== P.overlay);
          const top = stack[0] || null;
          for (const frame of document.querySelectorAll('iframe, embed, object')) {
            const r = frame.getBoundingClientRect();
            if (r.width < 2 || r.height < 2 || x < r.left || x > r.right || y < r.top || y > r.bottom) continue;
            if (!top || top === frame || top.contains(frame)) return frame;
          }
          return top;
        };
        // The item a touch on `el` means: the nearest fixed or sticky box, else the nearest thing
        // that reads as one item, then out through wrappers of the same size.
        P.candidate = (el) => {
          if (!el || el.nodeType !== 1) return null;
          const chain = [];
          const keeps = engine.keeps();
          for (let n = el; n && n !== document.documentElement; n = n.parentElement) {
            if (engine.isProtected(n, keeps)) break;
            chain.push(n);
          }
          if (!chain.length) return { el: el, refused: true };
          let pick = chain.find((n) => { const p = getComputedStyle(n).position; return p === 'fixed' || p === 'sticky'; })
            || chain.find(isItem)
            || chain.find((n) => { const r = n.getBoundingClientRect(); return r.width >= 48 && r.height >= 32; })
            || chain[0];
          for (let p = pick.parentElement; p && !engine.isProtected(p, keeps); p = p.parentElement) {
            if (sameBox(p, pick)) pick = p; else break;
          }
          if (engine.tooBig(pick) || mostText(pick)) return { el: pick, refused: true };
          return { el: pick, refused: false };
        };
        const outline = (cand) => {
          if (!P.overlay) return;
          if (!cand || cand.refused) { P.overlay.style.setProperty('display', 'none', 'important'); return; }
          const r = cand.el.getBoundingClientRect();
          const s = P.overlay.style;
          s.setProperty('display', 'block', 'important');
          s.setProperty('left', (r.left - 2) + 'px', 'important');
          s.setProperty('top', (r.top - 2) + 'px', 'important');
          s.setProperty('width', (r.width + 4) + 'px', 'important');
          s.setProperty('height', (r.height + 4) + 'px', 'important');
        };
        const deliver = (result) => {
          if (P.waiting) { const done = P.waiting; P.waiting = null; done(result); } else { P.queue.push(result); }
        };
        const stop = (e) => { if (P.on) e.stopImmediatePropagation(); };
        const block = (e) => { if (P.on) { e.preventDefault(); e.stopImmediatePropagation(); } };
        // A press: its item is outlined at once. The tap itself is taken on the lift, not on the
        // click: WebKit holds back the click of a tap that changed what shows (the outline), as
        // it does for hover menus.
        const onDown = (e) => {
          if (!P.on) return;
          e.stopImmediatePropagation();
          // The first finger down is the press; a second while it is down is not a tap.
          P.down = P.down ? null : { id: e.pointerId, x: e.clientX, y: e.clientY };
          P.target = P.candidate(P.at(e.clientX, e.clientY));
          outline(P.target);
        };
        const onMove = (e) => {
          if (!P.on) return;
          e.stopImmediatePropagation();
          // A finger that moves scrolls; a pointer that hovers (iPad trackpad) shows what a click takes.
          if (e.pointerType === 'touch') return;
          if (P.down) return;
          P.target = P.candidate(P.at(e.clientX, e.clientY));
          outline(P.target);
        };
        const onCancel = (e) => {
          if (!P.on) return;
          e.stopImmediatePropagation();
          P.down = null; P.target = null; outline(null);
        };
        const onUp = (e) => {
          if (!P.on) return;
          e.stopImmediatePropagation();
          const down = P.down;
          P.down = null;
          if (!down || down.id !== e.pointerId || Math.hypot(e.clientX - down.x, e.clientY - down.y) > 10) return;
          P.tappedAt = Date.now();
          take(P.target);
        };
        const onScroll = () => { if (P.on && P.target && !P.target.refused) outline(P.target); };
        const onClick = (e) => {
          if (!P.on) return;
          e.preventDefault();
          e.stopImmediatePropagation();
          // The lift already took this tap.
          if (P.tappedAt && Date.now() - P.tappedAt < 1000) return;
          // VoiceOver and keyboards click without a press first: the item comes from the click.
          const point = (e.clientX || e.clientY) ? P.at(e.clientX, e.clientY) : null;
          let target = point || e.target;
          while (target && target.getRootNode && target.getRootNode() instanceof ShadowRoot) target = target.getRootNode().host;
          take(P.candidate(target));
        };
        const take = (cand) => {
          P.target = null;
          outline(null);
          if (!cand || cand.refused) { deliver({ refused: true }); return; }
          const selector = P.selector(cand.el);
          // Already going (a second tap mid-dissolve) or gone: nothing more to do.
          if (!selector || engine.list.includes(selector) || engine.extra.includes(selector)
            || P.session.some((entry) => entry.selector === selector || entry.el === cand.el)) {
            deliver({ refused: true });
            return;
          }
          const position = getComputedStyle(cand.el).position;
          let unlock = false;
          if (position === 'fixed' || position === 'sticky') {
            const locked = (n) => n && ['hidden', 'clip'].includes(getComputedStyle(n).overflowY);
            unlock = locked(document.documentElement) || locked(document.body);
          }
          P.hide(cand.el, selector, unlock);
          deliver({ selector, unlock });
        };
        // The dissolve: it fades, shrinks a little and blurs, then the style takes it.
        // The dissolve: it fades, shrinks a little and blurs; then the room it took closes (an item
        // in the page's flow), so the page moves up instead of jumping; then the style takes it.
        P.hide = (el, selector, unlock) => {
          const o = P.opts;
          const props = ['opacity', 'transform', 'filter', 'transition', 'transform-origin', 'height', 'min-height',
            'overflow', 'margin-top', 'margin-bottom', 'padding-top', 'padding-bottom', 'box-sizing'];
          const before = props.map((p) => [p, el.style.getPropertyValue(p), el.style.getPropertyPriority(p)]);
          const entry = { el, selector, unlock: !!unlock, before, timer: 0 };
          P.session.push(entry);
          const done = () => {
            entry.timer = 0;
            engine.extra.push(selector);
            engine.render();
            for (const [p, v, pr] of before) { if (v) el.style.setProperty(p, v, pr); else el.style.removeProperty(p); }
          };
          if (o.dissolve <= 0) { done(); return; }
          const set = (p, v) => el.style.setProperty(p, v, 'important');
          const style = getComputedStyle(el);
          const transform = style.transform;
          const inFlow = (style.position === 'static' || style.position === 'relative') && style.display !== 'inline';
          const ease = 'cubic-bezier(0.2, 0, 0, 1)';
          set('transition', 'opacity ' + o.dissolve + 'ms ease-out' + (o.reduce ? '' :
            ', transform ' + o.dissolve + 'ms ease-out, filter ' + o.dissolve + 'ms ease-out'));
          set('opacity', '0');
          if (!o.reduce) {
            set('transform-origin', 'center');
            set('transform', (transform && transform !== 'none' ? transform + ' ' : '') + 'scale(' + o.scale + ')');
            set('filter', 'blur(' + o.blur + 'px)');
          }
          if (o.reduce || !inFlow) { entry.timer = setTimeout(done, o.dissolve); return; }
          // A third of the way into the fade, the room closes over 80% of its time: one motion
          // with the fade, not a second beat after it.
          entry.timer = setTimeout(() => {
            set('box-sizing', 'border-box');
            set('height', el.offsetHeight + 'px');
            set('overflow', 'hidden');
            void el.offsetHeight;
            const span = Math.round(o.dissolve * 0.8);
            const closing = ['height', 'min-height', 'margin-top', 'margin-bottom', 'padding-top', 'padding-bottom']
              .map((p) => p + ' ' + span + 'ms ' + ease).join(', ');
            const rest = Math.round(o.dissolve * 2 / 3) + 'ms ease-out';
            set('transition', 'opacity ' + rest + ', transform ' + rest + ', filter ' + rest + ', ' + closing);
            for (const p of ['height', 'min-height', 'margin-top', 'margin-bottom', 'padding-top', 'padding-bottom']) set(p, '0');
            entry.timer = setTimeout(done, span);
          }, o.dissolve / 3);
        };
        const listeners = [
          ['pointerdown', onDown], ['pointermove', onMove], ['pointercancel', onCancel], ['pointerup', onUp],
          ['mousedown', stop], ['mouseup', stop], ['mousemove', stop], ['touchstart', stop], ['touchend', stop],
          ['touchmove', stop], ['click', onClick], ['auxclick', block], ['dblclick', block], ['contextmenu', block],
        ];
        P.begin = (opts) => {
          P.opts = opts;
          if (P.on) return;
          P.on = true;
          P.queue = [];
          P.session = [];
          P.textTotal = document.body ? (document.body.textContent || '').length : 0;
          for (const [type, fn] of listeners) addEventListener(type, fn, { capture: true, passive: type.startsWith('touch') });
          addEventListener('scroll', onScroll, { capture: true, passive: true });
          P.pickStyle = document.createElement('style');
          P.pickStyle.textContent = 'html{-webkit-touch-callout:none!important;-webkit-user-select:none!important;'
            + 'user-select:none!important}iframe,embed,object{pointer-events:none!important}';
          document.documentElement.appendChild(P.pickStyle);
          const box = P.overlay = document.createElement('div');
          const s = box.style;
          const set = (p, v) => s.setProperty(p, v, 'important');
          set('position', 'fixed'); set('display', 'none'); set('pointer-events', 'none'); set('z-index', '2147483647');
          set('box-sizing', 'border-box'); set('border', '2px solid rgb(' + opts.rgb + ')'); set('border-radius', '8px');
          set('background', 'rgba(' + opts.rgb + ',0.12)'); set('margin', '0'); set('padding', '0');
          document.documentElement.appendChild(box);
        };
        P.next = () => new Promise((resolve) => {
          if (!P.on) { resolve(null); return; }
          if (P.queue.length) { resolve(P.queue.shift()); return; }
          P.waiting = resolve;
        });
        P.end = (keep) => {
          if (!P.on) return [];
          P.on = false;
          for (const [type, fn] of listeners) removeEventListener(type, fn, { capture: true });
          removeEventListener('scroll', onScroll, { capture: true });
          if (P.overlay) P.overlay.remove();
          if (P.pickStyle) P.pickStyle.remove();
          P.overlay = null; P.pickStyle = null; P.target = null;
          if (P.waiting) { const done = P.waiting; P.waiting = null; done(null); }
          const kept = [];
          for (const entry of P.session) {
            if (keep) {
              if (entry.timer) { clearTimeout(entry.timer); entry.timer = 0; engine.extra.push(entry.selector); }
              kept.push({ selector: entry.selector, unlock: entry.unlock });
            } else {
              if (entry.timer) clearTimeout(entry.timer);
              engine.extra = engine.extra.filter((s) => s !== entry.selector);
            }
            for (const [p, v, pr] of entry.before) {
              if (v) entry.el.style.setProperty(p, v, pr); else entry.el.style.removeProperty(p);
            }
          }
          if (keep) engine.list = engine.list.concat(engine.extra.filter((s) => !engine.list.includes(s)));
          engine.extra = [];
          engine.render();
          P.session = [];
          return kept;
        };
        """
}
#endif
