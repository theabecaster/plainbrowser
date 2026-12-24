# Frameless mode: the plan

Owner, 2026-12-23: a floating icon "at the appropriate time"; pressed, "ALL UI that isn't the
website goes away"; "some sort of gesture from the border of the screen, perhaps from the top"
brings it back; a dismissable hint at first use; the 1.1 update intro shows it; every iPhone and
iPad. Research: `frameless.md`. No setting, no off switch.

## 1. What the person sees

1. **The icon.** Reading down, the bar goes away as today. As it goes, a 48 pt round glass button
   (four corner brackets, `Glyph.frameless`) comes up at the bottom trailing corner of the focused
   page. It stays while the page scrolls and fades 4 s after the last scroll; the next scroll down
   with the bar away brings it back. It leaves with any reveal of the bar. It needs no pause: a
   prototype that waited for one was never found (owner, 2026-12-24).
2. **Going in.** A tap: the four brackets fly from the icon to the screen's corners and off; the
   status items, home indicator, and whatever bars are left go in the same motion. The lines being
   read do not move.
3. **Frameless.** Scrolling, the page's top and its end bring nothing back.
4. **The hint,** first use: a glass capsule, "Tap the bottom edge to go back", with an ×. It stays
   until × or the first way back. × and a way back both count as learned; else it shows again, at
   most 3 times.
5. **Coming back.** A tap on the bottom edge strip (`revealEdge`, the existing way back from a
   hidden bar). A pull down from the top edge, tracked by the finger, joins it only if the edge
   test in `frameless.md` shows it is reliable; the hint then names the better one.

## 2. When it can be on

`FramelessRules` in BrowserCore, plain values with tests:

- **Offered:** one page on screen, loaded, at an http(s) origin; no page field focused;
  no address field, Find (the system's or the side pane's), item picking, sheet, menu, gallery,
  Messages surface, post viewer or Reader; no split and no open side pane (the person is using two
  things); no VoiceOver or Switch Control; and the bar **settled**, no snap running, where reading
  leaves it: hidden under the bottom bar, the slim band under a top bar. Private tabs too.
- **Stays on:** the same tab and origin, loaded or loading. The origin is noted at entry: scheme, host and
  port, where only a leading `www.` and a move from http to https are forgiven. The
  thin progress line shows at the top edge during a load. Rotation and a resize that keep the
  bar's kind, background and return (the private lock and covers win), video full screen, downloads,
  link previews.
- **Ends:** a commit on another origin or none (checked at the redirect and the commit, before the new document paints); a failed, crashed or resend page; a page field focused, by
  touch or by hardware keys (no page may draw a fake address bar over typing); any certificate,
  sign-in, permission or page alert, at the one place each is presented from (`topPresenter`
  included), bars back first; another tab, new or closed tab; address field, Find, gallery, sheet,
  Messages, side pane, split, Reader; VoiceOver or Switch Control; Escape; **a change of the bar's kind
  (fold, unfold, a window resized across it)**.
- **Not kept** across a launch. One state per window; keyboard and focus events count only for the
  window they are in.
- In-app Messages stickers, tips and offers Plain makes by itself wait for the return. Toasts that
  answer the person's own act still show.

## 3. How it is built

One owner: `FramelessUIState` on the browser (`BrowserViewController+Frameless.swift`): `tab`, `origin`,
`phase` (off, entering, on, leaving), a generation, and one `SpringDriver` progress 0 to 1. Views:
`FramelessButton`, `FramelessCorners`, `FramelessHint`. Values: `FixedChoices+Frameless.swift`.
Signposts: `frameless.offer`, `frameless.enter`, `frameless.leave(reason)`.

### Every layout
- **Ownership.** From the tap until the return has settled, only frameless moves the chrome. Scroll
  callbacks (`scrollViewDidScroll`, `WillBeginDragging`, `WillEndDragging`, `DidScrollToTop`,
  `ShouldScrollToTop`), `expandOnRelease`, `expandForNewPage` and pending snaps are dropped or
  cancelled at entry; at the return `ChromeCollapse` restarts settled at expanded with fresh tracking.
  Everything else that asks for the bar (`revealChrome`, `expandChrome`) calls `endFrameless(reason)`,
  except `chromeRulesChanged`, which asks `FramelessRules.mayStay` first: a load inside the origin is no reason.
  A completion acts only for its own generation. Entering and leaving reverse from where they are drawn.
