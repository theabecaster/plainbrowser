# Messages: moderation

Status: spec, draft 1 (2026-12-04). Plan section 13, item 5. Owner of the rules: the lead.
One person runs moderation. Every rule below is sized for that.

## 1. Purpose

Turn the plan's safety section (`docs/research/messages.md` section 10) into exact rules:
what users may not do, the server limits, the report path and its flood limits, sanctions,
the review page, response times, retention, the private-alpha invite gate, and what App Store
guideline 1.2 needs.

Principles, all from the plan:

- Messages are end-to-end encrypted. Plain does not scan messages, on the server or the phone.
- Moderation is report-based. Plain sees a message only when a member reports it, and only the
  messages the reporter chose to send (plan section 9).
- Controls, in order of weight: requests, limits, block, report, sanctions.

## 2. Depends on

Assumptions other lanes must honor. The lead reconciles.

| Lane | Assumption |
|---|---|
| Protocol | A report item is the original sealed envelope as the reporter's device received it, its sender signature material, and a per-message opening secret (the HPKE-derived AEAD key and nonce for that one envelope). With them the server can decrypt that one message and verify the sender's device signature against the sender's device list. It reveals nothing else. The reporter's device also signs a report manifest (section 5.1). This is a hard requirement: without it Plain can only warn and hold (section 6.3), never ban. The server keeps every device-list version and membership record for 60 days after it is superseded, so evidence up to 37 days old (the timestamp rule) still verifies. |
| Wire (`messages-api.md`) | Error codes `rate_limited` (429, with `retry_after_s`), `send_banned` (403, with `until`), `account_banned` (403), `invite_required` (403), `invite_invalid` (403). A report endpoint and a `GET /account/status` endpoint that returns pending notices (section 7.4). A report status per reporter: `received`, `actioned`, `closed`. |
| Auth | The review page is reached with a passkey sign-in of an account that holds the `moderator` role, on origin `https://api.plainbrowser.com`, with a session cookie that is valid for the review page only (not for the app API). Account creation and sign-in limits belong to the auth spec. The server stores an HMAC of the Apple subject and the passkey credential ids, so a permanent ban survives Delete Account (section 7.5). |
| Operations (`messages-operations.md`) | Report retention job, the deletion ledger entry kinds `sanction` and `block`, and owner alerts through the owner push channel. |

### Deviations from the plan

The lead reconciles the plan with these. Each has a reason.

| Plan says | This spec | Reason |
|---|---|---|
| Phase 1: the owner gets each report by email | The owner gets a push, and the evidence is on a review page | Email needs a mail provider, DNS and a secret, and would carry message text outside Plain. The page reads from the server only. The server already speaks APNs |
| Review page in phase 2 | A minimal review page in phase 1 (queue, report, actions, invites). Phase 2 adds nothing to it except more history | By hand needs somewhere to read verified evidence; email cannot show verification |
| At most 10 reports a day | 10 a day, plus a separate allowance for severe categories (section 5.2) | Reporting must always work for severe harm |
| Response within 24 hours | 24 hours for all reports; 4 hours for severe ones during the owner's covered hours | Severe reports cannot wait a day |

## 3. What is not allowed

This section is the text policy in the words users read. It is published at
`plainbrowser.com/terms` and linked from the Passport screen. Each rule has a number that
review actions cite. Plain does not read your messages. It acts on reports.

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
> **What happens:** Plain looks at reported messages and may warn, stop sending for 7 days, or end the account. Plain does not tolerate this content.
> **Contact and appeals:** the address on `plainbrowser.com/support`.

Rules 1, 2 and 4 (intimate images) are severe (section 7.2).

Report categories in the app map to rules. The reporter picks one:

| Category shown | Rules | Response class | Severe for the ladder (7.1) |
|---|---|---|---|
| Child safety | 1 | S1 | Yes |
| Threats or self-harm | 2 | S1 | Credible threats of violence only; the reviewer decides |
| Harassment | 3 | S2 | No |
| Private images or information | 4 | S1 for intimate images, S2 otherwise (the reviewer sets) | Intimate images only |
| Unwanted sexual content | 5 | S2 | No |
| Spam or scam | 6 | S2 | No |
| Something else | 7, 8, 9 | S2 | No |

