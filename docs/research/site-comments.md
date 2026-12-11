# Site Comments: research and design

Status: built for the alpha, 2026-12-05 (branch `site-comments`, based on `messages`), from
draft 2 of this design (three review rounds, 2026-12-04) and the owner-approved interface
(`docs/research/site-comments-design.md`). What the build chose where this text is silent:
`docs/decisions.md`, "Site Comments: the shipping feature". Owner's ask, 2026-12-04: "Let's call it Site Comments. Specific paths under the
base URL don't get their own space; the base URL gets its own space, and subdomains get their own
comment space too. It's like a comment list or thread, by base domain. I don't want to make it
complicated. It's a tiny feature, supported by the same server as Messages." Owner additions the
same day: likes, replies in sub-threads, expiry after about a year, friends' comments first,
sharing a comment in Messages.

## 1. What it is

One public comment thread per host, inside Plain.

- `nytimes.com` has one thread; `cooking.nytimes.com` has its own. Paths never matter:
  every page of a host shares its thread.
- Opened from the pill's Site Comments glyph or the page sheet's "Site Comments" row, only by a
  tap. Nothing is fetched before.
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
| Plan (`docs/research/messages.md`) | §3.1 privacy promise (amended for Site Comments, owner decision 1, decided), §7 Passport, §8 server, §10 safety, §12 phases |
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
  host; a word filter; reports reach the owner within 24 hours; the owner's ban removes every
  comment.
- **Site owners:** nothing is drawn on or in the page; the thread is Plain's sheet. Every thread
  says it is not the site's. A site owner can ask to switch its host off (owner decision 2).
- **Tracking:** reads carry no account and nothing is kept about them (section 5).

## 4. The thread key: which host a comment belongs to

Pure rules in `BrowserCore` (`CommentHost`), the same table run by the server's check. Input: the
committed URL of the page on screen, after redirects; with Reader open, the article's URL.

1. Scheme `http` or `https`. Anything else: no Site Comments.
2. No user name or password in the URL. Port absent or the scheme's default (80, 443). Otherwise:
   none. A non-default port is a developer's server, not a site. A `%` anywhere in the host
   (`exa%2emple.com`, `%00`, an IPv6 zone id `[fe80::1%25en0]`): none, never decoded. Why: decoded,
   an escape can name another host or cut one short (audit, 2026-12-08).
3. Host: IDNA ToASCII (UTS 46, nontransitional), then lowercase, then one trailing dot removed.
   The exact flags are pinned in `messages-api.md` §16a ("Host mapping", 2026-12-08) and held by
   the shared vectors `messages-fixtures/comment-host-idna.json`. ToASCII fails: none. The key is the ASCII form (`xn--…`), so one host has one key however it
   was typed.
4. None for: an IP literal (v4 or v6); a single label; `localhost` and `*.localhost`; hosts ending
   in `.local`, `.internal`, `.lan`, `.home.arpa`, `.arpa`, `.onion`, `.test`, `.example`,
   `.invalid`, `.ts.net`; a last label that is not a delegated top-level domain in IANA's root
   zone list (bundled, refreshed with each release); a host over 253 bytes. Why: these name a
   private machine or network, and the tap would send that name to Plain.
5. **Folding.** Leading `www` labels are removed, repeatedly, while at least two labels remain:
   `www.nytimes.com` is `nytimes.com`. Why: `www.` is the same site by convention (Safari hides
   it too), and splitting it halves every busy thread. Nothing else folds, so the result is a
   fixed point: the server refuses (`bad_host`) any key that section 4's steps would change. `m.nytimes.com`,
   `cooking.nytimes.com` and `alice.github.io` stay their own hosts, as the owner asked.
6. Private tabs: none. The row is not in the page sheet and nothing is sent.

No public suffix list is needed: the owner's rule is the host, not the registrable domain.

Display: the row and the sheet show the key itself, in its ASCII form (`xn--bcher-kva.de`), so
the user sees the exact name the tap sends and a look-alike Unicode name cannot pass for another
site. A host under a public domain can still be private (`jira.corp.example.com`); the row names
it before the tap, and the privacy text says that opening Site Comments sends that name.

Test vectors (input URL, key): `https://www.NYTimes.com/a/b?c` → `nytimes.com`;
`https://cooking.nytimes.com/x` → `cooking.nytimes.com`; `https://m.youtube.com/watch?v=1` →
`m.youtube.com`; `https://www.www.example.com/` → `example.com`; `https://www.m.example.com/` →
`m.example.com`; `https://www.com/` → `www.com`;
`https://bücher.de/` → `xn--bcher-kva.de`; `https://example.com.:443/` → `example.com`;
`http://example.com:8080/` → none; `https://192.168.1.1/` → none; `https://[::1]/` → none;
`https://printer.local/` → none; `https://payroll.corp/` → none; `https://box.tail1234.ts.net/`
→ none; `https://u:p@example.com/` → none; `file:///a` → none; a private tab → none.

## 5. Privacy

### What leaves the phone, and when

- **Nothing on navigation, ever.** No count, badge or prefetch per page. The row's presence is
  decided on the device from the URL alone.
- **A read** happens only after the user taps Site Comments (or a comment card in Messages, or
  More Replies, or scrolls to load more). It sends the host key, a page cursor, and nothing else.
- **Reads carry no account, even when signed in.** A read request has no `Authorization`
  header, no cookie and no account id, and goes over its own ephemeral `URLSession`, so it never
  shares a connection with Messages' signed-in stream. The server's read routes never parse an
  `Authorization` header. What remains is the source address and the time, which Messages'
  traffic from the same phone also shows: a server that logged addresses could correlate the two.
  Plain's server logs no addresses (operations §9.4) and stores nothing about reads, and the
  privacy text says exactly that, not "anonymous".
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
3. **Friends deeper in the thread.** The first page's answer also carries an index of up to 1,000
   older top-level comments with an author (not `deleted` ones): for each, a 4-byte author tag
   (the first 4 bytes of `SHA-256("plain-comment-author-v1" ‖ host ‖ account id)`) and the
   comment's full 16-byte id. The phone computes its friends' tags for this host and matches them locally. Whenever the
   index holds comments by at least 8 distinct tags, the phone makes exactly one `get` request,
   match or not, for exactly 8 comment ids with 8 distinct tags: the newest comment of up to 8
   matched friends, filled with comments of other tags picked at random. Found friends' comments
   join the first batch. With fewer than 8 distinct tags there is no `get` (the first page and
   scrolling cover such a thread). So the request's presence says nothing, and it never names an
   account.

