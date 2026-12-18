#if canImport(UIKit)
import BrowserCore

/// The script behind page appearance: judging a page, and converting it per color the way
/// Safari's Adaptive Dark Mode and Chrome's Auto Dark Mode darken in the engine. The research and
/// the reasons are in docs/research/dark-mode.md ("Per-element darkening").
///
/// It works both ways from one value (`toLight`): under Dark a light-only page is darkened, under
/// Light a dark-only page is lightened by the mirror of every rule below (docs/decisions.md,
/// "Page appearance works both ways"). The text describes the dark direction; where the light one
/// differs it says so in the code (dark surfaces keep their order, a dark shadow keeps its color
/// and is softened, a scrim stays, a surface the site made light or mid-toned keeps its text, a
/// page that is dark for what it shows is left alone).
///
/// - **Roles, not one filter.** Every color is changed by the role it plays: a light background
///   turns dark, dark text turns light, a light border turns into a visible grey. Anything already
///   dark stays a background as made, anything already light stays text as made, so a black hero
///   with white text and a dark card on a light section keep their design. Lightness is flipped in
///   OKLab, keeping hue and as much chroma as fits.
/// - **Style sheets first.** Each of the page's style sheets gets a twin made of only its rules
///   with colors, rewritten, in the same order, the same `@media`, `@supports`, `@layer` and
///   nesting, so the cascade (states, pseudo-elements, class changes) works as the site wrote it.
///   CSS variables that hold colors get one twin per role (`--plain-b-x`, `--plain-f-x`,
///   `--plain-d-x`), and uses of them in colors are pointed at the role's twin, with the original
///   as the fallback. Sheets from another origin are read again with the page's own `fetch`
///   where CORS allows.
/// - **Elements second.** What sheets can't reach (inline styles, `bgcolor` and `<font color>`,
///   sheets another origin won't share, inline SVG icons drawn in black, text left under 4.5:1
///   contrast) is fixed per element with a token attribute and a rule, checked top of the
///   document first in the first frame and the rest in idle slices.
/// - **Never touched:** pictures (but black-and-white logos, inverted after a histogram check, as
///   Safari does), video, canvases, other origins' frames, CSS background pictures, emoji,
///   colored SVG logos, and every page with a dark design of its own. Open shadow roots get twins
///   and fixes of their own; same-origin frames run the engine and follow the page.
///
/// All of it lives in constructed style sheets (`adoptedStyleSheets`) and one data attribute, in
/// the engine's content world, so pages never see a changed `<style>` and their scripts read the
/// colors they wrote.
extension DarkPages {
    /// The engine's values, from `FixedChoices` (each has its reason there).
    static var engineConstants: String {
        """
        const LIGHT = \(FixedChoices.darkPagesLightBackground);
        const MAX_RULES = \(FixedChoices.darkPagesMaxRulesRead);
        const BG_L = \(FixedChoices.darkPagesBackgroundLightness), BG_T = \(FixedChoices.darkPagesBackgroundThreshold);
        const FG_L = \(FixedChoices.darkPagesTextLightness), FG_T = \(FixedChoices.darkPagesTextThreshold);
        const BD_L = \(FixedChoices.darkPagesBorderLightness), BD_T = \(FixedChoices.darkPagesBorderThreshold);
        const LIFT = \(FixedChoices.darkPagesLift), LIFT_BELOW = \(FixedChoices.darkPagesLiftBelowContrast);
        const MIN_CONTRAST = \(FixedChoices.darkPagesMinimumContrast);
        const FIRST_MS = \(FixedChoices.darkPagesFirstFrameBudget), SLICE_MS = \(FixedChoices.darkPagesSliceBudget);
        const SVG_CHROMA = \(FixedChoices.darkPagesColoredSVGChroma), SVG_SHAPES = \(FixedChoices.darkPagesSVGShapesChecked);
        const LOGO_MAX_W = \(FixedChoices.darkPagesLogoMaxWidth), LOGO_MAX_H = \(FixedChoices.darkPagesLogoMaxHeight);
        const LOGO_READS = \(FixedChoices.darkPagesLogosRead), LOGO_SAMPLE = \(FixedChoices.darkPagesLogoSample);
        const LOGO_INVERT = \(FixedChoices.darkPagesLogoInvert), LOGO_VANISH = \(FixedChoices.darkPagesLogoVanishingContrast);
        const LOGO_CLEAR = \(FixedChoices.darkPagesLogoClearShare), LOGO_COLORED = \(FixedChoices.darkPagesLogoColoredShare), LOGO_WHITE = \(FixedChoices.darkPagesLogoWhiteShare);
        const LATE_HOST_CHECKS = [\(FixedChoices.darkPagesLateComponentChecks.map(String.init).joined(separator: ","))];
        const WATCH_DELAY = \(FixedChoices.darkPagesWatchDelay), SHEET_CHECK = \(FixedChoices.darkPagesSheetCheckInterval);
        const CHECK_DELAY = \(FixedChoices.darkPagesCheckDelay), CHECK_SLICE = \(FixedChoices.darkPagesCheckSlice);
        const LIGHT_SAMPLES = \(FixedChoices.darkPagesLightSamplesNeeded);
        const DARK = \(FixedChoices.lightPagesDarkBackground);
        const LB_L = \(FixedChoices.lightPagesBackgroundLightness), LB_T = \(FixedChoices.lightPagesBackgroundThreshold);
        const LF_L = \(FixedChoices.lightPagesTextLightness), LF_T = \(FixedChoices.lightPagesTextThreshold);
        const LD_L = \(FixedChoices.lightPagesBorderLightness), LD_T = \(FixedChoices.lightPagesBorderThreshold);
        const L_EASE = \(FixedChoices.lightPagesCurvePower), SCRIM = \(FixedChoices.lightPagesScrimAlpha);
        const LB_H = \(FixedChoices.lightPagesRaisedLightness), LB_K = \(FixedChoices.lightPagesRaisedAt);
        const SHADOW = \(FixedChoices.lightPagesShadowAlpha);
        const MEDIA_ONE = \(FixedChoices.lightPagesContentShare), MEDIA_POINTS = \(FixedChoices.lightPagesPicturePoints);
        const MEDIA_READ = \(FixedChoices.lightPagesContentRead);
        const AS_MADE = \(FixedChoices.darkPagesAsMadeContrast), GALLERY_GAP = \(FixedChoices.lightPagesGalleryGap);
        const SCAN_CACHE_MAX = \(FixedChoices.darkPagesScanCacheLimit);
        const VAR_SCAN_MAX_LEN = \(FixedChoices.darkPagesVarScanCacheMaxLength), VAR_SCAN_MAX_UNKNOWNS = \(FixedChoices.darkPagesVarScanCacheMaxUnknowns);
        """
    }

    // The engine itself. A raw string: backslashes are JavaScript's own. Only `\#(...)` is Swift.
    static let engineBody = #"""
    const site = location.hostname.toLowerCase().replace(/^www\./, '');
    const ATTR = 'data-plain-dark';
    const dark = matchMedia('(prefers-color-scheme: dark)');
    // Which way a page is converted follows the colors it is shown in (the app sets them from the
    // page appearance: Dark shows a site in dark colors, Light in light): toward light there,
    // toward dark otherwise. Everything below works both ways from this one value.
    let toLight = !dark.matches;
    const want = () => toLight ? 'light' : 'dark';
    // The site's page appearance ('dark', 'light' or 'off') and whether it is the site's own
    // choice (`own`) or the default.
    let mode = SITES.has(site) ? SITES.get(site) : DEFAULT;
    let own = SITES.has(site);
    // In a same-origin frame the top page's engine (TOP) decides: its site's choice and verdict.
    // `off`: nothing is converted here (Off, or a choice the page's colors don't show yet).
    let off = TOP ? TOP.off : mode !== want();
    // Whether a page shown as made (Off) could be converted: null until checked (`checkPage`),
    // then true or false. A page that was converted is known to be.
    let could = null;
    // This document's token: the shell takes reports and answers only for the current document.
    const DOC = Math.random().toString(36).slice(2) + Date.now().toString(36);
    let verdict = null;   // 'convert' or 'native' once judged; null while the page is still loading
    let settled = false;  // judged for good after the page's load event
    let posted = '';
    const now = () => performance.now();
    const stats = { judgeMs: 0, rewriteMs: 0, patchMs: 0, rules: 0, emitted: 0, patched: 0, contrastFixed: 0,
      icons: 0, shadowRoots: 0, logos: 0, logosRead: 0, logoMs: 0, logoMax: 0, lifted: 0, checked: 0, chained: 0, rechecked: 0, flushes: 0, slices: 0, styleMs: 0, onPicture: 0, asMade: 0, fetched: 0, unreadable: 0, firstDark: -1, dcl: -1, firstPatchDone: -1 };
    // Script time on the page (outermost calls only), and per part.
    let cost = 0;
    let depth = 0;
    const timed = (work, key) => {
      const start = now();
      depth++;
      try { return work(); } finally {
        depth--;
        const t = now() - start;
        if (!depth) cost += t;
        if (key) stats[key] += t;
      }
    };

    // MARK: Colors

    const NAMED = new Map('aliceblue:f0f8ff,antiquewhite:faebd7,aqua:00ffff,aquamarine:7fffd4,azure:f0ffff,beige:f5f5dc,bisque:ffe4c4,black:000000,blanchedalmond:ffebcd,blue:0000ff,blueviolet:8a2be2,brown:a52a2a,burlywood:deb887,cadetblue:5f9ea0,chartreuse:7fff00,chocolate:d2691e,coral:ff7f50,cornflowerblue:6495ed,cornsilk:fff8dc,crimson:dc143c,cyan:00ffff,darkblue:00008b,darkcyan:008b8b,darkgoldenrod:b8860b,darkgray:a9a9a9,darkgreen:006400,darkgrey:a9a9a9,darkkhaki:bdb76b,darkmagenta:8b008b,darkolivegreen:556b2f,darkorange:ff8c00,darkorchid:9932cc,darkred:8b0000,darksalmon:e9967a,darkseagreen:8fbc8f,darkslateblue:483d8b,darkslategray:2f4f4f,darkslategrey:2f4f4f,darkturquoise:00ced1,darkviolet:9400d3,deeppink:ff1493,deepskyblue:00bfff,dimgray:696969,dimgrey:696969,dodgerblue:1e90ff,firebrick:b22222,floralwhite:fffaf0,forestgreen:228b22,fuchsia:ff00ff,gainsboro:dcdcdc,ghostwhite:f8f8ff,gold:ffd700,goldenrod:daa520,gray:808080,green:008000,greenyellow:adff2f,grey:808080,honeydew:f0fff0,hotpink:ff69b4,indianred:cd5c5c,indigo:4b0082,ivory:fffff0,khaki:f0e68c,lavender:e6e6fa,lavenderblush:fff0f5,lawngreen:7cfc00,lemonchiffon:fffacd,lightblue:add8e6,lightcoral:f08080,lightcyan:e0ffff,lightgoldenrodyellow:fafad2,lightgray:d3d3d3,lightgreen:90ee90,lightgrey:d3d3d3,lightpink:ffb6c1,lightsalmon:ffa07a,lightseagreen:20b2aa,lightskyblue:87cefa,lightslategray:778899,lightslategrey:778899,lightsteelblue:b0c4de,lightyellow:ffffe0,lime:00ff00,limegreen:32cd32,linen:faf0e6,magenta:ff00ff,maroon:800000,mediumaquamarine:66cdaa,mediumblue:0000cd,mediumorchid:ba55d3,mediumpurple:9370db,mediumseagreen:3cb371,mediumslateblue:7b68ee,mediumspringgreen:00fa9a,mediumturquoise:48d1cc,mediumvioletred:c71585,midnightblue:191970,mintcream:f5fffa,mistyrose:ffe4e1,moccasin:ffe4b5,navajowhite:ffdead,navy:000080,oldlace:fdf5e6,olive:808000,olivedrab:6b8e23,orange:ffa500,orangered:ff4500,orchid:da70d6,palegoldenrod:eee8aa,palegreen:98fb98,paleturquoise:afeeee,palevioletred:db7093,papayawhip:ffefd5,peachpuff:ffdab9,peru:cd853f,pink:ffc0cb,plum:dda0dd,powderblue:b0e0e6,purple:800080,rebeccapurple:663399,red:ff0000,rosybrown:bc8f8f,royalblue:4169e1,saddlebrown:8b4513,salmon:fa8072,sandybrown:f4a460,seagreen:2e8b57,seashell:fff5ee,sienna:a0522d,silver:c0c0c0,skyblue:87ceeb,slateblue:6a5acd,slategray:708090,slategrey:708090,snow:fffafa,springgreen:00ff7f,steelblue:4682b4,tan:d2b48c,teal:008080,thistle:d8bfd8,tomato:ff6347,turquoise:40e0d0,violet:ee82ee,wheat:f5deb3,white:ffffff,whitesmoke:f5f5f5,yellow:ffff00,yellowgreen:9acd32'
      .split(',').map((pair) => pair.split(':')));

