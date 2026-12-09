# Clarity audit (2026-11-27)

Owner: "run through the whole app, every single state of every single page, and make sure things
are clear to the user — what things are. Keep our elegant premium feel and, most importantly, the
performance at all times."

A first-time user's walk through every page and state on `dev` at e8598ab. Each state was judged
for: is it obvious what every element is and does, is the mode visible (private, profile, reader,
translated, dark), is it clear what is tappable, where you are and how to get out, and is the copy
short, plain and the same everywhere. The previous walk is docs/research/ux-audit.md; what it
fixed was not judged again.

The walk was `PlainUITests/ClarityCaptureTests` (removed 2026-12-06 in the UI test prune, 2f1dcba9; isolated, tolerant: a state it cannot reach is
skipped, never a failure). Run it with `TEST_RUNNER_PLAIN_CLARITY=1`; with
`TEST_RUNNER_PLAIN_CLARITY_DIR` each shot is taken by `simctl` on the Mac, which is how the Duo's
inner screen is captured. Captures went to the session scratchpad (`clarity/<config>/<shot>.jpg`)
and are not committed; names in brackets below are `<shot>` names.

## 1. Pages and states

`[x]` walked and read, `[c]` judged from the code only (the state can't be reached in a simulator
or by a test), `[ ]` not covered. Shot prefixes are in brackets.

### Intro [intro-]
- [x] Splash (the mark assembling)
- [x] Each step in order, with Skip, to the dissolve into search
- [ ] Browse for Me step per availability: the intro lane walks it
- [ ] Default browser step (behind `FixedChoices.defaultBrowserPromptsEnabled`): the intro lane walks it

### Start screen [start-]
- [x] First run: field focused over the mark, the one-sentence hint
- [x] Empty, field closed: mark, sentence, Search, shortcuts
- [x] With favorites, history and an archive: focused rows; closed, with shortcuts
- [x] Private empty tab: focused and closed
- [x] Page sheet without a page
- [x] Default browser card (preview argument)

### A page [page-]
- [x] Loaded (http: "Not Secure —")
- [x] Loading, and its sheet (Stop)
- [x] Bar collapsed to the pill; chrome hidden; revealed
- [x] Find on Page open, typed, matches
- [x] Zoomed, and the sheet's zoom row
- [x] Failed: not answering, host not found, site gone under a page; the failed page's sheet
- [c] Offline, timed out, certificate error ("Visit Anyway"), crashed, resend form: wording read in `PageStateView`
- [ ] PDF (Save PDF to Files): no local PDF in the test server, not walked
- [x] Dark pages on and off for a site; the app's Appearance set to Dark [misc-08…12]

### Page sheet [sheet-]
- [x] Article: address row, tiles (Find, Reader, Summarize, Share), keep row, rows, chips
- [x] After Favorite and Read Later (Unfavorite, Remove)
- [x] Copy Link (the check mark had gone by the capture)
- [x] Site Settings menu
- [x] Editing the address from the host
- [x] Reader, and the sheet over the reader
- [x] Share sheet, with Print and Save as PDF
- [x] Foreign page: Translate tile, translated, Translated tile
- [c] The one-time "This page is in French" toast: gone before the capture; wording read in code
- [x] Private tab's sheet [tabs-12]; failed page's sheet [page-14]; loading [page-04]; start [start-03]
- [x] Without Apple Intelligence [summary-11]

