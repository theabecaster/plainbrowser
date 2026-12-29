# State rules: which control shows when

Every control in Plain earns its place in the current state. This file says, for every state the
app can be in, which controls show, which hide, which dim, and which behave differently, and why.
The implementation follows these rules; the "Gaps" section lists where the code does not yet.

**Where the rules live in code.** `BrowserCore/ControlRules.swift` is the one place that turns a
state into shown / dimmed / hidden: `ChromeState` and `ControlRules` for the bar, the gestures,
the page menu, the tabs menu and the start screen; `GalleryState` and `GalleryRules` for the
gallery. The view code describes the state and applies the answer. `ControlRulesTests` checks
the matrix in section 8 row by row on macOS.

Owner's brief (2026-11-26): "If there are no tabs open and you have one single tab open, why
should we even show the tab switcher? Why should we even show the new tab button all over the
app? … there are many edge cases like this that need to make sense at all times to the user and
the state of the app."

## 1. Principles

1. **A control shows only when it can do something useful now.** A button that would do nothing,
   or only repeat a button next to it, is not on screen.
2. **No dead ends, no empty screens.** Every action lands somewhere useful. The only empty screens
   are ones the user asked for (an empty private or regular list; a search with no results), and
   each is one
   sentence and one main button (docs/ui-reference.md).
3. **One predicate per action.** A button, its gesture and its menu item share one condition, so
   they never disagree. The swipe up and Show All Tabs both open the switcher whenever it has a
   card to show (`others ≥ 1`, or a page on screen), and so does the tabs button's tap (on the
   phone bar, the page sheet's Show All Tabs and the tabs menu's): with one page tab all of them
   open the switcher with its card alone, New Tab on the "+" under it (§3).
4. **The same gesture always means the same thing.** When a gesture has nothing to do, it
   rubber-bands and plays the "nothing there" haptic. It never does something else instead
   (today a swipe up with no tabs opens search; that changes).
5. **Hide or dim: decide by mode.** Plain has five modes: *Start* (an empty tab), *Page*,
   *Editing* (search field open), *Gallery* and *Sheet*. Controls appear and disappear only when
   the mode changes. Inside a mode the bar keeps its shape: a control that is out of reach for a
   moment dims (Back), and the anchored buttons (Back, Tabs, More; on the phone bar Back,
   Messages and More) never move under the thumb.
   The wide top bar (the Duo's inner screen, iPad) keeps Back and Forward in its row in every
   mode, dimmed when they have nothing to do (owner, 2026-11-29). Forward is the one explicit
   exception in the phone bar (owner, 2026-11-29; docs/research/phone-bar.md): it joins Back's
   capsule only while there is somewhere forward, and the pill gives it its 44 pt. Only the
   pill's leading end moves, in one spring, and never while a finger is on the bar (§3, "The
   phone bar"). The Duo's system vertical bar packs its items itself, so there nothing hides
   inside a mode; it dims. The gallery's bar leaves a control out (More, Done, "+") with its piece
   of glass, and every other control keeps its place (lead, 2026-12-23; from 2026-11-27 the rest
   re-centred, so Private | Tabs moved under the thumb). The change fades in place, and lands
   without motion while a finger is on the gallery.
6. **Menus hide what does not apply and dim what is at a limit.** An item that never applies to
   this kind of page (Show Reader on a page with no article, Save PDF on HTML) is left out, as
   Apple asks of context menus. An item that applies but cannot go further right now (Zoom In at
   300 %, Next Tab on the last tab) dims, so the menu keeps its shape. That second half is Plain's
   choice, closer to Apple's rule for regular menus: the page menu opens both from More (a regular
   menu) and from a long press on the pill (a context menu), and it must read the same from both.
