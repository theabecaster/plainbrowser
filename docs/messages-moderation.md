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
| Protocol | A report item is the original sealed envelope as the reporter's device received it, its sender signature material, and a per-message opening secret (the HPKE-derived AEAD key and nonce for that one envelope). With them the server can decrypt that one message and verify the sender's device signature against the sender's device list. It reveals nothing else. The reporter's device also signs a report manifest (section 5.1). This is a hard requirement: without it Plain can only warn and hold (section 6.3), never ban. Clients keep, for 37 days after receipt, the original envelope and its opening secret of every message (the plan's decrypted local history stays as is), and a local unsend log for 37 days. Reports accept items up to 37 days old; older items are "Not verified: too old". The server keeps every device-list version and membership record for 60 days after it is superseded, and verifies at receipt (5.3). Canonical manifest bytes, with each item's role (`chosen` or `context`) bound in, are defined by the protocol spec. |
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
| Response within 24 hours | 24 hours for all reports; 4 covered hours for S1 ones; targets suspended while the away switch is on | Severe reports cannot wait a day; one person sleeps |
| Phase 2: warning, 7-day ban, account ban | The ladder in phase 1 | The alpha needs it as soon as reports arrive |
| A report sends the chosen messages and up to 20 around them | Up to 20 around each chosen one, 50 items at most | Context for a message in a thread needs both sides |

These are proposals of this spec, not owner approvals; the lead takes them to the owner with the
plan update.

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

Which rules are severe is decided by one table, below.

Report categories in the app map to rules. The reporter picks one:

| Category shown | Rules | Response class | Severe for the ladder (7.1) |
|---|---|---|---|
| Child safety | 1 | S1 | Yes |
| Threats or self-harm | 2 | S1 | Credible threats of violence only; the reviewer decides |
| Harassment | 3 | S2 | No |
| Intimate images shared without consent | 4 | S1 | Yes |
| Private information shared to hurt someone | 4 | S2 | No |
| Unwanted sexual content | 5 | S2 | No |
| Spam or scam | 6 | S2 | No |
| Something else | 7, 8, 9 | S2 | No |

The category sets the first response class; the reviewer may change it. Choosing S1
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
| Requests a day (first message to someone who has not accepted you; one message, text only) | 20 | 50 | Plan gives 20 for new. Every request sent counts. A second request to someone whose first is pending, deleted or declined is refused. A stranger group add counts as a request as well as an add |
| Groups created a day | 3 | 10 | |
| Members added to groups a day | 30 | 100 | Adds of someone who has not accepted you become requests (plan) |
| Members in a group | 32 | 32 | Plan; enforced under a lock (4.1) |
| Reports a day | 10 | 10 | Plan. Severe categories have their own allowance (5.2) |
| Exact handle lookups an hour | 30 | 120 | Anti-enumeration; no partial matches exist |
| Invite codes (private alpha) | none | 3 active, 3 new a week | Section 8 |

There is no cap on blocks. Blocking is a safety action and stays available.

### 4.1 Enforcement is serialized

Each check and the action it guards run in one transaction under these locks, taken in this
order, so a concurrent sanction, block or group change either commits before the action (the
action stands) or after it (the action was valid when it ran). Nothing in between.

| Order | Lock | Taken by |
|---|---|---|
| 1 | `FOR UPDATE` on the sender's `account_guard` row | Every limited action (send, request, group create, group add, report, invite mint and redeem, handle lookup). It serializes that account's quota checks, so two concurrent sends cannot both pass a summed counter. Message rate is 30 a minute, so the cost is small |
| 2 | `FOR SHARE` on the sender's `accounts` row | The same actions, to read the send ban and holds. A sanction takes `FOR UPDATE` on it |
| 3 | `FOR SHARE` on the pair's `block_pairs` row | A send to a recipient. The row is created first with `INSERT ... ON CONFLICT DO NOTHING` (race-safe at first contact). A block or unblock takes `FOR UPDATE` on it |
| 4 | `FOR UPDATE` on the `conversations` row, then a member count | Group add and creation; a leave or removal takes the same lock |

Weekly invite limits use their own rows (`invite_mints(account, at)`, kept 8 days), not the
48-hour buckets.

After a sanction or block commits, the queued rows from the sanctioned sender to the affected
recipients and their pending notification jobs are deleted in that same transaction. Alerts
already handed to APNs cannot be recalled, a residual race the operations spec states (4.6);
unread counts exclude deleted rows, and notification rows follow the replace-in-place rule of
the notification design. The server MUST check limits and locks before it takes a conversation
`seq`, so a refused send leaves no trace.

Failure handling: a limit never silently drops. The sender's app shows "Not Delivered" or the
"Try again later" text of the UX plan, and the outbox honors `retry_after_s`. Time comes from
one injected clock.

Tests: a table-driven Go test per row (just under, at, over, bucket rollover, the 7-day
boundary exactly) with the fake clock. Two-worker tests: send racing a ban, send racing a
block (including the first contact of the pair), 33 concurrent adds to a 31-member group (one
succeeds), 10 parallel sends against the 30 a minute limit, invite cap racing.

## 5. Reports and the flood limits

### 5.1 What a report contains

Sent by the reporter's device after the reporter sees the preview (UX plan: "These messages are
sent to Plain.").

The device signs a **manifest** with its device key (canonical bytes: protocol spec): `report_id`
(UUIDv7, chosen by the device), the reporter's account and device ids, `conversation_id`,
`category`, the SHA-256 of the note after normalization (control and bidi override characters
stripped, then trimmed, by the device; the server refuses a note that is not already
normalized), the list of items each with its role (`chosen` or `context`) and hash, the
reported account ids, and the time. The server verifies it against the reporter's device list.

| Field | Rule |
|---|---|
| `report_id` | Unique per reporter. A repeat with the same payload hash returns the first answer and consumes no quota. A different hash: `409 report_conflict` |
| `conversation_id` | The items' signed context must name the reporter's own device as recipient, so a report cannot include a conversation the reporter did not receive |
| `category` | Section 3 |
| `note` | 0 to 280 characters, normalized |
| `reported_account_ids` | 1 to 5 accounts, each the sender of at least one chosen item |
| `chosen` | 1 to 10 messages |
| `context` | Up to 20 messages around each chosen one, at most 50 items in all |
| items | Envelope bytes, sender signature material, opening secret. At most 64 KB each, 1 MB per report. Items must be at most 37 days old |
| attachments | At most 4 attachment ids with keys and SHA-256, only ones named in a Verified item, at most 100 MB by the attachment rows' sizes |

**Profile reports.** A report may name an account with no message items (rule 8 or 3 only, at
most 3 a day): the page shows the handle as the server holds it. For a group, the item is the
signed group-info control envelope; it is verified like a message and the sender of that
envelope is the account reported. The owner can act on a handle with **Force rename**: the
server sets a placeholder handle, reserves the old one, and sends a notice; repeat offenses
climb the ladder. A group name cannot be removed by Plain (end-to-end encrypted); only its
author can be sanctioned. With no verified item, a profile report supports only a warning, a
force rename, or dismissal.

### 5.2 Flood limits

| Rule | Value |
|---|---|
| Reports a day | 10 (plan) |
| Severe-category reports a day | A separate allowance of 30; they never use up the 10 |
| Per reporter, per reported account and conversation | One open report. A second one appends its items to it (up to 100 items, 2 MB and 4 attachments in all) and counts as one of the day's reports. Appended items are immutable submissions of their own; the incident's `revision` increases |
| Evidence storage | Attachment copies are deduplicated by attachment id (one copy, reference counted). At most 300 MB of copies per reporting account in any 90 days. A `reports_bytes` total over its budget (default 20 GB) raises a WARN |
| A reporter with 5 or more dismissals marked `malicious` in 30 days | Their reports still arrive and sort below others; the reporter gets a warning notice (7.4). Reporting is never switched off |
| False S1 | Three false S1 reports in 30 days make that reporter's S1 reports start as S2 until reviewed. Another reporter's S1 report on the same account is S1 regardless |
| Admission | At most 200 reports an hour for the whole server. Above that, new reports still arrive and are stored as text evidence, but attachment copying is deferred to a job that runs at most 10 copies a minute |
| Storage cap | `reports_bytes` has a hard cap (default 20 GB). At the cap, reports keep their text evidence and show "Attachment copy unavailable"; nothing is refused. A reporter at their 300 MB cap gets the same |
| Overload | If more than 50 S2 reports are open, the page groups them by reported account (triage view) and the S2 target is suspended until the count is under 50, which the page shows. S1 has its own queue and is never behind S2 |

Over the daily cap: `429 rate_limited`; the app says "You can send more reports tomorrow. You
can still block."

### 5.3 What a report does at once

1. **Verify now.** The server verifies the manifest and every item (6.3) and stores the result
   with the evidence and the minimal material the verification used (the signed device-list
   bytes and membership record). Later deletion of the sender's account does not undo it. The
   server answers `received`. No notice goes to the reported account.
2. The server copies the evidence attachments to `reports/` (encrypted, as stored), so expiry or
   Unsend cannot remove them before review. Each copy has a `report_objects` row and expires with
   the report. A copy that fails because the source is gone shows "Attachment no longer
   available".
3. The owner is alerted (6.5).
4. **Protective hold.** A small state machine per account: `none`, `held`, `cooling`.
   - `none` to `held`: 3 or more distinct reporters, each from an account over 7 days old, each
     with a Verified item sent by that account, reported it within 24 hours, and none of those
     reports was already consumed by an earlier hold. The server records them as the hold's
     **trigger reports**. The account's requests and stranger group adds are held (existing
     conversations are untouched).
   - `held` to `cooling`: when the owner releases it, when any disposition leaves fewer than 3
     qualifying trigger reports, or after 72 hours. The trigger reports stay consumed.
   - `cooling` to `none`: 14 days later. During `cooling` a new hold needs 3 qualifying
     reports that are all new (not consumed), from reporters outside the earlier set.
   - The owner can set a hold by hand (at most 72 hours, renewable) and release it.
   The hold judges no content and cannot ban.