### Address bar [address-]
- [x] Resting on a page; focused on a page (the page's row, favorites, recent pages)
- [x] Typing: suggestions; a query with Browse for Me; an address (the row leaves)
- [x] The page's own address in the field, Copy, Copied
- [x] Open Copied Link offered on another page
- [x] Private tab focused [tabs-13]

### Tabs [tabs-]
- [x] Switcher with one tab, with several, its More menu, a card's menu
- [x] A card closed: Reopen toast
- [x] Close All Tabs confirmation
- [x] Tabs menu (long press) with one tab and with several
- [x] After a bar swipe
- [x] Private: empty list, a private page, its sheet, its switcher, the regular list from it
- [ ] Bar swipe mid-gesture, New Tab card past the last tab, card drag, and every transition's motion: stills can't hold a gesture, so jank between states was not judged here; the motion lanes' recordings cover them

### Profiles [profiles-]
- [x] New Profile in the switcher's More menu; the name alert
- [x] An empty profile's list; the switcher capsule and its menu; Rename
- [x] A profile's start screen, page and switcher; Delete confirmation

### Sheets [sheets-, settings-]
- [x] History, Reading List, Favorites: empty
- [x] History, Reading List, Favorites, Archived Tabs: with rows; swipe actions; History search with no results; Clear
- [x] Downloads: toast, the row in the page sheet, the sheet (a finished row opens Quick Look)
- [x] Settings: root, Search Engine, Tab Layout, Archive Tabs, Appearance, App Icon, About, Clear confirmation

### Summaries [summary-]
- [x] Browse for Me: the row, searching, reading, writing, done, sources, a source's menu
- [x] Summarize Page: start and done
- [x] Without the model: no row, no tile
- [c] Failures (no results, none readable, offline, declined, language): wording read in `SummaryView`

### Launch [launch-]
- [x] Cold with a last tab: first screen, settled
- [x] After 4 hours: fresh search over the tab; back on the tab
- [x] No tabs

### Links, prompts, forms [misc-]
- [x] Link menu and its preview; Opened in background toast
- [x] Cookie banner answered; a form's keyboard; passkey toast
- [x] Location prompt and denied; camera prompt (preview argument)

### Duo inner screen [inner-, still-]
Device Hub could not be driven on the test Mac, so the inner screen is the resizable window that
stands in for it (951x669 and 669x951). XCUITest's taps do not land in that window: only what a
launch reaches was captured there.
- [x] Start screen, focused field, top bar with one tab (landscape)
- [x] By launch arguments (stills): the strip with three tabs, a split, Tab Layout Left (expanded
  and rail) and Right, the side pane's Reader, Find and History (landscape and portrait)
- [ ] Page sheet as a popover, the tabs menu (New Window), the split's sheet (Swap Panes, Close
  Pane), a second window: not captured; judged from the phone's sheet, which is the same view

### Devices
| Config | Device | What was walked |
|---|---|---|
| `i17-light` | iPhone 17, light | Everything above (125 states) |
| `i17-fix`, `i17-final`, `i17-final2` | iPhone 17, light | The changed screens again, after the fixes |
| `small-light` | iPhone 13 mini (375 pt, the narrowest iOS 27 runs on) | Intro, start, page, page sheet, address bar, tabs, sheets, summaries (91) |
| `duo-outer` | iPhone Duo, outer screen | Start, page, page sheet, tabs, sheets (62) |
| `i17-dark` | iPhone 17, dark | Start, page sheet, tabs, sheets, summaries (61) |
| `i17-xl`, `i17-xl-fix` | iPhone 17, Accessibility XL text | Start, page sheet, tabs, sheets, Settings (43), then the fix |
| `inner-land`, `inner-land-stills` | Duo inner, landscape (stand-in window) | See above |
| `inner-port`, `inner-port-stills` | Duo inner, portrait (stand-in window) | See above |

## 2. Findings, ranked by what a first-time user meets

**Fixed** items landed in this lane. The others name the lane that owns the area, with the exact
change to make. Captures: `clarity/<config>/<shot>.jpg` in the session scratchpad (configs:
`i17-light` before the fixes, `i17-fix` after, `small-light`, `duo-outer`, `i17-dark`, `i17-xl`,
`inner-land`, `inner-port`).

### High