    // A color as [r, g, b, alpha], sRGB 0-1, or null when it isn't a plain color (a keyword like
    // currentcolor, a var(), a system color: those are left as written).
    const hex = (h) => {
      if (!/^[0-9a-f]+$/.test(h)) return null;
      if (h.length === 3 || h.length === 4) h = h.split('').map((c) => c + c).join('');
      if (h.length !== 6 && h.length !== 8) return null;
      const n = (i) => parseInt(h.slice(i, i + 2), 16) / 255;
      return [n(0), n(2), n(4), h.length === 8 ? n(6) : 1];
    };
    const channel = (v, scale) => v.endsWith('%') ? parseFloat(v) / 100 : parseFloat(v) / scale;
    const rgbFunction = (s) => {
      const m = /^rgba?\(([^()]*)\)$/.exec(s);
      if (!m) return null;
      const parts = m[1].split(/[\s,/]+/).filter(Boolean);
      if (parts.length < 3 || parts.length > 4 || parts.some((p) => !/^[\d.+-]+(e[\d+-]+)?%?$/.test(p))) return null;
      return [channel(parts[0], 255), channel(parts[1], 255), channel(parts[2], 255), parts[3] === undefined ? 1 : channel(parts[3], 1)];
    };
    // Display P3 into sRGB (linear), for colors the canvas reports as color(display-p3 ...).
    const lin = (c) => c <= 0.04045 ? c / 12.92 : Math.pow((c + 0.055) / 1.055, 2.4);
    const gam = (c) => c <= 0.0031308 ? 12.92 * c : 1.055 * Math.pow(c, 1 / 2.4) - 0.055;
    const fromP3 = (r, g, b, a) => {
      r = lin(r); g = lin(g); b = lin(b);
      const out = [1.2249 * r - 0.2247 * g, -0.0420 * r + 1.0419 * g, -0.0197 * r - 0.0786 * g + 1.0979 * b];
      return [...out.map((c) => gam(Math.min(1, Math.max(0, c)))), a];
    };
    let ctx2d = null;
    // Any other color syntax (hsl, hwb, lab, oklch, color(), color-mix of plain colors) goes
    // through a canvas, which resolves every color the engine knows. Invalid input leaves the
    // canvas's previous color, which two different starting colors expose.
    const viaCanvas = (s) => {
      try {
        if (!ctx2d) ctx2d = new OffscreenCanvas(1, 1).getContext('2d');
        ctx2d.fillStyle = '#000'; ctx2d.fillStyle = s; const a = ctx2d.fillStyle;
        ctx2d.fillStyle = '#fff'; ctx2d.fillStyle = s; const b = ctx2d.fillStyle;
        if (a !== b) return null;
        if (a[0] === '#') return hex(a.slice(1));
        const p3 = /^color\((srgb|display-p3) ([\d.e+-]+) ([\d.e+-]+) ([\d.e+-]+)(?: \/ ([\d.e+-]+))?\)$/.exec(a);
        if (p3) {
          const alpha = p3[5] === undefined ? 1 : parseFloat(p3[5]);
          const [r, g, b2] = [parseFloat(p3[2]), parseFloat(p3[3]), parseFloat(p3[4])];
          return p3[1] === 'srgb' ? [r, g, b2, alpha] : fromP3(r, g, b2, alpha);
        }
        return rgbFunction(a);
      } catch (e) { return null; }
    };
    const colorCache = new Map();
    const parseColor = (raw) => {
      let c = colorCache.get(raw);
      if (c !== undefined) return c;
      const s = raw.trim().toLowerCase();
      c = null;
      if (s === 'transparent') c = [0, 0, 0, 0];
      else if (s[0] === '#') c = hex(s.slice(1));
      else if (NAMED.has(s)) c = hex(NAMED.get(s));
      else if (/^(rgba?|hsla?|hwb|lab|lch|oklab|oklch|color|color-mix)\(/.test(s) && !/var\(|env\(|attr\(|currentcolor|\bfrom\b|light-dark/.test(s)) {
        c = rgbFunction(s) || viaCanvas(s);
      }
      if (colorCache.size > 8000) colorCache.clear();
      colorCache.set(raw, c);
      return c;
    };

    // OKLab (Björn Ottosson), from and to linear sRGB.
    const toLab = (c) => {
      const r = lin(c[0]), g = lin(c[1]), b = lin(c[2]);
      const l = Math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
      const m = Math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
      const s = Math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
      return [0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
              1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
              0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s];
    };
    const labToLinear = (L, A, B) => {
      const l = Math.pow(L + 0.3963377774 * A + 0.2158037573 * B, 3);
      const m = Math.pow(L - 0.1055613458 * A - 0.0638541728 * B, 3);
      const s = Math.pow(L - 0.0894841775 * A - 1.2914855480 * B, 3);
      return [4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
              -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
              -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s];
    };
    const inGamut = (v) => v[0] >= -1e-4 && v[0] <= 1.0001 && v[1] >= -1e-4 && v[1] <= 1.0001 && v[2] >= -1e-4 && v[2] <= 1.0001;
    // Lightness L with the hue of (A, B) and as much of its chroma as sRGB can show.
    const fromLab = (L, A, B) => {
      let v = labToLinear(L, A, B);
      if (!inGamut(v)) {
        let lo = 0, hi = 1;
        for (let i = 0; i < 10; i++) { const k = (lo + hi) / 2; if (inGamut(labToLinear(L, A * k, B * k))) lo = k; else hi = k; }
        v = labToLinear(L, A * lo, B * lo);
      }
      return v.map((x) => gam(Math.min(1, Math.max(0, x))));
    };
    // The lightness curves for each role (b background, f text and icons, d borders). Each is
    // continuous and leaves its own side alone, so applying it twice changes nothing.
    const DARK_CURVE = {
      b: (L) => L > BG_T ? BG_T - (L - BG_T) * (BG_T - BG_L) / (1 - BG_T) : L,
      f: (L) => L < FG_T ? FG_L - L * (FG_L - FG_T) / FG_T : L,
      d: (L) => L > BD_T ? BD_T - (L - BD_T) * (BD_T - BD_L) / (1 - BD_T) : L,
    };
    // The mirror, for a page made only in dark: dark backgrounds turn light, light text turns
    // dark, dark borders turn into a light grey. Backgrounds keep their order, not its mirror: a
    // dark design raises a surface by making it lighter (a card on the page, a popover on the
    // card), and a light design does too, so black lands on the page's soft light (LB_L) and the
    // lighter dark surfaces rise from it to near white at LB_K. Past that (mid greys, rare as
    // surfaces) the curve comes back down to meet LB_T, so it stays continuous.
    const LIGHT_CURVE = {
      b: (L) => L >= LB_T ? L : L <= LB_K ? LB_L + (LB_H - LB_L) * (L / LB_K)
        : LB_H - (LB_H - LB_T) * Math.pow((L - LB_K) / (LB_T - LB_K), L_EASE),
      f: (L) => L > LF_T ? LF_L + (1 - L) * (LF_T - LF_L) / (1 - LF_T) : L,
      d: (L) => L < LD_T ? LD_L - (LD_L - LD_T) * Math.pow(L / LD_T, L_EASE) : L,
    };
    let curve = toLight ? LIGHT_CURVE : DARK_CURVE;
    // g: SVG fill and stroke. Greys are icons drawn like text and flip with it; colored paints
    // are logos and illustrations and keep their colors (Safari changes SVG colors only where an
    // icon would lose contrast).
    const chroma = (c) => Math.max(c[0], c[1], c[2]) - Math.min(c[0], c[1], c[2]);
    const mapRGBA = (role, c) => {
      if (c[3] === 0) return c;
      if (role === 'g') { if (chroma(c) >= SVG_CHROMA) return c; role = 'f'; }
      // Toward light, a see-through dark layer is a scrim over a picture or a dimmer behind a
      // dialog, not a surface: it keeps dimming what is under it.
      if (toLight && role === 'b' && c[3] < SCRIM) return c;
      // A dark shadow stays a shadow toward light, only softer: one drawn to show on a dark
      // page is heavy on a light one.
      if (role === 'h') return toLab(c)[0] < LB_T ? [c[0], c[1], c[2], c[3] * SHADOW] : c;
      const lab = toLab(c);
      const L = curve[role](lab[0]);
      if (Math.abs(L - lab[0]) < 0.004) return c;
      const rgb = fromLab(L, lab[1], lab[2]);
      return [rgb[0], rgb[1], rgb[2], c[3]];
    };
    const css = (c) => {
      const r = Math.round(c[0] * 255), g = Math.round(c[1] * 255), b = Math.round(c[2] * 255);
      return c[3] >= 0.999 ? `rgb(${r}, ${g}, ${b})` : `rgba(${r}, ${g}, ${b}, ${Math.round(c[3] * 1000) / 1000})`;
    };
    const mapCache = new Map();
    // The color string for `role`: the same string when it stays, null when it isn't a color.
    const mapColor = (role, s) => {
      const key = role + s;
      let out = mapCache.get(key);
      if (out !== undefined) return out;
      const c = parseColor(s);
      if (!c) out = null;
      else { const m = mapRGBA(role, c); out = m === c ? s : css(m); }
      if (mapCache.size > 8000) mapCache.clear();
      mapCache.set(key, out);
      return out;
    };
    const luminance = (c) => 0.2126 * lin(c[0]) + 0.7152 * lin(c[1]) + 0.0722 * lin(c[2]);
    const contrast = (a, b) => { const x = luminance(a) + 0.05, y = luminance(b) + 0.05; return x > y ? x / y : y / x; };
    const over = (c, base) => c[3] >= 1 ? c : [0, 1, 2].map((i) => c[i] * c[3] + base[i] * (1 - c[3])).concat(1);
    // The converted page's own ground: what white turns into toward dark, black toward light.
    let PAGE_BG = fromLab(toLight ? LB_L : BG_L, 0, 0).concat(1);
    let PAGE_BG_CSS = css(PAGE_BG);

    // MARK: Rewriting values

    // Color variables: name -> 1 (a color, or a value with colors in it) or 2 (bare RGB channels,
    // used as rgb(var(--x))). Learned from definitions in style sheets and inline styles.
    const kinds = new Map();
    let kindsVersion = 0;
    const roleVar = (role, name) => '--plain-' + role + name.slice(1);
    const closing = (s, i) => {
      let depth = 0, quote = '';
      for (; i < s.length; i++) {
        const ch = s[i];
        if (quote) { if (ch === '\\') i++; else if (ch === quote) quote = ''; continue; }
        if (ch === '"' || ch === "'") quote = ch;
        else if (ch === '(') depth++;
        else if (ch === ')' && --depth === 0) return i;
      }
      return -1;
    };
    const COLOR_FUNCTION = /^(rgba?|hsla?|hwb|lab|lch|oklab|oklch|color|color-mix)$/;
    const isHex = (c) => (c >= 48 && c <= 57) || (c >= 65 && c <= 70) || (c >= 97 && c <= 102);
    const isIdentStart = (c) => (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || c === 95 || c === 45;
    const isIdent = (c) => (c >= 97 && c <= 122) || (c >= 65 && c <= 90) || (c >= 48 && c <= 57) || c === 95 || c === 45;
    const isSpace = (c) => c === 32 || (c >= 9 && c <= 13) || (c >= 160 && /\s/.test(String.fromCharCode(c)));
    // Rewrites every color in a CSS value for `role`: plain colors, colors inside gradients and
    // shadows, and color variables (pointed at the role's twin, the original as fallback).
    // `ctx.unknown` collects variables used here that aren't known colors yet; `ctx.found` is set
    // when the value holds a color at all.
    // Values repeat across a site's rules (the same few colors and tokens thousands of times), so
    // their rewrites are kept; outermost values containing `var()` (bounded by length and unknown
    // count) are invalidated whenever `kindsVersion` advances and replay their unknown variable
    // names on cache hit.
    const scanCache = new Map();
    const varScanCache = new Map();
    let varScanVersion = 0;
    const scan = (v, role, ctx, nested) => {
      const hasVar = v.includes('var(') || (v.includes('(') && /var\(/i.test(v));
      if (hasVar) {
        if (nested || v.length > VAR_SCAN_MAX_LEN) return scanValue(v, role, ctx);
        if (varScanVersion !== kindsVersion) { varScanCache.clear(); varScanVersion = kindsVersion; }
        const key = role + v;
        let hit = varScanCache.get(key);
        if (hit === undefined) {
          const unknown = new Set();
          const probe = { found: false, unknown };
          const out = scanValue(v, role, probe);
          if (unknown.size <= VAR_SCAN_MAX_UNKNOWNS) {
            if (varScanCache.size >= SCAN_CACHE_MAX) varScanCache.clear();
            varScanCache.set(key, [out, probe.found, unknown.size ? Array.from(unknown) : null]);
          }
          if (probe.found && ctx) ctx.found = true;
          if (unknown.size && ctx && ctx.unknown) {
            for (const name of unknown) ctx.unknown.add(name);
          }
          return out;
        }
        if (hit[1] && ctx) ctx.found = true;
        if (hit[2] && ctx && ctx.unknown) {
          for (let i = 0; i < hit[2].length; i++) ctx.unknown.add(hit[2][i]);
        }
        return hit[0];
      }
      const key = role + v;
      let hit = scanCache.get(key);
      if (hit === undefined) {
        const probe = { found: false };
        hit = [scanValue(v, role, probe), probe.found];
        if (scanCache.size >= SCAN_CACHE_MAX) scanCache.clear();
        scanCache.set(key, hit);
      }
      if (hit[1] && ctx) ctx.found = true;
      return hit[0];
    };
    const scanValue = (v, role, ctx) => {
      let out = '';
      let i = 0;
      const n = v.length;
      while (i < n) {
        const code = v.charCodeAt(i);
        if (code === 35) {
          let j = i + 1;
          while (j < n && isHex(v.charCodeAt(j))) j++;
          const token = v.slice(i, j);
          const mapped = j - i === 4 || j - i === 5 || j - i === 7 || j - i === 9 ? mapColor(role, token) : null;
          if (mapped !== null && ctx) ctx.found = true;
          out += mapped === null ? token : mapped;
          i = j;
          continue;
        }
        if (isIdentStart(code) && (i === 0 || !isIdent(v.charCodeAt(i - 1)))) {
          let j = i;
          while (j < n && isIdent(v.charCodeAt(j))) j++;
          const word = v.slice(i, j);
          const lower = word.toLowerCase();
          if (j < n && v.charCodeAt(j) === 40) {
            const end = closing(v, j);
            if (end < 0) { out += v.slice(i); break; }
            const inner = v.slice(j + 1, end);
            if (lower === 'url') out += v.slice(i, end + 1);
            else if (lower === 'var') out += variable(inner, role, ctx);
            else if (COLOR_FUNCTION.test(lower) && !inner.includes('var(')) {
              const mapped = mapColor(role, v.slice(i, end + 1));
              if (mapped !== null && ctx) ctx.found = true;
              out += mapped === null ? word + '(' + scan(inner, role, ctx, true) + ')' : mapped;
            } else {
              const fn = word + '(' + scan(inner, role, ctx, true) + ')';
              // A softened shadow whose channels come from a variable (rgb(var(--rgb) / .8)):
              // the channels' twin can't carry an alpha, so the whole color is mixed toward
              // clear by the variable's share (`--plain-a-x`: SHADOW for dark channels).
              const channels = role === 'h' && (lower === 'rgb' || lower === 'rgba') ? /^\s*var\(\s*(--[\w-]+)/.exec(inner) : null;
              out += channels && kinds.get(channels[1]) === 2
                ? 'color-mix(in srgb, ' + fn + ' var(' + roleVar('a', channels[1]) + ', 100%), transparent)' : fn;
            }
            i = end + 1;
            continue;
          }
          if (NAMED.has(lower)) {
            const mapped = mapColor(role, lower);
            if (ctx) ctx.found = true;
            out += mapped === lower ? word : mapped;
          } else out += word;
          i = j;
          continue;
        }
        out += v[i];
        i++;
      }
      return out;
    };
    const variable = (inner, role, ctx) => {
      const comma = inner.indexOf(',');
      const name = (comma < 0 ? inner : inner.slice(0, comma)).trim();
      const fallback = comma < 0 ? null : scan(inner.slice(comma + 1), role, ctx, true);
      const original = 'var(' + name + (fallback === null ? '' : ',' + fallback) + ')';
      if (!name.startsWith('--')) return original;
      // SVG paints through variables keep the site's value: a logo's colors must not move, and a
      // grey icon that would vanish is caught by the element pass.
      if (role === 'g') return original;
      if (kinds.has(name)) { if (ctx) ctx.found = true; return 'var(' + roleVar(role, name) + ', ' + original + ')'; }
      if (ctx && ctx.unknown) ctx.unknown.add(name);
      return original;
    };
    const TRIPLE = /^\s*([\d.]+%?)(\s*,\s*|\s+)([\d.]+%?)(\s*,\s*|\s+)([\d.]+%?)\s*$/;
    const mapTriple = (role, v) => {
      const m = TRIPLE.exec(v);
      if (!m) return v;
      const c = [channel(m[1], 255), channel(m[3], 255), channel(m[5], 255), 1];
      const o = mapRGBA(role, c);
      if (o === c) return v;
      return [o[0], o[1], o[2]].map((x) => Math.round(x * 255)).join(m[2].includes(',') ? ', ' : ' ');
    };
    // How much of its opacity a shadow drawn from these channels keeps toward light: a dark one
    // is softened like any dark shadow (`mapRGBA`, role h), a light glow stays.
    const shadowShare = (v) => {
      const alias = /^\s*var\(\s*(--[\w-]+)\s*\)\s*$/.exec(v);
      if (alias) return 'var(' + roleVar('a', alias[1]) + ', 100%)';
      const m = TRIPLE.exec(v);
      if (!m) return '100%';
      return toLab([channel(m[1], 255), channel(m[3], 255), channel(m[5], 255), 1])[0] < LB_T ? SHADOW * 100 + '%' : '100%';
    };
    // A variable that holds a border (`1px solid #ddd`) gets the border's color alone as one
    // more twin (`--plain-e-x`), for a border shorthand set from that variable. The color is the
    // value's first part that is one: a plain color, a color function (its variables twinned as
    // anywhere), a color variable. An alias (`var(--line)`, with or without a fallback) points at
    // the other's twin. A part that is a variable of no known kind may be the color: it is used
    // as it stands, and where it is a width instead the declaration is invalid there, which
    // computes to the text's color, as a border with no color does. A value with no color at all
    // (`1px solid`, `1px solid currentcolor`, an override further down the page) says
    // `currentcolor`, so it never inherits the twin of the value it replaces. Not a gradient: no
    // border is set from one.
    const borderColor = (v, ctx) => {
      v = v.trim();
      if (v.startsWith('var(') && closing(v, 3) === v.length - 1) {
        const inner = v.slice(4, -1);
        const comma = inner.indexOf(',');
        const name = (comma < 0 ? inner : inner.slice(0, comma)).trim();
        if (kinds.get(name) === 1) return scan(v, 'd', ctx);
        if (kinds.get(name) === 3 || !kinds.has(name)) {
          if (!kinds.has(name) && ctx && ctx.unknown) ctx.unknown.add(name);
          return 'var(' + roleVar('e', name) + (comma < 0 ? '' : ', ' + (borderColor(inner.slice(comma + 1), ctx) || 'currentcolor')) + ')';
        }
      }
      if (v.includes('gradient(')) return null;
      let maybe = null;
      for (let i = 0; i < v.length;) {
        while (i < v.length && isSpace(v.charCodeAt(i))) i++;
        let j = i, depth = 0;
        for (; j < v.length && (depth || !isSpace(v.charCodeAt(j))); j++) {
          const c = v.charCodeAt(j);
          if (c === 40) depth++; else if (c === 41) depth--;
        }
        const part = v.slice(i, j);
        i = j;
        if (!part) continue;
        const fn = /^([a-zA-Z-]+)\(/.exec(part);
        if (!fn) { if (parseColor(part)) return scan(part, 'd', ctx); continue; }
        const name = fn[1].toLowerCase();
        if (COLOR_FUNCTION.test(name) || name === 'light-dark') return scan(part, 'd', ctx);
        if (name !== 'var') continue;
        const kind = kinds.get((/--[\w-]+/.exec(part) || [''])[0]);
        // One part of several: a color, plain or made of other variables (`rgb(var(--rgb))`).
        if (kind === 1 || kind === 3) return scan(part, 'd', ctx);
        if (!kind) maybe = part;
      }
      return maybe ? scan(maybe, 'd', ctx) : 'currentcolor';
    };
    // What a custom property's value is: 1 a color (or holds colors), 2 RGB channels, 0 neither,
    // -1 an alias of a variable not known yet.
    const kindOf = (v, ctx) => {
      const t = v.trim();
      if (!t) return 0;
      if (TRIPLE.test(t)) return 2;
      const alias = /^var\(\s*(--[\w-]+)\s*\)$/.exec(t);
      if (alias) {
        if (kinds.has(alias[1])) return kinds.get(alias[1]);
        if (ctx && ctx.unknown) ctx.unknown.add(alias[1]);
        return -1;
      }
      if (parseColor(t)) return 1;
      const probe = { found: false };
      scan(t, 'b', probe);
      return probe.found ? 3 : 0;
    };
    const learn = (name, v, ctx) => {
      if (kinds.has(name)) return;
      const k = kindOf(v, ctx);
      if (k > 0) { kinds.set(name, k); kindsVersion++; }
    };
    const absolute = (v, base) => v.replace(/url\(\s*(['"]?)([^'")]+)\1\s*\)/g, (m, q, u) => {
      if (/^(data:|https?:|blob:|#)/i.test(u)) return m;
      try { return 'url("' + new URL(u, base).href + '")'; } catch (e) { return m; }
    });

    const ROLES = new Map([
      ['color', 'f'], ['-webkit-text-fill-color', 'f'], ['-webkit-text-stroke-color', 'f'], ['caret-color', 'f'],
      ['text-decoration-color', 'f'], ['text-emphasis-color', 'f'], ['-webkit-text-emphasis-color', 'f'],
      ['fill', 'g'], ['stroke', 'g'],
      ['background-color', 'b'], ['background-image', 'b'], ['box-shadow', 's'], ['text-shadow', 's'],
      ['outline-color', 'd'], ['column-rule-color', 'd'],
    ]);
    // Shadows (s): toward dark a light glow turns dark like a background; toward light a dark
    // shadow keeps its color (it would turn into a white halo) and is softened (h).
    const roleOf = (p) => {
      const role = ROLES.get(p) || (p.startsWith('border') && p.endsWith('-color') ? 'd' : null);
      return role === 's' ? (toLight ? 'h' : 'b') : role;
    };
    // Shorthands and the color longhands they set. Twins never repeat a shorthand: it would also
    // reset widths, styles and pictures that a later rule of the page may set.
    const LONGHANDS = {
      'background': ['background-color', 'background-image'],
      'border': ['border-top-color', 'border-right-color', 'border-bottom-color', 'border-left-color'],
      'border-top': ['border-top-color'], 'border-right': ['border-right-color'],
      'border-bottom': ['border-bottom-color'], 'border-left': ['border-left-color'],
      'border-block': ['border-block-start-color', 'border-block-end-color'],
      'border-inline': ['border-inline-start-color', 'border-inline-end-color'],
      'border-block-start': ['border-block-start-color'], 'border-block-end': ['border-block-end-color'],
      'border-inline-start': ['border-inline-start-color'], 'border-inline-end': ['border-inline-end-color'],
      'outline': ['outline-color'], 'column-rule': ['column-rule-color'],
      'text-decoration': ['text-decoration-color'], '-webkit-text-stroke': ['-webkit-text-stroke-color'],
      'text-emphasis': ['text-emphasis-color'], '-webkit-text-emphasis': ['-webkit-text-emphasis-color'],
    };
    const shorthandRole = (p) => p === 'background' ? 'b' : p.includes('text') ? 'f' : 'd';
    // The first color in a value (a literal or a variable), for a shorthand whose longhands are
    // left empty by a var() until computed.
    const firstColor = (v) => {
      const re = /var\(\s*--[\w-]+[^()]*(?:\([^()]*\)[^()]*)*\)|#[0-9a-fA-F]{3,8}\b|\b(?:rgba?|hsla?|hwb|lab|lch|oklab|oklch|color)\([^()]*\)|\b[a-zA-Z]+\b/g;
      let m;
      while ((m = re.exec(v))) {
        const t = m[0];
        if (t.startsWith('var(')) { const name = /--[\w-]+/.exec(t)[0]; if (kinds.get(name) === 1) return t; continue; }
        if (parseColor(t)) return t;
      }
      return null;
    };
    // A style block's declarations, read in one call: [property, value, important].
    const parseDeclarations = (text) => {
      const out = [];
      let start = 0, depth = 0, quote = '';
      for (let i = 0; i <= text.length; i++) {
        const ch = text[i];
        if (quote) { if (ch === '\\') i++; else if (ch === quote) quote = ''; continue; }
        if (ch === '"' || ch === "'") quote = ch;
        else if (ch === '(') depth++;
        else if (ch === ')') depth--;
        else if ((ch === ';' && depth <= 0) || i === text.length) {
          const d = text.slice(start, i);
          start = i + 1;
          const colon = d.indexOf(':');
          if (colon < 0) continue;
          let prop = d.slice(0, colon).trim();
          let value = d.slice(colon + 1).trim();
          let important = false;
          const bang = value.lastIndexOf('!');
          if (bang >= 0 && /^!\s*important$/i.test(value.slice(bang))) { important = true; value = value.slice(0, bang).trim(); }
          if (!prop.startsWith('--')) prop = prop.toLowerCase();
          out.push([prop, value, important]);
        }
      }
      return out;
    };
    const ROLE_HINT = /color|background|border|outline|fill|stroke|shadow|--|text-decoration|column-rule|emphasis/;
    // A background that draws text (background-clip: text) or an icon (a mask) plays the role of
    // text: it must turn the way text does, not the way backgrounds do.
    const drawsForeground = (list) => list.some(([p, v]) =>
      ((p === 'background-clip' || p === '-webkit-background-clip') && v.includes('text'))
      || ((p === 'mask-image' || p === '-webkit-mask-image' || p === 'mask' || p === '-webkit-mask') && v !== 'none' && !v.startsWith('linear-gradient')));
    const NONE = { out: '', emit: false };
    // What the page's own rules say of its root's `color-scheme`: one that includes dark (a dark
    // design of its own), dark alone (the browser's canvas and default text are dark), and
    // `only dark` (never lighten me). Read off the rules as the twins are written: no style read.
    let schemeDark = false, schemeAlone = false, schemeOnly = false;
    const onlyDark = (scheme) => /\bonly\b/.test(scheme) && /\bdark\b/.test(scheme);
    const darkAlone = (scheme) => /\bdark\b/.test(scheme) && !/\blight\b/.test(scheme);
    const rootRule = (r) => {
      try {
        return document.documentElement.matches(r.selectorText) || (!!document.body && document.body.matches(r.selectorText));
      } catch (e) { return false; }
    };

    // The rewritten declarations of one style block: { out, emit }. Every color declaration is
    // repeated (unchanged ones too), so twins compete with each other exactly as the originals
    // do: a dark card's rule still wins over the light card rule it overrides.
    const declarations = (st, ctx, force) => {
      const text = st.cssText;
      if (!text || !ROLE_HINT.test(text)) return NONE;
      const list = parseDeclarations(text);
      let out = '';
      let emit = false;
      let changed = false;
      let foreground = null;
      const write = (prop, value, important, role) => {
        let v = scan(value, role, ctx);
        if (v !== value) changed = true;
        if (ctx.base && v.includes('url(')) v = absolute(v, ctx.base);
        const bang = force || important ? ' !important' : '';
        out += prop + ':' + v + bang + ';';
        // The site's own text and background colors travel with the twins' (custom properties
        // inherit like color does), so the judgement and text over pictures can read them.
        if (prop === 'color') out += '--plain-o-color:' + value + bang + ';';
        else if (prop === 'background-color' && role === 'b') out += '--plain-o-bg:' + value + bang + ';';
      };
      for (const [p, v, important] of list) {
        if (p.charCodeAt(0) === 45 && p.charCodeAt(1) === 45) {
          learn(p, v, ctx);
          const kind = kinds.get(p);
          if (!kind) continue;
          // One twin per role; toward light also the softened shadow's (h).
          for (const role of toLight ? 'bfdh' : 'bfd') {
            let value = kind === 2 ? mapTriple(role, v) : scan(v, role, ctx);
            if (ctx.base && value.includes('url(')) value = absolute(value, ctx.base);
            out += roleVar(role, p) + ':' + value + (force || important ? ' !important' : '') + ';';
          }
          if (toLight && kind === 2) out += roleVar('a', p) + ':' + shadowShare(v) + (force || important ? ' !important' : '') + ';';
          if (kind === 3) {
            const color = borderColor(v, ctx);
            if (color) out += roleVar('e', p) + ':' + color + (force || important ? ' !important' : '') + ';';
          }
          emit = true;
          changed = true;
          continue;
        }
        if (p === 'color-scheme') {
          // A dark color-scheme on the root or body is a dark design of the site's own.
          if (/\b(dark|only)\b/.test(v) && ctx.rule && rootRule(ctx.rule)) {
            schemeDark = true;
            if (darkAlone(v)) schemeAlone = true;
            if (onlyDark(v)) schemeOnly = true;
          }
          continue;
        }
        const longhands = LONGHANDS[p];
        let role = longhands ? shorthandRole(p) : roleOf(p);
        if (!role) continue;
        if (role === 'b' && p !== 'box-shadow' && p !== 'text-shadow') {
          if (foreground === null) foreground = drawsForeground(list);
          if (foreground) role = 'f';
        }
        emit = true;
        if (!longhands) { write(p, v, important, role); continue; }
        let any = false;
        for (const longhand of longhands) {
          const value = st.getPropertyValue(longhand);
          if (!value) continue;
          any = true;
          write(longhand, value, important, role);
        }
        if (!any) {
          const color = firstColor(v);
          if (color) {
            for (const longhand of longhands) if (longhand !== 'background-image') write(longhand, color, important, role);
            continue;
          }
          // One variable holding a gradient: a background gets it as its picture. One holding a
          // whole border (`--line: 1px solid #ddd`): the shorthand is never repeated (it would
          // reset widths a later rule sets), so the color longhands take the variable's color
          // alone, from its own twin (`--plain-e-x`).
          const only = /^var\(\s*(--[\w-]+)\s*(?:,([^]*))?\)$/.exec(v.trim());
          // Not known yet (defined later, in this sheet or another): the sheet comes round again
          // when it is (`twinFor`, `syncSheets`). The element pass doesn't read borders, so
          // nothing else would catch this one.
          if (only && !kinds.has(only[1]) && ctx.unknown) { ctx.unknown.add(only[1]); (ctx.borders || (ctx.borders = [])).push(only[1]); }
          if (!only || kinds.get(only[1]) !== 3) continue;
          if (p === 'background') write('background-image', v, important, role);
          else if (role === 'd') {
            const bang = force || important ? ' !important' : '';
            // Where the variable isn't set, the shorthand's own fallback gives the color.
            const fallback = only[2] === undefined ? '' : ', ' + (borderColor(only[2], ctx) || 'currentcolor');
            for (const longhand of longhands) out += longhand + ':var(' + roleVar('e', only[1]) + fallback + ')' + bang + ';';
            changed = true;
          }
        }
      }
      return { out, emit, changed };
    };

    const kindOfRule = (r) => Object.prototype.toString.call(r).slice(8, -1);
    // The twin of a list of rules: only rules with colors, in the same order and the same
    // conditions, so the cascade works as the site wrote it.
    const rewriteRules = (rules, ctx) => {
      let out = '';
      for (let i = 0; i < rules.length; i++) {
        const r = rules[i];
        ctx.count++;
        if (r.type === 1) {
          ctx.rule = r;
          const d = r.style.length ? declarations(r.style, ctx, false) : null;
          const nested = r.cssRules && r.cssRules.length ? rewriteRules(r.cssRules, ctx) : '';
          if ((d && d.emit) || nested) out += r.selectorText + '{' + (d && d.emit ? d.out : '') + nested + '}';
          continue;
        }
        let head = null;
        let inner = null;
        switch (r.type) {
          case 3: { // @import
            let sub = null;
            try { sub = r.styleSheet && r.styleSheet.cssRules; } catch (e) { stats.unreadable++; }
            if (!sub) continue;
            const base = ctx.base;
            ctx.base = r.styleSheet.href || base;
            inner = rewriteRules(sub, ctx);
            ctx.base = base;
            const media = r.media && r.media.mediaText;
            if (inner && media && media !== 'all') inner = '@media ' + media + '{' + inner + '}';
            if (inner && r.layerName) inner = '@layer ' + r.layerName + '{' + inner + '}';
            out += inner;
            continue;
          }
          case 4: if (r.media.mediaText === 'print') continue; head = '@media ' + r.media.mediaText; break;
          case 12: head = '@supports ' + r.conditionText; break;
          case 7: out += keyframes(r, ctx); continue;
          default: {
            const kind = kindOfRule(r);
            if (kind === 'CSSLayerBlockRule') head = '@layer' + (r.name ? ' ' + r.name : '');
            else if (kind === 'CSSContainerRule') head = '@container ' + (r.containerName ? r.containerName + ' ' : '') + (r.containerQuery || r.conditionText);
            else if (kind === 'CSSScopeRule') head = '@scope' + (r.start ? ' (' + r.start + ')' : '') + (r.end ? ' to (' + r.end + ')' : '');
            else if (kind === 'CSSStartingStyleRule') head = '@starting-style';
            else if (kind === 'CSSNestedDeclarations') {
              const d = declarations(r.style, ctx, false);
              if (d.emit) out += d.out;
              continue;
            } else continue;
          }
        }
        inner = r.cssRules ? rewriteRules(r.cssRules, ctx) : '';
        if (inner) out += head ? head + '{' + inner + '}' : inner;
      }
      return out;
    };
    // Keyframes are replaced whole by a later @keyframes of the same name, so a twin copies every
    // declaration, with its colors rewritten.
    const keyframes = (r, ctx) => {
      let changed = false;
      let body = '';
      for (const frame of r.cssRules) {
        const st = frame.style;
        let decls = '';
        for (let i = 0; i < st.length; i++) {
          const p = st[i];
          const v = st.getPropertyValue(p);
          const role = roleOf(p);
          const value = role ? scan(v, role, ctx) : v;
          if (value !== v) changed = true;
          decls += p + ':' + value + ';';
        }
        body += frame.keyText + '{' + decls + '}';
      }
      return changed ? '@keyframes ' + CSS.escape(r.name) + '{' + body + '}' : '';
    };

    // MARK: Style sheets

    const ours = new WeakSet();
    const sheet = (css) => { const s = new CSSStyleSheet(); s.replaceSync(css); s.disabled = true; ours.add(s); return s; };
    const guardText = () => `html, body { background-color: ${PAGE_BG_CSS} !important; }`;
    const guard = sheet(guardText());
    // The page's new scheme (form controls, scroll bars and the default colors follow it), and a
    // frame's default border (the browser's own bevel, drawn from the text color, which changed)
    // in the converted border grey; a border the site sets wins.
    const baseText = () => `:root { color-scheme: ${want()} !important; } :where(iframe, frame) { border-color: `
      + css(mapRGBA('d', toLight ? [0.25, 0.25, 0.25, 1] : [0.75, 0.75, 0.75, 1])) + '; }';
    let BASE = baseText();
    const BASE_RULES = 2;
    const base = sheet(BASE);
    const patch = sheet('');
    const twins = new Map(); // a page style sheet -> { sheet, signature, unknown, version }
    let order = [];          // the twins in the page's order
    const fetched = new Map(); // address -> { state, sheet } for sheets another origin served
    let enabled = false;

    // WebKit answers null for another origin's rules (other engines throw).
    const rulesOf = (s) => {
      try { const rules = s.cssRules; if (rules) return rules; } catch (e) {}
      const f = s.href && fetched.get(s.href);
      if (f) return f.state === 'done' ? f.sheet.cssRules : null;
      if (s.href) fetchSheet(s.href);
      return null;
    };
    // A sheet from another origin can't be read in place. The page's own fetch reads it again
    // (from the HTTP cache, usually) when the server allows it (CORS); otherwise the elements it
    // styles are fixed one by one.
    const fetchSheet = (href) => {
      fetched.set(href, { state: 'pending' });
      fetch(href, { mode: 'cors', credentials: 'omit' })
        .then((r) => r.ok ? r.text() : Promise.reject(new Error('status')))
        .then((text) => { const s = new CSSStyleSheet(); return s.replace(text).then(() => s); })
        .then((s) => { fetched.set(href, { state: 'done', sheet: s }); stats.fetched++; later(); },
              () => {
                fetched.set(href, { state: 'failed' });
                // From now on the element pass also reads borders and pseudo-elements, which
                // that sheet may color: the page gets another walk.
                if (!stats.unreadable++ && built) rewalk();
              });
    };
    // What tells a changed sheet: its rule count, media, and the shape of its first and last
    // rules (a sheet replaced whole, a <style> given new text). Cheap reads only: never the
    // cssText of a block rule, which serializes everything inside it.
    const shape = (r) => r.type === 1 ? r.selectorText.length + '.' + r.style.length : r.type + '.' + (r.cssRules ? r.cssRules.length : 0);
    const signature = (s, rules) => {
      const n = rules.length;
      return n + '|' + (s.media ? s.media.mediaText : '') + '|' + (n ? shape(rules[0]) + ':' + shape(rules[n - 1]) : '')
        + '|' + (s.ownerNode && s.ownerNode.localName === 'style' ? s.ownerNode.textContent.length : '');
    };
    // The page's sheets in one scope: the document, or an open shadow root (web components keep
    // their styles there, out of the document's reach).
    const pageSheets = (scope = document) => {
      const list = [];
      for (const s of scope.styleSheets) if (!s.disabled) list.push(s);
      for (const s of scope.adoptedStyleSheets) if (!ours.has(s) && !s.disabled) list.push(s);
      return list;
    };
    // Open shadow roots found on the page, each with its twins in its sheets' order. Plain's
    // patch sheet goes into each too, so element fixes reach inside.
    const shadowRoots = new Map(); // root -> [twin sheets]
    const scopes = () => {
      const list = [document];
      for (const root of shadowRoots.keys()) {
        if (root.host.isConnected) list.push(root); else shadowRoots.delete(root);
      }
      return list;
    };
    const twinFor = (s, rules) => {
      const ctx = { base: s.href || null, unknown: new Set(), count: 0 };
      let text = rewriteRules(rules, ctx);
      const media = s.media && s.media.mediaText;
      if (text && media && media !== 'all') text = '@media ' + media + '{' + text + '}';
      let twin = twins.get(s);
      if (!twin) { twin = { sheet: sheet('') }; twin.sheet.disabled = !enabled; twins.set(s, twin); }
      try { twin.sheet.replaceSync(text); } catch (e) { twin.sheet.replaceSync(''); }
      twin.signature = signature(s, rules);
      twin.unknown = ctx.unknown;
      // A border's variable that the sheet itself defined further down: the sheet comes round
      // again (`syncSheets`), as it does for a variable a later sheet defines.
      twin.version = ctx.borders && ctx.borders.some((name) => kinds.has(name)) ? -1 : kindsVersion;
      stats.rules += ctx.count;
      stats.emitted += twin.sheet.cssRules.length;
      return twin;
    };
    // Brings every twin in line with the page's sheets: new and changed sheets are rewritten,
    // removed ones dropped. Variables first seen in a later sheet send the sheets that used them
    // round again (twice at most: aliases of aliases).
    // `budget` (ms) bounds the work after the first frame: sheets past it wait for the next
    // batch, one sheet at a time (a sheet is rewritten whole).
    // The twins of one scope's sheets, new and changed ones rewritten: [sheet, twin, rules].
    const syncScope = (scope, deadline, done) => {
      const live = [];
      for (const s of pageSheets(scope)) {
        const rules = rulesOf(s);
        if (!rules) continue;
        let twin = twins.get(s);
        // A sheet shared by many shadow roots (one per component class) is rewritten once.
        if (!done.has(s) && (!twin || twin.signature !== signature(s, rules))) {
          if (now() > deadline) { sheetsDirty = true; later(); if (twin) live.push([s, twin, rules]); continue; }
          twin = twinFor(s, rules);
        }
        done.add(s);
        live.push([s, twin, rules]);
      }
      return live;
    };
    const syncSheets = (budget = Infinity, only = null) => {
      const deadline = now() + budget;
      const html = document.documentElement;
      if (!only && html && html.style.length) declarations(html.style, { base: null, unknown: null }, true);
      const done = new Set();
      const all = [];
      const perScope = [];
      for (const scope of only ? [only] : scopes()) {
        const live = syncScope(scope, deadline, done);
        perScope.push([scope, live]);
        all.push(...live);
      }
      const live = all;
      for (let round = 0; round < 2; round++) {
        let again = false;
        for (const [s, twin, rules] of live) {
          if (twin.version === kindsVersion) continue;
          let stale = false;
          for (const name of twin.unknown) if (kinds.has(name)) { stale = true; break; }
          if (!stale) { twin.version = kindsVersion; continue; }
          if (now() > deadline) { sheetsDirty = true; later(); continue; }
          twinFor(s, rules);
          again = true;
        }
        if (!again) break;
      }
      for (const [scope, list] of perScope) {
        const sheets = list.map(([, twin]) => twin.sheet);
        if (scope === document) order = sheets; else shadowRoots.set(scope, sheets);
      }
      if (only) { adoptScope(only); return; }
      const keep = new Set(live.map(([s]) => s));
      for (const s of [...twins.keys()]) if (!keep.has(s)) twins.delete(s);
      adopt();
    };
    const sheetsChanged = () => {
      for (const scope of scopes()) {
        let count = 0;
        for (const s of pageSheets(scope)) {
          const known = s.href && fetched.get(s.href);
          let rules = null;
          try { rules = s.cssRules; } catch (e) {}
          if (!rules && known) rules = known.state === 'done' ? known.sheet.cssRules : null;
          if (!rules) { if (s.href && !known) return true; continue; }
          count++;
          const twin = twins.get(s);
          if (!twin || twin.signature !== signature(s, rules)) return true;
        }
        if (count !== (scope === document ? order : shadowRoots.get(scope)).length) return true;
      }
      return false;
    };
    // Plain's sheets sit after the page's own, in a fixed order; puts them back if the page
    // replaced its adopted style sheets.
    let adopted = false;
    const adoptScope = (scope) => {
      const want = scope === document ? [base, ...order, patch, guard] : [...(shadowRoots.get(scope) || []), patch];
      const list = scope.adoptedStyleSheets;
      const tail = list.slice(list.length - want.length);
      if (tail.length === want.length && tail.every((s, i) => s === want[i])) return;
      scope.adoptedStyleSheets = [...list.filter((s) => !ours.has(s)), ...want];
    };
    const adopt = () => {
      for (const scope of scopes()) adoptScope(scope);
      adopted = true;
    };
    // A shadow root met on the walk: its sheets get twins now, before its elements are read,
    // within what is left of the walk's budget (at least 1 ms; sheets past it wait for the next
    // batch, and their elements are fixed one by one meanwhile), and its changes are watched
    // like the document's.
    const addRoot = (root, deadline) => {
      shadowRoots.set(root, []);
      if (now() < deadline) timed(() => syncSheets(deadline - now(), root), 'rewriteMs');
      else { adoptScope(root); sheetsDirty = true; later(); }
      if (observer) observer.observe(root, OBSERVED);
      stats.shadowRoots++;
    };
    // Every element fix off, in the document and in each shadow root.
    const clearMarks = () => {
      for (const scope of scopes()) for (const el of scope.querySelectorAll('[' + ATTR + ']')) el.removeAttribute(ATTR);
    };
    // An element's descendants, through the open shadow roots below it.
    const below = (el) => {
      const out = [];
      const add = (list) => { for (const d of list) out.push(d); };
      if (el.shadowRoot && shadowRoots.has(el.shadowRoot)) add(el.shadowRoot.querySelectorAll('*'));
      add(el.getElementsByTagName('*'));
      // Every host found on the way adds its shadow tree, nested ones included.
      for (let i = 0; i < out.length; i++) {
        const shadow = out[i].shadowRoot;
        if (shadow && shadowRoots.has(shadow)) add(shadow.querySelectorAll('*'));
      }
      return out;
    };
    // Custom elements whose shadow root may come later (defined after they were walked).
    const pendingHosts = new Set();
    const checkHosts = () => {
      // One slice for all of them: a burst of upgraded components never holds a frame.
      const deadline = now() + SLICE_MS;
      for (const host of pendingHosts) {
        if (!host.isConnected) { pendingHosts.delete(host); continue; }
        const root = host.shadowRoot;
        if (!root) continue;
        pendingHosts.delete(host);
        if (shadowRoots.has(root) || !info.has(host)) continue;
        addRoot(root, deadline);
        queue.push(root);
      }
      if (queue.length) pump();
    };
    let rewalkNeeded = false;
    const setEnabled = (on) => {
      if (!on && enabled && built) rewalkNeeded = true;
      if (!on) logoGeneration++;
      enabled = on;
      base.disabled = !on;
      patch.disabled = !on;
      for (const twin of twins.values()) twin.sheet.disabled = !on;
    };

    // MARK: Elements the sheets can't reach

    const tokens = new Map();
    let tokenCount = 0;
    const token = (decls, pseudo = '') => {
      const key = pseudo + decls;
      let t = tokens.get(key);
      if (!t) {
        t = 'p' + (++tokenCount).toString(36);
        tokens.set(key, t);
        // Two :not(#id) lift it over the page's own !important rules of usual specificity. Added
        // with the attributes at the end of a slice: a rule added mid-slice would make the next
        // style read restyle the whole page.
        newRules.push(`[${ATTR}~="${t}"]:not(#_pd):not(#_pd)${pseudo}{${decls}}`);
      }
      return t;
    };
    let newRules = [];
    const SKIP = new Set(['script', 'style', 'link', 'meta', 'head', 'title', 'noscript', 'template', 'img', 'video',
      'canvas', 'iframe', 'frame', 'embed', 'object', 'picture', 'audio', 'source', 'track', 'br', 'wbr', 'math']);
    const SIDES = ['Top', 'Right', 'Bottom', 'Left'];
    const hasText = (el) => {
      for (let n = el.firstChild; n; n = n.nextSibling) if (n.nodeType === 3 && /\S/.test(n.data)) return true;
      return false;
    };
    let writes = [];
    const write = () => {
      for (const rule of newRules) { try { patch.insertRule(rule, patch.cssRules.length); } catch (e) {} }
      newRules = [];
      for (const [el, value] of writes) {
        // A second walk reads colors with the earlier fixes in place: keep those, add the new.
        const before = el.getAttribute(ATTR);
        el.setAttribute(ATTR, before ? [...new Set((before + ' ' + value).split(' '))].join(' ') : value);
      }
      stats.patched += writes.length;
      writes = [];
    };
    // The lightest (or darkest) version of a text color that reaches the contrast target on `bg`.
    const readable = (c, bg) => {
      const lab = toLab(c);
      const up = luminance(bg) < 0.18;
      let lo = lab[0], hi = up ? 1 : 0;
      const target = (L) => contrast(fromLab(L, lab[1], lab[2]), bg) >= MIN_CONTRAST + 0.05;
      if (!target(hi)) return fromLab(hi, 0, 0).concat(1);
      for (let i = 0; i < 12; i++) { const mid = (lo + hi) / 2; if (target(mid)) hi = mid; else lo = mid; }
      return fromLab(hi, lab[1], lab[2]).concat(1);
    };
    const inlineContext = { base: null, unknown: null };

    // Checks one element with its parent's information ({ bg: opaque color behind it, image:
    // whether a picture is behind it }) and returns its own, or null to skip its subtree.
    const check = (el, up) => {
      const tag = el.localName;
      if (tag === 'img') { if (up.darkened && !up.image) logo(el, up.bg, null); return null; }
      if (tag === 'picture') return up;
      if (SKIP.has(tag)) return null;
      if (tag === 'svg') { icon(el, up); return null; }
      stats.checked++;
      const cs = getComputedStyle(el);
      if (cs.display === 'none') return null;
      const decls = [];
      let inline = '';
      if (el.hasAttribute('style') && el.style.length) {
        const d = declarations(el.style, inlineContext, true);
        if (d.changed) { inline = d.out; decls.push(d.out); }
      }
      const covered = (p) => inline.includes(p + ':');
      // Sets the text color for good: in the inline style's rewrite when the color is there (its
      // other declarations stay), else as a fix of its own in place of any earlier one.
      const setColor = (c) => {
        const value = 'color:' + css(c) + ' !important';
        if (inline && /(^|;)color:/.test(inline)) { decls[0] = decls[0].replace(/(^|;)color:[^;]*;/, '$1' + value + ';'); return; }
        for (let i = decls.length - 1; i >= (inline ? 1 : 0); i--) if (decls[i].startsWith('color:')) decls.splice(i, 1);
        decls.push(value);
      };
      let bg = up.bg;
      let image = up.image;
      let owner = up.owner; // the nearest element with an opaque background (this one included)
      let darkened = up.darkened; // whether what is behind it was light before
      const own = parseColor(cs.backgroundColor);
      if (own && own[3] > 0) {
        let mapped = mapRGBA('b', own);
        // On the side Plain converts before any of its changes (light toward dark, dark toward
        // light; `wasLight` and `darkened` are named for the first): turned here, or already by
        // a twin (the site's value rides along in --plain-o-bg).
        let wasLight = mapped !== own;
        if (!wasLight && own[3] > 0.9) {
          const o = cs.getPropertyValue('--plain-o-bg');
          const original = o && parseColor(o.trim());
          wasLight = !!original && !close(original, own) && close(mapRGBA('b', original), own);
        }
        if (mapped !== own && !covered('background')) decls.push('background-color:' + css(mapped) + ' !important');
        else if (!toLight && !wasLight && own[3] > 0.9 && up.darkened && !(noBackground && el === document.documentElement)
                 && contrast(own, up.bg) < LIFT_BELOW) {
          // A dark card on a light section: once the section is dark too, the card would melt
          // into it. It is lifted a little, as raised surfaces are in dark designs.
          const lab = toLab(own);
          mapped = fromLab(Math.max(lab[0], toLab(up.bg)[0]) + LIFT, lab[1], lab[2]).concat(own[3]);
          decls.push('background-color:' + css(mapped) + ' !important');
          stats.lifted++;
        }
        bg = over(mapped, bg);
        // The root's background on a page with none of its own is Plain's (the base sheet), not
        // a surface the site made: what sits on it was converted.
        if (mapped[3] > 0.9) { image = false; owner = el; darkened = wasLight || (noBackground && el === document.documentElement); }
      }
      const picture = cs.backgroundImage;
      if (picture && picture !== 'none') {
        if (picture.includes('gradient(') && !covered('background')) {
          const role = cs.webkitBackgroundClip === 'text' || cs.backgroundClip === 'text' ? 'f' : 'b';
          const value = scan(picture, role, null);
          if (value !== picture) decls.push('background-image:' + value + ' !important');
        }
        // A picture is what the text sits on when it is the background, not a small icon on a
        // colored box.
        if (picture.includes('url(') && (!(own && own[3] > 0.9) || /cover|contain/.test(cs.backgroundSize))) image = true;
        // A logo drawn as the background of an empty box (its name hidden off the box), once:
        // a repeating picture is a pattern, not a logo.
        if (!(own && own[3] > 0) && up.darkened && !up.image && !el.firstElementChild
            && cs.backgroundRepeat === 'no-repeat'
            && (!hasText(el) || parseFloat(cs.textIndent) < -500 || parseFloat(cs.fontSize) === 0)) {
          const urls = picture.match(/url\(/g);
          const m = /url\(\s*(['"]?)([^'")]+)\1\s*\)/.exec(picture);
          if (m && urls.length === 1 && !picture.includes('gradient(')) logo(el, up.bg, m[2]);
        }
      }
      let color = parseColor(cs.color);
      if (color) {
        const mapped = mapRGBA('f', color);
        if (mapped !== color) { if (!covered('color')) decls.push('color:' + css(mapped) + ' !important'); color = mapped; }
      }
      const fill = cs.webkitTextFillColor;
      if (fill && fill !== cs.color) {
        const c = parseColor(fill);
        if (c && c[3] > 0) {
          const mapped = mapRGBA('f', c);
          if (mapped !== c && !covered('-webkit-text-fill-color')) decls.push('-webkit-text-fill-color:' + css(mapped) + ' !important');
          color = mapped;
        } else if (c) color = null; // text drawn by its background (gradient text)
      }
      // Borders from readable sheets are in the twins; only the rest are read here.
      if (stats.unreadable || el.hasAttribute('border') || el.hasAttribute('bordercolor')) for (const side of SIDES) {
        if (cs['border' + side + 'Style'] === 'none' || !parseFloat(cs['border' + side + 'Width'])) continue;
        const c = parseColor(cs['border' + side + 'Color']);
        if (!c) continue;
        const mapped = mapRGBA('d', c);
        if (mapped !== c && !covered('border')) decls.push('border-' + side.toLowerCase() + '-color:' + css(mapped) + ' !important');
      }
      const text = color && cs.visibility !== 'hidden' && hasText(el);
      // Text over a picture keeps the site's own color, as Safari keeps it: the picture isn't
      // darkened, so text made light would vanish on it. The original rides along in
      // --plain-o-color when a twin changed the color.
      let onPicture = image;
      if (text && !covered('color')) {
        const authored = cs.getPropertyValue('--plain-o-color');
        const original = authored && parseColor(authored.trim());
        const current = parseColor(cs.color);
        if (original && current && !close(original, current) && close(mapRGBA('f', original), current)
            && (image || overPicture(el, owner))) {
          onPicture = true;
          pictureText.add(el);
          setColor(original);
          stats.onPicture++;
        }
      }
      // Toward light, a surface the site made mid-toned or light (a brand button with white
      // text, a light card) stays as made, and so does the text on it: the site's own pair
      // stands, as it does over a picture. Dark sites put white text on every colored button;
      // turned dark with the rest it would only pass by luck.
      // Toward dark the same holds where the site's pair reads (AS_MADE, 3:1): a white label on
      // a brand blue at 4.2:1 stays white, where the contrast pass below could only push it
      // dark. A pair under that is fixed as before.
      // A text fill of its own is what paints the text: that pair goes through the contrast pass.
      if (text && !onPicture && !darkened && owner && !(fill && fill !== cs.color)) {
        let made = parseColor(cs.color);
        if (inline && /(^|;)color:/.test(inline)) made = parseColor(el.style.color);
        else {
          const authored = cs.getPropertyValue('--plain-o-color');
          const original = authored && parseColor(authored.trim());
          if (original && made && !close(original, made) && close(mapRGBA('f', original), made)) made = original;
        }
        if (toLight || (made && contrast(over(made, bg), bg) >= AS_MADE)) {
          if (made && !close(made, color)) { setColor(made); color = made; }
          onPicture = true;
          pictureText.add(el);
          stats.asMade++;
        }
      }
      // Text keeps at least the contrast target with what is behind it. Over a picture the
      // site's own choice stands: Plain can't see the picture's colors.
      if (text && !onPicture) {
        const shown = over(color, bg);
        if (contrast(shown, bg) < MIN_CONTRAST) {
          const fixed = readable(shown, bg);
          setColor(fixed);
          if (fill && fill !== cs.color) decls.push('-webkit-text-fill-color:' + css(fixed) + ' !important');
          stats.contrastFixed++;
        }
      }
      const marks = decls.map((d) => token(d));
      // A sheet Plain couldn't read may also color ::before and ::after (fades, overlays,
      // decorations); those are read only on such pages.
      if (stats.unreadable) for (const pseudo of ['::before', '::after']) {
        const ps = getComputedStyle(el, pseudo);
        if (ps.content === 'none' || ps.content === 'normal' || ps.display === 'none') continue;
        const pd = [];
        const pbg = parseColor(ps.backgroundColor);
        if (pbg && pbg[3] > 0) { const m = mapRGBA('b', pbg); if (m !== pbg) pd.push('background-color:' + css(m) + ' !important'); }
        const pimage = ps.backgroundImage;
        if (pimage && pimage.includes('gradient(')) { const v = scan(pimage, 'b', null); if (v !== pimage) pd.push('background-image:' + v + ' !important'); }
        const pc = parseColor(ps.color);
        if (pc && ps.color !== cs.color) { const m = mapRGBA('f', pc); if (m !== pc) pd.push('color:' + css(m) + ' !important'); }
        for (const d of pd) marks.push(token(d, pseudo));
      }
      if (marks.length) writes.push([el, marks.join(' ')]);
      return { bg, image, owner, darkened };
    };
    let pictureText = new WeakSet();
    const close = (a, b) => Math.abs(a[0] - b[0]) + Math.abs(a[1] - b[1]) + Math.abs(a[2] - b[2]) < 0.03;

    // Pictures, video and canvases big enough to carry text, in page coordinates; read again at
    // most twice a second.
    let pictures = null;
    let picturesAt = -1e9;
    const largePictures = () => {
      if (pictures && now() - picturesAt < 500) return pictures;
      picturesAt = now();
      pictures = [];
      const all = document.querySelectorAll('img, video, canvas');
      // The first few hundred: a page with more is a gallery, not text over pictures.
      for (let i = 0; i < all.length && i < 300; i++) {
        const m = all[i];
        const r = m.getBoundingClientRect();
        // One that shows nothing (a closed overlay's player) carries no text.
        if (r.width >= 120 && r.height >= 80 && (!m.checkVisibility || m.checkVisibility({ visibilityProperty: true, opacityProperty: true }))) pictures.push([m, r.left + scrollX, r.top + scrollY, r.right + scrollX, r.bottom + scrollY]);
      }
      return pictures;
    };
    // Whether the element's text lies on a picture: one overlaps it, and no box of its own color
    // sits between them (`owner` holds the picture too).
    const overPicture = (el, owner) => {
      const list = largePictures();
      if (!list.length) return false;
      const r = el.getBoundingClientRect();
      if (!r.width || !r.height) return false;
      const x1 = r.left + scrollX, y1 = r.top + scrollY, x2 = r.right + scrollX, y2 = r.bottom + scrollY;
      for (const [m, a, b, c, d] of list) {
        if (x1 >= c || x2 <= a || y1 >= d || y2 <= b) continue;
        if (el.contains(m) || m.contains(el)) continue;
        if (owner && !owner.contains(m)) continue;
        return true;
      }
      return false;
    };

    // An inline SVG drawn in color is a logo or an illustration: it keeps its colors. One in
    // greys is an icon; where its shapes would vanish on the dark page they flip like text.
    const colorful = (paint, depth = 0) => {
      const c = parseColor(paint);
      if (c) return c[3] >= 0.5 && Math.max(c[0], c[1], c[2]) - Math.min(c[0], c[1], c[2]) >= SVG_CHROMA;
      const ref = /url\(["']?[^"')#]*#([^"')]+)/.exec(paint || '');
      const target = ref && document.getElementById(ref[1]);
      if (!target) return false;
      for (const stop of target.querySelectorAll('stop')) {
        const s = parseColor(getComputedStyle(stop).stopColor);
        if (s && s[3] >= 0.5 && Math.max(s[0], s[1], s[2]) - Math.min(s[0], s[1], s[2]) >= SVG_CHROMA) return true;
      }
      return depth < 2 && target.localName === 'pattern' && coloredSVG(target, depth + 1);
    };
    const SHAPES = 'path, rect, circle, ellipse, polygon, polyline, line, text, use';
    const coloredSVG = (svg, depth = 0) => {
      const shapes = svg.querySelectorAll(SHAPES);
      for (let i = 0; i < shapes.length && i < SVG_SHAPES; i++) {
        const style = getComputedStyle(shapes[i]);
        if (colorful(style.fill, depth) || colorful(style.stroke, depth)) return true;
      }
      return false;
    };
    const icon = (svg, up) => {
      if (up.image || coloredSVG(svg)) return;
      const paints = [];
      let vanishes = false;
      const shapes = svg.querySelectorAll(SHAPES);
      for (let i = 0; i < shapes.length && i < 200; i++) {
        const shape = shapes[i];
        if (shape.closest('defs, mask, clipPath, pattern, symbol, marker')) continue;
        const style = getComputedStyle(shape);
        for (const prop of ['fill', 'stroke']) {
          const value = style[prop];
          // currentColor follows the text, which is already right.
          if (!value || value === 'none' || value === style.color) continue;
          const c = parseColor(value);
          if (!c || c[3] === 0) continue;
          if (contrast(over(c, up.bg), up.bg) < 3) vanishes = true;
          paints.push([shape, prop, c]);
        }
      }
      if (!vanishes) return;
      const marks = new Map();
      for (const [shape, prop, c] of paints) {
        const L = toLab(c)[0];
        const mapped = mapRGBA((toLight ? L > LF_T : L < FG_T) ? 'f' : 'b', c);
        if (mapped === c) continue;
        const list = marks.get(shape) || [];
        list.push(token(prop + ':' + css(mapped) + ' !important'));
        marks.set(shape, list);
      }
      for (const [shape, list] of marks) writes.push([shape, list.join(' ')]);
      if (marks.size) stats.icons++;
    };

    // MARK: Black-and-white logos

    // Safari inverts simple black-and-white logos after a histogram check; so does Plain, for the
    // pictures it can read: a mark in greys only (no color), dark (toward light: a white one), on
    // a transparent ground, that would vanish on the converted page (under 3:1 against what is
    // behind it). Read off a small
    // copy (LOGO_SAMPLE pixels across) once per address, the page's own picture first; another
    // origin's is read again with CORS, which most image servers allow. Photos and colored logos
    // never qualify; a picture Plain can't read stays as made.
    const logoVerdicts = new Map(); // address -> the mark's color when it is one, else false
    const logoWaiting = new WeakMap(); // a picture still loading -> the walk that waits for it
    const logoQueue = [];
    let logoRunning = false;
    // A read in flight belongs to one walk: switching off or walking again starts a new
    // generation, and an older read's verdict is never applied.
    let logoGeneration = 0;
    let logoReads = 0; // pictures read for this direction (`stats.logosRead` counts them all)
    const logo = (el, bg, address) => {
      logoQueue.push([el, bg, address, logoGeneration]);
      if (!logoRunning) runLogos();
    };
    const runLogos = async () => {
      logoRunning = true;
      while (logoQueue.length) {
        const [el, bg, address, generation] = logoQueue.shift();
        if (!enabled || !el.isConnected || generation !== logoGeneration) continue;
        try { await judgeLogo(el, bg, address, generation); } catch (e) {}
      }
      logoRunning = false;
    };
    const judgeLogo = async (el, bg, address, generation) => {
      const img = address ? null : el;
      if (img && (!img.complete || !img.naturalWidth)) {
        // Not loaded yet (lazy, or still on its way): looked at once it is.
        if (logoWaiting.get(img) !== generation) {
          logoWaiting.set(img, generation);
          img.addEventListener('load', () => {
            if (logoWaiting.get(img) === generation) logoWaiting.delete(img);
            if (enabled && img.isConnected && generation === logoGeneration) logo(img, bg, null);
          }, { once: true });
        }
        return;
      }
      const r = el.getBoundingClientRect();
      if (r.width < 8 || r.height < 8 || r.width > LOGO_MAX_W || r.height > LOGO_MAX_H) return;
      let src;
      try { src = address ? new URL(address, document.baseURI).href : (img.currentSrc || img.src); } catch (e) { return; }
      if (!src) return;
      let ink = logoVerdicts.get(src);
      if (ink === undefined) {
        if (logoReads >= LOGO_READS) return;
        logoReads++;
        stats.logosRead++;
        ink = await readLogo(img, src, r);
        logoVerdicts.set(src, ink);
      }
      // Still the same walk and the same picture (a page may swap a picture while it is read).
      if (!ink || !enabled || !el.isConnected || generation !== logoGeneration || contrast(ink, bg) >= LOGO_VANISH) return;
      if (address ? !getComputedStyle(el).backgroundImage.includes(src) : (img.currentSrc || img.src) !== src) return;
      writes.push([el, token('filter:invert(' + LOGO_INVERT + ') !important')]);
      timed(write);
      stats.logos++;
    };
    // One picture read per idle period: a read never holds a frame.
    const idleTime = () => new Promise((resolve) => idle(resolve));
    let logoCanvas = null;
    const pixels = (source, w, h) => {
      const t = now();
      try {
        if (!logoCanvas) logoCanvas = new OffscreenCanvas(w, h).getContext('2d', { willReadFrequently: true });
        const g = logoCanvas;
        g.canvas.width = w; g.canvas.height = h;
        g.drawImage(source, 0, 0, w, h);
        return g.getImageData(0, 0, w, h).data; // throws for a picture another origin won't share
      } finally { const t2 = now() - t; stats.logoMs += t2; stats.logoMax = Math.max(stats.logoMax, t2); cost += t2; }
    };
    // An SVG picture is judged from its source, never drawn: rasterizing an SVG on the main
    // thread costs milliseconds where a PNG costs microseconds. Its paints must all be greys
    // without white (no colors, no embedded pictures); no paint at all means SVG's default black.
    const isSVG = (src) => /^data:image\/svg\+xml/i.test(src) || /\.svg(?:[?#]|$)/i.test(src);
    const svgSource = async (src) => {
      if (src.startsWith('data:')) {
        const comma = src.indexOf(',');
        const body = src.slice(comma + 1);
        try { return /;base64/i.test(src.slice(0, comma)) ? atob(body) : decodeURIComponent(body); } catch (e) { return null; }
      }
      let other;
      try { other = new URL(src).origin !== location.origin; } catch (e) { return null; }
      try {
        const response = await fetch(src, { mode: other ? 'cors' : 'same-origin', credentials: other ? 'omit' : 'same-origin' });
        const text = response.ok ? await response.text() : null;
        return text && text.length <= 65536 ? text : null;
      } catch (e) { return null; }
    };
    const PAINT = /(?:^|[\s;"'{])(?:fill|stroke|stop-color)\s*[=:]\s*["']?([^"';>}\n]+)/gi;
    const svgMarkColor = (text) => {
      const t = now();
      try {
        if (/<(image|foreignObject)\b/i.test(text)) return false;
        let r = 0, g = 0, b = 0, n = 0;
        for (const m of text.matchAll(PAINT)) {
          const value = m[1].trim().toLowerCase();
          if (value === 'none' || value === 'transparent' || value.startsWith('url(') || value === 'inherit') continue;
          const c = value === 'currentcolor' ? [0, 0, 0, 1] : parseColor(value);
          if (!c || c[3] === 0) continue;
          if (chroma(c) >= SVG_CHROMA || (toLight ? luminance(c) < 0.4 : luminance(c) > 0.6)) return false;
          r += c[0]; g += c[1]; b += c[2]; n++;
        }
        return n ? [r / n, g / n, b / n, 1] : [0, 0, 0, 1];
      } finally { const t2 = now() - t; stats.logoMs += t2; cost += t2; }
    };
    const readLogo = async (img, src, rect) => {
      if (isSVG(src)) {
        const text = await svgSource(src);
        return text ? svgMarkColor(text) : false;
      }
      const sample = (nw, nh) => {
        if (!nw || !nh) { nw = rect.width; nh = rect.height; }
        const k = Math.min(1, LOGO_SAMPLE / Math.max(nw, nh));
        return [Math.max(1, Math.round(nw * k)), Math.max(1, Math.round(nh * k))];
      };
      let data = null;
      if (img) {
        // Decoded off the main thread first, so the draw below only scales it.
        try { await img.decode(); } catch (e) {}
        await idleTime();
        // Drawn only while it still shows `src`: a picture swapped meanwhile (one already loaded
        // shows at once) would give its verdict to this address. Else a copy of `src` is read.
        if ((img.currentSrc || img.src) === src) {
          try { data = pixels(img, ...sample(img.naturalWidth, img.naturalHeight)); } catch (e) {}
        }
      }
      if (!data) {
        const copy = new Image();
        let other = false;
        try { other = !/^(data|blob):/.test(src) && new URL(src).origin !== location.origin; } catch (e) {}
        if (other) copy.crossOrigin = 'anonymous';
        copy.src = src;
        try { await copy.decode(); } catch (e) { return false; }
        await idleTime();
        try { data = pixels(copy, ...sample(copy.naturalWidth, copy.naturalHeight)); } catch (e) { return false; }
      }
      return markColor(data);
    };
    // The color of a black-and-white mark on a transparent ground, or false: at least 15% of the
    // picture see-through, the rest greys (under 4% colored) with little white in it.
    const markColor = (data) => {
      // `light`: the pixels on the wrong side for a mark that would vanish (white ones toward
      // dark, black ones toward light).
      let total = 0, clear = 0, solid = 0, colored = 0, light = 0, r = 0, g = 0, b = 0, w = 0;
      for (let i = 0; i < data.length; i += 4) {
        total++;
        const a = data[i + 3];
        if (a < 26) { clear++; continue; }
        solid++;
        const R = data[i], G = data[i + 1], B = data[i + 2];
        if (a > 128 && Math.max(R, G, B) - Math.min(R, G, B) > 40) colored++;
        if (toLight ? R + G + B < 165 : R + G + B > 600) light++;
        const k = a / 255;
        r += R * k; g += G * k; b += B * k; w += k;
      }
      if (clear < total * LOGO_CLEAR || solid < total * 0.02 || colored > solid * LOGO_COLORED || light > solid * LOGO_WHITE) return false;
      return [r / w / 255, g / w / 255, b / w / 255, 1];
    };

    // The walk over the document: top first, in budgets, then idle slices; new content queued.
    let info = new WeakMap();
    let above = new WeakMap(); // backgrounds behind elements never checked (ancestors of added content)
    let seen = new WeakSet();
    let queue = [];
    let walk = null; // { root, el }
    const rootInfo = { bg: PAGE_BG, image: false, owner: null, darkened: true };
    // The parent in the composed tree: a host's own children sit on the slot that shows them,
    // a shadow tree's top elements on their host.
    const parentOf = (el) => el.assignedSlot || el.parentElement || (el.parentNode && el.parentNode.host) || null;
    const infoAbove = (el) => {
      const parent = parentOf(el);
      if (!parent) return rootInfo;
      const known = info.get(parent) || above.get(parent);
      if (known) return known;
      // A subtree added later: the backgrounds above it, outermost first, from the nearest
      // ancestor already known. Remembered, so its siblings don't walk the chain again.
      const chain = [];
      let result = rootInfo;
      for (let p = parent; p; p = parentOf(p)) {
        const k = info.get(p) || above.get(p);
        if (k) { result = k; break; }
        chain.unshift(p);
      }
      for (const p of chain) {
        const cs = getComputedStyle(p);
        const c = parseColor(cs.backgroundColor);
        let bg = result.bg, image = result.image, owner = result.owner, darkened = result.darkened;
        if (c && c[3] > 0) {
          const m = mapRGBA('b', c);
          bg = over(m, bg);
          if (m[3] > 0.9) {
            image = false;
            owner = p;
            const o = cs.getPropertyValue('--plain-o-bg');
            const original = o && parseColor(o.trim());
            darkened = m !== c || (!!original && !close(original, c) && close(mapRGBA('b', original), c));
          }
        }
        if (cs.backgroundImage !== 'none' && cs.backgroundImage.includes('url(')) image = true;
        result = { bg, image, owner, darkened };
        above.set(p, result);
        stats.chained++;
      }
      return result;
    };
    // The next element in document order, through open shadow roots: a host's shadow tree
    // first, then its own children (the ones its slots show).
    const following = (el, root, descend) => {
      if (descend) {
        const shadow = el.shadowRoot;
        if (shadow && shadowRoots.has(shadow) && shadow.firstElementChild) return shadow.firstElementChild;
        if (el.firstElementChild) return el.firstElementChild;
      }
      while (el && el !== root) {
        if (el.nextElementSibling) return el.nextElementSibling;
        const parent = el.parentElement;
        if (parent) { el = parent; continue; }
        const scope = el.parentNode;
        if (!scope || scope === root || !scope.host) return null;
        // Out of a shadow tree: on to the host's own children.
        if (scope.host.firstElementChild) return scope.host.firstElementChild;
        el = scope.host;
      }
      return null;
    };
    // Where a walk starts: an element, or a shadow root's first element.
    const startOf = (root) => root.nodeType === 11 ? root.firstElementChild : root;
    // Works until `deadline`; true when nothing is left.
    const step = (deadline) => {
      let n = 0;
      for (;;) {
        if (!walk) {
          const root = queue.shift();
          if (!root) return true;
          if (!root.isConnected || !startOf(root)) continue;
          walk = { root, el: startOf(root) };
        }
        let el = walk.el;
        if (!el.isConnected) {
          walk.el = walk.root.isConnected ? startOf(walk.root) : null;
          if (!walk.el) walk = null;
          continue;
        }
        while (el) {
          let descend = true;
          if (!seen.has(el)) {
            seen.add(el);
            const mine = check(el, infoAbove(el));
            if (mine) {
              info.set(el, mine);
              const shadow = el.shadowRoot;
              if (shadow) { if (!shadowRoots.has(shadow)) addRoot(shadow, deadline); }
              else if (el.localName.includes('-') && pendingHosts.size < 2000) pendingHosts.add(el);
            } else descend = false;
          } else if (!info.has(el)) descend = false;
          el = following(el, walk.root, descend);
          if (++n % 16 === 0 && now() > deadline) { if (el) { walk.el = el; return false; } }
        }
        walk = null;
      }
    };
    const idle = window.requestIdleCallback
      ? (fn) => requestIdleCallback(fn, { timeout: 150 })
      : (fn) => setTimeout(() => fn(null), 16);
    let pumping = false;
    const pump = () => {
      if (pumping) return;
      pumping = true;
      idle((deadline) => {
        pumping = false;
        if (!enabled) return;
        const budget = deadline ? Math.max(1, Math.min(SLICE_MS, deadline.timeRemaining())) : SLICE_MS;
        // The page's own pending style work, done before the slice's first read: WebKit would do
        // it for the next frame anyway, so it is kept apart from the engine's time.
        const t = now();
        if (document.body) getComputedStyle(document.body).color;
        stats.styleMs += now() - t;
        stats.slices++;
        const done = timed(() => { const d = step(now() + budget); write(); return d; }, 'patchMs');
        if (!done) pump();
        else if (stats.firstPatchDone < 0) stats.firstPatchDone = now();
      });
    };

    // Content and style sheets a page adds or changes, in batches.
    let observer = null;
    const OBSERVED = {
      childList: true, subtree: true, characterData: true, attributes: true,
      attributeFilter: ['style', 'class', 'bgcolor', 'color', 'fill', 'stroke', 'media', 'disabled', 'rel', 'src', 'srcset'],
    };
    let addedRoots = [];
    const changedElements = new Set();
    const inlineSeen = new WeakMap();
    const classRechecks = new WeakMap();
    const trailingRecheck = new WeakSet();
    // The color part of an element's inline style, to tell a color change from an animation.
    const inlineColors = (el) => {
      const text = el.getAttribute('style') || '';
      if (!ROLE_HINT.test(text)) return '';
      return parseDeclarations(text).filter(([p]) => p.startsWith('--') || LONGHANDS[p] || roleOf(p)).map((d) => d.join(':')).join(';');
    };
    let sheetsDirty = false;
    let flushTimer = 0;
    let lastSheetCheck = 0;
    const later = () => {
      if (flushTimer) return;
      const run = () => { flushTimer = 0; if (enabled) timed(flush); };
      flushTimer = document.readyState === 'loading' ? requestAnimationFrame(run) : setTimeout(run, WATCH_DELAY);
    };
    const flush = () => {
      const start = now();
      stats.flushes++;
      if (sheetsDirty || start - lastSheetCheck > SHEET_CHECK) {
        lastSheetCheck = start;
        const dirty = sheetsDirty;
        sheetsDirty = false;
        if (dirty || sheetsChanged()) { timed(() => syncSheets(2 * SLICE_MS), 'rewriteMs'); groundDirty = true; }
      }
      for (let el of changedElements) {
        if (!el.isConnected) continue;
        // A shape is fixed from its SVG as a whole: the SVG gets the look.
        if (el.ownerSVGElement) { const svg = el.closest('svg'); if (svg) el = svg; }
        // Everything below it was judged against its old colors: all of it gets another look.
        // In a small subtree (a component) the fixes come off first, so the new styles are
        // read as the site wrote them; on a large one (a theme class on the body) they stay
        // until replaced, so nothing flashes, and the new look adds to them.
        const inside = below(el);
        const fresh = inside.length < 300;
        if (el.hasAttribute(ATTR)) el.removeAttribute(ATTR);
        seen.delete(el);
        info.delete(el);
        above.delete(el);
        for (const d of inside) {
          if (fresh && d.hasAttribute(ATTR)) d.removeAttribute(ATTR);
          seen.delete(d);
          info.delete(d);
          above.delete(d);
        }
        queue.unshift(el);
        stats.rechecked++;
      }
      changedElements.clear();
      if (addedRoots.length) { queue.push(...addedRoots); addedRoots = []; }
      if (pendingHosts.size) checkHosts();
      // The elements wait for idle time: by then WebKit has restyled the page for its next frame
      // (new twins included), so reading styles costs the engine nothing extra.
      if (queue.length || walk) pump();
      // After the slice that looks at the changed elements again (idle work runs in order), so
      // the root and the body are read with their fixes brought up to date.
      if (groundDirty) { groundDirty = false; groundLater(); }
    };
    const watch = () => {
      if (observer) return;
      observer = new MutationObserver((records) => {
        // While off nothing is kept: turning back on walks the whole page again.
        if (!enabled) return;
        for (const r of records) {
          if (r.type === 'childList') {
            if (r.target.localName === 'style') sheetsDirty = true;
            for (const n of r.addedNodes) {
              if (n.nodeType !== 1) continue;
              const tag = n.localName;
              if (tag === 'style' || tag === 'link') sheetsDirty = true;
              else addedRoots.push(n);
            }
            if (r.removedNodes.length) for (const n of r.removedNodes) if (n.localName === 'style' || n.localName === 'link') sheetsDirty = true;
          } else if (r.type === 'characterData') {
            if (r.target.parentNode && r.target.parentNode.localName === 'style') sheetsDirty = true;
          } else {
            const t = r.target;
            if (t === document.body || t === document.documentElement) groundDirty = true;
            if (r.attributeName === 'src' || r.attributeName === 'srcset') {
              // A picture that shows something else now is judged again as a logo: an inversion
              // made for the old one comes off at once (before the next frame), so a photo
              // swapped in never shows inverted.
              if (t.localName === 'img' && seen.has(t)) {
                if (t.hasAttribute(ATTR)) t.removeAttribute(ATTR);
                changedElements.add(t);
              }
              continue;
            }
            if (t.localName === 'link' || t.localName === 'style') sheetsDirty = true;
            // A new class is styled by the twins already; the element needs another look only
            // when it carries a fix that may now be stale, or when another origin's sheet could
            // style it out of the twins' reach.
            else if (r.attributeName === 'style') {
              // Pages animate inline styles (transforms, opacity) every frame; only a change of
              // the colors in it needs a look.
              const key = inlineColors(t);
              if (key !== (inlineSeen.get(t) || '')) { inlineSeen.set(t, key); changedElements.add(t); }
            } else if (r.attributeName !== 'class') changedElements.add(t);
            else if (stats.unreadable || t.hasAttribute(ATTR) || t.querySelector('[' + ATTR + ']')) {
              // At most once a second per element: some pages toggle classes every frame.
              // with one last look when the burst is over.
              const wait = 1000 - (now() - (classRechecks.get(t) || -1e9));
              if (wait <= 0) { classRechecks.set(t, now()); changedElements.add(t); }
              else if (!trailingRecheck.has(t)) {
                trailingRecheck.add(t);
                setTimeout(() => {
                  trailingRecheck.delete(t);
                  if (!enabled || !t.isConnected) return;
                  classRechecks.set(t, now());
                  changedElements.add(t);
                  later();
                }, wait);
              }
            }
          }
        }
        later();
      });
      observer.observe(document.documentElement, OBSERVED);
      for (const root of shadowRoots.keys()) observer.observe(root, OBSERVED);
      // A style sheet's load event doesn't bubble; captured here, it brings the sheet in at once.
      // A picture that loads late (lazy images) may now lie under text checked before it had a
      // size: that text gets another look.
      document.addEventListener('load', (e) => {
        const t = e.target;
        if (!t || !t.localName) return;
        if (t.localName === 'link') { sheetsDirty = true; later(); return; }
        if (t.localName !== 'img' || !enabled) return;
        pictures = null;
        const r = t.getBoundingClientRect();
        if (r.width < 120 || r.height < 80) return;
        let a = t.parentElement;
        for (let i = 0; a && i < 6 && !/\S/.test(a.textContent); i++) a = a.parentElement;
        if (!a || a === document.body || a === document.documentElement) return;
        for (const el of a.querySelectorAll('*')) if (seen.has(el) && hasText(el)) changedElements.add(el);
        later();
      }, true);
    };

    // A page that replaces its adopted style sheets, or adds rules with insertRule, changes no
    // DOM. There is no event for either, so the next scroll or touch checks (throttled, with one
    // last check after a burst; the listeners are passive and never delay scrolling).
    let keeping = false;
    const keep = () => {
      if (keeping) return;
      keeping = true;
      let trailing = 0;
      let last = 0;
      const check = () => {
        if (!enabled) return;
        const wait = SHEET_CHECK - (Date.now() - last);
        if (wait > 0) {
          if (!trailing) trailing = setTimeout(() => { trailing = 0; check(); }, wait);
          return;
        }
        last = Date.now();
        timed(() => { adopt(); if (sheetsChanged()) syncSheets(2 * SLICE_MS); }, 'rewriteMs');
        if (pendingHosts.size) timed(checkHosts);
      };
      addEventListener('scroll', check, { passive: true, capture: true });
      addEventListener('pointerdown', check, { passive: true, capture: true });
    };

    // MARK: Judging

    // The state for the app (the indicator, Site Settings, the suggestion), with the choice this
    // page holds: the app corrects a page that kept an old choice (one restored from the
    // back-forward cache, one that loaded before a change), and the document's token.
    // The points of the screen the checks look at: the center and the four quarter points.
    const POINTS = [[0.5, 0.5], [0.25, 0.25], [0.75, 0.25], [0.25, 0.75], [0.75, 0.75]];
    let postedTo = '';
    // The converted page's own ground (its root background as converted), for the area past the
    // page's edges: a page keeps its tint there too.
    let ground = PAGE_BG;
    const post = (state, force) => {
      if (TOP) return;
      const shown = state === '\#(DarkPagesState.converted.rawValue)' ? ground.slice(0, 3).map((x) => Math.round(x * 255)) : null;
      const to = want() + (shown ? shown.join(',') : '');
      if (state === posted && to === postedTo && !force) return;
      posted = state;
      postedTo = to;
      try { webkit.messageHandlers.\#(DarkPages.handlerName).postMessage({ state, mode, own, doc: DOC, to: want(), ground: shown }); } catch (e) {}
    };
    // What the page says about its schemes. `only dark` is a site's way of saying "never lighten
    // me", as `only light` says "never darken me"; dark alone (no light) makes the browser's own
    // canvas and default text dark, so a page with no background of its own is a dark page.
    const metaScheme = () => {
      const meta = document.querySelector('meta[name="color-scheme" i]');
      return ((meta && meta.content) || '').toLowerCase();
    };

    // A page that is dark for what it shows, not by design: a player, a map, a game, a canvas or
    // WebGL app, a code editor (one of them over MEDIA_ONE of the screen), or a screen of pictures
    // (a photo viewer, a gallery: pictures at MEDIA_POINTS of the five points the checks look
    // at). Its dark is part of the content and stays; pictures themselves are never changed
    // either way. A hero across a wide screen is not a gallery: it covers three of the points
    // (the center and the top two), and the page under it decides; where one picture covers
    // more (a short, wide screen with the keyboard up), it is a viewer only on a page with
    // nothing to scroll to, and a gallery shows at least three different pictures, or two on a
    // page with a third of their size (an article can open on two illustrations; a gallery of
    // large pictures goes on in rows of them). Layout reads only, of the first MEDIA_READ such
    // elements.
    const CONTENT = 'video, canvas, embed, object, model, .monaco-editor, .cm-editor, .CodeMirror, .ace_editor, [role="application"]';
    const PICTURES = new Set(['img', 'picture', 'video', 'canvas']);
    const SHOWN = { visibilityProperty: true, opacityProperty: true };
    // What shows at a point: the topmost element there that shows anything. One that takes taps
    // but is faded out or hidden (a closed overlay's player) is looked through, a few deep.
    const shownAt = (x, y) => {
      const el = document.elementFromPoint(x, y);
      if (!el || !el.checkVisibility || el.checkVisibility(SHOWN)) return el;
      const under = document.elementsFromPoint(x, y);
      for (let i = 1; i < under.length && i < 8; i++) if (under[i].checkVisibility(SHOWN)) return under[i];
      return null;
    };
    const byContent = () => {
      const w = innerWidth, h = innerHeight, view = w * h;
      if (!view) return false;
      let pictures = 0;
      const different = new Set();
      for (const [fx, fy] of POINTS) {
        const el = shownAt(w * fx, h * fy);
        if (el && PICTURES.has(el.localName)) { pictures++; different.add(el); }
      }
      if (pictures >= MEDIA_POINTS) {
        if (different.size >= 3 || document.documentElement.scrollHeight <= h * 1.5) return true;
        if (different.size === 2) {
          // A third picture of their size that goes on from them (within their own gap and room
          // for a caption) and shows: a row of a gallery. A hidden one, or one further down (an
          // article's next illustration, after its prose), is not.
          const [a, b] = [...different].map((el) => el.getBoundingClientRect());
          const gap = (p, q) => Math.max(0, Math.max(p.left, q.left) - Math.min(p.right, q.right), Math.max(p.top, q.top) - Math.min(p.bottom, q.bottom));
          const same = (p, q) => Math.abs(p.left - q.left) < 1 && Math.abs(p.top - q.top) < 1;
          const reach = gap(a, b) + a.height * GALLERY_GAP;
          const images = document.images;
          for (let i = 0; i < images.length && i < MEDIA_READ; i++) {
            const r = images[i].getBoundingClientRect();
            if (Math.abs(r.width - a.width) > a.width * 0.1 || Math.abs(r.height - a.height) > a.height * 0.1) continue;
            if (same(r, a) || same(r, b) || Math.min(gap(r, a), gap(r, b)) > reach) continue;
            if (images[i].checkVisibility && !images[i].checkVisibility(SHOWN)) continue;
            return true;
          }
        }
      }
      const all = document.querySelectorAll(CONTENT);
      for (let i = 0; i < all.length && i < MEDIA_READ; i++) {
        const m = all[i];
        const r = m.getBoundingClientRect();
        const area = Math.max(0, Math.min(r.right, w) - Math.max(r.left, 0)) * Math.max(0, Math.min(r.bottom, h) - Math.max(r.top, 0));
        if (!area) continue;
        // One that takes its place but shows nothing (a closed overlay's player) doesn't count.
        if (m.checkVisibility && !m.checkVisibility(SHOWN)) continue;
        if (area >= view * MEDIA_ONE) return true;
      }
      return false;
    };

    // Rules that apply in dark mode, in the style sheets this page can read: its own, the
    // ones they import, and its adopted ones. Another origin's sheet throws, and is skipped.
    const DARK_QUERY = /prefers-color-scheme\s*:\s*dark/;
    const hasDarkRules = () => {
      let read = 0;
      const visitSheet = (s) => {
        if (s.media && DARK_QUERY.test(s.media.mediaText)) return true;
        let rules = null;
        try { rules = s.cssRules; } catch (e) { return false; }
        return rules ? visit(rules) : false;
      };
      const visit = (rules) => {
        for (let i = 0; i < rules.length; i++) {
          const rule = rules[i];
          if (++read > MAX_RULES) return false;
          const type = rule.type;
          // Plain style rules (most of them) only matter when they nest others.
          if (type === 1) { if (rule.cssRules.length && visit(rule.cssRules)) return true; continue; }
          if (type === 4 && DARK_QUERY.test(rule.media.mediaText)) return true;
          if (type === 3) { if (rule.styleSheet && visitSheet(rule.styleSheet)) return true; continue; }
          if (rule.conditionText && DARK_QUERY.test(rule.conditionText)) return true;
          if (rule.cssRules && visit(rule.cssRules)) return true;
        }
        return false;
      };
      for (const s of document.styleSheets) {
        if (visitSheet(s)) return true;
        if (read > MAX_RULES) return false;
      }
      for (const s of document.adoptedStyleSheets) {
        if (!ours.has(s) && visitSheet(s)) return true;
      }
      return false;
    };

    // The same scan, resumable: it yields after every rule so the light check can stop at its
    // slice's end and go on in the next task. Returns true for a dark rule.
    function* darkRuleScan() {
      let read = 0;
      function* visitSheet(s) {
        if (s.media && DARK_QUERY.test(s.media.mediaText)) return true;
        let rules = null;
        try { rules = s.cssRules; } catch (e) { return false; }
        return rules ? yield* visit(rules) : false;
      }
      function* visit(rules) {
        for (let i = 0; i < rules.length; i++) {
          const rule = rules[i];
          if (++read > MAX_RULES) return false;
          yield;
          const type = rule.type;
          if (type === 1) { if (rule.cssRules.length && (yield* visit(rule.cssRules))) return true; continue; }
          if (type === 4 && DARK_QUERY.test(rule.media.mediaText)) return true;
          if (type === 3) { if (rule.styleSheet && (yield* visitSheet(rule.styleSheet))) return true; continue; }
          if (rule.conditionText && DARK_QUERY.test(rule.conditionText)) return true;
          if (rule.cssRules && (yield* visit(rule.cssRules))) return true;
        }
        return false;
      }
      for (const s of Array.from(document.styleSheets)) {
        if (yield* visitSheet(s)) return true;
        if (read > MAX_RULES) return false;
      }
      for (const s of document.adoptedStyleSheets) {
        if (!ours.has(s) && (yield* visitSheet(s))) return true;
      }
      return false;
    }

    // The check, for a page shown as made (Off): whether it could be converted, read without
    // touching it (no guard, no twins, no sheet of Plain's). In dark colors that is the light
    // check (a light page with no dark design of its own), in light colors the dark check (a dark
    // page that isn't dark for what it shows). After load and a beat (CHECK_DELAY), only while
    // the page is visible, in slices of CHECK_SLICE ms. Stricter than `judge`: the root's
    // background and a sample of what shows must both be on the side to convert, so a page this
    // passes is converted when the user turns it on. Any change of choice cancels it.
    let checkRun = 0;
    let checkPending = 0; // the run in flight, 0 when none
    const MEDIA = new Set(['img', 'video', 'canvas', 'picture', 'svg', 'iframe', 'embed', 'object']);
    // What shows at (x, y): the first opaque background up its ancestors (resumable, one style
    // read per step), as 'light', 'dark' or 'mid' (a mid grey or a color: neither); a picture
    // counts as neither too ('media'). `canvas`: what a point with no background shows.
    function* sampleAt(x, y, canvas) {
      let el = shownAt(x, y);
      for (let depth = 0; el && depth < 40; depth++, el = el.parentElement) {
        if (MEDIA.has(el.localName)) return 'media';
        const cs = getComputedStyle(el);
        const c = parseColor(cs.backgroundColor);
        if (c && c[3] >= 0.5) { const l = luminance(c); return l >= LIGHT ? 'light' : l < DARK ? 'dark' : 'mid'; }
        if (cs.backgroundImage && cs.backgroundImage.includes('url(')) return 'media';
        yield;
      }
      return canvas;
    }
    // The center and the four quarter points: whether enough of what shows is `side`. A picture
    // is neither light nor dark, so it leaves the vote: on a wide screen a full-width picture
    // covers most points, and the page around it decides.
    function* mostly(side, canvas) {
      const w = innerWidth, h = innerHeight;
      let count = 0, shown = 0;
      for (const [fx, fy] of POINTS) {
        const s = yield* sampleAt(w * fx, h * fy, canvas);
        if (s !== 'media') shown++;
        if (s === side) count++;
        yield;
      }
      return shown >= 2 && count >= Math.min(LIGHT_SAMPLES, shown);
    }
    // The whole light check, resumable: it yields after every sample and every rule, and returns
    // whether the page could be darkened (light, no dark design of its own).
    function* lightCheck() {
      if (/\b(dark|only)\b/.test(metaScheme())) return false;
      const rootStyle = getComputedStyle(document.documentElement);
      if (/\b(dark|only)\b/.test(rootStyle.colorScheme || '')) return false;
      let color = parseColor(rootStyle.backgroundColor);
      if ((!color || color[3] < 0.5) && document.body) color = parseColor(getComputedStyle(document.body).backgroundColor);
      if (color && color[3] >= 0.5 && luminance(color) < LIGHT) return false;
      yield;
      if (!(yield* mostly('light', 'light'))) return false;
      return !(yield* darkRuleScan());
    }
    // The dark check, its mirror: whether the page could be lightened. It is shown in light
    // colors, so a site with a light design is showing it: a page that is still dark here was
    // made only in dark (no scan of its rules is needed), unless it is dark for what it shows.
    function* darkCheck() {
      const rootStyle = getComputedStyle(document.documentElement);
      const scheme = rootStyle.colorScheme || '';
      if (onlyDark(metaScheme()) || onlyDark(scheme)) return false;
      let color = parseColor(rootStyle.backgroundColor);
      if ((!color || color[3] < 0.5) && document.body) color = parseColor(getComputedStyle(document.body).backgroundColor);
      const none = !color || color[3] < 0.5;
      if (none ? !(darkAlone(metaScheme()) || darkAlone(scheme)) : luminance(color) >= DARK) return false;
      yield;
      // The root's background (or the dark scheme's canvas) shows wherever nothing covers it.
      if (!(yield* mostly('dark', 'dark'))) return false;
      yield;
      return !byContent();
    }
    // Forgets a check in flight (a change of choice or of colors): the next render starts anew.
    const cancelCheck = () => { checkRun++; checkPending = 0; };
    const checkPage = () => {
      if (TOP || mode !== 'off' || could !== null || (checkPending && checkPending === checkRun)) return;
      const run = ++checkRun;
      checkPending = run;
      const current = () => run === checkRun && mode === 'off';
      const finish = (value) => { if (!current()) return; checkPending = 0; could = value; render(); };
      let scan = null;
      // One slice of at most CHECK_SLICE ms; a hidden page waits until it shows again.
      const slice = () => {
        if (!current()) return;
        if (document.visibilityState === 'hidden') {
          document.addEventListener('visibilitychange', slice, { once: true });
          return;
        }
        if (!document.body) return finish(false);
        if (!scan) scan = toLight ? darkCheck() : lightCheck();
        const end = now() + CHECK_SLICE;
        let result = null;
        timed(() => {
          for (;;) {
            const r = scan.next();
            if (r.done) { result = r.value === true; return; }
            if (now() > end) return;
          }
        });
        if (result === null) setTimeout(slice, 0); else finish(result);
      };
      const later = () => setTimeout(slice, CHECK_DELAY);
      if (document.readyState === 'complete') later(); else addEventListener('load', later, { once: true });
    };

    // Toward dark: 'native' when the page has a dark design, asks never to be darkened, is
    // already dark, or shows a background color Plain can't read; 'convert' when its background
    // is light. Toward light, the mirror: 'convert' when its background is dark (it is shown in
    // light colors, so a light design would be showing), 'native' when it is light, asks never
    // to be lightened (`only dark`), or is dark for what it shows (`byContent`).
    let noBackground = false;
    // The page's own root background as it is now, for a page already converted: a later view
    // (a single-page app's) may bring one where there was none, or drop it. Where Plain's own
    // background is on the root (`noBackground`), the site's shows as a twin's (its value rides
    // in --plain-o-bg) or as a color that isn't Plain's; else the body's, which then shows as
    // the page's once Plain's is off the root (`render`).
    const followGround = () => {
      let color = null;
      if (noBackground) {
        const cs = getComputedStyle(document.documentElement);
        const c = parseColor(cs.backgroundColor);
        const o = cs.getPropertyValue('--plain-o-bg').trim();
        const original = o && parseColor(o);
        if (original ? original[3] >= 0.5 : c && c[3] >= 0.5 && !close(c, PAGE_BG)) color = original || c;
        else if (document.body) color = ownBackground(document.body);
      } else color = rootColor();
      if (color && color[3] < 0.5) color = null;
      noBackground = !color;
      ground = color ? over(mapRGBA('b', color), PAGE_BG) : PAGE_BG;
    };
    // Looked at in idle time (styles are settled by then, so the read costs nothing extra), once
    // per burst, when the page's sheets or its root's or body's class or style change.
    let groundQueued = false, groundDirty = false;
    const groundLater = () => {
      if (groundQueued || TOP || !enabled || verdict !== 'convert') return;
      groundQueued = true;
      idle(() => {
        groundQueued = false;
        if (!enabled || verdict !== 'convert' || !document.body) return;
        timed(() => {
          const was = noBackground, before = css(ground);
          followGround();
          if (was !== noBackground || before !== css(ground)) render();
        });
      });
    };
    let rootScheme = null; // the root's own computed color-scheme, once it had to be read
    const declaresDark = () => /\b(dark|only)\b/.test(metaScheme()) || hasDarkRules();
    // The page's own background on `el`. A twin that set it carries the site's value in
    // --plain-o-bg, so it reads right with the twins on.
    const ownBackground = (el) => {
      const cs = getComputedStyle(el);
      const c = parseColor(cs.backgroundColor);
      const o = cs.getPropertyValue('--plain-o-bg').trim();
      const original = o && parseColor(o);
      if (original && c && c[3] > 0 && Math.abs(original[3] - c[3]) < 0.01 && close(mapRGBA('b', original), c)) return original;
      return c;
    };
    // The twins are built first (style sheets only, no style pass) and the page is read with
    // them on, so judging costs no style pass beyond the one the darkened first frame needs. A
    // page found native switches them off again in `render`.
    // The page's own background: the root's, else the body's (which the browser shows as the
    // page's when the root has none).
    const rootColor = () => {
      let color = ownBackground(document.documentElement);
      if (color && color[3] < 0.5 && document.body) color = ownBackground(document.body);
      return color;
    };
    const judge = () => timed(() => {
      let canvasDark = false;
      if (toLight) {
        const meta = metaScheme(), inline = document.documentElement.style.colorScheme || '';
        if (onlyDark(meta) || onlyDark(inline)) return 'native';
        timed(syncSheets, 'rewriteMs');
        // A rule names a dark scheme for the root: whether it applies (its media query, the
        // cascade) is the computed value's to say, read once, while Plain's own scheme is off.
        // Pages without such a rule (nearly all) are never read for it.
        if (base.disabled) rootScheme = null;
        if ((schemeOnly || schemeAlone) && rootScheme === null && base.disabled) {
          rootScheme = getComputedStyle(document.documentElement).colorScheme || '';
        }
        if (rootScheme === null ? schemeOnly : onlyDark(rootScheme)) return 'native';
        // A frame with no background of its own shows its page's, which is being lightened.
        canvasDark = darkAlone(meta) || darkAlone(inline) || (rootScheme === null ? schemeAlone : darkAlone(rootScheme)) || !!TOP;
      } else {
        if (declaresDark()) return 'native';
        timed(syncSheets, 'rewriteMs');
        if (schemeDark || /\b(dark|only)\b/.test(document.documentElement.style.colorScheme || '')) return 'native';
      }
      if (base.cssRules.length !== BASE_RULES) base.replaceSync(BASE);
      guard.disabled = true;
      setEnabled(true);
      const color = rootColor();
      if (!color) return 'native';
      noBackground = color[3] < 0.5;
      ground = noBackground ? PAGE_BG : over(mapRGBA('b', color), PAGE_BG);
      // No background of its own: the page shows on the browser's canvas, white unless the site
      // declared a dark scheme alone.
      const shown = noBackground ? (toLight && canvasDark ? 0 : 1) : luminance(color);
      if (!toLight) return shown >= LIGHT ? 'convert' : 'native';
      return shown < DARK && !byContent() ? 'convert' : 'native';
    }, 'judgeMs');

    // Darkens the page now: the top of the document in this frame, the rest in idle time, and
    // whatever the page adds later.
    let built = false;
    // Every element looked at again (fixes kept until each is checked, so nothing flashes).
    // `clean`: the fixes come off first (back on after being off, when the page may have
    // changed under them); the top of the page is redone at once so nothing shows undone.
    const rewalk = (clean) => {
      if (clean) clearMarks();
      logoGeneration++;
      seen = new WeakSet();
      walk = null;
      queue = [document.documentElement];
      sheetsDirty = true;
      later();
      pump();
    };
    const build = () => {
      const t0 = now();
      if (!queue.length && !walk && document.documentElement && !seen.has(document.documentElement)) queue.push(document.documentElement);
      timed(() => { step(now() + FIRST_MS); write(); }, 'patchMs');
      if (!stats.firstFrame) stats.firstFrame = { judge: stats.judgeMs, rewrite: stats.rewriteMs, elements: now() - t0, checked: stats.checked };
      pump();
      watch();
      keep();
      // Custom elements defined late attach their shadow roots after the walk met them.
      const hostChecks = () => { for (const t of LATE_HOST_CHECKS) setTimeout(() => { if (enabled && pendingHosts.size) timed(checkHosts); }, t); };
      if (document.readyState === 'complete') hostChecks(); else addEventListener('load', hostChecks, { once: true });
    };

    // Applies the current choice: darkened, the guard while judging, or nothing.
    // A frame follows the top page: nothing while the top is off or has a design of its own,
    // the guard while the top is still being judged.
    const parentState = () => {
      if (!TOP) return 'convert';
      try { return TOP.state; } catch (e) { return 'native'; }
    };
    const render = () => {
      const parent = parentState();
      const active = !off && parent !== 'native' && parent !== 'off';
      if (active || adopted) adopt();
      if (active && (verdict === null || parent === null)) {
        guard.disabled = false;
        setEnabled(false);
      } else {
        guard.disabled = true;
        const on = active && verdict === 'convert';
        if (on) {
          const text = BASE + (noBackground ? `html { background-color: ${PAGE_BG_CSS}; }` : '');
          if (base.cssRules.length !== BASE_RULES + (noBackground ? 1 : 0)) base.replaceSync(text);
          setEnabled(true);
          if (!built) { built = true; build(); } else if (rewalkNeeded) { rewalkNeeded = false; rewalk(true); timed(() => { step(now() + FIRST_MS); write(); }, 'patchMs'); }
          if (stats.firstDark < 0) stats.firstDark = now();
        } else if (enabled) {
          setEnabled(false);
          // A design of its own after all (it arrived late): nothing of Plain's stays on it.
          if (verdict === 'native') clearMarks();
        }
      }
      if (TOP) return;
      // Off: what the check found (a converted page turned off is known to be convertible). A
      // choice the page's colors don't show yet says nothing until they do.
      const offState = mode !== 'off' ? 'inactive'
        : could === true ? (own ? '\#(DarkPagesState.offForSite.rawValue)' : '\#(DarkPagesState.available.rawValue)')
        : could === false ? 'native' : 'inactive';
      post(off ? offState
        : verdict === 'convert' ? '\#(DarkPagesState.converted.rawValue)' : verdict === 'native' ? 'native' : 'inactive');
      if (off && could === null) checkPage();
      // Same-origin frames follow; frames that were there before the page turned dark get the
      // engine now.
      for (const [doc, follow] of followers) {
        if (!doc.defaultView) { followers.delete(doc); continue; }
        try { follow(); } catch (e) { followers.delete(doc); }
      }
      if (active && verdict !== 'native') askFrames();
    };
    const followers = new Map(); // a frame's document -> its engine's follow()
    const askFrames = () => {
      for (const f of document.getElementsByTagName('iframe')) {
        try {
          const w = f.contentWindow;
          if (w && w.__plainDarkFrame && !w.__plainDarkPages) w.__plainDarkFrame();
        } catch (e) {}
      }
    };

    // Judges once the page can be judged: a body, and every style sheet in the head loaded
    // (WebKit paints nothing before those, so the first frame is already right).
    const ready = () => {
      if (!document.body) return false;
      for (const link of document.head ? document.head.querySelectorAll('link[rel~="stylesheet" i]') : []) {
        if (!link.sheet && !link.disabled && link.media !== 'print') return false;
      }
      return true;
    };
    // The page's style sheets as judged, so a later judgement can tell whether anything changed.
    let judgedSheets = '';
    const sheetsKey = () => {
      let key = '';
      for (const s of document.styleSheets) {
        let n = -1;
        try { n = s.cssRules.length; } catch (e) {}
        key += (s.href || '') + ':' + n + (s.disabled ? 'd' : '') + ',';
      }
      return key;
    };
    const decide = (final) => timed(() => {
      if (settled || off) return;
      if (!final && !ready()) return;
      // Judging a darkened page again switches every twin off and on, a full style pass; only
      // worth it when the page brought new style sheets (a late dark design).
      const key = sheetsKey();
      if (enabled && verdict === 'convert') {
        // New sheets: a dark design they declare is seen without switching anything off. The
        // background is read again only at load, and only for a page that had none of its own
        // when first judged (its design arrived late). Toward light, what the page shows is
        // looked at again instead (a player or a canvas that arrived with the content).
        const full = key !== judgedSheets && final && noBackground;
        if (!full) {
          if (toLight ? byContent() : key !== judgedSheets && declaresDark()) verdict = 'native';
          judgedSheets = key;
          if (final) settled = true;
          if (verdict === 'native') render(); else { sheetsDirty = true; later(); }
          return;
        }
      }
      judgedSheets = key;
      verdict = judge();
      if (final) settled = true;
      render();
      if (enabled) { sheetsDirty = true; later(); }
    });
    const frame = () => {
      if (verdict !== null || off) return;
      decide(false);
      if (verdict === null) requestAnimationFrame(frame);
    };

    // Judged only while it matters: a page shown as made is never judged. Each change of the
    // choice or of the colors judges the page as it is now.
    const refresh = () => timed(() => {
      if (!off && document.readyState !== 'loading') {
        settled = document.readyState === 'complete';
        judgedSheets = sheetsKey();
        verdict = judge();
      }
      render();
      if (verdict === null && !off) requestAnimationFrame(frame);
    });
    // The page's colors changed (the app's, or the site's page appearance): everything made for
    // the other way goes, and the page is judged again for this one.
    const retarget = () => {
      if (enabled) setEnabled(false);
      toLight = !dark.matches;
      curve = toLight ? LIGHT_CURVE : DARK_CURVE;
      PAGE_BG = fromLab(toLight ? LB_L : BG_L, 0, 0).concat(1);
      PAGE_BG_CSS = css(PAGE_BG);
      rootInfo.bg = PAGE_BG;
      ground = PAGE_BG;
      mapCache.clear();
      scanCache.clear();
      varScanCache.clear();
      guard.replaceSync(guardText());
      BASE = baseText();
      base.replaceSync(BASE);
      for (const twin of twins.values()) twin.signature = '';
      patch.replaceSync('');
      tokens.clear();
      newRules = [];
      writes = [];
      if (adopted) clearMarks();
      seen = new WeakSet();
      info = new WeakMap();
      above = new WeakMap();
      pictureText = new WeakSet();
      walk = null;
      queue = [];
      logoVerdicts.clear();
      logoGeneration++;
      verdict = null;
      settled = false;
      could = null;
      noBackground = false;
      schemeDark = false;
      schemeAlone = false;
      schemeOnly = false;
      rootScheme = null;
      clearTimeout(recheckTimer);
      recheckTimer = 0;
      logoReads = 0;
      judgedSheets = '';
      if (built) rewalkNeeded = true;
      off = TOP ? TOP.off : mode !== want();
    };
    let recheckTimer = 0;
    globalThis.__plainDarkPages = {
      // The app's choice for this page: the site's page appearance, and whether it is the
      // site's own. Turning a converted page off keeps what the judgement learned (the page
      // could be converted), so the indicator stays, off, without a second look.
      setChoice(newMode, isOwn) {
        const changed = mode !== newMode || own !== isOwn;
        mode = newMode;
        own = isOwn;
        const value = mode !== want();
        if (off !== value) {
          if (value && mode === 'off' && verdict === 'convert') could = true;
          off = value;
          cancelCheck();
          refresh();
        } else if (changed) {
          cancelCheck();
          render();
        } else {
          post(posted, true);
        }
      },
      // The address changed without a new document (a single-page app): look again. A page left
      // dark for what it showed is judged again too (the player gave way to an article).
      recheck() {
        if (TOP) return;
        if (!off) {
          // Toward light, what the page shows may have changed sides: a lightened article gave
          // way to a player (left as made from here), or the other way round. After a beat, so
          // the new content is in.
          // One look per burst: a page may change its address on every scroll.
          if (toLight && verdict) {
            clearTimeout(recheckTimer);
            recheckTimer = setTimeout(() => timed(() => {
              recheckTimer = 0;
              if (off || !toLight) return;
              if (verdict === 'native') { settled = false; refresh(); return; }
              if (verdict !== 'convert') return;
              // The new view may have a background of its own: the area past the edges follows.
              if (byContent()) verdict = 'native'; else followGround();
              render();
            }), CHECK_DELAY);
          }
          return;
        }
        could = null;
        cancelCheck();
        render();
      },
      get doc() { return DOC; },
      // For same-origin frames: the page's switch, its state ('off', null while judging,
      // 'darken' or 'native'), whether a new frame should ask for the engine, and following.
      get off() { return off; },
      get state() { return off ? 'off' : verdict; },
      get framesWanted() { return !off && verdict !== 'native'; },
      get guardColor() { return PAGE_BG_CSS; },
      follow(doc, fn) { followers.set(doc, fn); },
      unfollow(doc) { followers.delete(doc); },
      get cost() { return cost; },
      get stats() { return Object.assign({ cost, tokens: tokenCount, twins: order.length, enabled }, stats); },
      // The engine's perf test: the judgement, every sheet rewritten and every element checked
      // from scratch, averaged over `runs`.
      bench(runs) {
        const parts = { judge: 0, rewrite: 0, elements: 0 };
        for (let i = 0; i < runs; i++) {
          let t = now();
          for (const twin of twins.values()) twin.signature = '';
          kinds.clear(); kindsVersion++;
          syncSheets(); parts.rewrite += now() - t;
          // Sheets unchanged now: the judgement is its checks and the style pass it reads.
          t = now(); judge(); parts.judge += now() - t;
          t = now();
          seen = new WeakSet(); queue = [document.documentElement]; walk = null;
          step(Infinity); write(); parts.elements += now() - t;
        }
        for (const k in parts) parts[k] /= runs;
        return parts;
      },
      // Contrast of every visible text element against the color behind it, for the tests.
      audit() {
        const results = [];
        const bgOf = (el) => {
          const chain = [];
          for (let p = el; p; p = p.parentElement) chain.unshift(p);
          let bg = enabled ? PAGE_BG : [1, 1, 1, 1];
          let image = false;
          for (const p of chain) {
            const cs = getComputedStyle(p);
            const c = parseColor(cs.backgroundColor);
            if (c && c[3] > 0) { bg = over(c, bg); if (c[3] > 0.9) image = false; }
            if (cs.backgroundImage.includes('url(')) image = true;
          }
          return { bg, image };
        };
        for (const el of document.body.querySelectorAll('*')) {
          if (!hasText(el) || SKIP.has(el.localName)) continue;
          const cs = getComputedStyle(el);
          if (cs.display === 'none' || cs.visibility === 'hidden' || !el.getClientRects().length) continue;
          let color = parseColor(cs.webkitTextFillColor && cs.webkitTextFillColor !== cs.color ? cs.webkitTextFillColor : cs.color);
          if (!color || color[3] === 0) continue;
          const { bg, image } = bgOf(el);
          if (image) continue;
          let pictured = false;
          for (let p = el; p && !pictured; p = p.parentElement) pictured = pictureText.has(p);
          if (pictured) continue;
          results.push({ id: el.id || el.localName, ratio: Math.round(contrast(over(color, bg), bg) * 100) / 100,
            color: css(color), bg: css(bg) });
        }
        return results;
      },
    };
    // Colors changed: a check in flight is forgotten, and the page starts over the other way.
    dark.addEventListener('change', () => {
      cancelCheck();
      retarget();
      refresh();
    });
    if (TOP) {
      // The frame's own guard (frameScript) gives way to the engine's in this same task.
      const early = globalThis.__plainDarkFrameGuard;
      if (early) { document.adoptedStyleSheets = document.adoptedStyleSheets.filter((s) => s !== early); globalThis.__plainDarkFrameGuard = null; }
      const follow = () => { if (TOP.off !== off) { off = TOP.off; refresh(); } else render(); };
      TOP.follow(document, follow);
      addEventListener('pagehide', () => { try { TOP.unfollow(document); } catch (e) {} });
      addEventListener('pageshow', (e) => { if (e.persisted) try { TOP.follow(document, follow); follow(); } catch (e2) {} });
    }
    document.addEventListener('DOMContentLoaded', () => { stats.dcl = now(); decide(document.readyState === 'complete'); });
    addEventListener('load', () => { settled = false; decide(true); });
    // Back from the back-forward cache: report again (the app corrects an old choice), and a page
    // dark pages doesn't apply to is checked again.
    addEventListener('pageshow', (e) => {
      if (!e.persisted) return;
      if (off && !TOP && verdict !== 'convert') { cancelCheck(); could = null; render(); }
      post(posted, true);
    });
    render();
    if (!off) requestAnimationFrame(frame);
    """#
}
#endif
