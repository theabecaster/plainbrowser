# UI reference: simple surface, complete options

Plain follows the interface style of Pteron, the owner's iOS remote for Rex: few settings, every useful option one tap away on the thing it acts on, and nothing on screen without a reason.

## Settings

- As few top-level rows as possible, at most two levels deep, opened as a sheet with a single "Done" button. No search (twelve rows; the research puts search at about thirty rows or three levels) and no section headers: grouped cards say what goes together (settings-clean lane, 2026-12-09; docs/decisions.md, "Settings, simplified: the person first, rows in cards").
- **The structure, top to bottom, one card each:**
  1. **The person:** the Passport row. Signed in, their picture (52 pt, fixed), their name in New York and "@username" under it; otherwise "Messages" with the Passport glyph and the one line the sign-in page leads with for the state ("Message friends and comment on any site."). A tap opens the Passport over Settings, the same sheet Messages' avatar opens: one place for the account, never a second account screen in Settings. Messages' own options (Blocked, Read Receipts, Notifications, Sign Out, Delete Account) stay on the Passport, the thing they act on.
  2. **How you browse:** Set as Default Browser (only while Plain is not the default; it opens iOS Settings and stores nothing), Search Engine, Archive Tabs, Tab Layout (last, so the line that says why it is dimmed sits under it).
  3. **How it looks:** Appearance (System, Light, Dark; Plain's own colors), Page Appearance (Dark, Light, Original; how websites look), App Icon (only where the icon can change: not for an iPhone app on a Mac).
  4. **What Plain keeps for you:** AutoFill (valued by what is saved: "1 address, 2 cards"), Privacy Report (a report, not a choice: what blocking did, valued "12 trackers"), Import from Another Browser.
  5. **The app:** About (valued with the version).
  6. **The one destructive button, alone at the end:** Clear History and Data, in red.
- Each row shows its current value, for example "Google", "After 1 Week" or "Original". A value names what the user gets, never a bare "Off" for a choice whose name doesn't say what is off (Page Appearance says "Original" in Settings; the page's own menu keeps Off beside its line "As the site made it").
- Each row but the person's and Clear's leads with its symbol, the row glyph of docs/ui-motion.md §2.2 (body size, in the accent), as the Passport's rows do: Set as Default Browser `arrow.up.forward.app`, Search Engine `magnifyingglass`, Archive Tabs `archivebox`, Tab Layout `sidebar.left`, Appearance `paintpalette`, Page Appearance `circle.lefthalf.filled` (the suggestion card's), App Icon `apps.iphone`, AutoFill `rectangle.and.pencil.and.ellipsis`, Privacy Report `shield.lefthalf.filled` (its report's), Import `square.and.arrow.down` (the start screen's Import), About `info.circle`. The symbol only marks the row; VoiceOver reads the name and the value.
- Every row is a choice the user understands and would want to make, or a place that belongs to the app rather than to a page or a tab (AutoFill's saved items, the 30-day Privacy Report, Import, About). Places that act on pages or tabs live there, not here: History, Reading List, Favorites, Downloads and Archived Tabs are in the page sheet, the tabs and the switcher.
- **No explanatory footers; state the feature; a line only when the user must act** (owner, 2026-12-09: "just provide the feature; if the user wants all that info they can go to the privacy policy"). A screen is its title, its controls and its field labels. No footer says how a feature works, where data is kept, what syncs, what asks for Face ID or what Plain never does: the privacy policy holds that, and a sentence the user did not ask for plants doubt. A line shows only when the user must act or cannot act: an error ("Check the card number."), or a blocked state, said in one short line and only in that state ("Set a passcode to save cards."). A value that needs a sentence to explain it gets a clearer name, not a footer ("After 1 Week" under Archive Tabs). Never an "i" button or an info sheet unless a state cannot be understood without it. A control that loses the words around it keeps its meaning for VoiceOver in its own label or hint.
- Labels are Title Case nouns ("Search Engine", "Clear History and Data").
- **Paper lists** (every sheet with cards, not only Settings): `paperList()` on the `List`, `paperRows()` or `placeMarkRow` on its rows. One card color, 16 pt over the first card, 24 pt between cards; never a gap of a screen's own. A row with a symbol is a `GlyphRow`, `SettingsLabel`, `ValueLabel` or, when it picks from a menu, `ChoiceRow`, so a wrapped value starts under the name, not under the symbol. In a list as narrow as a side pane a row's time follows its address, and the title has the whole width (`TimedRowLabel`). A sheet's title is centered; one too wide for that takes the free room beside it, then shrinks, and only then is cut.
- A row that can't act on this screen is left out, with no line saying why (Tab Layout on a screen too narrow for a tab list; lead's design read, 2026-12-16). Its value is kept and the row comes back where it applies.

**Fixed choices.** Every value Plain decides instead of asking lives in one file of named constants, with a short comment saying why (`BrowserCore/FixedChoices.swift`). Examples: blocking is always on, cookie banners are rejected, translation is on the device, PDFs are Letter or A4 by region, haptics follow iOS (System Haptics, no switch of Plain's, except the haptic music of the intro and of Plain's places, which the music glyph turns off with the music on the screens it plays on), text follows Dynamic Type, the archive default is a week and archived tabs leave after 30 days, Appearance starts on System, and no page appearance is chosen (every site as made).

## Options live on the object

