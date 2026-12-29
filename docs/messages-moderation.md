# Messages: moderation

Status: spec, draft 2 (2026-12-04). Plan section 13, item 5. Draft 1 failed three review rounds
by adding machinery; this draft cuts phase 1 to what a private alpha of invited friends needs
and moves the rest to section 14, gated on the first public build.

## 1. Purpose

Turn the plan's safety section (`docs/research/messages.md` section 10) into exact rules for
phase 1: what users may not do, the server limits, block, report, the owner's review by hand,
the ban, the invite gate, retention, and what App Store guideline 1.2 needs.

Principles, all from the plan:

- Messages are end-to-end encrypted. Plain does not scan messages, on the server or the phone.
- Moderation is report-based. Plain sees a message only when a member reports it, and only the
  messages the reporter chose to send.
- Phase 1 is a private alpha: every account was invited, at most `max_accounts` exist, and one
  person, the owner, runs it. There is no review page, no automatic sanction and no staff.

## 2. Depends on

| Spec | Assumption |
|---|---|
| Protocol (`messages-protocol.md` §12) | A report item is the decrypted header `H`, the body and the sender's signature, as received. §12 defines the checks ("the item verifies") and the manifest bytes the reporter's device signs. This spec defines no bytes of its own. Category numbers in the manifest are section 3's. The server keeps device-list history as protocol §2 asks (operations 4) |
| Wire (`messages-api.md`) | `POST /v1/reports` (§12), invites (§11), blocks and requests (§8), the `account_guard` row as lock 1 of its lock order (§5), error codes `rate_limited`, `account_banned`, `report_conflict`, `invite_limit`. `send_banned` stays reserved and is never returned in phase 1. `GET /v1/account/status` is defined here (7.4). The wire's block rules (§8) are the block; this spec adds only policy (4.2) |
| Auth (`messages-auth.md`) | Wins on auth matters. Ban tombstone tags and their bytes (§6.3), restricted sessions for a banned account (§7.3), invite redemption and its locks (§6.3, §6.6), Delete Account writing the pending case (§8), the `/ops/` passkey sign-in (§5.6, used from phase 2 only: phase 1 serves no `/ops/` route) |
| Operations (`messages-operations.md`) | The `plain-server` command and how the owner runs it (9.5), the `banned/` deletion-list objects that make a ban survive a restore (6), the retention job, the owner push |
| Storage (`messages-storage.md` D6) | The app keeps each received message's evidence for 30 days, so a report can carry messages up to 30 days old. The server sets no age rule of its own |

### Deviations from the plan

| Plan says | This spec | Reason |
|---|---|---|
| Phase 1: the owner gets each report by email | A push "New report" to the owner's own Plain, and the evidence read with a command on the server (section 6) | Email needs a mail provider, DNS and a secret, and would carry message text outside the server. The server already speaks APNs |
| Sanctions (warning, 7-day send ban, account ban) in phase 2 | The account ban alone in phase 1; the rest stays in phase 2 | Removing a person from the alpha must be possible from the first report. Auth already defines the banned state |

Both are lead decisions of 2026-12-04, written into plan sections 3 and 10; the owner may revisit.

## 3. What is not allowed

This is the text users read. It is published at `plainbrowser.com/terms` and linked from the
Passport screen. Review actions cite the rule number.

> **What is not allowed in Plain Messages**
>
> 1. **Child safety.** No sexual content involving anyone under 18. No contact meant to groom or exploit a child.
> 2. **Threats and violence.** No threats, no encouraging violence or self-harm.
> 3. **Harassment.** No repeated unwanted contact after someone blocks you or asks you to stop. No targeting a person or a group for who they are.
> 4. **Private images and information.** No intimate images of someone without their consent. No sharing someone's private details (address, phone, documents) to hurt them.
> 5. **Sexual content sent to people who did not ask for it.**
> 6. **Spam and scams.** No bulk or repeated unwanted messages, fake offers, phishing, malware or links meant to steal accounts or money.
> 7. **Illegal goods and services.**
> 8. **Pretending to be someone else.** No handles or profiles meant to fool people.
> 9. **Getting around Plain's limits or a ban.** No new accounts to avoid a ban, no tools that send in bulk.
>
> **If you see it:** report it from the message (long press, Report), or block the person.
> **What happens:** Plain does not read your messages. It looks at reported messages and may end the account of anyone who breaks these rules. Plain does not tolerate this content.
> **Contact and appeals:** the address on `plainbrowser.com/support`.

Report categories. The reporter picks one; the number is the manifest's `category`:

| `category` | Shown in the app | Rules |
|---|---|---|
| 1 | Child safety | 1 |
| 2 | Threats or self-harm | 2 |
| 3 | Harassment or unwanted sexual content | 3, 4, 5 |
| 4 | Spam or scam | 6 |
| 5 | Something else | 7, 8, 9 |

Any other value is refused `400 malformed`. The category only sorts the owner's list (6.2).

Site Comments adds two rules to the terms, for public comments only: "10. **Others' work.** No
copying long passages of articles or other people's work." and "11. **Explicit content in
public.** No sexual content, nudity or graphic violence." (`docs/terms.md`). Their report
categories are 5 and 3. `comments remove --rule` and `ban --rule` take 1 to 11; a ban that rests
on a Messages report (`--report`) takes 1 to 9 only, since 10 and 11 are Site Comments rules
(2026-12-09). The app's ban notice names rules 1 to 9 and says "Plain's rules" for 10 and 11.

## 4. Limits on the server

### 4.1 The numbers

"New" means the account was created less than 7 days ago.