## 6. The review page

### 6.1 Access and safety

- Served by the Go binary at `https://api.plainbrowser.com/ops/`. Server-rendered HTML, no
  third-party assets, no framework, a few lines of script at most.
- Access needs a passkey sign-in of an account with the `moderator` role (a row in
  `moderators(account_id, since)`). The owner grants it with a one-off server command, never
  through an API. The cookie is `Secure`, `HttpOnly`, `SameSite=Strict`, path `/ops/`, 12-hour
  absolute life.
- Headers: `Cache-Control: no-store`, `Content-Security-Policy: default-src 'none'; style-src
  'self'; img-src 'self' blob:; media-src 'self' blob:; form-action 'self'`, `X-Frame-Options: DENY`,
  `Referrer-Policy: no-referrer`. Every state-changing form carries a per-session CSRF token.
- Every view of a report and every action writes an audit row (moderator, time, report id,
  action), kept 12 months.

### 6.1.1 Database roles

Three Postgres roles, three pools, so a bug in one cannot reach the others.

| Role | Used for | Privileges |
|---|---|---|
| `ops_auth` | Moderator sign-in and the review cookie | `SELECT` on `moderators`, `passkeys`; `SELECT`, `INSERT`, `DELETE` on `ops_sessions`. Nothing else |
| `ops_read` | Every page view | `SELECT` on: `reports`, `report_items`, `report_verifications`, `report_objects`, `incidents`, `accounts` (columns `id, handle, member_no, created_at, inviter_id, send_ban_until, banned_at, held_until`), `v_block_counts`, `v_request_stats`, `sanctions`, `account_notices`, `invites` (no code hashes), `member_history`, `job_runs`, `alerts`, `restore_sources`; `INSERT` on `mod_audit` only, so each view is audited |
| `ops_cmd` | The actions | `EXECUTE` on exactly these functions, each checking the moderator and writing the audit row: `dismiss`, `warn`, `send_ban`, `ban`, `lift`, `force_rename`, `legal_hold`, `legal_release`, `merge`, `split`, `set_hold`, `release_hold`, `invite_mint`, `invite_revoke`, `invite_hold_release`, `set_away`, `set_covered_hours`, `ack_alert`, `snooze_alert`, `send_test_push`, `update_restore_source`. No table privileges |

