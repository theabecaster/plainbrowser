# Messages: deletion, restore and operations

Status: spec, draft 2 (2026-12-04). Plan section 13, item 6.

## 1. Purpose

Say exactly what the server deletes and when, and how deleted data stays deleted after a
database restore. Say what backups exist, how to restore, how attachments are removed, and how
the one Go service on Railway is watched. The owner pays nothing extra without asking: every
tool here is free or already included.

## 2. Depends on

| Lane | Assumption |
|---|---|
| Wire (`messages-api.md`) | A send names the bundle's attachment ids in the clear, and the server records them against the bundle; unsend derives its deletion set from that record, never from the request. Every state-changing call named here carries an `op_id` (UUIDv7, stable across retries), and Delete Account has a status call a `deleting` account's session may still make. Queue numbers, conversation `seq`, read positions, push payload fields (`s`, `rs`, fetch hints) and acknowledgements are qualified by `epoch` and compared as `(epoch, n)` lexicographically. The event stream `hello` carries `epoch` and `restored_to`. An acknowledgement with an old epoch is refused `409 epoch`. Presigned download URLs live at most 5 minutes and never past the attachment's `expires_at`. |
| Protocol | On a higher `epoch` than it stored, a client resets its cursors to `(new epoch, 0)`, drops duplicates with its own replay records (client id, 37 days), re-reports its read positions as `(epoch, seq)` pairs, and recovers its own sends in two steps: it asks the server which of its client ids after `restored_to` are known (`known`/`unknown`), and for each `unknown` one it sends a **new** bundle with the same client id, sealed only to the devices that were members when the message was first sent (so nobody who joined later receives old history). A `known` id is never resent, so the exactly-once hash rule is not violated. It also resends unsend controls from its local unsend log. For this it keeps, 37 days after sending, the message, its recipient list and the unsend log. Membership: a client never imposes its own list; it re-submits, in order, the signed membership controls after the server's rolled-back version, as ordinary `control` sends by their original signers (idempotent by client id), and the server accepts only a valid signed chain. A restore signs users out of sessions only; device keys stay. |
| Auth | Sessions are random tokens stored hashed. A revoked device cannot register again without the account key's signature. Device revocation is a signed list version; section 5 adds a ledger entry for it. |
| Moderation | Reports, sanctions, tombstones, pending cases, invites, the owner channel and the report-evidence copies behave as in `messages-moderation.md`. Its `sanction_version` and report retention rules are used here. |
| Notifications | The unread count and the badge come from the notification design; this spec keeps the index it needs: `seq_index(conversation, epoch, seq, sender, notify_class, created_at)`, no content, kept 37 days, deleted with unsend (the matching row), leave, conversation delete and Delete Account. Tables `read_positions`, `push_rows`, `push_jobs`, `mutes`, `visible` (`messages-notifications.md` 10). This spec supplies their deletion and restore rules (4.6, 6.6). |

## 3. The data and where it lives

| Kind | Place | Deleted by |
|---|---|---|
| Account row, handle, member number, identity, account key, device list and its history | Postgres | Delete Account (4.2); list history 60 days after superseded |
| Devices, prekeys, push tokens, read positions | Postgres | Delete Account; device revocation (4.7); token refused by APNs |
| Sessions (hashed tokens) | Postgres | Sign out, Delete Account, 90-day sliding expiry (auth), all of them after a restore (6.6) |
| Conversations, members, membership versions, membership history | Postgres | Leave and removal (4.3); the last member leaving; history 60 days after superseded |
| Delivery queue rows (sealed envelopes), one per recipient device | Postgres | Acknowledgement; unsend (4.1); Delete Account; leave; 30 days |
| Sender replay records `(account, device, client id)`, including `unsent` marks | Postgres | 37 days; Delete Account |
| `read_positions`, `push_rows`, `push_jobs`, `visible`, `mutes` | Postgres | 4.6 |
| Blocks, `block_pairs`, requests | Postgres | Unblock; Delete Account of either side |
| Attachments: row and object | Postgres, bucket | 4.5 and section 7 |
| Reports, evidence, evidence attachment copies | Postgres, bucket | 90 days (moderation 9). Report evidence is the one place message text is kept |
| Sanctions, tombstones, pending cases, action log, audit rows | Postgres | Moderation 9 |
| Invite codes | Postgres | Used, or 7 days after minting, then 30 days more |
| Rate buckets, upload counters | Postgres | 48 hours; 7 days |
| The deletion ledger | A second bucket | 35 days (section 5) |
| Application logs | Railway | Railway's retention; the service writes no message data (8.6) |

Never kept anywhere, report evidence apart: message text, card text, plaintext attachments,
session tokens in the clear, and request addresses in the application's own storage.

## 4. What is deleted, when

Each numbered list below is one **routine**, a Go function. The live path and the ledger replay
call the same function, so they cannot drift. A routine is idempotent: run twice, same state.
Object deletions that follow a routine are recorded in `pending_object_deletes` in the same
transaction and done by the job of section 7.

### 4.1 Message unsend (`Unsend(sender, device, client_id)`)

Allowed within 24 hours of the bundle's server time (plan); later `409 too_late`. Idempotent on
`(sender, device, client_id)`: a retry returns the first outcome and adds no second control.

In one transaction:

1. Mark the replay record `unsent`. A later send of the same client id is refused `409 unsent`.
   This also protects a message the restore dropped: the mark is replayed (5.2), so a stale
   retry cannot recreate it.
2. Delete every undelivered queue row of the bundle, for every recipient device, and the
   bundle's pending `push_jobs`.
3. Set `state = deleted` on every attachment bound to that bundle (derived from the server's
   own record, not from the request; the binding is made at send under a unique constraint,
   section 7.1) and queue their objects. A presigned URL already
   issued can still fetch for up to 5 minutes (accepted: the bucket cannot revoke one).
4. Insert the `control` unsend envelopes it was sent as ordinary queue rows.
5. Insert the ledger outbox entry and `ledger_applied(id)` (5.3).

Delivered copies are the clients' business (plan section 9).

