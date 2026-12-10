# Comment mentions: design

Lane `comment-mentions`, 2026-12-09 night. Design only: nothing here is built yet. Owner, 2026-12-09
night: "I should also be able to tag my friends in site comments and they get a notification from
it that when tapped it opens the site comments for that page and opens a new tab."

**Bottom line.** In the Site Comments field, `@` offers your friends in the same strip group
mentions use; a pick puts their **username** in as one unit (`@robin`). The comment is posted as
it is today: its public text says `@robin`, plain, for every reader, and the server stores no
mention. Once the server accepts the comment, your phone sends Robin a Site Comments card in your
end-to-end encrypted chat with her, carrying the comment and the page you were on. Her
notification reads "Mentioned you on nytimes.com" with the comment's words; a tap opens a new tab
on that page with Site Comments open at the comment, her username washed in the accent. The
server learns nothing it could not already read in the public comment plus who is friends with
whom, which it already knows. No migration, no new route, no new push kind, no new service.

## 0. What exists (origin/dev, 2026-12-09)

- **Site Comments** (`docs/research/site-comments.md`): one public thread per host key
  (`CommentHost`), reads without an account, posts with the Messages account, comments show
  `@handle`. No mentions, no notifications of any kind. The composer is a SwiftUI `TextField`
  (`SiteCommentsComposer`).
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
  request either way, not a group-only acquaintance), minus blocked. Every friend therefore has a
  DM, so an end-to-end encrypted channel to every mentionable person already exists.
- **DM pushes** (`server/internal/devices/push.go` `pushKind`): a muted DM pushes nothing, `ping`
  included; in a DM no mention keeps `ping` on the recipient (protocol §8).
- **Handles are public:** every comment shows its author's `@handle`; Add Friends finds anyone by
  username. A profile **name** is never sent to the server in the clear (protocol §9 `profile`).

## 1. Who can be mentioned, and what the public sees

