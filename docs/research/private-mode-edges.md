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
4. **Leaving the switcher without a choice goes back to the mode it was opened from.** Since
   2026-11-29 the switcher never drops a tab (an empty tab is a tab: state rules, principle 7), so
   the empty private tab is a card of the private list and every exit that picks nothing returns
   to it, in private; the "way back" below is gone (`NewTabRules.galleryExitShowsPrivateStart`
   was removed). Before: when the switcher dropped an empty private tab on the way in, every exit that is not a card, New Tab or a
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

## Revision 2: no always-visible Private | Tabs switch on wide screens

Owner, 2026-11-28: "on iPhone Duo inner screen and iPad there's now a private toggle always
showing, but I'd prefer if that was more discreet. The toggle when the tab switcher comes up is a
great place. I just think it defeats our app's 'plain' goal. I like the control of course but I'd
like to keep the main interface clean while still giving the user the right control and
experience."

7. **The switcher's Private | Tabs is the one visible mode control, on every screen.** The strip's
   trailing switch and the sidebar's (and rail's) Private and Tabs rows go, with their hairline
   and their long-press menus. iPad (supported since build 2611281558) uses the inner screen's layout, so the same
   holds there: checked on iPad Pro 13" (portrait, landscape) and iPad mini.
8. **The mode stays obvious without it:** Night chrome (top bar glass, strip, sidebar column,
   status-bar strip), the hand and "Private" in the pill, the private start screen with "Private"
   and Leave Private, and the switcher opening on the private list.
9. **Quiet ways in, no new chrome:** the "+" long press (New Private Tab), the tabs menu and More
   (New Private Tab), ⇧⌘N, a link's **Open in Private Tab** (new: on regular pages only; in a
   private page Open in New Tab is already private), the start screen's Private Tab, the
   switcher's Private side. **Quiet ways out:** Leave Private (start screen, More on an empty
   private tab), the "+" long press and tabs menu (New Tab), the switcher's Tabs side, closing the
   last private tab, Close All Private Tabs (tabs menu, switcher More).
10. **The sidebar shows nothing about the mode** beyond its Night column. A header ("Private") was
   considered and left out: the column's Night and the pill already say it, and a row that only
   labels is the chrome the owner asked to remove.
11. **The strip and the sidebar list the shown mode's tabs and show from that mode's second tab.**
   With the switch gone, a strip with one private chip (regular tabs hidden behind a control that
   is no longer there) would be a list with nothing to switch to, against the rule the strip and
   the sidebar already follow ("the tab list earns its place from the second tab"). The count
   follows the mode on every change of mode.

| # | Layouts | Situation | Before (dev) | Required (final) | Test |
|---|---|---|---|---|---|
| R1 | I strip | Regular, 2+ tabs | strip + Private \| Tabs at its end | strip only | `PrivateWideTests.testNoModeSwitchOnTheStrip` |
| R2 | I sidebar, rail | Regular, 2+ tabs | Private and Tabs rows, hairline, then New Tab and tabs | New Tab (when the bar has no "+") and tabs | `testNoModeSwitchInTheSidebar` |
| R3 | I | "+" long press → New Private Tab, Cancel | private start (revision 1) | same; strip/sidebar hidden (one private tab: none to list) | `testOwnerStepsStayPrivateWide` |
| R4 | I | Two private pages | strip lists both, switch says Private | strip lists both, Night; no switch | `testNoModeSwitchOnTheStrip` |
| R5 | I | Private page → back to the regular tab seen last | one tap on Tabs | strip: the tabs button → Tabs → the card; sidebar and rail (the tabs button shows or hides the sidebar): its long press → Show All Tabs, a pinch in, or ⌘⇧\, then Tabs → the card. "+" long press → New Tab makes a new regular tab instead | `testLeavingPrivateWithoutTheSwitch` |
| R6 | I, P, O | Link long press on a regular page → Open in Private Tab | not offered | a private tab with the link, on screen, private chrome | `testOpenLinkInPrivateTab`, `LinkMenuRulesTests` |
| R7 | I, P, O | Link long press on a private page | Open in New Tab (private) | same; no Open in Private Tab | `LinkMenuRulesTests` |
| R8 | I | Close All Private Tabs | strip/sidebar Private long press, tabs menu | tabs menu, switcher More | existing (`testCloseAllPrivateTabsFromTheTabsMenu`) |
| R9 | I | 3 regular tabs, 1 private page on screen | strip with 1 private chip + switch | no strip (one tab in this mode); the page gets the room | `testNoModeSwitchOnTheStrip` |
| R10 | I split | Going private in a split | ends the split when the other pane holds a regular tab; an empty pane stays (it turns private) | same | `testSplitEntryStaysPrivate` |