The reporter's choice sets the first response class; the reviewer may change it. Choosing S1
falsely repeatedly counts toward the reporter's warning (5.2). An optional note, at most 280
characters, goes with the report. The severe column is the one decision table for "severe"; the
ladder in section 7 uses it and nothing else.

## 4. Limits on the server

All limits are enforced on the server, in the transaction that performs the action. Counters
live in Postgres in time buckets (`rate_buckets(account, kind, bucket_start, n)`). Windows are
sums of buckets and are therefore approximate by one bucket, which this spec states instead of
hiding:

- "A minute" is the sum of the last 6 ten-second buckets: a window of 50 to 60 seconds.
- "A day" is the sum of the current hour and the previous 23 hourly buckets: a window of 23 to
  24 hours.

Buckets older than 48 hours are deleted by a job. Counters are advisory: losing them in a
restore is accepted.

"New" means the account is under 7 days old. Over a limit the server answers `429
rate_limited` with `retry_after_s`, performs nothing, and queues nothing.

| Limit | New account | Older account | Notes |
|---|---|---|---|
| Messages a minute, per account | 30 | 30 | Plan |
| Requests a day (first message to someone who has not accepted you; one message, text only) | 20 | 50 | Plan gives 20 for new. Counted per distinct new recipient |
| Groups created a day | 3 | 10 | |
| Members added to groups a day | 30 | 100 | Adds of someone who has not accepted you become requests (plan) |
| Members in a group | 32 | 32 | Plan; enforced under a lock (4.1) |
| Reports a day | 10 | 10 | Plan. Severe categories have their own allowance (5.2) |
| Exact handle lookups an hour | 30 | 120 | Anti-enumeration; no partial matches exist |
| Invite codes (private alpha) | none | 3 active, 3 new a week | Section 8 |

There is no cap on blocks. Blocking is a safety action and stays available.

### 4.1 Enforcement is serialized

Each check and the action it guards run in one transaction under these locks, so a concurrent
sanction, block or group change either commits before the action (the action stands) or after
it (the action was valid when it ran). Nothing in between.

| Guarded action | Lock taken by the action | Lock taken by the competing change |
|---|---|---|
| Send, request, group create, group add | `FOR SHARE` on the sender's `accounts` row; reads blocks, send ban and holds under it | A sanction takes `FOR UPDATE` on the account row |
| Send to a recipient | `FOR SHARE` on the `block_pairs` row for the pair (a row exists for every pair that ever interacted) | A block or unblock takes `FOR UPDATE` on that row |
| Group add, group size | `FOR UPDATE` on the `conversations` row, then counts members | Another add, a leave, or a removal takes the same lock |

After a sanction or block commits, queued rows from the sanctioned sender to affected
recipients and their pending notification jobs are deleted in that same transaction, and every
notification job re-checks before it sends (operations spec 4.6). The server MUST check the
limits and the locks before it takes a conversation `seq`, so a refused send leaves no trace.

Failure handling: a limit never silently drops. The sender's app shows "Not Delivered" or the
"Try again later" text of the UX plan, and the outbox honors `retry_after_s`. Time comes from
one injected clock.

Tests: a table-driven Go test per row (just under, at, over, bucket rollover, the 7-day
boundary exactly), with the fake clock. Two-worker tests: send racing a ban, send racing a
block, 33 concurrent adds to a 31-member group (exactly one succeeds), invite cap racing.

## 5. Reports and the flood limits

### 5.1 What a report contains

Sent by the reporter's device after the reporter sees the preview (UX plan: "These messages are
sent to Plain.").

The device signs a **manifest** with its device key: `report_id` (UUIDv7, chosen by the
device), the reporter's account and device ids, `conversation_id`, `category`, a SHA-256 of
the note, the list of item hashes, the reported account ids, and the time. The server verifies
it against the reporter's device list.

