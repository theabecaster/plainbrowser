# Swipe back everywhere: audit and fixes (2026-12-07)

Owner, 2026-12-07: "we should audit and ensure gestures like swiping right going back work in the
whole app and all of its features when back is allowed of course. look at how iMessage does this
and fix it". Branch `swipe-back`, from `messages` at 36c325aa.

## How iMessage and Settings do it (the model)

- **A pushed screen goes back with a swipe from the leading edge**, following the finger; let go
  short of about half the width, slowly, and it springs back and stays. This is
  `UINavigationController.interactivePopGestureRecognizer`.
- **iOS 26 added the full-width swipe**: in a navigation stack, a swipe toward the trailing edge
  that starts anywhere in the content pops too, "in cases that are not covered by
  `interactivePopGestureRecognizer`" (`interactiveContentPopGestureRecognizer`, iOS 26.0+; Apple's
  documentation and the iOS 27.2 SDK header, checked 2026-12-07). Messages, Settings and Mail all
  have it.
- **In a conversation the two coexist with the bubbles' swipes**: a swipe right that starts on a
  bubble is a reply; a swipe left anywhere shows the times; a swipe right off a bubble, or from
  the edge (even over a bubble), goes back to the list.
- **The photo viewer closes with a swipe down**; sideways it moves between photos. It has no Back.
- **A sheet with no Back closes with a swipe down** (the system's), unless closing would lose
  something (`isModalInPresentation`).
- **Nothing goes back where Back isn't offered**: a root screen, a step that must finish, a
  confirmation.

## The audit

"Before" is `messages` at 36c325aa, measured by `SwipeBackTests` on an iPhone 17 simulator where a
test exists (marked *t*), else read from the code. RTL: the system's pops and Plain's own edges
follow the leading edge (`OpenerEdgeSwipe.leadingEdge`, the conversation's swipes read
`effectiveUserInterfaceLayoutDirection`).

| Surface | Presented as | Edge swipe before | Full-width before | Conflicts | After |
|---|---|---|---|---|---|
| Messages: list → conversation (phone) | `UINavigationController` in a full-screen child of the browser, bar hidden | **No** *t*: the delegate was set before the navigation made its gestures, so the hidden bar kept them off; an edge swipe over a bubble became a reply | **No** *t* | Swipe-to-reply took any rightward swipe anywhere in a message's row; the opener edge swipe of a link-opened tab under Messages could fire behind it | Edge and full-width pops, both interactive and cancellable; reply only on the message itself; the browser's edges stand down while Messages is up |
| Messages in the Duo side pane (list → conversation) | The same controller as the pane's section | No (same cause) | No | The pane's swipe toward its edge (close the pane) is the same direction as Back; the pane's leading edge is the divider's strip | Back first: the pane's close swipe begins only from the list; the divider keeps its strip, the full-width swipe goes back from anywhere else |
| Conversation → Info | Page sheet (SwiftUI `NavigationStack` root, Done) | — (no Back) | — | — | Swipe down closes (system), unchanged |
| Info → member | No member screen: members are rows with menus | — | — | — | Nothing to add |
| Info → Add People, New Message | Sheets over the conversation / list | — | — | — | Swipe down closes (system), unchanged |
| Media viewer | Custom `overFullScreen` zoom | — (no Back) | — | Sideways is the carousel | Swipe down closes, follows the finger, a short one springs back *t* (it already did) |
| Post viewer (a card's post over the chat, `docs/research/post-viewing.md`) | Custom zoom out of the card; beside the side pane it takes the page area | — (no Back of its own; its header's Back is the page's) | — | The leading edge is the page's own Back when it has history (WebKit's). The browser's edges (opener, sidebar, side pane) stand down while it is up | A swipe down on the header closes, follows the finger, a short one springs back (`FixedChoices.postViewerSwipeCommit`). The page itself scrolls |
| Add Friends from Messages (and Requests) | The Passport sheet with Add Friends as its root (Done) | — | — | — | Swipe down closes (system) |
| Passport → Add Friends, → Name and Photo | SwiftUI push, bar hidden for the pinned header (`sheetTitle`) | **No** (the hidden bar) | No | — | Edge and full-width pops *t* |
| Passport → Settings for Messages → Blocked | SwiftUI push in a form sheet, bar hidden | No | No | — | Edge and full-width pops |
| Passport scanner, photo crop | `fullScreenCover` | — | — | Framing a code, a crop | Close / Cancel only, by design (a step that must finish or be cancelled) |
| People Nearby | A section of Add Friends | — | — | — | Nothing to add |
| Site Comments, its Report | Form sheet with detents; Report sheet | — | — | Report can't close while sending (`interactiveDismissDisabled`) | Swipe down closes (system), unchanged |
| Settings → Search Engine, App Icon, Import, Privacy Report (→ Last 30 Days), About (→ credits) | SwiftUI pushes, bar hidden | **No** *t* | No | — | Edge and full-width pops *t*; Settings itself closes with a swipe down *t* |
| History, Reading List, Downloads, Favorites (Bookmarks), Archived Tabs, Search Tabs | Sheets, no pushes | — | — | List rows' swipe actions | Swipe down closes (system), unchanged |
| Reader | A reader web view over the tab's page; Back closes it | **No** *t*: the opener swipe stood down in Reader and the reader's web view has no swipe | — | WebKit's swipe back is on the page under it; the hidden Left sidebar's edge | The edge swipe slides Reader off with the finger, the page under it, a short one springs back *t*; the sidebar's edge waits for it |
| Pages (history, a link's opener, a post's card) | WebKit's swipe; `OpenerEdgeSwipe` | Yes | — | — | Unchanged |
| Share extension | The system's share sheet, one screen | — | — | — | Swipe down cancels (system), unchanged |
| Onboarding, the update intro | Steps that must finish | — | — | — | No back gesture, by design |

## The fixes

1. **`SwipeBack`** (FeatureUI): one delegate per navigation stack for both pop gestures, which
   begin wherever there is a screen to go back to and no transition is running. Plain's sheet
   header (`sheetTitle`) hides the bar, which turned UIKit's swipe back off on every pushed sheet
   screen; the header now keeps it (`keepsSwipeBack`). Messages' stack uses it too, installed
   once the navigation's view exists (before that, it had no gestures to keep).
2. **The conversation**: the reply swipe begins only when the finger came down on the message
   itself (bubble, card, photos, quote: `ChatMessageCell.isOnMessage`), read at the touch-down
   point, not where the pan began. A touch that comes down on a message or a pile never reaches
   the full-width pop (`SwipeBackContent`, asked in the pop's `shouldReceive`); every other touch
   does, with no failure relation, so Back follows the finger from the first point (owner,
   2026-12-07, after build 2612072254: the reply "gets in the way of the navigation back
   gesture"). A per-touch `shouldBeRequiredToFailBy` was tried first and lost: UIKit asked it
   before the pan's `shouldReceive`, so a swipe on a bubble popped. The reply waits for the edge
   pop by identity (its class is UIKit's). Swiping left for the times and through a pile of photos are unchanged.
3. **Reader**: `OpenerEdgeSwipe` takes the leading edge in Reader first, as Back does: the reader
   follows the finger with the pop's shadow on the page under it, a release past the pop's line
   or a flick (`FixedChoices.openerSwipeCommit`, `openerSwipeFlickSpeed`) slides it off on
   `Motion.backToOpener` and closes it; a short one returns on `Motion.tabSwitch`, the opener
   swipe's own pair. Signposts `reader.swipe` and `nav.back` ("closes reader").
4. **The browser's edges stand down under Messages**: the opener swipe, the sidebar's and the side
   pane's edge swipes do not begin while the full-screen Messages is up.
5. **The side pane**: its swipe toward the edge closes the pane only from Messages' list; on a
   conversation it is Back. The divider's strip keeps the pane stack's edge pop waiting for it.

## Proof

`SwipeBackTests` (PlainUITests/Features/Gestures), iPhone 17 simulator: per surface an edge swipe
pops and a short swipe let go stays; the conversation's full-width swipe off a bubble pops; a
swipe right on a bubble is a reply and stays; the viewer and Settings close with a swipe down.
Before the fix (`messages` at 36c325aa) the conversation's edge and full-width swipes, Settings'
page and Reader failed (the Passport's pushed screens and About share Settings' cause; the first
run's test could not reach them); the viewer's swipe down and the
bubble's reply passed. After: all nine pass on the iPhone 17 simulator.

Frame strips: `SwipeBackCaptureTests` with a screen recording beside it (the conversation's pop,
Info's swipe down, Add Friends' pop, Reader's slide), every recorded frame, on the iPhone 17.

The Duo's inner screen, folded open through Device Hub (2026-12-07, after `messages` cf6c4a38):
the side pane's conversation goes back to its list with a swipe across, and from the list the
same swipe closes the pane; Add Friends and Name and Photo pop on the Passport's centered sheet;
Reader slides away, a slow swipe too; a swipe on a message replies. All six pass. A swipe that
starts on a message within the edge's own reach (about 40 pt) is Back, as in Messages: the edge
wins there, and the tests start the reply a third of the way into the row. The earlier
"stall" was the stand-in window and the tests: they swiped from the window's edge, outside the
centered sheet, and read the browser's own Back in the top bar as Add Friends' Back.
