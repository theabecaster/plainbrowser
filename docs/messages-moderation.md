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
| Protocol | A report item is the original sealed envelope as the reporter's device received it, its sender signature material, and a per-message opening secret (the HPKE-derived AEAD key and nonce for that one envelope). With them the server can decrypt that one message and verify the sender's device signature against the sender's device list. It reveals nothing else. If the protocol lane cannot provide this, section 6.3 falls back to "not verified" for every item and the page says so. |
| Wire (`messages-api.md`) | Error codes `rate_limited` (429, with `retry_after_s`), `send_banned` (403, with `until`), `account_banned` (403), `invite_required` (403), `invite_invalid` (403). A report endpoint and a `GET /account/status` endpoint that returns pending notices (section 7.4). A report status per reporter: `received`, `actioned`, `closed`. |
| Auth | The review page is reached with a passkey sign-in of an account that holds the `moderator` role, on origin `https://api.plainbrowser.com`, with a session cookie that is valid for the review page only (not for the app API). Account creation and sign-in limits belong to the auth spec. The server stores an HMAC of the Apple subject and the passkey credential ids, so a permanent ban survives Delete Account (section 7.5). |
| Operations (`messages-operations.md`) | Report retention job, the deletion ledger entry kinds `sanction` and `block`, and owner alerts through the owner push channel. |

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

| Category shown | Rules | Severity |
|---|---|---|
| Child safety | 1 | S1 |
| Threats or self-harm | 2 | S1 |
| Harassment | 3 | S2 |
| Private images or information | 4 | S1 for intimate images, S2 otherwise (reviewer sets) |
| Unwanted sexual content | 5 | S2 |
| Spam or scam | 6 | S2 |
| Something else | 7, 8, 9 | S2 |

An optional note, at most 280 characters, goes with the report.

## 4. Limits on the server

All limits are enforced on the server, in the transaction that would perform the action. They
count in Postgres, in hourly buckets (`rate_buckets(account, kind, hour_start, n)`), and a
rolling "24 hours" means the current hour plus the previous 23 buckets. Buckets older than 48
hours are deleted by a job. Counters are advisory: losing them in a restore is accepted.

"New" means the account is under 7 days old. Over a limit the server answers `429 rate_limited`
with `retry_after_s`, performs nothing, and queues nothing.

| Limit | New account | Older account | Notes |
|---|---|---|---|
| Messages a minute, per account | 30 | 30 | Plan. A sliding 60 s window over 6 ten-second buckets |
| Requests a day (first message to someone who has not accepted you; one message, text only) | 20 | 50 | Plan gives 20 for new. Counted per distinct new recipient |
| Requests a day, once 3 or more distinct people blocked the account in the last 7 days | 5 | 5 | Automatic, lifts when the count drops |
| Groups created a day | 3 | 10 | |
| Members added to groups a day | 30 | 100 | Adds of someone who has not accepted you become requests (plan) |
| Members in a group | 32 | 32 | Plan |
| Reports filed a day | 5 | 10 | Plan gives 10 a day |
| Reports in one conversation a day | 3 | 3 | See section 5 |
| Exact handle lookups an hour | 30 | 120 | Anti-enumeration; no partial matches exist |
| Blocks a day | 100 | 100 | A safety valve, not a product limit |
| Invite codes active at once (private alpha) | 0 | 3 | Section 8 |

Failure handling:

- A limit never silently drops: the sender's app shows "Not Delivered" or the specific
  "Try again later" per the UX plan, with `retry_after_s` honored by the outbox.
- The server MUST check blocks, requests and limits before it takes a conversation `seq`, so a
  refused send leaves no trace.
- Time comes from one injected clock, so every limit test runs with a fake clock.

Tests: a table-driven Go test per row (just under, at, over, window rollover, new-to-older
transition at 7 days exactly) with the fake clock.

## 5. Reports and the flood limits

### 5.1 What a report contains

Sent by the reporter's device after the reporter sees the preview (UX plan: "These messages are
sent to Plain.").

| Field | Rule |
|---|---|
| `conversation_id` | The reporter MUST be a member now or have been when the envelopes were received; the server checks the conversation's membership history |
| `category` | One of the categories in section 3 |
| `note` | 0 to 280 characters, stripped of control and bidi override characters |
| `reported_account_ids` | 1 to 5 accounts, all senders of at least one chosen message |
| `chosen` | 1 to 10 messages the reporter selected |
| `context` | Up to 20 messages around each chosen one, taken from the reporter's device, at most 50 items in all (chosen plus context) |
| items | Each item: envelope bytes, sender signature material, opening secret (section 2). At most 64 KB each, at most 1 MB per report |
| attachments | Up to 10 attachment ids with their keys and SHA-256, only for items that carry them |

