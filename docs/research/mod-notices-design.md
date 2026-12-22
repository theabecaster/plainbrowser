# Moderation notices and appeals: design

Status: 2026-12-09, branch `mod-notices`. Design only: nothing is built until the lead has read it (owner, 2026-12-09).
Owner, 2026-12-09: actions on reports "should notify the appropriate parties … don't overdo it,
sometimes people don't have to know … some sort of screen that shows what happened; others can
appeal".

Related lanes, not repeated here: `report-alerts` (operator email alerts, auto-hold, rule 11,
`--json`, `docs/moderation-cli.md`, migration `0030`) and `mod-tui` (`tools/plain-mod`). This
lane adds the affected person's side and the operator commands it needs. Its migrations are `0031_report_revisions` and `0032_mod_notices` (2026-12-10: the loader refuses a gap, so the branch numbers after dev's `0030`; whichever of this and `new-device-journey` lands second renumbers; the revisions and the change counts come first, so every change of a target after a decision is counted; 0031 takes short table locks, each wait capped at 3 seconds and retried, 0031 also adds the insert triggers that refuse an id a decision still names, and 0032 alters no existing table and takes row locks only, docs/messages-prod-deploy.md).

## 1. What exists (origin/dev ec890a58)

| Action | The affected person sees | The reporter learns | Logged |
|---|---|---|---|
| `comments hold` (and the coming auto-hold) | Nothing. The comment and its replies leave every reader's thread, the author's too (reads carry no account, so the server cannot show an author their own hidden comment) | Nothing | `ops_log` (comment id) |
| `comments remove --rule n` | Nothing. The comment is gone for good; no word, no rule, no way back (`comments restore` takes only `held`) | Nothing. Their report closes as `removed` on the server | `ops_log` (comment id, rule) |
| `comments restore` | Nothing; the comment is back | Nothing. Report closes `no_action` | `ops_log` |
| `ban --rule n` | Every session is restricted (`403 account_banned`): only `GET /v1/account`, `GET /v1/account/status`, re-authentication, Sign Out and Delete Account answer. Messages is replaced by the Passport's ban notice: "Your account was closed", the rule's title, a link "Think it's a mistake? Ask for a Review" to the support web page (an email address), Sign Out, Delete Account. Site Comments still reads; the composer's place holds the ban's line. Browsing is untouched. Their comments leave every thread; their pushes stop. They learn of it only when they open Messages or a call fails | Nothing | `sanctions`, `ops_log`, the `banned/` object, tombstones (these outlive Delete Account) |
| `unban` | Nothing said. The next status check finds the account active and Messages returns | Nothing | `sanctions`, `ops_log` |
| `reports close --outcome no_action` | Nothing (never knew) | Nothing beyond "Sent to Plain." at send time | `ops_log` |
| `comments host slow\|off`, `optout`, `mode` | Everyone alike: the sheet's off line ("Comments are off for this site.", "This site's owner turned off Site Comments.", "Site Comments are off right now.") or the post limit's words | n/a | `ops_log` |
| Ban's side effect: the inviter's `invite_hold` | Nothing (the invite gate is off; dormant) | n/a | n/a |

Appeals today: an email to the support address, answered within 14 days (moderation §7.6).
Nothing in the app records one.

Gaps: a removed comment's author is punished without a word; a banned person is told only where
Messages was; an appeal leaves the app and has no state; an unban is silent.

## 2. Research

Sources and their dates are in §15. "Not verified" marks what no primary source was opened for.

### EU Digital Services Act (Regulation (EU) 2022/2065, in force for all providers since 2024-02-17)

- **What Plain is.** Site Comments stores comments and shows them to anyone: a "hosting
  service" (Art. 3(g)(iii)) that "disseminates information to the public" (Art. 3(i), (k)), so
  an "online platform" unless the feature is "minor and purely ancillary". Recital 13's
  ancillary example is a newspaper's own comment section; threads on every website, inside a
  browser, are closer to its counter-example. Treat Site Comments as an online platform.
  Messages is private messaging "between a finite number of persons determined by the sender"
  (recital 14): not an online platform. Whether storing its ciphertext is "hosting" is not
  settled (not verified); this design treats a ban as if Art. 17 covered it.
- **Scope.** Services offered to people in the EU, wherever the provider is (Art. 2(1)), given
  a "substantial connection" (Art. 3(e)). Recital 8: targeting "could also be derived from the
  availability of an application in the relevant national application store". Plain is in scope
  once it is in EU storefronts.
- **Art. 17, statement of reasons: every hosting provider, no size exemption.** For a
  restriction on the ground of illegal content or the terms (removal, disabling or demotion;
  suspending the service; suspending or ending the account), the affected person gets a clear,
  specific statement, at the latest when it is imposed, where Plain knows how to reach them
  electronically. Contents: (a) the restriction; (b) the facts, and whether a notice or Plain's
  own look led to it; (c) any automated means; (d) the law, for illegal content; (e) the term
  relied on, with an explanation; (f) the redress open, "where applicable". Art. 17(2): none is
  owed for "deceptive high-volume commercial content". Recital 55: a restriction the person is
  not aware of ("shadow banning") is a restriction like any other. So a silent action is lawful
  only for spam, and a hold is a restriction from its first minute.
- **Art. 16, notice and action: every hosting provider.** Anyone can notify illegal content;
  the notifier gets a receipt (16(4)) and the decision with the redress open (16(5)).
- **Art. 19: Section 3 (Arts. 20 to 28) does not apply to micro and small enterprises.** That
  removes the formal complaint system of Art. 20 (complaints for six months after a decision),
  out-of-court bodies, the misuse rules and the statement database (Arts. 21, 23, 24(5): text
  not opened). Art. 15(2) removes the yearly report. A self-employed person is an enterprise
  (Recommendation 2003/361/EC, Annex Art. 1); micro is under 10 people and EUR 2 million. That
  a free app is an "economic activity" is assumed, not verified.
- **Still owed by a micro provider:** points of contact for authorities and users, the users'
  one not only automated (Arts. 11, 12); **a legal representative in the EU when not
  established there (Art. 13, no exemption)**; terms that state the restrictions, the
  moderation "policies, procedures, measures and tools", human review and the complaint rules
  (Art. 14(1)), enforced in a "diligent, objective and proportionate manner" (14(4)); telling
  law enforcement of a suspected crime against life or safety (Art. 18).

So the DSA requires Plain to tell the author of a removed or held comment, and a banned person,
what was done, under which rule and how to contest it; and to tell a reporter of illegal content
the decision. It does not require a formal complaint system, reports or dispute bodies while
Plain is this small. This design gives the notice and a light appeal that Art. 17(3)(f) can
point to. Two things stay outside it and go to the owner (§13): the EU legal representative,
and a lawyer's read before the first EU release.

### Apple guideline 1.2 (text of 2026-10-16)

Four things: "a method for filtering objectionable material", "a mechanism to report offensive
content and timely responses to concerns", "the ability to block abusive users", "published
contact information". No duty to give a banned user a reason or an appeal. This design exceeds
it.

### What others do

| Service | Removal or ban notice | Appeal | Reporter |
|---|---|---|---|
| Signal | No content moderation. Spam reports lead to a "proof of humanity" challenge; no notice or appeal process is documented (not verified) | None documented | Report carries no reporter identity |
| Telegram | Limits met on use | @SpamBot in the app; early release "impossible" for some | Not stated |
| Discord | "In-app message directly from Discord" with the post, the action and the policy; an Account Standing tab | Settings > My Account > Standing; some "can't be reviewed" | An email with the outcome for EU reports; detail withheld where it "could harm Discord or others" |
| Reddit | An inbox message with the rule, the action and how to appeal (search snippet; not verified) | Not verified | Not verified |
| Mastodon | Email by default since 3.5, and a strike record with the action, the moderator's text and the posts | "One appeal within 20 days" in the app (mastodon.social: 30 days, a different reviewer) | May ask whether action was taken; "not told the specific action", nor who else reported |
| Bluesky | Notice names the policy, the count and the end date; an in-app moderation inbox (beta, 2026-10) | In the inbox; a suspended user from the sign-in screen | An update on "whether action was taken" |
| YouTube | Email, notifications and a channel alert naming the content and the policy; a first violation is a warning | "Each strike only once"; within 6 months (a removal: 1 year) | Reporting History: Live, Removed or Restricted (snippet; not verified) |

The common shape: name the rule and the content to the author, in the app first; one appeal per
action, with a window; never name the reporter; tell the reporter at most "action was taken";
spam is the one case handled quietly.

## 3. The notification matrix

Principles: tell a person what was done to their own content or account, once, where they will
see it; tell nobody anything about someone else; never interrupt for something the person
cannot act on. "Notices" is the Passport screen of §4.