Honest limit, said in the privacy text: each `get` shows eight authors, one of whom may be a
friend of the reader. Requests carry no account, but a server that logged source addresses could
link many of them and intersect their sets to guess a reader's friends. Plain's server logs no
addresses and keeps no read requests (below), so it has nothing to link.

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
| Rate counters (per account, per account and host) | 2 days after their window (moderation §4.2), so for that time they show that an account wrote on a host, even after the comment is deleted; database history about 4 weeks more |

On the phone: the sheet's data lives in memory and goes when the sheet closes. The app keeps the
ids of comments it liked (to draw the filled heart), in the Messages database; Clear History and
Data and Sign Out erase them. The heart is this phone's memory, not the server's: after a sign-out
or on another phone a liked comment shows an empty heart, and a tap answers with the server's
`{liked, like_count}`, which the app takes as the truth (accepted). **Superseded 2026-12-08
(owner rule: user data follows the account):** `GET /v1/comments/liked` (`messages-api.md`
§16a) gives the account's liked ids, so a new phone or a reinstall fills the same hearts; the
phone's list becomes a cache of it. The route names no host, so reads stay without an account. A draft is kept per host in memory while the app runs, never on disk.

### Privacy text

The decided promise (plan §3.1) says "Plain never tells its server which pages you visit." Site
Comments sends a host name on a tap, and the promise's "a server only for Messages" no longer
holds. The amended promise, **decided by the owner on 2026-12-04** (owner decision 1) and now in
plan §3.1: "Plain has a server only for Messages and Site Comments. ... Plain never tells its
server which pages you visit. When you open Site Comments, Plain asks for that site's comments by
the site's name only, without your account, and keeps no record of the request." The privacy page
adds, in its details, that the name is sent even for a private host (section 4). Plus the
friends-lookup limit above, and: "Your comments and replies are public with your handle. Like
counts are public; Plain's server knows who liked, nobody else does." The retention lines of
moderation §9 (holds, about 4 weeks of database history) apply to comment reports, and a
comment you deleted after a database's restore point can come back with a restore; delete it
again.

## 6. Accounts