### 4.2 Delete Account (`DeleteAccount(account)`)

Two phases, so a ledger failure cannot strand an account and a restore between phases cannot
skip one.

**Phase 1** (the request; the session is valid):
1. Take `FOR UPDATE` on the account row and set `accounts.state = deleting`. Every other
   authenticated write (send, device registration, attachment reserve and finalize, group
   change) takes `FOR SHARE` on its own account row and re-reads `state` in its transaction, so
   a request authorized before the deletion either commits first (and phase 2 removes what it
   made) or sees `deleting` and is refused. Tests cover both commit orders. From this commit every request of the account and every
   route to it is refused as if the account did not exist, **except** the account's own status
   and retry call for this `op_id`, which still authenticates with the session. The device
   stream is closed.
2. If the account has a sanction on record or an open incident, write the tombstone or the
   pending case (moderation 7.5) now.
3. Insert the `delete_account` outbox entry (carrying the tombstone or pending case, 5.2);
   commit; write it to the ledger (5.3); mark it `published`; answer success. If the write fails
   the answer is `503 try_again` and the client retries with the same `op_id`. The request
   carries a client-generated `receipt_secret`; the server stores its hash in
   `deletion_receipts(op_id, receipt_hash, done_at)` kept 7 days.

**Phase 2** (within 60 seconds of publication, or `job_stale` warns) runs only for accounts whose entry is `published`. The session is deleted in it, so
a client that lost the phase 1 answer asks `GET /account/delete/<op_id>` with the
`receipt_secret` instead of a session; the answer is the original result for 7 days. A job runs it within 60 seconds (the scheduler tick); every startup runs it
synchronously, before the verification of 6.8, for any `deleting` account:
4. Sessions, devices, prekeys, push tokens, device list and its history, account key, identity,
   read positions, mutes, `visible`, `push_rows`, `push_jobs`, blocks and `block_pairs` rows
   (both directions), requests.
5. Every queue row addressed to its devices and every undelivered queue row it sent; its replay
   records.
6. Memberships: `RemoveMember` (4.3) for each conversation; `account_deleted` events go out as a
   hint (clients act per the protocol spec).
7. Its attachments: rows set `deleted`, objects queued, including ones recipients have not yet
   fetched; recipients see "No longer available". Its unused invite codes.
8. The account row. The handle is held for 30 days, then freed. Member numbers come from an
   allocator whose high-water mark is kept in the ledger bucket (`meta/member_no.json`),
   advanced in blocks of 100 *before* the numbers are used, so a restore cannot reissue one; a
   number is never reused. Then, in the same transaction, `ledger_applied(id)` is inserted: **applied means
   finished**. An entry whose phase 2 did not finish is not in `ledger_applied`, so a restore
   between the phases replays it.
9. Reports it filed, and reports about it, stay until their own 90 days.

Apple token revocation (5.1.1(v)) is the app's first request, before phase 1. If Apple fails,
the account still deletes and a job retries the revocation for 7 days.

### 4.3 Group leave, removal, last member (`RemoveMember(conversation, account)`)

In one transaction: delete the member's queue rows for that conversation, its `push_jobs`,
`push_rows`, `visible`, read position and mute for it; end routing to it; if it was the last
member, delete the conversation, its remaining queue rows, its attachments (objects queued) and
its `push_jobs`. Messages the member already sent stay queued for the others; attachments it
uploaded stay until their own 30 days. A `member_remove` ledger entry.

"Delete conversation" for a direct conversation, by one side, runs `DropConversationFor(account,
conversation)`: that side's queue rows, `push_*`, `visible`, read position and mute for it. The
other side keeps theirs. A `conversation_delete` ledger entry.

### 4.4 Time-based expiries

All idempotent and rerun after a restore; none needs a ledger entry. Scheduling: one scheduler
goroutine wakes every 60 seconds and runs each job when its `next_run_at` is due.

| What | Rule | Job and interval |
|---|---|---|
| Unacknowledged queue rows | 30 days from insertion (plan) | `expire_queue`, 10 min |
| Sender replay records | 37 days (the `unsent` marks too) | `expire_replay`, daily |
| `push_jobs` | Done and over 24 hours old | `expire_jobs`, hourly |
| `visible` | At `expires_at` | `expire_visible`, every scheduler tick |
| Mutes | At their end time (checked on read); row removed | daily |
| Sessions | 90-day sliding | `expire_sessions`, daily |
| Invite codes | 7 days after minting; row removed 30 days after | `expire_invites`, daily |
| Rate buckets, upload counters | 48 hours; 7 days | `expire_buckets`, hourly |
| Device-list and membership history | 60 days after superseded | `expire_history`, daily |
| Reports, evidence copies, action log, audit rows | Moderation 9 | `expire_reports`, daily |
| Attachment rows marked `deleted` | 7 days after deletion | `attachments`, every scheduler tick (60 s) |
| Ledger entries | 35 days, and only when the gate of 5.5 allows | `expire_ledger`, daily |

### 4.5 Attachment expiry

An attachment's life is 30 days from finalize, regardless of reads (plan). Finalize sets
`expires_at = finalized_at + 30 days` in the same transaction that creates the row, under a row
lock. A download is allowed only if `expires_at > now()` at read time, so an object cannot be
fetched after its life ends even if the job has not run yet. The job (section 7) then removes
the object.

### 4.6 Notification state

| Table | Deleted |
|---|---|
| `read_positions` | Device revoked; account leaves the conversation; Delete Account; truncated by a restore (6.6) |
| `push_rows`, `visible` | The same events; `visible` also at expiry; truncated by a restore |
| `push_jobs` | The same events; unsend of its bundle; 24 hours after done; truncated by a restore |
| `mutes` | End time; Delete Account; account leaves the conversation |