**Who: your friends only** (owner's words). The strip offers the peers of your active DMs: never
you, never someone you blocked or who blocked you (the server already stops content both ways; the
app knows its own blocks), never a pending request in either direction, never a group-only
member. No friends (or signed out): `@` opens nothing and the field behaves as today.

**What the public sees: the username as plain text.** Three options were weighed; for each, what
other readers and the server learn:

| Option | Readers see | Readers learn | Server learns |
|---|---|---|---|
| **A. `@robin`, plain text for everyone; a live mention only on Robin's phone (recommended)** | `@robin` in the comment's words, unstyled, no tap | That the author wrote `@robin`. Anyone can type `@robin` today, so it proves no friendship, and nothing marks which `@` names were mentions | The public text (as today). Plus an ordinary DM message from the author to Robin around the time of the post (section 2): it already knows the two share a DM |
| B. The friend's **name** everyone can read ("Robin García") | The name | The friend's chosen name, which today only their friends see | A name it has never seen in the clear (profile names travel only end-to-end encrypted): **a new leak.** Rejected |
| C. Nothing visible: the mention rides only in the private card | The author's words only | Nothing | Only the DM message's timing |

Why A: tagging is the owner's ask, and C is today's Send in Messages under another name. A
publishes only what is public already (a username), in words the author sees before Post, and
keeps everything that would prove a relation (the account link, the friendship) off the server
and away from readers. A **live** mention for every reader (styled, tappable) is refused: only
friends can be mentioned, so a live mark would publish the friendship; and a tap on a stranger's
`@robin` would need a lookup by handle that tells the server who reads what.

On Robin's phone, and only when she arrives from the card or its notification, the `@robin` in
that comment is drawn as group mentions draw a mention of you: semibold accent with the wash. The
author's phone draws its own comment as plain text, as every reader does (see "not built yet").

**The words a pick inserts:** `@` + the friend's username, then a space. The strip still shows
each friend's name (with the username under it) to find them: that list is on the author's phone
only. The field shows the token as `@robin`, exactly the words that will be published.

## 2. How the friend is notified

Two options:

| Option | How | Server learns | Cost |
|---|---|---|---|
| **N1. A card in your end-to-end encrypted DM (recommended)** | After the server accepts the comment (`201`), the author's phone sends each mentioned friend one Site Comments card in their DM, `notify` `normal` | An ordinary DM message from A to B, its size bucket and time. It can guess, from the public `@robin` and the timing, that A mentioned B; it already knows A and B are friends and can read the public text, so it learns no fact it could not already infer. Nothing is stored beyond the ordinary queued envelope, deleted on delivery. It never learns the page | None: existing outbox, bundle, queue, push, NSE and card. No migration |
| N2. A server mention record and push | The post names mentioned accounts; the server stores `(comment, account)`, pushes a new kind | A durable, explicit record that A mentioned B on host H, readable by the server (and by anyone with the database); a push payload kind that says "comment mention" | Migration 0045 (provisional; the lead renumbers at merge), a route change, a push kind, mute rules duplicated, cleanup on delete, ban, expiry and Delete Account. Rejected |

**Why N1:** the server learns least; it costs nothing new; it converges across devices for free
(section 6); and old builds already understand the card (they show a Site Comments card and its
tap opens the thread).

**The body.** The existing comment card, plus one optional member the old builds ignore (protocol
§9: unknown members are ignored):

```json
{"t": "card",
 "url": "https://plainbrowser.com/c#nytimes.com/<comment id>",
 "title": "nytimes.com", "author": "ana", "caption": "<the comment's text as the server stored it>",
 "mention": {"page": "https://www.nytimes.com/2026/12/09/tech/x.html"}}
```

- `mention` (object, optional): its presence says "this card tells you that you were mentioned".
  `page` (optional): the page the author was on, an `http` or `https` address of at most 2,048
  bytes, without user name or password and without a fragment, cleaned as Send in Plain cleans a
  shared link (`LinkTracking.cleaned(_, for: .sharing)`), and **only when its `CommentHost.key`
  equals the card's host**; else it is left out. With Reader open, the article's address.
- **Recipient rules [app, NSE]:** the card is a mention card when its `url` passes
  `SiteCommentLink.target` (a valid host key and comment id) and `mention` is an object. A `page`
  that is not a string, not `http`/`https`, over 2,048 bytes, carries credentials, or whose key is
  not the card's host is ignored (the tap opens `https://<host>/`, as today). A malformed
  `mention` member never makes the body `malformed` (an ordinary comment card shows). The host
  shown anywhere comes from the validated fragment, never from `title`.
- **No forgery concern beyond a DM's.** The card comes from a friend in your DM: its caption is
  their words, as any message is. The tap never trusts the caption: the sheet loads the real
  comment from the server by id. A friend can send a "Mentioned you" row for a comment that does
  not name you; they could write you anything in that chat already. Recipients do not check the
  caption for their handle, so a handle renamed in between never turns a real mention into a
  plain card.
- **`notify` `normal`**, never `ping`: in a DM `ping` changes nothing on the phone (protocol §8)
  and would tell the server "this is a mention or a reply".
- **One card per friend per comment**, whatever the number of times the comment names them.
- **When:** only after the server's `201` for the comment, from the comment the server returned
  (its id and stored text). A refused or failed post sends nothing. A retried post that answers the
  stored comment sends the cards only if this process has not sent them for that id (an in-memory
  set per sheet).
- **Who sees it in the chat:** both sides. The author sees their own card in the DM, so a mention
  is never a message they did not know they sent; it can be unsent there within 2 minutes like any
  message. No line, label or new card look: the card is today's Site Comments card.

**What the server learns, exactly, under A + N1:** the comment's public text with `@robin` (as any
comment); an encrypted envelope in A and B's DM, `class` message, `notify` normal, one size bucket,
the time; the same envelope to A's own devices. It never learns the page, the friend's name, that
the message is a card, or that it is a mention, except by inference from timing and public text
about two accounts it already knows share a DM.