Test: connect as each role and assert that (a) the listed statements succeed, (b) `SELECT`
from the delivery queue, envelopes, `sessions`, `push_tokens`, `push_jobs`, `read_positions`
fails with permission denied, (c) `ops_read` cannot write except `mod_audit`, (d) `ops_cmd`
cannot read tables or call any other function, (e) each function refuses a non-moderator.

### 6.2 What it shows

Only what the reporter's device sent, plus facts the server already holds.

| View | Content | Source |
|---|---|---|
| Queue | Open incidents, severe class first, then oldest first. Each row: class, category, age and time left to the target (section 10), reporter handle, reported handle, conversation type and size | `reports` |
| Report | The chosen messages (highlighted) and the context (dimmed), in sender-claimed time order, each with sender handle and member number, the sender-claimed time and a mark ("Verified" or "Not verified" with the reason, 6.3). The note and the category. The line "Selected by the reporter" | Report evidence |
| Cards | The card's text fields only (platform, author, caption, address) as plain text. Never a link or an embed | Report evidence |
| Images and video | The server decrypts the copy under `reports/` with the key from the verified item and checks the SHA-256. It does no decoding, no re-encoding and uses no media library. It sniffs the first bytes against an allowlist (JPEG, PNG, GIF, WebP, HEIC, MP4, QuickTime) and serves the bytes only as an `<img>` or `<video>` source with the matched content type, `X-Content-Type-Options: nosniff` and `Content-Disposition: attachment` for direct navigation; any other type shows "File type not shown" with its hash. Blurred by default, click to reveal. The reviewer's browser is the decoder (accepted: a decoder flaw in the browser). At most 4 per report, 100 MB in all. If the copy is gone: "Attachment no longer available" | `report_objects` |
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