1. **Fixed (the sheet, then the pill). Reader and a translated page look like any other page, and their tiles
   looked the same on and off.** In the reader the pill still reads "Not Secure — localhost" and
   the sheet's tile read "Reader" with the same symbol as before it was opened; a translated page
   showed "Original" under the same symbol. Nothing said which mode the page is in or which
   control leaves it (Back closes the reader, which nothing says). Now a tile whose mode is on
   draws in the accent with an accent rim and the selected trait: "Reader" while the reader is
   open, "Translated" ("Translating…" until the first text lands) on a translated page; a tap
   turns the mode off. Still open for the **shell lane (pill)**: the resting pill should name the
   mode in place of the security word, quiet, as it does "Not Secure —": "Reader — host" and
   "Translated — host". [before: i17-light/sheet-07-reader, sheet-08-reader-sheet,
   sheet-13-translated, sheet-14-translated-sheet; after: i17-fix/sheet-08-reader-sheet,
   sheet-14-translated-sheet]
2. **Fixed. A page in another profile looks exactly like a page in Personal.** After New Profile "Work",
   a Work page has the same pill, bar and sheet as a Personal one; the profile's name shows only
   in the switcher's capsule and in the start screen's sentence. A sign-in on the wrong profile is
   the cost. **Lead to route (profiles):** with two or more profiles, name the profile where the
   page sheet names the site (under the host, in place of nothing: "Work"), and in the tabs
   button's VoiceOver value ("3 tabs, Work"). No badge on the bar. [i17-light/profiles-08-work-page
   against page-01-loaded]
3. **Fixed. Empty Favorites and Reading List sent the user to "the page menu", a name nothing on
   screen carries, in the system's bold black title.** (The bold title was item 15 of the last
   audit.) Now every sheet's empty state is a quiet symbol and one sentence in the ink's secondary
   step (`EmptyStateView`), and the two that point at a button show it: "Tap (More's symbol) on a
   page, then Favorite." / "…then Read Later." VoiceOver reads "Tap More on a page, then
   Favorite." [before: i17-light/sheets-empty-favorites, -history, -reading-list; after: i17-fix,
   same names]
4. **Owned by the private lane. The private toggle in the switcher is a bare hand.** `hand.raised` with no caption is the
   only entrance to private tabs in the switcher, and in an empty profile's list it is the only
   control at the bottom of the screen. Its on state (filled hand on a light disc, violet
   backdrop) is clear once known. **Priv lane:** caption or name the control (Safari's switcher
   says "Private"); the same symbol is captioned "Private Tab" everywhere else in Plain.
   [i17-light/tabs-05-gallery, profiles-03-empty-profile; i17-fix/tabs-10-private-empty,
   tabs-14-private-gallery]
5. **Owned by the private lane. A private page is told apart only by a lilac tint on the pill and bar.** No word says
   "Private" on a page; over a white page the tint is faint. **Priv lane:** the pill's quiet lead
   word, as for "Not Secure —". [i17-fix/tabs-11-private-page against i17-light/page-01-loaded]

6. **Fixed. As the text size grew, the page sheet's captions were cut:** "Summar…" and "Reading
   L…" at Extra Large on the narrowest iPhone; "Rea…", "Su…", "Sha…", "Hist…", "Fav…", "Setti…"
   at the accessibility sizes, where Copy Link and Reload also ran into each other and the zoom
   percent wrapped ("100 / %"). The start screen's shortcut read "Pri-vate Tab". Three or four
   cells share the width, so their text cannot grow without end. The sheet's fixed grids (address
   row, tiles, keep row, chips, zoom row) now keep the default size, as a tab bar's items do, and
   a long press shows a cell large (the large content viewer); the start screen's shortcut
   captions stop at the largest standard size. The rows under the grids ("New Private Tab", Site
   Settings) keep growing. [before: i17-xl/sheet-02-article-sheet, sheet-03-favorited-saved,
   sheet-08-reader-sheet, start-02-empty, small-xlarge/sheet-02-article-sheet; after:
   i17-ax-final2 and small-xlarge2, same names]

### Medium

7. **Fixed. The page sheet's "Favorites" opened an editor, not the favorites.** A tap on
   a row renames it; nothing opens. The footer now says so: "Tap a favorite to rename it. To open
   one, tap the address bar." **Lead's call:** caption the chip "Edit Favorites" (its VoiceOver
   name) or make a tap open the page. [i17-light/sheets-1-favorites, sheets-2-favorites-swipe]
