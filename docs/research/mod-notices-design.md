# Moderation notices and appeals: design

Status: 2026-12-09, branch `mod-notices`. Design only: nothing is built until the lead has read it (owner, 2026-12-09).
Owner, 2026-12-09: actions on reports "should notify the appropriate parties … don't overdo it,
sometimes people don't have to know … some sort of screen that shows what happened; others can
appeal".

Related lanes, not repeated here: `report-alerts` (operator email alerts, auto-hold, rule 11,
`--json`, `docs/moderation-cli.md`, migration `0030`) and `mod-tui` (`tools/plain-mod`). This
lane adds the affected person's side and the operator commands it needs. Its migration is `0031`.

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
- A notice for a Messages ban does not say whether a report led to it (Art. 17(3)(b) asks for
  this "where relevant"). Reporter safety is the reason. A lawyer should confirm.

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

- An entry holds everything Art. 17(3) asks for, in the fewest words: what was restricted (the
  title, and for a ban "You can't use Messages or post comments. Your comments are hidden.");
  when; the site and their own text (clipped to six lines; a tap opens it whole); the rule by
  its name, with "Rules" opening the terms; who decided ("A person at Plain decided this.", or
  the automatic hold's line); how to contest (Appeal, its date, and the terms).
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
  scrolls. A standing ban, a waiting appeal and anything unseen are always on the first page.

**The toast** (the shell's toast, 4 s): one per change, the next time Plain is open with nothing
else up; if several changed, the gravest (ban, then removal, then answers). Showing it tells the
server that this entry at this revision was seen; other entries stay unseen and get their own
toast at a later open. No badge, no dot, no second reminder.

**A banned account.** The Passport's ban notice stays, with what the ban stops, the rule, and
"Think it's a mistake? Ask for a Review" now opening the appeal field in place, then "Appeal
sent", then the answer. Under it, the account's other entries. Sign Out and Delete Account stay.
When no in-app appeal is open (old server, window closed, answered) the support link shows, as
today.

**Not shown to anyone else.** No marker in a thread, no count on a profile, nothing in a chat.

## 5. The operator's side

Appeals join the report queue, in the CLI and the TUI. Every command that changes something
names its target twice: the id, and what the operator believes it is.

| Command | Does |
|---|---|
| `appeals list [--json]` | Appeals waiting, oldest first: "waiting N h", `overdue` past 14 days |
| `appeals show <event_id> [--json]` | The event (kind, phase, rule, when, silent, revision, delivered or not), the account, the comment's host, text and present state, the appeal's words, the account's earlier events and sanctions, the report it rests on. Logs `appeals show` |
| `appeals uphold <event_id> --account <@handle\|id> --rev <n> [--answer <code>] [--note <text>] [--rule <n>]` | The decision stands. For a hidden comment it also removes it (`--rule` needed) |
| `appeals reverse <event_id> --account <…> --rev <n> [--note <text>]` | A comment: back to `visible`. A ban: `unban`'s whole procedure. The person is told what is true: restored, or "decision reversed" when the comment cannot come back (its author deleted it, it expired, its parent is hidden, the site is off) |
| `comments hold <id>`, automatic hold | Now also record the event (`comment`, phase `hidden`) |
| `comments remove <id> --rule n [--silent --reason <text>]` | Records the event, or moves a hidden one to `removed`. Refused on a comment already removed (no second event) and while an appeal waits (use `appeals uphold`) |
| `comments restore <id> [--mistake]` | Takes `held` and now `removed`. Reverses the event; a waiting appeal is answered `reversed` in the same transaction |
| `ban …` | Records the event. On an account already banned it changes nothing and says "already banned (rule n)"; it only writes the `banned/` object again if it is missing. A different rule needs `unban` first |
| `unban <account_id> [--mistake]` | Reverses the standing ban event; a waiting appeal is answered `reversed` |
| `comments unsilence <id>` | A silent removal becomes an ordinary one: listed, appealable (for a person who wrote to support) |

- **The right item.** `--account` and `--rev` must match the event, or nothing changes: a pasted
  id of another appeal fails on the account, and an event that changed since the operator read
  it fails on the revision. Each mutation is one conditional transaction and prints the id, the
  handle, the kind, the action's date and the first 80 characters of the comment. The TUI shows
  the same, with the whole text, before it runs anything.
- **Typed confirmation (TUI):** `ban`, `appeals uphold` on a ban, and `--silent`: the operator
  types the handle. Remove, restore, reverse and hold: one key, after the summary screen.
- **Undo.** `--mistake` on `comments restore` and `unban`: if the person has not been served the
  event yet (`delivered_at` is null), the event is retracted, never listed, and its unsent push
  and email are cancelled. If they have seen it, it is an ordinary reversal and they are told. A
  removal can be reversed while the comment's row exists and its author has not deleted it; a ban
  always.
- **The answer to the person** is a fixed line by code (`kept`: "Plain kept its decision.";
  `rule`: "This broke the rule named above."; `context`: "Plain looked at the comments around
  it."), plus an optional note of at most 280 characters. The CLI and the TUI print "Shown to
  the person. Never name anyone or quote anyone else." before sending; the server refuses a note
  that holds an `@handle` other than the person's own, a link, or a control character.
- **One person.** Plain has one moderator today. The same person who decided reads the appeal.
  Every event and answer records who (`decided_by`, `answered_by`, from `PLAIN_OPERATOR`), the
  terms say so, and `appeals show` prints "your own decision" so it is read as a second look.
- **Deadline.** 14 days (moderation §10). The person sees "Appeal sent <date>" until then and
  after; nothing nags them. The operator sees `overdue`; `reports summary` and the digest of
  `report-alerts` count waiting appeals and the oldest one's age.

## 6. Server

**Tables (migration `0031_mod_events.sql`, additive; `report-alerts` holds `0030`).**

```
mod_events
  id            uuid PRIMARY KEY           -- UUIDv7; also written into the banned/ object
  account_id    uuid NOT NULL              -- the affected account; no foreign key (as comments)
  kind          text  'comment' | 'ban'    (later: 'report' for the reporter's entry)
  phase         text  'hidden' | 'removed' | NULL (ban)
  rule          integer                    -- NULL for a hidden comment
  auto          boolean                    -- the automatic hold
  at            timestamptz NOT NULL       -- when the restriction began; never reset
  silent        boolean, silent_reason text
  source        text  'report' | 'own'     -- operator's record; not sent
  report_id     uuid                       -- the report it rests on; not sent
  comment_id    uuid, host text, body text -- the author's own text
  state         text  'active' | 'reversed' | 'retracted' | 'closed'
  restored      boolean                    -- on reversal: the comment is readable again
  reversed_at   timestamptz
  decided_by    text, answered_by text
  delivered_at  timestamptz                -- first served to the person's app
  appeal_until  timestamptz                -- delivered_at + 90 days
  appeal_text   text, appealed_at timestamptz
  appeal_state  text  NULL | 'waiting' | 'upheld' | 'reversed' | 'withdrawn'
  answered_at   timestamptz, answer_code text, answer_note text
  rev           integer NOT NULL           -- +1 at each change the person should hear of
  seen_rev      integer NOT NULL DEFAULT 0
  changed_at    timestamptz NOT NULL

report_holds (report_id uuid, owner text, at timestamptz, PRIMARY KEY (report_id, owner))
  -- owner 'event:<id>'. expire_reports skips a report with any row. The existing hold flag
  -- (safety, legal) is never touched by this lane.

mod_outbox (id bigserial, event_id uuid, rev integer, channel 'push' | 'email',
            destination bytea,              -- device id, or the keyed hash of the address
            state 'pending' | 'sent' | 'failed' | 'cancelled', tries integer,
            next_try_at timestamptz, UNIQUE (event_id, rev, channel, destination))    -- step 4
```

Unique partial indexes: one `active` event per `comment_id`; one `active` ban event per
`account_id`. The migration writes a ban event for every account banned today (`at =
banned_at`, undelivered, `seen_rev = rev` so no toast), and `comment` events are not backfilled.

**Locks, one order everywhere:** the account's row (`FOR UPDATE`), then auth's guard where the
action needs it, then the comment's root and the comment, then the `mod_events` row, then
`report_holds`. Removal and hold read the author without a lock, lock the account row, lock the
comment and check the author again; an author gone by then gets no event. The appeal route locks
the account row first too, so Delete Account either sees the appeal and deletes it or runs
before it and the appeal finds no account. Every way an account is deleted (the route, Apple's
notice, the pending-handle expiry, the reconcile) goes through the one deletion transaction.

**Action and event are one transaction.** No removal, hold, ban or reversal commits without its
event change. The `banned/` object is outside Postgres: `ban` checks everything it will write
(the account, no active ban event) under the locks before it puts the object, and the object
carries the event's id; `unban` and `appeals reverse` check the event, the revision and the
appeal state under the locks before they delete it. What a crash can still leave: an object
without a ban (`status` lists it: "run ban again", as today), or a ban without an object (`status`
lists it: "run unban again"). `status` also lists a banned account without an active event and an
active ban event on an account that is not banned, and repairs both from the account's truth; the
restore step (`ApplyBanObject`) creates or reverses events the same way, with the object's id.

**Routes** (all `NeedBanOK`; each reads and writes only the caller's own rows; all answer `404`
while the flag of §12 is off):

| Route | Answers |
|---|---|
| `GET /v1/account/notices[?before=<cursor>]` | `{"notices": [Notice], "unseen": n, "next": cursor \| null}`. Not silent, not retracted. First page: a standing ban, waiting appeals and unseen entries, then the rest by `changed_at`, 50 a page. Serving an entry sets `delivered_at` and `appeal_until` once |
| `GET /v1/account/notices/{id}` | `{"notice": Notice}` |
| `POST /v1/account/notices/seen` `{"seen": [{"id", "rev"}]}` | `204`. Sets `seen_rev` to the given revision where it is higher; a newer revision stays unseen |
| `POST /v1/account/notices/{id}/appeal` `{"text": "…"}` | `200 {"notice": Notice}`. `404 not_found` (not theirs, silent, retracted, gone); `409 appeal_exists` (with the notice); `409 appeal_closed` (not active, past the window, content deleted); `400 bad_request`; `429 rate_limited` |

```
Notice = {"id", "rev": 3, "kind": "comment" | "ban", "phase": "hidden" | "removed" | null,
          "rule": 6 | null, "auto": false, "at": <ms>, "changed_at": <ms>,
          "host": "example.com" | null, "text": "…" | null,
          "state": "active" | "reversed" | "closed", "restored": true | false | null,
          "appeal": null | {"state": "waiting" | "upheld" | "reversed" | "withdrawn", "at": <ms>,
                            "answered_at": <ms> | null, "answer": "kept" | "rule" | "context" | null,
                            "note": "…" | null},
          "appeal_until": <ms> | null,     // null: no appeal open to the person
          "seen": true}
```

An app that meets a `kind`, `phase` or `answer` it does not know shows the entry's date and
"Questions: plainbrowser.com/support". No field comes from a report.

**Push and email (step 4), through `mod_outbox`.** The action's transaction inserts the outbox
rows; a job sends them, retries with backoff for 24 hours, and marks each row. A row whose event
has moved on (a newer `rev`, a retraction, a deleted account) is cancelled before sending, so no
"account closed" email follows an unban. The push is a plain alert, not the message pipeline (a
ban deletes that pipeline's jobs; this type is exempt by design): `{"aps": {"alert": {"body": "An
update about your account"}}}`; no rule, host or handle on the lock screen; a tap opens the
Passport. The email is text only, to `email_identities.email`, for a ban, an unban and a ban
appeal's answer; no link that signs in.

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
{"v": 1, "now": "<time>", "appeals": [Appeal, …]}

Appeal = {"event_id": "<uuid>", "rev": 3, "kind": "comment" | "ban", "phase": "hidden" | "removed" | null,
          "rule": 6 | null, "account": Account, "event_at": "<time>", "appealed_at": "<time>",
          "waiting_s": 7200, "overdue": false, "own_decision": true,
          "comment": null | {"id": "<uuid>", "host": "example.com"}}

appeals show <event_id> --json
{"v": 1, "now": "<time>", "appeal": Appeal + {
   "text": "…", "silent": false, "auto": false, "source": "report" | "own",
   "report_id": "<uuid>" | null, "state": "active" | "reversed" | "retracted" | "closed",
   "delivered_at": "<time>" | null, "appeal_until": "<time>" | null,
   "appeal_state": "waiting" | "upheld" | "reversed" | "withdrawn",
   "answered_at": "<time>" | null, "answer": "kept" | … | null, "answer_note": "…" | null,
   "decided_by": "owner", "answered_by": "owner" | null,
   "comment": null | {"id", "host", "text": "…" | null,
                      "state": "visible" | "held" | "removed" | "deleted" | null,
                      "can_restore": true, "why_not": "author deleted it" | … | null}},
 "history": [{"event_id", "kind", "phase", "rule", "at", "silent", "state", "appeal_state"}, …],
 "sanctions": [{"kind": "ban" | "unban", "rule": 3 | null, "at": "<time>"}, …]}
```

The state-changing commands print one line and have no `--json`. `reports summary --json` gains
`"appeals": {"waiting": n, "oldest_waiting_s": n | null, "overdue": n}` and
`"silent_removals_30d": n`.

## 7. Limits

Every number is enforced on the server; the app only mirrors it. App-side mirrors live in
`FixedChoices` (`moderationAppealMaxCharacters`, `moderationAppealMinCharacters`).

| Limit | Value | Why | Enforced |
|---|---|---|---|
| **Appeals** | | | |
| Appeals per event | 1, ever | A second look, not a negotiation; the support address remains | The row: `appeal_state` set once; `409 appeal_exists` |
| Re-appeal after uphold | None | Same | Same |
| Window to appeal | 90 days from the first time the person's app was served the entry | Long enough for a rare user; counted from delivery so an old build or a phone in a drawer does not eat it | `appeal_until`, set once by the server; `409 appeal_closed` |
| Appeal text | 10 to 1,000 characters, at most 4,000 bytes; line breaks become spaces; control, format and bidi characters are dropped | Short enough to read whole; long enough to make a case; safe on a terminal | The appeal route, before any write |
| Appeals per account | 3 a day | More means spam; an account rarely has 3 events | `rate_limits` bucket `appeal_account` |
| Appeals per device | 3 a day (a bound session's device id) | Several accounts on one phone | bucket `appeal_device` |
| Appeals per address | 10 a day (keyed hash, as auth's limits) | Unbound sessions have no device | bucket `appeal_addr` |
| A banned session may call | `GET /v1/account`, `GET /v1/account/status`, `POST /v1/auth/apple/nonce`, `POST /v1/auth/apple`, `POST /v1/auth/email/start`, `POST /v1/auth/email/finish`, `POST /v1/auth/passkey/sign-in/begin`, `POST /v1/auth/passkey/sign-in/finish` (re-authentication), `POST /v1/auth/sign-out`, `POST /v1/account/delete`, and the four notices routes. Everything else is `403 account_banned`, as today. Reading Site Comments needs no session | The least that lets a banned person see why, appeal, and leave | `auth.Need`; a test walks every route with a banned session |
| Notices reads | 120 an hour per account (list and single) | Each activation reads once | bucket `notices_read` |
| Seen writes | 120 an hour per account | Same | bucket `notices_seen` |
| A deleted account | Loses every event, its appeal and its draft; a waiting appeal ends unanswered; the ban record stays (§9). It can write to support | Deletion means deletion | The deletion transaction |
| **Notices** | | | |
| Moderation pushes | 2 per account per day; more changes wait for the app | An "update about your account" twice a day is already a lot | The outbox job |
| Emails | 1 per ban, 1 per unban, 1 per ban appeal answer; never for comments | Email is for losing or regaining the account | Outbox unique key |
| Email without a verified address | Never | Plain holds an address only for email sign-in (`verified_at` is always set) | The outbox writes a row only from `email_identities` |
| Toasts | 1 per entry revision, 1 per open | No nags | `seen_rev` |
| Silent | Comment removals only; rule 6 and a written reason | Art. 17(2) covers only deceptive bulk commercial content | `comments remove`; `ban` and `hold` have no such flag |
| **Operator** | | | |
| Typed confirmation (TUI) | `ban`, upholding a ban's appeal, `--silent` | The three that end an account or hide a decision | TUI; the CLI's `--account`/`--rev` guard all mutations |
| Reversible | A removal: while the comment row exists and its author has not deleted it (a thread lives about a year after its last reply). A hold: always. A ban: always. An upheld appeal: by `unban` or `comments restore` | Nothing the operator does is final except by the person's own deletion | Server |
| Undo that retracts the notice | `--mistake`, while `delivered_at` is null (typically until the person next opens Plain) | A slip should not reach the person | Server |
| Answer deadline | 14 days, a target | moderation §10 | `overdue` in the list, the summary and the digest |
| Note to the person | 280 characters, no links, no other handles, no control characters | It is the one free text that reaches a sanctioned person | Server |
| Appeal of his own decision | The same person reviews; recorded and stated in the terms | One moderator; honesty over a pretend second reviewer | `decided_by`, `answered_by`, `ops_log` |
| **Abuse** | | | |
| Report flooding at one person | The automatic hold needs 3 counted reporters (`PLAIN_AUTO_HOLD_REPORTERS`, moderation §5.5 of `report-alerts`: active, 7 days old, not blocked by the author), at most 20 holds a day; after a restore the same reporters cannot hold it again. This lane adds: the held author can see it and appeal at once | One number, owned by `report-alerts` | That lane's code |
| A reporter who misreports repeatedly | Proposed to `report-alerts`, not built here: a reporter with 3 `no_action` comment reports in 30 days stops counting toward the automatic hold; `reports show` prints the reporter's outcomes in 90 days. Reports stay capped at 10 a day per account (existing) | Takes the weapon away without punishing | Owner decision §13 |
| Appeal spam | The appeal limits above; no reopening | | Server |
| Ban evasion | The ban record (tombstones: keyed hashes of the Apple subject, each passkey and the email address) refuses sign-up and linking with any of them, after deletion too. A new Apple Account or address passes (accepted, moderation §7.5); rule 9 covers it when found | | Existing |
| **Data** | see §9 | | |

## 8. States

One event per restriction; a new restriction is a new event. `rev` rises on every transition
marked ★ (the person hears of it).

**The event**

| # | From | To | Who | Trigger |
|---|---|---|---|---|
| E1 | none | active, hidden | operator, or the server (automatic hold) | `comments hold`; K reports ★ (quiet) |
| E2 | none | active, removed | operator | `comments remove` on a visible comment ★ |
| E3 | active, hidden | active, removed | operator | `comments remove`, or `appeals uphold --rule` ★ |
| E4 | active, hidden | reversed | operator | `comments restore`, `appeals reverse` ★ (quiet unless appealed) |
| E5 | active, removed | reversed | operator | `comments restore`, `appeals reverse` ★ |
| E6 | none | active (ban) | operator | `ban` on an existing, not banned account ★ |
| E7 | active (ban) | reversed | operator, or the restore step | `unban`, `appeals reverse`, a restore from backup ★ |
| E8 | active, never delivered | retracted | operator | `--mistake` on restore or unban |
| E9 | active (comment) | closed | the author; the server | The author deletes the comment; the thread expires ★ (quiet) |
| E10 | silent | not silent | operator | `comments unsilence` ★ |
| E11 | any | gone | the person; the server | Delete Account; retention |

Rejected by the server: a second active event for one comment or one account's ban (E1, E2, E6
on a target that has one); E2 on a removed, deleted or missing comment; E6 on a banned account
(no-op, nothing written); any change to a ban event's rule; reversed, retracted or closed to
anything but gone; E8 once delivered (it becomes E4, E5 or E7); E3 by plain `comments remove`
while an appeal waits; `--silent` on a hold, a ban or without rule 6 and a reason.

**The appeal** (lives on its event)

| # | From | To | Who | Trigger |
|---|---|---|---|---|
| A1 | none | waiting | the person | The appeal route: event active, not silent, delivered, before `appeal_until`, text valid, limits not hit |
| A2 | waiting | upheld | operator | `appeals uphold` with matching `--account` and `--rev` ★ |
| A3 | waiting | reversed | operator | `appeals reverse`; or `comments restore` / `unban` on its event (same transaction as E4, E5, E7) ★ |
| A4 | waiting | withdrawn | the author; the server | E9 (the comment was deleted or expired) ★ (quiet) |
| A5 | any | gone | the person; the server | E11 |

Rejected: A1 twice, on another account's event, on a silent, retracted, reversed or closed
event, after the window, or over a limit; A2 and A3 on anything but `waiting`, or with a wrong
account or revision; any edit of an appeal's text; any answer after an answer. An event reversed
after its appeal was upheld (the operator's later change of mind) shows the reversal; the earlier
answer is no longer sent to the app.

**Tests map one to one:** each of E1 to E11 and A1 to A5 has a test of the transition and of
its side effects (comment state, ban state, `report_holds`, `rev`, outbox rows), and each
rejected transition has a test that nothing changed. Plus: a banned session against every route;
two devices and `seen`; deletion racing an appeal and a removal; the 50-entry page with a buried
waiting appeal; a `Notice` built from an event that rests on a report holds nothing of it.

## 9. Data

| Table | Holds | Kept | At Delete Account |
|---|---|---|---|
| `mod_events` | The decision, the person's own comment text, their appeal, the answer | 90 days after its last change (`changed_at`); while an appeal waits; a standing ban's event while the ban stands; an event never delivered, 1 year | All rows of the account go, silent ones too |
| `report_holds` | That a report is evidence for an event | From the action until the appeal window closes or the appeal is answered, at most 180 days after the action; after that the operator decides without the report and says so (moderation §7.6) | Rows for the account's events go |
| `mod_outbox` | Pending pushes and emails (device id; a keyed hash of the address) | 7 days after sent or failed | Pending rows cancelled, all rows go |
| `ops_log` | Commands, ids, rule; never text | 12 months; append-only: rows are inserted and aged out, never updated or deleted by a command | Stays (ids only) |
| `sanctions`, tombstones, `banned/` | The ban record | While the ban stands, and 12 months after an unban (existing) | **Stays**, as today |
| `rate_limits` | Appeal counters | Their window | Go (existing) |

Legal basis for what stays after deletion, in one line: the ban record is kept to enforce the
ban and to answer a later complaint (legitimate interest; GDPR Art. 6(1)(f), Art. 17(3)(e)),
and it holds keyed hashes and ids, no text.

## 10. Words, review rows, threats

**Privacy policy** (both copies). New bullet after "Messages: reports and blocks", when step 1
ships:

> - **When Plain hides or removes a comment, or closes an account:** Plain keeps a note of it for your account: what it did, when, which rule, and for a comment the site and your text. You see it in the Passport under Notices and can appeal there once; Plain's owner reads your appeal and answers in the same place. Nobody else sees it. A note is deleted 90 days after it last changed; one with an appeal waiting is kept until the answer, and a closed account's note while the account is closed. A report a decision rests on is kept until the time to appeal has passed, at most 180 days. For deceptive bulk spam Plain keeps the note but does not show it. All of this goes when you delete your account; a ban's record stays, as described under Delete Account.

In "Messages: reports and blocks", "are deleted after 90 days" gains "(longer while a decision
that rests on one can still be appealed, at most 180 days)", and the same in Site Comments'
"A report keeps a copy of the reported comment for 90 days".

When step 4 ships, in the account paragraph, replace "it sends a 6-digit code there each time
you sign in, and nothing else." with:

> it sends a 6-digit code there each time you sign in, and one email if Plain closes or reopens your account or answers your appeal of that. Nothing else.

**Terms** (both copies), when step 3 (the app) ships. Replace "Plain may remove content and
suspend or end accounts that break these terms or the law." with:

> - Plain may hide or remove content and close accounts that break these terms or the law. A person decides; a comment that several people report is hidden until that person has looked. Plain tells you in the app what it did and under which rule; only deceptive bulk spam is removed without a notice. You can appeal once, in the Passport under Notices, within 90 days of seeing it. Plain is run by one person, who also reads appeals, and answers within 14 days.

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
| A notice leaks the reporter | No field of `Notice` comes from a report; `source` and `report_id` never leave the server; a ban's notice has no text and no provenance. Residual: timing (a ban soon after a quarrel) cannot be hidden |
| A spammer learns from notices | `--silent` withholds the rule and the moment. It does not hide the removal: public reads show it. Explanations never describe how something was detected |
| Acting on the wrong item, or twice | `--account` and `--rev`; unique active events; conditional writes |
| An old appeal undoing a newer sanction | A reversal acts only on the active event; direct `restore`/`unban` answer the waiting appeal in the same transaction |
| Someone else's notices | Every route filters by the session's account; another's id is `404` |

## 11. Build plan

Not started: the lead reads this design first (owner, 2026-12-09).

1. **Server, behind the flag.** Migration `0031`; events from hold, automatic hold, remove,
   ban; reversals; `--silent`, `unsilence`, `--mistake`; the no-op `ban` on a banned account
   and the refused second removal (these two fix today's behaviour and ship unflagged); the
   four routes; `report_holds`; deletion; retention; `status` reconciliation; `appeals
   list|show|uphold|reverse` with `--json`. Go tests: §8's list.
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
call changes its answer.

| Step | Ships | Flag `PLAIN_MOD_NOTICES` | What people see |
|---|---|---|---|
| R0 | Server with the migration | off | Nothing new. Routes answer `404`; no events are written; `appeals` commands say "off" |
| R1 | Flag on in dev, then prod | on | Events are recorded from now on; existing bans are backfilled. No app shows them yet, and no appeal window runs (it starts at delivery). Operators use the CLI |
| R2 | TUI | on | Operators: the Appeals tab |
| R3 | App build with Notices | on | New builds: notices, appeals, toasts. Old builds: a banned one shows the rule and the support link, as today, and appeals by email (the operator answers with `unban` or by mail); a removed comment shows nothing, as today, and its entry waits, with its full window, for the update |
| R4 | Outbox, push, email | on | Push reaches old builds too (a plain alert; a tap opens Plain) |

Turning the flag off again stops new events and hides the routes; rows stay. `mod-tui` must
treat "off" and a missing `appeals` command as "no appeals", not an error.

For `mod-tui`: an Appeals tab from `appeals list --json`; a detail view from `appeals show
--json` (event, the person's words, history, `own_decision`, `can_restore`/`why_not`); Uphold
(answer code, optional note with the warning line and a 280 counter) and Reverse, passing
`--account` and `--rev` from what was shown; typed handle for ban, ban-appeal uphold and silent;
"waiting N h" and overdue; Silent on Remove only with rule 6, asking for the reason; Restore on
a removed comment; Mistake on restore and unban, shown only while `delivered_at` is null;
Unsilence.

## 13. For the owner

Decisions, each with a recommendation:

1. **Hidden comments are listed, quietly.** Recommended. The law counts a hold as a restriction,
   and the entry is silent unless the person looks. The alternative (say nothing for the first
   24 hours) is simpler and leaves a gap.
2. **The reporter hears the outcome** (step 5): "Plain acted on it." or "No rule was broken.",
   nothing more. Recommended, and needed before an EU release (Art. 16(5)).
3. **Reply authors under a removed comment are not told.** Recommended to keep; the other way
   is to keep replies visible under a "Removed comment" placeholder, which changes moderation.
4. **Silent removal exists, narrowly** (rule 6, a written reason, counted in the summary).
   Recommended; dropping it is the safest reading of the law.
5. **The note to the person stays free text** (280 characters, guarded). Recommended; fixed
   answers only is safer and colder.
6. **Appeal window: 90 days from when the person saw it.** Recommended. The DSA's six months
   binds only larger services.
7. **A reporter with 3 unfounded reports in 30 days stops counting toward the automatic hold**
   (for `report-alerts` to build). Recommended.
8. **Reports that a decision rests on are kept up to 180 days** (today 90). Recommended; the
   privacy policy changes with it.
9. **Before an EU release:** name a legal representative in the EU (Art. 13 has no exemption
   for small providers) and have a lawyer read §2 and the Messages-ban provenance gap. Not
   something this lane can do.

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

Round 2: see the end of this section.

## 15. Sources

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