| Field | Rule |
|---|---|
| `report_id` | UUIDv7, unique per reporter. A repeat with the same payload hash returns the first answer and consumes no quota. A repeat with a different hash: `409 report_conflict` |
| `conversation_id` | The reporter MUST have been a recipient: the item's signed context names the reporter's own device, so a report cannot include a conversation the reporter did not receive |
| `category` | One of the categories in section 3 |
| `note` | 0 to 280 characters, control and bidi override characters stripped |
| `reported_account_ids` | 1 to 5 accounts, each the sender of at least one item |
| `chosen` | 1 to 10 messages the reporter selected |
| `context` | Up to 20 messages around each chosen one, at most 50 items in all (chosen plus context) |
| items | Each: envelope bytes, sender signature material, opening secret (section 2). At most 64 KB each, 1 MB per report. Each item has an immutable `item_id` (its SHA-256) |
| attachments | At most 4 attachment ids with their keys and SHA-256, only ones named in a Verified item, at most 100 MB in all by the attachment rows' sizes |

**Profile reports.** A report may name an account, or a group, with no message items. The
device sends the handle (and, for a group, the signed group-info control envelope as an item).
It is rule 8 or rule 3 only, at most 3 a day, and the page shows the handle as the server holds
it. The owner can act on the handle or the group name; with no items, only a warning or a
dismissal is offered.

### 5.2 Flood limits

| Rule | Value |
|---|---|
| Reports a day | 10, from the plan |
| Severe-category reports a day | A separate allowance of 30; they never use up the 10 |
| Per reporter, per reported account | One open report. A second report on the same account while the first is open appends its items to the first (up to 100 items in all) and counts as one of the day's reports |
| Size | Section 5.1 |
| A reporter with 5 or more dismissals marked `malicious` in 30 days | Their reports still arrive, sort below others, and the reporter gets a warning notice (7.4). Reporting is never switched off |
| Repeated false S1 | Counted as `malicious` |

Over the daily cap the server answers `429 rate_limited` and the app says "You can send more
reports tomorrow. You can still block." Severe categories rarely hit the cap by design.

### 5.3 What a report does at once

1. The server verifies the manifest, stores the report and its evidence, and answers
   `received` to the reporter. No notice goes to the reported account.
2. The server copies the evidence attachments to a `reports/` prefix of the attachments bucket
   (encrypted, as stored), so expiry or Unsend cannot remove them before review. Each copy has
   a `report_objects` row, and expires with the report (section 9). A copy that fails because the
   source is gone shows "Attachment no longer available".
3. The owner is alerted (6.5).
4. **Protective hold.** If 3 or more distinct reporters each report the same account within
   24 hours, each from an account over 7 days old, each with at least one Verified item sent by
   that account, the server holds that account's requests and stranger group adds (existing
   conversations are untouched) until the owner reviews, or 72 hours pass. Release: any dismissal
   of those reports ends the hold. Cooldown: after a hold ends, the same account cannot be held
   again for 14 days. The hold judges no content and cannot ban. Because it needs verified items
   and old reporters, colluding fresh accounts cannot silence someone.

## 6. The review page

### 6.1 Access and safety

- Served by the Go binary at `https://api.plainbrowser.com/ops/`. Server-rendered HTML, no
  third-party assets, no framework, a few lines of script at most.
- Access needs a passkey sign-in of an account with the `moderator` role (a row in
  `moderators(account_id, since)`). The owner grants it with a one-off server command, never
  through an API. The cookie is `Secure`, `HttpOnly`, `SameSite=Strict`, path `/ops/`, 12-hour
  absolute life.
- Headers: `Cache-Control: no-store`, `Content-Security-Policy: default-src 'none'; style-src
  'self'; img-src 'self' blob:; form-action 'self'`, `X-Frame-Options: DENY`,
  `Referrer-Policy: no-referrer`. Every state-changing form carries a per-session CSRF token.
- Every view of a report and every action writes an audit row (moderator, time, report id,
  action), kept 12 months.

### 6.1.1 Database roles

Three Postgres roles, three connection pools, so a bug in one cannot reach the others.

