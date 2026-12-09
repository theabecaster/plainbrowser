# Add Friends: redesign (2026-12-07)

Status: approved by the owner on 2026-12-07 and built on branch `add-friends-ux` (phase 2), with
his three choices: Add stays in place; "Username" on screen; the Passport's picture trailing in
the Messages header. Decisions: `docs/decisions.md`, "Add Friends".

The owner, after testing the TestFlight build on 2026-12-07: "the adding friends is a bit
cumbersome right now. needs to be reviewed properly and designed more user friendly and intuitive
to the user. that whole adding friends part is a bit confusing." He also wants People Nearby "more
present in the passport or add screens" and seamless.

- Before: captures of today's flows, `docs/research/img/add-friends-redesign/before-*.jpg` and
  `before-4-web-handle.png` (iPhone 17, light).
- After: mockups, `docs/research/add-friends-mockups.html` (open in a browser; light and dark),
  rendered to `docs/research/img/add-friends-redesign/after-mockups.jpg`.

## Bottom line

**One screen, Add Friends, holds every way to add someone, and it opens the same way from
everywhere.** Search a username at the top; friend requests, with Accept, right under it; people
nearby live below that; show and scan codes one tap away; the people you asked at the bottom.
Adding is one tap on the row, and the row answers in place ("Requested", then Message). Five
Passport rows, two sheets (Add a Friend and the found card) and the Requests screen fold into it.

The security model stays as it is and stays out of sight: a scan still verifies, quietly; key
changes stay in the conversation ("hold only verified friends").

## 1. Today: every way to add someone

Captured on iPhone 17, light, from `messages` at dfdc9539 with the Passport's scripted scenes and
Messages' made-up data (`PlainUITests/Features/Messages/AddFriendsCaptureTests`). Contact sheets:
`img/add-friends-redesign/before-1-passport-add.jpg`, `before-2-code-scan-requests.jpg`,
`before-3-nearby-entry.jpg`, `before-4-web-handle.png`. The simulator has no camera, so Scan a Code
is hidden on the Passport and Add a Friend in these captures (the scanner was captured with a fixture
string).

### 1.1 The paths

| Way | Taps from the Messages list | Screens |
|---|---|---|
| Username | Passport glyph → Add a Friend → type → → (arrow) → Add | Passport sheet, Add a Friend (pushed), found card (a second sheet), then the conversation |
| From an empty list | Add a Friend → type → → → Add | The Passport sheet opens over Messages at Add a Friend, then as above |
| From New Message | Compose → Add a Friend → … | The picker closes, the Passport opens at Add a Friend |
| Share My Link | Passport glyph → Share My Link (or Add a Friend → Share My Link) | Share sheet. Two places, two rows next to "Invite a Friend", which shares a different link |
| Show my code | Passport glyph → tap the card (nothing says it flips) or Add a Friend → My Code | The card's back: a code with no words |
| Scan | Passport → Scan a Code, or Add a Friend → Scan a Code | Scanner, then the found card |
| People Nearby | Passport glyph → scroll → People Nearby (drop-down) → Continue → iOS prompt → wait | A drop-down between Requests and Blocked; both people must have it open at once |
| Someone scanned you | Only while the code is on screen: "@leo scanned your code." Not Now / Add | In place under the code |
| A link, no Plain | `/@abe`: "@abe", Get Plain, "Then come back here and tap Open in Plain.", Open in Plain | Install, come back to Safari, Open in Plain, sign up, found card |
| Requests (incoming) | "2 Requests" row → Requests (inside the Passport) → Accept | Requests never show in the list as conversations; there is no in-chat Accept (replying would accept, but the conversation can't be opened) |
| Sent requests | Nowhere as a list; the conversation's messages say "Waiting for them to accept" | — |
| Group → Add People | Friends only; no way to add someone new | Dead end |
| Site Comments | The comment menu: Reply, Like, Copy Text, Send in Messages, Report, Block | Dead end: no Add, no Message |

### 1.2 What confuses

Ranked by how much it gets in a first-time person's way.

1. **Adding lives inside the account screen.** The Messages list has no add control once it has a
   conversation; the way is the Passport glyph, where Add a Friend is one row among Name, Share My
   Link, Requests, People Nearby, Blocked, Read Receipts, Notifications, Sign Out and Delete
   Account (`before-1`, 01). The empty list's button and New Message's row both throw the person
   into that same Passport sheet.
2. **Four screens deep for the most common way.** Passport → Add a Friend → type, then the arrow
   beside the field → a second sheet stacked on the first, titled "Add a
   Friend" again, with a big blank card that shows only "@ben" (no name, no picture, even when Ben
   has a name) → Add → the person is dropped into a conversation with the keyboard up (05, 06).