- **Page sheet** (More, or a long press on the pill; Arc's page sheet in Plain's paper): a bottom sheet sized to its content (on a phone on its side too: on the bottom edge, at most 80% of the window's height so the page shows above it, its rows scrolling inside; upright it stops a little short of the top, so its handle never sits where iOS starts Notification Center), a popover under More on wide screens (regular width and regular height; a Pro Max on its side gets the sheet, and so does a window that turns compact with it open), drawn by Plain: card and arrow one paper surface with the cards' hairline edge (never a glass arrow or rim around paper). **One order on every screen and in every state; a block shows only where something in it applies and otherwise drops out, never moves** (docs/decisions.md, "The page sheet, simplified"). Top to bottom: the **address row**, a capsule card with Back and Forward (dimmed at a limit), the host (a tap edits the address in the field, with Copy inside it; Return loads in the same tab; with two or more profiles the profile's name under it, quiet: "Work"), Copy Link (a check mark answers in place) and Reload (Stop while loading, `stop.circle` in the same slot: an X at a sheet's corner reads as "close the sheet"; Safari's in-field X belongs where nothing else can close); a long press on any of its icons shows it large; **tiles**, at most four captioned cards for the page actions people reach for most: Find, Reader, Summarize (on an article in a language the user reads, where Apple Intelligence runs) or Translate (Translated while it is; the two never apply together), Share always last; a tile whose mode is on (Reader while the reader is open, Translated) shows in the accent and turns it off; then **the page's chips**, one captioned row of what people do with this page: Favorite and Read Later (in the accent once kept: the filled star, "Saved"; a tap removes it), Send (Send in Plain, once there is someone to send to) and Comments (Site Comments, where the page has a thread); a lone chip shows as a full row; then **the page's rows**: Listen to Page on an article (while the page is read, the same row is its controls: "Playing" or "Paused" under it, a menu with Previous Paragraph, Pause or Play, Next Paragraph, Speed and Stop Listening, which stays open and changes in place), **Site Settings**, Save PDF to Files (on a PDF); then, on wide screens, **the window's chips** (Open in Other Pane, or Swap Panes and Close Pane; Side Pane, in the accent while open; Other Windows, a menu); then Leave Private (private tabs only), Downloads (while its list has a row, "1 in progress"), and last **the places** as captioned chips: New Tab first where the bar has no "+" (the phone bar), then History, Reading List, Packages, Favorites and Settings (New Tab alone with them is a row of its own: six chips do not fit the SE); where the phone bar's tabs slot is the grabber, New Tab and Show All Tabs ("All Tabs") are a tabs row of their own above them. **Site Settings is everything Plain remembers for the site**, one menu: Zoom first (magnifier minus, the percent, magnifier plus, side by side; a step keeps the menu open and shows the new size; the percent resets, never dimmed), then Hide Distracting Items (Hidden Items once the site has some: Hide More Items, Show Hidden Items), then Desktop Site, Content Blocking, Open Blocked Pages, Privacy Report once a tracker was blocked on the page ("3 trackers blocked", opening the page's report), Cookie Banner Blocking and Page Appearance (captioned "Appearance" there, under the site's name: the longer title was hyphenated on the narrower phones), each named for what it controls and checked while on, then Pop-ups once the site tried to open one or is allowed ("Allowed" or "Blocked" under it), then the permissions the site asked for. **What is not in the sheet, and where it is:** New Private Tab, Reopen Closed Tab and Archived Tabs are with the tabs they act on (the tabs button's long press, the switcher's Private side, More menu and archive notice, the start screen's shortcuts; Reopen also the close toast and ⌘⇧T); Print and Save as PDF are in the share sheet, where Safari and Chrome keep them. No "More" inside More: only Site Settings, Other Windows and, while a page is read, Listen's controls open a menu. The default sheet on a page fits the narrowest iPhone (SE) and the Duo's outer screen without scrolling. Where the rows are taller than the room, popover or bottom sheet, the gaps between them close up as far as needed (12 down to 4 pt, all the same; `PageSheetSpacing`), nothing else gets smaller. A bottom sheet that would still cut its last row (a phone on its side) keeps the regular gaps and scrolls. The blocked-trackers count lives in Site Settings' Privacy Report, not on the sheet's face: WebKit gives no public count, and Plain's own count is honest but partial (docs/decisions.md, "Privacy Report").
- **Address bar, the page's address in the field:** a tap on the pill over a page opens the field with the page's full address, all selected, and Copy (`link`) inside the field at its trailing end. Typing over it (or pasting, dictating, clearing then typing) is a new query, and putting the caret in the address and changing part of it edits this page: both load in the same tab, as in Safari and Chrome, so Back returns to the page in that tab's history (owner, 2026-11-30: "Same tab"). A row or a favorite picked from the field loads in the same tab too. The one exception is the fresh search after four hours away, which opens a new tab over the page the user came back to. Copy shows only while the address is untouched. No row under the field stands for the page. On the search engine's results page the pill shows the query, and a tap brings it back selected, to refine in the same tab. The page sheet's host opens the same field with the caret at the address's end. New tabs and the start screen open the field empty.
- **Finding an open tab:** typing in the field offers open tabs that match as "Switch to Tab" rows (`square.on.square` in the accent, the title over "Switch to Tab · host"; "Switch to Window" for another window's), nearest the field, before the page rows; a tap shows that tab instead of loading it again. In the switcher, More → Search Tabs (⌘F) opens a sheet that finds the list's open tabs, then its archived ones.
- **Inline completion:** typing the start of a site you visited draws the rest of its address selected after the caret ("git" + "hub.com"), and its row sits nearest the field; Return goes there, Backspace takes the completion away, Right Arrow (or End, Tab) makes it text. Hosts first, a path only once typed into; never a search, never a private tab's page; no setting (docs/state-rules.md, "Search field").
- **The search sheet (Arc Search's, in paper):** the pill grows into a paper card over the dimmed page; the field ends at the card's top (18.7% down the screen), rows run top down under it, and the card runs to the bottom edge behind the keyboard. In the empty field: a microphone (dictation on the phone) and Browse for Me; once typed in, the clear button. The way out is always visible: the handle at the sheet's top (swipe down, or tap it) and the dimmed page above (tap it); under a top bar, Cancel beside the field. Nothing beside or in the sheet offers Messages: someone typing an address has not asked to message, so its bar button does what its neighbours do (owner, 2026-12-22). Spec and frames: docs/research/arc-address-expand.md. Under a top bar (iPad, the unfolded Duo) the sheet stands in the middle of its page, the field and Cancel centered in it as one.
- **Page Appearance, apart from Plain's own** (docs/decisions.md, "Page appearance"): three themes for websites, never Plain's colors: Dark (every page dark: the site's dark design, else Plain darkens it), Light (every page light: the site's light design, else Plain lightens it) and Off (exactly as the site made it). It is a theme for pages, not a dark-mode switch: both directions work the same, and pictures, video, canvases and emoji are never inverted. Nothing is chosen at first. The first page that could use it offers it once, in a small card by the address bar: in Plain's dark colors a light-only page offers Dark ("Page Appearance" / "Show every website dark, even ones made only in light?" / No Thanks, Use Dark), in its light colors a dark-only page offers Light in the same words mirrored (Use Light). A pick from the page's control is for that site only, the first one too; the default changes only on purpose: Use for All Sites, Settings, or that card. The control is a glyph at the pill's leading edge while Plain changes the page (a moon, a sun, or a slashed circle for a site Off against a default); its tap opens the menu, whose title says whether it shows this site's choice or the default. The menu's three items say what they do in one line each ("Light sites turn dark", "Dark sites turn light", "As the site made it"). Site Settings has the same menu; Settings has the default under Appearance, as its own row with no footer: "Page" in its name keeps it apart from Plain's own colors. A page that is dark for what it shows (a player, a map, a photo viewer, a code editor) is never lightened.
- **Automatic, with a way out:** cookie banners are answered (rejected where the banner allows it) on every site, and a foreign page offers Translate Page in its menu. Each has its switch or item on the page, never in Settings. The one hint Plain gives about a feature is a single toast the first time ever it applies ("This page is in French", Translate); after that the menu is the way.
- **On-device AI:** Browse for Me is a row under the search field while the text would search, and a button in the empty field that arms it for Return; Summarize Page is a tile in the page sheet on articles, and a pinch in on the page at its smallest zoom. Both write on the phone with Apple Intelligence and are left out where it can't run (no hint, no dimmed item). The summary is a paper sheet with its title and Done pinned at the top: the query or page title in New York, an honest progress line, then short headings and bullet points, each ending with small numbered citations in Lagoon that open their source, and the numbered sources at the end. A finished summary ends with one quiet Report row (a flag and "Report" in the ink's secondary step): its sheet shows exactly what Plain gets and asks why, and the row then reads "Reported" with a check. No nag, no prompt to report.
- **Pop-ups** (docs/decisions.md, "Pop-ups"): a page opens a window only from the user's tap, as
  in Safari and Chrome. One it tried without a tap is held back and said once per page load, in a
  toast: "Pop-up blocked" ("3 pop-ups blocked"), Open. Open opens that one, as the page's
  child tab; a long press on Open offers Allow Pop-ups for the site. Site Settings has the same
  choice as Pop-ups. No setting, no dialog, never a second notice unless one comes right after a
  tap on the page.
- **Switched-off features** (camera, microphone, location, Photos, cellular data; research in
  docs/research/permissions-states.md): Plain never asks or explains at launch, and puts no screen
  before iOS's own prompt, which appears when a site first asks. Right after the user says no
  there, nothing more. Later, when something the user or a site wanted is blocked by a switch of
  Plain's in Settings, one line says so where it happened, in Plain's words: a toast ("Camera is
  off for Plain", "Saving to Photos is off for Plain") with Settings, which opens Plain's page in
  the Settings app; on the error page, "Cellular data is off for Plain." with Open Settings. A
  site's request is explained once per site until the switch changes; Save Image and Dictate, the
  user's own actions, every time. Screen Time's limits are explained with no button, since Plain's page can't
  change them. Never an alert, never a dead button, never a repeated nag; silent where nothing
  wanted is blocked (Spotlight, Handoff, Siri, Low Power Mode). Site Settings lists the
  permissions a site asked for with their value, "Off in Settings" included.
- **Context menus on links, tabs and favorites:** a link's menu (`LinkMenuRules`): Open in New Tab, Open in Private Tab (web links on a regular page), Open in Background, Open in Other Pane (with a second pane on screen), Open in New Window (where the system takes another window); Copy Link, Share; Download File (web links); and on an image, Save Image and Copy Image. A tab card's menu: Open in Other Pane where a split can show, Copy Link, Share, then the close items below. A favorite's long press: Edit Favorites (renaming and order are in the editor). No menu pins a tab.
- **The close items, in one order on every tab menu:** Close Tab (or a split's Close for each half), then Close N Other Tabs, then (the tabs button only) Close All N Tabs, in the menu's last section, destructive. Close Other Tabs is on the tabs menu, a switcher card's, a strip tab's, a sidebar row's and a split entry's menu, and ⌥⌘W; it closes the rest of that tab's list (its mode and profile; a split partner and pinned tabs stay).
- **The pill's lead word:** the resting pill says one quiet word before the host, in the
  security word's place and style: Private, then Reader or Translated, then Not Secure
  (`PillLead`; docs/decisions.md). The page sheet's host still says Not Secure under any of them.
- **Profiles live in the tab switcher, not Settings:** with a second profile a capsule over the cards names the profile shown, and its menu switches, makes, renames and deletes profiles. While Personal is the only one, New Profile is in the switcher's More menu. Clear History and Data clears every profile. The capsule only changes the list shown; the window moves to a profile only when the user opens a card, New Tab or an archived tab in that list (a Reopen there brings the card back to the list; closing its last card keeps the list on screen, empty, with its Reopen). No other control changes the window's profile, and none asks: the strip, the sidebar, the swipe, ⌘1–9, undo, links from other apps and the split entries all stay in it (F14 of the tab model).
- **Swipe actions:** quick actions with no confirmation, for example close a tab or delete a history row.
- **Confirmations:** only for destructive actions that affect a lot, for example Clear History and Data or Close All Tabs. Close All asks once in both modes, with the same words on every surface (the tabs menu, the switcher's More): "Close All 5 Tabs", "Close All 3 Private Tabs" (`CloseAllWording`; owner D8 = A, 2026-11-30). It closes only the mode and the profile on screen (private: every private tab of the window) and never changes the mode. Close Other Tabs asks the same way when it closes more than one: "Close 7 Other Tabs", "Close 3 Other Private Tabs" (`CloseOthersWording`); one other tab goes at once.
- **A confirmation comes from the control that asked** (owner, 2026-12-09, on the Duo: Sign Out's and Delete Account's came up at the top of the screen). The system shows it as a popover pointing at that control (on iOS 27 the phones too; a wide screen, the Duo's inner screen or an iPad, always), so the dialog hangs on the control itself (SwiftUI's `confirmationDialog` on that view; UIKit's action sheet with that view or bar item as `sourceView`/`sourceItem`), never on the screen or a list. Its anchor is never inside a disabled or conditional container: the dialog goes after the control's own `.disabled` (a dialog takes the enabled state of the view it hangs on), and on nothing that can go while its question still stands. One state still asks, so only one question is ever up. A question no control asked (a sign-in that reached another account, a code to type) is an alert, which the system centers; one too tall to sit beside its control at the accessibility text sizes (Start Fresh's, Sign Out's, Delete Account's) is Plain's own question sheet instead: its words scroll and both answers stay whole at the bottom (the system's alert cut its Cancel there on the Duo's inner screen).
- **Quiet destructive actions** (owner, 2026-12-09, the Passport's Delete Account): a rare destructive action on an account screen is a quiet red text button, last on the screen. Red words (`Style.destructive`, the system red) in the body's regular weight, no fill, border or card, centered under the last card and set apart from it (48 pt), in that card's footer, never a row of its own (a row's button takes taps across the row), never in a menu, so people who look for it find it (App Store 5.1.1(v) for Delete Account). Its target is the words plus a margin, at least 44 pt tall, never the screen's width; a press dims the words. It keeps its confirmation, the sentence that names the loss. Everyday destructive actions (Sign Out, a request's Delete) keep their rows and buttons (`QuietDestructiveButtonStyle`).
- **Gestures are shortcuts, never the only way.** Every gesture has a menu equivalent, and menus name the gesture where it helps ("Next Tab — or swipe the bar left", one short line each).

## Gestures and keys

Safari's, so a Safari user's hands already know them (inventory and sources:
docs/research/gestures.md). Each acts only where its control would (docs/state-rules.md,
principle 3); with nothing to do a gesture bumps, a key does nothing.

| Gesture or key | Does | Where | Same as |
|---|---|---|---|
| Swipe the address bar left / right | Next / previous tab; past the last, New Tab | Every bottom bar; the pill in the top bar | Tabs menu: Previous Tab, Next Tab |
| Swipe up from the address bar | All tabs. On the phone bar the page follows from the finger's first points | Bottom bars (not the top bar, not with side tabs) | Tabs button (the phone bar: the page sheet's Show All Tabs), Show All Tabs |
| Push the address off its own edge | Hides the controls. The bar follows the finger; let go short of 24 pt and it returns | Down on a bottom bar or its small pill, up on a top bar's address or its slim band; web pages | More: Hide Controls |
| Edge swipe from the leading edge | Back: in Reader, closes it (the reader follows the finger); then the page's history; on a link's first page, back to its opener | Every page | Back |
| Edge swipe, or a swipe toward the trailing edge from anywhere (iOS 26's full-width swipe) | Back to the screen before, following the finger; let go short and it stays. In a conversation a swipe right on a message is a reply; off a message, or from the edge, it is Back (iMessage's rule) | Every pushed screen: Messages' conversations (also in the side pane, where it goes before the pane's close swipe), Settings' and the Passport's pages, About's credits | Back |
| Swipe down on a sheet | Close it (the system's) | Every sheet without a Back; a sheet that must not lose work holds (Report while sending) | Done |
| Edge swipe from the trailing edge | Forward while the page has somewhere forward; else, on the Duo's inner screen, opens the side pane | Every page | Forward; More: Show Side Pane |
| Pull the page down | Reload: the arrow runs through the brand's colors, fills with Lagoon when armed (haptic) and spins until the load ends | Loaded pages, not the reader or an error | More: Reload |
| Pinch in on a page at its smallest zoom | Summarize the page (Arc Search's): a firm tap as the fingers close past 70 %, a tick if they open back; lift armed and the summary opens. It was All Tabs on the inner screen (Safari on iPad) until 2026-12-02 | Every screen, wherever Summarize Page is offered; a pinch that starts zoomed in stays zoom | More: Summarize |
| Pinch, double tap | Zoom the page (WebKit) | Every page | More: Zoom |
| Tap the status bar | Top of the page; with the bar hidden, the bar first | Every page | — |
| Tap the bottom edge | The hidden bar back | While the bar is hidden | — |
| Long press Back / Forward | The pages it can reach, nearest first | Where the page has history that way | — |
| Long press Tabs (the phone bar: hold More) | New Tab, New Private Tab, Previous / Next, Show All, Reopen Closed Tab (not in private), Archived Tabs, windows, Close Tab, Close N Other Tabs (asks with more than one), Close All N Tabs or Close All N Private Tabs (asks first, both modes) | Always | More, the gallery's More |
| Long press the pill | The page sheet | A page | More |
| Long press a link or image | Preview and its menu | Every page | — |
| Swipe a card up | Close the tab (Reopen toast) | The gallery | The card's menu |
| Drag a tab onto the middle of another tab's row and rest | The two become one split: the row's tab on the left, the dragged one on the right, focused, and the split shows. Between two rows the drag reorders, as before | The sidebar and the strip, where a split can show | A row's or a tab's menu: Open in Other Pane; VoiceOver (the sidebar): Split with… |
| Hold a pinned chat and move (Messages) | It lifts; the other pinned make room; the drop keeps its place on every phone of the account. A hold without moving opens its menu | The pinned grid, two or more pinned | VoiceOver: Move Before, Move After |
| Pinch apart on a split's row or entry | Separate Tabs: two rows (tabs) again, the left half in the split's place | The sidebar and the strip | The menu: Separate Tabs |
| Shake, three-finger swipe left, ⌘Z | Undo Close Tab: the last hand close | After a close, outside a field | The Reopen toast; Reopen Closed Tab |
| ⌘Z, then ⇧⌘Z; shake | Undo, then redo Split Tabs or Separate Tabs | After a split made or parted from the list, while a field or a form has no typing to undo or redo; not in private | The split's menu: Separate Tabs |
| ⌘T / ⌘⇧N | New Tab (of the list on screen) / New Private Tab | Always | Tabs menu |
| ⌘W / ⌘⇧T | Close Tab / Reopen Closed Tab | Where the menu offers them | Tabs menu |
| ⌥⌘W | Close Other Tabs (asks with more than one) | Where the tabs menu offers it | Tabs menu, a tab's menu |
| ⌘L | The search field | Where the pill can open it | A tap on the pill |
| ⌘R / ⌘. | Reload / Stop | A page | More |
| ⌘[ / ⌘] | Back / Forward | Where the button is enabled | Back, Forward |
| ⌘F, ⌘G, ⌘⇧G | Find on Page, Find Next, Find Previous; ⌘F over the switcher: Search Tabs | A page; ⌘G while the find bar is open; the switcher where its More offers Search Tabs | More: Find; the switcher's More: Search Tabs |
| ⌘D / ⌘⇧D | Add to Favorites / Read Later | A page that can be kept | The page sheet |
| ⌃Tab, ⌘⇧] / ⌃⇧Tab, ⌘⇧[ | Next / previous tab | With a tab that way | Bar swipe |
| ⌘1 to ⌘8, ⌘9 | That tab of the list; ⌘9 the last | The list on screen | Tap a card |
| ⌘⇧\ | All tabs; again, back to the page. Over the open search field too: the field closes at once and the page (a New Tab: its resting start screen) zooms into its card | Where Show All Tabs is, the field open or not | Show All Tabs |
| ⌘⇧R | Reader on or off | Where Reader is offered | The page sheet |
| ⌘+ ⌘− ⌘0 | Zoom in, out, actual size | A page | More: Zoom |
| ⌘Y | History | Always (beside the page on the inner screen) | More: History |
| Escape, ⌘. | Closes the search field; Escape also the overview | Only there; elsewhere the page's own | Swipe down, a tap on the page |
| Space, ⇧Space, arrows, ⌘↑ ⌘↓ | Scroll the page (WebKit) | A page, with a hardware keyboard | — |

Holding ⌘ lists the shortcuts where the system shows that overlay. VoiceOver and Switch Control
get the bar's gestures as actions on the pill (Previous Tab, Next Tab, New Tab, Show All Tabs),
and the two-finger scrub closes the search field or the overview.

### Forms with the keyboard up (2026-12-05, keyboard pass)

Every text field lays out on every screen Plain supports with the keyboard up
(`KeyboardCaptureTests` on the matrix rows, docs/device-matrix.md):

- **The open field and its one line stay above the keyboard.** A form's scroll view scrolls them
  clear once the keyboard has risen (`PassportSignInForm`, `revealsAboveKeyboard` for List notes),
  and again when a line, a suggestion or a button arrives under the field. A sheet or page with a
  form ends at the keyboard's top (`KeyboardFittingSheet`, the intro's steps view), so SwiftUI
  never counts the keyboard twice. A sheet takes that room when the keyboard moves, never while
  the sheet does, and its content ignores SwiftUI's own keyboard room (`KeyboardFree`): dragged,
  its page moves as one picture, its foot behind the keyboard, and lays nothing out
  (`SheetDragTests`).
- **The whole form when it fits.** Where the form fits over the keyboard it is all kept in view,
  so its last control (the intro's Not Now) never hides under the keys; where it doesn't (an
  accessibility text size, a phone on its side), the open field and everything under it when they
  fit, else the open field, its line and the controls under it, and the rest is a scroll away. A
  control is whole or wholly under the keys, never cut by their edge. Over the open field the same:
  where the form can't all be in view, Continue with Apple steps out of sight while the field is
  open (its room kept) and is back with the keyboard down, so it is never half under a header.
- **The intro gives up its picture first.** While a Messages field is open on a phone the dawn
  window closes to a band and the conversation steps aside; they come back with the keyboard down.
- **Composers ride the keyboard** (`keyboardLayoutGuide`); their counter and context rows stay in
  them.
- **A message's menu takes the screen from the keyboard**, as in Messages: a press on a message
  while typing puts the keyboard down for the menu, and the keyboard comes back when the menu
  closes, unless its action takes the field (Reply, Edit) or leaves the conversation (Open).
- **A held message lifts by itself.** The message (its bubble, card or photos, with a photo's
  caption and its reactions) rises out of its row in its own outline; the system's lift, shadow
  and haptic, nothing of Plain's added. Everything else in the row stays where it is and blurs
  with the conversation behind the menu: the sender's face and name, the state under the
  message, the faces of who read it, earlier versions. No row comes or goes from the press
  until the menu has closed: a message that arrives then comes in once the system reports the
  close over (about 1 s after it begins), so the held message lands in the row it left. A change in place (a
  reaction, who read it) shows at once. Text with no bubble (emoji alone) lifts with no plate and no
  shadow. Reduce Motion: the system's own crossfade.
- **A link's card in Messages (2026-12-07; docs/research/post-previews.md).** Top line: the
  site's mark (an SF Symbol from `CardSite`, never a logo), who posted it (the author, else the
  handle, else what the address is: "Instagram reel", "Reddit", the host), and the site's name at
  the line's end. Then the picture at its own shape (9:16 for a reel or a Short, never taller than
  340 pt), with a play glyph for video and the length where the site says it. Then two lines: a
  post's caption, a page's headline, a song's title. A card with nothing read adds its address
  and never says only "Link". A person's or a page's own address (a profile, not a post) shows its picture as a small square beside the words. Words that only repeat the first line are left out. In the composer the card's row shows as soon as a link settles,
  with a spinner where the picture goes; Send waits for it 1.5 s at most.
- **Photos, videos and files in Messages (2026-12-07, owner: "should feel native to our app").**
  + leads the composer's field (Photos, Camera, Files); what is picked has its place in a tray above the
  field at once, with the sending bar at its foot while it is read, and goes with the text as its caption. A photo or a video pasted into the field (or, on
  an iPad, dragged onto the composer) joins the same tray, with no words of its own. **A picked photo or video opens before it is sent**
  (owner, 2026-12-23): its tile is 112 pt high in the picture's own shape (down to 72 pt where the
  keyboard leaves little of the chat, and lower on a phone on its side, where the field comes first; under 56 pt play stands at the leading end and × at the other, with no length), with a play sign in its middle and × in its corner, both on the same
  dark disc; a tap zooms it into the same viewer, and back into the tray. One photo is a rounded bubble at its own shape; two
  or more stack as cards (Messages since iOS 17) that a sideways swipe goes through and a tap
  opens as a grid. A tap on a photo zooms it out of its bubble into the viewer (ui-motion §4.1),
  which pages through the conversation's photos and videos, pinches, double-taps, and swipes down
  back into the bubble. A video opened by a tap plays by itself. The user's own plays from the
  moment its bubble is there, whatever its send does: nothing of the
  send stands in its middle. **The sending bar** (owner, 2026-12-22: "C") is 3 pt high and as wide as
  the picture, under it, in the row "Delivered" takes over, so nothing moves when it does. It is one
  bar from Send to the server's answer and only moves forward; it shows only what happened, with no
  creep. A small × in the picture's top left corner cancels, as the message's menu does; on a file the
  × is its icon. Where the header covers that corner (the closed Duo with its keyboard up), the × stands
  at the top of what is in sight, so stopping stays one tap. The bubble opens with the tray's picture and keeps its picture when the smaller copy
  takes the picked one's place. A message sent behind an upload says "Waiting to send". An upload that
  ends above a newer message closes its row once, only while nobody touches or scrolls the chat.
  **Someone's photo or video has the same bar** while it loads, from its first frame, one for all of a
  message's items; the bubble has its final shape and the blurred picture meanwhile, with nothing over it. When
  it is here the bar fills and fades, and its row stays, empty, until the chat is next opened: nothing
  a person reads moves for it. Files are bubbles with their
  icon, name and size, opened in Quick Look.
- **A photo or video picked in Files goes as what it is** (2026-12-22): by its content, the photo
  picker's way. What Plain can't show, an animated GIF, a picture of several pages, RAW and
  Photoshop files stay files. A photo or video that came as a file keeps its row, and a tap opens
  it in the same viewer. What a tap loads opens once it is here, if the person is still looking.
  Plain never asks to read the photo library: the system picker hands copies over, and Save adds
  with add-only access.
- **A shared post opens over the chat, not in a tab (2026-12-07, owner: "a sort of web view that
  gives me the option to make it into a tab").** A card's tap zooms its post out of the card into
  the post viewer: Plain's header (Close, the page's title and host, Open as Tab, a menu with
  Share and Copy Link) over the post. Close or a swipe down on the header puts it back in its
  card. "Open as Tab" is the only way a post becomes a tab, and it moves the page as it is:
  nothing reloads and a playing video keeps playing. Beside the side pane the viewer takes the
  page area and the chat stays (docs/state-rules.md, "The post viewer").
- **Post View** (docs/decisions.md, "Post View"): Plain's own view of a social post, the
  platform's official embed under Plain's header (who posted, where) with **Show Website**, a
  tinted capsule, always on screen. The pill leads with "Post View", as with "Reader". It shows
  by itself when a post's link stays in Plain, never in place of the platform's app; Show
  Website, Back or the platform's refusal leave it for the real page in one crossfade. It runs to
  the bottom edge of the screen, as a page does: a post scrolls behind the address bar and its last
  line rests above it; a video that fills the frame keeps its picture and controls clear of the bar,
  and its black goes on behind it. Below a post's end shows the post's own white where the embed is
  always white (Instagram), else Plain's ground: no block of another color behind the bar.
- **A message's actions are where Messages has them**: the long press (reactions on top, then
  Reply, Copy, Save, Edit, Undo Send), a swipe toward the trailing edge to reply, a double tap on
  its text for the reactions alone. Undo Send for 2 minutes and Edit for 15 (5 times), as in
  iMessage; "Edited" under the bubble shows the earlier versions.
- **No number pad on iPad.** iPadOS shows it as a popover by the field: it covers what stands above
  the field and takes the first tap on any button. The 6-digit code has the full keyboard at its
  numbers there (`emailedCodeField()`), and only its digits count.

### AutoFill (2026-12-07)

Addresses and cards fill web forms with one tap (docs/decisions.md, "AutoFill for addresses and
cards"; when each part shows: docs/state-rules.md, "AutoFill").

- **The suggestions float over the keyboard's top edge** in one glass capsule (Paper; Coal in a
  private tab), as wide as its content, centered, arriving and leaving as a toast does. Each is a
  glyph and a few words: the address glyph and the name ("Ada Lovelace"), the card glyph and
  "•••• 4242" (the brand before it with more than one card). More than fit scroll sideways. The
  keyboard's own bar (Previous, Next, Done, the system's passwords) is never replaced or covered,
  and the page scrolls the focused field clear of the capsule.
- **One tap fills the form.** No preview, no confirmation, no popup. A card asks for Face ID
  first, by the system's own sheet ("Fill Visa •••• 4242"); the suggestions dim while it asks.
- **Another site's frame says so:** the host follows the card in secondary ink
  ("•••• 4242  js.stripe.com").
- **What could not happen is said in the capsule**, one line in place of the suggestions, for a
  toast's time (a toast would sit under the keyboard): "Couldn’t confirm it’s you. Card not
  filled."
- **Saving is one toast with Save**, after the checkout: "Save Visa •••• 4242?", "Save this
  address?", or both in one question. Then "Saved to AutoFill". Never an alert, never twice.
- **Settings > AutoFill** is two lists, Addresses and Cards, each ending in its Add row (accent),
  with no footers (owner, 2026-12-09: "too wordy"). The one line is the blocked state: with no
  passcode Add Card dims and "Set a passcode to save cards." shows under it. Rows delete by
  swipe, as History's do. A card's row never shows its number; opening it asks first. The
  editors' fields carry the system's content types, so the keyboard offers the user's own
  contact card. A filled field keeps its name, small above the value ("First Name" over "Ada"),
  and the card number wraps at large text sizes rather than hiding its last digits. The card editor has Scan Card on top where the device can read text with its
  camera, and no field for a security code; its only line is a problem with what was typed.
  Settings' AutoFill row has no footer: its value says what is saved.
- **Glyphs:** `Glyph.address`, `Glyph.card`, `Glyph.scanCard` (docs/ui-motion.md).

### The Return key (owner, 2026-12-05)

Every text field's Return says what it does and does it, as iOS users expect:

- **A field with another after it** (the profile's name, then the username): Next, and Return moves to that field.
- **The last field of a form:** a label that names the action, and Return performs it. Email: Continue sends the code. Username and the name-only step: Continue. Add Friends: Search looks the username up. A group's name and the Passport's name: Done saves (with nothing changed it only closes the keyboard). New Group's name: Done creates the group once two people are picked; before that it only closes the keyboard, and the line under the field says what Create waits for.
- **When the action can't run yet** (an address that can't be one, a username that is taken, too short or still being checked, a name that breaks a rule): Return never submits and never goes dead. The keyboard stays up and the one line under the field says why, with the "nothing there" haptic. A username still being checked continues by itself once it is free; after a failed check, Return checks again.
- **The 6-digit code** has the number pad, with no Return (on iPad the full keyboard at its numbers): the sixth digit sends it.
- **Composers** (a chat, Site Comments) and multi-line notes (a report): the on-screen Return makes a new line, as in Messages; Send is the button. On a hardware keyboard Return sends and Shift-Return makes a new line (text still being composed, such as Japanese input, takes Return to confirm it).
- **Keyboard and content types fit the field:** email address with AutoFill for the email, one-time code for the code, name for names, and no autocorrection or capitals for usernames.

## Chrome

- The page gets the screen. Controls show only while they apply, for example the progress bar while loading or a "Reopen tab" toast after a close.
- No badges, banners or standing overlays. One exception, the owner's (2026-12-07): Messages' unread shows as the system's red dot on the bar's Messages button and on the side pane's Messages segment. Nothing else wears a badge. And one notice, also the owner's (2026-12-22): a message that arrives while Plain is in front shows as a sticker put on the top of the page for a few seconds (docs/state-rules.md, "The in-app notice"). A person speaks in it. What the app has to say stays in the toast at the bottom.
- **Messages is a button of Plain's own bar** (every layout, owner 2026-12-07: "add the messages button to the side bar and equivalent in other screens"): by the pill in the phone bar's trailing capsule (Messages, More), the top bar's (Messages, Tabs, New Tab, More; on the Duo's inner screen Messages and Tabs are a pair on the pill's other side, away from the clock), the skinny bar and the Duo's vertical bar, on pages and the start screen, private tabs too. It is the one way in: no Messages in More, the pill or under the start screen's mark. Selected (filled, in the accent, on its circle: ui-motion.md, "On is a circle") while Messages is on screen; a tap then goes back to the page. Beside the Duo's vertical bar, Messages filling the window rests the page's buttons.
- **Listen to Page sits in the pill while it reads** (every layout): headphones at the resting pill's leading end, before Site Comments and Page Appearance, on a filled disc in the accent while the voice speaks and bare in the ink while it is paused (the state is in the shape, not only the color), on every page of the window, so the voice that goes on over every page is always one tap away. Its tap is the controls (the page's title; Previous Paragraph, Pause or Play, Next Paragraph as one row that keeps the menu open; Speed; Stop Listening). It never yields to the host. No player bar over the page: the content keeps all its room. The lock screen and AirPods have the same controls; a private tab's page shows there as "Private Page" (docs/decisions.md, "Listen to Page").
- **Site Comments sits in the pill** (every layout), at the resting pill's leading end opposite Reload, sized and weighted as Reload, in the ink, on every page with a thread, then Page Appearance toward the host. They go with the open field and fade with the collapse as Reload does. A glyph arriving fades in place and the ones after it slide one place (`Motion.content`).
- **A package sits beside Site Comments on a carrier's tracking page** (every layout; packages-from-page, owner 2026-12-19): `shippingbox` right after Site Comments, toward the host, when the page's address holds a tracking code; a tap opens Add Package with the code and carrier filled in and the name focused. Once the code is saved it is `shippingbox.fill` in the accent and a tap opens the package. Same size, weight, fade and collapse as Site Comments; on a pill too narrow for every glyph it gives its room after Messages and before Site Comments (docs/state-rules.md, "A host too long for the pill").
- **The floating controls read over any page.** Liquid Glass shows the page almost unblurred, so
  each glass control on the page (the pill, the button capsules) has a paper ground under it
  (`ChromeScrim`): the glass's own shape, its edge softened over 2 pt, nothing past it, inside
  the control so it moves and fades with it. Never a band, never a halo: the page shows in the
  gaps between capsules, so they float apart.
