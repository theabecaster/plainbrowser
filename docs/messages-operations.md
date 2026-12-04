# Messages: deletion, restore and operations

Status: spec, draft 1 (2026-12-04). Plan section 13, item 6.

## 1. Purpose

Say exactly what the server deletes, when, and how deleted data stays deleted after a database
restore. Say what backups exist, how to restore, how attachments are removed, and how the one
Go service on Railway is watched. The owner pays nothing extra without asking: every tool here
is free or already included.

## 2. Depends on

| Lane | Assumption |
|---|---|
| Wire (`messages-api.md`) | The unsend request names the bundle's client message id and lists the bundle's attachment ids in the clear (the server already knows each attachment's conversation and size). The event stream `hello` carries `epoch` (integer) and, after a restore, `restored_to` (time). Delete Account, leave, remove and block return success only after section 5 step 3. |
| Protocol | On a higher `epoch` than it stored, a client resets its acknowledgement cursors, relies on its own replay records (client id, kept 37 days) to drop duplicates, and resends its own bundles whose server acknowledgement time is after `restored_to`. A conversation's membership as the client holds it wins over a rolled-back server list. |
| Auth | Sessions are random tokens stored hashed. Invalidating all sessions at once is one statement. A revoked device cannot register again without the account key's signature, so a restore cannot revive it. |
| Moderation | Reports, sanctions, tombstones, invites and the owner alert channel behave as in `messages-moderation.md`. |

## 3. The data and where it lives

| Kind | Place | Deleted by |
|---|---|---|
| Account, handle, member number, identity, account key, device list | Postgres | Delete Account (4.2) |
| Devices, prekeys, push tokens, read positions, mutes | Postgres | Delete Account; device removal; token invalid from APNs |
| Sessions (hashed tokens) | Postgres | Sign out, Delete Account, 90-day sliding expiry (auth), all of them after a restore (6.6) |
| Conversations, members, membership versions | Postgres | Group leave and removal (4.3); the last member leaving (4.3) |
| Delivery queue rows (sealed envelopes), one per recipient device | Postgres | Acknowledgement; unsend (4.1); Delete Account; leave; 30 days |
| Sender replay records `(account, device, client id)` | Postgres | 37 days; Delete Account |
| Notification jobs | Postgres | Done and older than 24 hours; unsend; Delete Account; leave |
| Blocks, requests | Postgres | Unblock; Delete Account of either side |
| Attachments: row and object | Postgres, bucket | 4.5 and section 7 |
| Reports and evidence | Postgres | 90 days (moderation section 9) |
| Sanctions, tombstones, action log, audit rows | Postgres | Moderation section 9 |
| Invite codes | Postgres | Used, or 7 days after minting, then 30 days more |
| Rate buckets | Postgres | 48 hours |
| The deletion ledger | A second bucket | 35 days (section 5) |
| Application logs | Railway | Railway's retention; the service writes no message data (8.5) |

Never kept, anywhere: message text, card text, plaintext attachments, session tokens in the
clear, the IP address of a request in the application's own storage.

## 4. What is deleted, when

Every row of this section runs in one Postgres transaction. Object deletions that follow are
recorded in the same transaction in `pending_object_deletes` and done by the job of section 7.

### 4.1 Message unsend

The sender's request names the bundle's client id and its attachment ids. Allowed within 24
hours of the bundle's server time (plan); later: `409 too_late`.

In one transaction the server:

1. Deletes every undelivered queue row of that bundle, for every recipient device, and
   cancels that bundle's pending notification jobs.
2. Keeps the replay record (the same client id can never be reused for another bundle).
3. Queues the object deletions for the listed attachments, checked to belong to the sender and
   the same conversation.
4. Inserts the `control` unsend envelopes it was sent as ordinary queue rows.
5. Writes an `unsend` ledger entry (section 5).

Delivered copies are the clients' business (plan section 9). Acknowledged rows are already gone.

### 4.2 Delete Account

In one transaction, in this order:

1. If the account has a sanction on record, the tombstone is written first (moderation 7.5).
2. Sessions, devices, prekeys, push tokens, device list, account key, identity, read positions,
   mutes, blocks (both directions), requests, notification jobs.
3. Every queue row addressed to the account's devices, and every undelivered queue row it sent.
4. Its replay records.
5. Its memberships. The server emits an `account_deleted` event for each shared conversation
   (a hint; clients act per the protocol spec).
6. Its attachments: rows deleted, objects queued for deletion, including ones recipients have
   not yet fetched. Recipients see "No longer available".
7. Its invite codes; its unused invites are revoked.
8. The handle is held for 30 days and then freed. The member number is never reused.
9. The account's unreviewed reports about others stay (moderation 9). Reports about it stay
   until their 90 days.
10. A `delete_account` ledger entry (section 5).

Apple token revocation (5.1.1(v)) happens first, from the app's request, before step 1; if
Apple fails, the account still deletes and the server retries revocation from a job for 7 days.

### 4.3 Group leave, removal, last member

- Leave and admin removal: the member's queue rows for that conversation, notification jobs for
  it, its read position and mute for it are deleted; routing to it stops at once. A
  `member_remove` ledger entry. Messages the member already sent stay queued for the others.
  Attachments the member uploaded stay until their own 30 days (others need them).
- Last member gone: the conversation, its remaining queue rows, its attachments (objects
  queued) and its notification jobs are deleted in the same transaction.
- "Delete conversation" for a direct conversation, by one side: that side's queue rows, read
  position, mute and notification jobs for it are deleted. The other side keeps theirs.

### 4.4 Time-based expiries

All idempotent and rerun after a restore; none needs a ledger entry.

| What | Rule | Job |
|---|---|---|
| Unacknowledged queue rows | 30 days from insertion (plan) | `expire_queue`, every 10 minutes |
| Sender replay records | 37 days | `expire_replay`, daily |
| Notification jobs | Done and over 24 hours old | `expire_jobs`, hourly |
| Mutes | At their end time | read-time check; row removed daily |
| Sessions | 90-day sliding | `expire_sessions`, daily |
| Invite codes | 7 days after minting; row removed 30 days after | `expire_invites`, daily |
| Rate buckets | 48 hours | `expire_buckets`, hourly |
| Reports, action log, audit rows | Moderation section 9 | `expire_reports`, daily |
| Unfinalized staging uploads | 1 hour (plan) | `attachments`, section 7 |
| Final attachments | 30 days from finalize (plan) | `attachments`, section 7 |
| Ledger entries | 35 days | `expire_ledger`, daily |

### 4.5 Attachment expiry

An attachment's life is 30 days from finalize, regardless of reads. The row goes in the same
transaction that queues its object for deletion; section 7 removes the object.

## 5. The deletion ledger

Postgres point-in-time recovery returns the database to an earlier time. Anything deleted after
that time reappears. The ledger lives outside the database, so it survives a restore, and the
server replays it before it accepts traffic.

### 5.1 Where

A second storage bucket per environment (`ledger`, separate credentials, used by the service
only; the attachments job never touches it). Tiny objects, created and read, never edited.

### 5.2 Entries

Key: `ledger/<id>.json`, where `<id>` is a UUIDv7 (sorts by time). Body, UTF-8 JSON:

| Kind | Fields | Replay |
|---|---|---|
| `delete_account` | `account_id`, `at` | Run 4.2 steps 2 to 7 for that id (idempotent: nothing found, nothing done) |
| `unsend` | `sender_account_id`, `sender_device_id`, `client_id`, `attachment_ids`, `at` | Run 4.1 steps 1 and 3 |
| `member_remove` | `conversation_id`, `account_id`, `version`, `at` | Remove that member if the conversation's membership version is at most `version` |
| `block` | `blocker_id`, `blocked_id`, `on` (boolean), `at` | Apply in `id` order: the last entry for a pair wins |
| `sanction` | `account_id`, `kind` (`send_ban`, `ban`, `lift`), `until`, `at` | Apply in `id` order |

No message content, no handle, no names. Ids are random identifiers. The ledger is disclosed in
the privacy text: deleted ids are kept 35 days.

### 5.3 Write order (acknowledge after the ledger)

1. In the operation's transaction, insert the intended entry into `ledger_outbox`.
2. Commit.
3. Write the entry to the ledger bucket (a PUT, checked by the response).
4. Mark the outbox row sent.
5. Only now answer success to the client.

If step 3 fails, the operation answers `503 try_again` (it is already done; retrying repeats it
harmlessly because every step is idempotent), and a job drains the outbox on a 10-second timer
and at startup. So no success answer exists for a deletion that is not in the ledger. A crash
after 2 and before 3 loses the entry only if the database is also lost in the same seconds,
and the client never saw success, so it retries.

Latency: one PUT to the bucket. Operations that write ledger entries are rare (Delete Account,
unsend, leave, block, sanction) and never on the send path.

### 5.4 Replay at startup

Before the HTTP listener opens, the server:

1. Lists `ledger/` and reads every entry not in `ledger_applied(id)`.
2. Applies them in `id` order, one transaction per entry, recording `ledger_applied(id)`.
3. If any applied entry is older than 60 seconds, the database is behind the ledger. The server
   treats that as a restore (section 6.6 actions) even if nobody ran the runbook: it bumps the
   epoch and invalidates all sessions, and raises a PAGE alert.

Replay of 35 days of entries MUST finish within 60 seconds for 100,000 entries on the target
machine (a performance proof is part of the load proof). If it cannot, the server stays in
`restoring` (503 `maintenance` for everything except health) until done.

### 5.5 Retention and checks

Entries older than 35 days are deleted by `expire_ledger`. 35 days exceeds the database's
archive window by a margin: Railway keeps the last 4 weekly full backups, a window between
about 3 and 4 weeks. A weekly check job asserts that the oldest restorable point reported by
the archive is under 33 days; if it is not, a PAGE alert asks for the ledger retention to be
raised.

## 6. Backups, restore and retention

### 6.1 What exists

| Item | Detail |
|---|---|
| Postgres PITR | Enabled on `prod` and `dev`. Railway archives every WAL segment to a `Postgres-PITR` bucket with pgBackRest, a full backup every week, a differential every day, last 4 full backups kept: about 4 weeks. Restore always creates a new sibling service; cutover is manual ([docs](https://docs.railway.com/volumes/point-in-time-recovery)). There is no separate PITR fee: the archive bucket's storage and the database's upload egress are billed at normal rates |
| Railway volume backups | Not enabled. They would keep deleted data on their own schedule outside this spec |
| Attachment bucket | No backup, no versioning. A lost object is "No longer available"; the life is 30 days anyway |
| Ledger bucket | No backup. It is the authority for deletions; loss of it removes the restore guarantee, so an alert covers write failure (section 8) |
| Manual dumps | Forbidden in production. An emergency dump MUST be deleted within 24 hours and recorded in the incident note |

### 6.2 Retention summary

Postgres history about 4 weeks, ledger 35 days, reports 90 days (backups may hold a deleted
report up to about 4 weeks longer: plan section 9), attachments 30 days, queues 30 days.

### 6.3 When to restore

Restore only for data loss or corruption that cannot be fixed forward: a destructive migration,
a bad delete, disk loss. Not for a bad deploy (redeploy the last good one) and not for one
user's problem. A restore loses everything after the chosen time (6.7).

### 6.4 Procedure

Practice it on `dev` first (6.5).

1. **Stop the writes.** Set the service variable `PLAIN_MAINTENANCE=1`. The server answers 503
   `maintenance` to everything except `/healthz`. Clients back off per the wire spec.
2. **Pick the time `T`**: the last known good second, from the alert time and the logs. Earlier
   is safer and loses more.
3. **Restore.** Backups tab, choose `T`, Restore to this moment. Railway creates
   `<source>-restored-YYYYMMDD-HHMM`. The source keeps running and is untouched.
4. **Inspect the restored database** through a private connection: newest `created_at`
   in `queue`, the row counts, `ledger_applied` newest id. Confirm it looks like `T`.
5. **Cut over.** Change the service's database variable to the restored service. Enable PITR on
   the restored service now (it does not archive until enabled), and wait for its first base
   backup to finish before step 7.
6. **Clear the maintenance flag by redeploying the service with `PLAIN_MAINTENANCE` removed.**
   On start the server replays the ledger (5.4). It then bumps the epoch and invalidates all
   sessions (6.6) because the database is behind the ledger, runs `expire_*` and the
   attachment orphan sweep (7.3) once, and opens the listener.
7. **Verify** (6.8). Then watch the alerts for an hour.
8. **Retire the old service.** After the investigation, at most 7 days later, delete the old
   database service and its archive bucket. Until then it holds deleted data, and the privacy
   promise of "35 days" must still hold, so 7 days is a hard limit and the deadline goes in the
   incident note.

### 6.5 Drill

- Before phase 1 and then every 90 days, on `dev`: create accounts, send, unsend, leave a
  group, delete an account, wait for a new WAL segment, restore to a time before those
  actions, cut over, and run the checks of 6.8. A drill that fails blocks the next release.
- The drill's result and duration go in the commit message of the next ops change.
- The same scenario runs without Railway as an automated test (section 12).

### 6.6 What the server does after a restore

Triggered by 5.4 step 3, and by the runbook setting `PLAIN_RESTORED=1` for one start.

1. Replay the ledger.
2. Bump `epoch` (an integer kept in the database and in the ledger bucket as
   `meta/epoch.json`; the server uses the larger of the two, plus 1) and record `restored_to`.
3. Delete every session. Users sign in again with Apple or a passkey; their device keys are
   untouched. Reason: a session revoked after `T` would otherwise return.
4. Reset every device's queue counter to a new epoch (counters restart at 1; clients reset
   their cursors on the higher epoch, depending on the wire and protocol specs).
5. Raise a PAGE alert so the owner knows it happened.

### 6.7 What a restore costs users (accepted)

- Anything sent after `T` is gone from the server. Senders whose bundles the server does not
  know resend them (protocol); a bundle that cannot be resent shows "Not Delivered".
- An account created after `T` does not exist. Its owner signs up again; its handle may have
  been taken.
- A rejoin after a removal after `T` is lost; the member is re-added by an admin.
- The app says "Some recent messages may need to be sent again" on an epoch change. No
  other text.

### 6.8 Checks after a restore

Run as one server command, `plain-server verify-restore`, printing PASS or FAIL per line:

1. No account row whose id has a `delete_account` entry in the ledger.
2. No queue row whose `(sender, device, client id)` has an `unsend` entry.
3. No member row that a `member_remove` entry removes.
4. Every `block` and `sanction` entry's final state holds.
5. The epoch is higher than before and `restored_to` is `T` or later.
6. No session rows exist older than the restore.
7. `/readyz` is green and the job table shows every job ran.

## 7. The attachment-deletion job

### 7.1 Tables

`attachments(id, conversation_id, owner_account_id, size, sha256, object_name, state, created_at,
finalized_at, expires_at)`, `pending_object_deletes(object_name, bucket, queued_at, attempts,
last_error)`. `state` is `reserved`, `finalized` or `deleted`.

### 7.2 The loop

Runs every 10 minutes in the service (one goroutine, one lock in Postgres so a second
replica later never doubles it: `pg_try_advisory_lock`).

1. Reserved rows whose staging name is older than 1 hour: queue the staging object, delete the
   row, release the quota reservation.
2. Finalized rows with `expires_at <= now()`: set `state = deleted`, queue the object, in one
   transaction (this is the "time" half of 4.5).
3. Process `pending_object_deletes` in batches of 100: a DELETE per object. The S3 delete is
   idempotent; "not found" counts as done. Remove the queue row on success. On failure:
   `attempts += 1`, `last_error`, retry with backoff 1, 2, 5, 15, 60 minutes, then every hour.
4. Write the job's last run and the oldest pending delete's age to `job_runs`.

Quota (1 GB and 200 uploads a day per account, plan) uses the same rows: a deleted row does
not count against the quota, a reserved row does until released.

### 7.3 Orphan sweep

Daily, and once after a restore: list the attachments bucket (listing is a free operation),
and for every object with no matching row and a last-modified time over 2 hours old, queue it
for deletion. This clears objects uploaded after a restore point and objects whose deletion
the restore reversed. It never touches the ledger bucket. The sweep refuses to run if the list
returns more than 50 % of rows missing from the database (a sign the database is the wrong
one) and raises a PAGE alert instead.

### 7.4 Rules

- Object names are random and never reused, so a delayed delete can never remove a newer
  object.
- Deletion is checked: a daily sample of 20 expired attachments is looked up with a HEAD; any
  that still exists raises a WARN alert.
- An attachment whose row says `deleted` returns `404 gone` to a download request; the app
  shows "No longer available".

## 8. Monitoring and alerts

### 8.1 What exists, and what costs money

| Tool | Cost | Use |
|---|---|---|
| Railway deployment notifications (email and in-app) and webhooks | Included | Failed deploys, crashes, volume usage alerts |
| Railway Observability Monitors (CPU, RAM, disk, egress thresholds) | **Pro plan only, not free** | Not used. If the plan moves to Pro for size reasons, add CPU, RAM and disk monitors as a second line |
| An external uptime monitor, free tier, 5-minute checks, phone push and email | Free | Checks from outside Railway; this is the only alert that works when the whole service is down |
| The service's own checks (section 8.3), alerting the owner by push through APNs | Included | Everything inside |
| Railway's usage alert and hard usage limit (billing settings) | Included | Cost cap, set by the lead when the project is created |

The owner pays nothing extra without asking. The specific uptime provider is a choice for the
lead, constrained to a free tier with a phone push; no provider receives user data (the check
sends no credentials and reads only `/healthz` and `/readyz`).

### 8.2 Endpoints

| Path | Answers | Checks |
|---|---|---|
| `/healthz` | `200 ok` | The process is up and serving. No dependencies |
| `/readyz` | `200` or `503` with a JSON list of failing checks | Database answers in 500 ms; the ledger bucket is writable (a probe object, every 60 s, cached); the jobs of 8.3 are not stale; not in `restoring` or maintenance |

Railway's healthcheck path is `/readyz` (a deploy whose new instance is not ready never
replaces the old one; Railway checks only at deploy time). The external monitor checks both,
every 5 minutes; two failures in a row alert.

### 8.3 Signals, thresholds and who is alerted

There is one human: the owner. Two severities.

- **PAGE**: wake the owner. A push at any hour (time-sensitive), repeated every 30 minutes
  until the condition clears or the owner snoozes it on the page.
- **WARN**: no wake. Shown on the review page status view, and in one push at 09:00 local time
  if any WARN is open.

The service evaluates these every 30 seconds from its own counters and the database. The
alert text holds a code only ("queue_lag", "db_disk"), never user data. A PAGE or WARN is
suppressed for 30 minutes after it fires, per code.

| Code | Condition | Severity | First action |
|---|---|---|---|
| `down` | External monitor: `/healthz` or `/readyz` failed twice | PAGE | Open Railway logs and deploys; redeploy last good |
| `deploy_failed` | Railway deploy notification | WARN | Read the build log |
| `restart_loop` | 3 process starts in 10 minutes | PAGE | Logs; roll back |
| `http_5xx` | 5xx over 2 % of requests for 5 minutes, at least 50 requests | PAGE | Logs by route |
| `send_slow` | p99 of the send handler over 500 ms for 10 minutes | WARN | Database load |
| `queue_lag` | The oldest queue row for a device with an open stream is over 60 s old | PAGE | Stream registry, notify path |
| `notify_lag` | The oldest unclaimed notification job is over 60 s old (not counting jobs held on purpose) | WARN | APNs state |
| `apns_auth` | Any APNs `403` token error, or tokens failing at over 5 % for 10 minutes | PAGE | Check the key and the 50-minute renewal |
| `streams_zero` | Open streams fell from over 20 to 0 and `down` is not firing | WARN | A deploy, or a bug |
| `mem` | The Go heap plus runtime over 800 MB (the load proof's ceiling is under 1 GB) | WARN; PAGE at 1.2 GB | Heap profile |
| `goroutines` | Over 3 times the open streams plus 500 for 10 minutes | WARN | Leak |
| `db_conns` | Over 80 % of the connection limit for 5 minutes | WARN | Pool, long transactions |
| `db_disk` | `pg_database_size` over 70 % of `PLAIN_DB_VOLUME_BYTES` (a setting), and Railway's volume alert | WARN at 70 %, PAGE at 85 % | Raise the volume; look for growth |
| `archive_failing` | `pg_stat_archiver` shows `last_failed_time` after `last_archived_time`, or `failed_count` grew, or no archive in 30 minutes while writes continue | PAGE after 60 minutes | Archiver health in the Backups tab; restores are at risk |
| `backup_old` | The newest full backup is over 8 days old (Backups tab, weekly check by hand; also by `railway postgres pitr` output where available) | WARN | Same |
| `ledger_stuck` | The oldest `ledger_outbox` row is over 60 s old, or the bucket probe failed 3 times | PAGE | Bucket credentials; until fixed, deletes answer `503` |
| `job_stale` | Any job's last success is over 3 times its interval | WARN; PAGE for `attachments` and `ledger` | Logs of that job |
| `delete_backlog` | The oldest `pending_object_deletes` row is over 1 hour old | WARN; PAGE at 24 hours | Bucket errors |
| `bucket_size` | Attachment bytes over the monthly size budget (a setting; default 100 GB) | WARN | Check limits and quota |
| `reports_due` | A report open 20 hours; an S1 report unopened for 2 hours | PAGE | Open the queue |
| `invites_paused` | Redeeming paused by the attempt limit | WARN | Abuse check |
| `restored` | A restore detected (5.4) | PAGE | Run 6.8 |
| `cost` | Railway's usage alert (billing email) | WARN | Check usage |

### 8.4 Who is alerted, and the blind spot

The owner's devices get service pushes through the same APNs path users use. If the whole
service or APNs is down, no service push arrives. That is why `down` comes from the external
monitor, which emails and pushes by itself, and why Railway's own deploy and crash emails also
go to the owner. Two independent paths, neither paid.

The `dev` project's alerts are all WARN.

### 8.5 Logs

Structured, one line per request: time, route template (never the raw path with ids), status,
duration, an opaque request id, an error code. No bodies, no tokens, no handles, no account
ids in routes or errors, no addresses beyond what Railway's edge keeps. A test sends a request
with a sentinel token and body and asserts neither appears in any log line.

### 8.6 Runbook

A short `docs/messages-runbook.md` is not written in phase 0. The "first action" column above
and section 6.4 are the runbook until phase 1, when the lead moves them.

## 9. Failure handling

| Failure | Behavior |
|---|---|
| The ledger bucket is down | Delete Account, unsend, leave, block and sanction answer `503 try_again`; sending and receiving go on; `ledger_stuck` pages |
| The attachments bucket is down | Reserve and finalize answer `503`; the delete backlog grows and drains later; `delete_backlog` warns |
| The database is down | `/readyz` 503; streams close; clients back off; `down` pages |
| A restore is half done | The server stays in `restoring` until the replay ends; never listens |
| The ledger replay fails on an entry | The server logs the id, skips it for this run, stays in `restoring`, pages. A poison entry is fixed by hand and logged |
| The owner's push is rejected | The page's status view is the truth; WARN digest next morning; the external monitor is separate |
| Two replicas (later) | Jobs use advisory locks; the replay runs under a lock; the first to hold it replays |

## 10. Limits

| Quantity | Value |
|---|---|
| Ledger retention | 35 days |
| Ledger entries replayable in time | 100,000 within 60 s |
| Ledger outbox drain | Every 10 s; alert at 60 s |
| Attachment job | Every 10 minutes; batch 100; backoff 1, 2, 5, 15, 60 minutes, hourly |
| Staging objects | 1 hour; final objects 30 days |
| Orphan sweep | Daily; objects older than 2 hours; refuses at over 50 % missing |
| Old database after a restore | Deleted within 7 days |
| Restore drill | Every 90 days |
| Session loss on restore | All |
| Alert evaluation | Every 30 s; suppress 30 min per code; PAGE repeats every 30 min |

## 11. Privacy text this spec requires

- Deleted account ids are kept 35 days in a deletion list, and backups of the database may hold
  deleted data for about 4 weeks.
- A restore signs everyone out.
- Reports: moderation section 9.

## 12. Fixtures and tests

- **Ledger fixtures**: one JSON file per entry kind, as in 5.2, shared by the Go tests.
- **The restore test (automated).** Using a Postgres test database and a fake bucket:
  create accounts A, B, a group G and an attachment; take a copy `S` of the database; then
  unsend a bundle, delete A, remove B from G, block, ban a third account, expire an attachment;
  replace the database with `S` (the "restore"); start the server; assert every check of 6.8,
  the epoch, the empty sessions table, and the attachment job removing the reappeared object.
- **Write order**: kill the server after the commit and before the ledger PUT; on restart the
  outbox drains and the client's retry returns success; with the database also replaced by `S`
  in that window, the client's retry repeats the deletion.
- **Idempotence**: every replay entry applied twice yields the same state.
- **Attachment job**: expiry at the exact second; a failing delete retries with backoff; a
  "not found" counts as done; the sweep removes an orphan and refuses at 50 %.
- **Alerts**: each code of 8.3 fires at its threshold and not below, with a fake clock; the
  suppression and repeat rules.
- **Log test**: 8.5.
- **Deletion tests**: 4.1 to 4.3 each as before-and-after row counts per table.

## Open questions for the owner

None. Two items go to the lead as account steps (not product decisions): set Railway's usage
alert and a hard usage limit at project creation, and pick the free uptime provider.

## Review history

- 2026-12-04: draft 1 written. No Codex round yet.