| Role | Used for | Privileges |
|---|---|---|
| `ops_auth` | Sign-in of the moderator and the review cookie | `SELECT` on `moderators`, `passkeys`; `INSERT` and `DELETE` on `ops_sessions`. Nothing else |
| `ops_read` | Every page view | `SELECT` only, on this list: `reports`, `report_items`, `report_objects`, `report_actions`, `incidents`, `accounts` (columns `id, handle, member_no, created_at, inviter_id, send_ban_until, banned_at, held_until`), `v_block_counts`, `v_request_stats`, `sanctions`, `account_notices`, `invites` (without code hashes), `member_history`, `mod_audit`, `job_runs`, `alerts` |
| `ops_cmd` | The actions of 6.4 | `EXECUTE` on the action functions only; each function checks the moderator and writes the audit row. No table privileges |

Test: connect as each role and assert that (a) the listed statements succeed, (b) `SELECT`
from the delivery queue, envelopes, `sessions`, `push_tokens`, `push_jobs`, `read_positions`
fails with permission denied, (c) `ops_read` cannot write, (d) `ops_cmd` cannot read tables.

### 6.2 What it shows

Only what the reporter's device sent, plus facts the server already holds.

| View | Content | Source |
|---|---|---|
| Queue | Open incidents, severe class first, then oldest first. Each row: class, category, age and time left to the target (section 10), reporter handle, reported handle, conversation type and size | `reports` |
| Report | The chosen messages (highlighted) and the context (dimmed), in sender-claimed time order, each with sender handle and member number, the sender-claimed time and a mark ("Verified" or "Not verified" with the reason, 6.3). The note and the category. The line "Selected by the reporter" | Report evidence |
| Cards | The card's text fields only (platform, author, caption, address) as plain text. Never a link or an embed | Report evidence |
| Images and video | The server decrypts the copy under `reports/` with the key from the verified item, checks the SHA-256, and serves it blurred with a click to reveal. At most 4 per report, 100 MB in all, decoded with the ImageIO-equivalent limits of plan section 6 (a pixel cap of 2400 px edge for the page rendition; video as a poster frame plus a download-free player). If the copy is gone: "Attachment no longer available" | `report_objects` |
| Text | Plain text only. Control characters and bidi overrides are shown as visible marks. Links are text, not clickable | |
| Reported account | Handle, member number, age, invited by, earlier upheld incidents and sanctions, distinct reporters in 30 days, distinct blockers in 30 days (a signal only, never an automatic effect), requests sent in 7 days and how many were accepted | `accounts`, views |
| Reporter | Reports filed in 30 days; how many were upheld, dismissed, dismissed as `malicious` | `reports` |
| Accounts | Look up by exact handle: the account panel, sanctions, active invite codes | |
| Invites | Mint, list, revoke | |
| Away switch | 7.4 | |
| Status | Alert state, last run of each job (`messages-operations.md` 8) | |

By design it cannot show: any message nobody reported, any conversation beyond the membership
facts of a report, messages before or after the reported ones, deleted messages. The reporter
chose the evidence and may have left out what helps the reported person; the page says so, and
the reviewer weighs it.

### 6.3 Verification

For each item, in order. Any failure gives "Not verified: <step>".

1. The manifest signature verifies and the item's hash is in it.
2. The envelope's signed context names this `conversation_id`, the reporter's own device as the
   recipient, and a membership version at which both the sender and the reporter were members
   (from `member_history`).
3. The sender account and device are in a device-list version that the server holds and that
   was current when the envelope was made; the sender's signature verifies over the canonical
   bytes.
4. The opening secret decrypts the ciphertext and the AEAD tag authenticates.
5. The item's sender is one of `reported_account_ids` when it is a chosen item.

**Sanction rule.** A warning, send ban or ban against an account needs at least one chosen
item sent by that account that passed all five steps, or two reports from different reporters
each with such an item. Without that the page offers dismissal, a warning on a profile report
(5.1), or a hold. A deleted sender's items read "Not verified: account deleted" (the account's
device lists went with it); moot, since the account is gone.

### 6.4 Actions

A report belongs to an **incident** (reports about the same account and conversation, merged
by the owner or by 5.2). An action applies to one reported account in an incident, in one
transaction that updates every report of the incident, writes the action log and the ledger
entry, and sets reporter statuses.

