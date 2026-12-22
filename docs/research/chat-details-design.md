# A chat's top bar and its Info: layout (2026-12-18, chat-details-design lane)

Owner, 2026-12-18: "look into the chat detail page: the UI and layout need to be refined. There
are things centered that shouldn't be. ... It feels off now, empty and not well balanced, like a
photo with bad composition. Same for when you're in a thread: the top chat button should be by
the back button in my opinion. But research and figure out what's best."

Proof (before and after sheets, every state, light and dark, iPhone 17 and the Duo's two
screens): `build/chat-details-design-proof/` (gitignored).

## 1. What the best apps do (web research, 2026-12-18)

Evidence for 2025 and 2026 is thin: most write-ups describe Liquid Glass styling, not where
things sit. Rows marked (not re-verified) are the apps' long-standing layouts, not a 2026 source.

| App | The chat's top bar | Its details screen |
|---|---|---|
| Apple Messages, iOS 26 | Centred: the picture over the name in a glass bubble ([AppleInsider forum](https://forums.appleinsider.com/discussion/240878)); a tap opens the details ([Apple guide](https://support.apple.com/en-us/guide/iphone/iph82fb73ba3/ios)) | Large centred picture and name; call, FaceTime and mail became round buttons ([Tom's Guide](https://www.tomsguide.com/phones/iphones/ios-26-messages)); then grouped rows; shared items by kind. People complained the media was hard to find ([Apple Community](https://discussions.apple.com/thread/256137251)) |
| WhatsApp iOS (Liquid Glass, 2026) | One glass button with the picture, name and status; a tap drops a menu (Search, Contact info, Media, Mute...) ([WABetaInfo](https://wabetainfo.com/whatsapp-is-rolling-out-a-new-navigation-experience-for-chats/)). Leading, right after Back (not re-verified) | Centred picture and name, a row of 3 to 4 action tiles filling the width, then grouped cards (not re-verified; [9to5Mac](https://9to5mac.com/2026/05/15/whatsapp-finally-starts-rolling-out-liquid-glass-more-broadly-on-ios/) mentions the redesign only in passing) |
| Telegram iOS | Name centred, picture at the trailing edge (not re-verified; [Telegram blog](https://telegram.org/blog/new-design-ai-summaries)) | Large centred picture, a full-width row of 4 to 5 rounded tiles, an info card, then media tabs |
| Signal iOS | Picture and name leading, after Back (not re-verified); a tap opens the chat's settings ([Signal support](https://support.signal.org/hc/articles/360009091591)) | Centred picture and name, an action row, then grouped rows |
| Instagram DMs | Picture and name leading (not re-verified) | Centred picture, round buttons, a list |
| Apple HIG, Toolbars (navigation bars folded in, 2025) | "Elements that let people return to the previous document ... appear at the far leading edge, followed by the view title"; the title "can appear [in the center] if it's not on the leading edge" ([HIG](https://developer.apple.com/design/human-interface-guidelines/toolbars)). No rule picks one; iOS 26 adds `UINavigationItem.subtitle` | Large titles turn into the small title on scroll |

## 2. Recommendation

**The thread's top bar: the picture and name right after Back, leading.** What decides it:

- The Duo's inner screen and the iPad: a centred title there sits up to 450 pt from Back and
  reads as two unrelated controls. Leading keeps "back" and "who" one unit at every width.
- The HIG allows it in so many words: Back at the leading edge, "followed by the view title".
- Most chat apps do it (WhatsApp, Signal, Instagram); Apple and Telegram centre it.
- No control is added: the title stays the one button to Info.

**Info: a centred identity, then the chat's options as one row of tiles that fills the width,
then the gallery.** Every source centres the person or group on its details screen (the screen
is about them); what keeps it from feeling empty is a full-width row of actions under it, not
lone rows and words floating in the middle. Plain's rules then trim it: only actions the chat
has (no Call, no Search: Plain has neither), no dimmed tiles, no words under them.

## 3. Audit of the screens before (2026-12-18)

Read from `build/chat-details-design-proof/before/` (17, 17-dark, duo-outer, duo-outer-dark,
duo-inner, duo-inner-dark; every state of `ChatDetailsCaptureTests`).

**The thread's top bar**
- The picture and name are centred between Back and an empty trailing side (Hide Again shows
  almost never), so on every screen they float apart from Back: 130 pt of gap on the iPhone 17, a
  third of the pane on the Duo's inner screen. Back and "who" read as two unrelated things.

**Info**
- **Mute is centred in its row** while Hide Media under it, and Members above it, start at the
  card's leading edge: the system menu's label centres itself. The one control that breaks the
  card's edge is the first thing the eye lands on.
- **The group's name field has no icon**, so its words start 40 pt left of Members' words under
  it: two text edges in one card. It also repeats the name printed large just above, with nothing
  saying it can be changed.
- **"Change Photo" sits between the picture and the name**, 8 pt from each, in the accent: a third
  line of words wedged into the identity, which splits picture from name and pulls the eye to a
  rare action.
- **"Info" in the bar** names the screen while the header names the chat right under it: two
  titles, and the bar's is the one that says nothing.
- **Mute and Hide Media are two full-width rows** of 58 pt for two short words and a switch:
  most of each row is empty card, and they push the gallery down.
- **The short-window header (Duo outer, Duo inner)** sits in a row about three times its height:
  about 60 pt of empty paper above and below the picture and name, with the right half of the row
  empty, so the screen opens on blank space ("a photo with bad composition"). Its picture also
  starts 20 pt inside the cards' edge.
- **On the Duo's inner screen** the form sheet is 760 pt wide: the header row hugs the left and
  leaves ~550 pt of nothing beside it, while the rows below stretch across.
- Dark matches light: the same composition problems, no contrast issue seen.

## 4. What changed

**Thread:** the title button (picture, name, the line under it) sits right after Back at every
width. Back draws only its chevron's width (28 pt) and its tap target reaches 16 pt into the
margin before it, so it stays 44 pt wide; the picture is 4 pt after the chevron's slot. No
control added or removed; the push and pop crossfade as before.

**Info:**
- The bar has no word at rest; once the name scrolls under it, the bar shows the chat's name
  (crossfade, `Motion.crossfadeDuration`).
- The header: picture, then 12 pt, then the name and the line under it as one group (2 pt).
- A group's picture is one control with a camera badge on its corner (accent, card ring);
  "Change Photo" / "Add Photo" are its VoiceOver label and are no longer printed.
- The group's name field has a pencil, so its words line up with Members' and it reads as
  editable.
- Mute and Hide Media are one row of two tiles that fill the width (the page sheet's captioned
  tile: symbol over word, a lifted card). On, a tile wears the accent's wash and the filled
  symbol: Mute reads "Muted" (a tap unmutes at once), Hide Media stays a switch to VoiceOver.
  Plain Team's chat has Mute alone.
- The short-window header (Duo outer, Duo inner's form sheet) is one row as tall as what it holds:
  the grid layout never re-measured it when it turned compact (a plain invalidation names no
  section), so the tall header's height stayed around it; and the cell's default 15 pt above and
  below are gone (the header draws its own 8 pt). The picture, the cards and the tiles share one
  edge. `ChatInfoLayoutTests` holds both.