Codex review of revision 2, folded in:

| Finding | Taken? | What changed |
|---|---|---|
| R5 on sidebar layouts: the tabs button toggles the sidebar, so the switcher is the tabs menu's Show All Tabs (or a pinch in, or ⌘⇧\) (blocking) | Yes | R5 names it per layout: strip, the tabs button; sidebar and rail, the tabs button's long press → Show All Tabs, a pinch in or ⌘⇧\. "+" long press → New Tab opens a new regular tab, not the one seen last. |
| Open in Private Tab needs its own placement, created private before the load (blocking) | Yes | `LinkMenuItem.openInPrivateTab` → `LinkOpenPlacement.privateTab` → the shell makes a private tab, loads, shows. |
| Opener across modes | Yes | No opener: Back on its first page does not close it into a regular page, and closing it follows the private list's rules (the regular tab seen last when it was the last one). |
| The count must follow the mode, and a mode change must not slide the list | Yes | `updatePageTabCount` counts the shown mode's page tabs (`showsPrivateMode`, empty tabs left out) and runs at the end of `show` (once the page is attached) and from `tabsDidChange`; it remembers the mode it counted in, so a change of mode that shows or hides the list fades the list in place (the page takes its frame at once, nothing moves), while a tab opened or closed within one mode springs it as before. A first version crossfaded the whole window from inside `show`; on the inner screen the next page then failed to show, so the fade is the lists' own. |
| "Second tab" means a second page tab; split exceptions | Yes | R3: an empty private start never counts. R10: a split ends only when the other pane holds a tab of the other mode (an empty pane stays, private). |
| Close All Private Tabs on an empty private start or empty pane | Yes, by routing | There the switcher's Private side → More is the way (the tabs menu's Close All needs a private page on screen); kept so a menu never offers to close what is not on screen. |
| Open in Private Tab placement, scope, preview | Yes | In the opening group, right after Open in New Tab; web (http/https) links only, linked images too; never in a private tab. The live preview still loads in the source tab's mode before an item is picked: only the tab it opens is private. |
| Supersede the earlier rules; keep New Private Tab's label | Yes | state-rules (strip row, sidebar rows) and decisions ("Private as a clear mode on wide screens") get a dated note; the sidebar's New Tab row still reads New Private Tab while private; rule 8's "the switcher opens on the private list" holds when the private list has pages (§6, List shown first); since 2026-11-29 it holds always: the switcher opens on the mode on screen, an empty private list included. |

Rows changed by this revision: A10, A11 (the strip's Private side: gone; the entry is now the
switcher's Private side or the "+" long press), A14, A15 (the sidebar's Private row and its long
press: gone), A16 (the strip's long press: gone), B4 (the Tabs side of the strip and sidebar:
gone; the switcher's Tabs side), D9b (Close All Private Tabs from the strip or sidebar: gone; the
tabs menu and the switcher stay).

## Edge table

