# Comment mentions: design

Lane `comment-mentions`, 2026-12-09 night. Design only: nothing here is built yet. Owner, 2026-12-09
night: "I should also be able to tag my friends in site comments and they get a notification from
it that when tapped it opens the site comments for that page and opens a new tab."

**Bottom line.** In the Site Comments field, `@` offers your friends in the same strip group
mentions use; a pick puts their **username** in as one unit (`@robin`). The comment is posted as
it is today: its public text says `@robin`, plain, for every reader, and the server stores no
mention. Once the server has the comment, your phone sends Robin a Site Comments card in your
end-to-end encrypted chat with her, carrying the comment and the page you were on (shown to you
above the field before Post, one tap to leave it out; then the site's home). Her notification reads
"Mentioned you on nytimes.com" with the comment's words; a tap opens a new tab on that page with
Site Comments open at the comment, her username washed in the accent. The server stores no new
data and can read no new fact; it can only infer, from the public `@robin` and the timing of a DM
it already knew existed, that this comment mentioned that friend. No server migration, no new
route, no new push kind, no new service.

## 0. What exists (origin/dev, 2026-12-09)

- **Site Comments** (`docs/research/site-comments.md`): one public thread per host key
  (`CommentHost`), reads without an account, posts with the Messages account, comments show
  `@handle`. No mentions, no notifications of any kind. The composer is a SwiftUI `TextField`
  (`SiteCommentsComposer`); a post's work belongs to the sheet's model and ends with the sheet.
- **A comment card** (site-comments §9): an ordinary protocol `card` body, `url`
  `https://plainbrowser.com/c#<host>/<id>`, `title` the host, `author` the handle, `caption` the
  text. The recipient's recognizer draws it as a Site Comments card; a tap runs
  `openSiteComments(host:comment:)`: a child tab on `https://<host>/` and the sheet at the comment
  (`one`, no account), "This comment is no longer here." when it is gone, the thread's off state
  when off. Its notification row today reads "Sent a link" (`NotificationPlan.bodyText`).
- **Group mentions** (`docs/research/group-mentions-design.md`, on dev today): `@` opens
  `ComposerMentionList` (the strip) above the chat field, `MentionSuggestions` filters, a pick is
  a `.plainMention` token in the field's text storage (one unit, Backspace removes it whole,
  the caret never rests inside), semibold accent; the wash for "you"
  (`FixedChoices.messagesMentionWash*`); signposts `messages.mention.*`.
- **Friends** (`MessagesEngine+Read`): the peers of this account's **active DMs** (not a pending
  request either way, not a group-only acquaintance), minus the accounts this account blocked.
  Every friend therefore has a DM, so an end-to-end encrypted channel to every mentionable person
  already exists. A phone cannot know who blocked it; the server stops content both ways.
- **DM pushes** (`server/internal/devices/push.go` `pushKind`): a muted DM pushes nothing, `ping`
  included; in a DM no mention keeps `ping` on the recipient (protocol §8).
- **Handles are public:** every comment shows its author's `@handle`; Add Friends finds anyone by
  username. A profile **name** is never sent to the server in the clear (protocol §9 `profile`).
- **Read marking** is positional: `markRead` advances the chat to its last `seq` and clears its
  whole unread count (`MessagesEngine+Actions`).

## 1. Who can be mentioned, and what the public sees

**Who: your friends only** (owner's words). The strip offers the peers of your active DMs: never
you, never someone you blocked, never a pending request in either direction, never a group-only
member. Someone who blocked you may be offered (the phone cannot know); the server drops the card
(section 4). No friends, or signed out: `@` opens nothing and the field behaves as today.

**What the public sees: the username as plain text.** Three options; for each, what other readers
and the server learn:

| Option | Readers see | Readers learn | Server learns |
|---|---|---|---|
| **A. `@robin`, plain text for everyone; a live mention only on Robin's phone (recommended)** | `@robin` in the comment's words, unstyled, no tap | That the author addressed `@robin`: a plausible association, as any `@name` in a public post. Not proof of friendship (anyone can type `@robin` today, and nothing marks which were mentions) | The public text, as today; plus an ordinary DM envelope from the author to Robin moments later (section 2), from which it can infer the mention |
| B. The friend's **name** everyone can read ("Robin García") | The name | The friend's chosen name, which today only their friends see | A name it has never seen in the clear (profile names travel only end-to-end encrypted): **a new leak.** Rejected |
| C. Nothing visible: the mention rides only in the private card | The author's words only | Nothing | Only the DM envelope's timing |

Why A: tagging is the owner's ask, and C is today's Send in Messages under another name. A
publishes only what is public already (a username), in words the author sees before Post. It
keeps what would prove a relation (the account link, the friendship) out of the public text and
off the server's records. A **live** mention for every reader (styled, tappable) is refused: only
friends can be mentioned, so a live mark would publish the friendship; and a tap on a stranger's
`@robin` would need a lookup by handle that tells the server who reads what.

On Robin's phone, and only when she arrives from her card or its notification, her own `@handle`
in that comment is drawn as group mentions draw a mention of you: semibold accent with the wash.
Everyone else, the author included, sees that comment as plain text (see "not built yet").

**The words a pick inserts:** `@` + the friend's username, then a space. The strip shows each
friend's name with the username under it, to find them; that list is on the author's phone only.

### 1.1 One rule for who gets a card

The **recipients** of a comment are computed by one pure function from the final text the server
stored, never from the field's attributes:

1. Find every `@handle` the text spells by protocol §8's `@handle` rule (preceded by the start or a
   character outside `[a-z0-9._]`, followed by the end or a character outside `[a-z0-9_]`, ASCII
   case-insensitive; a trailing `.` ends it; never inside a link the comments' own parser finds,
   `CommentLinks`: `http`, `https` and `www.` addresses; a bare `youtube.com/@robin` is not a link
   to that parser and is accepted as a limit).
2. Keep those that are the **current** handle of an eligible friend (section 1: active DM, not
   blocked by you, not yourself) at the moment of sending.
3. Distinct people, in order of first appearance; drop anyone already at the 24-hour limit
   (section 4); keep the first 5.

