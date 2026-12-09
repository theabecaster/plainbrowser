# Moderation notices and appeals: design

Status: 2026-12-09, branch `mod-notices`, design. Step 1 of §8 is built on this branch.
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

(Sources and dates in §9.)

### EU Digital Services Act (Regulation (EU) 2022/2065, applies since 2024-02-17)

- **What Plain is.** Site Comments stores and shows comments to anyone: a "hosting service"
  (Art. 3(g)(iii)) that disseminates to the public, so an "online platform" (Art. 3(i)) unless it
  is a "minor and purely ancillary feature" of another service. Comments on other people's
  websites inside a browser are arguably ancillary to browsing; do not rely on it. Messages is
  end-to-end encrypted, between chosen people: not dissemination to the public (recital 14).
  The server stores ciphertext for delivery; treat it as hosting for Art. 17 anyway, since a ban
  ends the service for the person.
- **Scope.** The DSA applies to services offered to people in the EU whatever the provider's
  country (Art. 2(1)), given a "substantial connection" (Art. 3(e)): many EU users or targeting.
  Availability alone is not targeting; EU storefronts and languages lean toward it. Treat Plain
  as in scope once it ships in EU storefronts.
- **Art. 17, statement of reasons: applies to every hosting provider, micro or not.** For each
  restriction (removal, visibility, suspension or ending of the service or the account) the
  affected person gets a clear, specific statement, at the latest when the restriction starts,
  if Plain has a way to reach them. It must hold: (a) what was restricted, where and for how
  long; (b) the facts, and whether it followed a notice or Plain's own look, with the notifier's
  identity only where strictly necessary; (c) whether automated means decided or detected; (d)
  for illegal content, the law; (e) for a terms breach, the term; (f) how to seek redress
  (complaint, out-of-court, court). Art. 17(2): none is owed for "deceptive high-volume
  commercial content". An in-app notice counts: the duty is to inform, not to email.
- **Art. 16, notice and action: every hosting provider.** Anyone must be able to notify illegal
  content electronically; the notifier gets a receipt and, without undue delay, the decision and
  the redress open to them. Plain's Report is that mechanism for account holders; the support
  address serves everyone else.
- **Arts. 20, 21 (internal complaints for 6 months, out-of-court bodies), 23, 24: do not apply
  to micro and small enterprises (Art. 19)**: under 50 people and EUR 10 million. A sole
  developer with no revenue is far inside. Art. 15's yearly report is waived the same way.
- **Still owed by a micro provider:** a point of contact for authorities and users (Arts. 11,
  12); a legal representative in the EU if not established there (Art. 13); terms that say what
  is restricted, how moderation works and how to complain (Art. 14); telling the police of a
  suspected crime against life or safety (Art. 18).

So the DSA does require telling the author of a removed comment and a banned person what, why
and how to contest it. It does not require Plain to run a formal complaint system, publish
reports or join dispute bodies while it is this small. This design gives the notice in full and
a light appeal, which Art. 17(3)(f) can then point to.

### Apple guideline 1.2

Filtering, a report mechanism with timely responses, blocking, published contact information.
Nothing about telling a sanctioned user or appeals. An in-app notice and appeal exceed it and
make "contact information" concrete.

### What others do

| Service | Removal or ban notice | Appeal | Deliberately not told |
|---|---|---|---|
| Signal | No content moderation; a spam-flagged account meets a captcha or a registration ban in the app | Support form | Blocks and reports are silent |
| Telegram | Limits found on use; @SpamBot says the state | @SpamBot, in-app | Reporter gets nothing |
| Discord | A system DM and Account Standing in settings: the rule, the content, the effect | A link per violation | Reporter gets a receipt, no detail |
| Reddit | A message with the rule; the item shows "removed" to its author | A form, within months | Shadowbans and silent spam removals; reports are anonymous to the reported |
| Mastodon | An email and a strikes page with the action and the reason | In the app, once per strike, 20 days | The moderator may choose not to notify; the reporter is never named |
| Bluesky | Email and in-app notice; labels visible on the content | In the app, on the label or takedown | Spam labels can be silent |
| YouTube | Email and a Studio notice: the content, the policy | Once per strike, 30 days (1 year for a channel ending) | Reporter sees only "reporting history" |