Reports about a person who is not a sender (a handle or group name) have no evidence and are
refused: the reporter reports a message, and the preview shows exactly which.

### 5.2 Flood limits

| Rule | Value |
|---|---|
| Reports a day per account | 10, or 5 for a new account |
| Reports per conversation a day per account | 3 |
| Open (unreviewed) reports per account against one reported account | 1; a second merges into the first as extra evidence (the merge limit is 3 more) |
| Report size | Section 5.1 |
| Reports from the same account that were dismissed as unfounded, last 30 days | At 5 or more: the account's reports are still accepted, but sort below others and the reporter gets a warning notice (section 7.4). Reporting is never switched off |

Reasons: reporting must always work (guideline 1.2), so the controls lower priority and never
refuse a first report. A flooder costs the owner time, not access.

### 5.3 What a report does at once

1. The server stores the report and its evidence, and answers `received` to the reporter. No
   notice goes to the reported account.
2. The owner gets a push to their devices (section 6.5).
3. Distinct reporters. If 3 or more distinct reporters report the same account within 24 hours,
   the server puts a protective hold on that account: its requests and group adds are refused
   with `rate_limited` until the owner reviews or 72 hours pass, whichever is first. The hold is
   automatic, reversible, judges no content, and cannot ban. It stops a brigade from
   cheaply silencing someone permanently, because only the owner can ban.

## 6. The review page

### 6.1 Access and safety

- Served by the Go binary at `https://api.plainbrowser.com/ops/`. Server-rendered HTML, no
  third-party assets, no framework, a few lines of script at most.
- Access needs a passkey sign-in of an account with the `moderator` role (a row in
  `moderators(account_id, since)`). The owner grants it with a one-off server command, never
  through an API. The session cookie is `Secure`, `HttpOnly`, `SameSite=Strict`, path `/ops/`,
  12-hour absolute life.
- Headers: `Cache-Control: no-store`, `Content-Security-Policy: default-src 'none'; style-src
  'self'; img-src 'self' blob:; form-action 'self'`, `X-Frame-Options: DENY`,
  `Referrer-Policy: no-referrer`. Every state-changing form carries a per-session CSRF token.
- Every page view of a report and every action writes an audit row (moderator, time, report
  id, action). Audit rows are kept 12 months.
- The handlers read only the tables in section 6.2. A test runs them under a Postgres role with
  `SELECT` on exactly those tables and fails if any query touches the delivery queues,
  envelopes, sessions or push tokens.

### 6.2 What it shows

Only what the reporter's device sent, plus facts the server already holds.

| View | Content | Source |
|---|---|---|
| Queue | Open reports, severity first, then oldest first. Each row: severity, category, age and time left to the 24-hour target, reporter handle, reported handle, conversation type and size | `reports` |
| Report | The chosen messages (highlighted) and the context (dimmed), in sender-claimed time order, each with sender handle and member number, the sender-claimed time, and a mark: "Verified" (the decryption authenticated and the sender signature checks against the sender's device list) or "Not verified" (with the reason). The report note, the category, the reporter's choices | Report evidence |
| Cards | The card's text fields only (platform, author, caption, address) as plain text. Never rendered as a link or embed | Report evidence |
| Images and video | Fetched by the server from the bucket with the attachment key and checked against the SHA-256, served to the page decrypted, blurred, with a click to reveal. If the object expired: "Attachment no longer available" | Bucket |
| Text | Plain text only. Control characters and bidi overrides are shown as visible marks, never applied. Links are text, not clickable | |
| Reported account | Handle, member number, age, invited by (alpha), earlier upheld reports and sanctions, distinct reporters in 30 days, distinct blockers in 30 days, requests sent in 7 days and how many were accepted | Accounts, reports, blocks, requests |
| Reporter | Reports filed in 30 days, how many were upheld and dismissed | Reports |
| Accounts | Look up by exact handle: the account panel above, sanctions, active invite codes | |
| Invites | Mint, list, revoke codes (section 8) | |
| Away switch | Section 7.4 | |
| Status | Alert state, last run of each job (operations spec, section 9) | |

What it cannot show, by design: any message nobody reported, who talked to whom beyond the
conversation membership of a report, a conversation's messages before or after the reported
ones, deleted messages. The reporter chose the evidence, so it can leave out the part that
helps the reported person. The page says "Selected by the reporter" on every report, and the
reviewer weighs it so.

### 6.3 Verification rule

For each item, in order: the sender account and device in the envelope are listed in the
sender's device list that the server holds (any version the account had when the envelope was
sent); the signature verifies over the canonical bytes; the opening secret decrypts the
ciphertext and the AEAD tag authenticates. All three: "Verified". Otherwise: "Not verified"
with the failing step. A report whose chosen items are all "Not verified" cannot lead to a ban;
the reviewer may dismiss, or warn on a second corroborating report.

### 6.4 Actions