**Fencing.** A worker claims a job in a transaction, and immediately before it calls APNs it
re-reads, in a second short transaction, that the job's bundle is not unsent, the device and
account are not revoked or `deleting`, the sender is not blocked or sanctioned against this
recipient, and the job still exists, the conversation is not muted for this alert class, and
no read position covers it. If any check fails it drops the job. There is no database
lock across the APNs call (a lock held over a network call would stall the queue), so a
deletion that commits after the last check and before APNs accepts the push is a **residual
race**, at most one APNs round trip wide. The push may go; the clear push of the notification
design removes it where Apple grants the entitlement, and otherwise the row clears when the app
next opens. Accepted limit, with the notification design's own limits: a clear can arrive
before its alert, and the extension, which is stateless, falls back to the generic "New
message" and the app reconciles at next open. Tests: clear before alert, and extension failure.

### 4.7 Device revocation (`RevokeDevice(account, device)`)

Deletes the device's sessions, prekeys, push token, queue rows, read positions, `push_*` and
`visible`, and closes its stream. A `device_revoke` ledger entry carries the account, device and
the device-list version that removed it.

## 5. The deletion ledger

Postgres point-in-time recovery returns the database to an earlier time; anything deleted since
reappears. The ledger lives outside the database, so it survives, and the server replays it
before it serves traffic.

### 5.1 Where

A second storage bucket per environment, `ledger`, with its own credentials used by the
service only. The attachments job never lists or writes it. Tiny objects, created and read,
never edited.

### 5.2 Entries

Key `ledger/<id>.json`, `<id>` a UUIDv7. Body UTF-8 JSON with `v` (schema version, 1), `kind`,
`at` (the server time of the operation) and, for ordered kinds, `version`. No message content.
Entries hold random ids; `delete_account` holds the handle for its 30-day hold. Each entry
carries everything replay needs, because the rows it refers to may not exist in a restored
database. Fixtures give one valid and one invalid example per kind.

| Kind | Fields | Replay |
|---|---|---|
| `delete_account` | `account_id`, `handle`, `pending_case` or `tombstone` (the hashes, handle, rule number, incident id and expiry of moderation 7.5, if any) | `DeleteAccount` phase 1 effects and phase 2; the handle hold; writes the tombstone or pending case |
| `unsend` | `sender_account_id`, `sender_device_id`, `client_id`, `attachment_ids` (as derived at the time) | `Unsend` steps 1 to 3 (the mark, the row deletes, the attachments `deleted`), even if the original send was after `T` |
| `member_remove` | `conversation_id`, `account_id`, `membership_version` | `RemoveMember` for queue rows and notification state created at or before `at`; membership state only if the conversation's version is at most `membership_version` |
| `conversation_delete` | `account_id`, `conversation_id` | `DropConversationFor` for rows created at or before `at` |
| `device_revoke` | `account_id`, `device_id`, `list_version`, `signed_list` (the signed device list that removed it, base64) | `RevokeDevice`; installs `signed_list` as the account's device list if the database holds a lower version |
| `legal_hold` | `incident_id`, `on`, `version`, `object_names` | Recreates the evidence rows' hold flag; the sweep spares held objects |
| `block` | `blocker_id`, `blocked_id`, `on`, `version` | Destructive effect, then final state (below) |
| `sanction` | `account_id`, `kind` (`send_ban`, `ban`, `lift`), `until`, `version`, `tombstone` (for a ban) | Destructive effect, then final state (below) |

**Cutoffs.** A destructive replay deletes only rows created at or before the entry's `at`, so a
later rejoin, new conversation traffic or unblock is not undone. `at` is the database host's
`clock_timestamp()`. A backward step of the clock could put an old row after the cutoff, so
startup refuses to leave `booting` if the system time is more than 60 seconds behind the last
tick time (`clock_behind`, PAGE). Accepted limit: a step smaller than that can resurrect a row
created in the same minute.

**Ordering.** The ledger id is not an order of operations. Ordered kinds carry a per-subject
`version` assigned under the subject's row lock (moderation 4.1, 7.2). Replay sorts each subject's
entries by `version`, applies **every** entry's destructive effect (a block followed by an
unblock still deletes the rows the block deleted), and sets the final policy state from the
highest `version`. A clock stepping back cannot flip the final state.

### 5.3 Write order (acknowledge after the ledger)

1. In the operation's transaction, insert the entry into `ledger_outbox`. For an operation that
   finishes in this transaction (everything except Delete Account), also insert
   `ledger_applied(id)`.
2. Commit.
3. Write the entry to the ledger bucket and check the response.
4. Mark the outbox row `published`.
5. Only now answer success to the client.

If step 3 fails the operation answers `503 try_again`. Retrying with the same `op_id` repeats
steps 3 to 5 for the same entry and never inserts a second one. A job drains the outbox every
10 seconds and at startup. A crash after 2 and before 3 loses an entry only if the database is
also lost in those seconds, and the client has not seen success.

Only Delete Account, unsend, leave, conversation delete, device revoke, block and sanction
write entries. None is on the send path.

### 5.4 Startup, and detecting a restore

The process has one state machine: `booting`, `replaying`, `verifying`, `serving`. `/healthz`
and `/readyz` are answered in every state by a separate small listener, and the alert
evaluator (8.3) runs from `booting` on, so a stuck recovery pages. The API listener and the
workers start only in `serving`. Recovery tasks run synchronously inside the earlier states:
the outbox drain, unfinished Delete Account phase 2, the expiry jobs once, the sweep once. With
the ledger bucket unreachable the process stays in `booting` and pages `ledger_stuck`.

1. `booting`: read the ledger bucket's entry list and manifests (5.5), `meta/tick.json`, and the
   database's `restores`, `ledger_applied` and tick.
2. **A restore is declared** if any of these holds: the runbook set a `PLAIN_RESTORE_ID` not in
   `restores` (**mandatory in every supported recovery**, the primary signal); any ledger entry
   is not in `ledger_applied` and is not an unfinished Delete Account phase 2; or the bucket's
   tick is above the database's. The last two are safety nets for a restore done without the
   runbook. They can also fire falsely, which costs a harmless epoch bump and sign-out. A
   rollback within one tick with no entry and no runbook id is the one case this cannot see;
   that is why the id is mandatory.
3. `replaying`, in this order, only on a declared restore: the actions of 6.6, then every
   unapplied entry in `id` order (ordered kinds as in 5.2), then every unfinished Delete Account
   phase 2, synchronously. Then insert the `restores` row.