| Action | Effect | Reporter status |
|---|---|---|
| Dismiss, with a reason: `no_violation`, `insufficient_evidence`, or `malicious` | Closes the account's disposition. Only `malicious` counts toward the reporter's ratio | `closed` |
| Warn | 7.1 step 1 | `actioned` |
| Send ban, 7 days | 7.1 step 2 | `actioned` |
| Ban | 7.1 step 3 | `actioned` |
| Legal hold | Section 9. Needs a reason; second confirmation | unchanged |
| Merge | Joins reports into an incident | unchanged |

A report with several reported accounts is closed when each account has a disposition. If two
moderators race, the first transaction wins; the second sees "Already actioned". Each action
needs a rule number (section 3) and a reason code. Ban and legal hold ask for a second
confirmation.

### 6.5 Alerts to the owner

Through the owner channel of `messages-operations.md` 8.4. The text holds no user content:
"New report" (S2) and "Urgent report" (S1). S1 repeats every 30 minutes during covered hours
until the incident has a disposition (not until it is opened). An S2 report open 20 hours
raises one "Report due in 4 hours" push. The owner channel limits the total (6 a push hour);
beyond that one "N reports waiting" push goes each hour.

## 7. Sanctions

### 7.1 The ladder

| Step | Trigger | Effect | Lasts |
|---|---|---|---|
| 1. Warning | The first upheld incident, or a non-severe violation | A notice on the next Messages open. No restriction | Counts toward the ladder for 180 days |
| 2. Send ban | A second upheld incident within 180 days of a step 1 or 2 | Cannot send, create groups, add members or send requests (`send_banned` with `until`). Can receive, read, report, block, leave groups, delete the account | 7 days |
| 3. Account ban | A third upheld incident within 180 days, or any severe violation (the severe column of the table in section 3) | The account is `banned`: every call except `GET /account/status`, Sign Out and Delete Account answers `account_banned`. Devices are removed from routing, queues dropped, the handle reserved for good, re-sign-up blocked (7.5) | Permanent |

Upheld incidents count, not reports: ten reports merged into one incident are one. The owner may
choose a lower step with a reason. The page never offers a higher step than this table allows,
except step 3 for a severe violation.

### 7.2 Enforcement

- `accounts.send_ban_until` and `accounts.banned_at` are checked under the lock of 4.1.
- Every sanction takes `FOR UPDATE` on the account row, increments `accounts.sanction_version`,
  and writes a `sanction` ledger entry carrying that version (operations 5), so a restore
  cannot lift it and concurrent actions replay in commit order.
- A banned account's sessions are kept, so its devices can read the notice: the app shows the
  notice and the support address and nothing else. Sign Out and Delete Account work.

### 7.3 Reporter protection

The reported account is never told who reported. The notice names the rule, not the report. A
three-person group where the reporter is obvious is an accepted limit.

### 7.4 Notices and the away switch

- Notices (warning, ban, reporter warning) are rows in `account_notices`, returned by
  `GET /account/status`, shown once on the next open, with an Acknowledge. A notice holds a
  rule number, one sentence from a fixed list, and the date. No free text.
- **Covered hours.** A server setting, the owner's local window (default 08:00 to 22:00). It
  only shapes S1 reminders (6.5) and the target in section 10.
- **Away switch.** The owner can set "away until" (at most 7 days ahead). While away: redeeming
  invite codes is refused (`invite_required`), requests from accounts under 14 days old are
  refused, and stranger group adds are refused. Existing conversations are untouched, so
  reports still arrive; the switch lowers new inflow only. The page shows it on every screen.

### 7.5 Ban evasion

At account ban the server stores a tombstone: an HMAC (server secret) of the Apple subject, the
hashes of the passkey credential ids, the handle, the rule number, the date. Sign-up refuses a
sign-in that matches (`account_banned`). The tombstone survives Delete Account.