The common shape: name the rule and the content to the author; one appeal per action with a
window; never name the reporter; spam may be removed silently; the reporter gets at most a
receipt and a bare outcome.

## 3. The notification matrix

Principles: tell a person what was done to them, once, where they will see it; tell nobody
anything about someone else; never interrupt for something the person cannot act on.

| Action | Author or target | Reporter | Other readers, chat members |
|---|---|---|---|
| Comment held (by hand or auto) | **Nothing.** A hold is a look, not a decision; it ends in restore (nothing happened) or remove (told then). Backstop, step 2: a hold older than 7 days becomes a "Comment hidden" notice with Appeal, so no hold is a silent removal | Nothing | The comment is absent; no marker |
| Comment removed | **In-app notice**: once in a toast at the next open ("Plain removed your comment on example.com", Show), and an entry on Notices with the rule's name, their text, Appeal. No push, no email: nothing is urgent and the account still works | Step 3: a quiet Notices entry, no toast (§3.1) | Absent; no "removed by Plain" marker (no public shaming) |
| Comment removed, `--silent` | **Nothing, and not listed.** Allowed only with rule 6 (spam and scams), where a notice teaches a spammer what passes (DSA Art. 17(2)). The event is still recorded for the operator. Never available for a ban | Same as above | Absent |
| Held comment restored | Nothing (they were never told of the hold) | Step 3: "No rule was broken" entry | Back |
| Removal reversed (appeal or the operator's own second look) | **In-app notice** ("Plain restored your comment on example.com") and, step 2, a push: they asked and are waiting | Nothing | Back |
| Ban | **In-app, clearly**: a toast at the next open of Plain ("Plain closed your account", Show), and the Passport's ban notice with the rule and Appeal. Step 2: one push ("An update about your account") and **one email, only to an account that signs in with email**. An Apple-only account has no address on the server (Plain asks Apple for the name only, and for no relay address), so it gets the app and the push; nothing is sent to an address Plain would have to go and ask for | Step 3: quiet entry | Their comments are absent. In chats nothing is said (as for a deleted account: sends queue and expire) |
| Unban, or a ban appeal that succeeds | **In-app** ("Your account is open again"), step 2: push and the email | Nothing | Comments return |
| Appeal upheld | **In-app** ("Plain answered your appeal") with the operator's optional note; step 2: push; email only for a ban | n/a | n/a |
| Report closed `no_action` | The reported person: **nothing**, ever | Step 3: quiet entry | n/a |
| Site thread slow, off, opt-out, global mode | Nobody singly: the sheet already says it to all | n/a | The sheet's line |
| A site's owner (later, with site claims) | Told of nothing about commenters; may get "comments on your site were turned off" when Plain does it. Out of scope here | | |

Always: the reported person is never told that a report exists, who sent it or how many there
were. Notices name the rule and the person's own content only. This holds for comments too
(uniform, and a thread with two people gives the reporter away). It leaves Art. 17(3)(b)'s
"whether it followed a notice" unsaid; the article asks for it "where relevant", and the
reporter's safety is the reason it is not.

### 3.1 Reporter feedback (step 3, owner decision)

Recommended: one quiet entry per closed report on the reporter's Notices, no toast, push or
email: "Report reviewed" with "Plain acted on it." or "No rule was broken." Never which action,
never anything about the person. Reason: Art. 16(5) asks that a notifier of illegal content
hears the decision, and a reporter who never hears stops reporting. The alternative (nothing,
today's behaviour) is simpler and leaks nothing at all. Not built in step 1.

## 4. The in-app surface

**Notices.** A Passport row, shown only when the account has at least one entry (a control
earns its place). It opens a paper sheet titled "Notices", newest first. Reached also from the
toast's Show.

```
Notices                                  Done
─────────────────────────────────────────────
Comment Removed                        Dec 9
example.com
"the comment as they wrote it"
Spam and scams
                                    [ Appeal ]

Comment Removed                        Dec 2
news.example
"another comment"
Harassment
◷ Appeal sent

Comment Removed                       Nov 20
blog.example
"a third"
Others' work
Plain kept its decision.
"The quote ran to most of the article."

Comment Restored ✓                    Nov 12
shop.example
"a fourth"
```

- An entry is: what happened (title), when, the site, their own text (theirs to see; clipped to
  six lines, tap to open whole), the rule by its name from the terms (never a number alone).
- State is shown, not explained: no line (final, can appeal: the Appeal button), a clock and
  "Appeal sent" (waiting), "Plain kept its decision." with the operator's note if any (upheld),
  a check and "Comment Restored" (reversed).
- **Appeal** opens a field in place ("What did Plain get wrong?") with a send arrow; no second
  screen, no confirmation. One appeal per entry. Sent: the field becomes "Appeal sent" (`success`
  haptic). A failure keeps the text and says "Couldn't send. Try again." Offline: Appeal is
  disabled.
- **Window: 90 days** from the action (`FixedChoices.moderationAppealDays`, the server decides).
  Reason: the report a decision rests on is kept 90 days; an appeal Plain cannot check is not a
  fair one. An entry leaves the list when its window closes without an appeal, or 90 days after
  its answer, so Appeal never sits disabled and nothing explains a deadline.
- Empty: the row is absent, so the sheet has no empty state. Loading failure: "Couldn't load."
  with Try Again.

**The toast** (the shell's existing toast, 4 s): once per change, at the next time Plain is
open with nothing else up; the newest change only. Showing it, or opening Notices, marks the
entries seen on the server, so it never repeats on another device. No badge, no dot, no second
reminder.

| Change | Toast | Button |
|---|---|---|
| Comment removed | Plain removed your comment on example.com | Show |
| Removal reversed | Plain restored your comment on example.com | Show |
| Ban | Plain closed your account | Show |
| Unban | Your account is open again | none |
| Appeal upheld | Plain answered your appeal | Show |

**A banned account.** The Passport's ban notice stays as it is, and "Think it's a mistake? Ask
for a Review" becomes the in-app appeal: the same field, in place, then "Appeal sent", then the
answer. Under it, the account's other entries if any. Sign Out and Delete Account stay. A banned
session may call exactly three more routes (§6): list its notices, mark them seen, appeal. It
can still read Site Comments and browse, as today. When the build's server has no ban entry (an
old server) the support link shows as before.

**Not shown to anyone else.** No marker in a thread, no count on a profile, nothing in a chat.

## 5. Appeals for the operator

They join the report queue, in the CLI and the TUI.

| Command | Does |
|---|---|
| `appeals list [--json]` | Every appeal waiting, oldest first, with "waiting N h" and `overdue` past 14 days |
| `appeals show <event_id> [--json]` | The event (kind, rule, when, silent), the person's handle and id, the comment's host and text, the appeal's words, and the account's earlier events (kind, rule, date, how each appeal ended) and sanctions. Logs `appeals show` |
| `appeals uphold <event_id> [--note <text>]` | The decision stands. The note (at most 500 characters) is shown to the person |
| `appeals reverse <event_id> [--note <text>]` | A comment: `removed` back to `visible` (refused with the reason if the comment is gone or changed state; the appeal is then answered as reversed with "the comment no longer exists"). A ban: `unban`'s whole procedure. The person is told |
| `comments remove <id> --rule n [--silent]` | Now also records the event. `--silent` only with rule 6 |
| `comments restore <id>` | Also takes a `removed` comment that has an event (the operator's own second look): reverses the event and tells the author |
| `unban <account_id>` | Also marks the account's standing ban event reversed and tells the person |

- **The right item.** `uphold` and `reverse` take the event id, act only on an appeal that is
  `waiting`, and are one conditional write: a second run, or a run on the wrong kind of id,
  changes nothing and says so. Each prints the handle, the kind and the host it acted on. The
  TUI confirms with those three before it runs the command.
- **Deadline.** 14 days (moderation §10's existing promise). `reports summary` and the daily
  digest of `report-alerts` should count waiting appeals and the oldest one's age.
- **Abuse limits.** One appeal per event, enforced by the row. 3 appeals per account per day
  (`rate_counters`). 1,000 characters and 4,000 bytes; control, format and bidi characters are
  refused at the door and escaped again on output (`devices.Safe`, the JSON contract's rule).
  An answered appeal cannot be reopened; the support address remains.
- **Evidence.** A comment's event keeps the text. A ban's event keeps the report's id (never
  sent to the app); an appeal puts the retention hold on that report (`hold_reason`
  `appeal <event_id>`) and the answer lifts it, so `reports show` still works when the operator
  decides.

## 6. Server

**Table (migration `0031_mod_events.sql`, additive):**

```
mod_events
  id            uuid PRIMARY KEY          -- UUIDv7
  account_id    uuid NOT NULL             -- the affected account; no foreign key (as comments)
  kind          text  'comment_removed' | 'ban'     (later: 'comment_hidden', 'report_reviewed')
  rule          integer                   -- the terms' rule number
  at            timestamptz NOT NULL
  silent        boolean NOT NULL DEFAULT false      -- never listed, never told
  source        text  'report' | 'own'    -- Art. 17(3)(b), for the operator's record; not sent
  report_id     uuid                      -- the report it rests on; not sent
  comment_id    uuid, host text, body text          -- comment events: the author's own text
  state         text  'active' | 'reversed',  reversed_at timestamptz
  appeal_text   text, appealed_at timestamptz
  appeal_state  text  NULL | 'waiting' | 'upheld' | 'reversed'
  answered_at   timestamptz, answer_note text
  changed_at    timestamptz NOT NULL      -- the last change the person should hear of
  seen_at       timestamptz               -- unseen: seen_at IS NULL OR seen_at < changed_at
  notified_at   timestamptz               -- step 2: when the push or email went
```

Indexes: `(account_id, at DESC)`; partial on `appeal_state = 'waiting'`; partial unique on
`(account_id) WHERE kind = 'ban' AND state = 'active'` (one standing ban event). The migration
also writes a `ban` event for every account banned today (`at = banned_at`, `changed_at = at`),
so people banned before this build can appeal in the app. Comments removed before it get none
(their rule is only in `ops_log`; the text is still in the row but no one was promised a notice).

**Writes, each in the action's own transaction** (no action without its event, no event without
its action): `comments.Remove` inserts the comment event while it holds the comment's lock (not
for an author who is gone); `auth.Ban` inserts the ban event next to its `sanctions` row (not for
"already banned", not for a deleted account); `auth.Unban` and the removal's reversal set
`state = 'reversed'`, `changed_at = now`.

**Routes** (all `NeedBanOK`: an unbound, pending or banned session may call them; they read and
write only the caller's own rows):

| Route | Answers |
|---|---|
| `GET /v1/account/notices` | `{"notices": [Notice], "unseen": n}`: non-silent events, newest first, at most 50 |
| `POST /v1/account/notices/seen` | `204`. Marks every event of the account seen as of now |
| `POST /v1/account/notices/{id}/appeal` `{"text": "…"}` | `200 {"notice": Notice}`. `404 not_found` (not theirs, silent, or gone), `409 appeal_exists`, `409 appeal_closed` (reversed already, or past the window), `400 bad_request` (empty, too long, control characters), `429 rate_limited` |

```
Notice = {"id", "kind": "comment_removed" | "ban", "rule": 6, "at": <ms>,
          "host": "example.com" | null, "text": "…" | null,
          "state": "active" | "reversed",
          "appeal": null | {"state": "waiting" | "upheld" | "reversed", "at": <ms>,
                            "answered_at": <ms> | null, "note": "…" | null},
          "appeal_until": <ms> | null,     // null: cannot appeal (answered, reversed, closed)
          "seen": true}
```

An app that meets a `kind` it does not know skips the entry.

**What a banned session reaches** after this: the five things of §1 plus these three routes.
`GET /v1/account/status` is unchanged.

**Push (step 2).** A plain alert, not the message pipeline (a ban deletes the account's push
jobs and the message worker drops banned devices; this type is exempt by design):
`{"aps": {"alert": {"body": "An update about your account"}}}`, to each device of the account
with a token. No rule, no host, no handle on the lock screen. A tap opens the Passport. At most
one per event change.

**Email (step 2).** Text only, through `mail.Sender`, only to `email_identities.email`, only for
a ban, an unban and a ban appeal's answer. No link that signs in, no button.

```
Subject: Your Plain account was closed

Plain closed your account @ana for breaking this rule: Harassment.

To see more or to appeal, open Plain and go to Messages. Plain never asks you to sign in
from an email.

The rules: https://plainbrowser.com/terms
```

("Your Plain account is open again" and "Plain answered your appeal" follow the same form.) A
failed send is retried by the job for 24 hours, then dropped; the app's notice does not depend
on it.

**Retention.** `expire_reports` (daily) deletes an event 90 days after `at` when it has no
appeal, 90 days after `answered_at` when it has one; never while an appeal waits; never a `ban`
event while the ban stands (the person must be able to see why, whenever they come back).
`ops_log` and `sanctions` keep the audit trail without text for 12 months, as today.

**Account deletion.** Every `mod_events` row of the account goes in the deletion transaction,
with its comment text and its appeal; a waiting appeal ends there (the retention hold it set on
a report is lifted). The ban record that already outlives deletion (tombstones, the `banned/`
object, `sanctions`) is unchanged. A banned person who deletes the account can appeal only by
email; `unban` still works on a deleted account.

**Audit.** Every command writes `ops_log` as today (`appeals show|uphold|reverse`, with the
event id in the note; never the appeal's text).

**CLI JSON** (to add to `docs/moderation-cli.md` when `report-alerts` lands; same rules: `"v": 1`,
RFC 3339 times, escaped text):

```
appeals list --json
{"v": 1, "now": "<time>", "appeals": [Appeal, …]}

Appeal = {"event_id": "<uuid>", "kind": "comment_removed" | "ban", "rule": 6,
          "account": Account, "event_at": "<time>", "appealed_at": "<time>",
          "waiting_s": 7200, "overdue": false,
          "comment": null | {"id": "<uuid>", "host": "example.com"}}

appeals show <event_id> --json
{"v": 1, "now": "<time>", "appeal": Appeal + {
   "text": "…",                       // the person's words
   "silent": false, "source": "report" | "own", "report_id": "<uuid>" | null,
   "state": "active" | "reversed",
   "appeal_state": "waiting" | "upheld" | "reversed", "answered_at": "<time>" | null,
   "answer_note": "…" | null,
   "comment": null | {"id", "host", "text": "…" | null, "state": "removed" | … | null}},
 "history": [{"event_id", "kind", "rule", "at", "silent", "state", "appeal_state"}, …],
 "sanctions": [{"kind": "ban" | "unban", "rule": 3 | null, "at": "<time>"}, …]}
```

`appeals uphold|reverse` print one line and have no `--json`, as the other state changes.

## 7. Words, review rows, threats

**Privacy policy** (both copies, `docs/privacy.md` and `server/internal/web/privacy.md`).

Step 1, a new bullet after "Messages: reports and blocks":

> - **When Plain removes a comment or closes an account:** Plain keeps a note of it for your account: what it did, when, which rule, and for a comment the site and your text. You see it in the Passport under Notices, and you can appeal there once; Plain's owner reads your appeal and answers in the same place. Nobody else sees any of it. A note is deleted 90 days after the action, or 90 days after the answer to your appeal; a closed account's note stays while the account is closed. All of them go when you delete your account. Spam may be removed without a note.

Step 1, in "Delete Account", "a ban record, if you were banned" is unchanged.

Step 2, in the account paragraph, replace "it sends a 6-digit code there each time you sign in,
and nothing else." with:

> it sends a 6-digit code there each time you sign in, and one email if Plain closes or reopens your account or answers your appeal of that. Nothing else.

**Terms** (both copies), step 1. Replace "Plain may remove content and suspend or end accounts
that break these terms or the law." with:

> - Plain may remove content and close accounts that break these terms or the law. A person reads each report and decides; no machine decides alone. Plain tells you in the app what it removed or closed and which rule it was for, except for spam. You can appeal once, in the Passport under Notices, within 90 days; Plain answers within 14 days.

and "Questions, reports and appeals: the address on https://plainbrowser.com/support." stays (the
way in for people without an account, and for a deleted one).

**App Review guide**, 1.2 table, two rows:

| They look for | How Plain meets it | Status |
|---|---|---|
| The person whose content was removed or who was ejected is told (not asked by 1.2; reviewers ask "what happens to the user") | Passport > Notices: the rule and the content; a banned account sees the rule on the Passport | Step 1 |
| A way to contest a decision | Appeal on each notice, answered in the app; the support address for people without an account | Step 1 |

**Threats and abuse.**

| Threat | Answer |
|---|---|
| Appeal text carries terminal escapes or bidi tricks at the operator | Refused at the route (C0, C1, bidi, U+FEFF; line breaks become spaces); `devices.Safe` on every print; the JSON contract's escaping; the TUI prints strings as they are |
| Appeal spam | One per event, 3 a day per account, 1,000 characters; no reopening |
| A forged notice (a web page or a message that looks like one) | Notices exist only on the Passport, drawn by the app from the signed-in API. Pushes carry no detail and no link. Plain never shows a notice in a web view or a chat |
| Phishing email "your account was closed, sign in here" | Plain's email has no sign-in link and says so; only the terms link, on Plain's own host. Email is sent only to email accounts, so an Apple-only user who gets one knows it is false |
| Operator's note as an attack on the person | Shown as plain text, never as a link; 500 characters; control characters refused |
| A notice that leaks the reporter | No field of `Notice` comes from a report. `source` and `report_id` never leave the server. Tested |
| A notice that leaks private content | The only text is the person's own public comment. A ban's notice has no text at all (Messages content is never copied into an event) |
| A spammer learns from notices | `--silent` for rule 6 removals; a ban is always told, and by then the account is over |
| Acting on the wrong item | §5, "The right item" |
| Banned or deleted accounts | §4, §6; tested: a banned session lists, marks seen and appeals, and nothing else new; deletion removes every row and lifts the hold |
| Someone else's notices | Every route filters by the session's account; an id that is not theirs is `404` |
| Notice as a nag | One toast per change, then silence; no badge |

## 8. Build plan

1. **Visible and fair (this branch).** Migration `0031` with the backfill; events written by
   `comments remove` and `ban`, reversed by `unban` and `appeals reverse`; `--silent`; the three
   routes; deletion and retention; the report hold; `appeals list|show|uphold|reverse` with
   `--json`. App: the notices are read when Plain becomes active with a session; Passport >
   Notices; the banned Passport's appeal; the toast; rules 10 and 11 by name. Terms and privacy
   sentences of step 1. Server first, then the app (an app on an old server finds no route and
   shows what it shows today).
2. **Reach.** The account push and the ban emails with the privacy sentence of step 2; the 7-day
   backstop for holds ("Comment Hidden"); waiting appeals in `reports summary` and the digest.
3. **Reporter feedback** (§3.1), if the owner wants it.
4. **Site owners**, with site claims.

For `mod-tui`: an Appeals tab from `appeals list --json`; a detail view from `appeals show
--json` (event, words, history); Uphold and Reverse with an optional note and a confirmation
naming handle, kind and host; "waiting N h" and overdue in the list; a Silent choice on Remove,
offered only with rule 6; Restore offered on a removed comment.

## 9. Sources

(Filled from the research pass; each with its date.)