- **The phone bar's tabs slot is a grabber, not a button** (owner, 2026-12-11; docs/state-rules.md,
  "The phone bar"; lead, variant B): a sheet grabber's capsule (36 by 4 pt) inside the pill's
  glass at its top inner edge, as a sheet's grabber sits inside the surface it moves. In the bar's
  own ink at low contrast, on its material, never over the page, so it never reads as a mark
  through the page's words, and it costs no page. It takes no touch: the swipe up from the bar is
  the switcher, More's hold the tabs menu, the page sheet's Show All Tabs the tap. It shows at
  every text size. The Duo's bars and the top bar keep Tabs.
- **Compact height (an iPhone on its side) is one bottom row,** as Safari keeps one row there:
  Back and Forward in a capsule at the leading end (both slots kept; Forward hides in place), the
  pill in a fixed place, Messages and More in a capsule at the trailing end, the grabber inside the pill. About 17% of the height at rest, nothing while reading.
- **A New Tab card:** an empty tab's card is its start screen in miniature (the mark, the sentence, the
  Search button and shortcuts as the tab showed them), titled "New Tab", Coal on a private one, with a
  neutral magnifier where a page's card has its site icon. In the strip and the sidebar its row is
  "New Tab" with the same magnifier on the tile (the private mark on a private one), never a blank
  tile or a globe.