3. **The same things in several places, under different names.** Share My Link on the Passport and
   in Add a Friend; Scan a Code on the Passport and as a tile; My Code as a tile and as a tap on
   the card; Requests on the Passport and as a list row. "Share My Link" and "Invite a Friend" sit
   side by side and share different links for the same purpose.
4. **People Nearby is buried and fragile.** A collapsed drop-down below Requests, off screen on
   open (02). It needs its own tap, an explanation, Continue, iOS's prompt, and the other person
   doing the same at the same moment ("They need People Nearby open too."). It is not on Add a
   Friend at all. The owner saw it sit on "Looking…".
5. **Requests are hidden and one-way.** Incoming requests never appear in the list; a "2 Requests"
   row opens a screen inside the Passport (18). Delete is as loud as Accept (two equal filled
   buttons). Nothing shows what you sent: after Add, the only trace is "Waiting for them to accept"
   under your own message.
6. **The found card speaks the security model.** "Identity Changed" as a title on someone you are
   adding; "This code doesn't match @eve." and "@newbie can't get messages yet." with no next step
   and only Done (12 to 14); a blue seal no one explains (11). A search that finds no one still
   draws "@nobody" big on a card, as if found, with a small "No one has that handle." (07).
7. **Words a non-technical person stops at:** "handle", "Passport", "My Code" vs "Share My Link"
   vs "Invite a Friend", "Requests", "Identity Changed", "doesn't match", "Local Network", "Not
   Now" next to "Add" when someone scanned you (is Add a new request or an answer?).
8. **Dead ends:** a group's Add People can't add anyone new; a name in Site Comments can't be added
   or messaged; a mismatch or not-ready card has nothing to do next.
9. **The code has no words.** My Code shows a code and the Plain mark, nothing on what to do with
   it, and no Scan or Share beside it, so two people swapping need to go back and forth (15).
10. **The link page for someone without Plain** says only "@abe", then an install instruction
    before the button that someone with Plain needs (`before-4`).

What works and stays: the card and its flip, the scanner itself, "scanned your code" arriving in
place, one-line failure messages, the camera and Local Network asked only at the tap, and the
quiet verification underneath.


## 2. How the best apps do it

