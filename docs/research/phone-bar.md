# A calmer phone bar (2026-11-29)

Owner: "on regular non-Duo iPhones the bottom bar is kind of crowded. Research and design a nicer
one, more fitting to our 'Plain' app name, while not taking away any features the user already
has."

Scope: iPhones in portrait (SE, 13 mini, 17, Pro Max), where Plain draws its own bottom bar. The
Duo's outer screen keeps the system's vertical bar and the wide screens keep the top bar; no option
here changes them. Nothing ships: the three options are prototypes behind a Debug-only launch
argument, `-PlainBarVariant A|B|C` (`ShellUI/PhoneBarVariant.swift`); without it every build is
today's bar.

**Bottom line: recommend A, one row.** Back on the left, the pill in the middle, Tabs and More on
the right. Forward joins Back only while there is somewhere forward. The bar loses its second row
and drops from seven glyphs to four. Every feature stays reachable:
- **New Tab** moves into the tabs menu (first item) and the page sheet. The pill already does New
  Tab's job in one tap: a new query typed there opens a new tab.
- **Forward** shows in the bar only when it can act.

The one real cost: on 375 pt phones (SE, mini) the pill is narrower and long hosts lose their
start. The refinements below limit that. Codex's review ranked A, then C, then B in both rounds
(§6).

What the owner picks between:

| | Today | **A: one row, four** | B: one row, three | C: two rows, three |
|---|---|---|---|---|
| Visible on a page | pill + ‹ › ⧉ + ⋯ (two rows) | ‹ · pill · ⧉ ⋯ | ‹ · pill · ⋯ | pill, then ‹ ⧉ ⋯ |
| Chrome at rest, iPhone 17 | 136 pt (16%) | 82 pt (9%) | 82 pt (9%) | 136 pt (16%) |
| Switcher | 1 tap | 1 tap | swipe up, or More then Tabs | 1 tap |
| New Tab | 1 tap | the pill, the tabs menu, the sheet | the pill, the sheet, More's hold | as A |
| Forward | 1 tap when it applies | 1 tap when it applies | 1 tap when it applies | More, then Forward; the edge swipe |
| Pill on a 375 pt phone | 343 pt | 199 pt (155 with Forward) | 243 pt | 343 pt |

Try them: a Debug build with `-PlainBarVariant A` (or `B`, `C`); without it the bar is today's.

**Why A.**
- **It is the shape the field converged on.** Safari 27 has Back, the pill and Tabs; every browser
  keeps the address, the tabs and a menu in sight (§2). Plain already uses this shape twice: the
  start screen (the pill with Tabs and More) and landscape. With A, the page, the start screen and
  landscape become one family.
- **It removes what is rare or duplicated, and keeps what is used.** Forward's slot is empty on
  most pages. The "+" duplicates the pill, where a new query already opens in a new tab and Back
  returns. Back, the switcher and More stay one tap away.