Picked tokens and typed `@handle`s are therefore the same thing: a token only helps write the
handle right. **The field shows exactly that set:** after every change (outside marked text) the
field restyles from the same function run on its current text (step 1 to 3, with today's
friends and counts): an `@handle` drawn as a mention gets a card; one drawn as plain text does
not (a sixth friend, a friend at the limit, a non-friend, an edited token that no longer spells a
friend's handle, a token edited into another friend's handle, which is styled and gets a card). A
rename between the pick and the send: the old handle no longer matches, so no card, and the field
showed it plain once the friends list changed. Tokens keep only their editing behavior (one unit,
Backspace removes it whole, the caret never rests inside).

**The one exception to "what you see is who is told":** the set shown at Post is frozen (2.2); a
person in it can still be dropped before the card goes, for safety only (blocked or no longer a
friend in the seconds the post takes, or their handle no longer in the server's text). Nobody
outside the frozen set is ever told.

## 2. How the friend is notified

| Option | How | Server learns | Cost |
|---|---|---|---|
| **N1. A card in your end-to-end encrypted DM (recommended)** | Once the comment exists on the server, the author's phone sends each recipient one Site Comments card in their DM, `notify` `normal` | An ordinary DM envelope from A to B: size bucket, time, and copies to A's own devices. No new stored data and no new readable fact. By inference (the public `@robin`, the timing, and the A-B DM it already knows) it can guess which comment mentioned whom; this is new correlation, said plainly in section 7. It cannot read the page or the card, unless one of the two later reports that chat, which sends the reported messages, card included, as every report does | None on the server: existing outbox, bundle, queue, push, NSE and card. On the phone: one local table (section 2.2) |
| N2. A server mention record and push | The post names mentioned accounts; the server stores `(comment, account)`, pushes a new kind | A durable, explicit record that A mentioned B on host H, readable by the server and by anyone with the database; a push kind that says "comment mention" | Migration 0045 (provisional; the lead renumbers at merge), a route change, a push kind, mute rules duplicated, cleanup on delete, ban, expiry and Delete Account. Rejected |

**Why N1:** the server learns least; it costs nothing new on the server; and old builds already
understand the card (a Site Comments card whose tap opens the thread).

### 2.1 The body

The existing comment card, plus one optional member old builds ignore (protocol §9: unknown
members are ignored):

```json
{"t": "card",
 "url": "https://plainbrowser.com/c#nytimes.com/<comment id>",
 "title": "nytimes.com", "author": "ana", "caption": "<the comment's text as the server stored it>",
 "mention": {"page": "https://www.nytimes.com/2026/12/09/tech/x.html"}}
```

- `mention` (object, optional): its presence says "this card tells you that you were mentioned".
- `page` (optional string): **the page, only as the author saw and kept it.** No address can be
  proven safe to share by rules alone (a path or a page's own canonical tag can hold a secret), so
  the author sees it **whole** before Post: while the draft holds at least one mention, a capsule
  above the field, in the reply capsule's style, shows the exact address that will be sent (scheme
  left out, everything else as sent, `www.` and the query included, wrapping to at most 3 lines in footnote) with
  `xmark` to leave it out. An address too long to show whole in 3 lines at the current width and
  text size is never sent (no capsule; the friend gets the site's home): nothing leaves unseen.
  Kept: `page` is the tab's address as Send in Plain would send it
  (`LinkTracking.cleaned(_, for: .sharing)`, no fragment, no user name or password), **`https`
  only** (an `http` page would load in cleartext with the friend's cookies), at most 2,048 bytes,
  and its `CommentHost.key` equal to the comment's host (the key already refuses non-default
  ports and keeps every subdomain but `www.` its own host: `cooking.nytimes.com` never passes for
  `nytimes.com`); with Reader open, the article's address. The capsule's string is the `page`:
  it is fixed when the capsule first shows and re-fixed only when the tab commits a new address
  (the capsule then crossfades to the new one), and Post sends exactly the string on screen, never
  a fresh read of the tab. Site Comments has no private thread, so a private tab never gives a
  `page`. Removed, or failing any rule: no `page`, and the friend opens `https://<host>/`. The capsule is not shown when the page fails a rule (nothing to remove). A
  reply shows both capsules, the reply's first. (Owner decision D3.)
- **Recipient rules [app, NSE].** A card is a **mention card** only when all hold: (a) its `url`
  passes `SiteCommentLink.target` (a valid host key and comment id); (b) `mention` is an object;
  (c) the conversation is a **DM**, accepted, not a request either way, and the sender is not
  blocked: the app from its conversation row, the NSE from its snapshot (kind, state, contact).
  Anything else, a group included, is an ordinary comment card: a group-only acquaintance can
  never make a "Mentioned you" row. `mention` that is not an object: an ordinary comment card.
  `page` is used only when the recipient can verify it: a string, `http` or `https`, at most 2,048
  bytes, no user name or password, no fragment, and its `CommentHost.key` (the recipient's own) equal
  to the card's host; otherwise it is ignored and the card stays a mention card on the host root.
  The recipient never fetches anything to check it. A wrong type inside `mention` never makes the
  body `malformed`, as long as the body is otherwise valid under §9's JSON rules (a duplicate
  member, a fraction or an exponent anywhere is `malformed` on every build, as for every body).
- **What the sender can fake:** a friend in your DM can send a mention card for a comment that
  does not name you, or with a caption that differs from the comment; they could write you
  anything in that chat already. The tap never trusts the caption: the sheet loads the real
  comment from the server by id, and the wash goes only on your handle where the real text spells
  it. Recipients do not check the caption for their handle, so a rename in transit never turns a
  real mention into a plain card.
- **`notify` `normal`**, never `ping`: in a DM `ping` changes nothing on the phone (protocol §8)
  and would tell the server "this is a mention or a reply".
- **One card per recipient per comment.**
- **Both sides see it.** The author sees their own card in the DM (so a mention is never a message
  they did not know they sent) and can unsend it there within 2 minutes like any message. No new
  line, label or card look: the card is today's Site Comments card.

### 2.2 Delivery that survives the sheet, a crash and a lost answer

The sheet's model owns only the composing. The **Messages engine** owns delivery, through one
local table in the Messages database (an app storage migration; nothing on the server):

```
comment_mention (comment_id, host, page, created_at,
                 recipient_account, conversation_id, client_id, state,
                 primary key (comment_id, recipient_account))
  state: waiting ⇄ idle;  waiting → queued (terminal);  any but queued → cancelled (terminal)
```

`waiting`: a post of this comment may have landed and is not reconciled. `idle`: the last word was
"not there" (a refusal, or `not_found`). `cancelled`: removed for safety or left out at a retry.
`queued`: its card is in the outbox; the **only** terminal state. Every other state is rearmed
when a later Post of the same comment id includes that person again. Each row also keeps
`last_attempt_at` (the last Post of that id).

1. **At Post, the recipients freeze.** Before the post is sent, the model hands the engine the
   comment id (the post's retry key, chosen on the phone and reused by Try Again), the host, the
   kept page and the **account ids the field showed as mentions at that moment** (section 1.1). The
   engine **upserts** one row per recipient: a row that exists for `(comment_id, recipient)` keeps
   its `client_id`; unless it is `queued` it takes this Post's `page` (a page removed before Try
   Again is removed from every row) and `last_attempt_at` and goes `waiting`; a new one gets a
   fresh UUIDv7 `client_id`, `waiting`. A recipient no longer in the field's set at a retry is
   `cancelled` (rearmed if a later retry includes them again). Try Again reuses the id only with
   the same words (today's rule); an edited draft posts under a new id, and the old id's rows stay
   as they are and reconcile by step 4. The draft's words are never written down (privacy text: drafts live in
   memory only).
2. **On the server's answer** (`201`, or a retry's `201` with the stored comment), in one
   transaction, each `waiting` row of the comment is checked for **safety only**: still a friend,
   not blocked by you, and the stored text still spells their current handle by section 1.1's
   step 1. A row that fails is `cancelled`; nobody is ever added or promoted (a sixth person never
   replaces a dropped fifth). The daily limit is not checked again here: the row itself is the
   reservation that the field's count already granted (2.3). Each row that passes becomes one
   outbox card with **its row's `client_id`** (`queued`). The outbox sends as it sends every
   message, independent of any sheet. An outbox row already holding that `client_id` is never added
   twice, and the recipient's replay record drops a repeat of the same `client_id`, so no path sends
   two cards for one row.
3. **A refusal** (any `4xx` the post's failure lines name) of a post whose id never had an unknown
   outcome: the rows go `idle`. If an earlier attempt of the same id had an unknown outcome (it may
   have landed), a refusal of the retry (`409 id_reused`, a limit) leaves the rows `waiting` and
   step 4 decides by `one()`.
4. **An unknown outcome** (the app was killed, the answer was lost, offline, the sheet closed
   before the answer): the rows stay `waiting`. When the engine next runs with a network and no
   post of that id is in flight in this process, it asks `one(comment_id, host)` (no account, as
   any read): found and written by this account (the answer's author id) → step 2 with the returned
   text; absent (`not_found`) once `last_attempt_at` is over 10 minutes old → `idle` (younger: asked
   again at the next run, and at least every 10 minutes while the engine runs online). Absence means either
   the post never landed or the comment is no longer readable (deleted, held, removed, expired, or
   its thread off); either way there is nothing to point a friend at now, so no card goes, and a
   later successful Try Again of the same id rearms it. A failed read → try again on the next run.
   `waiting` rows have **no expiry**: they stay until reconciled, however long the author stays
   away. A late card must not wake anyone, and the envelope's age cannot tell (it is new): the
   recipient reads the comment's age from its id (UUIDv7, the time the author's phone chose it)
   and shows a card whose comment is over 24 hours old as a **passive, silent** row (the NSE may
   lower, never raise), and the app the same. The card still arrives. The DM is resolved from
   `recipient_account` at step 2 (the active DM then), never a stored id. `queued` and `cancelled`
   rows past 24 hours (the count's window) are pruned. `idle` rows from an earlier run of the app are deleted at the engine's
   start: the draft that could retry them lived only in that run's memory. Delete Account, Sign
   Out and Clear History and Data remove the table's rows.

### 2.3 The 24-hour limit is a local throttle

The count of mention cards to one friend in the last 24 hours is the union, **by `client_id`**,
of this device's own rows (`waiting` and `queued`, other comments' only; never `idle` or
`cancelled`, which sent nothing) and the mention cards from this account it holds in that DM
(sent from here or self copies from the account's other devices), so a card counts once. A
comment's own rows are its reservations: they never count against itself. Unsent and failed
cards count. The count is read off the main thread when the field takes focus, refreshed after
each post and each change to the DM while the sheet is open, and read once more, awaited, at Post
before the rows freeze; a friend over the limit then goes plain (the field restyles first, so
what was shown is what is sent). It is approximate by design:
two of the author's devices can each send the fifth at once, and a new install counts only what
it has. It bounds an honest client's slips, not an attacker (section 4).

## 3. The notification and the tap

**The row (NSE, `NotificationPlan`).** Title the sender's shown name (as every DM row). Body
`Mentioned you on nytimes.com: “<first line of the caption>”`, clipped as rows are
(`maxBodyScalars`); a card without a caption: `Mentioned you on nytimes.com`. **Not** marked
`mentionsCurrentUser`: a DM row already reaches the person as any message from that friend does,
and the mark could let it through a Focus or a summary where an ordinary DM would not (more than a
message can do). Its own category, `msg.cm`, **with no inline
Reply**: under "Mentioned you on …" a Reply field reads as a public reply, and it would go to the
DM. Its `hiddenPreviewsBodyPlaceholder` is `msg`'s, so a locked phone with previews "When
Unlocked" shows what any message row shows. **Only an unredacted mention row** carries, in
`userInfo` (local only, never sent): the conversation id and the message id (as rows have), the
account id the row was made for, `plain.cm` = `<host>/<comment id>` and, when valid, `plain.pg` =
the page. Every redacted or degraded row ("New message", "Link", "Hidden message", an ordinary
card row) carries none of them and is category `msg`, so it can only open the chat.

| Case | Row |
|---|---|
| Chat with the author muted | Nothing: the server pushes nothing for a muted DM; the card waits in the chat (unread, no badge, as any muted message) |
| Author blocked (either way) | Nothing: no envelope arrives |
| Show Previews off, or the NSE cannot verify | "New message" (existing); a tap opens the chat |
| Hide Media on that chat | "Link" (`HiddenLines.link`), category `msg`: no host, no words; a tap opens the chat, where the card is covered |
| The message is hidden | "Hidden message" (existing) |
| A group, a request, or no valid comment link | The ordinary card row (today: "Sent a link") |
| Build before this one | The comment card as today: "Sent a link", a tap opens the chat, the card's tap opens the thread at the comment on `https://<host>/` |
| Plain is in front | No row (existing); the card arrives in the chat |

**A tap on a mention row:**

1. `MessagesNotifications` reads the row's `userInfo`. Only category `msg.cm` with a valid
   `plain.cm` takes this path; anything else takes today's (open the chat). `plain.pg` is
   optional: without it the tab opens the host root.
2. **The tap is owned at once.** `AppServices` takes a **pending route** holding only ids (account,
   conversation, message, and the row's `plain.cm`), before anything else: one at a time (a newer
   tap replaces it). **The account first:** once the account state has loaded (a cold launch's
   first load is not a change), a signed-out phone or another account than the row's takes the
   chat path at once (Messages, or the Passport), with no catch-up. A sign-out or account switch
   **after** that cancels the route. Then it asks the engine for a **fresh catch-up made after the
   tap**: the queue fetched and applied to its end, the account's settings (where hides and Hide
   Media live, protocol §9B) and the block list fetched and applied, warm or cold alike; an
   earlier catch-up never counts. The catch-up has `NotificationChoices.openWait` (10 s); past it,
   or on a failure (offline, an error), the answer is "unknown". Waiting for the window has no
   deadline (today's `openFromNotification` drops a tap when no window exists after 10 s; this
   route never drops one, the chat fallback included). The route is cancelled if Plain goes to the
   background before it runs, or the person starts something else in the window (a tap on a tab,
   the field, a sheet), so a late answer never takes over the screen. It goes to whichever window
   is front when it runs, so a scene change in between changes nothing.
3. **Revalidate before touching the screen, and again in the opening turn.** Right after the
   catch-up, before anything on screen changes (the row may be older than a later Hide, Unsend,
   Block, Hide Media or sign-out, and any can happen during the wait), the route looks the message
   up by conversation and message id in the store: the same account is signed in; the message
   exists, is not unsent, hidden or covered by Hide Media; it is a mention card by 2.1's rules and
   its comment link is the row's `plain.cm`; the conversation is still an accepted DM; the sender
   is not blocked. Only then do covers go (step 4) and the mode change run (step 5); the same check
   runs once more, synchronously, in the main-actor turn that opens the tab. All true → the tab
   with the **stored** card's host, comment and page (never the row's copy). The message
   not in the store after the fresh catch-up (deleted here, its envelope expired, or never
   delivered), anything false, or the catch-up "unknown" → the chat path at once, never a further
   wait: the chat if it exists and is allowed, else Messages (or the Passport, signed out),
   through the same pending route, without leaving the private side first (the chat needs no
   mode change). Local restrictions (a Hide or Block made on this phone and not
   yet synced) are read from the store, so they always count. The one accepted gap is a change
   made on another device in the moment between the catch-up and the tap's turn.
4. Whatever covers the window gives way first (a sheet, the gallery, the Messages surface), as a
   link from another app does.
5. **A regular tab** (after step 3's check passes) loads the page, as content arriving from outside Plain:
   `tabForArrivingContent(private: false)`, which fills the window's own fallback tab (the empty
   one Plain shows when no tab is open) and otherwise opens a new tab (it never fills an empty
   tab the person opened). **No opener**: Back has nothing to return to; closing it shows the tab
   before it. From the private side the window changes to the regular side first
   (`Motion.modeChange`): Site Comments has no private thread.
6. Over it, the Site Comments sheet for the card's host opens at the comment: the existing
   `showSiteComments(host:openAt:)` (the sheet only; not `openSiteComments`, which makes its own
   child tab), with one `one` read, no account, and the shared-comment
   behavior (scrolled to it, its ground in the accent at 12 % for 1 s then faded, VoiceOver focus
   on it; a reply under its parent with its sub-thread opened to it). New: the reader's own
   `@handle` in that comment, where section 1.1's step 1 finds it in the server's text, carries the
   mention look and wash, only when the card came from someone else (an author opening their own
   card in the DM gets no wash).
7. **Nothing is marked read.** The chat keeps its unread card until the person opens the chat.
   Why: read marking is positional (`markRead` clears the whole chat), and a check of "only this
   card is unread" races arrivals and a device missing history; marking one message read needs
   an engine change (see "not built yet").

The **card in the chat**: today's tap, plus the page and the wash: with a valid stored `page` the
child tab loads it instead of `https://<host>/`, the current tab as its opener (today's card
behavior); the sheet gets the wash flag for a mention card from someone else. Tapped while the
window is on the private side, the window changes to the regular side first and the tab has no
opener (a private tab cannot open a regular child). On
a build before this one the card tap opens the host root (it ignores `mention`).

| What the tap meets | Result |
|---|---|
| Comment visible | Sheet at the comment, highlighted, wash on your username |
| Deleted, expired, held, removed, author banned | Thread at the top with "This comment is no longer here." (existing) |
| Host `off`, opted out, global off | That off state alone (existing: the thread's state wins) |
| Offline at the tap (the catch-up fails) | The chat path: a notification tap never opens a page it could not check |
| The network drops after the check, or the read fails | "You're offline." / "Site Comments couldn't load." with Try Again; the tab loads as it can (also a card tap in the chat) |
| The page moved, redirects, 404s | The tab shows what the site serves; the sheet stays on the card's host (a sheet keeps the host it opened for) |
| Wide layouts (Duo inner, iPad) | The tab opens in the focused pane; the sheet is the centered form sheet; the side pane is untouched |
| Several windows (iPad) | The front window when the route runs (`frontBrowser`) |
| Cold start | The pending route runs after the saved tabs load, so restore never replaces the tab |
| Plain is not the default browser | No difference: the row and the tab are Plain's own. The card's address opened outside Plain reaches the static `plainbrowser.com/c` page, which shows no comment and never sees the page |
| Signed out, or another account, since the row came | The route is cancelled on the change; a tap made while signed out takes the chat path (Messages, then the Passport) |
| The NSE fell back to "New message" | The chat opens; the card's own tap opens the thread |

## 4. Abuse and safety

- **Friends only.** A stranger cannot mention anyone: without an accepted DM a card is never a
  mention card (section 2.1 (c)), and `@robin` typed by a stranger is plain text that notifies
  nobody. Mentions add nothing to the stranger problem; the lever decided for comment-person stays
  the server's (a lower daily limit for requests from people met nowhere else, or no push for
  them).
- **Limits (sender, honest client):** at most 5 recipients a comment; at most 5 mention cards to
  one friend in 24 hours (section 2.3, approximate). Over either, the `@robin` publishes as plain
  text, the field shows it plain, and no card goes.
- **A modified client** can skip both and needs no real comment at all: it can send mention cards
  as fast as the server lets any DM sender send (30 messages a minute per sender), only to people
  who accepted it as a friend, only in their DM. That is no more than it can do with ordinary
  messages today. Remedies, all existing: mute the chat (no alert), Block (nothing arrives),
  Report in the chat (the card is a signed message, reportable as any). No recipient-side counter:
  the NSE writes nothing and a shown alert cannot be taken back.
- **Muted:** Site Comments threads have no mute. The alert rides the DM, so muting the chat with
  that friend silences their mentions (the server pushes nothing for a muted DM); the card still
  lands, unread, unbadged.
- **Blocked:** someone you blocked is never a recipient. Someone who blocked you may be (your phone
  cannot know): the server drops the envelope, as it drops any message to them, and tells your
  phone nothing new. A block after a card was sent: the server already stops what is not yet
  delivered.
- **No longer a friend** (their request pending again, the DM gone): never a recipient; a row still
  `waiting` for them is `cancelled` at step 2.
- **"Site Comments off" for the mentioned person:** Plain has no per-person switch for Site
  Comments (by design). The cases that exist: the thread is off (host, opted out, global): the tap
  shows that state; the person has no signed-in device: the card waits in the queue as any message;
  notifications off: the card is in the chat.
- **Moderation:** unchanged. The server stores no mention, so a report of a comment that mentions
  someone carries its text (with `@robin`) as every report does; the owner holds, removes or bans
  as today. A held or removed comment leaves the thread for everyone; the card keeps its copy, as
  a shared comment's does, and its tap says "This comment is no longer here." A friend who abuses
  mentions is reported from the chat (Messages reports, protocol §12; the report carries the card,
  page included, as it carries any message).
- **Harassment by mention:** a public `@robin` points strangers at Robin's username, which anyone
  could already type. Robin's remedies: report the comment, block the author.

## 5. Strings, states, motion, signposts, accessibility

**Strings** (three new):

| Where | Text |
|---|---|
| Notification body | `Mentioned you on nytimes.com: “<first line>”`; without a caption `Mentioned you on nytimes.com` |
| Page capsule | the whole address to be sent, scheme left out (`www.nytimes.com/2026/12/09/tech/x.html`), no label; VoiceOver "Page, " and the address |
| Page capsule's `xmark` (VoiceOver) | "Leave Out Page" |

Everything else exists: the strip's rows (name, `@username`), the VoiceOver count ("3 people"),
"This comment is no longer here.", the off states, the card. No toast, no "Robin will be
notified" line, no counter: the mention look itself says who will be told (owner rule: no
explanatory hints).