- **The way back is frameless's own.** `revealEdge` takes taps from the tap on the icon until the
  return settles, whatever `collapse.rest` is, under a top bar too, above every page view.
- **Escape** is validated and handled by frameless before the page's, except in video full screen.
- **Status bar and home indicator** answer from the state (the navigation controller forwards both).
  `layoutSafeTop` latches while the status bar is hidden.
- **Insets** change once, when the motion settles, through one frameless path that sets the inset and
  keeps `contentOffset`. During a bounce it waits for the bounce. A page at its very top or end moves
  with the bar as it does today. A pending `PageInsetState` change is dropped at entry.

### Bottom bar (iPhones)
The bar already rests hidden: the status items, their edge effect and the home indicator go. The page's
bottom inset stays `hiddenInset`, so fixed footers stay clear of the strip.

### The Duo's outer screen (the system's vertical bar)
`preferredVerticalBarBehavior` answers `.disabled` while on. Entry and return call
`setNeedsUpdateOfVerticalBarConfiguration()` and reconcile `updateBarMode` themselves, in one layout
pass, with the phone bar placed at hidden before it enters the tree. A sheet that ends frameless is
presented after that pass, from the restored bar item.

### Top bar (the Duo's inner screen, iPad)
A third value beside `reading` and `strip`: `away`, 0 to 1, moves band, host, buttons and strip up by the
band's visible height, transform only. Every writer of the obscured top reads it. At rest the page's top
inset and minimum viewport inset are 0 with adjustment still `.never` (`setPageTopStart` takes the
behaviour apart from the size). The return does not push a page read mid-way. The sidebar rests in its
existing Hidden state through the layout input, so its controller stays and the person's choice is not
written; its edge swipe is off while frameless owns the chrome, and there is no entry while it moves.

### Keeping the reading place
Where the width does not change, the offset is kept. Where it does (the vertical bar's column, a docked
sidebar), `PageTurnAnchor` cannot help: it needs equal sizes. The page's topmost visible text is noted in
Plain's isolated world before the change and put back at the same height after the reflow, at most once,
dropped if the person scrolls. If it cannot be found, the scroll fraction is used.

### Motion and haptics
In: `Motion.framelessIn` (spring 0.5 s, no bounce), brackets by transform, faded over the last fifth.
Back: `Motion.toolbarSnap` for the bar and the status items' own fade. Interruptible both ways from
where it is drawn. Reduce Motion: one 0.2 s crossfade, no brackets. In: a light tap at the press, a
soft one as the brackets reach the corners. Back: one crisp tap. Nothing for ends nobody asked for.

## 4. Ways back that never depend on the page
The strip is Plain's own view above the web view, so a page that takes every touch cannot block it.
Escape and ⌘L on a keyboard. VoiceOver and Switch Control never meet the mode. Leaving the page, folding
or any Plain screen brings the bars.

## 5. Order of work
1. **Build 1, on the Duo:** icon, in, bottom tap, hint, every layout, the endings, tests.
2. **Build 2:** the top pull if it passed, haptics and motion tuned, review findings.
3. **Build 3:** the update intro (`frameless-2026-12`, sequence 4) and Help, English and Spanish, once
   the owner has approved the words.

## 6. Proof
- `FramelessRulesTests`: every row of section 2. `DuoLayoutTests`, `ChromeModelTests`: the new inputs.
- UI tests, one per behavior, no overlap: offer, in and back (phone, Duo outer, Duo inner); scrolling to
  both ends stays frameless; another site, a focused field and an alert end it; tap during entry
  reverses it; the reading line within 1 pt at equal width, the same line on screen at a new width; a page that
  prevents all touches can be left. Everything else in section 2 is a rules test only.
- Matrix rows for icon, frameless and hint on every screen, light, dark, private, largest text, RTL.
- A recording of in and back read frame by frame. A/B against `dev` for scrolling, launch, switcher.
