# Site Comments: research and design

Status: design, draft 1 (2026-12-04), branch `site-comments` (based on `messages`). Planning only,
nothing built. Owner's ask, 2026-12-04: "Let's call it Site Comments. Specific paths under the
base URL don't get their own space; the base URL gets its own space, and subdomains get their own
comment space too. It's like a comment list or thread, by base domain. I don't want to make it
complicated. It's a tiny feature, supported by the same server as Messages." Owner additions the
same day: likes, replies in sub-threads, expiry after about a year, friends' comments first,
sharing a comment in Messages.

## 1. What it is

One public comment thread per host, inside Plain.

- `nytimes.com` has one thread; `cooking.nytimes.com` has its own. Paths never matter:
  every page of a host shares its thread.
- Opened from the page sheet's "Site Comments" row, only by a tap. Nothing is fetched before.
- Anyone can read. Posting, replying and liking need a Plain Passport (the Messages account).
- A comment is text, up to 500 characters. People like it (one tap, a count) and reply to it.
  Replies form one sub-thread under the comment; a reply to a reply stays in that sub-thread.
- Comments expire about a year after their sub-thread's last reply. Nobody is told.
- Comments by people you talk to in Messages rise toward the top, ranked on your phone.
- A comment can be sent into a Messages chat as a card that opens the thread at that comment.
- Same Go service, same Postgres, same moderation commands as Messages.

## 2. Depends on

| Spec | Assumption |
|---|---|
| Plan (`docs/research/messages.md`) | §3.1 privacy promise (amended here, owner decision 1), §7 Passport, §8 server, §10 safety, §12 phases |
| Auth (`messages-auth.md`) | Sessions and their binding (§7); a banned session is restricted (§7.3); handles (§6.4); per-address keys are `HMAC-SHA256(RATE_KEY, address)`, IPv6 cut to /64 (§11) |
| Wire (`messages-api.md`) | Conventions (§3): JSON, errors, `Plain-Client`, `Idempotency-Key`; `account_guard` as lock 1 (§5); blocks (§8) |
| Moderation (`messages-moderation.md`) | Rules and categories (§3), the rate-counter mechanism (§4.2), owner push (§6.1), `plain-server` review (§6.2), ban (§7), retention and the child-safety procedure (§9), response time (§10) |
| Operations (`messages-operations.md`) | Logs (§9.4: route template only, no bodies, no ids, no addresses), jobs (§5.4), Delete Account (§5.1), `plain-server` (§9.5) |
| Protocol (`messages-protocol.md` §9) | The `card` body: a comment card is an ordinary `card`; no protocol change |
| Placement (`research/messages-placement.md`) | The page sheet's height yields (§1), the Passport screen for signed-out actions (§6) |

## 3. Prior art: what happened to comment layers on top of the web