Run at receipt (5.3) and stored. For each item, in order; any failure gives "Not verified:
<step>".

1. The manifest signature verifies; the item's hash and role are in it; the reporter's device
   received the item at most 37 days before the report (the device's own receipt time, which
   the reporter signs; it only bounds how old reported items can be), and the sender-claimed
   time is within the protocol's skew bounds of that receipt time.
2. The envelope's signed context names this `conversation_id`, the reporter's own device as
   the recipient, and a membership version at which the sender and the reporter were members
   (from `member_history`).
3. The sender device is in a device-list version the server holds with `valid_from` before the
   claimed time and no earlier revocation of that device; the sender's signature verifies over
   the canonical bytes.
4. The opening secret decrypts the ciphertext and the AEAD tag authenticates.
5. For a chosen item, its sender is one of `reported_account_ids`.

Accepted limit: someone who holds a revoked device's private key could forge items back-dated
to before its revocation; that needs the key and a reporter's device sealed to it, and is not
defended further.

**Sanction rule.** A warning, send ban or ban against an account names the **offending items**
(chosen items the moderator judged to violate the cited rule) and needs at least one that
passed all five steps, or two reports from different reporters each with such an item. Items already counted in an upheld incident within 180 days do not count
again: a sanction contribution is identified by `(sender account, sender device, client message
id)`, recorded in `sanction_contributions` under a unique constraint, so two concurrent
incidents cannot both count one message (the second action fails and reloads). Without that, the page offers dismissal, a hold, and for profile reports the actions of
5.1.

### 6.4 Actions

A report belongs to an **incident**: reports about the same reported account and conversation,
merged by 5.2 or by the owner. A report naming several accounts has one disposition per
account, over the same immutable items. An action names the incident `revision` the moderator
saw and disposes of that revision. Evidence appended after it goes to a new linked incident
revision, shown as "New evidence arrived" without blocking the action; at the 100-item cap a
further report becomes a separate report. The action applies to one reported account in one transaction that updates every
report of the incident, writes the action log and the ledger entry, and sets reporter statuses.
`split` separates reports of one incident when they are distinct offenses.