| Limit | New account | Older account | Window |
|---|---|---|---|
| `message` bundles, per account | 30 | 30 | minute (plan) |
| `control` and `self` bundles, per account (receipts, edits, reactions' controls, sync) | 120 | 120 | minute (wire §15) |
| New requests: a first DM message to someone who has not accepted you, or a group add of such a person | 20 | 50 | day (plan gives 20 for new) |
| Groups created | 3 | 10 | day |
| Members added to groups | 30 | 100 | day |
| Reports | 10 | 10 | day (plan) |
| Exact handle lookups | 60 | 60 | hour (wire §15) |
| Invite codes | none | 3 unused and unexpired; 3 minted in any 7 days | section 8 |

Limits the wire spec owns stay there: one pending message per DM request, 5 pending group
requests per account, pings, typing, attachment quota, 32 members, 5 devices. A DM request its
recipient deleted 3 times is not started again: the sender's later messages reach none of the
recipient's devices, as a block's do, and the sender is not told (wire §8, review M17,
2026-12-05). The same holds for group requests (review round 2): once an account deleted 3 group
requests from one account (each a leave while still a request, counted in `group_declines`), that
account's group create or add naming it answers `403 not_allowed`, as a block does ("Couldn't add
@ana."). Accepting that account (writing to it first, or Accept) ends it.

Site Comments' limits ("new" is under 7 days; `research/site-comments.md` §10):

| Limit | New | Older | Window |
|---|---|---|---|
| Comments and replies, per account | 5 | 30 | hour |
| Same | 20 | 200 | day |
| Comments and replies on one host, per account | 3 | 10 | hour |
| Likes and unlikes that change the state, per account (an unlike is never refused) | 60 | 300 | hour |
| Comment reports, per account | 10 | 10 | day, shared with the reports above |
| Comments and replies on one host, all accounts | 60 | 60 | minute; `429 host_busy` |
| A host in `slow`, per account on that host | 1 | 1 | 10 minutes |

There is no cap on blocks. Blocking is a safety action and always works.

### 4.2 How a limit is counted

- A window is fixed and UTC-aligned: the clock minute, the clock hour, the UTC day. One row
  `rate_counters(account_id, kind, scope, window_start, n)` per window. `scope` is empty for a
  per-account counter and the host for Site Comments' per-host ones. The host-wide counter
  uses the nil account id; no guard protects it, so its check and increment are one atomic
  upsert.
- The check and the increment run in the transaction that performs the action, after that
  transaction holds the acting account's `account_guard` row `FOR UPDATE` (the wire spec's
  lock 1, which every limited action takes first). So two concurrent actions of one account
  cannot both pass a limit, and a refused or rolled-back action counts nothing.
- Over a limit: `429 rate_limited` with `retry_after_s` = seconds to the end of the window,
  nothing performed, nothing queued.
- Honest bound: because windows are fixed, up to twice a limit can pass in the span of one
  window that straddles a boundary (30 at 11:59:59 and 30 at 12:00:00). No rule here relies on
  more.
- The invite limits are counted from the `invites` rows themselves under auth's account lock
  (auth §6.6), not from `rate_counters`.
- Rows older than 2 days are deleted by a job (operations 5.4). Counters returning to an older
  value in a restore is accepted.
- Time comes from one injected clock.

### 4.3 Block

The wire spec's §8 is the whole mechanism: content stops both ways at the server, queued
envelopes become `void`, pushes stop, the blocked side is not told. The app hides a blocked
person everywhere and lists them under Passport, Blocked, with Unblock. A block made on the
device is the device's own record too (storage); operations 7.5 uses that to keep blocks true
after a database restore.

## 5. Reports

### 5.1 What a report contains

Sent by the reporter's device after the reporter sees the preview (UX plan: "These messages are
sent to Plain."). The request is the wire spec's §12; the signed manifest is protocol §12.

| Field | Rule |
|---|---|
| `report_id` | UUIDv7 chosen by the device. The idempotency key (5.2) |
| `conversation_id` | Any conversation id. Membership is not checked at receipt; an item counts only if it verifies (6.3), and a verified item was sealed to the reporter |
| `category` | 1 to 5 (section 3) |
| `note` | Optional. At most 280 Unicode scalar values and 1,120 UTF-8 bytes. **Normalized** means: no character that 6.3's output rule escapes, and no Unicode white space at either end; no other change (no Unicode normalization form). The device normalizes before it signs. The server refuses (`400 malformed`) a note that is not normalized or whose UTF-8 bytes do not hash to the manifest's `note_hash` |
| `reported_account_ids` | 1 to 5 accounts, sorted, unique, none the reporter; exactly 1 with a `profile` |
| `profile` | Optional (report-gaps, 2026-12-20): a person as their People Nearby row showed them, `{handle, name}`. `handle` is of the handle rules' shape (3 to 20 characters, lowercase); `name` is at most 64 scalar values, empty when the row showed none. Nearby shows no photo, so none is sent. Signed under the `plain.report.v2` manifest (protocol §12). It is the reporter's word: the server checks only the handle (6.3) |
| items with role `chosen` | 1 to 10 (0 to 10 with a `profile`). An edited message is sent as its original envelope and each applied `edit` envelope, each an item with the message's role (protocol §12). Someone's reaction is sent as its own `reaction` envelope (class `message`), kept on the device 30 days like a message's (ugc-report-block, 2026-12-20). A group's new name or photo is sent as its own `group_meta` envelope (class `control`), kept on its line 30 days; only a change (no `of`, no `want_photo`), whose `commit` is its own `membership_hash` (report-gaps, 2026-12-20). An answer of Plain Team is sent as its own `team_a` envelope (class `control`), kept beside it in the help log for 30 days; an answer the app wrote on the phone, or one with no envelope kept, is sent as a `team_shown` item: what the app showed, signed by the reporter's own device (protocol §12; team-report, 2026-12-29) |
| items with role `context` | 0 to 40: the app offers up to 20 messages around each chosen one |
| all items | At most 50, each at most 64 KiB (`H`, body and signature together), the request at most 2 MiB (wire) |
| `created_at`, `manifest_sig` | Protocol §12 |

A report carries text only: message text and a card's text fields. It carries no attachment
bytes and no attachment keys beyond what the reported body itself holds; the owner does not
view images in phase 1 (accepted limit, section 15).

### 5.2 What the server does with a report

In order; the first failure answers and stores nothing.

1. The session is bound and not banned (auth). Shape and sizes of 5.1: else `400 malformed` or
   `413 too_large`.
2. `manifest_sig` verifies over the protocol §12 bytes, rebuilt from the request, with the key
   of the session's own device: else `400 bad_signature`.
3. One transaction. Lock `FOR SHARE`, in ascending id order, the `accounts` rows of the
   `reported_account_ids` that exist (auth §6.6, item 3; Delete Account and a ban take them
   `FOR UPDATE`); then, in ascending account id order, the `pending_cases` rows of the named
   accounts that have one (the retention job and a ban take them `FOR UPDATE`, 7.5); then the
   reporter's `account_guard` row `FOR UPDATE` (wire lock 1). So a report is ordered against
   the deletion of an account it names and against the removal of that account's pending
   case: either the deletion sees the open report and writes the pending case, or the report
   finds the account already gone with no pending case (it is stored all the same; 7.5's
   second accepted limit applies). If `(reporter account,
   report_id)` exists with the same manifest hash (SHA-256 of the signed bytes), answer `202`
   with the stored answer and count nothing; with another hash, `409 report_conflict`.