- **It is the calm the name promises.**
  - Three pieces of glass (the HIG's limit), four glyphs and the host.
  - 54 pt more page on every phone.
  - Nothing new to learn: no new gesture, and no new haptic.
- **B is calmer but hides the switcher.** Apple shipped that in iOS 26 and took it back in iOS 27.
- **C is the safe change, but not a lighter one.** It keeps the same height and the same two bars.

**A as recommended** (all in the prototype, `-PlainBarVariant A`):
- **The row:** `[‹] [ pill ] [⧉ ⋯]`. Forward joins Back's capsule while there is somewhere
  forward; that is an explicit exception to hide-in-place, done as the inner screen's top bar
  already does it.
- **Reading:** the bar collapses as today; once the capsules leave, the reading pill takes the
  whole row.
- **Narrow pill:**
  - The Page Appearance glyph gives its room to the host when the host wouldn't fit beside it.
    Site Settings and the page sheet keep the control.
  - A private page keeps "Private" and cuts the host at its head ("…per.apple.com"). When that
    would leave fewer than ten host characters, the word gives way to the mark.
- **New Tab:**
  - The pill: a quick way into a new search, which opens in a new tab.
  - The tabs menu's first item.
  - A New Tab chip in the page sheet.
  - The swipe past the last tab, and ⌘T.
  - The one-time tip on Tabs would read "Touch and Hold for New Tab and More".
- **Unchanged:** the pill and its Reload, the gestures, the search sheet, the start screen, the
  haptics, and the Duo's vertical bar and top bar.

**Before it ships** (not done here): the rules move into `ControlRules` with tests, and these
docs change: docs/state-rules.md §3 and §8, docs/ui-reference.md "Chrome", and docs/decisions.md.
It also needs:
- Forward's width change waits while a finger is on the bar.
- A recognizable disabled Back on Night.
- 44 pt targets.
- VoiceOver's order: Back, the pill, Tabs, More.
- The perf gate.
- The full matrix: large text, landscape, iPad compact windows.
- The B and C code removed.

**If the owner wants one-tap "+" back:** `[‹] [pill] [⧉ + ⋯]` costs the pill another 44 pt
(155 pt on an SE, 111 with Forward), which brings back the crowding on small phones. It was
not prototyped.

## 1. Today

At rest on a page the bottom holds two full-width glass rows: the pill (48 pt: the Page Appearance
glyph while Plain changes the page, the lead word and host, Reload or Stop) and, 6 pt under it, the
button capsule (48 pt: Back, Forward, Tabs, New Tab, More). With the home indicator that is 136 pt
of an iPhone 17's 874 (16%) and 110 pt of an SE's 667 (16%). It shows seven or eight glyphs plus
the host, and Forward's empty slot when there is nowhere forward. A one-row bar is 82 pt (9%) on
the 17 and 56 pt (8%) on the SE. The start screen already uses one row: the pill, then More (and
Tabs) beside it.

## 2. Research

Tags: [V] read on the official or primary page; [S] a secondhand article; [U] not confirmed.

| Browser | Visible at rest on a page (left to right) | Folded away | Source |
|---|---|---|---|
| Safari, iOS 26 Compact (the default) | Back, the address pill (Reload inside), "•••" | Tabs, Share, Bookmarks into "•••"; Tabs also the swipe up; New Tab the swipe past the last tab and the menu. Forward came in beta 2: Back splits into Back and Forward | [V] [Apple: Change the layout](https://support.apple.com/guide/iphone/change-the-layout-ipha9ffea1a3/ios), [S] [9to5Mac](https://9to5mac.com/2025/06/12/iphone-ios-26-safari-new-compact-design/), [S] [MacRumors](https://www.macrumors.com/2025/06/23/ios-26-beta-2-safari-design-change/) |
| Safari, iOS 26 criticism | | Tabs, Share and Bookmarks hidden; swipe up mis-hits the home gesture | [S] 9to5Mac above; [S] [Geekschalk](https://geekschalk.com/safari-tabs-ios-27/) |
| Safari, iOS 27 Compact | Back, the pill (a page menu at its leading end, Share in it), **Tabs** (replaces "•••") | Share into the page menu or a long press on the pill; Bookmarks, Reading List and History to the start page. Tabs' long press: New Tab, New Private Tab, tab groups | [S] [Cult of Mac](https://www.cultofmac.com/news/safari-features-ios-27), [S] Geekschalk above, [S] [MacStories](https://www.macstories.net/?p=197552) |
| Safari, Bottom layout | the full-width field, then Back, Forward, Share, Bookmarks, Tabs | minimizes on scroll to look like Compact | [S] 9to5Mac above |
| Chrome iOS (omnibox at the bottom) | the omnibox, then Back, Forward, New Tab, the tab switcher, "•••" | | [V] [Google blog](https://blog.google/products/chrome/customize-chrome-ios-address-bar/), toolbar [U] |
| Arc Search | the tab stack (bottom left), "+" (search), the page menu (right); no address bar at rest | Back and Forward into the page menu ("vestigial"); Back is the edge swipe | [S] [MacStories](https://www.macstories.net/reviews/arc-search-for-iphone/), [S] [TidBITS](https://tidbits.com/2024/02/15/arc-gains-instant-links-tab-grouping-and-arc-search-iphone-app/) |
| Firefox iOS (2025 redesign) | the address bar, then Back/Forward, New Tab, Tabs, the menu | the menu streamlined into sub-menus; users complained Share took more taps | [U] [Mozilla Connect](https://connect.mozilla.org/t5/discussions/mobile-glow-up-meet-the-new-firefox-ios-toolbar-and-menu/m-p/81707) |
| DuckDuckGo iOS (Aug 2026) | one customizable slot, the tab switcher, the menu | the rest in the menu | [S] [PiunikaWeb](https://piunikaweb.com/2026/08/19/duckduckgo-ios-update-shortcut-options-toolbar/) |
| Orion iOS | the address bar in the bottom toolbar, swipe for tabs | item list not found | [U] |

| Guideline | Source |
|---|---|
| "Choose items deliberately to avoid overcrowding." "Prioritize only the most important items for inclusion in the main toolbar area." "Add a More menu to contain additional actions." | [V] [HIG: Toolbars](https://developer.apple.com/design/human-interface-guidelines/toolbars) |
| "Group toolbar items logically by function and frequency of use." "Minimize the number of groups… aim for a maximum of three." "Reduce the use of toolbar backgrounds and tinted controls." | [V] HIG: Toolbars |
| Liquid Glass: items in one group share one glass background; a fixed space splits groups. Tint only to convey meaning; monochrome icons reduce visual noise. | [V] [WWDC25 284](https://developer.apple.com/videos/play/wwdc2025/284), [V] [WWDC25 323](https://developer.apple.com/videos/play/wwdc2025/323) |
| "The More tab makes it harder for people to reach and notice content on tabs that are hidden." | [V] [HIG: Tab bars](https://developer.apple.com/design/human-interface-guidelines/tab-bars) |
| Hidden navigation: used in 57% of mobile tasks against 86% when visible, 15% slower, rated 21% harder. | [V] [NN/g: Hamburger menus](https://www.nngroup.com/articles/hamburger-menus/) |
| Gestures: "Not the only way to perform an important action." | [V] [HIG: Gestures](https://developer.apple.com/design/human-interface-guidelines/gestures) |
| More than four items on an iOS bar (five on the largest phones) "is just asking for trouble." | [V] [Hoober, UXmatters 2017](https://www.uxmatters.com/mt/archives/2017/07/design-for-fingers-touch-and-people-part-3.php) |

**What it says for Plain.**
- Every browser keeps three things in sight: the address, a way to the tabs, and a "more" menu.
- Back stays visible everywhere except Arc.
- What gets folded: Forward (made contextual), Share, Bookmarks and New Tab.
- Safari 26 also folded Tabs and Apple put it back in iOS 27 after complaints. NN/g's numbers say why: hidden things are used much less.
- So a calmer bar can lose Forward's standing slot and the "+" safely. Tabs should stay unless the option is meant as the extreme.
- One row is the shape every Compact-style bar converged on. Plain already draws it twice: the start screen (pill, then More) and compact height (Back/Forward, pill, Tabs/New Tab/More).

## 3. Every control and gesture on the bar, and where it lands

States from docs/state-rules.md §3 and §8. "Sheet" is the page sheet (More, or a long press on the
pill). "Tabs menu" is the long press on Tabs. **New** marks a way in that the prototype adds; every
other way already exists on `dev`. A: one row, four. B: one row, three. C: two rows, three
(section 4).

| Control or gesture | Today (states) | A | B | C |
|---|---|---|---|---|
| Back (tap; long press lists the pages behind) | Page: shown, dim with nothing behind; Start: hidden. Reader: closes it. A link's first page: closes the tab | Bar, leading capsule | Bar, leading capsule | Bar, leading slot |
| Forward (tap; long press lists the pages ahead) | Page: hidden in place until there is somewhere forward | Bar: joins Back's capsule while there is somewhere forward (the pill gives up 44 pt, one short spring); sheet's address row; trailing edge swipe; ⌘] | as A | Sheet's address row; trailing edge swipe; ⌘] |
| Tabs (tap: the switcher, its card alone with one tab) | Page; Start with others ≥ 1; hidden on an empty tab alone | Bar, trailing capsule | Swipe up on the pill (as today); **New** sheet chip "Tabs"; VoiceOver's Show All Tabs on the pill; ⌘⇧\ | Bar, middle slot |
| Tabs menu (New Tab, New Private Tab, Previous/Next, Show All, Reopen Closed Tab, Archived Tabs, windows, Close Tab, Close All) | Long press on Tabs | as today | **New**: long press on More. The items are also in the sheet (tabs' places) and the switcher (close, Close All) | as today |
| New Tab "+" (tap: the kind on screen, keyboard up) | Page: shown; Start: hidden | Tabs menu (first item); **New** sheet chip "New Tab"; the swipe past the last tab (the New Tab card); a tap on the pill and a new query (it opens in a new tab, and Back returns); ⌘T | Sheet chip; More's long press (tabs menu); swipe past the last tab; the pill; ⌘T | as A |
| "+"'s long press (the other kind) | Page | Tabs menu's New Private Tab; the sheet's Private Tab chip (as today); ⌘⇧N | as A, through More's long press | as A |
| More (the page sheet) | Every state | Bar, trailing capsule | Bar, trailing | Bar, trailing slot |
| Pill tap: the field (address selected, Copy, dictation, Browse for Me) | Page, Start | unchanged | unchanged | unchanged |
| Pill long press: the page sheet | Page | unchanged | unchanged | unchanged |
| Page Appearance glyph (in the pill) | While Plain changes the page | unchanged (the pill is narrower: §4) | unchanged | unchanged |
| Lead word and host ("Not Secure —", "Reader —", "Translated —", the private mark) | Page | unchanged; the host truncates sooner on 375 pt phones | unchanged | unchanged |
| Reload / Stop in the pill (long press: Reload Without Cache) | Loaded or loading page | unchanged | unchanged | unchanged |
| Progress along the pill | Loading | unchanged | unchanged | unchanged |
| Swipe the bar sideways: previous / next tab | Page, Start | on the pill and the capsules (as compact height today) | as A | unchanged |
| Swipe past the last tab: the New Tab card | Page, last in the list | unchanged | unchanged | unchanged |
| Swipe up from the bar: the switcher | Page; Start with a card | unchanged (the pill and both capsules) | unchanged, and now the only one-motion way to the switcher | unchanged |
| Pull to refresh | Loaded page | unchanged | unchanged | unchanged |
| Collapse on scroll: expanded, pill, hidden | Loaded page | unchanged: the capsules drop and fade, the pill shrinks into the home-indicator zone and comes to the centre | as A | unchanged |
| Tap the collapsed pill, the bottom edge or the status bar | Collapsed, hidden | unchanged | unchanged | unchanged |
| Start screen: the bar beside the pill | Start | unchanged (Tabs and More) | More alone (Tabs is in the sheet) | unchanged |
| Toasts above the pill (Reopen, downloads, the Page Appearance card) | After their events | unchanged | unchanged | unchanged |
| Search field, keyboard up | Editing | unchanged (the bar fades) | unchanged | unchanged |
| Haptics (threshold on the swipe, the New Tab card and the swipe up; nothing on button taps) | | unchanged: no new haptic | unchanged | unchanged |
| VoiceOver (pill actions: Previous Tab, Next Tab, New Tab, Show All Tabs; Tabs' value "3 tabs") | | unchanged; the bar reads Back, the pill, Tabs, More | Tabs' count would move to the sheet's chip | unchanged |
| Compact height (landscape), already one row | Back, Forward, the pill, Tabs, New Tab, More | the same packing: Back (and Forward), the pill, Tabs, More | Back, the pill, More | Back, the pill, Tabs, More |

Nothing is removed in any option. Every item keeps at least one visible way in, and the gestures
are unchanged. What changes is the tap count:

| Action | Today | A | B | C |
|---|---|---|---|---|
| Open the switcher | 1 tap | 1 tap | 2 taps (More, Tabs) or the swipe up | 1 tap |
| New Tab | 1 tap | 2 taps (More, New Tab), a hold on Tabs, or a tap on the pill and typing | 2 taps (More, New Tab) | as A |
| Forward | 1 tap, when there is somewhere forward | 1 tap, same | 1 tap, same | 2 taps (More, Forward) or the edge swipe |
| Tabs menu | a hold on Tabs | same | a hold on More | same |

## 4. The options

All three keep the pill exactly as it is (Page Appearance, the lead word and host, Reload or Stop,
the progress), every gesture, the collapse to the small pill and hidden, the search sheet, the
haptics and the start screen's one-row shape. All three take the "+" out of the bar. They differ in
what else stays in sight.

Pill widths, in points, from the row (the lane less 16 pt each side, `ChromeGeometry`, 44 pt slots,
6 pt gaps). The host gets the pill less about 66 pt (Reload's end and its mirror), or about 96 pt
beside the Page Appearance glyph (docs/decisions.md, "Reload in the pill").

| Pill width | SE, 13 mini (row 343) | 17 (row 370) | Pro Max (row 408) |
|---|---|---|---|
| Today, C | 343 | 370 | 408 |
| A | 199 (155 with Forward) | 226 (182) | 264 (220) |
| B | 243 (199 with Forward) | 270 (226) | 308 (264) |

### A: one row, four

`[‹] [ pill ] [⧉ ⋯]`. Back in a round glass button at the leading end, the pill, then Tabs and
More in one capsule at the trailing end: Safari 27's Compact shape with More kept. Forward joins
Back's capsule only while there is somewhere forward (the pill gives up 44 pt in one short spring,
as Safari 26 splits Back), as the inner screen's top bar already packs it. New Tab is the tabs
menu's first item, a new chip in the page sheet, the swipe past the last tab and, as always, a tap
on the pill and a new query.

- Gains: the whole second row (54 pt) goes back to the page; four glyphs instead of seven; three
  groups of glass, the HIG's maximum. The page and the start screen become one family: the start
  screen is already the pill with Tabs and More beside it.
- Costs: New Tab goes from one tap to two (or a hold). The pill is about 145 pt narrower, so on 375
  pt phones a long host ("developer.apple.com", "Not Secure — 127.0.0.1") truncates, worst with
  Forward and the Page Appearance glyph showing together. The bar gets two capsule shapes inside
  Page mode when Forward comes and goes (the top bar's rule, not the phone's hide-in-place rule).

### B: one row, three

`[‹] [ pill ] [⋯]`. Safari 26's Compact shape. Tabs leaves the bar too: the swipe up on the pill
(as today), a new "Tabs" chip in the page sheet, and More's long press opens the tabs menu.

- Gains: the calmest bar: three glyphs and the host; the widest one-row pill.
- Costs: the switcher, Plain's second most used place, is no longer in sight. Safari did exactly
  this in iOS 26 and put Tabs back in iOS 27 after complaints; NN/g measured hidden navigation used
  in 57% of tasks against 86% when visible. The swipe up also sits next to the system's home
  gesture, which reviewers mis-hit. The tabs menu behind More's hold is undiscoverable.

### C: two rows, three

The pill as today, and under it one capsule with Back, Tabs and More, evenly spaced. Forward
leaves the bar for the page sheet's address row and the edge swipe; New Tab goes as in A.

- Gains: the smallest change: every thumb target stays where it was (Back left, Tabs middle, More
  right), the pill keeps its full width, and the row loses its two least used slots, the empty
  Forward slot and "+".
- Costs: the same two full-width bars of glass, the same height; it reads tidier, not lighter.
  Forward is two taps.

## 5. Captures

Real simulator captures (iOS 27.2, the test Macs), every option on iPhone SE (375x667, no home
indicator), 13 mini (375x812), 17 (402x874) and 18 Pro Max (440x956). The pages are Apple's HIG
(`developer.apple.com`, a long host on purpose), plus the local test server for Forward ("Not
Secure — localhost"). Dark is Plain's Appearance and Page Appearance set to Dark, so the pill also
carries the moon: its narrowest case. They are kept in the session scratchpad, not committed
(`$PB` = `/private/tmp/claude-501/-Users-theabecaster-plainbrowser/98754455-8f3a-4208-af6d-6e628dbf83a5/scratchpad/phonebar`):

| What | Path |
|---|---|
| The bar in every page state, one sheet per phone (columns Today, A, B, C; rows at rest, collapsed, Forward, dark, dark collapsed, private, start) | `$PB/final/<se,mini,17,max>-bars.jpg` |
| The page sheet with the moved items, the tabs menu, the keyboard up | `$PB/final/<se,mini,17,max>-moved.jpg` |
| Whole screens, every state | `$PB/final/<se,mini,17,max>-page.jpg` |
| Every single shot | `$PB/final/shots/<phone>/pb-<0,A,B,C>-<state>@main.png` |
| A and B before the round-2 refinements (collapsed pill inherits the narrow width; the moon kept; "Priva…ple.com") | `$PB/round2/` |

What they show:
- **At rest** the one-row options give the page back a full row (54 pt) and read as three calm
  pieces of glass; C reads tidier than today but just as heavy.
- **Host width.**
  - On the Pro Max every option keeps "developer.apple.com" whole, the moon too.
  - On the 17, A fits it at rest, and the moon gives way to it in dark. B fits it always.
  - On the SE and mini, A cuts it at its head ("…loper.apple.com"), and the moon gives way.
  - In a private tab on the SE and mini, A first read "Private …com". It now shows the mark and
    the host, without the word (round 3).
  - B fits the host except beside Forward.
- **Forward** in A and B joins Back's capsule; the pill gives up 44 pt; "Not Secure" gives way to
  its triangle, as it already does in narrow pills.
- **Collapsed** (after the round-2 refinement) the one-row pill takes the whole row once the
  capsules leave, so the reading pill is today's.
- **The sheet** holds New Tab and Private Tab chips in A and C; B adds Tabs. The tabs menu is the
  same in every option (in B it hangs from More).
- **Keyboard up and the start screen** are the same in every option.

## 6. Design review (Codex)

**Round 1** (iPhone 17 captures; the dark rows were a capture bug and were left out): **A, then
C, then B.**
- A gives back a whole row and keeps Back, Tabs and More one tap away. Its three glass groups
  read much lighter than today.
- C is the safe runner-up: the full address, the same thumb places, fewer glyphs. But it keeps the
  same footprint and makes Forward harder.
- B is the quietest, but hiding the switcher makes everyday browsing less obvious, and a tabs
  menu behind More's hold breaks the tie between a control and what it does.
- Fixes asked for A:
  - Private truncation was the clearest failure ("Private…pple.com"). Keep the mark and the word
    whole and cut the host on its own. Done in the prototype: the host is cut at its head
    ("…per.apple.com"), so the end that names the site stays.
  - Keep "Not Secure" for VoiceOver and in the sheet, where the pill shows only the triangle.
    Both already hold (docs/decisions.md, "Reload in the pill").
  - Accept the off-centre pill: centre the host in the pill, not the pill on the screen.
  - Forward changing the pill's width breaks the hide-in-place rule. Make it an explicit
    exception: grow inward from a fixed Back, keep Tabs and More fixed, and wait while a finger
    is down so the move can't redirect a tap.
  - Size the collapsed pill from its host, within bounds, not from the expanded width.
  - Check 44 pt targets, and the near-invisible dimmed Back on Night.
- What A costs: one-tap New Tab, which the owner asked for (docs/research/new-tab.md). Keep the
  sheet's New Tab, and teach the hold once ("Touch and Hold Tabs for New Tab and More"). The way
  to a regular tab from a private page stays: the tabs menu's New Tab.
- No fourth option was clearly better: refine A.

**Round 2** (all four phones, dark fixed): **A still wins, then C, then B**, with three
refinements, all now in the prototype:
- **Keep Forward beside Back when it applies.** A visible one-tap Forward is worth a briefly
  shorter host. Keep Back, Tabs and More anchored, grow inward, and wait while a finger is down.
  A pill that never changes width is not worth making Forward a menu item.
- **Ship the wider collapsed pill.** Once the capsules leave, the reading pill takes the whole
  row (today's width) and the host is whole. The width changes once, as the collapse settles.
- **Let the Page Appearance glyph give its room** to the host when the host would not fit beside
  it. Decide by measured width, never the phone model. Site Settings and the page sheet keep the
  control. This must never hide Private or the security word.
- The pill is a sufficient one-tap way into a new browsing task: with favorites, recents and a new
  tab on submit, a permanent "+" duplicates it. Keep New Tab in the sheet and first in the tabs
  menu, including the way to a regular tab from private.
- Smaller notes:
  - The dimmed Back on Night looks like an empty capsule: make disabled recognizable.
  - "New Private Tab" says more than the chip's "Private Tab". The chip caption is today's.

**Round 3** (the refined prototype on all four phones):
- **The refinements work.** The collapsed pill shows the whole host, the moon yields on the 17
  and stays on the Max, and Private reads whole.
- **One blocker:** private A on the SE and mini read "Private …com", so the site disappeared.
  Codex's pick: when the word leaves fewer than about ten host characters, the word gives its
  room to the host. The mark and the Night glass still say private, and the switcher and the
  private start screen say the word. Now in the prototype.
- **Verdict:** "A remains the right choice, with New Tab in the pill workflow, tabs menu and
  sheet." The recommendation should call the pill a quick way into a new search, not a literal
  replacement for opening an empty tab.

## 7. The prototype, and what shipping one would take

- `-PlainBarVariant A|B|C` in a Debug build (`ShellUI/PhoneBarVariant.swift`). Release builds, and
  Debug without the argument, are today's bar: every change is behind `PhoneBarVariant.active`,
  which is `.current` there.
- What it does: the one-row options reuse compact height's single row (`usesSingleRow`) in
  portrait, with both capsules packed (`ButtonBar.setSplit(packsLeading: true)`) and the pill's
  ends following the buttons that show (`updateSingleRowPillInsets`). Once the bar starts to
  collapse, the pill takes the whole row (`pillWideWhileCollapsed`). In the narrow pill:
  - Page Appearance's glyph yields when the host wouldn't fit (`AddressPill.appearanceYields`).
  - A private page keeps the word and cuts the host at its head, or drops the word under ten
    host characters (`fitPrivateHost`).

  C packs the full-width bar (`ButtonBar.packsHidden`). The page sheet gains New Tab
  (and Tabs in B) among the tabs' places (`phoneBarVariantSheetItems`); B gives More the tabs menu
  on a long press. The Duo's vertical bar and the top bar are untouched.
- Captures: `PlainUITests/PhoneBarCaptureTests` (one test per variant, skipped unless
  `PLAIN_CAPTURE=1`), run with `scripts/matrix.sh --rows 17,se,mini,max
  -only-testing:PlainUITests/PhoneBarCaptureTests`.
- Not done, as the prototype is for choosing: see "Before it ships" at the top. The prototype
  was checked only by these captures. No unit or Smoke tests ran against it, and no perf gate.
  Without the argument the code paths are today's.