| Action | Effect | Reporter status |
|---|---|---|
| Dismiss, with a reason: `no_violation`, `insufficient_evidence`, or `malicious` | Closes the account's disposition. Only `malicious` counts toward the reporter's ratio | `closed` |
| Warn | 7.1 step 1 | `actioned` |
| Send ban, 7 days | 7.1 step 2 | `actioned` |
| Ban | 7.1 step 3 | `actioned` |
| Force rename | 5.1 | `actioned` |
| Hold, release hold | 5.3 | unchanged |
| Legal hold, release | Section 9. Needs a reason; second confirmation | unchanged |
| Merge, split | Joins or separates reports in incidents | unchanged |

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
| 1. Warning | The first upheld incident | A notice on the next Messages open. No restriction | Counts toward the ladder for 180 days |
| 2. Send ban | A second upheld incident within 180 days of a step 1 or 2 | Cannot send, create groups, add members or send requests (`send_banned` with `until`). Can receive, read, report, block, leave groups, delete the account | 7 days |
| 3. Account ban | A third upheld incident within 180 days, or a severe violation (the last column of the table in section 3) | The account is `banned`: every call except `GET /account/status`, Sign Out and Delete Account answers `account_banned`. Devices are removed from routing, queues dropped, the handle reserved for good, re-sign-up blocked (7.5) | Permanent |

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
- **Covered hours.** A server setting, the owner's local window (default 07:00 to 23:00, section 10). It
  only shapes S1 reminders (6.5) and the target in section 10.
- **Away switch.** The owner can set "away until" (at most 7 days ahead). While away: redeeming
  invite codes is refused (`invite_required`), requests and stranger group adds from accounts
  under 14 days old are refused. Older accounts' requests, and every existing conversation, go
  on, so reports still arrive; the switch lowers new inflow only. On return, every open report is
  due 4 covered hours after the owner turns the switch off. The page shows it on every screen.

### 7.5 Ban evasion

At account ban the server stores a tombstone: an HMAC (server secret) of the Apple subject, the
hashes of the passkey credential ids, the handle, the rule number, the date. Sign-up refuses a
sign-in that matches (`account_banned`). The tombstone survives Delete Account.

