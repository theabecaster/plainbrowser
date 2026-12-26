# Frameless mode: prior art, reusable code and the plan's numbers (2026-12-24)

Second round, after `frameless.md` (Helium, Safari, WebKit full screen, system edges, spoofing).

- **[doc]** the maker's documentation, page opened.
- **[code]** read in source code; the link names the file and line.
- **[report]** a user's post, page opened, with the number of people who said it.

Sections 1 to 5 hold only what a source says. Conclusions are in section 6. Nothing was tested on a
device or simulator. Links to code are pinned to the commit read.

## 1. How other apps enter, leave and teach it

| App | In | Back | Teaching | Evidence |
|---|---|---|---|---|
| NetNewsWire, iPhone (articles in a web view) | Tap the title bar, or the setting "Read in Full Screen" | Tap a clear 44 pt strip at the top or the bottom edge | None found in the code read | [doc] [Help](https://netnewswire.com/help/ios/6.0/en/reading-articles.html): "tapping at the top of the screen. Tap again to turn it off"; [code] section 2 |
| Procreate | Tap with four fingers | Four fingers again, "or tap the Full Screen indicator in the top left corner" | The indicator stays on screen | [doc] [Handbook](https://help.procreate.com/procreate/handbook/interface-gestures/interface) |
| Procreate, automatic | Starts when painting starts | "Once you lift off the canvas, the interface will return after the set delay"; a slider sets it | Not described | [doc] [Preferences](https://help.procreate.com/procreate/handbook/actions/actions-preferences) |
| Concepts | Tap with four fingers | Again, or "a small icon is left in the corner" | The icon | [report, 1 person, 2022] [SketchUp forum](https://forums.sketchup.com/t/shortcut-to-toggle-ui/198012) |
| Photos | "tap it to hide the controls onscreen" | "Tap it again to show the controls" | Only the manual, as far as found | [doc] [iPhone User Guide](https://support.apple.com/en-hk/guide/iphone/iph3d267610/ios) |
| Books | Not described | "You may need to tap the page to display the Menu button" | Only the manual, as far as found | [doc] [iPhone User Guide](https://support.apple.com/guide/iphone/read-books-iphc1af7c57/ios) |
| Maps, Look Around | A full-screen button | The matching exit button | The button | [doc] [iPhone User Guide, iOS 16](https://support.apple.com/en-kz/guide/iphone/iph65703a702/16.0/ios) |
| CoMaps | "A long tap on the map hides the interface" | The same long tap | Its help page | [doc] [Support](http://comaps.app/support/how-to-hide-all-buttons-and-display-just-the-map/) |
| Zen on desktop, compact mode | Menu or shortcut | Pointer to the edge; a shortcut keeps the bar out | None in the manual | [doc] [Manual](https://docs.zen-browser.app/user-manual/compact-mode) |
| Arc for Mac | "Choose View > Hide Sidebar" | "until you bring it back" | Not described | [report, a review] [TidBITS](https://tidbits.com/2023/05/01/arc-will-change-the-way-you-work-on-the-web/) |
| Android, any full-screen app | The app asks | Swipe down from the top | A bubble until "Got it" | [code] below |

**Android's bubble** [code]
([`ImmersiveModeConfirmation.java`](https://github.com/aosp-mirror/platform_frameworks_base/blob/1cdfff555f4a/services/core/java/com/android/server/wm/ImmersiveModeConfirmation.java),
[`strings.xml`](https://github.com/aosp-mirror/platform_frameworks_base/blob/1cdfff555f4a/core/res/res/values/strings.xml#L5235)):

- Words: "Viewing full screen", "To exit, swipe down from the top of your screen", button "Got it".
- No time limit and no count in this class. It shows on each entry until confirmed, then never again:
  the answer is saved per user (lines 124 to 188).
- It leaves when the app leaves full screen. That alone does not mark it confirmed (line 186).
- It comes down 96 dp in 250 ms, fast at first (lines 274 to 275).

**What people said.** Small numbers; no general claim is made from them.

- *A control that never leaves:* three TidBITS commenters disliked that Books keeps its menu button and
  hides the rest behind it ("I'm pretty annoyed at the always-on chrome") [report, 3]
  ([TidBITS](https://tidbits.com/2022/10/03/apples-books-ios-16/)).
- *The clock tap is lost:* two NewsBlur readers could no longer tap the clock to reach the top once the
  status bar was hidden. The developer agreed to add a preference [report, 2]
  ([forum](https://forum.newsblur.com/t/add-a-preference-to-show-status-bar-on-fullscreen-view-on-ios/7792)).
- *Swipe back stops working:* three NetNewsWire users, in 2020 and 2026
  [report, 3] ([#1970](https://github.com/Ranchero-Software/NetNewsWire/issues/1970),
  [#5097](https://github.com/Ranchero-Software/NetNewsWire/issues/5097),
  [#5098](https://github.com/Ranchero-Software/NetNewsWire/issues/5098)).
- *Text selection stops working:* reported by one contributor and confirmed by a second person
  [report, 2] ([#3287](https://github.com/Ranchero-Software/NetNewsWire/issues/3287)).
- *The page shifts when the bar toggles:* one Zotero user; the developer was aware [report, 1]
  ([forum](https://forums.zotero.org/discussion/132047/epub-reader-on-ipad-top-toolbar-toggle-re-renders-shifts-text)).
- *Praise:* one NetNewsWire user, in a request for navigation gestures: "I love full screen" [report, 1]
  ([#1460](https://github.com/Ranchero-Software/NetNewsWire/issues/1460)).

## 2. Open-source code

| Project, license | What it solves | How |
|---|---|---|
| NetNewsWire, MIT | Hidden bars over a web view, with edge taps | [`WebViewController.swift`](https://github.com/Ranchero-Software/NetNewsWire/blob/c3e1006b5039/iOS/Article/WebViewController.swift#L304) lines 304 to 344 and 908 to 966. Two clear 44 pt views above the web view move in while the bars are hidden. It hides the navigation bar, toolbar and status bar, and turns the bottom scroll edge effect off, since a leftover effect covered the end of the article. iPhone only. |
| Signal, AGPL-3.0-only | A floating button that comes and goes with scrolling | [`ConversationScrollButton.swift`](https://github.com/signalapp/Signal-iOS/blob/8bbac7867195/Signal/ConversationView/ConversationScrollButton.swift#L73): a 40 pt circle. [`ConversationViewController+UIScrollView.swift`](https://github.com/signalapp/Signal-iOS/blob/8bbac7867195/Signal/ConversationView/ConversationViewController%2BUIScrollView.swift#L45): shown more than one page from the end, 0.2 s fade, an interrupted fade is replaced. |
| WebKit, no license reported by GitHub; check each file | Controls and a banner that leave by themselves; the home indicator hides and shows with them | [`WKFullScreenViewController.mm`](https://github.com/WebKit/WebKit/blob/1aa3d3d035b6/Source/WebKit/UIProcess/ios/fullscreen/WKFullScreenViewController.mm#L66) |
| Chromium iOS, BSD-3-Clause | Bar collapse and its thresholds | [`fullscreen_constants.h`](https://github.com/chromium/chromium/blob/668d4c040c77/ios/chrome/browser/fullscreen/model/fullscreen_constants.h) |
| DuckDuckGo, Apache-2.0 | Bar collapse, with special care for short pages | [`BarsAnimator.swift`](https://github.com/duckduckgo/apple-browsers/blob/0d258f0912a0/iOS/DuckDuckGo/Main/BarsAnimator.swift#L24) |
| Brave, MPL-2.0 | Bar collapse from drag, speed and projected distance | [`ToolbarVisibilityViewModel.swift`](https://github.com/brave/brave-core/blob/8416af8613a4/ios/brave-ios/Sources/Brave/Frontend/Browser/ToolbarVisibilityViewModel.swift#L76) |
| Firefox iOS, MPL-2.0 | Bar collapse; off for VoiceOver | [`TabScrollHandler.swift`](https://github.com/mozilla-mobile/firefox-ios/blob/2714b6c2e2b2/firefox-ios/Client/Frontend/Browser/TabScrollController/TabScrollHandler.swift#L118) |
| Readium, BSD-3-Clause | Reading place across layouts | [`utils.js`](https://github.com/readium/swift-toolkit/blob/56821b0e0454/Sources/Navigator/EPUB/Scripts/src/utils.js#L193): a share of the page's height, or a quoted text with the words before and after it |
| Zen, MPL-2.0 | Desktop compact mode | [`ZenCompactMode.mjs`](https://github.com/zen-browser/desktop/blob/601f117baf30/src/zen/compact-mode/ZenCompactMode.mjs), [`compact-mode.yaml`](https://github.com/zen-browser/desktop/blob/601f117baf30/prefs/zen/compact-mode.yaml) |

**May Plain (AGPL-3.0-only) reuse it?** Any copy needs its notice kept and a line in `docs/decisions.md`.

- Signal: the same license, stated in the file header [code].
- MPL-2.0: yes. It names the GNU Affero GPL 3.0 as a "Secondary License"
  ([1.12](https://www.mozilla.org/en-US/MPL/2.0/)); the files must stay available under the MPL too, and
  must not be marked incompatible ([FAQ, Q14](https://www.mozilla.org/en-US/MPL/2.0/FAQ/)) [doc].
- Apache-2.0: "can therefore be included in GPLv3 projects"
  ([Apache](https://www.apache.org/licenses/GPL-compatibility.html)) [doc]. That page is about the GPL.
- MIT and BSD-3-Clause: usually treated as compatible; the GNU page that says so did not load.

A search of Firefox, Brave, DuckDuckGo, Chromium and WebKit for `prefersHomeIndicatorAutoHidden` found it
only in Firefox, in a screen that is not the browser and a helper controller. The search missed WebKit's
own use of it (above), so an empty result is not proof.

## 3. What Apple already provides

Read in the installed SDK, iOS 27.3; the 27.2 SDK was not on the machine. "Since" is the header's own mark.

| Part | What it does |
|---|---|
| `preferredVerticalBarBehavior`, since 27.1 | **"Treat it as a stable choice ... don't toggle it for a single view controller as a function of that view's state. To hide the bars and status bar on a given screen rather than change the layout, use the visibility APIs instead."** Changing it is animated by the system: "content reflows" and the status bar changes axis. Also in [Apple's documentation](https://developer.apple.com/documentation/uikit/uiviewcontroller/preferredverticalbarbehavior). |
| `UIScrollEdgeEffect.isHidden`, since 26 | Turns the blur at one edge of a scroll view off |
| `UIGlassContainerEffect.spacing`, since 26 | "the distance between elements at which they begin to merge" |
| `glassEffectID`, `GlassEffectTransition.matchedGeometry` and `.materialize` | Morphing between glass shapes. SwiftUI only: not in `UIGlassEffect.h` |
| `NSSymbolDrawOnEffect`, `NSSymbolDrawOffEffect` | Draws a symbol in or out where it is. The header has nothing for moving its parts across the screen |
| TipKit `MaxDisplayCount`, `MaxDisplayDuration` (since 18) | Limits for a tip. A tip can be ended with `.actionPerformed` |

Human Interface Guidelines [doc]:

- [Buttons](https://developer.apple.com/design/human-interface-guidelines/buttons): "a hit region of at least 44x44 pt".
- [Offering help](https://developer.apple.com/design/human-interface-guidelines/offering-help): tips of "one or two
  sentences"; people "who've already used a feature won't appreciate" one.
- [Materials](https://developer.apple.com/design/human-interface-guidelines/materials): Liquid Glass is for controls and
  navigation; "Use the regular variant when background content might create legibility issues".
- [Going full screen](https://developer.apple.com/design/human-interface-guidelines/going-full-screen): the home indicator
  hides by itself soon after someone switches to the app; "Whenever possible, retain this behavior".

## 4. Parts of Plain to reuse

Paths are under `Packages/PlainKit/Sources`.

| Need | Existing part |
|---|---|
| Reading place at a new width | `ContentModeScripts.place` and `.restore` (`WebEngine/ContentModeScripts.swift`, 87 to 200), called from `WebViewPool+ContentMode.swift`. It already skips fixed headers, checks the element's text, falls back to the scroll fraction and stops when the reader touches the page |
| Way back | `revealEdge` (`ShellUI/BrowserViewController.swift`) |
| Floating button | `JumpToLatestButton` (`FeatureUI/Messages/ConversationViewController.swift`, 6114): interactive glass, 44 pt, comes and goes on `Motion.quick` with a 12 pt move |
| Glass | `Glass.makeView` (`DesignSystem/Glass.swift`); `ChromeScrim` for legibility over a page |
| Hint card | `DarkPagesSuggestionView` (`ShellUI`): glass, timed, leaves on a swipe, longer under VoiceOver |
| Hint counting | `SwitcherHintRecord` (`BrowserCore`): shown count, retired once the gesture is used |
| One tip per launch | `FeatureTips.claimLaunchSlot()` (`ShellUI/FeatureTips.swift`) |
| Motion | `SpringDriver`, `Motion.toolbarHide`, `Motion.toolbarSnap`, `Motion.statusItemsFade`, `Motion.crossfade` |
| Haptics | `HapticFigure` with `HapticFigurePlayer`; `PaperHaptics` shows how taps follow a motion |
| Edge effects | `hideChromeEdgeEffects()`, `showStatusEdgeEffect(_:)` (`ShellUI/BrowserViewController+Tab.swift`, 1736 and 1746) |

`ToastView` is Plain's one look for short messages (`docs/ui-reference.md`, "The toast"). It is paper, has one
button at most and no ×. The planned hint is glass with an ×, so it is a second look for a short message.

## 5. The plan's numbers

`FC` is `BrowserCore/FixedChoices.swift`. "Supported" means others use a like value for a like purpose.

| Number | Others | Plain today | Verdict |
|---|---|---|---|
| Icon, 48 pt | Apple: at least 44. Signal's scroll button: 40 | 48: pill and bar (`ChromeModel.swift` 48, 49). 44: `Metrics.tapTarget` | Supported |
| Icon fades 4 s after the last scroll | Controls after the last touch: WebKit 4.0 s (line 68), Android Media3 5 s ([`PlayerControlView.java`](https://github.com/androidx/media/blob/c2ad13e8f34b/libraries/ui/src/main/java/androidx/media3/ui/PlayerControlView.java#L359)). Zen's bar, one case: 1 s | Toast 4 s (FC 1525) | Supported |
| 120 pt of reading before the icon, top bar | Bar collapse: Chromium 140, DuckDuckGo 80. Nobody found who offers a button this way | 120 past the pill, after 56 to reach it (FC 1560, 1564) | Supported as a hiding distance; **no data** for offering a button |
| Page of two screens or more | Firefox hides its bar once the page is one screen plus two toolbar heights. Signal's button: one page from the end | Two screens for hiding the bar (`BrowserViewController.swift` 1909) | **No data** for two; those found are lower |
| Hint at least 4 s | WebKit's banner 4.0 s, 1 s at least. Chromium's bubble 3.8 s. Android: until "Got it" | Toast 4 s, 8 s when it says what to do (`docs/ui-reference.md`) | Supported by others; Plain's own rule says 8 |
| Hint at most 3 times | No cap found. Android: every entry until confirmed. WebKit: each time the app becomes active. Chromium: again after 15 minutes | 3 for the taught swipe (FC 1730); 1 for tips | **Contradicted** |
| Strip, 34 pt (home indicator) | NetNewsWire 44. Apple: at least 44 | The bottom safe area, measured as 34 on the Duo's inner screen (`docs/research/notes.md`) | **Contradicted** |
| Strip, 16 pt (no home indicator) | The same | 16 (`ChromeModel.swift` 63), one of several ways back | **Contradicted** as the only way back |
| Strip, 32 pt (no home indicator, frameless) | The same | New | **Contradicted** |
| Going in, 0.5 s | WebKit 0.1 s. Zen 0.1 s spring. Signal 0.2 s. Helium 0.2 s. Brave 0.25 s. Android bubble and Media3 0.25 s. Chromium 0.2 to 0.5 s | 0.35 for the same bar leaving (`Motion.toolbarHide`); 0.5 for `paperDuration` | **Contradicted**: only Chromium's upper limit reaches it |

A spring's length is not the moment it stops, so the last row compares unlike curves in part.

## 6. Suggested improvements to the plan

Best first. The idea itself stays. These are conclusions, not findings.

1. **On the Duo's outer screen, do not turn `preferredVerticalBarBehavior` off while frameless.** Apple says not
   to toggle it with a view's state, and names the bars' visibility instead (section 3). First test hiding the
   toolbar, navigation bar and status bar there. Whether the bar's column goes with them is not verified. If it
   stays, record in `docs/decisions.md` why Plain departs from Apple's guidance.
2. **One strip height, 44 pt, on every screen.** It meets Apple's minimum and matches NetNewsWire, and it removes
   the separate 32 pt case. The cost: 10 pt more of the page's lower edge takes taps where the strip is 34, so
   the page's bottom inset has to follow it.
3. **Drop the limit of three hints.** Show it on each entry until the strip has been used once, as Android does
   until "Got it". The hint teaches the one way back that is always there on a phone, and this is one rule less.
4. **Test swipe back and text selection while frameless.** NetNewsWire broke both. Add them to the UI tests.
5. **Use `Motion.toolbarHide` (0.35 s) for going in.** It is nearer to what others use and needs no new token.

## 7. Not found or not verified

- No source opened for: Kindle, Readwise Reader, Instapaper's way back, Freeform, camera apps, the system video
  player's timing, Arc's hover, Vivaldi or Orion code, Edge and Opera.
- Edge strip sizes and timing in Safari, Photos and Books: Apple gives none.
- Anyone offering a floating full-screen button while the bar slips away: none found.
- Whether hiding the bars frees the vertical bar's column on the Duo, and any behavior on a device.
