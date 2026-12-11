# Chat gallery: Media, Links and Files in a chat's Info (design, 2026-12-10)

Lane `chat-gallery`. Status: approved by the lead 2026-12-10 with changes (§0); building.

Owner, 2026-12-10 (very important): "a gallery of all photos in a thread details all media should
be accessible and links and documents or files in three tabs when a groups photo or name is tapped
same for dm chats and allow pinning in each gallery. design the ui to match our app feel and
style". Later the same day: pins are "Only me"; and "look at iMessages implementation of this with
our own tweaks I've asked for and fitting it to the apps current feel and architecture".

## 0. The lead's review (2026-12-10), folded in below

1. The gallery comes above the fold: header, then Mute and Hide Media, then the tabs and items.
   Report, Block and Leave Group or Delete Conversation move into one ellipsis menu in the sheet's
   bar, opposite Done, destructive last and red, with today's confirmations. A group's members
   become one row that opens the full list. On an iPhone 17 and the SE the tabs and one full row of
   tiles show at the first height.
2. No line under Hide Media (owner, 2026-12-09: no explanatory hints under settings rows).
3. Info as one UIKit collection view: approved.
4. Links match the chat: a post card opens Post View exactly as its tap in the chat does (one code
   path), any other link opens in a tab.
5. No Delete in this lane: the menu mirrors the chat's. "Delete for me in chat and gallery" is a
   question for the owner.
6. The pin glyph reads on any photo (a scrim), checked against the video badge at SE width.
   "Pinned" stays; month labels take the style of Plain's other list headers.
7. The cover and the absence of marked items as designed, plus a test that nothing is decoded or
   prefetched while covered.

## 1. The answer

The chat's Info sheet (a tap on the header's photo or name, DM or group, as today) gains three
tabs under what it already shows: **Media** (every photo and video), **Links** (every web address,
cards and links in text), **Files** (every document). Each tab lists the newest first, grouped by
month, with the items the user pinned first. A hold on an item is its menu: Pin or Unpin, Show in
Chat, then what the chat offers for it (Save, Copy Link, Share, Undo Send while the chat
allows it; no Delete, §6.4). Pins are the user's own, kept in the account's settings record (end-to-end sealed, no
server change), so they follow the account to every device and a reinstall.

## 2. What iMessage does, what Plain keeps, what Plain changes

Source: Apple's iPhone User Guide, "Share content in Messages on iPhone" (iOS 27 edition, read
2026-12-10): "Tap the contact or group icon at the top of the conversation. Swipe left, then tap
Photos, Links, Documents, Locations, or Wallet." "If a category doesn't appear, you didn't
receive anything of that type in this conversation." "Touch and hold the message bubble containing
the attachment, then tap Pin." Pinned content is raised "in the Shared with You section of
supported apps, in Messages search, and in the conversation details." "Photos can be saved to your
library, but not pinned." The guide does not describe the grid's density, See All, months or the
item menu; rows marked (\*) are from iOS 18's Messages and are to be checked on a simulator before
we rely on them, not copied.

| iMessage | Plain keeps | Plain changes, and why |
|---|---|---|
| The header's picture and name open the details | Yes: `ConversationTitleButton` already opens Info for DMs and groups | Nothing |
| Categories as separate places (sections with See All\*, or a swiped row of categories) | One place under the chat's settings | Three tabs, Media, Links, Files, in one segmented control (owner). No Locations or Wallet: Plain sends neither |
| A category with nothing is left out | — | All three tabs always show, so nothing moves between chats; an empty tab says so in one line |
| Square thumbnails, tight gaps, video length on the tile\* | Yes: square, aspect-fill, 2 pt gaps, the length bottom-trailing in the chat's own badge | Columns follow the width (§5.3): 3 on the SE, 4 on most phones, more on the Duo's inner screen and iPad |
| Newest first\* | Yes | Month labels between groups ("December 2026"), the Photos app's way of finding things by time |
| Pin from the bubble's hold; photos can't be pinned; pins show in details, search and Shared with You | Pin from a hold | Pin from the item's hold in its tab (owner: "pinning in each gallery"; a bubble can hold several items, so the chat's menu does not pin); photos and videos can be pinned too; pins show first in their tab only. Personal pins (owner: "Only me") |
| Hold menu: Save, Copy, Share, Delete\* | Save, Share, Copy Link | Plus Pin and Show in Chat; Undo Send in its window. No Delete: Plain's chat menu has none for a delivered message (§6.4) |
| Select several\* | — | Left out of this lane: a select mode needs a toolbar, batch confirmations and rules with hidden items. Owed if the owner asks |
| Apple's glyphs, type and Liquid Glass chrome | — | Plain's paper sheet, New York title, `Glyph`, `Motion` tokens and haptics (docs/ui-motion.md) |

## 3. Screen structure

