# A split is one tab entry

Owner (2026-11-29): "when I use the side by side tabs in the iPad/Duo … the tabs on top should mix
into one tab with options to split them and turn them into single view each."

## What changes for the user

- Two tabs side by side are **one entry** in the strip (Tab Layout Above) and one row in the
  sidebar: both site tiles and titles in one capsule, left | right as the panes are.
- The entry stays when another tab is shown. A tap on a half of it brings the split back with
  that half focused; a tap on a half of the entry on screen focuses that pane.
- A tap on any other tab shows that tab alone, in the whole window. (Before: it replaced the
  focused pane's page, and the pair was lost.) New Tab from a split is a tab of its own too.
- The entry's menu (long press, right click): **Separate Tabs**, **Swap Sides**,
  **Close “<left title>”**, **Close “<right title>”**. Closing a half ends the split: the other
  page takes the window. Each half has its own close button (owner, 2026-11-30: "I cant even
  close the other pane, only one is closable"; until then only the focused half had one).
- Open in Other Pane on another tab while a split shows replaces the other pane's page, as today;
  the page it replaces becomes a tab of its own again.
- Several splits can be open, each its own entry (Chrome and Arc do the same). Making a second
  split never undoes the first.

## Model: `TabStore` owns the pairs

`TabWindow` gains `splits: [TabSplit]`:

```swift
public struct TabSplit: Identifiable, Hashable, Sendable, Codable {
    public let id: UUID          // stable through Swap Sides: the entry's identity in the lists
    public var tabs: [TabID]     // exactly two: left, right
    public var focused: Int      // the half focused last; the split comes back with it
}
```

- `panes` stays what is on screen (one or two panes, each a tab or the start page), and
  `focusedPane` the focus. `splits` is which tabs belong together, on screen or not. Both live in
  `TabWindow`, changed only by `TabStore`: one owner. The panes controller keeps owning only
  the views' arrangement (which slot is on screen, how wide).
- **Two kinds of placement.** An ordinary choice of a tab (`select` without a pane, a foreground
  `open`, a restored or reopened tab: all go through the store's one private `show`): a tab on
  screen gets the focus; a tab with a split brings its whole split, whatever the panes held; any
  other tab shows alone when both panes hold a tab (the pair stays in `splits`), else it takes
  the focused pane (a start-page pane beside a page fills, and that makes a split). An explicit
  placement (`select(_:pane:)`, `split(_:showing:)`: Open in Other Pane) puts the tab in that
  pane.
- One private function, `settleSplits(windowIndex:)`, runs once at the end of each operation
  that changed panes or tabs. Running it again changes nothing (ids and order are kept).
  1. A split is two different tabs of this window, both private or both regular, each in one
     split only; any other is gone (a tab closed, archived, discarded, its profile deleted).
  2. Two tabs on screen are a split, in pane order, `focused` = `focusedPane`; a split either
     was in before is gone (Open in Other Pane replacing a half). A private and a regular tab
     never share the screen: the focused one stays.
  3. A tab on screen whose split is not on screen brings it (the tab a closed tab hands its pane
     to).
- **Profiles.** Two profiles may share a split, as before (`ProfileStoreTests`: the focused pane
  decides the window's profile). The lists show one profile, so such a split is not a merged
  entry: its half of the window's profile lists as a tab, and choosing it brings the split.
- Closing a page that is half of the split on screen removes its pane: the other tab fills the
  window. (Before: the pane showed the closed tab's neighbour, which would now pair two tabs the
  user never put together.) An empty tab leaving a pane (a new tab left untouched) keeps the pane,
  as before.
- Tab closes that empty panes (`closeAllTabs`, `discard(refillingPane: false)`) no longer keep
  pane indices across the close: afterwards, a pane showing a tab that was not on screen before
  is emptied; a tab that was on screen and stays open (a pinned half) keeps the window.
- `separate(_:in:)`: both are tabs of their own; the window shows the focused one alone when
  that split is on screen. `closePane` (the page sheet's Close Pane: the focused pane goes, the
  other page stays) ends the split too, or rule 3 would bring it back. `swapPanes` swaps the
  shown split; `swapSplit(_:in:)` one that is not on screen. `moveSplit` moves both tabs.
- **Seating.** A split's tabs sit next to each other in the list, left then right, at the place
  of the first of them, whenever both are pinned or both are not and they are of one profile.
  Separate Tabs then parts the capsule in place; the switcher and the phone show them as
  neighbours. A pinned half stays among the pinned tabs (the entry stands at the first of the
  two; Swap Sides then swaps the panes only).
- **Layouts without splits** (Duo outer, phone, compact iPad window): nothing changes in the
  store. The lists show two normal tabs; the window shows the focused pane as today; a tap on the
  other half's card moves the focus; a tap on a third tab parks the pair. Unfolding brings the
  split back if one of its tabs is the one on screen.
- **Persistence.** `splits` is one text column on `tabWindow` (JSON, migration `v13.tabSplits`,
  default empty). Text that does not decode is no splits, never a failed session; the store
  checks every split it is given (rule 1: two members, distinct, this window's, one mode, unique
  ids and membership; focus clamped). Private splits are never written. A window that had tabs
  before the saved session loaded hands its splits over with its panes (`AppTabs`); private tabs
  opened in that first moment come back without their split.
- **Recently closed.** A `ClosedTab` records the split it closed with and its side when both
  halves closed in one batch (Close All Tabs, a closed window; columns `splitID`, `splitSide`):
  reopening the batch makes them a split again, on screen or parked as it was. A half closed
  alone reopens as a tab of its own. A reopened tab never goes into a pane beside a page it was
  not paired with (before, it went back to its pane index).

## Lists

`SideTabsDataSource` gains `splits: [TabListSplit]` (id, left and right tab ids, focused half,
on screen or not), empty where a split cannot show (`canSplit` false).
`TabListEntries.make(tabs:splits:)` (TabGalleryUI, plain values tested on macOS) folds `tabs` into
entries: a split whose two tabs are both listed (both pages, not empty tabs) is one entry at the
place of the first of them; anything else is a single. Strip and sidebar diff entries by id (the
split's id), so a swap or a focus change reconfigures in place and Separate animates as one entry
becoming two.

### Strip

- The merged capsule is as wide as two tabs and the gap between them. Width, the tabs' share
  and whole-tab snapping all count tabs, not entries, so merging two neighbours and separating
  never move the other tabs (forming a split from tabs that were apart does move the one that
  joins).
- Each half: tile, title and its own close button while on screen (closes that half, focused or
  not; the unfocused half's is dimmed with it). A hairline stands between the halves.
- On screen: the capsule is the solid selected plate, as any tab on screen. The focused half has
  primary ink, semibold; the other half is dimmed (tile and title at
  `FixedChoices.splitEntryUnfocusedAlpha`), the same language as the pane dim replacing the focus
  ring. No ring per half.
- Not on screen: the veil plate with the hairline, both halves in secondary ink, no close button.
- A touch names a half: that half gets the focus, whether the split was on screen or comes
  back. VoiceOver's activate has no half: the split comes back with its own last focus.
- Reorder: the entry drags as one; both tabs move together (`moveEntry`).

### Sidebar

- One row two tabs tall (88 pt): the left pane's tab above, the right one's below, one mark
  around both. Expanded shows both titles, each with its close button, as every row has one; the
  half without the focus is dimmed while the split is on screen. Same menu, same taps. The list became a flow layout so
  a row's height comes from the row, also while it is dragged.

### Tab switcher

- Stays two cards, side by side (seating makes them neighbours). A tap on either returns to the
  split with that half focused. One card would need a composed thumbnail of two pages at two
  sizes and a second zoom transition for a card that opens into two panes: not cheap, and the
  switcher is also the phone's list, where the pair is two tabs by rule. Each card's menu keeps
  Close Tab; closing one ends the split.

## Menu

| Item | Symbol | Identifier |
|---|---|---|
| Separate Tabs | `rectangle.split.2x1.slash` | `splitEntry.separate` |
| Swap Sides | `arrow.left.arrow.right` | `splitEntry.swap` |
| Close “<left title>” | `xmark`, destructive, inline group | `splitEntry.closeLeft` |
| Close “<right title>” | same | `splitEntry.closeRight` |

Titles are the compact titles, cut at `FixedChoices.splitEntryMenuTitleLimit` characters. The page
sheet keeps Swap Panes and Close Pane for the split on screen, unchanged.

## Edge cases

| Case | Behavior |
|---|---|
| Private | A split is one mode (store rule 1 and 2; the shell still refuses Open in Other Pane across modes). The private strip shows private splits merged; a change of mode parks the split like any other tab change. Private splits are memory only. |
| A tab of the other mode shown while a split is on screen | The window goes to one pane with that tab; the split stays an entry in its own mode's list. (`endSplitOfOtherMode` now only handles a page beside a start-page pane.) |
| A half closed from elsewhere (switcher, its close button, ⌘W, the page's `window.close()`) | The split ends; the other half fills the window if the split was on screen. One Reopen offer as today; it reopens as a tab of its own. |
| A half navigates | Tile and title of that half follow (the entry reconfigures; same id). |
| A half crashes | Unchanged: the pane shows the crashed state; the entry keeps both halves. |
| A half is an empty tab, or the pane a start page | Not merged: an entry needs two pages. The page beside it lists as a normal tab. A tab chosen then fills a start-page pane; beside an empty tab it shows alone and the empty tab drops. |
| Fold, rotation, compact iPad window (no split possible) | Two normal tabs in the lists; the store keeps the pair. Back on a wide layout the entry merges again and the split shows when one of its tabs is on screen. |
| Side pane (Reader, Find, History) over the second pane | Entry stays merged; the split is still the window's. |
| VoiceOver | One element: "Split, <left title> and <right title>" ("Private, …" in private), value "Selected, <focused title> focused" on screen, selected trait. Activating shows the split. Custom actions: Separate Tabs, Swap Sides, Close <left>, Close <right>. |
| Keyboard | Next/Previous Tab step through tabs as before: a step onto a half of a parked split shows the split, a step off a shown split shows the next tab alone. ⌘W closes the focused half. No new shortcuts in this pass. |
| Bar swipe to a neighbour while a split shows | Lands on the neighbour alone (the split parks). The other half is skipped as today. |
| Reorder | The entry moves as one in strip and sidebar. In the switcher a card dragged away from its partner goes back beside it the next time the split is on screen. |
| Close All Tabs | Closes both; the split goes. Reopen Closed Tab brings the batch back with its splits. A pinned half stays, alone. |
| Pin one half | Allowed; the two can't sit together then, the entry stands at the first of them. |
| Open in Other Pane on a half of a parked split | That tab leaves its old split (its old partner is a tab of its own) and joins the page on screen. |
| Open in Other Pane on the page on screen (page sheet) | The page moves to the new pane and the first pane takes a neighbour, as before, but never a half of another split (a start page when nothing else is left). |
| Window merge, closed window | A merged window keeps its splits; a closed window's reopen with it. |
| Auto-archive | Never a tab on screen (as today). A parked split's tabs archive like any tab; the split goes when one does. |
| Relaunch | Regular splits come back, parked or shown. |
| Two profiles in one split | Kept by the store; not a merged entry (the lists show one profile). |
| Drag a tab onto the entry | Not in this pass: the strip's drag is the system reorder session, which has no "drop onto" target without a custom drag. Open in Other Pane on the tab does it. |

## Fixed choices (block "Split tab entry")

- `splitIsOneTabEntry`: the decision itself, with the owner's words.
- `splitEntryUnfocusedAlpha = 0.55`: the unfocused half of the entry on screen.
- `splitEntryMenuTitleLimit = 24`: characters of a title in Close “<title>”.

No cap on splits: membership bounds them at half the window's tabs.

## Signposts

`split.separate` (event), `split.swap` (existing, also for a parked entry). Returning to a split
is a tab selection (`tab.select`).

## Tests

- Unit (macOS): `TabSplitTests` for every rule above; `TabStoreTests`, `ProfileStoreTests`,
  `TabSessionTests` (the columns round trip); `TabListEntriesTests`.
- UI (`SplitEntryTests`), Duo inner screen and iPad Pro 13": the merged entry; another tab then
  the entry returns, by half; Separate Tabs; Swap Sides; Close left and right; the menu on a
  parked entry; the sidebar's row; a private split; a parked split after a relaunch.
  Existing: TabsTests, DuoTests, IPadSplitTests, PrivateWideTests.
- Captures: strip and sidebar, light and dark, private, on screen and parked.

## Shell

`show(_:)` lays the panes out again after the store chose (`updateDuoLayout`), since a choice can
now change how many panes show. `settlePanesWithStore()` (`+SplitEntry`) makes the screen match
after the store changed panes on its own (a half closed, Separate Tabs): the layout, the focused
page in the focused slot (its web view changes parent, no reload), pages no pane shows detached.
`tabsDidChange` runs it, and the close paths run it at once.

The strip stays through a split opening or ending: a page resting at its top whose pane changes
size is held there until WebKit's relayout for the new size lands (`PageScrollMark.holdsTop`,
`UIScrollView.holdPageTop`), and meanwhile the strip keeps its share
(`stripReveal(_:for:keeping:)`; docs/decisions.md). Both live
in the scroll callback, for every page under the top bar, not in the split code.

In the pane lane's files (`+Panes`): `DuoUIState` gains `tabListHeld`,
`pageTabList`, `listsTabs`; `layoutInput` reads
`listsTabs`; `syncPanes` now detaches the page of a slot no pane uses any more
(before it only forgot it, since a pane only closed through paths that detached by hand). One
hunk; nothing in `PanesController`.

## Two more owner items (2026-11-29), built with this

1. "The app behaves weird when I close a tab in split mode on the Duo [...] once I close one of
   them the one left should become a single view, not give me an empty tab on the closed one."
   - Closing either half, from anywhere, ends the split and the page left fills the window
     (store: a tab beside another takes its pane with it, an empty tab too; two start pages side
     by side are one). No close leaves an empty pane or makes an empty tab.
   - Motion (`beginPaneCollapse`): the page left widens from its pane to the window while a
     picture of the closed pane closes toward its edge, `Motion.reflow`; Reduce Motion fades the
     picture only. Used by Close Tab, the switcher's close, the entry's Close and Separate Tabs.
   - The entry's menu is where the split is managed.
2. "When I close tabs on the Duo it closes the tabs bar, that shouldn't be."
   - The strip and the sidebar come with a mode's second tab and then stay while that mode has a
     tab (`FixedChoices.tabListStaysOnceShown`, `DuoUIState.tabListHeld`). A window that never
     had two tabs shows none, as the owner asked on 2026-11-27. Research and what was not chosen:
     docs/decisions.md, "A split is one tab entry; closing a half ends it; the tab list stays
     once shown".

| Case | Behavior |
|---|---|
| Close the focused half (its close button, Close Tab, ⌘W) | The other page fills the window and has the focus. |
| Close the unfocused half (the entry's menu, the switcher) | The focused page keeps the focus and fills the window (its web view changes pane slot, no reload). |
| A page closes itself (`window.close()`) in a pane | As Close Tab. |
| Close the page beside a start-page pane | The pane takes the tab the store hands it (opener, neighbour), else both panes are start pages and become one. |
| Leave an untouched new tab that sat in a pane | The pane goes with it; the page beside it fills the window. |
| Close All Tabs in a split | One start page. A pinned half stays, alone. |
| Close down to one tab with the list showing | The list stays, with its one tab. |
| Close the last tab | The list leaves (nothing to list). |
| Launch with one tab | No list until a second tab. |
| Private: close down to one private tab | The private list stays; leaving private shows the regular list by the regular tabs' own rule. |
| Strip collapsed with the bar (scroll) | Unchanged: the collapse hides the strip with the bar; this rule only decides whether there is one. |

## Plan review (Codex, round 1) and what changed

Selection versus explicit placement and settling once per operation (above); foreground opens go
through the same store path; pane indices are no longer kept across removals; closing the
unfocused half reconciles the focused page's slot; Close Pane stays Close Pane and ends the
split; closed batches record their splits; launch merging hands splits over; profiles defined;
a pinned half keeps its partition; restore validation and independent decoding; no cap.
