# Comment mentions: design

Lane `comment-mentions`. Drafted 2026-12-09 night; reworked 2026-12-10 for the owner's decisions
(section 8). Owner, 2026-12-09 night: "I should also be able to tag my friends in site comments and
they get a notification from it that when tapped it opens the site comments for that page and opens
a new tab."

**Bottom line.** In the Site Comments field, `@` offers your friends in the same strip group
mentions use; a pick puts in the friend's **name** as one unit, drawn as a mention, exactly as in a
group chat. **Everyone who reads the comment sees that name as a mention** (owner decision D1): the
comment carries a reference to the friend's account and the name your phone knew at Post. The
server checks that the account is your friend and that the words spell their username, stores the
mention with the comment, and shows it to every reader; old builds and the moderation tools see the
friend's `@username` in its place. Anyone mentioned can remove their name from a comment, for good.
Once the server has the comment, your phone sends the friend a Site Comments card in your
end-to-end encrypted chat with them, carrying the comment and the page you were on (shown above the
field before Post, one tap to leave it out). Her notification reads "Mentioned you on nytimes.com"
with the comment's words; a tap opens a new tab on that page with Site Comments open at the
comment. If you delete the comment within 2 minutes, the card is taken back; after that she keeps
it.

**What this costs in privacy, said plainly.** Before D1, a friend's name never reached Plain's
server in the clear and nobody but their friends could read it. Now a mention publishes the
friend's name, tied to their account, to every reader and to the server, and shows that the writer
and that account are friends (only friends can be mentioned, and the server checks it). Section 7
lists who learns what; the new privacy sentences there are **not approved** until the owner says so.

## 0. What exists (origin/dev, 2026-12-10)

- **Site Comments** (`docs/research/site-comments.md`): one public thread per host key
  (`CommentHost`), reads without an account, posts with the Messages account, comments show
  `@handle`. The server answers each comment's author and, for a reply, `reply_to_handle`: the
  **current** handle of an account the row references (`comments.reply_to`), so a rename shows at
  once. No mentions, no notifications. The composer is a SwiftUI `TextField`
  (`SiteCommentsComposer`); a post's work belongs to the sheet's model and ends with the sheet.
- **The commenter's person card** (decisions, "Site Comments: a tap on a person", 2026-12-09): the
  author's username is a button; it opens the person card from the account id and username the
  comment carries and the phone's own lists, with no request. Signed out: the sign-in first.
- **A comment card** (site-comments §9): an ordinary protocol `card` body, `url`
  `https://plainbrowser.com/c#<host>/<id>`, `title` the host, `handle` the writer's handle, `caption` the
  text. A tap runs `openSiteComments(host:comment:)`: a child tab on `https://<host>/` and the
  sheet at the comment. Its notification row reads "Sent a link".
- **Group mentions** (`docs/research/group-mentions-design.md`): `@` opens `ComposerMentionList`
  (the strip) above the chat field, `MentionSuggestions` filters, a pick puts the person's name in
  the field's text storage as a `.plainMention` token (one unit, Backspace removes it whole, the
  caret never rests inside), semibold accent; signposts `messages.mention.*`.
- **Friends, on the phone** (`MessagesEngine+Read`): the peers of this account's **active DMs**
  (not a pending request either way, not a group-only acquaintance), minus the accounts this
  account blocked. Every friend has a DM, so an end-to-end encrypted channel exists.
- **Friends, on the server:** `accepted(a, b)` and `accepted(b, a)` (each accepted the other:
  `messages-api.md` §8), both accepted members of a DM (`conversation_members.state`, so a deleted
  DM ends it), and no row in `blocks` either way. The server already knows who shares a
  DM with whom; it has never published it.
- **Names are end-to-end encrypted today.** A profile name travels only in `profile` bodies
  (protocol §9: "Names and avatars are never sent to the server in the clear"); the privacy page
  says the server cannot read "the name and photo you show friends". D1 changes both (section 7).

## 1. What the public sees (D1)

**Who can be mentioned: your friends only** (owner's words), enforced twice. The strip offers the
peers of your active DMs: never you, never someone you blocked, never a pending request, never a
group-only member. The **server** refuses to store a mention of anyone who is not a friend by its
own rule (section 0), so a modified client cannot mention a stranger either. No friends, or signed
out: `@` opens nothing and the field behaves as today.

**What everyone sees: the friend's name, drawn as a mention** (semibold accent, as a group
mention), in place of the words `@robin`. A friend without a name shows as `@robin`, drawn as a
mention. Old builds show the plain words `@robin`.

### 1.1 What the comment carries: a reference and a copied name

| Option | How | Rename | Delete Account, block, removal | Spoofing | Verdict |
|---|---|---|---|---|---|
| A. The name copied into the comment's words, no reference | The body holds "Robin García" | The old name stays | **Cannot be found** to remove: the server does not know whose name it is | Anyone can style any words as a mention; the server cannot tell a friend from a stranger | Rejected |
| B. A reference only; the name read from a public name the friend's own phone publishes | The friend's phone puts its name on the server in the clear, once mentioned | Follows the friend | Easy | None | Rejected: every mentioned person's phone must publish a durable name for their account on its own; the comment shows `@robin` until that phone runs; a new public profile field |
| **C. A reference, the words `@robin`, and the name copied at Post (chosen)** | The body holds `@robin`; beside it the server stores `(comment, account, range, name)` | The name stays as written (a quote); the handle on the card is the current one | Each is one `DELETE` of rows by account or by pair | Only the name's words, only on a real friend's mention (1.3) | **Chosen** |

Why C: a reference is the only way the server can enforce "friends only", show a mention to every
reader, and remove the name when the friend asks, blocks, is banned or deletes the account. The body
keeps `@robin` so old builds, the filters, the 500-character limit, Copy on old builds and every
existing path read the same words they read without this feature; the name is an overlay on those
words.

**On the wire** (`POST /v1/comments`, new optional member; answers gain `mentions` on each comment):

```json
{"id": "…", "host": "nytimes.com", "body": "@robin look at this",
 "mentions": [{"account_id": "…", "s": 0, "l": 6, "name": "Robin García"}]}
```

- `s`, `l`: the range in UTF-16 code units of the body **as sent** (as group mentions'
  `mention_ranges`). `CleanBody` only trims white space at the ends (everything else it refuses for
  every post), so the server moves each range by what the leading trim took.
  `name`: optional, 1 to 64 Unicode scalars (the profile name's limit).
- **Structural rules (400 `malformed`), for a new comment only:** `mentions` not a list or more
  than 5 entries; an entry with a wrong type; two entries for one account; ranges that overlap,
  touch trimmed space or pass the body (bounds are checked on the numbers as sent, before any sum,
  so no value overflows); a range whose words do not start with `@`. An honest client never sends
  any of these (a friend is in at most one token, 1.6). A retry of a stored comment is answered
  before these rules run (below).
- **Name rules (the name is dropped, never a fault):** 1 to 64 Unicode scalars; no white space at
  an end; one line (no line feed, U+2028 or U+2029); no forbidden character; no link
  (`ParseLinks`). A name that breaks one is dropped and readers see `@handle`: the name is the
  friend's choice, and the writer's phone and the server may read links differently by a version
  (`ParseLinks` reads `http://`, `https://` and `www.`; a dotted name such as "Robin.dev" is no link
  and is kept). The client sends no `name` member when the friend has no profile name, or when
  its own copy of these rules fails; it never sends the handle as a name.
- **Eligibility (the mention is dropped, the comment is stored):** the range's words are not `@` +
  the account's **current** handle at a handle boundary (protocol §8's rule: ASCII letters' case is
  ignored and nothing else is folded, so no look-alike such as U+017F passes; before the `@` no
  letter, digit, `.` or `_`; after it no letter, digit or `_`, and no `.` followed by one, since
  `@robin.garcia` is another handle) outside a link; the
  account does not exist, is not active, is banned, is the author, or is not a friend by the
  server's rule. The words stay `@robin`, plain. Why dropped and not refused: a rename or a block in
  the seconds before Post must not fail an honest post.