## 3. The notification and the tap

**The row (NSE, `NotificationPlan`):** title the sender's shown name (as every DM row); body
`Mentioned you on nytimes.com: “<first line of the caption>”`, clipped as rows are
(`maxBodyScalars`). A card without a caption: `Mentioned you on nytimes.com`. Marked
`mentionsCurrentUser` on the communication intent (Focus and summaries treat it as a mention).
The extension adds to `userInfo` (local only, never sent): `plain.cm` = `<host>/<comment id>`,
`plain.pg` = the validated page, beside the existing conversation id and message id.

| Case | Row |
|---|---|
| Chat with the author muted | Nothing: the server pushes nothing for a muted DM; the card waits in the chat (unread, no badge, as any muted message) |
| Author blocked (either way) | Nothing: no envelope arrives |
| Show Previews off, or the NSE cannot verify | "New message" (existing); a tap opens the chat |
| Hide Media on that chat | "Link" (`HiddenLines.link`): no host, no words; a tap opens the chat, where the card is covered |
| The message is hidden | "Hidden message" (existing) |
| Build before this one | The comment card as today: row "Sent a link", a tap opens the chat, the card's tap opens the thread at the comment on `https://<host>/` |
| Plain is in front | No row (existing); the card arrives in the chat |

**A tap** (default action) on a mention row:

1. `MessagesNotifications` reads `plain.cm` and `plain.pg`; a row without them takes today's path
   (open the chat).
2. It waits as a chat tap does on a cold launch (`openFromNotification`: the front window ready,
   the saved tabs loaded, up to `NotificationChoices.openWait`, 10 s), but needs no account:
   reads carry none. If the window is still not ready when the wait ends, it opens when the window
   arrives (never nothing).
3. Whatever covers the window gives way first (a sheet, the gallery, the Messages surface), as a
   link from another app does.
4. **A new regular tab** loads the page (`plain.pg`, else `https://<host>/`), as arriving content
   from outside: `tabForArrivingContent(private: false)` (the window's empty new tab takes it,
   else a new tab), **no opener** (Back has nothing to return to; closing it shows the tab before
   it). From the private side, the window changes to the regular side with `Motion.modeChange`
   first: Site Comments has no private thread.
5. Over it, the Site Comments sheet for the card's host opens at the comment: the existing
   `openSiteComments` path with `openAt` (one `one` read, no account), the shared-comment
   behavior: scrolled to it, its ground in the accent at 12 % for 1 s then faded, VoiceOver focus
   on it; a reply opens under its parent with its sub-thread opened to it. New: the reader's own
   `@handle` in that comment's text, where the protocol's `@handle` rule finds it, carries the
   mention look and wash.
6. **Read:** when that card is the chat's only unread message, the tap marks the chat read
   (`markRead`, sending a read receipt as opening the chat would, only with Read Receipts on);
   otherwise the chat stays unread, so nothing unseen is marked read.