Accepted limit, stated plainly: the Apple subject is the only identifier tied to a person. A
passkey credential id identifies a credential, so a passkey-only banned person can register a
fresh passkey, and a person with a new Apple Account evades the Apple match. The real brakes
are the invite code (with the inviter chain: a replacement account needs a new invite from a
member whose own codes are put on hold when someone they invited is banned), the account cap,
and the limits of section 4. The privacy text must say tombstones exist (lawyer's read).

**Accepted limit: delete before the report.** An account that deletes itself before any report
leaves nothing to sanction; Delete Account (5.1.1(v)) is the price. A replacement account that
a person creates while a pending case is open is not banned by the verdict (only sign-up checks
the hashes); the owner handles it by hand through the invite chain.

**Delete before the verdict.** If an account with an open incident deletes itself, the server
writes a *pending case* (the same hashes, the handle, the incident id, an expiry equal to the
incident's last report expiry). The evidence stays verified, because verification was stored
at receipt (5.3). If the incident is upheld at step 3, the pending case becomes the tombstone.
If it is dismissed or expires, the pending case is deleted. A sign-up that matches a pending
case is allowed, but the new account starts with a hold (requests and stranger adds paused)
and the owner gets a WARN.

### 7.6 Lifting and appeals

By email to the support address. The owner answers within 14 days and re-reviews once; appeals
are accepted until the evidence expires (section 9). The outcome is final. Lifting a ban (a `lift`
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
| Linkage | Each account records its inviter. When an account is banned, its inviter gets `invites_restricted`: its unused codes are held and it cannot mint, checked atomically at mint and redeem, until the owner releases it |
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
supplies the final written child-safety procedure (what to preserve, what to report and where,
who may view), which replaces the alpha procedure below.

Appeals are accepted until the evidence expires (at most 90 days after the report); one made
later is decided on the action log, and the reply says so.

**Alpha procedure for apparent child abuse material**, which exists before the alpha accepts
any report: (1) do not copy, forward or download it outside the review page; (2) set legal
hold on the incident; (3) ban the account at step 3; (4) contact the escalation contact the
owner has named (the lawyer of plan section 10) the same day, and follow their instruction on
reporting to the authorities; (5) write the date and action in the action log. The owner names
the contact before the first alpha build (Open questions).

## 10. Response times

| Event | Target |
|---|---|
| Receipt to the reporter | At once, automatic (`received`) |
| S1 class | 4 hours of covered time after the report: only hours inside the covered window count. A report at 22:59 with a 07:00 to 23:00 window is due at 10:59 |
| S2 class | 24 hours after the report (plan) |
| Appeals | 14 days |

Covered hours are a setting: an IANA time zone and a window, default 07:00 to 23:00 in the
owner's zone. Times use Go's time zone database, so a daylight-saving change moves the window
with the clock; a fixture covers the changeover days. With the default, the longest S1 wait is
8 hours of night plus 4, which is 12 hours. A different window changes that bound: it is 24 minus
the window's length, plus 4. S1 reminders run inside the window only. A missed push is covered
by the morning and evening check, so the alpha's honest S1 promise is the 12-hour bound.

The process is one person: open the page in the morning and the evening, and act at once on an
S1 push. A failed push is covered by that routine and by the overdue alert. The alpha
commitment is honest and reduced: while the away switch is on, S1 and S2 targets are suspended
and new inflow is paused (7.4); there is no staffed fallback in the alpha. A second moderator is
the fix before any public build (Open questions). The real cost is the owner's time, which plan
risk 5 names.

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

## Text the plan and the privacy text must gain

The deviations above are accepted decisions of this spec. The lead updates the plan and the
public wording together, or lists any not accepted as a phase 0 blocker:

- Push to the owner, not email; the review page in phase 1.
- Holds (5.3, 9), ban tombstones and pending cases (7.5) survive Delete Account; evidence copies
  of attachments are kept with a report for up to 90 days.
- The extra allowance for severe reports.

## Open questions for the owner

1. **The escalation contact for child-safety reports.** The alpha procedure (section 9) needs a
   named person (the lawyer of plan section 10) before the first alpha build, because the
   Child safety category accepts reports from day one. Recommendation: name the lawyer now.
2. **A second moderator before the first public build.** One person cannot cover an S1 target
   every day. The `moderators` table supports a second person. Recommendation: name a trusted
   second person who can act on S1 reports before the invite gate lifts. Nothing in the alpha
   needs this.

## Review history

- 2026-12-04, round 3 (Codex, 12 blocking, 3 polish; the last round): fixed in text: evidence
  age from the reporter's receipt time, frozen-revision actions, offending items with a unique
  contribution constraint, stranger adds charged to both limits, invite minting restriction,
  hold state machine with consumed triggers, appeal and evidence windows aligned, alpha
  child-safety procedure, covered-time S1 deadline, flood admission and storage caps, split
  categories, deviations listed as proposals. **Left as accepted limits, not fixed:** an account
  that deletes itself before any report cannot be sanctioned, and a replacement account made
  during a pending case is handled by hand (7.5); block cleanup against coalesced notification
  jobs relies on the notification design's recompute rule and the residual race of operations
  4.6; no second moderator covers nights in the alpha (section 10).
- 2026-12-04, round 2 (Codex, 13 blocking, 3 polish): verification stored at receipt so
  deletion cannot defeat a verdict; client keeps envelopes 37 days; sanction contributions
  deduplicated by sender message; incident revisions; quota guard row and lock order; flood and
  storage bounds, triage, false S1; hold recount, cooldown scope, manual hold; honest passkey
  limit and pending-case sign-up; one S1 deadline formula with covered hours; complete role and
  function lists; no server media decoding; force rename and group author sanction; plan
  deviations recorded as decisions to propagate. Round 3 follows.
- 2026-12-04, round 1 (Codex, 14 blocking, 2 polish): evidence binding and a signed manifest;
  historical device lists and membership; idempotent reports and incident-based ladder;
  serialized enforcement with locks; flood policy rewritten (plan allowance kept, severe
  allowance added); bounded hold with cooldown, no block cap, no block throttle; attachment
  evidence copies and bounds; covered hours and S1 reminders until disposition; database roles;
  ban, delete and lift state machine; invite gate without a global latch; demo account
  isolation; legal hold lifecycle; plan deviations declared; profile reports; windows stated
  as approximate; one severity table; dispositions and statuses.