7. **An empty tab is a tab.** A New Tab with nothing in it yet is a tab like any other (owner,
   2026-11-29: "a new empty tab right now is not considered an actual tab but it should be it's
   just empty and also we should be able to open many new tabs as we want"). It counts among the
   `others`, it is a card in the switcher (a calm "New Tab" card: its start screen in miniature, in
   its mode's look, with the same page-to-card motion as a page), a row in the strip and the
   sidebar, and a neighbour for the bar swipe. New Tab always adds a tab, from an empty tab too.
   Leaving an empty tab keeps it; it is restored at launch like any regular tab. One exception:
   picking Switch to Tab from an empty tab's field closes that empty tab with no trace (no
   Reopen), as Safari does, because the tab was only the way to the open one (owner report,
   2026-12-14; docs/decisions.md, "Switch to Tab closes the empty tab it started from"); a split's
   empty half stays with its split. Two things set it
   apart, both because it has nothing in it: its close offers no Reopen (nothing to bring back),
   and a New Tab whose field closes with nothing typed simply stays, on its start screen (owner,
   2026-11-30: "It stays"). Empty tabs Plain made, not the user, never stay behind (lane
   fix-phantom-new-tabs, 2026-12-18; docs/decisions.md, "No New Tabs nobody opened"): the
   window's fallback goes with no trace when another tab of its list shows in its place, a gone
   window's empty tabs do not join the window that takes its tabs, and an empty tab idle for the
   archive interval closes with no trace in the archive pass (a split's empty half stays with its
   split). From 2026-11-28 to 2026-11-30 that close cancelled the New Tab: the
   tab it came from came back and the untouched tab went, which made New Tab from a New Tab
   remove itself (docs/decisions.md, "New Tab stays"). Until
   2026-11-29 the rule was the reverse ("empty tabs are never left behind": dropped when left,
   reused by New Tab, never a card; docs/decisions.md, "An empty tab is a tab").
8. **At most one New Tab button on screen.** On a page and on Start alike in the Duo's
   bars (the outer screen's vertical bar, the inner screen's top bar) the bar's "+" is the one
   (owner, 2026-11-27: "a quick way to open a new tab instead of having to open the tab
   switcher"; docs/research/new-tab.md); while the gallery is up, the gallery's "+". The phone
   bar has no "+" (owner, 2026-11-29: the bar was crowded; docs/research/phone-bar.md, option
   A): there New Tab is the page sheet's first tab chip and the tabs menu's first item (the pill
   was also a way into a new tab until 2026-11-30, when typing over a page's address began to load
   in the same tab: owner, "Same tab"). The other
   ways are shortcuts, not buttons: the card past the last tab (a gesture), the "+"'s long
   press (the other kind), New Tab in the tabs menu, New Private Tab in More and ⌘T. The strip
   on the inner screen has no "+" of its own, and the sidebar's New Tab shows only while the bar
   has none. The card past the last tab is a place, where the next tab would sit. A menu item
   that repeats the button it opened from is fine. None of these depends on the tabs there are: with
   no tabs, New Tab is where it is with tabs, in both modes (owner, 2026-12-22).

9. **A control never stores the state it shows** (owner, 2026-12-09: "the button shouldn't have
   this state discrepancy with the app; the app state should drive the button state, not this
   sync thing"). Whether something is open is held once, by the window's state that owns it. A
   button's face (selected, filled, its label "Hide …") is drawn from that state each time it
   changes, in the same turn; a tap only asks the owner for a change, reading the owner and
   never the face or a copy of the rules; and what is on screen is drawn from the same state.
   An end of a motion never writes the state and never draws a face: it only puts away what the
   state, read then, says is gone. Motion that a second tap can meet turns around from where it
   is, on one value. So the last tap of a fast run wins, and a button cannot show what is not
   there. First applied to Messages (below, "Messages" in "Every bar control"; `isMessagesOpen`);
   the sidebar's toggle and the Tabs slot already read their owners (`duo.sidebarRequest`,
   `isShowingGallery`). docs/decisions.md, "A control never stores the state it shows".

Sources behind these choices are in section 9.

## 2. Terms used in the tables

| Term | Meaning |
|---|---|
| `start` | No tab on screen, or the tab on screen has no address and is not loading. The start screen shows. |
| `page` | The tab on screen has an address: loaded, loading, failed or crashed. |
| `others` | Open tabs besides the one on screen, regular and private together, of every profile (the switcher is the way to another profile's). Empty tabs count (principle 7); a list that holds only its fallback holds none (2026-12-07). |
| `profile` | The window's profile: the regular tab in the focused pane is always of it. It changes only by an explicit pick in the switcher (opening a card, New Tab or an archived tab in the list of another profile picked in the capsule; a Reopen there only brings the card back to that list) or by deleting it (to Personal); no other way shows another profile's tab (F14 of the tab model, decisions 2026-12-01). New tabs, the bar swipe, Close All Tabs, Reopen Closed Tab, ⌘Z, the archive and the start screen use its tabs. |
| `list` | The tab on screen's own list (regular or private), which the bar swipe moves through: every tab in it, empty ones too. |
| `closed` | The recently closed stack holds a regular batch. |
| `archived` | The archive holds at least one tab. Needs a cheap count from Storage. |
| shown / — / dim | Shown and working / hidden (slot kept in the glass bar) / shown but disabled. |
| ≠ | Shown, but behaves differently in this state; see the note. |

## 3. The bar (Page and Start modes)

### Tabs slot (third button; the system bar's Tabs item on the Duo)

One slot, two faces: Tabs, or hidden. The long press always opens the tabs menu (section 5). The
tap follows the swipe up's predicate (principle 3), so the button and the gesture never disagree.

On the phone bar (`ControlRules.tabsSlotIsGrabber`: every iPhone but the Duo, compact iPad
windows, pages and Start alike) the slot's face is the grabber, not a button (owner, 2026-12-11:
"the bottom bar seems too overloaded"; "The phone bar" below). The rows below hold for it as they
do for the button: the grabber shows where Tabs would (`barGrabber`), inside the pill; it takes no
touch. Tabs' tap is the swipe up and the page sheet's Show All Tabs, its hold is More's hold.
Where Tabs would hide (nothing open), the grabber hides. The Duo's
bars, the top bar and the skinny bar keep the button (`tabsButton`).

| State | Face | Tap | Why |
|---|---|---|---|
| `others ≥ 1` | Tabs (`square.on.square`) | Gallery | There is somewhere to switch to. |
| `others = 0`, `page` | Tabs (`square.on.square`) | Gallery: this tab's card alone, centered, with the same page-to-card motion as the swipe up | Owner, 2026-11-27: "Not having a tabs button when there's only one tab is weird too — match the behavior to what dragging the URL bar up does now." Was "+" (New Tab) until then. New Tab is the bar's "+" beside it on the Duo (2026-11-27, new-tab lane), and on a phone the page sheet's New Tab chip (2026-11-29), with the tabs menu's New Tab and New Private Tab, and the switcher's Private side. |
| `others = 0`, an empty tab on screen | Tabs (`square.on.square`) | Gallery: its New Tab card alone, centered, with the same motion | An empty tab is a tab (principle 7, owner 2026-11-29), and one tab shows its card as one page tab does (owner, 2026-11-27). |
| No tabs in the list on screen, the other list holding tabs (its last tab closed, regular or private) | Tabs (`square.on.square`) | Gallery on the list on screen, empty ("Private tabs show up here…" with New Private Tab; "Your open tabs show up here." with New Tab), the other side one tap away; it fades in, with no card to zoom into | Owner, 2026-12-07: "I should be able to go to the no tabs state by closing the last tab in both regular and private mode". The fallback alone in its list is "no tabs" for that list whatever the other list holds (`ControlRules.standsForNoTab`: no New Tab card, no Close Tab; New Tab stays, owner, 2026-12-22); the Tabs slot stays only because the other list's tabs are behind it. Until then a tab in the other list made the fallback a tab like any other, so closing the last private tab read as a New Private Tab. |
| Nothing open: the window's fallback alone (first run, everything closed) | — on the phone bar and the Duo's outer bar; the wide top bar: Tabs (`ControlRules.opensGallery`, 2026-12-22) | — ; the wide top bar: the switcher, empty, with New Tab and the Private side | There is nothing to switch to. In the wide top bar every button has its own place, so a hidden one leaves a hole. A window always shows a tab (docs/research/tab-model-2026-11-30.md, principle 1, 2026-12-01): where "no tab" stood, the start screen is now the list's fallback, an empty tab Plain made, and while it is alone the bar has no Tabs slot, no New Tab card and no Close Tab (`ControlRules.standsForNoTab`). New Tab stays (owner, 2026-12-22): the first makes the empty tab on screen the user's, the next adds one. The tabs menu's other items (New Private Tab, Reopen Closed Tab, Archived Tabs) show as shortcuts on the start screen (Private Tab, Reopen Tab, Archive) and are in the switcher, so none of them is ever out of reach. |
| Side tabs in effect (Left, Right) | The sidebar's toggle: `sidebar.leading` at the bar's leading end before Back (Left), `sidebar.trailing` at its trailing end after the pill (Right); "Hide Sidebar" / "Show Sidebar" | Hides the sidebar, or brings it back at the width it last rested at (Rail during a split, a book pose or with the side pane open) | The sidebar is the tab list, so the slot toggles it rather than opening the gallery (M3 lane, D6 B); owner, 2026-12-01: "there should be a toggle that shows on the address bar to toggle it too same as the tab switcher does now". The long press keeps the tabs menu. The bar beside the sidebar is the skinny bar (below): New Tab, the mode, All Tabs and More are in the sidebar. The swipe up is off: the sidebar is the switcher. |

- **The tabs items are never only behind a long press** (owner, 2026-11-26). New Private Tab,
  Reopen Closed Tab and Archived Tabs are in the switcher in every state where they apply (its
  Private side and "+", its More menu and archive notice), and the start screen shows them as
  small shortcuts under the mark; until 2026-12-09 More carried them too (§4). The
  long press on the tabs slot is a shortcut to the same items, as Safari keeps Recently Closed
  behind a long press on its New Tab button. The Reopen toast after every close is the visible
  way back.
- **Teaching the long press: a one-time TipKit tip, no glyph on the button.** Kept after the
  one-tab change (2026-11-27): the long press still holds the same menu, and the button now shows
  as Tabs in more states, so the tip has more chances to be seen, not fewer. Options weighed: a
  menu indicator on the button (`UIButton.Configuration.indicator`) is the pop-up button's
  chevron, which tells the user a tap opens a menu, and here a tap does something else; it also
  breaks the bar's five equal glyphs. Safari's and Mail's toolbar buttons with long-press menus
  carry no indicator either. A one-time tip is Apple's own way to teach a hidden gesture
  (TipKit), it shows once and never again, and it costs nothing on screen afterwards. So: after
  the user has opened the gallery twice with a tap on Tabs, a popover tip over the button says
  "Touch and Hold for More" (in the phone bar, whose "+" is that menu's first item, "Touch and
  Hold for New Tab and More"); opening the tabs menu retires it. Because every item is also in
  the switcher and on the start screen, a user who never sees the tip loses nothing. Tips are off under UI tests and perf runs
  (`-Plain…` launch arguments). Not on the phone bar (2026-12-11): it has no Tabs button to point
  at, and the grabber's form, the page sheet's Show All Tabs and the taught swipe up teach the way
  in with no new words (lead).
- **Teaching gestures to people who never saw the intro (2026-12-02).** The same kind of
  one-time TipKit tip, at the moment it helps, never a what's-new screen except an owner-ordered update intro: the pinch to
  summarize, inside the summary sheet under its title, when Summarize Page was chosen from the
  menu after two earlier times ("Pinch to Summarize", "Pinch in on a page to summarize it.");
  drag to split, over the strip or the sidebar right after a tab drag lands there, after three
  earlier drags where a split can show ("Drop a Tab on Another", "Hold it over a tab to show the
  two side by side."). At most one tip of any kind per launch (the tabs tip included); each
  retires when its gesture is used; the pinch tip never shows on a phone whose intro already
  said it. Default browser, passkeys and AutoFill need none: the empty-tab card reaches updaters,
  and the others appear in the system's own sheets when a site asks.
- **No count badge.** docs/ui-reference.md says no badges. VoiceOver reads "3 tabs" as the value.
- **The swipe up from the bar always means the switcher.** It opens the gallery whenever the
  gallery has a card: another tab, or the page on screen (owner, 2026-11-26: "Allow users to drag
  the URL bar up when there's only one tab"). With one page tab the page shrinks into its card,
  centered as in the app switcher, with New Tab on the "+" under it (§6); an empty tab's start
  screen shrinks into its New Tab card the same way. Only with no tab at all does the page lift a
  few points, rubber-band back and play "nothing there". It never opens search: the search field is one tap on the pill, and
  the swipe must keep one meaning.
- **A top bar has no swipe up** (the Duo's inner screen, iPad-size windows; docs/decisions.md,
  "Duo inner screen: Safari's top bar": it would pull away from the page). Tabs, with the same
  predicate, is the way to the switcher there. It never opens search either.
- **Pushing the address off its own edge hides the controls** (2026-12-24): down on a bottom bar, up on a
  top bar's address. One meaning on both, though up is the switcher at the bottom. Its
  menu equal is More's Hide Controls, and it follows the same condition (`FramelessRules.mayHide`); where
  that says no, the page gives a few points and plays "nothing there". Past 24 pt or with a flick it goes
  on when let go; short of that, turned back or cancelled, the bar returns (`FramelessPush`).
- **The small pill and a top bar's slim band take that push too** (2026-12-25), on their own glass, and with their
  tap nothing else: no sideways swipe, no swipe up, no hold. It counts from 24 pt, or from 70 % of the room between the
  finger and the edge where that is less, never under 12 pt. Given up, the pill is the pill again and the band the band.
- **A push has the bar and the strip for itself.** A finger on the page, a reveal, a resize or a fold takes them from
  it. None begins while a snap moves the bar, or during a resize or a fold. With the bar hidden there is nothing to
  push: a short scroll up brings it.

### A page covered by Messages: the bar belongs to the page (design lead, 2026-12-18; the outer screen: owner, 2026-12-22)

Messages can fill the window while the page's bar stays: the side pane at Full Width under the
top bar (the Duo's inner screen, iPad), and the full-screen surface beside the Duo's vertical bar
(the outer screen). No control acts on something the user can't see. Under the top bar a control
brings the page forward, then acts (`BrowserViewController.bringPageForwardForItsBar`). Beside the
vertical bar the page's buttons rest (`ControlRules.barRestsForMessages`): dim in their places, no
tap, hold or menu, announced as dimmed; a hidden one stays hidden, so nothing moves. They work
again as soon as Messages closes or the Duo unfolds.

| Control | Under the top bar (inner screen, iPad) | Beside the vertical bar (outer screen) | Why |
|---|---|---|---|
| Tabs | The switcher fades in over Messages (no zoom: the page is out of sight). Done, the empty space around the cards (in a list with none it does nothing, §6), Tabs again and Escape fade it back out to Messages as it was. A card picked is a page asked for: its page shows, the chat stepping back beside it | Rests | Owner, TestFlight 2026-12-18: "press the tab switch button on the address bar then the bar is gone". The switcher opened under the pane: the bar left for a switcher out of sight. |
| Back, Forward | The page comes forward (the chat steps back to its width, `givePageItsRoom(.requestedTab)`), then moves | Rest | They moved the page out of sight. |
| The pill | Shows the address of the page behind the chat, not dimmed (it says what is behind). A tap brings the page forward and opens the field as usual | Out of sight under Messages | The field is the page's. |
| More | Opens over Messages. Its page items (the address row's Reload, the tiles, the page's chips and rows) bring the page forward first, then act; Copy Link answers in place; the window's items (New Tab, the places, Downloads, Settings) act in place, Messages staying | Rests | Options act on the thing they name. |
| New Tab | A new tab shows with its field (a page asked for) | Rests | Owner, 2026-12-22: beside Messages the side buttons "are pointless except the messages button of course". |
| Messages (selected) | The way back to the page; no unread dot while selected | The same, and the one button that works | §3, Messages row. |

Keyboard shortcuts are the same on both: one that asks for a page (⌘T, ⌘L, ⌘2) closes Messages or
gives the page its room, and ⇧⌘\ opens the switcher over Messages.
Settings, History, Reading List, Favorites and the Passport are sheets on the outer screen: they
cover the vertical bar, so nothing rests for them.

On a phone the surface hides the bar (§3): none of this applies there.

### Every bar control

| Control | Start | Page | Hide or dim | Why |
|---|---|---|---|---|
| Back | — (wide top bar: dim) | shown; dim when there is nothing to go back to | Dim inside Page | The most used button, leftmost; its place is muscle memory. Safari and Arc both keep Back in reach. On Start there is no page and no history. In the wide top bar (the Duo's inner screen, iPad) Back is always in the row, dim on Start too (`ChromeState.usesTopBar`). |
| Forward | — (wide top bar: dim) | hidden until there is somewhere forward (wide top bar: dim). A narrow phone's bar (below 390 pt: the SE, the mini, upright) has one place for history: Back while it can act (Back's long press lists the pages forward after the pages back, and the page sheet's address row keeps Forward), else Forward in Back's place (`ControlRules.forwardInPhoneBar`; the lead's call, 2026-12-07) | Phone bar: hide, its slot goes to the pill; wide top bar: dim, never hidden | Rarely available. Safari 26 shows Forward only after Back is used (MacRumors). In the phone bar Back and Forward have their own capsule, which holds only what shows and grows away from Back toward the pill, so Back, Tabs and More never move ("The phone bar" below). On the Duo's vertical bar: dim. In the wide top bar Back and Forward are both always in the row, each in its own 44 pt slot, dimmed and inert when there is nowhere to go (owner, 2026-11-29: "both forward and back should always exist, just dim when not available"), on Start and in the reader too, so the row never changes shape. The long press lists the history whenever the button is enabled. |
| Back in special pages | | Reader: closes the reader. A post opened from a chat card, on its first page: back to its conversation. A source opened from a summary, on its first page: closes it and the summary comes back. A child tab's first page: closes the tab and returns to its opener. | | One Back for "go to what I was looking at". |
| New Tab ("+", Share's slot until 2026-11-27; the Duo's bars only since 2026-11-29) | the Duo's bars: shown on an empty tab, and with no tabs (owner, 2026-12-22; until then the Search button was the new tab) | the Duo's vertical bar and top bar: shown on every page (loading, failed, crashed, the reader, private). The phone bar: none (`ControlRules.newTab`); New Tab is the page sheet's chip (`moreNewTab`, §4), the tabs menu's first item, the card past the last tab, the switcher's "+" and ⌘T, on Start as on a page | Never hidden by Start since 2026-11-29 | New Tab always adds a tab, on Start too (principle 7; until 2026-11-29 it was hidden there, as it reused the empty tab). A tap opens the kind on screen with the keyboard up; a long press, the other kind. The new tab stays however its field closes, with nothing typed too: it rests on its start screen, and the page it was opened from does not come back (owner, 2026-11-30: "It stays"; from 2026-11-28 to 2026-11-30 an untouched close cancelled the New Tab and went back to the page). So closing the sheet never changes the mode: New Private Tab over a regular page stays on the private start screen; New Tab over a private page, on the regular one (docs/research/private-mode-edges.md). Share is the page sheet's last tile (§4). |
| More (page menu) | shown | shown | Never hidden; the skinny bar has none: the sidebar footer's More opens the same sheet, and the pill's long press | History, Settings and Favorites apply everywhere. No Messages dot and no Messages chip since 2026-12-07 (owner: "take messages out from in the three dots menu"): the bar's Messages button carries both. |
| Messages (`Glyph.messages`, `PageButton.messages`, `ControlRules.messagesButton`) | shown | shown | Hidden only with the bar (editing on a page, Find, Hide Items) and where the app has no Messages; dim under the switcher with the page's other buttons. While the address field is open it is one more bar button, doing what its neighbours do; nothing offers Messages beside the field (owner, 2026-12-22) | Owner, 2026-12-07: "add the messages button to the side bar and equivalent in other screens ... this will make it more accessible". Owner, 2026-12-22: someone typing an address is not asking to message, so Messages gets no button or priority of its own there (reverses 2026-12-13) |
| Tabs slot | see above | see above | | VoiceOver value: the tab count, and the window's profile with two or more ("3 tabs, Work"). No badge. |
| The skinny bar (Tab Layout Left or Right in effect, `ControlRules.usesSkinnyBar`) | the sidebar's toggle on the sidebar's side, Back, Forward, the pill with Reload, Messages by the pill | same | — | Owner, 2026-12-01: "in left or right tabs mode the side menus can be used for all tab management so remove that from the main address bar ... leave back and forward and reload on the address bar but settings (dots), new tab and tab switcher can be removed." New Tab is the sidebar's first row, the Private switch, All Tabs (the switcher; its long press the tabs menu) and More (the page sheet) its footer. The pill is compact (owner, 2026-12-01: "the address bar and text field become more compact"): 36 pt of glass in the row's 44 pt frame, which still takes the touches, the host and the field in the subheadline style (Dynamic Type scales it), 12 pt ends and a small Reload (`AddressPill.setCompact`, `FixedChoices.compactPillHeight`, `compactPillEndInset`); the search field keeps those metrics where it opens in the bar. The band's height and the collapse are every top bar's; the pill keeps its 560 pt cap. docs/decisions.md, "The skinny bar and the full sidebar". |
| Bar shape | beside the pill: the bar shrinks to a capsule (Messages and More) at the pill's trailing end, the grabber inside the pill, and the pill takes the rest of the row at the bottom (`ControlRules.barBesidePill`) | one row: Back's capsule, the pill (the grabber inside it), then Messages and More in a capsule ("The phone bar" below) | Changes between modes only | Start is its own mode, so the bar may change shape (principle 5); the Duo's vertical bar packs its items itself. On a wide screen (the Duo's inner screen) the bar is the top bar in every mode: Back and Forward at the row's leading end, the pill, then Messages, Tabs, New Tab and More at its trailing end. Beside the Duo's status corner the row is pairs around a pill in the middle of the page (owner, 2026-12-22): Back and Forward, a gap, Messages and Tabs by the pill, the pill, New Tab and More (`ButtonBar.pairSide`); there every button keeps its slot, shown or not, so nothing moves as a tab opens or closes, a page loads, private changes or the field opens. Beside the side pane the pill takes the room between its neighbours, the same gap on both sides (upright, 119 pt). Beside a sidebar it is in the middle of the page left, where it can be 200 pt wide there. In a right-to-left layout the clock stays at the right, beside Back and Forward, so Messages and Tabs are on the pill's other side. The buttons are bare glyphs on the band's glass, with no capsule behind them; Back and Forward keep their two slots in every mode (dim on Start). On iPad Tabs and New Tab come in beside More, which never moves. |
| Pill | placeholder "Search or enter address" | host, after one quiet lead word (`PillLead`): "Reader —" while the reader is open, "Post View —" in Post View, "Translated —" on a translated page, else "Not Secure —" on http, mixed content or a passed certificate (a private page shows the private mark and "Private" before it). Where the words and the whole host do not fit (a narrow pill, or beside Reload, Page Appearance or Site Comments) the word becomes its symbol (`doc.plaintext`, `play.rectangle.on.rectangle`, `translate`, `exclamationmark.triangle`) and the host stays whole, never "…ader — host" (2026-12-07); on a failed page the address that was tried | Never hidden by a mode; while reading it may sink away (below) | The one way to search. |
| Page appearance control (in the pill, leading edge) | — | a moon (Dark) or a sun (Light) in the accent while Plain shows the page that way, by the default or this site's choice; a slashed circle (Off) in the ink while this site is Off against a default; otherwise absent | Absent while editing, during a bar swipe, in the collapsed pill (the collapse fades it with Reload over the first third, keeping its room, so the host never moves), under the reader, on error pages | A tap opens its menu, three page themes with what each does: Dark ("Light sites turn dark"), Light ("Dark sites turn light"), Off ("As the site made it"), the one shown checked, on every site, and Use for All Sites while the site has its own choice (not in private tabs); its title says whose choice it shows ("Page Appearance · This Site" or "· All Sites"). A pick ticks and crossfades, no reload. A pick is this site's only, the first too; the default changes with Use for All Sites, Settings or the suggestion's card. Never changes Plain's own colors. `ControlRules.pageAppearanceIndicator`; docs/decisions.md, "Page appearance". |
| Pill long press | page menu (app items only) | page menu | | Same menu as More. |
| Messages glyph in the pill (gone since 2026-12-07, later: the bar's Messages button above; `ControlRules.pillMessages(_:)` is always hidden; what follows is its history) | — | — | Not in the pill with nothing unread; hidden while the field is open and while Hide Items picks; the bar's collapse fades it with Reload (gone by a third: the compact pill and the slim band are the host alone; its room stays, so a scroll moves nothing). Never under the switcher | Owner, 2026-12-07, build 2612070846: "only show the message bubble there when there's unread messages" (always there, it read as part of the page). Before that, 2026-12-07: "messages are too hidden". With unread, for everyone wherever the app has Messages, signed in or not, on a page, the start screen, private tabs, the reader and error pages (a place, not a page). Sized and weighted as Reload, in the ink (Coal: the private glyph's light), with a red dot (the system's indicator, 8 pt) at its top trailing corner (the app icon's count: muted conversations don't raise it). It takes the capsule's end; Site Comments and Page Appearance sit after it toward the host. It arrives and leaves by fading in place while the glyphs after it slide one place on `Motion.content` (a short host stays centred; Reduce Motion: a crossfade). On a pill with room for one glyph beside the host's shortest form and Reload (the phone bar's narrower pills: the SE), it gives way to Site Comments and More's dot says the unread; on a pill with room for none (the inner screen upright with the side pane open) both yield. Nothing unread, Messages is the start screen's shortcut, the page sheet's chip and the pane's segment. Where Messages is the side pane's section the glyph is selected (filled, in the accent, no dot) and a tap hides the pane. VoiceOver: "Messages", value "3 unread". |
| Site Comments glyph in the pill (`text.bubble`, `Glyph.siteComments`, `ControlRules.pillComments`) | — | at the resting pill's leading end, before Page Appearance, on every page whose address has a thread (`CommentHost.key`), loading or loaded, and in the reader | Hidden on the start screen and a new tab (no page), in private tabs (Site Comments has no private thread), on pages without a thread (not http or https, a file, a local, private or IP host), on failed, crashed and resend pages (unless the reader is open), where the app has no Messages, while the field is open and while Hide Items picks; the collapse fades it with Reload, keeping its room. Never under the switcher. Keeps the one spot where only one of the two fits (above); yields to the host where none fits | Owner, 2026-12-07, build 2612070846: "add a site comments on there too that will always be there". A tap opens the page's thread, as the page sheet's row does (which stays). No count or "new" mark: Site Comments has none anywhere. Sized and weighted as Reload, in the ink. VoiceOver: "Site Comments", hint "Opens the comments on this site." |
| Package glyph in the pill (`shippingbox`, `shippingbox.fill` once saved; `ControlRules.pillPackage`, `PagePackageFace`) | — | right after Site Comments toward the host, before Page Appearance, on a carrier's tracking page whose address holds a code (`PackagePages.code(in:)`: Plain's own carrier templates read back, plus the shapes the carriers redirect to; docs/decisions.md, "Packages from a carrier's page"), loading or loaded, and in the reader over it | Hidden on every other page (a carrier's home page, its tracking page with no code, any other site), on the start screen and a new tab, in private tabs (Packages are the profile's data; More's Save Package is never offered there either), on failed and crashed pages (unless the reader is open), while the field is open and while Hide Items picks; the collapse fades it with Reload, keeping its room. Never under the switcher. Where the pill has room for fewer glyphs than it wants, it yields after Messages and before Site Comments (below) | Owner, 2026-12-19: "On a carrier's website, on the tracking page, add a package icon in the address bar, fitted into the space by the Site Comments button. It leads you to add the package you are tracking in that tab to the saved Packages list." Not saved: outline in the ink, as Site Comments; a tap opens Packages at Add Package with the code and its carrier filled in and the name focused (its prompt "UPS package" is what an empty name saves as), the page kept as the package's source; Save closes the sheet onto the page. Saved: filled in the accent (Coal's ink), the mark the save left; a tap opens that package. Read off the main thread, once per address, from the address alone: no page content (`package.pageRead`). It arrives and leaves by fading in place while Page Appearance after it slides one place on `Motion.content`; unsaved to saved crossfades in place on `Motion.quick` (Reduce Motion: a crossfade). Sized and weighted as Reload. VoiceOver: "Add Package", value the carrier ("UPS"), hint "Saves this page's tracking number to Packages."; saved, "Package Saved", value its name, hint "Opens it in Packages.". More's Save Package offers the same code first, so a yielded glyph's action stays one tap into More. |
| Listen glyph in the pill (`headphones`, `Glyph.listen`, `ControlRules.pillListen`) | — | at the resting pill's leading end, before Site Comments and Page Appearance, on every page of the window while Listen to Page reads (any tab's page, the reader, error pages: the voice goes on over all of them), on a filled disc (`headphones.circle.fill`) in the accent while it speaks (Coal's ink in private tabs), bare in the ink while paused | Hidden while nothing is read, on the start screen and a new tab (the pill is the field's there), while the field is open and while Hide Items picks; the collapse fades it with Reload, keeping its room. Never under the switcher. It never yields to the host: while the voice reads it is the one way to it in the window | A tap opens the controls as a menu: the page's title, then Previous Paragraph, Pause or Play and Next Paragraph in one row (track symbols; the row keeps the menu open, and Pause turns into Play in place), Speed (0.75× to 2×, checked), Stop Listening. It arrives and leaves by fading in place while the glyphs after it slide one place on `Motion.content` (Reduce Motion: a crossfade); playing and paused crossfade their glyph and tint. Sized and weighted as Reload. VoiceOver: "Listen to Page", value "Playing" or "Paused", hint "Shows Pause, Previous and Next Paragraph, and Speed." The lock screen and AirPods have the same controls (docs/decisions.md, "Listen to Page"). |
| Reload in the pill (`arrow.clockwise`, `ControlRules.pillReload`) | — | at the resting pill's trailing end on a loaded page; Stop (`xmark`) in the same place while it loads, the progress bar still along the bottom; its long press is a menu with one item, Reload Without Cache | Hide where pull to refresh is off (failed, crashed and resend pages, the reader), while editing, as the bar collapses (gone by a third of the way: the compact pill and the inner screen's slim band are the host alone), and where the site's name would not fit whole beside it (measured on the name's shortest whole form against the pill's own resting width, with the leading glyphs the page wants: stackoverflow.com on the SE's and the 402 pt phones' pill, never x.com), where Reload and Stop give their room to the name and come back when it fits; the page sheet's address row keeps Reload and Stop, pull to refresh still reloads (owner, 2026-12-08) | Owner (2026-11-28): "easy access to refresh/reload". Pull to refresh's predicate, so the button and the gesture never disagree (principle 3). An error page's Try Again and the crash page's Reload are its one button; in the reader the article is what the page has. Private tabs keep it. The host stays centred: it keeps the glyph's room at both ends. |
| Progress bar | — | while loading only | Hide | ui-reference: controls show only while they apply. |
| Start screen (mark, sentence, Search button) | shown; Search only while the keyboard is down | — | | The empty state: one sentence, one button. With two or more profiles the sentence names the window's profile ("Start with a search or an address in Work."), so a search never starts in the wrong one unnoticed. |
| Default-browser card (on the start screen) | in place of the sentence and Search: "Open links from every app in Plain, with blocking on.", Set as Default Browser, and a close button level with the mark. The later ask (`DefaultBrowserPrompts.laterAsk()` is `.shows`: "Later default-browser asks" below) while the field is closed, on a regular start screen whose sentence names no profile | — | Never on a private start screen, and never in view with the search field's row, which is the same ask while the field is open | The prompts need the default-browser entitlement (`FixedChoices.defaultBrowserPromptsEnabled`, `WebBrowserEntitlement`): on in the TestFlight app since 2026-12-02, off in Plain Dev. Its close button, or its button once Settings opened, ends the ask in every window. A named profile keeps its sentence: it keeps a search out of the wrong profile; the field's row carries the ask there. |
| Start screen shortcuts (under the Search button) | Private Tab always (a new private tab; the empty regular tab stays); "Leave Private" on an empty private tab: an empty regular tab takes its place and the empty private tab goes with no trace, so leaving private leaves no private tab behind and adds none; Reopen Closed Tab with `closed`; Archived Tabs with `archived`. No Messages shortcut since 2026-12-07 (later): the bar's Messages button is on the start screen too, in the same place as on a page, so a second way in under the mark would only repeat it (owner: "that other navigation will be pointless at that point"). Only while the keyboard is down. Import (`square.and.arrow.down`, VoiceOver "Import from Another Browser") last, on a regular start screen while the window's profile keeps nothing yet (no favorites, recent pages or unread reading list, once read); it retires for good once anything is kept or an import ran (docs/research/import.md). | — | | Small, quiet, one tap: the tabs items in plain sight when no switcher shows (owner). Leave Private kept on 2026-11-29: the one-tap way out of private from its start screen; New Private Tab stays in the tabs menu and the private list's "+". |
| Pull to refresh | off | on a loaded or loading page; off on failed and crashed pages (their Reload owns it) and in the reader | Off | Nothing to reload on Start; a second reload control next to Reload is noise. The reloaded page comes back at its top, where the pull started (`Tab.reloadAtTop`). |
| Bar swipe sideways | to neighbours in `list` | to neighbours in `list` | Rubber-band with no neighbour | The same gesture as on a page. An empty neighbour slides in as its start screen (its picture), and leaving an empty tab keeps it. |
| New Tab card past the last tab | when the tab is last in `list` | when the tab is last in `list` | Not offered | New Tab always adds a tab, past an empty one too (until 2026-11-29: from a page only). It commits only while armed (80 pt, `threshold` haptic; a tick if pulled back under 70 pt) and only when the finger lets go: a touch the system cancels springs back. |
| Collapsed pill | n/a | taps, and the push off its edge ("Frameless") | | It sits in the home-indicator zone. |

### New Tab: where it lands, and what closing its field does

Every way in is the same New Tab (`openNewTab`): the Duo's "+" (vertical bar, top bar), the page
sheet's New Tab chip, the tabs menu's New Tab, the sidebar's New Tab, the card past the last tab
and ⌘T. Each adds an empty tab with its field up (principle 7). Closing the field (a swipe down, a
tap on the page, the grabber, Cancel, Escape) only closes the field: the new tab stays on its start
screen, typed in or not (owner, 2026-11-30: "It stays"). Owner, the same day: "if i tap new tab
button in a new tab out of the switcher it acts funny check all scenarios so it works properly
everywhere".

| Where New Tab starts | It lands on | Its field closed with nothing typed | Why |
|---|---|---|---|
| A page (loaded, loading, failed, the reader) | a new empty tab of its kind, field up | the new tab's start screen; the page stays where it was in the list | The owner's rule of 2026-11-30, "It stays". From 2026-11-28 the page came back and the new tab went. |
| An empty tab at rest: opened from its card in the switcher, kept, restored at launch | a new empty tab, field up | the new tab's start screen; both empty tabs stay | New Tab always adds a tab (principle 7). Until 2026-11-30 the new tab went and the first came back, so New Tab three times left one tab: the "acts funny" report. |
| A New Tab whose field is still up (⌘T; the bar's buttons step aside while the field is up) | another new empty tab, field up | its start screen; every New Tab made stays | As above. |
| The switcher: its "+", ⌘T, the empty list's New Tab | a new empty tab of the shown list, field up | its start screen | |
| The first tab of all, Leave Private | a new empty tab, field up | its start screen | |
| The other kind (the "+"'s long press, New Private Tab, New Tab from a private page's menu) | a new empty tab of the other kind | its start screen, in that kind's look | Closing the field never changes the mode (owner, 2026-11-28). |
| A split's focused pane | a new tab of its own, alone in the window; the split stays an entry | its start screen; a tap on the split's entry brings the split back | New Tab from a split is a tab of its own (docs/research/split-tab-entry.md). |
| Duo inner, outer, iPad, iPhone | the same on every screen; the phone has no "+" (the page sheet's chip, the tabs menu, ⌘T) | the same | One path: `openNewTab`; `dismissSearchSheet` only ends the field. |

**Changing mode pours ink over the window** (owner, 2026-12-26; docs/decisions.md, "Private pours in as
ink"): private rises as black ink from the window's foot, and drains out of it on the way back, over
the page, the bars, the sidebar and both panes, and over the switcher when its Private | Tabs changes.
Under the private lock and on every way out of it nothing pours or fades. It ends at once, with no
picture left, when the lock closes or the shield comes up, the app leaves the front, the window changes
size, the switcher opens, or a sheet or a question comes up. With Reduce Motion, Low Power Mode or a hot
phone the change is the crossfade below.

**The crossfade** (owner, 2026-12-07: "the transition when I tap leave
private is too abrupt make it smoother"). Every way into private or out of it outside the switcher
(Leave Private from More, the start screen or the locked screen; New Private Tab; a link opened
in a private tab; the sidebar's switch) turns the whole screen Coal to paper, or back, in one
0.35 s ease in and out (`Motion.modeChangeDuration`, `Motion.modeChange`): the page area
crossfades from its picture (`beginModeChange`, a render-server snapshot, nothing drawn on
the main thread), the chrome's material and the ground ease on the same curve, and the strip's
and the sidebar's rows swap in the same crossfade. The pill turns in `quick` and the search sheet
at once, since the field rises from them; the clock's color turns once, halfway. The field it opens with rises inside it, so
nothing waits. Entering and leaving are the same motion, mirrored. Reduce Motion keeps it (it is
a crossfade; the field's own rise becomes its crossfade). The switcher's picks keep their zoom.
Signpost: `tab.privateModeSwitch` ("in", "out"). Until 2026-12-07 the page swapped at once and
the chrome changed in `quick` (0.15 s): a cut.

### The phone bar (every iPhone but the Duo, upright and on its side)

One row: `[‹] [ pill ] [✉ ⋯]`, with the grabber inside the pill (owner, 2026-11-29: "the
bottom bar is kind of crowded"; option A of docs/research/phone-bar.md). It was two rows, the pill
over Back, Forward, Tabs, "+" and More. Tabs left the row for the grabber on 2026-12-11 (owner:
"needs a redesign to feel more plain ... maybe the tab switcher toggle since you can already go by
swiping up the bar, but that also needs to somehow be designed to be intuitive"; docs/decisions.md,
"The phone bar's grabber"). `ControlRules.usesPhoneBar`; the Duo's vertical bar and top bar are
unchanged.

| Part | Rule | Why |
|---|---|---|
| Back | A round glass capsule at the row's leading end; dim with nothing behind. It never moves. | The most used button keeps its place. On the private (Coal) glass a dimmed glyph is about half as light (`Palette.privateGlyphDimmed`), so a lone dimmed Back still reads as a chevron, not as empty glass. |
| Forward | Joins Back's capsule only while there is somewhere forward (dim in the reader). The capsule grows toward the pill and the pill's leading end gives up 44 pt, in one spring (`Motion.reflow`), Forward fading in where it lands; it leaves the same way. Under Reduce Motion the change is at once. | Its slot was empty on most pages. The exception to principle 5 is explicit and narrow: only the pill's leading end moves. |
| While a finger is on the bar | Forward's place does not change (`ControlRules.forwardHeld`): one that should leave stays, dimmed; one that should arrive waits. The lift applies it. | Nothing changes width under a touch, so a tap or a swipe that started on the pill ends on the pill. |
| Messages, More | One capsule at the trailing end. They never move. | Messages stays one tap away (owner, 2026-12-11: "i also don't want to remove the messages ... i like it down there"); the page sheet too. |
| The grabber (the tabs slot, `ControlRules.barGrabber`) | Inside the pill's glass at its top inner edge, centred on the pill: a 36 by 4 pt capsule 4 pt below the glass's top (`FixedChoices.pillGrabberWidth`, `pillGrabberHeight`, `pillGrabberInset`), the idiom of a sheet's grabber, which sits inside the surface it moves (lead, 2026-12-11, variant B). The bar's own ink at low contrast: the sheet grabber's ink on paper glass, the private glyph's dimmed light on Coal. Always on the bar's material, never over the page; no band, so the page's expanded inset is unchanged. It takes no touch and has no VoiceOver element of its own. Shown where Tabs would show (§3, Tabs slot): on pages and Start, one tab included; hidden with nothing open. It shows at every text size: the host's font stops growing at XXXL, where its line's top is 2.3 pt below the grabber (lead, 2026-12-11: large-text users keep the sign). A guard remains: where a host's line would come within 2 pt of it (`pillGrabberClearance`), it hides, measured from the font, never by device. | The switcher's way in drawn as what it is, a surface that pulls up, with no mark over the page's words and no page given up for it (lead: a grabber over the page read as a strike through the text). |
| More's hold | The tabs menu (the Tabs button's hold), where the grabber stands for Tabs, with no tabs too (owner, 2026-12-22). Its confirmations (Close All, Close Others) point from More. A tap on More is the page sheet, as before. | The tabs menu needs a home with no Tabs button; More had no hold. |
| New Tab | No "+". The page sheet's first tab chip, the tabs menu's first item, the card past the last tab, the switcher's "+", ⌘T. The pill is no longer one: typing over a page's address loads in the same tab (2026-11-30). | The bar's room; two taps (More, New Tab) or one hold (More) is the cost (docs/decisions.md, "Typing loads in the same tab"). |
| The pill | Between the capsules, 44 pt for each button that shows and a 6 pt gap. As the bar collapses the capsules drop and fade while the pill keeps its place and width between them (only its height and text shrink); once they are gone (a third of the way) the pill widens to the row and comes to its centre over the rest, so the small pill shows the host whole ("Not Secure —" in words again, a long host no longer drawn smaller), crossing over from the resting text with their ends together. One continuous motion with the finger, frame by frame: the width only ever grows on the way down and shrinks on the way back, the pill's frame never changes, and no spring of its own runs after the scroll (a spring after the collapse was tried and rejected, 2026-12-10) (`ChromeGeometry.phoneBarPill`; until 2026-12-09 the width changed in a 0.15 s spring once the pill rested, which held the pill still and then made it jump: the bar's stutter on scroll). The pill is never over a capsule in sight. | The reading pill is as wide as it was. |
| A host too long for the pill | Measured, never by device. The whole host shows while it fits, its subdomain dimmed ("developer." quiet, "apple.com" in the ink); a lead word becomes its symbol first ("Not Secure" its triangle, as in every narrow pill). Where the whole host still has no room the pill shows the site alone, the registrable domain ("apple.com", "bbc.co.uk"), never part of a subdomain and never an ellipsis. A site's own name is not cut while anything else can give way: Messages, then the package glyph, then Site Comments, then the Page Appearance glyph give it their room (Site Settings and the page sheet keep the controls; More's Save Package keeps the page's code), and a private page drops the word "Private" (the mark stays). What yields, in order: the subdomain; Reload and Stop (when the site's name would not fit whole beside them, their row above); Messages; the package glyph (packages-from-page: Site Comments is the owner's "always there", and More keeps the package's action); Site Comments; Page Appearance; the word "Private"; then the site is drawn smaller, down to 90% (`FixedChoices.pillHostMinimumScale`); then its head fades at the leading edge, behind the lead, which stays whole (`pillHostFadeWidth`). Never an ellipsis: a fade says the name goes on. The private mark and a lead's symbol never yield. Every leading glyph shows whole or not at all: it yields by a fade in place, never by being clipped or faded in part; only the host's text fades at its head. Hosts with no known site (an IP address, localhost) keep the older thresholds: the glyph and the word give way when fewer than ten characters would be left (`FixedChoices.privatePillKeepsHostCharacters`), and they shrink and fade the same way. A private page that is not secure follows the same fit: "Not Secure —" in words while all of it fits, else its triangle, which stays whole ahead of the host; the label never cuts the word itself. The collapsed bar keeps the form the resting bar chose. | The site says whose page this is; a subdomain is the site owner's (or an attacker's) to write, so it is the first to go and is never shown in part. Private and the security warning are never the ones to go without a mark left behind. |
| Gestures, haptics | The pill's sideways swipe between tabs and past the last one, the swipe up to the switcher from the pill and the capsules, pull to refresh, collapse on scroll, the thresholds' haptics. No haptic on a button tap or on Forward's arrival. The swipe up answers its first points (2026-12-11): from 3 pt of upward travel (`FixedChoices.barPreLiftStart`) the page follows the finger by the swipe's own pose, before the pan's own start (about 10 pt), and the swipe takes it from exactly there. A tap, a hold, a sideways swipe or a scroll ends those first points and the page settles back (`Motion.cardReturn`). Never mid-collapse, under a sheet or under Reduce Motion. The phone bar only; the Duo's outer screen is unchanged. | The first movement teaches (lead). |
| The taught swipe up | Right after the person makes another tab (Open in Background, Open in New Tab, New Tab, a link their tap opens in a new tab; restored, synced and page-opened tabs never count), at one moment (`FixedChoices.switcherHintSettle` after the act is over: the act's menu gone, or a tab brought to the front showing its first page loaded; a New Tab's field, typing and go are part of the act) and only on a quiet screen (`SwitcherHintMoment`: no finger, no scroll or glide, no sheet, menu or keyboard, the bar expanded and still, the page loaded), the page starts toward its card (`FixedChoices.switcherHintProgress`, 0.16 of the way) with the switcher's ground and the cards' edges showing behind it, and settles back as a swipe let go early does: the swipe's own transition with no finger (`SwitcherHint`, `TabSwipe.playHint`). At most `FixedChoices.switcherHintMaxShows` (3) times in all, once per launch, never again once a swipe up has opened the switcher. Skipped when the moment is not quiet, never shown later: the next tab the person opens is the next try. Not under Reduce Motion or VoiceOver; off in UI tests and perf runs unless `-PlainSwitcherHint`. A touch while it plays is the page's: the page is at rest in that frame and the touch lands as if nothing played. | A friend shown the bar "had no idea swiping the bar would open the tab switcher" (owner). Form and motion, never words (lead). What shows behind the page tells where the lift leads; a bare gap taught nothing (lead, 2026-12-11). The named exception to docs/ui-motion.md, principle 2. |
| VoiceOver | Reads the row in order: Back, (Forward), the address, Messages, More. The address carries the tab count after its own value ("…, 3 tabs", the Tabs button's value) and keeps its actions (Previous Tab, Next Tab, New Tab, Show All Tabs). The grabber has no element. | |
| Start | Its own shape: the pill, then Messages and More beside it, the grabber inside the pill where the switcher has something to show (one bar language on a phone; lead, 2026-12-11). | |

### Chrome while reading: expanded, pill, hidden

Scrolling a page moves the bar through three resting states (owner, 2026-11-27: "the URL bar
should disappear and let the user browse at some point"; research and numbers in
docs/research/scroll-chrome.md). `ChromeCollapse` and `ControlRules.chromeMayHide` hold the rules.

| State | On screen | Page inset (`obscuredContentInsets.bottom`) | Gets there | Leaves |
|---|---|---|---|---|
| Expanded | the phone bar's one row: the pill between its capsules (Duo: pill; the system's vertical bar keeps its buttons) | the expanded chrome | the top, a reveal (below) | scrolling down: 1:1 into the pill over 56 pt |
| Pill | the small pill in the home-indicator zone: taps, and the push off its edge ("Frameless") | the pill | scrolling down 56 pt; a release snaps to the nearer state, or follows a clear flick | a tap or scrolling up: 1:1 back out; reading on: hidden |
| Hidden | nothing; the home-indicator strip under the focused pane takes taps | the strip only (the home indicator, at least 16 pt) | 120 pt more reading past the pill (one drag, several, or a coast), or a flick whose coast will carry that far, in one motion | any reveal |

**Reveal** (back to Expanded, whole): an upward drag of 24 pt (or 8 pt at 0.3 pt/ms), an upward
flick; a tap on the bottom edge strip; a status bar tap (it reveals and keeps the place; the next
tap scrolls to the top); the page's end reaching the screen's bottom edge (the bar does not
collapse in the last 56 pt before it, and the page rises with the bar if it rests at the very
end); the top; a new page, another tab, Find, a page's keyboard or alert, the reader; the page
becoming too short; VoiceOver or Switch Control turning on.

**Never Hidden** (the pill is still allowed, as before): Start; a page loading (the pill carries
the progress and the page may not have painted); a failed, crashed or resend page; Editing; Find;
VoiceOver or Switch Control running (the bar stays in reach, as in Chrome, Firefox and Safari); a
page shorter than two screens (the end, where the bar comes back, is already near).

The inset changes once per motion, never per frame (docs/plan.md, engine rule 4): when the bar
comes back (to the pill or expanded from further down) it changes as the motion starts, so a fixed
footer moves up in the frame the bar starts rising and the bar slides in under it; when the bar
goes away it changes as the motion ends, so the footer never sits under a bar still on screen.
The top bar on the Duo's inner screen changes no inset at all (below). Under Reduce Motion, hiding
and revealing are a crossfade.

**Compact height (an iPhone on its side).** The same phone bar as upright (it was the only one-row
bar until 2026-11-29): Back (and Forward while it applies), the pill with the grabber inside it, then Messages and More. Pill and
Hidden are as above: the capsules drop and fade, the pill shrinks
into the home-indicator zone, then sinks away. The start screen keeps its own row (Messages and More beside the
pill); editing lifts the pill above the keyboard, full width, as everywhere.

**Duo inner screen (top bar).** Two of the three states drive the top bar: under it the chrome
never hides, because the slim band is the page's top boundary while reading (owner, 2026-11-27:
"I like that Safari leaves the URL text field there in a smaller version, with just the shrunken
base URL, and that sets a boundary there"; docs/research/safari-duo-top.md).

| State | On screen | Page's top |
|---|---|---|
| Expanded | a glass band across the pages from the top edge to under the row and the tab row (Tab Layout Above, one tab too), with both on it: Back and Forward as bare glyphs, the pill in its glass, Messages, Tabs, New Tab and More as bare glyphs | a fresh page's first line starts under the band (`contentInset.top`, the expanded band's bottom); it scrolls under the glass |
| Pill (reading) | the status items fade out as the collapse begins (the Duo's inner screen, owner 2026-12-01, as Safari; they come back as it ends), and the band's bottom rises to Safari's slim band (45 pt on the device; 54 on iPad, under its status bar), 1:1 with the collapse; the pill's text, as it rests, shrinks with its capsule into that band (never a new wording or a cut); the buttons ride with the pill (its rise and shrink) and are gone when it hands over to the host; the strip rides up on the band's bottom edge and goes under the row band's line, then is hidden | the band's bottom |

- The expanded top area hugs its row (owner, 2026-12-02: "make it way shorter elegant to fit its
  content only"): from the screen's edge to the page it is the row and its 4 pt gap, on the status
  items' row where they keep to a corner (the Duo's inner screen: 74 pt in both orientations,
  Safari 84), under a status bar that spans the width (iPad portrait: 82, Safari 86). Under a
  safe area tall enough to hold the row beside the status items, the row never drops under the
  whole safe area: before the system reports their region (launch, mid-rotation) it is assumed
  at the top-right (`StatusCorner.assumedRegion`), so no frame shows a 132 pt bar.
- The page's obscured top (`obscuredContentInsets.top`) is the band's visible bottom at every
  frame (owner, 2026-12-02): a fixed or sticky header sits just under the bar while it collapses,
  regrows, follows the finger or pushes the page, never under it. Whatever WebKit paints above
  such a header is behind the glass. The scroll range and the viewport insets (CSS units) stay.
- Gets to Pill and back as on every screen: 1:1 with the finger over 56 pt, a release snaps to the
  nearer state or follows a clear flick; any reveal brings Expanded back with one interruptible
  spring. A tap anywhere on the collapsed band is a reveal; a status bar tap brings the bar back
  as the page scrolls to its top (no slim band over a page top); VoiceOver reads the collapsed band as
  the address (a double tap shows the toolbar).
- Hidden is never reached under a top bar. A bar the outer screen left hidden rests at Pill when
  the Duo unfolds.
- With Tab Layout Above the tab row (the strip) starts 10 pt under the status items and the
  band reaches under it (117 pt on the device), one tab too (D7 A,
  `FixedChoices.tabRowShowsWithOneTab`), none with no tabs; with Left or Right the band is the row's (73 pt). The
  row has no surface of its own: its tabs sit on the band (docs/research/tab-model-2026-11-30.md,
  section 1). The strip collapses with the field, on the field's own progress (1:1 with
  the finger, then the snap's spring): it rides up on the band's bottom edge and goes under the
  row band's line (clipped there, never faded: glass does not follow a fade on the device), and
  is hidden once all of it is under. Mid-page a move up of the finger brings the bar back with
  the strip, as Safari's tab bar comes with its toolbar (owner, 2026-12-18): the address follows
  the finger from its first point, the strip joins after 8 pt up in one drag
  (`FixedChoices.stripRevealDragTravel`) and from there the band's bottom moves with the page
  under the finger; a release finishes the way out (or back under, with a collapsing bar), an
  upward flick too. Reading on takes both away again. The page moving on its own (a coast, a page
  that comes back scrolled after Back or a reload, a page's own scroll) never brings the strip
  out mid-page: it stays tucked and comes out with the page's top, 1:1. A tap on the slim band,
  the pointer on it (iPad) or a drag arriving at it brings the bar back with the strip anywhere.
  With Find (the side pane) or the keyboard up, the same.
  Showing another tab keeps the strip as it is on screen. Under Reduce Motion the strip follows
  the bar's resting state inside its crossfade. docs/research/strip-collapse.md.
- Find and the gallery fade the band with the capsules: an empty band never stays at the top.
  Editing keeps it (the field widens in its row on the band).
- Under a full-width status bar (iPad-size windows) the band runs from the top edge to under the
  row; while reading it is the status bar plus a 30 pt host row.

### Frameless: the page alone (docs/research/frameless-plan.md)

The way in is the push of the address off its own edge (§3), or More's **Hide Controls** at any time, once the sheet
has gone (`FramelessRules.mayHide`): on any web page on screen, short or long, loading or not, and whatever the page
put the focus in. It says no only where it would take away what is needed there: on Start and other pages with no web
address, on a failed, crashed or resend page (the ways on are in the bars), with the keyboard up, while Editing, in Find
(which has a bar on that edge), in the reader (its way out is in the bar), under any surface of Plain's over the page,
Post View too, with an open question, a split or a side pane, or with VoiceOver or Switch Control.

| Control | Shows when | Hidden when |
|---|---|---|
| The bars, the status items, the sidebar, the Duo's vertical bar | not frameless | frameless |
| The lesson of the push, with its × | the whole bar and the page have been still for 1 s, on a page that scrolls by more than half a screen and may go frameless, with nothing over it, no other toast and no Dark Pages card; once in a launch, three times in all | after 5 s; at once with the bar touched or going, another page, tab or size, or anything over the page; from 2 s on with a scroll; for this launch with its ×; for good once a push has hidden the controls |
| The hint, with its × | on each way in, as the frame leaves the screen, until it was up for 2 s and the bottom edge then brought the bars back | after that; the ×, the way out, or a scroll once it has had its time |
| A thin load line at the top edge | a page loads while frameless | otherwise |

**The lesson** (`FramelessTip`): the address dips toward its edge twice, and a line beside the bar says "Push the address
bar down to hide controls" ("up" under a top bar). It takes no touch but on its ×: the rest is the page's. Up for less than 2 s
it does not count, and the next still moment has it again, twice more at most in a launch. All windows share the one showing, private
tabs too. The taught swipe up (§4.6 of docs/ui-motion.md) goes first, and the 1 s starts over after it. More's Hide Controls
does not end it: it says nothing about knowing the push. Never with VoiceOver or Switch Control, where nothing hides the
controls; under Reduce Motion the words come alone.

**Back**: one tap on the bottom 44 pt, whatever the page does with touches; Escape on a keyboard does the same, after
it has closed Find. A scroll, a swipe or a long press that begins there is the page's or the system's. Only the person
ends it, and VoiceOver or Switch Control (`FramelessEnd`). A new launch begins with the bars.

**It stays** (`FramelessRules.outcome`) through everything else that leaves a web page on screen: the page's top and end,
a load, a link to another site, a redirect, Back and Forward, a link's new tab, another tab, turning the phone, folding or
unfolding the Duo, an iPad window of another size, Find, a list of the page's to pick from, an alert or a permission
question that names its site, and a sheet over the page (a summary, Downloads, Settings). A new size lands a running
motion at once, takes back a push and gives the hint its time again.

**The bars come for a while** (`FramelessPause`) for what needs them:

- a field of the page: the keyboard is up, a finger has just put the focus there, or the device has a keyboard of its
  own. A focus the page took by itself shows no keyboard and brings nothing;
- a question that needs the address: one with something to type, the certificate warning (only for the tab on screen, with no sheet over it), or one that names no site.
  The address is whole before it shows, whatever had it away, and Find closes;
- the reader;
- no web page: Start, a failed, crashed or resend page, and a tab a page opened that is still empty after 1 s;
- one of Plain's screens in place of the page (the search field, All Tabs, Messages, a post), and a split or side pane.

Once that is over and a page that shows something has been quiet for 0.4 s, on whatever site or tab, the bars go again:
alone, with no paper, nothing felt, and no hint that was read before. A page that is never quiet is looked at every 2 s
after the first 10. At the third time for a field of one page within 30 s they wait until those are over.
They stay when the person used them meanwhile over a page that could be alone, or during a field: a touch on the bar, the
sidebar or the Duo's vertical bar, not on a toast or a card over the page; the pointer on the slim band; in the reader, all but the touch or key that closes it. On
Start, a failed page, in Plain's screens and beside a pane they are the only way on, and using them there says nothing.

## 4. The page sheet (More, and a long press on the pill)

Order is fixed (docs/ui-reference.md, "Page sheet"; docs/decisions.md, "The page sheet,
simplified", 2026-12-09). Columns are states of the tab on screen.

**The sheet's rules** (owner, 2026-12-09: "simplify it without getting rid of features"):

1. One order everywhere: address row, tiles, page chips, page rows, window chips, Leave Private,
   Downloads, places. A block with nothing that applies drops out; nothing moves to another block
   in another state, so the hand learns one sheet.
2. Every item shows only in the state where it applies (the table below); nothing is dimmed for
   being out of place, only at a limit (Back, Forward, a zoom end).
3. At most four tiles, five chips per row (the narrowest phone's measured width). A block left
   with one chip shows it as a full row.
4. What acts on something else lives there: tab items with the tabs (the tabs menu, the switcher,
   the start screen), per-site choices in Site Settings. The sheet keeps only what acts on the
   page on screen, plus the app's places (Settings has no other touch path).
5. No "More" inside More: only Site Settings, Other Windows and, while a page is read, Listen's
   controls open a menu. A new page action
   takes a tile only if it is used more than Find, Reader or Share; otherwise it is a page row
   that shows only where it applies (Listen to Page, above Site Settings).
6. The default sheet on a page fits the SE and the Duo's outer screen at the default text size
   without scrolling.

Layout: the address row first (Back and Forward by the bar's own rules: dimmed at a limit on wide screens, on the phone bar Forward only while it can act; the host, a tap edits the
address, with the window's profile under it once there are two or more ("Work", and "Not
Secure" after it on an http page); Copy Link; Reload, or Stop (`stop.circle`, never an X, which
reads as closing the sheet) while loading); then at most four captioned tiles: Find on Page, Show
Reader, Summarize Page or Translate Page (or Show Original, captioned "Translated"), and Share
last; a tile whose mode is on (Hide Reader, Show Original) shows in the accent; then the page's
chips: Add to Favorites, Read Later (Remove from Reading List once saved), Send in Plain ("Send")
and Site Comments ("Comments"); then the page's rows: Listen to Page on an article (while this
page is read, the same row is its controls), Site Settings (Zoom, Hide Distracting Items, Desktop Site, blocking,
cookie banners, Page Appearance captioned "Appearance" under the site's name, permissions; a
choice closes the sheet, a zoom step keeps it open and redraws it),
Hide Controls, Save PDF to Files; then the window's chips (Open in Other Pane or Swap Panes and Close Pane, Side
Pane, Other Windows) where a wide screen has them; then Leave Private on a private tab;
Downloads; then the places: New Tab first where the bar has no "+" (the phone bar, on a page and on Start, with no tabs too,
`ControlRules.moreNewTab`), History, Reading List, Packages, Favorites and Settings. Where the phone bar's
tabs slot is the grabber, New Tab and Show All Tabs ("All Tabs") make a tabs row of their own above
the places (six chips do not fit one row); New Tab alone with the five places is a row of its own
above them, for the same reason (packages-polish, 2026-12-19). Print and Save as PDF
are in the share sheet (Share), as in Safari and Chrome. Without a page (the start screen) it
holds the rows from the window's chips on.

| Item | Start | Loading | Loaded | Failed / offline | Crashed | Reader open | Notes |
|---|---|---|---|---|---|---|---|
| Reload | — | ≠ Stop, same place | shown | shown | shown | — | Safari puts Reload/Stop in one control. In the reader there is nothing to reload. |
| Find on Page | — | shown | shown | — | — | shown (finds in the article) | Nothing to find on an error. Where the side pane can show (the inner screen), it opens the pane's Find (a list of matches beside the page); with the reader open, the find bar. |
| Show / Hide Reader | — | — | when readerable | — | — | Hide Reader | Safari: "Show Reader (if available)". |
| Summarize Page | — | — | when readerable, in a language the user reads, and the on-device model can run | — | — | shown (summarizes the article), same language rule | A tile with Find and Reader ("Summarize"), before Share; Translate takes that place on a foreign page. Not on a foreign page: the summary would be in the page's language, Translate Page is what helps, and a fourth item in the row would push the menu off the Duo's outer screen. Left out, never dimmed, where the model can't run (ineligible phone, Apple Intelligence off, model not ready, language not supported): it appears by itself once the model is ready. Also left out on a page whose language the model doesn't write in, even one the user reads (2026-12-02): it could only fail there; a language not known yet keeps it. A pinch in on the page at its smallest zoom does the same, on every screen (owner, 2026-12-02), wherever this item shows. A page Reader can't read has no article to summarize. Private tabs: shown; nothing is saved. Opens the summary sheet (§6, Sheets). |
| Listen to Page | — | — | when readerable (Reader's own test: it is the article that is read) | — | — | shown (reads the article) | `ControlRules.listenToPage`. A row (`headphones`), not a tile: the tiles are full, and it is used less than Find or Reader. Reads the article aloud in the page's language (the text's own when the page says nothing or is translated), the pill's glyph showing at once. While this tab's page is read the row is its controls instead: "Listen to Page", subtitled "Playing" or "Paused", a menu with Previous Paragraph, Pause or Play, Next Paragraph, Speed and Stop Listening. Another tab's page shows Listen to Page: a tap there reads this page instead. Not while loading (the article is not all there), on PDFs, error pages or a post frame. Private tabs: shown; the lock screen says "Private Page" only. |
| Hide Controls (row, after Site Settings) | — | — | web page, with nothing in the way (`FramelessRules.mayHide`) | — | — | — | Goes frameless once the sheet has gone. Hidden with a split or side pane, VoiceOver or Switch Control. |
| Save PDF to Files | — | — | on a PDF | — | — | — | |
| Translate Page / Show Original | — | Show Original while translated | Translate Page when the page's language is one the user doesn't read and the device can translate it; Show Original while translated | — | — | Translate Page on a foreign page; Show Original while translated (acts on the article and the page) | Subtitled with the pair ("French to English"), "Translating…" while the first text is on its way. The tab keeps translating its next pages in that language until Show Original. The reader follows the page's translation; its meta-line site name is never translated. One toast the first time ever a foreign page shows, then only the menu. |
| Print, Save as PDF (share sheet) | — | — | shown (http(s) or a PDF; Save as PDF not on a PDF, which has Save PDF to Files) | — | — | shown (prints the article) | In the share sheet as Plain's own actions, wherever Share opens it (page menu, the inner screen's Share button). Nothing finished to print while loading; an error page is Plain's message, not the site's. |
| Add to Home Screen (share sheet) | — | shown | shown | shown (the address tried) | shown | shown (the page) | Wherever Share opens on an http(s) address, never in a private tab. The system's own action (`SFAddToHomeScreenActivityItem`), as in Safari and Chrome: the page's title as the name, the site's icon. Never in a private tab: an icon is a lasting trace of the page. docs/decisions.md, "Add to Home Screen". |
| Hide Distracting Items (Site Settings, under Zoom) | — | — | web page | — | — | — | Safari's page menu item. Once the site has hidden items it is Hidden Items, a submenu ("2 items"): Hide More Items, Show Hidden Items (with the count). Picking: the bar stands aside as for Find and a glass bar takes the bottom: Cancel, "Tap Items to Hide" (then "2 Items Hidden"), Done. Ends as Done when the page leaves the screen (another tab, page, the switcher, the reader, a sheet, the lock); Escape cancels. Remembered per site, app-wide like every per-site choice; private tabs: for the private session only. Clear History and Data forgets them. |
| Full Page (the screenshot editor, not a menu item) | — | — | web page | — | — | shown (the article) | `ControlRules.fullPage`: what finished loading; none on a PDF, the switcher, a sheet or the private lock; the focused pane in a split. |
| Share, Copy Link | — | shown | shown | shown (the address tried) | shown | shown (the page's address) | |
| Zoom (Site Settings' first row: magnifier −, %, magnifier +) | — | shown | shown; − / + dim at the ends; the % always in ink, a tap resets it, nothing at 100 % | — | — | — | Zoom acts on the page, which is hidden under the reader. Remembered per site, so it lives with the site's other remembered choices; a step keeps the menu open and shows the new size (⌘+ ⌘− ⌘0 as before). VoiceOver hears "Zoom, 100%" on the percent. |
| Site Settings (row; a submenu; the header names the site) | — | when one of its items applies | ← same | ← (Desktop Site, Content Blocking, Open Blocked Pages, Pop-ups) | — | — | Zoom, Hide Distracting Items, Desktop Site, Content Blocking, Cookie Banner Blocking, Page Appearance, Pop-ups, then the permissions: the rows below. |
| Desktop Site (checked while on) | — | http(s) | http(s) | http(s) | — | — | A remembered Desktop Site choice can be why a page fails, so the switch back stays (it retries the load). Under the reader it would act out of sight. Site Settings' items are named for the thing they control and checked while it is on; a tap switches it (clarity audit 20). Checked when the page that shows is the desktop site (set when a page commits, corrected for a page from the back-forward cache), so after a fold it reads what the page is, not what the next page will be. A choice is remembered for the site and wins over the fold (§7). |
| Content Blocking (checked while on) | — | http(s) | http(s) | http(s) (blocking can cause the failure) | — | — | Applies by reloading. Private tabs: shown, kept for the private session only (never saved; a site a private tab has not decided follows the regular choice). Off for a site stops ad and tracker blocking; the cookie list follows Cookie Banner Blocking. |
| Open Blocked Pages (Site Settings, under Content Blocking) | — | on a site where the user chose Open Anyway, blocking on | on a site where the user chose Open Anyway, blocking on | as Loaded (the address tried) | — | — (Site Settings is not under the reader) | Checked while the site is remembered; a tap forgets it and reloads, so a blocked page shows its error page again. Absent everywhere else: nothing to undo. Private tabs: the private session's choice (`ContentBlocker.openPageAnyway`; docs/decisions.md, "Open Anyway on a page Plain blocked"). |
| Privacy Report (Site Settings, under Content Blocking) | — | when a tracker was blocked on this page | when a tracker was blocked on this page | — | — | — (Site Settings is not under the reader) | Subtitle "3 trackers blocked". Hidden at 0 and where blocking is off for the site: nothing to report (a page with no trackers is the normal case, not news). Opens the page's report (the trackers by domain); in a regular tab its "Last 30 Days" row opens the 30-day report, which a private tab never shows. Private tabs: the page's count shows, kept in memory only, never stored. The count is honest: only loads Plain's rules blocked for certain (docs/decisions.md, "Privacy Report"). |
| Cookie Banner Blocking (checked while on) | — | http(s) | http(s) | — | — | — | In Site Settings. Applies by reloading. Private tabs: shown, kept for the private session only. Off for a site stops answering its banner and leaves the EasyList Cookie List out (its own compiled list), while ad and tracker blocking stays. |
| Page Appearance (Site Settings, a submenu) | — | as Loaded | On every web page, in any colors of Plain's: the control's menu (Dark, Light, Off; Use for All Sites) | — | — | — | The way in while the pill shows no control (the page as made). Hidden on error pages and under the reader. Private tabs: shown, kept for the private session only, never the default. |
| Pop-ups (Site Settings; checked while allowed, subtitle Allowed or Blocked) | — | as Loaded | While the site is allowed, or once this page load held one back (`PagePopups.showsSiteSetting`); before the permissions | as Loaded (the address tried) | — | — | A site that never tried has no row, as a permission it never asked for. A tap allows or takes it back from the next pop-up on, without a reload. Allowed, the site's own pop-ups open by themselves as its child tabs, at most `FixedChoices.popupsOpenedPerPage` per page load, and never take the screen from a page out of sight (a background tab's wait beside it in the list). Private tabs: read through the regular choice, their own kept for the private session only. Not synced, as no site choice is; Clear History and Data forgets it. |
| Site permissions (Camera, Microphone, Location, Motion) | — | as Loaded | In Site Settings, only the permissions this site asked for, each with its value: Allowed (checked), Not Allowed Here, Off in Settings (iOS has it off for Plain: a tap opens Settings), Restricted (Screen Time: dimmed) | — | — | — | Read when the page commits, so the menu lists them at once. Allowed and Not Allowed switch with a tap; taking one back reloads the page. A site that asked while the feature was off for Plain (WebKit refused it, nobody was asked) still gets its row, Off in Settings, for the session. A site that never asked has no row. Private tabs: their own answers, for the private session only. |
| Add to / Remove from Favorites | — | — | recordable page | — | — | shown (the page's address) | A page that never loaded is not a favorite. |
| Read Later / Remove from Reading List | — | — | recordable page | — (≠ its saved copy opens instead, below) | — | shown (the page's address; on a saved copy: Remove) | Same predicate as Add to Favorites (`ControlRules.readLater`). Saves the article as a reader copy when the readerable check said yes, else the link. Follows Add to Favorites. |
| Saved copy (reader over the error) | — | — | — | when the failed page is in the reading list with a copy and the failure is the network's (offline, host not found, not answering, timed out; not a certificate error) | — | it is the reader | Automatic, no switch (`ControlRules.opensSavedCopy`). Back or Hide Reader shows the error and Try Again. |
| Open in Other Pane (window chip "Other Pane") | — | Duo split possible | Duo split possible | — | — | — | Only where width and height are both regular (plan, section 6). Not while the side pane is open (it holds the second pane's place). A split pairs one mode and one profile (D9): never offered for a tab of another profile, a drop of one on a pane is not taken, and it never moves the window to another profile (F14). With no other tab to keep the first pane, it keeps an empty tab (a split's empty pane is a tab, never nil). |
| Swap Panes, Close Pane (window chips) | while a split shows | ← same | ← | ← | ← | ← | Not while the side pane covers the second pane. |
| Show / Hide Side Pane (window chip "Side Pane", in the accent while open) | where the side pane can show | ← same | ← | ← | ← | ← | The top bar's screens only (the Duo's inner screen, both size classes regular). Hide while it is open. Start screen too: History is useful there. |
| Other Windows (window chip "Windows", a submenu) | another window exists | ← same | ← | ← | ← | ← | One item per other window (its page, or "Private Tab" for a private one, "N tabs"); a tap brings it forward. New Window is not in it. |
| Leave Private (a row above Downloads) | — on a regular tab; on every private tab, a page too (owner D2 = B, 2026-11-30) | ← same | ← | ← | ← | ← | An empty regular tab shows with its field (the regular fallback when it is the tab seen last), an empty private tab left goes with no trace, a private page stays in its list. The way out where the strip and the sidebar have none. A row, not a chip: the places keep one row on the SE. |
| New Private Tab, Reopen Closed Tab, Archived Tabs | not in the sheet (2026-12-09) | — | — | — | — | — | With the tabs they act on: the tabs menu (long press on Tabs), the switcher (its Private side and "+", its More menu: Reopen Closed Tab, Archived Tabs; its archive notice), the start screen's shortcuts (Private Tab, Reopen Tab, Archive: the visible way when nothing is open and the Tabs slot hides), the close toast's Reopen, ⌘⇧N, ⌘⇧T. One more tap than before from a page (Tabs, then the switcher's item), or one long press. Until 2026-12-09 they were the sheet's tab chips ("one visible tap away", owner 2026-11-26); the switcher keeps them visible, so the long press is still never the only way. |
| New Tab (chip, first of the tabs row) | the phone bar, with no tabs too (owner, 2026-12-22; `ControlRules.moreNewTab`) | ← same | ← | ← | ← | ← | Opens a tab of the kind on screen. Not where the bar has its own "+". |
| Show All Tabs (chip "All Tabs", beside New Tab) | the phone bar: where the switcher has something to show | ← same | ← | ← | ← | ← | `ControlRules.moreShowAllTabs`: the grabber's predicate, the swipe up's (principle 3). The phone bar's guaranteed way to the switcher that is neither a gesture nor the grabber's short band (lead, 2026-12-11). The tabs menu's words. Not where the bar has a Tabs button (the Duo, the top bar). |
| Downloads | while the Downloads list has a row (running, or finished this launch or an earlier one while its file exists) | ← same | ← | ← | ← | ← | Subtitle "1 in progress" while one runs. Clear List empties it and the row goes. |
| Reading List | shown | shown | shown | shown | shown | shown | After History in the places' chip row (History, Reading List, Packages, Favorites, Settings). Always there, like History: its empty state says how to fill it. Dims while the database opens. |
| History, Favorites, Settings | shown | shown | shown | shown | shown | shown | Dim only in the first moments while the database opens. History opens in the side pane where the pane can show, a sheet elsewhere. |
| Packages | shown | shown | shown | shown | shown | shown | After Reading List, always, saved packages or none (owner, 2026-12-19: "should show regardless"). Empty, it says where packages come from and offers Add Package; with packages, "+" in its header adds one by hand. Dims while the database opens. |

## 5. The tabs menu (long press on the tabs slot)

| Item | Rule | Why |
|---|---|---|
| New Tab | Always | It adds a tab, on an empty tab too (principle 7). Hidden on an empty tab until 2026-11-29, when it reused it. |
| New Private Tab | Always | Same. |
| Previous Tab / Next Tab | Shown when `list` has 2 or more tabs; each dims at its end | A pair, so it keeps its shape. Subtitles name the swipe. |
| Show All Tabs | `others ≥ 1`, or any tab on screen, an empty one too, except a fallback alone in its list (`galleryHasCards`; with the sidebar on screen: `others ≥ 1`, which it always is there) | Same predicate as the swipe up. |
| Reopen Closed Tab | `closed` in the window's profile, on a regular tab (none in private: `offersTabUndo`) | The way back after a close, outside the gallery too. Another profile's close never comes back here: not by the menu, the toast, ⌘Z or shake; it waits in that profile's Reopen Closed Tab. In the switcher, a Reopen in another profile's list brings the card back to that list without changing the window's profile; opening it is the pick (owner, 2026-12-01). |
| Archived Tabs | `archived` | Today the archive is reachable only from the gallery, so with no open tabs it cannot be reached. |
| New Window | where a new window can open (both size classes regular and the app may have several scenes: the Duo's inner screen) | The system has no New Window button on iPhone; the outer screen takes no new windows. |
| The other windows (one item each: the page it shows, its tab count) | another window exists (connected or in the app switcher) | iPhone has no window list (iPad's Show All Windows); a tap brings that window forward. |
| On Other Devices (one submenu per device: its name, "N tabs", its symbol; inside, its tabs, most recent first) | iCloud sync runs and another device sent open tabs of the window's profile in the last 14 days (`FixedChoices.otherDeviceLifetime`); never in private mode | Where the window's other tabs already are (as the other windows), so it needs no place of its own; a tap opens the page here in a new tab of the window's profile. The section's title, "On Other Devices", is the menu's only header. Also in the switcher's More menu, for the window's own regular list only (another profile's list or the private one: none). Read when the menu opens, off the main thread. |
| Close Tab | any tab on screen, an empty one too, except a fallback alone in its list (`standsForNoTab`) | An empty tab is a tab (principle 7); its close offers no Reopen. |
| Close N Other Tabs / Close N Other Private Tabs | The tab's own list (its mode; regular: its profile) has a tab it would close: besides the tab, its split partner and pinned tabs stay (`closableOthers` ≥ 1) | Safari's and Chrome's tab menus have it (tab model F16, 2026-12-01). The rest of that list goes as one batch, never the other mode, another profile or another window. It asks first when it closes more than one ("Close 7 Other Tabs", `CloseOthersWording`, Close All's style); one goes at once. Regular: one Reopen toast ("Tabs closed · Reopen 7 Tabs") and one ⌘Z for the batch; private: nothing comes back. Between Close Tab and Close All. ⌥⌘W, as in Safari. |
| Close All N Private Tabs | A private tab on screen and 2 or more private tabs in `list` | Every private tab of the window goes and the private session ends, in one step, where Safari and Chrome keep Close All. It asks first, the same question as regular ("Close All 3 Private Tabs", owner D8 = A, 2026-11-30; until then private did not ask here). The window stays private, on a fresh private start screen with no tabs, at rest (D3 = A, D10 = A; until then the screen went to the regular tab seen last; until 2026-12-07 the field opened on it). With one, Close Tab does the same. |
| Close All N Tabs | A regular tab on screen and 2 or more tabs of `list` it would close (pinned tabs stay) | Safari's tabs button has it. It asks first (a confirmation names the count), then the Reopen toast and the system's undo bring the batch back. Only the window's profile's regular tabs; private tabs and other profiles are untouched (owner, 2026-11-30). With one, Close Tab does it. |

## 6. Other surfaces

### Side pane (the inner screen)

| Control | Rule | Why |
|---|---|---|
| The pane | Only where the top bar is (both size classes regular, page ≥ 640 pt). Folding to the outer screen hides it; unfolding brings it back. Open on Messages, it is Messages open (principle 9): folded, Messages fills the outer screen instead, with the same conversation, and closing it there closes the side request (2026-12-09). | Beside a phone-width page it would leave no page. |
| The pane while the tab switcher shows | Put away, not closed, at every width: beside the page it leaves past its edge as the cards arrive and comes back as they leave, with its section, width, chat, typed text and scroll place; at Full Width the switcher covers it. Nothing in it takes a touch, the keyboard or VoiceOver meanwhile, a chat in it marks nothing read, and its keyboard goes down. Its ways in (the edge swipe, Control-Command-S, -] and -[, the handle) do nothing. Messages asked for from outside (a notification, a link) leaves the switcher first, then shows. What closes the pane by its own rule still does (a fold with Messages in it closes Messages), and it comes back only where it fits. `BrowserViewController+SidePaneAway` | Owner, 2026-12-22: "side pane shouldnt be open when tab switcher is on too". The switcher is a whole-window place. |
| Reader / Find / History / Messages picker | Always, in the pane's header: a capsule track of glyphs, the selected one in a pill with its word beside its glyph (`SidePanePicker`, 2026-12-07). The word shows only where it fits whole beside the others' 44 pt glyphs; otherwise the pill wraps the glyph alone (the pane at its narrowest, 250 pt, shares 157 pt between four glyphs, about 37 pt each, never narrower than the glyph). Never squeezed. A change slides and resizes the pill on one spring (`Motion.selection`), the old word fades in 0.06 s, the new one fades in (0.18 s) once the pill is most of the way there (0.1 s in), the content crossfades in 0.2 s; Reduce Motion: a crossfade. Messages' segment wears the red dot while something is unread and it is not the section on screen; VoiceOver hears "Messages, 3 unread". Messages' segment is there wherever the app offers Messages, from the first frame, also in a pane restored open at a cold launch before Messages' service exists (TestFlight 2612070846) | The pane's places, one tap apart; the word says where you are without a guess. Owner, 2026-12-07: the system's segmented control squeezed "History" into the glyph's slot and drew its pill around the glyph alone. |
| The header's place (picker, Full Width, ×) | One row, never split. On the top bar's row, level with the address bar, wherever nothing is over the column. Where the status items sit over the column's trailing end (the Duo's inner screen), on their row too, ending `sidePaneStatusItemsGap` (16 pt) before them, when the room beside them holds the picker's glyphs at full size and both buttons (`SidePaneController.headerRoom`, 274 pt with four sections: landscape Half and wider); else, whole, under the items (landscape Narrow, upright). Under the bar's row where the bar spans the column (the whole width). Decided for the resting column: it never changes rows while the pane slides in or out. While the divider moves it leaves the status line as soon as it no longer fits (`Motion.quick`) and comes up to it only at the rest. `SidePaneHeaderPlacement` | Owner, 2026-12-09, inner landscape at Half: "the side pane top bar wastes too much space; it should be on the same line as the address bar". A row of paper beside the clock gave the pane's content 48 pt less. Split (the buttons beside the clock, the picker under them) gave no height back and the buttons read as the system's (design review). |
| The status items over the pane | The pane's paper is their ground; their style is the system's (dark on Paper in light mode), also over a private start screen's tab (`holdsStatusItems`) | The light style asked for by the dark private start screen vanished on the pane's light paper. |
| Close (×) | Always | The pane closes from itself too, not only from More. |
| Reader | The focused page's article. Its segment is dimmed while it cannot work for the page (the check says no article, or no page is open); the pane never shows it then: Find (on a page) or History stands in (`sidePaneReaderStandIn`), whichever way the pane opens or the page changes, and Reader comes back by itself once the page's check finds an article (the choice of Reader is kept, never the stand-in). Picked while the page loads, or left on as the page changes, it says so in one sentence ("This page has no article to read.", "Open a page to read it here.") | Every control earns its place: a tool that cannot work says so by its state, never by an empty screen (lead's design read, 2026-12-16). |
| Find | Field, count ("12 matches"), list; "Type to find on this page." before typing; "No matches" | Return goes to the next match. Marks come off when the pane closes or the section changes. |
| History | The History screen without Done | The pane has its own close. |
| Edge swipe from the trailing edge | Opens it where it can show, it is closed, and the page has nothing forward (`canGoForward` false); with a page forward the edge is WebKit's swipe forward. While a Right sidebar is hidden and the page has nothing forward, the trailing edge shows the sidebar instead ("The sidebar" below) | Each edge is the page's history first, Plain's extra only where history has nothing, as Back's edge and the opener swipe (§8). A Safari user's swipe forward works on the inner screen too (docs/research/gestures.md). More's Show Side Pane is always there. |
| Swipe toward the edge on the pane | Closes it | Same direction as it came in. Not from the divider's strip, which is the divider's, and not on a list's row, whose swipe that way shows its leading actions (Messages' rows; final batch, 2026-12-06). Over a row, the pane closes from its seam: the divider's strip runs the pane's whole height, rows included, and a drag from it toward the edge closes the pane, as an iPadOS column's divider does (ui-polish-2, 2026-12-06). |
| The divider's handle (a short capsule on the seam) | While the pane is open beside the page or over it, and not partly folded (the fold is the divider), not while it opens or closes | The seam is the place to resize; its 44 pt strip takes sideways drags only. |
| Drag the divider | Same as the handle; not while the search sheet, a sheet, the gallery or a fold or rotation is running | Rests at Narrow, Half, Two Thirds (those that leave the page 375 pt); past the lines it closes the pane or hands it the whole width. |
| Expand button (Full Width / Show Page) in the pane's header | Same as the handle | The visible way to the whole width and back: a gesture is never the only way. |
| The handle's menu (long press): the rests, Full Width, Hide Side Pane | Same as the handle; the rests that fit this width only; in a split, "Beside the Page" | The drag's menu equivalent, on the thing it acts on. |
| Double tap on the handle | Same as the handle | Back to Narrow; at Narrow it bumps with "nothing there". |
| Control-Command-S / -] / -[ | The pane can show (S); it is open and the divider can move (] and [) | Show or hide it, one rest wider or narrower; the whole width after the widest; stepping never closes it. |
| The page with the pane over the whole width | Kept at its frame, drawn under the opaque pane and hidden from VoiceOver; the top bar spans the pane | Coming back relayouts nothing. A page the user asks for (an address or a suggestion, a tab picked in the sidebar, strip, switcher or by a key, New Tab, a mode switch, Leave Private, Reopen Closed, an archived tab, a bar swipe, Browse for Me's sources and Search Instead) comes into view: the pane steps back to its width (`showPicked`, `givePageItsRoom(.requestedTab)`; owner, 2026-12-10, "Show the page"). A tab that changes by itself stays under it. The switcher opens over it and comes back to it; Back, Forward, the pill and More's page items bring the page forward first ("A page covered by Messages", design lead 2026-12-18). |


### Search field (Editing mode)

| Control | Rule | Why |
|---|---|---|
| Button bar | Hidden (faded out) | The keyboard and the field take the bottom. |
| Bar gestures | Off | The field owns the touches. |
| Favorites under the field | Field empty, or still showing the page's own address untouched, and at least one favorite; sits first in the scrolling list above the rows (owner, 2026-12-13, second note), fading in and out in place like a suggestion row while keeping horizontal scroll for sideways drags | With none, the strip takes no space and says nothing; Favorites is in the page sheet. |
| Rows before typing (top down under the field, nearest first) | Open Copied Link (a web address on the pasteboard, offered once, within 10 minutes, never the page on screen); Set as Default Browser while a later ask shows ("Later default-browser asks" below); unread Reading List pages (up to 2, `FixedChoices.focusReadingList`; private tabs too); up to 4 recently visited pages (regular tabs; never the page on screen, a favorite, a reading list row or a closed tab's page); up to 2 recently closed tabs (regular tabs); one sentence, "Pages you visit and your favorites show up here.", while nothing is kept yet (no recent, closed or unread pages, no favorites, no copied link), on the start screen too (`focusItems()`) | Never an empty field (owner, 2026-11-27: "it just looks empty"). Everything is already in memory, so it shows in the frame the keyboard starts. Private tabs show no history: only a copied link, unread Reading List pages (saved on purpose, as favorites are), favorites, and, with none of those, the sentence "Private tab: Plain keeps no history of the pages you visit here." No row stands for the page on screen: its address is in the field (owner, 2026-11-27: the page's row "looks like a suggestion"). |
| The sheet | The pill grows into a paper card over the dimmed page: its top at 18.7% of the height (right under the safe area on a screen under 560 pt tall), the field 16 pt under its top, the rows top down under the field, the card to the bottom edge behind the keyboard. Under a top bar the field stays in the bar and the card grows down from it. The rows scroll above the keyboard (the keyboard stays); the sheet closes from a pull at the top (owner, 2026-12-13). | Arc Search's sheet, measured (docs/research/arc-address-expand.md); the page stays sharp above it as the place to go back to (owner, 2026-11-27: the field at the top when expanded). Every suggestion stays reachable above the keyboard by scrolling (owner, 2026-12-13). |
| The field's options (trailing end of the field) | Empty field: the microphone (dictation on the phone; only where on-device speech recognition runs; where iOS said no, Plain asks again as the field closes and as it comes back to the front, and a yes in an open, empty field fades it in once the field is at rest) and Browse for Me (binoculars; only where the model runs). Typed in: Clear. The page's own address, untouched: Copy (`link`; a check mark and the success haptic answer it). Dictating: both options keep their places; the microphone is filled, on a disc, until it stops, and Browse for Me still arms and disarms without ending it (owner, 2026-12-22). It stops by itself after 30 s with no new word, before or after speech (never a search by itself, and the words stay). Nothing heard at all for 8 s: it swells once, with a light haptic. When it ends its disc shrinks back into the glyph, with a soft haptic where nobody asked for the end; VoiceOver hears "Dictation stopped". A tap on it, Return, a row, typing, the field closing, a lock, leaving Plain or a call ends it at once. Browse for Me started while it listens (the row, or Return when armed) ends it on that tap: the words in the field are the question. The first tap brings iOS's questions; an Allow listens at once, in the field opened again, empty, if it closed under them. Replaced or cleared, the address gives way to these rules at once. | Arc Search's field: options while empty, × once typed; Arc's page sheet keeps Copy inside the address. Each shows only where it can act. |
| Browse for Me armed | A tap on the field's binoculars arms it: the button fills on a Lagoon disc, the pair of the listening microphone's, and stays while typing or dictating, the placeholder reads "Ask Browse for Me", and Return browses for a text that would search (an address still opens). A second tap, or closing the field, takes it back. | In an empty field there is nothing to browse for yet; armed, Return does it. What Return will do is always in sight. |
| The way out | The handle at the sheet's top (a tap closes; it marks the swipe), a swipe down on the field or on the sheet from the top of the rows (follows the finger; collapses past 28% or on a flick, else springs back; while scrolled down, dragging down scrolls the rows instead), a tap on the dimmed page. Under a top bar: Cancel sits beside the field; the open field leaves room for it, so Cancel is always there (ship-gaps-2, 2026-12-16: the launch search beside the side pane had none). Escape and Command-period end it too. A tap on the dimmed page closes it too. Where the side pane shows beside the sheet (the Duo's inner screen, an iPad), a tap on the pane closes the sheet and reaches the pane in the same tap (its field takes the keyboard, a control acts) (2026-12-14). | Arc shows none and the owner could not find Plain's (2026-11-27). One visible, quiet affordance per layout, plus the gestures it names. |
| Suggestions | While typing; favorites and Browse for Me sit first in the list and scroll vertically with the rows above the keyboard (the keyboard stays); a recent row that is also a suggestion keeps its row; scroll resets to the top only when the first suggestion's identity changes (without animation) | Every suggestion stays reachable when the keyboard leaves room for only a few rows (owner, 2026-12-13), and favorites and Browse for Me move and fade with the list (second note). |
| Inline completion (in the field, after the caret) | Right after a character typed at the end, the rest of the top row's address drawn selected after it: a site's root while the text is a host, a page once it reaches a path; that row moves nearest the field. Never after a paste, dictation or a deletion, never while an input method composes, never into a query string or a search, never from a private field's tabs. Return opens it; Right Arrow, End or Tab make it text; Backspace, Escape or a moved caret take it away. | Safari, Chrome, Firefox: what Return does is in the field and in the row under it (docs/decisions.md, "Inline completion in the address field"). |
| Switch to Tab (rows while typing, nearest the field) | Open tabs whose title or address matches the text, by history's matching rules: up to 2 (`FixedChoices.maxTabSuggestions`), exact address first, then addresses that start with the text, then words, each by most recently used. A regular field: the window's profile's regular tabs, in every window of that profile ("Switch to Window" for another window's, which a tap brings forward); a private field: this window's private tabs only. Never another profile's, never an empty tab, never a tab on screen in this window. They take page rows' places (four in all) and a page row with a tab's address goes. A tap shows the tab as a strip tap would; Return still loads what was typed (or its inline completion, in this tab). Not before typing. | Safari's "Switch to Tab", Chrome's and Firefox's: every browser offers open tabs while typing, so a second copy is a choice, not an accident. Profiles keep their pages apart, and the window's profile changes only by a pick in the switcher. docs/decisions.md, "Find an open tab". |
| Start screen behind | Shown on Start, dimmed, above the sheet | The same sheet everywhere; the start screen is the place a tap outside goes back to. |
| Start screen while typing | With a query, or rows of the field's own, the mark, sentence and shortcuts recede (fade, shrink to 94 %, drift up, with the snappy 0.3 spring; Reduce Motion: a crossfade); cleared, or the field closed, they come back | Suggestion rows never draw over the mark (owner, 2026-11-26). The rows sit on the paper token themselves, so they read even mid-transition, in light and dark. |
| A tap on the pill over a page | The field opens with the page's full address, all selected, Copy inside it; the selection's highlight shows once the sheet is at rest. VoiceOver reads the address as the field's value, hint "Type to search or go to another address; edit to change this one". Return on it untouched loads it again in the same tab. | One field: the address is where the user looks for it (owner, 2026-11-27; Safari, Arc's page sheet). |
| Replace the address (the first change covers the whole text: typing over the selection, a paste over it, dictation into it; or the field cleared) | A new query: a submitted search or address loads in the same tab, and Back returns to the page; dismissing changes nothing. A row or a favorite picked from the field loads in the same tab too. On every layout, regular and private. | Safari and Chrome (owner, 2026-11-30: "Same tab"). Until then it opened a new tab whose Back returned (Arc Search); tabs piled up from ordinary navigation (docs/research/tab-model-2026-11-30.md, F4). |
| Edit the address (the caret put in the address first, then part of it changed) | Return loads in the same tab. | Changing this page. The intent (`AddressFieldIntent`) now decides only Copy and the hint. |
| The page sheet's host | The field shows the address with the caret at its end, Copy inside it while untouched; what is typed edits this page (same tab); cleared, it is a new query | The door named Edit edits. |
| New tab, start screen, fresh search after time away | The field opens empty, as before; what is submitted loads in place (a fresh search over a page: a new tab, the one exception to typing in place) | There is no page address to show. |
| On the search engine's results page | The pill shows the query; a tap brings it back selected and a new query replaces the results in the same tab | Safari: refining a search is not going somewhere new. |
| Remote suggestions | Off in private tabs | FixedChoices. |
| Browse for Me (first item in the list while typing) | Shown at the top of the scrolling list while the text would search (`AddressBarInput.search`) and the on-device model can run, and scrolls with the suggestions (owner, 2026-12-13, second note). The row has a place only while it shows: when it goes (for example the text turns into an address) it fades out where it stood and the list closes up like a regular row leaving, and when it appears its place opens the same way (owner, 2026-12-13, third note). Before typing there is no place: the focused field's own rows (the page, a copied link, reading list, recents) sit right on the field (under favorites when present). On a keystroke the header change waits for the new list so both change in one crossfade; a change no list follows (the on-device model coming or going) applies at once. | Arc Search's button beside Go. Keeping a reserved empty place when the row left read as a blank top row above the suggestions, so the row comes and goes like any other suggestion row (owner, 2026-12-13, third note). Without the model it is not there and nothing says why (§4, Summarize Page). Private tabs: shown; it leaves nothing behind. |
| The handle, a tap on the dimmed page, or a swipe down on the sheet | Closes the field. On a fresh launch with no tab this shows the start screen, never a blank page; over a last tab it shows the tab. Where the side pane shows beside the sheet (the Duo's inner screen, an iPad), a tap on the pane closes the sheet and reaches the pane in the same tap (its field takes the keyboard, a control acts) (2026-12-14). | Arc Search's swipe down back to the tab. |
| Fresh search over a page | The page shows sharp and dimmed above the sheet; the field starts empty with favorites; a submitted search opens a new tab, so the page stays as it was. Lasts until the field closes. | The tab is visibly still there, one swipe away (owner, 2026-11-27). |

### Later default-browser asks (2026-12-21; a reminder since 2026-12-26)

One ask that comes back while Plain is not the default (docs/decisions.md, "The default-browser reminder
really shows"). Never in a private tab. Off in Plain Dev.

| | Rule |
|---|---|
| Starts | The calendar day after the intro ended, or after an update intro showed its default page; then 14 calendar days after the first ask ended, then 30 after each later one |
| Row in the empty field (`focus.defaultBrowser`), under Open Copied Link | Over an empty regular tab, in every profile; and in the fresh search Plain opens by itself after hours away, over the last page. Never in the field a person opens from a page |
| Start screen's card | While the field is closed, where the sentence names no profile |
| Ends | Its close button; its trip, once iOS Settings opened; or 3 different days in sight, with the third day |

| In the open field | Rule |
|---|---|
| The row arrives | Only with the sheet's first frame (at launch: while the splash still covers it). A later answer, link or day waits for the next opening: nothing arrives under a finger |
| Something typed (a space too), pasted or dictated | The row is gone, and stays gone in that opening |
| The accessibility text sizes | The row's title alone: with its sentence it would fill the sheet (under favorites and Open Copied Link the largest sizes still scroll to its close button) |
| Its close button | Ends the ask in every window. The field and the keyboard stay; the rows under it move up |
| A tap | Opens iOS Settings; the row waits. Settings did not open: nothing changed. Back as the default: "Plain is your default", with a check, until the field is used or closed. Back without it, or no answer: the row leaves, with no words |
| Plain is the default | No ask: the system said so, or another app's web link opened in Plain. After 5 days with no such link the system is asked again (30 once it said "still the default"); it refuses, or its four answers a year are spent: the ask shows |
| Nothing known yet, or a trip to Settings the system refused to answer | No ask for 5 days, then it shows |

### Launch and return

What Plain opens to (`BrowserCore/LaunchRules.swift`; research in docs/research/launch.md). "Away"
is the time since the app last left the foreground; "long" is `FixedChoices.freshSearchAfter`
(4 hours, Chrome's and Firefox's line).

| Situation | Opens to | Why |
|---|---|---|
| Cold launch, no tab (first run, all closed) | Search, keyboard up, start screen behind: the window's fallback, an empty tab made once the saved tabs are in (a lone empty tab restored counts as one) | Nothing to go back to. A window always shows a tab (principle 1 of the tab model, 2026-12-01). |
| Cold launch, a last tab, away < 4 h | **The last tab**: its saved picture at full size on the first frame, the bar resting with the tab's address and buttons, no keyboard. The live page restores under the picture, which fades once the page has painted (or its load failed: the error page shows); never to a blank page (fix-relaunch-white, 2026-12-16). Past 3 s it eases back to about half strength over the paper while the bar shows the load; a running load has no limit. While it holds it takes touches and does nothing with them (no tap or drag reaches the unpainted page; VoiceOver hears "Loading"); anything that navigates (the address, Back, Forward, a pull, another tab) lets it go, and so does a touch on it once the load has begun (the page is the person's from their next touch), and a load that ended 1.5 s ago with no paint seen (the page is what there is). Never held for good: a picture that waited on a paint the probe missed froze the page under it, buttons still working (owner, 2026-12-17). Stop before the page painted keeps it, eased, with Reload in the bar. A load that never begins is started once after 2 s; if it still does not begin in 10 s, the error page with Reload. A post opened from Messages or a proof holds its card's picture by the same rules. | Safari, Chrome and Firefox reopen the page being read; the first frame never looks empty. |
| Cold launch, a last tab, away ≥ 4 h | **Fresh search over the last tab**: keyboard up, empty field, the tab's picture behind a paper veil. Swipe down or tap outside: the tab, as it was. | Arc Search's sheet over the tab; Chrome's new tab after 4 hours. |
| Cold launch, a link from another app | The link's page | A link always wins. |
| Cold launch, the last screen was private, a split, the reader or the start screen | Search, keyboard up; the restored tab shows through the frost behind it (an empty last tab is that tab: its start screen). After private, that is the regular tab seen last (else the fallback), never a start screen over restored tabs (2026-12-01; before, the private tab's pane came back empty). | No picture is kept of private pages; a split or the reader restores differently from its picture. |
| After private browsing, any launch | Out of private: the regular tab (or the start screen) comes back with the regular chrome. The private tabs with a page come back too, locked, in the switcher's Private side (each one's address, title and history, and a private split as a split; sites signed out) | Owner, 2026-12-03: "privat tabs should be maintained and only accessed through the auth". docs/decisions.md, "Private tabs come back, locked". |
| Return from the background, away < 4 h | Exactly where the user left off | |
| Any launch or return, after iOS ended Plain or WebKit's processes in the background | **Still signed in**: every site's data comes back, the session cookies (no expiry, which most sign-ins use) too. Pages wait for the saved session cookies before they load (a few ms, at most `EngineChoices.sessionCookiesWait`); the screen never waits. A page whose process was ended reloads in place, history and scroll kept. Private tabs come back signed out. | Owner, 2026-12-07: signed out of App Store Connect after a while in the background. Safari loses session cookies when it is ended; Plain keeps them, as desktop browsers' "continue where you left off" does. docs/decisions.md, "Logins survive the app being ended". |
| Return, away ≥ 4 h, a page on screen | Fresh search over the page | As cold launch. |
| Return, away ≥ 4 h, the start screen | Search, keyboard up | |
| Return, away ≥ 4 h, but the gallery, a sheet or the field is open, or the page plays media, is fullscreen or downloads | Exactly where the user left off | The user is in the middle of something (Chrome leaves its tab grid alone too). |
| Return to locked private tabs | The locked screen (below), never a fresh search over it | Nothing opens over private tabs until they are unlocked. |
| Cold launch from any path (a link, a widget, a shortcut, Handoff, scene restoration, the Duo folding during launch) | Regular, never private; the kept private tabs wait locked behind the switcher's Private side. The one stated exception is the New Private Tab shortcut (App Intent), which asks for a new empty private tab: it opens behind the lock with the kept ones (owner, 2026-12-02: "Keep it") | Owner, 2026-12-02: "a cold start never starts in private tabs ever". |

### Private lock

Locked private browsing, Safari's since iOS 17, with no setting (docs/research/private-lock.md;
`PrivateLock`, `PrivateShield`, `BrowserCore/PrivateLockRules.swift`). "Shows private" is the
mode on screen (a private tab or a private split, under the switcher too: it shows again as the
switcher leaves), or the switcher's private list over a regular screen. The shield is a window
of its own above the browser's, its alerts and sheets, and takes the keyboard's shortcuts while
locked.

| Situation | What shows | Why |
|---|---|---|
| The app stops being active (the app switcher, Control Center, a call, the unlock sheet itself) and the window shows private | The cover, at once: the private Coal with the private mark, over everything in the window (sheets, the switcher); the locked screen when already locked. Regular windows show as they are. | The system's snapshot never shows a private page (`FixedChoices.privateCoverInSwitcher`). |
| Active again, not locked | The cover fades out (`Motion.privateUncover`, 0.25 s) | Nothing moves: the page is where it was. |
| The lock closes | The app went to the background (the device locking too), or no window shows private any more once the change has settled (a regular tab picked, Leave Private, a regular New Tab, a window going to the background while another stays in front), while a private tab has a page and the device has a passcode; and at launch over the private tabs that came back. Closing a private tab while others remain never locks: the window stays in private (2026-12-03). Empty private tabs never lock; without a passcode nothing locks. While a private tab plays audio or video the user hears (not muted; picture in picture, AirPlay), leaving does not lock (Safari); a muted video playing by itself does not count (2026-12-03). Once nothing plays, the next return (before its first frame) or leave locks. The cover still goes up. | Safari: "when Safari isn't running in the foreground, when you switch away from Private Browsing, and when the device locks". |
| A window shows private while locked | The locked screen, "Buttons low" (owner, 2026-12-03): the mark in a soft disc of Coal's ink, "Private Browsing is Locked" and "3 tabs hidden" in the upper middle; a wide Unlock with Face ID (Touch ID, Optic ID; "Unlock" with only a passcode) and Leave Private low, over the glow. One centered column, 360 pt at most. The field and keyboard close and cannot open under it. It fades in where a window comes to private while locked (`Motion.privateUncover`). | Safari's locked screen, fuller (owner: "too empty"). |
| Someone on a regular screen asks for private while it is locked: New Private Tab, the start screen's Private Tab, Open in Private Tab, the key command, the sidebar's switch, the switcher's Private side | The system asks first, over the screen as it is, and nothing changes under it. On a yes, once the prompt has gone and the window is active again, private opens, the ink pours (or the crossfade, where nothing pours), and what was asked for happens: the tab, its page, the field. No locked screen on the way. A cancel, a failure, the app or the window going to the background, another tab or the switcher coming or going, or the lock changing meanwhile: nothing happens, with no toast and no haptic, and the wish is forgotten. A second wish while the prompt is up is dropped. The haptics are the ink's. One path, `unlocksFirst`. | Owner, 2026-12-26: "the animation should happen after the prompt". |
| The locked screen comes up in the active window | Face ID (Touch ID, Optic ID, the passcode) asks by itself, once per appearance: on the return to a private screen, or as New Private Tab from outside the app opens one. A cancel or failure never asks again by itself; Unlock is the retry. The next ask comes with the next appearance. Never for the cover. | Owner, 2026-12-03: "auth screen should auto show the face id or touch id system prompt". |
| Unlock | The system asks (`.deviceOwnerAuthentication`: biometrics, then the passcode); success unlocks every window and the screen fades away. The clock is the color of what is under it from the start of that fade (2026-12-23). Cancel stays locked, no haptic; a failure plays `failed`. A success that comes back after the app left again, or after the last window left private, is dropped: that lock stands. | |
| Leave Private on the locked screen | No unlock: as Leave Private anywhere (an empty regular tab with its field, or the regular tab seen last; the switcher gives way to it); the switcher's private list over a regular screen turns to the regular list. The private tabs stay locked behind the switcher's Private side. | Safari's swipe to the regular tabs. |
| Private is left while the shield is up, any way (Leave Private, New Tab from outside, a comment notification), or its last page closes there | Under the shield, up or fading, lists change at once: the tab row, the sidebar and the switcher's cards (`isUnderPrivateShield`). | The shield's own fade is the only motion (2026-12-22). |
| The private shield is up (locked, or the app is not in front) | The browser's own window draws nothing, its sheets included, until the shield starts to leave (`PrivateLockUIState.browserWindow`). Pages keep running: sound and video go on. | The shield is a window of its own (2026-12-22). |
| New Private Tab from outside the app (the shortcut) while locked | The new tab opens behind the locked screen; Unlock shows it | One lock for all the private tabs. Inside the app the system asks first (above). |
| The last private page closes | The lock opens with it | Nothing left to hide. |

While the picture stands in (before the saved session is read), the bar follows the saved tab:
its address, Back and Forward, the tabs slot; nothing in the bar moves when the live page arrives.

### Launch splash

A cold launch opens with the chosen app icon's world (its field, the mark in its colors) and a
dive through the P's counter into the app (`FeatureUI/Splash`, `SplashGate`; docs/decisions.md,
"Launch splash: through the P"). The app is whole underneath from its own first frame: the table
above still says what it shows, and the splash only covers it.

| Situation | Splash | Why |
|---|---|---|
| Cold launch from the Home Screen or the app switcher (the app was not running) | Plays: paper in the icon's own color from the first frame, the mark only pressed into it (no color, no line); the mark bursts up off it, larger and over a wider shadow for a moment, and settles in its colors (0.6 s: the paper crackles, then the burst), its corner lying flat, and the corner turns over to the icon's fold (0.36 s, a tap as it lands), then the dive (0.66 s, a build-up of taps to its end). On a search-first launch the keyboard rises as the dive lands; a touch or typing ends the splash at any point, fold included. The first frame never waits for a picture: with a late imprint it opens with the mark as it is, with late fold pictures it is the dive alone. Low Power Mode or a hot phone: no imprint, the fold and dive as they are | The owner: "for the startup"; 2026-12-07: "All should do this" (the fold and the haptics on every splash) |
| First run | Plays as above up to the fold, with no dive: the icon's paper opens round the mark, and the same mark goes to its place on the intro's first page (decisions.md, "First run: one logo"). Reduce Motion: no fold; the paper fades under the mark, which then fades out and in at its place. Its first frame alone may wait up to 0.35 s for the pictures, behind the system's launch screen (the intro is up too soon for them otherwise) | One logo from the launch screen to the first page (owner, 2026-12-24) |
| Cold launch by a link from another app, a widget, a shortcut or Handoff | None | A link always wins: the page comes first. |
| Return from the background (the app still running), however long away | None | Not a startup; the user is where they left off. |
| A second window (Open in New Window), or a scene the system makes later | None | Once per launch. |
| A touch anywhere, typing, a link arriving, the screen rotating or folding | Ends at once (a 0.12 s fade); the touch that ended it does nothing else, the next goes to the app | A tap on what cannot be seen must not act on it. |
| The app leaves the foreground while it plays, or was launched in the background and never came forward | Gone at once, nothing drawn in the background; no splash when it comes forward later | That is a return, not a startup. |
| Reduce Motion | The icon's world (the mark already folded), then a 0.2 s crossfade to the app; no fold, no dive, no taps | The motion table's rule. |
| An isolated test run | None, unless `-PlainSplash` is given | Hundreds of UI tests launch the app; the perf launch tests and the splash's own tests pass it. |
| A startup where an update intro is due | Plays; the dive opens onto the browser (the search with its keyboard held, or the last tab) and the update intro comes in as the splash ends | Nothing is built during the dive. |

The splash follows the Home Screen icon as it is (`AppIcons.current`), not the app's own
Appearance setting. Every icon looks the same on a light and a dark Home Screen, so the splash
does too: it is the picture in the icon picker. The intro's mark wears the same icon's colors,
and the icon picked on the intro's icon step from then on.

### Update intros

A short intro to one new feature, ordered by the owner, shown once per device to people who
finished the intro before it (docs/research/update-intro.md). The intro's own step for that
feature (rarely a few), with "New in Plain" in the rings' place, and Done. The first is Messages
(docs/research/messages-update-intro.md), on in every build since the Messages release, 2026-12-06 (`FixedChoices.updateIntroMessagesShips`). The second is Packages (docs/research/packages-update-intro.md, owner 2026-12-18), with no off switch. They show in turn, each once: Messages' first where it is unseen, Packages' on a later launch.

| Situation | Shows | Why |
|---|---|---|
| The first cold launch after the update, to a search | Yes, as the splash ends; the keyboard waits under it | Owner, 2026-12-07: the first launch of the new build |
| The first cold launch after the update, to the last tab | Yes, over the page; closing it leaves the page as it was, the bar resting, no keyboard | The same: the page only waits behind it |
| A touch during the splash | Yes: the splash keeps the touch that ends it, so it starts nothing | The touch did nothing |
| A second touch during the splash's fade that starts nothing (a tap on nothing, a scroll) | Yes, once the finger is up | Nothing started |
| Typing or a key command during the splash, a tapped link, a closed or opened search, another tab, a sheet | No, next time | The person started something |
| A fold or rotation during the splash, the splash missed (its pictures late) | Yes | Nothing the person started |
| The app left during the splash | No, next time | They went elsewhere |
| A link, a widget, a shortcut, Handoff, a new window | No, next time, whatever that launch opens to | A link always wins |
| A return from the background | Never | Not a startup |
| The intro's own "not now" conditions (e.g. offline) | No, next time | It could only fail |
| The intro's own "not needed" conditions (e.g. already signed in) | Never | They know the feature |
| Shown once (any answer, or none), or met in onboarding | Never again | Once |
| An earlier intro seen | The new one, once | Each is its own |
| One slide | "New in Plain", the music's glyph; no Skip (the slide's own Not Now or Done is the way out) | Two exits would repeat each other |
| Two or more slides | The rings after "New in Plain", Skip on every slide but the last | As onboarding |
| The setup intro (`setup-2026-12`) | The setup pages this person lacks, looking as in the intro ("Setup"; no "New in Plain", no Skip); none lacked: never | Setup is not news |
| Any build | No row, link or Help button shows one again | Once (owner, 2026-12-25) |

While it is up, no tip starts (it takes the launch's tip slot). One with the default-browser page
keeps the later default-browser ask away for its day. A link from another app ends it at once.

### The intro's setup pages (2026-12-21)

| Control | Shown | Not shown |
|---|---|---|
| Skip | On every page of the tour: ends it, for the first setup page (or the search field when there is none) | On the setup pages: the tour is over |
| "Setup", and rings counting the setup pages only | On the default-browser and account pages; no rings where there is one page | On the tour, which has its own rings |
| Not Now | On both pages while they ask: "not this one, go on". While a field of the account page is open and the form has no room for it over the keyboard, it is in the top row, in Skip's place. VoiceOver's escape and Esc do the same | On the default page once it is answered |
| "In Settings: Browser App › Plain" over the button | While the default page asks | Once it is answered; its room stays, so nothing moves |
| The main button | "Set as Default Browser" while the page asks, also after a trip where nothing was chosen; Next or Let's Go once the system said yes ("Plain is your default", a check on the mark) or gave no answer (nothing is claimed) | Never dimmed |

A trip to iOS Settings from the page is asked about at most twice (`FixedChoices.defaultBrowserIntroTrips`). Plain
killed on a setup page opens on it again (`IntroGate.resumeStepKey`). See docs/decisions.md, "The
intro ends in setup".

### Screens with music: the music glyph (2026-12-05)

The first-run intro, the update intros and Passport's sign-up (reached from an intro) play the
soundtrack, heard and felt (docs/research/intro-sound.md, intro-haptics.md). One glyph
(`MusicToggle`; `speaker.wave.2`, `speaker.slash` when off) turns the music and the haptic music
off and on together. Owner, 2026-12-05: "by default play unless user toggles it, and it shouldn't
save its state on restart; this simplifies the music thing", and "music and haptics mute should
be one button, not two separate controls."

| State | The glyph | Why |
|---|---|---|
| A screen with music | Shown from the first step after the splash to the end: in the top row immediately before Skip (alone at the trailing edge where there is no Skip; in Passport's header before its close control). White on the dawn's sky, ink on paper. 12 pt to Skip, its target reaching past the symbol | It acts on this screen only, so it lives there |
| On (every launch starts here) | `speaker.wave.2`; heard whether the ringer is on or off, and felt on a phone with a Taptic Engine. VoiceOver: "Music", "On", a toggle | The owner's default |
| Off | `speaker.slash`; the sound fades out over 1.2 s and the feel with it. VoiceOver: "Music", "Off" | One tap from the default |
| Its choice | Held for the app's session: the same on every later step, update intro and Passport in that launch; On again after a relaunch. Nothing is saved (earlier builds' saved choices are deleted) | Owner, 2026-12-05 |
| No Taptic Engine (every iPad) | Shown; it is the music's alone | The sound is still there to turn off |
| Low Power Mode, a hot phone, the haptic engine failed | Shown, in its state; the feel is off | The glyph still acts on the sound |
| iOS reports another app's audio, and the user has not tapped On in this session | `speaker.slash`; a tap plays the music and its feel over it, for the rest of the session. The report ends: the music comes in by itself and the glyph turns On (asked every 2 s). A report shorter than that never changes it | iOS reports an app that streams silence too (measured, 2026-12-25), and a hidden glyph left no way to the music |
| A page, a chat's video, Listen to Page or dictation has the sound; a call, Siri, an alarm; the audio engine failed | Not shown until it is over (looked at every 2 s) | A tap could change nothing |
| Headphones were pulled | `speaker.slash`; a tap plays on the speaker | Never on the speaker by itself |
| The device's volume at zero | `speaker.slash`, live with the volume buttons both ways; the music's feel stops at once. VoiceOver: "Music", "Off". A tap opens the system's volume slider beside the glyph (grows out of it on `Motion.reveal`; a crossfade under Reduce Motion); once the volume is up the glyph shows On, the music is felt again, and the slider tucks away 1.2 s after its last change. Off by the user's own choice and at zero: the tap turns the music On and opens the slider | Not heard, so not On; Plain cannot set the volume, so it shows Apple's own control (owner, 2026-12-17) |
| Off, typing a handle (Passport), the keyboard up, a sheet of Plain's over the step, Plain not active, VoiceOver | Shown, in its state | Never hidden for a choice the user can undo |

A tap swaps the symbol with the system's replace effect (a crossfade under Reduce Motion) and plays
no haptic of its own: the music and its feel changing are the answer. On fades both in over 1.6 s;
a step that began with the music off starts it from bar 1 with the usual fade-in. It never moves
Skip: the spacer before it takes the room.

### Plain's places: no music (2026-12-05)

Settings, History, Favorites, Reading List, Archived Tabs, Downloads, Import, Passport outside
sign-up and the Messages list play no music and show no music glyph. The lobby music was
withdrawn the same day it was built (owner: "can be kept to intros, not in any other screen, that
can get annoying"; `docs/research/lobby-music.md`).

### Tab gallery (Gallery mode, reachable with a card to show: `others ≥ 1`, or a page on screen)

| Control | Rule | Why |
|---|---|---|
| What stands beside it | Nothing. The side pane is put away while it shows ("Side pane" above); the sidebar is under it, as the page is, and is back when it leaves. The cards take the whole window's width. | Owner, 2026-12-22. The sidebar lists the same tabs. |
| List shown first | The list of the mode on screen: private stays private, regular stays regular, even when the other list has more tabs (an empty private tab with regular pages open opens the private list, with that tab's New Tab card, and the reverse). A split's empty pane has the other pane's mode. With no tab on screen: the regular list while it has tabs, else the private one; with no tabs at all, the list of the profile used last. The screen under the cards keeps the mode (Coal for private) until a choice is made. | Opening the switcher never changes the mode (owner, 2026-11-29: "it should stay in private if I'm in private regardless of the amount of actual tabs open on private"). The empty list is one the user is in, so it is an intentional empty state (principle 2); the other list is one tap away on the Private \| Tabs switch. Replaces "never open on an empty list when the other one has tabs" (docs/decisions.md, "The switcher opens on the mode on screen"). |
| Profile switcher (a capsule over the cards: the shown profile's name and a chevron) | Two or more profiles, a regular list. Its room stays reserved over the private list, so the cards never move. | Profiles, no tab groups (docs/decisions.md). With Personal alone there is nothing to switch to. |
| Switcher menu | The profiles, the shown one checked; New Profile (until six); Rename Profile; Delete Profile (never for Personal) | Options on the object. Picking a profile lists its tabs; the window's profile changes only when one of them (or New Tab or an archived tab there) opens: the explicit pick (F14). A Reopen there brings the card back to the list. |
| More → New Profile | Personal is the only profile, regular list | From the second profile on it is in the switcher's menu. |
| Delete Profile | One confirmation that counts the open tabs and names what goes (archived tabs, history, favorites, logins and site data) and says it can't be undone | Destructive and broad (docs/ui-reference.md, Confirmations). Its tabs close without a Reopen: their data is gone. |
| Empty profile list | "Tabs in Work show up here, with Work's own logins and history." + New Tab | A new profile's list says whose it is and what is separate. |
| No tabs in the list | A list that holds only its fallback (its last tab closed, regular or private) shows no card and counts 0 on its side of the switch: its empty state, with New Tab (New Private Tab) taking the fallback rather than adding a tab beside it. Opened from that list's "no tabs" screen, the switcher shows it so (it opens on the mode on screen) and fades in; Done shows and goes back to that screen. The sidebar lists no row for it, and the strip goes (owner, 2026-12-07) with its part of the band (2026-12-22), in the sidebar's settle spring with the start screen; the first New Tab brings the row back with the tab in it. | The fallback stands for "no tab" (principle 1 of the tab model); a "New Tab" card and "1 tab" for it said a tab had opened by itself. |
| Cards | Every tab in the list. An empty tab is a "New Tab" card (principle 7): its start screen in miniature, always at rest (keyboard down, field closed), in the look of the moment: its mode (Coal for private), the appearance, text size, its profile's name and the shortcuts it would show. Every empty tab of one look shows the same picture: the live start screen's when it left the screen at rest, else one drawn off screen at rest (under the open field, after a relaunch, after the look changed); the paper with the mark only before the start screen was ever laid out. The page-to-card and card-to-page motion is a page's (the same transition, the start screen's picture standing in for the page); from the open field the field closes at once and the resting picture zooms. A tab with a page and no picture (never shown since launch: opened in the background, or restored and not yet shown, with no stored thumbnail) draws its site on the same paper in its mode's look (Coal for private): the site icon (else its letter on a tile), the page's title (up to three lines) and its host; it never shows a blank slab. A stored thumbnail, read and decoded off the main thread, wins over it. | Owner, 2026-11-29: "the new tab should show as a new tab in the tab switcher and the animation should be proper". F10 of docs/research/tab-model-2026-11-30.md (never-shown tabs were dark slabs that could not be told apart). |
| Lone card | When the shown list has exactly one card: it rests centered (cascade and grid); New Tab is the "+" in the bar under it. No New Tab card (removed 2026-11-27, owner: "there's already a simple button under all the tabs, so just remove the fake tab that says New Tab"). | The app switcher with one app shows one centered card; the "+" is always in the bar. |
| Page dots (between the cards and the bar) | The grid only (Duo inner, iPad) when its cards take more than one page: one dot per page, at most 12 (the last stands for the rest), the page shown in white, the others a third of it. Never in the cascade; hidden with one page. Not a control: no touch, not read by VoiceOver (`GalleryPageDots`) | A grid page ends at the screen's edge, so nothing else says there is a next one. A swipe turns the page, and VoiceOver hears the page change from the scroll itself. The cascade's cards peek from both sides, which says it already. |
| Swipe a card up | Closes it; Reopen toast for regular tabs with a page (an empty tab's close has nothing to reopen) | |
| Close button (×) on a card | Every card, a New Tab card too with at least half of it uncovered (grid, Duo inner columns, the front card of the cascade and the focused one with the next card over its trailing edge; the × then sits at the edge of the part that shows); hidden on a card the next one covers more than that. Private cards wear the private plate. | Owner, 2026-11-27: "tabs should have a close button besides the close gesture too." Same close as the swipe and the menu: same motion, same Reopen toast. The gesture stays the fast way; the button is the discoverable one. |
| Closing the last card in the shown list | The card was the tab on screen: its list's fallback (an empty tab of the same mode, private stays private) takes the screen and the gallery leaves for it, at rest with no tabs (2026-12-01; the search field opened there until 2026-12-07). Otherwise, first match: the tab on screen still exists (it is in the other list) → the gallery opens it; the other list has tabs → the gallery switches to it; else → the search field. Never an empty gallery, with one exception: the list of another profile than the window's (picked in the capsule) stays, with its empty state ("Tabs in Work show up here…", New Tab), the capsule, and that profile's own Reopen toast (owner, 2026-12-01: "Stay on empty list"); the same after Close All there. The Reopen toast shows wherever this lands. | Arc: never an empty switcher. |
| Private \| Tabs switch | Always: two named sides, Private leading, each with its count (none at zero); the shown side filled (Coal's ink, dark words on it, for Private, light for Tabs). The counts drop before the bar outgrows the screen, never the words. | The entrance and the exit of private browsing, one tap each, named (NN/g: label the modes, show the active one). Tapping the shown side does nothing. The one visible mode control in the switcher; on the wide screens the sidebar's footer has its own Private row, the strip none (owner, 2026-11-28, docs/research/private-mode-edges.md, revision 2; sidebar, 2026-12-01). |
| New Tab "+" | When the shown list has tabs. In an empty list the empty state's button is the one New Tab (principle 8). | |
| Done | When the tab on screen is in the shown list; else hidden | Done returns to that tab; opened over Messages filling the window, it fades back to Messages as it was (§3, "A page covered by Messages"). Tapping the empty space around that card does the same (next row). Opened from an empty tab, that tab is a card (principle 7), so the empty space, Escape and Show All Tabs return to it in its mode: leaving without a choice never leaves private (docs/research/private-mode-edges.md, rule 4). Until 2026-11-29 the switcher dropped the empty tab on the way in and kept a "way back" to a new private start instead. |
| More (…) | Shown when its menu has at least one item | A menu button with an empty menu is a dead end. |
| More → Reopen Closed Tab | `closed`, regular list | |
| More → Search Tabs (first item; ⌘F with a keyboard) | The list has 2 or more cards, or (regular) `archived` | Something to look through. A sheet over the switcher: the field first with the keyboard up, "Find an open or archived tab by its title or address." before typing (private: "Find a private tab by its title or address."), then live as typed the list's open tabs that match ("Open Tabs", "Private Tabs"), then its profile's archived ones ("Archived"; never in private). A tap: the sheet slides away and the card zooms into its page as a tap on it would (`Motion.sheetToZoomHandoff`; an archived tab comes back first). Over the private list the sheet is Coal, drawn dark. Not a bar or a pull: nothing joins the switcher's open (docs/decisions.md, "Find an open tab"). |
| More → Archived Tabs | `archived`, regular list | |
| More → Close All Tabs | The regular list has 2 or more tabs not pinned; the confirmation counts only those. In the private list it reads "Close All Private Tabs" and shows with any card | With one regular card, its swipe or menu closes it. Only the shown profile's tabs. Private: where people expect to end private browsing; nothing comes back. |
| The empty space around the cards (a tap, or a swipe up) | List with a card for the tab on screen: back to that tab, as Done. List of the other mode, with cards (Private picked while a regular page is on screen, and the reverse): that list's own tab, the one seen last. Another profile's regular list, with cards, over a regular page: back to the page. Opened over Messages filling the window: back to Messages, from either list. A list with no tabs, private or regular, any profile: nothing, over Messages too. The same at every width. The start screen, the sidebar and the tab row with no tabs: a tap beside their controls does nothing either (it closes the search field or the floating sidebar when one is up, in the same mode). | It never changes the mode: private stays until a control that says so is used (the switch, Leave Private) (owner, 2026-12-23: "it just auto switches to regular, that shouldn't be"). Until then a list with no card for the tab on screen went back to that tab, whatever its mode. |
| Empty private list | "Private tabs show up here, and Plain keeps no history of them." + New Private Tab | The user chose this list; it is an intentional empty state. |
| Empty regular list (toggled to it with only private tabs open) | "Your open tabs show up here." + New Tab | Same. |
| Card menu | Open in Other Pane (Duo split possible, and only on the window's own mode and profile: a split pairs one profile's tabs, D9), Copy Link and Share (card has an address), Close Tab, Close N Other Tabs (the card's list has another tab it would close; asks with more than one; the switcher's Reopen reads "Reopen 7 Tabs") | Context menu: hide what does not apply. Close Other Tabs keeps the card's split partner and pinned tabs; when the tab on screen closed, the card kept takes the screen. |
| A split's card (wide grid: Duo inner, iPad) | A split is one card, one card wide (owner, 2026-12-01: "One card wide, same scale"): its two panes side by side in it at a 4 pt seam (`FixedChoices.switcherSplitSeam`), each at a whole page's scale on any other card, each with its own icon and title, inside one outline; ringed whole while it is on screen. The switcher's count ("Tabs 5") counts it once. One × at its trailing end, "Close Split"; the swipe up on either half closes the split; a tap on a half shows the split with that half focused. Its menu: Separate Tabs, Swap Sides, Close "<left>", Close "<right>", Close Split, Close N Other Tabs (keeps both halves). It does not drag (Separate Tabs first). Phones and the outer screen list its two tabs as two cards. | docs/research/tab-model-2026-11-30.md, F5, principle 6, section 6.1. Close Split is one close: one batch, its toast Reopen (a regular page in it) brings the split back; ⌘Z too. The zoom between the split and its card runs over both panes at once. |

### Toasts

One toast, everywhere (`ToastView`; how it looks and moves: docs/ui-reference.md, "The toast"). It goes
after 4 s, or 8 s when it asks for a decision, says what to do, or tells of something Plain did unasked
that took things out of view. While the gallery or a sheet is up a
page's toasts wait (`WaitingToasts`) and show one after another when it closes: failures first, then
oldest first; a later one about the same thing takes the earlier one's place, and good news older than
two minutes is dropped (`FixedChoices.toastStaleAfter`).

| Toast | Rule |
|---|---|
| Tab closed — Reopen | After a hand close of a regular tab (see "Closing a tab" below): ×, a swipe, ⌘W, a menu's Close Tab, Close Other Tabs (its button names the count: "Reopen 7 Tabs"), Close All Tabs. Only when the close added a batch to the recently closed stack, and Reopen brings back exactly that batch. Never for private tabs, and never while the window is private (tab undo is off there). Never when Back closes a child tab or a page calls `window.close()` (that is navigation; ⌘Z and Reopen Closed Tab still bring it back). When the close leaves the gallery (the last card, Close All), the offer moves with it and shows over the list's fallback at rest (over the search field only when nothing else is left, `GalleryAfterLastCard.search`). |
| Showing your saved copy — Try Again | When a saved page's copy opens in the reader after a network failure. Try Again closes the reader and loads the page. Once per failure. |
| Opened in background — Show | After Open in Background. Show is dropped if the tab closed meanwhile. |
| Went to developer.apple.com instead | A typed or pasted address whose site can't be found, corrected by itself: a mistyped ending that can't exist, or a site in history or favorites one key away, and only when that one resolves. No button (Back is the way out). Only for the tab on screen. Where it would take more than two lines (an iPhone SE): "Went to developer.apple.com". Never cut. docs/decisions.md, "An address that can't be found: correct, suggest or search". |
| Can't find plaintest.com. Searched instead. | A typed or pasted address whose site can't be found and that no likely site matches: what was typed went to the person's engine instead of the error page. Where it would take more than two lines: "Searched instead" Never cut. Never for private or local names (`.local`, `.lan`, an IP address, a port), which keep the error page. |
| Download finished / failed — Show | "notes.txt downloaded" or "notes.txt didn't download", Show opens Downloads; a pass Wallet couldn't read: "Wallet couldn't read x.pkpass" Shows on the page or the start screen. While the gallery or a sheet is up it waits (a toast over them could not open Downloads). It names the file as saved ("notes 2.txt" when "notes.txt" was taken). |
| While the gallery is up | The shell's toast hides; the gallery has its own Reopen toast. |
| Not sent to Ana — Show | Send in Plain to a chat failed, with the failed haptic. Show opens the chat, where the message has Try Again. |
| Plain closed your account — Show | Stays until it is touched. Another toast may take its place for its own time; it comes back. |
| N tabs archived — Show (the switcher) | After an archive pass moved tabs of a profile (idle a week by default, Settings > Archive Tabs): the next time the switcher opens on that profile's regular list, or at once when the pass ends while it is up. Once per pass: taking the count clears it, so opening the switcher again says nothing; passes before it opens add up. Never in the private list (private tabs are never archived; the count waits for the regular one). In the Reopen toast's place, the same capsule; not a modal. Gone after 8 s (`FixedChoices.toastUnaskedDuration`), with a swipe down on it, or with any action in the switcher but a scroll (a close's Reopen toast takes its place). Show opens Archived Tabs over the switcher. D5 of docs/research/tab-model-2026-11-30.md. |
| Camera / Microphone / Location is off for Plain — Settings | The page on screen asked for a feature iOS has off for Plain (WebKit denied it without asking). Once per site until the switch changes, in memory only; never right after the user said no in iOS's own prompt (that page was already loaded without the watch). "Location Services are off" when they are off for the phone. Screen Time: "… is restricted", no button. Never for background tabs. |
| Microphone is off for Plain — Settings / Speech recognition is off for Plain — Settings (both: "Mic and speech recognition are off for Plain") | A tap on Dictate while iOS has it off for Plain: every time (the user's own action), with the "nothing there" haptic; the field stays open. Never right after a Don't Allow in iOS's own question. Screen Time: "… is restricted", no button. |
| Dictation is off. Tap the mic on the keyboard to turn it on. (No on-screen keyboard: "Dictation is off. Turn it on in Settings.") | Dictate allowed, but the recogniser gave up at once because Dictation is off for the whole phone (`kLSRErrorDomain` 201). No button: Plain's page in Settings can't turn it on. For 8 s, clear of the keyboard: its microphone is the way on. |
| Dictation isn't available right now | Dictate allowed, but it could not start for any other reason (a call holds the microphone, the language's files are missing). Never after words were heard, and never for silence. |
| Saving to Photos is off for Plain — Settings | Save Image while Photos is off for Plain: every time (the user's own action), with the "nothing there" haptic. Screen Time: no button. |
| Page Appearance suggestion (a card: "Page Appearance", "Show every website dark, even ones made only in light?", No Thanks / Use Dark; in Plain's light colors over a dark-only page the mirror: "Show every website light, even ones made only in dark?", No Thanks / Use Light) | The page on screen could be converted (`available`): made only in light while Plain's colors are dark, or made only in dark while they are light (never a page that is dark for what it shows: a player, a map, a gallery, an editor), no page appearance chosen yet, 2 s after it was checked, if still the same page, the bar whole, the settings read, a regular tab, nothing else up (keyboard, sheet, gallery, reader, Find, another toast). Never over a post (Post View in the tab, the post viewer beside Messages): it is the website's, and it gets its whole moment once the website or the page shows. Above the pill at the bottom, under it in the top bar. Gone after 8 s (not while VoiceOver runs), or at once on a navigation, a tab or pane-focus change, a sheet, the keyboard, the bar collapsing, a swipe on the card (it was meant for the page), a layout change or another toast. At the accessibility text sizes it is as wide as the window less its margins, without its icon, its answers one over the other where they don't fit side by side. Use Dark (or Use Light) makes it the default page appearance and never touches Plain's own Appearance; No Thanks is final, for both wordings; untouched, it shows again on another site in a later session. Any page appearance chosen anywhere also ends it. `DarkPagesSuggestion`. |
| Pop-up blocked — Open ("3 pop-ups blocked" once several were); a long press on Open: Allow Pop-ups (the site's name under it) | The page on screen tried to open a window without a tap and the browser refused it (WebKit's own judgement of a tap: `javaScriptCanOpenWindowsAutomatically` off; Plain hears of it through `PopupWatch`). Once per page load: later ones are counted, not said, unless one comes within 5 s of a tap on the page (`FixedChoices.popupRetellAfterTap`: the user may be waiting for what the tap asked for). Above the pill at the bottom, under it in the top bar, the toast's place; a toast's time (`FixedChoices.toastDuration`, 4 s), not while its menu is open. Open opens the one the notice spoke for as the page's child tab, with its opener (a sign-in needs it), and only that one; the rest are let go. Allow Pop-ups (offered only for a pop-up of the page's own site) remembers the site (Site Settings' Pop-ups) and opens that one too. No haptic: nothing the user did was refused. Signposts `popup.held`, `popup.notice`, `popup.open`. docs/decisions.md, "Pop-ups". | For a tab not on screen, under a sheet, the gallery or an alert (the next one asks again); for a blank window (`window.open()` with no address) or an address that is not a web page's or a blob the page made; for a site the user allowed, while under `FixedChoices.popupsOpenedPerPage` (3) per page load: those open by themselves, from the site's own frames only (a frame of another site is held back as anywhere). |
| Passkeys aren't available in Plain yet. Use your password. | A page on screen asked for a passkey and Plain refused it (no web-browser entitlement yet, so WebKit would too). Once per site per launch; never for silent (conditional) requests or background tabs. Never in the TestFlight app since the entitlement (2026-12-02): only Plain Dev, which signs without it (`WebBrowserEntitlement`), shows it. |
| This page is in French — Translate | Once ever (`FixedChoices.translateHintShownOnce`, remembered in user defaults): the first time the page on screen turns translatable (its language is one the user doesn't read and the device can translate it, the page still in its own text), if it is still the same page and no Screen Time limit covers it. Waits while the gallery or a sheet is up. Translate translates the page, as Translate Page does. After it, Translate Page waits in the page sheet; no banner, no badge. |
| Saving as PDF… | Save as PDF (the share sheet) on a document of more than 20 pages (`FixedChoices.exportProgressPages`): shown before the first page draws, and stays until the file is ready (its share sheet opens), the export fails (the next row) or stops. Another toast may take its place for its own time; it comes back. No button. Documents of 20 pages or fewer have no progress toast. |
| Couldn't save the PDF | Save as PDF made no file (an empty PDF, or the file could not be written), with the failed haptic. Nothing when, at the export's checks, the tab, its web view or its document changed, the page is loading, or a sheet is up (the export just stops). |
| Couldn't translate this page | A translation of the tab on screen failed (the page or the reader goes back to its own text, both of them: half a translation is worse than none), with the failed haptic. Only when the tab was on screen as the translation failed; it waits while the gallery or a sheet is up, so it can show after a tab switch. |
| Dark is now the default for websites ("Light …" likewise) | Use for All Sites in the Page Appearance menu of a regular tab. No button. A pick itself says nothing: it is that site's only. Waits while the gallery or a sheet is up. |
| A new window can't open here | The system refused a new window Plain asked for (New Window, a link's Open in New Window, ⌘N): with the "nothing there" haptic. Where no window can open (a phone, the Duo's outer screen) those are not offered, so it never shows there. Waits while the gallery or a sheet is up. |
| That window was closed | With the "nothing there" haptic: a pick of another window (the tabs menu, More › Other Windows) the system could not bring forward; a Switch to Tab of another window's tab, once the tab and its window are found, when the tab can't be shown there, that window is no longer open, or the system could not bring it forward. A tab or window that is already gone at the tap plays the haptic alone. |

### Links that belong to an app (docs/research/app-links.md)

| Control or event | Shows when | Never |
|---|---|---|
| "Open this link in another app?" (Cancel / Open) | A page on screen goes to another app's scheme: any tap; without a tap, the page itself (not an iframe), at most 2 per 10 s per tab. Mail, Messages, phone and FaceTime links only when not really tapped (a tapped one opens at once; with VoiceOver or Switch Control running they ask, since their activation cannot be told from a script's). Shortcuts links always. | Untapped iframes; background tabs; after a Cancel, until a real tap or a navigation the user starts; `intent:` links (a tap loads their web fallback, else nothing). |
| Toast "Couldn't open this link" | A custom-scheme open failed (after Open, or a tapped mail, message or call link with no app), or a post card's Open in App found no app. | More than once per tab per page; for a background tab. |
| A new tab for a link from another app | iOS said no app claims the link, or `appLinkArrivalWait` (3 s) passed since the link arrived with no answer (the tab then shows the address and the load bar, and loads on a late "no"). In arrival order. | When the app took the link: Plain stays as it was. For a widget, Siri, Shortcuts or Handoff link the app is never tried. |
| A tab Plain made for an outside link closes by itself | An app took a redirect hop of that link before any page committed. No Reopen toast; the tab that was on screen before shows again. | After a commit, Stop, a finger down on the page, the address field, Back or another load in the tab; in a private tab; for a post frame's own tab. |

### Closing a tab (one close for every surface, docs/research/tab-model-2026-11-30.md, F3)

Every close of one tab runs one function (`BrowserViewController.closeTab`): × on a card, the
strip or the sidebar, a card swiped away, ⌘W, a menu's Close Tab (the tabs menu, a card's, an
entry's), Back on a link-opened tab's first page and a page's `window.close()`. Close Other Tabs
(the tabs menu, a card's, a strip tab's, a sidebar row's or a split entry's menu, ⌥⌘W) runs
one function too (`BrowserViewController.closeOtherTabs`), with the same rules for its batch: the
tab on screen changes only when it closed (the kept tab, with its split, takes it), one undo and
one toast for the batch, nothing in private.

| Rule | What happens |
|---|---|
| Last of its list | The list's fallback shows: a new empty tab of the same mode and profile (`TabStore.fallbackTabIDs`), at rest: the start screen with no tabs, keyboard down, in both modes (owner, 2026-12-07: "go to the no tabs state"; until then the search field opened, which read as a new tab). The same after Close All and after the switcher's last card (the switcher leaves for it). Search, or a tap on the pill, opens the field. Never "no tab" (principle 1 of the tab model), but while the fallback is all its list holds, that list has no tabs, regular or private, whatever the other list holds (`TabStore.loneFallback`; owner, 2026-12-07): no Close Tab, no "+", no New Tab card, no card or row and a count of 0 in the switcher and the sidebar, and it does not count among the other list's `others`. Private stays private on it (Coal, Leave Private on its start screen and in More, Search for a new private tab); leaving private drops it with no trace, as any empty private tab. A New Tab of its list made while another list is on screen takes it too (`offscreenLoneFallback`), so no empty tab is left beside it. Reopen and content arriving from outside (a link from another app, a widget, a system search, a dropped link, a new window's page) fill the fallback while it is on screen instead of adding a tab; an empty tab the user opened is never filled. New Tab of its mode (⌘T, the switcher's "+", a widget) takes it as the user's tab; New Tab of the other mode replaces it, with no trace. It stops being a fallback once something loads in it or another tab of its list shows. |
| Next | Only when the closed tab was on screen: its opener (a child still on its first page), else the right neighbour, else the left one. A tab closed off screen (a card, a row, the unfocused half's own ×) changes nothing on screen besides its own pane. |
| Undo | A close that made a batch (a regular tab with a page) registers ⌘Z and shake for exactly that batch, from every surface, Back and `window.close()` included; Reopen Closed Tab reaches it too. |
| Toast | The Reopen toast for a close by hand (the switcher shows its own); none for Back, `window.close()` or a tab an app took the link of ("Links that belong to an app"). A toast is bound to its batch: Reopen brings back that close, never a later one. |
| Motion | The tab on screen leaves with the close motion (rises `Motion.rowRise`, shrinks to `Motion.closeScale`, fades on `Motion.surfaceLeave`) over the next tab, already live; Reduce Motion: a 0.2 s fade; signpost `tab.closeMotion` `"page"`. |
| Private | Tab undo is off while the window is private: no Reopen Closed Tab in the menus or on the start screen, no ⌘Z or shake, and a Reopen toast left from a regular close does nothing. It would leave private to bring back a regular tab. |

### Sheets (Sheet mode)

| Sheet | Empty state |
|---|---|
| History | "Pages you visit show up here." and nothing else: an empty History has no search field and no Clear (nothing to search or clear). A search that finds nothing keeps both. While loading: nothing (no spinner for a local read). A failed read: one sentence, no raw error. |
| History → a row (a tap, a swipe, its menu) | Every row. A tap opens the page in the tab. Swipe left Delete. The menu (a long press): Open, Copy Link, then Delete apart in red. Delete removes every visit to that page at once (its rows on every day go), no confirmation. |
| Archived Tabs | Not reachable while empty (tabs menu and gallery menu need `archived`). If the last one is deleted inside it: "No archived tabs." plus the footer. |
| Search Tabs | Never empty: before typing, its sentence ("Find an open or archived tab by its title or address."). A search with no results: the system's no-results view. A failed archive read: "Plain couldn't load your archived tabs." with Try Again, under any open tabs found. Over 50 open matches: "Showing the first 50. Type more to narrow the list." |
| Downloads | Reachable while the list has a row: running downloads, and finished ones kept across launches while their file exists (a file deleted in Files leaves the list when it opens). Private tabs' downloads are listed until the last private tab closes, never kept. One entry point, `BrowserViewController.showDownloads()`: the page sheet's row, the toast's Show, and any later place (a sidebar footer) call it. "Show in Files" is a labelled row under the files (the folder symbol and its words, in the accent). Clear (header, leading; VoiceOver "Clear List") while a row has ended: the ended rows go, the files stay, a running row stays. A finished row is a button (Quick Look) with Open, Show in Files, Share and Delete File (destructive, confirmed) in its menu; swipe left is Delete File too. A row kept by a build before 2026-12-20 has no Delete File (menu or swipe): its file's identity was not kept, so Plain can't prove the file is the one it saved. A running row shows progress and keeps its Cancel button and menu item; the row itself is not a button. A failed or cancelled row reads as inactive and is not a button; while its tab is open it has Retry (a trailing button and a menu item), which downloads the address again in the row's place. |
| Favorites | "Tap (More's symbol) on a page, then Favorite." A tap on a row opens the favorite in the tab, as History's rows do. Swipe right Rename, swipe left Delete; the row's menu has Open, Rename, Copy Link and Delete; Edit (in the header, while there are favorites) shows the reorder handles, and its Done ends the editing. Edit Favorites on the favorites above the keyboard opens it editing; while editing, a tap on a row renames it, the minus deletes and the handle reorders. No footer (lead's design read, 2026-12-16: no explanatory hints, and it named an Edit button not on screen while editing). |
| Reading List | "Tap (More's symbol) on a page, then Read Later." Unread rows first, then a "Read" section; each section shows only with rows. Tap opens the page (marks it read); swipe right Mark Read / Mark Unread, swipe left Delete, no confirmation. Search with no results: the system's no-results view. |
| Reading List → a row's menu (a long press) | Every row: Open, Mark as Read (Mark as Unread on a read row), Copy Link, then Delete apart in red. Mark as Read moves the row to its section at once; Delete has no confirmation, as the swipe. |
| Summary (Browse for Me, Summarize Page) | Never empty: it opens on what it is doing ("Searching Google…", the sites being read with each one's state, "Writing from 4 pages…"), then the summary streams in. One Done; a swipe down or Done stops everything at once. A failure is one sentence of Plain's (no results, none readable in time, offline, declined, language, busy) with Try Again where a second try can help (Plain has then already asked the model a second time by itself, once, for a failure that can pass), or Search Instead for Browse for Me (it searches in the tab on screen, as a typed search does). The model going away while a summary is on its way (read on each return to the app, or the model saying so mid-run, which reads its state again at once) ends it with "Summaries aren't available right now."; a finished summary stays. No failure line names Apple Intelligence (owner, 2026-12-02; the lines are in docs/ui-reference.md, Wording). Never "Writing…" for good: a model that sends nothing for `summaryModelSilence` counts as out of time. A summary cut short by the answer's room, the model's time or a busy model keeps the points it wrote. A source opens in a new tab with the summary kept behind it: Back on that tab's first page closes it and brings the summary back. Its menu opens a source in the background. |
| Summary → Report | One quiet row (`flag`, "Report", footnote, ink secondary) at the end of a finished summary: after the sources for Browse for Me, after the points for a page. Shown only when the summary is done with at least one point; never while it is written, on a failure (no answer to report) or with the entries left out. Signed in or out, regular or private tab, the same. Once sent it reads "Reported" with a check in the accent that replaces the flag in place (`symbolEffect(.replace)`, a crossfade under Reduce Motion) and the success haptic, disabled, for the rest of that summary; a new summary shows Report again. The App Store asks for a way to flag generated content inside the app (1.2); an email link would leave it. |
| Summary report sheet | Cancel, "Report", Send in the pinned header. "What Plain gets" first, exactly as sent: Page (the address after the URL rule, or "Not sent"), or Search (the report's copy, cut to 512 bytes) and Sources (the cited addresses), then Summary (the answer's text, without citation numbers); its footer "No account or device is sent. Reports are kept for 90 days." Then "Why are you reporting this?": Wrong or misleading, Offensive, Harmful or dangerous, Something else, none picked at first; Send is enabled with a reason. Sending: a spinner in Send's place, Cancel stays, swipe-down off. Sent: the sheet closes and the row says Reported. The reasons' footer reads "Plain reads every report within 24 hours."; failed (offline, any answer but 200, 15 s), it reads "Couldn't send the report." in ink with the failure haptic, the sheet stays and Send tries again with the same report id (a repeat is stored once). No note, no retry queue, nothing kept on the phone. |
| Every sheet | An empty list shows its symbol and one sentence in the ink's secondary step, body text (`PaperEmptyState`), never the system's bold black title. Loading a local list shows nothing (no spinner). A failed read or write says so in one sentence with Try Again, never as the empty state. A search with no results shows the system's no-results view, and actions on the whole list (Clear) stay available. An empty list shows its empty state alone: no search field, no Clear. |
| Settings → Import from Another Browser | Always shown (disabled only while the profile's data opens). Pushes one screen for the whole flow; the same screen is a sheet from the start screen's Import and the empty Favorites sheet. Choosing: "Choose Browser or File…" where the system's import can show (the browser entitlement), else Export from Safari and Choose File…, each with a one-sentence footer. While a file is read: nothing for 0.5 s, then "Reading…". Read: one row per kind it holds (none for an empty kind), a History From menu only when the file holds several Safari profiles, a footer that says where it goes when that isn't obvious (a private window, two or more profiles) and that nothing doubles; Import; Choose Another File…. Importing: Import's row becomes "Importing…" with Cancel, and a progress bar after 0.5 s. Done: one or two sentences of what was added, Import Another File…. A failure is one sentence above the rows; the rows stay. Leaving the screen never stops an import. |
| Favorites (empty) → Import | Under the empty state's sentence, one quiet button, "Import from Another Browser": the import sheet takes the Favorites sheet's place. |
| Settings → Clear History and Data | Confirmation first (it is destructive and broad); the row dims while it runs; a failure says so in one sentence. Once the site choices are gone, no Site Settings menu shows an old permission answer (open tabs too, regular and private), and the private session's own choices (permissions, zoom, desktop or mobile, page appearance, blocking, cookie banners) go with them while its tabs and website data stay. |
| Settings → Privacy Report | Always shown (empty state "No trackers blocked in the last 30 days."), the window's profile's last 30 days. Valued with the tracker count once read. A report, not a setting: it sits in the card of what Plain keeps for you (AutoFill, Privacy Report, Import), and Clear History and Data, the last card, erases it. It stays in Settings: Site Settings' Privacy Report shows only on a page where a tracker was blocked, so it is not a way in to the 30 days on every page. |
| Settings → Passport (the first row) | Shown once the Passport is installed (a build or launch with Messages); never a dead row. Signed in (a username chosen or not, this phone still setting up or ready): the person's picture, their name and "@username" (no name: the username alone; no username yet: "Choose a username."). Otherwise "Messages" and the line the Passport's sign-in page leads with for the state: "Message friends and comment on any site." signed out, "Sign in again to use Messages.", "Update Plain to use Messages.", "This account can't use Messages."; nothing under it in the first moments while the account is read. A tap opens the Passport over Settings (the same sheet Messages opens); a sign-in there closes it back to Settings, and the row changes in place. |
| Settings → Set as Default Browser | First in the browsing card, while the build can be the default browser and Plain is not known to be it (`DefaultBrowserPrompts.showsSettingsRow`); the later ask ending doesn't take it away. It comes back as soon as the system says Plain is no longer the default, or refuses to say for longer than a proof lasts. It leaves on the return from iOS Settings as the default. Never in Plain Dev |
| Settings → Appearance | Always shown, enabled once settings are read: it applies on every screen. No footer: the value says the choice. |
| Settings → Tab Layout | Only where a tab list fits (`tabLayoutAvailable`), last in its card (Search Engine, Archive Tabs, Tab Layout). On a screen too narrow for one the row is left out, with no line under the card (lead's design read, 2026-12-16: no explanatory footers; a control that cannot act here is not shown). |
| Settings → App Icon, and the intro's icon step | Shown only where the icon can change (`AppIconSupport`: `supportsAlternateIcons`, and not an iPhone app on a Mac, whose Dock icon can't change). Elsewhere the row is not in Settings and the intro goes from What's inside straight to the blocking demo, its step rings one fewer. Decided from the capability, never the device model. |

### Plain Team's places (2026-12-09, team-friend-places)

A card's row (docs/research/team-friend-design.md §6; docs/decisions.md, "Plain Team's places").
Availability is `HelpPlace.availability(in:)`, read when the card shows and again at the tap.

| Place | Phone | Wide (Duo inner, iPad: Messages in the pane) | Marked |
|---|---|---|---|
| `settings.*` | Settings over Messages; Done back to the chat | Settings over both | the row, scrolled to |
| `page.menu`, `page.*` sheet items | Messages goes, then the page sheet | the page sheet's popover beside the pane | the tile, chip or row (More: none) |
| `page.siteSettings` and its items | as above, then Site Settings' menu | as above | the item's glyph in the accent; the row when the item isn't on this page |
| `page.appearance` | Messages goes, then the pill's Appearance menu; else Site Settings › Appearance | the same beside the pane | the current choice, or the Appearance item |
| `tabs.switcher`, `tabs.private` | Messages goes, then the switcher (its Private side). With no tab of the user's the switcher has no card: "Open a page first." | the same | Private: the side |
| `tabs.archived` | Messages goes, then Archived Tabs | the same | none |
| `tabs.menu` | Messages goes, then the tabs menu: the Tabs button's, or on the phone bar More's (its long press); on the closed Duo, whose bar is the system's, the switcher's More | the same | Reopen Closed Tab; with nothing closed, the button pulses and the menu stays shut |
| `history`, `readingList`, `favorites`, `downloads` | Messages goes, then the sheet | the sheet; History as a sheet, so the pane keeps Messages | none |
| `messages`, `messages.new`, `messages.addFriends` | the chat's own screen, back to its list | the pane, back to its list | New Message, Add Friends in the header |
| `passport`, `passport.*` | the Passport over Messages | the Passport over both | the row (Delete Account: its words) |

A pane with the whole width steps down to Narrow before a page's place opens. Signpost:
`team.place.open`.

When a place can't open now, one line stands in for where it is on the card (`HelpPlaceAvailability`),
checked when the card shows and again at the tap. A row showing a line is disabled (VoiceOver:
its name and the line); a place that could open when shown and can't by the tap plays the "nothing
there" haptic, and the chat says the line for a moment. The card is measured for its longest line, so it never
changes size when the answer changes under it.

| Place | The line, and when |
|---|---|
| `settings.appIcon` | "Not available here." where the icon can't change (`AppIconSupport`) |
| `settings.tabLayout` | "Not available here." where Tab Layout is not offered (`tabLayoutAvailable`): either size class compact, or a page area narrower than `FixedChoices.sideTabsMinimumPageWidth` |
| `downloads` | "Not available here." while the Downloads list has no row |
| `page.menu` | "Open a page first." with no page on screen in the window it would open in |
| `page.*` sheet items | "Open a page first." with no page on screen; "Not on this page." when the item does not show for the page on screen (§4) |
| `page.siteSettings` and its items, `page.appearance` | "Open a page first." with no page on screen; "Not on this page." when the page on screen has no Site Settings menu (it has no section to show) |
| `tabs.switcher`, `tabs.private` | "Open a page first." while the switcher has no card to show |
| `messages`, `messages.*`, `passport`, `passport.*` | "Sign in to Messages first." while signed out |
| Every other place | Always opens |

### Messages: typing (2026-12-07, typing lane)

Rules: docs/decisions.md, "Messages: typing indicators". Code: `ChatTypingView`, `MessagesEngine+Typing`.

| Control | Shows when | Never |
|---|---|---|
| Typing bubble (three dots, under the last message, the other side's edge) | Someone in the conversation is writing now: from their first keystroke until they stop, send, or 10 s pass with no new signal. A group shows the faces of who, up to three | In a request (either direction), from a blocked person, from someone whose key change waits for Accept, in a conversation this account left, with Read Receipts off, without a connection. No names, no sound, no haptic, no notification, no unread count |
| "Typing…" / "Ana is typing…" (a list row's line; a pinned person's name line) | The same, in place of the last message, a draft or a send state, while it lasts | The same |

### Messages: list order (2026-12-09, messages-list-polish)

Rules: docs/decisions.md, "Messages: the list's order and time". Code: `MessagesEngine.listTime`, `ConversationListViewController.ordered`.

| Event | Moves the conversation to the top / changes its time | Never |
|---|---|---|
| A message received, or sent by the user (any of their phones) | Yes: its time is the server's time for the message; the user's own message leads at once, at the time it was sent, and takes the server's time when it is taken | Dated by when this phone stored it (a restore, a reinstall, a new phone, Start Fresh, the queue catching up) |
| A message arriving late, older than the newest | No | Pushes the row up or down |
| Reaction, edit, unsend, read receipt, typing, draft, mute, a group's rename, photo or member change | No: the row keeps the time of its latest message ("Message unsent" keeps its place) | Moves the row |
| A failed or held own message | Yes, once, when it was sent | Moves again on its own |
| The newest message deleted for me, or a send that never left taken back | The row takes the time of the message before it; with none left, its creation time here | Keeps a time no message on this phone has |
| Pinned | Stays in the pinned grid in pin order (the account's, the same on every phone: a pin goes last, a hold and drag moves it; two phones reordering at once: the later order wins); past the grid's room, and as rows at the accessibility sizes, first among the rows in that order | Reordered by activity |
| Muted | Orders like any other | Sinks |
| A new conversation with no message yet (a friend, an accepted request, a group just made) | Its creation time here | |
| The person scrolling, or a row's swipe actions out | The order holds; it moves once their hands are off (`messages.listReorder` "waits", then "moved") | Rows jumping under the finger |
| Search results | Same order (newest first) | |

### Messages: thread order (2026-12-09, messages-list-polish)

Rules: docs/decisions.md, "Messages: the list's order and time" (its thread order point). Code: `message.sort_key`, `MessagesEngine.repairThreadOrder`. Tests: `ThreadOrderTests`, `LiveThreadOrderTests`.

| Message | Its place in the thread | Never |
|---|---|---|
| Taken by the server (anyone's, from any phone, restored from the log) | The server's sequence: the same place on every phone | Placed by a phone's clock or by when it arrived |
| The user's own, on its way | Last, until the server takes it; then its sequence's place | Kept last once the server has taken it |
| Written while a request waits (after the request's one message) | Last, marked as waiting, until the accept reaches this phone; then the place the server gives it, after anything sent before it went, on both phones | A different place on the other phone |

### Messages: who has read a group message (2026-12-09, group-seen)

Rules: docs/decisions.md, "Messages: who has read a group message". Code: `ChatSeenFacesView`, `ConversationViewController+Seen`, `MessagesEngine+Read` (`placeFaces`).

| Control | Shows when | Never |
|---|---|---|
| Seen faces (small faces under a message, trailing edge; up to four, then "+N") | A group, Read Receipts on: each other member's face under the last message they read. It glides down when they read on | In a DM (it keeps "Read"), under the message its own person wrote, your own face, a member who left, a blocked person, with Read Receipts off. A group shows no "Read" word under your last message. Under a countdown whose answers' faces show, the face of anyone who answered it (their answer says they saw it: one face per person per message; owner's report, 2026-12-15); the "+N" counts only the faces left out of the strip, and "Seen by" and VoiceOver still name everyone who saw it. While the capsules show, nobody's answer face does, so every seen face stays. When someone who read it answers, their face glides from the strip into the answers row (`Motion.content`); under Reduce Motion the history crossfades |
| "Seen by" menu (a tap on the faces) | The faces show: each name with its handle, in name order | Times, actions, a menu on a single face |

### Messages: who reacted (2026-12-16, reaction-who)

Owner, 2026-12-15: "we already should have a way for who reacts with what emoji ... just the read receipts doubled thing is weird." One card for every message, a countdown's answers included (design lead, 2026-12-16). Code: `ChatReactionsCard`, `ChatReactors`, `ConversationViewController+Reactions`, `MessagesEngine+Reactors`.

| Control | Shows when | Never |
|---|---|---|
| The reactions' card (a tap on a message's reactions pill, or VoiceOver's Reactions action) | A message with a reaction, in a DM and in a group. It grows out of the pill in the quick reactions' card and stands above the message on its side (below the pill where there is no room above). A row a person: picture, name, emoji. The user's own row first ("You", the emoji marked as on the quick reactions), then the other emoji in the pill's order, each one's people in the order they reacted, a hairline between them. On a countdown its sections are "In", "Late", "Can't", then any other reaction. Many people scroll inside it; the last row shown is cut so more shows. While it is open, a change to the reactions updates its rows (a crossfade); it closes when its message is unsent, hidden or covered, or has no reaction left. A tap outside, Escape or a scroll closes it | Faces under the message or a menu of names (that is "Seen by"); handles, times, a count on a row or a title in it; a person this account blocked (in the card or in the pill's count); the message's hold menu naming people; a second view of a countdown's answers |
| The filter strip, pinned at the card's top (reaction-details, owner 2026-12-18: "a grouping or filter by emoji with counts", as Apple's Messages has) | The message has two kinds of reaction or more: "All 12", then each emoji and its count ("👍 5"), in the list's order; the count quieter than the face. All is picked when the card opens. A tap on a tab shows only its people (on a countdown under its word, "In"), the selection slides to it (`Motion.selection`), the rows crossfade and the card follows their height (`Motion.content`), the list back at its top; under Reduce Motion the selection fades to its place. Many emoji or a large text size scroll the strip sideways, the picked tab kept in view. While it is open a change keeps the pick while its emoji has people, else All. VoiceOver: "All, 12", "👍, 5", on a countdown "In, 3", the picked one selected | With one kind of reaction (the one tab would repeat the list); a haptic (the result is on screen); a tab with no people |
| A tap on the user's own row | The card shows the user's reaction | Takes it back and closes the card, as picking it again in the quick reactions does; on someone else's running countdown that takes the answer back |

### Messages: hidden messages (2026-12-08, hidden-media lane)

Rules: docs/decisions.md, "Hidden messages". Code: `HiddenMessages` (the cover rule and the
visit), `DeviceOwner` (the one Face ID / Touch ID / passcode ask, shared with the private lock),
`ConversationViewController+Hidden`. A message is **hidden** when it is marked (Hide), or when
its chat has Hide Media on and it carries a photo, a video, a file or a link card. A hidden
message is **covered** until it is shown in this visit. A **visit** is one stay of one chat
screen: it ends when that screen leaves (Back, another chat, Messages or the pane closing), its
window goes to the background (the device locking too), or at Hide Again. While anything hidden
shows the chat is **open**; once nothing hidden shows it is **covered** again and the next show
asks (hidden-rework, 2026-12-09: docs/research/hidden-rework.md). A hidden message that arrives
during a visit comes covered, even while others are shown (owner, 2026-12-10); a tap shows it
without asking. Messages that are not hidden behave exactly as before.

| What | Shows when | Never |
|---|---|---|
| The cover (a small bubble of one fixed size, `eye.slash` in it, on the sender's side, in their bubble's color) | A hidden message not shown in this visit: own, sending, failed or waiting ones too. Its sender's name and picture (a group), its time and its delivery line stay | Its text, picture, blur, shape, count, file name, link, quote, reactions, upload ring or "Edited"; a size that follows the content |
| A tap on a cover | Shows that message in place, only that one (owner, 2026-12-10; `FixedChoices.messagesHiddenTapShowsAll` false): its top stays where it is on screen and what is below makes room; one that would open past the bottom rises just enough to show whole, never past the top. The first show while the chat is covered asks (Face ID, Touch ID, Optic ID, else the passcode); while it is open, taps show without asking. A cancel leaves it covered, no haptic; a failure plays `failed`. An answer that comes after the visit ended is dropped, and one that opens nothing (the message went during the ask) leaves the chat covered. A device with no passcode shows without asking; any other reason the ask is unavailable asks anyway and keeps the covers when it fails | A second ask while the chat is open; a cover's tap doing anything else (Retry, the viewer, a link); anything above the tapped message moving |
| Hide (message menu, `eye.slash`) | Any message that is not hidden: text, photo, video, file, link. Covers at once, no ask; a reply or an edit of it under way in the composer ends | In a Hide Media chat on a photo, video, file or link (already hidden); on a notice, a waiting message or a key change row |
| Show All (the header's trailing word; a cover's menu, `eye`, "Until you leave") | The header: the chat holds a covered message and nothing hidden shows. The menu: on any cover. Shows every hidden message loaded at the tap, for this visit (from the chat's gallery, the ones it has loaded too); asks first unless the chat is open. From a cover's menu that cover keeps its place; from the header the history keeps its own (at the newest message it stays there). What arrives or pages in later, even during the ask, comes covered: a tap or its cover's Show All shows it. The chat's reach beyond what is loaded at the tap is a later store design (docs/research/hidden-reach-store.md) | In the header while anything hidden shows (Hide Again is there) |
| Unhide (a hidden message's menu, `eye`) | A marked message outside Hide Media's reach. Always asks, then removes the mark on every device of the account | A message hidden only by Hide Media |
| A cover's menu | Show All, Unhide (marked), then Retry, Delete or Undo Send as the message allows | Reactions, Reply, Copy, Save, Open, Copy Link, Edit, Report, Block |
| Hide Again (the header's trailing word, in Show All's place) | Anything hidden shows. Covers every one at once and ends the visit: the next show asks. The word crossfades in place with Show All (`Motion.crossfadeDuration`) | Otherwise. A chat left with no hidden message, or with none showing, closes by itself |
| Hide Media (Info, under Mute; a switch, no line under it) | Every chat but Plain Team's help chat (its Info has Mute only). On: covers at once, no ask. Off: always asks; an answer after the sheet closed or the app went to the background is dropped | A switch in Settings; a footer |
| The chat list's line for a hidden last message | "Hidden message" for a marked one; "Photo", "Video", "File" or "Link" in a Hide Media chat (no count). After a Hide on this device, until the published list and the open chat show it (checked every `messagesHiddenAheadSeconds`), the line is empty; a Hide the store did not take stays covered | Text, a caption, a count, a file's name, a card's title; search finds only what the line says |
| A notification in a Hide Media chat | "Photo", "Video", "File" or "Link", no picture attached. Every row is judged again just before it shows: a media row made before Hide Media went on falls back to "New message". A delivered row that shows what its chat hides now (a media row from before Hide Media, a message from before its Hide, here or synced) goes at the next sweep: when Plain sees the change, when it becomes active, and at every run of the extension. A push of a marked message says "Hidden message" (the sender's name stays), whether it was hidden before the push or while it was being opened (then "New message"). An unsend in a chat with Hide Media or a hidden message removes its row without rebuilding it from the previous message, also when the change lands during the unsend | A picture, a caption, a count |
| Report | Hidden messages are left out: never a choice, never among the nearby messages sent with a report; one hidden while the sheet is open leaves it (a Hide made on this device at once), Send judges again, and the store leaves hidden messages out of what goes whatever the sheet held. Unhide one first to report it | Their text, caption, file name, card or edits in the sheet |
| A quote of a hidden message (in a reply) | "Hidden message" until the quoted message is shown in this visit, loaded or not | Its words |
| The viewer, Quick Look, Save, the video player | For a hidden message, only while it is shown; the viewer's paging skips covered items; picture in picture off for them. The visit ending closes them at once, with any share sheet on them; so does any message they show becoming covered (Hide, Hide Media, a Hide from another device) | |
| A message that becomes covered (Hide, Hide Media, another device, a Hide elsewhere of one shown here) | Its row covers in that frame, in place, before its new size is measured, on screen or not; replies quoting it read "Hidden message"; its reply or edit in the composer ends; its menu closes; a Save waiting on Photos' permission does not save. Hide Media and Hide reach every screen of the chat (the Duo's other window) at once, ahead of the store | Its content for a moment while a long chat measures or the store writes |
| The post viewer of a hidden link card | Opened from a shown card; closes when the visit ends. Open as Tab and Open in App are the user's own export | |
| The app switcher | A plain cover over the whole window, above anything presented on it (the viewer, Quick Look, a share sheet, a post), as the app stops being active while the visit may show; it fades on return (`Motion.privateUncover`). After a background the chat shows its covers | A snapshot of a shown hidden message |

A move cut short (ui-motion §4.3): a show while Hide Again's cover still closes opens it from
where it is drawn, and a row that changes while its cover moves (an edit, a picture's size,
another row's show) goes on from where it is drawn to its new shape in one motion.

#### Who else reads the visit (hidden-rework, 2026-12-10)

The chat's gallery in its Info sits over the conversation, so it is part of the same visit: what
the chat may show, the gallery may show, nothing else. The conversation owns the visit
(`ConversationViewController.hiddenVisit`); others read `ConversationViewController.hiddenState`
(`HiddenVisitState`, main actor, `@Observable`) and never change it:

| API | What it gives |
|---|---|
| `isCovered(_ message: ChatMessage)` | The message (as the model has it) shows as its cover now |
| `isCovered(id:isHidden:carriesMedia:)` | The same for what is read without its whole message (a gallery item): its id, the store's hidden mark (or `ChatSummary.hiddenMessageIDs`), and whether it carries a photo, video, file or card. Covered until this visit shows it. A Hide or Unhide made here before the store has it counts |
| `shownIDs`, `mayShow` | The hidden messages this visit shows; whether a show needs no ask |
| `revision`, `lastChange` | The one change signal: `revision` bumps once per change (observe it with `MessagesObservation.track`), `lastChange` says which: `.shown` (a tap, Show All, Unhide, Hide Media off), `.coveredAgain` (a Hide here or elsewhere, Hide Media on, while something else still shows), `.closed` (the last shown message covered, or nothing hidden left in the chat: the next show asks), `.ended(.hideAgain / .background / .left)` |
| `noteGalleryItems(_:)` on the conversation | The gallery tells how every item it has loaded is hidden now, the whole set each time it reads them and an empty one when it closes: one shown and hidden again since, or gone, covers again (its quotes here too), and shown hidden items keep the chat open and its header on Hide Again |
| `showAllHidden(at:alsoLoaded:)` on the conversation | Show All from elsewhere: the conversation's own ask and motion; `alsoLoaded`, the hidden messages the caller has loaded and covered at the tap (the gallery's), show with the history's |

A reader drops anything covered in the frame the signal arrives: a viewer or Quick Look on it
closes, as the conversation's own do.

Signposts: `messages.hidden.hide`, `messages.hidden.unhide`, `messages.hidden.show`,
`messages.hidden.showAll`, `messages.hidden.cover`, `messages.hidden.media` (events),
`messages.hidden.ask`, `messages.hidden.revealMove`, `messages.hidden.coverMove` (intervals: the
ask; a cover opening or closing, from the layout to rest).

### Messages: countdowns (2026-12-09, chat-timer-plan lane)

Rules: docs/research/chat-timer-plan.md (§4, §13, §14), docs/decisions.md, "Messages: countdowns".
Code: `CountdownTimeline` (MessagesCore), `MessagesEngine+Countdown`, `CountdownReminderPlanner`,
`ConversationViewController+Countdown`, `ChatCountdownViews`, `CountdownActivities` (app).

| What | Shows when | Never |
|---|---|---|
| Hold Send: the presets (5, 10, 20, 30 min, 1 hour) | Send shows, the chat can take a countdown (accepted, not read-only), no edit under way, nothing in the tray. A pick sends at once; while the user's own countdown runs here it replaces it (owner, 2026-12-15). While someone else's runs here the presets show dimmed under one line, "Ana · 18:32 left" (whose, the time left as the menu opens) | A custom time, a date picker, a dialog or a hint; an hourly or daily limit |
| + › Countdown, and its chip above the field (`timer`, "20 min", ×) | Where + shows, under the same conditions; the chip makes Send show with nothing typed ("On in 20 min" goes). While someone else's countdown runs here: one dimmed Countdown row, its second line "Ana · 18:32 left"; a chip already up goes | With photos or files in the tray |
| A chat's row in the Messages list: a small ring and the time left ("18:42"; "1:05:00" above an hour) in place of the row's time (owner, 2026-12-14) | A countdown runs in that chat (any sender, not void). The digits tick once a second while the row is on screen, from the bubbles' own whole second; the ring fills by itself (by the minute under Reduce Motion). At its end, cancel or unsend the row's time comes back | "Now" or an ended record in the list; any tick off screen; more than one countdown (a chat runs one at a time) |
| The ring and the time inside the bubble ("18:42"; "1:05:00" above an hour) | The countdown runs; the time moves once a second while on screen; the ring fills by itself (Core Animation; by the minute under Reduce Motion) | A tick or a sound; any motion off screen |
| "Now" in the time's place | From zero until 15 minutes after it; at zero the digits cross-fade and the bubble pulses once (Reduce Motion: the cross-fade alone) | A loop, a haptic |
| The record ("Ended 9:20 PM · Ana, Leo in", "Cancelled", "Replaced") | After the settle, or once cancelled or replaced | The ring |
| "👍 I'm in", "⏳ Late", "👎 Can't" (buttons under someone else's countdown, countdown-answers-clear) | It runs and this account has not answered; a tap answers: the tapped button's emoji flies to its chip, the buttons fade (`Motion.content`; Reduce Motion: they fade). Others' answers are the bubble's chips. VoiceOver: one group, "Answer to Ana's countdown", each "I'm in, button", the emoji silent | Under the sender's own countdown; once answered (the chip and the menu change it) |
| An answer being taken in the chat (countdown-answer-pending, owner 2026-12-19) | From the tap until the bubble shows the answer: the tapped button keeps the press's tint with an accent edge and its emoji breathes (`Motion.answerWaitPeriod`; Reduce Motion: still at 60%), the other two step back to 45%; VoiceOver: the tapped one selected. Then the answer's own flight to its chip. Not shown within 8 s (`messagesCountdownAnswerPendingLimit`): the buttons come back, the tapped one's edge Coral fading over 2.5 s, the `failed` haptic | Words; a spinner; another tap taken while one waits on that message (it does nothing) |
| The first-time line over the buttons ("Ana started a countdown. Tap one to answer."), and one sweep of light across them | The first countdown this account can answer that still runs, once per account (`taught` in its settings record, every phone of it; a second phone that has not synced yet may show it once more, never a third time); people who answered before get it too. One a visit: the newest such countdown in the chat. Ends at the first answer (anywhere: bubble, card, notification) or when the chat closes after it showed | One's own countdown, an ended, cancelled or replaced one, a hidden message; a button to dismiss it; the sweep under Reduce Motion |
| The answers as the message's reactions (answers-as-reactions, owner 2026-12-15: "I liked the emojis only, like a reaction of the message can also count as a vote") | Someone answered: 👍 In, ⏳ Late, 👎 Can't, the same chips as any reaction, counted, the user's own marked. Reacting with one of the three on someone else's countdown that runs is the vote (sent as the answer); the same one again takes it back; one reaction per person, so another emoji replaces the vote. A plain 👍, ⏳ or 👎 from an older build counts as its sender's answer while it runs. The capsules travel to the chip when tapped (`Motion.content`; Reduce Motion fades). After the end, a cancel or a replace the chips stay as reactions; the record ("Ended 9:20 PM · Ana, Leo in") is the result. VoiceOver: "Ana Reyes: In", the user's own as "Your answer" | A row of words or faces under the bubble; the small faces for an answer (they mean only "seen", everybody who read it, answered or not); "thumbs up" to VoiceOver while it runs |
| Double tap on someone else's running countdown | Offers In, Late, Can't instead of the reactions | On the sender's own countdown (the reactions, as any message) |
| Message menu: +5 Min, Cancel Countdown | The sender's countdown runs; +5 Min up to three times | To anyone else |
| Message menu: Nudge | The sender's countdown, from zero until settle, while a current member answered Late or nothing: their mentions go into the composer, nothing is sent | Once it settles, or with nobody to name |
| Message menu: I'm in, Late, Can't (checked on one's own) | Someone else's countdown runs | |
| The card's headline "Ana started a countdown" (Lock Screen and expanded island) | The account has not had the moment (`CountdownIntroFile` in the App Group) and the card can be answered, not yet answered, with the words | One's own card, an answered one, at "Now", without the words |
| The card's "👍 I'm in", "⏳ Late", "👎 Can't" | While it runs, always; the chosen one filled with the icon's gradient, the others an outline | At "Now" (`z == 1`) |
| A card's answer being taken (countdown-answer-pending, owner 2026-12-19) | From the tap (the answers are toggles, drawn on at once by iOS): the tapped answer held (a wash of the chosen gradient's colors under a full edge of them, bold words, its emoji larger, sunk as pressed); as soon as Plain has the tap, a thin bar of the icon's color fills along its foot from empty by itself and the other two step back alike (the whole capsule at 45%); VoiceOver: the tapped one selected. When Plain has taken it, the chosen fill (the card's own change). Refused: the answers as they were, the tapped one with a Coral wash, a Coral edge and a Coral `exclamationmark.circle.fill` in place of its emoji for 2.5 s | Words ("Sending…"); a spinner; a tap taken while one waits on that card (it does nothing); the wait outliving Plain's work on it |
| The notification's In, Late, Can't | A countdown's own row while it runs by the sender's clock; they answer without opening Plain, on a locked phone too (as Reply) | On a request's message |
| The reminder at zero (Time Sensitive; "Abe: I'm on", "Now"; the sender's "Now · Ana, Leo in" with Nudge) | This account answered In or Late (or sent it) and the countdown still ran when Plain last looked; it shows even while Plain is open | For Can't, no answer, a request, a hidden message's words |
| The Live Activity (Lock Screen, Dynamic Island) | In, Late or the sender, started while Plain is in front; at most two, the soonest ends; ends 15 minutes after zero, at Can't, cancel or unsend. Label and names only with Show Previews Always and a message not hidden | Plain asking to turn Live Activities on |
| Mentions on a countdown message | A group countdown message whose words mention members: they ride on the message, stored and sent as on any group message (lead ruling 2026-12-11) | Dropped when a countdown is attached |
| Mentions on a countdown change (+5 Min, Cancel Countdown) | Never: a countdown change carries no mentions, even while the composer holds them (lead ruling 2026-12-11) | `mentions` or `mention_ranges` on a change, or pings from it |

Signposts: `messages.countdown.attach`, `.send`, `.answer`, `.extend`, `.cancel`, `.nudge`,
`.reminder`, `.activityStart`, `.activityEnd`, `.zero` (events); `.answerPending` (interval from
the tap to the answer shown, "taken" or "refused"; event "ignored" for a tap while one waits).

### Site Comments: mentions of friends (2026-12-10, comment-mentions lane)

Rules: docs/decisions.md, "Site Comments: mentions of friends"; docs/research/comment-mentions-design.md
(§1.6 the field, §2.1 the page, §3 the tap, §5 states, §1.4a the list). Always on: no flag
(owner, 2026-12-11). An older server (no `mentions` in its answers) shows none of it.
Code: `MentionFieldController` (shared with chats), `SiteCommentsField`, `SiteCommentsComposer`,
`SiteCommentMentions`, `SiteCommentText`, `CommentMentionRoute`.

| What | Shows when | Never |
|---|---|---|
| The strip of friends (above the field) | Signed in, the thread takes mentions, `@` at a word's start, an eligible friend matches: a friend with an active DM, not blocked, under 5 cards from this phone in 24 hours, not already in the field | Signed out, banned, read-only, while posting; once 5 people are in the comment; a pending request or a group-only member |
| A picked name in the field (one unit, accent) | Its words are exactly the name it was picked as and the person is still eligible | Once edited: the whole name goes; a person no longer eligible: plain `@handle` |
| The page capsule (above the field) | At least one name in the field and the page passes the rules (`https`, cleaned as for sharing, at most 2,048 bytes, the comment's host, whole in 3 lines at the current width and text size) | No mention; a private tab; a page that fails (the friend gets the site's home then); after `xmark`, for this draft |
| A mention in a comment (semibold, accent) | The server returns it for that comment | After its friend used Remove My Name; on an older server |
| The "you" wash behind a name | The reader's own mention | Anyone else's |
| Remove My Name (comment menu; incoming card menu) | A signed-in reader the visible comment mentions; an incoming mention card | Outgoing cards; someone else's mention; a deleted comment |
| The opened-at tint | The sheet opened from a mention tap or a shared comment: that comment's ground holds the accent, then fades | Any other open |
| Passport: Your Name in Comments (row right after Blocked; value "None", the count, blank while it loads) | Signed in and this phone ready; also on the ban notice, above Sign Out | An older server (its 404): no row |
| Its list: rows (site, "@ana · 2h"), Remove My Name on a swipe and in the row's menu, a tap opens the comment | Every comment readers see with this account's name now, newest first; the spinner after 0.3 s; "Couldn't load." with Try Again; "No comments show your name." when empty | Held, removed or deleted comments, a banned author's, a block either way |
| Passport: Sites (second row in Add Friends' card; value the site, or how many) | The account claims a site, or claimed one in the last 30 days | No claims, signed out |

Signposts: `comments.mention.suggest` (interval), `comments.mention.pick`, `comments.mention.send`,
`comments.mention.open`, `comments.mention.remove`, `comments.mention.unsend`, `comments.names.list`
(intervals unless marked), `comments.mention.leaveOutPage` (event: the page capsule's `xmark`).

### Messages: mentions (2026-12-09, group-mentions lane)

Rules: docs/decisions.md, "Messages: group mentions"; docs/research/group-mentions-design.md.
Code: `MentionSuggestions`, `ChatComposerView+Mentions`, `ComposerMentionList`, `MessagesCore/Mentions.swift`.

| What | Shows when | Never |
|---|---|---|
| The suggestions (above the field) | A group, the field writable, the caret right after `@` at a word's start and at most 32 characters, something matches; up to 4 rows, then they scroll | A DM; a read-only chat; inside a name already picked; after a line break; in an address; once 32 names are picked; after Escape for that `@` |
| A row | A current member, not the user, not someone blocked; their picture, name, @username | Someone who left |
| A picked name in the field (semibold, accent) | Its words are exactly the name it was picked as | Once edited: plain text |
| A mention in a bubble (semibold; accent on others' bubbles) | An accepted range naming a current member | In a DM; a person who left (plain words); quotes, earlier versions, the list's line |
| The current name in place of the sent words | The words named that person when the message came | Words that did not (they stay as sent) |
| `@` in a list row | A group with an unread mention of the user or reply to them | A DM; once read |

Signposts: `messages.mention.suggest` (interval), `messages.mention.pick`, `messages.mention.open`
(events).

### Messages: a chat's Info and its gallery (2026-12-10, chat-gallery lane)

Rules: docs/research/chat-gallery-design.md. Code: `ChatInfoViewController`, `ChatInfoRows`,
`ChatGalleryRules`, `MessagesEngine+Gallery`.

| What | Shows when | Never |
|---|---|---|
| Info (a tap on the header's picture or name) | Every chat, DM or group, every state | |
| The chat's header: Back, then the picture and name (the button to Info) right after it, leading | Every chat, every width (owner, 2026-12-18; docs/research/chat-details-design.md): Back draws its chevron's width and its tap target reaches into the margin before it (44 pt) | Centred between the sides |
| The bar's ••• (opposite Done) | A chat: Report…, Block (a DM), then Leave Group (a group, where groups can change) or Delete Conversation (a DM), red and last, with their confirmations | |
| A group's Group Name row and Members row | A group (the name: any current member); Members opens every member, Add People (admins) and Remove (admins, by a swipe or a hold) | A DM |
| Mute, Hide Media (one row of tiles under the header, filling the width: symbol over word, a lifted card) | Mute in every chat ("Muted" on the accent's wash with the filled bell while muted, a tap unmutes; a group's Mute menu says, above its choices, that mentions still come through); Hide Media in every chat but Plain Team's help chat, which has nothing to hide (the accent's wash and the filled eye while on; a switch to VoiceOver). No line under them (chat-details-design, 2026-12-18) | A footer explaining Hide Media; a dimmed tile |
| The bar's title | Nothing at rest; the chat's name once the header's name has scrolled under the bar (crossfade) (chat-details-design, 2026-12-18) | "Info" |
| The tabs (Media, Links, Files) | Every chat but Plain Team's help chat; under the sheet's bar once the list scrolls past them. In the help chat Links alone (and Media or Files only while it holds something), shown as that tab's heading, not a switcher (lead, 2026-12-15) | A count or a badge |
| A tab's items | Everything of its kind the chat would show: pinned first ("Pinned"), then by month, newest first; a page at a time | Unsent, deleted or cleared messages; notices |
| Empty tab | Its symbol and one line: "No photos or videos", "No links", "No files" | In a Hide Media chat before Show All; in a gallery of one tab (the help chat): nothing at all, no heading, line or spinner (design lead, 2026-12-15) |
| An item the chat's visit covers (marked, or Hide Media and it carries media; not shown in this visit) | Absent | A blurred or covered tile, a count, a name; a decode or prefetch |
| Show All row (`eye.slash`, Show All) | At the top of a tab while something loaded in it is covered, or while Hide Media is on; it fills the tab when nothing shows. Show All shows what is loaded at the tap (the chat's history and the gallery's items), asking once per visit; pages read later come covered | A count, a picture, an empty line |
| Hide Media on with some of the chat's media shown (a tap on a cover, or Show All before a new arrival) | The shown items are listed; the Show All row stays above them (lead, 2026-12-10) | The row hidden while something of the chat is still covered or Show All has not run |
| An item's menu (a hold) | Pin or Unpin, Show in Chat, then Save (media here), Copy Link (links), Share (here), then Undo Send (own, in its 2 minutes) and Delete for Me (every item: its whole message goes from this account, as from the chat's menu; the tile or row leaves, the tabs and months follow; signpost `messages.deleteForMe` "gallery") | A plain Delete; a confirmation |
| The pin's mark | On a pinned tile (top-trailing, on a scrim) and row (trailing) | |
| A tap | Media: the viewer, paging the gallery's order; not here: the download. Link: Info closes and the chat opens it as its bubble does (a card: Post View; else a tab). File: Quick Look, or the viewer for a photo or video; not here: the download, then it opens | |
| An action on an item (a tap, the menu's, Save, the viewer's Save and Share) | Through one gate: at once on the item as listed when Info has the chat as it is; while a change it has not taken in, or a read again, is due, the gate reads that one item from the model (its message alone, off the main thread, so the wait never grows with what is loaded; signpost `messages.gallery.gateHold`) and runs the action on it as it is now; a change the model publishes during that read reads it again (three at most, then refused). Gone, covered, or Info closed by then: nothing happens (review code-10, code-11, lead) | An action on an item already unsent, deleted or covered |
| Share's sheet | Anchored to the item's cell where it is when the sheet opens (brought on screen if it scrolled away); its row gone, nothing opens | An anchor taken when the menu opened |
| The chat going while Info shows it (deleted, left) | One teardown: the hold menu, what is open over Info, every decode and page read, the held actions; the list empties (independent review 7) | Anything of the chat still open, decoding or acting |

Signposts: `messages.gallery.open`, `messages.gallery.page`, `messages.gallery.decode`,
`messages.gallery.scroll`, `messages.gallery.links` (intervals); `messages.gallery.tab`,
`messages.gallery.pin`, `messages.gallery.unpin`, `messages.gallery.openItem`,
`messages.gallery.showInChat`, `messages.gallery.showAll` (events).

### Messages: group photos (2026-12-09, group-photo lane)

Rules: docs/decisions.md, "Messages: group photos". Code: `GroupPhotoControl`,
`MessagesEngine+GroupPhoto`.

| What | Shows when | Never |
|---|---|---|
| A group's photo in an avatar (list row, pinned tile, search, the header, Info, Send in Plain, the Share sheet, a notification) | The group has one, this phone has fetched it, and this account accepted the group | In a request (the glyph until Accept); for a DM (the person's own photo) |
| The group glyph on its wash | A group with no photo, as before | |
| The picture as a button with a camera badge on its corner (Info; VoiceOver "Add Photo" / "Change Photo") | A group, to any current member (admin or not), while the group takes changes; the badge hides while a change is on its way (chat-details-design, 2026-12-18: the words under the picture split it from the name) | A DM; a group this account left or was removed from; a group that can't be verified; the words printed |
| Choose Photo, Take Photo | The menu, always (Take Photo only with a camera) | |
| Remove Photo | The menu, while the group has a photo | With none |
| The picked photo (for Remove Photo, the photo that goes), dimmed, with a spinner | From Choose in the crop circle (or Remove Photo) until the group has the change or it failed | Afterwards |
| The photo menu, enabled | No change is on its way | While one is (one at a time) |
| "You're offline. The photo didn't change." / "Couldn't change the photo." | Under the picture after a change that could not be sent, until the next try or the sheet closes | A toast or an alert |
| "The photo changes once it's sent." | Under the picture when a change is still on its way after 20 s, until the next try or the sheet closes | When it failed or landed |
| "Camera is off for Plain. Turn it on in Settings." / "Camera is restricted" | Under the picture after Take Photo while iOS has the camera off for Plain (said no before) or Screen Time restricts it; iOS asks at the tap the first time instead. Until Take Photo is tapped again, a photo is picked or a change is sent. A change's failure or wait line takes its place while there is one | A toast or an alert; Settings as a button |
| The Group Name row (Info) | A group, to any current member | A DM; a group that takes no changes |
| "… changed the group photo." / "… removed the group photo." | Once in the conversation, where it happened; several in a row by one person as one line | For the same photo sent again; as unread; as the list's preview |
| Add People, Remove, admin marks | Admins only, as before | |

Signposts: `messages.groupPhoto.menu` (event), `messages.groupPhoto.load`,
`messages.groupPhoto.crop`, `messages.groupPhoto.set` (intervals).

### Messages safety (2026-12-05, msg-safety lane)

Rules: `docs/messages-moderation.md` §4.3, §5, §7.4; placement §5 and §8. Code: `FeatureUI/MessagesSafety/`.

| What | Shows when | Never |
|---|---|---|
| Report… (message menu) | A message someone else sent, received on this device with text, a card, media or a file, under 30 days old (its evidence is kept 30 days) | On own messages, unsent or unreadable ones, or older ones (nothing could be verified) |
| Report…, Block @x (a group member's row, hold) | A member who is not the user, in Info's member list; before Remove (admins). Report… chooses their latest message or group line (a new name or photo whose envelope is kept) in the group (none: "No messages to report." and Block) | On the user's own row |
| Report…, Block @x (the who-reacted card, a tap on a row) | Someone else's named row. Report… sends the reaction itself, its emoji the content, chosen; one this device kept no envelope for (before the update, or over 30 days) shows "No messages to report." and Block | On the user's own row (a tap takes the reaction back) and the row for people the store cannot name |
| Report…, Block @x (a People Nearby row's •••) | Someone listed nearby (a blocked person is never listed). Report… sends what the row showed (username and name, the sheet's first row, always checked) and chooses their latest message in the conversation with them, if any; a stranger with none sends the profile alone | Once blocked (the row leaves the list) |
| Report sheet | "What Plain gets" first: the reported ones with a filled check, then "Show Nearby Messages" ("Hide Nearby Messages" once open), which lists the context (10 each side, 40 items at most, an edit counting as an item) in place, each with a plus (a tap reports it too); the footer says it in numbers ("Plain gets this message and 10 messages near it, so it can see what happened. Tap a nearby message to report it too."). Then "Why are you reporting this?" with the categories, none picked at first. The last reported one can't be unchosen. Note (optional, 280). "Block @ana" switch while exactly one person is reported and not blocked; under it "Plain reads every report within 24 hours." Send is enabled with a category. Sending: a spinner in Send's place, Cancel stays, swipe-down off | No step two, no second confirmation: the preview is the confirmation |
| Report sent | "Report sent. Thank you." with a check that lands (`success`), or "The report sends when you're back online." with a clock; "@ana is blocked." under it when a block went with it; the sheet closes after 0.9 s (under VoiceOver it waits for Done). A block sent with it that failed keeps the sheet up: "Couldn't block @ana." with Done and Block | A count, a status for later (phase 1 has none) |
| Report over the limit | Send disabled, the footer says "You can send more reports tomorrow. You can still block.", and the switch becomes a Block button | Retry |
| Report with nothing to send (a person with no reportable message) | "No messages to report." with Block | Send |
| Block @ana (menus) | Confirmed: "Block @ana?" / "They can't message you or add you to groups. They aren't told." Then `success` once the server answers. Unblock @ana (when blocked) acts at once | A toast; telling the blocked person |
| Passport → privacy rows | Blocked ("None" or the count), Your Name in Comments (its own row), Read Receipts ("On" or "Off"; opens a sheet with the switch), Notifications ("Not set up" until iOS has asked, then "On", "Delivered Quietly" or "Off"; opens a sheet with Turn On Notifications while not asked, else Open Settings) | A "who can add me" choice (`FixedChoices.messagesRequestsFromAnyone`) |
| Blocked list | People A to Z with Unblock (button and swipe). The row leaves at once; a refusal brings it back with "Couldn't unblock." Empty: "No one is blocked." | A confirmation for Unblock |
| Blocked list's row | Each blocked person: their name, "@username" under it when they have a name, and Unblock trailing (a swipe left Unblock too; VoiceOver: the row read whole, Unblock its action). After a refused unblock the row is back where it was with "Couldn't unblock." in place of the username, and the failed haptic, until the next Unblock | A picture; a tap on the row (only Unblock acts) |
| Blocked list's footer | Under the rows, while anyone is blocked: "Blocked people can't message you or add you to groups. They aren't told." | On the empty list |
| Blocked list while it loads, or fails | Loading: nothing (no spinner). A failed read: "Couldn't load blocked people." with Try Again. Banned meanwhile: the ban notice | A raw error |
| Blocked list's Back / Done | Back when pushed from the Passport; Done when the list is a sheet of its own | |
| Ban notice | In place of all of Messages while `bannedRule` is set: "Your account was closed", "Reason: <rule's title>.", then the ban's notice ("You can't use Messages or post comments. Your comments are hidden.", its appeal, Notices), or "Think it's a mistake? Ask for a Review" on a server without Notices; Your Name in Comments, Sign Out, Delete Account | Anything else of Messages; the rule's number |

### iCloud sync (2026-12-03, sync lane)

No sync UI in any normal state: no switch, no status, no spinner. The system's iCloud switch for
Plain is the only off switch (owner, 2026-12-03). Three things show only because of sync (the third, On Other Devices, is in the tabs menu, section 5):

| What | When | Why |
|---|---|---|
| "iCloud is full, so Plain can't sync. Free up space in Settings." (toast) | iCloud refused a save for want of space; once per launch | The one sync state the user must act on, and only they can. |
| "History is also cleared on your other devices using iCloud." (in the confirmation of Clear History and Data and of History's Clear) | while sync runs | A clear reaches every device, as Safari says in the same place. |

## 7. When states overlap

Several states can hold at once. The one higher in this list decides a control; the lower ones
apply only to what it leaves open.

1. **A system alert from the page** (a JavaScript dialog, sign-in, a permission): it takes every
   touch until answered. Nothing else changes.
2. **Sheet** (Settings, History, Archive, Downloads, Favorites): the page and its bar wait under it.
3. **Gallery**: its own bar; the page's bar, toast and gestures are off.
4. **Search field open**: the bar hides; bar gestures are off.
5. **Find on Page**: the system find bar replaces the page's bar; bar gestures are off. Pull to
   refresh follows the page underneath (off in the reader).
6. **Reader**: reader items in the page menu (§4); pull to refresh off; Back closes the reader.
7. **What the page shows**, first match wins: crashed → waiting to resend a form → failed → loading
   → loaded. Crashed, resend and failed have the same main button, Reload. A typed or
   pasted address whose site can't be found is not left there: Plain opens the site it surely
   meant (a toast says so), shows the "Did you mean" page (the likely sites as rows, Search for
   what was typed, Reload), or searches (a toast says so); while it checks (at most 1.5 s) the
   page the load left stays. Offline, a site that can't be found says "You're offline.", and the
   page loads again by itself once the device is back online (while the person flies the lost page it
   waits: "You're back online." and Open Page). A page that could not be reached
   (`LoadFailure.isUnreachable`) has Play Instead under Reload and the paper plane behind the sentence, where
   there is room for it (`LostPageLayout`; docs/decisions.md, "The lost page"). In a run a tap anywhere is
   the plane's and the buttons are away; after it Play Again takes Play Instead's place, also beside Open
   Page. Failed for
   want of the network while cellular data or Wi-Fi is off for Plain: "Wi-Fi is off for Plain." when
   the network path reports Wi-Fi denied (the WLAN switch some regions have), else "Cellular data is
   off for Plain." (the path reports cellular denied, or cellular is restricted for Plain and there
   is no Wi-Fi), with Open Settings, and Reload under it; when the block clears while that tab is
   on screen, the page reloads by itself.
   Blocked by Plain's pages list (WebKit 104): "Plain's ad and tracker blocking stopped
   this page." with Go Back (to the page the load left, or as Back) and Open Anyway under it, or Open
   Anyway alone; no Reload. Open Anyway remembers the site and loads the page.
   Loading, before the tab's first page has painted: the tab's own ground, private's black or Plain's
   paper, never white (`PageGround`). Later pages: the page before stays until the next one paints.
   **Stop** ends a load without an error page. Stopped before the new page committed: the tab
   stays on the page it was showing, with that page's address and controls; a tab that had no
   page goes back to Start. Stopped after commit: the partly loaded page counts as loaded, with
   its own address. The bar and the address follow the tap at once, whatever WebKit does.
   The page on screen keeps typed text and its place, also when WebKit can't end the load itself
   (`WebViewPool+Stop.swift`).
8. **A fold, an unfold, a split or the side pane** changes a pane's size: each page on screen
   then follows its pane (desktop when its shorter side is at least 600 pt, else mobile; on an
   iPhone, the Duo's two screens included, always mobile, as Safari, so a fold changes nothing
   there and reloads nothing) once the
   change has settled for 0.45 s, by a reload under its own picture that keeps the scroll place.
   A page keeps its mode, without asking, while anything would be lost: typed text, a changed
   choice or a focused field, a form result, media, picture in picture, fullscreen, camera or
   microphone, a download, Find, a translation. Its next navigation gets the new mode. Hidden
   tabs follow when they come back on screen. Desktop Site chosen for the site wins over all of it.
   (docs/decisions.md, "Desktop or mobile across the fold"; "Duo inner screen: the site Safari gets".)
9. **Typing in a page's form** is not editing the address. The keyboard brings the whole bar
   back (from the pill or hidden), then covers it; the bar
   comes back when the keyboard leaves. Bar gestures need the bar on screen, so they wait.

## 8. State matrix

Rows are states, columns are controls. Cells use the terms in section 2. A state not listed
combines its base state with the rows that modify it (for example, private + loading). On the
phone bar the Tabs slot column is the grabber (§3), with the page sheet's Show All Tabs beside it.

| State | Back | Fwd | Tabs slot | New Tab | More | Swipe up | Bar swipe | New Tab card | Pull to refresh, the pill's Reload | Progress | Start screen |
|---|---|---|---|---|---|---|---|---|---|---|---|
| First run (no tabs, keyboard up) | — | — | — | — | — | off | off | — | off | — | ✓ (behind the field) |
| Launch with a last tab, picture standing in | as the saved tab | as the saved tab | as the saved tab | ✓ | ✓ | waits for the tab | waits for the tab | — | off | — | — |
| First run, field closed | — | — | — | — | ✓ | ≠ bump | ≠ rubber-band | — | off | — | ✓, Search button, Private Tab shortcut |
| No tabs, some closed or archived | — | — | — | — | ✓ | ≠ bump | ≠ rubber-band | — | off | — | ✓ + shortcuts (Reopen Closed Tab, Archived Tabs) |
| One empty tab, others ≥ 1 | — | — | Tabs | Duo: ✓; phone bar: — (More's chip) | ✓ | gallery (its New Tab card among the others) | neighbours | when last | off | — | ✓ |
| One empty tab, no others | — | — | Tabs (gallery: its New Tab card) | Duo: ✓; phone bar: — (More's chip) | ✓ | gallery (its card) | ≠ rubber-band | ✓ | off | — | ✓ |
| One page, no others | ✓ / dim | — / ✓ | Tabs (gallery: its card) | Duo: ✓; phone bar: — (More's chip) | ✓ | gallery (its card) | ≠ rubber-band | ✓ | ✓ | while loading | — |
| Several tabs | ✓ / dim | — / ✓ | Tabs | ✓ | ✓ | gallery | neighbours | when last | ✓ | while loading | — |
| Private only (one private page) | ✓ / dim | — / ✓ | Tabs (private gallery: its card) | ✓ | ✓ | gallery (its card) | ≠ rubber-band | ✓ (private) | ✓ | while loading | — |
| Private + regular | ✓ / dim | — / ✓ | Tabs | ✓ | ✓ | gallery (this list) | within this list | when last in this list | ✓ | while loading | — |
| Page loading | ✓ / dim | — / ✓ | as above | ✓ | ✓, Stop | as above | as above | as above | ✓ (Stop in the pill) | ✓ | — |
| Page failed / offline | ✓ / dim | — / ✓ | as above | ✓ | ✓, reduced (§4) | as above | as above | as above | off (Reload) | — | — |
| Crashed page | ✓ / dim | — / ✓ | as above | ✓ | ✓, reduced (§4) | as above | as above | as above | off (Reload) | — | — |
| Reader open | ≠ closes reader | — / dim | as above | ✓ | ✓, reader items (§4) | as above | as above | as above | off | — | — |
| Find open | bar replaced by the find bar | | | | | off | off | — | as the page (off in reader) | ✓ | — |
| Waiting to resend a form | ✓ / dim | — / ✓ | as above | ✓ | ✓, reduced (§4, as crashed) | as above | as above | as above | off (Reload) | — | — |
| Typing in a page form | under the keyboard | | | | | waits | waits | — | — | ✓ | — |
| Editing the address | bar hidden | | | | | off | off | — | — | — | on Start |
| Page menu open | system menu covers | | | | | off | off | — | — | ✓ | — |
| Gallery open | page bar hidden; gallery bar instead | | | | | ≠ (gallery: swipe a card up closes it) | off | — | — | — | — |
| Archive has items / empty | | | | | | | | | | | Archived Tabs shown / hidden (§5, §6) |
| Recently closed empty / not | | | | | | | | | | | Reopen Closed Tab hidden / shown (§5, §6) |
| Downloads list empty / active / has rows | | | | | Downloads hidden / shown "1 in progress" / shown | | | | | | toast on finish |
| Duo outer (system vertical bar) | dim when none | dim when none | per table, dim instead of hide inside Page | ✓ | ✓ | same | same | same | same | same | same |
| Duo inner and iPad (top bar), single pane | always shown; dim when none, on Start too | always shown; dim when none, on Start too | the rest as Duo outer | | | off (up from a top bar's address hides the controls; Tabs and the strip are at hand) | pill, sideways | | | | |
| Tab Layout Above | | | | | | | | | | | the tab row shows under the top bar's controls, on its band, one tab too (D7 A, owner 2026-11-30; `FixedChoices.tabRowShowsWithOneTab`): it is part of the bar, so it never comes or goes as tabs open and close, but for the last: with no tabs there is no row and no empty band (2026-12-22). The tabs share the row's width equally down to 140 pt, then it scrolls. A split is one entry, one tab's width (owner, 2026-12-01: "the tab bar tabs should also only take one tab space on the bar on top"): both sites' icons joined side by side, then the focused half's title; "+N" counts it once |
| Tab Layout Above, private (wide) | | | | | | | | | | | the row lists the shown mode's tabs only, on the band's Coal; no switch on it (owner, 2026-11-28: the switcher's Private \| Tabs is the mode control). A change of mode changes the list at once under the ink, or crossfades it in place; nothing slides. A split shows one mode: a tab of the other kind takes the whole window, and the split stays one entry in its own mode's list; an empty pane beside a private page is private (its field types into a private tab). Open in Other Pane is offered only for the window's own mode. |
| Duo split | per focused pane | | | | | | | | | | Open in Other Pane shown; Close Tab acts on the focused pane and ends the split: the page left takes the whole window, never an empty pane or an empty tab in the closed one's place (owner, 2026-11-29). Another tab chosen shows alone; the split stays one entry in the list and a tap on it brings it back. The entry has one close button while the split is on screen (strip; the sidebar's row always): Close Split, both as one close (owner, 2026-12-01; replaces each half's own button of 2026-11-30, whose per-half close stays in the menu). A tap on the entry shows the split with the half used last focused; it drags as one entry. The entry's menu: Separate Tabs, Swap Sides, Close for each half, Close Split (both as one close, one Reopen), Close N Other Tabs (keeps both halves) |
| Side tabs, Rail or Expanded | the skinny bar: the toggle, Back, Forward, the pill | | the toggle: shows or hides the sidebar; long press for the tabs menu | | | off (up from a top bar's address hides the controls; the sidebar is the switcher) | neighbours | when last | | | the sidebar shows in landscape and portrait from the first tab (`FixedChoices.sidebarShowsWithOneTab`, owner 2026-12-01) unless its toggle hid it; see "The sidebar" below |
| Book pose | as the pane's state; pills and toasts avoid the fold | | | | | | | | | | |
| Phone bar (every iPhone but the Duo, upright or on its side) | as Page | — / ✓: joins Back's capsule; its place waits while a finger is on the bar | as Page | —: the page sheet's New Tab chip, the tabs menu (More's long press), the card, the switcher's "+", ⌘T | ✓ (New Tab chip first, on a page and on Start; Show All Tabs beside it while the switcher has a card) | same | same | same | same | same | same |
| Phone landscape (compact height) | the phone bar; no side tabs | | | | | | | | | | |

Notes:
- More carries none of the tabs items (§4): New Private Tab is the start screen's shortcut, the
  tabs menu's and the switcher's; Reopen Closed Tab and Archived Tabs are in the tabs menu and the
  start screen's shortcuts.
- "✓ / dim" for Back: shown, dim when there is nothing to go back to. "— / ✓" for Forward:
  hidden in place, shown once there is somewhere forward (dim instead in the Duo's vertical bar and the wide top bar).
- "bump": the page lifts slightly, rubber-bands back and plays the "nothing there" haptic.
- A popup or link-opened tab on its first page: Back is enabled and closes the tab, returning to
  its opener. The edge swipe back does the same, so button and gesture agree.

### The sidebar (Tab Layout Left or Right)

Where it shows: wherever Tab Layout applies and the rail leaves a page of at least 600 pt
(`DuoLayout`): the Duo's inner screen in landscape and in portrait. A narrower window shows the
strip and keeps the setting.

| Control | Shows when | Why |
|---|---|---|
| The rail (site icons) | Left or Right in effect, with any number of tabs, none too (New Tab is its first row), unless its toggle hid it (2026-12-01; `FixedChoices.sidebarShowsWithOneTab`) | The skinny bar's tab half: New Tab, the mode, All Tabs and More live in it, so it never comes or goes as tabs open and close, as the row does for Above (D7 A). Until 2026-12-01: the tab list. A window with one tab from the start has nothing to switch to, so the page has the whole width; a list that is already there does not vanish when tabs close (owner, 2026-11-29). Before: one tab has nothing to switch to, so the page has the whole width (owner, 2026-11-27: "if I have one tab, the whole bar shows, and this looks weird"); the same rule as the strip. It comes in from its edge with the second tab and leaves with the last but one. New Tab is then the bar's "+", as on every page; the Tabs button opens the switcher, as on any page with one tab. |
| A tab's plate | the row: the tab on screen only; the sidebar's titled rows: every tab | In the row (Tab Layout Above) one plate, the tab on screen: a solid card ringed in Lagoon with its ×; the others flat on the band, a hairline between two flat tabs, a faint plate under a press or the pointer (owner, 2026-11-30: "the tabs should be on the bar and thats it"). In the sidebar's titled rows each tab is its own shape: the one on screen the card, the others a veil with a hairline (owner: "non-selected tabs [...] are just part of the whole bar"). In the rail the tile is the shape. |
| New Tab (first row) | only while the bar has no "+" (principle 8): always beside the skinny bar | One New Tab on screen. A long press offers the other kind. Reads New Private Tab while private. |
| The footer (under a hairline, above Show Titles) | always | What left the skinny bar (owner, 2026-12-01). **Private**: a switch row (`sideTabs.private`), on while private (`plain.private.fill` on a tile of Coal's ink, `.selected` for VoiceOver); a tap does what the switcher's other side does: that mode's entry seen last (a split as a split), else a new empty tab of it with the field up; nothing in the mode left changes. **All Tabs**: the switcher on the shown mode; its long press the tabs menu (Reopen, Archived, New Window, Close Tab, Close Other Tabs, Close All). **More**: the page sheet, from the row (Settings, History, Find, Share...). A footer action closes a drawer first. |
| Edge swipe from the sidebar's edge (leading for Left, trailing for Right, mirrored in right-to-left) | the sidebar is hidden, nothing else holds the screen, and the page has no history that way: Left, nothing back (no Back, no opener to return to); Right, nothing forward | Owner, 2026-12-01: "swiping from the side the tabs pane is on should show it", then, asked whether Back or the sidebar wins the edge: "Go back". The edge is the page's history first, exactly as without the sidebar (WebKit's swipe back or the opener swipe; WebKit's swipe forward); only where that way is empty does it show the sidebar, which is where a swipe would otherwise do nothing. There the side pane's swipe on the same edge (Right) waits for it. It follows the finger 1:1 (Hidden, Rail, Expanded) and springs as the sidebar's drag; a swipe on the sidebar toward its edge hides it again. The toggle on the bar always shows it. |
| A New Tab's row | every empty tab of the shown mode, a row like any tab's: "New Tab" with a neutral magnifier on its tile (private: the private mark) | An empty tab is a tab (principle 7). The strip lists it the same way. |
| Show Titles / Hide Titles (last row) | the rail may widen: not during a split, a book pose or with the side pane open | Where Expanded can't rest, a control that does nothing would be noise. A drag on the sidebar does the same. |
| Titles and close buttons | Expanded | The rail has room for the tile only; there Close Tab is in the tab's menu (and VoiceOver's actions). |
| A tab's menu (a row here, a tab in the strip) | always: Open in Other Pane (a split can show, the tab is not already the focused one alone), then Close Tab and Close N Other Tabs (the list has another tab it would close) | The same Close Other Tabs as every surface: the rest of the shown list, never the other mode; a split entry's menu has it under its two Closes and keeps both halves. It asks with more than one. |
| The mode (no label row) | the footer's Private switch only (2026-12-01); no header | Owner, 2026-12-01: "private mode can be toggled from the side menu where the tabs are" (the switch, not a label). Before, owner, 2026-11-28: "keep the main interface clean." The list shows the shown mode's tabs only, from that mode's second page tab; the tab switcher's Private \| Tabs changes the mode (from the sidebar layout: the tabs button's long press → Show All Tabs, ⌘⇧\\; the pinch in summarizes since 2026-12-02). While private the whole column is Coal, drawn dark, and New Tab reads New Private Tab: that is how the sidebar says it. A "Private" header was left out: the column's Coal and the pill already say it, and a row that only labels is the chrome the owner asked to remove (docs/research/private-mode-edges.md, revision 2). |
| The mark on a tab | the focused pane shows it (Lagoon tint and ring); a split's other pane shows it (outline) | One strong mark: the tab the bar acts on. |
| A split's row | two tabs that are side by side, on screen or not: one row, as tall as any row (owner, 2026-12-01: "the side view tabs should also only take the same space as a single tab"): both sites' icons joined side by side (in the rail too), the focused half's title, one mark around the row, one close button (Close Split) | The pair is one thing to go back to. A tap shows the split with the half used last focused; it drags as one row. Its menu: Separate Tabs, Swap Sides, Close for each half, Close Split (both as one close, with the Reopen toast). |
| Combine: a tab dragged onto another row | a split can show (`canOpenInOtherPane`), both rows are single tabs, the finger in the row's middle half (`FixedChoices.sidebarCombineBand`) for `sidebarCombineDwell` (0.2 s); Rail and Expanded, Left and Right, regular and private (the list is one mode and the window's profile) | Owner, 2026-12-02: "hover a tab over another one and make them one split session". Armed, the row takes the Lagoon edge and its tile steps into the left half of a split's joined icons beside a dashed slot (a tick); the rows hold still while the finger is onto one. Let go: the row's tab keeps its place on the left, the dragged one joins on the right, focused, and the split shows (the page on screen narrows to its pane while the other slides in; a drop). Between rows (the quarters above and below) the drag reorders as before. A split's row, or a split dragged, refuses: no-drop badge and one bump. A drop before it arms changes nothing. ⌘Z separates them again. |
| Separate: pinch apart on a split's row | the sidebar shows a split's row | Owner, 2026-12-02: "some other gesture to split them back into individuals". The right icon follows the fingers to the row below; 28 pt of spread (`sidebarSeparateTravel`) arms it (a firm tap; a tick back). Let go armed: two rows, the left in the row's place; on screen, the focused page keeps the window. Not a drag of one half (the rail's row is only the joined icons, and the split drags as one) nor a swipe (the sidebar's own horizontal drag resizes and hides it). The menu's Separate Tabs stays. ⌘Z rejoins them. |
| Combine and separate in the strip (Tab Layout Above) | as the sidebar's two rows above, along the row: a tab's middle half is onto it; the quarter the finger came in by holds the tab still, the far quarter reorders past it | 2026-12-02 (stripsplit). Armed, the tab takes the on-screen plate's Lagoon ring with the joined icons and a dashed slot; the split's entry takes its place in a cross-fade. A pinch apart on a split's entry parts its icons; let go armed, the left tab in the entry's place and the right one beside it. The menus stay. |
| Expanded as a drawer | portrait: over the page and the bar's leading end; a tab picked, a touch on the page or the address field closes it | No page or bar fits beside 260 pt there. Landscape docks it beside the page. |

A site icon replaces the tab's letter once the site has one; a site without an icon keeps the
letter (docs/decisions.md, "Site icons"). Private tabs' icons are never stored.

## 9. What Safari and Arc Search do

| Finding | Source | Used for |
|---|---|---|
| Safari's Compact bar is Back, page menu, field, Reload, More, with **no Tabs button**; the tab overview is a swipe. Compact is not offered on iPhone Duo. | [Apple: Browse the web](https://support.apple.com/guide/iphone/browse-the-web-iph1fbef4daa/ios), [Apple: Change the layout](https://support.apple.com/guide/iphone/change-the-layout-ipha9ffea1a3/ios) | A tabs button is not required on screen at all times. Plain shows it only when there are tabs to switch to. |
| Safari 26 Compact: Back only; tapping it splits into Back and Forward. "Before, there was no forward button option." | [MacRumors](https://www.macrumors.com/2025/06/23/ios-26-beta-2-safari-design-change/) (secondhand) | Forward hides until it applies. |
| Safari's page menu lists "Show Reader (if available)" and "Request Desktop Website (if available)"; Summarize "appears only if the website supports it". | [Apple: Customize Safari](https://support.apple.com/guide/iphone/customize-your-safari-settings-iphb3100d149/ios) | Menu items that do not apply are left out. |
| Safari: pull down to refresh; Reload in the bar. | [Apple: Browse the web](https://support.apple.com/guide/iphone/browse-the-web-iph1fbef4daa/ios) | Pull to refresh on pages; Reload/Stop in one place. |
| Safari: swiping past the last tab on the address bar opens a new tab. | [iPhone Life](https://iphonelife.com/content/quickest-way-to-open-new-tab-safari-your-iphone) (secondhand) | Kept, behind a card (plan, section 5), and only from a page. |
| Safari: recently closed tabs from a long press on New Tab in the overview; Close All from a long press on Done; tabs button long press has New Tab, New Private Tab, Close This Tab, Close All. | [Apple: Open and close tabs](https://support.apple.com/guide/iphone/open-and-close-tabs-iph489b9313f/ios), [Gadget Hacks](https://ios.gadgethacks.com/how-to/iphone-safari-gestures-productivity/) (secondhand) | Plain's tabs menu holds the same, plus Reopen and Archive. |
| Arc Search: the switcher button bottom-left, a menu bottom-right with "vestigial back and forward buttons", Favorite, Refresh, Zoom, Desktop Site. Back is mainly the edge swipe; swiping back on a tab's first page archives the tab. | [TidBITS](https://tidbits.com/2024/02/15/arc-gains-instant-links-tab-grouping-and-arc-search-iphone-app/), [MacStories](https://www.macstories.net/reviews/arc-search-for-iphone/) (secondhand), [Arc release notes](https://resources.arc.net/hc/en-us/articles/23528454620311) | Plain keeps a real Back button and never archives on Back (plan, section 5). |
| Arc Search launches into search with the keyboard up, over the last tab, which a swipe down on the sheet reveals; a setting covers "reactivating the app with no open tabs". With no tabs the switcher cannot be reached. Safari reopens the last tab; Chrome and Firefox open a start page after 4 hours away (docs/research/launch.md). | [TechCrunch](https://techcrunch.com/2024/01/28/arcs-new-iphone-browser-wants-to-be-your-search-companion), [Arc release notes](https://resources.arc.net/hc/en-us/articles/23528454620311), docs/research/arc-tab-switcher.md, docs/research/launch.md | No tabs means the start screen, never an empty switcher. With tabs: the last tab, or after 4 hours a fresh search over it (§6, "Launch and return"). |
| HIG, context menus: "Hide unavailable menu items, don't dim them." HIG, menus: "Show people when a menu item is unavailable … appears dimmed." | [HIG: Context menus](https://developer.apple.com/design/human-interface-guidelines/context-menus), [HIG: Menus](https://developer.apple.com/design/human-interface-guidelines/menus) | Principle 6: hide what does not apply, dim what is at a limit. |
| HIG, tab bars: "Don't disable or hide tab bar buttons … makes your app's interface appear unstable." HIG, toolbars: a toolbar "can't be the only place that presents a command." | [HIG: Tab bars](https://developer.apple.com/design/human-interface-guidelines/tab-bars), [HIG: Toolbars](https://developer.apple.com/design/human-interface-guidelines/toolbars) | Plain's bar is a toolbar, not a tab bar, so it may change by mode. Positions stay fixed (slots kept), and every bar command is also in a menu. |

Not found anywhere: whether Safari shows its tabs button with one tab, what closing Safari's last
tab leaves, or Safari's empty tab overview text. The rules above do not depend on them.

## Passport (2026-12-05, msg-passport lane)

| Control | Shows when | Otherwise |
|---|---|---|
| The card (top of the sign-in page) | An account is in and something is written on it: the username as it is typed, the print, the signed-in Passport (`PassportFlow.art`). It arrives where the conversation stood (crossfade, the place growing on `Motion.reveal`) | No account (never signed in, signed out, the session ended, the email and code, an update to make, banned, loading): the intro's short conversation in its place, the heading and it centered over the buttons. Never an empty card (owner, 2026-12-08: "shouldn't show at all on the logged out views") |
| Signed in ⇄ signed out (the Passport's screens) | Sign Out, a session the server ended, a sign-in landing on the Passport, the print handing over to the Turn On card: the leaving screen's ink goes (0.15 s), then the arriving one fades in (`Motion.modeChange`) over a paper ground that stays; the leaving Passport keeps its card and profile row until it has faded. The sign-in page's own parts (heading, conversation, buttons) cross the same way: old words out, then new, never one over the other. The start giving way to a new account's profile (or back) is a whole-page crossing: the page's ink goes, the page takes its new shape blank (from Continue with Apple, once the keyboard is up, at most `passportKeyboardWait`), then the profile comes in place; nothing travels through anything. A leaving sheet stays paper to its last frame. Reduce Motion: nothing moves, everything is at its place at once; the old fades out (0.1 s), then the new fades in (0.1 s) (`PassportMotion.still`) | Never a cut, never the sheet to white, never two texts at once |
| Continue with Apple | Signed out, or the session ended ("Sign in again to use Messages."), through the email and code parts too (one tap to change one's mind) | Gone once the account is in (the profile, the print) |
| Continue with Email | Signed out, until tapped: it opens into the email field in place | The email field in its place |
| Email field's arrow (Send Code) | The email part is open | Change, while the code is out; a spinner while the code is sent |
| Code field, Open Mail, Resend Code | A code was sent (under the address). Open Mail only with a mail app Plain can open; Resend on 30 s after a send | Not shown |
| "Did you mean ana@gmail.com?" (under the email field) | The email part is open and what is typed looks like a typo of a common mail domain; a tap puts the suggestion in the field; disabled while a sign-in or a code's send is under way | Not shown |
| Try Again (under the code) | The code part with digits that can be sent, after a failure that is not the code's (offline, the server): it sends the same digits again | Not shown after a wrong code (the digits are corrected, from the newest email) or an expired one (Resend Code), or for the two account answers below |
| "This is a different account" (an alert: Use This Account / Cancel) | Sign in again reached another account than the one whose messages are on this device: "Messages on this device from your other account will be deleted." Use This Account erases them and signs in; Cancel keeps the device as it was. Nothing is erased before the choice | Not shown |
| Use a New Account | Sign in again with a method no account uses: "No account uses that. Sign in the way you did before." with Use a New Account under it, which asks first ("Start a new account?", "Messages on this device from your old account will be deleted.") | Not shown |
| "No email? Check your spam folder." | The code part, once Resend Code is on, with no failure and no resend | Not shown |
| Name, username, Continue | A new account (needs a username) | Not shown |
| Test Sign-In | Debug builds of Plain Dev, or the fixtures | Not in the build's UI |
| Music glyphs in the Passport's header | Never: Passport from the browser has no music (only an intro's own Messages step plays it, in place) | Not shown |
| Username's Continue | The server said the username is available | Disabled |
| Add Friends row (Passport) | Signed in and this phone set up; its value is the incoming request count when there is one | Left out while setting up (the setup rows say why) |
| Notifications row | Notifications are off ("Off", opens Plain's notification settings), delivered quietly, or never asked ("Not set up", asks) | Left out |
| Turn On card (Notifications) | Right after a sign-up's print or a sign-in, on the sheet or the intro's Messages step, while iOS has never asked and the card was never answered on this device (`PassportNotificationsRules.offersStep`) | Not shown; the flow goes straight on |
| "Ana scanned your code" row (My Code) | A scan matched a code that is on screen now: Accept and ✕, or Message once friends | Not shown; the request is an ordinary one |
| Person card's button | The check gave an action: Add, then Message (Requested); Accept (they asked); Message (friends; a link's key change); Accept (a scan that matched a new key); Unblock; Scan Again (a code that doesn't match); Try Again (not ready yet) | A line in its place; Try Again for a failure that can pass (at most 3) |

## Add Friends (2026-12-07, add-friends-ux lane)

| Control | Shows when | Otherwise |
|---|---|---|
| Messages header's Add Friends | Always, beside New Message | — |
| Messages header's picture (Passport) | Signed in | Left out (the chip opens the Passport while signed out) |
| Username result row | A valid username was looked up (after a 1 s pause, 3+ characters, at most 10 automatic lookups per screen, or Return), for the text in the field now | Nothing; Return on a name that breaks a rule shows the rule under the field |
| Result's button | Add (new); Requested · Message (asked); Accept (they asked); Message (friend); Unblock (blocked); Try Again (not ready, a failure) | — |
| "No account found for @x." with Share My Link | The lookup found nobody | — |
| Friend Requests | At least one incoming request, or one accepted on this screen | Left out |
| Show All (n) | More than three requests | Left out |
| Nearby | The app can look for people nearby (Info.plist's Local Network string and Bonjour service) | Left out |
| Nearby's Turn On row | Never asked, or turned off | People, Looking…, or one line (Wi-Fi off; Local Network off with Open Settings; a failure with Try Again) |
| Nearby's ••• (Turn Off) and visibility footer | On | Left out |
| "Looking…" with the pulse | On, nobody listed yet | Left out once someone is listed (the people are the answer) |
| "No one nearby yet." / "Ask them to open Add Friends, on the same Wi-Fi or close by." (no symbol) | Looking a while with nobody (`NearbySession.isQuiet`) | — |
| People with Local Network off | Matched on the same Wi-Fi by the server, with "To find more people nearby, allow Local Network in Settings." and Open Settings | — |
| Scan Code tile, Scan Their Code | The device has a back camera | Left out |
| Requested | Someone asked earlier has not answered (not counting rows added on this screen) | Left out |
| Setup line | This phone is still setting up | The screen's parts |
| New Message's "Add @x" | A typed valid username no friend has | Left out |
| Add People's requested people | Someone asked has not answered: pickable, "@x · Requested" | — |
| Site comment's Add @x / Message @x | Signed in, someone else's visible comment with a username; Message for a friend (opens the conversation); Add opens the commenter's person card | Left out |
| A commenter's username (a button) | A visible comment, not posting, with its author's account: someone else's opens their person card; one's own, one's own Passport; signed out, the sign-in, then the card; setting up, the Passport (Start Fresh when the key is not here). `SiteCommentsModel.authorTap` | Plain words, no target: a deleted comment, a banned reader, a window without Messages |
| A commenter's card's button | From the phone's own lists, no lookup to open it: Add (a stranger), then Requested · Message; Message (asked, no second Add; a friend); Accept (they asked), then Friends · Message; Unblock ("You blocked @x.", over any request of theirs) | "No account found for @x." and no button (the account went since the thread loaded, or its username changed hands); a limit, offline or not ready in the line, the button stays |
| A commenter's card's ••• (Report…, Block @x) | The card is open and they are not blocked | Left out |
| Share Plain (Settings > About) | Always | — |
## Site Comments (2026-12-05, site-comments lane)

Spec: `docs/research/site-comments.md`, section 8. One predicate each, tested.

- **The page sheet's chip** ("Comments", after Send; VoiceOver "Site Comments"; a full row
  until 2026-12-09): a regular tab whose page
  is loaded, or whose Reader is open, and whose address has a thread (`CommentHost.key`: web
  schemes, default port, a public host; `www.` folds). Hidden in private tabs, on the start
  screen, while loading, on failed and crashed pages, on pages without a key, and in a window
  where Messages is not wired. `ControlRules.siteComments(hostKey:)`. Never on the bar, the
  page or the side pane; no count, badge or tip.
- **The pill's glyph** (`text.bubble`, owner 2026-12-07, build 2612070846): on every page with a
  thread, loading too, and in the reader; hidden in private tabs, on the start screen, on pages
  without a key, failed and crashed pages, while editing. `ControlRules.pillComments`; the row in
  §3 ("Site Comments glyph in the pill") has the rest.
- **Nothing before the tap.** The key is worked out on the phone, from the address alone, once
  per address the pill shows (for its glyph) and when the page sheet opens; the client is made
  and the first read sent on a tap.
- **The sheet's states**, each alone: loading (nothing for 0.5 s, then the spinner), the thread
  (or "No comments yet."), a failed read ("You're offline.", "Site Comments couldn't load.", with
  Try Again), an off state with no composer, and no button except its owner's Turn On Comments
  ("Comments are off for this site.",
  "This site's owner turned off Site Comments.", "Site Comments are off right now."). An off
  state wins over everything, also when a later answer brings it.
- **The composer's place:** the field (signed in, the thread takes writes); "Sign In to Comment"
  (signed out, or an account without a handle or session); "Commenting is paused right now."
  (read-only); the ban's line (banned). It follows the account while the sheet is open.
- **The username** is a button that opens the person (docs/decisions.md, "Site Comments: a tap
  on a person"; the rows in "Add Friends" above).
- **Actions** (`SiteCommentsModel`): Reply and Like show signed out (they open the Passport
  screen, then happen once) or signed in while the thread takes writes; Unlike on a comment this
  phone liked, in every mode; Report signed out and signed in, never on one's own; Delete on
  one's own; Copy Text always; Send in Messages signed in with a conversation; Block signed in,
  on others'. A banned account is offered none but Copy Text.
- **The header's menu** (`ellipsis`, leading; `SiteCommentsModel.siteMenu`; site claims,
  2026-12-22): This Is My Site, only once the server has said it takes site claims (`site_tools`, `messages-api.md`
  §16b; signed out it leads to the sign-in, then opens the claim); with an
  open claim, Your Site in its place; while the claim manages the site, Slow Mode with its check and Turn Off
  Comments, which asks once, or Turn On Comments when only the owner's switch keeps it off. None
  while Site Comments are off everywhere, for a banned account, on a phone still setting up, and
  in the hidden list.
- **The owner's items in a comment's menu:** Hide on any comment that shows; Pin or Unpin on a
  top-level one; Unhide in the hidden list. Hide and Unhide act at once and ask nothing: each
  undoes the other. Nobody else sees them.
- **A managed site** says so in the thread's first line ("nytimes.com can hide comments."), for
  everyone. "3 Hidden by nytimes.com" shows under it while there are any; a tap opens them over
  the thread, with a composer only while replying. A link to a hidden comment opens the list over the
  thread. The list closes when it is empty and the server has the last change.
- **The claim screen** (`SiteClaimStatus`) says one thing at a time. The record shows until the claim ends;
  the sentence and Send to Someone only until it is found. Stop Managing once the site was
  theirs, Remove Site before; Start Again when the claim ended.
- **One post at a time:** the field is empty and disabled ("Posting…") until the server answers.
## Messages: notifications and sharing (2026-12-05, msg-push lane)

Rules: `docs/research/messages-notifications.md` (rows, sound, wording) and
`docs/research/messages-placement.md` §4 (the share sheet). Decisions: `docs/decisions.md`,
"Messages: extensions" and "Messages: push environments".

### Notifications

| What | When | Why |
|---|---|---|
| The permission prompt | Only on a Turn On: the card after sign-up or sign-in, the conversation's line, or the Passport's row (docs/research/notification-permission.md). A grant made later in the Settings app is picked up the next time Plain becomes active | Asked where it means something; a No is changed in Settings, not nagged. |
| The conversation's line ("Know when Ana replies.", Turn On, ×) | Once per device, over the composer, after a message the person sent has left, while iOS has never asked (`offersLine`) | The second chance after Not Now, in place; never an alert. |
| A notification | Only while Plain is not active. Active: iOS shows no banner, row or sound for a push; the in-app notice below may | One event, one notice. A countdown at zero is the exception: the system shows it, with its sound and buttons, and no card. |
| The in-app notice (a sticker at the top of the page; docs/research/in-app-notices.md) | Plain is in front and a push arrives that would have shown: a message, reply, reaction, countdown, mention, friend request. Not: in that chat or on the chat list, over a full-screen video or page, the update intro, first run or locked private tabs, with Plain's notifications off, or for anything delivered before this return to Plain | The person sees who wrote without leaving the page. Where the row already shows, a card would say it twice. |
| Its words | The chat's name and one message, at most two lines. "New message" alone, with no name or picture, over private tabs, while the screen is recorded or shared, and with Show Previews off | One message, one card. The count is the unread mark's. |
| Its time | 4 s, 6 s for long words, 12 s with VoiceOver or Switch Control; a finger or VoiceOver on it stops the time. A chat's next message changes its card in place; another chat's follows after 2.5 s; at most two wait | Never a pile. |
| With a toast | Both may show: the app speaks at the bottom, a person at the top. The second one's haptic and VoiceOver announcement wait for the first one's | Two notices never speak in one moment. |
| A finger on it | From the first moment it shows, also while it is still being put on: a hold, a swipe up (24 pt or a flick) or aside (60 pt or a flick). A tap opens only once it lies still (0.45 s); before that it does nothing. A finger already down on the page stays the page's. Beside it, and once it is leaving, every touch is the page's | A notice is as easy to be rid of as it is to read. |
| Signed out, its message hidden, private tabs or a recording begin, the app leaves the screen | It is gone at once, with no fade; one that waited does not come | Nobody's words stay where they may not be. |
| It waits | While an address is typed, or while the caret is where the card would be: up to 20 s, then the unread mark has it. | Nothing covers what is being typed. |
| Tap, throw up, hold or pull down | The chat as its notification opens it; it leaves; it grows into the chat itself with the reply field, Mute and Open | The hold is the real chat, so what is hidden stays covered. A request opens instead. |
| Rows per conversation | At most two: messages, and mentions and replies to you. Each is replaced in place and grouped under the conversation | One row says the latest; a burst is not a pile. |
| Title, text, avatar | The sender's name and picture (a group: its name, "Ana: …"), the message; "4 new", "2 mentions", "Ana and 3 more · 9 new" below when more wait | Who and what, as the conversation would show. |
| "New message" | The push could not be opened or checked (keys or snapshot missing, a sender not trusted, a blocked sender), and under hidden previews | Never a name or text Plain cannot vouch for. |
| Sound and screen | As the server chose, or quieter: a reaction, an unverified mention and a muted conversation never sound or light the screen. A muted group still alerts for a mention of you or a reply to you | Mute means quiet; a mention is about you. |
| Reply (the notification's one action) | On every message notification. Text field with Send; sends as the composer does | Answer without opening Plain. Nothing else earns a place there. |
| Tap | Opens that conversation | — |
| Rows and the badge | A conversation with nothing unread loses its rows; the badge is the unread count; signed out, both are cleared | They stay true to what is unread. |

Signposts: `messages.notification.reply` (interval), `messages.notification.open` (event).

### The share sheet ("Plain" in another app's share sheet)

The layout (owner, 2026-12-09, share-sheet-design; docs/decisions.md, "Share sheet: a card sized
to its content"): a paper card at the foot of the screen over the dimmed host app, as tall as what
it holds. Top to bottom: the grabber and the header (Cancel), the link as one compact line, the
people (the sheet's purpose, most of its height), and the card's foot, which holds one job at a
time: keep the link, or send it.

| Control | Rule | Why |
|---|---|---|
| The card | At the screen's foot, as tall as its content (one row of faces, a link alone, a line), up to 12 pt under the status bar; past that its body scrolls. While the search field is in use it takes all that room. It rises on `Motion.surfaceArrive` once its content is laid out (a fade under Reduce Motion) and goes down on `surfaceLeave` before the extension ends | Inside someone else's app: no taller than what it holds. iOS gives a share extension's own sheet only the large detent, so the card is the extension's own |
| The dim, the grabber, a swipe down | The host app under the card is dimmed (`Palette.sheetScrim`); a tap on it, or a swipe down on the header past 28% of the card or flicked, is Cancel. None of them while a send or a save is under way, or once the outcome shows. VoiceOver's escape is Cancel | The ways out of a system sheet, kept |
| Cancel | Always, pinned in the header; off while a send is on its way and once the outcome shows. After a send that did not go, Cancel drops it: nothing is sent later | The way out never scrolls away, and Cancel means cancel. |
| The link (or text) | Always, first: one compact line, its symbol on a small plate, the title (two lines at most, then "…") and the site; no card around it. No title: the site, with the path under it. Text: the text's first two lines | What is being sent, as a header, not the content. |
| Read Later and Add to Favorites (2026-12-09) | In the card's foot whenever a web link was shared and nobody is picked, signed in or not (signed out, after a session ended, banned, with nobody listed): two quiet capsules side by side, the symbol (eyeglasses, star, in the accent) before the name; one under the other at the accessibility sizes, their words stopping at the largest standard size (a long press shows each large). A pick gives their place to the note and Send (a crossfade, nothing above moves); with nobody picked again they come back. Off while a send is on its way or waits for Try Again. A tap writes the page for Plain's reading list or favorites; no sign-in. Never for shared text | The two things people keep a page for, from any app, as Safari's share sheet offers them; second to sending, so out of the people's way. |
| Saved | The button that did it says where the page went, in the accent, its symbol filled with one bounce: "Added to Reading List" (eyeglasses) or "Added to Favorites" (a filled star), and the `success` haptic; side by side it takes the row (the other goes), one under the other the other fades in place, so the card keeps its height; Cancel fades. 1.5 s (4.5 s under VoiceOver), then the card goes | In place, by symbol and motion; the app's own words. |
| The line in the people's place | With a link and nobody to send to: signed out, "Sign in to Messages in Plain to send." (`person.crop.circle`); the session ended, "Sign in again in Plain to send."; banned, "This account can't use Messages." (`nosign`); nobody listed, "Open Plain to load your friends." (the Messages symbol). One line with its symbol, in the secondary ink, once. None when there is someone to send to, or when the line above the link already says why | Why the people are missing, in the fewest words; the extension can open neither Plain nor a sign-in. |
| Search | With the grid, once the faces pass three of its rows (more than 12 on a phone's four columns); never above a few friends, where every face is in sight. It stays while it holds a query. Filters live by name and username, without case or accents ("lucia" finds Lucía); a group by its name or its people's. "No one matches “zz”." while it finds nobody. In use, the card takes all its room and the link scrolls away, so the field leads and the faces it finds stay above the keyboard | Past a screenful of faces. |
| The grid (owner, 2026-12-07; denser 2026-12-09) | Accepted conversations, most recent first, as round faces of 56 pt with the name under each (two lines, then "…"). Four to a phone's row (the Pro Max included), five on the Duo's outer screen, two at the accessibility sizes, up to six on a wide card (`ShareGrid.Card`, from the grid's width). A photo (a group's own included), else the initial on the person's wash; a group with no photo as two of its people overlapping. A tap picks (the accent ring and a check on the face's edge) or unpicks; several picks are separate sends. VoiceOver: the name, then "@handle" or "4 people", and "Selected" | Who it goes to, recognized by face, at the size of the system share sheet's people. |
| "Add a message…" and Send | In the card's foot once someone is picked, in Read Later and Add to Favorites' place; gone when nobody is. Send is the accent plate with the arrow inside the field's trailing end (34 pt, 44 pt to touch), as Plain's chat composer. From two picks on, their count on the plate's corner (picks a search or a scroll hides still count). VoiceOver: "Send to Ana Morales", "Send separately to Ana Morales and Leo". The foot sits above the keyboard and nothing of the card is under it | Nothing to fill in before there is someone to send to; who is picked shows on the faces. |
| Send, sending (owner, 2026-12-07) | A tap sends from the card; Plain never opens. The plate keeps its fill and shows the system's activity indicator ("Sending" to VoiceOver); it takes no taps, and the picks, the search field and the note are fixed | The wait shows where the tap was. |
| Send, sent | The plate's arrow turns into a check (after Try Again, Try Again itself shows the check and "Sent", in its place) (`Motion.quick`, one bounce, the `success` haptic; "Sent" to VoiceOver); Cancel fades; 0.9 s (2 s under VoiceOver), then the card goes back to the app it came from | A brief, certain end, by symbol and motion. |
| Try Again and "Send Later from Plain" | After a send that did not go, with the line above the link saying why: the foot holds the note (read-only, when there is one), then Try Again as its main button only when another try can work (no connection, or a refusal that may pass), and "Send Later from Plain" under it (or alone, as the main button, for a request not accepted yet or a key to check): Plain's outbox sends it the next time Plain runs, and the card says "Saved. Open Plain to send it." The picks and the note stay, fixed, meanwhile | Never a silent loss; each button only where it can work. |
| "Open Plain to load your friends." | Signed in, nobody in the list Plain left for the extension; no Send, no picker. With a link it is the line in the people's place; with shared text, alone in the card | One line, no dead control. Never "No conversations yet": the list may be older than the person's friends (TestFlight 2612070846). |
| "Plain can send links and text." | The shared item holds neither | — |
| "Sign in to Messages in Plain to send." | Signed out with shared text: alone in the card, Cancel only (text has no place but a chat). With a link: the line in the people's place | An extension cannot open Plain. |
| The outcome with a line | "Saved. Open Plain to send it." (a clock, after Send Later from Plain), for 2.2 s (4.5 s); a send that reached only some picks with nothing left to try, 4 s; the card takes the line's height, then goes | It never promises a delivery time. |
| A failed pick's line (above the link) | After a Send that reached only some picks, or none, with the session still on: what failed and why, one line per cause, then who has it ("Sent to Trip."). "No connection. Not sent to Ana."; "Ana hasn't accepted your request yet."; "Plain needs to check a new key before it sends to Ana."; "Couldn't send to Ana from here."; "Couldn't send to Ana: that chat is gone." (the chat left the list); "Couldn't send to Ana: Messages signed out. Open Plain to sign in."; a line for a banned account; "Couldn't send to Leo. Free up space, then try again." (Leo stays picked). The sent picks are never sent again. When nothing is left to try again and something was sent, the line is the outcome instead (4 s, an unfilled tint) | Each failure in its own words, with what to do; one chat never holds back the others. |
| A sign-out during Send | The signed-out state above, nothing written | The real cause, not a guess. |
| "Couldn't save this. Try again." | Above the link, after Read Later or Add to Favorites could not write; nothing of it is left. Both stay to try again. "Couldn't save this. Free up space, then try again." only when the system said it is out of space | A failed save never closes the sheet silently, and never blames space it did not lack. |

Signposts: `messages.share.open`, `messages.share.send` (intervals); `messages.share.pick`,
`messages.share.search`, `messages.share.later`, `messages.share.dismiss` ("cancel", "outside",
"swipe"), `share.save` (events).

## Messages: the interface (msg-ui lane, 2026-12-05)

Each row names its signpost (`Signposts+MessagesUI.swift`).

| Control | Shows when | Signpost |
|---|---|---|
| Messages button (the bar's) | See "Every bar control". A tap: the Passport signed out, else Messages (the pane on wide screens); while Messages is on screen, back to the page. The page sheet's chip, the pill's glyph and the start screen's shortcut are gone (2026-12-07) | `messages.entry` ("bar"), then `messages.open` |
| A link in a thread (its text, its card when it is no post, the gallery, a held notice), or a tracking number | An app that claims it opens, and Plain stays as it was. Else one new tab after the one on screen, shown, and Messages goes away, over the page and beside it (owner, 2026-12-26: "should open a new tab with that link and dismiss messages"). Opened again, Messages is on the same chat, place and draft. A second tap while iOS is asked does nothing | `appLink.check` |
| A post's card in a thread beside the page (the pane) | Opens in the post viewer beside the chat (below). With the pane wider than Narrow or at the whole width, the pane steps down to Narrow on the divider's spring (the user's resize is the undo); already Narrow (or a split's one rest), the page comes out from under the pane: 28 pt and from 60 % opacity, `Motion.surfaceArrive` (Reduce Motion: the fade alone). Owner, 2026-12-07: "if I'm full screen chat I don't even realize it went" | `messages.linkBeside` ("narrowed", "arrival") |
| Messages section (side pane, fourth segment) | The side pane can show and the app has Messages | `messages.open` |
| Send in Plain (page sheet chip "Send", beside Favorite and Read Later; a row until 2026-12-09) | A regular page that can be shared, not private, with at least one conversation. The sheet: the page's card, a search field, then the people grid of the share sheet above (the same faces and rules, most recent first, a pinned chat not moved up; at its own larger size, 64 pt, three to a phone's row: `ShareGrid`, where the extension's card uses `ShareGrid.Card`); "Add a message" and Send rise from the bottom once someone is picked. Opens at 72% of the screen's height (full at the accessibility sizes). No row of other actions under the grid: Copy Link and Share sit beside Send in Plain wherever it opens | `messages.sendPage`, `messages.sendPage.sent`, `messages.share.pick`, `messages.share.search` |
| Done (list) | Full screen only; the pane has its own close | `messages.close` |
| New Message | Always on the list. A tap on a person opens the conversation with them at once (no Start step; owner, 2026-12-06); the row spins while a new one is made, and a failure keeps the sheet up with its line | `messages.new` |
| New Group (New Message, first row) | New Message with nothing typed, groups can be made, and two or more friends. Turns the rows into checkmarks under a "Group name (optional)" field, titled New Group, with Back and Create; Create needs two people ("Pick 2 or more people." until then) | `messages.new` ("group") |
| Add Friends (New Message, under New Group) | New Message with nothing typed, not picking a group, and the Passport's flow is connected | `messages.new` ("addFriend") |
| Setup line (list) and the empty list's setup | This phone is still setting up Messages (`MessagesUIModel.setup`, review N4; docs/research/new-device-keys.md): over the rows, its title (a tap opens the Passport when there is a choice); with no rows, in the empty list's place, the title, what is happening and one button: Use Another Device when a scan can work (`can_join` ready or update; the Passport opens with the code), with Start Fresh plain under it; otherwise Start Fresh when the account key is not on this phone (the Passport opens with the confirmation up), Open Passport with too many devices. A spinner turns while it waits and while it asks, since it is still looking for the key. Add Friends waits for it | `messages.setupBanner` |
| Search row | The list has a conversation or a request | `messages.search` |
| Connection line | Offline, cellular off for Plain, or the server unreachable; names how many wait to send | none (a state) |
| Requests row | A request waits, and not while searching | none (opens the Passport's screen) |
| Pinned avatars | A conversation is pinned; rows instead at accessibility sizes and while searching. The avatar's lower corner carries the row's mark that asks something: Not sent, else a key change waiting for Accept | `messages.openConversation` |
| Pinned: hold and drag (owner, 2026-12-18) | Two or more pinned in the grid. A hold opens the menu, as before; moving while held lifts the face (the system's lift and haptic), the others make room on `Motion.cardReflow` with a `selection` tick per place, and the drop keeps the place (`drop` haptic) on every phone of the account. Let go away from the grid: all go back. VoiceOver: Move Before and Move After its neighbours, by name, on each tile, and on pinned rows at the accessibility sizes. Only among the pinned; the rows keep newest first. No setting, no hint | `messages.pinReorder` ("lift", "moved", "home", "cancel", "voiceOver") |
| Row swipes and menu: Pin, Mark Unread | The data can do it (`ChatCapabilities`); Mark Read whenever unread | `messages.listAction` |
| Row swipes and menu: Mute, Delete | Always. Mute asks how long; Delete asks first | `messages.listAction` |
| Add Friends (empty list) | Always on the empty list, once the phone is set up and no other device shows a code (else the setup's or Scan Code's button takes its place) | none (the Passport's) |
| Back (conversation) | Full screen and pane | `messages.leaveConversation` |
| Title (avatar, name) | Always; opens Info | `messages.info` |
| Send | The field has text, a link's card is ready, or the tray holds something (not while editing). Tapped while an item is still read, it stays lit and held in ("Waiting to send" to VoiceOver) and the message goes with the last item; typing, a changed tray, a reply begun or ended, or leaving the chat ends that ("Not sent" to VoiceOver, if it heard the wait), and Send is as before | `messages.send`, `messages.sendMedia` |
| + (attach, leading the field) | The composer can send (not read-only) and no edit is under way. Its menu: Photos (the system picker, up to what is left of 10), Camera (only where there is one, never on a simulator), Files (any type, several) | `messages.attach`, `messages.pick` |
| Paste and a drop (photos, videos) | Where + shows. Paste (the edit menu, ⌘V) is offered when the pasteboard holds a photo or a video, judged by its kinds only (no paste alert, nothing read before the person pastes); what is pasted joins the tray as picked items do, up to what is left of 10, and words pasted beside it go into the field. An item that is a picture goes as the picture alone. On an iPad a photo or a video dragged onto the composer does the same. Files and other kinds: nothing (Files is in +). Never in an edit, a read-only chat or Site Comments (words only) | `messages.attach` (paste, drop), `messages.pick` |
| Tray (above the field) | Something was picked or pasted and not sent: photos and videos in their own shape (a video with its play sign and length), files as chips (icon, name, size), each with ×. Where the keyboard leaves little of the chat (a phone on its side) the tiles are smaller (`FixedChoices.messagesTrayLeaves`). A tap on a photo or a video that is here opens it in the viewer; on one still read, or a file, it does nothing. An item still read has its place from the pick, with the sending bar once that takes over 250 ms; its × stops the read. One that can't be read or sent leaves, with one line saying why. A link's card gives way to it | `messages.pick` |
| Sending bar under a photo, video or file | The user's own message is sending and no upload goes before it: from its first frame, empty, then filling forward until the server has it, when "Sent" or "Delivered" takes its row. A try again goes on from where it stood | A ring or a number; on a covered message (a cover says nothing of what is under it) |
| "Waiting to send" | On a photo, video or file behind another upload in the same chat, and on the last message behind one, until it is sent. The bar comes when its own turn does | On every message that waits: the last one says it for them |
| The row of an upload that ended above a newer message | While a finger is on the chat or it still moves: kept, empty. Then it closes once, what is looked at staying still | |
| × on a photo, video or file on its way | The user's own message is sending: the picture's top left corner (a grid's first picture, a stack's top one), on a file its icon. While that corner is under the header, the top of the part in sight. It cancels and the message goes (it never left). The picture itself opens or plays, and so does one that failed (its footer has Retry). The menu has Undo Send, or Cancel Upload once that has gone | On a picture too small to keep its 44 pt target off the middle: the menu cancels. `messages.cancelUpload` |
| Bar under someone's photo or video | It loads, by itself or after a tap: from its first frame, empty, then filling forward. Its row is there while the item is on the server only, and stays, empty, once it is here, until the chat is next opened | A ring or a number; on a covered message |
| "↓ Tap to load" on a photo or video, "↓" before a file's size | The item is on the server only and does not load by itself: every file, and a video over 25 MB unless it is one of the chat's three newest, the chat is on screen and the network is free (no cellular, hotspot or Low Data Mode). A tap loads it, the bar (a file: the ring) shows the download, and it opens once here if its message is still on screen with nothing open over it, no typing, and Plain in front | `messages.loadMedia` |
| "No longer available" | The item expired on the server or failed for good | none (a state) |
| A stack of photos (2 to 10) | A message with two or more photos and videos: the top card straight, two turned under it, "1 of 4". A sideways swipe sends the top card to the back (`selection` haptic); a tap opens the stack as a grid in place, whose stack glyph (top trailing) closes it | `messages.stack` |
| Viewer of a pick: Close, Play and the video's row | A photo or a video in the tray was tapped, before it is sent. It pages through the tray's photos and videos. No title (nobody sent it), no Save or Share (it is the person's own already), no picture in picture (its file goes at Send). A Send that waited for another item is over. Closed, the words, the tray and the keyboard are as they were. Under Hide Media it closes in the background and the app switcher shows a cover | `messages.viewer.open`, `messages.viewer.close`, `messages.viewer.page` |
| Viewer: Close, title (sender, day), Save, Share | A photo or video is open full screen. A tap hides and shows the chrome. Save and Share need the item's file; Save adds to Photos with add-only access (`success`, or `failed` with "Couldn't save…") | `messages.viewer.open`, `messages.viewer.close`, `messages.viewer.page`, `messages.viewer.action` |
| Viewer: Play | A video page. One opened by a tap plays by itself; one paged to waits for Play. While it plays, one row at the foot has play or pause, the time line over both times, sound, AirPlay, and picture in picture where the phone allows it (never for a hidden message). The row and the top bar leave together 3 s after the last touch and a tap brings them back; they stay while it is paused, at its end, under a finger on the time line and under VoiceOver. A double tap on the left or right side goes 10 s back or on. Heard with the ring switch off; what else was playing comes back after. One that can't play brings Play back with "Couldn't open that item". | `messages.viewer.action` |
| Viewer: swipe down | Not zoomed in, and not from a playing video's row: the picture follows the finger and shrinks back into its bubble past 28% of the height or a 500 pt/s flick; else it returns. No haptic: the motion says it | `messages.viewer.close` |
| Quick Look (a file) | A file that is here: a tap opens it, a photo or video Plain can show in the viewer instead. One still on the server loads first, then opens | `messages.loadMedia` |
| Reply line, Editing line (above the field) | A reply or an edit is under way; × ends it | `messages.reply`, `messages.edit` |
| Card preview (above the field) | The text holds a link that has sat 0.35 s; × sends the link as text | `messages.composerCard` |
| Jump to latest | The newest message is more than 320 pt below, or a message arrived below while the person reads further up; counts what arrived meanwhile | `messages.jumpToLatest` |
| The history follows the newest message | At open, after a send of the user's own, after Jump to Latest, and after a scroll toward the end (or still) that comes to rest within 60 pt of the end (`FixedChoices.messagesFollowDistance`). While it follows, every change keeps the newest message whole above the composer: a message in, the window of messages moving, the keyboard, the composer growing; when the user's messages still waiting to be stored are taller than the view after it, the newest message shows at the top. Under the finger rows show at once and nothing under it moves; a drag that began following and moved no more than 8 pt away (`FixedChoices.messagesDragSlop`, a still press or a resting thumb's jitter), or one during which the user sent, follows again and glides to the newest, while any drag past 8 pt away from the end rests where it is let go even within 60 pt of the end. Only the person's scroll away, a jump to an older message or a grid opened above the view ends it | `messages.followBroken` (event: never expected) |
| A hold on a message: the message lifts, its menu opens | A press on the message itself (bubble, card, photos, quote, cover). Only the message lifts: the sender's face and name, the footer and who read it stay in the row, blurred with the conversation. No row comes or goes while the menu is up (`FixedChoices.messagesMenuRowsHold`). Not on the empty side of the row, the footer, a day line or a notice | `messages.menu.lift`, `messages.menu.drop` (intervals) |
| Message menu: reactions, Reply | A message that left | `messages.react`, `messages.reply` |
| Message menu: Open, Open in <platform>, Copy Link | The message has a card | `messages.openPost`, `messages.copy` |
| Message menu: Copy | The message has text | `messages.copy` |
| Message menu: Save | One photo or video that is here (a stack saves from the viewer) | `messages.viewer.action` |
| Message menu: Edit | The user's own text or caption, within 15 minutes of its send and under 5 edits (`FixedChoices.messagesEditWindow`, read when the menu opens) | `messages.edit` |
| Message menu: Undo Send | The user's own message, within 2 minutes of its send (`FixedChoices.messagesUnsendWindow`, read when the menu opens: it is gone from a menu opened after). Leaves "You unsent a message." in its place | `messages.unsend` |
| Message menu: Delete for Me | Any message that left, the user's own or someone else's, text, card, photos or file (owner, 2026-12-11). Last in the menu, red, after Report and after Undo Send when that shows too. No confirmation. The message goes from every phone of this account (docs/messages-account-data.md §4.3b), never from anyone else's; the row leaves as any removed row does, a reply's quote of it reads "Original message not available", and the list's row shows the message before it. Offline it goes at once and its record goes up later; nothing new can fail on screen | `messages.deleteForMe` ("chat"). Never on a message that did not leave (Delete), one still sending, a cover, a notice or a waiting row |
| "Edited" (under a bubble, in the accent) | The message was edited and earlier versions are known: a tap shows them above it, quieter, oldest first ("Hide Edits" closes them) | `messages.editHistory` |
| Double tap on a message's text | The quick reactions on a card above the message (below it near the top); the user's own marked, a pick reacts or takes it back. Not on photos, cards or links, whose tap opens them at once | `messages.tapback` |
| The quick reactions (menu and double tap; any-emoji-reactions, owner 2026-12-19) | Six emoji on the double tap's card, in the message menu one row of as many as fit its width (five on a phone, never two rows), then the emoji button (a face). A new account has ❤️ 👍 👎 😂 ‼️ ❓; the emoji the person reacts with take the defaults' slots one at a time from the right (`FixedChoices.messagesReactionHalfLife`), on every phone of the account. The user's own reaction is in the row (last slot when the row lacks it). The row changes only between opens | More than six; a row that reorders what stays; a setting to pick them | `messages.react` |
| The emoji button | A tap brings up the emoji keyboard: the card stands over the message (above the keyboard where the keyboard would cover it), the button marked. An emoji typed reacts and closes; a letter does nothing; a tap outside closes. From the menu, the card opens once the message has landed. VoiceOver: "More Emoji" | A grid of Plain's own; the composer's keyboard coming back meanwhile | `messages.react.picker` (interval), `messages.react.any` |
| Message menu: Retry, Delete; "Not sent · Retry" line | The message did not leave | `messages.retry` |
| A tap on a failed message: Retry, Delete, on the message | The message did not leave, and no Retry is going. Anywhere on it (text, card, photo); "Try Again" after a Retry that failed. The footer's Retry stays one tap | `messages.failedMenu`, `messages.discard` |
| Clock under an own message; under the last such, "Sends when Gabriela accepts" | The message waits for the other person to accept the user's request (a second message, photos, a file). Never "Not sent", no Retry. Its menu has Delete (it has not left) in place of Undo Send. Gone at the accept, in a crossfade | none (a state) |
| "Hasn't accepted yet" under the name in a conversation's header | A DM the user asked for, not accepted yet. Folds away at the accept (`Motion.content`) | none (a state) |
| "Not delivered to Leo · Review" line | A message held for someone's key change. Review (a tap, or VoiceOver's action) goes to the key change row with Accept, reading earlier pages until it is there (review N6) | `messages.jumpToKeyChange` |
| A key change row: Accept, Check Code | A friend's key changed and waits (`ChatKeyChange.isPending`): a card in the middle of the history, "Leo's identity changed." and its usual reason, with Accept and Check Code (side by side when they fit, else one over the other). A change of devices alone ("Leo's devices changed.") has Accept only: no code settles it. Accepted on any of the account's devices: one centered line, "You accepted Leo's new key." (or "… devices."), no buttons. An unverified friend's new key taken by itself (`isQuiet`): a quiet line, "Leo's key changed.", its usual reason, and Check Code as a link (none for devices, or when the row gives its own reason); never Accept | `messages.acceptKey`, `messages.checkCode` |
| The composer in a read-only chat | Left, removed or can't verify: the reason in the field ("Can't verify this group. Start a new one."), no text, no Send. A saved draft is dropped (review N11) | none (a state) |
| Swipe a bubble toward the trailing edge | Reply (arms at 56 pt, `threshold` haptic; `selection` crossing back). On a single photo too; on a stack the swipe goes through the stack instead (Reply stays in its menu) | `messages.reply` |
| Pull the history toward the leading edge | Each message's time | `messages.timestamps` |
| A quote in a bubble | Tap jumps to the original, or says it is not available | `messages.jumpToQuote` |
| Info: group name, Add People, Remove, Leave Group | A group, the data can manage groups, and (name, add, remove) the user is its admin | `messages.info` |
| Info: Mute, Delete Conversation | Always (Delete for a DM) | `messages.info` |
| Info's height when it opens | Half height in a window at least 800 pt tall; full height in a shorter one (the iPhone SE, the Duo's two screens), where half held only the avatar, and at the accessibility text sizes (`FixedChoices.messagesInfoTallBelowHeight`) | `messages.info` |
| Back on a post tab's first page | The tab was opened from a card: zooms back into the card, fades when the card is gone, lands on the list when the conversation is gone. Another tab on screen or a page asked for while it zooms wins: Messages does not stay over it | `messages.backToConversation` |

### The post viewer (post-viewer lane, 2026-12-07)

A post card's tap opens its post in a viewer over the chat, not in a new tab (owner, 2026-12-07;
`docs/research/post-viewing.md`, `docs/decisions.md` "The post viewer"). Only what Post View can
show opens here, in the post frame (below); every other card is an ordinary link and opens a tab
(owner, 2026-12-26).
Code: `BrowserCore/PostViewer/`, `ShellUI/Messages/PostViewerView.swift`,
`BrowserViewController+PostViewer.swift`. Signposts: `Signposts+PostViewer.swift`.

| Control or state | Shows when | Not when |
|---|---|---|
| The viewer, over all of Messages | A card was tapped on Messages' full-screen surface. It zooms from the card's picture; the bar stays away (Messages has none). On the closed Duo it ends where the vertical bar's column starts, on either side, as a page does (`postViewerFrame`); the chat's paper stays under the bar, and a touch there does nothing to the chat | Messages is in the side pane |
| The viewer, in the page area beside the chat | A card was tapped with Messages in the side pane (inner screen, iPad), or the window widened with a post open over the chat. A fade; the chat stays. Another card replaces the post shown. It sits under the top bar, which stays in reach, and under the pane and its divider (Full Width covers it as it covers the page); not modal for VoiceOver | Another tab or the switcher is shown from the bar, or a page arrives from outside: the viewer closes. Messages leaves the pane (another section, the pane closes): it fades away with it, as Done takes it on a phone |
| Close (header), a swipe down on the header | Always. The viewer shrinks into its card (fades when the card is gone, or beside the pane). Its page pauses and is kept one minute, and shows again only if it is still on the post | |
| Back (header) | The viewer's page went on from the post: a link followed, or "Open in <platform>" loaded the full site (Back then shows the post frame again) | The post's own first page |
| The page's title over its host | A page. Over a post frame only the host: the frame's header names who posted | |
| The load's progress, along the header's edge | The page is loading | |
| "Open as Tab" (header) | The viewer rests. The same page becomes a tab at the end of the list, with no load; Messages leaves and the bar returns. From then it is in History | While the viewer opens or closes |
| The menu: Share…, Copy Link | Always, with the post's real address | |
| Reader, Find on Page, Translate, Zoom, Page Appearance and the page sheet's other items | Never in the viewer: they are a tab's, one tap away ("Open as Tab") | |
| The card's picture over the page's place | Until the page's load ends or the embed shows, at most 15 s | A page kept warm from the last close: the picture fades off it as the zoom lands, with no spinner |

### Post View: the post frame (msg-post-frame lane, 2026-12-05; post-view lane, 2026-12-08)

A post of Instagram, TikTok, X or YouTube shows in Post View, Plain's own view of it: the
platform's official embed under Plain's header (`FixedChoices.postFramePlatforms`;
`docs/research/post-viewing.md`, "Post View"; `docs/decisions.md`, "Post View"). From a card, in
the post viewer after iOS had its chance to open the app; in a tab, by itself when the tab goes
to such a post from outside the platform's site. Code: `WebEngine/PostFrame.swift`,
`WebEngine/WebViewPool+PostView.swift`, `ShellUI/Messages/PostFrameView.swift`,
`BrowserCore/PostViewer/PostViewRules.swift`. Signposts: `Signposts+PostFrame.swift`.

| Control or state | Shows when | Not when |
|---|---|---|
| A card's tap opens the platform's app | An installed app claims the card's link (iOS's universal links). Nothing of Plain's shows | No app claims it: the viewer opens |
| Post View in a tab, in place of the page | The tab's navigation was answered with a post of a Post View platform, coming from outside that platform's site and met inside Plain: a chat link, a tapped link on another site, a typed address, a share link's redirect. It fades in over the page the link was on | A link from outside Plain (another app with Plain as the default browser, a widget, Shortcuts, Handoff) and its redirects: the post's own page loads (owner, 2026-12-09), until the user navigates in that tab (an address, Back, Forward, a real tap on a link); Back, Forward, Reload, a form, a restore; a navigation inside the platform's site; the user chose Show Website for that post in that tab; an app took the link |
| The frame: header (platform symbol, author, handle and platform) over the embed | The tab's page is the frame (`Tab.showsPostFrame`). Black under a video, Plain's ground under a post (white under Instagram's, whose embed is white in light and dark). The frame reaches the bottom edge: a post scrolls behind the bar and ends above it (the home indicator, where no bar rests there), a player stands clear of it. The spinner, "Tap to reload" and the fallback stay in the part clear of the bar. The bar does not collapse over Post View. The address field shows the post's real address | The user went on to the full site |
| The pill's lead "Post View" (its glyph where narrow) | Post View is the tab's page | Private: "Private" leads |
| Show Website (header, a tinted capsule) | Always while Post View shows. Loads the post's page in the tab (or the viewer); Post View's picture stays until the page has drawn, then crossfades. Kept for that post in that tab | The fallback card is up (it has the same button) |
| Show Website pulses | A tap inside the embed went to the post on screen (Instagram's picture, "View more on Instagram") | Reduce Motion: a haptic only |
| A spinner in the stage, the bar's progress and Stop | The embed is loading (`postFrame.load`). Stop ends the bar's wait only | |
| The post's real page in Post View's place | The platform will not show the post (removed, private, age-gated, embedding off, a wall, no answer in 15 s): it loads by itself | |
| The fallback: "<Platform> can't show this post here.", Show Website, Try Again | Only for a frame that settled off screen | On screen: the real page loads instead |
| "Tap to reload" | The embed's web view went: its process ended, or a third embed took its place (`postFrame.reload`) | |
| Reload | Reloads the embed | |
| Back | Over the page a post's link was tapped on: that page, as it was. In the viewer: on the full site's first page, the frame again (`postFrame.return`); the frame itself has Close. In a tab whose first page was the post: the full site's first page returns to the frame | |
| Share, Copy Link, Send in Plain, Favorite, Read Later | As on a page, with the post's real address | |
| Reader, Find on Page, Translate, Zoom, Hide Distracting Items, Page Appearance, Desktop Site, Cookie Banners, Print, Summarize Page | Never in the frame (`ChromeState.isPostFrame`): they act on a web page, and the frame is Plain's own. The Page Appearance suggestion waits too. They return on the full site | |

## AutoFill (2026-12-07, autofill lane)

Rules: docs/decisions.md, "AutoFill for addresses and cards". Code: `AutoFillRules`,
`WebViewPool+AutoFill`, `BrowserViewController+AutoFill`.

| What | Shows when | Never |
|---|---|---|
| The suggestion bar (a glass capsule over the keyboard's top edge) | A page's field that Plain recognizes has the keyboard, the field is on screen and editable, and something is saved for it. It leaves when the field loses the keyboard, when the user types in the field (an emptied field brings it back), after a fill, with the page, and when the page is no longer what is on screen (another tab, the switcher, the search field, a sheet, the private lock) | Before a field is focused; over the search field; on the security code field; with nothing saved (but see Scan Card) |
| An address suggestion (the address glyph, the name) | A contact field of the page's own origin; one per saved address, the street added where two share a name | In a frame of another site; with no address saved (the keyboard's own suggestions are there) |
| A card suggestion (the card glyph, "•••• 4242"; the brand too with more than one card) | A card field on an HTTPS page in an HTTPS frame, on a device with a passcode. In another site's frame the suggestion adds that site's host | On HTTP; with no passcode; filling the security code |
| Scan Card (Add Card where the device has no camera that reads text) | A card field, no card saved, a regular tab | In a private tab (it saves nothing); once a card is saved |
| The system's Face ID, Touch ID or passcode ask | Every tap on a card suggestion and every card opened in Settings. While it asks, the suggestions dim and take no second tap. Cancel leaves the suggestion; a failure says "Couldn’t confirm it’s you. Card not filled." in the bar for a toast's time | A fill without it; a stored answer |
| After a card fill | The keyboard is on the security code field, when the form has one | The code filled or stored |
| The offer to save (one toast with Save, 8 s) | A form the user filled by hand was sent and its page moved on, in a regular tab on screen, and what it held is new: a valid card that is not expired, an address with a street and a place. A checkout's card and address are one question | In a private tab; for what Plain filled; twice for the same details in a launch; after three offers in a row were let pass; over a sheet or the switcher (it waits) |
| "Saved to AutoFill" (toast, `success`) | After Save | A confirmation for an offer let pass |
| Settings > AutoFill (row valued "1 address, 2 cards", empty with nothing saved) | Always | A switch |
| Add Card in Settings | A device with a passcode and fewer than 10 cards; otherwise dimmed; with no passcode one line under it says "Set a passcode to save cards." (the section's only line) | A footer that explains (where cards live, what syncs, Face ID, the security code): Settings > AutoFill has none |
| A card's row | Brand, last four, "Expires 03/29" or "Expired 03/24". A tap asks, then opens the card | The number in the list |

## Messages: Plain Team's chat (2026-12-09, team-friend-design)

Design: `docs/research/team-friend-design.md` §2 (owner decisions at its top).

| Control | Shows when | Notes |
|---|---|---|
| Its row in the Messages list | once Plain Team's trust is known, with its first message; a chat deleted and started again (New Message) with its first question asked here, at once in a list already open and after a relaunch (the list reads its help log; owner, TestFlight 2026-12-17); its words and time are always the newest of the chat, also from the help log (a question as "You: …"), never the AI card. An empty chat nobody deleted (after Start Fresh on a new device: the hello came once, to the first one) has its row too, with no words and no badge, once 15 s passed since the chat came to this device (`teamWelcomeWait`; team-report, 2026-12-29) | an empty row while a new account's hello may still come (the row comes with it), after a delete (opened and left with nothing asked), blocked, or with its key changed; a log is read for the row once, off the main thread, when the list first shows, never at launch (team-first-answer, 2026-12-21) |
| "Answers with AI" under the name | while the account has allowed Plain's AI and Plain Team can be reached safely (team-ai-consent, 2026-12-20) "Automatic answers" after Not Now and while Plain Team cannot be reached safely; no line before a choice, so it never contradicts the welcome (design lead) |
| AI card | a question while the account has not answered (Plain Team said "none", or gave no word within 3 s, or the phone is offline). One open card at a time: later questions wait on it | never for an account that answered on any device, or that wrote to Plain Team before the card came back; never while blocked or the key is not trusted; never for danger or "tell the team". Its own bubble under the question, no caption: "Answer with Plain's AI?", what it reads, Privacy Policy, Not Now / Allow (team-ai-consent, 2026-12-20; docs/decisions.md, "Plain Team asks before its AI reads") |
| The AI card folded: "Answers from Plain's AI" | after Allow, here or on another device of the account | as "Automatic answers" below: a tap opens the same card again, where Not Now turns Plain's AI off for the account on every device (owner, 2026-12-27). No switch anywhere |
| The AI card folded: "Automatic answers" | after Not Now, here or on another device of the account | in the link colour (as Privacy Policy), a 44 pt target; a tap opens the same card again in place, whole, or from its top just below the header when it is taller than the chat's room, with Allow (VoiceOver: a button, the card's title as its hint) |
| "Automatic" / "AI" under a run | under the last message of each run of Plain Team's automatic answers / answers the AI wrote | only while Plain Team's key is the shipped one; never under the person's own questions, never under anything Abe wrote (no label means Abe; owner, 2026-12-10) |
| Composer | always (not read-only) | "Ask about Plain…"; no + button, no link cards, no typing signal |
| Place card (a list row in the bubble, a hairline above, no border of its own, as tall as its two lines: glyph in line with the bubble's words, name, where it is with its value when that fits, chevron; the whole row opens it; team-chat-ui 2026-12-18) | an answer that names a place this build has; never two that read the same (name and second line) in one bubble | "Open a page first.", "Not on this page.", "Sign in to Messages first." or "Not available here." as its second line, with no chevron and the glyph and name quiet, when it can't open now; checked again at the tap |
| Send to the Team card (no title: the bubble and the button say it; team-chat-ui 2026-12-18) | a problem with no article, "tell the team", not sure, a problem with an article (after it), the cloud's `offer: report` | Edit and Send to the Team while ready; once tapped the card folds to its words and a capsule, "Sending…" until the server takes it, then a check and "Sent" (the device card's capsule) |
| Plain Team's picture in the middle of the chat (team-chat-ui 2026-12-18) | the chat holds no message: opened before its welcome came (the typing dots show too), or started again after a delete | it fades out with the first message; no words |
| Device card (2026-12-10, tfd-device-ask; `docs/research/team-assistant-next.md` §2) | Plain Team's cloud answer asks for the device details (kind `device`), cloud answers on, this build's card | The fixed ask line, the rows Share would send, Not Now and Share until one is tapped; then a capsule, a check and "Shared", or "Not shared". Never right after a choice; nothing goes before Share |
| Message menu | any message in this chat | Copy; Report… on everything Plain Team's side says: its messages from the server, the AI's answers and the phone's own (team-report, 2026-12-29), under 30 days old; never on the person's own words, nor on the AI card (a device card offers it for its line, never for the details it would share); no reply, reaction, swipe or tapback. The chat's own Report… lists Plain Team's messages and answers together, by time, also with no message from the server in the chat, and shows exactly the words that go: never "No messages to report." while an answer under 30 days old is on screen, never the person's own question; an answer gone since the sheet opened (the chat deleted, the account left) does not go |
| Info: Hide Media | never in this chat | nothing in it to hide |
| Info: the gallery | Links, plus Media or Files only when the chat holds one (lead, 2026-12-15). A gallery of one kind has no switcher (any chat, the general rule): with items, that kind's heading over them, in the gallery's header style, taking no touch; with none, nothing at all (no heading, no "No links", no spinner while it is read). Several kinds: the switcher, as in every chat (design lead, 2026-12-15) | the app gives no way to send a photo, video or file here (no + button, no share target) and Plain Team sends text; a tab that holds something (Plain Team's key changed, a message from before) still shows, so hiding never hides what exists; a one-segment switcher is a control that does nothing |
| A failed message | "Not sent" in the failed red with no Retry, a tap on it (footer included) offers Delete alone: this chat never takes a message (`plain_team`), so Retry could only fail again (r38, design lead 2026-12-15) | Retry, Try Again |
| Send in Plain, the share sheet | never list Plain Team | |

## Notices (2026-12-09, mod-notices-app lane)

Design: `docs/research/mod-notices-design.md` §3, §4, §8 (branch `mod-notices`); contract: `docs/messages-api.md` §12b.
Code: `Messages/Notices/` (client, rules, fixture server), `FeatureUI/Notices/` (center, screen,
banned appeal), `ShellUI/Passport/BrowserViewController+Notices.swift` (toast). One predicate
each, tested (`NoticeRulesTests`, `NoticesCenterTests`, `NoticesClientTests`, `NoticesTests`).

| Control | Shows when | Never |
|---|---|---|
| The list is read | Each time Plain becomes active with any session of the account (signed in, setting up, without a username, banned); the Passport and the screen read again at most every 30 s | At launch before the first activation; signed out (everything is forgotten) |
| Passport's Notices row | The server has Notices (`GET` answered 200) and the account has at least one entry | A server without Notices (`404`: an old server or the routes off); no entry; a count, a dot or an empty state |
| An entry on the screen | The server says it was seen at its revision, or this app's acknowledgment (`seen`) for that revision came back. An unseen entry shows a quiet placeholder ("Loading" to VoiceOver); only placeholders that come on screen in an active, uncovered window in front are acknowledged (on an iPad, a window in the background — or covered by the private shield or update intro — asks again when it comes back), then the entry arrives in place (`Motion.content`, a fade under Reduce Motion) | Before its acknowledgment; an entry scrolled past or left before it was asked for; an entry the answer left out (retracted); under a private shield or update intro |
| The toast | After an open's read, the gravest entry with the server's `toast` that is not seen: a closed account, then a removal, then answers and reversals. Asked for only while Plain is in front with the page or start screen showing, and shown once the server agrees; if anything covers the page (a sheet, the gallery, Messages, a post, the private lock, the update intro, the AutoFill bar or the Hide Items bar) or Plain is not active, the open's toast is offered again when the page becomes free, still at most one per open | A hold; a report's outcome; a value this build doesn't know; a second toast in one open; a change already seen (on any device); anything over the page (a sheet, the gallery, Messages, a post, the private lock, the update intro, the AutoFill bar or the Hide Items bar) or Plain in the background: then nothing is acknowledged until the page is free; an open that came from the account push |
| More entries | Past 50: a spinner at the list's end that loads the next page; Try Again in its place when that failed | — |
| The toast's reading past page 1 | The server lists the ban, then waiting appeals, then every unseen entry (no cap) before the seen ones: the open reads on until no unseen entry is left unread, 20 pages at most (`noticesToastPages`), so an unseen removal far down is still told | More than 20 pages in one open (the next open reads them) |
| Appeal (and "Appeal by <date>") | The server's `can_appeal`: active, not appealed, shown, inside 90 days | Any other state (one appeal per decision, ever) |
| The field's send arrow | The field is open, 10 to 1,000 characters after the server's cleaning, not sending, and no "You're offline." line (editing, the phone back online or a read that answers re-arms it) | — |
| The counter | The last 100 characters before 1,000 (red past it) | Earlier |
| "Appeal sent <date>" with the clock | The decision's appeal waits | — |
| The answer | The decision stands after its appeal (including a comment deleted after an upheld appeal): "Plain kept its decision.", the code's line, the operator's note, the support line. A reversal shows the operator's note too (under "Your account is open again." while no ban stands / "Your comment is back.", alone for a reversed ban while another ban stands, or above the support line when the comment did not come back) | — |
| "Questions: plainbrowser.com/support" | No appeal open: the window closed, closed by the person, answered, a report's outcome, a reversal whose comment did not come back, or a value this build doesn't know | A ban reversal, or a comment reversal whose comment is back |
| A failure's line under the field | "Couldn't send. Try again." (a server failure), "You're offline." (no route), "You can appeal again at <time>." (429); the words stay | — |
| A decision that moved on (`409 changed`) | The new decision replaces the entry (acknowledged at once); the draft stays and the field stays open if the new decision can be appealed | — |
| An unsent appeal's words | Kept with the decision they were written against, across a quit or iOS ending Plain: the next open has them in the field, and a send names that decision (`409 changed` if it moved on) | After a send; once emptied; Clear History and Data; a sign-out or another account; in any log |
| Banned Passport's appeal | The ban's entry, once acknowledged: what it was for (joined to the reason line), what the ban stops, then its standing (the review link opens the field; "Appeal sent"; the answer); the support link otherwise. Its place is held while the server is asked, so nothing swaps | — |
| Banned Passport's Notices row | The account has entries besides the standing ban | — |
| The account push's tap | Opens Notices on the Passport at once, with its wait, and the list read again arrives into it; offline too (with Try Again); the Passport alone where the server is known to have no Notices, and back to the Passport if this read finds none | Any other push without a category (matched by the server's `loc-key`, "An update about your account", never by the shown words) |

### Use Another Device (2026-12-09, new-device-journey)

| Control | Shows when | Notes |
|---|---|---|
| Use Another Device (Passport card, list's empty state, intro step) | the phone lacks the account key and the server says a scan can work (`can_join` ready or update) | the main button; Start Fresh plain under it. With `none` (no device left, a review account, an older server) it is not shown and Start Fresh leads |
| The code screen's line | always one: where to go ("On your other device, open Messages and tap Scan Code."), or to update Plain there (`update`), or why it waits (offline, unreachable, too many codes, a scan that failed) | the code dims while it waits; Cancel always |
| Scan Code for New iPhone/iPad (Passport row, list row) | this device is set up and another device of the account shows a live code | goes with the code (`join_ended`, its 10 minutes); opens the scanner |
| Too many devices: Try Again, Start Fresh | at the device cap | Start Fresh makes a one-device list, so it is never blocked by the cap |
| The card's buttons while offline or the server is unreachable | shown, dimmed | the line says why; setup resumes by itself |