The **card in the chat** (both builds' tap): today's tap, plus the page: with a valid `page` the
child tab loads it instead of `https://<host>/`, with the current tab as its opener, as today.

| What the tap meets | Result |
|---|---|
| Comment visible | Sheet at the comment, highlighted, wash on your username |
| Deleted, expired, held, removed, author banned | Thread at the top with "This comment is no longer here." (existing) |
| Host `off`, opted out, global off | That off state alone (existing: the thread's state wins) |
| Offline, or the read fails | "You're offline." / "Site Comments couldn't load." with Try Again; the tab loads as it can |
| The page moved, redirects, 404s | The tab shows what the site serves; the sheet stays on the card's host (a sheet keeps the host it opened for) |
| The page redirects to another host | Same: the sheet is the card's host's thread |
| Wide layouts (Duo inner, iPad) | The tab opens in the focused pane; the sheet is the centered form sheet; the side pane is untouched |
| Several windows (iPad) | The front window (`frontBrowser`), as a chat tap |
| Cold start | Step 2's wait; the restored tabs come in first, then the new tab, so restore never replaces it |
| Plain is not the default browser | No difference: the row and the tab are Plain's own. The card's address opened outside Plain reaches the static `plainbrowser.com/c` page, which shows no comment and never sees the page |
| Signed out of Messages since the row came | The tab and sheet still open (reads need no account) |
| The NSE fell back to "New message" | The chat opens; the card's own tap opens the thread |

## 4. Abuse and safety

- **Friends only.** A stranger cannot mention anyone: without an active DM there is no card, and
  `@robin` typed by a stranger is plain text that notifies nobody. So mentions add nothing to the
  stranger problem; the lever decided for comment-person stays the server's (a lower daily limit
  for requests from people met nowhere else, or no push for them).
- **Limits (sender, honest client):** at most 5 friends a comment; at most 5 mention cards to one
  friend in any 24 hours, counted from the cards with `mention` this account sent in that DM
  (every device of the account holds the same self copies, so all agree). Over either, the
  `@robin` is published as plain text and no card goes; the strip leaves out a friend already at
  the daily limit, and stops offering anyone once 5 are picked.
- **A modified client** can skip those limits; it can then send at most what any DM sender can
  (the server's 30 messages a minute per sender), to people who accepted it as a friend. Remedies,
  all existing: mute the chat (no alert), Block (nothing arrives), Report in the chat (the card is
  a signed message, reportable as any). No recipient-side counter: the NSE writes nothing and an
  alert cannot be taken back once shown.
- **Muted:** Site Comments threads have no mute. The alert rides the DM, so muting the chat with
  that friend silences their mentions (the server pushes nothing for a muted DM); the card still
  lands, unread, unbadged.
- **Blocked or no longer a friend:** never offered; an earlier pick whose person became blocked or
  stopped being a friend before Post goes as plain text, no card. A block after the card was sent:
  the server already stops what is not yet delivered.
- **"Site Comments off" for the mentioned person:** Plain has no per-person switch for Site
  Comments (by design: one surface, no settings). The cases that exist: the thread is off (host,
  opted out, global): the tap shows that state; the person has no Messages device signed in: the
  card waits in the queue as any message; notifications off: the card is in the chat.
- **Moderation:** unchanged. The server never stores a mention, so a report of a comment that
  mentions someone carries its text (with `@robin`) as every report does; the owner holds,
  removes or bans as today. A held or removed comment stays out of the thread for everyone; the
  card in the DM keeps its copy, as a shared comment's does, and its tap says "This comment is no
  longer here." A friend who abuses mentions is reported from the chat (Messages reports,
  protocol §12).
- **Harassment by mention:** a public `@robin` points strangers at Robin's username, which anyone
  could already type. Robin's remedies: report the comment, block the author.

## 5. Strings, states, motion, signposts, accessibility

**Strings** (one new):

| Where | Text |
|---|---|
| Notification body | `Mentioned you on nytimes.com: “<first line>”`; without a caption `Mentioned you on nytimes.com` |

Everything else is existing: the strip's rows (name, `@username`), the VoiceOver count ("3
people"), "This comment is no longer here.", the off states, the card. No toast, no "Robin will be
notified" line, no counter of mentions: the token itself says it (owner rule: no explanatory
hints).

**States (the comment field):**