8. **Fixed. Stop was an X at the end of the sheet's address row.** While a page loads the row is Back,
   host, Copy Link, X. An X in the top corner of a sheet reads as "close the sheet". Reload's
   place is right (state rules §4). **Lead's call (page sheet):** `xmark` is Safari's Stop in the
   address field, where nothing else can close; here `stop.circle`, or the X inside the circular
   arrow's slot with the progress line under the host, would not be mistaken.
   [i17-light/page-04-loading-sheet]
9. **Fixed by the search-bar lane. Browse for Me's row sits on the veiled page's text when there are no suggestions.** With a
   query that has no rows the row's symbol and title are drawn straight over the page's words
   ("read." shows through beside the sparkles). **Arcbar lane:** the row needs the card's paper
   under it whenever it shows. [i17-light/address-03-query-browse-for-me]
10. **Fixed by the search-bar lane. "Tab closed · Reopen" covers the recently closed rows above the field.** After the last tab
   closes, the search opens with the closed tabs as rows (a return arrow each) and the toast on
   top of the second row's title. Two offers of the same thing, one over the other. **Arcbar
   lane:** no toast while the closed tab is a row on screen, or the toast above the rows.
   [i17-light/launch-05-all-closed]
11. **Fixed. "Passkeys will work once Apple approves Plain"** is about Plain's paperwork, not about what
    the user can do. **Sign-in lane:** "Passkeys aren't available in Plain yet. Use your
    password." [i17-light/misc-05-passkey-toast]
12. **Fixed. After "Don't Allow" nothing said how to change it.** The page says "Location denied" and
    Plain shows nothing; Site Settings has no row for it. **Perm lane.**
    [i17-light/misc-06-location-prompt, misc-07-location-denied]
13. **Fixed. Known, still there (shell lane): the pill and bar over text** (the collapsed pill worst),
    **the link preview pushing its menu off the screen**, and **"Plain couldn't open this page."
    for a refused connection.** [i17-light/page-06-collapsed-pill, misc-01-link-menu,
    page-13-error-refused]

14. **Fixed. At the accessibility text sizes the archive's rows keep the age beside the title**, so
    titles read "The Verg…", "Liquid g…" (History has the same row). **Sheets (lead to route):**
    put the age under the title from the first accessibility size. [i17-xl/tabs-06b-archive]
15. **Fixed by the search-bar lane. At the accessibility text sizes the focused field's page row runs its Copy button off the
    card's edge.** **Arcbar lane.** [i17-xl/tabs-13-private-focus]
16. **Owned by the strip lane. Duo inner screen, start screen: the trailing glass capsule keeps its full width with only
    More in it**, an empty stretch of glass beside the button (state rules §3: "a capsule with
    nothing to show leaves no empty glass"). **Strip lane.** [inner-land/start-02-empty]
17. **Owned by the strip lane. Duo inner screen, Tab Layout Left as a rail: a tab is one letter in a box** ("L"), the
    same for every page of a site, with no title until the rail is expanded. **Strip lane:** the
    site's icon when there is one, and the title in the large content viewer.
    [inner-land/inner-09-tabs-left, inner-land-stills/still-tabs-left-rail]

### Low

18. **Fixed. The summary sheet's Done was ink; every other sheet's is the accent.**
    [before: i17-light/summary-05-done; after: i17-fix/summary-05-done]
19. **Fixed. "Remove" under crossed glasses, next to "Unfavorite".** It did not say what it
    removes, and the pair read as two new commands, not as the two things just kept. Now the kept
    state shows like the on tiles: the filled star and "Favorite", the glasses and "Saved", both
    in the accent; a tap removes it. VoiceOver keeps "Remove from Favorites" and "Remove from
    Reading List", selected. [before: i17-light/sheet-03-favorited-saved; after:
    i17-final/sheet-03-favorited-saved]
20. **Fixed. Site Settings' items worded the same thing three ways:** "Desktop Site", "Turn Off Blocking
    on This Site", "Turn Off Cookie Banner Blocking", "Turn Off Dark Pages for This Site". Under a
    menu titled Site Settings the tail is noise, and Desktop Site shows no on or off. **Lead's
    call** (UI tests name these labels). [i17-light/sheet-05-site-settings, misc-11-dark-site-settings]