Accepted limit: a person with a new Apple Account and a new passkey evades the tombstone. The
brakes that remain are the invite code, the account cap and the limits of section 4. The
privacy text must say tombstones exist (lawyer's read).

**Delete before the verdict.** If an account with an open incident deletes itself, the server
writes a *pending case* (the same hashes and handle, the report ids) kept until the incident's
reports expire. If the incident is later upheld at step 3, the pending case becomes the
tombstone. If it is dismissed, or the reports expire, the pending case is deleted.

### 7.6 Lifting and appeals

By email to the support address. The owner answers within 14 days and re-reviews once; appeals
are accepted for 60 days after the action. The outcome is final. Lifting a ban (a `lift`
sanction entry with the next `sanction_version`) deletes the tombstone, clears `banned_at` and
unreserves the handle, and replays in a restore like any sanction.

## 8. The private-alpha invite gate

Plan: version 1 is a private alpha; creating an account needs an invite code from an existing
member; the owner seeds the first.

| Rule | Value |
|---|---|
| Code | 12 characters, Crockford base32, from 60 random bits, stored as a hash |
| Use | Single use, expires 7 days after minting |
| Who mints | The owner, unlimited. A member whose account is at least 7 days old: up to 3 active codes and 3 new codes a week. Newer members: none (the "Invite codes" row of section 4) |
| Redeeming | After the sign-in and before the handle. Failures: `invite_invalid`, `invite_required` |
| Attempt limit | 5 failed codes an hour per account-in-sign-up, 20 an hour per source address. No global switch-off. After 500 failures in a day the server adds a 2-second delay to every redeem attempt until the day ends, which keeps real members able to redeem |
| Linkage | Each account records its inviter; when an account is banned, its inviter's unused codes are put on hold until the owner releases them |
| Cap | `max_accounts`, default 200 in the alpha. Redeeming takes `FOR UPDATE` on a one-row counter, so the cap cannot be passed by concurrent redeems |
| Lifting | Only the owner, with the setting `invite_gate=off`, and only after every item of plan section 10 and the external crypto review. The server never lifts it by itself, and the gate is on by default in `prod` |

Failure handling: a redeemed code is consumed in the transaction that creates the account. A
crash between sign-in and handle leaves an account with no handle and a used code; the next
sign-in resumes at the handle step without a code.

## 9. Retention

| Data | Kept | Then |
|---|---|---|
| Report, its evidence, its attachment copies, the owner's notes | 90 days from the report's own time (each report of a merged incident expires on its own date) | Deleted by a daily job (`messages-operations.md` 4.4). The report-evidence exception to "the server keeps no message text" (plan section 9) is exactly this |
| Action log (account, rule number, reason, step, date, incident id) | Warnings 180 days, send bans 12 months, bans while the ban stands | Deleted by the same job. No message text |
| Ban tombstone, pending case | 7.5, 7.6 | |
| Audit rows of the review page | 12 months | Deleted |
| Device-list history and membership history needed to verify evidence | 60 days after superseded | Deleted |
| Legal hold | See below | |
| Backups | The database's history of about 4 weeks may hold a deleted report; the privacy text says so | Rolls off |

**Legal hold.** The owner sets it on an incident with a reason, a date and a second
confirmation; the retention job skips it. It exists for apparent child abuse material and
whatever the lawyer's read names. The owner reviews every hold every 30 days (an alert fires);
a hold ends only when the owner releases it after the lawyer's written advice, and its end
starts a 7-day countdown to deletion. The lawyer's read, before the first public build,
supplies the written child-safety procedure (what to preserve, what to report and where, who
may view). Until then the alpha has no public users, and the spec's rule is: do not copy,
forward or download the material outside the review page.

Appeals after the 90 days have only the action log; the reply says so.

## 10. Response times

| Event | Target |
|---|---|
| Receipt to the reporter | At once, automatic (`received`) |
| S1 class | A disposition within 4 hours inside covered hours, and within 4 hours of the covered hours starting otherwise; never longer than 12 hours |
| S2 class | A disposition within 24 hours (plan) |
| Appeals | 14 days |

The queue shows time left. The process is: open the page in the morning and in the evening
(covered hours), and any push of class S1 is acted on at once. One person cannot meet an S1
target while asleep; the 12-hour ceiling is honest about it, and the second moderator (Open
questions) is the fix before any public build. The away switch (7.4) lowers inflow. Overdue
reports are the first alert in the operations spec. The real cost is the owner's time, which
plan risk 5 names.

## 11. App Store guideline 1.2

| Requirement | How Plain meets it | Phase |
|---|---|---|
| A method for filtering objectionable material | Requests (one text message until accepted), the limits of section 4, the hold of 5.3, and Apple's Sensitive Content Analysis on the device for images. Plain does not scan encrypted content; the review notes say so and give the rules | 1 (requests, limits), 2 (images) |
| A way to report offensive content with a timely response | In-app Report, section 5; response times, section 10 | 1 |
| The ability to block abusive users | Block stops delivery both ways on the server and hides the person everywhere; Unblock under Passport, Blocked | 1 |
| Published contact information | The support address on `plainbrowser.com/support` (also the App Store Connect support URL), shown on the ban notice | 1 |
| Terms that do not tolerate objectionable content | Section 3, linked from the Passport screen | 1 |
| Demo account for review | A server command creates one. It can message only a seeded second account (server-enforced allowlist), expires 30 days after creation, and `demo revoke` removes it at once. Its credentials go only in App Store Connect notes. It is subject to every limit and sanction | Before review |
| No anonymous or random chat (1.1.6) | Accounts are signed in; no directory, no matching | 1 |
| Age rating | Rises with user-to-user messaging; answered honestly | Before review |

Sections 3, 7.5 and 9, and the child-abuse reporting rules, are part of the lawyer's read
(plan section 10) before the first public build.

## 12. Failure handling

| Failure | Behavior |
|---|---|
| The report endpoint is unavailable | The app keeps the report (with its `report_id`) and retries; it shows "Report will send when you're online". The reporter can still block |
| The owner's push fails | The queue is the truth; the morning and evening check and the overdue alert cover it |
| An item fails verification | 6.3 |
| The opening secret does not decrypt | "Not verified: could not open" |
| A report arrives for a deleted conversation or account | Kept (its evidence is self-contained); the panel shows "Account deleted" |
| Two moderators act on one incident | The first transaction wins |
| The reported account deletes itself | The pending case (7.5) preserves the verdict path |
| The report copy of an attachment is gone | "Attachment no longer available" |

## 13. Fixtures and tests

- Ladder: a table of (history of upheld incidents with dates, new violation, severe or not)
  to the expected step. Cases: 179 and 181 days, severe at step 1, ten reports in one incident,
  the owner picks a lower step.
- Limits: section 4 as data, with the fake clock; the two-worker tests of 4.1.
- Reports: valid; forged item signature; wrong opening secret; an item sealed to a different
  device; a conversation the reporter did not receive; 51 items; 11 chosen; a repeated
  `report_id` (same and different payload); 3 distinct qualifying reporters (the hold, its
  release, its 14-day cooldown); fresh-account reporters (no hold); an S1 flood against the
  separate allowance.
- Sanction rule: one Verified item; none; two reporters; a profile report.
- Roles: the tests of 6.1.1.
- Invite gate: single use under two concurrent redeems; expiry at exactly 7 days; attempt
  limits; the 500-failure delay; the cap under concurrency; the inviter hold.
- Delete before the verdict: pending case to tombstone and to deletion.

## Open questions for the owner

1. **A second moderator before the first public build.** One person cannot cover an S1 target
   every day. The `moderators` table supports a second person. Recommendation: name a trusted
   second person who can act on S1 reports before the invite gate lifts. Nothing in the alpha
   needs this.

## Review history

- 2026-12-04, round 1 (Codex, 14 blocking, 2 polish): evidence binding and a signed manifest;
  historical device lists and membership; idempotent reports and incident-based ladder;
  serialized enforcement with locks; flood policy rewritten (plan allowance kept, severe
  allowance added); bounded hold with cooldown, no block cap, no block throttle; attachment
  evidence copies and bounds; covered hours and S1 reminders until disposition; database roles;
  ban, delete and lift state machine; invite gate without a global latch; demo account
  isolation; legal hold lifecycle; plan deviations declared; profile reports; windows stated
  as approximate; one severity table; dispositions and statuses.
