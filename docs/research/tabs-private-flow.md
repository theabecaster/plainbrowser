# One tab, no tab, and private: the whole flow (2026-12-22)

Lane tabs-private-flow. Owner, TestFlight 2612220022 on the unfolded Duo: the private start screen
had no buttons until he left the app and came back; with one empty tab or none he found no way to
add another; review the whole flow against Safari, and change little.

## 1. The states and what must show

"No tabs" is a list that holds only its fallback: the empty tab Plain made where the last one closed
(`ControlRules.standsForNoTab`). R and P are regular and private.

| State | Phone bar | Closed Duo (vertical bar) | Unfolded Duo, iPad (top bar) | Sidebar shown |
|---|---|---|---|---|
| No tabs, other list empty | Start; New Tab in More | Start; "+" | Start; Tabs, "+"; no tab row | Start; New Tab in the sidebar |
| No tabs, other list has tabs | as above, and the grabber and Show All Tabs | as above, and Tabs | as above | as above |
| One empty tab of the user's | Start; grabber; New Tab in More | Start; Tabs, "+" | the same, one tab in the row | one row |
| One page, several, pinned only | the page's controls; New Tab in More | Tabs, "+" | the same, every tab in the row | every row |
| Split | (none) | (none) | the focused pane's controls | the pair as one row |
| Editing | the field; Start's buttons aside | the same | the same | the same |
| Switcher | its own bar; an empty list has its one button | the same | the same | (All Tabs) |
| P locked | the locked screen over everything | the same | the same | the same |
| P unlocking | the same, Unlock off | the same | the same | the same |
| P unlocked | as the tab state says, on Night | the same | the same | the same |

On Start with the field closed: Search, and the shortcuts (P: Leave Private; R: Private Tab, Reopen
Tab, Archive, Import as they apply). That holds in every row above, in both modes.

## 2. The transitions

| Transition | Lands on |
|---|---|
| Switcher, other side | that list, nothing chosen: the screen under it keeps its mode |
| Leave Private | the regular fallback, or a new regular tab, field open; an empty private tab left goes |
| New Private Tab, or "+" in private | an empty private tab, field open; it takes a lone fallback |
| Close the last tab (bar, strip, sidebar, card, ⌘W, page), Close All | no tabs, same mode, at rest |
| Unlock succeeded | the shield fades, the screen is as it was |
| Unlock cancelled or failed | still locked; the button asks again |
| Background and return, device lock | P with a page: locked; P empty: as it was |
| Notification banner, Control Center, Notification Center | covered while inactive, then as it was |
| Fold, unfold, rotation | the same state in the new layout |
| Cold launch | regular always; private tabs come back locked |

## 3. Where the code did not match

The code before this lane (`843cd1118`); all five are fixed, and the state table above has moved with
them: with nothing open the wide top bar keeps Tabs and "+", and has no tab row.

Read from the code; "probe" marks what a simulator run must still confirm.

| # | State | Must show | Shows | Cause |
|---|---|---|---|---|
| 1 | Start, field closed, any mode | Search and the shortcuts | nothing, until a keyboard hides again (probe) | `EmptyTabView.keyboardUp` is a latch: set by `keyboardWillShow`, cleared only by `keyboardWillHide`. A show with no hide leaves the buttons clear. |
| 2 | No tabs, both modes, bars with a "+" | "+" | an empty slot | `ControlRules.newTab` hides with `standsForNoTab` |
| 3 | No tabs, phone bar | New Tab in More | no New Tab in More | `ControlRules.moreNewTab`, the same rule |
| 4 | No tabs, top bar, Tab Layout Above | no tab row, a 73 pt band ("the strip goes", 2026-12-07) | an empty 44 pt band | `DuoLayout.showsStrip` asks only `tabRowShowsWithOneTab`, never the count |
| 5 | New Tab on the fallback | one tab in the row or sidebar, count 1 | no tab listed until another change (probe) | `TabStore.endFallback` tells nobody; the other list changes do (`EngineTabs.scheduleChange`) |

They are three causes, not one missed update: 1 is a stored state, 2 to 4 are rules that a full
refresh draws the same way, 5 is a change nobody announces.

Evidence for 1: in the owner's picture the mark and the sentence stand where a column that still
holds the button and the shortcuts puts them, centred over a keyboard guide that is down. So they
were laid out and clear, and the guide was right where the latch was wrong. Which system event
sends the unmatched show is not known. One unanswered post on Apple's forum (thread 856023) reports
show and hide notifications on iPhone Duo with no keyboard, on rotation, Notification Center and a
peek at the app switcher.

## 4. Safari and Chrome

Two cells are open: a UI test may not launch Safari (`scripts/lib/check-isolation.zsh`), so nobody
watched it do them.

| Question | Safari | Plain |
|---|---|---|
| What locks private | leaving Safari, leaving Private Browsing, the device lock (Apple's guide) | the same, a page only |
| In and out of private | the tab overview, a swipe between lists | the switcher's switch, and one tap from Start, More or "+" held |
| "+" on iPad and unfolded | always in the toolbar | always, too, since this lane (2) |
| New Tab beside an empty tab | not documented, not observed | adds one, once the first is the user's |
| Last private tab closed | not documented, not observed | stays private, no tabs |

Chrome: its private lock is a setting, and it asks before Close All. Its empty private list was not
seen: it does not run in the simulator.