21. **Fixed. The zoom row had no name:** "− 100% +", the percent dimmed at 100. The pair of minus and plus around a percent reads as zoom, so it was left.
    [i17-light/sheet-02-article-sheet]
22. **Fixed. Downloads' Show in Files was a bare folder** at the title's leading end (named for
    VoiceOver). Left: the row's menu has the words. [i17-light/sheets-03-downloads]
23. **Fixed. Settings footers wrapped at two widths:** Archive Tabs' and Appearance's break early, under
    the picker's value. **Sheets (polish backlog).** [i17-light/settings-01-root]
24. **Fixed. An empty History still showed its search field and a dim "Clear…".** [i17-fix/sheets-empty-history]
25. **Fixed. Intro, "Made for iPhone Duo — Unfold for two pages side by side" on a phone that cannot
    unfold** (item 16 of the last audit). **Intro lane.** [i17-light/intro-02, small-light/intro-02]

26. **Fixed. Duo inner screen, side pane: its picker is three bare symbols** (a page, a magnifier, a
    clock) for Reader, Find and History. The selected one is clear and each opens on a sentence
    or a titled list, so a wrong guess costs one tap. **Lead to route (side pane):** the selected
    segment could carry its word. [inner-land-stills/still-pane-reader, still-pane-find,
    still-pane-history]

27. **Owned by the strip lane. Duo inner screen, portrait, side pane open: the pill reads "…ure — localhost".** The head
    truncation cuts into "Not Secure". **Strip lane (top bar):** when the pill is this narrow,
    drop the lead word's text for its symbol, or truncate the host, never the word.
    [inner-port-stills/still-pane-find, still-pane-reader]

28. **Fixed. On the Duo's outer screen a scrolled sheet lost its title and Done** (Settings,
    History, Archive; the summary sheet before it): the system hides a sheet's bar on scroll at
    a compact height, so nothing said which sheet this was or how to leave it. Every sheet now
    has its title, Done and Back in a header pinned above the list; the search field is the
    list's first row. [before: duo-pinned-a/pinned-settings-2-scrolled; after: duo-pinned-b,
    i17-pinned]

### Status after the second pass (2026-11-27)

Every finding is fixed or owned by a running lane. After-captures of the second pass are in the
session scratchpad, `clarity2/<config>/<shot>.jpg` (same configs and shot names as above).

