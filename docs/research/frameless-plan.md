# Frameless mode: the plan

Owner, 2026-12-23: a floating icon "at the appropriate time"; pressed, "ALL UI that isn't the
website goes away"; "some sort of gesture from the border of the screen, perhaps from the top"
brings it back; a dismissable hint at first use; the 1.1 update intro shows it; every iPhone and
iPad. Research: `frameless.md`. No setting, no off switch.

## 0. Built differently (2026-12-24)

Where the sections below disagree, this, docs/state-rules.md ("Frameless") and docs/decisions.md win.

- **Motion:** no brackets fly. A paper frame folds open around the page and closes on the way back
  (`FrameFoldView`), 0.45 s in and 0.35 s back, with the bars on the same progress. Haptics are the
  paper's own (docs/ui-motion.md).
- **The way back:** a tap on the bottom edge, or Escape. The pull from the top was not built.
- **The strip** is a tap recognizer on the browser's root view, not a view above the web view.
- **The Duo's outer screen:** a picture of the system's column slides with the paper, and the page's new
  lines crossfade in, 0.4 s at most (`FramelessCovers`).
- **No icon** (owner, 2026-12-25). The push of the address off its edge is the way in, from the whole bar, the small
  pill and the slim band, with More's Hide Controls beside it, and the bar
  teaches it with a dip and a line of words. Everything about the icon below is history.
- **Only the person ends it** (owner, 2026-12-26): the bottom edge, Escape, or using the bars while they are here for
  a while; VoiceOver and Switch Control too. Another site, another tab and a load keep it, and what section 2 lists
  under "Ends" is a pause, after which the bars go again. So no site is noted at entry any more.
- **The hint** does not come back for someone who looks lost.
- **No update intro** (owner, 2026-12-29): the one built for it was withdrawn before 1.1 shipped.
- **Right to left on the Duo's outer screen** the address pill stands off by the column's width: the
  shared lane's fault, open.

## 1. What the person sees

1. **The icon.** Reading down, the bar goes away as today. As it goes, a 48 pt round glass button
   (four corner brackets, `Glyph.frameless`) comes up at the bottom trailing corner of the focused
   page. It stays 4 s from then, scrolling or not, and fades. It leaves with any reveal of the bar, and
   comes again only when the bar goes away again; after two offers nobody took, not until another
   page loads (`frameless-voices.md`: people dislike a button that floats over what they read). It
   needs no pause: a prototype that waited for one was never found (owner, 2026-12-24). Under a top bar it is offered
   only on pages of two screens or more, after the same 120 pt of reading past the slim band as
   hides the bottom bar (`FixedChoices.chromeHideDistance`). On the Duo's outer screen it sits inside
   the page, clear of the system's vertical bar, in both reading directions.
2. **Going in.** A tap: the four brackets fly from the icon to the screen's corners and off; the
   status items, home indicator, and whatever bars are left go in the same motion. The lines being
   read do not move.