- **The name goes through the word filter**, after eligibility (a mention dropped anyway never asks
  the filter or spends the counter). A name the filter refuses is dropped: the mention is
  stored without it and readers, the writer included, see `@robin` drawn as a mention. The post is
  never refused and the writer's `blocked_text` limit is never charged for it: the name is the
  friend's own choice, not the writer's words. **Why the writer gets no message:** the answer is
  what is published, the posted comment shows `@robin` in the mention look at once, and a line
  explaining why would name the filter (owner rule: no explanatory hints). **Probing:** the drops
  have their own counter per writer (`mention_name_dropped`, 10 a UTC day, in the post's
  transaction); once it is full, every name of that writer's mentions is dropped **without asking
  the filter** until the day ends, so the answer stops depending on the filter; the counter is
  checked before each name, so a post that fills it sends no later name to the filter. An honest writer
  never meets it (a friend's name is rarely filtered, and never ten times a day).
- The answer's `mentions` is the truth: what the server stored. With the feature on, every comment
  in every answer carries `mentions` (an empty list when none), and a thread's answer (`read`,
  `one`) carries a top-level `"mentions": true`, so even a thread with no comment yet says it; with
  it off, both are absent and the field offers no mentions. A read takes the comments, then their mentions, in two
  statements; the second checks again that each comment is still shown (visible, its author and
  its root's author not banned, the root not expired), so a name is published only when the
  comment and the mention were readable at one moment.
- **Retries:** the post's content hash covers the body only. A retry of the same id answers the
  stored comment with its stored mentions, whatever `mentions` it sends, even a malformed one: the
  post did happen.
- **Locks.** The post locks the mentioned accounts' rows `FOR SHARE`, in ascending id order,
  **before** the author's guard, as a report locks the reported account (site-comments §11):
  Delete Account and a ban take an account's row `FOR UPDATE` before its guard and its comments, so
  the order never inverts. Eligibility is read under those locks: a mention is stored either before
  a deletion, which then deletes it in its own transaction, or after it, when the account is no
  longer a friend. Test S15 holds the friend's row in a second transaction (a barrier), deletes,
  commits, then lets the post run, and checks that no row survives and no deadlock is reported.

**Server storage** (provisional migration `0039_comment_mentions.sql`; the lead renumbers at
merge). No flag or switch: the feature is simply on (owner, 2026-12-11: no feature ships switched
off, and no flags unless he asks for one):

```sql
CREATE TABLE comment_mentions (
    comment_id uuid NOT NULL REFERENCES comments (id) ON DELETE CASCADE,
    account_id uuid NOT NULL,   -- no foreign key to accounts: 0011's lock order
    s          integer NOT NULL,
    l          integer NOT NULL,
    name       text,            -- NULL: the friend has no name; readers see @handle
    PRIMARY KEY (comment_id, account_id)
);
CREATE INDEX comment_mentions_account ON comment_mentions (account_id);
```

An older server (one without this change) answers with no `mentions` and no thread mark: the app
offers no mentions on it, and readers see `@robin` plain. The removal route answers in every mode
(a privacy action never waits on anything).

### 1.2 What readers see over time

| Event | Readers see |
|---|---|
| The friend changes their name | The name as written at Post (a quote). The friend can remove it (1.4) |
| The friend changes their username | The name; the person card shows the new username (the server joins the current handle, as `reply_to_handle`). Old builds keep the words `@robin` |
| The friend deletes the account | Their rows are deleted in Delete Account's transaction: plain `@robin` (the old handle is held 30 days, then free, as any typed `@name`) |
| The friend blocks the writer, or the writer blocks the friend | **Deleted for good** in the block's transaction (plain `@robin`); an unblock never brings it back. A post that raced the block is hidden by reads while the block stands and deleted by the unblock's transaction |
| The friend is banned | Hidden while banned (plain `@robin`); back on unban. **Why not deleted:** a ban is the owner's reversible moderation of the friend, not a choice by the writer or the friend; a mistaken ban must not erase other people's words. Nothing is published while it is hidden, and once it shows again the friend can remove it (1.4) |
| The writer is banned | The whole comment is hidden (existing) |
| The writer deletes the comment; it expires; a deletion keeps it as "Deleted comment" | Gone with the comment (cascade, or rows deleted where the body is cleared) |
| The comment is held or removed | Gone with the comment for readers; kept while held (it may come back) |
| They stop being friends without a block (the DM deleted) | Stays: it was true at Post. Remove My Name covers it |
| The friend uses Remove My Name | Plain `@robin`, for good, for that comment |

### 1.3 Spoofing

- **Typing never makes a mention.** The mention look comes only from a stored row; a row only from
  a pick. Typed "Robin García" or typed `@robin` is plain words, drawn plain, and sends no card.
  Comments have no formatting, so no text can look like a mention.
- **The account and the handle are checked** by the server (1.1). A mention always points at a real
  friend of the writer whose current username the words spell.
- **The name is the one thing a sender chooses.** Plain puts in the friend's own name, as the
  friend set it and sent it to the writer's phone. A modified client of a friend could put other
  words (1 to 64 scalars, one line, no link, through the word filter) on that friend's mention.
  Bounds: only on a friend's own mention; the person card never repeats the name as the account's
  (1.5), and shows the real username; the friend can remove it in one action; a report keeps a
  snapshot of the mentions, account included (section 4); Block deletes it at once. Accepted: the
  server cannot check a name it has never seen.

### 1.4 Remove My Name (the rule, recommended and built)

**Anyone mentioned in a comment can remove their mention from it, at any time, for good.**
"Remove My Name" appears wherever the person can see that their name is shown: the comment's menu,
for a signed-in reader whose account the comment's `mentions` names; and the menu of an
**incoming** mention card in the DM (by the card's comment id). A sent card never offers it: the
writer's own name is not in the mention, and the route would delete nothing. While the person is
banned their mentions are hidden, so nothing of theirs is published; the card's menu still works,
as does the route, for a banned account. No confirmation (it only takes away, and only one's own
name); no undo; the writer is not told. The comment then shows the plain words `@robin` to
everyone. The route works in every mode and for a banned account.

What the person sees: in the thread, the name turns back into the plain words `@robin` with the
mention's fade (the change itself is the answer). On the card, the item leaves the menu once the
server answered `204`: the phone records the card's comment id as removed (`comment_mention_removed`;
another phone of the same account may still offer it, and a repeat is a harmless `204`). The mark
lives with the card: the engine's upkeep deletes a mark once this device holds no message whose
card names that comment (the message or the chat deleted, history trimmed); Clear History and
Data, Sign Out and Delete Account delete every mark. A failure (offline, a server error) shows "Couldn't remove your name." with OK,
the same form as "Couldn't delete.", and the item stays. A card exists only for a mention the
server stored (2.2), so on an older server there is no card to offer it on.

Why this rule: it is the smallest action that gives the friend back control of the one new thing
D1 publishes (their name tied to their account), with no request to the writer, no moderation step
and no state beyond deleting a row. Removing the words `@robin` too would mean rewriting someone
else's comment; the handle is public already and, plain, proves nothing (anyone can type it).

Server: `DELETE /v1/comments/{id}/mention`, signed in, no body; deletes the row
`(id, the session's account)`; 204 also when there is none (a repeat, a comment that is gone), so
the route tells nobody which comments mention whom.

### 1.4a Your Name in Comments (Q1 = yes, owner 2026-12-11; approved by the lead 2026-12-11; ships in the lane's one merge, owner 2026-12-11)

Why: D1 publishes a friend's name, and a modified client can mention without sending the card.
This list is the one place a person finds every comment that shows their name and removes it.

**Where.** Passport → the privacy rows, a new section right after Blocked: a navigation row
"Your Name in Comments" with its value on the trailing side, as Blocked has: "None", or the count
(blank while it loads). The row shows only while the account is signed in and this phone is
ready, and only while the server serves the list: an older server answers 404 and the row is not
there. While the account is banned, the ban notice (which stands in place of
all of Messages) carries the same row above Sign Out: §1.4 lets a banned account remove its name,
and the cards are out of reach behind the notice. No footer, no hint (owner rule).

**The list** (pushed, title "Your Name in Comments"), newest comment first:
- Each row: the site (the host, `nytimes.com`, `.headline`), then "@ana · 2h" (who wrote it, as the
  thread shows the author, and when, in the sheet's relative time). Nothing else: the three things
  the owner named.
- Remove My Name: a swipe action and the row's context menu, as Unblock in Blocked. No
  confirmation (the card's menu has none, and the removal is what the person came for). The row
  leaves at once (`Motion.content`); a failure brings it back and says "Couldn't remove your name."
  with OK (the existing string). It goes through Messages' own `removeMyName(fromComment:account:)`,
  so the card's menu on this phone stops offering it too.
- A tap on the row opens the comment where it stands: a tab at `https://<host>/`, the comment sheet
  at the comment (the card tap route's `CommentMentionTarget` with no page). The list stays under
  the Passport.
- Empty: "No comments show your name." centered, as "No one is blocked.".
- Loading: the system spinner in the list's place after 0.3 s. Failed or offline: "Couldn't load."
  with Try Again (the comment sheet's read failure), also when a list read before is on screen: an
  old list, an old "None" above all, never stands as all there is. Paging: the next page loads as the last rows
  come on screen, a spinner row while it does.
- VoiceOver: one element per row, "nytimes.com, by @ana, 2 hours ago", actions "Remove My Name" and
  the default (open).

**What is listed.** Exactly the mentions a reader of the thread sees now (`attachMentions`' rule):
the comment visible with its words, its author and the thread's root author not banned, the root
not expired, no block either way. This account's own ban does not hide its rows from itself (its
names are hidden from readers while banned, but it can still remove them before an unban). A held or removed comment, or one whose
author is banned, is not listed (listing it would tell this person about moderation of someone
else's comment); its name shows nowhere while hidden, and it comes back into the list if it shows
again. Its row stays stored, as today (§7).

**The endpoint.** `GET /v1/comments/mentions?cursor=<opaque>`.
- Auth: the Messages session (`auth.Need{Banned: true}`: a banned account can still find and remove
  its name, as `DELETE …/mention` allows). The account is the session's only; there is no account
  parameter, so it can list nobody else's.
- Answer: `{"mentions": [{"comment_id", "host", "author_handle", "created_at"}], "cursor": "…"|null,
  "count": n}`. `count` (every listed mention) only on the first page. Page size 50
  (`FixedChoices`). Keyset paging on `(c.created_at, c.id)` descending; the cursor is that pair,
  base64url, checked on read (a bad cursor: 400).
- Query: `comment_mentions m JOIN comments c … WHERE m.account_id = $session` plus the
  `attachMentions` filters; the existing index `comment_mentions_account` serves it.
- Limits: the comments read limiter, per account. The answer carries no names (only the author's
  public handle), no page address, no body.

**Client.** `MessagesService.namesInComments(cursor:)` → the engine's signed read (bound to the
account that opened the list, as every comment write now is); `PassportNamesModel` (FeatureUI,
`@Observable`) owns the rows, the paging and the removals; the view is SwiftUI (a low-frequency
screen). Signposts: `commentsNamesList` (open to first rows), `commentsNamesPage` (a next page,
failures included) and the existing `commentsMentionRemove`.

**Tests.** Server: own rows only, paging and cursor, every filter (block either way, banned author
or root author, expired root, held/removed/deleted comment, gone account), banned session reads,
no session 401, bad cursor 400. FeatureUI: an older server's 404 hides the row. Engine: account binding, a Sign Out mid-read. FeatureUI: model states
(loading, empty, failed, paging, a removal and its failure, and a removal whose comment was deleted
or hidden between the list's load and the swipe: the row goes and no error shows). UI: open the list, remove a name, open
a comment; captures on every matrix row, Duo inner included.

### 1.5 A tap on a mention, and the person card

The mention is a button, as the author's username is (`SiteCommentsModel.authorTap`), with the same
rules: signed out, the sign-in first; this phone still setting up, the Passport; one's own mention,
one's own Passport; someone else's, the **person card** from the mention's account id and current
username (the answer carries both), and the phone's own lists, with no request. The card shows what
it shows for a commenter: `@robin`, and Add, Requested, Accept, or Message; for a friend of the
reader, the name the reader's phone knows. **The card never shows the name the comment carries:**
that is the writer's words about the person, not the person's own. Not a button on a deleted or
pending comment, for a banned reader, or in a window without Messages.

The reader's own mention looks like any other: semibold in the accent, with no wash behind it,
as a group mention of you (owner, 2026-12-10: "keep the styling except the highlighted part";
dev's `mention-no-wash`).

### 1.6 The field

The strip and its rows are the chat's. A pick inserts the friend's **name** as one token (their
`@handle` when they have no name), then a space; the field draws it as a mention. Tokens keep the
chat's editing behavior (one unit, Backspace removes it whole, the caret never rests inside).

**The recipients** are the tokens in the field: one token per person, each still an eligible
friend (section 1), not at the 24-hour limit (2.3), at most 5. The strip leaves out a friend
already in the field and a friend at the limit, and stops offering at 5.

**A name never goes out as plain text.** The shared controller's chat behavior drops a token's
attribute and leaves its words when a run is altered; the comment field instead keeps every name
bound to its token:

- An edit that touches part of a token (a selection across it, a replacement) is widened to the
  whole token first: a token is never cut.
- Copy and Cut from the comment field put each token on the pasteboard as `@handle`; Paste into it
  is plain text. So the field never hands a name to the pasteboard.
- Undo and Redo restore tokens with their attributes (the text storage's own undo); a failed or
  refused post brings the draft back with its tokens (`ComposerMessage` keeps the raw text and its
  mentions).
- Any run that still loses its token, a second token for one person, and a token whose person
  stops being eligible while the draft is open (a block, the friend list changed) is replaced by
  the plain words `@handle` at once.

**Serializing at Post.** Each token becomes `@` + the friend's current handle, with its range and
the name the token shows: no `name` member when the friend has no profile name or the name fails
1.1's name rules (never the handle as a name). Protocol §8's
boundary is asymmetric: before the `@`, a letter, a digit, `.` or `_` continues a handle; after the
handle, a letter, a digit or `_` does, and so does a `.` followed by one (`@robin.garcia` is another
handle). Where a token touches such a character or such a `.` (or another token), one space is put
between them, so every `@handle` stands at handle boundaries. Then the text is run
through the link parser the server mirrors (`CommentLinks`); where a link would swallow an
`@handle` (a pasted address ending in `/` or `=` right before a token), one space goes before the
`@` too. The counter and the
500-scalar and 2,000-byte limits count this serialized text, not the names on screen.

**The one exception to "what you see is who is told":** the set shown at Post is frozen (2.2); a
person in it can still be dropped before the card goes, for safety only (blocked or no longer a
friend in the seconds the post takes, or not in the server's stored `mentions`). Nobody outside
the frozen set is ever told.

## 2. How the friend is notified (D2)

A card in the end-to-end encrypted DM, `notify` `normal`. **No server mention push and no server
record of the alert.** The server stores the public mention with the comment (section 1, D1); the
card is a separate, encrypted message it cannot read. Old builds already understand the card.

### 2.1 The body

The existing comment card, plus one optional member old builds ignore (protocol §9: unknown
members are ignored):

```json
{"t": "card",
 "url": "https://plainbrowser.com/c#nytimes.com/<comment id>",
 "title": "nytimes.com", "handle": "ana", "caption": "<the comment's text as the server stored it>",
 "mention": {"page": "https://www.nytimes.com/2026/12/09/tech/x.html"}}
```

- `caption` is the stored body (its words hold `@robin`, never the name); the tap reads the real
  comment by id.
- `mention` (object, optional): its presence says "this card tells you that you were mentioned".
- `page` (optional string): **the exact page, shown above the field and sent unless the writer
  removes it** (D3). While the draft holds at least one mention, a capsule above the field, in the
  reply capsule's style, shows the exact address that will be sent (scheme left out, everything else
  as sent, `www.` and the query included, wrapping to at most 3 lines in footnote) with `xmark` to
  leave it out. An address too long to show whole in 3 lines at the current width and text size is
  never sent (no capsule; the friend gets the site's home): nothing leaves unseen. Kept: `page` is
  the tab's address as Send in Plain would send it (`LinkTracking.cleaned(_, for: .sharing)`, no
  fragment, no user name or password), **`https` only**, at most 2,048 bytes, and its
  `CommentHost.key` equal to the comment's host; with Reader open, the article's address. The
  capsule's string is the `page`: fixed when the capsule first shows and re-fixed only when the tab
  commits a new address (the capsule then crossfades), and Post sends exactly the string on screen.
  A private tab never gives a `page` (Site Comments has no private thread). Removed, or failing any
  rule: no `page`, and the friend opens `https://<host>/`. No capsule when the page fails a rule. A
  reply shows both capsules, the reply's first.
- **Recipient rules [app, NSE].** A card is a **mention card** only when all hold: (a) its `url`
  passes `SiteCommentLink.target`; (b) `mention` is an object; (c) the conversation is a **DM**,
  accepted, not a request either way, and the sender is not blocked. Anything else, a group
  included, is an ordinary comment card. `page` is used only when the recipient can verify it: a
  string, `https`, at most 2,048 bytes, no user name or password, no fragment, and its
  `CommentHost.key` equal to the card's host; otherwise it is ignored and the card stays a mention
  card on the host root. The recipient never fetches anything to check it. A wrong type inside
  `mention` never makes the body `malformed` (§9's JSON rules still apply to the whole body).
- **What the sender can fake:** a friend can send a mention card for a comment that does not
  mention you; they could write you anything in that chat already. The tap never trusts the
  caption: the sheet loads the real comment by id.
- **`notify` `normal`**, never `ping` (in a DM `ping` changes nothing and would tell the server
  "this is a mention or a reply").
- **One card per recipient per comment.** **Both sides see it** in the DM (the author's copy is a
  sent message, unsendable within 2 minutes as any message).

### 2.2 Delivery that survives the sheet, a crash and a lost answer

The sheet's model owns only the composing. The **Messages engine** owns delivery, through one
local table in the Messages database (an app storage migration):

```
comment_mention (comment_id, host, page, created_at, last_attempt_at,
                 recipient_account, client_id, state,
                 primary key (comment_id, recipient_account))
  state: waiting ⇄ idle;  waiting → queued;  any but queued → cancelled;  queued → unsent
```

`waiting`: a post of this comment may have landed and is not reconciled. `idle`: the last word was
"not there" (a refusal, or `not_found`). `cancelled`: removed for safety or left out at a retry.
`queued`: its card is in the outbox. `unsent`: the comment was deleted within 2 minutes of its
post and the card taken back (D5, step 5). Every state but `queued` and `unsent` is rearmed when a later Post of the same
comment id includes that person again.

1. **At Post, the recipients freeze.** Before the post is sent, the model hands the engine the
   comment id (the post's retry key, reused by Try Again), the host, the kept page and the
   recipients the field showed (1.6). The engine **upserts** one row per recipient: an existing row
   is the reservation, keyed by `(comment_id, recipient_account)`; unless `queued` or `unsent` it
   takes this Post's `page` and `last_attempt_at` and goes `waiting`; a new one is `waiting` with
   no `client_id` yet. The reservation is not the message: a card's `client_id` (a UUIDv7, which
   the server refuses after 30 days and the NSE after 7) is minted only when the card first enters
   the outbox (step 2), so a card that leaves days after Post is as fresh as any message. A
   recipient no longer in the field's set at a retry is `cancelled`. Try Again reuses the id only
   with the same draft (today's rule); an edited draft posts under a new id. The draft's words are
   never written down.
2. **On the server's answer** (`201`, or a retry's `201` with the stored comment), in one
   transaction, each `waiting` row is checked for **safety only**: still a friend, not blocked by
   you, and **in the answer's `mentions`**. An answer without the member (an older server)
   authorizes **no** card: every row is `cancelled`, since the server stored no mention and readers
   see plain words. (The field offers mentions only while the thread's last answer carried
   `mentions: true` at its top level, so this happens only when an older server answers the Post.)
   A row that
   fails is `cancelled`; nobody is added or promoted. Each row that passes becomes
   one outbox card (`queued`). The recheck (the reservation still `waiting`, still eligible, no
   retraction of the comment, not cleared), the fresh `client_id`, the outbox row and `queued`
   commit in **one** transaction, so a Clear History and Data or a confirmed Delete in between
   sends nothing. While a Delete of the comment is still pending (`deleting`), the reservation
   stays `waiting` and nothing is sent; a confirmed Delete cancels it. The card carries the
   reservation's `page` as that transaction finds it; a card built from another page is not
   stored. From then on the row keeps that `client_id`: an outbox row already holding it is
   never added twice, and the recipient's replay record drops a repeat. The card goes in without
   touching the DM's saved draft. The reservations are written before the post is sent: if that
   write fails, the post is not sent and fails with today's line (a name is never published
   without its notification work). The same write marks the rows as possibly sent, before the
   request leaves, so an answer that is lost is never forgotten even when nothing can be written
   after it. The post goes only as the account that tapped Post: a draft that reaches Messages
   once another account (or none) is signed in is refused before anything is written, and its
   request is signed only as that account (code rounds 5 and 6).
3. **A refusal** (any `4xx` the post's failure lines name) of a post whose id never had an unknown
   outcome, with no other post of that id on its way: the rows go `idle`. After an unknown
   outcome, a refusal of the retry leaves them `waiting` and step 4 decides.
4. **An unknown outcome** (killed, answer lost, offline, sheet closed): the rows stay `waiting`.
   When the engine next runs online with no post of that id in flight, it asks `one(comment_id,
   host)`: found and written by this account → step 2 with the returned comment; `not_found` once
   `last_attempt_at` is over 10 minutes old → `idle` (younger: asked again at the next run, and at
   least every 10 minutes while online); a failed read → next run. `waiting` rows have **no
   expiry**. A late card must not wake anyone: a card whose comment id (UUIDv7) is over 24 hours old
   shows as a **passive, silent** row. The DM is resolved from `recipient_account` at step 2. Rows
   past 24 hours in `queued`, `cancelled` or `unsent` are pruned; `idle` rows from an earlier app
   run are deleted at the engine's start. Delete Account, Sign Out and Clear History and Data
   remove the table's rows.
5. **Deleting the comment (D5).** The window is measured from the **comment's own time** (its id's
   UUIDv7 time, chosen on the author's phone at Post) to the **Delete tap**, on the same clock.
   A tap within 2 minutes writes a local `comment_retraction (comment_id, host, tapped_at, phase)`
   row **before** the `DELETE` is sent, kept 24 hours (the recipients' unsend window). The
   **engine** then owns that delete, not the sheet, so the cards follow what really happens to
   the comment whatever happens to the sheet or the app:
   - **Not sent:** when the **first** request never left the phone (offline: the system reports no
     connection, no host or no route before anything was sent), the delete failed for certain, as
     for any comment today: the row ends, the comment comes back with "Couldn't delete.", the
     cards stay. Every Delete, with mentions or without, behaves the same when offline.
   - **`deleting`:** the engine sends `DELETE /v1/comments/{id}` and, after an **unknown** outcome
     (the request may have reached the server: a timeout, a connection lost mid-request, a lost
     answer, a server error, the app killed), sends it again at each run online until it gets a
     definite answer; the row lives until then, past 24 hours if it must (the unsends are then
     skipped: recipients no longer accept them). The route answers `204` to a repeat and to a
     comment already gone, so a retry is safe, and an earlier request still in flight can only end
     the same way. A public read of the comment is never taken as the answer (a held comment reads
     as absent; a present one may yet be deleted by a request in flight). `204` → `confirmed`.
     Each `DELETE`'s time (`last_sent_at`) is written before the request leaves, so a kill
     mid-request never leaves an older time for `/mine` to settle against.
   - **A refusal** (`403`, `account_banned`, a session error) **of the first request** is definite:
     the comment is still there, the row ends, the cards stay, and an open thread puts the comment
     back with "Couldn't delete." (today's line). **After an unknown outcome**, a refusal or a
     request that never left proves nothing (the lost request may have deleted it). The engine
     then asks the server about its own comment, `GET /v1/comments/{id}/mine` (signed in, works
     while banned, `{"present": bool}`: true while the row is this account's, not "deleted" and
     still has its words, so a Delete of a held comment reads false; false for anyone else's), no sooner than 10 minutes
     after the last `DELETE` left (so none is still in flight): `false` → `confirmed`; `true` → the
     delete did not happen and is refused now: the row ends, the cards stay, an open thread puts
     the comment back with "Couldn't delete."; a failure (offline, a session that cannot be
     renewed) → asked again at the next run online; Sign Out ends the row.
   - **What the writer sees meanwhile:** the comment leaves the list at once, as today, and an open
     or reopened thread keeps hiding it while its row is `deleting` (a fresh read may still list
     it). An unknown outcome shows no "Couldn't delete.": the delete may have happened, and if not,
     it will (the writer asked for it and nothing has refused it). Only a refusal, or a request
     that never left, brings the comment back. (A Delete outside the window keeps today's
     behaviour, which shows "Couldn't delete." after an unknown outcome too although the delete may
     have happened; giving every Delete this pending state is a follow-up for the Site Comments
     owner, not this lane.)
   - **`confirmed`:** take back every **mention card** (a card with `mention`, never an ordinary
     comment card sent with Send in Messages) from this account whose `url` names this comment,
     through the existing `MessagesEngine.unsend` path: it drops a card that never left the outbox
     and, for one whose upload may have landed (its answer lost), keeps retrying it to learn its
     `seq` and then sends the `unsend`. The decision was made at the tap, so the `unsend` may leave
     after the 2 minutes; recipients accept an `unsend` for 24 hours (protocol §9), and the
     sender's 2-minute rule gains this one exception (protocol change, build step 6). While the row
     lives, a mention card of that comment from this account that reaches this device later (a self
     copy from another device of the account) is taken back the same way on arrival. A self copy arriving after the take-back was done reopens it first. Its
     `comment_mention` rows: `queued` → `unsent`; `waiting` and `idle` → `cancelled`. An unsend
     that fails is shown as any failed unsend in the DM. The take-back is done (`unsends_done`)
     only once every card's unsend is stored or definitely refused (gone, already unsent, past its
     window); a failed read or write leaves it owed for the next upkeep.

   **Moderation does not change the outcome:** a Delete tapped within 2 minutes that leaves the
   comment gone takes the cards back even if moderation held it in between. Why: the writer's
   intent is "take this back", exactly what Unsend means in Messages within the same 2 minutes;
   moderation keeps its own copy (the report's `body_copy` and `mentions_copy`), and the friend's
   card would open to "This comment is no longer here." anyway. A tap after 2 minutes takes back
   nothing (the friend keeps the card, as any message); neither does a hold or removal with no
   Delete. Sign Out, Delete Account and Clear History and Data end the rows (the account's
   messages leave this device with them). A device that never held a card and never gets its self
   copy within 24 hours cannot take it back.

### 2.3 The 24-hour limit is a local throttle

The count of mention cards to one friend in the last 24 hours is this device's `waiting` rows
(other comments' only; each counts once, as it has no card yet) plus the union, **by
`client_id`**, of its `queued` and `unsent` rows and the mention cards from this account it holds
in that DM, so a card counts once. Never `idle` or `cancelled`.
A comment's own rows are its reservations. The count is read off the main thread when the field
takes focus, refreshed after each post and each change to the DM, and read once more, awaited, at
Post before the rows freeze; a friend over the limit then becomes plain `@handle` (the field
restyles first). Approximate by design: it bounds an honest client's slips, not an attacker.

## 3. The notification and the tap

**The row (NSE, `NotificationPlan`).** Title the sender's shown name. Body `Mentioned you on
nytimes.com: “<first line of the caption>”`, clipped as rows are (`maxBodyScalars`); without a
caption `Mentioned you on nytimes.com`. **Not** marked `mentionsCurrentUser` (it could pass a Focus
or summary where an ordinary DM would not). Its own category, `msg.cm`, **with no inline Reply**
(under "Mentioned you on …" a Reply field reads as a public reply). Its
`hiddenPreviewsBodyPlaceholder` is `msg`'s. **Only an unredacted mention row** carries, in
`userInfo` (local only): the conversation id and message id, the account id the row was made for,
and `plain.cm` = `<host>/<comment id>`. **Never the page:** Notification Center keeps a row's
`userInfo` outside Plain's encrypted store, and the tap reads the page from the stored card anyway.
Every redacted or degraded row carries none of them and is category `msg`, so it can only open the
chat.

| Case | Row |
|---|---|
| Chat with the author muted | Nothing (the server pushes nothing for a muted DM); the card waits in the chat |
| Author blocked (either way) | Nothing: no envelope arrives |
| Show Previews off, or the NSE cannot verify | "New message"; a tap opens the chat |
| Hide Media on that chat | "Link", category `msg`; a tap opens the chat |
| The message is hidden | "Hidden message" |
| A group, a request, or no valid comment link | The ordinary card row ("Sent a link") |
| Build before this one | "Sent a link"; the card's tap opens the thread at the comment |
| Plain is in front | No row; the card arrives in the chat |
| The card was taken back (D5) before it arrived | Nothing new: the existing unsend rule removes the row and the card |

**A tap on a mention row:**

1. `MessagesNotifications` reads the row's `userInfo`. Only `msg.cm` with a valid `plain.cm` takes
   this path; anything else opens the chat.
2. **The tap is owned at once.** `AppServices` takes a **pending route** holding only ids (account,
   conversation, message, `plain.cm`); a newer tap replaces it. **The account first:** once the
   account state has loaded, a signed-out phone or another account than the row's takes the chat
   path (Messages, or the Passport), with no catch-up; a sign-out or account switch after that
   cancels the route. Then a **fresh catch-up made after the tap** (queue, settings, block list),
   `NotificationChoices.openWait` (10 s); past it or on a failure, "unknown". Waiting for the window
   has no deadline. Each source must finish a full pass that began after the tap; a failure, a
   list that kept changing, or a settings record left unread (a newer Plain's, or unreadable)
   counts as a failure. The route is cancelled if Plain goes to the background or the person starts
   something else first: anything started after the tap counts, while the saved tabs load too, and
   what the window shows is taken in the turn it becomes ready, never later. It goes to the front
   window when it runs.
3. **Revalidate before touching the screen, and again in the opening turn.** The route looks the
   message up in the store: the same account; the message exists, is not unsent, hidden or covered
   by Hide Media; it is a mention card by 2.1's rules with this `plain.cm`; the DM is still
   accepted; the sender is not blocked. Only then do covers go and the mode change run; the same
   check runs again synchronously in the turn that opens the tab. All true → the tab with the
   **stored** card's host, comment and page. Missing after the catch-up, anything false, or
   "unknown" → the chat path at once (the chat, else Messages, or the Passport), without leaving the
   private side. The chat path is the route's own: it waits (`openWait`) for the window and for the
   chat to arrive, under the same cancellation, and checks again in the turn that opens the chat,
   after a sheet gave way. The card is looked up at a known count of its chat's message changes. If the chat
   changes before the opening turn (an unsend, a delete), the card is looked up again, at most
   `FixedChoices.commentMentionRelookups` (3) times, then the chat path. The opening turn also needs
   the count unchanged. A route cancelled before its opening turn (a newer tap, the background)
   does nothing in that turn, not even the chat path.
4. Whatever covers the window gives way (a sheet, the gallery, the Messages surface).
5. **A regular tab** loads the page as content arriving from outside Plain:
   `tabForArrivingContent(private: false)` (fills the window's own fallback tab, else a new tab).
   No opener. From the private side the window changes to the regular side first
   (`Motion.modeChange`).
6. Over it, `showSiteComments(host:openAt:)` (the sheet only) with one `one` read and the
   shared-comment behavior (scrolled to it, accent 12 % for 1 s then faded, VoiceOver focus on it; a
   reply under its parent with its sub-thread opened). The reader's own mention is drawn as any
   mention, with no wash (1.5).
7. **Nothing is marked read** (read marking is positional; see "not built yet").

The **card in the chat**: today's tap, plus the page, only for a **mention card** (2.1's
recipient rules, (a) to (c) all hold: a DM, accepted, not a request, sender not blocked) with a
valid stored `page`; a comment card in a group or a request ignores `page`. The child tab then
loads the page instead of `https://<host>/`, the current tab as its opener. From the private side, the
mode change first and no opener.

| What the tap meets | Result |
|---|---|
| Comment visible | Sheet at the comment, highlighted, your name drawn as a mention (no wash) |
| You removed your name earlier | Sheet at the comment; the words `@yourhandle`, plain |
| Deleted, expired, held, removed, author banned | Thread at the top with "This comment is no longer here." |
| Host `off`, opted out, global off | That off state alone |
| Offline at the tap | The chat path |
| The network drops after the check | "You're offline." / "Site Comments couldn't load." with Try Again |
| The page moved, redirects, 404s | The tab shows what the site serves; the sheet stays on the card's host |
| Wide layouts (Duo inner, iPad) | The centered form sheet; the page as a tab of its own, alone in the window, as any new tab from a split (docs/state-rules.md, "A split's focused pane"); a split stays an entry with both halves untouched (lead, 2026-12-11) |
| Several windows (iPad) | The front window when the route runs |
| Cold start | The route runs once the saved tabs' restore has ended, with them or without (a failed read: the window's fallback tab takes the page) |
| Signed out, or another account | The chat path |

## 4. Abuse and safety

- **Friends only, enforced by the server.** A stranger cannot mention anyone; a modified client
  cannot store a mention of a non-friend. `@robin` typed by anyone is plain words that notify
  nobody.
- **Limits:** at most 5 mentions a comment (server and phone); at most 5 mention cards to one
  friend in 24 hours (phone, approximate); comments' existing posting limits bound how many
  mentions anyone can publish (5 comments an hour for a new account, 30 after).
- **A modified client** can send mention cards in a DM as fast as any DM (30 a minute), only to
  friends; it can put other words in a friend's mention name (1.3). Remedies: mute, Block, Report,
  Remove My Name.
- **Blocked:** someone you blocked is never offered and the server drops the mention; a block
  either way deletes existing mentions between the two for good (1.2). **The writer may infer a
  block** when a mention they picked shows plain in their posted comment: accepted, because the
  blocked person's name must never show under the blocker's will, and the same plain result also
  comes from a ban, a deleted account, a rename in the moment, or Remove My Name.
- **Moderation:** a report keeps `body_copy` as today (the words, with `@robin`) and adds
  `mentions_copy`: a snapshot of every stored mention of the comment, shown or hidden (account id,
  the handle then, range, name), kept as long as the report. So a spoofed name keeps the account it
  targeted after the row goes (Remove My Name, a block, Delete Account). The owner holds, removes or
  bans as today. `plain-server comments show` prints the stored mentions (handle, account, range,
  the name shown); `reports show` and the report alert print the snapshot (account id, handle then, range, name), so a spoofed name and
  the account it targeted stay visible after Remove My Name or a block.
- **Harassment by mention:** the friend's remedies are Remove My Name, Report, Block (which also
  hides the mention).
- **Muted:** muting the chat with that friend silences their mentions' alerts; the card still lands.

## 5. Strings, states, motion, signposts, accessibility

**Strings** (four new):

| Where | Text |
|---|---|
| Notification body | `Mentioned you on nytimes.com: “<first line>”`; without a caption `Mentioned you on nytimes.com` |
| Page capsule | the whole address to be sent, scheme left out, no label; VoiceOver "Page, " and the address |
| Page capsule's `xmark` (VoiceOver) | "Leave Out Page" |
| Comment menu, for a mentioned reader | "Remove My Name" (`person.crop.circle.badge.minus`) |

Everything else exists. No toast, no "Robin will be notified" line, no counter.

**States (the comment field):**

| State | Shows |
|---|---|
| Signed in, `@` at a word start, eligible friends match | The strip above the field |
| No friends, signed out, banned, read-only, posting | No strip |
| 5 people mentioned | `@` opens nothing more |
| A friend at the daily limit | Left out of the strip |
| A token's person stops being eligible | The token becomes the plain words `@handle` |
| At least one mention, the page passes 2.1's rules | The page capsule above the field |
| Page capsule removed | Gone for this draft; back with the next draft |
| Post failed or refused | The draft comes back with its words and tokens; nothing sent |
| Post accepted | The comment shows with the stored mentions; each card shows in its DM |

**States (a comment in the thread):** a mention shows as a mention only while the server returns
it; "Remove My Name" is in the menu only for a signed-in reader whose account is in the comment's
`mentions`, on a visible comment.

**Motion** (`docs/ui-motion.md`, nothing new): the strip opens and closes as in a chat (height and
opacity on `Motion.content`, rows on `Motion.quick`; Reduce Motion a crossfade). A pick: no
animation. The page capsule comes and goes as the reply capsule (`Motion.quick`, a fade; the list
gives the room on `Motion.content`). Remove My Name: the mention's look crossfades to plain words
(`Motion.crossfadeDuration`), the row's height does not change (the words are no longer than
before or the row reflows once, on `Motion.content`). The tap's arrival: the new tab as arriving
content, then the sheet, then the shared-comment hold; from the private side `Motion.modeChange`
first. No haptic for a pick; `success` on the post as today.

**Signposts:** `comments.mention.suggest`, `comments.mention.pick`, `comments.mention.send` (the
post's answer to every card in the outbox; message: count), `comments.mention.open` (the tap to the
comment on screen; message `notification` or `card`, and `found`, `gone`, `off` or `chat`),
`comments.mention.remove` (the menu tap to the server's answer), `comments.mention.unsend` (the
Delete's answer to every unsend queued; message: count), `comments.mention.leaveOutPage` (event:
the page capsule's `xmark` took the page out of the draft).

**Accessibility:** the strip as in a chat. A mention in a comment is its own element: its label is
the name, its trait a button, its hint the chat's mention hint; the comment's label reads the name
in place. After a tap, VoiceOver focus lands on the comment. Dynamic Type throughout.

**The field becomes UIKit.** Tokens are attributes in a `UITextView`'s text storage. The comments
field becomes a `UIViewRepresentable` around the mention machinery extracted from
`ChatComposerView+Mentions` into one shared controller (strip, query, pick, unit Backspace, caret
snap, keys), used by the chat and the comment field. Both insert names; the comment field
serializes tokens as `@handle` with ranges. Not a second mention UI. The field keeps today's
behavior: prompt, growth to 5 lines or a quarter of the sheet, Return rules, disabled while
posting, the counter, the large detent on focus.

## 6. Limits, state machine, edge cases, build plan

### Limits

| Limit | Value | Enforced by | Why |
|---|---|---|---|
| Mentions per comment | 5 | phone, server | A comment to more is a broadcast; Send in Messages exists |
| Mention cards to one friend in 24 h | 5 | phone, approximate | Bounds one friend's mentions; above it the comment still posts |
| Who can be mentioned | Friends: phone (active DM, not blocked by you), server (accepted both ways, both accepted in a DM, no block either way, active, not banned, not self) | both | Owner's words; only friends have a channel; a public mention of a stranger would publish a stranger's name |
| Name | 1 to 64 scalars, one line, no link; a filtered name is dropped and counted (10 a day) | server; the phone sends no name that fails a rule | The profile name's limit; the only words a sender chooses |
| Comment length | 500 scalars, 2,000 bytes of the serialized text (existing) | phone counter, server | Names on screen may be shorter or longer than the `@handle`s that go |
| Remove My Name | none | — | A privacy action is never limited |
| DM messages per sender | 30 a minute (existing) | server | Bounds a modified client's cards |
| `waiting` rows | no expiry; `not_found` after 10 min → `idle` | phone | |
| Unsend after Delete | Delete tapped within 2 minutes of the comment's own time; the unsends may leave later, within the recipients' 24 hours | phone, durable | D5 |
| `page` length | 2,048 bytes | phone | The card `url`'s own limit |

New `FixedChoices`: `commentMentionsPerComment = 5`, `commentMentionsPerFriendPerDay = 5`,
`commentMentionWindow = 24 h`, `commentMentionUnknownAfter = 10 min`, each with its reason. Server
constants: `maxMentions = 5`, `mentionNameScalars = 64`.

### State machine

```
Author's phone (sheet)
  Draft ──@──▶ Strip ──pick──▶ Draft(name tokens)        typed text: always plain
  Token ──friend no longer eligible──▶ plain @handle
  Draft ──Post / Try Again──▶ engine upserts frozen rows ──▶ POST {body with @handles, mentions}
Server
  POST ──structural fault──▶ 400 malformed
       ──▶ store comment; per mention: eligible ──▶ row   ·   not eligible ──▶ dropped (words stay)
       ──▶ 201 with stored mentions
  POST ──filtered name──▶ name dropped, mention_name_dropped +1 · counter full ──▶ every name dropped
  Read ──▶ mentions shown unless: account banned · block either way (until deleted)
  DELETE …/mention (the mentioned account) ──▶ row gone, 204 (also when none)
  Block or unblock either way ──▶ the rows between the two deleted
Author's phone (engine)
  waiting ──201──▶ safety (friend, not blocked, in answer.mentions) ──pass──▶ queued ──▶ card
                                                                   └─fail──▶ cancelled
  waiting ──refused──▶ idle            waiting ──unknown──▶ one(id) ──▶ as 201 | idle | waiting
  Delete tap ≤ 2 min after the comment ──▶ retraction row (deleting) ──DELETE──204──▶ confirmed ──▶ unsend each
                                          ├─refused──▶ ended (comment back, cards stay)
                                          ├─not sent─▶ ended (comment back, "Couldn't delete.")   [first request only]
                                          ├─refused after unknown─▶ GET …/mine: false ▶ confirmed · true ▶ ended
                                          └─unknown──▶ DELETE again at each run online, until 204 or refused
                                          mention card (and late self copies, 24 h); rows ──▶ unsent / cancelled
Friend's device
  Envelope ──▶ NSE: DM accepted ∧ valid link ∧ mention ──▶ mention row (msg.cm) | other rows
  Tap ──▶ pending route ──▶ account check ──▶ fresh catch-up ──▶ check ──fail──▶ chat path
                                                              └─pass──▶ covers, mode ──▶ check ──▶ tab + sheet
  Thread ──menu──▶ Remove My Name ──▶ plain @handle for everyone
```

### Edge cases (each row becomes a test)

| # | Case | Expected | Test |
|---|---|---|---|
| 1 | `@` after a letter (`ana@x.com`) | No strip | unit, `MentionSuggestions` |
| 2 | Signed out / no friends | No strip | unit |
| 3 | Strip lists active-DM friends; not self, blocked by you, pending, group-only | As listed | unit, friend filter |
| 4 | Pick inserts the name as one token, then a space; Backspace removes it whole; a friend without a name inserts `@handle` | As in a chat | unit, shared controller |
| 4a | Selection across part of a token, then typing or Paste | The edit covers the whole token | unit |
| 4b | Copy or Cut of a draft with a token | Pasteboard holds `@handle` | unit |
| 4c | Undo after deleting a token; failed post restored | The token comes back as a token | unit |
| 4d | Token followed by `s`; `See.` or `x` right before a token; two tokens side by side | Serialized with a space between; all stay mentions | unit, server |
| 4e | Friend's name with a link, a line break or over 64 scalars | Sent with no name; readers see `@handle` | unit |
| 5 | Typed `@robin` or typed "Robin García" | Plain words, no mention, no card | unit, serializer + server |
| 6 | Token's person blocked or unfriended while composing | Token becomes plain `@handle`; never the name as plain text | unit |
| 7 | Serialize: tokens → `@handle` + UTF-16 ranges + names; leading spaces, emoji and accents before a token | Ranges spell the handles once the server's trim moves them | unit, server |
| 7a | Short names, long handles near 500 scalars | The counter counts the serialized text; Post refuses past it | unit |
| 8 | 6 friends picked | The strip stops at 5 | unit |
| 9 | Friend at 5 cards in 24 h | Left out of the strip | engine |
| 10 | Same friend twice | The strip leaves out a friend already in the field; a second token by any path becomes `@handle` | unit |
| 10a | Fifth card to a friend today | Its own row does not count against it; the card goes | engine |
| 10b | First friend blocked before the answer | Four cards; nobody promoted | engine |
| 10c | Try Again after a refusal, same draft | Same rows (reservations); no `client_id` until a card is queued | engine |
| 10d | A reservation reconciled 8 days after Post | The card gets a fresh `client_id` at enqueue; the server and the NSE accept it | engine |
| 10e | Clear History and Data or a confirmed Delete between the answer and the enqueue | Nothing sent | engine |
| 10f | The recipient's DM has a saved draft when the card goes in | The draft stays | engine |
| 10g | The reservation write fails at Post | The post is not sent; today's failure line | engine, model |
| 11 | Friend's handle renamed between pick and Post | Serialized with the current handle; if the server's differs, mention dropped, words stay, no card | unit, server, engine |
| 12 | Post refused | Rows `idle`, no card | engine |
| 13 | Post offline, Try Again succeeds | Cards once | engine |
| 14 | App killed before the answer | Next run: `one` finds it, cards follow its mentions | engine, fake client |
| 15 | `not_found` after 10 min | Rows `idle` | engine |
| 15a | Then Try Again succeeds with the same id | Rows rearmed, cards once | engine |
| 15b | Author away two weeks with a `waiting` row | Reconciled; card goes | engine |
| 15c | `idle` rows from an earlier run | Deleted at engine start | engine |
| 15d | Card whose comment id is over 24 h old | Passive, silent row | NSE plan unit |
| 15e | Page removed before Try Again | No row sends a page | engine |
| 15f | Refusal of a retry after an unknown outcome | Rows stay `waiting` | engine |
| 15g | Count: a card and its row | Counted once | engine |
| 16 | Answer lost, retry returns the stored comment | One card per recipient | engine |
| 17 | Sheet closed while posting | Delivery continues | engine |
| 18 | Answer's `mentions` lacks a frozen recipient | That row `cancelled` | engine |
| 18a | Answer without `mentions` (an older server) | No card; every row `cancelled` (2.2 step 2) | engine |
| 19 | Card body | `url`, `caption` = stored body, `mention.page` as kept | unit, encoder |
| 20 | Page capsule removed; other host key; `http`; over 2,048 bytes; too long for 3 lines | No `page`; no capsule when it fails a rule | unit, model |
| 20a | The tab commits a new address while the capsule shows | Crossfade; Post sends the string on screen | model |
| 21 | Reader open | `page` = the article's address | unit |
| 22 | Recipient: `mention` not an object / `page` wrong | Ordinary card / mention card on the host root; not `malformed` | MessagesCore fixture |
| 23 | Duplicate member in the body | `malformed` | fixture |
| 24 | Mention body in a group or a request | Ordinary card and row | NSE plan unit |
| 25 | NSE row | "Mentioned you on <host>: “…”", `msg.cm`, `userInfo` | NSE plan unit |
| 26 | Previews off, Hide Media, hidden, unverifiable | Redacted rows; tap opens the chat | NSE plan unit |
| 27 | `notify` | `normal` | engine |
| 28 | Tap after Unsend, Hide, Hide Media, Block, sign-out | Chat path | app route unit |
| 29 | Tap before the message is stored | Waits, then the tab | app route unit |
| 30 | Tap, warm | Regular tab on the page, sheet at the comment, hold, own mention drawn as a mention | UI test |
| 31 | Tap, cold launch, slow window and engine | The route opens when ready; restore does not replace it | UI test |
| 31a | Warm tap, old catch-up | A fresh catch-up first | app route unit |
| 31b | Message absent after catch-up, or offline | Chat path at once | app route unit |
| 31c | One tab made by a mention tap | The arriving tab; the sheet only | unit, route |
| 31d | Tap from the private side, check fails | Chat path; stays private | app route unit |
| 31e | Backgrounded or another action before the route runs | Cancelled | app route unit |
| 31f | Signed out or another account at the tap | Chat path, no catch-up | app route unit |
| 31g | Redacted rows; any mention row | Redacted: no `plain.cm`, `msg`; no row ever holds the page | NSE plan unit |
| 32 | Tap from the private side | Mode change, regular tab | UI test |
| 33 | Tap with a sheet, gallery or Messages up | They give way | UI test |
| 34 | Fallback tab / a user's empty tab on screen | Filled / new tab | unit, route |
| 35 | Comment gone | Notice above the thread | existing + route |
| 36 | Host off / opted out / global off | That state | existing |
| 37 | Reply mentioned | Under its parent | existing + route |
| 38 | Page redirects to another host | Sheet stays on the card's host | unit, route |
| 39 | Nothing marked read | Unread count unchanged | engine |
| 40 | Duo inner, iPad two windows | A tab of its own, the split stays an entry; front window | UI test, matrix |
| 41 | Old build receives a mention card | Comment card | fixture |
| 42 | Stored card through outbox, store, UI model, snapshot | `mention.page` kept | engine |
| 43 | Author's other devices | Self copy; counted | engine |
| 44 | Friend's key changed (held) | Card waits | existing |
| 45 | Author unsends the card | Removed on the friend's devices; the comment stays | existing |
| 46 | Delete Account, Sign Out, Clear History and Data | Local rows gone | engine |
| 47 | Server log | No host, page or name in any log line | server sentinel |
| 48 | VoiceOver | Strip, count, mention as a button, focus after the tap | UI test |
| S1 | Server: mention of a friend | Stored, answered, shown in reads with name and current handle | server, `-race` |
| S2 | Server: not friends (one-way accept, none, blocked either way, self, banned, pending handle, unknown id) | Dropped, comment stored | server |
| S3 | Server: range not `@` + current handle, inside a link, not at a boundary, `@robin.garcia` for `@robin`, a Unicode look-alike (U+017F, U+0130) | Dropped | server |
| S4 | Server: >5, duplicate account, overlap, out of bounds (incl. `s` or `l` at the int64 maximum, negative), a range in trimmed space, wrong types | 400 `malformed`, no panic | server |
| S4b | Server: bad name (empty, end spaces, >64, line feed, U+2028, U+2029, control, link) | Name dropped, post stored, counter untouched; "Robin.dev" (no link) kept | server |
| S4a | Server: body with leading spaces and a valid mention | Stored, range moved by the trim | server |
| S5 | Server: a name the word filter refuses | Mention stored without the name; `blocked_text` untouched; `mention_name_dropped` +1 | server |
| S5a | Server: `mention_name_dropped` full; a clean name | Dropped without asking the filter; post stored | server |
| S5b | Server: counter at 9; one post, a filtered name then a clean one | Both dropped; counter 10 | server |
| S5c | Server: an ineligible mention with a filtered name | Counter untouched | server |
| S6 | Server: retry of the same id with other mentions, or malformed ones, or a non-list | The stored comment and mentions; the same fault on a new id is 400 | server |
| S7 | Server: friend renames handle | Reads show the new handle | server |
| S8 | Server: friend deletes the account | Rows gone in the same transaction | server |
| S9 | Server: block either way; a mention stored while blocked (raced); unblock | Deleted; hidden by reads; deleted by the unblock, never shown again | server |
| S9a | Server: posting after either side deleted the DM (accepted rows remain) | Dropped | server |
| S10 | Server: friend banned, then unbanned | Hidden, then shown; the route still removes it while banned | server |
| S11 | Server: comment deleted (no replies / with replies), author deletes account | Rows gone; "Deleted comment" has none | server |
| S12 | Server: `DELETE …/mention` by the mentioned account; by anyone else; repeat; gone comment; every mode | Row gone / nothing / 204 each time | server |
| S13 | (Gone with the flag, owner 2026-12-11: the feature is always on) | | |
| S14 | Server: report of a comment with mentions, then Remove My Name | `body_copy` the words; `mentions_copy` keeps account, handle, range, name; `reports show`, the report alert and `comments show` print them | server |
| S15 | Server: the friend's row held by a second transaction (barrier) that deletes the account; the post waits, then runs | No row survives; no deadlock | server, `-race` |
| S16 | Server: `GET /v1/comments/{id}/mine`: own, held, deleted (with and without replies), deleted while held, someone else's, unknown, banned, signed out | true / true / false / false / false / false / works / 401 | server |
| S18 | Server: thread answers (`read`, `one`), an empty thread included | `"mentions": true` | server |
| S19 | Server: `GET /v1/comments/mentions`: own rows only, newest first, site, author's handle, time; nothing else; count on the first page; removed rows leave | As listed | server |
| S20 | Server: 53 rows | 50, then 3 with the cursor; count 53 on the first page only | server |
| S21 | Server: block either way, author or root author banned, held, removed, expired root, deleted, author gone; the account's own ban | Not listed while hidden, back when shown; gone stays gone; own ban hides nothing | server |
| S22 | Server: a banned session reads its list | 200 | server |
| S23 | Server: no session; a bad cursor; another query; two cursors | 401; 400 each | server |
| 14a | Your Name in Comments: model states (loading, empty, failed, an older server's 404, paging and its failure, a removal, its refusal, a removal of a comment deleted or hidden since the load, a tap, a stale read); the engine's read bound to the account that opened it, a Sign Out mid-read; the UI test (open, remove, open a comment) | As §1.4a says | model, engine, UI |
| S17 | Server: the comment held, or its author banned, between the comments read and the mentions read | No mentions in that answer | server |
| 49 | Reader: mention drawn, tappable; signed out → sign-in; own → Passport; other → card with `@handle`, never the comment's name | As listed | unit, model |
| 50 | Reader: own mention in any thread | Semibold accent, no wash | unit |
| 51 | Remove My Name: in the comment menu for the mentioned account; on the mention card's menu; tap → plain words | As listed | unit, model, UI test |
| 51a | Remove My Name on a sent mention card | Not offered | unit |
| 51f | The mark of a removed name: card held / chat deleted / Clear History and Data | Kept / pruned at upkeep / gone | engine |
| 51b | Card's Remove My Name: `204` / offline or server error | Item leaves the menu (`comment_mention_removed`) / "Couldn't remove your name.", item stays | model, UI test |
| 51c | Comment card in a group or a request carrying `mention.page` | Ordinary card; the tap opens the host root, `page` ignored | unit |
| 51d | A token after a pasted address ending in `/` or `=` | A space before the `@`; the mention is stored | unit |
| 51e | Friend's name with a link ("see www.x.com") or over 64 scalars; "Robin.dev" | Sent without `name` (client rule) or dropped by the server, readers see `@robin`; "Robin.dev" kept | unit, server |
| 52 | Delete tapped within 2 min of the comment: card delivered; card never uploaded; upload answer lost; self copy arriving later | Unsend / dropped from the outbox / retried for its `seq` then unsent / unsent on arrival | engine |
| 52a | Delete tapped at 1:59, `204` at 2:01 | Unsends go (decided at the tap) | engine |
| 52b | App killed after the tap, before or after the `204` | Next run online: DELETE again (`204`), then the unsends | engine |
| 52b2 | Delete tapped offline (request never left) | "Couldn't delete.", comment back, row ends, cards stay; same as a comment without mentions | engine, model |
| 52b3 | Unknown outcome, thread reopened before the repeat lands | Comment stays hidden while the row is `deleting` | model |
| 52c | Comment also sent to someone with Send in Messages | That ordinary card stays | engine |
| 52d | Delete tapped within 2 min; the comment is held before the `DELETE` runs (`204`) | Cards taken back | engine |
| 52e | DELETE refused (`account_banned`, `403`, session) | Comment back with "Couldn't delete." in an open thread; row ends; cards stay | engine, model |
| 52f | Unknown outcome (offline, lost answer, killed); later online | No "Couldn't delete."; the engine sends DELETE again until `204` or a refusal; then as 52 / 52e | engine, model |
| 52f2 | First DELETE still in flight while the retry runs | Both end `204`; cards taken back once | engine |
| 52f3 | Unknown outcome, then the retry is refused (banned, session) or never leaves | `GET …/mine` after 10 min: false → cards taken back; true → comment back, "Couldn't delete.", cards stay; failure → asked next run | engine, model |
| 52f4 | An older server answers the Post (answer without `mentions`) | No card; rows `cancelled` | engine |
| 52g | Killed in `confirmed` before the unsends | Next run: the unsends; no second DELETE | engine |
| 52h | Sign Out with a row in either phase | Rows end with the account's data | engine |
| 53 | Delete tapped after 2 min; card delivered late for an old comment; held by moderation with no Delete | Nothing taken back | engine |
| 54 | Old build reads a comment with mentions | Plain `@robin` (unknown member ignored) | fixture |

### Build plan (small steps)

1. **Server:** migration `0039_comment_mentions.sql` (provisional), post validation and storage (1.1), the read join for every
   answer, `DELETE /v1/comments/{id}/mention`, Delete Account, deleted-comment and report copy
   changes, the mentions in `plain-server` and the report alert; tests S1 to S15 with `-race`.
2. **MessagesCore:** `CardData.mention` (`page`), the parser rules (2.1), fixtures.
3. **Messages:** the comment wire's `mentions` (post and answers), the remove call; the
   `comment_mention` table and engine states (2.2), the unsend on Delete (step 5); the 24-hour
   count; `NotificationPlan` row, `msg.cm`, `userInfo`; the store lookup the tap revalidates with.
4. **FeatureUI:** the shared mention controller extracted from `ChatComposerView+Mentions` (chat
   unchanged, its tests green); the comment field as a `UIViewRepresentable`; mentions drawn in
   comments, the tap, Remove My Name; the page capsule.
5. **ShellUI / app:** the pending route; the regular tab without opener; the card tap's page.
6. Signposts, `FixedChoices`, docs (decisions, feedback, state-rules, ui-reference, protocol §9 card
   member and the `profile` sentence, notifications §8, privacy), UI tests, matrix `--quick` (`se`,
   `17`, `max`, `duo-outer`, `duo-inner`, `17-dark`, `17-ax3`), frame strips, Codex and Neon code
   rounds.

### Not built yet (and why)

- A server mention push or record of the alert (D2).
- Mentions of non-friends or group-only acquaintances: the owner's "only my friends".
- The name following the friend's renames: the server has no name of its own to follow (1.1 B).
- Removing the words `@handle` too on Remove My Name: it would rewrite someone else's comment.
- Marking the card read from the tap: read positions are per chat.
- Taking back cards after 2 minutes (D5).
- A switch to refuse mentions: mute or block the friend (D4).
- Android and Mac.

## 7. Privacy

**What each party learns when A mentions B, before and after D1:**

| Party | Before D1 (the 2026-12-09 draft) | Now |
|---|---|---|
| Readers of the thread | `@b` in A's words: a plausible association, not proof | **B's name** as A's phone knew it, tied to B's account (a tap shows `@b`), and **proof that A and B are friends** (only friends can be mentioned). Anyone can collect name and username pairs from public comments |
| Plain's server | The public text; an encrypted DM envelope A→B moments later; by inference, a likely mention | **B's name in the clear** (never before on the server), stored with the comment; an explicit record "A mentioned B on host H at time T"; that A and B were friends at Post. Still not the page, and not the card |
| Apple's push service | An encrypted push | The same |
| B | The card in the chat, the page if A kept it | The same; B can remove their name |
| The site, when B taps | B's visit to that address | The same |
| B's other friends | Nothing | Nothing beyond any reader |

**Kept:** until the comment's row goes (the author deletes it, it expires, or the author deletes
the account), B removes their name, either of them blocks the other, or B deletes the account.
Hidden from readers, but still stored, while B is banned or the comment is held or removed by
moderation. A report keeps its copy, names
included, for 90 days; longer while Plain holds the report for a safety or legal reason, and at
least 7 days after such a hold is released (moderation §9). Database history keeps about 4 weeks more (moderation §9).

**The policy changes in two places.**

1. Site Comments item, new sentences (replacing the 2026-12-09 draft's). **Approved by the owner
   as written (2026-12-10).** They are in `docs/privacy.md`, in the same merge as the feature
   (the policy describes what ships):

> When you mention a friend in a comment, everyone who reads it, Plain's server included, sees your
> friend's name and can tell that you two are friends. Only friends can be mentioned, and anyone you
> mention can remove their name from your comment. Your phone also tells them in your end-to-end
> encrypted Messages chat, with the address of the page you were on unless you remove it before
> posting. If you delete the comment within 2 minutes, that message is taken back; after that, they
> keep it.

2. Messages item (**approved by the owner as written, 2026-12-11**), the
   sentence on names ("the name and photo you show friends … end-to-end
   encrypted … Plain's server cannot [read]") gains: "A friend who mentions you in a Site Comment
   publishes your name with it, and Plain's server can read it there."

`messages-protocol.md` §9 `profile` ("Names and avatars are never sent to the server in the
clear") gains the same exception.

## 8. Owner decisions (2026-12-10)

- **D1. What the public sees:** the friend's **display name**, shown as a mention to everyone. (Not
  the draft's recommendation, plain-text `@username`.) Consequence: section 1, a server change,
  and the privacy cost in section 7.
- **D2. How the friend is told:** an encrypted chat card in the DM; no server mention push and no
  server record of the alert. Note: D1 itself needs the server to store the public mention with the
  comment (1.1); that record is public content, not a notification.
- **D3. Page address:** the exact page, shown above the comment field, sent unless the writer
  removes it.
- **D4.** Not asked; the recommendation stands: no switch to refuse mentions; mute or block.
- **D5. After the writer deletes the comment:** the card is taken back if within 2 minutes; later
  the friend keeps the copy.
- **Privacy:** the Site Comments sentences in section 7 approved as written (owner, 2026-12-10);
  the Messages item's added line approved as written (owner, 2026-12-11).
- **Q1 = yes (owner, 2026-12-11): build the "Your name in comments" list in the Passport.** Every
  comment that shows your name (site, who wrote it, when), Remove My Name on each, served only to
  your own account. Built in this lane and shipped in its one merge, with no flag (owner,
  2026-12-11: no feature ships switched off); both policy texts are in `docs/privacy.md`. The question as asked:
  "Your name in comments": D1 publishes a friend's name, and a modified client could
  mention someone without sending the card, so the person would never know. Should the Passport
  list every comment that shows your name (site, who wrote it, when) with Remove My Name on each,
  served only to your own account? **Recommended: yes**: the only way a person can find every place
  their name is published; one authenticated read of rows the server already has. Alternative: no
  list; the card and the comment's menu only (an honest writer always sends the card).

## 9. Review history

**After round 7 (2026-12-10).** The owner asked for the right behaviour, not the easiest way past a
finding. Each open finding, decided on what the user should see:

| Open finding (round 7) | Decision and why |
|---|---|
| Remove My Name unreachable for a banned friend; an unban republishes | **Hide while banned, back on unban** (1.2): a ban is reversible moderation, not anyone's choice to remove; nothing is public while hidden, and the friend can remove it once it shows. The card's menu and the route work while banned. A short-cut "ban deletes" was rejected |
| D5 recovery after an unknown or refused Delete | **The cards follow the truth about the comment** (2.2 step 5): the engine owns a Delete within the window and repeats it until a definite answer (a present comment proves nothing while a request may be in flight; round 8); an unknown outcome is shown as pending, never as "Couldn't delete."; only a refusal brings the comment back, and then the cards stay |
| D5 when moderation holds the comment between tap and `DELETE` | **Take back** when the comment ends up gone: the writer's intent is Unsend's; moderation keeps its own copy; the friend's card would show "no longer here" anyway |
| A filtered friend's name charged to the writer | **Never charged.** Dropped, shown as `@robin` in the mention look (the writer sees it in the answer); probing bounded by its own counter, after which names are dropped without asking the filter |
| Retention after moderation removal (minor) | Stated in §7 |

**Owner question (a product choice, not built):** Q1 in section 8.

| C1 | Codex, code (MessagesCore, Messages, ShellUI) | 10 blocking, 1 minor | Being fixed on `comment-mentions-fix`. Spec changes from it: the reservation is not the message (a card's `client_id` minted at enqueue, step 1); one transaction for recheck, id, outbox and `queued`; the draft kept; no post without its reservations (rows 10d to 10g) |
| 11 | Codex (Neon still out of quota) | Clear | Then the build's three spec questions, settled: row 18a now says what 2.2 says (no card without stored mentions: D1's public mention and D2's card both rest on the stored mention); the card's sender member is `handle`, as the existing comment card and the code spell it; the Remove My Name mark lives with its card (row 51f) |
| 10 | Codex (Neon still out of quota) | Codex 3 | Taken: `/mine` also requires the words (a Delete of a held comment keeps the row "removed" without them); "Robin.dev" is no link for `ParseLinks`, so it is kept and the test says so; a thread-level `"mentions": true` on `read` and `one`, so an empty thread can offer mentions |
| 9 | Codex (Neon's quota ran out until about 2026-12-16; its run returned nothing) | Codex 5 (+2 minor) | Taken: the mention read checks the comment again in its own snapshot (a held comment could show a name unbanned in between); a Delete's later refusal after a lost answer is settled by `GET /v1/comments/{id}/mine`, never taken as "still there"; an answer without `mentions` sends no card and the field offers none; serialization spaces a token from `.` + handle character; the name-rule test gives each case its own writer; the alert prints account id and range. Rejected with proof: the "literal \u201c" finding (a Go escape; the test now checks the quotes) |
| 8 | Codex and Neon in parallel, on the doc and the server code (first review of the code) | Codex 9, Neon 5 (+3 minor); 4 found by both | All taken. Server: ranges checked on the numbers as sent (an int64 overflow panicked the handler; both), U+2028 and U+2029 in names, the member kept raw so the flag off ignores any type (both), a retry answered before mention faults, the name counter checked before each name and only for eligible mentions (both), mentions in `plain-server` and the report alert (both), a broken name dropped instead of a 400, ASCII-only case folding, `.` then a handle character continues a handle. Design: a Delete that never left the phone fails as today, an unknown outcome is pending and repeated, never read back (Codex, Neon: a present comment proves nothing); hold retention in §7; Q1 gates the flag; Remove My Name only on incoming cards, with its answer shown; the card tap's page only for a mention card; no handle sent as a name; a space where a link would swallow a token |
| 7 | Codex (confirming) | 3 still open (Codex 2 and 3, Neon 3, 4, 6 in two groups) + 3 new (+2 minor) | Cap reached. Fixed without review: the asymmetric boundary rule (`.` before `@`, new 2), the server's friend rule stated everywhere (minor 4), §7 retention (minor 5). The rest: the proposed cuts above |
| 6 | Codex (adversarial) and Neon in parallel, on round 5 | Codex 8 (+2 minor), Neon 7 (+1 minor) | All taken: lock order before the guard with a barrier test (both); Remove My Name reachable from the card and for a banned reader, blocks delete for good, unblock deletes raced rows (both); D5 durable: anchored to the comment's time, a retraction row before the DELETE, retried DELETE, unsends through the existing outbox-aware path, late self copies, mention cards only (both); token-loss paths and one token per person (both); the server requires an accepted DM on both sides (Codex); report `mentions_copy` (Codex); serialized length (both); ranges moved by the trim (Neon); a filtered name dropped and counted, never the post refused (Neon); no page in `userInfo` (Neon); boundary spaces between tokens (Neon) |