Layouts: **P** iPhone portrait (17, 13 mini), **PL** iPhone landscape, **O** Duo outer screen,
**I** Duo inner screen (strip above, sidebar left or right, rail, a split, the side pane open, book
pose = "Partially Open"). **iPad** (Pro 13" portrait and landscape, mini): the inner screen's layout, so every **I** row
applies there and the wide tests run on it. Multiple windows: Duo inner and iPad
(`Windows.canOpenNew`).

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
| A5 | P, O, I | ⇧⌘N (hardware keyboard) | Escape | regular page | regular page | private start | `testShiftCommandNStaysPrivate` |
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
| D5 | P, O | Private start, regular pages open, no private pages → Tabs (the regular list shows; Done hides: no card selected; since 2026-11-29 the empty private list shows, on Night: state rules §6, List shown first) → the empty space, Escape, or the Tabs side then Escape | regular start screen | **private start screen** (rule 4) | `PrivateModeTests.testSwitcherFromPrivateStartComesBackPrivate`, `testEveryWayIntoTheSwitcherStaysPrivate`, `testShowAllTabsKeyStaysPrivate` |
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

## Codex design review (captures: phone, Duo outer, Duo inner strip, rail, sidebar, split; light and dark)

No blocking finding: the mode reads at a glance in every frame without the switch, and the
untouched closes land where the rules say. The sidebar and rail heads are balanced with no gap
where the rows were; no "Private" header (agreed).

| Finding | Taken? | What changed |
|---|---|---|
| The strip's trailing end was wider than its leading end (the gap after the last tab, and the room the switch had) | Yes | 2 pt at both ends, gaps between tabs only (`TabStripViewController`). |
| The Duo outer screen's vertical bar stays light beside a private page | No, not here | The system's vertical bar and its panel are the inner-top lane's design; unchanged by this lane. Noted for that lane. |
| "Private Not Secure — localhost" is a lot of words in the pill | No, not here | The pill's lead word order is decided (docs/decisions.md, `PillLead`); private comes first so the mode always wins. |
| A selected strip tab truncates its title early | No, not here | The strip tab's width rules predate this lane (`FixedChoices.tabStripItemWidth`). |

## Results (2026-11-28, rebased on origin/dev fc519cd6)

- Before the fix (origin/dev): the owner's steps failed on every screen. New Private Tab, closed
  untouched, landed on the regular page (iPhone 17, Duo outer, Duo inner).
- After: `PrivateModeTests`, `PrivateWideTests`, `NewTabTests`, `SearchSheetTests`,
  `StateRulesTests` and `SmokeTests` pass on iPhone 17. `PrivateModeTests`, `NewTabTests` and
  `StateRulesTests` pass on the Duo outer screen. `PrivateWideTests`, `PrivateModeTests`,
  `DuoTests`, `NewTabTests` and `SearchSheetTests` pass on the Duo inner screen, in landscape,
  book pose and portrait. The new tests pass on iPhone 13 mini, and `PrivateWideTests` and
  `PrivateModeTests` on iPad Pro 13" (portrait, landscape) and iPad mini. The package tests pass
  (BrowserCore, `SideTabsViewTests`, `LinkMenuRulesTests`, `CompletenessTests`).
  `scripts/matrix.sh --quick` passes on all 7 rows.
- Already failing on origin/dev, not this lane's: on the Duo inner screen, five
  `StateRulesTests` fail on plain origin/dev at the same lines. Those tests are
  `testEmptyStartScreenHasNoSwitcher`, `testEmptyTabsDoNotPileUp`,
  `testFailedPillAndFindReplacesTheBar`, `testOneTabCardSwipedAwayGoesToSearch` and
  `testOneTabSwipeUpShowsItsCardAlone`. They test phone gestures (the bar's swipe up, the find
  bar) on a screen whose bar is on top.
- On the inner screen and iPad, the simulator's typed keys (⌘., ⇧⌘N, ⇧⌘\, Escape) are
  unreliable right after a sheet closes. There the tests use Cancel and the tabs menu. The keys'
  paths (`dismissSearchSheet(.escape)`, `tabsButtonTapped`) are the same code, and the tests
  cover them on the phone and the outer screen.