| Action | Author or target | Reporter | Other readers, chat members |
|---|---|---|---|
| Comment held (by hand, or automatically after reports) | **A quiet entry on Notices, no toast, no push, no email**: "Comment Hidden", with Appeal. A hold is a restriction from its first minute (recital 55), so it is recorded and can be seen and contested; it is not announced, because most holds end within a day | Nothing | Absent, with its replies; no marker |
| Held comment restored | The entry turns to "Decision Reversed"; no toast (nothing was announced) | Step 5 entry | Back |
| Comment removed | **Toast at the next open** ("Plain removed your comment on example.com", Show) and the entry: rule by name, their text, Appeal. No push, no email | Step 5 entry | Absent; no "removed by Plain" marker |
| Comment removed with `--silent` | **Nothing; not listed.** Only for deceptive bulk commercial spam (Art. 17(2)): rule 6, and the operator's written reason, both recorded. Never for a ban or a hold. It does not stop a spammer seeing the comment is gone (reads are public); it only withholds the rule and the timing | Step 5 entry | Absent |
| Removal reversed (appeal, or the operator's second look) | Toast ("Plain restored your comment on example.com", or "Plain reversed its decision on your comment" when the comment cannot come back) and the entry; step 4: a push | Nothing | Back, if it can be |
| Ban | **Toast at the next open** ("Plain closed your account", Show) and the Passport's ban notice with the rule, what it stops, and Appeal. Step 4: one push ("An update about your account") and **one email, only to an account that signs in with email**. An Apple-only account has no address on the server (Plain asks Apple for the name only), so it gets the app and the push | Step 5 entry | Their comments are absent. In chats nothing is said (as for a deleted account) |
| Unban, or a ban appeal that succeeds | Toast ("Your account is open again"); step 4: push, and the email | Nothing | Comments return |
| Appeal upheld | Toast ("Plain answered your appeal") and the answer on the entry; step 4: push; email only for a ban | n/a | n/a |
| Report closed `no_action` | The reported person: **nothing**, ever | Step 5 entry | n/a |
| Site thread slow, off, opt-out, global mode | Nobody singly: the sheet already says it to all | n/a | The sheet's line |

Always: nobody is told who reported or how many did. A ban's notice never says a report
existed (in a two-person chat that names the reporter). A comment's notice says "after
reports" only for the automatic hold, where it is the honest description of an automatic step
and at least three people are behind it.

**Accepted limits, stated plainly** (owner decisions in §13):

- Replies under a hidden or removed comment, and under a banned author's comment, go out of
  sight with it. Their authors are not told: their reply was not judged, and it returns with its
  parent. Telling every reply author would announce the parent author's sanction to others.
- A ban puts the inviter's invites on hold. The invite gate is off; it must not be turned on
  again before that hold has its own notice.
- A notice does not say whether a report or Plain's own look led to a decision by hand, for a
  comment or a ban (Art. 17(3)(b) asks for this "where relevant"). Reporter safety is the
  reason: in a short thread or a two-person chat it names the reporter. A lawyer should confirm.
- Plain decides on its terms, never on "this is illegal", so a notice names the rule
  (Art. 17(3)(e)) and no law (17(3)(d)). The facts are the comment itself; for a ban, one fixed
  line says what it was for ("For messages you sent.", "For comments you posted.", "For how the
  account was used."), never which messages: quoting them could name the reporter.

## 4. The in-app surface

**Notices.** A Passport row, shown only while the account has an entry. A paper sheet titled
"Notices"; what changed last comes first. Reached also from a toast's Show.

```
Notices                                  Done
─────────────────────────────────────────────
Comment Removed                        Dec 9
example.com
"the comment as they wrote it"
Spam and scams · Rules
A person at Plain decided this.
                                    [ Appeal ]
                              Appeal by Mar 9

Comment Hidden                         Dec 8
news.example
"another comment"
Hidden after reports. A person will decide.
                                    [ Appeal ]

Comment Removed                        Dec 2
blog.example
"a third"
Others' work · Rules
◷ Appeal sent Dec 3

Comment Removed                       Nov 20
shop.example
"a fourth"
Harassment · Rules
Plain kept its decision.
"The reply named a person and their street."

Decision Reversed ✓                   Nov 12
forum.example
"a fifth"
Your comment is back.
```

- An entry says, in the fewest words: what was restricted (the title, and for a ban "You can't
  use Messages or post comments. Your comments are hidden." with what it was for); when; the
  site and their own text (clipped to six lines; a tap opens it whole); the rule by its name,
  with "Rules" opening the terms; who decided ("A person at Plain decided this.", or the
  automatic hold's line); how to contest (Appeal, its date, and the terms). What Art. 17(3)
  asks for and an entry leaves out is listed under §3's accepted limits.
- State is shown, not explained: the Appeal button with "Appeal by <date>" (can appeal); a clock
  and "Appeal sent <date>" (waiting); "Plain kept its decision." and the answer (upheld); a
  check and "Decision Reversed" with "Your comment is back." only when it is readable again.
  When no appeal is open to the person (answered, window closed): "Questions:
  plainbrowser.com/support", so no entry is a dead end.
- **Appeal** opens a field in place ("What did Plain get wrong?") with a send arrow; no second
  screen, no confirmation. Sent: "Appeal sent" (`success`). A failure keeps the text: "Couldn't
  send. Try again." Offline: the draft stays, the arrow is off, "You're offline." If the server
  says an appeal already exists (a lost answer), the entry reloads and shows it.
- Loading failure: "Couldn't load." with Try Again. More than a page: the list loads on as it
  scrolls; a standing ban, waiting appeals and unseen entries come first. A server without
  Notices (`404`): no row at all.
- A hidden comment that is then removed is one entry that changes: "Comment Removed", the rule,
  and Appeal again, whatever was said about the hold.

**The toast** (the shell's toast, 4 s): one per change, the next time Plain is open with nothing
else up; if several changed, the gravest (ban, then removal, then answers). The app tells the
server it is about to show this entry at this revision, and shows the toast once the server
agrees; other entries stay unseen and get their own toast at a later open. Opening Notices
acknowledges the entries on screen the same way. No badge, no dot, no second reminder.

**A banned account.** The Passport's ban notice stays, with what the ban stops, the rule, and
"Think it's a mistake? Ask for a Review" now opening the appeal field in place, then "Appeal
sent", then the answer. Under it, the account's other entries. Sign Out and Delete Account stay.
When no in-app appeal is open (old server, window closed, answered) the support link shows, as
today.

**Not shown to anyone else.** No marker in a thread, no count on a profile, nothing in a chat.

## 5. The operator's side

Appeals join the report queue, in the CLI and the TUI. Every command that changes something
says what the operator believes the target is, and the server refuses when it is not.

| Command | Does |
|---|---|
| `appeals list [--json]` | Appeals waiting, oldest first: "waiting N h", `overdue` past 14 days. Works whatever the flag of §12 says |
| `appeals show <event_id> [--json]` | The event (kind, phase, rule, when, silent, revision, shown or not), the account, the comment's host, text and present state, the appeal's words, earlier appeals of the event, the account's earlier events and sanctions, the reports it rests on. Logs `appeals show` |
| `appeals uphold <event_id> --account <@handle\|id> --rev <n> [--answer <code>] [--note <text>] [--rule <n>]` | The decision stands. For a hidden comment it is the removal: `--rule` is needed, `--answer` and `--note` are refused (the removal and its rule are the answer, told as a removal), the event moves to `removed`, and that new decision can be appealed once (§8) |
| `appeals reverse <event_id> --account <…> --rev <n> [--note <text>]` | A comment: back to `visible`, or, when its row is gone (the thread expired), the decision alone is reversed. A ban: `unban`'s procedure. The person is told what is true |
| `comments hold <id> --account <…>`, the automatic hold | Record the event (`comment`, phase `hidden`) |
| `comments remove <id> --account <…> --rule n [--silent --reason <text>]` | Records the event, or moves a hidden one to `removed` (then `--rev` too). Refused on a comment already removed, and while an appeal waits (use `appeals uphold`). `--silent` only on a visible comment with no event: never on one whose hold the author may have seen |
| `comments restore <id> --account <…> [--rev <n>] [--mistake]` | Takes `held` and now `removed`. Reverses the event; a waiting appeal is answered `reversed` in the same transaction. `--rev` is needed when the comment has an event. A comment restricted before this shipped, or whose event has aged out, has none: it is restored with nothing to tell |
| `ban <account> …` | Records the event, with what it was for from the evidence given (`--report`: messages; `--comment-report`: comments; `--reason`: the account's use). On an account already banned it changes nothing and says "already banned (rule n)"; it only writes the `banned/` object again if it is missing. A different rule needs `unban` first |
| `unban <account_id> [--rev <n>] [--mistake]` | Reverses the standing ban event (`--rev` needed when there is one); a waiting appeal is answered `reversed`. For a deleted account there is no event: it lifts the surviving ban record exactly as today |
| `comments unsilence <id> --account <…> --rev <n>` | A silent removal becomes an ordinary one: listed, appealable |

`--account` is the comment's author (`none` when the author is gone). It is new and required on
the `comments` commands: `report-alerts`' contract and `mod-tui` must follow.

- **The right item.** A wrong `--account` or a stale `--rev` changes nothing: a mistyped or
  pasted id fails on the account, and a target that changed since the operator read it fails on
  the revision. Each mutation is one conditional transaction and then prints the id, the handle,
  the kind, the action's date and the first 80 characters of the comment. The TUI shows the
  same, with the whole text, before it runs anything.
- **Typed confirmation (TUI):** `ban`, `unban`, upholding a ban's appeal, and `--silent`: the
  operator types the handle. The others: one key, after the summary screen.
- **Undo.** `--mistake` on `comments restore` and `unban` retracts the event (never listed) when
  nothing has told the person yet: no app has acknowledged showing it (`shown_at` is null) and
  no push or email for it has left. Pushes and emails wait 10 minutes in the outbox before they
  go, so a slip noticed at once is always retractable; they are cancelled by the retraction.
  The retraction moves the event's `rev` (no toast), so a command read before it is refused.
  Otherwise `--mistake` is an ordinary reversal and the person is told. The acknowledgment and
  the retraction lock the same row: one wins, and the loser sees the other's result.
- **The answer to the person** is a fixed line by code (`kept`: "Plain kept its decision.";
  `rule`: "This broke the rule named above."; `context`: "Plain looked at the comments around
  it."), plus an optional note of at most 280 characters, trimmed, with control, format and bidi
  characters dropped. The tools print "Shown to the person. Never name anyone or quote anyone
  else." and the note as the person will read it, on stderr, before sending (review 90-1); the server refuses a note holding an `@handle` other than the person's
  own, or a link.
- **One person.** Plain has one moderator. The same person who decided reads the appeal. Every
  event and answer records who (`decided_by`, `answered_by`, from `PLAIN_OPERATOR`), the terms
  say so, and `appeals show` prints "your own decision".
- **Deadline.** 14 days (moderation §10). The person sees "Appeal sent <date>" until the answer;
  nothing nags them. The operator sees `overdue`; `reports summary` and the digest of
  `report-alerts` count waiting appeals and the oldest one's age.

## 6. Server

**Tables (migration `0032_mod_notices.sql`, additive; `report-alerts` holds `0030`).**

```
mod_events
  id            uuid PRIMARY KEY           -- UUIDv7
  account_id    uuid NOT NULL              -- the affected account; no foreign key (as comments)
  kind          text  'comment' | 'ban'    (later: 'report' for the reporter's entry)
  phase         text  'hidden' | 'removed' | NULL (ban)
  rule          integer                    -- NULL for a hidden comment
  auto          boolean                    -- the automatic hold
  basis         text  'comments' | 'messages' | 'account'   -- a ban: what it was for; sent
  at            timestamptz NOT NULL       -- when the restriction began; never reset
  silent        boolean, silent_reason text
  source        text  'report' | 'own'     -- operator's record; not sent
  comment_id    uuid, host text, body text -- the author's own text
  state         text  'active' | 'reversed' | 'retracted' | 'closed'
  restored      boolean                    -- on reversal: the comment is readable again
  reversed_at   timestamptz
  decided_by    text
  rev           integer NOT NULL           -- +1 at each change the person should hear of
  toast_rev     integer NOT NULL DEFAULT 0 -- the last revision that deserves a toast (not a
                                           -- quiet change, not a backfilled entry)
  seen_rev      integer NOT NULL DEFAULT 0 -- the highest revision an app said it showed
  shown_at      timestamptz                -- when the current decision was first shown
  appeal_until  timestamptz                -- shown_at + 90 days
  changed_at    timestamptz NOT NULL

mod_appeals                                -- one per decision: PRIMARY KEY (event_id, phase)
  event_id uuid, phase text ('hidden' | 'removed' | 'ban'),
  text text, at timestamptz,
  state text 'waiting' | 'upheld' | 'reversed' | 'withdrawn',
  answered_at timestamptz, answer_code text, answer_note text, answered_by text

report_holds (report_id uuid, owner text, at timestamptz, PRIMARY KEY (report_id, owner))
  -- owner 'event:<id>'. One row per report the decision rests on (every report that counted
  -- toward an automatic hold); none for a silent removal. Deleted when the event is
  -- reversed, retracted, closed or deleted. expire_reports skips a report with any row. The existing hold
  -- flag (safety, legal) is never touched by this lane.

mod_outbox (id bigserial, event_id uuid, rev integer, channel 'push' | 'email',
            destination bytea NOT NULL,     -- a device id; for email empty (the address is
                                            -- read from email_identities at send time)
            not_before timestamptz, state 'pending' | 'sent' | 'failed' | 'cancelled',
            tries integer, UNIQUE (event_id, rev, channel, destination))          -- step 4
```

Unique partial indexes: one `active` event per `comment_id`; one `active` ban event per
`account_id`.

**Backfill**, in the migration and again by `plain-server notices backfill` (idempotent; it
inserts only what is missing): a ban event for every banned account that has none (`at =
banned_at`); a `hidden` event for every held comment whose author exists; a `removed` event for
every comment removed in the last 90 days whose author exists, with the rule from that
removal's `ops_log` row. All arrive unshown, so each has its whole appeal window when its owner
first sees it, and `toast_rev = 0`, so none raises a toast. A backfilled ban's `basis` comes
from the kind of report its `sanctions` row names, or is null.

**Events are always recorded** once the migration is in; the flag of §12 only opens the app's
routes. So no action is ever without its event, whatever the flag says.

**Locks, one order everywhere:** the affected account's lock that the action already uses (the
account row for `ban`, `unban`, deletion and the notices routes; the author's guard for comment
writes, the author's own delete included), then the comment's root and the comment, then the
`mod_events` row, then `mod_appeals`, `report_holds`, `mod_outbox`. The operator's hold, remove
and restore read the author without a lock, take the author's guard, lock the comment and check
the author again; an author gone by then gets no event. The appeal and seen routes take the
account row, then the event row (`FOR UPDATE`); so does a retraction. Every way an account is
deleted goes through the one deletion transaction, which holds the account row and the guard.

**Action and event are one transaction.** No removal, hold, ban or reversal commits without its
event change. The `banned/` object is outside Postgres and stays as it is today (no new field):
`ban` checks everything it will write under the locks before it puts the object; `unban` and
`appeals reverse` check the event, the revision and the appeal under the locks before they
delete it. A crash can still leave what it leaves today: an object without a ban, or a ban
without an object; `status` lists both. The event always follows the account row, never the
object: `status` also lists, and `notices backfill` repairs, a banned account without an active
ban event and an active ban event on an account that is not banned; the restore step
(`ApplyBanObject` and the un-banning of accounts without an object) ends by running the same
repair.

**Routes** (all `NeedBanOK`; each reads and writes only the caller's own rows; all answer `404
not_found` while the flag is off):

| Route | Answers |
|---|---|
| `GET /v1/account/notices[?before=<cursor>]` | `{"notices": [Notice], "unseen": n, "next": cursor \| null}`. Never silent or retracted ones. Order: the standing ban; then entries with a waiting appeal; then unseen ones; then the rest; inside each group by `changed_at`, newest first. 50 a page; the cursor walks the whole order without repeats. Reading changes nothing |
| `GET /v1/account/notices/{id}` | `{"notice": Notice}`; `404` for another's, a silent or a retracted one |
| `POST /v1/account/notices/seen` `{"seen": [{"id", "rev"}]}` (at most 50) | `200 {"notices": [Notice]}`: each named entry as it now stands. Only a revision equal to the event's current one counts: it sets `seen_rev`, and, when `shown_at` is null, `shown_at` and `appeal_until` for the current decision. An older revision changes nothing (the answer carries the newer entry, which the app shows and acknowledges in turn); a higher one is refused. A retracted or missing id is left out |
| `POST /v1/account/notices/{id}/appeal` `{"text": "…", "phase": "removed", "rev": 3}` | `200 {"notice": Notice}`. `404 not_found`; `409 changed` (with the notice) when the phase or revision is not the current one: the app shows the new decision and keeps the draft; `409 appeal_exists` (with the notice); `409 appeal_closed` (not active, not yet acknowledged as shown, past the window); `400 bad_request`; `429 rate_limited`; `409 moved` with the notice (the decision's target changed since it, by the previous build during a deploy: modevents.Lock's rule; nothing is stored, the call counts as a read, the app keeps the draft and offers Try Again until the backfill decides again; a 409, not a 5xx, so expected refusals never count toward the readiness failure rate) |

The app acknowledges an entry before it draws it (the toast, or the entry on Notices): the
window starts when the person could first read it, never at a background fetch, and a toast is
never shown for an entry the server has just retracted.

```
Notice = {"id", "rev": 3, "kind": "comment" | "ban", "phase": "hidden" | "removed" | null,
          "rule": 6 | null, "auto": false, "basis": "comments" | "messages" | "account" | null,
          "at": <ms>, "changed_at": <ms>,
          "host": "example.com" | null, "text": "…" | null,
          "state": "active" | "reversed" | "closed", "restored": true | false | null,
          "appeal": null | {"state": "waiting" | "upheld" | "reversed" | "withdrawn", "at": <ms>,
                            "answered_at": <ms> | null, "answer": "kept" | "rule" | "context" | null,
                            "note": "…" | null},      // of the current decision only
          "can_appeal": true,              // active, no appeal of this decision yet, window not over
          "appeal_until": <ms> | null,     // null until the decision has been shown
          "seen": true, "toast": false,    // toast: this revision deserves a toast and had none
          "claimed": false}                // seen by this session's acknowledgment (seen_by): its toast alone
                                           // both false while the decision is not its target's (review 63);
                                           // an acknowledgment then records no seen_by and starts no window;
                                           // the backfill's adoption is always a new revision, unseen, with
                                           // its toast when owed, its waiting push or email moved to it and a
                                           // dropped one queued again (reviews 65, 67, 69)
```

An app that meets a `kind`, `phase` or `answer` it does not know shows the entry's date and
"Questions: plainbrowser.com/support". A `404` from the list means the server has no Notices: the
app shows no Notices row and keeps the support link on the ban notice. No field carries a
reporter, a report's text or a count; `auto` alone says that reports led to an automatic hold,
and it is sent only while the comment is still `hidden` (a removal by hand says nothing of
reports).

**Push and email (step 4), through `mod_outbox`.** The action's transaction inserts the rows
with `not_before` 10 minutes ahead. The job reads a due row without a lock, then locks the
event's row and the outbox row in that order (§6's order),
drops the row if the event has moved on (a newer `rev`, a retraction, a deleted account), sends
with a 10-second limit while it holds the lock, marks it and commits (each step reads the row
under its lock, so a row the backfill moved to a new revision is sent, review 71; a run stops
taking rows after 20 seconds on the service's clock, so a provider that never answers holds the minute jobs only that long; the
rest wait for the next run); a reversal therefore waits
for a send in flight and is then told as a reversal. A crash between the send and the commit can
send one notice twice: the email carries an idempotency key (event and revision) and the push a
collapse id, which the providers honour within their own windows; beyond that one duplicate is
accepted. Retries back off for 24 hours. Pushes over the day's limit are cancelled, not queued:
the app's toast covers them. Pushes go for exactly four things, as in §3: a ban, an unban, an
appeal's answer, and the reversal of a removal the person has been shown; never for a hold, a
removal, or a comment entry no app has shown (an old build could do nothing with it). The push is a plain alert, not the message pipeline (a ban
deletes that pipeline's jobs; this type is exempt by design): `{"aps": {"alert": {"loc-key": "An
update about your account"}}}` (the key is the approved text, so an app without the entry shows
exactly it); no rule, host or handle on the lock screen; a tap opens the
Passport. The email is text only, to the account's `email_identities.email`, for a ban, an unban
and a ban appeal's answer; no link that signs in.

```
Subject: Your Plain account was closed

Plain closed your account @ana for breaking this rule: Harassment.

To see more or to appeal, open Plain and go to Messages. Plain never asks you to sign in
from an email.

The rules: https://plainbrowser.com/terms
```

**CLI JSON** (for `docs/moderation-cli.md`, which `report-alerts` owns; same rules: `"v": 1`,
RFC 3339 times, escaped text):

```
appeals list --json
{"v": 1, "now": "<time>", "routes": "on" | "off", "appeals": [Appeal, …]}

Appeal = {"event_id": "<uuid>", "rev": 3, "kind": "comment" | "ban", "phase": "hidden" | "removed" | null,
          "rule": 6 | null, "account": Account, "event_at": "<time>", "appealed_at": "<time>",
          "waiting_s": 7200, "overdue": false, "own_decision": true,
          "comment": null | {"id": "<uuid>", "host": "example.com"}}

appeals show <event_id> --json
{"v": 1, "now": "<time>", "appeal": Appeal + {
   "text": "…", "silent": false, "auto": false, "source": "report" | "own",
   "report_ids": ["<uuid>", …], "state": "active" | "reversed" | "retracted" | "closed",
   "shown_at": "<time>" | null, "appeal_until": "<time>" | null, "can_retract": false,
   "appeal_state": "waiting" | "upheld" | "reversed" | "withdrawn",
   "answered_at": "<time>" | null, "answer": "kept" | … | null, "answer_note": "…" | null,
   "decided_by": "owner", "answered_by": "owner" | null,
   "earlier_appeals": [{"phase", "text", "at", "state", "answered_at"}, …],
   "comment": null | {"id", "host", "text": "…" | null,
                      "state": "visible" | "held" | "removed" | "deleted" | null,
                      "can_restore": true, "why_not": "author deleted it" | … | null}},
 "history": [{"event_id", "kind", "phase", "rule", "at", "silent", "state", "appeal_state"}, …],
 "sanctions": [{"kind": "ban" | "unban", "rule": 3 | null, "at": "<time>"}, …]}
```

The state-changing commands print one line and have no `--json`. `comments show --json` gains
`"event": {"id", "rev", "phase", "state", "shown_at", "can_retract"} | null` so a tool has the
revision to pass. `reports summary --json` gains `"appeals": {"waiting": n, "oldest_waiting_s":
n | null, "overdue": n}` and `"silent_removals_30d": n`.

## 7. Limits

Every number is enforced on the server; the app only mirrors it. App-side mirrors live in
`FixedChoices` (`moderationAppealMaxCharacters`, `moderationAppealMinCharacters`).

| Limit | Value | Why | Enforced |
|---|---|---|---|
| **Appeals** | | | |
| Appeals per decision | 1, ever. A hold and the removal that follows it are two decisions (the removal names a rule the hold did not); a ban is one | A second look, not a negotiation; the support address remains | `mod_appeals` primary key; `409 appeal_exists` |
| Re-appeal after an answer | None | Same | Same |
| Window to appeal | 90 days from the first time an app acknowledged showing that decision to the person | Long enough for a rare user; counted from when they could read it, so an old build, a background fetch or a phone in a drawer does not eat it | `shown_at`, `appeal_until`, set by the server on the seen route; `409 appeal_closed` |
| Appeal text | After trimming, with line breaks turned to spaces and control, format and bidi characters dropped: 10 to 1,000 characters, at most 4,000 bytes | Long enough to make a case, short enough to read whole, safe on a terminal | The appeal route, before any write |
| Appeals per account | 3 a day | An account rarely has 3 decisions | `rate_limits` bucket `appeal_account` |
| Appeals per device | 3 a day (a bound session's device id) | Several accounts on one phone | bucket `appeal_device` |
| Appeals per address | 10 a day (keyed hash, as auth's limits) | Unbound sessions have no device | bucket `appeal_addr` |
| A banned session may call | `GET /v1/account`, `GET /v1/account/status`, `POST /v1/auth/apple/nonce`, `POST /v1/auth/apple`, `POST /v1/auth/email/start`, `POST /v1/auth/email/finish`, `POST /v1/auth/passkey/sign-in/begin`, `POST /v1/auth/passkey/sign-in/finish` (re-authentication), `POST /v1/auth/sign-out`, `POST /v1/account/delete`, the four notices routes, and the three comment-mention routes (`GET /v1/comments/mentions`, `DELETE /v1/comments/{id}/mention`, `GET /v1/comments/{id}/mine`: a banned account still removes its name from comments, comment-mentions design §1.4). Everything else is `403 account_banned`, as today. Reading Site Comments needs no session | The least that lets a banned person see why, appeal, and leave | `auth.Need`; a test walks every route with a banned session |
| Notices reads | 120 an hour per account; every appeal call counts as one, malformed ones too, before its body is read | Each activation reads once | bucket `notices_read` |
| Seen writes | 120 an hour per account, 50 entries a call, never a revision above the event's | Same; a faulty client cannot silence the future | bucket `notices_seen`; the route |
| A deleted account | Loses every event, appeal and draft; a waiting appeal ends unanswered; the ban record stays (§9) and `unban` still lifts it. It can write to support | Deletion means deletion | The deletion transaction |
| **Notices** | | | |
| Moderation pushes | 2 per account per day; the rest are cancelled | The app's toast covers them | The outbox job |
| Emails | 1 per ban, 1 per unban, 1 per ban appeal answer; never for comments | Email is for losing or regaining the account | Outbox unique key, idempotency key |
| Email without a verified address | Never | Plain holds an address only for email sign-in (`verified_at` is always set) | The job reads `email_identities` at send time |
| Toasts | 1 per entry revision, 1 per open | No nags | `seen_rev` |
| Silent | Comment removals only; rule 6 and a written reason | Art. 17(2) covers only deceptive bulk commercial content | `comments remove`; `ban` and `hold` have no such flag |
| **Operator** | | | |
| Target check | `--account` on every `comments` mutation and both `appeals` answers; `--rev` wherever an event exists | A wrong id or a stale screen must not act | Server |
| Typed confirmation (TUI) | `ban`, `unban`, upholding a ban's appeal, `--silent` | The ones that end or reopen an account or hide a decision | TUI |
| Automatic sanctions on an account | None, ever. Only the automatic hold of one comment | Owner, 2026-12-09: "only ban on my command" | A source test: `auth.Service.Ban` has no caller but the `ban` command and the restore step |
| Reversible | A hold: always. A removal: while the comment's row exists and its author has not deleted it (a thread lives about a year after its last reply); after that the decision can still be reversed, not the comment. A ban: always. An upheld appeal: by `unban` or `comments restore` | Nothing the operator does is final | Server |
| Undo that retracts the notice | `--mistake`, until an app acknowledges showing it or a push or email leaves; those wait 10 minutes | A slip should not reach the person | Server (`shown_at`, `mod_outbox.not_before`) |
| Answer deadline | 14 days, a target | moderation §10 | `overdue` in the list, the summary and the digest |
| Note to the person | 280 characters, no links, no other handles; control, format and bidi characters dropped | The one free text that reaches a sanctioned person | Server |
| Appeal of his own decision | The same person reviews; recorded, and stated in the terms | One moderator; honesty over a pretend second reviewer | `decided_by`, `answered_by`, `ops_log` |
| **Abuse** | | | |
| Report flooding at one person | The automatic hold needs 3 counted reporters (`PLAIN_AUTO_HOLD_REPORTERS`, moderation §5.5 on `report-alerts`: active, 7 days old, not blocked by the author), at most 20 holds a day; after a restore the same reporters cannot hold it again. This lane adds only: the author can see the hold and appeal it at once | One number, owned by `report-alerts` | That lane's code |
| A reporter who misreports repeatedly | Proposed to `report-alerts`, not built here: a reporter with 3 `no_action` comment reports in 30 days stops counting toward the automatic hold; `reports show` prints the reporter's outcomes in 90 days. Reports stay capped at 10 a day per account (existing) | Takes the weapon away without punishing | Owner decision §13 |
| Appeal spam | The appeal limits above | | Server |
| Ban evasion | The ban record (tombstones: keyed hashes of the Apple subject, each passkey and the email address) refuses sign-up and linking with any of them, after deletion too. A new Apple Account or address passes (accepted, moderation §7.5); rule 9 covers it when found | | Existing |
| **Data** | see §9 | | |

## 8. States

One event per restriction; a new restriction is a new event. `rev` rises on every transition
marked ★ (the person hears of it; "quiet" means no toast).

**The event**

| # | From | To | Who | Trigger |
|---|---|---|---|---|
| E1 | none | active, hidden | operator, or the server (automatic hold) | `comments hold`; K reports ★ quiet |
| E2 | none | active, removed | operator | `comments remove` on a visible comment, or on a held one that has no event ★ |
| E3 | active, hidden | active, removed | operator | `comments remove --rev`, or `appeals uphold --rule` ★ A new decision: `shown_at` and `appeal_until` are cleared, to be set when it is shown |
| E4 | active, hidden | reversed | operator | `comments restore`, `appeals reverse` ★ quiet unless appealed |
| E5 | active, removed | reversed | operator | `comments restore`, `appeals reverse` ★ `restored` says whether the comment is readable again (its row exists, its parent, its site and its author's account allow it) |
| E6 | none | active (ban) | operator | `ban` on an existing account that is not banned ★ |
| E7 | active (ban) | reversed | operator, or the repair after a restore | `unban`, `appeals reverse` ★ |
| E8 | active, not yet told | retracted | operator | `--mistake` while `shown_at` is null and no outbox row of the event is sent |
| E9 | active (comment) | closed | the author | The author deletes the comment through the API ★ quiet |
| E10 | silent | not silent | operator | `comments unsilence` ★ |
| E11 | any | gone | the person; the server | Delete Account; retention (§9) |

The thread's expiry is not a transition: the comment's row goes, the event stays `active` and
can still be appealed and reversed (`restored` false).

Rejected by the server, with nothing changed: a second active event for one comment or one
account's ban; E2 on a removed, deleted or missing comment; E6 on a banned account; any change
to a ban event's rule; reversed, retracted or closed to anything but gone; E8 once told (it runs
as E4, E5 or E7); E3 by plain `comments remove` while an appeal waits; `--silent` on a hold, a
ban, on a comment that already has an event, or without rule 6 and a reason; `--answer` or
`--note` when upholding a hidden comment's appeal; an acknowledgment or an appeal that names a
revision or phase other than the current one; any mutation with a wrong `--account` or `--rev`.

Without an event (a comment restricted before the backfill could reach it, or whose event aged
out): `comments restore` restores and tells nobody; `comments remove` on a held one is E2;
`unban` of a deleted account lifts the ban record as today.

**The appeal** (one per decision: per event and phase)

| # | From | To | Who | Trigger |
|---|---|---|---|---|
| A1 | none | waiting | the person | The appeal route: event active, not silent, this decision acknowledged as shown, before `appeal_until`, no appeal of this decision yet, text valid, limits not hit |
| A2 | waiting | upheld | operator | `appeals uphold` with matching `--account` and `--rev` ★. On a hidden comment it runs E3 in the same transaction, and the removal can then be appealed (A1 again, for the new phase) |
| A3 | waiting | reversed | operator | `appeals reverse`; or `comments restore` / `unban` on its event, in the same transaction as E4, E5, E7 ★ |
| A4 | waiting | withdrawn | the author | E9 ★ quiet |
| A5 | any | gone | the person; the server | E11 |

Rejected: A1 twice for one decision, on another account's event, on a silent, retracted,
reversed or closed event, before it was shown, after the window, or over a limit; A2 and A3 on
anything but `waiting`, or with a wrong account or revision; any edit of an appeal's text; any
answer after an answer. When the operator later reverses an event whose appeal was upheld, the
event shows the reversal and `Notice.appeal` is null: the earlier answer stays in `mod_appeals`
for the operator only.

Nobody can be stranded: every active entry either offers Appeal, shows an appeal waiting with
its date, or shows its answer and the support address.

**Tests map one to one:** each of E1 to E11 and A1 to A5 has a test of the transition and of
its side effects (comment state, ban state, `report_holds`, `rev`, `shown_at`, outbox rows), and
each rejected transition has a test that nothing changed. Plus: a banned session against every
route; two devices and `seen` (a newer revision stays unseen; a future revision is refused);
deletion racing an appeal and a removal; a retraction racing an acknowledgment; 60 entries with
a buried waiting appeal; the backfill run twice; `unban` of a deleted account; a `Notice` built
from an event that rests on reports holds nothing of them.

## 9. Data

| Table | Holds | Kept | At Delete Account |
|---|---|---|---|
| `mod_events`, `mod_appeals` | The decision, the person's own comment text, their appeal, the answer | **Never deleted while it matters:** while the restriction stands as a hold or a ban; while an appeal waits; until `appeal_until`. Otherwise 90 days after its last change, or 1 year after it when no app has shown that change (so a rare user still finds it). A silent event: 90 days after the action. A reporter's entry: 90 days after its report arrived, seen or not, and none for a report closed later than that (never longer than the report it tells of) | All rows of the account go, silent ones too |
| `report_holds` | That a report is evidence for a decision | From the decision until its appeal window has closed and any appeal is answered, at most 180 days after the decision; after that the operator decides without the report and says so (moderation §7.6). So a report can live up to 180 days past the decision it supports, whenever it was received | The holds of the account's own events go. A report the person filed, or that names them, stays under its own rules and under another event's hold |
| `mod_outbox` | Pending pushes and emails (device ids; no address) | 7 days after sent, failed or cancelled | Pending rows cancelled, all rows go |
| `ops_log` | Commands, ids, rule; never text | 12 months; rows are inserted and aged out, never updated or deleted by a command | Stays (ids only); the comment and appeal rows lose the account id (a ban's keep it) |
| Tombstones, the `banned/` object | The ban record: keyed hashes of the sign-in methods, the account id, the rule, the date, and in the object the handle (as today) | Until `unban` | **Stay**, as today |
| `sanctions` | Ban and unban, rule, date, report id | While the ban stands; 12 months after an unban (existing) | Stays, as today |
| `rate_limits` | The Notices counters keyed by the account (`notices_read`, `notices_seen`, `appeal_account`) | Their window | Go. Each count is written under a lock on the account row, which the deletion holds first, so none is left behind |

Legal basis for what stays after deletion, in one line: the ban record is kept to enforce the
ban and to answer a later complaint (legitimate interest, GDPR Art. 6(1)(f); Art. 17(3)(e)).

The privacy policy described the ban record as "a one-way tag of the sign-in method, the rule
and the date", but the `banned/` object also holds the handle. Owner, 2026-12-09: the handle
stays (it is how a repeat offender is recognised) and the sentence is corrected (§13, branch
`policy-honest`).

## 10. Words, review rows, threats

**Privacy policy** (both copies). New bullet after "Messages: reports and blocks". With R0
(the server starts keeping the note):

> - **When Plain hides or removes a comment, or closes an account:** Plain keeps a note of it for your account: what it did, when, which rule, and for a comment the site and your text. Nobody else sees it. A note is kept while the comment is hidden or the account is closed, while you can still appeal, and while an appeal waits; otherwise it is deleted 90 days after it last changed, or after a year if you never opened Plain to see it. A note about deceptive bulk spam is not shown to its author and is deleted after 90 days. A report that a decision rests on is kept until the time to appeal has passed and any appeal is answered, at most 180 days after the decision. All notes go when you delete your account; a ban's record stays, as described under Delete Account.

With R3 (the app shows it), after "Nobody else sees it.":

> You see it in the Passport under Notices and can appeal there once for each decision; Plain's owner reads your appeal and answers in the same place. An older version of Plain shows only a closed account; update Plain to see the rest. Your time to appeal starts when Plain first shows you the note.

With R0 too, three existing sentences change. In "Delete Account", "reports you filed or that
name you, for 90 days (longer only while Plain holds one for a safety or legal reason)" becomes:

> reports you filed or that name you, for 90 days (longer only while Plain holds one for a safety or legal reason, or while a decision that rests on one can still be appealed or an appeal waits for its answer, at most 180 days after that decision)

In "Messages: reports and blocks", "and are deleted after 90 days" gains the same parenthesis,
and so does Site Comments' "A report keeps a copy of the reported comment for 90 days".

With R4, in the account paragraph, replace "it sends a 6-digit code there each time you sign
in, and nothing else." with:

> it sends a 6-digit code there each time you sign in, and one email if Plain closes or reopens your account or answers your appeal of that. Nothing else.

**Terms** (both copies), with R3. Replace "Plain may remove content and
suspend or end accounts that break these terms or the law." with:

> - Plain may hide or remove content and close accounts that break these terms or the law. Only a person closes an account, never a machine. A person decides; a comment that several people report is hidden until that person has looked. Plain tells you in the app what it did and under which rule; only deceptive bulk spam is removed without a notice. An older version of Plain shows only a closed account: update Plain to see the rest. You can appeal each decision once, in the Passport under Notices, within 90 days of first seeing it there, or at the address below. Plain is run by one person, who also reads appeals, and aims to answer within 14 days.

"Questions, reports and appeals: the address on https://plainbrowser.com/support." stays.

**App Review guide**, 1.2 table:

| They look for | How Plain meets it | Status |
|---|---|---|
| What the removed or ejected user sees (not asked by 1.2; reviewers ask) | Passport > Notices: the rule and the content; a banned account sees the rule on the Passport | With step 3 |
| A way to contest a decision | Appeal on each notice, answered in the app; the support address otherwise | With step 3 |

**Threats and abuse.**

| Threat | Answer |
|---|---|
| Appeal text carries terminal escapes or bidi tricks | Dropped at the route; `devices.Safe` on every print; the JSON contract's escaping |
| A forged notice (a page or a message that looks like one) | Notices exist only on the Passport, drawn by the app from the signed-in API. Pushes carry no detail and no link |
| Phishing email "your account was closed, sign in here" | Plain's email has no sign-in link and says so; only the terms link. Sent only to email accounts |
| The operator's note names a reporter or quotes a private message | Fixed answer codes first; the note is 280 characters, refused with another handle or a link, and the tools warn before sending. Residual: free text is free; the note is logged |
| A notice leaks the reporter | No field of `Notice` carries a reporter, a report's words or a count; `source` and the report ids never leave the server; a ban's notice has no text. The one thing said about reports is `auto`: an automatic hold followed reports by at least three people. Residual: timing (a ban soon after a quarrel) cannot be hidden |
| A spammer learns from notices | `--silent` withholds the rule and the moment. It does not hide the removal: public reads show it. Explanations never describe how something was detected |
| Acting on the wrong item, or twice | `--account` and `--rev` on every mutation; unique active events; conditional writes |
| An old appeal undoing a newer sanction | A reversal acts only on the active event; direct `restore`/`unban` answer the waiting appeal in the same transaction |
| Someone else's notices | Every route filters by the session's account; another's id is `404` |

## 11. Build plan

Not started: the lead reads this design first (owner, 2026-12-09).

1. **Server; the app routes behind the flag.** Migrations `0031` and `0032` and the backfill; events from
   hold, automatic hold, remove, ban; reversals; `--silent`, `unsilence`, `--mistake`;
   `--account` and `--rev`; the no-op `ban` on a banned account and the refused second removal;
   the four routes; `report_holds`; deletion; retention; `status` and `notices backfill`
   repair; `appeals list|show|uphold|reverse` with `--json`. The privacy sentences of R0. Go
   tests: §8's list.
2. **TUI** (`mod-tui`): §12's list.
3. **App.** Notices are read when Plain becomes active with a session; Passport > Notices;
   the banned Passport's appeal; the toast; rules 10 and 11 by name. Engine tests against the
   fake server, model tests with fixtures, matrix sheets (SE, 17, Pro Max, Duo outer, dark,
   large text) for Notices, the banned Passport and the toast. Terms and privacy sentences.
4. **Reach.** `mod_outbox`, the account push, the ban emails, the privacy sentence for email.
5. **The reporter's decision** (§3 "Step 5 entry"): one quiet Notices entry per closed report,
   "Report reviewed" with "Plain acted on it." or "No rule was broken.", and "Questions:
   plainbrowser.com/support". Never which action, never the person's outcome. Art. 16(5) asks
   for it for illegal-content notices; needed before an EU release (§13).
6. **Site owners**, with site claims.

## 12. Rollout

Old app builds keep working at every step: they never call the new routes, and nothing they
call changes its answer. Events are recorded from R0 on, whatever the flag says; the flag
`PLAIN_MOD_NOTICES` only opens the four app routes.

| Step | Ships | Routes | What people see |
|---|---|---|---|
| R0 | Server with the migration and its backfill; the privacy sentence about the note Plain keeps | off (`404`) | Nothing new. Every hold, removal and ban from now on, and those standing today, has its event. The operator's commands work, with their new `--account` and `--rev` checks |
| R1 | Routes on in dev, then prod | on | Still nothing: no app asks yet. No appeal window runs (it starts when an app shows the entry) |
| R2 | TUI | on | Operators: the Appeals tab |
| R3 | App build with Notices; the terms sentence and the rest of the privacy bullet | on | New builds: notices, appeals, toasts. Old builds: a banned one shows the rule and the support link, as today, and appeals by email (the operator answers with `unban` or by mail); a hidden or removed comment shows nothing, as today, and its entry waits, with its whole window, for the update. Until R3 the published terms promise no in-app notice |
| R4 | Outbox, push, email, the email privacy sentence | on | Push for a ban reaches old builds too (a plain alert; a tap opens Plain, whose Passport already shows the ban) |

**The policy pages on this branch (2026-12-10).** The server embeds the privacy policy and
terms it serves, so a deploy publishes the text it carries. At the lead's word the branch
carries the R3 and R4 sentences now (the privacy bullet's in-app sentences, the email sentence,
the terms item), as drafts waiting for the owner, so the app's words have a true page to point
to. A deploy of this branch therefore belongs with R3 (the app with Notices on TestFlight or
the App Store, and `PLAIN_MOD_NOTICES` at `routes` or `all`) and after the owner's word on the
wording. An earlier R0 deploy first puts those sentences back to the R0 text above (privacy
bullet without its R3 sentences, the email sentence and the terms item as on dev), in all four
copies.

**Turning the routes off again** is an emergency brake, not a state to stay in. Events keep
being recorded and the operator's commands keep working on every record, waiting appeals
included (`appeals list` reports `"routes": "off"`, never "no appeals"). The app gets `404`,
hides Notices and falls back to the support link; a person with an appeal waiting sees nothing
until the routes return, and the 14-day clock still runs for the operator, who can answer and
can reach the person only through the app once it is back (or by reversing: an unban shows at
once). Windows do not shrink while the routes are off: an unshown entry's has not started.

For `mod-tui`: an Appeals tab from `appeals list --json`; a detail view from `appeals show
--json` (event, the person's words, earlier appeals, history, `own_decision`,
`can_restore`/`why_not`); Uphold (answer code, optional note with the warning line and a 280
counter; a rule when the comment is only hidden) and Reverse, passing `--account` and `--rev`
from what was shown; `--account` and `--rev` on hold, remove, restore, unsilence and unban, from
`comments show --json`'s new `event`; typed handle for ban, unban, ban-appeal uphold and silent; an account history view from
`account history --json` and the `repeat` marker beside handles;
"waiting N h" and overdue; Silent on Remove only with rule 6, asking for the reason; Restore on
a removed comment; Mistake on restore and unban, shown only while `can_retract`; Unsilence.

## 13. Owner decisions (2026-12-09)

**Decided by the owner.**

1. **The operator must be able to recognise a repeat offender.** "I do want to be able to see
   when a user keeps getting these so I can ban them." So:
   - The ban record keeps the handle (the `banned/` object, as today). The privacy policy is
     corrected to say so (branch `policy-honest`), not the object changed.
   - `account history <account_id|@handle> [--json]`: the account's moderation history for the
     operator: counts of holds, removals, bans and unbans, appeals and how each ended, and the
     list behind them. It reads `mod_events` and `mod_appeals` (with text, while those rows
     live: §9) and `ops_log` and `sanctions` (ids, rule and date only, 12 months). Nothing new
     is stored for it, so its reach is bounded by §9: text for as long as the event lives, the
     bare counts for 12 months, and after Delete Account only `sanctions`, a ban's record and
     its `ops_log` rows (the comment and appeal rows no longer name the account).
     `{"v": 1, "now", "account": Account, "counts": {"holds", "removals", "silent_removals",
     "bans", "unbans", "appeals": {"waiting", "upheld", "reversed", "withdrawn"}},
     "counts_12m": {"holds", "removals", "bans", "unbans"}, "events": [history rows of §6]}`
   - A `"repeat": {"removals_12m": n, "bans_12m": n}` marker on the reported accounts of
     `reports show --json` and on `appeals show --json`, shown by the TUI beside the handle.
2. **No automated bans, ever.** An invariant: nothing in the server bans, suspends or escalates
   an account without the operator's explicit command. The automatic hold of a comment after K
   reporters stays (a hold: reversible, listed, appealable); repeat counts only inform the
   operator. Test: the only callers of `auth.Service.Ban` outside tests are the `ban` command in
   `server/internal/ops` and the restore step that re-applies bans the operator already made
   (`ApplyBanObject`); a Go test walks the packages' source and fails on any other caller. The
   terms say it: "Only a person closes an account, never a machine."
3. **Unban from the TUI is required**, with the typed handle (added to §5's typed
   confirmations and §7), and it tells the person (§3).
4. **The privacy policy and terms are made honest wherever they differ from what the server
   stores or does.** For production as it is today: the audit in
   `build/mod-notices-proof/policy-audit.md` and branch `policy-honest`. For this feature: §10's
   sentences, each with its rollout step.
5. **The reporter is told the outcome, quietly** (step 5): yes.
6. **Silent removal, narrowly** (rule 6, a written reason, never a ban): yes.
7. **A guarded free-text note to the person** (280 characters, no links, no other handles): yes.

**The lead's working assumptions until the owner says otherwise** (this lane's recommendations):

8. Hidden comments are listed, quietly.
9. Reply authors under a hidden or removed comment are not told.
10. The appeal window is 90 days from when the decision was first shown.
11. A reporter with 3 unfounded comment reports in 30 days stops counting toward the automatic
    hold (`report-alerts` builds it).
12. Reports a decision rests on are kept up to 180 days after it; the privacy policy changes
    with it (§10).
13. The `comments` commands need `--account` (a contract change for `report-alerts`' document
    and `mod-tui`).

**The owner's own item, before an EU release:** name a legal representative in the EU (Art. 13
has no exemption for small providers) and have a lawyer read §2 and §3's accepted limits
(provenance, no legal ground named).

## 14. Design reviews (2026-12-09)

Round 1, Codex (25 findings, 22 blocking) and Neon (4 blocking, all also in Codex's; its
answer was cut short). Raw: `build/mod-notices-proof/reviews/design-1-*.md`.

| Finding | Handling |
|---|---|
| Holds were silent; the 7-day backstop could restart | Fixed: a hold writes the event at once, `at` is never reset (§3, §8 E1) |
| Reply authors and inviters are restricted without notice | Accepted limit, stated; owner decision 3; the invite gate stays off until its hold has a notice (§3) |
| Rule 6 alone is not the law's spam exception | Fixed: `--silent` needs a written reason, is counted, and can be undone (`unsilence`); terms reworded (§3, §5, §10) |
| The operator's note can leak a reporter or a message | Fixed in part: answer codes, 280 characters, handle and link refusal, a warning; residual stated (§5, §10) |
| The notice was not a full statement of reasons | Fixed: restriction and scope, rule with link, who decided, automation, redress on every entry; the provenance gap for Messages bans is stated, not claimed away (§3, §4) |
| "Already banned" still mutated | Fixed: a no-op; a new rule needs `unban` (§5) |
| A second `remove` made a second event | Fixed: refused; one active event per comment (§5, §6) |
| An old appeal could undo a newer sanction; `unban`/`restore` left appeals stuck | Fixed: reversals act on the active event and answer its waiting appeal in the same transaction (§8 A3) |
| Author deletion looked like a reversible removal | Fixed: E9 closes the event; no restoring deleted text (§8) |
| "Restored" was not always true | Fixed: `restored` is recorded and the words follow it (§3, §4, §6) |
| Bucket object and database can disagree | Fixed in part: checks before the object changes, the event id in the object, `status` and the restore step reconcile; the two crash leftovers are listed (§6) |
| Appeal holds overwrote other holds; evidence could expire inside the window | Fixed: `report_holds`, set at the action, capped at 180 days (§6, §9) |
| Deletion races and lock order | Fixed: one order, the account row first (§6) |
| 50 entries could bury an appeal; mark-all-seen lost changes | Fixed: pages with a pinned first page, a single-notice route, `seen` by id and revision (§6) |
| Backfilled bans arrived with the window shut; old apps burned the window | Fixed: the window starts at delivery (§7) |
| A late reversal could expire unseen | Fixed: retention runs from the last change (§9) |
| Privacy text misstated retention | Fixed (§10) |
| A wrong but valid id passed | Fixed: `--account` and `--rev`, text shown before confirming (§5) |
| Reporter decisions were optional | Changed: step 5 is in the plan and required before an EU release; owner decision 2 |
| Silence does not stop probing; deadline dead ends; one timestamp for many deliveries (minor) | Stated; "Appeal by" date, support line, offline draft; `mod_outbox` (§3, §4, §6) |

Round 2, Codex (15 blocking, 4 minor) and Neon (9 blocking, 8 minor), on the revision above.
Raw: `build/mod-notices-proof/reviews/design-2-*.md`.

| Finding | Handling |
|---|---|
| Retention could delete an event that was still appealable, a standing hold's only record, or an unseen reversal | Fixed: nothing is deleted while a hold or ban stands, an appeal waits or the window is open; unseen changes keep a year (§9) |
| Fetching counted as seeing; the window and `--mistake` hung on a background fetch | Fixed: the app acknowledges before it draws; `shown_at` starts the window; reading changes nothing (§6) |
| Comments restricted before this ships had no event; bans made while the flag was off had none | Fixed: events are recorded whatever the flag says; the backfill covers standing holds, recent removals and bans and can be run again; eventless transitions are defined (§6, §8) |
| Turning the flag off stranded appeals | Fixed in part: the flag only closes the app's routes; records and operator commands go on; the cost to a waiting person is stated (§12) |
| `--account`/`--rev` were only on the appeal commands | Fixed: on every mutation (§5) |
| `unban` of a deleted account had no path | Fixed: stated; it runs as today (§5, §8) |
| Old `banned/` objects carry no event id | Fixed by removal: the object is unchanged; events follow the account row (§6) |
| `--mistake` could retract a ban already emailed; stale or duplicate sends | Fixed in part: outbox rows wait 10 minutes and are sent under the event's lock; retraction only before anything left; one duplicate after a crash is accepted (§5, §6) |
| "Everything Art. 17(3) asks for" was false | Fixed: the claim is gone; a ban says what it was for; what is left out is listed for a lawyer (§3, §4, §13) |
| Privacy text: the one-year rule, the 180-day report hold, Delete Account's sentence, the ban record's fields, text published before the app ships | Fixed: §9, §10 (sentences split by rollout step); the existing ban-record sentence goes to the owner |
| Thread expiry withdrew a waiting appeal; §5 and §8 disagreed | Fixed: expiry is not a transition; only the author's own deletion closes an event (§8) |
| Appealing a hold burned the appeal of the removal | Fixed: one appeal per decision; the removal opens a new window (§6 `mod_appeals`, §8 E3, A2) |
| The seen route and the author's delete were outside the lock order | Fixed (§6) |
| Minor: page order, future revisions, batch size, the single-notice filter, push overflow, all triggering reports held, trimming before the minimum, a `404` list, `restored` under a ban, the reversal after an uphold, pushes old builds cannot use | Fixed in §6 to §8 |

Round 3, the last the lane's rules allow. Codex: 4 blocking, 2 minor. Neon: 5 blocking, 5
minor. Raw: `build/mod-notices-proof/reviews/design-3-*.md`. All were gaps in the written
contract, none in the approach. **The fixes below have not been reviewed again.**

| Finding | Handling |
|---|---|
| An acknowledgment of an old revision could start the new decision's window; backfilled and quiet entries could never be acknowledged; the app could not learn `appeal_until` | Fixed: only the current revision counts; toasts have their own `toast_rev`; the seen route returns the entries; `can_appeal` (§6) |
| An appeal drafted against a hold could be spent on the removal | Fixed: the appeal names its phase and revision; `409 changed` keeps the draft (§6) |
| Privacy sentences left out "while an appeal waits" | Fixed (§10) |
| Terms and privacy at R3 promised an in-app notice that old builds lack; "answers within 14 days" was a target | Fixed: the sentences say so; "aims to" (§10) |
| §3 and §6 listed different pushes | Fixed: §6 follows §3 |
| `--silent` could hide a hold the author had seen | Fixed: only on a visible comment without an event (§5, §8) |
| Upholding a hidden comment's appeal dropped the operator's answer | Fixed: no answer or note there; the removal is the answer (§5) |
| Minor: outbox lock order, lingering `report_holds`, where a ban's `basis` comes from, the email row's key, `auto` after a removal | Fixed (§5, §6) |

## 15. As built (2026-12-09, server step 1 and the server halves of steps 4 and 5)

Where the build differs from the text above, and why:

- `PLAIN_MOD_NOTICES` takes `off` (default), `routes` or `all`: one variable for R1 to R3
  (routes) and R4 (push and email), so the push and email never start before the email privacy
  sentence is published.
- `report_holds` keys on `(kind, report_id, event_id)` with a cascade from the decision, not an
  `owner` text: a Messages report and a comment report can share an id (a client picks it), so
  the kind is part of every report key, and of the reporter's entry (`report_kind`). `mod_outbox` has one push row per decision revision (the sender fans out to the
  account's signed-in devices at send time) instead of one per device; its unique key is
  `(event_id, rev, channel)`. `mod_appeals` has `alerted_at` for the operator's alert mail.
- The reporter's entry (step 5) is a `mod_events` row of kind `report` with `outcome` `acted` or
  `no_action`, state `closed`, quiet; `Notice` gains `outcome`. It holds the report's site for a
  comment report, nothing for a Messages report. Its key is `(report_kind, report_id,
  account_id)`: once a report is purged its id is free while the entry may stay, and a later
  report with that id (another reporter's) never reaches the first reporter's entry.
- A hold a decision already has runs again from each later step that rests on it (a hidden
  comment removed): the 180 days count from the removal, never from the hold.
- A pending push or email of a ban is cancelled when a later ban of the account exists: a
  reopening never arrives after the account was closed again.
- The notices writes (seen, appeal) recheck the session under the account's lock, as the other
  writes do (wire §3).
- The operator's comment moves (`comments hold|remove|restore|unsilence`) write their `ops_log`
  row in the move's transaction (repeat counts read it); a move that changed nothing writes none.
  A silent removal's row says `<id>: silent`; its reason stays on the decision alone, so it goes
  with the decision and the account.
- Ids a client picks are not taken again while a record names them: a comment id any decision
  names, and a report id a reporter's entry, a hold or a keep names (`409 id_reused`, or
  `report_conflict` for a Messages report). `reports close` checks under the report's lock that
  the report it read (reporter, received time) is the one locked.
- Review 14: report revisions come from one sequence (no two reports share one, so a stale
  `--rev` never matches a report sent again under its id); a ban locks the report it rests on
  inside its transaction and refuses one purged or sent again since the command read it, before
  the deletion-list object is written; a new hold, removal or ban of a target that had a decision
  needs its last revision (`target_rev`, `ban_rev`); the backfill ends a ban decision that is not
  the account's ban now (a previous build's unban and ban during a deploy) as reversed and gives
  the ban its own, and an answer or a send of such a decision is refused or cancelled until then;
  a repeated `reports close`, and the backfill, give reporters the entries of reports a previous
  build closed during the deploy; a push retry goes only to the devices that missed it
  (`mod_outbox.pushed_to`).
- Review 15: an unban whose decision is not the account's ban now is refused until the backfill
  repairs it; a restore whose snapshot holds an earlier ban than the bucket's object takes the
  object's time, so the backfill repairs the decision; reporters' entries are backfilled only for
  closes of the last 30 days (retention never brings one back); a push counts toward the day's two
  from its first delivery (`first_pushed_at`), and a row some device took ends `sent` (`partial`)
  whatever stops it later.
- Reviews 16 to 27: a retraction moves the revision (a command read before it is refused); Delete
  Account clears the account from the log's comment and appeal rows as its last step, under an
  advisory lock per account that every such row takes last too (whichever commits first, the
  other sees it: a row written first is cleared, one written after names nobody), and the daily
  job clears rows a previous build's deletion left; a reporter's entry lives 90 days from its report's arrival and
  none is written for an older report; `seen_by` says which session's acknowledgment counted a
  revision (`claimed`), so of two phones only one shows the toast; the purge job repairs the
  decisions before it purges, so a ban a previous build made holds its report first; every appeal
  call counts as a read (`notices_read`); `ban` and `unban` write their log row in their own
  transaction; the backfill also corrects a reporter's entry whose outcome a previous build's
  second close changed; a send commits `told_at` in a transaction of its own before anything
  leaves, then sends under the same locks and checks again; no row is tried more than a day after
  it was made, whatever its retries' times.
- `--mistake` retracts only while no app ever acknowledged any revision of the decision
  (`seen_rev = 0`), not only the current one: a person who saw "Comment Hidden" is told of the
  reversal.
- The comment commands now write the author's account id into `ops_log` (ids only), so
  `account history`'s 12-month counts and `Repeat` count holds and removals. Delete Account
  clears that id from the comment and appeal rows (review 19). The privacy policy says that log
  keeps the account for 12 months (review 27; a sentence the owner must approve,
  `policy-wording.md` item 4).
- Appeals reach the operator by email only (owner, 2026-12-09: no push to his phone): the report
  alert mail and the daily digest, by decision id, kind, age and handle.
- A hidden decision whose comment row is gone (its thread expired) no longer counts as a
  standing restriction for retention.
- After the first code review round: revisions never repeat on one comment or one account's
  bans (a retried command cannot hit a newer decision); `told_at` keeps "the person may have
  been told" after the outbox rows age out; the list's pages are judged as of the first page
  (`seen_at`), so acknowledging never repeats an entry; repairs answer the appeals of what they
  end and turn a hold an old build removed into a removal; report holds count from the
  decision's own time; `appeals reverse` needs a waiting appeal and `unban` checks it before the
  `banned/` object goes; `reports close` with the same outcome changes nothing.
- After round 2: when a decision row goes (a trigger), `mod_floor` keeps the highest revision
  any deleted decision reached, one number for all targets that names none, so revisions never
  restart after retention or a backfill (reviews 68, 69, 71, 86: a client picks comment ids,
  and an author can post again under one once everything about the old comment is gone; a new
  decision starts past the floor and past its target's own; rows are only added, above the
  highest, so deletions never wait on each other, and retention keeps only the highest, review
  73); an unbanned account's ban change count goes once no ban decision is left, under the
  account's lock (review 86); `status` counts a ban decision stale by the backfill's rule (an
  earlier ban's decision too, review 74); the operator's `target_rev` is the target's own last
  revision, 0 once its decisions are gone; repaired reversals queue
  the push and email an ordinary one would; operator moves lock the open reporters' account rows
  before any comment row (Delete Account's order); `reports close` rechecks under the report's
  lock; `status` lists bans without decisions and decisions without bans; one 10-second limit
  covers all of an account's devices; only a revision's first acknowledgment moves `seen_at`.
- After round 3: one lock order on every path, written at the top of `modevents` (accounts,
  guard, root and comment, reports, decisions) and tested by racing the paths; a move starts
  over when a reporter joined after it read the reporters. The backfill decides each target
  again in its own transaction under the live paths' locks, from what is true then, and tells the
  person as the live command would (a reversal of a shown removal pushes); it is safe at any
  time and the daily `expire_mod_events` job runs it, so the deploy has no "wait for the old
  build" step. A report a decision rests on is kept from the previous build's retention through
  the column that build already honours (`hold_released_at`, moved to 7 days before the 180-day
  cap and put back after; `report_keeps`), never through the safety-or-legal `hold` flag, which
  stays the operator's. A release by either build (`reports hold <id> off`) cannot shorten it:
  0031's `report_kept` trigger remembers every release written while a keep exists, whatever
  its value, as the one to put back, and keeps the later of it and `kept_until`; the keep's own
  writes mark their transaction (`plain.keep_write`) and pass (reviews 64, 65, 67). Reports carry a revision (`rev`, migration `0031`, moved by a trigger on any build's
  change of state or outcome); `reports close --rev` refuses a stale close. `appeals reverse`
  needs the bucket only for a ban.
- Rounds 39 to 60 kept finding one class: the previous build changes comments and bans without
  decisions during the deploy overlap, and each fix guessed for one more transition whether a
  decision still described its target (lifted holds, the author, `banned_at` in the outbox).
  Replaced by one rule (2026-12-10). Triggers from `0031` count every change of a target in
  `target_changes`, whichever build writes it: a comment's insert, delete, state (any write of
  held or removed, even one that leaves it, review 72), whether it has text, and the previous
  build's log row of a hold, remove or restore, committed after its state (review 76; it takes
  the comment's lock first, which a backfill holds from its read of the log to its decision,
  review 77; it counts only against a decision the backfill inferred and it contradicts, never
  against an operator's, review 84; this build's own rows mark their transaction,
  `plain.own_log`) (`c:<id>`); an account's ban (`b:<id>`). A decision notes the count at each of its
  revisions (`changes_seen`, a trigger from `0032`); this build changes the target first and
  the decision after, in one transaction. A decision is its target's while the two agree, or
  while the only change since is its comment's deletion (a thread that expired: the decision
  stands alone; an id taken again never agrees). Every command and answer locks the decision
  through one place that refuses any other (`the target changed since this decision … run
  notices backfill`); the outbox cancels its notices (`moved_on`); the backfill decides it again
  from what the target is, and takes a gone comment's decision as it stands. A model test
  (`TestOverlapModel`) runs random schedules of both builds and checks four invariants after
  every step.
- Rounds 88 to 90 (lead's rulings, 2026-12-11). A ban keeps the report it rests on in its own
  transaction, whichever build bans (0031's `sanctions_kept` on `sanctions`: a keep and the moved
  release time, the report matched as the backfill does); the daily release of keeps and this
  build's purge leave such a report while no ban decision made at or after the ban exists, so a
  previous build's ban during the overlap never loses its evidence before the backfill holds it
  (88-1). Every operator verb that changes a target names what was read, so a command replayed
  after the target changed, or after retention forgot it, is refused: a comment's `--incarnation`
  (hold, remove, restore), a decision's or report's `--rev`, and an account's `--generation`
  (`account history`: the revision floor and the account's ban change count, kept apart; ban,
  unban; invite and moderators by the lead's later ruling take none) (88-2 and the sweep). The floor
  also rises by one whenever retention forgets an account's ban count (unbanned with no decision
  left, or the account gone), and a deleted account's sanctions count as changes of its ban, so a
  generation never repeats (91-1, 93-1); each retention run leaves one floor row (93-2). Account
  history and comments show read the token in the same statement as what they print (91-2,
  92-1); a report's `rev` moves with its hold (92-2). A late log row of the previous build
  decides again a decision the backfill inferred from an older row (94-1). A hold or removal by
  either build keeps the comment's reports in its own transaction (`comments_kept`), and
  retention waits for the comment's decision as it does for a ban's (96-2). The lead's rulings
  on 95 and 96: a verb that changes a person's content or standing acts only on a token from
  the read just made, and every token changes on every change of its target. The comment token
  (`--incarnation`) and the account token (`--generation`, ban and unban only) are opaque: the
  comment's incarnation, change count and last decision revision; the account's floor, ban
  change count and last ban decision revision. Every floor write takes one lock first. One
  seeded property test over every such verb (`TestEveryTokenGoesStaleOnEveryChange`). Rounds
  97 and 98: the comment token adds the floor (a decision made and deleted after the read never
  brings it back); the account token names the account and whether it exists; a keep waits for a
  comment's decision only when `comments_kept` made it (`waits_since`); a push goes to an
  account's devices at once within its one limit. Round 99: the account token names the whole
  account id; both tokens add the number of the target's decisions (retention deleting an older
  one makes them stale); a comment's wait is bounded by its own restriction's 180 days; 0032
  locks the restricted comments' reports before their decisions.
- After round 99 (the lead's ruling, 2026-12-11): the token class had come back in rounds 97
  and 99, each time a path that left a count, revision or floor unmoved. Both tokens now name a
  stamp instead (0031's `target_stamps`): triggers set it to the next value of one sequence on
  every change of the target and on every decision made, changed or deleted, by either build.
  A comment's token is its incarnation and stamp (the stamp stays while the comment does); an
  account's is its id, whether its row exists, and its stamp or, with none, the stamp floor,
  which takes a fresh value under the floors' lock whenever retention forgets a stamp. The
  counts, the last revision and the decision count are gone from both. The class tests:
  `TestATokenMovesWithEveryWrite` (every kind of write, the token never repeats) and
  `TestAReportIsKeptOnlyForItsOwnRestrictions` (each restriction keeps the report only within
  its own bound). A stamp is a row every writer of its target locks, so retention deletes
  decisions one target per transaction, under that target's writers' locks in Delete Account's
  order: the account's row (FOR UPDATE for a ban, FOR SHARE for a comment), the floors' lock,
  the author's guard (only while the account is there: a deleted one gets none back), then the
  comment's row; and it forgets a count before its stamp (reviews 101-1, 108-3 and 110). A
  deleted account has no row: its ban and unban take its advisory lock (31033), the floors'
  lock, and last its tombstones' rows, where the previous build's unban deletes them.

## 16. Sources

- DSA text: https://eur-lex.europa.eu/eli/reg/2022/2065/oj (Official Journal, 2022-10-27).
  Recitals 8, 13, 14, 54, 55: https://www.eu-digital-services-act.com (read 2026-12-09).
- Duties of micro and small hosting providers (Arts. 13, 16, 17 apply): Luxembourg competition
  authority, "Guide DSA micro et petites entreprises", pages 3 to 8,
  https://concurrence.public.lu/dam-assets/fr/publications/documents-information/digital-services-act/guide-dsa-micro-et-petites-entreprises.pdf
  (undated, after 2024-02; read 2026-12-09).
- Statement database excludes micro and small providers:
  https://transparency.dsa.ec.europa.eu/page/onboarding-documentation (read 2026-12-09).
- Micro and small enterprise: Recommendation 2003/361/EC, https://eur-lex.europa.eu/eli/reco/2003/361/oj (2003-05-06).
- Apple: https://developer.apple.com/app-store/review/guidelines/ (1.2 last changed 2026-10-16,
  https://developer.apple.com/news/?id=vvzx6cul).
- Signal: https://signal.org/blog/keeping-spam-off-signal/ (2021-11-01).
- Telegram: https://telegram.org/faq_spam (read 2026-12-09); https://telegram.org/tos/eu-dsa ("as of August 2026").
- Discord: https://discord.com/safety/safer-place-for-teens (2023-10-24);
  https://discord.com/safety/360043712172-how-you-can-appeal-our-actions (2024-02-16);
  https://discord.com/blog/evolving-our-safety-architecture-for-the-digital-services-act (2024-02-16).
- Reddit: https://support.reddithelp.com/hc/en-us/articles/360045734511 (not opened: the site refused; snippet only).
- Mastodon: https://docs.joinmastodon.org/admin/moderation/ (2026-01-15);
  https://docs.joinmastodon.org/entities/AccountWarning (2025-06-30);
  https://help.joinmastodon.org/article/20-moderation-decisions-and-appeals (2026-11-05).
- Bluesky: https://bsky.social/about/blog/11-19-2025-moderation-updates (2025-11-19);
  https://bsky.social/about/blog/10-30-2026-moderation-inbox (2026-10-30).
- YouTube: https://support.google.com/youtube/answer/185111, https://support.google.com/youtube/answer/2802032
  (read 2026-12-09); https://support.google.com/youtube/answer/7687979 (snippet only).