Info stays one sheet. Its first height ends one row of tiles under the tabs (`InfoFold`, now
measured to there), large by a drag or a scroll (`prefersScrollingExpandsWhenScrolledToEdge`).
Top to bottom:

1. The sheet's bar: **•••** (leading) with Report…, Block (a DM), then Leave Group or Delete
   Conversation, red, last; the title "Info"; Done (trailing).
2. The header: picture, name in New York, "@username" or the member count (unchanged).
3. A group's card: Group Name (the field, any member) and **Members** (the first faces and a
   chevron), which opens the members screen: every member, Add People (admins), swipe or hold to
   Remove (admins), as Info's list does today.
4. Mute and Hide Media (no line under them).
5. **The tabs**: Media | Links | Files, a segmented control on the paper; once the list scrolls
   past them they stay under the sheet's bar.
6. **The tab's items**: pinned first, then month groups, newest first; pages load as the list
   nears the end.

In a short window (under 700 pt: the Duo's screens in landscape or closed, the SE) the header is
one row, the picture (52 pt, its menu on the picture) beside the name and the member count or
username, so the tabs and a full row of tiles show at the first height (lead, 2026-12-11). From
the window's height, never the device; the sheet's own height changes with its detent.

Today (before this lane) the group's every member is its own row (up to 32), Add People under
them for admins, then Report and Block, then Leave Group: on an iPhone 17 a group of 6 put the
first tile about 900 pt down.

### 3.1 The code argues against one part of the lead's decision: Info becomes UIKit

Info today is a SwiftUI `List` (`ChatInfoView`, MessagesSheets.swift). A UIKit grid cannot sit
inside a `List` row without its own scroll view or giving up cell reuse, and a `List` has no
prefetching or pinned tab header. So the sheet becomes one UIKit `UICollectionView` with a
compositional layout (`ChatInfoViewController`): sections 1 to 6 are list sections
(`UICollectionLayoutListConfiguration`, inset grouped, Plain's paper row backgrounds) whose rows
keep their SwiftUI views through `UIHostingConfiguration` (the header, the photo control, the name
field, Mute's menu, the Hide Media switch and its ask, member rows), with member removal on the
list configuration's trailing swipe; the tabs are a pinned boundary header; the items are UIKit
cells. The sheet's bar (`sheetTitle`: •••, "Info", Done), the alerts, Add People and the pushed
members screen stay SwiftUI, around the controller; one `@Observable` state object holds what
they share with the rows (the name being typed, Hide Media's pending answer).
Every accessibility identifier stays (`chat.info.*`), so the existing UI tests keep working, and
`InfoFold` reads Mute's footer from the layout instead of `onGeometryChange`. Cost: a rewrite of
about 340 lines of a tested screen; the matrix rows of Info are recaptured and compared with
today's.

Rejected: a "Media, Links and Files" row that pushes a separate gallery screen (WhatsApp's). It
keeps Info's code, but it is a second screen and a second step the owner did not ask for.

## 4. Data: queries, index, paging

All reads run in the engine (`Messages` module) on its store's reader, never on the main thread.
The UI gets small `Sendable` values page by page. No query decodes the thread; none reads more than
one page of rows.

### 4.1 Store migration `m16.gallery`

```sql
-- Media and Files: one partial index per kind. A partial index with `kind IN (1, 6)` is not used
-- for `kind = 6` (SQLite only matches the index's own term; checked with sqlite 3.54, below).
CREATE INDEX message_on_media ON message(conversation_id, sort_key) WHERE kind = 1;
CREATE INDEX message_on_file ON message(conversation_id, sort_key) WHERE kind = 6;

-- Links: the addresses of every card and every text (and caption), found once per message.
CREATE TABLE gallery_link (
  message_id INTEGER NOT NULL REFERENCES message(id) ON DELETE CASCADE,
  position INTEGER NOT NULL,           -- 0 = the card's address, then the text's in order
  conversation_id INTEGER NOT NULL,
  sort_key INTEGER NOT NULL,
  url TEXT NOT NULL,
  PRIMARY KEY (message_id, position)
) WITHOUT ROWID;
CREATE INDEX gallery_link_on_conversation ON gallery_link(conversation_id, sort_key, message_id, position);

-- Messages whose addresses are still to be found. Triggers fill it for every writer (queue, log,
-- snapshot, outbox, edits), so no insert path can be missed.
CREATE TABLE gallery_link_todo (
  message_id INTEGER PRIMARY KEY REFERENCES message(id) ON DELETE CASCADE,
  conversation_id INTEGER NOT NULL
);
CREATE INDEX gallery_link_todo_on_conversation ON gallery_link_todo(conversation_id);
CREATE TRIGGER gallery_link_ai AFTER INSERT ON message
  WHEN new.state != 4 AND (new.kind = 2 OR instr(new.body, '.') > 0 OR instr(new.body, '://') > 0)
BEGIN INSERT OR IGNORE INTO gallery_link_todo VALUES (new.id, new.conversation_id); END;
CREATE TRIGGER gallery_link_au AFTER UPDATE OF body, card_url, sort_key, state ON message
BEGIN
  DELETE FROM gallery_link WHERE message_id = new.id;
  INSERT OR IGNORE INTO gallery_link_todo
    SELECT new.id, new.conversation_id WHERE new.state != 4 AND (new.kind = 2 OR instr(new.body, '.') > 0 OR instr(new.body, '://') > 0);
END;
INSERT INTO gallery_link_todo SELECT id, conversation_id FROM message
  WHERE state != 4 AND (kind = 2 OR instr(body, '.') > 0 OR instr(body, '://') > 0);

-- The user's pins, mirrored from the settings record (§7), as `hidden_mark` is.
CREATE TABLE gallery_pin (
  conversation TEXT NOT NULL,         -- the chat's server id
  item TEXT NOT NULL,                 -- §7.1
  pinned_order INTEGER NOT NULL,      -- the record's order; higher is newer
  local_only INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (conversation, item)
) WITHOUT ROWID;
```

**The link finder** (`MessagesEngine.findGalleryLinks`): drains `gallery_link_todo` in batches of
200, one write transaction each, with `MentionText.links(in:)` (the conversation's own rule: http
and https, bare "robin.dev" included) plus the card's `card_url`, one row per distinct address in a
message. It runs for the chat first when its Links tab opens (the 3,000-message first run is
measured, §9), and in the background after each publish round while anything is left. An unsend
(`state` 4) or an edit empties the message's rows in its own transaction (the trigger), and the
store's `secure_delete` takes the words off the file, as for the body (storage S4.3).

### 4.2 Pages

A page is 40 messages (Media: up to 400 tiles; Files: 40 rows), a keyset on `sort_key`, so a page
costs the same at the top and 3,000 items down:

```sql
-- Media (Files: message_on_file, attachment kind 4)
SELECT a.message_id, a.position, a.kind, a.state, a.file_name, a.width, a.height, a.duration_ms, a.thumb,
       m.client_id, m.sort_key, m.sent_at, m.author_id
FROM attachment a JOIN message m ON m.id = a.message_id
WHERE a.message_id IN (
  SELECT id FROM message WHERE conversation_id = ? AND kind = 1 AND state != 4 AND sort_key < ?
  ORDER BY sort_key DESC LIMIT 40)
  AND a.kind IN (0, 1)
ORDER BY m.sort_key DESC, a.position;

-- Links
SELECT l.message_id, l.position, l.url, l.sort_key, m.client_id, m.kind, m.card_title, m.card_data, m.sent_at, m.author_id
FROM gallery_link l JOIN message m ON m.id = l.message_id
WHERE l.conversation_id = ? AND (l.sort_key, l.message_id, l.position) < (?, ?, ?)
ORDER BY l.sort_key DESC, l.message_id DESC, l.position DESC LIMIT 60;
```

Spike (sqlite 3.54, 20,000 messages in 4 chats, with and without `ANALYZE`): Media and Files search
`message_on_media` / `message_on_file` (`conversation_id=? AND sort_key<?`), 0.05 to 0.08 ms a page;
with one `kind IN (1, 2, 6)` index the planner walked the whole chat's `message_on_conversation_sort`
instead (1.4 ms for Files). Links search `gallery_link_on_conversation`, 0.02 ms. A package test
asserts each plan (`EXPLAIN QUERY PLAN`), so a later schema change cannot quietly lose it.

A read again after a change (a message, a download, a pin) keeps the old list on screen until
the new one lands, so a new message does not flash the tab, and it stays usable: downloads land
often while a gallery is open, and a list that ignored holds meanwhile lost them (tier 1,
2026-12-11). A hidden item leaves at once by the chat's marks; an action on an item deleted in
those milliseconds fails harmlessly (its file is gone, its pin is dropped, Show in Chat says the
message is gone), and anything open on it closes when the new list lands.

Pinned items are one query per tab (`gallery_pin` joined to the message by client id), shown
above page 1; pinned items are not repeated in their month.

### 4.3 What a page leaves out, in the query or right after it

| Case | Rule | Where |
|---|---|---|
| Unsent | `state != 4` | SQL |
| Deleted for me, a deleted chat, a cleared range | The row is gone (cascade to `attachment`, `gallery_link`) | Store |
| Hidden by a mark, or by Hide Media | Read with the page (the engine marks it), then left out unless the visit shows that message (§6.2) | UI, per item |
| Blocked sender | As in the chat: what came before the block stays, nothing new arrives (the server drops it) | — |
| Countdown or disappearing messages (lane `chat-timer`, not on dev) | Whatever removes a message from the chat removes its row, so its items go from the gallery with it; a later lane that only blanks a row must also set `state` or delete it (contract written in this doc for that lane) | Store |
| Not downloaded, failed, expired | Shown, with their state (§6.1) | — |
| A system notice, an undecryptable or unsupported message | Never an item | SQL (kind) |

### 4.4 Into the UI

`MessagesUIModel` gains (implemented by `MessagesServiceModel` and the fixtures):

```swift
func galleryPage(_ tab: ChatGalleryTab, in conversation: UUID, after: ChatGalleryCursor?, showsHidden: Bool) async -> ChatGalleryPage
func galleryPinned(_ tab: ChatGalleryTab, in conversation: UUID, showsHidden: Bool) async -> [ChatGalleryItem]
func setGalleryPinned(_ pinned: Bool, item: ChatGalleryItemID, in conversation: UUID)
func galleryRevision(of conversation: UUID) -> Int   // observed: bumps on the engine's messagesChanged and on pins
```

`ChatGalleryItem` carries the item's id (§7.1), the message id, the sender, the date, `isOwn`, the
pin, and one of `ChatMedia` (the chat's own type: thumb, file, state, duration), `ChatGalleryLink`
(address, title, host, the card's thumb) or `ChatFile`. One owner per state: the engine owns rows
and pins; the gallery controller owns only the loaded pages and the selected tab; the
conversation's visit (`HiddenMessages`) owns what may show. On a revision bump the controller reads
again only what it has loaded (pinned + its pages, by the same keysets) and applies the difference
with a diffable data source.

## 5. Layout

### 5.1 The tabs

A system `UISegmentedControl` with the three words, in the paper (Liquid Glass is for floating
controls only, ui-reference "Visual and motion"), full width less the cards' insets, 44 pt target,
centered. Why not Plain's own `SidePanePicker`: that picker exists because four segments did not fit
a 157 pt pane as words (decisions.md, "Side pane picker"); three short words fit every sheet width
here, SE at AX sizes included (they stop growing at the largest non-accessibility size, as a tab
bar's items do, and show large on a long press, ui-reference "Text inside fixed-height chrome").
The side pane's sections are picked by "a segmented control" too, so this is the app's existing
grammar. Pinned under the sheet's header while items scroll, on the sheet's paper with the header's
hairline under it while something runs beneath (`setSeparated`, as the chat's header).

### 5.2 Rows and tiles

- **Media tile:** square, aspect fill, 2 pt gaps, no rounding inside the grid (the grid's outer
  corners follow the sheet's). Video: the chat's length badge bottom-trailing. Pinned: `pin.fill`
  (`Glyph.pinned`) at 10 pt, white, on a 20 pt round scrim plate (black at 45%, so it reads on
  white and on black photos, light and dark), top-trailing; the video badge keeps the
  bottom-trailing corner, so at SE width (124 pt) the two never meet. Not here yet: the stand-in
  blur (`attachment.thumb`) with `arrow.down` on a plate; loading: the chat's progress ring;
  gone ("No longer available"): the stand-in faded to 35% with `exclamationmark.circle`.
- **Link row:** a 44 pt square picture (the card's, rounded 8 pt) or the site's glyph on a tile
  (`CardSite`, never a logo), then the title (the card's, else the host) in body, two lines at most,
  then "host · Dec 3" in footnote secondary. Pinned: `pin.fill` trailing in secondary ink.
- **File row:** the file's glyph (by type, as the chat's file bubble), name in body (middle
  truncation, one line; two from the accessibility sizes), then "2.4 MB · PDF · Dec 3". Not here
  yet: the row's trailing `arrow.down.circle`; loading: its ring; gone: the line says "No longer
  available".
- **Month label:** the style of Plain's list headers (the inset-grouped header: footnote,
  secondary ink, as Members' and History's), at the cards' leading inset; "This Month" is
  not used, every month is named ("December 2026", localized by `DateFormatter` template `MMMMy`).
- **Pinned group:** first, under the label "Pinned" (the month labels need it: without it the pins
  read as the newest month). No label when nothing is pinned.

### 5.3 Columns (bounds only, never the device)

`columns = max(3, ceil(width / 132))`, width = the collection view's. Tile = (width − gaps) /
columns. Result: SE 375 → 3 (124 pt); 17 402 → 4 (99 pt); 18 Pro Max 440 → 4 (109 pt); Duo outer
466 → 4 (115 pt); a 580 pt form sheet (Duo inner, iPad) → 5; 700 pt → 6. Text sizes never change
the tile; links and files rows grow with Dynamic Type and stack their line under the title from the
first accessibility size.

## 6. States (docs/state-rules.md format; added there when built)

| What | Shows when | Never |
|---|---|---|
| The tabs | Always in Info, DM and group, every chat state (a request, read-only, left) | A count or a badge on a tab |
| A tab's items | Anything of its kind in the chat that the chat would show | Unsent, deleted, notices |
| Empty tab | `photo.on.rectangle` / `link` / `doc` at the empty-state size and one line: "No photos or videos", "No links", "No files" | A hint, a button |
| An item the visit covers (its message marked, or Hide Media on and it carries media; not shown in this visit) | Absent | A blurred or covered tile, a count, a name; a decode or a prefetch |
| An item the visit does not cover | Listed as any other, in its place | |
| Show All row (`eye.slash` and **Show All**, one row above the items) | Anything loaded in the tab is covered, or Hide Media is on and the visit's Show All has not run | A count, a picture |
| Show All filling the tab | The same, with nothing in the tab that shows (in a Hide Media chat, an empty tab too: it would tell) | The empty line |
| The visit's change (a show in the chat, Hide Again, the last shown one hidden again, the background, the chat leaving) | Covered items leave every tab in that frame; a viewer, Quick Look or share sheet on one closes | A snapshot of one in the app switcher (the existing window cover) |
| Pinned group, "Pinned" label | One or more items of the tab pinned and showable | |
| Pin | The item's hold menu, when not pinned | On an item that is gone |
| Unpin | The item's hold menu, when pinned | |
| Show in Chat | Always in the menu | |
| Save | Media, once the file is here | Links, Files (Share has Save to Files) |
| Copy Link | Links | |
| Share | Media and Files once here; Links always | |
| Undo Send | While the chat's menu offers it for that message (own, in its 2 minutes) | Delete (§6.4) |
| Download (a tap) | A video or file not here yet; a photo not here starts by itself when its tile shows | A download of a whole page in the background |

### 6.1 Taps

- **Media:** the existing viewer zooms out of the tile (ui-motion §4.1) and pages through the
  gallery's order (pinned, then newest first) over what is here, loading pages as it nears its
  end; swipe down shrinks back into the tile. Videos play as in the chat. A tile not here: the
  tap downloads it and the viewer opens on it when it lands; while the viewer is open it only
  grows at its end, so one that lands earlier in the order is opened from its tile.
- **Link:** the chat's own tap: Info closes, and the conversation runs the same handler as a tap
  in its bubble. A post card opens Post View out of its card (the chat shows the card first,
  loading earlier messages if it must); any other address opens in a tab (`openLink`), app links
  staying iOS's default.
- **File:** Quick Look over the sheet, as the chat's file bubble; not here yet: the tap downloads
  it, and the next tap opens it, as in the chat.
- **Show in Chat:** Info closes and the chat scrolls to the message and flashes it
  (`scroll(to:flash:)`, `findEarlier` when it is not loaded yet, as a quote's tap).

### 6.2 Hidden messages (lead, 2026-12-10, from the hidden-rework lane; replaces the first design)

The gallery is part of the chat's visit (Info opens over the chat; opening it does not end the
visit, opening a link in a tab does), and the visit answers per message, never with one switch:

1. The unlock is per message. A tap on a cover in the chat shows that message only; a hidden
   message that arrives later is covered. The gallery asks the visit about each item
   (`ChatGalleryHost.galleryIsCovered`: its message, whether it is marked, whether it carries
   media, its date). Pages bring every item, marked ones too; the visit's answer decides.
2. What a tab shows: the items not covered, listed normally. While anything of the tab is
   covered, or Hide Media is on and the visit's Show All has not run, one Show All row sits at
   the top, above what shows (`eye.slash` and **Show All**, no count, no picture). With nothing
   that shows, it fills the tab. A covered item is absent, never a blurred tile: never drawn,
   decoded or prefetched. A page that brings only covered items is followed at once by the next,
   up to `FixedChoices.messagesGalleryCoveredReads` in a row.
3. Show All in the gallery is the chat's own (`ConversationViewController.showAllHidden(at:
   alsoLoaded:)`): its ask (once per visit) and motion. It shows what is loaded at the tap: the
   history's hidden messages and the gallery's covered items then (lead, 2026-12-10, option A).
   Pages read later come covered, and the Show All row stays for them; with Hide Media on it
   stays above what shows.
4. The gallery follows the visit's one change signal (`HiddenVisitState.revision`; shown
   messages changed, covered again, the last shown one covered, Hide Again, the background, the
   chat leaving): covered items leave in that frame, and a viewer, Quick Look or share sheet open
   on one closes, as does an open item menu; a menu action chosen after its item covered does
   nothing.

5. The gallery tells the visit every item it has loaded, across its tabs, after each read, and
   nothing once Info closes (`noteGalleryItems`): an item the visit showed that is hidden again
   or gone covers again, and shown gallery items keep the chat open (Hide Again in its header).

The visit is lane hidden-rework's (docs/state-rules.md, "Who else reads the visit"): the gallery
reads `ConversationViewController.hiddenState` (`isCovered(id:isHidden:carriesMedia:)`,
`revision`) through `ChatGalleryBridge`, and never changes it. Hide Media with some
media shown (lead, 2026-12-10): the shown items are listed and the Show All row stays above them.

### 6.3 Pins and gone items

A pin whose message is unsent, deleted or cleared is dropped from the record by the device that
applies the removal (one unpin op). A pin whose message has not arrived yet (a new phone still
reading the history log) is kept and simply shows nothing until it does, as a hidden mark does.

### 6.4 Delete

Not in this lane (lead, 2026-12-10): the chat's menu offers no Delete for a delivered message, and
the gallery's mirrors it. "Delete for me in chat and gallery" is a question for the owner.

## 7. Pins: the model and how they sync

### 7.1 Item ids

`<message client id>/a<position>` for a photo, video or file (the attachment's place in its
message), `<message client id>/l<first 8 hex of SHA-256 of the address>` for a link, so an edit
that moves a link does not move its pin. The chat's server id names the chat. These are the names
the settings record already uses for hidden marks, so a pin can arrive before its message.

### 7.2 Sync: the account's settings record, no server change

A new operation in `MessagesEngine.SettingsOp`: `galleryPin(conversation, item, Bool)`. The record
gains one member, kept by older builds as unknown (they write it back unchanged):

| Member | Meaning | Merge |
|---|---|---|
| `gallery_pins` | chat server id → item ids, oldest pin first | per op: a pin appends (moving it to newest), an unpin removes; at most `FixedChoices.messagesGalleryPinsSynced` (200) across the account; past that a pin stays on this phone only (`local_only`), exactly as hidden marks do past 500 |

Writes are the record's own: pending ops, read-modify-write by revision, a conflict re-applies, the
`settings` stream event tells the other devices, every connect reads it, and Sign Out sends what is
pending. Restore on a new phone or after a reinstall comes with the first read of the record.

**Cost.** About 50 bytes a pin in the sealed JSON: 200 pins are about 10 KB of the record's 64 KiB
(api, "everything else"), beside up to 500 hidden marks (about 20 KB) and the trust entries. A
package test seals a record with 200 pins, 500 marks and 300 trust entries and checks it stays
under the limit (today an over-large record only logs "settings too large to seal"). One settings
write per pin or unpin, coalesced with any other pending op. The server stores an opaque blob and
learns only that the record changed; it never sees which chat or item.

Personal only (owner): no `pin` message kind, nothing sent to the chat's members.

## 8. Motion and haptics

| Change | Token | Notes |
|---|---|---|
| Tab change | `Motion.selection` for the segment (the system's own); the items crossfade `Motion.crossfadeDuration` | Each tab keeps its scroll place for the sheet's life; with the tabs pinned, the new tab starts at its own place under them |
| A page arriving | none | Cells appear as the list reaches them; no fade on scroll |
| A picture arriving | `Motion.suggestionFade` crossfade over the stand-in (the chat's tile) | Never during a fast scroll's first frame: cached pictures show at once |
| Pin, Unpin | `Motion.content`: the item leaves its place (`stepFadeOut`, then the gap closes) and takes its place in the pinned group | Haptic `tap` only when the pinned group is off screen (the result is not visible); none when it is |
| The viewer | ui-motion §4.1, unchanged, the tile as its source | |
| Show in Chat | The sheet's own close, then the chat's scroll-and-flash | |
| The cover's Show All | The existing ask; the items crossfade in | Reduce Motion: crossfades everywhere above |

The hold menu is the system's context menu: its lift and haptic, nothing of Plain's added.

## 9. Performance

- UIKit hot path: compositional layout, diffable data source keyed by item id, cells reused,
  `UICollectionViewDataSourcePrefetching` decodes the next screens' tiles, cancelled when they leave.
- Pictures: the chat's own tile and decoder (`ChatMediaTile`, `ChatMediaPictures`), given the
  tile's pixel size (396 px, not the bubble's) and a limit of 4 decodes at once, with queued
  decodes dropped when their tile scrolls away; ImageIO thumbnails for photos and the first frame
  by `AVAssetImageGenerator` for videos, off the main thread, in one `NSCache` sized by bytes.
  Video frames are kept in memory only: a copy on disk would outlive a deleted or unsent video.
  The tiny stand-in blur shows first, never an empty square.
- No full-thread read: pages of 40 messages; the link finder in batches of 200 off the main thread.
- A page or a read again landing (lead, 2026-12-11; AGENTS.md, the main thread is for UI only):
  the engine's rows are mapped into the interface's types off the main thread
  (`MessagesServiceModel.mapped`), and the list's plan (what the visit covers, the months, the
  finished snapshot with its reconfigured items, what left) and the visit's notes are worked out
  off the main thread from values (`ChatInfoViewController.plan`, the visit as
  `HiddenCoverRule`, the chat's own rule). The main thread tells the visit and applies the finished snapshot.
  What must show at once (the visit, a Hide, a tab change, a Pin's move) still applies on the
  main thread. A new message alone applies nothing until its read lands. The visit is told only
  the items it needs (hidden now, or known to it: `ChatGalleryNoteFilter`), so its own work on
  the main thread grows with the hidden ones, not the gallery.
- An action during a read again (a tap, a menu action, Save, Share) reads only its own item
  (`galleryItem`: its message alone, off the main thread), never waits for the read again.
- The 3,000-item fixture (a group with 2,400 photos and videos, 400 links, 200 files over 18
  months, some pinned, some hidden): measured and reported are the page query (package test, in
  memory and on disk), Info to first tiles (`messages.gallery.open`), a fling through all 3,000
  tiles on the simulator (`messages.gallery.scroll` with the hitch count XCTest gives; device
  numbers only in the final device pass), the link finder's first run, and memory at the end.
- Perf A/B only with the lead's OK.

Signposts (`Signposts+ChatGallery.swift`): `messages.gallery.open` (interval: tap to first tiles
drawn), `messages.gallery.tab` (event), `messages.gallery.page` (interval: query to applied),
`messages.gallery.decode` (interval), `messages.gallery.scroll` (interval, drag to rest),
`messages.gallery.links` (interval: the link finder's batch), `messages.gallery.pin` and
`messages.gallery.unpin` (events), `messages.gallery.openItem` (event: viewer, link, file),
`messages.gallery.showInChat` (event), `messages.gallery.showAll` (event),
`messages.gallery.gateHold` (interval: an action held while its item is read),
`messages.gallery.readAgainApply` (interval: a read again's main-thread part, under one frame).

## 10. Strings

New catalog keys (English; Spanish comes with the spanish lane): "Media", "Links", "Files",
"Pinned", "Show in Chat", "No photos or videos", "No links", "No files", and the VoiceOver labels
"Photo from %@, %@", "Video from %@, %@, %@" (sender, date, length), "Pinned" (a value). Reused:
Pin, Unpin, Save, Share, Copy Link, Open, Show All, Undo Send, "No longer available",
"Info". Month names come from the system's formatter.

## 11. Tests (failing first)

- Package (engine, in-memory and on-disk store): each tab's page order and keyset across pages; the
  plan uses its index; unsent, deleted, cleared and notices never appear; hidden marks are left out
  unless shown and the page is topped up; the link finder (text links, bare domains, a card, the
  same address twice, an edit, an unsend, a sort-key repair, a delete) and its triggers on every
  writer; pins: the op, merge with a conflicting device, the 200 cap and `local_only`, restore from
  the record, a pin before its message, unpin on unsend and delete; the record size bound.
- FeatureUI unit: the column rule; month grouping; pinned first and no repeats; what shows per
  item and when the Show All row sits above (a pure function); the menu's actions per item and
  state; a covered item is never listed, and the picture loader decodes and prefetches nothing
  for it (a counting loader in the test); one message shown lists only its items.
- UI tests (fixtures): header tap opens Info for a DM and a group; tabs switch; hold → Pin → the
  item shows first with the glyph, and still after relaunch; Show in Chat; a link opens a tab; a
  file opens Quick Look; the Hide Media cover and Show All; existing Info tests unchanged.
- Capture class `ChatGalleryCaptureTests` for the matrix: Info at its fold, each tab scrolled with
  the tabs pinned, pinned items, the hold menu, the cover, the empty tabs; rows `se`, `17`, `max`,
  `duo-outer`, `duo-inner`, `ipad-mini`, `17-ax3`, `duo-outer-ax3`, `17-dark`.

## 12. Mock sheets (iPhone 17, 402 pt; Duo inner and SE after)

```
A. Info at its first height (a group)       B. Scrolled: Media, tabs under the bar
┌────────────────────────────────────┐       ┌────────────────────────────────────┐
│ •••           Info             Done │       │ •••           Info             Done │
│               ( A )                │       │ ┌────────┬────────┬────────┐       │
│            Change Photo            │       │ │▌Media ▐│ Links  │ Files  │       │
│            Trail Crew              │       │ └────────┴────────┴────────┘       │
│            6 members               │       │ PINNED                             │
│ ┌────────────────────────────────┐ │       │ ┌──────┐┌──────┐┌──────┐┌──────┐  │
│ │ Trail Crew  (name field)       │ │       │ │    📌││    📌││      ││      │  │
│ │ Members           (a)(b)(c) +3 ›│ │       │ │      ││ ▶0:42││      ││      │  │
│ └────────────────────────────────┘ │       │ └──────┘└──────┘└──────┘└──────┘  │
│ ┌────────────────────────────────┐ │       │ DECEMBER 2026                      │
│ │ 🔕 Mute                     ›  │ │       │ ┌──────┐┌──────┐┌──────┐┌──────┐  │
│ │ 👁 Hide Media              (  ) │ │       │ │      ││      ││ ▶1:05││ ░░ ⇣ │  │
│ └────────────────────────────────┘ │       │ └──────┘└──────┘└──────┘└──────┘  │
│ ┌────────┬────────┬────────┐       │       │ ┌──────┐┌──────┐┌──────┐┌──────┐  │
│ │▌Media ▐│ Links  │ Files  │       │       │ │      ││      ││      ││ ░░ ! │  │
│ └────────┴────────┴────────┘       │       │ └──────┘└──────┘└──────┘└──────┘  │
│ PINNED                             │       │ NOVEMBER 2026                      │
│ ┌──────┐┌──────┐┌──────┐┌──────┐  │       │ ┌──────┐┌──────┐┌──────┐┌──────┐  │
│ │    📌││    📌││      ││      │  │       │ │      ││      ││      ││      │  │
│ └──────┘└──────┘└──────┘└──────┘  │       │ └──────┘└──────┘└──────┘└──────┘  │
│~~~~~~~~~~~~~ fold ~~~~~~~~~~~~~~~~~│       └────────────────────────────────────┘
└────────────────────────────────────┘
  ••• menu: Report…, Leave Group (red, last). A DM: Report…, Block, Delete Conversation.

C. Links                                     D. Files
┌────────────────────────────────────┐       ┌────────────────────────────────────┐
│ │ Media  │▌Links ▐│ Files  │       │       │ │ Media  │ Links  │▌Files ▐│       │
│──────────────────────────────────  │       │──────────────────────────────────  │
│ Pinned                             │       │ December 2026                      │
│ ┌──┐ Trail map for Saturday     📌 │       │  ▤  Lease 2027.pdf                 │
│ └──┘ alltrails.com · Dec 2         │       │     2.4 MB · PDF · Dec 3           │
│ December 2026                      │       │ ───────────────────────────────── │
│ ┌──┐ The best tacos in the city    │       │  ▤  Budget.numbers            ⇣    │
│ └──┘ nytimes.com · Dec 8           │       │     380 KB · Numbers · Dec 1       │
│ ─────────────────────────────────  │       │ November 2026                      │
│ (♪)  Song title — Artist           │       │  ▤  Tickets.pkpass                 │
│      open.spotify.com · Dec 6      │       │     No longer available            │
│ ─────────────────────────────────  │       │                                    │
│ (⌂)  robin.dev                     │       │                                    │
│      robin.dev · Dec 5             │       │                                    │
└────────────────────────────────────┘       └────────────────────────────────────┘

E. Hold on a tile (system menu)              F. Hide Media chat, before Show All
┌────────────────────────────────────┐       ┌────────────────────────────────────┐
│        ┌──────────────┐            │       │ │▌Media ▐│ Links  │ Files  │       │
│        │  (lifted     │            │       │──────────────────────────────────  │
│        │   preview)   │            │       │                                    │
│        └──────────────┘            │       │                👁̸                  │
│   ┌──────────────────────────┐     │       │                                    │
│   │ Pin                   📌 │     │       │            [ Show All ]            │
│   │ Show in Chat          💬 │     │       │                                    │
│   │──────────────────────────│     │       │  (same in Links and Files; no      │
│   │ Save                  ⇣  │     │       │   tiles, no count, no empty line)  │
│   │ Share                 ⇪  │     │       │                                    │
│   │──────────────────────────│     │       └────────────────────────────────────┘
│   │ Undo Send (red, ≤2 min)  │     │
│   └──────────────────────────┘     │       G. Empty tab
└────────────────────────────────────┘       ┌────────────────────────────────────┐
                                             │ │ Media  │▌Links ▐│ Files  │       │
H. Duo inner, form sheet ~580 pt: 5 columns  │                                    │
┌──────────────────────────────────────────┐ │                 🔗                 │
│ │ Media  │ Links  │ Files  │             │ │             No links               │
│ ┌────┐┌────┐┌────┐┌────┐┌────┐           │ └────────────────────────────────────┘
│ └────┘└────┘└────┘└────┘└────┘           │
└──────────────────────────────────────────┘ I. SE 375 pt: 3 columns of 124 pt
```

## 13. Build order after the lead's OK

1. Engine: migration, link finder, pages, pins op and mirror, package tests (failing first).
2. Model and fixtures: the protocol additions, the 3,000-item fixture.
3. Info as UIKit (§3.1) with today's rows, recaptured against today's captures before any gallery
   cell lands.
4. Gallery cells, tabs, paging, pictures, the menu, the viewer feed, Show in Chat, hidden rules.
5. UI tests, capture class, `matrix.sh --quick` rows plus `duo-inner` and the AX rows; read sheets.
6. Codex correctness and independent rounds on the final head; the report with counts and numbers.