4. An ordinary restart does none of step 3, except finishing unfinished phase 2 accounts, and
   never signs anyone out or bumps the epoch.
5. `verifying`: after a declared restore, `VerifyRestore` checks 1 to 7 of 6.8; on an ordinary
   start, only check 1 (nothing left `deleting`). First boot of a new environment and every
   ordinary restart therefore pass. FAIL keeps the process in `verifying` and
   raises `restored` (PAGE). PASS moves to `serving`, then the `restored` alert becomes a WARN
   (`restored_notice`) that the owner clears on the page.
6. Tick order: the service increments the database tick first and commits, then writes the same
   value to the bucket. A crash between the writes leaves the bucket at or below the database,
   which is never read as a restore.

The replay budget: 100,000 entries (70 % `block` and `sanction`, 30 % deletions), listed at
200 ms per page of 1,000 keys (about 20 s) and read with 64 in parallel at 25 ms each (about
39 s), in 120 seconds on the production machine size. The load proof (plan section 14) pins and
records the machine and latencies. A replay past its budget is still correct: the process stays
`replaying` until it ends.

### 5.5 Retention and completeness

Entries are deleted by `expire_ledger` after 35 days, but only when the gate below allows it.
Railway keeps the last 4 weekly full backups, so the oldest restorable point is 21 to 28 days old
([docs](https://docs.railway.com/volumes/point-in-time-recovery)).

**Gate.** The page's `restore_sources` table lists every source a restore could use: the live
database's archive (oldest restorable date) and every retired database service with its
delete-by date. The owner updates it at the weekly check and at every cutover. `expire_ledger`
deletes an entry only if all of these hold, and does nothing otherwise (it fails closed):

- the table was updated in the last 8 days;
- no source's oldest date is more than 33 days old, or older than the entry's age minus 2 days;
- no restore is in progress (runbook step 1 to step 8).

`ledger_outbox`, `ledger_applied` and `ledger_head` rows follow their entry's life. When the
gate holds entries back, the privacy text's "35 days" becomes "about 35 days, longer while a
restore is in progress". A retired database service is deleted within 3 days of cutover. An unretired one raises
`ledger_gate` (WARN, then PAGE after its delete-by date).

**Completeness.** Each day a job writes `manifest/<utc-day>.json` for the previous day, once
the outbox holds no unpublished entry with `at` in that day (so no late entry can fall into a
sealed day): every entry id and its SHA-256, and the SHA-256 of the previous day's manifest. The
chain proves nothing was dropped from a finished day. Its head hash is also stored in the
database (`ledger_head`), so an attacker or an accident has to damage both stores. The current,
unsealed day is checked against the database: every `ledger_applied` id and outbox id of the
last 34 days must have its object (entries 34 days old or more are skipped, so a legitimate
expiry cannot trigger `ledger_gap`). Accepted limit: the newest entries since the last sealed
day are protected by the database comparison only. The
startup of 5.4 verifies the chain over the last 35 days. A broken chain stops the process in
`verifying` with `ledger_gap` (PAGE) until the owner accepts the named day with `plain-server
accept-gap <day>`, which is logged. A restore with an unprovable ledger is refused by default.

## 6. Backups, restore and retention

### 6.1 What exists

| Item | Detail |
|---|---|
| Postgres PITR | Enabled on `prod` and `dev`. Railway archives every WAL segment to a `Postgres-PITR` bucket with pgBackRest: a full backup every week, a differential every day, the last 4 fulls kept, about 4 weeks. A restore always creates a new sibling service and cutover is manual ([docs](https://docs.railway.com/volumes/point-in-time-recovery)). No separate fee: the archive bucket's storage and the database's upload egress are billed at normal rates, a few GB of compressed logs a day under steady load, nothing at alpha scale |
| Railway volume backups | Not enabled. They would keep deleted data outside this spec |
| Attachment bucket | No backup, no versioning; the life is 30 days anyway |
| Ledger bucket | No backup. It is the authority for deletions; `ledger_gap` and `ledger_stuck` cover its loss |
| Manual dumps | Forbidden in production. An emergency dump must be listed in the incident note with its host and path, and deleted within 24 hours, checked by `ls` and written down |

### 6.2 Retention summary

Postgres history about 4 weeks, ledger 35 days, reports 90 days (a deleted report may remain in
the database history up to about 4 weeks longer, plan section 9), attachments 30 days, queues 30
days.

### 6.3 When to restore

Only for data loss or corruption that cannot be fixed forward: a destructive migration, a bad
delete, disk loss. Not for a bad deploy (redeploy the last good one) and not for one user's
problem.

### 6.4 Procedure

Rehearse on `dev` first (6.5). Writer fencing is by removal: the old process must be gone
before the new database is attached.

1. **Fence.** In the Railway dashboard remove the service's active deployment (or run
   `railway down`). Confirm `/healthz` fails from outside and the logs show no more requests:
   the old writer, its streams and its workers are gone. Set `PLAIN_RESTORE_ID` to a fresh UUID
   on the service. Do not redeploy yet. Record the restore with the offline command
   `plain-server restore-sources add` (the service is down; the page is not used here).
2. **Pick `T`**, the last known good second, from the alert time and the logs. Earlier is safer
   and loses more.
3. **Restore.** Backups tab, choose `T`, Restore to this moment. Railway creates
   `<source>-restored-YYYYMMDD-HHMM`. The source keeps its data, untouched.
4. **Inspect** the restored database through a private connection: the newest `created_at` in
   `queue`, the row counts, the newest `ledger_applied` id, the `tick`. It must look like `T`.
5. **Cut over.** Point the service's database variable at the restored service. Enable PITR
   on the restored service (it does not archive until enabled) and let its first base backup
   finish.
6. **Start.** Redeploy the service. Railway's deploy healthcheck is `/healthz`, answered by the
   separate listener in every state. The process runs the state machine of 5.4 and the actions
   of 6.6; the API listener opens only in `serving`, after the checks pass. If a check fails it
   stays in `verifying` and raises `restored` (PAGE). If the orphan sweep refuses afterwards,
   run `plain-server sweep --dry-run`, read it, and run the sweep with the printed hash (7.4).
7. **Watch** the alerts for an hour, and clear `restored_notice`. `PLAIN_RESTORE_ID` stays set;
   the `restores` table makes a second start with the same id a no-op.
8. **Retire** the old database service and its archive bucket within 3 days of the cutover,
   record both in `restore_sources`, and write the deadline in the incident note.

### 6.5 Drill

- Before phase 1 and every 90 days, on `dev`: create accounts, send, unsend, leave a group,
  revoke a device, delete an account, ban another, wait for a WAL segment, restore to a time
  before those actions, cut over, and run 6.8. A drill that fails blocks the next release.
- The result and duration go in the commit message of the next ops change.
- The same scenario runs without Railway as an automated test (section 12).

### 6.6 What the server does on a restore

In `replaying`, in one transaction:

1. **Epoch.** `new = max(database epoch, bucket epoch) + 1`. Write `meta/epoch.json` to the
   ledger bucket first, then the database row in the transaction. A crash between them is
   harmless: the next start takes the max again, so the epoch only grows.
2. **`restored_to`** = the database's own last tick time (at most a minute before the true
   state of the database, so clients resend slightly too much, never too little).
3. **Queue.** There are two epochs. A restored queue row keeps its number and gets the new
   **queue epoch** (delivery cursors are `(queue epoch, n)`; each device's counter continues
   above its largest stored number; an acknowledgement with an old queue epoch is refused). A
   message keeps its original **seq epoch**: restored messages stay `(1, seq)`.
4. **Conversations.** `last_seq` continues in the new seq epoch. Order is `(seq epoch, seq)`, so
   a read position `(1, 150)` re-reported after a restore to `(1, 100)` covers restored messages
   up to `(1, 100)` and never new ones `(2, 101)` to `(2, 150)`; a previously read, surviving
   message does not become unread. **Membership versions are not epoch-qualified**: they are
   signed by clients and keep their meaning across a restore; only delivery numbers change.
5. **Truncate** `read_positions`, `push_rows`, `push_jobs`, `visible`. Clients re-report their
   read positions; the badge is recounted from those. No restored job can repeat a sound that
   already played. A delayed push of the old epoch carries its old epoch, which the client
   orders below the new one.
6. **Sessions.** Delete every session. Users sign in again with Apple or a passkey; device keys
   are untouched.
7. After the transaction and the replay of entries: the orphan sweep (7.4) and every `expire_*`
   job run once.
8. **Alert** `restored` (PAGE).

### 6.7 What a restore costs users (accepted)

- Anything sent after `T` is gone from the server. A sender's device resends its own bundles
  and unsend controls acknowledged after `restored_to` (protocol); a bundle that cannot be
  resent shows "Not Delivered".
- An unsend control queued for a device and not yet delivered is lost; the sender's device
  resends it from its unsend log (protocol). If that device is gone too, the recipient keeps the
  message. The privacy text says unsend is best effort.
- An account created after `T` does not exist; its owner signs up again; the handle may have
  been taken.
- A membership change after `T` returns by clients re-submitting their signed controls
  (protocol); one that no client can re-submit is lost, and an admin repeats it.
- The app shows "Some recent messages may need to be sent again" on an epoch change.

### 6.8 Checks after a restore

`VerifyRestore` runs in `verifying` (5.4) and by hand as `plain-server verify-restore`. PASS or
FAIL per line:

1. No account row has a `delete_account` entry in the ledger; none is `deleting`.
2. No queue row for a bundle with an `unsend` entry; the `unsent` marks exist.
3. No member row that a `member_remove` entry removes (at its cutoff); none that
   `conversation_delete` removes.
4. No device of a `device_revoke` entry exists, with queue rows, tokens or read positions.
5. The final state of every `block` and `sanction` entry holds.
6. The epoch is above the previous one; `restored_to` is set.
7. No session rows older than the restore; the four notification tables hold nothing older than
   the restore.

After `serving`, a post-start check (8) confirms `/readyz` is `ok` and every job's `last_ok_at`
is newer than the start; it reports to the Status view and is not a gate.

## 7. The attachment-deletion job

### 7.1 Tables

`attachments(id, conversation_id, owner_account_id, bundle_client_id, size, sha256,
object_name, state, created_at, finalized_at, expires_at, deleted_at)` with `state` `reserved`,
`finalized`, `deleted`. `bundle_client_id` is filled when the bundle that carries the attachment
is sent (wire).

**Binding.** When a bundle is sent, each attachment it names is validated and bound in the same
transaction: `state = finalized`, `owner_account_id` is the sender, `conversation_id` matches the
bundle's conversation, and `bundle_client_id` is null; then it is set, under a unique
constraint, so an attachment belongs to exactly one bundle. A foreign, unfinalized, already
bound or wrong-conversation id refuses the send (`409 attachment_invalid`). Tests: a foreign
id, and two concurrent bundles claiming one attachment (one wins). `pending_object_deletes(object_name, bucket, queued_at, attempts, next_attempt_at,
last_error)`. `upload_counters(account, utc_day, uploads, bytes)`.

### 7.2 Quota

The daily quota (1 GB and 200 uploads, plan) counts **consumption**, not live rows:
`upload_counters` is incremented in the reserve transaction, by the reserved size, for the UTC
day, and never decremented. Unsending, expiring or deleting an attachment does not refund it,
so a loop of upload and unsend cannot exceed the quota. A reservation that never finalizes also
stays counted. The counter's day is the UTC date of the reserve.

### 7.3 The loop

One goroutine in the service, under `pg_try_advisory_lock`, so a second replica later never
doubles it. Each pass (every 60 seconds):

1. Reserved rows whose staging name is older than 1 hour: queue the staging object, delete the
   row. (The consumed quota stays.)
2. Finalized rows with `expires_at <= now()`: `UPDATE ... SET state = 'deleted', deleted_at =
   now() WHERE state = 'finalized' AND expires_at <= now() RETURNING object_name`, and queue each
   returned object, in one transaction. Finalize takes the row's lock, so finalize and the
   expiry cannot interleave: finalize wins only if it commits before `expires_at`, which it
   cannot for a fresh row.
3. Rows `deleted` for 7 days are removed.
4. Process `pending_object_deletes` whose `next_attempt_at <= now()`, in batches of 100: a
   DELETE per object. "Not found" counts as done. On success remove the row. On failure
   `attempts += 1` and `next_attempt_at = now() + backoff` with backoff 1, 2, 5, 15, 60 minutes
   and then 60 minutes.
5. Write `job_runs` with the last success and the oldest pending delete's age.

### 7.4 Orphan sweep

Daily, and once after a restore: list the attachments bucket (the ledger bucket is never
listed). Queue for deletion every object that has no row in `attachments`, none in
`report_objects`, none in `pending_object_deletes`, is not named by a `legal_hold` entry that is
on, and was last modified more than 2 hours ago. Evidence copies under `reports/` follow the
same rule, so a copy made after a restore point (its row lost) is cleared, and any `reports/`
object older than 91 days with no hold is cleared as past its life. This clears objects uploaded after a restore point and
objects whose deletion a restore reversed.

**Refusal.** Let `orphans` be those objects and `listed` all objects older than 2 hours in the
prefix. If `listed >= 100` and `orphans > 50 % of listed`, the sweep deletes nothing and raises
`sweep_refused` (PAGE). It never refuses at exactly 50 %.

**Recovery.** `plain-server sweep --dry-run` prints the sorted orphan list and its SHA-256.
`plain-server sweep --confirm <sha256>` proceeds only if the current orphan list hashes to that
value, so what is deleted is exactly what was reviewed. After a restore the refusal is expected;
the runbook says to review and confirm.

### 7.5 Rules

- Object names are random and never reused, so a delayed delete cannot remove a newer object.
- A daily sample of 20 expired attachments is checked with a HEAD; one still present raises a
  WARN.
- A download request for an attachment whose `expires_at` has passed or whose state is
  `deleted` returns `410 gone`; the app shows "No longer available". URLs already issued last up
  to 5 minutes (accepted).
- Report evidence copies (`reports/` prefix) have their own rows in `report_objects` and are
  deleted by `expire_reports` through the same `pending_object_deletes`.

## 8. Monitoring and alerts

### 8.1 What exists, and what costs money

| Tool | Cost | Use |
|---|---|---|
| Railway deployment notifications (email and in-app) and webhooks | Included | Failed deploys and crashes |
| Railway Observability Monitors (CPU, RAM, disk, egress thresholds) | **Pro plan only** | Not used. If the plan moves to Pro for size reasons, add CPU, RAM and disk monitors as a second line |
| An external uptime monitor, free tier, 5-minute checks, phone push and email | Free | The only alert path that works when the service is down, and the second path for every PAGE |
| The service's own checks (8.3), pushed to the owner through APNs | Included | Everything inside |
| Railway's usage alert and hard usage limit (billing settings) | Included | A cost cap, set by the lead at project creation |

The specific uptime provider is the lead's choice, limited to a free tier with a phone push. The
check sends no credentials and reads only `/healthz` and `/readyz`; no user data leaves.

### 8.2 Endpoints

| Path | Answers | Used by |
|---|---|---|
| `/healthz` | `200 ok` while the process is up. No dependencies | Railway's deploy healthcheck; the external monitor |
| `/readyz` | JSON `{"status":"ok"}` only when no PAGE condition is open and the service is serving; otherwise `{"status":"page","codes":[...]}` or `restoring`, with HTTP 503 | The external monitor (alerts on two consecutive non-ok answers) |

Because `/readyz` turns non-ok for every PAGE code, the external monitor is an independent path
for every PAGE, including the ones the service's own push cannot send (an APNs failure).
It tells a dead process (`down`) from a live service reporting a PAGE (`service_page`).
Railway's deploy healthcheck uses `/healthz` only, so a restore or a PAGE never blocks a deploy
(Railway checks only at deploy time).

### 8.3 Signals, thresholds, severity

One human, two severities.

- **PAGE**: wake the owner. A push at any hour, repeated every 30 minutes until the condition
  clears or the owner snoozes it on the page.
- **WARN**: no wake. Listed on the review page's Status view, and in one push at 09:00 local if
  any WARN is open.

The service evaluates these every 30 seconds from its counters and the database. The bucket
probe of `ledger_stuck` runs every 60 seconds. An alert carries a code, never user data. After
firing, a code is suppressed for 30 minutes, and it clears after its condition has been false
for 5 consecutive evaluations. `down`, `deploy_failed`, `backup_old`, `cost` and the weekly
checks come from outside the service and are not asserted by fake-clock tests.

| Code | Condition | Severity | First action |
|---|---|---|---|
| `down` | External monitor: `/healthz` failed twice (the process is gone or unreachable) | PAGE | Railway logs and deploys; redeploy the last good one |
| `service_page` | External monitor: `/healthz` answers but `/readyz` is non-ok twice; the body names the PAGE codes | PAGE | Act on the named codes, not on a redeploy |
| `deploy_failed` | Railway deploy notification | WARN | Read the build log |
| `restart_loop` | 3 process starts in 10 minutes | PAGE | Logs; roll back |
| `http_5xx` | 5xx over 2 % of requests for 5 minutes, at least 50 requests | PAGE | Logs by route |
| `send_slow` | p99 of the send handler over 500 ms for 10 minutes | WARN | Database load |
| `queue_lag` | The oldest queue row for a device with an open stream is over 60 s old | PAGE | Stream registry, notify path |
| `notify_lag` | The oldest unclaimed job past its deadline is over 60 s old | WARN | APNs state |
| `apns_auth` | Any APNs `403` token-auth error, or over 5 % of at least 20 APNs attempts failing in a 10-minute window | PAGE (also visible through `/readyz`) | The key; the 50-minute renewal |
| `streams_zero` | Open streams fell from over 20 to 0 and `down` is not firing | WARN | A deploy, or a bug |
| `mem` | The Go runtime over 800 MB for 5 minutes (the load proof's ceiling is under 1 GB) | WARN; PAGE at 1.2 GB for 5 minutes | Heap profile |
| `goroutines` | Over 3 times the open streams plus 500 for 10 minutes | WARN | A leak |
| `db_conns` | Over 80 % of the connection limit for 5 minutes | WARN | Pool, long transactions |
| `db_disk` | `pg_database_size` over 70 % of `PLAIN_DB_VOLUME_BYTES` (a setting), or Railway's volume alert | WARN at 70 %; PAGE at 85 % | Raise the volume; look for growth |
| `archive_failing` | `pg_stat_archiver`: `last_failed_time` after `last_archived_time`, or `failed_count` grew, or no archive in 30 minutes while writes continue | PAGE after 60 minutes | Archiver health in the Backups tab; restores are at risk |
| `backup_old` | The newest full backup is over 8 days old (weekly owner check, 8.5) | WARN | Same |
| `ledger_stuck` | The oldest `ledger_outbox` row is over 60 s old, or the bucket probe failed 3 times | PAGE | Bucket credentials; until fixed, deletes answer `503` |
| `ledger_gap` | The manifest chain over the last 35 days is broken, or a `ledger_applied` id has no object | PAGE | Find the cause; `accept-gap` only after review |
| `ledger_gate` | A retired database service is past its delete-by date, or `restore_sources` is older than 8 days | WARN; PAGE after the date | Retire it, update the table |
| `restored` | A restore detected (5.4), or `VerifyRestore` failed | PAGE | Run 6.8 |
| `sweep_refused` | The orphan sweep refused (7.4) | PAGE | `--dry-run`, review, `--confirm <hash>` |
| `restored_notice` | A restore was verified and is serving | WARN | Clear on the page |
| `job_stale` | A job's last success is over 3 times its interval | WARN; PAGE for `attachments` and `ledger` | The job's logs |
| `delete_backlog` | The oldest `pending_object_deletes` row is over 1 hour old | WARN; PAGE at 24 hours | Bucket errors |
| `bucket_size` | Attachment bytes over the size budget (a setting, default 100 GB) | WARN | Check the quota and limits |
| `reports_due` | An S1 incident without a disposition inside its target; an S2 report open 20 hours | PAGE | Open the queue |
| `hold_review` | A legal hold older than 30 days | WARN | Review with the lawyer |
| `invites_paused` | The 500-failure delay is active | WARN | Abuse check |
| `cost` | Railway's usage alert email | WARN | Check usage |

### 8.4 The owner channel

Owner alerts are operational messages from the service to devices of accounts flagged `owner`.
They are an exception to the notification design: they use Time Sensitive for PAGE and S1
reports, they ignore Focus rules of the app's conversation logic, they carry a code and no user
data, and they never use the conversation `thread-id` or badge. Limits: at most 6 owner
pushes in any hour in total, counting the digest: after 5 alerts, the sixth push is "N alerts
waiting" and the rest wait. The
`dev` project's alerts are all WARN.

If the whole service or APNs is down, no owner push arrives. That is why `down` comes from the
external monitor, which pushes and emails on its own, why every PAGE also turns `/readyz`
non-ok, and why Railway's deploy and crash emails also reach the owner. Two independent paths,
neither paid.

### 8.5 Weekly owner check

Five minutes, on the review page's Status view: the newest full backup is under 8 days old,
the archive's oldest restorable point is under 33 days (entered into `restore_sources`), no
PAGE is open, the owner channel
delivers a test push (`Send test` button), and Railway's usage is inside the cap.

### 8.6 Logs

Structured, one line per request: time, route template (never the raw path with ids), status,
duration, an opaque request id, an error code. No bodies, no tokens, no handles, no account ids
in routes or errors, no addresses beyond what Railway's edge keeps. A test sends a request with
a sentinel token and body and asserts neither appears in any log line.

### 8.7 Runbook

The "first action" column and section 6.4 are the runbook until phase 1, when the lead moves
them into `docs/`.

## 9. Failure handling

| Failure | Behavior |
|---|---|
| The ledger bucket is down | Delete Account, unsend, leave, conversation delete, device revoke, block and sanction answer `503 try_again`; sending and receiving go on; `ledger_stuck` pages |
| The attachments bucket is down | Reserve and finalize answer `503`; the delete backlog grows and drains later; `delete_backlog` warns |
| The database is down | `/readyz` 503; streams close; clients back off; `down` pages |
| A restore is half done | The process stays in `replaying` or `verifying` and never opens the API listener |
| A ledger entry fails to replay | The server logs the id, stays in `replaying`, pages. A poison entry is fixed by hand and the fix logged |
| The owner's push is rejected | The Status view is the truth; the 09:00 digest; the external monitor is separate |
| Two replicas (later) | Jobs use advisory locks; the replay runs under a lock |

## 10. Limits

| Quantity | Value |
|---|---|
| Ledger retention | 35 days |
| Replay budget | 100,000 entries in 120 s on the production machine size |
| Ledger outbox drain | Every 10 s; alert at 60 s |
| Scheduler tick | 60 s; the attachment job and `expire_visible` run each tick; `expire_queue` every 10 min |
| Delete backoff | 1, 2, 5, 15, 60 minutes, then 60 minutes |
| Staging objects | 1 hour; final objects 30 days; `deleted` rows 7 days |
| Orphan sweep | Daily; objects over 2 hours old, attachments prefix only; refuses when `listed >= 100` and orphans over 50 %; proceeds only with a reviewed hash |
| Old database after a restore | Deleted within 3 days |
| Restore drill | Every 90 days |
| Sessions after a restore | All deleted |
| Alert evaluation | Every 30 s; suppress 30 min per code; PAGE repeats every 30 min |
| Owner pushes | At most 6 an hour in total, the hourly digest included (5 alerts, then the digest) |

## 11. Privacy text this spec requires

- Deleted account ids and handles are kept 35 days in a deletion list, and database history
  may hold deleted data for about 4 weeks.
- A restore signs everyone out, and unsend is best effort.
- Report evidence: moderation 9.

## 12. Fixtures and tests

- **Ledger fixtures**: one JSON file per entry kind (5.2), shared by the Go tests.
- **The restore test (automated).** With a Postgres test database and a fake bucket: create
  accounts A, B, C, a group G, a device D of B, and an attachment. Copy the database as `S`.
  Then unsend a bundle, delete A, remove B from G, revoke D, delete a direct conversation, block
  and unblock a pair, ban C then lift then ban again, expire an attachment, and send a message
  after an unsend of its client id. Replace the database with `S`. Start the server. Assert
  every check of 6.8, the higher epoch, the empty sessions and notification tables, that the
  stale retry of the unsent bundle is refused `409 unsent`, that the ban is back, and that the
  attachment job removes the reappeared object.
- **Ordinary restart**: a restart with no restore changes nothing: no epoch bump, sessions
  intact, including a crash between the two tick writes.
- **Restore without ledger entries**: a database one tick behind the bucket is detected; a
  restore with the runbook id and no newer entry and no tick gap is still handled.
- **Between the phases**: a restore after Delete Account phase 1 and before phase 2 replays
  the entry and finishes the deletion before serving.
- **Replay material**: replay of each kind against a database that never held the rows
  (device list installed, tombstone written, unsend mark created for a send after `T`).
- **Destructive effects**: block then unblock replays to unblocked with the queue rows deleted;
  remove then rejoin keeps the rejoin; a cutoff spares newer rows.
- **Read after rolled-back acknowledgement**: a message read before the restore whose
  acknowledgement was rolled back stays read after the client re-reports.
- **Epoch ordering**: read position `(1, 150)` after restore to `(1, 100)` does not cover
  `(2, 101)`; a delayed old push is ordered below the new epoch.
- **Ledger gate and manifests**: a purge refuses with a stale `restore_sources`; a deleted
  entry from a finished day breaks the chain and stops startup; `accept-gap` is logged.
- **Write order**: kill after the commit and before the ledger PUT: on restart the outbox
  drains and the retry with the same `op_id` returns success with one entry; with the database
  also replaced by `S`, the retry repeats the deletion. Delete Account with the PUT failing: the
  retry authenticates, and the account is already unreachable.
- **Ordering**: two concurrent ban and lift on one account, and block and unblock on one pair:
  the replay always ends at the highest version.
- **Stale acknowledgement**: an acknowledgement with the old epoch is refused.
- **Idempotence**: every routine and every entry applied twice gives the same state.
- **Evidence copies**: a copy made after the restore point is swept; a held copy is spared;
  a copy past 91 days with no hold is removed.
- **Attachment job**: expiry at the exact second; a download at `expires_at` plus one second
  is refused before the job runs; a failing delete retries on the backoff schedule; "not found"
  counts as done; the quota is not refunded by unsend; the sweep removes an orphan, refuses
  above 50 % and not at 50 %, and `--confirm` refuses a hash that no longer matches. Upload quota
  is not refunded by unsend. A download after an unsend is `410`.
- **Fencing**: a job claimed, then the bundle unsent before the final check: no APNs call.
  Unsent after the final check: at most one push, and the clear path follows (the residual race
  of 4.6 is asserted, not hidden).
- **Alerts**: each code of 8.3 fires at its threshold and not below, with a fake clock; the
  suppression, repeat and owner-push limits; `/readyz` turns non-ok for a PAGE.
- **Log test**: 8.6.
- **Deletion tests**: 4.1 to 4.7, each as before-and-after row counts per table.

## Open questions for the owner

None. Two items go to the lead as account steps, not product decisions: set Railway's usage
alert and a hard usage limit at project creation, and pick the free uptime provider.

## Review history

- 2026-12-04, round 3 (Codex, 15 blocking, 3 polish; the last round): fixed in text: first-boot
  and ordinary-restart verification; recovery tasks and the alert evaluator inside the state
  machine; a deletion receipt that survives phase 2; an account-row fence for concurrent writes;
  a member-number high-water mark; separate queue and seq epochs and non-epoched membership
  versions; known-or-unknown resend that respects the hash rule and old membership;
  attachment binding under a unique constraint; `legal_hold` entries and evidence sweeping;
  manifest sealing rule and a second head store; ledger row lifecycle; a clock-behind guard;
  a consistent replay budget; offline recovery commands; `down` versus `service_page`.
  **Left as accepted limits:** the APNs residual race (4.6); the wall-clock cutoff for steps under
  a minute (5.2); membership chains that no client can re-submit (6.7); unread counts depend on
  the notification design's index (2); newest-day ledger completeness is checked against the
  database only (5.5); a presigned URL outlives an unsend by up to 5 minutes (4.1).
- 2026-12-04, round 2 (Codex, 15 blocking, 2 polish): Delete Account retry and the meaning of
  applied; one startup state machine with a separate health listener; mandatory restore id and
  safe tick order; complete entry schemas with replay material; destructive effects replayed with
  cutoffs; epoch-ordered read positions; signed-chain membership recovery; client resend records;
  presigned URL limit stated; server-derived unsend attachments; sweep scope and reviewed hash;
  manifest chain and a fail-closed retention gate fed by `restore_sources`; APNs residual race
  stated; intervals and references fixed. Round 3 follows.
- 2026-12-04, round 1 (Codex, 12 blocking, 3 polish): device revocation in the ledger; restore
  detection by unapplied entries, a tick and an explicit id, with ordinary restarts untouched;
  writer fencing by removal and a deploy healthcheck on `/healthz`; epoch-qualified cursors and
  `restored_to`; shared routines for live and replay with full table lists; the unsend mark and
  resend; per-subject versions for ordered entries; two-phase Delete Account and `op_id`
  retries; ledger retention rules; quota by consumption; attachment locking, read-time expiry
  and a verified `--force`; notification state rules and job fencing; `/readyz` as the
  independent path for PAGE; the owner channel exception; report-evidence exception in
  the privacy line; reproducible numbers.