| Action | Effect |
|---|---|
| Dismiss | Closes. Reporter status `closed`. Counts toward the reporter's unfounded ratio |
| Warn | Section 7 step 1 |
| Send ban, 7 days | Section 7 step 2 |
| Ban | Section 7 step 3 |
| Legal hold | Marks the report so the retention job skips it (section 9). Used only for apparent child abuse material and where the lawyer's read says so. Needs a reason |
| Merge | Joins duplicate reports on the same account |

Each action needs a rule number (section 3) and a reason code. A ban or legal hold asks for a
second confirmation.

### 6.5 Alerts to the owner

The server pushes to the devices of accounts with the `owner` flag, through the owner channel of
the operations spec. The text holds no user content: "New report" (S2) and "Urgent report" (S1,
time-sensitive interruption level). An S1 report repeats the push every 2 hours until it is
opened. Any report open 20 hours triggers one "Report due in 4 hours" push.

## 7. Sanctions

### 7.1 The ladder

| Step | Trigger | Effect | Lasts |
|---|---|---|---|
| 1. Warning | First upheld report, a non-severe rule | A notice on the account's next Messages open. No restriction | The notice counts toward the ladder for 180 days |
| 2. Send ban | A second upheld report within 180 days of a step 1 or step 2, or one clear violation | The account cannot send, create groups or send requests (`send_banned` with `until`). It can receive, read, report, block, leave groups and delete its account | 7 days |
| 3. Account ban | A third upheld report within 180 days, or any severe violation at any step | Sessions revoked, devices removed from routing, queues dropped, the handle reserved for good, re-sign-up blocked (7.5) | Permanent |

Severe: rule 1, rule 2 credible threats, rule 4 intimate images. Severe goes straight to step 3.

The owner may choose a lower step with a reason. The page never offers a higher step than the
ladder allows, except step 3 for severe rules.

### 7.2 Enforcement

- `accounts.send_ban_until` and `accounts.banned_at` are checked in the same transaction as the
  send, request and group creation (before the `seq` is taken).
- Every sanction writes a `sanction` ledger entry (operations spec section 5), so a database
  restore cannot lift it.
- A banned account's signed-in devices see `account_banned` on the next request; the app shows
  the notice and the support address and nothing else.

### 7.3 Reporter protection

The reported account is never told who reported. The notice names the rule, not the report. A
group of three where the reporter is obvious is an accepted limit; the notice says "a report".

### 7.4 Notices and the away switch

- Notices (warning, ban, reporter warning) are rows in `account_notices`, returned by
  `GET /account/status`, shown once on the next open, with an Acknowledge. A notice holds a
  rule number, a plain sentence from a fixed list of 9 rule texts, and the date. No free text.
- **Away switch.** The owner can set "away until" (at most 7 days ahead). While away: redeeming
  invite codes is refused (`invite_required`), requests from accounts under 14 days old are
  refused, and stranger group adds are refused. Existing conversations are untouched. The page
  shows the switch on every screen. It exists because a single moderator sleeps, travels and
  gets ill; it lowers inflow to match the capacity.

### 7.5 Ban evasion