| State | Shows |
|---|---|
| Signed in, `@` at a word start, friends match | The strip above the field |
| No friends, signed out, banned, read-only, posting | No strip (the field's own state as today) |
| 5 picked | `@` opens nothing more |
| A friend at the daily limit | Left out of the strip |
| A token edited inside | Plain text (the group rule) |
| Post failed or refused | The draft comes back with its tokens (the same text storage); nothing sent |
| Post accepted | The comment shows as today, plain; the cards go to the outbox; each shows in its DM |

**Motion** (`docs/ui-motion.md`, nothing new):

- The strip opening and closing: as in a chat, height and opacity on `Motion.content`, rows
  reflowing on `Motion.quick`; Reduce Motion a crossfade (`Motion.animate(_:crossfading:)`). The
  sheet's field grows with it; the list above keeps its bottom.
- A pick: no animation of its own (the token takes its look at once).
- The tap's arrival: the system's new-tab transition, then the system sheet, then the existing
  shared-comment hold (accent 12 % for 1 s, `.easeInOut(Motion.crossfadeDuration)`); the wash is
  drawn with the row, never animated. From the private side, `Motion.modeChange` first.
- No haptic for a pick (the result is on screen); `success` on the post as today.

**Signposts:** `comments.mention.suggest` (`@` keystroke to the strip's first frame),
`comments.mention.pick`, `comments.mention.send` (the `201` to every card in the outbox; message:
count), `comments.mention.open` (the tap to the comment on screen; message: `notification` or
`card`, and `found`, `gone` or `off`). Perf budget: the strip's first frame under the existing
`messages.mention.suggest` budget; nothing at launch, page load or sheet open (the friends list is
already in memory; the daily counts are read off the main thread when the field first takes
focus).

**Accessibility:** the strip as in a chat (each row a button "Robin García, @robin", the count
announced, hardware ↑ ↓ Return Tab Escape). The token reads as its words. After a tap, VoiceOver
focus lands on the comment (existing). Text follows Dynamic Type; the strip shows 2 or 3 rows at
accessibility sizes and on the SE and the Duo's outer screen (40 % of the room, existing).

**The field becomes UIKit.** Tokens are attributes in a `UITextView`'s text storage, which a
SwiftUI `TextField` cannot hold. The comments field becomes a `UIViewRepresentable` around the
same mention machinery, extracted from `ChatComposerView+Mentions` into one shared controller
(the strip, query, pick, unit Backspace, caret snap, reconcile, restyle, keys), used by both the
chat and the comment field; the chat keeps inserting names, the comment field inserts `@handle`.
Not a second mention UI: one controller, two hosts. The field keeps today's behavior: prompt,
growth to 5 lines or a quarter of the sheet, Return rules (`KeyboardReturnTests`), disabled while
posting, the counter, the large detent on focus.

## 6. Limits, state machine, edge cases, build plan

### Limits

| Limit | Value | Enforced by | Why |
|---|---|---|---|
| Friends mentioned per comment | 5 | sender | A comment addressed to more is a broadcast; Send in Messages exists for that |
| Mention cards to one friend in 24 h | 5 | sender, from its own sent cards | Bounds what one friend's mentions cost the other; above it the words still publish |
| Who can be mentioned | Active-DM friends, not blocked | sender | Owner's words; the only people with an encrypted channel |
| DM messages per sender | 30 a minute (existing) | server | Bounds a modified client |
| Comment posts | Existing (5/30 an hour, 20/200 a day, 3/10 per host an hour) | server | Every mention needs an accepted comment |
| Strip rows, share, query length | 4 rows, 40 %, 32 characters (existing `messagesMention*`) | app | Same strip |
| `page` length | 2,048 bytes | sender, recipient | The card `url`'s own limit |

New `FixedChoices`: `commentMentionsPerComment = 5`, `commentMentionsPerFriendPerDay = 5`,
`commentMentionWindow = 24 h`, each with its reason.

### State machine

```
Author's phone
  Draft ──@──▶ Strip ──pick──▶ Draft(tokens)
  Draft(tokens) ──Post──▶ Posting
  Posting ──refused/failed──▶ Draft(tokens)                 (nothing sent)
  Posting ──201(comment)──▶ Resolve: tokens + typed @handles of friends
                            − blocked − not friends − over limits − duplicates (max 5)
          ──▶ for each friend: Card queued (outbox) ──▶ Sent ──▶ Delivered/Read  (existing)
                                                  └──▶ Not sent (existing mark, Try Again in the DM)

Friend's device
  Envelope ──▶ [muted DM | blocked]                         no row; card in chat (muted) / nothing (blocked)
           ──▶ NSE verifies ──▶ mention row (userInfo cm, pg)
                            └─▶ generic / Hide Media "Link" / old build "Sent a link"
  Tap(mention row) ──▶ wait for window ──▶ clear covers ──▶ regular new tab(page|host root)
                   ──▶ sheet at comment ──▶ found (hold + wash) | gone (notice) | off (off state) | failed (retry)
                   ──▶ only unread? markRead : leave unread
  Tap(other row)   ──▶ chat (existing) ──card tap──▶ child tab(page|host root) + sheet at comment
```

### Edge cases (each row becomes a test)

| # | Case | Expected | Test |
|---|---|---|---|
| 1 | `@` after a letter (`ana@x.com`) | No strip | unit, `MentionSuggestions` |
| 2 | Signed out / no friends | No strip | unit |
| 3 | Strip lists active-DM friends; not self, blocked, pending, group-only | As listed | unit, friend filter |
| 4 | Pick inserts `@robin ` as one token; Backspace removes it whole | As group | unit, shared controller |
| 5 | Edit inside a token | Plain text, no card | unit |
| 6 | 6th pick | Inserted as plain text; strip stops | unit |
| 7 | Friend at 5 cards in 24 h | Left out of strip; typed `@robin` posts plain, no card | unit + engine |
| 8 | Same friend twice in one comment | One card | engine |
| 9 | Typed `@robin` of a friend (no pick) | A card, as a pick | engine |
| 10 | Post refused (word filter, links, limit, host off) | No card; tokens kept in draft | model |
| 11 | Post offline, then Try Again succeeds | Cards once, after the `201` | model |
| 12 | Retried post returns the stored comment | No second card | model |
| 13 | Friend blocked between pick and Post | Plain text, no card | engine |
| 14 | Card body | `url` comment link, `caption` = server's stored text, `mention.page` cleaned, same host key, no fragment, no credentials | unit, encoder |
| 15 | Page on another host key, or over 2,048 bytes | `page` left out | unit |
| 16 | Reader open | `page` = the article's address | unit |
| 17 | Recipient: malformed `mention` or `page` | Ordinary comment card; body not `malformed` | MessagesCore fixture |
| 18 | NSE row | "Mentioned you on <host>: “…”", `userInfo` cm, pg | NSE plan unit |
| 19 | NSE under Show Previews off, Hide Media, hidden, unverifiable | "New message" / "Link" / "Hidden message" / generic | NSE plan unit |
| 20 | Muted DM | Server pushes nothing | server `pushKind` (existing test) |
| 21 | `notify` | `normal` for every mention card | engine |
| 22 | Tap, warm | Regular new tab on the page, sheet at the comment, highlight, wash on own handle | UI test (fixtures) |
| 23 | Tap, cold launch | Same after restore; restore does not replace the tab | UI test |
| 24 | Tap from the private side | Mode change, regular tab | UI test |
| 25 | Tap with a sheet, the gallery or the Messages surface up | They give way, then the tab | UI test |
| 26 | Comment gone (deleted, expired, held, removed, banned author) | Notice above the thread | existing `shared-gone` + new route |
| 27 | Host off / opted out / global off | That state alone | existing |
| 28 | Reply mentioned | Under its parent, sub-thread opened to it | existing `shared-reply` + route |
| 29 | Page redirects to another host | Sheet stays on the card's host | unit, route |
| 30 | Read: card the only unread | Chat marked read | engine |
| 31 | Read: other unread messages | Chat stays unread | engine |
| 32 | Duo inner, two panes; iPad two windows | Focused pane; front window | UI test, matrix |
| 33 | Old build receives a mention card | Comment card, tap opens thread (fixture of the new body read by the old parser) | MessagesCore fixture |
| 34 | Author's other devices | Self copy of the card in the DM; same daily count | engine |
| 35 | Friend's key changed (held) | Card waits as any message to that friend | existing |
| 36 | Author unsends the card | Removed on the friend's devices (existing unsend); the comment stays | existing |
| 37 | Tap with a generic row | Opens the chat | existing |
| 38 | Server log | No host or page in any log line (operations §9.4 sentinel) | server sentinel (existing) |
| 39 | VoiceOver | Strip rows, count, focus on the comment after the tap | UI test |

### Build plan (small steps)

1. **MessagesCore:** `CardData.mention` (`page`), its parser rules (section 2), fixtures
   (`body-card-comment-mention.json` read by the current and the previous parser).
2. **Messages:** sending a mention card (`MessagesService` builds the card from the stored
   comment and page, `notify` normal, one per friend); the 24 h count per DM from own sent cards;
   `NotificationPlan` row and `userInfo`; mark-read-if-only-unread.
3. **FeatureUI:** extract the mention controller from `ChatComposerView+Mentions` (chat unchanged,
   its tests green); the comment field as a `UIViewRepresentable` hosting it, inserting `@handle`;
   the model resolves mentions at post and hands them to a `SiteCommentsClient` hook after `201`;
   the wash on the reader's own handle in a comment opened from a mention.
4. **ShellUI / app:** the notification tap route (`plain.cm`, `plain.pg`), the cold-start wait, the
   regular new tab without opener, the card tap's page; fixtures for captures.
5. Signposts, `FixedChoices`, docs (decisions, state-rules, ui-reference, protocol §9 card member,
   notifications §8 row, privacy), UI tests, matrix `--quick` (`se`, `17`, `max`, `duo-outer`,
   `duo-inner`, `17-dark`, `17-ax3`, keyboard up), frame strips (strip open/close in the sheet,
   the tap's arrival), Codex code rounds.

No server change, no migration. (Had N2 been chosen: migration 0045, provisional, renumbered by
the lead at merge.)

### Not built yet (and why)

- A server mention record or push (N2): the server would learn and keep who mentioned whom.
- Mentions of non-friends, group-only acquaintances or by name: owner's "only my friends"; names
  are private.
- Live (styled, tappable) `@handles` for every reader, and the author's own sent mentions styled:
  the first publishes friendships; the second needs a per-comment local index for little gain.
- Unsending cards when the comment is deleted: the 2-minute unsend window rarely covers it; the
  card is a copy, as a shared comment's (privacy sentence below).
- Reply notifications ("someone replied to your comment"), a mention count, badge or "@" mark in
  Site Comments or the chat list: not asked; Site Comments has no counts anywhere.
- A switch to refuse mentions: mute or block the friend (owner decision D4).
- Android and Mac.

## 7. Privacy text

The policy's Site Comments item gains one sentence (owner wording decision):

> When you mention a friend in a comment, your phone sends them, end-to-end encrypted in your
> Messages chat with them, a copy of the comment and the address of the page you were on; they
> keep that copy if you delete the comment. The comment shows their username, which everyone can
> read.

Nothing else changes: the read still names only the site; the page address goes only to the
friend, never to Plain's server.

## 8. Owner decisions

- **D1. What the public sees:** `@username` as plain text for everyone, live only on the
  friend's phone (recommended) · the friend's name · nothing visible.
- **D2. How the friend is told:** a card in your end-to-end encrypted chat with them, server
  learns nothing new (recommended) · a server mention record and push (migration 0045).
- **D3. What the tap opens:** the page you were on (recommended; his words "that page"; needs the
  privacy sentence) · the site's home page only.
- **D4. A way to refuse mentions:** none; mute or block that friend (recommended) · a switch.
- **D5. Deleting the comment:** the card stays as a copy (recommended, as Send in Messages) · also
  unsend cards still within 2 minutes.

## 9. Review history

| Round | Reviewer | Blocking | Handling |
|---|---|---|---|