**States (the comment field):**

| State | Shows |
|---|---|
| Signed in, `@` at a word start, eligible friends match | The strip above the field |
| No friends, signed out, banned, read-only, posting | No strip (the field's own state as today) |
| 5 recipients in the text | `@` opens nothing more; a further `@handle` stays plain |
| A friend at the daily limit | Left out of the strip; their typed `@handle` stays plain |
| A token edited inside | Restyled by section 1.1: a mention only if it still spells an eligible friend's handle |
| At least one mention, the page passes 2.1's rules | The page capsule above the field (under the reply capsule when replying) |
| Page capsule removed | Gone for this draft; the friend gets the site's home. It comes back with the next draft |
| Post failed or refused | The draft comes back with its words; the field restyles; nothing sent |
| Post accepted | The comment shows as today, plain; each card shows in its DM |

**Motion** (`docs/ui-motion.md`, nothing new):

- The strip opening and closing: as in a chat, height and opacity on `Motion.content`, rows
  reflowing on `Motion.quick`; Reduce Motion a crossfade (`Motion.animate(_:crossfading:)`). The
  field grows with it; the list above keeps its bottom.
- A pick, a restyle: no animation (the look applies at once, as in a chat).
- The page capsule coming and going: as the reply capsule, `Motion.quick`, a fade; the field
  below keeps its place relative to the keyboard and the list gives the room (`Motion.content`).
- The tap's arrival: the new tab as content from outside arrives today, then the system sheet,
  then the existing shared-comment hold (accent 12 % for 1 s, `.easeInOut(Motion.crossfadeDuration)`);
  the wash is drawn with the row, never animated. From the private side, `Motion.modeChange` first.
- No haptic for a pick (the result is on screen); `success` on the post as today.

**Signposts:** `comments.mention.suggest` (`@` keystroke to the strip's first frame),
`comments.mention.pick`, `comments.mention.send` (the post's answer to every card in the outbox;
message: count), `comments.mention.open` (the tap to the comment on screen; message:
`notification` or `card`, and `found`, `gone`, `off` or `chat` for a revalidation fallback). The
strip's first frame within the existing `messages.mention.suggest` budget; nothing at launch, page
load or sheet open (the friends list is in memory; daily counts are read off the main thread when
the field first takes focus; the page's address is the tab's, already in memory).

**Accessibility:** the strip as in a chat (each row a button "Robin García, @robin", the count
announced, hardware ↑ ↓ Return Tab Escape; while it shows, Return picks instead of posting). The
token reads as its words. After a tap, VoiceOver focus lands on the comment (existing). Text
follows Dynamic Type; the strip shows 2 or 3 rows at accessibility sizes and on the SE and the
Duo's outer screen (40 % of the room, existing).

**The field becomes UIKit.** Tokens are attributes in a `UITextView`'s text storage, which a
SwiftUI `TextField` cannot hold. The comments field becomes a `UIViewRepresentable` around the same
mention machinery, extracted from `ChatComposerView+Mentions` into one shared controller (the
strip, query, pick, unit Backspace, caret snap, reconcile, restyle, keys), used by the chat and the
comment field. The chat keeps inserting names and its own styling rule; the comment field inserts
`@handle` and styles by section 1.1. Not a second mention UI: one controller, two hosts. The field
keeps today's behavior: prompt, growth to 5 lines or a quarter of the sheet, Return rules
(`KeyboardReturnTests`), disabled while posting, the counter, the large detent on focus.

## 6. Limits, state machine, edge cases, build plan

### Limits

| Limit | Value | Enforced by | Why |
|---|---|---|---|
| Recipients per comment | 5 | sender | A comment addressed to more is a broadcast; Send in Messages exists for that |
| Mention cards to one friend in 24 h | 5 | sender, approximate (2.3) | Bounds what one friend's mentions cost the other; above it the words still publish |
| Who can be mentioned | Active-DM friends, not blocked by you | sender; recipient requires an accepted DM | Owner's words; the only people with an encrypted channel |
| DM messages per sender | 30 a minute (existing) | server | The only bound on a modified client |
| `waiting` rows | no expiry; `not_found` after 10 min makes them `idle` | sender | An accepted post is never forgotten; a post that is not there sends nothing |
| Strip rows, share, query length | 4 rows, 40 %, 32 characters (existing `messagesMention*`) | app | Same strip |
| `page` length | 2,048 bytes | sender, recipient | The card `url`'s own limit |

New `FixedChoices`: `commentMentionsPerComment = 5`, `commentMentionsPerFriendPerDay = 5`,
`commentMentionWindow = 24 h`, `commentMentionUnknownAfter = 10 min`, each with its reason.

### State machine

```
Author's phone (sheet)
  Draft ──@──▶ Strip ──pick──▶ Draft(tokens; styling = recipients(text))
  Draft ──Post / Try Again──▶ engine upserts frozen rows (new → waiting, idle → waiting,
                              left out → cancelled) ──▶ Posting
Author's phone (engine, independent of the sheet)
  waiting ──201 / retry 201──▶ safety check per row ──pass──▶ queued (outbox card, row's client_id)
                                                    └─fail──▶ cancelled   (nobody promoted)
  waiting ──refused──▶ idle   (rearmed by the next Post of the same id)
  waiting ──unknown──▶ next run: one(id) ──found, mine──▶ safety check ──▶ queued | cancelled
                                         ├─not_found, >10 min──▶ idle
                                         └─failed──▶ waiting  (no expiry)
  idle from an earlier app run ──engine start──▶ deleted
  queued ──▶ Sent ──▶ Delivered / Read (existing) | Not sent (existing mark, Try Again in the DM)

Friend's device
  Envelope ──▶ muted DM: no row, card in chat · blocked: nothing
           ──▶ NSE: DM accepted ∧ valid link ∧ mention ──▶ mention row (msg.cm, userInfo)
                    otherwise ──▶ ordinary card row / generic / "Link" / "Hidden message"
  Tap(mention row) ──▶ pending route ──account wrong/signed out──▶ chat path
                   ──▶ fresh catch-up (queue + settings + blocks, 10 s) ──▶ check in store
                        ──fail / missing / unknown──▶ chat path (no mode change)
                   ──pass──▶ covers go, mode change ──▶ check again in the opening turn
                   (backgrounding or a new action cancels the route at any point before)
                                                   └─ok──▶ clear covers ──▶ regular tab(page|host root)
                   ──▶ sheet at comment ──▶ found (hold + wash) | gone (notice) | off | failed (retry)
  Tap(other row)   ──▶ chat (existing) ──card tap──▶ child tab(page|host root) + sheet at comment
```

### Edge cases (each row becomes a test)

| # | Case | Expected | Test |
|---|---|---|---|
| 1 | `@` after a letter (`ana@x.com`) | No strip | unit, `MentionSuggestions` |
| 2 | Signed out / no friends | No strip | unit |
| 3 | Strip lists active-DM friends; not self, blocked by you, pending, group-only | As listed | unit, friend filter |
| 4 | Pick inserts `@robin ` as one token; Backspace removes it whole | As group | unit, shared controller |
| 5 | Token edited so it no longer spells a friend's handle | Plain look, no card | unit, recipients + styling |
| 6 | Token edited into another friend's handle | Mention look, card to that friend | unit |
| 7 | Typed `@robin` of a friend (no pick) | Mention look, card | unit |
| 8 | 6 eligible friends in the text | First 5 by position styled and carded; the sixth plain | unit |
| 9 | Friend at 5 cards in 24 h (rows + self copies) | Left out of the strip; typed handle plain, no card | engine |
| 10 | Same friend twice | One card | unit |
| 10a | Fifth card to a friend today (four earlier) | Styled at Post; its own row does not count against it; the card goes | engine |
| 10b | Six handles shown, first five frozen; the first friend blocked before the answer | Four cards; the sixth is never promoted | engine |
| 10c | Try Again after a refusal with the same draft | The same rows and `client_id`s reused | engine |
| 11 | Friend renamed between pick and Post | Plain, no card | unit |
| 12 | Post refused | Rows `idle`, no card; Try Again or an edited Post rearms the same rows and `client_id`s | engine |
| 13 | Post offline, Try Again succeeds | Cards once, after the `201` | engine |
| 14 | App killed after sending the post, before the answer | Next run: `one` finds it, cards go | engine with a fake client |
| 15 | Post never landed, or the comment is no longer readable | `not_found` after 10 min: rows `idle`, no card | engine |
| 15a | Offline post, `not_found` reconcile, then Try Again succeeds with the same id | Rows rearmed, cards go once | engine |
| 15b | Author away for two weeks with a `waiting` row, then online | Reconciled; the card goes (no alert if the NSE's 7-day rule applies) | engine |
| 15c | `idle` rows from an earlier run | Deleted at engine start | engine |
| 15d | A card whose comment id is over 24 h old | Passive, silent row; the card in the chat | NSE plan unit, app |
| 15e | Page removed before Try Again | No row of that id sends a page | engine |
| 15f | Refusal of a retry after an unknown outcome | Rows stay `waiting`; `one()` decides | engine |
| 15g | Count: a card sent from here and its row | Counted once (union by `client_id`); `idle` rows not counted | engine |
| 16 | Answer lost, retry returns the stored comment | One card per recipient (same `client_id`) | engine |
| 17 | Sheet closed while posting | Delivery continues in the engine | engine |
| 18 | Safety check at the answer | Only frozen rows; a row whose handle is gone from the stored text, or who is blocked or no longer a friend, is `cancelled`; nobody added | engine |
| 19 | Card body | `url` comment link, `caption` = stored text, `mention.page` = the kept page, cleaned for sharing, same host key, no fragment, no credentials | unit, encoder |
| 20 | Page capsule removed; page on another host key; `http`; over 2,048 bytes; too long for 3 lines | `page` left out; no capsule when it fails a rule | unit, model |
| 20a | The tab commits a new address while the capsule shows | The capsule crossfades to it; Post sends the string on screen | model |
| 21 | Reader open | `page` = the article's address | unit |
| 22 | Recipient: `mention` not an object / `page` of a wrong type or failing a rule | Ordinary comment card / mention card on the host root; body not `malformed` either way | MessagesCore fixture |
| 23 | Recipient: duplicate member in the body | `malformed` on every build (existing rule) | fixture |
| 24 | Mention body in a group or a request | Ordinary card, ordinary row | NSE plan unit, app |
| 25 | NSE row | "Mentioned you on <host>: “…”", category `msg.cm` (no Reply), `userInfo` | NSE plan unit |
| 26 | Show Previews off, Hide Media, hidden, unverifiable | "New message" / "Link" / "Hidden message" / generic; tap opens the chat | NSE plan unit |
| 27 | `notify` | `normal` for every mention card | engine |
| 28 | Tap after Unsend, Hide, Hide Media, Block, or a sign-out | Chat path, never the page | app route unit |
| 29 | Tap before the message is stored | Waits for it, then the tab | app route unit |
| 30 | Tap, warm | Regular tab on the page, sheet at the comment, hold, wash on own handle | UI test (fixtures) |
| 31 | Tap, cold launch, slow window and slow engine (over 10 s) | The pending route opens when the window, tabs and catch-up are ready; restore does not replace it; a fallback to the chat is never dropped | UI test |
| 31a | Warm tap with an old launch catch-up | A fresh catch-up runs first; a Hide synced from another device is applied before the check | app route unit |
| 31b | Message absent after the fresh catch-up, or catch-up fails (offline) | Chat path at once, no further wait | app route unit |
| 31c | Exactly one tab made by a mention tap | The arriving tab; the sheet only, no second child tab | unit, route |
| 31d | Tap from the private side, check fails | Chat path; the window stays on the private side, covers stay until the chat opens | app route unit |
| 31e | Plain backgrounded, or the person taps a tab, before the route runs | Route cancelled; nothing opens later | app route unit |
| 31f | Signed out, or another account, at the tap | Chat path at once, no catch-up | app route unit |
| 31g | Redacted rows ("New message", "Link", "Hidden message", ordinary card) | No `plain.cm`/`plain.pg`, category `msg` | NSE plan unit |
| 32 | Tap from the private side | Mode change, regular tab | UI test |
| 33 | Tap with a sheet, the gallery or the Messages surface up | They give way, then the tab | UI test |
| 34 | Window's fallback tab on screen / a user's empty tab on screen | Fallback filled / new tab beside the user's | unit, route |
| 35 | Comment gone (deleted, expired, held, removed, banned author) | Notice above the thread | existing `shared-gone` + route |
| 36 | Host off / opted out / global off | That state alone | existing |
| 37 | Reply mentioned | Under its parent, sub-thread opened to it | existing `shared-reply` + route |
| 38 | Page redirects to another host | Sheet stays on the card's host | unit, route |
| 39 | Nothing marked read by the tap | Unread count unchanged | engine |
| 40 | Duo inner, two panes; iPad two windows; scene change during the wait | Focused pane; front window | UI test, matrix |
| 41 | Old build receives a mention card | Comment card, tap opens the thread (the new body read by the previous parser) | MessagesCore fixture |
| 42 | Stored card, history snapshot, restore on a new device | `mention.page` kept through outbox, apply, store, UI model and snapshot; a snapshot written by an older build loses it and shows an ordinary card | engine, snapshot round trip |
| 43 | Author's other devices | Self copy in the DM; counted in 2.3 | engine |
| 44 | Friend's key changed (held) | Card waits as any message to that friend | existing |
| 45 | Author unsends the card | Removed on the friend's devices (existing); the comment stays | existing |
| 46 | Delete Account, Sign Out, Clear History and Data | `comment_mention` rows gone | engine |
| 47 | Server log | No host or page in any log line (operations §9.4 sentinel) | server sentinel (existing) |
| 48 | VoiceOver | Strip rows, count, focus on the comment after the tap | UI test |

### Build plan (small steps)

1. **MessagesCore:** `CardData.mention` (`page`), the parser rules (2.1), the recipients function
   (1.1, pure, shared with the field), fixtures (`body-card-comment-mention.json` read by the
   current and the previous parser).
2. **Messages:** the `comment_mention` table (app storage migration) and its engine states (2.2);
   the mention card through outbox, apply, the stored card, the UI model and the history snapshot
   (2.1, test 42); the 24-hour count; `NotificationPlan` row, category `msg.cm`, `userInfo`; the
   store lookup the tap revalidates with.
3. **FeatureUI:** extract the mention controller from `ChatComposerView+Mentions` (chat unchanged,
   its tests green); the comment field as a `UIViewRepresentable` hosting it, inserting `@handle`,
   styling by 1.1; the model hands the engine the comment id, host, page and recipients before
   posting and the answer after; the wash on the reader's own handle in a comment opened from a
   mention.
4. **ShellUI / app:** the page capsule; the pending route with revalidation
   (3, steps 1 to 6); the regular tab without opener; the card tap's page; fixtures for captures.
5. Signposts, `FixedChoices`, docs (decisions, state-rules, ui-reference, protocol §9 card member,
   notifications §8 row and category, privacy), UI tests, matrix `--quick` (`se`, `17`, `max`,
   `duo-outer`, `duo-inner`, `17-dark`, `17-ax3`, keyboard up), frame strips (the strip opening and
   closing in the sheet, the tap's arrival), Codex code rounds.

No server change, no server migration. (Had N2 been chosen: migration 0045, provisional,
renumbered by the lead at merge.)

### Not built yet (and why)

- A server mention record or push (N2): the server would learn and keep who mentioned whom.
- Mentions of non-friends, group-only acquaintances, or by name: the owner's "only my friends";
  names are private.
- Live (styled, tappable) `@handle`s for every reader, and the author's own sent mentions styled
  in the thread: the first publishes friendships; the second needs a per-comment local index.
- Marking the card read from the tap: read positions are per chat; a per-message read needs an
  engine change and a race-free rule (section 3, step 7).
- Unsending cards when the comment is deleted: the 2-minute unsend window rarely covers it; the
  card is a copy, as a shared comment's (privacy sentence below).
- Sending a page without showing it: no rule can prove an address safe to share (D3).
- Reply notifications ("someone replied to your comment"), a mention count, badge or "@" mark in
  Site Comments or the chat list: not asked; Site Comments has no counts anywhere.
- A switch to refuse mentions: mute or block the friend (D4).
- Android and Mac.

## 7. Privacy

**What each party learns (A mentions B):**

| Party | Learns |
|---|---|
| Readers of the thread | `@b` in A's public comment, as any `@name` in a public post: a plausible association, not proof of friendship |
| Plain's server | The public comment; an ordinary encrypted DM envelope A→B moments later (size bucket, time) and its copies to A's devices; by inference, that the comment likely mentioned B. It already knew A and B share a DM. No mention row; no page or name it can read (a report one of them files sends the reported messages, card included). The card is part of both accounts' encrypted history copies (protocol §9C), unreadable to the server, as every message |
| Apple's push service | An encrypted push to B's device, as for any message |
| B | The comment's copy and, if the author kept it, the page's address, in the chat, kept like any message |
| The site, when B taps | B's visit to that address in B's regular tab, with B's cookies, as when B opens any link a friend sends. The thread's existence is not sent (no `Referer`, as comment links today) |

**The policy's Site Comments item gains one sentence** (owner wording decision):

> When you mention a friend in a comment, your phone sends them, end-to-end encrypted in your
> Messages chat with them, a copy of the comment and the address of the page you were on, unless
> you remove it before posting; they keep that
> copy if you delete the comment. The comment shows their username, which everyone can read, and
> Plain's server can tell from the timing that a message to them followed it.

Nothing else changes: a read still names only the site, never the page.

## 8. Owner decisions

- **D1. What the public sees:** `@username` as plain text for everyone, live only on the
  friend's phone (recommended) · the friend's name · nothing visible.
- **D2. How the friend is told:** a card in your end-to-end encrypted chat with them, the server
  stores nothing new (recommended) · a server mention record and push (migration 0045).
- **D3. What the tap opens:** the page you were on, its whole address shown above the field and
  sent unless you tap × (recommended: his words "that page", and nothing leaves unseen) · the
  site's home unless you tap the capsule to add the page (Codex's preference: no address goes by
  default, at the cost of a tap for "that page") · always the site's home (no capsule). A page's
  canonical address sent unseen was refused in review (a page's own tag can hold a secret).
- **D4. A way to refuse mentions:** none; mute or block that friend (recommended) · a switch.
- **D5. Deleting the comment:** the card stays as a copy (recommended, as Send in Messages) · also
  unsend cards still within 2 minutes.

## 9. Review history

| Round | Reviewer | Blocking | Handling |
|---|---|---|---|
| 1 | Codex | 9 (+5 minor) | All taken: the page is the site's canonical address or the host root, never the address bar's (D3); delivery moved from the sheet to the engine with a local `comment_mention` table, ids fixed before the post, reconcile by `one` after an unknown outcome; the 24-hour limit stated as an approximate local throttle and what counts; mention semantics only in an accepted DM (a group or request is an ordinary card), and the claim that comment limits bind a modified client removed; the tap revalidates the stored message, account and chat before opening, else the chat path; the tap marks nothing read; one recipients rule from the stored text, the field styled by the same rule; `mention.page` carried through store, UI model and snapshot; privacy table separates secrecy from inference, names history copies and the site visit. Minors: reverse blocks are the server's, a mention row has no inline Reply (`msg.cm`), old and new tap paths separated and `plain.pg` optional, malformed tolerance only inside valid JSON, `tabForArrivingContent` described as it is and the pending route has no deadline |
| 2 | Codex | 5 still open (R1-1, 2, 5, 7, 9) + 2 new (+3 minor) | Closed in round 2: quota convergence, group/request abuse, read marking, persistence. Taken: the page is shown above the field with one tap to leave it out, never sent unseen (canonical dropped: a page's own tag can hold a secret); rows upserted by `(comment, recipient)` with fixed `client_id`s reused by Try Again, unresolved rows kept until reconciled (dropped after 7 days, the NSE's alert age); recipients frozen at Post, only safety removals after, nobody promoted; a comment's own rows are its reservations, never counted against it; the tap is owned at once by a deadline-free pending route (the chat fallback too), cancelled on an account change, and revalidated in the same turn that navigates, after the engine's first catch-up; privacy claims qualified for reports. Minors: `mention` vs `page` wrong types split; the recipient checks only what it can verify, never fetches; `not_found` means no readable comment, either way no card |
| 3 | Codex (last allowed round) | 3 still open (R2-1 secret URLs, R2-2 delivery expiry, R2-3 stale tap) + 2 new (+3 minor); closed: R2-4, 5, 6, 7 | Fixed after the round, **not re-reviewed by Codex** (rounds stop at three): the capsule shows the whole address to be sent, and an address too long to show whole is never sent (the reviewer still prefers the home page by default with the page opt-in: D3 holds both); `waiting` rows never expire, and refusal or absence makes rows `idle`, rearmed by a later Post of the same id; the tap gets a fresh queue and settings catch-up made after the tap, covers and the mode change go first, the check runs last in the opening turn, and a message still missing after the catch-up takes the chat path at once. Minors: §6 regenerated from §2.2, findings counted by id, the tap uses `showSiteComments` (the sheet only), never `openSiteComments` (its own child tab) |
| 4 | Neon (gemini-4-neon-high, doc inline, after Codex round 3) | 8 (+7 minor) | Fixed in text, **not re-reviewed** (the lead's budget: one Neon round): a late card (comment over 24 h old by its UUIDv7) shows as a passive, silent row; the tap checks before touching the screen (no mode change or cover lost on a failed check) and again in the opening turn; the catch-up has 10 s, the window wait none, and the route is cancelled by backgrounding or a new action; the account is checked first (signed out or another account: chat path, no catch-up), offline taps take the chat path (table fixed); rows rearm from every state but `queued`, take each Post's page and `last_attempt_at`, an edited draft gets a new id, a refusal after an unknown outcome waits for `one()`; the 24-hour count is a union by `client_id` over `waiting`/`queued` rows and DM cards, re-read at Post; `page` is `https` only and the capsule's exact string, never a fresh tab read; only unredacted mention rows carry the route's `userInfo`, `msg.cm` uses `msg`'s hidden-preview placeholder, the tap verifies the stored card matches. Minors: no wash on one's own card, the block list in the catch-up, `mentionsCurrentUser` dropped, the capsule shows `www.` as sent, `@handle` inside comment links skipped, recheck every 10 min and prune past 24 h, DM resolved by recipient, a chat-card tap from the private side changes mode |