4. The daily limit (4.1): else `429 rate_limited`. The app says "You can send more reports
   tomorrow. You can still block." A report the reporter sent from the sheet is then not kept
   (it would go later, unseen); a queued report sent by itself waits for `retry_after_s`. A
   Block asked with the report still happens (2026-12-05).
5. Insert the report (`state = open`) with the request as received, and commit. Answer `202
   {"report_id", "status": "received"}`. `status` is always `received`; phase 1 has no later
   status for the reporter.
6. After the commit, send the owner push (6.1).

The server does not verify items at receipt and tells the reported accounts nothing. Storing an
unverified report costs at most 2 MiB; 10 a day per account and `max_accounts` bound the total
(section 13).

### 5.5 The automatic hold (Site Comments, 2026-12-09)

A report never hides anything alone. Several do: once 3 counted accounts have an open report of
a visible comment, the server holds it (`held`: hidden from everyone, its sub-thread too,
reversible), writes `comments auto-hold` with the comment id and the count to `ops_log`, and the
next alert says "held automatically". A person then restores it (`comments restore`, which closes
its reports with `no_action`) or removes it. Nothing else is automatic: no ban, no removal.

- A reporter counts when its account is active, not banned, at least 7 days old when it
  reported (the age Site Comments already treats as new), and not blocked by the comment's
  author. One report per account per comment (the table's unique key), so K is K people.
- Only open reports count: after a restore, the same reporters cannot hold it again; it takes K
  new ones.
- At most 20 automatic holds a UTC day; past that, reports only alert.
- The hold runs right after the report commits; the alert job's sweep (every minute) holds any
  the request missed. K is `PLAIN_AUTO_HOLD_REPORTERS` (default 3; 0 turns the hold off; 1 is
  refused).
- Messages and AI summary reports have no automatic hold: messages are private and
  end-to-end encrypted, and a summary is on the reporter's phone only.

## 6. The owner's review, by hand

### 6.1 How the owner learns of a report

- The owner's accounts are the rows of `moderators(account_id, since)`, written only by
  `plain-server moderators add <handle>` (auth §5.6 names this table as the one source of the
  role).
- For each new report the server sends one APNs alert to every device of those accounts: title
  "Plain", body "New report", `apns-collapse-id` `report`, no `mutable-content`, no user
  data, and `badge` = that account's unread message count as in every alert (plan section 3,
  decision 4); a report never changes the count. At most one such push per 10 minutes; reports in between send none.
- If a report is still `open` 20 hours after receipt, one more push: "Report waiting". Then
  none for that report. The hourly `report_reminder` job (operations 5.4) sends it and sets the
  report's `reminded_at` in the same transaction that claims it, so it is sent at most once.
- A push can fail. The owner runs `plain-server reports summary` (or the moderation terminal
  app, `docs/moderation-cli.md`) every day; that routine, not the push or the email, is what the
  response target of section 10 rests on.

### 6.1a Email alerts and the daily digest (2026-12-09)

Optional: only when `PLAIN_REPORT_ALERT_EMAIL` is set. Unset, nothing is mailed and the start
logs one line saying so. Code: `server/internal/reportalerts`; values: `config.DefaultReportAlerts`.

- **Alert.** The `report_alerts` job runs every minute and is woken after each stored report
  (Messages, comment and AI summary reports). It mails the open reports no alert has named yet
  (`alerted_at` NULL): at once after a quiet spell, otherwise 15 minutes after the last alert, so
  a burst is one mail with a count. At most 8 alert mails a UTC day: with the sign-in budget of
  90 that keeps the service under Resend's free 100. Past the cap, reports wait for the next
  day's first alert and the digest.
- **What an alert holds.** Per report: its id, kind, category, age, and the commands to act.
  Messages: the reported handles and the item count, never a message or the note ("open with
  `reports show`"). Comments: the host, the author's handle, the comment's public text as kept at
  report time, and its state (visible, held, held automatically). AI summary reports: the
  feature and reason only; the summary, page and search are the reporter's. Never the reporter or
  the reporter's note. Every value a person wrote is escaped onto one line (6.3's rule), so a
  comment cannot forge a command line in the mail. Text only, no HTML; the subject holds counts
  only.
- **Outage.** A send never runs in a report request, so a mail outage never fails or slows one.
  A failed send marks nothing and is retried after 1, 2, 4 … up to 30 minutes; meanwhile the job
  stays failed in `job_runs`, so `/readyz` shows `job` and `plain-server status` shows it.
- **Digest.** The `report_digest` job (hourly) sends once a UTC day from 14:00 UTC: "N open
  reports, oldest X hours", every open report's id, kind and age, the held comments, and a
  `LATE` line first when a report is 20 hours old or more. Nothing when nothing is open or held.
  A failed digest is tried again the next hour.

### 6.2 The commands

All review is done with `plain-server`, run inside the service container (operations 9.5).
Whoever can do that already has full access to the database, so the command adds no new way in.
Every command below appends a row to `ops_log(at, command, account_id, report_id, rule, note)`,
which holds no message text. A read-only command run with `--database <url>` against another
database (operations 9.5) writes nothing anywhere.

| Command | Does |
|---|---|
| `reports summary` | Counts by kind and state, open reports by age (20 to 24 hours and over 24 hours are the late ones), held comments, the alert email's state |
| `log [--limit n] [--before <id>]` | The moderation log (`ops_log`), newest first |
| `reports list` | Every report that is `open` or on hold: category 1, then 2, then the rest; oldest first inside each. Columns: id, state, age, category, reporter handle, reported handles, item count, `hold` |
| `reports show <id>` | The report (6.3) |
| `reports close <id> --outcome no_action\|banned [--note <text>]` | Sets `state = closed` (rule below the table) |
| `reports hold <id> on\|off --reason <text>` | Section 9 |
| `ban <account_id\|@handle> --rule <1-11> (--report <id> \| --comment-report <id> \| --reason account\|comments)` | 7.1. With `--report`, rules 1 to 9 |
| `unban <account_id>` | 7.6 |
| `invite mint [--count n]`, `invite hold <@handle>`, `invite release <@handle>` | Section 8; 7.5 |
| `away <RFC 3339 time>\|off`, `gate off` | 7.4, section 8 |
| `moderators add\|remove <@handle>` | 6.1 |

Site Comments' commands (`research/site-comments.md` §10), each writing `ops_log` with the
comment id or the host, never a comment's text:

| Command | Does |
|---|---|
| `reports list`, `reports show\|close\|hold <id>` | Also cover comment reports (`kind` `comment`), listed after the others |
| `comments show <id>` | The comment, its host, author, reports, and its parent for a reply (6.3's escaping) |
| `comments hold <id>` | `visible` to `held`: hidden from all, its sub-thread too |
| `comments held` | Every held comment, who held it (`auto` or `operator`) and its open reports |
| `comments remove <id> --rule <1-11>` | To `removed`, for good; closes its reports |
| `comments restore <id>` | `held` to `visible` only; closes its reports with `no_action` |
| `ban … --comment-report <id>` | 7.1 with a comment report as the evidence: the reported comment's author must be the account |
| `comments host <host> open\|slow\|off [--reason <text>]` | The per-host switch |
| `claims list [--host <host>] [--account <@handle>]`, `claims show <host>` | Site claims and their log (`research/site-claim-design.md` §2.7) |
| `claims revoke <host> --note <text>`, `claims revoke --account <@handle> --note <text>` | Ends the claim that holds the host, or every live claim of the account, and bars that account from those hosts |
| `claims deny <host> add\|remove [--exact yes] --note <text>` | Hosts nobody may claim, with every host under them unless exact; `add` ends the claims it covers. The `ops_log` row of a claims command loses the account at Delete Account, as a comment row does |
| `comments optout <host> add\|remove [--note <text>]` | The global list of sites whose owners asked for Site Comments off |
| `comments mode on\|read-only\|off` | The global switch |

`reports close --outcome banned` is refused unless at least one of the report's
`reported_account_ids` is banned. Closing is otherwise free: it records the owner's decision.

The read commands (`reports list|show|summary`, `comments show|held`, `log`) take `--json` for
the moderation terminal app: the shapes are in `docs/moderation-cli.md`.

### 6.3 What `reports show` prints

Only what the reporter's device sent, plus facts the server already holds.

- The category, the note, the reporter's handle, the line "Selected by the reporter. Messages
  may be missing."
- Each item in `sender_ts` order (an `edit` item prints as "Edit:" under its message): `chosen` or `context`; the sender's handle (or "deleted
  account"); the sender's time; then either the text, or "Could not be verified" and nothing
  else.
- **An item verifies** when every check of protocol §12 passes: `H` and the body parse, the body
  matches `body_hash`, the signature verifies with a device key from the sender account's list
  history, `recipient_account` is the reporter, and `conversation_id` is the report's.
  Verification runs each time the report is shown, from the stored request and the list
  history; nothing about it is stored.
- A reaction prints "Reaction: " and its emoji (ugc-report-block, 2026-12-20).
- A group's new name prints "Group name: " and the name ("Group name removed" when cleared); a
  new photo prints "Attachment (not shown): group photo" ("Group photo removed" when removed); the
  picture is never fetched (report-gaps, 2026-12-20).
- An answer of Plain Team prints "AI answer: " or "Automatic answer: " and its text (team-report,
  2026-12-29). The account's AI choice travels in the same kind of body and never verifies as an item.
- **What the app showed as Plain Team's answer** (`team_shown`, protocol §12) is the reporter's
  word, never proof. It prints with "Not proven" in the sender's place, then "What the reporter's
  app showed as Plain Team's answer (not proven)", then the answer as above. It prints only when the
  reporter's own reporting device signed it, in the reporter's chat with the Plain Team account, in
  a report about that account alone; any other prints "Could not be verified". It never supports a
  ban (7.1 needs a verified item), and nothing acts on it by itself.
- A profile prints first, as `[chosen]` with the reported account: "Profile shown in People
  Nearby", then "Username: @handle" with "(the account's handle)", "(the account's handle is now
  @other)" or "(the account is deleted)", then "Name: … (as the reporter saw it)". `--json` gives
  it as `profile` (`handle`, `name`, `handle_matches`, `lines`; null without one). A profile never
  supports a ban (7.1 needs a verified item); an impersonating handle is banned with `--reason`.
- A card prints its text fields (platform, author, caption, address) as text. An attachment
  prints "Attachment (not shown)" with its kind. A `file` prints "Attachment (not shown): file"
  with its type, then its name and caption as text (audit 2026-12-08: a file once never
  verified). Nothing is fetched from the bucket or the web.
- Output safety: every C0 and C1 control character, every bidi control (U+061C, U+200E, U+200F,
  U+202A to U+202E, U+2066 to U+2069) and U+FEFF prints as `\u{XXXX}`. The command writes no
  file.
- For each reported account: handle, member number, age, who invited it, reports naming it in
  the last 90 days (count and outcomes), and whether it is banned.

It cannot show: any message nobody reported, or anything of a conversation beyond the items.
A reported message that was later unsent, or whose sender deleted the account, is still in
the report and is shown.

Verification needs the sender's device-list history. Operations 5.4 keeps it while any report
names the sender's account in `reported_account_ids`, so the items of a reported account
verify for as long as the report is kept, provided the history still existed when the report
arrived. A report that arrives after its sender's history is already gone (the sender deleted
the account more than 90 days earlier) prints "Could not be verified" for those items and
cannot support a ban. A `context` item from another account that
deleted itself more than 90 days ago may print as "Could not be verified" (accepted: context
never supports a ban).

## 7. Sanctions

### 7.1 The ban

Phase 1 has one sanction: the account ban. It is permanent until lifted (7.6).

`plain-server ban` requires a rule number and either:

- `--report <id>`: the account is one of that report's `reported_account_ids`, and the report
  holds at least one `chosen` item that verifies (6.3) and whose `sender_account` is that
  account. Otherwise the command refuses and changes nothing; or
- `--reason account|comments`: no report. For what the owner sees first-hand (ban evasion, an
  impersonating handle: `account`; comments the owner read: `comments`). A code, never text: it
  is the decision's basis, as the notice says it, and `ops_log` keeps no words (2026-12-11). A
  note of the owner's own stays on the owner's machine.

The account may already be deleted (7.5): then the command needs `--report` and the account
id, and one of three things is true. A pending case exists: the ban proceeds with its tags. No
pending case, but a `banned/` object and tombstones for that id exist: the command answers
"already banned" and changes nothing (a rerun after a lost result). Neither: the command
refuses; nothing is left to ban.

The ban is one transaction, in this order:

1. Lock the `accounts` rows of the banned account and of its inviter in ascending id order
   (auth §6.6, item 3), then the banned account's `pending_cases` row if it has one, then its
   `account_guard` row, all `FOR UPDATE` (wire lock 1 last). For an account that is already
   deleted there is no account row, no guard row and no known inviter: only the pending case
   is locked, and steps below that need the account row are skipped.
2. Under those locks, compute the tombstone tags (auth §6.3) for every Apple identity and
   passkey of the account, or take them from its pending case (7.5). No identity can be linked
   between this step and the commit: linking takes the same account lock.
3. Write the deletion-list object `banned/<account_id>.json` (operations 6) with a 3-second
   timeout and check the bucket's answer. Without a 2xx answer, roll back and report the
   failure; the write may still have landed, so the command tells the owner to run `status`.
   This is the one network call made under a lock; it is an owner command, not a request path.
4. Set `banned_at` and `ban_rule` and increment `auth_version` (auth §5.5: a ban voids pending
   re-authentications and links); insert the tombstone rows; set `invite_hold` on the banned
   account and on its inviter; delete the banned account's `push_jobs`; delete its pending case
   if any; append `sanctions(account_id, kind = ban, rule, report_id, at)`; `NOTIFY` so its open
   streams close (auth §7.3). Commit.

Site Comments adds one step after the locks: the banned account's comment likes are deleted
and each count drops (an unban does not bring them back). Its comments are not touched: every
read hides a banned author's comments, and an unban shows them again. Each root's `reply_count`
drops by the account's visible replies and an unban raises it again, so the count is always
the number of replies a reader can open.

If the commit fails after step 3, the command says so and the owner runs it again; it is
idempotent. The object of step 3 is the decision: `plain-server status` lists any `banned/`
object whose account is not banned, and a restore makes the database match the objects
(operations 7.4).

### 7.2 What a ban enforces

- Auth §7.3 restricts every session of the account: only `GET /v1/account`, `GET
  /v1/account/status`, re-authentication, Delete Account and Sign Out answer; everything else
  is `403 account_banned`. Sign-in still works, restricted.
- Every limited action reads `banned_at` after it takes the actor's `account_guard` lock. The
  ban holds that lock, so a send either commits before the ban or is refused. Messages
  committed before the ban are delivered.
- No notification job is inserted for a device of a banned account, and a push worker drops a
  claimed job when its device's account is banned at claim time. Accepted: a push already
  handed to APNs cannot be recalled.
- The account stays in its conversations' member lists, as a deleted account does (protocol
  §10): others' sends to it queue and expire unread. An admin may remove it.
- If the account is deleted while banned, its handle is held for good (auth §8). A ban made
  after the deletion does not change the 30-day hold auth already gave that handle (accepted
  limit).

### 7.3 Reporter protection

The reported account is never told who reported, nor that a report exists. The ban notice
names the rule, not the report. In a three-person group the reporter is easy to guess
(accepted limit).

### 7.4 The ban notice and the away switch

- `GET /v1/account/status` answers `{"state": "active"}` or `{"state": "banned", "rule": n,
  "since": <ms>}`. The active answer also carries Plain Team's `team_assist` (and
  `team_ai_provider` while it is `on`; `messages-api.md` §3B). Any session of the account may call it. On `403 account_banned` from any
  call, and at each open of Messages, the app calls it and, when banned, shows only: "Your
  account was ended for breaking rule n.", the rule's title from section 3, the support
  address, Sign Out and Delete Account. There is no other notice in phase 1. The notice is the
  Passport (what the Messages chip opens for an account without a usable session); Sign Out and
  Delete Account there work as on the signed-in Passport, Delete behind its fresh sign-in. The
  support address is `/support` on the web host of the build's own server: Plain Dev's is
  `dev.plainbrowser.com`, TestFlight's `plainbrowser.com` (review M16, 2026-12-05).