3. **Frameless.** Scrolling, the page's top and its end bring nothing back.
4. **The hint,** first use: a glass capsule, "Tap the bottom edge to show controls" ("Toca el borde
   inferior para ver los controles"), with an ×, clear of the strip. It stays at least 4 s, then fades
   at the next scroll. × closes it for this time only. It shows on each entry until the person has come
   back by the strip once, and never again after that. It is Plain's one toast (`ToastView`), with the ×
   as its button.
5. **Coming back.** A tap on the bottom edge strip, 44 pt tall on every screen (Apple's smallest
   target), as the bar that hides while reading comes back. A pull down from the top edge, tracked by the finger, joins it only if the edge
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
  link previews, a sheet over the page (2026-12-24).
- **Ends:** a commit on another origin or none (checked at the redirect and the commit, before the new document paints); a failed, crashed or resend page; a page field focused, by
  touch or by hardware keys (no page may draw a fake address bar over typing); any certificate,
  sign-in, permission or page alert, at the one place each is presented from (`topPresenter`
  included), bars back first; another tab on screen, or its tab closed (a link opened in a background
  tab is no reason); address field, Find, gallery,
  Messages, side pane, split, Reader; VoiceOver or Switch Control; Escape. A change of the
  bar's kind (fold, unfold, a window resized across it) no longer ends it (2026-12-24, later).
- **Not kept** across a launch. One state per window; keyboard and focus events count only for the
  window they are in.
- In-app Messages stickers, tips and offers Plain makes by itself wait for the return. Toasts that
  answer the person's own act still show.

### Every layout, every way up
The acceptance list (owner, 2026-12-24). Everything is decided from size classes, bounds, safe areas and
the bar in use, never from the device or its orientation. The strip is the bottom 44 pt of the window,
across its whole width, in every row. The hint sits just above it, in the middle of the page's lane.

| Layout | The icon | What goes | A rotation or resize while frameless |
|---|---|---|---|
| 1. iPhone upright, Face ID or Home button | bottom trailing corner, above the strip | the bottom bar (already away), status items, home indicator | on its side: same bar, stays, place kept |
| 2. iPhone on its side | the same, inside the safe area: clear of the camera on either side | the one bottom row, home indicator | upright: same bar, stays, place kept |
| 3. Duo outer, upright and on its side | the page's bottom trailing corner, clear of the vertical bar on whichever edge it takes | the address pill (already away), the vertical bar and its column, status items | turning keeps the vertical bar: stays, place kept. Unfolding: stays, the inner bar held away |
| 4. Duo inner, upright and on its side, tab row above or tabs left or right | the page's bottom trailing corner, beside a sidebar and never over it | the slim band, the tab row, the sidebar, status items | turning keeps the top bar: stays, place kept. Folding: stays, the outer bars held away |
| 5. iPad, full screen or a regular window | as row 4 | as row 4 | stays, also when the window gets too narrow for a top bar |
| 5b. iPad, a compact window | as row 1, from the window's own edges | the bottom bar, status items | stays, also when the window grows into a top bar |

### What else lives at the edges
- **Home, switching apps, Reachability, the iPad's Dock and corner swipes.** The strip answers one clean
  tap: one finger, lifted within 0.35 s and 10 pt. Anything else does nothing in Plain and waits for nothing.
- **The home indicator** hides. The first tap must bring the bars back: if the system ever spends it on
  showing the indicator, the indicator stays visible instead.
- **The page's own controls.** Fixed ones end above the strip, through the page's bottom inset. A link that
  scrolls under the strip is reached by scrolling on.
- **The icon's corner** is where sites keep a chat or back-to-top button. The icon goes after 4 s and never
  moves with the page. Page buttons are not looked for.
- **An iPad window's resize handle.** The icon sits above the strip, and the strip keeps between the corners,
  by the system's corner-adaptive safe area.
- **The side edges.** Back and Forward keep today's swipes. The side pane's and the sidebar's edge swipes do
  nothing while frameless.
- **Selecting text.** A handle dragged into the strip and a long press there stay the page's.
- **What lies over the strip for a moment** (a toast, a call, picture in picture, a screenshot's thumbnail,
  the keyboard) leaves the state as it was.
- **The Duo's fold.** The strip runs across it; the icon and the hint keep to the page's lane, off the fold.
- **An iPhone on its side.** The strip ends at the safe area's sides, never narrower than the page's text.

## 3. How it is built

One owner: `FramelessUIState` on the browser (`BrowserViewController+Frameless.swift`): `tab`, `origin`,
`phase` (off, entering, on, leaving), a generation, and one `SpringDriver` progress 0 to 1. Views:
`FramelessButton`, `FrameFoldView`, `FramelessCovers`, `FramelessHint`. Values: `FixedChoices+Frameless.swift`.
Signposts: `frameless.offer`, `frameless.enter`, `frameless.leave(reason)`.

### Every layout
- **Ownership.** From the tap until the return has settled, only frameless moves the chrome. Scroll
  callbacks (`scrollViewDidScroll`, `WillBeginDragging`, `WillEndDragging`, `DidScrollToTop`,
  `ShouldScrollToTop`), `expandOnRelease`, `expandForNewPage` and pending snaps are dropped or
  cancelled at entry; at the return `ChromeCollapse` restarts settled at expanded with fresh tracking.
  Everything else that asks for the bar (`revealChrome`, `expandChrome`) calls `endFrameless(reason)`,
  except `chromeRulesChanged`, which asks `FramelessRules.mayStay` first: a load inside the origin is no reason.
  A completion acts only for its own generation. Entering and leaving reverse from where they are drawn.
- **The way back is frameless's own.** A tap recognizer on the browser's root view, over the strip only,
  from the tap on the icon until the return settles, whatever `collapse.rest` is, under a top bar too. It is
  outside the web view, so no page can hold it back, and it takes a tap alone: a drag, a long press, a
  selection handle and the swipe back that begin there stay the page's.
- **Escape** is validated and handled by frameless before the page's, except in video full screen.
- **Status bar and home indicator** answer from the state (the navigation controller forwards both).
  `layoutSafeTop` latches while the status bar is hidden.
- **Insets** change once, when the motion settles, through one frameless path that sets the inset and
  keeps `contentOffset`. During a bounce it waits for the bounce. A page at its very top or end moves
  with the bar as it does today. A pending `PageInsetState` change is dropped at entry.

### Bottom bar (iPhones)
The bar already rests hidden: the status items, their edge effect and the home indicator go. The page's
bottom inset is the strip's 44 pt, so fixed footers stay clear of it.

### The Duo's outer screen (the system's vertical bar)
Apple says not to switch `preferredVerticalBarBehavior` with a view's state, so first the bar is hidden
(`setToolbarHidden`) with the behaviour left alone; only if the page does not get the column that way does
it answer `.disabled` while on, with `setNeedsUpdateOfVerticalBarConfiguration()`. Entry and return
reconcile `updateBarMode` themselves, in one layout pass, with the phone bar placed at hidden before it enters the tree. A sheet that ends frameless is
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
sidebar), `PageTurnAnchor` cannot help: it needs equal sizes. The place is read before the
change and put back at the same height after the reflow by the scripts the fold's reload uses
(`ContentModeScripts.place` and `restore`), at most once,
dropped if the person scrolls. If it cannot be found, the scroll fraction is used.

### Motion and haptics
In: `Motion.toolbarHide` (0.35 s), brackets by transform, faded over the last fifth.
Back: `Motion.toolbarSnap` for the bar and the status items' own fade. Interruptible both ways from
where it is drawn. The status items' fade runs alongside the
same motion, both ways. Reduce Motion: one 0.2 s crossfade, no brackets, and one haptic, at the crossfade. In: a light tap at the press, a
soft one as the brackets reach the corners. Back: one crisp tap. Nothing for ends nobody asked for.

## 4. Ways back that never depend on the page
The strip is Plain's own view above the web view, so a page that takes every touch cannot block it.
Escape and ⌘L on a keyboard. VoiceOver and Switch Control never meet the mode. Leaving the page, folding
or any Plain screen brings the bars.

## 5. Order of work
1. **Build 1, on the Duo:** icon, in, bottom tap, hint, every layout, the endings, tests.
2. **Build 2:** the top pull if it passed, haptics and motion tuned, review findings. When Plain
   itself ended frameless (another site, typing), the icon comes at once when the page has loaded or
   the field is left, so going back in is one tap. Someone who looks lost while frameless sees the hint
   again; the exact trigger is the lead's to choose (`frameless-voices.md`).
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
