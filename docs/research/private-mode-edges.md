# Private mode edges: closing the field never changes the mode

Owner, TestFlight, 2026-11-28: "if I go to private mode, opens new tab but don't have it actually
go anywhere, when I dismiss the new tab slide up I'm back in regular mode … the issue needs to be
fixed, it can get confusing, you could think you are in private mode and not be." And: "review
this and think of edge cases in every layout, needs to be planned and fixed properly."

## Cause

`openNewTab(private:)` (ShellUI `BrowserViewController+Tabs.swift`) records the page on screen as
the way back for an untouched New Tab (`tabsUI.newTabReturn`, docs/research/new-tab.md, "A stray
'+' costs nothing"). It did so whatever the kinds of the two tabs: New Private Tab over a regular
page recorded the regular page, so closing the field with nothing typed (`dismissSearchSheet` →
`returnFromUntouchedNewTab`) showed that regular page and dropped the empty private tab. The user
left private mode without asking. The new-tab lane chose this on purpose ("A private '+' cancelled
from a regular page goes back to that regular page: the user never started browsing privately");
the owner's report overrules it. The reverse held too: New Tab over a private page went back to the
private page when cancelled.

Only the Private | Tabs switch and the sidebar's Private row (`showTabMode`) already cleared the
way back. Every other entry reached the bug: the tabs menu's New Private Tab, the bar "+"'s long
press, More's New Private Tab, ⇧⌘N, the strip's and the sidebar's long-press New Private Tab, the
New Private Tab Shortcut / App Intent, and, reversed, Leave Private's counterparts (the "+" long
press's New Tab on a private page, ⌘T's regular sibling from a Shortcut).

A second hole: the switcher opened from an empty private tab drops that tab (principle 7) and,
with no private pages, shows the regular list (state rules §6, "List shown first"). Leaving it
without a choice (the empty space, Escape, Show All Tabs again) went back to "the tab on screen",
which no longer existed: a regular start screen. With private pages it opened on the private list,
and the same exits still landed on a regular start screen. A third: ⌘T in an empty pane beside a
private page read the empty pane (`currentTab?.isPrivate`, nil) instead of the window's mode, so
it opened a regular tab and ended the private split (state rules: that pane is private).

## The rule

1. **A dismissal never changes the mode** (regular or private). Closing the search sheet by hand
   (swipe down, tap outside, the grabber, Cancel, Escape), or the field ending for another reason
   (backgrounding, a sheet, a rotation or fold, a pane change), leaves the window in the mode the
   field was opened in. Only a destination the user picks may change it (rule 3).
2. **The way back of an untouched New Tab is kept only within one mode.** A New Tab over a page of
   its own kind closes back to that page (regular "+" over a regular page, as before; private "+"
   over a private page, back to that private page). A tab of the other kind has no way back:
   closing its field untouched leaves its start screen on screen, in its mode — the private start
   screen ("Private", "Plain keeps no history of private tabs", Search, Leave Private) or the
   regular one. Asking for the other mode is the explicit act; nothing undoes it silently.
3. **Leaving private is only ever an explicit destination:** Leave Private (start screen, More),
   the Tabs side of the switch (switcher, strip, sidebar), a regular card or row, New Tab from a
   menu or a Shortcut, Reopen Closed Tab and Archived Tabs (they hold regular tabs only), Close All
   Private Tabs, closing the last private tab (where it lands depends on the caller: rows D8, D9),
   a link or a search from another app or the system (a regular tab, on screen, with the regular
   chrome), or a relaunch (private tabs are never kept, state rules §7).
4. **Leaving the switcher without a choice goes back to the mode it was opened from.** When the
   switcher dropped an empty private tab on the way in, every exit that is not a card, New Tab or a
   close (the empty space, Escape, Show All Tabs again; Done does not show then: no card is
   selected) brings back a private start screen (a new empty private tab, keyboard down), whichever
   list the switcher shows at that moment. A look at the other side is not a choice. The way back
   lasts one presentation, is used once, and goes when the private list is emptied by a close
   (Close All Private Tabs, the last private card): closing the last private tab is an explicit
   leave, and Close All must never bring private back.
5. **Where no tab is on screen, the window's mode decides a new tab's kind.** ⌘T in an empty pane
   beside a private page opens a private tab, as the bar's "+" does (`showsPrivateMode`).
6. **One mode on screen at every frame.** The pill, the bar's tint, the start screen, the strip's
   and sidebar's selected side and the status bar always agree; no path shows a regular bar over a
   private page or the reverse. With no dismissal switching the mode any more, no chrome change
   between the modes runs on one. Checked by `isPrivate` asserts right after each close, and by a
   video of the owner's steps read frame by frame.

Why this default and no setting: a mode the user can lose without noticing is the one thing a
private mode must never do (NN/g: show the active mode; Safari and Chrome keep you in private until
you leave it). The cost is one tap (Leave Private, or Tabs) for a user who opened New Private Tab
by mistake, and that tap is on the screen they land on.

## Edge table

Layouts: **P** iPhone portrait (17, 13 mini), **PL** iPhone landscape, **O** Duo outer screen,
**I** Duo inner screen (strip above, sidebar left or right, rail, a split, the side pane open, book
pose = "Partially Open"). iPad: not supported on origin/dev (`TARGETED_DEVICE_FAMILY` 1), so no
iPad rows. Multiple windows: Duo inner only (`Windows.canOpenNew`).

"Before" is origin/dev (`bb937b22`). "Test" names the UI test that checks the row (UI tests in
`PlainUITests`), or "capture" where only a screenshot can show it, or "code" where a code path is
shared with a tested row.

### A. Entering private over a regular page, then closing the field untouched

| # | Layouts | Entry | Close | Prior state | Before | Required (final) | Test |
|---|---|---|---|---|---|---|---|
| A1 | P, O | Tabs menu → New Private Tab | grabber / Cancel | regular page, no private tabs | back on the regular page, private tab dropped | private start screen, private chrome | `PrivateModeTests.testOwnerStepsStayPrivate` |
| A2 | P, O | Tabs menu → New Private Tab | tap outside, swipe down, Escape | regular page | regular page | private start | `PrivateModeTests.testEveryCloseStaysPrivate` |
| A3 | P, O | "+" long press → New Private Tab | grabber / Cancel | regular page | regular page | private start | `testEveryEntryStaysPrivate` |
| A4 | P, O | More → New Private Tab | grabber / Cancel | regular page | regular page | private start | `testEveryEntryStaysPrivate` |
| A5 | P, O, I | ⇧⌘N (hardware keyboard) | Escape | regular page | regular page | private start | `testEveryEntryStaysPrivate` (keyboard) |
| A6 | P, O | Start screen → Private Tab | any | regular start (empty tab) | private start (no way back: empty tab) | same | `testStartScreenLeavesPrivate` (existing) |
| A7 | P, O | Switcher → Private side → New Private Tab (empty private list) | any | any | private start (gallery "+" has no way back) | same | code (gallery path, `galleryNewTab`) |
| A8 | P, O, I | Shortcuts / App Intent / Spotlight "New Private Tab" | any | regular page | regular page | private start | code (`perform(.newPrivateTab)` → `openNewTab`) |
| A9 | P, O | Some private tabs already open; Tabs menu → New Private Tab | grabber | regular page, private pages in the private list | regular page | private start (the private list keeps its pages) | `testEveryEntryStaysPrivate` (second round) |
| A10 | I strip | Strip's Private side | Cancel | regular page, no private tabs | private start (already fixed) | same | `PrivateWideTests.testEnteringPrivateFromTheSwitchStaysPrivate` (existing) |
| A11 | I strip | Strip's Private side | Cancel | some private tabs | the private tab seen last (no field) | same | `testTheStripShowsOneModeAndItsSwitchEntersAndLeaves` (existing) |
| A12 | I | Tabs menu → New Private Tab (owner's steps) | Cancel | regular page | regular page | private start, strip/sidebar on Private | `PrivateWideTests.testOwnerStepsStayPrivateWide` |
| A13 | I | "+" long press → New Private Tab | Cancel, Escape | regular page | regular page | private start | `testOwnerStepsStayPrivateWide` |
| A14 | I sidebar left/right, rail | Sidebar Private row | Cancel | regular page, no private tabs | private start (already fixed) | same | `testSidebarEntriesStayPrivate` |
| A15 | I sidebar | Sidebar Private row long press → New Private Tab | Cancel | regular page | regular page | private start, Private row selected | `testSidebarEntriesStayPrivate` |
| A16 | I strip | Strip Private long press → New Private Tab | Cancel | regular page | regular page | private start | code (same `openNewTab`) |
| A17 | I split | Tabs menu → New Private Tab | Cancel | regular split A \| B, either pane focused | split ended (other mode), then the focused pane's regular page back, alone | split ended (one mode), private start, A and B open in the regular list | `testSplitEntryStaysPrivate` |
| A18a | I split | Tabs menu → New Private Tab | Cancel | regular page (focused) \| empty pane | the split stays (the other pane is empty), then the regular page back | private start in the focused pane; the empty pane beside it is private (state rules: an empty pane beside a private tab is private) | capture |
| A18b | I split | Tabs menu → New Private Tab | Cancel | regular page \| empty pane (focused) | no way back (no tab on screen); the regular neighbour ends the split; private start | same | code (no way back recorded) |
| A19 | I side pane | Tabs menu → New Private Tab | Cancel | regular page + side pane open (Reading List, History) | regular page | private start; the side pane stays open; its rows open in the private tab (existing side-pane rules, docs/decisions.md, unchanged here) | capture; side-pane behaviour itself is `SidePaneTests` |
| A22 | I split | ⌘T | Escape | private page \| empty pane (focused) | a **regular** tab: the split ends, regular start | a private tab in that pane (rule 5), the split stays private | code (`showsPrivateMode`), capture |
| A20 | I book pose | Tabs menu → New Private Tab | Cancel | regular page, Partially Open | regular page | private start | capture (same code as I) |
| A21 | PL | Tabs menu → New Private Tab | tap outside | regular page, landscape | regular page | private start | capture (matrix) |

### B. The reverse: entering regular from private, then closing untouched

| # | Layouts | Entry | Close | Prior state | Before | Required (final) | Test |
|---|---|---|---|---|---|---|---|
| B1 | P, O | "+" long press → New Tab | grabber | private page | back on the private page | regular start screen, regular chrome | `PrivateModeTests.testNewTabFromPrivateStaysRegular` |
| B2 | P, O | Start screen / More → Leave Private | grabber | empty private tab | regular start (no way back: empty tab) | same | `testEveryEntryStaysPrivate` (each round) |
| B3 | I | "+" long press → New Tab | Cancel | private page | private page | regular start, strip/sidebar on Tabs | `PrivateWideTests.testNewTabFromPrivateStaysRegularWide` |
| B4 | I | Tabs side / regular row | — | private page | the regular tab seen last | same | existing wide tests |
| B5 | P, O, I | Widget / Spotlight / Shortcut "Search" or "New Tab" (`.focusSearch`, `.newTab`), no query | any | private page | private page | regular start: the system asked for a regular tab, and its chrome says so | code (`perform` → `openNewTab`) |
| B6 | P, O, I | Shortcut / Spotlight search with a query (`.search`) | — (it loads) | private page | regular results tab | same: a destination, regular, as before | code |
| B7 | P, O, I | Reopen Closed Tab, Archived Tabs → restore | — | private page or private start | the regular tab | same: a destination (both hold regular tabs only) | existing |

### C. Same mode: the stray "+" still costs nothing

| # | Layouts | Entry | Close | Prior state | Before | Required (final) | Test |
|---|---|---|---|---|---|---|---|
| C1 | P, O, I | Bar "+", swipe past the last tab, ⌘T | any by hand | regular page | back on the page | same | `NewTabTests.testClosingAnUntouchedNewTabGoesBackToThePage` (existing) |
| C2 | P, O | Bar "+" (private) | grabber | private page | back on the private page | same | `PrivateModeTests.testPrivatePlusGoesBackToThePrivatePage` |
| C3 | I | Bar "+" (private) | Cancel | private page | back on it | same | `PrivateWideTests.testNewTabFromPrivateStaysRegularWide` (first half) |
| C4 | I split | Bar "+" in the focused pane | Cancel | split | back on the pane's page, same pane only | same | existing (new-tab lane) |

### D. Other ends of the field, and leaving private

| # | Layouts | Situation | Before | Required (final) | Test |
|---|---|---|---|---|---|
| D1 | all | New Private Tab over a regular page, app backgrounded with the sheet up, then back | private start (the field end keeps the new tab) | same | `testBackgroundingStaysPrivate` |
| D2 | O ↔ I | New Private Tab, fold or unfold with the sheet up | private start | same | capture (fold job) |
| D3 | I | New Private Tab, rotate with the sheet up | private start | same | capture |
| D4 | all | Relaunch after private browsing (sheet up or not) | regular (private tabs are never kept) | same: a relaunch is never private, state rules §7 | `testRelaunchIsNeverPrivate` (existing) |
| D5 | P, O | Private start, regular pages open, no private pages → Tabs (the regular list shows; Done hides: no card selected) → the empty space, Escape, or the Private side then Escape | regular start screen | **private start screen** (rule 4) | `PrivateModeTests.testSwitcherFromPrivateStartComesBackPrivate` |
| D5b | P, O | Private start, private pages open → Tabs (the private list) → the empty space | regular start screen | private start screen | code (same way back) |
| D6 | P, O | Same as D5, then a regular card | that regular page | same (explicit) | `testSwitcherFromPrivateStartComesBackPrivate` |
| D7 | P, O | Same as D5, then the switcher's "+" | a new tab of the shown list's kind, field up | same (explicit) | code |
| D8a | P, O | The switcher: the last private card closed (`galleryLastTabClosed`) | the tab on screen if still open, else the other list, else search | same; the private way back (rule 4) goes with the last private card | existing (`PrivateModeTests`) |
| D8b | all | Tabs menu → Close Tab on the last private tab | the regular tab seen last, else search | same (explicit) | existing |
| D9a | P, O | Switcher More → Close All Private Tabs | the regular list (the switcher stays) | same; the private way back goes | `testCloseAllPrivateTabsFromTheSwitcher` (existing) |
| D9b | all | Tabs menu / strip / sidebar → Close All Private Tabs | the regular tab seen last, else search | same | existing |
| D9c | P, O | Private start → Tabs → close every regular card (the list empties, no private pages) | search, regular | private search: the switcher was opened from private and nothing private was closed | code |
| D10 | all | Private page fails to load or its content process crashes | stays private (error or crash page) | same | code (the tab keeps its kind) |
| D11 | all | Link in a private page opening a tab, then Back / edge swipe back | private child, back to the private opener | same | code (`openChild` inherits `isPrivate`) |
| D12 | all | Link from another app while private | a regular tab with the page, regular chrome | same (explicit; links from apps are never private) | code |
| D13 | I multiple windows | Window 1 private start, window 2 regular; close a field in either; New Window; a private link's Open in New Window | each window keeps its own mode; a private link's new window opens a private tab (`openInThisWindow`) | same: the way back and the switcher's way back live in each window's `tabsUI`; not touched by this change | code (XCUITest drives one scene; no automated multi-window test) |
| D14 | I | Drag a tab (strip/sidebar reorder, to the other pane) | the strip lists one mode; Open in Other Pane only for the window's mode | same | existing |
| D15 | all | Gallery "+" from the private list, closed untouched | private start | same | code |

## Implementation

- `openNewTab(private:)`: the way back is recorded only when the page on screen is of the new
  tab's kind. `showTabMode`'s own clearing becomes redundant and goes.
- `presentGallery`: when it drops an empty private tab, it records the switcher's way back
  (`TabsUIState.galleryBackToPrivateStart`), reset on every presentation. Every exit without a
  choice goes through one function, `leaveGalleryWithoutChoice()`: `galleryReturnToPage` (the
  empty space, Done with no card), the tabs button and ⌘⇧\ / Escape (`tabsButtonTapped`). It
  consumes the way back once and, when no tab is on screen, shows a new empty private tab before
  the gallery fades, so the chrome under the fading cards is private from its first frame. Any tab
  coming on screen (`show`: a card, New Tab, Reopen, Archive), a close that empties the private
  list, and the gallery's teardown clear it; switching the shown list does not.
  `galleryLastTabClosed`'s search case uses it too (row D9c).
- ⌘T reads `showsPrivateMode` (rule 5).
- A unit rule in BrowserCore (`NewTabRules`) so the decisions are tested without UI, and named in
  `FixedChoices` with its reason.
- docs/state-rules.md (New Tab row, the switcher's exits), docs/decisions.md (a dated entry that
  overrules the new-tab lane's "private '+' goes back"), docs/research/new-tab.md (that bullet),
  docs/feedback.md (the owner's item, Done).

## Codex review of this plan

| Finding | Taken? | What changed |
|---|---|---|
| Gallery Escape / Show All Tabs bypass `galleryReturnToPage` (blocking) | Yes | One exit function for every exit without a choice. |
| Clearing the way back on a list switch reproduces the bug (blocking) | Yes | Switching the shown list keeps it; only a card, New Tab or a private-emptying close clears it. |
| Done does not show with no selected card | Yes | D5 uses the empty space and Escape; rule 4 says so. |
| D8/D9 conflated switcher closes with tabs-menu closes | Yes | Split into D8a/b, D9a/b/c by caller; the way back goes with the private list. |
| A18's Before depends on focus | Yes | A18a/b. |
| ⌘T in an empty pane beside a private page opens regular | Yes | Row A22, rule 5, fixed. |
| Rules 1 and 3 too absolute (links from apps, system search, Reopen, Archive) | Yes | Rule 1 is about dismissals; rule 3 lists destinations; rows B6, B7. |
| The way back needs a lifecycle; "every frame" not provable by settled shots | Yes | One presentation, used once; the private tab is shown before the fade; a video of the owner's steps is read frame by frame. |
| A19 and D13 too weak | Partly | Side-pane private behaviour is unchanged and covered by `SidePaneTests`; this change touches neither the side pane nor window creation. Multi-window stays code-checked: XCUITest drives one scene. |