| Product | What it was | What happened |
|---|---|---|
| Third Voice (1999 to 2001) | Plugin: notes on any page, stored on its server, drawn over the page | Site owners called it "web graffiti" and ran "Say No to TV"; they had no control. Closed for lack of revenue ([Wikipedia](https://en.wikipedia.org/wiki/Third_Voice), [Low End Mac](https://lowendmac.com/1999/hands-off-my-site/)) |
| Google Sidewiki (2009 to 2011) | Toolbar sidebar of comments about any site; votes and history ranked them; owners could claim the first comment | Closed in 2011: people did not take to a universal comment layer ([Wikipedia](https://en.wikipedia.org/wiki/Google_Sidewiki), [The Next Web](https://thenextweb.com/news/googles-web-annotation-experiment-sidewiki-to-close-on-5-december)) |
| News Genius Web Annotator (2016) | Annotations over any article | A writer asked to opt out of annotations on her blog and was refused; called a harassment tool; Genius added one-tap abuse flags; scripts appeared to block it ([Fortune](https://fortune.com/2016/03/30/genius-harassment/), [Vice](https://www.vice.com/en/article/theres-now-a-script-to-block-genius-from-annotating-your-website)) |
| Hypothesis | Open annotation layer, public and group channels | Public flags go to staff, who hide or shadow-ban; publishers asked for opt-out and for moderated groups ([moderation](https://web.hypothes.is/help/moderation-for-groups/), [page owners](https://web.hypothes.is/blog/involving-page-owners-in-annotation/)) |
| Gab's Dissenter (2019), later a Brave fork | Comments on any URL, outside the site's moderation | Pulled from the Firefox and Chrome stores within two months for hate-speech rules ([CJR](https://www.cjr.org/analysis/dissenter-plugin.php), [Mozilla](https://discourse.mozilla.org/t/the-removal-of-the-dissenter-extention/38140)) |
| Disqus | Comments embedded by site owners | Its tracking of readers across sites drew a €2.5 M intended fine in Norway ([EDPB](https://edpb.europa.eu/news/national-news/2021/norwegian-dpa-intent-issue-eu-25-million-fine-disqus-inc_fr), [TechCrunch](https://techcrunch.com/2021/05/05/disqus-facing-3m-fine-in-norway-for-tracking-users-without-consent)) |
| Plain's own site chat (2026-11, branch `site-chat`) | Site and page threads, TypeScript server | Superseded by Messages; its lesson kept here: never draw on the page, read nothing until asked |

They died of three things: empty rooms, toxic posters, and site-owner backlash. A tracker died a
fourth way. Site Comments answers each:

- **Empty rooms:** one thread per host, not per page, so a site's few comments meet in one place;
  friends' comments rise; a comment can be sent to friends. No "be the first" prompts.
- **Toxic posters:** posting needs an invited Passport in the alpha; limits per account and per
  host; a word filter; three reports hide a comment; the owner's ban removes every comment.
- **Site owners:** nothing is drawn on or in the page; the thread is Plain's sheet. Every thread
  says it is not the site's. A site owner can ask to switch its host off (owner decision 2).
- **Tracking:** reads carry no account and nothing is kept about them (section 5).

## 4. The thread key: which host a comment belongs to

Pure rules in `BrowserCore` (`CommentHost`), the same table run by the server's check. Input: the
committed URL of the page on screen, after redirects; with Reader open, the article's URL.

1. Scheme `http` or `https`. Anything else: no Site Comments.
2. No user name or password in the URL. Port absent or the scheme's default (80, 443). Otherwise:
   none. A non-default port is a developer's server, not a site.
3. Host: IDNA ToASCII (UTS 46, nontransitional), then lowercase, then one trailing dot removed.
   ToASCII fails: none. The key is the ASCII form (`xn--…`), so one host has one key however it
   was typed.
4. None for: an IP literal (v4 or v6); a single label; `localhost` and `*.localhost`; hosts ending
   in `.local`, `.internal`, `.lan`, `.home.arpa`, `.arpa`, `.onion`, `.test`, `.example`,
   `.invalid`, `.ts.net`; a last label that is not a delegated top-level domain in IANA's root
   zone list (bundled, refreshed with each release); a host over 253 bytes. Why: these name a
   private machine or network, and the tap would send that name to Plain.
5. **Folding.** One leading label `www`, `m` or `mobile` is removed when at least two labels
   remain: `www.nytimes.com` and `m.nytimes.com` are `nytimes.com`. Why: those are the same site
   under a conventional prefix, and splitting them halves every busy thread. Nothing else folds:
   `cooking.nytimes.com`, `en.m.wikipedia.org` and `alice.github.io` stay their own hosts, as the
   owner asked.
6. Private tabs: none. The row is not in the page sheet and nothing is sent.

No public suffix list is needed: the owner's rule is the host, not the registrable domain.

Display: the row and the sheet show the host as the page sheet's address row shows it (the same
Unicode or `xn--` form), so the user sees the exact name the tap sends.

Test vectors (input URL, key): `https://www.NYTimes.com/a/b?c` → `nytimes.com`;
`https://cooking.nytimes.com/x` → `cooking.nytimes.com`; `https://m.youtube.com/watch?v=1` →
`youtube.com`; `https://www.m.example.com/` → `m.example.com`; `https://www.com/` → `www.com`;
`https://bücher.de/` → `xn--bcher-kva.de`; `https://example.com.:443/` → `example.com`;
`http://example.com:8080/` → none; `https://192.168.1.1/` → none; `https://[::1]/` → none;
`https://printer.local/` → none; `https://payroll.corp/` → none; `https://box.tail8657d0.ts.net/`
→ none; `https://u:p@example.com/` → none; `file:///a` → none; a private tab → none.

## 5. Privacy

### What leaves the phone, and when

- **Nothing on navigation, ever.** No count, badge or prefetch per page. The row's presence is
  decided on the device from the URL alone.
- **A read** happens only after the user taps Site Comments (or a comment card in Messages, or
  More Replies, or scrolls to load more). It sends the host key, a page cursor, and nothing else.
- **Reads are anonymous, even when signed in.** A read request carries no `Authorization`
  header, no cookie and no account id, and goes over its own ephemeral `URLSession`, so it never
  shares a connection with Messages' signed-in stream. The server ignores any `Authorization`
  header on read routes. So the server cannot tie a host someone looked at to their account.
- **The host goes in the request body**, not the path or query, so Railway's edge request logs,
  which record paths, never hold it.
- **Posting, replying, liking and reporting** are signed in: the server knows that account acted
  on that host. Comments are public anyway; likes are counted publicly but who liked is never
  shown.

### Friends first, without telling the server who your friends are

The server already knows, from Messages, who shares a conversation with whom (plan §9). It must
not learn which host a given account reads. So friends' signal is used only on the phone:

1. **Friends** are the accounts that share a conversation with you that is not a pending request,
   minus blocked accounts: read from the local Messages database, never sent.
2. **Ranking on the phone.** The server returns top-level comments newest first. The app orders
   each loaded batch by `rank = created_at + min(48 h, 6 h × log2(1 + likes)) + (24 h if a friend
   wrote it)`, ties by id. A friend's comment reads as if it were a day newer: it rises naturally,
   it is not pinned. Each later page is ranked within itself and appended, so nothing on screen
   jumps.
3. **Friends deeper in the thread.** The first page's answer also carries an index of up to 2,000
   older top-level comments: for each, a 4-byte author tag (the first 4 bytes of
   `SHA-256("plain-comment-author-v1" ‖ host ‖ account id)`) and the first 8 bytes of the comment
   id. The phone computes its friends' tags for this host and matches them locally. If any match,
   it makes one anonymous `get` request for exactly 8 id prefixes: the matches (newest first, at
   most 8) and the rest picked at random from the index. Found friends' comments join the first
   batch. Nothing is requested when nothing matches, and the request never names an account.

Honest limit, said in the privacy text: the `get` request shows the server eight comments one
anonymous reader wanted. A server that also logged addresses and studied many such requests could
guess some of a reader's friends. Plain's server keeps no addresses and no read requests
(below), so it has nothing to study; the design keeps even that guess to a crowd of eight.

### Counts and badges: a k-anonymity lookup was weighed and rejected

A per-page "12 comments" hint would need a lookup on every page load. Even with a short hash
prefix (Safe Browsing's k-anonymity), the timing of lookups maps the browsing timeline, and the
set of hosts with comments is small enough that a prefix names the host; repeated prefixes link
up ([Gerbet, Kumar, Lauradoux](https://hal.archives-ouvertes.fr/hal-01120186),
[Trail of Bits](https://blog.trailofbits.com/2019/10/30/how-safe-browsing-fails-to-protect-user-privacy/)).
It would also be a badge, which Plain does not show. Not worth it. If a hint is ever wanted, the
only private shape is a downloaded list of active hosts checked on the device; not planned.

### What the server keeps

| Data | Kept |
|---|---|
| Comments: host, author, text, time, parent, like and reply counts | Until the thread expires (section 7), the author deletes it, or the account is deleted |
| Likes: comment, account, time | With the comment; Delete Account removes them |
| Comment reports, with a copy of the reported text | 90 days, as Messages reports (moderation §9) |
| Read requests | Nothing. No row, no log line beyond operations §9.4's route template, status and duration. The read limiter (section 10) is in memory only |
| Host switches set by the owner | Until changed |

On the phone: the sheet's data lives in memory and goes when the sheet closes. The app keeps the
ids of comments it liked (to draw the filled heart), in the Messages database; Clear History and
Data and Sign Out erase them. A draft is kept per host in memory while the app runs, never on disk.

### Privacy text

The decided promise (plan §3.1) says "Plain never tells its server which pages you visit." Site
Comments sends a host name on a tap. Proposed amendment (owner decision 1): "Plain never tells its
server which pages you visit. When you open Site Comments, Plain asks for that site's comments by
its name only, without your account, and keeps no record of it." Plus the friends-lookup limit
above, and: "Comments, replies and likes are public and tied to your handle."

## 6. Accounts

- **Reading:** signed out allowed. Reads are anonymous for everyone, so being signed in adds
  nothing to a read; requiring an account would only add a wall.
- **Posting, replying, liking, reporting:** a Passport with a handle, not banned. Signed out, the
  composer's place holds one button, "Sign In to Comment", which opens the Passport screen
  (placement §6). In the alpha the invite gate applies, so only invited members write.
- A comment shows the author's current handle; a handle change relabels old comments.
- **Blocks** are the Messages blocks. The app hides comments and replies by accounts you blocked.
  It cannot hide your public comments from them: they could read signed out anyway.

## 7. What a comment is

| Property | Rule |
|---|---|
| Body | 1 to 500 Unicode scalar values and at most 2,000 UTF-8 bytes, after trimming white space at both ends. No C0 or C1 control character except line feed; no bidi control (U+061C, U+200E, U+200F, U+202A to U+202E, U+2066 to U+2069); no U+FEFF; at most 10 line feeds; no more than 2 in a row. Else `400 malformed` |
| Links | Shown as plain text, never tappable, for everyone. A body with a URL (`scheme://` or a `www.` word) from an account younger than 7 days is refused `422 links_not_allowed`. Why: links are what spam and phishing come for |
| Id | A UUIDv7 chosen by the device; it is the comment's id and the retry key |
| Replies | A comment with `parent_id` is a reply. The parent is always a top-level comment: a reply to a reply stores the top-level id as its parent and the replied-to account in `reply_to`, shown as a non-editable "@ana" before the text. One level of nesting, flat inside it |
| Likes | One per account per comment, on comments and replies; a toggle; the count is public, the likers are not. No dislikes |
| Edit | None. Why: a comment liked or reported must not change under its likes or report |
| Delete | The author deletes their own, any time. A reply goes. A top-level comment without live replies goes. One with replies becomes "Deleted comment" (no author, no text) so its sub-thread keeps its place |
| Order | Top-level: newest first from the server, ranked on the phone (section 5). Replies: oldest first, a conversation |
| Pages | 30 top-level comments a page; 20 replies a page |
| Expiry | A top-level comment and its whole sub-thread expire together at `min(created_at + 730 days, last_reply_at + 365 days)`, where `last_reply_at` starts at `created_at`. Replies extend it; likes do not (cheap likes from a few accounts could keep anything alive). The cap keeps a reply bot from making a thread permanent. A reply never outlives its parent, so no sub-thread is ever orphaned. Expired threads are deleted by the daily `expire_comments` job; nothing in the interface mentions expiry |

## 8. Where it lives in the interface

### Entry

- **The page sheet, a row:** "Site Comments", with the host as its value in ink secondary
  (`text.bubble`), placed right after the Zoom row. Shown on a regular tab whose page is Loaded or
  whose Reader is open and whose URL has a key (section 4). Hidden in private tabs, on the start
  screen, while loading, on error and crashed pages, and on pages without a key. Decided in
  `ControlRules.siteComments`, one predicate, tested in `ControlRulesTests`. The tiles and the
  keep row are full (state-rules §4); a captioned chip does not fit the keep row on 375 pt
  (five captions need about 355 pt; the row has 327).
- **Height:** the row never yields. The page sheet's existing order applies: the Send row goes
  first, then tight spacing, then the sheet scrolls (placement §1). Checked with
  `matrix.sh --quick` on `se` and `duo-outer`.
- **Never** on the pill, the bar, the page, the start screen or the side pane. No count, no badge,
  no tip, no toast pointing at it, no update intro.
- **Why not the side pane on wide screens:** the pane follows the focused page, and a pane that
  refetched on every host change would fetch without a tap. A sheet stays on the host it opened
  for.

### The sheet

- Phones and compact windows: a page sheet with medium and large detents, the page dimmed behind
  it (so the page cannot navigate under it). It opens at medium; at large where the window is
  under 700 pt tall (SE, the Duo's outer screen). Focusing the field moves it to large.
- Regular windows (the Duo's inner screen, iPad): a centered form sheet, as Settings and History
  (ui-reference "Sheets are form sheets").
- **Header** (pinned, `sheetTitle`): "Site Comments" over the host in footnote, Done trailing. Under
  it one quiet line, footnote, ink secondary: "Public. Not affiliated with nytimes.com."
- **A comment:** `@handle` (semibold footnote) · age ("4h", "3d", "11mo") in ink secondary; the
  text in body; under it, trailing: Reply (text, accent) and the heart with its count
  (`heart`, `heart.fill` in the accent once liked; the count hides at 0). A friend's comment is
  not marked: it is simply higher.
- **Sub-thread:** collapsed, a text button under the comment, "2 Replies" (accent, footnote),
  indented 16 pt. A tap expands it in place: replies indented 16 pt, oldest first, the first 20,
  then "More Replies" while more exist. Tap "Hide Replies" (where the button was) to collapse.
  Expanded state lasts while the sheet is open. Posting a reply expands its sub-thread and
  scrolls to the new reply.
- **Long press on a comment** (each also a VoiceOver action): Reply, Like or Unlike, Copy Text,
  Send in Messages (signed in, with at least one conversation), then Report, Block @ana; on one's
  own: Delete (destructive, no confirmation: it affects one item; ui-reference "Confirmations").
- **Composer,** pinned to the bottom and riding the keyboard: a field "Add a comment" that grows
  to 5 lines, and Post (`arrow.up.circle.fill`) shown only with text. While replying, a capsule
  above the field: "Replying to @ana" with `xmark` to cancel. Over 450 characters a counter
  appears ("12" left), red at 0, and Post dims past 500.
- **Empty thread:** `PaperEmptyState`: "No comments on cooking.nytimes.com yet." The composer is
  the one button (signed out: "Sign In to Comment").
- **Loading:** nothing for 0.5 s, then the system's small progress indicator centered.
- **Failures** (one sentence each, with Try Again): "You're offline.", "Site Comments couldn't
  load." Off states, no button: "Comments are off for this site." (host off), "Site Comments are
  off right now." (global off), and with read-only the list shows and the composer reads
  "Commenting is paused right now."
- **A banned account** reads, and its composer is replaced by moderation's notice line.

### Motion and haptics

| Moment | Motion | Haptic |
|---|---|---|
| Sheet opens | The system's sheet | None (a sheet opening plays nothing) |
| Rows arrive | Fade in, `.snappy(0.2)`; no stagger | None |
| Post | The new comment appears at the top of the list (its sub-thread for a reply) at once, faded to 60 % until the server answers, then full | `success` when the server accepts (an outcome after a wait); `failed` and "Couldn't post. Tap to retry." under the comment if not |
| Like | The heart fills with a small scale `.spring(0.32, bounce 0.12)`; the count rolls (`contentTransition(.numericText())`) | `selection` (a state changed in place) |
| Expand, collapse replies | Height `.snappy(0.25)`; the chevron-free button text swaps | None |
| Delete own | The row collapses `.snappy(0.2)` | `close` |
| Report sent | The comment collapses out of your view | `success` |
| Opening at a shared comment | Scrolls to it; its ground washes with the accent at 12 % and fades over 1.2 s | None |
| Reduce Motion | Every move becomes `.easeInOut(0.2)` crossfade; the wash is a static tint for 1.2 s | Unchanged |

New haptic uses join the inventory in `docs/research/haptics.md` and its checklist.

### Strings

Every string, all new:

| Where | Text |
|---|---|
| Page sheet row | "Site Comments" · value: the host |
| Header | "Site Comments" · the host |
| Header line | "Public. Not affiliated with nytimes.com." |
| Empty | "No comments on nytimes.com yet." |
| Field | "Add a comment" |
| Replying | "Replying to @ana" |
| Signed out | "Sign In to Comment" |
| Sub-thread | "1 Reply", "2 Replies", "More Replies", "Hide Replies" |
| Deleted parent | "Deleted comment" |
| Menu | "Reply", "Like", "Unlike", "Copy Text", "Send in Messages", "Report", "Block @ana", "Delete" |
| Report categories | Moderation §3's five, unchanged |
| Errors | "You're offline.", "Site Comments couldn't load.", "Couldn't post. Tap to retry.", "Comments are off for this site.", "Site Comments are off right now.", "Commenting is paused right now.", "Links can be posted after your first week.", "This comment can't be posted.", "Slow down a little. Try again in a minute.", "This comment is no longer here." |
| Card (in Messages) | the host · `@handle` · the comment's text, up to 3 lines |

VoiceOver: a comment reads "@ana, 4 hours ago, <text>, 12 likes, 2 replies"; the row reads
"Site Comments, nytimes.com".

### Signposts

`comments.open` (row tap to first rows on screen, or to the empty or failure state),
`comments.page`, `comments.replies`, `comments.post` (tap to server answer), `comments.like`,
`comments.friends` (the index match and `get`). A perf budget `commentsSheetMs` (row tap to the
sheet's first frame, network excluded) goes in `perf/budgets.json`; the network part is
signposted, not budgeted. Nothing runs at launch or on page load: the client is created on the
first tap.

## 9. Sharing a comment in Messages

- Long press → Send in Messages opens the Messages composer (person picker) with a card. The
  card is an ordinary protocol `card` body, built on the sender's phone: `url`
  `https://plainbrowser.com/c/<host>/<comment id>`, `title` the host, `author` the handle,
  `caption` the comment's text. No protocol or wire change; it is end-to-end encrypted like any
  card.
- The recipient's own URL recognizer knows Plain's `/c/` path and draws a Site Comments card: the
  host's first letter on Plain's site tile (no favicon fetch), `@handle`, the text up to 3 lines.
- A tap opens a child tab loading `https://<host>/` (as any card opens, plan §4) and the Site
  Comments sheet over it at that comment: one anonymous `one` request for the id. A reply opens
  with its sub-thread expanded. Gone (deleted, expired, removed, host off): the thread opens at
  the top with "This comment is no longer here." above it.
- Outside Plain, `plainbrowser.com/c/…` is a static page with "Open in Plain" and the App Store
  link. It shows no comment and the server renders nothing per comment.

## 10. Moderation and safety

Comments are public and not encrypted, so Plain can read them. Moderation reuses the Messages
machinery and adds only what a public, readable surface needs.

### Rules

Moderation §3's nine rules apply as written. The terms page adds one line for comments:
"10. **Others' work.** No copying long passages of articles or other people's work." Its report
category is 5 (Something else). The header line says the thread is not the site's.

### Filters, before a comment is stored

- **Word filter:** a short list of slurs and threats in `server/comments/blocked-words.txt`
  (owner-maintained), matched on the body after NFKC, lowercasing and removing everything but
  letters and digits. A match: `422 blocked_text` ("This comment can't be posted."). It is a
  floor, not a judge; reports do the rest.
- **Links:** section 7.
- **Duplicates:** the same body from the same account on the same host within 24 hours:
  `422 duplicate`.

### Limits (moderation §4.2's counters; "new" is under 7 days)

| Limit | New | Older | Window |
|---|---|---|---|
| Comments and replies, per account | 5 | 30 | hour |
| Same, per account | 20 | 200 | day |
| Comments and replies on one host, per account | 3 | 10 | hour |
| Likes, per account | 60 | 300 | hour |
| Comment reports, per account | 10 | 10 | day (shared with Messages reports) |
| Comments and replies on one host, all accounts | 60 | 60 | minute (`429 host_busy`), the brigade brake |
| Host in `slow` | 1 | 1 | 10 minutes per account on that host |
| Anonymous reads, per address | 120 | 120 | minute, in process memory only, keyed by auth's address HMAC; `429 rate_limited` |

### Report, hide, review

- **Report** from the menu: a category (moderation §3), an optional note (280 scalars), then the
  comment leaves the reporter's view at once. `POST /v1/comments/{id}/report`; one report per
  reporter per comment (a repeat answers the first). The server stores a copy of the text, the
  author and the host with the report, so deletion by the author cannot erase the evidence.
- **Auto-hide:** reports from 3 distinct accounts, each at least 7 days old, set the comment to
  `held`: hidden from every reader, its sub-thread too, until the owner decides. Brigading by
  reports is bounded by the age rule, the report limit, and the owner's `restore`.
- **Likes cannot brigade much:** they only nudge ranking on each phone (capped at 48 hours of
  rank), never hide or promote anything server-side.
- **The owner** gets the same "New report" push (shared 10-minute cap) and works from the same
  commands, 24-hour target, appeals and 90-day retention as Messages reports.

### `plain-server` additions (operations §9.5)

| Command | Does |
|---|---|
| `reports list` | Also lists comment reports, `kind = comment` |
| `comments show <id>` | The comment, its host, author, reports, and its parent for a reply (moderation §6.3's output escaping) |
| `comments remove <id> --rule <n>` | `state = removed`: hidden from all, sub-thread too; closes its reports |
| `comments restore <id>` | Back to `visible`; closes its reports with `no_action` |
| `ban <account> --rule <n> --comment-report <id>` | Moderation §7.1, with the comment report as the evidence: the reported comment's author must be the account. A ban hides every comment, reply and like of the account at once (reads join on `banned_at`), and an unban shows them again |
| `comments host <host> open\|slow\|off [--reason <text>]` | The per-host switch. `off` hides the thread and refuses writes; used for a site owner's request (owner decision 2) and for a host under attack |
| `comments mode on\|read-only\|off` | The global switch in `settings.comments_mode`. `read-only` refuses writes; `off` refuses reads too |

All write `ops_log` rows, as moderation §6.2 does.

### Law and App Store (lawyer's read before any public build)

- **1.2 user content:** filter (word list, link rule, limits), report with a timely answer (24
  hours), block (Messages blocks), published contact (`plainbrowser.com/support`, shown with the
  terms) ([guidelines](https://developer.apple.com/app-store/review/guidelines/)). 1.1.6 (random or
  anonymous chat): every writer is a signed-in handle.
- **US:** the operator of a forum is generally not the publisher of users' statements (47 U.S.C.
  §230), which covers defamation claims against Plain, not against the author. Copyright needs a
  DMCA designated agent registered with the Copyright Office ($6, renewed every 3 years) for the
  §512(c) safe harbor, and a takedown path ([Copyright Office](https://www.copyright.gov/rulemaking/onlinesp/NPR/faq.html)).
  Apparent child abuse material: moderation §9's procedure and NCMEC.
- **EU:** the Digital Services Act asks every hosting service for a notice-and-action channel
  (Art. 16) and a statement of reasons to the author on each removal (Art. 17), even for small
  providers ([EU FAQ](https://digital-strategy.ec.europa.eu/en/faqs/dsa-transparency-database-questions-and-answers)).
  Comments are public, so this applies more directly than to encrypted Messages.
- **Site owners:** a removal request for their host goes through the support address; answered
  within 7 days (owner decision 2).

### Before the first public build (in addition to moderation §14)

A notice form on `plainbrowser.com/support` for people without Plain (site owners, rights holders,
DSA notices); the DMCA agent registered; a statement of reasons shown to an author whose comment
was removed; the lawyer's read covering this section. Not needed for the invited alpha, where
every writer is a known friend of the owner.

## 11. Server

Same Go binary, same Postgres, no new dependency. Code in `server/comments/`.

### Tables

```sql
comments (
  id            uuid primary key,                 -- device UUIDv7
  host          text not null,                    -- section 4 key
  parent_id     uuid references comments(id) on delete cascade,  -- null: top-level
  reply_to      uuid,                             -- account replied to, replies only
  account_id    uuid references accounts(id),     -- null once a deleted parent's author is gone
  body          text,                             -- null for "Deleted comment"
  body_hash     bytea not null,                   -- SHA-256 of the request body, for retries
  state         text not null,                    -- visible | held | removed | deleted
  author_tag    bytea not null,                   -- 4 bytes, section 5
  like_count    int not null default 0,
  reply_count   int not null default 0,
  report_count  int not null default 0,           -- distinct qualifying reporters
  created_at    timestamptz not null,
  last_reply_at timestamptz not null,             -- top-level only
  expires_at    timestamptz                       -- top-level only
);
create index comments_top     on comments (host, created_at desc, id desc) where parent_id is null;
create index comments_replies on comments (parent_id, created_at, id) where parent_id is not null;
create index comments_expiry  on comments (expires_at) where parent_id is null;
create index comments_author  on comments (account_id);
create index comments_dup     on comments (account_id, host, created_at);

comment_likes (comment_id uuid references comments(id) on delete cascade,
               account_id uuid references accounts(id) on delete cascade,
               at timestamptz not null, primary key (comment_id, account_id));
create index comment_likes_account on comment_likes (account_id);

comment_reports (id uuid primary key, comment_id uuid, reporter uuid, category smallint,
                 note text, host text, author uuid, body_copy text, created_at timestamptz,
                 state text, hold bool, unique (comment_id, reporter));

comment_hosts (host text primary key, state text not null, reason text, changed_at timestamptz);
-- a row only where the owner set one; no row means open
```

`settings.comments_mode` joins the existing settings row.

### Endpoints (wire additions, version 1)

| Method and path | Session | Body | Answer |
|---|---|---|---|
| `POST /v1/comments/read` | none | `host`, optional `cursor` | `mode` (`open`, `slow`, `off`, `read_only`, `global_off`), `comments` (30), `next` cursor, and on the first page `index` (base64url, 12-byte records, section 5) |
| `POST /v1/comments/replies` | none | `host`, `parent_id`, optional `cursor` | `replies` (20, oldest first), `next` |
| `POST /v1/comments/get` | none | `host`, `ids`: exactly 8 base64url 8-byte prefixes | the visible top-level comments of that host whose ids start with them |
| `POST /v1/comments/one` | none | `host`, `id` | the comment, and its parent for a reply; `404 not_found` when gone |
| `POST /v1/comments` | bound session, idem by `id` | `id`, `host`, optional `parent_id`, optional `reply_to`, `body` | `201` the comment. A repeat with the same id, account and body hash returns it; any other `409 id_reused` |
| `DELETE /v1/comments/{id}` | bound session, the author | | `204`; repeat `204` |
| `PUT` / `DELETE /v1/comments/{id}/like` | bound session | | `{like_count, liked}`; repeats change nothing |
| `POST /v1/comments/{id}/report` | bound session | `report_id`, `category`, optional `note` | `202`; a repeat for the same comment answers the first |

A comment in an answer: `id`, `author` (`account_id`, `handle`; absent for a deleted parent),
`reply_to_handle` (replies, when that account exists), `body`, `created_at`, `like_count`,
`reply_count`, `state` (`visible` or `deleted`). Read routes return only `visible` and `deleted`
rows of non-banned authors on a host not `off`. A cursor is opaque: base64url of
`(created_at, id)` of the last row.

New error codes: `400 bad_host` (the server runs section 4's check and refuses anything a device
would not send), `403 comments_off` (host off or global off), `403 read_only`, `422
blocked_text`, `422 links_not_allowed`, `422 duplicate`, `429 host_busy`. Existing:
`rate_limited`, `account_banned`, `not_found`, `malformed`, `too_large` (16 KiB request limit for
every comment route).

### Transactions

- **Post:** the actor's `account_guard` `FOR UPDATE` (wire lock 1); session recheck; ban check;
  `comments_mode` and the host's row; limits (moderation §4.2); filters; for a reply, the parent
  row `FOR UPDATE`: it must be top-level, `visible` or `deleted`, same host, and not expired; set
  its `reply_count + 1`, `last_reply_at = now`, `expires_at` per section 7; insert. The per-host
  minute counter uses `rate_counters` with the host as key.
- **Like:** guard; the comment row `FOR UPDATE`; insert `ON CONFLICT DO NOTHING`; `like_count + 1`
  only if inserted. Unlike mirrors it.
- **Delete:** guard; the comment row (and for a reply, its parent) `FOR UPDATE`; delete, or turn
  a parent with live replies into `deleted`.
- **Report:** guard; the comment row `FOR UPDATE`; insert; if the reporter is at least 7 days old,
  `report_count + 1`; at 3, `state = held`. After commit, the owner push.
- **Delete Account** (operations §5.1 step 2, one more line): the account's likes go (each
  liked comment's `like_count − 1`, rows locked in ascending id order after the existing locks);
  its replies go (parents' `reply_count − 1`); its top-level comments without replies go, and
  those with replies become `deleted` with `account_id` and `body` cleared.

### Caching and cost

- Reads are cached in process: the first page of a host for 10 seconds, keyed by host and mode,
  invalidated by a write on that host in the same process. Likes may show up to 10 s late.
- The `index` costs one indexed query of at most 2,030 rows (12 bytes each, 24 KB raw) on the
  first page only.
- At the alpha's 200 accounts the load is noise. At 100k users, 10 % opening one thread a day is
  about 0.1 read a second on average; one small machine holds it.

### Jobs (operations §5.4 additions)

`expire_comments`, daily: delete top-level rows with `expires_at < now()` in batches of 1,000
(cascade removes replies and likes). Reports keep their copy.

### One-line additions to the other specs

- **Wire (`messages-api.md`):** add section "Site Comments" with the endpoint table above, the
  error codes above, the 16 KiB limit, and "no session" read routes in "Who may call what".
- **Operations (`messages-operations.md`):** §4 gains `comments`, `comment_likes`,
  `comment_reports`, `comment_hosts`; §5.1 step 2 gains the Delete Account line above; §5.4 gains
  `expire_comments`; §9.5 gains the commands of section 10; §9.4 notes that read routes log the
  route template only, like every route.
- **Moderation (`messages-moderation.md`):** §3 gains rule 10; §4.1 gains the comment limits;
  §6.2 the commands; §7.1 `--comment-report`; §9 comment reports keep their text copy 90 days.
- **Auth:** none. **Protocol:** none (a comment card is a `card`).
- **Plan §9:** the privacy amendment (owner decision 1).

## 12. In the app

| Layer | New |
|---|---|
| `BrowserCore` | `CommentHost` (section 4, with the IANA TLD list as a bundled resource), `ControlRules.siteComments`, `CommentRank` (section 5), `FixedChoices` "Site Comments" (500, 30, 20, the rank shifts, the 0.5 s delay, 2,000, 8) |
| Messages network target | `CommentsClient`: an actor on its own ephemeral `URLSession` with no credentials for reads, and the Messages session for writes |
| Messages storage | Liked ids per host, cleared by Clear History and Data and Sign Out; the friends set is read from existing conversation tables |
| `FeatureUI` | `SiteCommentsView` and its `@Observable` model (SwiftUI: a low-frequency sheet) |
| `ShellUI` | The page sheet row, presenting the sheet, opening a comment card |

All network, decoding and ranking off the main thread. Nothing at launch or page load.

## 13. Phase

**Recommendation: inside the alpha, as phase 1b**, after Messages phase 1 runs for the friend
group, before phase 2. Why: it needs Passport, the server, blocks, the owner's review and the
`card`; the invite gate keeps every writer a known friend, so moderation load is near zero while
the design is tested; friends first is only meaningful once friends talk in Messages. Reading is
open to every alpha tester. The public build waits for the items of section 10, "Before the first
public build", next to Messages' own gates.

## 14. Tests

- **Key:** every vector of section 4, in Swift and Go from one shared fixture file; IDNA failures;
  the TLD list check; 253 bytes.
- **Rules:** `ControlRulesTests` rows for Loaded, Reader, Loading, Failed, Start, private.
- **Privacy:** read requests carry no `Authorization` and no cookie, and use a session distinct
  from Messages' (a URL protocol stub asserts); a read with an `Authorization` header behaves as
  without; no log line contains the host or a body (operations §9.4's sentinel test, with a
  sentinel host); the `get` request has exactly 8 prefixes, with and without friend matches; no
  request when there is no match; nothing is fetched on navigation (UI test over 20 page loads).
- **Ranking:** a friend's comment of 20 h ago ranks above a stranger's of now; likes shift
  `6 h × log2(1 + n)` capped at 48 h; ties by id; a later page never reorders the earlier ones.
- **Server:** body limits and characters; links for a 6-day and a 7-day account; word filter after
  NFKC; duplicate; each limit at, over, and across the window; `host_busy` with 61 concurrent
  posts (60 pass); reply to a reply refused unless it names the top-level parent; reply on an
  expired, held or other-host parent refused; expiry math at 365 and 730 days; the job cascades;
  delete with and without replies; like twice and unlike twice under concurrency (count exact);
  three reports from 7-day accounts hold, two do not, a 6-day reporter does not count; a ban hides
  and an unban shows; Delete Account adjusts counts; host `off`, `slow`, global `read_only` and
  `off`; `bad_host` for every "none" vector.
- **UI:** `-PlainTestComments` with a scripted client: empty, loaded, sub-thread expand and
  collapse, post, failure, signed out, host off, opening from a card; `matrix.sh --quick` rows
  `se`, `17`, `max`, `duo-outer`, `duo-inner`, `ipad-mini`, plus `se-ax3`, `17-xxxl`, `17-dark`,
  `17-motion` once.

## 15. Accepted limits

- Ranking is per loaded page: a much-liked old comment on page 4 does not rise to page 1. The
  server stays a plain time-ordered list.
- Friends deeper than the newest 2,030 top-level comments of a host are not lifted.
- The friends lookup reveals a crowd of eight comments to the server (section 5).
- Folding `m.` and `mobile.` merges a rare host that is a different site under that label.
- A comment cannot be hidden from someone you blocked: it is public.
- Expiry deletes good conversations too, by design, after a year of silence.

## Owner decisions

1. **The privacy promise amendment** (section 5, "Privacy text"). Recommended: yes, that text.
   Without it the decided promise is false the first time someone opens Site Comments.
2. **Site owners can switch their host off on request** (section 10). Recommended: yes, answered
   within 7 days. Genius refused this and it became the story.

## Review history

(Filled in as review rounds run.)