At account ban the server stores a tombstone: an HMAC (server secret) of the Apple subject, the
hashes of the passkey credential ids, the handle, the rule number, the date. Sign-up refuses a
sign-in that matches a tombstone (`account_banned`). The tombstone stays while the ban stands
and survives Delete Account. The privacy text must say so (lawyer's read). A new account that
repeats a banned account's handle shape is handled by hand, not by rule.

### 7.6 Appeals

By email to the support address. The owner answers within 14 days and re-reviews once. The
outcome is final. A lifted ban deletes the tombstone and unreserves the handle only if the
account asks; the old handle is otherwise not reissued.

## 8. The private-alpha invite gate

Plan: version 1 is a private alpha; creating an account needs an invite code from an existing
member; the owner seeds the first.

| Rule | Value |
|---|---|
| Code | 12 characters, Crockford base32, from 60 random bits |
| Use | Single use, expires 7 days after minting, stored as a hash |
| Who mints | The owner (page or server command), unlimited. A member: up to 3 active codes, up to 3 new codes a week |
| Redeeming | The sign-up step after the Apple or passkey sign-in and before the handle. Failure: `invite_invalid` or `invite_required` |
| Attempt limit | 5 failed codes an hour per account-in-sign-up and per source address; 200 failed a day in all, after which redeeming pauses until the owner resets |
| Linkage | Each account records its inviter, so a banned account puts its inviter's next invites on hold (the owner decides) |
| Cap | `max_accounts`, a server setting, default 200 in the alpha; at the cap, redeeming returns `invite_required` |
| Lifting | Only the owner, with the setting `invite_gate=off`, and only after every item of plan section 10 and the external crypto review are done. The server MUST NOT lift it by itself, and the gate is on by default in `prod` |

Failure handling: a redeemed code is consumed in the same transaction that creates the
account. A crash between sign-in and handle leaves a consumed code with an account that has
no handle; the next sign-in resumes at the handle step without a code.

Test: single use under two concurrent redeems, expiry at exactly 7 days, the attempt limits,
the cap.

## 9. Retention

| Data | Kept | Then |
|---|---|---|
| Report, its evidence and the owner's notes | 90 days from the report's time (plan section 9) | Deleted by a daily job, including any attachment copies. A row with `legal_hold` is skipped. The lawyer's read sets how long a hold lasts |
| Action log (account, rule number, reason code, step, date, report ids) | Warnings 180 days; send bans 12 months; account bans for as long as the ban | Deleted by the same job. It holds no message text |
| Ban tombstone | While the ban stands | Section 7.6 |
| Audit rows of the review page | 12 months | Deleted |
| Reporter identity on a report | With the report | Gone with it |
| Backups | About 4 weeks of Postgres history may hold a deleted report (plan section 9); the privacy text says so | Rolls off by itself |

A report's deletion needs no ledger entry: time-based expiry is rerun by the job after a
restore (operations spec section 6).

## 10. Response times

| Event | Target |
|---|---|
| Receipt to the reporter | At once, automatic (`received`) |
| S1 report (child safety, threats, intimate images) | Acted on within 4 hours; the owner is pushed again every 2 hours |
| Any other report | Acted on within 24 hours (plan) |
| Appeals | 14 days |

The queue shows the time left. A daily owner check is the process: open the page once in the
morning and once in the evening. Reports overdue are the first alert in the operations spec.
The real cost is the owner's time, which plan risk 5 names. If the owner cannot meet the
target, the away switch is the lever, and a second moderator is the fix (Open questions).

## 11. App Store guideline 1.2

| Requirement | How Plain meets it | Phase |
|---|---|---|
| A method for filtering objectionable material | Requests (one text message until accepted), the limits of section 4, the hold of 5.3, and Apple's Sensitive Content Analysis on the device for images. Plain does not scan encrypted content; the review notes say so and give the rules | 1 (requests, limits), 2 (images) |
| A way to report offensive content with a timely response | In-app Report from a message's menu, section 5; response times of section 10 | 1 |
| The ability to block abusive users | Block stops delivery both ways on the server and hides the person everywhere; Unblock under Passport, Blocked | 1 |
| Published contact information | The support address on `plainbrowser.com/support` (also the App Store Connect support URL), shown on the ban notice | 1 |
| Terms that do not tolerate objectionable content | Section 3, linked from the Passport screen | 1 |
| Demo account for review | A server command creates a fixed demo account with a seeded second account and a conversation. It is exempt from the invite gate and from sanctions, its credentials go only in App Store Connect notes, and it is deleted after review | Before review |
| No anonymous or random chat (1.1.6) | Accounts are signed in; no directory, no matching | 1 |
| Age rating | Rises with user-to-user messaging; answered honestly | Before review |

Sections 3, 7.5 and 9, and the child-abuse reporting rules, are in the lawyer's read (plan
section 10) before the first public build.

## 12. Failure handling

| Failure | Behavior |
|---|---|
| The report endpoint is unavailable | The app keeps the report on the device and retries, and shows "Report will send when you're online". The reporter can still block |
| The owner's push fails | The queue is still the truth; the daily check and the overdue alert cover it |
| The evidence fails verification | Section 6.3 |
| The opening secret does not decrypt | Item "Not verified: could not open" |
| A report arrives for a deleted conversation or account | The report is kept (its evidence is self-contained); the account panel shows "Account deleted" |
| Two moderators act on one report | The first action wins; the second sees "Already actioned" |
| The reported account deletes itself | The sanction record stays; a ban's tombstone is written before the account's rows go (operations spec section 4) |

## 13. Fixtures

- Ladder: a table of (history of upheld reports with dates, new violation, severe or not) to the
  expected step. Cases: 179 and 181 days, severe at step 1, owner chooses lower.
- Limits: section 4 table as data, driven by the fake clock.
- Reports: a valid report; one with a forged signature; one with a wrong opening secret; one
  for a conversation the reporter was not in; 51 items; 11 chosen; 3 distinct reporters in 24
  hours (the hold); the same reporter twice (merge).
- Review page isolation: the restricted-role test of section 6.1.
- Invite gate: section 8 test list.

## Open questions for the owner

1. **A second moderator before the first public build.** One person cannot cover 24 hours
   every day for a public app with S1 categories. The `moderators` table already supports a
   second person. Recommendation: name a trusted second person who can act on S1 reports
   before the invite gate lifts. Nothing in the alpha needs this.

## Review history

- 2026-12-04: draft 1 written. No Codex round yet.