| # | Status | What changed | After |
|---|---|---|---|
| 1 | Fixed | The sheet's tiles (first pass); the resting pill names the mode in place of the security word: "Reader — host", "Translated — host" (`PillLead`: Private > Reader / Translated > Not Secure) | i17-light/sheet-07-reader, i17-light2/sheet-13-translated |
| 2 | Fixed | With two or more profiles the page sheet's host has the profile under it ("Work"); the tabs button's VoiceOver value is "2 tabs, Work"; no badge | i17-light/profiles-08b-work-sheet |
| 3 | Fixed | First pass | i17-fix/sheets-empty-favorites |
| 4 | Owned by the private lane | | |
| 5 | Owned by the private lane | Its "Private" lead word goes through `PillLead` | |
| 6 | Fixed | First pass | i17-ax-final2 |
| 7 | Fixed | A tap opens the favorite; Rename and Delete in the swipe and the row's menu, Edit reorders; footer "Swipe right to rename, left to delete. Tap Edit to reorder."; the chip is "Favorites" for VoiceOver | i17-light3/sheets-1-favorites, sheets-2-favorites-swipe |
| 8 | Fixed | Stop is `stop.circle` in Reload's slot | i17-light/page-04-loading-sheet |
| 9 | Fixed by the search-bar lane | Merged on dev (1df48fb7): the Browse for Me row sits in the search card | that lane's captures | |
| 10 | Fixed by the search-bar lane | Merged on dev (1df48fb7) | that lane's captures | |
| 11 | Fixed | "Passkeys aren't available in Plain yet. Use your password." (a toast too long for the pill wraps to two lines) | i17-light, small-light, duo-outer/misc-05-passkey-toast |
| 12 | Fixed | Site Settings has Location, Not Allowed, after Don't Allow; a site that asked while Location was off for Plain gets the row too, Off in Settings | i17-light/misc-07b-location-site-settings, misc-07c-location-off-site-settings |
| 13 | Fixed | The pill's paper ground is denser (92%, 95% dark); the link preview leaves the whole menu on screen (13 mini, iPhone 17, Duo outer, landscape); a refused connection says "The site refused the connection." | i17-light, i17-dark/page-06-collapsed-pill; i17-light, small-light, duo-outer/misc-01-link-menu; i17-light/misc-01b-link-menu-landscape; duo-outer3/misc-01b-link-menu-landscape (the outer screen stays upright when the phone turns: the menu fits there too); i17-light2/page-13-error-refused |
| 14 | Fixed | History's and the archive's rows put the time under the title from the first accessibility size | i17-xl2/tabs-06b-archive, sheets-1-history |
| 15 | Fixed by the search-bar lane | Merged on dev (1df48fb7) | that lane's captures | |
| 16 | Owned by the strip lane | | |
| 17 | Owned by the strip lane | | |
| 18 | Fixed | First pass | i17-fix/summary-05-done |
| 19 | Fixed | First pass | i17-final/sheet-03-favorited-saved |
| 20 | Fixed | Desktop Site, Content Blocking, Cookie Banner Blocking, Dark Pages, each checked while on | i17-light/sheet-05-site-settings, misc-11-dark-site-settings |
| 21 | Fixed | Magnifier minus and plus, the percent in ink, VoiceOver "Zoom"; no caption (design review) | i17-light/sheet-02-article-sheet |
| 22 | Fixed | "Show in Files" is a labelled row under the files | i17-light/sheets-03-downloads |
| 23 | Fixed | Footers fill each line (a label without SwiftUI's push-out line breaks) | i17-light2, small-light2/settings-01-root |
| 24 | Fixed | An empty History is the empty state alone | i17-light/sheets-empty-history |
| 25 | Fixed | Shown only where UIKit reports a hinge (`UIHingeInteraction`) or the window is a foldable's; the audit's capture predated the traits rule | i17-light, small-light/intro-02 (no row); duo-outer/intro-02 (row) |
| 26 | Fixed | The selected segment carries its word; every segment named for VoiceOver | inner-land-stills/still-pane-reader, still-pane-find, still-pane-history |
| 27 | Owned by the strip lane | | |
| 28 | Fixed | First pass | duo-pinned-b |

Found on this walk and fixed with it: every sheet header's Done wrapped a letter or two per line
beside the title at the accessibility sizes (the buttons now keep one line and the title yields;
i17-xl2/tabs-06b-archive), and a swipe's Delete drew in the accent instead of red in every sheet
(i17-light3/sheets-2-favorites-swipe). Design review (Codex, two rounds): no blocking findings
left; the zoom row keeps its magnifiers with no "Zoom" word.

### Checked and clear

The intro's steps and Skip; the start screen's sentence, Search and captioned shortcuts; the
private start sentence; a profile's start sentence; loading (progress in the pill, Stop in
Reload's place); Find; error pages (one sentence, Try Again, the address tried in the pill); the
share sheet with Print and Save as PDF; the focused field's rows (clock, pencil, Open Copied
Link); the tabs menu's subtitles that name the gesture; the switcher, its menus and the Reopen
toast; Close All's count; the profile capsule, New, Rename and the Delete confirmation, which
names everything that goes; History, its search, swipe and Clear menu; Reading List; the archive;
Settings and every screen under it; Browse for Me from the row to its sources, and Summarize
Page; no trace of either without the model; launch to the last tab, the fresh search after four
hours and the way back; cookie banners; the form bar; the permission questions. On the Duo's
inner screen (stills): the strip's titles and its "+", the split's rim around the pane the bar
acts on, Tab Layout Left and Right with titles and a close on every row, the side pane's Reader,
Find ("11 matches" and the list) and History.