| App | How people add someone | What Plain takes | What Plain leaves |
|---|---|---|---|
| iMessage, Contacts | No add step: a number or email is the address. NameDrop: hold two iPhones together and each chooses Share or Receive Only | Adding should feel like nothing happened: no ceremony, no second screen | NameDrop's gesture is Apple's only (no public API) |
| WhatsApp | The phone book. In person: one QR screen with two tabs, My Code and Scan Code | Showing and scanning live together, one tap apart | Contact upload (Plain never asks for contacts) |
| Signal | Username search from New Chat; Profile > QR Code or Link (the same thing twice); a message request opens as the conversation with Accept, Delete, Block under it | One link that is also the QR; requests shown where the message is | Numeric username suffixes |
| Telegram | Username search in the main search. People Nearby removed in September 2024 over bots and scammers | Nearby only for people who are both on the screen right now, never a public radar | A standing "nearby" list |
| Snapchat | **Add Friends**: search at the top, **Added Me** with Accept, Quick Add suggestions, a Snapcode scan button in the header; your Snapcode on your profile | The whole shape: one screen, search first, incoming requests in place, the scan control at the field | Quick Add suggestions (Plain has no contact graph to suggest from, by design) |
| Instagram | Profile > QR code (show and scan in one screen); Follow on a private account turns into **Requested** | The word "Requested" for a sent request | — |
| BeReal | One Friends screen: search at the top, Suggestions, Friends, Requests; a big "Invite friends" link card | The link is the invite | Tabs (one list is simpler at Plain's scale) |
| Discord | Add Friend: a username field and Send Friend Request; a Pending list with incoming and outgoing | Sent requests visible, so "did it work?" has an answer | The separate Pending tab |

The pattern the best ones share: **one place, search first, requests in that place, show and scan
together, and every action answered in the row it was taken from.**

Sources: [Signal usernames](https://signal.org/blog/phone-number-privacy-usernames/),
[Signal support](https://support.signal.org/hc/en-us/articles/6712070553754),
[Telegram People Nearby removal](https://bugs.telegram.org/c/43188/138),
[Snapchat Quick Add and Added Me](https://www.alphr.com/quick-add-snapchat/),
[Snapcodes](https://newsroom.snap.com/snapcodes).


## 3. The proposal: Add Friends

### 3.1 One screen

A paper sheet titled **Add Friends** with Done (SwiftUI: a low-frequency screen). Top to bottom,
each part shows only when it has something:

| Part | Shows | Why it is here |
|---|---|---|
| **Search field** | `@` and "Username"; clear once typed | The most common way, first |
| **Result** | Under the field while typing: one row, the person's picture, name and @handle, with **Add** (or **Message** for a friend, **Requested** for someone already asked). Not found: "No account found for @benn." with **Share My Link** (it also gets them Plain) | No second sheet; the answer is where the question was |
| **Friend Requests** | Incoming requests: picture, name, @handle and their one message (two lines; a tap shows it whole, nothing is marked read), **Accept**, and a visible ••• menu with Delete, Report…, Block. Group invites read "Sam invited you to Climbing Saturdays" with **Join**. Three at most, then **Show All (7)** | Requests are adding, from the other side. The Messages list row opens this screen here. Safety stays one tap away (Codex 2) |
| **Nearby** | Live: people who have Add Friends open near you, each with **Add**; a pulse beside the header while looking; the header's ••• has **Turn Off** | The owner's ask: present and seamless. It starts by itself once turned on |
| **In person** | Two captioned tiles, **Show My Code** (`qrcode`) and **Scan Code** (`qrcode.viewfinder`, left out without a back camera), then **Share My Link** as a row. Always shown | Showing and scanning are one tap each and sit together (WhatsApp); the link is the invite |
| **Requested** | People you asked who have not accepted: "@ben · 2 days ago", a tap opens the conversation | "Did it work?" has an answer. Discord's Pending, Instagram's word |

Order rule: what needs an answer from you (Friend Requests) comes right after the field; what you might
do (Nearby, your code) next; what waits on others (Requested) last.

### 3.2 Adding is one tap, answered in place

- **Add** on any row (result, Nearby, a scan, a link) sends the request. The button turns into a
  spinner only if the wait passes 1 s (`FixedChoices.slowLineDelay`), then the row's line becomes
  "@ben · Requested" and the button becomes **Message**, no check mark (crossfade `Motion.quick`,
  `success` haptic only after a wait). The row stays where it is until the screen closes; next time
  the person shows under Requested.
- **No jump into the conversation.** Today Add opens the conversation with the keyboard up, which
  leaves the screen and its other people (Nearby with three friends around). Message is one tap
  away instead. *Owner choice* (section 6): keep the jump for search and links only.
- **Accept** on a request turns the row's line into "@mara.k · Friends" with **Message**. The row
  stays until the screen closes (no timed removal: it would race a tap and move VoiceOver focus).
  Today Accept opens the conversation; same change, same reason.
- A failed Add: the row says "Couldn't add @ben." with **Try Again** in the button's place.

### 3.3 Nearby, present and seamless

- **Where:** a section of Add Friends, not a drop-down at the bottom of the Passport. Mutual
  presence becomes natural: two people adding each other both have Add Friends open.
- **First time:** one row, "See people nearby", under it "You see each other while you both have
  Add Friends open.", and **Turn On**. Turn On asks iOS for Local Network (Plain's purpose string
  names it). No separate explanation step: the row is the explanation, and it says the visibility
  goes both ways (Codex 1).
- **After that:** it starts every time Add Friends is the screen on top, and stops when it closes,
  when a sheet covers it (My Code keeps it: showing a code is an in-person moment), when Plain goes
  to the background or the screen turns off (nearby.md "When it runs"). **Turn Off** in the
  section's ••• menu puts the first-time row back. While it runs, the line under the header says
  "Visible to people nearby with Add Friends open." in secondary ink: the state, never a nag.
- **Stable rows:** people keep their arrival order; a newcomer joins at the end, never above a row
  under a finger. A person who also sent you a request shows once, in Friend Requests. A person
  gone for 30 s fades out unless their row was just tapped. Many arrivals at once are announced as
  one line ("3 people nearby.").
- **No proximity claim:** the transport reaches the same Wi-Fi as well as the room, so rows show
  the @username always and the copy never says "next to you".
- **Looking, nobody yet:** the pulse and "Looking…", with "Ask them to open Add Friends." under it
  after 5 s.
- **Someone arrives:** their row slides in (`Motion.reflow`), a `selection` haptic once per
  arrival while the screen is on top, VoiceOver "Leo is nearby.".
- **They add you while you both look (live accept):** their row becomes "Leo sent you a request" with
  **Accept** in the same place, no trip to the requests part. This needs nearby-v2's live accept.
- **Off states**, one line each, in place of the people: "Local Network is off for Plain." with
  Open Settings; "Turn on Wi-Fi to find people nearby."; offline says nothing extra (the field's
  own line covers it).
- **API needed from `nearby-v2`:** a live list (`people` with stable ids), a permission state
  (`notAsked`, `allowed`, `denied`, `wifiOff`, `unsupported`), start and stop tied to visibility,
  and a stream of "this nearby person added you" to turn a row into Accept. The UI never touches
  the transport.

### 3.4 In person: show and scan

- **Show:** the Show My Code tile opens **My Code**: the Passport card's back, large, the line "Let a
  friend scan this with Plain or their Camera.", and under it **Scan Their Code** and **Share My
  Link**. When someone scans it, "Leo scanned your code" rises under the card with **Accept** (their
  scan sent you a request) or **Message** (already friends), and ✕. Today's "Not Now" / "Add" pair
  read as if Add started something new.
- **Scan:** the Scan Code tile, or Scan Their Code on My Code. The scanner is today's. A good scan closes
  the scanner and shows the **person card**: picture, name in New York, @handle, and one button.
- **The person card** replaces the found card for scans and links: its title is empty (no "Add a
  Friend" heading over an Add button), no seal, no "Checking…" unless the check passes 1 s.
  Verification happens underneath as today (a scan pins `verified`). States in plain words:

| Today | Proposed |
|---|---|
| "This code doesn't match @ben." | "This code doesn't match @ben." with **Scan Again**. Never Add: a failed match never falls back to an unverified add (Codex 4) |
| "This code no longer works." | same |
| "@newbie can't get messages yet." | same, with **Try Again** |
| "Identity Changed" title, "Mia's identity changed.", Accept | Not on the person card: Message, and the conversation shows its key notice (key changes belong to the conversation, "hold only verified friends") |
| "You blocked @max." with Unblock | same |

### 3.5 Where it opens from

| Place | Today | Proposed |
|---|---|---|
| Messages list header | Compose and the Passport glyph | Compose and **Add Friends** (`person.badge.plus`), always. The Passport becomes your own small picture at the trailing side, before Done |
| Messages list, empty | "Add a Friend" button opens the Passport sheet over Messages at Add a Friend | "Add Friends" opens Add Friends directly |
| Messages list, requests row | "2 Requests" opens the Passport's Requests | "2 friend requests" opens Add Friends (Friend Requests on top) |
| New Message | "Add a Friend" row closes the picker and opens the Passport at Add a Friend | **Add Friends** row, same screen, over the picker (closing it returns to the picker). Typing a username in "To" that is not a friend offers "Add @ben" as the last row |
| Group > Add People | Friends only, no way on | An **Add Friends** row at the top. Closing Add Friends returns to Add People with the picks kept; people just asked show with "Requested" and can be picked (they get the group invite as a request, api §8). Engine check: today the picker lists accepted friends only |
| Passport | Scan a Code, Share My Link, Add a Friend, Requests, People Nearby (five rows, plus the card's flip) | **Add Friends** (value: the request count). The card still flips to its code |
| Site Comments | A @handle with Report, Block, Copy: a dead end | **Add @leo** (or **Message @leo** for a friend) in the comment's menu, opening Add Friends with Leo's row found |
| A link (`/@ben`, the system camera, AirDrop) | The found card | The person card; signed out: sign-up, then the person card (today's pending intent) |

### 3.6 Someone without Plain

The `/@abe` page today: "@abe", Get Plain, "Then come back here and tap Open in Plain.", Open in
Plain (`img/add-friends-redesign/before-4-web-handle.png`). It never says why the page is there, and someone who already
has Plain reads an install instruction first. Proposed (server copy only, `web.go`):

- "Message @abe on Plain." (no name: the server never has one in the clear; and a forwarded link
  is not "@abe wants to message you", Codex 16).
- **Get Plain**, then **Open in Plain** as the quieter button; one line under them: "Have Plain? Open it.
  New here? Get it, then come back to this page."
- After install, the person opens the page again (Safari keeps it), taps Open in Plain, signs up,
  and lands on the person card. (A deferred link that survives install needs App Store deferred
  deep linking, which iOS does not offer; accepted limit.)

### 3.7 Words

| Today | Proposed | Why |
|---|---|---|
| Add a Friend (sheet, row, button, found card title) | **Add Friends** (one name for one place) | One concept, one name |
| Scan a Code | **Scan Code** (the In person tile; **Scan Their Code** on My Code) | One place, beside Show |
| My Code / the card's back | **My Code** (Show) | Kept |
| Share My Link, Invite a Friend (two rows) | **Share My Link** | The link's page already offers Get Plain: the two did the same thing |
| Requests, "2 Requests" | **Friend Requests**, "2 friend requests" | The word everyone knows; "Added you" read as access already given (Codex 5) |
| People Nearby (a drop-down) | **Nearby** (a section) | Fewer words; it is a part of Add Friends |
| "Find each other over Wi-Fi while you both have People Nearby open." + Continue | "See people nearby" / "You see each other while you both have Add Friends open." + **Turn On** | Says it goes both ways; the how (Wi-Fi) is iOS's prompt's job |
| handle (placeholder), Handle | **Username** | The word people know (Snapchat, Instagram, Signal, Discord). The card and @ stay |
| "@ana scanned your code." + Add / Not Now | "Ana scanned your code" + **Accept** (✕ to dismiss) | Accept says it answers their request |
| Add → conversation, "Waiting for them to accept" | Add → "Requested" + Message | State shown in place |

Kept from the owner's rules: no tips, no badges outside Messages, no prompts at launch, every
permission at the tap that needs it.

### 3.8 Empty states, permissions, errors

| State | Shows |
|---|---|
| First run (no requests, Nearby not turned on) | Field, Nearby's Turn On row, In person (Show My Code, Scan Code, Share My Link). Nothing else |
| No one found | "No account found for @benn." + Share My Link |
| Typed something that can't be a username | The rule it breaks, one line under the field (today's `HandleProblem` lines) |
| Offline | "You're offline." under the field when a lookup can't go; Nearby's line; rows keep their last state |
| Too many lookups (60 an hour, api §4) | "Too many searches. Try again at 3:40." (the time from the server's Retry-After) |
| Add, Accept or Delete failed | One line in the row ("Couldn't add @ben.") and the button back as Try Again |
| Their account is gone | "@ben's account no longer exists." No button |
| Nearby unsupported (no Wi-Fi radio, an iPhone app on a Mac) | The Nearby section is left out |
| Camera off | Today's toast with Settings |
| Local Network off | "Local Network is off for Plain." + Open Settings, in Nearby's place |
| Setting up this phone (no keys yet) | Add Friends shows the setup line ("Getting your messages ready") over the field, everything else disabled, as the Passport does today |
| Signed out | Add Friends opens the Passport's sign-up first, then itself with the intended person (pending intent). Cancel returns to where the person came from |
| Setup failed | The setup line with Try Again, as the Passport shows it today; Done always works |

### 3.9 Search and its limit

Search stays exact-match on the username (no directory of people: privacy). Return always looks up.
Without Return, the result appears after typing pauses for 1 s on a valid username of 3 or more
characters, at most 10 automatic lookups per screen (then Return only). Answers are cached for the
screen's life. The moment the text changes, the shown result goes (no stale Add); a result is
only ever for the exact text in the field. Checking shows nothing for 1 s, then "Checking…" in
the row; a timeout says "Messages can't be reached right now." with Try Again. Your own username
shows your row with Show My Code. The server's limit stays (abuse protection).

### 3.10 Motion and haptics (existing vocabulary only)

| Change | Motion | Haptic |
|---|---|---|
| Result row appears / changes | `Motion.quick` crossfade, row height `Motion.reflow` | none |
| Add → Requested + Message | crossfade `Motion.quick` | `success` only if the server wait passed 120 ms |
| Accept → Friends, then leaves | crossfade, then `Motion.reflow` | `success` as above |
| Nearby person arrives / leaves | `Motion.reflow` slide and fade | `selection` on arrival |
| "Ana scanned your code" | today's row motion | none |
| Reduce Motion | crossfades only | same |

## 4. What changes in code (when approved)

- New `FeatureUI/AddFriends/` (SwiftUI): `AddFriendsView`, `AddFriendsModel` (@Observable:
  search, requests, nearby, outgoing), `PersonCard` (replaces `FoundCardView`).
- Reused as they are: `PassportFoundModel`'s check and act (renamed states), the scanner, My Code,
  `PassportHomeModel`'s request accept and delete, `NearbySession` through nearby-v2's API,
  `PassportShareAnchor`.
- Removed: `AddFriendView`, `RequestsView` (folded in), the Passport's five rows, `NearbySection`
  in the Passport.
- Entry points: `ConversationListViewController` header and requests row, `PeoplePickerView` (Add
  Friends row in Add People; "Add @ben" in New Message), `SiteCommentRow` menu, `PassportRoute`
  (`addFriends`, `addFriends(found:)`).
- Server: `web.go` copy and both buttons visible on `/@handle`.
- Tests: unit tests for the model (order, states, cache, debounce, lookup budget), the capture
  test `AddFriendsCaptureTests` (already on this branch) rewritten for the new screen, matrix
  `--quick` keyboard up plus `se-ax3`, dark, Duo inner and iPad rows, and a VoiceOver pass.

## 5. Out of scope

The Nearby transport and server (nearby-v2), launch and the intro (intro-first-launch), the key
change rows, the protocol and the API.

## 6. Owner choices

1. **After Add: stay or jump?** Proposed: stay, the row says Requested with Message. Alternative:
   jump into the conversation for search and links (today), stay for Nearby.
2. **"Username" or "handle"?** Proposed: Username in every string; the @ shape stays.
3. **Passport glyph in the Messages header** moves to your picture at the trailing side, so the
   new Add Friends glyph can sit beside compose. Alternative: keep the Passport where it is and put
   Add Friends trailing.


## 7. Review history

**Codex design round 1 (2026-12-07)**, on this doc, the mockups and the before sheets. 4 blocking,
12 should, 1 nit. All taken into the design above:

| # | Finding | Done |
|---|---|---|
| 1 | Nearby made you visible during unrelated tasks after one opt-in | Runs only while Add Friends is on top; the first-time row says visibility goes both ways; a quiet "Visible to people nearby" line while on; Turn Off in its ••• (3.3) |
| 2 | Report and Block hidden behind a long press; truncated request text | Visible ••• with Delete, Report, Block; the message wraps and opens whole (3.1) |
| 3 | Automatic search could spend the 60-an-hour limit | Return always; automatic only after 1 s, 3+ characters, 10 per screen; the retry time from the server (3.9, 3.8) |
| 4 | A silent-verification failure must never fall back to an unverified Add | Mismatch keeps no Add, offers Scan Again (3.4) |
| 5 | "Added you" read as access granted | "Friend Requests"; group invites "invited you" with Join; no check mark on Message |
| 6 | Timed removal after Accept races taps and VoiceOver | Rows stay until the screen closes (3.2) |
| 7 | Many requests bury the rest | Three, then Show All; Share My Link always shown |
| 8 | Live rows move under a finger | Arrival order, newcomers at the end, one row per person, batched announcements (3.3) |
| 9 | "Nearby" over-claims distance | Usernames always shown; no "next to you" copy (3.3) |
| 10 | Search transitions undefined | Stale result removed on edit; checking, timeout, self (3.9) |
| 11 | Errors that promise what Plain doesn't know | "No account found for @benn."; Try Again instead of a time (3.4, 3.8) |
| 12 | Recovery states missing | Failed Add/Accept/Delete, gone account, setup failure, signed-out cancel (3.8) |
| 13 | Group and compose return paths | Return to the picker with picks kept; requested people pickable (3.5; engine check) |
| 14 | Scan hidden once typing | Scan Code is a tile beside Show My Code, always shown (3.1) |
| 15 | Accessible and adaptive frames | Gate for implementation: matrix `--quick` keyboard up, se-ax3, dark, Duo inner and iPad (section 4) |
| 16 | The link page claimed intent | "Message @abe on Plain." (3.6) |
| 17 | Mockups dropped existing items | Delete Account and the comment menu's items back in the mockups |

Build, Codex code round 2 (2026-12-07): two blocking and four should findings, all fixed.
"Requested" now comes from the server's member state after a fresh DM, so a group co-member's DM
is right too. An accept that lands while the DM is being made wins. An Add always checks again
first, because the engine keeps one check at a time. A closing screen releases People Nearby. A
scanned Accept whose check failed says so. The retry of a failed `met` is not built: since the
server makes the DM a request when it is created, a missing `met` only loses the request's empty
message, and the request itself is never lost.

The DM race (lead, 2026-12-07) is fixed in the server: `POST …/commits` for a new DM puts the
other member in `request` unless it accepted the creator. `TrustDeliveryTests.aDMReadBeforeItsFirstMessageIsARequest`
holds the Add's message back, so Ben's online phone reads the bare DM first. It must list a
request, never a friend, until he accepts.

Build, Codex design round on the built captures (2026-12-07): 2 blocking, 6 should and 2 nit findings.
Fixed:
- Group invites wrap to three lines (SE).
- Someone listed under Nearby is not listed again under Requested.
- The field's prompt uses secondary ink.
- "Your link also gets them Plain." is gone.
- "Have a friend scan this…".
- The Local Network line names Settings.

Kept, with reasons:
- A scanned card's Accept on a changed identity: scanning in person is the check (§3.4); a link never accepts.
- A nearby person who adds you moves to Friend Requests: one row per person (§3.3).
- Row order across captures: each capture is a separate scripted run, and rows keep arrival order within a session.
- The setup copy: it is the Passport's shared line, so it is outside this lane.