- **Reading:** signed out allowed. Reads carry no account for anyone, so being signed in adds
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
| Links | Tappable, opening in a new tab (owner). A link is an `http://` or `https://` URL, or a word starting `www.` (taken as `https://`), ending at white space; trailing `.,;:!?` and an unbalanced `)` are not part of it. One parser, shared as fixtures by the app and the server (not the system's data detector, whose rules differ). A link whose host has no key under section 4 (an IP, `localhost`, a private name, a non-default port) stays plain text. At most 2 links a comment (`422 too_many_links`). Spam defenses stay: an account younger than 7 days posts no link (`422 links_not_allowed`), and section 10's link filter applies |
| Id | A UUIDv7 chosen by the device; it is the comment's id and the retry key |
| Replies | A comment with `parent_id` is a reply. The parent is always a top-level comment: a reply to a reply stores the top-level id as its parent and the replied-to account in `reply_to`, shown as a non-editable "@ana" before the text. `reply_to` must be the author of the parent or of a `visible` reply in that sub-thread, else `400 malformed`. One level of nesting, flat inside it |
| Likes | One per account per comment, on comments and replies; a toggle; the count is public, the likers are not. No dislikes |
| Edit | None. Why: a comment liked or reported must not change under its likes or report |
| Delete | The author deletes their own at any time while not banned (a banned account keeps Delete Account, auth §7.3). A `visible` reply goes. A `visible` top-level comment without replies goes; with replies it becomes `deleted`, shown as "Deleted comment" (no author, no text), so its sub-thread keeps its place. A `held` or `removed` comment (which its author no longer sees) becomes `removed` with its body cleared; the report keeps its copy |
| States | `visible` → `deleted` (author) · `visible` → `held` (owner) · `held` → `visible` (owner's `restore`) · any → `removed` (owner, or the author on a held one) · `removed` is final. Nothing moves a `deleted` or `removed` comment back, so deletion never loosens moderation and a restore never undoes a deletion |
| Order | Top-level: newest first from the server, ranked on the phone (section 5). Replies: oldest first, a conversation |
| Pages | 30 top-level comments a page; 20 replies a page |
| Expiry | A top-level comment and its whole sub-thread expire together at `min(created_at + 730 days, last_reply_at + 365 days)`, where `last_reply_at` starts at `created_at`; every time is the server's clock. Replies extend it; likes do not (cheap likes from a few accounts could keep anything alive). The cap keeps a reply bot from making a thread permanent. A reply never outlives its parent, so no sub-thread is ever orphaned. An expired thread stops being readable and repliable at `expires_at` (section 11's visibility rule); the daily `expire_comments` job only removes the rows. Nothing in the interface mentions expiry |

## 8. Where it lives in the interface

### Entry

- **The page sheet, a row:** "Site Comments", with the host as its value in ink secondary
  (`text.bubble`), placed right after the Zoom row. Shown on a regular tab whose page is Loaded or
  whose Reader is open and whose URL has a key (section 4). Hidden in private tabs, on the start
  screen, while loading, on error and crashed pages, and on pages without a key. Decided in
  `ControlRules.siteComments`, one predicate, tested in `ControlRulesTests`. The tiles and the
  keep row are full (state-rules §4); a captioned chip does not fit the keep row on 375 pt
  (five captions need about 355 pt; the row has 327).
- **The pill, a glyph** (owner, 2026-12-07, build 2612070846: "add a site comments on there too
  that will always be there"): `text.bubble` at the resting pill's leading end, after the Messages
  glyph (which shows only with unread) and before Page Appearance, on every page with a key,
  loading too, and in the reader. Hidden in private tabs, on the start screen, on pages without a
  key, error and crashed pages, and while editing. `ControlRules.pillComments`; state-rules §3.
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
- **Header** (pinned, `SheetHeader`'s paper, margins and hairline): "Site Comments" in New York
  headline over the host in footnote, ink secondary; Done trailing, semibold accent. A grabber
  on phones (two detents).
- **The thread's first line,** scrolling with the comments (design, 2026-12-04: pinned, it cost
  the Duo's outer screen a line of every thread; at the top it is read at every opening):
  footnote, ink secondary, "Public. Not affiliated with this site." It shows over the empty
  state too, and not in the off states (there is no thread).
- **The list** is flat on the sheet's paper, one text column (16 pt margins, at most 680 pt wide,
  as the summary's): no cards, avatars or badges. A hairline (`paperHairline`, inset 16 pt)
  separates top-level comments; a sub-thread has none inside it.
- **A comment:** `@handle` (semibold footnote, ink) and the age ("now", "4m", "4h", "3d", "11mo",
  "2y"; footnote, ink secondary, 8 pt after the handle), 12 pt under the hairline; the text in
  body, ink, 2 pt under them; then the **action line**, one 44 pt row: at its leading end the
  sub-thread's button (a root with replies), at its trailing end Reply (text), the heart with its
  count, and the `ellipsis` menu button, 24 pt apart. All footnote semibold. Reply, the empty
  heart, its count and the ellipsis are ink secondary: on every row, they stay quiet (design: the
  accent on every row read as noise). The accent marks state and the way in: `heart.fill` and
  its count once liked, the sub-thread's button, links, Post. The count hides at 0. A friend's
  comment is not marked: it is simply higher.
- **Sub-thread:** collapsed, the action line's leading button, "2 Replies" (accent, footnote
  semibold), on the text's margin. A tap expands it in place: replies indented 16 pt, oldest
  first, the first 20, then "More Replies" (accent, same style, indented 16 pt) while more
  exist. The button reads "Hide Replies" while open (the text crossfades, nothing moves; no
  chevron). A reply to a reply shows the replied-to handle before its text, in ink secondary.
  Expanded state lasts while the sheet is open. Posting a reply expands its sub-thread and
  scrolls to the new reply. From the first accessibility text size the sub-thread's button takes
  its own line under the action line, and the handle and age stack.
- **The comment's menu:** a long press on the comment, or the `ellipsis` button (44 pt) at the end
  of its action line, opens the same menu (each item also a VoiceOver action): Reply, Like or Unlike, Copy Text,
  Send in Messages (signed in, with at least one conversation), then Report, Block @ana; on one's
  own: Delete (destructive, no confirmation: it affects one item; ui-reference "Confirmations").
- **Composer,** pinned to the bottom and riding the keyboard, on the sheet's paper under a
  hairline (the header's mirror; no glass, it is part of the sheet): a field "Add a comment"
  (body; ink at 7 % as its ground, the sheets' search field's; 36 pt at one line with an 18 pt
  continuous corner, so one line is a capsule) that grows to 5 lines or a quarter of the sheet's
  height, whichever is less, then scrolls inside itself, and Post (`arrow.up.circle.fill`, 30 pt,
  accent, beside the field's last line) shown only with text. While replying, a capsule above the
  field (footnote, ink secondary, the field's ground): "Replying to @ana" with `xmark` to
  cancel. Over 450 characters a counter appears between the field and Post ("12" left, footnote,
  ink secondary), red at 0 and below, and Post dims past 500. Signed out, the field's place
  holds the one button in the field's shape (44 pt): "Sign In to Comment", body semibold, accent.
  Paused or banned, one centered footnote line in ink secondary.
- **Empty thread:** `PaperEmptyState` (`text.bubble`): "No comments yet." The composer is the one button
  (signed out: "Sign In to Comment").
- **A thread that can't show** is the same centered symbol and sentence, alone: `wifi.slash`
  "You're offline." and `exclamationmark.bubble` "Site Comments couldn't load.", each with Try
  Again (the summary's: prominent, accent, large); the off states with `text.bubble` and no
  button. No composer, no first line.
- **Resize, fold, rotation:** the sheet keeps its host, its scroll position (the comment at the
  top stays at the top), expanded sub-threads, the draft, the reply target and the field's focus.
  Checked with the keyboard up on every matrix row named in section 14.
- **Accessibility:** every control is at least 44 pt (Reply, the heart, the replies button);
  text grows with Dynamic Type and wraps (handle and age stack from the first accessibility
  size). VoiceOver names states: the heart is "Like" with "Selected" once liked and the count as
  its value; the replies button "2 Replies, collapsed" or "expanded"; a pending comment
  "Sending"; the counter "12 characters left". After a menu, the report sheet or the Passport
  screen closes, focus returns to the control that opened it (the comment's menu button, or the
  composer's "Sign In to Comment"); after a sign-in for Reply, to the reply field.
- **Loading:** nothing for 0.5 s, then the system's small progress indicator centered.
- **Load failures** (one sentence each, with Try Again): "You're offline.", "Site Comments couldn't
  load." Off states, no button, and they win over everything else in the sheet: "Comments are off for this site." (host off), "This site's owner turned off Site Comments." (opted out), "Site Comments are
  off right now." (global off), and with read-only the list shows and the composer reads
  "Commenting is paused right now."
- **Post failures.** Until the server answers, the comment shows only as the faded pending row
  (motion table). On any failure the pending row goes, the text goes back into
  the field with the reply target, and one line under the field says why. Try Again shows only
  where a retry can help: offline or a server error ("You're offline." / "Couldn't post.").
  Refusals keep the draft and name the cause with no Try Again: "This comment can't be posted.",
  "Links can be posted after your first week.", "You already posted this.", and for a limit, the
  real wait from `retry_after_s`: "You can post again in 4 min." (seconds under a minute,
  hours over an hour). A limit dims Post until its wait has passed, then the line goes; any
  other line goes when the draft is edited (it was about the words that were refused). Try
  Again with the same words sends the same comment id, so a post whose answer was lost is never
  stored twice. At the accessibility sizes Try Again sits under the sentence.
- **What can act, one predicate per action** (`SiteCommentRules`, used by the buttons, the menu
  and VoiceOver alike): Reply and Like show when signed out (they lead to sign-in) or when signed
  in, not banned, the mode is `on` and the host is `open` or `slow`; otherwise they are left out.
  Unlike (on a comment this phone liked) shows when signed in and not banned, in every mode.
  Report shows signed out (it leads to sign-in) and signed in and not banned, in every mode;
  Delete shows on one's own comments when not banned, in every mode, as the server allows.
  Copy Text always; Send in Messages when signed in with a conversation.
- **One post at a time.** While a post is pending, the field is empty and disabled ("Posting…"),
  so a failure that returns the text never overwrites a newer draft.
- **Links in a comment** show in the accent, as their host in ASCII followed by the path cut to 24
  characters with "…" (`nytimes.com/2026/12/04/tech…`), never the raw text, so the reader sees
  where it goes. A tap opens it in a new regular tab beside the page, through the same entry point
  as a link tapped in a page, so a link that belongs to an installed app follows the app-links
  plan (branch `app-links`, Safari-style handoff) with nothing of its own here. The sheet closes
  as the tab opens; the new tab's first-page Back returns to the page it came from (state-rules
  §8), and reopening Site Comments starts at the comment the link was in (its id is kept in memory
  for that host while the app runs). The load sends no `Referer` and has no opener, so the target
  site learns nothing about the thread. A long press on a link opens Plain's link menu (Open in New
  Tab, Open in Private Tab, Copy Link, Share; ui-reference "Context menus on links") with the full
  address as its title; the comment's own menu stays on the `ellipsis` button and the long press
  elsewhere. VoiceOver reads a link as "Link, nytimes.com" and offers Open as its action. No
  haptic: the tab opening is the answer.
- **Like and delete failures.** The heart and count, or the deleted row, go back to what they
  were, and a toast says why in one line ("You're offline.", "Couldn't like.", "Couldn't
  delete."): a lifted paper capsule (`paperCard`, a hairline, a soft shadow; subheadline) over the
  list's foot, above the composer, for `FixedChoices.toastDuration`. Not glass: over the sheet's
  own paper glass has nothing to show. No Try Again: the control itself is the retry. No haptic beyond the `selection` already played.
- **Signed out.** Reply, Like and Report stay visible (they are what the thread offers); a tap
  opens the Passport screen. After sign-in the sheet returns as it was: Like is done once, Reply
  focuses the field with its target, Report opens its categories. If the sign-in is cancelled,
  nothing happens. This is the one place outside Messages that mentions an account (placement
  §6 gains it as an exception), and only where an action needs one.
- **A banned account** reads, and its composer is replaced by moderation's notice line.

### Motion and haptics

| Moment | Motion | Haptic |
|---|---|---|
| Sheet opens | The system's sheet | None (a sheet opening plays nothing) |
| Rows arrive | Fade in where they stand, `Motion.suggestionFade` (0.12 s, linear), as the address bar's rows; no stagger | None |
| Post | The list makes room (`Motion.reflow`) and the new comment is uncovered in it, at the top (its sub-thread for a reply), at 60 % with "Posting…" where its age will be, until the server answers; then full, `Motion.quick` | `success` when the server accepts (an outcome after a wait); `failed` with the post failures above |
| Like | The heart fills at once and pops: to 1.22 in 0.08 s, back on `Motion.cardReturn`'s spring (0.32 s, bounce 0.12); the count rolls (`contentTransition(.numericText())`). Unlike: no pop | `selection` (a state changed in place) |
| Expand, collapse replies | The list makes or closes room, `Motion.reflow` (`.snappy(0.3)`), and the sub-thread is uncovered from its top edge (covered from its bottom) on the same animation, so no row's words show through another's; the button's text crossfades | None |
| Delete own | A row that goes: the list closes over it (the row lets go of its ink in `Motion.stepFadeOut` and is covered from its bottom edge as the rows under it rise), `Motion.reflow`; a root with replies crossfades in place to "Deleted comment" (`Motion.crossfadeDuration`) and its replies stay | `close` |
| Report sent | After the server accepts it, the report sheet closes and the list closes over the comment (`Motion.reflow`) | `success`, with the collapse |
| Post and the reply capsule coming and going, the counter | `Motion.quick`, fade (Post also grows from 60 %) | None |
| A state replacing another (a thread that turned off, a retry) | The old state fades out (`Motion.stepFadeOut`, 0.08 s), then the new one in (`Motion.suggestionFade`): two states' words never show at once, as the import screen's steps | None |
| Opening at a shared comment | Scrolls to it; its ground holds the accent at 12 % for 1 s, then fades `.easeInOut(Motion.crossfadeDuration)` | None |
| Reduce Motion | Nothing moves: a change that would move rows (room made or closed, Post arriving, the heart) applies at once inside one crossfade of the sheet (`Motion.crossfadeDuration`, as `Motion.crossfade`); no pop; the tint holds and fades the same way | Unchanged |

Every value is one `Motion` already has (design, 2026-12-04): Site Comments adds none.

System controls keep their own haptics (the context menu, the report picker); Plain adds none to
them, and none from the pointer or key commands (ui-reference haptic rules 7 and 8).

New haptic uses join the inventory in `docs/research/haptics.md` and its checklist.

### Strings

Every string, all new:

| Where | Text |
|---|---|
| Page sheet row | "Site Comments" · value: the host |
| Header | "Site Comments" · the host |
| Header line | "Public comments from people who use Plain. Not run by nytimes.com." (the host by name; msg-ux-rest, 2026-12-05) |
| Empty | "No comments yet." |
| Field | "Add a comment" |
| Replying | "Replying to @ana" |
| Signed out | "Sign In to Comment" |
| Sub-thread | "1 Reply", "2 Replies", "More Replies", "Hide Replies" |
| Deleted parent | "Deleted comment" |
| Menu | "Reply", "Like", "Unlike", "Copy Text", "Send in Messages", "Report", "Block @ana", "Delete" |
| Link menu | Plain's existing link items: "Open in New Tab", "Open in Private Tab", "Copy Link", "Share" |
| Report categories | Moderation §3's five, unchanged |
| Composer, more | "Posting…" (the field, and a pending comment's age), "Post", "Cancel Reply" (VoiceOver) |
| Sub-thread, shared reply | "1 More Reply", "2 More Replies" (above a reply opened from a card) |
| Report sheet | "Report", "Cancel", "Send", "Add a note (optional)", "Plain reads every report within 24 hours.", "Couldn't send the report." |
| Banned | "Your account was ended for breaking rule 6." (moderation §7.4) |
| Toasts | "You're offline.", "Couldn't like.", "Couldn't delete." |
| Errors | "You're offline.", "Site Comments couldn't load.", "Couldn't post.", "Comments are off for this site.", "Site Comments are off right now.", "Commenting is paused right now.", "Links can be posted after your first week.", "This comment can't be posted.", "This link can't be posted.", "Only 2 links fit in a comment.", "You already posted this.", "You can post again in 4 min.", "This comment is no longer here." |
| Card (in Messages) | the host · `@handle` · the comment's text, up to 3 lines |

VoiceOver: a comment reads "@ana, 4 hours ago, <text>, 12 likes, 2 replies"; the row reads
"Site Comments, nytimes.com".

### Signposts

`comments.link` (link tap to the new tab's first paint), `comments.open` (row tap to first rows on screen, or to the empty or failure state),
`comments.page`, `comments.replies`, `comments.post` (tap to server answer), `comments.like`,
`comments.friends` (the index match and `get`). A perf budget `commentsSheetMs` (row tap to the
sheet's first frame, network excluded) goes in `perf/budgets.json`; the network part is
signposted, not budgeted. Nothing runs at launch or on page load: the client is created on the
first tap.

## 9. Sharing a comment in Messages

- The card is a copy: deleting, removing or expiring the comment does not change cards already
  sent, and the privacy text says "People you send a comment to keep their copy."
- Long press → Send in Messages opens the Messages composer (person picker) with a card. The
  card is an ordinary protocol `card` body, built on the sender's phone: `url`
  `https://plainbrowser.com/c#<host>/<comment id>` (in the fragment, so no web server or edge log
  ever sees the host or the id, even when the link is opened outside Plain), `title` the host, `author` the handle,
  `caption` the comment's text. No protocol or wire change; it is end-to-end encrypted like any
  card.
- The recipient's own URL recognizer knows Plain's `/c` path, checks the fragment with section 4's
  rules and a UUID check (anything else is an ordinary link card), and draws a Site Comments card: the
  host's first letter on Plain's site tile (no favicon fetch) and the host, "Site Comments" as
  the card's kind (footnote, ink secondary: beside the host where both fit, else under it, the
  host on up to two lines), `@handle`, the text up to 3 lines; the post card's paper, 18 pt
  corner, hairline and 12 pt insets.
- A tap opens a child tab loading `https://<host>/` (as any card opens, plan §4) and the Site
  Comments sheet over it at that comment: one `one` request for the id, without an account. A
  shared reply shows under its parent alone, its sub-thread opened to it, with "2 More Replies"
  above it to load the rest; the sheet scrolls to it and VoiceOver focus lands on it. The
  thread's own state wins: with the host or the service off,
  the sheet shows that state alone. Otherwise, a comment that is gone (deleted, expired, removed,
  hidden) opens the thread at the top with "This comment is no longer here." above it.
- Outside Plain, `plainbrowser.com/c` is one static page with "Open in Plain" and the App Store
  link. It shows no comment and the server renders nothing per comment.

## 10. Moderation and safety

Comments are public and not encrypted, so Plain can read them. Moderation reuses the Messages
machinery and adds only what a public, readable surface needs.

### Rules

Moderation §3's nine rules apply as written. The terms page adds one line for comments:
"10. **Others' work.** No copying long passages of articles or other people's work." Its report
category is 5 (Something else). The header line says the thread is not the site's.

### Filters, before a comment is stored

- **Word filter:** slurs, hate terms and sexually explicit terms. Production's list is private:
  the `PLAIN_BLOCKED_WORDS` variable, which replaces the built-in
  `server/internal/wordlist/blocked-words.txt` (owner-maintained, seeded from LDNOOBW and
  trimmed; decisions 2026-12-06). Dev and tests use the built-in list
  (docs/research/private-tuning-design.md). Body and entries are both folded (NFKD, lowercase, accents
  dropped) and split into words at every character that is not a letter or digit; a match is an
  entry's words in a row (the last maybe plural), or run together as one word. Never part of a
  word. A match: `422 blocked_text` ("This comment can't be posted."). It is a
  floor, not a judge; reports do the rest. Each refusal counts: past 10 in a UTC day, the
  account's posts answer `429 rate_limited` until the next day, so the private list cannot be
  read out by probing it (decisions 2026-12-09).
- **Links:** section 7.
- **Link filter:** a link whose host, or any parent domain of it, is in
  `server/internal/comments/blocked-hosts.txt` (owner-maintained; it starts with the common URL shorteners,
  so the host a reader sees is where the link really goes) is refused `422 blocked_link` ("This
  link can't be posted.").
- **Duplicates:** a body whose bytes, after section 7's trimming, equal another comment or reply
  by the same account on the same host created in the last 24 hours: `422 duplicate`.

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
| Reads (no account), per address | 120 | 120 | minute, in process memory only, keyed by auth's address HMAC; `429 rate_limited` |

### Report, hide, review

- **Report** from the menu: a category (moderation §3), an optional note (280 scalars), then,
  once the server accepts it, the comment leaves the reporter's view. `POST
  /v1/comments/{id}/report`; one report per reporter per comment: a repeat, with any `report_id`,
  answers the first and changes nothing. The server stores a copy of the text, the author and
  the host with the report, so deletion by the author cannot erase the evidence.
- **No automatic hiding.** Reports never hide anything by themselves: the owner reads each within
  24 hours and decides with `comments hold`, `remove` or `ban`. So reports cannot be used to
  silence a comment, and there is no counter to game. Revisit with the public build's automatic
  protections (moderation §14).
- **A reported account that deletes itself** can still be banned: an open comment report counts as
  an open report for auth §8's pending case and moderation §7.5, exactly as a Messages report
  naming that account does, with the same locks (moderation §5.2 step 3).
- **Likes cannot brigade much:** they only nudge ranking on each phone (capped at 48 hours of
  rank), never hide or promote anything server-side. Like and unlike count toward the like limit
  only when they change the state.
- **The owner** gets the same "New report" push (shared 10-minute cap) and works from the same
  commands, 24-hour target, appeals and 90-day retention as Messages reports.

### `plain-server` additions (operations §9.5)

| Command | Does |
|---|---|
| `reports list` | Also lists comment reports, `kind = comment` |
| `comments show <id>` | The comment, its host, author, reports, and its parent for a reply (moderation §6.3's output escaping) |
| `comments hold <id>` | `visible` → `held`: hidden from all, sub-thread too, while the owner looks further |
| `comments remove <id> --rule <n>` | → `removed`: hidden from all, sub-thread too, for good; closes its reports |
| `comments restore <id>` | `held` → `visible` only; closes its reports with `no_action` |
| `ban <account> --rule <n> --comment-report <id>` | Moderation §7.1, with the comment report as the evidence: the reported comment's author must be the account. A ban hides every comment and reply of the account at once (the visibility rule checks `banned_at`), and an unban shows them again. The ban also deletes the account's likes, lowering each count; an unban does not bring them back |
| `comments host <host> open\|slow\|off [--reason <text>]` | The per-host switch. `off` hides the thread and refuses posts, replies and likes; used for a site owner's request (owner decision 2) and for a host under attack |
| `comments optout <host> add\|remove [--note <text>]` | The global list of sites whose owners asked for Site Comments off (owner, 2026-12-04). A host on the list is `opted_out`: reads, posts, replies and likes are refused for it, its comments are kept but hidden, and removing it from the list shows them again |
| `comments mode on\|read-only\|off` | The global switch in `settings.comments_mode`. `read-only` refuses posts, replies and likes; `off` refuses reads too |

All write `ops_log` rows, as moderation §6.2 does. No switch ever refuses a report, an unlike or
an author's delete: safety and removal work in every mode.

### Law and App Store (lawyer's read before any public build)

- **1.2 user content:** filter (word list, link rules and host filter, limits), report with a timely answer (24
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
  within 7 days (owner decision 2) by adding the host to the global opted-out list
  (`comments optout <host> add`).
- **The opted-out list is global and lives only on the server** (owner, 2026-12-04). The app keeps
  no copy. When Site Comments is opened for a listed host, `POST /v1/comments/read` answers
  `mode: opted_out` and nothing else, and the sheet shows "This site's owner turned off Site
  Comments." with no button. The server refuses every read and write for a listed host.

### Before the first public build (in addition to moderation §14)

A notice form on `plainbrowser.com/support` for people without Plain (site owners, rights holders,
DSA notices); the DMCA agent registered; a statement of reasons shown to an author whose comment
was removed; the lawyer's read covering this section. Not needed for the invited alpha, where
every writer is a known friend of the owner.

## 11. Server

Same Go binary, same Postgres, no new dependency. Code in `server/internal/comments/`.

### Tables

```sql
comments (
  id            uuid primary key,                 -- device UUIDv7
  host          text not null,                    -- section 4 key
  parent_id     uuid references comments(id) on delete cascade,  -- null: top-level
  reply_to      uuid,                             -- account replied to, replies only
  account_id    uuid,                             -- no foreign key (below); null once a deleted root's author is gone
  body          text,                             -- null for "Deleted comment"
  body_hash     bytea not null,                   -- SHA-256 of the request body, for retries
  state         text not null,                    -- visible | held | removed | deleted
  author_tag    bytea,                            -- 4 bytes, section 5; null when account_id is null
  like_count    int not null default 0,
  reply_count   int not null default 0,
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
               account_id uuid not null,         -- no foreign key (below)
               at timestamptz not null, primary key (comment_id, account_id));
create index comment_likes_account on comment_likes (account_id);

comment_reports (id uuid primary key, comment_id uuid, reporter uuid, category smallint,
                 note text, host text, author uuid, body_copy text, created_at timestamptz,
                 state text, hold bool, unique (comment_id, reporter));

comment_hosts (host text primary key, state text not null, reason text, changed_at timestamptz);
comment_optouts (host text primary key, requested_at timestamptz not null, note text);  -- the global site-owner list
-- a row only where the owner set one; no row means open
```

`settings.comments_mode` joins the existing settings row. No comment table has a foreign key to
`accounts`: a foreign key would take an implicit share lock on the account row inside a
transaction that already holds the guard, against auth's order (account row, then guard).
Delete Account and the ban remove or rewrite the rows explicitly (Transactions).

### Endpoints (wire additions, version 1)

| Method and path | Session | Body | Answer |
|---|---|---|---|
| `POST /v1/comments/read` | none | `host`, optional `cursor` | `mode` (`open`, `slow`, `off`, `opted_out`, `read_only`, `global_off`; with `opted_out` nothing else is returned), `comments` (30), `next` cursor, and on the first page `index` (base64url, 20-byte records: tag then id, section 5) |
| `POST /v1/comments/replies` | none | `host`, `parent_id`, optional `cursor` | `replies` (20, oldest first), `next` |
| `POST /v1/comments/get` | none | `host`, `ids`: exactly 8 distinct comment ids | the live top-level comments of that host among those ids, at most 8 |
| `POST /v1/comments/one` | none | `host`, `id` | the comment, and its parent for a reply; `404 not_found` when gone |
| `POST /v1/comments` | bound session, idem by `id` | `id`, `host`, optional `parent_id`, optional `reply_to`, `body` | `201` the comment. A repeat with the same id, account and body hash returns it; any other `409 id_reused` |
| `DELETE /v1/comments/{id}` | bound session, the author | | `204`; repeat `204` |
| `PUT` / `DELETE /v1/comments/{id}/like` | bound session | | `{like_count, liked}`; repeats change nothing |
| `POST /v1/comments/{id}/report` | bound session | `report_id`, `category`, optional `note` | `202`; a repeat for the same comment answers the first |

**Visibility, one rule for every read route and the index.** A top-level comment R is *live* when
R's state is `visible` or `deleted`, `now() < R.expires_at`, R's author (if any) is not banned, its
host is not `off` and `comments_mode` is not `off`. Read routes return R only if live. A reply is
returned only if its root is live, its own state is `visible` and its author is not banned. The
index lists only live roots. `one` and `get` apply the same rule, so no route reaches a hidden
sub-thread. There is no read cache: every read is a fresh indexed query, so a removal, ban or
expiry is in effect for the next read.

A comment in an answer: `id`, `author` (`account_id`, `handle`; absent for a deleted parent),
`reply_to_handle` (replies, when that account exists), `body`, `created_at`, `like_count`,
`reply_count`, `state` (`visible` or `deleted`). A cursor is opaque: base64url of
`(created_at, id)` of the last row.

New error codes: `400 bad_host` (the server runs section 4's check and refuses anything a device
would not send), `403 comments_off` (host off or global off), `403 read_only`, `422
blocked_text`, `422 links_not_allowed`, `422 too_many_links`, `422 blocked_link`, `422 duplicate`, `429 host_busy`. Existing:
`rate_limited`, `account_banned`, `not_found`, `malformed`, `too_large` (16 KiB request limit for
every comment route).

### Transactions

**Lock order** (after the wire's and moderation's existing locks, never before): the actor's
`account_guard` (wire lock 1) first; then `rate_counters` rows, by the atomic upsert of
moderation §4.2; then `comments` rows, top-level rows before replies, each group in ascending id.
`settings` and `comment_hosts` are read without a lock by request paths (a switch that changes
during a post takes effect from the next request; accepted). The expiry job, Delete Account and a
ban lock comments in the same order.

- **Post:** guard; session recheck; ban check; then the id: if a comment with this id exists, the
  same account and body hash answer `201` with the stored comment and nothing else runs (a retry
  after a lost answer), anything else `409 id_reused`; then `comments_mode` and the host's row
  (unlocked); filters; limits: the per-account counters, then the host-wide counter
  `(nil account, kind = host_minute, scope = host)` by the same upsert, which serializes concurrent posts on that
  row, so exactly 60 pass in a minute; for a reply, the parent `FOR UPDATE`, which must be live
  (the visibility rule), top-level and of the same host; set its `reply_count + 1`, `last_reply_at
  = now()`, `expires_at` per section 7; insert with `created_at = now()`.
- **Like:** guard; the comment `FOR UPDATE` (its root first for a reply); it must be readable by
  the visibility rule; insert `ON CONFLICT DO NOTHING`; `like_count + 1` and the like counter only
  if inserted. **Unlike:** guard; the comment `FOR UPDATE`; delete the caller's like row if any and
  lower the count; no visibility or mode check, so an existing like can always be taken back.
- **Delete:** guard; for a reply, its root then the reply, `FOR UPDATE`; section 7's delete rule.
- **Report:** guard; the comment `FOR UPDATE`; insert `ON CONFLICT (comment_id, reporter) DO
  NOTHING`, answering the stored report either way; counted toward the daily limit only if
  inserted. After commit, the owner push.
- **Delete Account** (operations §5.1 step 2, one more line): lock, in the order above, the roots
  and replies it wrote, the roots of its replies and the comments it liked; delete its likes
  (`like_count − 1` each); delete its replies (`reply_count − 1` on each root); then for each
  root it wrote: without replies, delete it; with replies, clear `account_id`, `author_tag` and
  `body`, and set the state: `visible` becomes `deleted`; `held` and `removed` become `removed`;
  and every root of an account that is banned when it deletes itself becomes `removed`. So a
  deletion never makes a hidden sub-thread readable.
- **Ban:** moderation §7.1's transaction gains one step after its locks: lock the comments the
  account liked, in the order above, delete its likes and lower the counts.

### Cost

- No cache. A read is one indexed query (`comments_top`, a 30-row range) joined to `accounts`.
- The `index` costs one indexed query of at most 1,030 rows (20 bytes each, 20 KB raw) on the
  first page only.
- At the alpha's 200 accounts the load is noise. At 100k users, 10 % opening one thread a day is
  about 0.1 read a second on average; one small machine holds it.

### Jobs (operations §5.4 additions)

`expire_comments`, daily: delete top-level rows with `expires_at < now()` in batches of 1,000,
each batch locking roots then replies in the lock order (the cascade removes replies and likes).
Reports keep their copy. `expire_reports` (moderation §9) also expires `comment_reports`, with the
same holds.

### One-line additions to the other specs

- **Wire (`messages-api.md`):** add section "Site Comments" with the endpoint table above, the
  error codes above, the 16 KiB limit, and "no session" read routes in "Who may call what".
- **Operations (`messages-operations.md`):** §4 gains `comments`, `comment_likes`,
  `comment_reports`, `comment_hosts`; §5.1 step 2 gains the Delete Account line above; §7.7
  notes that comment deletions after a restore point come back; §5.4 gains
  `expire_comments`; §9.5 gains the commands of section 10; §9.4 notes that read routes log the
  route template only, like every route.
- **Moderation (`messages-moderation.md`):** §3 gains rule 10; §4.1 gains the comment limits;
  §4.2's `rate_counters` gains a `scope` column (empty for per-account counters, the host for the
  per-host ones; the host-wide counter uses the nil account id); §5.2 step 3's locks and §7.5's
  pending case count comment reports; §6.2 the commands; §7.1
  `--comment-report` and the likes step; §9 comment reports keep their text copy 90 days.
- **Auth (`messages-auth.md` §8):** "an open report" includes an open comment report naming the
  account (its `author`). **Protocol:** none (a comment card is a `card`).
- **Plan §3.1:** the promise text, amended on this branch (owner decision 1). **Plan §9:** a line
  pointing to this doc's section 5.

## 12. In the app

| Layer | New |
|---|---|
| `BrowserCore` | `CommentHost` (section 4, with the IANA TLD list as a bundled resource), `ControlRules.siteComments`, `CommentRank` (section 5), `FixedChoices` "Site Comments" (500, 30, 20, the rank shifts, the 0.5 s delay, 1,000, 8) |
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
  sentinel host); the `get` request is sent on every first page whose index has 8 or more distinct
  tags, with and without friend matches, always 8 prefixes of 8 distinct tags; none below 8 tags; nothing is fetched on navigation (UI test over 20 page loads).
- **Ranking:** a friend's comment of 20 h ago ranks above a stranger's of now; likes shift
  `6 h × log2(1 + n)` capped at 48 h; ties by id; a later page never reorders the earlier ones.
- **Links:** shared parser fixtures (http, https, `www.`, trailing punctuation, parentheses,
  `javascript:` and `plainbrowser:` never linked, IP and `localhost` and port hosts as text, IDN
  hosts shown in ASCII); the shown text is host plus 24 path characters; a tap opens a new tab
  with no `Referer` and no opener and closes the sheet; an app link goes through the shared
  link-opening entry point (asserted with a fake); Back returns to the page; reopening lands on
  the comment; the long-press link menu; 3 links refused; a shortener host and a subdomain of a
  blocked host refused.
- **Server:** body limits and characters; links for a 6-day and a 7-day account; word filter after
  NFKC; duplicate; each limit at, over, and across the window; `host_busy` with 61 concurrent
  posts (60 pass); reply to a reply refused unless it names the top-level parent; reply on an
  expired, held or other-host parent refused; expiry math at 365 and 730 days; the job cascades;
  delete with and without replies; like twice and unlike twice under concurrency (count exact);
  a repeated report changes nothing; reports never hide by themselves; every state move of
  section 7, and the refused ones (restore of `deleted` or `removed`); an author's delete of a
  held comment makes it `removed`; a held, banned or expired root hides its replies on `replies`,
  `one`, `get` and the index; expiry takes effect at `expires_at` before the job runs; a ban hides
  and an unban shows; a ban removes likes; a post retried after a lost answer returns the stored
  comment, not `duplicate` or a limit; `get` returns at most 8 comments for 8 ids; Delete Account
  of an author with a held, a removed and a visible root with replies leaves none readable but
  the visible one, as "Deleted comment", with no tag in the index; a banned author's deletion
  leaves every root `removed`; reports, unlikes and deletes work under host `off` and global
  `read_only`; Delete Account adjusts counts; host `off`, `slow`, global `read_only` and
  `off`; `bad_host` for every "none" vector.
- **UI:** `-PlainTestComments` with a scripted client: empty, loaded, sub-thread expand and
  collapse, post, each post failure, signed out (each action, then sign-in and cancel), host off,
  opening from a card, fold and resize with a draft; `matrix.sh --quick` rows `se`, `17`, `max`,
  `duo-outer`, `duo-inner`, `ipad-mini`, `ipad-pro-land`, and once each from the full tier
  `se-land`, `max-land`, `duo-inner-portrait`, `se-ax3`, `17-xxxl`, `17-dark`, `17-motion`,
  `ipad-pro-third`, `ipad-stage-small`; each with the keyboard up, and signed in and out.

## 15. Accepted limits

- Ranking is per loaded page: a much-liked old comment on page 4 does not rise to page 1. The
  server stays a plain time-ordered list.
- Friends deeper than the newest 1,030 top-level comments of a host are not lifted, and a
  thread with fewer than 8 distinct older authors gets no lookup.
- The friends lookup shows the server eight authors per read, with no account (section 5).
- Without a public suffix list, `www.` folds even above a public suffix (`www.github.io` is
  `github.io`). No real site is split by it.
- A comment deleted after a database restore point comes back with the restore.
- An owner switch (host or global) can let through a post already past its check.
- A comment cannot be hidden from someone you blocked: it is public.
- Expiry deletes good conversations too, by design, after a year of silence.

## Owner decisions

1. **The privacy promise amendment** (section 5, "Privacy text"). **Decided (owner,
   2026-12-04): yes**, in the words: "Plain has a server only for Messages and Site Comments. When
   you open Site Comments, Plain asks for that site's comments by the site's name only, without
   your account, and keeps no record of the request." Plan §3.1 is updated on this branch.
2. **Site owners can switch their host off on request** (section 10). **Decided (owner,
   2026-12-04): yes**, honored within 7 days.

## Review history

- 2026-12-04, round 1 (Codex adversarial: 13 blocking, 3 polish; Codex UX: 5 blocking, 2 polish).
  Fixed, mostly by narrowing: reads described as "no account", not anonymous, with the address
  correlation said plainly; the friends `get` is sent on every first page with 8 or more distinct
  older authors, match or not, with 8 distinct tags; folding is `www` only, repeated, so keys are
  fixed points; hosts display in ASCII; the comment link carries host and id in the fragment; one
  visibility rule (state, expiry by server clock, banned author, host and global off) for every
  read route and the index; a comment state machine where deletion never loosens moderation and
  restore never undoes deletion; no automatic hiding by reports, and repeats change nothing;
  comment reports count for the pending case at account deletion; one lock order, unlocked
  switches, an atomic host-wide counter; a ban deletes the account's likes; no read cache.
  Polish: retention and restore limits in the privacy text, exact duplicate and word-filter
  rules, `reply_to` membership, like-limit counting. UX: composer height bound and state kept
  through resize, fold and rotation, a wider matrix list with the keyboard up; signed-out actions
  open the Passport screen and resume (placement §6 exception); 44 pt targets and named
  VoiceOver states; off states win over a shared comment's notice; post failures name the real
  cause and wait, Try Again only where it helps; shorter wording; the shared-comment tint holds
  then fades with the standard crossfade.
- 2026-12-04, round 2 (Codex adversarial: 6 blocking, 2 polish; Codex UX: 4 blocking, 1 polish).
  Fixed: Delete Account never makes a hidden root readable (held and removed become `removed`, a
  banned author's roots become `removed`) and clears the author tag, and the index leaves out
  authorless roots; no foreign keys to `accounts`, so posting takes no implicit lock against
  auth's order; a retried post resolves its id before filters and limits; the index and `get`
  use full ids (index cut to 1,000 entries), so `get` returns at most 8; switches never refuse
  reports, unlikes or an author's delete. Polish: rate-counter retention disclosed; `bad_host`
  for any key normalization would change; stale "three reports" and "anonymous" wording removed.
  UX: a visible `ellipsis` menu button beside the long press; one availability predicate per
  action across buttons, menu and VoiceOver; like and delete failures restore the state with a
  one-line toast; one post in flight with a disabled field.
- 2026-12-04, round 3, the last allowed (Codex adversarial: 2 blocking, 3 polish; Codex UX: 3
  blocking, 1 polish). Fixed in text, **not re-reviewed**: unlike has no visibility or mode check;
  a banned account is offered no Report or Delete (auth §7.3 refuses them; Delete Account stays);
  Unlike has its own predicate, shown in every mode; deleting a root with replies crossfades to
  "Deleted comment" instead of collapsing; a shared reply opens under its parent alone, focused,
  with the rest one tap away. Polish: `rate_counters` gains a `scope` column (moderation §4.2
  addition); the heart is accepted as device-local and reconciled from each answer; the privacy
  text says people keep a shared comment's copy; VoiceOver focus returns to the invoking control,
  or the reply field after sign-in. No blocking finding is known to remain; these last fixes are
  narrowings and should be checked once by the build's Codex code review.
- 2026-12-04, owner correction (not a review round): links in comments are tappable and open in a
  new tab, following the app-links plan for installed apps, instead of plain text. Kept: no links
  under 7 days; added a host filter (shorteners first), 2 links a comment, links shown as their
  host and path, one shared link parser, no `Referer` or opener. Strings, signposts and tests
  updated. No Codex round: it does not change the privacy design (a tap is an ordinary
  navigation; Plain's server sees nothing).