- **Tab cards carry a ×:** top-trailing in the title row, a 24 pt plate (ink veil; Coal on private cards) inside a 44 pt target, a bold 10 pt glyph in secondary text. A tap closes the tab with the same lift-and-fade as the flick, and a soft haptic. The target never takes a lift or a sideways scroll: a drag that starts on it still lifts or scrolls. VoiceOver: "Close <title>", right after its card.


- **Private mode shows in the chrome itself, never on the page:** Coal glass (black
  paper, `Palette.coal`, one step lifted) drawn dark on the pill and buttons, the private mark (Plain's P with
  its eye closed, `Glyph.privateMark`, in Coal's pale paper white, `Palette.coalInk`) and the word "Private" before the host, the mark in the field over a
  dark keyboard and a Coal search sheet, the empty private tab's start screen drawn dark on Coal
  with a low glow of its ink, the big mark's window Coal with the eye closed, and titled "Private", and the "Private | Tabs" switch with the shown side
  filled (Coal's ink, dark words on it, for Private). Neutral in every step: never navy (the dark app), green, violet,
  brown or orange. Never the colour alone: beside a black page the paper's grain, the lifted steps with
  their edge, the mark and the word say it together. The two sides are always named; the way out is the other word
  ("Tabs") or "Leave Private", which More holds on every private tab, a page too (owner D2 = B,
  2026-11-30: no Private label on the strip or the sidebar). Closing tabs never leaves private:
  the last private tab's close and Close All Private Tabs end the private session and leave a
  fresh empty private tab (owner D3 = A, D10 = A), and a link from another app opens in a new
  private tab (D11 = B). Leaving is always the user's choice.
- **On wide screens private is a mode, as on the phone:** the strip and the sidebar list the
  shown mode's tabs only, never the two mixed; the strip shows from that mode's second page tab
  (one tab too with Above, D7 A), the sidebar from the first. The mode control is the tab
  switcher's Private | Tabs, on every screen, and, beside the skinny bar, the sidebar footer's
  Private switch (owner, 2026-12-01: "private mode can be toggled from the side menu where the
  tabs are"); the strip has none (owner, 2026-11-28: "keep the main interface clean"). Quiet ways in: the "+" long
  press, the tabs menu and More (New Private Tab), ⇧⌘N, a link's Open in Private Tab. Ways out:
  More's Leave Private, the "+" long press (New Tab), the switcher's Tabs side.
  While private the strip, the band and the whole sidebar column are Coal. A split shows one
  mode.
- **Wide screens (the Duo's inner screen) follow Safari there:** one top bar under the status bar,
  Back and Forward at its leading end, the address in the middle (at most 560 pt), Messages, Tabs, New Tab
  and More at its trailing end; on the Duo even pairs, Messages and Tabs before the address, New Tab and
  More after it (docs/research/duo-bar-composition.md). The system's vertical bar is off, so the page has the full width. Tab
  Layout Above adds a 34 pt row of tabs under the bar's controls, on the bar's own band (no
  surface of its own), one tab too; Left and Right show a 52 pt
  rail of site icons beside the page instead, in landscape and portrait, which widens to titles
  (a drag, or Show Titles at its foot). Beside the sidebar the bar is **skinny** (owner,
  2026-12-01): the sidebar's toggle (`sidebar.leading` before Back with Left, `sidebar.trailing`
  after the pill with Right, the tabs slot's place; its long press the tabs menu), Back, Forward
  and a compact pill (36 pt of glass in the 44 pt row, subheadline text, a small Reload); no Tabs, "+" or More. The sidebar holds what left the bar: New Tab
  on its first row, then the tabs, then a footer under a hairline with the Private switch (a
  filled private mark on a tile of Coal's ink while on), All Tabs (the switcher; its long press the tabs menu),
  More (the page sheet, Settings inside) and Show Titles. It shows from the first tab, never
  coming or going as tabs open and close; the toggle hides it (the page takes the width back in
  the same spring) and a swipe in from its edge shows it again where the page has no history that way (with history the edge goes back or forward, as without the sidebar). Two tabs side by side are one entry, one entry's space everywhere (owner, 2026-12-01): one
  tab's width in the strip and one row in the sidebar, both sites' icons joined and the focused
  half's title, one × (Close Split); one card wide in the wide switcher, its panes at a seam at a
  whole page's scale. It stays while another tab is on screen; its menu is where a split is
  managed: Separate Tabs, Swap Sides, Close for each half, Close Split
  (docs/research/split-tab-entry.md, docs/research/tab-model-2026-11-30.md, section 6.1). The row spans the screen's width less the
  band's insets, its tabs sharing it equally down to 140 pt (then it scrolls), and starts 10 pt
  under the status items. In the row only the tab on screen is a plate (a solid card ringed in
  Lagoon, with its close button); the others are flat on the band with a hairline between them.
  In the sidebar's titled rows every tab is its own plate (the others a veil with a hairline). Where the status items keep
  to a corner (the inner screen) the bar sits on their row, in both orientations, from the first
  frame (their region is assumed at the top-right until the system reports it): the top area is
  the row and its gap, 74 pt there (Safari 84), 82 under the iPad's status bar (Safari 86). Behind the row and the strip is one
  band of Liquid Glass across the pages, from the top edge, as Safari has there; the address
  pill floats on it in its own glass, and the buttons beside it are bare glyphs in ink with no
  capsule behind them (owner, 2026-11-29), each a 44 pt target with the pointer's highlight and
  the button's press dimming; Back and Forward are both always there, dimmed when they have
  nowhere to go. The band reaches under the strip when there is one. While reading the band rises to the status row's height and shows only the site's
  host in a small glass capsule where the address was ("apple.com"), clear of the status items; a
  tap on it brings the bar back. The page's top boundary is the band's bottom in every state: a
  site's fixed header rests under it and nothing in the page moves when the bar collapses or
  comes back; the strip collapses with the field, riding up on the band's edge and tucking under
  the row's band line (never a fade), and on a move up mid-page it comes back with the bar
  (the band's bottom moving with the page under the finger, a fixed header moving down with it);
  the page moving on its own never brings it out mid-page. Private, the band, the host capsule, the strip and the sidebar are Coal, drawn dark. The page's first line starts under the expanded band and slides under the glass. To
  type an address, the pill stays in the bar and the search sheet grows down from it, with Cancel
  beside the field. Chrome at rest: about 11% of the landscape inner screen with one tab, 17.5% with
  the strip at a page's top; 11% while reading.
- **The side pane's divider** (wide screens): the seam between the page and the side pane is a
  hairline with a short ink capsule in its middle (5 × 40 pt, secondary ink, a 1 pt paper edge; no
  glass, it is part of the seam), inside a 44 pt target. Drag it and it rests at Narrow, Half or
  Two Thirds, whichever leave the page 375 pt; drag the pane thin and it closes, drag the page thin
  and the pane takes the whole width (the page keeps its place out of sight, the top bar spans the
  pane). The capsule grows under the pointer and the finger and takes the accent where letting go
  would close or take over. The header's Full Width / Show Page button, the capsule's menu, a
  double tap (back to Narrow) and VoiceOver's adjust do the same without a drag.
- Plus buttons act at once when there is one obvious action, and become a menu only when there is a real choice.
- **Reload lives in the pill** (every layout): at the resting pill's trailing end on a page,
  `arrow.clockwise` in ink; while the page loads it is Stop (`xmark`, Safari's in-field X: inside
  the address nothing else can close), with the progress along the bottom. A tap reloads or stops
  (no haptic: the progress answers). A long press is a menu with one item, Reload Without Cache
  ("Fresh from the site"; `tap` when chosen, since on screen it looks like any
  reload); VoiceOver reads Page Appearance (when it shows), the address, then "Reload" or "Stop" and offers Reload Without Cache as
  an action. Not on the start screen, error pages (Reload), the reader, the open field, the
  collapsed pill and slim band, which are the host alone, or a pill where the site's name would
  not fit whole beside it (measured: stackoverflow.com on the SE's and the 402 pt phones' pill,
  never x.com), where the name takes its room and the page sheet keeps Reload and Stop. The host stays centred in the capsule.
- **More is `ellipsis`** (every layout: the phone bar, the Duo's vertical bar, the inner screen's
  trailing capsule; the gallery's More too): the sign Safari 26, Chrome and Apple's own apps use
  for "more things here". The page sheet it opens holds the page's tools and the app's places,
  Settings among them as a captioned `gearshape` chip. A gear on the button would hide Find, Share
  and Reader behind a picture of Settings (docs/decisions.md, "More looks like More").
- **The phone bar is one row** (every iPhone but the Duo, upright and on its side; owner,
  2026-11-29): Back in a round glass capsule, the pill, then Tabs and More in one capsule. Three
  pieces of glass, four glyphs and the host; about 9% of an iPhone 17's height at rest (it was two
  rows, 16%). Forward joins Back's capsule only while there is somewhere forward: the capsule
  grows toward the pill in one spring and Forward fades in where it lands; Back, Tabs and More
  never move, and nothing changes width while a finger is on the bar. There is no "+": New Tab is
  the page sheet's first tab chip, the first item of the long press on Tabs, the card past the
  last tab, the switcher's "+" and ⌘T. The pill searches in the tab on screen (2026-11-30). A host too long for the pill
  becomes its site alone ("developer.apple.com" reads "apple.com"; where the whole host fits, the
  subdomain is dimmed): never an ellipsis, never part of a subdomain. "Not Secure" becomes its
  triangle first. A site's own name gets the room of the glyphs and of the word Private (never
  the mark) before it is drawn smaller (to 90% at most) and, last, fades at its head (2026-12-07; docs/decisions.md, "The pill shows the site").
  While reading the capsules drop away and the small pill takes the row's centre, the host whole.
  docs/state-rules.md §3, "The phone bar"; docs/research/phone-bar.md.
- **The bar's buttons** (the Duo's vertical bar and top bar): Back, Forward, Tabs, New Tab ("+") and
  More. The phone bar has Back, Forward while it applies, Tabs and More. New Tab opens a
  tab of the kind on screen with the keyboard up; its long press offers the other kind. Share is
  the page sheet's last tile, not a bar button (Safari 26 and Chrome keep it out of the bar too).
  New Tab hides on the start screen, which is already a new tab. A New Tab whose field the user
  closes untouched goes back to the page it came from (docs/research/new-tab.md).

### Hide Controls (frameless, 2026-12-24)

- The way in is a push of the address off its own edge ("Gestures", above), whole, small pill or slim band. More's Hide
  Controls, a row with its glyph after Site Settings, is there for whoever does not push. No button floats over the page.
- The bar teaches the push itself, three times at most: the address dips toward its edge, with the words "Push the address
  bar down to hide controls" ("up" under a top bar) beside it, over a bottom bar and under a top one. When: docs/state-rules.md, "Frameless".
- Frameless leaves only the page: no bar, sidebar, status items or home indicator. A load on the same site
  shows a thin line at the top edge.
- A tap on the bottom 44 pt brings everything back; Escape does the same on a keyboard.
- Felt clearly while reading, on the frame's own moments: a full tap and a crisp one on the way in, one
  full tap on the way back (medium 0.85, rigid 0.9; medium 1.0). Owner, 2026-12-24: the soft taps before
  them were too weak in the hand.
- The words: "Hide Controls" (More) and "Tap the
  bottom edge to show controls" (the hint, Plain's one toast with an ×, as the frame leaves the screen, until it was read once and the edge used after it).

### The toast (2026-12-22, one-toast)

One look for every short message: `ToastView` in DesignSystem, for the page, the switcher, the Passport,
Site Comments and Messages. Never a second one.

- **Look:** a paper capsule with a hairline and a soft shadow; private tabs use the private paper. In
  the dark it is a step lighter than a card (`Palette.surface`, edge `Palette.cardEdge`), so it stands out over
  a chat's bubbles. With Increase Contrast the hairline is a full point.
- **Place:** at the bottom, in the middle of what it belongs to (the page, the pane, the sheet), 8 pt
  above the lowest control there, else above the safe area. Over the open search, above the keyboard, in the middle of its panel. The top belongs to incoming messages.
  One exception: the lesson of the push hangs under a top bar, beside the address it speaks of, and lets every touch through but its ×.
- **Width:** its words, at most the room less 16 pt a side, and 420 pt. Words are never cut, except a
  long file name, in its middle, so its ending shows.
- **Time:** 4 s; 8 s when it asks for a decision, says what to do, or tells of something Plain did
  unasked that took things out of view (archived tabs). A closed account stays until
  touched; "Saving as PDF…" stays while it saves. A finger on it, or its menu, holds it.
- **Words:** one short sentence with no full stop; a full stop only between two sentences and after the
  second (owner, 2026-12-22).
- **One button at most.** At the accessibility sizes it stands under the words.
- **Motion:** it rises 12 pt and leaves 8 pt down. When another takes its place the old words go, the
  capsule takes its new shape, then the new words come. A swipe down sends it away.

## State rules

- Every control earns its place in the current state. The full matrix, with the reason for every
  cell and the open gaps, is `docs/state-rules.md`.
- A button, its gesture and its menu item follow one condition. The swipe up and Show All Tabs
  open the switcher whenever it has a card: another tab, or the page on screen (with one tab, its
  card alone; New Tab is the "+" under it). The tabs button's tap opens the same switcher, so it is Tabs whenever
  the switcher has a card. An empty tab alone has nothing to show: no tabs button, and the swipe
  bumps.
- A long press is never the only way to an item: New Private Tab, Reopen Closed Tab and Archived
  Tabs are also in More, and on the start screen.
- A gesture with nothing to do rubber-bands with the "nothing there" haptic. It never does
  something else instead.
- The bar changes shape only between modes (start screen, page, search, gallery). Inside a mode a
  control dims or hides in place, so nothing moves under the thumb. Menus leave out items that do
  not apply and dim items at a limit.
- Empty tabs are never left behind, and there is at most one New Tab button on screen: the bar's
  "+" on a page (the gallery's "+" while the gallery is up), none on an empty tab.

## Empty and first-run states

- Each empty state is one sentence and one main button. An error page of a site that could not be reached also
  has a quieter second button, Play Instead, with the lost page's world behind it (docs/decisions.md, "The lost page").
- In sheets an empty list shows its symbol and the sentence in ink secondary, body text
  (`PaperEmptyState`), as the start screen does; never the system's bold black title. Where the
  sentence points at a button it shows the button's symbol ("Tap (More) on a page, then Favorite.").
- After the last tab closes, Plain goes straight to the search field. There is no empty screen in between.
- **Opening with tabs:** the last tab, exactly as it was, from the first frame (its saved picture until the live page has loaded), the bar resting, no keyboard. After 4 hours away, a fresh search over it instead: keyboard up, the tab behind a paper veil, a swipe down back to it. With no tabs, search with the keyboard up. Rules in docs/state-rules.md, "Launch and return".
- **First run:** the owner chose a short intro, shown once on first launch and never again after it is finished or skipped. It is the Stem mark (the launch splash's own, or assembling where there was none), one promise, what's inside, an icon picker (left out where the icon can't change), a live blocking demo and, where Apple Intelligence can run, a live Browse for Me demo (with Turn On Apple Intelligence only while it is off), then two setup pages, the default browser and the account, and it dissolves into the search field with the keyboard up. The tour's steps have Skip, which ends the tour and goes to the setup; a setup page has "Setup" and its own count of rings in the tour's place, and Not Now, which always means "not this one, go on". It asks no permissions and sets nothing up by itself: what it offers (Apple Intelligence, when off; the default browser; an account) is a button beside Not Now, shown once, and an account is never needed; camera, location and notifications are still asked only when a site needs them. Its structure follows Arc Search's intro; its look is Plain's own (docs/research/intro.md): paper, a dawn window at the top with the mark on its sill, New York headlines with a coral fold-cut underline, paper cards and a Lagoon Liquid Glass button. These are the intro's own; the rest of the app keeps the rules below.
- **First-run music:** the intro plays a quiet bossa loop under its steps (five sampled instruments; the band grows as the sun climbs, each step change lands a short figure, Let's Go resolves on a chord, Skip and Not Now fade). The music follows the steps and the steps never wait for it. One speaker glyph turns the music and the haptic music off and on together; on by default, it plays even on Silent. Silent when the user's own audio is playing, under VoiceOver, during a call, when Plain is not in front. Update intros and Passport's sign-up use the same music (`docs/research/intro-sound.md`).
- **Update intros:** people who finished the intro before a feature the owner chose see an update intro for it once: that feature's intro steps, at the first cold launch after the update, whatever it opens to. Only owner-ordered update intros; never one for every feature, and never a new step in their intro. The intro's account page, its last ("Your Plain account"), offers sign in or create a Passport, beside a Not Now of equal width, once, never a reminder later; people whose intro came before the setup pages see the ones they lack once, as an update intro; nothing outside Messages and Site Comments changes without it.
- **First run on wide screens:** a window regular both ways is designed for its room, never a scaled-up phone. At least 750 pt wide and wider than tall (the inner screen and iPads in landscape) the intro is a two-column spread: the art leading (the dawn window and the step's picture), then the headline, its line and the buttons at the foot of the trailing column, meeting on the Duo's crease with the crease kept clear (`IntroRules.columns`). The top row runs across the spread, the spread keeps the phone's margins and stops at 760 pt tall, centered. Narrower or upright (or at an accessibility text size) it is one column: the phone's window and mark at the column's width, then the step and its buttons centered together. Buttons there are 320 pt at most. See docs/decisions.md, "Intro on wide screens".
- **Default browser:** three places offer it: the intro's "Make Plain your default" page, a later ask that comes back while Plain is not the default (a row in the empty search field, and the empty start screen's card with the mark, one sentence and "Set as Default Browser"; one X closes both) and Settings' row. When it shows: docs/state-rules.md, "Later default-browser asks". The intro stays on its page during the trip to iOS Settings and says "Plain is your default" there only on the system's yes. In Plain Dev, which can't be the default, that page plays its answered state without opening Settings. `FixedChoices.defaultBrowserPromptsEnabled` is on since Apple granted the default-browser entitlement (2026-12-02).

## Visual and motion

- One accent color (Lagoon Blue, from `Brand/identity.md`) and semantic colors from `DesignSystem`. No hard-coded colors in features.
- **One brand exception to the single accent: the focus rim.** The focused address field's rim and the progress bar (a page's load, and a photo, video or file on its way up in a chat) run from Shallows Mint to Lagoon Blue (`Brand/identity.md`, "URL bar"), and the bar ends in a Coral tip. That gradient is the brand's own mark of "the page is live here", drawn only on those things; mint appears nowhere else as a control color. The third place, by the owner's order of 2026-12-15, is the countdown's Live Activity: its outline, ring, chosen answer and island time wear the same kind of gradient in the chosen app icon's colors (Dawn's is the rim itself), and Now takes the color of the icon's fold (`CountdownCardTheme`, docs/decisions.md, "The countdown card wears the app icon's colors"). A change that adds mint or a second gradient to any other control breaks this rule. Checked by `FocusCaptureTests` and `CountdownCardThemeTests`.
- A tab is shown by its site's icon on a small lifted tile (the sidebar, the strip, the switcher's cards), the same tile for every site; a site without an icon shows its first letter in New York on that tile. The tab on screen is marked in Lagoon.
- System text styles with Dynamic Type. Tap targets are at least 44 pt (the tappable area, not only the frame around it).
- Lists of pages with a time (History, Archived Tabs) put the time under the title from the
  first accessibility size, where beside it the title was cut to a word.
- Text inside fixed-height chrome (the address pill, the tab strip's titles, × and "+N") stops growing at the largest non-accessibility size, as Safari's field does; everything else grows. The page sheet's grids of captioned cells (address row, tiles, chips, zoom) keep the default size, as a tab bar's items do, and show large on a long press. A page sheet row's words grow; its symbol keeps the grids' size, as Settings' row icons do.
- The chrome's glyphs keep their size at every text size (the bars, the pill's glyphs, the
  field's Copy Link, Dictate and Browse, the side pane's close and expand), so at the
  accessibility sizes a long press shows each one large with its name (the Large Content
  Viewer). Lifting on the glyph acts as a tap; sliding off cancels. Each glyph has its own
  viewer, so the finger does not slide from one to the next. A bar button with a long-press menu
  (Back with a history list, Forward, Tabs, New Tab) has no viewer: its menu opens at a
  one-second hold, as at every size. The pill's Reload, Page Appearance and Listen still show the
  viewer first and open their menu if the hold goes on (docs/polish-backlog.md). A card's or the strip's close button has no viewer: a hold
  there is the tab's, whose menu has Close Tab at the text size (docs/decisions.md, "Large
  Content Viewer").
- Corner radii of 6–10 pt for controls and chips. Grouped paper rows in sheets are exempt: they keep the system's inset-grouped radius (about 26 pt), the iOS look (lead's call, 2026-11-27). Liquid Glass only on floating controls, built with one shared helper.
- **Messages wears the sheets' look** (`MessagesDesign`): a screen's title, a conversation's name included, in New York at the headline size; avatars a New York initial on the person's wash, the same wash in Messages and the Passport; one main button (Lagoon a step deeper, headline, capsule) for the one action of a screen, with Apple's own control for Continue with Apple; the search field the sheets' flat capsule; destructive rows in red.
- **Sheet headers stay.** Every sheet's title and Done (and Back on a pushed screen) sit in a header pinned above the list (`sheetTitle` in `FeatureUI/Style.swift`), never in the system's bar, which hides on scroll at a compact height (the Duo's outer screen). Done sits in the trailing corner and Back in the leading one, lined up with the cards' edges (16 pt in, counting the safe area; the largest iPhones' lists take 20, so there the controls sit 4 pt nearer the edge); header controls are plain accent text or symbols, not glass, with Done in semibold. A list's search field is its first row and scrolls away with the rows; Search Tabs, whose field is the sheet's purpose, keeps it pinned under the header with the keyboard up. Over the private list Search Tabs is Coal, drawn dark, as the private search sheet.
- **Split: which pane has the focus.** The pane the bar acts on looks as it always does; the
  other one dims a little (a dark veil over its page: about 90% of a white page's brightness by
  day, a step stronger at night, `FixedChoices.paneUnfocusedDim`). No border. The dim is deliberately faint: both
  pages are for reading. A change of focus eases over 0.15 s, with no haptic. Under Increase
  Contrast or Reduce Transparency the dim is a step clearer and the focused pane also gets a 1 pt
  hairline in the accent. The veil takes no touches (a tap on the dim pane focuses it) and
  VoiceOver never sees it.
- Motion vocabulary: `.snappy(0.15–0.3)` for most changes, `.spring(0.32–0.42, bounce 0–0.12)` for gesture-driven moves, `.easeInOut(0.2)` crossfade under Reduce Motion. The full table is in the plan; glyphs, motion by kind of change and transition patterns are in docs/ui-motion.md.
- **Haptics** (docs/research/haptics.md has the research and the full inventory). One `Haptic` enum, eight kinds, each with one meaning:

  | Kind | Feel | Meaning | Examples |
  |---|---|---|---|
  | `selection` (the tick) | selection | a value or state changed in place, or a gesture crossed back over its threshold | zoom step, reorder slot, a toggle, Find wrapping to the first match, un-arming a swipe, the side pane's divider passing a rest |
  | `tap` (the commit) | light impact | an action committed whose result is small, off-screen or delayed | background tab, download started, zoom back to 100%, a flick that commits without arming, Reload Without Cache |
  | `threshold` | medium impact, 0.7 | a gesture crossed into a new outcome while the finger is down | bar swipe past half, the New Tab card at 80 pt, swipe up past the commit line, a card past its close line, the divider past its close or take-over line |
  | `drop` | rigid impact, 0.6 | a dragged item landed in a new place | gallery reorder drop |
  | `close` | soft impact | something went away | a tab, a pane, a profile |
  | `success` | notification success | it worked, and the result is invisible or ends a wait | Copy Link, favorite, download finished, Clear History done, the intro finished |
  | `failed` | notification warning | a task the user started and waited for did not work | download or PDF failed |
  | `nothingThere` | soft impact, 0.5, at most once a second | instant refusal, nothing to do | Return in an empty field, a swipe with nowhere to go, Find with no matches |

  Rules:
  1. A haptic marks a moment, not a tap. A button whose result is on screen (Back, Tabs, Reload, Share, Done, a sheet opening) plays nothing. The exception is Plain's signature motions, felt as well as seen (owner, 2026-12-22): a round button turning on or off (`OnCircle`: `tap`, then `selection`), private's ink in and out, and the profiles' turn. One tap uses `Haptic`; two or three are a `HapticFigure` on the motion's own moments: the system's generators, so System Haptics rules them, and the gates of every other kind; at most three taps, never two figures at once. The launch splash is outside this: it plays on Core Haptics (`HapticCuePlayer`), and its paper crackle (`SplashPress`, 13 grains in 0.3 s) is a texture, the one exception to the three taps and to rule 10's 60 ms (owner, 2026-12-23).
  2. Outcomes after a wait, or invisible ones, get `success` or `failed`. Instant visible outcomes get nothing.
  3. One haptic per gesture outcome. A threshold announced while the finger was down makes the release silent; a flick that commits without arming plays once, as the spring starts.
  4. Thresholds play both ways: `threshold` crossing in, `selection` crossing back, with 10 pt of hysteresis (`ThresholdLatch`, `FixedChoices.hapticThresholdHysteresis`).
  5. Never during scrolling, momentum, chrome collapse or reveal.
  6. No error pattern, and nothing when a confirmation dialog appears: the haptic comes with the destructive choice.
  7. System controls keep their own haptic (context menus, button menus, pickers, `Toggle`, swipe actions, drag lift), and Plain never adds a second.
  8. Nothing from key commands, the pointer or hover (`Haptic.withoutFeedback`).
  9. Reduce Motion keeps the haptics that report something: they play with the crossfade. Haptics scored to a motion (the splash's fold and dive taps) go with the motion (decisions.md, "Haptics under Reduce Motion").
  10. Nothing from the background: an outcome plays with its toast when the toast appears. Two haptics inside 60 ms are one event, and the first wins (`FixedChoices.hapticMinimumGap`).
  11. iOS mutes haptics while the microphone or camera records, and Plain keeps it that way. One exception: Dictate's nudge, let through for that one tap (`FixedChoices.dictationHapticWindow`).
  12. A new haptic adds a row to the inventory in docs/research/haptics.md, and its check to docs/research/haptics-checklist.md (the lead's reference for the final device pass, not a list for the owner).
  13. The intro's haptic music (docs/research/intro-haptics.md) is not a UI haptic and never stands in for one: it is the soundtrack felt, always softer than the lightest UI haptic, quiet for 180 ms after any of them (`Haptic.observe`), and the one place with a control of Plain's: the music glyph (`MusicToggle`: `speaker.wave.2` or `speaker.slash`, VoiceOver "Music", On or Off) turns the music and the haptic music off and on together. It sits immediately before Skip on the intro and the update intros and in Passport's header. On at every launch, never saved, hidden where it cannot change what is heard or felt.
  14. The start screen's taps (in, back, a new tab made) are part of its paper motion: they play only where it plays, and never beside another figure (docs/research/haptics.md).

## Wording

- Short and plain, with Title Case for labels and sentence case for footers and messages.
- Packages says "tracking number" (Spanish "número de rastreo"), never "code" (owner, 2026-12-20): "Tracking Number", "Copy Tracking Number", "Not a tracking number". "Code" stays for the Plain code a friend scans.
- Error messages are written by Plain from known error cases, never raw WebKit or server text.
  A page that can't load says why in one sentence, with Reload (`LoadFailure`): "You're
  offline.", "Plain can't find this site.", "The site refused the connection.", "The site isn't answering.", "The site took too
  long to answer.", "This site's connection isn't private.", "This address doesn't work.",
  "This site keeps redirecting.", "The site sent something Plain can't show.", "Plain doesn't
  open pages on this port.", "This site is restricted on this device." (Screen Time), else
  "Plain couldn't open this page." A page Plain's own lists blocked (a `$document` rule; WebKit
  error 104) says "Plain's ad and tracker blocking stopped this page." with Go Back
  (to the page the load left, or as Back) and Open Anyway under it, never Reload, which would only fail
  again. Open Anyway remembers the site; its ads and trackers stay blocked.
  They name the real cause: "Cellular data is off for Plain." is not "You're offline."
  An address the person typed whose site can't be found is never left on "Plain can't find this
  site.": Plain goes to the site meant ("Went to developer.apple.com instead"),
  offers it ("Plain can't find “developer.apple.co”." / "Did you mean", the sites, Search for
  "developer.apple.co", Reload), or searches ("Can't find plaintest.com. Searched instead.").
- A summary that can't be written says so in one line of Plain's (`SummaryFailure`), never the
  model's text and never "Apple Intelligence": "This page can't be summarized." (or "This search
  can't be summarized."), "Summaries don't support this page's language yet.", "This page is too
  long to summarize.", "This page took too long to read.", "Summaries are busy right now.", "The
  summary took too long.", "Summaries aren't available right now.", "You're offline.", "Plain
  couldn't read the search results.", else "The summary couldn't be written." The button under
  it is the next step (Try Again where a second try can help, Search Instead for a search), so
  the line never repeats it.
- The intro promises only what this screen can do: "Made for iPhone Duo" shows only on a phone
  that folds: the phone idiom, and UIKit's `UIHingeInteraction` reports a hinge or the window is a
  foldable's (a vertical bar edge, or both size classes regular). Never on an iPad. Never the
  device model.
- No AI provider's name anywhere the app shows or ships (owner, 2026-12-10: "dont mention
  anythgin about or llm provider in the UI as that cold change int he future"): not on a card,
  in a setting, in VoiceOver, in the help or the release notes, and not in Plain Team's answers.
  The app calls it Plain's AI, or the Plain Team AI, and never says "AI provider" (owner,
  2026-12-10). The consent card's small Privacy Policy link is where the processor is named; no
  answer or article repeats the policy (owner: "no need for so much mention of the policy").
- Plain Team's voice (owner, 2026-12-10: "short like a cool company employee DMing you"): first
  person, contractions, one or two short sentences, the answer first. No corporate phrases ("I'm
  unable to", "please note", "as an AI"), no policy mentions, at most one exclamation mark, no
  emoji unless the person used one. Never pretends to be a person or claims feelings; says so when
  it doesn't know. Spanish the same: tú, casual, short. The guardrails do not relax, only the words. The search engines ChatGPT and Perplexity are search engines, not the provider, and
  keep their names. `scripts/provider-name-lint.py` enforces it (docs/testing.md).
- A feature that is off reads "<Feature> is off for Plain"; one Screen Time blocks reads
  "<Feature> is restricted" (Apple's word in Screen Time). The toast's button is "Settings"; a page's button,
  which has room, is "Open Settings".
- A link to another app's scheme asks "Open this link in another app?" (Cancel, Open). It names
  no app: Plain cannot know which app would open. When nothing opens: "Couldn't open this link"
  A post card's Open in App with no app: "Couldn't open this link" (docs/research/app-links.md).
- An item captioned under its symbol uses the same short caption everywhere it shows (the page menu's rows and the start screen's shortcuts: "Private Tab", "Reopen Tab", "Archive"), with the full name for VoiceOver.
- The same action has the same symbol everywhere: Copy Link is `link`, Share `square.and.arrow.up`, Close Tab `xmark`.
- The private lock uses Safari's words: "Private Browsing is Locked", and a button that names what will ask: "Unlock with Face ID", "Unlock with Touch ID", "Unlock with Optic ID", or "Unlock" when only the passcode can (read on the device at lock time, never from the model). Its glyph is the system's: `faceid`, `touchid`, `opticid`, `lock.fill`. Its button is a capsule of Coal's ink on Coal, the private side's filled look (the switcher's Private side), not the Lagoon accent. docs/state-rules.md, "Private lock".

## iPad

- **The iPad is the Duo's inner screen.** A window regular in both size classes (full screen, a
  Split View half on the larger iPads, a big Stage Manager window) gets the inner screen's layout:
  the top bar, the strip or the rail, the side pane and split panes. A compact window (Slide Over,
  a Split View third, a small Stage Manager window) gets the phone's: the bottom pill and its
  button bar. The window's size classes and bounds decide, never the device; a resize or a
  rotation moves between them with nothing lost.
- **The status bar spans the width,** so the bar sits under it, as on a phone in a regular window.
  In a window with window controls (iPadOS 26 and later) the bar keeps clear of them through the
  corner-adaptive safe area (`StatusCorner`), as it does of the Duo's status items.
- **Pointer:** every button, tab, row and card answers the pointer with the system's hover effect
  (`Pointer`): buttons and rows highlight in their own outline, cards and tiles lift. Right-click
  opens the same context menus a long press does.
- **Keyboard:** the browser's shortcuts (Safari's, `KeyShortcut`) are also the menu bar's items:
  File (New Tab ⌘T, New Private Tab ⇧⌘N, New Window ⌘N, Open Location ⌘L, Close Tab ⌘W, Close Other
  Tabs ⌥⌘W, Reopen Closed Tab ⇧⌘T), Edit (Find ⌘F, ⌘G, ⇧⌘G), View (Reload ⌘R, Stop ⌘., Reader ⇧⌘R, Show All Tabs
  ⇧⌘\\, Show Side Pane ⌃⌘S, Wider and Narrower Side Pane ⌃⌘] ⌃⌘[, Zoom ⌘+ ⌘− ⌘0), History (Back ⌘[, Forward ⌘], History ⌘Y), Bookmarks (Add to Favorites
  ⌘D, Read Later ⇧⌘D), Window (Previous and Next Tab ⌃⇧Tab and ⌃Tab, Tab 1 to 8 and Last Tab
  ⌘1 to ⌘9), Settings ⌘,. Each item is greyed where its key would do nothing.
- **Drag and drop:** a tab dragged out of the strip or the sidebar carries its page's link (to
  another app, to another window, or to the screen's edge for a new window); a private tab's page
  stays in the app. Links dropped on the strip or the sidebar open in new tabs.
- **The lifted tab:** a tab held in the strip or the sidebar lifts as its own plate and nothing
  else: the plate's rounded shape (`Radius.large`), the system's lift and shadow following that
  shape, on a solid fill of the list's ground (Paper, Deep Lagoon in dark mode, Coal while
  private), so it reads as one object held above any page. Never the cell's rectangle or its
  touch padding. The long-press menu lifts the same shape, the list opens a gap where the tab
  will land and ticks per place, and the drop or a cancel settles back into the plate's shape
  (`TabDragPreview`). The motion is the system's own, so Reduce Motion is honored as it is
  everywhere else; Plain adds no tilt, wobble or second lift haptic.
- **Sheets are form sheets:** Settings, History, Archive, Search Tabs, Downloads, the favorites editor and the
  summary are a centered card in a regular window and a page sheet in a compact one; the page
  sheet is a popover under More. Nothing is a phone sheet stretched across the screen.
- **Downloads:** newest first. A list's action in the header's leading slot, as History's Clear:
  "Clear" (the rows go, the files stay). A row's own actions in its menu (Open, Show in Files,
  Share, then Delete File apart, destructive, confirmed with the file's name) and, for the one
  that matters while it shows, a trailing glyph button: Cancel (`xmark.circle.fill`, secondary)
  while running, Retry (`arrow.clockwise.circle.fill`, accent) when failed or cancelled. Wording:
  "Delete File", never "Remove" (it removes the file from Files, not just the row).

## Outside the app

- Widgets, controls and shortcuts use the app's own words and actions: "Search in Plain", "New Tab", "New Private Tab", "Open Favorite", "Show Tabs", "Open URL". Each ends on the screen a tap in Plain would reach; none adds a mode of its own.
- The search widget is paper and the brand's dawn window, with the field drawn like the resting pill and favorites as the monogram discs from above the keyboard. Tinted and clear Home Screens get the same shapes as outlines in the tint.
- No page appears in Spotlight: no favorite, tab, history or Reading List entry (owner, 2026-12-18). Spotlight shows only Plain's actions above, which name no page. Nothing from a private tab leaves the app (no Handoff either).
- **"Plain" in another app's share sheet** (owner, 2026-12-09: "the buttons are huge ... the share in Plain Messages should be the top priority"): a paper card at the screen's foot over the dimmed host app, as tall as what it holds, with the grabber, Cancel, a swipe down and a tap above it to leave. Sending is its purpose and gets its weight: the link is one compact line at the top, the people fill the card (56 pt faces, two-line names, four to a phone's row, `ShareGrid.Card`), and the search field shows only past three rows of them. Secondary actions never take a row of big tiles: Read Later and Add to Favorites are two quiet capsules in the card's foot, and that same place becomes the note with Send inside it once someone is picked, so nothing above it moves. Outcomes show in place by symbol and motion (the plate's check, the save's filled symbol and "Added to …"); a state with nobody to send to says why in one line with its symbol, once. Rows and words in docs/state-rules.md, "The share sheet".

## Passport (2026-12-05, msg-passport lane)

- The Passport is a paper sheet with the pinned header, opened from Messages' avatar and from Settings' first row (since 2026-12-09, owner: "there should be a way in Settings to view Passport"), over whichever is on screen; from Settings a finished sign-in closes it back to Settings. Signed out it is one page that reveals itself in place (`PassportSignInForm`, the same view on the intro's Messages step): the intro's short conversation (what Messages is; never an empty card: the card is the account's, owner, 2026-12-08), "Messages" and "Message friends and comment on any site." (no lock line: owner, 2026-12-05), centered over the buttons as an empty state, Continue with Apple (Apple's button, the main action) and a quieter bordered Continue with Email. Continue with Email turns into the email field where it stands (arrow to send); the code field opens under the address (tap the address or Change to fix it); a new account's name and username open in place of the buttons, then the print. No Back button and no second screen: every part is reversed on the page. Motion is height and opacity (`Motion.reveal`); a part's words go before the next one's come. Under Reduce Motion nothing moves: parts are in place at once and only fade, out then in; the open field is kept above the keyboard.
- The card is a fixed object (ID-1, at most 400 pt wide): its text does not follow Dynamic Type. At the accessibility sizes the Passport adds Username, Member Since and Number rows that do.
- The card's back is Brand paper with ink modules in every appearance, with nothing over the code.
- Rows sit on the thing they act on: the profile, then Add Friends (one row, with the friend-request count), then Messages' privacy rows, then Sign Out, then Delete Account apart, as quiet red words that end the screen ("Quiet destructive actions" above). Destructive actions confirm with the sentence that names the loss. Every step after has a way out: a code alert's Cancel and its action always work, a code that does not work is asked again with the reason, and closing the Passport stops it.

## Add Friends (2026-12-07, add-friends-ux lane)

Spec: `docs/research/add-friends-redesign.md` (owner approved 2026-12-07).

- **One screen for every way to add someone**, the same from everywhere: the Messages header's
  `person.badge.plus` (beside New Message; the Passport is the user's own picture, trailing, owner
  2026-12-07), the empty list's Add Friends, the list's "2 friend requests" row, New Message's Add
  Friends row and its "Add @ben" for a typed username, a group's Add People, the Passport's Add
  Friends row. From a picker it opens over the picker; closing it comes back with the picks kept.
- **A commenter opens their person card** (2026-12-09): a tap on "@leo" in Site Comments (or the
  comment menu's "Add @leo"; "Message @leo" for a friend opens the chat) shows the person card
  over the thread, from what the phone already knows, with the one button for where things
  stand (Add, Requested · Message, Accept, Message, Unblock) and the header's ••• with Report…
  and Block. One's own username opens one's own Passport. docs/decisions.md, "Site Comments: a
  tap on a person".
- **Top to bottom, each part only when it has something:** the Username field; its result row;
  Friend Requests (three, then Show All) with Accept and a visible ••• (Delete, Report…, Block);
  Nearby; In Person (Show My Code and Scan Code tiles, Share My Link); Requested (people asked who
  have not answered, with Message).
- **Every action answers in its row** and the row stays until the screen closes: Add becomes
  "@ben · Requested" with Message, Accept "@leo · Friends" with Message, Join "Joined" with Open.
  No jump into the conversation (owner, 2026-12-07). A failure is one line in the row and the
  button becomes Try Again.
- **The word is Username** everywhere the user sees it (owner, 2026-12-07); `handle` stays in code.
- **A scan, a link or a commenter opens the person card:** their picture, name in New York,
  "@username", one button. No title, no seal: a scan still verifies underneath, and a code that doesn't match offers
  Scan Again, never Add. A key change is the conversation's to show.
- **People Nearby is a section**, not a drop-down: off until Turn On (that row says it goes both
  ways), then on whenever Add Friends is on top, paused under a sheet, off with Turn Off in its •••.
  While on, the footer says "Visible to people nearby with Add Friends open."
- Settings > About gains Share Plain, first in its section: it shares one link and nothing else.
- State is shown by the field's ring (hairline, accent, red), a symbol at its end and at most one line under it. The line keeps its height while empty, so nothing moves when it arrives.

## Mentions in groups (2026-12-09, group-mentions lane)

Rules: docs/state-rules.md, "Messages: mentions"; docs/decisions.md, "Messages: group mentions".

- **`@` asks, a tap answers.** Typing `@` in a group shows its people above the field in one paper
  card (picture, name, @username), the ones who wrote last first; typing narrows them. A tap puts
  the name in, no `@`, as one unit in the accent. No hint, no empty state: no match, no card.
- **Motion:** the card opens and closes in place, height and opacity on `Motion.content`; rows
  changing size follow on the same spring; under Reduce Motion it fades. Nothing else moves: a
  pick, a mention arriving and a tap have no animation of their own.
- **In a bubble:** the person's name, semibold, in the accent on others' bubbles; on the user's
  own bubble the text's own color. A mention of the user looks the same, with no wash behind it
  (owner, 2026-12-10). A tap opens the person; VoiceOver: "Open Ana".
- **The list:** `@` before the count of a group that mentions the user, until read.

## Mentions in Site Comments (2026-12-10, comment-mentions lane)

Rules: docs/state-rules.md, "Site Comments: mentions of friends"; design in
docs/research/comment-mentions-design.md §5.

- **The same `@` as in a group.** The comment field uses the chat's mention controller: the same
  strip, rows, pick, unit Backspace and keys. Only friends show. A pick puts the name in; Post sends
  `@handle` with where it sits. No counter, no "will be notified" line, no toast.
- **The page capsule:** when a name is in the field, the exact address to be sent shows above it
  (scheme left out, footnote, up to 3 lines) with `xmark` to leave it out. VoiceOver: "Page, " and
  the address; the `xmark` is "Leave Out Page". It comes and goes as the reply capsule.
- **In a comment:** a mention shows by its name, semibold in the accent; the reader's own has the
  "you" wash. A tap opens the person. VoiceOver reads the name in place, and each mention is its
  own button after the text.
- **Remove My Name** (`person.crop.circle.badge.minus`) in the comment's menu for a reader it
  mentions, and on an incoming mention card. No confirmation; the name crossfades to plain words.
  On failure one alert: "Couldn't remove your name."
- **A tap on the notification or card** opens the page in a regular tab with the comments open at
  that comment: the list brings it fully into view, its ground takes the accent on `Motion.quick`
  and fades on the crossfade (tint only, no scale); VoiceOver focus lands on it, nothing spoken
  added. Under Reduce Motion the tint comes and goes on linear fades.

## Delete for Me (2026-12-15, delete-for-me-menus lane)

Rules: docs/state-rules.md, "Message menu: Delete for Me"; docs/decisions.md, "Delete for Me in
the menus".

- **The words:** "Delete for Me", with the trash glyph, red, the menu's last item, on every message
  that left and every gallery item. "Undo Send" (its own glyph, the arrow back) stays the one that
  takes a message back from everyone; on the user's own message in its 2 minutes both show, Undo
  Send first. A message that never left keeps its plain "Delete". No subtitle, no footer, no
  confirmation: it acts on one message, as a swipe acts on one row.
- **Motion:** none of its own. The row leaves the chat as any removed row does, the tile leaves
  the gallery as an Undo Send's does; a reply's quote turns to "Original message not available".

## Hidden messages (2026-12-08, hidden-media lane)

Rules: docs/state-rules.md, "Messages: hidden messages"; docs/decisions.md, "Hidden messages".

- **The words:** Hide, Unhide, Show All, Hide Again, Hide Media (a switch); "Hidden message" where
  a line stands for one. Never "Lock" or "Locked": a device with no passcode still covers, and
  the words promise only what it does. The ask's reason line (Touch ID, the passcode): "Show
  hidden messages." Show All on a cover's menu has the subtitle "Until you leave", so it reads
  apart from Unhide, which lasts: Unhide's subtitle is "On all your devices", and its ask says
  "Stop hiding this message." No line under the Hide Media switch (owner, 2026-12-09: no
  explanatory hints under settings rows; removed 2026-12-10). No other explanation, tip or intro:
  the cover arriving in place says what Hide did.
- **The cover** is a bubble, not a card: one fixed size (a one-line bubble's height at the text
  size in use, 2.2 times as wide), `eye.slash` in the secondary ink, in the sender's bubble
  color. Every covered message looks the same, so nothing about it shows.
- **Motion: one move, the row's (hidden-rework, 2026-12-09).** Every cover move is one
  `Motion.contentSpring` run as a Core Animation spring (`Motion.animate(spring:)`), so every
  120 Hz frame is drawn; the message acted on keeps its top on screen. Show: the cover opens from
  its own size to the message's with the row, and the message shows through it as it opens (the
  message's parts are cut to the opening cover's outline), while the cover's tint lifts off in
  `Motion.suggestionFade` (two contents of one place); its reactions and earlier versions, outside
  that outline, come in at rest in the same fade. Hide and Hide Again, the same move reversed: the
  cover is opaque at the message's size from the first frame (content never fades out under it: a
  fade leaves readable frames), its glyph comes in as it closes to its own size. The name, picture,
  footer, time and faces around the message ride with the row from where they stood. Reduce
  Motion: Hide covers in one frame; Show is one crossfade of the history. A visit ending off
  screen (background, leaving) has no motion.
- **Show All and Hide Again** share the header's trailing place: Show All while the chat holds a
  covered message and nothing hidden shows, Hide Again while anything hidden shows. The words
  crossfade in place (`Motion.crossfadeDuration`); the place arrives and leaves with
  `Motion.quick`. Words, not `eye` and `eye.slash`: a glyph there read as a state (design review
  1). Hide Media is a switch row under Mute in the chat's Info.
- **VoiceOver:** a cover reads "Hidden message", then the sender and time; its hint "Double-tap
  to show." Its actions are its menu's.

## A chat's Info and its gallery (2026-12-10, chat-gallery lane)

Rules: docs/state-rules.md, "Messages: a chat's Info and its gallery"; design and the iMessage
comparison: docs/research/chat-gallery-design.md.

- **Info is one list:** the picture and name (centred: the screen is about them), a group's name
  and Members row, Mute and Hide Media as one row of tiles filling the width, then the gallery.
  The bar has no word at rest and takes the chat's name once it scrolls away; a group's picture
  carries a camera badge instead of "Change Photo" under it (chat-details-design, 2026-12-18). Report, Block and Leave Group or Delete Conversation are the bar's ••• menu,
  opposite Done (options live on the thing they act on). Its first height ends one row of tiles
  under the tabs.
- **Three tabs, Media, Links, Files**, the system's segmented control on the paper (as the side
  pane picks its sections), pinned under the sheet's bar while the items scroll.
- **Media** is a grid of square tiles with 2 pt gaps, as many columns as keep a tile at most
  132 pt (the SE 3, most phones 4, a form sheet 5 or 6); a video shows its length; a tile not
  here shows its stand-in and an arrow. **Links and Files** are rows: a card's picture or the
  site's symbol, or the file's, the title, and "site · Dec 3" or "2.4 MB · PDF · Dec 3".
- **Pinned first**, under "Pinned"; then a month's label (the lists' header style) over its items,
  newest first. A pin is the user's own, on every device of the account.
- **The hold menu:** Pin or Unpin, Show in Chat, then what the chat offers for the item, Delete
  for Me last.
- **Motion:** a tab change crossfades the items (`Motion.crossfadeDuration`) and each tab keeps
  its place; Pin and Unpin move the item on `Motion.content`, with the `tap` haptic only when the
  pinned group is off screen; the viewer zooms out of the tile (ui-motion §4.1).

## Countdowns on messages (2026-12-09, chat-timer-plan lane)

- **On the message, two ways in:** hold Send for the presets (5, 10, 20, 30 min, 1 hour), or
  + › Countdown, whose pick waits above the field as a chip with ×. No custom time, no setting.
- **One running per chat; your own is replaced** (owner, 2026-12-15): while your own runs,
  Countdown is offered as usual and a new one replaces it (the old one's record says "Replaced").
  The Live Activity is not ended and started again: the same card changes to the new message and
  time on every phone (phones before b77: end + start).
  While someone else's runs, both ways in stay, dimmed, with one line of state and no dialog:
  + › Countdown is one dimmed row whose second line is "Ana · 18:32 left" (their first name, the
  time left as the menu opens); Hold Send opens its presets dimmed under the same line. No hourly
  or daily limit.
- **The bubble says it:** a thin ring and the time inside the bubble, in the bubble's own ink; "Now"
  at zero (one pulse, a cross-fade under Reduce Motion); the quiet record after 15 minutes.
- **Answers are one tap, and look it** (countdown-answers-clear, owner 2026-12-16: "the in and
  countdown actions isn't obvious to my friends"): three buttons under someone else's countdown,
  each its emoji and its whole answer, "👍 I'm in", "⏳ Late", "👎 Can't": the emoji is the
  reaction the tap makes, so the button explains itself. Subheadline semibold, the emoji at the
  same size, 38 pt tall (44 to the finger), a quiet paper face with a firm ink edge (16% by day,
  24% by night), no shadow (no button in the chat has one). A tap answers: the emoji flies to its
  chip, the rest fades. The message menu and the notification have the same three.
- **The first time, once per account** (owner, 2026-12-16): over the buttons of the first countdown
  a person can answer, one line in the footer's ink, "Ana started a countdown. Tap one to answer."
  (the sender's first name), and one slow sweep of light across the three buttons as the row comes
  on screen (none under Reduce Motion). It ends at the first answer or when the chat closes,
  never with a button; it never blocks reading, typing or scrolling. The Lock Screen card's
  headline says "Ana started a countdown" in that time. Everybody gets it once, people who
  answered countdowns before included.
- **An answer is a reaction** (answers-as-reactions, owner 2026-12-15): 👍 In, ⏳ Late, 👎 Can't on
  the bubble, the same chips as any reaction; reacting with one of them is the vote. Nothing under
  the bubble but the capsules (unanswered) and the seen faces, which mean only "seen". The record
  ("Ended 9:20 PM · Ana, Leo in") is the result once it ends.
- **The sender's options live on the message:** +5 Min, Cancel Countdown, and from zero Nudge, which
  only fills the composer with mentions. Nothing is sent by itself; no nag, no hint.
- **The Lock Screen card and the expanded island say who** (owner, 2026-12-15): the ring holds
  the sender's Plain photo (their initial on their wash without one; one's own on one's own); to its
  right the sender's name, ", group" only when both fit the line; the message under it in smaller
  type, two lines at most; on one's own, "You" and who is in, only when somebody is; the time on the
  trailing side; the answers under it. The expanded island is that same row under the camera,
  the time always at full size. The compact and minimal island: the ring with the photo
  inside (24 pt) and the time. Without the words (a hidden message, Show Previews Never): the ring
  alone and "Countdown" ("Your countdown" on one's own).
  The card's answers are the chat's: "👍 I'm in", "⏳ Late", "👎 Can't"; they always stay, the chosen
  one filled with the icon's gradient, the other two an outline, still one tap to change.
- Wording: `CountdownWording` (FeatureUI), `CountdownWords` (notifications).

## Notices (2026-12-09, mod-notices-app lane)

Design: `docs/research/mod-notices-design.md` §3, §4 (on `mod-notices`); contract: `docs/messages-api.md`
§12b. Rules: docs/state-rules.md, "Notices"; decision: "Moderation notices in the app".

- **Where it lives: the Passport, and only while there is something.** A "Notices" row
  (`envelope.open`) in its own card after Add Friends, shown only while the server has Notices and
  the account has an entry; no count, no dot, no empty state. The 99% who never have a notice
  never see a row. The screen is pushed in the Passport's sheet (Back to the Passport). The
  toast's Show and the account push open it directly. A banned account reaches it from its ban
  notice. Why the Passport: it is the account's one place (Settings opens it too), a notice is
  about the account, and the banned Passport is already where a banned person lands.
- **One calm list,** the server's order (the standing ban, waiting appeals, unseen, then the
  rest; newest change first). An entry: its title and date; the site; the person's own words in
  quotes (six lines, a tap shows them whole); the rule by its name with Rules (the terms); who
  decided; then where it stands, with at most one action.
- **State is shown, not explained:** Appeal with "Appeal by <date>"; a clock and "Appeal sent
  <date>"; "Plain kept its decision." with the answer and the operator's note; a check beside
  "Decision Reversed". When no appeal is open, "Questions: plainbrowser.com/support", so no
  entry is a dead end.
- **The appeal opens in place:** the field slides open under the entry (`Motion.reveal`) and
  Appeal becomes Cancel where it stood; the send arrow sits inside the field's end, off until
  10 characters; the counter shows only in the last 100 of 1,000. Sent: the field closes and
  "Appeal sent" lands with its clock (one bounce, `success`). A failure keeps the words with one
  line under the field (`failed`). No second screen, no confirmation.
- **The toast** is the shell's (4 s, Show), at most one per open, never for a hold or a report's
  outcome, never twice for one change. If something covers the page when the open's read lands
  (a sheet, the gallery, Messages, a post, the private lock or the AutoFill bar), it is offered
  again once the page is free, still at most one per open. No haptic: nothing the person did was
  refused. Under the top bar (an iPad, the Duo open) it sits over the keyboard when one is up,
  never under it.
- **The banned Passport, top to bottom:** what happened and why ("Your account was closed", the
  reason line with what was acted on, what the ban stops), the appeal and its date, Notices, then
  Sign Out, its button as before (an everyday destructive action keeps its button, "Quiet
  destructive actions" above), and Delete Account as quiet red words apart from it (as on the
  signed-in Passport).
  At the accessibility sizes the crossed-out person is left out, so the appeal stays above the
  fold.
- **Links open in Plain:** the support line and Rules open the page in a tab of the window in
  front; the Passport closes first.

| Where | String |
|---|---|
| Passport row, screen title | Notices |
| Entry titles | Comment Removed · Comment Hidden · Account Closed · Decision Reversed · Report Reviewed · Notice (a kind this build doesn't know) |
| Who decided | A person at Plain decided this. · Hidden after reports. A person will decide. (automatic hold) · A person at Plain will decide. (a hold by hand) |
| A ban | You can't use Messages or post comments. Your comments are hidden. · Harassment in messages you sent · Rules (the rule line says where it was broken: "…in comments you posted", "…on this account") |
| The rule | <Rule> · Rules (Rules opens the terms; rules 10 and 11 now named: Others' work, Explicit content in public) |
| Standing | Appeal · Appeal by Mar 9 · Appeal sent Dec 9 · Plain kept its decision. · This broke the rule named above. · Plain looked at the comments around it. · “<note>” · Your comment is back. · Your account is open again. · You deleted this comment. · Questions: plainbrowser.com/support |
| A report's outcome | Plain acted on it. · No rule was broken. |
| The field | What did Plain get wrong? (prompt) · Cancel · Send Appeal / Sending (VoiceOver) · <n> characters left (VoiceOver) |
| A failed send | Couldn't send. Try again. · You're offline. · You can appeal again at 4:30 PM. (another day: "…again Dec 10, 4:30 PM.") |
| The screen | Couldn't load. · You're offline. · Try Again |
| Banned Passport | Reason: Harassment in messages you sent. (the rule and where it was broken, one line; "…in comments you posted.", "…on this account.", or "Reason: Harassment." without Notices) · Think it's a mistake? Ask for a Review (opens the field; the support page when Notices can't) · Notices |
| Toasts (Show) | Plain closed your account · Plain removed your comment on example.com · Plain restored your comment on example.com · Plain reversed its decision on your comment · Your account is open again · Plain answered your appeal |
| Push (server's `loc-key`, shown in the phone's language) | An update about your account |