- **Away switch.** `plain-server away <time>` sets `settings.away_until`; `away off` clears
  it. While `now < away_until`, invite redemption answers `invite_required` (auth §6.3). It
  changes nothing else. The setting row is auth's lock 2 (§6.6): the command takes it `FOR
  UPDATE`.

### 7.5 Ban evasion

- **Tombstones.** Rows `tombstones(tag, account_id, created_at)`, keyed by `(tag, account_id)`,
  tags as auth §6.3 (HMAC-SHA256 with `TOMBSTONE_KEY`). Auth refuses a sign-up or a link whose
  tag matches any row (`account_banned`). Each ban owns its own rows: two banned accounts can
  hold one tag (two email aliases with one canonical form, auth §4A), each in a row of its own,
  so lifting one ban leaves the other's block (migration 0044; before it the tag alone was the
  key and an unban could take another ban's tag; `reconcile_bans` writes such a lost row of a live ban again,
  operations 5.4). They outlive Delete Account and are deleted
  only by `unban` (that account's rows) and a restore (7.4).
- **Pending case.** When an account that is named in `reported_account_ids` of an `open`
  report deletes itself, auth §8 step 1 writes `pending_cases(account_id, tags, handle)` in the
  deletion transaction: the tags of every identity and passkey. (No incident id is stored; the reports are found by the account id.) `ban
  <account_id> --report <id>` turns it into tombstones (7.1). A pending case has no expiry of
  its own. Only two things remove it: a ban (7.1), and the daily retention job, which takes
  the row `FOR UPDATE`, re-counts the `open` reports naming its account under that lock, and
  deletes it only if there are none. A new report locks the row `FOR SHARE` first (5.2), so a
  report either commits before the job's count or finds the case already gone.
- **Inviter hold.** A ban sets `invite_hold` on the banned account's inviter: it cannot mint,
  and its unused codes do not redeem (auth §6.3 rechecks at commit), until `plain-server invite
  release <@handle>`. A ban made after the account was deleted sets no inviter hold: the
  inviter went with the account row (accepted; the owner may hold an inviter by hand with
  `plain-server invite hold <@handle>`).

Accepted limits, stated plainly:

- The Apple subject is the only tag tied to a person. A banned person can register a new
  passkey or use another Apple Account (auth §6.3). The real brakes are the invite code, the
  inviter hold and `max_accounts`.
- An account that deletes itself before anyone reports it leaves nothing to ban.
- An open comment report naming the account as the comment's author counts as an open report
  here and in 5.2 step 3: it takes the same locks, writes the pending case, and keeps it
  until the report is closed.
- A person who deletes a reported account and signs up again before the owner decides is not
  stopped by the pending case, which blocks nothing until it becomes a tombstone. The owner
  finds the new account through who invited it and bans it with `--reason`.

### 7.6 Lifting and appeals

Appeals are made in the app (below); the support address takes questions, and each notice names it. The owner answers within 14 days and re-reads the
report once if it still exists (section 9); otherwise decides on `ops_log` and says so.

**In the app (branch `mod-notices`, 2026-12-09; docs/research/mod-notices-design.md).** Every
hold, automatic hold, removal and ban records a **decision** (`mod_events`, migration `0032`) in
the same transaction as the action; so does every restore and
unban (the decision is reversed). The person sees their decisions in the Passport under Notices
(wire §12b) and appeals each decision once, within 90 days
of first seeing it. The operator works them with `appeals list|show|uphold|reverse`, sees an
account's record with `account history` (and the `Repeat` marker on `reports show`), and every
change names its target with `--account` and `--rev` (docs/moderation-cli.md). Appeals waiting
reach the operator by **email only**: the report alert mail names each new one once, under the
same pace and caps, and the daily digest lists every waiting one, with OVERDUE past 14 days;
by decision id, kind, age and handle, never the appeal's text or who reported. Nothing is pushed
to the operator's phone, and nothing assumes a moderator device. `reports summary --json`
counts them.

**Only a person bans.** The only path to a ban is the `ban` command; the restore step re-applies
bans the operator already made. `ops/invariant_test.go` walks the server's source and fails on
any other caller of `auth.Service.Ban`, `ApplyBanObject`, or SQL that sets `banned_at` or
inserts tombstones or sanctions. The automatic hold of one comment (5.5) is the only automatic
action; repeat counts inform the operator and never act.

**Repeats are safe.** A second `ban` of a banned account changes nothing (a missing `banned/`
object is written again; another rule is refused until an unban); `unban` of an account that is
not banned changes nothing; `comments remove` refuses a removed or deleted comment. None records
a second decision or tells the person twice.

**Telling the person**: a push "An update about your account" for a
ban, an unban, an appeal's answer, and the reversal of a removal they were shown (at most 2 a
day); an email, only to an email sign-in address, for a ban, an unban and a ban appeal's answer,
text only, with no link that signs in. Both wait 10 minutes in `mod_outbox`, so `--mistake` on
`comments restore` or `unban` retracts a decision nobody was told of.

`plain-server unban <account_id>` is one transaction with 7.1's locks: delete
`banned/<account_id>.json` (3-second timeout; on failure roll back), then clear `banned_at`,
delete the account's tombstones (its own rows; another ban's row of the same tag stays), append `sanctions(kind = unban)`, commit. The inviter's hold
is not cleared by it. It works for a deleted account too (only tombstones exist). If the
commit fails after the object is gone, the owner runs the command again; `status` lists every
banned account and every tombstone whose account id has no `banned/` object.

## 8. The private-alpha invite gate

**Off (owner, 2026-12-05).** Anyone can sign up: migration `0012` sets `invite_gate = off` in
every environment, and the app has no invite step or code minting; Invite a Friend shares the
`/get` link. The rules below apply only if the owner turns the gate back on. `max_accounts`
still caps accounts, and the away switch (7.4) is dormant while the gate is off.

Plan: creating an account needs an invite code from an existing member; the owner seeds the
first. Auth §6.3 and §6.6 own redemption, reservations, locks and the attempt counters; these
are the numbers and the policy they use.

| Rule | Value |
|---|---|
| Code | 12 characters, Crockford base32, from 60 random bits, stored as a hash |
| Use | Single use, expires 7 days after minting |
| Who mints | A member whose account is at least 7 days old: at most 3 unused, unexpired codes at a time and 3 minted in any 7 days; over either, `409 invite_limit`. Newer members: none. Accounts in `moderators`: no limit. `plain-server invite mint` mints codes with no inviter, for the first account and for seeding |
| Refused to mint or redeem | An inviter with `invite_hold`, a banned inviter |
| Attempt limit | 5 failed codes an hour per Apple subject in sign-up, 20 an hour per source address; after 500 failures in a UTC day every redeem attempt is delayed 2 seconds until that day ends. The wire's invite preview counts as an attempt (wire §11) |
| Linkage | Each account records its inviter (`invited_by`) |
| Cap | `max_accounts`, default 200 (production 5,000 from 2026-12-09). Auth's one-row counter enforces it under lock |
| Away | 7.4 |
| Lifting | Lifted 2026-12-05 by the owner (migration `0012`, every environment). Turning it back on: `UPDATE settings SET invite_gate = true` |

## 9. Retention

| Data | Kept | Then |
|---|---|---|
| A report with its items and note | 90 days from receipt, open or closed (plan) | Deleted by the daily `expire_reports` job. This is the one place the server keeps message text |
| A comment report, with its copy of the comment's text, author and host | 90 days from receipt, open or closed; the same hold rule | Same job. The copy outlives the comment |
| A report on hold | Until `reports hold <id> off`, then 7 more days or its 90 days, whichever ends later | Same job |
| `sanctions` rows | While the ban stands; 12 months after an unban | Same job |
| Tombstones | While the ban stands | `unban` |
| Pending cases | While an `open` report names the account (7.5) | A ban; same job |
| `ops_log` | 12 months | Same job |
| A report a decision rests on (`report_holds`) | Past its 90 days while the decision can be appealed or an appeal waits, at most 180 days after the decision | `expire_mod_events`, then `expire_reports` |
| Decisions and appeals (`mod_events`, `mod_appeals`) | While a hold or ban stands, an appeal waits, or the window is open; then 90 days after the last change, or a year when no app showed that change; a silent or retracted one 90 days | `expire_mod_events` (daily); all of an account's at Delete Account |
| Pending notices (`mod_outbox`) | 7 days after sent, failed or cancelled | `expire_mod_events` |
| `banned/` deletion-list objects | While the ban stands | `unban` |
| Database history | About 4 weeks of point-in-time history may still hold a deleted report; the privacy text says so (plan section 9) | Rolls off |

**Hold.** `reports hold <id> on --reason <text>` sets a flag the retention job skips. It exists
for apparent child abuse material and for whatever the lawyer's read names. `reports list`
shows every held report, open or closed, so a hold is seen daily.

**Alpha procedure for apparent child abuse material.** It exists before the alpha accepts any
report. (1) Do not copy the report's text out of the terminal, and do not fetch any attachment.
(2) `reports hold <id> on`. (3) `ban` the account with rule 1. (4) The same day, the escalation
contact files a report with NCMEC's CyberTipline, the US channel for online services that learn of
apparent child sexual abuse material. During the alpha the escalation contact is the owner
(owner decision, 2026-12-04). (5) Leave the report on hold until a lawyer says to release it. The lawyer's
read replaces this procedure before the first public build (section 14).

## 10. Response time

| Event | Target |
|---|---|
| Receipt to the reporter | At once (`202`) |
| Every report | The owner reads it and closes it, with or without a ban, within 24 hours of receipt (plan) |
| Appeals | 14 days |

One person keeps this: the push, the email alert and digest when an address is set (6.1a), and
`reports summary` once a day. While the owner cannot do
that, the owner sets the away switch first (no new accounts) and tells the alpha group;
reports then wait for the owner's return, and the 24 hours run from it. That is the honest
alpha commitment. A second person and a faster class for severe reports are conditions of the
first public build (section 14).

## 11. App Store guideline 1.2

| Requirement | How Plain meets it | Phase |
|---|---|---|
| A method for filtering objectionable material | Requests (one message until accepted; a link card in it may carry its picture, owner 2026-12-07), the limits of section 4, and from phase 2 Apple's Sensitive Content Analysis for images. Plain does not scan encrypted content; the review notes say so | 1 (requests, limits), 2 (images) |
| A way to report offensive content with a timely response | In-app Report (section 5); 24 hours (section 10); a push, an optional email alert and digest (6.1a); several reports hold a comment until a person looks (5.5) | 1 |
| The ability to block abusive users | Block (4.3) | 1 |
| Published contact information | The support address on `plainbrowser.com/support` (also the App Store Connect support URL), shown on the ban notice | 1 |
| Terms that do not tolerate objectionable content | Section 3, linked from the Passport screen | 1 |
| No anonymous or random chat (1.1.6) | Accounts are signed in; no directory, no matching | 1 |
| Demo account for review; age rating | Section 14 | Before review |

## 12. Failure handling

| Failure | Behavior |
|---|---|
| The report endpoint is unreachable | The app keeps the report with its `report_id` and retries at the next launch and each time the event stream connects again; it shows "Report will send when you're online". The reporter can still block |
| A report is sent twice | 5.2 step 3: one report, counted once |
| The owner push fails or is capped | The daily `reports list` (6.1) |
| An item does not verify | Printed as "Could not be verified"; it cannot support a ban (7.1) |
| A reported account was deleted | The report stays its 90 days; the pending case keeps a ban possible (7.5) |
| The reporter's account was deleted | The report stays; the reporter prints as "deleted account" |
| The deletion-list bucket is down or does not answer | `ban` and `unban` roll back the database. The object may or may not have changed; the owner runs `status` and reruns the command |
| The ban's commit fails after the object was written | 7.1: rerun; `status` shows the mismatch |
| A database restore | Operations 7.4: the set of banned accounts and tombstones is made equal to the `banned/` objects; reports, holds, closes and `ops_log` rows made after the restore point are lost (section 15) |

## 13. Limits

| Quantity | Value |
|---|---|
| Rate limits | 4.1 |
| Report | 1 to 10 chosen, at most 50 items, 64 KiB an item, 2 MiB a request, 1 to 5 reported accounts, note 280 scalars |
| Report storage, estimate | 10 a day × 2 MiB × `max_accounts` 5,000 = 100 GiB a day (4 GiB at the old 200), more if accounts are deleted and replaced the same day. The database disk check (operations 9.2) fires long before the volume fills, and the owner bans the flooding accounts |
| Owner push | 1 per 10 minutes; 1 "Report waiting" per report at 20 hours |
| Retention | Section 9 |
| Invites | Section 8 |

## 14. Before the first public build

None of this is built in phase 1. Each item is a condition for lifting the invite gate (plan
phase 2), next to the plan's own gates (the external crypto review and the lawyer's read).
Each gets its own spec text and Codex review then.

| Item | Why it can wait for the alpha |
|---|---|
| The review page at `/ops/` (auth §5.6), with its database roles, headers and audit | The owner has shell access anyway; a page is a new attack surface |
| The ladder: warning, 7-day send ban (`send_banned`), notices to the sanctioned account, a status the reporter can see | Among invited friends the owner warns in person; the ban covers the rest |
| A severe class with a target in hours, covered hours, and a second moderator | One person cannot promise hours; the alpha promise is 24 hours |
| Viewing reported images and video: evidence copies that outlive the attachment's 30 days, a safe viewer | Phase 1 sends no photos or videos; only card images exist |
| Sensitive Content Analysis on the device | Comes with photos, phase 2 |
| Automatic protection: holds on accounts reported by several people, flood triage, per-reporter quality | The account cap and the inviter chain bound abuse in the alpha |
| Forced rename | The owner bans an impersonating handle with `--reason`. Profile reports from People Nearby and group-name and group-photo reports exist since report-gaps (2026-12-20); a profile is the reporter's word and supports no ban |
| Stopping a replacement account made during a pending case | By hand through the inviter (7.5) |
| The final child-safety procedure, NCMEC reporting, DSA contact point, UK risk assessment | The lawyer's read (plan section 10); the alpha procedure of section 9 holds until then |
| The demo account for App Review, the age-rating answers | Needed only for review |
| Reports and review decisions surviving a database restore | Section 15 |

## 15. Accepted limits

- **No image review in phase 1.** A report about a card image is decided on the text around it
  and the reporter's note. A ban still needs a verified item from the account (7.1).
- **Fixed windows** let up to twice a limit pass across a window boundary (4.2).
- **A restore loses** reports filed, reports closed, holds, inviter holds and releases,
  pending cases and `ops_log` rows made after the restore point. Bans and unbans are not lost:
  the restore makes the banned set equal to the `banned/` objects (operations 7.4). After a
  restore the owner reads the old database, if it still runs, with `plain-server reports list
  --database <url>` and re-enters what matters; a hold released after the restore point is on
  again, and `reports list` shows it.
- **A handle** of an account banned only after it was deleted is held 30 days, not for good
  (7.2).
- **A revoked device's key.** Someone holding the private key of a device that was later
  revoked can forge items "from" it, because verification accepts any device key in the
  account's list history. It needs that key; not defended further.
- **The reporter chooses the evidence** and may leave out what helps the reported person. The
  command says so on every report.
- **Ban evasion**: 7.5, including no inviter hold for a ban after deletion.
- **Context items** of a long-deleted third account may stop verifying (6.3).
- **One person**: section 10. No one covers the owner's nights or absences in the alpha.
- **A push already sent** to a just-banned account's device cannot be recalled (7.2).

## 16. Tests

Go tests with the fake clock and a local Postgres; two-worker tests for every race named.

- **Limits**: one table-driven test per row of 4.1: just under, at, over, the window rollover,
  the 7-day boundary exactly, `retry_after_s`. Forty parallel sends against an empty minute
  counter: exactly 30 are accepted. A rolled-back send counts nothing. The boundary burst passes 60 and
  no more.
- **Reports**: valid; bad manifest signature; a signature by another device of the same
  account; 51 items; 11 chosen; 0 chosen; 6 reported accounts; the reporter among them; a note
  that does not match `note_hash`; category 0 and 6; the same `report_id` twice (one row, one
  count) and with another hash (`409`); two concurrent posts of one `report_id`; the 11th of
  the day.
- **Profile and group lines (report-gaps)**: a profile with no item is received, pushed to the
  owner and shown with the handle checked; a changed profile is `bad_signature`; a profile with two
  accounts, a handle out of shape, or no profile and no item is `malformed`; a profile supports no
  ban. A `group_meta` name and photo verify and print; one whose `commit` is not its own
  `membership_hash`, a repeat (`of`), an ask, or one in a `message` header does not; a name alone
  supports a ban. The manifest's vector is shared with the app.
- **Show**: an item that verifies; a changed body; a signature by a device not in the sender's
  history; an item sealed to another account; an item of another conversation; control and
  bidi characters printed escaped; a card and an attachment print as section 6.3 says and no
  network call is made.
- **Ban**: `--report` with a verified chosen item; with only a context item by the account
  (refused); with no verified item (refused); `--reason`; the bucket failing at step 3 (nothing
  changes); the commit failing after step 3, then a rerun; a link of a second Apple identity
  racing the ban (its tag is in the tombstones, or the link is refused as banned); a send racing the ban, both
  commit orders; no push job for a banned device; the inviter cannot mint and its codes do not
  redeem; a banned account's sign-up tag is refused (auth I2); a deleted account with a pending
  case; `unban` then sign-up works.
- **Pending case**: written at Delete Account with an open report; a report racing the
  deletion, both commit orders; deleted by the job after the last open report closes with
  `no_action`; a new report racing that job, both orders (the case survives, or the report
  finds none); kept while a held open report is 100 days old; a ban of the deleted account
  sets no inviter hold; `unban` of a deleted account removes its tombstones; `status` lists a
  tombstone without an object.
- **List**: a closed report on hold is listed; a closed report without hold is not.
- **Owner push**: one per 10 minutes under a burst; "Report waiting" at 20 hours, once; none
  after close.
- **Retention**: day 90 exactly; a hold skips; release keeps 7 more days.
- **Invite numbers**: with auth's tests I1 and I3.

## Text the plan and the privacy text must gain

- Reports reach the owner by a push, and are read on the server; no email.
- A ban record (tombstone tags, rule, date) outlives Delete Account; so does a pending case
  while its reports last.
- Reports are text only in the alpha.

## Open questions for the owner

1. **The escalation contact for child-safety reports** (section 9). **Answered (owner,
   2026-12-04):** the owner, for the alpha. A lawyer is named before the first public build.
2. **A second moderator before the first public build** (section 14). Nothing in the alpha
   needs this.

## Review history

Draft 2 (this text):

- Whole-set reconciliation, 2026-12-04 (reconcile lane): the six specs were made consistent, then reviewed together by Codex in four rounds (23, 19, 10 and 6 blocking findings; the limit was four rounds). Every finding was fixed, by narrowing where possible. Round 5 reviewed round 4's fixes and found 5 more blocking findings, fixed the same day; round 6, the last, found 2 (edits and reactions applied only from the queue, in `seq` order, storage S6.15 and S6.18; a deleted account's last list stays readable for bootstrap, protocol §10, wire §4). Round 7 reviewed those and found 4 more (own self copies pass the body and membership checks before they apply; nothing at or below `cleared_seq` returns; bundles check a prekey's upper time bound themselves; conversation history is kept while any past member's account exists), fixed the same day. Round 8, the last, found 2 (an own edit or reaction applies from its self copy once, only while its outbox item exists; a handoff import discards a record whose message was deleted after its self copy came; storage S6.18, S6.21). **Those two fixes were not reviewed again.** Here: a limit on `control` and `self` bundles (4.1); reports of edited messages carry the edit envelopes (5.1, 6.3); the "Report waiting" push has a job (6.1). The round-3 fixes of this spec's own review were covered by these rounds.

- 2026-12-04, round 3 (Codex, 3 blocking, 2 polish; the last round allowed). All three were
  narrowings and are fixed in text, **not re-reviewed**: a ban of a deleted account needs its
  pending case, answers "already banned" on a rerun, and refuses otherwise (7.1); the
  verification promise holds only if the sender's list history still existed when the report
  arrived (6.3); the owner push carries the ordinary unread badge (6.1). Polish: an unanswered
  bucket call; the storage figure is an estimate. Nothing is left open in this spec beyond
  section 15 and the two owner questions.
- 2026-12-04, round 2 (Codex, 5 blocking, 1 polish). Fixed: a ban increments `auth_version`;
  reports and the removal of a pending case are ordered by a lock on the pending-case row, and
  only the daily job or a ban removes one; no inviter hold for a ban after deletion (stated,
  with a manual `invite hold`); verification promised for reported accounts only, context may
  stop verifying; `status` lists tombstones without an object, and `unban` works for deleted
  accounts. Polish: `--database` runs write no `ops_log`.
- 2026-12-04, round 1 (Codex, 7 blocking, 3 polish). Fixed, mostly by narrowing: a restore
  now makes the banned set equal to the `banned/` objects, so an unban is not lost; the ban is
  one transaction that computes tags under the account lock and writes its object before the
  commit; a report takes share locks on the accounts it names, so it is ordered against their
  deletion; a pending case lives exactly while an open report names its account (no expiry of
  its own); `reports list` shows open or held reports; list history is kept while a report
  names the account; the handle promise for an account banned after deletion is narrowed to
  auth's 30 days. Polish: note normalization defined, "deleted messages" wording, the
  parallel-send test.

Draft 1, by the previous author of this lane, did not converge: three Codex rounds on
2026-12-04 found 14, 13 and 12 blocking findings. Each round's fixes added mechanism (a review
page with three database roles, incidents with revisions, a hold state machine, evidence
copies, covered hours, flood triage), and each addition drew new findings. Draft 2 removes
those from phase 1 (section 14) instead of fixing them.
