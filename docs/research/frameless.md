# Frameless mode: how others hide everything, and how people get back (2026-12-24)

The feature: a push of the address off its edge (or More's Hide Controls) hides everything that is
not the website, a tap on the bottom edge brings the interface back, and a hint teaches the way back.
This research was made for an earlier form of the way in, a floating icon that came at the right
moment; the push took its place on 2026-12-25 (docs/decisions.md). What it says of the icon is history.

Each claim is marked:

- **[doc]** documented by the maker, page opened.
- **[code]** read in source code.
- **[report]** a user, developer or press report, page opened.
- **[excerpt]** seen only as a search result excerpt; the page itself was not readable.
- **[inference]** our conclusion, not stated by a source.

Nothing here was tested on a device or simulator.

## 1. Helium for Mac

The right one is the Chromium-based browser by imput ([site](https://helium.computer),
[repository](https://github.com/imputnet/helium)). Its feature is called "Frameless mode"; the code
and older notes say "zen mode". An unrelated, unmaintained Mac app has the same name: Jaden Geller's
[floating-window browser](https://github.com/jadenGeller/Helium) [doc].

Read at tag `0.23.4` (macOS build 0.23.4.1, 2026-12-18). Main file:
[`zen_mode_controller.cc`](https://github.com/imputnet/helium/blob/0.23.4/chromium/chrome/browser/ui/views/helium/zen_mode_controller.cc).

| Question | Answer |
|---|---|
| Turned on | Settings > Appearance, "Frameless mode: Automatically hide browser UI until you hover the window edge". Off by default. [code: [settings page](https://github.com/imputnet/helium/blob/0.23.4/chromium/chrome/browser/resources/settings/appearance_page/appearance_layout_page.html.ts), [strings](https://github.com/imputnet/helium/blob/0.23.4/i18n/source.gen.json), [wiring patch](https://github.com/imputnet/helium/blob/0.23.4/patches/helium/ui/layout/zen-mode-wiring.patch)] |
| Shortcut | "Toggle frameless mode" can be given a shortcut; the wiring patch sets no default ([#3023](https://github.com/imputnet/helium/pull/3023)). Cmd+Shift+L pins the top bar. [code] |
| What goes | The top bar (address, toolbar, horizontal tabs), the vertical tab sidebar, and the window's close/minimize/zoom buttons, which fade with the top bar. [code] |
| What can stay | Two switches: "Always show the sidebar", "Always show the top bar". [code] |
| Way back | Pointer within 6 pt of the top edge shows the top bar; within 6 pt of the sidebar's edge shows the sidebar. The top wins where they meet. 16 pt while dragging something. Focusing the address field also shows the top bar. [code] |
| Hides again | 150 ms after the pointer leaves the bars (with 8 pt of leeway); 3 s after it leaves the window. [code] |
| Stays while | The address field has focus, a bubble, menu or side panel is open, or a tab is being dragged. Toasts do not bring it back. [code] |
| Motion | A 200 ms slide with a fast-out, slow-in curve, following the display's refresh rate. [code] |
| Full screen | On the Mac it also works in the browser's own full screen, but not while a web page is full screen. [code] |
| First-use hint | None in the frameless code, its strings or the patches read. [code; absence, so not proof] |
| Floating icon | None. It is a lasting setting, not something offered at a moment. [code; same caveat] |

History: added behind a flag in 0.10.9 (April 2026,
[#1158](https://github.com/imputnet/helium/pull/1158)), renamed to Frameless in 0.13.1 (June 2026,
[#1868](https://github.com/imputnet/helium/pull/1868)).

What its users complain about [report]:

- **Comes back by accident.** People aiming at buttons at the top of a page open the bar. The request
  to turn hover off is among the most voted ([#2785](https://github.com/imputnet/helium/issues/2785)).
- **The page moves.** The top bar pushes the page down; people call it dizzying and ask for an
  overlay ([#1252](https://github.com/imputnet/helium/issues/1252), open;
  [#2924](https://github.com/imputnet/helium/issues/2924)).
- **Hard to hit.** The top trigger is thin and misses quick moves
  ([#1705](https://github.com/imputnet/helium/issues/1705),
  [#1463](https://github.com/imputnet/helium/issues/1463)).
- **No loading sign** ([#1950](https://github.com/imputnet/helium/issues/1950)).
- **New tabs open unseen.** Fixed with a "New tab opened" toast
  ([#1649](https://github.com/imputnet/helium/pull/1649)).

## 2. How people get back elsewhere

| Product | Way back | Hint | Evidence |
|---|---|---|---|
| Safari on iPhone, Hide Toolbar | "Tap the bottom of the screen to get it back" | Only in the manual, as far as found | [doc] [iPhone User Guide](https://support.apple.com/en-ke/guide/iphone/iphb3100d149/ios) |
| Safari on iPad, Hide Toolbar | "Tap the top of the window to get it back" | Same | [excerpt] [thread quoting Apple](https://discussions.apple.com/thread/256211577) |
| Web page full screen in WebKit | Swipe down anywhere, or a button that any touch shows for 4 s | Banner: "“site” is in full screen. Swipe down to exit." 4 s, again each time the app becomes active | [code] section 3 |
| Photos | One tap shows bars and status bar | None mentioned | [doc] [HIG, Status bars](https://developer.apple.com/design/human-interface-guidelines/status-bars) |
| Orion on iPhone, Focus Mode | The manual explains turning it on in Settings and gives an exit only for the Mac | None documented | [doc] [Focus Mode](https://help.kagi.com/orion/features/focus-mode.html) |
| Fullmode, a minimal iPhone browser | Scroll down hides, scroll up shows | Not known | [doc] [App Store](https://apps.apple.com/us/app/fullmode-minimal-browser/id6738851126) |
| Chrome on iPhone | "Fullscreen" is the scroll-collapse. It ends for VoiceOver, help bubbles, info bars, short pages, side swipes and more | Not applicable | [code] [`fullscreen_metrics.h`](https://github.com/chromium/chromium/blob/main/ios/chrome/browser/fullscreen/public/fullscreen_metrics.h) |
| Vivaldi on desktop | 7.9: pointer to any edge. Hide UI: only the same shortcut, menu or gesture again | None documented | [report] [MacRumors](https://macrumors.com/2026/03/19/vivaldi-7-9-desktop-auto-hide-ui-browsing), [doc] [Hide UI](https://help.vivaldi.com/desktop/appearance-customization/hide-browser-windows-user-interface/) |
| Zen on desktop, compact mode | Hover the edge, or a shortcut that keeps the bar out | None documented | [doc] [Compact mode](https://docs.zen-browser.app/user-manual/compact-mode) |
| Android full-screen apps | Swipe from the edge shows the system bars over the content; they leave after a short time | Old versions showed a reminder bubble the first time | [doc] [Immersive mode](https://developer.android.com/develop/ui/views/layout/immersive), bubble [excerpt] |
| Kindle | Tap the middle of the page | Not known | [excerpt] [thread](https://discussions.apple.com/thread/251400415) |
| Games | The first edge swipe is ignored, the second reaches the system | The system's own small tab | [doc] [Unity](https://docs.unity3d.com/ScriptReference/iOS.Device-deferSystemGesturesMode.html), section 3 |

**Apple's own guidance** [doc], [HIG, Going full screen](https://developer.apple.com/design/human-interface-guidelines/going-full-screen):

- "Let people restore the hidden elements with a familiar gesture or action like tapping, swiping
  down, or moving the cursor to the top of the screen."
- "Let people choose when to exit full-screen mode."
- Status bar: "Avoid permanently hiding the status bar", and bring it back with "a simple,
  discoverable gesture".

**The complaint that repeats is being stuck**, all [excerpt]:

- An Orion user hid the toolbar, got it back only by tapping at random, and asked how to leave the
  mode ([thread](https://orionfeedback.org/d/11991-focus-mode-does-not-work-hide-toolbar-does)).
- Kindle readers could not bring the controls back to reach their library (thread above).
- Safari users on iOS 26 report an address bar that no tap or swipe brings back
  ([thread](https://discussions.apple.com/thread/256174671)). That one reads like a bug.

A page can swallow taps (a game, a map, a video), so "tap anywhere" suits Photos and books but not a
browser: every tap on a page already means something [inference].

## 3. iOS facts

### The top edge is crowded

- Control Center opens from the top-right corner; too near the center "you might open Notification
  Center instead" [doc] ([Apple Support](https://support.apple.com/108330)).
- **New in iOS 27:** with the new Siri turned on, a swipe down from the top **center** opens Siri, and
  Notification Center moves to the top-left corner. Most of the edge belongs to Siri, on iPhone and
  iPad, and the gesture has no off switch of its own [report]
  ([9to5Mac](https://9to5mac.com/2026/11/24/ios-27-just-broke-15-years-of-muscle-memory-on-iphone-and-ipad/),
  [BGR](https://www.bgr.com/2333520/iphone-notification-center-moves-ios-27/)).
  So no part of the top edge is free of a system swipe [inference].
- On an iPad with windowed apps, a swipe down from the top of the **screen**, not of the window, opens
  the menu bar [report] ([iDownloadBlog](https://www.idownloadblog.com/2025/08/04/use-menu-bar-ipad/)).
- For a window that does not touch the top of the screen, a swipe at the window's own top edge should
  not meet the system's gesture, but it does meet the window controls and moving the window
  [inference, not verified].

### `preferredScreenEdgesDeferringSystemGestures`

- Apple: the system's edge gestures normally win. "Whenever possible, you should allow the system
  gestures to take precedence", but "immersive apps" may ask for their own to win on given edges
  [doc] ([UIKit](https://developer.apple.com/documentation/uikit/uiviewcontroller/preferredscreenedgesdeferringsystemgestures)).
  Apple's page does not describe a second swipe, a tab, corners, iPad or windows.
- Second swipe: "The first swipe is ignored"; the edge must be swiped twice [doc, Unity, above].
- The tab: an engine developer's test on an iPhone X (iOS 13): "Swipes from the top showed a small
  down arrow and it took a second swipe to bring down the notifications or the control panel"
  [report] ([Solar2D](https://forums.solar2d.com/t/screen-edges-deferring-system-and-iphone-x-11/150346)).
  Both corners were therefore deferred together.
- It may fail on a device: a developer saw the tab in the Simulator, while on the phone Notification
  Center opened at once [excerpt] ([forum](https://developer.apple.com/forums/thread/769224)).
- **iPhone Duo:** a developer who defers all edges says the top 20 or so points of a simulated Duo
  ignore taps (Xcode 27.1 beta) [excerpt] ([forum](https://developer.apple.com/forums/thread/848062)).
- Whether the new Siri swipe honours the deferral: no source found.

### `prefersHomeIndicatorAutoHidden`

- A preference only: returning true "is no guarantee that the indicator will be hidden" [doc]
  ([UIKit](https://developer.apple.com/documentation/uikit/uiviewcontroller/prefershomeindicatorautohidden)).
- HIG: by default the indicator hides shortly after someone switches to the app and "reappears when
  someone interacts with the bottom portion of the screen" [doc] (Going full screen, above). An older
  report says that with the property on it returns on every touch [report]
  ([SDL](https://bugzilla.libsdl.org/show_bug.cgi?id=4059)). These differ; test it.
- **Hiding and deferring do not combine.** Three independent reports: with the indicator hidden, the
  deferral stops working [report] (SDL and Solar2D above,
  [gist](https://gist.github.com/Amzd/01e1f69ecbc4c82c8586dcd292b1d30d)). Apple does not document it.
  Those reports are old and mostly about the bottom edge.

### Status bar

- `prefersStatusBarHidden` plus `setNeedsStatusBarAppearanceUpdate()`; the animation comes from
  `preferredStatusBarUpdateAnimation`, fade by default [doc]
  ([UIKit](https://developer.apple.com/documentation/uikit/uiviewcontroller/preferredstatusbarupdateanimation)).
- Hiding it does not shrink the top safe area where the camera area is larger, but does elsewhere.
  WebKit adds the lost height back by hand so its page does not move [code]
  ([`WKFullScreenViewController.mm`](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/UIProcess/ios/fullscreen/WKFullScreenViewController.mm)).

### `UIScreenEdgePanGestureRecognizer`

- Takes pans that start near the given edges, relative to the interface orientation, first touch only
  [doc] ([UIKit](https://developer.apple.com/documentation/uikit/uiscreenedgepangesturerecognizer)).
- Nothing in Apple's pages excludes `.top`, and nothing says it works beside the system's gesture.
  Expect the system to win unless the edge is deferred [inference].

### Page geometry in WKWebView

- `obscuredContentInsets` shrink the layout viewport. Areas inside them "should be covered by UI
  elements managed by the client", and WebKit adjusts fixed and sticky elements near those edges
  [doc in code] ([`WKWebView.h`](https://github.com/WebKit/WebKit/blob/main/Source/WebKit/UIProcess/API/Cocoa/WKWebView.h)).
  With no interface left, the insets should be zero except where hardware needs room [inference].
- `setMinimumViewportInset(_:maximumViewportInset:)` gives pages stable `svh` and `lvh` units: the
  minimum is the "maximally collapsed" interface, the maximum the "maximally expanded" one [doc in
  code, same file]. Frameless is a new most-collapsed state if it goes beyond today's hidden state.
- Plain has measured that `obscuredContentInsets` alone does not move the scroll range, so the scroll
  view's inset has to follow, and that switching once at rest, not per frame, avoids jumps
  (`docs/decisions.md`, `docs/research/scroll-chrome.md`).

### Full screen asked for by a page

- `isElementFullscreenEnabled` is off by default. When on, WebKit takes the web view out of the app's
  view hierarchy during full screen [doc]
  ([WebKit](https://developer.apple.com/documentation/webkit/wkpreferences/iselementfullscreenenabled)).
- Safari offers it on iPad, not iPhone [doc]
  ([MDN data](https://github.com/mdn/browser-compat-data/blob/main/api/Element.json)). Plain does the
  same (`docs/decisions.md`, "Fullscreen video").
- `fullscreenState` tells the app when it happens [doc in code, `WKWebView.h`].

## 4. Safety

- **The danger.** Whoever controls every pixel can draw a fake browser. The Fullscreen standard: tell
  the user something is full screen, and "provide a means of exiting fullscreen that always works and
  advertise this to the user", to stop a site "recreating the user agent or even operating system
  environment" [doc] ([section 8](https://fullscreen.spec.whatwg.org/#security-and-privacy-considerations)).
- **The inception bar** (2019): once Chrome on phones hid its address bar on scroll, a page drew a fake
  one and trapped scrolling so the real one never came back. The author's remedy: keep a small strip
  that says the bar is collapsed [report]
  ([James Fisher](https://jameshfisher.com/2019/04/27/the-inception-bar-a-new-phishing-method/)).
- **Chromium's rules** [doc]
  ([URL display guidelines](https://chromium.googlesource.com/chromium/src/+/main/docs/security/url_display_guidelines/url_display_guidelines.md)):
  - Outside full screen and scrolling by the user, a page "must not be able to programmatically keep
    the address bar persistently hidden".
  - With a bottom address bar on phones, "focusing any editable element on a web page should force
    browser controls visible and display the page's origin directly above the virtual keyboard".
    Otherwise a page can draw a fake address bar above the keyboard during sign-in.
- **Chromium's full-screen bubble** shows for 3.8 s and may show again on input after 15 minutes [code]
  ([`exclusive_access_bubble.h`](https://github.com/chromium/chromium/blob/main/chrome/browser/ui/exclusive_access/exclusive_access_bubble.h)).
  Chromium says the toast is not the only signal (the animation is another) and that it will show
  "the trusted browser UI" in sensitive moments [doc]
  ([Fullscreen FAQ](https://chromium.googlesource.com/chromium/src/+/main/docs/security/fullscreen.md)).
  Helium shortens the bubble to 2.5 s [code]
  ([patch](https://github.com/imputnet/helium/blob/0.23.4/patches/helium/ui/exclusive-access-bubble.patch)).
- **WebKit on iOS** names the site in the banner, scores touches, and stops the page when they look
  like typing: "It looks like you are typing while in full screen ... may be showing a fake keyboard"
  with Exit and Stay [code, `WKFullScreenViewController.mm`]. This runs only in WebKit's own full
  screen, not when an app hides its own bars [inference].
- **Still current:** SquareX (2025) showed a sign-in page mirrored in full screen and says Safari's only
  sign, a swipe animation, is too weak and that Apple does not plan a change [report]
  ([release](https://securityboulevard.com/2025/05/fullscreen-bitm-attack-discovered-by-squarex-exploits-browser-fullscreen-apis-to-steal-credentials-in-safari/)).

**App Review** [doc] ([guidelines](https://developer.apple.com/app-store/review/guidelines/)). No rule
found that forbids hiding a browser's interface. Those that could matter:

- 2.5.9: apps that alter or disable "native user interface elements or behaviors" are rejected. Taking
  the top swipe is an API Apple offers, so the risk looks low [inference].
- 2.5.19 (no hidden or undocumented features) and 2.3.1 (describe new features in the review notes):
  the way back should be explained to the reviewer.
- Default browsers must offer an address field, search or bookmarks "on launch" [doc]
  ([requirements](https://developer.apple.com/documentation/xcode/preparing-your-app-to-be-the-default-browser)).
  Starting the app frameless would test that rule [inference].

## 5. Not verified

- Anything on a device: the top swipe with deferral on iOS 27, the tab's look today, the Siri swipe
  under deferral, both Duo screens, iPad windows, the home indicator's timing.
- Whether a tap at the top still reaches the app as a status bar tap when the status bar is hidden.
- Full-screen modes in Arc Search, Brave, Edge, Opera, Vivaldi and Firefox on iPhone: no reliable
  source for an exit gesture or a hint. Books, and the system video player's controls: not confirmed.
- The replies in Apple's developer forum threads; the forum blocks automated reading.
- How long any browser's first-use hint shows, apart from the banners above.

## 6. What this means for Plain

These are suggestions, not decisions.

1. **Suggestion: make a tap on the bottom edge the main way back.** Safari on iPhone documents it,
   Plain's hidden bar already uses it, and no system swipe competes for a tap. Main risk: it is
   invisible, so it needs the hint, and it takes taps from a page's own controls in that strip.
2. **Suggestion: treat a top swipe as a second way, only after a device test.** It fits Apple's
   "swiping down", but on iOS 27 the whole top edge has system swipes. Deferring makes people swipe
   twice for Siri, notifications and Control Center, and probably means keeping the home indicator.
   Without deferral, expect the system to win.
3. **Suggestion: the way back must never depend on the page.** It should work on pages that take every
   touch, and with VoiceOver and Switch Control, where the interface should simply stay.
4. **Suggestion: only the person starts it.** Never a page, never at launch.
5. **Suggestion: bring the interface, with the site's name, back when a page field gets the keyboard.**
   This is the most useful safety rule found. Also bring it back for permission prompts, sign-in,
   alerts, certificate or load errors, and a move to another site.
6. **Suggestion: let the hint do both jobs.** Name the site and the way back ("example.com. Tap the
   bottom edge to go back."), about 4 s as WebKit does. The teaching version can be dismissed for good;
   a short site label on later entries keeps the safety part.
7. **Suggestion: show the interface over the page, not by pushing it.** Page shift is a
   long-running complaint about Helium. Change insets once, at rest.
8. **Suggestion: keep a small sign for loading and for a new tab.** Helium's users missed both.
9. **Suggestion: hide the status bar only if the picture needs it.** Keeping it avoids safe area
   changes, keeps the time and battery, and keeps the status bar tap as another way back.

## Top edge, measured

Measured 2026-12-24 with a small test app: a full-screen `WKWebView`, a
`UIScreenEdgePanGestureRecognizer` (`.top`), and a plain pan that accepts touches starting in the top
60 pt. Swipes and taps were synthetic (XCUITest), portrait only. Phone: iPhone 14 Pro, iOS 27.2.1.
Simulators: iPhone 17, iPhone Duo outer screen and iPad Pro 13-inch, iOS 27.2.

**Who gets a pull down from the top.** Each cell is the number of first swipes iOS took, out of 15
(left, center and right; starting 1, 10, 20, 30 and 45 pt down).

| Setting | iPhone 14 Pro | iPhone 17 simulator | Duo outer simulator |
|---|---|---|---|
| 1. Status bar hidden, no deferral | 9 | 9 | 9 |
| 2. Top edge deferred | 0 | 0 | 0 |
| 3. Top edge deferred, home indicator hidden | 0 | 0 | 0 |
| 4. Status bar shown, no deferral | 9 | 9 | not run |

- **No deferral.** iOS takes the right side at every height tried, the left side down to 20 pt (10 pt on
  the Duo) and the center at 1 pt (10 pt on the Duo). The app's touch is cancelled or never arrives.
  Swipes that start lower reach the app whole.
- **Deferral.** Every swipe that reached the app stayed with it to the end. On the phone 13 of 15 first
  swipes did; the other 2, 1 pt down in the corners, reached neither the app nor a system surface.
  The iPhone 17 simulator also lost 3 that started on the camera area; the phone did not. The Duo
  lost none.
- **Hiding the home indicator did not switch the deferral off**, unlike the old reports in section 3.
- **The system's tab.** With deferral, a swipe from the very edge also shows a small tab with an arrow.
  Three swipes from one point, a few seconds apart, never opened a system surface. Two quick swipes
  in a row were not measured, so the number needed to reach iOS is not known.
- **With the status bar shown**, the app received no touch at all from swipes that started on it.
- **Recognizer.** The edge recognizer began only for swipes starting 1 pt down, never from 10 pt or
  lower. The plain pan began from every start point in the top 45 pt.

**The page** (Duo outer simulator, deferral on, center, one swipe per case):

- Recognizing at the same time as the page: the page scrolls and pull to refresh fires along with the
  app's pull.
- Page scrolling made to wait for the app's pull, with no simultaneous recognition: the page stays
  still and does not refresh.
- A page that cancels touch events: the app's pull still works with simultaneous recognition, but
  never begins in the second setup. A real design needs both: recognize beside the page's touch
  handling, and make only page scrolling wait. That combination was not tested.

**First tap in the bottom 44 pt, home indicator hidden.** One tap after 5 to 6 s without a touch, on a
fresh launch and again after scrolling, 2 to 43 pt from the bottom.

| Screen | First tap reached the app |
|---|---|
| iPhone 14 Pro | 52 of 52 on the glass; 0 of 8 at 2 pt from the bottom in the corners |
| Duo outer simulator | 22 of 22 |
| iPad Pro 13-inch simulator | 22 of 22 |

On the simulators the indicator was read from the pixels as gone before every tap. On the phone,
pictures of 8 of the taps show it gone before and back after. The corner misses probably lie outside
the rounded glass [inference].

**Status bar tap.** With the status bar hidden, no tap at the top called
`scrollViewShouldScrollToTop` (0 of 48 on the phone). With it shown, 10 of 12 did.

**What this does not prove.** Controls on the phone: from the Home Screen, long synthetic pulls opened
Notification Center (left and center) and Control Center (right), so these swipes do reach the
system's gestures. A shorter pull let Notification Center fall back. A synthetic swipe is still one
exact point moving in a straight line. A real finger must check:

- a thumb's wide contact, a pull that starts off the glass or in a case, and slow or slanted pulls;
- two quick swipes, and how the tab looks and feels during a pull;
- the new Siri swipe: the center opened Notification Center on the phone, and the simulators run
  with Siri's services off, so Siri under deferral is untested.

Also not tested: the Duo's inner screen, the top edge on iPad, iPad windows, landscape.
